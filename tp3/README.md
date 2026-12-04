# TP3: RED metrics of a microservice chain with eBPF (Beyla)

`order-api` (FastAPI) calls `pricing-engine` (Go). Neither service imports a telemetry library: Beyla reads the HTTP traffic from the kernel and exports the RED histograms to Prometheus.

| Path | Contents |
|---|---|
| `services/order-api/` | Service A, `POST /order` (uv, Dockerfile) |
| `services/pricing-engine/` | Service B, `GET /price`; fault injection through `BASE_LATENCY_MS`, `SLOW_RATIO`, `SLOW_LATENCY_MS`, `ERROR_RATE`, `CPU_WORK` |
| `k8s/` | kind cluster, namespace, kube-prometheus-stack values, both services, Beyla (DaemonSet, RBAC, config, ServiceMonitor), `regime.sh` |
| `k6/` | `constant.js` (50 RPS, 3 min), `ramp.js` (25 to 150 RPS), `run.sh` (runs k6 as a Job in the cluster) |
| `grafana/` | `perf-lab-red.json` (dashboard export), its generator, the screenshot script |
| `results/` | k6 summaries and RED numbers of the four runs |
| `compte-rendu/` | report (Typst, PDF) |

## Run

```bash
kind create cluster --config k8s/kind.yaml
kubectl apply -f k8s/namespace.yaml
helm install kps prometheus-community/kube-prometheus-stack --version 94.4.1 -n perf-lab -f k8s/kube-prometheus-stack.values.yaml

docker build -t order-api:1.0 services/order-api
docker build -t pricing-engine:1.0 services/pricing-engine
kind load docker-image order-api:1.0 pricing-engine:1.0 --name perf-lab
kubectl apply -f k8s/pricing-engine.yaml -f k8s/order-api.yaml -f k8s/beyla.yaml

kubectl -n perf-lab create configmap grafana-dashboard-perf-lab --from-file=grafana/perf-lab-red.json \
  --dry-run=client -o yaml | kubectl label --local -f - grafana_dashboard=1 -o yaml | kubectl apply -f -
```

Check the chain and the metrics:

```bash
kubectl -n perf-lab run curl --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- \
  curl -s -X POST http://order-api:8000/order -H 'Content-Type: application/json' -d '{"product_id":"book","quantity":2}'
kubectl -n perf-lab port-forward svc/beyla 19090:9090 &
curl -s localhost:19090/metrics | grep -E '^http_(server|client)_request_duration_seconds_bucket'
```

## Test regimes

```bash
k8s/regime.sh nominal    && k6/run.sh constant.js nominal
k8s/regime.sh errors     && k6/run.sh constant.js errors       # 10 % HTTP 500 on pricing-engine
k8s/regime.sh tail       && k6/run.sh constant.js tail         # 5 % of requests at 600 ms
k8s/regime.sh saturation && k6/run.sh ramp.js saturation       # limits.cpu 100m, 25 -> 150 RPS

kubectl -n perf-lab port-forward svc/kps-kube-prometheus-stack-prometheus 19091:9090 &
python3 results/collect.py nominal 180      # 360 for saturation
```

Grafana: `kubectl -n perf-lab port-forward svc/kps-grafana 13000:80`, dashboard "perf-lab — RED (eBPF / Beyla)" (anonymous read access, admin / perf-lab).
