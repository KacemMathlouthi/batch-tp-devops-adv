"""Read the RED numbers of one test window from Prometheus (Beyla metrics).

usage: python results/collect.py <regime> <load seconds>   (reads results/<regime>.start / .end)
Counters are read at the start and at the end of the k6 run and subtracted (PromQL @ modifier),
so the numbers cover exactly that run.
Needs: kubectl -n perf-lab port-forward svc/kps-kube-prometheus-stack-prometheus 19091:9090
"""

import json
import sys
import urllib.parse
import urllib.request
from pathlib import Path

PROM = "http://localhost:19091/api/v1/query"
SRV = "http_server_request_duration_seconds"
CLI = "http_client_request_duration_seconds"

regime = sys.argv[1]
load_s = int(sys.argv[2])  # duration of the k6 scenario, without the k6 start-up time
here = Path(__file__).parent
start = int((here / f"{regime}.start").read_text())
end = int((here / f"{regime}.end").read_text())
end += 10  # let the last scrape (every 5 s) land


def query(expr):
    url = PROM + "?" + urllib.parse.urlencode({"query": expr, "time": end})
    res = json.load(urllib.request.urlopen(url))["data"]["result"]
    return float(res[0]["value"][1]) if res else float("nan")


def delta(series, by=""):
    """series increase between start and end of the run"""
    # per series: end - start; a series born during the run (new pod) counts from 0
    group = f" by ({by})" if by else ""
    return f"sum{group} (({series} @ {end} - {series} @ {start}) or {series} @ {end})"


def stats(metric, sel):
    count = delta(f"{metric}_count{{{sel}}}")
    errors = delta(f'{metric}_count{{{sel},http_response_status_code=~"5.."}}')
    out = {
        "rps": query(f"{count} / {load_s}"),
        "avg_ms": 1000 * query(f"{delta(f'{metric}_sum{{{sel}}}')} / {count}"),
        "err_pct": 100 * query(f"({errors} or vector(0)) / {count}"),
    }
    for q in (0.50, 0.95, 0.99):
        out[f"p{int(q * 100)}_ms"] = 1000 * query(
            f"histogram_quantile({q}, {delta(f'{metric}_bucket{{{sel}}}', 'le')})"
        )
    return out


rows = {
    "order-api (serveur)": stats(SRV, 'service_name="order-api",http_route="/order"'),
    "order-api -> pricing-engine (client)": stats(CLI, 'service_name="order-api"'),
    "pricing-engine (serveur)": stats(SRV, 'service_name="pricing-engine",http_route="/price"'),
}
cols = ["rps", "avg_ms", "p50_ms", "p95_ms", "p99_ms", "err_pct"]
print(f"regime={regime} window={end - 10 - start}s")
print(f"{'':38}" + "".join(f"{c:>9}" for c in cols))
for name, s in rows.items():
    print(f"{name:38}" + "".join(f"{s[c]:9.1f}" for c in cols))
(here / f"{regime}.json").write_text(json.dumps(rows, indent=2) + "\n")
