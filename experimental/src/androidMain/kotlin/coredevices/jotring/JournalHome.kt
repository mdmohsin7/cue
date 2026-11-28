package coredevices.jotring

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
    tab: HomeTab, select: (HomeTab) -> Unit, collection: @Composable () -> Unit) {
    val prefs = androidx.compose.ui.platform.LocalContext.current.book()
    val colors = MaterialTheme.colorScheme
    var searching by remember { mutableStateOf(false) }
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
                Tab(selected = tab == page, onClick = { select(page) }, text = { Text(page.name) })
            }
        }
        if (tab != HomeTab.Notes) {
            if (activity != "idle") LiveLabel(activity)
            collection()
            return@Column
        }
        LazyColumn(Modifier.weight(1f), contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 20.dp)) {
            if (search.isNotBlank()) item { Text("${entries.size} ${if (entries.size == 1) "match" else "matches"}", color = colors.onSurfaceVariant) }
            if (needsKey && search.isBlank()) item { TextButton(onClick = transcription) { Text("Set up transcription") } }
            if (entries.isEmpty()) item {
                Column(Modifier.fillMaxWidth().padding(vertical = 48.dp), horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Icon(if (search.isBlank()) Icons.Outlined.Description else Icons.Outlined.Search, null, tint = colors.onSurfaceVariant)
                    Text(if (search.isBlank()) "Your first note" else "No matching notes", style = MaterialTheme.typography.titleMedium)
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
                            Text(DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(entry.time)),
                                color = colors.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
                        }
                    }
                }
            }
        }
        if (activity != "idle") LiveLabel(activity)
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.weight(1f)) { NotebookSearch(search, searchChanged) { searching = it } }
            if (!searching) FloatingActionButton(onClick = { note("") }, containerColor = colors.primaryContainer,
                contentColor = colors.onPrimaryContainer) {
                Icon(Icons.Outlined.Add, "New note")
            }
        }
    }
}
