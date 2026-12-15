# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Layered protection for the live OpenCode database (2026-12-15 incident,
# CAUSE.md: an uncommitted OpenChamber handover test fake inherited
# OPENCODE_DB pointing at the live 29 GB database and truncated it in place
# with fs.writeFileSync(database, ''); nothing noticed for ~2 hours while
# the running server logged malformed/I/O errors, and a later start came up
# on a damaged/small file). Each layer covers a failure the others do not:
#
#   1. opencode-db-guard-watch (every 5 min): detects damage (new malformed/
#      I/O error lines streamed without SIGPIPE, missing/0-byte/unreadable DB,
#      missing session_v2, 0 native sessions without explicit accept, or
#      session_v2 collapse below high-water mark), writes QUARANTINE atomically
#      FIRST (before capture-dir creation), preserves damaged files best-effort
#      by APFS clone into backup/incident-<ts>/, takes an APFS snapshot,
#      requests configured writer shutdown (SIGTERM -- reported truthfully,
#      not a guaranteed freeze; cloning+snapshot run first), and alerts.
#      Serialized with kernel fcntl.flock advisory locks. Uses Nix sqlite3
#      (Apple's /usr/bin/sqlite3 -readonly fails on idle WAL DBs without -shm).
#   2. Start gate (openchamber.nix start script and optional Litestream job):
#      always verifies the DB even with no prior watermark -- refuses while
#      quarantined or while the database is missing, 0-byte, non-SQLite,
#      missing session_v2, holds 0 native sessions without explicit accept, or
#      is below its high-water mark. Missing gate binary fails closed.
#   3. Litestream (OPTIONAL, default OFF via services.opencode.litestream.enable):
#      decouples app deploys from Litestream capacity and activation. When
#      explicitly enabled, replicates committed WAL changes into the local
#      OneDrive FileProvider folder (opencode-backup/litestream) under umask 077.
#      Note: local OneDrive folder write is NOT proof of remote cloud upload,
#      and Files On-Demand eviction can be re-hydrated by Litestream compaction
#      and snapshots. Restore granularity is coarse outside the 1 h L0 window
#      (30 s, 5 m, 1 h compaction levels and daily 24 h snapshots held 168 h).
#      Startup refuses if either replica or DB/meta volume cannot cover the
#      conservative multi-copy Litestream 0.5.18 budget + 20 GiB reserve.
#      Intentionally omitted from simple-rebuild.sh's unconditional app
#      health_services gate (see docs/services.md for the explicit exception).
#   4. Hourly read-only proven backup (opencode-db-snapshot.py: fcntl.flock
#      serialized, mode=ro SQLite online backup API + independent reopen
#      quick_check + required native session_v2 / session_message / session_part
#      & legacy/migration counts + positive session_v2 + proof.json committed
#      LAST), newest 6 proven UTC sets kept; refuses if free space is below
#      full output + 20 GiB reserve. Legacy manual opencode-db-backup.sh is
#      left untouched.
#   5. APFS local snapshots: existing operator-owned `local.apfs-snapshot-hourly`
#      remains preserved and persistent across login; no duplicate
#      `org.nixos.apfs-snapshot-hourly` agent is created.
#   6. Six-hourly local OneDrive DB staging export: newest proven UTC backup
#      (shared strict proof.json validator), gated by free space >= source +
#      20 GiB reserve, verified by producer exit status + zstd -t + tar -tf
#      before atomic rename, newest 28 job-owned UTC archives kept (pruned
#      only on successful publish). Scheduled job exports ONLY the proven DB
#      archive (no broad --state-path of config/lead dirs that may contain
#      plaintext credentials such as ui-password until an explicit allowlist or
#      encryption is reviewed). Local OneDrive staging is not remote upload proof.
#
# The guard is installed on the system path so callers use the stable
# /run/current-system/sw/bin/opencode-db-guard (no store path in OpenChamber's
# start script, which is its deploy key).
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.opencode.litestream;
  user = config.system.primaryUser;
  home = config.users.users.${user}.home;
  db = "${home}/.local/share/opencode/opencode.db";
  oneDrive = "${home}/Library/CloudStorage/OneDrive-Vertex,Inc";
  offsiteRoot = "${oneDrive}/opencode-backup";
  logDir = "${home}/Library/Logs";

  waitExec = [
    "/bin/sh"
    "-c"
    (builtins.readFile ./launchd-wait-exec.sh)
  ];

  # Requests graceful shutdown (SIGTERM) of configured writers on a genuine
  # incident. Checks whether optional org.nixos.opencode-litestream is loaded
  # before signaling it so disabled Litestream does not report a spurious error.
  # SIGTERM is not a guaranteed instantaneous freeze; operators must still
  # verify zero holders with lsof before any file swap.
  stopWriters = pkgs.writeShellScript "opencode-db-stop-writers" ''
    uid="$(/usr/bin/id -u)"
    rc=0
    if /bin/launchctl print "gui/$uid/org.nixos.opencode-litestream" >/dev/null 2>&1; then
      /bin/launchctl kill SIGTERM "gui/$uid/org.nixos.opencode-litestream" 2>/dev/null || rc=$?
    fi
    /bin/launchctl kill SIGTERM "gui/$uid/org.nixos.openchamber" 2>/dev/null || rc=$?
    exit "$rc"
  '';

  # Bake default Nix sqlite3, python3, shared proof/lock helper, and
  # event/alert/stop hooks into the installed guard wrapper with --set-default
  # so every caller (OpenChamber's start gate, manual CLI runs, launchd agents)
  # gets real defaults while isolated tests can override any seam.
  guard = pkgs.runCommandLocal "opencode-db-guard" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    mkdir -p $out/bin $out/libexec
    cp ${./opencode-db-guard.sh} $out/libexec/opencode-db-guard.sh
    cp ${./opencode-db-snapshot.py} $out/libexec/opencode-db-snapshot.py
    chmod +x $out/libexec/opencode-db-guard.sh $out/libexec/opencode-db-snapshot.py
    makeWrapper ${pkgs.bash}/bin/bash $out/bin/opencode-db-guard \
      --add-flags $out/libexec/opencode-db-guard.sh \
      --prefix PATH : ${lib.makeBinPath [ pkgs.zstd ]} \
      --set-default OPENCODE_DB_SQLITE3 ${pkgs.sqlite}/bin/sqlite3 \
      --set-default OPENCODE_DB_GUARD_PYTHON ${pkgs.python3}/bin/python3 \
      --set-default OPENCODE_DB_GUARD_SNAPSHOT_HELPER $out/libexec/opencode-db-snapshot.py \
      --set-default OPENCODE_DB_GUARD_EVENT_CMD /run/current-system/sw/bin/service-event \
      --set-default OPENCODE_DB_GUARD_STOP_CMD ${stopWriters} \
      --set-default OPENCODE_DB_GUARD_ALERT_CMD ${home}/.local/share/opencode/lead/teams-chat/send
  '';

  snapshotTool =
    pkgs.runCommandLocal "opencode-db-snapshot" { nativeBuildInputs = [ pkgs.makeWrapper ]; }
      ''
        mkdir -p $out/bin $out/libexec
        cp ${./opencode-db-snapshot.py} $out/libexec/opencode-db-snapshot.py
        chmod +x $out/libexec/opencode-db-snapshot.py
        makeWrapper ${pkgs.python3}/bin/python3 $out/bin/opencode-db-snapshot \
          --add-flags -I \
          --add-flags $out/libexec/opencode-db-snapshot.py
      '';

  guardEnv = {
    HOME = home;
    PATH = "${pkgs.zstd}/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    OPENCODE_DB_SQLITE3 = "${pkgs.sqlite}/bin/sqlite3";
    OPENCODE_DB_GUARD_PYTHON = "${pkgs.python3}/bin/python3";
    OPENCODE_DB_GUARD_EVENT_CMD = "/run/current-system/sw/bin/service-event";
    OPENCODE_DB_GUARD_STOP_CMD = "${stopWriters}";
    # The Lead's Teams bridge (outside this repo): alerts reach Drew's phone.
    # The guard only runs it when it exists and is executable.
    OPENCODE_DB_GUARD_ALERT_CMD = "${home}/.local/share/opencode/lead/teams-chat/send";
  };

  litestreamConfig = pkgs.writeText "opencode-litestream.yml" (
    builtins.toJSON {
      # Restore granularity is the finest level still held for a moment
      # (verified with Litestream 0.5.18): per-sync L0 files give ~1 s only
      # while held (1 h); beyond 1 h restores fall back to 30 s, 5 m, 1 h
      # compaction intervals and daily 24 h snapshots held for 168 h (7 days).
      l0-retention = "1h";
      levels = [
        { interval = "30s"; }
        { interval = "5m"; }
        { interval = "1h"; }
      ];
      snapshot = {
        interval = "24h";
        retention = "168h";
      };
      dbs = [
        {
          path = db;
          replica = {
            type = "file";
            path = "${offsiteRoot}/litestream";
          };
        }
      ];
    }
  );

  # Safe Litestream CLI wrapper: enforces explicit non-live `-o PATH` on restore
  # (with Python realpath+normpath+casefold live-group & metadata-dir protection
  # and umask 077), refuses overwrite/silent-success flags, and passes
  # version/leading-help through without injecting unsupported `-config` flags.
  litestreamCli =
    pkgs.runCommandLocal "opencode-litestream" { nativeBuildInputs = [ pkgs.makeWrapper ]; }
      ''
        mkdir -p $out/bin $out/libexec
        cp ${./opencode-litestream-cli.sh} $out/libexec/opencode-litestream-cli.sh
        chmod +x $out/libexec/opencode-litestream-cli.sh
        makeWrapper ${pkgs.bash}/bin/bash $out/bin/opencode-litestream \
          --add-flags $out/libexec/opencode-litestream-cli.sh \
          --set-default OPENCODE_LITESTREAM_BIN ${pkgs.litestream}/bin/litestream \
          --set-default OPENCODE_LITESTREAM_CONFIG ${litestreamConfig} \
          --set-default OPENCODE_LITESTREAM_PYTHON ${pkgs.python3}/bin/python3 \
          --set-default OPENCODE_DB_PATH ${db}
      '';

  litestreamPreflight =
    pkgs.runCommandLocal "opencode-litestream-preflight" { nativeBuildInputs = [ pkgs.makeWrapper ]; }
      ''
        mkdir -p $out/bin $out/libexec
        cp ${./opencode-litestream-preflight.sh} $out/libexec/opencode-litestream-preflight.sh
        chmod +x $out/libexec/opencode-litestream-preflight.sh
        makeWrapper ${pkgs.bash}/bin/bash $out/bin/opencode-litestream-preflight \
          --add-flags $out/libexec/opencode-litestream-preflight.sh \
          --set-default OPENCODE_LITESTREAM_PYTHON ${pkgs.python3}/bin/python3 \
          --set-default OPENCODE_DB_PATH ${db} \
          --set-default OPENCODE_LITESTREAM_REPLICA_DIR "${offsiteRoot}/litestream" \
          --set-default OPENCODE_LITESTREAM_MOUNT_ROOT "${oneDrive}"
      '';

  # Litestream must not start on a quarantined, missing, 0-byte, unreadable,
  # or 0-session database, must not race an absent OneDrive mount root, must
  # pass the conservative both-volume free-space preflight before creating a
  # replica or writing initial full snapshots, and runs under umask 077 so
  # .opencode.db-litestream/ and replica LTX files are private (0700/0600).
  litestreamStart = pkgs.writeShellScript "opencode-litestream-start" ''
    set -eu
    umask 077
    OPENCODE_DB_GUARD_GATE_FOR=Litestream ${guard}/bin/opencode-db-guard gate
    if [ ! -d "${oneDrive}" ]; then
      echo "opencode-litestream: OneDrive folder ${oneDrive} not present yet; retrying" >&2
      /bin/sleep 60
      exit 1
    fi
    if ! ${litestreamPreflight}/bin/opencode-litestream-preflight; then
      echo "opencode-litestream: free-space preflight refused startup; retrying in 60s" >&2
      /bin/sleep 60
      exit 1
    fi
    /bin/mkdir -p "${offsiteRoot}/litestream"
    /bin/chmod 700 "${offsiteRoot}" "${offsiteRoot}/litestream" 2>/dev/null || true
    exec ${pkgs.litestream}/bin/litestream replicate -config ${litestreamConfig}
  '';

  hourlyBackup = pkgs.writeShellScript "opencode-db-backup-hourly" ''
    set -u
    log() { echo "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }
    if ! ${guard}/bin/opencode-db-guard check; then
      log "guard check failed; skipping backup so retention keeps the good ones"
      exit 1
    fi
    if ! ${snapshotTool}/bin/opencode-db-snapshot backup \
      --db "${db}" \
      --backup-root "$HOME/.local/share/opencode/backup" \
      --keep 6 --apply; then
      log "read-only snapshot backup failed or refused by capacity gate"
      exit 1
    fi
  '';

  # Scheduled local OneDrive staging exports ONLY the proven DB archive by
  # default; broad config/lead --state-path exports are intentionally omitted
  # so unencrypted local secrets (e.g. ~/.config/openchamber/ui-password) are
  # never staged to OneDrive without an explicit reviewed allowlist/encryption.
  offsite = pkgs.writeShellScript "opencode-db-offsite" ''
    set -u
    exec /usr/bin/nice -n 10 ${guard}/bin/opencode-db-guard offsite \
      --dest "${offsiteRoot}" --keep 28
  '';

  agent = name: extra: {
    serviceConfig = {
      Label = "org.nixos.${name}";
      EnvironmentVariables = guardEnv;
      ProcessType = "Background";
      StandardOutPath = "${logDir}/${name}.log";
      StandardErrorPath = "${logDir}/${name}.log";
    }
    // extra;
  };
in
{
  options.services.opencode.litestream.enable = lib.mkEnableOption ''
    continuous Litestream WAL replication for the live OpenCode database
    (default false; decouples app deploys from Litestream capacity and
    separate backup activation/restore/upload proof)
  '';

  config = {
    environment.systemPackages = [
      guard
      snapshotTool
      litestreamCli
    ];

    launchd.user.agents = {
      opencode-db-guard-watch = agent "opencode-db-guard-watch" {
        ProgramArguments = waitExec ++ [
          "${guard}/bin/opencode-db-guard"
          "check"
        ];
        StartInterval = 300;
        RunAtLoad = true;
      };

      opencode-db-backup-hourly = agent "opencode-db-backup-hourly" {
        ProgramArguments = waitExec ++ [ "${hourlyBackup}" ];
        StartInterval = 3600;
        RunAtLoad = false;
        LowPriorityIO = true;
      };

      # Note: local.apfs-snapshot-hourly is already operator-owned and persistent
      # across login; do not add a duplicate org.nixos.apfs-snapshot-hourly agent.

      opencode-db-offsite = agent "opencode-db-offsite" {
        ProgramArguments = waitExec ++ [ "${offsite}" ];
        StartInterval = 21600;
        RunAtLoad = false;
        LowPriorityIO = true;
      };
    }
    // lib.optionalAttrs cfg.enable {
      opencode-litestream = agent "opencode-litestream" {
        ProgramArguments = waitExec ++ [ "${litestreamStart}" ];
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 30;
      };
    };
  };
}
