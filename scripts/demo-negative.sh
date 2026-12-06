#!/usr/bin/env bash
# Runnable negative cases. Each one sets up a bad situation, shows what the
# pipeline does with it, and checks that the outcome is the safe one. The
# script fails if any check does not hold.
#
#   1. unsigned image             -> promotion REJECTED
#   2. signed, but built from a feature branch -> promotion REJECTED
#   3. plain skopeo copy          -> image arrives in prod without its signatures
#   4. dev tag moved to other bytes -> digest pin wins
#
# Needs a signed main build first (make build-sign).
#
# Usage: demo-negative.sh [case...]   e.g. demo-negative.sh 3   (default: all)
source "$(dirname "$0")/lib.sh"
require crane cosign oras skopeo jq

load_last_build
good_repo=$LAST_REPO
good_digest=$LAST_DIGEST

# The negative builds record their state separately, so the last good build
# stays the default for the other make targets.
NEG_STATE="$STATE_DIR/negative"

failures=0
check() {
  local what=$1
  shift
  if "$@"; then
    printf '    %sPASS%s %s\n' "$_c_green" "$_c_reset" "$what"
  else
    printf '    %sFAIL%s %s\n' "$_c_red" "$_c_reset" "$what"
    failures=$((failures + 1))
  fi
}
rejected() { ! "$@"; }
quietly() { "$@" >/dev/null 2>&1; }

# build_variant <version> <tag> [extra env...]: build a distinct image (the
# version is compiled in, so the bytes and digest differ from the good one).
# The build's own output is kept out of the way; one summary line remains.
build_variant() {
  local version=$1 tag=$2 digest
  shift 2
  env STATE_DIR="$NEG_STATE" VERSION="$version" TAG="$tag" "$@" \
    "$ROOT/scripts/build-sign.sh" >"$ERRLOG" 2>&1 || {
    cat "$ERRLOG" >&2
    die "building $tag failed"
  }
  digest=$(sed -n 's/^DIGEST=//p' "$NEG_STATE/last-build.env")
  local how="signed and attested"
  case " $* " in *" SIGN=0 "*) how="unsigned" ;; esac
  case " $* " in *" SOURCE_REF="*) how="$how, provenance ref ${*##*SOURCE_REF=}" ;; esac
  note "built dev $APP_REPO:$tag -> $digest ($how)" >&2
  printf '%s\n' "$digest"
}

banner() {
  printf '\n%s%s%s\n' "$_c_bold" "$*" "$_c_reset"
  printf '%s\n' "$(printf '%*s' ${#1} '' | tr ' ' '-')"
}

# ------------------------------------------------------------------ 1
case_1() {
  banner "1. An unsigned image is never promoted"
  note "Someone pushes straight to dev, bypassing the signing step."
  local d
  d=$(build_variant 0.0.1-unsigned unsigned-demo SIGN=0)
  show_tree "$DEV_REGISTRY/$APP_REPO@$d"
  check "fast lane rejects the unsigned digest" \
    rejected "$ROOT/scripts/promote.sh" "$APP_REPO" "$d" unsigned-demo
  # Checks the tag, not the digest: make admission later pushes this digest
  # to prod on purpose (as hello:bypass) to show admission catching it.
  check "the fast lane put nothing in prod" \
    rejected manifest_exists "$PROD_REGISTRY/$APP_REPO:unsigned-demo"
}

# ------------------------------------------------------------------ 2
case_2() {
  banner "2. A validly signed feature-branch build is not promoted"
  note "The signature is good (same key), but the provenance records"
  note "refs/heads/feature/demo, and only main may reach prod."
  local d
  d=$(build_variant 0.0.1-feature feature-demo SOURCE_REF=refs/heads/feature/demo)
  check "signature alone verifies" quietly verify_signature "$DEV_REGISTRY/$APP_REPO@$d"
  set_identity_args
  cosign verify-attestation "${IDENTITY_ARGS[@]}" --type slsaprovenance1 \
    "$DEV_REGISTRY/$APP_REPO@$d" 2>/dev/null |
    jq -r '.payload | @base64d | fromjson |
      "    attested ref: \(.predicate.buildDefinition.externalParameters.workflow.ref)"'
  check "fast lane rejects it on provenance policy" \
    rejected "$ROOT/scripts/promote.sh" "$APP_REPO" "$d" feature-demo
  note "With keyless signing the identity check catches this even earlier:"
  note "the certificate names ...release.yml@refs/heads/feature/demo, which the"
  note "anchored --certificate-identity-regexp does not accept."
}

# ------------------------------------------------------------------ 3
case_3() {
  banner "3. A plain registry copy leaves the signatures behind"
  note "skopeo copies the image manifest and layers, byte for byte (same digest),"
  note "but not the referrers that hold the signature and attestation."
  local copy_repo="skopeo-demo/$good_repo"
  run skopeo copy --quiet --preserve-digests \
    --src-tls-verify=false --dest-tls-verify=false \
    "docker://$DEV_REGISTRY/$good_repo@$good_digest" \
    "docker://$PROD_REGISTRY/$copy_repo:copied"
  note "In dev, the image has its referrers:"
  show_tree "$DEV_REGISTRY/$good_repo@$good_digest"
  note "The skopeo copy in prod has none:"
  show_tree "$PROD_REGISTRY/$copy_repo@$good_digest"
  check "same digest arrived in prod" \
    test "$(resolve_digest "$PROD_REGISTRY/$copy_repo:copied")" = "$good_digest"
  check "but it no longer verifies there" \
    rejected quietly verify_signature "$PROD_REGISTRY/$copy_repo@$good_digest"
  note "oras copy -r (what the promoters use) copies the referrers as well."
}

# ------------------------------------------------------------------ 4
case_4() {
  banner "4. A moved tag cannot swap the bytes: the digest pin wins"
  note "The release pipeline pushed and signed $good_digest as tamper-demo and"
  note "hands that digest to the fast lane. Before promotion runs, someone"
  note "re-points the dev tag at different, unsigned bytes."
  run crane tag "$DEV_REGISTRY/$good_repo@$good_digest" tamper-demo >/dev/null
  local bad
  bad=$(build_variant 0.0.1-tampered tamper-demo SIGN=0 FORCE=1)
  note "dev tamper-demo now resolves to: $bad"
  check "the tag now points at other bytes" test "$bad" != "$good_digest"
  check "the tag no longer verifies (signatures bind to the digest)" \
    rejected quietly verify_signature "$DEV_REGISTRY/$good_repo:tamper-demo"
  check "fast lane promotes the pinned digest" \
    "$ROOT/scripts/promote.sh" "$good_repo" "$good_digest" tamper-demo
  check "prod tamper-demo is the signed digest, not the tampered one" \
    test "$(resolve_digest "$PROD_REGISTRY/$good_repo:tamper-demo")" = "$good_digest"
}

cases=("$@")
((${#cases[@]} > 0)) || cases=(1 2 3 4)
for c in "${cases[@]}"; do
  case $c in
    1 | 2 | 3 | 4) "case_$c" ;;
    *) die "unknown case: $c (expected 1-4)" ;;
  esac
done

printf '\n'
if ((failures > 0)); then
  die "$failures negative-case check(s) failed"
fi
say "All negative cases behaved safely"
