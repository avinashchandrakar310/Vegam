package com.example.fast_copy_app

import android.app.*
import android.content.*
import android.net.wifi.WifiManager
import android.os.*
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "vegam/native").setMethodCallHandler { call, res ->
            when (call.method) {
                "getDeviceName" -> {
                    val userName = Settings.Global.getString(contentResolver, "device_name")
                    val model = "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}"
                    res.success(if (!userName.isNullOrBlank()) userName else model)
                }
                "startKeepAlive" -> {
                    startForegroundService(Intent(this, TransferService::class.java))
                    res.success(true)
                }
                "stopKeepAlive" -> {
                    stopService(Intent(this, TransferService::class.java))
                    res.success(true)
                }
                else -> res.notImplemented()
            }
        }
    }
}

class TransferService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val chId = "vegam_tx"
        if (Build.VERSION.SDK_INT >= 26) {
            val ch = NotificationChannel(chId, "Vegam Transfer", NotificationManager.IMPORTANCE_LOW)
            getSystemService(NotificationManager::class.java)?.createNotificationChannel(ch)
        }
        val notif = Notification.Builder(this, chId)
            .setContentTitle("Vegam High-Speed Transfer")
            .setContentText("Keeping transfer active in background...")
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .build()
        startForeground(101, notif)
        wakeLock = (getSystemService(POWER_SERVICE) as PowerManager).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "vegam:tx").apply { acquire(3600_000L) }
        wifiLock = (applicationContext.getSystemService(WIFI_SERVICE) as WifiManager).createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "vegam:wifi").apply { acquire() }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        wakeLock?.release()
        wifiLock?.release()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
