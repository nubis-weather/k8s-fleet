# Nubis Weather fleet

The Flux configuration of the Nubis Weather clusters: the Flux instance of each
cluster, the cluster addons and the tenants. Three single-node kind clusters run
it, `nubis-dev`, `nubis-preview` and `nubis-prod`, and each one runs the
`dev`, `preview` or `production` overlay of the
[k8s-apps](https://github.com/nubis-weather/k8s-apps) `nubis` tenant, and the
`loadtest` tenant that sends it traffic.

## Layout

```sh
├── clusters
│   ├── nubis-dev
│   │   ├── flux-system
│   │   │   ├── flux-instance.yaml         # FluxInstance, syncs clusters/nubis-dev
│   │   │   ├── flux-operator.yaml         # Flux Operator manages its own Helm release
│   │   │   ├── flux-operator-values.yaml  # values of the Flux Operator chart
│   │   │   └── runtime-info.yaml          # CLUSTER_NAME and ENVIRONMENT
│   │   ├── infra.yaml                     # a Flux Kustomization per addon
│   │   └── tenants.yaml                   # the tenants, after the addons
│   ├── nubis-preview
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
Flux controllers: `nubis-dev` runs the `small` profile, `nubis-preview` and
`nubis-prod` the `medium` one.

## How a cluster syncs

Flux Operator is installed once on each cluster with the FluxInstance of
`clusters/<cluster>/flux-system`. From then on the cluster syncs itself:

1. The FluxInstance pulls `oci://ghcr.io/nubis-weather/k8s-fleet:latest`,
   verifies its signature and applies `clusters/<cluster>`. Flux Operator
   upgrades itself from the same directory.
2. `infra.yaml` applies each directory of `infra/` as its own Flux
   Kustomization. The Gateway configuration waits for the Envoy Gateway
   controller and its CRDs.
3. `tenants.yaml` waits for metrics-server and the Gateway, then applies
   `tenants/` with the cluster's `flux-runtime-info` substituted.
4. The `nubis` tenant pulls `oci://ghcr.io/nubis-weather/k8s-apps/nubis:latest`,
   verifies its signature and applies the overlay named by `ENVIRONMENT` to the
   `nubis` namespace, as the tenant's service account `flux`.
5. The `loadtest` tenant pulls
   `oci://ghcr.io/nubis-weather/k8s-apps/loadtest:latest`, verifies its
   signature and, once the `nubis` Kustomization is ready, applies it to the
   `loadtest` namespace, as the tenant's service account `flux`. It is the
   same in every cluster.

The clusters run the Flux multi-tenancy lockdown: a Kustomization or a
HelmRelease without a service account runs as `flux` of its own namespace, and
no Flux object refers to a source in another namespace. The addons are applied
as the `flux-operator` service account of `flux-system`; each addon namespace
has a service account `flux` bound to `cluster-admin`, which its HelmRelease
runs as.
The `flux` service account of each tenant is bound to `cluster-admin` in its
own namespace only.

The clusters pull eleven packages of `ghcr.io/nubis-weather`, all public, so
they need no pull secret:

| Package | What |
|---|---|
| `k8s-fleet` | this repository |
| `k8s-apps/nubis`, `k8s-apps/loadtest` | the tenants |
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

## Artifact

On every push to `main`, the `Push artifact` workflow packages the repository
as the Flux OCI artifact `ghcr.io/nubis-weather/k8s-fleet:latest`, if the
content changed, and signs its digest with cosign keyless.

Verify the signature:

```sh
cosign verify ghcr.io/nubis-weather/k8s-fleet:latest \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/nubis-weather/k8s-fleet/.github/workflows/push.yaml@refs/heads/main
```

Pull requests are checked by the `Validate` workflow: `manifests / validate`
builds every kustomize overlay and validates the manifests against the Flux
schemas, and `actions / validate` lints the workflows.

## License

This repository is licensed under the [Apache License 2.0](LICENSE).
