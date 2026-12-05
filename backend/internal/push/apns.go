// Package push wakes the iPhone app for an incoming call: a VoIP push
// through Apple's push service (APNs), which iOS hands to the app even
// while it's suspended or not running.
package push

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sync"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

const (
	productionHost = "https://api.push.apple.com"
	sandboxHost    = "https://api.sandbox.push.apple.com"
	// APNs takes a token for up to an hour, and refuses new ones more often
	// than every 20 minutes.
	tokenLifetime = 40 * time.Minute
)

// ErrGone means the device token no longer works (the app was deleted, or
// the token belongs to the other environment): forget it.
var ErrGone = errors.New("push token no longer valid")

// Sender sends VoIP pushes with the team's APNs key (a .p8 file).
type Sender struct {
	keyID  string
	teamID string
	topic  string
	key    *ecdsa.PrivateKey
	client *http.Client
	// host replaces APNs' in tests.
	host string

	mu      sync.Mutex
	token   string
	tokenAt time.Time
}

// New makes a Sender from the APNs key's PEM, its key id, the Apple
// Developer team id and the topic: the iPhone app's bundle id plus ".voip".
func New(keyPEM []byte, keyID, teamID, topic string) (*Sender, error) {
	key, err := jwt.ParseECPrivateKeyFromPEM(keyPEM)
	if err != nil {
		return nil, fmt.Errorf("reading the APNs key: %w", err)
	}
	// DefaultTransport's clone speaks HTTP/2, which APNs requires.
	transport := http.DefaultTransport.(*http.Transport).Clone()
	return &Sender{
		keyID:  keyID,
		teamID: teamID,
		topic:  topic,
		key:    key,
		client: &http.Client{Transport: transport, Timeout: 10 * time.Second},
	}, nil
}

// Send pushes payload to one device. sandbox is for development builds of
// the app, whose tokens are APNs' sandbox's. ErrGone: drop the token.
func (s *Sender) Send(ctx context.Context, deviceToken string, sandbox bool, payload any) error {
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	bearer, err := s.bearer()
	if err != nil {
		return err
	}
	host := productionHost
	if sandbox {
		host = sandboxHost
	}
	if s.host != "" {
		host = s.host
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, host+"/3/device/"+deviceToken, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("authorization", "bearer "+bearer)
	req.Header.Set("apns-topic", s.topic)
	req.Header.Set("apns-push-type", "voip")
	req.Header.Set("apns-priority", "10")
	// Now or never: a call that rings late has long been missed.
	req.Header.Set("apns-expiration", "0")

	resp, err := s.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		return nil
	}
	var reason struct {
		Reason string `json:"reason"`
	}
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	_ = json.Unmarshal(data, &reason)
	switch {
	case resp.StatusCode == http.StatusGone,
		reason.Reason == "BadDeviceToken",
		reason.Reason == "DeviceTokenNotForTopic",
		reason.Reason == "Unregistered":
		return fmt.Errorf("%w: %s", ErrGone, reason.Reason)
	case reason.Reason == "ExpiredProviderToken":
		s.mu.Lock()
		s.token = ""
		s.mu.Unlock()
	}
	return fmt.Errorf("APNs answered %d %s", resp.StatusCode, reason.Reason)
}

// bearer is the signed token APNs authenticates us by, made anew every
// 40 minutes.
func (s *Sender) bearer() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.token != "" && time.Since(s.tokenAt) < tokenLifetime {
		return s.token, nil
	}
	now := time.Now()
	token := jwt.NewWithClaims(jwt.SigningMethodES256, jwt.MapClaims{
		"iss": s.teamID,
		"iat": now.Unix(),
	})
	token.Header["kid"] = s.keyID
	signed, err := token.SignedString(s.key)
	if err != nil {
		return "", fmt.Errorf("signing the APNs token: %w", err)
	}
	s.token, s.tokenAt = signed, now
	return signed, nil
}
