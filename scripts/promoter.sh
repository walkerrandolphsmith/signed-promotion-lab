#!/usr/bin/env bash
# Fallback promoter: walk every repository and tag in dev, skip what prod
# already has, and promote the rest through the same verification as the
# fast lane. It catches anything the fast lane missed (a lost webhook, a
# pipeline that died after signing) and logs one line per image.
#
# Usage: promoter.sh [--interval <seconds>]
#   Without --interval, runs one pass and exits.
source "$(dirname "$0")/lib.sh"
require crane cosign oras

interval=0
while (($#)); do
  case $1 in
    --interval) interval=${2:?--interval needs seconds}; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done

one_pass() {
  local copied=0 skipped=0 rejected=0
  local repo tag digest

  say "Fallback promoter pass: $DEV_REGISTRY -> $PROD_REGISTRY (verify mode: $VERIFY_MODE)"
  for repo in $(crane catalog "$DEV_REGISTRY"); do
    for tag in $(crane ls "$DEV_REGISTRY/$repo"); do
      # Tag-based signature schemes (cosign's legacy sha256-<digest>.sig and
      # .att tags) are artifacts, not images to promote.
      case $tag in sha256-*) continue ;; esac

      if manifest_exists "$PROD_REGISTRY/$repo:$tag"; then
        promo_log SKIPPED "$repo:$tag" "$(resolve_digest "$PROD_REGISTRY/$repo:$tag")" "tag present in prod"
        skipped=$((skipped + 1))
        continue
      fi

      # Resolve the tag once, then work only with the digest, so a tag
      # moved mid-pass cannot swap the bytes after verification.
      digest=$(resolve_digest "$DEV_REGISTRY/$repo:$tag")
      if [[ -z $digest ]]; then
        promo_log REJECTED "$repo:$tag" "-" "tag vanished from dev"
        rejected=$((rejected + 1))
        continue
      fi

      if promote_digest "$repo" "$digest" "$tag"; then
        copied=$((copied + 1))
      else
        rejected=$((rejected + 1))
      fi
    done
  done
  say "Pass complete: copied=$copied skipped=$skipped rejected=$rejected"
}

if ((interval > 0)); then
  while true; do
    one_pass
    sleep "$interval"
  done
else
  one_pass
fi
