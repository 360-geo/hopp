package models

import (
	"time"

	"github.com/google/uuid"
	"gorm.io/gorm"
)

// Call is one call a teammate placed to another: it rings, then it is
// answered, declined or missed. The callee's missed calls are the list every
// app of theirs shows, so clearing it on one clears it on all.
type Call struct {
	ID       string `gorm:"primaryKey" json:"id"`
	CallerID string `gorm:"not null;index" json:"caller_id"`
	CalleeID string `gorm:"not null;index" json:"callee_id"`
	// CallRinging, CallAnswered, CallDeclined or CallMissed.
	Outcome string `gorm:"not null;index" json:"outcome"`
	// The callee's device that answered it: "desktop" or "iphone".
	AnsweredOn string     `json:"answered_on,omitempty"`
	StartedAt  time.Time  `gorm:"not null;index" json:"started_at"`
	EndedAt    *time.Time `json:"ended_at,omitempty"`
	// The callee cleared it from their missed calls.
	ClearedAt *time.Time `json:"cleared_at,omitempty"`
}

const (
	CallRinging  = "ringing"
	CallAnswered = "answered"
	CallDeclined = "declined"
	CallMissed   = "missed"
)

// How long missed calls stay listed.
const missedCallsKept = 30 * 24 * time.Hour

// StartCall records that callerID rings calleeID.
func StartCall(db *gorm.DB, callerID, calleeID string) (*Call, error) {
	call := &Call{
		ID:        uuid.New().String(),
		CallerID:  callerID,
		CalleeID:  calleeID,
		Outcome:   CallRinging,
		StartedAt: time.Now(),
	}
	return call, db.Create(call).Error
}

// RingingCall returns the call callerID places to calleeID that still rings,
// or nil.
func RingingCall(db *gorm.DB, callerID, calleeID string) (*Call, error) {
	var calls []Call
	err := db.Where("caller_id = ? AND callee_id = ? AND outcome = ?", callerID, calleeID, CallRinging).
		Order("started_at DESC").Limit(1).Find(&calls).Error
	if err != nil || len(calls) == 0 {
		return nil, err
	}
	return &calls[0], nil
}

// SettleCall ends a ringing call with outcome; device is the callee's device
// that answered it. False when it no longer rang: another of the callee's
// devices, or the caller, ended it first.
func SettleCall(db *gorm.DB, id, outcome, device string) (bool, error) {
	res := db.Model(&Call{}).Where("id = ? AND outcome = ?", id, CallRinging).
		Updates(map[string]any{"outcome": outcome, "answered_on": device, "ended_at": time.Now()})
	return res.RowsAffected > 0, res.Error
}

// ExpireRingingCalls marks calleeID's calls that rang longer than ring as
// missed: no app said how they ended (it lost its connection, or the server
// restarted). It also forgets their calls from long ago.
func ExpireRingingCalls(db *gorm.DB, calleeID string, ring time.Duration) error {
	now := time.Now()
	err := db.Model(&Call{}).
		Where("callee_id = ? AND outcome = ? AND started_at < ?", calleeID, CallRinging, now.Add(-ring)).
		Updates(map[string]any{"outcome": CallMissed, "ended_at": now}).Error
	if err != nil {
		return err
	}
	return db.Where("callee_id = ? AND started_at < ?", calleeID, now.Add(-missedCallsKept)).
		Delete(&Call{}).Error
}

// MissedCaller is a teammate whose calls the user missed: the last one, and
// how many.
type MissedCaller struct {
	CallerID string `json:"caller_id"`
	// The last missed call, in Unix seconds.
	At    int64 `json:"at"`
	Count int   `json:"count"`
}

// MissedCallers returns the teammates whose calls calleeID missed and hasn't
// cleared, the last first.
func MissedCallers(db *gorm.DB, calleeID string) ([]MissedCaller, error) {
	var calls []Call
	err := db.Where("callee_id = ? AND outcome = ? AND cleared_at IS NULL", calleeID, CallMissed).
		Order("started_at DESC").Limit(500).Find(&calls).Error
	if err != nil {
		return nil, err
	}
	callers := []MissedCaller{}
	index := map[string]int{}
	for _, call := range calls {
		if i, ok := index[call.CallerID]; ok {
			callers[i].Count++
			continue
		}
		index[call.CallerID] = len(callers)
		callers = append(callers, MissedCaller{CallerID: call.CallerID, At: call.StartedAt.Unix(), Count: 1})
	}
	return callers, nil
}

// ClearMissedCalls clears calleeID's missed calls: those from callerID, or
// all with callerID empty. It says whether there were any.
func ClearMissedCalls(db *gorm.DB, calleeID, callerID string) (bool, error) {
	query := db.Model(&Call{}).Where("callee_id = ? AND outcome = ? AND cleared_at IS NULL", calleeID, CallMissed)
	if callerID != "" {
		query = query.Where("caller_id = ?", callerID)
	}
	res := query.Update("cleared_at", time.Now())
	return res.RowsAffected > 0, res.Error
}
