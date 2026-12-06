package coredevices.jotring

import android.content.Context
import java.io.File
import java.io.IOException
import java.net.URL

internal enum class SpeechProvider(val key: String, val label: String, val model: String) {
    Hosted("hosted", "Cue Cloud", "Hosted transcription"),
    OnDevice("onDevice", "On this phone", "Cactus Whistle");

    class HttpFailure(val code: Int, message: String) : IOException(message)

    fun configured(ctx: Context) = when (this) {
        Hosted -> CloudAccount.read(ctx) != null
        OnDevice -> true
    }

    fun transcribe(ctx: Context, file: File, owner: String? = Vocabulary.scope(ctx)): String {
        if (this == Hosted) return hosted(ctx, file, owner).getString("text")
        val rules = Vocabulary.rules(ctx, owner)
        val keywords = rules.sortedByDescending { it.updated }.map { it.spelling }
            .filter { it.isNotBlank() }.distinct().take(20).joinToString("\n")
        return Spelling.apply(rules, Whistle.transcribe(ctx, file, keywords))
    }

    fun hosted(ctx: Context, file: File, owner: String?, notebookId: String? = null, recordedAt: Long = 0): org.json.JSONObject {
        val account = CloudAccount.read(ctx)?.takeIf { it.owner == owner } ?: throw IOException("Sign in to use hosted transcription.")
        val conn = URL(account.server + "/v1/audio").openConnection() as java.net.HttpURLConnection
        try {
            conn.requestMethod = "POST"
            conn.instanceFollowRedirects = false
            conn.doOutput = true
            conn.connectTimeout = 12000
            conn.readTimeout = 120000
            conn.setRequestProperty("Content-Type", "audio/wav")
            conn.setRequestProperty("Authorization", "Bearer " + account.token)
            conn.setRequestProperty("X-Jotring-Destination", if (notebookId == null) "text" else "notebook")
            if (notebookId != null) {
                conn.setRequestProperty("X-Cue-Calendar-Device", CaptureCalendar.device(ctx))
                conn.setRequestProperty("Prefer", "respond-async")
                conn.setRequestProperty("X-Jotring-Recording", notebookId)
                conn.setRequestProperty("X-Jotring-Recorded-At", recordedAt.toString())
                conn.setRequestProperty("X-Jotring-Timezone", java.util.TimeZone.getDefault().id)
            }
            conn.setFixedLengthStreamingMode(file.length())
            conn.outputStream.use { out -> file.inputStream().use { it.copyTo(out) } }
            val status = conn.responseCode
            if (status !in 200..299) {
                val detail = runCatching { conn.errorStream?.bufferedReader()?.use { org.json.JSONObject(it.readText()).getString("error") } }.getOrNull()
                throw HttpFailure(status, detail ?: "Hosted transcription returned HTTP $status.")
            }
            if (CloudAccount.read(ctx)?.scope != account.scope) throw IOException("The signed-in account changed.")
            return org.json.JSONObject(conn.inputStream.bufferedReader().use { it.readText() })
        } finally { conn.disconnect() }
    }

    companion object {
        fun selection(stored: String?) = entries.firstOrNull { it.key == stored } ?: OnDevice
        fun selected(ctx: Context) = selection(ctx.book().getString("speech.provider", null))
    }
}
