package coredevices.pebble.services

import coredevices.util.CoreConfigFlow
import coredevices.util.models.CactusSTTMode
import io.rebble.libpebblecommon.voice.TranscriptionProvider
import io.rebble.libpebblecommon.voice.TranscriptionResult
import io.rebble.libpebblecommon.voice.VoiceEncoderInfo
import kotlinx.coroutines.flow.Flow

class STTRouter(
    private val hybrid: HybridTranscription,
    private val rebble: RebbleAsrTranscription,
    private val coreConfigFlow: CoreConfigFlow,
) : TranscriptionProvider {
    companion object {
        private val rebbleModes = setOf(
            CactusSTTMode.RebbleOnly,
            CactusSTTMode.RebbleFirst,
            CactusSTTMode.RebbleFallback,
        )
    }

    override suspend fun canServeSession(): Boolean {
        val mode = coreConfigFlow.value.sttConfig.mode
        return if (mode in rebbleModes) rebble.isAvailable() else hybrid.canServeSession()
    }

    @OptIn(ExperimentalUnsignedTypes::class)
    override suspend fun transcribe(
        encoderInfo: VoiceEncoderInfo,
        audioFrames: Flow<UByteArray>,
        isNotificationReply: Boolean
    ): TranscriptionResult {
        val mode = coreConfigFlow.value.sttConfig.mode
        return if (mode in rebbleModes) rebble.transcribe(encoderInfo, audioFrames, isNotificationReply)
        else hybrid.transcribe(encoderInfo, audioFrames, isNotificationReply)
    }
}
