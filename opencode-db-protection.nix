# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Layered protection for the live OpenCode database (2026-12-14 incident:
# the 29 GB opencode.db was corrupted at 20:50 by a second opencode process,
# nothing noticed for two hours, a restart then came up on a blank file, and
# the only surviving copy was a 10:37 deploy backup). Each layer covers a
# failure the others do not:
#
#   1. opencode-db-guard-watch (every 5 min): detects damage (log errors,
#      unreadable file, session count collapse), preserves the damaged files
#      by APFS clone before anything can overwrite them, quarantines, stops
#      the writers, and alerts (notification + Lead Teams bridge). Also
#      enforces a single owner: stops a competing `opencode serve --service`
#      and alerts on any second server or unknown process holding the file.
#   2. Start gate (openchamber.nix start script and the Litestream job): no
#      OpenChamber/OpenCode start while quarantined or while the database is
#      missing or far below its high-water mark, so a blank schema is never
#      bootstrapped over lost data again.
#   3. Litestream (continuous): every committed transaction streamed to
#      OneDrive with 7 days of history -- point-in-time restore to the second
#      (`litestream restore -timestamp ...`), off this disk.
#   4. Hourly proven backup (opencode-db-backup.sh: BEGIN IMMEDIATE + APFS
#      clone + content proof), newest 6 kept: fast local rollback from
#      logical damage (bad prune, bad migration, wipe).
#   5. Hourly APFS local snapshot (tmutil localsnapshot): the whole Data
#      volume, including state outside the database (Teams bridge, configs).
#      Purgeable by macOS after ~24 h; covers "something else got deleted".
#   6. Six-hourly offsite export: newest proven backup + small state dirs,
#      zstd-compressed and verified, to OneDrive, newest 28 kept (7 days):
#      independent of Litestream's format and of this disk.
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

  guard = pkgs.runCommandLocal "opencode-db-guard" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    mkdir -p $out/bin $out/libexec
    cp ${./opencode-db-guard.sh} $out/libexec/opencode-db-guard.sh
    chmod +x $out/libexec/opencode-db-guard.sh
    makeWrapper ${pkgs.bash}/bin/bash $out/bin/opencode-db-guard \
      --add-flags $out/libexec/opencode-db-guard.sh \
      --prefix PATH : ${lib.makeBinPath [ pkgs.zstd ]}
  '';

  # opencode-db-backup-prune.sh sources lib/common.sh from its own directory.
  backupTools = pkgs.runCommandLocal "opencode-db-backup-tools" { } ''
    mkdir -p $out/lib
    cp ${./opencode-db-backup.sh} $out/opencode-db-backup.sh
    cp ${./opencode-db-backup-prune.sh} $out/opencode-db-backup-prune.sh
    cp ${./lib/common.sh} $out/lib/common.sh
    chmod +x $out/opencode-db-backup.sh $out/opencode-db-backup-prune.sh
  '';

  # Stops every writer the guard knows about. Litestream first: it runs WAL
  # checkpoints, and folding a poisoned WAL into the main file is the
  # suspected way the corrupted database became blank on 2026-12-14.
  stopWriters = pkgs.writeShellScript "opencode-db-stop-writers" ''
    uid="$(/usr/bin/id -u)"
    /bin/launchctl kill SIGTERM "gui/$uid/org.nixos.opencode-litestream" 2>/dev/null || true
    /bin/launchctl kill SIGTERM "gui/$uid/org.nixos.openchamber" 2>/dev/null || true
  '';

  guardEnv = {
    HOME = home;
    PATH = "${pkgs.zstd}/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    OPENCODE_DB_GUARD_EVENT_CMD = "/run/current-system/sw/bin/service-event";
    OPENCODE_DB_GUARD_STOP_CMD = "${stopWriters}";
    # The Lead's Teams bridge (outside this repo): alerts reach Drew's phone.
    # The guard only runs it when it exists and is executable.
    OPENCODE_DB_GUARD_ALERT_CMD = "${home}/.local/share/opencode/lead/teams-chat/send";
  };

  litestreamConfig = pkgs.writeText "opencode-litestream.yml" (
    builtins.toJSON {
      # Restore granularity is the finest level still held for a moment
      # (measured with 0.5.18: per-sync L0 files give ~1 s; once they expire a
      # restore falls back to the next level's interval). L0 is one file per
      # sync while opencode writes, so it is kept an hour, not days, to keep
      # the OneDrive file count sane; then 30 s, 5 min and 1 h levels, and
      # daily snapshots held 7 days.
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

  # `opencode-litestream restore -timestamp ... -o /tmp/x.db <db>` etc.: the
  # stock CLI with this job's config, so recovery needs no store path.
  litestreamCli = pkgs.writeShellScriptBin "opencode-litestream" ''
    if [ $# -lt 1 ]; then
      echo "usage: opencode-litestream <litestream subcommand> [args...]" >&2
      exit 2
    fi
    sub="$1"
    shift
    exec ${pkgs.litestream}/bin/litestream "$sub" -config ${litestreamConfig} "$@"
  '';

  # Litestream must not start on a quarantined or blank database (it would
  # replicate the damage and, worse, checkpoint it), and must not race a
  # OneDrive that is not mounted yet.
  litestreamStart = pkgs.writeShellScript "opencode-litestream-start" ''
    set -eu
    OPENCODE_DB_GUARD_GATE_FOR=Litestream ${guard}/bin/opencode-db-guard gate
    if [ ! -d "${oneDrive}" ]; then
      echo "opencode-litestream: OneDrive folder ${oneDrive} not present yet; retrying" >&2
      /bin/sleep 60
      exit 1
    fi
    /bin/mkdir -p "${offsiteRoot}/litestream"
    exec ${pkgs.litestream}/bin/litestream replicate -config ${litestreamConfig}
  '';

  hourlyBackup = pkgs.writeShellScript "opencode-db-backup-hourly" ''
    set -u
    log() { echo "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }
    # Never back up over a detected incident: the guard has already preserved
    # the damaged files, and a "backup" of them would rotate a good one out.
    if ! ${guard}/bin/opencode-db-guard check; then
      log "guard check failed; skipping backup so retention keeps the good ones"
      exit 1
    fi
    free_kb="$(/bin/df -k "$HOME" | /usr/bin/awk 'NR==2 {print $4}')"
    if [ "''${free_kb:-0}" -lt $((20 * 1024 * 1024)) ]; then
      log "less than 20 GiB free; skipping backup"
      /usr/bin/osascript -e 'display notification "Less than 20 GiB free: hourly OpenCode backup skipped" with title "OpenCode database guard"' || true
      exit 1
    fi
    ${pkgs.bash}/bin/bash ${backupTools}/opencode-db-backup.sh || { log "backup failed"; exit 1; }
    ${pkgs.bash}/bin/bash ${backupTools}/opencode-db-backup-prune.sh \
      --dir "$HOME/.local/share/opencode/backup" --keep 6 --apply
  '';

  offsite = pkgs.writeShellScript "opencode-db-offsite" ''
    set -u
    exec /usr/bin/nice -n 10 ${guard}/bin/opencode-db-guard offsite \
      --dest "${offsiteRoot}" --keep 28 \
      --state-path "$HOME/.local/share/opencode/lead" \
      --state-path "$HOME/.config/openchamber" \
      --state-path "$HOME/.local/state/opencode" \
      --state-path "$HOME/.config/opencode"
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
  environment.systemPackages = [
    guard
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

    opencode-litestream = agent "opencode-litestream" {
      ProgramArguments = waitExec ++ [ "${litestreamStart}" ];
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30;
    };

    opencode-db-backup-hourly = agent "opencode-db-backup-hourly" {
      ProgramArguments = waitExec ++ [ "${hourlyBackup}" ];
      StartInterval = 3600;
      RunAtLoad = false;
      LowPriorityIO = true;
    };

    apfs-snapshot-hourly = agent "apfs-snapshot-hourly" {
      ProgramArguments = [
        "/usr/bin/tmutil"
        "localsnapshot"
      ];
      StartInterval = 3600;
      RunAtLoad = true;
    };

    opencode-db-offsite = agent "opencode-db-offsite" {
      ProgramArguments = waitExec ++ [ "${offsite}" ];
      StartInterval = 21600;
      RunAtLoad = false;
      LowPriorityIO = true;
    };
  };
}
