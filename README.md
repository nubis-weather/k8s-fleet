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

## Versions

Dependabot bumps the GitHub Actions only. The versions it does not bump,
besides the add-on charts in [Add-on chart versions](#add-on-chart-versions):

| What | Version | Where |
|---|---|---|
| Flux distribution | a semver range | `clusters/*/flux-system/flux-instance.yaml` |
| Flux Operator chart | latest release, signature verified | `clusters/*/flux-system/flux-operator.yaml` |
| Flux Operator MCP chart | latest release, signature verified | `infra/flux-operator-mcp/controllers/base/release.yaml` |
| Flux Operator MCP image | the preview build of Flux Operator `main`, on every cluster: the `main-latest` tag of `ghcr.io/controlplaneio-fluxcd/flux-operator-mcp-preview`, resolved to its digest every minute | `infra/flux-operator-mcp/controllers/base/image.yaml` |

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
