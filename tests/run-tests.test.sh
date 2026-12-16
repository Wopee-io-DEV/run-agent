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
printf '%s\n' "$@" > "$dir/args"
if [ -f "$SCENARIO/uploads-wait" ] && grep -q -e --upload-file "$dir/args"; then touch "$SCENARIO/uploading"; sleep 3; fi
while [ $# -gt 0 ]; do
  case "$1" in
    --upload-file) cp "$2" "$dir/body"; shift ;;
    --data) printf '%s' "$2" > "$dir/body"; shift ;;
  esac
  shift
done
[ ! -f "$SCENARIO/curl-fails" ]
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
# The inputs of the requests that closed a run, one per line.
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
      WOPEE_AGENT_WORK_DIR="$SCENARIO/agent" WOPEE_API_KEY=repo-api-key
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
