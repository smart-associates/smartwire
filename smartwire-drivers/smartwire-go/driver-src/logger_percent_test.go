package smartwire

import "testing"

// A server message can hold a percent sign. Fatalf must return it unchanged
// when the caller passes it as a value of the "%s" format.
func TestFatalfKeepsPercentSign(t *testing.T) {
	msg := "ERROR:  100% of 5%d rows"
	if got := elog.Fatalf("test", "%s", msg).Error(); got != msg {
		t.Fatalf("got %q, want %q", got, msg)
	}
}
