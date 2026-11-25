package coredevices.jotring

import coredevices.ring.BuildKonfig
import androidx.compose.foundation.layout.*
import androidx.compose.ui.Alignment
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*

@Composable internal fun AccountScreen(revision: Int, continueSetup: (() -> Unit)? = null) {
    val ctx = LocalContext.current
    val account = remember(CloudNotebook.active(ctx)) { CloudAccount.read(ctx) }
    val scope = rememberCoroutineScope()
    var server by rememberSaveable { mutableStateOf(BuildKonfig.JOTRING_SERVER_URL) }
    var googleOpen by remember { mutableStateOf(false) }
    var chooseServer by rememberSaveable { mutableStateOf(false) }
    var serverDraft by rememberSaveable { mutableStateOf("") }
    var showConnections by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf("") }

    fun run(action: suspend () -> Unit) {
        if (busy) return
        busy = true
        notice = ""
        scope.launch {
            try { action() }
            catch (cancel: CancellationException) { throw cancel }
            catch (error: Exception) { notice = error.localizedMessage ?: "Couldn’t reach this server." }
            finally { busy = false }
        }
    }
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState())
        .padding(horizontal = if (continueSetup == null) 0.dp else 24.dp, vertical = 16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp, if (continueSetup != null) Alignment.CenterVertically else Alignment.Top)) {
        if (account == null) {
            Text(if (continueSetup != null) "Welcome to Jotring" else "Sign in to Jotring", style = MaterialTheme.typography.headlineMedium)
            Text("Sign in to see your notes on all your devices. Recordings stay on this phone.", color = MaterialTheme.colorScheme.onSurfaceVariant)
            if (googleOpen) {
                TextButton(onClick = { GoogleLogin.cancel() }) { Text("Cancel Google sign-in") }
            } else {
                Button(modifier = Modifier.fillMaxWidth(), onClick = { run {
                    googleOpen = true
                    try { GoogleLogin.signIn(ctx, server) } finally { googleOpen = false }
                } }, enabled = !busy && server.isNotBlank()) { Text("Continue with Google") }
            }
            if (continueSetup != null) {
                TextButton(enabled = !busy, onClick = continueSetup) { Text("Continue without an account") }
            }
            TextButton(enabled = !busy, onClick = {
                serverDraft = if (server == BuildKonfig.JOTRING_SERVER_URL) "" else server
                chooseServer = true
            }) {
                Text(if (server.isEmpty() || server == BuildKonfig.JOTRING_SERVER_URL) "Use a self-hosted server" else "Server · " + android.net.Uri.parse(server).host)
            }
        } else if (continueSetup != null) {
            Text("Your notebook", style = MaterialTheme.typography.headlineMedium)
            Text(account.email, color = MaterialTheme.colorScheme.onSurfaceVariant)
            LaunchedEffect(account.owner) { continueSetup() }
        } else {
            Text(account.email, style = MaterialTheme.typography.titleLarge)
            if (account.server != BuildKonfig.JOTRING_SERVER_URL) {
                Text(android.net.Uri.parse(account.server).host.orEmpty(), color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            ctx.book().getString("cloud.error", null)?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            TextButton(onClick = { showConnections = true }) { Text("AI connections") }
            TextButton(enabled = !busy, onClick = { run { CloudApi.signOut(ctx) } }) { Text("Sign out") }
            Text("Signing out hides this account’s synced notes on this phone until you sign in again.",
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (notice.isNotBlank()) Text(notice, style = MaterialTheme.typography.bodyMedium)
    }
    if (showConnections && account != null) key(account.scope) { NotebookConnectionsDialog(account) { showConnections = false } }
    if (chooseServer) {
        val origin = runCatching { CloudApi.origin(serverDraft) }.getOrNull()
        AlertDialog(onDismissRequest = { chooseServer = false }, title = { Text("Self-hosted server") },
            text = { Column {
                OutlinedTextField(serverDraft, { serverDraft = it }, label = { Text("Server address") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
                if (BuildKonfig.JOTRING_SERVER_URL.isNotEmpty() && server != BuildKonfig.JOTRING_SERVER_URL) {
                    TextButton(onClick = { server = BuildKonfig.JOTRING_SERVER_URL; chooseServer = false; notice = "" }) { Text("Use Jotring Cloud") }
                }
            } },
            confirmButton = { TextButton(enabled = origin != null, onClick = { if (origin != null) { server = origin; chooseServer = false; notice = "" } }) { Text("Use server") } },
            dismissButton = { TextButton(onClick = { chooseServer = false }) { Text("Cancel") } })
    }

}
