// Command hello is a minimal HTTP service used as the payload of the signed
// promotion pipeline. It reports the version and source revision it was
// built from so a running pod can be tied back to a commit.
package main

import (
	"encoding/json"
	"log"
	"net/http"
	"os"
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

func newMux() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(info{
			Message:  "hello, world",
			Version:  version,
			Revision: revision,
		})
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
