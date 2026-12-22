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
    ├── osv-mcp            # OSV vulnerability-lookup MCP server, for the agents
    ├── cve-scan           # scans the images of the running pods on demand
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
and Java databases and every image it scans, all without credentials.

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
| OSV MCP image | an exact version, `0.2.1`, of `ghcr.io/stackloklabs/osv-mcp/server`, resolved to a digest in the cluster | `infra/osv-mcp/controllers/base/osv-mcp.yaml` |
| Trivy and Flux CLI images of the CVE scan | Trivy: an exact version in every environment; Flux CLI: a semver range in dev, an exact version in staging and production; both resolved to a digest in the cluster | `infra/cve-scan/controllers/*/image.yaml` |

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
  Job: `openshell-profiles` creates the workspace `flux-admin` and the provider
  profiles of `infra/openshell/configs/base/profiles`, then
  `openshell-providers` creates the providers `registries` and `github`. A
  sandbox reaches only the hosts of these profiles. Change them here: the
  ResourceSet then replaces the Jobs, which update the gateway. The Jobs only
  add and update: remove a profile with the `openshell` CLI.
- The provider `github` uses the GitHub App in the Secret `github-app` of the
  `openshell` namespace. The gateway makes a one-hour token from it and renews
  it. Flux creates the Secret empty and never changes it. Its values are
  written straight to the cluster and never to this repository. The Secret
  lists the repositories the token covers, so it is written again when the App
  gets a new one. Emptying it withdraws the token and the key from the gateway.
- Before removing the Secret from this repository, empty it, wait for the new
  Job `openshell-providers` to complete, and check that
  `openshell provider refresh status github --workspace flux-admin` shows no
  App. Flux deletes the Secret, and the gateway would keep its copy.
- A cluster is ready also when its App is missing or does not work: the log of
  the Job `openshell-providers` and
  `openshell provider refresh status github --workspace flux-admin` say why.
- All of this lives in the gateway's database, on the volume claim
  `openshell-data-openshell-0`. Removing the `openshell` component deletes it.
  To restore what is in this repository, delete the two Jobs and reconcile
  the ResourceSet.

## CVE scan

Each cluster can scan the images its pods run with [Trivy](https://trivy.dev),
on demand. A scan is one Job, `cve-scan` in the `cve-scan` namespace,
generated by the `cve-scan` ResourceSet: it lists the running pods, scans each
image once by digest, without registry credentials, and writes the result to
the ConfigMap `cve-scan-report`. The Trivy and Flux CLI (kubectl) images are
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

It holds counts of findings by severity and of those with a fix, the images
that could not be scanned and why, and a `report` text listing the images by
severity, the packages with fixable CVEs and, when `cve` is set, the images
and workloads that hold it. A failed scan's `report` is the reason; a Job
stopped early leaves `status` at `running`, and
`kubectl -n cve-scan logs job/cve-scan --all-containers` says why.

Clean up by setting `run` back to `none` and `cve` to empty, which deletes the
Job and keeps the report. Do not delete the Job directly: the ResourceSet
recreates it.

```sh
kubectl -n cve-scan patch resourcesetinputprovider cve-scan-run --type merge \
  -p '{"spec":{"defaultValues":{"run":"none","cve":""}}}'
```

Through the Flux MCP server, the same steps use `patch_kubernetes_resource`
with `overwrite: true` to start and clean up, and `get_kubernetes_resources`
on `cve-scan-report` to read the result.

## OSV MCP

Each cluster runs the [OSV MCP server](https://github.com/StacklokLabs/osv-mcp)
in `agent-system`, next to the Flux MCP server, so that an agent can look up the
advisory behind a finding of the [CVE scan](#cve-scan): affected versions and,
for Go, the vulnerable symbols. It queries the public `api.osv.dev` and needs no
credentials. The component is `infra/osv-mcp`:

- A Deployment and a Service `osv-mcp` on port 8080, rendered by the `osv-mcp`
  ResourceSet. The image tag is an exact version, resolved to a digest in the
  cluster by the `osv-mcp` input provider.
- The pod runs as non-root with a read-only root filesystem, no capabilities
  and no service account token.
- The NetworkPolicy `osv-mcp-ingress` admits pods labelled
  `app.kubernetes.io/name: flux-agent` in `agent-system`.

An agent reaches it at `http://osv-mcp.agent-system:8080/mcp` (streamable HTTP,
stateless). Its tools are `query_vulnerability`, `query_vulnerabilities_batch`
and `get_vulnerability`.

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
  the tagged commit as `k8s-fleet:vX.Y.Z`, signs its digest as
  `release.yaml` on that tag, then moves `production` to it.
  `nubis-prod` accepts only that signature. Only org admins can create `v*`
  tags, and the workflow refuses a commit that is not on `main`. Tag the
  commit that staging runs:
  ```sh
  flux list artifacts oci://ghcr.io/nubis-weather/k8s-fleet --filter-regex '^staging$'
  git tag -s -m vX.Y.Z vX.Y.Z <commit of the staging revision> && git push origin vX.Y.Z
  ```

A change to a component or a tenant reaches dev first and production last; a
change to one cluster's directory reaches only that cluster. A promotion or a release takes everything merged up
to its commit: to hold a change back, revert it on `main` first.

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
   `staging/release.yaml`; after the merge, run `Promote`.
3. Once it is Ready in staging, a pull request sets it in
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
