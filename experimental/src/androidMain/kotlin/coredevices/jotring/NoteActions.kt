package coredevices.jotring

import android.app.DatePickerDialog
import android.app.TimePickerDialog
import java.util.Calendar
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import android.content.Context
import android.content.SharedPreferences
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ChevronRight
import androidx.compose.material.icons.outlined.Schedule
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.text.DateFormat
import java.util.Date

@Composable internal fun NoteActions(ctx: Context, local: String) {
    val prefs = ctx.book()
    var revision by remember(local) { mutableIntStateOf(0) }
    DisposableEffect(local, prefs) {
        val watched = setOf("cloud.active", "cloud.owner.$local", "cloud.id.$local", "cloud.captureVersion.$local", "cloud.dirty.$local")
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, name -> if (name in watched) revision++ }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    val account = remember(revision) { CloudAccount.read(ctx) } ?: return
    val remote = CloudNotebook.noteActionId(ctx, account, local) ?: return
    val awaiting = prefs.contains("cloud.captureVersion.$local")
    val unsynced = prefs.contains("cloud.dirty.$local")
    key(account.scope, remote) { LinkedActions(ctx, account, remote, local, awaiting, unsynced) }
}

@Composable private fun LinkedActions(ctx: Context, account: CloudAccount, remote: String, local: String, awaitingUpload: Boolean,
    unsynced: Boolean) {
    val prefs = ctx.book()
    val cache = "cloud.actions.${account.owner}.$local"
    var response by remember { mutableStateOf(prefs.getString(cache, null)?.let { runCatching { JSONObject(it) }.getOrNull() }) }
    val questionId = response?.optString("question_id")
    var answer by remember(questionId) { mutableStateOf("") }
    var reload by remember { mutableIntStateOf(0) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var mutationError by remember { mutableStateOf<String?>(null) }
    var editing by remember { mutableStateOf<JSONObject?>(null) }
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    fun accept(next: JSONObject) {
        response = next
        val encoded = next.takeIf { it.getString("state") in listOf("pending", "failed") || it.has("sources") || it.has("calendar") || it.has("clarification") || it.getJSONArray("items").length() > 0 }?.toString()
        if (encoded != prefs.getString(cache, null)) prefs.edit().putString(cache, encoded).apply()
    }
    LaunchedEffect(reload, busy, lifecycle, awaitingUpload, unsynced) {
        if (busy) return@LaunchedEffect
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            while (true) {
                val next = try { ChatStore.noteActions(ctx, account, remote) }
                catch (c: CancellationException) { throw c }
                catch (e: Exception) {
                    // Older servers and new notes without a receipt have no actions to display.
                    if ((response != null && response?.optString("state") != "none") || awaitingUpload)
                        error = "Couldn’t refresh linked actions."
                    break
                }
                accept(next)
                error = null
                val interval = when {
                    next.getString("state") == "pending" -> 3_000L
                    next.getString("state") == "failed" -> 30_000L
                    next.optJSONObject("calendar")?.optBoolean("saved") == false -> 4_000L
                    next.has("clarification") -> 15_000L
                    next.getJSONArray("items").length() > 0 -> 30_000L
                    else -> break
                }
                delay(interval)
            }
        }
    }
    fun change(retry: Boolean, item: JSONObject? = null, reply: String? = null) {
        if (busy) return
        busy = true
        error = null
        mutationError = null
        scope.launch {
            try {
                if (item != null) ChatStore.setDone(ctx, account, item.getString("id"), !item.getBoolean("done"))
                accept(ChatStore.noteActions(ctx, account, remote, retry = retry, answer = reply, questionId = if (reply != null) questionId else null))
                if (reply != null) answer = ""
            } catch (c: CancellationException) { throw c }
            catch (e: Exception) {
                mutationError = when {
                    e is CloudFailure && e.status == 409 && reply != null -> "The question changed. Check the latest question before answering."
                    retry -> "Couldn’t retry this note."
                    else -> "Couldn’t update this item."
                }
            }
            finally { busy = false }
        }
    }
    fun updateReminder(title: String, due: Long, item: String? = null) {
        if (busy) return
        busy = true
        mutationError = null
        scope.launch {
            try {
                ChatStore.updateLinkedReminder(ctx, account, remote, title, due, item)
                accept(ChatStore.noteActions(ctx, account, remote))
            } catch (c: CancellationException) { throw c }
            catch (e: Exception) { mutationError = e.localizedMessage ?: "Couldn’t update the reminder." }
            finally { busy = false; reload++ }
        }
    }
    val question = response?.optString("question")?.takeIf { it.isNotBlank() }
    val draft = response?.optJSONObject("clarification")
    val items = response?.optJSONArray("items")?.records().orEmpty()
    val state = response?.optString("state")
    val pending = state == "pending" || awaitingUpload && (state == null || state == "none")
    val event = response?.optJSONObject("calendar")
    fun saveCalendar() {
        if (event == null || busy) return
        busy = true
        scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    CaptureCalendar.save(ctx, account, remote, event)
                    CaptureConfirmation.deliver(ctx, account, CaptureCalendar.savedReceipt(ctx, event), noteId = local)
                }
                mutationError = null
                reload++
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { mutationError = e.localizedMessage ?: "Couldn’t add the event." }
            finally { busy = false }
        }
    }
    val sources = response?.optJSONArray("sources")?.records().orEmpty()
    var shownSource by remember { mutableStateOf<JSONObject?>(null) }
    shownSource?.let { source ->
        val original = CloudNotebook.localSourceId(ctx, account, source.getString("id"))?.let { Entry.load(ctx, it) }
        AlertDialog(onDismissRequest = { shownSource = null }, title = { Text("Source note") },
            text = { androidx.compose.foundation.lazy.LazyColumn { item { Text(original?.text ?: source.getString("text")) } } },
            confirmButton = { TextButton(onClick = { shownSource = null }) { Text("Done") } })
    }
    if (sources.isNotEmpty() || event != null || draft != null || items.isNotEmpty() || pending || state == "failed" || error != null || mutationError != null) {
        Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (sources.isNotEmpty()) Text("Sources", style = MaterialTheme.typography.labelLarge)
            for (source in sources) TextButton(onClick = { shownSource = source }) { Text(source.getString("text"), maxLines = 2) }
            if (event != null) {
                Text(event.getString("title"), style = MaterialTheme.typography.titleSmall)
                Text(CaptureCalendar.displayDate(ctx, event), style = MaterialTheme.typography.bodySmall)
                when {
                    event.getBoolean("saved") -> Text("Added to Calendar")
                    event.getString("device") != CaptureCalendar.device(ctx) -> Text("Waiting for the recording phone")
                    else -> CalendarPermissionControl(addEvent = ::saveCalendar, busy = busy)
                }
            }
            if (draft != null) {
                Text(draft.getString("question"), style = MaterialTheme.typography.titleSmall)
                Text(draft.getString("title"), style = MaterialTheme.typography.bodyMedium)
                TextButton(onClick = {
                    val cal = Calendar.getInstance().apply { timeInMillis = maxOf(System.currentTimeMillis() + 3600000L, draft.optLong("suggested_due")) }
                    DatePickerDialog(ctx, { _, year, month, day ->
                        cal.set(year, month, day)
                        TimePickerDialog(ctx, { _, hour, minute ->
                            cal.set(Calendar.HOUR_OF_DAY, hour); cal.set(Calendar.MINUTE, minute)
                            cal.set(Calendar.SECOND, 0); cal.set(Calendar.MILLISECOND, 0)
                            updateReminder(draft.getString("title"), cal.timeInMillis)
                        }, cal.get(Calendar.HOUR_OF_DAY), cal.get(Calendar.MINUTE), android.text.format.DateFormat.is24HourFormat(ctx)).show()
                    }, cal.get(Calendar.YEAR), cal.get(Calendar.MONTH), cal.get(Calendar.DAY_OF_MONTH)).show()
                }, enabled = !busy) { Text("Choose date and time") }
            }
            if (items.isNotEmpty()) Text("Linked actions", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
            for (item in items) key(item.getString("id")) {
                val due = !item.isNull("due_at")
                val title = item.getString("title")
                val done = item.getBoolean("done")
                Surface(shape = MaterialTheme.shapes.medium, color = MaterialTheme.colorScheme.surfaceContainer) {
                    Row(Modifier.fillMaxWidth().clickable { editing = item }
                        .heightIn(min = 56.dp).padding(start = 2.dp, end = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(checked = done, onCheckedChange = { change(false, item) }, enabled = !busy,
                            modifier = Modifier.semantics { contentDescription = if (done) "Reopen $title" else "Complete $title" })
                        Column(Modifier.weight(1f).padding(vertical = 8.dp)) {
                            Text(title, style = MaterialTheme.typography.bodyLarge, textDecoration = if (done) TextDecoration.LineThrough else null)
                            Text(if (due) DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(item.getLong("due_at")))
                                 else item.getString("list"), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        if (due && !done) TextButton(onClick = {
                            updateReminder(title, item.getLong("due_at"), item.getString("id"))
                        }, enabled = !busy) { Text("Undo") }
                        Icon(if (due) Icons.Outlined.Schedule else Icons.Outlined.ChevronRight,
                            if (due) "Edit reminder" else "Edit item", modifier = Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
            }
            if (pending && error == null) Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                Text(if (awaitingUpload) "Waiting for note sync…" else "Checking for actions…", style = MaterialTheme.typography.bodySmall)
            }
            if (question != null) {
                Text(question, style = MaterialTheme.typography.titleSmall)
                OutlinedTextField(answer, { answer = it }, label = { Text("Your answer") }, enabled = !busy, modifier = Modifier.fillMaxWidth())
                TextButton(onClick = { change(true, reply = answer) }, enabled = !busy && answer.isNotBlank() && answer.length <= 2000) { Text("Submit") }
            }
            if (error != null || mutationError != null || state == "failed" && question == null) Row(verticalAlignment = Alignment.CenterVertically) {
                Text(mutationError ?: error ?: response?.optString("problem")?.takeIf { it.isNotBlank() } ?: "Couldn’t finish checking this note.", Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
                TextButton(onClick = { if (state == "failed") change(true) else { error = null; mutationError = null; reload++ } }, enabled = !busy) {
                    Text(if (state == "failed") "Retry" else "Refresh")
                }
            }
        }
    }
    editing?.let { original ->
        CreateItemSheet(ctx, account, !original.isNull("due_at"), ChatStore.listNames(ctx, account.owner), null, original, { editing = null; reload++ }) {
            editing = null
            reload++
        }
    }
}
