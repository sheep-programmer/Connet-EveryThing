package dev.cet.cet_app

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import org.json.JSONArray
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** All entry points are reached only after the Rust session's control approval. */
class RemoteAccessibilityService : AccessibilityService() {
    private val main = Handler(Looper.getMainLooper())
    private val actionGate = RemoteActionGate { active === this }
    private var position: Pair<Float, Float>? = null
    private var stroke: MutableList<Pair<Float, Float>>? = null
    private var button: String? = null
    private var downAt = 0L
    override fun onServiceConnected() { active = this; RemoteAccessBridge.inputAuthorizationChanged() }
    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() { release() }
    override fun onUnbind(intent: android.content.Intent?): Boolean {
        if (active === this) { active = null; RemoteAccessBridge.inputAuthorizationChanged() }
        release()
        return super.onUnbind(intent)
    }
    override fun onDestroy() {
        if (active === this) { active = null; RemoteAccessBridge.inputAuthorizationChanged() }
        release()
        super.onDestroy()
    }
    private fun <T> onMain(epoch: Long, block: () -> T): T {
        check(Looper.myLooper() != Looper.getMainLooper()) { "控制请求必须在工作线程运行" }
        val done = CountDownLatch(1)
        var output: Result<T>? = null
        val action = actionGate.action(epoch)
        val runnable = Runnable {
            try {
                if (!action.run { output = runCatching(block) }) {
                    output = Result.failure(IllegalStateException("控制会话已结束"))
                }
            } finally { done.countDown() }
        }
        main.post(runnable)
        if (!done.await(3, TimeUnit.SECONDS)) {
            action.cancel()
            main.removeCallbacks(runnable)
            error("无障碍服务响应超时，已取消尚未执行的操作")
        }
        return output!!.getOrThrow()
    }
    private fun gesture(points: List<Pair<Float, Float>>, duration: Long, epoch: Long) {
        val completed = CountDownLatch(1)
        var success = false
        val accepted = onMain(epoch) {
            val metrics = resources.displayMetrics
            val bounds = if (android.os.Build.VERSION.SDK_INT >= 30)
                getSystemService(android.view.WindowManager::class.java).maximumWindowMetrics.bounds else null
            val width = (bounds?.width() ?: metrics.widthPixels) - 1
            val height = (bounds?.height() ?: metrics.heightPixels) - 1
            val path = Path()
            points.forEachIndexed { i, at ->
                val x = at.first * width; val y = at.second * height
                if (i == 0) path.moveTo(x, y) else path.lineTo(x, y)
            }
            dispatchGesture(GestureDescription.Builder().addStroke(
                GestureDescription.StrokeDescription(path, 0, duration)).build(),
                object : GestureResultCallback() {
                    override fun onCompleted(g: GestureDescription?) { success = true; completed.countDown() }
                    override fun onCancelled(g: GestureDescription?) { completed.countDown() }
                }, main)
        }
        check(accepted && completed.await(duration + 1500, TimeUnit.MILLISECONDS) && success &&
            actionGate.isCurrent(epoch)) { "系统未完成手势，可能被本机触摸打断或会话已结束" }
    }
    @Synchronized fun inject(events: JSONArray) {
        check(active === this) { "无障碍控制授权已撤销" }
        check(events.length() in 1..64) { "输入事件数量无效" }
        val epoch = actionGate.currentEpoch()
        val deadline = android.os.SystemClock.elapsedRealtime() + 3000
        for (i in 0 until events.length()) {
            check(actionGate.isCurrent(epoch) && RemoteCaptureService.active != null) { "控制授权已结束，未执行剩余操作" }
            check(android.os.SystemClock.elapsedRealtime() < deadline) { "输入批次超时，未执行剩余操作" }
            val event = events.getJSONObject(i)
            when (event.getString("type")) {
                "mouse_move" -> {
                    val x = event.getDouble("x").toFloat(); val y = event.getDouble("y").toFloat()
                    check(x.isFinite() && y.isFinite() && x in 0f..1f && y in 0f..1f) { "坐标无效" }
                    position = x to y
                    stroke?.let { if (it.size < 256) it.add(x to y) else it[it.lastIndex] = x to y }
                }
                "mouse_button" -> {
                    val name = event.getString("button")
                    check(name == "left" || name == "right") { "Android 不支持中键" }
                    if (event.getBoolean("pressed")) {
                        val at = position ?: error("没有指针位置")
                        stroke = mutableListOf(at); button = name; downAt = android.os.SystemClock.elapsedRealtime()
                    } else {
                        val points = stroke?.toList()
                        stroke = null
                        if (points != null && button == name) {
                            val duration = if (name == "right") 600L else
                                (android.os.SystemClock.elapsedRealtime() - downAt).coerceIn(40L, 1000L)
                            button = null
                            gesture(points, duration, epoch)
                        }
                    }
                }
                "scroll" -> {
                    val at = position ?: error("没有指针位置")
                    val dx = event.optInt("dx"); val dy = event.optInt("dy")
                    val x = (at.first + dx.coerceIn(-3, 3) * 0.15f).coerceIn(0.02f, 0.98f)
                    val y = (at.second - dy.coerceIn(-3, 3) * 0.15f).coerceIn(0.02f, 0.98f)
                    gesture(listOf(at, x to y), 220L, epoch)
                }
                "key" -> if (event.getBoolean("pressed")) {
                    val action = when (event.getString("key")) {
                        "AndroidBack", "Escape" -> GLOBAL_ACTION_BACK
                        "AndroidHome" -> GLOBAL_ACTION_HOME
                        "AndroidRecents" -> GLOBAL_ACTION_RECENTS
                        else -> error("Android 无障碍不支持此物理按键，请使用发送文字或导航按钮")
                    }
                    check(onMain(epoch) { performGlobalAction(action) }) { "系统拒绝导航操作" }
                }
                "text" -> {
                    val text = event.getString("text")
                    check(text.codePointCount(0, text.length) in 1..128 && text.none { it.isISOControl() }) { "文字无效" }
                    check(onMain(epoch) {
                        val node = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return@onMain false
                        try {
                            if (!node.isEditable || node.isPassword) return@onMain false
                            val old = node.text?.toString() ?: ""
                            val start = node.textSelectionStart.takeIf { it in 0..old.length } ?: old.length
                            val end = node.textSelectionEnd.takeIf { it in start..old.length } ?: start
                            val value = old.substring(0, start) + text + old.substring(end)
                            node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value)
                            })
                        } finally { @Suppress("DEPRECATION") node.recycle() }
                    }) { "请先选中允许编辑的文字输入框；密码框不接收远端文字" }
                }
                else -> error("未知输入事件")
            }
        }
    }
    fun release() {
        actionGate.invalidate()
        position = null; stroke = null; button = null
    }
    companion object { @Volatile var active: RemoteAccessibilityService? = null; private set }
}
