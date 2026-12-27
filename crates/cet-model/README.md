# cet-model

`cet-model` 是 CET 的签名模型清单与内容寻址模型库。当前实现面向 `cet_decoder_v1` 参考引擎，不是通用模型格式转换器。

## 已实现

- 使用设备密钥签名的 canonical JSON 清单；签名、架构、形状、量化块和分片范围在任何分片来源 I/O 前验证。
- BLAKE3 内容寻址对象，1 字节至 1 MiB 分块导入，持久 `.part` 续传状态和已确认前缀摘要；完整校验后创建型发布。
- `ModelPackage` 可用性检查、持久引用、`StorePin` 和带固定工作集保护的 LRU 清理。
- F32、32 元素块的 Q8/Q4 张量元数据；引擎读取时重新验证对象哈希。
- 显式 canonical-name → source-name 映射的 Safetensors F32/F16 导入。F16 精确转换为有限 F32；每层一个分片，公共权重一个分片。

## 导入边界

导入器只接受 `cet_decoder_v1` 和调用方提供的完整映射，不自动猜测模型架构或张量名称。Safetensors header 上限 64 MiB；仅支持 F32/F16，拒绝不支持的数据类型、非有限值、重复/重叠范围、溢出、截断和映射缺失。签名只在全部 canonical 张量齐备并转换后生成。

Q8 每块为 `f32 scale + 32 i8`（36 字节）；Q4 每块为 `f32 scale + 16 packed bytes`（20 字节），低 nibble 优先，值域 -8…7。尾块不完整会被拒绝。

```rust,no_run
# use cet_model::{ModelConfig, ModelStore, import_safetensors};
# use iroh_base::SecretKey;
# use std::collections::BTreeMap;
# fn example(store: &ModelStore, config: ModelConfig, source: &[u8]) -> cet_model::Result<()> {
let mapping = BTreeMap::from([
    ("token_embedding".to_string(), "model.embed_tokens.weight".to_string()),
    // 必须继续列出 final_norm、output_head 和每层的全部 canonical 张量。
]);
let package = import_safetensors(store, config, mapping, &[source], &SecretKey::generate())?;
println!("{}", package.id());
# Ok(()) }
```

远端模型预拉取 RPC、自动架构识别、下载任务编排、Supervisor、网关与集群 UI 不在当前实现范围内。大模型的速度、内存和真实 GPU 执行尚未验证。

参考正确性示例：

```bash
cargo run --locked --offline -p cet-engine --example tiny_pipeline
```
