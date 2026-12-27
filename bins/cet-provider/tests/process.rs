#![cfg(unix)]

//! 端到端：真的把提供者作为子进程拉起，跨进程边界验证协议。

use cet_engine::{
    Batch, BatchWire, Engine, ProviderRequest, ProviderResponse, ReferenceEngine, Sequence,
    SequenceWire, StageSpec, call, connect, socket_path,
};
use cet_model::*;
use std::{
    collections::HashMap,
    io::{BufRead, BufReader},
    process::{Command, Stdio},
};
use tempfile::TempDir;

struct Model {
    root: TempDir,
    store: ModelStore,
    package: ModelPackage,
}

fn tiny_model() -> Model {
    let root = TempDir::new().unwrap();
    let store = ModelStore::open(root.path()).unwrap();
    let config = ModelConfig {
        architecture: "cet_decoder_v1".into(),
        hidden_size: 4,
        intermediate_size: 4,
        layers: 2,
        attention_heads: 2,
        kv_heads: 1,
        head_dim: 2,
        vocab_size: 3,
        max_context: 8,
        rms_norm_eps: 1e-5,
        rope_theta: 10_000.0,
        experts: None,
    };
    let mut descriptions = vec![
        ("token_embedding".to_owned(), vec![3, 4], 12),
        ("output_head".to_owned(), vec![3, 4], 12),
        ("final_norm".to_owned(), vec![4], 4),
    ];
    for layer in 0..2 {
        for (name, shape, count) in [
            ("attn_norm", vec![4], 4),
            ("q_proj", vec![4, 4], 16),
            ("k_proj", vec![2, 4], 8),
            ("v_proj", vec![2, 4], 8),
            ("o_proj", vec![4, 4], 16),
            ("ffn_norm", vec![4], 4),
            ("gate_proj", vec![4, 4], 16),
            ("up_proj", vec![4, 4], 16),
            ("down_proj", vec![4, 4], 16),
        ] {
            descriptions.push((format!("layers.{layer}.{name}"), shape, count));
        }
    }
    let mut shards = Vec::new();
    let mut tensors = Vec::new();
    let mut sources = HashMap::new();
    for (salt, (name, shape, count)) in descriptions.into_iter().enumerate() {
        let bytes = (0..count)
            .flat_map(|index| (index as f32 / 100.0 + salt as f32 / 1000.0).to_le_bytes())
            .collect::<Vec<_>>();
        let hash = *blake3::hash(&bytes).as_bytes();
        let shard = ShardSpec {
            id: blake3::Hash::from_bytes(hash).to_hex().to_string(),
            bytes: bytes.len() as u64,
            hash,
        };
        tensors.push(TensorSpec {
            name,
            shard: shard.id.clone(),
            offset: 0,
            len: shard.bytes,
            shape,
            dtype: TensorDtype::F32,
            quantization: Quantization::F32,
        });
        sources.insert(shard.id.clone(), bytes);
        shards.push(shard);
    }
    let package = import_package(
        &store,
        sign_manifest(
            UnsignedManifest {
                name: "provider-test".into(),
                config,
                shards,
                tensors,
                tokenizer: None,
            },
            &iroh_base::SecretKey::generate(),
        ),
        |spec| Ok(sources[spec.id.as_str()].clone()),
    )
    .unwrap();
    Model {
        root,
        store,
        package,
    }
}

fn spec(model: &Model) -> StageSpec {
    StageSpec {
        model_id: model.package.id().into(),
        config: model.package.manifest().config.clone(),
        layer_lo: 0,
        layer_hi: 2,
        holds_embed: true,
        holds_head: true,
        max_context: 8,
    }
}

fn load(stream: &mut std::os::unix::net::UnixStream, stage: u64, model: &Model) {
    let spec = spec(model);
    let (response, _) = call(
        stream,
        &ProviderRequest::Load {
            stage_id: stage,
            model_id: spec.model_id,
            config: spec.config,
            layer_lo: spec.layer_lo,
            layer_hi: spec.layer_hi,
            holds_embed: spec.holds_embed,
            holds_head: spec.holds_head,
            max_context: spec.max_context,
        },
        &[],
    )
    .unwrap();
    match response {
        ProviderResponse::Loaded { loaded_bytes } => assert!(loaded_bytes > 0),
        other => panic!("expected Loaded, got {other:?}"),
    }
}

fn forward(stream: &mut std::os::unix::net::UnixStream, stage: u64, batch: Batch) -> Vec<Vec<f32>> {
    let mut wires = Vec::new();
    let mut blob = Vec::new();
    for sequence in &batch.sequences {
        let len = sequence
            .activations
            .as_ref()
            .map(|values| (values.len() * 4) as u64)
            .unwrap_or(0);
        if let Some(values) = &sequence.activations {
            blob.extend(values.iter().flat_map(|value| value.to_le_bytes()));
        }
        wires.push(SequenceWire {
            id: sequence.id,
            start_position: sequence.start_position,
            tokens: sequence.tokens.clone(),
            activations_len: len,
        });
    }
    let (response, out) = call(
        stream,
        &ProviderRequest::Forward {
            stage_id: stage,
            batch: BatchWire { sequences: wires },
        },
        &blob,
    )
    .unwrap();
    match response {
        ProviderResponse::Activations { shapes } => {
            let mut offset = 0usize;
            let mut per_sequence = Vec::new();
            for (_, len) in shapes {
                let end = offset + len as usize;
                per_sequence.push(
                    out[offset..end]
                        .as_chunks::<4>()
                        .0
                        .iter()
                        .map(|chunk| f32::from_le_bytes(*chunk))
                        .collect::<Vec<f32>>(),
                );
                offset = end;
            }
            assert_eq!(offset, out.len());
            per_sequence
        }
        other => panic!("expected activations, got {other:?}"),
    }
}

#[test]
fn the_provider_process_matches_the_reference_engine_across_process_boundaries() {
    let model = tiny_model();
    // 套接字放在模型库的同级目录，避免 provider 在 TempDir 之外创建文件。
    let socket_dir = TempDir::new().unwrap();
    let path = socket_path(socket_dir.path(), 7);
    let mut child = Command::new(env!("CARGO_BIN_EXE_cet-provider"))
        .arg("--store")
        .arg(model.root.path())
        .arg("--socket")
        .arg(&path)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn provider");
    let mut reader = BufReader::new(child.stdout.take().unwrap());
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    assert!(line.contains("ready"), "未就绪：{line}");
    drop(reader);

    let mut stream = connect(&path).unwrap();
    let (hello, _) = call(&mut stream, &ProviderRequest::Hello, &[]).unwrap();
    assert_eq!(
        hello,
        ProviderResponse::Hello {
            protocol: cet_engine::PROVIDER_PROTOCOL
        }
    );
    load(&mut stream, 7, &model);

    let engine = ReferenceEngine::new();
    let mut handle = engine.load(&model.store, spec(&model)).unwrap();
    for (index, (start, tokens)) in [(0u64, vec![0u32, 1]), (2, vec![2])]
        .into_iter()
        .enumerate()
    {
        let batch = Batch {
            sequences: vec![Sequence {
                id: 1,
                start_position: start,
                tokens: Some(tokens),
                activations: None,
            }],
        };
        let local = engine.forward(&mut handle, batch.clone()).unwrap();
        let remote = forward(&mut stream, 7, batch);
        assert_eq!(
            remote[0], local.sequences[0].values,
            "第 {index} 步跨进程输出必须逐位一致"
        );
    }

    drop(stream);
    let _ = child.kill();
    let _ = child.wait();
}

#[test]
fn an_unreadable_store_fails_fast_with_a_readable_message() {
    let dir = TempDir::new().unwrap();
    // 让库路径的父级是一个普通文件：ModelStore 会尝试建子目录并失败，
    // 因此提供者必须立刻退出，而不是进入服务循环。
    let file = dir.path().join("not-a-directory");
    std::fs::write(&file, b"x").unwrap();
    let path = socket_path(dir.path(), 9);
    let mut child = Command::new(env!("CARGO_BIN_EXE_cet-provider"))
        .arg("--store")
        .arg(file.join("child"))
        .arg("--socket")
        .arg(&path)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("run provider");
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
    let status = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break status;
        }
        if std::time::Instant::now() >= deadline {
            let _ = child.kill();
            panic!("提供者在库路径不可读时没有退出");
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    };
    assert!(!status.success(), "库打不开必须是非零退出");
    let mut stderr = String::new();
    use std::io::Read;
    child
        .stderr
        .take()
        .unwrap()
        .read_to_string(&mut stderr)
        .unwrap();
    assert!(stderr.contains("打开模型库失败"), "stderr: {stderr}");
}

#[test]
fn the_supervisor_starts_and_reaps_a_provider_without_parsing_its_output() {
    let model = tiny_model();
    let mut supervisor = cet_engine::ProviderSupervisor::spawn(
        env!("CARGO_BIN_EXE_cet-provider"),
        model.root.path(),
    )
    .unwrap();
    let socket = supervisor.socket().to_path_buf();
    let mut client = supervisor.connect().unwrap();
    assert_eq!(client.protocol(), cet_engine::PROVIDER_PROTOCOL);
    let caps = client.probe().unwrap();
    assert!(caps.architectures.contains(&"cet_decoder_v1".to_string()));
    let loaded_bytes = client.load(7, &spec(&model)).unwrap();
    assert!(loaded_bytes > 0, "提供者必须报告真实权重字节数");

    let engine = ReferenceEngine::new();
    let mut handle = engine.load(&model.store, spec(&model)).unwrap();
    let batch = Batch {
        sequences: vec![Sequence {
            id: 3,
            start_position: 0,
            tokens: Some(vec![0, 1, 2]),
            activations: None,
        }],
    };
    let local = engine.forward(&mut handle, batch.clone()).unwrap();
    let remote = client.forward(7, &batch).unwrap();
    assert_eq!(remote[0].0, 3);
    assert_eq!(remote[0].1, local.sequences[0].values);

    // KV：先查长度，再导出、导入，继续解码仍与未中断一致。
    let kv_len = client.kv_len(7, 3).unwrap();
    assert!(kv_len > 0);
    let kv = client.export_kv(7, 3).unwrap();
    assert_eq!(kv.len() as u64, kv_len);
    client.import_kv(7, 3, &kv).unwrap();
    let continuation = Batch {
        sequences: vec![Sequence {
            id: 3,
            start_position: 3,
            tokens: Some(vec![2]),
            activations: None,
        }],
    };
    let local = engine.forward(&mut handle, continuation.clone()).unwrap();
    let remote = client.forward(7, &continuation).unwrap();
    assert_eq!(remote[0].1, local.sequences[0].values);

    client.unload(7).unwrap();
    drop(client);
    supervisor.stop().unwrap();

    // 回收后套接字不再可连：进程确实退出了。
    assert!(
        cet_engine::connect(&socket).is_err(),
        "提供者进程必须已被回收"
    );
}

#[test]
fn a_supervisor_pointed_at_a_missing_binary_fails_with_a_readable_error() {
    let dir = TempDir::new().unwrap();
    let error = match cet_engine::ProviderSupervisor::spawn(
        dir.path().join("does-not-exist"),
        dir.path(),
    ) {
        Ok(_) => panic!("不存在的二进制不该启动成功"),
        Err(error) => error,
    };
    assert!(error.to_string().contains("启动提供者失败"), "{error}");
}

/// 进程外后端必须像任何后端一样通过同一套一致性测试（docs/18 §6.3）。
#[test]
fn the_out_of_process_backend_passes_the_same_conformance_suite() {
    let model = tiny_model();
    let mut supervisor = cet_engine::ProviderSupervisor::spawn(
        env!("CARGO_BIN_EXE_cet-provider"),
        model.root.path(),
    )
    .unwrap();
    let client = supervisor.connect().unwrap();
    let engine = cet_engine::ProviderEngine::new(client).unwrap();

    let outcome = cet_engine::check_conformance(
        &model.store,
        spec(&model),
        cet_engine::default_reference,
        || Ok(Box::new(engine)),
    );
    assert!(outcome.is_ok(), "进程外后端必须通过一致性测试：{outcome:?}");
}

/// 阶段运行时可以直接跑在进程外后端上（`StageRuntime::set_engine`）。
#[test]
fn the_stage_runtime_runs_on_an_out_of_process_backend() {
    use cet_core::{StageRuntime, now_ms};
    use cet_fabric::frame::RunId;
    use cet_fabric::grant::{FabricGrant, GrantTable};

    let model = tiny_model();
    let mut supervisor = cet_engine::ProviderSupervisor::spawn(
        env!("CARGO_BIN_EXE_cet-provider"),
        model.root.path(),
    )
    .unwrap();
    let client = supervisor.connect().unwrap();
    let remote = cet_engine::ProviderEngine::new(client).unwrap();

    let control = StageRuntime::new(model.store.clone(), GrantTable::new());
    let runtime = StageRuntime::new(model.store.clone(), GrantTable::new());
    runtime
        .set_engine(Box::new(remote), "cet-provider-abi1")
        .unwrap();
    assert_eq!(runtime.engine_abi().unwrap(), "cet-provider-abi1");

    let run = RunId([21; 16]);
    let coordinator = cet_net_coordinator();
    for target in [&control, &runtime] {
        target
            .join(
                FabricGrant {
                    run,
                    stage: 0,
                    coordinator,
                    upstream: None,
                    downstream: None,
                    issued_at_ms: now_ms(),
                    expires_at_ms: now_ms() + 60_000,
                    max_bytes_per_s: None,
                    max_memory_bytes: 64 * 1024 * 1024,
                },
                "source-a",
            )
            .unwrap();
        target.load(run, 0, coordinator, spec(&model)).unwrap();
    }

    let batch = Batch {
        sequences: vec![Sequence {
            id: 4,
            start_position: 0,
            tokens: Some(vec![0, 1, 2]),
            activations: None,
        }],
    };
    let expected = control.forward(run, 0, coordinator, batch.clone()).unwrap();
    let actual = runtime.forward(run, 0, coordinator, batch).unwrap();
    assert_eq!(
        actual, expected,
        "进程外后端的运行时输出必须与进程内控制组逐位一致"
    );

    // 加载字节数来自提供者，运行时的预算检查因此是真实的。
    assert!(runtime.metrics(run, 0).unwrap().loaded_bytes > 0);
    drop(supervisor);
}

fn cet_net_coordinator() -> cet_net::EndpointId {
    cet_net::SecretKey::generate().public()
}

/// 沙箱里真的能跑起来：macOS 走 Seatbelt 辅助进程，Linux 走 bubblewrap。
/// 两者都要求配置校验通过；这里验证握手、加载与前向与进程内逐位一致。
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn a_sandboxed_provider_serves_the_same_numbers() {
    let model = tiny_model();
    let mut supervisor = match cet_engine::ProviderSupervisor::spawn_sandboxed(
        env!("CARGO_BIN_EXE_cet-provider"),
        model.root.path(),
        false,
    ) {
        Ok(supervisor) => supervisor,
        Err(error) => {
            // 沙箱驱动缺失（例如容器里没有 bwrap）时应明确跳过，而不是
            // 假装通过。macOS 上 Seatbelt 是系统自带，不应走到这里。
            #[cfg(target_os = "macos")]
            panic!("macOS Seatbelt 沙箱应当可用：{error}");
            #[cfg(target_os = "linux")]
            {
                eprintln!("跳过：沙箱驱动不可用（{error}）");
                return;
            }
        }
    };
    let mut client = supervisor.connect().unwrap();
    client.load(11, &spec(&model)).unwrap();

    let engine = ReferenceEngine::new();
    let mut handle = engine.load(&model.store, spec(&model)).unwrap();
    let batch = Batch {
        sequences: vec![Sequence {
            id: 8,
            start_position: 0,
            tokens: Some(vec![0, 1, 2]),
            activations: None,
        }],
    };
    let local = engine.forward(&mut handle, batch.clone()).unwrap();
    let remote = client.forward(11, &batch).unwrap();
    assert_eq!(remote[0].1, local.sequences[0].values, "沙箱内输出必须一致");
}
