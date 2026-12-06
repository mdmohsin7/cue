package coredevices.jotring

import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.text.DateFormat
import java.util.Date
import java.util.UUID

internal enum class HomeTab { Notes, Lists, Reminders }

@Composable internal fun ChatScreen(revision: Int, openItem: (HomeTab, String?, String?) -> Unit, back: () -> Unit,
    openNote: (String) -> Unit, recording: @Composable () -> Unit) {
    val ctx = LocalContext.current
    val account = remember(CloudNotebook.active(ctx)) { CloudAccount.read(ctx) }
    if (account == null) {
        Column(Modifier.fillMaxSize()) {
            ChatHeader("Chat", back)
            SignInPanel("Ask your notes", "Ask questions about your saved notes.")
        }
        return
    }
    key(account.scope) { SignedInChat(ctx, account, revision, openItem, back, openNote, recording) }
}

@Composable private fun ChatHeader(title: String, back: () -> Unit, actions: @Composable () -> Unit = {}) {
    Row(Modifier.fillMaxWidth().heightIn(min = 60.dp).padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = back) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Navigate back") }
        Text(title, Modifier.weight(1f).padding(start = 4.dp).semantics { heading() },
            style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
        actions()
    }
}

private data class ChatWindow(val turns: List<JSONObject>, val before: Long?, val expanded: Boolean = false) {
    fun refresh(snapshot: JSONObject): ChatWindow {
        val latest = from(snapshot)
        val first = latest.turns.firstOrNull()?.getString("id")
        val overlap = turns.indexOfFirst { it.getString("id") == first }
        return if (expanded && overlap >= 0) copy(turns = turns.take(overlap) + latest.turns) else latest
    }

    fun prepend(page: JSONObject): ChatWindow {
        val older = from(page)
        val known = turns.mapTo(mutableSetOf()) { it.getString("id") }
        return ChatWindow(older.turns.filter { it.getString("id") !in known } + turns, older.before, true)
    }

    companion object {
        fun from(json: JSONObject) = ChatWindow(json.getJSONArray("turns").records(),
            if (json.isNull("older_before")) null else json.getLong("older_before"))
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable private fun SignedInChat(ctx: Context, account: CloudAccount, revision: Int, openItem: (HomeTab, String?, String?) -> Unit, back: () -> Unit,
    openNote: (String) -> Unit, recording: @Composable () -> Unit) {
    val snapshot = remember(revision) { ChatStore.state(ctx, account.owner) }
    var history by remember { mutableStateOf(ChatWindow.from(snapshot)) }
    LaunchedEffect(snapshot) { history = history.refresh(snapshot) }
    val turns = history.turns
    var loadingHistory by remember { mutableStateOf(false) }
    var historyError by remember { mutableStateOf(false) }
    val entries = remember(snapshot) { snapshot.getJSONArray("items").records() }
    val work = rememberCoroutineScope()
    val draftKey = "draft.chat.${account.owner}"
    val prefs = remember(ctx) { ctx.book() }
    var draft by rememberSaveable(stateSaver = TextFieldValue.Saver) {
        val text = prefs.getString(draftKey, "").orEmpty()
        mutableStateOf(TextFieldValue(text, TextRange(text.length)))
    }
    val query = draft.text
    var id by rememberSaveable { mutableStateOf(prefs.getString("$draftKey.id", null) ?: UUID.randomUUID().toString()) }
    fun changeDraft(next: TextFieldValue) {
        if (next.text != draft.text) {
            id = UUID.randomUUID().toString()
            val edit = prefs.edit()
            if (next.text.isEmpty()) edit.remove(draftKey).remove("$draftKey.id")
            else edit.putString(draftKey, next.text).putString("$draftKey.id", id)
            edit.apply()
        }
        draft = next
    }
    var posting by remember { mutableStateOf(false) }
    var followTurn by remember { mutableStateOf<String?>(null) }
    var failedSend by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf("") }
    var sources by remember { mutableStateOf(emptyList<JSONObject>()) }
    val focus = LocalFocusManager.current
    val requestFocus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    val list = rememberLazyListState()
    val sending = posting && turns.none { it.getString("id") == id }
    fun loadHistory() {
        val before = history.before ?: return
        if (loadingHistory) return
        loadingHistory = true
        work.launch {
            try {
                val page = ChatStore.history(ctx, account, before)
                if (history.before == before) history = history.prepend(page)
                historyError = false
            } catch (cancel: CancellationException) { throw cancel }
            catch (_: Exception) { historyError = true }
            finally { loadingHistory = false }
        }
    }
    fun send() {
        if (posting || query.isBlank()) return
        val text = query.trim()
        posting = true; failedSend = false; error = ""
        followTurn = id
        work.launch {
            try {
                Recall.ask(ctx, account, text, id)
                changeDraft(TextFieldValue())
            } catch (cancel: CancellationException) { throw cancel }
            catch (e: Exception) { error = e.localizedMessage ?: "Couldn’t send."; failedSend = true }
            finally { posting = false }
        }
    }
    LaunchedEffect(account.scope) {
        try { ChatStore.refresh(ctx, account) }
        catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { error = "Couldn’t refresh. Your saved conversation is available." }
    }
    LaunchedEffect(turns.lastOrNull()?.optString("id"), posting) {
        if (posting || (followTurn != null && turns.lastOrNull()?.optString("id") == followTurn)) {
            list.scrollToItem(0)
        }
    }
    Column(Modifier.fillMaxSize().imePadding()) {
        ChatHeader("Chat", back)
        recording()
        if (turns.isEmpty() && !posting) {
            Column(Modifier.weight(1f).fillMaxWidth().padding(horizontal = 24.dp),
                verticalArrangement = Arrangement.Center, horizontalAlignment = Alignment.Start) {
                Text("Ask about your notes", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Medium)
                Spacer(Modifier.height(16.dp))
                val starters = listOf(
                    Triple("Recall a note", "What did I note about ", Icons.Outlined.Description),
                    Triple("Start a list", "Start a list for ", Icons.Outlined.Checklist),
                    Triple("Set a reminder", "Remind me to ", Icons.Outlined.Notifications)
                )
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    for ((label, prompt, icon) in starters) {
                        AssistChip(onClick = {
                            changeDraft(TextFieldValue(prompt, TextRange(prompt.length)))
                            requestFocus.requestFocus()
                            keyboard?.show()
                        }, label = { Text(label) }, leadingIcon = { Icon(icon, null, Modifier.size(16.dp)) }, shape = CircleShape)
                    }
                }
            }
        } else LazyColumn(Modifier.fillMaxWidth().weight(1f), state = list, reverseLayout = true,
            contentPadding = PaddingValues(start = 20.dp, end = 20.dp, top = 8.dp, bottom = 18.dp),
            verticalArrangement = Arrangement.spacedBy(22.dp, Alignment.Top)) {
            if (sending) item(key = "pending-$id") {
                Column {
                    UserMessage(query.trim())
                    Row(Modifier.padding(top = 14.dp).semantics { liveRegion = LiveRegionMode.Polite },
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                        Text("Thinking…", style = MaterialTheme.typography.bodyMedium)
                    }
                }
            }
            itemsIndexed(turns.asReversed(), key = { _, turn -> turn.getString("id") }) { index, turn ->
                val date = day(turn.getLong("created_at"))
                Column {
                    if (index == turns.lastIndex || day(turns[turns.lastIndex - index - 1].getLong("created_at")) != date) ChatDate(date)
                    UserMessage(turn.getString("question"))
                    Spacer(Modifier.height(14.dp))
                    Answer(turn.getString("answer"), turn.optJSONArray("sources")?.records().orEmpty(), save = {
                        work.launch {
                            try {
                                ChatStore.saveReply(ctx, account, turn.getString("id"))
                                android.widget.Toast.makeText(ctx, "Saved to Notes", android.widget.Toast.LENGTH_SHORT).show()
                            } catch (c: CancellationException) { throw c }
                            catch (e: Exception) { error = e.localizedMessage ?: "Couldn’t save this reply." }
                        }
                    }) {
                        focus.clearFocus()
                        val local = it.singleOrNull()?.let { source ->
                            CloudNotebook.localSourceId(ctx, account, source.getString("id"))
                        }
                        if (local != null) openNote(local) else sources = it
                    }
                    val event = turn.optJSONObject("calendar_edit") ?: turn.optJSONObject("calendar")
                    if (event != null && !event.getBoolean("saved") && event.getString("device") == CaptureCalendar.device(ctx)) {
                        Text(CaptureCalendar.displayDate(ctx, event), style = MaterialTheme.typography.bodySmall)
                        var saving by remember { mutableStateOf(false) }
                        CalendarPermissionControl(actionTitle = if (event.has("originalKey")) "Move event" else "Add to Calendar", busy = saving, addEvent = {
                            if (!saving) {
                                saving = true
                                work.launch {
                                    try {
                                        val turnId = turn.getString("id")
                                        val result = ChatStore.saveChatCalendar(ctx, account, turnId, event)
                                        history = history.copy(turns = history.turns.map {
                                            if (it.getString("id") == turnId) JSONObject(it.toString())
                                                .put("answer", result.getString("answer")).apply {
                                                    val field = if (event.has("originalKey")) "calendar_edit" else "calendar"
                                                    put(field, result.getJSONObject(field))
                                                }
                                            else it
                                        })
                                        ChatStore.refresh(ctx, account)
                                    } catch (c: CancellationException) { throw c }
                                    catch (e: Exception) { error = e.localizedMessage ?: "Couldn’t save the event." }
                                    finally { saving = false }
                                }
                            }
                        })
                    }
                    for (change in turn.optJSONArray("item_changes")?.records().orEmpty()) {
                        val item = change.optString("id")
                        val current = entries.firstOrNull { it.optString("id") == item }
                        val destination = current ?: change
                        val tab = if (destination.isNull("due_at")) HomeTab.Lists else HomeTab.Reminders
                        if (item.isNotBlank()) AssistChip(
                            onClick = { focus.clearFocus(); openItem(tab, if (change.optBoolean("removed") && current == null) null else item,
                                if (tab == HomeTab.Lists) destination.optString("list") else null) },
                            label = { Column {
                                Text(destination.optString("title").ifBlank { tab.name }, maxLines = 2)
                                if (tab == HomeTab.Reminders && !change.optBoolean("removed")) {
                                    Text(java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.MEDIUM, java.text.DateFormat.SHORT)
                                        .format(java.util.Date(destination.getLong("due_at"))), style = MaterialTheme.typography.bodySmall)
                                }
                            } },
                            leadingIcon = { Icon(if (tab == HomeTab.Reminders) Icons.Outlined.Notifications else Icons.Outlined.Checklist, null, Modifier.size(16.dp)) }
                        )
                    }
                    if (index == 0 && turn.optJSONArray("item_changes")?.records().orEmpty().any { change ->
                        entries.any { it.optString("id") == change.optString("id") && !it.isNull("due_at") && !it.optBoolean("done") }
                    }) ReminderPermissions(ctx, account, alertsOnly = true)
                }
            }
            history.before?.let { cursor ->
                item(key = "history-boundary") {
                    LaunchedEffect(cursor) { if (!historyError) loadHistory() }
                    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                        if (loadingHistory) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                        else TextButton(onClick = ::loadHistory) {
                            Text(if (historyError) "Retry loading earlier messages" else "Earlier messages")
                        }
                    }
                }
            }
        }
        if (error.isNotEmpty()) Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Text(error, Modifier.weight(1f).semantics { liveRegion = LiveRegionMode.Polite },
                color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
            if (failedSend) TextButton(onClick = ::send) { Text("Retry") }
        }
        Composer(if (posting) TextFieldValue() else draft, posting, requestFocus, { next ->
            if (query != next.text) { error = ""; failedSend = false }
            changeDraft(next)
        }, ::send)
    }
    if (sources.isNotEmpty()) ModalBottomSheet(onDismissRequest = { sources = emptyList() }) {
        LazyColumn(contentPadding = PaddingValues(start = 20.dp, end = 20.dp, bottom = 24.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item { Text(if (sources.size == 1) "Source excerpt" else "Sources", style = MaterialTheme.typography.titleLarge) }
            items(sources) { source ->
                val local = CloudNotebook.localSourceId(ctx, account, source.getString("id"))
                val modifier = if (local == null) Modifier else Modifier.clickable { sources = emptyList(); openNote(local) }
                Column(modifier.fillMaxWidth().padding(vertical = 8.dp)) {
                    Text(DateFormat.getDateInstance().format(Date(source.getLong("created_at"))), style = MaterialTheme.typography.labelMedium)
                    Text(source.getString("text"), style = MaterialTheme.typography.bodyMedium)
                    val original = local?.let { Entry.load(ctx, it) }
                    original?.let { SavedCaptureSections.read(source.getString("id"), it.text) }?.let { OriginalPageLink(it) }
                }
            }
        }
    }
}

@Composable private fun ChatDate(date: String) {
    Box(Modifier.fillMaxWidth().padding(top = 4.dp, bottom = 16.dp), contentAlignment = Alignment.Center) {
        Text(date, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable private fun UserMessage(question: String) {
    BoxWithConstraints(Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
        Surface(shape = RoundedCornerShape(20.dp, 20.dp, 6.dp, 20.dp), color = MaterialTheme.colorScheme.surfaceContainerHigh,
            modifier = Modifier.widthIn(max = (maxWidth * 0.84f).coerceAtMost(480.dp))) {
            Text(question, Modifier.padding(horizontal = 14.dp, vertical = 10.dp), style = MaterialTheme.typography.bodyLarge.copy(lineHeight = 23.sp))
        }
    }
}

@Composable private fun Answer(text: String, sources: List<JSONObject>, save: () -> Unit, show: (List<JSONObject>) -> Unit) {
    val ctx = LocalContext.current
    var actions by remember { mutableStateOf(false) }
    fun copy(): Boolean {
        ctx.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Cue", text))
        actions = false
        return true
    }
    Box {
        Text(text, modifier = Modifier.pointerInput(text) { detectTapGestures(onLongPress = { actions = true }) }
            .semantics { customActions = listOf(CustomAccessibilityAction("Copy answer", ::copy), CustomAccessibilityAction("Save as note") { save(); true }) },
            style = MaterialTheme.typography.bodyLarge.copy(lineHeight = 25.sp))
        DropdownMenu(expanded = actions, onDismissRequest = { actions = false }) {
            DropdownMenuItem(text = { Text("Save as note") }, onClick = { actions = false; save() })
            DropdownMenuItem(text = { Text("Copy answer") }, leadingIcon = { Icon(Icons.Outlined.ContentCopy, null) }, onClick = { copy() })
        }
    }
    if (sources.isNotEmpty()) {
        Box(Modifier.heightIn(min = 48.dp).clickable(role = Role.Button, onClickLabel = "Open source notes") { show(sources) }, contentAlignment = Alignment.Center) {
            Surface(shape = RoundedCornerShape(12.dp), color = MaterialTheme.colorScheme.surfaceContainerLow) {
                Row(Modifier.padding(horizontal = 10.dp, vertical = 5.dp), horizontalArrangement = Arrangement.spacedBy(5.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Outlined.Description, null, Modifier.size(14.dp))
                    Text(sources.singleOrNull()?.getString("text") ?: "${sources.size} sources",
                        modifier = Modifier.weight(1f, fill = false), maxLines = 2,
                        overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall)
                    Icon(Icons.Outlined.ChevronRight, null, Modifier.size(16.dp))
                }
            }
        }
    }
}

@Composable private fun Composer(value: TextFieldValue, posting: Boolean, requester: FocusRequester,
    changed: (TextFieldValue) -> Unit, send: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val ready = !posting && value.text.isNotBlank()
    val hint = "Message Cue"
    Surface(modifier = Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 10.dp),
        shape = RoundedCornerShape(27.dp), color = colors.surfaceContainerLow, border = BorderStroke(1.dp, colors.outlineVariant.copy(alpha = .65f))) {
        Row(Modifier.heightIn(min = 54.dp).padding(start = 16.dp, end = 3.dp), verticalAlignment = Alignment.CenterVertically) {
            BasicTextField(value = value, onValueChange = changed, readOnly = posting, maxLines = 4,
                modifier = Modifier.weight(1f).focusRequester(requester).semantics { contentDescription = hint }.padding(vertical = 8.dp),
                textStyle = MaterialTheme.typography.bodyLarge.copy(color = colors.onSurface),
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences, imeAction = ImeAction.Send),
                keyboardActions = KeyboardActions(onSend = { if (ready) send() }),
                cursorBrush = SolidColor(colors.primary), decorationBox = { editor ->
                    Box { if (value.text.isEmpty()) Text(hint, Modifier.clearAndSetSemantics {}, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge); editor() }
                })
            IconButton(onClick = send, enabled = ready, modifier = Modifier.size(48.dp)) {
                Box(Modifier.size(36.dp).background(if (ready) colors.inverseSurface else colors.surfaceContainerHighest, CircleShape),
                    contentAlignment = Alignment.Center) {
                    Icon(Icons.Outlined.ArrowUpward, "Send", Modifier.size(20.dp), tint = if (ready) colors.inverseOnSurface else colors.onSurfaceVariant.copy(alpha = .65f))
                }
            }
        }
    }
}

@Composable internal fun ReminderPermissions(ctx: Context, account: CloudAccount, alertsOnly: Boolean = false) {
    var enabled by remember { mutableStateOf(ChatReminders.notificationsEnabled(ctx)) }
    var exact by remember { mutableStateOf(ChatReminders.exact(ctx)) }
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle) {
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            if (event == androidx.lifecycle.Lifecycle.Event.ON_RESUME) {
                enabled = ChatReminders.notificationsEnabled(ctx)
                exact = ChatReminders.exact(ctx)
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    fun openSettings() { ctx.startActivity(Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
        .putExtra(Settings.EXTRA_APP_PACKAGE, ctx.packageName).putExtra(Settings.EXTRA_CHANNEL_ID, ChatReminders.channel)) }
    val request = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        enabled = ChatReminders.notificationsEnabled(ctx)
    }
    LaunchedEffect(enabled, exact, account.scope) {
        if (enabled) ChatReminders.reconcile(ctx, account.owner, emptyList(), ChatStore.state(ctx, account.owner).getJSONArray("items").records(), force = true)
    }
    if (!enabled) TextButton(onClick = {
        if (Build.VERSION.SDK_INT >= 33 && ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !ctx.book().getBoolean("chat.notificationAsked", false)) {
            ctx.book().edit().putBoolean("chat.notificationAsked", true).apply()
            request.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else openSettings()
    }) { Text("Enable reminder notifications") }
    else if (!alertsOnly && !exact && Build.VERSION.SDK_INT >= 31) {
        Text("Android may deliver reminders a little after their scheduled time.", style = MaterialTheme.typography.bodySmall)
        val settings = Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM, android.net.Uri.parse("package:${ctx.packageName}"))
        if (settings.resolveActivity(ctx.packageManager) != null) TextButton(onClick = { ctx.startActivity(settings) }) {
            Text("Allow precise reminders")
        }
    }
}
