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

internal object Recall {
    const val destination = "jotring.recall-result"
    fun saved(ctx: Context): JSONObject? {
        val raw = ctx.book().getString("cloud.answer", null) ?: return null
        return JSONObject(raw).takeIf { it.optString("owner") == CloudNotebook.active(ctx) }
    }
    suspend fun ask(ctx: Context, account: CloudAccount, question: String, id: String? = null): JSONObject = withContext(Dispatchers.IO) {
        require(question.isNotBlank()) { "Enter a question about your notes." }
        require(question.trim().length <= 2000) { "Keep your question under 2,001 characters." }
        if (id != null) saved(ctx)?.takeIf { it.optString("request") == id }?.let { return@withContext it }
        if (CloudNotebook.enabled(ctx)) CloudNotebook.sync(ctx, account)
        check(CloudNotebook.active(ctx) == account.owner) { "The signed-in account changed." }
        val reply = CloudApi.request(account, "/v1/recall", JSONObject().put("query", question.trim()))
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
        val account = CloudAccount.read(ctx)?.takeIf { "ask:" + it.scope == target } ?: return
        val reply = ask(ctx, account, entry.text, entry.id)
        if (CloudAccount.read(ctx)?.scope != account.scope) return
        if (MacLink.previewRecall(ctx, entry.id, entry.text, reply, pressed, account.scope)) return
        val pending = ctx.book().edit().putString("cloud.result", entry.id)
        check(pending.commit())
        val launch = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName) ?: return
        if (android.os.Build.VERSION.SDK_INT >= 33 && ctx.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        val manager = NotificationManagerCompat.from(ctx)
        if (!manager.areNotificationsEnabled()) return
        manager.createNotificationChannel(NotificationChannel("jotring.recall", "Recall answers", NotificationManager.IMPORTANCE_DEFAULT))
        launch.putExtra("jotring.entry", destination)
        val open = PendingIntent.getActivity(ctx, 3138, launch, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val notification = NotificationCompat.Builder(ctx, "jotring.recall")
            .setSmallIcon(android.R.drawable.ic_dialog_info).setContentTitle("Your Recall answer is ready")
            .setContentText("Open Jotring to read the answer and its sources.").setContentIntent(open).setAutoCancel(true).build()
        manager.notify(3138, notification)
    }
}
