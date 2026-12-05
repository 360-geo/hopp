package handlers

import (
	"context"
	"strings"
	"testing"
	"time"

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

	idle, err := isIdle(ctx, rdb, "user")
	if err != nil || idle {
		t.Fatalf("a new user is idle: %v, %v", idle, err)
	}
	if err := setIdleStatus(rdb, "user", true); err != nil {
		t.Fatal(err)
	}
	if idle, _ := isIdle(ctx, rdb, "user"); !idle {
		t.Fatal("idle status was not stored")
	}
	if idle, _ := isIdle(ctx, rdb, "teammate"); idle {
		t.Fatal("idle status leaked to another user")
	}
	if err := setIdleStatus(rdb, "user", false); err != nil {
		t.Fatal(err)
	}
	if idle, _ := isIdle(ctx, rdb, "user"); idle {
		t.Fatal("idle status was not cleared")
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
