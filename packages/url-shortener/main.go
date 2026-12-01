package main

import (
	"context"
	"database/sql"
	_ "embed"
	"errors"
	"html/template"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	_ "github.com/mattn/go-sqlite3"
)

//go:embed index.html
var pageHTML string

var page = template.Must(template.New("index").Parse(pageHTML))
var slugPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,39}$`)

func reservedSlug(slug string) bool {
	switch slug {
	case "healthz", "login", "callback", "logout", "links":
		return true
	default:
		return false
	}
}

type app struct {
	db                                     *sql.DB
	origin, issuer, clientID, clientSecret string
}

type link struct {
	Slug, Target string
	Clicks       int64
}

func main() {
	a := &app{
		origin: os.Getenv("ORIGIN"), issuer: os.Getenv("OIDC_ISSUER"),
		clientID: os.Getenv("OIDC_CLIENT_ID"), clientSecret: os.Getenv("OIDC_CLIENT_SECRET"),
	}
	if !httpsOrigin(a.origin) || !httpsOrigin(a.issuer) || a.clientID == "" || a.clientSecret == "" {
		log.Fatal("set ORIGIN and OIDC_ISSUER to HTTPS origins and configure OIDC_CLIENT_ID and OIDC_CLIENT_SECRET")
	}
	var err error
	a.db, err = openDB(os.Getenv("DB_PATH"))
	if err != nil {
		log.Fatal(err)
	}
	defer a.db.Close()
	server := &http.Server{
		Addr: ":8080", Handler: a.handler(),
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second,
		WriteTimeout: 30 * time.Second, IdleTimeout: 60 * time.Second,
	}
	log.Fatal(server.ListenAndServe())
}

func httpsOrigin(s string) bool {
	u, err := url.Parse(s)
	return err == nil && u.Scheme == "https" && u.Hostname() != "" && u.User == nil && s == "https://"+u.Host
}

func openDB(path string) (*sql.DB, error) {
	if path == "" {
		path = "shortener.sqlite"
	}
	path, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	dsn := (&url.URL{Scheme: "file", Path: path, RawQuery: "_busy_timeout=5000"}).String()
	db, err := sql.Open("sqlite3", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	_, err = db.Exec(`
		CREATE TABLE IF NOT EXISTS links (
			slug TEXT PRIMARY KEY, owner TEXT NOT NULL, target TEXT NOT NULL,
			clicks INTEGER NOT NULL DEFAULT 0
		);
		CREATE INDEX IF NOT EXISTS links_owner ON links(owner);
		CREATE TABLE IF NOT EXISTS sessions (
			token_hash TEXT PRIMARY KEY, owner TEXT NOT NULL, expires INTEGER NOT NULL
		);`)
	if err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

func (a *app) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", a.index)
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) })
	mux.HandleFunc("GET /login", a.login)
	mux.HandleFunc("GET /callback", a.callback)
	mux.HandleFunc("POST /logout", a.logout)
	mux.HandleFunc("POST /links", a.changeLink)
	mux.HandleFunc("POST /links/{slug}", a.changeLink)
	mux.HandleFunc("GET /{slug}", a.follow)
	protected := http.NewCrossOriginProtection().Handler(mux)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
		protected.ServeHTTP(w, r)
	})
}

func (a *app) index(w http.ResponseWriter, r *http.Request) {
	owner, err := a.owner(r)
	if err != nil {
		internalError(w, err)
		return
	}
	a.dashboard(w, r, owner, http.StatusOK, "", "", "")
}

func (a *app) dashboard(w http.ResponseWriter, r *http.Request, owner string, status int, target, slug, message string) {
	var links []link
	if owner != "" {
		var err error
		links, err = a.links(r.Context(), owner)
		if err != nil {
			internalError(w, err)
			return
		}
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(status)
	if err := page.Execute(w, struct {
		Origin                string
		SignedIn              bool
		Links                 []link
		Target, Slug, Message string
	}{a.origin, owner != "", links, target, slug, message}); err != nil {
		log.Printf("render: %v", err)
	}
}

func (a *app) links(ctx context.Context, owner string) ([]link, error) {
	rows, err := a.db.QueryContext(ctx, `SELECT slug, target, clicks FROM links WHERE owner = ? ORDER BY rowid DESC`, owner)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var links []link
	for rows.Next() {
		var l link
		if err := rows.Scan(&l.Slug, &l.Target, &l.Clicks); err != nil {
			return nil, err
		}
		links = append(links, l)
	}
	return links, rows.Err()
}

func targetURL(s string) bool {
	u, err := url.Parse(s)
	return len(s) <= 4096 && err == nil && (u.Scheme == "http" || u.Scheme == "https") &&
		u.Hostname() != "" && u.User == nil && !strings.ContainsAny(s, "\\\r\n\t")
}

func (a *app) changeLink(w http.ResponseWriter, r *http.Request) {
	owner, err := a.owner(r)
	if err != nil {
		internalError(w, err)
		return
	}
	if owner == "" {
		http.Error(w, "Sign in to manage links.", http.StatusUnauthorized)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 16<<10)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "Invalid form.", http.StatusBadRequest)
		return
	}
	slug := r.PathValue("slug")
	if slug != "" && !slugPattern.MatchString(slug) {
		http.NotFound(w, r)
		return
	}
	ctx := r.Context()
	var result sql.Result
	if slug != "" && r.PostForm.Get("action") == "delete" {
		result, err = a.db.ExecContext(ctx, `DELETE FROM links WHERE slug = ? AND owner = ?`, slug, owner)
	} else {
		target := strings.TrimSpace(r.PostForm.Get("target"))
		if slug == "" {
			a.createLink(w, r, owner, target, strings.TrimSpace(r.PostForm.Get("slug")))
			return
		}
		if !targetURL(target) {
			http.Error(w, "Enter a valid http:// or https:// URL without credentials.", http.StatusBadRequest)
			return
		}
		result, err = a.db.ExecContext(ctx, `UPDATE links SET target = ? WHERE slug = ? AND owner = ?`, target, slug, owner)
	}
	if err != nil {
		internalError(w, err)
		return
	}
	if n, _ := result.RowsAffected(); n == 0 {
		http.NotFound(w, r)
		return
	}
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

func (a *app) createLink(w http.ResponseWriter, r *http.Request, owner, target, customSlug string) {
	if !targetURL(target) {
		a.dashboard(w, r, owner, http.StatusBadRequest, target, customSlug, "Enter a valid http:// or https:// URL without credentials.")
		return
	}
	if customSlug != "" && (!slugPattern.MatchString(customSlug) || reservedSlug(customSlug)) {
		a.dashboard(w, r, owner, http.StatusBadRequest, target, customSlug, "Choose an unreserved short path of 1 to 40 lowercase letters, digits, or hyphens, starting with a letter or digit.")
		return
	}
	for range 3 {
		slug := customSlug
		if slug == "" {
			slug = randomHex(6)
		}
		result, err := a.db.ExecContext(r.Context(), `INSERT INTO links (slug, owner, target) VALUES (?, ?, ?) ON CONFLICT(slug) DO NOTHING`, slug, owner, target)
		if err != nil {
			internalError(w, err)
			return
		}
		if n, _ := result.RowsAffected(); n == 1 {
			http.Redirect(w, r, "/", http.StatusSeeOther)
			return
		}
		if customSlug != "" {
			a.dashboard(w, r, owner, http.StatusConflict, target, customSlug, "That short path is already taken. Try another one.")
			return
		}
	}
	internalError(w, errors.New("could not generate a unique slug"))
}

func (a *app) follow(w http.ResponseWriter, r *http.Request) {
	slug := r.PathValue("slug")
	if !slugPattern.MatchString(slug) {
		http.NotFound(w, r)
		return
	}
	query := `SELECT target FROM links WHERE slug = ?`
	if r.Method == http.MethodGet {
		query = `UPDATE links SET clicks = clicks + 1 WHERE slug = ? RETURNING target`
	}
	var target string
	err := a.db.QueryRowContext(r.Context(), query, slug).Scan(&target)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		http.NotFound(w, r)
	case err != nil:
		internalError(w, err)
	default:
		http.Redirect(w, r, target, http.StatusFound)
	}
}

func internalError(w http.ResponseWriter, err error) {
	log.Print(err)
	http.Error(w, "Something went wrong.", http.StatusInternalServerError)
}
