use crate::frame::RunId;
use cet_net::EndpointId;
use std::collections::HashMap;
use std::sync::Mutex;

pub const MAX_GRANT_TTL_MS: i64 = 8 * 60 * 60 * 1000;
pub const MAX_RUNS_PER_DEVICE: usize = 64;
pub const CLOCK_SKEW_MS: i64 = 5_000;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PeerRole {
    Coordinator,
    Upstream,
    Downstream,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct FabricGrant {
    pub run: RunId,
    pub stage: u16,
    pub coordinator: EndpointId,
    pub upstream: Option<EndpointId>,
    pub downstream: Option<EndpointId>,
    pub issued_at_ms: i64,
    pub expires_at_ms: i64,
    pub max_bytes_per_s: Option<u64>,
    pub max_memory_bytes: u64,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum GrantError {
    TtlTooLong,
    InvalidLifetime,
    AlreadyIssued,
    TableFull,
    Unknown,
    Expired,
    NotYetValid,
    NotPermitted,
}

#[derive(Debug, Default)]
pub struct GrantTable {
    grants: Mutex<HashMap<(RunId, u16), FabricGrant>>,
}

impl GrantTable {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn issue(&self, g: FabricGrant, now_ms: i64) -> Result<(), GrantError> {
        if g.expires_at_ms <= g.issued_at_ms {
            return Err(GrantError::InvalidLifetime);
        }
        if g.expires_at_ms.saturating_sub(g.issued_at_ms) > MAX_GRANT_TTL_MS
            || g.expires_at_ms <= now_ms
        {
            return Err(GrantError::TtlTooLong);
        }
        let mut grants = self.grants.lock().expect("grant table mutex poisoned");
        grants.retain(|_, grant| now_ms < grant.expires_at_ms);
        if grants.contains_key(&(g.run, g.stage)) {
            return Err(GrantError::AlreadyIssued);
        }
        if grants.len() >= MAX_RUNS_PER_DEVICE {
            return Err(GrantError::TableFull);
        }
        grants.insert((g.run, g.stage), g);
        Ok(())
    }

    fn check(
        grant: &FabricGrant,
        peer: &EndpointId,
        role: PeerRole,
        now_ms: i64,
    ) -> Result<FabricGrant, GrantError> {
        if grant.expires_at_ms <= grant.issued_at_ms {
            return Err(GrantError::InvalidLifetime);
        }
        if now_ms >= grant.expires_at_ms {
            return Err(GrantError::Expired);
        }
        if now_ms < grant.issued_at_ms.saturating_sub(CLOCK_SKEW_MS) {
            return Err(GrantError::NotYetValid);
        }
        let permitted = match role {
            PeerRole::Coordinator => &grant.coordinator == peer,
            PeerRole::Upstream => grant.upstream.as_ref() == Some(peer),
            PeerRole::Downstream => grant.downstream.as_ref() == Some(peer),
        };
        if permitted {
            Ok(grant.clone())
        } else {
            Err(GrantError::NotPermitted)
        }
    }

    pub fn authorize_stage(
        &self,
        run: &RunId,
        stage: u16,
        peer: &EndpointId,
        role: PeerRole,
        now_ms: i64,
    ) -> Result<FabricGrant, GrantError> {
        let grants = self.grants.lock().expect("grant table mutex poisoned");
        let grant = grants.get(&(*run, stage)).ok_or(GrantError::Unknown)?;
        Self::check(grant, peer, role, now_ms)
    }

    pub fn authorize(
        &self,
        run: &RunId,
        peer: &EndpointId,
        role: PeerRole,
        now_ms: i64,
    ) -> Result<FabricGrant, GrantError> {
        let grants = self.grants.lock().expect("grant table mutex poisoned");
        let grant = grants
            .values()
            .find(|grant| &grant.run == run)
            .ok_or(GrantError::Unknown)?;
        Self::check(grant, peer, role, now_ms)
    }

    pub fn revoke_stage(&self, run: &RunId, stage: u16) -> bool {
        self.grants
            .lock()
            .expect("grant table mutex poisoned")
            .remove(&(*run, stage))
            .is_some()
    }

    pub fn revoke(&self, run: &RunId) -> bool {
        let mut grants = self.grants.lock().expect("grant table mutex poisoned");
        let previous = grants.len();
        grants.retain(|(candidate, _), _| candidate != run);
        grants.len() != previous
    }

    pub fn revoke_all(&self) -> usize {
        let mut grants = self.grants.lock().expect("grant table mutex poisoned");
        let count = grants.len();
        grants.clear();
        count
    }

    pub fn active(&self, now_ms: i64) -> Vec<FabricGrant> {
        self.grants
            .lock()
            .expect("grant table mutex poisoned")
            .values()
            .filter(|grant| now_ms < grant.expires_at_ms)
            .cloned()
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cet_net::SecretKey;

    fn endpoint() -> EndpointId {
        SecretKey::generate().public()
    }

    fn grant(
        run: u8,
        coordinator: EndpointId,
        upstream: EndpointId,
        downstream: EndpointId,
    ) -> FabricGrant {
        FabricGrant {
            run: RunId([run; 16]),
            stage: 0,
            coordinator,
            upstream: Some(upstream),
            downstream: Some(downstream),
            issued_at_ms: 10_000,
            expires_at_ms: 20_000,
            max_bytes_per_s: None,
            max_memory_bytes: 64 * 1024 * 1024,
        }
    }

    #[test]
    fn ttl_over_eight_hours_is_rejected() {
        let table = GrantTable::new();
        let mut g = grant(1, endpoint(), endpoint(), endpoint());
        g.expires_at_ms = g.issued_at_ms + MAX_GRANT_TTL_MS;
        table.issue(g.clone(), 0).unwrap();
        g.run = RunId([2; 16]);
        g.expires_at_ms += 1;
        assert_eq!(table.issue(g, 0), Err(GrantError::TtlTooLong));
    }

    #[test]
    fn upstream_downstream_and_coordinator_are_authorized_only_in_their_own_role() {
        let table = GrantTable::new();
        let (coordinator, upstream, downstream) = (endpoint(), endpoint(), endpoint());
        let g = grant(1, coordinator, upstream, downstream);
        table.issue(g.clone(), 0).unwrap();
        assert_eq!(
            table
                .authorize(&g.run, &coordinator, PeerRole::Coordinator, 10_000)
                .unwrap(),
            g
        );
        assert_eq!(
            table
                .authorize(&g.run, &upstream, PeerRole::Upstream, 10_000)
                .unwrap(),
            g
        );
        assert_eq!(
            table
                .authorize(&g.run, &downstream, PeerRole::Downstream, 10_000)
                .unwrap(),
            g
        );
    }

    #[test]
    fn a_stranger_and_a_wrong_role_are_not_permitted() {
        let table = GrantTable::new();
        let (coordinator, upstream, downstream) = (endpoint(), endpoint(), endpoint());
        let g = grant(1, coordinator, upstream, downstream);
        table.issue(g.clone(), 0).unwrap();
        assert_eq!(
            table.authorize(&g.run, &endpoint(), PeerRole::Coordinator, 10_000),
            Err(GrantError::NotPermitted)
        );
        assert_eq!(
            table.authorize(&g.run, &coordinator, PeerRole::Upstream, 10_000),
            Err(GrantError::NotPermitted)
        );
        let mut only_coordinator = grant(2, coordinator, upstream, downstream);
        only_coordinator.upstream = None;
        only_coordinator.downstream = None;
        table.issue(only_coordinator.clone(), 0).unwrap();
        assert_eq!(
            table.authorize(&only_coordinator.run, &upstream, PeerRole::Upstream, 10_000),
            Err(GrantError::NotPermitted)
        );
        assert_eq!(
            table.authorize(
                &only_coordinator.run,
                &downstream,
                PeerRole::Downstream,
                10_000
            ),
            Err(GrantError::NotPermitted)
        );
    }

    #[test]
    fn expiry_is_exclusive_at_the_boundary() {
        let table = GrantTable::new();
        let g = grant(1, endpoint(), endpoint(), endpoint());
        table.issue(g.clone(), 0).unwrap();
        assert_eq!(
            table.authorize(
                &g.run,
                &g.coordinator,
                PeerRole::Coordinator,
                g.expires_at_ms
            ),
            Err(GrantError::Expired)
        );
    }

    #[test]
    fn a_clock_that_jumped_far_backwards_is_not_yet_valid_but_small_skew_is_tolerated() {
        let table = GrantTable::new();
        let g = grant(1, endpoint(), endpoint(), endpoint());
        table.issue(g.clone(), 0).unwrap();
        assert_eq!(
            table.authorize(
                &g.run,
                &g.coordinator,
                PeerRole::Coordinator,
                g.issued_at_ms - 10_000
            ),
            Err(GrantError::NotYetValid)
        );
        assert!(
            table
                .authorize(
                    &g.run,
                    &g.coordinator,
                    PeerRole::Coordinator,
                    g.issued_at_ms - 1_000
                )
                .is_ok()
        );
    }

    #[test]
    fn a_clock_that_jumped_forward_past_expiry_expires_the_grant() {
        let table = GrantTable::new();
        let g = grant(1, endpoint(), endpoint(), endpoint());
        table.issue(g.clone(), 0).unwrap();
        assert_eq!(
            table.authorize(
                &g.run,
                &g.coordinator,
                PeerRole::Coordinator,
                g.expires_at_ms + 100_000
            ),
            Err(GrantError::Expired)
        );
    }

    #[test]
    fn revoke_and_revoke_all() {
        let table = GrantTable::new();
        let g = grant(1, endpoint(), endpoint(), endpoint());
        table.issue(g.clone(), 0).unwrap();
        assert!(table.revoke(&g.run));
        assert!(!table.revoke(&g.run));
        assert_eq!(
            table.authorize(&g.run, &g.coordinator, PeerRole::Coordinator, 10_000),
            Err(GrantError::Unknown)
        );
        table.issue(g.clone(), 0).unwrap();
        let mut second = g;
        second.run = RunId([2; 16]);
        table.issue(second, 0).unwrap();
        assert_eq!(table.revoke_all(), 2);
        assert!(table.active(10_000).is_empty());
    }

    #[test]
    fn a_grant_whose_expiry_precedes_issuance_is_never_valid() {
        let table = GrantTable::new();
        let mut g = grant(1, endpoint(), endpoint(), endpoint());
        g.issued_at_ms = 10_000;
        g.expires_at_ms = 9_000;
        assert_eq!(table.issue(g.clone(), 0), Err(GrantError::InvalidLifetime));
        for now in [0, 5_000, 9_000, 10_000] {
            assert_eq!(
                table.authorize(&g.run, &g.coordinator, PeerRole::Coordinator, now),
                Err(GrantError::Unknown)
            );
        }
    }

    #[test]
    fn expired_grants_do_not_consume_the_running_capacity() {
        let table = GrantTable::new();
        for run in 0..MAX_RUNS_PER_DEVICE {
            table
                .issue(grant(run as u8, endpoint(), endpoint(), endpoint()), 0)
                .unwrap();
        }
        assert!(table.active(20_000).is_empty());
        let mut fresh = grant(200, endpoint(), endpoint(), endpoint());
        fresh.issued_at_ms = 20_000;
        fresh.expires_at_ms = 30_000;
        table.issue(fresh, 20_000).unwrap();
        assert_eq!(table.active(20_000).len(), 1);
    }

    #[test]
    fn table_full_at_64_runs() {
        let table = GrantTable::new();
        for run in 0..MAX_RUNS_PER_DEVICE {
            table
                .issue(grant(run as u8, endpoint(), endpoint(), endpoint()), 0)
                .unwrap();
        }
        assert_eq!(
            table.issue(grant(200, endpoint(), endpoint(), endpoint()), 0),
            Err(GrantError::TableFull)
        );
    }

    #[test]
    fn duplicate_run_is_rejected() {
        let table = GrantTable::new();
        let g = grant(1, endpoint(), endpoint(), endpoint());
        table.issue(g.clone(), 0).unwrap();
        assert_eq!(table.issue(g, 0), Err(GrantError::AlreadyIssued));
    }

    #[test]
    fn stages_of_one_run_have_independent_grants_and_revocation() {
        let table = GrantTable::new();
        let coordinator = endpoint();
        let mut first = grant(1, coordinator, endpoint(), endpoint());
        first.stage = 0;
        let mut second = first.clone();
        second.stage = 1;
        table.issue(first.clone(), 0).unwrap();
        table.issue(second.clone(), 0).unwrap();
        assert_eq!(
            table.authorize_stage(
                &first.run,
                first.stage,
                &coordinator,
                PeerRole::Coordinator,
                10_000
            ),
            Ok(first.clone())
        );
        assert!(table.revoke_stage(&first.run, first.stage));
        assert_eq!(
            table.authorize_stage(
                &first.run,
                first.stage,
                &coordinator,
                PeerRole::Coordinator,
                10_000
            ),
            Err(GrantError::Unknown)
        );
        assert_eq!(
            table.authorize_stage(
                &second.run,
                second.stage,
                &coordinator,
                PeerRole::Coordinator,
                10_000
            ),
            Ok(second)
        );
    }

    #[test]
    fn active_excludes_expired() {
        let table = GrantTable::new();
        let g = grant(1, endpoint(), endpoint(), endpoint());
        table.issue(g.clone(), 0).unwrap();
        assert_eq!(table.active(10_000), vec![g.clone()]);
        assert!(table.active(g.expires_at_ms).is_empty());
    }
}
