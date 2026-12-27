package dev.cet.cet_app

import android.app.Activity
import android.content.Intent
import android.provider.OpenableColumns
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors

/**
 * Only handle URIs returned by the Android system picker. Do not retain grants
 * or request all-files access. Private keys and connection records are never
 * accepted as export sources.
 */
class TerminalDocuments(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "dev.cet.cet_app/documents")
    private val worker = Executors.newSingleThreadExecutor()
    private var pending: MethodChannel.Result? = null
    private var export: File? = null
    private var limit = 0
    private var stage: File? = null

    init {
        channel.setMethodCallHandler { call, result ->
            if (pending != null) {
                result.error("busy", "文件选择器忙", null)
                return@setMethodCallHandler
            }
            try {
                stage = null
                val intent = when (call.method) {
                    "uploadCache" -> {
                        result.success(activity.cacheDir.canonicalPath)
                        return@setMethodCallHandler
                    }
                    "pickUpload" -> {
                        val file = File(requireNotNull(call.argument<String>("path"))).canonicalFile
                        val parent = requireNotNull(file.parentFile)
                        require(file.name == "source" && parent.name.startsWith("cet-stage-")
                            && parent.parentFile == activity.cacheDir.canonicalFile)
                        stage = file
                        Intent(Intent.ACTION_OPEN_DOCUMENT)
                    }
                    "pick" -> {
                        limit = (call.argument<Int>("limit") ?: 0).coerceIn(1, 4 * 1024 * 1024)
                        Intent(Intent.ACTION_OPEN_DOCUMENT)
                    }
                    "export" -> {
                        val source = File(requireNotNull(call.argument<String>("path"))).canonicalFile
                        val root = File(activity.filesDir, "cet/transfers").canonicalFile
                        require(source.isFile && source.path.startsWith(root.path + File.separator))
                        export = source
                        Intent(Intent.ACTION_CREATE_DOCUMENT).putExtra(Intent.EXTRA_TITLE, source.name)
                    }
                    else -> { result.notImplemented(); return@setMethodCallHandler }
                }
                pending = result
                intent.addCategory(Intent.CATEGORY_OPENABLE).type = "*/*"
                activity.startActivityForResult(intent, 4831)
            } catch (_: Exception) {
                pending = null
                export = null
                result.error("open", "文件选择器无法打开", null)
            }
        }
    }

    fun onResult(resultCode: Int, data: Intent?) {
        val reply = pending ?: return
        val uri = data?.data
        val source = export
        val destination = stage
        stage = null
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pending = null
            export = null
            reply.success(null)
            return
        }
        val resolver = activity.contentResolver
        val maxBytes = limit
        worker.execute {
            val outcome = runCatching {
                require(uri.scheme == "content")
                if (source != null) {
                    source.inputStream().use { input ->
                        requireNotNull(resolver.openOutputStream(uri, "wt")).use { output ->
                            input.copyTo(output)
                        }
                    }
                    true
                } else {
                    val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                        ?.use { if (it.moveToFirst()) it.getString(0) else null }
                    if (destination != null) {
                        require(destination.createNewFile())
                        requireNotNull(resolver.openInputStream(uri)).use { input ->
                            destination.outputStream().use { output ->
                                val buffer = ByteArray(65536)
                                var size = 0L
                                while (true) {
                                    val n = input.read(buffer)
                                    if (n < 0) break
                                    size += n
                                    require(size <= 256L * 1024 * 1024)
                                    output.write(buffer, 0, n)
                                }
                            }
                        }
                        return@runCatching name ?: "file"
                    }
                    val blob = ByteArrayOutputStream()
                    requireNotNull(resolver.openInputStream(uri)).use { input ->
                        val buffer = ByteArray(16384)
                        while (true) {
                            val n = input.read(buffer)
                            if (n < 0) break
                            require(blob.size() + n <= maxBytes)
                            blob.write(buffer, 0, n)
                        }
                    }
                    mapOf("name" to (name ?: "file"), "bytes" to blob.toByteArray())
                }
            }
            activity.runOnUiThread {
                if (pending !== reply) return@runOnUiThread
                pending = null
                export = null
                outcome.fold({ reply.success(it) }, { reply.error("io", "无法读写文件或文件过大", null) })
            }
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        pending?.success(null)
        pending = null
        export = null
        worker.shutdown()
    }
}
