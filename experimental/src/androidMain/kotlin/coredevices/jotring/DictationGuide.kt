package coredevices.jotring

import android.content.Intent
import android.content.ComponentName
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.inputmethod.InputMethodManager
import androidx.activity.compose.BackHandler
import androidx.compose.animation.*
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.*
import coredevices.ring.R

@Composable private fun GuidePage(content: @Composable ColumnScope.() -> Unit) {
    BoxWithConstraints(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).heightIn(min = maxHeight)
            .padding(vertical = 24.dp), verticalArrangement = Arrangement.spacedBy(18.dp, Alignment.CenterVertically),
            horizontalAlignment = Alignment.CenterHorizontally, content = content)
    }
}

@Composable private fun GuideTitle(title: String, detail: String? = null) {
    Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineMedium,
        fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
    if (detail != null) Text(detail, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
}

@Composable internal fun RingGuide(step: Int, goTo: (Int) -> Unit, paired: Boolean, entries: List<Entry>, activity: String,
    ring: () -> Unit, transcription: () -> Unit, dictate: () -> Unit, finish: () -> Unit) {
    val ctx = LocalContext.current
    var started by rememberSaveable { mutableLongStateOf(0L) }
    BackHandler(step > 0) { goTo(step - 1) }
    AnimatedContent(step, transitionSpec = {
        val direction = if (targetState > initialState) AnimatedContentTransitionScope.SlideDirection.Left
            else AnimatedContentTransitionScope.SlideDirection.Right
        slideIntoContainer(direction) togetherWith slideOutOfContainer(direction)
    }, label = "Setup step") { page ->
        GuidePage {
            Row(horizontalArrangement = Arrangement.spacedBy(5.dp), modifier = Modifier.semantics { contentDescription = "Step ${page+1} of 4" }) {
                repeat(4) { Spacer(Modifier.size(if (it == page) 22.dp else 7.dp, 6.dp).background(
                    if (it == page) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outlineVariant, CircleShape)) }
            }
            when (page) {
                0 -> {
                    GuideTitle("Save events to Calendar", "Ask your ring to schedule something and Cue can add it to your calendar.")
                    CalendarPermissionControl(continueSetup = { goTo(1) })
                }
                1 -> {
                    Image(painterResource(R.drawable.jotring_index), null, Modifier.size(134.dp)
                        .background(MaterialTheme.colorScheme.secondaryContainer, MaterialTheme.shapes.extraLarge).padding(16.dp))
                    GuideTitle(if (paired) "Your ring is ready" else "Pair your Index 01",
                        if (paired) null else "Press the ring button, then scan nearby.")
                    Button(onClick = { if (paired) goTo(2) else ring() }) { Text(if (paired) "Continue" else "Pair ring") }
                }
                2 -> {
                    GuideTitle("Choose transcription")
                    val selected = SpeechProvider.selected(ctx)
                    val provider = if (!ctx.book().contains("speech.provider") && !selected.configured(ctx)) SpeechProvider.OnDevice else selected
                    Panel { ControlRow(if (provider == SpeechProvider.OnDevice) provider.model else provider.label,
                        Icons.Outlined.GraphicEq, if (provider == SpeechProvider.OnDevice) "Audio stays on this phone" else "Audio sent to ${provider.label}",
                        opensScreen = true, click = transcription) }
                    Button(onClick = {
                        if (provider.configured(ctx)) {
                            if (selected != provider) {
                                ctx.book().edit().putString("speech.provider", provider.key).remove("speech.issue").apply()
                                JotringSpeech.resume(ctx, providerChanged = true)
                            }
                            started = System.currentTimeMillis()
                            goTo(3)
                        } else transcription()
                    }) {
                        Text(if (provider.configured(ctx)) "Continue" else "Set up transcription")
                    }
                }
                else -> {
                    val note = entries.firstOrNull { it.time >= started && ctx.book().contains("clip.${it.id}") }
                    GuideTitle("Your first note", "Hold the button, speak, then release.")
                    Panel { Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        if (activity != "idle") LiveLabel(activity) else Text(if (note == null) "Try saying" else "Your recording",
                            style = MaterialTheme.typography.labelMedium)
                        Text(note?.text?.takeIf { it.isNotBlank() } ?: "“That little café is worth another visit.”", style = MaterialTheme.typography.titleLarge)
                        if (note != null && note.text.isBlank() && activity == "idle")
                            Text("Recording saved in Notes.", style = MaterialTheme.typography.bodySmall)
                    } }
                    if (note?.text?.isNotBlank() == true) Button(onClick = dictate) { Text("Try dictation") }
                }
            }
            if (page != 0) TextButton(onClick = finish) { Text(if (page == 3) "Open notebook" else "Skip for now") }
        }
    }
}

@Composable internal fun CalendarPermissionControl(continueSetup: (() -> Unit)? = null, addEvent: (() -> Unit)? = null, busy: Boolean = false, actionTitle: String = "Add to Calendar") {
    val ctx = LocalContext.current
    val prefs = ctx.book()
    var connected by remember { mutableStateOf(CaptureCalendar.allowed(ctx)) }
    var requested by remember { mutableStateOf(prefs.getBoolean("calendar.requested", false)) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(lifecycle, ctx) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) { connected = CaptureCalendar.allowed(ctx) }
    }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        requested = true
        prefs.edit().putBoolean("calendar.requested", true).apply()
        connected = CaptureCalendar.allowed(ctx)
        if (connected) continueSetup?.invoke()
    }
    val manage = {
        if (requested || connected) {
            ctx.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", ctx.packageName, null)))
        } else {
            permission.launch(CaptureCalendar.permissions)
        }
    }
    if (addEvent != null) {
        TextButton(enabled = !busy, onClick = if (connected) addEvent else manage) {
            Text(if (connected) actionTitle else "Enable Calendar")
        }
    } else if (continueSetup == null) {
        ControlRow("Calendar", Icons.Outlined.DateRange, if (connected) "Connected" else "Off", opensScreen = true, click = manage)
    } else if (connected || requested) {
        Text(if (connected) "Calendar connected" else "Calendar access is off")
        Button(onClick = continueSetup) { Text("Continue") }
    } else {
        Button(onClick = manage) { Text("Connect Calendar") }
        TextButton(onClick = continueSetup) { Text("Not now") }
    }
}

@Composable private fun PracticePage(title: String, detail: String?, icon: ImageVector, content: @Composable ColumnScope.() -> Unit) {
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(top = 18.dp, bottom = 24.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp)) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 8.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Surface(shape = MaterialTheme.shapes.large, color = colors.secondaryContainer) {
                Icon(icon, null, Modifier.padding(14.dp).size(28.dp))
            }
            Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineMedium)
            if (detail != null) Text(detail, style = MaterialTheme.typography.bodyLarge, color = colors.onSurfaceVariant)
        }
        content()
    }
}

@Composable internal fun DictationDestinations(phone: () -> Unit, mac: () -> Unit) {
    PracticePage("Where would you like to dictate?", "Keep the ring paired to this phone.", Icons.Outlined.Mic) {
        Panel {
            ControlRow("On this phone", Icons.Outlined.PhoneAndroid, "Use the Cue keyboard", opensScreen = true, click = phone)
            HorizontalDivider(Modifier.padding(start = 56.dp), color = MaterialTheme.colorScheme.outlineVariant)
            ControlRow("On my Mac", Icons.Outlined.LaptopMac, opensScreen = true, click = mac)
        }
    }
}

@Composable internal fun PhonePractice(entries: List<Entry>, keyboard: () -> Unit, finish: () -> Unit) {
    val ctx = LocalContext.current
    val manager = remember(ctx) { ctx.getSystemService(InputMethodManager::class.java) }
    val service = remember(ctx) { ComponentName(ctx, JotringKeyboard::class.java) }
    var enabled by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf(false) }
    DisposableEffect(ctx, service) {
        val resolver = ctx.contentResolver
        fun refresh() {
            enabled = manager.enabledInputMethodList.any { ComponentName.unflattenFromString(it.id) == service }
            selected = Settings.Secure.getString(resolver, Settings.Secure.DEFAULT_INPUT_METHOD)
                ?.let(ComponentName::unflattenFromString) == service
        }
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) = refresh()
        }
        resolver.registerContentObserver(Settings.Secure.getUriFor(Settings.Secure.DEFAULT_INPUT_METHOD), false, observer)
        resolver.registerContentObserver(Settings.Secure.getUriFor(Settings.Secure.ENABLED_INPUT_METHODS), false, observer)
        refresh()
        onDispose { resolver.unregisterContentObserver(observer) }
    }
    val started = rememberSaveable { System.currentTimeMillis() }
    var text by rememberSaveable { mutableStateOf("") }
    val inserted = entries.any { it.time >= started && it.text.isNotBlank() && text.contains(it.text) && ctx.book().getBoolean("inserted.${it.id}", false) }
    PracticePage("Try the keyboard", if (selected) "Tap the field and hold the ring to speak."
        else null, Icons.Outlined.Keyboard) {
        if (!enabled) FilledTonalButton(onClick = keyboard) { Text("Enable Cue keyboard") }
        else if (!selected) FilledTonalButton(onClick = { manager.showInputMethodPicker() }) { Text("Choose Cue keyboard") }
        if (selected) TextField(text, { text = it }, Modifier.fillMaxWidth(), minLines = 3,
            label = { Text("Practice field") }, placeholder = { Text("Your words go here") },
            shape = MaterialTheme.shapes.large,
            supportingText = if (inserted) ({ Text("Dictated into this field") }) else null)
        if (inserted) Button(onClick = finish) { Text("Finish setup") }
    }
}

@Composable internal fun MacPractice(mac: MacLink.Presence, pairing: () -> Unit, finish: () -> Unit) {
    val started = rememberSaveable { System.currentTimeMillis() }
    val receipt by MacLink.lastReceipt.collectAsState()
    val uri = androidx.compose.ui.platform.LocalUriHandler.current
    val connected = mac.label == "Connected"
    PracticePage(if (connected) "Try it on ${mac.name}" else "Connect your Mac",
        if (connected) "Click in a Mac text field, then hold the ring and speak."
        else "Keep your phone and Mac on the same Wi-Fi.",
        Icons.Outlined.LaptopMac) {
        if (!connected) {
            Button(onClick = pairing) { Text("Pair your Mac") }
            TextButton(onClick = { uri.openUri("https://github.com/mdmohsin7/cue#macos") }) { Text("Mac build instructions") }
        }
        else receipt?.takeIf { it.pressed >= started }?.let {
            Panel { Text(it.text, Modifier.padding(20.dp), style = MaterialTheme.typography.titleLarge) }
            when (it.inserted) {
                true -> Text("Inserted on your Mac.")
                false -> Text("Copy your text from Cue → Recent dictations in the Mac menu bar.")
                null -> Text("Did the text appear on your Mac?")
            }
            if (it.inserted != false) Button(onClick = finish) { Text(if (it.inserted == true) "Finish setup" else "Yes, finish setup") }
        }
        if (connected) {
            var help by rememberSaveable { mutableStateOf(false) }
            TextButton(onClick = { help = !help }) { Text(if (help) "Hide help" else "Words didn’t appear?") }
            if (help) Text("Turn on Auto-insert text in Cue’s Mac menu bar. Allow Cue in System Settings → Privacy & Security → Accessibility.")
        }
    }
}
