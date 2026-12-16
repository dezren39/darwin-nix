# SPDX-License-Identifier: MIT OR Apache-2.0
{ lib, ... }:
{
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
