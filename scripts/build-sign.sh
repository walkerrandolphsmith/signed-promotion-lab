#!/usr/bin/env bash
# Local stand-in for the release workflow: build the app once, push it to the
# dev registry, then sign the pushed digest and attach a SLSA provenance
# attestation, using the local key pair and no transparency log.
#
# Environment:
#   VERSION     app version (default: contents of app/VERSION)
#   TAG         dev tag (default <VERSION>-<short commit>)
#   SOURCE_REF  ref recorded in the provenance (default refs/heads/main: this
#               script plays the role of the main-branch release workflow;
#               demo-negative overrides it to show a feature-branch build)
#   SIGN        set to 0 to push without signing or attesting
#   FORCE       set to 1 to rebuild even if the dev tag already exists
source "$(dirname "$0")/lib.sh"
require docker crane cosign jq git

VERSION="${VERSION:-$(cat "$ROOT/app/VERSION")}"
SOURCE_REF="${SOURCE_REF:-refs/heads/main}"
SOURCE_REPO_URI="${SOURCE_REPO_URI:-https://github.com/example-org/signed-promotion-lab}"
SIGN="${SIGN:-1}"
FORCE="${FORCE:-0}"

commit=$(git -C "$ROOT" rev-parse HEAD)
short=${commit:0:7}
TAG="${TAG:-$VERSION-$short}"
created=$(TZ=UTC git -C "$ROOT" log -1 --date=format-local:%Y-%m-%dT%H:%M:%SZ --format=%cd)
dev_tag="$DEV_REGISTRY/$APP_REPO:$TAG"

[[ $TAG =~ $TAG_RE ]] || die "invalid tag: $TAG"
if [[ -n $(git -C "$ROOT" status --porcelain -- . ':!docs/images') ]]; then
  note "warning: the working tree has uncommitted changes; provenance names $short"
fi

digest=$(resolve_digest "$dev_tag")
reused=0
if [[ -n $digest && $FORCE != 1 ]]; then
  say "Build once: $dev_tag already exists at $digest (FORCE=1 rebuilds)"
  reused=1
else
  say "Building $dev_tag from commit $short"
  run docker buildx build \
    --provenance=false --sbom=false \
    --build-arg "VERSION=$VERSION" \
    --build-arg "REVISION=$commit" \
    --build-arg "CREATED=$created" \
    --build-arg "SOURCE=$SOURCE_REPO_URI" \
    --tag "$dev_tag" \
    --push \
    --quiet \
    "$ROOT/app" >/dev/null
  digest=$(resolve_digest "$dev_tag")
  [[ -n $digest ]] || die "push to $dev_tag did not produce a digest"
fi
image="$DEV_REGISTRY/$APP_REPO@$digest"
note "digest: $digest"

if [[ $SIGN == 1 && $reused == 1 ]] && verify_signature "$image" >/dev/null 2>&1; then
  note "already signed and attested; not signing again"
  SIGN=0
fi

if [[ $SIGN == 1 ]]; then
  [[ -f $COSIGN_KEY ]] || die "no signing key at $COSIGN_KEY (run: make keys)"

  # Always sign and attest the digest, never the tag: a tag can be moved to
  # other bytes after the fact, a digest cannot.
  say "Signing $image"
  run cosign sign --yes \
    --key "$COSIGN_KEY" \
    --signing-config "$SIGNING_CONFIG" \
    "$image"

  predicate="$STATE_DIR/provenance-$TAG.json"
  mkdir -p "$STATE_DIR"
  SOURCE_REPO_URI="$SOURCE_REPO_URI" \
    SOURCE_REF="$SOURCE_REF" \
    SOURCE_COMMIT="$commit" \
    WORKFLOW_PATH=".github/workflows/release.yml" \
    BUILDER_ID="local://scripts/build-sign.sh" \
    BUILD_TYPE="https://actions.github.io/buildtypes/workflow/v1" \
    INVOCATION_ID="local-$(date -u +%s)" \
    "$ROOT/scripts/provenance.sh" >"$predicate"

  say "Attesting SLSA provenance (ref $SOURCE_REF, commit $short)"
  run cosign attest --yes \
    --key "$COSIGN_KEY" \
    --signing-config "$SIGNING_CONFIG" \
    --type slsaprovenance1 \
    --predicate "$predicate" \
    "$image"

  show_tree "$image"
elif [[ $reused == 0 ]]; then
  note "SIGN=0: pushed without a signature or attestation"
fi

save_last_build "$APP_REPO" "$TAG" "$digest"
say "Built $APP_REPO:$TAG -> $digest"
