package handlers

import (
	"context"
	"testing"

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
