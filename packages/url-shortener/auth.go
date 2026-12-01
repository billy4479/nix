package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/hex"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"golang.org/x/oauth2"
)

const (
	sessionCookie = "__Host-shortener-session"
	loginCookie   = "__Host-shortener-login"
	sessionTTL    = 12 * time.Hour
)

var oidcHTTP = &http.Client{Timeout: 10 * time.Second}

func randomHex(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return hex.EncodeToString(b)
}

func tokenHash(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

func setCookie(w http.ResponseWriter, name, value string, maxAge int) {
	http.SetCookie(w, &http.Cookie{Name: name, Value: value, Path: "/", MaxAge: maxAge,
		Secure: true, HttpOnly: true, SameSite: http.SameSiteLaxMode})
}

func (a *app) oidcConfig(ctx context.Context) (*oidc.Provider, oauth2.Config, error) {
	provider, err := oidc.NewProvider(ctx, a.issuer)
	if err != nil {
		return nil, oauth2.Config{}, err
	}
	endpoint := provider.Endpoint()
	endpoint.AuthStyle = oauth2.AuthStyleInParams
	return provider, oauth2.Config{
		ClientID: a.clientID, ClientSecret: a.clientSecret, Endpoint: endpoint,
		RedirectURL: a.origin + "/callback", Scopes: []string{oidc.ScopeOpenID},
	}, nil
}

func (a *app) login(w http.ResponseWriter, r *http.Request) {
	ctx := oidc.ClientContext(r.Context(), oidcHTTP)
	_, config, err := a.oidcConfig(ctx)
	if err != nil {
		http.Error(w, "Tailnet login is temporarily unavailable.", http.StatusBadGateway)
		return
	}
	state, nonce, verifier := randomHex(32), randomHex(32), oauth2.GenerateVerifier()
	setCookie(w, loginCookie, state+":"+nonce+":"+verifier, 300)
	http.Redirect(w, r, config.AuthCodeURL(state, oidc.Nonce(nonce), oauth2.S256ChallengeOption(verifier)), http.StatusFound)
}

func (a *app) callback(w http.ResponseWriter, r *http.Request) {
	cookie, err := r.Cookie(loginCookie)
	query := r.URL.Query()
	if err != nil {
		http.Error(w, "Start sign-in again from the home page.", http.StatusBadRequest)
		return
	}
	parts := strings.Split(cookie.Value, ":")
	if len(parts) != 3 || query.Get("state") == "" || subtle.ConstantTimeCompare([]byte(query.Get("state")), []byte(parts[0])) != 1 {
		http.Error(w, "Start sign-in again from the home page.", http.StatusBadRequest)
		return
	}
	setCookie(w, loginCookie, "", -1)
	if query.Get("code") == "" {
		http.Error(w, "Tailnet sign-in was not completed.", http.StatusUnauthorized)
		return
	}
	ctx, cancel := context.WithTimeout(oidc.ClientContext(r.Context(), oidcHTTP), 20*time.Second)
	defer cancel()
	provider, config, err := a.oidcConfig(ctx)
	if err != nil {
		http.Error(w, "Tailnet login is temporarily unavailable.", http.StatusBadGateway)
		return
	}
	token, err := config.Exchange(ctx, query.Get("code"), oauth2.VerifierOption(parts[2]))
	if err != nil {
		http.Error(w, "Tailnet sign-in could not be completed.", http.StatusBadGateway)
		return
	}
	raw, _ := token.Extra("id_token").(string)
	id, err := provider.Verifier(&oidc.Config{ClientID: a.clientID}).Verify(ctx, raw)
	if err != nil || id.Nonce != parts[1] || id.Subject == "" {
		http.Error(w, "Tailnet identity could not be verified.", http.StatusUnauthorized)
		return
	}
	if err := a.deleteSession(r); err != nil {
		internalError(w, err)
		return
	}
	session, err := a.createSession(ctx, id.Subject)
	if err != nil {
		internalError(w, err)
		return
	}
	setCookie(w, sessionCookie, session, int(sessionTTL.Seconds()))
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

func (a *app) createSession(ctx context.Context, owner string) (string, error) {
	now := time.Now()
	if _, err := a.db.ExecContext(ctx, `DELETE FROM sessions WHERE expires <= ?`, now.Unix()); err != nil {
		return "", err
	}
	token := randomHex(32)
	_, err := a.db.ExecContext(ctx, `INSERT INTO sessions (token_hash, owner, expires) VALUES (?, ?, ?)`,
		tokenHash(token), owner, now.Add(sessionTTL).Unix())
	return token, err
}

func (a *app) owner(r *http.Request) (string, error) {
	cookie, err := r.Cookie(sessionCookie)
	if err != nil {
		return "", nil
	}
	var owner string
	err = a.db.QueryRowContext(r.Context(), `SELECT owner FROM sessions WHERE token_hash = ? AND expires > ?`,
		tokenHash(cookie.Value), time.Now().Unix()).Scan(&owner)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	return owner, err
}

func (a *app) deleteSession(r *http.Request) error {
	if cookie, err := r.Cookie(sessionCookie); err == nil {
		_, err = a.db.ExecContext(r.Context(), `DELETE FROM sessions WHERE token_hash = ?`, tokenHash(cookie.Value))
		return err
	}
	return nil
}

func (a *app) logout(w http.ResponseWriter, r *http.Request) {
	if err := a.deleteSession(r); err != nil {
		internalError(w, err)
		return
	}
	setCookie(w, sessionCookie, "", -1)
	setCookie(w, loginCookie, "", -1)
	http.Redirect(w, r, "/", http.StatusSeeOther)
}
