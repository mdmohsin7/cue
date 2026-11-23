package coredevices.ring.service.recordings

import coredevices.util.writeWavHeader
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.IO
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.io.buffered
import kotlinx.io.files.Path
import kotlinx.io.files.SystemFileSystem
import kotlinx.io.readIntLe
import kotlinx.io.readShortLe
import kotlinx.io.readString
import kotlinx.io.writeShortLe

internal const val NOTEBOOK_SPEECH_CACHE = "JotringPebbleAudioV1"
private val wavLock = Mutex()

/** Playback and dictation share a regenerable copy of the preserved recording. */
internal suspend fun notebookSpeechWav(original: Path, cache: Path): Path = withContext(Dispatchers.IO) {
    wavLock.withLock {
        val directory = Path(cache, NOTEBOOK_SPEECH_CACHE)
        val output = Path(directory, original.name)
        if (SystemFileSystem.exists(output)) return@withLock output
        SystemFileSystem.createDirectories(directory)
        val staging = Path(directory, original.name + ".part")
        try {
            // These files are written by our own writeWavHeader (mono PCM16).
            SystemFileSystem.source(original).buffered().use { src ->
                require(src.readString(4) == "RIFF")
                src.skip(4)
                require(src.readString(8) == "WAVEfmt " && src.readIntLe() == 16)
                require(src.readShortLe().toInt() == 1 && src.readShortLe().toInt() == 1)
                val rate = src.readIntLe()
                require(rate in 8000..48000 && src.readIntLe() == rate * 2)
                require(src.readShortLe().toInt() == 2 && src.readShortLe().toInt() == 16)
                require(src.readString(4) == "data")
                val size = src.readIntLe()
                require(size >= 0 && size % 2 == 0 && size.toLong() + 44 == SystemFileSystem.metadataOrNull(original)?.size)
                val samples = ShortArray(size / 2) { src.readShortLe() }
                RecordingPreprocessor.prepareSamples(samples, rate)
                SystemFileSystem.sink(staging).buffered().use { sink ->
                    sink.writeWavHeader(rate, size)
                    for (sample in samples) sink.writeShortLe(sample)
                }
            }
            SystemFileSystem.atomicMove(staging, output)
        } finally {
            SystemFileSystem.delete(staging, mustExist = false)
        }
        output
    }
}
