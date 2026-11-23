package coredevices.jotring

import android.Manifest
import android.companion.CompanionDeviceManager
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import android.view.inputmethod.InputMethodManager
import androidx.compose.animation.*
import androidx.compose.animation.core.tween
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.ui.platform.LocalFocusManager
import androidx.navigation.compose.*
import androidx.lifecycle.repeatOnLifecycle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.*
import androidx.core.content.FileProvider
import coredevices.libindex.database.repository.RingTransferRepository
import coredevices.libindex.LibIndex
import coredevices.libindex.device.*
import coredevices.ring.R
import coredevices.ring.battery.*
import coredevices.ring.database.Preferences
import coredevices.ring.ui.components.decodeQrCode
import coredevices.ring.ui.components.loadScaledBitmap
import java.io.File
import java.text.DateFormat
import java.util.Calendar
import java.util.Date
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.first
import org.koin.core.context.GlobalContext

fun startJotring(context: Context) {
    CaptureState.start(context)
    JotringSpeech.resume(context)
}

private val paper = Color(0xFFF7F6F1)
private val graphite = Color(0xFF222623)
private val rust = Color(0xFFAB4018)
private val paperDark = Color(0xFF191919)
private val mono = FontFamily.Monospace

@Composable private fun Action(text: String, click: () -> Unit, enabled: Boolean = true) {
    Button(onClick = click, enabled = enabled, colors = ButtonDefaults.buttonColors(containerColor = rust, contentColor = Color.White),
        shape = RoundedCornerShape(9.dp)) { Text(text) }
}
@Composable private fun Line(text: String, click: () -> Unit) {
    TextButton(onClick = click) { Text(text) }
}
private fun day(time: Long): String {
    val calendar = Calendar.getInstance()
    val fmt = DateFormat.getDateInstance(DateFormat.MEDIUM)
    val label = fmt.format(Date(time))
    if (label == fmt.format(calendar.time)) return "Today"
    calendar.add(Calendar.DAY_OF_YEAR, -1)
    return if (label == fmt.format(calendar.time)) "Yesterday" else label
}
private enum class Screen(val title: String) {
    Notebook("Jotring"), Settings("Settings"), Agent("Webhook"), GestureAgent("Click, then hold"), Transcription("Transcription"), Keyboard("Keyboard"),
    Mac("Mac connection"), Ring("Your ring"), Entry("Note")
}

@Composable fun JotringNotebook(reminderEntry: String?, opened: () -> Unit) {
    val ctx = LocalContext.current
    val prefs = remember { ctx.book() }
    var revision by remember { mutableIntStateOf(0) }
    DisposableEffect(prefs) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ -> revision++ }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    val nav = rememberNavController()
    val backStack by nav.currentBackStackEntryAsState()
    val focus = LocalFocusManager.current
    fun open(screen: Screen) {
        focus.clearFocus()
        nav.navigate(screen.name) { launchSingleTop = true }
    }
    fun back() { nav.popBackStack() }
    var search by rememberSaveable { mutableStateOf("") }
    var editId by rememberSaveable { mutableStateOf("") }
    LaunchedEffect(reminderEntry) { reminderEntry?.let {
        if (Entry.load(ctx, it) != null) { editId = it; open(Screen.Entry) }
        opened()
    } }
    val allEntries = remember(revision) { Entry.all(ctx) }
    val query = search.trim()
    val entries = remember(allEntries, query) {
        if (query.isEmpty()) allEntries else allEntries.filter { it.text.ifBlank { "Ring recording" }.contains(query, ignoreCase = true) }
    }
    val index = remember { GlobalContext.get().get<LibIndex>() }
    val rings by index.rings.collectAsState()
    val paired = rings.filterIsInstance<KnownIndexDevice>().firstOrNull()
    val pairedID by remember { GlobalContext.get().get<Preferences>() }.ringPaired.collectAsState()
    ForegroundRingMonitor(ctx, pairedID)
    val mac by MacLink.presence.collectAsState()
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(ctx, lifecycle) {
        lifecycle.repeatOnLifecycle(androidx.lifecycle.Lifecycle.State.RESUMED) {
            try {
                while (isActive) {
                    withContext(Dispatchers.IO) { MacLink.refresh(ctx) }
                    delay(15_000)
                }
            } finally { MacLink.pauseChecks() }
        }
    }
    val playback = rememberRecordingPlayback(backStack?.destination?.route.orEmpty())
    val activity by CaptureState.activity.collectAsState()
    val dark = isSystemInDarkTheme()
    val colors = if (dark) darkColorScheme(primary = Color(0xFFFF9B71), surface = paperDark, background = paperDark, onSurface = Color(0xFFF5F3EE), onBackground = Color(0xFFF5F3EE), surfaceVariant = Color(0xFF272727), onSurfaceVariant = Color(0xFFB9B6B0), outlineVariant = Color(0xFF42403E))
        else lightColorScheme(primary = rust, surface = paper, background = paper, onSurface = graphite, onBackground = graphite, surfaceVariant = Color(0xFFEDEDE7), onSurfaceVariant = Color(0xFF65625D), outlineVariant = Color(0xFFD8DAD2))
    MaterialTheme(colorScheme = colors) {
        Surface(Modifier.fillMaxSize(), color = colors.surface) {
            val body: @Composable (Screen) -> Unit = { screen ->
                val listState = rememberLazyListState()
                val ringCardVisible by remember(listState) { derivedStateOf {
                    val layout = listState.layoutInfo
                    layout.visibleItemsInfo.any { it.key == "device-card" && it.offset + it.size / 2 > layout.viewportStartOffset }
                } }
                NotebookScreen(screen.title, if (screen == Screen.Notebook) null else ::back, subtitle = if (screen == Screen.Notebook) ({
                    if (activity == "idle" || ringCardVisible) {
                        val unit = if (query.isEmpty()) {
                            if (entries.size == 1) "note" else "notes"
                        } else if (entries.size == 1) "match" else "matches"
                        Text("${entries.size} $unit", style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
                    } else LiveLabel(activity)
                }) else null, actions = {
                    if (screen == Screen.Notebook) {
                        if (mac.label != "Not paired") MacStatusButton(mac) { open(Screen.Mac) }
                        IconButton(onClick = { open(Screen.Settings) }) { Icon(painterResource(R.drawable.jotring_settings), "Settings") }
                        FilledIconButton(onClick = { editId = ""; open(Screen.Entry) },
                            colors = IconButtonDefaults.filledIconButtonColors(containerColor = rust, contentColor = Color.White)) {
                            Icon(Icons.Outlined.Edit, "New note")
                        }
                    }
                }) {
                    if (screen != Screen.Notebook && activity != "idle") LiveLabel(activity)
                    when (screen) {
                        Screen.Notebook -> {
                            NotebookSearch(search) { search = it }
                            val selectedSpeech = SpeechProvider.selected(ctx)
                            val needsKey = remember(revision, selectedSpeech) { !selectedSpeech.configured(ctx) }
                            LazyColumn(Modifier.weight(1f), state = listState, contentPadding = PaddingValues(top = 20.dp, bottom = 20.dp)) {
                                if (query.isEmpty()) {
                                    item(key = "device-card") { RingPlate(pairedID != null, expanded = false, activity = activity) { open(Screen.Ring) } }
                                    if (needsKey) item { Line("Set up transcription", { open(Screen.Transcription) }) }
                                }
                                if (entries.isEmpty()) item {
                                    Column(Modifier.fillMaxWidth().padding(vertical = 40.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                                        Text(if (query.isEmpty()) "Your first note" else "No matching notes", style = MaterialTheme.typography.titleMedium)
                                        Text(if (query.isEmpty()) "Hold your ring to capture a thought, or tap New note." else "Try a different word.",
                                            style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
                                    }
                                }
                                entries.groupBy { day(it.time) }.forEach { (group, records) ->
                                    item { Text(group, Modifier.padding(top = 22.dp, bottom = 2.dp), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, color = colors.onSurfaceVariant) }
                                    items(records, key = { it.id }) { entry ->
                                        Column(Modifier.fillMaxWidth().clickable { editId = entry.id; open(Screen.Entry) }.padding(vertical = 13.dp),
                                            verticalArrangement = Arrangement.spacedBy(5.dp)) {
                                            Text(entry.text.ifBlank { "Ring recording" }, style = MaterialTheme.typography.bodyLarge,
                                                maxLines = 3, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis)
                                            Text(DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(entry.time)),
                                                style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                                        }
                                        HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.6f))

                                    }
                                }
                            }
                        }
                        Screen.Ring -> RingPage(ctx, index, paired, rings) { open(Screen.GestureAgent) }
                        Screen.GestureAgent -> RingAgentPicker { open(Screen.Agent) }
                        Screen.Entry -> key(editId) {
                            val initial = remember { Entry() }
                            val entry = remember(revision) { Entry.load(ctx, editId) } ?: initial
                            Editor(ctx, entry, playback, ::back)
                        }
                        Screen.Settings -> Column(Modifier.verticalScroll(rememberScrollState()).padding(top = 10.dp)) {
                            SectionTitle("Dictation")
                            Panel {
                                ControlRow("Transcription", Icons.Outlined.GraphicEq, SpeechProvider.selected(ctx).let { "${it.label} · ${it.model}" }, opensScreen = true) { open(Screen.Transcription) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Webhook", Icons.Outlined.Send, "Send transcripts to your endpoint", opensScreen = true) { open(Screen.Agent) }
                                HorizontalDivider()
                                ControlRow("Keyboard", Icons.Outlined.Keyboard, opensScreen = true) { open(Screen.Keyboard) }
                            }
                            Spacer(Modifier.height(26.dp))
                            SectionTitle("Devices")
                            Panel {
                                ControlRow("Your ring", Icons.Outlined.Bluetooth, if (pairedID != null) "Index 01 · Paired" else "Pair an Index 01", opensScreen = true) { open(Screen.Ring) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Mac connection", Icons.Outlined.LaptopMac, mac.label, opensScreen = true) { open(Screen.Mac) }
                            }
                        }
                        Screen.Agent -> WebhookSettings()
                        Screen.Transcription -> SpeechSettings(ctx)
                        Screen.Keyboard -> Column(Modifier.verticalScroll(rememberScrollState()).padding(top = 10.dp)) {
                            SectionTitle("Keyboard setup")
                            Panel {
                                ControlRow("Enable Jotring", Icons.Outlined.Keyboard, "Open Android keyboard settings", opensScreen = true) { ctx.startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Choose keyboard", Icons.Outlined.SwapHoriz, "Select Jotring for typing and dictation") { ctx.getSystemService(InputMethodManager::class.java).showInputMethodPicker() }
                            }
                        }
                        Screen.Mac -> MacSettings(ctx)
                    }
                }
            }
            val currentBody by rememberUpdatedState(body)
            NavHost(nav, Screen.Notebook.name, Modifier.fillMaxSize().safeDrawingPadding().imePadding(),
                enterTransition = { slideInHorizontally(tween(210)) { it / 4 } + fadeIn(tween(160)) },
                exitTransition = { fadeOut(tween(110)) },
                popEnterTransition = { slideInHorizontally(tween(190)) { -it / 5 } + fadeIn(tween(150)) },
                popExitTransition = { slideOutHorizontally(tween(180)) { it / 4 } + fadeOut(tween(120)) }) {
                Screen.entries.forEach { screen -> composable(screen.name) { currentBody(screen) } }
            }
        }
    }
}

@Composable private fun LiveLabel(activity: String) {
    Text(if (activity == "recording") "●  Recording on ring" else "Transcribing…", color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.SemiBold)
}

@Composable private fun RingPage(ctx: Context, index: LibIndex, paired: KnownIndexDevice?, rings: List<IndexDevice>, chooseAgent: () -> Unit) {
    val scope = rememberCoroutineScope()
    val scanning by index.isScanning.collectAsState()
    var message by remember { mutableStateOf("") }
    var pairing by remember { mutableStateOf<PairableIndexDevice?>(null) }
    var busy by remember { mutableStateOf(false) }
    val associations = remember { GlobalContext.get().get<IndexPlatformBluetoothAssociations>() }
    var managePairing by rememberSaveable { mutableStateOf(false) }
    var checkingSaved by rememberSaveable { mutableStateOf(false) }
    var settingsRingId by rememberSaveable { mutableStateOf<String?>(null) }
    val permissions = if (Build.VERSION.SDK_INT >= 31) arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
        else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
    fun checkSaved() {
        val bonds = associations.updateAssociations()
        message = when {
            bonds == null -> "Turn on Bluetooth and allow Nearby devices to check your saved pairing."
            bonds.any { it.deviceName.contains("Pebble Index", ignoreCase = true) } ->
                "Found a saved ring. Hold its button to wake it and reconnect."
            else -> "No saved Pebble Index found. Wake the ring and tap Scan for ring."
        }
    }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        if (permissions.any { ctx.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }) {
            message = "Allow Nearby devices to find your ring."
        } else if (checkingSaved) {
            checkSaved()
        } else {
            associations.updateAssociations()
            index.startScan()
        }
        checkingSaved = false
    }
    val bluetoothSettings = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        val bonds = associations.updateAssociations()
        val previous = settingsRingId
        settingsRingId = null
        message = when {
            bonds == null -> "Turn on Bluetooth and allow Nearby devices to check the pairing."
            previous != null && bonds.any { it.identifier.asString.equals(previous, ignoreCase = true) } ->
                "Your ring is still paired with Android."
            previous != null -> "Pairing removed. Wake the ring and tap Scan for ring."
            else -> "Wake the ring and tap Scan for ring to pair it again."
        }
    }
    fun openBluetoothSettings() {
        settingsRingId = paired?.identifier?.asString
        managePairing = false
        try {
            bluetoothSettings.launch(Intent(Settings.ACTION_BLUETOOTH_SETTINGS))
        } catch (_: android.content.ActivityNotFoundException) {
            message = "Open Android Settings → Connected devices to manage the ring pairing."
        }
    }
    LaunchedEffect(associations) { associations.updateAssociations() }
    DisposableEffect(index) { onDispose { if (index.isScanning.value) index.stopScan() } }
    var measuring by remember { mutableStateOf(false) }
    var signal by remember(paired?.identifier) { mutableStateOf<String?>(null) }
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(top = 16.dp, bottom = 32.dp),
        verticalArrangement = Arrangement.spacedBy(32.dp)) {
        RingPlate(paired != null, expanded = true)
        val gestureTitle by produceState("…") { value = jotringAgent.gestureTitle() }
        Column {
            SectionTitle("Gestures")
            Panel {
                Row(Modifier.fillMaxWidth().heightIn(min = 58.dp).padding(horizontal = 12.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(13.dp)) {
                    Icon(Icons.Outlined.Mic, null, Modifier.size(22.dp))
                    Column {
                        Text("Hold to speak", fontWeight = FontWeight.Medium)
                        Text("Dictate into the active app or save to Notebook",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                ControlRow("Click, then hold", Icons.Outlined.Send, gestureTitle, opensScreen = true, click = chooseAgent)
            }
        }
        if (paired != null) {
            val device = paired as? InterviewedIndexDevice
            val batteryStore = remember { GlobalContext.get().get<RingBatteryLifeStore>() }
            val battery by produceState<RingBatteryLifeState?>(null, paired) {
                batteryStore.changes.collect { value = batteryStore.localState(device?.serialNumber ?: batteryStore.connectedSerial(paired.identifier.asString)) }
            }
            Column {
                SectionTitle("Device")
                Detail("Bluetooth name", paired.name)
                device?.let { Detail("Firmware", it.firmwareVersion); Detail("Serial number", it.serialNumber) }
                Detail("Battery estimate", when (val b = battery) {
                    is RingBatteryLifeState.Estimated -> "${b.remainingPct}%"
                    is RingBatteryLifeState.Learning -> if (b.daysCollected == 0) "Gathering readings" else "Learning · ${b.daysCollected}d"
                    else -> "No estimate yet"
                })
                if (device == null) Detail("Pairing ID", paired.identifier.asPlatformAddress)
            }
            Column {
                SectionTitle("Connection")
                Panel {
                    ControlRow("Bluetooth signal", Icons.Outlined.NetworkCheck,
                        if (measuring) "Checking…" else signal ?: "Check signal", enabled = !measuring && !busy) {
                        measuring = true
                        scope.launch {
                            try {
                                val result = paired.measureRSSI().deviceRSSI
                                signal = if (result.isFinite()) "${result.toInt()} dBm" else "No response. Wake the ring and try again."
                            } catch (cancel: CancellationException) { throw cancel }
                            catch (_: Exception) { signal = "No response. Wake the ring and try again." }
                            finally { measuring = false }
                        }
                    }
                    HorizontalDivider()
                    ControlRow("Restart recording sync", Icons.Outlined.Refresh, "Use this if new recordings stop appearing.", enabled = !measuring && !busy) {
                        busy = true
                        scope.launch {
                            try {
                                val prefs = GlobalContext.get().get<Preferences>()
                                if (prefs.ringPaired.value.equals(paired.identifier.asString, ignoreCase = true)) {
                                    GlobalContext.get().get<RingTransferRepository>().markTransfersAsPreviousIndexIteration()
                                    prefs.setLastSyncIndex(null)
                                    message = "Recording sync restarted. Wake your ring to reconnect."
                                } else message = "The paired ring has changed."
                            } catch (cancel: CancellationException) { throw cancel }
                            catch (_: Exception) { message = "Couldn’t restart recording sync. Try again." }
                            finally { busy = false }
                        }
                    }
                }
            }
        } else Column {
            SectionTitle("Pair a ring")
            Panel {
                ControlRow(if (scanning) "Stop scan" else "Scan for ring", Icons.Outlined.BluetoothSearching,
                    if (scanning) "Looking for nearby rings…" else "Press the ring button to make it discoverable", enabled = !busy) {
                    if (scanning) index.stopScan() else if (permissions.all { ctx.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }) index.startScan() else ask.launch(permissions)
                }
                rings.filterIsInstance<PairableIndexDevice>().forEach { ring ->
                    HorizontalDivider()
                    ControlRow("Pair " + ring.name, Icons.Outlined.AddLink, enabled = !busy) {
                        val bonded = associations.updateAssociations()?.any { it.identifier == ring.identifier } == true
                        if (bonded) { message = "Android remembers this ring."; managePairing = true }
                        else pairing = ring
                    }
                }
            }
            Spacer(Modifier.height(12.dp))
            Panel { ControlRow("Previously paired ring?", Icons.Outlined.Link, enabled = !busy) { managePairing = true } }
        }
        if (message.isNotEmpty()) Text(message, style = MaterialTheme.typography.bodyMedium)
        if (paired != null) TextButton(onClick = { managePairing = true }, enabled = !measuring && !busy,
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp), shape = RoundedCornerShape(12.dp),
            colors = ButtonDefaults.textButtonColors(containerColor = MaterialTheme.colorScheme.surfaceVariant,
                contentColor = MaterialTheme.colorScheme.error)) { Text("Forget this ring") }
    }
    if (managePairing) {
        val ringName = paired?.name ?: "Pebble Index"
        val address = paired?.identifier?.asPlatformAddress
        val companion = remember { ctx.getSystemService(CompanionDeviceManager::class.java) }
        val associationId = remember(address) {
            if (Build.VERSION.SDK_INT >= 36 && address != null)
                runCatching { companion?.myAssociations?.firstOrNull {
                    address.equals(it.deviceMacAddress?.toString(), ignoreCase = true)
                }?.id }.getOrNull()
            else null
        }
        AlertDialog(onDismissRequest = { managePairing = false },
            title = { Text(if (paired == null) "Previously paired ring?" else "Forget $ringName?") },
            text = { Column {
                Text(if (associationId != null) "Remove the Bluetooth pairing for $ringName from this phone? You can scan for it again. Your Notebook entries stay on this phone."
                     else "To pair again, open Bluetooth settings, select $ringName under saved devices, and tap Forget or Unpair. Then return here and scan. Your Notebook entries stay on this phone.")
                if (paired == null) Line("Use existing pairing", {
                    managePairing = false
                    if (permissions.all { ctx.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }) checkSaved()
                    else { checkingSaved = true; ask.launch(permissions) }
                })
            } },
            confirmButton = {
                if (Build.VERSION.SDK_INT >= 36 && associationId != null && address != null) {
                    Line("Forget ring", {
                        managePairing = false
                        val accepted = runCatching { companion?.removeBond(associationId) == true }.getOrDefault(false)
                        if (accepted) {
                            message = "Removing pairing…"
                            busy = true
                            scope.launch {
                                try {
                                    val removed = withTimeoutOrNull(10000) {
                                        associations.associations.first { bonds ->
                                            bonds != null && bonds.none { address.equals(it.identifier.asPlatformAddress, ignoreCase = true) }
                                        }
                                    } != null
                                    message = if (removed) "Pairing removed. Wake the ring and tap Scan for ring."
                                              else "Check the ring under saved devices in Bluetooth settings."
                                    if (!removed) openBluetoothSettings()
                                } finally { busy = false }
                            }
                        } else openBluetoothSettings()
                    })
                } else Line("Open Bluetooth settings", ::openBluetoothSettings)
            },
            dismissButton = { Line("Cancel", { managePairing = false }) })
    }
    pairing?.let { target -> AlertDialog(onDismissRequest = { pairing = null }, title = { Text("Pair ${target.name}?") },
        text = { Text("Pairing clears unsynced recordings on the ring. Sync anything you want to keep first.") },
        confirmButton = { TextButton(onClick = { pairing = null; busy = true; scope.launch {
            try { message = if (target.pair() == IndexPairingResult.Success) { index.stopScan(); "Ring paired" } else "Pairing failed. Wake the ring and try again." }
            catch (e: Exception) { message = "Pairing failed." } finally { busy = false }
        } }) { Text("Pair ring") } }, dismissButton = { Line("Cancel", { pairing = null }) }) }
}

private fun clipLabel(status: String) = when (status) {
    "ready" -> "Ring audio"
    "failed" -> "Audio saved · Transcription failed"
    "silent" -> "Audio saved · No words detected"
    else -> "Audio saved"
}

@Composable private fun Editor(ctx: Context, entry: Entry, playback: RecordingPlayback, close: () -> Unit) {
    var draft by rememberSaveable { mutableStateOf<String?>(null) }
    val text = draft ?: entry.text
    val clip = ctx.book().getString("clip.${entry.id}", null)
    val reviewScope = rememberCoroutineScope()
    var reviewing by remember { mutableStateOf(false) }
    var reviewStatus by remember { mutableStateOf("") }
    var deleting by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(14.dp)) {
        if (clip != null) {
            PlayRecording(entry.id, playback)
            val provider = SpeechProvider.selected(ctx)
            if (provider.configured(ctx)) {
                val retryLabel = if (provider == SpeechProvider.OnDevice) "Transcribe again on this phone" else "Transcribe again with ${provider.label}"
                Line(if (reviewing) "Transcribing…" else retryLabel, {
                    if (!reviewing) {
                        reviewing = true
                        reviewStatus = ""
                        reviewScope.launch {
                            try {
                                val words = withContext(Dispatchers.IO) {
                                    provider.transcribe(ctx, speechFile(ctx, entry.id))
                                }
                                if (words.isNotBlank()) draft = words
                                reviewStatus = if (words.isBlank()) "No speech was recognized." else "Review the text and tap Save to keep it."
                            } catch (cancel: CancellationException) { throw cancel }
                            catch (_: Exception) { reviewStatus = if (provider == SpeechProvider.OnDevice) "Couldn’t transcribe this recording on this phone." else "Couldn’t transcribe this recording. Check your connection and provider key." }
                            finally { reviewing = false }
                        }
                    }
                })
            }
            if (reviewStatus.isNotEmpty()) Text(reviewStatus, style = MaterialTheme.typography.bodySmall)
            if (clip == "failed" || clip == "silent") Text(clipLabel(clip), style = MaterialTheme.typography.bodySmall)
        }
        OutlinedTextField(text, { draft = it }, Modifier.fillMaxWidth(), minLines = 5, readOnly = reviewing, label = { Text("Note") })
        Action("Save", {
            entry.copy(text = text.trim()).save(ctx)
            close()
        }, text.isNotBlank() || clip != null)
        if (Entry.load(ctx, entry.id) != null) {
            NoteAgentAction(entry.id, text)
            Line("Delete entry", { deleting = true })
        }
    }
    if (deleting) AlertDialog(onDismissRequest = { deleting = false }, title = { Text("Delete this entry?") },
        confirmButton = { Line("Delete", { entry.delete(ctx); close() }) },
        dismissButton = { Line("Cancel", { deleting = false }) })
}

@Composable private fun SpeechSettings(ctx: Context) {
    var provider by remember { mutableStateOf(SpeechProvider.selected(ctx)) }
    var setup by rememberSaveable { mutableStateOf<SpeechProvider?>(null) }
    val configured = provider.configured(ctx)
    fun select(option: SpeechProvider) {
        val changed = provider != option
        ctx.book().edit().putString("speech.provider", option.key).remove("speech.issue").apply()
        provider = option
        JotringSpeech.resume(ctx, providerChanged = changed)
    }
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(top = 12.dp, bottom = 32.dp),
        verticalArrangement = Arrangement.spacedBy(28.dp)) {
        Column {
            SectionTitle("On this phone")
            Panel {
                ProviderRow("Cactus Whistle", provider == SpeechProvider.OnDevice, cloud = false) {
                    if (provider != SpeechProvider.OnDevice) select(SpeechProvider.OnDevice)
                }
            }
        }
        Column {
            SectionTitle("Cloud services")
            Panel {
                SpeechProvider.entries.filter { it != SpeechProvider.OnDevice }.forEachIndexed { i, option ->
                    if (i > 0) HorizontalDivider()
                    ProviderRow(option.label, provider == option, cloud = true, needsKey = provider == option && !configured) { setup = option }
                }
            }
            Text("All providers currently transcribe in English.", Modifier.padding(top = 10.dp),
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        ctx.book().getString("speech.issue", null)?.let { Text(it); Line("Retry transcription", { JotringSpeech.resume(ctx) }) }
    }
    setup?.let { service ->
        CloudKeySheet(ctx, service, provider == service, onUse = { select(service); setup = null }, close = { setup = null })
    }
}

@Composable private fun ProviderRow(name: String, selected: Boolean, cloud: Boolean, needsKey: Boolean = false, open: () -> Unit) {
    Row(Modifier.fillMaxWidth().clickable(onClick = open).heightIn(min = 54.dp).padding(horizontal = 16.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(name, Modifier.weight(1f))
        if (needsKey) Text("Set up", style = MaterialTheme.typography.bodySmall)
        else if (selected) Icon(Icons.Outlined.Check, "Selected", tint = MaterialTheme.colorScheme.primary)
        if (cloud) Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun CloudKeySheet(ctx: Context, service: SpeechProvider, selected: Boolean, onUse: () -> Unit, close: () -> Unit) {
    var saved by remember(service) { mutableStateOf(service.configured(ctx)) }
    var replacing by remember(service) { mutableStateOf(false) }
    var key by remember(service) { mutableStateOf("") }
    var menu by remember { mutableStateOf(false) }
    var confirmRemoval by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val needsInput = !saved || replacing
    ModalBottomSheet(onDismissRequest = close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(start = 24.dp, end = 24.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Text(service.label, style = MaterialTheme.typography.headlineSmall)
            if (needsInput) {
                OutlinedTextField(key, { key = it; error = null }, Modifier.fillMaxWidth(), singleLine = true,
                    label = { Text(if (replacing) "New API key" else "API key") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    visualTransformation = PasswordVisualTransformation(), shape = RoundedCornerShape(12.dp))
            } else Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("API key saved", Modifier.weight(1f))
                Box {
                    IconButton(onClick = { menu = true }) { Icon(Icons.Outlined.MoreVert, "Manage API key") }
                    DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                        DropdownMenuItem(text = { Text("Replace key") }, onClick = { menu = false; replacing = true })
                        DropdownMenuItem(text = { Text("Remove key") }, onClick = { menu = false; confirmRemoval = true })
                    }
                }
            }
            Text("When selected, ${service.label} receives your ring audio for transcription.",
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            if (needsInput || !selected) Action(if (selected && replacing) "Save changes" else "Use ${service.label}", {
                try {
                    if (needsInput) Secrets.save(ctx, service.key, key.trim())
                    onUse()
                } catch (_: Exception) { error = "Couldn’t save the key on this phone. Try again." }
            }, !needsInput || (key.isNotBlank() && key.trim().none(Char::isWhitespace)))
            Line(if (selected && saved && !replacing) "Done" else "Cancel", close)
        }
    }
    if (confirmRemoval) AlertDialog(onDismissRequest = { confirmRemoval = false },
        title = { Text("Remove the ${service.label} API key from this phone?") },
        confirmButton = { Line("Remove key", {
            if (ctx.getSharedPreferences("jotring.credentials", Context.MODE_PRIVATE).edit().remove(service.key).commit()) {
                saved = false
                replacing = false
                key = ""
                if (selected) ctx.book().edit().remove("speech.issue").apply()
            } else error = "Couldn’t remove the saved key. Try again."
            confirmRemoval = false
        }) }, dismissButton = { Line("Cancel", { confirmRemoval = false }) })
}

@Composable private fun MacSettings(ctx: Context) {
    val scope = rememberCoroutineScope()
    var message by remember { mutableStateOf("") }
    val file = remember { File(File(ctx.cacheDir, "jotring-pair").apply { mkdirs() }, "code.jpg") }
    val uri = remember { FileProvider.getUriForFile(ctx,ctx.packageName + ".fileprovider",file) }
    fun pair(read: suspend () -> String?) {
        scope.launch {
            message = "Reading pairing code…"
            message = runCatching {
                val code = withContext(Dispatchers.IO) { read() } ?: error("Unreadable code")
                MacLink.pair(ctx,code); withContext(Dispatchers.IO) { MacLink.refresh(ctx) }; ""
            }.fold({ it }, { "Couldn’t pair. Open a fresh code on the Mac and use the same Wi-Fi." })
        }
    }
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { ok ->
        if (ok) pair { try { loadScaledBitmap(ctx.contentResolver,uri)?.let(::decodeQrCode) } finally { file.delete() } }
        else file.delete()
    }
    val photo = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { source ->
        if (source != null) pair { loadScaledBitmap(ctx.contentResolver,source)?.let(::decodeQrCode) }
    }
    val mac by MacLink.presence.collectAsState()
    val paired = mac.label != "Not paired"
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(top = 10.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)) {
        if (paired) Detail(mac.name, mac.label)
        else Text("In Jotring on your Mac, click + next to Phones.", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Panel {
            ControlRow("Scan Mac code", Icons.Outlined.QrCodeScanner) { runCatching { camera.launch(uri) }.onFailure { message = "Camera unavailable. Choose a QR image instead." } }
            HorizontalDivider()
            ControlRow("Choose QR image", Icons.Outlined.Image) { photo.launch("image/*") }
            if (paired) {
                HorizontalDivider()
                ControlRow("Check connection", Icons.Outlined.LaptopMac, enabled = message != "Checking connection…") {
                    message = "Checking connection…"
                    scope.launch {
                        withContext(Dispatchers.IO) { MacLink.refresh(ctx) }
                        val result = MacLink.presence.value
                        message = if (result.label == "Connected") "Connected to ${result.name}." else "Mac unavailable. Open Jotring on your Mac and check that both devices are on the same Wi-Fi."
                    }
                }
            }
        }
        if (message.isNotBlank()) Text(message)
    }
}

@Composable private fun NoteAgentAction(id: String, text: String) {
    val scope = rememberCoroutineScope()
    var enabled by remember { mutableStateOf(false) }
    var sending by remember { mutableStateOf(false) }
    val revision by jotringAgent.statusChanges.collectAsState()
    val status = remember(id, revision) { jotringAgent.status(id) }
    val context = LocalContext.current
    LaunchedEffect(id) { enabled = jotringAgent.title().isNotEmpty() }
    if (text.isNotBlank()) Line("Share text to an app", {
        val intent = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
        context.startActivity(Intent.createChooser(intent, "Send note to"))
    })
    if (enabled) Action(if (sending) "Sending…" else "Send to webhook", {
        sending = true
        scope.launch { try { jotringAgent.send(id, text, null) } finally { sending = false } }
    }, !sending && text.isNotBlank())
    if (status.isNotEmpty()) Text(status, style = MaterialTheme.typography.bodySmall)
}
