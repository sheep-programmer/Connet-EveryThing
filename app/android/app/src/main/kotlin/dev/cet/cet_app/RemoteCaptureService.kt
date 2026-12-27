package dev.cet.cet_app

import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.*
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.*
import android.Manifest
import android.content.pm.PackageManager
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt

/** The only owner of a system-approved projection token. No token is persisted. */
class RemoteCaptureService : Service() {
    private var projection: MediaProjection? = null
    private var reader: ImageReader? = null
    private var display: VirtualDisplay? = null
    private var thread: HandlerThread? = null
    private val stopping = AtomicBoolean(false)
    private var lastFrameAt = 0L
    @Volatile private var recorder: AudioRecord? = null
    private val audioLock = Any()

    override fun onBind(intent: Intent?) = null
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) { stopSelf(); return START_NOT_STICKY }
        if (projection != null) return START_NOT_STICKY
        try {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "远程屏幕共享", NotificationManager.IMPORTANCE_LOW))
            val stop = PendingIntent.getService(this, 1, Intent(this, RemoteCaptureService::class.java).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
            val open = PendingIntent.getActivity(this, 2, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
            val notification = Notification.Builder(this, CHANNEL).setSmallIcon(android.R.drawable.ic_menu_camera)
                .setContentTitle("CET 正在共享屏幕").setContentText("远端操作仍需逐次批准 · 点击可返回应用")
                .setContentIntent(open).setOngoing(true).addAction(Notification.Action.Builder(null, "停止共享", stop).build()).build()
            if (Build.VERSION.SDK_INT >= 29) startForeground(4202, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            else startForeground(4202, notification)
            @Suppress("DEPRECATION")
            val data = intent?.getParcelableExtra<Intent>("projection_data") ?: error("没有投屏授权")
            val resultCode = intent.getIntExtra("result_code", Activity.RESULT_CANCELED)
            check(resultCode == Activity.RESULT_OK) { "投屏未获授权" }
            val granted = getSystemService(MediaProjectionManager::class.java).getMediaProjection(resultCode, data)
                ?: error("系统未创建屏幕共享会话")
            projection = granted
            thread = HandlerThread("cet-capture").also { it.start() }
            val handler = Handler(thread!!.looper)
            granted.registerCallback(object : MediaProjection.Callback() {
                override fun onStop() {
                    RemoteAccessBridge.screenAuthorizationChanged()
                    RemoteAccessibilityService.active?.release()
                    stopSelf()
                }
                override fun onCapturedContentResize(width: Int, height: Int) {
                    if (Build.VERSION.SDK_INT >= 34 && width > 0 && height > 0) resize(width, height, handler)
                }
            }, handler)
            val metrics = resources.displayMetrics
            val bounds = if (Build.VERSION.SDK_INT >= 30) getSystemService(android.view.WindowManager::class.java).maximumWindowMetrics.bounds else null
            val rawWidth = bounds?.width() ?: metrics.widthPixels
            val rawHeight = bounds?.height() ?: metrics.heightPixels
            val (w, h) = scaled(rawWidth, rawHeight)
            reader = newReader(w, h, handler)
            display = granted.createVirtualDisplay("CET remote screen", w, h, metrics.densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, reader!!.surface, null, handler)
            active = this
            RemoteAccessBridge.screenAuthorizationChanged()
            lastError = null
        } catch (error: Exception) {
            lastError = error.message ?: "投屏启动失败"
            stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun scaled(w: Int, h: Int): Pair<Int, Int> {
        val scale = minOf(1.0, 1280.0 / maxOf(w, h))
        return Pair(maxOf(1, (w * scale).roundToInt()), maxOf(1, (h * scale).roundToInt()))
    }
    private fun resize(w: Int, h: Int, handler: Handler) {
        if (stopping.get()) return
        val (width, height) = scaled(w, h)
        val old = reader
        if (old?.width == width && old.height == height) return
        val next = newReader(width, height, handler)
        display?.surface = null
        display?.resize(width, height, resources.displayMetrics.densityDpi)
        display?.surface = next.surface
        reader = next
        old?.close()
        latest = null
    }
    private fun newReader(w: Int, h: Int, handler: Handler): ImageReader =
        ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2).also { source ->
            source.setOnImageAvailableListener({ images ->
                val image = runCatching { images.acquireLatestImage() }.getOrNull() ?: return@setOnImageAvailableListener
                try {
                    val now = SystemClock.elapsedRealtime()
                    if (now - lastFrameAt < 180 || stopping.get()) return@setOnImageAvailableListener
                    lastFrameAt = now
                    val plane = image.planes[0]
                    val paddedWidth = plane.rowStride / plane.pixelStride
                    val padded = Bitmap.createBitmap(paddedWidth, image.height, Bitmap.Config.ARGB_8888)
                    padded.copyPixelsFromBuffer(plane.buffer)
                    val bitmap = Bitmap.createBitmap(padded, 0, 0, image.width, image.height)
                    val out = ByteArrayOutputStream()
                    bitmap.compress(Bitmap.CompressFormat.JPEG, 72, out)
                    latest = CapturedFrame(image.width, image.height, out.toByteArray(), now)
                    if (bitmap !== padded) bitmap.recycle()
                    padded.recycle()
                } catch (error: Exception) { lastError = error.message }
                finally { image.close() }
            }, handler)
        }

    fun captureAudio(seconds: Int): ByteArray = synchronized(audioLock) {
        check(Build.VERSION.SDK_INT >= 29) { "系统声音需要 Android 10 或更新版本" }
        check(seconds in 1..5) { "单次系统声音采集限 1–5 秒" }
        check(checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) { "未授予声音采集权限" }
        val granted = projection ?: error("屏幕共享授权已撤销")
        val config = AudioPlaybackCaptureConfiguration.Builder(granted)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA).addMatchingUsage(AudioAttributes.USAGE_GAME)
            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
            .excludeUid(android.os.Process.myUid()).build()
        val format = AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(RATE)
            .setChannelMask(AudioFormat.CHANNEL_IN_STEREO).build()
        val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        check(min > 0) { "系统声音格式不可用" }
        val record = AudioRecord.Builder().setAudioFormat(format).setBufferSizeInBytes(maxOf(min * 2, 16384))
            .setAudioPlaybackCaptureConfig(config).build()
        recorder = record
        try {
            check(record.state == AudioRecord.STATE_INITIALIZED) { "声音采集器初始化失败" }
            record.startRecording()
            val output = ByteArray(seconds * RATE * 4)
            var offset = 0
            val deadline = SystemClock.elapsedRealtime() + seconds * 1000L + 2000
            while (offset < output.size) {
                check(!stopping.get() && projection === granted) { "共享已停止" }
                check(SystemClock.elapsedRealtime() < deadline) { "系统声音采集超时" }
                val count = record.read(output, offset, minOf(8192, output.size - offset), AudioRecord.READ_NON_BLOCKING)
                check(count >= 0) { "系统声音采集失败：$count" }
                if (count == 0) Thread.sleep(10) else offset += count
            }
            output
        } finally {
            recorder = null
            runCatching { record.stop() }
            record.release()
        }
    }

    override fun onDestroy() {
        stopping.set(true)
        RemoteAccessibilityService.active?.release()
        if (active === this) { active = null; RemoteAccessBridge.screenAuthorizationChanged() }
        latest = null
        // Wake a nonblocking audio loop immediately; that loop owns release().
        runCatching { recorder?.stop() }
        display?.release(); display = null
        reader?.close(); reader = null
        val old = projection; projection = null
        old?.stop()
        thread?.quitSafely()
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
    companion object {
        const val STOP = "dev.cet.STOP_CAPTURE"
        const val RATE = 48000
        private const val CHANNEL = "cet_projection"
        @Volatile var active: RemoteCaptureService? = null; private set
        @Volatile internal var latest: CapturedFrame? = null; private set
        @Volatile var lastError: String? = null; private set
        fun stop(context: Context) { context.stopService(Intent(context, RemoteCaptureService::class.java)) }
    }
}
internal data class CapturedFrame(val width: Int, val height: Int, val bytes: ByteArray, val capturedAt: Long)
