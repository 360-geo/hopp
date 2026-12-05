// Package redisutil holds Redis naming conventions shared across packages.
package redisutil

import "fmt"

// GetUserChannel returns the Redis pub/sub channel name for a given user ID.
func GetUserChannel(userID string) string {
	return fmt.Sprintf("channel-user-%s", userID)
}

// GetUserIdleKey returns the Redis key that is set while a user's app reports
// them as idle (no mouse or keyboard input for a while).
func GetUserIdleKey(userID string) string {
	return fmt.Sprintf("presence:idle:%s", userID)
}

// GetUserDesktopChannel is a channel the user's desktop apps subscribe to
// while connected, besides their own: nothing is sent on it, but whether
// anyone listens tells a desktop app is open. Redis drops it with the
// connection, so it can't go stale.
func GetUserDesktopChannel(userID string) string {
	return fmt.Sprintf("channel-user-%s-desktop", userID)
}

// GetUserPhoneChannel is the same for the iPhone app, while it's connected.
func GetUserPhoneChannel(userID string) string {
	return fmt.Sprintf("channel-user-%s-iphone", userID)
}
