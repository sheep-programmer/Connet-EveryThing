package dev.cet.cet_app

import android.content.ContentValues
import android.content.Context
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** One bounded PCM clip at a time; a view can only stop its own playback. */
internal class RemoteMediaChannel(private val context: Context, messenger: BinaryMessenger) {
    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private val lock = Any()
    private var active: AudioTrack? = null
    private var owner: String? = null
    private var generation = 0
    init {
        MethodChannel(messenger, "dev.cet.cet_app/remote_media").setMethodCallHandler { call, result ->
            val id = call.argument<String>("owner")
            when (call.method) {
                "saveScreenshot" -> {
                    val image = call.argument<ByteArray>("image")
                    val mime = call.argument<String>("mimeType")
                    val name = call.argument<String>("name")
                    if (image == null || image.isEmpty() || image.size > 4 * 1024 * 1024 ||
                        mime !in listOf("image/png", "image/jpeg") ||
                        name == null || !name.matches(Regex("cet-screen-[0-9]+\\.(png|jpg)"))) {
                        result.error("invalid_image", "截图格式无效", null)
                    } else if (Build.VERSION.SDK_INT < 29) {
                        result.error("unsupported", "保存到系统图片需要 Android 10 或更新版本", null)
                    } else executor.execute {
                        var uri: android.net.Uri? = null
                        try {
                            val values = ContentValues().apply {
                                put(MediaStore.Images.Media.DISPLAY_NAME, name)
                                put(MediaStore.Images.Media.MIME_TYPE, mime)
                                put(MediaStore.Images.Media.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/CET")
                                put(MediaStore.Images.Media.IS_PENDING, 1)
                            }
                            uri = context.contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                                ?: error("无法创建系统图片")
                            context.contentResolver.openOutputStream(uri)?.use { it.write(image) }
                                ?: error("无法写入系统图片")
                            values.clear(); values.put(MediaStore.Images.Media.IS_PENDING, 0)
                            context.contentResolver.update(uri, values, null, null)
                            val path = "图片 / CET / $name"
                            main.post { result.success(path) }
                        } catch (error: Exception) {
                            uri?.let { context.contentResolver.delete(it, null, null) }
                            main.post { result.error("save_failed", error.message, null) }
                        }
                    }
                }
                "stopAudio" -> {
                    synchronized(lock) {
                        if (owner == id) {
                            generation++
                            runCatching { active?.stop() }
                            active = null
                            owner = null
                        }
                    }
                    result.success(null)
                }
                "playPcm" -> {
                    val bytes = call.argument<ByteArray>("pcm")
                    val rate = call.argument<Int>("sampleRate") ?: 0
                    val channels = call.argument<Int>("channels") ?: 0
                    if (id.isNullOrEmpty() || bytes == null || bytes.isEmpty() ||
                        bytes.size > 8 * 1024 * 1024 || channels !in 1..2 ||
                        rate !in 8000..192000 || bytes.size % (channels * 2) != 0) {
                        result.error("invalid_pcm", "PCM 格式或长度无效", null)
                    } else {
                        val token = synchronized(lock) {
                            generation++
                            runCatching { active?.stop() }
                            active = null
                            owner = id
                            generation
                        }
                        executor.execute {
                            var track: AudioTrack? = null
                            try {
                                val format = AudioFormat.Builder()
                                    .setSampleRate(rate)
                                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                    .setChannelMask(if (channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO)
                                    .build()
                                track = AudioTrack.Builder()
                                    .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
                                    .setAudioFormat(format).setBufferSizeInBytes(bytes.size)
                                    .setTransferMode(AudioTrack.MODE_STATIC).build()
                                check(track.write(bytes, 0, bytes.size) == bytes.size) { "PCM 写入不完整" }
                                // MODE_STATIC is STATE_NO_STATIC_DATA until the first write.
                                check(track.state == AudioTrack.STATE_INITIALIZED) { "播放器初始化失败" }
                                synchronized(lock) {
                                    if (token == generation) { active = track; track.play() }
                                }
                                val frames = bytes.size / (channels * 2)
                                val deadline = System.nanoTime() + (frames.toLong() * 1_000_000_000L / rate) + 2_000_000_000L
                                while (synchronized(lock) { token == generation } &&
                                    track.playbackHeadPosition < frames) {
                                    check(System.nanoTime() < deadline) { "播放器超时" }
                                    Thread.sleep(10)
                                }
                                main.post { result.success(null) }
                            } catch (error: Exception) {
                                main.post { result.error("audio_failed", error.message, null) }
                            } finally {
                                synchronized(lock) {
                                    if (token == generation) { active = null; owner = null }
                                }
                                runCatching { track?.stop() }
                                track?.release()
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
