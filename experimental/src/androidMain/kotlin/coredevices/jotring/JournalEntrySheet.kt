package coredevices.jotring

import android.content.Context
import android.content.Intent
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.ContentScale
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
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*
import java.text.DateFormat
import java.util.Date
import java.util.UUID

internal data class SavedCaptureSections(
    val title: String, val source: String, val uri: java.net.URI?, val quote: String,
    val annotation: String, val legacyBody: Boolean = false
) {
    companion object {
        private fun safeLink(raw: String?): java.net.URI? = raw?.let { runCatching { java.net.URI(it) }.getOrNull() }
            ?.takeIf { it.scheme?.lowercase() in setOf("https", "http") && !it.host.isNullOrBlank() && it.userInfo == null }

        fun read(id: String?, text: String): SavedCaptureSections? {
            if (id == null) return null
            val lines = text.lines()
            val title = lines.first()
            if (id.startsWith("clip-")) {
                val header = lines.takeWhile { it.isNotEmpty() }
                if (header.size !in 1..2) return null
                return SavedCaptureSections(title, header.last(), null, lines.drop(header.size + 1).joinToString("\n"), "", true)
            }
            val structured = id.startsWith("saved-")
            if (!structured && !id.startsWith("web-")) return null
            val from = lines.getOrNull(1) ?: return null
            if (structured && !from.startsWith("From ")) return null
            val linkLine = if (structured) 2 else 1
            val raw = lines.getOrNull(linkLine)
            val uri = safeLink(raw)
            if (uri == null && (!structured || !raw.isNullOrEmpty())) return null
            val source = if (structured) from.removePrefix("From ") else when (val host = uri!!.host.lowercase()) {
                "chatgpt.com", "www.chatgpt.com", "chat.openai.com" -> "ChatGPT"
                else -> host
            }
            var body = lines.drop(linkLine + if (uri == null) 0 else 1).dropWhile { it.isEmpty() }
            if (structured && body.firstOrNull() == "Selected text") body = body.drop(1)
            val quote = body.takeWhile { it.startsWith("> ") }
            body = body.drop(quote.size).dropWhile { it.isEmpty() }
            if (structured && body.isNotEmpty()) {
                if (body.first() != "Your note") return null
                body = body.drop(1)
            }
            return SavedCaptureSections(title, source, uri, quote.joinToString("\n") { it.removePrefix("> ") }, body.joinToString("\n"))
        }
    }
}

@Composable internal fun OriginalPageLink(page: SavedCaptureSections) {
    val uri = page.uri ?: return
    val handler = androidx.compose.ui.platform.LocalUriHandler.current
    TextButton(onClick = { handler.openUri(uri.toString()) }) { Text("Open original") }
}

@Composable internal fun rememberSaveableNewEntry(): Entry {
    val id = rememberSaveable { UUID.randomUUID().toString() }
    val time = rememberSaveable { System.currentTimeMillis() }
    return remember(id, time) { Entry(id = id, time = time) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable internal fun Editor(ctx: Context, entry: Entry, playback: RecordingPlayback, fresh: Boolean,
    close: () -> Unit) {
    var editing by rememberSaveable { mutableStateOf(fresh) }
    var baseline by rememberSaveable(entry.id) { mutableStateOf(entry.text) }
    var chosen by remember { mutableStateOf<Spelling?>(null) }
    val draftKey = "editor.new." + (CloudNotebook.active(ctx) ?: "local")
    var draft by rememberSaveable(entry.id) { mutableStateOf(if (fresh) ctx.book().getString(draftKey, "").orEmpty() else entry.text) }
    var confirmDiscard by remember { mutableStateOf(false) }
    fun leaveEditor() {
        if (editing && !fresh && draft != entry.text) confirmDiscard = true else close()
    }
    var conversion by rememberSaveable(entry.id) { mutableStateOf<Boolean?>(null) }
    var linkedRevision by remember { mutableIntStateOf(0) }
    var passage by remember(entry.text) { mutableStateOf(androidx.compose.ui.text.input.TextFieldValue(entry.text)) }
    var menu by remember { mutableStateOf(false) }
    var choosingProvider by rememberSaveable { mutableStateOf(false) }
    var deleting by remember { mutableStateOf(false) }
    var summary by remember(entry.id) { mutableStateOf<String?>(null) }
    val summaryAccount = CloudAccount.read(ctx)
    val summaryID = summaryAccount?.let { CloudNotebook.noteActionId(ctx, it, entry.id) }
    var savedSummary by remember(summaryAccount?.scope, summaryID, entry.savedSummary) { mutableStateOf(entry.savedSummary?.let { org.json.JSONObject(it) }) }
    var summaryRead by remember(entry.id) { mutableIntStateOf(0) }
    LaunchedEffect(summaryAccount?.scope, summaryID, summaryRead) {
        if (summaryAccount != null && summaryID != null) {
            try { savedSummary = ChatStore.noteSummary(ctx, summaryAccount, summaryID, entry.text, false) }
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { /* Preserve the current summary while offline. */ }
        }
    }
    var working by remember { mutableStateOf(false) }
    var issue by remember { mutableStateOf("") }
    val scope = rememberCoroutineScope()
    val clip = ctx.book().getString("clip.${entry.id}", null)
    val provider = SpeechProvider.selected(ctx)
    val colors = MaterialTheme.colorScheme
    val focus = remember { FocusRequester() }
    val webhook by produceState(false, entry.id) { value = jotringAgent.title().isNotEmpty() }
    val revision by jotringAgent.statusChanges.collectAsState()
    val agentRevision by spokenAgents.statusChanges.collectAsState()
    val delivery = remember(entry.id, revision, agentRevision) { spokenAgents.status(entry.id) ?: jotringAgent.status(entry.id) }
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
    ModalBottomSheet(onDismissRequest = { if (choosingProvider) choosingProvider = false else leaveEditor() }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true,
            confirmValueChange = { value ->
                val protectEdits = value == SheetValue.Hidden && editing && !fresh && draft != entry.text
                if (protectEdits) confirmDiscard = true
                !protectEdits
            }),
        containerColor = colors.surfaceContainerLow) {
        if (choosingProvider) {
            NotebookScreen("Transcription", back = { choosingProvider = false }) { SpeechSettings(ctx) }
        } else Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).imePadding()
            .padding(start = 22.dp, end = 22.dp, bottom = if (fresh) 6.dp else 22.dp), verticalArrangement = Arrangement.spacedBy(if (fresh) 4.dp else 12.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = {
                    if (editing && !fresh && draft == entry.text) editing = false else leaveEditor()
                }) { Icon(Icons.Outlined.Close, if (fresh) "Close draft" else if (editing) "Cancel" else "Close note") }
                if (fresh) Text("New note", style = MaterialTheme.typography.titleLarge)
                Spacer(Modifier.weight(1f))
                if (editing) Button(enabled = draft.isNotBlank(), onClick = {
                    entry.copy(text = draft.trim()).save(ctx)
                    if (fresh) ctx.book().edit().remove(draftKey).apply()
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
                                    if (entry.dictationTarget == null) {
                                        DropdownMenuItem(text = { Text("Remind me") }, onClick = { menu = false; conversion = true })
                                        DropdownMenuItem(text = { Text("Add to list") }, onClick = { menu = false; conversion = false })
                                    }
                                    DropdownMenuItem(text = { Text(if (savedSummary != null && savedSummary?.optString("sourceText") != entry.text) "Update summary" else "Summarize") }, enabled = !working && savedSummary?.optString("sourceText") != entry.text, onClick = {
                                        menu = false; working = true; issue = ""
                                        scope.launch {
                                            try {
                                                val account = requireNotNull(CloudAccount.read(ctx)) { "Sign in to summarize a note." }
                                                if (summaryID != null) {
                                                    savedSummary = ChatStore.noteSummary(ctx, account, summaryID, entry.text, true)
                                                    summaryRead++
                                                } else summary = ChatStore.summary(ctx, account, entry.text)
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
                                val grokAvailable = remember(ctx) {
                                    Intent(Intent.ACTION_VIEW, android.net.Uri.parse("grokbot://app/v1/prompt"))
                                        .resolveActivity(ctx.packageManager) != null
                                }
                                if (grokAvailable) DropdownMenuItem(text = { Text("Draft in Grok Bot") }, onClick = {
                                    menu = false
                                    val url = jotringAgent.grokDraftUrl(entry.text)
                                    if (url == null) issue = "Grok Bot accepts drafts up to 1,000 characters."
                                    else try {
                                        ctx.startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url)))
                                    } catch (_: android.content.ActivityNotFoundException) { issue = "Couldn’t open Grok Bot." }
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
                            DropdownMenuItem(text = { Text(if (entry.dictationTarget != null) "Delete dictation" else "Delete note", color = colors.error) }, onClick = { menu = false; deleting = true })
                        }
                    }
                }
            }
            if (!fresh) Text(DateFormat.getDateTimeInstance(DateFormat.LONG, DateFormat.SHORT).format(Date(entry.time)),
                color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
            if (editing) {
                BasicTextField(draft, { draft = it; if (fresh) ctx.book().edit().putString(draftKey, it).apply() }, Modifier.fillMaxWidth()
                    .heightIn(min = 48.dp)
                    .focusRequester(focus),
                    maxLines = 8, textStyle = MaterialTheme.typography.titleLarge.copy(color = colors.onSurface), cursorBrush = SolidColor(colors.primary),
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
                val sourceId = ctx.book().getString("cloud.id." + entry.id, entry.id) ?: entry.id
                if (sourceId.startsWith("saved-image-")) {
                    CloudAccount.read(ctx)?.takeIf { it.owner == ctx.book().getString("cloud.owner." + entry.id, null) }?.let {
                        key(it.owner, sourceId) { WindowImagePreview(it, sourceId) }
                    }
                }
                val page = SavedCaptureSections.read(sourceId, entry.text)
                if (page != null) {
                    Text("From " + page.source, style = MaterialTheme.typography.labelLarge, color = colors.onSurfaceVariant)
                    SelectionContainer { Text(page.title, style = MaterialTheme.typography.titleLarge) }
                    if (page.quote.isNotEmpty()) {
                        Text(if (page.legacyBody) "Saved text" else "Selected text", style = MaterialTheme.typography.labelMedium)
                        SelectionContainer { Text(page.quote, color = colors.onSurfaceVariant) }
                    }
                    if (page.annotation.isNotEmpty()) {
                        Text("Your note", style = MaterialTheme.typography.labelMedium)
                        SelectionContainer { Text(page.annotation) }
                    }
                    OriginalPageLink(page)
                } else if (entry.text.isNotBlank()) BasicTextField(
                    value = passage, onValueChange = { passage = it }, readOnly = true,
                    textStyle = MaterialTheme.typography.titleLarge.copy(color = colors.onSurface),
                    modifier = Modifier.fillMaxWidth()
                )
                savedSummary?.let { saved ->
                    Text("Summary", style = MaterialTheme.typography.titleMedium)
                    SelectionContainer { Text(saved.getString("summary")) }
                    if (saved.getString("sourceText") != entry.text && summaryAccount != null && summaryID != null) {
                        TextButton(enabled = !working, onClick = {
                            working = true
                            scope.launch {
                                try { savedSummary = ChatStore.noteSummary(ctx, summaryAccount, summaryID, entry.text, true); summaryRead++ }
                                catch (e: CancellationException) { throw e }
                                catch (e: Exception) { issue = e.localizedMessage ?: "Couldn’t update the summary." }
                                finally { working = false }
                            }
                        }) { Text("Update summary") }
                    }
                }
                key(linkedRevision) { NoteActions(ctx, entry.id) }
                if (clip != null) {
                    if (entry.text.isBlank()) OutlinedButton(enabled = !working, onClick = ::transcribe) {
                        Text(if (!provider.configured(ctx)) "Set up transcription" else if (clip in listOf("silent", "failed")) "Retry transcription" else "Transcribe")
                    }
                }
            }
            if (clip != null) PlayRecording(entry.id, playback)
            if (working) LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
            val session = remember(entry.id, revision) { jotringAgent.sessionUrl(entry.id) }
            if (issue.isEmpty() && delivery == "Sent to Claude Code" && session != null) {
                val handler = androidx.compose.ui.platform.LocalUriHandler.current
                TextButton(onClick = { handler.openUri(session) }) { Text("Open Claude Code session") }
            } else if (issue.isNotEmpty() || delivery.isNotEmpty()) {
                Text(issue.ifEmpty { delivery }, style = MaterialTheme.typography.bodySmall)
            }
        }
    }
    conversion?.let { reminder ->
        val account = CloudAccount.read(ctx)
        val remote = account?.let { CloudNotebook.noteActionId(ctx, it, entry.id) }
        if (account != null && remote != null) {
            val selected = passage.selection
            CreateItemSheet(ctx, account, reminder, ChatStore.listNames(ctx, account.owner), null, null, { conversion = null },
                sourceNote = remote, initialTitle = if (selected.collapsed) entry.text else entry.text.substring(selected.min, selected.max)) {
                conversion = null
                linkedRevision++
            }
        } else LaunchedEffect(entry.id) { conversion = null; issue = "Sync this note before adding an item." }
    }
    if (confirmDiscard) AlertDialog(onDismissRequest = { confirmDiscard = false },
        title = { Text("Discard your edits?") },
        confirmButton = { TextButton(onClick = close) { Text("Discard changes") } },
        dismissButton = { TextButton(onClick = { confirmDiscard = false }) { Text("Keep editing") } })
    summary?.let { text ->
        AlertDialog(onDismissRequest = { summary = null }, title = { Text("Summary") },
            text = { SelectionContainer { Text(text, Modifier.verticalScroll(rememberScrollState())) } },
            confirmButton = { TextButton(onClick = { summary = null }) { Text("Done") } })
    }
    if (deleting) AlertDialog(onDismissRequest = { deleting = false }, title = { Text("Delete this note?") },
        confirmButton = { TextButton(onClick = { entry.delete(ctx); close() }) { Text("Delete", color = colors.error) } },
        dismissButton = { TextButton(onClick = { deleting = false }) { Text("Cancel") } })
}

@Composable private fun WindowImagePreview(account: CloudAccount, id: String) {
    var attempt by remember { mutableIntStateOf(0) }
    var failed by remember { mutableStateOf(false) }
    var expanded by remember { mutableStateOf(false) }
    val bitmap by produceState<android.graphics.Bitmap?>(null, account, id, attempt) {
        failed = false
        try { value = withContext(Dispatchers.IO) { CloudApi.windowImage(account, id) } }
        catch (cancel: CancellationException) { throw cancel }
        catch (_: java.io.IOException) { failed = true }
    }
    val image = bitmap?.asImageBitmap()
    if (image == null) {
        if (failed) TextButton(onClick = { attempt++ }) { Text("Reload screenshot") }
        else LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
        return
    }
    Image(image, "Open saved screenshot", Modifier.fillMaxWidth().heightIn(max = 320.dp).clickable { expanded = true })
    if (expanded) Dialog(onDismissRequest = { expanded = false }, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize()) {
            Column(horizontalAlignment = Alignment.End) {
                TextButton(onClick = { expanded = false }) { Text("Done") }
                var zoom by remember { mutableFloatStateOf(1f) }
                var offset by remember { mutableStateOf(Offset.Zero) }
                Box(Modifier.weight(1f).fillMaxWidth().clipToBounds().onSizeChanged {
                    zoom = 1f
                    offset = Offset.Zero
                }.pointerInput(image.width, image.height) {
                    detectTransformGestures { centroid, pan, scale, _ ->
                        val next = (zoom * scale).coerceIn(1f, 6f)
                        val fit = minOf(size.width.toFloat() / image.width, size.height.toFloat() / image.height)
                        val x = ((image.width * fit * next - size.width) / 2).coerceAtLeast(0f)
                        val y = ((image.height * fit * next - size.height) / 2).coerceAtLeast(0f)
                        val focus = centroid - Offset(size.width / 2f, size.height / 2f)
                        val translation = focus + (offset - focus) * (next / zoom) + pan
                        offset = Offset(translation.x.coerceIn(-x, x), translation.y.coerceIn(-y, y))
                        zoom = next
                    }
                }) {
                    Image(image, "Saved screenshot", Modifier.fillMaxSize().graphicsLayer {
                        scaleX = zoom; scaleY = zoom; translationX = offset.x; translationY = offset.y
                    }, contentScale = ContentScale.Fit)
                }
            }
        }
    }
}
