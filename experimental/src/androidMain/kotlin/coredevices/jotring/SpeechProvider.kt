package coredevices.jotring

import android.content.Context
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.*
import java.io.File
import java.io.IOException
import java.net.URL
import java.util.UUID
import javax.net.ssl.HttpsURLConnection

internal enum class SpeechProvider(val key: String, val label: String, val model: String, private val endpoint: String) {
    Deepgram("deepgram", "Deepgram", "Nova-3", "https://api.deepgram.com/v1/listen?model=nova-3&language=en&smart_format=true&mip_opt_out=true"),
    AssemblyAI("assemblyai", "AssemblyAI", "Universal-3.6 Pro", "https://sync.assemblyai.com/v1/transcribe"),
    OnDevice("onDevice", "On this phone", "Cactus Whistle", "");

    class HttpFailure(val code: Int, message: String) : IOException(message)

    fun configured(ctx: Context) = this == OnDevice || Secrets.read(ctx, key) != null

    fun transcribe(ctx: Context, file: File): String {
        if (this == OnDevice) return Whistle.transcribe(ctx, file)
        val secret = Secrets.read(ctx, key) ?: throw IOException("Missing provider key")
        return transcribe(file, secret)
    }

    fun transcribe(
        file: File,
        secret: String,
        connect: (URL) -> HttpsURLConnection = { it.openConnection() as HttpsURLConnection }
    ): String {
        require(this != OnDevice)
        val conn = connect(URL(endpoint))
        try {
            conn.requestMethod = "POST"
            conn.doOutput = true
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 12_000
            conn.readTimeout = 90_000
            conn.setRequestProperty("Authorization", if (this == Deepgram) "Token $secret" else secret)
            val boundary = UUID.randomUUID().toString()
            val prefix: ByteArray
            val suffix: ByteArray
            if (this == AssemblyAI) {
                conn.setRequestProperty("X-AAI-Model", "universal-3-6-pro")
                conn.setRequestProperty("Content-Type", "multipart/form-data; boundary=$boundary")
                prefix = ("--$boundary\r\nContent-Disposition: form-data; name=\"config\"\r\nContent-Type: application/json\r\n\r\n" +
                    "{\"language_codes\":[\"en\"]}\r\n--$boundary\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"ring.wav\"\r\nContent-Type: audio/wav\r\n\r\n").toByteArray()
                suffix = "\r\n--$boundary--\r\n".toByteArray()
            } else {
                conn.setRequestProperty("Content-Type", "audio/wav")
                prefix = byteArrayOf()
                suffix = byteArrayOf()
            }
            conn.setFixedLengthStreamingMode(prefix.size + file.length() + suffix.size)
            conn.outputStream.use { out ->
                out.write(prefix)
                file.inputStream().use { it.copyTo(out) }
                out.write(suffix)
            }
            val code = conn.responseCode
            if (code !in 200..299) throw HttpFailure(code, "$label returned HTTP $code.")
            val result = Json.parseToJsonElement(conn.inputStream.bufferedReader().use { it.readText() }) as? JsonObject
            val transcript = when (this) {
                Deepgram -> {
                    val channels = (result?.get("results") as? JsonObject)?.get("channels") as? JsonArray
                    val alternatives = (channels?.firstOrNull() as? JsonObject)?.get("alternatives") as? JsonArray
                    (alternatives?.firstOrNull() as? JsonObject)?.get("transcript")
                }
                AssemblyAI -> result?.get("text")
                OnDevice -> error("Local transcription does not send HTTP requests")
            } as? JsonPrimitive
            if (transcript?.isString != true) throw SerializationException("Missing transcript")
            return transcript.content.trim()
        } finally { conn.disconnect() }
    }

    companion object {
        fun selected(ctx: Context) = entries.firstOrNull { it.key == ctx.book().getString("speech.provider", null) } ?: Deepgram
    }
}
