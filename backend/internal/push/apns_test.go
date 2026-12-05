package push

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/golang-jwt/jwt/v5"
)

func testSender(t *testing.T, handler http.HandlerFunc) (*Sender, *ecdsa.PrivateKey) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
	sender, err := New(keyPEM, "KEY123", "TEAM456", "nl.example.app.voip")
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	sender.host = server.URL
	return sender, key
}

func TestSendSignsAVoIPPush(t *testing.T) {
	var got *http.Request
	var body map[string]string
	sender, key := testSender(t, func(w http.ResponseWriter, r *http.Request) {
		got = r
		_ = json.NewDecoder(r.Body).Decode(&body)
	})

	err := sender.Send(context.Background(), "abcd", false, map[string]string{"caller_id": "u1"})
	if err != nil {
		t.Fatal(err)
	}
	if got.URL.Path != "/3/device/abcd" {
		t.Errorf("path %q", got.URL.Path)
	}
	for header, want := range map[string]string{
		"apns-topic":      "nl.example.app.voip",
		"apns-push-type":  "voip",
		"apns-priority":   "10",
		"apns-expiration": "0",
	} {
		if got.Header.Get(header) != want {
			t.Errorf("%s = %q, want %q", header, got.Header.Get(header), want)
		}
	}
	if body["caller_id"] != "u1" {
		t.Errorf("body %v", body)
	}

	bearer := strings.TrimPrefix(got.Header.Get("authorization"), "bearer ")
	token, err := jwt.Parse(bearer, func(*jwt.Token) (any, error) { return &key.PublicKey, nil },
		jwt.WithValidMethods([]string{"ES256"}))
	if err != nil {
		t.Fatalf("bearer token: %v", err)
	}
	if token.Header["kid"] != "KEY123" {
		t.Errorf("kid %v", token.Header["kid"])
	}
	if iss, _ := token.Claims.GetIssuer(); iss != "TEAM456" {
		t.Errorf("iss %q", iss)
	}
}

func TestSendReportsGoneTokens(t *testing.T) {
	for _, tc := range []struct {
		status int
		reason string
		gone   bool
	}{
		{http.StatusGone, "Unregistered", true},
		{http.StatusBadRequest, "BadDeviceToken", true},
		{http.StatusBadRequest, "DeviceTokenNotForTopic", true},
		{http.StatusTooManyRequests, "TooManyRequests", false},
	} {
		sender, _ := testSender(t, func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(tc.status)
			_ = json.NewEncoder(w).Encode(map[string]string{"reason": tc.reason})
		})
		err := sender.Send(context.Background(), "abcd", true, struct{}{})
		if err == nil {
			t.Fatalf("%s: no error", tc.reason)
		}
		if errors.Is(err, ErrGone) != tc.gone {
			t.Errorf("%s: gone = %v, want %v", tc.reason, errors.Is(err, ErrGone), tc.gone)
		}
	}
}

func TestBearerIsReused(t *testing.T) {
	sender, _ := testSender(t, func(http.ResponseWriter, *http.Request) {})
	first, err := sender.bearer()
	if err != nil {
		t.Fatal(err)
	}
	second, _ := sender.bearer()
	if first != second {
		t.Error("a new token for every push: APNs refuses them that often")
	}
}
