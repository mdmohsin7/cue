package coredevices.ring.service.recordings.button

import coredevices.ring.service.recordings.RecordingProcessingQueue
import coredevices.ring.storage.RecordingStorage
import coredevices.util.writeWavHeader
import coredevices.jotring.book
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.IO
import kotlinx.coroutines.withContext
import kotlinx.io.buffered
import kotlinx.io.files.Path
import kotlinx.io.files.SystemFileSystem
import org.koin.core.component.KoinComponent
import org.koin.core.component.get
actual fun indexDictationEnabled(): Boolean = true

internal actual fun directDictation(fileId: String, pressedAt: Long?, agentTarget: String?): RecordingOperation? =
    object : RecordingOperation, KoinComponent {
        override suspend fun run(handle: RecordingProcessingQueue.TaskHandle?) = withContext(Dispatchers.IO) {
            val context = get<android.content.Context>()
            if (context.book().getBoolean("removed.$fileId", false)) return@withContext
            val storage = get<RecordingStorage>()
            val directory = Path(context.noBackupFilesDir.absolutePath, "JotringAudio")
            SystemFileSystem.createDirectories(directory)
            val (source, meta) = storage.openCachedRecordingSource(fileId, useOriginalAudio = true)
                ?: storage.openCachedRecordingSource(fileId)
                ?: error("Ring audio missing for " + fileId)
            if (agentTarget != null) check(context.book().edit().putString("agent.$fileId", agentTarget).commit())
            val temporary = Path(directory, fileId + ".part")
            source.use {
                SystemFileSystem.sink(temporary).buffered().use { sink ->
                    sink.writeWavHeader(meta.cachedMetadata.sampleRate, meta.size.toInt())
                    source.transferTo(sink)
                }
            }
            SystemFileSystem.atomicMove(temporary, Path(directory, fileId + ".wav"))
            coredevices.jotring.JotringSpeech.enqueue(context, fileId, pressedAt ?: 0L)
        }
    }
