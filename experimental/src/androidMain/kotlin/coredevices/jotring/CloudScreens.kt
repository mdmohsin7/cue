package coredevices.jotring

import coredevices.ring.BuildKonfig
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.Image
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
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
    var busy by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf("") }
    if (account == null) {
        SignInPanel(if (continueSetup == null) "Your Jotring account" else "Welcome to Jotring",
            "Sign in to see your notes, lists, and reminders across devices.", continueSetup, notice)
        return
    }
    if (continueSetup != null) {
        LaunchedEffect(account.owner) { continueSetup() }
        return
    }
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
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(vertical = 16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Text(account.email, style = MaterialTheme.typography.titleLarge)
        if (account.server != BuildKonfig.JOTRING_SERVER_URL) {
            Text(android.net.Uri.parse(account.server).host.orEmpty(), color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        ctx.book().getString("cloud.error", null)?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        TextButton(enabled = !busy, onClick = { run { CloudApi.signOut(ctx) } }) { Text("Sign out") }
        Text("Signing out hides this account’s synced notes on this phone until you sign in again.",
            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (notice.isNotBlank()) Text(notice, style = MaterialTheme.typography.bodyMedium)
    }
}

@Composable internal fun SignInPanel(title: String, detail: String, skip: (() -> Unit)? = null, accountNotice: String = "") {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val defaultServer = BuildKonfig.JOTRING_SERVER_URL
    var server by remember { mutableStateOf(ctx.book().getString("login.server", null) ?: defaultServer) }
    var chooseServer by rememberSaveable { mutableStateOf(false) }
    var serverDraft by rememberSaveable { mutableStateOf("") }
    var pending by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf("") }
    fun useServer(address: String) {
        server = address
        ctx.book().edit().putString("login.server", address.takeUnless { it == defaultServer }).apply()
        chooseServer = false
        notice = ""
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle) {
        var leftForBrowser = false
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE && pending) leftForBrowser = true
            if (event == Lifecycle.Event.ON_RESUME && leftForBrowser) {
                leftForBrowser = false
                GoogleLogin.browserReturned()
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
            val compact = maxHeight < 260.dp
            Column(Modifier.widthIn(max = 360.dp).verticalScroll(rememberScrollState()).padding(horizontal = 24.dp, vertical = 8.dp),
                horizontalAlignment = Alignment.CenterHorizontally) {
                if (!compact) {
                    Image(painterResource(coredevices.ring.R.drawable.jotring_mark), null,
                        Modifier.size(84.dp).clip(RoundedCornerShape(24.dp)))
                    Spacer(Modifier.height(20.dp))
                }
                Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineLarge,
                    fontWeight = FontWeight.Medium, textAlign = TextAlign.Center)
                Spacer(Modifier.height(10.dp))
                Text(detail, style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center)
            }
        }
        Column(Modifier.widthIn(max = 400.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 8.dp),
            horizontalAlignment = Alignment.CenterHorizontally) {
            val message = notice.ifBlank { accountNotice }
            if (message.isNotEmpty()) Text(message, Modifier.padding(bottom = 8.dp), color = MaterialTheme.colorScheme.error)
            Button(onClick = {
                if (pending) return@Button
                if (server.isBlank()) { serverDraft = ""; chooseServer = true; return@Button }
                pending = true
                notice = ""
                scope.launch {
                    try { GoogleLogin.signIn(ctx, server) }
                    catch (cancel: CancellationException) { throw cancel }
                    catch (error: Exception) { notice = error.localizedMessage ?: "Couldn’t sign in. Try again." }
                    finally { pending = false }
                }
            }, enabled = !pending, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)) {
                Text(if (pending) "Signing in…" else if (server.isBlank()) "Choose a server" else "Continue with Google",
                    style = MaterialTheme.typography.titleMedium)
            }
            if (skip != null) TextButton(enabled = !pending, onClick = skip) { Text("Continue without an account") }
            TextButton(enabled = !pending, onClick = {
                serverDraft = if (server == defaultServer) "" else server
                chooseServer = true
            }) { Text(if (server == defaultServer) "Use a self-hosted server" else "Server · " + android.net.Uri.parse(server).host) }
        }
    }
    if (chooseServer) {
        val origin = runCatching { CloudApi.origin(serverDraft) }.getOrNull()
        AlertDialog(onDismissRequest = { chooseServer = false }, title = { Text("Self-hosted server") },
            text = { Column {
                OutlinedTextField(serverDraft, { serverDraft = it }, label = { Text("Server address") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
                if (BuildKonfig.JOTRING_SERVER_URL.isNotEmpty() && server != BuildKonfig.JOTRING_SERVER_URL) {
                    TextButton(onClick = { useServer(defaultServer) }) { Text("Use Jotring Cloud") }
                }
            } },
            confirmButton = { TextButton(enabled = origin != null, onClick = { if (origin != null) { useServer(origin) } }) { Text("Use server") } },
            dismissButton = { TextButton(onClick = { chooseServer = false }) { Text("Cancel") } })
    }

}
