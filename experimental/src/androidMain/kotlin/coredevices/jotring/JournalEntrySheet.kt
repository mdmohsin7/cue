package coredevices.jotring

import android.content.Context
import android.content.Intent
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*
import java.text.DateFormat
import java.util.Date
import java.util.UUID

@Composable internal fun rememberSaveableNewEntry(): Entry {
    val id = rememberSaveable { UUID.randomUUID().toString() }
    val time = rememberSaveable { System.currentTimeMillis() }
    return remember(id, time) { Entry(id = id, time = time) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable internal fun Editor(ctx: Context, entry: Entry, playback: RecordingPlayback, fresh: Boolean, openList: (String) -> Unit,
    close: () -> Unit) {
    var editing by rememberSaveable { mutableStateOf(fresh) }
    var baseline by rememberSaveable(entry.id) { mutableStateOf(entry.text) }
    var chosen by remember { mutableStateOf<Spelling?>(null) }
    var draft by rememberSaveable { mutableStateOf(entry.text) }
    var menu by remember { mutableStateOf(false) }
    var choosingProvider by rememberSaveable { mutableStateOf(false) }
    var deleting by remember { mutableStateOf(false) }
    var summary by remember(entry.id) { mutableStateOf<String?>(null) }
    var working by remember { mutableStateOf(false) }
    var issue by remember { mutableStateOf("") }
    val scope = rememberCoroutineScope()
    val clip = ctx.book().getString("clip.${entry.id}", null)
    val provider = SpeechProvider.selected(ctx)
    val colors = MaterialTheme.colorScheme
    val focus = remember { FocusRequester() }
    val webhook by produceState(false, entry.id) { value = jotringAgent.title().isNotEmpty() }
    val revision by jotringAgent.statusChanges.collectAsState()
    val delivery = remember(entry.id, revision) { jotringAgent.status(entry.id) }
    DisposableEffect(entry.id) { onDispose { playback.stop() } }
    fun transcribe() {
        if (!provider.configured(ctx)) { choosingProvider = true; return }
        working = true
        issue = ""
        scope.launch {
            try {
                val words = withContext(Dispatchers.IO) { provider.transcribe(ctx, speechFile(ctx, entry.id)) }
                if (words.isBlank()) issue = "No words recognized." else { baseline = words; chosen = null; draft = words; editing = true }
            } catch (cancel: CancellationException) { throw cancel }
            catch (_: Exception) { issue = "Couldn’t transcribe this recording. Try again." }
            finally { working = false }
        }
    }
    ModalBottomSheet(onDismissRequest = { if (choosingProvider) choosingProvider = false else close() }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surfaceContainerLow) {
        if (choosingProvider) {
            NotebookScreen("Transcription", back = { choosingProvider = false }) { SpeechSettings(ctx) }
        } else Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).imePadding()
            .padding(start = 22.dp, end = 22.dp, bottom = if (fresh) 6.dp else 22.dp), verticalArrangement = Arrangement.spacedBy(if (fresh) 4.dp else 12.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = {
                    if (editing && !fresh) { draft = entry.text; editing = false; issue = "" } else close()
                }) { Icon(Icons.Outlined.Close, if (editing) "Cancel" else "Close note") }
                if (fresh) Text("New note", style = MaterialTheme.typography.titleLarge)
                Spacer(Modifier.weight(1f))
                if (editing) Button(enabled = draft.isNotBlank(), onClick = {
                    entry.copy(text = draft.trim()).save(ctx)
                    chosen?.takeIf { it == Spelling.suggestion(baseline, draft) }?.let { Vocabulary.remember(ctx, Vocabulary.scope(ctx), it) }
                    close()
                }) { Text("Save") }
                else {
                    FilledTonalIconButton(onClick = { draft = entry.text; baseline = entry.text; chosen = null; editing = true }, enabled = !working) { Icon(Icons.Outlined.Edit, "Edit") }
                    Box {
                        IconButton(onClick = { menu = true }) { Icon(Icons.Outlined.MoreVert, "More actions") }
                        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                            if (entry.text.isNotBlank()) {
                                CloudNotebook.active(ctx)?.let {
                                    DropdownMenuItem(text = { Text("Summarize") }, enabled = !working, onClick = {
                                        menu = false; working = true; issue = ""
                                        scope.launch {
                                            try {
                                                val account = requireNotNull(CloudAccount.read(ctx)) { "Sign in to summarize a note." }
                                                summary = ChatStore.summary(ctx, account, entry.text)
                                            } catch (cancel: CancellationException) { throw cancel }
                                            catch (error: Exception) { issue = error.localizedMessage ?: "Couldn’t summarize this note." }
                                            finally { working = false }
                                        }
                                    })
                                }
                                DropdownMenuItem(text = { Text("Share text") }, onClick = {
                                    menu = false
                                    val share = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, entry.text)
                                    ctx.startActivity(Intent.createChooser(share, null))
                                })
                                if (webhook) DropdownMenuItem(text = { Text("Send to webhook") }, enabled = !working, onClick = {
                                    menu = false; working = true
                                    scope.launch { try { jotringAgent.send(entry.id, entry.text, null) }
                                        catch (cancel: CancellationException) { throw cancel }
                                        catch (_: Exception) { issue = "Couldn’t send this note." }
                                        finally { working = false } }
                                })
                                if (clip != null && provider.configured(ctx)) DropdownMenuItem(text = { Text("Transcribe again") },
                                    enabled = !working, onClick = { menu = false; transcribe() })
                            }
                            DropdownMenuItem(text = { Text("Delete note", color = colors.error) }, onClick = { menu = false; deleting = true })
                        }
                    }
                }
            }
            if (!fresh) Text(DateFormat.getDateTimeInstance(DateFormat.LONG, DateFormat.SHORT).format(Date(entry.time)),
                color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
            if (editing) {
                BasicTextField(draft, { draft = it }, Modifier.fillMaxWidth()
                    .heightIn(min = if (fresh) 60.dp else 132.dp, max = if (fresh) 180.dp else Dp.Infinity)
                    .focusRequester(focus),
                    textStyle = MaterialTheme.typography.titleLarge.copy(color = colors.onSurface), cursorBrush = SolidColor(colors.primary),
                    decorationBox = { inner -> Box { if (draft.isEmpty()) Text("Write a note…", color = colors.onSurfaceVariant,
                        style = MaterialTheme.typography.titleLarge); inner() } })
                if (!fresh) Spelling.suggestion(baseline, draft)?.let { candidate ->
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(checked = chosen == candidate, onCheckedChange = { chosen = if (it) candidate else null })
                        Text("Remember “${candidate.heard}” as “${candidate.spelling}”")
                    }
                }
                LaunchedEffect(Unit) { focus.requestFocus() }
            } else {
                if (entry.text.isNotBlank()) SelectionContainer { Text(entry.text, style = MaterialTheme.typography.titleLarge) }
                NoteActions(ctx, entry.id, openList)
                if (clip != null) {
                    PlayRecording(entry.id, playback)
                    if (entry.text.isBlank()) OutlinedButton(enabled = !working, onClick = ::transcribe) {
                        Text(if (!provider.configured(ctx)) "Set up transcription" else if (clip in listOf("silent", "failed")) "Retry transcription" else "Transcribe")
                    }
                }
            }
            if (working) LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
            if (issue.isNotEmpty() || delivery.isNotEmpty()) Text(issue.ifEmpty { delivery }, style = MaterialTheme.typography.bodySmall)
        }
    }
    summary?.let { text ->
        AlertDialog(onDismissRequest = { summary = null }, title = { Text("Summary") },
            text = { SelectionContainer { Text(text, Modifier.verticalScroll(rememberScrollState())) } },
            confirmButton = { TextButton(onClick = { summary = null }) { Text("Done") } })
    }
    if (deleting) AlertDialog(onDismissRequest = { deleting = false }, title = { Text("Delete this note?") },
        confirmButton = { TextButton(onClick = { entry.delete(ctx); close() }) { Text("Delete", color = colors.error) } },
        dismissButton = { TextButton(onClick = { deleting = false }) { Text("Cancel") } })
}
