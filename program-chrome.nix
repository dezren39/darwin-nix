# SPDX-License-Identifier: MIT OR Apache-2.0
{ config, ... }:
let
  home = config.users.users.${config.system.primaryUser}.home;
in
{
  # The agents' existing, separate Chrome: live PID 16299 was observed with
  # these two CDP/profile flags on 2026-12-15. It listened on 127.0.0.1:19222.
  # No default Chrome profile, Helium (9222), headless mode or sandbox changes.
  launchd.user.agents.program-chrome.serviceConfig = {
    Label = "org.nixos.program-chrome";
    ProgramArguments = [
      "/bin/sh"
      "-c"
      (builtins.readFile ./launchd-wait-exec.sh)
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
      "--remote-debugging-port=19222"
      "--user-data-dir=${home}/.local/share/opencode/private/chrome-ops-profile"
      # Lead-approved addition: avoid the macOS automation launch path that
      # copies the signed app into temporary storage on every launch.
      "--disable-features=MacAppCodeSignClone"
    ];
    EnvironmentVariables.HOME = home;
    RunAtLoad = true;
    # Retry a missing app or crash, but respect a clean quit. A manual browser
    # already using this profile may accept the launch and make this client
    # exit 0; it is not adopted by launchd until a later login.
    KeepAlive.SuccessfulExit = false;
    # Match the existing bridge's 30-second backoff to avoid a fast failure loop.
    ThrottleInterval = 30;
    ProcessType = "Interactive";
    StandardOutPath = "${home}/Library/Logs/program-chrome.log";
    StandardErrorPath = "${home}/Library/Logs/program-chrome.err.log";
  };
}
