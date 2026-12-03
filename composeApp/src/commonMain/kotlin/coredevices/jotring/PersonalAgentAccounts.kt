package coredevices.jotring

import CoreNav
import NoOpCoreNav
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.foundation.selection.toggleable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp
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
fun PersonalAgentAccounts(scope: String, horizontalInset: Dp = 0.dp) {
    val catalog = koinInject<DestinationCatalog>()
    var attempt by remember { mutableIntStateOf(0) }
    val items by key(attempt) { remember(catalog) { catalog.items(IntegrationSupport.Agent) }.collectAsState(null) }
    var connecting by remember { mutableStateOf<Uuid?>(null) }
    var page by remember { mutableStateOf<Pair<Uuid, String>?>(null) }
    val installer = rememberStorePluginInstaller(catalog::reviewInstall, catalog::install) { id, title ->
        connecting = id
        page = id to title
    }
    LaunchedEffect(catalog) { catalog.refresh() }
    val available = items?.mapNotNull { item ->
        val uuid = when (item) {
            is DestinationItem.InStore -> item.plugin.pluginUuid
            is DestinationItem.Installed -> (item.provider as? PblPluginIntegrationProvider)?.pluginUuid
        }
        uuid?.takeIf { spokenAgents.supports(it.toString()) }?.let { item to it }
    }
    val colors = MaterialTheme.colorScheme
    Box(Modifier.fillMaxSize().padding(horizontal = horizontalInset), contentAlignment = Alignment.Center) {
        when {
            available == null -> Column(horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 2.dp)
                Text("Loading accounts…", style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
            }
            available.isEmpty() -> Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Text("Couldn’t load agent accounts.", style = MaterialTheme.typography.bodyLarge)
                TextButton(onClick = { attempt++; catalog.refresh() }) { Text("Try again") }
            }
            else -> Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(vertical = 16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text("Start a note with the agent’s name. Try “Claude, draft a reply.”",
                    Modifier.padding(horizontal = 4.dp), style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
                AgentGroup {
                    available.forEachIndexed { index, (item, uuid) ->
                        if (index > 0) HorizontalDivider(Modifier.padding(start = 64.dp), color = colors.outlineVariant)
                        key(uuid, scope) {
                            var enabled by remember(item.isConnected) { mutableStateOf(spokenAgents.enabled(uuid.toString(), scope)) }
                            LaunchedEffect(item.isConnected, page, connecting) {
                                if (item.isConnected && page == null && connecting == uuid) {
                                    spokenAgents.setEnabled(uuid.toString(), true, scope)
                                    enabled = true
                                    connecting = null
                                }
                            }
                            AgentConnectionRow(item.title, catalog.iconFor(item), item.isConnected) {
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
                            if (item.isConnected) {
                                Row(Modifier.fillMaxWidth().toggleable(value = enabled, role = Role.Switch) {
                                    spokenAgents.setEnabled(uuid.toString(), it, scope)
                                    enabled = it
                                }.padding(start = 64.dp, end = 16.dp).heightIn(min = 48.dp),
                                    verticalAlignment = Alignment.CenterVertically) {
                                    Text("Address by name", Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
                                    Switch(checked = enabled, onCheckedChange = null, colors = SwitchDefaults.colors(
                                        checkedTrackColor = colors.secondary, checkedThumbColor = colors.onSecondary))
                                }
                            }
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
                WatchappSettingsScreen(nav, uuid.toString(), title, singleTitle = true,
                    bundledPageLayout = ::agentSettingsLayout)
            }
        }
    }
}
