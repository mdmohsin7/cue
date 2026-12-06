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
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.ui.platform.LocalFocusManager
import androidx.activity.compose.BackHandler
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.navigation.compose.*
import androidx.lifecycle.repeatOnLifecycle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.*
import androidx.core.content.FileProvider
import coredevices.libindex.database.repository.RingTransferRepository
import coredevices.libindex.LibIndex
import coredevices.libindex.device.*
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
    CloudNotebook.recoverSession(context)
    CaptureState.start(context)
    JotringSpeech.resume(context)
    CloudNotebook.schedule(context)
}

@Composable private fun Action(text: String, click: () -> Unit, enabled: Boolean = true) {
    Button(onClick = click, enabled = enabled) { Text(text) }
}
@Composable private fun Line(text: String, click: () -> Unit) {
    TextButton(onClick = click) { Text(text) }
}
internal fun day(time: Long): String {
    val calendar = Calendar.getInstance()
    val fmt = DateFormat.getDateInstance(DateFormat.MEDIUM)
    val label = fmt.format(Date(time))
    if (label == fmt.format(calendar.time)) return "Today"
    calendar.add(Calendar.DAY_OF_YEAR, -1)
    return if (label == fmt.format(calendar.time)) "Yesterday" else label
}
private enum class Screen(val title: String) {
    Welcome("Welcome"), Account("Account"), Recall("Chat"), Notebook("Cue"), ListDetail("List"), Settings("Settings"), Replies("Replies & notifications"), Agent("Webhook"), AgentAccounts("Agent accounts"), GestureAgent("Click, then hold"), Transcription("Transcription"), Keyboard("Keyboard"),
    Mac("Mac connection"), Ring("Your ring"), Setup("Getting started"), Dictation("Universal dictation"), History("Recent dictations"), PhonePractice("On this phone"), MacPractice("On my Mac")
}

@Composable private fun SettingsStack(
    index: @Composable ((Screen) -> Unit) -> Unit,
    page: @Composable (Screen, () -> Unit) -> Unit
) {
    var detail by rememberSaveable { mutableStateOf<Screen?>(null) }
    val focus = LocalFocusManager.current
    fun closeDetail() { focus.clearFocus(); detail = null }
    BackHandler(detail != null) { closeDetail() }

    Box(Modifier.fillMaxSize()) {
        // Keep the measured list and its scroll position available for the first frame of Back.
        Box(Modifier.fillMaxSize().graphicsLayer().then(if (detail == null) Modifier else Modifier.clearAndSetSemantics {})) {
            index { focus.clearFocus(); detail = it }
        }
        AnimatedContent(detail, modifier = Modifier.fillMaxSize(), transitionSpec = {
            if (targetState == null) {
                EnterTransition.None togetherWith slideOutOfContainer(AnimatedContentTransitionScope.SlideDirection.End, tween(175))
            } else {
                slideIntoContainer(AnimatedContentTransitionScope.SlideDirection.Start, tween(200)) togetherWith ExitTransition.None
            }
        }, label = "Settings detail") { screen ->
            if (screen != null) {
                // The full-size detail also owns hits in the empty space between its controls.
                Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface).pointerInput(Unit) {}) {
                    page(screen, ::closeDetail)
                }
            } else Spacer(Modifier.fillMaxSize())
        }
    }
}

@Composable fun JotringNotebook(reminderEntry: String?, agentAccounts: @Composable (String) -> Unit, opened: () -> Unit) {
    val ctx = LocalContext.current
    val prefs = remember { ctx.book() }
    var revision by remember { mutableIntStateOf(0) }
    var notesRevision by remember { mutableIntStateOf(0) }
    DisposableEffect(prefs) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, name ->
            revision++
            if (name == null || name == "cloud.active" || name.startsWith("note.") || name.startsWith("cloud.owner.")) notesRevision++
        }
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
    var editId by rememberSaveable { mutableStateOf<String?>(null) }
    var homeTab by rememberSaveable { mutableStateOf(HomeTab.Notes) }
    var targetItem by rememberSaveable { mutableStateOf<String?>(null) }
    var targetList by rememberSaveable { mutableStateOf<String?>(null) }
    fun openCollection(tab: HomeTab, item: String?, list: String? = null) {
        targetList = list
        homeTab = tab
        targetItem = item
        if (nav.currentDestination?.route != Screen.Notebook.name) open(Screen.Notebook)
        if (tab == HomeTab.Lists && list != null) open(Screen.ListDetail)
    }
    LaunchedEffect(reminderEntry) { reminderEntry?.let {
        if (it == ChatReminders.destination || it.startsWith(ChatReminders.destination + "/")) {
            val parts = it.split('/')
            val owner = CloudNotebook.active(ctx)
            val id = if (parts.size == 3 && android.net.Uri.decode(parts[1]) == owner) android.net.Uri.decode(parts[2]) else null
            openCollection(HomeTab.Reminders, id)
        }
        else if (it == Recall.destination) open(Screen.Recall)
        else if (CloudNotebook.visible(ctx, it) && Entry.load(ctx, it) != null) { editId = it }
        opened()
    } }
    val pendingRecall = remember(revision) { prefs.getString("cloud.result", null) }
    LaunchedEffect(pendingRecall) {
        if (pendingRecall != null) {
            if (Recall.saved(ctx) != null) open(Screen.Recall)
            prefs.edit().remove("cloud.result").apply()
        }
    }
    val allEntries = remember(notesRevision) { Entry.all(ctx) }
    val notes = remember(allEntries) { allEntries.filter { it.dictationTarget == null } }
    val query = search.trim()
    val notebookAccount = remember(CloudNotebook.active(ctx)) { CloudAccount.read(ctx) }
    val entries = remember(notes, query) {
        if (query.isEmpty()) notes else notes.filter { it.text.ifBlank { "Voice note" }.contains(query, ignoreCase = true) || it.imageDescription?.contains(query, ignoreCase = true) == true }
    }
    val index = remember { GlobalContext.get().get<LibIndex>() }
    val rings by index.rings.collectAsState()
    val paired = rings.filterIsInstance<KnownIndexDevice>().firstOrNull()
    val pairedID by remember { GlobalContext.get().get<Preferences>() }.ringPaired.collectAsState()
    ForegroundRingMonitor(ctx, pairedID)
    val mac by MacLink.presence.collectAsState()
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    val owner = CloudNotebook.active(ctx)
    LaunchedEffect(ctx, lifecycle, owner) {
        if (owner == null) return@LaunchedEffect
        lifecycle.repeatOnLifecycle(androidx.lifecycle.Lifecycle.State.RESUMED) {
            while (isActive) {
                CloudNotebook.schedule(ctx)
                delay(15_000)
            }
        }
    }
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
    val colors = journalColors()
    val start = rememberSaveable {
        when {
            reminderEntry != null || prefs.getBoolean("setup.visited", false) -> Screen.Notebook
            prefs.getBoolean("setup.accountDone", false) -> Screen.Setup
            prefs.getBoolean("setup.started", false) -> Screen.Welcome
            allEntries.isNotEmpty() -> Screen.Notebook
            else -> Screen.Welcome
        }
    }
    LaunchedEffect(start) {
        if (start == Screen.Welcome) prefs.edit().putBoolean("setup.started", true).apply()
        if (start == Screen.Notebook) prefs.edit().putBoolean("setup.visited", true).apply()
    }
    fun finishSetup() {
        prefs.edit().putBoolean("setup.visited", true).apply()
        if (!nav.popBackStack(Screen.Notebook.name, false)) {
            nav.navigate(Screen.Notebook.name) { popUpTo(nav.graph.id) { inclusive = false }; launchSingleTop = true }
        }
    }
    MaterialTheme(colorScheme = colors) {
        Surface(Modifier.fillMaxSize(), color = colors.surface) {
            val body: @Composable (Screen, () -> Unit, (Screen) -> Unit) -> Unit = { screen, navigateBack, openSetting ->
                var setupStep by rememberSaveable { mutableIntStateOf(0) }
                val guideBack: () -> Unit = { if (setupStep > 0) setupStep-- else finishSetup() }
                val chat = screen == Screen.Recall
                NotebookScreen(if (screen == Screen.ListDetail) targetList ?: "List" else if (chat || screen == Screen.Notebook || screen == Screen.Welcome) null else screen.title,
                    if (screen == Screen.Notebook || screen == Screen.Welcome) null else if (screen == Screen.Setup) guideBack else navigateBack) {
                    if (!chat && screen != Screen.Notebook && screen != Screen.Setup && activity != "idle") LiveLabel(activity)
                    when (screen) {
                        Screen.Welcome -> AccountScreen(revision, continueSetup = {
                            prefs.edit().putBoolean("setup.accountDone", true).apply()
                            nav.navigate(Screen.Setup.name) { popUpTo(Screen.Welcome.name) { inclusive = true }; launchSingleTop = true }
                        })
                        Screen.Account -> AccountScreen(revision)
                        Screen.Recall -> ChatScreen(revision, ::openCollection, ::back,
                            { editId = it }) { if (activity != "idle") LiveLabel(activity) }
                        Screen.Notebook -> JournalHome(entries, search, { search = it }, notebookAccount, pairedID != null, activity,
                            !SpeechProvider.selected(ctx).configured(ctx), { open(Screen.Transcription) },
                            { open(Screen.Ring) }, { open(Screen.Settings) }, { editId = it },
                            { open(Screen.Recall) }, homeTab, { homeTab = it; targetItem = null; targetList = null }) { page ->
                            CollectionHome(page, revision, targetItem.takeIf { page == homeTab && (page == HomeTab.Reminders || targetList == null) }, null, { targetItem = null }, { editId = it }) { name ->
                                targetList = name
                                targetItem = null
                                open(Screen.ListDetail)
                            }
                        }
                        Screen.History -> androidx.compose.foundation.lazy.LazyColumn {
                            val history = allEntries.filter { it.dictationTarget != null }
                            if (history.isEmpty()) item {
                                Text("No recent dictations", Modifier.padding(20.dp),
                                    color = colors.onSurfaceVariant)
                            }
                            items(history.size, key = { history[it].id }) { index ->
                                val entry = history[index]
                                ListItem(headlineContent = { Text(entry.text.ifBlank { "Audio recording" }, maxLines = 3,
                                    overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis) },
                                    supportingContent = { Text((if (entry.dictationTarget == "mac") "Mac" else "Android") +
                                        " · " + DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(entry.time))) },
                                    modifier = Modifier.clickable { editId = entry.id })
                            }
                        }
                        Screen.ListDetail -> CollectionHome(HomeTab.Lists, revision, targetItem, targetList, { targetItem = null }, { editId = it },
                            closeList = { targetItem = null; targetList = null; back() }, openList = { name -> targetList = name })
                        Screen.Setup -> RingGuide(setupStep, { setupStep = it }, pairedID != null, notes, activity, { open(Screen.Ring) },
                            { open(Screen.Transcription) }, { open(Screen.Dictation) }, ::finishSetup)
                        Screen.Dictation -> DictationDestinations({ open(Screen.PhonePractice) }, { open(Screen.MacPractice) })
                        Screen.PhonePractice -> PhonePractice(allEntries, { open(Screen.Keyboard) }, ::finishSetup)
                        Screen.MacPractice -> if (mac.label == "Not paired") {
                            MacSettings(ctx, waitingForPage = false)
                        } else MacPractice(mac, { open(Screen.Mac) }, ::finishSetup)
                        Screen.Ring -> RingPage(ctx, index, paired, rings) { open(Screen.GestureAgent) }
                        Screen.GestureAgent -> RingAgentPicker({ open(Screen.Agent) }, { open(Screen.Account) })
                        Screen.Settings -> Column(Modifier.verticalScroll(rememberScrollState()).padding(top = 10.dp)) {
                            Panel {
                                ControlRow("Account", Icons.Outlined.AccountCircle, opensScreen = true) { openSetting(Screen.Account) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Replies & notifications", Icons.Outlined.Notifications, opensScreen = true) { openSetting(Screen.Replies) }
                            }
                            Spacer(Modifier.height(24.dp))
                            SectionTitle("Dictation")
                            Panel {
                                ControlRow("Universal dictation", Icons.Outlined.Mic, opensScreen = true) { openSetting(Screen.Dictation) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Recent dictations", Icons.Outlined.History, opensScreen = true) { openSetting(Screen.History) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Transcription", Icons.Outlined.GraphicEq, SpeechProvider.selected(ctx).let { "${it.label} · ${it.model}" }, opensScreen = true) { openSetting(Screen.Transcription) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Keyboard", Icons.Outlined.Keyboard, opensScreen = true) { openSetting(Screen.Keyboard) }
                            }
                            Spacer(Modifier.height(26.dp))
                            SectionTitle("Connections")
                            Panel {
                                CalendarPermissionControl()
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Agent accounts", Icons.Outlined.Forum, opensScreen = true) { openSetting(Screen.AgentAccounts) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Webhook", Icons.Outlined.Link, opensScreen = true) { openSetting(Screen.Agent) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Mac connection", Icons.Outlined.LaptopMac, mac.label, opensScreen = true) { openSetting(Screen.Mac) }
                            }
                        }
                        Screen.Replies -> Column(Modifier.verticalScroll(rememberScrollState()).padding(top = 10.dp)) {
                            Panel {
                                ControlRow("Notification settings", Icons.Outlined.Notifications, "Ring replies and reminders", opensScreen = true) {
                                    ctx.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                                        .putExtra(Settings.EXTRA_APP_PACKAGE, ctx.packageName))
                                }
                                HorizontalDivider(color = colors.outlineVariant)
                                SpokenRepliesSetting(ctx, owner)
                            }
                        }
                        Screen.AgentAccounts -> agentAccounts(owner.orEmpty())
                        Screen.Agent -> WebhookSettings()
                        Screen.Transcription -> SpeechSettings(ctx)
                        Screen.Keyboard -> Column(Modifier.verticalScroll(rememberScrollState()).padding(top = 10.dp)) {
                            SectionTitle("Keyboard setup")
                            Panel {
                                ControlRow("Enable Cue", Icons.Outlined.Keyboard, "Open Android keyboard settings", opensScreen = true) { ctx.startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)) }
                                HorizontalDivider(color = colors.outlineVariant)
                                ControlRow("Choose keyboard", Icons.Outlined.SwapHoriz, "Select Cue for typing and dictation") { ctx.getSystemService(InputMethodManager::class.java).showInputMethodPicker() }
                            }
                        }
                        Screen.Mac -> MacSettings(ctx, remember(revision) { prefs.all.keys.any { it.startsWith("speech.waitingPage.") } })
                    }
                }
            }
            val currentBody by rememberUpdatedState(body)
            NavHost(nav, start.name, Modifier.fillMaxSize().safeDrawingPadding().imePadding(),
                enterTransition = { slideInHorizontally(tween(210)) { it / 4 } + fadeIn(tween(160)) },
                exitTransition = { fadeOut(tween(110)) },
                popEnterTransition = { slideInHorizontally(tween(190)) { -it / 5 } + fadeIn(tween(150)) },
                popExitTransition = { slideOutHorizontally(tween(180)) { it / 4 } + fadeOut(tween(120)) }) {
                Screen.entries.forEach { screen ->
                    composable(screen.name) {
                        if (screen == Screen.Settings) SettingsStack(
                            index = { openDetail -> currentBody(Screen.Settings, ::back, openDetail) },
                            page = { detail, close -> currentBody(detail, close, ::open) }
                        ) else currentBody(screen, ::back, ::open)
                    }
                }
            }
            editId?.let { id ->
                val entry = if (id.isEmpty()) rememberSaveableNewEntry() else allEntries.firstOrNull { it.id == id }
                if (entry != null) key(entry.id) {
                    Editor(ctx, entry, playback, id.isEmpty()) { editId = null }
                }
            }
        }
    }
}

@Composable internal fun LiveLabel(activity: String) {
    val target by CaptureState.recordingLabel.collectAsState()
    val label = when (activity) {
        "recording" -> "●  $target"
        "receiving" -> "Receiving recording…"
        "transcribing" -> "Transcribing…"
        else -> return
    }
    Text(label, color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.SemiBold)
}

@Composable private fun RingUpdateRow(ctx: Context, id: String) {
    val updates = remember { GlobalContext.get().get<coredevices.ring.service.RingFirmwareUpdates>() }
    val latest by updates.status.collectAsState()
    val status = latest.takeIf { it.ringId == id }
    var confirm by remember(id) { mutableStateOf(false) }
    fun server() = CloudAccount.read(ctx)?.server ?: coredevices.ring.BuildKonfig.JOTRING_SERVER_URL
    ControlRow(if (status?.canInstall == true) "Install firmware update" else "Check for firmware update",
        Icons.Outlined.SystemUpdateAlt, detail = status?.message?.takeIf(String::isNotBlank)
            ?: "Firmware updates are optional. Your current firmware supports notes and dictation.",
        enabled = status?.busy != true) {
        if (status?.canInstall == true) confirm = true else updates.check(id, server())
    }
    if (confirm && status?.canInstall == true) AlertDialog(onDismissRequest = { confirm = false },
        title = { Text("Install optional firmware update?") },
        text = { Text(status.message + " This updater can’t restore an older version. Keep the ring near your phone during installation.") },
        confirmButton = { TextButton(onClick = { confirm = false; updates.install(id, server()) }) { Text("Install") } },
        dismissButton = { TextButton(onClick = { confirm = false }) { Text("Keep current firmware") } })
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
            previous != null -> "Pairing removed. Wake the ring and scan again."
            else -> "Wake the ring and scan again."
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
        RingPortrait(paired != null)
        val gestureTitle by produceState("…") { value = androidGestureLabel(jotringAgent.gestureTitle()) }
        Column {
            SectionTitle("Gestures")
            Panel {
                Row(Modifier.fillMaxWidth().heightIn(min = 58.dp).padding(horizontal = 12.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(13.dp)) {
                    Icon(Icons.Outlined.Mic, null, Modifier.size(22.dp))
                    Column {
                        Text("Hold to speak", fontWeight = FontWeight.Medium)
                        Text("Dictate at the cursor or save a note",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                ControlRow("Click, then hold", Icons.Outlined.Send, gestureTitle, opensScreen = true, click = chooseAgent)
                var media by remember { mutableStateOf(ctx.book().getBoolean("ring.media", false)) }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth().padding(12.dp)) {
                    Column(Modifier.weight(1f)) {
                        Text("Media controls", fontWeight = FontWeight.Medium)
                        Text("Tap to play or pause. Double-tap to skip when the Mac is idle.",
                            style = MaterialTheme.typography.bodySmall)
                    }
                    Switch(checked = media, onCheckedChange = {
                        media = it
                        ctx.book().edit().putBoolean("ring.media", it).remove("ring.mediaPausedAt").apply()
                    })
                }
                if (Secrets.read(ctx, "mac") != null) {
                    var enabled by remember { mutableStateOf(ctx.book().getBoolean("mac.ringControls", false)) }
                    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                    Row(Modifier.fillMaxWidth().padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text("Mac ring controls", fontWeight = FontWeight.Medium)
                            Text("Double-tap to open, tap for next, double-tap to run",
                                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Switch(checked = enabled, onCheckedChange = {
                            enabled = it
                            ctx.book().edit().putBoolean("mac.ringControls", it).apply()
                        })
                    }
                    if (enabled && media) {
                        var macFirst by remember { mutableStateOf(ctx.book().getBoolean("ring.macFirst", false)) }
                        Row(Modifier.fillMaxWidth().padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text("Prefer Mac for double-click", modifier = Modifier.weight(1f))
                            Switch(checked = macFirst, onCheckedChange = {
                                macFirst = it
                                ctx.book().edit().putBoolean("ring.macFirst", it).apply()
                            })
                        }
                    }
                }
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
                RingUpdateRow(ctx, paired.identifier.asString)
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
                Text(if (associationId != null) "Unpair $ringName? Your notes stay on this phone."
                     else "In Bluetooth settings, select $ringName and tap Forget or Unpair. Then scan again here. Your notes stay on this phone.")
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
                                    message = if (removed) "Pairing removed. Wake the ring and scan again."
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

@Composable internal fun SpeechSettings(ctx: Context) {
    var provider by remember { mutableStateOf(SpeechProvider.selected(ctx)) }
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
            if (provider == SpeechProvider.OnDevice && CloudAccount.read(ctx) != null) {
                var analyze by remember { mutableStateOf(ctx.book().getBoolean("speech.analyzeLocalCaptures", false)) }
                Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text("Check notes on my server", Modifier.weight(1f))
                    Switch(checked = analyze, onCheckedChange = { enabled ->
                        analyze = enabled
                        ctx.book().edit().putBoolean("speech.analyzeLocalCaptures", enabled).apply()
                    })
                }
                Text("Check synced text for reminders and list items. Audio stays on this phone.",
                    style = MaterialTheme.typography.bodySmall)
            }
        }
        Column {
            Panel {
                ProviderRow(SpeechProvider.Hosted.label, provider == SpeechProvider.Hosted, cloud = true) {
                    if (provider != SpeechProvider.Hosted) select(SpeechProvider.Hosted)
                }
            }
            Text(if (CloudAccount.read(ctx) != null) "Your server receives audio and checks notes for reminders and list items."
                else "Sign in under Account to use cloud transcription.",
                style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(top = 8.dp))
        }
        var showVocabulary by rememberSaveable { mutableStateOf(false) }
        TextButton(onClick = { showVocabulary = true }) { Text("Personal vocabulary") }
        if (showVocabulary) {
            val owner = Vocabulary.scope(ctx)
            var words by remember(owner) { mutableStateOf(Vocabulary.rules(ctx, owner)) }
            AlertDialog(onDismissRequest = { showVocabulary = false }, title = { Text("Personal vocabulary") },
                text = { Column(Modifier.verticalScroll(rememberScrollState())) {
                    val active = words.filter { it.spelling.isNotEmpty() }.sortedBy { it.heard }
                    if (active.isEmpty()) Text("Correct a word in a note and select Remember.")
                    for (word in active) Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("${word.heard} → ${word.spelling}", Modifier.weight(1f))
                        IconButton(onClick = {
                            Vocabulary.remember(ctx, owner, word.copy(spelling = ""))
                            words = Vocabulary.rules(ctx, owner)
                        }) { Icon(Icons.Outlined.Delete, "Forget ${word.heard}") }
                    }
                } }, confirmButton = { TextButton(onClick = { showVocabulary = false }) { Text("Done") } })
        }
        ctx.book().getString("speech.issue", null)?.let { Text(it); Line("Retry transcription", { JotringSpeech.resume(ctx) }) }
    }
}

@Composable private fun ProviderRow(name: String, selected: Boolean, cloud: Boolean, open: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    ListItem(modifier = Modifier.fillMaxWidth().clickable(onClick = open),
        colors = ListItemDefaults.colors(containerColor = androidx.compose.ui.graphics.Color.Transparent),
        headlineContent = { Text(name) }, leadingContent = {
            Icon(if (cloud) Icons.Outlined.Cloud else Icons.Outlined.PhoneAndroid, null, tint = colors.primary)
        }, trailingContent = {
            if (selected) Icon(Icons.Outlined.Check, "Selected", tint = colors.primary)
        })
}

@Composable private fun MacSettings(ctx: Context, waitingForPage: Boolean) {
    val scope = rememberCoroutineScope()
    var message by remember { mutableStateOf("") }
    val file = remember { File(File(ctx.cacheDir, "jotring-pair").apply { mkdirs() }, "code.jpg") }
    val uri = remember { FileProvider.getUriForFile(ctx,ctx.packageName + ".fileprovider",file) }
    var pairing by remember { mutableStateOf(false) }
    var checking by remember { mutableStateOf(false) }
    var checkedAt by remember { mutableStateOf<Long?>(null) }
    val handler = LocalUriHandler.current
    fun pair(read: suspend () -> String?) {
        if (pairing) return
        pairing = true
        checkedAt = null
        message = "Reading pairing code…"
        scope.launch {
            try {
                val code = withContext(Dispatchers.IO) { read() } ?: error("Unreadable code")
                MacLink.pair(ctx, code)
                MacLink.refresh(ctx)
                message = ""
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                message = "Couldn’t pair. Open a fresh code in Cue on your Mac and check that both devices are on the same Wi-Fi."
            } finally {
                pairing = false
            }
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
    var forget by remember { mutableStateOf(false) }
    var forgetting by remember { mutableStateOf(false) }
    if (forget) AlertDialog(onDismissRequest = { forget = false }, title = { Text("Forget ${mac.name}?") },
        text = { Text("To dictate on this Mac again, scan a new pairing code.") },
        confirmButton = { TextButton(onClick = {
            forget = false
            forgetting = true
            scope.launch {
                try { MacLink.forget(ctx); message = "" }
                catch (cancel: CancellationException) { throw cancel }
                catch (_: Exception) { message = "Couldn’t remove the pairing. Try again." }
                finally { forgetting = false }
            }
        }) { Text("Forget Mac", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { forget = false }) { Text("Cancel") } })
    val colors = MaterialTheme.colorScheme
    val enabled = !pairing && !forgetting && !checking
    fun scan() {
        runCatching { camera.launch(uri) }.onFailure { message = "Camera unavailable. Choose a QR image instead." }
    }
    fun pickImage() {
        runCatching { photo.launch("image/*") }.onFailure { message = "Couldn’t open the image picker." }
    }
    BoxWithConstraints(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        val viewport = maxHeight
        Column(Modifier.widthIn(max = 440.dp).fillMaxWidth().verticalScroll(rememberScrollState())
            .heightIn(min = viewport).padding(horizontal = 8.dp, vertical = 12.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.SpaceBetween) {
            Spacer(Modifier.height(12.dp))
            Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.fillMaxWidth()) {
                MacPairingArtwork(paired, (viewport * 0.26f).coerceIn(70.dp, 176.dp))
                Spacer(Modifier.height(22.dp))
                Text(if (paired) mac.name else "Pair your Mac", style = MaterialTheme.typography.headlineLarge,
                    fontWeight = FontWeight.Bold, textAlign = TextAlign.Center)
                Spacer(Modifier.height(8.dp))
                if (paired) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (checking || mac.label == "Checking…") CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                        else Box(Modifier.size(7.dp).background(if (mac.label == "Connected") colors.primary else colors.outline,
                            androidx.compose.foundation.shape.CircleShape))
                        Text(if (checking) "Checking…" else mac.label, style = MaterialTheme.typography.labelLarge)
                    }
                    if (mac.label == "Connected" && !checking) checkedAt?.let { time ->
                        val formatted = android.text.format.DateFormat.getTimeFormat(ctx).format(Date(time))
                        Text("Last checked $formatted", style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                    }
                    if (mac.label == "Unavailable" && !checking) Text("Open Cue on your Mac and check that both devices are on the same Wi-Fi.",
                        Modifier.padding(top = 8.dp), color = colors.onSurfaceVariant, textAlign = TextAlign.Center)
                    Row(horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
                        TextButton(onClick = {
                            checking = true
                            message = ""
                            scope.launch {
                                try { MacLink.refresh(ctx); checkedAt = System.currentTimeMillis() }
                                catch (cancel: CancellationException) { throw cancel }
                                catch (_: Exception) { message = "Couldn’t check the connection." }
                                finally { checking = false }
                            }
                        }, enabled = enabled) { Text("Check connection") }
                        TextButton(onClick = { forget = true }, enabled = enabled,
                            colors = ButtonDefaults.textButtonColors(contentColor = colors.error)) { Text("Forget Mac") }
                    }
                    if (waitingForPage) Text("Saved page comment · Waiting for Mac", style = MaterialTheme.typography.bodySmall)
                } else {
                    Text("Open Cue on your Mac and choose Pair phone. Keep both devices on the same Wi-Fi.",
                        Modifier.widthIn(max = 324.dp), textAlign = TextAlign.Center, color = colors.onSurfaceVariant,
                        style = MaterialTheme.typography.bodyLarge)
                }
                if (message.isNotBlank()) Text(message, Modifier.padding(top = 8.dp),
                    style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center)
            }
            Column(Modifier.fillMaxWidth().padding(top = 22.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                if (paired) {
                    OutlinedButton(onClick = ::scan, enabled = enabled,
                        modifier = Modifier.fillMaxWidth().heightIn(min = 50.dp)) { Text("Pair a different Mac") }
                } else {
                    Button(onClick = ::scan, enabled = enabled, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)) {
                        Icon(Icons.Outlined.QrCodeScanner, null, Modifier.size(20.dp))
                        Spacer(Modifier.width(9.dp))
                        Text("Scan Mac code", style = MaterialTheme.typography.titleMedium)
                    }
                }
                TextButton(onClick = ::pickImage, enabled = enabled) { Text("Choose QR image") }
                if (!paired) {
                    TextButton(onClick = { handler.openUri("https://github.com/mdmohsin7/cue#macos") }) {
                        Text("Install Cue on your Mac", color = colors.onSurfaceVariant)
                    }
                }
            }
        }
    }
}

@Composable private fun MacPairingArtwork(paired: Boolean, height: Dp) {
    BoxWithConstraints(Modifier.widthIn(max = 272.dp).height(height).aspectRatio(272f / 172f)) {
        val unit = maxWidth / 272
        Image(painterResource(coredevices.ring.R.drawable.cue_pair_devices), null, Modifier.fillMaxSize())
        Box(Modifier.absoluteOffset(x = unit * 98, y = unit * 49).size(unit * 52)
            .clip(RoundedCornerShape(unit * 8)).background(if (paired) Color.Transparent else Color.White),
            contentAlignment = Alignment.Center) {
            if (paired) Image(painterResource(coredevices.ring.R.drawable.cue_icon), null,
                Modifier.size(unit * 46).clip(RoundedCornerShape(unit * 10)))
            else Icon(Icons.Outlined.QrCode, null, Modifier.size(unit * 40), tint = Color(0xFF252525))
        }
        Icon(if (paired) Icons.Outlined.Link else Icons.Outlined.CropFree, null,
            Modifier.absoluteOffset(x = unit * 219, y = unit * 108).size(unit * 22).rotate(6f), tint = Color.White)
    }
}
