use std::sync::Arc;
use tokio::sync::mpsc;

use crate::livekit::audio::AudioTrackHandle;
use crate::livekit::video::VideoBufferManager;

pub struct ParticipantInfo {
    name: String,
    muted: bool,
    is_speaking: bool,
    is_screensharing: bool,
    camera_buffers: Arc<VideoBufferManager>,
    audio_handle: Option<AudioTrackHandle>,
    camera_stop_tx: Option<mpsc::UnboundedSender<()>>,
    /// LiveKit rates their connection poor or lost.
    poor_quality: bool,
    /// Their microphone is on, but nothing of it reaches us.
    audio_stalled: bool,
    /// Only for the local participant: LiveKit is reconnecting us.
    reconnecting: bool,
}

impl std::fmt::Debug for ParticipantInfo {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ParticipantInfo")
            .field("name", &self.name)
            .field("muted", &self.muted)
            .field("is_speaking", &self.is_speaking)
            .finish()
    }
}

impl ParticipantInfo {
    pub fn new(name: String, muted: bool, is_speaking: bool) -> Self {
        Self {
            name,
            muted,
            is_speaking,
            is_screensharing: false,
            camera_buffers: Arc::new(VideoBufferManager::default()),
            audio_handle: None,
            camera_stop_tx: None,
            poor_quality: false,
            audio_stalled: false,
            reconnecting: false,
        }
    }

    /// Creates a ParticipantInfo from a LiveKit remote participant.
    /// Extracts name, muted state (from audio tracks), and speaking state.
    pub fn from_remote_participant(participant: &livekit::participant::RemoteParticipant) -> Self {
        let name = participant.name();
        let is_speaking = participant.is_speaking();

        let mut muted = false;
        for (_, publication) in participant.track_publications() {
            if publication.kind() == livekit::track::TrackKind::Audio {
                muted = publication.is_muted();
                break;
            }
        }

        Self::new(name.clone(), muted, is_speaking)
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn muted(&self) -> bool {
        self.muted
    }

    pub fn is_speaking(&self) -> bool {
        self.is_speaking
    }

    pub fn set_muted(&mut self, muted: bool) {
        self.muted = muted;
    }

    pub fn set_is_speaking(&mut self, is_speaking: bool) {
        self.is_speaking = is_speaking;
    }

    pub fn is_screensharing(&self) -> bool {
        self.is_screensharing
    }

    pub fn set_is_screensharing(&mut self, is_screensharing: bool) {
        self.is_screensharing = is_screensharing;
    }

    /// The call with them suffers from the connection.
    pub fn bad_connection(&self) -> bool {
        self.poor_quality || self.audio_stalled || self.reconnecting
    }

    pub fn set_poor_quality(&mut self, poor_quality: bool) {
        self.poor_quality = poor_quality;
    }

    pub fn set_audio_stalled(&mut self, audio_stalled: bool) {
        self.audio_stalled = audio_stalled;
    }

    pub fn set_reconnecting(&mut self, reconnecting: bool) {
        self.reconnecting = reconnecting;
    }

    pub fn camera_buffers(&self) -> Arc<VideoBufferManager> {
        self.camera_buffers.clone()
    }

    /// Camera video is coming in: shared, or for the local user a private preview.
    pub fn camera_active(&self) -> bool {
        !self.camera_buffers.is_inactive()
    }

    /// Camera video others in the call can see: active and not a private preview.
    pub fn camera_shared(&self) -> bool {
        self.camera_active() && !self.camera_buffers.is_previewing()
    }

    pub fn set_audio_handle(&mut self, handle: AudioTrackHandle) {
        self.audio_handle = Some(handle);
    }

    pub fn set_camera_stop_tx(&mut self, tx: mpsc::UnboundedSender<()>) {
        self.camera_stop_tx = Some(tx);
    }

    pub fn stop_audio_stream(&mut self) {
        // Dropping the handle removes source from mixer and aborts task
        self.audio_handle.take();
    }

    pub fn stop_camera_stream(&mut self) {
        self.camera_buffers.set_inactive(true);
        if let Some(tx) = self.camera_stop_tx.take() {
            let _ = tx.send(());
        }
    }
}
