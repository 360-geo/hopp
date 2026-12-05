package models

import (
	"time"

	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

// PushToken is one of a user's iPhones, which a VoIP push wakes for an
// incoming call: the token the app got from iOS.
type PushToken struct {
	Token  string `gorm:"primaryKey" json:"token"`
	UserID string `gorm:"not null;index" json:"user_id"`
	// A development build's token, for APNs' sandbox.
	Sandbox   bool      `gorm:"not null;default:false" json:"sandbox"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

// SavePushToken stores the token for userID. A phone that signed in as
// someone else before is theirs no more.
func SavePushToken(db *gorm.DB, userID, token string, sandbox bool) error {
	return db.Clauses(clause.OnConflict{
		Columns:   []clause.Column{{Name: "token"}},
		DoUpdates: clause.AssignmentColumns([]string{"user_id", "sandbox", "updated_at"}),
	}).Create(&PushToken{Token: token, UserID: userID, Sandbox: sandbox}).Error
}

// GetPushTokens returns the user's phones.
func GetPushTokens(db *gorm.DB, userID string) ([]PushToken, error) {
	var tokens []PushToken
	err := db.Where("user_id = ?", userID).Find(&tokens).Error
	return tokens, err
}

// DeletePushToken forgets a phone: signed out, or APNs no longer knows it.
// With userID, only if it's that user's.
func DeletePushToken(db *gorm.DB, token, userID string) error {
	query := db.Where("token = ?", token)
	if userID != "" {
		query = query.Where("user_id = ?", userID)
	}
	return query.Delete(&PushToken{}).Error
}
