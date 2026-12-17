package handlers

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"hopp-backend/internal/common"
	"hopp-backend/internal/livekitutil"
	"hopp-backend/internal/messages"
	"hopp-backend/internal/models"
	"hopp-backend/internal/notifications"
	"hopp-backend/internal/redisutil"
	"net/http"
	"strconv"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/websocket"
	"github.com/labstack/echo/v4"
	"github.com/redis/go-redis/v9"
)

// https://github.com/gorilla/websocket/blob/main/examples/chat/client.go#L35
var wsUpgrader = websocket.Upgrader{
	ReadBufferSize:  1024,
	WriteBufferSize: 1024,
}

func init() {
	// Allow all origins
	wsUpgrader.CheckOrigin = func(r *http.Request) bool {
		return true
	}
}

// wsWriteTimeout bounds a write to a client that stopped reading, so it can't
// hold the connection's write lock forever.
const wsWriteTimeout = 10 * time.Second

// lockedConn is a websocket that the read loop (pongs, answers to call
// requests) and the Redis loop (forwarded messages) both write to: gorilla's
// connections take one writer at a time.
type lockedConn struct {
	*websocket.Conn
	mu sync.Mutex
}

func (c *lockedConn) WriteMessage(messageType int, data []byte) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	_ = c.SetWriteDeadline(time.Now().Add(wsWriteTimeout))
	return c.Conn.WriteMessage(messageType, data)
}

func CreateWSHandler(server *common.ServerState) echo.HandlerFunc {
	return func(c echo.Context) error {
		conn, err := wsUpgrader.Upgrade(c.Response(), c.Request(), nil)
		if err != nil {
			return err
		}
		defer conn.Close()
		ws := &lockedConn{Conn: conn}

		// Kill the connections after 2 heartbeats (30 seconds for old apps)
		// TODO: Modify after most users are upgraded to >1.0.15
		const wsReadTimeout = 65 * time.Second
		_ = ws.SetReadDeadline(time.Now().Add(wsReadTimeout))

		// Get user from context
		email, err := server.JwtIssuer.GetUserEmail(c)
		if err != nil {
			return err
		}

		user, err := models.GetUserProfileByEmail(server.DB, email)
		if err != nil {
			return err
		}

		// Create a cancellable context that will be used to cleanup resources
		ctx, cancel := context.WithCancel(c.Request().Context())
		defer cancel()

		// The iPhone app says it's one; anything else (the 1.3 desktop app
		// among them) is at the user's computer.
		iPhone := c.QueryParam("device") == "iphone"
		device := "desktop"
		if iPhone {
			device = "iphone"
		}
		deviceChannel := redisutil.GetUserDesktopChannel(user.ID)
		if iPhone {
			deviceChannel = redisutil.GetUserPhoneChannel(user.ID)
		}

		// Subscribe to Redis channel for user updates, and to the one that
		// tells teammates which device of theirs is connected.
		pubsub := server.Redis.Subscribe(ctx, user.GetRedisChannel(), deviceChannel)
		if !iPhone {
			// A desktop app says again whether it's idle, right after
			// connecting. Whatever is left from before (the server went down
			// without clearing it) would keep them away.
			if err := server.Redis.Del(ctx, redisutil.GetUserIdleKey(user.ID)).Err(); err != nil {
				c.Logger().Errorf("Error clearing idle status: %v", err)
			}
		}
		defer func() {
			pubsub.Close()
			cancel()
			if !iPhone {
				// Idle only means something while connected; the app reports it again on reconnect.
				if err := server.Redis.Del(context.Background(), redisutil.GetUserIdleKey(user.ID)).Err(); err != nil {
					c.Logger().Errorf("Error clearing idle status: %v", err)
				}
			}
			// Teammates see them go now, not at their next poll.
			broadcastPresenceChanged(c, server, user.ID)
		}()

		// Successful connection message
		success := messages.NewSuccessMessage("Successful connection for user: " + user.FirstName)

		s, err := json.Marshal(success)
		if err != nil {
			c.Logger().Error(err)
		}
		err = ws.WriteMessage(websocket.TextMessage, s)
		if err != nil {
			c.Logger().Errorf("Error writing initial websocket message: %v", err)
			return err
		}

		// A teammate may be ringing us already: an iPhone that a push woke
		// connects to answer it.
		replayPendingCalls(c, server, ws, user.ID)

		// Use done channel to signal when the connection is closed
		done := make(chan struct{})

		// Send user online message to teammates on connection
		teammates, err := user.GetTeammates(server.DB)
		if err != nil {
			c.Logger().Error(err)
		} else {
			for _, teammate := range teammates {
				// Check if teammate is online
				channels, err := server.Redis.PubSubChannels(ctx, redisutil.GetUserChannel(teammate.ID)).Result()
				if err != nil {
					c.Logger().Error(err)
					continue
				}
				if len(channels) > 0 {
					c.Logger().Info("Notify teammate: ", teammate.ID, " that user: ", user.ID, " is online")
					publishTeammateOnlineMessage(c, server, user.ID, teammate.ID)
				}
			}
		}

		// Websocket read loop
		go func() {
			defer func() {
				close(done)
				cancel() // Cancel context when websocket closes
			}()
			for {
				messageType, msg, err := ws.ReadMessage()
				if err != nil {
					if websocket.IsCloseError(err, websocket.CloseGoingAway, websocket.CloseAbnormalClosure, websocket.CloseNoStatusReceived) {
						c.Logger().Debug("WebSocket connection closed normally")
					} else {
						c.Logger().Errorf("WebSocket read error: %v (user: %s)", err, user.ID)
					}
					done <- struct{}{}
					return
				}

				if messageType != websocket.TextMessage {
					c.Logger().Warn("Received non-text message in websocket")
					continue
				}

				parsedMessage, err := messages.ParseMessage(msg)
				if err != nil {
					sendWSErrorMessage(ws, err.Error())
					continue
				}

				switch {
				case parsedMessage.CallRequest != nil:
					// Handle call request
					c.Logger().Info("Received call request")
					initiateCall(c, server, ws, pubsub, user.ID, parsedMessage.CallRequest.Payload.CalleeID)
				case parsedMessage.AcceptCallMessage != nil:
					// Handle call accept
					c.Logger().Info("Accepting call")
					acceptCall(c, server, user.ID, device, *parsedMessage.AcceptCallMessage)
				case parsedMessage.RejectCallMessage != nil:
					// Handle call end
					c.Logger().Info("Rejecting call")
					rejectCall(c, server, user.ID, *parsedMessage.RejectCallMessage)
				case parsedMessage.CallEnd != nil:
					// Handle call end
					c.Logger().Info("Ending call")
					endCall(c, server, user.ID, *parsedMessage.CallEnd)
				case parsedMessage.Ping != nil:
					// Handle ping message
					// Reset the read deadline
					_ = ws.SetReadDeadline(time.Now().Add(wsReadTimeout))
					c.Logger().Debugf("Received ping from user: %s", user.ID)
					pong := messages.NewPongMessage()
					pongJSON, err := json.Marshal(pong)
					if err != nil {
						c.Logger().Error(err)
						return
					}
					err = ws.WriteMessage(websocket.TextMessage, pongJSON)
					if err != nil {
						c.Logger().Error(err)
						return
					}
				case parsedMessage.IdleStatus != nil:
					// Away from the computer: the iPhone app has no say.
					if iPhone {
						continue
					}
					payload := parsedMessage.IdleStatus.Payload
					if err := setIdleStatus(server.Redis, user.ID, payload.Idle, payload.Since); err != nil {
						c.Logger().Errorf("Error setting idle status for user %s: %v", user.ID, err)
					}
					broadcastPresenceChanged(c, server, user.ID)
				case parsedMessage.TeammateOnlineMessage != nil:
					// Handle user online message
					c.Logger().Info("Received user online message ", parsedMessage.TeammateOnlineMessage.Payload.TeammateID, " ", user.ID)
					publishTeammateOnlineMessage(c, server, user.ID, parsedMessage.TeammateOnlineMessage.Payload.TeammateID)
				case parsedMessage.PresenceAck != nil:
					// Client confirmed (or denied) presence in a candidate room
					handlePresenceAck(c, server, user.ID, *parsedMessage.PresenceAck)
				case parsedMessage.InviteRequest != nil:
					// Handle invite request (user in a call invites another user)
					c.Logger().Info("Received invite request")
					initiateInvite(c, server, ws, user.ID, parsedMessage.InviteRequest.Payload.InviteeID, parsedMessage.InviteRequest.Payload.InviteID)
				case parsedMessage.InviteAcceptMessage != nil:
					// Handle invite accept — forward to inviter
					c.Logger().Info("Accepting invite")
					acceptInvite(c, server, user.ID, *parsedMessage.InviteAcceptMessage)
				case parsedMessage.InviteRejectMessage != nil:
					// Handle invite reject — forward to inviter
					c.Logger().Info("Rejecting invite")
					rejectInvite(c, server, user.ID, *parsedMessage.InviteRejectMessage)
				case parsedMessage.InviteCancelMessage != nil:
					cancelInvite(c, server, user.ID, *parsedMessage.InviteCancelMessage)
				case parsedMessage.JoinRequest != nil:
					c.Logger().Info("Received join request")
					initiateJoinRequest(c, server, ws, user.ID, *parsedMessage.JoinRequest)
				case parsedMessage.JoinRequestAccept != nil:
					answerJoinRequest(c, server, user.ID, parsedMessage.JoinRequestAccept.Payload, true)
				case parsedMessage.JoinRequestReject != nil:
					answerJoinRequest(c, server, user.ID, parsedMessage.JoinRequestReject.Payload, false)
				case parsedMessage.JoinRequestCancel != nil:
					cancelJoinRequest(c, server, user.ID, parsedMessage.JoinRequestCancel.Payload)
				default:
					c.Logger().Warn("Unknown message type")
				}

			}
		}()

		// Redis message loop
		go func() {
			defer cancel() // Ensure context is cancelled if this goroutine exits first
			for {
				select {
				case <-ctx.Done():
					return
				case <-done:
					c.Logger().Warnf("Redis subscription closed for user: %s\n", user.FirstName)
					return
				default:
					msg, err := pubsub.ReceiveMessage(ctx)
					if err != nil {
						select {
						case <-ctx.Done():
							// Context was cancelled, this is normal shutdown
							return
						default:
							if err == redis.ErrClosed {
								done <- struct{}{}
								return
							}
							// Only log truly unexpected errors
							if err.Error() != "use of closed network connection" {
								c.Logger().Error("Unexpected Redis error: ", err)
							}
							done <- struct{}{}
							return
						}
					}

					parsedMessage, err := messages.ParseMessage([]byte(msg.Payload))
					if err != nil {
						c.Logger().Error(err)
						continue
					}

					switch {
					case parsedMessage.CallEnd != nil,
						parsedMessage.IncomingCall != nil,
						parsedMessage.RejectCallMessage != nil,
						parsedMessage.IncomingCallHandled != nil,
						parsedMessage.MissedCallsChanged != nil,
						parsedMessage.AcceptCallMessage != nil,
						parsedMessage.CallTokensMessage != nil,
						parsedMessage.TeammateOnlineMessage != nil,
						parsedMessage.PresenceChanged != nil,
						parsedMessage.PresenceCheck != nil,
						parsedMessage.IncomingInvite != nil,
						parsedMessage.InviteAcceptMessage != nil,
						parsedMessage.InviteRejectMessage != nil,
						parsedMessage.InviteCancelMessage != nil,
						parsedMessage.IncomingJoinRequest != nil,
						parsedMessage.JoinRequestAccept != nil,
						parsedMessage.JoinRequestReject != nil,
						parsedMessage.JoinRequestCancel != nil:
						var base messages.BaseMessage
						if err := json.Unmarshal([]byte(msg.Payload), &base); err != nil {
							c.Logger().Error("Invalid Redis message:", err)
							continue
						}
						c.Logger().Infof("Forwarding WebSocket message type=%s", base.Type)
						if err := ws.WriteMessage(websocket.TextMessage, []byte(msg.Payload)); err != nil {
							c.Logger().Error(err)
						}
					default:
						c.Logger().Warn("Unknown message type")
					}
				}
			}
		}()

		// Wait for connection to close
		<-done

		return nil
	}
}

// replayPendingCalls rings a device that connects while a teammate is
// ringing the user: an iPhone a push just woke, a computer back from sleep.
func replayPendingCalls(ctx echo.Context, s *common.ServerState, ws *lockedConn, userID string) {
	rdbCtx := context.Background()
	iter := s.Redis.Scan(rdbCtx, 0, "call:pending:*"+userID+"*", 100).Iterator()
	for iter.Next(rdbCtx) {
		key := iter.Val()
		callerID, err := s.Redis.Get(rdbCtx, key).Result()
		if err != nil || callerID == userID || key != dedupeCallKey(callerID, userID) {
			continue
		}
		startedAt := time.Now()
		if ttl, err := s.Redis.TTL(rdbCtx, key).Result(); err == nil && ttl > 0 {
			startedAt = startedAt.Add(ttl - callDedupeTTL)
		}
		msg, err := json.Marshal(messages.NewIncomingCallMessage(callerID, startedAt.Unix()))
		if err != nil {
			continue
		}
		ctx.Logger().Infof("Replaying %s's call to %s, who just connected", callerID, userID)
		if err := ws.WriteMessage(websocket.TextMessage, msg); err != nil {
			ctx.Logger().Error("Error replaying a call: ", err)
			return
		}
	}
	if err := iter.Err(); err != nil {
		ctx.Logger().Error("Error looking for ringing calls: ", err)
	}
}

func sendWSErrorMessage(ws *lockedConn, message string) {
	msg := messages.NewErrorMessage(message)
	msgJSON, err := json.Marshal(msg)
	if err != nil {
		return
	}
	ws.WriteMessage(websocket.TextMessage, msgJSON)
}

func sendCalleeOfflineMessage(ctx echo.Context, ws *lockedConn, calleeID string) {
	msg := messages.NewCalleeOfflineMessage(calleeID)
	msgJSON, err := json.Marshal(msg)
	if err != nil {
		ctx.Logger().Error("Error marshalling callee offline message: ", err)
		return
	}
	ws.WriteMessage(websocket.TextMessage, msgJSON)
}

// callDedupeTTL is how long a call rings at most: the apps give up after a
// minute. Answers after that find no call (consumePendingCall).
const callDedupeTTL = 65 * time.Second

func dedupeCallKey(a, b string) string {
	if a < b {
		return "call:pending:" + a + ":" + b
	}
	return "call:pending:" + b + ":" + a
}

// consumePendingCall releases the dedupe slot and reports whether callerID
// really did ring calleeID. The dedupe key is symmetric, so the stored value is
// what preserves direction: an accept naming a caller that never rang finds no
// match. Redis errors count as no match, so a call can never be accepted
// without a pending record.
func consumePendingCall(ctx context.Context, rdb *redis.Client, callerID, calleeID string) bool {
	pendingCallerID, err := rdb.GetDel(ctx, dedupeCallKey(callerID, calleeID)).Result()
	return err == nil && pendingCallerID == callerID
}

func initiateCall(ctx echo.Context, s *common.ServerState, ws *lockedConn, rdb *redis.PubSub, callerId, calleeID string) {
	rdbCtx := context.Background()
	calleeChannelID := redisutil.GetUserChannel(calleeID)
	dedupeKey := dedupeCallKey(callerId, calleeID)

	// Dedupe: prevent duplicate/glare call requests within ringing window.
	// Symmetric key: pending A->B also blocks B->A. The value records who rang,
	// so only the callee of this call can accept it.
	acquired, err := s.Redis.SetNX(rdbCtx, dedupeKey, callerId, callDedupeTTL).Result()
	if err != nil {
		// Fail closed: acceptCall requires this record, so ringing the callee
		// without it would produce a call that can never be accepted.
		ctx.Logger().Error("dedupe SETNX error: ", err)
		sendWSErrorMessage(ws, "Call service temporarily unavailable")
		return
	}

	if !acquired {
		ctx.Logger().Warn("Duplicate call dropped: ", callerId, " -> ", calleeID)
		msg := messages.NewRejectCallMessage(calleeID, "already-calling")
		msgJSON, mErr := json.Marshal(msg)
		if mErr != nil {
			ctx.Logger().Error(mErr)
			return
		}
		ws.WriteMessage(websocket.TextMessage, msgJSON)
		return
	}

	// Check if the caller's team is in trial or paid tier
	caller, err := models.GetUserByID(s.DB, callerId)
	if err != nil {
		ctx.Logger().Error("Error getting caller: ", err)
		s.Redis.Del(rdbCtx, dedupeKey)
		sendWSErrorMessage(ws, "Failed to get caller information")
		return
	}

	// Only teammates may ring each other. Answer as if the callee were offline
	// so the caller cannot probe for users outside its own team.
	callee, err := models.GetUserByID(s.DB, calleeID)
	if err != nil || !sameTeam(caller.TeamID, callee.TeamID) {
		ctx.Logger().Warn("Blocked call to non-teammate: ", callerId, " -> ", calleeID)
		s.Redis.Del(rdbCtx, dedupeKey)
		sendCalleeOfflineMessage(ctx, ws, calleeID)
		return
	}

	// Check if caller has access (paid or active trial)
	hasAccess, err := checkUserHasAccess(s.DB, &caller.UserProfile, s.Config.IsStripeEnabled())
	if err != nil {
		ctx.Logger().Error("Error getting caller subscription: ", err)
		s.Redis.Del(rdbCtx, dedupeKey)
		sendWSErrorMessage(ws, "Failed to check subscription status")
		return
	}

	if !hasAccess {
		ctx.Logger().Warn("Caller does not have active subscription or trial: ", callerId)
		s.Redis.Del(rdbCtx, dedupeKey)
		msg := messages.NewRejectCallMessage(calleeID, "trial-ended")
		msgJSON, err := json.Marshal(msg)
		if err != nil {
			ctx.Logger().Error("Error marshalling reject message: ", err)
			return
		}
		ws.WriteMessage(websocket.TextMessage, msgJSON)
		_ = notifications.SendTelegramNotification(fmt.Sprintf("Unsubscribed user %s tried to call", caller.ID), s.Config)
		return
	}

	// The callee's iPhones ring through a push, besides the apps that are
	// connected now.
	phones := calleePhones(ctx, s, calleeID)

	msg := messages.NewIncomingCallMessage(callerId, time.Now().Unix())
	msgJSON, err := json.Marshal(msg)
	if err != nil {
		ctx.Logger().Error(err)
		s.Redis.Del(rdbCtx, dedupeKey)
		return
	}

	receivers, err := s.Redis.Publish(rdbCtx, calleeChannelID, msgJSON).Result()
	if err != nil {
		ctx.Logger().Error("Error publishing incoming call: ", err)
		s.Redis.Del(rdbCtx, dedupeKey)
		sendWSErrorMessage(ws, "Call service temporarily unavailable")
		return
	}
	if receivers == 0 && len(phones) == 0 {
		s.Redis.Del(rdbCtx, dedupeKey)
		sendCalleeOfflineMessage(ctx, ws, calleeID)
		return
	}
	ringPhones(ctx, s, caller, phones)
	logCallStarted(ctx.Logger(), s, callerId, calleeID)
	// Calling back answers the calls they missed from the callee.
	clearMissedCalls(ctx.Logger(), s, callerId, calleeID)

	// Only now may the caller's app play the ringback tone.
	ringing, err := json.Marshal(messages.NewCallRingingMessage(calleeID))
	if err != nil {
		ctx.Logger().Error("Error marshalling call ringing message: ", err)
		return
	}
	ws.WriteMessage(websocket.TextMessage, ringing)
}

// TODO: Add a method that "forwards" messages from WS (client 1) -> Redis -> WS (client 2)
// that all it does is serialise the message and publish to the destination user's channel
func rejectCall(ctx echo.Context, s *common.ServerState, rejecterID string, message messages.RejectCallMessage) {
	// Release the dedupe slot so caller can retry without waiting for TTL.
	s.Redis.Del(context.Background(), dedupeCallKey(message.Payload.CallerID, rejecterID))

	// Publish a message to the caller
	payloadJSON, err := json.Marshal(message)
	if err != nil {
		ctx.Logger().Error(err)
		return
	}

	s.Redis.Publish(context.Background(), redisutil.GetUserChannel(message.Payload.CallerID), payloadJSON)

	// Busy in a call on another device, or an app that gave up ringing:
	// missed, on all of the callee's apps.
	outcome := models.CallDeclined
	if message.Payload.RejectReason == "in-call" {
		outcome = models.CallMissed
	}
	missed := settleRingingCall(ctx.Logger(), s, message.Payload.CallerID, rejecterID, outcome, "") == models.CallMissed
	publishIncomingCallHandled(ctx, s, rejecterID, message.Payload.CallerID, missed)
}

// publishIncomingCallHandled tells all of the callee's apps (desktop, phone)
// that one of them answered or declined the call: the others stop ringing.
// missed: nobody answered it, so they count it as missed.
func publishIncomingCallHandled(ctx echo.Context, s *common.ServerState, calleeID, callerID string, missed bool) {
	msg, err := json.Marshal(messages.NewIncomingCallHandledMessage(callerID, missed))
	if err != nil {
		ctx.Logger().Error(err)
		return
	}
	s.Redis.Publish(context.Background(), redisutil.GetUserChannel(calleeID), msg)
}

func acceptCall(ctx echo.Context, s *common.ServerState, calleeID, device string, message messages.AcceptCallMessage) {
	rdbCtx := context.Background()
	callerID := message.Payload.CallerID

	// Release the dedupe slot — call moving from "pending" to "in progress".
	// Only the callee that was actually rung can do this, so an accept for a
	// call that was never placed mints no tokens.
	if !consumePendingCall(rdbCtx, s.Redis, callerID, calleeID) {
		ctx.Logger().Warn("Dropped accept without a pending call: ", calleeID, " accepting ", callerID)
		return
	}

	caller, err := models.GetUserByID(s.DB, callerID)
	if err != nil {
		ctx.Logger().Error(err)
		sendCommonErrorMessage(s, "Failed to get caller", callerID, calleeID)
		return
	}

	callee, err := models.GetUserByID(s.DB, calleeID)
	if err != nil {
		ctx.Logger().Error(err)
		sendCommonErrorMessage(s, "Failed to get callee", callerID, calleeID)
		return
	}

	if !sameTeam(caller.TeamID, callee.TeamID) {
		ctx.Logger().Warn("Blocked call accept between non-teammates: ", calleeID, " accepting ", callerID)
		return
	}

	// Publish a message to the caller for acceptance
	payloadJSON, err := json.Marshal(message)
	if err != nil {
		ctx.Logger().Error(err)
		return
	}
	s.Redis.Publish(rdbCtx, redisutil.GetUserChannel(callerID), payloadJSON)
	publishIncomingCallHandled(ctx, s, calleeID, callerID, false)
	settleRingingCall(ctx.Logger(), s, callerID, calleeID, models.CallAnswered, device)
	// Talking answers the calls either missed from the other.
	clearMissedCalls(ctx.Logger(), s, calleeID, callerID)
	clearMissedCalls(ctx.Logger(), s, callerID, calleeID)

	// Next steps after accepting call
	// 1. Create a room with the two participants
	// 2. Create 6 tokens, 2 for each participant per video+data stream, audio stream, and camera stream
	// 3. Send the tokens to the participants
	roomName := uuid.New().String()
	ctx.Logger().Info("Creating room: ", roomName, " for users ", callerID, " ", calleeID)

	calleeTokens, err := generateLiveKitTokens(s, roomName, &callee.UserProfile)
	if err != nil {
		ctx.Logger().Error(err)
		sendCommonErrorMessage(s, "Failed to generate callee tokens", callerID, calleeID)
		return
	}

	callerTokens, err := generateLiveKitTokens(s, roomName, &caller.UserProfile)
	if err != nil {
		ctx.Logger().Error(err)
		sendCommonErrorMessage(s, "Failed to generate caller tokens", callerID, calleeID)
		return
	}

	// Publish a message to the caller and the callee
	// with their tokens
	calleeMsg := messages.NewCallTokens(livekitutil.LivekitTokenSet{
		AudioToken:  calleeTokens.AudioToken,
		VideoToken:  calleeTokens.VideoToken,
		CameraToken: calleeTokens.CameraToken,
		Participant: callerID,
	})
	calleeMsgJSON, err := json.Marshal(calleeMsg)
	if err != nil {
		ctx.Logger().Error(err)
		return
	}

	callerMsg := messages.NewCallTokens(livekitutil.LivekitTokenSet{
		AudioToken:  callerTokens.AudioToken,
		VideoToken:  callerTokens.VideoToken,
		CameraToken: callerTokens.CameraToken,
		Participant: calleeID,
	})
	callerMsgJSON, err := json.Marshal(callerMsg)
	if err != nil {
		ctx.Logger().Error(err)
		return
	}

	// Publish the LiveKit tokens to the caller and the callee
	s.Redis.Publish(rdbCtx, redisutil.GetUserChannel(callerID), callerMsgJSON)
	s.Redis.Publish(rdbCtx, redisutil.GetUserChannel(calleeID), calleeMsgJSON)

	if s.CallState != nil {
		ctx.Logger().Infof("callstate: AddCallRoom callerID=%s calleeID=%s room=%s", callerID, calleeID, roomName)
		// Ad-hoc 1:1 call with empty display name
		if _, err := s.CallState.AddCallRoom(context.Background(), roomName, []string{callerID, calleeID}, ""); err != nil {
			ctx.Logger().Warnf("callstate.AddCallRoom error: %v", err)
		}
	}

	broadcastPresenceChanged(ctx, s, callerID)

	_ = notifications.SendTelegramNotification(fmt.Sprintf("Call started: %s -> %s", caller.ID, callee.ID), s.Config)
}

func sendCommonErrorMessage(s *common.ServerState, err string, userIDs ...string) {
	for _, userID := range userIDs {
		msg := messages.NewErrorMessage(err)
		msgJSON, err := json.Marshal(msg)
		if err != nil {
			return
		}
		s.Redis.Publish(context.Background(), redisutil.GetUserChannel(userID), msgJSON)
	}
}

// endCall takes the user out of their call, or out of the room they're in
// (which has no participant_id: there's no one to hang up on).
func endCall(ctx echo.Context, s *common.ServerState, userID string, message messages.CallEndMessage) {
	if message.Payload.ParticipantID != "" {
		// Release the dedupe lock so either party can call again immediately.
		s.Redis.Del(context.Background(), dedupeCallKey(userID, message.Payload.ParticipantID))
		// The caller gave up while it rang: the callee missed it.
		settleRingingCall(ctx.Logger(), s, userID, message.Payload.ParticipantID, models.CallMissed, "")
	}

	// The peer to notify that the call ended. During ringing this is the only
	// signal the callee gets; for active calls it's recomputed below.
	notifyPeerID := message.Payload.ParticipantID

	if s.CallState != nil {
		ctx.Logger().Infof("callstate: RemoveUser userID=%s", userID)
		roomName, remainingPeers, isNamedRoom, err := s.CallState.RemoveUser(context.Background(), userID)
		if err != nil {
			ctx.Logger().Warnf("callstate.RemoveUser error: %v", err)
		}
		ctx.Logger().Infof("callstate: RemoveUser room=%s remainingPeers=%v isNamedRoom=%v", roomName, remainingPeers, isNamedRoom)

		// Caller is in an active ad-hoc 1:1 room: collapse it and notify the
		// remaining peer (existing behavior).
		if roomName != "" && !isNamedRoom && len(remainingPeers) == 1 {
			s.CallState.RemoveUser(context.Background(), remainingPeers[0])
			notifyPeerID = remainingPeers[0]
		} else if roomName != "" {
			// Named room or >1 peers remaining: do NOT broadcast call_end.
			notifyPeerID = ""
		}
	}

	if notifyPeerID != "" {
		endMsg := messages.NewCallEndMessage(userID)
		endMsgJSON, mErr := json.Marshal(endMsg)
		if mErr == nil {
			s.Redis.Publish(context.Background(), redisutil.GetUserChannel(notifyPeerID), endMsgJSON)
		}
	}

	broadcastPresenceChanged(ctx, s, userID)
}

// handlePresenceAck materializes a candidate room into the snapshot when a
// client confirms it is in the call (any-one ACK validates the whole room).
func handlePresenceAck(ctx echo.Context, s *common.ServerState, userID string, msg messages.PresenceAckMessage) {
	if s.CallState == nil {
		return
	}
	room := msg.Payload.Room
	if !msg.Payload.InCall {
		// Leave the pending guard to expire; the next sweep re-pings if still live.
		ctx.Logger().Debugf("callstate: presence_ack in_call=false userID=%s room=%s", userID, room)
		return
	}

	bgCtx := context.Background()
	members, err := s.CallState.GetPending(bgCtx, room)
	if err != nil {
		ctx.Logger().Warnf("callstate: GetPending error room=%s: %v", room, err)
		return
	}
	// Ensure the acking user is included even if the pending list raced.
	members = append(members, userID)

	changed, err := s.CallState.MaterializeRoom(bgCtx, room, members)
	if err != nil {
		ctx.Logger().Warnf("callstate: MaterializeRoom error room=%s: %v", room, err)
		return
	}
	if err := s.CallState.ClearPending(bgCtx, room); err != nil {
		ctx.Logger().Warnf("callstate: ClearPending error room=%s: %v", room, err)
	}
	if changed {
		ctx.Logger().Infof("callstate: materialized room=%s via ACK from userID=%s", room, userID)
		broadcastPresenceChanged(ctx, s, userID)
	}
}

func broadcastPresenceChanged(ctx echo.Context, s *common.ServerState, userID string) {
	bgCtx := context.Background()

	user, err := models.GetUserByID(s.DB, userID)
	if err != nil {
		ctx.Logger().Warnf("broadcastPresenceChanged: failed to get user %s: %v", userID, err)
		return
	}

	teammates, err := user.GetTeammates(s.DB)
	if err != nil {
		ctx.Logger().Warnf("broadcastPresenceChanged: failed to get teammates for %s: %v", userID, err)
		return
	}

	msg := messages.NewPresenceChangedMessage()
	msgJSON, err := json.Marshal(msg)
	if err != nil {
		ctx.Logger().Error(err)
		return
	}

	s.Redis.Publish(bgCtx, redisutil.GetUserChannel(userID), msgJSON)

	for _, teammate := range teammates {
		channels, chErr := s.Redis.PubSubChannels(bgCtx, redisutil.GetUserChannel(teammate.ID)).Result()
		if chErr != nil {
			ctx.Logger().Warnf("broadcastPresenceChanged: PubSubChannels error for %s: %v", teammate.ID, chErr)
			continue
		}
		if len(channels) > 0 {
			s.Redis.Publish(bgCtx, redisutil.GetUserChannel(teammate.ID), msgJSON)
		}
	}
}

func publishTeammateOnlineMessage(ctx echo.Context, s *common.ServerState, userID, teammateID string) {
	// Ping the teammate that user is online
	msg := messages.NewTeammateOnlineMessage(userID)
	msgJSON, err := json.Marshal(msg)
	if err != nil {
		ctx.Logger().Error(err)
		return
	}

	s.Redis.Publish(context.Background(), redisutil.GetUserChannel(teammateID), msgJSON)
}

// initiateInvite is sent by a user already in a call/room to invite another
// user to join. It verifies the inviter is in an active room, checks the
// invitee is online and a teammate, then forwards an incoming_invite to the
// invitee.
func initiateInvite(ctx echo.Context, s *common.ServerState, ws *lockedConn, inviterID, inviteeID, inviteID string) {
	rdbCtx := context.Background()
	inviteeChannelID := redisutil.GetUserChannel(inviteeID)

	// Inviter must be in an active call/room
	if s.CallState == nil {
		sendWSErrorMessage(ws, "Call service unavailable")
		return
	}
	roomName, found, err := s.CallState.GetUserRoom(rdbCtx, inviterID)
	if err != nil || !found || roomName == "" {
		ctx.Logger().Warnf("initiateInvite: inviter %s has no active room", inviterID)
		sendWSErrorMessage(ws, "You are not in a call")
		return
	}

	// Fetch inviter + invitee and verify same team
	inviter, err := models.GetUserByID(s.DB, inviterID)
	if err != nil {
		ctx.Logger().Error("initiateInvite: error getting inviter: ", err)
		sendWSErrorMessage(ws, "Failed to get inviter information")
		return
	}
	invitee, err := models.GetUserByID(s.DB, inviteeID)
	if err != nil || !sameTeam(inviter.TeamID, invitee.TeamID) {
		ctx.Logger().Warn("initiateInvite: blocked invite to non-teammate: ", inviterID, " -> ", inviteeID)
		sendCalleeOfflineMessage(ctx, ws, inviteeID)
		return
	}

	// Check invitee is online
	channels, err := s.Redis.PubSubChannels(rdbCtx, inviteeChannelID).Result()
	if err != nil {
		ctx.Logger().Error("initiateInvite: error getting channels: ", err)
		return
	}
	if len(channels) == 0 {
		sendCalleeOfflineMessage(ctx, ws, inviteeID)
		return
	}

	// Record the exact pending invite before publishing it. Responses and
	// cancellation fail closed unless this one-time record exists.
	if err := s.Redis.Set(rdbCtx, pendingInviteKey(inviterID, inviteeID, inviteID), "1", 2*time.Minute).Err(); err != nil {
		ctx.Logger().Error("initiateInvite: error recording pending invite: ", err)
		sendWSErrorMessage(ws, "Invite service temporarily unavailable")
		return
	}

	msg := messages.NewIncomingInviteMessage(inviterID, inviteID, time.Now().Unix())
	msgJSON, err := json.Marshal(msg)
	if err != nil {
		ctx.Logger().Error(err)
		s.Redis.Del(rdbCtx, pendingInviteKey(inviterID, inviteeID, inviteID))
		return
	}
	s.Redis.Publish(rdbCtx, inviteeChannelID, msgJSON)
}

func pendingInviteKey(inviterID, inviteeID, inviteID string) string {
	return "invite:pending:" + inviterID + ":" + inviteeID + ":" + inviteID
}

func consumePendingInvite(rdb *redis.Client, inviterID, inviteeID, inviteID string) bool {
	_, err := rdb.GetDel(context.Background(), pendingInviteKey(inviterID, inviteeID, inviteID)).Result()
	return err == nil
}

// acceptInvite forwards the invite_accept to the inviter so they get a toast.
// The invitee then calls POST /api/auth/call/join/{inviterId} directly (REST)
// to get their own tokens — no token delivery over WS for invites.
func acceptInvite(ctx echo.Context, s *common.ServerState, inviteeID string, message messages.InviteAcceptMessage) {
	if !consumePendingInvite(s.Redis, message.Payload.InviterID, inviteeID, message.Payload.InviteID) {
		ctx.Logger().Warn("Dropped accept without a matching pending invite")
		return
	}
	message.Payload.InviteeID = inviteeID
	payloadJSON, err := json.Marshal(message)
	if err != nil {
		ctx.Logger().Error(err)
		return
	}
	s.Redis.Publish(context.Background(), redisutil.GetUserChannel(message.Payload.InviterID), payloadJSON)
}

// rejectInvite forwards the invite_reject to the inviter.
func rejectInvite(ctx echo.Context, s *common.ServerState, inviteeID string, message messages.InviteRejectMessage) {
	if !consumePendingInvite(s.Redis, message.Payload.InviterID, inviteeID, message.Payload.InviteID) {
		ctx.Logger().Warn("Dropped rejection without a matching pending invite")
		return
	}
	message.Payload.InviteeID = inviteeID
	payloadJSON, err := json.Marshal(message)
	if err != nil {
		ctx.Logger().Error(err)
		return
	}
	s.Redis.Publish(context.Background(), redisutil.GetUserChannel(message.Payload.InviterID), payloadJSON)
}

func cancelInvite(ctx echo.Context, s *common.ServerState, inviterID string, message messages.InviteCancelMessage) {
	inviteeID := message.Payload.InviteeID
	if !consumePendingInvite(s.Redis, inviterID, inviteeID, message.Payload.InviteID) {
		ctx.Logger().Warn("Dropped cancellation without a matching pending invite")
		return
	}
	message.Payload.InviterID = inviterID
	message.Payload.InviteeID = ""
	payloadJSON, err := json.Marshal(message)
	if err != nil {
		ctx.Logger().Error(err)
		return
	}
	s.Redis.Publish(context.Background(), redisutil.GetUserChannel(inviteeID), payloadJSON)
}

// Join requests: someone asks to join the call a teammate is in. Everyone in
// that call is asked, and the first to answer decides. A yes tells the asker
// to join with POST /api/auth/call/join/{answerer_id}.

// joinRequestTTL outlasts the apps' own minute of asking.
const joinRequestTTL = 2 * time.Minute

func pendingJoinRequestKey(requesterID, requestID string) string {
	return "join:pending:" + requesterID + ":" + requestID
}

// recordJoinRequest keeps which call a request is for until it's answered,
// given up or expires.
func recordJoinRequest(rdb *redis.Client, requesterID, requestID, roomName string) error {
	return rdb.Set(context.Background(), pendingJoinRequestKey(requesterID, requestID), roomName, joinRequestTTL).Err()
}

// claimJoinRequest ends the pending request for someone answering from
// answererRoom, and returns its room. Only someone in that call can answer,
// and only once: a second answer, or one for a request that's over, gets false.
func claimJoinRequest(rdb *redis.Client, requesterID, requestID, answererRoom string) (string, bool) {
	ctx := context.Background()
	key := pendingJoinRequestKey(requesterID, requestID)
	roomName, err := rdb.Get(ctx, key).Result()
	if err != nil || roomName == "" || roomName != answererRoom {
		return "", false
	}
	if removed, err := rdb.Del(ctx, key).Result(); err != nil || removed == 0 {
		return "", false
	}
	return roomName, true
}

func publishToUser(s *common.ServerState, userID string, message any) {
	data, err := json.Marshal(message)
	if err != nil {
		return
	}
	s.Redis.Publish(context.Background(), redisutil.GetUserChannel(userID), data)
}

// initiateJoinRequest asks everyone in targetID's call to let requesterID in.
// The asker hears "not-in-call" when there's no such call to join.
func initiateJoinRequest(ctx echo.Context, s *common.ServerState, ws *lockedConn, requesterID string, message messages.JoinRequestMessage) {
	rdbCtx := context.Background()
	targetID, requestID := message.Payload.TargetID, message.Payload.RequestID
	notInCall := func() {
		data, err := json.Marshal(messages.NewJoinRequestRejectMessage(requestID, "", messages.JoinRejectNotInCall))
		if err == nil {
			ws.WriteMessage(websocket.TextMessage, data)
		}
	}
	if s.CallState == nil || targetID == "" || requestID == "" || targetID == requesterID {
		notInCall()
		return
	}
	requester, err := models.GetUserByID(s.DB, requesterID)
	if err != nil {
		ctx.Logger().Error("initiateJoinRequest: error getting requester: ", err)
		notInCall()
		return
	}
	target, err := models.GetUserByID(s.DB, targetID)
	if err != nil || !sameTeam(requester.TeamID, target.TeamID) {
		ctx.Logger().Warn("initiateJoinRequest: blocked request to join a non-teammate: ", requesterID, " -> ", targetID)
		notInCall()
		return
	}
	roomName, found, err := s.CallState.GetUserRoom(rdbCtx, targetID)
	if err != nil || !found || roomName == "" {
		notInCall()
		return
	}
	members, err := s.CallState.RoomMembers(rdbCtx, roomName)
	if err != nil {
		ctx.Logger().Warnf("initiateJoinRequest: reading the members of %s: %v", roomName, err)
	}
	asked := make([]string, 0, len(members))
	for _, member := range members {
		if member == requesterID {
			// Already in it (on another device): taking the call over doesn't need asking.
			notInCall()
			return
		}
		asked = append(asked, member)
	}
	if len(asked) == 0 {
		notInCall()
		return
	}
	if err := recordJoinRequest(s.Redis, requesterID, requestID, roomName); err != nil {
		ctx.Logger().Error("initiateJoinRequest: error recording the request: ", err)
		sendWSErrorMessage(ws, "Join requests are unavailable right now")
		return
	}
	incoming := messages.NewIncomingJoinRequestMessage(requesterID, requestID, time.Now().Unix())
	for _, member := range asked {
		publishToUser(s, member, incoming)
	}
}

// answerJoinRequest lets the asker in (or not), if answererID is in the call
// asked about and nobody answered yet; the others in it stop asking.
func answerJoinRequest(ctx echo.Context, s *common.ServerState, answererID string, payload messages.JoinRequestAnswerPayload, accept bool) {
	if s.CallState == nil {
		return
	}
	answererRoom, found, err := s.CallState.GetUserRoom(context.Background(), answererID)
	if err != nil || !found {
		ctx.Logger().Warn("Dropped an answer to a join request from someone not in a call")
		return
	}
	roomName, ok := claimJoinRequest(s.Redis, payload.RequesterID, payload.RequestID, answererRoom)
	if !ok {
		ctx.Logger().Info("Dropped an answer to a join request that's over or for another call")
		return
	}
	if accept {
		publishToUser(s, payload.RequesterID, messages.NewJoinRequestAcceptMessage(payload.RequestID, answererID))
	} else {
		publishToUser(s, payload.RequesterID,
			messages.NewJoinRequestRejectMessage(payload.RequestID, answererID, messages.JoinRejectRejected))
	}
	endJoinRequest(ctx, s, roomName, payload.RequesterID, payload.RequestID, answererID)
}

// cancelJoinRequest: the asker gives up.
func cancelJoinRequest(ctx echo.Context, s *common.ServerState, requesterID string, payload messages.JoinRequestCancelPayload) {
	roomName, err := s.Redis.GetDel(context.Background(), pendingJoinRequestKey(requesterID, payload.RequestID)).Result()
	if err != nil {
		return
	}
	endJoinRequest(ctx, s, roomName, requesterID, payload.RequestID, "")
}

// endJoinRequest tells those in the call (but `except`) to stop asking.
func endJoinRequest(ctx echo.Context, s *common.ServerState, roomName, requesterID, requestID, except string) {
	if s.CallState == nil {
		return
	}
	members, err := s.CallState.RoomMembers(context.Background(), roomName)
	if err != nil {
		ctx.Logger().Warnf("endJoinRequest: reading the members of %s: %v", roomName, err)
		return
	}
	over := messages.NewJoinRequestCancelMessage(requesterID, requestID)
	for _, member := range members {
		if member != except && member != requesterID {
			publishToUser(s, member, over)
		}
	}
}

// setIdleStatus records whether the user's desktop app reports them as idle,
// and since when (Unix seconds; 0 for now). Teammates see it on their next
// teammates poll; it's cleared when the desktop app disconnects.
func setIdleStatus(rdb *redis.Client, userID string, idle bool, since int64) error {
	key := redisutil.GetUserIdleKey(userID)
	if !idle {
		return rdb.Del(context.Background(), key).Err()
	}
	if since <= 0 || since > time.Now().Unix() {
		since = time.Now().Unix()
	}
	return rdb.Set(context.Background(), key, strconv.FormatInt(since, 10), 0).Err()
}

// idleSince reports whether the user's desktop app last said they were idle,
// and since when (Unix seconds; 0 if unknown).
func idleSince(ctx context.Context, rdb *redis.Client, userID string) (int64, bool, error) {
	value, err := rdb.Get(ctx, redisutil.GetUserIdleKey(userID)).Result()
	if errors.Is(err, redis.Nil) {
		return 0, false, nil
	}
	if err != nil {
		return 0, false, err
	}
	// Older servers stored "1".
	since, _ := strconv.ParseInt(value, 10, 64)
	if since < 1_000_000_000 {
		since = 0
	}
	return since, true, nil
}

// fillActivity sets what a teammate is up to: connected at all (is_active,
// for older apps), at their computer (desktop), and whether a call reaches
// their iPhone (phone). pushed: the server can wake an iPhone of theirs.
func fillActivity(ctx context.Context, rdb *redis.Client, t *models.UserWithActivity, pushed bool) error {
	listened := func(channel string) (bool, error) {
		channels, err := rdb.PubSubChannels(ctx, channel).Result()
		return len(channels) > 0, err
	}
	connected, err := listened(redisutil.GetUserChannel(t.ID))
	if err != nil {
		return err
	}
	desktop, err := listened(redisutil.GetUserDesktopChannel(t.ID))
	if err != nil {
		return err
	}
	phoneOpen, err := listened(redisutil.GetUserPhoneChannel(t.ID))
	if err != nil {
		return err
	}
	since, idle, err := idleSince(ctx, rdb, t.ID)
	if err != nil {
		return err
	}

	t.IsActive = connected
	t.IsIdle = connected && idle
	t.OnPhone = !connected && pushed
	t.Phone = pushed || phoneOpen
	t.AwaySince = 0
	switch {
	case !desktop:
		t.Desktop = models.DesktopOffline
	case idle:
		t.Desktop = models.DesktopAway
		t.AwaySince = since
	default:
		t.Desktop = models.DesktopActive
	}
	return nil
}
