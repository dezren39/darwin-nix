#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# opencode-litestream-cli.sh -- safe wrapper around the pinned Litestream CLI.
#
# Safety invariants for `restore`:
# - Requires an explicit `-o PATH` output path (stock `litestream restore`
#   defaults to overwriting the original live database path).
# - Canonicalizes both output and live DB paths with stdlib Python (realpath +
#   normpath + casefold) so missing-parent traversals like
#   `$liveDir/missing/../opencode.db`, symlink aliases, macOS case-insensitive
#   APFS variants (`OPENCODE.DB`, `OPENCODE.DB-journal`), live group sidecars,
#   and descendants of `.opencode.db-litestream` / `opencode.db-litestream` are
#   ALL refused before any write.
# - Refuses existing outputs or existing SQLite sidecars at the output path.
# - Refuses `-force`, `-if-db-not-exists`, and `-if-replica-exists`.
# - Enforces `umask 077` so restored databases are created mode 0600, never 0644.
# - Passes `version`, `-h`, `--help`, `help`, and leading subcommand `-h`/`--help`
#   (only before `--` / first positional arg) through without `-config`.
#
# Environment seams (set by makeWrapper in opencode-db-protection.nix and
# overridable in isolated fixture tests):
#   OPENCODE_LITESTREAM_BIN     litestream binary (default: litestream on PATH)
#   OPENCODE_LITESTREAM_CONFIG  config path (required for config subcommands)
#   OPENCODE_LITESTREAM_PYTHON  python3 binary (default: python3 on PATH)
#   OPENCODE_DB_PATH            live DB path to protect (default ~/.local/share/opencode/opencode.db)
set -euo pipefail

prog="opencode-litestream"
litestream_bin="${OPENCODE_LITESTREAM_BIN:-litestream}"
litestream_cfg="${OPENCODE_LITESTREAM_CONFIG:-}"
python_bin="${OPENCODE_LITESTREAM_PYTHON:-python3}"
live_db="${OPENCODE_DB_PATH:-$HOME/.local/share/opencode/opencode.db}"

die() { echo "$prog: $*" >&2; exit 2; }

if [ $# -lt 1 ]; then
  echo "usage: $prog <litestream subcommand> [args...]" >&2
  exit 2
fi

sub="$1"
shift

# Help / version / non-config invocations: never inject -config.
case "$sub" in
  -h | --help | help | version)
    exec "$litestream_bin" "$sub" "$@"
    ;;
esac

# Leading subcommand help ONLY before `--` and before the first positional arg
# (Go's flag parser stops parsing flags at the first positional or `--`).
check_leading_help() {
  local args=("$@") i=0 a
  while [ "$i" -lt "${#args[@]}" ]; do
    a="${args[$i]}"
    case "$a" in
      --) return 1 ;;
      -h | --help) return 0 ;;
      -o | --o | -config | --config | -txid | --txid | -timestamp | --timestamp | -follow-interval | --follow-interval | -parallelism | --parallelism | -integrity-check | --integrity-check | -level | --level)
        i=$((i + 2))
        continue
        ;;
      -*) ;;
      *) return 1 ;;
    esac
    i=$((i + 1))
  done
  return 1
}

if check_leading_help "$@"; then
  exec "$litestream_bin" "$sub" "$@"
fi

check_restore_args() {
  local out_path="" has_config=0
  local args=("$@")
  local i=0 a
  while [ "$i" -lt "${#args[@]}" ]; do
    a="${args[$i]}"
    case "$a" in
      --) break ;;
      -force | --force | -force=* | --force=*)
        die "refusing forbidden flag '$a': restore must target a fresh path, never overwrite"
        ;;
      -if-db-not-exists | --if-db-not-exists | -if-db-not-exists=* | --if-db-not-exists=*)
        die "refusing forbidden flag '$a': verification restores must not silently succeed on an existing file"
        ;;
      -if-replica-exists | --if-replica-exists | -if-replica-exists=* | --if-replica-exists=*)
        die "refusing forbidden flag '$a': verification restores must not silently succeed when no replica exists"
        ;;
      -o | --o)
        if [ $((i + 1)) -ge "${#args[@]}" ] || [ -z "${args[$((i + 1))]}" ]; then
          die "-o requires a non-empty output path"
        fi
        out_path="${args[$((i + 1))]}"
        i=$((i + 2))
        continue
        ;;
      -o=* | --o=*)
        out_path="${a#*=}"
        [ -n "$out_path" ] || die "-o requires a non-empty output path"
        ;;
      -config | --config)
        has_config=1
        i=$((i + 2))
        continue
        ;;
      -config=* | --config=*)
        has_config=1
        ;;
    esac
    i=$((i + 1))
  done

  if [ -z "$out_path" ]; then
    die "restore requires an explicit -o PATH (refusing default in-place restore over the live database)"
  fi

  # Canonicalize with stdlib Python (realpath + normpath + casefold):
  # catches missing-parent traversals ($liveDir/missing/../opencode.db),
  # symlink aliases, macOS case-insensitive APFS collisions (OPENCODE.DB-journal),
  # live DB group sidecars, metadata-dir descendants, and existing outputs/sidecars.
  "$python_bin" -I - "$out_path" "$live_db" "$prog" <<'PY'
import os, sys

out_raw, live_raw, prog = sys.argv[1], sys.argv[2], sys.argv[3]

def die(msg: str) -> None:
    print(f"{prog}: {msg}", file=sys.stderr)
    sys.exit(2)

def canonical_variants(path: str) -> list[str]:
    # Preserve raw absolute syntax FIRST (no lexical '..' collapse) so realpath
    # follows the OS lookup semantics through symlinks before resolving '..'
    # (e.g. safe/portal -> protected/child, then safe/portal/../x aliases
    # protected/x). Keep a lexically normalized variant separately for the
    # conservative mkdir -p style (missing-parent) interpretation.
    raw_abs = path if os.path.isabs(path) else os.path.join(os.getcwd(), path)
    real_raw = os.path.realpath(raw_abs)
    norm_p = os.path.normpath(raw_abs)
    real_norm_p = os.path.realpath(norm_p)
    seen: list[str] = []
    for p in (raw_abs, real_raw, norm_p, real_norm_p):
        if p not in seen:
            seen.append(p)
    return seen

out_variants = canonical_variants(out_raw)
live_variants = canonical_variants(live_raw)

for ov in out_variants:
    ov_cf = ov.casefold()
    ov_dir_cf = os.path.dirname(ov).casefold()
    ov_base_cf = os.path.basename(ov).casefold()
    for lv in live_variants:
        lv_cf = lv.casefold()
        lv_dir_cf = os.path.dirname(lv).casefold()
        lv_base_cf = os.path.basename(lv).casefold()

        if ov_cf == lv_cf:
            die(f"refusing to restore onto the live database path ({lv})")

        # Protect live DB file group in live dir (case-insensitive for APFS safety).
        if ov_dir_cf == lv_dir_cf:
            if (
                ov_base_cf == lv_base_cf
                or ov_base_cf.startswith(lv_base_cf + "-")
                or ov_base_cf.startswith(lv_base_cf + ".")
                or ov_base_cf.startswith("." + lv_base_cf + "-")
                or ov_base_cf.startswith("." + lv_base_cf + ".")
            ):
                die(f"refusing to restore into the live database file group ({ov} matches {lv})")

        # Protect descendants of Litestream local metadata directories.
        for meta_name in (f"{lv_base_cf}-litestream", f".{lv_base_cf}-litestream"):
            meta_prefix = os.path.join(lv_dir_cf, meta_name)
            if ov_cf == meta_prefix or ov_cf.startswith(meta_prefix + os.sep):
                die(f"refusing to restore inside live Litestream metadata directory ({ov})")

# Refuse if the output path or any SQLite sidecar already exists (including symlinks).
checked: set[str] = set()
for base in [out_raw] + out_variants:
    for suffix in ("", "-wal", "-shm", "-journal"):
        cand = base + suffix
        if cand in checked:
            continue
        checked.add(cand)
        if os.path.lexists(cand):
            die(f"refusing to overwrite existing output or sidecar: {cand}")
PY

  # Private file mode (0600) for restored DBs, never world-readable 0644.
  umask 077
  if [ "$has_config" -eq 0 ] && [ -n "$litestream_cfg" ]; then
    exec "$litestream_bin" restore -config "$litestream_cfg" "$@"
  fi
  exec "$litestream_bin" restore "$@"
}

if [ "$sub" = "restore" ]; then
  check_restore_args "$@"
fi

# Other subcommands: inject -config unless caller passed one explicitly.
caller_config=0
for arg in "$@"; do
  case "$arg" in
    --) break ;;
    -config | --config | -config=* | --config=*) caller_config=1 ;;
  esac
done

if [ "$caller_config" -eq 0 ] && [ -n "$litestream_cfg" ]; then
  exec "$litestream_bin" "$sub" -config "$litestream_cfg" "$@"
fi
exec "$litestream_bin" "$sub" "$@"
