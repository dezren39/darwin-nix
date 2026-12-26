# https://github.com/dustinlyons/nixos-config/blob/main/modules/darwin
# https://github.com/dustinlyons/nixos-config/blob/main/modules/darwin/dock/default.nix
#
{
  config,
  pkgs,
  lib,
  inputs,
  system,
  ...
}:
let
  serviceEvents = inputs.self.packages.${system}.service-events;
  serviceEvent = "${serviceEvents}/bin/service-event";
  serviceEventAsPrimaryUser = pkgs.writeShellScript "service-event-as-primary-user" ''
    set -euo pipefail
    primary_uid=$(/usr/bin/id -u ${config.system.primaryUser})
    # -H: sudo keeps root's HOME (/var/root) otherwise, and service-event
    # writes under $HOME/Library/Logs (switch-20261117T180205.log: "cannot
    # write /var/root/Library/Logs/nix-services/events.jsonl").
    exec /bin/launchctl asuser "$primary_uid" \
      /usr/bin/sudo -H -u ${config.system.primaryUser} \
      ${serviceEvent} "$@"
  '';
  # Prefix for LaunchAgents whose program is a /nix/store path: launchd execs
  # stock /bin/sh, which waits for the program and its interpreter and then
  # execs the original argv unchanged (launchd-wait-exec.sh; openchamber.nix
  # uses the same file). Without it, a store path that is not reachable yet
  # at login fails with EX_CONFIG (78) and launchd parks the job.
  launchdWaitExec = [
    "/bin/sh"
    "-c"
    (builtins.readFile ./launchd-wait-exec.sh)
  ];
in
lib.recursiveUpdate {
  imports = [
    ./systemPackages.nix
    ./brews.nix
    ./casks.nix
    ./masApps.nix
    ./services.nix
    # OpenChamber server agent + desktop client; see the header there.
    ./openchamber.nix
    ./program-chrome.nix
    ./mcpx-agent.nix
    ./opencode-tmp-guard.nix
    ./opencode-prune-report.nix
    ./opencode-db-protection.nix
    # ./home.nix
  ];

  # =========================================================================
  # System-wide git safety — applies to ALL users, ALL git binaries
  # =========================================================================

  # Patterns file at /etc/gitignore
  environment.etc."gitignore".text = ''
    # codedb snapshots — never commit anywhere
    codedb.snapshot

    # Session/worktree bootstrap sentinel -- dropped by whatever set up the
    # worktree (uv sync / bun install done), never created by any repo's own
    # scripts (grepped operations-portal; zero hits). Found untracked in 19 of
    # 34 ~/.local/share/opencode/worktree checkouts, which is exactly what was
    # keeping clean.sh's clean-tree gate from ever seeing them as idle.
    .bootstrap-done
  '';

  # System gitconfig at /etc/gitconfig, generated from the SAME single source of
  # truth as the per-user config (gitSettings.nix, imported by homePrograms.nix
  # as programs.git.settings). Putting it at system scope means every git
  # invocation picks it up — the nix git, Apple's /usr/bin/git, and root during
  # activation or clean.sh — not just this user's interactive shells.
  # System scope is lowest precedence, so the user config still wins on conflict.
  # One generated file, referenced twice. /etc/gitconfig is what git reads via
  # GIT_CONFIG_SYSTEM; /var/root/.gitconfig is what root reads when sudo has
  # stripped that variable. Symlinking both at the same store path means they
  # cannot drift, and nothing is copied at activation time.
  environment.etc."gitconfig".source = pkgs.writeText "gitconfig" (
    lib.generators.toGitINI (
      lib.recursiveUpdate (import ./gitSettings.nix) {
        core.excludesFile = "/etc/gitignore";
        # System scope is read by ROOT (activation, the git-maintenance daemon,
        # clean.sh, `sudo git`). When root runs git with core.fsmonitor=true it
        # spawns the fsmonitor daemon and leaves root-owned cookie files in every
        # repo, which then block `rm` (repo deletion needs sudo). Disable it for
        # the system/root config only — the user's global ~/.config/git/config
        # still sets core.fsmonitor = true and wins by precedence, so interactive
        # user git keeps the fast daemon.
        core.fsmonitor = false;
      }
    )
  );

  # Force nix-packaged git to read /etc/gitconfig (it normally reads $nixStore/etc/gitconfig)
  environment.variables.COPILOT_MODEL = "claude-opus-5.5";
  environment.variables.GIT_CONFIG_SYSTEM = "/etc/gitconfig"; # List packages installed in system profile. To search by name, run:
  # $ nix-env -qaP | grep wget

  # The one OpenCode database, for every opencode and OpenChamber however
  # started (shell, launchd, GUI, `nix run`). The opencode wrapper forces the
  # same absolute path (flake.nix mkPackages); this covers OpenChamber's own
  # server, which reads OPENCODE_DB directly for route stats and the v1 top-up,
  # and anything that reaches the fork's binary without the wrapper. Mirrored in
  # launchd.user.envVariables and homeUser.nix sessionVariables because each
  # reaches a context the others do not.
  environment.variables.OPENCODE_DB = "/Users/drewry.pope/.local/share/opencode/opencode.db";
  # The OpenChamber desktop app reads these from the login shell's environment
  # (packages/electron/README.md: "Desktop imports this from the user's
  # login-shell environment"), not only from launchd's. launchd.user.envVariables
  # below is set by `launchctl setenv` during activation only, so it is gone
  # after every reboot until the next successful switch. On 2026-10-21 the app
  # started at login without them, ran its own server (0.0.0.0:57123) and
  # OpenCode next to the launchd agent's, and the two managers killed each
  # other's OpenCode every 30 minutes through the shared
  # ~/.config/openchamber/managed-opencode state (dezren39/darwin-nix#670). Exported
  # here they are in every login shell, so the app always attaches to the
  # agent's server instead.
  environment.variables.OPENCHAMBER_SERVER_URL = "http://127.0.0.1:3000";
  environment.variables.OPENCHAMBER_SKIP_LOCAL_SERVER = "1";

  nixpkgs = {
    # TODO: module nixpkgs
    hostPlatform = "aarch64-darwin";
    config = {
      allowUnfree = true;
      #cudaSupport = true;
      #cudaCapabilities = ["8.0"];
      allowBroken = true;
      allowInsecure = false;
      allowUnsupportedSystem = true;
    };
    overlays = [
      inputs.fenix.overlays.default
      (final: prev: {
        alt-tab-debug = final.callPackage ./pkgs/alt-tab-debug.nix { };
        noTunes = final.callPackage ./pkgs/noTunes.nix { };
      })
      # Work around cctools ld crashing until nixpkgs#536365 reaches unstable.
      (final: prev: {
        cargo-watch = prev.cargo-watch.overrideAttrs (old: {
          nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ final.llvmPackages.lld ];
          env = (old.env or { }) // {
            NIX_CFLAGS_LINK = "-fuse-ld=${lib.getExe' final.llvmPackages.lld "ld64.lld"}";
          };
        });
        sketchybar = prev.sketchybar.overrideAttrs (old: {
          nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ final.llvmPackages.lld ];
          env = (old.env or { }) // {
            NIX_CFLAGS_LINK = "-fuse-ld=${lib.getExe' final.llvmPackages.lld "ld64.lld"}";
          };
        });
      })
      # rsync 3.5.0's CVE-2026-53801 fix (secure_opendir()/open_sender_source_path())
      # has a regression: an absolute symlink to a file outside the transfer root
      # (e.g. openchamber-desktop's Contents/Resources/opencode-cli/opencode, a
      # symlink straight to a different nix store path) makes `hash_file_by_path`
      # report ELOOP ("Too many levels of symbolic links") even though there is no
      # loop at all -- see RsyncProject/rsync#1087. nix-darwin's own system
      # activation uses `rsync --copy-unsafe-links` to materialize
      # /Applications/Nix Apps, so this broke every switch that bundles such a
      # symlink. Fixed upstream in 3.5.1 (2026-09-21, PR #1088); override until
      # nixpkgs itself carries 3.5.1.
      (final: prev: {
        rsync = prev.rsync.overrideAttrs (old: {
          version = "3.5.1";
          src = prev.fetchurl {
            url = "mirror://samba/rsync/src/rsync-3.5.1.tar.gz";
            hash = "sha256-xV+cncEPuL7Dl7OZoP3e1TzJotjjCJG7DWNyTSXDe+8=";
          };
          # 3.5.1 added optional IDN support (NEWS) but its configure script
          # hard-fails when libidn2 is absent instead of just disabling it;
          # nixpkgs's rsync expression does not build libidn2 in. Not needed
          # for anything this repo uses rsync for.
          configureFlags = (old.configureFlags or [ ]) ++ [ "--disable-idn" ];
        });
      })
      # (final: prev: {
      #   helium =
      #     (import inputs.nixpkgs-helium {
      #       inherit (prev) system;
      #       config = prev.config;
      #     }).helium;
      # })
    ];
  };

  # nix.package = pkgs.nix # disabled because using determinate nix

  # TODO: module system
  system = {
    configurationRevision = inputs.self.rev or inputs.self.dirtyRev or null; # Set Git commit hash for darwin-version.
    stateVersion = 5;
    defaults = {
      LaunchServices = {
        LSQuarantine = false;
      };

      NSGlobalDomain = {
        AppleShowAllExtensions = true;
        ApplePressAndHoldEnabled = false;

        # 120, 90, 60, 30, 12, 6, 2
        KeyRepeat = 2;

        # 120, 94, 68, 35, 25, 15
        InitialKeyRepeat = 15;

        "com.apple.mouse.tapBehavior" = 1;
        "com.apple.sound.beep.volume" = 0.0;
        "com.apple.sound.beep.feedback" = 0;

        # Auto-hide menu bar on desktop — reclaims notch row, shows on hover
        _HIHideMenuBar = true;
      };

      # Matches what was already live on this machine (set manually, probably
      # through System Settings at some point): codified here so it survives
      # a fresh install or full reset instead of only existing by accident.
      # mouse-over-hilite-stack and orientation are left out deliberately --
      # both were unset live, meaning they already sit at the OS default
      # (orientation bottom, no hover-highlight), so forcing a value here
      # would be a no-op at best and a silent behavior change if that default
      # ever shifts upstream.
      dock = {
        autohide = true;
        show-recents = false;
        launchanim = false;
        tilesize = 16;
      };

      finder = {
        _FXShowPosixPathInTitle = false;
        # Path bar: a breadcrumb trail along the bottom of every Finder window
        # showing the full path to the current folder (click any segment to
        # jump there) -- the closest match to Explorer's address bar, though
        # it's read-only rather than an editable/typeable field.
        ShowPathbar = true;
        # Status bar: item count and free space, same row.
        ShowStatusBar = true;
        # Default view for any folder that has no per-folder override saved
        # (see the Pictures/Movies icon-view override in postActivation).
        FXPreferredViewStyle = "Nlsv"; # List view
      };

      trackpad = {
        Clicking = true;
        TrackpadThreeFingerDrag = true;
      };

      # =====================================================================
      # Spotlight — trim search categories and disable noisy result types
      # =====================================================================
      CustomUserPreferences = {
        "com.apple.Spotlight" = {
          # Results from Clipboard (macOS Tahoe 26.1+): System Settings has no
          # documented defaults key, found by diffing `defaults read` across
          # every domain before/after toggling it manually. PasteboardHistoryEnabled
          # is the on/off switch; PasteboardHistoryTimeout is retention in
          # seconds (1800 = 30 min, 28800 = 8 hours [default], 604800 = 7 days,
          # the three choices System Settings itself offers). Some users report
          # the GUI toggle reverting to on after reboot on 26.1/26.2 -- unclear
          # whether nix-darwin's activation script re-asserting this on every
          # rebuild helps or fights that same reset; worth checking after a
          # `darwin-rebuild switch` + reboot if it still misbehaves.
          PasteboardHistoryEnabled = true;
          PasteboardHistoryTimeout = 604800;

          # macOS 26.1's granular "Results from Apps" / "Results from System" /
          # "Results from File Providers" / "Show Related Content" toggles
          # (System Settings > Spotlight) are NOT the `orderedItems` list
          # below -- that is the older, coarser content-TYPE category list
          # (documents, PDFs, music...) and both mechanisms are active
          # simultaneously on this OS version. This one is an inverted
          # disable-list: an identifier's PRESENCE here means its toggle is
          # OFF; an identifier's ABSENCE means ON (the default for anything
          # Spotlight has never been told about). Confirmed by diffing this
          # exact array against a screenshot of System Settings with every
          # item off except "Apps" (System) and Clipboard (handled above) --
          # "Apps" has no entry here, matching its default-on state.
          #
          # Caveat inherent to the disable-list model, not fixable from nix:
          # a newly installed app is not in this list, so it starts enabled
          # in Spotlight until someone turns it off in System Settings and
          # this array is recaptured (same `defaults read com.apple.Spotlight`
          # diff used to find this key in the first place).
          EnabledPreferenceRules = [
            "Custom.relatedContents" # Show Related Content
            "FileProvider.com.microsoft.OneDrive.FileProvider/OneDrive - Vertex, Inc"
            "com.apple.AppStore"
            "com.apple.iBooksX" # Books
            "com.apple.calculator"
            "com.apple.iCal" # Calendar
            "com.apple.AddressBook" # Contacts
            "com.apple.Dictionary"
            "com.apple.freeform"
            "com.apple.mail"
            "com.microsoft.Excel"
            "com.apple.Notes"
            "com.microsoft.OneDrive"
            "com.apple.Photos"
            "com.apple.podcasts"
            "com.apple.reminders"
            "com.apple.Safari"
            "com.apple.shortcuts"
            "com.apple.systempreferences" # System Settings
            "com.apple.tips"
            "com.apple.VoiceMemos"
            "com.microsoft.rdc.macos" # Windows App
            "System.files"
            "System.folders"
            "System.iphoneApps"
            "System.menuItems"
            # System.apps deliberately absent: that is the one left on.
          ];

          orderedItems = [
            {
              enabled = true;
              name = "APPLICATIONS";
            }
            {
              enabled = true;
              name = "SYSTEM_PREFS";
            }
            {
              enabled = true;
              name = "MENU_EXPRESSION";
            } # Calculator
            {
              enabled = true;
              name = "MENU_CONVERSION";
            } # Unit conversion
            {
              enabled = true;
              name = "MENU_DEFINITION";
            } # Dictionary
            {
              enabled = false;
              name = "DIRECTORIES";
            } # Folders
            {
              enabled = false;
              name = "PDF";
            }
            {
              enabled = false;
              name = "DOCUMENTS";
            }
            {
              enabled = false;
              name = "FONTS";
            }
            {
              enabled = false;
              name = "MESSAGES";
            }
            {
              enabled = false;
              name = "CONTACT";
            }
            {
              enabled = false;
              name = "EVENT_TODO";
            }
            {
              enabled = false;
              name = "IMAGES";
            }
            {
              enabled = false;
              name = "BOOKMARKS";
            }
            {
              enabled = false;
              name = "MUSIC";
            }
            {
              enabled = false;
              name = "MOVIES";
            }
            {
              enabled = false;
              name = "PRESENTATIONS";
            }
            {
              enabled = false;
              name = "SPREADSHEETS";
            }
            {
              enabled = false;
              name = "SOURCE";
            }
            {
              enabled = false;
              name = "MENU_OTHER";
            }
            {
              enabled = false;
              name = "MENU_WEBSEARCH";
            } # Siri suggestions
            {
              enabled = false;
              name = "MENU_SPOTLIGHT_SUGGESTIONS";
            }
          ];
        };

        # Screenshots: keep the Desktop clean by redirecting saves into their
        # own folder (nix-darwin has no typed `screencapture` option, so this
        # goes through the same raw CustomUserPreferences path as Spotlight
        # above). The directory itself has to exist before screencapture will
        # honor `location` -- created in homeUser.nix's activation.
        "com.apple.screencapture" = {
          location = "~/Pictures/Screenshots";
        };

        # "Help Apple Improve Search" (System Settings > Spotlight, bottom of
        # the page): found the same way as everything else here, by diffing
        # `defaults read` across every domain before/after flipping the
        # toggle. 0 = never asked, 1 = opted in, 2 = opted out (off, this
        # setting). Lives in a different domain than the rest of Spotlight's
        # settings because it's actually a Siri/assistant data-sharing
        # preference, not a Spotlight one.
        "com.apple.assistant.support" = {
          "Search Queries Data Sharing Status" = 2;
        };

        # Pin new documents' Save dialog to default to local disk, not
        # iCloud Drive.
        NSGlobalDomain = {
          NSDocumentSaveNewDocumentsToCloud = false;
        };
      };
    };

    # keyboard = {
    #   enableKeyMapping = true;
    #   remapCapsLockToControl = true;
    # };
  };

  # TODO: module users
  users.users."drewry.pope" = {
    name = "drewry.pope";
    home = "/Users/drewry.pope";
  };
  # TODO: module home-manager
  home-manager = {

    useGlobalPkgs = true;
    useUserPackages = true;
    users = {
      # TODO: module per-user home manager
      "drewry.pope" = import ./homeUser.nix;
    };
    sharedModules = [
      inputs.mac-app-util.homeManagerModules.default
      inputs.sops-nix.homeManagerModules.sops
    ];
    extraSpecialArgs = {
      inherit inputs system;
    };
    backupFileExtension = ".backup";
  };
  # TODO: module nix-homebrew
  nix-homebrew = {
    enable = true;
    enableRosetta = true;
    user = "drewry.pope";
    # Workaround: nix-homebrew uses Ruby 4.0 but brew vendors gems under ruby/3.4.0.
    # bundler/setup.rb resolves to ruby/4.0.0/ which doesn't exist, so gems like
    # sorbet-runtime fail to load. Also, install_bundler_gems! tries to write into the
    # read-only Nix store (gems.rb mkpath). Fix both by:
    # 1. Symlinking ruby/4.0.0 → 3.4.0 so bundler/setup.rb finds vendored gems
    # 2. Setting HOMEBREW_SKIP_INITIAL_GEM_INSTALL to prevent writes to Nix store
    # ref: https://github.com/zhaofengli/nix-homebrew/issues/35
    # Ruby 4.0 symlink workaround removed — brew 5.1.11 ships with ruby/4.0.0 natively
    package = inputs.brew-src;
    extraEnv.HOMEBREW_SKIP_INITIAL_GEM_INSTALL = "1";
    taps = {
      "homebrew/homebrew-core" = inputs.homebrew-core;
      "homebrew/homebrew-cask" = inputs.homebrew-cask;
      "homebrew/homebrew-bundle" = inputs.homebrew-bundle;
      # "homebrew/homebrew-services" = inputs.nixpkgs.legacyPackages."${pkgs.system}".applyPatches
      # {
      #   name = "homebrew-services-patched"; # https://github.com/zhaofengli/nix-homebrew/issues/13#issuecomment-2156223912
      #   src = inputs.homebrew-services;
      #   patches = [ ./homebrew-services.patch ];
      # };
      "null-dev/homebrew-firefox-profile-switcher" = inputs.homebrew-firefox-profile-switcher;
      "Dimentium/homebrew-autoraise" = inputs.homebrew-autoraise;
      "gromgit/homebrew-fuse" = inputs.homebrew-fuse;
      "gabrimatic/homebrew-local-whisper" = inputs.homebrew-local-whisper;
      # In-repo tap (#1791): vendors the onedrive cask at the build
      # installed on this machine (26.198.1011.0006). Upstream
      # homebrew-cask tracks Microsoft's Deferred ring and lags the
      # Production-ring build the machine self-updates to, so its pkg
      # refused the "downgrade" on every activation. See
      # homebrew-local/Casks/onedrive.rb for the retirement condition.
      "dezren39/homebrew-local" = pkgs.runCommandLocal "homebrew-local-tap" { } ''
        mkdir -p $out/Casks
        cp ${./homebrew-local/Casks/onedrive.rb} $out/Casks/onedrive.rb
      '';

    };
    mutableTaps = false;
    autoMigrate = true;
    # brew 6.x requires explicit trust for non-official taps (HOMEBREW_REQUIRE_TAP_TRUST).
    # nix-homebrew runs `brew trust` for these during activation so it is declarative and
    # survives fresh setups. Prefer specific formulae over whole-tap trust.
    # ref: https://github.com/zhaofengli/nix-homebrew README "trust" + https://docs.brew.sh/Tap-Trust
    trust = {
      casks = [
        "dezren39/local/onedrive"
      ];
      formulae = [
        "null-dev/firefox-profile-switcher/firefox-profile-switcher-connector"
        "dimentium/autoraise/autoraise"
        "gromgit/fuse/bindfs-mac"
        "gabrimatic/local-whisper/local-whisper"
      ];
    };
  };
  # TODO: module homebrew
  homebrew = {
    # https://github.com/BatteredBunny/brew-nix
    # https://github.com/jcszymansk/nixcasks
    enable = true;
    global = {
      # lockfiles
      # brewFile
      autoUpdate = true;
    };
    # brewOptions
    # caskArgsOptions
    # tapOptions
    onActivation = {
      autoUpdate = true;
      # Homebrew removed the `--cleanup` switch outright ("Calling the
      # `--cleanup` switch is disabled! There is no replacement."), which made
      # every activation fail. `--force-cleanup` is a different flag and is
      # still accepted — `brew bundle install --help` lists it — so the original
      # reason for pinning cleanup to "none" no longer holds. Left at "none"
      # anyway because switching to "uninstall" starts removing casks dropped
      # from casks.nix, which is a behavior change, not a build fix. The known
      # drift stands: renamed casks (handbrake -> handbrake-app) leave BOTH
      # installed, and ./clean only reports it.
      cleanup = "none";
      # Off here; simple-rebuild.sh's phase_activate runs the upgrade right
      # after activation instead, as you, on your own terminal.
      #
      # Measured 2026-10-02: activation runs brew through
      # `sudo --user=<you>`, and sudo 1.9.17 gives that command a fresh pty
      # (the outer shell was /dev/ttys005, brew saw /dev/ttys010). sudo's
      # credential is per-terminal, so every `sudo` brew made from inside
      # activation (pkg installers, root-owned apps) asked for Touch ID again:
      # `sudo -v` then that exact `sudo --user` chain then `sudo -n true`
      # returned "a password is required", while `sudo -n true` on the same
      # terminal returned 0. Run from the script, brew's sudo calls reuse the
      # one approval. Installing missing casks still happens in activation.
      upgrade = false;
      # No "--force": it makes `brew bundle` reinstall casks that are already
      # installed, which fails for self-updating apps that are newer than the
      # cask (google-chrome: permission denied on its own bundle; onedrive:
      # "A newer version is already installed") and for casks whose download
      # URL has gone stale (safari-technology-preview 403), aborting activation.
      extraFlags = [
        "--verbose"
      ];
    };
    # caskArgs
    taps = builtins.attrNames config.nix-homebrew.taps;
    # brewfile
    # extraConfig
    # whalebrews
    # preInstalledAndNotFoundInNixOrBrewOrAppStore = [ # apps that are pre-installed on a macOS but not found in nixpkgs, homebrew, or the Mac App Store
    #   "arctic-wolf-agent-manager"
    #   "arctic-wolf-agent-notifier"
    #   "company-portal"
    #   "jamf-connect"
    #   "thousandeyes-endpoint-agent"
    #   "vertex-inc--self-service"
    #   "workday"
    # ];
  };
  nix = {
    # Determinate Nix owns the daemon and nix.conf. With this false nix-darwin
    # writes no Nix config, so `nix.settings` and `nix.package` here are inert;
    # settings go through determinateNix.customSettings (nix.settings.nix), and
    # the Nix version comes from `sudo determinate-nixd upgrade`.
    enable = false;
  };
  #   configureBuildUsers = true;
  #   extraOptions = ''
  #     extra-nix-path = nixpkgs=flake:nixpkgs
  #     upgrade-nix-store-path-url = https://install.determinate.systems/nix-upgrade/stable/universal
  #   '';
  #   gc = {
  #     user = "root";
  #     automatic = true;
  #     interval = { Weekday = 0; Hour = 2; Minute = 0; };
  #     options = "--delete-older-than 30d";
  #   };
  # };
  # system.checks.verifyNixPath = false;
  system.primaryUser = "drewry.pope";

  # Authenticate sudo with Touch ID (and the Watch), instead of typing a
  # password.
  #
  # There is no macOS *group* that grants passwordless root. Membership of
  # `admin` is what lets you sudo at all; it does not remove the prompt, and
  # macOS has no equivalent of a NOPASSWD group. The prompt is a PAM decision,
  # so PAM is where it is changed.
  #
  # What this does and does not buy:
  #   - interactive `sudo` / `just switch`: touch the sensor, no typing.
  #   - unattended `sudo`: still blocked. Touch ID needs a physical touch, so
  #     an agent running `just switch` with nobody at the machine will sit on
  #     the prompt until something kills it -- which is exactly what happened
  #     on 2026-10-01, for 40 minutes, reported as exit 0. Use `just build`
  #     for unattended verification; only activation needs root at all.
  #
  # `reattach` is required for Touch ID to work inside tmux/screen, where the
  # session is detached from the GUI and pam_tid otherwise fails silently.
  security.pam.services.sudo_local = {
    enable = true;
    touchIdAuth = true;
    watchIdAuth = true;
    reattach = true;
  };

  # How long sudo remembers you, in minutes. macOS compiles in 5.
  #
  # Scope is unchanged: macOS defaults to tty_tickets, so the credential is
  # per-terminal. That is why one `just switch` authenticates once for its four
  # sudo calls, while `just build` in one window and `just activate` in another
  # authenticate twice. Raising the timeout does not merge those -- only
  # `timestamp_type=global` would, and that lets any terminal, including one a
  # background process opens, inherit the credential. Not set.
  #
  # Lands in /etc/sudoers.d/10-nix-darwin-extra-config, beside the terminfo
  # env_keep lines security.sudo.keepTerminfo generates. sudoers.d is read in
  # lexical order and later Defaults win; the only other file here is Rancher's
  # zzzzz-rancher-desktop-lima, which defines command rules rather than
  # Defaults, so nothing contends.
  security.sudo.extraConfig = ''
    Defaults timestamp_timeout=15
  '';

  # macFUSE has to be installed before nix-darwin's `brew bundle` runs, because
  # bindfs-mac (brews.nix) refuses to install without it and bundle installs
  # every formula before any cask, so the macfuse cask in casks.nix is too late
  # on a fresh Mac. nix-homebrew's setup-homebrew is mkBefore (order 500) in
  # activationScripts.homebrew and nix-darwin's own text is order 1000, so order
  # 600 runs after brew exists and before the bundle. Failure only warns.
  system.activationScripts.homebrew.text = lib.mkOrder 600 ''
    if [ -x /opt/homebrew/bin/brew ] && ! /usr/bin/sudo --user=${config.system.primaryUser} --set-home \
      /opt/homebrew/bin/brew list --cask macfuse >/dev/null 2>&1; then
      echo "installing macfuse cask before brew bundle (bindfs-mac requires it)..." >&2
      /usr/bin/sudo --user=${config.system.primaryUser} --set-home \
        env HOMEBREW_NO_AUTO_UPDATE=1 /opt/homebrew/bin/brew install --cask macfuse ||
        echo "warning: macfuse install failed; bindfs-mac may fail" >&2
    fi

    # #1791: google-chrome and onedrive exist on this machine outside
    # brew, and `brew bundle` reads both as missing, so it used to fail
    # on them every activation (root-owned Chrome bundle: chgrp
    # "Operation not permitted" on every file; OneDrive newer than the
    # upstream cask: its pkg refuses the downgrade).
    # brew-adopt-unmanaged.sh brings both under brew here, still before
    # the bundle: it chowns Chrome's bundle to the primary user and
    # adopts it (`brew install --cask --adopt`: receipt-only for
    # auto_updates casks), and for OneDrive it guards the vendored pin
    # in the dezren39/homebrew-local tap (same-version pkg install by
    # the bundle writes the receipt). Unlike the macfuse install above
    # it is NOT warn-only: its two exit-1 states (Chrome still
    # foreign-owned after chown; OneDrive self-updated past the
    # vendored pin before adoption) are exactly the states that would
    # fail the bundle anyway, and failing here names the remedy in
    # plain words instead of brew's chgrp wall or the installer's
    # refusal. (Same text block as macfuse because a module file can
    # only define this option once.)
    if [ -x /opt/homebrew/bin/brew ]; then
      /run/current-system/sw/bin/bash ${./brew-adopt-unmanaged.sh} ${config.system.primaryUser}
    fi
  '';

  # Restart skhd after rebuild so config changes take effect
  # Fix Spotlight indexing and exclude noisy directories
  # Clean up stale Caskroom artifacts before homebrew runs (e.g. after cask renames)
  system.activationScripts.preActivation.text = ''
    stale_casks="mkvtoolnix-app"
    for stale in $stale_casks; do
      if [ -e "/opt/homebrew/Caskroom/$stale" ]; then
        echo "Removing stale Caskroom: $stale"
        rm -rf "/opt/homebrew/Caskroom/$stale"
      fi
    done
  '';

  # SidePulse's lid-closed LED feature needs passwordless `pmset -a disablesleep`.
  # Upstream ships this as a GUI prompt that opens Terminal and asks for a sudo
  # password (`sidepulse status-bar install-sleep-helper`). Installing the same
  # rule here makes it reproducible and removes the interactive step.
  #
  # Deliberately NOT environment.etc: that symlinks through /etc/static, and
  # nix-darwin refuses to take over an /etc path that already exists as a real
  # file -- which this one does, because the GUI installer already wrote it.
  # Writing it directly also lets us match upstream's bytes exactly and validate
  # with visudo before moving it into place.
  #
  # Must stay byte-identical to sleep_helper_sudoers_rule() in
  # src/sidepulse/lid_sleep.py, or sidepulse decides the file drifted and
  # re-prompts on every launch.
  system.activationScripts.extraActivation.text = ''
    sidepulseSudoers=/etc/sudoers.d/sidepulse-disablesleep
    sidepulseRule='${config.system.primaryUser} ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1'

    if [ "$(cat "$sidepulseSudoers" 2>/dev/null)" != "$sidepulseRule" ]; then
      echo "installing $sidepulseSudoers" >&2
      sidepulseTmp="$(/usr/bin/mktemp /etc/sudoers.d/.sidepulse-disablesleep.XXXXXX)"
      printf '%s\n' "$sidepulseRule" > "$sidepulseTmp"
      /usr/sbin/chown root:wheel "$sidepulseTmp"
      /bin/chmod 0440 "$sidepulseTmp"
      # Never install a sudoers file that does not parse -- a bad one can lock
      # sudo out entirely.
      if /usr/sbin/visudo -cf "$sidepulseTmp" >/dev/null; then
        /bin/mv "$sidepulseTmp" "$sidepulseSudoers"
      else
        /bin/rm -f "$sidepulseTmp"
        echo "sidepulse sudoers rule failed visudo validation; not installed" >&2
      fi
    fi
  '';

  system.activationScripts.postActivation.text = ''
    # =====================================================================
    # Menu bar / notch space — auto-hide + tighter icon spacing
    # =====================================================================
    # Hide menu bar in fullscreen (apps use full screen beside notch)
    /usr/bin/defaults write -g AppleMenuBarVisibleInFullscreen -bool false

    # Reduce menu bar icon spacing so more fits beside the notch
    /usr/bin/defaults -currentHost write -globalDomain NSStatusItemSpacing -int 6
    /usr/bin/defaults -currentHost write -globalDomain NSStatusItemSelectionPadding -int 6

    # Disable font smoothing (subpixel antialiasing) for sharper text on retina
    /usr/bin/defaults -currentHost write -g AppleFontSmoothing -int 0

    if /bin/launchctl list | grep -q org.nixos.skhd; then
      /bin/launchctl kickstart -k "gui/$(id -u)/org.nixos.skhd" || true
    fi

    # Xcode and the Command Line Tools ask for their license to be accepted
    # again after each update, and until then xcodebuild (and builds that
    # call it) fail with "You have not agreed to the Xcode license". Accept it
    # here when it is pending; a no-op otherwise.
    if /usr/bin/xcode-select -p >/dev/null 2>&1 && ! /usr/bin/xcodebuild -license check >/dev/null 2>&1; then
      echo "accepting the Xcode license (xcodebuild -license accept)" >&2
      /usr/bin/xcodebuild -license accept || true
    fi

    # Root's git: /etc/gitconfig already applies at system scope, but root has no
    # global config of its own, so `sudo git` and clean.sh's root git calls miss
    # anything a future change puts at global scope only. Pin root's global scope
    # to the same generated file.
    ln -sfn /etc/gitconfig /var/root/.gitconfig


    # =====================================================================
    # Default browser
    # =====================================================================
    # macOS has no nix-darwin option for this: the default browser is a
    # LaunchServices URL-scheme handler, stored PER USER in
    # ~/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist
    # Activation runs as root, so duti must be run as the primary user or it
    # would set root's handlers instead.
    #
    # Declaring it here means an app reinstall (or a cask being removed and
    # restored) can never silently leave the default pointing somewhere else.
    # Idempotent: duti rewrites the same value and exits 0 when already set.
    # Exception: re-asserting an ALREADY-correct https handler can return
    # error -54 (LaunchServices refusing a redundant write). That is harmless
    # and the handler stays correct, hence `|| true` rather than a hard fail.
    #
    # NOTE: LaunchServices keeps the handler keyed by bundle id even while the
    # app is absent, so this survives uninstall/reinstall cycles by itself --
    # this just guarantees it.
    #
    # Zen stable and Zen Twilight share bundle id app.zen-browser.zen, so the
    # stock handler cannot distinguish them -- AND launching the stock bundle
    # directly bypasses `--remote-debugging-port` (Firefox 160 / Zen 1.24t have
    # no profile pref that starts WebDriver BiDi without that CLI flag).
    # Pinning LaunchServices URL/document handlers to the BiDi launcher app in
    # `/Applications/Nix Apps` (installed by firefoxFamilyBidi in
    # systemPackages.nix, with CFBundleURLTypes/CFBundleDocumentTypes declared)
    # ensures cold-starting the default browser from any link click opens Zen
    # Twilight with WebDriver BiDi listening on 127.0.0.1:19227 (or Zen BiDi on
    # 19226 if Twilight.app is absent), falling back to stock app.zen-browser.zen
    # only if neither Nix launcher app exists yet.
    default_browser_app=""
    default_browser_id=""
    if [ -d "/Applications/Twilight.app" ] && [ -d "/Applications/Nix Apps/Zen Twilight BiDi.app" ]; then
      default_browser_app="/Applications/Nix Apps/Zen Twilight BiDi.app"
      default_browser_id="local.drewrypope.zen-twilight-bidi"
    elif [ -d "/Applications/Zen.app" ] && [ -d "/Applications/Nix Apps/Zen BiDi.app" ]; then
      default_browser_app="/Applications/Nix Apps/Zen BiDi.app"
      default_browser_id="local.drewrypope.zen-bidi"
    else
      for candidate in /Applications/Twilight.app /Applications/Zen.app; do
        [ -d "$candidate" ] && {
          default_browser_app="$candidate"
          default_browser_id="app.zen-browser.zen"
          break
        }
      done
    fi
    if [ -n "$default_browser_app" ]; then
      primary_uid_browser=$(/usr/bin/id -u ${config.system.primaryUser})
      /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
        -f "$default_browser_app" 2>/dev/null || true
      for scheme in http https; do
        /usr/bin/sudo -u ${config.system.primaryUser} \
          /usr/bin/launchctl asuser "$primary_uid_browser" \
          ${pkgs.duti}/bin/duti -s "$default_browser_id" "$scheme" 2>/dev/null || true
      done
      # HTML documents opened from Finder
      /usr/bin/sudo -u ${config.system.primaryUser} \
        /usr/bin/launchctl asuser "$primary_uid_browser" \
        ${pkgs.duti}/bin/duti -s "$default_browser_id" public.html all 2>/dev/null || true
    fi

    # =====================================================================
    # Safari & Safari Technology Preview WebDriver / BiDi / MCP authorization
    # =====================================================================
    # Authorize safaridriver non-interactively as root so WebDriver, WebDriver
    # BiDi (`safari-bidi` / `safari-tp-bidi`), and `safaridriver --mcp` never
    # stop on a macOS admin password dialog. Note: macOS SIP still requires the
    # one-time Safari > Settings > Developer > "Allow remote automation" UI
    # checkbox for each Safari build the user wants automated.
    if [ -x /usr/bin/safaridriver ]; then
      /usr/bin/safaridriver --enable 2>/dev/null || true
    fi
    if [ -x "/Applications/Safari Technology Preview.app/Contents/MacOS/safaridriver" ]; then
      "/Applications/Safari Technology Preview.app/Contents/MacOS/safaridriver" --enable 2>/dev/null || true
    fi

    # =====================================================================
    # Finder per-folder view: Pictures/Movies default to icon view (thumbnails)
    # =====================================================================
    # system.defaults.finder.FXPreferredViewStyle above sets the GLOBAL
    # default (list view) for any folder that has no saved view of its own.
    # There is no `defaults write` equivalent for a single folder -- macOS
    # stores a per-folder override in that folder's .DS_Store, and the only
    # way to write one is to have Finder itself open the folder and set its
    # view, exactly like a user choosing View > as Icons would. Gated behind
    # a marker so it only runs once per machine instead of flashing Finder
    # windows open/closed on every rebuild; delete the marker to re-apply.
    #
    # Requires Finder to grant Automation access to whatever runs this
    # (System Settings > Privacy & Security > Automation) -- on a
    # Jamf-managed Mac that may be blocked by MDM profile, in which case this
    # prints a warning, leaves no marker (so it retries next switch), and the
    # folders keep whatever view they already have.
    # /var/db rather than /var/lib: the latter is not part of stock macOS.
    finder_view_marker="/var/db/.nix-darwin-finder-media-icon-view"
    if [ ! -e "$finder_view_marker" ]; then
      primary_uid_finder=$(/usr/bin/id -u ${config.system.primaryUser})
      /bin/launchctl asuser "$primary_uid_finder" \
        /usr/bin/sudo -u ${config.system.primaryUser} /usr/bin/osascript -e '
        tell application "Finder"
          repeat with targetFolder in {(path to pictures folder), (path to movies folder)}
            open targetFolder
            tell front Finder window
              set current view to icon view
              set shows icon preview of its icon view options to true
              close
            end tell
          end repeat
        end tell
        ' >/dev/null 2>&1 \
        && /usr/bin/touch "$finder_view_marker" \
        || echo "Finder automation unavailable; skipped Pictures/Movies view override" >&2
    fi

    # Run the guarded Colima startup check after every switch.
    primary_uid=$(/usr/bin/id -u ${config.system.primaryUser})
    /bin/launchctl asuser "$primary_uid" \
      /usr/bin/sudo -u ${config.system.primaryUser} \
      /bin/launchctl kickstart "gui/$primary_uid/org.nixos.colima" || true

    # =====================================================================
    # Spotlight indexing fixes
    # =====================================================================
    # On Apple Silicon, `/` is the sealed, read-only Signed System Volume.
    # Every writable user/data path lives on /System/Volumes/Data, so both the
    # health check and the rebuild must target the data volume — running them
    # against `/` is effectively a no-op.
    spotlight_volume="/System/Volumes/Data"

    # Disable Spotlight indexing on /nix (huge read-only store, never useful).
    # /nix is its own APFS volume, so the marker + mdutil cover the whole store,
    # including the nix cache under /nix/var.
    #
    # The Determinate installer mounts /nix `nobrowse` (/etc/fstab), and
    # Spotlight does not manage nobrowse volumes at all: `mdutil -s /nix` says
    # "unknown indexing state" and `mdutil -i off /nix` fails with -400,
    # printing both to stdout, so `2>/dev/null` never hid them. Checked
    # 2026-10-02: the volume has no .Spotlight-V100 and `mdfind -onlyin /nix`
    # returns nothing inside it. So `-i off` runs only if Spotlight ever
    # reports indexing enabled there (e.g. the mount option is dropped).
    if [ -d /nix ]; then
      if /usr/bin/mdutil -s /nix 2>&1 | grep -q "Indexing enabled"; then
        /usr/bin/mdutil -i off /nix || true
      fi
      # Marker file tells Spotlight to never index this volume/directory
      /usr/bin/touch /nix/.metadata_never_index 2>/dev/null || true
    fi

    # If Spotlight is stuck in transitioning state, rebuild the index.
    # Failures are reported rather than silently swallowed — a hidden failure
    # here is indistinguishable from a healthy index.
    if /usr/bin/mdutil -s "$spotlight_volume" 2>&1 | grep -q "kMDConfigSearchLevelTransitioning"; then
      echo "Spotlight stuck in transitioning state — rebuilding index on $spotlight_volume..."
      if ! /usr/bin/mdutil -E "$spotlight_volume"; then
        echo "warning: Spotlight reindex failed on $spotlight_volume" >&2
      fi
    fi

    # Spotlight never-index markers + git system setup.
    #
    # Both helpers are referenced from the flake source, so they land in the nix
    # store and activation never depends on the working copy's path. Each is run
    # twice, because both are $HOME-relative and neither account can see the
    # other's paths:
    #   as root  -> /Library, /nix, /var/root/*  (and root's git config)
    #   as user  -> $HOME/*                      (and the launchd scheduler)
    #
    # The markers are created with plain `touch`, i.e. REAL root-owned files
    # rather than read-only store symlinks, so anything that clears caches (./clean
    # wipes ~/Library/Caches outright) can delete them. Re-asserting them on every
    # activation is the point.
    # spotlight-exclude-artifacts sources lib/common.sh beside itself, so it is
    # copied together with lib/. `''${./spotlight-exclude-artifacts}` alone put
    # the script in the store without its library, and every activation failed
    # with "/nix/store/lib/common.sh: No such file or directory" (seen in gen
    # 287 and 288), so no markers were ever re-asserted.
    spotlight_exclude=${
      pkgs.runCommandLocal "spotlight-exclude-artifacts" { } ''
        mkdir -p $out/lib
        cp ${./spotlight-exclude-artifacts} $out/spotlight-exclude-artifacts
        cp ${./lib/common.sh} $out/lib/common.sh
      ''
    }/spotlight-exclude-artifacts
    # git-maintain-repos sources lib/common.sh beside itself too (the
    # argument guard helpers, #1146), so it gets the same runCommandLocal
    # wrap as spotlight_exclude above -- a bare ''${./git-maintain-repos}
    # would land in the store without its library and fail at source time.
    git_maintain=${
      pkgs.runCommandLocal "git-maintain-repos" { } ''
        mkdir -p $out/lib
        cp ${./git-maintain-repos} $out/git-maintain-repos
        cp ${./lib/common.sh} $out/lib/common.sh
      ''
    }/git-maintain-repos
    system_activation_helper=${./system-activation-helper.sh}
    service_event=${serviceEvent}
    service_event_as_user=${serviceEventAsPrimaryUser}
    # -H so the user-scope helpers get the user's HOME, not /var/root: without
    # it git-maintain-repos wrote /var/root/.config/git and service-event
    # /var/root/Library/Logs, both refused, which failed the switch.
    as_user="/bin/launchctl asuser $primary_uid /usr/bin/sudo -H -u ${config.system.primaryUser}"
    helper_env="/usr/bin/env PATH=/run/current-system/sw/bin:/usr/bin:/bin"

    # exclude: --system re-asserts the static list only (~40 ms). Consider
    # dropping --system to get the default --auto instead: it adds the per-repo
    # walk for only ~3 s, and would mark newly-created repos automatically.
    $helper_env /run/current-system/sw/bin/bash "$system_activation_helper" \
      spotlight-exclude-artifacts root "$service_event_as_user" -- \
      /run/current-system/sw/bin/bash "$spotlight_exclude" --system
    # maintain: --system only (~80 ms). Do NOT drop --system here -- the default
    # scope is --auto, which walks every repo under ~/git and takes roughly 3
    # minutes. Adding --deep on top would also expire reflogs and prune. Run
    # `just git-maintain` / `just git-maintain-quick` deliberately instead.
    $helper_env /run/current-system/sw/bin/bash "$system_activation_helper" \
      git-maintain-repos root "$service_event_as_user" -- \
      /run/current-system/sw/bin/bash "$git_maintain" --system

    # shellcheck disable=SC2086
    # same trade-off as above: --system ~40 ms, default --auto adds the ~3 s walk
    $as_user $helper_env /run/current-system/sw/bin/bash "$system_activation_helper" \
      spotlight-exclude-artifacts user "$service_event" -- \
      /run/current-system/sw/bin/bash "$spotlight_exclude" --system
    # Spotlight Search Privacy exclusions for OpenCode's agent trees (worktree
    # and tmp). Subdirectory `.metadata_never_index` markers do not stop mds on
    # modern macOS; although `~/.local` is dot-prefixed, explicit Search Privacy
    # entries via CoreServices `_MDCopyExclusionList` / `_MDSetExclusion`
    # provide defense in depth non-root and preserve unrelated entries. Also
    # re-asserted at login and every 6 hours by opencode-tmp-guard.
    spotlight_privacy_exclude=${pkgs.writeShellScript "spotlight-privacy-exclude" ''
      exec ${pkgs.python3}/bin/python3 -I ${./spotlight-privacy-exclude.py} "$@"
    ''}
    # shellcheck disable=SC2086
    $as_user $helper_env /run/current-system/sw/bin/bash "$system_activation_helper" \
      spotlight-privacy-exclude user "$service_event" -- \
      /run/current-system/sw/bin/bash -c \
      'mkdir -p "$HOME/.local/share/opencode/worktree" 2>/dev/null || true; mkdir -p "$HOME/.local/share/opencode/tmp" 2>/dev/null || true; exec "$1" "$HOME/.local/share/opencode/worktree" "$HOME/.local/share/opencode/tmp"' \
      _ "$spotlight_privacy_exclude"
    # shellcheck disable=SC2086
    # --system only. No scheduler is installed for root: macOS offers only
    # launchd, and `git maintenance start` writes launchd *agents*, which
    # require a GUI Aqua session that root does not have.
    $as_user $helper_env /run/current-system/sw/bin/bash "$system_activation_helper" \
      git-maintain-repos user "$service_event" -- \
      /run/current-system/sw/bin/bash "$git_maintain" --system

    # Point xcode-select at full Xcode.app if installed (idempotent, instant)
    if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
      /usr/bin/xcode-select -s /Applications/Xcode.app/Contents/Developer 2>/dev/null || true
      # Accept Xcode license (no-op if already accepted)
      /usr/bin/xcodebuild -license accept 2>/dev/null || true
      # Install additional components on first launch (no-op if already done)
      /usr/bin/xcodebuild -runFirstLaunch 2>/dev/null || true
    fi
  '';

  # Root-scoped git maintenance. `git maintenance start` only knows how to write
  # launchd *Agents*, which need an Aqua session that root does not have, so git
  # itself cannot schedule anything for root. A LaunchDaemon runs headless and
  # can, invoking exactly what the user's agent does.
  #
  # This iterates ROOT's maintenance.repo list, which is empty unless root-owned
  # repositories are registered, so today it is a no-op placeholder. The primary
  # user's 60-odd repos are covered by their own launchd agent instead.
  launchd.daemons.git-maintenance = {
    serviceConfig = {
      ProgramArguments = [
        "/run/current-system/sw/bin/git"
        "for-each-repo"
        "--keep-going"
        "--config=maintenance.repo"
        "maintenance"
        "run"
        "--schedule=daily"
      ];
      StartCalendarInterval = [
        {
          Hour = 3;
          Minute = 30;
        }
      ];
      RunAtLoad = false;
      StandardErrorPath = "/var/log/git-maintenance.err.log";
      StandardOutPath = "/var/log/git-maintenance.out.log";
    };
  };

  # ControlUp Edge DX's CoreAgent (a root job outside this config) leaked to
  # 58-62 GB, mostly compressed, in about 20 hours (Drewry, 2026-12-15). Every
  # 15 minutes this restarts that one job only when its footprint passes 4 GiB,
  # logging each restart to /var/log/controlup-kick.log.
  # Tested by tests/controlup-memory-kick.sh.
  launchd.daemons.controlup-memory-kick = {
    serviceConfig = {
      ProgramArguments = [
        "/bin/bash"
        "${./scripts/controlup-memory-kick.sh}"
      ];
      StartInterval = 900;
      RunAtLoad = true;
      StandardErrorPath = "/var/log/controlup-kick.err.log";
    };
  };

  # TODO: module launchd
  # `launchctl setenv` equivalent: reaches GUI and launchd-started processes,
  # which never source a shell profile -- OpenChamber.app among them.
  #
  # Mirrors homeUser.nix sessionVariables and the environment.variables above.
  # launchd does NOT expand shell syntax, so GOPATH/GOBIN are written out with
  # the home directory literal rather than "$HOME/go"; the HIST* variables are
  # deliberately omitted because they only mean anything to an interactive
  # shell, which already gets them from the profile.
  # The mcpx daemon (#343): the reusable darwin module
  # (darwinModules.mcpx, imported in flake.nix) now owns the launchd
  # agent this file used to hand-roll below -- same fixed program
  # path (/usr/local/libexec/mcpx/mcpx, refreshed by the module's
  # activation scripts), same semantics: RunAtLoad, KeepAlive, a 20 s
  # ExitTimeOut, $HOME as working directory, logs at
  # ~/Library/Logs/mcpx.log, and a wrapper that stops whatever
  # already serves the config's socket before starting. The module
  # renders the store config, but mcpx-agent.nix overrides its program to
  # start on the real home config all clients explicitly use. mcpx keys on
  # the config path as given: equal bytes or a symlink are NOT the same
  # daemon identity. See mcpx-agent.nix for the measured failure.
  #
  # settings is mcpx.config.nix verbatim: the module renders it to
  # config.json exactly as homeUser.nix does (builtins.toJSON of the
  # same import), so the daemon's config does not change.
  #
  # Two conscious deltas from the hand-rolled agent:
  # - Its service-events start hook is gone: the canonical module
  #   deliberately omits it (its header says so); mcpx starts are no
  #   longer recorded in the service-events log.
  # - environment.PATH below preserves the hand-rolled agent's PATH
  #   (the MCP servers mcpx.config.nix starts inherit it), and since
  #   2026-11-24 appends the directories a login shell searches.
  #
  # Scripts run through the daemon (OpenCode's mcpx_exec, POST /v1/exec)
  # get this PATH too, plus mcpx's own git, deno, bun and node; they run as
  # this user in WorkingDirectory ($HOME). `mcpx exec`/`mcpx run` from a
  # shell are different: they run in the caller's directory with the
  # caller's environment. Before the append, a daemon-run script could not
  # find gh, az, kubectl, nix or anything from Homebrew (measured: gh
  # "entity not found"). The appended directories come after /usr/bin:/bin,
  # so every name that resolved before resolves to the same file; only
  # names that did not resolve at all now do.
  services.mcpx = {
    enable = true;
    package = inputs.self.packages.${system}.mcpx;
    settings = import ./mcpx.config.nix { inherit lib; };
    environment.PATH = (
      lib.makeBinPath [
        pkgs.bash
        pkgs.coreutils
        pkgs.nodejs
        inputs.self.packages.${system}.codedb
        pkgs.codebase-memory-mcp
        pkgs.fff-mcp
      ]
      + ":/usr/bin:/bin"
      + lib.concatMapStrings (dir: ":" + dir) [
        "/usr/sbin"
        "/sbin"
        "/run/current-system/sw/bin"
        "/etc/profiles/per-user/${config.system.primaryUser}/bin"
        "/nix/var/nix/profiles/default/bin"
        "/opt/homebrew/bin"
        "${config.users.users.${config.system.primaryUser}.home}/.local/bin"
      ]
    );
  };

  launchd.user.envVariables = {
    EDITOR = "zed --wait";
    LANG = "en_US.UTF-8";
    COPILOT_MODEL = "claude-opus-5.5";
    GIT_CONFIG_SYSTEM = "/etc/gitconfig";
    GOPATH = "/Users/drewry.pope/go";
    GOBIN = "/Users/drewry.pope/go/bin";
    OPENCODE_DB = "/Users/drewry.pope/.local/share/opencode/opencode.db";
    # Claude Code through the APIM proxy, for GUI-launched apps; see the
    # matching homeUser.nix sessionVariables. `cai-claude-apim-proxy debug`
    # checks ANTHROPIC_BASE_URL here ("launchd env").
    ANTHROPIC_BASE_URL = "http://127.0.0.1:8787";
    ANTHROPIC_API_KEY = "placeholder-replaced-by-proxy";
    # Makes any OpenChamber desktop app a client of the openchamber agent's
    # server (launchd.user.agents.openchamber) instead of starting a server
    # and OpenCode of its own: one server, one OpenCode, one database, and the
    # sessions keep running when the window is closed or the app crashes.
    OPENCHAMBER_SERVER_URL = "http://127.0.0.1:3000";
    OPENCHAMBER_SKIP_LOCAL_SERVER = "1";
  };

  launchd.user.agents = {
    # skhd and JankyBorders come from nix-darwin's services.skhd and
    # services.jankyborders (services.nix), whose ProgramArguments start with
    # the binary's store path. lib.mkBefore puts the stock wait-exec prefix in
    # front of the module's own list, so the binary and its flags reach the
    # bootstrap unchanged as $0 and "$@".
    skhd.serviceConfig.ProgramArguments = lib.mkBefore launchdWaitExec;
    jankyborders.serviceConfig.ProgramArguments = lib.mkBefore launchdWaitExec;
    # The Vertex APIM proxy Claude Code talks to (127.0.0.1:8787). Replaces the
    # plist `cai-claude-apim-proxy install-service` writes, which hardcodes the
    # package's store path (dangling after a proxy update and GC) and a PATH
    # without /run/current-system/sw/bin, so the proxy could not find `az`
    # ("token_refresh_failed: spawn az ENOENT"). Declared here, the program
    # path follows every rebuild. Do not also run install-service: both would
    # bind :8787. Config and key are the proxy's own, in
    # ~/.config/cai-claude-apim-proxy (written by `setup`, never by Nix).
    cai-claude-apim-proxy = {
      serviceConfig = {
        ProgramArguments = launchdWaitExec ++ [
          "${inputs.self.packages.${system}.cai-claude-apim-proxy}/bin/cai-claude-apim-proxy"
          "run"
        ];
        EnvironmentVariables = {
          HOME = "/Users/drewry.pope";
          PATH = "/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        };
        KeepAlive = true;
        RunAtLoad = true;
        StandardOutPath = "/Users/drewry.pope/Library/Logs/cai-claude-apim-proxy.log";
        StandardErrorPath = "/Users/drewry.pope/Library/Logs/cai-claude-apim-proxy.err.log";
      };
    };
    colima = {
      path = [ pkgs.colima ];
      script = ''
        if ! colima status >/dev/null 2>&1; then
          colima start
        fi
      '';
      serviceConfig = {
        EnvironmentVariables.HOME = "/Users/drewry.pope";
        KeepAlive = false;
        RunAtLoad = true;
        StandardErrorPath = "/Users/drewry.pope/Library/Logs/colima.err.log";
        StandardOutPath = "/Users/drewry.pope/Library/Logs/colima.out.log";
      };
    };
    naturalScrollingToggle = {
      path = [ config.environment.systemPath ];
      serviceConfig = {
        KeepAlive = false;
        RunAtLoad = true;
        ProgramArguments = [
          "/bin/sh"
          "-c"
          "if system_profiler SPUSBDataType | grep -i \"Mouse\"; then defaults write NSGlobalDomain com.apple.swipescrolldirection -bool false; else defaults write NSGlobalDomain com.apple.swipescrolldirection -bool true; fi && killall Finder"
        ];
        StandardErrorPath = "/Users/drewry.pope/Library/Logs/natural_scrolling.err.log";
        StandardOutPath = "/Users/drewry.pope/Library/Logs/natural_scrolling.out.log";
      };
    };
    # The service lifecycle event log, ~/Library/Logs/nix-services/events.jsonl:
    # every start, exit and replacement of OpenChamber (agent, desktop app and
    # dev servers), their OpenCode processes and mcpx, and the connections
    # their servers drop and regain, with timestamps; plus what the switch
    # and the agents' wrappers record through `service-event`. It also
    # size-bounds the agents' logs. Read it with `just service-events`;
    # docs/services.md lists the events (dezren39/darwin-nix#670, #668).
    service-events = {
      serviceConfig = {
        ProgramArguments = [ "${serviceEvents}/bin/service-monitor" ];
        EnvironmentVariables.HOME = "/Users/drewry.pope";
        EnvironmentVariables.PATH = "/usr/bin:/bin:/usr/sbin:/sbin";
        KeepAlive = true;
        RunAtLoad = true;
        ProcessType = "Background";
        LowPriorityIO = true;
        ThrottleInterval = 30;
        StandardErrorPath = "/Users/drewry.pope/Library/Logs/nix-services/monitor.err.log";
      };
    };
  };
} (import ./nix.settings.nix) # TODO: module nix-settings
