//! Thin JNI wrappers for the shared in-process mesh host.
use jni::{
    JNIEnv,
    objects::{JObject, JString},
    sys::jstring,
};

fn reply(env: &mut JNIEnv<'_>, text: String) -> jstring {
    env.new_string(text)
        .map(|value| value.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_cet_cet_1app_MobileMeshBridge_nativeStart(
    mut env: JNIEnv<'_>,
    _instance: JObject<'_>,
    config: JString<'_>,
) -> jstring {
    let text = match env.get_string(&config) {
        Ok(text) => crate::mesh_host::start_json(&String::from(text)),
        Err(_) => crate::mesh_host::invalid_config_json("invalid host config string"),
    };
    reply(&mut env, text)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_cet_cet_1app_MobileMeshBridge_nativeStatus(
    mut env: JNIEnv<'_>,
    _instance: JObject<'_>,
) -> jstring {
    reply(&mut env, crate::mesh_host::status_json())
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_cet_cet_1app_MobileMeshBridge_nativeStop(
    mut env: JNIEnv<'_>,
    _instance: JObject<'_>,
) -> jstring {
    reply(&mut env, crate::mesh_host::stop_json())
}
