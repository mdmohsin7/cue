package coredevices.jotring

import coredevices.ring.BuildKonfig
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.toggleable
import androidx.compose.ui.Alignment
import androidx.compose.ui.semantics.Role
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*
import java.text.DateFormat
import java.util.Date

@Composable internal fun AccountScreen(revision: Int, continueSetup: (() -> Unit)? = null, openRecall: () -> Unit) {
    val ctx = LocalContext.current
    val account = remember(CloudNotebook.active(ctx)) { CloudAccount.read(ctx) }
    val enabled = CloudNotebook.enabled(ctx)
    val scope = rememberCoroutineScope()
    var server by rememberSaveable { mutableStateOf(BuildKonfig.JOTRING_SERVER_URL) }
    var googleOpen by remember { mutableStateOf(false) }
    var chooseServer by rememberSaveable { mutableStateOf(false) }
    var serverDraft by rememberSaveable { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf("") }
    var confirm by remember { mutableStateOf(false) }
    var importExisting by remember { mutableStateOf(false) }
    val localCount = remember(revision, account?.owner) { if (account != null) CloudNotebook.importCount(ctx) else 0 }

    fun syncNotice() = if (ctx.book().contains("cloud.error")) "" else "Notebook is up to date."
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
            Text("Sign in to sync your notes and ask questions about them with Recall.", color = MaterialTheme.colorScheme.onSurfaceVariant)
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
            if (enabled) {
                Button(enabled = !busy, onClick = continueSetup) { Text("Continue") }
            } else {
                Text("Sync note text across your devices and use Recall. Your server can send text to its AI provider. Recordings stay on this phone.")
                if (localCount > 0) Row(Modifier.fillMaxWidth().toggleable(importExisting, role = Role.Checkbox) { importExisting = it },
                    verticalAlignment = Alignment.CenterVertically) {
                    Checkbox(importExisting, onCheckedChange = null)
                    Text("Include existing notes", Modifier.padding(start = 10.dp))
                }
                Button(enabled = !busy, onClick = { run {
                    withContext(Dispatchers.IO) { CloudNotebook.setEnabled(ctx, true, importExisting) }
                    CloudNotebook.sync(ctx, account)
                    continueSetup()
                } }) { Text("Enable sync and continue") }
                TextButton(enabled = !busy, onClick = continueSetup) { Text("Continue without sync") }
            }
        } else {
            Text(account.email, style = MaterialTheme.typography.titleLarge)
            if (account.server != BuildKonfig.JOTRING_SERVER_URL) {
                Text(android.net.Uri.parse(account.server).host.orEmpty(), color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Panel {
                ControlRow("Sync notebook", Icons.Outlined.Sync, if (enabled) "On · tap to pause" else "Off · choose to sync",
                    enabled = !busy) {
                    if (enabled) run { withContext(Dispatchers.IO) { CloudNotebook.setEnabled(ctx, false) } } else { importExisting = false; confirm = true }
                }
                if (enabled && localCount > 0) ControlRow("Import local notes", Icons.Outlined.Upload,
                    if (localCount == 1) "1 note on this phone" else "$localCount notes on this phone", enabled = !busy) {
                    importExisting = true; confirm = true
                }
                if (enabled) ControlRow("Sync now", Icons.Outlined.Refresh, enabled = !busy) {
                    run { CloudNotebook.sync(ctx, account); notice = syncNotice() }
                }
                ControlRow("Ask Jotring", Icons.Outlined.Search, "Recall from synced notes", opensScreen = true, click = openRecall)
            }
            ctx.book().getString("cloud.error", null)?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            TextButton(enabled = !busy, onClick = { run { CloudApi.signOut(ctx) } }) { Text("Sign out") }
            Text("Signing out hides this account’s synced notes on this phone until you sign in again.",
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (notice.isNotBlank()) Text(notice, style = MaterialTheme.typography.bodyMedium)
    }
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
    if (confirm && account != null) AlertDialog(onDismissRequest = { confirm = false },
        title = { Text(if (enabled) "Import local notes?" else "Sync this notebook?") },
        text = { Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(if (enabled) "Send $localCount local notes to ${account.email}. Audio stays on this phone."
                else "Sync new notes, edits, and deletions with ${account.email}. Audio stays on this phone. Recall can use the server’s AI provider.")
            if (!enabled && localCount > 0) Row(Modifier.fillMaxWidth().toggleable(importExisting, role = Role.Checkbox) {
                importExisting = it
            }, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Checkbox(importExisting, onCheckedChange = null)
                Text(if (localCount == 1) "Include 1 existing note" else "Include $localCount existing notes")
            }
        } },
        confirmButton = { TextButton(onClick = {
            confirm = false
            run {
                withContext(Dispatchers.IO) { CloudNotebook.setEnabled(ctx, true, importExisting) }
                CloudNotebook.sync(ctx, account)
                notice = syncNotice()
            }
        }) { Text(if (enabled) "Import" else "Enable sync") } },
        dismissButton = { TextButton(onClick = { confirm = false }) { Text("Cancel") } })
}

@Composable internal fun RecallScreen(revision: Int, configure: () -> Unit, openNote: (String) -> Unit) {
    val ctx = LocalContext.current
    val account = remember(CloudNotebook.active(ctx)) { CloudAccount.read(ctx) }
    val result = remember(revision, account?.scope) { Recall.saved(ctx) }
    var query by rememberSaveable(account?.scope) { mutableStateOf("") }
    var issue by remember { mutableStateOf("") }
    var asking by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(vertical = 16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)) {
        if (account == null) {
            Text("Ask about your synced notes", style = MaterialTheme.typography.headlineSmall)
            Button(onClick = configure) { Text("Connect an account") }
            return@Column
        }
        OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(), label = { Text("Ask about your notes") },
            minLines = 2, maxLines = 6)
        Button(onClick = {
            asking = true
            issue = ""
            scope.launch {
                try { Recall.ask(ctx, account, query); query = "" }
                catch (c: CancellationException) { throw c }
                catch (e: Exception) { issue = e.localizedMessage ?: "Couldn’t get an answer." }
                finally { asking = false }
            }
        }, enabled = !asking && query.isNotBlank()) { Text(if (asking) "Asking…" else "Ask") }
        if (!CloudNotebook.enabled(ctx)) TextButton(onClick = configure) { Text("Set up sync for this phone") }
        if (issue.isNotBlank()) Text(issue, color = MaterialTheme.colorScheme.error)
        if (result != null) {
            Text(result.getString("query"), style = MaterialTheme.typography.titleMedium)
            Panel { Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                SelectionContainer { Text(result.getString("answer"), style = MaterialTheme.typography.bodyLarge) }
                TextButton(onClick = {
                    ctx.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Jotring", result.getString("answer")))
                }) { Text("Copy answer") }
            } }
            val sources = result.getJSONArray("sources")
            if (sources.length() > 0) {
                SectionTitle("Source notes")
                Panel {
                    for (i in 0 until sources.length()) {
                        val source = sources.getJSONObject(i)
                        val local = CloudNotebook.localSourceId(ctx, account, source.getString("id"))
                        val date = DateFormat.getDateInstance().format(Date(source.getLong("created_at")))
                        if (local != null) ControlRow(date, Icons.Outlined.Description, source.getString("text"), opensScreen = true) { openNote(local) }
                        else Column(Modifier.padding(16.dp)) {
                            Text(date, style = MaterialTheme.typography.labelMedium)
                            Text(source.getString("text"))
                        }
                    }
                }
            }
        }
    }
}
