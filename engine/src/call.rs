//! A call's media: the LiveKit room, the microphone track and the speakers,
//! the camera, and the others' cameras and screen shares.
//!
//! The phone joins with the call's audio token only, so it shows up in the
//! room like the desktop app's audio participant (`room:<id>:<user>:audio`)
//! and the other side's transcription picks it up as a remote speaker. Its
//! camera goes out on that participant too, as the desktop app's does, so
//! the desktop app's camera window shows it.
//! Microphone and speakers go through WebRTC's own audio device module
//! (`PlatformAudio`): on iOS the voice-processing unit, which cancels echo
//! and follows the audio session's routing (earpiece, speaker, Bluetooth).
//! Video goes as the system's pixel buffers (`CVPixelBuffer`), which
//! VideoToolbox encodes and decodes.

use std::collections::{BTreeSet, HashMap};
use std::ffi::c_void;
use std::sync::Arc;
use std::time::Duration;

use futures_util::StreamExt;
use livekit::options::{TrackPublishOptions, VideoCodec, VideoEncoding};
use livekit::prelude::*;
use livekit::track::VideoQuality;
use livekit::webrtc::prelude::{RtcVideoSource, VideoResolution};
use livekit::webrtc::video_frame::native::NativeBuffer;
use livekit::webrtc::video_frame::{VideoFrame, VideoRotation};
use livekit::webrtc::video_source::native::NativeVideoSource;
use livekit::webrtc::video_stream::native::NativeVideoStream;
use livekit::{DisconnectReason, PlatformAudio};
use parking_lot::Mutex;
use tokio::task::JoinHandle;

use crate::{RemoteVideo, VideoKind};

/// What the room tells the engine while the call runs.
pub(crate) enum CallEvent {
    /// The names of the others in the call.
    Participants(Vec<String>),
    /// The others' cameras that are on, and their screen shares.
    Videos(Vec<RemoteVideo>),
    /// The room is gone: the network dropped for good, or the server closed it.
    Disconnected,
    /// We joined from another device (the same identity): the call goes on there.
    MovedElsewhere,
    /// A teammate removed us.
    Removed,
}

/// Hands a remote track's frame to the app: the track's id and a
/// `CVPixelBufferRef`, valid while the call lasts.
pub(crate) type FrameSink = Arc<dyn Fn(&str, *mut c_void) + Send + Sync>;

pub(crate) struct ActiveCall {
    room: Arc<Room>,
    microphone: LocalAudioTrack,
    camera: CallCamera,
    events: JoinHandle<()>,
    /// Holds the microphone and speakers; released when the call is.
    _audio: PlatformAudio,
}

/// Our camera in the call: on (published) or off.
#[derive(Clone)]
pub(crate) struct CallCamera {
    room: Arc<Room>,
    on: Arc<Mutex<Option<(NativeVideoSource, TrackSid)>>>,
}

const MICROPHONE_TRACK_NAME: &str = "microphone";
/// As the desktop app's, which its camera window looks for.
const CAMERA_TRACK_NAME: &str = "camera";
const CAMERA_MAX_BITRATE: u64 = 1_700_000;
const CAMERA_MAX_FRAMERATE: f64 = 30.0;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);

impl ActiveCall {
    pub(crate) async fn connect(
        url: &str,
        token: &str,
        on_event: impl Fn(CallEvent) + Send + Sync + 'static,
        on_frame: FrameSink,
    ) -> Result<Self, String> {
        // Before connecting, so remote audio plays from the first packet.
        let audio = PlatformAudio::new().map_err(|e| format!("audio: {e}"))?;

        let mut options = RoomOptions::default();
        // Audio and cameras; a screen share only while the app shows it.
        options.auto_subscribe = false;
        let (room, mut events) =
            tokio::time::timeout(CONNECT_TIMEOUT, Room::connect(url, token, options))
                .await
                .map_err(|_| "connecting to the call timed out".to_string())?
                .map_err(|e| format!("connecting to the call: {e}"))?;
        let room = Arc::new(room);
        log::info!("call: connected to room {}", room.name());

        for participant in room.remote_participants().values() {
            for publication in participant.track_publications().values() {
                subscribe(publication);
            }
        }

        let microphone =
            LocalAudioTrack::create_audio_track(MICROPHONE_TRACK_NAME, audio.rtc_source());
        let options = TrackPublishOptions {
            source: TrackSource::Microphone,
            dtx: true,
            ..Default::default()
        };
        if let Err(e) = room
            .local_participant()
            .publish_track(LocalTrack::Audio(microphone.clone()), options)
            .await
        {
            let _ = room.close().await;
            return Err(format!("publishing the microphone: {e}"));
        }

        on_event(CallEvent::Participants(participant_names(&room)));
        on_event(CallEvent::Videos(videos(&room)));

        let events_room = room.clone();
        let events = tokio::spawn(async move {
            // The remote video tracks we get frames of, by track id.
            let mut streams: HashMap<String, JoinHandle<()>> = HashMap::new();
            while let Some(event) = events.recv().await {
                match event {
                    RoomEvent::TrackPublished { publication, .. } => {
                        subscribe(&publication);
                        on_event(CallEvent::Videos(videos(&events_room)));
                    }
                    RoomEvent::TrackUnpublished { .. }
                    | RoomEvent::TrackMuted { .. }
                    | RoomEvent::TrackUnmuted { .. } => {
                        on_event(CallEvent::Videos(videos(&events_room)));
                    }
                    RoomEvent::TrackSubscribed {
                        track: RemoteTrack::Video(track),
                        ..
                    } => {
                        let id = track.sid().to_string();
                        let stream = tokio::spawn(forward_frames(track, on_frame.clone()));
                        if let Some(old) = streams.insert(id, stream) {
                            old.abort();
                        }
                    }
                    RoomEvent::TrackUnsubscribed {
                        track: RemoteTrack::Video(track),
                        ..
                    } => {
                        if let Some(stream) = streams.remove(track.sid().as_str()) {
                            stream.abort();
                        }
                    }
                    RoomEvent::ParticipantConnected(_) | RoomEvent::ParticipantDisconnected(_) => {
                        on_event(CallEvent::Participants(participant_names(&events_room)));
                        on_event(CallEvent::Videos(videos(&events_room)));
                    }
                    RoomEvent::Disconnected { reason } => {
                        log::info!("call: room disconnected: {reason:?}");
                        on_event(match reason {
                            DisconnectReason::DuplicateIdentity => CallEvent::MovedElsewhere,
                            DisconnectReason::ParticipantRemoved => CallEvent::Removed,
                            _ => CallEvent::Disconnected,
                        });
                        break;
                    }
                    _ => {}
                }
            }
            for stream in streams.into_values() {
                stream.abort();
            }
        });

        Ok(Self {
            camera: CallCamera {
                room: room.clone(),
                on: Default::default(),
            },
            room,
            microphone,
            events,
            _audio: audio,
        })
    }

    pub(crate) fn camera(&self) -> CallCamera {
        self.camera.clone()
    }

    /// Shows a screen share (its frames come), or stops.
    pub(crate) fn watch(&self, track_id: &str, watch: bool) {
        for participant in self.room.remote_participants().values() {
            for (sid, publication) in participant.track_publications() {
                if sid.as_str() == track_id && publication.source() == TrackSource::Screenshare {
                    publication.set_subscribed(watch);
                }
            }
        }
    }

    pub(crate) fn set_muted(&self, muted: bool) {
        if muted {
            self.microphone.mute();
        } else {
            self.microphone.unmute();
        }
    }

    pub(crate) async fn leave(self) {
        self.events.abort();
        self.camera.on.lock().take();
        if let Err(e) = self.room.close().await {
            log::warn!("call: closing the room: {e}");
        }
        log::info!("call: left room {}", self.room.name());
    }
}

impl CallCamera {
    /// Turns the camera on (publishes it) or off.
    pub(crate) async fn set(&self, on: bool) -> Result<(), String> {
        if on == self.on.lock().is_some() {
            return Ok(());
        }
        let local = self.room.local_participant();
        if !on {
            let Some((_, sid)) = self.on.lock().take() else {
                return Ok(());
            };
            local
                .unpublish_track(&sid)
                .await
                .map_err(|e| format!("turning the camera off: {e}"))?;
            return Ok(());
        }
        // Portrait, as the app sends it: the desktop app doesn't turn frames.
        let source = NativeVideoSource::new(
            VideoResolution {
                width: 720,
                height: 1280,
            },
            false,
        );
        let track = LocalVideoTrack::create_video_track(
            CAMERA_TRACK_NAME,
            RtcVideoSource::Native(source.clone()),
        );
        let options = TrackPublishOptions {
            source: TrackSource::Camera,
            video_codec: VideoCodec::H264,
            simulcast: true,
            video_encoding: Some(VideoEncoding {
                max_bitrate: CAMERA_MAX_BITRATE,
                max_framerate: CAMERA_MAX_FRAMERATE,
            }),
            ..Default::default()
        };
        let publication = local
            .publish_track(LocalTrack::Video(track), options)
            .await
            .map_err(|e| format!("turning the camera on: {e}"))?;
        *self.on.lock() = Some((source, publication.sid()));
        Ok(())
    }

    /// A frame from the camera: a retained `CVPixelBufferRef`, which this
    /// takes over (and releases).
    ///
    /// # Safety
    /// `pixel_buffer` is a `CVPixelBufferRef` with a reference of the caller's.
    pub(crate) unsafe fn frame(&self, pixel_buffer: *mut c_void, timestamp_us: i64) {
        // Wrapped at once, so a frame while the camera is off is released too.
        let buffer = NativeBuffer::from_cv_pixel_buffer(pixel_buffer);
        let Some(source) = self.on.lock().as_ref().map(|(source, _)| source.clone()) else {
            return;
        };
        source.capture_frame(&VideoFrame {
            rotation: VideoRotation::VideoRotation0,
            timestamp_us,
            frame_metadata: None,
            buffer,
        });
    }
}

/// Audio and cameras at once (cameras at their smallest: the app shows them
/// small); screen shares when the app asks (`watch`).
fn subscribe(publication: &RemoteTrackPublication) {
    match publication.source() {
        TrackSource::Screenshare => {}
        TrackSource::Camera => {
            publication.set_subscribed(true);
            publication.set_video_quality(VideoQuality::Low);
        }
        _ if publication.kind() == TrackKind::Audio => publication.set_subscribed(true),
        _ => {}
    }
}

/// Hands a remote video track's frames to the app, as long as it lasts.
async fn forward_frames(track: RemoteVideoTrack, on_frame: FrameSink) {
    let id = track.sid().to_string();
    let mut frames = NativeVideoStream::new(track.rtc_track());
    let mut warned = false;
    while let Some(frame) = frames.next().await {
        let pixel_buffer = frame
            .buffer
            .as_native()
            .map(|native| native.get_cv_pixel_buffer())
            .unwrap_or(std::ptr::null_mut());
        if pixel_buffer.is_null() {
            // VideoToolbox decodes what Hopp sends (H.264) to pixel buffers.
            if !warned {
                log::warn!("call: track {id} sends frames that aren't pixel buffers");
                warned = true;
            }
            continue;
        }
        on_frame(&id, pixel_buffer);
    }
}

/// The others' cameras that are on, and their screen shares, by user.
fn videos(room: &Room) -> Vec<RemoteVideo> {
    let mut videos = Vec::new();
    for participant in room.remote_participants().values() {
        let Some(user_id) = participant
            .identity()
            .as_str()
            .split(':')
            .nth(2)
            .map(str::to_owned)
        else {
            continue;
        };
        for (sid, publication) in participant.track_publications() {
            let kind = match publication.source() {
                TrackSource::Camera => VideoKind::Camera,
                TrackSource::Screenshare => VideoKind::ScreenShare,
                _ => continue,
            };
            if publication.is_muted() {
                continue;
            }
            videos.push(RemoteVideo {
                track_id: sid.to_string(),
                user_id: user_id.clone(),
                kind,
            });
        }
    }
    videos.sort_by(|a, b| (&a.user_id, &a.track_id).cmp(&(&b.user_id, &b.track_id)));
    videos
}

/// Everyone else in the call, once each: the desktop app joins with an audio
/// and a video participant, both under the user's name.
fn participant_names(room: &Room) -> Vec<String> {
    room.remote_participants()
        .values()
        .filter(|p| p.identity().as_str().ends_with(":audio"))
        .map(|p| p.name())
        .filter(|name| !name.is_empty())
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect()
}
