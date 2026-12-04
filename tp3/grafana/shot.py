"""Screenshot of the RED dashboard over one k6 run (Playwright + local Chrome, Grafana kiosk mode).

usage: uv run --with playwright python grafana/shot.py <regime> <out.png> [panel_id]
needs: kubectl -n perf-lab port-forward svc/kps-grafana 13000:80
"""

import sys
from pathlib import Path

from playwright.sync_api import sync_playwright

regime, out = sys.argv[1], sys.argv[2]
panel = sys.argv[3] if len(sys.argv) > 3 else None
res = Path(__file__).parent.parent / "results"
start = (int((res / f"{regime}.start").read_text()) - 20) * 1000
end = (int((res / f"{regime}.end").read_text()) + 30) * 1000

url = f"http://localhost:13000/d/perf-lab-red?orgId=1&from={start}&to={end}&theme=light&kiosk"
if panel:
    url = f"http://localhost:13000/d-solo/perf-lab-red?orgId=1&from={start}&to={end}&theme=light&panelId={panel}"

with sync_playwright() as p:
    browser = p.chromium.launch(executable_path="/usr/bin/google-chrome")
    page = browser.new_page(viewport={"width": 1600, "height": 1290} if not panel else {"width": 900, "height": 420},
                            device_scale_factor=2)
    page.goto(url, wait_until="networkidle")
    page.wait_for_timeout(4000)
    page.screenshot(path=out)
    browser.close()
