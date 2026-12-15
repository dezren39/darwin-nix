# Source-only import; never imports the parent flake or its OpenCode inputs.
{ pkgs }:
let
  source = pkgs.runCommandLocal "darwin-switch-source" { } ''
    mkdir -p "$out"
    cp ${../../scripts/darwin_switch.py} "$out/darwin_switch.py"
    cp ${../../scripts/darwin_switch_root.py} "$out/darwin_switch_root.py"
  '';
in
pkgs.writeShellApplication {
  name = "darwin-switch";
  runtimeInputs = [
    pkgs.python3
    pkgs.nix-output-monitor
  ];
  text = ''
    exec ${pkgs.python3}/bin/python3 -I ${source}/darwin_switch.py --repo "$PWD" "$@"
  '';
}
