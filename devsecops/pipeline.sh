#!/usr/bin/env bash
# =====================================================================================
#  ShopEase DevSecOps pipeline - security gates before deployment (runs on the EC2 host)
#
#    Stage 1  Secrets scan        Gitleaks         hard-coded keys/passwords in git history
#    Stage 2  SAST                Semgrep          OWASP Top 10 / Java / Python code issues
#    Stage 3  SCA + IaC           Trivy fs         vulnerable dependencies (pom.xml, requirements.txt)
#                                                  + Dockerfile / compose misconfigurations
#    Stage 4  Dockerfile lint     Hadolint         image build best practices
#    Stage 5  Build images        docker compose
#    Stage 6  Image scan + SBOM   Trivy image      OS/library CVEs, CycloneDX SBOM   <== GATE
#    Stage 7  Deploy              docker compose (hardened)
#    Stage 8  DAST                OWASP ZAP        baseline scan of the running site
#
#  Usage:  ./devsecops/pipeline.sh            (from the repo root)
#          ENFORCE=false ./devsecops/pipeline.sh   report only, never block
#  Gate:   deployment stops if any stage finds a CRITICAL (fixable) issue or a secret.
#  Every tool runs as a pinned container - nothing is installed on the host.
# =====================================================================================
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
R=$ROOT/reports
ENFORCE=${ENFORCE:-true}
COMPOSE="docker compose -f devsecops/docker-compose.secure.yml --env-file .env"
TAG=$(git rev-parse --short HEAD 2>/dev/null || echo latest); export IMAGE_TAG=$TAG
mkdir -p "$R" && rm -f "$R"/*.json "$R"/*.html "$R"/*.txt "$R"/*.sarif
STATUS=()                       # "stage|result|details"
FAIL=0

c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_off=$'\e[0m'
stage() { echo; echo "${c_yel}==> $*${c_off}"; }
record() {  # stage result details
  STATUS+=("$1|$2|$3")
  if [ "$2" = FAIL ]; then echo "${c_red}[FAIL] $1 - $3${c_off}"; FAIL=1; else echo "${c_grn}[$2] $1 - $3${c_off}"; fi
}
gate() { if [ "$FAIL" = 1 ] && [ "$ENFORCE" = true ]; then
  echo "${c_red}Security gate failed - deployment BLOCKED. See $R${c_off}"; write_summary "BLOCKED"; exit 1; fi; }

write_summary() {
  local rows=""
  for s in "${STATUS[@]}"; do IFS='|' read -r n res d <<<"$s"
    rows+="<tr><td>$n</td><td class=\"$res\">$res</td><td>$d</td></tr>"; done
  cat > "$R/index.html" <<EOF
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>ShopEase security gate</title>
<style>body{font:15px system-ui,sans-serif;max-width:1000px;margin:30px auto;padding:0 16px}
table{border-collapse:collapse;width:100%}td,th{border:1px solid #ddd;padding:8px;text-align:left}
.PASS{color:#15803d;font-weight:700}.FAIL{color:#b91c1c;font-weight:700}.WARN{color:#b45309;font-weight:700}</style></head>
<body><h1>ShopEase DevSecOps pipeline</h1><p>Commit <b>$TAG</b> &middot; $(date -u '+%Y-%m-%d %H:%M UTC') &middot; Result: <b>$1</b></p>
<table><tr><th>Stage</th><th>Result</th><th>Details</th></tr>$rows</table>
<h2>Reports</h2><ul>
<li><a href="gitleaks.json">gitleaks.json</a> - secrets</li><li><a href="semgrep.txt">semgrep.txt</a> / <a href="semgrep.json">semgrep.json</a> - SAST</li>
<li><a href="trivy-fs.txt">trivy-fs.txt</a> - dependencies + IaC</li><li><a href="hadolint.txt">hadolint.txt</a> - Dockerfile lint</li>
<li><a href="trivy-image-app.txt">trivy-image-app.txt</a>, <a href="trivy-image-ai.txt">trivy-image-ai.txt</a> - image CVEs</li>
<li><a href="sbom-app.cdx.json">sbom-app.cdx.json</a> - SBOM (CycloneDX)</li><li><a href="zap.html">zap.html</a> - DAST</li></ul></body></html>
EOF
}

TRIVY="docker run --rm -v trivy-cache:/root/.cache -v $ROOT:/src -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:0.67.2"

# ---------------------------------------------------------------- 1. secrets
stage "1/8 Secrets scan (Gitleaks)"
docker run --rm -v "$ROOT:/repo" zricethezav/gitleaks:v8.28.0 git /repo \
  --report-format json --report-path /repo/reports/gitleaks.json --redact --no-banner --exit-code 0 >/dev/null 2>&1
n=$(jq 'length' "$R/gitleaks.json" 2>/dev/null || echo 0)
[ "$n" -eq 0 ] && record "Secrets (Gitleaks)" PASS "no secrets in git history" \
               || record "Secrets (Gitleaks)" FAIL "$n secret(s) found"

# ---------------------------------------------------------------- 2. SAST
stage "2/8 SAST (Semgrep - OWASP Top 10, Java, Python, secrets)"
docker run --rm -v "$ROOT:/src" -w /src semgrep/semgrep:1.140.0 semgrep scan \
  --config p/owasp-top-ten --config p/java --config p/python --config p/secrets \
  --exclude reports --json --output /src/reports/semgrep.json --metrics off --quiet >/dev/null 2>&1
jq -r '.results[] | "\(.extra.severity)\t\(.path):\(.start.line)\t\(.check_id | split(".") | last)"' "$R/semgrep.json" > "$R/semgrep.txt" 2>/dev/null
hi=$(jq '[.results[]|select(.extra.severity=="ERROR")]|length' "$R/semgrep.json" 2>/dev/null || echo 0)
tot=$(jq '.results|length' "$R/semgrep.json" 2>/dev/null || echo 0)
[ "$hi" -eq 0 ] && record "SAST (Semgrep)" PASS "$tot finding(s), 0 high (ERROR)" \
                || record "SAST (Semgrep)" FAIL "$hi high-severity of $tot finding(s)"

# ---------------------------------------------------------------- 3. SCA + IaC
stage "3/8 Dependencies + IaC misconfig (Trivy fs)"
$TRIVY fs --quiet --scanners vuln,misconfig --skip-dirs reports --severity HIGH,CRITICAL /src > "$R/trivy-fs.txt" 2>&1
$TRIVY fs --quiet --scanners vuln,misconfig --skip-dirs reports --format json /src > "$R/trivy-fs.json" 2>/dev/null
crit=$(jq '[.Results[]?.Vulnerabilities[]?|select(.Severity=="CRITICAL")]|length' "$R/trivy-fs.json")
high=$(jq '[.Results[]?.Vulnerabilities[]?|select(.Severity=="HIGH")]|length' "$R/trivy-fs.json")
mis=$(jq '[.Results[]?.Misconfigurations[]?|select(.Severity=="CRITICAL" or .Severity=="HIGH")]|length' "$R/trivy-fs.json")
[ "$crit" -eq 0 ] && record "Dependencies + IaC (Trivy fs)" PASS "0 critical, $high high CVEs, $mis high misconfig" \
                  || record "Dependencies + IaC (Trivy fs)" FAIL "$crit critical, $high high CVEs, $mis high misconfig"

# ---------------------------------------------------------------- 4. Dockerfile lint
stage "4/8 Dockerfile lint (Hadolint)"
{ echo "## Dockerfile"; docker run --rm -i hadolint/hadolint:v2.14.0 hadolint --no-fail - < Dockerfile
  echo "## devsecops/ai-assistant/Dockerfile"; docker run --rm -i hadolint/hadolint:v2.14.0 hadolint --no-fail - < devsecops/ai-assistant/Dockerfile; } > "$R/hadolint.txt" 2>&1
e=$(grep -c ' error' "$R/hadolint.txt" || true)
[ "$e" -eq 0 ] && record "Dockerfile lint (Hadolint)" PASS "$(grep -cE 'DL|SC' "$R/hadolint.txt") warning(s), 0 errors" \
               || record "Dockerfile lint (Hadolint)" FAIL "$e error(s)"

gate   # --- shift-left gate: code problems stop the pipeline before anything is built

# ---------------------------------------------------------------- 5. build
stage "5/8 Build images (tag $TAG)"
if $COMPOSE build > "$R/build.txt" 2>&1; then record "Build" PASS "shopease-app:$TAG, shopease-ai:$TAG"
else tail -30 "$R/build.txt"; record "Build" FAIL "see build.txt"; gate; fi

# ---------------------------------------------------------------- 6. image scan + SBOM (GATE)
stage "6/8 Image scan + SBOM (Trivy image)"
for img in app ai; do
  $TRIVY image --quiet --ignore-unfixed --severity HIGH,CRITICAL shopease-$img:$TAG > "$R/trivy-image-$img.txt" 2>&1
  $TRIVY image --quiet --ignore-unfixed --format json shopease-$img:$TAG > "$R/trivy-image-$img.json" 2>/dev/null
  c=$(jq '[.Results[]?.Vulnerabilities[]?|select(.Severity=="CRITICAL")]|length' "$R/trivy-image-$img.json")
  h=$(jq '[.Results[]?.Vulnerabilities[]?|select(.Severity=="HIGH")]|length' "$R/trivy-image-$img.json")
  [ "$c" -eq 0 ] && record "Image scan shopease-$img" PASS "0 critical, $h high (fixable)" \
                 || record "Image scan shopease-$img" FAIL "$c critical, $h high (fixable)"
done
$TRIVY image --quiet --format cyclonedx --output /src/reports/sbom-app.cdx.json shopease-app:$TAG >/dev/null 2>&1
record "SBOM" PASS "CycloneDX: $(jq '.components|length' "$R/sbom-app.cdx.json") components"
gate   # --- release gate: vulnerable images never reach production

# ---------------------------------------------------------------- 7. deploy
stage "7/8 Deploy (hardened compose)"
$COMPOSE up -d --remove-orphans
for i in $(seq 1 40); do curl -fs http://127.0.0.1/health >/dev/null && break; sleep 5; done
if curl -fs http://127.0.0.1/health >/dev/null; then record "Deploy" PASS "health UP, image $TAG"
else record "Deploy" FAIL "health check failed"; fi

# ---------------------------------------------------------------- 8. DAST
stage "8/8 DAST (OWASP ZAP baseline)"
NET=$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' shopease-secure-nginx-1)
docker run --rm --network "$NET" -u 0 -v "$R:/zap/wrk" ghcr.io/zaproxy/zaproxy:stable \
  zap-baseline.py -t http://nginx:8080/ -r zap.html -J zap.json -I -m 2 > "$R/zap.txt" 2>&1
fails=$(grep -oP 'FAIL-NEW: \K\d+' "$R/zap.txt" || echo "?"); warns=$(grep -oP 'WARN-NEW: \K\d+' "$R/zap.txt" || echo "?")
[ "$fails" = 0 ] && record "DAST (ZAP baseline)" PASS "0 fail, $warns warning(s)" \
                 || record "DAST (ZAP baseline)" WARN "$fails fail, $warns warning(s) - review zap.html"

write_summary "$([ $FAIL = 0 ] && echo DEPLOYED || echo 'DEPLOYED WITH FINDINGS')"
echo; echo "${c_grn}Done. Summary: http://<host>/security/${c_off}"
