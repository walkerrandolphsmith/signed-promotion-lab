# shellcheck shell=bash
# Shared settings and helpers for the demo scripts. Source it; do not run it.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT

DEV_REGISTRY="${DEV_REGISTRY:-localhost:5001}"
PROD_REGISTRY="${PROD_REGISTRY:-localhost:5002}"
APP_REPO="${APP_REPO:-hello}"

KEY_DIR="${KEY_DIR:-$ROOT/keys}"
COSIGN_KEY="${COSIGN_KEY:-$KEY_DIR/cosign.key}"
COSIGN_PUB="${COSIGN_PUB:-$KEY_DIR/cosign.pub}"
# The demo key pair has an empty password. Set COSIGN_PASSWORD to use one.
export COSIGN_PASSWORD="${COSIGN_PASSWORD:-}"

# A signing config that lists no transparency log and no timestamp
# authority: signatures and attestations are written to the registry only and
# nothing is sent to the public Sigstore instance.
SIGNING_CONFIG="${SIGNING_CONFIG:-$ROOT/deploy/cosign/signing-config.offline.json}"

PROVENANCE_POLICY="${PROVENANCE_POLICY:-$ROOT/policy/provenance.rego}"

# VERIFY_MODE=key     verify against the local public key (works today)
# VERIFY_MODE=keyless verify a GitHub Actions keyless signature, anchored to
#                     the release workflow on main (needs a real GitHub run,
#                     Fulcio certificates and Rekor entries)
VERIFY_MODE="${VERIFY_MODE:-key}"
KEYLESS_IDENTITY_REGEXP="${KEYLESS_IDENTITY_REGEXP:-^https://github\.com/example-org/signed-promotion-lab/\.github/workflows/release\.yml@refs/heads/main$}"
KEYLESS_OIDC_ISSUER="${KEYLESS_OIDC_ISSUER:-https://token.actions.githubusercontent.com}"

STATE_DIR="${STATE_DIR:-$ROOT/.demo}"

# Scratch file for capturing tool errors; removed when the script exits.
ERRLOG=$(mktemp "${TMPDIR:-/tmp}/signed-promotion.XXXXXX")
trap 'rm -f "$ERRLOG"' EXIT

DIGEST_RE='^sha256:[0-9a-f]{64}$'
NAME_RE='^[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*$'
TAG_RE='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'

# ---------------------------------------------------------------- output

# FORCE_COLOR=1 keeps colors when output is captured (make screenshots).
if [[ -z "${NO_COLOR:-}" && ( -t 1 || -n "${FORCE_COLOR:-}" ) ]]; then
  # Colors are bold variants in a single escape sequence: some ANSI
  # renderers (freeze among them) drop a color followed by a separate bold.
  _c_bold=$'\033[1m' _c_dim=$'\033[2m' _c_red=$'\033[1;31m' _c_green=$'\033[1;32m'
  _c_yellow=$'\033[1;33m' _c_blue=$'\033[1;34m' _c_reset=$'\033[0m'
else
  _c_bold='' _c_dim='' _c_red='' _c_green='' _c_yellow='' _c_blue='' _c_reset=''
fi

say() { printf '%s==>%s %s\n' "$_c_blue" "$_c_reset" "$*"; }
note() { printf '%s    %s%s\n' "$_c_dim" "$*" "$_c_reset"; }
die() { printf '%serror:%s %s\n' "$_c_red" "$_c_reset" "$*" >&2; exit 1; }

# Show a command (on stderr, so stdout stays pipeable), then run it.
run() {
  local shown="$*"
  printf '%s$ %s%s\n' "$_c_dim" "${shown//$ROOT\//}" "$_c_reset" >&2
  "$@"
}

# One line per promotion decision, easy to grep:
#   2026-01-01T00:00:00Z COPIED   hello:0.1.0-abc1234 sha256:... reason
promo_log() {
  local verdict=$1 ref=$2 digest=$3 reason=${4:-}
  local color
  case $verdict in
    COPIED) color=$_c_green ;;
    SKIPPED) color=$_c_yellow ;;
    REJECTED) color=$_c_red ;;
    *) color='' ;;
  esac
  printf '%s %s%-8s%s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "$color" "$verdict" "$_c_reset" "$ref" "$digest" "$reason"
}

require() {
  local missing=()
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  ((${#missing[@]} == 0)) || die "missing tools: ${missing[*]} (see README: Prerequisites)"
}

# ---------------------------------------------------------------- registry

# Digest a tag currently points at, or empty if the tag does not exist.
resolve_digest() {
  crane digest "$1" 2>/dev/null || true
}

manifest_exists() {
  crane manifest "$1" >/dev/null 2>&1
}

# ---------------------------------------------------------------- state

# build-sign.sh records the build it just made so later steps can default
# to it. Sets LAST_REPO, LAST_TAG and LAST_DIGEST.
save_last_build() {
  mkdir -p "$STATE_DIR"
  printf 'REPO=%s\nTAG=%s\nDIGEST=%s\n' "$1" "$2" "$3" >"$STATE_DIR/last-build.env"
}

# shellcheck disable=SC2034 # read by the scripts that source this file
load_last_build() {
  local file="$STATE_DIR/last-build.env"
  [[ -f $file ]] || die "no recorded build in $file (run: make build-sign)"
  LAST_REPO=$(sed -n 's/^REPO=//p' "$file")
  LAST_TAG=$(sed -n 's/^TAG=//p' "$file")
  LAST_DIGEST=$(sed -n 's/^DIGEST=//p' "$file")
}

# ---------------------------------------------------------------- cosign

# Sets IDENTITY_ARGS: the cosign flags that say whose signature we accept.
set_identity_args() {
  case $VERIFY_MODE in
    key)
      [[ -f $COSIGN_PUB ]] || die "no public key at $COSIGN_PUB (run: make keys)"
      # The local signatures were never logged in Rekor, so skip that check.
      IDENTITY_ARGS=(--key "$COSIGN_PUB" --insecure-ignore-tlog=true)
      ;;
    keyless)
      # Anchored identity: the certificate must name the release workflow on
      # main, issued to a GitHub Actions OIDC token. Rekor inclusion is
      # checked against the public Sigstore trust root.
      IDENTITY_ARGS=(
        --certificate-identity-regexp "$KEYLESS_IDENTITY_REGEXP"
        --certificate-oidc-issuer "$KEYLESS_OIDC_ISSUER"
      )
      ;;
    *) die "VERIFY_MODE must be key or keyless, got: $VERIFY_MODE" ;;
  esac
}

# verify_signature <image@digest>
verify_signature() {
  set_identity_args
  cosign verify "${IDENTITY_ARGS[@]}" "$1"
}

# verify_provenance <image@digest>: the attestation must be signed by the
# same identity and its predicate must satisfy policy/provenance.rego.
verify_provenance() {
  set_identity_args
  cosign verify-attestation "${IDENTITY_ARGS[@]}" \
    --type slsaprovenance1 \
    --policy "$PROVENANCE_POLICY" \
    "$1"
}

# show_tree <image>: cosign tree, always ending with a newline.
show_tree() {
  local out
  printf '%s$ cosign tree %s%s\n' "$_c_dim" "$1" "$_c_reset" >&2
  out=$(cosign tree "$1" 2>&1) || true
  printf '%s\n' "$out"
}

# attested_ref <image@digest>: the source ref recorded in the provenance,
# read after the attestation's signature has been verified.
attested_ref() {
  set_identity_args
  cosign verify-attestation "${IDENTITY_ARGS[@]}" --type slsaprovenance1 "$1" 2>/dev/null |
    jq -r '.payload | @base64d | fromjson |
      .predicate.buildDefinition.externalParameters.workflow.ref // "none"' |
    head -n 1
}

# ---------------------------------------------------------------- promotion

# promote_digest <repo> <digest> <tag>
#
# The single promotion decision shared by the fast lane (scripts/promote.sh)
# and the fallback promoter (scripts/promoter.sh). Everything is addressed by
# digest: the tag only names the result in prod.
#
# Returns 0 for COPIED or SKIPPED, 1 for REJECTED.
promote_digest() {
  local repo=$1 digest=$2 tag=$3
  local src="$DEV_REGISTRY/$repo@$digest"
  local dst="$PROD_REGISTRY/$repo"
  local ref="$repo:$tag"
  local errlog=$ERRLOG

  [[ $digest =~ $DIGEST_RE ]] || { promo_log REJECTED "$ref" "$digest" "not a sha256 digest"; return 1; }
  [[ $repo =~ $NAME_RE ]] || { promo_log REJECTED "$ref" "$digest" "invalid repository name"; return 1; }
  [[ $tag =~ $TAG_RE ]] || { promo_log REJECTED "$ref" "$digest" "invalid tag"; return 1; }

  local prod_digest
  prod_digest=$(resolve_digest "$dst:$tag")
  if [[ -n $prod_digest ]]; then
    if [[ $prod_digest == "$digest" ]]; then
      promo_log SKIPPED "$ref" "$digest" "already in prod"
      return 0
    fi
    promo_log REJECTED "$ref" "$digest" "prod tag already points at $prod_digest; prod tags are immutable"
    return 1
  fi

  if ! manifest_exists "$src"; then
    promo_log REJECTED "$ref" "$digest" "digest not found in dev"
    return 1
  fi

  if ! verify_signature "$src" >/dev/null 2>"$errlog"; then
    promo_log REJECTED "$ref" "$digest" "signature: $(last_error "$errlog")"
    return 1
  fi

  if ! verify_provenance "$src" >/dev/null 2>"$errlog"; then
    if grep -q 'validation error' "$errlog"; then
      # Signed by the right identity, but the content fails the policy.
      promo_log REJECTED "$ref" "$digest" \
        "provenance policy: attested ref $(attested_ref "$src"), only refs/heads/main may be promoted"
    else
      promo_log REJECTED "$ref" "$digest" "provenance: $(last_error "$errlog")"
    fi
    return 1
  fi

  # -r copies the referrers too: the signature and the provenance
  # attestation travel with the image instead of being left behind in dev.
  if ! oras copy --recursive --from-plain-http --to-plain-http \
    "$src" "$dst:$tag" >/dev/null 2>"$errlog"; then
    promo_log REJECTED "$ref" "$digest" "copy failed: $(last_error "$errlog")"
    return 1
  fi

  # Trust but verify: the copy must verify against prod on its own.
  if ! verify_signature "$dst@$digest" >/dev/null 2>"$errlog"; then
    promo_log REJECTED "$ref" "$digest" "copied but does not verify in prod: $(last_error "$errlog")"
    return 1
  fi

  promo_log COPIED "$ref" "$digest" "signature and provenance verified; referrers copied"
}

# Last meaningful line of a cosign/oras error log, for a one-line reason.
last_error() {
  grep -v -e '^\s*$' -e '^error during command execution' "$1" | tail -n 1 |
    sed -e 's/^Error: //' | cut -c1-160
}
