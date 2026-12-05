#!/usr/bin/env bash
# Fast lane: promote one digest from dev to prod, on demand.
#
# The release pipeline calls this (directly, or through the webhook in
# tools/promote-webhook) right after it has signed a build, passing the
# digest it pushed. The digest is the input; the tag only names the result.
#
# Usage: promote.sh [<repo> <digest> <tag>]
#   With no arguments, promotes the last build recorded by build-sign.sh.
source "$(dirname "$0")/lib.sh"
require crane cosign oras

if (($# == 0)); then
  load_last_build
  set -- "$LAST_REPO" "$LAST_DIGEST" "$LAST_TAG"
fi
(($# == 3)) || die "usage: promote.sh <repo> <digest> <tag>"

say "Fast lane: $DEV_REGISTRY/$1@$2 -> $PROD_REGISTRY/$1:$3 (verify mode: $VERIFY_MODE)"
promote_digest "$1" "$2" "$3"
