# SPDX-License-Identifier: MIT OR Apache-2.0
{
  lib,
  package,
  flags,
}:
''
  # Atuin's generated hooks call bare `atuin`, including during initialization.
  # Pin their PATH to the configured package even before a user profile is ready.
  # History integration is optional if that executable is not yet available.
  if [[ $options[zle] = on && -x ${lib.escapeShellArg (lib.getExe package)} ]]; then
    export PATH="${package}/bin:$PATH"
    eval "$(${lib.escapeShellArg (lib.getExe package)} init zsh ${lib.escapeShellArgs flags})"
  fi
''
