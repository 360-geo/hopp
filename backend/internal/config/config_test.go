package config

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"strings"
	"testing"

	"github.com/golang-jwt/jwt/v5"
)

func TestAPNsKeyFitsOnOneLine(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	full := string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))

	for name, value := range map[string]string{
		"base64 only":      base64.StdEncoding.EncodeToString(der),
		"escaped newlines": strings.ReplaceAll(strings.TrimSpace(full), "\n", `\n`),
		"as in the file":   full,
	} {
		t.Run(name, func(t *testing.T) {
			t.Setenv("APNS_KEY", value)
			t.Setenv("APNS_KEY_ID", "KEY123")
			t.Setenv("APNS_TEAM_ID", "TEAM456")
			c := &Config{}
			if err := loadAPNs(c); err != nil {
				t.Fatal(err)
			}
			if _, err := jwt.ParseECPrivateKeyFromPEM(c.APNs.Key); err != nil {
				t.Fatalf("key unreadable: %v", err)
			}
			if c.APNs.Topic != "nl.360geo.hopp.mobile.voip" {
				t.Errorf("topic %q", c.APNs.Topic)
			}
		})
	}
}

func TestAPNsKeyNeedsItsIDs(t *testing.T) {
	t.Setenv("APNS_KEY", "abc")
	t.Setenv("APNS_KEY_ID", "")
	if err := loadAPNs(&Config{}); err == nil {
		t.Error("a key without APNS_KEY_ID and APNS_TEAM_ID passed")
	}
}
