# Signed image promotion lab. `make demo` runs the whole lab end to end.
# The other targets run one step each. See README.md.

SHELL := /bin/bash
.DEFAULT_GOAL := help
S := scripts

.PHONY: help
help: ## List targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-z-]+:.*## / {printf "  \033[1m%-14s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: demo
demo: ## Run the whole lab end to end: happy path, negative cases, admission, trace
	@$(S)/demo.sh

.PHONY: up
up: ## Start the dev (:5001) and prod (:5002) registries
	@$(S)/up.sh

.PHONY: keys
keys: ## Create the local cosign key pair (git-ignored)
	@$(S)/keys.sh

.PHONY: build-sign
build-sign: keys ## Build, push to dev, sign and attest the digest (VERSION=, SOURCE_REF=)
	@$(S)/build-sign.sh

.PHONY: promote
promote: ## Fast lane: promote the last build, or REPO= DIGEST= TAG=
	@if [ -n "$(DIGEST)" ]; then $(S)/promote.sh "$(or $(REPO),hello)" "$(DIGEST)" "$(TAG)"; else $(S)/promote.sh; fi

.PHONY: promoter
promoter: ## Fallback promoter: one pass over every dev repository and tag
	@$(S)/promoter.sh

.PHONY: promoter-loop
promoter-loop: ## Fallback promoter, every INTERVAL seconds (default 60)
	@$(S)/promoter.sh --interval $(or $(INTERVAL),60)

.PHONY: verify-prod
verify-prod: ## Show the last build's signature and provenance verifying in prod
	@$(S)/verify-prod.sh

.PHONY: demo-negative
demo-negative: ## Unsigned, feature-branch, plain-copy and moved-tag cases
	@$(S)/demo-negative.sh

.PHONY: cluster
cluster: ## Create the kind cluster wired to the prod registry, install Kyverno
	@$(S)/cluster.sh

.PHONY: admission
admission: ## Apply admission policies; show allowed and denied pods
	@$(S)/admission.sh

.PHONY: trace
trace: ## From the running pod to its digest, provenance and commit
	@$(S)/trace.sh

.PHONY: webhook
webhook: ## Run the fast-lane webhook on 127.0.0.1:8090 (needs PROMOTE_WEBHOOK_TOKEN)
	@cd tools/promote-webhook && go run . -script ../../$(S)/promote.sh

.PHONY: screenshots
screenshots: ## Reset the environment and regenerate docs/images/ from a fresh run
	@$(S)/screenshots.sh

.PHONY: test
test: ## Go tests, vet and shellcheck
	cd app && go vet ./... && go test ./...
	cd tools/promote-webhook && go vet ./... && go test ./...
	shellcheck -x -P $(S) $(S)/*.sh

ACT := act push -W .github/workflows/release.yml -P ubuntu-latest=catthehacker/ubuntu:act-latest

.PHONY: ci-act
ci-act: ## Run the workflow's test and lint jobs locally with act
	$(ACT) -j test
	$(ACT) -j lint

.PHONY: down
down: ## Delete the cluster, the registries and their data
	@$(S)/down.sh

.PHONY: clean
clean: down ## down, and also delete the local signing key
	rm -rf keys
