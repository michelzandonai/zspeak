package com.zspeak.android

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * Serviço em primeiro plano (`microphone`) que mantém a captura de áudio viva no Android 11–14
 * quando o usuário minimiza o teclado para continuar mexendo em outros aplicativos.
 */
class RecordingKeepAliveService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val startedAtMs = intent?.getLongExtra(EXTRA_STARTED_AT_EPOCH_MS, System.currentTimeMillis())
            ?: System.currentTimeMillis()
        ensureChannel()
        val notification = buildNotification(startedAtMs)
        val foregroundType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        } else {
            0
        }
        runCatching {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, foregroundType)
        }.onFailure {
            stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Gravação ativa do teclado",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Mantém o microfone gravando enquanto o teclado zspeak estiver minimizado."
            setShowBadge(false)
            setSound(null, null)
            enableVibration(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(startedAtMs: Long): Notification {
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_mic)
            .setContentTitle("zspeak gravando")
            .setContentText("Toque em um campo de texto para abrir o teclado e parar")
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setWhen(startedAtMs)
            .setUsesChronometer(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    companion object {
        private const val CHANNEL_ID = "zspeak_recording"
        private const val NOTIFICATION_ID = 4873
        private const val EXTRA_STARTED_AT_EPOCH_MS = "started_at_epoch_ms"

        fun start(context: Context, startedAtEpochMs: Long) {
            val intent = Intent(context, RecordingKeepAliveService::class.java).apply {
                putExtra(EXTRA_STARTED_AT_EPOCH_MS, startedAtEpochMs)
            }
            runCatching {
                ContextCompat.startForegroundService(context, intent)
            }
        }

        fun stop(context: Context) {
            runCatching {
                context.stopService(Intent(context, RecordingKeepAliveService::class.java))
            }
        }
    }
}
