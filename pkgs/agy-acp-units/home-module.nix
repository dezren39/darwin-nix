{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.agy-acp-units;

  # The tracked agy-auth-verify.sh appends exactly one verdict line
  # ("<ts> OK ..." / "<ts> FAIL ...") to its log per run and itself
  # exits 1 on a FAIL verdict. This wrapper judges the unit by the
  # verdict line the run actually left, so a failed login fails the
  # unit — visible in `systemctl --user status` — instead of passing
  # silently while lanes launch against a dead login (darwin-nix#2356).
  # The script path arrives as $1 so systemd expands %h in scriptDir
  # before exec.
  verifyWrapper = pkgs.writeShellScript "agy-auth-verify-unit" ''
    log="$HOME/.local/state/fleet/agy-auth-verify.log"
    "$1" || true
    last="$(tail -n 1 "$log" 2>/dev/null || true)"
    case "$last" in
      *" OK "*) exit 0 ;;
      *) echo "agy-auth-verify: last verdict is not OK: $last" >&2; exit 1 ;;
    esac
  '';
in
{
  options.services.agy-acp-units = {
    enable = lib.mkEnableOption "the Antigravity ACP lane stack user units: agy-acp-bridge, agy-auth-verify and agy-lane-keeper (darwin-nix#2356)";

    scriptDir = lib.mkOption {
      type = lib.types.str;
      default = "%h/git/code/bin";
      description = ''
        Directory holding the tracked Antigravity ACP scripts
        (agy-acp-bridge.mjs, agy-auth-verify.sh, agy-lane-keeper.mjs)
        from developing-today/code's bin/ (code#16612), written as a
        systemd path: %h is the user's home directory, so the default
        is ~/git/code/bin. The units reference the scripts in place —
        nothing is copied into the Nix store — so updating the code
        checkout takes effect without a rebuild.
      '';
    };
  };

  # Faithful declarative copy of the units hand-installed on amd in
  # ~/.config/systemd/user/ (agy-acp-bridge.service,
  # agy-auth-verify.{service,timer}, agy-lane-keeper.{service,timer}),
  # repointed from the hand-placed scripts under ~/tools/agy-acp/ at
  # the tracked copies in the code checkout (code#16612). Declaration
  # only (darwin-nix#2356): enabling this module is a separate, gated
  # step — the hand-installed files stay in place until a rebuild
  # verifies the declarative units live.
  #
  # Deliberately NOT declared: ~/.config/fleet/agy-lanes-target, the
  # lane-keeper's spin target. It must stay a plain user-editable
  # file so the pool size can change without a rebuild, so no
  # home.file entry manages it.
  config = lib.mkIf (cfg.enable && pkgs.stdenv.hostPlatform.isLinux) {
    systemd.user.services.agy-acp-bridge = {
      Unit = {
        Description = "Antigravity ACP bridge — OpenAI-compatible endpoint driving native agy acp (darwin-nix#2356)";
        After = [ "network.target" ];
      };
      Service = {
        Type = "simple";
        ExecStart = "/run/current-system/sw/bin/node ${cfg.scriptDir}/agy-acp-bridge.mjs";
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    };

    systemd.user.services.agy-auth-verify = {
      Unit = {
        Description = "Antigravity auth verify — ACP session/new round trip proving the agy login (darwin-nix#2356)";
        After = [ "network-online.target" ];
      };
      Service = {
        Type = "oneshot";
        TimeoutStartSec = 120;
        ExecStart = "${verifyWrapper} ${cfg.scriptDir}/agy-auth-verify.sh";
      };
    };

    systemd.user.timers.agy-auth-verify = {
      Unit.Description = "Verify the agy login shortly after boot and daily (darwin-nix#2356)";
      Timer = {
        OnBootSec = "2min";
        OnCalendar = "daily";
        Persistent = true;
        Unit = "agy-auth-verify.service";
      };
      Install.WantedBy = [ "timers.target" ];
    };

    systemd.user.services.agy-lane-keeper = {
      Unit = {
        Description = "Antigravity ACP lane keeper — tops the OpenCode lane pool up to the target count (darwin-nix#2356)";
        After = [ "network.target" ];
      };
      Service = {
        Type = "oneshot";
        TimeoutStartSec = 120;
        ExecStart = "/run/current-system/sw/bin/node ${cfg.scriptDir}/agy-lane-keeper.mjs";
      };
    };

    systemd.user.timers.agy-lane-keeper = {
      Unit.Description = "Run the Antigravity ACP lane keeper every 5 minutes (darwin-nix#2356)";
      Timer = {
        OnCalendar = "*:0/5";
        Persistent = true;
        Unit = "agy-lane-keeper.service";
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
