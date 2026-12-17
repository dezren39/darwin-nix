# SPDX-License-Identifier: MIT OR Apache-2.0
{
  config,
  inputs,
  lib,
  pkgs,
  system,
  ...
}:
let
  home = config.users.users.${config.system.primaryUser}.home;
  core = inputs.self.packages.${system}.opencode-unwrapped;
  firstStart =
    pkgs.runCommandLocal "opencode-db-first-start" { nativeBuildInputs = [ pkgs.makeWrapper ]; }
      ''
        mkdir -p "$out/bin" "$out/libexec"
        cp ${../opencode-db-first-start.py} "$out/libexec/opencode-db-first-start.py"
        makeWrapper ${pkgs.python3}/bin/python3 "$out/bin/opencode-db-first-start" \
          --add-flags "-I $out/libexec/opencode-db-first-start.py" \
          --set _OPENCODE_FIRST_START_HOME ${lib.escapeShellArg home} \
          --set _OPENCODE_FIRST_START_CORE ${core}/bin/opencode \
          --set _OPENCODE_FIRST_START_OFFSITE ${lib.escapeShellArg config.services.opencode.backup.offsiteRoot}
      '';
in
{
  # Only this host needs initial setup. The ordinary guard gate is unchanged.
  environment.systemPackages = [ firstStart ];

  # Remote Login stays on after a rebuild. The selected key has already been
  # verified over SSH; activation still belongs to Drewry at the keyboard.
  services.openssh = {
    enable = true;
    extraConfig = ''
      AuthenticationMethods publickey
      PubkeyAuthentication yes
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PermitRootLogin no
      AllowUsers drewry.pope
    '';
  };
  users.users."drewry.pope".openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK8l6zfT5nuv8zVH6YHm1UfcdQ4rZ/Zd2QnaCHxnO+V7 drewry.pope@vertexinc.com"
  ];

  # The two Macs can share OneDrive, but never a database replica or retention
  # namespace. Keep the primary Mac's existing destination unchanged.
  services.opencode.backup.offsiteRoot = "/Users/drewry.pope/Library/CloudStorage/OneDrive-Vertex,Inc/opencode-backup/YW20NCW40V";

  # A separate age identity and UI password were generated on this Mac. Its
  # private identity never leaves the device; only this encrypted file travels.
  home-manager.users."drewry.pope" = {
    sops.defaultSopsFile = lib.mkForce ../secrets/openchamber-YW20NCW40V.yaml;
  };
}
