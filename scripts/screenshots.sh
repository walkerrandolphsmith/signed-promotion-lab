#!/usr/bin/env bash
# Regenerate the README screenshots in docs/images/ from a fresh run.
#
# This RESETS the environment first (scripts/down.sh), then runs the whole
# story and renders each step's terminal output to a PNG with freeze
# (brew install charmbracelet/tap/freeze). The hello app's browser view is
# captured with chrome-devtools-axi in its own isolated, headless browser;
# that image is skipped if the tool is not installed.
#
# Before rendering, every capture is scrubbed of the checkout path, the home
# directory and the local user name, and checked for key material. A capture
# that still contains any of them aborts the script.
source "$(dirname "$0")/lib.sh"
require freeze docker kind kubectl helm crane cosign oras skopeo jq curl

OUT="$ROOT/docs/images"
RAW=$(mktemp -d "${TMPDIR:-/tmp}/screenshots.XXXXXX")
PF_PID=""
cleanup() {
  if [[ -n $PF_PID ]]; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
  fi
  rm -rf "$RAW" "$ERRLOG"
}
trap cleanup EXIT

export FORCE_COLOR=1
FREEZE_ARGS=(
  --language ansi
  --theme dracula
  --window
  --width 1600
  --wrap 175
  --font.size 14
  --font.ligatures=false
  --line-height 1.3
  --padding 20
  --margin 0
  --border.radius 8
)

user_name=$(id -un)

# sanitize: make captures safe to publish and independent of where the
# repository is checked out. cosign tree's emoji are dropped because the
# rendering font has no emoji glyphs.
sanitize() {
  sed -e "s|$ROOT/||g" \
    -e "s|$ROOT|.|g" \
    -e "s|$HOME|~|g" \
    -e "s|$user_name|user|g" \
    -e 's/\r//g' \
    -e 's/📦 //g; s/🔗 //g; s/🍒 //g'
}

leak_check() {
  local file=$1
  if grep -q -e "$HOME" -e "$user_name" -e 'PRIVATE KEY' -e 'BEGIN PUBLIC KEY' \
    -e 'BEGIN ENCRYPTED' -e 'Bearer ' "$file"; then
    die "capture $(basename "$file") still contains a path, user name or key material"
  fi
}

# prompt <text>: print a neutral shell prompt line inside a capture.
prompt() {
  printf '%s$%s %s%s%s\n' "$_c_green" "$_c_reset" "$_c_bold" "$*" "$_c_reset"
}

# capture <name> <shown command> <command...>
# Runs the command from the repository root, records its output (stdout and
# stderr) under a neutral prompt, and renders docs/images/<name>.png.
capture() {
  local name=$1 shown=$2
  shift 2
  say "Capturing $name"
  {
    [[ -z $shown ]] || prompt "$shown"
    (cd "$ROOT" && "$@") 2>&1
  } >"$RAW/$name.ansi" || {
    cat "$RAW/$name.ansi" >&2
    die "step for $name failed"
  }
  sanitize <"$RAW/$name.ansi" >"$RAW/$name.clean"
  leak_check "$RAW/$name.clean"
  freeze "${FREEZE_ARGS[@]}" --output "$OUT/$name.png" <"$RAW/$name.clean" >/dev/null
  chmod 644 "$OUT/$name.png"
  note "docs/images/$name.png"
}

quiet() { "$@" >/dev/null 2>&1 || die "setup step failed: $*"; }

# --------------------------------------------------------------- steps

verify_both() {
  local image="$PROD_REGISTRY/$LAST_REPO@$LAST_DIGEST"
  set_identity_args
  prompt "cosign verify --key keys/cosign.pub --insecure-ignore-tlog=true $image"
  cosign verify "${IDENTITY_ARGS[@]}" "$image" | jq -c '.[].critical'
  printf '\n'
  prompt "cosign verify-attestation --key keys/cosign.pub --insecure-ignore-tlog=true \\
    --type slsaprovenance1 --policy policy/provenance.rego $image"
  cosign verify-attestation "${IDENTITY_ARGS[@]}" --type slsaprovenance1 \
    --policy "$PROVENANCE_POLICY" "$image" |
    jq '.payload | @base64d | fromjson | .predicate.buildDefinition'
}

hello_in_cluster() {
  prompt "kubectl -n hello get deploy,pods -o wide"
  kubectl -n hello get deploy,pods -o wide
  printf '\n'
  prompt "kubectl -n hello get pod -l app=hello -o jsonpath='{..imageID}'"
  kubectl -n hello get pod -l app=hello --field-selector=status.phase=Running \
    -o jsonpath='{..imageID}'
  printf '\n\n'
  prompt "kubectl -n hello port-forward deploy/hello 18080:8080 &"
  prompt "curl -s localhost:18080/ | jq"
  curl -fsS localhost:18080/ | jq
}

port_forward() {
  kubectl -n hello port-forward deploy/hello 18080:8080 >/dev/null 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 30); do
    curl -fsS localhost:18080/healthz >/dev/null 2>&1 && return 0
    sleep 1
  done
  die "port-forward to the hello app did not come up"
}

# axi <args>: one chrome-devtools-axi step in the capture's own session,
# retried because the browser bridge can need a moment on a cold start.
axi() {
  local out attempt
  for attempt in 1 2 3; do
    if out=$(CHROME_DEVTOOLS_AXI_SESSION=signed-promotion-screenshots \
      chrome-devtools-axi "$@" 2>&1); then
      return 0
    fi
    sleep $((attempt * 2))
  done
  printf '%s\n' "$out" >&2
  return 1
}

browser_shot() {
  if ! command -v chrome-devtools-axi >/dev/null 2>&1; then
    note "chrome-devtools-axi not installed; skipping the browser screenshot"
    return 0
  fi
  say "Capturing hello-browser (isolated headless Chrome)"
  # A named session gets its own isolated browser, separate from any
  # Chrome the user has open. A page must be open before it can be resized.
  axi newpage http://localhost:18080/
  axi resize 900 520
  axi wait "hello, world"
  axi screenshot "$OUT/hello-browser.png"
  axi stop || true
  chmod 644 "$OUT/hello-browser.png"
  note "docs/images/hello-browser.png"
}

# --------------------------------------------------------------- run

mkdir -p "$OUT"
say "Resetting the environment for a clean capture"
quiet "$ROOT/scripts/down.sh"
quiet "$ROOT/scripts/up.sh"
quiet "$ROOT/scripts/keys.sh"

capture 01-build-sign "make build-sign" env VERSION=0.1.0 scripts/build-sign.sh
capture 02-fast-lane "make promote" scripts/promote.sh
load_last_build
capture 03-verify "" verify_both
capture 04-prod-tree "cosign tree $PROD_REGISTRY/$LAST_REPO@$LAST_DIGEST" \
  cosign tree "$PROD_REGISTRY/$LAST_REPO@$LAST_DIGEST"

# A second release whose fast-lane call is "lost": the fallback promoter
# picks it up below, next to the images it must skip or reject.
quiet env VERSION=0.2.0 "$ROOT/scripts/build-sign.sh"

capture 05-negative-unsigned "scripts/demo-negative.sh 1" scripts/demo-negative.sh 1
capture 06-negative-feature-branch "scripts/demo-negative.sh 2" scripts/demo-negative.sh 2
capture 07-negative-plain-copy "scripts/demo-negative.sh 3" scripts/demo-negative.sh 3
capture 08-negative-moved-tag "scripts/demo-negative.sh 4" scripts/demo-negative.sh 4
capture 09-fallback-promoter "make promoter" scripts/promoter.sh

quiet "$ROOT/scripts/cluster.sh"
capture 10-admission "make admission" scripts/admission.sh
port_forward
capture 11-hello-in-cluster "" hello_in_cluster
browser_shot
capture 12-trace "make trace" scripts/trace.sh

say "Screenshots written to docs/images/"
