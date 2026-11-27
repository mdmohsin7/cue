package coredevices.jotring

import android.content.Context
import androidx.annotation.Keep
import kotlinx.serialization.json.*
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder

@Keep
internal object Whistle {
    private external fun load(model: ByteArray)
    private external fun recognize(audio: FloatArray, keywords: ByteArray): ByteArray
    private var ready = false

    @Synchronized fun transcribe(ctx: Context, wav: File, keywords: String): String {
        if (!ready) {
            try {
                System.loadLibrary("jotring_whistle")
                ctx.assets.open("whistle.cact").use { load(it.readBytes()) }
            } catch (e: UnsatisfiedLinkError) {
                throw IOException("Whistle requires an ARM64 phone", e)
            }
            ready = true
        }
        val pcm = pcm16k(wav.readBytes())
        if (pcm.isEmpty()) return ""
        val result = Json.parseToJsonElement(recognize(pcm, keywords.encodeToByteArray()).decodeToString())
        return result.jsonObject.getValue("text").jsonPrimitive.content.trim()
    }

    // Input is the canonical mono PCM16 file produced by notebookSpeechWav.
    private fun pcm16k(data: ByteArray): FloatArray {
        val buf = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
        if (data.size < 44) throw IOException("Incomplete ring audio")
        val size = buf.getInt(40)
        val rate = buf.getInt(24)
        if (size != data.size - 44 || size % 2 != 0 || rate !in 8000..48000 ||
            buf.getShort(22).toInt() != 1 || buf.getShort(34).toInt() != 16) throw IOException("Invalid ring audio")
        val n = size / 2
        val count = (n.toLong() * 16000 / rate).toInt()
        if (count == 0) return FloatArray(0)
        // A quarter-second of silence gives Whistle context at both ends of short holds.
        val pad = if (count < 24000) 4000 else 0
        val pcm = FloatArray(count + 2 * pad)
        for (i in 0 until count) {
            val position = i.toDouble() * rate / 16000
            val j = position.toInt()
            val a = buf.getShort(44 + 2 * j)
            val b = buf.getShort(44 + 2 * minOf(j + 1, n - 1))
            pcm[i + pad] = ((a + (b - a) * (position - j)) / 32768).toFloat()
        }
        return pcm
    }
}
