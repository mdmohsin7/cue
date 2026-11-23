package coredevices.ring.service.recordings.button

import coredevices.ring.service.recordings.RecordingProcessingQueue
import coredevices.ring.storage.RecordingStorage
import coredevices.ring.storage.getRecordingsDataDirectory
import coredevices.ring.storage.getRecordingsCacheDirectory
import coredevices.ring.service.recordings.notebookSpeechWav
import coredevices.util.writeWavHeader
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.IO
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.io.buffered
import kotlinx.io.files.Path
import kotlinx.io.files.SystemFileSystem
import org.koin.mp.KoinPlatform
import platform.Foundation.NSNotificationCenter
import platform.Foundation.NSUserDefaults

actual fun indexDictationEnabled(): Boolean = true

internal actual fun directDictation(fileId: String, pressedAt: Long?, agentTarget: String?): RecordingOperation? =
    object : RecordingOperation {
        override suspend fun run(handle: RecordingProcessingQueue.TaskHandle?) = withContext(Dispatchers.IO) {
            val prefs = NSUserDefaults.standardUserDefaults
            requireNotNull(rawNotebookRecording(fileId)) { "Ring audio missing for $fileId" }
            val pressTime = (pressedAt ?: 0L) / 1000.0
            if (agentTarget != null) prefs.setObject(agentTarget, forKey = "voice.agent." + fileId)
            prefs.setDouble(pressTime, forKey = "voice.audio." + fileId)
            NSNotificationCenter.defaultCenter.postNotificationName("IndexVoiceAudioReady", pressTime)
        }
    }

private val notebookAudioLock = Mutex()

/** Rebuild an older note's WAV from its locally stored PCM and original sample rate. */
suspend fun localNotebookRecording(fileId: String): String? {
    val raw = rawNotebookRecording(fileId) ?: return null
    return notebookSpeechWav(raw, getRecordingsCacheDirectory()).toString()
}

private suspend fun rawNotebookRecording(fileId: String): Path? = withContext(Dispatchers.IO) {
    if (fileId.isBlank() || fileId.any { !it.isLetterOrDigit() && it !in "_-" }) return@withContext null
    notebookAudioLock.withLock {
        val directory = Path(getRecordingsDataDirectory(), "IndexVoiceAudio")
        val wav = Path(directory, "$fileId.wav")
        if (SystemFileSystem.exists(wav)) return@withLock wav
        SystemFileSystem.createDirectories(directory)
        val storage = KoinPlatform.getKoin().get<RecordingStorage>()
        val (source, meta) = storage.openCachedRecordingSource(fileId, useOriginalAudio = true)
            ?: storage.openCachedRecordingSource(fileId)
            ?: return@withLock null
        val temporary = Path(directory, "$fileId.part")
        source.use {
            SystemFileSystem.sink(temporary).buffered().use { sink ->
                sink.writeWavHeader(meta.cachedMetadata.sampleRate, meta.size.toInt())
                source.transferTo(sink)
            }
        }
        SystemFileSystem.atomicMove(temporary, wav)
        wav
    }
}
