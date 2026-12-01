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
