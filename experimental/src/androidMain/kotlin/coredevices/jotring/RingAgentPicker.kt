package coredevices.jotring

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

internal fun androidGestureLabel(title: String) = if (title == "Ask Jotring") "Chat with Jotring" else title

@Composable internal fun RingAgentPicker(openWebhook: () -> Unit, accountSettings: () -> Unit) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var account by remember { mutableStateOf<CloudAccount?>(null) }
    var webhook by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(true) }
    var issue by remember { mutableStateOf("") }
    val notificationPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { }
    LaunchedEffect(Unit) {
        try {
            account = CloudAccount.read(ctx)
            webhook = jotringAgent.title().isNotEmpty()
            selected = androidGestureLabel(jotringAgent.gestureTitle())
        } catch (c: CancellationException) { throw c }
        catch (_: Exception) { issue = "Couldn’t load this shortcut." }
        finally { busy = false }
    }
    fun pick(label: String) {
        if (label == "Chat with Jotring" && account == null) { accountSettings(); return }
        if (label == "Webhook" && !webhook) { openWebhook(); return }
        busy = true
        scope.launch {
            try {
                if (label == "Chat with Jotring") jotringAgent.setAskGesture(requireNotNull(account).scope)
                else jotringAgent.setGesture(label == "Webhook")
                if (label == "Chat with Jotring" && Build.VERSION.SDK_INT >= 33 &&
                    ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                    notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
                }
                selected = label
                issue = ""
            } catch (c: CancellationException) { throw c }
            catch (_: Exception) { issue = "Couldn’t save this shortcut." }
            finally { busy = false }
        }
    }
    Column(Modifier.fillMaxWidth().padding(vertical = 16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        SectionTitle("Ring shortcut")
        Panel { Column(Modifier.selectableGroup()) {
            listOf("Chat with Jotring", "Webhook", "Off").forEach { name ->
                val detail = when (name) {
                    "Chat with Jotring" -> if (account == null) "Connect an account" else "Continue your conversation with the ring"
                    "Webhook" -> if (webhook) "Send the transcript to your endpoint" else "Set up an endpoint"
                    else -> null
                }
                Row(Modifier.fillMaxWidth().selectable(selected == name, enabled = !busy, role = Role.RadioButton) { pick(name) }
                    .heightIn(min = 56.dp).padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    RadioButton(selected = selected == name, onClick = null)
                    Column { Text(name); if (detail != null) Text(detail, style = MaterialTheme.typography.bodySmall) }
                }
            }
        } }
        if (webhook) ControlRow("Webhook settings", Icons.Outlined.Link, opensScreen = true, click = openWebhook)
        if (issue.isNotBlank()) Text(issue, color = MaterialTheme.colorScheme.error)
    }
}
