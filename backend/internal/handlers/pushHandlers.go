package handlers

import (
	"context"
	"encoding/hex"
	"errors"
	"net/http"
	"strings"
	"time"

	"hopp-backend/internal/common"
	"hopp-backend/internal/models"
	"hopp-backend/internal/push"

	"github.com/labstack/echo/v4"
)

// SavePushToken stores the iPhone app's VoIP push token, so an incoming
// call wakes the phone. It answers whether this server sends pushes at all
// (it needs an APNs key): without them the phone rings only while the app is
// open.
func (h *AuthHandler) SavePushToken(c echo.Context) error {
	user, isAuthenticated := h.getAuthenticatedUserFromJWT(c)
	if !isAuthenticated {
		return c.String(http.StatusUnauthorized, "Unauthorized")
	}

	var req struct {
		Token   string `json:"token"`
		Sandbox bool   `json:"sandbox"`
	}
	if err := c.Bind(&req); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	token, ok := validPushToken(req.Token)
	if !ok {
		return echo.NewHTTPError(http.StatusBadRequest, "Invalid push token")
	}
	if err := models.SavePushToken(h.DB, user.ID, token, req.Sandbox); err != nil {
		c.Logger().Error("Failed to save push token: ", err)
		return echo.NewHTTPError(http.StatusInternalServerError, "Failed to save push token")
	}
	return c.JSON(http.StatusOK, map[string]bool{"enabled": h.Push != nil})
}

// DeletePushToken forgets one of the user's phones, which signed out.
func (h *AuthHandler) DeletePushToken(c echo.Context) error {
	user, isAuthenticated := h.getAuthenticatedUserFromJWT(c)
	if !isAuthenticated {
		return c.String(http.StatusUnauthorized, "Unauthorized")
	}
	token, ok := validPushToken(c.Param("token"))
	if !ok {
		return echo.NewHTTPError(http.StatusBadRequest, "Invalid push token")
	}
	if err := models.DeletePushToken(h.DB, token, user.ID); err != nil {
		c.Logger().Error("Failed to delete push token: ", err)
		return echo.NewHTTPError(http.StatusInternalServerError, "Failed to delete push token")
	}
	return c.NoContent(http.StatusNoContent)
}

// validPushToken checks a device token is hex, as iOS's are, and returns it
// in lower case.
func validPushToken(token string) (string, bool) {
	token = strings.ToLower(strings.TrimSpace(token))
	if len(token) < 32 || len(token) > 200 {
		return "", false
	}
	if _, err := hex.DecodeString(token); err != nil {
		return "", false
	}
	return token, true
}

// incomingCallPush is what the iPhone app gets: enough to show the call on
// the lock screen before it has connected to the server. The Phone app
// matches the caller's email to the user's contacts.
type incomingCallPush struct {
	Type        string `json:"type"`
	CallerID    string `json:"caller_id"`
	CallerName  string `json:"caller_name"`
	CallerEmail string `json:"caller_email"`
}

// calleePhones returns the callee's iPhones to wake for a call, if any. Not
// while the callee is in a call: the device that's in it says they're busy.
func calleePhones(ctx echo.Context, s *common.ServerState, calleeID string) []models.PushToken {
	if s.Push == nil {
		return nil
	}
	if s.CallState != nil {
		if _, inCall, err := s.CallState.GetUserRoom(context.Background(), calleeID); err == nil && inCall {
			return nil
		}
	}
	tokens, err := models.GetPushTokens(s.DB, calleeID)
	if err != nil {
		ctx.Logger().Error("Error getting push tokens: ", err)
		return nil
	}
	return tokens
}

// ringPhones sends the callee's iPhones a VoIP push for the call, in the
// background. The app then connects, and the server replays the call to it
// (replayPendingCalls). Tokens APNs no longer knows are dropped.
func ringPhones(ctx echo.Context, s *common.ServerState, caller *models.User, tokens []models.PushToken) {
	payload := incomingCallPush{
		Type:        "incoming_call",
		CallerID:    caller.ID,
		CallerName:  strings.TrimSpace(caller.FirstName + " " + caller.LastName),
		CallerEmail: caller.Email,
	}
	logger := ctx.Logger()
	for _, token := range tokens {
		go func(token models.PushToken) {
			pushCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			err := s.Push.Send(pushCtx, token.Token, token.Sandbox, payload)
			switch {
			case err == nil:
				logger.Infof("Rang %s's iPhone by push", token.UserID)
			case errors.Is(err, push.ErrGone):
				logger.Infof("Dropping %s's push token: %v", token.UserID, err)
				if err := models.DeletePushToken(s.DB, token.Token, ""); err != nil {
					logger.Error("Error deleting push token: ", err)
				}
			default:
				logger.Errorf("Push to %s's iPhone failed: %v", token.UserID, err)
			}
		}(token)
	}
}
