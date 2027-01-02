package com.teskann.quax

import android.app.ActivityManager
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaCodecList
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import android.widget.Toast
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val CHANNEL = "browser_resolver"
    private val SYNC_SERVICE_CHANNEL = "com.ascrovo.quax/sync_service"
    private val sharedLinkRegex = Regex(
        "https?://(?:[\\w-]+\\.)*(?:x\\.com|twitter\\.com|t\\.co|fxtwitter\\.com|vxtwitter\\.com|fixupx\\.com)(?:[/?#]\\S*)?"
    )

    override fun onCreate(savedInstanceState: Bundle?) {
        intent = sharedLinkAsViewIntent(intent)
        super.onCreate(savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(sharedLinkAsViewIntent(intent))
    }

    private fun sharedLinkAsViewIntent(intent: Intent): Intent {
        if (intent.action != Intent.ACTION_SEND) return intent
        val link = intent.getStringExtra(Intent.EXTRA_TEXT)
            ?.let { sharedLinkRegex.find(it)?.value }
            ?: return intent
        return Intent(Intent.ACTION_VIEW, android.net.Uri.parse(link))
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        flutterEngine.plugins.add(WebViewUserAgentMetadata())

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "scanMediaFile") {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        MediaScannerConnection.scanFile(context, arrayOf(path), null) { _, _ ->
                            result.success(null)
                        }
                    } else {
                        result.error("INVALID_ARGUMENT", "Path is null", null)
                    }
                } else if (call.method == "getDefaultBrowser") {
                    val intent = Intent(Intent.ACTION_VIEW).apply {
                        data = android.net.Uri.parse("https://")
                    }
                    val resolveInfo = packageManager.resolveActivity(
                        intent,
                        PackageManager.MATCH_DEFAULT_ONLY
                    )
                    if (resolveInfo != null) {
                        result.success(resolveInfo.activityInfo.packageName)
                    } else {
                        result.success(null)
                    }
                } else if (call.method == "enableWebViewPopups") {
                    WebViewPopups.install(this)
                    result.success(null)
                } else if (call.method == "showToast") {
                    Toast.makeText(this, call.arguments as String, Toast.LENGTH_LONG).show()
                    result.success(null)
                } else if (call.method == "getSdkInt") {
                    result.success(Build.VERSION.SDK_INT)
                } else if (call.method == "getVideoHardware") {
                    val activityManager = getSystemService(ACTIVITY_SERVICE) as ActivityManager
                    result.success(mapOf(
                        "heapLimitMb" to activityManager.memoryClass,
                        "maxHardwareDecoders" to maxHardwareDecoders("video/avc"),
                    ))
                }
            }

        val syncChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SYNC_SERVICE_CHANNEL)
        SyncForegroundService.onNetworkAvailableListener = {
            runOnUiThread {
                try {
                    syncChannel.invokeMethod("onNetworkAvailable", null)
                } catch (error: Exception) {
                    Log.w("MainActivity", "Failed to deliver onNetworkAvailable", error)
                }
            }
        }
        syncChannel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "startService" -> {
                        val title = call.argument<String>("title")
                        val text = call.argument<String>("text")
                        val autoStart = call.argument<Boolean>("autoStart") ?: true
                        val intent = Intent(this, SyncForegroundService::class.java).apply {
                            action = SyncForegroundService.ACTION_START
                            putExtra(SyncForegroundService.EXTRA_TITLE, title)
                            putExtra(SyncForegroundService.EXTRA_TEXT, text)
                            putExtra(SyncForegroundService.EXTRA_AUTO_START, autoStart)
                        }
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                startForegroundService(intent)
                            } else {
                                startService(intent)
                            }
                            result.success(true)
                        } catch (error: Exception) {
                            Log.e("MainActivity", "Failed to start SyncForegroundService", error)
                            result.error("START_SERVICE_FAILED", error.message, null)
                        }
                    }

                    "stopService" -> {
                        val intent = Intent(this, SyncForegroundService::class.java).apply {
                            action = SyncForegroundService.ACTION_STOP
                        }
                        try {
                            startService(intent)
                        } catch (error: Exception) {
                            Log.w("MainActivity", "Failed to stop SyncForegroundService", error)
                        }
                        result.success(null)
                    }

                    "updateNotification" -> {
                        if (SyncForegroundService.isRunning) {
                            val intent = Intent(this, SyncForegroundService::class.java).apply {
                                action = SyncForegroundService.ACTION_UPDATE_NOTIFICATION
                                putExtra(SyncForegroundService.EXTRA_TITLE, call.argument<String>("title"))
                                putExtra(SyncForegroundService.EXTRA_TEXT, call.argument<String>("text"))
                            }
                            try {
                                startService(intent)
                            } catch (error: Exception) {
                                Log.w("MainActivity", "Failed to update sync notification", error)
                            }
                        }
                        result.success(null)
                    }

                    "acquireWakeLock" -> {
                        if (SyncForegroundService.isRunning) {
                            val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong()) ?: 300_000L
                            val intent = Intent(this, SyncForegroundService::class.java).apply {
                                action = SyncForegroundService.ACTION_ACQUIRE_WAKE_LOCK
                                putExtra(SyncForegroundService.EXTRA_TIMEOUT_MS, timeoutMs)
                            }
                            try {
                                startService(intent)
                            } catch (error: Exception) {
                                Log.w("MainActivity", "Failed to acquire collect WakeLock", error)
                            }
                        }
                        result.success(null)
                    }

                    "releaseWakeLock" -> {
                        if (SyncForegroundService.isRunning) {
                            val intent = Intent(this, SyncForegroundService::class.java).apply {
                                action = SyncForegroundService.ACTION_RELEASE_WAKE_LOCK
                            }
                            try {
                                startService(intent)
                            } catch (error: Exception) {
                                Log.w("MainActivity", "Failed to release collect WakeLock", error)
                            }
                        }
                        result.success(null)
                    }

                    "isIgnoringBatteryOptimizations" -> {
                        val ignoring = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            val pm = getSystemService(POWER_SERVICE) as PowerManager
                            pm.isIgnoringBatteryOptimizations(packageName)
                        } else {
                            true
                        }
                        result.success(ignoring)
                    }

                    "requestIgnoreBatteryOptimizations" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                                data = Uri.parse("package:$packageName")
                            }
                            startActivity(intent)
                        }
                        result.success(null)
                    }

                    "isServiceRunning" -> result.success(SyncForegroundService.isRunning)

                    "setAutoStart" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        SyncForegroundService.saveAutoStart(this, enabled)
                        result.success(null)
                    }

                    else -> result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        SyncForegroundService.onNetworkAvailableListener = null
        super.onDestroy()
    }

    private fun maxHardwareDecoders(mime: String): Int =
        MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
            .filter { !it.isEncoder && it.supportedTypes.any { type -> type.equals(mime, ignoreCase = true) } }
            .filter { Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || it.isHardwareAccelerated }
            .maxOfOrNull { it.getCapabilitiesForType(mime).maxSupportedInstances } ?: 0
}
