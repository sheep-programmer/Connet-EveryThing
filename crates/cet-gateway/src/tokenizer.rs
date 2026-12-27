use crate::{GatewayError, Result};
use cet_model::{ModelStore, UnsignedManifest, validate_manifest};
use std::{collections::BTreeMap, io::Read};

pub const MAX_VOCAB_BYTES: usize = 64 * 1024;
pub const MAX_VOCAB_TOKENS: usize = 4096;

#[derive(Default, Clone)]
struct TrieNode {
    children: BTreeMap<u8, usize>,
    token: Option<u32>,
}

#[derive(Clone)]
pub struct Tokenizer {
    vocab: Vec<String>,
    eos_token: u32,
    trie: Vec<TrieNode>,
}

#[derive(Debug, Default)]
pub struct IncrementalDecoder {
    pending: Vec<u8>,
}

impl Tokenizer {
    pub fn load(store: &ModelStore, manifest: &UnsignedManifest) -> Result<Self> {
        let spec = manifest
            .tokenizer
            .as_ref()
            .ok_or_else(|| GatewayError::Unsupported("模型未声明分词器".into()))?;
        if spec.format != "cet-vocab-v1" {
            return Err(GatewayError::Unsupported(
                "分词器格式不是 cet-vocab-v1".into(),
            ));
        }
        validate_manifest(manifest).map_err(|error| GatewayError::Invalid(error.to_string()))?;
        let mut shard = store
            .open_verified(&spec.shard)
            .map_err(|error| GatewayError::Invalid(error.to_string()))?;
        if shard.spec().hash != spec.hash || shard.spec().bytes != spec.bytes {
            return Err(GatewayError::Invalid("分词器对象与签名清单不一致".into()));
        }
        let mut bytes = Vec::with_capacity(spec.bytes as usize);
        shard
            .by_ref()
            .take(MAX_VOCAB_BYTES as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|error| GatewayError::Invalid(format!("无法读取分词器：{error}")))?;
        if bytes.len() > MAX_VOCAB_BYTES || bytes.len() as u64 != spec.bytes {
            return Err(GatewayError::Invalid("分词器对象大小无效".into()));
        }
        let vocab: Vec<String> = serde_json::from_slice(&bytes)
            .map_err(|_| GatewayError::Invalid("分词器必须是有序 JSON 字符串数组".into()))?;
        if vocab.is_empty()
            || vocab.len() > MAX_VOCAB_TOKENS
            || vocab.len() as u64 != u64::from(manifest.config.vocab_size)
            || vocab.iter().any(String::is_empty)
        {
            return Err(GatewayError::Invalid(
                "词表必须为 1 至 4096 个非空字符串并匹配模型词表大小".into(),
            ));
        }
        let mut trie = vec![TrieNode::default()];
        for (index, token) in vocab.iter().enumerate() {
            let mut node = 0;
            for byte in token.bytes() {
                let next = if let Some(next) = trie[node].children.get(&byte) {
                    *next
                } else {
                    let next = trie.len();
                    trie.push(TrieNode::default());
                    trie[node].children.insert(byte, next);
                    next
                };
                node = next;
            }
            if trie[node].token.replace(index as u32).is_some() {
                return Err(GatewayError::Invalid("词表包含重复 token".into()));
            }
        }
        Ok(Self {
            vocab,
            eos_token: spec.eos_token,
            trie,
        })
    }

    pub fn encode(&self, text: &str) -> Result<Vec<u32>> {
        if text.is_empty() {
            return Err(GatewayError::Invalid("提示词不能为空".into()));
        }
        let bytes = text.as_bytes();
        let mut offset = 0;
        let mut tokens = Vec::new();
        while offset < bytes.len() {
            let mut node = 0;
            let mut cursor = offset;
            let mut longest = None;
            while cursor < bytes.len() {
                let Some(next) = self.trie[node].children.get(&bytes[cursor]) else {
                    break;
                };
                node = *next;
                cursor += 1;
                if let Some(token) = self.trie[node].token {
                    longest = Some((token, cursor));
                }
            }
            let (token, end) = longest
                .ok_or_else(|| GatewayError::Invalid("提示词包含签名词表无法编码的文本".into()))?;
            tokens.push(token);
            offset = end;
        }
        Ok(tokens)
    }

    pub fn decode(&self, tokens: &[u32]) -> Result<String> {
        let mut text = String::new();
        for token in tokens {
            text.push_str(self.token(*token)?);
        }
        Ok(text)
    }

    pub fn decode_incremental(
        &self,
        decoder: &mut IncrementalDecoder,
        token: u32,
    ) -> Result<String> {
        decoder
            .pending
            .extend_from_slice(self.token(token)?.as_bytes());
        match std::str::from_utf8(&decoder.pending) {
            Ok(_) => Ok(String::from_utf8(std::mem::take(&mut decoder.pending))
                .expect("UTF-8 validity was checked")),
            Err(error) if error.error_len().is_none() => Ok(String::new()),
            Err(_) => {
                decoder.pending.clear();
                Err(GatewayError::Invalid("分词器产生了非法 UTF-8".into()))
            }
        }
    }

    pub fn eos_token(&self) -> u32 {
        self.eos_token
    }

    fn token(&self, token: u32) -> Result<&str> {
        self.vocab
            .get(token as usize)
            .map(String::as_str)
            .ok_or_else(|| GatewayError::Invalid("token ID 超出签名词表".into()))
    }
}
