#!/usr/bin/env bash
# pm-dispatch-launch.sh -- launch one scheduled agent task via pm-dispatch.
#
# Extracted from .github/workflows/agents.yml (#1435): the bolt, palette
# and suggestions dispatch steps each inlined this identical sequence
# (prompt fetch, OIDC mint, payload construction, POST /v1/sessions,
# response check, output parsing), so a fix had to be made three times
# and the copies could drift. The steps now differ only in their env
# (INPUT_REPO / INPUT_TASK / INPUT_PROMPT_URL) and call this script.
#
# Interface (env, identical to the former inline steps):
#   INPUT_REPO, INPUT_TASK, INPUT_PROMPT_URL, INPUT_PROMPT_SHA256
#     (INPUT_PROMPT_SHA256 is new with #2038: the expected SHA-256 of
#     the prompt file at the pinned commit INPUT_PROMPT_URL names)
#   ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN
#     (provided by the runner when the job grants id-token: write)
#   GITHUB_OUTPUT -- receives task_id, session_id, issue_number,
#     issue_url, and dispatch_state, the keys the Summarize step consumes.
# Other error messages and exit codes are unchanged from the inline version;
# a narrowly recognized 409 claim race reports its distinct dispatch_state.
set -euo pipefail
# Total elapsed budget (#2697): per-call caps alone summed past the
# caller's 10-minute job timeout (prompt 60 + 6x(OIDC 60 + POST 60)
# + 230s backoff = 1010s), so GitHub could kill the job mid-retry
# before the bounded final diagnostic. Every call's --max-time is
# capped at the time remaining in this budget, and no backoff sleep
# starts unless it fits inside it, so the script always reaches its
# own terminal error path. 540s leaves a minute of the 600s job
# timeout for runner setup and shell overhead.
budget_seconds="${PM_DISPATCH_BUDGET_SECONDS:-540}"
# Validate the budget before any fetch (#2758): it feeds bash arithmetic
# directly, so a non-numeric value errors/misreads mid-run (08 is an
# octal error, abc an unset-variable error under set -u), and a value
# above 540 silently defeats the bound that keeps retries inside the
# 600s job timeout. Plain decimal 1..540 only; 08 means 8.
case "$budget_seconds" in
  ''|*[!0-9]*)
    echo "::error::agents dispatch: PM_DISPATCH_BUDGET_SECONDS must be a plain decimal from 1 to 540 (got '$budget_seconds'); refusing to dispatch." >&2
    exit 1
    ;;
esac
if [ "${#budget_seconds}" -gt 3 ]; then
  echo "::error::agents dispatch: PM_DISPATCH_BUDGET_SECONDS must be a plain decimal from 1 to 540 (got '$budget_seconds'); refusing to dispatch." >&2
  exit 1
fi
budget_seconds=$((10#$budget_seconds))
if [ "$budget_seconds" -lt 1 ] || [ "$budget_seconds" -gt 540 ]; then
  echo "::error::agents dispatch: PM_DISPATCH_BUDGET_SECONDS must be a plain decimal from 1 to 540 (got '$budget_seconds'); refusing to dispatch." >&2
  exit 1
fi
started_at=$SECONDS
remaining_seconds() { echo $(( budget_seconds - (SECONDS - started_at) )); }
capped_max_time() { # $1 per-call cap -> min(cap, remaining), at least 1
  local remaining cap=$1
  remaining=$(remaining_seconds)
  if [ "$remaining" -lt 1 ]; then remaining=1; fi
  if [ "$cap" -gt "$remaining" ]; then cap=$remaining; fi
  echo "$cap"
}
# Inlined pm-dispatch-start (#1367): launch a tracked
# OpenCode session via pm-dispatch (POST /v1/sessions).
# Every request has a connect and total deadline shorter than the caller's
# 10-minute job timeout (agents.yml), so a stalled dependency fails this
# script with a stage diagnostic instead of consuming the whole job.
# Prompt trust (#2038): the fetched prompt becomes the dispatched
# agent's instructions, so it is verified before anything is minted or
# sent. agents.yml pins INPUT_PROMPT_URL to an immutable commit SHA of
# developing-today/code and sets INPUT_PROMPT_SHA256 to that prompt
# file's SHA-256 at the pin; a mismatch — or a missing digest — aborts
# here, before the OIDC mint below. The fetch goes to a file so the
# digest covers the exact bytes served, not a shell-trimmed copy.
prompt_file="$(mktemp)"
trap 'rm -f "$prompt_file"' EXIT
if ! curl -fsS --connect-timeout 10 --max-time "$(capped_max_time 60)" -o "$prompt_file" "$INPUT_PROMPT_URL"; then
  echo "::error::agents dispatch: failed to fetch prompt for task '$INPUT_TASK': $INPUT_PROMPT_URL" >&2
  exit 1
fi
if [ ! -s "$prompt_file" ]; then
  echo "::error::agents dispatch: prompt for task '$INPUT_TASK' is empty: $INPUT_PROMPT_URL" >&2
  exit 1
fi
if [ -z "${INPUT_PROMPT_SHA256:-}" ]; then
  echo "::error::agents dispatch: INPUT_PROMPT_SHA256 is not set for task '$INPUT_TASK'; refusing to dispatch an unverified prompt (#2038)." >&2
  exit 1
fi
actual_prompt_sha256="$(sha256sum "$prompt_file" | awk '{print $1}')"
if [ "$actual_prompt_sha256" != "$INPUT_PROMPT_SHA256" ]; then
  echo "::error::agents dispatch: prompt for task '$INPUT_TASK' failed SHA-256 verification: got $actual_prompt_sha256, expected $INPUT_PROMPT_SHA256 ($INPUT_PROMPT_URL). Refusing to dispatch." >&2
  exit 1
fi
resolved_prompt="$(cat "$prompt_file")"
if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
  echo "::error::agents dispatch: ACTIONS_ID_TOKEN_REQUEST_URL / ACTIONS_ID_TOKEN_REQUEST_TOKEN are not set. The calling job must grant 'permissions: id-token: write' so an OIDC token can be minted." >&2
  exit 1
fi
task_capitalized="${INPUT_TASK^}"
title="Scheduled ${task_capitalized} — ${INPUT_REPO}"
payload="$(jq -n \
  --arg repo "$INPUT_REPO" \
  --arg title "$title" \
  --arg prompt "$resolved_prompt" \
  --argjson wait true \
  '{repo: $repo, title: $title, prompt: $prompt, wait: $wait}')"
# One identity per invocation prevents a lost response from creating another
# task/session on retry. Coreutils is already required by this launcher.
idempotency_key="$(od -An -N16 -tx1 /dev/urandom | tr -d '[:space:]')"
if [[ ! "$idempotency_key" =~ ^[0-9a-f]{32}$ ]]; then
  echo "::error::agents dispatch: failed to generate an Idempotency-Key." >&2
  exit 1
fi
http_code=""
body=""
# The dispatch gateway intermittently returns 502/503/504 for a healthy
# service (#6992; this workflow also failed on three consecutive daily runs
# with 502). HTTP 530 is the same class through Cloudflare: run
# 49540089596 failed on `530` with body `error code: 1033` (Cloudflare
# Tunnel error — the origin tunnel was momentarily unreachable), which
# the 502-family retry set did not cover, so the run failed on the
# first attempt (#2580). Retry only transient responses/transport
# failures, matching pm-dispatch-start's bounded policy. A 60-second
# per-attempt cap is additionally bounded by the total elapsed
# budget above (#2697), which is what keeps the whole retry loop
# below this workflow's 10-minute job timeout.
attempt=1
max_attempts=6
while :; do
  # GitHub Actions OIDC tokens are short-lived. The bounded retry backoff
  # can outlast one token, so mint a fresh token for every POST attempt.
  if ! oidc_response="$(curl -sS --connect-timeout 10 --max-time "$(capped_max_time 60)" -H "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=pm-dispatch")"; then
    echo "::error::agents dispatch: OIDC token request failed or timed out (audience pm-dispatch)." >&2
    exit 1
  fi
  oidc_token="$(printf '%s' "$oidc_response" | jq -r '.value // empty')"
  if [ -z "$oidc_token" ]; then
    echo "::error::agents dispatch: failed to mint a GitHub Actions OIDC token (audience pm-dispatch)." >&2
    exit 1
  fi
  curl_rc=0
  response="$(curl -sS --connect-timeout 10 --max-time "$(capped_max_time 60)" -w $'\n%{http_code}' -X POST "https://dispatch.security.cab/v1/sessions" \
    -H "Authorization: Bearer $oidc_token" \
    -H "Content-Type: application/json" \
    -H "Idempotency-Key: $idempotency_key" \
    -d "$payload")" || curl_rc=$?
  if [ "$curl_rc" -ne 0 ]; then
    http_code="000"
    body="curl transport error (exit $curl_rc)"
  else
    http_code="${response##*$'\n'}"
    body="${response%$'\n'*}"
  fi
  if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ]; then
    break
  fi
  case "$http_code" in
    000|429|502|503|504|530) ;;
    *) break ;;
  esac
  if [ "$attempt" -ge "$max_attempts" ]; then
    break
  fi
  delay=5
  if [ "$attempt" -eq 2 ]; then delay=15; fi
  if [ "$attempt" -eq 3 ]; then delay=30; fi
  if [ "$attempt" -eq 4 ]; then delay=60; fi
  if [ "$attempt" -ge 5 ]; then delay=120; fi
  if [ "$delay" -ge "$(remaining_seconds)" ]; then
    echo "::warning::agents dispatch: retry budget (${budget_seconds}s) exhausted after attempt $attempt/$max_attempts; not sleeping ${delay}s past the deadline (#2697)" >&2
    break
  fi
  echo "::warning::agents dispatch: pm-dispatch POST /v1/sessions attempt $attempt/$max_attempts failed (HTTP $http_code); retrying in ${delay}s" >&2
  sleep "$delay"
  attempt=$(( attempt + 1 ))
done
if [ "$http_code" -lt 200 ] || [ "$http_code" -ge 300 ]; then
  if [ "$http_code" = "409" ]; then
    conflict_task_id="$(printf '%s' "$body" | jq -r 'if .task_id == null then empty else .task_id | tostring end' 2>/dev/null || true)"
    conflict_error="$(printf '%s' "$body" | jq -r 'if (.error | type) == "string" then .error else empty end' 2>/dev/null || true)"
    if [[ "$conflict_task_id" =~ ^[0-9]+$ ]] &&
      [ "$conflict_error" = "task $conflict_task_id is no longer queued; another worker holds it" ]; then
      echo "::notice::agents dispatch: task $conflict_task_id was claimed by another worker before this workflow launched a session." >&2
      {
        echo "task_id=$conflict_task_id"
        echo "session_id="
        echo "issue_number="
        echo "issue_url="
        echo "dispatch_state=already_claimed"
      } >> "$GITHUB_OUTPUT"
      exit 0
    fi
  fi
  echo "::error::agents dispatch: pm-dispatch POST /v1/sessions failed (HTTP $http_code):" >&2
  echo "$body" >&2
  exit 1
fi
echo "$body"
task_id="$(printf '%s' "$body" | jq -r '.task_id // empty')"
session_id="$(printf '%s' "$body" | jq -r '.session_id // empty')"
issue_number="$(printf '%s' "$body" | jq -r '.issue_number // empty')"
issue_url=""
if [ -n "$issue_number" ]; then
  issue_url="https://github.com/${INPUT_REPO}/issues/${issue_number}"
fi
{
  echo "task_id=$task_id"
  echo "session_id=$session_id"
  echo "issue_number=$issue_number"
  echo "issue_url=$issue_url"
  echo "dispatch_state=launched"
} >> "$GITHUB_OUTPUT"
