package coredevices.jotring

import android.content.Context
import androidx.work.*
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import org.json.JSONObject

/** WorkManager survives process death. The journal also survives sign-out and scopes receipts to their owner. */
class CaptureConfirmation(ctx: Context, params: WorkerParameters) : CoroutineWorker(ctx, params) {
    companion object {
        private fun prefix(owner: String) = "capture.pending.$owner."

        internal fun track(ctx: Context, account: CloudAccount, id: String, newAttempt: Boolean = false) {
            synchronized(CloudNotebook) {
                if (CloudAccount.read(ctx)?.scope != account.scope) return
                val key = prefix(account.owner) + id
                val prefs = ctx.book()
                val existing = prefs.getString(key, null)
                val attempt = if (newAttempt || existing == null) UUID.randomUUID().toString() else existing
                if (existing != attempt) check(prefs.edit().putString(key, attempt).commit())
                enqueue(ctx, account.owner, id, attempt)
            }
        }

        internal fun resume(ctx: Context, account: CloudAccount) {
            val prefix = prefix(account.owner)
            for ((key, attempt) in ctx.book().all) {
                if (key.startsWith(prefix) && attempt is String)
                    enqueue(ctx, account.owner, key.removePrefix(prefix), attempt)
            }
        }

        private fun enqueue(ctx: Context, owner: String, id: String, attempt: String) {
            val request = OneTimeWorkRequestBuilder<CaptureConfirmation>()
                .setInputData(workDataOf("owner" to owner, "id" to id, "attempt" to attempt))
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS).build()
            WorkManager.getInstance(ctx).enqueueUniqueWork("capture.confirm.$attempt", ExistingWorkPolicy.KEEP, request)
        }

        internal fun deliver(ctx: Context, account: CloudAccount, receipt: JSONObject, noteId: String? = null) {
            synchronized(CloudNotebook) {
                if (CloudAccount.read(ctx)?.scope != account.scope) return
                val id = receipt.getString("id")
                val key = "capture.received.${account.owner}.$id"
                if (ctx.book().getBoolean(key, false)) return
                Recall.notifyReply(ctx, receipt.getString("answer"), noteId = noteId, receiptTag = key)
                check(ctx.book().edit().putBoolean(key, true).commit())
            }
        }
    }

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val ctx = applicationContext
        val owner = inputData.getString("owner") ?: return@withContext Result.failure()
        val id = inputData.getString("id") ?: return@withContext Result.failure()
        val attempt = inputData.getString("attempt") ?: return@withContext Result.failure()
        val key = prefix(owner) + id
        val account = CloudAccount.read(ctx)?.takeIf { it.owner == owner } ?: return@withContext Result.success()
        try {
            for (seconds in listOf(0L, 1L, 2L, 4L, 8L)) {
                delay(seconds * 1000)
                if (ctx.book().getString(key, null) != attempt || CloudAccount.read(ctx)?.scope != account.scope)
                    return@withContext Result.success()
                val actions = ChatStore.noteActions(ctx, account, id, receipt = true)
                var receipt = actions.optJSONObject("receipt")
                val event = actions.optJSONObject("calendar")
                var localNote: String? = null
                if (event != null && !event.getBoolean("saved") && event.getString("device") == CaptureCalendar.device(ctx)) {
                    localNote = CloudNotebook.localSourceId(ctx, account, id)
                    receipt = try {
                        CaptureCalendar.save(ctx, account, id, event)
                        CaptureCalendar.savedReceipt(ctx, event)
                    } catch (e: CaptureCalendar.NeedsAttention) {
                        CaptureCalendar.receipt(event, false, e.message.orEmpty() + " Open the note to retry.")
                    }
                }
                val state = actions.getString("state")
                val waiting = state == "pending" || (state == "failed" && receipt == null && actions.optBoolean("retry_scheduled", true))
                val finished = synchronized(CloudNotebook) {
                    if (ctx.book().getString(key, null) != attempt || CloudAccount.read(ctx)?.scope != account.scope)
                        return@withContext Result.success()
                    receipt?.let { deliver(ctx, account, it, localNote) }
                    if (!waiting) check(ctx.book().edit().remove(key).commit())
                    !waiting
                }
                if (finished) {
                    if (receipt != null) ChatStore.refresh(ctx, account)
                    return@withContext Result.success()
                }
            }
            Result.retry()
        } catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { Result.retry() }
    }
}
