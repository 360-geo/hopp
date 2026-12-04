//! The signaling WebSocket's messages, as the backend defines them in
//! `backend/internal/messages/messages.go` and the desktop app in
//! `tauri/src/payloads.ts`. Only what the engine acts on is parsed; the rest
//! comes through as `Other`.

use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ServerMessage {
    /// A teammate is calling us.
    IncomingCall {
        caller_id: String,
    },
    /// The server passed our call request on: the teammate's apps ring now.
    CallRinging {
        callee_id: String,
    },
    /// One of our apps (maybe this one) answered or declined the call from
    /// `caller_id`: the others stop ringing.
    IncomingCallHandled {
        caller_id: String,
    },
    /// The teammate we called isn't connected.
    CalleeOffline {
        callee_id: String,
    },
    /// The teammate we called said no, or couldn't take it.
    CallReject {
        reason: Option<String>,
    },
    /// The teammate we called picked up; tokens follow.
    CallAccept,
    /// The call's LiveKit tokens. `participant` is the other side's user id.
    CallTokens {
        audio_token: String,
        /// For the screen share; only the macOS app (hopp_core) uses it.
        video_token: String,
        participant: String,
    },
    /// The other side ended the call (or stopped ringing).
    CallEnd {
        participant_id: String,
    },
    /// The server asks whether we're still in the call in `room`.
    PresenceCheck {
        room: String,
    },
    /// A teammate came online, or someone's call state changed.
    TeammatesChanged,
    Error {
        message: String,
    },
    Other(String),
}

#[derive(Deserialize)]
struct Envelope {
    #[serde(rename = "type")]
    kind: String,
    #[serde(default)]
    payload: Value,
}

fn text(payload: &Value, key: &str) -> Option<String> {
    payload.get(key)?.as_str().map(str::to_owned)
}

/// Parses a message from the server; `None` when it isn't one.
pub(crate) fn parse(raw: &str) -> Option<ServerMessage> {
    let Envelope { kind, payload } = serde_json::from_str(raw).ok()?;
    let p = &payload;
    Some(match kind.as_str() {
        "incoming_call" => ServerMessage::IncomingCall {
            caller_id: text(p, "caller_id")?,
        },
        "call_ringing" => ServerMessage::CallRinging {
            callee_id: text(p, "callee_id")?,
        },
        "incoming_call_handled" => ServerMessage::IncomingCallHandled {
            caller_id: text(p, "caller_id")?,
        },
        "callee_offline" => ServerMessage::CalleeOffline {
            callee_id: text(p, "callee_id")?,
        },
        "call_reject" => ServerMessage::CallReject {
            reason: text(p, "reject_reason"),
        },
        "call_accept" => ServerMessage::CallAccept,
        "call_tokens" => ServerMessage::CallTokens {
            audio_token: text(p, "audioToken")?,
            video_token: text(p, "videoToken").unwrap_or_default(),
            participant: text(p, "participant")?,
        },
        "call_end" => ServerMessage::CallEnd {
            participant_id: text(p, "participant_id")?,
        },
        "presence_check" => ServerMessage::PresenceCheck {
            room: text(p, "room")?,
        },
        "teammate_online" | "presence_changed" => ServerMessage::TeammatesChanged,
        "error" => ServerMessage::Error {
            message: text(p, "error").unwrap_or_default(),
        },
        _ => ServerMessage::Other(kind),
    })
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ClientMessage {
    CallRequest {
        callee_id: String,
    },
    CallAccept {
        caller_id: String,
    },
    CallReject {
        caller_id: String,
        reason: &'static str,
    },
    CallEnd {
        participant_id: String,
    },
    PresenceAck {
        room: String,
        in_call: bool,
    },
    /// Away from the computer, or back.
    IdleStatus {
        idle: bool,
    },
    Ping,
}

impl ClientMessage {
    pub(crate) fn to_json(&self) -> String {
        let (kind, payload) = match self {
            Self::CallRequest { callee_id } => ("call_request", json!({ "callee_id": callee_id })),
            Self::CallAccept { caller_id } => ("call_accept", json!({ "caller_id": caller_id })),
            Self::CallReject { caller_id, reason } => (
                "call_reject",
                json!({ "caller_id": caller_id, "reject_reason": reason }),
            ),
            Self::CallEnd { participant_id } => {
                ("call_end", json!({ "participant_id": participant_id }))
            }
            Self::PresenceAck { room, in_call } => {
                ("presence_ack", json!({ "room": room, "in_call": in_call }))
            }
            Self::IdleStatus { idle } => ("idle_status", json!({ "idle": idle })),
            Self::Ping => ("ping", json!({ "message": "ping" })),
        };
        json!({ "type": kind, "payload": payload }).to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_call_tokens() {
        let raw = r#"{"type":"call_tokens","payload":{"audioToken":"a","videoToken":"v","cameraToken":"c","participant":"usr_2"}}"#;
        assert_eq!(
            parse(raw),
            Some(ServerMessage::CallTokens {
                audio_token: "a".into(),
                video_token: "v".into(),
                participant: "usr_2".into()
            })
        );
    }

    #[test]
    fn parses_incoming_call_and_reject() {
        assert_eq!(
            parse(r#"{"type":"incoming_call","payload":{"caller_id":"usr_1","initiated_at":1}}"#),
            Some(ServerMessage::IncomingCall {
                caller_id: "usr_1".into()
            })
        );
        assert_eq!(
            parse(r#"{"type":"call_reject","payload":{"caller_id":"usr_1"}}"#),
            Some(ServerMessage::CallReject { reason: None })
        );
    }

    #[test]
    fn parses_call_ringing() {
        assert_eq!(
            parse(r#"{"type":"call_ringing","payload":{"callee_id":"usr_2"}}"#),
            Some(ServerMessage::CallRinging {
                callee_id: "usr_2".into()
            })
        );
    }

    #[test]
    fn parses_incoming_call_handled() {
        assert_eq!(
            parse(r#"{"type":"incoming_call_handled","payload":{"caller_id":"usr_1"}}"#),
            Some(ServerMessage::IncomingCallHandled {
                caller_id: "usr_1".into()
            })
        );
    }

    #[test]
    fn unknown_messages_are_other_and_garbage_is_none() {
        assert_eq!(
            parse(r#"{"type":"pong","payload":{"message":"pong"}}"#),
            Some(ServerMessage::Other("pong".into()))
        );
        assert_eq!(parse("not json"), None);
        assert_eq!(parse(r#"{"type":"call_tokens","payload":{}}"#), None);
    }

    #[test]
    fn serializes_like_the_desktop_app() {
        let msg = ClientMessage::CallEnd {
            participant_id: "usr_2".into(),
        };
        let value: Value = serde_json::from_str(&msg.to_json()).unwrap();
        assert_eq!(
            value,
            json!({"type": "call_end", "payload": {"participant_id": "usr_2"}})
        );
        let idle: Value =
            serde_json::from_str(&ClientMessage::IdleStatus { idle: true }.to_json()).unwrap();
        assert_eq!(
            idle,
            json!({"type": "idle_status", "payload": {"idle": true}})
        );
    }
}
