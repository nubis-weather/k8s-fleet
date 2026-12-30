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
│   ├── tenants.yaml       # ResourceSet: a namespace, RBAC and the k8s-apps sync per tenant
│   └── flux-scanner.yaml  # ResourceSet: the Flux Scanner scan of nubis
└── infra
    ├── metrics-server     # serves the HPAs of the tenants
    ├── cert-manager
    ├── flux-operator-mcp  # Flux MCP server on node port 30090
    ├── cve-scan           # scans the images of the running pods on demand
    ├── flux-scanner       # Flux Scanner, which scans the images of the pods in nubis
    ├── envoy-gateway      # controllers: Envoy Gateway and the Gateway API CRDs
    │                      # configs: the envoy EnvoyProxy, GatewayClass and Gateway
    ├── agent-sandbox      # controller of the Sandbox kind, for OpenShell
    └── openshell          # controllers: the OpenShell gateway, which runs the agents' sandboxes
                           # configs: copies its client certificate to agent-system, and sets up
                           # the agents' workspace, provider profiles and providers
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
   then a Flux Kustomization for its controllers, once the components of its
   `dependsOn` are ready, and, after them, one for its configs. The Gateway
   configuration waits for the Gateway to be programmed.
5. Once every component is ready (Flux Scanner only has to be applied), the `tenants` ResourceSet gives each tenant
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

A [CVE scan](#cve-scan) also pulls its two images, Grype's vulnerability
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
| OpenShell CLI and Flux CLI image of the `openshell-setup` Jobs | exact versions in every environment, the CLI with its checksums and at the version of the environment's gateway | `infra/openshell/configs/*/setup.yaml` |
| Grype and Flux CLI images of the CVE scan | Grype: an exact version in every environment, its debug image, the one with a shell; Flux CLI: a semver range in dev, an exact version in staging and production; both resolved to a digest in the cluster | `infra/cve-scan/controllers/*/image.yaml` |

## Flux Scanner

Every cluster runs [Flux Scanner](https://github.com/controlplaneio-fluxcd/flux-scanner),
which is experimental, with the Grype engine: the infra component
`flux-scanner`, in the `cve-scan` namespace, which it shares with the
[CVE scan](#cve-scan) and works independently of. dev follows every new `0.x`
release; staging and production pin one. The `flux-scanner` ResourceSet creates
a VulnerabilityScan in `nubis`, since a scan covers only its own namespace.
SBOM Jobs upload to the controller over TLS, with the release's `upload-tls`
component: it needs cert-manager and Flux Scanner v0.0.3 or later.

Nothing waits for Flux Scanner: its `infra` Kustomization has `wait: false`,
so the `infra` and `tenants` ResourceSets are ready even when it is not. Check
its health on the Kustomization that installs it:

```sh
kubectl -n cve-scan get kustomization flux-scanner
```

```sh
kubectl -n nubis get vulnerabilityscan flux-scanner
```

The status holds the totals, and the ExternalArtifact `flux-scanner-result` in
`nubis` the findings. To remove it, first delete
`platform/flux-scanner.yaml` and wait until the scan is gone, while the
controller still runs its finalizer; then remove the component.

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

## OpenShell

Each cluster runs one [OpenShell](https://github.com/ai-openshell/openshell)
gateway, `https://openshell.openshell.svc.cluster.local:8080`. Agents create
sandboxes through it; the sandboxes run in `openshell-sandboxes`.

- An agent pod in `agent-system` can mount the Secret `openshell-client-tls`
  (`ca.crt`, `tls.crt`, `tls.key`). The `openshell-client-tls` ResourceSet
  copies it from the `openshell` namespace: never edit the copies. Its holder
  is an admin of the gateway.
- The `openshell-setup` ResourceSet sets up the gateway in two steps, each a
  Job: `openshell-profiles` creates the workspace `flux-bot` and the provider
  profiles of `infra/openshell/configs/base/profiles`, then
  `openshell-providers` creates the providers `registries`, `github` and
  `ghcr`. A sandbox reaches only the hosts of these profiles. Change them
  here: the ResourceSet then replaces the Jobs, which update the gateway. The
  Jobs never remove a profile: do it with the `openshell` CLI.
- The provider `github` uses the GitHub App in the Secret `github-app` of the
  `openshell` namespace. The gateway makes a one-hour token from it and renews
  it. Flux creates the Secret empty and never changes it. Its values are
  written straight to the cluster and never to this repository. The Secret
  lists the repositories the token covers, so it is written again when the App
  gets a new one. Emptying it withdraws the token and the key from the gateway.
- The provider `ghcr` lets sandboxes read private GHCR packages with the token
  in the key `token` of the Secret `ghcr-token`, in the `openshell` namespace.
  Flux creates the Secret empty and never changes it. Write the token straight
  to the cluster and never to this repository. Use a classic personal access
  token with only `read:packages`, never the token git pushes with: GHCR
  returns the password of a login to the client, so a sandbox can read it.
  A new token reaches only the sandboxes created after it. Emptying the Secret
  withdraws the token from the gateway, but a running sandbox keeps the token
  it started with until it is deleted: to stop a token at once, revoke it on
  GitHub. As long as a sandbox holds the provider, the withdrawn provider
  cannot be deleted, and GHCR refuses every pull of a new sandbox, public
  packages included. The log of the Job `openshell-providers` then names the
  sandboxes: delete them, then the Job, and reconcile the ResourceSet.
- Before removing either Secret from this repository, empty it and wait for the
  new Job `openshell-providers` to complete, since the gateway would keep its
  copy. For `github-app`, check that
  `openshell provider refresh status github --workspace flux-bot` shows no
  App; for `ghcr-token`, that `openshell provider list --workspace flux-bot`
  shows no `ghcr`. In the change that removes the Secret, also remove its
  volume, its mount and its `checksumFrom` entry from the Job
  `openshell-providers` in `infra/openshell/configs/base/setup.yaml`: without
  the Secret, the Job's pod cannot start.
- A cluster is ready also when its App or its GHCR token is missing or does not
  work. The log of the Job `openshell-providers` says why, and for the App also
  `openshell provider refresh status github --workspace flux-bot`. The Job does
  not try the GHCR token: GHCR refuses an expired or revoked one only when a
  sandbox uses it.
- All of this lives in the gateway's database, on the volume claim
  `openshell-data-openshell-0`. Removing the `openshell` component deletes it.
  To restore what is in this repository, delete the two Jobs and reconcile
  the ResourceSet.

## CVE scan

Each cluster can scan the images its pods run with
[Grype](https://github.com/anchore/grype), on demand. A scan is one Job,
`cve-scan` in the `cve-scan` namespace, generated by the `cve-scan`
ResourceSet: it lists the running pods, scans each
image once by digest, without registry credentials, and writes the result to
the ConfigMap `cve-scan-report`. The Grype and Flux CLI (kubectl) images are
set per environment in `infra/cve-scan/controllers/<env>/image.yaml`.

Start a scan by patching a new `run` name into the input provider
`cve-scan-run`. Flux creates it with `run: none` and does not revert patches:

```sh
kubectl -n cve-scan patch resourcesetinputprovider cve-scan-run --type merge \
  -p '{"spec":{"defaultValues":{"run":"20261215-1030","namespaces":"nubis"}}}'
```

| Field | Meaning | Default |
|---|---|---|
| `run` | the scan's name (lowercase letters, digits and dashes, up to 40); a new name starts a scan, `none` stops it | `none` |
| `namespaces` | up to 20 namespaces, comma-separated, or `all` | `all` |
| `cve` | a CVE or advisory ID to look up in every scanned image | empty |

Patched values persist, so a later patch of only `run` repeats the same scan.
A scan takes a few minutes and is stopped after twenty; a new `run` replaces
the previous Job.

Read the report once its `run` is the new name and `status` is `done` or
`failed`:

```sh
kubectl -n cve-scan get configmap cve-scan-report -o yaml
```

It holds counts of findings by severity, of those with a fix and of those
known to be exploited, the images that could not be scanned and why, and a
`report` text listing the images by severity, each with its distribution, the
packages with fixable CVEs, each with its type, the file that holds it and the
EPSS of its riskiest CVEs, and, when `cve` is set, the images and workloads
that hold it. A failed scan's `report` is the reason; a Job
stopped early leaves `status` at `running`, and
`kubectl -n cve-scan logs job/cve-scan --all-containers` says why.

A scan also stores its findings as CSV, the riskiest first, in two
ConfigMaps that are read one key at a time. `cve-scan-findings` has a key per
image; its key `index` gives the key, the workloads and the number of
findings of each image. `cve-scan-cves` has a key per CVE, named as the
report names it, with the findings that have it and the key of the image of
each. Their key `run` names the scan they come from. A ConfigMap holds 1MiB:
a scan with more than about 900KB of findings leaves the ones of the lowest
risk out, and the report and the `stored` column of the index say how many.

```sh
kubectl -n cve-scan get configmap cve-scan-findings -o jsonpath='{.data.index}'
kubectl -n cve-scan get configmap cve-scan-findings -o jsonpath='{.data.nubis-weather_nubis}'
kubectl -n cve-scan get configmap cve-scan-cves -o jsonpath='{.data.CVE-2026-97044}'
```

Clean up by setting `run` back to `none` and `cve` to empty, which deletes the
Job and keeps the report and the findings. Do not delete the Job directly: the ResourceSet
recreates it.

```sh
kubectl -n cve-scan patch resourcesetinputprovider cve-scan-run --type merge \
  -p '{"spec":{"defaultValues":{"run":"none","cve":""}}}'
```

Through the Flux MCP server, the same steps use `patch_kubernetes_resource`
with `overwrite: true` to start and clean up, and `get_kubernetes_resources`
on `cve-scan-report` to read the result. Read one key of the findings with
its `fields`, such as `data.index` or `data.CVE-2026-97044`: a read of a whole
ConfigMap of findings is too large.

## Promotion

Every cluster follows its own tag of the `ghcr.io/nubis-weather/k8s-fleet`
artifact: `nubis-dev` follows `dev`, `nubis-staging` `staging` and
`nubis-prod` `production`.

The same signed digest moves through the environments. The digests of
staging and production are pinned in `promotions/staging.yaml` and
`promotions/production.yaml`, one line each:

```yaml
artifact: ghcr.io/nubis-weather/k8s-fleet@sha256:<digest>
```

| Tag | Moved, and its digest signed, by | When |
|---|---|---|
| `dev` | `push-dev.yaml` | a merge to `main` changes anything but `promotions/` and `.github/` |
| `staging` | `promote-staging.yaml` | a pull request that changes the staging pin merges |
| `production` | `promote-production.yaml` | a pull request that changes the production pin merges |

Each cluster accepts only a digest signed by the workflow of its tag, on
`main`.

The workflows keep at most one promotion request open per environment, a pull
request titled `Promote <short digest> to <environment>`. The staging request
proposes the digest of `dev`, the production request the digest of `staging`.
A change that merges while a request is open joins it: the request moves to
the new digest and loses its approval. Do not push to its branch,
`promote-<environment>`, and open no promotion yourself, except to roll back
or to promote a digest again.

- **Report:** once its cluster has rolled out the digest, the agent of the
  cluster comments on the request: the digest the cluster runs, what it
  verified and what it did not. It reports again when the request moves to
  another digest. The agent of `nubis-dev` reports on the staging request,
  the agent of `nubis-staging` on the production request, and the agent of
  `nubis-prod` on the merged production request. A person judges the report on
  an open request and approves it.
- **Roll back** staging or production with a pull request from your own
  branch, titled `Roll back <environment> to <short digest>`, that sets the
  pin to the digest the environment ran before and changes nothing else. Find
  that digest with `git log -p promotions/<environment>.yaml`. dev is not
  rolled back: fix or revert the change on `main`. The digest rolled back
  from is not proposed again; to promote it after all, open the pull request
  by hand.
- **Repair:** when a run failed or never started, start the workflow by hand
  on `main`, for example
  `gh workflow run promote-staging.yaml --repo nubis-weather/k8s-fleet`. It
  changes nothing when nothing is outstanding.

A change to a component or a tenant reaches dev first and production last; a
change to one cluster's directory reaches only that cluster. A promotion takes
everything merged up to its commit: to hold a change back, revert it on `main`
first.

### Add-on chart versions

The base of an add-on sets no chart version: each environment sets its own in
`infra/<component>/controllers/<env>/release.yaml`. The Flux Operator MCP
chart is the exception: every cluster runs its latest release (see
[Versions](#versions)).

- **dev** follows a semver range within the chart's current major version,
  so it runs each new upstream release first, with no change to this
  repository. `openshell` and `agent-sandbox` pin an exact version in dev
  too, since a patch release of OpenShell can break its clients.
- **staging** and **production** each pin an exact version.

A new upstream release moves one environment at a time:

1. dev runs it on its own; for `openshell` and `agent-sandbox`, a pull request
   sets it in `dev/release.yaml`. `agent-sandbox` sets it twice in each file,
   for the chart and the controller image. `openshell` also sets the version and
   the checksums of its CLI in `configs/dev/setup.yaml`, here and in the next
   steps for their environments.
2. Once its HelmRelease is Ready in dev, a pull request sets it in the component's
   `staging/release.yaml`; it reaches staging when the staging
   request merges.
3. Once it is Ready in staging, a pull request sets it in
   `production/release.yaml`; it reaches production when both requests
   have merged.

A major upgrade is a pull request that changes the dev range. Show the
version each environment runs:

```sh
grep -r -A1 'ref:' infra/*/controllers/*/release.yaml
```

Show what each environment runs:

```sh
flux list artifacts oci://ghcr.io/nubis-weather/k8s-fleet
```

Read the promotions of a digest. Each signature names the environment, the
pull request, who approved it and the digest it replaced. A digest promoted
twice to an environment has two: the current one is the pull request that
last changed the pin. For production, use the tag `production` and
`promote-production.yaml`:

```sh
cosign verify ghcr.io/nubis-weather/k8s-fleet:staging \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/nubis-weather/k8s-fleet/.github/workflows/promote-staging.yaml@refs/heads/main \
  | jq '.[].optional'
```

Pull requests are checked by the `Validate` workflow: `lint / validate`
builds every kustomize overlay, validates the manifests against the Flux
schemas and lints the workflows, and `promotion / validate` checks a changed
pin and its signature and comments what the promotion changes.
