//! Hopp's shared engine for the native apps: the backend API, the signaling
//! WebSocket, calls and their audio. iOS uses it first; Android and a native
//! macOS app can use the same engine later.
//!
//! An app makes one [`HoppEngine`], hands it the sign-in token, and follows
//! along through its [`EngineListener`]. UniFFI generates the Swift (and
//! Kotlin) bindings from the `#[uniffi::…]` annotations here.
//!
//! Calls follow the backend's protocol (`backend/internal/messages/messages.go`):
//! `call_request` → `call_accept` → `call_tokens` → LiveKit, and `call_end`
//! to hang up. A device only joins a call it placed or accepted itself, so
//! the user's other devices ignore the tokens.
//!
//! The macOS app runs a call's media in hopp_core, as the desktop app did, so
//! its engine only signals (`HoppEngine::with_external_media`): it hands the
//! app the tokens (`EngineEvent::JoinCall`), and the app reports how joining
//! and the call went (`media_joined` and the like).

mod api;
#[cfg_attr(not(feature = "media"), path = "call_none.rs")]
mod call;
mod logging;
mod messages;
mod signaling;

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use parking_lot::Mutex;
use tokio::runtime::{Handle, Runtime};
use tokio::task::JoinHandle;

use api::Api;
pub use api::{Profile, Teammate};
use call::{ActiveCall, CallEvent, FrameSink};
use messages::{ClientMessage, ServerMessage};
use signaling::Signaling;

uniffi::setup_scaffolding!();

/// How long we ring a teammate: 5 s past the 60 s after which their app gives up.
const OUTGOING_RING: Duration = Duration::from_secs(65);
/// How long an incoming call rings before it's missed, as on the desktop.
const INCOMING_RING: Duration = Duration::from_secs(60);
/// How long after accepting we wait for the call's tokens.
const TOKENS_WAIT: Duration = Duration::from_secs(20);
/// How long we ask to join a call before giving up, as long as their apps
/// keep asking.
const ASKING_WAIT: Duration = Duration::from_secs(60);

/// The connection to the server, which carries calls. Calls can only be
/// placed or answered while `Connected`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectionState {
    /// Not signed in, so not connecting.
    SignedOut,
    /// Connecting for the first time since signing in or coming back.
    Connecting,
    Connected,
    /// The connection just dropped; trying again.
    Reconnecting {
        reason: String,
    },
    /// The server can't be reached. The engine keeps trying every few seconds.
    Offline {
        reason: String,
    },
}

/// Where the user's call stands.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum CallState {
    Idle,
    /// We're calling a teammate. `ringing` once the server confirmed it
    /// passed the call on, so their apps ring (servers before `call_ringing`
    /// never confirm).
    Outgoing {
        teammate_id: String,
        ringing: bool,
    },
    /// We asked to join the call a teammate is in; someone in it answers.
    Asking {
        teammate_id: String,
    },
    /// A teammate is ringing us.
    Incoming {
        caller_id: String,
    },
    /// Picked up; joining the call's audio.
    Connecting {
        peer_id: String,
    },
    /// Talking.
    Active {
        peer_id: String,
        muted: bool,
    },
    /// Joining one of the team's rooms.
    JoiningRoom {
        room_id: String,
        room_name: String,
    },
    /// In one of the team's rooms.
    InRoom {
        room_id: String,
        room_name: String,
        muted: bool,
    },
}

/// Why a call didn't happen or broke off.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum CallFailure {
    /// No connection to the server right now.
    NotConnected,
    /// The teammate isn't online.
    Offline,
    Rejected,
    /// The teammate is in another call.
    Busy,
    /// We're already ringing them.
    AlreadyCalling,
    TrialEnded,
    NoAnswer,
    /// The call we asked to join is over.
    NotInCall,
    /// Joining the call's audio failed, or it dropped.
    Media {
        message: String,
    },
}

/// How an invite into our call went.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum InviteOutcome {
    /// They said yes, and join.
    Accepted,
    Rejected,
    /// They're in another call.
    Busy,
    /// They aren't online.
    Offline,
    NoAnswer,
    NotConnected,
    /// We took it back.
    Cancelled,
}

/// Whether a call reaches this iPhone while the app is closed: the server
/// has its push token.
#[derive(Debug, Clone, PartialEq, Eq, Default, uniffi::Enum)]
pub enum PushState {
    /// Signed out, or iOS hasn't handed us a push token (yet).
    #[default]
    NotRegistered,
    /// Giving the server the token.
    Registering,
    /// A call wakes this phone, the app open or not.
    Registered,
    /// The server can't send pushes (it has no APNs key): calls ring only
    /// while the app is open.
    Unsupported,
    /// The server didn't take the token. Tried again a few times, and on
    /// every new connection.
    Failed { reason: String },
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum EngineEvent {
    /// The connection to the server came up, dropped or can't be made.
    ConnectionChanged {
        state: ConnectionState,
    },
    CallStateChanged {
        state: CallState,
    },
    CallFailed {
        failure: CallFailure,
    },
    /// A call that was going on (or ringing) ended.
    CallEnded,
    /// The call went on on another of our devices, which took it over.
    CallMovedElsewhere,
    /// Someone came online or went into or out of a call: fetch teammates again.
    TeammatesChanged,
    /// A call was missed, or missed calls were cleared on another device:
    /// fetch `missed_calls` again.
    MissedCallsChanged,
    /// The names of the others in the call.
    ParticipantsChanged {
        names: Vec<String>,
    },
    /// Someone asks to join the call we're in: let them in, or not, with
    /// `answer_join_request`.
    JoinRequested {
        requester_id: String,
        request_id: String,
    },
    /// A request to join our call is over: they gave up, or someone else in
    /// the call answered it.
    JoinRequestEnded {
        request_id: String,
    },
    /// A teammate's call that we didn't take: it rang out, they hung up while
    /// it rang, or it came while we were in another call. Not one we declined
    /// or took on another device.
    CallMissed {
        caller_id: String,
    },
    /// A teammate invites us into their call: join with `answer_invite`, or
    /// not. It lapses after a minute.
    InviteReceived {
        inviter_id: String,
        invite_id: String,
    },
    /// An invite to us was taken back.
    InviteEnded {
        invite_id: String,
    },
    /// Our invite to a teammate is over: how it went.
    OutgoingInviteEnded {
        invitee_id: String,
        outcome: InviteOutcome,
    },
    /// The server refused the token: sign in again.
    SessionExpired,
    /// Whether the server can wake this phone for a call changed.
    PushStateChanged {
        state: PushState,
    },
    /// The others' cameras that are on, and their screen shares, changed.
    /// Without external media; `VideoSink` gets the frames.
    VideosChanged {
        videos: Vec<RemoteVideo>,
    },
    /// With external media: join the call now, with these. Report back with
    /// `media_joined` or `media_failed`. The call is `Connecting` meanwhile.
    JoinCall {
        livekit_url: String,
        audio_token: String,
        video_token: String,
    },
    ServerError {
        message: String,
    },
}

/// Our call on another device.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CallElsewhere {
    /// The others in it, by user id.
    pub peer_ids: Vec<String>,
    /// For a call in one of the team's rooms.
    pub room_name: Option<String>,
}

/// A teammate whose calls we missed, on any of our devices, and haven't
/// cleared.
#[derive(Debug, Clone, PartialEq, Eq, Hash, serde::Deserialize, uniffi::Record)]
pub struct MissedCall {
    pub caller_id: String,
    /// Their last missed call, in Unix seconds.
    pub at: i64,
    /// How many of their calls we missed.
    pub count: u32,
}

/// One of the team's rooms, with who's in it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Room {
    pub id: String,
    pub name: String,
    /// Who's in it now, by user id.
    pub participant_ids: Vec<String>,
}

/// The app's side: gets the engine's events, on the engine's threads.
#[uniffi::export(with_foreign)]
pub trait EngineListener: Send + Sync {
    fn on_event(&self, event: EngineEvent);
}

/// What a teammate's video in the call is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum VideoKind {
    Camera,
    ScreenShare,
}

/// A teammate's video in the call: their camera (on), or their screen.
#[derive(Debug, Clone, PartialEq, Eq, Hash, uniffi::Record)]
pub struct RemoteVideo {
    /// The track's id: `VideoSink` frames name it, and `watch_screen_share`.
    pub track_id: String,
    pub user_id: String,
    pub kind: VideoKind,
}

/// The app's side for video: gets the frames of the others' cameras, and of
/// the screen share it watches, on the engine's threads.
#[uniffi::export(with_foreign)]
pub trait VideoSink: Send + Sync {
    /// A frame of `track_id`: a `CVPixelBufferRef`, valid during the call
    /// only (retain it to keep it).
    fn on_frame(&self, track_id: String, pixel_buffer: u64);
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum EngineError {
    #[error("not signed in")]
    NotSignedIn,
    #[error("the session expired, sign in again")]
    SessionExpired,
    #[error("invalid server address: {message}")]
    InvalidServer { message: String },
    #[error("network error: {message}")]
    Network { message: String },
    #[error("server error {status}")]
    Server { status: u16 },
    #[error("engine error: {message}")]
    Internal { message: String },
}

/// Pulls the token out of the sign-in page's `hopp:///authenticate?token=…` link.
#[uniffi::export]
pub fn token_from_callback_url(url: String) -> Option<String> {
    api::token_from_callback(&url)
}

#[derive(uniffi::Object)]
pub struct HoppEngine {
    inner: Arc<Inner>,
    runtime: Option<Runtime>,
}

/// The call's tokens, as the server hands them out.
struct Tokens {
    audio: String,
    video: String,
}

#[uniffi::export]
impl HoppEngine {
    /// `server` is the backend's host (`hopp.example.com`) or a full https URL.
    #[uniffi::constructor]
    pub fn new(
        server: String,
        listener: Arc<dyn EngineListener>,
    ) -> Result<Arc<Self>, EngineError> {
        Self::start(server, listener, !cfg!(feature = "media"))
    }

    /// An engine that signals only: the app joins calls itself, when the
    /// engine asks (`EngineEvent::JoinCall`). For the macOS app, whose calls
    /// run in hopp_core.
    #[uniffi::constructor]
    pub fn with_external_media(
        server: String,
        listener: Arc<dyn EngineListener>,
    ) -> Result<Arc<Self>, EngineError> {
        Self::start(server, listener, true)
    }

    /// The sign-in page. Open it in a web authentication session that
    /// listens for the `hopp` scheme; pass the link it ends on to
    /// [`token_from_callback_url`].
    pub fn login_url(&self) -> String {
        self.inner.api.login_url()
    }

    /// A room's page in the web app, to share with teammates.
    pub fn room_link(&self, room_id: String) -> String {
        self.inner.api.room_link(&room_id)
    }

    /// Signs in with a token (and connects), or signs out with `None`.
    pub fn set_token(&self, token: Option<String>) {
        self.inner.set_token(token);
    }

    pub fn is_signed_in(&self) -> bool {
        self.inner.api.token().is_some()
    }

    /// Reconnects right away if the connection is down, instead of waiting
    /// out the backoff. Call it when the app comes to the foreground.
    pub fn reconnect_if_needed(&self) {
        self.inner.reconnect_if_needed();
    }

    /// A VoIP push woke the app for a call: connects anew, as a connection
    /// that slept with the app may be dead without the engine knowing. The
    /// server then rings this device too. A call that's ringing here or on
    /// keeps its connection.
    pub fn woken_by_push(&self) {
        self.inner.woken_by_push();
    }

    /// The phone's VoIP push token, so an incoming call wakes the app;
    /// `None` once iOS took it back. Kept, given to the server whenever the
    /// connection comes up, and taken back on signing out. `sandbox` for a
    /// development build's token.
    pub fn set_push_token(&self, token: Option<String>, sandbox: bool) {
        self.inner.set_push_token(token, sandbox);
    }

    /// Whether a call reaches this phone while the app is closed; changes
    /// come as `PushStateChanged`.
    pub fn push_state(&self) -> PushState {
        self.inner.state.lock().push_state.clone()
    }

    pub async fn profile(&self) -> Result<Profile, EngineError> {
        let api = self.inner.api.clone();
        let result = self.inner.run(async move { api.profile().await }).await;
        self.inner.check_session(result)
    }

    /// The team, each with the call they're in, if any.
    pub async fn teammates(&self) -> Result<Vec<Teammate>, EngineError> {
        let api = self.inner.api.clone();
        let result = self
            .inner
            .run(async move {
                let (teammates, presence) = tokio::join!(api.teammates(), api.calls_presence());
                let mut teammates = teammates?;
                // Calls are extra: without them the list still stands.
                let mut presence = presence.unwrap_or_else(|e| {
                    log::warn!("engine: calls presence failed: {e}");
                    Default::default()
                });
                for teammate in &mut teammates {
                    if let Some(call) = presence.remove(&teammate.id) {
                        teammate.call_peer_ids = call.peer_ids;
                        teammate.call_room = call.room_name.filter(|name| !name.is_empty());
                    }
                }
                Ok(teammates)
            })
            .await;
        self.inner.check_session(result)
    }

    /// Tells the team we're away from the computer (or back), and for how
    /// long there's been no input. Kept, and told again whenever the
    /// connection comes back.
    pub fn set_idle(&self, idle: bool, idle_seconds: u64) {
        self.inner.set_idle(idle, idle_seconds);
    }

    /// Our call on another device (the desktop app, say), which this one can
    /// take over; `None` when we're not in a call, or in it here.
    pub async fn call_elsewhere(&self) -> Result<Option<CallElsewhere>, EngineError> {
        if self.call_state() != CallState::Idle {
            return Ok(None);
        }
        let api = self.inner.api.clone();
        let result = self
            .inner
            .run(async move {
                let me = api.user_id().await?;
                let mut presence = api.calls_presence().await?;
                Ok(presence.remove(&me))
            })
            .await;
        Ok(self.inner.check_session(result)?.map(|call| CallElsewhere {
            peer_ids: call.peer_ids,
            room_name: call.room_name.filter(|name| !name.is_empty()),
        }))
    }

    /// Moves our call from another device to this one. The call then goes
    /// through `Connecting` to `Active` here, and ends on the other device.
    pub async fn take_over_call(&self) -> Result<(), EngineError> {
        let api = self.inner.api.clone();
        let result = self
            .inner
            .run(async move {
                let me = api.user_id().await?;
                let tokens = api.join_call(&me).await?;
                let target = match tokens.room {
                    Some(room) => Target::Room {
                        id: room.id,
                        name: room.name,
                    },
                    // Servers before the take-over name us as the other side.
                    None if tokens.participant == me => {
                        let presence = api.calls_presence().await?;
                        Target::Peer(
                            presence
                                .get(&me)
                                .and_then(|call| {
                                    call.peer_ids.iter().find(|id| **id != me).cloned()
                                })
                                .unwrap_or(tokens.participant),
                        )
                    }
                    None => Target::Peer(tokens.participant),
                };
                Ok((
                    Tokens {
                        audio: tokens.audio_token,
                        video: tokens.video_token,
                    },
                    target,
                ))
            })
            .await;
        let (tokens, target) = self.inner.check_session(result)?;
        self.inner.take_over(tokens, target);
        Ok(())
    }

    pub fn connection_state(&self) -> ConnectionState {
        self.inner.state.lock().connection.clone()
    }

    pub fn call_state(&self) -> CallState {
        self.inner.state.lock().call.clone()
    }

    /// Rings a teammate. Fails right away (`CallFailed { NotConnected }`)
    /// without a connection to the server: nothing is queued.
    pub fn call(&self, teammate_id: String) {
        self.inner.call(teammate_id);
    }

    /// Asks to join the call a teammate is in. The first in it to answer
    /// decides: `Asking` goes on to `Connecting` and `Active`, or ends with
    /// `CallFailed` (`Rejected`, `NotInCall`, `NoAnswer`). Hang up to stop asking.
    pub fn ask_to_join(&self, teammate_id: String) {
        self.inner.ask_to_join(teammate_id);
    }

    /// Lets someone into our call (`JoinRequested`), or not.
    pub fn answer_join_request(&self, requester_id: String, request_id: String, accept: bool) {
        self.inner
            .answer_join_request(requester_id, request_id, accept);
    }

    /// Picks up the ringing call.
    pub fn accept(&self) {
        self.inner.accept();
    }

    /// Declines the ringing call.
    pub fn reject(&self) {
        self.inner.reject();
    }

    /// Ends the call, stops ringing, or declines, whichever applies.
    pub fn hang_up(&self) {
        self.inner.hang_up();
    }

    /// Mutes the microphone, or not. Before the call is on (ringing,
    /// connecting), it starts that way.
    pub fn set_muted(&self, muted: bool) {
        self.inner.set_muted(muted);
    }

    // ---- Video (without external media) ----

    /// Where the frames of the others' videos go.
    pub fn set_video_sink(&self, sink: Option<Arc<dyn VideoSink>>) {
        *self.inner.video_sink.lock() = sink;
    }

    /// Turns our camera on in the call (the app then sends `camera_frame`),
    /// or off. Off by itself when the call ends.
    pub async fn set_camera(&self, on: bool) -> Result<(), EngineError> {
        let camera = self
            .inner
            .state
            .lock()
            .active
            .as_ref()
            .map(ActiveCall::camera);
        let Some(camera) = camera else {
            return if on {
                Err(EngineError::Internal {
                    message: "not in a call".into(),
                })
            } else {
                Ok(())
            };
        };
        self.inner
            .run(async move {
                camera
                    .set(on)
                    .await
                    .map_err(|message| EngineError::Internal { message })
            })
            .await
    }

    /// A frame from our camera: a `CVPixelBufferRef` the app retained for
    /// the engine, upright (portrait). The engine releases it, also when the
    /// camera is off.
    pub fn camera_frame(&self, pixel_buffer: u64, timestamp_us: i64) {
        let camera = self
            .inner
            .state
            .lock()
            .active
            .as_ref()
            .map(ActiveCall::camera);
        let pixel_buffer = pixel_buffer as usize as *mut std::ffi::c_void;
        match camera {
            // Safety: the app hands over a retained CVPixelBufferRef.
            Some(camera) => unsafe { camera.frame(pixel_buffer, timestamp_us) },
            None => release_pixel_buffer(pixel_buffer),
        }
    }

    /// Shows a teammate's screen share (its frames go to the `VideoSink`),
    /// or stops.
    pub fn watch_screen_share(&self, track_id: String, watch: bool) {
        // LiveKit sends the subscription from a task of its own: on the
        // app's thread that needs the engine's runtime, or it panics.
        let _runtime = self.inner.runtime.enter();
        if let Some(active) = self.inner.state.lock().active.as_ref() {
            active.watch(&track_id, watch);
        }
    }

    // ---- Rooms ----

    /// The team's rooms, each with who's in it.
    pub async fn rooms(&self) -> Result<Vec<Room>, EngineError> {
        let api = self.inner.api.clone();
        let result = self
            .inner
            .run(async move {
                let (rooms, presence) = tokio::join!(api.rooms(), api.rooms_presence());
                let rooms = rooms?;
                // Who's in them is extra: without it the list still stands.
                let mut presence = presence.unwrap_or_else(|e| {
                    log::warn!("engine: rooms presence failed: {e}");
                    Default::default()
                });
                Ok(rooms
                    .into_iter()
                    .map(|room| Room {
                        participant_ids: presence.remove(&room.id).unwrap_or_default(),
                        id: room.id,
                        name: room.name,
                    })
                    .collect())
            })
            .await;
        self.inner.check_session(result)
    }

    pub async fn create_room(&self, name: String) -> Result<Room, EngineError> {
        let api = self.inner.api.clone();
        let result = self
            .inner
            .run(async move { api.create_room(&name).await })
            .await;
        let room = self.inner.check_session(result)?;
        Ok(Room {
            id: room.id,
            name: room.name,
            participant_ids: vec![],
        })
    }

    pub async fn rename_room(&self, room_id: String, name: String) -> Result<(), EngineError> {
        let api = self.inner.api.clone();
        let result = self
            .inner
            .run(async move { api.rename_room(&room_id, &name).await })
            .await;
        self.inner.check_session(result)
    }

    pub async fn delete_room(&self, room_id: String) -> Result<(), EngineError> {
        let api = self.inner.api.clone();
        let result = self
            .inner
            .run(async move { api.delete_room(&room_id).await })
            .await;
        self.inner.check_session(result)
    }

    // ---- Missed calls ----

    /// The teammates whose calls we missed, the last first. The same on all
    /// our devices: `MissedCallsChanged` says when to fetch them again.
    pub async fn missed_calls(&self) -> Result<Vec<MissedCall>, EngineError> {
        let api = self.inner.api.clone();
        let result = self
            .inner
            .run(async move { api.missed_calls().await })
            .await;
        self.inner.check_session(result)
    }

    /// Clears the calls we missed from `caller_id`, or all of them, on all
    /// our devices.
    pub async fn clear_missed_calls(&self, caller_id: Option<String>) -> Result<(), EngineError> {
        let api = self.inner.api.clone();
        let result = self
            .inner
            .run(async move { api.clear_missed_calls(caller_id.as_deref()).await })
            .await;
        self.inner.check_session(result)
    }

    /// Joins one of the team's rooms: `JoiningRoom`, then `InRoom`, or
    /// `CallFailed`. Hang up to leave.
    pub fn join_room(&self, room_id: String, room_name: String) {
        self.inner.join_room(room_id, room_name);
    }

    // ---- Invites ----

    /// Invites a teammate into our call; `OutgoingInviteEnded` tells how it
    /// went. Ringing stops after a minute.
    pub fn invite(&self, teammate_id: String) {
        self.inner.invite(teammate_id);
    }

    /// Takes back our invite to a teammate.
    pub fn cancel_invite(&self, teammate_id: String) {
        self.inner
            .end_invite(&teammate_id, None, InviteOutcome::Cancelled, true);
    }

    /// Joins the call we're invited to (`InviteReceived`), or declines.
    pub fn answer_invite(&self, inviter_id: String, invite_id: String, accept: bool) {
        self.inner.answer_invite(inviter_id, invite_id, accept);
    }

    // ---- With external media: how the app's joining and call went ----

    /// The app joined the call it was asked to (`JoinCall`); `muted` if the
    /// microphone starts off.
    pub fn media_joined(&self, muted: bool) {
        self.inner.media_joined(muted);
    }

    /// Joining failed; the call ends, and the other side hears of it.
    pub fn media_failed(&self, message: String) {
        self.inner.media_failed(message);
    }

    /// The call ended in the app (its own hang-up button, a shortcut, a
    /// crash): the other side hears of it.
    pub fn media_ended(&self) {
        self.inner.media_ended();
    }

    /// The call moved to another of our devices, which joined it.
    pub fn media_moved_elsewhere(&self) {
        self.inner.on_moved_elsewhere();
    }
}

impl HoppEngine {
    fn start(
        server: String,
        listener: Arc<dyn EngineListener>,
        external_media: bool,
    ) -> Result<Arc<Self>, EngineError> {
        logging::init();
        let api = Api::new(&server)?;
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("hopp-engine")
            .enable_all()
            .build()
            .map_err(|e| EngineError::Internal {
                message: e.to_string(),
            })?;
        let inner = Arc::new(Inner {
            runtime: runtime.handle().clone(),
            api,
            listener,
            external_media,
            state: Mutex::new(State::default()),
            video_sink: Mutex::new(None),
        });
        log::info!("engine: started for {server}");
        Ok(Arc::new(Self {
            inner,
            runtime: Some(runtime),
        }))
    }
}

impl Drop for HoppEngine {
    fn drop(&mut self) {
        let active = {
            let mut state = self.inner.state.lock();
            state.signaling = None;
            state.active.take()
        };
        if let Some(runtime) = self.runtime.take() {
            if let Some(call) = active {
                runtime.block_on(async {
                    let _ = tokio::time::timeout(Duration::from_secs(2), call.leave()).await;
                });
            }
            runtime.shutdown_background();
        }
    }
}

pub(crate) struct Inner {
    runtime: Handle,
    api: Api,
    listener: Arc<dyn EngineListener>,
    /// The app joins calls itself (`EngineEvent::JoinCall`).
    external_media: bool,
    state: Mutex<State>,
    /// Where the others' video frames go.
    video_sink: Mutex<Option<Arc<dyn VideoSink>>>,
}

struct State {
    call: CallState,
    /// Numbers call attempts, so a timer or a connect that finishes late
    /// can tell its call is over. Changes whenever a call starts or ends.
    generation: u64,
    signaling: Option<Signaling>,
    /// Numbers connections, so a replaced one's late reports are ignored.
    signaling_count: u64,
    connection: ConnectionState,
    active: Option<ActiveCall>,
    timer: Option<JoinHandle<()>>,
    /// We placed or accepted the call and its tokens haven't come yet.
    awaiting_tokens: bool,
    /// With external media: the app is joining the call.
    media_pending: bool,
    /// Away from the computer, as the app said last: since when, in Unix
    /// seconds.
    idle_since: Option<i64>,
    /// The phone's VoIP push token, and whether it's the sandbox's.
    push_token: Option<(String, bool)>,
    push_state: PushState,
    /// Muted before the call was on: it starts muted.
    start_muted: bool,
    /// While `Asking`: our request's id.
    join_request: Option<String>,
    /// Our invites into the call that are ringing: by invitee, the invite's
    /// id and its timer. They end with the call.
    outgoing_invites: HashMap<String, (String, JoinHandle<()>)>,
    /// Invites to us that are waiting for an answer: by invite id, the
    /// inviter and the timer after which the invite lapses.
    incoming_invites: HashMap<String, (String, JoinHandle<()>)>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            call: CallState::Idle,
            generation: 0,
            signaling: None,
            signaling_count: 0,
            connection: ConnectionState::SignedOut,
            active: None,
            timer: None,
            awaiting_tokens: false,
            media_pending: false,
            idle_since: None,
            push_token: None,
            push_state: PushState::NotRegistered,
            start_muted: false,
            join_request: None,
            outgoing_invites: HashMap::new(),
            incoming_invites: HashMap::new(),
        }
    }
}

/// What we're joining: a teammate's call, or one of the team's rooms.
#[derive(Debug, Clone)]
enum Target {
    Peer(String),
    Room { id: String, name: String },
}

impl Target {
    fn joining(&self) -> CallState {
        match self {
            Target::Peer(peer_id) => CallState::Connecting {
                peer_id: peer_id.clone(),
            },
            Target::Room { id, name } => CallState::JoiningRoom {
                room_id: id.clone(),
                room_name: name.clone(),
            },
        }
    }

    fn joined(self, muted: bool) -> CallState {
        match self {
            Target::Peer(peer_id) => CallState::Active { peer_id, muted },
            Target::Room { id, name } => CallState::InRoom {
                room_id: id,
                room_name: name,
                muted,
            },
        }
    }
}

impl State {
    /// Moves to `next`, starting a new attempt when leaving or reaching Idle.
    fn transition(&mut self, next: CallState) -> EngineEvent {
        if (self.call == CallState::Idle) != (next == CallState::Idle) {
            self.generation += 1;
            self.awaiting_tokens = false;
            self.start_muted = false;
            self.media_pending = false;
            self.join_request = None;
            if let Some(timer) = self.timer.take() {
                timer.abort();
            }
            // The invites were into this call; the app drops them with it.
            let invites: Vec<_> = self.outgoing_invites.drain().collect();
            for (invitee_id, (invite_id, timer)) in invites {
                timer.abort();
                self.send(ClientMessage::InviteCancel {
                    invitee_id,
                    invite_id,
                });
            }
        }
        self.call = next.clone();
        EngineEvent::CallStateChanged { state: next }
    }

    /// In a call or a room, or joining one: the device that's in it.
    fn in_call(&self) -> bool {
        matches!(
            self.call,
            CallState::Connecting { .. }
                | CallState::Active { .. }
                | CallState::JoiningRoom { .. }
                | CallState::InRoom { .. }
        )
    }

    /// The tokens are here: joining `target` now. With external media the
    /// app joins (`EngineEvent::JoinCall`).
    fn begin_media(&mut self, target: &Target, external_media: bool) -> EngineEvent {
        if let Some(timer) = self.timer.take() {
            timer.abort();
        }
        let event = self.transition(target.joining());
        self.awaiting_tokens = false;
        self.media_pending = external_media;
        event
    }

    fn send(&self, message: ClientMessage) -> bool {
        self.signaling
            .as_ref()
            .is_some_and(|signaling| signaling.send(&message))
    }

    /// The other side of the call, if there is a call. Not while asking to
    /// join one: that has no other side yet.
    fn peer(&self) -> Option<&str> {
        match &self.call {
            CallState::Idle
            | CallState::Asking { .. }
            | CallState::JoiningRoom { .. }
            | CallState::InRoom { .. } => None,
            CallState::Outgoing { teammate_id, .. } => Some(teammate_id),
            CallState::Incoming { caller_id } => Some(caller_id),
            CallState::Connecting { peer_id } | CallState::Active { peer_id, .. } => Some(peer_id),
        }
    }
}

impl Inner {
    fn emit(&self, events: impl IntoIterator<Item = EngineEvent>) {
        for event in events {
            self.listener.on_event(event);
        }
    }

    /// Runs `future` on the engine's runtime, so callers on any thread or
    /// executor can await it.
    async fn run<T: Send + 'static>(
        &self,
        future: impl std::future::Future<Output = Result<T, EngineError>> + Send + 'static,
    ) -> Result<T, EngineError> {
        self.runtime
            .spawn(future)
            .await
            .map_err(|e| EngineError::Internal {
                message: e.to_string(),
            })?
    }

    fn check_session<T>(&self, result: Result<T, EngineError>) -> Result<T, EngineError> {
        if let Err(EngineError::SessionExpired) = &result {
            self.on_session_expired();
        }
        result
    }

    fn set_token(self: &Arc<Self>, token: Option<String>) {
        if self.api.token() == token {
            return;
        }
        // Registered again once the new session's connection comes up.
        self.set_push_state(PushState::NotRegistered);
        self.end_call_locally(true);
        // The phone no longer rings for the one signing out.
        if let (Some(session), Some((push_token, _))) =
            (self.api.token(), self.state.lock().push_token.clone())
        {
            let api = self.api.clone();
            self.runtime.spawn(async move {
                if let Err(e) = api.delete_push_token(&push_token, &session).await {
                    log::warn!("engine: taking back the push token failed: {e}");
                }
            });
        }
        self.api.set_token(token.clone());
        match token {
            Some(token) => self.connect(&token),
            None => self.disconnect(),
        }
    }

    fn reconnect_if_needed(self: &Arc<Self>) {
        let Some(token) = self.api.token() else {
            return;
        };
        let connected = self
            .state
            .lock()
            .signaling
            .as_ref()
            .is_some_and(Signaling::is_connected);
        if !connected {
            self.connect(&token);
        }
    }

    fn woken_by_push(self: &Arc<Self>) {
        let Some(token) = self.api.token() else {
            return;
        };
        if self.state.lock().call == CallState::Idle {
            self.connect(&token);
        } else {
            self.reconnect_if_needed();
        }
    }

    fn set_push_token(self: &Arc<Self>, token: Option<String>, sandbox: bool) {
        if token.is_none() {
            self.set_push_state(PushState::NotRegistered);
        }
        let old = {
            let mut state = self.state.lock();
            let new = token.map(|token| (token, sandbox));
            if state.push_token == new {
                return;
            }
            std::mem::replace(&mut state.push_token, new)
        };
        let Some(session) = self.api.token() else {
            return;
        };
        // Its own statement: a guard in the match would be held through
        // register_push_token, which locks again (a deadlock).
        let new = self.state.lock().push_token.clone();
        match (new, old) {
            (Some(_), _) => self.register_push_token(),
            (None, Some((old, _))) => {
                let api = self.api.clone();
                self.runtime.spawn(async move {
                    if let Err(e) = api.delete_push_token(&old, &session).await {
                        log::warn!("engine: taking back the push token failed: {e}");
                    }
                });
            }
            (None, None) => {}
        }
    }

    /// Gives the server the phone's push token, if there is one. Again on
    /// every connection: cheap, and a server updated since hears of it too.
    /// A failure is tried again a few times.
    fn register_push_token(self: &Arc<Self>) {
        let Some((token, sandbox)) = self.state.lock().push_token.clone() else {
            return;
        };
        if self.state.lock().push_state != PushState::Registered {
            self.set_push_state(PushState::Registering);
        }
        let engine = Arc::downgrade(self);
        let api = self.api.clone();
        self.runtime.spawn(async move {
            for attempt in 1..=3u64 {
                let result = api.save_push_token(&token, sandbox).await;
                let Some(engine) = engine.upgrade() else {
                    return;
                };
                // Signed out, or a new token meanwhile: not this one's to say.
                let current = engine.state.lock().push_token.clone();
                if api.token().is_none() || current.map(|(t, _)| t) != Some(token.clone()) {
                    return;
                }
                let state = match result {
                    Ok(true) => PushState::Registered,
                    Ok(false) => PushState::Unsupported,
                    Err(EngineError::SessionExpired | EngineError::NotSignedIn) => return,
                    Err(e) => {
                        log::warn!("engine: registering the push token failed: {e}");
                        PushState::Failed {
                            reason: e.to_string(),
                        }
                    }
                };
                let failed = matches!(state, PushState::Failed { .. });
                engine.set_push_state(state);
                if !failed {
                    log::info!("engine: push token registered");
                    return;
                }
                drop(engine);
                tokio::time::sleep(Duration::from_secs(20 * attempt)).await;
            }
        });
    }

    fn set_push_state(&self, push_state: PushState) {
        {
            let mut state = self.state.lock();
            if state.push_state == push_state {
                return;
            }
            state.push_state = push_state.clone();
        }
        self.emit([EngineEvent::PushStateChanged { state: push_state }]);
    }

    /// Starts a new connection, replacing the one there is.
    fn connect(self: &Arc<Self>, token: &str) {
        {
            let mut state = self.state.lock();
            state.signaling_count += 1;
            let id = state.signaling_count;
            // Dropping the old connection stops it; it reports nothing more.
            state.signaling = None;
            state.connection = ConnectionState::Connecting;
            state.signaling = Some(Signaling::start(
                &self.runtime,
                id,
                self.api.websocket_url(token),
                Arc::downgrade(self),
            ));
        }
        self.emit([EngineEvent::ConnectionChanged {
            state: ConnectionState::Connecting,
        }]);
    }

    fn disconnect(&self) {
        let event = {
            let mut state = self.state.lock();
            state.signaling = None;
            state.connection = ConnectionState::SignedOut;
            EngineEvent::ConnectionChanged {
                state: ConnectionState::SignedOut,
            }
        };
        self.emit([event]);
    }

    pub(crate) fn on_connection_changed(self: &Arc<Self>, id: u64, connection: ConnectionState) {
        let events = {
            let mut state = self.state.lock();
            if state.signaling.as_ref().map(|s| s.id) != Some(id) {
                return;
            }
            let was_connected = state.connection == ConnectionState::Connected;
            state.connection = connection.clone();
            let came_up = !was_connected && state.connection == ConnectionState::Connected;
            if came_up && state.idle_since.is_some() {
                let since = state.idle_since;
                state.send(ClientMessage::IdleStatus { idle: true, since });
            }
            if came_up && state.push_token.is_some() {
                drop(state);
                self.register_push_token();
                state = self.state.lock();
            }
            let mut events = vec![EngineEvent::ConnectionChanged { state: connection }];
            if was_connected && state.connection != ConnectionState::Connected {
                events.extend(Self::connection_lost(&mut state));
            }
            events
        };
        self.emit(events);
    }

    /// Without the server a ringing call can't be answered, and an answered
    /// one never gets its tokens, so those end. A call that's on keeps going:
    /// its audio doesn't go through the server.
    fn connection_lost(state: &mut State) -> Vec<EngineEvent> {
        // Their answers would come over the connection.
        let mut events: Vec<_> = state
            .outgoing_invites
            .drain()
            .map(|(invitee_id, (_, timer))| {
                timer.abort();
                EngineEvent::OutgoingInviteEnded {
                    invitee_id,
                    outcome: InviteOutcome::NotConnected,
                }
            })
            .collect();
        events.extend(
            state
                .incoming_invites
                .drain()
                .map(|(invite_id, (_, timer))| {
                    timer.abort();
                    EngineEvent::InviteEnded { invite_id }
                }),
        );
        events.extend(Self::call_after_connection_lost(state));
        events
    }

    fn call_after_connection_lost(state: &mut State) -> Vec<EngineEvent> {
        match &state.call {
            CallState::Outgoing { .. } | CallState::Connecting { .. } if state.awaiting_tokens => {
                vec![
                    state.transition(CallState::Idle),
                    EngineEvent::CallFailed {
                        failure: CallFailure::NotConnected,
                    },
                ]
            }
            CallState::Incoming { .. } => {
                vec![state.transition(CallState::Idle), EngineEvent::CallEnded]
            }
            // Its answer would come over the connection.
            CallState::Asking { .. } => vec![
                state.transition(CallState::Idle),
                EngineEvent::CallFailed {
                    failure: CallFailure::NotConnected,
                },
            ],
            _ => vec![],
        }
    }

    pub(crate) fn on_session_expired(&self) {
        self.end_call_locally(false);
        self.api.set_token(None);
        self.disconnect();
        self.emit([EngineEvent::SessionExpired]);
    }

    // ---- The user's actions ----

    fn call(self: &Arc<Self>, teammate_id: String) {
        let events = {
            let mut state = self.state.lock();
            if state.call != CallState::Idle {
                log::warn!("engine: already in a call, not calling {teammate_id}");
                return;
            }
            if state.connection != ConnectionState::Connected
                || !state.send(ClientMessage::CallRequest {
                    callee_id: teammate_id.clone(),
                })
            {
                drop(state);
                self.emit([EngineEvent::CallFailed {
                    failure: CallFailure::NotConnected,
                }]);
                return;
            }
            let event = state.transition(CallState::Outgoing {
                teammate_id: teammate_id.clone(),
                ringing: false,
            });
            state.awaiting_tokens = true;
            let generation = state.generation;
            state.timer = Some(self.after(OUTGOING_RING, move |engine| {
                engine.ring_timed_out(generation)
            }));
            vec![event]
        };
        self.emit(events);
    }

    fn ask_to_join(self: &Arc<Self>, teammate_id: String) {
        let events = {
            let mut state = self.state.lock();
            if state.call != CallState::Idle {
                log::warn!("engine: already in a call, not asking to join {teammate_id}'s");
                return;
            }
            let request_id = new_request_id(state.generation);
            if state.connection != ConnectionState::Connected
                || !state.send(ClientMessage::JoinRequest {
                    target_id: teammate_id.clone(),
                    request_id: request_id.clone(),
                })
            {
                drop(state);
                self.emit([EngineEvent::CallFailed {
                    failure: CallFailure::NotConnected,
                }]);
                return;
            }
            let event = state.transition(CallState::Asking { teammate_id });
            state.join_request = Some(request_id);
            let generation = state.generation;
            state.timer = Some(self.after(ASKING_WAIT, move |engine| {
                engine.asking_timed_out(generation)
            }));
            vec![event]
        };
        self.emit(events);
    }

    fn answer_join_request(&self, requester_id: String, request_id: String, accept: bool) {
        self.state.lock().send(ClientMessage::JoinRequestAnswer {
            requester_id,
            request_id,
            accept,
        });
    }

    fn accept(self: &Arc<Self>) {
        let events = {
            let mut state = self.state.lock();
            let CallState::Incoming { caller_id } = state.call.clone() else {
                return;
            };
            if !state.send(ClientMessage::CallAccept {
                caller_id: caller_id.clone(),
            }) {
                let event = state.transition(CallState::Idle);
                drop(state);
                self.emit([
                    event,
                    EngineEvent::CallFailed {
                        failure: CallFailure::NotConnected,
                    },
                ]);
                return;
            }
            let event = state.transition(CallState::Connecting { peer_id: caller_id });
            state.awaiting_tokens = true;
            if let Some(timer) = state.timer.take() {
                timer.abort();
            }
            let generation = state.generation;
            state.timer = Some(self.after(TOKENS_WAIT, move |engine| {
                engine.tokens_timed_out(generation)
            }));
            vec![event]
        };
        self.emit(events);
    }

    fn reject(&self) {
        let events = {
            let mut state = self.state.lock();
            let CallState::Incoming { caller_id } = state.call.clone() else {
                return;
            };
            state.send(ClientMessage::CallReject {
                caller_id,
                reason: "rejected",
            });
            vec![state.transition(CallState::Idle), EngineEvent::CallEnded]
        };
        self.emit(events);
    }

    fn hang_up(&self) {
        if matches!(self.state.lock().call, CallState::Incoming { .. }) {
            self.reject();
        } else {
            self.end_call_locally(true);
        }
    }

    fn set_idle(&self, idle: bool, idle_seconds: u64) {
        let mut state = self.state.lock();
        if state.idle_since.is_some() == idle {
            return;
        }
        state.idle_since = idle.then(|| {
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |d| d.as_secs());
            now.saturating_sub(idle_seconds) as i64
        });
        let since = state.idle_since;
        state.send(ClientMessage::IdleStatus { idle, since });
    }

    fn set_muted(&self, muted: bool) {
        let events = {
            let mut state = self.state.lock();
            let next = match state.call.clone() {
                CallState::Active { peer_id, .. } => CallState::Active { peer_id, muted },
                CallState::InRoom {
                    room_id, room_name, ..
                } => CallState::InRoom {
                    room_id,
                    room_name,
                    muted,
                },
                CallState::Idle => return,
                // Not on yet: it starts that way.
                _ => {
                    state.start_muted = muted;
                    return;
                }
            };
            if let Some(active) = &state.active {
                // Inside the runtime, should LiveKit start a task for it.
                let _runtime = self.runtime.enter();
                active.set_muted(muted);
            }
            vec![state.transition(next)]
        };
        self.emit(events);
    }

    /// Ends whatever call there is: leaves the room and, if `notify`, tells
    /// the other side.
    fn end_call_locally(&self, notify: bool) {
        let (events, active) = {
            let mut state = self.state.lock();
            if let CallState::Asking { .. } = state.call {
                if let (true, Some(request_id)) = (notify, state.join_request.take()) {
                    state.send(ClientMessage::JoinRequestCancel { request_id });
                }
                let event = state.transition(CallState::Idle);
                drop(state);
                self.emit([event, EngineEvent::CallEnded]);
                return;
            }
            if state.call == CallState::Idle {
                return;
            }
            // A room has no other side to tell: leaving it is enough.
            if let (true, Some(peer)) = (notify, state.peer().map(str::to_owned)) {
                state.send(ClientMessage::CallEnd {
                    participant_id: peer,
                });
            }
            let active = state.active.take();
            (
                vec![state.transition(CallState::Idle), EngineEvent::CallEnded],
                active,
            )
        };
        self.leave(active);
        self.emit(events);
    }

    // ---- The server's messages ----

    pub(crate) fn on_server_message(self: &Arc<Self>, message: ServerMessage) {
        log::info!("engine: received {message:?}");
        match message {
            ServerMessage::IncomingCall { caller_id } => self.on_incoming_call(caller_id),
            ServerMessage::CallRinging { callee_id } => self.on_call_ringing(callee_id),
            ServerMessage::IncomingCallHandled { caller_id, missed } => {
                self.on_incoming_call_handled(caller_id, missed)
            }
            ServerMessage::CalleeOffline { callee_id } => {
                self.end_invite(&callee_id, None, InviteOutcome::Offline, false);
                self.fail_outgoing(Some(&callee_id), CallFailure::Offline)
            }
            ServerMessage::CallReject { reason } => {
                let failure = match reason.as_deref() {
                    Some("in-call") => CallFailure::Busy,
                    Some("already-calling") => CallFailure::AlreadyCalling,
                    Some("trial-ended") => CallFailure::TrialEnded,
                    _ => CallFailure::Rejected,
                };
                self.fail_outgoing(None, failure);
            }
            ServerMessage::CallAccept => {}
            ServerMessage::CallTokens {
                audio_token,
                video_token,
                participant,
            } => self.on_call_tokens(
                Tokens {
                    audio: audio_token,
                    video: video_token,
                },
                participant,
            ),
            ServerMessage::CallEnd { participant_id } => {
                let (ours, ringing) = {
                    let state = self.state.lock();
                    (
                        state.peer() == Some(participant_id.as_str()),
                        matches!(state.call, CallState::Incoming { .. }),
                    )
                };
                if ours {
                    self.end_call_locally(false);
                    if ringing {
                        self.emit([EngineEvent::CallMissed {
                            caller_id: participant_id,
                        }]);
                    }
                }
            }
            ServerMessage::PresenceCheck { room } => {
                let state = self.state.lock();
                let in_call = state.in_call();
                state.send(ClientMessage::PresenceAck { room, in_call });
            }
            ServerMessage::TeammatesChanged => self.emit([EngineEvent::TeammatesChanged]),
            ServerMessage::MissedCallsChanged => self.emit([EngineEvent::MissedCallsChanged]),
            ServerMessage::IncomingJoinRequest {
                requester_id,
                request_id,
            } => {
                // Only the device that's in the call is asked.
                let in_call = self.state.lock().in_call();
                if in_call {
                    self.emit([EngineEvent::JoinRequested {
                        requester_id,
                        request_id,
                    }]);
                }
            }
            ServerMessage::JoinRequestCancel { request_id, .. } => {
                self.emit([EngineEvent::JoinRequestEnded { request_id }])
            }
            ServerMessage::JoinRequestAccept {
                request_id,
                answerer_id,
            } => self.on_let_in(request_id, answerer_id),
            ServerMessage::JoinRequestReject { request_id, reason } => {
                let failure = match reason.as_deref() {
                    Some("not-in-call") => CallFailure::NotInCall,
                    _ => CallFailure::Rejected,
                };
                self.stop_asking(&request_id, failure);
            }
            ServerMessage::IncomingInvite {
                inviter_id,
                invite_id,
                initiated_at,
            } => self.on_incoming_invite(inviter_id, invite_id, initiated_at),
            ServerMessage::InviteCancel { invite_id, .. } => {
                let pending = self.state.lock().incoming_invites.remove(&invite_id);
                if let Some((_, timer)) = pending {
                    timer.abort();
                    self.emit([EngineEvent::InviteEnded { invite_id }]);
                }
            }
            ServerMessage::InviteAccept {
                invitee_id,
                invite_id,
            } => self.end_invite(
                &invitee_id,
                Some(&invite_id),
                InviteOutcome::Accepted,
                false,
            ),
            ServerMessage::InviteReject {
                invitee_id,
                invite_id,
                reason,
            } => {
                let outcome = match reason.as_deref() {
                    Some("in-call") => InviteOutcome::Busy,
                    _ => InviteOutcome::Rejected,
                };
                self.end_invite(&invitee_id, Some(&invite_id), outcome, false);
            }
            ServerMessage::Error { message } => self.emit([EngineEvent::ServerError { message }]),
            ServerMessage::Other(_) => {}
        }
    }

    fn on_incoming_call(self: &Arc<Self>, caller_id: String) {
        let events = {
            let mut state = self.state.lock();
            if state.call != CallState::Idle {
                if state.peer() == Some(caller_id.as_str()) {
                    return;
                }
                state.send(ClientMessage::CallReject {
                    caller_id: caller_id.clone(),
                    reason: "in-call",
                });
                drop(state);
                self.emit([EngineEvent::CallMissed { caller_id }]);
                return;
            }
            let event = state.transition(CallState::Incoming { caller_id });
            let generation = state.generation;
            state.timer = Some(self.after(INCOMING_RING, move |engine| {
                engine.ring_timed_out(generation)
            }));
            vec![event]
        };
        self.emit(events);
    }

    /// Another of our apps answered or declined: stop ringing here. The app
    /// that did it isn't ringing any more, so it isn't affected. `missed`:
    /// nobody answered (another app gave up ringing first), so it's missed
    /// here too.
    fn on_incoming_call_handled(&self, caller_id: String, missed: bool) {
        let events = {
            let mut state = self.state.lock();
            if state.call
                != (CallState::Incoming {
                    caller_id: caller_id.clone(),
                })
            {
                return;
            }
            log::info!(
                "engine: call from {caller_id} handled on another device (missed: {missed})"
            );
            if let Some(timer) = state.timer.take() {
                timer.abort();
            }
            let mut events = vec![state.transition(CallState::Idle), EngineEvent::CallEnded];
            if missed {
                events.push(EngineEvent::CallMissed { caller_id });
            }
            events
        };
        self.emit(events);
    }

    fn on_call_ringing(&self, callee_id: String) {
        let events = {
            let mut state = self.state.lock();
            match &state.call {
                CallState::Outgoing {
                    teammate_id,
                    ringing: false,
                } if *teammate_id == callee_id => {}
                _ => return,
            }
            vec![state.transition(CallState::Outgoing {
                teammate_id: callee_id,
                ringing: true,
            })]
        };
        self.emit(events);
    }

    fn fail_outgoing(&self, teammate: Option<&str>, failure: CallFailure) {
        let events = {
            let mut state = self.state.lock();
            let CallState::Outgoing { teammate_id, .. } = &state.call else {
                return;
            };
            if teammate.is_some_and(|t| t != teammate_id) {
                return;
            }
            vec![
                state.transition(CallState::Idle),
                EngineEvent::CallFailed { failure },
            ]
        };
        self.emit(events);
    }

    /// Someone in the call let us in: join it through them. The server only
    /// lets in whom it asked, so the tokens come over HTTP, as for a take-over.
    fn on_let_in(self: &Arc<Self>, request_id: String, answerer_id: String) {
        let (event, generation) = {
            let mut state = self.state.lock();
            if !matches!(state.call, CallState::Asking { .. })
                || state.join_request.as_deref() != Some(request_id.as_str())
            {
                return;
            }
            if let Some(timer) = state.timer.take() {
                timer.abort();
            }
            state.join_request = None;
            let event = state.transition(CallState::Connecting {
                peer_id: answerer_id.clone(),
            });
            state.awaiting_tokens = true;
            let generation = state.generation;
            state.timer = Some(self.after(TOKENS_WAIT, move |engine| {
                engine.tokens_timed_out(generation)
            }));
            (event, generation)
        };
        self.emit([event]);
        self.join_through(generation, answerer_id);
    }

    /// Joins the call `peer_id` is in, with tokens from the server over HTTP
    /// (it checks that we were let in or invited). The call may be in one of
    /// the team's rooms.
    fn join_through(self: &Arc<Self>, generation: u64, peer_id: String) {
        let engine = self.clone();
        self.runtime.spawn(async move {
            match engine.api.join_call(&peer_id).await {
                Ok(tokens) => engine.joined_over_http(generation, Target::Peer(peer_id), tokens),
                Err(e) => engine.http_join_failed(generation, e, "joining the call"),
            }
        });
    }

    /// Tokens asked for over HTTP are here: join with them, in the room
    /// they name if there is one, else in `target`.
    fn joined_over_http(
        self: &Arc<Self>,
        generation: u64,
        target: Target,
        tokens: api::CallTokens,
    ) {
        let target = match tokens.room {
            Some(room) => Target::Room {
                id: room.id,
                name: room.name,
            },
            None => target,
        };
        let event = {
            let mut state = self.state.lock();
            if state.generation != generation || !state.awaiting_tokens {
                return;
            }
            state.begin_media(&target, self.external_media)
        };
        self.emit([event]);
        self.spawn_media(
            generation,
            target,
            Tokens {
                audio: tokens.audio_token,
                video: tokens.video_token,
            },
        );
    }

    fn http_join_failed(&self, generation: u64, error: EngineError, what: &str) {
        let error = self.check_session(Err::<(), _>(error)).unwrap_err();
        let events = {
            let mut state = self.state.lock();
            if state.generation != generation || !state.awaiting_tokens {
                return;
            }
            let failure = match error {
                EngineError::Server { status: 402 } => CallFailure::TrialEnded,
                e => CallFailure::Media {
                    message: format!("{what}: {e}"),
                },
            };
            vec![
                state.transition(CallState::Idle),
                EngineEvent::CallFailed { failure },
            ]
        };
        self.emit(events);
    }

    /// Our request to join is over without getting in.
    fn stop_asking(&self, request_id: &str, failure: CallFailure) {
        let events = {
            let mut state = self.state.lock();
            if !matches!(state.call, CallState::Asking { .. })
                || state.join_request.as_deref() != Some(request_id)
            {
                return;
            }
            vec![
                state.transition(CallState::Idle),
                EngineEvent::CallFailed { failure },
            ]
        };
        self.emit(events);
    }

    fn on_call_tokens(self: &Arc<Self>, tokens: Tokens, participant: String) {
        let (events, generation) = {
            let mut state = self.state.lock();
            // Only the device that placed or accepted the call joins it.
            let ours = state.awaiting_tokens
                && matches!(
                    state.call,
                    CallState::Outgoing { .. } | CallState::Connecting { .. }
                )
                && state.peer() == Some(participant.as_str());
            if !ours {
                log::info!("engine: tokens for a call on another device, ignoring");
                return;
            }
            let event = state.begin_media(&Target::Peer(participant.clone()), self.external_media);
            (vec![event], state.generation)
        };
        self.emit(events);
        self.spawn_media(generation, Target::Peer(participant), tokens);
    }

    /// Joins the call's media: hands it to the app with external media, or
    /// connects to LiveKit.
    fn spawn_media(self: &Arc<Self>, generation: u64, target: Target, tokens: Tokens) {
        let engine = self.clone();
        self.runtime.spawn(async move {
            if engine.external_media {
                match engine.api.livekit_url().await {
                    Ok(livekit_url) => engine.hand_call_to_app(generation, livekit_url, tokens),
                    Err(e) => engine
                        .media_failed_in(generation, format!("asking for the call server: {e}")),
                }
                return;
            }
            let weak = Arc::downgrade(&engine);
            let frames = Arc::downgrade(&engine);
            let on_frame: FrameSink = Arc::new(move |track_id, pixel_buffer| {
                let Some(engine) = frames.upgrade() else {
                    return;
                };
                let sink = engine.video_sink.lock().clone();
                if let Some(sink) = sink {
                    sink.on_frame(track_id.to_owned(), pixel_buffer as usize as u64);
                }
            });
            let joined = match engine.api.livekit_url().await {
                Ok(url) => {
                    ActiveCall::connect(
                        &url,
                        &tokens.audio,
                        move |event| {
                            if let Some(engine) = weak.upgrade() {
                                engine.on_call_event(generation, event);
                            }
                        },
                        on_frame,
                    )
                    .await
                }
                Err(e) => Err(format!("asking for the call server: {e}")),
            };
            engine.joined(generation, target, joined).await;
        });
    }

    async fn joined(&self, generation: u64, target: Target, joined: Result<ActiveCall, String>) {
        match joined {
            Ok(active) => {
                let outcome = {
                    let mut state = self.state.lock();
                    if state.generation == generation {
                        let muted = state.start_muted;
                        if muted {
                            active.set_muted(true);
                        }
                        state.active = Some(active);
                        Ok(state.transition(target.joined(muted)))
                    } else {
                        Err(active)
                    }
                };
                match outcome {
                    Ok(event) => self.emit([event]),
                    // Hung up while connecting.
                    Err(active) => active.leave().await,
                }
            }
            Err(message) => {
                log::error!("engine: joining the call failed: {message}");
                let events = {
                    let mut state = self.state.lock();
                    if state.generation != generation {
                        return;
                    }
                    if let Target::Peer(peer_id) = target {
                        state.send(ClientMessage::CallEnd {
                            participant_id: peer_id,
                        });
                    }
                    vec![
                        state.transition(CallState::Idle),
                        EngineEvent::CallFailed {
                            failure: CallFailure::Media { message },
                        },
                    ]
                };
                self.emit(events);
            }
        }
    }

    fn on_call_event(&self, generation: u64, event: CallEvent) {
        if self.state.lock().generation != generation {
            return;
        }
        match event {
            CallEvent::Participants(names) => {
                self.emit([EngineEvent::ParticipantsChanged { names }])
            }
            CallEvent::Videos(videos) => self.emit([EngineEvent::VideosChanged { videos }]),
            CallEvent::Disconnected => self.end_call_locally(true),
            CallEvent::MovedElsewhere => self.on_moved_elsewhere(),
        }
    }

    /// Not a hang-up: the other side stays in the call, with our other device.
    fn on_moved_elsewhere(&self) {
        if self.state.lock().call == CallState::Idle {
            return;
        }
        self.end_call_locally(false);
        self.emit([EngineEvent::CallMovedElsewhere]);
    }

    // ---- External media: the app joins ----

    fn hand_call_to_app(&self, generation: u64, livekit_url: String, tokens: Tokens) {
        {
            let state = self.state.lock();
            if state.generation != generation || !state.media_pending {
                return;
            }
        }
        self.emit([EngineEvent::JoinCall {
            livekit_url,
            audio_token: tokens.audio,
            video_token: tokens.video,
        }]);
    }

    fn media_joined(&self, muted: bool) {
        let events = {
            let mut state = self.state.lock();
            let next = match state.call.clone() {
                CallState::Connecting { peer_id } => CallState::Active { peer_id, muted },
                CallState::JoiningRoom { room_id, room_name } => CallState::InRoom {
                    room_id,
                    room_name,
                    muted,
                },
                _ => return,
            };
            if !state.media_pending {
                return;
            }
            state.media_pending = false;
            vec![state.transition(next)]
        };
        self.emit(events);
    }

    fn media_failed(&self, message: String) {
        let generation = self.state.lock().generation;
        self.media_failed_in(generation, message);
    }

    fn media_failed_in(&self, generation: u64, message: String) {
        log::error!("engine: joining the call failed: {message}");
        let events = {
            let mut state = self.state.lock();
            if state.generation != generation || !state.media_pending {
                return;
            }
            if state.call == CallState::Idle {
                return;
            }
            if let Some(peer) = state.peer().map(str::to_owned) {
                state.send(ClientMessage::CallEnd {
                    participant_id: peer,
                });
            }
            vec![
                state.transition(CallState::Idle),
                EngineEvent::CallFailed {
                    failure: CallFailure::Media { message },
                },
            ]
        };
        self.emit(events);
    }

    fn media_ended(&self) {
        let in_call = self.state.lock().in_call();
        if in_call {
            self.end_call_locally(true);
        }
    }

    /// Joins our own call, which runs on another of our devices; LiveKit then
    /// drops that one (the same identity), which sees `MovedElsewhere`.
    fn take_over(self: &Arc<Self>, tokens: Tokens, target: Target) {
        let (event, generation) = {
            let mut state = self.state.lock();
            if state.call != CallState::Idle {
                log::warn!("engine: not taking over a call while in {:?}", state.call);
                return;
            }
            let event = state.transition(target.joining());
            state.media_pending = self.external_media;
            (event, state.generation)
        };
        self.emit([event]);
        self.spawn_media(generation, target, tokens);
    }

    // ---- Rooms ----

    fn join_room(self: &Arc<Self>, room_id: String, room_name: String) {
        let (event, generation) = {
            let mut state = self.state.lock();
            if state.call != CallState::Idle {
                log::warn!("engine: already in a call, not joining room {room_id}");
                return;
            }
            let event = state.transition(CallState::JoiningRoom {
                room_id: room_id.clone(),
                room_name: room_name.clone(),
            });
            state.awaiting_tokens = true;
            let generation = state.generation;
            state.timer = Some(self.after(TOKENS_WAIT, move |engine| {
                engine.tokens_timed_out(generation)
            }));
            (event, generation)
        };
        self.emit([event]);

        let engine = self.clone();
        self.runtime.spawn(async move {
            match engine.api.room_tokens(&room_id).await {
                Ok(tokens) => engine.joined_over_http(
                    generation,
                    Target::Room {
                        id: room_id,
                        name: room_name,
                    },
                    tokens,
                ),
                Err(e) => engine.http_join_failed(generation, e, "joining the room"),
            }
        });
    }

    // ---- Invites ----

    fn invite(self: &Arc<Self>, teammate_id: String) {
        let mut state = self.state.lock();
        if !matches!(
            state.call,
            CallState::Active { .. } | CallState::InRoom { .. }
        ) {
            log::warn!("engine: not in a call, not inviting {teammate_id}");
            return;
        }
        if state.outgoing_invites.contains_key(&teammate_id) {
            return;
        }
        let invite_id = new_request_id(state.generation);
        if state.connection != ConnectionState::Connected
            || !state.send(ClientMessage::InviteRequest {
                invitee_id: teammate_id.clone(),
                invite_id: invite_id.clone(),
            })
        {
            drop(state);
            self.emit([EngineEvent::OutgoingInviteEnded {
                invitee_id: teammate_id,
                outcome: InviteOutcome::NotConnected,
            }]);
            return;
        }
        let (invitee, id) = (teammate_id.clone(), invite_id.clone());
        let timer = self.after(OUTGOING_RING, move |engine| {
            engine.end_invite(&invitee, Some(&id), InviteOutcome::NoAnswer, true)
        });
        state
            .outgoing_invites
            .insert(teammate_id, (invite_id, timer));
    }

    /// Our invite to `invitee_id` is over (that one, if `invite_id` names
    /// it); `cancel` tells them.
    fn end_invite(
        &self,
        invitee_id: &str,
        invite_id: Option<&str>,
        outcome: InviteOutcome,
        cancel: bool,
    ) {
        let event = {
            let mut state = self.state.lock();
            match state.outgoing_invites.get(invitee_id) {
                Some((id, _)) if invite_id.is_none_or(|wanted| wanted == id) => {}
                _ => return,
            }
            let Some((id, timer)) = state.outgoing_invites.remove(invitee_id) else {
                return;
            };
            timer.abort();
            if cancel {
                state.send(ClientMessage::InviteCancel {
                    invitee_id: invitee_id.to_owned(),
                    invite_id: id,
                });
            }
            EngineEvent::OutgoingInviteEnded {
                invitee_id: invitee_id.to_owned(),
                outcome,
            }
        };
        self.emit([event]);
    }

    fn on_incoming_invite(
        self: &Arc<Self>,
        inviter_id: String,
        invite_id: String,
        initiated_at: Option<i64>,
    ) {
        // One that waited for us while we were offline has lapsed.
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or_default();
        if initiated_at.is_some_and(|at| now - at > INCOMING_RING.as_secs() as i64) {
            log::info!("engine: invite {invite_id} from {inviter_id} lapsed, ignoring");
            return;
        }
        let event = {
            let mut state = self.state.lock();
            if state.call != CallState::Idle {
                state.send(ClientMessage::InviteAnswer {
                    inviter_id,
                    invite_id,
                    accept: false,
                    reason: "in-call",
                });
                return;
            }
            let id = invite_id.clone();
            let timer = self.after(INCOMING_RING, move |engine| engine.invite_lapsed(&id));
            if let Some((_, old)) = state
                .incoming_invites
                .insert(invite_id.clone(), (inviter_id.clone(), timer))
            {
                old.abort();
            }
            EngineEvent::InviteReceived {
                inviter_id,
                invite_id,
            }
        };
        self.emit([event]);
    }

    fn invite_lapsed(&self, invite_id: &str) {
        let lapsed = self.state.lock().incoming_invites.remove(invite_id);
        if lapsed.is_some() {
            self.emit([EngineEvent::InviteEnded {
                invite_id: invite_id.to_owned(),
            }]);
        }
    }

    fn answer_invite(self: &Arc<Self>, inviter_id: String, invite_id: String, accept: bool) {
        let (event, generation) = {
            let mut state = self.state.lock();
            // Lapsed or taken back: nothing to answer.
            let Some((_, timer)) = state.incoming_invites.remove(&invite_id) else {
                return;
            };
            timer.abort();
            if !accept || state.call != CallState::Idle {
                state.send(ClientMessage::InviteAnswer {
                    inviter_id,
                    invite_id,
                    accept: false,
                    reason: if accept { "in-call" } else { "rejected" },
                });
                return;
            }
            if !state.send(ClientMessage::InviteAnswer {
                inviter_id: inviter_id.clone(),
                invite_id,
                accept: true,
                reason: "",
            }) {
                drop(state);
                self.emit([EngineEvent::CallFailed {
                    failure: CallFailure::NotConnected,
                }]);
                return;
            }
            let event = state.transition(CallState::Connecting {
                peer_id: inviter_id.clone(),
            });
            state.awaiting_tokens = true;
            let generation = state.generation;
            state.timer = Some(self.after(TOKENS_WAIT, move |engine| {
                engine.tokens_timed_out(generation)
            }));
            (event, generation)
        };
        self.emit([event]);
        self.join_through(generation, inviter_id);
    }

    // ---- Timers ----

    fn ring_timed_out(&self, generation: u64) {
        let events = {
            let mut state = self.state.lock();
            if state.generation != generation {
                return;
            }
            match state.call.clone() {
                CallState::Outgoing { teammate_id, .. } => {
                    state.send(ClientMessage::CallEnd {
                        participant_id: teammate_id,
                    });
                    vec![
                        state.transition(CallState::Idle),
                        EngineEvent::CallFailed {
                            failure: CallFailure::NoAnswer,
                        },
                    ]
                }
                CallState::Incoming { caller_id } => {
                    state.send(ClientMessage::CallReject {
                        caller_id: caller_id.clone(),
                        reason: "rejected",
                    });
                    vec![
                        state.transition(CallState::Idle),
                        EngineEvent::CallEnded,
                        EngineEvent::CallMissed { caller_id },
                    ]
                }
                _ => return,
            }
        };
        self.emit(events);
    }

    fn asking_timed_out(&self, generation: u64) {
        let request_id = {
            let mut state = self.state.lock();
            if state.generation != generation {
                return;
            }
            let Some(request_id) = state.join_request.take() else {
                return;
            };
            state.send(ClientMessage::JoinRequestCancel {
                request_id: request_id.clone(),
            });
            state.join_request = Some(request_id.clone());
            request_id
        };
        self.stop_asking(&request_id, CallFailure::NoAnswer);
    }

    fn tokens_timed_out(&self, generation: u64) {
        let events = {
            let mut state = self.state.lock();
            if state.generation != generation || !state.awaiting_tokens {
                return;
            }
            match state.call.clone() {
                CallState::Connecting { peer_id } => {
                    state.send(ClientMessage::CallEnd {
                        participant_id: peer_id,
                    });
                }
                CallState::JoiningRoom { .. } => {}
                _ => return,
            }
            vec![
                state.transition(CallState::Idle),
                EngineEvent::CallFailed {
                    failure: CallFailure::Media {
                        message: "the call didn't start in time".into(),
                    },
                },
            ]
        };
        self.emit(events);
    }

    fn after(
        self: &Arc<Self>,
        delay: Duration,
        then: impl FnOnce(&Inner) + Send + 'static,
    ) -> JoinHandle<()> {
        let engine = Arc::downgrade(self);
        self.runtime.spawn(async move {
            tokio::time::sleep(delay).await;
            if let Some(engine) = engine.upgrade() {
                then(&engine);
            }
        })
    }

    fn leave(&self, active: Option<ActiveCall>) {
        if let Some(active) = active {
            self.runtime.spawn(active.leave());
        }
    }
}

/// Lets go of a pixel buffer the app handed over that has nowhere to go.
#[cfg(any(target_os = "ios", target_os = "macos"))]
fn release_pixel_buffer(pixel_buffer: *mut std::ffi::c_void) {
    #[link(name = "CoreVideo", kind = "framework")]
    extern "C" {
        fn CVPixelBufferRelease(pixel_buffer: *mut std::ffi::c_void);
    }
    if !pixel_buffer.is_null() {
        // Safety: the app retained it for us.
        unsafe { CVPixelBufferRelease(pixel_buffer) }
    }
}

#[cfg(not(any(target_os = "ios", target_os = "macos")))]
fn release_pixel_buffer(_pixel_buffer: *mut std::ffi::c_void) {}

/// An id for a request to join, unique enough among one user's requests.
fn new_request_id(generation: u64) -> String {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or_default();
    format!("{nanos:x}-{generation:x}")
}

/// The engine against fake servers: one that breaks off the TLS handshake,
/// one that never answers, and one that goes quiet mid-call. Timings are
/// shortened under `cfg(test)` (see `signaling.rs`).
#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::mpsc as std_mpsc;

    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message;

    struct Recorder(Mutex<std_mpsc::Sender<EngineEvent>>);

    impl EngineListener for Recorder {
        fn on_event(&self, event: EngineEvent) {
            let _ = self.0.lock().send(event);
        }
    }

    fn signed_in_engine(server: &str) -> (Arc<HoppEngine>, std_mpsc::Receiver<EngineEvent>) {
        let (tx, rx) = std_mpsc::channel();
        let engine = HoppEngine::new(server.into(), Arc::new(Recorder(Mutex::new(tx)))).unwrap();
        engine.set_token(Some("token".into()));
        (engine, rx)
    }

    /// The first event `matches` accepts, within `within`.
    fn wait_for(
        rx: &std_mpsc::Receiver<EngineEvent>,
        within: Duration,
        matches: impl Fn(&EngineEvent) -> bool,
    ) -> EngineEvent {
        let deadline = std::time::Instant::now() + within;
        loop {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            match rx.recv_timeout(left) {
                Ok(event) if matches(&event) => return event,
                Ok(_) => {}
                Err(_) => panic!("no matching event within {within:?}"),
            }
        }
    }

    fn offline(event: &EngineEvent) -> bool {
        matches!(
            event,
            EngineEvent::ConnectionChanged {
                state: ConnectionState::Offline { .. }
            }
        )
    }

    fn not_connected(event: &EngineEvent) -> bool {
        matches!(
            event,
            EngineEvent::CallFailed {
                failure: CallFailure::NotConnected
            }
        )
    }

    #[test]
    fn takes_a_push_token_while_signed_in() {
        let (engine, _rx) = signed_in_engine("127.0.0.1:9");
        let (done, finished) = std_mpsc::channel();
        std::thread::spawn(move || {
            engine.set_push_token(Some("ab".repeat(32)), false);
            let _ = done.send(());
        });
        finished
            .recv_timeout(Duration::from_secs(2))
            .expect("set_push_token hung");
    }

    #[test]
    fn says_whether_the_server_can_wake_the_phone() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for mut stream in listener.incoming().flatten() {
                let mut request = [0u8; 2048];
                let n = stream.read(&mut request).unwrap_or(0);
                let request = String::from_utf8_lossy(&request[..n]);
                // A server without an APNs key.
                let reply = if request.starts_with("PUT /api/auth/push-token") {
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 17\r\nconnection: close\r\n\r\n{\"enabled\":false}"
                } else {
                    "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
                };
                let _ = stream.write_all(reply.as_bytes());
            }
        });

        let (engine, rx) = signed_in_engine(&format!("http://127.0.0.1:{port}"));
        assert_eq!(engine.push_state(), PushState::NotRegistered);
        engine.set_push_token(Some("ab".repeat(32)), false);
        wait_for(&rx, Duration::from_secs(2), |e| {
            matches!(
                e,
                EngineEvent::PushStateChanged {
                    state: PushState::Unsupported
                }
            )
        });
        assert_eq!(engine.push_state(), PushState::Unsupported);

        // iOS took the token back.
        engine.set_push_token(None, false);
        assert_eq!(engine.push_state(), PushState::NotRegistered);
    }

    #[test]
    fn ringing_stops_when_another_device_takes_the_call() {
        let (tx, rx) = std_mpsc::channel();
        let engine =
            HoppEngine::new("127.0.0.1:9".into(), Arc::new(Recorder(Mutex::new(tx)))).unwrap();
        let incoming = CallState::Incoming {
            caller_id: "usr_1".into(),
        };
        engine.inner.on_server_message(ServerMessage::IncomingCall {
            caller_id: "usr_1".into(),
        });
        assert_eq!(engine.call_state(), incoming);

        // Someone else's call, handled elsewhere: still ringing.
        engine
            .inner
            .on_server_message(ServerMessage::IncomingCallHandled {
                caller_id: "usr_9".into(),
                missed: false,
            });
        assert_eq!(engine.call_state(), incoming);

        engine
            .inner
            .on_server_message(ServerMessage::IncomingCallHandled {
                caller_id: "usr_1".into(),
                missed: false,
            });
        assert_eq!(engine.call_state(), CallState::Idle);
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(e, EngineEvent::CallEnded)
        });
        // Taken elsewhere: not missed.
        assert!(rx
            .try_iter()
            .all(|e| !matches!(e, EngineEvent::CallMissed { .. })));

        // They hang up while it rings: missed.
        engine.inner.on_server_message(ServerMessage::IncomingCall {
            caller_id: "usr_1".into(),
        });
        engine.inner.on_server_message(ServerMessage::CallEnd {
            participant_id: "usr_1".into(),
        });
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::CallMissed { caller_id } if caller_id == "usr_1"),
        );

        // A call while we're in another: missed, and we stay in ours.
        engine.inner.state.lock().transition(CallState::Active {
            peer_id: "usr_2".into(),
            muted: false,
        });
        engine.inner.on_server_message(ServerMessage::IncomingCall {
            caller_id: "usr_3".into(),
        });
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::CallMissed { caller_id } if caller_id == "usr_3"),
        );
        assert!(matches!(engine.call_state(), CallState::Active { .. }));
    }

    #[test]
    fn reads_missed_calls_as_the_server_sends_them() {
        let calls: Vec<MissedCall> =
            serde_json::from_str(r#"[{"caller_id":"usr_1","at":1764930000,"count":2}]"#).unwrap();
        assert_eq!(
            calls,
            vec![MissedCall {
                caller_id: "usr_1".into(),
                at: 1764930000,
                count: 2
            }]
        );
    }

    #[test]
    fn a_call_another_device_gave_up_on_is_missed_here_too() {
        let (tx, rx) = std_mpsc::channel();
        let engine =
            HoppEngine::new("127.0.0.1:9".into(), Arc::new(Recorder(Mutex::new(tx)))).unwrap();
        engine.inner.on_server_message(ServerMessage::IncomingCall {
            caller_id: "usr_1".into(),
        });
        engine
            .inner
            .on_server_message(ServerMessage::IncomingCallHandled {
                caller_id: "usr_1".into(),
                missed: true,
            });
        assert_eq!(engine.call_state(), CallState::Idle);
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::CallMissed { caller_id } if caller_id == "usr_1"),
        );

        engine
            .inner
            .on_server_message(ServerMessage::MissedCallsChanged);
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(e, EngineEvent::MissedCallsChanged)
        });
    }

    #[test]
    fn with_external_media_the_app_joins_and_reports_back() {
        let (tx, rx) = std_mpsc::channel();
        let engine = HoppEngine::with_external_media(
            "127.0.0.1:9".into(),
            Arc::new(Recorder(Mutex::new(tx))),
        )
        .unwrap();
        let connecting = |engine: &HoppEngine| {
            let mut state = engine.inner.state.lock();
            state.transition(CallState::Connecting {
                peer_id: "usr_2".into(),
            });
            state.media_pending = true;
            state.generation
        };

        // Asked to join, then joined (muted): talking.
        let generation = connecting(&engine);
        let tokens = || Tokens {
            audio: "a".into(),
            video: "v".into(),
        };
        engine
            .inner
            .hand_call_to_app(generation, "wss://lk.example.com".into(), tokens());
        let join = wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(e, EngineEvent::JoinCall { .. })
        });
        assert!(matches!(
            join,
            EngineEvent::JoinCall { ref audio_token, ref video_token, .. }
                if audio_token == "a" && video_token == "v"
        ));
        engine.media_joined(true);
        assert_eq!(
            engine.call_state(),
            CallState::Active {
                peer_id: "usr_2".into(),
                muted: true
            }
        );
        // A late or second report changes nothing.
        engine.media_joined(false);
        engine.media_failed("late".into());
        assert!(matches!(
            engine.call_state(),
            CallState::Active { muted: true, .. }
        ));

        // Hung up in hopp_core: the call ends.
        engine.media_ended();
        assert_eq!(engine.call_state(), CallState::Idle);
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(e, EngineEvent::CallEnded)
        });

        // A call that ended while joining isn't asked to join any more.
        let generation = connecting(&engine);
        engine.hang_up();
        engine
            .inner
            .hand_call_to_app(generation, "wss://lk".into(), tokens());
        assert!(rx
            .try_iter()
            .all(|e| !matches!(e, EngineEvent::JoinCall { .. })));

        // Joining fails: the call ends with the reason.
        connecting(&engine);
        engine.media_failed("no microphone".into());
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(
                e,
                EngineEvent::CallFailed {
                    failure: CallFailure::Media { .. }
                }
            )
        });
        assert_eq!(engine.call_state(), CallState::Idle);

        // Taken over by another device: no hang-up, and the app hears of it.
        connecting(&engine);
        engine.media_joined(false);
        engine.media_moved_elsewhere();
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(e, EngineEvent::CallMovedElsewhere)
        });
        assert_eq!(engine.call_state(), CallState::Idle);
    }

    #[test]
    fn asking_to_join_ends_with_the_answer() {
        let (tx, rx) = std_mpsc::channel();
        let engine =
            HoppEngine::new("127.0.0.1:9".into(), Arc::new(Recorder(Mutex::new(tx)))).unwrap();
        let asking = |engine: &HoppEngine, request_id: &str| {
            let mut state = engine.inner.state.lock();
            state.transition(CallState::Asking {
                teammate_id: "usr_2".into(),
            });
            state.join_request = Some(request_id.into());
        };
        let reject = |request_id: &str, reason: Option<&str>| ServerMessage::JoinRequestReject {
            request_id: request_id.into(),
            reason: reason.map(Into::into),
        };

        // A no to another request changes nothing; to ours, it ends the asking.
        asking(&engine, "r1");
        engine.inner.on_server_message(reject("r0", None));
        assert!(matches!(engine.call_state(), CallState::Asking { .. }));
        engine
            .inner
            .on_server_message(reject("r1", Some("not-in-call")));
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(
                e,
                EngineEvent::CallFailed {
                    failure: CallFailure::NotInCall
                }
            )
        });
        assert_eq!(engine.call_state(), CallState::Idle);

        // Hanging up stops asking.
        asking(&engine, "r2");
        engine.hang_up();
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(e, EngineEvent::CallEnded)
        });
        assert_eq!(engine.call_state(), CallState::Idle);

        // Let in: we join through whoever answered. Joining fails here (no
        // server), so the call ends with the reason.
        asking(&engine, "r3");
        engine
            .inner
            .on_server_message(ServerMessage::JoinRequestAccept {
                request_id: "r3".into(),
                answerer_id: "usr_4".into(),
            });
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::CallStateChanged { state: CallState::Connecting { peer_id } } if peer_id == "usr_4"),
        );
        wait_for(&rx, Duration::from_secs(5), |e| {
            matches!(
                e,
                EngineEvent::CallFailed {
                    failure: CallFailure::Media { .. }
                }
            )
        });
        assert_eq!(engine.call_state(), CallState::Idle);

        // Requests to join our call reach only the device that's in it.
        let incoming = || ServerMessage::IncomingJoinRequest {
            requester_id: "usr_5".into(),
            request_id: "r9".into(),
        };
        engine.inner.on_server_message(incoming());
        assert!(rx
            .try_iter()
            .all(|e| !matches!(e, EngineEvent::JoinRequested { .. })));
        engine.inner.state.lock().transition(CallState::Active {
            peer_id: "usr_2".into(),
            muted: false,
        });
        engine.inner.on_server_message(incoming());
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::JoinRequested { requester_id, request_id } if requester_id == "usr_5" && request_id == "r9"),
        );
    }

    fn assert_call_refused(engine: &HoppEngine, rx: &std_mpsc::Receiver<EngineEvent>) {
        engine.call("usr_2".into());
        wait_for(rx, Duration::from_millis(100), not_connected);
        assert_eq!(engine.call_state(), CallState::Idle);
    }

    #[test]
    fn a_broken_tls_handshake_is_offline_and_calls_are_refused() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for mut stream in listener.incoming().flatten() {
                let mut hello = [0u8; 512];
                let _ = stream.read(&mut hello);
                // A fatal "internal error" alert, as the broken proxy sent.
                let _ = stream.write_all(&[0x15, 0x03, 0x01, 0x00, 0x02, 0x02, 0x50]);
            }
        });

        let (engine, rx) = signed_in_engine(&format!("https://127.0.0.1:{port}"));
        let event = wait_for(&rx, Duration::from_secs(2), offline);
        let EngineEvent::ConnectionChanged {
            state: ConnectionState::Offline { reason },
        } = event
        else {
            unreachable!()
        };
        assert!(reason.contains("secure connection"), "{reason}");
        assert_call_refused(&engine, &rx);
    }

    #[test]
    fn a_server_that_never_answers_is_offline_soon() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            // Takes connections and holds them without a word.
            let held: Vec<_> = listener.incoming().flatten().collect();
            drop(held);
        });

        let (engine, rx) = signed_in_engine(&format!("https://127.0.0.1:{port}"));
        assert_eq!(engine.connection_state(), ConnectionState::Connecting);
        wait_for(&rx, Duration::from_secs(2), offline);
        assert_call_refused(&engine, &rx);
    }

    /// A WebSocket server like the backend: answers pings until told to go
    /// quiet, and hands every message it gets to the test.
    fn fake_backend(
        listener: std::net::TcpListener,
        quiet: Arc<AtomicBool>,
        received: std_mpsc::Sender<String>,
        to_client: tokio::sync::broadcast::Sender<String>,
    ) {
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Runtime::new().unwrap();
            runtime.block_on(async move {
                listener.set_nonblocking(true).unwrap();
                let listener = tokio::net::TcpListener::from_std(listener).unwrap();
                while let Ok((stream, _)) = listener.accept().await {
                    let quiet = quiet.clone();
                    let received = received.clone();
                    let mut to_client = to_client.subscribe();
                    tokio::spawn(async move {
                        let ws = tokio_tungstenite::accept_async(stream).await.unwrap();
                        let (mut write, mut read) = ws.split();
                        loop {
                            tokio::select! {
                                message = read.next() => {
                                    let Some(Ok(Message::Text(text))) = message else { return };
                                    let text = text.to_string();
                                    let ping = text.contains(r#""type":"ping""#);
                                    let _ = received.send(text);
                                    if ping && !quiet.load(Ordering::SeqCst) {
                                        let pong = r#"{"type":"pong","payload":{"message":"pong"}}"#;
                                        let _ = write.send(Message::Text(pong.into())).await;
                                    }
                                }
                                Ok(text) = to_client.recv() => {
                                    let _ = write.send(Message::Text(text.into())).await;
                                }
                            }
                        }
                    });
                }
            });
        });
    }

    #[test]
    fn nothing_sent_offline_arrives_later_and_a_quiet_server_drops_the_call() {
        let port = {
            let probe = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            probe.local_addr().unwrap().port()
        };
        let (engine, rx) = signed_in_engine(&format!("http://127.0.0.1:{port}"));

        // Nobody listening yet: offline, and calling fails on the spot.
        wait_for(&rx, Duration::from_secs(2), offline);
        assert_call_refused(&engine, &rx);

        let quiet = Arc::new(AtomicBool::new(false));
        let (received_tx, received) = std_mpsc::channel();
        let (to_client, _) = tokio::sync::broadcast::channel(8);
        let listener = std::net::TcpListener::bind(("127.0.0.1", port)).unwrap();
        fake_backend(listener, quiet.clone(), received_tx, to_client.clone());

        wait_for(&rx, Duration::from_secs(2), |e| {
            matches!(
                e,
                EngineEvent::ConnectionChanged {
                    state: ConnectionState::Connected
                }
            )
        });
        std::thread::sleep(Duration::from_millis(500));
        let early: Vec<String> = received.try_iter().collect();
        assert!(!early.is_empty(), "no pings");
        assert!(
            early.iter().all(|m| m.contains(r#""type":"ping""#)),
            "a message from while offline came through: {early:?}"
        );

        // Connected: the call goes out, and rings once the server says so.
        engine.call("usr_2".into());
        let request = received
            .recv_timeout(Duration::from_secs(1))
            .into_iter()
            .chain(received.try_iter())
            .find(|m| m.contains("call_request"));
        assert!(request.is_some_and(|m| m.contains("usr_2")));
        assert_eq!(
            engine.call_state(),
            CallState::Outgoing {
                teammate_id: "usr_2".into(),
                ringing: false
            }
        );
        to_client
            .send(r#"{"type":"call_ringing","payload":{"callee_id":"usr_2"}}"#.into())
            .unwrap();
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(
                e,
                EngineEvent::CallStateChanged {
                    state: CallState::Outgoing { ringing: true, .. }
                }
            )
        });

        // The server stops answering: the connection is given up within the
        // silence limit, and the ringing call with it.
        quiet.store(true, Ordering::SeqCst);
        wait_for(&rx, Duration::from_secs(2), |e| {
            matches!(
                e,
                EngineEvent::ConnectionChanged {
                    state: ConnectionState::Reconnecting { .. }
                }
            )
        });
        wait_for(&rx, Duration::from_millis(100), not_connected);
        assert_eq!(engine.call_state(), CallState::Idle);
    }

    /// The next message the server gets of `kind`, within a second.
    fn next_sent(received: &std_mpsc::Receiver<String>, kind: &str) -> serde_json::Value {
        let deadline = std::time::Instant::now() + Duration::from_secs(1);
        loop {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            let text = received
                .recv_timeout(left)
                .unwrap_or_else(|_| panic!("no {kind} sent"));
            let message: serde_json::Value = serde_json::from_str(&text).unwrap();
            if message["type"] == kind {
                return message["payload"].clone();
            }
        }
    }

    #[test]
    fn invites_go_out_with_the_call_and_come_in_when_free() {
        let port = {
            let probe = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            probe.local_addr().unwrap().port()
        };
        let (received_tx, received) = std_mpsc::channel();
        let (to_client, _) = tokio::sync::broadcast::channel(8);
        let listener = std::net::TcpListener::bind(("127.0.0.1", port)).unwrap();
        fake_backend(
            listener,
            Arc::new(AtomicBool::new(false)),
            received_tx,
            to_client.clone(),
        );
        let (engine, rx) = signed_in_engine(&format!("http://127.0.0.1:{port}"));
        wait_for(&rx, Duration::from_secs(2), |e| {
            matches!(
                e,
                EngineEvent::ConnectionChanged {
                    state: ConnectionState::Connected
                }
            )
        });
        let server_says = |text: String| to_client.send(text).unwrap();
        let in_room = |engine: &HoppEngine| {
            engine.inner.state.lock().transition(CallState::InRoom {
                room_id: "room_1".into(),
                room_name: "Daily".into(),
                muted: false,
            });
        };

        // Not in a call: nothing to invite into.
        engine.invite("usr_2".into());
        std::thread::sleep(Duration::from_millis(100));
        assert!(received.try_iter().all(|m| !m.contains("invite_request")));

        // In a room: the invite goes out, and ends with their answer.
        in_room(&engine);
        engine.invite("usr_2".into());
        let request = next_sent(&received, "invite_request");
        assert_eq!(request["invitee_id"], "usr_2");
        let invite_id = request["invite_id"].as_str().unwrap().to_owned();
        server_says(format!(
            r#"{{"type":"invite_reject","payload":{{"inviter_id":"usr_me","invitee_id":"usr_2","invite_id":"{invite_id}","reject_reason":"in-call"}}}}"#
        ));
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::OutgoingInviteEnded { invitee_id, outcome: InviteOutcome::Busy } if invitee_id == "usr_2"),
        );

        // Leaving the call takes back the invites that are still ringing.
        engine.invite("usr_3".into());
        let invite_id = next_sent(&received, "invite_request")["invite_id"].clone();
        engine.hang_up();
        let cancel = next_sent(&received, "invite_cancel");
        assert_eq!(cancel["invitee_id"], "usr_3");
        assert_eq!(cancel["invite_id"], invite_id);
        assert_eq!(engine.call_state(), CallState::Idle);

        // Invites to us: shown while free, gone when taken back.
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        let incoming = |id: &str, at: u64| {
            format!(
                r#"{{"type":"incoming_invite","payload":{{"inviter_id":"usr_4","invite_id":"{id}","initiated_at":{at}}}}}"#
            )
        };
        server_says(incoming("i1", now));
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::InviteReceived { inviter_id, invite_id } if inviter_id == "usr_4" && invite_id == "i1"),
        );
        server_says(
            r#"{"type":"invite_cancel","payload":{"inviter_id":"usr_4","invite_id":"i1"}}"#.into(),
        );
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::InviteEnded { invite_id } if invite_id == "i1"),
        );

        // One that waited out its minute is ignored; a no goes back.
        server_says(incoming("i0", now - 120));
        server_says(incoming("i2", now));
        let event = wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(e, EngineEvent::InviteReceived { .. })
        });
        assert!(
            matches!(event, EngineEvent::InviteReceived { ref invite_id, .. } if invite_id == "i2")
        );
        engine.answer_invite("usr_4".into(), "i2".into(), false);
        let reject = next_sent(&received, "invite_reject");
        assert_eq!(reject["invite_id"], "i2");
        assert_eq!(reject["reject_reason"], "rejected");

        // In a call: declined on the spot, as busy.
        in_room(&engine);
        server_says(incoming("i3", now));
        let reject = next_sent(&received, "invite_reject");
        assert_eq!(reject["invite_id"], "i3");
        assert_eq!(reject["reject_reason"], "in-call");
        engine.hang_up();

        // Accepted: we say so and join through the inviter. This server
        // hands out no tokens, so joining fails and the call ends.
        server_says(incoming("i4", now));
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::InviteReceived { invite_id, .. } if invite_id == "i4"),
        );
        engine.answer_invite("usr_4".into(), "i4".into(), true);
        assert_eq!(next_sent(&received, "invite_accept")["invite_id"], "i4");
        wait_for(
            &rx,
            Duration::from_secs(1),
            |e| matches!(e, EngineEvent::CallStateChanged { state: CallState::Connecting { peer_id } } if peer_id == "usr_4"),
        );
        wait_for(&rx, Duration::from_secs(5), |e| {
            matches!(
                e,
                EngineEvent::CallFailed {
                    failure: CallFailure::Media { .. }
                }
            )
        });
        assert_eq!(engine.call_state(), CallState::Idle);
    }

    #[test]
    fn rooms_are_joined_and_left_without_a_peer() {
        let (tx, rx) = std_mpsc::channel();
        let engine = HoppEngine::with_external_media(
            "127.0.0.1:9".into(),
            Arc::new(Recorder(Mutex::new(tx))),
        )
        .unwrap();

        // Tokens over HTTP that name a room put the call in it.
        let generation = {
            let mut state = engine.inner.state.lock();
            state.transition(CallState::Connecting {
                peer_id: "usr_2".into(),
            });
            state.awaiting_tokens = true;
            state.generation
        };
        engine.inner.joined_over_http(
            generation,
            Target::Peer("usr_2".into()),
            api::CallTokens {
                audio_token: "a".into(),
                video_token: "v".into(),
                participant: String::new(),
                room: Some(api::RoomInfo {
                    id: "room_1".into(),
                    name: "Daily".into(),
                }),
            },
        );
        let joining = CallState::JoiningRoom {
            room_id: "room_1".into(),
            room_name: "Daily".into(),
        };
        assert_eq!(engine.call_state(), joining);

        // The app joined it, muted; unmuting and leaving stay in the room.
        engine.media_joined(true);
        let in_room = |muted| CallState::InRoom {
            room_id: "room_1".into(),
            room_name: "Daily".into(),
            muted,
        };
        assert_eq!(engine.call_state(), in_room(true));
        engine.set_muted(false);
        assert_eq!(engine.call_state(), in_room(false));
        engine.media_ended();
        assert_eq!(engine.call_state(), CallState::Idle);
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(e, EngineEvent::CallEnded)
        });

        // A room the trial doesn't cover any more.
        let generation = {
            let mut state = engine.inner.state.lock();
            state.transition(joining);
            state.awaiting_tokens = true;
            state.generation
        };
        engine
            .inner
            .http_join_failed(generation, EngineError::Server { status: 402 }, "joining");
        wait_for(&rx, Duration::from_secs(1), |e| {
            matches!(
                e,
                EngineEvent::CallFailed {
                    failure: CallFailure::TrialEnded
                }
            )
        });

        // Without a server, joining fails with the reason.
        engine.join_room("room_2".into(), "Standup".into());
        assert!(matches!(
            engine.call_state(),
            CallState::JoiningRoom { ref room_id, .. } if room_id == "room_2"
        ));
        wait_for(&rx, Duration::from_secs(5), |e| {
            matches!(
                e,
                EngineEvent::CallFailed {
                    failure: CallFailure::Media { .. }
                }
            )
        });
        assert_eq!(engine.call_state(), CallState::Idle);
    }
}
