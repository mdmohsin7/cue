package coredevices.jotring

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Link
import androidx.compose.ui.semantics.Role
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable
internal fun RingAgentPicker(openWebhook: () -> Unit) {
    val scope = rememberCoroutineScope()
    var configured by remember { mutableStateOf(false) }
    var enabled by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(true) }
    var issue by remember { mutableStateOf("") }
    LaunchedEffect(Unit) {
        try {
            configured = jotringAgent.title().isNotEmpty()
            enabled = jotringAgent.gestureEnabled()
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { issue = "Couldn’t load the webhook." }
        finally { busy = false }
    }
    fun toggle(newValue: Boolean) {
        busy = true
        scope.launch {
            try {
                jotringAgent.setGesture(newValue)
                enabled = newValue
                issue = ""
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { issue = "Couldn’t save this shortcut. Try again." }
            finally { busy = false }
        }
    }
    Column(Modifier.fillMaxWidth().padding(top = 12.dp)) {
        SectionTitle("Ring shortcut")
        Panel {
            if (configured) {
                Row(Modifier.fillMaxWidth().toggleable(value = enabled, enabled = !busy, role = Role.Switch,
                    onValueChange = ::toggle).heightIn(min = 56.dp).padding(horizontal = 16.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    Text("Send to webhook", Modifier.weight(1f))
                    Switch(checked = enabled, enabled = !busy, onCheckedChange = null)
                }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
            }
            ControlRow(if (configured) "Webhook settings" else "Set up webhook", Icons.Outlined.Link,
                enabled = !busy, opensScreen = true, click = openWebhook)
        }
        Text("Click once, then hold the ring to send what you say to your webhook.",
            Modifier.padding(top = 10.dp), style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (issue.isNotEmpty()) Text(issue, color = MaterialTheme.colorScheme.error)
    }
}
