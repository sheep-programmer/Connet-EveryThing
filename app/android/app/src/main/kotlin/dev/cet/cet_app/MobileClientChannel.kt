package dev.cet.cet_app

import android.content.Context
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.concurrent.Executors

/** Owns client handles for one engine; every JNI entry runs off the UI thread. */
internal class MobileClientChannel(context: Context, engine: FlutterEngine) {
    private val appContext = context.applicationContext
    private val lock = Any()
    private val handles = mutableSetOf<Long>()
    private var destroyed = false
    private var generation = 0L
    private val cleanup = Executors.newSingleThreadExecutor { work ->
        Thread(work, "cet-client-cleanup").apply { isDaemon = true }
    }
    private val messenger = engine.dartExecutor.binaryMessenger
    // Concurrent workers are essential: a close must run while call is waiting
    // on QUIC, rather than queue behind that call.
    private val channel = MethodChannel(
        messenger,
        CHANNEL_NAME,
        io.flutter.plugin.common.StandardMethodCodec.INSTANCE,
        messenger.makeBackgroundTaskQueue(BinaryMessenger.TaskQueueOptions().setIsSerial(false)),
    )

    private external fun nativeOpen(config: String): String
    private external fun nativeCall(handle: Long, request: String): String
    private external fun nativeClose(handle: Long)
    private external fun nativeGenerateKey(config: String): String
    private external fun nativePairCode(config: String): String

    init {
        channel.setMethodCallHandler(::handle)
        engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() = releaseAll(false)
            override fun onEngineWillDestroy() = releaseAll(true)
        })
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        try {
            // Lazy library loading also happens on the background task queue.
            loaded
            when (call.method) {
                "generateKey", "pairCode" -> {
                    val epoch = synchronized(lock) {
                        check(!destroyed)
                        generation
                    }
                    val args = call.arguments as? Map<*, *> ?: error("invalid pairing options")
                    val config = JSONObject()
                        .put("private_dir", appContext.filesDir.canonicalPath)
                    val names = if (call.method == "generateKey") listOf("key_file")
                        else listOf("key_file", "peer_file", "peer_json", "output_dir", "relay")
                    for (name in names) {
                        val value = args[name] ?: continue
                        require(value is String)
                        if (value.isNotBlank()) {
                            require(value.toByteArray(Charsets.UTF_8).size <= 65536)
                            config.put(name, value)
                        }
                    }
                    if (call.method == "pairCode") {
                        val code = args["code"] as? String ?: error("missing code")
                        require(code.length <= 64)
                        config.put("code", code)
                        val lan = args["lan"]
                        require(lan == null || lan is Boolean)
                        config.put("lan", lan == true)
                    }
                    val encoded = config.toString()
                    require(encoded.toByteArray(Charsets.UTF_8).size <= 131072)
                    val response = if (call.method == "generateKey") nativeGenerateKey(encoded)
                        else nativePairCode(encoded)
                    require(response.toByteArray(Charsets.UTF_8).size <= 65536)
                    if (synchronized(lock) { destroyed || epoch != generation }) {
                        // Native state was persisted before redemption; a later
                        // engine can safely recover it using the same paths.
                        result.error("closed", "配对页面已关闭，私有配对状态已保留", null)
                    } else result.success(response)
                }
                "open" -> {
                    val epoch = synchronized(lock) {
                        check(!destroyed)
                        generation
                    }
                    val args = call.arguments as? Map<*, *> ?: error("invalid config")
                    val config = JSONObject()
                    for (name in listOf("peer_file", "mesh_key", "token_file")) {
                        val value = args[name] as? String ?: error("missing path")
                        require(value.isNotBlank())
                        config.put(name, value)
                    }
                    val relay = args["relay"]
                    require(relay == null || (relay is String && relay.isNotBlank()))
                    if (relay != null) config.put("relay", relay)
                    val lan = args["lan"]
                    require(lan == null || lan is Boolean)
                    config.put("lan", lan == true)
                    // Trust the OS directory, never a root supplied by Dart.
                    config.put("private_dir", appContext.filesDir.canonicalPath)
                    val encoded = config.toString()
                    require(encoded.toByteArray(Charsets.UTF_8).size <= 65536)
                    val response = JSONObject(nativeOpen(encoded))
                    if (!response.optBoolean("ok")) {
                        result.error("transport", "QUIC 客户端初始化失败，请检查配置与私有凭据文件", null)
                        return
                    }
                    val handle = response.getLong("handle")
                    check(handle > 0)
                    val retained = synchronized(lock) {
                        if (destroyed || epoch != generation) false
                        else { handles.add(handle); true }
                    }
                    if (retained) result.success(handle)
                    else {
                        nativeClose(handle)
                        result.error("closed", "连接已关闭", null)
                    }
                }
                "call" -> {
                    val handle = readHandle(call)
                    if (!synchronized(lock) { !destroyed && handle in handles }) {
                        result.error("closed", "连接已关闭", null)
                        return
                    }
                    val request = call.argument<String>("request") ?: error("missing request")
                    require(request.toByteArray(Charsets.UTF_8).size <= MAX_FRAME)
                    val response = nativeCall(handle, request)
                    require(response.toByteArray(Charsets.UTF_8).size <= MAX_FRAME)
                    result.success(response)
                }
                "close" -> {
                    val handle = readHandle(call)
                    if (synchronized(lock) { handles.remove(handle) }) nativeClose(handle)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (_: Throwable) {
            // Do not send JNI diagnostics, credentials or file paths to Dart.
            result.error("transport", "QUIC 调用未完成；写操作不会自动重试", null)
        }
    }

    private fun readHandle(call: MethodCall): Long {
        val raw = call.argument<Any>("handle")
        require(raw is Long || raw is Int)
        return (raw as Number).toLong().also { require(it > 0) }
    }

    private fun releaseAll(final: Boolean) {
        val active = synchronized(lock) {
            if (destroyed) return
            generation++
            destroyed = final
            handles.toList().also { handles.clear() }
        }
        // Flutter lifecycle notifications arrive on the main thread. Only
        // snapshot ownership there; cancellation and endpoint shutdown run here.
        cleanup.execute {
            for (handle in active) {
                try { nativeClose(handle) } catch (_: Throwable) { /* best effort */ }
            }
        }
        if (final) cleanup.shutdown()
    }

    companion object {
        const val CHANNEL_NAME = "dev.cet.cet_app/mesh_client"
        private const val MAX_FRAME = 2 * 1024 * 1024
        private val loaded by lazy { System.loadLibrary("cet_ffi") }
    }
}
