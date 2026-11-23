package coredevices.pebble.config

import io.rebble.libpebblecommon.connection.FakeLibPebble
import io.rebble.libpebblecommon.connection.LibPebble
import io.rebble.libpebblecommon.plugin.ConfigMessageTarget
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals

class RingOnlyConfigSessionTest {
    @Test
    fun installedPluginBecomesReadyWithoutAWatchList() = runTest {
        val plugin = object : ConfigMessageTarget {
            override val configMessages = emptyFlow<String>()
            override suspend fun onConfigMessage(json: String): String? = null
        }
        val host = object : LibPebble by FakeLibPebble() {
            override val watches = emptyFlow<Nothing>()
            override fun configMessageTarget(pluginUuid: String) = plugin
        }
        val session = ConfigPageSessions(host).sessionsFor("agent", "Agent").first()
        val ready = mutableListOf<String>()
        session.open { ready.add(it) }
        assertEquals(listOf(ConfigScriptIds.PLUGIN), ready)
    }
}
