#!/usr/bin/env bash
# The whole lab, end to end, from empty registries to a traced pod.
source "$(dirname "$0")/lib.sh"

step() {
  printf '\n%s######## %s%s\n\n' "$_c_bold" "$*" "$_c_reset"
}

step "Registries"
"$ROOT/scripts/up.sh"

step "Local signing identity"
"$ROOT/scripts/keys.sh"

step "Release 0.1.0: build, push to dev, sign, attest"
VERSION=0.1.0 "$ROOT/scripts/build-sign.sh"

step "The fast-lane call was lost; the fallback promoter finds 0.1.0"
"$ROOT/scripts/promoter.sh"

step "Release 0.2.0: build, push to dev, sign, attest"
VERSION=0.2.0 "$ROOT/scripts/build-sign.sh"

step "Fast lane: the release pipeline promotes 0.2.0 by digest"
"$ROOT/scripts/promote.sh"

step "Verify the promoted image in prod"
"$ROOT/scripts/verify-prod.sh"

step "Negative cases"
"$ROOT/scripts/demo-negative.sh"

step "Fallback promoter again: everything is either in prod or rejected"
"$ROOT/scripts/promoter.sh"

step "Production cluster with admission control"
"$ROOT/scripts/cluster.sh"
"$ROOT/scripts/admission.sh"

step "Trace the running pod back to its commit"
"$ROOT/scripts/trace.sh"

say "Lab run complete. make down tears it all down."
