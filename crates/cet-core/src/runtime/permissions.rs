use super::*;

impl Inner {
    pub(super) fn is_capsule(&self, pod: &str) -> bool {
        self.state.capsules.iter().any(|c| c.pod_id == pod)
    }

    pub(super) fn permissions(&self, id: &str, pod: &str) -> TenantPermissions {
        let mut policy = self
            .state
            .permissions
            .get(id)
            .cloned()
            .unwrap_or_else(TenantPermissions::operator);
        // The capsule's scope is a ceiling, even for grants issued before the upgrade.
        if self.is_capsule(pod) {
            policy = TenantPermissions {
                write: policy.write,
                jobs: policy.jobs,
                ..TenantPermissions::read_only()
            };
        }
        policy
    }

    pub(super) fn permits_query(&self, caller: &Caller, query: &Query) -> bool {
        let Caller::Tenant { id, pod_id } = caller else {
            return true;
        };
        let p = self.permissions(id, pod_id);
        match query {
            Query::TerminalList | Query::TerminalRead { .. } | Query::TerminalStatus { .. } => {
                p.terminal
            }
            Query::RemoteViewList
            | Query::RemoteViewFrame { .. }
            | Query::RemoteViewAudio { .. } => p.screen,
            _ => true, // Caller::allows_query has already checked the Pod and credential kind.
        }
    }

    pub(super) fn permits_command(&self, caller: &Caller, command: &Command) -> bool {
        if !caller.allows_command(command) {
            return false;
        }
        let Caller::Tenant { id, pod_id } = caller else {
            return true;
        };
        let p = self.permissions(id, pod_id);
        Self::permitted(&p, command)
    }

    fn permitted(p: &TenantPermissions, command: &Command) -> bool {
        match command {
            Command::CreateDirectory { .. }
            | Command::WriteFile { .. }
            | Command::DeleteFile { .. }
            | Command::RenameFile { .. }
            | Command::BeginUpload { .. }
            | Command::WriteUploadChunk { .. }
            | Command::WriteUploadChunks { .. }
            | Command::CompleteUpload { .. }
            | Command::AbortUpload { .. } => p.write,
            Command::SubmitJob { .. } | Command::SubmitNativeJob { .. } => p.jobs,
            Command::TerminalOpen { .. }
            | Command::TerminalWrite { .. }
            | Command::TerminalResize { .. }
            | Command::TerminalClose { .. } => p.terminal,
            Command::RemoteViewOpen | Command::RemoteViewClose { .. } => p.screen,
            Command::RemoteInputEnable { .. } | Command::RemoteInput { .. } => p.screen && p.input,
            Command::AppUiAct { .. } | Command::AppLaunch { .. } => p.apps,
            _ => false,
        }
    }

    pub(super) fn set_permissions(
        &mut self,
        pod: &str,
        id: &str,
        policy: TenantPermissions,
        expected: Option<TenantPermissions>,
    ) -> Result<Value> {
        self.pod(pod)?;
        ensure!(
            self.state.grants.iter().any(|g| g.id == id
                && g.cluster.is_none()
                && !g.revoked
                && g.expires_at_ms > now_ms()
                && g.pod_id.as_deref() == Some(pod)),
            "active Pod grant not found"
        );
        ensure!(
            !policy.input || policy.screen,
            "input requires screen permission"
        );
        ensure!(
            !self.is_capsule(pod) || !policy.requests_host(),
            "capsule cannot access host"
        );
        let old = self.permissions(id, pod);
        ensure!(
            expected.is_none_or(|v| v == old),
            "permissions changed; reload and retry"
        );
        if !policy.terminal {
            self.close_terminals_where(|owner| owner == id);
        }
        if !policy.screen || (old.input && !policy.input) {
            // Closing also releases held keys. Viewing again requires a fresh approval.
            self.close_remote_views_where(|owner| owner == id);
        }
        if !policy.jobs {
            for task in &mut self.state.tasks {
                if task.job.requester == id && task.job.state.is_active() {
                    cancel_task(task, "cancelled");
                }
            }
        }
        self.state.pending.retain(|pending| {
            pending.approval.who != id || Self::permitted(&policy, &pending.command)
        });
        self.state.permissions.insert(id.into(), policy.clone());
        self.expire_uploads();
        let details = json!({"grant_id":id,"pod_id":pod,"old":old,"permissions":policy});
        self.save("owner", "authorization.permissions", "ok", details.clone())?;
        Ok(details)
    }
}
