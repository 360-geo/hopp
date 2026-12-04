//! Builds without the `media` feature (the macOS app, whose calls run in
//! hopp_core): the engine never joins a call itself, so there is no call.

/// What the room tells the engine while the call runs.
#[allow(dead_code)] // never made: there is no call
pub(crate) enum CallEvent {
    Participants(Vec<String>),
    Disconnected,
    MovedElsewhere,
}

/// Never made: without media the app joins calls (`external_media`).
pub(crate) enum ActiveCall {}

impl ActiveCall {
    pub(crate) async fn connect(
        _url: &str,
        _token: &str,
        _on_event: impl Fn(CallEvent) + Send + Sync + 'static,
    ) -> Result<Self, String> {
        Err("this build of the engine has no media".into())
    }

    pub(crate) fn set_muted(&self, _muted: bool) {
        match *self {}
    }

    pub(crate) async fn leave(self) {
        match self {}
    }
}
