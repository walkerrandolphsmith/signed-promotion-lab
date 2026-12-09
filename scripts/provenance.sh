#!/usr/bin/env bash
# Print a SLSA v1 provenance predicate for one build, on stdout.
#
# The same generator runs in GitHub Actions (fed from the github context)
# and locally (fed from git). Its shape follows the GitHub Actions workflow
# build type, so one verification policy (policy/provenance.rego) covers both.
#
# Inputs (environment):
#   SOURCE_REPO_URI  e.g. https://github.com/example-org/signed-promotion-lab
#   SOURCE_REF       e.g. refs/heads/main
#   SOURCE_COMMIT    full 40-character commit SHA
#   WORKFLOW_PATH    e.g. .github/workflows/release.yml
#   BUILDER_ID       who ran the build
#   BUILD_TYPE       URI describing how to interpret externalParameters
#   INVOCATION_ID    unique id of this run (optional)
#   STARTED_ON       RFC 3339 start time (optional, defaults to now)
set -euo pipefail

: "${SOURCE_REPO_URI:?}" "${SOURCE_REF:?}" "${SOURCE_COMMIT:?}"
: "${WORKFLOW_PATH:?}" "${BUILDER_ID:?}" "${BUILD_TYPE:?}"

jq -n \
  --arg repo "$SOURCE_REPO_URI" \
  --arg ref "$SOURCE_REF" \
  --arg commit "$SOURCE_COMMIT" \
  --arg path "$WORKFLOW_PATH" \
  --arg builder "$BUILDER_ID" \
  --arg buildType "$BUILD_TYPE" \
  --arg invocation "${INVOCATION_ID:-}" \
  --arg started "${STARTED_ON:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" \
  '{
    buildDefinition: {
      buildType: $buildType,
      externalParameters: {
        workflow: { ref: $ref, repository: $repo, path: $path }
      },
      resolvedDependencies: [
        { uri: ("git+" + $repo + "@" + $ref), digest: { gitCommit: $commit } }
      ]
    },
    runDetails: {
      builder: { id: $builder },
      metadata: ({ startedOn: $started }
        + (if $invocation == "" then {} else { invocationId: $invocation } end))
    }
  }'
