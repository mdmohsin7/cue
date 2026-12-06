package coredevices.jotring

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.*
import java.text.DateFormat
import java.util.Date

@Composable internal fun JournalHome(entries: List<Entry>, search: String, searchChanged: (String) -> Unit,
    notebookAccount: CloudAccount?, paired: Boolean, activity: String, needsKey: Boolean, transcription: () -> Unit,
    ring: () -> Unit, settings: () -> Unit, note: (String) -> Unit, chat: () -> Unit,
    tab: HomeTab, select: (HomeTab) -> Unit, collection: @Composable (HomeTab) -> Unit) {
    val ctx = androidx.compose.ui.platform.LocalContext.current
    val prefs = ctx.book()
    var revision by remember { mutableIntStateOf(0) }
    DisposableEffect(prefs) {
        val listener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key?.startsWith("clip.") == true || key?.startsWith("cloud.chat.") == true) revision++
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    val attention = remember(notebookAccount?.scope, revision) {
        notebookAccount?.let { ChatStore.state(ctx, it.owner).optJSONArray("attention")?.records() }.orEmpty()
            .associate { it.getString("id") to it.getString("question") }
    }
    var matched by remember(search, notebookAccount?.scope) { mutableStateOf(emptyList<org.json.JSONObject>()) }
    var finished by remember(search, notebookAccount?.scope) { mutableStateOf(false) }
    var offline by remember(search, notebookAccount?.scope) { mutableStateOf(false) }
    var selected by remember(search, notebookAccount?.scope) { mutableStateOf<org.json.JSONObject?>(null) }
    LaunchedEffect(search, notebookAccount?.scope, selected) {
        if (search.isBlank() || notebookAccount == null || selected != null) return@LaunchedEffect
        val term = search.trim()
        matched = ChatStore.state(ctx, notebookAccount.owner).getJSONArray("items").records().filter {
            it.getString("title").contains(term, true) || it.getString("list").contains(term, true)
        }
        try {
            kotlinx.coroutines.delay(200)
            matched = ChatStore.searchItems(ctx, notebookAccount, term)
            offline = false
        } catch (e: kotlinx.coroutines.CancellationException) { throw e }
        catch (_: Exception) { offline = true }
        finished = true
    }
    selected?.let { item -> if (notebookAccount != null) {
        CreateItemSheet(ctx, notebookAccount, !item.isNull("due_at"), ChatStore.listNames(ctx, notebookAccount.owner), null, item,
            { selected = null }, openNote = { selected = null; note(it) }) { selected = null }
    } }
    val colors = MaterialTheme.colorScheme
    var searching by remember { mutableStateOf(false) }
    val pages = rememberSaveableStateHolder()
    val focus = androidx.compose.ui.platform.LocalFocusManager.current
    val groups = remember(entries) { entries.groupBy { day(it.time) } }
    Column(Modifier.fillMaxSize()) {
        Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 8.dp, top = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            FilledTonalButton(onClick = ring, contentPadding = PaddingValues(horizontal = 16.dp),
                colors = ButtonDefaults.filledTonalButtonColors(containerColor = colors.secondaryContainer)) {
                Icon(if (paired) Icons.Outlined.BluetoothConnected else Icons.Outlined.Bluetooth,
                    if (paired) "Paired" else null, Modifier.size(18.dp))
                Spacer(Modifier.width(8.dp))
                Text(if (paired) "Index 01" else "Pair Index 01")
            }
            Spacer(Modifier.weight(1f))
            TextButton(onClick = chat) {
                Icon(Icons.Outlined.QuestionAnswer, null, Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text("Chat")
            }
            IconButton(onClick = settings) { Icon(Icons.Outlined.Settings, "Settings", tint = colors.onSurfaceVariant) }
        }
        PrimaryTabRow(selectedTabIndex = tab.ordinal, containerColor = colors.surface) {
            HomeTab.entries.forEach { page ->
                Tab(selected = tab == page, onClick = { if (tab != page) { focus.clearFocus(); select(page) } }, text = { Text(page.name) })
            }
        }
        Crossfade(targetState = tab, modifier = Modifier.weight(1f), animationSpec = tween(150), label = "Library section") { page ->
            pages.SaveableStateProvider(page.name) {
                Column(Modifier.fillMaxSize()) {
                    if (page != HomeTab.Notes) {
                        if (activity != "idle") LiveLabel(activity)
                        collection(page)
                    } else {
                        LazyColumn(Modifier.weight(1f), contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 20.dp)) {
                            if (search.isNotBlank() && entries.isNotEmpty()) item { Text("Notes", style = MaterialTheme.typography.titleMedium) }
                            if (needsKey && search.isBlank()) item { TextButton(onClick = transcription) { Text("Set up transcription") } }
                            if (entries.isEmpty() && matched.isEmpty() && (search.isBlank() || finished || notebookAccount == null)) item {
                                Column(Modifier.fillMaxWidth().padding(vertical = 48.dp), horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Icon(if (search.isBlank()) Icons.Outlined.Description else Icons.Outlined.Search, null, tint = colors.onSurfaceVariant)
                                    Text(if (search.isBlank()) "Your first note" else "No matches", style = MaterialTheme.typography.titleMedium)
                                    Text(if (search.isBlank()) "Hold your ring to capture a thought, or tap + to write." else "Try a different word.",
                                        color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium,
                                        textAlign = androidx.compose.ui.text.style.TextAlign.Center)
                                }
                            }
                            groups.forEach { (day, list) ->
                                item(key = "day.$day") {
                                    Text(day, Modifier.semantics { heading() }.padding(start = 4.dp, top = 16.dp, bottom = 10.dp),
                                        color = colors.primary, style = MaterialTheme.typography.titleLarge)
                                }
                                itemsIndexed(list, key = { _, entry -> entry.id }) { i, entry ->
                                    val top = if (i == 0) 24.dp else 5.dp
                                    val bottom = if (i == list.lastIndex) 24.dp else 5.dp
                                    Card(onClick = { note(entry.id) }, modifier = Modifier.fillMaxWidth().padding(bottom = 2.dp),
                                        shape = RoundedCornerShape(topStart = top, topEnd = top, bottomStart = bottom, bottomEnd = bottom),
                                        colors = CardDefaults.cardColors(containerColor = colors.surfaceContainer)) {
                                        Column(Modifier.padding(horizontal = 20.dp, vertical = 14.dp),
                                            verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                            val sourceId = if (notebookAccount != null && prefs.getString("cloud.owner." + entry.id, null) == notebookAccount.owner)
                                                prefs.getString("cloud.id." + entry.id, entry.id) else null
                                            val match = remember(entry, search, sourceId) {
                                                if (sourceId?.startsWith("saved-image-") == true) screenshotMatch(entry.text, entry.imageDescription, search.trim()) else null
                                            }
                                            if (match != null && notebookAccount != null && sourceId != null) {
                                                key(notebookAccount.owner, sourceId) { ScreenshotSearchResult(match, notebookAccount, sourceId) }
                                            } else if (sourceId?.startsWith("saved-image-") == true && notebookAccount != null) {
                                                val capture = remember(sourceId, entry.text) { SavedCaptureSections.read(sourceId, entry.text) }
                                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                                                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                                        Text(capture?.title ?: entry.text, style = MaterialTheme.typography.titleMedium,
                                                            maxLines = 2, overflow = TextOverflow.Ellipsis)
                                                        if (capture != null) Text(capture.annotation.ifBlank { capture.source },
                                                            style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant,
                                                            maxLines = 2, overflow = TextOverflow.Ellipsis)
                                                    }
                                                    key(notebookAccount.owner, sourceId) {
                                                        ScreenshotThumbnail(notebookAccount, sourceId, Modifier.size(80.dp, 60.dp))
                                                    }
                                                }
                                            } else {
                                                Text(entry.text.ifBlank { "Voice note" }, maxLines = 4,
                                                    overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyLarge)
                                            }
                                            if (sourceId != null && attention.containsKey(sourceId)) {
                                                TextButton(onClick = { note(entry.id) }) { Text(attention.getValue(sourceId)) }
                                            } else if (entry.text.isBlank() && prefs.getString("clip." + entry.id, null) in setOf("silent", "failed") &&
                                                recordingFile(ctx, entry.id).isFile) {
                                                TextButton(onClick = { if (needsKey) transcription() else JotringSpeech.retryNotebook(ctx, entry.id) }) {
                                                    Text(if (needsKey) "Set up transcription" else "Recording saved · Retry")
                                                }
                                            }
                                            Text(DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(entry.time)),
                                                color = colors.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
                                        }
                                    }
                                }
                            }
                            if (search.isNotBlank()) {
                                for (reminder in listOf(false, true)) {
                                    val group = matched.filter { it.isNull("due_at") != reminder }
                                    if (group.isNotEmpty()) item { Text(if (reminder) "Reminders" else "List items", Modifier.padding(vertical = 8.dp), style = MaterialTheme.typography.titleMedium) }
                                    items(group, key = { "match." + it.getString("id") }) { item ->
                                        ListItem(modifier = Modifier.clickable { selected = item },
                                            headlineContent = { Text(item.getString("title")) },
                                            supportingContent = { Text(if (reminder) DateFormat.getDateTimeInstance().format(Date(item.getLong("due_at"))) else item.getString("list")) })
                                    }
                                }
                                if (offline) item { Text("Showing downloaded items", style = MaterialTheme.typography.labelMedium) }
                            }
                        }
                        if (activity != "idle") LiveLabel(activity)
                        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically) {
                            Box(Modifier.weight(1f)) { NotebookSearch(search, searchChanged) { searching = it } }
                            AnimatedVisibility(visible = !searching, enter = expandHorizontally(tween(150)) + fadeIn(tween(150)),
                                exit = shrinkHorizontally(tween(150)) + fadeOut(tween(150))) {
                                FloatingActionButton(onClick = { note("") }, containerColor = colors.primaryContainer,
                                    contentColor = colors.onPrimaryContainer) {
                                    Icon(Icons.Outlined.Add, "New note")
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
