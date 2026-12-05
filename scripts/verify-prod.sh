#!/usr/bin/env bash
# Show that a promoted image carries its signature and provenance in prod and
# verifies there on its own, without consulting dev.
#
# Usage: verify-prod.sh [<repo> <digest>]
#   With no arguments, checks the last build recorded by build-sign.sh.
source "$(dirname "$0")/lib.sh"
require cosign jq

if (($# == 0)); then
  load_last_build
  set -- "$LAST_REPO" "$LAST_DIGEST"
fi
(($# == 2)) || die "usage: verify-prod.sh <repo> <digest>"
image="$PROD_REGISTRY/$1@$2"
set_identity_args

say "Referrers stored next to the image in prod"
run cosign tree "$image"

say "Signature verifies against prod"
run cosign verify "${IDENTITY_ARGS[@]}" "$image" | jq -c '.[].critical.image'

say "Provenance verifies against prod and satisfies policy/provenance.rego"
run cosign verify-attestation "${IDENTITY_ARGS[@]}" \
  --type slsaprovenance1 --policy "$PROVENANCE_POLICY" "$image" 2>/dev/null |
  jq -r '.payload | @base64d | fromjson | .predicate.buildDefinition |
    "    ref:    \(.externalParameters.workflow.ref)\n    commit: \(.resolvedDependencies[0].digest.gitCommit)"'
