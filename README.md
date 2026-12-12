# BJJ Platform GitOps

[![Flux CD](https://img.shields.io/badge/Flux_CD-v2.9-blue?logo=flux&logoColor=white)](https://fluxcd.io/)
[![AKS](https://img.shields.io/badge/Azure-AKS-0078D4?logo=microsoftazure&logoColor=white)](https://learn.microsoft.com/azure/aks/)
[![Istio](https://img.shields.io/badge/Istio-1.29_ambient-466BB0?logo=istio&logoColor=white)](https://istio.io/)
[![Helm / OCI](https://img.shields.io/badge/Helm-OCI_(GHCR)-0F1689?logo=helm&logoColor=white)](https://helm.sh/)
[![Renovate](https://img.shields.io/badge/deps-Renovate-1A1F6C?logo=renovatebot&logoColor=white)](https://docs.renovatebot.com/)
[![CI](https://img.shields.io/badge/CI-manifest_validation-success)](.github/workflows/manifest-validation.yaml)

Declarative GitOps for the **BJJ Platform** on **Azure Kubernetes Service**, continuously reconciled by **Flux CD v2**.

If you are new here: read this page, then [Architecture](docs/architecture.md) → [Deploy](docs/deploy.md) → [Releases](docs/releases.md). Day-two ops live in [Operations](docs/operations.md).

---

## Purpose

This repository is the **source of truth** for cluster application state:

| Goal | How |
|------|-----|
| Safe, auditable deploys | Every change is a Git commit; Flux reconciles |
| Multi-environment delivery | Kustomize base + overlays (`dev` / `stg` / `prod`) |
| Hybrid dependency updates | Flux image automation (app tags in **dev**) + Renovate (charts & Actions) |
| Secure platform defaults | Istio ambient mesh, External Secrets, cert-manager, Kyverno |

**Do not** `kubectl apply` Flux-managed resources. Change Git, open a PR, merge, and let Flux reconcile.

---

## Quick start (onboarding)

1. **Clone** this repo and install tools: `kubectl`, `flux`, `kustomize` (optional: `kubeconform`, `yamllint`).
   Or skip the installs — **Reopen in Container** ships all of them pinned to the
   versions CI uses. See [`.devcontainer/README.md`](.devcontainer/README.md).
2. **Skim** [repository layout](#repository-layout) and [architecture](docs/architecture.md).
3. **Validate** a change locally: see [Deploy — local checks](docs/deploy.md#local-validation).
4. **Open a PR** against `main`. CI runs manifest validation / flux-local checks.
5. **After merge**, Flux applies state. Watch with:
   ```bash
   flux get ks --watch
   flux get hr -A | grep -v True
   ```
6. **Promote** app images or charts to stg/prod via PR — never rely on auto-promotion. Details: [Releases](docs/releases.md).

---

## Environments

| Environment | Cluster overlay | Image tags | Chart pin | Notes |
|-------------|-----------------|------------|-----------|--------|
| **dev** | `aks-bjj-platform-dev-sdc-01` | Flux Image Automation (`$imagepolicy`) | Per-overlay OCI tag | Cost-trimmed (observability mostly off); Cloudflare Tunnel ingress |
| **stg** | `aks-bjj-platform-stg-sdc-01` | Manual / promotion PR | Per-overlay OCI tag | Full-ish platform stack; promotion review |
| **prod** | `aks-bjj-platform-prod-sdc-01` | Manual / promotion PR | Per-overlay OCI tag | Production; required review; some cost gates (e.g. Tempo) |

Bootstrap path per cluster: `kubernetes/clusters/<cluster-name>/`.

---

## Repository layout

```
kubernetes/
├── apps/
│   ├── base/                 # Shared, env-agnostic manifests
│   │   ├── bjj-platform/         # Long-lived app (umbrella Helm chart + image automation)
│   │   ├── bjj-platform-preview/ # Dev-only PR/SHA ephemeral env factory
│   │   ├── istio-system/     # Control plane, ztunnel, policies, Gateway API
│   │   ├── istio-ingress/    # Gateway API Gateway + HTTP redirect
│   │   ├── istio-egress/     # ServiceEntry whitelist (REGISTRY_ONLY)
│   │   ├── network-system/   # cert-manager, external-dns, cloudflare-tunnel
│   │   ├── external-secrets/ # ESO + stores + cluster secrets
│   │   ├── observability/    # Prometheus, Grafana, Loki, Tempo, OTel, Kiali, oauth2-proxy
│   │   ├── actions-runner-system/
│   │   ├── kyverno/
│   │   └── flux-system/      # Helm/OCI sources, Flux extras
│   └── overlays/
│       ├── aks-bjj-platform-dev-sdc-01/
│       ├── aks-bjj-platform-stg-sdc-01/
│       └── aks-bjj-platform-prod-sdc-01/
└── clusters/                 # Flux entrypoint per cluster (apps Kustomization)

docs/                         # Human onboarding & ops guides (this set)
.agent/rules/core-gitops.md   # AI constraints for Flux YAML
.agent/validate.sh            # Agent-facing wrapper around scripts/validate.sh
scripts/validate.sh           # Local lint / kustomize / schema / Flux checks (--fix, --only)
renovate.json                 # Chart + Actions dependency PRs
```

### File conventions

| File | Role |
|------|------|
| `ks.yaml` / `k8.yaml` | Flux **Kustomization** — reconciles a path |
| `helmrelease.yaml` | Flux **HelmRelease** — installs/upgrades a chart |
| `ocirepository.yaml` | **OCIRepository** — OCI Helm chart source (e.g. GHCR) |
| `kustomization.yaml` | Kustomize resource list / patches |
| `values.yaml` | Helm values (often via `configMapGenerator`) |
| `helmrelease-images.yaml` | Per-env image tag patches (Flux markers **only in dev**) |

---

## Architecture (summary)

![Platform architecture](docs/diagrams/architecture.drawio.svg)

The diagram reads left to right as the reconciliation flow, with the live
request path as a separate strip along the bottom. It renders here and opens
for editing in [diagrams.net](https://app.diagrams.net/) or the draw.io VS Code
extension — see [docs/diagrams/](docs/diagrams/).

**Platform highlights**

- **Mesh**: Istio **ambient** (ztunnel). Workloads enroll with `istio.io/dataplane-mode: ambient` — not sidecar injection.
- **Ingress**: Kubernetes **Gateway API** in `istio-ingress`; TLS via cert-manager + Let’s Encrypt (DNS-01 / Cloudflare).
- **Egress**: `REGISTRY_ONLY` — external hosts need a `ServiceEntry`.
- **Secrets**: External Secrets Operator → Azure Key Vault (Workload Identity).
- **App**: `bjj-platform` umbrella chart from `oci://ghcr.io/ianoflynnautomation/bjj-platform`.

Full diagram, dependency chain, and variable substitution: **[docs/architecture.md](docs/architecture.md)**.

---

## Documentation map

| Doc | Contents |
|-----|----------|
| [Architecture](docs/architecture.md) | Stack, base/overlay, deps, mesh, variables |
| [Decisions (ADRs)](docs/adr/) | *Why* it is built this way — ambient mesh, REGISTRY_ONLY egress, dev-only previews, cost gating |
| [Diagrams](docs/diagrams/) | Editable `architecture.drawio.svg` |
| [bjj-platform](docs/bjj-platform.md) | Long-lived app: HelmRelease, routes, secrets, netpols, image automation |
| [bjj-platform-preview](docs/bjj-platform-preview.md) | Dev-only PR/SHA test factory (ResourceSet, Kyverno, ARC) |
| [Deploy](docs/deploy.md) | Local validation, bootstrap, applying changes |
| [Releases](docs/releases.md) | Helm/OCI charts, image automation, promotion, Renovate |
| [Operations](docs/operations.md) | Flux commands, debug, common failures, rollback |
| [Contributing](CONTRIBUTING.md) | PR workflow, style, ownership |
| [Security](SECURITY.md) | Vulnerability reporting |

Agent-oriented conventions: `AGENTS.md` / `CLAUDE.md`. Flux YAML generation: `.agent/rules/core-gitops.md` and skill `/flux-cd-gitops-engineering` (not a substitute for this guide).

---

## Useful commands

```bash
# Status
flux check
flux get ks
flux get hr -A
flux get ks | grep -v True

# Always reconcile source first
flux reconcile source git flux-system
flux reconcile ks <name> --with-source

# Debug
flux logs --level=error
flux trace helmrelease/<name> -n <namespace>
flux suspend ks <name>   # then: flux resume ks <name>
```

More: **[docs/operations.md](docs/operations.md)**.

---

## Contributing & contacts

- Workflow, style, and review expectations: **[CONTRIBUTING.md](CONTRIBUTING.md)**
- Default code owner for `kubernetes/` and infra docs: **@ianoflynn** (see [CODEOWNERS](.github/CODEOWNERS))
- Security issues: **[SECURITY.md](SECURITY.md)** — do not open a public issue for secrets or exploits
- Infrastructure / cluster / Flux ownership: contact **@ianoflynn** before changing bootstrap paths, mesh policy, or promotion rules

---

## References

- [Flux CD](https://fluxcd.io/docs/)
- [Istio ambient](https://istio.io/latest/docs/ambient/)
- [Kubernetes Gateway API](https://gateway-api.sigs.k8s.io/)
- [External Secrets Operator](https://external-secrets.io/)
- [cert-manager](https://cert-manager.io/docs/)
- [Kustomize](https://kustomize.io/)
