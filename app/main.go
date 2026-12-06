// Command hello is a minimal HTTP service used as the payload of the signed
// promotion pipeline. It reports the version and source revision it was
// built from so a running pod can be tied back to a commit.
package main

import (
	"encoding/json"
	"html/template"
	"log"
	"net/http"
	"os"
	"strings"
	"time"
)

// Set at build time with -ldflags "-X main.version=... -X main.revision=...".
var (
	version  = "dev"
	revision = "unknown"
)

type info struct {
	Message  string `json:"message"`
	Version  string `json:"version"`
	Revision string `json:"revision"`
}

// page is what a browser sees; API clients get JSON.
var page = template.Must(template.New("page").Parse(`<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>hello</title>
<style>
  body { font: 16px/1.5 system-ui, sans-serif; margin: 0; min-height: 100vh;
         display: grid; place-items: center; background: #f6f7f9; color: #1d2330; }
  main { background: #fff; border: 1px solid #dde1e8; border-radius: 12px;
         padding: 2rem 2.5rem; box-shadow: 0 1px 3px rgba(0,0,0,.06); }
  h1 { margin: 0 0 1rem; font-size: 1.75rem; }
  dl { display: grid; grid-template-columns: auto 1fr; gap: .35rem 1.25rem; margin: 0; }
  dt { color: #5b6476; }
  dd { margin: 0; font-family: ui-monospace, monospace; }
</style>
</head>
<body>
<main>
  <h1>{{.Message}}</h1>
  <dl>
    <dt>version</dt><dd>{{.Version}}</dd>
    <dt>revision</dt><dd>{{.Revision}}</dd>
  </dl>
</main>
</body>
</html>
`))

func newMux() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		body := info{Message: "hello, world", Version: version, Revision: revision}
		if strings.Contains(r.Header.Get("Accept"), "text/html") {
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			_ = page.Execute(w, body)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(body)
	})
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	return mux
}

func main() {
	addr := ":8080"
	if port := os.Getenv("PORT"); port != "" {
		addr = ":" + port
	}
	srv := &http.Server{
		Addr:              addr,
		Handler:           newMux(),
		ReadHeaderTimeout: 5 * time.Second,
	}
	log.Printf("hello %s (%s) listening on %s", version, revision, addr)
	log.Fatal(srv.ListenAndServe())
}
