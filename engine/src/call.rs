//! A call's audio: the LiveKit room, the microphone track and the speakers.
//!
//! The phone joins with the call's audio token only, so it shows up in the
//! room like the desktop app's audio participant (`room:<id>:<user>:audio`)
//! and the other side's transcription picks it up as a remote speaker.
//! Microphone and speakers go through WebRTC's own audio device module
//! (`PlatformAudio`): on iOS the voice-processing unit, which cancels echo
//! and follows the audio session's routing (earpiece, speaker, Bluetooth).

use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::Duration;

use livekit::options::TrackPublishOptions;
use livekit::prelude::*;
use livekit::PlatformAudio;
use tokio::task::JoinHandle;

/// What the room tells the engine while the call runs.
pub(crate) enum CallEvent {
    /// The names of the others in the call.
    Participants(Vec<String>),
    /// The room is gone: the network dropped for good, or the server closed it.
    Disconnected,
    /// We joined from another device (the same identity): the call goes on there.
    MovedElsewhere,
}

pub(crate) struct ActiveCall {
    room: Arc<Room>,
    microphone: LocalAudioTrack,
    events: JoinHandle<()>,
    /// Holds the microphone and speakers; released when the call is.
    _audio: PlatformAudio,
}

const MICROPHONE_TRACK_NAME: &str = "microphone";
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);

impl ActiveCall {
    pub(crate) async fn connect(
        url: &str,
        token: &str,
        on_event: impl Fn(CallEvent) + Send + Sync + 'static,
    ) -> Result<Self, String> {
        // Before connecting, so remote audio plays from the first packet.
        let audio = PlatformAudio::new().map_err(|e| format!("audio: {e}"))?;

        let mut options = RoomOptions::default();
        // Only audio: the other side's screen share and camera stay unsubscribed.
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
                subscribe_if_audio(publication);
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

        let events_room = room.clone();
        let events = tokio::spawn(async move {
            while let Some(event) = events.recv().await {
                match event {
                    RoomEvent::TrackPublished { publication, .. } => {
                        subscribe_if_audio(&publication)
                    }
                    RoomEvent::ParticipantConnected(_) | RoomEvent::ParticipantDisconnected(_) => {
                        on_event(CallEvent::Participants(participant_names(&events_room)));
                    }
                    RoomEvent::Disconnected { reason } => {
                        log::info!("call: room disconnected: {reason:?}");
                        on_event(if reason == livekit::DisconnectReason::DuplicateIdentity {
                            CallEvent::MovedElsewhere
                        } else {
                            CallEvent::Disconnected
                        });
                        break;
                    }
                    _ => {}
                }
            }
        });

        Ok(Self {
            room,
            microphone,
            events,
            _audio: audio,
        })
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
        if let Err(e) = self.room.close().await {
            log::warn!("call: closing the room: {e}");
        }
        log::info!("call: left room {}", self.room.name());
    }
}

fn subscribe_if_audio(publication: &RemoteTrackPublication) {
    if publication.kind() == TrackKind::Audio {
        publication.set_subscribed(true);
    }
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
