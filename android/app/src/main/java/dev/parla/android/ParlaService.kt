package dev.parla.android

import android.Manifest
import android.app.*
import android.content.*
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.*
import android.provider.Settings as AndroidSettings
import androidx.core.app.NotificationCompat
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import java.io.File

/**
 * [cleanup] always runs to the end. A canceled caller's withContext still throws on return (prompt cancellation),
 * so [reset] sits in a finally: otherwise Finish → cancel left `stopping` set and every later tap was refused.
 */
internal suspend fun finishSession(cleanup: suspend () -> Unit, reset: () -> Unit) {
    try { withContext(NonCancellable + Dispatchers.IO) { cleanup() } } finally { reset() }
}

/** Who owns a launched worker's cleanup: exactly one of [enter] (the worker) and [abandon] (teardown or completion) succeeds. */
internal class WorkerEntry {
    private val state = java.util.concurrent.atomic.AtomicInteger(PENDING)
    fun enter() = state.compareAndSet(PENDING, ENTERED)
    fun abandon() = state.compareAndSet(PENDING, ABANDONED)
    private companion object { const val PENDING = 0; const val ENTERED = 1; const val ABANDONED = 2 }
}

/**
 * A job cancelled before [work] starts never runs its finally, so [unstarted] runs instead (on the completing thread).
 * A worker whose [entry] was abandoned first returns without side effects.
 */
internal fun CoroutineScope.launchGuarded(context: kotlin.coroutines.CoroutineContext, entry: WorkerEntry,
                                          unstarted: () -> Unit, work: suspend CoroutineScope.() -> Unit): Job =
    launch(context) { if (entry.enter()) work() }.apply { invokeOnCompletion { if (entry.abandon()) unstarted() } }

/** Losing the field finishes and saves ordinary dictation. Selected-text changes, private fields and lost consent discard it. */
internal fun keepsSpeech(command: Boolean, privateEditor: Boolean, consent: Boolean): Boolean = !command && !privateEditor && consent

/** One foreground service owns the overlay and one cancellable session at a time. */
class ParlaService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val store by lazy { Store.get(this) }
    private var bubble: BubbleWindow? = null
    private var session: Job? = null
    private var operation: PendingOperation? = null
    private var recorder: WavRecorder? = null
    private var recoveryCapture: CaptureRecovery? = null
    private var audio: File? = null
    private var startedAt = 0L
    private var stopping = false
    private var anchorOwner: ParlaAccessibilityService? = null
    private var capturedAnchor: EditorAnchor? = null
    private var noteRecorder: NoteRecorder? = null
    private var noteEntry: WorkerEntry? = null
    // Lane 13: transcript and notes, one processor per process (the notes screens share it). Its store is lazy, so no disk work runs before a note's startForeground.
    private val processor get() = noteProcessor(this)
    // Only this service creates the kept original, so it owns its suspend-safe expiry (see OriginalCopyOwner.screenChanged).
    private val screen = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) { OriginalCopy.screenChanged(intent.action == Intent.ACTION_SCREEN_OFF) }
    }

    override fun onCreate() {
        super.onCreate()
        SafeStart.get(this) // Counts a native attempt an earlier process never finished, before any new one.
        // Orphaned private audio can remain only after OS/process termination.
        CaptureAudio.sweep(File(cacheDir, "audio"))
        CaptureAudio.sweep(File(cacheDir, "keyboard-audio")) // Previous keyboard cache; never active owners.
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "parla dictation controls", NotificationManager.IMPORTANCE_LOW)
        )
        registerReceiver(screen, IntentFilter().apply { addAction(Intent.ACTION_SCREEN_OFF); addAction(Intent.ACTION_SCREEN_ON); addAction(Intent.ACTION_USER_PRESENT) }, RECEIVER_NOT_EXPORTED)
        OriginalCopy.interactive = getSystemService(android.os.PowerManager::class.java).isInteractive
        onProcessorIdle = { mainExecutor.execute { if (scope.isActive) processingEnded() } }
        // Finalises notes a killed process left recording, then finishes every stopped note that has no transcript or notes yet.
        scope.launch(Dispatchers.IO) { runCatching { NoteStore.get(this@ParlaService) }; processor.resume() }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            RECORD_NOTE -> { startNote(); return START_NOT_STICKY }
            STOP_NOTE -> { noteRecorder.let { if (it != null) it.stop() else stopIfIdle() }; return START_NOT_STICKY }
        }
        if (needsAccessibilityConsent(intent?.action) && !requireAccessibilityConsent()) return START_NOT_STICKY
        when (intent?.action) {
            // A recording note is stopped and saved by onDestroy, never discarded.
            HIDE -> { cancelSession(); stopSelf() }
            CANCEL -> if (operation != null) cancelSession() // idle: nothing to cancel, and the last result's message stays
            STOP -> stopRecording()
            else -> {
                if (!activate()) return START_NOT_STICKY
                if (intent?.action == TOGGLE) toggle()
            }
        }
        return START_NOT_STICKY
    }

    private fun activate(): Boolean {
        if (bubble != null) return true
        if (!AndroidSettings.canDrawOverlays(this) || checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            fail("Allow microphone and display over apps in parla setup.")
            stopIfIdle()
            return false
        }
        return try {
            // Armed by the visible activity after setup. AudioRecord exists only during an explicit session.
            val types = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                (if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0)
            startForeground(NOTIFICATION, notification(), types)
            // A lost field already asked for Finish; a gesture Android cancels after that must not discard the kept words.
            bubble = BubbleWindow(this, ::toggle, { beginRecording() }, ::stopRecording, ::cancelSession, ::action,
                onHoldCancel = { if (status.value.phase == Phase.RECORDING) cancelSession() })
            mutableArmed.value = true
            scope.launch { store.data.collect { bubble?.configure(it.settings) } }
            scope.launch {
                combine(ParlaAccessibilityService.editActions, store.data, status) { edits, data, state ->
                    if (state.phase == Phase.RECORDING || state.phase == Phase.PROCESSING) emptyList() else listOfNotNull(
                        BubbleAction.COMMAND.takeIf { edits.selection },
                        BubbleAction.PRESET.takeIf { edits.selection && data.presets.any { it.id == data.settings.selectedPresetID } })
                }.collect { bubble?.setActions(it) }
            }
            scope.launch {
                // Armed is service readiness; attached is whether the control is on screen right now.
                combine(ParlaAccessibilityService.keyboardBounds, ParlaAccessibilityService.connected, ::Pair).collect { (keyboard, connected) ->
                    bubble?.placeNearKeyboard(keyboard)
                    val attach = BubbleVisibility.attached(keyboard, store.accessibilityConsentGranted, connected,
                        AndroidSettings.canDrawOverlays(this@ParlaService),
                        checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
                    val phase = status.value.phase
                    // The service invalidates the field before it reports disconnecting, so this discards what fieldLost() kept.
                    if (!connected && (phase == Phase.RECORDING || phase == Phase.PROCESSING) && operation?.writeIssued == false) cancelSession()
                    // No keyboard means no target: fieldLost() decides. Processing keeps its captured field and never retargets.
                    else if (!attach && phase == Phase.RECORDING) capturedAnchor?.lease?.invalidate()
                    bubble?.setVisible(attach)
                }
            }
            scope.launch { status.collect { bubble?.render(it) } }
            // The notification shows only phase and message. Posting on every audio level makes Android drop updates,
            // and a dropped last one leaves "Listening" up after capture has stopped.
            scope.launch { status.map { it.phase to it.message }.distinctUntilChanged().collect { updateNotification() } }
            true
        } catch (_: Exception) {
            fail("Could not show the voice control. Open parla to check permissions, then try again.")
            stopIfIdle()
            false
        }
    }

    private fun toggle() {
        when (status.value.phase) {
            Phase.RECORDING -> stopRecording()
            Phase.PROCESSING -> Unit
            else -> beginRecording()
        }
    }

    private fun action(action: BubbleAction) {
        when (action) {
            BubbleAction.COMMAND -> beginRecording(command = true)
            BubbleAction.PRESET -> runPreset()
        }
    }

    /** The anchor for a capture, or null after reporting why. Selected-text changes need a non-empty selection. */
    private fun capture(owner: ParlaAccessibilityService, selected: Boolean): EditorAnchor? {
        val anchor = owner.captureAnchor({ pkg -> !selected && NearbyText.granted(store.data.value, pkg) }, selected) { fieldLost(selected) }
        if (anchor == null) fail(if (selected) "Select some text, keep your keyboard open, then try again. parla can't change text in passwords, number fields and fields it can't check."
            else "parla can't dictate here. It skips passwords, number fields and fields it can't check. Tap a text field, keep your keyboard open, then try again.")
        return anchor
    }

    /** Mac runSelectedPreset: the selected preset's exact intent applied to the frozen selection, no microphone. */
    private fun runPreset() {
        if (!requireAccessibilityConsent() || busy()) return
        if (!store.ready) { fail("Reload or repair local data in Settings → Data recovery."); openApp("Data recovery"); return }
        val owner = ParlaAccessibilityService.instance ?: run { fail("Enable parla text insertion in accessibility settings, then return to your text field."); return }
        val anchor = capture(owner, selected = true) ?: return
        val effective = store.data.value.forApp(anchor.snapshot.packageName)
        val frozen = if (anchor.privateEditor) effective.copy(settings = effective.settings.copy(noHistory = true, keepLastOriginal = false)) else effective
        val preset = runCatching { Pipeline().selectedPreset(frozen) }.getOrElse {
            owner.release(anchor); fail(it.message ?: "Choose a saved preset in Output settings."); return
        }
        val selection = anchor.snapshot.text.substring(minOf(anchor.snapshot.selectionStart, anchor.snapshot.selectionEnd), maxOf(anchor.snapshot.selectionStart, anchor.snapshot.selectionEnd))
        val op = PendingOperation(); operation = op; anchorOwner = owner; capturedAnchor = anchor
        mutableStatus.value = DictationStatus(Phase.PROCESSING, "Changing selected text…")
        session = scope.launch {
            try {
                op.advance(PendingOperation.Stage.recognizing)
                transformFlow(op, owner, anchor, frozen, selection, 0, preset.keepsLanguage) { preset.intent }
            } catch (cancelled: CancellationException) { throw cancelled
            } catch (error: Exception) { if (!op.revoked) fail(error.message?.take(250) ?: "Couldn’t change the selected text.")
            } finally {
                owner.release(anchor)
                if (operation === op) { operation = null; capturedAnchor = null; anchorOwner = null }
                clearBusy()
            }
        }
    }

    private suspend fun transformFlow(op: PendingOperation, owner: ParlaAccessibilityService, anchor: EditorAnchor, frozen: LocalData,
                                      selection: String, duration: Long, keepLanguage: Boolean, instruction: suspend () -> String) {
        var spoken = ""
        DictationFlow().run(op, frozen, TextRules.category(anchor.snapshot.packageName), anchor.snapshot.inputType and 0x20000 == 0, duration,
            transcribe = { spoken = instruction(); selection },
            key = store::readKey, save = ::saveHistory,
            deliver = { text, authorize -> owner.insert(anchor, text, authorize, learn = frozen.dictionary.takeUnless { anchor.privateEditor }) },
            stage = { stage, message -> if (!op.revoked) mutableStatus.value = DictationStatus(if (stage == PendingOperation.Stage.finished) Phase.IDLE else Phase.PROCESSING, message) },
            app = anchor.snapshot.packageName,
            transform = { source, key -> Pipeline().transform(source, spoken, frozen, keepLanguage, key) })
    }

    private fun saveHistory(entry: HistoryEntry, existing: Boolean) = store.update { local ->
        if (existing) local.copy(history = local.history.map { if (it.id == entry.id) entry else it })
        else if (local.settings.noHistory) local else local.copy(history = listOf(entry) + local.history)
    }

    /** A note runs without the bubble, accessibility or overlay. Foreground type microphone, or the bubble's existing foreground. */
    private fun startNote() {
        if (noteRecorder != null) {
            // Each startForegroundService start, even a repeated tap, must reach startForeground.
            runCatching { noteForeground() }
            return
        }
        mutableNote.value = NoteState(recording = true, startedAt = SystemClock.elapsedRealtime())
        val recorder = NoteRecorder(lazy { NoteStore.get(this) }, AndroidNoteMicrophone(), SystemClock::elapsedRealtime, { noBackupFilesDir.usableSpace },
            publish = { id, capture -> NoteStore.get(this).writeCapture(id, capture); processor.kick(id) }, // each seal: transcribe while recording
            onPart = { id -> mutableNote.update { it.copy(id = id, startedAt = SystemClock.elapsedRealtime(), message = NoteRecorder.CONTINUED) }; updateNotification() },
            onPaused = { paused -> mutableNote.update { it.copy(paused = paused, level = 0f) }; updateNotification() },
            onLevel = { level -> mutableNote.update { it.copy(level = level) } })
        noteRecorder = recorder
        // A startForegroundService start must reach startForeground before anything may refuse it, and before any disk work
        // (the store's first use runs launch recovery, on the worker below). With the bubble armed, keep its type.
        try { noteForeground() }
        catch (_: Exception) { endNote(recorder, "Couldn't start recording. Open parla and try again."); return }
        processor.cancelWrite() // the earlier note keeps its transcript and is written after this recording
        // HIDE or onDestroy can cancel the scope before the worker starts; then its finally never runs and the note would stay "recording".
        val entry = WorkerEntry()
        noteEntry = entry
        scope.launchGuarded(Dispatchers.IO, entry, unstarted = { mainExecutor.execute { endNote(recorder, "") } }) {
            var message = ""
            try {
                check(MicrophoneOwner.acquire(coroutineContext.job)) { "Finish the current dictation or microphone test first." }
                val id = NoteStore.get(this@ParlaService).begin(store.data.value.settings.notesRoute, continues = null)
                mutableNote.update { it.copy(id = id) }
                updateNotification()
                if (recorder.record(id) == NoteRecorder.Outcome.storageFull) message = NoteRecorder.STORAGE_STOPPED
            } catch (cancelled: CancellationException) { throw cancelled
            } catch (error: Exception) { message = error.message ?: NoteRecorder.WRITE_FAILED
            } finally { withContext(NonCancellable + Dispatchers.Main) { endNote(recorder, message) } }
        }
    }

    private fun noteForeground() = startForeground(NOTIFICATION, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
        (if (bubble != null && Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0))

    private fun endNote(recorder: NoteRecorder, message: String) {
        if (noteRecorder !== recorder) return
        noteRecorder = null
        val id = note.value.id
        mutableNote.value = NoteState(message = message)
        id?.let(processor::kick) // hand off to lane 13; the foreground stays until processing ends or cannot continue
        if (bubble == null && !processor.busy) { stopForeground(STOP_FOREGROUND_REMOVE); stopSelf() } else updateNotification()
    }

    private fun processingEnded() {
        if (noteRecorder != null || processor.busy) return
        if (bubble == null) { stopForeground(STOP_FOREGROUND_REMOVE); stopSelf() } else updateNotification()
    }

    private fun stopIfIdle() { if (noteRecorder == null && !processor.busy) stopSelf() }

    private fun beginRecording(command: Boolean = false) {
        if (!requireAccessibilityConsent() || busy()) return
        if (noteRecorder != null) { fail(DICTATION_OFF_FOR_NOTE); return } // S3
        val snapshot = store.data.value
        if (!store.ready) { fail("Reload or repair local data in Settings → Data recovery."); openApp("Data recovery"); return }
        val manager = ModelManager.get(this)
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            fail("Microphone permission is missing. Open parla setup to allow it."); return
        }
        val owner = ParlaAccessibilityService.instance
        if (owner == null) {
            fail("Enable parla text insertion in accessibility settings, then return to your text field."); return
        }
        val anchor = capture(owner, command) ?: return
        anchorOwner = owner
        capturedAnchor = anchor
        val effective = snapshot.forApp(anchor.snapshot.packageName)
        val settings = if (anchor.privateEditor) effective.settings.copy(noHistory = true, keepLastOriginal = false) else effective.settings
        val frozen = effective.copy(settings = settings)
        val model = manager.selected(settings)
        if (model == null || !manager.file(model).isFile) {
            owner.release(anchor); capturedAnchor = null; anchorOwner = null
            fail("Your speech model is missing. Download it in Models."); openApp(); return
        }
        OriginalCopy.clear() // a new capture replaces the previous dictation's original
        if (SafeStart.get(this).paused(model)) {
            // Refuse before listening, so no speech is recorded only to be refused.
            owner.release(anchor); capturedAnchor = null; anchorOwner = null
            fail(SafeStart.PAUSED); openApp(); return
        }
        LocalSpeech().warm(manager.file(model), model) // load overlaps recording; the final recognition queues behind it
        val previewModel = PreviewPolicy.model
        val preview = PreviewPolicy.active(settings, PreviewPolicy.device(this), manager.file(previewModel).isFile)
        val op = PendingOperation(); operation = op
        op.advance(PendingOperation.Stage.recording)
        val file = CaptureAudio.reserve(File(cacheDir, "audio"))
        val recordings = RecordingStore.get(this)
        val recovery = CaptureRecovery(recordings)
        recoveryCapture = recovery
        audio = file
        val capture = WavRecorder(this)
        recorder = capture
        startedAt = SystemClock.elapsedRealtime()
        mutableStatus.value = DictationStatus(Phase.RECORDING, if (command) "Say how to change the selected text · tap to finish" else "Listening · tap to finish")
        val entered = java.util.concurrent.atomic.AtomicBoolean(false)
        val timing = TimingSession()
        session = scope.launch {
            entered.set(true)
            try {
                check(MicrophoneOwner.acquire(coroutineContext.job)) { "Finish the microphone test in parla, then try again." }
                // The draft ends with the recording on every path, before the final recognition is queued behind it.
                val draft: (suspend () -> Unit)? = if (preview) ({
                    RecognitionPreview().run(file, manager.file(previewModel), previewModel, frozen.dictionary) { text ->
                        if (recorder === capture && mutableStatus.value.phase == Phase.RECORDING) mutableStatus.value = mutableStatus.value.copy(draft = text.takeLast(200))
                    }
                }) else null
                recordWithDraft(draft) {
                    timing.span(TimingStage.record_start, TimingStage.record_stop) {
                        capture.record(file) { level ->
                            scope.launch {
                                if (recorder === capture && mutableStatus.value.phase == Phase.RECORDING) {
                                    mutableStatus.value = mutableStatus.value.copy(level = level)
                                }
                            }
                        }
                    }
                }
                ensureActive()
                // Checked before anything is kept, recognized or sent to a provider.
                if (owner.turnedSensitive(anchor)) {
                    cancelSession()
                    fail("This field now hides what you type, so parla threw the recording away. Nothing was kept or sent.")
                }
                ensureActive()
                // A spoken command is an instruction, not dictation: its audio is never kept for recovery.
                recovery.prepare(file,anchor.privateEditor || command) { op.revoked }
                ensureActive()
                val category = TextRules.category(anchor.snapshot.packageName)
                val singleLine = anchor.snapshot.inputType and 0x20000 == 0
                val speech: suspend () -> String = {
                    LocalSpeech().transcribe(file,manager.file(model),model,frozen.dictionary,settings.language,timing = timing).also(recovery::recognized)
                }
                val elapsed = SystemClock.elapsedRealtime()-startedAt
                val editor = anchor.snapshot
                if (command) transformFlow(op, owner, anchor, frozen,
                    editor.text.substring(minOf(editor.selectionStart, editor.selectionEnd), maxOf(editor.selectionStart, editor.selectionEnd)), elapsed, false, speech)
                else {
                    // Re-checked against live settings before sending and before accepting the reply.
                    val nearby = anchor.context.takeIf { it.isNotEmpty() }?.let { prefix ->
                        NearbyContext(prefix) { anchor.valid && NearbyText.granted(store.data.value, editor.packageName) }
                    }
                    DictationFlow().run(op,frozen,category,singleLine,elapsed,
                        transcribe = speech,
                        key = store::readKey, failover = store.data, save = ::saveHistory,
                        deliver = { text, authorize -> owner.insert(anchor,text,authorize,
                            // Mac no-learning: a capture that read nearby text never teaches the dictionary.
                            learn = frozen.dictionary.takeIf { !anchor.privateEditor && anchor.context.isEmpty() }) },
                        stage = { stage, message -> if(!op.revoked) mutableStatus.value = DictationStatus(if(stage == PendingOperation.Stage.finished) Phase.IDLE else Phase.PROCESSING,message) },
                        timing = timing, app = editor.packageName, nearby = nearby, fieldLost = { !anchor.valid })
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (!op.revoked) fail(error.message?.take(250) ?: "Local transcription failed. Check Models and device storage.")
            } finally {
                capture.stop()
                owner.release(anchor)
                finishSession({
                    // LocalSpeech cancellation revokes immediately; its serial barrier proves actual JNI exit.
                    recovery.finish(op.revoked || anchor.privateEditor || command)
                    CaptureAudio.release(file)
                }) {
                    recorder = null
                    audio = null
                    stopping = false
                    capturedAnchor = null
                    anchorOwner = null
                    if (operation === op) { operation = null }
                    if(recoveryCapture === recovery) recoveryCapture = null
                    clearBusy()
                }
            }
        }
        session?.invokeOnCompletion {
            if(!entered.get()) {
                CaptureAudio.release(file); owner.release(anchor)
                if(operation === op) { operation = null; recorder = null; audio = null; stopping = false; capturedAnchor = null; anchorOwner = null; recoveryCapture = null }
            }
        }
    }

    private fun stopRecording() {
        if (status.value.phase != Phase.RECORDING || stopping) return
        stopping = true
        mutableStatus.value = status.value.copy(phase = Phase.PROCESSING, message = "Finishing recording…", level = 0f, draft = "")
        recorder?.stop()
    }

    /** The lease's one callback. The invalid lease already prevents insertion, so kept speech only needs to finish. */
    private fun fieldLost(selected: Boolean) {
        if (keepsSpeech(selected, capturedAnchor?.privateEditor != false, store.accessibilityConsentGranted)) stopRecording() else cancelSession()
    }

    private fun cancelSession() {
        val op = operation
        val attempted = op?.revoke() == true
        recoveryCapture?.cancel()
        val entryID = op?.prepared?.id
        capturedAnchor?.let { anchorOwner?.release(it) }
        capturedAnchor = null; anchorOwner = null
        recorder?.stop(); session?.cancel()
        val message = DictationFlow.cancellationMessage(attempted, ready = op?.prepared != null)
        if(op != null) RecoveryVault.outcome(op.id,message)
        if(attempted) entryID?.let { id -> store.update { local -> local.copy(history = local.history.map { if(it.id == id) it.copy(note = message) else it }) } }
        mutableStatus.value = DictationStatus(Phase.IDLE,message)
    }

    private fun fail(message: String) { mutableStatus.value = DictationStatus(Phase.ERROR, message) }
    /** The previous session is still releasing the microphone/model. An idle-looking control says so instead of ignoring the tap. */
    private fun busy(): Boolean {
        if (session?.isCompleted != false && !stopping) return false
        if (status.value.phase == Phase.IDLE || status.value.phase == Phase.ERROR) mutableStatus.value = BUSY
        return true
    }
    /** The busy notice is transient: once the session it waited for is done, only that exact notice is cleared. */
    private fun clearBusy() { if (status.value == BUSY) mutableStatus.value = DictationStatus() }
    private fun requireAccessibilityConsent(): Boolean {
        if (store.accessibilityConsentGranted) return true
        cancelSession()
        fail("Allow text insertion in parla setup first.")
        openApp("Setup")
        stopIfIdle()
        return false
    }
    private fun openApp(route: String = "Models") { runCatching { startActivity(Intent(this, MainActivity::class.java).putExtra("route",route).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)) } }
    /** Opens the app on [route]; the notes notifications open the recording or the notes. */
    private fun open(route: String) = PendingIntent.getActivity(this, 4, Intent(this, MainActivity::class.java).putExtra("route", route)
        .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    private fun pending(action: String, code: Int) = PendingIntent.getService(this, code, Intent(this, ParlaService::class.java).setAction(action), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    private fun notification(): Notification {
        val state = status.value
        val recording = note.value
        if (noteRecorder != null) return NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(dev.parla.android.R.drawable.ic_parla_mark)
            .setContentTitle("Recording a note")
            .setContentText(if (recording.paused) NoteRecorder.PAUSED else "Saved on this phone as you speak")
            .setUsesChronometer(true).setShowWhen(true).setWhen(System.currentTimeMillis() - (SystemClock.elapsedRealtime() - recording.startedAt))
            .setContentIntent(open("Recording"))
            .setOngoing(true).setSilent(true).setOnlyAlertOnce(true)
            .addAction(0, "Stop", pending(STOP_NOTE, 3)).build()
        if (bubble == null && processor.busy) return NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(dev.parla.android.R.drawable.ic_parla_mark).setContentTitle("Finishing your note")
            .setContentIntent(open("Notes"))
            .setOngoing(true).setSilent(true).setOnlyAlertOnce(true).build()
        return NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(dev.parla.android.R.drawable.ic_parla_mark)
            .setContentTitle(if (state.phase == Phase.RECORDING) "parla is listening" else "parla dictation")
            .setContentText(state.message.replace("tap to finish", "use Finish below")) // tapping here opens the app; the bubble keeps "tap"
            .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            .setOngoing(true).setSilent(true).setOnlyAlertOnce(true)
            .addAction(0, if (state.phase == Phase.RECORDING) "Finish" else "Cancel", pending(if (state.phase == Phase.RECORDING) STOP else CANCEL, 1))
            .addAction(0, "Stop parla", pending(HIDE, 2)).build()
    }
    private fun updateNotification() { if (bubble != null || noteRecorder != null || processor.busy) getSystemService(NotificationManager::class.java).notify(NOTIFICATION, notification()) }
    override fun onBind(intent: Intent?) = null
    override fun onDestroy() {
        unregisterReceiver(screen)
        onProcessorIdle = null
        OriginalCopy.clear() // nothing would observe screen-off any more
        cancelSession()
        scope.cancel()
        // A worker that has not entered never will (abandon wins), so no finally will end the note: clear it now.
        noteRecorder?.let { if (noteEntry?.abandon() == true) endNote(it, "") }
        bubble?.close()
        bubble = null
        mutableArmed.value = false
        stopForeground(STOP_FOREGROUND_REMOVE)
        ResidentSpeech.releaseLater()
        super.onDestroy()
    }
    override fun onTrimMemory(level: Int) { super.onTrimMemory(level); if (ResidentSpeech.releaseOnTrim(level)) ResidentSpeech.releaseLater() }

    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        bubble?.refreshPlacement()
    }

    companion object {
        const val SHOW = "dev.parla.SHOW"
        const val TOGGLE = "dev.parla.TOGGLE"
        const val STOP = "dev.parla.STOP"
        const val CANCEL = "dev.parla.CANCEL"
        const val HIDE = "dev.parla.HIDE"
        const val RECORD_NOTE = "dev.parla.RECORD_NOTE"
        const val STOP_NOTE = "dev.parla.STOP_NOTE"
        const val DICTATION_OFF_FOR_NOTE = "Dictation is off while a note is recording."
        const val NOTE_RECORDING = "A note is recording."
        /** The microphone test and voice templates name a recording note instead of [other] when one holds the microphone. */
        internal fun microphoneBusy(other: String) = if (note.value.recording) NOTE_RECORDING else other
        @Volatile private var onProcessorIdle: (() -> Unit)? = null
        private var sharedProcessor: NoteProcessor? = null
        /** The process's one note processor: the service and the notes screens share it, so two runs never work on one note. */
        internal fun noteProcessor(context: Context): NoteProcessor = synchronized(this) {
            sharedProcessor ?: NoteProcessor.create(context.applicationContext, CoroutineScope(SupervisorJob() + Dispatchers.Default),
                recording = { note.value.recording }, onIdle = { onProcessorIdle?.invoke() }).also { sharedProcessor = it }
        }
        /** Note commands are admitted by [NoteAdmission] instead; HIDE and CANCEL only ever stop things. */
        internal fun needsAccessibilityConsent(action: String?) = action !in setOf(HIDE, CANCEL, RECORD_NOTE, STOP_NOTE)
        private const val CHANNEL = "parla_dictation"
        private const val NOTIFICATION = 10
        private val BUSY = DictationStatus(Phase.ERROR, "Still finishing the last recording. Try again in a moment.")
        private val mutableStatus = MutableStateFlow(DictationStatus())
        val status = mutableStatus.asStateFlow()
        private val mutableArmed = MutableStateFlow(false)
        /** The service is running and ready; the control itself appears only while a keyboard is open. */
        val armed = mutableArmed.asStateFlow()
        private val mutableNote = MutableStateFlow(NoteState())
        /** The recording note, for the notes screens; [NoteState.message] is the last stop's notice. */
        internal val note = mutableNote.asStateFlow()
        /** Starts a note from the visible app (a microphone foreground service may start only then). Returns why not, or null. */
        fun recordNote(context: Context): String? {
            val store = Store.get(context)
            val settings = store.data.value.settings
            val models = ModelManager.get(context)
            val granted = { permission: String -> context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED }
            NoteAdmission.refusal(store.ready, settings.notesAcknowledgedAt != null, granted(Manifest.permission.RECORD_AUDIO),
                granted(Manifest.permission.POST_NOTIFICATIONS), models.selected(settings)?.let { models.file(it).isFile } == true,
                context.noBackupFilesDir.usableSpace, status.value.phase, note.value.recording)?.let { return it }
            context.startForegroundService(Intent(context, ParlaService::class.java).setAction(RECORD_NOTE))
            return null
        }
        /** How [command] starts the service. The service is not exported, so every note start passes [recordNote]'s admission. */
        internal fun launch(action: String, consent: () -> Boolean): Launch = when {
            action == RECORD_NOTE -> Launch.NOTE
            action != SHOW && action != TOGGLE -> Launch.SERVICE
            consent() -> Launch.FOREGROUND
            else -> Launch.SETUP
        }
        /** Declining accessibility hides the bubble and stops and saves a recording note, armed or not. */
        internal fun hideOnDecline(armed: Boolean, note: NoteState) = armed || note.recording
        fun command(context: Context, action: String) {
            val intent = { Intent(context, ParlaService::class.java).setAction(action) }
            when (launch(action) { Store.get(context).accessibilityConsentGranted }) {
                Launch.NOTE -> recordNote(context)?.let { refusal -> mutableNote.update { it.copy(message = refusal) } }
                Launch.SETUP -> context.startActivity(Intent(context, MainActivity::class.java).putExtra("route", "Setup")
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP))
                Launch.FOREGROUND -> context.startForegroundService(intent())
                Launch.SERVICE -> context.startService(intent())
            }
        }
    }
}

internal enum class Launch { NOTE, SETUP, FOREGROUND, SERVICE }
