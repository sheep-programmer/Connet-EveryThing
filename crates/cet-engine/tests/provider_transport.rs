#![cfg(unix)]
mod common;

use cet_engine::*;
use common::{spec, tiny_model_with};
use std::{os::unix::net::UnixStream, sync::mpsc, thread};

fn provider_at(path: &std::path::Path, store: cet_model::ModelStore) -> thread::JoinHandle<()> {
    let listener = ProviderListener::bind(path).unwrap();
    let (ready, wait) = mpsc::channel();
    let handle = thread::spawn(move || {
        ready.send(()).unwrap();
        let mut host = ProviderHost::reference(store);
        // 服务到第一对端关闭为止。
        let _ = listener.serve_one(|request, blob| host.handle(request, blob));
    });
    wait.recv().unwrap();
    handle
}

fn load(stream: &mut UnixStream, stage: u64, model: &common::TinyModel) {
    let stage_spec = spec(model, 0, 2, true, true);
    let request = ProviderRequest::Load {
        stage_id: stage,
        model_id: stage_spec.model_id.clone(),
        config: stage_spec.config.clone(),
        layer_lo: stage_spec.layer_lo,
        layer_hi: stage_spec.layer_hi,
        holds_embed: stage_spec.holds_embed,
        holds_head: stage_spec.holds_head,
        max_context: stage_spec.max_context,
    };
    let (response, _) = call(stream, &request, &[]).unwrap();
    match response {
        ProviderResponse::Loaded { loaded_bytes } => assert!(loaded_bytes > 0),
        other => panic!("expected Loaded, got {other:?}"),
    }
}

fn forward(stream: &mut UnixStream, stage: u64, batch: Batch) -> Vec<f32> {
    let mut sequences = Vec::new();
    let mut blob = Vec::new();
    for sequence in &batch.sequences {
        let activations_len = sequence
            .activations
            .as_ref()
            .map(|values| (values.len() * 4) as u64)
            .unwrap_or(0);
        if let Some(values) = &sequence.activations {
            blob.extend(values.iter().flat_map(|value| value.to_le_bytes()));
        }
        sequences.push(SequenceWire {
            id: sequence.id,
            start_position: sequence.start_position,
            tokens: sequence.tokens.clone(),
            activations_len,
        });
    }
    let (response, out) = call(
        stream,
        &ProviderRequest::Forward {
            stage_id: stage,
            batch: BatchWire { sequences },
        },
        &blob,
    )
    .unwrap();
    match response {
        ProviderResponse::Activations { shapes } => {
            assert_eq!(shapes.len(), batch.sequences.len());
            let mut floats = Vec::new();
            let mut offset = 0usize;
            for (_, len) in shapes {
                let end = offset + len as usize;
                floats.extend(
                    out[offset..end]
                        .as_chunks::<4>()
                        .0
                        .iter()
                        .map(|chunk| f32::from_le_bytes(*chunk)),
                );
                offset = end;
            }
            assert_eq!(offset, out.len(), "响应形状必须恰好覆盖负载");
            floats
        }
        other => panic!("expected activations, got {other:?}"),
    }
}

#[test]
fn a_provider_over_a_unix_socket_matches_the_in_process_reference_bit_for_bit() {
    let model = tiny_model_with(2, false);
    let dir = tempfile::TempDir::new().unwrap();
    let path = socket_path(dir.path(), 1);
    let server = provider_at(&path, model.store.clone());

    let mut stream = connect(&path).unwrap();
    let (hello, _) = call(&mut stream, &ProviderRequest::Hello, &[]).unwrap();
    assert_eq!(
        hello,
        ProviderResponse::Hello {
            protocol: PROVIDER_PROTOCOL
        }
    );
    let (caps, _) = call(&mut stream, &ProviderRequest::Probe, &[]).unwrap();
    match caps {
        ProviderResponse::Caps {
            architectures,
            accelerated,
            ..
        } => {
            assert_eq!(architectures, vec!["cet_decoder_v1".to_string()]);
            assert!(!accelerated, "参考后端不是加速后端");
        }
        other => panic!("expected caps, got {other:?}"),
    }

    load(&mut stream, 1, &model);

    // 同一个模型、同一批次：进程内参考引擎 vs 跨套接字的提供者。
    let engine = ReferenceEngine::new();
    let mut handle = engine
        .load(&model.store, spec(&model, 0, 2, true, true))
        .unwrap();

    let prefill = Batch {
        sequences: vec![
            Sequence {
                id: 1,
                start_position: 0,
                tokens: Some(vec![0, 1, 2]),
                activations: None,
            },
            Sequence {
                id: 2,
                start_position: 0,
                tokens: Some(vec![2, 1]),
                activations: None,
            },
        ],
    };
    let local = engine.forward(&mut handle, prefill.clone()).unwrap();
    let remote = forward(&mut stream, 1, prefill);
    let expected: Vec<f32> = local
        .sequences
        .iter()
        .flat_map(|sequence| sequence.values.clone())
        .collect();
    assert_eq!(remote, expected, "跨套接字的输出必须与进程内逐位一致");

    // 解码步：KV 状态留在提供者进程内，宿主不重复传输权重。
    let decode = Batch {
        sequences: vec![Sequence {
            id: 1,
            start_position: 3,
            tokens: Some(vec![1]),
            activations: None,
        }],
    };
    let local = engine.forward(&mut handle, decode.clone()).unwrap();
    let remote = forward(&mut stream, 1, decode);
    assert_eq!(remote, local.sequences[0].values);

    drop(stream);
    server.join().unwrap();
}

#[test]
fn kv_can_be_exported_and_reimported_across_the_socket() {
    let model = tiny_model_with(2, false);
    let dir = tempfile::TempDir::new().unwrap();
    let path = socket_path(dir.path(), 2);
    let server = provider_at(&path, model.store.clone());

    let mut stream = connect(&path).unwrap();
    load(&mut stream, 2, &model);
    forward(
        &mut stream,
        2,
        Batch {
            sequences: vec![Sequence {
                id: 5,
                start_position: 0,
                tokens: Some(vec![0, 1]),
                activations: None,
            }],
        },
    );

    // 先问长度，再导出；长度不符必须被拒绝。
    let engine = ReferenceEngine::new();
    let mut local = engine
        .load(&model.store, spec(&model, 0, 2, true, true))
        .unwrap();
    engine
        .forward(
            &mut local,
            Batch {
                sequences: vec![Sequence {
                    id: 5,
                    start_position: 0,
                    tokens: Some(vec![0, 1]),
                    activations: None,
                }],
            },
        )
        .unwrap();
    let expected = engine.export_kv(&local, 5).unwrap();

    let (wrong, _) = call(
        &mut stream,
        &ProviderRequest::ExportKv {
            stage_id: 2,
            sequence: 5,
            len_bytes: expected.len() as u64 + 4,
        },
        &[],
    )
    .unwrap();
    assert!(
        matches!(wrong, ProviderResponse::Error { .. }),
        "长度不符不能静默截断"
    );

    let (response, blob) = call(
        &mut stream,
        &ProviderRequest::ExportKv {
            stage_id: 2,
            sequence: 5,
            len_bytes: expected.len() as u64,
        },
        &[],
    )
    .unwrap();
    assert_eq!(
        response,
        ProviderResponse::Kv {
            len_bytes: expected.len() as u64
        }
    );
    assert_eq!(blob, expected, "提供者的 KV 布局与参考引擎一致");

    // 重新导入并继续解码：输出与未中断时相同。
    let (done, _) = call(
        &mut stream,
        &ProviderRequest::ImportKv {
            stage_id: 2,
            sequence: 5,
            len_bytes: blob.len() as u64,
        },
        &blob,
    )
    .unwrap();
    assert_eq!(done, ProviderResponse::Done);

    let continuation = Batch {
        sequences: vec![Sequence {
            id: 5,
            start_position: 2,
            tokens: Some(vec![2]),
            activations: None,
        }],
    };
    let local_out = engine.forward(&mut local, continuation.clone()).unwrap();
    let remote_out = forward(&mut stream, 2, continuation);
    assert_eq!(remote_out, local_out.sequences[0].values);

    drop(stream);
    server.join().unwrap();
}

#[test]
fn a_dead_socket_reports_a_readable_error_instead_of_hanging() {
    let dir = tempfile::TempDir::new().unwrap();
    let path = socket_path(dir.path(), 3);
    // 没有监听者：连接必须立刻失败并给出中文原因。
    let error = connect(&path).unwrap_err();
    assert!(error.to_string().contains("连接提供者失败"));
}

#[test]
fn unloading_a_stage_frees_it_for_a_reload() {
    let model = tiny_model_with(2, false);
    let dir = tempfile::TempDir::new().unwrap();
    let path = socket_path(dir.path(), 4);
    let server = provider_at(&path, model.store.clone());
    let mut stream = connect(&path).unwrap();

    load(&mut stream, 7, &model);
    // 重复加载同一个 id 必须被拒，而不是覆盖旧状态。
    let stage_spec = spec(&model, 0, 2, true, true);
    let (response, _) = call(
        &mut stream,
        &ProviderRequest::Load {
            stage_id: 7,
            model_id: stage_spec.model_id.clone(),
            config: stage_spec.config.clone(),
            layer_lo: stage_spec.layer_lo,
            layer_hi: stage_spec.layer_hi,
            holds_embed: stage_spec.holds_embed,
            holds_head: stage_spec.holds_head,
            max_context: stage_spec.max_context,
        },
        &[],
    )
    .unwrap();
    assert!(matches!(response, ProviderResponse::Error { .. }));

    let (unloaded, _) = call(&mut stream, &ProviderRequest::Unload { stage_id: 7 }, &[]).unwrap();
    assert_eq!(unloaded, ProviderResponse::Done);
    let (missing, _) = call(&mut stream, &ProviderRequest::Unload { stage_id: 7 }, &[]).unwrap();
    assert!(matches!(missing, ProviderResponse::Error { .. }));

    load(&mut stream, 7, &model);
    drop(stream);
    server.join().unwrap();
}
