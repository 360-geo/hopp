package messages

import (
	"encoding/json"
	"fmt"
	"hopp-backend/internal/livekitutil"
)

// MessageType represents the type of WebSocket message
type MessageType string

// Define constants for message types to prevent typos and provide better IDE support
const (
	// Server -> Client: Success message when websocket connection is established
	MessageTypeSuccess MessageType = "success"
	// Client -> Server: Call request from caller to callee (with callee id)
	MessageTypeCallRequest MessageType = "call_request"
	// Server -> Client: Call request from caller (with caller id)
	MessageTypeIncomingCall MessageType = "incoming_call"
	// Server -> Client: Callee is offline
	MessageTypeCalleeOffline MessageType = "callee_offline"
	// Server -> Client: The call request reached the callee's apps, which ring now (with callee id)
	MessageTypeCallRinging MessageType = "call_ringing"
	// Client -> Server: Reject call request (caller id)
	MessageTypeCallReject MessageType = "call_reject"
	// Server -> Client: One of the callee's apps answered or declined the call
	// (with caller id), so its other apps stop ringing
	MessageTypeIncomingCallHandled MessageType = "incoming_call_handled"
	// Client -> Server: Accept call request (caller id)
	MessageTypeCallAccept MessageType = "call_accept"
	// Server -> Cleints: New call tokens
	MessageTypeNewCallTokens MessageType = "call_tokens"

	// Server -> Client: Error message when something goes wrong
	MessageTypeError MessageType = "error"

	MessageTypeCallEnd MessageType = "call_end"
	// Client -> Server: Ping message
	MessageTypePing MessageType = "ping"
	// Server -> Client: Pong message
	MessageTypePong MessageType = "pong"
	// Client -> Server: The user has (not) touched mouse or keyboard for a while
	MessageTypeIdleStatus MessageType = "idle_status"

	// Client -> Server and Server -> Client: User has become online
	MessageTypeTeammateOnline MessageType = "teammate_online"

	// Server -> Client: Presence state changed (call/room join/leave)
	MessageTypePresenceChanged MessageType = "presence_changed"

	// Server -> Client: Validation ping asking whether the user is in a room/call
	MessageTypePresenceCheck MessageType = "presence_check"
	// Client -> Server: Reply to a presence_check
	MessageTypePresenceAck MessageType = "presence_ack"

	// Client -> Server: Invite request from a user in a call to another user (with invitee id)
	MessageTypeInviteRequest MessageType = "invite_request"
	// Server -> Client: Incoming invite from a user in a call (with inviter id)
	MessageTypeIncomingInvite MessageType = "incoming_invite"
	// Client -> Server: Accept invite request (inviter id)
	MessageTypeInviteAccept MessageType = "invite_accept"
	// Client -> Server: Reject invite request (inviter id)
	MessageTypeInviteReject MessageType = "invite_reject"
	// Client -> Server -> Client: Cancel a pending invite
	MessageTypeInviteCancel MessageType = "invite_cancel"

	// Client -> Server: Ask to join a teammate's call (with their id)
	MessageTypeJoinRequest MessageType = "join_request"
	// Server -> Client: Someone asks to join the call we're in (with their id)
	MessageTypeIncomingJoinRequest MessageType = "incoming_join_request"
	// Client -> Server: Let them in. Server -> Client: you may join (POST
	// /api/auth/call/join/{accepter_id})
	MessageTypeJoinRequestAccept MessageType = "join_request_accept"
	// Client -> Server: Keep them out. Server -> Client: you may not join
	MessageTypeJoinRequestReject MessageType = "join_request_reject"
	// Client -> Server: The asker gives up. Server -> Client: the request is
	// over (given up, or answered by someone else in the call)
	MessageTypeJoinRequestCancel MessageType = "join_request_cancel"

	// Server -> Client: The user's missed calls changed (GET
	// /api/auth/missed-calls): one was missed, or cleared on another device
	MessageTypeMissedCallsChanged MessageType = "missed_calls_changed"
)

// BaseMessage represents the common structure of all WebSocket messages
type BaseMessage struct {
	Type MessageType `json:"type" validate:"required"`
	// Using RawMessage to delay JSON parsing until we know the correct type
	RawPayload json.RawMessage `json:"payload"`
}

// SuccessPayload represents the payload for success messages
type SuccessPayload struct {
	Message string `json:"message"`
}

// SuccessMessage is a complete success message
type SuccessMessage struct {
	Type    MessageType    `json:"type"`
	Payload SuccessPayload `json:"payload"`
}

// CallRequestPayload represents the payload for call request messages
type CallRequestPayload struct {
	CalleeID string `json:"callee_id" validate:"required"`
}

// CallRequestMessage is a complete call request message
type CallRequestMessage struct {
	Type    MessageType        `json:"type"`
	Payload CallRequestPayload `json:"payload"`
}

// CallEndPayload represents the payload for call end messages
type CallEndPayload struct {
	// Whom the call was with; empty when leaving a room.
	ParticipantID string `json:"participant_id"`
}

// CallEndMessage is a complete call end message
type CallEndMessage struct {
	Type    MessageType    `json:"type"`
	Payload CallEndPayload `json:"payload"`
}

// IncomingCallPayload represents the payload for an incoming call by another user
type IncomingCallPayload struct {
	CallerID    string `json:"caller_id" validate:"required"`
	InitiatedAt *int64 `json:"initiated_at,omitempty"`
}

// IncomingCallMessage is a complete call request message
type IncomingCallMessage struct {
	Type    MessageType         `json:"type"`
	Payload IncomingCallPayload `json:"payload"`
}

// AcceptCallMessage is the message to accept a call request
type AcceptCallMessage struct {
	Type    MessageType `json:"type"`
	Payload struct {
		CallerID string `json:"caller_id" validate:"required"`
	} `json:"payload"`
}

// CallTokensMessage sends to both users the livekit tokens to start the call
type CallTokensMessage struct {
	Type    MessageType `json:"type"`
	Payload struct {
		livekitutil.LivekitTokenSet
	} `json:"payload"`
}

// RejectCallMessage is the message to reject a call request
type RejectCallMessage struct {
	Type    MessageType `json:"type"`
	Payload struct {
		CallerID     string `json:"caller_id" validate:"required"`
		RejectReason string `json:"reject_reason,omitempty" validate:"omitempty,oneof=in-call rejected trial-ended already-calling"`
	} `json:"payload"`
}

type ErrorPayload struct {
	Error string `json:"error" validate:"required"`
}

// ErrorMessage is a complete error message when something
// is not as expected or an error occurs and needs to be sent to the client
type ErrorMessage struct {
	Type    MessageType  `json:"type"`
	Payload ErrorPayload `json:"payload"`
}

// PingPayload represents the payload for ping messages
type PingPayload struct {
	Message string `json:"message"`
}

// PingMessage is a simple ping message with just the type
type PingMessage struct {
	Type    MessageType `json:"type"`
	Payload PingPayload `json:"payload"`
}

// IdleStatusMessage tells the server whether the user is away from their
// computer: still online and callable, but idle.
type IdleStatusMessage struct {
	Type    MessageType `json:"type"`
	Payload struct {
		Idle bool `json:"idle"`
		// When input stopped, in Unix seconds; the desktop app reports idle
		// only minutes later. Absent from older apps: then it's now.
		Since int64 `json:"since,omitempty"`
	} `json:"payload"`
}

// PongPayload represents the payload for pong messages
type PongPayload struct {
	Message string `json:"message"`
}

// PongMessage is a complete pong message
type PongMessage struct {
	Type    MessageType `json:"type"`
	Payload PongPayload `json:"payload"`
}

// CalleeOfflinePayload represents the payload for callee offline messages
type CalleeOfflinePayload struct {
	CalleeID string `json:"callee_id"`
}

// CalleeOfflineMessage is a complete callee offline message
type CalleeOfflineMessage struct {
	Type    MessageType          `json:"type"`
	Payload CalleeOfflinePayload `json:"payload"`
}

// UserOnlinePayload represents the payload for user online messages
type TeammateOnlinePayload struct {
	TeammateID string `json:"teammate_id"`
}

// UserOnlineMessage is the message to notify that a user has come online
type TeammateOnlineMessage struct {
	Type    MessageType           `json:"type"`
	Payload TeammateOnlinePayload `json:"payload"`
}

// CallRingingPayload represents the payload for call ringing messages
type CallRingingPayload struct {
	CalleeID string `json:"callee_id"`
}

// CallRingingMessage tells the caller that its call request went out, so it
// only plays the ringback tone for a call that really rings.
type CallRingingMessage struct {
	Type    MessageType        `json:"type"`
	Payload CallRingingPayload `json:"payload"`
}

// NewCallRingingMessage creates a new call ringing message
func NewCallRingingMessage(calleeID string) *CallRingingMessage {
	return &CallRingingMessage{
		Type: MessageTypeCallRinging,
		Payload: CallRingingPayload{
			CalleeID: calleeID,
		},
	}
}

// IncomingCallHandledPayload represents the payload for incoming call handled messages
type IncomingCallHandledPayload struct {
	CallerID string `json:"caller_id"`
	// Nobody answered it: one of the apps gave up ringing, or the user was in
	// a call. The others count it as missed too.
	Missed bool `json:"missed,omitempty"`
}

// IncomingCallHandledMessage tells all of the callee's apps that one of them
// answered or declined the call from CallerID: the others stop ringing.
type IncomingCallHandledMessage struct {
	Type    MessageType                `json:"type"`
	Payload IncomingCallHandledPayload `json:"payload"`
}

// NewIncomingCallHandledMessage creates a new incoming call handled message
func NewIncomingCallHandledMessage(callerID string, missed bool) *IncomingCallHandledMessage {
	return &IncomingCallHandledMessage{
		Type: MessageTypeIncomingCallHandled,
		Payload: IncomingCallHandledPayload{
			CallerID: callerID,
			Missed:   missed,
		},
	}
}

// MissedCallsChangedMessage tells the user's apps to fetch their missed calls
// again.
type MissedCallsChangedMessage struct {
	Type    MessageType    `json:"type"`
	Payload map[string]any `json:"payload"`
}

// NewMissedCallsChangedMessage creates a new missed calls changed message
func NewMissedCallsChangedMessage() *MissedCallsChangedMessage {
	return &MissedCallsChangedMessage{Type: MessageTypeMissedCallsChanged, Payload: map[string]any{}}
}

// NewCalleeOfflineMessage creates a new callee offline message
func NewCalleeOfflineMessage(calleeID string) *CalleeOfflineMessage {
	return &CalleeOfflineMessage{
		Type: MessageTypeCalleeOffline,
		Payload: CalleeOfflinePayload{
			CalleeID: calleeID,
		},
	}
}

// PresenceChangedMessage notifies clients that call/room presence has changed
type PresenceChangedMessage struct {
	Type    MessageType `json:"type"`
	Payload struct{}    `json:"payload"`
}

// NewPresenceChangedMessage creates a new presence changed message
func NewPresenceChangedMessage() PresenceChangedMessage {
	return PresenceChangedMessage{Type: MessageTypePresenceChanged}
}

// PresenceCheckPayload carries the room being validated.
type PresenceCheckPayload struct {
	Room string `json:"room"`
}

// PresenceCheckMessage asks a client whether it is currently in the given room.
type PresenceCheckMessage struct {
	Type    MessageType          `json:"type"`
	Payload PresenceCheckPayload `json:"payload"`
}

// NewPresenceCheckMessage creates a new presence check message.
func NewPresenceCheckMessage(room string) PresenceCheckMessage {
	return PresenceCheckMessage{
		Type:    MessageTypePresenceCheck,
		Payload: PresenceCheckPayload{Room: room},
	}
}

// PresenceAckPayload is a client's answer to a presence_check.
type PresenceAckPayload struct {
	Room   string `json:"room" validate:"required"`
	InCall bool   `json:"in_call"`
}

// PresenceAckMessage is a client -> server reply to a presence_check.
type PresenceAckMessage struct {
	Type    MessageType        `json:"type"`
	Payload PresenceAckPayload `json:"payload"`
}

// InviteRequestPayload represents the payload for invite request messages
type InviteRequestPayload struct {
	InviteeID string `json:"invitee_id" validate:"required"`
	InviteID  string `json:"invite_id" validate:"required"`
}

// InviteRequestMessage is a complete invite request message
type InviteRequestMessage struct {
	Type    MessageType          `json:"type"`
	Payload InviteRequestPayload `json:"payload"`
}

// IncomingInvitePayload represents the payload for an incoming invite
type IncomingInvitePayload struct {
	InviterID   string `json:"inviter_id" validate:"required"`
	InviteID    string `json:"invite_id" validate:"required"`
	InitiatedAt *int64 `json:"initiated_at,omitempty"`
}

// IncomingInviteMessage is a complete incoming invite message
type IncomingInviteMessage struct {
	Type    MessageType           `json:"type"`
	Payload IncomingInvitePayload `json:"payload"`
}

type InviteResponsePayload struct {
	InviterID string `json:"inviter_id" validate:"required"`
	InviteeID string `json:"invitee_id,omitempty"`
	InviteID  string `json:"invite_id" validate:"required"`
}

// InviteAcceptMessage is the message to accept an invite request
type InviteAcceptMessage struct {
	Type    MessageType           `json:"type"`
	Payload InviteResponsePayload `json:"payload"`
}

// InviteRejectMessage is the message to reject an invite request
type InviteRejectMessage struct {
	Type    MessageType `json:"type"`
	Payload struct {
		InviterID    string `json:"inviter_id" validate:"required"`
		InviteeID    string `json:"invitee_id,omitempty"`
		InviteID     string `json:"invite_id" validate:"required"`
		RejectReason string `json:"reject_reason,omitempty"`
	} `json:"payload"`
}

type InviteCancelMessage struct {
	Type    MessageType `json:"type"`
	Payload struct {
		InviterID string `json:"inviter_id,omitempty"`
		InviteeID string `json:"invitee_id,omitempty"`
		InviteID  string `json:"invite_id" validate:"required"`
	} `json:"payload"`
}

// JoinRequestMessage asks to join the call TargetID is in.
type JoinRequestMessage struct {
	Type    MessageType `json:"type"`
	Payload struct {
		TargetID  string `json:"target_id" validate:"required"`
		RequestID string `json:"request_id" validate:"required"`
	} `json:"payload"`
}

// IncomingJoinRequestPayload tells the people in a call who asks to join it.
type IncomingJoinRequestPayload struct {
	RequesterID string `json:"requester_id"`
	RequestID   string `json:"request_id"`
	InitiatedAt *int64 `json:"initiated_at,omitempty"`
}

type IncomingJoinRequestMessage struct {
	Type    MessageType                `json:"type"`
	Payload IncomingJoinRequestPayload `json:"payload"`
}

// JoinRequestAnswerPayload is someone in the call letting the asker in or
// not. To the asker it carries who answered and, for a no, why.
type JoinRequestAnswerPayload struct {
	RequesterID  string `json:"requester_id,omitempty"`
	RequestID    string `json:"request_id" validate:"required"`
	AnswererID   string `json:"answerer_id,omitempty"`
	RejectReason string `json:"reject_reason,omitempty"`
}

type JoinRequestAcceptMessage struct {
	Type    MessageType              `json:"type"`
	Payload JoinRequestAnswerPayload `json:"payload"`
}

type JoinRequestRejectMessage struct {
	Type    MessageType              `json:"type"`
	Payload JoinRequestAnswerPayload `json:"payload"`
}

// JoinRequestCancelPayload ends a request: the asker gives up, or to the
// others in the call, someone answered it.
type JoinRequestCancelPayload struct {
	RequesterID string `json:"requester_id,omitempty"`
	RequestID   string `json:"request_id" validate:"required"`
}

type JoinRequestCancelMessage struct {
	Type    MessageType              `json:"type"`
	Payload JoinRequestCancelPayload `json:"payload"`
}

// Why a join request got a no.
const (
	JoinRejectRejected  = "rejected"
	JoinRejectNotInCall = "not-in-call"
)

func NewIncomingJoinRequestMessage(requesterID, requestID string, initiatedAt int64) IncomingJoinRequestMessage {
	return IncomingJoinRequestMessage{
		Type: MessageTypeIncomingJoinRequest,
		Payload: IncomingJoinRequestPayload{
			RequesterID: requesterID,
			RequestID:   requestID,
			InitiatedAt: &initiatedAt,
		},
	}
}

func NewJoinRequestAcceptMessage(requestID, answererID string) JoinRequestAcceptMessage {
	return JoinRequestAcceptMessage{
		Type:    MessageTypeJoinRequestAccept,
		Payload: JoinRequestAnswerPayload{RequestID: requestID, AnswererID: answererID},
	}
}

func NewJoinRequestRejectMessage(requestID, answererID, reason string) JoinRequestRejectMessage {
	return JoinRequestRejectMessage{
		Type:    MessageTypeJoinRequestReject,
		Payload: JoinRequestAnswerPayload{RequestID: requestID, AnswererID: answererID, RejectReason: reason},
	}
}

func NewJoinRequestCancelMessage(requesterID, requestID string) JoinRequestCancelMessage {
	return JoinRequestCancelMessage{
		Type:    MessageTypeJoinRequestCancel,
		Payload: JoinRequestCancelPayload{RequesterID: requesterID, RequestID: requestID},
	}
}

// ParsedMessage is a union type of all possible message types
type ParsedMessage struct {
	Success               *SuccessMessage
	Pong                  *PongMessage
	Ping                  *PingMessage
	IdleStatus            *IdleStatusMessage
	CallRequest           *CallRequestMessage
	CallEnd               *CallEndMessage
	CalleeOffline         *CalleeOfflineMessage
	IncomingCall          *IncomingCallMessage
	AcceptCallMessage     *AcceptCallMessage
	RejectCallMessage     *RejectCallMessage
	IncomingCallHandled   *IncomingCallHandledMessage
	CallTokensMessage     *CallTokensMessage
	TeammateOnlineMessage *TeammateOnlineMessage
	PresenceChanged       *PresenceChangedMessage
	PresenceCheck         *PresenceCheckMessage
	PresenceAck           *PresenceAckMessage
	Error                 *ErrorMessage
	InviteRequest         *InviteRequestMessage
	IncomingInvite        *IncomingInviteMessage
	InviteAcceptMessage   *InviteAcceptMessage
	InviteRejectMessage   *InviteRejectMessage
	InviteCancelMessage   *InviteCancelMessage
	JoinRequest           *JoinRequestMessage
	IncomingJoinRequest   *IncomingJoinRequestMessage
	JoinRequestAccept     *JoinRequestAcceptMessage
	JoinRequestReject     *JoinRequestRejectMessage
	JoinRequestCancel     *JoinRequestCancelMessage
	MissedCallsChanged    *MissedCallsChangedMessage
}

// ParseMessage parses a raw message into a ParsedMessage
func ParseMessage(data []byte) (*ParsedMessage, error) {
	var base BaseMessage
	if err := json.Unmarshal(data, &base); err != nil {
		return nil, fmt.Errorf("failed to parse base message: %w", err)
	}

	parsed := &ParsedMessage{}

	switch base.Type {
	case MessageTypeCallRequest:
		var msg CallRequestMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.CallRequest = &msg
	case MessageTypeIncomingCall:
		var msg IncomingCallMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.IncomingCall = &msg
	case MessageTypeCalleeOffline:
		var msg CalleeOfflineMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.CalleeOffline = &msg
	case MessageTypeCallReject:
		var msg RejectCallMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.RejectCallMessage = &msg
	case MessageTypeIncomingCallHandled:
		var msg IncomingCallHandledMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.IncomingCallHandled = &msg
	case MessageTypeMissedCallsChanged:
		var msg MissedCallsChangedMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.MissedCallsChanged = &msg
	case MessageTypeCallAccept:
		var msg AcceptCallMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.AcceptCallMessage = &msg
	case MessageTypeNewCallTokens:
		var msg CallTokensMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.CallTokensMessage = &msg
	case MessageTypeCallEnd:
		var msg CallEndMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.CallEnd = &msg
	case MessageTypePing:
		var msg PingMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.Ping = &msg
	case MessageTypeIdleStatus:
		var msg IdleStatusMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.IdleStatus = &msg
	case MessageTypeTeammateOnline:
		var msg TeammateOnlineMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.TeammateOnlineMessage = &msg
	case MessageTypePresenceChanged:
		var msg PresenceChangedMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.PresenceChanged = &msg
	case MessageTypePresenceCheck:
		var msg PresenceCheckMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.PresenceCheck = &msg
	case MessageTypePresenceAck:
		var msg PresenceAckMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.PresenceAck = &msg
	case MessageTypeInviteRequest:
		var msg InviteRequestMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.InviteRequest = &msg
	case MessageTypeIncomingInvite:
		var msg IncomingInviteMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.IncomingInvite = &msg
	case MessageTypeInviteAccept:
		var msg InviteAcceptMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.InviteAcceptMessage = &msg
	case MessageTypeInviteReject:
		var msg InviteRejectMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.InviteRejectMessage = &msg
	case MessageTypeInviteCancel:
		var msg InviteCancelMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.InviteCancelMessage = &msg
	case MessageTypeJoinRequest:
		var msg JoinRequestMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.JoinRequest = &msg
	case MessageTypeIncomingJoinRequest:
		var msg IncomingJoinRequestMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.IncomingJoinRequest = &msg
	case MessageTypeJoinRequestAccept:
		var msg JoinRequestAcceptMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.JoinRequestAccept = &msg
	case MessageTypeJoinRequestReject:
		var msg JoinRequestRejectMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.JoinRequestReject = &msg
	case MessageTypeJoinRequestCancel:
		var msg JoinRequestCancelMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			return nil, err
		}
		parsed.JoinRequestCancel = &msg
	}

	return parsed, nil
}

// Helper functions to create typed messages

// NewSuccessMessage creates a new success message
func NewSuccessMessage(message string) SuccessMessage {
	return SuccessMessage{
		Type: MessageTypeSuccess,
		Payload: SuccessPayload{
			Message: message,
		},
	}
}

// NewCallRequestMessage creates a new call request message
func NewCallRequestMessage(calleeID string) CallRequestMessage {
	return CallRequestMessage{
		Type: MessageTypeCallRequest,
		Payload: CallRequestPayload{
			CalleeID: calleeID,
		},
	}
}

// NewCallEndMessage creates a new call end message
func NewCallEndMessage(callID string) CallEndMessage {
	return CallEndMessage{
		Type: MessageTypeCallEnd,
		Payload: CallEndPayload{
			ParticipantID: callID,
		},
	}
}

func NewIncomingCallMessage(callerID string, initiatedAt int64) IncomingCallMessage {
	return IncomingCallMessage{
		Type: MessageTypeIncomingCall,
		Payload: IncomingCallPayload{
			CallerID:    callerID,
			InitiatedAt: &initiatedAt,
		},
	}
}

func NewIncomingInviteMessage(inviterID, inviteID string, initiatedAt int64) IncomingInviteMessage {
	return IncomingInviteMessage{
		Type: MessageTypeIncomingInvite,
		Payload: IncomingInvitePayload{
			InviterID:   inviterID,
			InviteID:    inviteID,
			InitiatedAt: &initiatedAt,
		},
	}
}

func NewErrorMessage(err string) ErrorMessage {
	return ErrorMessage{
		Type: MessageTypeError,
		Payload: ErrorPayload{
			Error: err,
		},
	}
}

func NewCallTokens(tokens livekitutil.LivekitTokenSet) CallTokensMessage {
	return CallTokensMessage{
		Type: MessageTypeNewCallTokens,
		Payload: struct{ livekitutil.LivekitTokenSet }{
			LivekitTokenSet: tokens,
		},
	}
}

// NewPongMessage creates a new pong message
func NewPongMessage() PongMessage {
	return PongMessage{
		Type: MessageTypePong,
		Payload: PongPayload{
			Message: "pong",
		},
	}
}

// MessageHandler defines a type for message handling functions
type MessageHandler func(message *ParsedMessage) error

// NewTeammateOnlineMessage creates a new teammate online message
func NewTeammateOnlineMessage(teammateID string) TeammateOnlineMessage {
	return TeammateOnlineMessage{
		Type: MessageTypeTeammateOnline,
		Payload: TeammateOnlinePayload{
			TeammateID: teammateID,
		},
	}
}

// NewRejectCallMessage creates a new reject call message
func NewRejectCallMessage(calleeID, reason string) RejectCallMessage {
	return RejectCallMessage{
		Type: MessageTypeCallReject,
		Payload: struct {
			CallerID     string `json:"caller_id" validate:"required"`
			RejectReason string `json:"reject_reason,omitempty" validate:"omitempty,oneof=in-call rejected trial-ended already-calling"`
		}{
			CallerID:     calleeID,
			RejectReason: reason,
		},
	}
}
