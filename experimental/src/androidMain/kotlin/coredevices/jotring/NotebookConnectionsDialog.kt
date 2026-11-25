package coredevices.jotring

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.PersistableBundle
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.repeatOnLifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.*
import org.json.JSONObject

@Composable internal fun NotebookConnectionsDialog(account: CloudAccount, close: () -> Unit) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var connected by remember { mutableStateOf(emptySet<String>()) }
    var issuedFor by remember { mutableStateOf<String?>(null) }
    var pending by remember { mutableStateOf(emptySet<String>()) }
    var code by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf("") }
    var copied by remember { mutableStateOf("") }

    suspend fun update(action: String, provider: String? = null) {
        if (busy) return
        busy = true
        try {
            val result = withContext(Dispatchers.IO) { CloudApi.request(account, "/v1/mcp/connections",
                JSONObject().put("action", action).put("provider", provider)) }
            if (CloudAccount.read(ctx)?.scope != account.scope) { close(); return }
            val names = result.getJSONArray("connected")
            connected = (0 until names.length()).map { names.getString(it) }.toSet()
            val waiting = result.getJSONArray("pending")
            pending = (0 until waiting.length()).map { waiting.getString(it) }.toSet()
            if (issuedFor !in pending) { issuedFor = null; code = "" }
            if (action != "list") {
                code = result.optString("code", "")
                issuedFor = provider.takeIf { code.isNotEmpty() }
                copied = ""
            }
            error = ""
        } catch (c: CancellationException) { throw c }
        catch (e: Exception) { error = e.localizedMessage ?: "Couldn’t reach Jotring." }
        finally { busy = false }
    }
    fun copy(value: String, label: String, sensitive: Boolean) {
        val clip = ClipData.newPlainText(label, value)
        if (sensitive && android.os.Build.VERSION.SDK_INT >= 24) {
            clip.description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
        }
        (ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(clip)
        copied = label
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(account.scope, lifecycle, pending) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            update("list")
            while (pending.isNotEmpty()) { delay(5_000); update("list") }
        }
    }
    AlertDialog(onDismissRequest = close, title = { Text("AI connections") }, text = {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("Add this URL as a remote MCP connector in Claude or ChatGPT. Choose automatic registration if asked.")
            OutlinedButton(onClick = { copy(account.server + "/mcp", "Connector URL", false) }) {
                Text(if (copied == "Connector URL") "URL copied" else "Copy connector URL")
            }
            Text("Paste a one-time code on Jotring’s approval page to allow that app to read your notes, lists and reminders.")
            for (provider in listOf("Claude", "ChatGPT")) {
                HorizontalDivider()
                Text(when (provider) { in pending -> "$provider · Awaiting approval"; in connected -> "$provider · Connected"; else -> provider }, style = MaterialTheme.typography.titleMedium)
                Row {
                    TextButton(enabled = !busy, onClick = { scope.launch { update("connect", provider) } }) { Text("Get code") }
                    if (provider in connected || provider in pending)
                        TextButton(enabled = !busy, onClick = { scope.launch { update("disconnect", provider) } }) { Text("Disconnect") }
                }
                if (issuedFor == provider) {
                    OutlinedButton(onClick = { copy(code, provider, true) }) { Text(if (copied == provider) "Code copied" else "Copy one-time code") }
                    Text("Expires in 10 minutes.", style = MaterialTheme.typography.bodySmall)
                }
            }
            if (error.isNotEmpty()) Text(error, color = MaterialTheme.colorScheme.error)
        }
    }, confirmButton = { TextButton(onClick = close) { Text("Done") } })
}
