package dev.cet.cet_app

import android.content.Context
import android.content.Intent
import org.json.JSONObject

// Compile the real HostRuntime facade for the JVM without invoking Android,
// JNI, a service or a device. Only its pure state policy is executed.
internal object MobileMeshBridge {
    fun status(): JSONObject = error("JNI must not run in JVM policy tests")
}
class RustQuicHostService {
    companion object {
        fun start(context: Context): Unit = error("A service must not run in JVM policy tests")
        fun intent(context: Context): Intent = error("A service must not run in JVM policy tests")
    }
}
