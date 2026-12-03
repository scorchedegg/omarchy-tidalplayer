//! Playback reporting to TIDAL's event producer (`ec.tidal.com/api/event-batch`).
//!
//! Official TIDAL clients report finished listens via AWS SQS `SendMessageBatch`
//! form-encoded `playback_session` events (group `play_log`, version 2). Those
//! reports update the user's server-side Recently Played (`CONTINUE_LISTEN_TO`),
//! listening history, play statistics and recommendations.
//!
//! Reporting runs asynchronously in a background task so playback never waits on
//! the network. Because this daemon signs in with TIDAL's Android PKCE client,
//! the event client identity matches the token's `cid` claim.

use crate::auth::{base64_url_decode, AuthManager, AuthSessionSnapshot};
use crate::catalogue::CatalogueManager;
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::VecDeque;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::sync::Notify;
use tracing::{debug, info, warn};

const EVENTS_ENDPOINT: &str = "https://ec.tidal.com/api/event-batch";
const EVENT_NAME: &str = "playback_session";
const EVENT_GROUP: &str = "play_log";
const EVENT_VERSION: u32 = 2;
const CONSENT_CATEGORY: &str = "NECESSARY";
/// Maximum number of finished listens held in memory while awaiting delivery.
const MAX_PENDING_SESSIONS: usize = 64;

/// Minimum real listened duration (in seconds) before a play is reported, unless
/// 50% of a shorter track is reached first.
const MIN_REPORT_SECONDS: f64 = 30.0;
/// Maximum playhead advance per poll tick that counts toward real listened time.
/// Prevents a forward scrub from immediately triggering a play report.
const MAX_TICK_ADVANCE_SECONDS: f64 = 2.5;

/// Identifies the authenticated TIDAL session that originated a listen.
///
/// Bound to both the originating account's `user_id` and `AuthManager`'s
/// monotonic `auth_generation` so queued playback reports can never be sent
/// under another account or across a logout/re-login boundary.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlaybackAccount {
    pub user_id: String,
    pub auth_generation: u64,
}

impl PlaybackAccount {
    pub fn from_snapshot(snap: &AuthSessionSnapshot) -> Option<Self> {
        let claims = TokenClaims::decode(&snap.access_token);
        let user_id = resolve_user_id(&claims, snap.user_id)?;
        Some(Self {
            user_id,
            auth_generation: snap.generation,
        })
    }
}

/// One finished listen ready to report to TIDAL.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlaybackSession {
    pub account: PlaybackAccount,
    pub playback_session_id: String,
    pub track_id: String,
    pub quality: String,
    pub source_type: Option<String>,
    pub source_id: Option<String>,
    pub start_timestamp_ms: u64,
    pub end_timestamp_ms: u64,
    pub start_position_s: f64,
    pub end_position_s: f64,
}

/// The client identity attached to a playback report. Must match the OAuth
/// client that issued the access token (`6BDSRdpK9hqEBTgU` / Android app).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EventClient {
    pub app_name: &'static str,
    pub app_version: &'static str,
    pub platform: &'static str,
    pub device_type: &'static str,
}

impl EventClient {
    pub const fn tidal_android() -> Self {
        Self {
            app_name: "TIDAL",
            app_version: "2.87.0",
            platform: "android",
            device_type: "phone",
        }
    }
}

/// Maps our queue `context_ref` (`{type, id, ...}`) to TIDAL's `playback_session`
/// `(sourceType, sourceId)`.
pub fn source_from_context_ref(
    context_ref: Option<&Value>,
    track_id: &str,
) -> (Option<String>, Option<String>) {
    let ctx_type = context_ref
        .and_then(|v| v.get("type"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let ctx_id = context_ref
        .and_then(|v| v.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    match (ctx_type, ctx_id) {
        ("album", Some(id)) => (Some("ALBUM".to_string()), Some(id.to_string())),
        ("playlist", Some(id)) => (Some("PLAYLIST".to_string()), Some(id.to_string())),
        ("mix", Some(id)) => (Some("MIX".to_string()), Some(id.to_string())),
        ("artist" | "artistTopTracks" | "artistRadio", Some(id)) => {
            (Some("ARTIST".to_string()), Some(id.to_string()))
        }
        _ if !track_id.is_empty() => (Some("TRACK".to_string()), Some(track_id.to_string())),
        _ => (None, None),
    }
}

/// Tracks the currently playing track's listen span until it finishes, switches
/// tracks, stops, or shuts down.
#[derive(Debug, Clone)]
pub struct InProgressPlay {
    pub account: PlaybackAccount,
    pub session_id: String,
    pub track_id: String,
    pub tlid: Option<u64>,
    pub quality: String,
    pub source_type: Option<String>,
    pub source_id: Option<String>,
    pub start_ts_ms: u64,
    pub start_position_s: f64,
    pub last_position_s: f64,
    pub duration_s: f64,
    pub listened_s: f64,
    last_observed_pos_s: Option<f64>,
    reported: bool,
}

impl InProgressPlay {
    #[allow(clippy::too_many_arguments)]
    pub fn open(
        account: PlaybackAccount,
        track_id: String,
        tlid: Option<u64>,
        quality: String,
        source_type: Option<String>,
        source_id: Option<String>,
        start_position_s: f64,
        duration_s: f64,
    ) -> Self {
        Self::open_at(
            account,
            track_id,
            tlid,
            quality,
            source_type,
            source_id,
            start_position_s,
            duration_s,
            now_ms(),
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn open_at(
        account: PlaybackAccount,
        track_id: String,
        tlid: Option<u64>,
        quality: String,
        source_type: Option<String>,
        source_id: Option<String>,
        start_position_s: f64,
        duration_s: f64,
        start_ts_ms: u64,
    ) -> Self {
        let start = start_position_s.max(0.0);
        Self {
            account,
            session_id: uuid_v4(),
            track_id,
            tlid,
            quality: normalize_quality(&quality),
            source_type,
            source_id,
            start_ts_ms,
            start_position_s: start,
            last_position_s: start,
            duration_s: duration_s.max(0.0),
            listened_s: 0.0,
            last_observed_pos_s: Some(start),
            reported: false,
        }
    }

    /// True if this in-progress play belongs to the given account, track, and
    /// queue entry.
    pub fn matches(&self, account: &PlaybackAccount, track_id: &str, tlid: Option<u64>) -> bool {
        self.account == *account && self.track_id == track_id && self.tlid == tlid
    }

    /// Advances the listen while playback is actively running.
    ///
    /// Only normal forward playhead movement (`0 < delta <= 2.5s`) accumulates
    /// toward `listened_s`, so a stalled clock or a forward scrub cannot forge
    /// a listen.
    pub fn observe_playing(&mut self, pos_s: f64, quality: Option<&str>, duration_s: f64) {
        if !pos_s.is_finite() || pos_s < 0.0 {
            return;
        }
        if let Some(q) = quality.filter(|q| !q.is_empty()) {
            self.quality = normalize_quality(q);
        }
        if self.duration_s <= 0.0 && duration_s.is_finite() && duration_s > 0.0 {
            self.duration_s = duration_s;
        }
        if let Some(prev) = self.last_observed_pos_s {
            let delta = pos_s - prev;
            if delta > 0.0 && delta <= MAX_TICK_ADVANCE_SECONDS {
                self.listened_s += delta;
            }
        }
        self.last_observed_pos_s = Some(pos_s);
        if pos_s > self.last_position_s {
            self.last_position_s = pos_s;
        }
    }

    /// Resets the inter-tick position anchor when playback pauses so resuming
    /// after a seek doesn't count the jump.
    pub fn observe_paused(&mut self) {
        self.last_observed_pos_s = None;
    }

    /// True once real listened playback reaches 30 seconds or 50% of the track
    /// duration (whichever comes first).
    pub fn meets_threshold(&self) -> bool {
        self.listened_s >= MIN_REPORT_SECONDS
            || (self.duration_s > 0.0 && self.listened_s >= self.duration_s / 2.0)
    }

    /// Marks the listen reported (at most once) and builds the finished
    /// [`PlaybackSession`] if it met the listen threshold.
    pub fn finalize(&mut self) -> Option<PlaybackSession> {
        self.finalize_at(now_ms())
    }

    pub fn finalize_at(&mut self, end_ts_ms: u64) -> Option<PlaybackSession> {
        if self.reported || !self.meets_threshold() || self.track_id.is_empty() {
            return None;
        }
        self.reported = true;
        let end_ts = end_ts_ms.max(self.start_ts_ms);
        Some(PlaybackSession {
            account: self.account.clone(),
            playback_session_id: self.session_id.clone(),
            track_id: self.track_id.clone(),
            quality: self.quality.clone(),
            source_type: self.source_type.clone(),
            source_id: self.source_id.clone(),
            start_timestamp_ms: self.start_ts_ms,
            end_timestamp_ms: end_ts,
            start_position_s: self.start_position_s,
            end_position_s: self.last_position_s.max(self.start_position_s),
        })
    }
}

/// Normalizes a TIDAL audio quality label to the values TIDAL's play log
/// expects.
fn normalize_quality(raw: &str) -> String {
    match raw.trim().to_ascii_uppercase().as_str() {
        "HI_RES_LOSSLESS" | "HI_RES" => "HI_RES_LOSSLESS".to_string(),
        "LOSSLESS" => "LOSSLESS".to_string(),
        "HIGH" => "HIGH".to_string(),
        "LOW" => "LOW".to_string(),
        _ => "LOSSLESS".to_string(),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ReportOutcome {
    Sent,
    DroppedAccountMismatch,
}

/// Background worker that posts finished [`PlaybackSession`]s to TIDAL's event
/// producer and notifies listeners when a report succeeds so the server-side
/// Recently Played cache can refresh.
#[derive(Clone)]
pub struct PlaybackReporter {
    pending: Arc<std::sync::Mutex<VecDeque<PlaybackSession>>>,
    wake: Arc<Notify>,
    auth: Arc<AuthManager>,
    catalogue: Arc<CatalogueManager>,
    endpoint: Arc<str>,
}

impl PlaybackReporter {
    pub fn spawn(
        auth: Arc<AuthManager>,
        catalogue: Arc<CatalogueManager>,
        on_reported: Arc<Notify>,
    ) -> Self {
        Self::spawn_with_endpoint(auth, catalogue, on_reported, EVENTS_ENDPOINT)
    }

    fn spawn_with_endpoint(
        auth: Arc<AuthManager>,
        catalogue: Arc<CatalogueManager>,
        on_reported: Arc<Notify>,
        endpoint: impl Into<Arc<str>>,
    ) -> Self {
        let pending: Arc<std::sync::Mutex<VecDeque<PlaybackSession>>> =
            Arc::new(std::sync::Mutex::new(VecDeque::new()));
        let wake = Arc::new(Notify::new());
        let endpoint: Arc<str> = endpoint.into();
        let worker_pending = pending.clone();
        let worker_wake = wake.clone();
        let worker_auth = auth.clone();
        let worker_catalogue = catalogue.clone();
        let worker_endpoint = endpoint.clone();
        tokio::spawn(async move {
            let app = EventClient::tidal_android();
            loop {
                let next = worker_pending
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .pop_front();
                let Some(session) = next else {
                    worker_wake.notified().await;
                    continue;
                };
                match send_playback_session(
                    &worker_auth,
                    &worker_catalogue,
                    &session,
                    &app,
                    &worker_endpoint,
                )
                .await
                {
                    Ok(ReportOutcome::Sent) => {
                        info!(
                            track_id = %session.track_id,
                            source_type = ?session.source_type,
                            source_id = ?session.source_id,
                            "Reported playback session to TIDAL"
                        );
                        if worker_auth
                            .session_snapshot()
                            .await
                            .and_then(|snap| PlaybackAccount::from_snapshot(&snap))
                            .is_some_and(|active| active == session.account)
                        {
                            on_reported.notify_one();
                        }
                    }
                    Ok(ReportOutcome::DroppedAccountMismatch) => {
                        debug!(
                            track_id = %session.track_id,
                            origin_user_id = %session.account.user_id,
                            origin_generation = session.account.auth_generation,
                            "Dropped queued playback session after logout or account change"
                        );
                    }
                    Err(e) => {
                        warn!(
                            track_id = %session.track_id,
                            "Failed to report playback session to TIDAL: {e}"
                        );
                    }
                }
            }
        });
        Self {
            pending,
            wake,
            auth,
            catalogue,
            endpoint,
        }
    }

    /// Queues a finished listen for background delivery. Never blocks playback.
    pub fn report(&self, session: PlaybackSession) {
        {
            let mut queue = self.pending.lock().unwrap_or_else(|e| e.into_inner());
            while queue.len() >= MAX_PENDING_SESSIONS {
                queue.pop_front();
            }
            queue.push_back(session);
        }
        self.wake.notify_one();
    }

    /// Clears all queued, unsent playback sessions so listens from a logged-out
    /// or previous account cannot remain pending in memory.
    pub fn clear(&self) {
        let mut queue = self.pending.lock().unwrap_or_else(|e| e.into_inner());
        queue.clear();
    }

    /// Sends one finished listen inline with a bounded timeout (used on daemon
    /// shutdown so the final listen is not lost).
    pub async fn report_now(&self, session: PlaybackSession) {
        let app = EventClient::tidal_android();
        match tokio::time::timeout(
            Duration::from_millis(1500),
            send_playback_session(
                &self.auth,
                &self.catalogue,
                &session,
                &app,
                &self.endpoint,
            ),
        )
        .await
        {
            Ok(Ok(ReportOutcome::Sent)) => info!(
                track_id = %session.track_id,
                "Flushed playback session to TIDAL on shutdown"
            ),
            Ok(Ok(ReportOutcome::DroppedAccountMismatch)) => debug!(
                track_id = %session.track_id,
                "Dropped shutdown playback session after logout or account change"
            ),
            Ok(Err(e)) => warn!("Shutdown playback report failed: {e}"),
            Err(_) => warn!("Shutdown playback report timed out"),
        }
    }
}

fn resolve_user_id(claims: &TokenClaims, fallback_uid: u64) -> Option<String> {
    claims
        .user_id
        .clone()
        .filter(|s| !s.is_empty() && s != "0")
        .or_else(|| (fallback_uid != 0).then(|| fallback_uid.to_string()))
}

/// Resolves the active session's credentials for `session` under a single
/// atomic auth snapshot, returning `None` if the user logged out, switched
/// accounts, or started a new login generation since the listen originated.
async fn resolve_matching_credentials(
    auth: &AuthManager,
    session: &PlaybackSession,
) -> Option<(String, TokenClaims, String)> {
    let snap = auth.session_snapshot().await?;
    if snap.generation != session.account.auth_generation {
        return None;
    }
    let claims = TokenClaims::decode(&snap.access_token);
    let active_user_id = resolve_user_id(&claims, snap.user_id)?;
    if active_user_id != session.account.user_id {
        return None;
    }
    Some((snap.access_token, claims, active_user_id))
}

async fn send_playback_session(
    auth: &AuthManager,
    catalogue: &CatalogueManager,
    session: &PlaybackSession,
    app: &EventClient,
    endpoint: &str,
) -> Result<ReportOutcome, String> {
    let Some((token, claims, user_id)) = resolve_matching_credentials(auth, session).await else {
        return Ok(ReportOutcome::DroppedAccountMismatch);
    };
    let now = now_ms();
    let event_id = uuid_v4();
    let batch_id = uuid_v4();
    let body = message_body(session, &claims, Some(&user_id), app, now, &event_id);
    let headers = headers_attribute(&token, claims.client_id.as_deref(), app, now);
    let form = sqs_batch_entry(&batch_id, &body, &headers);

    let res = catalogue
        .http()
        .post(endpoint)
        .form(&form)
        .send()
        .await
        .map_err(|e| format!("request failed: {e}"))?;
    let status = res.status();
    if !status.is_success() {
        let text = res.text().await.unwrap_or_default();
        return Err(format!("HTTP {status}: {}", text.trim()));
    }
    let text = res.text().await.unwrap_or_default();
    if text.contains("<SenderFault>true</SenderFault>") {
        return Err(format!("SQS sender fault: {}", text.trim()));
    }
    Ok(ReportOutcome::Sent)
}

/// Access token JWT claims carried in playback reports (`uid`/`sub`, `cid`, `sid`).
#[derive(Debug, Default, PartialEq, Eq)]
struct TokenClaims {
    user_id: Option<String>,
    client_id: Option<String>,
    session_id: Option<String>,
}

impl TokenClaims {
    fn decode(token: &str) -> Self {
        let Some(payload) = token.split('.').nth(1) else {
            return Self::default();
        };
        let bytes = base64_url_decode(payload);
        let Ok(value) = serde_json::from_slice::<Value>(&bytes) else {
            return Self::default();
        };
        let claim = |name: &str| match value.get(name) {
            Some(Value::String(s)) if !s.is_empty() => Some(s.clone()),
            Some(Value::Number(n)) => Some(n.to_string()),
            _ => None,
        };
        Self {
            user_id: claim("uid").or_else(|| claim("sub")),
            client_id: claim("cid"),
            session_id: claim("sid"),
        }
    }
}

fn message_body(
    session: &PlaybackSession,
    claims: &TokenClaims,
    user_id: Option<&str>,
    app: &EventClient,
    now_ms: u64,
    event_id: &str,
) -> String {
    let parse_u64 = |id: Option<&str>| id.and_then(|s| s.parse::<u64>().ok()).unwrap_or(0);
    let client_id = parse_u64(claims.client_id.as_deref());
    serde_json::json!({
        "group": EVENT_GROUP,
        "version": EVENT_VERSION,
        "ts": now_ms,
        "uuid": event_id,
        "user": {
            "id": parse_u64(user_id),
            "clientId": client_id,
            "sessionId": claims.session_id.as_deref().unwrap_or(""),
        },
        "client": {
            "token": client_id.to_string(),
            "deviceType": app.device_type,
            "version": app.app_version,
            "platform": app.platform,
        },
        "payload": {
            "playbackSessionId": session.playback_session_id,
            "productType": "TRACK",
            "actualProductId": session.track_id,
            "requestedProductId": session.track_id,
            "actualAssetPresentation": "FULL",
            "actualAudioMode": "STEREO",
            "actualQuality": session.quality,
            // Unset source must be an empty string: TIDAL silently drops null.
            "sourceType": session.source_type.as_deref().unwrap_or(""),
            "sourceId": session.source_id.as_deref().unwrap_or(""),
            "startTimestamp": session.start_timestamp_ms,
            "endTimestamp": session.end_timestamp_ms,
            "startAssetPosition": session.start_position_s,
            "endAssetPosition": session.end_position_s,
            "isPostPaywall": true,
            "actions": [
                {
                    "actionType": "PLAYBACK_START",
                    "assetPosition": session.start_position_s,
                    "timestamp": session.start_timestamp_ms,
                },
                {
                    "actionType": "PLAYBACK_STOP",
                    "assetPosition": session.end_position_s,
                    "timestamp": session.end_timestamp_ms,
                },
            ],
        },
        "extras": null,
    })
    .to_string()
}

/// The `Headers` message attribute. `authorization` is the raw token without
/// the `Bearer ` prefix.
fn headers_attribute(
    token: &str,
    client_id: Option<&str>,
    app: &EventClient,
    now_ms: u64,
) -> String {
    serde_json::json!({
        "app-name": app.app_name,
        "app-version": app.app_version,
        "client-id": client_id.unwrap_or("unknown"),
        "consent-category": CONSENT_CATEGORY,
        "os-name": app.platform,
        "requested-sent-timestamp": now_ms,
        "authorization": token,
    })
    .to_string()
}

/// One AWS SQS `SendMessageBatch` entry carrying the event body and attributes.
fn sqs_batch_entry(entry_id: &str, body: &str, headers: &str) -> Vec<(String, String)> {
    const ENTRY: &str = "SendMessageBatchRequestEntry.1";
    [
        ("Id", entry_id),
        ("MessageBody", body),
        ("MessageAttribute.1.Name", "Name"),
        ("MessageAttribute.1.Value.StringValue", EVENT_NAME),
        ("MessageAttribute.1.Value.DataType", "String"),
        ("MessageAttribute.2.Name", "Headers"),
        ("MessageAttribute.2.Value.StringValue", headers),
        ("MessageAttribute.2.Value.DataType", "String"),
    ]
    .into_iter()
    .map(|(k, v)| (format!("{ENTRY}.{k}"), v.to_string()))
    .collect()
}

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn uuid_v4() -> String {
    let mut b = [0u8; 16];
    let _ = SystemRandom::new().fill(&mut b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0], b[1], b[2], b[3],
        b[4], b[5],
        b[6], b[7],
        b[8], b[9],
        b[10], b[11], b[12], b[13], b[14], b[15],
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::collections::HashMap;

    fn fake_jwt(payload: &str) -> String {
        fn b64url(data: &[u8]) -> String {
            const TABLE: &[u8; 64] =
                b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
            let mut out = String::new();
            for chunk in data.chunks(3) {
                let b0 = chunk[0] as u32;
                let b1 = *chunk.get(1).unwrap_or(&0) as u32;
                let b2 = *chunk.get(2).unwrap_or(&0) as u32;
                let n = (b0 << 16) | (b1 << 8) | b2;
                out.push(TABLE[((n >> 18) & 63) as usize] as char);
                out.push(TABLE[((n >> 12) & 63) as usize] as char);
                if chunk.len() > 1 {
                    out.push(TABLE[((n >> 6) & 63) as usize] as char);
                }
                if chunk.len() > 2 {
                    out.push(TABLE[(n & 63) as usize] as char);
                }
            }
            out
        }
        format!(
            "{}.{}.",
            b64url(br#"{"alg":"none"}"#),
            b64url(payload.as_bytes())
        )
    }

    fn sample_account() -> PlaybackAccount {
        PlaybackAccount {
            user_id: "42".to_string(),
            auth_generation: 1,
        }
    }

    fn sample_session(source: Option<(&str, &str)>) -> PlaybackSession {
        PlaybackSession {
            account: sample_account(),
            playback_session_id: "listen-1".to_string(),
            track_id: "12345".to_string(),
            quality: "HI_RES_LOSSLESS".to_string(),
            source_type: source.map(|(k, _)| k.to_string()),
            source_id: source.map(|(_, id)| id.to_string()),
            start_timestamp_ms: 1_700_000_000_000,
            end_timestamp_ms: 1_700_000_180_000,
            start_position_s: 0.0,
            end_position_s: 180.0,
        }
    }

    #[test]
    fn token_claims_decode_numbers_and_strings() {
        let claims = TokenClaims::decode(&fake_jwt(r#"{"uid":12345,"cid":8017,"sid":"sess-abc"}"#));
        assert_eq!(
            claims,
            TokenClaims {
                user_id: Some("12345".into()),
                client_id: Some("8017".into()),
                session_id: Some("sess-abc".into()),
            }
        );
        let sub = TokenClaims::decode(&fake_jwt(r#"{"sub":"42"}"#));
        assert_eq!(sub.user_id.as_deref(), Some("42"));
        assert_eq!(TokenClaims::decode("not-a-jwt"), TokenClaims::default());
    }

    #[test]
    fn message_body_matches_tidal_play_log_v2_schema() {
        let claims = TokenClaims::decode(&fake_jwt(r#"{"uid":42,"cid":8017,"sid":"sess-abc"}"#));
        let body = message_body(
            &sample_session(Some(("ALBUM", "999"))),
            &claims,
            claims.user_id.as_deref(),
            &EventClient::tidal_android(),
            7,
            "event-1",
        );
        let v: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["group"], "play_log");
        assert_eq!(v["version"], 2);
        assert_eq!(v["uuid"], "event-1");
        assert_eq!(v["user"]["id"], 42);
        assert_eq!(v["user"]["clientId"], 8017);
        assert_eq!(v["user"]["sessionId"], "sess-abc");
        assert_eq!(v["client"]["platform"], "android");
        assert_eq!(v["client"]["deviceType"], "phone");
        assert_eq!(v["payload"]["playbackSessionId"], "listen-1");
        assert_eq!(v["payload"]["actualProductId"], "12345");
        assert_eq!(v["payload"]["actualQuality"], "HI_RES_LOSSLESS");
        assert_eq!(v["payload"]["sourceType"], "ALBUM");
        assert_eq!(v["payload"]["sourceId"], "999");
        let actions = v["payload"]["actions"].as_array().unwrap();
        assert_eq!(actions[0]["actionType"], "PLAYBACK_START");
        assert_eq!(actions[1]["actionType"], "PLAYBACK_STOP");
        assert_eq!(actions[1]["assetPosition"], 180.0);
    }

    #[test]
    fn missing_source_serializes_as_empty_string_not_null() {
        let body = message_body(
            &sample_session(None),
            &TokenClaims::default(),
            None,
            &EventClient::tidal_android(),
            0,
            "event-1",
        );
        let v: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["payload"]["sourceType"], "");
        assert_eq!(v["payload"]["sourceId"], "");
        assert_eq!(v["user"]["id"], 0);
    }

    #[test]
    fn headers_attribute_uses_raw_token_and_android_client() {
        let attr = headers_attribute("raw-token", Some("8017"), &EventClient::tidal_android(), 7);
        let v: Value = serde_json::from_str(&attr).unwrap();
        assert_eq!(v["authorization"], "raw-token");
        assert_eq!(v["client-id"], "8017");
        assert_eq!(v["app-name"], "TIDAL");
        assert_eq!(v["app-version"], "2.87.0");
        assert_eq!(v["os-name"], "android");
        assert_eq!(v["consent-category"], "NECESSARY");
    }

    #[test]
    fn sqs_batch_entry_builds_expected_eight_fields() {
        let map: HashMap<_, _> = sqs_batch_entry("msg-7", "body", "hdr").into_iter().collect();
        let field = |k: &str| map[&format!("SendMessageBatchRequestEntry.1.{k}")].as_str();
        assert_eq!(map.len(), 8);
        assert_eq!(field("Id"), "msg-7");
        assert_eq!(field("MessageBody"), "body");
        assert_eq!(field("MessageAttribute.1.Name"), "Name");
        assert_eq!(field("MessageAttribute.1.Value.StringValue"), "playback_session");
        assert_eq!(field("MessageAttribute.2.Name"), "Headers");
        assert_eq!(field("MessageAttribute.2.Value.StringValue"), "hdr");
    }

    #[test]
    fn uuids_are_random_v4() {
        let (a, b) = (uuid_v4(), uuid_v4());
        assert_ne!(a, b);
        assert_eq!(a.len(), 36);
        assert_eq!(&a[14..15], "4");
        assert!(matches!(&a[19..20], "8" | "9" | "a" | "b"));
    }

    #[test]
    fn in_progress_play_requires_real_playback_and_rejects_seek_jumps() {
        let account = sample_account();
        let mut play = InProgressPlay::open_at(
            account.clone(),
            "42".into(),
            Some(1),
            "LOSSLESS".into(),
            Some("ALBUM".into()),
            Some("999".into()),
            0.0,
            240.0,
            1_000,
        );
        assert!(play.matches(&account, "42", Some(1)));
        assert!(!play.matches(
            &PlaybackAccount {
                user_id: "99".into(),
                auth_generation: 1,
            },
            "42",
            Some(1),
        ));
        assert!(!play.matches(
            &PlaybackAccount {
                user_id: "42".into(),
                auth_generation: 2,
            },
            "42",
            Some(1),
        ));
        // A jump from 0 -> 120s is a seek, not 120s of listening.
        play.observe_playing(120.0, None, 240.0);
        assert!(!play.meets_threshold());
        assert!(play.finalize_at(2_000).is_none());

        // 30 seconds of real forward ticks crosses the threshold.
        for sec in 1..=30 {
            play.observe_playing(120.0 + sec as f64, Some("HI_RES_LOSSLESS"), 240.0);
        }
        assert!(play.meets_threshold());
        let session = play.finalize_at(32_000).expect("should emit once");
        assert_eq!(session.account, account);
        assert_eq!(session.quality, "HI_RES_LOSSLESS");
        assert_eq!(session.end_position_s, 150.0);
        assert_eq!(session.source_type.as_deref(), Some("ALBUM"));
        assert_eq!(session.source_id.as_deref(), Some("999"));
        // Finalize is idempotent.
        assert!(play.finalize_at(33_000).is_none());
    }

    #[test]
    fn in_progress_play_accepts_half_of_short_track() {
        let mut play = InProgressPlay::open_at(
            sample_account(),
            "42".into(),
            Some(1),
            "HIGH".into(),
            None,
            None,
            0.0,
            20.0,
            1_000,
        );
        for sec in 1..=9 {
            play.observe_playing(sec as f64, None, 20.0);
        }
        assert!(!play.meets_threshold());
        play.observe_playing(10.0, None, 20.0);
        assert!(play.meets_threshold());
    }

    #[test]
    fn source_from_context_ref_maps_all_supported_contexts() {
        assert_eq!(
            source_from_context_ref(Some(&json!({"type": "album", "id": "10"})), "99"),
            (Some("ALBUM".into()), Some("10".into()))
        );
        assert_eq!(
            source_from_context_ref(Some(&json!({"type": "playlist", "id": "pl-1"})), "99"),
            (Some("PLAYLIST".into()), Some("pl-1".into()))
        );
        assert_eq!(
            source_from_context_ref(Some(&json!({"type": "mix", "id": "mx-1"})), "99"),
            (Some("MIX".into()), Some("mx-1".into()))
        );
        assert_eq!(
            source_from_context_ref(Some(&json!({"type": "artistTopTracks", "id": "7"})), "99"),
            (Some("ARTIST".into()), Some("7".into()))
        );
        assert_eq!(
            source_from_context_ref(Some(&json!({"type": "favorites", "id": "favorites"})), "99"),
            (Some("TRACK".into()), Some("99".into()))
        );
        assert_eq!(
            source_from_context_ref(None, "99"),
            (Some("TRACK".into()), Some("99".into()))
        );
    }

    fn test_tokens(uid: u64, generation: u64, sid: &str) -> crate::auth::SessionTokens {
        crate::auth::SessionTokens {
            access_token: fake_jwt(&format!(r#"{{"uid":{uid},"cid":8017,"sid":"{sid}"}}"#)),
            refresh_token: "refresh".to_string(),
            user_id: uid,
            client_id: "6BDSRdpK9hqEBTgU".to_string(),
            country_code: "US".to_string(),
            expires_at: 2_000_000_000,
            generation,
        }
    }

    #[tokio::test]
    async fn credentials_match_same_session_and_refresh_but_drop_after_logout_or_account_switch() {
        let auth = AuthManager::new_for_test(test_tokens(1001, 1, "sess-a1"));
        let snap = auth.session_snapshot().await.expect("logged in");
        let account = PlaybackAccount::from_snapshot(&snap).expect("bound account");
        let mut session = sample_session(Some(("ALBUM", "999")));
        session.account = account;

        // Same session matches.
        let (tok, _, uid) = resolve_matching_credentials(&auth, &session)
            .await
            .expect("matching session should resolve");
        assert_eq!(uid, "1001");
        assert_eq!(tok, snap.access_token);

        // Token refresh for the same session keeps generation & user_id and still resolves.
        let refreshed_jwt = fake_jwt(r#"{"uid":1001,"cid":8017,"sid":"sess-a2"}"#);
        auth.tokens.write().await.access_token = refreshed_jwt.clone();
        let (tok, _, uid) = resolve_matching_credentials(&auth, &session)
            .await
            .expect("refreshed token in same session should still resolve");
        assert_eq!(uid, "1001");
        assert_eq!(tok, refreshed_jwt);

        // Logout clears credentials and advances generation -> dropped.
        auth.logout_in_memory().await;
        assert!(resolve_matching_credentials(&auth, &session).await.is_none());

        // Signing into a different account -> dropped (different generation & user_id).
        *auth.tokens.write().await = test_tokens(2002, 3, "sess-b1");
        assert!(resolve_matching_credentials(&auth, &session).await.is_none());

        // Re-signing into the original account -> still dropped because generation changed.
        *auth.tokens.write().await = test_tokens(1001, 4, "sess-a3");
        assert!(resolve_matching_credentials(&auth, &session).await.is_none());

        // Mismatched user_id even at the same generation -> dropped.
        *auth.tokens.write().await = test_tokens(2002, 1, "sess-b2");
        assert!(resolve_matching_credentials(&auth, &session).await.is_none());
    }

    #[tokio::test]
    async fn reporter_clear_and_account_switch_prevent_cross_account_attribution() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let received = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let server_received = received.clone();

        let server = tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let mut buf = vec![0u8; 16384];
                let n = stream.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                server_received.lock().unwrap().push(req);
                let _ = stream
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")
                    .await;
            }
        });

        let auth = Arc::new(AuthManager::new_for_test(test_tokens(1001, 1, "sess-a")));
        let catalogue = Arc::new(CatalogueManager::new(auth.clone()));
        let on_reported = Arc::new(Notify::new());
        let endpoint = format!("http://{addr}/api/event-batch");
        let reporter = PlaybackReporter::spawn_with_endpoint(
            auth.clone(),
            catalogue.clone(),
            on_reported.clone(),
            endpoint,
        );

        let snap_a = auth.session_snapshot().await.unwrap();
        let acct_a = PlaybackAccount::from_snapshot(&snap_a).unwrap();

        // 1. Report queued for Account A while Account A is active is delivered.
        let mut session_a1 = sample_session(Some(("ALBUM", "10")));
        session_a1.account = acct_a.clone();
        session_a1.track_id = "track-a1".to_string();
        reporter.report(session_a1);
        tokio::time::timeout(Duration::from_secs(2), on_reported.notified())
            .await
            .expect("Account A event should be reported");
        assert_eq!(received.lock().unwrap().len(), 1);
        assert!(received.lock().unwrap()[0].contains("track-a1"));

        // 2. Logout clears queued unsent sessions; logging into Account B must
        //    never send Account A's event under Account B's token.
        let mut session_a2 = sample_session(Some(("ALBUM", "20")));
        session_a2.account = acct_a.clone();
        session_a2.track_id = "track-a2-stale".to_string();
        {
            // Hold queue lock while enqueuing + logging out + clearing to model
            // events still queued when logout runs.
            let mut q = reporter.pending.lock().unwrap();
            q.push_back(session_a2.clone());
            assert_eq!(q.len(), 1);
        }
        auth.logout_in_memory().await;
        reporter.clear();
        assert_eq!(reporter.pending.lock().unwrap().len(), 0);

        // Switch active auth to Account B and even re-enqueue the stale Account A
        // session directly (simulating a race where an event was already popped
        // before clear()): send_playback_session must still drop it.
        *auth.tokens.write().await = test_tokens(2002, 3, "sess-b");
        reporter.report(session_a2);

        // Now queue a legitimate Account B session and wait for it to arrive;
        // once B's event lands, A's stale event (which was ahead of it in FIFO
        // order) must have been processed and dropped.
        let snap_b = auth.session_snapshot().await.unwrap();
        let acct_b = PlaybackAccount::from_snapshot(&snap_b).unwrap();
        let mut session_b1 = sample_session(Some(("ALBUM", "30")));
        session_b1.account = acct_b;
        session_b1.track_id = "track-b1".to_string();
        reporter.report(session_b1);

        tokio::time::timeout(Duration::from_secs(2), on_reported.notified())
            .await
            .expect("Account B event should be reported");

        let requests = received.lock().unwrap().clone();
        assert_eq!(requests.len(), 2, "stale Account A event must never be sent");
        assert!(requests[1].contains("track-b1"));
        assert!(!requests.iter().any(|r| r.contains("track-a2-stale")));

        server.abort();
    }
}
