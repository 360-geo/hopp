package messages

import "testing"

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
