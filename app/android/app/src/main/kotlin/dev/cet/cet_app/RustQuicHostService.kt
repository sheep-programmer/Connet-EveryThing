package dev.cet.cet_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder

/**
 * Android lifecycle shell for the future Rust/QUIC host.
 *
 * The service owns the foreground notification and process lifetime. It does
 * not claim that a Rust engine is running until the native hook is linked.
 */
class RustQuicHostService : Service() {
    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }

        // 系统要求 startForegroundService() 之后必须尽快调用 startForeground()，
        // 否则会抛 ForegroundServiceDidNotStartInTimeException 并把进程判为崩溃。
        // 所以**先**进前台，再做权限判断：拒绝启动时也要先满足这条约束。
        try {
            startForeground(NOTIFICATION_ID, buildNotification())
        } catch (error: RuntimeException) {
            HostRuntime.markFailed(
                "foreground_service_start_failed",
                error.message ?: "前台通知启动失败",
            )
            stopSelf()
            return START_NOT_STICKY
        }

        if (!HostRuntime.permissionsAuthorized(this)) {
            HostRuntime.markFailed(
                "foreground_service_not_authorized",
                "前台服务或通知能力未授权，拒绝启动宿主",
            )
            stopSelf()
            return START_NOT_STICKY
        }

        try {
            val mesh = try {
                MobileMeshBridge.start(
                    org.json.JSONObject(HostRuntime.meshConfig(this)),
                )
            } catch (error: Throwable) {
                HostRuntime.markFailed(
                    "rust_quic_host_start_failed",
                    error.message ?: "Rust/QUIC 原生宿主启动失败",
                )
                stopSelf()
                return START_NOT_STICKY
            }
            if (!mesh.optBoolean("ok") || mesh.optString("state") != "running") {
                val message = mesh.optJSONObject("error")
                    ?.optString("message")
                    ?: "Rust/QUIC 宿主未进入运行状态"
                HostRuntime.markFailed("rust_quic_host_start_failed", message)
                stopSelf()
                return START_NOT_STICKY
            }
            HostRuntime.markRunning()
        } catch (error: SecurityException) {
            HostRuntime.markFailed(
                "foreground_service_not_authorized",
                error.message ?: "前台服务启动未获授权",
            )
            stopSelf()
        } catch (error: RuntimeException) {
            HostRuntime.markFailed(
                "foreground_service_start_failed",
                error.message ?: "前台通知启动失败",
            )
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        runCatching { MobileMeshBridge.stop() }
        stopForeground(true)
        HostRuntime.markDestroyed()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun buildNotification(): Notification {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
        val contentIntent = launchIntent?.let {
            PendingIntent.getActivity(
                this,
                0,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or pendingIntentImmutableFlag(),
            )
        }
        val stopIntent = PendingIntent.getService(
            this,
            1,
            intent(this).setAction(ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or pendingIntentImmutableFlag(),
        )
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            Notification.Builder(this)
        }
        return builder
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentTitle("CET 宿主")
            .setContentText("Rust/QUIC 宿主生命周期服务运行中")
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setContentIntent(contentIntent)
            .addAction(
                Notification.Action.Builder(
                    null,
                    "停止",
                    stopIntent,
                ).build(),
            )
            .build()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < 26) return
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                "CET 宿主",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "CET Rust/QUIC 宿主前台服务状态"
                setShowBadge(false)
            },
        )
    }

    private fun pendingIntentImmutableFlag(): Int =
        if (Build.VERSION.SDK_INT >= 23) PendingIntent.FLAG_IMMUTABLE else 0

    companion object {
        private const val CHANNEL_ID = "cet_host"
        private const val NOTIFICATION_ID = 4701
        private const val ACTION_START = "dev.cet.cet_app.action.START_HOST"
        private const val ACTION_STOP = "dev.cet.cet_app.action.STOP_HOST"

        fun intent(context: Context): Intent =
            Intent(context, RustQuicHostService::class.java)
                .setAction(ACTION_START)

        fun start(context: Context) {
            val serviceIntent = intent(context)
            if (Build.VERSION.SDK_INT >= 26) {
                context.startForegroundService(serviceIntent)
            } else {
                context.startService(serviceIntent)
            }
        }
    }
}
