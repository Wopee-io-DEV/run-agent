#!/usr/bin/env bash
# The environment of one test, from its dispatch payload and the repo's .github/workflows/.env.
#
# Sourced by action.yml's steps for the test the job was dispatched for, and by run-tests.sh for
# each test the api hands to the job after it, so both get the same filtering and masking. Every
# function reads the payload from $GITHUB_EVENT_PATH and writes to $GITHUB_ENV.

SECRET_NAMES='PASS|PWD|SECRET|TOKEN|CREDENTIAL|PRIVATE|KEYTAB|_KEY$'
WORKFLOW_ENV_FILE=.github/workflows/.env

# Where a job that performs several tests keeps its own files.
job_dir() { printf '%s' "${RUNNER_TEMP:-/tmp}/wopee-job"; }

# The secret-looking values of the payload's variables. Multi-line values line by line.
_payload_secrets() {
  jq -r --arg names "$SECRET_NAMES" '
    .client_payload.env // {}
    | to_entries[]
    | select(.value != null)
    | select(.key | ascii_upcase | test($names))
    | (.value | tostring | split("\n")[] | select(length > 0))
  ' "$GITHUB_EVENT_PATH"
}

# Valid KEY=VALUE lines of the repo's .env file, if there is one.
_workflow_env_lines() {
  [ -f "$WORKFLOW_ENV_FILE" ] || return 0
  grep -vE '^(#|$)' "$WORKFLOW_ENV_FILE" | grep -E '^[A-Za-z_][A-Za-z0-9_]*=' || true
}

_workflow_env_secrets() {
  local line key value
  while IFS= read -r line; do
    key="${line%%=*}"; value="${line#*=}"
    if [ -n "$value" ] && [[ "${key^^}" =~ ($SECRET_NAMES) ]]; then printf '%s\n' "$value"; fi
  done < <(_workflow_env_lines)
}

_env_delimiter() { printf 'WOPEE_%s' "$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"; }

# client_payload.env → $GITHUB_ENV
load_payload_env() {
  # Mask secret-looking values BEFORE they enter $GITHUB_ENV: from there every later
  # step prints them in its `env:` header. Commander project variables such as
  # KERBEROS_PASSWORD or BASIC_AUTH_PASSWORD arrive here as plain strings; only the
  # repo secret WOPEE_API_KEY was masked by GitHub.
  _payload_secrets | sed 's/^/::add-mask::/'
  # Ordinary names only, and none that steer the runner or the agent's connections. The
  # delimiter is random so that no value can end its own entry.
  jq -r --arg delimiter "$(_env_delimiter)" '
    .client_payload.env // {}
    | to_entries[]
    | select(.value != null)
    | select(.key | test("^[A-Za-z_][A-Za-z0-9_]*$"))
    | select(.key | ascii_upcase | test("^(PATH|HOME|BASH_ENV|ENV|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY|WOPEE_API_KEY|WOPEE_AGENT_WORK_DIR|WOPEE_AGENT_REPORT|WOPEE_DIAG_WEBHOOK_URL|WOPEE_CDP_ENDPOINT|WOPEE_CHROME_CDP_URL|AGENT_KEY|BROWSER_WSS_ENDPOINT)$|^(GITHUB|RUNNER|ACTIONS|NODE|LD|DYLD|NPM_CONFIG|SSL|CURL|GIT|LANGFUSE|UPSTREAM)_|^AGENT_.*(URL|ENDPOINT|KEY|SECRET|TOKEN|PROVIDER|CLIENT|PROJECT|LOCATION|RESOURCE)") | not)
    | (.value | tostring) as $value
    | if ($value | test("[\r\n]"))
        then "\(.key)<<\($delimiter)\n\($value)\n\($delimiter)"
        else "\(.key)=\($value)"
      end
  ' "$GITHUB_EVENT_PATH" >> "$GITHUB_ENV"
}

# .github/workflows/.env → $GITHUB_ENV. After the payload, so that the repo's values win.
load_workflow_env() {
  local lines keys
  lines="$(_workflow_env_lines)"
  [ -n "$lines" ] || return 0
  # Masked before the values reach $GITHUB_ENV, as for the payload.
  _workflow_env_secrets | sed 's/^/::add-mask::/'
  printf '%s\n' "$lines" >> "$GITHUB_ENV"
  # These are the project's own test variables, so a step may reference them as ${KEY}.
  # The agent resolves only names listed in WOPEE_CUSTOM_VARIABLE_KEYS; add them to it.
  # Platform settings (WOPEE_*, GITHUB_*, RUNNER_*, ACTIONS_*) are not test variables,
  # and neither is the Kerberos sign-in (KERBEROS_*): a password the model could
  # type into a page as ${KERBEROS_PASSWORD} is exactly what the sign-in avoids.
  keys="$(printf '%s\n' "$lines" | cut -d= -f1 | grep -vE '^(WOPEE_|GITHUB_|RUNNER_|ACTIONS_|KERBEROS_)' | paste -sd, - || true)"
  if [ -n "$keys" ]; then
    echo "WOPEE_CUSTOM_VARIABLE_KEYS=${WOPEE_CUSTOM_VARIABLE_KEYS:+$WOPEE_CUSTOM_VARIABLE_KEYS,}$keys" >> "$GITHUB_ENV"
  fi
}

_payload_value() { jq -r "$1 // empty" "$GITHUB_EVENT_PATH"; }

_set_env() {
  [ -n "$2" ] || return 0
  local delimiter
  delimiter="$(_env_delimiter)"
  printf '%s<<%s\n%s\n%s\n' "$1" "$delimiter" "$2" "$delimiter" >> "$GITHUB_ENV"
}

# The suite and the test to run → $GITHUB_ENV. Read from the event file, so that no value becomes
# part of a script.
load_test_ids() {
  local suite_uuid
  suite_uuid="$(_payload_value .client_payload.suite.uuid)"
  _set_env WOPEE_ANALYSIS_SUITE_UUID "$(_payload_value .client_payload.analysisSuiteUuid)"
  _set_env WOPEE_SUITE_NAME "$(_payload_value .client_payload.suite.name)"
  _set_env WOPEE_SUITE_UUID "$suite_uuid"
  if [ "$(_payload_value .action)" = "crawl" ]; then
    _set_env WOPEE_ANALYSIS_SUITE_UUID "$suite_uuid"
  fi
  _set_env WOPEE_TEST_CASE_ID "$(_payload_value .client_payload.testCase.testCaseId)"
  _set_env WOPEE_USER_STORY_ID "$(_payload_value .client_payload.testCase.userStoryId)"
}

# The environment as it is before the payload is loaded, for a job that may perform more tests: each
# of them starts from it, so that no variable of one test reaches the next.
save_env_before_payload() {
  [ -n "$(_payload_value .client_payload.env.WOPEE_JOB_TOKEN)" ] || return 0
  (umask 077 && mkdir -p "$(job_dir)" && env -0 > "$(job_dir)/env")
}

# Names that would change how this shell itself works. None of them means anything to the agent.
_SHELL_NAMES='^(IFS|_|SHELLOPTS|BASHOPTS|POSIXLY_CORRECT|BASH.*)$'

# Export what a file in the $GITHUB_ENV format sets, as the runner does between two steps.
_export_env_file() {
  local __line __name __value __delimiter __lines
  while IFS= read -r __line || [ -n "$__line" ]; do
    if [[ "$__line" =~ ^([A-Za-z_][A-Za-z0-9_]*)\<\<(.+)$ ]]; then
      __name="${BASH_REMATCH[1]}"; __delimiter="${BASH_REMATCH[2]}"; __lines=()
      while IFS= read -r __line && [ "$__line" != "$__delimiter" ]; do __lines+=("$__line"); done
      printf -v __value '%s\n' "${__lines[@]}"
      __value="${__value%$'\n'}"
    elif [[ "$__line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      __name="${BASH_REMATCH[1]}"; __value="${BASH_REMATCH[2]%$'\r'}"
    else
      continue
    fi
    [[ "$__name" =~ $_SHELL_NAMES ]] || export "$__name=$__value" 2>/dev/null || true
  done < "$1"
}

# Replace this shell's environment by that of the test in the event file $1.
switch_test_env() {
  local __event="$1" __entry __name __load __dir __file
  __dir="$(job_dir)"
  __file="$__dir/github-env"
  while IFS= read -r __name; do unset "$__name" 2>/dev/null || true; done < <(compgen -e)
  while IFS= read -r -d '' __entry; do
    __name="${__entry%%=*}"
    [[ "$__name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && ! [[ "$__name" =~ $_SHELL_NAMES ]] || continue
    export "$__entry" 2>/dev/null || true
  done < "$__dir/env"

  # One by one, as the action's steps do: the second adds to a variable the first may set.
  for __load in load_payload_env load_workflow_env load_test_ids; do
    : > "$__file"
    GITHUB_EVENT_PATH="$__event" GITHUB_ENV="$__file" "$__load"
    _export_env_file "$__file"
  done
  rm -f "${__file:?}"
}

# Filter: hide in a log what GitHub hides in its own copy, for a copy that goes elsewhere. $1 is the
# event file of the log's test. A secret also counts in the forms it takes inside JSON and URLs.
hide_secrets() {
  local secrets
  secrets="$(
    GITHUB_EVENT_PATH="$1" _payload_secrets
    _workflow_env_secrets
    printf '%s\n' "${WOPEE_API_KEY:-}" "${WOPEE_JOB_TOKEN:-}" "${AGENT_KEY:-}" "${WOPEE_AGENT_AUTO_UPDATE_ACCESS_TOKEN:-}"
  )"
  SECRETS="$secrets" jq -Rrsj '
    . as $log
    | ([$ENV.SECRETS | split("\n")[]] + [$log | scan("^::add-mask::([^\r\n]+)")[]])
    | map(rtrimstr("\r") | select(length > 0) | ., (tojson | .[1:-1]), @uri, @base64)
    | unique
    | sort_by(-length)
    | reduce .[] as $secret ($log; split($secret) | join("***"))
  '
}
