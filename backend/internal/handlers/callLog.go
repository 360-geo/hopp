package handlers

import (
	"context"
	"encoding/json"
	"net/http"
	"time"

	"hopp-backend/internal/common"
	"hopp-backend/internal/messages"
	"hopp-backend/internal/models"
	"hopp-backend/internal/redisutil"

	"github.com/labstack/echo/v4"
)

// The apps give up ringing after a minute and then decline the call, as they
// do when the user declines it (all apps up to 1.4.0-beta.6 say "rejected").
// A decline this late in the ring is an app that gave up: missed.
const missedAfter = 55 * time.Second

// A call no app said the end of by now was missed.
const ringingExpiry = callDedupeTTL + 5*time.Second

// logCallStarted records that callerID rings calleeID. If no app says how it
// ended (it lost its connection), it ends as missed.
func logCallStarted(logger echo.Logger, s *common.ServerState, callerID, calleeID string) {
	call, err := models.StartCall(s.DB, callerID, calleeID)
	if err != nil {
		logger.Error("Error logging a call: ", err)
		return
	}
	time.AfterFunc(ringingExpiry, func() {
		settleCall(logger, s, call.ID, calleeID, models.CallMissed, "")
	})
}

// settleRingingCall records how the call callerID places to calleeID ended,
// if it still rang. It returns the outcome it recorded, "" if none.
func settleRingingCall(logger echo.Logger, s *common.ServerState, callerID, calleeID, outcome, device string) string {
	call, err := models.RingingCall(s.DB, callerID, calleeID)
	if err != nil {
		logger.Error("Error finding a ringing call: ", err)
		return ""
	}
	if call == nil {
		return ""
	}
	if outcome == models.CallDeclined && time.Since(call.StartedAt) >= missedAfter {
		outcome = models.CallMissed
	}
	return settleCall(logger, s, call.ID, calleeID, outcome, device)
}

func settleCall(logger echo.Logger, s *common.ServerState, id, calleeID, outcome, device string) string {
	settled, err := models.SettleCall(s.DB, id, outcome, device)
	if err != nil {
		logger.Error("Error settling a call: ", err)
		return ""
	}
	if !settled {
		return ""
	}
	if outcome == models.CallMissed {
		publishMissedCallsChanged(logger, s, calleeID)
	}
	return outcome
}

// clearMissedCalls clears the calls calleeID missed from callerID (all with
// callerID empty), and tells calleeID's apps.
func clearMissedCalls(logger echo.Logger, s *common.ServerState, calleeID, callerID string) {
	cleared, err := models.ClearMissedCalls(s.DB, calleeID, callerID)
	if err != nil {
		logger.Error("Error clearing missed calls: ", err)
		return
	}
	if cleared {
		publishMissedCallsChanged(logger, s, calleeID)
	}
}

// publishMissedCallsChanged tells all of the user's apps to fetch their missed
// calls again.
func publishMissedCallsChanged(logger echo.Logger, s *common.ServerState, userID string) {
	msg, err := json.Marshal(messages.NewMissedCallsChangedMessage())
	if err != nil {
		logger.Error(err)
		return
	}
	if err := s.Redis.Publish(context.Background(), redisutil.GetUserChannel(userID), msg).Err(); err != nil {
		logger.Error("Error publishing missed calls changed: ", err)
	}
}

// MissedCalls lists the teammates whose calls the user missed and hasn't
// cleared: the last call from each, and how many.
func (h *AuthHandler) MissedCalls(c echo.Context) error {
	user, isAuthenticated := h.getAuthenticatedUserFromJWT(c)
	if !isAuthenticated {
		return c.String(http.StatusUnauthorized, "Unauthorized")
	}
	if err := models.ExpireRingingCalls(h.DB, user.ID, ringingExpiry); err != nil {
		c.Logger().Error("Error expiring ringing calls: ", err)
	}
	callers, err := models.MissedCallers(h.DB, user.ID)
	if err != nil {
		c.Logger().Error("Error getting missed calls: ", err)
		return echo.NewHTTPError(http.StatusInternalServerError, "Failed to get missed calls")
	}
	return c.JSON(http.StatusOK, callers)
}

// ClearMissedCalls clears the user's missed calls, on all of their apps:
// those from one teammate (callerId), or all.
func (h *AuthHandler) ClearMissedCalls(c echo.Context) error {
	user, isAuthenticated := h.getAuthenticatedUserFromJWT(c)
	if !isAuthenticated {
		return c.String(http.StatusUnauthorized, "Unauthorized")
	}
	cleared, err := models.ClearMissedCalls(h.DB, user.ID, c.Param("callerId"))
	if err != nil {
		c.Logger().Error("Error clearing missed calls: ", err)
		return echo.NewHTTPError(http.StatusInternalServerError, "Failed to clear missed calls")
	}
	if cleared {
		publishMissedCallsChanged(c.Logger(), &h.ServerState, user.ID)
	}
	return c.NoContent(http.StatusNoContent)
}
