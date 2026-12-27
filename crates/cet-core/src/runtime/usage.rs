use anyhow::{Context, Result, ensure};
use iroh_base::{PublicKey, SecretKey, Signature};
use serde::{Deserialize, Serialize};

const USAGE_DOMAIN: &[u8] = b"cet-usage-receipt-v1\0";

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeviceUsage {
    pub device_id: String,
    pub stage: u16,
    pub compute_ms: u64,
    pub compute_hours: f64,
}

impl DeviceUsage {
    pub fn new(device_id: impl Into<String>, stage: u16, compute_ms: u64) -> Self {
        Self {
            device_id: device_id.into(),
            stage,
            compute_ms,
            compute_hours: compute_ms as f64 / 3_600_000.0,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UsageRequest {
    pub request_id: String,
    pub run_id: String,
    pub model_id: String,
    pub input_tokens: u32,
    pub output_tokens: u32,
    pub devices: Vec<DeviceUsage>,
    pub issued_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UsageReceipt {
    pub receipt_id: String,
    pub request_id: String,
    pub run_id: String,
    pub model_id: String,
    pub input_tokens: u32,
    pub output_tokens: u32,
    pub devices: Vec<DeviceUsage>,
    pub issued_at_ms: i64,
    pub signature: String,
}

#[derive(Serialize)]
struct UnsignedReceipt<'a> {
    receipt_id: &'a str,
    request_id: &'a str,
    run_id: &'a str,
    model_id: &'a str,
    input_tokens: u32,
    output_tokens: u32,
    devices: &'a [DeviceUsage],
    issued_at_ms: i64,
}

impl UsageReceipt {
    fn unsigned(&self) -> UnsignedReceipt<'_> {
        UnsignedReceipt {
            receipt_id: &self.receipt_id,
            request_id: &self.request_id,
            run_id: &self.run_id,
            model_id: &self.model_id,
            input_tokens: self.input_tokens,
            output_tokens: self.output_tokens,
            devices: &self.devices,
            issued_at_ms: self.issued_at_ms,
        }
    }

    pub fn verify(&self, public: &PublicKey) -> Result<()> {
        let signature = decode_signature(&self.signature)?;
        public
            .verify(
                &signed_bytes(&self.unsigned())?,
                &Signature::from_bytes(&signature),
            )
            .map_err(|_| anyhow::anyhow!("用量收据签名验证失败"))
    }
}

fn signed_bytes(receipt: &UnsignedReceipt<'_>) -> Result<Vec<u8>> {
    let mut bytes = Vec::from(USAGE_DOMAIN);
    bytes.extend(serde_json::to_vec(receipt)?);
    Ok(bytes)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct OwnedUsageReceipt {
    pub caller_id: String,
    pub receipt: UsageReceipt,
}

#[derive(Clone)]
pub struct UsageLedger {
    key: SecretKey,
}

impl UsageLedger {
    pub fn new(key: SecretKey) -> Self {
        Self { key }
    }

    pub fn issue(&self, request: UsageRequest) -> Result<UsageReceipt> {
        ensure!(
            !request.request_id.is_empty()
                && request.request_id.len() <= 128
                && !request.run_id.is_empty()
                && !request.model_id.is_empty()
                && request.issued_at_ms >= 0,
            "用量收据元数据无效"
        );
        ensure!(
            request.devices.iter().all(|device| {
                !device.device_id.is_empty()
                    && device.device_id.len() <= 256
                    && device.compute_hours.is_finite()
                    && device.compute_hours >= 0.0
                    && device.compute_hours == device.compute_ms as f64 / 3_600_000.0
            }),
            "设备用量元数据无效"
        );
        let mut receipt = UsageReceipt {
            receipt_id: String::new(),
            request_id: request.request_id,
            run_id: request.run_id,
            model_id: request.model_id,
            input_tokens: request.input_tokens,
            output_tokens: request.output_tokens,
            devices: request.devices,
            issued_at_ms: request.issued_at_ms,
            signature: String::new(),
        };
        let bytes = signed_bytes(&receipt.unsigned())?;
        receipt.receipt_id = blake3::hash(&bytes).to_hex().to_string();
        let bytes = signed_bytes(&receipt.unsigned())?;
        receipt.signature = self
            .key
            .sign(&bytes)
            .to_bytes()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        Ok(receipt)
    }

    pub fn public_key(&self) -> PublicKey {
        self.key.public()
    }
}

fn decode_signature(encoded: &str) -> Result<[u8; 64]> {
    ensure!(encoded.len() == 128, "用量收据签名长度无效");
    let bytes = (0..64)
        .map(|index| {
            u8::from_str_radix(&encoded[index * 2..index * 2 + 2], 16)
                .context("用量收据签名不是十六进制")
        })
        .collect::<Result<Vec<_>>>()?;
    bytes
        .try_into()
        .map_err(|_| anyhow::anyhow!("用量收据签名长度无效"))
}

pub fn decode_key(encoded: &str) -> Result<SecretKey> {
    let bytes = hex_bytes(encoded)?;
    let bytes: [u8; 32] = bytes
        .try_into()
        .map_err(|_| anyhow::anyhow!("设备签名密钥长度无效"))?;
    Ok(SecretKey::from_bytes(&bytes))
}

fn hex_bytes(encoded: &str) -> Result<Vec<u8>> {
    ensure!(encoded.len() == 64, "设备签名密钥长度无效");
    (0..32)
        .map(|index| {
            u8::from_str_radix(&encoded[index * 2..index * 2 + 2], 16)
                .context("设备签名密钥不是十六进制")
        })
        .collect()
}
