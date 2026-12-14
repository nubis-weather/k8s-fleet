# Nubis Weather fleet

The Flux configuration of the Nubis Weather clusters: the Flux instance of each
cluster, the infra components and the tenants. Three single-node kind clusters
run it, `nubis-dev`, `nubis-staging` and `nubis-prod`, one per environment:
`dev`, `staging` and `production`. Each one runs the infra components with the
overlay of its environment, and the
[k8s-apps](https://github.com/nubis-weather/k8s-apps) tenants `nubis` and
`loadtest` with theirs.

## Layout

```sh
├── clusters
│   ├── nubis-dev
│   │   ├── flux-system
│   │   │   ├── flux-instance.yaml         # FluxInstance, syncs clusters/nubis-dev at the dev tag
│   │   │   ├── flux-operator.yaml         # Flux Operator manages its own Helm release
│   │   │   ├── flux-operator-values.yaml  # values of the Flux Operator chart
│   │   │   └── runtime-info.yaml          # CLUSTER_NAME, ENVIRONMENT, ARTIFACT_SIGNER
│   │   └── platform.yaml                  # applies platform/ with the runtime info
│   ├── nubis-staging
│   └── nubis-prod
├── platform               # the same in every cluster
│   ├── artifacts.yaml     # ArtifactGenerators: an ExternalArtifact per infra component, base and environment overlay
│   ├── infra.yaml         # ResourceSet: a namespace and Kustomizations per infra component
│   └── tenants.yaml       # ResourceSet: a namespace, RBAC and the k8s-apps sync per tenant
└── infra
    ├── metrics-server     # serves the HPAs of the tenants
    ├── cert-manager
    ├── flux-operator-mcp  # Flux MCP server on node port 30090
    ├── cve-scan           # scans the images of the running pods on demand
    └── envoy-gateway      # controllers: Envoy Gateway and the Gateway API CRDs
                           # configs: the envoy EnvoyProxy, GatewayClass and Gateway
```

Every infra component has `controllers/{base,dev,staging,production}`, and
`configs/{base,dev,staging,production}` when it has objects of the kinds its
controllers install. A setting that differs between environments is a patch in
that environment's overlay: production runs two Envoy proxies, from
`infra/envoy-gateway/configs/production`.

The clusters differ only in their name, their environment, the size of their
Flux controllers (`nubis-dev` runs the `small` profile, the others `medium`) and
the signer they accept.

## How a cluster syncs

Flux Operator is installed once on each cluster with the FluxInstance of
`clusters/<cluster>/flux-system`. From then on the cluster syncs itself:

1. The FluxInstance pulls `oci://ghcr.io/nubis-weather/k8s-fleet` at the tag
   of the cluster's environment, verifies its signature and applies
   `clusters/<cluster>`. Flux Operator upgrades itself from the same
   directory.
2. `platform.yaml` applies `platform/` with the cluster's
   `flux-runtime-info` substituted.
3. Two ArtifactGenerators split the fleet artifact: one ExternalArtifact per
   component's controllers, named after the component, and one per
   component's configs, named `<component>-configs`. Each holds the
   component's `base` and the overlay of the cluster's environment, and its
   revision is the digest of those files: a change reconciles only the
   components it touches, in the environments it touches.
4. The `infra` ResourceSet gives each component its namespace and a service
   account `flux` bound to `cluster-admin`, which its HelmReleases run as,
   then a Flux Kustomization for its controllers and, after them, one for its
   configs. The Gateway configuration waits for the Gateway to be
   programmed.
5. Once every component is ready, the `tenants` ResourceSet gives each tenant
   its namespace, with Pod Security `baseline` enforced, and a service account
   `flux` bound to `cluster-admin` in that namespace only. In the namespace,
   an OCIRepository pulls `oci://ghcr.io/nubis-weather/k8s-apps` at the tag of
   the environment and verifies its signature; an ArtifactGenerator, run as
   `flux`, keeps the tenant's `base` and environment overlay; and the tenant's
   Kustomization applies them as `flux`. `loadtest` starts once `nubis` is
   ready.

The clusters run the Flux multi-tenancy lockdown: a Kustomization or a
HelmRelease without a service account runs as `flux` of its own namespace, and
no Flux object refers to a source in another namespace. The platform and the
infra Kustomizations are applied as the `flux-operator` service account of
`flux-system`.

A new infra component is a directory under `infra/` and an entry in the
`infra` ResourceSet; a new tenant is an entry in the `tenants` ResourceSet and
its directory in k8s-apps.

The clusters pull ten packages of `ghcr.io/nubis-weather`, all public, so
they need no pull secret:

| Package | What |
|---|---|
| `k8s-fleet` | this repository |
| `k8s-apps` | the tenants |
| `charts/microservice` | the chart of every service |
| `nubis`, `nowcast`, `forecast`, `climate`, `station`, `satellite`, `radar` | the service images |

A [CVE scan](#cve-scan) also pulls its two images, Trivy's vulnerability
database and every image it scans, all without credentials.

## Versions

Dependabot bumps the GitHub Actions only. The versions it does not bump,
besides the add-on charts in [Add-on chart versions](#add-on-chart-versions):

| What | Version | Where |
|---|---|---|
| Flux distribution | a semver range | `clusters/*/flux-system/flux-instance.yaml` |
| Flux Operator chart | latest release, signature verified | `clusters/*/flux-system/flux-operator.yaml` |
| Flux Operator MCP chart | latest release, signature verified | `infra/flux-operator-mcp/controllers/base/release.yaml` |
| Flux Operator MCP image | the preview build of Flux Operator `main`, on every cluster: the `main-latest` tag of `ghcr.io/controlplaneio-fluxcd/flux-operator-mcp-preview`, resolved to its digest every minute | `infra/flux-operator-mcp/controllers/base/image.yaml` |
| Trivy and Flux CLI images of the CVE scan | a semver range in dev, an exact version in staging and production, resolved to a digest in the cluster | `infra/cve-scan/controllers/*/image.yaml` |

## Gateway

Each cluster runs one Gateway, `envoy` in `envoy-gateway-system`, with two
listeners that admit routes from the namespaces labelled
`toolkit.fluxcd.io/tenant: nubis`:

| Listener | Port | Routes | Protocol |
|---|---|---|---|
| `http` | 80 | HTTPRoute | HTTP |
| `grpc` | 9999 | GRPCRoute | gRPC over cleartext HTTP/2 (h2c) |

The `loadtest` tenant's namespace is not labelled for `nubis`, so it attaches no
routes; its clients call the Envoy Service at `envoy.envoy-gateway-system`.
kind has no load balancer, so the Envoy Service `envoy` is a ClusterIP. Reach
it from a laptop through the cluster's API:

```sh
kubectl port-forward -n envoy-gateway-system svc/envoy 8080:80 9999:9999
```

then open `http://localhost:8080`, or call gRPC at `localhost:9999`, for
example with `grpcurl -plaintext localhost:9999 list`.

## CVE scan

Each cluster can scan the images its pods run for known vulnerabilities, on
demand. Nothing runs between scans: a scan is one Job, `cve-scan` in the
`cve-scan` namespace, that runs [Trivy](https://trivy.dev) and ends. It takes
three steps:

1. `collect` lists the running pods and the images of their containers, by
   the digest each container runs.
2. `scan` downloads Trivy's vulnerability database, then pulls and scans each
   image once, from its registry and without credentials. This step holds no
   credential of the cluster.
3. `report` writes the result to the ConfigMap `cve-scan-report` and to its
   log.

Everything is generated by the `cve-scan` ResourceSet from three
ResourceSetInputProviders:

| Provider | Kind | Set by | Holds |
|---|---|---|---|
| `trivy` | OCIArtifactTag | `<env>/image.yaml` | the tag and digest of the Trivy image: a semver range in dev, an exact version in staging and production |
| `kubectl` | OCIArtifactTag | `<env>/image.yaml` | the tag and digest of the Flux CLI image, which holds kubectl, set the same way |
| `cve-scan-run` | Static | the cluster | the scan to start: `run` and `namespaces` |

The versions move one environment at a time, as the
[add-on chart versions](#add-on-chart-versions) do.

### Start a scan

Flux creates `cve-scan-run` with `run: none` and then leaves it to the
cluster, so a patch to it is not reverted. A new `run` name starts a scan:

```sh
kubectl -n cve-scan patch resourcesetinputprovider cve-scan-run --type merge \
  -p '{"spec":{"defaultValues":{"run":"20261215-1030","namespaces":"nubis"}}}'
```

| Field | Meaning | Default |
|---|---|---|
| `run` | the scan's name, 1 to 40 lowercase letters, digits and dashes; a new name starts a new scan, `none` runs nothing | `none` |
| `namespaces` | the namespaces whose pods are scanned, up to 20 separated by commas, or `all` | `all` |

A scan of one tenant takes about a minute and a scan of every namespace a few
minutes, most of it downloading the database and the images. It is stopped
after twenty minutes. Only one scan runs at a time: a new `run` name replaces
the Job of the previous scan, running or not.

### Read the report

`cve-scan-report` always holds the last scan. A scan sets `status` to
`running` when it starts and to `done` or `failed` when it ends, so the
report is the one of a scan when `run` is its name and `status` is not
`running`:

```sh
kubectl -n cve-scan get configmap cve-scan-report -o yaml
```

| Key | Holds |
|---|---|
| `run`, `status`, `started`, `finished`, `namespaces` | the scan, its state and what it covered |
| `images`, `failed` | how many images were scanned, and how many could not be |
| `critical`, `high`, `medium`, `low`, `unknown` | the findings by severity |
| `fixableCritical`, `fixableHigh` | the critical and high findings that a newer version of the package fixes |
| `database` | when the vulnerability database was built |
| `report` | the text below; of a failed scan, the reason |

A finding is a CVE in a version of a package, counted once however many
images hold it. The `report` text is bounded: one line per image, sorted by
severity, up to 60 images; then one line per package with fixable critical or
high CVEs, up to 30 packages, each with three of its CVEs, the versions that
fix them and three of the images that hold it:

```
images: 9 scanned, 0 not scanned, in namespaces: nubis,loadtest
vulnerability database: 2026-12-14T19:30:08Z
findings: critical 0, high 56, medium 82, low 83, unknown 22
fixable: critical 0, high 10
A finding is a CVE in a version of a package, counted once however many images hold it.

Images, as critical/high/medium/low/unknown, their fixable critical and high, and [namespaces]:
  0/49/70/72/14 fixable 3  docker.io/valkey/valkey:9.0@sha256:576f...5d9d  [nubis]
  0/7/11/10/8 fixable 7  ghcr.io/stefanprodan/podinfo:7.0.0@sha256:c658...8ddf  [loadtest]
  0/0/1/1/2 fixable 0  ghcr.io/nubis-weather/nubis:main@sha256:f6a8...e3bc  [nubis]
  0/0/1/1/2 fixable 0  ghcr.io/nubis-weather/station:main@sha256:8eda...33f4  [nubis]

Packages with fixable critical or high CVEs, as package version: counts (CVE -> fixed versions) in images:
  libssl3 3.5.9-r0: critical 0, high 2 (CVE-2026-107494 -> 3.5.10-r0; CVE-2026-124709 -> 3.5.9-r2) in 1: ghcr.io/stefanprodan/podinfo:7.0.0
  libc6 2.41-12+deb13u5: critical 0, high 1 (CVE-2026-136270 -> 2.41-12+deb13u6) in 1: docker.io/valkey/valkey:9.0
```

The digests are shortened here; the report has them whole. An image that
could not be pulled or scanned is listed under `Images not scanned` with the
reason, and the scan goes on. A scan fails when its `run` or `namespaces` is
not valid, when the namespaces run no pods, when the database cannot be
downloaded or when no image could be scanned: `status` is `failed` and
`report` is the reason. A Job that was stopped before its last step leaves
`status` at `running`: its conditions and the logs of its `collect` and
`scan` containers say why.

```sh
kubectl -n cve-scan get job cve-scan
kubectl -n cve-scan logs job/cve-scan --all-containers
```

What a scan covers:

- The images of the pods that run when it starts, init containers included,
  each by the digest its container runs. Its own Job is left out.
- An image the node holds without a registry digest, as kind loads the
  Kubernetes images of its node, is scanned by the name the pod gives it.
- Images that need a pull secret are not scanned: the scan pulls without
  credentials.

### Clean up a scan

The report stays after a scan, and so does its finished Job. Set `run` back
to `none` once the report is read: the ResourceSet deletes the Job and its
pod, and the report stays.

```sh
kubectl -n cve-scan patch resourcesetinputprovider cve-scan-run --type merge \
  -p '{"spec":{"defaultValues":{"run":"none"}}}'
```

While a `run` is set, a new Trivy or Flux CLI image replaces its Job, and the
scan runs again. Do not delete the Job directly: the ResourceSet recreates
it, and the scan runs again.

### Scan through the Flux MCP server

A scan takes three steps with the Flux MCP server. Starting and cleaning up
patch `cve-scan-run` with `patch_kubernetes_resource` and `overwrite: true`,
because Flux created the provider:

1. Patch a new `run` name, with `namespaces` to scan less than the whole
   cluster.
2. Wait a minute or more, then read the ConfigMap `cve-scan-report` with
   `get_kubernetes_resources` until `run` is the new name and `status` is
   `done` or `failed`. The same report is the end of the log of the Job
   `cve-scan`, for `get_kubernetes_logs`.
3. Patch `run: none` to delete the Job.

Reading `cve-scan-report` without starting a scan gives the last one, with
the time it finished.

## Promotion

Every cluster follows its own tag of the `ghcr.io/nubis-weather/k8s-fleet`
artifact: `nubis-dev` follows `dev`, `nubis-staging` `staging` and
`nubis-prod` `production`.

- **dev:** every push to `main` packages the repository as
  `k8s-fleet:main-<commit>`, if the content changed, signs the digest with
  cosign keyless, as `push.yaml` on `main`, and only then moves `dev`.
- **staging:** the `Promote` workflow points `staging` at the digest of
  `dev`, after verifying its signature. An optional `digest` input makes it
  fail if `dev` has moved on since that digest was checked.
- **production:** a `vX.Y.Z` tag runs the `Release` workflow, which packages
  the tagged commit as `k8s-fleet:vX.Y.Z`, points `production` at it and
  signs it as `release.yaml` on that tag, then moves `production`.
  `nubis-prod` accepts only that signature. Only org admins can create `v*`
  tags, and the workflow refuses a commit that is not on `main`. Tag the
  commit that staging runs:
  ```sh
  flux list artifacts oci://ghcr.io/nubis-weather/k8s-fleet --filter-regex '^staging$'
  git tag -s -m vX.Y.Z vX.Y.Z <commit of the staging revision> && git push origin vX.Y.Z
  ```

A change to a component, a tenant or a single cluster's directory reaches dev
first and production last. A promotion or a release takes everything merged up
to its commit: to hold a change back, revert it on `main` first.

### Add-on chart versions

The base of an add-on sets no chart version: each environment sets its own in
`infra/<component>/controllers/<env>/release.yaml`. The Flux Operator MCP
chart is the exception: every cluster runs its latest release (see
[Versions](#versions)).

- **dev** follows a semver range within the chart's current major version,
  so it runs each new upstream release first, with no change to this
  repository.
- **staging** and **production** each pin an exact version.

A new upstream release moves one environment at a time:

1. dev runs it on its own.
2. Once dev has run it healthy, a pull request sets it in the component's
   `staging/release.yaml`; after the merge, run `Promote`.
3. Once staging has run it healthy, a pull request sets it in
   `production/release.yaml`; after the merge, promote and tag a release.

A major upgrade is a pull request that changes the dev range. Show the
version each environment runs:

```sh
grep -r -A1 'ref:' infra/*/controllers/*/release.yaml
```

Show what each environment runs:

```sh
flux list artifacts oci://ghcr.io/nubis-weather/k8s-fleet
```

Verify the signature of dev and staging, and of production:

```sh
cosign verify ghcr.io/nubis-weather/k8s-fleet:staging \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/nubis-weather/k8s-fleet/.github/workflows/push.yaml@refs/heads/main
cosign verify ghcr.io/nubis-weather/k8s-fleet:production \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github\.com/nubis-weather/k8s-fleet/\.github/workflows/release\.yaml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$'
```

Pull requests are checked by the `Validate` workflow: `manifests / validate`
builds every kustomize overlay and validates the manifests against the Flux
schemas, and `actions / validate` lints the workflows.

## License

This repository is licensed under the [Apache License 2.0](LICENSE).
