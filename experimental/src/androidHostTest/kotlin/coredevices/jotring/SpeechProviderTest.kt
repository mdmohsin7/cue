package coredevices.jotring

import java.io.ByteArrayOutputStream
import java.io.File
import java.net.URL
import java.security.cert.Certificate
import javax.net.ssl.HttpsURLConnection
import kotlin.test.*

class SpeechProviderTest {
    private class Response(url: URL, val reply: String) : HttpsURLConnection(url) {
        val sent = ByteArrayOutputStream()
        override fun getInputStream() = reply.byteInputStream()
        override fun getOutputStream() = sent
        override fun getResponseCode() = 200
        override fun disconnect() {}
        override fun usingProxy() = false
        override fun connect() {}
        override fun getCipherSuite() = "test"
        override fun getLocalCertificates(): Array<Certificate>? = null
        override fun getServerCertificates() = emptyArray<Certificate>()
    }

    @Test fun localProviderNeverOpensACloudConnection() {
        assertFailsWith<IllegalArgumentException> {
            SpeechProvider.OnDevice.transcribe(File("unused"), "") { fail("Opened a network connection") }
        }
    }

    @Test fun sendsWaveformToSelectedServiceWithItsOwnWireFormat() {
        val file = File.createTempFile("jotring-wave", ".wav")
        try {
            val payload = byteArrayOf(0, 1, 2, -1, 5)
            file.writeBytes(payload)
            for (provider in listOf(SpeechProvider.Deepgram, SpeechProvider.AssemblyAI)) {
                lateinit var request: Response
                val answer = provider.transcribe(file, "sample") { url ->
                    val body = if (provider == SpeechProvider.Deepgram)
                        """{"results":{"channels":[{"alternatives":[{"transcript":" notebook "}]}]}}""" else """{"text":" notebook "}"""
                    Response(url, body).also { request = it }
                }
                assertEquals("notebook", answer)
                assertFalse(request.instanceFollowRedirects)
                if (provider == SpeechProvider.Deepgram) {
                    assertEquals("api.deepgram.com", request.url.host)
                    assertEquals("Token sample", request.getRequestProperty("Authorization"))
                    assertContentEquals(payload,request.sent.toByteArray())
                } else {
                    assertEquals("https://sync.assemblyai.com/v1/transcribe", request.url.toString())
                    assertEquals("sample", request.getRequestProperty("Authorization"))
                    assertEquals("universal-3-6-pro",request.getRequestProperty("X-AAI-Model"))
                    val wire = request.sent.toString("ISO-8859-1")
                    assertContains(wire, """{"language_codes":["en"]}""")
                    assertContains(wire, "name=\"audio\"; filename=\"ring.wav\"\r\nContent-Type: audio/wav\r\n\r\n" + payload.toString(Charsets.ISO_8859_1))
                    val boundary = request.getRequestProperty("Content-Type").substringAfter("boundary=")
                    assertTrue(wire.endsWith("--$boundary--\r\n"))
                }
            }
        } finally { file.delete() }
    }
}
