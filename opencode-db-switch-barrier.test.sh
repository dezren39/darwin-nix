#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Fixture test for the durable OpenCode backup-job switch barrier:
#   - opencode-db-pause-wrapper.sh (fail-closed entry wrapper)
#   - opencode-db-switch-barrier.py (pause / resume / verify-core / status)
#   - opencode-db-protection.nix (evaluated activation hooks, canonical 3 plist
#     bundle, and closure retention even under userLaunchAgents.*.enable = false)
#
# Drives the REAL wrapper and manager against stubbed OS tools (launchctl, ps,
# lsof, sysctl) and a REAL local loopback HTTP server implementing HTTP Basic
# auth on GET /api/info, recording an independent literal timeline log.
#
# Run: env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT ./opencode-db-switch-barrier.test.sh
# It is run by the flake check `opencode-db-backup-barrier-tests`.
set -u

unset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT

cd "$(dirname "$0")" || exit

# shellcheck source=lib/test-harness.sh
. ./lib/test-harness.sh
harness_init || exit 1
export XDG_CONFIG_DIRS="$HARNESS_ROOT/xdg/config-dirs"
export XDG_DATA_DIRS="$HARNESS_ROOT/xdg/data-dirs"
mkdir -p "$XDG_CONFIG_DIRS" "$XDG_DATA_DIRS"

failures=0
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }
ok() { echo "ok: $1"; }

WORK="$HARNESS_ROOT/work"
mkdir -p "$WORK"
BG_PIDS=""
cleanup() {
  for p in $BG_PIDS; do
    kill -KILL "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  chmod -R u+rwx "$WORK" 2>/dev/null || true
  rm -rf "$WORK" "$HARNESS_ROOT"
}
trap cleanup EXIT

PYTHON3="$(command -v python3)"
BASH_BIN="$(command -v bash)"
WRAPPER="${EVAL_PAUSE_WRAPPER:-$PWD/opencode-db-pause-wrapper.sh}"
SOURCE_WRAPPER="$PWD/opencode-db-pause-wrapper.sh"
MANAGER_SCRIPT="$PWD/opencode-db-switch-barrier.py"
MANAGER_BIN="${EVAL_BARRIER_MANAGER:-}"

run_manager() {
  if [ -n "$MANAGER_BIN" ] && [ -x "$MANAGER_BIN" ]; then
    out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
      "$@" "$MANAGER_BIN" "${MGR_ARGS[@]}" 2>&1)"
  else
    out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
      "$@" "$PYTHON3" -I "$MANAGER_SCRIPT" "${MGR_ARGS[@]}" 2>&1)"
  fi
  rc=$?
}

# --- 0. Real Nix evaluated module & closure proof (in Nix sandbox check) -----
if [ -n "${EVAL_BARRIER_JSON:-}" ] && [ -f "$EVAL_BARRIER_JSON" ]; then
  if "$PYTHON3" -I - "$EVAL_BARRIER_JSON" "${EVAL_DISABLED_CLOSURE_GRAPH:-}" <<'PY'
import json, os, sys
ev = json.load(open(sys.argv[1], encoding="utf-8"))
graph_path = sys.argv[2]

assert "opencode-litestream" not in ev["agents"], f"LTX must stay default OFF: {ev['agents']}"
for name in ("opencode-db-guard-watch", "opencode-db-backup-hourly", "opencode-db-offsite"):
    assert name in ev["agents"], f"missing managed agent {name}"

# Verify preActivation pause hook runs as primary user via launchctl asuser + sudo -H -u.
pre = ev["pre_activation"]
assert "opencode-db-switch-barrier pause --source nix-preActivation" in pre, pre
assert "launchctl asuser" in pre and "sudo -H -u" in pre, pre

# Verify HM resume hook is ordered after openchamberDeploy and passes --skip-if-deferred.
assert "openchamberDeploy" in ev["hm_resume_after"], ev["hm_resume_after"]
assert "opencode-db-switch-barrier resume --skip-if-deferred" in ev["hm_resume_text"], ev["hm_resume_text"]

# Verify all 3 canonical plists exist in the bundle and invoke opencode-db-pause-wrapper.
bundle = ev["plist_bundle"]
manifest = json.load(open(os.path.join(bundle, "manifest.json"), encoding="utf-8"))
expected_labels = [
    "org.nixos.opencode-db-guard-watch",
    "org.nixos.opencode-db-backup-hourly",
    "org.nixos.opencode-db-offsite",
]
assert manifest["labels"] == expected_labels, manifest
for label in expected_labels:
    p = os.path.join(bundle, "plists", f"{label}.plist")
    assert os.path.isfile(p) and not os.path.islink(p), p
    txt = open(p, encoding="utf-8").read()
    assert "opencode-db-pause-wrapper" in txt, f"{label} plist missing pause wrapper"
    src_link = os.path.join(bundle, "plists", f"{label}.plist.source")
    assert os.path.islink(src_link) and os.path.isfile(src_link), src_link

# Verify closure retention EVEN WHEN environment.userLaunchAgents.<label>.plist.enable = false!
assert ev["disabled_user_launch_agents_enabled_count"] == 0, ev["disabled_user_launch_agents_enabled_count"]
assert graph_path and os.path.isfile(graph_path), f"missing closure graph {graph_path}"
graph_text = open(graph_path, encoding="utf-8").read()
for label in expected_labels:
    src_path = ev["disabled_canonical_sources"][label]
    assert src_path in graph_text, f"canonical plist source {src_path} missing from closure under enable=false"
for marker in (
    "opencode-db-pause-wrapper",
    "opencode-db-guard",
    "opencode-db-snapshot",
    "opencode-db-backup-hourly",
    "opencode-db-offsite",
    "opencode-db-backup-plists",
):
    assert marker in graph_text, f"command/bundle closure {marker} missing under enable=false"
PY
  then
    ok "Nix eval & closure proof: preActivation pause, HM resume after openchamberDeploy, LTX default OFF, all 3 canonical plists + command closures rooted even with userLaunchAgents.*.enable=false"
  else
    fail "Nix eval & closure proof failed"
  fi
fi

# --- Harness: stubbed OS boundary + real loopback HTTP /api/info server ------
SIM="$WORK/sim"
mkdir -p "$SIM/bin" "$SIM/state" "$SIM/la" "$SIM/bundle/plists" "$SIM/ctl" "$SIM/store/web" "$SIM/dbdir" "$SIM/core-v1/bin" "$SIM/core-v2/bin"
chmod 700 "$SIM/ctl"
SIM_DB="$SIM/dbdir/opencode.db"

# Pin the checked-in wrapper's source contract even when this suite is running
# inside the Nix check, which normally points WRAPPER at the packaged copy.
# Invoke the source with the known Bash binary because the Nix Linux sandbox
# does not provide the /usr/bin/env path used by its portable shebang. A
# private barrier dir is accepted and runs the command; adding PAUSED blocks
# it before the command can touch the database.
SOURCE_STATE="$SIM/direct-source-barrier"
SOURCE_EVENTS="$SIM/direct-source-events"
mkdir -p "$SOURCE_STATE"
chmod 700 "$SOURCE_STATE"
OPENCODE_DB_BARRIER_STATE="$SOURCE_STATE" "$BASH_BIN" "$SOURCE_WRAPPER" sh -c 'printf "DIRECT_SOURCE_OPEN\n" >>"$1"' sh "$SOURCE_EVENTS" >/dev/null 2>&1
source_open_rc=$?
[ "$source_open_rc" -eq 0 ] && grep -q '^DIRECT_SOURCE_OPEN$' "$SOURCE_EVENTS" \
  && ok "direct source wrapper: valid unpaused barrier executes the command" \
  || fail "direct source wrapper did not execute an unpaused command (rc=$source_open_rc)"
: >"$SOURCE_EVENTS"
: >"$SOURCE_STATE/PAUSED"
OPENCODE_DB_BARRIER_STATE="$SOURCE_STATE" "$BASH_BIN" "$SOURCE_WRAPPER" sh -c 'printf "DIRECT_SOURCE_OPEN\n" >>"$1"' sh "$SOURCE_EVENTS" >/dev/null 2>&1
source_paused_rc=$?
[ "$source_paused_rc" -eq 0 ] && ! grep -q '^DIRECT_SOURCE_OPEN$' "$SOURCE_EVENTS" \
  && ok "direct source wrapper: PAUSED marker blocks the command" \
  || fail "direct source wrapper did not block a paused command (rc=$source_paused_rc)"
# A barrier parent that exists as a regular file (#2760): the state dir
# can never exist under it, so the wrapper must fail closed per its
# contract instead of skipping every guard and running the command.
BAD_PARENT="$SIM/bad-barrier-parent"
printf 'not a directory\n' >"$BAD_PARENT"
: >"$SOURCE_EVENTS"
OPENCODE_DB_BARRIER_STATE="$BAD_PARENT/deploy-control" "$BASH_BIN" "$SOURCE_WRAPPER" sh -c 'printf "DIRECT_SOURCE_OPEN\n" >>"$1"' sh "$SOURCE_EVENTS" >"$SIM/bad-parent-out" 2>&1
bad_parent_rc=$?
[ "$bad_parent_rc" -eq 0 ] && ! grep -q '^DIRECT_SOURCE_OPEN$' "$SOURCE_EVENTS" && grep -q 'barrier parent' "$SIM/bad-parent-out" \
  && ok "direct source wrapper: non-directory barrier parent fails closed" \
  || fail "direct source wrapper ran under a non-directory barrier parent (rc=$bad_parent_rc)"
if [ -n "${EVAL_PAUSE_WRAPPER:-}" ]; then
  if grep -qF '@coreutils@' "$EVAL_PAUSE_WRAPPER" \
      || ! grep -qF '/nix/store/' "$EVAL_PAUSE_WRAPPER" \
      || ! grep -qF '/bin/date' "$EVAL_PAUSE_WRAPPER" \
      || ! grep -qF '/bin/ls' "$EVAL_PAUSE_WRAPPER"; then
    fail "packaged pause wrapper must use substituted Nix store-path date and ls"
  else
    ok "packaged pause wrapper uses substituted Nix store-path date and ls"
  fi
fi

printf 'sqlite-fixture-bytes' >"$SIM_DB"
printf '#!%s\nexit 0\n' "$BASH_BIN" >"$SIM/core-v1/bin/opencode"
printf '#!%s\nexit 0\n' "$BASH_BIN" >"$SIM/core-v2/bin/opencode"
chmod +x "$SIM/core-v1/bin/opencode" "$SIM/core-v2/bin/opencode"
ln -sfn "$SIM/core-v2/bin/opencode" "$SIM/opencode-link"

for lbl in org.nixos.opencode-db-guard-watch org.nixos.opencode-db-backup-hourly org.nixos.opencode-db-offsite; do
  printf '<plist><string>%s</string></plist>\n' "$lbl" >"$SIM/bundle/plists/$lbl.plist"
done

EVENTS="$SIM/events.log"
STATE_JSON="$SIM/os-state.json"
BOOT_UUID="11111111-2222-3333-4444-555555555555"
CORE_SECRET="super-secret-core-pw-do-not-leak-987654321"
CORE_LSTART="Tue Dec 15 10:00:00 2026"
WORKER_LSTART="Tue Dec 15 09:55:00 2026"
MY_UID="$(id -u)"

# Start a REAL local loopback HTTP server simulating Core's /api/info with Basic auth.
SERVER_CFG="$SIM/http-cfg.json"
SERVER_PORT_FILE="$SIM/http-port"
cat >"$SERVER_CFG" <<EOF
{"pid": 2002, "version": "2.4.4+old0000", "password": "$CORE_SECRET", "require_auth": true}
EOF

"$PYTHON3" -I - "$SERVER_CFG" "$SERVER_PORT_FILE" "$EVENTS" <<'PY' &
import base64, http.server, json, sys

cfg_path, port_file, ev_log = sys.argv[1:4]

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        cfg = json.load(open(cfg_path, encoding="utf-8"))
        if self.path != "/api/info":
            self.send_response(404); self.end_headers(); return
        auth = self.headers.get("Authorization", "")
        expected = "Basic " + base64.b64encode(f"opencode:{cfg['password']}".encode()).decode()
        if cfg.get("require_auth", True) and auth != expected:
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="Secure Area"')
            self.end_headers()
            return
        with open(ev_log, "a", encoding="utf-8") as fh:
            fh.write(f"CORE_API_INFO_OK pid={cfg['pid']} version={cfg['version']}\n")
        body = json.dumps({"pid": cfg["pid"], "version": cfg["version"], "urls": [], "paths": {"tmp": "/tmp"}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
open(port_file, "w", encoding="utf-8").write(str(srv.server_address[1]))
srv.serve_forever()
PY
HTTP_PID=$!
BG_PIDS="$BG_PIDS $HTTP_PID"
for _ in $(seq 1 100); do [ -s "$SERVER_PORT_FILE" ] && break; sleep 0.05; done
CORE_PORT="$(cat "$SERVER_PORT_FILE")"
[ -n "$CORE_PORT" ] || fail "fixture HTTP server did not start"

# Stub launchctl backed by $STATE_JSON + recording literal events in $EVENTS.
cat >"$SIM/bin/launchctl" <<EOF
#!$BASH_BIN
exec "$PYTHON3" -I - "$STATE_JSON" "$EVENTS" "\$@" <<'PY'
import json, os, sys
st_path, ev_path = sys.argv[1], sys.argv[2]
args = sys.argv[3:]
st = json.load(open(st_path, encoding="utf-8"))
sub = args[0] if args else ""

def log(line):
    with open(ev_path, "a", encoding="utf-8") as fh:
        fh.write(line + "\n")

def save():
    json.dump(st, open(st_path, "w", encoding="utf-8"))

if sub == "print":
    target = args[1]
    label = target.split("/", 2)[-1]
    job = st["jobs"].get(label)
    if not job or not job.get("loaded"):
        sys.stderr.write("Could not find service\n")
        sys.exit(113)
    print(f"gui/502/{label} = {{")
    print(f"\tstate = {job.get('state', 'waiting')}")
    if job.get("pid"):
        print(f"\tpid = {job['pid']}")
    print("}")
    sys.exit(0)
elif sub == "print-disabled":
    print("disabled services = {")
    for lbl, val in st.get("disabled", {}).items():
        print(f'\t"{lbl}" => {"disabled" if val else "enabled"}')
    print("}")
    sys.exit(0)
elif sub == "bootout":
    label = args[1].split("/", 2)[-1]
    log(f"BOOTOUT {label}")
    if label in st.get("fail_bootout", []):
        sys.stderr.write("simulated bootout failure\n")
        sys.exit(5)
    job = st["jobs"].get(label)
    if not job or not job.get("loaded"):
        sys.stderr.write("Could not find service\n")
        sys.exit(113)
    job["loaded"] = False
    job["state"] = "stopped"
    pid = job.pop("pid", None)
    if not st.get("keep_workers_after_bootout", False) and pid:
        # Remove job worker & its descendants from simulated ps + db holders.
        drop = {pid}
        changed = True
        while changed:
            changed = False
            for p in list(st["procs"]):
                if p["ppid"] in drop and p["pid"] not in drop:
                    drop.add(p["pid"]); changed = True
        st["procs"] = [p for p in st["procs"] if p["pid"] not in drop]
        st["db_holders"] = [h for h in st["db_holders"] if h not in drop]
        log(f"WORKERS_GONE {label} pids={sorted(drop)}")
    save()
    sys.exit(0)
elif sub == "bootstrap":
    plist = args[2]
    label = os.path.basename(plist).removesuffix(".plist")
    log(f"JOB_BOOTSTRAP {label}")
    if label in st.get("fail_bootstrap", []):
        sys.stderr.write("simulated bootstrap failure\n")
        sys.exit(5)
    st["jobs"].setdefault(label, {})["loaded"] = True
    st["jobs"][label]["state"] = "waiting"
    save()
    sys.exit(0)
elif sub == "disable":
    label = args[1].split("/", 2)[-1]
    log(f"DISABLE {label}")
    st.setdefault("disabled", {})[label] = True
    save()
    sys.exit(0)
elif sub == "asuser":
    log(f"LAUNCHCTL_ASUSER {args[1]}")
    os.execvp(args[2], args[2:])
elif sub == "kickstart":
    label = args[1].split("/", 2)[-1]
    log(f"KICKSTART {label}")
    sys.exit(0)
sys.stderr.write(f"unsupported launchctl args: {args}\n")
sys.exit(2)
PY
EOF

cat >"$SIM/bin/ps" <<EOF
#!$BASH_BIN
exec "$PYTHON3" -I - "$STATE_JSON" "\$@" <<'PY'
import json, sys
st = json.load(open(sys.argv[1], encoding="utf-8"))
args = sys.argv[2:]
pid_filter = None
if "-p" in args:
    pid_filter = int(args[args.index("-p") + 1])
found = False
for p in st["procs"]:
    if pid_filter is not None and p["pid"] != pid_filter:
        continue
    found = True
    print(f"{p['pid']} {p['ppid']} {p['uid']} {p['lstart']} {p['args']}")
sys.exit(0 if (pid_filter is None or found) else 1)
PY
EOF

cat >"$SIM/bin/lsof" <<EOF
#!$BASH_BIN
exec "$PYTHON3" -I - "$STATE_JSON" "\$@" <<'PY'
import json, sys
st = json.load(open(sys.argv[1], encoding="utf-8"))
args = sys.argv[2:]
if "--" in args:
    pids = st.get("db_holders", [])
else:
    port = None
    pid_filter = None
    for a in args:
        if a.startswith("-iTCP:"):
            port = int(a.split(":", 1)[1])
    if "-p" in args:
        pid_filter = int(args[args.index("-p") + 1])
    pids = list(st.get("port_listeners", {}).get(str(port), []))
    if pid_filter is not None:
        pids = [p for p in pids if p == pid_filter]
for p in pids:
    print(p)
sys.exit(0 if pids else 1)
PY
EOF

cat >"$SIM/bin/sysctl" <<EOF
#!$BASH_BIN
echo "$BOOT_UUID"
EOF

chmod +x "$SIM/bin/launchctl" "$SIM/bin/ps" "$SIM/bin/lsof" "$SIM/bin/sysctl"

# Payload stub that logs DB_PAYLOAD_OPEN if the pause wrapper ever lets it run!
cat >"$SIM/bin/fake-db-job" <<EOF
#!$BASH_BIN
echo "DB_PAYLOAD_OPEN \$*" >>"$EVENTS"
EOF
chmod +x "$SIM/bin/fake-db-job"

write_store() { # pid port binary state
  cat >"$SIM/store/store.json" <<EOF
{
  "schema_version": 2,
  "generations": [
    {
      "generation_id": 2,
      "pid": $1,
      "port": $2,
      "binary": "$3",
      "args": ["serve", "--hostname", "127.0.0.1", "--port", "$2"],
      "fingerprint": "abc",
      "state": "$4",
      "started_at": "2026-12-15T10:00:00Z",
      "ended_at": null,
      "password": "$CORE_SECRET"
    }
  ],
  "handoffs": []
}
EOF
}

write_owner() { # pid lstart bootid host
  cat >"$SIM_DB.owner.json" <<EOF
{
  "token": "tok-live-1",
  "host": "$4",
  "pid": $1,
  "url": "http://127.0.0.1:$CORE_PORT",
  "continuity": "core",
  "identity": {"bootId": "$3", "startTime": "$2"}
}
EOF
}

write_registry() { # core_pid owner_pid core_lstart owner_lstart
  # OpenChamber scopes its registry by runtime (managed-process-registry.ts:
  # path.join(dataDir, 'managed-opencode', scope)); the launchd server is "web".
  cat >"$SIM/store/web/$1.json" <<EOF
{
  "pid": $1,
  "ownerPid": $2,
  "startTime": "$3",
  "ownerStartTime": "$4"
}
EOF
}

# Loaded-image helper seam (#2582): scenario pids are fixture stubs, so on
# Darwin the manager's native libproc.proc_pidpath raises ESRCH for them
# (flake run 51592984908). Route every scenario run through the explicit
# OPENCODE_BARRIER_PIDPATH helper, deriving the loaded image from the same
# stubbed OS state the ps stub serves; an unknown pid exits nonzero, which
# the manager treats as unreadable identity (fail-closed), matching ESRCH.
cat >"$SIM/bin/pidpath" <<EOF
#!$PYTHON3
import json, sys
pid = int(sys.argv[1])
st = json.load(open("$STATE_JSON"))
for proc in st.get("procs", []):
    if proc.get("pid") == pid:
        print(proc["args"].split()[0])
        sys.exit(0)
sys.exit(1)
EOF
chmod +x "$SIM/bin/pidpath"

base_env() {
  echo \
    OPENCODE_BARRIER_PIDPATH="$SIM/bin/pidpath" \
    OPENCODE_DB_BARRIER_STATE="$SIM/barrier-state" \
    OPENCODE_DB_PATH="$SIM_DB" \
    OPENCODE_BARRIER_MANAGED_STORE="$SIM/store/store.json" \
    OPENCODE_BARRIER_DEPLOY_CONTROL_DIR="$SIM/ctl" \
    OPENCODE_BARRIER_OPENCODE_LINK="$SIM/opencode-link" \
    OPENCODE_BARRIER_LAUNCH_AGENTS_DIR="$SIM/la" \
    OPENCODE_BARRIER_PLIST_BUNDLE="$SIM/bundle" \
    OPENCODE_BARRIER_EXPECTED_CORE_WRAPPER="$SIM/core-v2/bin/opencode" \
    OPENCODE_BARRIER_EXPECTED_CORE_EXECUTABLE="$SIM/core-v2/bin/opencode" \
    OPENCODE_BARRIER_EXPECTED_CORE_VERSION="2.4.4+new1111" \
    OPENCODE_BARRIER_REQUIRE_OWNER_SIDECAR="1" \
    OPENCODE_BARRIER_EXPECT_LTX_OFF="1" \
    OPENCODE_BARRIER_LAUNCHCTL="$SIM/bin/launchctl" \
    OPENCODE_BARRIER_PS="$SIM/bin/ps" \
    OPENCODE_BARRIER_LSOF="$SIM/bin/lsof" \
    OPENCODE_BARRIER_SYSCTL="$SIM/bin/sysctl" \
    OPENCODE_BARRIER_HOSTNAME_OVERRIDE="testhost.local" \
    OPENCODE_BARRIER_UID_OVERRIDE="$MY_UID"
}

init_ordinary_state() {
  rm -rf "$SIM/barrier-state" "$SIM/la"/* "$SIM/ctl"/* "$SIM_DB.owner.json" "$SIM/store/web"/[0-9]*.json
  : >"$EVENTS"
  cp "$SIM/bundle/plists/org.nixos.opencode-db-guard-watch.plist" "$SIM/la/"
  cp "$SIM/bundle/plists/org.nixos.opencode-db-backup-hourly.plist" "$SIM/la/"
  cat >"$STATE_JSON" <<EOF
{
  "jobs": {
    "org.nixos.openchamber": {"loaded": true, "state": "running", "pid": 1001},
    "org.nixos.opencode-db-guard-watch": {"loaded": true, "state": "running", "pid": 3001},
    "org.nixos.opencode-db-backup-hourly": {"loaded": true, "state": "waiting"},
    "org.nixos.opencode-db-offsite": {"loaded": false, "state": "stopped"}
  },
  "disabled": {
    "org.nixos.opencode-db-guard-watch": false,
    "org.nixos.opencode-db-backup-hourly": false,
    "org.nixos.opencode-db-offsite": true
  },
  "procs": [
    {"pid": 1001, "ppid": 1, "uid": $MY_UID, "lstart": "$CORE_LSTART", "args": "/nix/store/x-openchamber/bin/openchamber serve --foreground"},
    {"pid": 2001, "ppid": 1001, "uid": $MY_UID, "lstart": "$CORE_LSTART", "args": "$SIM/core-v1/bin/opencode serve --hostname 127.0.0.1 --port $CORE_PORT"},
    {"pid": 3001, "ppid": 1, "uid": $MY_UID, "lstart": "$WORKER_LSTART", "args": "bash opencode-db-guard.sh check"},
    {"pid": 3002, "ppid": 3001, "uid": $MY_UID, "lstart": "$WORKER_LSTART", "args": "sqlite3 -readonly $SIM_DB"}
  ],
  "db_holders": [2001, 3002],
  "port_listeners": {"3000": [1001], "$CORE_PORT": [2001]}
}
EOF
  write_store 2001 "$CORE_PORT" "$SIM/core-v1/bin/opencode" active
  cat >"$SERVER_CFG" <<EOF
{"pid": 2001, "version": "2.4.4+old0000", "password": "$CORE_SECRET", "require_auth": true}
EOF
}

# === 1. Full ordinary switch timeline (PAUSE -> load -w skip -> old Core refused -> new Core verified -> resume)
init_ordinary_state
MGR_ARGS=(pause --source nix-preActivation --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "ordinary switch: preActivation pause succeeded, marker written, workers/holders drained" \
  || fail "ordinary pause rc=$rc: $out"
echo "APP_STOP" >>"$EVENTS"

# Simulate nix-darwin userLaunchd `load -w` on changed guard-watch plist AND interval launch of backup-hourly:
# both invoke the REAL opencode-db-pause-wrapper.sh while PAUSED is present!
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["jobs"]["org.nixos.opencode-db-guard-watch"]["loaded"] = True
st["jobs"]["org.nixos.opencode-db-guard-watch"]["state"] = "waiting"
json.dump(st, open(sys.argv[1], "w"))
PY
OPENCODE_DB_BARRIER_STATE="$SIM/barrier-state" "$WRAPPER" "$SIM/bin/fake-db-job" guard-watch-load-w >/dev/null 2>&1
w1_rc=$?
OPENCODE_DB_BARRIER_STATE="$SIM/barrier-state" "$WRAPPER" "$SIM/bin/fake-db-job" backup-hourly-interval >/dev/null 2>&1
w2_rc=$?
[ "$w1_rc" -eq 0 ] && [ "$w2_rc" -eq 0 ] && ! grep -q 'DB_PAYLOAD_OPEN' "$EVENTS" \
  && ok "during restart: load -w and interval fires hit real pause wrapper with ZERO DB payload opens" \
  || fail "wrapper during pause leaked DB open: w1=$w1_rc w2=$w2_rc events=$(cat "$EVENTS")"

# Old Core v1 still running/healthy -> resume MUST REFUSE (stale Core must never pass)!
MGR_ARGS=(resume --skip-if-deferred --wait-seconds 1)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "stale old Core (v1) refused on resume; PAUSED marker retained" \
  || fail "old Core wrongly passed resume rc=$rc: $out"

# Switch to NEW SELECTED Core v2 (matching executable, version, sole DB owner, owner.json, auth /api/info).
"$PYTHON3" -I - "$STATE_JSON" "$MY_UID" "$CORE_LSTART" "$SIM/core-v2/bin/opencode" "$CORE_PORT" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
uid, lstart, exe, port = int(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5])
st["procs"] = [
    {"pid": 1001, "ppid": 1, "uid": uid, "lstart": lstart, "args": "/nix/store/x-openchamber/bin/openchamber serve --foreground"},
    {"pid": 2002, "ppid": 1001, "uid": uid, "lstart": lstart, "args": f"{exe} serve --hostname 127.0.0.1 --port {port}"},
]
st["db_holders"] = [2002]
st["port_listeners"] = {"3000": [1001], str(port): [2002]}
json.dump(st, open(sys.argv[1], "w"))
PY
write_store 2002 "$CORE_PORT" "$SIM/core-v2/bin/opencode" active
write_owner 2002 "$CORE_LSTART" "$BOOT_UUID" "testhost.local"
cat >"$SERVER_CFG" <<EOF
{"pid": 2002, "version": "2.4.4+new1111", "password": "$CORE_SECRET", "require_auth": true}
EOF

MGR_ARGS=(resume --skip-if-deferred --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] && [ ! -e "$SIM/barrier-state/PAUSED" ] \
  && ok "new selected Core v2 proved healthy (auth /api/info + build + PID/lstart/ancestry + sole DB owner + owner.json); jobs resumed and PAUSED cleared" \
  || fail "new Core v2 resume failed rc=$rc: $out"

# Verify credential hygiene: secret NEVER leaked into stdout/stderr or event log!
if printf '%s' "$out" | grep -qF "$CORE_SECRET" || grep -qF "$CORE_SECRET" "$EVENTS"; then
  fail "Core password leaked into output or event log!"
else
  ok "credential hygiene: Core password stayed strictly in RAM/header (zero leaks)"
fi

# Verify literal event order + no duplicate bootstrap of already-reloaded guard-watch + disabled offsite skipped + guard-watch kickstarted only!
if "$PYTHON3" -I - "$EVENTS" <<'PY'
import sys
lines = [l.strip() for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
def idx(prefix):
    for i, l in enumerate(lines):
        if l.startswith(prefix):
            return i
    raise AssertionError(f"missing event {prefix!r} in {lines}")

i_bootout = idx("BOOTOUT org.nixos.opencode-db-guard-watch")
i_gone = idx("WORKERS_GONE org.nixos.opencode-db-guard-watch")
i_stop = idx("APP_STOP")
i_api = idx("CORE_API_INFO_OK pid=2002 version=2.4.4+new1111")
i_bs_hourly = idx("JOB_BOOTSTRAP org.nixos.opencode-db-backup-hourly")
i_ks_gw = idx("KICKSTART org.nixos.opencode-db-guard-watch")

assert i_bootout < i_gone < i_stop < i_api < i_bs_hourly < i_ks_gw, lines
assert not any("DB_PAYLOAD_OPEN" in l for l in lines), f"DB payload ran during pause: {lines}"
assert not any(l == "JOB_BOOTSTRAP org.nixos.opencode-db-guard-watch" for l in lines), f"duplicate bootstrap of guard-watch: {lines}"
assert not any("org.nixos.opencode-db-offsite" in l and ("JOB_BOOTSTRAP" in l or "KICKSTART" in l) for l in lines), f"disabled offsite wrongly restored: {lines}"
assert not any(l == "KICKSTART org.nixos.opencode-db-backup-hourly" for l in lines), f"hourly backup unexpectedly forced: {lines}"
PY
then
  ok "literal timeline order verified: BOOTOUT < WORKERS_GONE < APP_STOP < CORE_API_INFO_OK < JOB_BOOTSTRAP(hourly) < KICKSTART(guard-watch); no duplicate bootstrap, disabled offsite preserved"
else
  fail "timeline order violation: $(cat "$EVENTS")"
fi

# After PAUSED is cleared, wrapper allows the real job payload to execute.
OPENCODE_DB_BARRIER_STATE="$SIM/barrier-state" "$WRAPPER" "$SIM/bin/fake-db-job" post-resume-check
grep -q 'DB_PAYLOAD_OPEN post-resume-check' "$EVENTS" \
  && ok "after resume clears PAUSED, wrapper executes job payload normally" \
  || fail "wrapper failed to run payload after resume"

# === 2. Legacy external controller + idempotent Nix preActivation + deferred mode ===
init_ordinary_state
# Controller pauses BEFORE its manual stop with explicit tx-id.
MGR_ARGS=(pause --tx-id tx-ctrl-01 --source external-controller --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] || fail "controller pause rc=$rc: $out"

# Nix preActivation calls SAME pause without --tx-id (idempotent, preserves intended_enabled!).
MGR_ARGS=(pause --source nix-preActivation --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] && "$PYTHON3" -I - "$SIM/barrier-state/PAUSED" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
assert m["tx_id"] == "tx-ctrl-01" and m["pause_count"] == 2
assert m["jobs"]["org.nixos.opencode-db-guard-watch"]["intended_enabled"] is True
assert m["jobs"]["org.nixos.opencode-db-backup-hourly"]["intended_enabled"] is True
assert m["jobs"]["org.nixos.opencode-db-offsite"]["intended_enabled"] is False
PY
[ $? -eq 0 ] && ok "idempotent repeat pause (controller -> Nix preActivation) preserves tx_id and original intended_enabled snapshot" || fail "idempotent pause failed: $out"

# Conflicting tx-id MUST fail closed.
MGR_ARGS=(pause --tx-id tx-other --source conflict)
run_manager $(base_env)
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'conflicting active pause' \
  && ok "conflicting --tx-id rejected (fail-closed)" || fail "conflicting tx-id rc=$rc: $out"

# Deferred activation: HM resume --skip-if-deferred leaves PAUSED in place; explicit resume refuses while deferred!
(umask 077 && printf '0123456789abcdef0123456789abcdef\n' >"$SIM/ctl/deferred-activation")
MGR_ARGS=(resume --skip-if-deferred --wait-seconds 1)
run_manager $(base_env)
[ "$rc" -eq 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "deferred mode: HM resume --skip-if-deferred leaves PAUSED in place without falsely resuming" \
  || fail "deferred skip rc=$rc: $out"

MGR_ARGS=(resume --tx-id tx-ctrl-01 --wait-seconds 1)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "deferred mode: explicit resume refuses while deferred-activation exists" \
  || fail "explicit resume while deferred rc=$rc: $out"

# Clear deferral, remove LaunchAgents plists (simulating legacy enable=false), start Core v2 (adopted ppid=1!), explicit resume!
rm -f "$SIM/ctl/deferred-activation" "$SIM/la"/*.plist
"$PYTHON3" -I - "$STATE_JSON" "$MY_UID" "$CORE_LSTART" "$SIM/core-v2/bin/opencode" "$CORE_PORT" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
uid, lstart, exe, port = int(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5])
st["procs"] = [
    {"pid": 1001, "ppid": 1, "uid": uid, "lstart": lstart, "args": "/nix/store/x-openchamber/bin/openchamber serve --foreground"},
    {"pid": 2002, "ppid": 1, "uid": uid, "lstart": lstart, "args": f"{exe} serve --hostname 127.0.0.1 --port {port}"},
]
st["db_holders"] = [2002]
st["port_listeners"] = {"3000": [1001], str(port): [2002]}
json.dump(st, open(sys.argv[1], "w"))
PY
write_store 2002 "$CORE_PORT" "$SIM/core-v2/bin/opencode" active
write_owner 2002 "$CORE_LSTART" "$BOOT_UUID" "testhost.local"
write_registry 2002 1001 "$CORE_LSTART" "$CORE_LSTART"
cat >"$SERVER_CFG" <<EOF
{"pid": 2002, "version": "2.4.4+new1111", "password": "$CORE_SECRET", "require_auth": true}
EOF

MGR_ARGS=(resume --tx-id tx-ctrl-01 --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] && [ ! -e "$SIM/barrier-state/PAUSED" ] \
  && [ -f "$SIM/la/org.nixos.opencode-db-guard-watch.plist" ] \
  && [ -f "$SIM/la/org.nixos.opencode-db-backup-hourly.plist" ] \
  && [ ! -e "$SIM/la/org.nixos.opencode-db-offsite.plist" ] \
  && ok "explicit controller resume with registry-validated adopted Core (ppid=1) restores missing plists from canonical bundle and clears PAUSED" \
  || fail "controller resume rc=$rc: $out"

# === 3. Negative & fail-closed matrix ========================================

# 3a. Unexpected loaded LTX while EXPECT_LTX_OFF=1 -> pause fails explicitly!
init_ordinary_state
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["jobs"]["org.nixos.opencode-litestream"] = {"loaded": True, "state": "running", "pid": 4001}
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(pause --source test)
run_manager $(base_env)
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'opencode-litestream' \
  && ok "unexpected loaded opencode-litestream fails pause explicitly" || fail "LTX loaded rc=$rc: $out"

# 3b. Failed bootout -> pause fails BEFORE app stop, PAUSED stays!
init_ordinary_state
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["fail_bootout"] = ["org.nixos.opencode-db-guard-watch"]
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(pause --source test --wait-seconds 1)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "failed bootout aborts pause BEFORE app stop and retains PAUSED" || fail "bootout fail rc=$rc: $out"

# 3c. Surviving worker / unknown DB holder past timeout -> pause fails BEFORE app stop!
init_ordinary_state
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["keep_workers_after_bootout"] = True
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(pause --source test --wait-seconds 1)
run_manager $(base_env)
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'timed out' && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "surviving worker/FD holder fails pause on bounded timeout BEFORE app stop" || fail "worker timeout rc=$rc: $out"

# 3d. Malformed / symlink PAUSED marker & symlink parent -> wrapper fails closed (0 opens) & manager refuses!
init_ordinary_state
mkdir -p "$SIM/barrier-state"; chmod 700 "$SIM/barrier-state"
printf 'not-json' >"$SIM/barrier-state/PAUSED"; chmod 600 "$SIM/barrier-state/PAUSED"
OPENCODE_DB_BARRIER_STATE="$SIM/barrier-state" "$WRAPPER" "$SIM/bin/fake-db-job" malformed-test >/dev/null 2>&1
MGR_ARGS=(pause --source test)
run_manager $(base_env)
[ "$rc" -ne 0 ] && ! grep -q 'DB_PAYLOAD_OPEN' "$EVENTS" \
  && ok "malformed PAUSED marker fails closed in both wrapper and manager" || fail "malformed marker rc=$rc: $out"

# Default barrier path sits under Core's protected ~/.local/state/opencode-db-guard/deploy-control;
# symlinked parent fails closed in wrapper.
DEF_HOME="$WORK/def-home"
mkdir -p "$DEF_HOME/.local/state/opencode-db-guard/deploy-control"
chmod 700 "$DEF_HOME/.local/state/opencode-db-guard" "$DEF_HOME/.local/state/opencode-db-guard/deploy-control"
printf 'x' >"$DEF_HOME/.local/state/opencode-db-guard/deploy-control/PAUSED"
chmod 600 "$DEF_HOME/.local/state/opencode-db-guard/deploy-control/PAUSED"
: >"$EVENTS"
env -u OPENCODE_DB_BARRIER_STATE HOME="$DEF_HOME" "$WRAPPER" "$SIM/bin/fake-db-job" default-path-paused >/dev/null 2>&1
! grep -q 'DB_PAYLOAD_OPEN' "$EVENTS" \
  && ok "default barrier path uses protected \$HOME/.local/state/opencode-db-guard/deploy-control/PAUSED" \
  || fail "default barrier path did not block payload"
SYM_HOME="$WORK/sym-home"
mkdir -p "$SYM_HOME/.local/state" "$WORK/real-guard-dir"
ln -s "$WORK/real-guard-dir" "$SYM_HOME/.local/state/opencode-db-guard"
env -u OPENCODE_DB_BARRIER_STATE HOME="$SYM_HOME" "$WRAPPER" "$SIM/bin/fake-db-job" symlink-parent >/dev/null 2>&1
! grep -q 'DB_PAYLOAD_OPEN' "$EVENTS" \
  && ok "symlinked parent ~/.local/state/opencode-db-guard fails closed in pause wrapper" \
  || fail "symlinked parent did not fail closed"

# 3e. Core health rejections (unauth 200, wrong PID, wrong ppid, missing owner.json, bad owner.json, 2nd DB holder)
setup_paused_with_v2() {
  init_ordinary_state
  MGR_ARGS=(pause --source test --wait-seconds 5)
  run_manager $(base_env)
  "$PYTHON3" -I - "$STATE_JSON" "$MY_UID" "$CORE_LSTART" "$SIM/core-v2/bin/opencode" "$CORE_PORT" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
uid, lstart, exe, port = int(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5])
st["procs"] = [
    {"pid": 1001, "ppid": 1, "uid": uid, "lstart": lstart, "args": "/nix/store/x-openchamber/bin/openchamber serve --foreground"},
    {"pid": 2002, "ppid": 1001, "uid": uid, "lstart": lstart, "args": f"{exe} serve --hostname 127.0.0.1 --port {port}"},
]
st["db_holders"] = [2002]
st["port_listeners"] = {"3000": [1001], str(port): [2002]}
json.dump(st, open(sys.argv[1], "w"))
PY
  write_store 2002 "$CORE_PORT" "$SIM/core-v2/bin/opencode" active
  write_owner 2002 "$CORE_LSTART" "$BOOT_UUID" "testhost.local"
  cat >"$SERVER_CFG" <<EOF
{"pid": 2002, "version": "2.4.4+new1111", "password": "$CORE_SECRET", "require_auth": true}
EOF
}

# Unauthenticated /api/info returning 200 (auth disabled/bypassed) -> REFUSED
setup_paused_with_v2
cat >"$SERVER_CFG" <<EOF
{"pid": 2002, "version": "2.4.4+new1111", "password": "$CORE_SECRET", "require_auth": false}
EOF
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && ok "health rejects unauthenticated 200 /api/info (auth must be active)" || fail "unauth 200 rc=$rc: $out"

# Wrong PID in /api/info -> REFUSED
setup_paused_with_v2
cat >"$SERVER_CFG" <<EOF
{"pid": 9999, "version": "2.4.4+new1111", "password": "$CORE_SECRET", "require_auth": true}
EOF
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && ok "health rejects /api/info PID mismatch" || fail "pid mismatch rc=$rc: $out"

# Wrong ancestry (ppid neither oc_pid nor 1) -> REFUSED
setup_paused_with_v2
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["procs"][1]["ppid"] = 7777
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && ok "health rejects Core with unrelated ppid ancestry" || fail "ppid mismatch rc=$rc: $out"

# Missing owner.json when REQUIRE_OWNER_SIDECAR=1 -> REFUSED
setup_paused_with_v2
rm -f "$SIM_DB.owner.json"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && ok "health rejects missing owner.json when required" || fail "missing owner.json rc=$rc: $out"

# Mismatched owner.json bootId even when REQUIRE_OWNER_SIDECAR=0 -> REFUSED
setup_paused_with_v2
write_owner 2002 "$CORE_LSTART" "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" "testhost.local"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env) OPENCODE_BARRIER_REQUIRE_OWNER_SIDECAR=0
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && ok "health rejects mismatched owner.json bootId even when sidecar optional" || fail "bad owner bootId rc=$rc: $out"

# Second DB holder (not sole owner) -> REFUSED
setup_paused_with_v2
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["db_holders"] = [2002, 8888]
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && ok "health rejects non-sole DB ownership (2 holders)" || fail "2nd holder rc=$rc: $out"

# 3f. Job restoration failure -> PAUSED RETAINED, partial state reported!
setup_paused_with_v2
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["fail_bootstrap"] = ["org.nixos.opencode-db-backup-hourly"]
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(resume --wait-seconds 1)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && printf '%s' "$out" | grep -q 'job restoration failed' \
  && ok "job restoration failure retains PAUSED and reports partial state" || fail "restore fail rc=$rc: $out"

# === 4. Fix #3: intentionally disabled job re-enabled/reloaded by `load -w` ==
# During activation, nix-darwin `load -w` may re-enable and reload an
# intentionally disabled job (`offsite`) while PAUSED holds it harmless.
# `resume` MUST boot it back out and disable it BEFORE clearing PAUSED!
setup_paused_with_v2
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["jobs"]["org.nixos.opencode-db-offsite"] = {"loaded": True, "state": "waiting"}
st["disabled"]["org.nixos.opencode-db-offsite"] = False
json.dump(st, open(sys.argv[1], "w"))
PY
: >"$EVENTS"
MGR_ARGS=(resume --wait-seconds 5)
run_manager $(base_env)
if [ "$rc" -eq 0 ] && [ ! -e "$SIM/barrier-state/PAUSED" ] \
  && grep -qx 'BOOTOUT org.nixos.opencode-db-offsite' "$EVENTS" \
  && grep -qx 'DISABLE org.nixos.opencode-db-offsite' "$EVENTS" \
  && "$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
assert st["jobs"]["org.nixos.opencode-db-offsite"]["loaded"] is False
assert st["disabled"]["org.nixos.opencode-db-offsite"] is True
PY
then
  ok "disabled job reloaded/re-enabled by load -w during pause is booted out and disabled BEFORE PAUSED clears"
else
  fail "disabled job reloaded by load -w rc=$rc events=$(cat "$EVENTS"): $out"
fi

# === 5. No-redirect probe: real two-loopback HTTP 302 MUST NOT forward auth ==
REDIR_TARGET_LOG="$SIM/redir-target.log"
REDIR_PORT_FILE="$SIM/redir-port"
SRC302_PORT_FILE="$SIM/src302-port"
: >"$REDIR_TARGET_LOG"
"$PYTHON3" -I - "$REDIR_PORT_FILE" "$REDIR_TARGET_LOG" "$SRC302_PORT_FILE" <<'PY' &
import http.server, json, sys, threading
t_port_f, t_log, s_port_f = sys.argv[1:4]

class TargetH(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        with open(t_log, "a", encoding="utf-8") as fh:
            fh.write(f"HIT auth_present={bool(auth)}\n")
        body = json.dumps({"pid": 2002, "version": "2.4.4+new1111"}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

t_srv = http.server.HTTPServer(("127.0.0.1", 0), TargetH)
t_port = t_srv.server_address[1]
open(t_port_f, "w").write(str(t_port))

class Src302H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if not self.headers.get("Authorization"):
            self.send_response(401); self.end_headers(); return
        self.send_response(302)
        self.send_header("Location", f"http://127.0.0.1:{t_port}/api/info")
        self.end_headers()

s_srv = http.server.HTTPServer(("127.0.0.1", 0), Src302H)
open(s_port_f, "w").write(str(s_srv.server_address[1]))
threading.Thread(target=t_srv.serve_forever, daemon=True).start()
s_srv.serve_forever()
PY
REDIR_PID=$!
BG_PIDS="$BG_PIDS $REDIR_PID"
for _ in $(seq 1 100); do [ -s "$SRC302_PORT_FILE" ] && break; sleep 0.05; done
SRC302_PORT="$(cat "$SRC302_PORT_FILE")"
setup_paused_with_v2
"$PYTHON3" -I - "$STATE_JSON" "$MY_UID" "$CORE_LSTART" "$SIM/core-v2/bin/opencode" "$SRC302_PORT" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
uid, lstart, exe, port = int(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5])
st["procs"][1]["args"] = f"{exe} serve --hostname 127.0.0.1 --port {port}"
st["port_listeners"] = {"3000": [1001], str(port): [2002]}
json.dump(st, open(sys.argv[1], "w"))
PY
write_store 2002 "$SRC302_PORT" "$SIM/core-v2/bin/opencode" active
cat >"$SIM_DB.owner.json" <<EOF
{"token":"tok-live-1","host":"testhost.local","pid":2002,"url":"http://127.0.0.1:$SRC302_PORT","continuity":"core","identity":{"bootId":"$BOOT_UUID","startTime":"$CORE_LSTART"}}
EOF
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && [ ! -s "$REDIR_TARGET_LOG" ] && printf '%s' "$out" | grep -q '302' \
  && ok "HTTP 302 redirect on /api/info refused; zero requests reached redirect target and Basic auth was never forwarded" \
  || fail "redirect leak rc=$rc target_log=$(cat "$REDIR_TARGET_LOG"): $out"

# === 6. Execute ACTUAL rendered preActivation & HM resume hooks under set -eo pipefail ===
cat >"$SIM/bin/sudo" <<EOF
#!$BASH_BIN
# Minimal sudo -H -u <user> CMD... boundary stub
u=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -H) shift ;;
    -u) u="\$2"; shift 2 ;;
    *) break ;;
  esac
done
echo "SUDO_AS_USER \$u" >>"$EVENTS"
exec "\$@"
EOF
cat >"$SIM/bin/id" <<EOF
#!$BASH_BIN
echo "$MY_UID"
EOF
chmod +x "$SIM/bin/sudo" "$SIM/bin/id"

HOOK_PRE="$SIM/rendered-pre.sh"
HOOK_HM="$SIM/rendered-hm.sh"
"$PYTHON3" -I - "${EVAL_BARRIER_JSON:-}" "$PWD/opencode-db-protection.nix" "$HOOK_PRE" "$HOOK_HM" \
  "$SIM/bin/launchctl" "$SIM/bin/sudo" "$SIM/bin/id" "${MANAGER_BIN:-$PYTHON3 -I $MANAGER_SCRIPT}" <<'PY'
import json, os, re, sys
ev_json, nix_path, out_pre, out_hm, s_lctl, s_sudo, s_id, s_mgr = sys.argv[1:9]
if ev_json and os.path.isfile(ev_json):
    ev = json.load(open(ev_json, encoding="utf-8"))
    pre = ev["pre_activation"]
    hm = ev["hm_resume_text"]
else:
    src = open(nix_path, encoding="utf-8").read()
    m_pre = re.search(r"system\.activationScripts\.preActivation\.text\s*=\s*lib\.mkOrder\s+100\s*''\n(.*?)\n[ \t]*'';", src, re.S)
    m_hm = re.search(r"home\.activation\.opencodeBackupBarrierResume\s*=\s*lib\.hm\.dag\.entryAfter\s*\[\s*\"openchamberDeploy\"\s*\]\s*''\n(.*?)\n[ \t]*'';", src, re.S)
    assert m_pre and m_hm, "could not extract activation hooks from opencode-db-protection.nix"
    pre = m_pre.group(1).replace("${lib.escapeShellArg user}", "'fixtureuser'").replace("${barrierManager}/bin/opencode-db-switch-barrier", s_mgr)
    hm = m_hm.group(1).replace("${barrierManager}/bin/opencode-db-switch-barrier", s_mgr)

# Substitute ONLY absolute OS/user boundary tools and the candidate manager binary,
# preserving exact hook shell control flow verbatim.
for old, new in (
    ("/bin/launchctl", s_lctl),
    ("/usr/bin/sudo", s_sudo),
    ("/usr/bin/id", s_id),
):
    pre = pre.replace(old, new)
    hm = hm.replace(old, new)
pre = re.sub(r"/nix/store/[^\s'\"]+-opencode-db-switch-barrier/bin/opencode-db-switch-barrier", s_mgr, pre)
hm = re.sub(r"/nix/store/[^\s'\"]+-opencode-db-switch-barrier/bin/opencode-db-switch-barrier", s_mgr, hm)
open(out_pre, "w", encoding="utf-8").write(pre + "\n")
open(out_hm, "w", encoding="utf-8").write(hm + "\n")
PY

# 6a. Real hook sequence (set -eo pipefail): rendered preActivation -> userLaunchd load-w + APP_STOP -> Core v2 up -> rendered HM resume!
init_ordinary_state
cat >"$SIM/run-activation.sh" <<EOF
#!$BASH_BIN
set -e
set -o pipefail
# Phase 1: ACTUAL rendered system.activationScripts.preActivation
$(cat "$HOOK_PRE")
# Phase 2: simulated userLaunchd load -w + openchamberDeploy APP_STOP/START
echo "APP_STOP" >>"$EVENTS"
"$WRAPPER" "$SIM/bin/fake-db-job" hook-load-w-during-pause >/dev/null 2>&1
"$PYTHON3" -I - "$STATE_JSON" "$MY_UID" "$CORE_LSTART" "$SIM/core-v2/bin/opencode" "$CORE_PORT" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
uid, lstart, exe, port = int(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5])
st["jobs"]["org.nixos.opencode-db-guard-watch"]["loaded"] = True
st["procs"] = [
    {"pid": 1001, "ppid": 1, "uid": uid, "lstart": lstart, "args": "/nix/store/x-openchamber/bin/openchamber serve --foreground"},
    {"pid": 2002, "ppid": 1001, "uid": uid, "lstart": lstart, "args": f"{exe} serve --hostname 127.0.0.1 --port {port}"},
]
st["db_holders"] = [2002]
st["port_listeners"] = {"3000": [1001], str(port): [2002]}
json.dump(st, open(sys.argv[1], "w"))
PY
cat >"$SIM/store/store.json" <<JSON
{"schema_version":2,"generations":[{"generation_id":2,"pid":2002,"port":$CORE_PORT,"binary":"$SIM/core-v2/bin/opencode","args":["serve","--hostname","127.0.0.1","--port","$CORE_PORT"],"fingerprint":"abc","state":"active","started_at":"2026-12-15T10:00:00Z","ended_at":null,"password":"$CORE_SECRET"}],"handoffs":[]}
JSON
cat >"$SIM_DB.owner.json" <<JSON
{"token":"tok-live-1","host":"testhost.local","pid":2002,"url":"http://127.0.0.1:$CORE_PORT","continuity":"core","identity":{"bootId":"$BOOT_UUID","startTime":"$CORE_LSTART"}}
JSON
cat >"$SERVER_CFG" <<JSON
{"pid":2002,"version":"2.4.4+new1111","password":"$CORE_SECRET","require_auth":true}
JSON
# Phase 3: ACTUAL rendered home.activation.opencodeBackupBarrierResume
$(cat "$HOOK_HM")
EOF
chmod +x "$SIM/run-activation.sh"

hook_out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT $(base_env) "$SIM/run-activation.sh" 2>&1)"
hook_rc=$?
if [ "$hook_rc" -eq 0 ] && [ ! -e "$SIM/barrier-state/PAUSED" ] && "$PYTHON3" -I - "$EVENTS" <<'PY'
import sys
lines = [l.strip() for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
def idx(p):
    for i, l in enumerate(lines):
        if l.startswith(p): return i
    raise AssertionError(f"missing {p} in {lines}")
assert idx("LAUNCHCTL_ASUSER") < idx("SUDO_AS_USER") < idx("BOOTOUT org.nixos.opencode-db-guard-watch") < idx("WORKERS_GONE") < idx("APP_STOP") < idx("CORE_API_INFO_OK pid=2002") < idx("JOB_BOOTSTRAP org.nixos.opencode-db-backup-hourly") < idx("KICKSTART org.nixos.opencode-db-guard-watch"), lines
assert not any("DB_PAYLOAD_OPEN" in l for l in lines), lines
PY
then
  ok "rendered activation hooks executed under set -eo pipefail: preActivation (asuser+sudo) -> BOOTOUT -> WORKERS_GONE -> APP_STOP -> load-w (0 DB opens) -> auth Core v2 -> HM resume"
else
  fail "rendered activation hooks rc=$hook_rc events=$(cat "$EVENTS") out=$hook_out"
fi

# 6b. Pause failure in ACTUAL rendered preActivation prevents APP_STOP under set -eo pipefail!
init_ordinary_state
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["fail_bootout"] = ["org.nixos.opencode-db-guard-watch"]
json.dump(st, open(sys.argv[1], "w"))
PY
hook_fail_out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT $(base_env) "$SIM/run-activation.sh" 2>&1)"
hook_fail_rc=$?
if [ "$hook_fail_rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && ! grep -qx 'APP_STOP' "$EVENTS"; then
  ok "pause failure in rendered preActivation aborts under set -eo pipefail BEFORE APP_STOP executes"
else
  fail "pause failure did not prevent APP_STOP: rc=$hook_fail_rc events=$(cat "$EVENTS") out=$hook_fail_out"
fi

# === 7. Normal SIGHUP handover: active selected Core + verified draining predecessor ===
write_store_with_drainer() { # active_pid active_port drainer_pid drainer_port drainer_state
  cat >"$SIM/store/store.json" <<EOF
{
  "schema_version": 2,
  "generations": [
    {
      "generation_id": 1,
      "pid": $3,
      "port": $4,
      "binary": "$SIM/core-v1/bin/opencode",
      "args": ["serve", "--hostname", "127.0.0.1", "--port", "$4"],
      "fingerprint": "old",
      "state": "$5",
      "started_at": "2026-12-15T09:00:00Z",
      "ended_at": null
    },
    {
      "generation_id": 2,
      "pid": $1,
      "port": $2,
      "binary": "$SIM/core-v2/bin/opencode",
      "args": ["serve", "--hostname", "127.0.0.1", "--port", "$2"],
      "fingerprint": "abc",
      "state": "active",
      "started_at": "2026-12-15T10:00:00Z",
      "ended_at": null,
      "password": "$CORE_SECRET"
    }
  ],
  "handoffs": []
}
EOF
}

setup_handover_drainer() { # drainer_uid drainer_ppid drainer_live_port drainer_store_port drainer_state db_holders_json [extra_args]
  local d_uid="$1" d_ppid="$2" d_lport="$3" d_sport="$4" d_state="$5" holders_json="$6" extra="${7:-}"
  setup_paused_with_v2
  "$PYTHON3" -I - "$STATE_JSON" "$MY_UID" "$CORE_LSTART" "$SIM/core-v1/bin/opencode" "$SIM/core-v2/bin/opencode" "$CORE_PORT" "$d_uid" "$d_ppid" "$d_lport" "$holders_json" "$extra" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
uid, lstart, v1, v2, port = int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5], int(sys.argv[6])
d_uid, d_ppid, d_lport, holders, extra = int(sys.argv[7]), int(sys.argv[8]), int(sys.argv[9]), json.loads(sys.argv[10]), sys.argv[11]
d_args = f"{v1} serve --hostname 127.0.0.1 --port {d_lport}" + (f" {extra}" if extra else "")
st["procs"] = [
    {"pid": 1001, "ppid": 1, "uid": uid, "lstart": lstart, "args": "/nix/store/x-openchamber/bin/openchamber serve --foreground"},
    {"pid": 2002, "ppid": 1001, "uid": uid, "lstart": lstart, "args": f"{v2} serve --hostname 127.0.0.1 --port {port}"},
    {"pid": 2001, "ppid": d_ppid, "uid": d_uid, "lstart": lstart, "args": d_args},
]
st["db_holders"] = holders
st["port_listeners"] = {"3000": [1001], str(port): [2002], str(d_lport): [2001]}
json.dump(st, open(sys.argv[1], "w"))
PY
  write_store_with_drainer 2002 "$CORE_PORT" 2001 "$d_sport" "$d_state"
}

# 7a. Active selected Core + verified recorded draining predecessor -> SUCCEEDS!
setup_handover_drainer "$MY_UID" 1001 49999 49999 draining "[2002, 2001]"
MGR_ARGS=(resume --wait-seconds 1)
run_manager $(base_env)
[ "$rc" -eq 0 ] && [ ! -e "$SIM/barrier-state/PAUSED" ] \
  && ok "normal handover: active selected Core + verified recorded draining predecessor (pid=2001) resumes cleanly" \
  || fail "normal handover with verified drainer rc=$rc: $out"

# 7b. Verified drainer + unknown third holder -> REFUSED!
setup_handover_drainer "$MY_UID" 1001 49999 49999 draining "[2002, 2001, 8888]"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "normal handover: verified drainer plus unknown holder 8888 still refused" \
  || fail "drainer + unknown holder rc=$rc: $out"

# 7c. Draining PID with wrong recorded port (live 48888 != recorded 49999) -> REFUSED!
setup_handover_drainer "$MY_UID" 1001 48888 49999 draining "[2002, 2001]"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "normal handover: extra holder with mismatched recorded port refused" \
  || fail "drainer port mismatch rc=$rc: $out"

# 7d. Extra holder recorded as state=closed (not draining) -> REFUSED!
setup_handover_drainer "$MY_UID" 1001 49999 49999 closed "[2002, 2001]"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "normal handover: extra holder with state=closed (not draining) refused" \
  || fail "drainer wrong state rc=$rc: $out"

# 7e. Draining PID with wrong UID -> REFUSED!
setup_handover_drainer 99999 1001 49999 49999 draining "[2002, 2001]"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "normal handover: draining holder with wrong UID refused" \
  || fail "drainer wrong UID rc=$rc: $out"

# 7f. Draining PID with unrelated ppid or --service flag -> REFUSED!
setup_handover_drainer "$MY_UID" 7777 49999 49999 draining "[2002, 2001]"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "normal handover: draining holder with unrelated ppid refused" \
  || fail "drainer wrong ppid rc=$rc: $out"

setup_handover_drainer "$MY_UID" 1001 49999 49999 draining "[2002, 2001]" "--service"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "normal handover: draining holder with --service refused" \
  || fail "drainer --service rc=$rc: $out"

# 7g. Active Core absent from DB holders (only drainer holds DB) -> REFUSED!
setup_handover_drainer "$MY_UID" 1001 49999 49999 draining "[2001]"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "normal handover: active Core absent from DB holders (only drainer holds DB) refused" \
  || fail "active absent rc=$rc: $out"

# === 8. ps_single inspection-error contract (#2582) =========================
# Ambiguous ps results must never prove a worker is gone. Only the clean
# rc=1 / no-output case may return None ("gone"); every other failure mode
# and every ambiguous success output (empty, malformed, wrong-pid row) must
# raise, keeping the exact original exit-code distinctions observable.
PS1_STUB="$SIM/bin/ps-single-stub"
PS1_MODE="$SIM/ps-single-mode"
cat >"$PS1_STUB" <<EOF
#!$BASH_BIN
mode="\$(cat "$PS1_MODE")"
case "\$mode" in
  gone) exit 1 ;;
  rc1-stderr) echo "ps: transient inspection error" >&2; exit 1 ;;
  rc2) echo "ps: permission denied" >&2; exit 2 ;;
  rc0-malformed) echo "this is not a ps row"; exit 0 ;;
  rc0-empty) exit 0 ;;
  rc0-wrongpid) echo "999999 1 $MY_UID Tue Dec 15 10:00:00 2026 /bin/other serve"; exit 0 ;;
  rc0-extra) echo "4242 1 $MY_UID Tue Dec 15 10:00:00 2026 /bin/fake serve"; echo "garbage"; exit 0 ;;
  rc0-valid) echo "4242 1 $MY_UID Tue Dec 15 10:00:00 2026 /bin/fake serve"; exit 0 ;;
  *) echo "unknown stub mode: \$mode" >&2; exit 3 ;;
esac
EOF
chmod +x "$PS1_STUB"

ps1_check() { # mode expected-outcome-prefix label
  printf '%s' "$1" >"$PS1_MODE"
  if "$PYTHON3" -I - "$MANAGER_SCRIPT" "$PS1_STUB" "$2" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("barrier", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
try:
    res = mod.ps_single({"ps": sys.argv[2]}, 4242)
    outcome = "none" if res is None else f"row:{res['pid']}:{res['args']}"
except RuntimeError as exc:
    outcome = f"raise:{exc}"
print(outcome)
sys.exit(0 if outcome.startswith(sys.argv[3]) else 1)
PY
  then
    ok "ps_single $3"
  else
    fail "ps_single $3"
  fi
}

ps1_check gone "none" "clean rc=1/no-output proves gone (None)"
ps1_check rc1-stderr "raise:" "rc=1 with stderr raises (not proof of gone)"
ps1_check rc2 "raise:" "exit-2/permission failure raises"
ps1_check rc0-malformed "raise:" "rc=0 malformed output raises (not proof of gone)"
ps1_check rc0-empty "raise:" "rc=0 empty output raises (not proof of gone)"
ps1_check rc0-wrongpid "raise:" "rc=0 row for a different pid raises (not proof of gone)"
ps1_check rc0-extra "raise:" "rc=0 matching row plus extra output raises"
ps1_check rc0-valid "row:4242:/bin/fake serve" "rc=0 matching identity row returns the record"

# === 9. Loaded-image executable evidence (#2582) ============================
# prove_expected_executable must trust the kernel-loaded image, not argv:
# a selected path spoofed into another process's command line must NOT
# establish the selected build, and lookup failures (ESRCH, unreadable
# identity) must raise rather than silently pass or fail by default.
PIDPATH_STUB="$SIM/bin/pidpath-stub"
PIDPATH_MODE="$SIM/pidpath-mode"
cat >"$PIDPATH_STUB" <<EOF
#!$BASH_BIN
mode="\$(cat "$PIDPATH_MODE")"
case "\$mode" in
  old-image) echo "$SIM/core-v1/bin/opencode"; exit 0 ;;
  selected-image) echo "$SIM/core-v2/bin/opencode"; exit 0 ;;
  multiline) echo "$SIM/core-v2/bin/opencode"; echo "$SIM/core-v1/bin/opencode"; exit 0 ;;
  esrch) exit 1 ;;
  unreadable) echo "pidpath: operation not permitted" >&2; exit 2 ;;
  *) echo "unknown stub mode: \$mode" >&2; exit 3 ;;
esac
EOF
chmod +x "$PIDPATH_STUB"

prove_check() { # mode args expected label
  printf '%s' "$1" >"$PIDPATH_MODE"
  if "$PYTHON3" -I - "$MANAGER_SCRIPT" "$PIDPATH_STUB" "$2" "$SIM/core-v2/bin/opencode" "$3" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("barrier", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
helper, args, expected_exe, expect = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
if expect in ("fallback-true", "fallback-false"):
    if sys.platform == "darwin":
        print("skip")
        sys.exit(0)
    cfg = {"pidpath": ""}
    want = expect == "fallback-true"
    try:
        got = mod.prove_expected_executable(cfg, 4242, args, expected_exe, "")
        outcome = "true" if got else "false"
    except RuntimeError as exc:
        outcome = f"raise:{exc}"
    print(outcome)
    sys.exit(0 if outcome == ("true" if want else "false") else 1)
cfg = {"pidpath": helper}
try:
    got = mod.prove_expected_executable(cfg, 4242, args, expected_exe, "")
    outcome = "true" if got else "false"
except RuntimeError as exc:
    outcome = f"raise:{exc}"
print(outcome)
sys.exit(0 if outcome.startswith(expect) else 1)
PY
  then
    ok "loaded-image $4"
  else
    fail "loaded-image $4"
  fi
}

prove_check old-image "$SIM/core-v2/bin/opencode serve --port 49999" "false" "spoofed selected path in argv + old loaded image -> refused"
prove_check selected-image "/bin/unrelated serve --port 49999" "true" "actual selected loaded image (unrelated argv) -> accepted"
prove_check esrch "$SIM/core-v2/bin/opencode serve" "raise:" "ESRCH loaded-image lookup raises"
prove_check multiline "$SIM/core-v2/bin/opencode serve" "raise:" "multi-line helper output raises"
prove_check unreadable "$SIM/core-v2/bin/opencode serve" "raise:" "unreadable process identity raises"
prove_check none "$SIM/core-v2/bin/opencode serve" "fallback-true" "no native source: cmdline fallback accepts selected argv0"
prove_check none "/bin/other serve" "fallback-false" "no native source: cmdline fallback refuses other argv0"

# === 10. Worker evidence survives failed-pause retries (#2582) ===============
# First pause times out because the worker tree survives bootout; the
# (pid, process-birth) identities must be persisted in PAUSED before
# bootout so the retry — with the LaunchAgent already unloaded, so fresh
# discovery finds nobody — still refuses quiescence until the actual
# worker exits. A reused pid with a different birth must NOT be blamed.
init_ordinary_state
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["keep_workers_after_bootout"] = True
st["db_holders"] = [2001]  # isolate the tracked-worker path from DB holders
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(pause --source test-worker-retry --wait-seconds 1)
run_manager $(base_env)
persist_ok=0
if [ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ]; then
  if "$PYTHON3" -I - "$SIM/barrier-state/PAUSED" "$WORKER_LSTART" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
workers = {(w["pid"], w["lstart"]) for w in m.get("workers", [])}
assert (3001, sys.argv[2]) in workers and (3002, sys.argv[2]) in workers, m.get("workers")
PY
  then
    persist_ok=1
  fi
fi
[ "$persist_ok" -eq 1 ] \
  && ok "failed pause persists worker (pid, birth) evidence in PAUSED before timing out" \
  || fail "worker evidence not persisted rc=$rc: $out"

# Retry: job already unloaded -> fresh discovery sees no workers; the
# persisted evidence alone must still block quiescence.
MGR_ARGS=(pause --source test-worker-retry --wait-seconds 1)
run_manager $(base_env)
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'pid=3001' \
  && ok "retry with unloaded LaunchAgent still blocks on persisted orphan worker" \
  || fail "retry lost the orphan worker rc=$rc: $out"

# Orphan actually exits -> retry reports quiescence and completes.
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["procs"] = [p for p in st["procs"] if p["pid"] not in (3001, 3002)]
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(pause --source test-worker-retry --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] \
  && ok "retry completes once the persisted orphan worker has actually exited" \
  || fail "retry did not complete after worker exit rc=$rc: $out"

# PID reuse: same pid, different process birth is a different process and
# must not block (or be blamed for) the original worker.
init_ordinary_state
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["keep_workers_after_bootout"] = True
st["db_holders"] = [2001]
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(pause --source test-worker-reuse --wait-seconds 1)
run_manager $(base_env)
[ "$rc" -ne 0 ] || fail "reuse setup pause should time out rc=$rc: $out"
"$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
for p in st["procs"]:
    if p["pid"] in (3001, 3002):
        p["lstart"] = "Wed Dec 16 09:55:00 2026"
json.dump(st, open(sys.argv[1], "w"))
PY
MGR_ARGS=(pause --source test-worker-reuse --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] \
  && ok "reused pid with a different process birth is not blamed for the original worker" \
  || fail "pid reuse wrongly blocked pause rc=$rc: $out"

# === 11. Adopted Core ownership vs managed-process registry (#2582 checkbox 4) ==
# ppid=1 alone must NOT prove Chamber ownership: an orphaned Core is accepted
# only when managed-opencode/<pid>.json names the ACTUAL live launchd Chamber
# (ownerPid) with matching process-birth identity where the record carries it.
setup_adopted_v2() {
  setup_paused_with_v2
  "$PYTHON3" -I - "$STATE_JSON" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["procs"][1]["ppid"] = 1
json.dump(st, open(sys.argv[1], "w"))
PY
}

# 8R-a. Adopted Core (ppid=1) with NO registry record -> REFUSED!
setup_adopted_v2
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && printf '%s' "$out" | grep -q 'registry record' \
  && ok "adopted Core: ppid=1 with no managed-process registry record refused" || fail "adopted no-record rc=$rc: $out"

# 8R-b. Registry record owned by a DIFFERENT Chamber (ownerPid=9999) -> REFUSED!
setup_adopted_v2
write_registry 2002 9999 "$CORE_LSTART" "$CORE_LSTART"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && printf '%s' "$out" | grep -q 'ownerPid' \
  && ok "adopted Core: registry record owned by a different Chamber refused" || fail "adopted foreign-owner rc=$rc: $out"

# 8R-c. Stale owner identity (ownerStartTime != live Chamber lstart) -> REFUSED!
setup_adopted_v2
write_registry 2002 1001 "$CORE_LSTART" "Mon Jan  1 00:00:00 2001"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && printf '%s' "$out" | grep -q 'stale owner' \
  && ok "adopted Core: stale registry owner identity refused" || fail "adopted stale-owner rc=$rc: $out"

# 8R-d. Stale Core birth identity (startTime != live Core lstart, PID reuse) -> REFUSED!
setup_adopted_v2
write_registry 2002 1001 "Mon Jan  1 00:00:00 2001" "$CORE_LSTART"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] && printf '%s' "$out" | grep -q 'stale process-birth' \
  && ok "adopted Core: stale registry process-birth identity (reused PID) refused" || fail "adopted stale-birth rc=$rc: $out"

# 8R-e. Successful explicit adoption: valid record naming the live Chamber -> SUCCEEDS!
setup_adopted_v2
write_registry 2002 1001 "$CORE_LSTART" "$CORE_LSTART"
MGR_ARGS=(resume --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] && [ ! -e "$SIM/barrier-state/PAUSED" ] \
  && ok "adopted Core: explicit adoption with valid registry record (ownerPid + birth identity) succeeds" \
  || fail "adopted valid-record rc=$rc: $out"

# 8R-f. NEW Chamber (pid 1005) listening on port 3000 BEFORE adoption: record
# naming the new live Chamber succeeds; the same record naming the OLD
# Chamber (1001) is refused first.
setup_adopted_v2
"$PYTHON3" -I - "$STATE_JSON" "$MY_UID" "$CORE_LSTART" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
uid, lstart = int(sys.argv[2]), sys.argv[3]
st["jobs"]["org.nixos.openchamber"] = {"loaded": True, "state": "running", "pid": 1005}
st["procs"][0] = {"pid": 1005, "ppid": 1, "uid": uid, "lstart": lstart, "args": "/nix/store/y-openchamber/bin/openchamber serve --foreground"}
st["port_listeners"]["3000"] = [1005]
json.dump(st, open(sys.argv[1], "w"))
PY
write_registry 2002 1001 "$CORE_LSTART" "$CORE_LSTART"
MGR_ARGS=(resume --wait-seconds 0)
run_manager $(base_env)
[ "$rc" -ne 0 ] && [ -f "$SIM/barrier-state/PAUSED" ] \
  && ok "adopted Core: registry record naming the OLD Chamber refused after a new Chamber took over" \
  || fail "adopted old-chamber rc=$rc: $out"
write_registry 2002 1005 "$CORE_LSTART" "$CORE_LSTART"
MGR_ARGS=(resume --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] && [ ! -e "$SIM/barrier-state/PAUSED" ] \
  && ok "adopted Core: new Chamber listening before adoption, record naming it succeeds" \
  || fail "adopted new-chamber rc=$rc: $out"

# 8R-g. OpenChamber 2.12 names each launch <pid>-<launch>.json, and the newest
# registration wins over an older record left for the same pid.
setup_adopted_v2
write_registry 2002 9999 "$CORE_LSTART" "$CORE_LSTART"
cat >"$SIM/store/web/2002-6f9619ff-8b86-4011-b42d-00c04fc964ff.json" <<EOF
{
  "pid": 2002,
  "ownerPid": 1001,
  "startedAt": "2026-12-31T12:00:00.000Z",
  "startTime": "$CORE_LSTART",
  "ownerStartTime": "$CORE_LSTART"
}
EOF
MGR_ARGS=(resume --wait-seconds 5)
run_manager $(base_env)
[ "$rc" -eq 0 ] && [ ! -e "$SIM/barrier-state/PAUSED" ] \
  && ok "adopted Core: the newest launch-named registry record is read" \
  || fail "adopted launch-record rc=$rc: $out"
rm -f "$SIM/store/web/2002-6f9619ff-8b86-4011-b42d-00c04fc964ff.json"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "ALL PASS"
harness_summary
