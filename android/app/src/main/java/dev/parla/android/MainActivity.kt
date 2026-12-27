package dev.parla.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Bundle
import android.provider.Settings as AndroidSettings
import android.widget.EditText
import android.view.inputmethod.InputMethodManager
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.selection.toggleable
import androidx.compose.ui.semantics.Role
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.*
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private val Cream = Color(0xFFFFFFEB)
private val Lilac = Color(0xFFF7EBFF)
private val Ink = Color(0xFF1A1A1A)
private val Muted = Neutral500
private val Line = Color(0xFFD3D3D3)
private val Purple = Primary800
private val ParlaColors = lightColorScheme(primary = Primary800, onPrimary = Color.White, secondary = Purple,
    background = PageGray, surface = Color.White, surfaceVariant = Lilac, onSurface = Ink, onBackground = Ink,
    outline = Line, primaryContainer = Lilac, onPrimaryContainer = Ink, error = Color(0xFFA63142))

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        SafeStart.get(this) // Before any native work this process can start.
        requestedRoute.value = intent?.getStringExtra("route")
        enableEdgeToEdge()
        if (BuildConfig.DEBUG) android.util.Log.i("ParlaVisualEvidence", "pixels=${resources.displayMetrics.widthPixels}x${resources.displayMetrics.heightPixels}; densityDpi=${resources.displayMetrics.densityDpi}; density=${resources.displayMetrics.density}; fontScale=${resources.configuration.fontScale}; uiMode=${resources.configuration.uiMode}; locale=${resources.configuration.locales[0]}")
        setContent { MaterialTheme(colorScheme = ParlaColors, typography = ParlaTypography) { ParlaApp() } }
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent); setIntent(intent)
        requestedRoute.value = intent.getStringExtra("route")
    }
    override fun onTrimMemory(level: Int) { super.onTrimMemory(level); if (ResidentSpeech.releaseOnTrim(level)) ResidentSpeech.releaseLater() }
    companion object { internal val requestedRoute = kotlinx.coroutines.flow.MutableStateFlow<String?>(null) }

}

@Composable
@OptIn(ExperimentalMaterial3Api::class)
private fun ParlaApp() {
    val context = LocalContext.current
    val store = remember { Store.get(context) }
    val data by store.data.collectAsStateWithLifecycle()
    val error by store.persistenceError.collectAsStateWithLifecycle()
    val status by ParlaService.status.collectAsStateWithLifecycle()
    val armed by ParlaService.armed.collectAsStateWithLifecycle()
    val recovery by RecoveryVault.value.collectAsStateWithLifecycle()
    val retry = remember { HistoryRetry() }
    var retrySource by remember { mutableStateOf<HistoryEntry?>(null) }
    var proposal by remember { mutableStateOf<RetryProposal?>(null) }
    var retryBusy by remember { mutableStateOf(false) }
    var route by rememberSaveable { mutableStateOf("Notes") }
    var noteId by rememberSaveable { mutableStateOf<String?>(null) }
    fun openNote(id: java.util.UUID) { noteId = id.toString(); route = "Note" }
    val drawerState = rememberDrawerState(DrawerValue.Closed)
    var setup by rememberSaveable { mutableStateOf(!data.settings.onboarded) }
    var showAccessibilityDisclosure by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        MainActivity.requestedRoute.collect { requested ->
            if(requested != null) {
                if (requested == "Setup") { setup = true; showAccessibilityDisclosure = !store.accessibilityConsentGranted }
                else { route = requested; setup = false }
                MainActivity.requestedRoute.value = null
            }
        }
    }
    val snackbar = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()
    fun message(text: String) { scope.launch { snackbar.showSnackbar(text) } }
    LaunchedEffect(Unit) {
        // Safe Start found a native attempt the previous process never finished: offer, never retry.
        if(SafeStart.get(context).takeNotice() && snackbar.showSnackbar("Parla closed while using a speech model. Review it in Safe Start.","Open",duration = SnackbarDuration.Long) == SnackbarResult.ActionPerformed) { route = "Models"; setup = false }
    }
    var refresh by remember { mutableIntStateOf(0) }
    val lifecycle = LocalLifecycleOwner.current
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_RESUME) refresh++ }
        lifecycle.lifecycle.addObserver(observer)
        onDispose { lifecycle.lifecycle.removeObserver(observer) }
    }
    val microphone = refresh.let { context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED }
    val overlay = refresh.let { AndroidSettings.canDrawOverlays(context) }
    val notifications = refresh.let { context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED }
    val accessibility by ParlaAccessibilityService.connected.collectAsStateWithLifecycle()
    val permissions = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { refresh++ }
    fun startRetry(source: HistoryEntry, applyPreset: Boolean) {
        val frozen = data.copy(settings = data.settings.copy(outputMode = if(applyPreset) "selectedPreset" else "cleanup"))
        val token = retry.begin(source)
        retrySource = null; retryBusy = true
        scope.launch {
            try {
                val proposed = retry.propose(token,source,frozen,store::readKey,applyPreset)
                if(retry.valid(token,source,store.data.value.history)) proposal = proposed
            } catch(c: CancellationException) { throw c }
            catch(e: Exception) { message(e.message ?: "Retry failed. Previous cleaned text is preserved.") }
            finally { retryBusy = false }
        }
    }
    var segmented by remember { mutableStateOf<SegmentedRetry?>(null) }
    fun reviewSegmented(source: HistoryEntry) {
        try { segmented = SegmentedRetry(source, data); retrySource = null } catch(e: SegmentedFailure) { message(e.message.orEmpty()) }
    }
    fun startSegmented(review: SegmentedRetry) {
        val token = retry.begin(review.source)
        segmented = null; retryBusy = true
        if(!review.deterministic) message("Cleaning up ${review.planned} sections…")
        scope.launch {
            try {
                val out = review.run(store::readKey)
                if(retry.valid(token,review.source,store.data.value.history)) proposal = RetryProposal(token,review.source,out.text,
                    out.summary + (out.usage?.let { u -> if(u.input != null && u.output != null) " ${u.input} in / ${u.output} out tokens reported." else "" } ?: ""))
            } catch(c: CancellationException) { throw c }
            catch(e: SegmentedFailure) { message(e.message.orEmpty()) }
            finally { retryBusy = false }
        }
    }
    // No on/off switch: once setup is done, arm the service whenever this activity is in the foreground.
    // The control itself appears only while a keyboard is open; notification "Stop parla" disarms until next open.
    val ready = data.settings.onboarded && store.accessibilityConsentGranted && microphone && overlay && accessibility
    LaunchedEffect(ready, refresh) {
        if (ready && !ParlaService.armed.value) runCatching { ParlaService.command(context, ParlaService.SHOW) }
            .onFailure { message("Could not start parla. Check microphone and overlay permissions.") }
    }
    val backDispatcher = androidx.activity.compose.LocalOnBackPressedDispatcherOwner.current?.onBackPressedDispatcher
    val tabs = listOf("Notes", "Home", "Dictionary", "Style", "Snippets")
    val dashboard = route in tabs && !setup
    BackHandler(enabled = setup || !dashboard || drawerState.isOpen) {
        when {
            drawerState.isOpen -> scope.launch { drawerState.close() }
            setup -> setup = false
            else -> route = if (route in listOf("Note", "Recording")) "Notes" else if (route in listOf("Settings", "Account", "Practice")) "Home" else "Settings"
        }
    }
    ModalNavigationDrawer(
        drawerState = drawerState,
        gesturesEnabled = dashboard,
        drawerContent = {
            ModalDrawerSheet(drawerContainerColor = Color.White) {
                ParlaWordmark(Modifier.padding(24.dp).width(114.dp))
                Spacer(Modifier.height(24.dp))
                DrawerSection("Support")
                DrawerRow("Report an issue", R.drawable.ic_sb_report) { scope.launch { drawerState.close() }; route = "Report an issue" }
                DrawerRow("Share feedback", R.drawable.ic_sb_feedback) { scope.launch { drawerState.close() }; route = "Share feedback" }
                DrawerSection("General")
                DrawerRow("Settings", R.drawable.ic_sb_settings) { scope.launch { drawerState.close() }; route = "Settings" }
                DrawerRow("Account", R.drawable.ic_sb_account) { scope.launch { drawerState.close() }; route = "Account" }
            }
        },
    ) {
    Scaffold(
        containerColor = if (setup) Cream else if (dashboard) PageGray else if (route == "Recording") Color(0xFF1A1A1A) else SettingsGray,
        snackbarHost = { SnackbarHost(snackbar) },
        topBar = {
            if (!setup && route != "Recording") {
                if (dashboard) CenterAlignedTopAppBar(
                    title = { ParlaWordmark(Modifier.width(114.dp).height(32.dp)) },
                    navigationIcon = { IconButton(onClick = { scope.launch { drawerState.open() } }) { Icon(painterResource(R.drawable.ic_menu), "Open drawer", tint = Color(0xFF191A21)) } },
                    colors = TopAppBarDefaults.topAppBarColors(containerColor = PageGray),
                ) else CenterAlignedTopAppBar(
                    title = { Text(screenLabel(route), style = ScreenTitleStyle) },
                    navigationIcon = { IconButton(onClick = { if (route == "Note") backDispatcher?.onBackPressed() ?: run { route = "Notes" } /* as system Back: an open proof closes first */ else route = if (route in listOf("Settings", "Account", "Practice", "Report an issue", "Share feedback")) "Home" else "Settings" }) { Icon(painterResource(R.drawable.ic_arrow_back), "Back", tint = Ink) } },
                    actions = {
                        if (route == "parla Bubble Size" || route == "parla Bubble Opacity") TextButton(onClick = {
                            store.update { it.copy(settings = if (route == "parla Bubble Size") it.settings.copy(bubbleSize = .85f) else it.settings.copy(bubbleOpacity = .8f)) }
                        }) { Text("Reset", color = Ink) }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(containerColor = SettingsGray),
                )
            }
        },
        bottomBar = {
            if (dashboard) NavigationBar(containerColor = PageGray, tonalElevation = 0.dp) {
                tabs.forEach { tab ->
                    val icon = when (tab) {
                        "Notes" -> R.drawable.ic_parla_mark
                        "Home" -> if (route == tab) R.drawable.ic_nav_home_selected else R.drawable.ic_nav_home
                        "Dictionary" -> if (route == tab) R.drawable.ic_nav_dict_selected else R.drawable.ic_nav_dict
                        "Style" -> R.drawable.ic_nav_style
                        else -> R.drawable.ic_nav_snippets
                    }
                    NavigationBarItem(
                        selected = route == tab, onClick = { route = tab },
                        icon = { Icon(painterResource(icon), null) },
                        label = { Text(tab, style = NavLabelStyle) },
                        colors = NavigationBarItemDefaults.colors(selectedIconColor = M3Gray, unselectedIconColor = M3Gray, selectedTextColor = Color(0xFF191A21), unselectedTextColor = Neutral500, indicatorColor = Color(0xFFDCDCDD)),
                    )
                }
            }
        }
    ) { padding ->
        Box(Modifier.fillMaxSize().padding(padding)) {
            if (setup) {
                SetupScreen(microphone, overlay, accessibility && data.settings.accessibilityConsentCurrent(), notifications,
                    recoveryEnabled = data.settings.recoveryAudioEnabled,
                    onRecovery = { enabled -> store.update { it.copy(settings = it.settings.copy(recoveryAudioEnabled = enabled)) } },
                    onMic = { permissions.launch(arrayOf(Manifest.permission.RECORD_AUDIO)) },
                    onOverlay = { context.startActivity(Intent(AndroidSettings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:${context.packageName}"))) },
                    onAccess = { showAccessibilityDisclosure = true },
                    onNotify = { permissions.launch(arrayOf(Manifest.permission.POST_NOTIFICATIONS)) },
                    onKeyboard = { context.getSystemService(InputMethodManager::class.java).showInputMethodPicker() },
                    onDone = { store.update { it.copy(settings = it.settings.copy(onboarded = true)) }; setup = false; route = "Models" })
            } else when (route) {
                "Notes" -> NotesScreen(data.settings, onAcknowledge = { store.update { it.copy(settings = it.settings.copy(notesAcknowledgedAt = System.currentTimeMillis())) } },
                    onOpen = ::openNote, onRecording = { route = "Recording" }, message = ::message)
                "Recording" -> NoteRecordingScreen(onFinished = { id -> if (id != null) openNote(id) else route = "Notes" }, message = ::message)
                "Note" -> noteId?.let { runCatching { java.util.UUID.fromString(it) }.getOrNull() }?.let { id ->
                    NoteScreen(id, data.settings, NotesModel.provider(store, data.settings), onCopy = { copyPrivate(context, it); message("Copied to clipboard") },
                        onGone = { route = "Notes" }, message = ::message)
                }
                "Home" -> HomeScreen(data, status, armed, ready, recovery, onSetup = { setup = true },
                    onRecord = { ParlaService.command(context, ParlaService.STOP) },
                    onCancel = { ParlaService.command(context, ParlaService.CANCEL) },
                    onPractice = { route = "Practice" },
                    onApi = { route = "Models" },
                    onCopy = { copyPrivate(context, it); message("Copied to clipboard") },
                    onDelete = { id -> retry.invalidate(id); store.update { it.copy(history = it.history.filterNot { row -> row.id == id }) } },
                    onRetry = { entry -> retrySource = entry }, onClear = { retry.clear(); store.update { it.copy(history = emptyList()) } })
                "Dictionary" -> DictionaryScreen(data.dictionary) { words -> store.update { it.copy(dictionary = words) } }
                "Snippets" -> SnippetsScreen(data.snippets) { snippets -> store.update { it.copy(snippets = snippets) } }
                "Style", "Output settings" -> OutputScreen(data,store,::message)
                "Models" -> ModelsScreen(store)
                "Profiles" -> ProfilesScreen(data,store,::message)
                "Recovery audio" -> AudioRecoveryScreen(store,::message)
                "Data recovery" -> DataRecoveryScreen(store,::message)
                "Settings" -> SettingsScreen(data, connectionSummary(store, data.settings), NotesModel.provider(store, data.settings), onRoute = { route = it }, onSetup = { setup = true },
                    onSettings = { settings -> store.update { it.copy(settings = settings) } })
                "API connection" -> ApiScreen(store, data, ::message)
                "Languages" -> LanguageScreen(data.settings.language) { language -> store.update { it.copy(settings = it.settings.copy(language = language)) } }
                "Voice control position" -> PositionScreen(data.settings) { settings -> store.update { it.copy(settings = settings) } }
                "parla Bubble Size", "parla Bubble Opacity" -> BubbleScreen(data.settings, route == "parla Bubble Opacity") { settings -> store.update { it.copy(settings = settings) } }
                "Account" -> AccountScreen(onApi = { route = "API connection" }, onPrivacy = { route = "Privacy" })
                "Report an issue", "Share feedback" -> FeedbackScreen(route, onCopy = { copyPrivate(context, it); message("Copied to clipboard") })
                "Privacy" -> PrivacyScreen(data, onSettings = { settings -> store.update { it.copy(settings = settings) } }, onClear = { retry.clear(); if(store.update { it.copy(history = emptyList()) }) message("History cleared") },
                    onCopy = { copyPrivate(context, it); message("Copied original text") })
                "Practice" -> PracticeScreen(ready, onSetup = { setup = true })
                "Diagnostics" -> DiagnosticsScreen()
                "History" -> HistoryScreen(data.history, onCopy = { copyPrivate(context, it); message("Copied to clipboard") },
                    onDelete = { id -> retry.invalidate(id); store.update { it.copy(history = it.history.filterNot { row -> row.id == id }) } },
                    onRetry = { entry -> retrySource = entry }, message = ::message, savePending = { savePendingEntry(store,it) })
                "Scratchpad" -> ScratchpadScreen(onCopy = { copyPrivate(context, it); message("Copied to clipboard") })
                "Microphone test" -> MicrophoneTestScreen()
                "Voice templates" -> GuidedTemplatesScreen(store, onCopy = { copyPrivate(context, it); message("Copied to clipboard") })
                "Transcribe a file" -> AudioImportScreen(store, onCopy = { copyPrivate(context, it); message("Copied to clipboard") })
                "Vocabulary import and export" -> VocabularyTransferScreen(store)
            }
            if (error != null) Column(Modifier.align(Alignment.BottomCenter).background(Cream).padding(12.dp)) {
                Text(error!!, color = MaterialTheme.colorScheme.error, fontSize = 12.sp)
                TextButton(onClick = { setup = false; route = "Data recovery" }) { Text("Open data recovery") }
            }
        }
    }
    }
    fun declineAccessibility() {
        store.setAccessibilityConsent(false)
        // Android's enabled-service setting must also be revoked if saving consent failed.
        ParlaAccessibilityService.instance?.disableSelf()
        if (ParlaService.hideOnDecline(armed, ParlaService.note.value)) ParlaService.command(context, ParlaService.HIDE)
        showAccessibilityDisclosure = false
    }
    if (showAccessibilityDisclosure) AlertDialog(
        onDismissRequest = ::declineAccessibility,
        shape = RoundedCornerShape(16.dp), containerColor = Color.White,
        title = { Text("Allow text insertion?", style = TranscriptStyle) },
        text = {
            Text(
                "parla uses Android’s Accessibility service to insert dictated words into the text field where you started.\n\n" +
                    "It reads that field’s text and cursor or selection to place your words safely. It also checks the app and field type. Password fields and fields marked as sensitive are skipped.\n\n" +
                    "It checks whether your keyboard is open and where it is on screen, so the voice control appears above your keyboard whenever you're typing.\n\n" +
                    "For one minute after inserting, parla keeps that field’s text in memory and watches whether you correct a word it wrote, and may suggest adding the correction to your dictionary. Suggestions stay on your phone until you add or dismiss them. Private (incognito) fields are never watched.\n\n" +
                    "parla does not take screenshots, and it doesn't use or keep text from other fields or the rest of your screen. The field’s text and cursor or selection stay on your phone and are not shared, except as described below.\n\n" +
                    "If you enable AI cleanup, your chosen provider may also receive the type of app (such as chat or email) and whether the field is single-line, to format your dictated words.\n\n" +
                    "If you tap Command or Preset on text you’ve selected, that selected text is sent to your chosen provider to be changed.\n\n" +
                    "Nearby text is off. Only if you turn it on for an app in Profiles, after reviewing what’s sent, does parla send about 256 characters before the cursor with each dictation in that app to your provider.\n\n" +
                    "You can turn this service off at any time in Android’s Accessibility settings.",
                modifier = Modifier.verticalScroll(rememberScrollState()), style = BodyStyle,
            )
        },
        confirmButton = { TextButton(onClick = {
            if (store.setAccessibilityConsent(true)) {
                showAccessibilityDisclosure = false
                context.startActivity(Intent(AndroidSettings.ACTION_ACCESSIBILITY_SETTINGS))
            } else message("Consent could not be saved. Check Data recovery and try again.")
        }) { Text("Agree") } },
        dismissButton = { TextButton(onClick = ::declineAccessibility) { Text("No thanks", color = M3Gray) } },
    )
    retrySource?.let { source ->
        AlertDialog(onDismissRequest = { retrySource = null }, title = { Text("Retry original text") },
            text = { Column {
                Text("Rework the original text with your current settings. AI cleanup sends it to your chosen provider and may incur charges. Preview the result before saving. Nothing is inserted into another app.")
                TextButton(onClick = { reviewSegmented(source) }, enabled = !retryBusy) { Text("Clean up in sections…") }
            } },
            confirmButton = { TextButton(onClick = { startRetry(source,false) }, enabled = !retryBusy) { Text("Clean up original") } },
            dismissButton = { Row { TextButton(onClick = { startRetry(source,true) }, enabled = !retryBusy && data.presets.any { it.id == data.settings.selectedPresetID }) { Text("Apply selected preset") }; TextButton(onClick = { retrySource = null }) { Text("Cancel") } } })
    }
    segmented?.let { review ->
        AlertDialog(onDismissRequest = { segmented = null }, title = { Text("Clean up in sections") },
            text = { Text(review.disclosure + " If any section fails, nothing is changed.") },
            confirmButton = { TextButton(onClick = { startSegmented(review) }, enabled = !retryBusy) { Text("Start") } },
            dismissButton = { TextButton(onClick = { segmented = null }) { Text("Cancel") } })
    }
    proposal?.let { p ->
        AlertDialog(onDismissRequest = { retry.invalidate(p.source.id); proposal = null }, title = { Text("Proposed text") },
            text = { Column(Modifier.verticalScroll(rememberScrollState())) { Text(p.summary); Text("Original: " + p.source.raw); Text("Previous: " + p.source.text); Text("Proposed: " + p.result) } },
            confirmButton = { TextButton(onClick = {
                if(retry.valid(p.token,p.source,store.data.value.history)) {
                    if(store.update { it.copy(history = it.history.map { row -> if(row == p.source) row.copy(text = p.result,revision = row.revision+1,note = p.summary) else row }) }) { retry.invalidate(p.source.id); proposal = null; message("Proposed result saved") }
                    else message("Not saved. Try Save again; nothing is sent again.")
                } else { proposal = null; message("This entry changed or was deleted. Try again.") }
            }) { Text("Save to history") } },
            dismissButton = { Row { TextButton(onClick = { if(retry.valid(p.token,p.source,store.data.value.history)) { copyPrivate(context,p.result); message("Copied proposed text") } else message("This entry changed or was deleted") }) { Text("Copy") }; TextButton(onClick = { retry.invalidate(p.source.id); proposal = null }) { Text("Discard") } } })
    }
}

@Composable
private fun ParlaWordmark(modifier: Modifier = Modifier) {
    Text("parla", modifier, fontFamily = Figtree, fontWeight = FontWeight.SemiBold, fontSize = 28.sp, lineHeight = 32.sp, color = Ink, textAlign = TextAlign.Center)
}

@Composable
private fun ParlaLogo(modifier: Modifier = Modifier) {
    Image(painterResource(R.drawable.ic_parla_mark), null, modifier)
}
@Composable
private fun PageTitle(title: String, description: String? = null) {
    Column(Modifier.padding(bottom = 16.dp)) {
        Text(title, style = ScreenTitleStyle)
        if (description != null) { Spacer(Modifier.height(8.dp)); Text(description, color = Muted, style = BodyStyle) }
    }
}
@Composable
private fun Card(content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Color.White).padding(16.dp), content = content)
}
@Composable
private fun SetupScreen(mic: Boolean, overlay: Boolean, access: Boolean, notify: Boolean, recoveryEnabled: Boolean, onRecovery: (Boolean) -> Unit, onMic: () -> Unit, onOverlay: () -> Unit, onAccess: () -> Unit, onNotify: () -> Unit, onKeyboard: () -> Unit, onDone: () -> Unit) {
    Column(Modifier.fillMaxSize().statusBarsPadding().navigationBarsPadding().verticalScroll(rememberScrollState()).padding(24.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
        Text("Your voice. Your keyboard.", fontFamily = Garamond, fontSize = 36.sp, lineHeight = 42.sp, color = M3Gray)
        Text("Keep Gboard or your usual keyboard selected. The parla voice control appears above your keyboard whenever you're typing. Tap to speak and tap the check mark to finish, or hold to talk.", style = BodyStyle, color = Ink)
        OutlinedButton(onClick = onKeyboard, modifier = Modifier.fillMaxWidth()) { Text("Choose Gboard or your usual keyboard") }
        PermissionRow("Display over apps", "Shows the small parla voice control above your keyboard whenever you're typing.", overlay, "Enable", onOverlay)
        PermissionRow("Text insertion", "Allow parla in Accessibility to insert words into the field where you started. Sensitive fields are skipped. No screenshots or general screen text are collected.", access, "Open settings", onAccess)
        PermissionRow("Microphone", "Records only when you tap or hold the voice control. Speech is transcribed on your device after you download a model.", mic, "Allow", onMic)
        Card {
            Row(verticalAlignment = Alignment.CenterVertically) { Text("Keep failed audio for recovery",Modifier.weight(1f)); Switch(recoveryEnabled,onRecovery) }
            Text("Keep failed or interrupted recordings privately on this device for 7 days, up to 134 MB. Successful, canceled and private recordings are removed. Audio is never uploaded or backed up. Change the time in Privacy; delete recordings in Recovery audio. Text history is separate.",style = BodyStyle)
        }
        PermissionRow("Notifications", "Finish, cancel or stop parla from its ongoing notification.", notify, "Allow", onNotify)
        Text("Next, download and select a speech model. The voice control then appears above your keyboard whenever you're typing. An API connection is optional for AI text cleanup.", style = BodyStyle, color = Muted)
        Button(onClick = onDone, modifier = Modifier.fillMaxWidth().height(54.dp), shape = RoundedCornerShape(6.dp), colors = ButtonDefaults.buttonColors(containerColor = Ink)) { Text("Continue to app") }
    }
}
@Composable
private fun PermissionRow(title: String, detail: String, granted: Boolean, action: String, onClick: () -> Unit) {
    Card {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(title, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
            TextButton(onClick = onClick) { Text(if (granted) "Enabled" else action) }
        }
        Text(detail, color = Muted, style = BodyStyle)
    }
}

@Composable
private fun HomeScreen(data: LocalData, status: DictationStatus, armed: Boolean, ready: Boolean, recovery: RecoveryResult?, onSetup: () -> Unit, onRecord: () -> Unit, onCancel: () -> Unit, onPractice: () -> Unit, onApi: () -> Unit, onCopy: (String) -> Unit, onDelete: (String) -> Unit, onRetry: (HistoryEntry) -> Unit, onClear: () -> Unit) {
    var clear by remember { mutableStateOf(false) }
    val original by OriginalCopy.offer.collectAsStateWithLifecycle()
    val words = data.history.sumOf { it.text.split(Regex("""\s+""")).count(String::isNotBlank) }
    val grouped = data.history.groupBy { SimpleDateFormat("MMMM d", Locale.getDefault()).format(Date(it.createdAt)) }
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(horizontal = 16.dp, vertical = 16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
        if (status.phase == Phase.ERROR) item { Card { Text(status.message, color = MaterialTheme.colorScheme.error); TextButton(onClick = onApi) { Text("Open speech models") } } }
        if (!ready) item { SetupNeededCard(onSetup) }
        item {
            Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(22.5.dp)).background(Color.White).padding(horizontal = 48.dp, vertical = 32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Text("${java.text.NumberFormat.getIntegerInstance().format(words)} words", fontFamily = Garamond, fontSize = if (words >= 10000) 52.sp else 60.sp, lineHeight = 57.sp, color = Color(0xFF007A5A), textAlign = TextAlign.Center)
                Spacer(Modifier.height(8.dp))
                Text("spoken so far", style = TranscriptStyle, textAlign = TextAlign.Center)
                Spacer(Modifier.height(4.dp))
                Text(if (words == 0) "Start dictating to track your progress." else "", style = BodyStyle, color = Muted, textAlign = TextAlign.Center)
            }
        }
        item {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Center) {
                Box(Modifier.size(6.dp).clip(CircleShape).background(Color(0xFF312D37)))
            }
        }
        if (data.history.isEmpty()) item {
            Text("It’s quiet here", Modifier.fillMaxWidth().padding(top = 48.dp), fontFamily = Garamond, fontSize = 60.sp, lineHeight = 57.sp, color = Muted, textAlign = TextAlign.Center)
        }
        grouped.forEach { (day, entries) ->
            item(key = "day-$day") { Text(day, style = DayStyle, color = Ink, modifier = Modifier.padding(top = 16.dp)) }
            items(entries, key = { it.id }) { entry -> HistoryCard(entry, onCopy, { onDelete(entry.id) }, { onRetry(entry) }) }
        }
        item {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Center) {
                TextButton(onClick = onPractice) { Text("Try it here") }
            }
        }
        if (armed && status.phase != Phase.IDLE) item {
            Card {
                Text(status.message, style = BodyStyle)
                TextButton(onClick = if (status.phase == Phase.RECORDING) onRecord else onCancel) { Text(if (status.phase == Phase.RECORDING) "Done" else "Cancel") }
                if (status.phase == Phase.RECORDING) TextButton(onClick = onCancel) { Text("Cancel") }
            }
        }
        original?.let { offer -> item { Card { OriginalCopyOffer(offer, onCopy) } } }
        recovery?.takeIf { it.expiresAt > System.currentTimeMillis() }?.let { pending -> item {
            Card {
                Text(pending.outcome)
                Text("This text is available for up to 5 minutes, until parla closes, or until a newer result replaces it.",color = Muted,fontSize = 12.sp)
                var showOriginal by remember { mutableStateOf(false) }
                Text(if(showOriginal) pending.original else pending.result,style = TranscriptStyle)
                Row { TextButton(onClick = { showOriginal = !showOriginal }) { Text(if(showOriginal) "Result" else "Original") }
                    TextButton(onClick = { RecoveryVault.current()?.takeIf { it.operationID == pending.operationID }?.let { onCopy(if(showOriginal) it.original else it.result) } }) { Text("Copy") }
                    TextButton(onClick = { RecoveryVault.clear() }) { Text("Dismiss") } }
            }
        } }
        if(data.history.isNotEmpty()) item { HistoryExportControls(data.history) }
        if (data.history.isNotEmpty()) item { TextButton(onClick = { clear = true }) { Text("Clear history", color = MaterialTheme.colorScheme.error) } }
        item { Spacer(Modifier.height(24.dp)) }
    }
    if (clear) ConfirmDialog("Clear all history?", "This removes saved text from this device.", { clear = false }, { onClear(); clear = false })
}
@Composable
private fun HistoryCard(entry: HistoryEntry, onCopy: (String) -> Unit, onDelete: () -> Unit, onRetry: () -> Unit) {
    var raw by remember { mutableStateOf(false) }
    val displayedText = if (raw) entry.raw else entry.text
    Card {
        Text(SimpleDateFormat("h:mm a", Locale.getDefault()).format(Date(entry.createdAt)), color = Color(0xFFB0ABB2), fontSize = 14.sp, lineHeight = 20.sp)
        Spacer(Modifier.height(12.dp)); Text(displayedText, style = TranscriptStyle)
        if (entry.note.isNotBlank()) { Spacer(Modifier.height(10.dp)); Text(entry.note, color = Muted, fontSize = 11.sp, lineHeight = 16.sp) }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            TextButton(onClick = { onCopy(displayedText) }, contentPadding = PaddingValues(0.dp)) { Text("Copy", fontSize = 12.sp) }
            TextButton(onClick = { raw = !raw }, contentPadding = PaddingValues(0.dp)) { Text(if (raw) "Cleaned" else "Original", fontSize = 12.sp) }
            TextButton(onClick = onRetry, contentPadding = PaddingValues(0.dp)) { Text("Retry", fontSize = 12.sp) }
            TextButton(onClick = onDelete, contentPadding = PaddingValues(0.dp)) { Text("Delete", fontSize = 12.sp, color = MaterialTheme.colorScheme.error) }
        }
    }
}

@Composable
private fun DictionaryScreen(words: List<String>, onChange: (List<String>) -> Boolean) {
    var edit by remember { mutableStateOf<String?>(null) }
    var value by remember { mutableStateOf("") }
    var dialog by remember { mutableStateOf(false) }
    var search by rememberSaveable { mutableStateOf("") }
    val filtered = words.filter { it.contains(search, true) }
    fun editWord(word: String?) { edit = word; value = word.orEmpty(); dialog = true }
    Box(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize()) {
            ListSearch(search) { search = it }
            CorrectionProposalsSection(words) { onChange(words + it) }
            Text("Add names and words you use often. Words at the top have priority; some later words may be skipped.",Modifier.padding(horizontal = 16.dp),fontSize = 12.sp,color = Muted)
            if (filtered.isEmpty()) CenteredListMessage(if (words.isEmpty()) "Your dictionary words show up here." else "No words match your search")
            else LazyColumn(contentPadding = PaddingValues(start = 16.dp, end = 16.dp, bottom = 96.dp)) {
                items(filtered, key = { it }) { word ->
                    Column {
                        EditableListRow(word, onEdit = { editWord(word) }, onDelete = { onChange(words - word) })
                        val index = words.indexOf(word)
                        Row {
                            TextButton(onClick = { onChange(VocabularyHints.move(words,index,-1)) },enabled = index > 0) { Text("Move up") }
                            TextButton(onClick = { onChange(VocabularyHints.move(words,index,1)) },enabled = index < words.lastIndex) { Text("Move down") }
                        }
                    }
                }
            }
        }
        ListAddButton("Add word", Modifier.align(Alignment.BottomEnd)) { editWord(null) }
    }
    if (dialog) AlertDialog(
        onDismissRequest = { dialog = false }, shape = RoundedCornerShape(16.dp), containerColor = Color.White,
        title = { Text(if (edit == null) "Add word" else "Edit word", style = TranscriptStyle) },
        text = { OutlinedTextField(value, { value = it.take(256) }, label = { Text("Word or phrase") }, supportingText = { Text(if(value.trim().toByteArray(Charsets.UTF_8).size > 256) "This word is too long. Shorten it to save." else "Add one name, word or short phrase.") }, singleLine = true, textStyle = BodyStyle) },
        confirmButton = { TextButton(onClick = { onChange(if(edit == null) words + value.trim() else words.map { if(it == edit) value.trim() else it }); dialog = false }, enabled = value.isNotBlank() && value.trim().toByteArray(Charsets.UTF_8).size <= 256 && (value.trim() == edit || words.none { it.equals(value.trim(), true) }) && (edit != null || words.size < 1000)) { Text(if (edit == null) "Add" else "Save") } },
        dismissButton = { TextButton(onClick = { dialog = false }) { Text("Cancel", color = M3Gray) } },
    )
}
@Composable
private fun SnippetsScreen(snippets: List<Snippet>, onChange: (List<Snippet>) -> Unit) {
    var edit by remember { mutableStateOf<Snippet?>(null) }
    var trigger by remember { mutableStateOf("") }
    var expansion by remember { mutableStateOf("") }
    var dialog by remember { mutableStateOf(false) }
    var search by rememberSaveable { mutableStateOf("") }
    val filtered = snippets.filter { it.trigger.contains(search, true) || it.expansion.contains(search, true) }
    fun editSnippet(snippet: Snippet?) { edit = snippet; trigger = snippet?.trigger.orEmpty(); expansion = snippet?.expansion.orEmpty(); dialog = true }
    Box(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize()) {
            ListSearch(search) { search = it }
            if (filtered.isEmpty()) CenteredListMessage(if (snippets.isEmpty()) "Save phrases to insert with a voice shortcut." else "No snippets match your search")
            else LazyColumn(contentPadding = PaddingValues(start = 16.dp, end = 16.dp, bottom = 96.dp)) {
                items(filtered, key = { it.id }) { snippet -> EditableListRow(snippet.trigger, snippet.expansion, { editSnippet(snippet) }, { onChange(snippets.filterNot { it.id == snippet.id }) }) }
            }
        }
        ListAddButton("Add snippet", Modifier.align(Alignment.BottomEnd)) { editSnippet(null) }
    }
    if (dialog) AlertDialog(
        onDismissRequest = { dialog = false }, shape = RoundedCornerShape(16.dp), containerColor = Color.White,
        title = { Text(if (edit == null) "Add snippet" else "Edit snippet", style = TranscriptStyle) },
        text = { Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
            OutlinedTextField(trigger, { trigger = it.take(60) }, label = { Text("Voice shortcut") }, singleLine = true)
            OutlinedTextField(expansion, { expansion = it.take(4000) }, label = { Text("Text to insert") }, minLines = 3, maxLines = 6)
        } },
        confirmButton = { TextButton(onClick = {
            val next = edit?.copy(trigger = trigger.trim(), expansion = expansion.trim()) ?: Snippet(trigger = trigger.trim(), expansion = expansion.trim())
            onChange(snippets.filterNot { it.id == next.id } + next); dialog = false
        }, enabled = trigger.isNotBlank() && expansion.isNotBlank() && snippets.none { it.id != edit?.id && it.trigger.equals(trigger.trim(), true) } && (edit != null || snippets.size < 250)) { Text(if (edit == null) "Add" else "Save") } },
        dismissButton = { TextButton(onClick = { dialog = false }) { Text("Cancel", color = M3Gray) } },
    )
}
@Composable
private fun ListSearch(value: String, onChange: (String) -> Unit) {
    OutlinedTextField(value, onChange, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp).height(54.dp),
        placeholder = { Text("Search", style = BodyStyle) }, leadingIcon = { Icon(painterResource(R.drawable.ic_search), "Search", tint = M3Gray) },
        singleLine = true, shape = RoundedCornerShape(8.dp), textStyle = BodyStyle,
        colors = OutlinedTextFieldDefaults.colors(unfocusedBorderColor = Color.Transparent, focusedBorderColor = Primary800, unfocusedContainerColor = Color.White, focusedContainerColor = Color.White))
}
@Composable
private fun ColumnScope.CenteredListMessage(text: String) {
    Box(Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.Center) { Text(text, Modifier.padding(horizontal = 32.dp), style = TranscriptStyle, color = Muted, textAlign = TextAlign.Center) }
}
@Composable
private fun ListAddButton(description: String, modifier: Modifier, onClick: () -> Unit) {
    FloatingActionButton(onClick, modifier.padding(16.dp), containerColor = Primary800, contentColor = Color.White, shape = CircleShape) { Icon(painterResource(R.drawable.add), description) }
}
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun EditableListRow(title: String, subtitle: String? = null, onEdit: () -> Unit, onDelete: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    var delete by remember { mutableStateOf(false) }
    val currentEdit by rememberUpdatedState(onEdit)
    val state = rememberSwipeToDismissBoxState(confirmValueChange = { direction ->
        if (direction == SwipeToDismissBoxValue.StartToEnd) currentEdit()
        if (direction == SwipeToDismissBoxValue.EndToStart) delete = true
        false
    })
    SwipeToDismissBox(state, backgroundContent = {
        Row(Modifier.fillMaxSize().background(if (state.dismissDirection == SwipeToDismissBoxValue.StartToEnd) Primary800 else Color(0xFFEF5E68)).padding(16.dp), horizontalArrangement = if (state.dismissDirection == SwipeToDismissBoxValue.StartToEnd) Arrangement.Start else Arrangement.End, verticalAlignment = Alignment.CenterVertically) {
            Icon(painterResource(if (state.dismissDirection == SwipeToDismissBoxValue.StartToEnd) R.drawable.edit else R.drawable.ic_delete), null, tint = Color.White)
        }
    }) {
        Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).background(Color.White).clickable(onClick = onEdit).padding(start = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f).padding(vertical = 8.dp)) {
                Text(title, style = TranscriptStyle, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (subtitle != null) Text(subtitle, style = BodyStyle, color = Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            Box {
                IconButton(onClick = { menu = true }) { Icon(painterResource(R.drawable.ic_bar_menu), "More options", Modifier.size(24.dp), tint = M3Gray) }
                DropdownMenu(menu, { menu = false }) {
                    DropdownMenuItem(text = { Text("Edit") }, onClick = { menu = false; onEdit() })
                    DropdownMenuItem(text = { Text("Delete") }, onClick = { menu = false; delete = true })
                }
            }
        }
    }
    if (delete) AlertDialog(onDismissRequest = { delete = false }, shape = RoundedCornerShape(16.dp), containerColor = Color.White,
        text = { Text("Are you sure you want to delete \"$title\"?", style = TranscriptStyle) },
        confirmButton = { TextButton(onClick = { delete = false; onDelete() }) { Text("Delete", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { delete = false }) { Text("Cancel", color = M3Gray) } })
}
@Composable
private fun SettingsScreen(data: LocalData, apiSummary: String, notesProvider: String?, onRoute: (String) -> Unit, onSetup: () -> Unit, onSettings: (Settings) -> Unit) {
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp)) {
        SettingsSection("GENERAL")
        SettingsRow("Models", speechModelLabel(data.settings.localModel)) { onRoute("Models") }
        SettingsRow("Output settings", outputLabel(data.settings.outputMode)) { onRoute("Output settings") }
        SettingsRow("Profiles") { onRoute("Profiles") }
        SettingsRow("Recovery audio",if(data.settings.recoveryAudioEnabled) "${data.settings.recoveryAudioDays} days" else "Retention off") { onRoute("Recovery audio") }
        SettingsRow("Data recovery") { onRoute("Data recovery") }
        SettingsRow("Languages", languageName(data.settings.language)) { onRoute("Languages") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Voice control size") { onRoute("parla Bubble Size") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Voice control opacity") { onRoute("parla Bubble Opacity") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Voice control position", if (data.settings.bubbleDocked) "Follow keyboard" else "Manual") { onRoute("Voice control position") }
        SettingsSection("NOTES")
        NotesSettings(data.settings, notesProvider, onSettings)
        SettingsSection("TOOLS")
        SettingsRow("History", "Search, review and export") { onRoute("History") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Scratchpad") { onRoute("Scratchpad") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Voice templates", "Fill in a form by voice") { onRoute("Voice templates") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Transcribe a file", "WAV, M4A or MP3 on this device") { onRoute("Transcribe a file") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Microphone test") { onRoute("Microphone test") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Vocabulary import and export") { onRoute("Vocabulary import and export") }
        SettingsSection("DATA & PRIVACY")
        SettingsRow("Privacy", if (data.settings.noHistory) "Text history off" else "Text history on") { onRoute("Privacy") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Diagnostics", "Timings only, no text") { onRoute("Diagnostics") }
        SettingsSection("GENERAL")
        SettingsRow("API connection", apiSummary) { onRoute("API connection") }
        Spacer(Modifier.height(8.dp))
        SettingsRow("Permissions", onClick = onSetup)
    }
}
/** "Write notes": the provider or Off (only the provider route sends transcript text), and the recording notice with Reset. */
@Composable
private fun NotesSettings(settings: Settings, provider: String?, onSettings: (Settings) -> Unit) {
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Color.White).padding(16.dp)) {
        // One toggle node: TalkBack reads "Write notes", the route and the switch state.
        Row(Modifier.toggleable(settings.notesRoute == "provider", enabled = provider != null || settings.notesRoute == "provider", role = Role.Switch) {
            onSettings(settings.copy(notesRoute = if (it) "provider" else "off"))
        }, verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("Write notes", fontWeight = FontWeight.SemiBold, fontSize = 16.sp, lineHeight = 24.sp)
                Text(NotesModel.routeLabel(settings, provider), color = Muted, fontSize = 15.sp, lineHeight = 20.sp)
            }
            Switch(settings.notesRoute == "provider", null, enabled = provider != null || settings.notesRoute == "provider")
        }
        Text(provider?.let { "Sends the transcript text to $it. Audio stays on this phone." } ?: "Add an AI provider in API connection to write notes. Audio stays on this phone.",
            color = Muted, fontSize = 13.sp, lineHeight = 20.sp)
    }
    Spacer(Modifier.height(8.dp))
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Color.White).padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text("Recording notice", fontWeight = FontWeight.SemiBold, fontSize = 16.sp, lineHeight = 24.sp)
            Text(settings.notesAcknowledgedAt?.let { "Accepted on " + SimpleDateFormat("d MMM yyyy", Locale.getDefault()).format(Date(it)) } ?: "Asked before your first note",
                color = Muted, fontSize = 15.sp, lineHeight = 20.sp)
        }
        if (settings.notesAcknowledgedAt != null) TextButton(onClick = { onSettings(settings.copy(notesAcknowledgedAt = null)) }) { Text("Reset") }
    }
}
@Composable
private fun SettingsSection(title: String) {
    Text(title, Modifier.padding(start = 16.dp, top = 24.dp, bottom = 12.dp), color = Muted, fontSize = 14.sp, lineHeight = 14.sp, fontWeight = FontWeight.SemiBold, letterSpacing = .28.sp)
}
@Composable
private fun SettingsRow(title: String, subtitle: String? = null, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Color.White).clickable(onClick = onClick).padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) { Text(title, fontWeight = FontWeight.SemiBold, fontSize = 16.sp, lineHeight = 24.sp); if (subtitle != null) Text(subtitle, color = Muted, fontSize = 15.sp, lineHeight = 20.sp) }
        Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(24.dp), tint = Muted)
    }
}
@Composable
private fun DrawerSection(title: String) { Text(title, Modifier.padding(start = 24.dp, top = 24.dp, bottom = 8.dp), color = Muted, fontSize = 14.sp, fontWeight = FontWeight.SemiBold) }
@Composable
private fun DrawerRow(label: String, icon: Int, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clickable(onClick = onClick).padding(horizontal = 24.dp, vertical = 16.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(painterResource(icon), null, Modifier.size(24.dp), tint = Muted); Spacer(Modifier.width(16.dp)); Text(label, style = BodyStyle, fontWeight = FontWeight.SemiBold)
    }
}
@Composable
private fun AccountScreen(onApi: () -> Unit, onPrivacy: () -> Unit) {
    // Private authentication, subscription and cloud account state are excluded.
    Column(Modifier.fillMaxSize().padding(16.dp)) {
        Text("No account needed",style = ScreenTitleStyle)
        Text("Speech is transcribed on your device. Connect your own API for optional AI text cleanup.",Modifier.padding(vertical = 16.dp),style = BodyStyle,color = Muted)
        SettingsRow("API connection", onClick = onApi)
        Spacer(Modifier.height(8.dp))
        SettingsRow("Privacy", onClick = onPrivacy)
    }
}
@Composable
private fun FeedbackScreen(title: String, onCopy: (String) -> Unit) {
    var text by rememberSaveable { mutableStateOf("") }
    Column(Modifier.fillMaxSize().imePadding().padding(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
        Text("Write a note to copy and share yourself. Nothing is sent from this screen.",style = BodyStyle,color = Muted)
        OutlinedTextField(text, { text = it.take(4000) }, Modifier.fillMaxWidth().weight(1f), label = { Text(title) })
        Button(onClick = { onCopy(text) }, enabled = text.isNotBlank(), modifier = Modifier.fillMaxWidth()) { Text("Copy") }
    }
}
private val Languages = listOf("auto" to "Follow the speaker automatically") + SpeechLanguages.all
private fun languageName(code: String) = Languages.firstOrNull { it.first == code }?.second ?: code
@Composable
private fun LanguageScreen(selected: String, onSelect: (String) -> Unit) {
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(24.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        item { PageTitle("Languages") }
        items(Languages) { (code, name) -> Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(if (code == selected) Lilac else Cream).clickable { onSelect(code) }.padding(16.dp), verticalAlignment = Alignment.CenterVertically) { Text(name, modifier = Modifier.weight(1f)); RadioButton(selected == code, { onSelect(code) }) } }
    }
}
@Composable
private fun BubbleScreen(settings: Settings, opacity: Boolean, onChange: (Settings) -> Unit) {
    val stops = if (opacity) listOf(.2f, .4f, .6f, .8f, 1f) else listOf(.7f, .85f, 1f, 1.15f)
    val value = if (opacity) settings.bubbleOpacity else settings.bubbleSize
    Column(Modifier.fillMaxSize().padding(16.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.Center) {
            Box(Modifier.size((56 * settings.bubbleSize).dp).clip(RoundedCornerShape((16 * settings.bubbleSize).dp)).background(Lilac.copy(alpha = settings.bubbleOpacity)), contentAlignment = Alignment.Center) { ParlaLogo(Modifier.size((28 * settings.bubbleSize).dp)) }
        }
        Slider(value.coerceIn(stops.first(), stops.last()), { next ->
            val snapped = stops.minBy { kotlin.math.abs(it - next) }
            onChange(if (opacity) settings.copy(bubbleOpacity = snapped) else settings.copy(bubbleSize = snapped))
        }, valueRange = stops.first()..stops.last(), steps = stops.size - 2)
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) { stops.forEach { Text("${(it * 100).toInt()}%", fontSize = 12.sp, color = Muted) } }
        Spacer(Modifier.height(32.dp))
    }
}
@Composable
private fun PositionScreen(settings: Settings, onChange: (Settings) -> Unit) {
    Column(Modifier.fillMaxSize().padding(24.dp), verticalArrangement = Arrangement.spacedBy(18.dp)) {
        PageTitle("Voice control position")
        Card {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Follow keyboard", modifier = Modifier.weight(1f))
                Switch(settings.bubbleDocked, { onChange(settings.copy(bubbleDocked = it)) })
            }
            Text("The voice control appears only while your keyboard is open. It sits against the left or right edge of the screen. Follow keyboard keeps it just above the keyboard. Drag it to move it: it snaps to the nearer edge and stays at the height you drop it. Floating or split keyboards may need manual adjustment.", color = Muted, style = BodyStyle)
        }
        OutlinedButton(onClick = { onChange(settings.copy(bubbleRight = false, bubbleY = 280, bubbleDocked = true)) }) { Text("Reset position") }
    }
}
@Composable
private fun PrivacyScreen(data: LocalData, onSettings: (Settings) -> Unit, onClear: () -> Unit, onCopy: (String) -> Unit) {
    var clear by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(24.dp), verticalArrangement = Arrangement.spacedBy(18.dp)) {
        PageTitle("Privacy")
        Card {
            Row(verticalAlignment = Alignment.CenterVertically) { Text("Pause text history", fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f)); Switch(data.settings.noHistory, { onSettings(data.settings.copy(noHistory = it)) }) }
            Text("Stops saving new text without deleting your history. The latest result may still be available to copy for up to 5 minutes, until parla closes, or until another result replaces it.", color = Muted, fontSize = 13.sp, lineHeight = 20.sp)
        }
        Card { OriginalCopySettings(data.settings, onSettings, onCopy) }
        var limit by remember(data.settings.historyLimit) { mutableStateOf(data.settings.historyLimit.toString()) }
        OutlinedTextField(limit,{ limit = it.filter(Char::isDigit).take(4) },label = { Text("History limit (1–1000 entries)") })
        Button(onClick = { limit.toIntOrNull()?.takeIf { it in 1..1000 }?.let { onSettings(data.settings.copy(historyLimit = it)) } }, enabled = limit.toIntOrNull() in 1..1000) { Text("Save history limit") }
        Row(verticalAlignment = Alignment.CenterVertically) { Text("Keep failed recordings",Modifier.weight(1f)); Switch(data.settings.recoveryAudioEnabled,{ onSettings(data.settings.copy(recoveryAudioEnabled = it)) }) }
        var days by remember(data.settings.recoveryAudioDays) { mutableStateOf(data.settings.recoveryAudioDays.toString()) }
        OutlinedTextField(days,{ days = it.filter(Char::isDigit).take(2) },label = { Text("Keep recordings for (1–30 days)") })
        Button(onClick = { days.toIntOrNull()?.takeIf { it in 1..30 }?.let { onSettings(data.settings.copy(recoveryAudioDays = it)) } },enabled = days.toIntOrNull() in 1..30) { Text("Save audio retention") }
        Text("App names and text already in your fields stay on this device, with two exceptions you choose: text you select is sent to your AI provider when you tap Command or Preset, and about 256 characters before the cursor are sent with each dictation in apps where you turn on nearby text. AI cleanup sends your transcript, vocabulary and snippets to your chosen provider, which has its own retention policy. With Write notes on, the transcripts of your notes are sent to that provider too, as text and never audio.",fontSize = 13.sp)
        OutlinedButton(onClick = { clear = true }, enabled = data.history.isNotEmpty(), modifier = Modifier.fillMaxWidth()) { Text("Clear saved history (${data.history.size})") }
        Text("Audio stays on this device and is never uploaded or backed up. With recovery on, failed or interrupted recordings stay until they expire or you delete them in Recovery audio. Successful, canceled and private recordings are removed. Limits: ${WavInput.MAX_SECONDS/60} minutes per recording, 134 MB or 128 files total. Turning this off stops saving new recordings; existing ones are kept until expiry or deletion. Text history and audio are managed separately.", color = Muted, fontSize = 12.sp, lineHeight = 20.sp)
    }
    if (clear) ConfirmDialog("Clear saved history?", "This removes text history from this device.", { clear = false }, { onClear(); clear = false })
}
@Composable
private fun PracticeScreen(ready: Boolean, onSetup: () -> Unit) {
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).imePadding().padding(24.dp), verticalArrangement = Arrangement.spacedBy(18.dp)) {
        PageTitle("Try it here", "Keep Gboard selected and tap this field. The parla control appears above your keyboard whenever you're typing; tap it or hold it to speak.")
        if (!ready) SetupNeededCard(onSetup)
        AndroidView(factory = { context -> EditText(context).apply {
            hint = "Your words go here…"; minLines = 6; gravity = android.view.Gravity.TOP
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE or android.text.InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
            setTextColor(android.graphics.Color.rgb(26,26,26)); setHintTextColor(android.graphics.Color.rgb(116,113,128)); textSize = 18f
            setPadding(30,30,30,30); setBackgroundColor(android.graphics.Color.rgb(247,235,255))
            contentDescription = "Practice editor"
        } }, modifier = Modifier.fillMaxWidth().heightIn(min = 220.dp).clip(RoundedCornerShape(20.dp)))
        Text("If you change fields, move the cursor or edit while dictating, parla stops and keeps your words without typing them. If text does not appear, check the field before copying and pasting the result from parla.", color = Muted, fontSize = 12.sp, lineHeight = 20.sp)
    }
}
@Composable
private fun SetupNeededCard(onSetup: () -> Unit) {
    Card {
        Text("The voice control is off until setup is complete. Then it appears above your keyboard whenever you're typing.", style = BodyStyle)
        TextButton(onClick = onSetup) { Text("Finish setup") }
    }
}
@Composable
private fun ConfirmDialog(title: String, detail: String, dismiss: () -> Unit, confirm: () -> Unit) {
    AlertDialog(onDismissRequest = dismiss, title = { Text(title) }, text = { Text(detail) }, confirmButton = { TextButton(onClick = confirm) { Text("Clear", color = MaterialTheme.colorScheme.error) } }, dismissButton = { TextButton(onClick = dismiss) { Text("Cancel") } })
}
