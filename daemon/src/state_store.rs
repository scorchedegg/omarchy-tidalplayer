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
use std::sync::Arc;
use tokio::sync::{Mutex, OwnedMutexGuard};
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

/// Removes any legacy `<filename>.tmp` or leftover `.{filename}.*.tmp` staging
/// files in `dir` without following symlinks (`unlink` acts on the link itself).
pub fn remove_staging_files_for(dir: &Path, filename: &str) {
    let path = dir.join(filename);
    let legacy_tmp = path.with_extension("json.tmp");
    let _ = std::fs::remove_file(&legacy_tmp);

    let prefix = format!(".{filename}.");
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.starts_with(&prefix) && name_str.ends_with(".tmp") {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

/// Atomically writes `bytes` to `path` via an unpredictable, exclusively
/// created staging file in the same directory with `0600` permissions set
/// directly through the open file handle (`fchmod`), then renames it into place.
pub fn write_private_atomic_sync(
    path: &Path,
    bytes: &[u8],
    sync_all: bool,
) -> std::io::Result<()> {
    use ring::rand::{SecureRandom, SystemRandom};
    use std::fmt::Write as _;
    use std::io::Write;
    #[cfg(unix)]
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

    let parent = path.parent().ok_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "target path has no parent directory",
        )
    })?;
    let base_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("state");
    let rng = SystemRandom::new();

    let (tmp_path, mut handle) = {
        let mut attempts = 0;
        loop {
            let mut nonce = [0u8; 16];
            rng.fill(&mut nonce).map_err(|_| {
                std::io::Error::other("system CSPRNG unavailable for staging file name")
            })?;
            let mut hex = String::with_capacity(32);
            for b in nonce {
                let _ = write!(&mut hex, "{b:02x}");
            }
            let candidate = parent.join(format!(".{base_name}.{}.{hex}.tmp", std::process::id()));
            let mut opts = std::fs::OpenOptions::new();
            opts.create_new(true).write(true);
            #[cfg(unix)]
            opts.mode(0o600);
            match opts.open(&candidate) {
                Ok(file) => break (candidate, file),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists && attempts < 16 => {
                    attempts += 1;
                    continue;
                }
                Err(e) => return Err(e),
            }
        }
    };

    let write_res: std::io::Result<()> = (|| {
        #[cfg(unix)]
        handle.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        handle.write_all(bytes)?;
        if sync_all {
            handle.sync_all()?;
        }
        Ok(())
    })();

    if let Err(e) = write_res {
        drop(handle);
        let _ = std::fs::remove_file(&tmp_path);
        return Err(e);
    }

    drop(handle);
    if let Err(e) = std::fs::rename(&tmp_path, path) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(e);
    }
    Ok(())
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
    remove_staging_files_for(dir, filename);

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
///
/// The [`OwnedMutexGuard`] is moved into the blocking disk-write closure so
/// aborting or dropping the caller's future cannot release `state_io_lock`
/// while the underlying `spawn_blocking` write is still in flight.
pub async fn persist_account_state<T: Serialize>(
    auth: &AuthManager,
    state_io_lock: &Arc<Mutex<()>>,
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

    let io_guard = state_io_lock.clone().lock_owned().await;
    let current = auth.session_snapshot().await;
    if current
        .as_ref()
        .is_none_or(|c| c.generation != expected_generation || c.user_id != expected_user_id)
    {
        return false;
    }

    let path = dir.join(filename);
    write_private_atomic(path, bytes, io_guard).await
}

async fn write_private_atomic(
    path: std::path::PathBuf,
    bytes: Vec<u8>,
    io_guard: OwnedMutexGuard<()>,
) -> bool {
    run_blocking_write_under_guard(io_guard, move || {
        write_private_atomic_sync(&path, &bytes, false)
    })
    .await
}

async fn run_blocking_write_under_guard<F>(io_guard: OwnedMutexGuard<()>, write_fn: F) -> bool
where
    F: FnOnce() -> std::io::Result<()> + Send + 'static,
{
    let result = tokio::task::spawn_blocking(move || {
        let _io_guard = io_guard;
        write_fn()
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

/// Removes all persisted per-account state files (and any leftover staging
/// files) while holding `state_io_lock`. Call after `auth.logout()` has
/// advanced the session generation so any concurrent writer waiting on
/// `state_io_lock` observes the bumped generation and aborts.
pub async fn clear_account_state_files(state_io_lock: &Mutex<()>, dir: &Path) {
    let _io_guard = state_io_lock.lock().await;
    for name in ACCOUNT_STATE_FILES {
        let path = dir.join(name);
        let _ = tokio::fs::remove_file(&path).await;
        remove_staging_files_for(dir, name);
    }
}

/// Removes one per-account state file (and any leftover staging siblings) under
/// `state_io_lock`.
pub async fn clear_account_state_file(state_io_lock: &Mutex<()>, dir: &Path, filename: &str) {
    let _io_guard = state_io_lock.lock().await;
    let path = dir.join(filename);
    let _ = tokio::fs::remove_file(&path).await;
    remove_staging_files_for(dir, filename);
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
        remove_staging_files_for(dir, name);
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
        let lock = Arc::new(Mutex::new(()));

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
        let lock = Arc::new(Mutex::new(()));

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

    #[cfg(unix)]
    #[tokio::test]
    async fn write_private_atomic_ignores_preexisting_legacy_tmp_symlink_and_preserves_target() {
        use std::os::unix::fs::{symlink, PermissionsExt};

        let dir = test_dir("symlink-safety");
        let victim_dir = test_dir("symlink-victim");
        let victim = victim_dir.join("outside.txt");
        std::fs::write(&victim, b"untouched-content").unwrap();
        std::fs::set_permissions(&victim, std::fs::Permissions::from_mode(0o644)).unwrap();

        // Plant a symlink at the old predictable `.json.tmp` staging path.
        let legacy_tmp = dir.join("queue.json.tmp");
        symlink(&victim, &legacy_tmp).unwrap();

        let auth = AuthManager::new_for_test(tokens_for(1001, 1));
        let lock = Arc::new(Mutex::new(()));
        let saved = persist_account_state(
            &auth,
            &lock,
            &dir,
            "queue.json",
            1,
            1001,
            &vec!["track-1".to_string()],
        )
        .await;
        assert!(saved);

        // Victim outside the state dir must keep both its contents and mode.
        assert_eq!(std::fs::read(&victim).unwrap(), b"untouched-content");
        let victim_mode = std::fs::metadata(&victim).unwrap().permissions().mode() & 0o777;
        assert_eq!(victim_mode, 0o644);

        // Persisted state file must be private (0600) and no random `.tmp` files left behind.
        let target = dir.join("queue.json");
        let target_mode = std::fs::metadata(&target).unwrap().permissions().mode() & 0o777;
        assert_eq!(target_mode, 0o600);
        let leaked_tmps: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .flatten()
            .filter(|e| {
                let n = e.file_name();
                let s = n.to_string_lossy();
                s.starts_with(".queue.json.") && s.ends_with(".tmp")
            })
            .collect();
        assert!(leaked_tmps.is_empty());

        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&victim_dir);
    }

    #[test]
    fn write_private_atomic_sync_cleans_up_staging_file_on_rename_error() {
        let dir = test_dir("rename-error");
        let target_dir = dir.join("queue.json");
        std::fs::create_dir(&target_dir).unwrap();

        let err = write_private_atomic_sync(&target_dir, b"payload", false);
        assert!(err.is_err());

        let leftover_tmps: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
            .collect();
        assert!(
            leftover_tmps.is_empty(),
            "failed rename must remove its staging file"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn aborting_persist_keeps_io_lock_until_blocking_write_completes() {
        let dir = test_dir("abort-keeps-lock");
        let auth = Arc::new(AuthManager::new_for_test(tokens_for(1001, 1)));
        let lock = Arc::new(Mutex::new(()));
        let path = dir.join("queue.json");
        let stale_bytes = serde_json::to_vec(&AccountBoundState {
            user_id: 1001,
            data: "stale-snapshot",
        })
        .unwrap();

        let (started_tx, started_rx) = tokio::sync::oneshot::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();

        let lock_worker = lock.clone();
        let path_worker = path.clone();
        let aborted_writer = tokio::spawn(async move {
            let guard = lock_worker.lock_owned().await;
            run_blocking_write_under_guard(guard, move || {
                let _ = started_tx.send(());
                let _ = release_rx.recv();
                write_private_atomic_sync(&path_worker, &stale_bytes, false)
            })
            .await
        });

        started_rx.await.unwrap();

        // Abort the async persistence task while its blocking disk write is
        // still in progress, matching shutdown aborting a background task.
        aborted_writer.abort();
        let _ = aborted_writer.await;

        // The lock must stay held by the in-flight blocking write.
        assert!(
            lock.try_lock().is_err(),
            "state_io_lock must remain held until the blocking write exits"
        );

        // A final flush started now must wait for the in-flight blocking write
        // to finish rather than racing with it and being overwritten.
        let auth_final = auth.clone();
        let lock_final = lock.clone();
        let dir_final = dir.clone();
        let final_flush = tokio::spawn(async move {
            persist_account_state(
                &auth_final,
                &lock_final,
                &dir_final,
                "queue.json",
                1,
                1001,
                &"final-snapshot",
            )
            .await
        });

        // Unblock the stale write; it must finish before the final flush writes.
        release_tx.send(()).unwrap();
        assert!(final_flush.await.unwrap());

        let loaded: Option<String> = load_account_state(&dir, "queue.json", 1001);
        assert_eq!(loaded.as_deref(), Some("final-snapshot"));

        let _ = std::fs::remove_dir_all(&dir);
    }
}
