package coredevices.jotring

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.pm.PackageManager
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.UUID

internal object Recall {
    const val destination = "jotring.recall-result"
    fun saved(ctx: Context): JSONObject? {
        val raw = ctx.book().getString("cloud.answer", null) ?: return null
        return JSONObject(raw).takeIf { it.optString("owner") == CloudNotebook.active(ctx) }
    }
    suspend fun ask(ctx: Context, account: CloudAccount, question: String, id: String? = null, capture: JSONObject? = null): JSONObject = withContext(Dispatchers.IO) {
        require(question.isNotBlank()) { "Enter a question about your notes." }
        require(question.trim().length <= 2000) { "Keep your question under 2,001 characters." }
        if (id != null) saved(ctx)?.takeIf {
            it.optString("request") == id && (it.optJSONObject("calendar_edit") ?: it.optJSONObject("calendar"))?.optBoolean("saved") != false
        }?.let { return@withContext it }
        if (CloudNotebook.enabled(ctx)) CloudNotebook.sync(ctx, account)
        check(CloudNotebook.active(ctx) == account.owner) { "The signed-in account changed." }
        val reply = ChatStore.send(ctx, account, question, id ?: UUID.randomUUID().toString(), capture)
        reply.getString("answer")
        reply.getJSONArray("sources")
        synchronized(CloudNotebook) {
            check(CloudAccount.read(ctx)?.scope == account.scope) { "The signed-in account changed." }
            reply.put("query", question.trim()).put("owner", account.owner).put("request", id ?: "")
            check(ctx.book().edit().putString("cloud.answer", reply.toString()).commit())
        }
        reply
    }

    suspend fun fromRing(ctx: Context, target: String, entry: Entry, pressed: Long) {
        val account = CloudAccount.read(ctx)?.takeIf { it.scope == target.substringAfter(':') } ?: return
        val capture = if (pressed > 0) withContext(Dispatchers.IO) { MacLink.recallContext(ctx, pressed, account) } else null
        val reply = ask(ctx, account, entry.text, entry.id, capture)
        if (CloudAccount.read(ctx)?.scope != account.scope) return
        if (target.startsWith("ask:") && MacLink.previewRecall(ctx, entry.id, entry.text, reply, pressed, account.scope)) return
        synchronized(CloudNotebook) {
            if (CloudAccount.read(ctx)?.scope != account.scope) return
            check(ctx.book().edit().putString("cloud.result", entry.id).commit())
            notifyReply(ctx, reply.getString("answer"))
        }
        try { PrivateReplyAudio.read(ctx, account, reply.getString("answer")) }
        catch (cancel: kotlinx.coroutines.CancellationException) { throw cancel }
        catch (_: Exception) { /* The text answer remains available when audio is unavailable. */ }
    }

    fun notifyReply(ctx: Context, answer: String, noteId: String? = null, receiptTag: String? = null) {
        val launch = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName) ?: return
        if (android.os.Build.VERSION.SDK_INT >= 33 && ctx.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        val manager = NotificationManagerCompat.from(ctx)
        if (!manager.areNotificationsEnabled()) return
        manager.createNotificationChannel(NotificationChannel("jotring.recall", "Ring replies", NotificationManager.IMPORTANCE_DEFAULT))
        launch.putExtra("jotring.entry", noteId ?: destination)
        val notificationId = noteId?.hashCode() ?: 3138
        val open = PendingIntent.getActivity(ctx, notificationId, launch, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val notification = NotificationCompat.Builder(ctx, "jotring.recall")
            .setSmallIcon(android.R.drawable.ic_dialog_info).setContentTitle(if (receiptTag != null && noteId != null) "Cue Calendar" else if (noteId == null) "Cue replied" else "Ring agent")
            .setContentText(answer).setStyle(NotificationCompat.BigTextStyle().bigText(answer)).setVisibility(NotificationCompat.VISIBILITY_PRIVATE).setContentIntent(open).setAutoCancel(true).build()
        manager.notify(receiptTag, notificationId, notification)
    }
}
