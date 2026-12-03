//! Account-bound on-disk state persistence serialized with logout and sign-in.
//!
//! Every per-user state file in `AuthManager::state_dir()` (`queue.json`,
//! `playback.json`, `recent_searches.json`, `recent_contexts.json`,
//! `recent_remote.json`) is stored wrapped in [`AccountBoundState`] carrying
//! the owning TIDAL `user_id`, and every write/delete takes the shared
//! `state_io_lock` while re-verifying `(generation, user_id)` against
//! [`AuthManager::session_snapshot`].
//!
//! This guarantees two invariants:
//! 1. No pending background write (Recently Played sync, local recent context,
//!    recent search, queue or playback flush) can recreate or overwrite a state
//!    file after `auth.logout()` or a session switch.
//! 2. Daemon startup never loads persisted history, searches, queue, or
//!    playback state unless the file carries a non-zero `user_id` matching the
//!    currently loaded session.

use crate::auth::AuthManager;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use std::path::Path;
use tokio::sync::Mutex;
use tracing::{info, warn};

pub const ACCOUNT_STATE_FILES: &[&str] = &[
    "queue.json",
    "playback.json",
    "recent_searches.json",
    "recent_contexts.json",
    "recent_remote.json",
];

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AccountBoundState<T> {
    pub user_id: u64,
    pub data: T,
}

#[derive(Debug, Deserialize)]
struct OwnerHeader {
    user_id: u64,
}

/// Loads a per-account state file only if `expected_user_id != 0` and the file
/// on disk is a valid [`AccountBoundState`] owned by that exact `user_id`.
///
/// Unowned legacy files, corrupt files, files owned by a different account, or
/// any leftover file while logged out are rejected and removed so stale history
/// cannot survive across accounts or a crashed logout.
pub fn load_account_state<T: DeserializeOwned>(
    dir: &Path,
    filename: &str,
    expected_user_id: u64,
) -> Option<T> {
    let path = dir.join(filename);
    let tmp = path.with_extension("json.tmp");
    let _ = std::fs::remove_file(&tmp);

    if !path.exists() {
        return None;
    }

    if expected_user_id == 0 {
        let _ = std::fs::remove_file(&path);
        return None;
    }

    let content = match std::fs::read_to_string(&path) {
        Ok(c) => c,
        Err(e) => {
            warn!("Ignoring unreadable state file {}: {e}", path.display());
            return None;
        }
    };

    match serde_json::from_str::<AccountBoundState<T>>(&content) {
        Ok(envelope) if envelope.user_id != 0 && envelope.user_id == expected_user_id => {
            Some(envelope.data)
        }
        Ok(envelope) => {
            info!(
                "Discarding {} owned by user {} (active user is {})",
                filename, envelope.user_id, expected_user_id
            );
            let _ = std::fs::remove_file(&path);
            None
        }
        Err(_) => {
            info!(
                "Discarding legacy or unowned state file {} without matching account binding",
                filename
            );
            let _ = std::fs::remove_file(&path);
            None
        }
    }
}

/// Persists `value` wrapped in [`AccountBoundState`] under `state_io_lock`,
/// aborting without touching disk if the active auth session no longer matches
/// `(expected_generation, expected_user_id)` when the lock is acquired.
pub async fn persist_account_state<T: Serialize>(
    auth: &AuthManager,
    state_io_lock: &Mutex<()>,
    dir: &Path,
    filename: &str,
    expected_generation: u64,
    expected_user_id: u64,
    value: &T,
) -> bool {
    if expected_user_id == 0 {
        return false;
    }
    let envelope = AccountBoundState {
        user_id: expected_user_id,
        data: value,
    };
    let Ok(bytes) = serde_json::to_vec(&envelope) else {
        warn!("Could not serialize state file {filename}");
        return false;
    };

    let _io_guard = state_io_lock.lock().await;
    let current = auth.session_snapshot().await;
    if current
        .as_ref()
        .is_none_or(|c| c.generation != expected_generation || c.user_id != expected_user_id)
    {
        return false;
    }

    let path = dir.join(filename);
    let tmp = path.with_extension("json.tmp");
    write_private_atomic(tmp, path, bytes).await
}

async fn write_private_atomic(
    tmp: std::path::PathBuf,
    path: std::path::PathBuf,
    bytes: Vec<u8>,
) -> bool {
    let result = tokio::task::spawn_blocking(move || -> std::io::Result<()> {
        use std::io::Write;
        #[cfg(unix)]
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

        let mut opts = std::fs::OpenOptions::new();
        opts.create(true).truncate(true).write(true);
        #[cfg(unix)]
        opts.mode(0o600);
        let mut handle = opts.open(&tmp)?;
        handle.write_all(&bytes)?;
        #[cfg(unix)]
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
        if let Err(e) = std::fs::rename(&tmp, &path) {
            let _ = std::fs::remove_file(&tmp);
            return Err(e);
        }
        Ok(())
    })
    .await;

    match result {
        Ok(Ok(())) => true,
        Ok(Err(e)) => {
            warn!("Could not persist state file: {e}");
            false
        }
        Err(e) => {
            warn!("State persistence task failed: {e}");
            false
        }
    }
}

/// Removes all persisted per-account state files (and any `.json.tmp` staging
/// files) while holding `state_io_lock`. Call after `auth.logout()` has
/// advanced the session generation so any concurrent writer waiting on
/// `state_io_lock` observes the bumped generation and aborts.
pub async fn clear_account_state_files(state_io_lock: &Mutex<()>, dir: &Path) {
    let _io_guard = state_io_lock.lock().await;
    for name in ACCOUNT_STATE_FILES {
        let path = dir.join(name);
        let tmp = path.with_extension("json.tmp");
        let _ = tokio::fs::remove_file(&path).await;
        let _ = tokio::fs::remove_file(&tmp).await;
    }
}

/// Removes one per-account state file (and its `.json.tmp` sibling) under
/// `state_io_lock`.
pub async fn clear_account_state_file(state_io_lock: &Mutex<()>, dir: &Path, filename: &str) {
    let _io_guard = state_io_lock.lock().await;
    let path = dir.join(filename);
    let tmp = path.with_extension("json.tmp");
    let _ = tokio::fs::remove_file(&path).await;
    let _ = tokio::fs::remove_file(&tmp).await;
}

/// Removes any persisted state files on disk not owned by `active_user_id`
/// while holding `state_io_lock` (used on fresh sign-in in case the user
/// switched accounts directly without calling logout first).
pub async fn prune_foreign_account_state_files(
    state_io_lock: &Mutex<()>,
    dir: &Path,
    active_user_id: u64,
) {
    let _io_guard = state_io_lock.lock().await;
    for name in ACCOUNT_STATE_FILES {
        let path = dir.join(name);
        let tmp = path.with_extension("json.tmp");
        let _ = tokio::fs::remove_file(&tmp).await;
        if !path.exists() {
            continue;
        }
        if active_user_id == 0 {
            let _ = tokio::fs::remove_file(&path).await;
            continue;
        }
        let owned = tokio::fs::read_to_string(&path)
            .await
            .ok()
            .and_then(|s| serde_json::from_str::<OwnerHeader>(&s).ok())
            .is_some_and(|h| h.user_id != 0 && h.user_id == active_user_id);
        if !owned {
            let _ = tokio::fs::remove_file(&path).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::auth::SessionTokens;
    use std::sync::Arc;
    use std::time::Duration;

    fn test_dir(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "omarchy-tidalplayer-state-store-{name}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn tokens_for(uid: u64, generation: u64) -> SessionTokens {
        SessionTokens {
            access_token: format!("token-{uid}-{generation}"),
            refresh_token: "refresh".to_string(),
            user_id: uid,
            client_id: "6BDSRdpK9hqEBTgU".to_string(),
            country_code: "US".to_string(),
            expires_at: 2_000_000_000,
            generation,
        }
    }

    #[tokio::test]
    async fn persist_and_load_enforces_account_ownership_and_drops_legacy_files() {
        let dir = test_dir("ownership");
        let auth = AuthManager::new_for_test(tokens_for(1001, 1));
        let lock = Mutex::new(());

        let saved = persist_account_state(
            &auth,
            &lock,
            &dir,
            "recent_searches.json",
            1,
            1001,
            &vec!["miles davis".to_string()],
        )
        .await;
        assert!(saved);

        // Matching user loads cleanly.
        let loaded: Option<Vec<String>> = load_account_state(&dir, "recent_searches.json", 1001);
        assert_eq!(loaded, Some(vec!["miles davis".to_string()]));

        // Different user must NOT load Account A's history, and the foreign file is removed.
        let wrong_user: Option<Vec<String>> =
            load_account_state(&dir, "recent_searches.json", 2002);
        assert!(wrong_user.is_none());
        assert!(!dir.join("recent_searches.json").exists());

        // Legacy unbound file (no user_id envelope) is rejected and removed.
        std::fs::write(dir.join("recent_searches.json"), r#"["legacy query"]"#).unwrap();
        let legacy: Option<Vec<String>> = load_account_state(&dir, "recent_searches.json", 1001);
        assert!(legacy.is_none());
        assert!(!dir.join("recent_searches.json").exists());

        // Logged-out startup (expected_user_id == 0) refuses to load and cleans up.
        assert!(
            persist_account_state(
                &auth,
                &lock,
                &dir,
                "recent_contexts.json",
                1,
                1001,
                &vec!["ctx-1".to_string()],
            )
            .await
        );
        let logged_out: Option<Vec<String>> = load_account_state(&dir, "recent_contexts.json", 0);
        assert!(logged_out.is_none());
        assert!(!dir.join("recent_contexts.json").exists());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn pending_write_blocked_behind_logout_never_recreates_deleted_cache() {
        let dir = test_dir("logout-race");
        let auth = Arc::new(AuthManager::new_for_test(tokens_for(1001, 1)));
        let lock = Arc::new(Mutex::new(()));

        // Seed an existing cache file for Account A.
        assert!(
            persist_account_state(
                &auth,
                &lock,
                &dir,
                "recent_remote.json",
                1,
                1001,
                &vec!["old-item".to_string()],
            )
            .await
        );
        assert!(dir.join("recent_remote.json").exists());

        // Simulate logout holding state_io_lock right after auth.logout() while
        // a background sync task is about to write Account A's fetched data.
        auth.logout_in_memory().await;
        let held_guard = lock.lock().await;

        let auth_writer = auth.clone();
        let lock_writer = lock.clone();
        let dir_writer = dir.clone();
        let pending_write = tokio::spawn(async move {
            persist_account_state(
                &auth_writer,
                &lock_writer,
                &dir_writer,
                "recent_remote.json",
                1,
                1001,
                &vec!["recreated-item".to_string()],
            )
            .await
        });

        tokio::time::sleep(Duration::from_millis(15)).await;
        // Logout deletes the files under the lock and releases it.
        let _ = tokio::fs::remove_file(dir.join("recent_remote.json")).await;
        drop(held_guard);

        let wrote = pending_write.await.unwrap();
        assert!(!wrote, "stale write after logout must abort");
        assert!(
            !dir.join("recent_remote.json").exists(),
            "logout-deleted cache must not be recreated"
        );

        // Even if Account B immediately logs in, Account A's stale write still aborts.
        *auth.tokens.write().await = tokens_for(2002, 3);
        let wrote_under_b = persist_account_state(
            &auth,
            &lock,
            &dir,
            "recent_remote.json",
            1,
            1001,
            &vec!["stale-from-a".to_string()],
        )
        .await;
        assert!(!wrote_under_b);
        assert!(!dir.join("recent_remote.json").exists());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn prune_foreign_removes_other_accounts_and_legacy_files_but_keeps_active() {
        let dir = test_dir("prune-foreign");
        let auth_a = AuthManager::new_for_test(tokens_for(1001, 1));
        let auth_b = AuthManager::new_for_test(tokens_for(2002, 2));
        let lock = Mutex::new(());

        assert!(
            persist_account_state(&auth_a, &lock, &dir, "recent_remote.json", 1, 1001, &"a")
                .await
        );
        assert!(
            persist_account_state(&auth_b, &lock, &dir, "recent_searches.json", 2, 2002, &"b")
                .await
        );
        std::fs::write(dir.join("queue.json"), r#"{"tracks":[]}"#).unwrap();

        prune_foreign_account_state_files(&lock, &dir, 2002).await;

        assert!(!dir.join("recent_remote.json").exists());
        assert!(!dir.join("queue.json").exists());
        assert!(dir.join("recent_searches.json").exists());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
