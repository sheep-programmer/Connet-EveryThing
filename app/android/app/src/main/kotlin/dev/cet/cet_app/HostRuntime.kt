package dev.cet.cet_app

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/** Pure state policy, shared by the Android facade and the JVM regressions. */
internal data class HostLifecycleState(
    val state: String = "stopped",
    val errorCode: String? = null,
    val errorMessage: String? = null,
) {
    fun canStart(foreground: Boolean, notifications: Boolean): Boolean =
        (state == "stopped" || state == "failed") && foreground && notifications
    val canStop: Boolean get() = state == "running" || state == "starting" || state == "failed"
    fun starting() = HostLifecycleState("starting")
    fun afterStop() = HostLifecycleState()
    // Startup failure calls stopSelf(), so onDestroy must retain the diagnostic
    // long enough for the UI to poll it. Explicit stop/retry clears the failure.
    fun afterDestroyed() = if (state == "failed") this else HostLifecycleState()
}

/**
 * Process-local lifecycle state for the foreground service.
 *
 * This is deliberately separate from the future Rust/QUIC engine. The
 * service can own the process lifecycle while the engine hook remains
 * explicitly unsupported until the native Rust entry point is linked.
 */
internal object HostRuntime {
    private const val FOREGROUND_SERVICE_PERMISSION =
        Manifest.permission.FOREGROUND_SERVICE
    private const val PREFERENCES = "cet_host"
    private const val CONFIG_KEY = "mesh_config"

    @Volatile
    private var lifecycle = HostLifecycleState()

    fun start(
        context: Context,
        options: Map<String, Any?> = emptyMap(),
    ): Map<String, Any?> {
        synchronized(this) {
            val beforeStart = status(context)
            if (beforeStart["canStart"] != true) return beforeStart

            lifecycle = lifecycle.starting()
            val config = hostConfig(context, options)
            val saved = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                .edit()
                .putString(CONFIG_KEY, config.toString())
                .commit()
            if (!saved) {
                markFailed("host_config_not_saved", "无法保存宿主配置")
                return status(context)
            }
            try {
                RustQuicHostService.start(context)
            } catch (error: SecurityException) {
                markFailed(
                    "foreground_service_not_authorized",
                    error.message ?: "前台服务权限未授权",
                )
            } catch (error: RuntimeException) {
                markFailed("foreground_service_start_failed", error.message ?: "前台服务启动失败")
            }
            return status(context)
        }
    }

    fun stop(context: Context): Map<String, Any?> {
        synchronized(this) {
            val current = lifecycle
            if (current.canStop) {
                lifecycle = current.copy(state = "stopping")
                context.stopService(RustQuicHostService.intent(context))
            }
            lifecycle = current.afterStop()
            return status(context)
        }
    }

    fun status(context: Context): Map<String, Any?> {
        val current = lifecycle
        val state = current.state
        val errorCode = current.errorCode
        val errorMessage = current.errorMessage
        val foregroundAuthorized = foregroundServiceAuthorized(context)
        val notificationsAuthorized = notificationsAuthorized(context)
        val mesh = runCatching { MobileMeshBridge.status() }.getOrNull()
        val meshState = mesh?.optString("state", "stopped") ?: "unavailable"
        val meshAuthorized = meshState == "running"
        val meshError = if (mesh?.optBoolean("ok") == true) null else
            mesh?.optJSONObject("error")?.optString("message")
        val lifecycleBlocked = state == "stopped" &&
            (!foregroundAuthorized || !notificationsAuthorized)
        val visibleState = if (lifecycleBlocked) "blocked" else state
        val visibleErrorCode = when {
            errorCode != null -> errorCode
            !foregroundAuthorized -> "foreground_service_not_authorized"
            !notificationsAuthorized -> "notification_permission_required"
            meshState == "failed" -> "rust_quic_host_failed"
            else -> null
        }
        val visibleMessage = when {
            errorMessage != null -> errorMessage
            !foregroundAuthorized -> "前台服务权限不可用，拒绝启动宿主"
            !notificationsAuthorized -> "通知权限或通知开关不可用，拒绝启动前台宿主"
            meshState == "failed" -> meshError ?: "Rust/QUIC 宿主已退出"
            else -> null
        }

        return mapOf(
            "platform" to "android",
            "state" to visibleState,
            "supported" to true,
            "canStart" to current.copy(state = visibleState).canStart(
                foregroundAuthorized, notificationsAuthorized,
            ),
            "canStop" to current.copy(state = visibleState).canStop,
            "capabilities" to mapOf(
                "foregroundService" to capability(
                    supported = true,
                    authorized = foregroundAuthorized,
                    reasonCode = if (foregroundAuthorized) null
                    else "foreground_service_not_authorized",
                    message = if (foregroundAuthorized) null
                    else "缺少 FOREGROUND_SERVICE 授权",
                ),
                "notifications" to capability(
                    supported = true,
                    authorized = notificationsAuthorized,
                    reasonCode = if (notificationsAuthorized) null
                    else "notification_permission_required",
                    message = if (notificationsAuthorized) null
                    else "Android 通知权限或通知开关不可用",
                ),
                "rustQuicHost" to capability(
                    supported = true,
                    authorized = meshAuthorized,
                    reasonCode = when {
                        meshAuthorized -> null
                        meshState == "failed" -> "rust_quic_host_failed"
                        else -> "rust_quic_host_not_started"
                    },
                    message = when {
                        meshAuthorized -> "Rust/QUIC 节点已在前台服务中运行"
                        meshState == "failed" -> meshError ?: "Rust/QUIC 宿主已退出"
                        else -> "Rust/QUIC 宿主尚未启动"
                    },
                ),
                "networkBinding" to capability(
                    supported = false,
                    authorized = false,
                    reasonCode = "network_binding_placeholder",
                    message = "网络绑定接口保留为占位，未授权或未实现时拒绝调用",
                ),
            ),
            "errorCode" to visibleErrorCode,
            "message" to visibleMessage,
            "constraints" to listOf(
                "start_requires_foreground_service_permission",
                "start_requires_notification_permission",
                "rust_quic_host_runs_in_foreground_service",
                "network_binding_not_implemented",
            ),
            "details" to mapOf(
                "serviceClass" to RustQuicHostService::class.java.name,
                "restartPolicy" to "not_sticky",
                "meshState" to meshState,
                "peerId" to (mesh?.optString("peer_id") ?: ""),
                "address" to (mesh?.optJSONObject("address")?.toString() ?: ""),
            ),
        )
    }

    /**
     * Android 13+ will not run a visible foreground service without the
     * notification permission, and nothing else in the app asks for it. This shows
     * the system prompt (the answer arrives later; the UI polls [status]). When
     * the user has already declined twice, or notifications are switched off for
     * the app, the prompt cannot appear and the status says so.
     */
    fun requestPermissions(context: Context, activity: Activity?): Map<String, Any?> {
        if (Build.VERSION.SDK_INT >= 33 && activity != null &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            activity.requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQUEST_NOTIFICATIONS,
            )
        }
        return status(context)
    }

    private const val REQUEST_NOTIFICATIONS = 4711

    fun bindNetwork(context: Context): Map<String, Any?> {
        // Do not call ConnectivityManager.bindProcessToNetwork here. The
        // binding policy and user authorization are not implemented yet.
        val current = status(context).toMutableMap()
        current["errorCode"] = "network_binding_placeholder"
        current["message"] = "Android 网络绑定尚未实现，已 fail-closed"
        val capabilities = (current["capabilities"] as? Map<*, *>)
            ?.entries
            ?.associate { it.key.toString() to it.value }
            ?.toMutableMap()
            ?: mutableMapOf()
        capabilities["networkBinding"] = capability(
            supported = false,
            authorized = false,
            reasonCode = "network_binding_placeholder",
            message = "网络绑定尚未实现，拒绝调用",
        )
        current["capabilities"] = capabilities
        current["state"] = "unsupported"
        current["supported"] = false
        current["canStart"] = false
        current["canStop"] = false
        return current
    }

    fun meshConfig(context: Context): String {
        val stored = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            .getString(CONFIG_KEY, null)
        if (stored != null) return stored
        return hostConfig(context, emptyMap()).toString()
    }

    private fun hostConfig(
        context: Context,
        options: Map<String, Any?>,
    ): JSONObject {
        val configured = options["dataDir"] as? String
            ?: options["data_dir"] as? String
        val dataDir = configured?.takeIf { it.isNotBlank() }
            ?: File(context.filesDir, "cet/core").absolutePath
        val allowPeers = (options["allowPeers"] as? List<*>)
            ?.mapNotNull { it as? String }
            ?: emptyList()
        return JSONObject()
            .put("data_dir", dataDir)
            .put("allow_peers", JSONArray(allowPeers))
            .apply {
                val relay = options["relay"] as? String
                if (!relay.isNullOrBlank()) put("relay", relay)
            }
    }

    fun permissionsAuthorized(context: Context): Boolean =
        foregroundServiceAuthorized(context) && notificationsAuthorized(context)

    fun markRunning() {
        lifecycle = HostLifecycleState("running")
    }

    fun markStopped() {
        lifecycle = HostLifecycleState()
    }

    fun markDestroyed() {
        lifecycle = lifecycle.afterDestroyed()
    }

    fun markFailed(code: String, message: String) {
        lifecycle = HostLifecycleState("failed", code, message)
    }

    private fun foregroundServiceAuthorized(context: Context): Boolean =
        context.checkSelfPermission(FOREGROUND_SERVICE_PERMISSION) ==
            PackageManager.PERMISSION_GRANTED

    private fun notificationsAuthorized(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as?
            NotificationManager ?: return false
        return Build.VERSION.SDK_INT < 24 || manager.areNotificationsEnabled()
    }

    private fun capability(
        supported: Boolean,
        authorized: Boolean,
        reasonCode: String?,
        message: String?,
    ): Map<String, Any?> = mapOf(
        "supported" to supported,
        "authorized" to authorized,
        "reasonCode" to reasonCode,
        "message" to message,
    )
}
