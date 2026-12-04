"""Per-step numbers of the saturation ramp (6 steps of 60 s: 25, 50, ... 150 RPS).

For each step, over its last 40 s (after the 5 s ramp and some settling):
offered load, throughput, mean / p50 / p99 of order-api, CPU and throttled periods of pricing-engine,
CPU of order-api,
and L = lambda * W (Little's law: requests in the system).

usage: python results/steps.py   (needs the Prometheus port-forward on 19091, like collect.py)
"""

import json
import urllib.parse
import urllib.request
from pathlib import Path

PROM = "http://localhost:19091/api/v1/query"
SRV = "http_server_request_duration_seconds"
A = 'service_name="order-api",http_route="/order"'
B = 'service_name="pricing-engine",http_route="/price"'

here = Path(__file__).parent
start = int((here / "saturation.start").read_text())
k6_init = 4  # k6 start-up before the first request (seconds)


def query(expr, t):
    url = PROM + "?" + urllib.parse.urlencode({"query": expr, "time": t})
    res = json.load(urllib.request.urlopen(url))["data"]["result"]
    return float(res[0]["value"][1]) if res else float("nan")


rows = []
print(f"{'offert':>7} {'débit B':>8} {'débit A':>8} {'moy A':>9} {'p50 A':>9} {'p99 A':>9} {'CPU B':>7} {'bridé B':>8} {'CPU A':>7} {'L=λW':>7}")
for i, offered in enumerate([25, 50, 75, 100, 125, 150]):
    t = start + k6_init + 60 * (i + 1)  # end of the step
    w = "40s"
    thr_b = query(f"sum(rate({SRV}_count{{{B}}}[{w}]))", t)
    thr_a = query(f"sum(rate({SRV}_count{{{A}}}[{w}]))", t)
    mean_a = query(f"sum(rate({SRV}_sum{{{A}}}[{w}])) / sum(rate({SRV}_count{{{A}}}[{w}]))", t)
    p50 = query(f"histogram_quantile(0.5, sum(rate({SRV}_bucket{{{A}}}[{w}])) by (le))", t)
    p99 = query(f"histogram_quantile(0.99, sum(rate({SRV}_bucket{{{A}}}[{w}])) by (le))", t)
    cpu = query('sum(rate(container_cpu_usage_seconds_total{namespace="perf-lab",container="pricing-engine"}[40s]))', t)
    cpu_a = query('sum(rate(container_cpu_usage_seconds_total{namespace="perf-lab",container="order-api"}[40s]))', t)
    throttled = query('sum(rate(container_cpu_cfs_throttled_periods_total{namespace="perf-lab",container="pricing-engine"}[40s]))'
                      ' / sum(rate(container_cpu_cfs_periods_total{namespace="perf-lab",container="pricing-engine"}[40s]))', t)
    row = dict(offered=offered, thr_b=thr_b, thr_a=thr_a, mean_ms=mean_a * 1000, p50_ms=p50 * 1000,
               p99_ms=p99 * 1000, cpu_b=cpu, throttled_b=throttled, cpu_a=cpu_a, little_L=thr_a * mean_a)
    rows.append(row)
    print(f"{offered:7} {thr_b:8.1f} {thr_a:8.1f} {mean_a*1000:9.0f} {p50*1000:9.0f} {p99*1000:9.0f} {cpu:7.3f} {throttled:8.2f} {cpu_a:7.2f} {thr_a*mean_a:7.1f}")
(here / "saturation-steps.json").write_text(json.dumps(rows, indent=2) + "\n")
