#!/bin/sh
set -eu

WORKSPACE="${GITHUB_WORKSPACE:-/github/workspace}"
REPORT_PATH="${WORKSPACE}/amf-report.json"
QUALITY_GATE="${INPUT_QUALITY_GATE:-true}"
SEVERITY_THRESHOLD="$(printf '%s' "${INPUT_SEVERITY_THRESHOLD:-HIGH}" | tr '[:lower:]' '[:upper:]')"

if [ ! -d "$WORKSPACE" ]; then
  echo "::error::GITHUB_WORKSPACE is not available inside the action container"
  exit 1
fi

if [ -n "${INPUT_AMF_SERVER_URL:-}" ]; then
  echo "::notice::amf-server-url is set, but this action currently runs the embedded scanner locally."
fi

case "$SEVERITY_THRESHOLD" in
  CRITICAL)
    JQ_FILTER='select(.severity == "CRITICAL")'
    ;;
  HIGH)
    JQ_FILTER='select(.severity == "CRITICAL" or .severity == "HIGH")'
    ;;
  MEDIUM)
    JQ_FILTER='select(.severity == "CRITICAL" or .severity == "HIGH" or .severity == "MEDIUM")'
    ;;
  LOW)
    JQ_FILTER='select(.severity == "CRITICAL" or .severity == "HIGH" or .severity == "MEDIUM" or .severity == "LOW")'
    ;;
  *)
    echo "::error::Unsupported severity-threshold: ${SEVERITY_THRESHOLD}"
    exit 1
    ;;
esac

cd "$WORKSPACE"
rm -f "$REPORT_PATH"

# Forward any SARIF report(s) the caller produced in a prior step (e.g. semgrep) so the
# Security/Performance axes are measured. Missing files are skipped with a notice — Rigoryn
# itself also warns, and the scan continues.
SARIF_ARGS=""
for sarif in ${INPUT_SARIF_REPORT:-}; do
  if [ -f "$WORKSPACE/$sarif" ]; then
    SARIF_ARGS="$SARIF_ARGS --sarif-report=$sarif"
  elif [ -f "$sarif" ]; then
    SARIF_ARGS="$SARIF_ARGS --sarif-report=$sarif"
  else
    echo "::notice::sarif-report '$sarif' not found in workspace — Security/Performance stay at the built-in floor"
  fi
done

# Resolve the "new code" baseline. On a pull_request event GitHub sets
# GITHUB_BASE_REF to the target branch, which is exactly what new code means
# here, so the common case needs no configuration.
NEW_CODE_ARGS=""
NEW_CODE_BASE="${INPUT_NEW_CODE_BASE:-}"
if [ -z "$NEW_CODE_BASE" ] && [ -n "${GITHUB_BASE_REF:-}" ]; then
  NEW_CODE_BASE="origin/${GITHUB_BASE_REF}"
fi
if [ -n "$NEW_CODE_BASE" ]; then
  # The workspace is bind-mounted into this container, so its owner does not
  # match the container user and git would refuse to read it.
  git config --global --add safe.directory "$WORKSPACE" 2>/dev/null || true
  if git -C "$WORKSPACE" rev-parse --verify --quiet "${NEW_CODE_BASE}^{commit}" >/dev/null 2>&1; then
    NEW_CODE_ARGS="--new-code-base=${NEW_CODE_BASE}"
  else
    echo "::warning::baseline '${NEW_CODE_BASE}' is not reachable — checkout with 'fetch-depth: 0' to gate on changed code"
  fi
fi

# shellcheck disable=SC2086
java -jar /app/amf.jar "$WORKSPACE" --no-llm --no-graph $SARIF_ARGS $NEW_CODE_ARGS

if [ ! -f "$REPORT_PATH" ]; then
  echo "::error::AMF analysis did not produce amf-report.json"
  exit 1
fi

SCORE="$(jq '.healthScore.score' "$REPORT_PATH")"
GRADE="$(jq -r '.healthScore.grade' "$REPORT_PATH")"
VIOLATIONS="$(jq '.violations | length' "$REPORT_PATH")"
CRITICAL="$(jq '[.violations[] | select(.severity == "CRITICAL")] | length' "$REPORT_PATH")"
REPORTED="$(jq "[.violations[] | ${JQ_FILTER}] | length" "$REPORT_PATH")"

# -1 means "not measured": either no baseline was requested, or one was and the
# scan could not reach it. Never report an unavailable scope as zero findings.
NEW_CODE_AVAILABLE="$(jq -r '.newCode.available // false' "$REPORT_PATH")"
if [ "$NEW_CODE_AVAILABLE" = "true" ]; then
  NEW_CODE_CRITICAL="$(jq '.newCode.critical' "$REPORT_PATH")"
  NEW_CODE_FINDINGS="$(jq '.newCode.critical + .newCode.high + .newCode.medium + .newCode.low' "$REPORT_PATH")"
  NEW_CODE_FILES="$(jq '.newCode.changedAnalyzedFiles' "$REPORT_PATH")"
else
  NEW_CODE_CRITICAL=-1
  NEW_CODE_FINDINGS=-1
  NEW_CODE_FILES=-1
fi

{
  echo "score=$SCORE"
  echo "grade=$GRADE"
  echo "violations=$VIOLATIONS"
  echo "critical=$CRITICAL"
  echo "reported-violations=$REPORTED"
  echo "new-code-findings=$NEW_CODE_FINDINGS"
  echo "new-code-critical=$NEW_CODE_CRITICAL"
} >> "$GITHUB_OUTPUT"

jq -r "[.violations[] | ${JQ_FILTER}] | .[:20] | .[] | \"::warning title=Rigoryn \\(.ruleId) [\\(.severity)]::\\(.targetFqn): \\(.message)\"" "$REPORT_PATH"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Rigoryn Analysis"
    echo
    echo "| Metric | Value |"
    echo "| --- | --- |"
    echo "| Health score | ${GRADE} (${SCORE}/100) |"
    echo "| Violations | ${VIOLATIONS} |"
    echo "| Critical | ${CRITICAL} |"
    echo "| Reported at threshold ${SEVERITY_THRESHOLD} | ${REPORTED} |"
    if [ "$NEW_CODE_AVAILABLE" = "true" ]; then
      echo "| New code (vs $(jq -r '.newCode.baseRef' "$REPORT_PATH")) | ${NEW_CODE_FINDINGS} finding(s) in ${NEW_CODE_FILES} changed file(s) |"
      echo "| New code critical | ${NEW_CODE_CRITICAL} |"
    fi
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ "$QUALITY_GATE" != "true" ]; then
  exit 0
fi

if [ "${INPUT_NEW_CODE_ONLY:-false}" = "true" ] && [ "$NEW_CODE_AVAILABLE" = "true" ]; then
  if [ "$NEW_CODE_CRITICAL" -gt 0 ]; then
    echo "::error::Quality gate failed: ${NEW_CODE_CRITICAL} CRITICAL finding(s) in the code this change touches"
    exit 1
  fi
  echo "::notice::Quality gate passed on changed code (${CRITICAL} pre-existing CRITICAL violation(s) not counted)"
  exit 0
fi

if [ "${INPUT_NEW_CODE_ONLY:-false}" = "true" ]; then
  # Requested but unavailable: gating on the whole project is the safe fallback.
  # Relaxing a gate we could not scope would silently turn a red build green.
  echo "::warning::new-code-only was requested but the changed code could not be determined — gating on the whole project"
fi

if [ "$CRITICAL" -gt 0 ]; then
  echo "::error::Quality gate failed: ${CRITICAL} CRITICAL violations found"
  exit 1
fi
