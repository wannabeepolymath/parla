package dev.parla.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*

@Composable private fun CorePage(content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).imePadding().padding(24.dp),verticalArrangement = Arrangement.spacedBy(14.dp),content = content)
}
@Composable private fun Choice(label: String, selected: Boolean, select: () -> Unit) { Row(verticalAlignment = Alignment.CenterVertically) { RadioButton(selected,select); TextButton(onClick = select) { Text(label) } } }
@Composable private fun Field(value: String, change: (String) -> Unit, label: String) { OutlinedTextField(value,change,label = { Text(label) },modifier = Modifier.fillMaxWidth()) }

@Composable internal fun ModelsScreen(store: Store) {
    val context = LocalContext.current
    val manager = remember { ModelManager.get(context) }
    val state by manager.transfer.collectAsState()
    val rows by manager.rows.collectAsState()
    val data by store.data.collectAsState()
    val scope = rememberCoroutineScope()
    var error by remember { mutableStateOf("") }
    var revision by remember { mutableIntStateOf(0) }
    CorePage {
        Text("Speech models",style = MaterialTheme.typography.headlineMedium)
        Text("Speech stays on your device. For Hindi and English together, choose Small Multilingual or Large v3 Turbo. Small uses less storage. No API key is needed for transcription.")
        Text(state.message)
        if(error.isNotEmpty()) Text(error,color = MaterialTheme.colorScheme.error)
        if(state.active && state.pausable) {
            val total = ModelCatalog.all.firstOrNull { it.id == state.id }?.bytes ?: 1
            LinearProgressIndicator(progress = { (state.bytes.toFloat()/total).coerceIn(0f,1f) },modifier = Modifier.fillMaxWidth())
            Text("${fileSizeLabel(state.bytes)} of ${fileSizeLabel(total)}")
            Button(onClick = manager::pause) { Text("Pause") }
            TextButton(onClick = { ModelCatalog.all.firstOrNull { it.id == state.id }?.let(manager::discard) }) { Text("Discard download") }
        }
        for(model in ModelCatalog.all) {
            val installed = revision.let { state.let { manager.file(model).isFile } }
            val row = rows[model.id]
            HorizontalDivider(); Text(speechModelLabel(model.id),style = MaterialTheme.typography.titleMedium)
            Text("${fileSizeLabel(model.bytes)} · ${if(model.id == data.settings.localModel) "Selected" else "Not selected"} · ${if(installed) "Downloaded" else "Not downloaded"}")
            if(row != null) Text("${row.message} · ${fileSizeLabel(row.bytes)} of ${fileSizeLabel(model.bytes)}")
            Row {
                Button(onClick = { manager.download(model) },enabled = !state.active) { Text(if(row?.paused == true) "Resume" else if(installed) "Download again" else "Download") }
                if(row?.paused == true) TextButton(onClick = { manager.discard(model) },enabled = !state.active) { Text("Discard") }
                TextButton(onClick = { scope.launch {
                    error = "Checking model…"
                    try {
                        NativeTasks.run { ModelCatalog.verify(manager.file(model),model) }
                        if(store.selectModel(model.id)) error = "Model selected" else error = "Selection was not saved"
                    } catch(e: Exception) { error = "Could not update this model. Check storage or download it again." }
                } },enabled = installed && !state.active) { Text("Select") }
                TextButton(onClick = { scope.launch { try { manager.delete(model); revision++ } catch(e: Exception) { error = "Could not update this model. Check storage or download it again." } } },enabled = installed && !state.active) { Text("Delete") }
            }
        }
        Text("Downloads use storage and may use mobile data. Models need extra memory while running. Interrupted downloads stay paused until you resume them. Discard removes an unfinished download, keeping any installed model. After downloading, tap Select to use it.",style = MaterialTheme.typography.bodySmall)
        ImportedModelSection(store,manager,data.settings) { error = it }
        PreviewSection(store,manager,data.settings)
        SafeStartSection(manager,data.settings)
    }
}

@Composable private fun ImportedModelSection(store: Store, manager: ModelManager, settings: Settings, report: (String) -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val imported by manager.imported.collectAsState()
    var job by remember { mutableStateOf<Job?>(null) }
    val pick = androidx.activity.compose.rememberLauncherForActivityResult(androidx.activity.result.contract.ActivityResultContracts.OpenDocument()) { uri ->
        if(uri == null) return@rememberLauncherForActivityResult
        job = scope.launch {
            report("Checking and copying the model file…")
            report(try {
                val resolver = context.contentResolver
                val name = resolver.query(uri,arrayOf(android.provider.OpenableColumns.DISPLAY_NAME),null,null,null)?.use { if(it.moveToFirst()) it.getString(0) else null }.orEmpty()
                manager.importModel(name) { resolver.openInputStream(uri) ?: error("Couldn’t open the file. Choose it again.") }
                if(store.selectModel(SpeechModel.IMPORTED_ID)) "Model imported and selected. Parla checked its format, not its source." else "Model imported. Selection was not saved."
            } catch(c: CancellationException) { "Import canceled. Any earlier model is kept." }
            catch(e: Exception) { e.message?.take(200) ?: "Could not import this file. Any earlier model is kept." }
            finally { job = null })
        }
    }
    HorizontalDivider(); Text("Your own model",style = MaterialTheme.typography.titleMedium)
    Text("Advanced: import a whisper.cpp model file (ggml .bin, up to 2 GB). Parla checks the file format and size, but can’t verify where an imported model came from, unlike the models above. Large models may not run on your phone.")
    imported?.let { m ->
        Text("${m.name} · ${fileSizeLabel(m.bytes)} · ${if(settings.localModel == SpeechModel.IMPORTED_ID) "Selected" else "Not selected"} · Not verified")
        Row {
            TextButton(onClick = { report(if(store.selectModel(SpeechModel.IMPORTED_ID)) "Imported model selected" else "Selection was not saved") },enabled = job == null) { Text("Select") }
            TextButton(onClick = { scope.launch { report(try { manager.deleteImported(); "Imported model deleted. Select another model to dictate." } catch(e: Exception) { e.message ?: "Could not delete the imported model." }) } },enabled = job == null) { Text("Delete") }
        }
    }
    if(job == null) Button(onClick = { pick.launch(arrayOf("application/octet-stream","*/*")) }) { Text(if(imported == null) "Import model file" else "Replace imported model") }
    else { LinearProgressIndicator(Modifier.fillMaxWidth()); TextButton(onClick = { job?.cancel() }) { Text("Cancel import") } }
}

@Composable private fun PreviewSection(store: Store, manager: ModelManager, settings: Settings) {
    val context = LocalContext.current
    val device = remember { PreviewPolicy.device(context) }
    val unsupported = PreviewPolicy.unsupported(device)
    val blocked = PreviewPolicy.blocked(settings,device,manager.file(PreviewPolicy.model).isFile)
    HorizontalDivider(); Text("Draft preview",style = MaterialTheme.typography.titleMedium)
    Row(Modifier.fillMaxWidth(),verticalAlignment = Alignment.CenterVertically) {
        Text("Show a draft while recording",Modifier.weight(1f))
        Switch(settings.previewEnabled,{ on -> store.update { it.copy(settings = it.settings.copy(previewEnabled = on)) } },enabled = unsupported == null || settings.previewEnabled)
    }
    Text("Shows rough text in the voice control while you speak, using Base (English) on this device every few seconds. The draft is never typed or saved: only the final text is inserted. Uses more battery and can add a moment before the final text.",style = MaterialTheme.typography.bodySmall)
    if(settings.previewEnabled || unsupported != null) blocked?.let { Text(it,color = MaterialTheme.colorScheme.error) }
}

@Composable private fun SafeStartSection(manager: ModelManager, settings: Settings) {
    val context = LocalContext.current
    val safe = remember { SafeStart.get(context) }
    val state by safe.state.collectAsState()
    val imported by manager.imported.collectAsState()
    val model = if(settings.localModel == SpeechModel.IMPORTED_ID) imported else manager.selected(settings)
    val scope = rememberCoroutineScope()
    var note by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    val crashes = model?.let { state.crashes[it.key] } ?: 0
    HorizontalDivider(); Text("Safe Start",style = MaterialTheme.typography.titleMedium)
    Text("If a speech model stops Parla twice while loading or transcribing, Safe Start pauses it so Parla stays usable.")
    Row(Modifier.fillMaxWidth(),verticalAlignment = Alignment.CenterVertically) {
        Text("Turn on Safe Start",Modifier.weight(1f))
        Switch(state.enabled,{ note = if(safe.setEnabled(it)) "" else "Wait for the speech model to finish loading." },enabled = !busy)
    }
    Text(when {
        !state.enabled -> "Safe Start is off."
        state.fault -> SafeStart.UNAVAILABLE.substringBefore(" Open")
        crashes >= SafeStart.PAUSE_AFTER -> SafeStart.PAUSED.substringBefore(" Open")
        crashes > 0 -> "Parla closed while using this speech model last time. If it happens again, Safe Start pauses it."
        else -> "Safe Start is on."
    },style = MaterialTheme.typography.bodySmall)
    if(note.isNotEmpty()) Text(note)
    if(state.enabled) Row {
        TextButton(onClick = { val m = model ?: return@TextButton; busy = true; note = "Loading the speech model…"
            scope.launch {
                note = try { if(safe.tryOnce(m,manager.file(m))) "The speech model loaded. You can dictate again." else "The speech model couldn’t load. Download it again or choose another." }
                    catch(e: Exception) { e.message?.take(200) ?: "The speech model couldn’t load." }
                busy = false
            } },enabled = !busy && model != null && manager.file(model).isFile) { Text("Try loading once") }
        TextButton(onClick = { note = if(safe.reset()) "Safe Start records cleared." else "Wait for the speech model to finish loading." },enabled = !busy) { Text("Reset") }
    }
}

@Composable internal fun OutputScreen(data: LocalData, store: Store, message: (String) -> Unit) {
    var editing by remember { mutableStateOf<TransformPreset?>(null) }
    var adding by remember { mutableStateOf(false) }
    var name by remember { mutableStateOf("") }; var instruction by remember { mutableStateOf("") }; var kind by remember { mutableStateOf("rewrite") }; var target by remember { mutableStateOf("") }; var keepLanguage by remember { mutableStateOf(false) }
    var source by remember { mutableStateOf("") }; var replacement by remember { mutableStateOf("") }
    fun save(settings: Settings) { if(!store.update { it.copy(settings = settings) }) message("Settings were not saved") }
    CorePage {
        Text("Output settings",style = MaterialTheme.typography.headlineMedium)
        listOf("cleanup","raw","selectedPreset").forEach { mode -> Choice(outputLabel(mode),data.settings.outputMode == mode) { save(data.settings.copy(outputMode = mode)) } }
        Text("Clean up speech uses snippets and word replacements, even with AI cleanup off. As spoken skips these changes. Saved presets rewrite or translate without snippets or replacements.")
        Row(Modifier.fillMaxWidth(),verticalAlignment = Alignment.CenterVertically) { Text("AI cleanup",Modifier.weight(1f)); Switch(data.settings.cleanupEnabled,{ save(data.settings.copy(cleanupEnabled = it)) }) }
        Text("AI cleanup and presets send text to your chosen provider. Set up an API connection to use them.")
        if (data.settings.outputMode == "selectedPreset" && !data.settings.cleanupEnabled) {
            Text("Turn on AI cleanup to apply the selected preset.", color = MaterialTheme.colorScheme.error)
        }
        Text("Writing style",style = MaterialTheme.typography.titleMedium)
        listOf("standard","conversational","formal").forEach { style -> Choice(styleLabel(style),data.settings.style == style) { save(data.settings.copy(style = style)) } }
        HorizontalDivider(); Text("Saved presets",style = MaterialTheme.typography.titleMedium)
        val hinglish = data.presets.firstOrNull { it.name.trim().equals(ROMAN_HINGLISH, ignoreCase = true) }
        if (hinglish == null) {
            Text("Keep the mix of Hindi and English, with Hindi written in Roman letters.")
            OutlinedButton(onClick = {
                if (!store.update { it.useRomanHinglish() }) message("Could not save Roman Hinglish.")
            }) { Text("Use Roman Hinglish") }
        } else if (data.settings.outputMode == "selectedPreset" && data.settings.selectedPresetID == hinglish.id) {
            Text("For Hindi and English together, select a multilingual speech model and choose Follow the speaker automatically in Languages.")
        }
        data.presets.forEach { preset ->
            Choice(preset.name,data.settings.selectedPresetID == preset.id) { save(data.settings.copy(selectedPresetID = preset.id)) }
            Row {
                TextButton(onClick = { editing = preset; name = preset.name; kind = preset.kind; instruction = preset.instruction; target = preset.targetLanguage; keepLanguage = preset.preserveSourceLanguage; adding = true }) { Text("Edit") }
                TextButton(onClick = { store.update { it.copy(presets = it.presets.filterNot { p -> p.id == preset.id }) } }) { Text("Delete") }
            }
        }
        Button(onClick = { editing = null; name = ""; instruction = ""; target = ""; kind = "rewrite"; keepLanguage = false; adding = true }) { Text("Add preset") }
        HorizontalDivider(); Text("Word replacements",style = MaterialTheme.typography.titleMedium)
        Text("Replace whole words or phrases with matching capitalization. Longer matches take priority. Snippets used on their own stay unchanged.")
        data.replacements.forEachIndexed { index,rule -> Row { Text("${rule.source} → ${rule.replacement}",Modifier.weight(1f)); TextButton(onClick = { store.update { it.copy(replacements = it.replacements.filterIndexed { i,_ -> i != index }) } }) { Text("Delete") } } }
        Field(source,{ source = it },"Word or phrase"); Field(replacement,{ replacement = it },"Replace with (blank removes it)")
        Button(onClick = { if(store.update { it.copy(replacements = it.replacements + LiteralReplacement(source,replacement)) }) { source = ""; replacement = "" } },enabled = source.isNotEmpty()) { Text("Add replacement") }
    }
    if(adding) AlertDialog(onDismissRequest = { adding = false },title = { Text("Save a preset") },text = {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            Field(name,{ name = it },"Name")
            listOf("rewrite","translation").forEach { value -> Choice(presetLabel(value),kind == value) { kind = value } }
            if(kind == "rewrite") {
                Field(instruction,{ instruction = it },"How should the text change?")
                Row(Modifier.fillMaxWidth(),verticalAlignment = Alignment.CenterVertically) { Text("Keep the same language",Modifier.weight(1f)); Switch(keepLanguage,{ keepLanguage = it }) }
            } else Field(target,{ target = it },"Target language")
        }
    },confirmButton = { TextButton(onClick = {
        try {
            val preset = TransformPreset(id = editing?.id ?: java.util.UUID.randomUUID().toString(),name = name,kind = kind,instruction = instruction,targetLanguage = target,preserveSourceLanguage = keepLanguage).also { it.validate() }
            if(store.update { it.copy(presets = if(editing == null) it.presets+preset else it.presets.map { p -> if(p.id == preset.id) preset else p }) }) adding = false
        } catch(e: Exception) { message(e.message.orEmpty()) }
    }) { Text("Save") } },dismissButton = { TextButton(onClick = { adding = false }) { Text("Cancel") } })
}

/** Desktop ProfileResolver.warnings for Android's exact-package targets. Every profile counts, enabled or not. */
internal fun profileWarnings(profiles: List<AppProfile>): List<String> {
    val targets = mutableSetOf<String>()
    return profiles.mapNotNull { if(!targets.add(it.target)) "Two profiles target ${it.target}. The first enabled one is used." else null }
}

@Composable private fun ProfileTester(data: LocalData) {
    var sample by remember { mutableStateOf("") }
    val target = sample.trim()
    // The same resolver dictation uses, so the preview can't drift from what applies.
    val profile = data.profileFor(target); val s = data.forApp(target).settings
    Text("Test your profiles",style = MaterialTheme.typography.titleMedium)
    Field(sample,{ sample = it.take(255) },"App package name, e.g. com.whatsapp")
    Text("Profile: ${profile?.name ?: "Global settings"}")
    Text("Cleanup: ${if(s.cleanupEnabled) "on" else "off"} · Style: ${styleLabel(s.style)} · Language: ${if(s.language == "auto") "auto-detect" else s.language}",style = MaterialTheme.typography.bodySmall)
    Text("Speech model: ${speechModelLabel(s.localModel)} · AI model: ${s.active.model.ifEmpty { "provider default" }}",style = MaterialTheme.typography.bodySmall)
}

@Composable internal fun ProfilesScreen(data: LocalData, store: Store, message: (String) -> Unit) {
    var editing by remember { mutableStateOf<AppProfile?>(null) }; var adding by remember { mutableStateOf(false) }
    var name by remember { mutableStateOf("") }; var target by remember { mutableStateOf("") }; var cleanup by remember { mutableStateOf("inherit") }; var style by remember { mutableStateOf("") }; var language by remember { mutableStateOf("") }; var model by remember { mutableStateOf("") }; var cleanupModel by remember { mutableStateOf("") }; var words by remember { mutableStateOf("") }
    fun edit(p: AppProfile?) { editing = p; name = p?.name.orEmpty(); target = p?.target.orEmpty(); cleanup = p?.cleanup ?: "inherit"; style = p?.style.orEmpty(); language = p?.language.orEmpty(); model = p?.localModel.orEmpty(); cleanupModel = p?.cleanupModel.orEmpty(); words = p?.vocabulary?.joinToString("\n").orEmpty(); adding = true }
    CorePage {
        Text("App profiles",style = MaterialTheme.typography.headlineMedium)
        Text("Customize dictation for an app. Blank fields use your defaults. If profiles overlap, the first enabled match is used. Profile vocabulary has priority over your dictionary. Website profiles are not available on Android.")
        profileWarnings(data.profiles).forEach { Text(it,color = MaterialTheme.colorScheme.error) }
        data.profiles.forEach { p ->
            Text("${p.name} · ${p.target}")
            Row { Switch(p.enabled,{ enabled -> store.update { it.copy(profiles = it.profiles.map { row -> if(row.id == p.id) row.copy(enabled = enabled) else row }) } }); TextButton(onClick = { edit(p) }) { Text("Edit") }; TextButton(onClick = { store.update { it.copy(profiles = it.profiles.filterNot { row -> row.id == p.id }) } }) { Text("Delete") } }
        }
        Button(onClick = { edit(null) }) { Text("Add app profile") }
        NearbyTextSection(data, store, message)
        HorizontalDivider()
        ProfileTester(data)
    }
    if(adding) AlertDialog(onDismissRequest = { adding = false },title = { Text("App profile") },text = { Column(Modifier.verticalScroll(rememberScrollState())) {
        Field(name,{ name = it },"Name"); Field(target,{ target = it },"App package name (e.g. com.whatsapp)")
        listOf("inherit","on","off").forEach { c -> Choice("AI cleanup: ${cleanupLabel(c)}",cleanup == c) { cleanup = c } }
        listOf("","standard","conversational","formal").forEach { c -> Choice("Style: ${styleLabel(c)}",style == c) { style = c } }
        Field(language,{ language = it },"Language code (optional)")
        Text("For example, en for English or auto to detect the language. Leave blank to use your default.")
        (listOf("")+ModelCatalog.all.map { it.id }).forEach { c -> Choice("Speech model: ${speechModelLabel(c)}",model == c) { model = c } }
        Field(cleanupModel,{ cleanupModel = it },"AI model ID (optional)")
        Field(words,{ words = it },"Priority words, one per line")
    } },confirmButton = { TextButton(onClick = {
        try {
            val p = AppProfile(id = editing?.id ?: java.util.UUID.randomUUID().toString(),name = name.trim(),target = target.trim(),enabled = editing?.enabled ?: true,cleanup = cleanup,style = style,language = language.trim(),localModel = model,cleanupModel = cleanupModel.trim(),vocabulary = words.lines().filter { it.isNotBlank() }).also { it.validate() }
            if(store.update { it.copy(profiles = if(editing == null) it.profiles+p else it.profiles.map { row -> if(row.id == p.id) p else row }) }) adding = false
        } catch(e: Exception) { message(e.message.orEmpty()) }
    }) { Text("Save") } },dismissButton = { TextButton(onClick = { adding = false }) { Text("Cancel") } })
}

@Composable internal fun DataRecoveryScreen(store: Store, message: (String) -> Unit) {
    var source by remember { mutableStateOf("") }
    CorePage {
        Text("Data recovery",style = MaterialTheme.typography.headlineMedium)
        Text("If saved data cannot be read, saving and AI cleanup are paused. Reload after fixing the file, or edit its JSON below. Saving a repair keeps a dated private copy of the original. API keys are not included. You do not need to uninstall.")
        Button(onClick = { message(if(store.reload()) "Data reloaded" else "Data still cannot be read. Original kept.") }) { Text("Reload saved data") }
        Button(onClick = { try { source = store.recoverySource() } catch(_: Exception) { message("Could not read the original file. Check device storage.") } }) { Text("Load original data") }
        Field(source,{ source = it },"Data to repair (JSON)")
        Button(onClick = { message(if(store.repair(source)) "Repair saved. Original copy kept." else "Repair failed. Original copy kept.") },enabled = source.isNotBlank()) { Text("Save repair") }
    }
}
@Composable internal fun AudioRecoveryScreen(store: Store, message: (String) -> Unit) {
    val context = LocalContext.current
    val recordings = remember { RecordingStore.get(context) }
    val manager = remember { ModelManager.get(context) }
    val playback = remember { RecoveryPlayback(recordings) }
    val recovery = remember {
        AudioRecovery(recordings,{ store.data.value.takeIf { store.ready && store.persistenceError.value == null } },manager::file,
            { entry -> store.update { if(it.settings.noHistory) error("History is off") else it.copy(history = listOf(entry)+it.history) } },selected = manager::selected)
    }
    val state by recovery.state.collectAsState()
    val revision by recordings.revision.collectAsState()
    val error by recordings.error.collectAsState()
    val data by store.data.collectAsState()
    val status by ParlaService.status.collectAsState()
    var rows by remember { mutableStateOf<List<AudioDescriptor>>(emptyList()) }
    var playing by remember { mutableStateOf<String?>(null) }
    var refresh by remember { mutableIntStateOf(0) }
    var clear by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(revision,refresh,data.settings.recoveryAudioDays,store.ready) {
        rows = withContext(Dispatchers.IO) { recordings.descriptors() }
    }
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current
    DisposableEffect(lifecycle) {
        val observer = androidx.lifecycle.LifecycleEventObserver { _,event ->
            if(event == androidx.lifecycle.Lifecycle.Event.ON_STOP) { playback.stop(); playing = null }
        }
        lifecycle.lifecycle.addObserver(observer)
        onDispose { lifecycle.lifecycle.removeObserver(observer); playback.stop(); recovery.close() }
    }
    fun stop() { playback.stop(); playing = null }
    CorePage {
        Text("Recovery audio",style = MaterialTheme.typography.headlineMedium)
        Text("Failed or interrupted recordings are kept on this device for ${data.settings.recoveryAudioDays} days. Saving new recordings is ${if(data.settings.recoveryAudioEnabled) "on" else "off"}. Audio is never uploaded or backed up. Successful, canceled and private recordings are removed.")
        Text("Retranscribe uses your current speech model, language and dictionary on this device. It does not use AI cleanup or insert text. Recordings stay until you delete them or they expire. Storage is limited to ${WavInput.MAX_SECONDS/60} minutes per recording and 134 MB or 128 files.")
        if(state.message.isNotEmpty()) Text(state.message)
        error?.let { Text(it,color = MaterialTheme.colorScheme.error) }
        Row {
            TextButton(onClick = { refresh++ }) { Text("Refresh") }
            TextButton(onClick = { stop() },enabled = playing != null) { Text("Stop playback") }
            TextButton(onClick = { clear = true }) { Text("Clear audio") }
        }
        if(state.activeID != null) {
            Text(if(state.stopping) "Stopping…" else "Transcribing on device…")
            Button(onClick = recovery::cancel,enabled = !state.stopping) { Text("Cancel retranscription") }
        }
        if(rows.isEmpty()) Text("No recordings to recover.")
        rows.forEach { row ->
            HorizontalDivider()
            Text(java.text.DateFormat.getDateTimeInstance().format(java.util.Date(row.created)))
            Text("${row.seconds?.let { "%.1f seconds".format(it) } ?: "Duration unavailable"} · ${fileSizeLabel(row.bytes)}")
            Text("Expires: ${row.expires?.let { java.text.DateFormat.getDateTimeInstance().format(java.util.Date(it)) } ?: "Unavailable until settings are repaired"}")
            row.reason?.let { Text(it) }
            Row {
                TextButton(onClick = {
                    try { stop(); playback.start(row.id) { success -> playing = null; message(if(success) "Playback finished" else "Playback failed. Recording kept.") }; playing = playback.id }
                    catch(_: Exception) { message("Could not play this recording. Refresh and try again.") }
                },enabled = row.reason == null && state.activeID == null && status.phase != Phase.RECORDING) { Text("Play") }
                TextButton(onClick = { stop(); recovery.transcribe(row.id) },enabled = row.reason == null && state.activeID == null && status.phase != Phase.RECORDING) { Text("Retranscribe") }
                TextButton(onClick = { if(playing == row.id) stop(); scope.launch { message(withContext(Dispatchers.IO) { recordings.delete(row.id).message }); refresh++ } }) { Text("Delete") }
            }
        }
        state.preview?.let { preview ->
            HorizontalDivider(); Text("Transcript preview",style = MaterialTheme.typography.titleMedium)
            Text(preview.text)
            Text("Save keeps this transcript in text history, limited to ${data.settings.historyLimit} entries. It does not insert text into an app.")
            Row {
                TextButton(onClick = { copyPrivate(context,preview.text); message("Original text copied") }) { Text("Copy") }
                TextButton(onClick = recovery::savePreview,enabled = !preview.saved && !data.settings.noHistory && store.ready) { Text(if(preview.saved) "Saved" else "Save to history") }
                TextButton(onClick = recovery::cancel) { Text("Dismiss preview") }
            }
            if(data.settings.noHistory) Text("History is off. You can copy this text now. To save it, enable history in Privacy and transcribe the recording again. Leaving this screen clears the preview but keeps the recording.")
        }
    }
    if(clear) AlertDialog(onDismissRequest = { clear = false },title = { Text("Clear retained audio?") },text = { Text("Deletes recovery recordings that are not in use. Recordings being played or transcribed are kept; clear them after stopping. Saved text history is kept.") },
        confirmButton = { TextButton(onClick = { clear = false; stop(); scope.launch { message(withContext(Dispatchers.IO) { recordings.clear().message }); refresh++ } }) { Text("Clear audio") } },
        dismissButton = { TextButton(onClick = { clear = false }) { Text("Cancel") } })
}
