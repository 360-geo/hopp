//go:build integration
// +build integration

package integration

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"hopp-backend/internal/models"
	"hopp-backend/internal/server"
)

// getAs sends a GET request signed in as the user with this email address.
func getAs(t *testing.T, srv *server.Server, email, path string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodGet, path, nil)
	req.Header.Set("Authorization", "Bearer "+getJWTToken(t, srv, email))
	rec := httptest.NewRecorder()
	srv.Echo.ServeHTTP(rec, req)
	return rec
}

// TestUser_AnswersWhatTheAppsRead covers the fields of /api/auth/user that the
// Mac and iPhone apps (Profile in engine/src/api.rs) and the web app read.
func TestUser_AnswersWhatTheAppsRead(t *testing.T) {
	srv, cleanup := setupTestServerFast(t)
	defer cleanup()

	team := createTestTeam(t, srv.DB, "Team")
	alice := createTestUser(t, srv.DB, "alice@example.com", "Alice", "Example", "password123", true)
	alice.TeamID = &team.ID
	require.NoError(t, srv.DB.Save(alice).Error)

	rec := getAs(t, srv, alice.Email, "/api/auth/user")
	require.Equal(t, http.StatusOK, rec.Code)

	var answer map[string]interface{}
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &answer))
	assert.Equal(t, alice.ID, answer["id"])
	assert.Equal(t, "Alice", answer["first_name"])
	assert.Equal(t, "Example", answer["last_name"])
	assert.Equal(t, "alice@example.com", answer["email"])
	assert.Equal(t, "", answer["avatar_url"])
	assert.Equal(t, true, answer["is_admin"])
}

// TestGetRoom_TeamMemberGetsTokens covers joining a room: being in its team is
// all it takes.
func TestGetRoom_TeamMemberGetsTokens(t *testing.T) {
	srv, cleanup := setupTestServerWithRedis(t)
	defer cleanup()
	srv.Config.Livekit.APIKey = "devkey"
	srv.Config.Livekit.Secret = "secret"

	// Each in a team of their own.
	alice := createTestUser(t, srv.DB, "alice@example.com", "Alice", "Example", "password123", false)
	bob := createTestUser(t, srv.DB, "bob@example.com", "Bob", "Example", "password123", false)

	room := &models.Room{Name: "Daily", UserID: alice.ID, TeamID: alice.TeamID}
	require.NoError(t, srv.DB.Create(room).Error)

	rec := getAs(t, srv, alice.Email, "/api/auth/room/"+room.ID)
	require.Equal(t, http.StatusOK, rec.Code, rec.Body.String())
	var tokens map[string]string
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &tokens))
	assert.NotEmpty(t, tokens["audioToken"])
	assert.NotEmpty(t, tokens["videoToken"])
	assert.Equal(t, alice.ID, tokens["participant"])

	rec = getAs(t, srv, bob.Email, "/api/auth/room/"+room.ID)
	assert.Equal(t, http.StatusForbidden, rec.Code)
}
