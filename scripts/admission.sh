#!/usr/bin/env bash
# Enforcement at admission: apply the Kyverno policies, then show what they
# allow and what they deny.
#
#   allowed: the promoted, signed digest from prod
#   denied:  an unsigned image pushed straight into prod (bypassing promotion)
#   denied:  the skopeo copy from demo-negative (same bytes, no signatures)
#   denied:  the signed image, but pulled from the dev registry
#   denied:  the prod image referenced by tag
#
#   init container
#   allowed: the signed digest of another promoted release
#   denied:  the unsigned image
#
#   debug container added to a running pod with kubectl debug
#   allowed: the signed digest of another promoted release
#   denied:  the unsigned image
#   denied:  the signed image, but from the dev registry
source "$(dirname "$0")/lib.sh"
require kubectl crane cosign jq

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
# expect_denied <what> <policy message pattern> <command...>
# The denial must carry the message of the rule under test, so an unrelated
# error, such as a missing pod or a webhook timeout, does not pass as one.
expect_denied() {
  local what=$1 reason=$2 out
  shift 2
  if out=$("$@" 2>&1); then
    printf '    %sUNEXPECTED ALLOW%s %s\n' "$_c_red" "$_c_reset" "$what"
    failures=$((failures + 1))
    return
  fi
  if [[ $out =~ $reason ]]; then
    printf '    %sDENIED%s  %s\n' "$_c_green" "$_c_reset" "$what"
  else
    printf '    %sWRONG REASON%s %s (expected: %s)\n' "$_c_red" "$_c_reset" "$what" "$reason"
    failures=$((failures + 1))
  fi
  printf '%s\n' "$out" | sed -e 's/^Error from server: //' -e 's/; verification details: /\n             /' |
    fold -s -w 110 | sed 's/^/             /'
}

not_signed="image is not signed by the release identity"
not_prod="images must come from the prod registry"
# Both policies insist on a digest, and the API server reports whichever
# denial reaches it first.
not_pinned="images must be pinned by digest|does not have a digest"

# The probes below ask the API server for a pod as a dry run: the request
# passes admission, but nothing is created.
pod_with_image() {
  kubectl -n hello run "probe-$RANDOM" --image="$1" --restart=Never \
    --dry-run=server >/dev/null
}
pod_with_init_image() {
  kubectl -n hello run "probe-$RANDOM" --image="$good" --restart=Never \
    --overrides="$(jq -nc --arg image "$1" '{spec: {initContainers: [{name: "init", image: $image}]}}')" \
    --dry-run=server >/dev/null
}

# other_release: the digest of a promoted release other than the deployed
# one, or empty. Kyverno records verification per image, so an init or debug
# container that reuses the main container's digest passes even when the
# policy never looks at it.
other_release() {
  local tag digest
  for tag in $(crane ls "$PROD_REGISTRY/$LAST_REPO"); do
    digest=$(resolve_digest "$PROD_REGISTRY/$LAST_REPO:$tag")
    [[ -n $digest && $digest != "$LAST_DIGEST" ]] || continue
    if verify_signature "$PROD_REGISTRY/$LAST_REPO@$digest" >/dev/null 2>&1 &&
      verify_provenance "$PROD_REGISTRY/$LAST_REPO@$digest" >/dev/null 2>&1; then
      printf '%s\n' "$digest"
      return
    fi
  done
}

say "Deploying the promoted digest: $good"
deploy() {
  sed "s|__IMAGE__|$good|" "$ROOT/deploy/k8s/hello.yaml" | kubectl apply -f - &&
    kubectl -n hello rollout status deployment/hello --timeout=180s
}
expect_allowed "signed, promoted image from prod" deploy

say "Images that must not run"
unsigned=""
unsigned_dev=$(resolve_digest "$DEV_REGISTRY/$APP_REPO:unsigned-demo")
if [[ -n $unsigned_dev ]]; then
  # Someone with push access to prod skips the promoter entirely.
  run crane copy "$DEV_REGISTRY/$APP_REPO@$unsigned_dev" "$PROD_REGISTRY/$APP_REPO:bypass" 2>/dev/null
  unsigned="$PROD_REGISTRY/$APP_REPO@$unsigned_dev"
  expect_denied "unsigned image pushed directly to prod" "$not_signed" pod_with_image "$unsigned"
else
  note "skipping the unsigned cases: run make demo-negative first"
fi

if manifest_exists "$PROD_REGISTRY/skopeo-demo/$LAST_REPO@$LAST_DIGEST"; then
  expect_denied "same bytes copied without signatures (skopeo-demo)" "$not_signed" \
    pod_with_image "$PROD_REGISTRY/skopeo-demo/$LAST_REPO@$LAST_DIGEST"
else
  note "skipping the plain-copy case: run make demo-negative first"
fi

dev_image="$DEV_REGISTRY/$LAST_REPO@$LAST_DIGEST"
expect_denied "signed image, but from the dev registry" "$not_prod" pod_with_image "$dev_image"
expect_denied "prod image referenced by tag instead of digest" "$not_pinned" \
  pod_with_image "$PROD_REGISTRY/$LAST_REPO:$LAST_TAG"

other=$(other_release)
if [[ -n $other ]]; then
  other="$PROD_REGISTRY/$LAST_REPO@$other"
else
  note "skipping the signed init and debug container cases: promote a second release first"
  note "(make build-sign promote VERSION=0.2.0, then make admission)"
fi

say "Init containers"
[[ -z $other ]] ||
  expect_allowed "signed init container from another release" pod_with_init_image "$other"
[[ -z $unsigned ]] ||
  expect_denied "unsigned init container beside a signed main container" "$not_signed" \
    pod_with_init_image "$unsigned"

say "Debug containers added to a running pod with kubectl debug"
# kubectl debug has no dry run, and a container it adds cannot be removed
# again, so these requests go to a pod of their own.
debug_pod="debug-target-$RANDOM"
add_debug_container() {
  kubectl -n hello debug "$debug_pod" --quiet --image="$1"
}
kubectl -n hello run "$debug_pod" --image="$good" --restart=Never >/dev/null
trap 'kubectl -n hello delete pod "$debug_pod" --now --ignore-not-found >/dev/null 2>&1; rm -f "$ERRLOG"' EXIT
kubectl -n hello wait --for=condition=Ready "pod/$debug_pod" --timeout=60s >/dev/null
[[ -z $other ]] ||
  expect_allowed "signed debug container from another release" add_debug_container "$other"
[[ -z $unsigned ]] ||
  expect_denied "unsigned debug container" "$not_signed" add_debug_container "$unsigned"
expect_denied "debug container from the dev registry" "$not_prod" add_debug_container "$dev_image"
kubectl -n hello delete pod "$debug_pod" --now >/dev/null

printf '\n'
((failures == 0)) || die "$failures admission expectation(s) failed"
run kubectl -n hello get pods -o wide
say "Admission behaves as expected"
