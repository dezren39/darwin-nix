#!/bin/sh
# SPDX-License-Identifier: MIT OR Apache-2.0
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
export PATH="$HOME/.nix-profile/bin:/nix/var/nix/profiles/default/bin:/run/current-system/sw/bin:$PATH"
exec python3 -I "$script_dir/scripts/darwin_switch.py" --repo "$script_dir" --update "$@"
