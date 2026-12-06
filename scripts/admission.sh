#!/usr/bin/env bash
# Enforcement at admission: apply the Kyverno policies, then show one pod
# that is allowed and several that are denied.
#
#   allowed: the promoted, signed digest from prod
#   denied:  an unsigned image pushed straight into prod (bypassing promotion)
#   denied:  the skopeo copy from demo-negative (same bytes, no signatures)
#   denied:  the signed image, but pulled from the dev registry
source "$(dirname "$0")/lib.sh"
require kubectl crane

load_last_build
good="$PROD_REGISTRY/$LAST_REPO@$LAST_DIGEST"
manifest_exists "$good" || die "$good is not in prod yet (run: make promote)"

# render_policy <file>: substitute the public key, keeping the indentation
# of the placeholder line.
render_policy() {
  local line indent k
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == *__COSIGN_PUBLIC_KEY__* ]]; then
      indent=${line%%__COSIGN_PUBLIC_KEY__*}
      while IFS= read -r k; do printf '%s%s\n' "$indent" "$k"; done <"$COSIGN_PUB"
    else
      printf '%s\n' "$line"
    fi
  done <"$1"
}

[[ -f $COSIGN_PUB ]] || die "no public key at $COSIGN_PUB (run: make keys)"

# Kyverno's pods can report Ready a little before its webhook accepts
# connections; wait until a server-side dry run of a policy goes through.
say "Waiting for the Kyverno webhook"
for _ in $(seq 1 60); do
  kubectl apply --dry-run=server -f "$ROOT/deploy/kyverno/restrict-registry.yaml" >/dev/null 2>&1 && break
  sleep 2
done
kubectl apply --dry-run=server -f "$ROOT/deploy/kyverno/restrict-registry.yaml" >/dev/null ||
  die "the Kyverno webhook is not answering"

say "Applying admission policies"
kubectl create namespace hello --dry-run=client -o yaml | kubectl apply -f - >/dev/null
run kubectl apply -f "$ROOT/deploy/kyverno/restrict-registry.yaml"
render_policy "$ROOT/deploy/kyverno/require-signed-images.yaml" | run kubectl apply -f -
run kubectl wait --for=jsonpath='{.status.conditionStatus.ready}'=true --timeout=120s \
  validatingpolicy/prod-registry-only imagevalidatingpolicy/require-signed-images

failures=0
expect_allowed() {
  local what=$1
  shift
  if "$@"; then
    printf '    %sALLOWED%s %s\n' "$_c_green" "$_c_reset" "$what"
  else
    printf '    %sFAILED%s %s (denied or did not become ready)\n' "$_c_red" "$_c_reset" "$what"
    failures=$((failures + 1))
  fi
}
expect_denied() {
  local what=$1 image=$2 out
  if out=$(kubectl -n hello run "probe-$RANDOM" --image="$image" --restart=Never \
    --dry-run=server -o name 2>&1); then
    printf '    %sUNEXPECTED ALLOW%s %s\n' "$_c_red" "$_c_reset" "$what"
    failures=$((failures + 1))
  else
    printf '    %sDENIED%s  %s\n' "$_c_green" "$_c_reset" "$what"
    printf '%s\n' "$out" | sed -e 's/^Error from server: //' -e 's/; verification details: /\n             /' |
      fold -s -w 110 | sed 's/^/             /'
  fi
}

say "Deploying the promoted digest: $good"
deploy() {
  sed "s|__IMAGE__|$good|" "$ROOT/deploy/k8s/hello.yaml" | kubectl apply -f - &&
    kubectl -n hello rollout status deployment/hello --timeout=180s
}
expect_allowed "signed, promoted image from prod" deploy

say "Images that must not run"
unsigned_dev=$(resolve_digest "$DEV_REGISTRY/$APP_REPO:unsigned-demo")
if [[ -n $unsigned_dev ]]; then
  # Someone with push access to prod skips the promoter entirely.
  run crane copy "$DEV_REGISTRY/$APP_REPO@$unsigned_dev" "$PROD_REGISTRY/$APP_REPO:bypass" 2>/dev/null
  expect_denied "unsigned image pushed directly to prod" "$PROD_REGISTRY/$APP_REPO@$unsigned_dev"
else
  note "skipping the unsigned case: run make demo-negative first"
fi

if manifest_exists "$PROD_REGISTRY/skopeo-demo/$LAST_REPO@$LAST_DIGEST"; then
  expect_denied "same bytes copied without signatures (skopeo-demo)" \
    "$PROD_REGISTRY/skopeo-demo/$LAST_REPO@$LAST_DIGEST"
else
  note "skipping the plain-copy case: run make demo-negative first"
fi

expect_denied "signed image, but from the dev registry" "$DEV_REGISTRY/$LAST_REPO@$LAST_DIGEST"
expect_denied "prod image referenced by tag instead of digest" "$PROD_REGISTRY/$LAST_REPO:$LAST_TAG"

printf '\n'
((failures == 0)) || die "$failures admission expectation(s) failed"
run kubectl -n hello get pods -o wide
say "Admission behaves as expected"
