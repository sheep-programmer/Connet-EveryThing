use cet_api::*;
use cet_core::LocalRuntime;
use serde_json::{Value, json};

fn approved(core: &LocalRuntime, command: Command) -> Value {
    let request = core.dispatch(command);
    assert!(request.ok, "{request:?}");
    let response = core.dispatch(Command::Approve {
        id: request.data.unwrap()["approval_id"]
            .as_str()
            .unwrap()
            .into(),
    });
    assert!(response.ok, "{response:?}");
    response.data.unwrap()
}
fn invite(core: &LocalRuntime, peer: &str, pod_id: Option<String>, ttl: u64) -> PairOffer {
    serde_json::from_value(
        approved(
            core,
            Command::CreatePairInvite {
                name: "paired worker".into(),
                peer_id: peer.into(),
                pod_id,
                expires_s: ttl,
                grant_expires_s: 60,
            },
        )["invitation"]
            .clone(),
    )
    .unwrap()
}
fn request(offer: &PairOffer) -> PairRequest {
    PairRequest {
        invitation_id: offer.id.clone(),
        secret: offer.secret.clone(),
        token: cet_auth::secret().unwrap(),
        short_code: None,
    }
}
fn query(core: &LocalRuntime, token: &str, peer: &str, query: Query) -> CmdResult {
    core.handle_from_peer(
        ApiRequest {
            id: "query".into(),
            token: token.into(),
            action: ApiAction::Query { query },
        },
        peer,
    )
    .result
}

#[test]
fn pairing_is_scoped_bound_idempotent_durable_and_revocable() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "ab".repeat(32);
    let other = "cd".repeat(32);
    let pod = approved(
        &core,
        Command::CreatePod {
            node_id: core.snapshot().nodes[0].id.clone(),
            name: "paired".into(),
            location: "managed".into(),
            tier: IsolationTier::T1,
            quota_gb: 1.,
            net: NetPolicy::None,
        },
    )["pod_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let offer = invite(&core, &peer, Some(pod.clone()), 300);
    let req = request(&offer);
    assert!(!core.admits_peer(&peer));
    assert!(!core.redeem_pairing(&other, req.clone()).ok);
    let mut wrong = req.clone();
    wrong.secret = cet_auth::secret().unwrap();
    assert!(!core.redeem_pairing(&peer, wrong).ok);
    let redeemed = core.redeem_pairing(&peer, req.clone());
    assert!(redeemed.ok);
    assert!(!redeemed.data.unwrap()["replayed"].as_bool().unwrap());
    assert!(core.admits_peer(&peer));
    assert!(!core.admits_peer(&other));
    assert_eq!(
        query(&core, &req.token, &other, Query::Workspace)
            .error
            .unwrap()
            .code,
        "forbidden"
    );
    assert!(
        query(
            &core,
            &req.token,
            &peer,
            Query::Files {
                pod_id: pod.clone(),
                path: String::new()
            }
        )
        .ok
    );
    assert!(
        !query(
            &core,
            &req.token,
            &peer,
            Query::Files {
                pod_id: "other".into(),
                path: String::new()
            }
        )
        .ok
    );
    assert!(!query(&core, &req.token, &peer, Query::Pairings).ok);
    assert!(!query(&core, &req.token, &peer, Query::Info).ok);
    let mut changed = req.clone();
    changed.token = cet_auth::secret().unwrap();
    assert!(!core.redeem_pairing(&peer, changed).ok);
    let replay = core.redeem_pairing(&peer, req.clone());
    assert!(replay.ok);
    assert_eq!(replay.data.unwrap()["replayed"], true);
    let status = core.query(Query::Pairings).data.unwrap();
    assert_eq!(status["invitations"][0]["active"], true);
    assert!(!status.to_string().contains(&offer.secret));
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert!(core.admits_peer(&peer));
    assert!(core.redeem_pairing(&peer, req.clone()).ok);
    assert!(core.dispatch(Command::RecallAll).ok);
    assert!(!core.admits_peer(&peer));
    assert!(!core.redeem_pairing(&peer, req.clone()).ok);
    assert!(core.dispatch(Command::ResumeSharing).ok);
    assert!(core.dispatch(Command::RevokePairInvite { id: offer.id }).ok);
    assert!(!core.admits_peer(&peer));
    assert!(!core.redeem_pairing(&peer, req.clone()).ok);
    assert!(!query(&core, &req.token, &peer, Query::Workspace).ok);
    let audit = core
        .query(Query::Audit {
            after: 0,
            limit: 1000,
        })
        .data
        .unwrap();
    assert_eq!(audit["verified"], true);
    for operation in ["create_pair_invite", "pairing.redeem", "revoke_pair_invite"] {
        let records: Vec<_> = audit["records"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|record| record["operation"] == operation)
            .collect();
        assert!(!records.is_empty(), "missing audit for {operation}");
        assert!(records.iter().all(|record| record["risk"] == "l4"));
    }
    drop(core);
    // Persisted SQLite pages must contain no redeemed bearer or invitation secret.
    let db = std::fs::read(root.path().join("state.db")).unwrap();
    for secret in [offer.secret, req.token] {
        assert!(!db.windows(secret.len()).any(|w| w == secret.as_bytes()));
    }
}

#[test]
fn invitations_require_owner_approval_and_expire_without_granting_access() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "ab".repeat(32);
    let owner = std::fs::read_to_string(root.path().join("owner.token")).unwrap();
    let command = Command::CreatePairInvite {
        name: "test".into(),
        peer_id: peer.clone(),
        pod_id: None,
        expires_s: 1,
        grant_expires_s: 60,
    };
    let pending = core.dispatch(command.clone());
    assert_eq!(pending.data.unwrap()["status"], "pending_approval");
    assert!(
        core.query(Query::Pairings).data.unwrap()["invitations"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert!(
        !core
            .handle_from_peer(
                ApiRequest {
                    id: "remote-owner".into(),
                    token: owner,
                    action: ApiAction::Command { command }
                },
                &peer
            )
            .result
            .ok
    );
    let offer = invite(&core, &peer, None, 1);
    std::thread::sleep(std::time::Duration::from_millis(1050));
    assert!(!core.redeem_pairing(&peer, request(&offer)).ok);
    assert!(!core.admits_peer(&peer));
    let bad = core.dispatch(serde_json::from_value(json!({"type":"create_pair_invite","name":"x","peer_id":"not-a-public-key","pod_id":null,"expires_s":600,"grant_expires_s":60})).unwrap());
    assert!(!bad.ok);
}

#[test]
fn credential_reuse_and_overlapping_invitation_revocation_do_not_cross_grants() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "ab".repeat(32);
    let first = invite(&core, &peer, None, 300);
    let second = invite(&core, &peer, None, 300);
    let first_request = request(&first);
    let mut second_request = request(&second);
    let owner = std::fs::read_to_string(root.path().join("owner.token")).unwrap();
    second_request.token = owner;
    assert!(!core.redeem_pairing(&peer, second_request.clone()).ok);
    assert!(core.redeem_pairing(&peer, first_request.clone()).ok);
    second_request.token = first_request.token.clone();
    assert!(!core.redeem_pairing(&peer, second_request.clone()).ok);
    assert!(core.dispatch(Command::RevokePairInvite { id: first.id }).ok);
    // Revoked credentials are tombstoned, never reassigned to another invitation.
    assert!(!core.redeem_pairing(&peer, second_request.clone()).ok);
    second_request.token = cet_auth::secret().unwrap();
    assert!(core.redeem_pairing(&peer, second_request.clone()).ok);
    assert!(core.admits_peer(&peer));
    assert!(!query(&core, &first_request.token, &peer, Query::Workspace).ok);
    assert!(query(&core, &second_request.token, &peer, Query::Workspace).ok);
    let third = invite(&core, &peer, None, 300);
    assert!(
        core.dispatch(Command::RevokePairInvite {
            id: third.id.clone()
        })
        .ok
    );
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert!(!core.redeem_pairing(&peer, request(&third)).ok);
    assert!(core.admits_peer(&peer));
    assert!(
        core.dispatch(Command::RevokePairInvite { id: second.id })
            .ok
    );
    assert!(!core.admits_peer(&peer));
}

#[test]
fn owner_token_is_never_used_for_remote_cluster_calls() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "ab".repeat(32);
    let owner = std::fs::read_to_string(root.path().join("owner.token")).unwrap();
    let response = core.handle_from_peer(
        ApiRequest {
            id: "remote-cluster-owner".into(),
            token: owner,
            action: ApiAction::Command {
                command: Command::ClusterPlan {
                    model_id: "model".into(),
                    sensitivity: "private".into(),
                    devices: Vec::new(),
                    cuts: None,
                },
            },
        },
        &peer,
    );
    assert_eq!(response.result.error.unwrap().code, "forbidden");
}

#[test]
fn concurrent_redemptions_choose_exactly_one_saved_credential() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "ab".repeat(32);
    let offer = invite(&core, &peer, None, 300);
    let requests: Vec<_> = (0..8).map(|_| request(&offer)).collect();
    let barrier = std::sync::Barrier::new(requests.len());
    let results = std::thread::scope(|scope| {
        let handles: Vec<_> = requests
            .iter()
            .map(|request| {
                let core = &core;
                let peer = &peer;
                let barrier = &barrier;
                scope.spawn(move || {
                    barrier.wait();
                    core.redeem_pairing(peer, request.clone()).ok
                })
            })
            .collect();
        handles
            .into_iter()
            .map(|h| h.join().unwrap())
            .collect::<Vec<_>>()
    });
    assert_eq!(results.iter().filter(|ok| **ok).count(), 1);
    for (request, succeeded) in requests.iter().zip(results) {
        assert_eq!(core.redeem_pairing(&peer, request.clone()).ok, succeeded);
        assert_eq!(
            query(&core, &request.token, &peer, Query::Workspace).ok,
            succeeded
        );
    }
}

#[test]
fn expired_grants_cannot_replay_or_reenter_admission() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "ab".repeat(32);
    let offer: PairOffer = serde_json::from_value(
        approved(
            &core,
            Command::CreatePairInvite {
                name: "short grant".into(),
                peer_id: peer.clone(),
                pod_id: None,
                expires_s: 300,
                grant_expires_s: 1,
            },
        )["invitation"]
            .clone(),
    )
    .unwrap();
    let request = request(&offer);
    assert!(core.redeem_pairing(&peer, request.clone()).ok);
    std::thread::sleep(std::time::Duration::from_millis(1050));
    assert!(!core.admits_peer(&peer));
    assert!(!core.redeem_pairing(&peer, request.clone()).ok);
    assert!(!query(&core, &request.token, &peer, Query::Workspace).ok);
    assert_eq!(
        core.query(Query::Pairings).data.unwrap()["invitations"][0]["active"],
        false
    );
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert!(!core.admits_peer(&peer));
    assert!(!core.redeem_pairing(&peer, request).ok);
}

#[test]
fn recreated_pods_do_not_inherit_unused_invites_or_pending_pairing_approvals() {
    let root = tempfile::tempdir().unwrap();
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    let peer = "ab".repeat(32);
    let create = Command::CreatePod {
        node_id: core.snapshot().nodes[0].id.clone(),
        name: "reusable".into(),
        location: "managed".into(),
        tier: IsolationTier::T1,
        quota_gb: 1.,
        net: NetPolicy::None,
    };
    let pod = approved(&core, create.clone())["pod_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let unused = invite(&core, &peer, Some(pod.clone()), 300);
    let used = invite(&core, &peer, Some(pod.clone()), 300);
    let used_request = request(&used);
    assert!(core.redeem_pairing(&peer, used_request.clone()).ok);
    let pending = core
        .dispatch(Command::CreatePairInvite {
            name: "pending".into(),
            peer_id: peer.clone(),
            pod_id: Some(pod.clone()),
            expires_s: 300,
            grant_expires_s: 60,
        })
        .data
        .unwrap()["approval_id"]
        .as_str()
        .unwrap()
        .to_owned();
    approved(
        &core,
        Command::DestroyPod {
            pod_id: pod.clone(),
        },
    );
    assert!(!core.admits_peer(&peer));
    assert_eq!(approved(&core, create)["pod_id"], pod);
    assert!(!core.dispatch(Command::Approve { id: pending }).ok);
    assert!(!core.redeem_pairing(&peer, request(&unused)).ok);
    assert!(!core.redeem_pairing(&peer, used_request.clone()).ok);
    assert!(!query(&core, &used_request.token, &peer, Query::Workspace).ok);
    drop(core);
    let core = LocalRuntime::open(root.path(), None, 0).unwrap();
    assert!(!core.redeem_pairing(&peer, request(&unused)).ok);
    assert!(!core.admits_peer(&peer));
    let fresh = invite(&core, &peer, Some(pod), 300);
    assert!(core.redeem_pairing(&peer, request(&fresh)).ok);
}
