// Command promote-webhook is the fast lane's front door: a tiny HTTP
// endpoint the release pipeline calls with the digest it just signed. It
// validates the request and runs scripts/promote.sh, which does the actual
// verification and copy. It holds no promotion logic of its own.
//
//	PROMOTE_WEBHOOK_TOKEN=... go run ./tools/promote-webhook
//	curl -H "Authorization: Bearer $PROMOTE_WEBHOOK_TOKEN" \
//	  -d '{"repository":"hello","digest":"sha256:...","tag":"0.1.0-abc1234"}' \
//	  http://127.0.0.1:8090/promote
package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"flag"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

var (
	digestRE = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)
	repoRE   = regexp.MustCompile(`^[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*$`)
	tagRE    = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$`)
)

type request struct {
	Repository string `json:"repository"`
	Digest     string `json:"digest"`
	Tag        string `json:"tag"`
}

func (r request) validate() error {
	switch {
	case !repoRE.MatchString(r.Repository):
		return errors.New("invalid repository")
	case !digestRE.MatchString(r.Digest):
		return errors.New("digest must be sha256:<64 hex>; tags are not accepted")
	case !tagRE.MatchString(r.Tag):
		return errors.New("invalid tag")
	}
	return nil
}

// promoter runs the promotion for one validated request and returns its
// log output and whether the image was promoted (or already present).
type promoter func(ctx context.Context, r request) (output string, ok bool, err error)

func scriptPromoter(script string) promoter {
	return func(ctx context.Context, r request) (string, bool, error) {
		cmd := exec.CommandContext(ctx, script, r.Repository, r.Digest, r.Tag)
		cmd.Env = append(os.Environ(), "NO_COLOR=1")
		out, err := cmd.CombinedOutput()
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return string(out), false, nil // REJECTED: the script said no
		}
		return string(out), err == nil, err
	}
}

func handler(token string, promote promoter) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /promote", func(w http.ResponseWriter, req *http.Request) {
		got := strings.TrimPrefix(req.Header.Get("Authorization"), "Bearer ")
		if subtle.ConstantTimeCompare([]byte(got), []byte(token)) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		var r request
		dec := json.NewDecoder(http.MaxBytesReader(w, req.Body, 4096))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&r); err != nil {
			http.Error(w, "bad request: "+err.Error(), http.StatusBadRequest)
			return
		}
		if err := r.validate(); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		ctx, cancel := context.WithTimeout(req.Context(), 5*time.Minute)
		defer cancel()
		out, ok, err := promote(ctx, r)
		switch {
		case err != nil:
			log.Printf("promote %s@%s: %v", r.Repository, r.Digest, err)
			http.Error(w, "promotion failed to run", http.StatusInternalServerError)
		case ok:
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(out))
		default:
			w.WriteHeader(http.StatusUnprocessableEntity)
			_, _ = w.Write([]byte(out))
		}
		log.Printf("%s", strings.TrimSpace(out))
	})
	return mux
}

func main() {
	addr := flag.String("addr", "127.0.0.1:8090", "listen address")
	script := flag.String("script", "scripts/promote.sh", "fast-lane promotion script")
	flag.Parse()

	token := os.Getenv("PROMOTE_WEBHOOK_TOKEN")
	if token == "" {
		log.Fatal("PROMOTE_WEBHOOK_TOKEN must be set")
	}
	abs, err := filepath.Abs(*script)
	if err != nil {
		log.Fatal(err)
	}
	srv := &http.Server{
		Addr:              *addr,
		Handler:           handler(token, scriptPromoter(abs)),
		ReadHeaderTimeout: 5 * time.Second,
	}
	log.Printf("fast-lane webhook listening on %s, running %s", *addr, abs)
	log.Fatal(srv.ListenAndServe())
}
