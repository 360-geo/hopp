package handlers

import (
	"context"
	"testing"
	"time"

	"hopp-backend/internal/common"
	"hopp-backend/internal/models"
	"hopp-backend/internal/redisutil"

	"github.com/alicebob/miniredis/v2"
	"github.com/labstack/echo/v4"
	"github.com/redis/go-redis/v9"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
	"gorm.io/gorm/logger"
)

func callLogState(t *testing.T) *common.ServerState {
	t.Helper()
	db, err := gorm.Open(sqlite.Open(":memory:"), &gorm.Config{Logger: logger.Discard})
	if err != nil {
		t.Fatal(err)
	}
	sqlDB, _ := db.DB()
	sqlDB.SetMaxOpenConns(1)
	if err := db.AutoMigrate(&models.Call{}); err != nil {
		t.Fatal(err)
	}
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { rdb.Close() })
	return &common.ServerState{DB: db, Redis: rdb}
}

// started records a call from caller to callee that began ago.
func started(t *testing.T, s *common.ServerState, caller, callee string, ago time.Duration) {
	t.Helper()
	call, err := models.StartCall(s.DB, caller, callee)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.DB.Model(call).Update("started_at", time.Now().Add(-ago)).Error; err != nil {
		t.Fatal(err)
	}
}

func missed(t *testing.T, s *common.ServerState, callee string) []models.MissedCaller {
	t.Helper()
	callers, err := models.MissedCallers(s.DB, callee)
	if err != nil {
		t.Fatal(err)
	}
	return callers
}

func TestCallLogTellsMissedFromDeclined(t *testing.T) {
	s := callLogState(t)
	log := echo.New().Logger
	sub := s.Redis.Subscribe(context.Background(), redisutil.GetUserChannel("callee"))
	t.Cleanup(func() { sub.Close() })
	if _, err := sub.Receive(context.Background()); err != nil {
		t.Fatal(err)
	}

	// Declined at once: not missed.
	started(t, s, "a", "callee", 5*time.Second)
	if got := settleRingingCall(log, s, "a", "callee", models.CallDeclined, ""); got != models.CallDeclined {
		t.Fatalf("a quick decline was recorded as %q", got)
	}
	// An app that gave up ringing declines too: missed.
	started(t, s, "b", "callee", 58*time.Second)
	if got := settleRingingCall(log, s, "b", "callee", models.CallDeclined, ""); got != models.CallMissed {
		t.Fatalf("a decline after the whole ring was recorded as %q", got)
	}
	select {
	case msg := <-sub.Channel():
		if msg.Payload != `{"type":"missed_calls_changed","payload":{}}` {
			t.Fatalf("the callee's apps got %s", msg.Payload)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("the callee's apps weren't told about the missed call")
	}
	// The other app's decline finds the call ended already.
	if got := settleRingingCall(log, s, "b", "callee", models.CallDeclined, ""); got != "" {
		t.Fatalf("a call was settled twice: %q", got)
	}
	// Answered on one device: never missed on another.
	started(t, s, "c", "callee", 10*time.Second)
	if got := settleRingingCall(log, s, "c", "callee", models.CallAnswered, "desktop"); got != models.CallAnswered {
		t.Fatalf("an answer was recorded as %q", got)
	}
	if got := settleRingingCall(log, s, "c", "callee", models.CallMissed, ""); got != "" {
		t.Fatalf("an answered call became %q", got)
	}
	// Nobody said how it ended: missed once the ring is long over.
	started(t, s, "d", "callee", 2*time.Minute)
	started(t, s, "e", "callee", 3*time.Second)
	if err := models.ExpireRingingCalls(s.DB, "callee", ringingExpiry); err != nil {
		t.Fatal(err)
	}

	got := missed(t, s, "callee")
	if len(got) != 2 || got[0].CallerID != "b" || got[1].CallerID != "d" {
		t.Fatalf("missed calls = %+v, want b then d", got)
	}
	if ringing, _ := models.RingingCall(s.DB, "e", "callee"); ringing == nil {
		t.Fatal("a call that still rings expired")
	}
}

func TestMissedCallsAreGroupedAndCleared(t *testing.T) {
	s := callLogState(t)
	log := echo.New().Logger
	for _, ago := range []time.Duration{3 * time.Minute, time.Minute} {
		started(t, s, "a", "callee", ago)
		settleRingingCall(log, s, "a", "callee", models.CallMissed, "")
	}
	started(t, s, "b", "callee", 2*time.Minute)
	settleRingingCall(log, s, "b", "callee", models.CallMissed, "")
	started(t, s, "a", "other", 2*time.Minute)
	settleRingingCall(log, s, "a", "other", models.CallMissed, "")

	got := missed(t, s, "callee")
	if len(got) != 2 || got[0].CallerID != "a" || got[0].Count != 2 || got[1].CallerID != "b" || got[1].Count != 1 {
		t.Fatalf("missed calls = %+v, want a twice, then b", got)
	}
	if got[0].At < time.Now().Add(-61*time.Second).Unix() {
		t.Fatalf("a's last missed call is from %d, not a minute ago", got[0].At)
	}

	clearMissedCalls(log, s, "callee", "a")
	if got := missed(t, s, "callee"); len(got) != 1 || got[0].CallerID != "b" {
		t.Fatalf("after clearing a: %+v", got)
	}
	clearMissedCalls(log, s, "callee", "")
	if got := missed(t, s, "callee"); len(got) != 0 {
		t.Fatalf("after clearing all: %+v", got)
	}
	if got := missed(t, s, "other"); len(got) != 1 {
		t.Fatalf("clearing reached another user: %+v", got)
	}
}
