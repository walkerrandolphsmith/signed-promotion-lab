# Policy applied to the SLSA provenance attestation by
# `cosign verify-attestation --policy`. cosign evaluates data.signature.allow
# with the decoded in-toto statement as input, after it has already checked
# that the attestation is signed by the expected key or identity.
package signature

import rego.v1

default allow := false

allow if {
	input.predicateType == "https://slsa.dev/provenance/v1"
	built_from_main
	pinned_to_commit
}

# Only builds of the main branch may reach production.
built_from_main if {
	input.predicate.buildDefinition.externalParameters.workflow.ref == "refs/heads/main"
}

# The provenance must name the exact source commit, so a running image can be
# traced back to it.
pinned_to_commit if {
	some dep in input.predicate.buildDefinition.resolvedDependencies
	regex.match(`^[0-9a-f]{40}$`, dep.digest.gitCommit)
}
