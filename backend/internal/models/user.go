package models

import (
	"errors"
	"fmt"
	"hopp-backend/internal/redisutil"
	"time"

	"github.com/google/uuid"
	"golang.org/x/crypto/bcrypt"
	"gorm.io/gorm"
)

type UserProfile struct {
	ID        string    `json:"id" gorm:"unique;not null"` // Standard field for the primary key
	FirstName string    `gorm:"not null" json:"first_name" validate:"required"`
	LastName  string    `gorm:"not null" json:"last_name" validate:"required"`
	Email     string    `gorm:"not null;unique" json:"email" validate:"required,email"`
	IsAdmin   bool      `gorm:"default:false" json:"is_admin"`
	TeamID    *uint     `json:"team_id" gorm:"default:null"`
	AvatarURL string    `json:"avatar_url"`
	CreatedAt time.Time `json:"created_at"` // Automatically managed by GORM for creation time
	UpdatedAt time.Time `json:"updated_at"` // Automatically managed by GORM for update time
}

type User struct {
	UserProfile `gorm:"embedded"`

	Team           *Team  `json:"team,omitempty"`
	Password       string `gorm:"-" json:"password" validate:"required,min=8"`
	HashedPassword string `json:"-"` // Removed "not null" constraint
	// Can keep data like Slack workspace friends etc
	SocialMetadata map[string]interface{} `gorm:"serializer:json" json:"social_metadata,omitempty"`
}

func (u *User) BeforeCreate(tx *gorm.DB) (err error) {
	// Using uuid v7 to be indexable with B-tree
	// Overkill for real
	uuidV7, err := uuid.NewV7()
	if err != nil {
		return err
	}
	u.ID = uuidV7.String()

	// Hash password if it's set
	if u.Password != "" {
		hashedPassword, err := HashPassword(u.Password)
		if err != nil {
			return err
		}
		u.HashedPassword = hashedPassword
		// Clear the plain text password
		u.Password = ""
	}

	return
}

func HashPassword(password string) (string, error) {
	hashedPassword, err := bcrypt.GenerateFromPassword([]byte(password), bcrypt.DefaultCost)
	if err != nil {
		return "", err
	}
	return string(hashedPassword), nil
}

func (u *User) CheckPassword(password string) bool {
	err := bcrypt.CompareHashAndPassword([]byte(u.HashedPassword), []byte(password))
	return err == nil
}

func GetUserByEmail(db *gorm.DB, email string) (*User, error) {
	var user User
	result := db.Where("email = ?", email).First(&user)

	if result.Error != nil {
		if errors.Is(result.Error, gorm.ErrRecordNotFound) {
			return nil, errors.New("User not found")
		}
		return nil, result.Error
	}
	return &user, nil
}

// GetUserProfileByEmail fetches only the UserProfile columns for a user. It is
// the slim variant used on hot, read-only paths (auth middleware, websocket
// handshake, teammate/presence polling) to avoid shipping the wide `users` row
// (hashed_password, social_metadata, ...) on every request.
func GetUserProfileByEmail(db *gorm.DB, email string) (*UserProfile, error) {
	var profile UserProfile
	result := db.Model(&User{}).Where("email = ?", email).First(&profile)

	if result.Error != nil {
		if errors.Is(result.Error, gorm.ErrRecordNotFound) {
			return nil, errors.New("User not found")
		}
		return nil, result.Error
	}
	return &profile, nil
}

func GetUserByID(db *gorm.DB, id string) (*User, error) {
	var user *User
	result := db.Where("id = ?", id).First(&user)

	if result.Error != nil {
		if errors.Is(result.Error, gorm.ErrRecordNotFound) {
			return nil, errors.New("User not found")
		}
		return nil, result.Error
	}
	return user, nil
}

func (u *UserProfile) GetRedisChannel() string {
	return redisutil.GetUserChannel(u.ID)
}

type UserWithActivity struct {
	UserProfile
	// Connected to the server from any device, so an invite into a call
	// reaches them.
	IsActive bool `json:"is_active"`

	// Whether they're at their computer: "active", "away" (their desktop
	// app reports no input for a while) or "offline" (no desktop app
	// connected). The iPhone app never counts.
	Desktop string `json:"desktop"`
	// Since when they're away, in Unix seconds; 0 unless away.
	AwaySince int64 `json:"away_since,omitempty"`
	// A call rings their iPhone: it's signed in there (a push wakes it), or
	// the app is open.
	Phone bool `json:"phone"`
}

// Values of UserWithActivity.Desktop.
const (
	DesktopActive  = "active"
	DesktopAway    = "away"
	DesktopOffline = "offline"
)

func (u *UserProfile) GetTeammates(db *gorm.DB) ([]UserWithActivity, error) {
	if u.TeamID == nil {
		return []UserWithActivity{}, nil
	}

	var teammates []UserProfile
	if err := db.Model(&User{}).
		Where("team_id = ? AND id != ?", *u.TeamID, u.ID).
		Find(&teammates).Error; err != nil {
		return nil, err
	}

	// Convert to UserWithActivity
	teammatesWithActivity := make([]UserWithActivity, len(teammates))
	for i, teammate := range teammates {
		teammatesWithActivity[i] = UserWithActivity{
			UserProfile: teammate,
			IsActive:    false, // Will be set by the handler
		}
	}

	return teammatesWithActivity, nil
}

// GetDisplayName returns the user's display name
func (u *UserProfile) GetDisplayName() string {
	if u.LastName == "" {
		return u.FirstName
	}
	return fmt.Sprintf("%s %s", u.FirstName, u.LastName)
}
