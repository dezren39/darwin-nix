#!/usr/bin/env bash
# deploy-service — the shared core of the option-(c) deploy apps
# (dezren39/darwin-nix#1393).
#
# A deploy app (pkgs/deploy-services/default.nix) bakes the service's
# parameters into the environment and execs this script:
#
#   DEPLOY_NAME       deploy-openchamber | deploy-mcpx (for messages)
#   DEPLOY_UNIT       the systemd user unit (openchamber.service)
#   DEPLOY_LINK_REL   the stable entrypoint, relative to the state
#                     home (openchamber/start, mcpx/bin/mcpx)
#   DEPLOY_TARGET     the store path this flake's build of the
#                     service must end up behind the entrypoint
#   DEPLOY_HEALTH     openchamber | mcpx (which health check to run)
#
# What a deploy does, in order:
#
#   1. Validate the target (exists, a regular file, executable)
#      BEFORE touching
#      anything — the stable-entrypoints rule from
#      developing-today/code#14187: a bad target fails the deploy,
#      never the service.
#   2. Atomically repoint the stable entrypoint at the target (a
#      temporary symlink renamed over the old one), but only when it
#      does not already point there. The unit files are never
#      written — they stay Home Manager-owned.
#   3. Restart the unit when the entrypoint moved. When it did not
#      move, restart only if the service is not healthy (a deploy
#      must leave a healthy service behind, and restarting a healthy
#      one would reproduce the bounce-without-need the stable
#      entrypoints exist to prevent).
#   4. Health-check until the service answers or the retry budget
#      runs out. If a repointed service never becomes healthy — or
#      its initial restart fails outright (#2401) — roll the
#      entrypoint back to the previous target and restart again:
#      a failed deploy leaves the old build running, not a down
#      service.
#
#   0. Serialize against other deploys of the same entrypoint: a
#      per-link flock is taken before anything is read or touched
#      and held until exit, so `previous`, the repoint, the restart
#      and any rollback all happen under the same exclusion. A
#      contender fails closed immediately — it never races, and
#      never prints a healthy line for a build it did not deploy
#      (#2307).
#
# systemctl is deliberately NOT one of the app's runtime inputs: the
# deploy must talk to the host's user manager through the host's
# systemctl, not a store copy pinned by this flake. Every call to it
# is bounded by a deadline (run_systemctl below, #2268).
set -euo pipefail

name="${DEPLOY_NAME:?DEPLOY_NAME is set by the deploy app wrapper}"
unit="${DEPLOY_UNIT:?DEPLOY_UNIT is set by the deploy app wrapper}"
link_rel="${DEPLOY_LINK_REL:?DEPLOY_LINK_REL is set by the deploy app wrapper}"
target="${DEPLOY_TARGET:?DEPLOY_TARGET is set by the deploy app wrapper}"
health_kind="${DEPLOY_HEALTH:?DEPLOY_HEALTH is set by the deploy app wrapper}"

state_home="${XDG_STATE_HOME:-$HOME/.local/state}"
link="$state_home/$link_rel"
health_tries="${DEPLOY_HEALTH_TRIES:-60}"
health_delay="${DEPLOY_HEALTH_DELAY:-0.5}"
systemctl_bound="${DEPLOY_SYSTEMCTL_TIMEOUT:-5}"
health_timeout="${DEPLOY_HEALTH_TIMEOUT:-5}"

fail() {
  echo "$name: $*" >&2
  exit 1
}

# Validate the health-check retry budget before anything is touched:
# both values come purely from the ambient environment (the deploy-app
# wrapper never sets them), so a stray export must fail fast and name
# itself instead of silently zeroing the budget (TRIES=0/-5/abc makes
# wait_healthy run zero checks) or turning the paced wait into a tight
# busy loop (a bogus DELAY makes every sleep fail, suppressed at the
# wait_healthy call sites).
[[ "$health_tries" =~ ^[1-9][0-9]*$ ]] ||
  fail "invalid DEPLOY_HEALTH_TRIES: '$health_tries' (must be a positive integer)"
[[ "$health_delay" =~ ^([0-9]+(\.[0-9]*)?|\.[0-9]+)$ ]] ||
  fail "invalid DEPLOY_HEALTH_DELAY: '$health_delay' (must be a non-negative number)"

# Validate the timeout knobs the same way (#2339): both feed GNU
# timeout(1), which treats 0 as "no deadline" — a stray
# DEPLOY_SYSTEMCTL_TIMEOUT=0 silently restores the wedged-systemctl
# hang #2268 fixed — and exits 125 on a non-numeric value, which
# run_systemctl does not name (only 124/137 are), so every call reads
# as an unexplained failure. Positive number (fractions allowed, as
# for DELAY) or fail fast, naming the variable, before anything is
# touched. DEPLOY_HEALTH_TIMEOUT's consumer — the mcpx health probe
# deadline — lands with PR #2314; validate the ambient knob here, at
# startup, so it is already guarded the moment that code merges (the
# threat model is the same stray export as #2274).
[[ "$systemctl_bound" =~ ^([1-9][0-9]*(\.[0-9]+)?|0\.[0-9]*[1-9][0-9]*|\.[0-9]*[1-9][0-9]*)$ ]] ||
  fail "invalid DEPLOY_SYSTEMCTL_TIMEOUT: '$systemctl_bound' (must be a positive number)"
[[ "${DEPLOY_HEALTH_TIMEOUT:-5}" =~ ^([1-9][0-9]*(\.[0-9]+)?|0\.[0-9]*[1-9][0-9]*|\.[0-9]*[1-9][0-9]*)$ ]] ||
  fail "invalid DEPLOY_HEALTH_TIMEOUT: '${DEPLOY_HEALTH_TIMEOUT:-5}' (must be a positive number)"

# Refuse a non-store target unless the caller explicitly opts in
# (#2352): the deploy apps only ever build /nix/store targets
# (default.nix bakes the store path into the wrapper), so a
# DEPLOY_TARGET outside the store means the core was pointed at a
# throwaway path by hand — which is exactly how a 2026-11-28
# rehearsal repointed the live openchamber entrypoint into a
# /tmp/deploy-services-test.* fixture that was then deleted,
# leaving the service unable to start. The deploy-services test
# harness sets DEPLOY_ALLOW_NON_STORE_TARGET=1 for its fixtures.
[[ "$target" == /nix/store/* || "${DEPLOY_ALLOW_NON_STORE_TARGET:-0}" == "1" ]] ||
  fail "refusing non-store DEPLOY_TARGET: '$target' (the deploy apps only deploy /nix/store targets; set DEPLOY_ALLOW_NON_STORE_TARGET=1 to override)"

# OpenChamber preflight (#2352): a live opencode config carrying
# unresolved merge-conflict markers silently disables every route
# model defined after the markers — a 2026-11-28 stash pop left
# markers in ~/.config/opencode/opencode.jsonc and every scheduled
# OpenChamber task died instantly for a day while reporting success
# (developing-today/code#16546). Refuse the deploy before anything
# is touched; an absent config is fine.
if [[ "$health_kind" == "openchamber" ]]; then
  opencode_config="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/opencode.jsonc"
  if [[ -f "$opencode_config" ]] && grep -qE '^(<<<<<<<|>>>>>>>|=======$)' "$opencode_config"; then
    fail "refusing to deploy $unit: $opencode_config contains unresolved merge-conflict markers"
  fi
fi

# run_systemctl <args...>: every host systemctl call goes through
# here so each one carries a deadline (#2268). A wedged user manager
# must not hang the deploy forever: wait_healthy's retry budget only
# advances when health_check returns, and the restart sites have no
# budget at all. timeout(1) is coreutils — already a runtime input
# (default.nix) — and these apps only deploy the Linux systemd units,
# so it is always on hand here (unlike simple-rebuild.sh, which runs
# on stock macOS and polls by hand, #2101). A timeout (rc 124, or 137
# when the follow-up KILL was needed) is named on stderr and returned
# as a plain failure: a timed-out probe counts as unhealthy, and a
# timed-out restart fails the deploy.
run_systemctl() {
  local rc=0
  timeout --kill-after=1 "$systemctl_bound" systemctl --user "$@" || rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    echo "$name: systemctl --user $* timed out after ${systemctl_bound}s" >&2
    return 1
  fi
  return "$rc"
}

health_check() {
  case "$health_kind" in
    openchamber)
      # The managed serve answers on loopback; the triage probe for
      # epic #973 recorded HTTP 200 on the root path.
      curl -fsS -m 5 -o /dev/null "http://127.0.0.1:3000/" 2>/dev/null
      ;;
    mcpx)
      run_systemctl is-active --quiet "$unit" || return 1
      # The daemon's health is keyed by its config path (the socket
      # name derives from it), so ask through the very config the
      # unit itself was started with — read back from ExecStart —
      # rather than guessing a path that would name another socket.
      local exec_start config
      exec_start="$(run_systemctl show "$unit" -p ExecStart --value 2>/dev/null || true)"
      # ExecStart argv is space-separated text, so a config path
      # containing spaces arrives quoted (--config "/path with
      # spaces/..."). Parse that quoted form first and strip the
      # quotes; the bare [^ ;]* pattern would truncate the path at
      # its first space and point health at a nonexistent config.
      config="$(printf '%s' "$exec_start" | grep -o -- '--config "[^"]*"' | head -n 1 | sed 's/^--config "//; s/"$//' || true)"
      if [ -z "$config" ]; then
        config="$(printf '%s' "$exec_start" | grep -o -- '--config [^ ;]*' | head -n 1 | cut -d' ' -f2 || true)"
      fi
      if [ -z "$config" ]; then
        config="$HOME/.config/mcpx/config.json"
      fi
      # Bound the probe, like the openchamber branch's -m 5: a
      # wedged daemon that accepts the invocation but never answers
      # would otherwise hang this one call forever, wait_healthy's
      # retry budget would never advance, and the rollback path
      # would never run (#2258). The deploy target is Linux, so GNU
      # timeout is available; on expiry timeout exits non-zero and
      # the attempt simply counts as unhealthy. --kill-after gives
      # the deadline teeth (#2404): plain timeout sends only TERM,
      # so a probe that ignores TERM would still hang this call —
      # and with it the retry budget, the rollback, and the deploy
      # lock — forever. run_systemctl already bounds systemctl the
      # same way (#2268).
      timeout --kill-after=1 "$health_timeout" "$link" --config "$config" health >/dev/null 2>&1
      ;;
    *)
      echo "$name: unknown DEPLOY_HEALTH kind: $health_kind" >&2
      return 1
      ;;
  esac
}

wait_healthy() {
  local tries="$health_tries" announced=0
  while [ "$tries" -gt 0 ]; do
    if health_check; then
      return 0
    fi
    # Feedback, once per wait: with the default budget (60 tries x
    # 0.5s) a deploy can sit here for ~30s, and the rollback path
    # waits up to three times. Without this line a healthy-but-slow
    # start is indistinguishable from a hung deploy.
    if [ "$announced" -eq 0 ]; then
      echo "$name: waiting for $unit to become healthy (up to $health_tries checks)..."
      announced=1
    fi
    sleep "$health_delay"
    tries=$((tries - 1))
  done
  return 1
}

repoint() {
  # repoint <target>: atomically move the stable entrypoint.
  local to="$1" tmp
  mkdir -p "$(dirname "$link")"
  tmp="$link.tmp.$$"
  rm -f "$tmp"
  ln -s "$to" "$tmp"
  # -T (--no-target-directory): when the current entrypoint resolves
  # to a directory (a bad target that validation now refuses, but a
  # state a wedged entrypoint can already be in), plain `mv` would
  # move the temp symlink INTO that directory instead of replacing
  # the entrypoint - rollback would report success while restoring
  # nothing and littering <target>/entry.tmp.<pid> (#2287). -T makes
  # the rename replace the symlink itself, as rename(2) does.
  mv -Tf "$tmp" "$link"
}

restart() {
  run_systemctl restart "$unit" || fail "systemctl --user restart $unit failed"
}

# 0. Serialize concurrent deploys of this entrypoint (#2307). The
# lock is taken before `previous` is read below, so the rollback
# target is captured under the same exclusion that repoints and
# restarts. flock -n: a contender fails closed instead of queueing
# behind a ~30s health budget and then racing the winner's state.
# Fd 9 stays open for the process's whole life; the kernel releases
# the lock on any exit (including fail() and signals), so there is
# no stale-lock state to clean up.
command -v flock >/dev/null 2>&1 ||
  fail "flock not found: cannot serialize deploys of $unit"
mkdir -p "$(dirname "$link")"
lock_file="$link.lock"
exec 9>"$lock_file"
flock -n 9 ||
  fail "another deploy of $unit is already in progress (lock: $lock_file); not racing it"

# 1. Validate the target before touching anything.
[ -e "$target" ] || fail "target does not exist: $target"
# A directory passes -e and -x (searchable), so refuse anything that
# is not a regular file before the entrypoint can be pointed at it
# (#2287): a directory target bounces the service and wedges the
# entrypoint where rollback cannot restore it.
[ -f "$target" ] || fail "target is not a regular file: $target"
[ -x "$target" ] || fail "target is not executable: $target"
command -v systemctl >/dev/null 2>&1 ||
  fail "systemctl not found: these apps deploy the Linux systemd user units (on macOS the deploy path is \`just switch\`)"

previous=""
if [ -L "$link" ]; then
  previous="$(readlink "$link")"
elif [ -e "$link" ]; then
  fail "entrypoint exists but is not a symlink (its creation is Home Manager's): $link"
fi

# 2+3. Unchanged entrypoint: no repoint, no restart of a healthy
# service — the deploy is a health-verified no-op.
if [ "$previous" = "$target" ]; then
  echo "$name: $link already points at $target"
  if wait_healthy; then
    echo "$name: $unit is healthy on the current build; nothing to do"
    exit 0
  fi
  echo "$name: $unit is not healthy; restarting it on the current build"
  restart
  wait_healthy || fail "$unit did not become healthy after a restart on the current build"
  echo "$name: $unit is healthy after the restart"
  exit 0
fi

# 2. Repoint (this is also the first-deploy path: Home Manager owns
# first-time creation, but a missing link here is created the same
# validated, atomic way rather than failing a clean-state deploy).
repoint "$target"
echo "$name: $link -> $target"

# 3. Restart through the unit — never by writing unit files. A failed
# INITIAL restart takes the rollback path below instead of exiting
# through restart()/fail() (#2401): the entrypoint has already moved,
# so exiting here would leave the new (possibly broken) build
# installed and the service down — exactly what step 4's rollback
# guarantee exists to prevent. A restart that times out counts as
# failed: run_systemctl returns 1 for the deadline case too (#2268).
if ! run_systemctl restart "$unit"; then
  echo "$name: systemctl --user restart $unit failed on the new build $target" >&2
  if [ -n "$previous" ]; then
    repoint "$previous"
    if ! run_systemctl restart "$unit"; then
      fail "initial restart failed and the rollback restart also failed; the entrypoint is restored to $previous — investigate $unit"
    fi
    if wait_healthy; then
      fail "initial restart failed; rolled back to $previous and the service is healthy again; the new build was NOT deployed"
    fi
    fail "initial restart failed; rolled back to $previous but the service is still not healthy; investigate $unit"
  fi
  fail "systemctl --user restart $unit failed and there is no previous target to roll back to"
fi

# 4. Verify, and roll back if the new build does not come up.
if wait_healthy; then
  echo "$name: $unit is healthy on $target"
  exit 0
fi

echo "$name: $unit did not become healthy on $target" >&2
if [ -n "$previous" ]; then
  repoint "$previous"
  restart
  if wait_healthy; then
    fail "rolled back to $previous and the service is healthy again; the new build was NOT deployed"
  fi
  fail "rolled back to $previous but the service is still not healthy; investigate $unit"
fi
fail "$unit did not become healthy on $target and there is no previous target to roll back to"
