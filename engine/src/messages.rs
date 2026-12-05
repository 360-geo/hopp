//! The signaling WebSocket's messages, as the backend defines them in
//! `backend/internal/messages/messages.go`. Only what the engine acts on is
//! parsed; the rest comes through as `Other`.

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
    /// `caller_id`: the others stop ringing. `missed`: nobody answered it (an
    /// app gave up ringing, or we were in another call).
    IncomingCallHandled {
        caller_id: String,
        missed: bool,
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
    /// Our missed calls changed: one was missed, or cleared on another app.
    MissedCallsChanged,
    /// Someone asks to join the call we're in.
    IncomingJoinRequest {
        requester_id: String,
        request_id: String,
    },
    /// Someone in the call let us in: join it through `answerer_id`.
    JoinRequestAccept {
        request_id: String,
        answerer_id: String,
    },
    /// We may not join: they said no (`rejected`) or there's no call to
    /// join any more (`not-in-call`).
    JoinRequestReject {
        request_id: String,
        reason: Option<String>,
    },
    /// A request to join our call is over: given up, or answered by someone
    /// else in it.
    JoinRequestCancel {
        requester_id: String,
        request_id: String,
    },
    /// A teammate in a call invites us into it.
    IncomingInvite {
        inviter_id: String,
        invite_id: String,
        /// When they invited us, in Unix seconds.
        initiated_at: Option<i64>,
    },
    /// The teammate we invited said yes, and joins.
    InviteAccept {
        invitee_id: String,
        invite_id: String,
    },
    /// The teammate we invited said no, or is in another call (`in-call`).
    InviteReject {
        invitee_id: String,
        invite_id: String,
        reason: Option<String>,
    },
    /// The invite to us was taken back.
    InviteCancel {
        inviter_id: String,
        invite_id: String,
    },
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
            missed: p.get("missed").and_then(|v| v.as_bool()).unwrap_or(false),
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
        "missed_calls_changed" => ServerMessage::MissedCallsChanged,
        "incoming_join_request" => ServerMessage::IncomingJoinRequest {
            requester_id: text(p, "requester_id")?,
            request_id: text(p, "request_id")?,
        },
        "join_request_accept" => ServerMessage::JoinRequestAccept {
            request_id: text(p, "request_id")?,
            answerer_id: text(p, "answerer_id")?,
        },
        "join_request_reject" => ServerMessage::JoinRequestReject {
            request_id: text(p, "request_id")?,
            reason: text(p, "reject_reason"),
        },
        "join_request_cancel" => ServerMessage::JoinRequestCancel {
            requester_id: text(p, "requester_id").unwrap_or_default(),
            request_id: text(p, "request_id")?,
        },
        "incoming_invite" => ServerMessage::IncomingInvite {
            inviter_id: text(p, "inviter_id")?,
            invite_id: text(p, "invite_id")?,
            initiated_at: p.get("initiated_at").and_then(Value::as_i64),
        },
        "invite_accept" => ServerMessage::InviteAccept {
            invitee_id: text(p, "invitee_id")?,
            invite_id: text(p, "invite_id")?,
        },
        "invite_reject" => ServerMessage::InviteReject {
            invitee_id: text(p, "invitee_id")?,
            invite_id: text(p, "invite_id")?,
            reason: text(p, "reject_reason"),
        },
        "invite_cancel" => ServerMessage::InviteCancel {
            inviter_id: text(p, "inviter_id").unwrap_or_default(),
            invite_id: text(p, "invite_id")?,
        },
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
    /// Away from the computer (since when, in Unix seconds), or back.
    IdleStatus {
        idle: bool,
        since: Option<i64>,
    },
    /// Asks to join the call `target_id` is in.
    JoinRequest {
        target_id: String,
        request_id: String,
    },
    /// Lets someone into our call, or not.
    JoinRequestAnswer {
        requester_id: String,
        request_id: String,
        accept: bool,
    },
    /// We stop asking to join.
    JoinRequestCancel {
        request_id: String,
    },
    /// Invites a teammate into our call.
    InviteRequest {
        invitee_id: String,
        invite_id: String,
    },
    /// Joins the call we're invited to, or declines (`reason`).
    InviteAnswer {
        inviter_id: String,
        invite_id: String,
        accept: bool,
        reason: &'static str,
    },
    /// Takes our invite back.
    InviteCancel {
        invitee_id: String,
        invite_id: String,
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
            Self::IdleStatus { idle, since } => match since {
                Some(since) => ("idle_status", json!({ "idle": idle, "since": since })),
                None => ("idle_status", json!({ "idle": idle })),
            },
            Self::JoinRequest {
                target_id,
                request_id,
            } => (
                "join_request",
                json!({ "target_id": target_id, "request_id": request_id }),
            ),
            Self::JoinRequestAnswer {
                requester_id,
                request_id,
                accept,
            } => (
                if *accept {
                    "join_request_accept"
                } else {
                    "join_request_reject"
                },
                json!({ "requester_id": requester_id, "request_id": request_id }),
            ),
            Self::JoinRequestCancel { request_id } => {
                ("join_request_cancel", json!({ "request_id": request_id }))
            }
            Self::InviteRequest {
                invitee_id,
                invite_id,
            } => (
                "invite_request",
                json!({ "invitee_id": invitee_id, "invite_id": invite_id }),
            ),
            Self::InviteAnswer {
                inviter_id,
                invite_id,
                accept: true,
                ..
            } => (
                "invite_accept",
                json!({ "inviter_id": inviter_id, "invite_id": invite_id }),
            ),
            Self::InviteAnswer {
                inviter_id,
                invite_id,
                accept: false,
                reason,
            } => (
                "invite_reject",
                json!({ "inviter_id": inviter_id, "invite_id": invite_id, "reject_reason": reason }),
            ),
            Self::InviteCancel {
                invitee_id,
                invite_id,
            } => (
                "invite_cancel",
                json!({ "invitee_id": invitee_id, "invite_id": invite_id }),
            ),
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
                caller_id: "usr_1".into(),
                missed: false,
            })
        );
        assert_eq!(
            parse(
                r#"{"type":"incoming_call_handled","payload":{"caller_id":"usr_1","missed":true}}"#
            ),
            Some(ServerMessage::IncomingCallHandled {
                caller_id: "usr_1".into(),
                missed: true,
            })
        );
        assert_eq!(
            parse(r#"{"type":"missed_calls_changed","payload":{}}"#),
            Some(ServerMessage::MissedCallsChanged)
        );
    }

    #[test]
    fn parses_join_requests() {
        assert_eq!(
            parse(
                r#"{"type":"incoming_join_request","payload":{"requester_id":"usr_3","request_id":"r1","initiated_at":1}}"#
            ),
            Some(ServerMessage::IncomingJoinRequest {
                requester_id: "usr_3".into(),
                request_id: "r1".into()
            })
        );
        assert_eq!(
            parse(
                r#"{"type":"join_request_accept","payload":{"request_id":"r1","answerer_id":"usr_2"}}"#
            ),
            Some(ServerMessage::JoinRequestAccept {
                request_id: "r1".into(),
                answerer_id: "usr_2".into()
            })
        );
        assert_eq!(
            parse(
                r#"{"type":"join_request_reject","payload":{"request_id":"r1","reject_reason":"not-in-call"}}"#
            ),
            Some(ServerMessage::JoinRequestReject {
                request_id: "r1".into(),
                reason: Some("not-in-call".into())
            })
        );
        assert_eq!(
            parse(
                r#"{"type":"join_request_cancel","payload":{"requester_id":"usr_3","request_id":"r1"}}"#
            ),
            Some(ServerMessage::JoinRequestCancel {
                requester_id: "usr_3".into(),
                request_id: "r1".into()
            })
        );
        let answer: Value = serde_json::from_str(
            &ClientMessage::JoinRequestAnswer {
                requester_id: "usr_3".into(),
                request_id: "r1".into(),
                accept: false,
            }
            .to_json(),
        )
        .unwrap();
        assert_eq!(
            answer,
            json!({"type": "join_request_reject", "payload": {"requester_id": "usr_3", "request_id": "r1"}})
        );
    }

    #[test]
    fn parses_and_writes_invites() {
        assert_eq!(
            parse(
                r#"{"type":"incoming_invite","payload":{"inviter_id":"usr_1","invite_id":"i1","initiated_at":1700000000}}"#
            ),
            Some(ServerMessage::IncomingInvite {
                inviter_id: "usr_1".into(),
                invite_id: "i1".into(),
                initiated_at: Some(1_700_000_000)
            })
        );
        assert_eq!(
            parse(
                r#"{"type":"invite_accept","payload":{"inviter_id":"usr_1","invitee_id":"usr_2","invite_id":"i1"}}"#
            ),
            Some(ServerMessage::InviteAccept {
                invitee_id: "usr_2".into(),
                invite_id: "i1".into()
            })
        );
        assert_eq!(
            parse(
                r#"{"type":"invite_reject","payload":{"inviter_id":"usr_1","invitee_id":"usr_2","invite_id":"i1","reject_reason":"in-call"}}"#
            ),
            Some(ServerMessage::InviteReject {
                invitee_id: "usr_2".into(),
                invite_id: "i1".into(),
                reason: Some("in-call".into())
            })
        );
        assert_eq!(
            parse(r#"{"type":"invite_cancel","payload":{"inviter_id":"usr_1","invite_id":"i1"}}"#),
            Some(ServerMessage::InviteCancel {
                inviter_id: "usr_1".into(),
                invite_id: "i1".into()
            })
        );
        let decline: Value = serde_json::from_str(
            &ClientMessage::InviteAnswer {
                inviter_id: "usr_1".into(),
                invite_id: "i1".into(),
                accept: false,
                reason: "in-call",
            }
            .to_json(),
        )
        .unwrap();
        assert_eq!(
            decline,
            json!({"type": "invite_reject", "payload": {"inviter_id": "usr_1", "invite_id": "i1", "reject_reason": "in-call"}})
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
        let idle: Value = serde_json::from_str(
            &ClientMessage::IdleStatus {
                idle: true,
                since: None,
            }
            .to_json(),
        )
        .unwrap();
        assert_eq!(
            idle,
            json!({"type": "idle_status", "payload": {"idle": true}})
        );
        let idle: Value = serde_json::from_str(
            &ClientMessage::IdleStatus {
                idle: true,
                since: Some(1_700_000_000),
            }
            .to_json(),
        )
        .unwrap();
        assert_eq!(
            idle,
            json!({"type": "idle_status", "payload": {"idle": true, "since": 1_700_000_000}})
        );
    }
}
