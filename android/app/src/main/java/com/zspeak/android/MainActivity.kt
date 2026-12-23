package com.zspeak.android

import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.provider.Settings
import android.view.View
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import com.google.android.material.switchmaterial.SwitchMaterial
import java.io.File
import java.util.concurrent.Executors

class MainActivity : AppCompatActivity() {

    private lateinit var store: PairingStore
    private lateinit var retryStore: PendingAudioRetryStore
    private var visibleRetryId: String? = null
    private lateinit var historyStore: TranscriptionHistoryStore
    private lateinit var vocabularyStore: AndroidVocabularyStore
    private lateinit var cloudAuthStore: CloudAuthStore
    private lateinit var cloudSyncManager: CloudSyncManager
    private val apiClient = ZSpeakApiClient()
    private val worker = Executors.newSingleThreadExecutor()

    private lateinit var txtAppVersion: TextView
    private lateinit var txtRouteBadge: TextView
    private lateinit var cardOtaCompleted: LinearLayout
    private lateinit var txtOtaCompletedTitle: TextView
    private lateinit var cardOtaUpdate: LinearLayout
    private lateinit var txtOtaTitle: TextView
    private lateinit var txtOtaNotes: TextView
    private lateinit var progressOta: ProgressBar
    private lateinit var txtOtaProgress: TextView
    private lateinit var btnInstallOta: Button

    // Views de Conta e Cloud Sync
    private lateinit var txtCloudBadge: TextView
    private lateinit var txtCloudStatusMessage: TextView
    private lateinit var layoutCloudAuthForm: LinearLayout
    private lateinit var btnCloudModeLogin: Button
    private lateinit var btnCloudModeRegister: Button
    private lateinit var editCloudBaseUrl: EditText
    private lateinit var editCloudName: EditText
    private lateinit var editCloudEmail: EditText
    private lateinit var editCloudPassword: EditText
    private lateinit var editCloudInviteCode: EditText
    private lateinit var btnCloudSubmitAuth: Button
    private lateinit var layoutCloudSignedIn: LinearLayout
    private lateinit var txtCloudUserTitle: TextView
    private lateinit var txtCloudUserMeta: TextView
    private lateinit var btnCloudSyncNow: Button
    private lateinit var btnCloudTogglePassword: Button
    private lateinit var btnCloudLogout: Button
    private lateinit var layoutCloudChangePassword: LinearLayout
    private lateinit var editCloudCurrentPassword: EditText
    private lateinit var editCloudNewPassword: EditText
    private lateinit var switchCloudRevokeOthers: SwitchMaterial
    private lateinit var btnCloudSavePassword: Button

    private lateinit var txtMacStatus: TextView
    private lateinit var txtMacDetail: TextView
    private lateinit var cardPendingRetry: LinearLayout
    private lateinit var txtPendingRetryTitle: TextView
    private lateinit var txtPendingRetryError: TextView
    private lateinit var btnRetryApp: Button
    private lateinit var editBaseUrl: EditText
    private lateinit var editToken: EditText
    private lateinit var btnMicPermission: Button
    private lateinit var btnOverlayPermission: Button
    private lateinit var switchAutoRecord: SwitchMaterial
    private lateinit var switchAutoReturn: SwitchMaterial
    private lateinit var switchHaptics: SwitchMaterial

    private var availableUpdate: OtaReleaseInfo? = null
    private var lastUpdateCheckElapsedMs: Long = -60_000L
    private var isCheckingUpdate = false
    private var isDownloadingUpdate = false
    private var isCloudRegisterMode = false
    private var isCloudBusy = false
    private var lastCloudMessage: String? = null
    private var isCloudMessageError = false
    private var suppressSwitchCallbacks = false

    private val requestMicPermission = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
        updatePermissionButton()
        val msg = if (granted) "Microfone liberado!" else "Permissão de microfone negada."
        Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        store = PairingStore(this)
        historyStore = TranscriptionHistoryStore(filesDir) { cloudAuthStore.dirtyHistoryIds }
        vocabularyStore = AndroidVocabularyStore(filesDir)
        cloudAuthStore = CloudAuthStore(this)
        retryStore = PendingAudioRetryStore(filesDir) { cloudAuthStore.localOwner }
        runCatching { retryStore.migrateLegacyAudio() }
        cloudSyncManager = CloudSyncManager(
            authStore = cloudAuthStore,
            pairingStore = store,
            historyStore = historyStore,
            vocabularyStore = vocabularyStore,
            cloudClient = CloudSyncClient(),
            remoteApiClient = apiClient,
            appVersionProvider = { currentVersionInfo().first },
        )

        txtAppVersion = findViewById(R.id.txtAppVersion)
        txtRouteBadge = findViewById(R.id.txtRouteBadge)
        cardOtaCompleted = findViewById(R.id.cardOtaCompleted)
        txtOtaCompletedTitle = findViewById(R.id.txtOtaCompletedTitle)
        cardOtaUpdate = findViewById(R.id.cardOtaUpdate)
        txtOtaTitle = findViewById(R.id.txtOtaTitle)
        txtOtaNotes = findViewById(R.id.txtOtaNotes)
        progressOta = findViewById(R.id.progressOta)
        txtOtaProgress = findViewById(R.id.txtOtaProgress)
        btnInstallOta = findViewById(R.id.btnInstallOta)
        findViewById<Button>(R.id.btnDismissOtaCompleted).setOnClickListener {
            cardOtaCompleted.visibility = View.GONE
        }

        // Bindings de Conta e Cloud Sync
        txtCloudBadge = findViewById(R.id.txtCloudBadge)
        txtCloudStatusMessage = findViewById(R.id.txtCloudStatusMessage)
        layoutCloudAuthForm = findViewById(R.id.layoutCloudAuthForm)
        btnCloudModeLogin = findViewById(R.id.btnCloudModeLogin)
        btnCloudModeRegister = findViewById(R.id.btnCloudModeRegister)
        editCloudBaseUrl = findViewById(R.id.editCloudBaseUrl)
        editCloudName = findViewById(R.id.editCloudName)
        editCloudEmail = findViewById(R.id.editCloudEmail)
        editCloudPassword = findViewById(R.id.editCloudPassword)
        editCloudInviteCode = findViewById(R.id.editCloudInviteCode)
        btnCloudSubmitAuth = findViewById(R.id.btnCloudSubmitAuth)
        layoutCloudSignedIn = findViewById(R.id.layoutCloudSignedIn)
        txtCloudUserTitle = findViewById(R.id.txtCloudUserTitle)
        txtCloudUserMeta = findViewById(R.id.txtCloudUserMeta)
        btnCloudSyncNow = findViewById(R.id.btnCloudSyncNow)
        btnCloudTogglePassword = findViewById(R.id.btnCloudTogglePassword)
        btnCloudLogout = findViewById(R.id.btnCloudLogout)
        layoutCloudChangePassword = findViewById(R.id.layoutCloudChangePassword)
        editCloudCurrentPassword = findViewById(R.id.editCloudCurrentPassword)
        editCloudNewPassword = findViewById(R.id.editCloudNewPassword)
        switchCloudRevokeOthers = findViewById(R.id.switchCloudRevokeOthers)
        btnCloudSavePassword = findViewById(R.id.btnCloudSavePassword)

        editCloudBaseUrl.setText(cloudAuthStore.baseUrl)
        cloudAuthStore.currentUser?.email?.let { existingEmail ->
            editCloudEmail.setText(existingEmail)
        }
        btnCloudModeLogin.setOnClickListener {
            isCloudRegisterMode = false
            updateCloudCard()
        }
        btnCloudModeRegister.setOnClickListener {
            isCloudRegisterMode = true
            updateCloudCard()
        }
        btnCloudSubmitAuth.setOnClickListener { submitCloudAuth() }
        btnCloudSyncNow.setOnClickListener { triggerCloudSync(userInitiated = true) }
        btnCloudTogglePassword.setOnClickListener {
            val showing = layoutCloudChangePassword.visibility == View.VISIBLE
            layoutCloudChangePassword.visibility = if (showing) View.GONE else View.VISIBLE
        }
        btnCloudSavePassword.setOnClickListener { submitCloudChangePassword() }
        btnCloudLogout.setOnClickListener { confirmCloudLogout() }

        txtMacStatus = findViewById(R.id.txtMacStatus)
        txtMacDetail = findViewById(R.id.txtMacDetail)
        cardPendingRetry = findViewById(R.id.cardPendingRetry)
        txtPendingRetryTitle = findViewById(R.id.txtPendingRetryTitle)
        txtPendingRetryError = findViewById(R.id.txtPendingRetryError)
        btnRetryApp = findViewById(R.id.btnRetryApp)
        editBaseUrl = findViewById(R.id.editBaseUrl)

        val (versionName, _) = currentVersionInfo()
        txtAppVersion.text = "v$versionName"

        btnInstallOta.setOnClickListener { onInstallOtaClicked() }

        btnRetryApp.setOnClickListener { retryPendingFromApp() }
        findViewById<Button>(R.id.btnDiscardApp).setOnClickListener {
            visibleRetryId?.let { retryStore.clear(it) }
            updatePendingRetryCard()
            Toast.makeText(this, "Gravação pendente descartada.", Toast.LENGTH_SHORT).show()
        }
        editToken = findViewById(R.id.editToken)
        btnMicPermission = findViewById(R.id.btnMicPermission)
        btnOverlayPermission = findViewById(R.id.btnOverlayPermission)
        switchAutoRecord = findViewById(R.id.switchAutoRecord)
        switchAutoReturn = findViewById(R.id.switchAutoReturn)
        switchHaptics = findViewById(R.id.switchHaptics)

        refreshSwitchesFromStore()

        switchAutoRecord.setOnCheckedChangeListener { _, checked ->
            if (suppressSwitchCallbacks) return@setOnCheckedChangeListener
            store.autoRecordOnOpen = checked
            cloudSyncManager.notifyPreferencesChanged()
            if (cloudSyncManager.isAuthenticated) triggerCloudSync(userInitiated = false)
        }
        switchAutoReturn.setOnCheckedChangeListener { _, checked ->
            if (suppressSwitchCallbacks) return@setOnCheckedChangeListener
            store.autoSwitchBack = checked
            cloudSyncManager.notifyPreferencesChanged()
            if (cloudSyncManager.isAuthenticated) triggerCloudSync(userInitiated = false)
        }
        switchHaptics.setOnCheckedChangeListener { _, checked ->
            if (suppressSwitchCallbacks) return@setOnCheckedChangeListener
            store.hapticEnabled = checked
            cloudSyncManager.notifyPreferencesChanged()
            if (cloudSyncManager.isAuthenticated) triggerCloudSync(userInitiated = false)
        }

        findViewById<Button>(R.id.btnPingMac).setOnClickListener { testConnection() }
        findViewById<Button>(R.id.btnPastePairing).setOnClickListener { pastePairingCode() }
        findViewById<Button>(R.id.btnEmulatorLocal).setOnClickListener {
            editBaseUrl.setText("http://10.0.2.2:48731")
            Toast.makeText(this, "URL do emulador preenchida. Cole o token do Mac.", Toast.LENGTH_SHORT).show()
        }
        findViewById<Button>(R.id.btnSaveManual).setOnClickListener { saveManualConfig() }

        btnMicPermission.setOnClickListener {
            requestMicPermission.launch(Manifest.permission.RECORD_AUDIO)
        }
        btnOverlayPermission.setOnClickListener {
            openOverlayPermissionSettings()
        }
        findViewById<Button>(R.id.btnEnableIme).setOnClickListener {
            startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS))
        }
        findViewById<Button>(R.id.btnPickIme).setOnClickListener {
            val imm = getSystemService(INPUT_METHOD_SERVICE) as? InputMethodManager
            imm?.showInputMethodPicker()
        }

        loadConfigIntoFields()
        handleDeepLink(intent)
        checkCompletedOtaBanner()
        updatePermissionButton()
        updateOverlayPermissionButton()
        updatePendingRetryCard()
        updateCloudCard()
        testConnection()
    }

    override fun onResume() {
        super.onResume()
        checkCompletedOtaBanner()
        updatePermissionButton()
        updateOverlayPermissionButton()
        updatePendingRetryCard()
        updateCloudCard()
        if (cloudSyncManager.isAuthenticated) {
            triggerCloudSync(userInitiated = false)
        }
        checkForUpdates(force = false)
    }

    private fun refreshSwitchesFromStore() {
        suppressSwitchCallbacks = true
        try {
            switchAutoRecord.isChecked = store.autoRecordOnOpen
            switchAutoReturn.isChecked = store.autoSwitchBack
            switchHaptics.isChecked = store.hapticEnabled
        } finally {
            suppressSwitchCallbacks = false
        }
    }

    // MARK: - Conta e Cloud Sync

    private fun updateCloudCard() {
        val authenticated = cloudSyncManager.isAuthenticated
        val expired = cloudSyncManager.isSessionExpired
        val user = cloudSyncManager.currentUser

        if (authenticated && user != null) {
            layoutCloudAuthForm.visibility = View.GONE
            layoutCloudSignedIn.visibility = View.VISIBLE
            txtCloudBadge.text = if (isCloudBusy) "Sincronizando..." else "Sincronizada"
            txtCloudBadge.setTextColor(Color.parseColor(if (isCloudBusy) "#60A5FA" else "#4FD19E"))
            txtCloudUserTitle.text = "${user.name} (${user.email})"

            val histCount = historyStore.activeCount()
            val vocabCount = vocabularyStore.activeEntries().size
            val lastSyncLabel = cloudSyncManager.lastSyncAt?.take(19)?.replace("T", " ") ?: "Pendente"
            txtCloudUserMeta.text = "Último sync: $lastSyncLabel • $histCount textos • $vocabCount termos"
            btnCloudSyncNow.isEnabled = !isCloudBusy
            btnCloudSyncNow.text = if (isCloudBusy) "Sincronizando..." else "Sincronizar agora"
            btnCloudSavePassword.isEnabled = !isCloudBusy
        } else {
            layoutCloudAuthForm.visibility = View.VISIBLE
            layoutCloudSignedIn.visibility = View.GONE
            layoutCloudChangePassword.visibility = View.GONE

            if (expired) {
                txtCloudBadge.text = "Sessão expirada"
                txtCloudBadge.setTextColor(Color.parseColor("#FBBF24"))
            } else {
                txtCloudBadge.text = "Desconectada"
                txtCloudBadge.setTextColor(Color.parseColor("#94A3B8"))
            }

            editCloudName.visibility = if (isCloudRegisterMode) View.VISIBLE else View.GONE
            editCloudInviteCode.visibility = if (isCloudRegisterMode) View.VISIBLE else View.GONE
            btnCloudModeLogin.setBackgroundResource(
                if (isCloudRegisterMode) R.drawable.bg_btn_secondary else R.drawable.bg_btn_primary,
            )
            btnCloudModeRegister.setBackgroundResource(
                if (isCloudRegisterMode) R.drawable.bg_btn_primary else R.drawable.bg_btn_secondary,
            )
            btnCloudSubmitAuth.isEnabled = !isCloudBusy
            btnCloudSubmitAuth.text = when {
                isCloudBusy -> "Conectando..."
                isCloudRegisterMode -> "Criar conta e sincronizar"
                expired -> "Entrar novamente"
                else -> "Entrar e sincronizar"
            }
        }

        val statusText = when {
            !lastCloudMessage.isNullOrBlank() -> lastCloudMessage!!
            expired -> "Sua sessão expirou. Entre novamente — seu histórico e vocabulário locais continuam intactos."
            authenticated -> "Sincronização bidirecional ativa (histórico, vocabulário e preferências)."
            else -> "Sincronize histórico, vocabulário e preferências entre Mac, iPhone e Android."
        }
        txtCloudStatusMessage.text = statusText
        txtCloudStatusMessage.setTextColor(
            when {
                isCloudMessageError || expired -> Color.parseColor("#FBBF24")
                authenticated -> Color.parseColor("#94A3B8")
                else -> Color.parseColor("#CBD5E1")
            },
        )
    }

    private fun submitCloudAuth() {
        if (isCloudBusy) return
        val baseUrl = editCloudBaseUrl.text.toString().trim().ifEmpty { CloudAuthStore.DEFAULT_BASE_URL }
        val email = editCloudEmail.text.toString().trim()
        val password = editCloudPassword.text.toString()
        val name = editCloudName.text.toString().trim()
        val inviteCode = editCloudInviteCode.text.toString().trim().takeIf { it.isNotEmpty() }

        if (!email.contains("@")) {
            Toast.makeText(this, "Informe um e-mail válido.", Toast.LENGTH_SHORT).show()
            return
        }
        if (isCloudRegisterMode && name.length < 2) {
            Toast.makeText(this, "Informe seu nome (mín. 2 caracteres).", Toast.LENGTH_SHORT).show()
            return
        }
        if (password.length < (if (isCloudRegisterMode) 8 else 1)) {
            Toast.makeText(this, "Informe sua senha.", Toast.LENGTH_SHORT).show()
            return
        }

        isCloudBusy = true
        lastCloudMessage = null
        isCloudMessageError = false
        updateCloudCard()

        worker.execute {
            try {
                val outcome = if (isCloudRegisterMode) {
                    cloudSyncManager.register(
                        baseUrl = baseUrl,
                        name = name,
                        email = email,
                        password = password,
                        inviteCode = inviteCode,
                    )
                } else {
                    cloudSyncManager.login(
                        baseUrl = baseUrl,
                        email = email,
                        password = password,
                    )
                }
                runOnUiThread {
                    isCloudBusy = false
                    editCloudPassword.setText("")
                    editCloudInviteCode.setText("")
                    refreshSwitchesFromStore()
                    updatePendingRetryCard()
                    if (outcome.ok) {
                        lastCloudMessage = "Conta conectada e sincronizada."
                        isCloudMessageError = false
                        checkForUpdates(force = true)
                    } else {
                        lastCloudMessage = outcome.errorMessage ?: "Falha na sincronização inicial."
                        isCloudMessageError = true
                    }
                    updateCloudCard()
                }
            } catch (e: Exception) {
                runOnUiThread {
                    isCloudBusy = false
                    lastCloudMessage = e.message ?: "Falha ao autenticar na nuvem."
                    isCloudMessageError = true
                    updateCloudCard()
                }
            }
        }
    }

    private fun triggerCloudSync(userInitiated: Boolean) {
        if (isCloudBusy) return
        if (!cloudSyncManager.isAuthenticated) {
            if (userInitiated) updateCloudCard()
            return
        }
        isCloudBusy = true
        if (userInitiated) {
            lastCloudMessage = null
            isCloudMessageError = false
        }
        updateCloudCard()

        worker.execute {
            val outcome = cloudSyncManager.syncNow(userInitiated = userInitiated)
            runOnUiThread {
                isCloudBusy = false
                refreshSwitchesFromStore()
                if (outcome.ok) {
                    if (userInitiated) {
                        lastCloudMessage = "Sincronizado (${outcome.pulledTranscriptions} recebidos, ${outcome.pushedTranscriptions} enviados)."
                        isCloudMessageError = false
                    }
                } else if (outcome.sessionExpired) {
                    lastCloudMessage = outcome.errorMessage
                        ?: "Sessão expirada. Entre novamente (seus dados locais foram preservados)."
                    isCloudMessageError = true
                } else if (userInitiated) {
                    lastCloudMessage = outcome.errorMessage ?: "Erro ao sincronizar."
                    isCloudMessageError = true
                }
                updateCloudCard()
            }
        }
    }

    private fun submitCloudChangePassword() {
        if (isCloudBusy) return
        val current = editCloudCurrentPassword.text.toString()
        val next = editCloudNewPassword.text.toString()
        val revokeOthers = switchCloudRevokeOthers.isChecked
        if (current.isEmpty() || next.length < 8) {
            Toast.makeText(this, "Informe a senha atual e uma nova senha com ao menos 8 caracteres.", Toast.LENGTH_SHORT).show()
            return
        }
        isCloudBusy = true
        lastCloudMessage = null
        isCloudMessageError = false
        updateCloudCard()

        worker.execute {
            try {
                cloudSyncManager.changePassword(
                    currentPassword = current,
                    newPassword = next,
                    revokeOtherSessions = revokeOthers,
                )
                runOnUiThread {
                    isCloudBusy = false
                    editCloudCurrentPassword.setText("")
                    editCloudNewPassword.setText("")
                    layoutCloudChangePassword.visibility = View.GONE
                    lastCloudMessage = "Senha atualizada com sucesso."
                    isCloudMessageError = false
                    updateCloudCard()
                }
            } catch (e: Exception) {
                runOnUiThread {
                    isCloudBusy = false
                    lastCloudMessage = e.message ?: "Não foi possível alterar a senha."
                    isCloudMessageError = true
                    updateCloudCard()
                }
            }
        }
    }

    private fun confirmCloudLogout() {
        AlertDialog.Builder(this)
            .setTitle("Sair da conta na nuvem?")
            .setMessage("Você sairá da sincronização neste Android, mas seu histórico e vocabulário locais continuarão preservados no aparelho.")
            .setPositiveButton("Sair") { _, _ ->
                isCloudBusy = true
                updateCloudCard()
                worker.execute {
                    cloudSyncManager.logout()
                    runOnUiThread {
                        isCloudBusy = false
                        lastCloudMessage = "Desconectado. Seus dados locais foram preservados."
                        isCloudMessageError = false
                        updateCloudCard()
                    }
                }
            }
            .setNegativeButton("Cancelar", null)
            .show()
    }

    private fun checkCompletedOtaBanner() {
        val (currentVer, currentCode) = currentVersionInfo()
        val completedVer = store.consumeCompletedOtaInstall(currentVer, currentCode) ?: return
        txtOtaCompletedTitle.text = "zspeak v$completedVer instalado com sucesso!"
        cardOtaCompleted.visibility = View.VISIBLE
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleDeepLink(intent)
    }

    override fun onDestroy() {
        worker.shutdownNow()
        super.onDestroy()
    }

    private fun handleDeepLink(intent: Intent?) {
        val raw = intent?.dataString ?: return
        val parsed = PairingConfig.parse(raw) ?: return
        store.save(parsed)
        loadConfigIntoFields()
        Toast.makeText(this, "Mac pareado!", Toast.LENGTH_SHORT).show()
        testConnection()
    }

    private fun loadConfigIntoFields() {
        val config = store.load()
        if (config != null) {
            editBaseUrl.setText(config.displayOrigin)
            editToken.setText(config.cleanToken)
        }
        updateRouteBadge(config)
    }

    private fun updateRouteBadge(config: PairingConfig? = store.load()) {
        val destination = config?.audioDestination ?: "o servidor que você parear"
        findViewById<TextView>(R.id.txtAudioDestination).text =
            "Enquanto você fala, o zspeak envia trechos de áudio para $destination. Ao terminar, envia a gravação completa. Cancelar interrompe novos envios."
        when {
            config == null -> {
                txtRouteBadge.text = "Não pareado"
                txtRouteBadge.setTextColor(Color.parseColor("#FBBF24"))
            }
            config.normalizedBaseUrl.startsWith("https://", ignoreCase = true) -> {
                txtRouteBadge.text = "HTTPS"
                txtRouteBadge.setTextColor(Color.parseColor("#4FD19E"))
            }
            else -> {
                txtRouteBadge.text = "Remoto"
                txtRouteBadge.setTextColor(Color.parseColor("#68A8FF"))
            }
        }
    }

    private fun pastePairingCode() {
        val clipboard = getSystemService(CLIPBOARD_SERVICE) as? ClipboardManager
        val raw = clipboard?.primaryClip?.getItemAt(0)?.text?.toString().orEmpty()
        val parsed = PairingConfig.parse(raw)
        if (parsed == null) {
            Toast.makeText(this, "Nenhum código zspeak://pair válido no clipboard.", Toast.LENGTH_SHORT).show()
            return
        }
        store.save(parsed)
        loadConfigIntoFields()
        Toast.makeText(this, "Mac pareado via clipboard!", Toast.LENGTH_SHORT).show()
        testConnection()
    }

    private fun saveManualConfig() {
        val address = editBaseUrl.text.toString().trim()
        val saved = store.load()
        val config = PairingConfig(
            baseUrl = if (saved != null && address == saved.displayOrigin) saved.normalizedBaseUrl else address,
            token = editToken.text.toString(),
        )
        if (!config.isValid) {
            Toast.makeText(this, "Informe URL http(s) e token válidos.", Toast.LENGTH_SHORT).show()
            return
        }
        store.save(config)
        editBaseUrl.setText(config.displayOrigin)
        updateRouteBadge(config)
        Toast.makeText(this, "Configuração salva.", Toast.LENGTH_SHORT).show()
        testConnection()
    }

    private fun updatePermissionButton() {
        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        btnMicPermission.text = if (granted) {
            "Mic ✓"
        } else {
            "Liberar mic"
        }
    }

    private fun updateOverlayPermissionButton() {
        val granted = Settings.canDrawOverlays(this)
        btnOverlayPermission.text = if (granted) {
            "Ícone flutuante ✓"
        } else {
            "Liberar ícone flutuante (sobre outros apps)"
        }
    }

    private fun openOverlayPermissionSettings() {
        if (Settings.canDrawOverlays(this)) {
            Toast.makeText(this, "Ícone flutuante já liberado!", Toast.LENGTH_SHORT).show()
            return
        }
        val intent = Intent(
            Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
            Uri.parse("package:$packageName"),
        )
        runCatching {
            startActivity(intent)
        }.onFailure {
            startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION))
        }
    }

    private fun updatePendingRetryCard() {
        val meta = retryStore.metadata()
        visibleRetryId = meta?.requestId
        if (meta == null) {
            cardPendingRetry.visibility = View.GONE
            return
        }
        val secs = kotlin.math.round(meta.durationSeconds).toInt().coerceAtLeast(1)
        val count = retryStore.pendingCount()
        txtPendingRetryTitle.text = if (count > 1) "$count áudios pendentes • próximo ${secs}s" else "Áudio salvo para reenvio (${secs}s)"
        txtPendingRetryError.text = meta.errorMessage ?: "O áudio foi preservado após a falha."
        btnRetryApp.isEnabled = true
        btnRetryApp.text = "Reenviar transcrição"
        cardPendingRetry.visibility = View.VISIBLE
    }

    private fun retryPendingFromApp() {
        val config = store.load()
        if (config == null) {
            Toast.makeText(this, "Pareie com o Mac antes de reenviar.", Toast.LENGTH_SHORT).show()
            return
        }
        val reqId = visibleRetryId ?: return
        val owner = cloudAuthStore.localOwner
        btnRetryApp.isEnabled = false
        btnRetryApp.text = "Reenviando..."

        worker.execute {
            try {
                val pcmBytes = retryStore.load(reqId) ?: error("Não foi possível ler a gravação. Tente novamente.")
                val result = apiClient.transcribePcm16(
                    config = config,
                    pcmBytes = pcmBytes,
                    sourceApp = "Android",
                    requestId = reqId,
                    mode = "final",
                    deviceId = store.deviceId,
                    deviceName = store.deviceName,
                )
                val text = result.text.trim()
                synchronized(CloudAuthStore.localDataLock) {
                    check(cloudAuthStore.localOwner == owner) { "A conta mudou. O áudio continua salvo na conta anterior." }
                    if (text.isNotEmpty()) {
                        cloudSyncManager.recordLocalTranscription(
                            id = reqId,
                            text = text,
                            durationSeconds = result.durationSeconds,
                            processingMs = result.processingMs,
                            sourceApp = "Android",
                        )
                        store.lastText = text
                        store.lastLatencyMs = result.processingMs
                    }
                    retryStore.clear(reqId)
                }
                runOnUiThread {
                    if (cloudAuthStore.localOwner != owner) {
                        updatePendingRetryCard()
                        return@runOnUiThread
                    }
                    if (text.isNotEmpty()) {
                        if (cloudSyncManager.isAuthenticated) {
                            triggerCloudSync(userInitiated = false)
                        }
                        val clipboard = getSystemService(CLIPBOARD_SERVICE) as? ClipboardManager
                        clipboard?.setPrimaryClip(ClipData.newPlainText("zspeak", text))
                        Toast.makeText(this, "Transcrito (${result.processingMs} ms) e copiado!", Toast.LENGTH_LONG).show()
                    } else {
                        Toast.makeText(this, "Nenhuma fala detectada.", Toast.LENGTH_SHORT).show()
                    }
                    updatePendingRetryCard()
                }
            } catch (e: Exception) {
                val msg = e.message ?: "Erro ao reenviar"
                runCatching { retryStore.updateError(msg, reqId) }
                runOnUiThread {
                    updatePendingRetryCard()
                    Toast.makeText(this, msg, Toast.LENGTH_LONG).show()
                }
            }
        }
    }

    private fun testConnection() {
        val config = store.load()
        updateRouteBadge(config)
        if (config == null) {
            txtMacStatus.text = "Aguardando pareamento"
            txtMacStatus.setTextColor(Color.parseColor("#FBBF24"))
            txtMacDetail.text = "Escaneie o QR Code no Mac (Configurações → Dispositivos) ou cole o código zspeak://pair."
            return
        }

        txtMacStatus.text = "Conectando ao Mac..."
        txtMacStatus.setTextColor(Color.parseColor("#FBBF24"))
        txtMacDetail.text = config.audioDestination

        worker.execute {
            try {
                val ping = apiClient.ping(
                    config = config,
                    deviceId = store.deviceId,
                    deviceName = store.deviceName,
                )
                runOnUiThread {
                    if (ping.ok) {
                        txtMacStatus.text = "Mac conectado (${ping.modelName})"
                        txtMacStatus.setTextColor(
                            if (ping.modelReady) Color.parseColor("#4FD19E") else Color.parseColor("#FBBF24"),
                        )
                        txtMacDetail.text = if (ping.modelReady) {
                            "Pronto • zspeak ${ping.version}"
                        } else {
                            "Modelo ainda carregando no Mac..."
                        }
                        checkForUpdates(force = false)
                    } else {
                        txtMacStatus.text = "Resposta inesperada do Mac"
                        txtMacStatus.setTextColor(Color.parseColor("#FBBF24"))
                    }
                }
            } catch (e: Exception) {
                runOnUiThread {
                    txtMacStatus.text = "Mac desconectado"
                    txtMacStatus.setTextColor(Color.parseColor("#FBBF24"))
                    txtMacDetail.text = "Confira o endereço do servidor e sua conexão com a rede."
                }
            }
        }
    }

    private fun currentVersionInfo(): Pair<String, Int> {
        return runCatching {
            val info = packageManager.getPackageInfo(packageName, 0)
            val name = info.versionName ?: "1.0.115"
            val code = PackageInfoCompat.getLongVersionCode(info).toInt()
            name to code
        }.getOrDefault("1.0.115" to 215)
    }

    private fun checkForUpdates(force: Boolean) {
        val config = store.load()
        if (config == null && !cloudSyncManager.isAuthenticated) return
        if (isCheckingUpdate || isDownloadingUpdate) return
        val elapsed = SystemClock.elapsedRealtime()
        if (!force && elapsed - lastUpdateCheckElapsedMs < 60_000L) return

        isCheckingUpdate = true
        lastUpdateCheckElapsedMs = elapsed
        val (currentVersion, currentCode) = currentVersionInfo()

        worker.execute {
            try {
                val release = cloudSyncManager.fetchLatestOtaWithFallback(
                    pairingConfig = config,
                    deviceId = store.deviceId,
                    deviceName = store.deviceName,
                )
                val androidInfo = release?.android
                val hasNewer = androidInfo != null && OtaVersionComparator.isNewer(
                    remoteVersion = androidInfo.version,
                    remoteBuild = androidInfo.versionCode,
                    currentVersion = currentVersion,
                    currentBuild = currentCode,
                )
                runOnUiThread {
                    isCheckingUpdate = false
                    availableUpdate = if (hasNewer) release else null
                    updateOtaCard()
                }
            } catch (_: Exception) {
                runOnUiThread {
                    isCheckingUpdate = false
                }
            }
        }
    }

    private fun updateOtaCard() {
        val update = availableUpdate
        val androidInfo = update?.android
        if (update == null || androidInfo == null) {
            cardOtaUpdate.visibility = View.GONE
            return
        }
        txtOtaTitle.text = "Nova versão v${androidInfo.version} disponível"
        txtOtaNotes.text = update.notes?.takeIf { it.isNotBlank() }
            ?: "Toque abaixo para baixar e instalar."
        if (!isDownloadingUpdate) {
            progressOta.visibility = View.GONE
            txtOtaProgress.visibility = View.GONE
            btnInstallOta.isEnabled = true
            btnInstallOta.text = "Atualizar para v${androidInfo.version}"
        }
        cardOtaUpdate.visibility = View.VISIBLE
    }

    private fun onInstallOtaClicked() {
        val androidInfo = availableUpdate?.android ?: return
        if (isDownloadingUpdate) return

        val expectedSha256 = OtaSha256.normalizeOrNull(androidInfo.sha256)
        if (expectedSha256 == null) {
            Toast.makeText(
                this,
                "Atualização OTA bloqueada: SHA-256 ausente ou inválido.",
                Toast.LENGTH_LONG,
            ).show()
            return
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
            Toast.makeText(
                this,
                "Autorize a instalação de atualizações pelo zspeak e toque em Atualizar agora novamente.",
                Toast.LENGTH_LONG,
            ).show()
            val intent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName"),
            )
            startActivity(intent)
            return
        }

        isDownloadingUpdate = true
        btnInstallOta.isEnabled = false
        btnInstallOta.text = "Baixando..."
        progressOta.progress = 0
        progressOta.visibility = View.VISIBLE
        txtOtaProgress.text = "Iniciando download da v${androidInfo.version}..."
        txtOtaProgress.visibility = View.VISIBLE
        store.markPendingOtaInstall(androidInfo.version, androidInfo.versionCode)
        val targetFile = File(cacheDir, "ota/zspeak-update.apk")

        worker.execute {
            try {
                val apkFile = apiClient.downloadApkAndVerifySha256(
                    apkUrl = androidInfo.apkUrl,
                    destinationFile = targetFile,
                    expectedSha256 = expectedSha256,
                ) { _, _, percent ->
                    runOnUiThread {
                        progressOta.progress = percent
                        txtOtaProgress.text = "Baixando v${androidInfo.version}… ${percent}%"
                    }
                }
                val apkUri = FileProvider.getUriForFile(
                    this,
                    "$packageName.fileprovider",
                    apkFile,
                )
                runOnUiThread {
                    isDownloadingUpdate = false
                    progressOta.progress = 100
                    txtOtaProgress.text = "Download concluído — abrindo instalador do Android…"
                    btnInstallOta.isEnabled = true
                    btnInstallOta.text = "Atualizar para v${androidInfo.version}"
                    val installIntent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(apkUri, "application/vnd.android.package-archive")
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    startActivity(installIntent)
                }
            } catch (e: Exception) {
                store.clearPendingOtaInstall()
                runOnUiThread {
                    isDownloadingUpdate = false
                    progressOta.visibility = View.GONE
                    txtOtaProgress.visibility = View.GONE
                    btnInstallOta.isEnabled = true
                    btnInstallOta.text = "Atualizar para v${androidInfo.version}"
                    Toast.makeText(
                        this,
                        e.message ?: "Erro ao baixar atualização.",
                        Toast.LENGTH_LONG,
                    ).show()
                }
            }
        }
    }
}
