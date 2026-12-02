package coredevices.jotring

import android.app.DatePickerDialog
import android.app.TimePickerDialog
import android.content.Context
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import org.json.JSONObject
import java.text.DateFormat
import java.util.Calendar
import java.util.Date
import java.util.UUID

@Composable internal fun SpokenRepliesSetting(ctx: Context, owner: String?) {
    var enabled by remember(owner) { mutableStateOf(owner != null && ctx.book().getBoolean("chat.headphones.$owner", true)) }
    ListItem(headlineContent = { Text("Spoken replies") }, supportingContent = {
        Text(if (owner == null) "Sign in to hear ring replies in headphones." else "Play replies through headphones.")
    }, leadingContent = { Icon(Icons.Outlined.Headphones, null) },
        trailingContent = { Switch(enabled, onCheckedChange = null, enabled = owner != null) },
        modifier = Modifier.toggleable(enabled, enabled = owner != null, role = Role.Switch) {
            enabled = it
            ctx.book().edit().putBoolean("chat.headphones.$owner", it).apply()
            if (!it) PrivateReplyAudio.stop()
        })
}

@Composable internal fun CollectionHome(tab: HomeTab, revision: Int, target: String?, targetList: String?, dismissTarget: () -> Unit, openNote: (String) -> Unit, closeList: () -> Unit = {}, openList: (String) -> Unit) {
    val ctx = LocalContext.current
    val account = remember(CloudNotebook.active(ctx)) { CloudAccount.read(ctx) }
    val reminder = tab == HomeTab.Reminders
    if (account == null) {
        SignInPanel(
            if (reminder) "Reminders" else "Lists",
            if (reminder) "Sign in to get reminder alerts."
            else "Sign in to sync your lists."
        )
    } else key(account.scope, tab) {
        AccountCollection(ctx, account, reminder, revision, target, targetList, dismissTarget, openNote, closeList, openList)
    }
}

@Composable private fun CollectionPlaceholder(title: String, reminder: Boolean) {
    Box(Modifier.fillMaxSize().padding(horizontal = 32.dp), contentAlignment = Alignment.Center) {
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Icon(if (reminder) Icons.Outlined.Notifications else Icons.Outlined.Checklist, null, Modifier.size(32.dp),
                tint = MaterialTheme.colorScheme.primary)
            Text(title, style = MaterialTheme.typography.titleLarge)
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun AccountCollection(ctx: Context, account: CloudAccount, reminder: Boolean, revision: Int, target: String?, targetList: String?, dismissTarget: () -> Unit, openNote: (String) -> Unit, closeList: () -> Unit = {}, openList: (String) -> Unit) {
    val entries = remember(revision) {
        ChatStore.state(ctx, account.owner).getJSONArray("items").records().filter { it.isNull("due_at") != reminder }
            .sortedWith(compareBy<JSONObject> { it.optBoolean("done") }.thenBy { it.optLong("due_at", 0) }.thenBy { it.getString("title").lowercase() })
    }
    val lists = entries.groupBy { it.getString("list") }
    val names = remember(revision) { ChatStore.listNames(ctx, account.owner) }
    val overview = !reminder && targetList == null
    val visible = if (reminder) entries else targetList?.let { lists[it] }.orEmpty()
    val now = System.currentTimeMillis()
    val tomorrow = Calendar.getInstance().apply { add(Calendar.DATE, 1) }
    val groups = visible.groupBy {
        when {
            it.optBoolean("done") -> "Completed"
            !reminder -> ""
            it.getLong("due_at") < now -> "Overdue"
            day(it.getLong("due_at")) == day(now) -> "Today"
            day(it.getLong("due_at")) == day(tomorrow.timeInMillis) -> "Tomorrow"
            else -> "Later"
        }
    }
    var showCompleted by rememberSaveable(targetList) { mutableStateOf(false) }
    val listState = rememberLazyListState()
    val work = rememberCoroutineScope()
    var updating by remember { mutableStateOf<String?>(null) }
    var refreshing by remember { mutableStateOf(true) }
    var refreshId by remember { mutableIntStateOf(0) }
    var failure by remember { mutableStateOf<String?>(null) }
    var add by rememberSaveable { mutableStateOf(false) }
    var selection by rememberSaveable { mutableStateOf<String?>(null) }
    var rename by rememberSaveable(targetList) { mutableStateOf<String?>(null) }
    var menu by remember { mutableStateOf(false) }
    var archivedOpen by rememberSaveable { mutableStateOf(false) }
    val archived = remember(revision) { ChatStore.state(ctx, account.owner).optJSONArray("archivedLists")?.let { arr ->
        (0 until arr.length()).map(arr::getString).sorted()
    }.orEmpty() }
    fun manage(name: String, action: String, newName: String? = null) {
        if (updating != null) return
        updating = name; failure = null
        work.launch {
            try {
                ChatStore.manageList(ctx, account, name, action, newName)
                rename = null
                if (action == "rename" && targetList == name) openList(newName!!.trim())
                if (action == "archive" && targetList == name) closeList()
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { failure = e.localizedMessage ?: "Couldn’t change the list." }
            finally { updating = null }
        }
    }
    if (rename != null && targetList != null) AlertDialog(onDismissRequest = { rename = null },
        title = { Text("Rename list") }, text = { Column {
            OutlinedTextField(rename.orEmpty(), { rename = it }, singleLine = true, label = { Text("List name") })
            failure?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        } },
        confirmButton = { TextButton(enabled = updating == null && rename.orEmpty().trim().length in 1..80,
            onClick = { manage(targetList, "rename", rename) }) { Text("Save") } },
        dismissButton = { TextButton(onClick = { rename = null }) { Text("Cancel") } })
    fun dismiss() { selection = null; dismissTarget() }
    LaunchedEffect(refreshId) {
        refreshing = true
        failure = null
        try { ChatStore.refresh(ctx, account) }
        catch (c: CancellationException) { throw c }
        catch (e: Exception) { failure = e.localizedMessage ?: "Couldn’t refresh." }
        finally { refreshing = false }
    }
    fun toggle(item: JSONObject) {
        if (updating != null) return
        updating = item.getString("id")
        failure = null
        work.launch {
            try { ChatStore.setDone(ctx, account, item.getString("id"), !item.getBoolean("done")) }
            catch (c: CancellationException) { throw c }
            catch (e: Exception) { failure = e.localizedMessage ?: "Couldn’t update this item." }
            finally { updating = null }
        }
    }
    Column(Modifier.fillMaxSize()) {
        if (failure != null) Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(failure.orEmpty(), Modifier.weight(1f), color = MaterialTheme.colorScheme.error)
            TextButton(onClick = { refreshId++ }) { Text("Refresh") }
        }
        if (reminder) Column(Modifier.padding(horizontal = 16.dp)) { ReminderPermissions(ctx, account) }
        if (overview && archived.isNotEmpty()) {
            TextButton(onClick = { archivedOpen = !archivedOpen }) { Text("Archived lists (" + archived.size + ")") }
        }
        if (!reminder && targetList != null) Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            Box {
                IconButton(onClick = { menu = true }) { Icon(Icons.Outlined.MoreVert, "List actions") }
                DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                    DropdownMenuItem(text = { Text("Rename list") }, onClick = { menu = false; failure = null; rename = targetList })
                    DropdownMenuItem(text = { Text("Archive list") }, onClick = { menu = false; manage(targetList, "archive") })
                }
            }
        }
        Box(Modifier.fillMaxWidth().weight(1f)) {
            if ((overview && names.isEmpty() && !(archivedOpen && archived.isNotEmpty())) || (!overview && visible.isEmpty())) {
                if (refreshing) CircularProgressIndicator(Modifier.align(Alignment.Center), strokeWidth = 2.dp)
                else if (failure == null) CollectionPlaceholder(if (reminder) "No reminders yet" else if (overview) "No lists yet" else "No items yet", reminder)
            } else LazyColumn(state = listState, contentPadding = PaddingValues(horizontal = 16.dp, vertical = 14.dp),
                verticalArrangement = Arrangement.spacedBy(2.dp)) {
                if (overview) {
                    if (archivedOpen) itemsIndexed(archived, key = { _, n -> "archived:$n" }) { _, name ->
                        ListItem(headlineContent = { Text(name) }, trailingContent = {
                            TextButton(enabled = updating == null, onClick = { manage(name, "restore") }) { Text("Restore") }
                        })
                    }
                    for (name in names) {
                        val members = lists[name].orEmpty()
                        val pending = members.filterNot { it.optBoolean("done") }
                        item("list:$name") {
                            ListItem(modifier = Modifier.clickable { openList(name) },
                                leadingContent = { Icon(Icons.Outlined.Checklist, null) },
                                headlineContent = { Text(name) },
                                supportingContent = { Text(pending.firstOrNull()?.getString("title") ?: if (members.isEmpty()) "No items yet" else "All items completed", maxLines = 1) },
                                trailingContent = { Text(pending.size.toString()) })
                        }
                    }
                } else for ((name, group) in groups) {
                    if (name == "Completed") {
                        item("completed-toggle") { TextButton(onClick = { showCompleted = !showCompleted }) {
                            Text("Completed (${group.size})")
                            Icon(if (showCompleted) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null)
                        } }
                        if (!showCompleted) continue
                    }
                    if (name.isNotEmpty() && name != "Completed") item("group:$name") { Text(name, Modifier.padding(start = 4.dp, top = 12.dp, bottom = 6.dp).semantics { heading() },
                        style = MaterialTheme.typography.titleMedium, color = MaterialTheme.colorScheme.primary) }
                    itemsIndexed(group, key = { _, item -> "item:" + item.getString("id") }) { index, item ->
                        val top = if (index == 0) 20.dp else 5.dp
                        val bottom = if (index == group.lastIndex) 20.dp else 5.dp
                        val done = item.getBoolean("done")
                        ListItem(modifier = Modifier.clip(RoundedCornerShape(top, top, bottom, bottom)).clickable { selection = item.getString("id") },
                            colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
                            leadingContent = { Checkbox(done, onCheckedChange = { toggle(item) }, enabled = updating == null,
                                modifier = Modifier.semantics { contentDescription = if (done) "Reopen " + item.getString("title") else "Complete " + item.getString("title") }) },
                            headlineContent = { Text(item.getString("title"), textDecoration = if (done) TextDecoration.LineThrough else null) },
                            supportingContent = if (reminder) { { Text((if (name == "Today" || name == "Tomorrow") DateFormat.getTimeInstance(DateFormat.SHORT) else DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT)).format(Date(item.getLong("due_at")))) } } else null)
                    }
                }
            }
        }
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), horizontalArrangement = Arrangement.End) {
            val label = if (reminder) "Add reminder" else if (overview) "New list" else "Add item"
            FloatingActionButton(onClick = { add = true }, containerColor = MaterialTheme.colorScheme.primaryContainer,
                contentColor = MaterialTheme.colorScheme.onPrimaryContainer) {
                Icon(Icons.Outlined.Add, label)
            }
        }
    }
    if (add && overview) NewListSheet(ctx, account, { add = false }) { name ->
        add = false
        openList(name)
    }
    else if (add) CreateItemSheet(ctx, account, reminder, names, targetList, null, { add = false }) { name ->
        add = false
        if (overview) openList(name)
    }
    val id = target ?: selection
    if (id != null && (!refreshing || entries.any { it.getString("id") == id })) {
        val item = entries.firstOrNull { it.getString("id") == id }
        if (item != null) {
            key(id) { CreateItemSheet(ctx, account, reminder, names, null, item, ::dismiss, openNote = { local -> dismiss(); openNote(local) }) { destination ->
                dismiss()
                if (!reminder && destination != targetList) openList(destination)
            } }
        } else ModalBottomSheet(onDismissRequest = ::dismiss) {
            Column(Modifier.fillMaxWidth().navigationBarsPadding().padding(start = 24.dp, end = 24.dp, bottom = 20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(if (reminder) "Reminder unavailable" else "Item unavailable", style = MaterialTheme.typography.titleLarge)
                Text(if (failure == null) "It may have been removed." else "Refresh to check for the latest changes.")
                TextButton(onClick = ::dismiss, modifier = Modifier.align(Alignment.End)) { Text("Done") }
            }
        }
    }
}

@Serializable
private data class CollectionDraft(
    val title: String, val list: String, val naming: Boolean = false, val newName: String = "",
    val due: Long, val requestId: String, val initialDue: Long = due
)

private val collectionDraftSaver = Saver<CollectionDraft, String>(
    save = { Json.encodeToString(it) }, restore = { Json.decodeFromString<CollectionDraft>(it) }
)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable internal fun CreateItemSheet(ctx: Context, account: CloudAccount, reminder: Boolean, lists: List<String>, currentList: String?, existing: JSONObject?, close: () -> Unit, sourceNote: String? = null,
    initialTitle: String = "", openNote: ((String) -> Unit)? = null, saved: (String) -> Unit) {
    val work = rememberCoroutineScope()
    val originalJSON = rememberSaveable(existing?.getString("id")) { existing?.toString().orEmpty() }
    val original = remember(originalJSON) { if (originalJSON.isEmpty()) null else JSONObject(originalJSON) }
    val defaultList = original?.getString("list") ?: currentList ?: "Inbox"
    val storageKey = "draft.collection.${account.owner}." + (if (reminder) "reminder" else "list.${currentList.orEmpty()}") + (sourceNote?.let { ".note.$it" } ?: "")
    val originalDue = original?.takeUnless { it.isNull("due_at") }?.getLong("due_at")
    val initialDue = rememberSaveable { originalDue ?: Calendar.getInstance().apply {
        add(Calendar.HOUR_OF_DAY, 1)
        set(Calendar.SECOND, 0)
        set(Calendar.MILLISECOND, 0)
    }.timeInMillis }
    var draft by rememberSaveable(storageKey, originalJSON, stateSaver = collectionDraftSaver) {
        val stored = if (original == null) ctx.book().getString(storageKey, null) else null
        mutableStateOf(stored?.let { runCatching { Json.decodeFromString<CollectionDraft>(it) }.getOrNull() }
            ?: CollectionDraft(original?.getString("title") ?: initialTitle, defaultList, due = initialDue, requestId = UUID.randomUUID().toString()))
    }
    fun update(value: CollectionDraft) {
        if (value == draft) return
        draft = value.copy(requestId = UUID.randomUUID().toString())
        if (original == null) {
            val empty = value.title.isEmpty() && value.list == defaultList && !value.naming &&
                value.newName.isEmpty() && value.due == value.initialDue
            val prefs = ctx.book().edit()
            if (empty) prefs.remove(storageKey) else prefs.putString(storageKey, Json.encodeToString(draft))
            prefs.apply()
        }
    }
    val (title, list, naming, newName, due, id) = draft
    val destination = if (reminder) original?.getString("list") ?: "Reminders" else if (naming) newName.trim() else list
    var menu by remember { mutableStateOf(false) }
    var picker by rememberSaveable { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf("") }
    var confirmDiscard by rememberSaveable { mutableStateOf(false) }
    val edited = original != null && (title != original.getString("title") || (reminder && due != originalDue) || destination != defaultList)
    var deleting by remember { mutableStateOf(false) }
    if (deleting && original != null) AlertDialog(onDismissRequest = { deleting = false },
        title = { Text("Delete this item?") }, confirmButton = { TextButton(onClick = {
            deleting = false
            busy = true
            work.launch {
                try { ChatStore.changeItem(ctx, account, original, null); close() }
                catch (c: CancellationException) { throw c }
                catch (e: Exception) { error = e.localizedMessage ?: "Couldn't delete this item." }
                finally { busy = false }
            }
        }) { Text("Delete") } }, dismissButton = { TextButton(onClick = { deleting = false }) { Text("Cancel") } })
    fun canClose(): Boolean {
        if (busy) return false
        if (edited) confirmDiscard = true
        return !edited
    }
    val focus = remember { FocusRequester() }
    val allowClose by rememberUpdatedState(::canClose)
    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true,
        confirmValueChange = { it != SheetValue.Hidden || allowClose() })
    if (confirmDiscard) AlertDialog(onDismissRequest = { confirmDiscard = false }, title = { Text("Discard your edits?") },
        confirmButton = { TextButton(onClick = close) { Text("Discard changes") } },
        dismissButton = { TextButton(onClick = { confirmDiscard = false }) { Text("Keep editing") } })
    ModalBottomSheet(onDismissRequest = { if (canClose()) close() }, sheetState = sheet) {
        Column(Modifier.fillMaxWidth().imePadding().navigationBarsPadding().verticalScroll(rememberScrollState())
            .padding(horizontal = 18.dp, vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(if (original != null) (if (reminder) "Edit reminder" else "Edit item") else if (reminder) "New reminder" else "Add item",
                    Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                IconButton(onClick = { if (canClose()) close() }, enabled = !busy) { Icon(Icons.Outlined.Close, "Close") }
            }
            TextField(title, { update(draft.copy(title = it)); error = "" }, Modifier.fillMaxWidth().focusRequester(focus),
                placeholder = { Text(if (reminder) "Remind me to…" else "What needs to be done?") },
                singleLine = true, enabled = !busy, isError = title.trim().length > 240)
            LaunchedEffect(Unit) { focus.requestFocus() }
            if (naming) TextField(newName, { update(draft.copy(newName = it)) }, Modifier.fillMaxWidth(), placeholder = { Text("New list name") }, singleLine = true, enabled = !busy)
            if (original != null) Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                original.optString("sourceNote").takeIf { it.isNotEmpty() }?.let { CloudNotebook.localSourceId(ctx, account, it) }?.let { local ->
                    if (openNote != null) TextButton(onClick = { openNote(local) }, enabled = !busy) { Text("Original note") }
                }
                if (!reminder) TextButton(onClick = { deleting = true }, enabled = !busy) { Text("Delete item", color = MaterialTheme.colorScheme.error) }
            }
            if (error.isNotEmpty()) Text(error, color = MaterialTheme.colorScheme.error)
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.weight(1f)) {
                    if (reminder) FlowRow {
                        TextButton(onClick = { picker = "date" }, enabled = !busy) { Text(DateFormat.getDateInstance(DateFormat.SHORT).format(Date(due))) }
                        TextButton(onClick = { picker = "time" }, enabled = !busy) { Text(DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(due))) }
                    } else if (currentList != null) Text(currentList, maxLines = 1, style = MaterialTheme.typography.labelLarge)
                    else {
                        TextButton(onClick = { menu = true }, enabled = !busy) {
                            Text(if (naming) "New list" else list, maxLines = 1)
                            Icon(Icons.Outlined.ArrowDropDown, null)
                        }
                        DropdownMenu(menu, { menu = false }) {
                            for (name in (listOf("Inbox") + lists).distinct()) DropdownMenuItem(text = { Text(name) }, onClick = { update(draft.copy(list = name, naming = false)); menu = false })
                            DropdownMenuItem(text = { Text("New list…") }, onClick = { update(draft.copy(naming = true)); menu = false })
                        }
                    }
                }
                Button(onClick = {
                    if (reminder && due != originalDue && due <= System.currentTimeMillis()) { error = "Choose a future time."; return@Button }
                    busy = true
                    error = ""
                    work.launch {
                        try {
                            if (original != null && !reminder) ChatStore.changeItem(ctx, account, original, JSONObject().put("title", title.trim()).put("list", destination))
                            else if (original != null) ChatStore.editReminder(ctx, account, original, title, due)
                            else ChatStore.createItem(ctx, account, id, title, destination, due.takeIf { reminder }, sourceNote)
                            if (original == null) ctx.book().edit().remove(storageKey).apply()
                            saved(destination)
                        } catch (c: CancellationException) { throw c }
                        catch (e: Exception) { error = e.localizedMessage ?: "Couldn’t save. Try again." }
                        finally { busy = false }
                    }
                }, enabled = !busy && title.trim().length in 1..240 && destination.length in 1..80) {
                    Text(if (original != null) "Save" else "Add")
                }
            }
        }
    }
    if (picker.isNotEmpty()) DisposableEffect(picker) {
        val at = Calendar.getInstance().apply { timeInMillis = due }
        val dialog = if (picker == "date") DatePickerDialog(ctx, { _, year, month, date ->
            at.set(year, month, date); update(draft.copy(due = at.timeInMillis))
        }, at.get(Calendar.YEAR), at.get(Calendar.MONTH), at.get(Calendar.DAY_OF_MONTH))
        else TimePickerDialog(ctx, { _, hour, minute ->
            at.set(Calendar.HOUR_OF_DAY, hour); at.set(Calendar.MINUTE, minute); update(draft.copy(due = at.timeInMillis))
        }, at.get(Calendar.HOUR_OF_DAY), at.get(Calendar.MINUTE), android.text.format.DateFormat.is24HourFormat(ctx))
        dialog.setOnDismissListener { picker = "" }
        dialog.show()
        onDispose { dialog.setOnDismissListener(null); dialog.dismiss() }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun NewListSheet(ctx: Context, account: CloudAccount, close: () -> Unit, saved: (String) -> Unit) {
    var name by rememberSaveable { mutableStateOf("") }
    var lines by rememberSaveable { mutableStateOf("") }
    val request = rememberSaveable(name, lines) { UUID.randomUUID().toString() }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val work = rememberCoroutineScope()
    val titles = lines.lineSequence().map(String::trim).filter(String::isNotEmpty).toList()
    ModalBottomSheet(onDismissRequest = { if (!busy) close() }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true, confirmValueChange = { !busy || it != SheetValue.Hidden })) {
        Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("New list", style = MaterialTheme.typography.titleLarge)
            OutlinedTextField(name, { name = it; error = null }, Modifier.fillMaxWidth(), label = { Text("List name") }, singleLine = true, enabled = !busy)
            OutlinedTextField(lines, { lines = it; error = null }, Modifier.fillMaxWidth(), label = { Text("Items, one per line (optional)") }, minLines = 2, maxLines = 5, enabled = !busy)
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            Button(modifier = Modifier.align(Alignment.End), enabled = !busy && name.trim().length in 1..80 && titles.size <= 100 && titles.all { it.length <= 240 }, onClick = {
                busy = true
                work.launch {
                    try { ChatStore.createList(ctx, account, request, name.trim(), titles); saved(name.trim()) }
                    catch (c: CancellationException) { throw c }
                    catch (e: Exception) { error = e.localizedMessage ?: "Couldn't create the list." }
                    finally { busy = false }
                }
            }) { Text("Create list") }
        }
    }
}
