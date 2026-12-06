#!/usr/bin/env bash
# From a running pod back to the commit it was built from:
#   pod -> image digest the node actually runs -> verified provenance ->
#   source commit, cross-checked against the image's OCI revision label.
#
# Usage: trace.sh [<namespace> <pod>]   (default: the hello deployment's pod)
source "$(dirname "$0")/lib.sh"
require kubectl cosign crane jq

ns=${1:-hello}
pod=${2:-$(kubectl -n "$ns" get pods -l app=hello --field-selector=status.phase=Running -o json |
  jq -r '[.items[] | select(.metadata.deletionTimestamp == null)][0].metadata.name // empty')}
[[ -n $pod ]] || die "no pod found in namespace $ns"

say "1. The digest the pod is running"
# imageID is what the runtime resolved and pulled, not what the spec asked
# for, so it is the honest answer even if the spec used a tag.
image_id=$(run kubectl -n "$ns" get pod "$pod" -o jsonpath='{.status.containerStatuses[0].imageID}')
[[ -n $image_id ]] || die "pod $pod has no running container yet"
digest=${image_id##*@}
repo_ref=${image_id%@*}
note "pod:     $ns/$pod"
note "imageID: $image_id"
[[ $repo_ref == "$PROD_REGISTRY"/* ]] || die "pod runs an image outside the prod registry: $image_id"
image="$repo_ref@$digest"

say "2. Verify the provenance attestation on that digest"
set_identity_args
statement=$(run cosign verify-attestation "${IDENTITY_ARGS[@]}" \
  --type slsaprovenance1 --policy "$PROVENANCE_POLICY" "$image" 2>/dev/null |
  jq -c '.payload | @base64d | fromjson' | head -n 1)
[[ -n $statement ]] || die "no verifiable provenance on $image"
note "verified: signed by the release identity, satisfies policy/provenance.rego"

say "3. What it says"
jq -r '.predicate as $p | "    subject:  \(.subject[0].digest.sha256)
    source:   \($p.buildDefinition.externalParameters.workflow.repository)
    ref:      \($p.buildDefinition.externalParameters.workflow.ref)
    workflow: \($p.buildDefinition.externalParameters.workflow.path)
    commit:   \($p.buildDefinition.resolvedDependencies[0].digest.gitCommit)
    builder:  \($p.runDetails.builder.id)"' <<<"$statement"
commit=$(jq -r '.predicate.buildDefinition.resolvedDependencies[0].digest.gitCommit' <<<"$statement")
subject=$(jq -r '.subject[0].digest.sha256' <<<"$statement")
[[ "sha256:$subject" == "$digest" ]] || die "attestation subject does not match the running digest"

say "4. Cross-check against the image's own label"
label=$(crane config "$image" | jq -r '.config.Labels["org.opencontainers.image.revision"] // empty')
note "org.opencontainers.image.revision: ${label:-<missing>}"
if [[ $label == "$commit" ]]; then
  note "label and signed provenance agree"
else
  die "label ($label) and provenance ($commit) disagree"
fi
note "The label alone is unsigned metadata; the attestation is what makes it trustworthy."

if git -C "$ROOT" cat-file -e "$commit^{commit}" 2>/dev/null; then
  say "5. The commit"
  git -C "$ROOT" --no-pager log -1 --format='    %H%n    %an, %ad%n    %s' --date=short "$commit"
fi
