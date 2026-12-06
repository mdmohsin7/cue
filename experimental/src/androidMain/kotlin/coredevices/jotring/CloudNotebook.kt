package coredevices.jotring

import android.content.Context
import android.content.SharedPreferences
import androidx.work.*
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.util.UUID
import java.util.concurrent.TimeUnit

internal object CloudNotebook {
    private const val work = "jotring.cloud.sync"
    private val lock = Mutex()
    private val safeId = Regex("[A-Za-z0-9_-]{1,160}")
    fun active(ctx: Context) = ctx.book().getString("cloud.active", null)
    fun enabled(ctx: Context) = active(ctx) != null
    fun visible(ctx: Context, id: String): Boolean {
        val owner = ctx.book().getString("cloud.owner.$id", null)
        return owner == null || owner == active(ctx)
    }

    @Synchronized fun recoverSession(ctx: Context) {
        // Android restores notebook preferences separately from this device's Keystore credentials.
        val owner = active(ctx) ?: return
        if (CloudAccount.read(ctx) == null) deactivate(ctx) else {
            if (!ctx.book().contains("cloud.signedAt")) ctx.book().edit().putLong("cloud.signedAt", System.currentTimeMillis()).apply()
            adoptNotes(ctx, owner)
        }
    }

    @Synchronized fun activate(ctx: Context, account: CloudAccount) {
        Secrets.save(ctx, "cloud-session", account.encoded())
        check(ctx.book().edit().putString("cloud.active", account.owner)
            .putString("cloud.scope.${account.scope}", account.owner).putLong("cloud.signedAt", System.currentTimeMillis()).remove("cloud.enabled")
            .remove("cloud.answer").remove("cloud.result").remove("cloud.error").commit())
        adoptNotes(ctx, account.owner)
        schedule(ctx)
    }

    @Synchronized fun deactivate(ctx: Context) {
        PrivateReplyAudio.stop()
        active(ctx)?.let { owner ->
            ChatReminders.reconcile(ctx, owner, ChatStore.state(ctx, owner).getJSONArray("items").records(), emptyList())
            val manager = ctx.getSystemService(android.app.NotificationManager::class.java)
            manager.activeNotifications.filter { it.tag?.startsWith("capture.received.$owner.") == true }
                .forEach { manager.cancel(it.tag, it.id) }
        }
        ctx.getSystemService(android.app.NotificationManager::class.java).cancel(3138)
        check(ctx.book().edit().remove("cloud.active").remove("cloud.enabled").remove("cloud.answer").remove("cloud.result").remove("cloud.error").commit())
        check(ctx.getSharedPreferences("jotring.credentials", Context.MODE_PRIVATE).edit().remove("cloud-session").commit())
    }

    private fun adoptNotes(ctx: Context, owner: String) {
        Vocabulary.adoptGuestRules(ctx, owner)
        val prefs = ctx.book()
        val edit = prefs.edit()
        for (entry in Entry.all(ctx)) {
            if (prefs.contains("cloud.owner.${entry.id}") || isQuestion(prefs, entry.id)) continue
            if (entry.text.isBlank() || entry.dictationTarget != null) edit.putString("cloud.owner.${entry.id}", owner)
            else addDirty(prefs, edit, owner, entry.id, entry.time)
        }
        check(edit.commit())
    }

    fun bindQuestion(ctx: Context, edit: SharedPreferences.Editor, id: String) {
        val target = ctx.book().getString("agent.$id", null) ?: return
        if (target.startsWith("ask:")) {
            // Even a transfer which finishes after sign-out belongs to the original notebook.
            val scope = target.removePrefix("ask:")
            edit.putString("cloud.owner.$id", ctx.book().getString("cloud.scope.$scope", "inactive:$scope"))
        }
    }

    private fun isQuestion(prefs: SharedPreferences, id: String) = prefs.getString("agent.$id", null)?.startsWith("ask:") == true
    private fun addDirty(prefs: SharedPreferences, edit: SharedPreferences.Editor, owner: String, id: String, updated: Long) {
        val remote = prefs.getString("cloud.id.$id", id)!!
        edit.putString("cloud.owner.$id", owner).putString("cloud.id.$id", remote).putString("cloud.lookup.$owner.$remote", id)
            .putLong("cloud.updated.$id", updated).putLong("cloud.dirty.$id", updated)
    }

    // Called inside the same synchronized block and preferences transaction as the local mutation.
    fun mark(ctx: Context, edit: SharedPreferences.Editor, entry: Entry, deleted: Boolean = false) {
        val prefs = ctx.book()
        if (entry.dictationTarget != null) return
        if (isQuestion(prefs, entry.id)) {
            bindQuestion(ctx, edit, entry.id)
            return
        }
        val owner = prefs.getString("cloud.owner.${entry.id}", null)
            ?: active(ctx)?.takeIf { enabled(ctx) && !deleted && entry.text.isNotBlank() } ?: return
        val updated = maxOf(entry.time, System.currentTimeMillis(), prefs.getLong("cloud.updated.${entry.id}", 0) + 1)
        if (deleted) edit.remove("cloud.actions.$owner.${entry.id}")
        addDirty(prefs, edit, owner, entry.id, updated)
        edit.putLong("cloud.created.${entry.id}", entry.time)
    }

    @Synchronized fun hostedRecordingId(ctx: Context, local: String, owner: String?): String {
        val prefs = ctx.book()
        check(owner != null && active(ctx) == owner && prefs.getString("cloud.owner.$local", null) == owner)
        val remote = prefs.getString("cloud.id.$local", local)!!
        check(prefs.edit().putString("cloud.lookup.$owner.$remote", local).putString("cloud.id.$local", remote).commit())
        return remote
    }

    @Synchronized fun queueCapture(ctx: Context, entry: Entry, pressed: Long) {
        val prefs = ctx.book()
        val owner = active(ctx) ?: return
        val saved = Entry.load(ctx, entry.id) ?: return
        if (saved.dictationTarget != null || saved.text != entry.text || prefs.getString("cloud.owner.${entry.id}", null) != owner ||
            prefs.getLong("cloud.signedAt", Long.MAX_VALUE) > pressed) return
        val edit = prefs.edit()
        val updated = maxOf(saved.time, System.currentTimeMillis(), prefs.getLong("cloud.updated.${entry.id}", 0) + 1)
        addDirty(prefs, edit, owner, entry.id, updated)
        edit.putLong("cloud.captureVersion.${entry.id}", updated)
        edit.putString("cloud.captureZone.${entry.id}", java.util.TimeZone.getDefault().id)
        check(edit.commit())
        schedule(ctx)
    }

    fun schedule(ctx: Context) {
        if (!enabled(ctx)) return
        val wm = WorkManager.getInstance(ctx)
        val network = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()
        wm.enqueueUniqueWork(work, ExistingWorkPolicy.KEEP, OneTimeWorkRequestBuilder<CloudSyncWorker>().setConstraints(network).build())
        wm.enqueueUniquePeriodicWork("$work.periodic", ExistingPeriodicWorkPolicy.KEEP,
            PeriodicWorkRequestBuilder<CloudSyncWorker>(15, TimeUnit.MINUTES).setConstraints(network).build())
    }

    private data class Batch(val cursor: Long, val changes: JSONArray, val sent: Map<String, Long>, val oversized: Boolean)
    @Synchronized private fun batch(ctx: Context, account: CloudAccount, limit: Int = 100): Batch? {
        if (!enabled(ctx) || active(ctx) != account.owner) return null
        val prefs = ctx.book()
        val changes = JSONArray()
        val sent = LinkedHashMap<String, Long>()
        var oversized = false
        for ((key, version) in prefs.all) {
            if (!key.startsWith("cloud.dirty.") || version !is Long) continue
            val id = key.removePrefix("cloud.dirty.")
            if (prefs.getString("cloud.owner.$id", null) != account.owner) continue
            val entry = Entry.load(ctx, id)
            if ((entry?.text?.length ?: 0) > 32768) {
                oversized = true
                continue
            }
            changes.put(JSONObject().put("id", prefs.getString("cloud.id.$id", id)).put("text", entry?.text.orEmpty())
                .put("created_at", entry?.time ?: prefs.getLong("cloud.created.$id", version)).put("updated_at", version)
                .put("deleted", entry == null).apply {
                    if (entry != null && prefs.getLong("cloud.captureVersion.$id", -1) == version) {
                        put("capture_zone", prefs.getString("cloud.captureZone.$id", null))
                        put("calendar_device", CaptureCalendar.device(ctx))
                    }
                })
            sent[id] = version
            if (sent.size >= limit) break
        }
        return Batch(prefs.getLong("cloud.cursor.${account.owner}", 0), changes, sent, oversized)
    }

    @Synchronized private fun apply(ctx: Context, account: CloudAccount, batch: Batch, reply: JSONObject) {
        val prefs = ctx.book()
        if (active(ctx) != account.owner || !enabled(ctx)) return
        val cursor = reply.getLong("cursor")
        check(cursor >= batch.cursor && (!reply.getBoolean("has_more") || cursor > batch.cursor))
        val edit = prefs.edit()
        val latest = LinkedHashMap<String, JSONObject>()
        val deletedRecordings = mutableListOf<String>()
        fun include(changes: JSONArray) {
            for (i in 0 until changes.length()) {
                val record = changes.getJSONObject(i)
                val id = record.getString("id")
                val prior = latest[id]
                if (prior == null || record.getLong("updated_at") > prior.getLong("updated_at") ||
                    (record.getLong("updated_at") == prior.getLong("updated_at") && record.getBoolean("deleted"))) latest[id] = record
            }
        }
        include(reply.getJSONArray("changes"))
        latest.forEach { (remoteId, change) ->
            val owner = account.owner
            val local = prefs.getString("cloud.lookup.$owner.$remoteId", null)
                ?: remoteId.takeIf { safeId.matches(it) && !prefs.contains("note.$it") && !prefs.contains("cloud.owner.$it") && !prefs.contains("removed.$it") }
                ?: UUID.randomUUID().toString()
            val updated = change.getLong("updated_at")
            val previous = prefs.getLong("cloud.updated.$local", 0)
            val deleted = change.getBoolean("deleted")
            if (updated < previous || (updated == previous && !deleted && previous != 0L && !prefs.contains("note.$local"))) return@forEach
            edit.putString("cloud.owner.$local", owner).putString("cloud.id.$local", remoteId)
                .putString("cloud.lookup.$owner.$remoteId", local).putLong("cloud.updated.$local", updated)
                .putLong("cloud.created.$local", change.getLong("created_at")).remove("cloud.dirty.$local").remove("cloud.captureVersion.$local").remove("cloud.captureZone.$local")
            if (deleted) {
                edit.remove("cloud.actions.${account.owner}.$local")
                edit.remove("note.$local").remove("audio.$local").remove("agent.$local").remove("clip.$local")
                edit.putBoolean("removed.$local", true)
                if (prefs.contains("clip.$local") || recordingFile(ctx, local).exists()) deletedRecordings.add(local)
            } else {
                val entry = Entry.load(ctx, local) ?: Entry(id = local, time = change.getLong("created_at"))
                edit.putString("note.$local", entry.copy(text = change.getString("text"), imageDescription = change.optString("image_description").ifEmpty { null }, savedSummary = change.optJSONObject("savedSummary")?.toString()).json())
            }
        }
        for ((id, version) in batch.sent) {
            if (version == prefs.getLong("cloud.dirty.$id", -1)) edit.remove("cloud.dirty.$id")
        }
        check(edit.putLong("cloud.cursor.${account.owner}", cursor).remove("cloud.error").commit())
        deletedRecordings.forEach { JotringSpeech.removeLocalAudio(ctx, it) }
    }

    suspend fun sync(ctx: Context, account: CloudAccount) = withContext(Dispatchers.IO) {
        lock.withLock {
            CaptureConfirmation.resume(ctx, account)
            var limit = 100
            var resetCursor = false
            while (true) {
                ensureActive()
                val next = batch(ctx, account, limit) ?: return@withLock
                val reply = try {
                    CloudApi.request(account, "/v1/sync", JSONObject().put("cursor", next.cursor).put("changes", next.changes))
                } catch (error: CloudFailure) {
                    when {
                        error.status == 413 && next.sent.size > 1 -> limit = next.sent.size / 2
                        error.status == 409 && next.cursor > 0 && !resetCursor -> {
                            check(ctx.book().edit().putLong("cloud.cursor.${account.owner}", 0).commit())
                            resetCursor = true
                        }
                        else -> throw error
                    }
                    continue
                }
                for (note in next.changes.records()) {
                    if (!note.isNull("capture_zone") && !note.getBoolean("deleted"))
                        CaptureConfirmation.track(ctx, account, note.getString("id"))
                }
                apply(ctx, account, next, reply)
                if (active(ctx) == account.owner) {
                    val receipts = reply.optJSONArray("capture_replies")?.records().orEmpty()
                    for (receipt in receipts) CaptureConfirmation.deliver(ctx, account, receipt)
                }
                if (!reply.getBoolean("has_more")) {
                    val remaining = batch(ctx, account, limit) ?: return@withLock
                    if (remaining.sent.isEmpty()) {
                        if (remaining.oversized) {
                            ctx.book().edit().putString("cloud.error",
                                "Some notes exceed 32,768 characters. Shorten them to sync them.").apply()
                        }
                        Vocabulary.sync(ctx, account)
                        break
                    }
                }
            }
        }
    }

    fun noteActionId(ctx: Context, account: CloudAccount, local: String): String? {
        val prefs = ctx.book()
        if (active(ctx) != account.owner || prefs.getString("cloud.owner.$local", null) != account.owner) return null
        return prefs.getString("cloud.id.$local", null)
    }

    fun localSourceId(ctx: Context, account: CloudAccount, remote: String): String? =
        ctx.book().getString("cloud.lookup.${account.owner}.$remote", null)?.takeIf { ctx.book().contains("note.$it") }
}

class CloudSyncWorker(ctx: Context, params: WorkerParameters) : CoroutineWorker(ctx, params) {
    override suspend fun doWork(): Result {
        val ctx = applicationContext
        if (!CloudNotebook.enabled(ctx)) return Result.success()
        val account = CloudAccount.read(ctx) ?: return Result.failure()
        return try {
            CloudNotebook.sync(ctx, account)
            ChatStore.refresh(ctx, account)
            Result.success()
        }
        catch (cancel: CancellationException) { throw cancel }
        catch (error: Exception) {
            if (CloudNotebook.active(ctx) == account.owner) ctx.book().edit().putString("cloud.error",
                if (error is CloudFailure) error.message else "Sync is pending. Check the server connection.").apply()
            if (error is IOException && (error !is CloudFailure || error.status >= 500 || error.status == 429)) Result.retry() else Result.failure()
        }
    }
}
