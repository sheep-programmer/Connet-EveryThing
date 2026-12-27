//! Application-owned Android projection and accessibility APIs.
use anyhow::{Context, Result, ensure};
use base64::Engine as _;
use cet_api::InputEvent;
use cet_display::{
    AudioClip, AudioSupport, DisplaySupport, ScreenFrame, platform::PlatformCapture,
};
use cet_input::{InputSupport, PlatformInput};
use jni::{
    JNIEnv, JavaVM,
    objects::{GlobalRef, JObject, JString, JValue},
};
use serde_json::Value;
use std::sync::Arc;

struct AndroidRemote {
    vm: JavaVM,
    bridge: GlobalRef,
}
impl AndroidRemote {
    fn call(
        &self,
        method: &str,
        signature: &str,
        argument: Option<&str>,
        integer: Option<i32>,
    ) -> Result<Value> {
        let mut env = self.vm.attach_current_thread()?;
        let output = env.with_local_frame(16, |env| -> jni::errors::Result<String> {
            let string = argument.map(|s| env.new_string(s)).transpose()?;
            let object = string.map(JObject::from);
            let args = if let Some(ref object) = object {
                vec![JValue::Object(object)]
            } else if let Some(number) = integer {
                vec![JValue::Int(number)]
            } else {
                vec![]
            };
            let result = env.call_method(self.bridge.as_obj(), method, signature, &args);
            match result {
                Ok(value) => {
                    let string = JString::from(value.l()?);
                    Ok(env.get_string(&string)?.into())
                }
                Err(error) => {
                    if env.exception_check()? {
                        env.exception_clear()?;
                    }
                    Err(error)
                }
            }
        })?;
        ensure!(output.len() <= 12 * 1024 * 1024, "platform reply too large");
        let value: Value = serde_json::from_str(&output)?;
        if method != "support" {
            ensure!(
                value["ok"] == true,
                "{}",
                value["message"]
                    .as_str()
                    .unwrap_or("Android remote API failed")
            );
        }
        Ok(value)
    }
    fn available(&self, key: &str) -> bool {
        self.call("support", "()Ljava/lang/String;", None, None)
            .is_ok_and(|v| v[key] == true)
    }
}
impl PlatformCapture for AndroidRemote {
    fn authorization_epoch(&self) -> u64 {
        self.call("support", "()Ljava/lang/String;", None, None)
            .ok()
            .and_then(|v| v["screen_epoch"].as_u64())
            .unwrap_or(u64::MAX)
    }
    fn display_support(&self) -> DisplaySupport {
        DisplaySupport {
            available: self.available("screen"),
            driver: "android-media-projection".into(),
            reason: "需要手机用户在系统对话框中授权屏幕共享".into(),
        }
    }
    fn audio_support(&self) -> AudioSupport {
        AudioSupport {
            available: self.available("audio"),
            driver: "android-playback-capture".into(),
            reason: "仅采集系统允许的媒体播放声音，需要屏幕共享和声音权限".into(),
        }
    }
    fn capture_frame(&self, max_bytes: usize) -> Result<ScreenFrame> {
        let v = self.call(
            "frame",
            "(I)Ljava/lang/String;",
            None,
            Some(max_bytes.min(i32::MAX as usize) as i32),
        )?;
        let image = base64::prelude::BASE64_STANDARD
            .decode(v["image_base64"].as_str().context("missing screen bytes")?)?;
        Ok(ScreenFrame {
            width: v["width"].as_u64().context("missing width")?.try_into()?,
            height: v["height"].as_u64().context("missing height")?.try_into()?,
            mime_type: v["mime_type"]
                .as_str()
                .context("missing frame MIME")?
                .into(),
            image,
        })
    }
    fn capture_audio(&self, seconds: u32) -> Result<AudioClip> {
        let v = self.call("audio", "(I)Ljava/lang/String;", None, Some(seconds as i32))?;
        Ok(AudioClip {
            sample_rate: v["sample_rate"]
                .as_u64()
                .context("missing rate")?
                .try_into()?,
            channels: v["channels"]
                .as_u64()
                .context("missing channels")?
                .try_into()?,
            seconds,
            pcm: base64::prelude::BASE64_STANDARD
                .decode(v["pcm_base64"].as_str().context("missing PCM")?)?,
        })
    }
}
impl PlatformInput for AndroidRemote {
    fn authorization_epoch(&self) -> u64 {
        self.call("support", "()Ljava/lang/String;", None, None)
            .ok()
            .and_then(|v| v["input_epoch"].as_u64())
            .unwrap_or(u64::MAX)
    }
    fn support(&self) -> InputSupport {
        InputSupport {
            available: self.available("input"),
            driver: "android-accessibility".into(),
            reason: "需要手机用户启用 CET 远程控制无障碍服务；每次远端控制仍需审批".into(),
        }
    }
    fn inject(&self, events: &[InputEvent]) -> Result<()> {
        self.call(
            "inject",
            "(Ljava/lang/String;)Ljava/lang/String;",
            Some(&serde_json::to_string(events)?),
            None,
        )?;
        Ok(())
    }
    fn release_all(&self) -> Result<()> {
        self.call("release", "()Ljava/lang/String;", None, None)?;
        Ok(())
    }
}
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_cet_cet_1app_MobileMeshBridge_nativeInstallRemote(
    mut env: JNIEnv<'_>,
    _instance: JObject<'_>,
    bridge: JObject<'_>,
) {
    let result = (|| -> Result<()> {
        let driver = Arc::new(AndroidRemote {
            vm: env.get_java_vm()?,
            bridge: env.new_global_ref(bridge)?,
        });
        cet_display::platform::install_capture(driver.clone());
        cet_input::install_input(driver);
        Ok(())
    })();
    if let Err(error) = result {
        let _ = env.throw_new("java/lang/IllegalStateException", format!("{error:#}"));
    }
}
