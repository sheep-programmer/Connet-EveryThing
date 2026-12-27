//! Native-client transport. Caller IDs are preserved through QUIC for deduplication.
use anyhow::{Context, Result, ensure};
use cet_api::{ApiAction, ApiResponse, CmdResult};
use serde::Deserialize;
use std::{
    io::{BufRead, Read, Write},
    sync::{Arc, Mutex, mpsc},
    thread,
};

const WORKERS: usize = 8;
const QUEUED_REQUESTS: usize = 8;
const QUEUED_RESPONSES: usize = 8;

#[derive(Deserialize)]
struct Request {
    id: String,
    #[serde(flatten)]
    action: ApiAction,
}

pub fn serve(
    mut input: impl BufRead,
    mut output: impl Write + Send,
    invoke: impl Fn(String, ApiAction) -> CmdResult + Send + Sync,
) -> Result<()> {
    thread::scope(|scope| {
        let (requests, pending) = mpsc::sync_channel::<Request>(QUEUED_REQUESTS);
        let pending = Arc::new(Mutex::new(pending));
        let (responses, completed) = mpsc::sync_channel::<Result<Vec<u8>>>(QUEUED_RESPONSES);
        // One writer owns stdout, including partial writes and flushes. Responses
        // can finish in any order, but their JSON lines can never interleave.
        let writer = scope.spawn(move || -> Result<()> {
            for frame in completed {
                output.write_all(&frame?)?;
                output.flush()?;
            }
            Ok(())
        });
        let workers: Vec<_> = (0..WORKERS)
            .map(|_| {
                let pending = pending.clone();
                let responses = responses.clone();
                let invoke = &invoke;
                scope.spawn(move || {
                    loop {
                        // Release the receive lock before invoking: a slow audio
                        // capture must not serialize input or terminal requests.
                        let request = pending.lock().unwrap().recv();
                        let Ok(request) = request else { break };
                        let response = ApiResponse {
                            id: request.id.clone(),
                            result: invoke(request.id, request.action),
                        };
                        // Invoke each request exactly once, including failed writes.
                        if responses.send(encode_response(response)).is_err() {
                            break;
                        }
                    }
                })
            })
            .collect();
        // Only workers retain receivers. If stdout fails and workers leave, a
        // reader blocked on the bounded request queue is woken by disconnection.
        drop(pending);
        let read_result = (|| -> Result<()> {
            loop {
                let mut bytes = Vec::new();
                if Read::take(&mut input, (cet_net::MAX_FRAME + 1) as u64)
                    .read_until(b'\n', &mut bytes)?
                    == 0
                {
                    return Ok(());
                }
                ensure!(bytes.len() <= cet_net::MAX_FRAME, "bridge frame too large");
                match serde_json::from_slice::<Request>(&bytes) {
                    Ok(request) if !request.id.is_empty() && request.id.len() <= 128 => {
                        requests.send(request).context("bridge workers stopped")?;
                    }
                    _ => responses
                        .send(encode_response(ApiResponse {
                            id: String::new(),
                            result: CmdResult::err("invalid_request", "invalid bridge request"),
                        }))
                        .context("bridge writer stopped")?,
                }
            }
        })();
        // EOF or a read error stops admission, then drains accepted work and
        // responses. All threads finish before borrowed runtime/endpoint cleanup.
        drop(requests);
        drop(responses);
        let mut workers_ok = true;
        for worker in workers {
            workers_ok &= worker.join().is_ok();
        }
        // Report an actual output error before secondary channel disconnects.
        writer
            .join()
            .map_err(|_| anyhow::anyhow!("bridge writer panicked"))??;
        ensure!(workers_ok, "bridge worker panicked");
        read_result
    })
}

fn encode_response(response: ApiResponse) -> Result<Vec<u8>> {
    let mut encoded = serde_json::to_vec(&response)?;
    ensure!(
        encoded.len() < cet_net::MAX_FRAME,
        "bridge response too large"
    );
    encoded.push(b'\n');
    Ok(encoded)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        collections::HashMap,
        io,
        sync::{
            Condvar,
            atomic::{AtomicUsize, Ordering},
        },
        time::Duration,
    };

    #[derive(Default)]
    struct AudioGate {
        state: Mutex<(bool, bool)>, // audio entered, audio released
        changed: Condvar,
    }

    impl AudioGate {
        fn capture(&self) {
            let mut state = self.state.lock().unwrap();
            state.0 = true;
            self.changed.notify_all();
            drop(self.changed.wait_while(state, |state| !state.1).unwrap());
        }

        fn wait_until_capturing(&self) {
            let state = self.state.lock().unwrap();
            drop(self.changed.wait_while(state, |state| !state.0).unwrap());
        }

        fn release(&self) {
            self.state.lock().unwrap().1 = true;
            self.changed.notify_all();
        }
    }

    struct ObservedWriter {
        bytes: Arc<Mutex<Vec<u8>>>,
        audio: Arc<AudioGate>,
        input_written: mpsc::SyncSender<()>,
        notified: bool,
    }

    impl Write for ObservedWriter {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            // Exercise real partial writes; a response is not observable until
            // all its bytes and terminating newline have actually been written.
            let count = bytes.len().min(7);
            self.bytes
                .lock()
                .unwrap()
                .extend_from_slice(&bytes[..count]);
            Ok(count)
        }

        fn flush(&mut self) -> std::io::Result<()> {
            let bytes = self.bytes.lock().unwrap();
            let last = bytes
                .split(|byte| *byte == b'\n')
                .rfind(|line| !line.is_empty());
            let input = last
                .and_then(|line| serde_json::from_slice::<serde_json::Value>(line).ok())
                .is_some_and(|value| value["id"] == "input");
            if input && !self.notified {
                assert_eq!(bytes.last(), Some(&b'\n'));
                self.notified = true;
                // Only the actual writer releases audio during a successful
                // run. Merely starting/finishing the input callback is not enough.
                self.audio.release();
                self.input_written.send(()).unwrap();
            }
            Ok(())
        }
    }

    #[test]
    fn input_is_written_before_gated_audio_finishes() {
        let input = concat!(
            "{\"id\":\"audio\",\"op\":\"query\",\"query\":{\"type\":\"remote_view_audio\",\"request\":{\"session_id\":\"view-1\",\"seconds\":1}}}\n",
            "{\"id\":\"input\",\"op\":\"command\",\"command\":{\"type\":\"remote_input\",\"request\":{\"session_id\":\"view-1\",\"events\":[{\"type\":\"mouse_move\",\"x\":0.5,\"y\":0.5}]}}}\n",
        );
        let audio = Arc::new(AudioGate::default());
        let bytes = Arc::new(Mutex::new(Vec::new()));
        let (written, observed) = mpsc::sync_channel(1);
        let writer = ObservedWriter {
            bytes: bytes.clone(),
            audio: audio.clone(),
            input_written: written,
            notified: false,
        };
        std::thread::scope(|scope| {
            let serving = scope.spawn(|| {
                serve(input.as_bytes(), writer, |id, action| {
                    match id.as_str() {
                        "audio" => {
                            assert!(matches!(
                                action,
                                ApiAction::Query {
                                    query: cet_api::Query::RemoteViewAudio { .. }
                                }
                            ));
                            audio.capture();
                        }
                        "input" => {
                            assert!(matches!(
                                action,
                                ApiAction::Command {
                                    command: cet_api::Command::RemoteInput { .. }
                                }
                            ));
                            audio.wait_until_capturing();
                        }
                        _ => panic!("unexpected request"),
                    }
                    CmdResult::ok()
                })
            });
            // This deadline is only a deadlock watchdog for the old serial
            // implementation. Success/order is established by the writer event,
            // not by comparing elapsed time or sleeping.
            let input_flushed = observed.recv_timeout(Duration::from_secs(5)).is_ok();
            if !input_flushed {
                audio.release();
            } // let a RED run join cleanly
            let result = serving.join().unwrap();
            assert!(
                input_flushed,
                "input response must be written while audio is still gated"
            );
            result.unwrap();
        });
        let bytes = bytes.lock().unwrap();
        let ids: Vec<_> = bytes
            .split(|byte| *byte == b'\n')
            .filter(|line| !line.is_empty())
            .map(|line| serde_json::from_slice::<serde_json::Value>(line).unwrap()["id"].clone())
            .collect();
        assert_eq!(ids, ["input", "audio"]);
    }

    #[derive(Default)]
    struct PartialWriter(Vec<u8>);

    impl Write for PartialWriter {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            let count = bytes.len().min(3);
            self.0.extend_from_slice(&bytes[..count]);
            thread::yield_now();
            Ok(count)
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn bounded_workers_drain_eof_without_interleaving_or_replaying_failed_writes() {
        let input = (0..48)
            .map(|id| format!(
                "{{\"id\":\"{id}\",\"op\":\"command\",\"command\":{{\"type\":\"remote_input\",\"request\":{{\"session_id\":\"view-1\",\"events\":[{{\"type\":\"mouse_move\",\"x\":0.5,\"y\":0.5}}]}}}}}}"
            ))
            .collect::<Vec<_>>()
            .join("\n"); // EOF also terminates a final line without a newline.
        let counts: Vec<_> = (0..48).map(|_| AtomicUsize::new(0)).collect();
        let active = AtomicUsize::new(0);
        let peak = AtomicUsize::new(0);
        let gate = (Mutex::new(false), Condvar::new());
        let (started, observed) = mpsc::channel();
        let mut output = PartialWriter::default();
        thread::scope(|scope| {
            let serving = scope.spawn(|| {
                serve(input.as_bytes(), &mut output, |id, _| {
                    let index: usize = id.parse().unwrap();
                    counts[index].fetch_add(1, Ordering::SeqCst);
                    let now = active.fetch_add(1, Ordering::SeqCst) + 1;
                    peak.fetch_max(now, Ordering::SeqCst);
                    started.send(()).unwrap();
                    let released = gate.0.lock().unwrap();
                    drop(gate.1.wait_while(released, |released| !*released).unwrap());
                    active.fetch_sub(1, Ordering::SeqCst);
                    if index.is_multiple_of(3) {
                        CmdResult::err("transport", "write result unknown")
                    } else {
                        CmdResult::ok_with(serde_json::json!({
                            "index": index, "text": "line\n\"quote\""
                        }))
                    }
                })
            });
            let mut entered = 0;
            for _ in 0..8 {
                if observed.recv_timeout(Duration::from_secs(5)).is_err() {
                    break;
                }
                entered += 1;
            }
            *gate.0.lock().unwrap() = true;
            gate.1.notify_all();
            serving.join().unwrap().unwrap();
            assert_eq!(entered, 8, "audio cannot occupy the only worker");
        });
        assert_eq!(active.load(Ordering::SeqCst), 0);
        assert_eq!(peak.load(Ordering::SeqCst), 8);
        assert!(counts.iter().all(|count| count.load(Ordering::SeqCst) == 1));
        assert_eq!(output.0.last(), Some(&b'\n'));
        let mut results = HashMap::new();
        for line in output
            .0
            .split(|byte| *byte == b'\n')
            .filter(|line| !line.is_empty())
        {
            let response: ApiResponse = serde_json::from_slice(line).unwrap();
            assert!(results.insert(response.id, response.result).is_none());
        }
        assert_eq!(results.len(), 48);
        for index in 0usize..48 {
            let result = &results[&index.to_string()];
            if index.is_multiple_of(3) {
                assert_eq!(result.error.as_ref().unwrap().code, "transport");
                assert!(!result.ok);
            } else {
                assert!(result.ok);
                assert_eq!(result.data.as_ref().unwrap()["index"], index);
                assert_eq!(result.data.as_ref().unwrap()["text"], "line\n\"quote\"");
            }
        }
    }

    #[test]
    fn invalid_ids_are_rejected_without_dispatch() {
        let input = ["".to_owned(), "x".repeat(129)]
            .into_iter()
            .map(|id| {
                serde_json::json!({
                    "id": id, "op": "query", "query": {"type": "workspace"}
                })
                .to_string()
            })
            .collect::<Vec<_>>()
            .join("\n");
        let mut output = Vec::new();
        serve(input.as_bytes(), &mut output, |_, _| {
            panic!("invalid id dispatched")
        })
        .unwrap();
        let responses: Vec<ApiResponse> = output
            .split(|byte| *byte == b'\n')
            .filter(|line| !line.is_empty())
            .map(|line| serde_json::from_slice(line).unwrap())
            .collect();
        assert_eq!(responses.len(), 2);
        for response in responses {
            assert_eq!(response.id, "");
            assert_eq!(response.result.error.unwrap().code, "invalid_request");
        }
    }

    #[test]
    fn frame_limits_include_the_terminating_newline() {
        let mut input = br#"{"id":"limit","op":"query","query":{"type":"workspace"}}"#.to_vec();
        input.resize(cet_net::MAX_FRAME - 1, b' ');
        input.push(b'\n');
        // Hand-derived wire envelope; allow exactly MAX_FRAME including newline.
        let padding = cet_net::MAX_FRAME - br#"{"id":"limit","ok":true,"data":""}"#.len() - 1;
        let mut output = Vec::new();
        serve(input.as_slice(), &mut output, |_, _| {
            CmdResult::ok_with(serde_json::Value::String("x".repeat(padding)))
        })
        .unwrap();
        assert_eq!(output.len(), cet_net::MAX_FRAME);
        assert_eq!(output.last(), Some(&b'\n'));
        let response: ApiResponse = serde_json::from_slice(&output).unwrap();
        assert_eq!(response.id, "limit");

        let mut oversized_output = Vec::new();
        let error = serve(input.as_slice(), &mut oversized_output, |_, _| {
            CmdResult::ok_with(serde_json::Value::String("x".repeat(padding + 1)))
        })
        .unwrap_err();
        assert!(error.to_string().contains("bridge response too large"));
        assert!(
            oversized_output.is_empty(),
            "reject before writing a partial frame"
        );
    }

    struct FailingRead(io::Cursor<Vec<u8>>);

    impl Read for FailingRead {
        fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
            match self.0.read(bytes)? {
                0 => Err(io::Error::other("injected input failure")),
                count => Ok(count),
            }
        }
    }

    #[test]
    fn input_failure_still_drains_accepted_work() {
        let input = io::BufReader::new(FailingRead(io::Cursor::new(
            b"{\"id\":\"accepted\",\"op\":\"query\",\"query\":{\"type\":\"workspace\"}}\n".to_vec(),
        )));
        let mut output = Vec::new();
        let error = serve(input, &mut output, |_, _| CmdResult::ok()).unwrap_err();
        assert_eq!(error.to_string(), "injected input failure");
        let response: ApiResponse = serde_json::from_slice(&output).unwrap();
        assert_eq!(response.id, "accepted");
        assert!(response.result.ok);
    }

    struct BrokenWriter;

    impl Write for BrokenWriter {
        fn write(&mut self, _: &[u8]) -> io::Result<usize> {
            Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "injected output failure",
            ))
        }

        fn flush(&mut self) -> io::Result<()> {
            unreachable!()
        }
    }

    #[test]
    fn output_failure_disconnects_queues_and_joins_workers() {
        let input = (0..64)
            .map(|id| {
                format!(
                    "{{\"id\":\"{id}\",\"op\":\"query\",\"query\":{{\"type\":\"workspace\"}}}}\n"
                )
            })
            .collect::<String>();
        let counts: Vec<_> = (0..64).map(|_| AtomicUsize::new(0)).collect();
        let error = serve(input.as_bytes(), BrokenWriter, |id, _| {
            counts[id.parse::<usize>().unwrap()].fetch_add(1, Ordering::SeqCst);
            CmdResult::ok()
        })
        .unwrap_err();
        assert_eq!(
            error.downcast_ref::<io::Error>().unwrap().kind(),
            io::ErrorKind::BrokenPipe
        );
        assert!(counts.iter().all(|count| count.load(Ordering::SeqCst) <= 1));
    }

    #[test]
    fn worker_panic_is_joined_and_reported_without_replaying() {
        let invoked = AtomicUsize::new(0);
        let mut output = Vec::new();
        let error = serve(
            &b"{\"id\":\"panic\",\"op\":\"query\",\"query\":{\"type\":\"workspace\"}}\n"[..],
            &mut output,
            |_, _| {
                invoked.fetch_add(1, Ordering::SeqCst);
                panic!("injected worker panic");
            },
        )
        .unwrap_err();
        assert_eq!(invoked.load(Ordering::SeqCst), 1);
        assert_eq!(error.to_string(), "bridge worker panicked");
        assert!(output.is_empty());
    }

    #[test]
    fn preserves_ids_and_rejects_malformed_or_oversized_input() {
        let mut output = vec![];
        serve(
            &b"bad\n{\"id\":\"stable\",\"op\":\"query\",\"query\":{\"type\":\"workspace\"}}\n"[..],
            &mut output,
            |id, _| {
                assert_eq!(id, "stable");
                CmdResult::ok_with(serde_json::json!({"ready":true}))
            },
        )
        .unwrap();
        let lines: Vec<serde_json::Value> = output
            .split(|b| *b == b'\n')
            .filter(|b| !b.is_empty())
            .map(|b| serde_json::from_slice(b).unwrap())
            .collect();
        assert_eq!(lines[0]["ok"], false);
        assert_eq!(lines[1]["id"], "stable");
        assert_eq!(lines[1]["data"]["ready"], true);
        assert!(
            serve(
                &vec![b'x'; cet_net::MAX_FRAME + 1][..],
                vec![],
                |_, _| panic!()
            )
            .is_err()
        );
    }
}
