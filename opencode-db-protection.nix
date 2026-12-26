# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Layered protection for the live OpenCode database (2026-12-15 incident,
# CAUSE.md: an uncommitted OpenChamber handover test fake inherited
# OPENCODE_DB pointing at the live 29 GB database and truncated it in place
# with fs.writeFileSync(database, ''); nothing noticed for ~2 hours while
# the running server logged malformed/I/O errors, and a later start came up
# on a damaged/small file). Each layer covers a failure the others do not:
#
#   0. Durable all-switch backup barrier (opencode-db-switch-barrier +
#      opencode-db-pause-wrapper): EVERY Nix switch (including ordinary `./s`)
#      pauses the exact three timed jobs (guard-watch, backup-hourly, offsite)
#      in system.activationScripts.preActivation BEFORE nix-darwin's userLaunchd
#      (`load -w`) and Home Manager's `openchamberDeploy` app stop/restart.
#      Each of the three job entry wrappers checks the private fail-closed
#      PAUSED marker BEFORE opening SQLite, so `load -w` or interval fires
#      during activation cannot touch the database. The synchronous OpenChamber
#      start gate (`opencode-db-guard gate`) is NOT paused and stays before
#      credential rotation. Home Manager's `opencodeBackupBarrierResume` runs
#      after `openchamberDeploy`: deferred activations leave jobs paused until
#      explicit verified resume; ordinary switches resume ONLY after proving
#      the selected expected Core build, PID/start birth/ancestry, the
#      normal post-health DB-holder rule (the selected Core must hold the
#      DB; an extra holder is permitted only for a verified draining store
#      generation; unknown holders refuse; + owner.json sidecar when
#      supported), and authenticated GET /api/info identity. Canonical 3 plist sources remain rooted in
#      `canonicalPlistBundle` -> `barrierManager` even under legacy
#      `environment.userLaunchAgents."<label>.plist".enable = false`.
#   1. opencode-db-guard-watch (every 5 min): detects damage, writes QUARANTINE
#      atomically FIRST, preserves damaged files best-effort by APFS clone,
#      takes an APFS snapshot, requests configured writer shutdown (SIGTERM),
#      and alerts. Serialized with kernel fcntl.flock advisory locks. Uses Nix
#      sqlite3 (Apple's /usr/bin/sqlite3 -readonly fails on idle WAL DBs).
#   2. Start gate (openchamber.nix start script and optional Litestream job):
#      always verifies the DB even with no prior watermark; missing gate binary
#      fails closed.
#   3. Litestream (OPTIONAL, default OFF via services.opencode.litestream.enable):
#      decouples app deploys from Litestream capacity and activation; omitted
#      from simple-rebuild.sh's unconditional app health_services gate.
#   4. Hourly read-only proven backup (opencode-db-snapshot.py): fcntl.flock
#      serialized, mode=ro SQLite online backup API + independent reopen
#      quick_check + native tables + proof.json committed LAST; newest 6 kept.
#   5. APFS local snapshots: existing operator-owned `local.apfs-snapshot-hourly`
#      remains preserved; no duplicate `org.nixos.apfs-snapshot-hourly` agent.
#   6. Six-hourly local OneDrive DB staging export: proven DB archive only
#      (no broad --state-path of config/lead dirs), reserve-checked, verified
#      before atomic rename, newest 28 UTC archives kept.
args@{
  config,
  pkgs,
  lib,
  ...
}:
let
  inputs = args.inputs or null;
  system = args.system or pkgs.stdenv.hostPlatform.system;
  cfg = config.services.opencode.litestream;
  barrierCfg = config.services.opencode.backupBarrier;
  user = config.system.primaryUser;
  home = config.users.users.${user}.home;
  db = "${home}/.local/share/opencode/opencode.db";
  oneDrive = "${home}/Library/CloudStorage/OneDrive-Vertex,Inc";
  offsiteRoot = config.services.opencode.backup.offsiteRoot;
  logDir = "${home}/Library/Logs";

  selectedOpencode =
    if
      inputs != null
      && inputs ? self
      && inputs.self ? packages
      && inputs.self.packages ? ${system}
      && inputs.self.packages.${system} ? opencode
    then
      inputs.self.packages.${system}.opencode
    else
      null;

  selectedOpencodeSrc =
    if
      inputs != null
      && inputs ? openchamber
      && inputs.openchamber ? inputs
      && inputs.openchamber.inputs ? opencode
    then
      inputs.openchamber.inputs.opencode
    else
      null;

  managedBackupLabels = [
    "org.nixos.opencode-db-guard-watch"
    "org.nixos.opencode-db-backup-hourly"
    "org.nixos.opencode-db-offsite"
  ];

  waitExec = [
    "/bin/sh"
    "-c"
    (builtins.readFile ./launchd-wait-exec.sh)
  ];

  # Coreutils-backed entry wrapper for the exact 3 timed jobs. Has ZERO
  # reference to barrierManager or canonicalPlistBundle so the Nix DAG is
  # strictly acyclic: pauseWrapper -> plists -> canonicalPlistBundle -> barrierManager.
  pauseWrapper =
    pkgs.runCommandLocal "opencode-db-pause-wrapper"
      {
        nativeBuildInputs = [ pkgs.bash ];
      }
      ''
        mkdir -p $out/bin
        cp ${./opencode-db-pause-wrapper.sh} $out/bin/opencode-db-pause-wrapper
        substituteInPlace $out/bin/opencode-db-pause-wrapper \
          --replace-fail '@coreutils@' ${pkgs.coreutils}
        chmod +x $out/bin/opencode-db-pause-wrapper
        patchShebangs $out/bin/opencode-db-pause-wrapper
      '';

  # Requests graceful shutdown (SIGTERM) of configured writers on a genuine
  # incident. Checks whether optional org.nixos.opencode-litestream is loaded
  # before signaling it so disabled Litestream does not report a spurious error.
  stopWriters = pkgs.writeShellScript "opencode-db-stop-writers" ''
    uid="$(/usr/bin/id -u)"
    rc=0
    if /bin/launchctl print "gui/$uid/org.nixos.opencode-litestream" >/dev/null 2>&1; then
      /bin/launchctl kill SIGTERM "gui/$uid/org.nixos.opencode-litestream" 2>/dev/null || rc=$?
    fi
    /bin/launchctl kill SIGTERM "gui/$uid/org.nixos.openchamber" 2>/dev/null || rc=$?
    exit "$rc"
  '';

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
    OPENCODE_DB_GUARD_ALERT_CMD = "${home}/.local/share/opencode/lead/teams-chat/send";
  };

  litestreamConfig = pkgs.writeText "opencode-litestream.yml" (
    builtins.toJSON {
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

  # Real candidate-rooted bundle of the canonical 3 backup/guard plist sources.
  # References config.environment.userLaunchAgents."<label>.plist".source
  # directly (which nix-darwin's write-text.nix populates unconditionally via
  # `source = mkDefault drv`), so all 3 plists AND their wrapped command
  # closures stay real dependencies of barrierManager / system closure even if
  # a legacy override sets `environment.userLaunchAgents."<label>.plist".enable = false`.
  canonicalPlistSources = lib.listToAttrs (
    map (label: {
      name = label;
      value = config.environment.userLaunchAgents."${label}.plist".source;
    }) managedBackupLabels
  );

  canonicalPlistManifest = pkgs.writeText "opencode-db-backup-plists-manifest.json" (
    builtins.toJSON {
      schema_version = 1;
      labels = managedBackupLabels;
      sources = lib.mapAttrs (_: src: "${src}") canonicalPlistSources;
    }
  );

  canonicalPlistBundle = pkgs.runCommandLocal "opencode-db-backup-plists" { } ''
    mkdir -p $out/plists
    cp ${canonicalPlistManifest} $out/manifest.json
    ${lib.concatMapStringsSep "\n" (
      label:
      let
        src = canonicalPlistSources.${label};
      in
      ''
        cp ${src} "$out/plists/${label}.plist"
        ln -s ${src} "$out/plists/${label}.plist.source"
      ''
    ) managedBackupLabels}
  '';

  barrierManager =
    pkgs.runCommandLocal "opencode-db-switch-barrier" { nativeBuildInputs = [ pkgs.makeWrapper ]; }
      ''
        mkdir -p $out/bin $out/libexec
        cp ${./opencode-db-switch-barrier.py} $out/libexec/opencode-db-switch-barrier.py
        chmod +x $out/libexec/opencode-db-switch-barrier.py
        makeWrapper ${pkgs.python3}/bin/python3 $out/bin/opencode-db-switch-barrier \
          --add-flags -I \
          --add-flags $out/libexec/opencode-db-switch-barrier.py \
          --set-default OPENCODE_DB_BARRIER_STATE ${lib.escapeShellArg "${home}/.local/state/opencode-db-guard/deploy-control"} \
          --set-default OPENCODE_DB_PATH ${lib.escapeShellArg db} \
          --set-default OPENCODE_BARRIER_PLIST_BUNDLE ${canonicalPlistBundle} \
          --set-default OPENCODE_BARRIER_EXPECT_LTX_OFF ${if cfg.enable then "0" else "1"} \
          --set-default OPENCODE_BARRIER_EXPECTED_CORE_WRAPPER ${lib.escapeShellArg barrierCfg.expectedCore.wrapperPath} \
          --set-default OPENCODE_BARRIER_EXPECTED_CORE_EXECUTABLE ${lib.escapeShellArg barrierCfg.expectedCore.executablePath} \
          --set-default OPENCODE_BARRIER_EXPECTED_CORE_VERSION ${lib.escapeShellArg barrierCfg.expectedCore.version} \
          --set-default OPENCODE_BARRIER_REQUIRE_OWNER_SIDECAR ${
            if barrierCfg.expectedCore.requireOwnerSidecar then "1" else "0"
          }
      '';
in
{
  # Independent hosts sharing a cloud account must not share replica files or
  # prune each other's archives. Preserve the existing primary-host default.
  options.services.opencode.backup.offsiteRoot = lib.mkOption {
    type = lib.types.str;
    default = "${oneDrive}/opencode-backup";
    description = "Host-specific OneDrive directory for database archives and the optional Litestream replica.";
  };

  options.services.opencode.litestream.enable = lib.mkEnableOption ''
    continuous Litestream WAL replication for the live OpenCode database
    (default false; decouples app deploys from Litestream capacity and
    separate backup activation/restore/upload proof)
  '';

  options.services.opencode.backupBarrier = {
    expectedCore = {
      wrapperPath = lib.mkOption {
        type = lib.types.str;
        default = if selectedOpencode != null then "${selectedOpencode}/bin/opencode" else "";
        description = "Selected OpenCode wrapper binary path expected in OpenChamber's managed store.";
      };
      executablePath = lib.mkOption {
        type = lib.types.str;
        default = if selectedOpencode != null then "${selectedOpencode.unwrapped}/bin/opencode" else "";
        description = "Selected Nix-built unwrapped OpenCode executable expected for the live Core process.";
      };
      version = lib.mkOption {
        type = lib.types.str;
        default = if selectedOpencode != null then selectedOpencode.version else "";
        description = "Selected Core artifact version returned by authenticated GET /api/info.";
      };
      requireOwnerSidecar = lib.mkOption {
        type = lib.types.bool;
        default =
          selectedOpencodeSrc != null
          && builtins.pathExists "${selectedOpencodeSrc}/packages/core/src/database/owner.ts";
        description = "Whether the selected Core build writes and requires <db>.owner.json verification.";
      };
    };
  };

  config = {
    environment.systemPackages = [
      guard
      snapshotTool
      litestreamCli
      barrierManager
    ];

    # Early pre-activation pause hook (order 100): executes BEFORE nix-darwin's
    # userLaunchd (`load -w`) and BEFORE Home Manager (`openchamberDeploy`).
    # Idempotent if a controlled external caller already invoked `pause` from
    # this candidate before its manual app stop. Fails activation before any
    # app stop if pausing/draining the exact 3 jobs fails.
    system.activationScripts.preActivation.text = lib.mkOrder 100 ''
      echo "pausing OpenCode backup/guard jobs for switch barrier..." >&2
      _oc_barrier_uid="$(/usr/bin/id -u ${lib.escapeShellArg user})"
      /bin/launchctl asuser "$_oc_barrier_uid" \
        /usr/bin/sudo -H -u ${lib.escapeShellArg user} \
        ${barrierManager}/bin/opencode-db-switch-barrier pause --source nix-preActivation
    '';

    # Post-deploy resume hook in Home Manager DAG, strictly after
    # `openchamberDeploy`: leaves jobs paused on deferred activations
    # (`--skip-if-deferred`); on ordinary switches resumes ONLY after proving
    # the selected expected Core is genuinely healthy, owned, and authenticated.
    home-manager.users.${user} =
      { lib, ... }:
      {
        home.activation.opencodeBackupBarrierResume = lib.hm.dag.entryAfter [ "openchamberDeploy" ] ''
          if [[ -v DRY_RUN ]]; then
            echo "opencodeBackupBarrierResume: dry run: would verify selected Core and resume backup/guard jobs (unless deferred)"
          else
            ${barrierManager}/bin/opencode-db-switch-barrier resume --skip-if-deferred
          fi
        '';
      };

    launchd.user.agents = {
      opencode-db-guard-watch = agent "opencode-db-guard-watch" {
        ProgramArguments = waitExec ++ [
          "${pauseWrapper}/bin/opencode-db-pause-wrapper"
          "${guard}/bin/opencode-db-guard"
          "check"
        ];
        StartInterval = 300;
        RunAtLoad = true;
      };

      opencode-db-backup-hourly = agent "opencode-db-backup-hourly" {
        ProgramArguments = waitExec ++ [
          "${pauseWrapper}/bin/opencode-db-pause-wrapper"
          "${hourlyBackup}"
        ];
        StartInterval = 3600;
        RunAtLoad = false;
        LowPriorityIO = true;
      };

      # Note: local.apfs-snapshot-hourly is already operator-owned and persistent
      # across login; do not add a duplicate org.nixos.apfs-snapshot-hourly agent.

      opencode-db-offsite = agent "opencode-db-offsite" {
        ProgramArguments = waitExec ++ [
          "${pauseWrapper}/bin/opencode-db-pause-wrapper"
          "${offsite}"
        ];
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
