//! The signaling WebSocket (`/api/auth/websocket`): stays connected while
//! signed in, reconnects with backoff, and tells the engine how it's doing.
//!
//! A connection that stops answering is noticed within `SILENCE_LIMIT`: the
//! server answers every ping, so silence means the connection is dead even if
//! the OS hasn't noticed (a server gone away, a network switch, a sleep).
//! Messages are never queued while offline: a call request that arrives
//! minutes late would ring someone who isn't being called any more.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Weak};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::{self, Message};
use url::Url;

use crate::messages::{self, ClientMessage};
use crate::{ConnectionState, Inner};

const PING_INTERVAL: Duration = ms(10_000, 200);
/// Pings go out every 10 s, so one lost pong is tolerated.
const SILENCE_LIMIT: Duration = ms(25_000, 700);
/// A server that takes the connection but never finishes the handshake.
const CONNECT_TIMEOUT: Duration = ms(10_000, 500);
const WRITE_TIMEOUT: Duration = ms(5_000, 500);
const FIRST_BACKOFF: Duration = ms(1_000, 100);
const MAX_BACKOFF: Duration = ms(10_000, 300);

/// The real timing, or a short one so the tests take a second, not minutes.
const fn ms(real: u64, test: u64) -> Duration {
    Duration::from_millis(if cfg!(test) { test } else { real })
}

pub(crate) struct Signaling {
    /// Tells this connection's reports from those of one it replaced.
    pub(crate) id: u64,
    outgoing: mpsc::UnboundedSender<String>,
    connected: Arc<AtomicBool>,
    task: JoinHandle<()>,
}

impl Signaling {
    pub(crate) fn start(
        runtime: &tokio::runtime::Handle,
        id: u64,
        url: Url,
        engine: Weak<Inner>,
    ) -> Self {
        let (outgoing, rx) = mpsc::unbounded_channel();
        let connected = Arc::new(AtomicBool::new(false));
        let reporter = Reporter { id, engine };
        let task = runtime.spawn(run(url, rx, connected.clone(), reporter));
        Self {
            id,
            outgoing,
            connected,
            task,
        }
    }

    pub(crate) fn is_connected(&self) -> bool {
        self.connected.load(Ordering::SeqCst)
    }

    /// Sends `message` if connected; returns whether it went out.
    pub(crate) fn send(&self, message: &ClientMessage) -> bool {
        if !self.is_connected() {
            log::warn!("signaling: not connected, dropping {message:?}");
            return false;
        }
        self.outgoing.send(message.to_json()).is_ok()
    }
}

impl Drop for Signaling {
    fn drop(&mut self) {
        self.task.abort();
    }
}

struct Reporter {
    id: u64,
    engine: Weak<Inner>,
}

impl Reporter {
    fn state(&self, state: ConnectionState) {
        if let Some(engine) = self.engine.upgrade() {
            engine.on_connection_changed(self.id, state);
        }
    }

    fn gone(&self) -> bool {
        self.engine.strong_count() == 0
    }
}

enum Next {
    Reconnect(String),
    Stop,
}

async fn run(
    url: Url,
    mut outgoing: mpsc::UnboundedReceiver<String>,
    connected: Arc<AtomicBool>,
    reporter: Reporter,
) {
    let mut backoff = FIRST_BACKOFF;
    loop {
        match tokio::time::timeout(
            CONNECT_TIMEOUT,
            tokio_tungstenite::connect_async(url.as_str()),
        )
        .await
        {
            Ok(Ok((stream, _))) => {
                log::info!("signaling: connected");
                backoff = FIRST_BACKOFF;
                // Nothing goes in while offline, but a send can race the drop.
                while outgoing.try_recv().is_ok() {}
                connected.store(true, Ordering::SeqCst);
                reporter.state(ConnectionState::Connected);
                let next = pump(stream, &mut outgoing, &reporter).await;
                connected.store(false, Ordering::SeqCst);
                match next {
                    Next::Stop => return,
                    Next::Reconnect(reason) => {
                        log::warn!("signaling: connection lost: {reason}");
                        reporter.state(ConnectionState::Reconnecting { reason });
                    }
                }
            }
            Ok(Err(tungstenite::Error::Http(response))) if response.status() == 401 => {
                log::warn!("signaling: token refused");
                if let Some(engine) = reporter.engine.upgrade() {
                    engine.on_session_expired();
                }
                return;
            }
            Ok(Err(e)) => {
                let reason = describe(&e);
                log::warn!("signaling: connecting failed: {reason}");
                reporter.state(ConnectionState::Offline { reason });
            }
            Err(_) => {
                let reason = format!(
                    "the server didn't answer within {} s",
                    CONNECT_TIMEOUT.as_secs_f32()
                );
                log::warn!("signaling: connecting failed: {reason}");
                reporter.state(ConnectionState::Offline { reason });
            }
        }
        if reporter.gone() {
            return;
        }
        tokio::time::sleep(backoff).await;
        backoff = (backoff * 2).min(MAX_BACKOFF);
    }
}

async fn pump<S>(
    stream: tokio_tungstenite::WebSocketStream<S>,
    outgoing: &mut mpsc::UnboundedReceiver<String>,
    reporter: &Reporter,
) -> Next
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let (mut write, mut read) = stream.split();
    let mut ping = tokio::time::interval(PING_INTERVAL);
    ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let silence = tokio::time::sleep(SILENCE_LIMIT);
    tokio::pin!(silence);

    let mut send = async |text: String| -> Result<(), String> {
        match tokio::time::timeout(WRITE_TIMEOUT, write.send(Message::Text(text.into()))).await {
            Ok(Ok(())) => Ok(()),
            Ok(Err(e)) => Err(format!("sending failed: {e}")),
            Err(_) => Err("sending timed out".into()),
        }
    };

    loop {
        tokio::select! {
            incoming = read.next() => {
                silence.as_mut().reset(Instant::now() + SILENCE_LIMIT);
                match incoming {
                    Some(Ok(Message::Text(text))) => {
                        let Some(engine) = reporter.engine.upgrade() else { return Next::Stop };
                        match messages::parse(&text) {
                            Some(message) => engine.on_server_message(message),
                            None => log::warn!("signaling: unreadable message: {text}"),
                        }
                    }
                    Some(Ok(Message::Close(frame))) => {
                        return Next::Reconnect(format!("the server closed the connection ({frame:?})"));
                    }
                    Some(Ok(_)) => {}
                    Some(Err(e)) => return Next::Reconnect(describe(&e)),
                    None => return Next::Reconnect("the connection closed".into()),
                }
            }
            message = outgoing.recv() => match message {
                Some(text) => {
                    if let Err(reason) = send(text).await {
                        return Next::Reconnect(reason);
                    }
                }
                None => return Next::Stop,
            },
            _ = ping.tick() => {
                if let Err(reason) = send(ClientMessage::Ping.to_json()).await {
                    return Next::Reconnect(reason);
                }
            }
            _ = &mut silence => {
                return Next::Reconnect(format!(
                    "no answer from the server for {} s",
                    SILENCE_LIMIT.as_secs_f32()
                ));
            }
        }
    }
}

/// Why connecting failed, for people: a TLS failure (a server whose
/// certificate or proxy is broken) reads differently from no route at all.
fn describe(e: &tungstenite::Error) -> String {
    match e {
        tungstenite::Error::Tls(e) => format!("secure connection failed: {e}"),
        tungstenite::Error::Io(e) => format!("can't reach the server: {e}"),
        tungstenite::Error::Http(response) => {
            format!("the server answered {}", response.status())
        }
        e => e.to_string(),
    }
}
