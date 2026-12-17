//! Builds without the `media` feature (the macOS app, whose calls run in
//! hopp_core): the engine never joins a call itself, so there is no call.

use std::ffi::c_void;
use std::sync::Arc;

/// What the room tells the engine while the call runs.
#[allow(dead_code)] // never made: there is no call
pub(crate) enum CallEvent {
    Participants(Vec<String>),
    Videos(Vec<crate::RemoteVideo>),
    Disconnected,
    MovedElsewhere,
    Removed,
}

pub(crate) type FrameSink = Arc<dyn Fn(&str, *mut c_void) + Send + Sync>;

/// Never made: without media the app joins calls (`external_media`).
pub(crate) enum ActiveCall {}

/// Never made, as the call.
#[derive(Clone)]
pub(crate) enum CallCamera {}

impl ActiveCall {
    pub(crate) async fn connect(
        _url: &str,
        _token: &str,
        _on_event: impl Fn(CallEvent) + Send + Sync + 'static,
        _on_frame: FrameSink,
    ) -> Result<Self, String> {
        Err("this build of the engine has no media".into())
    }

    pub(crate) fn set_muted(&self, _muted: bool) {
        match *self {}
    }

    pub(crate) fn camera(&self) -> CallCamera {
        match *self {}
    }

    pub(crate) fn watch(&self, _track_id: &str, _watch: bool) {
        match *self {}
    }

    pub(crate) async fn leave(self) {
        match self {}
    }
}

impl CallCamera {
    pub(crate) async fn set(&self, _on: bool) -> Result<(), String> {
        match *self {}
    }

    /// # Safety
    /// Never called: there is no camera.
    pub(crate) unsafe fn frame(&self, _pixel_buffer: *mut c_void, _timestamp_us: i64) {
        match *self {}
    }
}
