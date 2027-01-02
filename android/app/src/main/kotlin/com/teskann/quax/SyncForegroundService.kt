package com.teskann.quax

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat

class SyncForegroundService : Service() {
    private var wifiLock: WifiManager.WifiLock? = null
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                saveAutoStart(this, false)
                releaseLocks()
                isRunning = false
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    stopForeground(STOP_FOREGROUND_REMOVE)
                } else {
                    @Suppress("DEPRECATION")
                    stopForeground(true)
                }
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_UPDATE_NOTIFICATION -> {
                val title = intent.getStringExtra(EXTRA_TITLE) ?: DEFAULT_TITLE
                val text = intent.getStringExtra(EXTRA_TEXT) ?: DEFAULT_TEXT
                updateNotification(title, text)
                return START_STICKY
            }

            ACTION_ACQUIRE_WAKE_LOCK -> {
                val timeoutMs = intent.getLongExtra(EXTRA_TIMEOUT_MS, DEFAULT_WAKE_LOCK_TIMEOUT_MS)
                    .coerceIn(1_000L, MAX_WAKE_LOCK_TIMEOUT_MS)
                acquireTimedWakeLock(timeoutMs)
                return START_STICKY
            }

            ACTION_RELEASE_WAKE_LOCK -> {
                releaseWakeLock()
                return START_STICKY
            }

            else -> {
                val title = intent?.getStringExtra(EXTRA_TITLE) ?: DEFAULT_TITLE
                val text = intent?.getStringExtra(EXTRA_TEXT) ?: DEFAULT_TEXT
                if (intent?.hasExtra(EXTRA_AUTO_START) == true) {
                    saveAutoStart(this, intent.getBooleanExtra(EXTRA_AUTO_START, true))
                }
                ensureChannel()
                val notification = buildNotification(title, text)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    startForeground(
                        NOTIFICATION_ID,
                        notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
                    )
                } else {
                    startForeground(NOTIFICATION_ID, notification)
                }
                acquireWifiLock()
                isRunning = true
                return START_STICKY
            }
        }
    }

    override fun onDestroy() {
        releaseLocks()
        isRunning = false
        super.onDestroy()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "QuaX Sync Collector",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Keeps the local feed collector and sync server alive."
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(title: String, text: String): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pendingIntent = PendingIntent.getActivity(this, 0, launchIntent, pendingFlags)

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_logo)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .build()
    }

    private fun updateNotification(title: String, text: String) {
        ensureChannel()
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        manager.notify(NOTIFICATION_ID, buildNotification(title, text))
    }

    private fun acquireWifiLock() {
        if (wifiLock?.isHeld == true) return
        val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        } else {
            @Suppress("DEPRECATION")
            WifiManager.WIFI_MODE_FULL_HIGH_PERF
        }
        wifiLock = wifiManager.createWifiLock(mode, "quax:sync_wifi").apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    private fun acquireTimedWakeLock(timeoutMs: Long) {
        val powerManager = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
        val lock = wakeLock ?: powerManager.newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK,
            "quax:sync_collect",
        ).apply {
            setReferenceCounted(false)
            wakeLock = this
        }
        lock.acquire(timeoutMs)
    }

    private fun releaseWakeLock() {
        wakeLock?.let {
            if (it.isHeld) it.release()
        }
    }

    private fun releaseLocks() {
        releaseWakeLock()
        wifiLock?.let {
            if (it.isHeld) it.release()
        }
        wifiLock = null
    }

    companion object {
        const val ACTION_START = "com.ascrovo.quax.sync.START"
        const val ACTION_STOP = "com.ascrovo.quax.sync.STOP"
        const val ACTION_UPDATE_NOTIFICATION = "com.ascrovo.quax.sync.UPDATE_NOTIFICATION"
        const val ACTION_ACQUIRE_WAKE_LOCK = "com.ascrovo.quax.sync.ACQUIRE_WAKE_LOCK"
        const val ACTION_RELEASE_WAKE_LOCK = "com.ascrovo.quax.sync.RELEASE_WAKE_LOCK"

        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        const val EXTRA_AUTO_START = "autoStart"
        const val EXTRA_TIMEOUT_MS = "timeoutMs"

        private const val CHANNEL_ID = "quax_sync_collector"
        private const val NOTIFICATION_ID = 4765
        private const val DEFAULT_TITLE = "QuaX Mod Sync Server"
        private const val DEFAULT_TEXT = "Collector running"
        private const val DEFAULT_WAKE_LOCK_TIMEOUT_MS = 5 * 60 * 1000L
        private const val MAX_WAKE_LOCK_TIMEOUT_MS = 10 * 60 * 1000L

        private const val PREFS_NAME = "quax_sync_service"
        private const val PREF_AUTO_START = "auto_start"

        @Volatile
        var isRunning: Boolean = false
            private set

        fun isAutoStartEnabled(context: Context): Boolean =
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getBoolean(PREF_AUTO_START, false)

        fun saveAutoStart(context: Context, enabled: Boolean) {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(PREF_AUTO_START, enabled)
                .apply()
        }
    }
}
