use crate::auth::{AuthManager, PkceLoginHooks};
use crate::cast::CastManager;
use crate::catalogue::{CatalogueManager, HomeRecentFeed, PlaylistItem, RecentItem, TrackPage};
use crate::events::{InProgressPlay, PlaybackReporter};
use crate::mpv::{run_pipeline_op, MpvPlayer, PlaybackState, TRANSPORT_OP_TIMEOUT};
use crate::queue::{QueueManager, QueuedPlay, TrackItem};
use crate::state_store::{
    clear_account_state_file, clear_account_state_files, persist_account_state,
    prune_foreign_account_state_files,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::{Mutex, RwLock};
use tracing::{debug, error, info, warn};

/// How long a remote home feed fetch (`SHORTCUT_LIST` + `CONTINUE_LISTEN_TO`)
/// is considered fresh before `library.recent` triggers another background
/// refresh.
const RECENT_SYNC_STALE: Duration = Duration::from_secs(60);
/// Maximum time an unconfirmed local play stays overlaid above TIDAL's server
/// list if TIDAL hasn't updated (e.g. a short skip under the 30 s threshold).
const RECENT_OVERLAY_TTL_SECS: u64 = 10 * 60;
const MAX_RECENT_ITEMS: usize = 10;
const MAX_SHORTCUT_ITEMS: usize = 6;

/// One locally recorded play in `recent_contexts.json`. Flattening `RecentItem`
/// keeps backward compatibility with older state files (which deserialize with
/// `played_at: 0`, `pending: false`, acting purely as an offline fallback).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LocalRecentEntry {
    #[serde(flatten)]
    pub item: RecentItem,
    #[serde(default)]
    pub played_at: u64,
    #[serde(default)]
    pub pending: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_head_at_play: Option<(String, String)>,
}

/// Holds both the local play overlay/fallback (`recent_contexts.json`) and the
/// last synced TIDAL `SHORTCUT_LIST` + `CONTINUE_LISTEN_TO` lists
/// (`recent_remote.json`), bound in memory to their owning `owner_user_id`.
#[derive(Debug, Default)]
pub struct RecentStore {
    owner_user_id: u64,
    local: Vec<LocalRecentEntry>,
    remote: Vec<RecentItem>,
    shortcuts: Vec<RecentItem>,
    remote_synced_at: Option<Instant>,
    remote_user_id: u64,
    sync_in_flight_generation: Option<u64>,
}

impl RecentStore {
    pub fn from_persisted(
        owner_user_id: u64,
        mut local: Vec<LocalRecentEntry>,
        mut feed: HomeRecentFeed,
    ) -> Self {
        if owner_user_id == 0 {
            return Self::default();
        }
        for entry in &mut local {
            normalize_recent_item(&mut entry.item);
        }
        for item in &mut feed.recent {
            normalize_recent_item(item);
        }
        for item in &mut feed.shortcuts {
            normalize_recent_item(item);
        }
        local.truncate(MAX_RECENT_ITEMS);
        feed.recent.truncate(MAX_RECENT_ITEMS);
        feed.shortcuts.truncate(MAX_SHORTCUT_ITEMS);
        Self {
            owner_user_id,
            local,
            remote: feed.recent,
            shortcuts: feed.shortcuts,
            remote_synced_at: None,
            remote_user_id: 0,
            sync_in_flight_generation: None,
        }
    }

    pub fn clear(&mut self) {
        self.owner_user_id = 0;
        self.local.clear();
        self.remote.clear();
        self.shortcuts.clear();
        self.remote_synced_at = None;
        self.remote_user_id = 0;
        self.sync_in_flight_generation = None;
    }

    pub fn clear_if_foreign(&mut self, active_user_id: u64) -> bool {
        if self.owner_user_id != 0 && self.owner_user_id != active_user_id {
            self.clear();
            return true;
        }
        false
    }

    /// Records a context/track played in this plugin as a pending local
    /// overlay so the UI updates immediately before the 30 s play report and
    /// TIDAL's server-side feed catch up.
    pub fn record_local(&mut self, user_id: u64, mut item: RecentItem, now_secs: u64) -> bool {
        if user_id == 0 {
            return false;
        }
        normalize_recent_item(&mut item);
        if item.id.is_empty() || item.title.is_empty() {
            return false;
        }
        if self.owner_user_id != user_id {
            self.clear();
            self.owner_user_id = user_id;
        }
        let remote_head = self
            .remote
            .first()
            .map(|r| (r.item_type.clone(), r.id.clone()));
        self.local
            .retain(|old| !same_recent_identity(&old.item, &item));
        self.local.insert(
            0,
            LocalRecentEntry {
                item,
                played_at: now_secs,
                pending: true,
                remote_head_at_play: remote_head,
            },
        );
        self.local.truncate(MAX_RECENT_ITEMS);
        true
    }

    /// Applies a fresh server-side `HomeRecentFeed` (`SHORTCUT_LIST` +
    /// `CONTINUE_LISTEN_TO`) from TIDAL, reconciling any pending local overlays
    /// and returning `(changed, local_dirty)`.
    pub fn apply_remote(
        &mut self,
        mut feed: HomeRecentFeed,
        user_id: u64,
        now: Instant,
        now_secs: u64,
    ) -> (bool, bool) {
        if user_id == 0 {
            return (false, false);
        }
        if self.owner_user_id != user_id {
            self.clear();
            self.owner_user_id = user_id;
        }
        for item in &mut feed.recent {
            normalize_recent_item(item);
        }
        for item in &mut feed.shortcuts {
            normalize_recent_item(item);
        }
        feed.recent.truncate(MAX_RECENT_ITEMS);
        feed.shortcuts.truncate(MAX_SHORTCUT_ITEMS);

        let before_recent = recent_fingerprint(&self.merged_items(now_secs));
        let before_shortcuts = recent_fingerprint(&self.shortcuts);
        let mut local_dirty = false;

        if !feed.recent.is_empty() {
            let new_head = feed.recent.first();
            for entry in &mut self.local {
                if !entry.pending {
                    continue;
                }
                let caught_up = new_head.is_some_and(|head| same_recent_identity(head, &entry.item));
                let remote_moved = match (&entry.remote_head_at_play, new_head) {
                    (Some((prev_type, prev_id)), Some(head)) => {
                        !same_recent_key(prev_type, prev_id, &head.item_type, &head.id)
                    }
                    _ => false,
                };
                let expired = now_secs.saturating_sub(entry.played_at) > RECENT_OVERLAY_TTL_SECS;
                if caught_up || remote_moved || expired {
                    entry.pending = false;
                    local_dirty = true;
                }
            }
        }

        self.remote = feed.recent;
        if !feed.shortcuts.is_empty() || self.remote_user_id != user_id {
            self.shortcuts = feed.shortcuts;
        }
        self.remote_synced_at = Some(now);
        self.remote_user_id = user_id;

        let after_recent = recent_fingerprint(&self.merged_items(now_secs));
        let after_shortcuts = recent_fingerprint(&self.shortcuts);
        (
            before_recent != after_recent || before_shortcuts != after_shortcuts,
            local_dirty,
        )
    }

    /// Returns the merged Recently Played list (max 10) for `user_id`, or an
    /// empty list if logged out or owned by a different account.
    pub fn merged_items_for(&self, user_id: u64, now_secs: u64) -> Vec<RecentItem> {
        if user_id == 0 || self.owner_user_id != user_id {
            return Vec::new();
        }
        self.merged_items(now_secs)
    }

    /// Returns TIDAL's 6-card `SHORTCUT_LIST` ("Most played") for `user_id`, or
    /// an empty list if logged out or owned by a different account.
    pub fn shortcut_items_for(&self, user_id: u64) -> Vec<RecentItem> {
        if user_id == 0 || self.owner_user_id != user_id {
            return Vec::new();
        }
        self.shortcuts.clone()
    }

    /// Returns the merged Recently Played list (max 10): fresh pending local
    /// plays overlaid on top of TIDAL's `CONTINUE_LISTEN_TO` list, falling
    /// back to persisted local history when no remote list has been cached yet.
    pub fn merged_items(&self, now_secs: u64) -> Vec<RecentItem> {
        let mut out: Vec<RecentItem> = Vec::with_capacity(MAX_RECENT_ITEMS);

        for entry in &self.local {
            if entry.pending && now_secs.saturating_sub(entry.played_at) <= RECENT_OVERLAY_TTL_SECS {
                if !out.iter().any(|existing| same_recent_identity(existing, &entry.item)) {
                    out.push(entry.item.clone());
                }
            }
        }

        for item in &self.remote {
            if !out.iter().any(|existing| same_recent_identity(existing, item)) {
                out.push(item.clone());
            }
        }

        if self.remote.is_empty() {
            for entry in &self.local {
                if !out.iter().any(|existing| same_recent_identity(existing, &entry.item)) {
                    out.push(entry.item.clone());
                }
            }
        }

        out.truncate(MAX_RECENT_ITEMS);
        out
    }

    pub fn local_snapshot(&self) -> Vec<LocalRecentEntry> {
        self.local.clone()
    }

    pub fn remote_snapshot(&self) -> HomeRecentFeed {
        HomeRecentFeed {
            shortcuts: self.shortcuts.clone(),
            recent: self.remote.clone(),
        }
    }

    fn needs_sync(&self, user_id: u64, auth_gen: u64, force: bool, now: Instant) -> bool {
        if user_id == 0 || self.sync_in_flight_generation == Some(auth_gen) {
            return false;
        }
        if force || self.owner_user_id != user_id || self.remote_user_id != user_id {
            return true;
        }
        match self.remote_synced_at {
            Some(at) => now.saturating_duration_since(at) >= RECENT_SYNC_STALE,
            None => true,
        }
    }
}

/// Account-bound in-memory store for recent search queries.
#[derive(Debug, Default)]
pub struct RecentSearchesStore {
    owner_user_id: u64,
    queries: Vec<String>,
}

impl RecentSearchesStore {
    pub fn from_persisted(owner_user_id: u64, mut queries: Vec<String>) -> Self {
        if owner_user_id == 0 {
            return Self::default();
        }
        queries.truncate(MAX_RECENT_SEARCHES);
        Self {
            owner_user_id,
            queries,
        }
    }

    pub fn queries_for(&self, user_id: u64) -> Vec<String> {
        if user_id == 0 || self.owner_user_id != user_id {
            return Vec::new();
        }
        let mut out = self.queries.clone();
        out.truncate(MAX_RECENT_SEARCHES);
        out
    }

    pub fn add(&mut self, user_id: u64, query: String) -> Option<Vec<String>> {
        if user_id == 0 {
            return None;
        }
        let q = query.trim().to_string();
        if q.is_empty() {
            return None;
        }
        if self.owner_user_id != user_id {
            self.queries.clear();
            self.owner_user_id = user_id;
        }
        self.queries
            .retain(|s| s.to_lowercase() != q.to_lowercase());
        self.queries.insert(0, q);
        self.queries.truncate(MAX_RECENT_SEARCHES);
        Some(self.queries.clone())
    }

    pub fn clear(&mut self) {
        self.owner_user_id = 0;
        self.queries.clear();
    }

    pub fn clear_if_foreign(&mut self, active_user_id: u64) {
        if self.owner_user_id != 0 && self.owner_user_id != active_user_id {
            self.clear();
        }
    }
}

fn normalize_recent_item(item: &mut RecentItem) {
    if item.title == "Favorite Tracks" {
        item.title = "Tracks".to_string();
    }
    if item.id == "favorites" || item.item_type == "favorites" {
        item.art_url = None;
    }
}

fn is_artist_scoped(kind: &str) -> bool {
    matches!(kind, "artist" | "artistTopTracks" | "artistRadio")
}

fn same_recent_key(a_type: &str, a_id: &str, b_type: &str, b_id: &str) -> bool {
    if a_id != b_id {
        return false;
    }
    a_type == b_type || (is_artist_scoped(a_type) && is_artist_scoped(b_type))
}

fn same_recent_identity(a: &RecentItem, b: &RecentItem) -> bool {
    same_recent_key(&a.item_type, &a.id, &b.item_type, &b.id)
}

fn recent_fingerprint(items: &[RecentItem]) -> Vec<(String, String, String, Option<String>, Option<String>)> {
    items
        .iter()
        .map(|i| {
            (
                i.item_type.clone(),
                i.id.clone(),
                i.title.clone(),
                i.subtitle.clone(),
                i.art_url.clone(),
            )
        })
        .collect()
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Triggers a non-blocking background refresh of TIDAL's `CONTINUE_LISTEN_TO`
/// shelf. Deduplicated per session generation; broadcasts
/// `Event::RecentChanged` if the merged list changed and persists under
/// `state_io_lock` only while the originating session is still active.
pub fn spawn_recent_sync(state: AppState, force: bool) {
    tokio::spawn(async move {
        let Some(snap) = state.auth.session_snapshot().await else {
            return;
        };
        let (auth_gen, uid) = (snap.generation, snap.user_id);
        if uid == 0 {
            return;
        }
        {
            let mut store = state.recent.write().await;
            if !store.needs_sync(uid, auth_gen, force, Instant::now()) {
                return;
            }
            store.sync_in_flight_generation = Some(auth_gen);
        }

        let fetched = state.catalogue.get_recently_played().await;
        let (changed, local_to_save, remote_to_save) = {
            let mut store = state.recent.write().await;
            if store.sync_in_flight_generation == Some(auth_gen) {
                store.sync_in_flight_generation = None;
            }
            match fetched {
                Ok(remote) => {
                    // Discard if the user signed out or switched accounts while
                    // the request was in flight.
                    let current = state.auth.session_snapshot().await;
                    if current
                        .as_ref()
                        .is_none_or(|c| c.generation != auth_gen || c.user_id != uid)
                    {
                        return;
                    }
                    let (changed, local_dirty) =
                        store.apply_remote(remote, uid, Instant::now(), now_secs());
                    let local_save = local_dirty.then(|| store.local_snapshot());
                    let remote_save = Some(store.remote_snapshot());
                    (changed, local_save, remote_save)
                }
                Err(e) => {
                    debug!("Background TIDAL recently-played sync skipped: {e}");
                    (false, None, None)
                }
            }
        };

        let state_dir = AuthManager::state_dir();
        if let Some(remote) = remote_to_save {
            persist_account_state(
                &state.auth,
                &state.state_io_lock,
                &state_dir,
                "recent_remote.json",
                auth_gen,
                uid,
                &remote,
            )
            .await;
        }
        if let Some(local) = local_to_save {
            persist_account_state(
                &state.auth,
                &state.state_io_lock,
                &state_dir,
                "recent_contexts.json",
                auth_gen,
                uid,
                &local,
            )
            .await;
        }
        if changed
            && state
                .auth
                .session_snapshot()
                .await
                .is_some_and(|c| c.generation == auth_gen && c.user_id == uid)
        {
            let _ = state.events.send(crate::rpc::Event::RecentChanged);
        }
    });
}

#[derive(Clone)]
pub struct AppState {
    pub player: Arc<MpvPlayer>,
    pub queue: Arc<QueueManager>,
    pub catalogue: Arc<CatalogueManager>,
    pub auth: Arc<AuthManager>,
    pub cast: Arc<CastManager>,
    pub playback_reporter: PlaybackReporter,
    pub active_play: Arc<std::sync::Mutex<Option<InProgressPlay>>>,
    pub recent_searches: Arc<RwLock<RecentSearchesStore>>,
    pub recent: Arc<RwLock<RecentStore>>,
    /// Serializes all persisted per-account state writes and logout/login
    /// deletions so no background writer can recreate a file after logout.
    pub state_io_lock: Arc<Mutex<()>>,
    pub playback_command_lock: Arc<Mutex<()>>,
    pub play_trigger_tx: tokio::sync::mpsc::UnboundedSender<QueuedPlay>,
    pub now_playing: Arc<RwLock<Option<TrackItem>>>,
    /// Last playback failure, surfaced by `status` until a new play succeeds.
    pub playback_error: Arc<RwLock<Option<PlaybackError>>>,
    /// Status/queue invalidations for connected RPC clients.
    pub events: tokio::sync::broadcast::Sender<crate::rpc::Event>,
}

#[derive(Clone, Debug, Serialize)]
pub struct PlaybackError {
    /// Wall-clock id so clients can notify once even across daemon restarts.
    pub id: u64,
    pub message: String,
}

#[derive(Debug, Deserialize)]
pub struct ActionRequest {
    pub action: String,
    pub value: Option<Value>,
}

#[derive(Debug, Deserialize)]
pub struct PlayRequest {
    pub tracks: Vec<TrackItem>,
    #[serde(default)]
    pub index: usize,
    pub context: Option<String>,
    #[serde(default)]
    pub recent_context: Option<RecentItem>,
}

#[derive(Debug, Deserialize)]
pub struct QueueAppendRequest {
    pub tracks: Vec<TrackItem>,
}

#[derive(Debug, Deserialize)]
pub struct IdParams {
    pub id: String,
}

#[derive(Debug, Deserialize)]
pub struct PagedIdParams {
    pub id: String,
    #[serde(default)]
    pub offset: usize,
    #[serde(default)]
    pub limit: usize,
}

#[derive(Debug, Deserialize)]
pub struct PagedParams {
    #[serde(default)]
    pub offset: usize,
    #[serde(default)]
    pub limit: usize,
}

#[derive(Debug, Deserialize)]
pub struct AlbumParams {
    pub id: String,
    #[serde(default)]
    pub track_limit: u32,
}

#[derive(Debug, Deserialize)]
pub struct SearchParams {
    pub q: String,
}

#[derive(Debug, Deserialize)]
pub struct DiscoverSectionParams {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub title: String,
    pub kind: String,
    #[serde(default)]
    pub view_all: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub struct LyricsParams {
    pub track_id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub artist: String,
    #[serde(default)]
    pub duration: f64,
}

#[derive(Debug, Deserialize)]
pub struct AuthPkceCompleteParams {
    pub redirect_url: String,
}

#[derive(Debug, Deserialize)]
pub struct AddSearchRequest {
    pub query: String,
}

#[derive(Debug, Deserialize)]
pub struct PlaylistCreateRequest {
    pub title: String,
    #[serde(default)]
    pub description: String,
}

#[derive(Debug, Deserialize)]
pub struct PlaylistUpdateRequest {
    pub id: String,
    pub title: Option<String>,
    pub description: Option<String>,
    /// Privacy toggle; sent on its own for the Private/Public button.
    #[serde(default)]
    pub public: Option<bool>,
}

#[derive(Debug, Deserialize)]
pub struct PlaylistIdRequest {
    pub id: String,
}

#[derive(Debug, Deserialize)]
pub struct PlaylistAddRequest {
    pub id: String,
    #[serde(default)]
    pub track_ids: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub struct PlaylistRemoveRequest {
    pub id: String,
    #[serde(default)]
    pub indices: Vec<usize>,
}

#[derive(Debug, Deserialize)]
pub struct PlaylistRemoveTrackRequest {
    pub id: String,
    pub track_id: String,
}

#[derive(Debug, Deserialize)]
pub struct PlaylistMoveRequest {
    pub id: String,
    pub from: usize,
    pub to: usize,
}

#[derive(Debug, Deserialize)]
pub struct FavoriteRequest {
    #[serde(rename = "type")]
    pub item_type: String,
    pub id: String,
}

#[derive(Debug, Deserialize)]
pub struct CastDevicesParams {
    #[serde(default)]
    pub refresh: Option<Value>,
}

#[derive(Debug, Deserialize)]
pub struct CastConnectRequest {
    pub device_id: String,
}

/// Decodes one method's params, turning a serde error into the message the
/// client sees in an error frame.
fn decode<T: serde::de::DeserializeOwned>(params: Value) -> Result<T, String> {
    serde_json::from_value(params).map_err(|error| format!("invalid params: {error}"))
}

/// One status snapshot. `include_position` is false for pushed events: the
/// client already gets a 100 ms playhead from MPRIS, and a position in the
/// snapshot would make every publisher tick look like a change. A cold
/// favourites cache is primed in the background so `status` never blocks on
/// TIDAL while offline.
pub async fn status_json(state: &AppState, include_position: bool) -> Value {
    for attempt in 0..2 {
        // Read the auth snapshot FIRST under one lock so we only expose queue,
        // player, and cast state owned by this exact account, and retry once if
        // the session generation advances while sampling.
        let (auth_gen, logged_in, user_id, country_code) = {
            let tokens = state.auth.tokens.read().await;
            (
                tokens.generation,
                !tokens.access_token.is_empty(),
                tokens.user_id,
                tokens.country_code.clone(),
            )
        };
        let active_uid = if logged_in { user_id } else { 0 };

        let mut track = if active_uid != 0 {
            state.queue.get_current_track_for(active_uid).await
        } else {
            None
        };
        if let Some(current) = track.as_mut() {
            state.catalogue.enrich_video_url(current);
        }
        let player_owned = active_uid != 0 && state.player.owner_user_id() == active_uid;
        let mut position = if player_owned {
            state.player.get_position()
        } else {
            0.0
        };
        let mut duration = if let Some(ref t) = track {
            if t.duration > 0.0 {
                t.duration
            } else if player_owned {
                state.player.get_duration()
            } else {
                0.0
            }
        } else if player_owned {
            state.player.get_duration()
        } else {
            0.0
        };
        let mut format = if player_owned {
            track
                .as_ref()
                .and_then(|t| state.player.format_for(&t.id))
        } else {
            None
        };
        let mut volume = state.player.get_volume();
        let mut playback_state = if player_owned {
            state.player.get_state()
        } else {
            PlaybackState::Stopped
        };
        // While a cast session is active it owns the transport: the local
        // pipeline is stopped, so its state would be a lie.
        let cast = state.cast.snapshot_for(auth_gen, active_uid);
        if let Some(cast) = cast.as_ref() {
            // The local pipeline is stopped while casting, so its playhead is 0.
            position = cast.position;
            if cast.duration > 0.0 {
                duration = cast.duration;
            }
            // The queue moves before the receiver has the new manifest. Until
            // the session's loaded track matches, its format describes the old
            // one.
            format = if track
                .as_ref()
                .is_some_and(|current| cast.track_id == current.id)
            {
                Some(cast.format.clone())
            } else {
                None
            };
            volume = cast.volume;
            playback_state = cast.state;
        }
        let cast_json = match cast.as_ref() {
            Some(cast) => json!({
                "active": true,
                "device_id": cast.device_id,
                "device_name": cast.device_name,
                // What the device can output (`tv`, `speaker`, `speaker_group`,
                // `unknown`). The header's Cast button wears the active
                // device's class, so the session carries it beside the name.
                "kind": cast.kind,
                "stream_blocked": cast.stream_blocked,
                // The playhead is frozen until the receiver confirms that its
                // clock is running: the UI must not run ahead of the audio
                // while a LOAD, SEEK or resume is in flight.
                "pending": cast.pending,
                // The track the receiver has actually loaded. The queue can
                // move first; this is what lets a client tell whether the
                // playhead it is about to apply belongs to the track on screen.
                "track_id": cast.track_id,
            }),
            None => json!({ "active": false }),
        };
        let (shuffle, repeat_mode) = if active_uid != 0 {
            state.queue.playback_settings_for(active_uid).await
        } else {
            (false, "off".to_string())
        };

        let favorite = if let Some(ref t) = track {
            match state.catalogue.favorite_cached(&t.id).await {
                Some(fav) => Some(fav),
                None => {
                    state.catalogue.prime_favorites();
                    None
                }
            }
        } else {
            Some(false)
        };

        let state_str = playback_state_str(playback_state);
        let playback_error = if active_uid != 0 {
            state.playback_error.read().await.clone()
        } else {
            None
        };
        let auth_flow = state.auth.pkce_flow_snapshot().await;

        // If an account transition occurred while sampling, retry once so we
        // never expose fields from two different sessions together.
        if attempt == 0 && state.auth.tokens.read().await.generation != auth_gen {
            continue;
        }

        let mut status = json!({
            "state": state_str,
            "track": track,
            "duration": duration,
            "format": format,
            "volume": volume,
            "repeat": repeat_mode,
            "shuffle": shuffle,
            "current_tlid": track.as_ref().and_then(|t| t.tlid),
            "logged_in": logged_in,
            "auth_flow": auth_flow,
            "playback_error": playback_error,
            "cast": cast_json,
            "user": {
                "logged_in": logged_in,
                "user_id": user_id,
                "country_code": country_code
            }
        });
        if let Some(favorite) = favorite {
            status["favorite"] = json!(favorite);
        }
        if include_position {
            status["position"] = json!(position);
        }
        return status;
    }
    unreachable!()
}

fn playback_state_str(state: PlaybackState) -> &'static str {
    match state {
        PlaybackState::Playing => "Playing",
        PlaybackState::Paused => "Paused",
        PlaybackState::Stopped => "Stopped",
    }
}

async fn handle_action(state: &AppState, req: ActionRequest) -> Value {
    // Record the user's pause intent before waiting for the transport lock:
    // the lock can be held for a few seconds by a failed play/stop, and an
    // in-flight play request must be cancelled as soon as the user asks.
    let effective_state = state
        .cast
        .snapshot()
        .map(|snapshot| snapshot.state)
        .unwrap_or_else(|| state.player.get_state());
    if req.action == "pause"
        || req.action == "stop"
        || (req.action == "toggle" && effective_state == PlaybackState::Playing)
    {
        state.player.note_user_pause();
    }
    let _playback_guard = if matches!(
        req.action.as_str(),
        "toggle"
            | "play"
            | "pause"
            | "stop"
            | "next"
            | "previous"
            | "jump"
            | "play_next"
            | "repeat"
            | "shuffle"
    ) {
        Some(state.playback_command_lock.clone().lock_owned().await)
    } else {
        None
    };

    let active_snap = state
        .auth
        .session_snapshot()
        .await
        .filter(|s| s.user_id != 0);
    let active_uid = active_snap.as_ref().map(|s| s.user_id).unwrap_or(0);
    let active_gen = active_snap.as_ref().map(|s| s.generation).unwrap_or(0);

    // A cast device owns playback while it is active: transport commands go to
    // it directly. Next/previous/jump stay in the normal path — the playback
    // loop re-loads the new track onto the device.
    if state.cast.snapshot_for(active_gen, active_uid).is_some() {
        let handled = match req.action.as_str() {
            "play" => {
                state.cast.play_for(active_gen, active_uid);
                true
            }
            "pause" => {
                state.cast.pause_for(active_gen, active_uid);
                true
            }
            "toggle" => {
                state.cast.toggle_for(active_gen, active_uid);
                true
            }
            "stop" => {
                state.cast.stop_for(active_gen, active_uid);
                true
            }
            "seek" => {
                if let Some(value) = req.value.as_ref().and_then(|value| value.as_f64()) {
                    state.cast.seek_for(active_gen, active_uid, value);
                }
                true
            }
            "volume" => {
                if let Some(value) = req.value.as_ref().and_then(|value| value.as_f64()) {
                    state.cast.set_volume_for(active_gen, active_uid, value);
                }
                true
            }
            _ => false,
        };
        if handled {
            let cur_track = state.queue.get_current_track_for(active_uid).await;
            let st = state
                .cast
                .snapshot_for(active_gen, active_uid)
                .map(|snapshot| snapshot.state)
                .unwrap_or(PlaybackState::Stopped);
            drop(_playback_guard);
            let favorite = if let Some(ref t) = cur_track {
                state.catalogue.is_track_favorited(&t.id).await
            } else {
                false
            };
            return json!({
                "status": "ok",
                "state": playback_state_str(st),
                "track": cur_track,
                "favorite": favorite
            });
        }
    }

    match req.action.as_str() {
        "toggle" => {
            if let Err(e) =
                run_pipeline_op(&state.player, TRANSPORT_OP_TIMEOUT, |p| p.toggle()).await
            {
                warn!("Toggle failed: {e}");
            }
        }
        "play" => {
            if let Err(e) = run_pipeline_op(&state.player, TRANSPORT_OP_TIMEOUT, |p| p.play()).await
            {
                warn!("Play failed: {e}");
            }
        }
        "pause" => {
            if let Err(e) =
                run_pipeline_op(&state.player, TRANSPORT_OP_TIMEOUT, |p| p.pause()).await
            {
                warn!("Pause failed: {e}");
            }
        }
        "stop" => {
            if let Err(e) = run_pipeline_op(&state.player, TRANSPORT_OP_TIMEOUT, |p| p.stop()).await
            {
                warn!("Stop failed: {e}");
            }
        }
        "next" => {
            if active_uid != 0 && state.queue.owner_user_id().await == active_uid {
                if let Some(t) = state.queue.next_track_for_user().await {
                    // Update now_playing early for MPRIS clients (same as MPRIS path)
                    // The playback loop will also set it after successful play_uri.
                    let _ = state.now_playing.write().await.insert(t.clone());
                    let _ = state
                        .play_trigger_tx
                        .send(QueuedPlay::new(t, state.player.pause_generation()));
                }
            }
        }
        "previous" => {
            let cast_pos = state
                .cast
                .snapshot_for(active_gen, active_uid)
                .map(|snapshot| snapshot.position);
            let cur = cast_pos.unwrap_or_else(|| state.player.get_position());
            if cur >= 5.0 {
                if cast_pos.is_some() {
                    state.cast.seek_for(active_gen, active_uid, 0.0);
                } else if let Err(e) =
                    run_pipeline_op(&state.player, TRANSPORT_OP_TIMEOUT, |p| p.seek(0.0)).await
                {
                    warn!("Seek to restart failed: {e}");
                }
            } else if active_uid != 0 && state.queue.owner_user_id().await == active_uid {
                if let Some(t) = state.queue.prev_track_for_user().await {
                    let _ = state.now_playing.write().await.insert(t.clone());
                    let _ = state
                        .play_trigger_tx
                        .send(QueuedPlay::new(t, state.player.pause_generation()));
                }
            }
        }
        "play_next" => {
            if active_uid != 0 {
                if let Some(val) = req.value {
                    if let Ok(item) = serde_json::from_value::<TrackItem>(val) {
                        state
                            .queue
                            .play_next_for_session(&state.auth, active_gen, active_uid, item)
                            .await;
                    }
                }
            }
        }
        "seek" => {
            if let Some(val) = req.value.and_then(|v| v.as_f64()) {
                if let Err(e) =
                    run_pipeline_op(&state.player, TRANSPORT_OP_TIMEOUT, move |p| p.seek(val)).await
                {
                    warn!("Seek failed: {e}");
                }
            }
        }
        "volume" => {
            if let Some(val) = req.value.and_then(|v| v.as_f64()) {
                state.player.set_volume(val);
                if active_uid != 0 && state.player.owner_user_id() == 0 {
                    state.player.set_owner_user_id(active_uid);
                }
            }
        }
        "repeat" => {
            if active_uid != 0 {
                if let Some(val) = req.value.and_then(|v| v.as_str().map(|s| s.to_string())) {
                    state
                        .queue
                        .set_repeat_for_session(&state.auth, active_gen, active_uid, &val)
                        .await;
                }
            }
        }
        "shuffle" => {
            if active_uid != 0 {
                if let Some(val) = req.value.and_then(|v| v.as_bool()) {
                    state
                        .queue
                        .set_shuffle_for_session(&state.auth, active_gen, active_uid, val)
                        .await;
                }
            }
        }
        "jump" => {
            if active_uid != 0 && state.queue.owner_user_id().await == active_uid {
                if let Some(idx) = req.value.and_then(|v| v.as_u64().map(|n| n as usize)) {
                    if let Some(t) = state.queue.jump_to(idx).await {
                        let _ = state.now_playing.write().await.insert(t.clone());
                        let _ = state
                            .play_trigger_tx
                            .send(QueuedPlay::new(t, state.player.pause_generation()));
                    }
                }
            }
        }
        "favorite" => {
            let track_id =
                if let Some(val) = req.value.and_then(|v| v.as_str().map(|s| s.to_string())) {
                    val
                } else if let Some(t) = state.queue.get_current_track_for(active_uid).await {
                    t.id
                } else {
                    String::new()
                };
            if !track_id.is_empty() {
                match state.catalogue.toggle_favorite_track(&track_id).await {
                    Ok(fav) => info!("Toggled favorite for {track_id}: {fav}"),
                    Err(e) => error!("Failed to toggle favorite for {track_id}: {e}"),
                }
            }
        }
        _ => {}
    }

    let cur_track = state.queue.get_current_track_for(active_uid).await;
    // The cast session is authoritative while it is active; mpv is stopped.
    let st = state
        .cast
        .snapshot_for(active_gen, active_uid)
        .map(|snapshot| snapshot.state)
        .unwrap_or_else(|| {
            if active_uid != 0 && state.player.owner_user_id() == active_uid {
                state.player.get_state()
            } else {
                PlaybackState::Stopped
            }
        });
    // The favourite flag is not part of the transport decision, and this
    // handler must never hold the transport lock across a TIDAL lookup: a
    // burst of skips would serialize here and starve the playback loop.
    drop(_playback_guard);
    let favorite = if let Some(ref t) = cur_track {
        state.catalogue.is_track_favorited(&t.id).await
    } else {
        false
    };
    let state_str = playback_state_str(st);
    json!({
        "status": "ok",
        "state": state_str,
        "track": cur_track,
        "favorite": favorite
    })
}

async fn handle_play(state: &AppState, req: PlayRequest) -> Value {
    let mut recent_to_record: Option<(u64, u64, RecentItem)> = None;
    let result = {
        let _playback_guard = state.playback_command_lock.clone().lock_owned().await;
        let Some(snap) = state.auth.session_snapshot().await.filter(|s| s.user_id != 0) else {
            return json!({ "ok": false, "error": "Not logged in" });
        };
        if let Some(track) = state
            .queue
            .set_queue_for_session(
                &state.auth,
                snap.generation,
                snap.user_id,
                req.tracks,
                req.index,
                req.context,
            )
            .await
        {
            state.player.set_owner_user_id(snap.user_id);
            if let Some(mut context) = req.recent_context {
                if context.item_type == "track" && context.track.is_none() {
                    context.track = Some(track.clone());
                }
                let context_ref = json!({
                    "id": context.id,
                    "title": context.title,
                    "subtitle": context.subtitle,
                    "type": context.item_type,
                    "artUrl": context.art_url,
                    "own": context.own
                });
                state
                    .queue
                    .set_context_ref_for(snap.user_id, Some(context_ref))
                    .await;
                recent_to_record = Some((snap.generation, snap.user_id, context));
            }
            // Update now_playing early so MPRIS clients see the new track immediately
            // (queue is source of truth; this keeps now_playing in sync for any direct readers).
            let _ = state.now_playing.write().await.insert(track.clone());
            let _ = state
                .play_trigger_tx
                .send(QueuedPlay::new(track.clone(), state.player.pause_generation()));
            json!({ "ok": true, "track": track })
        } else {
            json!({ "ok": false, "error": "No track found" })
        }
    };
    if let Some((auth_gen, uid, context)) = recent_to_record {
        record_recent_context(state, auth_gen, uid, context).await;
    }
    result
}

async fn get_user_albums(state: &AppState) -> Value {
    match state.catalogue.get_user_albums().await {
        Ok(albums) => json!({ "albums": albums }),
        Err(e) => json!({ "albums": [], "error": e }),
    }
}

async fn get_user_artists(state: &AppState) -> Value {
    match state.catalogue.get_user_artists().await {
        Ok(artists) => json!({ "artists": artists }),
        Err(e) => json!({ "artists": [], "error": e }),
    }
}

async fn get_queue(state: &AppState) -> Value {
    let uid = state
        .auth
        .session_snapshot()
        .await
        .map(|s| s.user_id)
        .unwrap_or(0);
    let q = state.queue.get_state_for(uid).await;
    json!({
        "tracks": q.tracks,
        "index": q.current_index,
        "context": q.playing_context,
        "context_ref": q.context_ref
    })
}

async fn append_queue(state: &AppState, req: QueueAppendRequest) -> Value {
    let _playback_guard = state.playback_command_lock.clone().lock_owned().await;
    let Some(snap) = state.auth.session_snapshot().await.filter(|s| s.user_id != 0) else {
        return json!({ "ok": false, "error": "Not logged in" });
    };
    let ok = state
        .queue
        .append_for_session(&state.auth, snap.generation, snap.user_id, req.tracks)
        .await;
    if ok {
        json!({ "ok": true })
    } else {
        json!({ "ok": false, "error": "Session changed" })
    }
}

/// The cached device list; `refresh: true` forces a fresh mDNS sweep. A plain
/// poll never blocks on the network for longer than the cache is fresh.
async fn get_cast_devices(state: &AppState, params: CastDevicesParams) -> Value {
    let refresh = match params.refresh {
        Some(Value::Bool(value)) => value,
        Some(Value::String(value)) => matches!(value.as_str(), "1" | "true" | "yes"),
        _ => false,
    };
    let devices = state.cast.devices(refresh).await;
    json!({
        "devices": devices,
        "last_used_id": state.cast.last_used()
    })
}

async fn cast_connect(state: &AppState, req: CastConnectRequest) -> Value {
    let Some(snap) = state.auth.session_snapshot().await.filter(|s| s.user_id != 0) else {
        return json!({ "ok": false, "error": "Not logged in" });
    };
    match state
        .cast
        .connect(&req.device_id, snap.generation, snap.user_id)
        .await
    {
        Ok(device) => json!({ "ok": true, "device": device }),
        Err(error) => json!({ "ok": false, "error": error }),
    }
}

async fn cast_disconnect(state: &AppState) -> Value {
    match state.cast.disconnect().await {
        Ok(()) => json!({ "ok": true }),
        Err(error) => json!({ "ok": false, "error": error }),
    }
}

async fn get_mixes(state: &AppState) -> Value {
    match state.catalogue.get_mixes().await {
        Ok(mixes) => json!({ "mixes": mixes }),
        Err(e) => json!({ "mixes": [], "error": e }),
    }
}

async fn get_playlists(state: &AppState) -> Value {
    let uid = state
        .auth
        .session_snapshot()
        .await
        .map(|s| s.user_id)
        .unwrap_or(0);
    match state.catalogue.get_playlists().await {
        Ok(mut playlists) => {
            let recent = state.recent.read().await.merged_items_for(uid, now_secs());
            sort_playlists_by_recent(&mut playlists, &recent);
            json!({ "playlists": playlists })
        }
        Err(e) => json!({ "playlists": [], "error": e }),
    }
}

/// Recently played playlists first (most recent first), then the catalogue
/// order for everything that has not been played from this device.
fn sort_playlists_by_recent(playlists: &mut [PlaylistItem], recent: &[RecentItem]) {
    let order: std::collections::HashMap<&str, usize> = recent
        .iter()
        .filter(|item| item.item_type == "playlist")
        .enumerate()
        .map(|(index, item)| (item.id.as_str(), index))
        .collect();
    playlists.sort_by_key(|playlist| {
        order
            .get(playlist.id.as_str())
            .copied()
            .unwrap_or(usize::MAX)
    });
}

fn track_page_json(page: TrackPage) -> Value {
    json!({
        "tracks": page.tracks,
        "total": page.total,
        "next_offset": page.next_offset
    })
}

fn track_page_error(error: String) -> Value {
    json!({
        "tracks": [],
        "total": 0,
        "next_offset": null,
        "error": error
    })
}

async fn get_playlist_tracks(state: &AppState, params: PagedIdParams) -> Value {
    match state
        .catalogue
        .get_playlist_tracks_page(&params.id, params.offset, params.limit)
        .await
    {
        Ok(page) => track_page_json(page),
        Err(e) => track_page_error(e),
    }
}

async fn get_playlist_info(state: &AppState, params: IdParams) -> Value {
    match state.catalogue.get_playlist_info(&params.id).await {
        Ok(info) => info,
        Err(e) => json!({ "error": e }),
    }
}

async fn create_playlist(state: &AppState, req: PlaylistCreateRequest) -> Value {
    let title = req.title.trim();
    if title.is_empty() {
        return json!({ "error": "title is required" });
    }
    match state
        .catalogue
        .create_playlist(title, req.description.trim())
        .await
    {
        Ok(playlist) => playlist,
        Err(e) => json!({ "error": e }),
    }
}

async fn update_playlist(state: &AppState, req: PlaylistUpdateRequest) -> Value {
    // Partial updates fall back to the current values, so callers that only
    // rename (or only edit the description) do not have to send both. A
    // privacy-only update skips the metadata call entirely.
    if req.title.is_some() || req.description.is_some() {
        let (title, description) = match (req.title, req.description) {
            (Some(title), Some(description)) => (title, description),
            (title, description) => match state.catalogue.get_playlist_info(&req.id).await {
                Ok(info) => (
                    title.unwrap_or_else(|| {
                        info.get("title")
                            .and_then(|value| value.as_str())
                            .unwrap_or_default()
                            .to_string()
                    }),
                    description.unwrap_or_else(|| {
                        info.get("description")
                            .and_then(|value| value.as_str())
                            .unwrap_or_default()
                            .to_string()
                    }),
                ),
                Err(e) => return json!({ "error": e }),
            },
        };

        if title.trim().is_empty() {
            return json!({ "error": "title is required" });
        }

        if let Err(e) = state
            .catalogue
            .update_playlist(&req.id, title.trim(), description.trim())
            .await
        {
            return json!({ "error": e });
        }
    }

    let mut response = json!({ "ok": true });
    if let Some(public) = req.public {
        if let Err(e) = state.catalogue.set_playlist_public(&req.id, public).await {
            return json!({ "error": e });
        }
        response["public"] = Value::Bool(public);
    }

    response
}

async fn delete_playlist(state: &AppState, req: PlaylistIdRequest) -> Value {
    match state.catalogue.delete_playlist(&req.id).await {
        Ok(ok) => json!({ "ok": ok }),
        Err(e) => json!({ "error": e }),
    }
}

async fn add_playlist_tracks(state: &AppState, req: PlaylistAddRequest) -> Value {
    match state
        .catalogue
        .add_tracks_to_playlist(&req.id, &req.track_ids)
        .await
    {
        Ok(added) => json!({ "ok": true, "added": added }),
        Err(e) => json!({ "error": e }),
    }
}

async fn remove_playlist_tracks(state: &AppState, req: PlaylistRemoveRequest) -> Value {
    match state
        .catalogue
        .remove_playlist_items(&req.id, &req.indices)
        .await
    {
        Ok(ok) => json!({ "ok": ok }),
        Err(e) => json!({ "error": e }),
    }
}

async fn remove_playlist_track(state: &AppState, req: PlaylistRemoveTrackRequest) -> Value {
    match state
        .catalogue
        .remove_playlist_item_by_track(&req.id, &req.track_id)
        .await
    {
        Ok(removed) => json!({ "ok": true, "removed": removed }),
        Err(e) => json!({ "error": e }),
    }
}

async fn move_playlist_track(state: &AppState, req: PlaylistMoveRequest) -> Value {
    match state
        .catalogue
        .move_playlist_item(&req.id, req.from, req.to)
        .await
    {
        Ok(ok) => json!({ "ok": ok }),
        Err(e) => json!({ "error": e }),
    }
}

async fn get_mix_tracks(state: &AppState, params: IdParams) -> Value {
    match state.catalogue.get_mix_tracks(&params.id).await {
        Ok(tracks) => json!({ "tracks": tracks }),
        Err(e) => json!({ "tracks": [], "error": e }),
    }
}

async fn get_favorites(state: &AppState, params: PagedParams) -> Value {
    let limit = u32::try_from(params.limit).unwrap_or(u32::MAX);
    let offset = u32::try_from(params.offset).unwrap_or(u32::MAX);
    match state.catalogue.get_favorites_page(limit, offset).await {
        Ok(page) => track_page_json(page),
        Err(e) => track_page_error(e),
    }
}

/// Toggles an album, artist, or playlist favourite. Track favourites keep
/// going through `playback.action` because `status` mirrors the current
/// track's flag.
async fn toggle_favorite(state: &AppState, req: FavoriteRequest) -> Value {
    let result = match req.item_type.as_str() {
        "album" => state.catalogue.toggle_favorite_album(&req.id).await,
        "artist" => state.catalogue.toggle_favorite_artist(&req.id).await,
        "playlist" => state.catalogue.toggle_favorite_playlist(&req.id).await,
        other => Err(format!("Unsupported favourite type: {other}")),
    };
    match result {
        Ok(favorite) => json!({ "favorite": favorite }),
        Err(e) => json!({ "favorite": null, "error": e }),
    }
}

async fn get_recent(state: &AppState) -> Value {
    let Some(snap) = state.auth.session_snapshot().await.filter(|s| s.user_id != 0) else {
        return json!({ "items": [], "shortcuts": [] });
    };
    let (items, shortcuts) = {
        let store = state.recent.read().await;
        (
            store.merged_items_for(snap.user_id, now_secs()),
            store.shortcut_items_for(snap.user_id),
        )
    };
    spawn_recent_sync(state.clone(), false);
    json!({ "items": items, "shortcuts": shortcuts })
}

async fn record_recent_context(state: &AppState, auth_gen: u64, uid: u64, item: RecentItem) {
    if uid == 0 {
        return;
    }
    let local_to_save = {
        let mut store = state.recent.write().await;
        let current = state.auth.session_snapshot().await;
        if current
            .as_ref()
            .is_none_or(|c| c.generation != auth_gen || c.user_id != uid)
        {
            return;
        }
        if !store.record_local(uid, item, now_secs()) {
            return;
        }
        store.local_snapshot()
    };
    let state_dir = AuthManager::state_dir();
    if persist_account_state(
        &state.auth,
        &state.state_io_lock,
        &state_dir,
        "recent_contexts.json",
        auth_gen,
        uid,
        &local_to_save,
    )
    .await
    {
        let _ = state.events.send(crate::rpc::Event::RecentChanged);
    }
}

async fn get_artist(state: &AppState, params: IdParams) -> Value {
    match state.catalogue.get_artist(&params.id).await {
        Ok(data) => data,
        Err(e) => json!({ "error": e }),
    }
}

async fn get_artist_image(state: &AppState, params: IdParams) -> Value {
    match state.catalogue.get_artist_image_url(&params.id).await {
        Ok(art_url) => json!({ "id": params.id, "art_url": art_url }),
        Err(e) => json!({ "id": params.id, "art_url": null, "error": e }),
    }
}

async fn get_artist_radio(state: &AppState, params: IdParams) -> Value {
    match state.catalogue.get_artist_radio(&params.id).await {
        Ok(tracks) => json!({ "tracks": tracks }),
        Err(e) => json!({ "tracks": [], "error": e }),
    }
}

async fn get_album(state: &AppState, params: AlbumParams) -> Value {
    match state
        .catalogue
        .get_album(&params.id, params.track_limit)
        .await
    {
        Ok(data) => data,
        Err(e) => json!({ "error": e }),
    }
}

async fn get_album_tracks(state: &AppState, params: PagedIdParams) -> Value {
    match state
        .catalogue
        .get_album_tracks_page(&params.id, params.offset, params.limit)
        .await
    {
        Ok(page) => track_page_json(page),
        Err(e) => track_page_error(e),
    }
}

async fn search_catalogue(state: &AppState, params: SearchParams) -> Value {
    match state.catalogue.search(&params.q).await {
        Ok(res) => serde_json::to_value(res).unwrap_or_default(),
        Err(e) => json!({
            "tracks": [], "artists": [], "albums": [], "playlists": [], "error": e
        }),
    }
}

async fn get_discover(state: &AppState) -> Value {
    match state.catalogue.get_discover().await {
        Ok(sections) => json!({ "sections": sections }),
        Err(e) => json!({ "sections": [], "error": e }),
    }
}

async fn get_discover_section(state: &AppState, params: DiscoverSectionParams) -> Value {
    match state
        .catalogue
        .get_discover_section(&params.id, &params.title, &params.kind, &params.view_all)
        .await
    {
        Ok(section) => serde_json::to_value(section).unwrap_or_default(),
        Err(e) => json!({
            "id": params.id,
            "title": params.title,
            "kind": params.kind,
            "view_all": params.view_all,
            "tracks": [],
            "albums": [],
            "playlists": [],
            "artists": [],
            "error": e
        }),
    }
}

async fn get_lyrics(state: &AppState, params: LyricsParams) -> Value {
    match state
        .catalogue
        .get_lyrics(
            &params.track_id,
            &params.title,
            &params.artist,
            params.duration,
        )
        .await
    {
        Ok(res) => serde_json::to_value(res).unwrap_or_default(),
        Err(e) => json!({ "synced": false, "subtitles": "", "text": "", "error": e }),
    }
}

/// Builds the serialized account-transition hooks for both direct PKCE sign-in
/// paths (`auth.pkce.start` clipboard watcher and `auth.pkce.complete`).
///
/// The hooks hold `playback_command_lock` across the token publish (matching
/// `auth_logout`'s lock order), clear all previous-account playback, queue,
/// cast, and cache state BEFORE `AuthManager::tokens` switches to the incoming
/// user, and prune foreign on-disk state files under `state_io_lock` right
/// after `tokens.generation` advances.
pub(crate) fn pkce_login_hooks_with_dir(
    state: &AppState,
    state_dir: std::path::PathBuf,
) -> PkceLoginHooks {
    let lock_state = state.clone();
    let before_state = state.clone();
    let after_state = state.clone();

    PkceLoginHooks {
        lock_transition: Arc::new(move || {
            let lock = lock_state.playback_command_lock.clone();
            Box::pin(async move {
                let guard = lock.lock_owned().await;
                Box::new(guard) as Box<dyn std::any::Any + Send>
            })
        }),
        before_publish: Arc::new(move |previous_uid, new_uid| {
            let state = before_state.clone();
            Box::pin(async move {
                state.catalogue.clear_cache();
                *state.active_play.lock().unwrap_or_else(|e| e.into_inner()) = None;
                state.playback_reporter.clear();

                let queue_owner = state.queue.owner_user_id().await;
                let player_owner = state.player.owner_user_id();
                let cast_owner = state
                    .cast
                    .snapshot()
                    .map(|s| s.owner_user_id)
                    .unwrap_or(0);
                let foreign_playback = (queue_owner != 0 && queue_owner != new_uid)
                    || (player_owner != 0 && player_owner != new_uid)
                    || (cast_owner != 0 && cast_owner != new_uid);
                let same_account =
                    previous_uid != 0 && previous_uid == new_uid && !foreign_playback;

                if !same_account {
                    state.cast.disconnect_for_logout().await;
                    state.player.reset_for_logout();
                    state.queue.clear().await;
                    *state.now_playing.write().await = None;
                    *state.playback_error.write().await = None;
                }

                state
                    .recent_searches
                    .write()
                    .await
                    .clear_if_foreign(new_uid);
                state.recent.write().await.clear_if_foreign(new_uid);
            })
        }),
        after_publish: Arc::new(move |previous_uid, new_uid| {
            let state = after_state.clone();
            let state_dir = state_dir.clone();
            Box::pin(async move {
                state.catalogue.clear_cache();
                *state.active_play.lock().unwrap_or_else(|e| e.into_inner()) = None;
                state.playback_reporter.clear();

                if previous_uid != 0 && previous_uid == new_uid {
                    if let Some(snap) = state
                        .auth
                        .session_snapshot()
                        .await
                        .filter(|s| s.user_id == new_uid)
                    {
                        state.cast.adopt_auth_generation(snap.user_id, snap.generation);
                    }
                }

                let recent_cleared = {
                    state
                        .recent_searches
                        .write()
                        .await
                        .clear_if_foreign(new_uid);
                    state.recent.write().await.clear_if_foreign(new_uid)
                };
                prune_foreign_account_state_files(&state.state_io_lock, &state_dir, new_uid).await;
                if previous_uid != new_uid || recent_cleared {
                    let _ = state.events.send(crate::rpc::Event::RecentChanged);
                }
            })
        }),
    }
}

fn pkce_login_hooks(state: &AppState) -> PkceLoginHooks {
    pkce_login_hooks_with_dir(state, AuthManager::state_dir())
}

async fn auth_pkce_start(state: &AppState) -> Value {
    match state.auth.start_pkce_auth(pkce_login_hooks(state)).await {
        Ok(res) => serde_json::to_value(res).unwrap_or_default(),
        Err(e) => json!({ "error": e }),
    }
}

async fn auth_pkce_complete(state: &AppState, params: AuthPkceCompleteParams) -> Value {
    match state
        .auth
        .complete_pkce_auth(&params.redirect_url, pkce_login_hooks(state))
        .await
    {
        Ok(success) => json!({ "success": success }),
        Err(e) => json!({ "success": false, "error": e }),
    }
}

async fn auth_pkce_status(state: &AppState) -> Value {
    serde_json::to_value(state.auth.pkce_status().await).unwrap_or_default()
}

async fn auth_pkce_cancel(state: &AppState) -> Value {
    state.auth.cancel_pkce_auth().await;
    json!({ "ok": true })
}

async fn get_auth_profile(state: &AppState) -> Value {
    let Some(snap) = state.auth.session_snapshot().await else {
        return json!({ "logged_in": false });
    };
    match state.catalogue.get_user_profile().await {
        Ok(profile) => {
            // Discard if the user logged out or switched accounts while the
            // profile request was in flight.
            let current = state.auth.session_snapshot().await;
            if current
                .as_ref()
                .is_none_or(|c| c.generation != snap.generation || c.user_id != snap.user_id)
            {
                return json!({ "logged_in": false });
            }
            let email = profile.get("email").and_then(|v| v.as_str()).unwrap_or("");
            let username = profile
                .get("username")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let avatar_url = CatalogueManager::format_art_url(
                profile.get("picture").and_then(|v| v.as_str()),
                320,
            )
            .unwrap_or_default();
            // The account id anchors the web profile link
            // (https://tidal.com/user/<id>) in the widget context menu.
            json!({
                "logged_in": true,
                "id": snap.user_id,
                "email": email,
                "username": username,
                "avatar_url": avatar_url
            })
        }
        Err(e) => json!({ "logged_in": true, "error": e }),
    }
}

async fn auth_logout(state: &AppState) -> Value {
    let _playback_guard = state.playback_command_lock.clone().lock_owned().await;
    // Discard any in-progress listen before stopping playback so tearing down
    // mpv/cast cannot finalize and enqueue an event for the outgoing account.
    *state.active_play.lock().unwrap_or_else(|e| e.into_inner()) = None;
    state.cast.disconnect_for_logout().await;
    state.player.reset_for_logout();
    state.queue.clear().await;
    state.auth.logout().await;
    // Re-clear after auth.logout() advances the session generation so any
    // concurrent tracker tick or sync task cannot leave a stale play, queue
    // entry, or cached file behind.
    *state.active_play.lock().unwrap_or_else(|e| e.into_inner()) = None;
    state.playback_reporter.clear();
    state.catalogue.clear_cache();
    {
        state.recent_searches.write().await.clear();
        state.recent.write().await.clear();
        *state.now_playing.write().await = None;
        *state.playback_error.write().await = None;
    }
    let _ = state.events.send(crate::rpc::Event::RecentChanged);
    clear_account_state_files(&state.state_io_lock, &AuthManager::state_dir()).await;
    json!({ "ok": true })
}

const MAX_RECENT_SEARCHES: usize = 6;

async fn get_recent_searches(state: &AppState) -> Value {
    let Some(snap) = state.auth.session_snapshot().await.filter(|s| s.user_id != 0) else {
        return json!({ "searches": [] });
    };
    let searches = state.recent_searches.read().await.queries_for(snap.user_id);
    json!({ "searches": searches })
}

async fn add_recent_search(state: &AppState, req: AddSearchRequest) -> Value {
    let Some(snap) = state.auth.session_snapshot().await.filter(|s| s.user_id != 0) else {
        return json!({ "ok": true });
    };
    let updated = {
        let mut store = state.recent_searches.write().await;
        let current = state.auth.session_snapshot().await;
        if current
            .as_ref()
            .is_none_or(|c| c.generation != snap.generation || c.user_id != snap.user_id)
        {
            return json!({ "ok": true });
        }
        store.add(snap.user_id, req.query)
    };
    if let Some(queries) = updated {
        persist_account_state(
            &state.auth,
            &state.state_io_lock,
            &AuthManager::state_dir(),
            "recent_searches.json",
            snap.generation,
            snap.user_id,
            &queries,
        )
        .await;
    }
    json!({ "ok": true })
}

async fn clear_recent_searches(state: &AppState) -> Value {
    {
        let mut store = state.recent_searches.write().await;
        store.clear();
    }
    clear_account_state_file(
        &state.state_io_lock,
        &AuthManager::state_dir(),
        "recent_searches.json",
    )
    .await;
    json!({ "ok": true })
}

/// Routes one request to its handler. Transport-level failures (unknown
/// method, malformed params) are `Err`; handler-level failures keep the
/// existing `{ "error": ... }` result shape so the UI can show partial data.
pub async fn dispatch(state: &AppState, method: &str, params: Value) -> Result<Value, String> {
    let result = match method {
        "status" => status_json(state, true).await,
        "playback.action" => handle_action(state, decode(params)?).await,
        "playback.play" => handle_play(state, decode(params)?).await,
        "queue.get" => get_queue(state).await,
        "queue.append" => append_queue(state, decode(params)?).await,
        "cast.devices" => get_cast_devices(state, decode(params)?).await,
        "cast.connect" => cast_connect(state, decode(params)?).await,
        "cast.disconnect" => cast_disconnect(state).await,
        "library.mixes" => get_mixes(state).await,
        "library.playlists" => get_playlists(state).await,
        "library.albums" => get_user_albums(state).await,
        "library.artists" => get_user_artists(state).await,
        "library.playlist" => get_playlist_tracks(state, decode(params)?).await,
        "library.playlist.info" => get_playlist_info(state, decode(params)?).await,
        "library.playlist.create" => create_playlist(state, decode(params)?).await,
        "library.playlist.update" => update_playlist(state, decode(params)?).await,
        "library.playlist.delete" => delete_playlist(state, decode(params)?).await,
        "library.playlist.add" => add_playlist_tracks(state, decode(params)?).await,
        "library.playlist.remove" => remove_playlist_tracks(state, decode(params)?).await,
        "library.playlist.remove_track" => remove_playlist_track(state, decode(params)?).await,
        "library.playlist.move" => move_playlist_track(state, decode(params)?).await,
        "library.mix" => get_mix_tracks(state, decode(params)?).await,
        "library.favorites" => get_favorites(state, decode(params)?).await,
        "library.favorite" => toggle_favorite(state, decode(params)?).await,
        "library.recent" => get_recent(state).await,
        "artist" => get_artist(state, decode(params)?).await,
        "artist.image" => get_artist_image(state, decode(params)?).await,
        "artist.radio" => get_artist_radio(state, decode(params)?).await,
        "album" => get_album(state, decode(params)?).await,
        "album.tracks" => get_album_tracks(state, decode(params)?).await,
        "search" => search_catalogue(state, decode(params)?).await,
        "discover" => get_discover(state).await,
        "discover.section" => get_discover_section(state, decode(params)?).await,
        "lyrics" => get_lyrics(state, decode(params)?).await,
        "auth.pkce.start" => auth_pkce_start(state).await,
        "auth.pkce.complete" => auth_pkce_complete(state, decode(params)?).await,
        "auth.pkce.status" => auth_pkce_status(state).await,
        "auth.pkce.cancel" => auth_pkce_cancel(state).await,
        "auth.profile" => get_auth_profile(state).await,
        "auth.logout" => auth_logout(state).await,
        "library.searches.recent" => get_recent_searches(state).await,
        "library.searches.recent.add" => add_recent_search(state, decode(params)?).await,
        "library.searches.recent.clear" => clear_recent_searches(state).await,
        other => return Err(format!("unknown method: {other}")),
    };
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::{sort_playlists_by_recent, LocalRecentEntry, RecentStore, RECENT_OVERLAY_TTL_SECS};
    use crate::catalogue::{HomeRecentFeed, PlaylistItem, RecentItem};
    use std::time::Instant;

    fn feed(recent: Vec<RecentItem>) -> HomeRecentFeed {
        HomeRecentFeed {
            shortcuts: Vec::new(),
            recent,
        }
    }

    fn playlist(id: &str) -> PlaylistItem {
        PlaylistItem {
            id: id.into(),
            title: format!("playlist {id}"),
            description: None,
            art_url: None,
            track_count: None,
        }
    }

    fn recent(item_type: &str, id: &str) -> RecentItem {
        RecentItem {
            id: id.into(),
            title: format!("{item_type} {id}"),
            subtitle: None,
            item_type: item_type.into(),
            art_url: None,
            own: None,
            track: None,
        }
    }

    #[test]
    fn playlists_sort_by_recent_playlist_contexts_and_keep_the_rest() {
        let mut playlists = vec![playlist("a"), playlist("b"), playlist("c")];
        let recent = vec![
            recent("album", "b"),
            recent("playlist", "c"),
            recent("playlist", "a"),
        ];
        sort_playlists_by_recent(&mut playlists, &recent);
        assert_eq!(
            playlists
                .iter()
                .map(|playlist| playlist.id.as_str())
                .collect::<Vec<_>>(),
            vec!["c", "a", "b"]
        );
    }

    #[test]
    fn recent_store_moves_duplicates_to_front_and_keeps_types_distinct() {
        let mut store = RecentStore::default();
        assert!(store.record_local(42, recent("album", "1"), 100));
        assert!(store.record_local(42, recent("playlist", "1"), 101));
        let merged = store.merged_items_for(42, 101);
        assert_eq!(merged[0].item_type, "playlist");
        assert_eq!(merged[1].item_type, "album");
        // Another account (or logged out) never sees user 42's history.
        assert!(store.merged_items_for(99, 101).is_empty());
        assert!(store.merged_items_for(0, 101).is_empty());
    }

    #[test]
    fn recent_store_rejects_invalid_items_and_caps_at_ten() {
        let mut store = RecentStore::default();
        assert!(!store.record_local(0, recent("playlist", "1"), 100));
        assert!(!store.record_local(42, recent("playlist", ""), 100));
        for index in 0..15 {
            assert!(store.record_local(42, recent("playlist", &index.to_string()), 100 + index));
        }
        let merged = store.merged_items_for(42, 115);
        assert_eq!(merged.len(), 10);
        assert_eq!(merged[0].id, "14");
        assert_eq!(merged[9].id, "5");
    }

    #[test]
    fn recent_store_overlays_local_play_until_remote_catches_up_or_moves() {
        let mut store = RecentStore::from_persisted(
            42,
            Vec::new(),
            feed(vec![recent("album", "remote-1"), recent("playlist", "remote-2")]),
        );
        // Play album-local here: immediately shows at slot 0 ahead of remote.
        assert!(store.record_local(42, recent("album", "local-1"), 1_000));
        let merged = store.merged_items_for(42, 1_005);
        assert_eq!(
            merged.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(),
            vec!["local-1", "remote-1", "remote-2"]
        );

        // Remote sync returns unchanged list before TIDAL indexes the play:
        // local overlay stays on top.
        let (changed, _) = store.apply_remote(
            feed(vec![recent("album", "remote-1"), recent("playlist", "remote-2")]),
            42,
            Instant::now(),
            1_010,
        );
        assert!(!changed);
        assert_eq!(store.merged_items_for(42, 1_010)[0].id, "local-1");

        // Remote sync shows another device played `phone-1`: clears stale local
        // overlay so the newer cross-device play sits at slot 0.
        let (changed, local_dirty) = store.apply_remote(
            feed(vec![
                recent("album", "phone-1"),
                recent("album", "remote-1"),
                recent("playlist", "remote-2"),
            ]),
            42,
            Instant::now(),
            1_020,
        );
        assert!(changed);
        assert!(local_dirty);
        assert_eq!(
            store
                .merged_items_for(42, 1_020)
                .iter()
                .map(|i| i.id.as_str())
                .collect::<Vec<_>>(),
            vec!["phone-1", "remote-1", "remote-2"]
        );
    }

    #[test]
    fn recent_store_deduplicates_artist_top_tracks_against_remote_artist() {
        let mut store =
            RecentStore::from_persisted(42, Vec::new(), feed(vec![recent("album", "1")]));
        store.record_local(42, recent("artistTopTracks", "77"), 1_000);
        // TIDAL reports the same artist as type "artist" at head.
        let (_, local_dirty) = store.apply_remote(
            feed(vec![recent("artist", "77"), recent("album", "1")]),
            42,
            Instant::now(),
            1_060,
        );
        assert!(local_dirty);
        let merged = store.merged_items_for(42, 1_060);
        assert_eq!(merged.len(), 2);
        assert_eq!(merged[0].item_type, "artist");
        assert_eq!(merged[0].id, "77");
    }

    #[test]
    fn recent_store_falls_back_to_legacy_local_entries_when_remote_empty_and_expires_overlay() {
        let legacy = LocalRecentEntry {
            item: recent("playlist", "old"),
            played_at: 0,
            pending: false,
            remote_head_at_play: None,
        };
        let mut store = RecentStore::from_persisted(42, vec![legacy], HomeRecentFeed::default());
        // Offline / pre-first-sync fallback uses persisted local entries for the owning account.
        assert_eq!(store.merged_items_for(42, 1_000)[0].id, "old");

        // Once remote arrives, legacy entries stay out of the overlay, and
        // unconfirmed local plays expire after RECENT_OVERLAY_TTL_SECS.
        store.apply_remote(
            HomeRecentFeed {
                shortcuts: vec![recent("playlist", "short-1")],
                recent: vec![recent("album", "remote")],
            },
            42,
            Instant::now(),
            1_000,
        );
        assert_eq!(store.shortcut_items_for(42).len(), 1);
        assert_eq!(store.shortcut_items_for(42)[0].id, "short-1");
        assert!(store.shortcut_items_for(99).is_empty());
        store.record_local(42, recent("track", "skipped"), 1_000);
        assert_eq!(store.merged_items_for(42, 1_005)[0].id, "skipped");
        assert_eq!(
            store.merged_items_for(42, 1_000 + RECENT_OVERLAY_TTL_SECS + 1)[0].id,
            "remote"
        );
    }

    #[test]
    fn recent_and_search_stores_isolate_accounts_on_switch() {
        let mut recent_store = RecentStore::from_persisted(
            0,
            Vec::new(),
            feed(vec![recent("album", "should-be-dropped")]),
        );
        assert!(recent_store.merged_items(100).is_empty());

        assert!(recent_store.record_local(1001, recent("album", "a-1"), 100));
        assert_eq!(recent_store.merged_items_for(1001, 100).len(), 1);
        assert!(recent_store.merged_items_for(2002, 100).is_empty());

        // Switching to user 2002 clears user 1001's data.
        recent_store.apply_remote(
            feed(vec![recent("album", "b-1")]),
            2002,
            Instant::now(),
            101,
        );
        assert!(recent_store.merged_items_for(1001, 101).is_empty());
        assert_eq!(recent_store.merged_items_for(2002, 101)[0].id, "b-1");

        let mut searches = super::RecentSearchesStore::from_persisted(1001, vec!["jazz".into()]);
        assert_eq!(searches.queries_for(1001), vec!["jazz".to_string()]);
        assert!(searches.queries_for(2002).is_empty());
        assert!(searches.queries_for(0).is_empty());
        searches.clear_if_foreign(2002);
        assert!(searches.queries_for(1001).is_empty());
    }

    async fn test_app_state(user_id: u64, generation: u64) -> super::AppState {
        use crate::auth::{AuthManager, SessionTokens};
        use crate::cast::CastManager;
        use crate::catalogue::CatalogueManager;
        use crate::events::PlaybackReporter;
        use crate::mpv::MpvPlayer;
        use crate::queue::QueueManager;
        use std::sync::Arc;
        use tokio::sync::{Mutex, RwLock};

        let (eos_tx, _eos_rx) = tokio::sync::mpsc::unbounded_channel();
        let (refresh_tx, _refresh_rx) = tokio::sync::mpsc::unbounded_channel();
        let (stall_tx, _stall_rx) = tokio::sync::mpsc::unbounded_channel();
        let (started_tx, _started_rx) = tokio::sync::mpsc::unbounded_channel();
        let (play_tx, _play_rx) = tokio::sync::mpsc::unbounded_channel();
        let (cast_event_tx, _cast_event_rx) = tokio::sync::mpsc::unbounded_channel();
        let (events_tx, _) = tokio::sync::broadcast::channel(16);

        let tokens = if user_id == 0 {
            SessionTokens {
                generation,
                ..SessionTokens::default()
            }
        } else {
            SessionTokens {
                access_token: format!("access-{user_id}-{generation}"),
                refresh_token: format!("refresh-{user_id}"),
                user_id,
                client_id: "6BDSRdpK9hqEBTgU".to_string(),
                country_code: "US".to_string(),
                expires_at: 2_000_000_000,
                generation,
            }
        };
        let auth = Arc::new(AuthManager::new_for_test(tokens));
        let player = Arc::new(MpvPlayer::new(eos_tx, refresh_tx, stall_tx, started_tx).unwrap());
        let queue = Arc::new(QueueManager::new());
        let catalogue = Arc::new(CatalogueManager::new(auth.clone()));
        let playback_error = Arc::new(RwLock::new(None));
        let cast = CastManager::start(
            auth.clone(),
            player.clone(),
            queue.clone(),
            catalogue.clone(),
            play_tx.clone(),
            cast_event_tx,
            playback_error.clone(),
        )
        .await;
        let recent_sync_notify = Arc::new(tokio::sync::Notify::new());
        let playback_reporter =
            PlaybackReporter::spawn(auth.clone(), catalogue.clone(), recent_sync_notify);

        super::AppState {
            player,
            queue,
            catalogue,
            auth,
            cast,
            playback_reporter,
            active_play: Arc::new(std::sync::Mutex::new(None)),
            recent_searches: Arc::new(RwLock::new(super::RecentSearchesStore::default())),
            recent: Arc::new(RwLock::new(RecentStore::default())),
            state_io_lock: Arc::new(Mutex::new(())),
            playback_command_lock: Arc::new(Mutex::new(())),
            play_trigger_tx: play_tx,
            now_playing: Arc::new(RwLock::new(None)),
            playback_error,
            events: events_tx,
        }
    }

    #[tokio::test]
    async fn direct_sign_in_clears_previous_account_before_publishing_and_blocks_persistence_leak() {
        use crate::auth::ParsedPkceSession;
        use crate::queue::{QueueSnapshot, TrackItem};
        use crate::state_store::{load_account_state, persist_account_state};
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::Arc;
        use std::time::Duration;

        let dir = std::env::temp_dir().join(format!(
            "omarchy-tidalplayer-direct-signin-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let state = test_app_state(1001, 1).await;
        let track_a = TrackItem {
            id: "track-a-1".into(),
            title: "Account A Song".into(),
            artist: "Artist A".into(),
            duration: 210.0,
            ..Default::default()
        };
        state
            .queue
            .set_queue_for_account(1001, vec![track_a.clone()], 0, Some("Account A Mix".into()))
            .await;
        state.queue.set_shuffle_for_account(1001, true).await;
        state.queue.set_repeat_for_account(1001, "all").await;
        state.player.set_owner_user_id(1001);
        state.player.restore_parked_state(&track_a, 42.5).unwrap();
        *state.now_playing.write().await = Some(track_a.clone());
        *state.playback_error.write().await = Some(super::PlaybackError {
            id: 1,
            message: "Account A error".into(),
        });
        state
            .recent_searches
            .write()
            .await
            .add(1001, "account a query".into());
        state
            .recent
            .write()
            .await
            .record_local(1001, recent("album", "album-a"), 100);

        // Seed Account A's persisted queue & playback files on disk.
        let snap_a = state.queue.snapshot_for(1001).await.unwrap();
        assert!(
            persist_account_state(
                &state.auth,
                &state.state_io_lock,
                &dir,
                "queue.json",
                1,
                1001,
                &snap_a,
            )
            .await
        );
        let player_a = crate::current_player_state_with_cast_for(
            &state.player,
            &state.queue,
            Some(&state.cast),
            1001,
        )
        .await
        .unwrap();
        assert!(
            persist_account_state(
                &state.auth,
                &state.state_io_lock,
                &dir,
                "playback.json",
                1,
                1001,
                &player_a,
            )
            .await
        );

        // Run concurrent status/queue readers AND persist-task loops across the
        // entire direct sign-in transition from Account A (1001) to Account B (2002).
        let stop = Arc::new(AtomicBool::new(false));
        let observer_stop = stop.clone();
        let observer_state = state.clone();
        let observer_dir = dir.clone();
        let observer = tokio::spawn(async move {
            while !observer_stop.load(Ordering::Relaxed) {
                let status = super::status_json(&observer_state, true).await;
                if status["user"]["user_id"].as_u64() == Some(2002) {
                    assert!(
                        status["track"].is_null(),
                        "Account B status must never expose Account A track: {status}"
                    );
                    assert_eq!(status["shuffle"].as_bool(), Some(false));
                    assert_eq!(status["repeat"].as_str(), Some("off"));
                    assert!(status["playback_error"].is_null());
                }
                let q = super::get_queue(&observer_state).await;
                if observer_state
                    .auth
                    .session_snapshot()
                    .await
                    .is_some_and(|s| s.user_id == 2002)
                {
                    assert_eq!(
                        q["tracks"].as_array().map(|a| a.len()).unwrap_or(0),
                        0,
                        "Account B queue must never expose Account A tracks: {q}"
                    );
                }
                if let Some(snap) = observer_state
                    .auth
                    .session_snapshot()
                    .await
                    .filter(|s| s.user_id != 0)
                {
                    if let Some(qsnap) = observer_state.queue.snapshot_for(snap.user_id).await {
                        persist_account_state(
                            &observer_state.auth,
                            &observer_state.state_io_lock,
                            &observer_dir,
                            "queue.json",
                            snap.generation,
                            snap.user_id,
                            &qsnap,
                        )
                        .await;
                    }
                    if let Some(psnap) = crate::current_player_state_with_cast_for(
                        &observer_state.player,
                        &observer_state.queue,
                        Some(&observer_state.cast),
                        snap.user_id,
                    )
                    .await
                    {
                        persist_account_state(
                            &observer_state.auth,
                            &observer_state.state_io_lock,
                            &observer_dir,
                            "playback.json",
                            snap.generation,
                            snap.user_id,
                            &psnap,
                        )
                        .await;
                    }
                }
                tokio::task::yield_now().await;
            }
        });

        // Wrap `before_publish` to pause briefly while clearing so the
        // concurrent observer definitely runs mid-transition, and assert that
        // `auth.session_snapshot()` is STILL Account A throughout `before_publish`.
        let inner_hooks = super::pkce_login_hooks_with_dir(&state, dir.clone());
        let auth_check = state.auth.clone();
        let inner_before = inner_hooks.before_publish.clone();
        let instrumented_hooks = crate::auth::PkceLoginHooks {
            lock_transition: inner_hooks.lock_transition,
            before_publish: Arc::new(move |prev_uid, new_uid| {
                let auth_check = auth_check.clone();
                let inner_before = inner_before.clone();
                Box::pin(async move {
                    assert_eq!(prev_uid, 1001);
                    assert_eq!(new_uid, 2002);
                    assert_eq!(
                        auth_check.session_snapshot().await.map(|s| s.user_id),
                        Some(1001),
                        "new session must not be published before clearing outgoing state"
                    );
                    tokio::time::sleep(Duration::from_millis(15)).await;
                    inner_before(prev_uid, new_uid).await;
                    assert_eq!(
                        auth_check.session_snapshot().await.map(|s| s.user_id),
                        Some(1001),
                        "new session must stay unpublished until outgoing state is cleared"
                    );
                })
            }),
            after_publish: inner_hooks.after_publish,
        };

        let committed = state
            .auth
            .commit_pkce_for_test(
                dir.join("session.json"),
                ParsedPkceSession {
                    access_token: "access-2002-2".into(),
                    refresh_token: "refresh-2002".into(),
                    user_id: 2002,
                    country_code: "GB".into(),
                    expires_at: 2_000_000_000,
                },
                &instrumented_hooks,
            )
            .await;
        assert!(committed);

        tokio::time::sleep(Duration::from_millis(15)).await;
        stop.store(true, Ordering::Relaxed);
        observer.await.unwrap();

        // Account B is now active and all Account A state (memory + disk) is gone.
        assert_eq!(
            state.auth.session_snapshot().await.map(|s| s.user_id),
            Some(2002)
        );
        assert_eq!(state.queue.owner_user_id().await, 0);
        assert_eq!(state.player.owner_user_id(), 0);
        assert!(state.now_playing.read().await.is_none());
        assert!(state.playback_error.read().await.is_none());
        assert!(state.recent_searches.read().await.queries_for(2002).is_empty());
        assert!(state.recent.read().await.merged_items_for(2002, 200).is_empty());
        assert!(
            load_account_state::<QueueSnapshot>(&dir, "queue.json", 2002).is_none(),
            "Account A queue must never be persisted under Account B"
        );
        assert!(
            load_account_state::<crate::mpv::PersistedPlayerState>(&dir, "playback.json", 2002)
                .is_none(),
            "Account A player state must never be persisted under Account B"
        );
        assert!(!dir.join("queue.json").exists());
        assert!(!dir.join("playback.json").exists());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn account_bound_snapshots_refuse_foreign_queue_and_player_even_without_clear() {
        use crate::queue::TrackItem;

        let state = test_app_state(1001, 1).await;
        let track_a = TrackItem {
            id: "track-a-foreign".into(),
            title: "Secret Track".into(),
            artist: "Secret Artist".into(),
            duration: 180.0,
            ..Default::default()
        };
        state
            .queue
            .set_queue_for_account(1001, vec![track_a.clone()], 0, Some("Secret Playlist".into()))
            .await;
        state.queue.set_shuffle_for_account(1001, true).await;
        state.queue.set_repeat_for_account(1001, "track").await;
        state.player.set_owner_user_id(1001);
        state.player.restore_parked_state(&track_a, 33.0).unwrap();

        // Simulate Account B being active while queue/player still hold Account A's data.
        {
            let mut tokens = state.auth.tokens.write().await;
            tokens.generation += 1;
            tokens.user_id = 2002;
            tokens.access_token = "access-2002".into();
        }

        // Snapshots for Account B must refuse Account A's queue and player state.
        assert!(state.queue.snapshot_for(2002).await.is_none());
        assert!(state.queue.get_current_track_for(2002).await.is_none());
        assert_eq!(
            state.queue.playback_settings_for(2002).await,
            (false, "off".to_string())
        );
        assert!(state.player.persisted_state_for(2002).is_none());
        assert!(
            crate::current_player_state_with_cast_for(
                &state.player,
                &state.queue,
                Some(&state.cast),
                2002,
            )
            .await
            .is_none()
        );

        let status = super::status_json(&state, true).await;
        assert_eq!(status["user"]["user_id"].as_u64(), Some(2002));
        assert!(status["track"].is_null());
        assert_eq!(status["shuffle"].as_bool(), Some(false));
        assert_eq!(status["repeat"].as_str(), Some("off"));
        assert_eq!(status["position"].as_f64(), Some(0.0));

        let q = super::get_queue(&state).await;
        assert_eq!(q["tracks"].as_array().map(|a| a.len()), Some(0));
    }

    #[tokio::test]
    async fn direct_relogin_for_same_account_preserves_queue_and_playback() {
        use crate::auth::ParsedPkceSession;
        use crate::queue::TrackItem;

        let dir = std::env::temp_dir().join(format!(
            "omarchy-tidalplayer-same-account-relogin-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let state = test_app_state(1001, 1).await;
        let track_a = TrackItem {
            id: "track-a-keep".into(),
            title: "Keep Playing".into(),
            artist: "Artist A".into(),
            duration: 200.0,
            ..Default::default()
        };
        state
            .queue
            .set_queue_for_account(1001, vec![track_a.clone()], 0, Some("My Queue".into()))
            .await;
        state.player.set_owner_user_id(1001);
        state.player.restore_parked_state(&track_a, 15.0).unwrap();

        let hooks = super::pkce_login_hooks_with_dir(&state, dir.clone());
        let committed = state
            .auth
            .commit_pkce_for_test(
                dir.join("session.json"),
                ParsedPkceSession {
                    access_token: "access-1001-refreshed".into(),
                    refresh_token: "refresh-1001-new".into(),
                    user_id: 1001,
                    country_code: "US".into(),
                    expires_at: 2_000_000_000,
                },
                &hooks,
            )
            .await;
        assert!(committed);
        assert_eq!(state.queue.owner_user_id().await, 1001);
        assert_eq!(state.player.owner_user_id(), 1001);
        assert_eq!(
            state
                .queue
                .get_current_track_for(1001)
                .await
                .map(|t| t.id),
            Some("track-a-keep".to_string())
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn append_queue_serialized_with_direct_signin_never_replaces_incoming_queue() {
        use crate::auth::ParsedPkceSession;
        use crate::queue::TrackItem;

        let dir = std::env::temp_dir().join(format!(
            "omarchy-tidalplayer-append-signin-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let state = test_app_state(1001, 1).await;
        let track_a = TrackItem {
            id: "track-a-late".into(),
            title: "Late Track A".into(),
            artist: "Artist A".into(),
            duration: 180.0,
            ..Default::default()
        };
        let track_b = TrackItem {
            id: "track-b-active".into(),
            title: "Active Track B".into(),
            artist: "Artist B".into(),
            duration: 200.0,
            ..Default::default()
        };

        // Hold playback_command_lock to simulate a late append_queue RPC from
        // Account A arriving right behind an Account A -> Account B sign-in.
        let hooks = super::pkce_login_hooks_with_dir(&state, dir.clone());
        let committed = state
            .auth
            .commit_pkce_for_test(
                dir.join("session.json"),
                ParsedPkceSession {
                    access_token: "access-2002-2".into(),
                    refresh_token: "refresh-2002".into(),
                    user_id: 2002,
                    country_code: "US".into(),
                    expires_at: 2_000_000_000,
                },
                &hooks,
            )
            .await;
        assert!(committed);

        // Account B starts its own queue.
        let snap_b = state.auth.session_snapshot().await.unwrap();
        assert_eq!(snap_b.user_id, 2002);
        assert!(state
            .queue
            .set_queue_for_session(
                &state.auth,
                snap_b.generation,
                snap_b.user_id,
                vec![track_b.clone()],
                0,
                Some("Account B".into()),
            )
            .await
            .is_some());

        // A stale direct append_for_session using Account A's pre-switch snapshot
        // cannot overwrite Account B's queue.
        assert!(
            !state
                .queue
                .append_for_session(&state.auth, 1, 1001, vec![track_a.clone()])
                .await
        );
        let q_b = super::get_queue(&state).await;
        assert_eq!(q_b["tracks"].as_array().map(|a| a.len()), Some(1));
        assert_eq!(q_b["tracks"][0]["id"].as_str(), Some("track-b-active"));

        // And while logged out, append_queue rejects cleanly without mutating the queue.
        super::auth_logout(&state).await;
        let res = super::append_queue(
            &state,
            super::QueueAppendRequest {
                tracks: vec![track_a],
            },
        )
        .await;
        assert_eq!(res["ok"].as_bool(), Some(false));
        assert_eq!(state.queue.owner_user_id().await, 0);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
