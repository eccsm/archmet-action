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

java -jar /app/amf.jar "$WORKSPACE" --no-llm --no-graph

if [ ! -f "$REPORT_PATH" ]; then
  echo "::error::AMF analysis did not produce amf-report.json"
  exit 1
fi

SCORE="$(jq '.healthScore.score' "$REPORT_PATH")"
GRADE="$(jq -r '.healthScore.grade' "$REPORT_PATH")"
VIOLATIONS="$(jq '.violations | length' "$REPORT_PATH")"
CRITICAL="$(jq '[.violations[] | select(.severity == "CRITICAL")] | length' "$REPORT_PATH")"
REPORTED="$(jq "[.violations[] | ${JQ_FILTER}] | length" "$REPORT_PATH")"

{
  echo "score=$SCORE"
  echo "grade=$GRADE"
  echo "violations=$VIOLATIONS"
  echo "critical=$CRITICAL"
  echo "reported-violations=$REPORTED"
} >> "$GITHUB_OUTPUT"

jq -r "[.violations[] | ${JQ_FILTER}] | .[:20] | .[] | \"::warning title=Archmet \\(.ruleId) [\\(.severity)]::\\(.targetFqn): \\(.message)\"" "$REPORT_PATH"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Archmet Analysis"
    echo
    echo "| Metric | Value |"
    echo "| --- | --- |"
    echo "| Health score | ${GRADE} (${SCORE}/100) |"
    echo "| Violations | ${VIOLATIONS} |"
    echo "| Critical | ${CRITICAL} |"
    echo "| Reported at threshold ${SEVERITY_THRESHOLD} | ${REPORTED} |"
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ "$QUALITY_GATE" = "true" ] && [ "$CRITICAL" -gt 0 ]; then
  echo "::error::Quality gate failed: ${CRITICAL} CRITICAL violations found"
  exit 1
fi
