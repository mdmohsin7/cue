package coredevices.jotring

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class SpellingTest {
    @Test fun remembersOnlyTheEditAndAppliesItOnce() {
        val rule = Spelling.suggestion("Send jot ring to Eric.", "Send Jotring to Eric.")!!
        val casing = Spelling.suggestion("ask eric", "ask Eric")!!
        assertEquals("Jotring, Ericson, Eric and Jotring.", Spelling.apply(listOf(rule, casing,
            Spelling("jotring", "unexpected")), "JOT RING, Ericson, eric and jot ring."))
        assertEquals("a jot. Ring", Spelling.apply(listOf(rule), "a jot. Ring"))
        assertNull(Spelling.suggestion("Learn see plus plus", "Learn C++"))
        assertNull(Spelling.suggestion("Hello!", "Hello."))
        assertNull(Spelling.suggestion("call Eric", "call Eric tomorrow"))
    }
}
