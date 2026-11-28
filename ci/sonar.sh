#!/usr/bin/env bash
# Ephemeral SonarQube Community: configure the PayFlex quality gate, scan, export results.
# Usage: ci/sonar.sh <sonar-url> <reports-dir>     (run from the repository root)
set -euo pipefail
SONAR=${1:-http://localhost:9000}
OUT=${2:-reports}
AUTH=admin:admin            # throwaway instance, destroyed with the CI runner
mkdir -p "$OUT"

api() { curl -sf -u "$AUTH" "$@"; }

echo "waiting for SonarQube..."
for _ in $(seq 100); do
  [ "$(curl -s "$SONAR/api/system/status" | jq -r .status 2>/dev/null)" = UP ] && break
  sleep 3
done

# ── quality gate: the CRITICAL thresholds of the TP (warnings are handled by ci/gate.py)
api -X POST "$SONAR/api/qualitygates/create" -d name=PayFlex >/dev/null || true   # idempotent on reruns
# a new gate comes with SonarQube's default conditions: start from an empty gate
for id in $(api "$SONAR/api/qualitygates/show?name=PayFlex" | jq -r '.conditions[].id'); do
  api -X POST "$SONAR/api/qualitygates/delete_condition" -d id="$id" >/dev/null
done
cond() { api -X POST "$SONAR/api/qualitygates/create_condition" \
           -d gateName=PayFlex -d metric="$1" -d op="$2" -d error="$3" >/dev/null; }
cond coverage                             LT 70   # coverage below 70 %
cond software_quality_blocker_issues      GT 0    # any blocker issue
cond software_quality_reliability_rating  GT 3    # reliability D or E: high/blocker bug (null access...)
api -X POST "$SONAR/api/qualitygates/set_as_default" -d name=PayFlex >/dev/null
echo "quality gate PayFlex:"
api "$SONAR/api/qualitygates/show?name=PayFlex" | jq -r '.conditions[] | "  \(.metric) \(.op) \(.error)"'

TOKEN=$(api -X POST "$SONAR/api/user_tokens/generate" -d name="ci-$RANDOM" | jq -r .token)

# ── analysis (the scanner waits for the server to compute the gate)
# same uid as the checkout, so the scanner can read Git (blame, changed files)
docker run --rm --network host --user "$(id -u):$(id -g)" -e SONAR_USER_HOME=/usr/src/.sonar \
  -v "$PWD":/usr/src -e SONAR_HOST_URL="$SONAR" -e SONAR_TOKEN="$TOKEN" \
  sonarsource/sonar-scanner-cli:12.4.0.4321_8.4.0 -Dsonar.qualitygate.wait=true -Dsonar.working.directory=.scannerwork || true

# ── export what the gate script needs
api "$SONAR/api/qualitygates/project_status?projectKey=payflex" > "$OUT/sonar-gate.json"
api "$SONAR/api/measures/component?component=payflex&metricKeys=coverage,bugs,code_smells,vulnerabilities,ncloc,software_quality_blocker_issues,software_quality_high_issues,software_quality_reliability_rating,software_quality_maintainability_issues,sqale_index" \
  > "$OUT/sonar-measures.json"
api "$SONAR/api/issues/search?components=payflex&ps=500&resolved=false" > "$OUT/sonar-issues.json"
echo "gate: $(jq -r .projectStatus.status "$OUT/sonar-gate.json")"
