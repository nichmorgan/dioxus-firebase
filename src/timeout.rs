//! Wait limits for native Auth calls.
//!
//! The host (Kotlin / Swift) enforces the limits. This module keeps the values
//! so an app can set them before or after [`crate::initialize_app`].

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use crate::error::FirebaseError;
use crate::native;

const DEFAULT_INTERACTION_SECS: u64 = 120;
const DEFAULT_NETWORK_SECS: u64 = 30;
const MIN_SECS: u64 = 1;
const MAX_SECS: u64 = 600;

static INTERACTION_SECS: AtomicU64 = AtomicU64::new(DEFAULT_INTERACTION_SECS);
static NETWORK_SECS: AtomicU64 = AtomicU64::new(DEFAULT_NETWORK_SECS);

fn clamp_secs(duration: Duration) -> u64 {
    duration.as_secs().clamp(MIN_SECS, MAX_SECS)
}

pub(crate) fn interaction_secs() -> u64 {
    INTERACTION_SECS.load(Ordering::Relaxed)
}

pub(crate) fn network_secs() -> u64 {
    NETWORK_SECS.load(Ordering::Relaxed)
}

/// Send the current values to the native host.
pub(crate) fn push_to_host() -> Result<(), FirebaseError> {
    native::set_auth_timeouts(interaction_secs(), network_secs())
}

/// Set how long the native host waits before it answers with the wire code
/// `timeout`.
///
/// - `interaction`: system sheet and browser flow (Google Credential Manager,
///   Sign in with Apple, Custom Tab). On iOS it also covers the Firebase
///   exchange that follows the sheet. Default 120 s.
/// - `network`: Firebase calls without a sheet (token, reload, profile update,
///   delete, and the Firebase exchange on Android). Default 30 s.
///
/// Values are whole seconds, clamped to 1..=600. Safe to call before or after
/// [`crate::initialize_app`]: the values are also applied when init succeeds.
/// Applies to calls that start after this one.
pub fn set_auth_timeouts(interaction: Duration, network: Duration) {
    INTERACTION_SECS.store(clamp_secs(interaction), Ordering::Relaxed);
    NETWORK_SECS.store(clamp_secs(network), Ordering::Relaxed);
    if crate::init::is_initialized() {
        // Before init finishes the host is not ready; `initialize_app` pushes
        // the values again on success.
        let _ = push_to_host();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rstest::rstest;
    use std::sync::Mutex;

    static TEST_LOCK: Mutex<()> = Mutex::new(());

    #[rstest]
    #[case(Duration::from_secs(45), 45)]
    #[case(Duration::from_millis(1500), 1)]
    #[case(Duration::ZERO, 1)]
    #[case(Duration::from_secs(9_999), 600)]
    fn clamp_secs_bounds(#[case] input: Duration, #[case] expected: u64) {
        assert_eq!(clamp_secs(input), expected);
    }

    #[test]
    fn defaults_then_set() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        INTERACTION_SECS.store(DEFAULT_INTERACTION_SECS, Ordering::Relaxed);
        NETWORK_SECS.store(DEFAULT_NETWORK_SECS, Ordering::Relaxed);
        assert_eq!(interaction_secs(), 120);
        assert_eq!(network_secs(), 30);

        set_auth_timeouts(Duration::from_secs(90), Duration::ZERO);
        assert_eq!(interaction_secs(), 90);
        assert_eq!(network_secs(), 1);

        INTERACTION_SECS.store(DEFAULT_INTERACTION_SECS, Ordering::Relaxed);
        NETWORK_SECS.store(DEFAULT_NETWORK_SECS, Ordering::Relaxed);
    }
}