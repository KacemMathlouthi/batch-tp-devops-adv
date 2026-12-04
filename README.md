# batch-tp-devops-adv

Advanced DevOps labs, 2026–2027. One small FastAPI app (`app/`) deployed on Kubernetes from this repository, extended TP after TP.

| Folder | Contents |
|---|---|
| `app/` | FastAPI app + Dockerfile |
| `.github/workflows/` | builds and pushes the image on `v*` tags → `ghcr.io/kacemmathlouthi/tp-devops` |
| `k8s/` | Kustomize: `base/` + `overlays/dev/` (namespace, replicas, image tag) |
| `argocd/` | Argo CD Application (auto-sync, prune, self-heal), watching `k8s/overlays/dev` |
| `tp1/` | GitOps with Argo CD: continuous deployment, drift and self-heal, sync vs health, rollback |
| `tp2/` | intelligent CI/CD: multi-level tests, confidentiality scan, quality gate |
| `tp3/` | RED metrics of a two-service chain with eBPF (Beyla), Prometheus, Grafana, k6 |
| `docs/` | shared report template and fonts (TP2 onwards) |

Each `tpN/compte-rendu/` holds the report (Typst source and PDF, in French).

Build a report:

```bash
typst compile --root . --font-path docs/fonts tp2/compte-rendu/main.typ           # TP2 onwards
typst compile --font-path tp1/compte-rendu/fonts tp1/compte-rendu/main.typ        # TP1 (own layout and fonts)
```

## TP1: run

```bash
minikube start --driver=docker --cpus=2 --memory=4g
kubectl create namespace argocd
kubectl apply -n argocd --server-side -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl apply -f argocd/application.yaml
kubectl -n argocd port-forward svc/argocd-server 8080:443   # UI
kubectl -n tp-gitops port-forward svc/web 8081:80           # app
```

## TP1: deploy a new version

```bash
git tag v3 && git push origin v3          # CI builds the image
# k8s/overlays/dev/kustomization.yaml: newTag: v3
git commit -am "feat(k8s): deploy v3" && git push   # Argo CD deploys it
```
