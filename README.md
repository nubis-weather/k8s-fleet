# Nubis Weather fleet

The Flux configuration of the Nubis Weather clusters: the Flux instance of each
cluster, the cluster addons and the tenants. Three single-node kind clusters run
it, `nubis-dev`, `nubis-staging` and `nubis-prod`, and each one runs the
`dev`, `staging` or `production` overlay of the
[k8s-apps](https://github.com/nubis-weather/k8s-apps) `nubis` tenant, and the
`loadtest` tenant that sends it traffic.

## Layout

```sh
├── clusters
│   ├── nubis-dev
│   │   ├── flux-system
│   │   │   ├── flux-instance.yaml         # FluxInstance, syncs clusters/nubis-dev at the dev tag
│   │   │   ├── flux-operator.yaml         # Flux Operator manages its own Helm release
│   │   │   ├── flux-operator-values.yaml  # values of the Flux Operator chart
│   │   │   └── runtime-info.yaml          # CLUSTER_NAME and ENVIRONMENT
│   │   ├── artifacts.yaml                 # splits the artifact into one ExternalArtifact per addon and tenant
│   │   ├── infra.yaml                     # a Flux Kustomization per addon
│   │   └── tenants.yaml                   # a Flux Kustomization per tenant, after the addons
│   ├── nubis-staging
│   └── nubis-prod
├── infra
│   ├── metrics-server     # serves the HPAs of the tenants
│   ├── cert-manager
│   ├── flux-operator-mcp  # Flux MCP server on node port 30090
│   ├── envoy-gateway      # Envoy Gateway controller and the Gateway API CRDs
│   └── gateway            # the envoy GatewayClass and Gateway
└── tenants
    ├── nubis              # namespace, RBAC and sync of the nubis tenant
    └── loadtest           # namespace, RBAC and sync of the loadtest tenant
```

The clusters differ only in their name, their environment and the size of their
Flux controllers: `nubis-dev` runs the `small` profile, `nubis-staging` and
`nubis-prod` the `medium` one.

## How a cluster syncs

Flux Operator is installed once on each cluster with the FluxInstance of
`clusters/<cluster>/flux-system`. From then on the cluster syncs itself:

1. The FluxInstance pulls `oci://ghcr.io/nubis-weather/k8s-fleet` at the tag
   of the cluster's environment, `dev`, `staging` or `production`, verifies
   its signature and applies `clusters/<cluster>`. Flux Operator upgrades
   itself from the same directory.
2. `artifacts.yaml` splits the artifact with two ArtifactGenerators: one
   ExternalArtifact per directory of `infra/`, named after it, and one per
   directory of `tenants/`, named `tenant-<tenant>`. The revision of each
   ExternalArtifact is the digest of its own files, so a change to one addon
   reconciles that addon only.
3. `infra.yaml` applies each addon from its ExternalArtifact as its own Flux
   Kustomization. The Gateway configuration waits for the Envoy Gateway
   controller and its CRDs.
4. `tenants.yaml` waits for metrics-server and the Gateway, then applies
   each tenant from its ExternalArtifact with the cluster's
   `flux-runtime-info` substituted.
5. Each tenant pulls `oci://ghcr.io/nubis-weather/k8s-apps` at the tag of the
   cluster's environment and verifies its signature, in its own namespace.
   An ArtifactGenerator there, run as the tenant's service account `flux`,
   keeps only the tenant's files: `nubis` the base and the overlay named
   by `ENVIRONMENT`, `loadtest` the clients. The tenant's
   Kustomization applies them to its namespace as `flux`. `loadtest` starts
   once the `nubis` Kustomization is ready.

The clusters run the Flux multi-tenancy lockdown: a Kustomization or a
HelmRelease without a service account runs as `flux` of its own namespace, and
no Flux object refers to a source in another namespace. The addons are applied
as the `flux-operator` service account of `flux-system`; each addon namespace
has a service account `flux` bound to `cluster-admin`, which its HelmRelease
runs as.
The `flux` service account of each tenant is bound to `cluster-admin` in its
own namespace only.

The clusters pull ten packages of `ghcr.io/nubis-weather`, all public, so
they need no pull secret:

| Package | What |
|---|---|
| `k8s-fleet` | this repository |
| `k8s-apps` | the tenants |
| `charts/microservice` | the chart of every service |
| `nubis`, `nowcast`, `forecast`, `climate`, `station`, `satellite`, `radar` | the service images |

## Versions

Dependabot bumps the GitHub Actions only. The versions it does not bump:

| What | Version | Where |
|---|---|---|
| Flux distribution | `2.10.x` | `clusters/*/flux-system/flux-instance.yaml` |
| Flux Operator chart | latest release, signature verified | `clusters/*/flux-system/flux-operator.yaml` |
| Flux Operator MCP chart | latest release, signature verified | `infra/flux-operator-mcp/release.yaml` |
| metrics-server chart | `3.14.0` | `infra/metrics-server/release.yaml` |
| cert-manager chart | `v1.21.3` | `infra/cert-manager/release.yaml` |
| Envoy Gateway chart | `1.10.x` | `infra/envoy-gateway/release.yaml` |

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

- Every push to `main` packages the repository and moves `dev`, if the
  content changed, and signs the digest with cosign keyless.
- The `Promote` workflow, run with `environment: staging`, points `staging`
  at the digest of `dev`; run with `environment: production`, it points
  `production` at the digest of `staging`. It verifies the signature first.
  An optional `digest` input makes it fail if the previous environment's tag
  has moved on since that digest was checked. Promoting to production waits
  for a reviewer of the `production` GitHub Environment.

A change to an addon, a tenant or a single cluster's directory reaches dev
first and production last. A promotion takes everything merged up to the
promoted commit: to hold a change back, revert it on `main` first.

Show what each environment runs:

```sh
flux list artifacts oci://ghcr.io/nubis-weather/k8s-fleet
```

Verify a signature:

```sh
cosign verify ghcr.io/nubis-weather/k8s-fleet:<environment> \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/nubis-weather/k8s-fleet/.github/workflows/push.yaml@refs/heads/main
```

Pull requests are checked by the `Validate` workflow: `manifests / validate`
builds every kustomize overlay and validates the manifests against the Flux
schemas, and `actions / validate` lints the workflows.

## License

This repository is licensed under the [Apache License 2.0](LICENSE).
