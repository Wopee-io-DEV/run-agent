#!/usr/bin/env bash
# Tests of test-env.sh, run-tests.sh and post-process-fallback.sh, with a stand-in for the agent and
# for curl. Run: bash tests/run-tests.test.sh
set -uo pipefail

ACTION_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(mktemp -d)"
FAILED=0

# ---- stand-ins -------------------------------------------------------------------------------

mkdir -p "$ROOT/bin"
# jq for Windows ends lines with CRLF unless told otherwise.
if [ "$(jq -n 1 | od -An -c | tr -d ' \n')" != '1\n' ]; then
  printf '#!/usr/bin/env bash\nexec "%s" -b "$@"\n' "$(command -v jq)" > "$ROOT/bin/jq"
fi

# The agent: behaves as $SCENARIO/<uuid>.sh says, after recording its environment.
cat > "$ROOT/bin/wopee_agent" <<'AGENT'
#!/usr/bin/env bash
uuid="$WOPEE_EXECUTED_TEST_CASE_UUID"
env -0 | sort -z | tr '\0' '\n' > "$SCENARIO/$uuid.env"
results="$WOPEE_AGENT_WORK_DIR/test-results"
mkdir -p "$results/Agent-flow" "$WOPEE_AGENT_WORK_DIR/playwright-report"
ls -A "$results" > "$SCENARIO/$uuid.found"
echo "agent performs $uuid"
echo "report of $uuid" > "$results/report.md"
echo "trace of $uuid" > "$results/Agent-flow/trace.zip"
confirm() { touch "$results/.wopee-postprocess-ok"; }
next() { cp "$SCENARIO/$1.json" "$WOPEE_NEXT_RUN_FILE"; confirm; }
. "$SCENARIO/$uuid.sh"
AGENT

# curl: one folder per request, with its arguments and the file or data it sent.
cat > "$ROOT/bin/curl" <<'CURL'
#!/usr/bin/env bash
dir="$(mktemp -d "$SCENARIO/requests/XXXXXX")"
out=""
printf '%s\n' "$@" > "$dir/args"
if [ -f "$SCENARIO/uploads-wait" ] && grep -q -e --upload-file "$dir/args"; then touch "$SCENARIO/uploading"; sleep 3; fi
while [ $# -gt 0 ]; do
  case "$1" in
    --upload-file) cp "$2" "$dir/body"; shift ;;
    --data) printf '%s' "$2" > "$dir/body"; shift ;;
    --output) out="$2"; shift ;;
  esac
  shift
done
# Answers go where curl would put them: the --output file, or stdout.
[ -z "$out" ] || exec > "$out"
# A gateway's 502 before a successful retry: curl writes both bodies to stdout, only the last to a
# --output file (it starts the file again for each attempt).
if [ -f "$SCENARIO/api-502-once" ] && [ -f "$dir/body" ] && jq -e '.query' "$dir/body" > /dev/null 2>&1; then
  rm "$SCENARIO/api-502-once"
  [ -n "$out" ] || printf '<html><body>502 Bad Gateway</body></html>'
fi
# The api, for a GraphQL request: answers after $SCENARIO/api-delay seconds, or times out as curl
# does when --max-time is shorter.
if [ -f "$dir/body" ] && jq -e '.query' "$dir/body" > /dev/null 2>&1 && [ -f "$SCENARIO/api-delay" ]; then
  delay="$(cat "$SCENARIO/api-delay")"
  max="$(grep -A1 -e '^--max-time$' "$dir/args" | tail -n1)"
  if [ -n "$max" ] && [ "$max" -lt "$delay" ]; then sleep "$max"; touch "$dir/refused"; exit 28; fi
  sleep "$delay"
fi
# An older api: refuses the input fields listed in $SCENARIO/api-refuses, the way graphql-js does.
if [ -f "$SCENARIO/api-refuses" ] && [ -f "$dir/body" ]; then
  refused=""
  for field in $(cat "$SCENARIO/api-refuses"); do
    if jq -e --arg f "$field" '.variables.input | has($f)' "$dir/body" > /dev/null 2>&1; then
      refused="$refused$(jq -nc --arg f "$field" \
        '{message: "Variable \"$input\" got invalid value; Field \"\($f)\" is not defined by type \"PostProcessAgentSuiteInput\"."}'),"
    fi
  done
  if [ -n "$refused" ]; then touch "$dir/refused"; echo "{\"errors\":[${refused%,}]}"; exit 22; fi
fi
# An api that answers every request with the refusal in $SCENARIO/api-refuses-always.
if [ -f "$SCENARIO/api-refuses-always" ] && [ -f "$dir/body" ] && jq -e '.query' "$dir/body" > /dev/null 2>&1; then
  touch "$dir/refused"; cat "$SCENARIO/api-refuses-always"; exit 22
fi
# An api that does not know the failure kind sent: refuses its value.
if [ -f "$SCENARIO/api-refuses-kind" ] && [ -f "$dir/body" ] \
  && jq -e '.variables.input | has("failureKind")' "$dir/body" > /dev/null 2>&1; then
  touch "$dir/refused"; cat "$SCENARIO/api-refuses-kind"; exit 22
fi
if [ -f "$SCENARIO/curl-fails" ]; then touch "$dir/refused"; exit 22; fi
# A close: the api's answer, a success unless $SCENARIO/api-answers says otherwise (with HTTP 200).
if [ -f "$dir/body" ] && jq -e '.query' "$dir/body" > /dev/null 2>&1; then
  if [ -f "$SCENARIO/api-answers" ]; then touch "$dir/refused"; cat "$SCENARIO/api-answers"
  # As the api answers a failed crawl it closed.
  elif jq -e '.query | test("PostProcessAnalysisSuite")' "$dir/body" > /dev/null; then
    echo '{"data":{"postProcessAnalysisSuite":{"postProcessing":false,"errorMessage":null}}}'
  else echo '{"data":{"postProcessAgentSuite":{"postProcessing":true}}}'; fi
fi
true
CURL
chmod +x "$ROOT/bin"/*
export PATH="$ROOT/bin:$PATH"

# ---- helpers ---------------------------------------------------------------------------------

check() {
  local what="$1"; shift
  if "$@"; then echo "  ok    $what"; else echo "  FAIL  $what"; FAILED=1; fi
}
not() { ! "$@"; }
has() { grep -qF -- "$2" "$1"; }
is() { [ "$1" = "$2" ] || { echo "        got: $1"; false; }; }
env_of() { sed -n "s/^$2=//p" "$SCENARIO/$1.env"; }
# The body of the request to route $1 for run $2.
sent() {
  local dir
  for dir in "$SCENARIO"/requests/*/; do
    if grep -q "$1\$" "$dir/args" && grep -q "x-executed-test-case-uuid: $2\$" "$dir/args"; then
      echo "$dir/body"; return
    fi
  done
  echo /dev/null
}
# The inputs of the close requests the api accepted, one per line.
accepted() {
  local dir
  for dir in "$SCENARIO"/requests/*/; do
    [ -f "$dir/body" ] && [ ! -f "$dir/refused" ] && jq -c 'select(.query != null) | .variables.input' "$dir/body" 2>/dev/null
  done
}
# The inputs of every request that tried to close a run, one per line.
closes() {
  local body
  for body in "$SCENARIO"/requests/*/body; do
    jq -c 'select(.query != null) | .variables.input' "$body" 2>/dev/null
  done
}

payload() {
  local uuid="$1" extra="${2:-}"
  [ -n "$extra" ] || extra='{}'
  jq -n --arg uuid "$uuid" --argjson extra "$extra" '{
    runName: "run", analysisSuiteUuid: "analysis", suite: {uuid: "suite", name: "Suite"},
    testCase: {userStoryId: "US-\($uuid)", testCaseId: "TC-\($uuid)"},
    env: ({WOPEE_API_URL: "https://api.test/graphql", WOPEE_PROJECT_UUID: "project",
           AGENT_MODE: "headless", WOPEE_EXECUTED_TEST_CASE_UUID: $uuid} + $extra)
  }'
}

scenario() {
  echo "$1"
  SCENARIO="$(mktemp -d "$ROOT/scenario-XXXXXX")"
  mkdir -p "$SCENARIO/requests" "$SCENARIO/repo/.github/workflows" "$SCENARIO/tmp" "$SCENARIO/agent"
  export SCENARIO
}

# The steps of action.yml that matter here, for the payload in $SCENARIO/first.json. The job runs in
# the background as a process of its own; its output goes to $SCENARIO/output.
start_job() {
  jq '{action: "agent", client_payload: .}' "$SCENARIO/first.json" > "$SCENARIO/event.json"
  : > "$SCENARIO/github-env"
  (
    cd "$SCENARIO/repo" || exit 1
    export GITHUB_ACTION_PATH="$ACTION_DIR" GITHUB_EVENT_PATH="$SCENARIO/event.json" \
      GITHUB_ENV="$SCENARIO/github-env" RUNNER_TEMP="$SCENARIO/tmp" \
      WOPEE_AGENT_WORK_DIR="$SCENARIO/agent" WOPEE_API_KEY=repo-api-key \
      GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=2
    for step in "save_env_before_payload; load_payload_env" load_workflow_env load_test_ids; do
      bash -e -o pipefail -c ". \"\$GITHUB_ACTION_PATH/test-env.sh\"; _export_env_file \"\$GITHUB_ENV\"; $step" || exit 99
    done
    . "$ACTION_DIR/test-env.sh"
    _export_env_file "$GITHUB_ENV"
    export -p > "$SCENARIO/step-env"
    exec bash "$ACTION_DIR/run-tests.sh"
  ) > "$SCENARIO/output" 2>&1 &
  JOB=$!
}
# The job's end, with the step that closes a run that was not reported. GitHub runs it after a
# cancel too, and it has the environment of the job's first test.
end_job() {
  wait "$JOB"; CODE=$?
  [ "$CODE" -eq 0 ] || (
    . "$SCENARIO/step-env"
    cd "$SCENARIO/repo" && bash "$ACTION_DIR/post-process-fallback.sh"
  ) >> "$SCENARIO/output" 2>&1
}
run_job() { start_job; end_job; }
# end_job keeps the job's code, not the fallback's: run the fallback again for its own.
fallback_code() { (. "$SCENARIO/step-env"; cd "$SCENARIO/repo" && bash "$ACTION_DIR/post-process-fallback.sh" "$@" > "$SCENARIO/fallback-output" 2>&1); echo $?; }
# The same for a crawl: the fallback takes the analysis branch.
crawl_fallback_code() { (. "$SCENARIO/step-env"; jq '.action = "crawl"' "$GITHUB_EVENT_PATH" > "$SCENARIO/crawl-event.json"
  export GITHUB_EVENT_PATH="$SCENARIO/crawl-event.json"; cd "$SCENARIO/repo" && bash "$ACTION_DIR/post-process-fallback.sh" > "$SCENARIO/fallback-output" 2>&1); echo $?; }

cancel_job() { kill -TERM "$JOB"; end_job; }
traces() { find "$SCENARIO/agent/test-results" -name trace.zip -exec cat {} +; }
wait_for() { for _ in $(seq 100); do [ -e "$1" ] && return; sleep 0.1; done; return 1; }

JOB_ENV='{"WOPEE_JOB_TOKEN": "job-token", "WOPEE_JOB_MAX_TESTS": "3", "WOPEE_EXECUTION_MODE": "strict"}'

# ---- tests -----------------------------------------------------------------------------------

scenario "A job without a token runs its one test as before"
payload first > "$SCENARIO/first.json"
echo 'confirm; exit 3' > "$SCENARIO/first.sh"
run_job
check "keeps the agent's exit code" is "$CODE" 3
check "leaves the results in place" has "$SCENARIO/agent/test-results/report.md" "report of first"
check "sends nothing" is "$(ls "$SCENARIO/requests")" ""
check "does not offer the agent another test" is "$(env_of first WOPEE_NEXT_RUN_FILE)" ""
check "saves no environment" not test -e "$SCENARIO/tmp/wopee-job"

scenario "A job without a token whose agent dies"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
run_job
check "closes the run by its uuid, run id and attempt" is "$(closes | jq -c '[.executedTestCaseUuid, .githubRunId, .githubRunAttempt, .agentReportStatus]')" '["first","4242",2,"INCOMPLETE"]'

scenario "An api that does not know the run's uuid and attempt yet"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
echo 'executedTestCaseUuid githubRunAttempt' > "$SCENARIO/api-refuses"
run_job
check "closes the run anyway, by its identifier" is "$(accepted | jq -c '[.identifier, .githubRunId, has("executedTestCaseUuid"), has("githubRunAttempt")]')" '["US-first:TC-first","4242",false,false]'
check "after one refused request" is "$(closes | wc -l | tr -d ' ')" 2
check "says what it left out" has "$SCENARIO/output" "API does not accept githubRunAttempt yet"

scenario "An api that does not know the failure reason yet"
payload first > "$SCENARIO/first.json"
echo 'mkdir -p "$results"; echo "{\"failureKind\": \"LOGIN_FAILED\", \"failureDetail\": \"no\"}" > "$results/run-failure.json"; exit 5' > "$SCENARIO/first.sh"
echo 'failureKind' > "$SCENARIO/api-refuses"
run_job
check "first sends the reason" is "$(closes | jq -c 'select(has("failureKind")) | [.failureKind, .failureDetail]')" '["LOGIN_FAILED","no"]'
check "then closes without it, still naming the run" is "$(accepted | jq -c '[.executedTestCaseUuid, has("failureKind"), has("failureDetail")]')" '["first",false,false]'
check "says so once, for the kind and its detail" is "$(grep -c 'API does not accept failure' "$SCENARIO/output")" 1

scenario "An api that does not know the failure kind the agent recorded"
payload first > "$SCENARIO/first.json"
echo 'mkdir -p "$results"; echo "{\"failureKind\": \"LOGIN_FAILED\"}" > "$results/run-failure.json"; exit 5' > "$SCENARIO/first.sh"
echo '{"errors":[{"message":"Variable \"$input\" got invalid value \"LOGIN_FAILED\" at \"input.failureKind\"; Value \"LOGIN_FAILED\" does not exist in \"FailureKind\" enum."}]}' > "$SCENARIO/api-refuses-kind"
run_job
check "closes without the kind" is "$(closes | jq -c '[has("failureKind")]' | sort | paste -sd, -)" '[false],[true]'
check "and the close is accepted, still naming the run" is "$(accepted | jq -c '[.executedTestCaseUuid, has("failureKind")]')" '["first",false]'
check "and the step succeeds" is "$(fallback_code)" 0
check "says it resends without the kind" has "$SCENARIO/output" "API does not accept failureKind yet; resending the fallback without it"
check "and does not claim to drop a detail it never sent" not has "$SCENARIO/fallback-output" "failureDetail"

scenario "An api that refuses the close for another reason"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
touch "$SCENARIO/curl-fails"
run_job
check "tries once" is "$(closes | wc -l | tr -d ' ')" 1
check "fails the step" is "$(fallback_code)" 1

scenario "An api that answers the close with an error, with HTTP 200"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
run_job
echo '{"data":{"postProcessAgentSuite":{"postProcessing":false,"errorMessage":"DB unavailable"}}}' > "$SCENARIO/api-answers"
check "fails the step when the api could not close the run" is "$(fallback_code)" 1
echo '{"errors":[{"message":"Not authorised"}]}' > "$SCENARIO/api-answers"
check "and on a GraphQL error" is "$(fallback_code)" 1
rm "$SCENARIO/api-answers"
check "succeeds on a close" is "$(fallback_code)" 0

scenario "The agent of a crawl dies"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
run_job
rm -rf "$SCENARIO/requests"/*
check "succeeds when the api closed the failed crawl (postProcessing false, no errorMessage)" is "$(crawl_fallback_code)" 0
check "with the analysis close, unchanged" is "$(closes | jq -c 'keys')" '["agentReport","agentReportStatus","error","projectUuid","suiteUuid"]'
echo '{"data":{"postProcessAnalysisSuite":{"postProcessing":false,"errorMessage":"Post-processing failed: DB unavailable"}}}' > "$SCENARIO/api-answers"
check "fails the step when the api could not close it" is "$(crawl_fallback_code)" 1
echo '{"data":{"postProcessAgentSuite":{"postProcessing":true}}}' > "$SCENARIO/api-answers"
check "and on another mutation's answer" is "$(crawl_fallback_code)" 1
echo '{"data":{"postProcessAgentSuite":{"postProcessing":"false"}}}' > "$SCENARIO/api-answers"
check "and on a postProcessing that is not true" is "$(fallback_code)" 1
rm "$SCENARIO/api-answers"
touch "$SCENARIO/api-502-once"
check "succeeds when a retry after a gateway's 502 closes the run" is "$(fallback_code)" 0

scenario "An api that refuses a field the fallback must send"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
run_job
rm -rf "$SCENARIO/requests"/*
echo 'agentReportStatus' > "$SCENARIO/api-refuses"
check "fails the step without dropping it" is "$(fallback_code)" 1
check "after one request" is "$(closes | wc -l | tr -d ' ')" 1
echo 'githubRunId failureKind' > "$SCENARIO/api-refuses"
rm -rf "$SCENARIO/requests"/*
check "drops only the refused field the payload holds" is "$(fallback_code)" 0
check "and closes in two requests" is "$(closes | wc -l | tr -d ' ')" 2

scenario "A cancelled close against today's tenant api, which does not know the uuid field"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
run_job
rm -rf "$SCENARIO/requests"/*
echo 'executedTestCaseUuid' > "$SCENARIO/api-refuses"
check "closes the run with the resend" is "$(fallback_code --cancelled)" 0
check "in two requests, one of them naming the run" is "$(closes | jq -c 'has("executedTestCaseUuid")' | sort | paste -sd, -)" 'false,true'
check "and the second, accepted, by identifier" is "$(accepted | jq -c '[.identifier, has("executedTestCaseUuid")]')" '["US-first:TC-first",false]'

scenario "A cancelled close against a slow api that refuses a field"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
run_job
rm -rf "$SCENARIO/requests"/*
echo 2 > "$SCENARIO/api-delay"
echo 'githubRunAttempt' > "$SCENARIO/api-refuses"
START=$SECONDS
fallback_code --cancelled > /dev/null
check "keeps every request within 5 s together" test $((SECONDS - START)) -le 5
TIMEOUTS="$(grep -h -A1 -e '^--max-time$' "$SCENARIO"/requests/*/args | grep -v -e '--' | sort -n | paste -sd, -)"
# Bash counts SECONDS in whole seconds: the first request gets 4 or 3, what is left after a 2 s
# answer reads as 1 or 2.
check "resending with only what is left" grep -qE '^[12],[34]$' <<< "$TIMEOUTS"

scenario "A cancelled close against an api whose refusal takes the whole budget"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
run_job
rm -rf "$SCENARIO/requests"/*
echo 4 > "$SCENARIO/api-delay"
echo 'githubRunAttempt' > "$SCENARIO/api-refuses"
check "gives up" is "$(fallback_code --cancelled)" 1
# With a budget of 5 s the refusal would come in time, and a resend would follow it.
check "after one request" is "$(closes | wc -l | tr -d ' ')" 1

scenario "An api that names a field the close does not hold"
payload first > "$SCENARIO/first.json"
echo 'exit 5' > "$SCENARIO/first.sh"
run_job
rm -rf "$SCENARIO/requests"/*
echo '{"errors":[{"message":"Variable \"$input\" got invalid value \"X\" at \"input.failureKind\"; Value \"X\" does not exist in \"FailureKind\" enum."}]}' > "$SCENARIO/api-refuses-always"
# --cancelled bounds the time, should the fallback resend without a field it never sent.
check "fails the step" is "$(fallback_code --cancelled)" 1
check "after one request" is "$(closes | wc -l | tr -d ' ')" 1

scenario "Three tests share a job"
first_env="$(jq -c '. + {ONLY_FIRST: "1", SHARED_NAME: "from first", APP_PASSWORD: "first/secret"}' <<< "$JOB_ENV")"
second_env='{"WOPEE_EXECUTION_MODE": "strict", "SHARED_NAME": "from second", "APP_PASSWORD": "second \"secret\"",
  "MULTI": "\nline 1\nA=b\n\nline 3\n", "PATH": "/evil", "IFS": "x", "FROM_FILE": "payload", "WOPEE_CUSTOM_VARIABLE_KEYS": "MULTI"}'
payload first "$first_env" > "$SCENARIO/first.json"
payload second "$second_env" > "$SCENARIO/second.json"
payload third '{"WOPEE_EXECUTION_MODE": "strict"}' > "$SCENARIO/third.json"
printf '# comment\nFROM_FILE=file\nFILE_TOKEN=file-secret\n' > "$SCENARIO/repo/.github/workflows/.env"
echo 'echo "typed first/secret and first%2Fsecret"; next second' > "$SCENARIO/first.sh"
echo 'echo "typed second \"secret\" {\"v\":\"second \\\"secret\\\"\"} file-secret repo-api-key"; next third' > "$SCENARIO/second.sh"
echo 'confirm' > "$SCENARIO/third.sh"
run_job
check "succeeds" is "$CODE" 0
check "performs all three" test -f "$SCENARIO/third.env"
check "starts each test with empty results" is "$(cat "$SCENARIO/second.found")" "Agent-flow"
check "names each handed-over test on a line of its own" is "$(grep '^\[wopee-test\]' "$SCENARIO/output" | paste -sd, -)" "[wopee-test] second,[wopee-test] third"
check "drops the variables of the test before" is "$(env_of second ONLY_FIRST)$(env_of third SHARED_NAME)$(env_of third APP_PASSWORD)" ""
check "sets the test's own variables" is "$(env_of second SHARED_NAME)" "from second"
check "keeps multi-line values" grep -qzP '\nMULTI=\nline 1\nA=b\n\nline 3\n\n' "$SCENARIO/second.env"
check "refuses names that steer the runner" not has "$SCENARIO/second.env" "/evil"
check "lets the repo's .env win" is "$(env_of second FROM_FILE)" "file"
check "lists the custom variables" is "$(env_of second WOPEE_CUSTOM_VARIABLE_KEYS)" "MULTI,FROM_FILE,FILE_TOKEN"
check "lists only the third test's own" is "$(env_of third WOPEE_CUSTOM_VARIABLE_KEYS)" "FROM_FILE,FILE_TOKEN"
check "sets the test's ids" is "$(env_of third WOPEE_USER_STORY_ID)/$(env_of third WOPEE_TEST_CASE_ID)/$(env_of third WOPEE_SUITE_UUID)" "US-third/TC-third/suite"
check "offers every test to ask for another" is "$(env_of third WOPEE_NEXT_RUN_FILE)" "$(env_of first WOPEE_NEXT_RUN_FILE)"
check "keeps the job token" is "$(env_of third WOPEE_JOB_TOKEN)" "job-token"
check "does not update the agent again" is "$(env_of first WOPEE_AGENT_AUTO_UPDATE)$(env_of second WOPEE_AGENT_AUTO_UPDATE)" "false"
check "masks the second test's secret" has "$SCENARIO/output" '::add-mask::second "secret"'
check "closes nothing" is "$(closes)" ""
for uuid in first second third; do
  check "stores the log of $uuid" has "$(sent /job/run-log $uuid)" "agent performs $uuid"
done
check "stores only its own log" not has "$(sent /job/run-log second)" "performs first"
check "hides secrets in the logs" is "$(cat "$(sent /job/run-log first)" "$(sent /job/run-log second)" | grep typed | paste -sd'|' -)" 'typed *** and ***|typed *** {"v":"***"} *** ***'
check "stores the trace of the second" has "$(sent /job/run-trace second)" "trace of second"
check "stores the trace of the third" has "$(sent /job/run-trace third)" "trace of third"
check "leaves the first's trace to the artifact" is "$(sent /job/run-trace first)" /dev/null
check "leaves one trace to upload" is "$(find "$SCENARIO/agent/test-results" -name trace.zip | wc -l | tr -d ' ')" 1
check "of the first test" has "$SCENARIO/agent/test-results/Agent-flow/trace.zip" "trace of first"
check "and the first's report and marker" test -f "$SCENARIO/agent/test-results/.wopee-postprocess-ok"
check "leaves no payload in the uploaded folder" is "$(find "$SCENARIO/agent" -name '.wopee-next-run.json')" ""
check "nor a secret" not grep -rqF -e 'second "secret"' -e 'second \"secret\"' "$SCENARIO/agent"
check "keeps the others' reports" has "$SCENARIO/agent/test-results/more-tests-of-this-job/third/test-results/report.md" "report of third"

scenario "The second test crashes"
payload first "$JOB_ENV" > "$SCENARIO/first.json"
payload second '{"WOPEE_EXECUTION_MODE": "strict"}' > "$SCENARIO/second.json"
echo 'next second' > "$SCENARIO/first.sh"
echo 'exit 7' > "$SCENARIO/second.sh"
run_job
check "fails the job" is "$CODE" 7
check "closes only the second" is "$(closes | jq -c '[.executedTestCaseUuid, .identifier, .error, .agentReportStatus]')" '["second","US-second:TC-second",true,"INCOMPLETE"]'
check "with its own report" is "$(closes | jq -r .agentReport | head -n1)" "report of second"
check "leaves the first confirmed for the fallback step" test -f "$SCENARIO/agent/test-results/.wopee-postprocess-ok"

scenario "A test fails after its report was confirmed"
payload first "$JOB_ENV" > "$SCENARIO/first.json"
payload second '{}' > "$SCENARIO/second.json"
echo 'next second; exit 1' > "$SCENARIO/first.sh"
echo 'confirm; exit 1' > "$SCENARIO/second.sh"
run_job
check "still performs the next test" test -f "$SCENARIO/second.env"
check "closes none of them again" is "$(closes)" ""
check "fails the job" is "$CODE" 1

scenario "The job is cancelled during the second test"
payload first "$JOB_ENV" > "$SCENARIO/first.json"
payload second '{}' > "$SCENARIO/second.json"
echo 'next second' > "$SCENARIO/first.sh"
echo 'touch "$SCENARIO/running"; sleep 3; touch "$SCENARIO/still-running"' > "$SCENARIO/second.sh"
start_job
wait_for "$SCENARIO/running"
cancel_job
check "fails the job" is "$CODE" 1
check "closes the second, and the first not again" is "$(closes | jq -r .executedTestCaseUuid)" "second"
check "leaves the first's trace to upload, not the second's" is "$(traces)" "trace of first"
check "and the first's report" has "$SCENARIO/agent/test-results/report.md" "report of first"
sleep 3
check "stops the agent" not test -e "$SCENARIO/still-running"

scenario "The job is cancelled after the next test came, before the agent ended"
payload first "$JOB_ENV" > "$SCENARIO/first.json"
payload second '{}' > "$SCENARIO/second.json"
echo 'next second; touch "$SCENARIO/running"; sleep 5' > "$SCENARIO/first.sh"
start_job
wait_for "$SCENARIO/running"
cancel_job
check "closes the next test, not the confirmed one" is "$(closes | jq -c '[.executedTestCaseUuid, .identifier]')" '["second","US-second:TC-second"]'
check "does not start it" not test -f "$SCENARIO/second.env"
check "leaves the confirmed test's trace to upload" is "$(traces)" "trace of first"

scenario "The job is cancelled during its first test"
payload first "$JOB_ENV" > "$SCENARIO/first.json"
echo 'touch "$SCENARIO/running"; sleep 3' > "$SCENARIO/first.sh"
start_job
wait_for "$SCENARIO/running"
cancel_job
check "closes the first" is "$(closes | jq -r .executedTestCaseUuid | sort -u)" "first"
check "leaves its trace to upload" is "$(traces)" "trace of first"

scenario "The job is cancelled while the last results are sent"
payload first "$JOB_ENV" > "$SCENARIO/first.json"
payload second '{}' > "$SCENARIO/second.json"
echo 'next second' > "$SCENARIO/first.sh"
echo 'confirm; touch "$SCENARIO/uploads-wait"' > "$SCENARIO/second.sh"
start_job
wait_for "$SCENARIO/uploading"
cancel_job
check "closes none of them again" is "$(closes)" ""
check "leaves the first's trace to upload" is "$(traces)" "trace of first"

scenario "Kerberos from the repo's .env file"
payload first "$JOB_ENV" > "$SCENARIO/first.json"
printf 'KERBEROS_PRINCIPAL=user@REALM\n' > "$SCENARIO/repo/.github/workflows/.env"
echo 'confirm' > "$SCENARIO/first.sh"
run_job
check "does not offer the agent another test" is "$(env_of first WOPEE_JOB_TOKEN)$(env_of first WOPEE_NEXT_RUN_FILE)" ""

scenario "The next test cannot be read"
payload first "$JOB_ENV" > "$SCENARIO/first.json"
echo '{"env": {}}' > "$SCENARIO/second.json"
echo 'next second' > "$SCENARIO/first.sh"
run_job
check "fails the job" is "$CODE" 1
check "leaves no payload behind" not test -e "$SCENARIO/agent/test-results/.wopee-next-run.json"
check "keeps the first test's results" has "$SCENARIO/agent/test-results/report.md" "report of first"

scenario "Wopee refuses the uploads"
payload first "$JOB_ENV" > "$SCENARIO/first.json"
payload second '{}' > "$SCENARIO/second.json"
touch "$SCENARIO/curl-fails"
echo 'next second' > "$SCENARIO/first.sh"
echo 'confirm' > "$SCENARIO/second.sh"
run_job
check "does not fail the job" is "$CODE" 0
check "says so" has "$SCENARIO/output" "::warning::Could not store the log of run second"

if [ "$FAILED" -ne 0 ]; then echo "Failed. Files: $ROOT"; exit 1; fi
echo "All passed"
