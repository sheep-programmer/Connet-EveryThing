use super::{CommandSpec, PtyError, SessionInner, SpawnedPty, TerminalSize};
use std::io;
use std::sync::Arc;

/// Never constructed: `spawn` always fails on these platforms.
pub(super) type Master = std::fs::File;
pub(super) type Control = ();

pub(super) fn ensure_supported() -> Result<(), PtyError> {
    Err(PtyError::Unsupported)
}

pub(super) fn spawn(_: &CommandSpec, _: TerminalSize) -> Result<SpawnedPty, PtyError> {
    Err(PtyError::Unsupported)
}

pub(super) fn reader_loop(_: Arc<SessionInner>) {}

pub(super) fn resize(_: &SessionInner, _: TerminalSize) -> Result<(), PtyError> {
    Err(PtyError::Unsupported)
}

pub(super) fn signal_terminate(_: &SessionInner) {}

pub(super) fn terminate_and_reap(_: &SessionInner) {}

pub(super) fn is_closed_error(_: &io::Error) -> bool {
    false
}
