package dev.cet.cet_app

import org.json.JSONObject

/** JNI 入口：后台前台服务通过它启动同一个 Rust 节点。 */
internal object MobileMeshBridge {
    init {
        System.loadLibrary("cet_ffi")
    }

    private external fun nativeStart(config: String): String
    private external fun nativeStatus(): String
    private external fun nativeStop(): String
    private external fun nativeInstallRemote(bridge: RemoteAccessBridge)

    fun installRemote(bridge: RemoteAccessBridge) = nativeInstallRemote(bridge)

    fun start(config: JSONObject): JSONObject = JSONObject(nativeStart(config.toString()))

    fun status(): JSONObject = JSONObject(nativeStatus())

    fun stop(): JSONObject = JSONObject(nativeStop())
}
