package main

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strings"
	"testing"
)

func TestLinkLifecycle(t *testing.T) {
	db, err := openDB(filepath.Join(t.TempDir(), "links.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	a := &app{db: db, origin: "https://s.example.com"}
	h := a.handler()
	session := func(owner string) string {
		t.Helper()
		token, err := a.createSession(context.Background(), owner)
		if err != nil {
			t.Fatal(err)
		}
		return token
	}
	alice, bob := session("userid:1"), session("userid:2")
	request := func(method, path, token string, form url.Values, origin string, status int) *httptest.ResponseRecorder {
		t.Helper()
		r := httptest.NewRequest(method, a.origin+path, strings.NewReader(form.Encode()))
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		if origin != "" {
			r.Header.Set("Origin", origin)
		}
		if token != "" {
			r.AddCookie(&http.Cookie{Name: sessionCookie, Value: token})
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != status {
			t.Fatalf("%s %s: got %d, want %d: %s", method, path, w.Code, status, w.Body)
		}
		return w
	}
	const target = "https://example.com/a?q=b#section"
	form := url.Values{"target": {target}}
	request("POST", "/links", "", form, a.origin, 401)
	request("POST", "/links", alice, form, "https://other.example.com", 403)
	request("POST", "/links", alice, url.Values{"target": {"javascript:alert(1)"}}, a.origin, 400)
	request("POST", "/links", alice, form, a.origin, 303)
	links, err := a.links(context.Background(), "userid:1")
	if err != nil || len(links) != 1 || !slugPattern.MatchString(links[0].Slug) {
		t.Fatalf("created links: %v, %v", links, err)
	}
	slug := links[0].Slug
	request("POST", "/links/"+slug, bob, form, a.origin, 404)
	request("POST", "/links/"+slug, bob, url.Values{"action": {"delete"}}, a.origin, 404)
	for _, method := range []string{"HEAD", "GET", "GET"} {
		w := request(method, "/"+slug, "", nil, "", 302)
		if w.Header().Get("Location") != target || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("unexpected redirect headers: %v", w.Header())
		}
	}
	public := request("GET", "/", "", nil, "", 200).Body.String()
	bobs := request("GET", "/", bob, nil, "", 200).Body.String()
	alices := request("GET", "/", alice, nil, "", 200).Body.String()
	if strings.Contains(public, slug) || strings.Contains(bobs, slug) || !strings.Contains(alices, slug) || !strings.Contains(alices, "2 clicks") {
		t.Fatal("dashboard did not isolate links or display the correct click count")
	}
	const updated = "https://example.org/new"
	request("POST", "/links/"+slug, alice, url.Values{"target": {updated}}, a.origin, 303)
	if got := request("GET", "/"+slug, "", nil, "", 302).Header().Get("Location"); got != updated {
		t.Fatalf("updated location = %s", got)
	}
	request("POST", "/links/"+slug, alice, url.Values{"action": {"delete"}}, a.origin, 303)
	request("GET", "/"+slug, "", nil, "", 404)

	for _, invalid := range []string{"healthz", "login", "callback", "logout", "links", "two/parts", "Uppercase", "-leading", strings.Repeat("a", 41)} {
		request("POST", "/links", alice, url.Values{"target": {target}, "slug": {invalid}}, a.origin, 400)
	}
	const customSlug = "summer-2026"
	request("POST", "/links", alice, url.Values{"target": {target}, "slug": {customSlug}}, a.origin, 303)
	duplicate := request("POST", "/links", bob, url.Values{"target": {updated}, "slug": {customSlug}}, a.origin, 409)
	if body := duplicate.Body.String(); !strings.Contains(body, "already taken") || !strings.Contains(body, updated) {
		t.Fatal("duplicate short path should show an error and preserve the destination")
	}
	if got := request("GET", "/"+customSlug, "", nil, "", 302).Header().Get("Location"); got != target {
		t.Fatalf("custom short path location = %s, want %s", got, target)
	}
	if body := request("GET", "/", alice, nil, "", 200).Body.String(); !strings.Contains(body, customSlug) || !strings.Contains(body, "1 click") {
		t.Fatal("dashboard should display the custom short path and its click count")
	}
	request("POST", "/links/"+customSlug, alice, url.Values{"action": {"delete"}}, a.origin, 303)
	request("GET", "/"+customSlug, "", nil, "", 404)
	request("POST", "/logout", alice, nil, a.origin, 303)
	request("POST", "/links", alice, form, a.origin, 401)
}

func TestCallbackRequiresMatchingState(t *testing.T) {
	a := &app{}
	for _, state := range []string{"", "wrong"} {
		r := httptest.NewRequest("GET", fmt.Sprintf("/callback?code=code&state=%s", state), nil)
		r.AddCookie(&http.Cookie{Name: loginCookie, Value: "right:nonce:verifier"})
		w := httptest.NewRecorder()
		a.handler().ServeHTTP(w, r)
		if w.Code != http.StatusBadRequest {
			t.Fatalf("state %q: got %d, want 400", state, w.Code)
		}
	}
}
