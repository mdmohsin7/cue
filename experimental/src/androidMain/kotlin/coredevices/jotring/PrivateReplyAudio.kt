package coredevices.jotring

import android.bluetooth.BluetoothClass
import android.bluetooth.BluetoothManager
import android.content.*
import android.media.*
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import androidx.annotation.Keep
import androidx.core.content.ContextCompat
import kotlinx.coroutines.*
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

@Keep internal object PrivateOutput {
    init { System.loadLibrary("jotring_reply") }
    external fun activeDevice(): Int
    external fun play(device: Int, pcm: ShortArray, rate: Int, channels: Int, gate: AtomicBoolean)
}

internal object PrivateReplyAudio {
    @Volatile private var live: AtomicBoolean? = null
    fun stop() { live?.set(false) }
    private fun privateDevice(ctx: Context, device: AudioDeviceInfo): Boolean = when (device.type) {
        AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES, AudioDeviceInfo.TYPE_USB_HEADSET,
        AudioDeviceInfo.TYPE_BLE_HEADSET, AudioDeviceInfo.TYPE_HEARING_AID -> true
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> Build.VERSION.SDK_INT >= 28 && runCatching {
            val bt = ctx.getSystemService(BluetoothManager::class.java).adapter.getRemoteDevice(device.address)
            bt.bluetoothClass?.deviceClass in setOf(BluetoothClass.Device.AUDIO_VIDEO_HEADPHONES, BluetoothClass.Device.AUDIO_VIDEO_WEARABLE_HEADSET)
        }.getOrDefault(false)
        else -> false
    }

    suspend fun read(ctx: Context, account: CloudAccount, answer: String) = withContext(Dispatchers.IO) {
        if (!ctx.book().getBoolean("chat.headphones.${account.owner}", true)) return@withContext
        val audio = ctx.getSystemService(AudioManager::class.java)
        fun devices() = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        if (!devices().any { privateDevice(ctx, it) }) return@withContext
        val route = PrivateOutput.activeDevice()
        fun exclusivelyPrivate(): Boolean {
            if (route <= 0 || devices().none { it.id == route && privateDevice(ctx, it) }) return false
            if (Build.VERSION.SDK_INT < 33) return true
            val media = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build()
            return audio.getAudioDevicesForAttributes(media).singleOrNull()?.id == route
        }
        if (!exclusivelyPrivate()) return@withContext
        val gate = AtomicBoolean(true)
        synchronized(CloudNotebook) {
            if (CloudAccount.read(ctx)?.scope != account.scope) return@withContext
            stop()
            live = gate
        }
        val noisy = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) { gate.set(false) }
        }
        val removed = object : AudioDeviceCallback() {
            override fun onAudioDevicesRemoved(devices: Array<out AudioDeviceInfo>) {
                if (devices.any { it.id == route }) gate.set(false)
            }
        }
        ContextCompat.registerReceiver(ctx, noisy, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY), ContextCompat.RECEIVER_NOT_EXPORTED)
        audio.registerAudioDeviceCallback(removed, Handler(Looper.getMainLooper()))
        val file = File.createTempFile("spoken-", ".wav", ctx.cacheDir)
        try {
            withTimeoutOrNull(35_000) { synthesize(ctx, answer, file) } ?: return@withContext
            if (!gate.get() || !exclusivelyPrivate() || PrivateOutput.activeDevice() != route) return@withContext
            val wav = WavSpeech.read(file) ?: return@withContext
            PrivateOutput.play(route, wav.samples, wav.rate, wav.channels, gate)
        } finally {
            gate.set(false)
            ctx.unregisterReceiver(noisy)
            audio.unregisterAudioDeviceCallback(removed)
            file.delete()
            synchronized(CloudNotebook) { if (live === gate) live = null }
        }
    }

    private suspend fun synthesize(ctx: Context, answer: String, file: File) {
        val initialized = CompletableDeferred<Int>()
        val tts = TextToSpeech(ctx.applicationContext) { initialized.complete(it) }
        try {
            if (initialized.await() != TextToSpeech.SUCCESS) return
            val voice = tts.voice?.takeUnless { it.isNetworkConnectionRequired }
                ?: tts.voices?.firstOrNull { !it.isNetworkConnectionRequired && it.locale.language == java.util.Locale.getDefault().language }
                ?: return
            if (tts.setVoice(voice) == TextToSpeech.ERROR) return
            val finished = CompletableDeferred<Unit>()
            tts.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(id: String?) = Unit
                override fun onDone(id: String?) { finished.complete(Unit) }
                @Deprecated("Deprecated in Java") override fun onError(id: String?) { finished.complete(Unit) }
            })
            if (tts.synthesizeToFile(answer.take(TextToSpeech.getMaxSpeechInputLength()), android.os.Bundle(), file,
                    UUID.randomUUID().toString()) == TextToSpeech.SUCCESS) finished.await()
        } finally { tts.stop(); tts.shutdown() }
    }
}

internal data class WavSpeech(val samples: ShortArray, val rate: Int, val channels: Int) {
    companion object {
        fun read(file: File): WavSpeech? {
            if (file.length() !in 44..24_000_000) return null
            val bytes = file.readBytes()
            fun tag(i: Int) = String(bytes, i, 4, Charsets.US_ASCII)
            if (tag(0) != "RIFF" || tag(8) != "WAVE") return null
            val data = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            var rate = 0
            var channels = 0
            var pos = 12
            while (pos <= bytes.size - 8) {
                val type = tag(pos)
                val size = data.getInt(pos+4)
                pos += 8
                if (size < 0 || size > bytes.size - pos) return null
                if (type == "fmt ") {
                    if (size < 16 || data.getShort(pos).toInt() != 1 || data.getShort(pos+14).toInt() != 16) return null
                    channels = data.getShort(pos+2).toInt()
                    rate = data.getInt(pos+4)
                } else if (type == "data" && size > 0 && channels in 1..2 && rate in 8000..96000 && size % (channels*2) == 0) {
                    data.position(pos)
                    val samples = ShortArray(size / 2)
                    data.asShortBuffer().get(samples)
                    return WavSpeech(samples, rate, channels)
                }
                pos += size + (size and 1)
            }
            return null
        }
    }
}
