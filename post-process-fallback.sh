#!/usr/bin/env bash
# Closes the run in Wopee when the agent did not: sends the post-process mutation with
# error: true, so the run settles and a sequential queue moves on (or stops, when the
# project's stopQueueOnFailure says so).
#
# Three callers:
#   - the "Post-process suites if agent did not run" step, after the agent step failed;
#   - run-tests.sh, after a test that was handed to this job failed the same way;
#   - the SIGINT/SIGTERM trap of run-tests.sh, with --cancelled. On a cancel or timeout the
#     runner skips the remaining composite steps, and SIGKILLs the step about 10 s after
#     its first signal, so the request gets one short try.
set -euo pipefail

CANCELLED=false
[ "${1:-}" = "--cancelled" ] && CANCELLED=true

# pw-agent writes this marker only after the server confirmed post-processing.
# If it exists, the suite is already finalized (the agent step may still have
# failed for other reasons) — a second error:true post-process would wrongly
# mark it failed/stopped.
if [ -f "${WOPEE_AGENT_WORK_DIR:-}/test-results/.wopee-postprocess-ok" ]; then
  echo "Post-process already confirmed by the agent; skipping fallback"
  exit 0
fi

if [ -z "${WOPEE_API_URL:-}" ] || [ -z "${WOPEE_API_KEY:-}" ]; then
  echo "WARNING: WOPEE_API_URL or WOPEE_API_KEY is missing; skipping fallback post-process"
  exit 0
fi

ERROR_FLAG=true
AGENT_REPORT_STATUS="FAILED"
AGENT_LOG_JSON="[]"
CODE_STEPS_TEXT=""

# The export step that fills WOPEE_AGENT_REPORT has not run yet when a cancel lands.
AGENT_REPORT="${WOPEE_AGENT_REPORT:-}"
REPORT_FILE="${WOPEE_AGENT_WORK_DIR:-}/test-results/report.md"
if [ -z "$AGENT_REPORT" ] && [ -f "$REPORT_FILE" ]; then
  AGENT_REPORT="$(cat "$REPORT_FILE")"
fi

# Why the run failed, when the agent recorded it before dying:
# pw-agent mirrors it to test-results/run-failure.json, and its pool fallback
# already sends it. Only the kinds the api's
# FailureKind enum knows; anything else, or no readable file, sends nothing.
RUN_FAILURE_FILE="${WOPEE_AGENT_WORK_DIR:-}/test-results/run-failure.json"
RUN_FAILURE_JSON="null"
if [ -f "$RUN_FAILURE_FILE" ]; then
  RUN_FAILURE_JSON="$(jq -c '
    if (.failureKind as $kind | ["URL_UNREACHABLE", "URL_INVALID", "LOGIN_FAILED"] | index([$kind])) != null then
      {failureKind}
      + (if (.failureDetail | type) == "string" and .failureDetail != ""
         then {failureDetail: .failureDetail[0:500]} else {} end)
    else null end
  ' "$RUN_FAILURE_FILE" 2>/dev/null || echo null)"
  [ -n "$RUN_FAILURE_JSON" ] || RUN_FAILURE_JSON="null"
fi

QUERY_ANALYSIS='mutation PostProcessAnalysisSuite($input: PostProcessAnalysisSuiteInput!) { postProcessAnalysisSuite(input: $input) { postProcessing errorMessage } }'
QUERY_AGENT='mutation PostProcessAgentSuite($input: PostProcessAgentSuiteInput!) { postProcessAgentSuite(input: $input) { postProcessing codeGeneration { status message } testCaseStepsGeneration { status message } errorMessage } }'

HAS_IDENTIFIER=false
IDENTIFIER=""
if [ -n "${WOPEE_USER_STORY_ID:-}" ] && [ -n "${WOPEE_TEST_CASE_ID:-}" ]; then
  IDENTIFIER="${WOPEE_USER_STORY_ID}:${WOPEE_TEST_CASE_ID}"
  HAS_IDENTIFIER=true
fi

if [ "$(jq -r '.action // empty' "$GITHUB_EVENT_PATH")" = "crawl" ] || [ "$HAS_IDENTIFIER" != "true" ]; then
  JSON_PAYLOAD="$(jq -n \
    --arg query "$QUERY_ANALYSIS" \
    --arg projectUuid "${WOPEE_PROJECT_UUID:-}" \
    --arg suiteUuid "${WOPEE_SUITE_UUID:-}" \
    --arg agentReport "$AGENT_REPORT" \
    --arg agentReportStatus "$AGENT_REPORT_STATUS" \
    --argjson error "$ERROR_FLAG" \
    '{
      query: $query,
      variables: {
        input: {
          error: $error,
          projectUuid: $projectUuid,
          suiteUuid: $suiteUuid,
          agentReport: $agentReport,
          agentReportStatus: $agentReportStatus
        }
      }
    }'
  )"
else
  # A test-case run that ended before its result reached Wopee has no verdict: INCOMPLETE,
  # not a failure of the product. The analysis branch above keeps FAILED —
  # postProcessAnalysisSuite gates on it. Mirrors pw-agent's pool fallback:
  # the report may carry a
  # verdict the agent wrote before it died, so its status lines are rewritten to match
  # BEFORE the note is appended — a report must not contradict its own status.
  if [ "${DISABLE_INCOMPLETE_VERDICT:-}" != "true" ]; then
    AGENT_REPORT_STATUS="INCOMPLETE"
    AGENT_REPORT="$(printf '%s\n' "$AGENT_REPORT" | sed -E \
      -e 's/Test Status:[[:space:]]*[^[:alpha:]]*(Passed|Failed|Incomplete)/Test Status: ⚠️ Incomplete/I' \
      -e 's/\*\*Verdict:[[:space:]]*(PASSED|FAILED|INCOMPLETE)\*\*/**Verdict: INCOMPLETE**/I')"
    AGENT_REPORT="${AGENT_REPORT}

### ⚠️ The run ended before its result reached Wopee

The agent process stopped — it crashed, was cancelled or ran out of time — before its
result was confirmed. The run is therefore recorded as INCOMPLETE: it establishes nothing
about the application under test, in either direction."
  fi

  # Names the run itself: two runs of a suite can share an identifier. Only with a job token,
  # because an api that sends none does not know this field and would refuse the whole request.
  EXECUTED_TEST_CASE_UUID=""
  [ -z "${WOPEE_JOB_TOKEN:-}" ] || EXECUTED_TEST_CASE_UUID="${WOPEE_EXECUTED_TEST_CASE_UUID:-}"

  JSON_PAYLOAD="$(jq -n \
    --arg query "$QUERY_AGENT" \
    --arg projectUuid "${WOPEE_PROJECT_UUID:-}" \
    --arg suiteUuid "${WOPEE_SUITE_UUID:-}" \
    --arg identifier "$IDENTIFIER" \
    --arg agentReport "$AGENT_REPORT" \
    --arg agentReportStatus "$AGENT_REPORT_STATUS" \
    --arg agentLog "$AGENT_LOG_JSON" \
    --arg codeSteps "$CODE_STEPS_TEXT" \
    --argjson error "$ERROR_FLAG" \
    --arg executedTestCaseUuid "$EXECUTED_TEST_CASE_UUID" \
    '{
      query: $query,
      variables: {
        input: ({
          error: $error,
          projectUuid: $projectUuid,
          suiteUuid: $suiteUuid,
          identifier: $identifier,
          agentReport: $agentReport,
          agentReportStatus: $agentReportStatus,
          agentLog: $agentLog,
          codeSteps: $codeSteps
        } + (if $executedTestCaseUuid == "" then {} else {executedTestCaseUuid: $executedTestCaseUuid} end))
      }
    }'
  )"
fi

if [ "$CANCELLED" = "true" ]; then
  # One try that ends before the SIGKILL. A timeout here does not undo the close:
  # the api finishes a request the client stopped waiting for.
  CURL_TIMING=(--max-time 4)
else
  CURL_TIMING=(--max-time 30 --retry 3 --retry-delay 2)
fi

post_fallback() {
  curl --fail-with-body --silent --show-error \
    --request POST "${CURL_TIMING[@]}" \
    --header "content-type: application/json" \
    --header "api_key: ${WOPEE_API_KEY}" \
    --header "x-api-key: ${WOPEE_API_KEY}" \
    --url "${WOPEE_API_URL}" \
    --data "$1"
}

if [ "$RUN_FAILURE_JSON" = "null" ]; then
  post_fallback "$JSON_PAYLOAD"
else
  echo "Sending the run's recorded failure reason: $(jq -r .failureKind <<< "$RUN_FAILURE_JSON")"
  PAYLOAD_WITH_FAILURE="$(jq -c --argjson failure "$RUN_FAILURE_JSON" '.variables.input += $failure' <<< "$JSON_PAYLOAD")"
  # An api that predates these fields rejects them, and with them the whole
  # fallback — the run would never settle. Resend without them, as pw-agent does.
  if RESPONSE="$(post_fallback "$PAYLOAD_WITH_FAILURE")" && ! grep -q 'failureKind' <<< "$RESPONSE"; then
    echo "$RESPONSE"
  elif grep -q 'failureKind' <<< "${RESPONSE:-}"; then
    echo "API does not accept failureKind yet — resending the fallback without it"
    post_fallback "$JSON_PAYLOAD"
  else
    echo "${RESPONSE:-}"
    exit 1
  fi
fi
