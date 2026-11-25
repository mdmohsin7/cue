package coredevices.jotring

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.test.*

class ChatAudioTest {
    @Test fun acceptsPcm16AndRejectsInvalidOrMisalignedSpeech() {
        val bytes = ByteBuffer.allocate(48).order(ByteOrder.LITTLE_ENDIAN)
        bytes.put("RIFF".toByteArray()).putInt(40).put("WAVEfmt ".toByteArray()).putInt(16)
            .putShort(1).putShort(1).putInt(16000).putInt(32000).putShort(2).putShort(16)
            .put("data".toByteArray()).putInt(4).putShort(-12).putShort(33)
        val file = File.createTempFile("spoken", ".wav")
        try {
            file.writeBytes(bytes.array())
            assertContentEquals(shortArrayOf(-12, 33), assertNotNull(WavSpeech.read(file)).samples)
            bytes.putInt(40, 12)
            file.writeBytes(bytes.array())
            assertNull(WavSpeech.read(file))
            bytes.putInt(40, 4).putShort(34, 8)
            file.writeBytes(bytes.array())
            assertNull(WavSpeech.read(file))
        } finally { file.delete() }
    }
}
