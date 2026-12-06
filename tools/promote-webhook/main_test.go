package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

const good = `{"repository":"hello","digest":"sha256:` +
	"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" +
	`","tag":"0.1.0-abc1234"}`

func call(t *testing.T, p promoter, auth, body string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/promote", strings.NewReader(body))
	if auth != "" {
		req.Header.Set("Authorization", "Bearer "+auth)
	}
	rec := httptest.NewRecorder()
	handler("secret", p).ServeHTTP(rec, req)
	return rec
}

func fixed(out string, ok bool) promoter {
	return func(context.Context, request) (string, bool, error) { return out, ok, nil }
}

func TestRejectsMissingToken(t *testing.T) {
	if rec := call(t, fixed("", true), "", good); rec.Code != http.StatusUnauthorized {
		t.Fatalf("status = %d, want 401", rec.Code)
	}
}

func TestRejectsTagInsteadOfDigest(t *testing.T) {
	body := `{"repository":"hello","digest":"latest","tag":"x"}`
	if rec := call(t, fixed("", true), "secret", body); rec.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", rec.Code)
	}
}

func TestRejectsUnknownFields(t *testing.T) {
	body := strings.Replace(good, `"tag"`, `"extra":1,"tag"`, 1)
	if rec := call(t, fixed("", true), "secret", body); rec.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", rec.Code)
	}
}

func TestPromotedAndRejected(t *testing.T) {
	if rec := call(t, fixed("COPIED", true), "secret", good); rec.Code != http.StatusOK {
		t.Fatalf("promoted: status = %d, want 200", rec.Code)
	}
	rec := call(t, fixed("REJECTED", false), "secret", good)
	if rec.Code != http.StatusUnprocessableEntity || !strings.Contains(rec.Body.String(), "REJECTED") {
		t.Fatalf("rejected: status = %d body = %q", rec.Code, rec.Body.String())
	}
}
