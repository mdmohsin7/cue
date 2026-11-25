package coredevices.jotring

import kotlin.test.Test
import kotlin.test.assertEquals

class SpeechProviderTest {
    @Test fun preservesTheCurrentChoiceAndKeepsLegacyAudioLocal() {
        for (stored in listOf("deepgram", "assemblyai", null, "unknown"))
            assertEquals(SpeechProvider.OnDevice, SpeechProvider.selection(stored))
        for (provider in SpeechProvider.entries)
            assertEquals(provider, SpeechProvider.selection(provider.key))
    }
}
