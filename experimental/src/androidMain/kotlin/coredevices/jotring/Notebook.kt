package coredevices.jotring

import android.app.*
import android.content.*
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONObject

internal fun Context.book() = getSharedPreferences("jotring.notebook", Context.MODE_PRIVATE)
internal enum class Kind { NOTE, TODO, REMINDER }

internal data class Entry(
    val id: String = UUID.randomUUID().toString(),
    val time: Long = System.currentTimeMillis(),
    val text: String = "",
    val kind: Kind = Kind.NOTE,
    val done: Boolean = false,
    val due: Long = 0,
    val dictationTarget: String? = null,
    val imageDescription: String? = null,
    val savedSummary: String? = null
) {
    fun json() = JSONObject().put("time", time).put("text", text).put("kind", kind.name).put("done", done).put("due", due).put("dictationTarget", dictationTarget).put("imageDescription", imageDescription).put("savedSummary", savedSummary).toString()
    fun save(ctx: Context) {
        synchronized(CloudNotebook) {
            val edit = ctx.book().edit().putString("note.$id", json())
            CloudNotebook.mark(ctx, edit, this)
            check(edit.commit())
        }
        CloudNotebook.schedule(ctx)
    }
    fun delete(ctx: Context) {
        copy(due = 0).schedule(ctx)
        JotringSpeech.delete(ctx, id)
    }
    fun schedule(ctx: Context) {
        val alarm = ctx.getSystemService(AlarmManager::class.java)
        val intent = Intent(ctx, ReminderAlert::class.java).setData(android.net.Uri.fromParts("jotring", id, null))
        val pending = PendingIntent.getBroadcast(ctx, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        alarm.cancel(pending)
        if (kind == Kind.REMINDER && due > System.currentTimeMillis() && !done) alarm.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, due, pending)
    }
    companion object {
        fun load(ctx: Context, id: String): Entry? {
            val value = ctx.book().getString("note.$id", null) ?: return null
            val obj = JSONObject(value)
            return Entry(id, obj.getLong("time"), obj.getString("text"), Kind.valueOf(obj.getString("kind")), obj.optBoolean("done"), obj.optLong("due"), obj.optString("dictationTarget").ifEmpty { null }, obj.optString("imageDescription").ifEmpty { null }, obj.optString("savedSummary").ifEmpty { null })
        }
        fun all(ctx: Context) = ctx.book().all.keys.filter { it.startsWith("note.") }.map { it.removePrefix("note.") }.filter { CloudNotebook.visible(ctx, it) }.mapNotNull { load(ctx, it) }.sortedByDescending { it.time }
    }
}

class ReminderAlert : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED) {
            Entry.all(context).filter { it.kind == Kind.REMINDER && !it.done }.forEach { it.schedule(context) }
            return
        }
        val entry = Entry.load(context, intent.data?.schemeSpecificPart ?: return) ?: return
        if (!CloudNotebook.visible(context, entry.id) || entry.done || entry.kind != Kind.REMINDER) return
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel("jotring.reminders", "Reminders", NotificationManager.IMPORTANCE_DEFAULT))
        val launch = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return
        launch.putExtra("jotring.entry", entry.id)
        val open = PendingIntent.getActivity(context, entry.id.hashCode(), launch, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val notice = NotificationCompat.Builder(context, "jotring.reminders").setSmallIcon(android.R.drawable.ic_popup_reminder)
            .setContentTitle("Jotring reminder").setContentText(entry.text).setAutoCancel(true).setContentIntent(open).build()
        manager.notify(entry.id, 1, notice)
    }
}

internal object Secrets {
    @Synchronized private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val alias = "jotring.credentials"
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance("AES", "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        }.generateKey()
    }
    fun save(ctx: Context, name: String, value: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        val encoded = Base64.encodeToString(cipher.iv + cipher.doFinal(value.toByteArray()), Base64.NO_WRAP)
        check(ctx.getSharedPreferences("jotring.credentials", 0).edit().putString(name, encoded).commit())
    }
    fun read(ctx: Context, name: String): String? {
        val raw = ctx.getSharedPreferences("jotring.credentials", 0).getString(name, null) ?: return null
        return runCatching {
            val data = Base64.decode(raw, Base64.DEFAULT)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, data, 0, 12))
            cipher.doFinal(data, 12, data.size - 12).decodeToString()
        }.getOrNull()
    }
}
