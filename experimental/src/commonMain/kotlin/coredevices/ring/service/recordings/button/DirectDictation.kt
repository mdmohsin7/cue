package coredevices.ring.service.recordings.button

internal expect fun directDictation(fileId: String, pressedAt: Long?, agentTarget: String? = null): RecordingOperation?

expect fun indexDictationEnabled(): Boolean
