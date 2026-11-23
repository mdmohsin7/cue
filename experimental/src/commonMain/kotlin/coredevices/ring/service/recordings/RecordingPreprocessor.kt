package coredevices.ring.service.recordings

import coredevices.ring.storage.RecordingStorage
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.IO
import kotlinx.coroutines.withContext
import kotlinx.io.Source
import kotlinx.io.readShortLe
import kotlinx.io.writeShortLe
import kotlin.math.sqrt

class RecordingPreprocessor(
    private val recordingStorage: RecordingStorage
) {
    companion object {
        // Target RMS level (~22% of Short.MAX_VALUE), representative of normal speech
        private const val TARGET_RMS = 7000.0
        // Maximum gain to avoid amplifying noise into fake speech
        private const val MAX_GAIN = 17f
        // Frames with RMS below this are considered silence and excluded from measurement
        private const val NOISE_FLOOR_RMS = 100.0

        internal fun prepareSamples(samples: ShortArray, sampleRate: Int) {
            ButterworthHighPassFilter(sampleRate, 30.0, order = 4).process(samples)
            val gain = computeGain(samples, sampleRate * 20 / 1000)
            for (i in samples.indices) {
                samples[i] = (samples[i] * gain).toInt()
                    .coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
            }
        }

        internal fun computeGain(samples: ShortArray, frameSize: Int): Float {
            // Compute RMS over voiced frames only (frames above the noise floor)
            var voicedSumOfSquares = 0.0
            var voicedSampleCount = 0L

            var offset = 0
            while (offset < samples.size) {
                val end = minOf(frameSize, samples.size - offset)

                // Compute frame RMS
                var frameSum = 0.0
                for (i in 0 until end) {
                    val s = samples[offset + i].toDouble()
                    frameSum += s * s
                }
                val frameRms = sqrt(frameSum / end)

                // Only include voiced frames in the overall measurement
                if (frameRms > NOISE_FLOOR_RMS) {
                    voicedSumOfSquares += frameSum
                    voicedSampleCount += end
                }
                offset += end
            }

            if (voicedSampleCount == 0L) return 1f // silence, don't amplify

            val voicedRms = sqrt(voicedSumOfSquares / voicedSampleCount)
            if (voicedRms < 1.0) return 1f

            val gain = (TARGET_RMS / voicedRms).toFloat().coerceAtMost(MAX_GAIN)
            // Don't attenuate — only boost
            return gain.coerceAtLeast(1f)
        }
    }

    suspend fun preprocess(fileId: String) = withContext(Dispatchers.IO) {
        // Read original (no processing) audio
        val (fileSource, info) = recordingStorage.openRecordingSource(fileId, useOriginalAudio = true)

        val allSamples = fileSource.use {
            readAllSamples(fileSource, info.size)
        }

        val rate = info.cachedMetadata.sampleRate
        withContext(Dispatchers.Default) { prepareSamples(allSamples, rate) }
        recordingStorage.openRecordingSink(fileId, rate, info.cachedMetadata.mimeType).use { sink ->
            for (sample in allSamples) sink.writeShortLe(sample)
        }
    }

    private fun readAllSamples(source: Source, size: Long): ShortArray {
        val count = (size / 2).toInt()
        return ShortArray(count) { source.readShortLe() }
    }
}