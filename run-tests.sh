#!/usr/bin/env bash
# Runs the agent for the job's test. A Strict test of a sequential run can be followed by more: when
# the agent reports its verdict, the api may answer with the next queued test instead of starting a
# job for it, and this script performs that one too, until there is no more.
#
# The agent leaves such a test in the file named by WOPEE_NEXT_RUN_FILE, which also tells it that
# this action can perform one: the dispatch payload the test would have got. The file also means that
# the agent's own report has reached Wopee. Each test gets a new agent process and an environment
# without the variables of the test before it.
#
# When all tests are over, the folders hold what the job's FIRST test left, as after a job with one
# test: the steps that follow upload its trace and report, and see that it needs no closing.
#
# This shell takes over the variables of each test, whose names are free, so its own names start
# with two underscores.
set -uo pipefail

__action_dir="$GITHUB_ACTION_PATH"
. "$__action_dir/test-env.sh"

__work_dir="${WOPEE_AGENT_WORK_DIR:-/tmp/agent}"
__next_run="$__work_dir/test-results/.wopee-next-run.json"
# In the work dir, so that keeping a test's results is a rename: they can be hundreds of MB in RAM.
__kept="$__work_dir/job-results"
__job_dir="$(job_dir)"
__log="$__job_dir/test.log"
__event="$GITHUB_EVENT_PATH"
__first_test="${WOPEE_EXECUTED_TEST_CASE_UUID:-}"
__uploads=()
__agent=""

# A Windows sign-in is made once, for the job's first test, and an interactive run has its viewer:
# neither can be followed by another test. Without the token the agent does not ask for one.
if [ "${AGENT_MODE:-}" = "interactive" ] \
  || [ -n "${KRB5CCNAME:-}${KERBEROS_PRINCIPAL:-}${KERBEROS_ACCOUNTS:-}" ] \
  || [ ! -f "$__job_dir/env" ]; then
  unset WOPEE_JOB_TOKEN WOPEE_JOB_MAX_TESTS
fi
__token="${WOPEE_JOB_TOKEN:-}"
__max_tests="${WOPEE_JOB_MAX_TESTS:-}"
if [ -n "$__token" ]; then export WOPEE_NEXT_RUN_FILE="$__next_run"; else unset WOPEE_NEXT_RUN_FILE; fi

close_run() {
  bash "$__action_dir/post-process-fallback.sh" "$@" \
    || echo "⚠️ Closing the run in Wopee failed; the run reconciler will close it"
}

# On cancellation/timeout, the runner signals this step (SIGINT, then SIGTERM), and the remaining
# steps may or may not run. So the trap closes the running test itself, and leaves the folders to the
# steps as a finished job does: they know only the job's first test.
cancel_run() {
  # SIGTERM follows SIGINT while the request may still be in flight; one close is enough.
  trap '' SIGINT SIGTERM
  echo "⚠️ Agent process terminated — closing the run in Wopee..."
  # The runner ends the agent only after the job's last step; until then it would go on writing to
  # the folders that are moved here.
  if [ -n "$__token" ] && [ -n "$__agent" ]; then kill -KILL -- "-$__agent" 2>/dev/null; fi
  # The agent may have just received the next test: then that one is the running test.
  [ ! -f "$__next_run" ] || take_next_test || true
  close_run --cancelled
  if [ -d "$__kept" ]; then
    keep_results "$WOPEE_EXECUTED_TEST_CASE_UUID"
    restore_first_test
  fi
  exit 1
}

# While one test is being replaced by the next, or closed, a cancel waits until that is done.
__busy=false
__cancelled=false
on_signal() {
  if "$__busy"; then __cancelled=true; else cancel_run; fi
}
busy() { __busy=true; }
idle() {
  __busy=false
  if "$__cancelled"; then cancel_run; fi
}
trap on_signal SIGTERM SIGINT

run_agent() {
  local __command=(wopee_agent)
  if [ "${HEADED:-}" = "true" ] && command -v xvfb-run &>/dev/null; then
    echo "🖥️ Running in headed mode with XVFB"
    __command=(xvfb-run --auto-servernum --server-args='-screen 0 1920x1080x24' wopee_agent)
  fi
  # In the background, so the shell stays alive to receive signals.
  if [ -n "$__token" ]; then
    # With job control, in a process group of its own, so that cancel_run can end all of it.
    set -m
    ("${__command[@]}" 2>&1 | tee "$__log") &
    set +m
  else
    "${__command[@]}" &
  fi
  __agent=$!
  local __code=0
  wait "$__agent" || __code=$?
  __agent=""
  return "$__code"
}

# Move what the finished test left out of the way of the next one.
keep_results() {
  local __to="$__kept/$1" __folder
  mkdir -p "$__to"
  for __folder in test-results playwright-report; do
    [ ! -d "$__work_dir/$__folder" ] || mv "$__work_dir/$__folder" "$__to/$__folder"
  done
}

# Put the first test's results back. The folders of the test after it must have been moved.
restore_first_test() {
  local __folder
  for __folder in test-results playwright-report; do
    [ ! -d "$__kept/$__first_test/$__folder" ] || mv "$__kept/$__first_test/$__folder" "$__work_dir/$__folder"
  done
}

put_file() {
  local __route="$1" __type="$2" __uuid="$3" __file="$4"
  curl --fail-with-body --silent --show-error --output /dev/null \
    --max-time 120 --retry 2 --retry-delay 2 --retry-max-time 120 \
    --header "content-type: $__type" \
    --header "x-job-token: $__token" \
    --header "x-executed-test-case-uuid: $__uuid" \
    --upload-file "$__file" \
    "$(sed -E 's#^(https?://[^/]+).*#\1#' <<< "$WOPEE_API_URL")$__route"
}

# Send a finished test's log, and the trace of a test that was handed to this job: the steps after
# this one upload a trace only for the first test, and GitHub releases the log of a job only when
# the whole job is over. Best effort: the log view falls back to GitHub's log.
upload_results() {
  local __uuid="$1" __its_event="$2" __its_log="$3" __trace __max_bytes=1000000
  if hide_secrets "$__its_event" < "$__its_log" > "$__its_log.clean"; then
    if [ "$(wc -c < "$__its_log.clean")" -gt "$__max_bytes" ]; then
      {
        echo "[wopee] --- the beginning of this log was cut off ---"
        tail -c $((__max_bytes - 100)) "$__its_log.clean"
      } > "$__its_log.tail"
      mv "$__its_log.tail" "$__its_log.clean"
    fi
    put_file /job/run-log "text/plain; charset=utf-8" "$__uuid" "$__its_log.clean" \
      || echo "::warning::Could not store the log of run $__uuid; Wopee shows it once this job is over."
  fi

  [ "$__uuid" != "$__first_test" ] || return 0
  __trace="$(find "$__kept/$__uuid/test-results" -name trace.zip -type f 2>/dev/null | head -n1)"
  [ -n "$__trace" ] || return 0
  put_file /job/run-trace application/zip "$__uuid" "$__trace" \
    || echo "::warning::Could not store the trace of run $__uuid."
  # Uploaded or not: the steps after this one must find only the first test's trace.
  rm -f "${__trace:?}"
}

# Put the finished test aside and send its results while the next test runs.
finish_test() {
  local __uuid="$WOPEE_EXECUTED_TEST_CASE_UUID"
  keep_results "$__uuid"
  mv "$__log" "$__job_dir/$__uuid.log"
  upload_results "$__uuid" "$__event" "$__job_dir/$__uuid.log" &
  __uploads+=($!)
}

# Make the test the agent was given the current one. False when its payload cannot be read.
take_next_test() {
  local __next="$__job_dir/next-event.json" __uuid __read=true
  jq '{action: "agent", client_payload: .}' "$__next_run" > "$__next" 2>/dev/null || __read=false
  # It holds the test's variables, secrets included, and this folder is uploaded as an artifact.
  rm -f "${__next_run:?}"
  "$__read" || return 1
  __uuid="$(jq -r '.client_payload.env.WOPEE_EXECUTED_TEST_CASE_UUID // empty' "$__next")"
  [[ "$__uuid" =~ ^[A-Za-z0-9-]+$ ]] || return 1
  finish_test
  __event="$__job_dir/$__uuid.json"
  mv "$__next" "$__event"
  switch_test_env "$__event"
  # The job's own settings: its token, and the agent version it started with.
  export WOPEE_JOB_TOKEN="$__token" WOPEE_JOB_MAX_TESTS="$__max_tests" \
    WOPEE_NEXT_RUN_FILE="$__next_run" WOPEE_AGENT_AUTO_UPDATE=false
}

[ -z "$__token" ] || echo "This job may perform up to $__max_tests Strict tests, one after another."

__exit_code=0
run_agent || __exit_code=$?
if [ -z "$__token" ] || [ ! -f "$__next_run" ]; then exit "$__exit_code"; fi

while [ -f "$__next_run" ]; do
  busy
  if ! take_next_test; then
    echo "::error::The next test of this job could not be read; the run reconciler will close it."
    __exit_code=1
    break
  fi
  idle
  # A line of its own: the api splits the job's log at it.
  echo "[wopee-test] $WOPEE_EXECUTED_TEST_CASE_UUID"
  env | grep '^WOPEE_' | sort

  __test_exit_code=0
  run_agent || __test_exit_code=$?
  if [ "$__test_exit_code" -ne 0 ]; then
    __exit_code="$__test_exit_code"
    # As the action's fallback step does for the first test. Not when a next test came: the api
    # sends one only in answer to this test's report.
    busy
    [ -f "$__next_run" ] || close_run
    idle
  fi
done

# Every test is closed; a cancel has nothing left to report, but must find the first test's results.
trap '' SIGTERM SIGINT
if [ -d "$__kept" ]; then
  finish_test
  restore_first_test
  trap 'exit 1' SIGTERM SIGINT
  wait "${__uploads[@]}"
  mkdir -p "$__work_dir/test-results"
  mv "$__kept" "$__work_dir/test-results/more-tests-of-this-job"
fi
exit "$__exit_code"
