package dev.cet.cet_app

import android.app.Activity
import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** MethodChannel boundary shared with lib/platform/platform_host.dart. */
internal class HostMethodChannel(
    context: Context,
    messenger: BinaryMessenger,
    private val activity: Activity? = null,
) {
    private val applicationContext = context.applicationContext

    init {
        MethodChannel(messenger, CHANNEL_NAME).setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "remoteAccessStatus" -> result.success(RemoteAccessBridge.statusMap())
            "disableRemoteControl" -> {
                RemoteAccessibilityService.active?.disableSelf()
                result.success(null)
            }
            "requestScreenCapture" -> {
                val screen = activity as? MainActivity
                if (screen == null) result.error("activity_required", "请从手机界面启动屏幕共享", null)
                else screen.requestCapture(result)
            }
            "openAccessibility" -> {
                val screen = activity as? MainActivity
                if (screen == null) result.error("activity_required", "请从手机界面打开系统授权", null)
                else { screen.openRemoteAccessibility(); result.success(null) }
            }
            "stopScreenCapture" -> {
                RemoteCaptureService.stop(applicationContext)
                result.success(null)
            }
            "applicationFilesDirectory" -> result.success(applicationContext.filesDir.absolutePath)
            "applicationUid" -> result.success(android.os.Process.myUid())
            "start" -> {
                val options = (call.arguments as? Map<*, *>)
                    ?.entries
                    ?.associate { it.key.toString() to it.value }
                    ?: emptyMap<String, Any?>()
                result.success(HostRuntime.start(applicationContext, options))
            }
            "stop" -> result.success(HostRuntime.stop(applicationContext))
            "status" -> result.success(HostRuntime.status(applicationContext))
            "bindNetwork" -> result.success(HostRuntime.bindNetwork(applicationContext))
            "requestPermissions" -> result.success(
                HostRuntime.requestPermissions(applicationContext, activity),
            )
            else -> result.notImplemented()
        }
    }

    companion object {
        const val CHANNEL_NAME = "dev.cet.cet_app/host"
    }
}
