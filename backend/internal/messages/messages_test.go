package messages

import (
	"encoding/json"
	"testing"
)

func TestParseIdleStatus(t *testing.T) {
	for _, idle := range []bool{true, false} {
		raw := `{"type":"idle_status","payload":{"idle":false}}`
		if idle {
			raw = `{"type":"idle_status","payload":{"idle":true}}`
		}
		parsed, err := ParseMessage([]byte(raw))
		if err != nil {
			t.Fatal(err)
		}
		if parsed.IdleStatus == nil {
			t.Fatalf("%s was not parsed as an idle status", raw)
		}
		if parsed.IdleStatus.Payload.Idle != idle {
			t.Fatalf("%s parsed as idle=%v", raw, parsed.IdleStatus.Payload.Idle)
		}
	}
}

// The websocket handler forwards only messages ParseMessage recognises, so a
// new server-to-client message that isn't parsed never reaches the apps.
func TestIncomingCallHandledIsParsed(t *testing.T) {
	raw, err := json.Marshal(NewIncomingCallHandledMessage("usr_1"))
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := ParseMessage(raw)
	if err != nil {
		t.Fatal(err)
	}
	if parsed.IncomingCallHandled == nil {
		t.Fatalf("incoming_call_handled not parsed: %s", raw)
	}
	if got := parsed.IncomingCallHandled.Payload.CallerID; got != "usr_1" {
		t.Fatalf("caller id = %q, want usr_1", got)
	}
}
