package coredevices.jotring

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class CloudOriginTest {
    @Test fun canonicalizesServerIdentityAcrossSignIns() {
        assertEquals("https://notes.example", CloudApi.origin(" HTTPS://NOTES.example:443/ "))
        assertEquals("https://notes.example:444", CloudApi.origin("https://notes.example:444/"))
        assertEquals("http://127.0.0.1:3211", CloudApi.origin("http://127.0.0.1:3211/"))
    }

    @Test fun bearerSessionsUseHttpsOutsideLocalDevelopment() {
        listOf("http://notes.example", "http://127.0.0.1.example", "https://user@notes.example",
            "https://notes.example/account", "https://notes.example?token=x", "https://notes.example#part",
            "https://notes.example:65536", "https://notes.example:0").forEach {
            assertFailsWith<IllegalArgumentException> { CloudApi.origin(it) }
        }
    }
}
