package browsershim

import "testing"

func TestParseLines(t *testing.T) {
	reqs, rest := ParseLines("sess-1\thttps://a.example/x?y=1\n\tfile:///etc/passwd\nhttps://b.example\nsess-2\thttps://par")
	if len(reqs) != 2 || reqs[0].SessionID != "sess-1" || reqs[0].URL != "https://a.example/x?y=1" ||
		reqs[1].SessionID != "" || reqs[1].URL != "https://b.example" {
		t.Fatalf("unexpected %+v", reqs)
	}
	if rest != "sess-2\thttps://par" {
		t.Fatalf("rest %q", rest)
	}
}
