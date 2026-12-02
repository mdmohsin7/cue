package coredevices.jotring

import android.Manifest
import android.app.AlarmManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import java.io.IOException
import org.json.JSONObject

class ChatReminders : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        synchronized(CloudNotebook) {
            val account = CloudAccount.read(ctx) ?: return
            val owner = account.owner
            val items = ChatStore.state(ctx, owner).getJSONArray("items").records()
            if (intent.action == Intent.ACTION_BOOT_COMPLETED || intent.action == Intent.ACTION_MY_PACKAGE_REPLACED ||
                intent.action == AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED) {
                reconcile(ctx, owner, emptyList(), items, force = true)
                return
            }
            if (intent.data?.pathSegments?.firstOrNull() != owner) return
            val id = intent.data?.lastPathSegment ?: return
            val item = items.firstOrNull { it.getString("id") == id } ?: return
            val time = due(item) ?: return
            if (time != intent.getLongExtra("due", -1) || time > System.currentTimeMillis() + 1000 || !notificationsEnabled(ctx)) return
            if (intent.action in setOf("done", "snooze")) {
                if (intent.data?.getQueryParameter("scope") != account.scope) return
                val input = workDataOf("scope" to account.scope, "id" to id, "due" to time, "action" to intent.action,
                    "snoozeUntil" to System.currentTimeMillis() + 15 * 60_000)
                val work = OneTimeWorkRequestBuilder<ReminderActionWorker>().setInputData(input)
                    .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()).build()
                WorkManager.getInstance(ctx).enqueueUniqueWork("reminder.action.${account.scope}.$id.$time", ExistingWorkPolicy.KEEP, work)
                return
            }
            if (ctx.book().getLong("chat.fired.$owner.$id", -1) == time) return
            val manager = ctx.getSystemService(NotificationManager::class.java)
            val launch = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName) ?: return
            launch.action = "coredevices.jotring.OPEN_REMINDER"
            launch.flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            launch.putExtra("jotring.entry", "$destination/${Uri.encode(owner)}/${Uri.encode(id)}")
            launch.data = Uri.Builder().scheme("jotring-reminder").authority("open").appendPath(owner).appendPath(id).build()
            val open = PendingIntent.getActivity(ctx, 3139, launch, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            fun action(name: String): PendingIntent {
                val uri = intent.data!!.buildUpon().appendQueryParameter("due", time.toString())
                    .appendQueryParameter("scope", account.scope).build()
                return PendingIntent.getBroadcast(ctx, 0, Intent(ctx, ChatReminders::class.java).setAction(name)
                    .setData(uri).putExtra("due", time), PendingIntent.FLAG_IMMUTABLE)
            }
            manager.notify("$owner.$id", 3139, NotificationCompat.Builder(ctx, channel)
                .setSmallIcon(android.R.drawable.ic_popup_reminder).setContentTitle("Jotring reminder")
                .setContentText(item.getString("title")).setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                .addAction(0, "Done", action("done"))
                .addAction(0, "In 15 minutes", action("snooze"))
                .setContentIntent(open).setAutoCancel(true).build())
            ctx.book().edit().putLong("chat.fired.$owner.$id", time).apply()
        }
    }

    companion object {
        const val destination = "jotring.chat-reminders"
        const val channel = "jotring.chat.reminders"
        private fun due(item: JSONObject): Long? = if (item.optBoolean("done") || item.isNull("due_at")) null else item.getLong("due_at")
        fun notificationsEnabled(ctx: Context): Boolean {
            val manager = ctx.getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(NotificationChannel(channel, "Reminders", NotificationManager.IMPORTANCE_DEFAULT))
            return (Build.VERSION.SDK_INT < 33 || ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) &&
                manager.areNotificationsEnabled() && manager.getNotificationChannel(channel)?.importance != NotificationManager.IMPORTANCE_NONE
        }
        fun exact(ctx: Context): Boolean = Build.VERSION.SDK_INT < 31 || ctx.getSystemService(AlarmManager::class.java).canScheduleExactAlarms()
        private fun intent(ctx: Context, owner: String, id: String, at: Long, flags: Int): PendingIntent? {
            val uri = Uri.Builder().scheme("jotring-reminder").authority("account").appendPath(owner).appendPath(id).build()
            return PendingIntent.getBroadcast(ctx, 0, Intent(ctx, ChatReminders::class.java).setData(uri).putExtra("due", at),
                PendingIntent.FLAG_IMMUTABLE or flags)
        }
        fun reconcile(ctx: Context, owner: String, previous: List<JSONObject>, current: List<JSONObject>, force: Boolean = false) {
            val now = System.currentTimeMillis()
            val old = previous.associate { it.getString("id") to due(it) }
            val new = current.associate { it.getString("id") to due(it) }
            val alarm = ctx.getSystemService(AlarmManager::class.java)
            val manager = ctx.getSystemService(NotificationManager::class.java)
            for ((id, at) in old) {
                if (at != null && at != new[id]) {
                    intent(ctx, owner, id, at, PendingIntent.FLAG_NO_CREATE)?.let { alarm.cancel(it); it.cancel() }
                    manager.cancel("$owner.$id", 3139)
                    ctx.book().edit().remove("chat.alarm.$owner.$id").apply()
                }
            }
            for ((id, at) in new) {
                if (at == null || ctx.book().getLong("chat.fired.$owner.$id", -1) == at) continue
                val scheduled = ctx.book().getLong("chat.alarm.$owner.$id", -1) == at
                if (!force && scheduled && old[id] == at) continue
                if (at <= now && (!scheduled || at < now - 86_400_000)) continue
                val pending = intent(ctx, owner, id, at, PendingIntent.FLAG_UPDATE_CURRENT) ?: continue
                try {
                    if (exact(ctx)) alarm.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, pending)
                    else alarm.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, pending)
                } catch (_: SecurityException) { alarm.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, pending) }
                ctx.book().edit().putLong("chat.alarm.$owner.$id", at).apply()
            }
        }
    }
}

class ReminderActionWorker(ctx: Context, params: WorkerParameters) : CoroutineWorker(ctx, params) {
    override suspend fun doWork(): Result {
        val account = CloudAccount.read(applicationContext) ?: return Result.success()
        if (account.scope != inputData.getString("scope")) return Result.success()
        val id = inputData.getString("id") ?: return Result.failure()
        val action = inputData.getString("action") ?: return Result.failure()
        val body = JSONObject().put("id", id).put("expectedDue", inputData.getLong("due", -1)).put("action", action)
        if (action == "snooze") body.put("snoozeUntil", inputData.getLong("snoozeUntil", -1))
        return try {
            ChatStore.respondToReminder(applicationContext, account, body)
            Result.success()
        } catch (e: IOException) {
            if (e is CloudFailure && e.status in 400..499 && e.status != 429) Result.failure() else Result.retry()
        } catch (_: IllegalStateException) {
            Result.failure()
        }
    }
}
