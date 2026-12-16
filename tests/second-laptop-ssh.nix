# SPDX-License-Identifier: MIT OR Apache-2.0
{ pkgs, darwinConfigurations }:
let
  target = darwinConfigurations.YW20NCW40V.config;
  primary = darwinConfigurations.MGM9JJ4V3R.config;
  # Independent oracle: Drewry's Dec-15 request and the explicitly selected
  # MGM9JJ4V3R ~/.ssh/id_ed25519.pub, not values copied from the host module.
  expectedKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK8l6zfT5nuv8zVH6YHm1UfcdQ4rZ/Zd2QnaCHxnO+V7 drewry.pope@vertexinc.com";
  sshConfig = target.environment.etc."ssh/sshd_config.d/100-nix-darwin.conf".text;
  keyCommand = target.environment.etc."ssh/sshd_config.d/101-authorized-keys.conf".text;
  authorizedKeys = target.environment.etc."ssh/nix_authorized_keys.d/drewry.pope".text;
in
assert pkgs.lib.assertMsg (
  target.services.openssh.enable == true
) "YW20NCW40V must enable Remote Login";
assert pkgs.lib.assertMsg (
  primary.services.openssh.enable == null
) "MGM9JJ4V3R Remote Login must remain macOS-managed";
assert pkgs.lib.assertMsg (
  primary.services.openssh.extraConfig == ""
) "MGM9JJ4V3R SSH policy must remain unchanged";
assert pkgs.lib.assertMsg (
  primary.users.users."drewry.pope".openssh.authorizedKeys.keys == [ ]
) "Do not authorize the laptop key on MGM9JJ4V3R";
assert pkgs.lib.assertMsg (
  target.users.users."drewry.pope".openssh.authorizedKeys.keys == [ expectedKey ]
) "YW20NCW40V must authorize the selected primary-Mac public key";
assert pkgs.lib.assertMsg (
  target.services.opencode.backup.offsiteRoot
  == "/Users/drewry.pope/Library/CloudStorage/OneDrive-Vertex,Inc/opencode-backup/YW20NCW40V"
) "Second-Mac retention must have a separate cloud namespace";
assert pkgs.lib.assertMsg (
  primary.services.opencode.backup.offsiteRoot
  == "/Users/drewry.pope/Library/CloudStorage/OneDrive-Vertex,Inc/opencode-backup"
) "Do not move the primary Mac's existing backups";
assert pkgs.lib.assertMsg (
  builtins.baseNameOf target.home-manager.users."drewry.pope".sops.defaultSopsFile
  == "openchamber-YW20NCW40V.yaml"
) "Second Mac must use its independent UI secret";
assert pkgs.lib.assertMsg (
  builtins.baseNameOf primary.home-manager.users."drewry.pope".sops.defaultSopsFile
  == "openchamber.yaml"
) "Do not change the primary Mac's UI secret";
pkgs.runCommandLocal "second-laptop-ssh-tests"
  {
    nativeBuildInputs = [
      pkgs.openssh
      pkgs.python3
    ];
  }
  ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME" "$out"
    # Only a disposable fixture host key; never open a machine's host keys.
    ssh-keygen -q -t ed25519 -N "" -f "$TMPDIR/fixture-host-key"
    cat ${pkgs.writeText "second-laptop-sshd.conf" (sshConfig + "\n" + keyCommand)} > "$out/sshd_config"
    cp ${pkgs.writeText "second-laptop-authorized-keys" authorizedKeys} "$out/authorized_keys"
    sshd -T -f "$out/sshd_config" -h "$TMPDIR/fixture-host-key" \
      -C user=drewry.pope,host=localhost,addr=127.0.0.1 > "$out/effective-sshd-config"
    python3 -I - "$out" <<'PY'
    import pathlib
    import sys

    root = pathlib.Path(sys.argv[1])
    effective = {}
    for line in (root / 'effective-sshd-config').read_text().splitlines():
        key, value = line.split(' ', 1)
        # OpenSSH 10.6 prints canonical-case keywords; sshd_config keywords
        # are case-insensitive. Values and required policy remain exact.
        effective.setdefault(key.lower(), []).append(value)
    expected = {
        'authenticationmethods': ['publickey'],
        'pubkeyauthentication': ['yes'],
        'passwordauthentication': ['no'],
        'kbdinteractiveauthentication': ['no'],
        'permitrootlogin': ['no'],
        'allowusers': ['drewry.pope'],
        'authorizedkeyscommand': ['/bin/cat /etc/ssh/nix_authorized_keys.d/%u'],
        'authorizedkeyscommanduser': ['_sshd'],
    }
    for key, wanted in expected.items():
        assert effective.get(key) == wanted, (key, effective.get(key), wanted)
    keys = [line for line in (root / 'authorized_keys').read_text().splitlines() if line.strip()]
    assert keys == ['${expectedKey}'], keys
    print('PASS: effective sshd policy, declarative public key, and primary-host isolation')
    PY
  ''
