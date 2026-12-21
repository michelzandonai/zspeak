package com.zspeak.android

import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.inputmethodservice.InputMethodService
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.text.InputType
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.core.content.ContextCompat
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Teclado QWERTY nativo do Android (`InputMethodService`) estilo escuro (1B) com barra única
 * superior de voz, prévia ao vivo direto no campo de texto via `setComposingText` e
 * suporte completo a letras PT-BR (`ç`), símbolos, Shift/Caps Lock e háptico tátil.
 */
class ZSpeakInputMethodService : InputMethodService() {

    private enum class State {
        UNPAIRED,
        NO_MIC_PERMISSION,
        IDLE,
        RECORDING,
        TRANSCRIBING,
        READY_TO_INSERT,
        ERROR,
    }

    private enum class HapticKind {
        KEY_TAP,
        RECORD_START,
        RECORD_DONE,
    }

    private enum class FinishAction {
        PASTE_ONLY,
        PASTE_AND_SUBMIT,
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val previewWorker = Executors.newSingleThreadExecutor()
    private val recorder = PcmAudioRecorder()
    private val apiClient = ZSpeakApiClient()
    private var audioManager: AudioManager? = null
    private var activeAudioFocusRequest: AudioFocusRequest? = null
    private lateinit var store: PairingStore
    private lateinit var cloudAuthStore: CloudAuthStore
    private lateinit var retryStore: PendingAudioRetryStore
    private lateinit var historyStore: TranscriptionHistoryStore
    private lateinit var vocabularyStore: AndroidVocabularyStore

    private val recordingSessionId = AtomicLong(0)
    private val previewInFlight = AtomicBoolean(false)
    private val lastPreviewBytes = AtomicInteger(0)
    private var cachedVibrator: Vibrator? = null
    private var effectKeyTap: VibrationEffect? = null
    private var effectRecordStart: VibrationEffect? = null
    private var effectRecordDone: VibrationEffect? = null
    private var touchSlopPaddingPx: Float = 0f

    private var state: State = State.IDLE
    private var statusMessage: String = ""
    private var macReachable: Boolean? = null

    private var currentLayer: KeyboardLayer = KeyboardLayer.LETTERS
    private var shiftState: ShiftState = ShiftState.OFF
    private var lastShiftTapMs: Long = 0L

    private var stagedDraftText: String = ""
    private var hasHistoryCached: Boolean = false
    private var finishAction: FinishAction = FinishAction.PASTE_ONLY
    private var isInputViewVisible: Boolean = false
    private var editorGeneration = 0L
    private var recordingEditor: Long? = null
    private var recordingOwner: String? = null
    private var pendingRequestId: String? = null
    private var recordingSourceApp = "Android"
    private var recordingStartedElapsedMs: Long = 0L
    private var floatingOverlay: FloatingRecordingOverlay? = null

    private var isHistoryOpen: Boolean = false
    private var historyItems: List<TranscriptionHistoryItem> = emptyList()
    private var selectedHistoryItem: TranscriptionHistoryItem? = null
    private var isLoadingHistory: Boolean = false
    private var localHistoryOffset: Int = 0
    private var localHistoryHasMore: Boolean = false
    private var remoteHistoryOffset: Int = 0
    private var remoteHistoryHasMore: Boolean = false
    private var remoteHistoryUnsupported: Boolean = false

    private var topBarCompact: LinearLayout? = null
    private var voiceComposerCard: LinearLayout? = null
    private var qwertyContainer: LinearLayout? = null
    private var historyPanel: LinearLayout? = null
    private var historyScrollView: ScrollView? = null
    private var historyListContainer: LinearLayout? = null
    private var txtHistoryFooter: TextView? = null
    private var historyDetailContainer: LinearLayout? = null
    private var btnHistoryBack: Button? = null
    private var btnHistoryClose: Button? = null
    private var txtHistoryTitle: TextView? = null
    private var txtHistoryDetailMeta: TextView? = null
    private var txtHistoryDetailText: TextView? = null
    private var btnHistoryCopy: Button? = null
    private var btnHistoryPaste: Button? = null
    private var btnSettings: Button? = null
    private var imgRouteIcon: ImageView? = null
    private var txtVoicePreview: TextView? = null
    private var txtCardStatus: TextView? = null
    private var txtCardTimer: TextView? = null
    private var btnCardCancel: Button? = null
    private var btnCardStop: Button? = null
    private var btnCardInsert: Button? = null
    private var voiceRibbon: VoiceRibbonView? = null
    private var txtErrorHint: TextView? = null
    private var topBarSpacer: View? = null
    private var loadingHairline: LoadingHairlineView? = null
    private var btnVoice: LinearLayout? = null
    private var statusDot: View? = null
    private var txtVoiceLabel: TextView? = null
    private var txtLatency: TextView? = null
    private var btnLast: Button? = null

    private var rowKeys1: LinearLayout? = null
    private var rowKeys2: LinearLayout? = null
    private var rowKeys3: LinearLayout? = null
    private var keyButtonsByRow: List<List<Button>> = emptyList()

    private var btnShift: Button? = null
    private var btnBackspace: Button? = null
    private var btnLayerToggle: Button? = null

    private val previewTickRunnable = object : Runnable {
        override fun run() {
            if (state != State.RECORDING) return
            requestLivePreviewIfReady()
            mainHandler.postDelayed(this, PREVIEW_INTERVAL_MS)
        }
    }

    private val recordingTimerRunnable = object : Runnable {
        override fun run() {
            if (state != State.RECORDING) return
            updateCardTimerText()
            mainHandler.postDelayed(this, TIMER_REFRESH_MS)
        }
    }

    private val backspaceRepeatRunnable = object : Runnable {
        override fun run() {
            if (btnBackspace?.isPressed != true) return
            handleBackspacePress()
            mainHandler.postDelayed(this, BACKSPACE_REPEAT_MS)
        }
    }

    override fun onCreate() {
        super.onCreate()
        store = PairingStore(this)
        cloudAuthStore = CloudAuthStore(this)
        retryStore = PendingAudioRetryStore(filesDir) { cloudAuthStore.localOwner }
        historyStore = TranscriptionHistoryStore(filesDir) { cloudAuthStore.dirtyHistoryIds }
        vocabularyStore = AndroidVocabularyStore(filesDir)
        val initialLastText = store.lastText
        val initialLastLatencyMs = store.lastLatencyMs
        hasHistoryCached = initialLastText.isNotBlank()
        worker.execute {
            runCatching { retryStore.migrateLegacyAudio() }
            runCatching { historyStore.seedFromLastTextIfEmpty(initialLastText, initialLastLatencyMs) }
            val hasItems = runCatching { historyStore.hasItems() }.getOrDefault(false)
            if (hasItems && !hasHistoryCached) {
                mainHandler.post {
                    hasHistoryCached = true
                    if (!isHistoryOpen && state == State.IDLE) {
                        btnLast?.visibility = View.VISIBLE
                    }
                }
            }
        }
        audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        touchSlopPaddingPx = dpToPx(16).toFloat()
        floatingOverlay = FloatingRecordingOverlay(
            context = this,
            onTapRestore = { restoreKeyboardFromOverlay() },
            onPositionSaved = { snapRight, yRatio ->
                store.overlaySnapRight = snapRight
                store.overlayYRatio = yRatio
            },
        )
        initHaptics()
    }

    private fun initHaptics() {
        cachedVibrator = resolveVibrator()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            effectKeyTap = VibrationEffect.createPredefined(VibrationEffect.EFFECT_TICK)
            effectRecordStart = VibrationEffect.createPredefined(VibrationEffect.EFFECT_CLICK)
            effectRecordDone = VibrationEffect.createPredefined(VibrationEffect.EFFECT_DOUBLE_CLICK)
        } else {
            @Suppress("DEPRECATION")
            run {
                effectKeyTap = VibrationEffect.createOneShot(10L, VibrationEffect.DEFAULT_AMPLITUDE)
                effectRecordStart = VibrationEffect.createOneShot(20L, VibrationEffect.DEFAULT_AMPLITUDE)
                effectRecordDone = VibrationEffect.createOneShot(28L, VibrationEffect.DEFAULT_AMPLITUDE)
            }
        }
    }

    override fun onCreateInputView(): View {
        val root = layoutInflater.inflate(R.layout.keyboard_zspeak, null)
        topBarCompact = root.findViewById(R.id.topBarCompact)
        voiceComposerCard = root.findViewById(R.id.voiceComposerCard)
        qwertyContainer = root.findViewById(R.id.qwertyContainer)
        historyPanel = root.findViewById(R.id.historyPanel)
        historyScrollView = root.findViewById(R.id.historyScrollView)
        historyListContainer = root.findViewById(R.id.historyListContainer)
        txtHistoryFooter = root.findViewById(R.id.txtHistoryFooter)
        historyDetailContainer = root.findViewById(R.id.historyDetailContainer)
        btnHistoryBack = root.findViewById(R.id.btnHistoryBack)
        btnHistoryClose = root.findViewById(R.id.btnHistoryClose)
        txtHistoryTitle = root.findViewById(R.id.txtHistoryTitle)
        txtHistoryDetailMeta = root.findViewById(R.id.txtHistoryDetailMeta)
        txtHistoryDetailText = root.findViewById(R.id.txtHistoryDetailText)
        btnHistoryCopy = root.findViewById(R.id.btnHistoryCopy)
        btnHistoryPaste = root.findViewById(R.id.btnHistoryPaste)
        btnSettings = root.findViewById(R.id.btnSettings)
        imgRouteIcon = root.findViewById(R.id.imgRouteIcon)
        txtVoicePreview = root.findViewById(R.id.txtVoicePreview)
        txtCardStatus = root.findViewById(R.id.txtCardStatus)
        txtCardTimer = root.findViewById(R.id.txtCardTimer)
        btnCardCancel = root.findViewById(R.id.btnCardCancel)
        btnCardStop = root.findViewById(R.id.btnCardStop)
        btnCardInsert = root.findViewById(R.id.btnCardInsert)
        voiceRibbon = root.findViewById(R.id.voiceRibbon)
        txtErrorHint = root.findViewById(R.id.txtErrorHint)
        topBarSpacer = root.findViewById(R.id.topBarSpacer)
        loadingHairline = root.findViewById(R.id.loadingHairline)
        btnVoice = root.findViewById(R.id.btnVoice)
        statusDot = root.findViewById(R.id.statusDot)
        txtVoiceLabel = root.findViewById(R.id.txtVoiceLabel)
        txtLatency = root.findViewById(R.id.txtLatency)
        btnLast = root.findViewById(R.id.btnLast)

        rowKeys1 = root.findViewById(R.id.rowKeys1)
        rowKeys2 = root.findViewById(R.id.rowKeys2)
        rowKeys3 = root.findViewById(R.id.rowKeys3)
        btnShift = root.findViewById(R.id.btnShift)
        btnBackspace = root.findViewById(R.id.btnBackspace)
        btnLayerToggle = root.findViewById(R.id.btnLayerToggle)

        btnSettings?.setOnClickListener {
            triggerHaptic(it, HapticKind.KEY_TAP)
            openMainApp()
        }
        btnVoice?.setOnClickListener { onVoiceButtonPressed() }
        btnCardCancel?.setOnClickListener {
            triggerHaptic(it, HapticKind.RECORD_DONE)
            cancelOrDiscard()
        }
        btnCardStop?.setOnClickListener {
            triggerHaptic(it, HapticKind.RECORD_DONE)
            onCardSecondaryPressed()
        }
        btnCardInsert?.setOnClickListener {
            triggerHaptic(it, HapticKind.RECORD_START)
            onCardPrimaryPressed()
        }
        btnLast?.setOnClickListener {
            triggerHaptic(it, HapticKind.KEY_TAP)
            val last = store.lastText
            val formatted = LiveComposingHelper.formatForInlineInsert(last, readCharBeforeCursor())
            if (formatted.isNotEmpty()) {
                currentInputConnection?.commitText(formatted, 1)
            }
        }
        btnLast?.setOnLongClickListener {
            triggerHaptic(it, HapticKind.RECORD_START)
            openHistoryPanel()
            true
        }
        setupHistoryPanelListeners()

        setupKeyboardRows()
        setupBottomAndModifierKeys(root)
        setupBackspaceRepeat()
        renderKeyboardLayer()
        renderState()
        return root
    }

    override fun onStartInput(attribute: EditorInfo?, restarting: Boolean) {
        super.onStartInput(attribute, restarting)
        editorGeneration++
    }

    override fun onFinishInput() {
        editorGeneration++
        super.onFinishInput()
    }

    override fun onStartInputView(info: EditorInfo?, restarting: Boolean) {
        super.onStartInputView(info, restarting)
        isInputViewVisible = true
        floatingOverlay?.hide()
        shiftState = ShiftState.OFF
        currentLayer = KeyboardLayer.LETTERS
        renderKeyboardLayer()
        if (state == State.READY_TO_INSERT && recordingOwner != cloudAuthStore.localOwner) {
            stagedDraftText = ""
            state = State.IDLE
        }
        when (state) {
            State.RECORDING -> {
                renderState()
                startPreviewLoop()
                startRecordingTimer()
            }
            State.TRANSCRIBING, State.READY_TO_INSERT -> {
                renderState()
            }
            else -> refreshPrerequisitesAndMaybeRecord()
        }
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        super.onFinishInputView(finishingInput)
        isInputViewVisible = false
        stopPreviewLoop()
        stopRecordingTimer()
        stopBackspaceRepeat()
        previewInFlight.set(false)
        closeHistoryPanel(render = false)
        voiceRibbon?.setActive(false)
        loadingHairline?.setLoading(false)
        when (state) {
            State.RECORDING -> {
                floatingOverlay?.show(
                    startedElapsedMs = recordingStartedElapsedMs,
                    snapRight = store.overlaySnapRight,
                    yRatio = store.overlayYRatio,
                )
            }
            State.TRANSCRIBING -> Unit
            else -> updateIndicators()
        }
    }

    override fun onDestroy() {
        isInputViewVisible = false
        stopPreviewLoop()
        stopRecordingTimer()
        stopBackspaceRepeat()
        floatingOverlay?.hide()
        RecordingKeepAliveService.stop(this)
        voiceRibbon?.setActive(false)
        loadingHairline?.setLoading(false)
        recordingSessionId.incrementAndGet()
        recorder.cancel()
        abandonRecordingAudioFocus()
        worker.shutdownNow()
        previewWorker.shutdownNow()
        mainHandler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    private fun setupKeyboardRows() {
        val containers = listOfNotNull(rowKeys1, rowKeys2, rowKeys3)
        val initialRows = KeyboardLayoutModel.rowsFor(KeyboardLayer.LETTERS, ShiftState.OFF)
        val marginPx = dpToPx(2)

        keyButtonsByRow = containers.mapIndexed { rowIndex, container ->
            container.removeAllViews()
            val keys = initialRows.getOrNull(rowIndex).orEmpty()
            keys.map { label ->
                val button = Button(this).apply {
                    text = label
                    isAllCaps = false
                    minWidth = 0
                    minimumWidth = 0
                    minHeight = 0
                    minimumHeight = 0
                    setPadding(0, 0, 0, 0)
                    stateListAnimator = null
                    backgroundTintList = null
                    gravity = Gravity.CENTER
                    setTextColor(Color.parseColor("#F1F3F5"))
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
                    setBackgroundResource(R.drawable.bg_key_normal)
                    layoutParams = LinearLayout.LayoutParams(
                        0,
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        1f,
                    ).apply {
                        marginStart = marginPx
                        marginEnd = marginPx
                    }
                    attachFastKeyTouch(this) { view ->
                        commitTypedText((view as Button).text.toString())
                    }
                }
                container.addView(button)
                button
            }
        }
    }

    private fun attachFastKeyTouch(target: View, onCommit: (View) -> Unit) {
        target.setOnTouchListener { view, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    view.isPressed = true
                    triggerHaptic(view, HapticKind.KEY_TAP)
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val slop = touchSlopPaddingPx
                    val inside = event.x >= -slop && event.x <= view.width + slop &&
                        event.y >= -slop && event.y <= view.height + slop
                    if (view.isPressed != inside) {
                        view.isPressed = inside
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    val slop = touchSlopPaddingPx
                    val inside = event.x >= -slop && event.x <= view.width + slop &&
                        event.y >= -slop && event.y <= view.height + slop
                    view.isPressed = false
                    if (inside) {
                        onCommit(view)
                    }
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    view.isPressed = false
                    true
                }
                else -> false
            }
        }
    }

    private fun setupBottomAndModifierKeys(root: View) {
        btnShift?.setOnTouchListener { view, event ->
            if (event.actionMasked == MotionEvent.ACTION_DOWN) {
                triggerHaptic(view, HapticKind.KEY_TAP)
            }
            false
        }
        btnShift?.setOnClickListener {
            handleShiftTap()
        }
        btnShift?.setOnLongClickListener {
            triggerHaptic(it, HapticKind.RECORD_START)
            shiftState = ShiftState.CAPS_LOCK
            renderKeyboardLayer()
            true
        }

        btnLayerToggle?.setOnTouchListener { view, event ->
            if (event.actionMasked == MotionEvent.ACTION_DOWN) {
                triggerHaptic(view, HapticKind.KEY_TAP)
            }
            false
        }
        btnLayerToggle?.setOnClickListener {
            currentLayer = if (currentLayer == KeyboardLayer.LETTERS) {
                KeyboardLayer.SYMBOLS
            } else {
                KeyboardLayer.LETTERS
            }
            renderKeyboardLayer()
        }

        root.findViewById<Button>(R.id.btnSwitchKeyboard).apply {
            setOnClickListener {
                triggerHaptic(this, HapticKind.KEY_TAP)
                switchKeyboard()
            }
            setOnLongClickListener {
                triggerHaptic(this, HapticKind.RECORD_START)
                showKeyboardPicker()
                true
            }
        }

        attachFastKeyTouch(root.findViewById(R.id.btnComma)) { commitTypedText(",") }
        attachFastKeyTouch(root.findViewById(R.id.btnSpace)) { commitTypedText(" ") }
        attachFastKeyTouch(root.findViewById(R.id.btnPeriod)) { commitTypedText(".") }
        attachFastKeyTouch(root.findViewById(R.id.btnReturn)) { performReturnOrAction() }
    }

    private fun handleShiftTap() {
        val now = SystemClock.uptimeMillis()
        shiftState = when (shiftState) {
            ShiftState.CAPS_LOCK -> ShiftState.OFF
            ShiftState.ONCE -> {
                if (now - lastShiftTapMs <= SHIFT_DOUBLE_TAP_MS) {
                    ShiftState.CAPS_LOCK
                } else {
                    ShiftState.OFF
                }
            }
            ShiftState.OFF -> {
                lastShiftTapMs = now
                ShiftState.ONCE
            }
        }
        renderKeyboardLayer()
    }

    private fun renderKeyboardLayer() {
        val rows = KeyboardLayoutModel.rowsFor(currentLayer, shiftState)
        keyButtonsByRow.forEachIndexed { rowIndex, buttons ->
            val labels = rows.getOrNull(rowIndex).orEmpty()
            buttons.forEachIndexed { colIndex, button ->
                button.text = labels.getOrNull(colIndex).orEmpty()
            }
        }

        btnLayerToggle?.text = KeyboardLayoutModel.layerToggleLabel(currentLayer)

        if (currentLayer == KeyboardLayer.LETTERS) {
            btnShift?.visibility = View.VISIBLE
            when (shiftState) {
                ShiftState.OFF -> {
                    btnShift?.text = "⇧"
                    btnShift?.setBackgroundResource(R.drawable.bg_key_special)
                    btnShift?.setTextColor(Color.parseColor("#E2E5EC"))
                }
                ShiftState.ONCE -> {
                    btnShift?.text = "⇧"
                    btnShift?.setBackgroundResource(R.drawable.bg_key_action)
                    btnShift?.setTextColor(Color.WHITE)
                }
                ShiftState.CAPS_LOCK -> {
                    btnShift?.text = "⇪"
                    btnShift?.setBackgroundResource(R.drawable.bg_key_action)
                    btnShift?.setTextColor(Color.WHITE)
                }
            }
        } else {
            btnShift?.visibility = View.GONE
        }
    }

    private fun setupBackspaceRepeat() {
        val button = btnBackspace ?: return
        button.setOnTouchListener { view, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    view.isPressed = true
                    stopBackspaceRepeat()
                    triggerHaptic(view, HapticKind.KEY_TAP)
                    handleBackspacePress()
                    mainHandler.postDelayed(backspaceRepeatRunnable, BACKSPACE_INITIAL_DELAY_MS)
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    view.isPressed = false
                    stopBackspaceRepeat()
                    true
                }
                else -> false
            }
        }
    }

    private fun stopBackspaceRepeat() {
        mainHandler.removeCallbacks(backspaceRepeatRunnable)
    }

    private fun handleBackspacePress() {
        deleteOneChar()
    }

    /** Apaga um caractere ou seleção enviando `KEYCODE_DEL` direto, sem IPC síncrono. */
    private fun deleteOneChar() {
        currentInputConnection ?: return
        sendDownUpKeyEvents(KeyEvent.KEYCODE_DEL)
    }

    private fun commitTypedText(text: String) {
        val ic = currentInputConnection ?: return
        ic.commitText(text, 1)

        if (currentLayer == KeyboardLayer.LETTERS &&
            shiftState == ShiftState.ONCE &&
            text.any { it.isLetter() }
        ) {
            shiftState = ShiftState.OFF
            renderKeyboardLayer()
        }
    }

    private fun performReturnOrAction() {
        val ic = currentInputConnection ?: return
        val info = currentInputEditorInfo
        val isMultiLine = info != null && (info.inputType and InputType.TYPE_TEXT_FLAG_MULTI_LINE) != 0
        val actionId = info?.imeOptions?.and(EditorInfo.IME_MASK_ACTION) ?: EditorInfo.IME_ACTION_NONE
        if (!isMultiLine && actionId != EditorInfo.IME_ACTION_NONE && actionId != EditorInfo.IME_ACTION_UNSPECIFIED) {
            ic.performEditorAction(actionId)
        } else {
            ic.commitText("\n", 1)
        }
    }

    private fun readCharBeforeCursor(): Char? {
        return runCatching {
            currentInputConnection?.getTextBeforeCursor(1, 0)?.lastOrNull()
        }.getOrNull()
    }

    private fun refreshPrerequisitesAndMaybeRecord() {
        val config = store.load()
        if (config == null) {
            state = State.UNPAIRED
            statusMessage = "Parear app"
            macReachable = null
            renderState()
            return
        }

        val hasMic = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasMic) {
            state = State.NO_MIC_PERMISSION
            statusMessage = "Liberar mic"
            renderState()
            return
        }

        if (state == State.UNPAIRED || state == State.NO_MIC_PERMISSION || state == State.ERROR) {
            state = State.IDLE
            statusMessage = ""
        }

        if (state == State.IDLE && store.autoRecordOnOpen) {
            startRecording()
        } else {
            renderState()
            pingMacAsync(config)
        }
    }

    private fun onVoiceButtonPressed() {
        when (state) {
            State.IDLE, State.ERROR -> startRecording()
            State.RECORDING -> stopAndInsert()
            State.READY_TO_INSERT -> confirmInsertDraft()
            State.UNPAIRED, State.NO_MIC_PERMISSION -> {
                triggerHaptic(btnVoice, HapticKind.KEY_TAP)
                openMainApp()
            }
            State.TRANSCRIBING -> Unit
        }
    }

    private fun onCardSecondaryPressed() {
        when (state) {
            State.RECORDING -> stopForReview()
            State.READY_TO_INSERT, State.ERROR -> {
                stagedDraftText = ""
                startRecording()
            }
            else -> Unit
        }
    }

    private fun onCardPrimaryPressed() {
        when (state) {
            State.RECORDING -> stopAndInsert()
            State.READY_TO_INSERT -> confirmInsertDraft()
            State.ERROR -> {
                if (retryStore.hasPendingAudio()) {
                    retryPendingTranscription()
                } else {
                    startRecording()
                }
            }
            else -> Unit
        }
    }

    private fun cancelOrDiscard() {
        if (state == State.RECORDING || state == State.TRANSCRIBING) {
            cancelRecording()
        } else {
            stagedDraftText = ""
            finishAction = FinishAction.PASTE_ONLY
            discardPendingRetry()
        }
    }

    private fun stopForReview() {
        if (state != State.RECORDING) return
        finishAction = FinishAction.PASTE_ONLY
        stopAndTranscribe()
    }

    private fun stopAndInsert() {
        if (state != State.RECORDING) return
        finishAction = FinishAction.PASTE_ONLY
        stopAndTranscribe()
    }

    private fun confirmInsertDraft(submit: Boolean = false) {
        val text = stagedDraftText.trim()
        if (text.isNotEmpty() && !insertFormattedText(text, submit = false)) {
            statusMessage = "Selecione o campo e tente colar novamente."
            renderState()
            return
        }
        stagedDraftText = ""
        finishAction = FinishAction.PASTE_ONLY
        state = State.IDLE
        statusMessage = ""
        triggerHaptic(btnCardInsert, HapticKind.RECORD_DONE)
        renderState()
        if (text.isNotEmpty() && store.autoSwitchBack) {
            switchKeyboard()
        }
    }

    private fun startRecording() {
        val config = store.load()
        if (config == null) {
            state = State.UNPAIRED
            statusMessage = "Parear app"
            renderState()
            return
        }

        val hasMic = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasMic) {
            state = State.NO_MIC_PERMISSION
            statusMessage = "Liberar mic"
            renderState()
            return
        }

        try {
            val session = recordingSessionId.incrementAndGet()
            lastPreviewBytes.set(0)
            previewInFlight.set(false)
            stagedDraftText = ""
            finishAction = FinishAction.PASTE_ONLY
            closeHistoryPanel(render = false)
            floatingOverlay?.hide()

            requestRecordingAudioFocus()
            recordingEditor = editorGeneration
            recordingOwner = cloudAuthStore.localOwner
            pendingRequestId = null
            recordingSourceApp = currentInputEditorInfo?.packageName?.substringAfterLast('.') ?: "Android"
            recorder.start(onLimitReached = {
                mainHandler.post {
                    if (recordingSessionId.get() == session && state == State.RECORDING) {
                        Toast.makeText(this, "Limite de 10 minutos. Transcrevendo a gravação.", Toast.LENGTH_LONG).show()
                        stopAndInsert()
                    }
                }
            }) { rms ->
                voiceRibbon?.pushAudioLevel(rms)
            }
            if (recordingSessionId.get() == session) {
                recordingStartedElapsedMs = SystemClock.elapsedRealtime()
                RecordingKeepAliveService.start(this, System.currentTimeMillis())
                state = State.RECORDING
                statusMessage = ""
                macReachable = true
                triggerHaptic(btnVoice, HapticKind.RECORD_START)
                startPreviewLoop()
                startRecordingTimer()
            }
        } catch (e: Exception) {
            stopRecordingTimer()
            RecordingKeepAliveService.stop(this)
            abandonRecordingAudioFocus()
            stagedDraftText = ""
            state = State.ERROR
            statusMessage = e.message ?: "Erro mic"
        }
        renderState()
    }

    private fun startPreviewLoop() {
        stopPreviewLoop()
        mainHandler.postDelayed(previewTickRunnable, PREVIEW_INTERVAL_MS)
    }

    private fun stopPreviewLoop() {
        mainHandler.removeCallbacks(previewTickRunnable)
    }

    private fun startRecordingTimer() {
        stopRecordingTimer()
        updateCardTimerText()
        mainHandler.postDelayed(recordingTimerRunnable, TIMER_REFRESH_MS)
    }

    private fun stopRecordingTimer() {
        mainHandler.removeCallbacks(recordingTimerRunnable)
    }

    private fun updateCardTimerText() {
        if (state != State.RECORDING) return
        val elapsed = SystemClock.elapsedRealtime() - recordingStartedElapsedMs
        txtCardTimer?.text = "● ${FloatingOverlayMath.formatElapsed(elapsed)} / 10:00"
    }

    private fun requestLivePreviewIfReady() {
        if (state != State.RECORDING) return
        if (previewInFlight.get()) return
        val config = store.load() ?: return

        if (!previewInFlight.compareAndSet(false, true)) return
        updateIndicators()
        val mySession = recordingSessionId.get()
        val sourceApp = recordingSourceApp

        previewWorker.execute {
            try {
                val snapshot = recorder.snapshotForPreview(maxDurationSeconds = PREVIEW_WINDOW_SECONDS)
                if (mySession != recordingSessionId.get() || snapshot.totalBytes < MIN_PREVIEW_BYTES ||
                    snapshot.totalBytes - lastPreviewBytes.get() < PREVIEW_STRIDE_BYTES) return@execute
                lastPreviewBytes.set(snapshot.totalBytes)
                val boostedBytes = PcmAudioMath.normalizeForSpeechPcm16InPlace(snapshot.bytes)
                val result = apiClient.transcribePcm16(
                    config = config,
                    pcmBytes = boostedBytes,
                    sourceApp = sourceApp,
                    mode = "preview",
                    deviceId = store.deviceId,
                    deviceName = store.deviceName,
                )
                mainHandler.post {
                    if (recordingSessionId.get() == mySession && state == State.RECORDING) {
                        val trimmed = result.text.trim()
                        if (trimmed.isNotEmpty()) {
                            stagedDraftText = trimmed
                            txtVoicePreview?.text = trimmed
                            txtVoicePreview?.setTextColor(Color.parseColor("#F1F5F9"))
                        }
                    }
                }
            } catch (_: Exception) {
                // Prévia é melhor-esforço; falha transitória não interrompe a gravação.
            } finally {
                if (recordingSessionId.get() == mySession) previewInFlight.set(false)
                mainHandler.post { updateIndicators() }
            }
        }
    }

    private fun stopAndTranscribe() {
        stopPreviewLoop()
        stopRecordingTimer()
        floatingOverlay?.hide()
        RecordingKeepAliveService.stop(this)
        val transcribingSession = recordingSessionId.incrementAndGet()

        val config = store.load()
        if (config == null) {
            recorder.cancel()
            abandonRecordingAudioFocus()
            stagedDraftText = ""
            state = State.UNPAIRED
            statusMessage = "Parear app"
            renderState()
            return
        }

        val rawPcmBytes = recorder.stop()
        abandonRecordingAudioFocus()
        if (rawPcmBytes.size < 11_200) {
            stagedDraftText = ""
            finishAction = FinishAction.PASTE_ONLY
            state = State.IDLE
            statusMessage = "Áudio curto"
            renderState()
            return
        }

        uploadFinalPcm(
            config = config,
            pcmBytes = rawPcmBytes,
            requestId = java.util.UUID.randomUUID().toString(),
            transcribingSession = transcribingSession,
            prepareAudio = true,
        )
    }

    private fun retryPendingTranscription() {
        val config = store.load()
        if (config == null) {
            state = State.UNPAIRED
            statusMessage = "Parear app"
            renderState()
            return
        }
        val reqId = retryStore.metadata()?.requestId ?: return
        recordingOwner = cloudAuthStore.localOwner
        finishAction = FinishAction.PASTE_ONLY
        val transcribingSession = recordingSessionId.incrementAndGet()
        recordingEditor = null
        recordingSourceApp = "Android"
        uploadFinalPcm(
            config = config,
            pcmBytes = null,
            requestId = reqId,
            transcribingSession = transcribingSession,
        )
    }

    private fun discardPendingRetry() {
        if (state == State.ERROR) pendingRequestId?.let { retryStore.clear(it) }
        pendingRequestId = null
        stagedDraftText = ""
        if (state == State.ERROR || state == State.READY_TO_INSERT) {
            state = if (store.load() == null) State.UNPAIRED else State.IDLE
            statusMessage = ""
        }
        renderState()
    }

    private fun uploadFinalPcm(
        config: PairingConfig,
        pcmBytes: ByteArray?,
        requestId: String,
        transcribingSession: Long,
        prepareAudio: Boolean = false,
    ) {
        state = State.TRANSCRIBING
        statusMessage = ""
        renderState()

        val sourceApp = recordingSourceApp
        val target = recordingEditor
        val owner = recordingOwner
        val queue = PendingAudioRetryStore(filesDir) { owner }
        pendingRequestId = requestId
        worker.execute {
            try {
                val audio = if (prepareAudio) {
                    val raw = requireNotNull(pcmBytes)
                    val guardDecision = AndroidAccidentalCaptureGuard.evaluatePcm16(raw)
                    if (!guardDecision.isValid) {
                        mainHandler.post {
                            if (recordingSessionId.get() != transcribingSession) return@post
                            stagedDraftText = ""
                            finishAction = FinishAction.PASTE_ONLY
                            pendingRequestId = null
                            state = State.IDLE
                            statusMessage = if (guardDecision == AccidentalCaptureDecision.Discarded(AccidentalCaptureReason.TOO_SHORT)) {
                                "Áudio curto"
                            } else {
                                "Sem fala"
                            }
                            renderState()
                        }
                        return@execute
                    }
                    PcmAudioMath.normalizeForSpeechPcm16InPlace(raw)
                } else {
                    queue.load(requestId) ?: error("Não foi possível ler a gravação. Tente novamente.")
                }
                if (recordingSessionId.get() != transcribingSession) {
                    if (prepareAudio) runCatching { queue.clear(requestId) }
                    return@execute
                }
                if (prepareAudio) queue.save(pcmBytes = audio, requestId = requestId)
                check(owner == cloudAuthStore.localOwner) { "A conta mudou. O áudio ficou salvo na conta anterior." }
                val trimRange = PcmAudioMath.findSpeechTrimRange(audio)
                val uploadOffset = if (trimRange.isEmpty()) 0 else trimRange.first
                val uploadLength = if (trimRange.isEmpty()) audio.size else (trimRange.last - trimRange.first + 1)
                val payload = PcmAudioMath.chooseUploadPayload(
                    pcmBytes = audio,
                    offset = uploadOffset,
                    length = uploadLength,
                    m4aEncoder = { bytes, off, len -> AndroidAacEncoder.encodePcm16ToM4a(cacheDir, bytes, off, len) },
                )
                val result = executeWithTransientRetry(
                    retryDelaysMs = listOf(600L, 1_500L),
                    shouldContinue = {
                        recordingSessionId.get() == transcribingSession && owner == cloudAuthStore.localOwner
                    },
                    isRetryable = { error ->
                        error is ZSpeakApiException.NetworkError ||
                            (error is ZSpeakApiException.ServerError && error.isTransient)
                    },
                ) {
                    apiClient.transcribeAudio(
                        config = config,
                        audioBytes = payload.bytes,
                        offset = payload.offset,
                        length = payload.length,
                        contentType = payload.contentType,
                        audioFormatHeader = payload.audioFormatHeader,
                        sourceApp = sourceApp,
                        requestId = requestId,
                        mode = "final",
                        deviceId = store.deviceId,
                        deviceName = store.deviceName,
                    )
                }
                if (recordingSessionId.get() != transcribingSession) {
                    if (prepareAudio) runCatching { queue.clear(requestId) }
                    return@execute
                }
                val rawTrimmed = result.text.trim()
                val trimmed = if (rawTrimmed.isNotEmpty()) {
                    synchronized(CloudAuthStore.localDataLock) {
                        if (owner == cloudAuthStore.localOwner) {
                            // O Mac já executa PTBRTextNormalizer.normalize (pontuação e caixa); aqui aplicamos apenas vocabulário local.
                            runCatching { vocabularyStore.applyReplacements(rawTrimmed) }.getOrDefault(rawTrimmed)
                        } else {
                            rawTrimmed
                        }
                    }
                } else {
                    rawTrimmed
                }
                // A colagem não aguarda a leitura e a gravação do histórico;
                // a leitura de `localOwner` e escrita de `lastText` ficam sob `localDataLock` para evitar corrida na troca de conta.
                mainHandler.post {
                    if (recordingSessionId.get() != transcribingSession) return@post
                    val sameOwner = synchronized(CloudAuthStore.localDataLock) {
                        if (owner != cloudAuthStore.localOwner) {
                            false
                        } else {
                            if (trimmed.isNotEmpty()) {
                                store.lastText = trimmed
                                store.lastLatencyMs = result.processingMs
                            }
                            true
                        }
                    }
                    if (!sameOwner) {
                        stagedDraftText = ""
                        state = State.IDLE
                        renderState()
                        return@post
                    }
                    finishAction = FinishAction.PASTE_ONLY
                    macReachable = true
                    if (trimmed.isNotEmpty()) {
                        val shouldPaste = LiveComposingHelper.canInsertAutomatically(target, editorGeneration, isInputViewVisible)
                        val inserted = shouldPaste && insertFormattedText(trimmed, submit = false, switchBackOnDone = store.autoSwitchBack)
                        stagedDraftText = if (inserted) "" else trimmed
                        state = if (inserted) State.IDLE else State.READY_TO_INSERT
                        statusMessage = if (inserted) "" else "Confira o destino e toque em colar."
                        triggerHaptic(btnCardInsert, HapticKind.RECORD_DONE)
                    } else {
                        stagedDraftText = ""
                        state = State.IDLE
                        statusMessage = "Sem fala"
                    }
                    renderState()
                }
                // Isola erros de I/O do histórico após o texto já ter sido entregue para nunca reverter a UI para erro nem reter o áudio na fila.
                synchronized(CloudAuthStore.localDataLock) {
                    if (owner != cloudAuthStore.localOwner) return@execute
                    if (trimmed.isNotEmpty()) {
                        runCatching {
                            val savedID = historyStore.append(
                                id = requestId,
                                text = trimmed,
                                durationSeconds = result.durationSeconds,
                                processingMs = result.processingMs,
                                sourceApp = sourceApp,
                                deviceName = store.deviceName,
                                devicePlatform = "android",
                            )
                            if (savedID.isNotEmpty()) {
                                cloudAuthStore.markHistoryDirty(savedID)
                                hasHistoryCached = true
                            }
                        }
                    }
                    runCatching { queue.clear(requestId) }
                }
            } catch (e: Exception) {
                val message = e.message ?: "Erro no Mac"
                runCatching { queue.updateError(message, requestId) }
                mainHandler.post {
                    if (recordingSessionId.get() != transcribingSession) return@post
                    finishAction = FinishAction.PASTE_ONLY
                    macReachable = false
                    state = State.ERROR
                    statusMessage = message
                    renderState()
                }
            }
        }
    }

    private fun insertFormattedText(
        rawText: String,
        submit: Boolean,
        switchBackOnDone: Boolean = false,
    ): Boolean {
        val formattedFinal = LiveComposingHelper.formatForInlineInsert(
            rawText = rawText,
            charBeforeCursor = readCharBeforeCursor(),
        )
        if (formattedFinal.isEmpty() ||
            runCatching { currentInputConnection?.commitText(formattedFinal, 1) }.getOrNull() != true) return false
        if (submit) {
            val target = editorGeneration
            mainHandler.postDelayed(
                {
                    if (!LiveComposingHelper.canInsertAutomatically(target, editorGeneration, isInputViewVisible)) return@postDelayed
                    performSubmitAction()
                    if (switchBackOnDone) {
                        switchKeyboard()
                    }
                },
                SUBMIT_DELAY_MS,
            )
        } else if (switchBackOnDone) {
            switchKeyboard()
        }
        return true
    }

    private fun performSubmitAction() {
        val ic = currentInputConnection ?: return
        val actionId = SubmitActionResolver.resolveActionId(currentInputEditorInfo?.imeOptions ?: 0)
        if (actionId != null) {
            ic.performEditorAction(actionId)
        } else {
            sendDownUpKeyEvents(KeyEvent.KEYCODE_ENTER)
        }
    }

    private fun cancelRecording() {
        stopPreviewLoop()
        stopRecordingTimer()
        floatingOverlay?.hide()
        RecordingKeepAliveService.stop(this)
        val wasTranscribing = state == State.TRANSCRIBING
        val cancelledRequestId = pendingRequestId
        recordingSessionId.incrementAndGet()
        if (state == State.RECORDING) {
            recorder.cancel()
        } else if (wasTranscribing && !cancelledRequestId.isNullOrBlank()) {
            val owner = recordingOwner
            val queue = PendingAudioRetryStore(filesDir) { owner }
            pendingRequestId = null
            worker.execute { runCatching { queue.clear(cancelledRequestId) } }
        }
        abandonRecordingAudioFocus()
        stagedDraftText = ""
        finishAction = FinishAction.PASTE_ONLY
        state = State.IDLE
        statusMessage = ""
        renderState()
    }

    private fun requestRecordingAudioFocus() {
        val manager = audioManager ?: return
        abandonRecordingAudioFocus()
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
            .setAudioAttributes(attrs)
            .setWillPauseWhenDucked(false)
            .setAcceptsDelayedFocusGain(false)
            .setOnAudioFocusChangeListener { /* Foco exclusivo mantido até o fim da fala */ }
            .build()
        activeAudioFocusRequest = request
        runCatching { manager.requestAudioFocus(request) }
    }

    private fun abandonRecordingAudioFocus() {
        val request = activeAudioFocusRequest ?: return
        activeAudioFocusRequest = null
        runCatching { audioManager?.abandonAudioFocusRequest(request) }
    }

    private fun pingMacAsync(config: PairingConfig) {
        worker.execute {
            val ok = runCatching {
                apiClient.ping(
                    config = config,
                    deviceId = store.deviceId,
                    deviceName = store.deviceName,
                ).ok
            }.getOrDefault(false)
            mainHandler.post {
                macReachable = ok
                if (state == State.IDLE) {
                    if (!ok) {
                        statusMessage = "Mac offline"
                    } else if (statusMessage == "Mac offline") {
                        statusMessage = ""
                    }
                    renderState()
                }
            }
        }
    }

    private fun updateRouteIcon(config: PairingConfig?) {
        val iconView = imgRouteIcon ?: return
        when {
            config == null || macReachable == false -> {
                iconView.setImageResource(R.drawable.ic_route_offline)
                iconView.contentDescription = if (config == null) "Não pareado" else "Mac offline"
            }
            config.normalizedBaseUrl.startsWith("https://", ignoreCase = true) -> {
                iconView.setImageResource(R.drawable.ic_route_shield)
                iconView.contentDescription = "Conexão segura VPS TLS"
            }
            else -> {
                iconView.setImageResource(R.drawable.ic_route_wifi)
                iconView.contentDescription = "Conexão local"
            }
        }
    }

    private fun renderState() {
        val latency = store.lastLatencyMs
        if (latency != null && latency > 0) {
            txtLatency?.text = "$latency ms"
            txtLatency?.visibility = View.VISIBLE
        } else {
            txtLatency?.visibility = View.GONE
        }

        val hasRetry = retryStore.hasPendingAudio()
        if (isHistoryOpen) {
            topBarCompact?.visibility = View.GONE
            voiceComposerCard?.visibility = View.GONE
            qwertyContainer?.visibility = View.GONE
            loadingHairline?.visibility = View.GONE
            historyPanel?.visibility = View.VISIBLE
            updateIndicators()
            return
        }

        historyPanel?.visibility = View.GONE
        qwertyContainer?.visibility = View.VISIBLE

        val showComposerCard = state == State.RECORDING ||
            state == State.TRANSCRIBING ||
            state == State.READY_TO_INSERT ||
            (state == State.ERROR && hasRetry)

        topBarCompact?.visibility = if (showComposerCard) View.GONE else View.VISIBLE
        voiceComposerCard?.visibility = if (showComposerCard) View.VISIBLE else View.GONE

        if (showComposerCard) {
            renderComposerCard(hasRetry, latency)
        } else {
            renderCompactTopBar()
        }
        updateIndicators()
    }

    private fun renderCompactTopBar() {
        btnLast?.visibility = if (state == State.IDLE && (store.lastText.isNotBlank() || hasHistoryCached)) {
            View.VISIBLE
        } else {
            View.GONE
        }
        val config = store.load()
        updateRouteIcon(config)

        val showDestination = state == State.IDLE && statusMessage.isBlank() && config != null
        val showHint = showDestination || state == State.ERROR || state == State.UNPAIRED ||
            state == State.NO_MIC_PERMISSION || (state == State.IDLE && statusMessage.isNotBlank())
        if (showHint) {
            txtErrorHint?.setTextColor(Color.parseColor(if (showDestination) "#93C5FD" else "#FF9F0A"))
            txtErrorHint?.text = when (state) {
                State.IDLE -> if (showDestination) "Áudio → ${config?.audioDestination}" else statusMessage
                State.UNPAIRED -> "Parear app"
                State.NO_MIC_PERMISSION -> "Liberar mic"
                else -> statusMessage
            }
            txtErrorHint?.visibility = View.VISIBLE
            topBarSpacer?.visibility = View.GONE
        } else {
            txtErrorHint?.visibility = View.GONE
            topBarSpacer?.visibility = View.VISIBLE
        }

        when (state) {
            State.UNPAIRED -> {
                btnVoice?.isEnabled = true
                btnVoice?.setBackgroundResource(R.drawable.bg_voice_pill_idle)
                statusDot?.setBackgroundResource(R.drawable.bg_mic_recording)
                txtVoiceLabel?.text = "Parear"
            }
            State.NO_MIC_PERMISSION -> {
                btnVoice?.isEnabled = true
                btnVoice?.setBackgroundResource(R.drawable.bg_voice_pill_idle)
                statusDot?.setBackgroundResource(R.drawable.bg_mic_recording)
                txtVoiceLabel?.text = "Mic"
            }
            State.ERROR -> {
                btnVoice?.isEnabled = true
                btnVoice?.setBackgroundResource(R.drawable.bg_voice_pill_idle)
                statusDot?.setBackgroundResource(R.drawable.bg_mic_recording)
                txtVoiceLabel?.text = "Falar"
            }
            else -> {
                btnVoice?.isEnabled = true
                btnVoice?.setBackgroundResource(R.drawable.bg_voice_pill_idle)
                statusDot?.setBackgroundResource(R.drawable.bg_mic_idle)
                txtVoiceLabel?.text = "Falar"
            }
        }
    }

    private fun renderComposerCard(hasRetry: Boolean, latency: Int?) {
        when (state) {
            State.RECORDING -> {
                if (stagedDraftText.isNotBlank()) {
                    txtVoicePreview?.text = stagedDraftText
                    txtVoicePreview?.setTextColor(Color.parseColor("#F1F5F9"))
                } else {
                    txtVoicePreview?.text = "Ouvindo você... fale normalmente"
                    txtVoicePreview?.setTextColor(Color.parseColor("#64748B"))
                }
                txtCardTimer?.visibility = View.VISIBLE
                updateCardTimerText()
                txtCardStatus?.visibility = View.GONE
                btnCardStop?.visibility = View.GONE
                btnCardInsert?.isEnabled = true
                btnCardInsert?.setBackgroundResource(R.drawable.bg_circle_btn_accent)
                btnCardInsert?.text = "✓"
                btnCardInsert?.contentDescription = "Parar e colar"
                btnCardInsert?.setTextColor(Color.WHITE)
            }
            State.TRANSCRIBING -> {
                txtVoicePreview?.text = stagedDraftText.ifBlank { "Transcrevendo áudio no Mac..." }
                txtVoicePreview?.setTextColor(
                    Color.parseColor(if (stagedDraftText.isNotBlank()) "#F1F5F9" else "#64748B"),
                )
                txtCardTimer?.visibility = View.GONE
                txtCardStatus?.visibility = View.VISIBLE
                txtCardStatus?.text = "Transcrevendo no Mac..."
                txtCardStatus?.setTextColor(Color.parseColor("#38BDF8"))
                btnCardStop?.visibility = View.GONE
                btnCardInsert?.isEnabled = false
                btnCardInsert?.setBackgroundResource(R.drawable.bg_circle_btn_accent)
                btnCardInsert?.text = "✓"
                btnCardInsert?.contentDescription = "Transcrevendo"
                btnCardInsert?.setTextColor(Color.parseColor("#80FFFFFF"))
            }
            State.READY_TO_INSERT -> {
                txtVoicePreview?.text = stagedDraftText
                txtVoicePreview?.setTextColor(Color.parseColor("#F8FAFC"))
                txtCardTimer?.visibility = View.GONE
                txtCardStatus?.visibility = View.VISIBLE
                txtCardStatus?.text = statusMessage.ifBlank { if (latency != null) "Pronto • $latency ms" else "Pronto para colar" }
                txtCardStatus?.setTextColor(Color.parseColor("#4FD19E"))
                btnCardStop?.visibility = View.VISIBLE
                btnCardStop?.text = "🎤"
                btnCardInsert?.isEnabled = true
                btnCardInsert?.setBackgroundResource(R.drawable.bg_circle_btn_accent)
                btnCardInsert?.text = "✓"
                btnCardInsert?.contentDescription = "Colar texto"
                btnCardInsert?.setTextColor(Color.WHITE)
            }
            State.ERROR -> {
                txtVoicePreview?.text = statusMessage.ifBlank { "Falha ao transcrever." }
                txtVoicePreview?.setTextColor(Color.parseColor("#FF9F0A"))
                txtCardTimer?.visibility = View.GONE
                txtCardStatus?.visibility = View.VISIBLE
                txtCardStatus?.text = if (hasRetry) retryStore.formattedDurationLabel() else "Erro"
                txtCardStatus?.setTextColor(Color.parseColor("#FF9F0A"))
                btnCardStop?.visibility = View.VISIBLE
                btnCardStop?.text = "🎤"
                btnCardInsert?.isEnabled = true
                if (hasRetry) {
                    btnCardInsert?.setBackgroundResource(R.drawable.bg_retry_pill)
                    btnCardInsert?.text = "↻"
                    btnCardInsert?.contentDescription = "Reenviar gravação"
                    btnCardInsert?.setTextColor(Color.parseColor("#FF9F0A"))
                } else {
                    btnCardInsert?.setBackgroundResource(R.drawable.bg_circle_btn_accent)
                    btnCardInsert?.text = "✓"
                    btnCardInsert?.contentDescription = "Gravar"
                    btnCardInsert?.setTextColor(Color.WHITE)
                }
            }
            else -> Unit
        }
    }

    private fun updateIndicators() {
        val recording = state == State.RECORDING
        if (recording) {
            voiceRibbon?.visibility = View.VISIBLE
            voiceRibbon?.setActive(true)
        } else {
            voiceRibbon?.setActive(false)
            voiceRibbon?.visibility = View.GONE
        }

        val loading = state == State.TRANSCRIBING || (recording && previewInFlight.get())
        if (loading) {
            loadingHairline?.visibility = View.VISIBLE
            loadingHairline?.setLoading(true)
        } else {
            loadingHairline?.setLoading(false)
            loadingHairline?.visibility = View.INVISIBLE
        }
    }

    // MARK: - Painel de Histórico

    private fun setupHistoryPanelListeners() {
        btnHistoryClose?.setOnClickListener {
            triggerHaptic(it, HapticKind.KEY_TAP)
            closeHistoryPanel()
        }
        btnHistoryBack?.setOnClickListener {
            triggerHaptic(it, HapticKind.KEY_TAP)
            selectedHistoryItem = null
            renderHistoryContent()
        }
        btnHistoryCopy?.setOnClickListener {
            val item = selectedHistoryItem ?: return@setOnClickListener
            triggerHaptic(it, HapticKind.KEY_TAP)
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            cm?.setPrimaryClip(ClipData.newPlainText("zspeak", item.text))
            btnHistoryCopy?.text = "Copiado"
            mainHandler.postDelayed({ btnHistoryCopy?.text = "Copiar" }, 1200)
        }
        btnHistoryPaste?.setOnClickListener {
            val item = selectedHistoryItem ?: return@setOnClickListener
            triggerHaptic(it, HapticKind.RECORD_DONE)
            insertHistoryItem(item, submit = false)
        }
        historyScrollView?.setOnScrollChangeListener { view, _, scrollY, _, _ ->
            val scrollView = view as? ScrollView ?: return@setOnScrollChangeListener
            val child = scrollView.getChildAt(0) ?: return@setOnScrollChangeListener
            val remaining = child.bottom - (scrollView.height + scrollY)
            if (remaining <= dpToPx(80)) {
                loadNextHistoryPage()
            }
        }
    }

    private fun openHistoryPanel() {
        if (state == State.RECORDING || state == State.TRANSCRIBING) return
        historyStore.seedFromLastTextIfEmpty(store.lastText, store.lastLatencyMs)

        val panel = historyPanel
        if (panel != null) {
            val targetHeight = minOf(dpToPx(460), (resources.displayMetrics.heightPixels * 0.62f).toInt().coerceAtLeast(dpToPx(320)))
            panel.layoutParams = panel.layoutParams.apply { height = targetHeight }
        }

        isHistoryOpen = true
        selectedHistoryItem = null
        historyItems = emptyList()
        localHistoryOffset = 0
        remoteHistoryOffset = 0
        remoteHistoryUnsupported = false

        val localPage = historyStore.page(offset = 0, limit = HISTORY_PAGE_SIZE)
        historyItems = localPage.items
        localHistoryOffset = localPage.items.size
        localHistoryHasMore = localPage.hasMore

        val config = store.load()
        remoteHistoryHasMore = (config != null)
        renderState()
        renderHistoryContent()

        if (config != null) {
            fetchRemoteHistoryPageAsync(config, offset = 0)
        }
    }

    private fun closeHistoryPanel(render: Boolean = true) {
        if (!isHistoryOpen && selectedHistoryItem == null) return
        isHistoryOpen = false
        selectedHistoryItem = null
        isLoadingHistory = false
        if (render) {
            renderState()
        }
    }

    private fun loadNextHistoryPage() {
        if (!isHistoryOpen || isLoadingHistory) return
        val canLoadMore = localHistoryHasMore || (remoteHistoryHasMore && !remoteHistoryUnsupported)
        if (!canLoadMore) return

        if (localHistoryHasMore) {
            val nextLocal = historyStore.page(offset = localHistoryOffset, limit = HISTORY_PAGE_SIZE)
            localHistoryOffset += nextLocal.items.size
            localHistoryHasMore = nextLocal.hasMore
            historyItems = TranscriptionHistoryStore.mergeUniqueNewestFirst(historyItems, nextLocal.items)
        }

        val config = store.load()
        if (config != null && remoteHistoryHasMore && !remoteHistoryUnsupported) {
            renderHistoryContent()
            fetchRemoteHistoryPageAsync(config, offset = remoteHistoryOffset)
        } else {
            renderHistoryContent()
        }
    }

    private fun fetchRemoteHistoryPageAsync(config: PairingConfig, offset: Int) {
        if (isLoadingHistory) return
        isLoadingHistory = true
        renderHistoryContent()

        worker.execute {
            val page = runCatching {
                apiClient.fetchHistory(
                    config = config,
                    offset = offset,
                    limit = HISTORY_PAGE_SIZE,
                    deviceId = store.deviceId,
                    deviceName = store.deviceName,
                )
            }.getOrNull()

            mainHandler.post {
                isLoadingHistory = false
                if (!isHistoryOpen) return@post
                if (page == null) {
                    remoteHistoryUnsupported = true
                    remoteHistoryHasMore = false
                } else {
                    historyItems = TranscriptionHistoryStore.mergeUniqueNewestFirst(historyItems, page.items)
                    remoteHistoryOffset = offset + page.items.size
                    remoteHistoryHasMore = page.hasMore && page.items.isNotEmpty()
                }
                renderHistoryContent()
            }
        }
    }

    private fun insertHistoryItem(item: TranscriptionHistoryItem, submit: Boolean) {
        val trimmed = item.text.trim()
        if (trimmed.isNotEmpty()) {
            store.lastText = trimmed
            if (item.processingMs != null) {
                store.lastLatencyMs = item.processingMs
            }
            closeHistoryPanel(render = true)
            insertFormattedText(trimmed, submit = submit)
        } else {
            closeHistoryPanel(render = true)
        }
    }

    private fun renderHistoryContent() {
        val selected = selectedHistoryItem
        if (selected != null) {
            btnHistoryBack?.visibility = View.VISIBLE
            txtHistoryTitle?.text = "Detalhe"
            historyScrollView?.visibility = View.GONE
            historyDetailContainer?.visibility = View.VISIBLE
            txtHistoryDetailMeta?.text = formatHistoryDetailMeta(selected)
            txtHistoryDetailText?.text = selected.text
            btnHistoryCopy?.text = "Copiar"
            return
        }

        btnHistoryBack?.visibility = View.GONE
        txtHistoryTitle?.text = "Histórico"
        historyDetailContainer?.visibility = View.GONE
        historyScrollView?.visibility = View.VISIBLE

        val container = historyListContainer ?: return
        container.removeAllViews()

        val rowPaddingH = dpToPx(10)
        val rowHeight = dpToPx(44)
        for (item in historyItems) {
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                minimumHeight = rowHeight
                setPadding(rowPaddingH, dpToPx(6), rowPaddingH, dpToPx(6))
                isClickable = true
                isFocusable = true
                setOnClickListener {
                    triggerHaptic(this, HapticKind.KEY_TAP)
                    selectedHistoryItem = item
                    renderHistoryContent()
                }
            }

            val titleView = TextView(this).apply {
                text = item.singleLinePreview()
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
                setTextColor(Color.parseColor("#F1F5F9"))
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                    marginEnd = dpToPx(8)
                }
            }

            val timeView = TextView(this).apply {
                text = formatHistoryTimestamp(item.timestampEpochSeconds)
                maxLines = 1
                setTextColor(Color.parseColor("#64748B"))
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            }

            row.addView(titleView)
            row.addView(timeView)
            container.addView(row)

            val divider = View(this).apply {
                setBackgroundColor(Color.parseColor("#18FFFFFF"))
                layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 1)
            }
            container.addView(divider)
        }

        val hasMore = localHistoryHasMore || (remoteHistoryHasMore && !remoteHistoryUnsupported)
        txtHistoryFooter?.apply {
            visibility = View.VISIBLE
            when {
                isLoadingHistory -> {
                    text = "Carregando..."
                    setOnClickListener(null)
                }
                historyItems.isEmpty() -> {
                    text = "Nenhuma transcrição no histórico ainda"
                    setOnClickListener(null)
                }
                hasMore -> {
                    text = "Carregar mais"
                    setOnClickListener { loadNextHistoryPage() }
                }
                else -> {
                    text = "Fim do histórico"
                    setOnClickListener(null)
                }
            }
        }
    }

    private fun formatHistoryTimestamp(epochSeconds: Double): String {
        val ms = (epochSeconds * 1000.0).toLong()
        val cal = Calendar.getInstance()
        val todayYear = cal.get(Calendar.YEAR)
        val todayDay = cal.get(Calendar.DAY_OF_YEAR)
        cal.timeInMillis = ms
        val itemYear = cal.get(Calendar.YEAR)
        val itemDay = cal.get(Calendar.DAY_OF_YEAR)
        if (itemYear == todayYear && itemDay == todayDay) {
            return SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(ms))
        }
        return SimpleDateFormat("dd/MM", Locale.getDefault()).format(Date(ms))
    }

    private fun formatHistoryDetailMeta(item: TranscriptionHistoryItem): String {
        val ms = (item.timestampEpochSeconds * 1000.0).toLong()
        val dateText = SimpleDateFormat("dd/MM/yyyy HH:mm:ss", Locale.getDefault()).format(Date(ms))
        val parts = mutableListOf(dateText)
        val dur = item.durationSeconds
        if (dur != null && dur >= 0.1) {
            parts.add(String.format(Locale.US, "%.1fs", dur))
        }
        val proc = item.processingMs
        if (proc != null && proc > 0) {
            parts.add("${proc}ms")
        }
        return parts.joinToString(" • ")
    }

    private fun triggerHaptic(view: View?, kind: HapticKind) {
        if (!store.hapticEnabled) return

        val vibrator = cachedVibrator
        val effect = when (kind) {
            HapticKind.KEY_TAP -> effectKeyTap
            HapticKind.RECORD_START -> effectRecordStart
            HapticKind.RECORD_DONE -> effectRecordDone
        }
        if (vibrator != null && effect != null && vibrator.hasVibrator()) {
            vibrator.vibrate(effect)
            return
        }

        view?.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
    }

    private fun resolveVibrator(): Vibrator? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val manager = getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
            manager?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
        }
    }

    private fun restoreKeyboardFromOverlay() {
        triggerHaptic(null, HapticKind.KEY_TAP)
        runCatching {
            @Suppress("DEPRECATION")
            requestShowSelf(InputMethodManager.SHOW_FORCED)
        }
        mainHandler.postDelayed(
            {
                if (!isInputViewVisible && state == State.RECORDING) {
                    Toast.makeText(
                        this,
                        "Toque em um campo de texto para abrir o teclado",
                        Toast.LENGTH_SHORT,
                    ).show()
                }
            },
            350L,
        )
    }

    private fun switchKeyboard() {
        val switched = runCatching { switchToPreviousInputMethod() }.getOrDefault(false)
        if (!switched) {
            showKeyboardPicker()
        }
    }

    private fun showKeyboardPicker() {
        val imm = getSystemService(INPUT_METHOD_SERVICE) as? InputMethodManager
        imm?.showInputMethodPicker()
    }

    private fun openMainApp() {
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
    }

    private fun dpToPx(dp: Int): Int {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            dp.toFloat(),
            resources.displayMetrics,
        ).toInt()
    }

    companion object {
        private const val PREVIEW_INTERVAL_MS = 1_200L
        private const val PREVIEW_WINDOW_SECONDS = 6
        private const val MIN_PREVIEW_BYTES = 16_000     // 0,5 s a 16 kHz PCM16 mono
        private const val PREVIEW_STRIDE_BYTES = 25_600  // 0,8 s de fala nova entre prévias
        private const val BACKSPACE_INITIAL_DELAY_MS = 280L
        private const val BACKSPACE_REPEAT_MS = 50L
        private const val SHIFT_DOUBLE_TAP_MS = 400L
        private const val SUBMIT_DELAY_MS = 45L
        private const val TIMER_REFRESH_MS = 500L
        private const val HISTORY_PAGE_SIZE = 20
    }
}
