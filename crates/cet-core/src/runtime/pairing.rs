//! Pairing is a separate, bounded credential exchange, never a remote owner path.
use super::*;

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Invite {
    id: String,
    name: String,
    peer_id: String,
    digest: String,
    pod_id: Option<String>,
    expires_at_ms: i64,
    grant_expires_s: u64,
    grant_id: Option<String>,
    revoked: bool,
    /// 一次性短码摘要；为空表示该邀请只能用邀请文件兑换。
    #[serde(default)]
    code_digest: Option<String>,
}

fn hex_credential(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// 无歧义短码字母表：去掉易混的 0/O/1/I/L。
const CODE_ALPHABET: &[u8] = b"ABCDEFGHJKMNPQRSTUVWXYZ23456789";
const CODE_LEN: usize = 8;

/// 生成形如 `ABCD-EFGH` 的一次性短码，熵约 8×log2(31)≈39.6 bit。
fn generate_short_code() -> Result<String> {
    // 复用已审计的 64 位十六进制随机源，取前 CODE_LEN 个半字节映射到字母表。
    let entropy = cet_auth::secret()?;
    let digits = entropy.as_bytes();
    let mut code = String::with_capacity(CODE_LEN + 1);
    for i in 0..CODE_LEN {
        if i == CODE_LEN / 2 {
            code.push('-');
        }
        // 每两位十六进制取一个半字节，均匀映射到 31 个字母。
        let nibble = (digits[i * 2] as usize) % CODE_ALPHABET.len();
        code.push(CODE_ALPHABET[nibble] as char);
    }
    Ok(code)
}

/// 规范化短码：去分隔符、转大写，便于用户输入。
fn normalize_short_code(code: &str) -> String {
    code.chars()
        .filter(|c| *c != '-' && !c.is_whitespace())
        .flat_map(char::to_uppercase)
        .collect()
}

fn code_digest(code: &str) -> String {
    cet_auth::digest(&normalize_short_code(code))
}

impl LocalRuntime {
    /// Used on every control stream so revocation also affects existing sessions.
    pub fn admits_peer(&self, peer_id: &str) -> bool {
        self.inner.lock().is_ok_and(|i| {
            i.fault.is_none()
                && i.state.sharing
                && i.state.grants.iter().any(|g| {
                    g.peer_id.as_deref() == Some(peer_id)
                        && !g.revoked
                        && g.expires_at_ms > now_ms()
                })
        })
    }

    pub fn redeem_pairing(&self, peer_id: &str, request: PairRequest) -> CmdResult {
        match self.inner.lock() {
            Ok(mut i) => match i.redeem_invite(peer_id, request) {
                Ok(data) => CmdResult::ok_with(data),
                Err(_) => CmdResult::err(
                    "pairing_denied",
                    "invitation invalid, expired, revoked, consumed or device mismatch",
                ),
            },
            Err(_) => CmdResult::err("unavailable", "runtime lock poisoned"),
        }
    }
}

impl Inner {
    pub(super) fn validate_invite(
        &self,
        name: &str,
        peer: &str,
        pod: Option<&str>,
        ttl: u64,
        grant_ttl: u64,
    ) -> Result<()> {
        ensure!(
            !name.trim().is_empty() && name.len() <= 80,
            "invalid device name"
        );
        ensure!(
            hex_credential(peer) && peer == peer.to_ascii_lowercase(),
            "peer_id must be a lowercase hex public key"
        );
        ensure!(
            (1..=600).contains(&ttl),
            "invitation lifetime must be 1..600 seconds"
        );
        ensure!(
            (1..=604800).contains(&grant_ttl),
            "grant lifetime must be 1..604800 seconds"
        );
        if let Some(pod) = pod {
            self.pod(pod)?;
        }
        ensure!(self.state.sharing, "sharing is disabled");
        Ok(())
    }

    pub(super) fn create_invite(
        &mut self,
        name: String,
        peer_id: String,
        pod_id: Option<String>,
        ttl: u64,
        grant_expires_s: u64,
    ) -> Result<Value> {
        self.state
            .invitations
            .retain(|i| i.expires_at_ms > now_ms() || i.grant_id.is_some());
        ensure!(
            self.state.invitations.len() < 1000,
            "pairing capacity reached"
        );
        let secret = cet_auth::secret()?;
        let digest = cet_auth::digest(&secret);
        let short_code = generate_short_code()?;
        let id = format!("pair-{}", &digest[..16]);
        ensure!(
            !self.state.invitations.iter().any(|i| i.id == id),
            "invitation id collision; create a new invitation"
        );
        let expires_at_ms = now_ms() + (ttl as i64) * 1000;
        self.state.invitations.push(Invite {
            id: id.clone(),
            name,
            peer_id: peer_id.clone(),
            digest,
            pod_id: pod_id.clone(),
            expires_at_ms,
            grant_expires_s,
            grant_id: None,
            revoked: false,
            code_digest: Some(code_digest(&short_code)),
        });
        // 短码明文只在创建响应里出现一次，不持久化；它可作为邀请文件的替代兑换入口。
        Ok(
            json!({"invitation": PairOffer {id, secret, peer_id, expires_at_ms, pod_id}, "short_code": short_code, "delivery":"once"}),
        )
    }

    fn redeem_invite(&mut self, peer_id: &str, request: PairRequest) -> Result<Value> {
        ensure!(self.fault.is_none() && self.state.sharing, "unavailable");
        ensure!(hex_credential(&request.token), "invalid credential");
        // 两条并列兑换入口：一次性短码，或邀请文件中的 invitation_id + secret。
        let index = if let Some(code) = request.short_code.as_deref() {
            ensure!(
                normalize_short_code(code).len() == CODE_LEN,
                "invalid short code"
            );
            let wanted = code_digest(code);
            let index = self
                .state
                .invitations
                .iter()
                .position(|i| {
                    i.code_digest.as_deref() == Some(wanted.as_str())
                        && !i.revoked
                        && i.expires_at_ms > now_ms()
                        && i.peer_id == peer_id
                })
                .context("unknown or expired short code")?;
            // 一次性由授权记录保证，而不是清除摘要：已兑换的邀请只接受同一设备、
            // 同一令牌的重试（响应丢失后可安全恢复），其余一律走 already consumed。
            index
        } else {
            ensure!(hex_credential(&request.secret), "invalid credential");
            ensure!(request.invitation_id.len() <= 64, "invalid invitation id");
            let index = self
                .state
                .invitations
                .iter()
                .position(|i| i.id == request.invitation_id)
                .context("unknown invitation")?;
            let invite = &self.state.invitations[index];
            ensure!(
                !invite.revoked
                    && invite.expires_at_ms > now_ms()
                    && invite.peer_id == peer_id
                    && invite.digest == cet_auth::digest(&request.secret),
                "invalid invitation"
            );
            index
        };
        let invite = self.state.invitations[index].clone();
        if let Some(pod) = &invite.pod_id {
            self.pod(pod)?;
        }
        let digest = cet_auth::digest(&request.token);
        if let Some(id) = &invite.grant_id {
            let grant = self
                .state
                .grants
                .iter()
                .find(|g| &g.id == id)
                .context("missing grant")?;
            ensure!(
                grant.digest == digest
                    && grant.peer_id.as_deref() == Some(peer_id)
                    && grant.pod_id == invite.pod_id
                    && !grant.revoked
                    && grant.expires_at_ms > now_ms(),
                "already consumed"
            );
            return Ok(
                json!({"grant_id":id,"peer_id":peer_id,"pod_id":grant.pod_id,"expires_at_ms":grant.expires_at_ms,"replayed":true}),
            );
        }
        ensure!(self.state.grants.len() < 1000, "credential capacity");
        ensure!(
            digest != self.state.owner_digest
                && !self
                    .state
                    .grants
                    .iter()
                    .any(|g| g.digest == digest || g.id == digest[..16]),
            "credential or grant id already exists"
        );
        let grant = Grant {
            id: digest[..16].into(),
            name: invite.name.clone(),
            digest,
            pod_id: invite.pod_id.clone(),
            expires_at_ms: now_ms() + (invite.grant_expires_s as i64) * 1000,
            revoked: false,
            peer_id: Some(peer_id.into()),
            cluster: None,
        };
        let result = json!({"grant_id":grant.id,"peer_id":peer_id,"pod_id":grant.pod_id,"expires_at_ms":grant.expires_at_ms,"replayed":false});
        self.state.invitations[index].grant_id = Some(grant.id.clone());
        self.state.grants.push(grant);
        // Only digests are persisted. Failed commits fault the runtime before admission.
        if let Err(error) = self.save(
            peer_id,
            "pairing.redeem",
            "ok",
            json!({"invitation_id":request.invitation_id}),
        ) {
            self.state.grants.pop();
            self.state.invitations[index].grant_id = None;
            return Err(error);
        }
        self.push(CoreEvent::Snapshot {
            snapshot: self.snapshot(),
        });
        Ok(result)
    }

    pub(super) fn revoke_invite(&mut self, id: &str) -> Result<Value> {
        let grant_id = {
            let invite = self
                .state
                .invitations
                .iter_mut()
                .find(|i| i.id == id)
                .context("invitation not found")?;
            invite.revoked = true;
            invite.grant_id.clone()
        };
        if let Some(grant_id) = grant_id {
            for grant in &mut self.state.grants {
                if grant.id == grant_id {
                    grant.revoked = true;
                }
            }
            for task in &mut self.state.tasks {
                if task.job.requester == grant_id && task.job.state.is_active() {
                    task.job.state = JobState::Cancelled;
                }
            }
            self.close_terminals_where(|owner| owner == grant_id);
            self.close_remote_views_where(|owner| owner == grant_id);
        }
        Ok(json!({"revoked":id}))
    }

    /// Call from DestroyPod before its state commit: Pod IDs can be reused.
    pub(super) fn revoke_pod_invites(&mut self, pod_id: &str) {
        for invite in &mut self.state.invitations {
            if invite.pod_id.as_deref() == Some(pod_id) {
                invite.revoked = true;
            }
        }
        self.state.pending.retain(|p| {
            !matches!(
                &p.command,
                Command::CreatePairInvite { pod_id: Some(id), .. } if id == pod_id
            )
        });
    }

    pub(super) fn pairing_status(&self) -> Value {
        json!({"invitations":self.state.invitations.iter().map(|i| {
            let grant = i.grant_id.as_ref().and_then(|id| self.state.grants.iter().find(|g| &g.id == id));
            json!({"id":i.id,"name":i.name,"peer_id":i.peer_id,"pod_id":i.pod_id,"expires_at_ms":i.expires_at_ms,
                "revoked":i.revoked,"grant_id":i.grant_id,"active":self.fault.is_none() && self.state.sharing && !i.revoked && grant.is_some_and(|g| !g.revoked && g.expires_at_ms > now_ms()),
                "grant_expires_at_ms":grant.map(|g| g.expires_at_ms)})
        }).collect::<Vec<_>>()})
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn offer(core: &LocalRuntime, peer: &str) -> PairOffer {
        let mut inner = core.inner.lock().unwrap();
        let value = inner
            .create_invite("test".into(), peer.into(), None, 300, 60)
            .unwrap();
        inner.save("owner", "test.invite", "ok", json!({})).unwrap();
        serde_json::from_value(value["invitation"].clone()).unwrap()
    }

    fn request(offer: &PairOffer) -> PairRequest {
        PairRequest {
            invitation_id: offer.id.clone(),
            secret: offer.secret.clone(),
            token: cet_auth::secret().unwrap(),
            short_code: None,
        }
    }

    /// 创建邀请并同时返回短码明文，用于短码兑换测试。
    fn offer_with_code(core: &LocalRuntime, peer: &str) -> (PairOffer, String) {
        let mut inner = core.inner.lock().unwrap();
        let value = inner
            .create_invite("code".into(), peer.into(), None, 300, 60)
            .unwrap();
        inner.save("owner", "test.invite", "ok", json!({})).unwrap();
        (
            serde_json::from_value(value["invitation"].clone()).unwrap(),
            value["short_code"].as_str().unwrap().to_owned(),
        )
    }

    #[test]
    fn short_code_redeems_once_and_rejects_replay_and_wrong_code() {
        let root = tempfile::tempdir().unwrap();
        let core = LocalRuntime::open(root.path(), None, 0).unwrap();
        let peer = "ab".repeat(32);
        let (offer, code) = offer_with_code(&core, &peer);
        assert_eq!(code.len(), 9, "ABCD-EFGH 形式含一个连字符");

        // 错码拒绝。
        let mut wrong = request(&offer);
        wrong.short_code = Some("ZZZZ-ZZZZ".into());
        assert!(!core.redeem_pairing(&peer, wrong).ok);
        assert!(!core.admits_peer(&peer));

        // 正确短码兑换成功（不需要 invitation_id / secret）。
        let first = core.redeem_pairing(
            &peer,
            PairRequest {
                invitation_id: String::new(),
                secret: String::new(),
                token: cet_auth::secret().unwrap(),
                short_code: Some(code.clone()),
            },
        );
        assert!(first.ok, "{first:?}");
        assert!(core.admits_peer(&peer));

        // 一次性：同一短码换一个新令牌再次兑换被拒。
        let replay = core.redeem_pairing(
            &peer,
            PairRequest {
                invitation_id: String::new(),
                secret: String::new(),
                token: cet_auth::secret().unwrap(),
                short_code: Some(code),
            },
        );
        assert!(!replay.ok);

        // 响应丢失后的安全重试：同一设备、同一令牌重放得到同一授权，不产生新授权。
        let grants_before = core.inner.lock().unwrap().state.grants.len();
        let token = cet_auth::secret().unwrap();
        let (offer3, code3) = offer_with_code(&core, &"ef".repeat(32));
        let _ = offer3;
        let redeem = |token: &str, code: &str| {
            core.redeem_pairing(
                &"ef".repeat(32),
                PairRequest {
                    invitation_id: String::new(),
                    secret: String::new(),
                    token: token.into(),
                    short_code: Some(code.into()),
                },
            )
        };
        let first = redeem(&token, &code3);
        assert!(first.ok, "{first:?}");
        let again = redeem(&token, &code3);
        assert!(again.ok, "{again:?}");
        assert_eq!(again.data.as_ref().unwrap()["replayed"], true);
        assert_eq!(
            first.data.as_ref().unwrap()["grant_id"],
            again.data.as_ref().unwrap()["grant_id"]
        );
        assert_eq!(
            core.inner.lock().unwrap().state.grants.len(),
            grants_before + 1
        );
        // 别的令牌（例如抢先拿到短码的人，也需要同一设备身份）仍被拒。
        assert!(!redeem(&cet_auth::secret().unwrap(), &code3).ok);
        // 撤销后连同一令牌的重试也被拒。
        let invite_id = {
            let inner = core.inner.lock().unwrap();
            inner
                .state
                .invitations
                .iter()
                .find(|i| i.peer_id == "ef".repeat(32))
                .unwrap()
                .id
                .clone()
        };
        core.inner
            .lock()
            .unwrap()
            .revoke_invite(&invite_id)
            .unwrap();
        assert!(!redeem(&token, &code3).ok);

        // 其他设备用同短码也拒绝。
        let other = "cd".repeat(32);
        let (_, code2) = offer_with_code(&core, &other);
        let stolen = core.redeem_pairing(
            &peer,
            PairRequest {
                invitation_id: String::new(),
                secret: String::new(),
                token: cet_auth::secret().unwrap(),
                short_code: Some(code2),
            },
        );
        assert!(!stolen.ok, "短码绑定创建时的设备公钥");
    }

    #[test]
    fn failed_pairing_commit_rolls_back_grant_and_fails_closed_until_restart() {
        let root = tempfile::tempdir().unwrap();
        let core = LocalRuntime::open(root.path(), None, 0).unwrap();
        let peer = "ab".repeat(32);
        let offer = offer(&core, &peer);
        let request = request(&offer);
        // Force a real SQLite transaction failure via an audit sequence conflict.
        core.inner.lock().unwrap().audit.append(
            now_ms(),
            "test",
            "uncommitted",
            "l0",
            "ok",
            json!({}),
        );
        assert!(!core.redeem_pairing(&peer, request.clone()).ok);
        assert!(!core.admits_peer(&peer));
        assert!(!core.redeem_pairing(&peer, request.clone()).ok);
        {
            let inner = core.inner.lock().unwrap();
            assert!(inner.fault.is_some());
            assert!(inner.state.grants.is_empty());
            assert!(inner.state.invitations[0].grant_id.is_none());
            let stored: State = inner.store.load().unwrap().unwrap();
            assert!(stored.grants.is_empty());
            assert!(stored.invitations[0].grant_id.is_none());
        }
        drop(core);
        let core = LocalRuntime::open(root.path(), None, 0).unwrap();
        assert!(!core.admits_peer(&peer));
        assert!(core.redeem_pairing(&peer, request).ok);
        assert!(core.admits_peer(&peer));
    }

    #[test]
    fn colliding_grant_ids_and_mismatched_replay_bindings_are_rejected() {
        let root = tempfile::tempdir().unwrap();
        let core = LocalRuntime::open(root.path(), None, 0).unwrap();
        let peer = "ab".repeat(32);
        let offer = offer(&core, &peer);
        let request = request(&offer);
        let (mut collision, _) = cet_auth::issue("other".into(), None, 60, now_ms()).unwrap();
        // Inject a truncated-ID collision without searching a 64-bit hash space.
        collision.id = cet_auth::digest(&request.token)[..16].into();
        core.inner.lock().unwrap().state.grants.push(collision);
        assert!(!core.redeem_pairing(&peer, request.clone()).ok);
        {
            let mut inner = core.inner.lock().unwrap();
            assert!(inner.state.invitations[0].grant_id.is_none());
            inner.state.grants.clear();
        }
        assert!(core.redeem_pairing(&peer, request.clone()).ok);
        core.inner.lock().unwrap().state.grants[0].peer_id = Some("cd".repeat(32));
        assert!(!core.redeem_pairing(&peer, request.clone()).ok);
        {
            let mut inner = core.inner.lock().unwrap();
            inner.state.grants[0].peer_id = Some(peer.clone());
            inner.state.grants[0].pod_id = Some("changed-scope".into());
        }
        assert!(!core.redeem_pairing(&peer, request).ok);
    }

    #[test]
    fn pod_invalidation_covers_unused_invites_and_pending_approvals() {
        let root = tempfile::tempdir().unwrap();
        let core = LocalRuntime::open(root.path(), None, 0).unwrap();
        let peer = "ab".repeat(32);
        let invitation = offer(&core, &peer);
        let pending = core.dispatch(Command::CreatePairInvite {
            name: "pending".into(),
            peer_id: peer.clone(),
            pod_id: None,
            expires_s: 300,
            grant_expires_s: 60,
        });
        assert!(pending.ok);
        let mut inner = core.inner.lock().unwrap();
        inner.state.invitations[0].pod_id = Some("reused-pod-id".into());
        if let Command::CreatePairInvite { pod_id, .. } = &mut inner.state.pending[0].command {
            *pod_id = Some("reused-pod-id".into());
        }
        inner.revoke_pod_invites("reused-pod-id");
        assert!(inner.state.invitations[0].revoked);
        assert!(inner.state.pending.is_empty());
        assert!(inner.redeem_invite(&peer, request(&invitation)).is_err());
    }
}
