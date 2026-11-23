package coredevices.ring.agent.localmodel

import coredevices.ring.agent.toolschema.localModelSchemaCheckpoint
import coredevices.ring.agent.builtin_servlets.reminders.CreateListTool
import coredevices.ring.agent.builtin_servlets.reminders.ListServlet
import coredevices.ring.agent.builtin_servlets.reminders.ListTool
import coredevices.util.CommonBuildKonfig
import kotlin.test.Test
import kotlin.test.assertEquals

class LocalModelSchemaCheckpointTest {
    @Test
    fun checkpointIsForTheCurrentModel() {
        assertEquals(
            CommonBuildKonfig.CACTUS_LM_WEIGHTS_VERSION,
            localModelSchemaCheckpoint.modelVersion,
            "No checkpoint was generated for the current model version",
        )
    }

    @Test
    fun listToolsAreServedByTheListServlet() {
        val listTools = setOf(ListTool.TOOL_NAME, CreateListTool.TOOL_NAME)

        assertEquals(
            listTools.associateWith { ListServlet.NAME },
            localModelSchemaCheckpoint.tools.filter { it.name in listTools }.associate { it.name to it.servlet },
        )
    }

}
