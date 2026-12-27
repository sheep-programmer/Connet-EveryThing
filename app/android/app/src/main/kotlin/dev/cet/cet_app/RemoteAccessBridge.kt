package dev.cet.cet_app

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.SystemClock
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicLong

/** Bounded JNI calls. No Activity or projection intent is retained here. */
internal object RemoteAccessBridge {
    private lateinit var context: Context
    private val screenEpoch = AtomicLong(0)
    private val inputEpoch = AtomicLong(0)
    fun screenAuthorizationChanged() { screenEpoch.incrementAndGet() }
    fun inputAuthorizationChanged() { inputEpoch.incrementAndGet() }
    fun install(value: Context) {
        context = value.applicationContext
        MobileMeshBridge.installRemote(this)
    }
    fun statusMap(): Map<String, Any?> = mapOf(
        "screen" to (RemoteCaptureService.active != null),
        "audio" to (Build.VERSION.SDK_INT >= 29 && RemoteCaptureService.active != null &&
            context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED),
        "input" to (RemoteAccessibilityService.active != null),
        "message" to RemoteCaptureService.lastError,
        "screen_epoch" to screenEpoch.get(),
        "input_epoch" to inputEpoch.get(),
    )
    // Kept by a JNI GlobalRef; names are part of the native platform contract.
    fun support(): String = JSONObject(statusMap()).toString()
    fun frame(maxBytes: Int): String = reply {
        check(RemoteCaptureService.active != null) { "请在手机上授权屏幕共享" }
        val deadline = SystemClock.elapsedRealtime() + 2500
        var image = RemoteCaptureService.latest
        while (image == null && SystemClock.elapsedRealtime() < deadline && RemoteCaptureService.active != null) {
            Thread.sleep(25); image = RemoteCaptureService.latest
        }
        val frame = image ?: error("尚未收到屏幕画面")
        check(SystemClock.elapsedRealtime() - frame.capturedAt <= 4000) { "屏幕采集已停滞，请重新授权" }
        check(frame.bytes.size <= maxBytes) { "画面超出请求大小限制" }
        JSONObject().put("width", frame.width).put("height", frame.height)
            .put("mime_type", "image/jpeg").put("image_base64", Base64.encodeToString(frame.bytes, Base64.NO_WRAP))
    }
    fun audio(seconds: Int): String = reply {
        val pcm = (RemoteCaptureService.active ?: error("屏幕共享已停止")).captureAudio(seconds)
        JSONObject().put("sample_rate", RemoteCaptureService.RATE).put("channels", 2).put("seconds", seconds)
            .put("pcm_base64", Base64.encodeToString(pcm, Base64.NO_WRAP))
    }
    fun inject(events: String): String = reply {
        check(events.length <= 65536) { "输入请求过大" }
        (RemoteAccessibilityService.active ?: error("请在手机系统设置中启用 CET 远程控制")).inject(JSONArray(events))
        JSONObject()
    }
    fun release(): String = reply { RemoteAccessibilityService.active?.release(); JSONObject() }
    private fun reply(block: () -> JSONObject): String = try {
        block().put("ok", true).toString()
    } catch (error: Exception) {
        JSONObject().put("ok", false).put("message", error.message ?: "系统远程接口不可用").toString()
    }
}
