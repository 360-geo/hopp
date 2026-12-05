package handlers

import (
	"context"
	"strings"
	"testing"
	"time"

	"hopp-backend/internal/models"
	"hopp-backend/internal/redisutil"

	"github.com/alicebob/miniredis/v2"
	"github.com/redis/go-redis/v9"
)

func TestConsumePendingInviteRequiresExactInvite(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { rdb.Close() })

	key := pendingInviteKey("inviter", "invitee", "current")
	if err := rdb.Set(context.Background(), key, "1", 0).Err(); err != nil {
		t.Fatal(err)
	}
	if consumePendingInvite(rdb, "inviter", "invitee", "stale") {
		t.Fatal("stale invite consumed the current invite")
	}
	if !consumePendingInvite(rdb, "inviter", "invitee", "current") {
		t.Fatal("matching invite was not consumed")
	}
	if consumePendingInvite(rdb, "inviter", "invitee", "current") {
		t.Fatal("invite was consumed twice")
	}
}

func TestIdleStatusIsSetAndCleared(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { rdb.Close() })
	ctx := context.Background()

	_, idle, err := idleSince(ctx, rdb, "user")
	if err != nil || idle {
		t.Fatalf("a new user is idle: %v, %v", idle, err)
	}
	since := time.Now().Add(-7 * time.Minute).Unix()
	if err := setIdleStatus(rdb, "user", true, since); err != nil {
		t.Fatal(err)
	}
	if got, idle, _ := idleSince(ctx, rdb, "user"); !idle || got != since {
		t.Fatalf("idle since %d was stored as %v, %d", since, idle, got)
	}
	if _, idle, _ := idleSince(ctx, rdb, "teammate"); idle {
		t.Fatal("idle status leaked to another user")
	}
	if err := setIdleStatus(rdb, "user", false, 0); err != nil {
		t.Fatal(err)
	}
	if _, idle, _ := idleSince(ctx, rdb, "user"); idle {
		t.Fatal("idle status was not cleared")
	}

	// From apps that don't say since when: now.
	if err := setIdleStatus(rdb, "user", true, 0); err != nil {
		t.Fatal(err)
	}
	if got, _, _ := idleSince(ctx, rdb, "user"); time.Now().Unix()-got > 5 {
		t.Fatalf("idle without a time is since %d, not now", got)
	}
	// What older servers stored.
	rdb.Set(ctx, "presence:idle:old", "1", 0)
	if got, idle, _ := idleSince(ctx, rdb, "old"); !idle || got != 0 {
		t.Fatalf("an old idle flag reads as %v since %d", idle, got)
	}
}

func TestActivityTellsTheDeskFromThePhone(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { rdb.Close() })
	ctx := context.Background()

	activity := func(pushed bool) models.UserWithActivity {
		t.Helper()
		teammate := models.UserWithActivity{UserProfile: models.UserProfile{ID: "user"}}
		if err := fillActivity(ctx, rdb, &teammate, pushed); err != nil {
			t.Fatal(err)
		}
		return teammate
	}
	listen := func(channels ...string) *redis.PubSub {
		t.Helper()
		sub := rdb.Subscribe(ctx, channels...)
		if _, err := sub.Receive(ctx); err != nil {
			t.Fatal(err)
		}
		return sub
	}

	if got := activity(false); got.IsActive || got.Phone || got.Desktop != models.DesktopOffline {
		t.Fatalf("nothing connected: %+v", got)
	}
	// Signed in on an iPhone, app closed: reachable, not at their desk.
	if got := activity(true); got.IsActive || !got.OnPhone || !got.Phone || got.Desktop != models.DesktopOffline {
		t.Fatalf("only a pushed phone: %+v", got)
	}

	// The iPhone app open: connected, still not at their desk.
	phone := listen(redisutil.GetUserChannel("user"), redisutil.GetUserPhoneChannel("user"))
	if got := activity(false); !got.IsActive || !got.Phone || got.Desktop != models.DesktopOffline {
		t.Fatalf("the iPhone app open: %+v", got)
	}
	phone.Close()

	desktop := listen(redisutil.GetUserChannel("user"), redisutil.GetUserDesktopChannel("user"))
	t.Cleanup(func() { desktop.Close() })
	if got := activity(true); !got.IsActive || got.OnPhone || !got.Phone || got.Desktop != models.DesktopActive {
		t.Fatalf("at their desk: %+v", got)
	}
	since := time.Now().Add(-10 * time.Minute).Unix()
	if err := setIdleStatus(rdb, "user", true, since); err != nil {
		t.Fatal(err)
	}
	if got := activity(false); !got.IsIdle || got.Desktop != models.DesktopAway || got.AwaySince != since {
		t.Fatalf("away from their desk: %+v", got)
	}
}

func TestJoinRequestIsAnsweredOnceFromItsCall(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { rdb.Close() })

	if err := recordJoinRequest(rdb, "asker", "req1", "room-a"); err != nil {
		t.Fatal(err)
	}
	if _, ok := claimJoinRequest(rdb, "asker", "req1", "room-b"); ok {
		t.Fatal("someone in another call answered the request")
	}
	if _, ok := claimJoinRequest(rdb, "asker", "other", "room-a"); ok {
		t.Fatal("an answer to another request ended this one")
	}
	room, ok := claimJoinRequest(rdb, "asker", "req1", "room-a")
	if !ok || room != "room-a" {
		t.Fatalf("the answer from the call was refused: %q, %v", room, ok)
	}
	if _, ok := claimJoinRequest(rdb, "asker", "req1", "room-a"); ok {
		t.Fatal("the request was answered twice")
	}
}

func TestJoinRequestExpires(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { rdb.Close() })

	if err := recordJoinRequest(rdb, "asker", "req1", "room-a"); err != nil {
		t.Fatal(err)
	}
	mr.FastForward(joinRequestTTL + time.Second)
	if _, ok := claimJoinRequest(rdb, "asker", "req1", "room-a"); ok {
		t.Fatal("an expired request was answered")
	}
}

func TestValidPushToken(t *testing.T) {
	token, ok := validPushToken(" 0A1B2C3D4E5F60718293A4B5C6D7E8F90A1B2C3D4E5F60718293A4B5C6D7E8F9 ")
	if !ok || token != "0a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f9" {
		t.Errorf("valid token refused or not normalised: %q %v", token, ok)
	}
	for _, bad := range []string{"", "abcd", "../../etc/passwd", strings.Repeat("zz", 32)} {
		if _, ok := validPushToken(bad); ok {
			t.Errorf("accepted %q", bad)
		}
	}
}
