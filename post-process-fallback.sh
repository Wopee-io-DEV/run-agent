#!/usr/bin/env bash
# Closes the run in Wopee when the agent did not: sends the post-process mutation with
# error: true, so the run settles and a sequential queue moves on (or stops, when the
# project's stopQueueOnFailure says so).
#
# Three callers:
#   - the "Post-process suites if agent did not run" step, after the agent step failed;
#   - run-tests.sh, after a test that was handed to this job failed the same way;
#   - the SIGINT/SIGTERM trap of run-tests.sh, with --cancelled. On a cancel or timeout the
#     step above may not run, and the runner SIGKILLs the agent step about 10 s after its
#     first signal, so all its requests together get a short budget (see CANCEL_DEADLINE).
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
  MUTATION=postProcessAnalysisSuite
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
  MUTATION=postProcessAgentSuite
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

  # Names the run and the GitHub attempt it closes (backlog#5394). Two runs of a suite can share
  # an identifier, and the api keeps a verdict this attempt already stored but closes a re-run's
  # (backlog#5385). An api that does not know a field yet refuses it: see the resend below.
  EXECUTED_TEST_CASE_UUID="${WOPEE_EXECUTED_TEST_CASE_UUID:-}"
  RUN_FIELDS_JSON="$(jq -n --arg runId "${GITHUB_RUN_ID:-}" --arg attempt "${GITHUB_RUN_ATTEMPT:-}" '
    (if $runId == "" then {} else {githubRunId: $runId} end)
    + (if ($attempt | test("^[1-9][0-9]*$")) then {githubRunAttempt: ($attempt | tonumber)} else {} end)')"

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
    --argjson runFields "$RUN_FIELDS_JSON" \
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
        } + (if $executedTestCaseUuid == "" then {} else {executedTestCaseUuid: $executedTestCaseUuid} end)
          + $runFields)
      }
    }'
  )"
fi

# On a cancel, every request together gets under 5 s (SECONDS counts whole seconds, so 4 here),
# which ends before the runner's SIGKILL (7.5 s after its SIGINT, then 2.5 s after its SIGTERM)
# with time left for run-tests.sh to put the results back. A timeout does not undo the close: the
# api finishes a request the client stopped waiting for.
CANCEL_DEADLINE=$((SECONDS + 4))

post_fallback() {
  local timing=(--max-time 30 --retry 3 --retry-delay 2)
  if [ "$CANCELLED" = "true" ]; then
    local left=$((CANCEL_DEADLINE - SECONDS))
    if [ "$left" -lt 1 ]; then
      echo "No time left before the runner stops the job; the run reconciler will close the run" >&2
      return 1
    fi
    timing=(--max-time "$left")
  fi
  # The answer goes to a file: curl writes every retried attempt's body to stdout, so a gateway's
  # HTML 502 before a successful retry would make the answer unreadable; the file holds only the
  # last attempt's.
  local body code=0
  body="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/wopee-close.XXXXXX")"
  curl --fail-with-body --silent --show-error \
    --request POST "${timing[@]}" \
    --header "content-type: application/json" \
    --header "api_key: ${WOPEE_API_KEY}" \
    --header "x-api-key: ${WOPEE_API_KEY}" \
    --url "${WOPEE_API_URL}" \
    --output "$body" \
    --data "$1" || code=$?
  cat "$body"
  rm -f "$body"
  return "$code"
}

PAYLOAD="$JSON_PAYLOAD"
if [ "$RUN_FAILURE_JSON" != "null" ]; then
  echo "Sending the run's recorded failure reason: $(jq -r .failureKind <<< "$RUN_FAILURE_JSON")"
  PAYLOAD="$(jq -c --argjson failure "$RUN_FAILURE_JSON" '.variables.input += $failure' <<< "$PAYLOAD")"
fi

# An api that predates a field refuses it, and with it the whole fallback: the run would never
# settle. Resend without each field it names as unknown, as pw-agent does. Only the fields this
# script may leave out; any other refusal fails the step. So does an answer that is not a
# successful close, which comes with HTTP 200: GraphQL errors, no result, or an api that caught an
# error. postProcessAgentSuite closes with postProcessing true. postProcessAnalysisSuite answers
# postProcessing false and no errorMessage for a failed crawl it closed, so there only an
# errorMessage counts as a failure. A failure here means the api did not confirm the close, not
# that the run is still open: the api also answers an error after it closed the run.
# An api older than 5.154 also refuses the INCOMPLETE status itself: there, set
# DISABLE_INCOMPLETE_VERDICT=true.
OPTIONAL_FIELDS=" failureKind failureDetail executedTestCaseUuid githubRunId githubRunAttempt "
while :; do
  if RESPONSE="$(post_fallback "$PAYLOAD")"; then SENT=true; else SENT=false; fi
  UNKNOWN=""
  # graphql-js names each field it refuses, one error per field, either as unknown:
  #   Field "githubRunAttempt" is not defined by type "PostProcessAgentSuiteInput".
  # or for a value it does not know (a failure kind newer than the api):
  #   Variable "$input" got invalid value "NEW_KIND" at "input.failureKind"; Value ... does not exist ...
  # `|| true`: no match is no error, also where errexit reaches command substitutions.
  for FIELD in $( { grep -oE 'Field \\?"[A-Za-z]+\\?" is not defined by type' <<< "${RESPONSE:-}" \
                     | sed -E 's/^Field \\?"([A-Za-z]+).*/\1/' || true
                   grep -oE 'at \\?"input\.[A-Za-z]+\\?"' <<< "${RESPONSE:-}" \
                     | sed -E 's/^at \\?"input\.([A-Za-z]+).*/\1/' || true; } | sort -u); do
    case "$OPTIONAL_FIELDS" in *" $FIELD "*) ;; *) continue ;; esac
    if jq -e --arg f "$FIELD" '.variables.input | has($f)' <<< "$PAYLOAD" > /dev/null; then
      UNKNOWN="$UNKNOWN $FIELD"
    fi
  done
  # failureDetail goes with failureKind: an api that does not know one does not know the other.
  case "$UNKNOWN" in
    *" failureDetail"*) ;;
    *" failureKind"*)
      if jq -e '.variables.input | has("failureDetail")' <<< "$PAYLOAD" > /dev/null; then
        UNKNOWN="$UNKNOWN failureDetail"
      fi ;;
  esac
  if [ -z "$UNKNOWN" ]; then
    echo "${RESPONSE:-}"
    if [ "$SENT" = "true" ] && jq -e --arg m "$MUTATION" '
        ((.errors // []) | length) == 0
        and (.data[$m] | type) == "object"
        and (.data[$m].postProcessing == true
             or ($m == "postProcessAnalysisSuite" and .data[$m].errorMessage == null))' \
      <<< "${RESPONSE:-}" > /dev/null 2>&1; then
      exit 0
    fi
    exit 1
  fi
  for FIELD in $UNKNOWN; do
    # failureDetail goes with failureKind, whose field or value the api refused: one message.
    case "$FIELD$UNKNOWN " in
      "failureDetail"*" failureKind "*) ;;
      "failureKind"*" failureDetail "*) echo "API does not accept failureKind yet; resending the fallback without it and its detail" ;;
      *) echo "API does not accept $FIELD yet; resending the fallback without it" ;;
    esac
    PAYLOAD="$(jq -c --arg f "$FIELD" 'del(.variables.input[$f])' <<< "$PAYLOAD")"
  done
done
