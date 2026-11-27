package coredevices.jotring

import CoreNav
import NoOpCoreNav
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import coredevices.pebble.ui.WatchappSettingsScreen
import coredevices.ring.agent.integrations.providers.IntegrationSupport
import coredevices.ring.agent.pebble_plugin.PblPluginIntegrationProvider
import coredevices.ring.ui.screens.settings.rememberStorePluginInstaller
import coredevices.ring.ui.viewmodel.DestinationCatalog
import coredevices.ring.ui.viewmodel.DestinationItem
import coredevices.ring.ui.viewmodel.isConnected
import org.koin.compose.koinInject
import kotlin.uuid.Uuid

@Composable
fun PersonalAgentAccounts(scope: String) {
    val catalog = koinInject<DestinationCatalog>()
    var attempt by remember { mutableIntStateOf(0) }
    val items by remember(catalog, attempt) { catalog.items(IntegrationSupport.Agent) }.collectAsState(null)
    var connecting by remember { mutableStateOf<Uuid?>(null) }
    var page by remember { mutableStateOf<Pair<Uuid, String>?>(null) }
    val installer = rememberStorePluginInstaller(catalog::reviewInstall, catalog::install) { id, title ->
        connecting = id
        page = id to title
    }
    LaunchedEffect(catalog) { catalog.refresh() }
    Surface(modifier = Modifier.fillMaxSize()) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text("Connect an account, then start a ring note with its name. For example, “Grok Bot, check my schedule.”", style = MaterialTheme.typography.bodyMedium)
            val available = items?.mapNotNull { item ->
                val uuid = when (item) {
                    is DestinationItem.InStore -> item.plugin.pluginUuid
                    is DestinationItem.Installed -> (item.provider as? PblPluginIntegrationProvider)?.pluginUuid
                }
                uuid?.takeIf { spokenAgents.supports(it.toString()) }?.let { item to it }
            }
            when {
                available == null -> CircularProgressIndicator()
                available.isEmpty() -> {
                    Text("Agent plugins couldn’t be loaded.")
                    TextButton(onClick = { attempt++; catalog.refresh() }) { Text("Retry") }
                }
                else -> available.forEach { (item, uuid) ->
                    key(uuid, scope) {
                        var enabled by remember(item.isConnected) { mutableStateOf(spokenAgents.enabled(uuid.toString(), scope)) }
                        LaunchedEffect(item.isConnected, page, connecting) {
                            if (item.isConnected && page == null && connecting == uuid) {
                                spokenAgents.setEnabled(uuid.toString(), true, scope)
                                enabled = true
                                connecting = null
                            }
                        }
                        AgentGroup {
                            AgentConnectionRow(item.title, catalog.iconFor(item), item.isConnected, true) {
                                when (item) {
                                    is DestinationItem.InStore -> installer.install(item.plugin)
                                    is DestinationItem.Installed -> {
                                        if (!item.connected || enabled) connecting = uuid
                                        spokenAgents.setEnabled(uuid.toString(), false, scope)
                                        enabled = false
                                        page = uuid to item.title
                                    }
                                }
                            }
                            if (item.isConnected) ListItem(headlineContent = { Text("Address by name") }, trailingContent = {
                                Switch(checked = enabled, onCheckedChange = {
                                    spokenAgents.setEnabled(uuid.toString(), it, scope)
                                    enabled = it
                                })
                            })
                        }
                    }
                }
            }
        }
    }
    installer.Dialogs { plugin, review, answer -> AgentAccessSheet(plugin, review, answer) }
    page?.let { (uuid, title) ->
        val close = { page = null; catalog.refresh() }
        Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
            Surface(Modifier.fillMaxSize().safeDrawingPadding()) {
                val nav = remember(uuid) { object : CoreNav by NoOpCoreNav { override fun goBack() = close() } }
                WatchappSettingsScreen(nav, uuid.toString(), title, singleTitle = true)
            }
        }
    }
}
