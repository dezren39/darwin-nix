#!/usr/bin/env bash
# Regression test for the opencode prune dry-run report (#659).
#
# #659: clean.sh's scratch sweep and opencode-db-backup-prune.sh both existed
# but nothing scheduled them, so the tmp store grew between manual runs. This
# test extracts the REAL report script from opencode-prune-report.nix, points
# its two tool paths at stubs, and drives it:
#   both succeed        -> exit 0, both commands invoked
#   clean.sh fails      -> exit nonzero, pruner still invoked (one failure
#                          does not hide the other pruner's report)
#   arguments           -> clean.sh gets --dry-run and --no-git-maintenance;
#                          neither command ever gets --apply or
#                          --prune-unknown-scratch (the no-deletion guarantee)
#   job definition      -> StartCalendarInterval present, RunAtLoad false,
#                          report log under ~/Library/Logs
#   real derivation     -> the tools directory rebuilt from the derivation's
#                          own cp/chmod lines carries git-discover-repos, and
#                          the REAL store-copied clean.sh in the report shape
#                          (--dry-run --no-git-maintenance) reaches the
#                          opencode scratch section and exits 0 (#1436: the
#                          stub cases cannot catch an incomplete derivation)
#
# Run: bash opencode-prune-report.test.sh (exit 0 = all passed)
set -u

cd "$(dirname "$0")" || exit 1
failures=0

check() { # $1 name, $2 condition-result (0 = pass)
  if [ "$2" -eq 0 ]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1"
    failures=$((failures + 1))
  fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/tools" "$work/home"

# Stubs stand in for the two real pruners; each records its argv.
printf '#!%s\n' "$(command -v bash)" > "$work/tools/clean.sh"
cat >> "$work/tools/clean.sh" <<'STUB'
echo "clean.sh $*" >> "$ARGS_LOG"
exit "${STUB_CLEAN_RC:-0}"
STUB

printf '#!%s\n' "$(command -v bash)" > "$work/tools/opencode-db-backup-prune.sh"
cat >> "$work/tools/opencode-db-backup-prune.sh" <<'STUB'
echo "opencode-db-backup-prune.sh $*" >> "$ARGS_LOG"
exit "${STUB_PRUNE_RC:-0}"
STUB

# Extract the report script body from the nix module.
python3 - "$work/report.sh" "$work/tools" <<'PYEOF'
import os, re, sys
out, tools = sys.argv[1], sys.argv[2]
src = open("opencode-prune-report.nix").read()
m = re.search(r'writeShellScript "opencode-prune-report" +\'\'\n(.*?)\n  \'\'', src, re.S)
if not m:
    sys.exit("could not extract report script from opencode-prune-report.nix")
body = m.group(1).replace("''${", "${")
# Nix indented strings strip the common leading indentation; the built
# script is de-indented, so extraction must do the same.
lines = body.split("\n")
indents = [len(l) - len(l.lstrip(" ")) for l in lines if l.strip()]
strip = min(indents) if indents else 0
body = "\n".join(l[strip:] if l.strip() else l for l in lines)
# Resolve the two nix interpolations the extraction cannot evaluate.
body = body.replace("${tools}", tools)
body = re.sub(r"\$\{pkgs\.bash\}/bin/bash", "bash", body)
open(out, "w").write(body + "\n")
PYEOF

run_report() { # rest = env assignments
  : > "$work/args"
  env HOME="$work/home" ARGS_LOG="$work/args" "$@" bash "$work/report.sh" > "$work/out" 2>&1
}

# --- both pruners succeed ---------------------------------------------------
run_report
rc=$?
check "report exits 0 when both pruners succeed" "$rc"
check "clean.sh invoked" "$([ "$(grep -c '^clean.sh ' "$work/args")" -ge 1 ]; echo $?)"
check "db backup pruner invoked" "$([ "$(grep -c '^opencode-db-backup-prune.sh ' "$work/args")" -ge 1 ]; echo $?)"
check "clean.sh given --dry-run" "$(grep -q '^clean.sh .*--dry-run' "$work/args"; echo $?)"
check "clean.sh given --no-git-maintenance" "$(grep -q '^clean.sh .*--no-git-maintenance' "$work/args"; echo $?)"
check "pruner given --db-dir" "$(grep -q '^opencode-db-backup-prune.sh .*--db-dir' "$work/args"; echo $?)"
check "no --apply anywhere" "$(! grep -q -- '--apply' "$work/args"; echo $?)"
check "no --prune-unknown-scratch anywhere" "$(! grep -q -- '--prune-unknown-scratch' "$work/args"; echo $?)"
check "report written to the log stream" "$(grep -q 'report complete (rc=0)' "$work/out"; echo $?)"

# --- clean.sh failing does not hide the pruner ------------------------------
run_report STUB_CLEAN_RC=1
rc=$?
check "report exits nonzero when clean.sh fails" "$([ "$rc" -ne 0 ]; echo $?)"
check "pruner still invoked after clean.sh failure" "$([ "$(grep -c '^opencode-db-backup-prune.sh ' "$work/args")" -ge 1 ]; echo $?)"
check "failure is reported in the log" "$(grep -q 'report complete (rc=1)' "$work/out"; echo $?)"

# --- the job definition itself ---------------------------------------------
check "StartCalendarInterval defined" "$(grep -q 'StartCalendarInterval' opencode-prune-report.nix; echo $?)"
check "RunAtLoad is false" "$(grep -q 'RunAtLoad = false;' opencode-prune-report.nix; echo $?)"
check "report log under Library/Logs" "$(grep -q 'Library/Logs/opencode-prune-report.log' opencode-prune-report.nix; echo $?)"
# launchd's default PATH (/usr/bin:/bin:/usr/sbin:/sbin) made every tool
# probe read "not installed" and resolved `#!/usr/bin/env bash` to macOS's
# Bash 3.2: the job must set its own PATH, with nix bash first.
check "job sets PATH with nix bash first" "$(grep -q 'PATH = "${pkgs.bash}/bin:' opencode-prune-report.nix; echo $?)"
# Comment lines legitimately mention --apply; only executable lines matter.
check "extracted report never passes --apply" "$(! grep -v '^[[:space:]]*#' "$work/report.sh" | grep -q -- '--apply'; echo $?)"

# --- the real tools derivation, not stubs ----------------------------------
# Rebuild the tools directory from the derivation's own cp/chmod lines in
# opencode-prune-report.nix, so this test tracks the derivation rather than
# a hand-maintained file list: if the derivation stops copying a sibling
# clean.sh needs, the store copy built here loses it too and the real run
# below fails exactly like the scheduled report did.
python3 - "$work/store-tools" <<'PYEOF'
import os, re, sys
out = sys.argv[1]
src = open("opencode-prune-report.nix").read()
m = re.search(r'runCommandLocal "opencode-prune-report-tools".*?\n  \'\';', src, re.S)
if not m:
    sys.exit("could not extract tools derivation from opencode-prune-report.nix")
block = m.group(0)
copies = re.findall(r"cp \$\{\./([^}]+)\} \$out/(\S+)", block)
if not copies:
    sys.exit("tools derivation has no cp lines")
for src_rel, dst_rel in copies:
    dst = os.path.join(out, dst_rel)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    with open(src_rel, "rb") as f:
        data = f.read()
    with open(dst, "wb") as f:
        f.write(data)
for chmod_line in re.findall(r"chmod \+x ([^\n]+)", block):
    for tok in chmod_line.split():
        if tok.startswith("$out/"):
            os.chmod(os.path.join(out, tok[5:]), 0o755)
PYEOF
check "tools derivation file list extracted" "$?"
[ -x "$work/store-tools/git-discover-repos" ]
check "store tools carry an executable git-discover-repos (#1436)" "$?"
# The nix build sandbox has no /usr/bin/env, so point the copied
# executables' shebangs at this bash for the direct exec below; a real
# store copy runs on a system where /usr/bin/env resolves normally.
for f in "$work/store-tools"/*; do
  if [ -f "$f" ] && head -1 "$f" | grep -q '^#!/usr/bin/env'; then
    sed -i "1s|^#!/usr/bin/env bash|#!$(command -v bash)|" "$f"
  fi
done
mkdir -p "$work/real-home/.local/share/opencode/tmp/opencode" "$work/real-home/Applications" "$work/var-folders"
# The store-copied script probes Homebrew through as_user even in dry-run
# mode. Nix's Darwin sandbox has no sudo, so provide a test-only shim that
# runs read-only commands as the current user and returns an empty cask list.
# The report test is about the copied script reaching its OpenCode section,
# not about this runner's Homebrew installation or identity setup.
mkdir -p "$work/test-bin"
printf '#!%s\n' "$(command -v bash)" > "$work/test-bin/sudo"
cat >> "$work/test-bin/sudo" <<'SUDO'
set -eu
if [ "${1:-}" = "-u" ]; then shift 2; fi
if [ "${1:-}" != "env" ]; then exit 64; fi
shift
while [ "$#" -gt 0 ] && [[ "$1" == *=* ]]; do export "$1"; shift; done
if [[ "${1:-}" == */brew ]] && [ "${2:-}" = "list" ] && [ "${3:-}" = "--cask" ]; then
  exit 0
fi
exec "$@"
SUDO
chmod +x "$work/test-bin/sudo"
# clean.sh runs commands directly when it is not root (no sudo at all), so
# the cask probe would reach the runner's real Homebrew, whose casks the
# sandbox cannot query. Point it at a brew stub with an empty cask list
# (CLEAN_BREW, a test seam like CLEAN_APPS_DIR).
printf '#!%s\ncase "$*" in --prefix) echo "%s" ;; "list --cask") : ;; *) exit 0 ;; esac\n' \
  "$(command -v bash)" "$work/test-brew" > "$work/test-bin/brew-stub"
chmod +x "$work/test-bin/brew-stub"
env PATH="$work/test-bin:$PATH" HOME="$work/real-home" VAR_FOLDERS_ROOT="$work/var-folders" CLEAN_APPS_DIR="$work/real-home/Applications" \
  CLEAN_BREW="$work/test-bin/brew-stub" bash "$work/store-tools/clean.sh" --dry-run --no-git-maintenance > "$work/real.out" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
  echo "real clean.sh output (exit $rc):" >&2
  sed 's/^/  /' "$work/real.out" >&2
fi
[ "$rc" -eq 0 ]; check "real store-copied clean.sh exits 0 in the report shape" "$?"
grep -q 'opencode scratch dirs' "$work/real.out"
check "real clean.sh reaches the opencode scratch section" "$?"

# --- the same report under macOS's own Bash 3.2 ------------------------------
# From 2026-12-03 to 2026-12-07 every scheduled report died at
# git-discover-repos ("bare_depth_args[@]: unbound variable": an empty
# array under `set -u`, which Bash 3.2 rejects) because the job's
# `#!/usr/bin/env bash` resolved to /bin/bash. Run the store copies with
# /bin/bash -- clean.sh as the interpreter's argument and git-discover-repos
# through a /bin/bash shebang -- where that is Bash 3 (macOS). Elsewhere, or
# when the sandbox hides /bin/bash, the leg is skipped and says so.
if [ -x /bin/bash ] && /bin/bash -c '[ "${BASH_VERSINFO[0]}" -eq 3 ]' 2>/dev/null; then
  mkdir -p "$work/store-tools-32"
  cp -R "$work/store-tools/." "$work/store-tools-32/"
  # Portable rewrite (no `sed -i`, which differs between GNU and BSD sed),
  # checked: a copy still on its old interpreter would test nothing.
  for f in "$work/store-tools-32"/*; do
    if [ -f "$f" ] && head -1 "$f" | grep -q '^#!.*bash'; then
      { printf '#!/bin/bash\n'; tail -n +2 "$f"; } > "$f.32" && cat "$f.32" > "$f" && rm -f "$f.32"
      [ "$(head -1 "$f")" = "#!/bin/bash" ] || check "shebang of ${f##*/} rewritten to /bin/bash" 1
    fi
  done
  # The failing expansion sits on the discovery path for an actual repo, so
  # this home holds one (an empty home never reaches it: the leg passed
  # against the broken git-discover-repos until the repo was added).
  mkdir -p "$work/home32/.local/share/opencode/tmp/opencode" "$work/home32/Applications" "$work/home32/git/r1"
  git -C "$work/home32/git/r1" init -q
  env PATH="$work/test-bin:$PATH" HOME="$work/home32" VAR_FOLDERS_ROOT="$work/var-folders" CLEAN_APPS_DIR="$work/home32/Applications" \
    CLEAN_BREW="$work/test-bin/brew-stub" /bin/bash "$work/store-tools-32/clean.sh" --dry-run --no-git-maintenance > "$work/real32.out" 2>&1
  rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "clean.sh under /bin/bash 3 (exit $rc):" >&2
    sed 's/^/  /' "$work/real32.out" >&2
  fi
  [ "$rc" -eq 0 ]; check "report shape exits 0 under /bin/bash 3" "$?"
  grep -q 'opencode scratch dirs' "$work/real32.out"
  check "report shape reaches the opencode scratch section under /bin/bash 3" "$?"
  grep -q '1 repos, 0 worktrees' "$work/real32.out"
  check "discovery under /bin/bash 3 found the fixture repo" "$?"
else
  echo "skip: no Bash 3 at /bin/bash here (the macOS-only leg)"
fi

echo
if [ "$failures" -eq 0 ]; then
  echo "all checks passed"
  exit 0
fi
echo "$failures check(s) failed"
exit 1
