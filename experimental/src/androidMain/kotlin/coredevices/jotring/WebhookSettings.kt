package coredevices.jotring

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Link
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.VisualTransformation
import java.net.URI
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable
internal fun WebhookSettings() {
    val scope = rememberCoroutineScope()
    val focus = LocalFocusManager.current
    var editing by remember { mutableStateOf(true) }
    var confirmRemoval by remember { mutableStateOf(false) }
    var address by remember { mutableStateOf("") }
    var savedAddress by remember { mutableStateOf("") }
    var token by remember { mutableStateOf("") }
    var notice by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(true) }
    var ready by remember { mutableStateOf(false) }
    var loadAttempt by remember { mutableIntStateOf(0) }
    LaunchedEffect(loadAttempt) {
        try {
            savedAddress = jotringAgent.storedEndpoint()
            address = savedAddress
            editing = jotringAgent.title().isEmpty()
            ready = true
            notice = ""
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { notice = "Couldn’t load the saved webhook." }
        finally { busy = false }
    }
    fun update(remove: Boolean) {
        busy = true
        focus.clearFocus()
        scope.launch {
            try {
                if (remove) {
                    jotringAgent.disconnect()
                    address = ""
                } else {
                    jotringAgent.configure(address, token)
                    address = address.trim()
                }
                savedAddress = address
                token = ""
                editing = remove
                notice = ""
            } catch (e: CancellationException) { throw e }
            catch (e: IllegalArgumentException) { notice = e.message ?: "Check the URL and token." }
            catch (_: Exception) { notice = "Couldn’t update the webhook. Try again." }
            finally { busy = false }
        }
    }
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(top = 12.dp, bottom = 32.dp),
        verticalArrangement = Arrangement.spacedBy(20.dp)) {
        if (ready) {
            Column {
                SectionTitle("Destination")
                Panel {
                    if (editing) {
                        WebhookField("Webhook URL", address, { address = it; notice = "" }, busy, false)
                        HorizontalDivider(Modifier.padding(horizontal = 16.dp), color = colors.outlineVariant)
                        WebhookField("Bearer token (optional)", token, { token = it; notice = "" }, busy, true)
                    } else {
                        val host = remember(savedAddress) { runCatching { URI(savedAddress).host }.getOrNull() }
                        ControlRow(host ?: "Saved webhook", Icons.Outlined.Link, "Edit connection", opensScreen = true) {
                            editing = true
                        }
                    }
                }
                Text(if (editing && savedAddress.isNotEmpty() && address.trim() == savedAddress)
                        "Leave the token blank to keep the saved one."
                    else "Your endpoint receives the transcript in the JSON field “text”.",
                    Modifier.padding(top = 10.dp), style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
            }
            if (editing) {
                Button(enabled = !busy && address.isNotBlank(), modifier = Modifier.fillMaxWidth(),
                    onClick = { update(false) }) { Text("Save webhook") }
            }
            if (editing) {
                var expanded by remember { mutableStateOf("") }
                val links = androidx.compose.ui.platform.LocalUriHandler.current
                Column {
                    SectionTitle("Connect a personal agent")
                    Panel {
                        ControlRow("Grok Bot", Icons.Outlined.Link, opensScreen = false) {
                            expanded = if (expanded == "grok") "" else "grok"
                        }
                        if (expanded == "grok") {
                            Text("On desktop, ask your bot to create a webhook routine that acts on the text field. Paste its POST to URL and key here. Read the result in your bot’s chat.",
                                Modifier.padding(horizontal = 16.dp), style = MaterialTheme.typography.bodyMedium)
                            TextButton(onClick = { links.openUri("https://docs.x.ai/grok-bot/skills-routines-and-automations#webhooks") }) { Text("Grok Bot setup") }
                        }
                        HorizontalDivider(Modifier.padding(horizontal = 16.dp), color = colors.outlineVariant)
                        ControlRow("Claude Code", Icons.Outlined.Link, opensScreen = false) {
                            expanded = if (expanded == "claude") "" else "claude"
                        }
                        if (expanded == "claude") {
                            Text("Add an API trigger to a Claude Code routine. In its instructions, say how to use the incoming text. Paste its trigger URL and token here. Open the resulting Claude session from the note.",
                                Modifier.padding(horizontal = 16.dp), style = MaterialTheme.typography.bodyMedium)
                            TextButton(onClick = { links.openUri("https://code.claude.com/docs/en/routines#add-an-api-trigger") }) { Text("Claude Code setup") }
                        }
                    }
                }
            }
            if (savedAddress.isNotEmpty()) {
                TextButton(enabled = !busy, onClick = { confirmRemoval = true },
                    colors = ButtonDefaults.textButtonColors(contentColor = colors.error)) { Text("Remove webhook") }
            }
        } else if (busy) CircularProgressIndicator(Modifier.size(24.dp))
        if (notice.isNotEmpty()) Text(notice, color = colors.error)
        if (!ready && !busy) TextButton(onClick = { busy = true; loadAttempt++ }) { Text("Retry") }
    }
    if (confirmRemoval) AlertDialog(
        onDismissRequest = { confirmRemoval = false },
        title = { Text("Remove this webhook?") },
        confirmButton = { TextButton(onClick = { confirmRemoval = false; update(true) }) { Text("Remove", color = colors.error) } },
        dismissButton = { TextButton(onClick = { confirmRemoval = false }) { Text("Cancel") } }
    )
}

@Composable
private fun WebhookField(label: String, value: String, change: (String) -> Unit, busy: Boolean, secret: Boolean) {
    TextField(value, change, Modifier.fillMaxWidth(), enabled = !busy, singleLine = true,
        label = { Text(label) },
        placeholder = if (secret) null else { { Text("https://example.com/hook") } },
        keyboardOptions = KeyboardOptions(keyboardType = if (secret) KeyboardType.Password else KeyboardType.Uri),
        visualTransformation = if (secret) PasswordVisualTransformation() else VisualTransformation.None,
        colors = TextFieldDefaults.colors(
            focusedContainerColor = Color.Transparent, unfocusedContainerColor = Color.Transparent,
            focusedIndicatorColor = Color.Transparent, unfocusedIndicatorColor = Color.Transparent,
            disabledIndicatorColor = Color.Transparent
        ))
}
