#!/usr/bin/env python3
"""PayFlex quality gate: classify each indicator as OK, WARNING (non-critical) or CRITICAL.

    gate.py <stage>     evaluate one stage from its reports, exit 1 on a critical error
    gate.py report      merge every stage verdict into the final quality / incident report

Stages, in pipeline order: secrets, unit, sonar, integration, artifacts, performance.
Each stage writes reports/gate-<stage>.json; warnings and errors also become GitHub
annotations, and every verdict is appended to the job summary ($GITHUB_STEP_SUMMARY).
"""

import json
import os
import sys
import tomllib
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REPORTS = Path(os.environ.get("REPORTS_DIR", ROOT / "reports"))
T = tomllib.loads((ROOT / "ci" / "thresholds.toml").read_text())

OK, WARN, CRIT = "OK", "WARNING", "CRITICAL"
ICON = {OK: "🟢", WARN: "🟠", CRIT: "🔴"}


class Verdict:
    def __init__(self, stage: str):
        self.stage, self.items = stage, []

    def add(self, name, value, level, message, details=None):
        self.items.append({"indicator": name, "value": value, "level": level,
                           "message": message, "details": details or []})

    @property
    def level(self):
        levels = {i["level"] for i in self.items}
        return CRIT if CRIT in levels else WARN if WARN in levels else OK


def load(name):
    path = REPORTS / name
    if not path.exists():
        raise SystemExit(f"::error title=quality gate::missing report {path}")
    return json.loads(path.read_text())


# ── stages ──────────────────────────────────────────────────────────────
SECRET_SCOPES = ("history", "source")              # git history, working tree (code + config)
ARTIFACT_SCOPES = ("image", "logs", "reports")     # built image, app logs, test reports


def leaks_in(scopes):
    """Distinct leaks: the same secret seen by two scans (history and working tree) counts once."""
    found, scanned = {}, []
    for scope in scopes:
        f = REPORTS / f"gitleaks-{scope}.json"
        if not f.exists():
            continue
        scanned.append(scope)
        for leak in json.loads(f.read_text() or "[]"):
            key = f"{leak['RuleID']} in {leak['File']}:{leak['StartLine']}"
            found.setdefault(key, []).append(scope)
    leaks = [f"{key} (found by: {', '.join(where)})" for key, where in found.items()]
    return leaks, scanned


def confidentiality_rate(n_leaks: int) -> float:
    """Rate = (1 - leaks / max tolerated) x 100 %, with max tolerated = 0.

    With a threshold of 0 the ratio is only defined for 0 leaks (rate 100 %); any leak
    makes the rate fall to 0 %, the limit of the formula when the threshold tends to 0.
    """
    return 100.0 if n_leaks <= T["confidentiality"]["max_leaks"] else 0.0


def confidentiality(v: Verdict, scopes):
    leaks, scanned = leaks_in(scopes)
    n, rate = len(leaks), confidentiality_rate(len(leaks))
    v.add("Confidentiality rate", f"{rate:.0f} % ({n} leak(s))", OK if rate == 100 else CRIT,
          f"no secret or PII found in: {', '.join(scanned)}" if n == 0 else
          f"{n} secret(s)/PII found in {', '.join(scanned)}: rate {rate:.0f} % < 100 %", leaks)


def stage_secrets(v: Verdict):
    confidentiality(v, SECRET_SCOPES)


def stage_artifacts(v: Verdict):
    confidentiality(v, ARTIFACT_SCOPES)


def stage_unit(v: Verdict):
    suite = ET.parse(REPORTS / "junit-unit.xml").getroot()
    suite = suite if suite.tag == "testsuite" else suite.find("testsuite")
    tests, failed = int(suite.get("tests")), int(suite.get("failures")) + int(suite.get("errors"))
    failures = [f"{c.get('classname')}.{c.get('name')}" for c in suite.iter("testcase")
                if c.find("failure") is not None or c.find("error") is not None]
    v.add("Unit tests", f"{tests - failed}/{tests} passed",
          CRIT if failed > T["unit_tests"]["max_failures"] else OK,
          "all unit tests pass" if not failed else f"{failed} unit test(s) fail", failures)

    cov = float(ET.parse(ROOT / "app" / "coverage.xml").getroot().get("line-rate")) * 100
    c = T["coverage"]
    level = OK if cov >= c["target"] else WARN if cov >= c["critical_below"] else CRIT
    msg = {OK: f"coverage {cov:.1f} % >= {c['target']} %",
           WARN: f"Attention, couverture à {cov:.1f} % (objectif {c['target']} %)",
           CRIT: f"coverage {cov:.1f} % < {c['critical_below']} %"}[level]
    v.add("Code coverage", f"{cov:.1f} %", level, msg)


def stage_sonar(v: Verdict):
    status = load("sonar-gate.json")["projectStatus"]
    failed = [f"{c['metricKey']} = {c.get('actualValue')} (limit {c['comparator']} {c['errorThreshold']})"
              for c in status.get("conditions", []) if c["status"] == "ERROR"]
    v.add("SonarQube quality gate", status["status"], CRIT if status["status"] == "ERROR" else OK,
          "quality gate PayFlex passed" if not failed else "quality gate PayFlex failed", failed)

    m = {x["metric"]: x.get("value") for x in load("sonar-measures.json")["component"]["measures"]}
    issues = load("sonar-issues.json")["issues"]
    smells = int(m.get("software_quality_maintainability_issues") or m.get("code_smells") or 0)
    s = T["sonar"]
    v.add("Code smells", smells, WARN if smells > s["warn_code_smells_above"] else OK,
          f"{smells} maintainability issue(s): technical debt, not blocking" if smells else "no code smell",
          [f"{i['component'].split(':')[-1]}:{i.get('line', '?')} {i['message']}" for i in issues
           if any(q["softwareQuality"] == "MAINTAINABILITY" for q in i.get("impacts", []))][:10])
    rating = float(m.get("software_quality_reliability_rating") or 1)
    letter = "ABCDE"[int(rating) - 1]
    bugs = [f"{i['component'].split(':')[-1]}:{i.get('line', '?')} {i['message']}" for i in issues
            if any(q["softwareQuality"] == "RELIABILITY" for q in i.get("impacts", []))][:10]
    level = CRIT if rating > 3 else WARN if rating > s["warn_reliability_rating_above"] else OK
    v.add("Reliability (bugs)", letter, level,
          {OK: "no bug", WARN: f"minor bug(s), reliability {letter}",
           CRIT: f"blocking / high bug, reliability {letter}"}[level], bugs)


def stage_integration(v: Verdict):
    run = load("newman.json")["run"]
    a = run["stats"]["assertions"]
    failures = [f"{f['source']['name']}: {f['error']['test']} ({f['error']['message']})"
                for f in run.get("failures", [])]
    failed = a["failed"]
    v.add("API integration (Newman)", f"{a['total'] - failed}/{a['total']} assertions",
          CRIT if failed > T["integration"]["max_failed_assertions"] else OK,
          "every API contract holds" if not failed else f"{failed} API assertion(s) fail", failures)


def stage_performance(v: Verdict):
    m = load("k6-summary.json")["metrics"]
    p95 = m["http_req_duration"]["p(95)"]
    errors = m["http_req_failed"]["value"]
    reqs = m["http_reqs"]["count"]
    p = T["performance"]
    level = CRIT if p95 > p["p95_critical_ms"] else WARN if p95 >= p["p95_target_ms"] else OK
    v.add("Latency p95 (k6)", f"{p95:.0f} ms", level,
          {OK: f"p95 {p95:.0f} ms < {p['p95_target_ms']} ms",
           WARN: f"p95 {p95:.0f} ms between {p['p95_target_ms']} and {p['p95_critical_ms']} ms",
           CRIT: f"p95 {p95:.0f} ms > {p['p95_critical_ms']} ms"}[level],
          [f"{reqs} requests, avg {m['http_req_duration']['avg']:.0f} ms, "
           f"p99 {m['http_req_duration']['p(99)']:.0f} ms, max {m['http_req_duration']['max']:.0f} ms"])
    level = CRIT if errors > p["errors_critical"] else WARN if errors >= p["errors_target"] else OK
    v.add("Error rate (k6)", f"{errors * 100:.2f} %", level,
          {OK: f"errors {errors * 100:.2f} % < {p['errors_target'] * 100:.0f} %",
           WARN: f"errors {errors * 100:.2f} % between {p['errors_target'] * 100:.0f} and "
                 f"{p['errors_critical'] * 100:.0f} %",
           CRIT: f"errors {errors * 100:.2f} % > {p['errors_critical'] * 100:.0f} %"}[level])


# pipeline order
STAGES = {"secrets": stage_secrets, "unit": stage_unit, "sonar": stage_sonar,
          "integration": stage_integration, "artifacts": stage_artifacts,
          "performance": stage_performance}
TITLES = {"secrets": "Confidentiality: source, config, history", "unit": "Unit tests & coverage",
          "sonar": "Code quality (SonarQube)", "integration": "Integration tests (API)",
          "artifacts": "Confidentiality: image, logs, reports", "performance": "Performance (k6)"}


# ── output ──────────────────────────────────────────────────────────────
def summary(text: str):
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a", encoding="utf-8") as f:
            f.write(text + "\n")


def table(items):
    rows = ["| | Indicator | Value | Verdict |", "|---|---|---|---|"]
    rows += [f"| {ICON[i['level']]} | {i['indicator']} | {i['value']} | {i['message']} |" for i in items]
    return "\n".join(rows)


def run_stage(stage: str) -> int:
    v = Verdict(stage)
    STAGES[stage](v)
    REPORTS.mkdir(exist_ok=True)
    (REPORTS / f"gate-{stage}.json").write_text(json.dumps(
        {"stage": stage, "level": v.level, "indicators": v.items}, indent=2, ensure_ascii=False))

    for i in v.items:
        line = f"[{i['level']}] {i['indicator']}: {i['value']} - {i['message']}"
        print(line)
        for d in i["details"]:
            print(f"    - {d}")
        if i["level"] == WARN:
            print(f"::warning title={i['indicator']}::{i['message']}")
        elif i["level"] == CRIT:
            print(f"::error title=CRITICAL - {i['indicator']}::{i['message']}")
    summary(f"### {ICON[v.level]} {TITLES[stage]}: {v.level}\n\n{table(v.items)}\n")
    if v.level == CRIT:
        print(f"\nCRITICAL error in stage '{stage}': pipeline stopped, nothing will be deployed.")
        return 1
    return 0


def report() -> int:
    """Final report: every stage that ran, and the incident if one stopped the pipeline."""
    verdicts = [json.loads(f.read_text()) for f in sorted(REPORTS.glob("gate-*.json"))]
    order = list(STAGES)
    verdicts.sort(key=lambda x: order.index(x["stage"]))
    ran = {x["stage"] for x in verdicts}
    critical = [x for x in verdicts if x["level"] == CRIT]
    warnings = [i for x in verdicts for i in x["indicators"] if i["level"] == WARN]

    leaks, scanned = leaks_in(SECRET_SCOPES + ARTIFACT_SCOPES)
    rate = confidentiality_rate(len(leaks))
    lines = ["# PayFlex pipeline: quality report", "",
             f"**Confidentiality rate: {rate:.0f} %** ({len(leaks)} leak(s) in {len(scanned)} scanned "
             f"scope(s): {', '.join(scanned) or 'none'})", ""]
    if critical:
        stage = critical[0]
        lines += ["## 🔴 Incident: pipeline stopped (critical error)", "",
                  f"- **Stage**: {TITLES[stage['stage']]}",
                  "- **Effect**: every later stage was cancelled, **nothing was deployed**", ""]
        for i in stage["indicators"]:
            if i["level"] == CRIT:
                lines += [f"**Cause: {i['indicator']}** = {i['value']}: {i['message']}", ""]
                lines += [f"- `{d}`" for d in i["details"]] + [""]
        skipped = [TITLES[s] for s in order if s not in ran]
        if skipped:
            lines += ["**Not executed**: " + ", ".join(skipped), ""]
    else:
        lines += ["## 🟢 All critical criteria passed: deployment allowed (runs on main only)", ""]
    if warnings:
        lines += [f"## 🟠 Non-critical alerts ({len(warnings)})", ""]
        lines += [f"- **{i['indicator']}**: {i['message']}" for i in warnings] + [""]
    lines += ["## Indicators by stage", ""]
    for x in verdicts:
        lines += [f"### {ICON[x['level']]} {TITLES[x['stage']]}", "", table(x["indicators"]), ""]

    text = "\n".join(lines)
    (REPORTS / "quality-report.md").write_text(text, encoding="utf-8")
    summary(text)
    print(text)
    return 1 if critical else 0


if __name__ == "__main__":
    arg = sys.argv[1] if len(sys.argv) > 1 else ""
    if arg == "report":
        sys.exit(report())
    if arg not in STAGES:
        sys.exit(f"usage: gate.py [{'|'.join(STAGES)}|report]")
    sys.exit(run_stage(arg))
