"""Generate the RED dashboard (perf-lab-red.json). Run: uv run python grafana/build_dashboard.py"""

import json
from pathlib import Path

DS = {"type": "prometheus", "uid": "prometheus"}
SRV = "http_server_request_duration_seconds"
CLI = "http_client_request_duration_seconds"
A = 'service_name="order-api"'


def q(expr, legend):
    return {"datasource": DS, "expr": expr, "legendFormat": legend, "refId": legend[:20]}


def ts(pid, title, targets, unit, x, y, w=12, h=10, maxv=None, soft_max=None):
    p = {
        "id": pid, "type": "timeseries", "title": title, "datasource": DS,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "targets": targets,
        "fieldConfig": {"defaults": {"unit": unit, "custom": {"lineWidth": 2, "fillOpacity": 0}}, "overrides": []},
        "options": {"legend": {"displayMode": "table", "placement": "bottom", "calcs": ["lastNotNull", "max"]},
                    "tooltip": {"mode": "multi"}},
    }
    if soft_max is not None:
        p["fieldConfig"]["defaults"]["min"] = 0
        p["fieldConfig"]["defaults"]["custom"]["axisSoftMax"] = soft_max
    if maxv is not None:
        p["fieldConfig"]["defaults"]["max"] = maxv
    return p


def quantile(qv, sel):
    return f"histogram_quantile({qv}, sum(rate({SRV}_bucket{{{sel}}}[1m])) by (le))"


panels = [
    ts(1, "Rate : débit par service (req/s)", [
        q(f'sum(rate({SRV}_count{{namespace="perf-lab"}}[1m])) by (service_name)', "{{service_name}}"),
    ], "reqps", 0, 0),
    ts(2, "Duration : order-api (p50, p95, p99, moyenne)", [
        q(quantile(0.50, A), "p50"),
        q(quantile(0.95, A), "p95"),
        q(quantile(0.99, A), "p99"),
        q(f"sum(rate({SRV}_sum{{{A}}}[1m])) / sum(rate({SRV}_count{{{A}}}[1m]))", "moyenne"),
    ], "s", 12, 0),
    ts(3, "Décomposition de la latence moyenne : T_interne(A) = T_serveur(A) − T_client(A→B)", [
        q(f"sum(rate({SRV}_sum{{{A}}}[1m])) / sum(rate({SRV}_count{{{A}}}[1m]))", "T_serveur(A)"),
        q(f"sum(rate({CLI}_sum{{{A}}}[1m])) / sum(rate({CLI}_count{{{A}}}[1m]))", "T_client(A→B)"),
        q(f"sum(rate({SRV}_sum{{{A}}}[1m])) / sum(rate({SRV}_count{{{A}}}[1m]))"
          f" - sum(rate({CLI}_sum{{{A}}}[1m])) / sum(rate({CLI}_count{{{A}}}[1m]))", "T_interne(A)"),
    ], "s", 0, 10),
    ts(4, "Errors : part de réponses 5xx (serveur par service, et client A→B)", [
        q(f'sum(rate({SRV}_count{{namespace="perf-lab",http_response_status_code=~"5.."}}[1m])) by (service_name)'
          f' / sum(rate({SRV}_count{{namespace="perf-lab"}}[1m])) by (service_name)'
          # 0 instead of "no data" while there is no 5xx at all
          f' or sum(rate({SRV}_count{{namespace="perf-lab"}}[1m])) by (service_name) * 0', "serveur {{service_name}}"),
        q(f'sum(rate({CLI}_count{{{A},http_response_status_code=~"5.."}}[1m]))'
          f" / sum(rate({CLI}_count{{{A}}}[1m]))"
          f" or sum(rate({CLI}_count{{{A}}}[1m])) * 0", "client order-api → pricing-engine"),
    ], "percentunit", 12, 10, soft_max=0.15),
    ts(5, "Duration p99 par service (serveur)", [
        q(f'histogram_quantile(0.99, sum(rate({SRV}_bucket{{namespace="perf-lab"}}[1m])) by (le, service_name))',
          "p99 {{service_name}}"),
        q(f'histogram_quantile(0.50, sum(rate({SRV}_bucket{{namespace="perf-lab"}}[1m])) by (le, service_name))',
          "p50 {{service_name}}"),
    ], "s", 0, 20),
    ts(6, "CPU pricing-engine (cœurs) et part de périodes bridées", [
        q('sum(rate(container_cpu_usage_seconds_total{namespace="perf-lab",container="pricing-engine"}[1m]))',
          "CPU utilisé (cœurs)"),
        q('sum(rate(container_cpu_cfs_throttled_periods_total{namespace="perf-lab",container="pricing-engine"}[1m]))'
          ' / sum(rate(container_cpu_cfs_periods_total{namespace="perf-lab",container="pricing-engine"}[1m]))',
          "périodes bridées (ratio)"),
    ], "short", 12, 20),
]

dashboard = {
    "uid": "perf-lab-red", "title": "perf-lab — RED (eBPF / Beyla)",
    "schemaVersion": 39, "version": 1, "editable": True,
    "time": {"from": "now-15m", "to": "now"}, "refresh": "5s",
    "timezone": "browser", "tags": ["perf-lab", "beyla", "red"],
    "panels": panels,
}

out = Path(__file__).with_name("perf-lab-red.json")
out.write_text(json.dumps(dashboard, indent=2, ensure_ascii=False) + "\n")
print(f"wrote {out}")
