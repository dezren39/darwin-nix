{
  lib,
  bun,
  darwin,
  gitMinimal,
  nodejs,
  python3Packages,
  sidepulseSrc,
  writableTmpDirAsHomeHook,
}:

python3Packages.buildPythonApplication rec {
  pname = "sidepulse-unwrapped";
  version = "0.1.0.dev20261227";
  pyproject = true;

  # `sidepulse-src` is pinned to the upstream revision this ordered patch stack
  # applies to (4fb9f1d, 2026-12-27). Each patch's header records its source and
  # base, and all apply at zero fuzz. The patches are file-disjoint and grouped
  # by subsystem; docs/sidepulse-customisations.md says what each one carries.
  # Porting history: dezren39/darwin-nix#327.
  src = sidepulseSrc;

  # The source has no .git, so tell setuptools-scm the revision: SidePulse's
  # daily update check compares it with upstream main, and without it can only
  # report that it could not check.
  env.SETUPTOOLS_SCM_PRETEND_METADATA = ''{node="g${sidepulseSrc.shortRev}"}'';

  patches = [
    ./../../patches/sidepulse-01-runtime.patch
    ./../../patches/sidepulse-02-state.patch
    ./../../patches/sidepulse-03-display.patch
    ./../../patches/sidepulse-04-opencode-t3.patch
    ./../../patches/sidepulse-05-menu.patch
    ./../../patches/sidepulse-06-tests.patch
  ];

  # ScriptingBridge is guarded as an optional feature and nixpkgs does not
  # package it, hence dontCheckRuntimeDeps below.
  dependencies = [
    python3Packages.pyobjc-framework-Cocoa
    python3Packages.pyobjc-framework-Quartz
    python3Packages.pyobjc-framework-WebKit
    python3Packages.watchdog
    python3Packages.tomlkit
    # Upstream added `qrcode` for the iPhone-pairing QR codes in `links.py`.
    python3Packages.qrcode
    # Upstream 05bc5ed: SPC2 USB control for a Dot on a read-only mount.
    python3Packages.libusb-package
  ];

  nativeBuildInputs = [
    python3Packages.setuptools
    python3Packages.setuptools-scm
  ];
  nativeCheckInputs = [
    python3Packages.pytestCheckHook
    # Drives the OpenCode v2 plugin through a fake plugin context;
    # those tests skip themselves without node.
    nodejs
    # OpenCode runs plugins on Bun, whose sockets differ from Node's: the
    # plugin's socket test runs under both.
    bun
    # Upstream's update-check tests build a scratch repository.
    gitMinimal
    # Upstream's device_write_lock (05bc5ed) keeps its lock files under
    # ~/.cache/sidepulse; the sandbox's /homeless-shelter is read-only.
    writableTmpDirAsHomeHook
  ];
  dontCheckRuntimeDeps = true;
  # Upstream's installer tests run setup.sh in a pseudo-terminal. GNU stty from
  # the build's PATH cannot apply its settings on macOS; a real Mac uses BSD stty.
  preCheck = ''
    mkdir -p "$TMPDIR/bsd-stty"
    ln -s ${darwin.adv_cmds}/bin/stty "$TMPDIR/bsd-stty/stty"
    export PATH="$TMPDIR/bsd-stty:$PATH"
  '';

  # Each of these also fails on unpatched upstream in this build environment.
  disabledTests = [
    # nixpkgs does not package pyobjc-framework-ScriptingBridge, which the
    # metadata declares and status_bar.py imports optionally.
    "test_declared_dependencies_are_installed"
    "test_guarded_optional_imports_are_reachable_or_optional"
    # The build user has no GUI session, so `/usr/bin/open` and the pasteboard
    # fail.
    "test_chat_opener_has_a_named_stable_bundle_and_private_launch"
    "test_custom_animation_editor_command_c_copies_selected_program"
    # pip sees the build's PYTHONPATH and installs no dependencies into the
    # clean virtualenv, which the test then runs without that path.
    "test_console_scripts_run"
    "test_declared_frameworks_are_actually_installed"
    "test_every_shipped_module_imports_after_plain_install"
    "test_hook_works_from_the_installed_package"
    "test_installed_hook_command_points_at_the_installed_package"
    "test_status_bar_imports_after_plain_install"
  ];

  pythonImportsCheck = [ "sidepulse" ];

  meta = {
    description = "Command-line and macOS tools for SidePulse Pro and SidePulse Dot";
    homepage = "https://sidepulse.io";
    license = lib.licenses.mit;
    mainProgram = "sidepulse";
    platforms = lib.platforms.darwin;
  };
}
