package dev.cet.cet_app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var documents: TerminalDocuments? = null
    private var captureResult: MethodChannel.Result? = null
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        RemoteAccessBridge.install(applicationContext)
        HostMethodChannel(this, flutterEngine.dartExecutor.binaryMessenger, activity = this)
        RemoteMediaChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        MobileClientChannel(applicationContext, flutterEngine)
        documents = TerminalDocuments(this, flutterEngine.dartExecutor.binaryMessenger)
    }
    fun requestCapture(result: MethodChannel.Result) {
        if (RemoteCaptureService.active != null) { result.success(RemoteAccessBridge.statusMap()); return }
        if (captureResult != null) { result.error("busy", "屏幕授权正在进行", null); return }
        captureResult = result
        val missing = mutableListOf<String>()
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) missing.add(Manifest.permission.RECORD_AUDIO)
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) missing.add(Manifest.permission.POST_NOTIFICATIONS)
        if (missing.isNotEmpty()) requestPermissions(missing.toTypedArray(), 4720) else launchProjection()
    }
    private fun launchProjection() {
        try {
            val manager = getSystemService(MediaProjectionManager::class.java)
            // Coordinates in the remote protocol address the whole device.
            val intent = if (Build.VERSION.SDK_INT >= 34)
                manager.createScreenCaptureIntent(android.media.projection.MediaProjectionConfig.createConfigForDefaultDisplay())
            else manager.createScreenCaptureIntent()
            startActivityForResult(intent, 4721)
        } catch (error: Exception) {
            captureResult?.error("capture_failed", error.message, null); captureResult = null
        }
    }
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 4720) launchProjection()
    }
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 4831) {
            documents?.onResult(resultCode, data)
            return
        }
        if (requestCode != 4721) return
        val callback = captureResult; captureResult = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            callback?.error("capture_denied", "你已取消屏幕共享", null); return
        }
        try {
            val intent = Intent(this, RemoteCaptureService::class.java)
                .putExtra("result_code", resultCode).putExtra("projection_data", data)
            if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent) else startService(intent)
            callback?.success(mapOf("pending" to true))
        } catch (error: Exception) { callback?.error("capture_failed", error.message, null) }
    }
    fun openRemoteAccessibility() {
        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
    }
    override fun onDestroy() {
        documents?.dispose()
        documents = null
        captureResult?.error("activity_closed", "屏幕授权页面已关闭", null)
        captureResult = null
        super.onDestroy()
    }
}
