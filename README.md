# Signed image promotion lab

This lab shows what signing adds to a plain "copy images from dev to prod"
promoter. A hello-world service is built once, signed by digest with
[cosign](https://github.com/sigstore/cosign), and given a SLSA provenance
attestation. A promoter copies an image from a **dev** registry to a **prod**
registry only when its signature and provenance verify. A Kubernetes cluster
then refuses to run anything in prod that isn't signed.

It's for platform, release and security engineers who want to see supply
chain signing work end to end on one machine, including the cases it is meant
to stop. Everything runs locally. Nothing is pushed to a remote registry, and
nothing is written to the public Sigstore transparency log.

- [The concept](#the-concept)
- [Evidence: a run of the lab](#evidence-a-run-of-the-lab)
- [Run it yourself](#run-it-yourself)
- [Moving to GitHub keyless signing](#moving-to-a-public-github-repository-with-keyless-signing)
- [Repository layout](#repository-layout)
- [Known limitations](#known-limitations)

## The concept

Six ideas, each one checked by a step of the lab.

**Build once, promote the same digest.** The release pipeline builds the
image once and pushes it to dev. Promotion copies those exact bytes to prod.
Prod never rebuilds, so dev and prod hold the same digest, and every system
passes digests between them, never tags.

**Sign the digest.** cosign signs `IMAGE@sha256:…`, not a tag. A tag can be
moved to other bytes later. A signature bound to a digest can't follow it.

**Provenance from the right branch.** Each build carries a SLSA v1
provenance attestation that records the source repository, ref and commit.
A signature says *who* signed. The attestation says *what* was built, and a
policy (`policy/provenance.rego`) reads it and accepts only
`refs/heads/main`.

**Identity-anchored verification.** Locally the lab signs with a key pair.
On GitHub it signs keylessly, and verification checks "signed by the release
workflow on `main`, as attested by GitHub's OIDC provider" rather than
"signed by someone holding a key". The identity pattern is anchored at both
ends, so forks, other workflows and other branches don't match.

**Signatures travel with the image.** cosign v3 stores signatures and
attestations as OCI 1.1 referrers next to the image. The promoter copies them
along with it (`oras copy -r`). A plain registry copy leaves them behind,
which is easy to spot and fails verification.

**Enforcement at admission.** Promotion is not the only gate. Kyverno
policies check the same facts again when a pod is created: signed, with
main-branch provenance, from the prod registry, pinned by digest. This also
stops someone who pushes straight into prod and skips the promoter. The
policies cover every container in the pod, including init containers and the
debug containers that `kubectl debug` adds to a running pod.

### Architecture

```mermaid
flowchart LR
  subgraph CI["Release pipeline (release.yml on GitHub, build-sign.sh locally)"]
    B[build once] --> P[push to dev]
    P --> S[cosign sign<br/>IMAGE@DIGEST]
    S --> A[cosign attest<br/>SLSA provenance]
  end

  subgraph DEV["dev registry · localhost:5001"]
    DI[("hello@sha256:…<br/>+ signature<br/>+ attestation")]
  end

  subgraph PROMO["Promotion"]
    FL[fast lane<br/>promote.sh / webhook<br/>one digest, on demand]
    FB[fallback promoter<br/>promoter.sh<br/>walks every repo and tag]
    V{verify signature<br/>verify provenance<br/>ref == refs/heads/main}
  end

  subgraph PROD["prod registry · localhost:5002"]
    PI[("hello@sha256:…<br/>+ signature<br/>+ attestation")]
  end

  subgraph K8S["kind cluster (production)"]
    KY[Kyverno admission<br/>signed + provenance + prod-only + digest-pinned]
    POD[hello pod]
  end

  A --> DI
  A -. digest .-> FL
  DI --> FB
  FL --> V
  FB --> V
  V -- "COPIED (oras copy -r)" --> PI
  V -- REJECTED --> X[stays in dev]
  PI --> KY --> POD
  POD -. "trace.sh" .-> PI
```

### Two promotion lanes, one decision

- **Fast lane.** Right after it signs a build, the release pipeline asks for
  that digest to be promoted (`scripts/promote.sh`, or the
  `tools/promote-webhook` HTTP front door).
- **Fallback promoter.** A periodic job (`scripts/promoter.sh`) walks every
  dev repository and tag, skips tags prod already has, and puts the rest
  through the same checks. It catches whatever the fast lane missed, such as
  a lost webhook call or a pipeline that died after signing.

Both lanes call one decision function (`promote_digest` in `scripts/lib.sh`),
so they can't drift apart. It runs these checks in order:

1. If prod already has the tag at the same digest, log `SKIPPED`. If prod has
   the tag at a *different* digest, log `REJECTED`. Prod tags are immutable.
2. `cosign verify` checks the signature, in key or keyless mode.
3. `cosign verify-attestation --type slsaprovenance1 --policy policy/provenance.rego`
   checks the provenance.
4. `oras copy -r` copies the image **and its referrers** from dev to prod.
5. `cosign verify` runs again, against prod, to confirm the copy verifies on
   its own.

Every decision is one `COPIED`, `SKIPPED` or `REJECTED` line.

### The provenance policy

`policy/provenance.rego` is evaluated by `cosign verify-attestation --policy`,
only after cosign has checked that the attestation is signed by the expected
key or identity. It requires:

- `predicateType == "https://slsa.dev/provenance/v1"`
- `buildDefinition.externalParameters.workflow.ref == "refs/heads/main"`
- a 40-hex `gitCommit` in `resolvedDependencies`

The predicate comes from `scripts/provenance.sh`, which both the local build
and CI use. It follows the GitHub Actions workflow build type, so a single
policy covers both. The Kyverno `ImageValidatingPolicy` checks the same ref
at admission with CEL.

**Key mode vs keyless mode.** With a static key, the provenance is only as
trustworthy as whoever holds the key. Anyone with `cosign.key` can attest
`refs/heads/main`. Keyless signing on GitHub closes that gap. The
certificate's identity names the workflow file and ref, and GitHub's OIDC
provider issues it. The signer doesn't choose it. That is why the promoter
anchors on it.

## Evidence: a run of the lab

These captures come from one run of `make screenshots`, which resets the
environment, runs every step from scratch and renders each step's terminal
output with [freeze](https://github.com/charmbracelet/freeze). Each capture
is scrubbed of the checkout path, home directory and user name, and checked
for key material, before it is written. Read in order, they are a run log.

### 1. Build once, sign and attest the digest

![make build-sign output](docs/images/01-build-sign.png)

One build is pushed to dev, then signed and attested by `@sha256:` digest.
`cosign tree` lists two referrers: the signature and the SLSA provenance.

### 2. Fast lane promotes one digest

![make promote output](docs/images/02-fast-lane.png)

The fast lane verifies the signature and provenance, copies the image with
its referrers, and verifies again in prod before it logs `COPIED`.

### 3. The signatures arrived in prod

![cosign tree on prod](docs/images/04-prod-tree.png)

`cosign tree` against prod shows the same signature and provenance referrers
that were attached in dev.

### 4. Prod verifies on its own

![cosign verify and verify-attestation against prod](docs/images/03-verify.png)

`cosign verify` and `cosign verify-attestation` both pass against prod
without consulting dev. The verified provenance names `refs/heads/main` and
the source commit.

### 5. Rejected: an unsigned image

![negative case 1: unsigned image](docs/images/05-negative-unsigned.png)

An image pushed to dev without a signature has no referrers, and the fast
lane rejects it. The promoter doesn't trust where an image came from.

### 6. Rejected: a signed feature-branch build

![negative case 2: feature branch](docs/images/06-negative-feature-branch.png)

The signature verifies, but the provenance records `refs/heads/feature/demo`,
so the provenance policy rejects it. A valid signature alone is not enough.

### 7. Caught: a plain copy drops the signatures

![negative case 3: plain skopeo copy](docs/images/07-negative-plain-copy.png)

`skopeo copy` puts the same digest in prod, but `cosign tree` shows nothing
attached and `cosign verify` fails. A copy has to bring the referrers along.

### 8. Contained: a moved tag can't swap the bytes

![negative case 4: moved tag vs digest pin](docs/images/08-negative-moved-tag.png)

The dev tag is moved to unsigned bytes before promotion. The tag no longer
verifies, the fast lane promotes the pinned digest, and prod gets the signed
image.

### 9. Fallback promoter: every outcome in one pass

![fallback promoter log](docs/images/09-fallback-promoter.png)

A release whose fast-lane call never happened is `COPIED`. What prod already
has is `SKIPPED`. The unsigned and feature-branch images are `REJECTED`.

### 10. Admission allows only the signed prod digest

![Kyverno admission results](docs/images/10-admission.png)

Kyverno admits the signed, promoted digest. It denies an unsigned image pushed
straight into prod, the signature-less skopeo copy, the signed image pulled
from dev, and a prod image referenced by tag instead of digest.

Init and debug containers get the same checks. A signed image from another
release is admitted as either one. The unsigned image is denied as either one,
and a debug container from dev is denied too.

### 11. The admitted workload runs from prod

![hello app running in the kind cluster](docs/images/11-hello-in-cluster.png)

The hello deployment runs the prod digest and answers through a port-forward
with its version and revision.

![hello app in a browser](docs/images/hello-browser.png)

The same app viewed in a browser.

### 12. Trace a running pod back to its commit

![make trace output](docs/images/12-trace.png)

Starting from the pod's `imageID`, which is what the runtime actually pulled,
the trace verifies the provenance for that digest, reads the ref and commit,
and cross-checks the image's unsigned `revision` label against the signed
commit.

## Run it yourself

### Prerequisites

macOS with Homebrew and Docker Desktop. If Docker isn't running, `make up`
starts it.

```sh
brew install cosign oras skopeo crane kind act kyverno helm kubectl shellcheck jq go
```

These versions were used to build and test the lab:

| Tool | Version | Used for |
|---|---|---|
| cosign | v3.1.6 | signing, attesting, verifying, `cosign tree` |
| oras | 1.4.0 | copying images **with** their referrers (`oras copy -r`) |
| skopeo | 1.25.2 | the "plain copy drops signatures" case |
| crane | 0.22.1 | catalog, tags, digests |
| kind | v0.33.0 (Kubernetes v1.37.0 node) | the production cluster |
| Kyverno | 1.20.0 (Helm chart 3.10.0), CLI 1.20.0 | admission policies |
| helm | v4.3.2 | installing Kyverno |
| kubectl | v1.37.2 | |
| act | 0.2.99 | running the workflow's test and lint jobs locally |
| Docker Engine | 29.9.3 (Docker Desktop) | building, registries, kind |
| zot | v2.1.8 | the two OCI registries (referrers API support) |
| Go | 1.27.4 | the app and the webhook |
| shellcheck | 0.12.0 | linting the scripts |
| freeze | v0.2.2 (`brew install charmbracelet/tap/freeze`) | rendering screenshots (`make screenshots` only) |
| chrome-devtools-axi | optional | the browser screenshot (skipped if absent) |

### Quick start

```sh
make demo          # the whole lab, end to end (a few minutes, longer on the first run)
make down          # delete the cluster, both registries and their data
make screenshots   # reset, run every step and regenerate docs/images/
```

`make help` lists the targets. Each one runs a single step, in this order:
`up`, `keys`, `build-sign`, `promote`, `promoter`, `verify-prod`,
`demo-negative`, `cluster`, `admission`, `trace`. `make test` runs the Go
tests, `go vet` and shellcheck.

### Walkthrough

Each step lists the command, what it does, and where its output appears in
the [evidence](#evidence-a-run-of-the-lab).

**1. Two registries: `make up`.** `deploy/compose.yaml` starts two
[zot](https://zotregistry.dev) registries, dev on `localhost:5001` and prod
on `localhost:5002`. zot implements the OCI 1.1 referrers API, which cosign
v3 uses by default.

```sh
curl -s localhost:5001/v2/_catalog
curl -s localhost:5002/v2/_catalog
```

**2. A signing identity: `make keys`.** This creates `keys/cosign.key` and
`keys/cosign.pub`, standing in for CI's signing identity. `keys/` is
git-ignored. Never commit the private key. On GitHub, keyless signing
replaces the key pair entirely.

**3. Build once, sign, attest: `make build-sign`.** `scripts/build-sign.sh`
does locally what `.github/workflows/release.yml` does on GitHub
([evidence 1](#1-build-once-sign-and-attest-the-digest)):

```sh
docker buildx build --provenance=false --sbom=false \
  --build-arg REVISION=<commit> ... --tag localhost:5001/hello:0.1.0-<short> --push app
cosign sign   --key keys/cosign.key --signing-config deploy/cosign/signing-config.offline.json \
  localhost:5001/hello@sha256:...
cosign attest --key keys/cosign.key --signing-config deploy/cosign/signing-config.offline.json \
  --type slsaprovenance1 --predicate .demo/provenance-<tag>.json localhost:5001/hello@sha256:...
```

- `deploy/cosign/signing-config.offline.json` lists no Rekor and no
  timestamp authority. In cosign v3, that is how a signature stays private.
  The older `--tlog-upload=false` flag is deprecated and can't be combined
  with the default signing config.
- Running it again for the same commit reuses the existing digest instead of
  rebuilding (`FORCE=1` overrides this).
- The local script plays the role of the main-branch release workflow, so it
  records `SOURCE_REF=refs/heads/main` with the real HEAD commit.
  `make build-sign SOURCE_REF=refs/heads/my-branch` shows what a branch build
  looks like. The promoter rejects it.

To read the image labels and the provenance:

```sh
crane config localhost:5001/hello:<tag> | jq .config.Labels
cosign verify-attestation --key keys/cosign.pub --insecure-ignore-tlog=true \
  --type slsaprovenance1 localhost:5001/hello@sha256:... | jq -r .payload | base64 -d | jq .predicate
```

**4. Fast lane: `make promote`.** Promotes the last build, or a given digest
([evidence 2](#2-fast-lane-promotes-one-digest)):

```sh
make promote
make promote DIGEST=sha256:... TAG=0.1.0-abc1234
```

The release workflow's last step POSTs the digest to a webhook when
`PROMOTE_WEBHOOK_URL` is set. To try the webhook locally:

```sh
PROMOTE_WEBHOOK_TOKEN=change-me make webhook          # terminal 1
curl -H "Authorization: Bearer change-me" \
  -d '{"repository":"hello","digest":"sha256:...","tag":"0.1.0-abc1234"}' \
  http://127.0.0.1:8090/promote                       # terminal 2
```

It returns `200` for COPIED or SKIPPED and `422` for REJECTED. It accepts
digests only, never tags, and has no promotion logic of its own.

**5. Fallback promoter: `make promoter`.** One pass over every dev repository
and tag, or `make promoter-loop INTERVAL=60` to repeat
([evidence 9](#9-fallback-promoter-every-outcome-in-one-pass)). For a tag
that prod doesn't have yet, it resolves the tag to a digest **once** and runs
`promote_digest` on that digest, so re-pointing the tag mid-pass can't swap
the bytes after verification.

**6. Verify in prod: `make verify-prod`.** Runs `cosign tree`,
`cosign verify` and `cosign verify-attestation` against prod
([evidence 3 and 4](#3-the-signatures-arrived-in-prod)).
`--insecure-ignore-tlog=true` is needed because these local signatures were
never logged. cosign still prints "Existence of the claims in the
transparency log was verified offline". That message is misleading. No
transparency log was involved.

**7. Negative cases: `make demo-negative`.** Runs the four cases in
[evidence 5 to 8](#5-rejected-an-unsigned-image), or one of them with
`scripts/demo-negative.sh <n>`. Each case checks its own outcome, and the
script fails if any check doesn't hold. With keyless signing, the
feature-branch case fails even earlier: the certificate names
`…/release.yml@refs/heads/feature/demo`, and the anchored identity pattern
rejects it.

**8. Admission control: `make cluster`, then `make admission`.**
`make cluster` creates a kind cluster, maps `localhost:5002` in the node's
containerd to the prod registry container, and installs Kyverno. Dev is
deliberately **not** wired in. `make admission` applies two policies to the
`hello` namespace, then shows what they allow and deny for a pod's main, init
and debug containers
([evidence 10](#10-admission-allows-only-the-signed-prod-digest)):

- `deploy/kyverno/restrict-registry.yaml` (`ValidatingPolicy`): every image
  must come from `localhost:5002/` and be pinned by `@sha256:`.
- `deploy/kyverno/require-signed-images.yaml` (`ImageValidatingPolicy`): the
  image must carry a signature from the release key and a SLSA provenance
  attestation, signed by the same key, that names `refs/heads/main`. The
  script fills in the public key at apply time. The keyless attestor for
  GitHub is included, commented out.

Two details keep a container from slipping past the policies, or from being
denied by mistake:

- `kubectl debug` adds its container through the `pods/ephemeralcontainers`
  subresource. A rule that lists only `pods` never sees that request, so both
  policies list the subresource too.
- With `required: true`, Kyverno denies a matching image that no expression
  verified, even a signed one. So the signature policy verifies the main, init
  and ephemeral containers, not only the main ones.

The signed init and debug container cases use a second promoted release, and
are skipped without one. `make demo` promotes two. After a run of the single
steps, `make build-sign promote VERSION=0.2.0` adds the second.

Workloads reference the prod registry as `localhost:5002`, the same name the
host uses, so the digest a pod runs is the digest you query on the host.
Kyverno resolves image references itself, so its pod runs a small `socat`
sidecar that forwards `localhost:5002` to the prod registry container. This
also works around a Kyverno 1.20 issue: in `ImageValidatingPolicy`, the fetch
of referrer manifests ignores the insecure-registry setting for plain-HTTP
registries with non-loopback names, and verification fails with "no
signatures found". A production registry with TLS and one DNS name needs
neither workaround.

**9. Trace a running pod: `make trace`.** Starts from the pod's
`status.containerStatuses[].imageID`, checks that the attestation's subject
is that digest, and compares the unsigned `revision` label with the signed
commit ([evidence 12](#12-trace-a-running-pod-back-to-its-commit)).

### What runs where

| Piece | Locally, today | Only on GitHub |
|---|---|---|
| Build, push, sign and attest the digest | `scripts/build-sign.sh` with a local key pair | `release.yml` with keyless signing |
| Signing identity | `keys/cosign.key` (anyone holding it can sign) | Fulcio certificate for `…/release.yml@refs/heads/main`, issued to the job's OIDC token (`id-token: write`) |
| Transparency log | none (`signing-config.offline.json`, verify with `--insecure-ignore-tlog`) | Rekor: every signature and attestation is logged **publicly** |
| Verification | `VERIFY_MODE=key` (default) | `VERIFY_MODE=keyless`: `--certificate-identity-regexp` + `--certificate-oidc-issuer` |
| Test and lint jobs | `make ci-act` (act) | GitHub Actions |
| Release job | cannot run under act (no OIDC issuer, no Fulcio) | GitHub Actions |

The keyless verification the promoter runs, from `scripts/lib.sh`:

```sh
cosign verify \
  --certificate-identity-regexp '^https://github\.com/example-org/signed-promotion-lab/\.github/workflows/release\.yml@refs/heads/main$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/example-org/hello@sha256:...
```

The pattern is anchored at both ends and escapes its dots. A loose pattern
such as `.*signed-promotion-lab.*` would accept forks, other workflows and
other branches.

## Moving to a public GitHub repository with keyless signing

1. **Push the repository.** On every push to `main`, `release.yml` builds,
   pushes to `ghcr.io/<owner>/hello`, signs and attests keylessly, verifies
   the result the same way the promoter will, and optionally calls the
   fast-lane webhook (set the `PROMOTE_WEBHOOK_URL` variable and the
   `PROMOTE_WEBHOOK_TOKEN` secret). The workflow takes the repository name
   from the GitHub context, so it needs no edits.
2. **Point the promoter at real registries and switch identities.**
   ```sh
   VERIFY_MODE=keyless \
   KEYLESS_IDENTITY_REGEXP='^https://github\.com/<owner>/<repo>/\.github/workflows/release\.yml@refs/heads/main$' \
   DEV_REGISTRY=ghcr.io/<owner> PROD_REGISTRY=<your prod registry> \
   scripts/promoter.sh
   ```
   Remove the `--from-plain-http/--to-plain-http` flags in `promote_digest`
   once both registries use TLS.
3. **Switch the Kyverno attestor.** Replace the `release` key attestor in
   `require-signed-images.yaml` with the commented keyless one, which
   requires a Rekor entry. Drop the `socat` sidecar and the `allowInsecure`
   setting.
4. **Drop the local-only pieces.** Remove `--insecure-ignore-tlog`,
   `signing-config.offline.json` and `keys/`. Keyless signing needs no
   long-lived secret.

**Rekor entries are public and permanent.** Every keyless signature and
attestation produces a transparency-log entry that anyone can search and
nobody can delete. It contains the signing certificate, which names the
repository, workflow path and ref, along with the image digest and, for
attestations, the full provenance predicate (repository URL, commit SHA,
run URL). That is fine for a public repository, where this is the point. For
a private repository it would publish internal names. There, use a private
Sigstore deployment, or keep key-based signing with a KMS-held key and a
private log.

Other changes to consider at that point:

- GitHub's own `actions/attest-build-provenance` produces a
  GitHub-generated SLSA predicate, rather than one the workflow writes about
  itself. Here the predicate is self-asserted, and the keyless identity is
  what makes it trustworthy. The promoter's policy would need to match that
  predicate's shape.
- Build multi-architecture images (sign the index with `cosign sign -r`, so
  every platform manifest is covered).
- Pin the Sigstore trust root (`--trusted-root`) if your verifiers run in
  restricted networks.

## Repository layout

```text
app/                        hello-world HTTP service, Dockerfile with OCI labels, VERSION
.github/workflows/release.yml  GitHub Actions: test, lint, keyless sign + attest on main
deploy/compose.yaml         dev and prod zot registries
deploy/zot/config.json      registry configuration
deploy/cosign/              signing config with no transparency log (local signing)
deploy/kind/cluster.yaml    production kind cluster
deploy/kyverno/             Helm values and admission policies
deploy/k8s/hello.yaml       the workload (image digest filled in at apply time)
docs/images/                screenshots, regenerated by make screenshots
policy/provenance.rego      the provenance policy used by the promoters
scripts/                    one script per step, lib.sh holds the shared promotion decision
tools/promote-webhook/      fast-lane HTTP front door (Go, stdlib only)
Makefile                    entry points
LICENSE                     Apache License 2.0
```

## Known limitations

- The local key pair has an empty password. Set `COSIGN_PASSWORD` before
  `make keys` to use one.
- Single-architecture builds (the host's architecture).
- Promotion is all or nothing per image. There is no approval gate between
  verification and copy.
- `make demo` is safe to run again, but signatures from repeated
  negative-case runs accumulate in dev. `make down` resets everything.

## License

This lab is licensed under the [Apache License 2.0](LICENSE).
