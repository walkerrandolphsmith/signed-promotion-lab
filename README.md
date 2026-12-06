# Signed image promotion: a local proof of concept

A hello-world service whose release pipeline signs every build with
[cosign](https://github.com/sigstore/cosign), plus a promotion pipeline that
moves images from a **dev** registry to a **prod** registry only when their
signature and provenance verify. A Kubernetes cluster then refuses to run
anything in prod that isn't signed.

It's meant for hands-on exploration of what signing adds to a plain
"copy images from dev to prod" promoter:

- **Signing the digest** a build pushed, not a tag that can be moved later.
- **Provenance attestations** (SLSA v1) that record the source repository,
  ref and commit, and a policy that reads them.
- **Identity-anchored verification**: in GitHub's keyless mode, "signed by
  the release workflow on `main`" rather than "signed by someone with a key".
- **Signatures that travel with the image**: they're stored as OCI referrers
  and copied along with it, so a copy that drops them is easy to spot.
- **Enforcement at admission**: a Kyverno policy checks the same facts again
  when a pod is created.

Everything runs locally. Nothing is pushed to a remote registry, and nothing
is written to the public Sigstore transparency log.

## Architecture

```mermaid
flowchart LR
  subgraph CI["Release pipeline (release.yml on GitHub, build-sign.sh locally)"]
    B[build once] --> P[push to dev]
    P --> S[cosign sign<br/>IMAGE@DIGEST]
    S --> A[cosign attest<br/>SLSA provenance]
  end

  subgraph DEV["dev registry · localhost:5001"]
    DI[(hello@sha256:…<br/>+ signature<br/>+ attestation)]
  end

  subgraph PROMO["Promotion"]
    FL[fast lane<br/>promote.sh / webhook<br/>one digest, on demand]
    FB[fallback promoter<br/>promoter.sh<br/>walks every repo and tag]
    V{verify signature<br/>verify provenance<br/>ref == refs/heads/main}
  end

  subgraph PROD["prod registry · localhost:5002"]
    PI[(hello@sha256:…<br/>+ signature<br/>+ attestation)]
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
  POD -. trace.sh .-> PI
```

The promotion design:

- **Build once, promote the same digest.** Dev and prod hold the same bytes.
  Prod never rebuilds.
- **Production pulls only from its own registry.** The cluster is wired to
  the prod registry, and an admission policy rejects images from anywhere
  else.
- **Fast lane.** Right after it signs a build, the release pipeline asks for
  that digest to be promoted (`scripts/promote.sh`, or the
  `tools/promote-webhook` HTTP front door).
- **Fallback promoter.** A periodic job (`scripts/promoter.sh`) walks every dev
  repository and tag, skips tags prod already has, and puts the rest through
  the same checks. It catches whatever the fast lane missed, such as a lost
  webhook call or a pipeline that died after signing. It logs one `COPIED`,
  `SKIPPED` or `REJECTED` line per image.

Both lanes share a single decision function (`promote_digest` in
`scripts/lib.sh`), so they can't drift apart.

## Prerequisites

macOS with Homebrew and Docker Desktop. If Docker isn't running, `make up`
starts it.

```sh
brew install cosign oras skopeo crane kind act kyverno helm kubectl shellcheck jq go
```

These versions were used to build and test this repository:

| Tool | Version | Used for |
|---|---|---|
| cosign | v3.1.6 | signing, attesting, verifying, `cosign tree` |
| oras | 1.4.0 | copying images **with** their referrers (`oras copy -r`) |
| skopeo | 1.25.2 | the "plain copy drops signatures" demo |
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

## Quick start

```sh
make demo   # everything, end to end (a few minutes; the first run also pulls images)
make down   # delete the cluster, both registries and their data
```

`make help` lists the targets. Each one runs a single step, in this order:
`up`, `keys`, `build-sign`, `promote`, `promoter`, `verify-prod`,
`demo-negative`, `cluster`, `admission`, `trace`.

The screenshots in this README come from `make screenshots`. It resets the
environment, runs every step from scratch, and renders each step's terminal
output to `docs/images/` with [freeze](https://github.com/charmbracelet/freeze).
The browser view is taken with chrome-devtools-axi in an isolated headless
browser. Before rendering, each capture is scrubbed of
the checkout path, home directory and user name, and checked for key
material. A capture that fails the check is not written.

## Walkthrough

Each step lists the command to run and what to look for in its output.

### 1. Two registries — `make up`

`deploy/compose.yaml` starts two [zot](https://zotregistry.dev) registries:
dev on `localhost:5001` and prod on `localhost:5002`. zot implements the OCI
1.1 **referrers API**, which cosign v3 uses by default to attach signatures
and attestations to an image.

```sh
curl -s localhost:5001/v2/_catalog
curl -s localhost:5002/v2/_catalog
```

### 2. A signing identity — `make keys`

This creates `keys/cosign.key` and `keys/cosign.pub`. The key pair stands in
for CI's signing identity. `keys/` is git-ignored; never commit the private
key. On GitHub, keyless signing replaces this key pair entirely (see
[Moving to GitHub](#moving-to-a-public-github-repository-with-keyless-signing)).

### 3. Build once, sign the digest, attest provenance — `make build-sign`

`scripts/build-sign.sh` does locally what `.github/workflows/release.yml` does
on GitHub:

```sh
docker buildx build --provenance=false --sbom=false \
  --build-arg REVISION=<commit> ... --tag localhost:5001/hello:0.1.0-<short> --push app
cosign sign   --key keys/cosign.key --signing-config deploy/cosign/signing-config.offline.json \
  localhost:5001/hello@sha256:...
cosign attest --key keys/cosign.key --signing-config deploy/cosign/signing-config.offline.json \
  --type slsaprovenance1 --predicate .demo/provenance-<tag>.json localhost:5001/hello@sha256:...
```

What to look for:

- **Signing targets `@sha256:…`, never the tag.** A signature binds to the
  digest, so moving the tag later can't carry the signature to other bytes.
- **`deploy/cosign/signing-config.offline.json` lists no Rekor and no
  timestamp authority.** In cosign v3, that is how you keep a signature
  private. The older `--tlog-upload=false` flag is deprecated and can't be
  combined with the default signing config.
- **`cosign tree` shows two referrers**: the signature (a
  `https://sigstore.dev/cosign/sign/v1` bundle) and the provenance
  (`https://slsa.dev/provenance/v1`).
- **Build once:** running it again for the same commit reuses the existing
  digest instead of rebuilding (`FORCE=1` overrides this).

![make build-sign output](docs/images/01-build-sign.png)
*One build, pushed to dev, then signed and attested by digest; cosign tree lists the signature and provenance referrers.*

The image also carries OCI labels, including
`org.opencontainers.image.revision`:

```sh
crane config localhost:5001/hello:<tag> | jq .config.Labels
```

To read the provenance:

```sh
cosign verify-attestation --key keys/cosign.pub --insecure-ignore-tlog=true \
  --type slsaprovenance1 localhost:5001/hello@sha256:... | jq -r .payload | base64 -d | jq .predicate
```

The predicate comes from `scripts/provenance.sh`, which CI also uses. It
follows the GitHub Actions workflow build type
(`externalParameters.workflow.{repository,ref,path}` plus
`resolvedDependencies[].digest.gitCommit`), so a single policy covers both
environments.

> The local script plays the role of the *main-branch* release workflow, so
> by default it records `SOURCE_REF=refs/heads/main` together with the real
> HEAD commit. `make build-sign SOURCE_REF=refs/heads/my-branch` shows what a
> branch build looks like: the promoter rejects it.

### 4. Fast lane — `make promote`

```sh
make promote                                   # the last build
make promote DIGEST=sha256:... TAG=0.1.0-abc1234
```

`promote_digest` runs these checks in order:

1. If prod already has the tag at the same digest, log `SKIPPED`. If prod has
   the tag at a *different* digest, log `REJECTED`: prod tags are immutable.
2. `cosign verify` checks the signature, in key or keyless mode.
3. `cosign verify-attestation --type slsaprovenance1 --policy policy/provenance.rego`
   checks the provenance (see [The provenance policy](#the-provenance-policy)).
4. `oras copy -r` copies the image **and its referrers** from dev to prod.
5. `cosign verify` runs again, this time against prod, to confirm the copy
   verifies on its own.

```text
2026-12-06T01:52:04Z COPIED   hello:0.2.0-abc1234 sha256:58a2… signature and provenance verified; referrers copied
```

![make promote output](docs/images/02-fast-lane.png)
*The fast lane promotes a single digest after verifying its signature and provenance.*

**HTTP front door.** The release workflow's last step POSTs the digest to a
webhook when `PROMOTE_WEBHOOK_URL` is set. Locally:

```sh
PROMOTE_WEBHOOK_TOKEN=change-me make webhook          # terminal 1
curl -H "Authorization: Bearer change-me" \
  -d '{"repository":"hello","digest":"sha256:...","tag":"0.1.0-abc1234"}' \
  http://127.0.0.1:8090/promote                       # terminal 2
```

The webhook returns `200` for COPIED or SKIPPED and `422` for REJECTED. It
only accepts digests, never tags, and contains no promotion logic of its own.

### 5. Fallback promoter — `make promoter`

```sh
make promoter                   # one pass
make promoter-loop INTERVAL=60  # periodic
```

The promoter walks `/v2/_catalog` and each repository's tags. For each tag it
does one of three things:

- The tag already exists in prod: log `SKIPPED`.
- Otherwise, resolve the tag to a digest **once**, then run the same
  `promote_digest` on that digest. Re-pointing the tag mid-pass can't swap the
  bytes after verification.

At the end of `make demo` you get every kind of line:

```text
SKIPPED  hello:0.1.0-abc1234 sha256:… tag present in prod
SKIPPED  hello:0.2.0-abc1234 sha256:… tag present in prod
REJECTED hello:feature-demo  sha256:… provenance policy: attested ref refs/heads/feature/demo, only refs/heads/main may be promoted
SKIPPED  hello:tamper-demo   sha256:… tag present in prod
REJECTED hello:unsigned-demo sha256:… signature: no signatures found
Pass complete: copied=0 skipped=3 rejected=2
```

`make screenshots` adds a release (0.2.0) whose fast-lane call never
happened, so a single pass shows all three outcomes:

![fallback promoter log](docs/images/09-fallback-promoter.png)
*One pass of the fallback promoter: COPIED for the missed release, SKIPPED for what prod already has, REJECTED for the unsigned and feature-branch images.*

### 6. Verify in prod — `make verify-prod`

```sh
cosign tree   localhost:5002/hello@sha256:...
cosign verify --key keys/cosign.pub --insecure-ignore-tlog=true localhost:5002/hello@sha256:...
cosign verify-attestation --key keys/cosign.pub --insecure-ignore-tlog=true \
  --type slsaprovenance1 --policy policy/provenance.rego localhost:5002/hello@sha256:...
```

![cosign tree on prod](docs/images/04-prod-tree.png)
*After promotion, cosign tree on prod shows the same signature and provenance referrers.*

![cosign verify and verify-attestation against prod](docs/images/03-verify.png)
*cosign verify and cosign verify-attestation both pass against prod; the verified provenance names refs/heads/main and the commit.*

The same two referrers appear in prod, and verification passes without ever
consulting dev.

`--insecure-ignore-tlog=true` is needed because these local signatures were
never logged. cosign's output still says "Existence of the claims in the
transparency log was verified offline". That message is misleading: no
transparency log was involved.

### 7. Negative cases — `make demo-negative`

Each case checks its own outcome. The script fails if any check doesn't hold.

| # | Situation | What happens | Lesson |
|---|---|---|---|
| 1 | Image pushed to dev **without a signature** | `REJECTED … signature: no signatures found` | The promoter doesn't trust where an image came from. |
| 2 | Image **validly signed**, but its provenance records `refs/heads/feature/demo` | Signature verifies; `REJECTED … provenance policy` | A signature says *who*. The attestation says *what*, and a policy reads it. |
| 3 | **Plain `skopeo copy`** of a signed image into prod | Same digest arrives, `cosign tree` shows nothing, `cosign verify` fails | Signatures live beside the image as referrers. A copy has to bring them along (`oras copy -r`). |
| 4 | The dev **tag is moved** to different, unsigned bytes before promotion | The tag no longer verifies; the fast lane promotes the **pinned digest**; prod gets the signed bytes | Pass digests between systems, not tags. |

With keyless signing, case 2 fails even earlier: the certificate names
`…/release.yml@refs/heads/feature/demo`, and the anchored identity regexp
rejects it.

![negative case 1: unsigned image](docs/images/05-negative-unsigned.png)
*Case 1: an unsigned image has no referrers, and the fast lane rejects it.*

![negative case 2: feature branch](docs/images/06-negative-feature-branch.png)
*Case 2: the signature verifies, but the provenance names a feature branch, so the provenance policy rejects it.*

![negative case 3: plain skopeo copy](docs/images/07-negative-plain-copy.png)
*Case 3: skopeo copies the same digest to prod, and cosign tree shows the signatures were left behind.*

![negative case 4: moved tag vs digest pin](docs/images/08-negative-moved-tag.png)
*Case 4: the dev tag is moved to unsigned bytes; the fast lane promotes the pinned digest, so prod gets the signed image.*

### 8. Admission control — `make cluster` then `make admission`

`make cluster` creates a kind cluster (`deploy/kind/cluster.yaml`), connects
the `prod-registry` container to the kind network, maps `localhost:5002` in
the node's containerd to that container, and installs Kyverno with
`deploy/kyverno/values.yaml`. Dev is deliberately **not** wired in.

`make admission` applies two policies to the `hello` namespace:

- `deploy/kyverno/restrict-registry.yaml` (`ValidatingPolicy`): every image
  must come from `localhost:5002/` and be pinned by `@sha256:`.
- `deploy/kyverno/require-signed-images.yaml` (`ImageValidatingPolicy`): the
  image must have a signature from the release key, a SLSA provenance
  attestation signed by the same key, and a provenance that names
  `refs/heads/main`. The script fills in the public key at apply time; the
  keyless attestor for GitHub is included, commented out.

Then it shows four outcomes:

```text
ALLOWED signed, promoted image from prod
DENIED  unsigned image pushed directly to prod          (no signatures found)
DENIED  same bytes copied without signatures            (the skopeo copy from case 3)
DENIED  signed image, but from the dev registry         (images must come from the prod registry)
DENIED  prod image referenced by tag instead of digest  (images must be pinned by digest)
```

The direct push in the second line simulates someone with prod access
bypassing the promoter. Admission is the backstop for that.

![Kyverno admission results](docs/images/10-admission.png)
*Kyverno admits the signed, promoted digest and denies the unsigned, signature-less, dev-registry and tag-only references.*

The admitted pod serves the app, pulled from the prod registry:

![hello app running in the kind cluster](docs/images/11-hello-in-cluster.png)
*The hello deployment runs the prod digest and answers through a port-forward with its version and revision.*

![hello app in a browser](docs/images/hello-browser.png)
*The same app viewed in a browser.*

**One registry name everywhere.** Workloads reference the prod registry as
`localhost:5002`, the same name the host uses. Kyverno resolves image
references itself, so its pod runs a tiny `socat` sidecar that forwards
`localhost:5002` to the prod registry container. This keeps the trace step
honest: the digest a pod runs is the digest you query on the host. It also
works around a Kyverno 1.20 issue: in `ImageValidatingPolicy`, the fetch of
referrer manifests ignores the insecure-registry setting for plain-HTTP
registries with non-loopback names, and verification fails with "no
signatures found". In real production the registry has TLS and a single DNS
name, and neither workaround is needed.

### 9. Trace a running pod — `make trace`

```text
1. pod hello/hello-…  imageID: localhost:5002/hello@sha256:0fb0…
2. verified: signed by the release identity, satisfies policy/provenance.rego
3. ref: refs/heads/main   commit: f6aceeb…   builder: local://scripts/build-sign.sh
4. org.opencontainers.image.revision: f6aceeb…  (label and signed provenance agree)
5. the commit, from git log
```

The trace starts from the pod's `status.containerStatuses[].imageID`, which
is what the runtime actually pulled, not what the spec asked for. It checks
that the attestation's subject is that digest. Then it compares the image's
`revision` label with the signed commit: the label is unsigned metadata, and
the attestation is what makes it trustworthy.

![make trace output](docs/images/12-trace.png)
*From the running pod's imageID, through the verified provenance, to the source commit, cross-checked against the image label.*

## The provenance policy

`policy/provenance.rego` is evaluated by `cosign verify-attestation --policy`.
cosign evaluates it only after it has checked that the attestation is signed
by the expected key or identity. The policy requires:

- `predicateType == "https://slsa.dev/provenance/v1"`
- `buildDefinition.externalParameters.workflow.ref == "refs/heads/main"`
- a 40-hex `gitCommit` in `resolvedDependencies`

The Kyverno `ImageValidatingPolicy` checks the same ref at admission, using
CEL (`extractPayload(...).predicate.buildDefinition...`).

**Key mode vs keyless mode.** With a static key, the provenance is only as
trustworthy as whoever holds the key: anyone with `cosign.key` can attest
`refs/heads/main`. Keyless signing on GitHub closes that gap. The
certificate's identity, which names the workflow file and ref, is issued by
GitHub's OIDC provider, not chosen by the signer. That is why the promoter
anchors on it.

## What runs where

| Piece | Locally, today | Only on GitHub |
|---|---|---|
| Build, push, sign and attest the digest | `scripts/build-sign.sh` with a local key pair | `release.yml` with keyless signing |
| Signing identity | `keys/cosign.key` (anyone holding it can sign) | Fulcio certificate for `…/release.yml@refs/heads/main`, issued to the job's OIDC token (`id-token: write`) |
| Transparency log | none (`signing-config.offline.json`; verify with `--insecure-ignore-tlog`) | Rekor: every signature and attestation is logged **publicly** |
| Verification | `VERIFY_MODE=key` (default) | `VERIFY_MODE=keyless`: `--certificate-identity-regexp` + `--certificate-oidc-issuer` |
| Test and lint jobs | `make ci-act` (act) | GitHub Actions |
| Release job | cannot run under act (no OIDC issuer, no Fulcio) | GitHub Actions |

The keyless verification the promoter runs, from `scripts/lib.sh`:

```sh
cosign verify \
  --certificate-identity-regexp '^https://github\.com/example-org/signed-promotion-poc/\.github/workflows/release\.yml@refs/heads/main$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/example-org/hello@sha256:...
```

The regexp is anchored at both ends and escapes its dots. A loose pattern
such as `.*signed-promotion-poc.*` would accept forks, other workflows and
other branches.

## Moving to a public GitHub repository with keyless signing

1. **Push the repository.** On every push to `main`, `release.yml` builds,
   pushes to `ghcr.io/<owner>/hello`, signs and attests keylessly, verifies
   the result the same way the promoter will, and optionally calls the
   fast-lane webhook (set the `PROMOTE_WEBHOOK_URL` variable and the
   `PROMOTE_WEBHOOK_TOKEN` secret).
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
  itself. Here the predicate is self-asserted and the keyless identity is what
  makes it trustworthy. The promoter's policy would need to match that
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
scripts/                    one script per step; lib.sh holds the shared promotion decision
tools/promote-webhook/      fast-lane HTTP front door (Go, stdlib only)
Makefile                    entry points
```

## Known limitations

- The demo key pair has an empty password. Set `COSIGN_PASSWORD` before
  `make keys` to use one.
- Single-architecture builds (the host's architecture).
- Promotion is all or nothing per image. There is no approval gate between
  verification and copy.
- `make demo` is safe to run again, but signatures from repeated
  negative-case runs accumulate in dev. `make down` resets everything.
