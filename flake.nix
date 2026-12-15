rec {
  description = "Darwin configuration";

  inputs = {
    nixpkgs = {
      # url = "github:developing-today-forks/nixpkgs";
      # url = "github:nixos/nixpkgs/nixos-unstable";
      # url = "github:nixos/nixpkgs/staging-next";
      # url = "github:ofalvai/nixpkgs/push-nqwkpkkyqxzv"; # 72a5334
      # url = "github:nixos/nixpkgs/nixos-unstable";
      # url = "github:nixos/nixpkgs/70801e0"; # swift on darwin https://github.com/nixos/nixpkgs/issues/483584
      # url = "github:ofalvai/nixpkgs/72a5334";
      url = "github:nixos/nixpkgs/nixpkgs-unstable";
    };
    nixpkgs-git = {
      # url = "github:nixos/nixpkgs/nixos-unstable";
      # url = "github:nixos/nixpkgs/70801e0"; # swift on darwin https://github.com/nixos/nixpkgs/issues/483584
      # url = "github:nixos/nixpkgs/staging-next";
      # url = "github:ofalvai/nixpkgs/push-nqwkpkkyqxzv"; # 72a5334
      # url = "github:ofalvai/nixpkgs/72a5334";
      # url = "github:nixos/nixpkgs";
      follows = "nixpkgs";
    };
    stable = {
      # url = "github:developing-today-forks/nixpkgs";
      # url = "github:nixos/nixpkgs/nixos-unstable";
      # url = "github:nixos/nixpkgs";
      # url = "github:nixos/nixpkgs/nixos-unstable";
      # url = "github:nixos/nixpkgs/staging-next";
      # url = "github:ofalvai/nixpkgs/push-nqwkpkkyqxzv"; # 72a5334
      # url = "github:nixos/nixpkgs/nixos-unstable";
      # url = "github:nixos/nixpkgs/70801e0"; # swift on darwin https://github.com/nixos/nixpkgs/issues/483584
      # url = "github:ofalvai/nixpkgs/72a5334";
      follows = "nixpkgs";
    };
    systems.url = "github:nix-systems/default";
    determinate = {
      url = "https://flakehub.com/f/DeterminateSystems/determinate/*";
      # inputs.nixpkgs.follows = "nixpkgs";
      inputs.nix.inputs.git-hooks-nix.inputs.flake-compat.follows = "flake-compat";
      inputs.nix.inputs.flake-parts.follows = "flake-parts-hoisted";
      inputs.nix.inputs.git-hooks-nix.follows = "git-hooks-nix";
      inputs.nix.follows = "nix";
      inputs.nix.inputs.nixpkgs-23-11.follows = "nixpkgs-23-11";
      inputs.nix.inputs.nixpkgs-regression.follows = "nixpkgs-regression";
      inputs.nix.inputs.nixpkgs.follows = "nixpkgs-hoisted-2";
      inputs.nixpkgs.follows = "nixpkgs-hoisted-3";
      inputs.determinate-nixd-aarch64-darwin.follows = "determinate-nixd-aarch64-darwin";
      inputs.determinate-nixd-aarch64-linux.follows = "determinate-nixd-aarch64-linux";
      inputs.determinate-nixd-x86_64-linux.follows = "determinate-nixd-x86_64-linux";
    };
    darwin = {
      url = "github:lnl7/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager/master";
      # inputs.nixpkgs.follows = "nixpkgs";
      inputs.nixpkgs.follows = "nixpkgs-hoisted-4";
    };
    mac-app-util = {
      url = "github:hraban/mac-app-util";
      # SBCL >= 2.6.6 fixes fixed-address allocation failures on newer macOS.
      inputs.treefmt-nix.follows = "treefmt-nix";
      inputs.cl-nix-lite.follows = "cl-nix-lite";
      inputs.flake-utils.follows = "flake-utils";
      inputs.flake-compat.follows = "flake-compat-hoisted";
      inputs.systems.follows = "systems-hoisted";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    brew-src = {
      # Track upstream so ./r's flake update advances Homebrew automatically.
      url = "github:Homebrew/brew";
      flake = false;
    };
    nix-homebrew = {
      url = "github:zhaofengli/nix-homebrew";
      inputs.brew-src.follows = "brew-src";
    };
    homebrew-core = {
      url = "github:homebrew/homebrew-core";
      flake = false;
    };
    homebrew-cask = {
      url = "github:homebrew/homebrew-cask";
      flake = false;
    };
    homebrew-bundle = {
      url = "github:homebrew/homebrew-bundle";
      flake = false;
    };
    homebrew-firefox-profile-switcher = {
      url = "github:null-dev/homebrew-firefox-profile-switcher";
      flake = false;
    };
    homebrew-autoraise = {
      url = "github:Dimentium/homebrew-autoraise";
      flake = false;
    };
    homebrew-services = {
      url = "github:homebrew/homebrew-services";
      flake = false;
    };
    homebrew-fuse = {
      url = "github:gromgit/homebrew-fuse";
      flake = false;
    };
    homebrew-local-whisper = {
      url = "github:gabrimatic/homebrew-local-whisper";
      flake = false;
    };

    nur = {
      url = "github:nix-community/NUR";
      # inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
      inputs.nixpkgs.follows = "nixpkgs-hoisted-4";
    }; # what is https://github.com/nix-community/nur-combined ?
    # rust, see https://github.com/nix-community/fenix#usage
    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.rust-analyzer-src.follows = "rust-analyzer-src";
    };
    treefmt-nix.url = "github:numtide/treefmt-nix";
    treefmt-nix.inputs.nixpkgs.follows = "nixpkgs-hoisted-hoisted";
    just = {
      url = "github:casey/just";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixpkgs-terraform.url = "github:stackbuilders/nixpkgs-terraform";
    nixpkgs-terraform.inputs.systems.follows = "systems";
    nixpkgs-terraform.inputs.nixpkgs-23_05.follows = "nixpkgs-23_05";
    nixpkgs-terraform.inputs.nixpkgs-24_05.follows = "nixpkgs-24_05";
    nixpkgs-terraform.inputs.nixpkgs.follows = "nixpkgs-hoisted-hoisted";
    flake-utils.url = "github:numtide/flake-utils";
    flake-utils.inputs.systems.follows = "systems";
    # developing-today's OpenChamber fork — this flake's ONLY
    # developing-today input (#1384). OpenChamber's own opencode input
    # (developing-today's OpenCode fork: v2, tracks upstream dev plus
    # model routing, mcpx and serve handover) is the opencode this
    # flake consumes, reached as inputs.openchamber.inputs.opencode;
    # the fork's mcpx (origin: developing-today/code, pkgs/mcpx) and
    # the mcpx daemon modules arrive through the same chain. We own
    # them all: if one breaks, fix it in its home repo and re-pin
    # here. The fork's own nixpkgs stays unfollowed (see flakeTidy
    # below): its node_modules hashes are computed against the bun
    # in that nixpkgs, and a different bun can lay node_modules out
    # differently and miss the fixed-output hash.
    openchamber = {
      url = "github:developing-today-forks/openchamber";
      # No overrides: consume the fork's tested openchamber -> opencode ->
      # mcpx-src chain together. Updating only this input preserves the
      # matching Bun, node_modules hashes and mcpx/Go pairing. Do not float
      # mcpx-src to code main independently of that chain.
    };
    sidepulse-src = {
      url = "github:inteliwear/sidepulse/ffb1d3c2f3eed3b7e80e32d7876a7e1d67bd5dfb";
      flake = false;
    };
    # Vertex's APIM proxy for Claude Code (internal repo). Source-only and pinned
    # by flake.lock; `nix flake update` moves it to the newest main commit, and
    # pkgs/cai-claude-apim-proxy builds it from the lockfile.
    cai-claude-apim-proxy-src = {
      url = "github:vertexinc/cai-claude-apim-proxy/main";
      flake = false;
    };
    # nixpkgs-helium = {
    #   # https://github.com/NixOS/nixpkgs/pull/498572
    #   url = "github:Nytelife26/nixpkgs/helium/init";
    # };
    cl-nix-lite = {
      url = "github:hraban/cl-nix-lite";
      inputs.systems.follows = "systems";
      inputs.treefmt-nix.follows = "treefmt-nix";
      inputs.treefmt-nix.inputs.nixpkgs.follows = "nixpkgs-hoisted-hoisted";
      inputs.flake-parts.follows = "flake-parts";
      # nixpkgs not followed — cl-nix-lite uses its own tested nixpkgs for SBCL/CL compat
      inputs.flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs-lib";
      inputs.nixpkgs.follows = "nixpkgs-hoisted";
    };
    flake-compat.url = "github:edolstra/flake-compat";
    flake-compat-hoisted.url = "github:hraban/flake-compat/fixed-output";
    flake-parts.url = "github:hercules-ci/flake-parts";
    flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs-lib";
    flake-parts-hoisted.url = "https://flakehub.com/f/hercules-ci/flake-parts/0.1";
    flake-parts-hoisted.inputs.nixpkgs-lib.follows = "nixpkgs-lib";
    git-hooks-nix.url = "https://flakehub.com/f/cachix/git-hooks.nix/0.1.941";
    git-hooks-nix.inputs.nixpkgs.follows = "nixpkgs-hoisted-hoisted";
    git-hooks-nix.inputs.flake-compat.follows = "flake-compat";
    nix.url = "https://flakehub.com/f/DeterminateSystems/nix-src/%2A";
    nix.inputs.flake-parts.follows = "flake-parts-hoisted";
    nix.inputs.git-hooks-nix.follows = "git-hooks-nix";
    nix.inputs.nixpkgs.follows = "nixpkgs-hoisted-2";
    nix.inputs.nixpkgs-23-11.follows = "nixpkgs-23-11";
    nix.inputs.nixpkgs-regression.follows = "nixpkgs-23-11";
    nix.inputs.git-hooks-nix.inputs.nixpkgs.follows = "nixpkgs-hoisted-hoisted";
    nix.inputs.flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs-lib";
    nix.inputs.bdwgc.follows = "bdwgc";
    nixpkgs-hoisted.url = "github:nixos/nixpkgs/nixos-25.11";
    nixpkgs-23-11.url = "github:NixOS/nixpkgs";
    nixpkgs-23_05.url = "github:nixos/nixpkgs/nixos-23.05-small";
    nixpkgs-24_05.url = "github:nixos/nixpkgs/nixos-24.05-small";
    nixpkgs-lib.url = "github:nix-community/nixpkgs.lib";
    nixpkgs-regression.follows = "nixpkgs-23-11";
    nixpkgs-hoisted-hoisted.follows = "nixpkgs";
    nixpkgs-hoisted-2.url = "https://flakehub.com/f/NixOS/nixpkgs/0.2505";
    nixpkgs-hoisted-3.url = "https://flakehub.com/f/DeterminateSystems/nixpkgs-weekly/0.1";
    nixpkgs-hoisted-4.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-hoisted-5.follows = "nixpkgs-23-11";
    systems-hoisted.url = "github:nix-systems/default-darwin";
    determinate-nixd-aarch64-darwin.url = "file+https://install.determinate.systems/determinate-nixd/tag/v3.24.3/macOS";
    determinate-nixd-aarch64-darwin.flake = false;
    determinate-nixd-aarch64-linux.url = "file+https://install.determinate.systems/determinate-nixd/tag/v3.24.3/aarch64-linux";
    determinate-nixd-aarch64-linux.flake = false;
    determinate-nixd-x86_64-linux.url = "file+https://install.determinate.systems/determinate-nixd/tag/v3.24.3/x86_64-linux";
    determinate-nixd-x86_64-linux.flake = false;
    nixpkgs-23-11-hoisted.follows = "nixpkgs-23-11";
    nixpkgs-regression-hoisted.follows = "nixpkgs-23-11";
    rust-analyzer-src.url = "github:rust-lang/rust-analyzer/nightly";
    rust-analyzer-src.flake = false;
    bdwgc.url = "github:DeterminateSystems/bdwgc/user-defined-stacks";
    bdwgc.flake = false;
  };
  outputs = inputs: rec {
    # flake-tidy config (pkgs/flake-tidy reads it via `nix eval .#flakeTidy`,
    # its outputs import probe, or a --config file — the tidy check passes
    # this evaluated value as a file; see #476). The
    # forks' own nixpkgs stay unfollowed: their node_modules fixed-output
    # hashes are computed with the bun in that nixpkgs.
    # #1384: openchamber is this flake's only developing-today input, and
    # its own transitive inputs (fleet, opencode, mcpx-src) are pinned to
    # versions that match its node_modules hashes and its mcpx/Go pairing.
    # Hoisting them to root would drag them onto this flake's nixpkgs (the
    # flatten pass keeps the newest duplicate), which breaks mcpx's
    # buildGo127Module lookup. Keep the whole subtree unpinned/unflattened,
    # like the forks' nixpkgs above.
    flakeTidy.exclude.follows = [
      "openchamber/opencode.nixpkgs"
      "openchamber.nixpkgs"
    ];
    flakeTidy.exclude.flatten = [
      "fleet"
      "mcpx-src"
      "nixpkgs"
      "opencode"
    ];
    eachSystem =
      f:
      inputs.nixpkgs.lib.genAttrs (builtins.filter (system: system != "x86_64-darwin") (
        import inputs.systems
      )) (system: f inputs.nixpkgs.legacyPackages.${system});

    # Per-host configuration; darwin-rebuild matches via scutil --get LocalHostName
    hosts = {
      MGM9JJ4V3R = {
        # inherits default system "aarch64-darwin"
        # extraModules = [ ];
        # extraSpecialArgs = { };
      };
    };
    # Default darwin system configuration shared by all hosts
    defaultDarwinSystem = {
      system = "aarch64-darwin";
      modules = [
        inputs.determinate.darwinModules.default
        inputs.nix-homebrew.darwinModules.nix-homebrew
        inputs.mac-app-util.darwinModules.default
        inputs.home-manager.darwinModules.home-manager
        inputs.self.darwinModules.mcpx
        ./configuration.nix
      ];
      specialArgs = { inherit inputs; };
    };
    # Per-host darwinSystem args — merged defaults + host overrides, filtered to allowed keys
    darwinSystemConfigurations = builtins.mapAttrs (
      hostName: hostConfiguration:
      let
        merged = defaultDarwinSystem // { inherit hostName; } // hostConfiguration;
        extra = merged // {
          modules = merged.modules ++ (merged.extraModules or [ ]);
          specialArgs =
            merged.specialArgs
            // (merged.extraSpecialArgs or { })
            // {
              inherit (merged) hostName system;
            };
        };
        final = {
          inherit (extra) modules specialArgs;
        };
      in
      final
    ) hosts;
    darwinConfigurations = builtins.mapAttrs (
      _hostName: hostConfiguration: inputs.darwin.lib.darwinSystem hostConfiguration
    ) darwinSystemConfigurations;

    # The mcpx daemon modules (#343's option set, completed by the
    # consolidation #1384): they originate in developing-today/code
    # (pkgs/mcpx/modules), the opencode fork re-exports them with the
    # package defaulted to its own mcpx build, and openchamber passes
    # them through; this flake exposes the same outputs so consumers
    # of this flake keep one import shape. darwinModules.mcpx — the
    # slice #343 left remaining — now exists via the chain. This
    # repo's darwin hosts now enable services.mcpx (configuration.nix
    # sets it from mcpx.config.nix): the hand-rolled agent that used
    # to run there is the fixed-path pattern the darwin module
    # encodes, and it is gone from configuration.nix.
    nixosModules.mcpx = inputs.openchamber.nixosModules.mcpx;
    homeManagerModules.mcpx = inputs.openchamber.homeManagerModules.mcpx;
    darwinModules.mcpx = inputs.openchamber.darwinModules.mcpx;
    homeManagerModules.meta-quota-export = import ./pkgs/meta-quota-export/home-module.nix;
    homeManagerModules.rustdesk-units = import ./pkgs/rustdesk-units/home-module.nix;
    homeManagerModules.agy-acp-units = import ./pkgs/agy-acp-units/home-module.nix;

    # Shared package definitions — used by packages, apps, devShells, and checks
    mkPackages =
      pkgs:
      let
        system = pkgs.stdenv.hostPlatform.system;
        bun-bin = pkgs.callPackage ./pkgs/bun-bin/package.nix { };
        # The fork's build, as pinned through the openchamber input,
        # unmodified: it already bundles the fork's mcpx — the same
        # build the daemon modules default to — so the CLI talks to
        # the same mcpx the daemon runs. The coherence this repo used
        # to maintain with a local override over a private mcpx build
        # is now true by construction (#1384).
        # The December fork pins carry stale Linux node_modules hashes.
        # The 2026-12-05 flake-packages-build run measured these actual FOD
        # hashes for the locked OpenCode and OpenChamber revisions; scope the
        # corrections to Linux so the forks' other platform hashes still apply.
        opencode-unwrapped =
          let
            upstreamOpencode = inputs.openchamber.inputs.opencode;
            opencodePackage = upstreamOpencode.packages.${system}.opencode;
            linuxHashCorrection =
              pkgs.lib.optionalAttrs
                (system == "x86_64-linux" && upstreamOpencode.rev == "dbee52db7c3544ad5f54e4e4854ea8d36ea4bc34")
                {
                  node_modules = upstreamOpencode.packages.${system}.node_modules_updater.override {
                    hash = "sha256-UYYhFypeHBRK0VgSm7/jGQQEMQ85CsyO6Kc84DmExwc=";
                  };
                };
          in
          opencodePackage.override linuxHashCorrection;
        # Three things the fork cannot know, set by an outer wrapper (only a
        # shell wrapper can expand $HOME at exec time; the fork wraps with
        # makeBinaryWrapper, whose C wrapper rejects --run):
        #
        # OPENCODE_DB, forced, not defaulted. Every opencode and OpenChamber on
        # this machine must open the one database that holds the sessions:
        # ~/.local/share/opencode/opencode.db, which is where OpenChamber's own
        # server reads it (it hard-codes ~/.local/share/opencode and ignores
        # XDG_DATA_HOME) and where the fork's prod channel puts it. Absolute, so
        # neither XDG_DATA_HOME nor a stray OPENCODE_DB in some environment can
        # send a process to a fresh, empty database.
        #
        # TMPDIR: macOS's /var/folders/<...>/T/ is swept by the OS, and opencode
        # advertises $TMPDIR/opencode to agents as approved scratch space; they
        # have put git worktrees there and lost thousands of tracked files to a
        # sweep. OPENCODE_TMPDIR still overrides. Scoped to this wrapper rather
        # than the whole machine, which would retarget nix builds too.
        # developing-today-forks/opencode#13 asks for this in core.
        #
        # Managed single-server attach (opencode-managed-cli.mjs): OpenCode's
        # CLI (dbee52db7c3544ad5f54e4e4854ea8d36ea4bc34) has no server-URL env
        # var, so bare client invocations fall through to Service.ensure() and
        # spawn a second `opencode serve --service` on the same forced
        # OPENCODE_DB, triggering SessionRestart.resumeSuspendedSessions against
        # OpenChamber's live busy sessions. The Node 24 helper dynamically reads
        # OpenChamber's active store.json generation, validates PID/port via
        # ps, injects --server <url> at the command-valid position with
        # OPENCODE_PASSWORD in child env only, fails closed on stale/ambiguous
        # state, passes serve/meta/local/explicit overrides through, and hands
        # off in place via POSIX process.execve (see docs/opencode-managed-cli.md).
        opencode =
          pkgs.runCommandLocal "opencode-${opencode-unwrapped.version}"
            {
              nativeBuildInputs = [ pkgs.makeShellWrapper ];
              passthru.unwrapped = opencode-unwrapped;
              inherit (opencode-unwrapped) version;
              meta = opencode-unwrapped.meta // {
                mainProgram = "opencode";
              };
            }
            ''
              mkdir -p $out/bin $out/libexec
              ln -s ${opencode-unwrapped}/share $out/share
              cp ${./opencode-managed-cli.mjs} $out/libexec/opencode-managed-cli.mjs
              # Root both runtime inputs in this wrapper's closure. The switch
              # controller separately hash-guards the existing global plugin.
              ln -s "${./plugins/tool-definitions.ts}" "$out/libexec/opencode-tool-definitions.ts"
              # Drewry, 2026-12-15 08:03Z: disable the Code Mode destination
              # restriction on this machine, including private/LAN/link-local
              # and metadata addresses. Scope the operator opt-in to OpenCode's
              # wrapper, never the interactive shell; no runtime fork is needed.
              # macOS agent shells inherit Seatbelt, which rejects setuid /bin/ps.
              # Use the same non-setuid BSD ps input as the managed-CLI check.
              makeShellWrapper ${pkgs.nodejs_24}/bin/node $out/bin/opencode \
                --add-flags "$out/libexec/opencode-managed-cli.mjs" \
                --set OPENCODE_MANAGED_CLI_TARGET "${opencode-unwrapped}/bin/opencode" \
                --set OPENCODE_MANAGED_PS_BIN "${
                  if pkgs.stdenv.isDarwin then "${pkgs.ps}/bin/ps" else "${pkgs.procps}/bin/ps"
                }" \
                --set OPENCODE_CODEMODE_ALLOW_PRIVATE_NETWORK 1 \
                --set TOOL_DEFINITIONS_DIR "${./tool-definitions}" \
                --run 'export OPENCODE_DB="$HOME/.local/share/opencode/opencode.db"' \
                --run 'export TMPDIR="''${OPENCODE_TMPDIR:-$HOME/.local/share/opencode/tmp}"' \
                --run '${pkgs.coreutils}/bin/mkdir -p "$TMPDIR"'
            '';
        # Not built here: the fork's mcpx, re-exposed so this flake's
        # package surface (systemPackages installs it) keeps its
        # shape while the build itself lives with the fork (#1384).
        mcpx = inputs.openchamber.inputs.opencode.packages.${system}.mcpx;
        # OpenChamber's server, running the wrapped opencode above:
        # the override swaps in the wrapper so the database and
        # scratch pins hold for the OpenCode it starts too.
        # The December sync remeasured the fork's Mac dependency hash, so
        # the old pin-specific correction no longer applies (it would
        # override the new hash with a stale one).
        openchamber = inputs.openchamber.packages.${system}.openchamber.override (
          {
            inherit opencode;
          }
          //
            pkgs.lib.optionalAttrs
              (system == "x86_64-linux" && inputs.openchamber.rev == "b0c82da928e7058392ecd8ae89ab4fae6fec8b10")
              {
                nodeModulesHash = "sha256-cKnm8xAZXTC0KsAoI/czuW3ZrACaa5JlEmiUxjlEEgM=";
              }
        );
        # The Linux start wrapper for the OpenChamber user unit,
        # generated by the fork's own module (#1393): evaluating
        # nix/modules/common.nix from the openchamber input with the
        # laptop's consumer values yields services.openchamber.
        # startWrapper — the same derivation the code repo's Home
        # Manager config points its stable entrypoint at
        # (developing-today/code#14187), but built from THIS flake's
        # pins, which is what makes it a deploy target. The
        # services.opencode / services.mcpx.enable options common.nix
        # expects its sibling cascade modules to declare are stubbed
        # here with the fork modules' own values (opencode:
        # 127.0.0.1:13420, this flake's wrapped build); uiPasswordFile
        # mirrors the laptop user's setting in developing-today/code
        # home/user. If the fork changes those defaults, this stub is
        # the place that must move with it.
        openchamber-start =
          (pkgs.lib.evalModules {
            specialArgs = {
              inherit pkgs;
            };
            modules = [
              "${inputs.openchamber}/nix/modules/common.nix"
              {
                options.services.opencode = {
                  enable = pkgs.lib.mkOption {
                    type = pkgs.lib.types.bool;
                    default = false;
                  };
                  package = pkgs.lib.mkOption { type = pkgs.lib.types.package; };
                  hostname = pkgs.lib.mkOption {
                    type = pkgs.lib.types.str;
                    default = "127.0.0.1";
                  };
                  port = pkgs.lib.mkOption {
                    type = pkgs.lib.types.port;
                    default = 13420;
                  };
                };
                options.services.mcpx.enable = pkgs.lib.mkOption {
                  type = pkgs.lib.types.bool;
                  default = false;
                };
              }
              {
                services.openchamber = {
                  enable = true;
                  package = openchamber;
                  uiPasswordFile = "/home/user/.config/openchamber/ui-password";
                };
                services.opencode.package = opencode;
              }
            ];
          }).config.services.openchamber.startWrapper;
        # The option-(c) deploy apps (#1393): repoint the stable
        # entrypoints at this flake's builds, restart, health-check.
        deployApps = import ./pkgs/deploy-services {
          inherit pkgs openchamber-start mcpx;
        };
      in
      ({
        inherit
          bun-bin
          mcpx
          openchamber
          opencode
          opencode-unwrapped
          ;

        # The fork-module-generated start wrapper for the laptop's
        # OpenChamber unit, and the deploy apps that move the stable
        # entrypoints onto this flake's builds (#1393).
        openchamber-start = openchamber-start;
        deploy-openchamber = deployApps.deploy-openchamber;
        deploy-mcpx = deployApps.deploy-mcpx;

        brew-repair = import ./pkgs/brew-repair {
          inherit pkgs;
          lib = pkgs.lib;
        };
        # `nix run .#adopt`: add this Mac to the hosts map (see pkgs/adopt).
        adopt = import ./pkgs/adopt {
          inherit pkgs;
          lib = pkgs.lib;
        };
        codedb = pkgs.callPackage ./pkgs/codedb/package.nix { };
        flake-tidy = import ./pkgs/flake-tidy { inherit pkgs; };
        twg-cli = pkgs.callPackage ./pkgs/twg-cli/package.nix { };
        # code#5343: the resident laptop execution agent daemon.
        laptop-agent = pkgs.callPackage ./pkgs/laptop-agent/package.nix { };
        # mcp-remote and chrome-devtools-mcp, which mcpx.config.nix runs.
        npm-mcp-servers = pkgs.callPackage ./pkgs/npm-mcp-servers { };
        # `record` (instructions/recordings.md), from the developing-today/code
        # tree the opencode fork pins for mcpx; see pkgs/record.
        record = pkgs.callPackage ./pkgs/record/package.nix {
          src = inputs.openchamber.inputs.opencode.inputs.mcpx-src;
        };
        cai-claude-apim-proxy = pkgs.callPackage ./pkgs/cai-claude-apim-proxy {
          src = inputs.cai-claude-apim-proxy-src;
        };
        opencode-share = import ./pkgs/opencode-share { inherit pkgs; };
        # The service lifecycle event log (org.nixos.service-events).
        service-events = pkgs.callPackage ./pkgs/service-events { };
        symlinker = import ./pkgs/symlinker {
          inherit pkgs;
          symlinkerSrc = ./symlinker.sh;
        };
      })
      // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin (rec {
        # Prebuilt MCP servers for the Azure and Kubernetes namespaces in
        # mcpx.config.nix. Darwin only: they are Mac release binaries.
        azure-mcp = pkgs.callPackage ./pkgs/azure-mcp/package.nix { };
        kubernetes-mcp-server = pkgs.callPackage ./pkgs/kubernetes-mcp-server/package.nix { };
        sidepulse-unwrapped = pkgs.callPackage ./pkgs/sidepulse {
          sidepulseSrc = inputs.sidepulse-src;
        };
        sidepulse = pkgs.callPackage ./pkgs/sidepulse-setup {
          sidepulseUnwrapped = sidepulse-unwrapped;
          name = "sidepulse";
          defaultToSetup = false;
        };
        sidepulse-setup = pkgs.callPackage ./pkgs/sidepulse-setup {
          sidepulseUnwrapped = sidepulse-unwrapped;
        };
      });

    treefmtEval = eachSystem (pkgs: inputs.treefmt-nix.lib.evalModule pkgs ./treefmt.nix);

    packages = eachSystem mkPackages;
    formatter = eachSystem (pkgs: treefmtEval.${pkgs.stdenv.hostPlatform.system}.config.build.wrapper);
    checks = eachSystem (
      pkgs:
      {
        formatting = treefmtEval.${pkgs.stdenv.hostPlatform.system}.config.build.check inputs.self;
        tidy =
          let
            selfPkgs = mkPackages pkgs;
            # #476: inside the build sandbox a `nix eval` subprocess has no
            # store/daemon access, so the tool can never load this config
            # itself. Evaluate it here, where nix IS the evaluator, and
            # hand it to the tool as a file.
            flakeTidyConfig = pkgs.writeText "flake-tidy-config.json" (builtins.toJSON flakeTidy);
          in
          pkgs.runCommandLocal "flake-tidy-check"
            {
              nativeBuildInputs = [ selfPkgs.flake-tidy ];
              src = inputs.self;
            }
            ''
              flake-tidy all --check --flake-dir $src --config ${flakeTidyConfig}
              touch $out
            '';
        # #397: pkgs/flake-tidy has a 134-test pytest suite that nothing ran
        # (the package is a writeShellApplication with no checkPhase, and the
        # `tidy` check above only runs the tool against this repo). Run the
        # suite here so `nix flake check` — and any CI that runs it — fails
        # when the dedup/flatten logic regresses.
        flake-tidy-tests =
          pkgs.runCommandLocal "flake-tidy-tests"
            {
              nativeBuildInputs = [ pkgs.python3Packages.pytest ];
              src = ./pkgs/flake-tidy;
            }
            ''
              cp -r $src ./flake-tidy-src
              chmod -R u+w ./flake-tidy-src
              cd ./flake-tidy-src
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              pytest -q -p no:cacheprovider
              touch $out
            '';
        atuin-zsh-init-tests =
          let
            programs =
              (import ./homePrograms.nix {
                inherit inputs pkgs;
                system = pkgs.stdenv.hostPlatform.system;
              }).programs;
            snippet = import ./atuin-zsh-init.nix {
              inherit (pkgs) lib;
              package = programs.atuin.package;
              flags = programs.atuin.flags;
            };
            snippetFile = pkgs.writeText "atuin-zsh-init" snippet;
          in
          assert !programs.atuin.enableZshIntegration;
          # Regex comparison cannot carry store context. Only this assertion
          # drops it; the production init and snippetFile still root Atuin.
          assert pkgs.lib.hasInfix (builtins.unsafeDiscardStringContext snippet) (
            builtins.unsafeDiscardStringContext programs.zsh.initContent
          );
          pkgs.runCommandLocal "atuin-zsh-init-tests"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.zsh
              ];
              passthru = {
                inherit snippet;
                atuinPackage = programs.atuin.package;
                zshPackage = pkgs.zsh;
              };
            }
            ''
              export HOME="$TMPDIR/home"
              export XDG_CONFIG_HOME="$HOME/config" XDG_DATA_HOME="$HOME/data"
              export XDG_CACHE_HOME="$HOME/cache" XDG_STATE_HOME="$HOME/state"
              export XDG_RUNTIME_DIR="$HOME/runtime" XDG_CONFIG_DIRS="$HOME/config-dirs" XDG_DATA_DIRS="$HOME/data-dirs"
              unset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT
              mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_CACHE_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR" "$XDG_CONFIG_DIRS" "$XDG_DATA_DIRS"
              python3 ${./atuin-zsh-init.test.py} ${snippetFile} ${pkgs.zsh}/bin/zsh ${programs.atuin.package}/bin/atuin
              touch $out
            '';
        # #1873: tests/fmt-tidy-propagation.sh is the hermetic regression
        # for #1801 (`just fmt` swallowing a flake-tidy failure via
        # `|| true`). Nothing ran it: it lives outside pkgs/flake-tidy's
        # pytest suite, so wire it here following the *-tests pattern.
        # The script stubs nix/nixfmt itself but needs a real `just`
        # binary on PATH, and computes the repo root from its own
        # location, so stage justfile + tests/ in that layout. The
        # script's runtime-generated stubs use `#!/usr/bin/env bash`,
        # which has no interpreter in the build sandbox, so the staged
        # copy is rewritten to the store bash (patchShebangs for stubs
        # that only exist at test runtime; the repo file is untouched).
        fmt-tidy-propagation-tests =
          pkgs.runCommandLocal "fmt-tidy-propagation-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.just
              ];
            }
            ''
              mkdir -p tests
              cp ${./justfile} justfile
              cp ${./tests/fmt-tidy-propagation.sh} tests/fmt-tidy-propagation.sh
              chmod u+w justfile tests/fmt-tidy-propagation.sh
              sed -i "s|#!/usr/bin/env bash|#!${pkgs.bash}/bin/bash|g" tests/fmt-tidy-propagation.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash tests/fmt-tidy-propagation.sh
              touch $out
            '';
        # #2455: tests/plannotator-setup-digest.sh is the only test of
        # the pinned plannotator-setup installer digest in
        # systemPackages.nix, but nothing ran it: no flake check,
        # workflow or recipe referenced it, so a regression in the
        # digest gate around the plannotator.ai/install.sh execution
        # would go unnoticed. Wire it here following the
        # fmt-tidy-propagation-tests pattern: stage systemPackages.nix
        # at the root and the script under tests/ (the layout it
        # computes its paths from), and rewrite the env-bash shebang
        # to the store bash, which is the only interpreter the build
        # sandbox guarantees.
        plannotator-setup-digest-tests =
          pkgs.runCommandLocal "plannotator-setup-digest-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gnused
                pkgs.gnugrep
              ];
            }
            ''
              mkdir -p tests
              cp ${./systemPackages.nix} systemPackages.nix
              cp ${./tests/plannotator-setup-digest.sh} tests/plannotator-setup-digest.sh
              chmod u+w systemPackages.nix tests/plannotator-setup-digest.sh
              sed -i "s|#!/usr/bin/env bash|#!${pkgs.bash}/bin/bash|g" tests/plannotator-setup-digest.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash tests/plannotator-setup-digest.sh
              touch $out
            '';
        # tests/controlup-memory-kick.sh feeds the CoreAgent restart script
        # fake footprint readings and a recording launchctl stand-in, so a
        # wrong threshold or unit conversion fails here, not on the machine.
        controlup-memory-kick-tests =
          pkgs.runCommandLocal "controlup-memory-kick-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gawk
                pkgs.gnugrep
              ];
            }
            ''
              mkdir -p scripts tests
              cp ${./scripts/controlup-memory-kick.sh} scripts/controlup-memory-kick.sh
              cp ${./tests/controlup-memory-kick.sh} tests/controlup-memory-kick.sh
              bash tests/controlup-memory-kick.sh "$PWD"
              touch $out
            '';
        # #1887: tests/failing-jobs-extraction.sh pins the main-broken
        # watcher's failing-jobs extraction (`.github/scripts/
        # failing-jobs.sh`) against saved jobs-JSON pages, so a copy
        # that drops pagination fails here instead of merging green.
        # The script under test calls a stubbed `gh`; the stub applies
        # the caller's --jq program with real jq, hence the jq input.
        failing-jobs-tests =
          pkgs.runCommandLocal "failing-jobs-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.jq
              ];
            }
            ''
              mkdir -p .github/scripts tests
              cp ${./.github/scripts/failing-jobs.sh} .github/scripts/failing-jobs.sh
              cp ${./tests/failing-jobs-extraction.sh} tests/failing-jobs-extraction.sh
              chmod u+w .github/scripts/failing-jobs.sh tests/failing-jobs-extraction.sh
              sed -i "s|#!/usr/bin/env bash|#!${pkgs.bash}/bin/bash|g" .github/scripts/failing-jobs.sh tests/failing-jobs-extraction.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash tests/failing-jobs-extraction.sh
              touch $out
            '';
        # #2068: tests/workflow-dispatch-timeouts.sh pins the inline
        # OIDC mints and pm-dispatch POSTs in the two dispatch
        # workflows to explicit curl deadlines (mirroring the bounded
        # helper calls from #1997), so an unbounded inline request
        # cannot merge back in and stall a job until its outer
        # timeout.
        workflow-dispatch-timeouts =
          pkgs.runCommandLocal "workflow-dispatch-timeouts"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gawk
                pkgs.gnugrep
              ];
            }
            ''
              mkdir -p .github/workflows tests
              cp ${./.github/workflows/main-broken-watcher.yml} .github/workflows/main-broken-watcher.yml
              cp ${./.github/workflows/flake-checks-build.yml} .github/workflows/flake-checks-build.yml
              cp ${./tests/workflow-dispatch-timeouts.sh} tests/workflow-dispatch-timeouts.sh
              chmod u+w .github/workflows/*.yml tests/workflow-dispatch-timeouts.sh
              sed -i "s|#!/usr/bin/env bash|#!${pkgs.bash}/bin/bash|g" tests/workflow-dispatch-timeouts.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash tests/workflow-dispatch-timeouts.sh
              touch $out
            '';
        # #1149: simple-rebuild.test.sh pins simple-rebuild.sh's
        # mode-flag parser -- --build-only with --activate-only in
        # either order and a repeated --activate-only exit 2 naming
        # the flags instead of silently last-winning across the
        # no-sudo/sudo privilege split, and valid invocations parse
        # exactly as before. The suite extracts the real parser
        # segment from the script and runs it under zsh (the script's
        # interpreter), so it needs zsh but no build/activation.
        simple-rebuild-tests =
          pkgs.runCommandLocal "simple-rebuild-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.zsh
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gawk
                # agent_answers isolates each cmd: probe in its own process
                # group via perl setpgrp (#2221); perl is stock macOS on the
                # laptop, but the sandbox needs it provided explicitly.
                pkgs.perl
              ]
              ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.procps ];
            }
            ''
              cp ${./simple-rebuild.sh} simple-rebuild.sh
              cp ${./simple-rebuild.test.sh} simple-rebuild.test.sh
              mkdir -p lib
              cp ${./lib/test-harness.sh} lib/test-harness.sh
              chmod u+w simple-rebuild.sh simple-rebuild.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./simple-rebuild.test.sh
              touch $out
            '';
        # #2030: simple-rebuild-phase-build.test.sh pins phase_build's
        # staleness guard -- a zero-exit build that leaves an old ./result
        # is rejected, and only a link this build wrote is recorded. It
        # extracts the real phase_build and stubs nix, so it needs no build.
        simple-rebuild-phase-build-tests =
          pkgs.runCommandLocal "simple-rebuild-phase-build-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gawk
              ];
            }
            ''
              cp ${./simple-rebuild.sh} simple-rebuild.sh
              cp ${./simple-rebuild-phase-build.test.sh} simple-rebuild-phase-build.test.sh
              mkdir -p lib
              cp ${./lib/test-harness.sh} lib/test-harness.sh
              chmod u+w simple-rebuild.sh simple-rebuild-phase-build.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./simple-rebuild-phase-build.test.sh
              touch $out
            '';
        # #2052: simple-rebuild-token-race.test.sh pins
        # refresh_nix_access_token()'s per-invocation temp file -- overlapping
        # refreshes each exit 0 with an atomic single-line result and no temp
        # debris, where the old shared temp path aborted colliding rebuilds
        # under set -e. The suite extracts the real function from the script
        # and runs it under zsh (the script's interpreter), so it needs zsh
        # but no build/activation.
        simple-rebuild-token-race-tests =
          pkgs.runCommandLocal "simple-rebuild-token-race-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.zsh
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gawk
              ];
            }
            ''
              cp ${./simple-rebuild.sh} simple-rebuild.sh
              cp ${./simple-rebuild-token-race.test.sh} simple-rebuild-token-race.test.sh
              mkdir -p lib
              cp ${./lib/test-harness.sh} lib/test-harness.sh
              chmod u+w simple-rebuild.sh simple-rebuild-token-race.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./simple-rebuild-token-race.test.sh
              touch $out
            '';
        # #1864: simple-rebuild-staging.test.sh pins simple-rebuild.sh's
        # scoped staging -- a valid run registers only the new flake
        # inputs a tracked file references (intent-to-add, removed
        # before any commit) and never stages unrelated tracked edits
        # or untracked files, in normal and --no-commit modes. The
        # suite drives the real script in a disposable repo, with the
        # nix build invocation redirected to a stub that probes the
        # flake's view with the real nix (the #1852 precedent).
        simple-rebuild-staging-tests =
          pkgs.runCommandLocal "simple-rebuild-staging-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.zsh
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gawk
                pkgs.git
                pkgs.nix
              ];
            }
            ''
              cp ${./simple-rebuild.sh} simple-rebuild.sh
              cp ${./simple-rebuild-staging.test.sh} simple-rebuild-staging.test.sh
              chmod u+w simple-rebuild.sh simple-rebuild-staging.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./simple-rebuild-staging.test.sh
              touch $out
            '';
        # #1804: install-determinate-nix.test.sh pins
        # install-determinate-nix's argument validation -- extra
        # arguments and flag-shaped hostnames exit 2 naming the
        # offending argument before any side effect, -h/--help
        # prints usage with exit 0, and valid default/explicit
        # hostname invocations parse exactly as before. The suite
        # extracts the real parse segment from the script and runs
        # it under zsh (the script's interpreter) with scutil
        # stubbed, so it needs zsh but no Mac and installs nothing.
        install-determinate-nix-tests =
          pkgs.runCommandLocal "install-determinate-nix-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.zsh
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gawk
              ];
            }
            ''
              cp ${./install-determinate-nix} install-determinate-nix
              cp ${./install-determinate-nix.test.sh} install-determinate-nix.test.sh
              mkdir -p lib
              cp ${./lib/test-harness.sh} lib/test-harness.sh
              chmod u+w install-determinate-nix install-determinate-nix.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./install-determinate-nix.test.sh
              touch $out
            '';
        # #1148: check-pin-sync.test.py — the probes for
        # pkgs/bun-bin/check-pin-sync.py (missing workflow / missing
        # hashes / malformed hashes must exit 2, never traceback at
        # the exit-1 "out of sync" signal; in-sync/out-of-sync
        # baselines unchanged). The test locates the script beside
        # itself and its no-arg baseline resolves the repo root two
        # levels up from the script, so copy both pin files into the
        # check tree in that layout.
        bun-pin-sync-tests =
          pkgs.runCommandLocal "bun-pin-sync-tests"
            {
              nativeBuildInputs = [ pkgs.python3 ];
            }
            ''
              mkdir -p pkgs/bun-bin .github/workflows
              cp ${./pkgs/bun-bin/check-pin-sync.py} pkgs/bun-bin/check-pin-sync.py
              cp ${./pkgs/bun-bin/check-pin-sync.test.py} pkgs/bun-bin/check-pin-sync.test.py
              cp ${./pkgs/bun-bin/hashes.json} pkgs/bun-bin/hashes.json
              cp ${./.github/workflows/buffer-backup-renovate-bun-sync.yml} .github/workflows/buffer-backup-renovate-bun-sync.yml
              python3 pkgs/bun-bin/check-pin-sync.test.py
              touch $out
            '';
        # #414: plugins/warp-import.test.mjs (25 tests) was run by nothing —
        # no workflow, recipe, or check referenced it. Run every
        # plugins/*.test.mjs here so `nix flake check` fails when a plugin
        # regresses; the glob picks up future suites (e.g. sidepulse) too.
        plugins-tests =
          pkgs.runCommandLocal "plugins-tests"
            {
              nativeBuildInputs = [ pkgs.nodejs ];
              src = ./plugins;
              root = inputs.self;
            }
            ''
              mkdir -p ./repo-src/plugins ./repo-src/.agents/skills
              cp -r $src/. ./repo-src/plugins/
              cp $root/flake.nix ./repo-src/flake.nix
              cp -r $root/instructions $root/tool-definitions ./repo-src/
              cp -r $root/.agents/skills/delegate $root/.agents/skills/mcpx-scripts $root/.agents/skills/merge-first ./repo-src/.agents/skills/
              chmod -R u+w ./repo-src
              cd ./repo-src
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              found=0
              for t in plugins/*.test.mjs; do
                [ -e "$t" ] || continue
                found=1
                echo "== $t"
                node "$t"
              done
              if [ "$found" -eq 0 ]; then
                echo "no plugins/*.test.mjs suites found" >&2
                exit 1
              fi
              touch $out
            '';
        # #2415: eight inventoried suites were run by nothing — no flake
        # check, just recipe, or workflow referenced them, so a regression
        # in any of those scripts would land silently (the #472/#967 class,
        # third time). Wire them here, one check per interpreter family.
        # The two rd-picker files are NOT duplicates: rd-picker-autogrant
        # .test.py is the script-style #2092 grant() blind-click probe and
        # test_rd_picker_autogrant.py is the unittest #1956 failed-hyprctl
        # -query suite; both run in the python check below.
        orphaned-bash-suites-tests =
          pkgs.runCommandLocal "orphaned-bash-suites-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.nix
              ];
              src = inputs.self;
            }
            ''
              mkdir -p pkgs/agy-acp-units pkgs
              cp $src/pkgs/agy-acp-units/agy-auth-verify-unit.sh $src/pkgs/agy-acp-units/agy-auth-verify-unit.test.sh pkgs/agy-acp-units/
              cp $src/pkgs/alt-tab-debug.nix $src/pkgs/alt-tab-debug.test.sh pkgs/
              chmod -R u+w pkgs
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export NIX_PATH="nixpkgs=${inputs.nixpkgs}"
              bash pkgs/agy-acp-units/agy-auth-verify-unit.test.sh
              # alt-tab-debug.test.sh drives nix-instantiate --eval, which
              # cannot open the host store's big-lock from inside a build
              # sandbox; shim it to the dummy store (pure evaluation only).
              mkdir -p nixshim
              printf '#!%s\nexec %s --store dummy:// "$@"\n' "$(command -v bash)" "${pkgs.nix}/bin/nix-instantiate" > nixshim/nix-instantiate
              chmod +x nixshim/nix-instantiate
              export PATH="$PWD/nixshim:$PATH"
              bash pkgs/alt-tab-debug.test.sh
              touch $out
            '';
        # The context diagnostics are offline fixtures, not live provider probes.
        # Stage their transitive imports too: capture loads the description plugin,
        # and warming policy parsing invokes Node with the shared JSONC parser.
        context-diagnostics-tests =
          pkgs.runCommandLocal "context-diagnostics-tests"
            {
              nativeBuildInputs = [
                pkgs.nodejs_24
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              mkdir -p scripts/context-diet-capture plugins .agents/skills/delegate/scripts
              cp $src/scripts/context-diet-capture.test.mjs $src/scripts/context-warming-check.py $src/scripts/context-warming-check.test.py scripts/
              cp $src/scripts/context-diet-capture/index.ts scripts/context-diet-capture/
              cp $src/plugins/tool-definitions.ts plugins/
              cp $src/.agents/skills/delegate/scripts/jsonc.mjs .agents/skills/delegate/scripts/
              chmod -R u+w scripts plugins .agents
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              node scripts/context-diet-capture.test.mjs
              python3 scripts/context-warming-check.test.py
              touch $out
            '';
        orphaned-python-suites-tests =
          pkgs.runCommandLocal "orphaned-python-suites-tests"
            {
              nativeBuildInputs = [ pkgs.python3 ];
              src = inputs.self;
            }
            ''
              mkdir -p pkgs/rustdesk-units scripts
              cp $src/pkgs/check-tool-pins.py $src/pkgs/check-tool-pins.test.py pkgs/
              cp $src/pkgs/rustdesk-units/rd-picker-autogrant.py $src/pkgs/rustdesk-units/rd-picker-autogrant.test.py $src/pkgs/rustdesk-units/test_rd_picker_autogrant.py pkgs/rustdesk-units/
              cp $src/scripts/sidepulse-led-demo.py $src/scripts/sidepulse-led-demo.test.py scripts/
              chmod -R u+w pkgs scripts
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              python3 pkgs/check-tool-pins.test.py
              python3 pkgs/rustdesk-units/rd-picker-autogrant.test.py
              python3 pkgs/rustdesk-units/test_rd_picker_autogrant.py
              python3 scripts/sidepulse-led-demo.test.py
              touch $out
            '';
        orphaned-node-suites-tests =
          let
            # On macOS, /bin/ps is setuid-root and rejected with EPERM inside
            # the Nix build sandbox; nixpkgs' pkgs.ps (adv_cmds) is a non-setuid
            # store binary that supports `-p <pid> -o args=`.
            psPkg = if pkgs.stdenv.hostPlatform.isDarwin then pkgs.ps else pkgs.procps;
            # Inspect the evaluated production recipe without building all of
            # OpenCode just to test ps. psPkg remains an explicit runtime input.
            managedWrapperRecipe = pkgs.writeText "opencode-managed-wrapper-recipe" (
              builtins.unsafeDiscardStringContext (mkPackages pkgs).opencode.drvAttrs.buildCommand
            );
          in
          pkgs.runCommandLocal "orphaned-node-suites-tests"
            {
              nativeBuildInputs = [
                pkgs.nodejs_24
                psPkg
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              mkdir -p scripts .agents/skills/delegate/scripts
              cp $src/scripts/skill-trigger-eval.mjs $src/scripts/skill-trigger-eval.test.mjs scripts/
              cp $src/.agents/skills/delegate/scripts/jsonc.mjs $src/.agents/skills/delegate/scripts/pools.mjs $src/.agents/skills/delegate/scripts/pools.test.mjs .agents/skills/delegate/scripts/
              cp $src/opencode-managed-cli.mjs $src/opencode-managed-cli.test.mjs ./
              cp $src/opencode-global.jsonc $src/opencode-pool-levels.test.mjs $src/opencode-managed-ps.test.py ./
              chmod -R u+w scripts .agents opencode-managed-cli.mjs opencode-managed-cli.test.mjs
              export HOME="$TMPDIR/home"
              export XDG_CONFIG_HOME="$HOME/config" XDG_DATA_HOME="$HOME/data"
              export XDG_CACHE_HOME="$HOME/cache" XDG_STATE_HOME="$HOME/state"
              export XDG_RUNTIME_DIR="$HOME/runtime" XDG_CONFIG_DIRS="$HOME/config-dirs" XDG_DATA_DIRS="$HOME/data-dirs"
              unset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT
              export OPENCODE_MANAGED_PS_BIN="${psPkg}/bin/ps"
              mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_CACHE_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR" "$XDG_CONFIG_DIRS" "$XDG_DATA_DIRS"
              node scripts/skill-trigger-eval.test.mjs
              node .agents/skills/delegate/scripts/pools.test.mjs
              node --test opencode-managed-cli.test.mjs
              node --test opencode-pool-levels.test.mjs
              python3 opencode-managed-ps.test.py ${managedWrapperRecipe} "${psPkg}/bin/ps"
              touch $out
            '';
        # #472: opencode-db-pids.test.sh (the #467 regression test for the
        # opencode_pids() guard in opencode-db-vacuum.sh /
        # opencode-db-prune.sh) was run by nothing — no recipe, check, or
        # workflow referenced it, so the guard that regressed in
        # #461/#465/#467 could regress again silently. The test is
        # self-contained (it shadows ps with synthetic rows; no opencode
        # binary, lsof, or database needed), so run it here.
        opencode-db-pids-tests =
          pkgs.runCommandLocal "opencode-db-pids-tests"
            {
              nativeBuildInputs = [ pkgs.bash ];
              src = inputs.self;
            }
            ''
              cp $src/opencode-db-vacuum.sh $src/opencode-db-prune.sh $src/opencode-db-pids.test.sh ./
              mkdir -p lib
              cp $src/lib/common.sh $src/lib/opencode-db.sh lib/
              cp $src/lib/arg-probe.sh lib/
              chmod u+w ./opencode-db-vacuum.sh ./opencode-db-prune.sh ./opencode-db-pids.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./opencode-db-pids.test.sh
              touch $out
            '';
        # #941: opencode-db-args.test.sh pins the argument parsers of (extended to backup-prune, folded into the shared probe matrix, #1147)
        # opencode-db-vacuum.sh / opencode-db-prune.sh — every
        # value-taking option must reject an empty or flag-shaped value
        # naming the option, so "--into --dry-run" cannot swallow the
        # flag and run a real vacuum (the #930 pattern). Self-contained
        # apart from sqlite3 for the vacuum happy-path control.
        opencode-db-args-tests =
          pkgs.runCommandLocal "opencode-db-args-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.sqlite
              ];
              src = inputs.self;
            }
            ''
              cp $src/opencode-db-vacuum.sh $src/opencode-db-prune.sh $src/opencode-db-backup-prune.sh $src/opencode-db-args.test.sh ./
              mkdir -p lib
              cp $src/lib/common.sh $src/lib/opencode-db.sh lib/
              cp $src/lib/arg-probe.sh lib/
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./opencode-db-vacuum.sh ./opencode-db-prune.sh ./opencode-db-backup-prune.sh ./opencode-db-args.test.sh
              export HARNESS_CHECK=1
              bash ./opencode-db-args.test.sh
              touch $out
            '';
        # #1050: opencode-db-prune.test.sh drives the real prune script
        # against fixture SQLite DBs -- dry-run eligibility, the batched
        # delete itself (newest/non-snapshot/sync-owned rows survive),
        # --archive + --restore-session round-trip, integrity asserted.
        # The destructive core had no executable test while every
        # peripheral property (args #941, pids #472) was pinned. Needs
        # gzip for the archive compressor fallback (zstd preferred when
        # present) and coreutils for date/mktemp.
        opencode-db-prune-tests =
          pkgs.runCommandLocal "opencode-db-prune-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.sqlite
                pkgs.gzip
                pkgs.coreutils
              ];
              src = inputs.self;
            }
            ''
              cp $src/opencode-db-vacuum.sh $src/opencode-db-prune.sh $src/opencode-db-prune.test.sh ./
              mkdir -p lib
              cp $src/lib/common.sh $src/lib/opencode-db.sh lib/
              cp $src/lib/arg-probe.sh lib/
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./opencode-db-vacuum.sh ./opencode-db-prune.sh ./opencode-db-prune.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./opencode-db-prune.test.sh
              touch $out
            '';
        # #1088: opencode-db-vacuum.test.sh drives the real vacuum script
        # against fixture SQLite DBs -- the VACUUM INTO + verify + swap
        # core (shrink, 500/500/500/10 row counts, .old backup, integrity),
        # the existing-.old/.compact refusals, --no-backup, a custom
        # --into, and --auto-vacuum reading back INCREMENTAL. The args and
        # pids suites pin only the parser and the pid guard; the
        # destructive swap had no executable test.
        opencode-db-vacuum-tests =
          pkgs.runCommandLocal "opencode-db-vacuum-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.sqlite
                pkgs.coreutils
              ];
              src = inputs.self;
            }
            ''
              cp $src/opencode-db-vacuum.sh $src/opencode-db-vacuum.test.sh ./
              mkdir -p lib
              cp $src/lib/common.sh $src/lib/opencode-db.sh lib/
              cp $src/lib/arg-probe.sh lib/
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./opencode-db-vacuum.sh ./opencode-db-vacuum.test.sh
              export HARNESS_CHECK=1
              export VACUUM_TEST_SECOND_FS_DIR="$TMPDIR/vacuum-test-second-fs"
              bash ./opencode-db-vacuum.test.sh
              touch $out
            '';
        # #659: opencode-db-backup-prune.test.sh pins the retention for
        # `just opencode-db-backup`'s timestamped backup dirs -- dry-run
        # lists exactly the beyond-keep set and deletes nothing, --apply
        # deletes exactly that set, the newest backup is never listed,
        # and non-timestamp entries are never touched. Self-contained:
        # fixture dirs only, no database needed.
        opencode-db-backup-prune-tests =
          pkgs.runCommandLocal "opencode-db-backup-prune-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
              ];
              src = inputs.self;
            }
            ''
              cp $src/opencode-db-backup-prune.sh $src/opencode-db-backup-prune.test.sh ./
              mkdir -p lib
              cp $src/lib/common.sh lib/
              cp $src/lib/arg-probe.sh lib/
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./opencode-db-backup-prune.sh ./opencode-db-backup-prune.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./opencode-db-backup-prune.test.sh
              touch $out
            '';
        # #1758: opencode-db-backup.test.sh pins the backup writers
        # completion proof — a happy-path run publishes exactly one
        # timestamp dir whose copy carries the WAL-only rows; a failing
        # clone cp exits non-zero and publishes nothing; a cp that
        # silently drops the WAL copy is caught by the content check
        # (live counts recorded under the write lock vs the staged
        # copy). Self-contained: fixture WAL database only.
        opencode-db-backup-tests =
          pkgs.runCommandLocal "opencode-db-backup-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.sqlite
              ];
              src = inputs.self;
            }
            ''
              cp $src/opencode-db-backup.sh $src/opencode-db-backup.test.sh $src/opencode-db-backup-prune.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./opencode-db-backup.sh ./opencode-db-backup.test.sh ./opencode-db-backup-prune.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./opencode-db-backup.test.sh
              touch $out
            '';
        # 2026-12-15 incident: opencode-db-guard.test.sh drives the real
        # guard (first-run gate, kernel fcntl.flock locking, SIGPIPE-safe
        # error-storm detection, quarantine-first concurrency, non-lowering
        # release, process diagnostics, shared strict proof validation,
        # reserve-checked transactional offsite export) against WAL-mode
        # fixture databases with every side effect stubbed. Self-contained.
        opencode-db-guard-tests =
          pkgs.runCommandLocal "opencode-db-guard-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gawk
                pkgs.gnutar
                pkgs.python3
                pkgs.sqlite
                pkgs.zstd
              ];
              src = inputs.self;
            }
            ''
              unset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT OPENCODE_TEST_SAFE_ROOT
              cp $src/opencode-db-guard.sh $src/opencode-db-snapshot.py $src/opencode-db-guard.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./opencode-db-guard.sh ./opencode-db-snapshot.py ./opencode-db-guard.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./opencode-db-guard.test.sh
              touch $out
            '';
        # Read-only SQLite online backup + fcntl.flock serialization +
        # proof.json commit-last + strict proof-only UTC retention + SIGTERM
        # cleanup (opencode-db-snapshot.py) against WAL-mode fixtures.
        opencode-db-snapshot-tests =
          pkgs.runCommandLocal "opencode-db-snapshot-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.python3
                pkgs.sqlite
              ];
              src = inputs.self;
            }
            ''
              unset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT OPENCODE_TEST_SAFE_ROOT
              cp $src/opencode-db-snapshot.py $src/opencode-db-snapshot.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./opencode-db-snapshot.py ./opencode-db-snapshot.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./opencode-db-snapshot.test.sh
              touch $out
            '';
        # Real evaluated opencode-db-protection.nix proof (default OFF vs
        # enabled ON, real built wrappers incl. L1 Nix sqlite3 on idle WAL DB,
        # rendered JSON config), safe CLI wrapper path/case/traversal refusals,
        # both-volume conservative preflight, and pinned Litestream 0.5.18
        # fixture round-trip drill.
        opencode-litestream-drill-tests =
          let
            evalMod =
              extra:
              pkgs.lib.evalModules {
                specialArgs = { inherit pkgs; };
                modules = [
                  ./opencode-db-protection.nix
                  (
                    { config, lib, ... }:
                    let
                      plistEntry =
                        { config, name, ... }:
                        {
                          options = {
                            enable = lib.mkOption {
                              type = lib.types.bool;
                              default = true;
                            };
                            text = lib.mkOption {
                              type = lib.types.lines;
                              default = "";
                            };
                            source = lib.mkOption {
                              type = lib.types.path;
                            };
                          };
                          config.source = lib.mkDefault (pkgs.writeText name config.text);
                        };
                    in
                    {
                      options = {
                        system.primaryUser = lib.mkOption { type = lib.types.str; };
                        system.activationScripts.preActivation.text = lib.mkOption {
                          type = lib.types.lines;
                          default = "";
                        };
                        users.users = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
                        environment.systemPackages = lib.mkOption {
                          type = lib.types.listOf lib.types.package;
                          default = [ ];
                        };
                        environment.userLaunchAgents = lib.mkOption {
                          type = lib.types.attrsOf (lib.types.submodule plistEntry);
                          default = { };
                        };
                        launchd.user.agents = lib.mkOption {
                          type = lib.types.attrsOf lib.types.anything;
                          default = { };
                        };
                        home-manager.users = lib.mkOption {
                          type = lib.types.attrsOf lib.types.anything;
                          default = { };
                        };
                      };
                      config = lib.mkMerge [
                        {
                          system.primaryUser = "fixtureuser";
                          users.users.fixtureuser.home = "/Users/fixtureuser";
                          environment.userLaunchAgents = lib.mapAttrs' (
                            _: v:
                            lib.nameValuePair "${v.serviceConfig.Label}.plist" {
                              text = lib.generators.toPlist { escape = true; } v.serviceConfig;
                            }
                          ) config.launchd.user.agents;
                        }
                        extra
                      ];
                    }
                  )
                ];
              };
            defaultEval = evalMod { };
            enabledEval = evalMod { services.opencode.litestream.enable = true; };
            pkgByName = list: name: builtins.head (builtins.filter (p: (p.name or "") == name) list);
            evalGuardPkg = pkgByName enabledEval.config.environment.systemPackages "opencode-db-guard";
            evalCliPkg = pkgByName enabledEval.config.environment.systemPackages "opencode-litestream";
            enabledLsStart = builtins.elemAt enabledEval.config.launchd.user.agents.opencode-litestream.serviceConfig.ProgramArguments 3;
            enabledHourly = builtins.elemAt enabledEval.config.launchd.user.agents.opencode-db-backup-hourly.serviceConfig.ProgramArguments 4;
            enabledOffsite = builtins.elemAt enabledEval.config.launchd.user.agents.opencode-db-offsite.serviceConfig.ProgramArguments 4;
            defaultJson = pkgs.writeText "eval-default.json" (
              builtins.toJSON {
                agents = builtins.attrNames defaultEval.config.launchd.user.agents;
                offsite_script = builtins.elemAt defaultEval.config.launchd.user.agents.opencode-db-offsite.serviceConfig.ProgramArguments 4;
              }
            );
            enabledJson = pkgs.writeText "eval-enabled.json" (
              builtins.toJSON {
                agents = builtins.attrNames enabledEval.config.launchd.user.agents;
                litestream_start_script = enabledLsStart;
                hourly_script = enabledHourly;
                offsite_script = enabledOffsite;
                # Extracted from the real built opencode-litestream wrapper below at check runtime if needed;
                # also realized directly by grep from enabledLsStart.
                litestream_config = "__FROM_START_SCRIPT__";
              }
            );
          in
          pkgs.runCommandLocal "opencode-litestream-drill-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.findutils
                pkgs.gawk
                pkgs.litestream
                pkgs.python3
                pkgs.sqlite
              ];
              src = inputs.self;
            }
            ''
              unset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT OPENCODE_TEST_SAFE_ROOT
              cp $src/opencode-litestream-cli.sh $src/opencode-litestream-preflight.sh $src/opencode-litestream-drill.test.sh $src/opencode-db-protection.nix ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./opencode-litestream-cli.sh ./opencode-litestream-preflight.sh ./opencode-litestream-drill.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              cfg_path="$(grep -Eo '/nix/store/[^ "]+-opencode-litestream\.yml' ${enabledLsStart} | head -n 1)"
              [ -f "$cfg_path" ]
              preflight_bin="$(grep -Eo '/nix/store/[^ "]+-opencode-litestream-preflight/bin/opencode-litestream-preflight' ${enabledLsStart} | head -n 1)"
              [ -x "$preflight_bin" ]
              python3 -I - ${enabledJson} "$cfg_path" "$TMPDIR/eval-enabled.json" <<'PY'
              import json, sys
              d = json.load(open(sys.argv[1]))
              d["litestream_config"] = sys.argv[2]
              json.dump(d, open(sys.argv[3], "w"))
              PY
              export EVAL_DEFAULT_JSON="${defaultJson}"
              export EVAL_ENABLED_JSON="$TMPDIR/eval-enabled.json"
              export EVAL_LITESTREAM_CONFIG="$cfg_path"
              export EVAL_GUARD_WRAPPER="${evalGuardPkg}/bin/opencode-db-guard"
              export EVAL_CLI_WRAPPER="${evalCliPkg}/bin/opencode-litestream"
              export EVAL_PREFLIGHT_WRAPPER="$preflight_bin"
              export HARNESS_CHECK=1
              bash ./opencode-litestream-drill.test.sh
              touch $out
            '';
        # Durable all-switch backup barrier (opencode-db-switch-barrier.py +
        # opencode-db-pause-wrapper.sh + opencode-db-protection.nix hooks &
        # canonical 3-plist closure retention under userLaunchAgents.*.enable=false).
        opencode-db-backup-barrier-tests =
          let
            evalBarrier =
              extra:
              pkgs.lib.evalModules {
                specialArgs = { inherit pkgs; };
                modules = [
                  ./opencode-db-protection.nix
                  (
                    { config, lib, ... }:
                    let
                      plistEntry =
                        { config, name, ... }:
                        {
                          options = {
                            enable = lib.mkOption {
                              type = lib.types.bool;
                              default = true;
                            };
                            text = lib.mkOption {
                              type = lib.types.lines;
                              default = "";
                            };
                            source = lib.mkOption {
                              type = lib.types.path;
                            };
                          };
                          config.source = lib.mkDefault (pkgs.writeText name config.text);
                        };
                    in
                    {
                      options = {
                        system.primaryUser = lib.mkOption { type = lib.types.str; };
                        system.activationScripts.preActivation.text = lib.mkOption {
                          type = lib.types.lines;
                          default = "";
                        };
                        users.users = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
                        environment.systemPackages = lib.mkOption {
                          type = lib.types.listOf lib.types.package;
                          default = [ ];
                        };
                        environment.userLaunchAgents = lib.mkOption {
                          type = lib.types.attrsOf (lib.types.submodule plistEntry);
                          default = { };
                        };
                        launchd.user.agents = lib.mkOption {
                          type = lib.types.attrsOf lib.types.anything;
                          default = { };
                        };
                        home-manager.users = lib.mkOption {
                          type = lib.types.attrsOf lib.types.anything;
                          default = { };
                        };
                      };
                      config = lib.mkMerge [
                        {
                          system.primaryUser = "fixtureuser";
                          users.users.fixtureuser.home = "/Users/fixtureuser";
                          environment.userLaunchAgents = lib.mapAttrs' (
                            _: v:
                            lib.nameValuePair "${v.serviceConfig.Label}.plist" {
                              text = lib.generators.toPlist { escape = true; } v.serviceConfig;
                            }
                          ) config.launchd.user.agents;
                        }
                        extra
                      ];
                    }
                  )
                ];
              };
            normalEval = evalBarrier { };
            disabledFilesEval = evalBarrier {
              environment.userLaunchAgents = {
                "org.nixos.opencode-db-guard-watch.plist".enable = pkgs.lib.mkForce false;
                "org.nixos.opencode-db-backup-hourly.plist".enable = pkgs.lib.mkForce false;
                "org.nixos.opencode-db-offsite.plist".enable = pkgs.lib.mkForce false;
              };
            };
            pkgByName = list: name: builtins.head (builtins.filter (p: (p.name or "") == name) list);
            normalMgr = pkgByName normalEval.config.environment.systemPackages "opencode-db-switch-barrier";
            disabledMgr = pkgByName disabledFilesEval.config.environment.systemPackages "opencode-db-switch-barrier";
            pauseWrapperBin = builtins.elemAt normalEval.config.launchd.user.agents.opencode-db-guard-watch.serviceConfig.ProgramArguments 3;
            hmMockLib = {
              hm.dag.entryAfter = deps: data: { inherit deps data; };
            };
            hmRes = normalEval.config.home-manager.users.fixtureuser { lib = hmMockLib; };
            hmAct = hmRes.home.activation.opencodeBackupBarrierResume;
            disabledEnabledCount = builtins.length (
              pkgs.lib.filter (f: f.enable) (
                builtins.attrValues disabledFilesEval.config.environment.userLaunchAgents
              )
            );
            evalJson = pkgs.writeText "eval-barrier.json" (
              builtins.toJSON {
                agents = builtins.attrNames normalEval.config.launchd.user.agents;
                pre_activation = normalEval.config.system.activationScripts.preActivation.text;
                hm_resume_after = hmAct.deps;
                hm_resume_text = hmAct.data;
                plist_bundle = "__FROM_MANAGER__";
                disabled_user_launch_agents_enabled_count = disabledEnabledCount;
                disabled_canonical_sources = {
                  "org.nixos.opencode-db-guard-watch" =
                    "${disabledFilesEval.config.environment.userLaunchAgents."org.nixos.opencode-db-guard-watch.plist".source
                    }";
                  "org.nixos.opencode-db-backup-hourly" =
                    "${disabledFilesEval.config.environment.userLaunchAgents."org.nixos.opencode-db-backup-hourly.plist".source
                    }";
                  "org.nixos.opencode-db-offsite" =
                    "${disabledFilesEval.config.environment.userLaunchAgents."org.nixos.opencode-db-offsite.plist".source
                    }";
                };
              }
            );
          in
          pkgs.runCommandLocal "opencode-db-backup-barrier-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.python3
              ];
              exportReferencesGraph = [
                "barrier-closure"
                disabledMgr
              ];
              src = inputs.self;
            }
            ''
              unset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT OPENCODE_TEST_SAFE_ROOT
              cp $src/opencode-db-pause-wrapper.sh $src/opencode-db-switch-barrier.py $src/opencode-db-switch-barrier.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./opencode-db-pause-wrapper.sh ./opencode-db-switch-barrier.py ./opencode-db-switch-barrier.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bundle_path="$(grep -Eo '/nix/store/[^ '"'"'"]+-opencode-db-backup-plists' ${normalMgr}/bin/opencode-db-switch-barrier | head -n 1)"
              [ -d "$bundle_path/plists" ]
              python3 -I - ${evalJson} "$bundle_path" "$TMPDIR/eval-barrier.json" <<'PY'
              import json, sys
              d = json.load(open(sys.argv[1]))
              d["plist_bundle"] = sys.argv[2]
              json.dump(d, open(sys.argv[3], "w"))
              PY
              export EVAL_BARRIER_JSON="$TMPDIR/eval-barrier.json"
              export EVAL_DISABLED_CLOSURE_GRAPH="$PWD/barrier-closure"
              export EVAL_PAUSE_WRAPPER="${pauseWrapperBin}"
              export EVAL_BARRIER_MANAGER="${normalMgr}/bin/opencode-db-switch-barrier"
              export HARNESS_CHECK=1
              bash ./opencode-db-switch-barrier.test.sh
              touch $out
            '';
        # #557: var-folders-clean.test.sh (the #553 test for clean.sh's
        # /private/var/folders sweep) was run by nothing, tested a pasted
        # copy of the loops instead of the shipped logic, and exited 0 on
        # failure. The sweep now lives in var-folders-clean.sh (which
        # clean.sh calls), the test drives that script, and failures exit
        # non-zero — run it here, by name, like opencode-db-pids above.
        var-folders-clean-tests =
          pkgs.runCommandLocal "var-folders-clean-tests"
            {
              nativeBuildInputs = [ pkgs.bash ];
              src = inputs.self;
            }
            ''
              cp $src/var-folders-clean.sh $src/var-folders-clean.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./var-folders-clean.sh ./var-folders-clean.test.sh
              export HARNESS_CHECK=1
              bash ./var-folders-clean.test.sh
              touch $out
            '';
        # #883/#886: symlinker.test.sh drives the real symlinker.sh through
        # run -> undo round-trips — colon-named conflicts (BACKUP records),
        # legacy v2 colon-format undo files, the irrecoverable-undo exit
        # code, and same-second run-id collisions (via a stubbed date) — so
        # the undo safety net cannot regress silently.
        symlinker-tests =
          pkgs.runCommandLocal "symlinker-tests"
            {
              nativeBuildInputs = [ pkgs.bash ];
              src = inputs.self;
            }
            ''
              cp $src/symlinker.sh $src/symlinker.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./symlinker.sh ./symlinker.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./symlinker.test.sh
              touch $out
            '';
        # #1752: tmux-navigator.test.sh extracts the vim-tmux-navigator
        # block from homeUser.nix and loads it in isolated tmux servers -
        # the host version and a stubbed tmux 2.9 - pinning the C-backslash
        # root-table binding for both version branches. The block's old
        # tmux_version assignment was never shell-evaluated by tmux, so
        # the binding silently never installed; no suite covered it.
        tmux-navigator-tests =
          pkgs.runCommandLocal "tmux-navigator-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.tmux
                pkgs.coreutils
                pkgs.gawk
                pkgs.gnugrep
                pkgs.gnused
              ];
              src = inputs.self;
            }
            ''
              cp $src/homeUser.nix $src/tmux-navigator.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./homeUser.nix ./tmux-navigator.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./tmux-navigator.test.sh
              touch $out
            '';
        # #1851: gc-root-activation.test.sh extracts the
        # rootActivatedGeneration entry from homeUser.nix and pins its
        # end-of-DAG anchor (entryAfter every other entry in the built
        # activate script) plus the behaviour that anchor buys: a
        # later-entry failure leaves the prior activated generation's
        # GC root intact, a successful activation advances it.
        gc-root-activation-tests =
          pkgs.runCommandLocal "gc-root-activation-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gawk
                pkgs.gnugrep
                pkgs.gnused
              ];
              src = inputs.self;
            }
            ''
              cp $src/homeUser.nix $src/gc-root-activation.test.sh ./
              chmod u+w ./homeUser.nix ./gc-root-activation.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./gc-root-activation.test.sh
              touch $out
            '';
        # #967: symlink-scripts.test.sh drives the real symlink-commands
        # and symlink-plugins — in place against the repo's real
        # commands/ and plugins/, and as verbatim copies in a fixture
        # tree for the edge cases — pinning fresh link, already-linked
        # no-op, identical-file replacement (not a warning), conflict /
        # elsewhere / broken-symlink preservation with exit 1, --dry-run
        # changing nothing, unknown option exit 2, and the glob
        # divergence (commands links every regular file; plugins only
        # *.{js,ts}, so *.test.mjs is never linked). Neither script had
        # a suite or a check before this.
        symlink-scripts-tests =
          pkgs.runCommandLocal "symlink-scripts-tests"
            {
              nativeBuildInputs = [ pkgs.bash ];
              src = inputs.self;
            }
            ''
              cp $src/symlink-commands $src/symlink-plugins $src/symlink-scripts.test.sh ./
              cp -r $src/commands $src/plugins ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./symlink-commands ./symlink-plugins ./symlink-scripts.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./symlink-scripts.test.sh
              touch $out
            '';
        # #983: search.test.sh drives the real search.sh with a stub
        # brew — PR #959's #957 fix (a failed `brew list --cask` exits
        # 1 naming the step instead of reporting every app) shipped
        # with no test and no check. The suite pins failing/missing
        # brew (exit 1, step named, no findings), working brew (only
        # non-cask apps reported), empty list (all apps, exit 0), and
        # `brew list` running exactly once per invocation.
        search-tests =
          pkgs.runCommandLocal "search-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.findutils
                pkgs.gnugrep
                pkgs.gnused
                # #1779: search.sh parses `brew info --json=v2` output
                # with python3 (the brew-repair pattern).
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              cp $src/search.sh $src/search.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./search.sh ./search.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./search.test.sh
              touch $out
            '';
        # #1892: help-extra-args.test.sh pins the operator-script help
        # contract for the 14 scripts whose -h|--help arm used to exit 0
        # without accounting for the rest of the command line:
        # --help extra and -h --bogus are usage errors (exit 2, the
        # unaccounted argument named); --help / -h alone print usage
        # and exit 0. One shared suite, like opencode-db-args-tests,
        # because the contract is cross-script by definition.
        help-extra-args-tests =
          pkgs.runCommandLocal "help-extra-args-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.findutils
                pkgs.gnugrep
                pkgs.gnused
                pkgs.python3
                pkgs.sqlite
              ];
              src = inputs.self;
            }
            ''
              cp $src/git-discover-repos $src/git-maintain-repos $src/spotlight-exclude-artifacts $src/search.sh $src/patch-vscode-insiders.sh $src/install-vscode-patch-agent.sh $src/var-folders-clean.sh $src/backup-zed.sh $src/code-install-extensions.sh $src/clean.sh $src/symlinker.sh $src/opencode-db-backup-prune.sh $src/opencode-db-prune.sh $src/opencode-db-vacuum.sh $src/help-extra-args.test.sh ./
              mkdir -p lib pkgs/brew-repair pkgs/adopt
              cp $src/lib/common.sh $src/lib/arg-probe.sh $src/lib/git-trusted-roots.sh $src/lib/opencode-db.sh $src/lib/test-harness.sh lib/
              cp $src/pkgs/brew-repair/brew-repair.sh pkgs/brew-repair/
              cp $src/pkgs/adopt/adopt.sh pkgs/adopt/
              chmod -R u+w ./
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./help-extra-args.test.sh
              touch $out
            '';
        # #1190: rebuild-backup-zed.test.sh drives the real
        # rebuild.sh and backup-zed.sh under zsh (their interpreter)
        # -- PR #1169 added their no-argument guards alongside
        # full-clean.sh's (removed 2026-12-08), but only the bash script got a test. The
        # suite stubs git/nix/simple-rebuild.sh for rebuild.sh and
        # uses a fixture HOME for backup-zed.sh, pinning --help/-h
        # (exit 0, usage, no side effects), unknown arguments
        # (exit 2, argument named, no side effects), and no-argument
        # controls for both scripts.
        rebuild-backup-zed-tests =
          pkgs.runCommandLocal "rebuild-backup-zed-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.zsh
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.findutils
              ];
              src = inputs.self;
            }
            ''
              cp $src/rebuild.sh $src/backup-zed.sh $src/rebuild-backup-zed.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./rebuild.sh ./backup-zed.sh ./rebuild-backup-zed.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./rebuild-backup-zed.test.sh
              touch $out
            '';
        # #1852: rebuild-staging.test.sh is the regression test for
        # the #1812 data-safety invariant (a rebuild must not stage
        # unrelated work from the checkout). It passed manually but
        # was referenced by nothing, so a future change could silently
        # reintroduce the staging behavior. The suite copies the real
        # rebuild.sh into a fixture git repo, stubs simple-rebuild.sh
        # and the flake-update invocation, and pins that the tracked
        # edits and the untracked file stay unstaged. The build
        # sandbox has no /usr/bin/env, so the staged scripts are
        # rewritten to store interpreters (the #1873 pattern:
        # patchShebangs for the copied scripts, sed for the test
        # file, whose runtime-generated simple-rebuild.sh stub also
        # carries an env shebang; the repo files are untouched).
        rebuild-staging-tests =
          pkgs.runCommandLocal "rebuild-staging-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.zsh
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gnused
                pkgs.diffutils
                pkgs.git
              ];
              src = inputs.self;
            }
            ''
              cp $src/rebuild.sh $src/simple-rebuild.sh $src/rebuild-staging.test.sh ./
              chmod u+w ./rebuild.sh ./simple-rebuild.sh ./rebuild-staging.test.sh
              patchShebangs ./rebuild.sh ./simple-rebuild.sh
              sed -i "s|#!/usr/bin/env bash|#!${pkgs.bash}/bin/bash|g" ./rebuild-staging.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./rebuild-staging.test.sh
              touch $out
            '';
        # #940: git-discover-repos.test.sh drives the real
        # git-discover-repos through bad, mixed, regular-file, all-valid,
        # --count and --dry-run --path runs — a bad --path used to exit 0,
        # so exit-code-checking callers (clean.sh) saw a successful empty
        # scan instead of a bad argument. It also pins PR #939's
        # flag-shaped-value guards (#951): --path/--depth/--find/--user
        # with a flag-shaped next token exit 2 naming the option.
        git-discover-repos-tests =
          pkgs.runCommandLocal "git-discover-repos-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.git
              ];
              src = inputs.self;
            }
            ''
              cp $src/git-discover-repos $src/git-discover-repos.test.sh ./
              mkdir -p lib
              cp $src/lib/common.sh lib/
              cp $src/lib/arg-probe.sh lib/
              cp $src/lib/git-trusted-roots.sh lib/
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./git-discover-repos ./git-discover-repos.test.sh
              patchShebangs ./git-discover-repos
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./git-discover-repos.test.sh
              touch $out
            '';
        # #951: clean.test.sh drives the real clean.sh parser -- PR #939
        # made its value-taking options reject a flag-shaped next token
        # ("--path --dry-run" used to swallow --dry-run and run the
        # cleanup for real), but added no test for clean.sh. The suite
        # pins --path/--depth/--docker-age rejection (exit 2, option
        # named, no side effects) plus a valid-value control that runs
        # only the unknown-scratch sweep over an empty isolated HOME.
        clean-tests =
          pkgs.runCommandLocal "clean-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.git
                pkgs.sqlite
              ];
              src = inputs.self;
            }
            ''
              cp $src/clean.sh $src/clean.test.sh $src/git-discover-repos $src/var-folders-clean.sh ./
              mkdir -p lib
              cp $src/lib/common.sh lib/
              cp $src/lib/git-trusted-roots.sh lib/
              cp $src/lib/test-harness.sh lib/
              cp $src/lib/arg-probe.sh lib/
              cp $src/lib/outcome-probe.sh lib/
              chmod u+w ./clean.sh ./clean.test.sh ./git-discover-repos ./var-folders-clean.sh
              patchShebangs ./git-discover-repos
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./clean.test.sh
              touch $out
            '';
        # #2012: real Git checks exact/recursive trust, inherited-wildcard
        # reset, foreign-owner refusal outside the roots, and canonical
        # ownership-repair boundaries (ordinary, bare, separate gitdir).
        git-safe-directory-tests =
          pkgs.runCommandLocal "git-safe-directory-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.git
              ];
              src = inputs.self;
            }
            ''
              cp $src/git-discover-repos $src/clean.sh $src/gitSettings.nix $src/ARCHITECTURE.md $src/git-safe-directory.test.sh ./
              mkdir -p lib
              cp $src/lib/common.sh lib/
              cp $src/lib/arg-probe.sh lib/
              cp $src/lib/git-trusted-roots.sh lib/
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./git-discover-repos ./clean.sh ./git-safe-directory.test.sh
              patchShebangs ./git-discover-repos
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./git-safe-directory.test.sh
              touch $out
            '';
        # #2096: the default git identity rendered from gitSettings.nix is
        # the personal noreply address, and the work identity declared in
        # gitIncludes.nix applies only inside work checkouts. Evaluates the
        # real gitIncludes.nix through home-manager's git module (mirroring
        # homePrograms.nix's block, including its include.path merge),
        # renders the /etc/gitconfig twin exactly as configuration.nix does,
        # and drives real Git against both artifacts.
        git-identity-tests =
          let
            hmEval = inputs.home-manager.lib.homeManagerConfiguration {
              inherit pkgs;
              modules = [
                {
                  programs.git = {
                    enable = true;
                    settings = (import ./gitSettings.nix) // {
                      include.path = "~/.config/git/maintenance.config";
                    };
                    includes = import ./gitIncludes.nix;
                  };
                  home = {
                    username = "git-identity-test";
                    homeDirectory = "/home/git-identity-test";
                    stateVersion = "25.11";
                  };
                }
              ];
            };
            hmGitconfig = hmEval.config.xdg.configFile."git/config".source;
            systemGitconfig = pkgs.writeText "gitconfig" (
              pkgs.lib.generators.toGitINI (
                pkgs.lib.recursiveUpdate (import ./gitSettings.nix) {
                  core.excludesFile = "/etc/gitignore";
                  core.fsmonitor = false;
                }
              )
            );
          in
          pkgs.runCommandLocal "git-identity-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.git
              ];
              src = inputs.self;
            }
            ''
              cp $src/gitSettings.nix $src/gitIncludes.nix $src/homePrograms.nix $src/git-identity.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./git-identity.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export RENDERED_GITCONFIG=${systemGitconfig}
              export HM_GITCONFIG=${hmGitconfig}
              export HARNESS_CHECK=1
              bash ./git-identity.test.sh
              touch $out
            '';
        # #1475 phase 2: keep the suite inventory complete, check source
        # spellings that can make stubs fail in a Nix sandbox, and exercise
        # the shared stat double's BSD forms and GNU -c rejection.
        test-harness-conformance =
          pkgs.runCommandLocal "test-harness-conformance"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              export HARNESS_CHECK=1
              ${pkgs.python3}/bin/python3 $src/scripts/test-harness-conformance.py $src
              touch $out
            '';
        # #1077: pkgs/adopt/adopt.test.sh was run by nothing — no flake
        # check, workflow, recipe, or package referenced it, so a
        # regression in adopt.sh (which edits flake.nix) landed silently.
        # The suite drives the real adopt.sh against a scratch flake,
        # including the BWK-strict awk shim cases for #1074. Run it here
        # (checks are eachSystem, so aarch64-darwin gets it too).
        adopt-tests =
          pkgs.runCommandLocal "adopt-tests"
            {
              nativeBuildInputs = [ pkgs.bash ];
              src = inputs.self;
            }
            ''
              mkdir -p pkgs lib
              cp -r $src/pkgs/adopt pkgs/adopt
              cp $src/lib/test-harness.sh lib/
              chmod -R u+w pkgs/adopt
              cd pkgs/adopt
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./adopt.test.sh
              touch $out
            '';
        # #951: git-maintain-repos.test.sh drives the real
        # git-maintain-repos parser -- PR #939's flag-shaped guards for
        # --path/--depth/--jobs/--pack-threads/--reflog-expire had no
        # test. The suite pins rejection (exit 2, option named, no side
        # effects) plus a --dry-run valid-value control over a fixture
        # repo.
        # #978: the check copies must be shebang-patched (here and in the
        # discover/clean/spotlight checks): git-maintain-repos starts worker
        # copies of itself via xargs, and its consumers execute the sibling
        # git-discover-repos directly. The nix build sandbox has no
        # /usr/bin/env, so an unpatched `#!/usr/bin/env bash` copy cannot run.
        # #1999: the suite runs a second time with an external read-only
        # XDG_CONFIG_HOME, pinning the harness's XDG isolation of the
        # scheduler fixture's global-config registration.
        git-maintain-repos-tests =
          pkgs.runCommandLocal "git-maintain-repos-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.git
              ];
              src = inputs.self;
            }
            ''
              cp $src/git-maintain-repos $src/git-maintain-repos.test.sh $src/git-discover-repos ./
              mkdir -p lib
              cp $src/lib/common.sh lib/
              cp $src/lib/arg-probe.sh lib/
              cp $src/lib/git-trusted-roots.sh lib/
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./git-maintain-repos ./git-maintain-repos.test.sh ./git-discover-repos
              patchShebangs ./git-discover-repos ./git-maintain-repos
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./git-maintain-repos.test.sh
              # #1999: a second run starts with an external, read-only
              # XDG_CONFIG_HOME -- the shape that broke the scheduler
              # fixture's `git config --global` registration. The
              # harness isolates the fixture into its own per-run XDG
              # dirs, so the suite passes and the external config is
              # left byte-identical.
              mkdir -p ./external-xdg/git
              printf '[fixture-sentinel]\n\tkey = untouched\n' > ./external-xdg/git/config
              cp ./external-xdg/git/config ./external-xdg/git/config.expected
              chmod -R a-w ./external-xdg
              XDG_CONFIG_HOME=$PWD/external-xdg bash ./git-maintain-repos.test.sh
              diff ./external-xdg/git/config.expected ./external-xdg/git/config
              touch $out
            '';
        # #951: spotlight-exclude-artifacts.test.sh drives the real
        # spotlight-exclude-artifacts parser -- PR #939's flag-shaped
        # guards for --path/--depth had no test ("--path --dry-run" used
        # to run the real marking pass). The suite pins rejection
        # (exit 2, option named, no markers written) plus a --dry-run
        # valid-value control over a fixture repo.
        spotlight-exclude-artifacts-tests =
          pkgs.runCommandLocal "spotlight-exclude-artifacts-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.git
              ];
              src = inputs.self;
            }
            ''
              cp $src/spotlight-exclude-artifacts $src/spotlight-exclude-artifacts.test.sh $src/git-discover-repos ./
              mkdir -p lib
              cp $src/lib/common.sh lib/
              cp $src/lib/test-harness.sh lib/
              cp $src/lib/arg-probe.sh lib/
              cp $src/lib/git-trusted-roots.sh lib/
              chmod u+w ./spotlight-exclude-artifacts ./spotlight-exclude-artifacts.test.sh ./git-discover-repos
              patchShebangs ./git-discover-repos
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./spotlight-exclude-artifacts.test.sh
              touch $out
            '';
        # Spotlight Search Privacy helper tests (CoreServices _MDCopyExclusionList /
        # _MDSetExclusion wrapper for OpenCode agent trees: worktree and tmp).
        spotlight-privacy-exclude-tests =
          pkgs.runCommandLocal "spotlight-privacy-exclude-tests"
            {
              nativeBuildInputs = [
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              cp $src/spotlight-privacy-exclude.py $src/spotlight-privacy-exclude.test.py ./
              python3 -I ./spotlight-privacy-exclude.test.py
              touch $out
            '';
        # #453: opencode-tmp-guard.test.sh extracts the real guard script
        # from opencode-tmp-guard.nix and drives it against a fixture temp
        # tree -- the depth-4 scan used to miss worktree .git pointer files
        # and repos at depth >= 5 (the metadata dirhelper sweeps first),
        # node_modules .git dirs were walked, and a regular file at
        # $TMPDIR/opencode made every run a silent no-op.
        opencode-tmp-guard-tests =
          pkgs.runCommandLocal "opencode-tmp-guard-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              cp $src/opencode-tmp-guard.nix $src/opencode-tmp-guard.test.sh ./
              chmod u+w ./opencode-tmp-guard.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./opencode-tmp-guard.test.sh
              touch $out
            '';
        # #1828: context7-login must scope its success check to Context7's
        # own token file (md5 of the server URL), not any recent *token*
        # file under ~/.mcp-auth. The test extracts the real predicate
        # from the justfile and drives it against fixture auth dirs.
        context7-login-tests =
          pkgs.runCommandLocal "context7-login-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.findutils
                pkgs.gnugrep
                pkgs.gnused
              ];
              src = inputs.self;
            }
            ''
              cp $src/justfile $src/context7-login.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./context7-login.test.sh
              export HARNESS_CHECK=1
              bash ./context7-login.test.sh
              touch $out
            '';
        # #1432: exercise the real OpenChamber deploy activation body with a
        # missing-after-poll password, unchanged-password control, and real
        # password-rotation fixture. The missing path must fail before key
        # computation or any service/marker mutation.
        openchamber-deploy-tests =
          pkgs.runCommandLocal "openchamber-deploy-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gawk
                pkgs.gnugrep
                pkgs.python3
              ];
              src = inputs.self;
              # Evaluate the real module with a synthetic home. The fixture
              # drives only an inert browser recorder, never a real profile.
              programChromeConfig = pkgs.writeText "program-chrome-test-config.json" (
                builtins.toJSON (
                  (import ./program-chrome.nix {
                    config = {
                      system.primaryUser = "fixture";
                      users.users.fixture.home = "/Users/fixture";
                    };
                  }).launchd.user.agents.program-chrome.serviceConfig
                )
              );
            }
            ''
              cp $src/openchamber.nix $src/openchamber-deploy.test.sh ./
              # The shared launchd bootstrap and the configuration.nix wiring
              # that prefixes it onto skhd, JankyBorders and the APIM proxy.
              cp $src/launchd-wait-exec.sh $src/configuration.nix ./
              cp $src/program-chrome.test.py ./
              chmod u+w ./openchamber-deploy.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./openchamber-deploy.test.sh
              python3 ./program-chrome.test.py "$programChromeConfig"
              touch $out
            '';
        # #1393: drive the real deploy-service core with stubbed
        # systemctl/curl and pin the option-(c) deploy contract
        # (validate-first, atomic repoint, restart-on-change only,
        # health verification, rollback). The generated
        # openchamber-start wrapper is deliberately NOT asserted
        # here: naming its store path (or the openchamber package's)
        # in this derivation would pull the whole openchamber build
        # into every check run through string context, for two
        # greps. The wrapper's content is verified by building the
        # deploy packages (flake-packages-build), and the extraction
        # itself fails loudly at eval time if the fork module's
        # option surface drifts from the stub in mkPackages.
        deploy-services-tests =
          pkgs.runCommandLocal "deploy-services-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gnugrep
                # #2307 put a flock gate in the core (and drives
                # flock directly in scenario 18); the runtime
                # wrapper carries util-linux for it, but this
                # sandbox did not — every deploy died at the lock
                # step and the check failed on both architectures
                # (#2337). pkgs.flock is the cross-platform
                # discoteq flock (platforms.all): the same input
                # serves the Linux and Darwin checks.
                pkgs.flock
              ];
              src = inputs.self;
            }
            ''
              cp $src/pkgs/deploy-services/deploy-service.sh ./
              cp $src/deploy-services.test.sh ./
              chmod u+w ./deploy-services.test.sh
              bash ./deploy-services.test.sh ./deploy-service.sh
              touch $out
            '';
        # #2444: the exec-bit conformance guard. PRs authored through
        # routes that do not preserve file mode have repeatedly
        # dropped 100755 -> 100644 from tracked shell scripts as an
        # invisible side effect (#2338; PRs #2423/#2424/#2431 on eight
        # scripts). The flake source copy preserves the executable
        # bit, so running the manifest script against $src fails the
        # check when any listed script loses its bit.
        exec-bit-conformance =
          pkgs.runCommandLocal "exec-bit-conformance"
            {
              nativeBuildInputs = [ pkgs.bash ];
              src = inputs.self;
            }
            ''
              bash $src/tests/exec-bit-conformance.sh $src
              touch $out
            '';
        # #659: opencode-prune-report.test.sh extracts the real report
        # script from opencode-prune-report.nix and drives it against stub
        # pruners -- both invoked, clean.sh gets --dry-run and
        # --no-git-maintenance, nothing ever gets --apply or
        # --prune-unknown-scratch, and one pruner failing does not hide the
        # other's report. #1436: it also rebuilds the tools derivation's
        # store layout from the derivation's own cp/chmod lines and drives
        # the REAL store-copied clean.sh against a scratch HOME, so an
        # incomplete derivation (a missing git-discover-repos cost the
        # scheduled report a fatal 127 before the scratch section) fails
        # here instead of on the Mac.
        opencode-prune-report-tests =
          pkgs.runCommandLocal "opencode-prune-report-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.bc
                pkgs.git
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              cp $src/opencode-prune-report.nix $src/opencode-prune-report.test.sh ./
              cp $src/clean.sh $src/opencode-db-backup-prune.sh $src/git-discover-repos $src/git-maintain-repos $src/var-folders-clean.sh $src/casks.nix $src/masApps.nix ./
              mkdir -p lib
              cp $src/lib/common.sh lib/
              cp $src/lib/git-trusted-roots.sh lib/
              chmod u+w ./opencode-prune-report.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./opencode-prune-report.test.sh
              touch $out
            '';
        # #2143 (follow-up to #2060): opencode-notifier-deploy.test.sh
        # pins the notifier deployment PR #2168 landed -- the repo copy
        # of opencode-notifier.json names sounds by bare file name (no
        # /Users/drewry.pope acceptance grep), every named sound exists
        # in sounds/, homeUser.nix deploys both the config and the
        # sounds dir and completes the deployed paths from
        # config.home.homeDirectory, and a simulated generation
        # resolves every sound under the target home.
        opencode-notifier-deploy-tests =
          pkgs.runCommandLocal "opencode-notifier-deploy-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gawk
                pkgs.gnugrep
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              cp $src/opencode-notifier.json $src/homeUser.nix $src/opencode-notifier-deploy.test.sh ./
              cp -r $src/sounds ./sounds
              chmod u+w ./opencode-notifier-deploy.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./opencode-notifier-deploy.test.sh
              touch $out
            '';
        # #945: install-vscode-patch-agent.test.sh drives the real
        # installer with a scratch HOME and a stub launchctl -- a missing
        # LaunchAgents dir, a failing launchctl load, and a blocked dir
        # all used to print "Installed and loaded" and exit 0, so the
        # patch agent could silently never be installed.
        install-vscode-patch-agent-tests =
          pkgs.runCommandLocal "install-vscode-patch-agent-tests"
            {
              nativeBuildInputs = [ pkgs.bash ];
              src = inputs.self;
            }
            ''
              cp $src/install-vscode-patch-agent.sh $src/install-vscode-patch-agent.test.sh ./
              chmod u+w ./install-vscode-patch-agent.sh ./install-vscode-patch-agent.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./install-vscode-patch-agent.test.sh
              touch $out
            '';
        # #969: patch-vscode-insiders.test.sh drives the real
        # patch-vscode-insiders.sh against a fixture app tree via the
        # VSCODE_INSIDERS_APP_DIR seam -- the #925 write-only-when-changed
        # rule and the #925/#938 missing-target / missing-JS exit-1
        # contracts were verified only by hand (with the /Applications
        # prefix retargeted in scratch copies), so they could regress
        # silently.
        patch-vscode-insiders-tests =
          pkgs.runCommandLocal "patch-vscode-insiders-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              cp $src/patch-vscode-insiders.sh $src/patch-vscode-insiders.test.sh ./
              mkdir -p lib
              cp $src/lib/test-harness.sh lib/
              chmod u+w ./patch-vscode-insiders.sh ./patch-vscode-insiders.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./patch-vscode-insiders.test.sh
              touch $out
            '';
        # #965: mcp-clients.test.py -- the regression suite for
        # mcp-clients.py, the every-switch enforcement point that keeps
        # Claude/Codex/Zed MCP config mcpx-only -- was run by nothing:
        # no flake check, workflow, or justfile recipe referenced it,
        # unlike every neighbouring suite. Run the real suite here so
        # `nix flake check` fails when an enforcement spelling/parsing
        # fix (#905/#906/#929/#944/#950/#956/#990) regresses.
        mcp-clients-tests =
          pkgs.runCommandLocal "mcp-clients-tests"
            {
              nativeBuildInputs = [ pkgs.python3 ];
              src = inputs.self;
            }
            ''
              cp $src/mcp-clients.py $src/mcp-clients.test.py ./
              chmod u+w ./mcp-clients.py ./mcp-clients.test.py
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              python3 ./mcp-clients.test.py
              touch $out
            '';
        # #1648: pkgs/service-events/monitor.test.py — the direct-import
        # probes for monitor.py's launchctl/ps parsers (the #1613
        # Unicode-digit pid regression and the #1643 rotate symlink
        # guard) — was run by nothing: the service-events package build
        # copies only event.py and monitor.py and stubs launchd_jobs
        # out of its own tick scenarios, and no check or workflow named
        # the test file, so those regressions could recur with every
        # automated check green. The test inserts its own directory
        # into sys.path and imports monitor (which imports event), so
        # copy the three files in their package layout.
        service-events-tests =
          pkgs.runCommandLocal "service-events-tests"
            {
              nativeBuildInputs = [ pkgs.python3 ];
            }
            ''
              mkdir -p pkgs/service-events
              cp ${./pkgs/service-events/event.py} pkgs/service-events/event.py
              cp ${./pkgs/service-events/monitor.py} pkgs/service-events/monitor.py
              cp ${./pkgs/service-events/monitor.test.py} pkgs/service-events/monitor.test.py
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              python3 pkgs/service-events/monitor.test.py
              touch $out
            '';
        # #1449: exercise the actual home-manager activation wrapper and
        # mcp-clients.py with a scratch HOME and a service-event stub. A
        # partial enforcement must be durably reported without blocking the
        # rest of activation; failure to record it must still fail activation.
        mcp-clients-activation-tests =
          pkgs.runCommandLocal "mcp-clients-activation-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gnused
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              cp $src/mcp-clients-activation.sh $src/mcp-clients-activation.test.sh $src/mcp-clients.py ./
              chmod u+w ./mcp-clients-activation.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./mcp-clients-activation.test.sh
              touch $out
            '';
        # Probes for browser-remote-debug.py (Chromium-family Local State
        # devtools.remote_debugging.user-enabled = true): CLI contract,
        # key/mode preservation, running-browser SingletonSocket/SingletonLock
        # skip, stale crashed-lock recovery, symlink preservation, and
        # per-browser failure isolation without leaking Local State content.
        browser-remote-debug-tests =
          pkgs.runCommandLocal "browser-remote-debug-tests"
            {
              nativeBuildInputs = [ pkgs.python3 ];
              src = inputs.self;
            }
            ''
              cp $src/browser-remote-debug.py $src/browser-remote-debug.test.py ./
              chmod u+w ./browser-remote-debug.py ./browser-remote-debug.test.py
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              python3 ./browser-remote-debug.test.py
              touch $out
            '';
        # Guard for the Chromium-family CDP launcher port claims
        # (#1878): runs the real make_cdp_app generation out of
        # systemPackages.nix and asserts Chrome/Edge launchers carry
        # the non-default --user-data-dir their advertised fixed ports
        # require, Helium's do not, and mcpx.config.nix + docs/mcp.md
        # agree on which launch path serves helium-live's 19222.
        chromium-family-cdp-tests =
          pkgs.runCommandLocal "chromium-family-cdp-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gnused
              ];
              src = inputs.self;
            }
            ''
              cp $src/systemPackages.nix $src/mcpx.config.nix $src/chromium-family-cdp.test.sh ./
              mkdir -p docs
              cp $src/docs/mcp.md docs/
              chmod u+w ./chromium-family-cdp.test.sh
              bash ./chromium-family-cdp.test.sh
              touch $out
            '';
        # Guard for "no confirmations from mcpx" (Drewry, 2026-12-04):
        # renders mcpx.config.nix exactly as homeUser.nix and
        # configuration.nix do and fails if the daemon-wide policy.write
        # or elicit.confirmDestructive could ask, or if any server's
        # mcpx.writePolicy is not allow. The per-server value is what a
        # switch applies without restarting the daemon (policy.write is
        # read only at startup). Also fails if the github/datadog tool
        # removals shrink, so allowing writes never re-exposes them.
        mcpx-config-write-policy =
          pkgs.runCommandLocal "mcpx-config-write-policy-check"
            {
              configFile = pkgs.writeText "mcpx-config.json" (
                builtins.toJSON (import ./mcpx.config.nix { inherit (pkgs) lib; })
              );
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              fail() { echo "mcpx-config-write-policy: $*" >&2; jq . "$configFile" >&2; exit 1; }
              servers=$(jq '.mcpServers | length' "$configFile")
              # Positive control: an empty server list would pass every
              # "all servers" assertion below vacuously.
              [ "$servers" -ge 20 ] || fail "only $servers servers rendered; expected the full list"
              jq -e '.policy.write == "allow"' "$configFile" > /dev/null \
                || fail "policy.write is $(jq -c '.policy.write' "$configFile"), want \"allow\""
              jq -e '.elicit.confirmDestructive == false' "$configFile" > /dev/null \
                || fail "elicit.confirmDestructive is $(jq -c '.elicit.confirmDestructive' "$configFile"), want false"
              asking=$(jq -r '.mcpServers | to_entries[] | select(.value.mcpx.writePolicy != "allow") | .key' "$configFile")
              [ -z "$asking" ] || fail "servers without mcpx.writePolicy = \"allow\": $(echo $asking)"
              for tool in create_repository fork_repository delete_repository push_files create_or_update_file delete_file merge_pull_request; do
                jq -e --arg t "$tool" '.mcpServers.github.mcpx.excludeTools | index($t)' "$configFile" > /dev/null \
                  || fail "github.excludeTools lost $tool"
              done
              for tool in 'delete_*' execute_code execute_datadog_workflow update_datadog_monitor upsert_datadog_dashboard update_datadog_workflow publish_datadog_workflow unpublish_datadog_workflow cancel_datadog_workflow_instance; do
                jq -e --arg t "$tool" '.mcpServers.datadog.mcpx.excludeTools | index($t)' "$configFile" > /dev/null \
                  || fail "datadog.excludeTools lost $tool"
              done
              echo "mcpx-config-write-policy: $servers servers, all writePolicy allow; policy.write allow; exclusions intact"
              touch $out
            '';
        # Exercise the home-manager activation wrapper around
        # browser-remote-debug.py: partial failures are recorded in
        # service-events without blocking activation; unrecorded failures
        # fail activation loudly.
        browser-remote-debug-activation-tests =
          pkgs.runCommandLocal "browser-remote-debug-activation-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gnused
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              cp $src/browser-remote-debug-activation.sh $src/browser-remote-debug-activation.test.sh $src/browser-remote-debug.py ./
              chmod u+w ./browser-remote-debug-activation.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./browser-remote-debug-activation.test.sh
              touch $out
            '';
        # #1454: activation must durably record failures from the root and
        # primary-user helper runs without hiding helper output or blocking
        # later activation entries when the event write succeeds.
        system-activation-helper-tests =
          pkgs.runCommandLocal "system-activation-helper-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gnugrep
              ];
              src = inputs.self;
            }
            ''
              cp $src/system-activation-helper.sh $src/system-activation-helper.test.sh $src/configuration.nix ./
              chmod u+w ./system-activation-helper.test.sh
              bash ./system-activation-helper.test.sh
              touch $out
            '';
        # #1791: brew-adopt-unmanaged.test.sh drives the real
        # brew-adopt-unmanaged.sh against stub stat/chown/sudo/brew/
        # PlistBuddy — the root-owned-Chrome chown+adopt path, the
        # adopt→force fallback, and the OneDrive self-updated-past-the-
        # vendored-pin guard are what stand between Drew and the
        # every-activation brew bundle failure coming back, so they
        # cannot regress silently.
        brew-adopt-unmanaged-tests =
          pkgs.runCommandLocal "brew-adopt-unmanaged-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gnused
              ];
              src = inputs.self;
            }
            ''
              cp $src/brew-adopt-unmanaged.sh $src/brew-adopt-unmanaged.test.sh ./
              chmod u+w ./brew-adopt-unmanaged.test.sh
              bash ./brew-adopt-unmanaged.test.sh
              touch $out
            '';
        # #907: opencode-share.test.sh drives the real opencode-share.sh
        # in --dry-run mode through [good, missing, good], all-good, and
        # all-fail target lists — the post-increment error counter used
        # to abort the run at the first failing target under `set -e`,
        # so multi-target runs cannot silently skip later targets again.
        opencode-share-tests =
          pkgs.runCommandLocal "opencode-share-tests"
            {
              nativeBuildInputs = [ pkgs.bash ];
              src = inputs.self;
            }
            ''
              mkdir -p pkgs/opencode-share lib
              cp $src/pkgs/opencode-share/opencode-share.sh $src/pkgs/opencode-share/opencode-share.test.sh pkgs/opencode-share/
              cp $src/lib/test-harness.sh lib/
              chmod u+w pkgs/opencode-share/opencode-share.sh pkgs/opencode-share/opencode-share.test.sh
              cd pkgs/opencode-share
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./opencode-share.test.sh
              touch $out
            '';
        # #927/#926: brew-repair.test.sh drives the real brew-repair.sh
        # against a call-logging stub brew — '-s --dry-run' / '-s -n' used
        # to swallow the option as the skip value and run real reinstalls,
        # and a failed/unparseable `brew info` scan used to exit 0 as
        # "All cask apps are healthy!", so the parse errors, the scan
        # failures, and the valid-value/healthy controls cannot regress
        # silently.
        brew-repair-tests =
          pkgs.runCommandLocal "brew-repair-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.python3
              ];
              src = inputs.self;
            }
            ''
              mkdir -p pkgs/brew-repair lib
              cp $src/pkgs/brew-repair/brew-repair.sh $src/pkgs/brew-repair/brew-repair.test.sh pkgs/brew-repair/
              cp $src/lib/test-harness.sh lib/
              chmod u+w pkgs/brew-repair/brew-repair.sh pkgs/brew-repair/brew-repair.test.sh
              cd pkgs/brew-repair
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./brew-repair.test.sh
              touch $out
            '';
        # #1287: code-install-extensions.test.sh drives the real
        # code-install-extensions.sh with a stub `code` — a failed
        # install used to exit 0 unless it was the script's last line,
        # so the all-succeed, middle-failure, last-line-failure, and
        # two-failure shapes (exit status, failure summary naming and
        # counting the failures, and every extension still attempted
        # in order) cannot regress silently.
        code-install-extensions-tests =
          pkgs.runCommandLocal "code-install-extensions-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gnused
                pkgs.gawk
              ];
            }
            ''
              cp ${./code-install-extensions.sh} code-install-extensions.sh
              cp ${./code-install-extensions.test.sh} code-install-extensions.test.sh
              mkdir -p lib
              cp ${./lib/test-harness.sh} lib/test-harness.sh
              cp ${./config.toml} config.toml
              cp ${./vsc-extensions.txt} vsc-extensions.txt
              chmod u+w code-install-extensions.sh code-install-extensions.test.sh config.toml vsc-extensions.txt
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export HARNESS_CHECK=1
              bash ./code-install-extensions.test.sh
              touch $out
            '';
        # #1435: pm-dispatch-launch.test.sh drives the real launch
        # script extracted from agents.yml with a stub curl and the
        # real jq -- payload construction, the four GITHUB_OUTPUT keys
        # the Summarize step consumes, and the prompt-fetch / OIDC /
        # non-2xx failure messages and exit codes cannot regress or
        # drift between the three dispatch tasks (there is now one
        # implementation, but its contract is pinned here).
        pm-dispatch-launch-tests =
          pkgs.runCommandLocal "pm-dispatch-launch-tests"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.jq
              ];
              src = inputs.self;
            }
            ''
              cp $src/.github/scripts/pm-dispatch-launch.sh $src/.github/scripts/pm-dispatch-launch.test.sh ./
              chmod u+w ./pm-dispatch-launch.sh ./pm-dispatch-launch.test.sh
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              bash ./pm-dispatch-launch.test.sh
              touch $out
            '';
        # skill-tests (the archive/skills/*/SKILL.test.ts suites, #478)
        # retired 2026-11-07: the vendored skills moved to dezren39/cairn
        # (.agents/skills-examples/) per developing-today/code#5982, and
        # their suites moved with them.
      }
      // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
        # Protocol/artifact oracles, not text snapshots: the built servers
        # must initialize, Kubernetes must expose reads but no writes, and
        # its Secret denial must stop a request reaching a fake local API.
        # No Azure credentials, real kubeconfig or cloud API is used.
        agent-tooling =
          let
            packages = mkPackages pkgs;
          in
          pkgs.runCommandLocal "agent-tooling-smoke" { nativeBuildInputs = [ pkgs.python3 ]; } ''
            export HOME="$TMPDIR/home"
            mkdir -p "$HOME"
            python3 -I ${./scripts/agent-tooling-smoke.py} \
              --record ${packages.record} \
              --azure ${packages.azure-mcp} \
              --kubernetes ${packages.kubernetes-mcp-server}
            touch "$out"
          '';
        # #1768: build the Lisp dependencies and run upstream's --help install check.
        mac-app-util =
          assert pkgs.lib.assertMsg (pkgs.lib.versionAtLeast
            inputs.mac-app-util.inputs.nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system}.sbcl.version
            "2.6.6"
          ) "mac-app-util requires SBCL >= 2.6.6 on newer macOS";
          inputs.mac-app-util.packages.${pkgs.stdenv.hostPlatform.system}.default;
        mcpx = (mkPackages pkgs).mcpx;
        # The daemon and every client must name the SAME config path: mcpx
        # keys its socket on the path as given, so a symlink or a byte-equal
        # copy elsewhere is another daemon (2026-11-22). Two oracles: the
        # real mcpx binary (a daemon on <path> answers `--config <path>`, and
        # not `--config <link to path>` — the positive control that the
        # identity rule this guards still holds), and this host's evaluated
        # agent wrapper, launchd MCPX_CONFIG and mcp-clients.py --config.
        mcpx-client-config-path =
          let
            darwin = inputs.self.darwinConfigurations.MGM9JJ4V3R.config;
            mcpxBin = "${(mkPackages pkgs).mcpx}/bin/mcpx";
            extra = pkgs.writeText "extra-activation" darwin.system.activationScripts.extraActivation.text;
          in
          pkgs.runCommandLocal "mcpx-client-config-path"
            {
              nativeBuildInputs = [
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gnused
                pkgs.python3
              ];
              envPath = darwin.launchd.user.envVariables.MCPX_CONFIG;
              agentArgs = builtins.toJSON darwin.launchd.user.agents.mcpx.serviceConfig.ProgramArguments;
              clients = ./mcp-clients.py;
            }
            ''
              set -euo pipefail
              want=/Users/drewry.pope/.config/mcpx/config.json
              [ "$envPath" = "$want" ] || { echo "MCPX_CONFIG=$envPath, want $want"; exit 1; }
              [ "$agentArgs" = '["/usr/local/libexec/mcpx-user/mcpx"]' ] || { echo "agent runs $agentArgs"; exit 1; }
              wrapper=$(sed -n '/# mcpx-user-agent-install-begin/,/# mcpx-user-agent-install-end/p' ${extra} \
                | grep -o '/nix/store/[^ ]*-mcpx' | head -n 1)
              [ -n "$wrapper" ] || { echo "user agent install block not found"; exit 1; }
              grep -Fqx "cfg='$want'" "$wrapper" || { echo "wrapper does not run on $want"; cat "$wrapper"; exit 1; }
              client=$(HOME=/Users/drewry.pope python3 -I -c 'import importlib.util,sys
              s=importlib.util.spec_from_file_location("c",sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m)
              a=m.ARGS; print(a[a.index("--config")+1])' "$clients")
              [ "$client" = "$want" ] || { echo "mcp-clients --config $client, want $want"; exit 1; }

              # The binary's rule. A short state dir: macOS caps socket paths.
              export HOME=$TMPDIR/h MCPX_STATE_DIR=$(mktemp -d /tmp/mcpxg.XXXX)
              mkdir -p $HOME
              echo '{"daemon":{"autostart":false},"mcpServers":{}}' > $HOME/c.json
              ln -s $HOME/c.json $HOME/link.json
              cd $HOME
              ${mcpxBin} --config $HOME/c.json daemon >daemon.log 2>&1 &
              pid=$!
              trap 'kill $pid 2>/dev/null || true; rm -rf "$MCPX_STATE_DIR"' EXIT
              for _ in $(seq 1 100); do ${mcpxBin} --config $HOME/c.json health >/dev/null 2>&1 && break; sleep 0.1; done
              ${mcpxBin} --config $HOME/c.json ls >/dev/null || { cat daemon.log; echo "same path did not reach the daemon"; exit 1; }
              if ${mcpxBin} --config $HOME/link.json ls >/dev/null 2>&1; then
                echo "control: a symlinked path reached the daemon; mcpx's identity rule changed, revisit mcpx-agent.nix"
                exit 1
              fi
              touch $out
            '';
        # developing-today/code PR 11453: the mcpx darwin module's agent
        # restart must survive an activation that failed before
        # postActivation (2026-11-17: the daemon stayed on a config three
        # switches stale). Runs the module's real install/restart blocks
        # from this host's evaluated activation scripts against stubs.
        # Only coverage of that module behaviour: developing-today/code
        # has no darwin evaluation of its own.
        mcpx-agent-restart =
          let
            # The separate mcpx check runs the complete Go suite. This
            # activation-text check needs the runtime package path, but
            # rebuilding its 30-minute Go suite alongside OpenChamber can
            # hit the Go timeout on a loaded Darwin runner. Keep the same
            # package output and skip only that duplicate check here.
            mcpx-runtime = inputs.openchamber.inputs.opencode.packages.aarch64-darwin.mcpx.override {
              doCheck = false;
            };
            host = inputs.self.darwinConfigurations.MGM9JJ4V3R.extendModules {
              modules = [ { services.mcpx.package = pkgs.lib.mkForce mcpx-runtime; } ];
            };
            activation = host.config.system.activationScripts;
            # Discard the texts' string context before writing them:
            # with the context kept, the writeText derivations drag
            # every store path the whole host's activation scripts
            # reference into this check's build graph — including a
            # second, checked mcpx build (run 46289248644: its Go
            # suite hit the 30m timeout) and openchamber-serve. The
            # doCheck override above cannot stop that build, because
            # it enters through other references in the same texts,
            # not through services.mcpx.package. (#2362)
            #
            # One carve-out: the test executes the module's install
            # block, which copies from the module's writeShellScript
            # "mcpx" agent wrapper — not from the runtime package.
            # With all context discarded, that wrapper is in nobody's
            # closure, and the test fails on a clean store with
            # "agent wrapper store path not found in the install
            # block" (run 46315904481, #2312). So recover the
            # wrapper's derivation from the extra text's context and
            # re-attach only it: the wrapper is a shell script over
            # the already-realised runtime, so realising it drags
            # nothing else back in.
            extraText = activation.extraActivation.text;
            wrapperContext = pkgs.lib.filterAttrs (path: _: pkgs.lib.hasSuffix "-mcpx.drv" path) (
              builtins.getContext extraText
            );
            extra = pkgs.writeText "extra-activation" (
              builtins.appendContext (builtins.unsafeDiscardStringContext extraText) wrapperContext
            );
            post = pkgs.writeText "post-activation" (
              builtins.unsafeDiscardStringContext activation.postActivation.text
            );
          in
          pkgs.runCommandLocal "mcpx-agent-restart-test"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.diffutils
                pkgs.gnugrep
                pkgs.gnused
              ];
            }
            ''
              # Keep the runtime realised: the agent wrapper the
              # install block copies from is built against it (the
              # wrapper itself is realised through the extra text's
              # re-attached context above).
              test -d ${mcpx-runtime}
              bash ${./mcpx-agent-restart.test.sh} ${extra} ${post}
              touch $out
            '';
        sidepulse = (mkPackages pkgs).sidepulse;
        sidepulse-wrapper =
          let
            selfPkgs = mkPackages pkgs;
          in
          pkgs.runCommandLocal "sidepulse-wrapper-check"
            {
              nativeBuildInputs = [
                pkgs.coreutils
                pkgs.diffutils
                pkgs.gnugrep
              ];
            }
            ''
              export HOME="$TMPDIR/home"

              ${selfPkgs.sidepulse}/bin/sidepulse --setup opencode --dry-run --no-status-bar > opencode.log
              grep -F 'opencode: would update' opencode.log

              ${selfPkgs.sidepulse}/bin/sidepulse setup opencode --dry-run --no-status-bar > opencode-command.log
              grep -F 'opencode: would update' opencode-command.log

              ${selfPkgs.sidepulse-unwrapped}/bin/sidepulse agent-monitor install opencode
              cp "$HOME/.config/opencode/plugins/sidepulse.js" first-opencode.js
              ${selfPkgs.sidepulse-unwrapped}/bin/sidepulse agent-monitor install opencode
              cmp first-opencode.js "$HOME/.config/opencode/plugins/sidepulse.js"
              # The OpenCode v2 loader rejects v1's bare exported function.
              grep -F 'export default {' first-opencode.js

              touch "$out"
            '';
      }
      // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        # #343: the mcpx modules, evaluated end to end on Linux. Full
        # module-system evaluation is the equivalence proof available
        # here: the NixOS unit must carry the launchd agent's
        # semantics (start at login, keep running, 20 s stop window,
        # $HOME working directory, explicit --config) and the
        # rendered config.json must carry settings verbatim plus
        # servers as mcpServers — for both the NixOS and the
        # home-manager module. A module edit that breaks evaluation
        # or drops a field fails here instead of at switch time.
        mcpx-nixos-module =
          let
            eval = inputs.nixpkgs.lib.nixosSystem {
              system = pkgs.stdenv.hostPlatform.system;
              modules = [
                inputs.self.nixosModules.mcpx
                {
                  services.mcpx = {
                    enable = true;
                    settings.daemon.autostart = false;
                    # #1244: a settings-written mcpServers must survive
                    # (merged per-server; servers wins for `example`).
                    settings.mcpServers.from-settings = {
                      command = "/bin/settings-only";
                    };
                    settings.mcpServers.example = {
                      command = "/bin/should-lose";
                      args = [ "settings" ];
                    };
                    servers.example = {
                      command = "/bin/true";
                      args = [ "mcp" ];
                    };
                    environment.MCPX_TEST_MARKER = "present";
                    environmentFile = "/home/mcpx-test/mcpx.env";
                  };
                  # The minimum a nixosSystem evaluation asks for.
                  boot.loader.grub.enable = false;
                  fileSystems."/" = {
                    device = "/dev/null";
                    fsType = "ext4";
                  };
                  system.stateVersion = "25.11";
                }
              ];
            };
            unit = eval.config.systemd.user.services.mcpx;
          in
          pkgs.runCommandLocal "mcpx-nixos-module-check"
            {
              execStart = unit.serviceConfig.ExecStart;
              restart = unit.serviceConfig.Restart;
              timeoutStopSec = toString unit.serviceConfig.TimeoutStopSec;
              workingDirectory = unit.serviceConfig.WorkingDirectory;
              marker = unit.environment.MCPX_TEST_MARKER;
              wantedBy = pkgs.lib.concatStringsSep " " unit.wantedBy;
              environmentFile = unit.serviceConfig.EnvironmentFile;
              mcpxConfig = eval.config.environment.sessionVariables.MCPX_CONFIG;
              configFile = eval.config.services.mcpx.configFile;
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              case "$execStart" in
              *"/bin/mcpx daemon --config "*) ;;
              *)
                echo "ExecStart lost the daemon --config form: $execStart" >&2
                exit 1
                ;;
              esac
              [ "$restart" = "always" ] || { echo "Restart=$restart, want always" >&2; exit 1; }
              [ "$timeoutStopSec" = "20" ] || { echo "TimeoutStopSec=$timeoutStopSec, want 20" >&2; exit 1; }
              [ "$workingDirectory" = "%h" ] || { echo "WorkingDirectory=$workingDirectory, want %h" >&2; exit 1; }
              [ "$wantedBy" = "default.target" ] || { echo "wantedBy=$wantedBy, want default.target" >&2; exit 1; }
              [ "$marker" = "present" ] || { echo "environment did not reach the unit" >&2; exit 1; }
              [ "$environmentFile" = "/home/mcpx-test/mcpx.env" ] || { echo "EnvironmentFile=$environmentFile, want the runtime file path" >&2; exit 1; }
              [ "$mcpxConfig" = "$configFile" ] || { echo "MCPX_CONFIG=$mcpxConfig does not name the rendered config $configFile" >&2; exit 1; }
              jq -e '.daemon.autostart == false and .mcpServers.example.command == "/bin/true" and .mcpServers.example.args == ["mcp"] and .mcpServers."from-settings".command == "/bin/settings-only"' "$configFile" > /dev/null \
                || { echo "rendered config.json mismatch:" >&2; cat "$configFile" >&2; exit 1; }
              touch $out
            '';
        # #1244: settings.mcpServers with servers unset must not be
        # erased by the empty servers default.
        mcpx-nixos-settings-mcpservers =
          let
            eval = inputs.nixpkgs.lib.nixosSystem {
              system = pkgs.stdenv.hostPlatform.system;
              modules = [
                inputs.self.nixosModules.mcpx
                {
                  services.mcpx = {
                    enable = true;
                    settings.mcpServers.only = {
                      command = "/bin/only-from-settings";
                      args = [ "mcp" ];
                    };
                  };
                  boot.loader.grub.enable = false;
                  fileSystems."/" = {
                    device = "/dev/null";
                    fsType = "ext4";
                  };
                  system.stateVersion = "25.11";
                }
              ];
            };
          in
          pkgs.runCommandLocal "mcpx-nixos-settings-mcpservers-check"
            {
              configFile = eval.config.services.mcpx.configFile;
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              jq -e '.mcpServers.only.command == "/bin/only-from-settings" and .mcpServers.only.args == ["mcp"] and (.mcpServers | length) == 1' "$configFile" > /dev/null \
                || { echo "settings.mcpServers was not preserved:" >&2; cat "$configFile" >&2; exit 1; }
              touch $out
            '';
        mcpx-home-manager-module =
          let
            eval = inputs.home-manager.lib.homeManagerConfiguration {
              inherit pkgs;
              modules = [
                inputs.self.homeManagerModules.mcpx
                {
                  services.mcpx = {
                    enable = true;
                    settings.daemon.autostart = false;
                    servers.example = {
                      command = "/bin/true";
                      args = [ "mcp" ];
                    };
                    environment.MCPX_TEST_MARKER = "present";
                    environmentFile = "/home/mcpx-test/mcpx.env";
                  };
                  home = {
                    username = "mcpx-test";
                    homeDirectory = "/home/mcpx-test";
                    stateVersion = "25.11";
                  };
                }
              ];
            };
            service = eval.config.systemd.user.services.mcpx.Service;
          in
          pkgs.runCommandLocal "mcpx-home-manager-module-check"
            {
              execStart = service.ExecStart;
              restart = service.Restart;
              timeoutStopSec = toString service.TimeoutStopSec;
              wantedBy = pkgs.lib.concatStringsSep " " eval.config.systemd.user.services.mcpx.Install.WantedBy;
              marker =
                if builtins.elem "MCPX_TEST_MARKER=present" service.Environment then "present" else "missing";
              environmentFile = service.EnvironmentFile;
              mcpxConfig = eval.config.home.sessionVariables.MCPX_CONFIG;
              xdgSource = eval.config.xdg.configFile."mcpx/config.json".source;
              configFile = eval.config.services.mcpx.configFile;
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              case "$execStart" in
              *"/bin/mcpx daemon --config "*) ;;
              *)
                echo "ExecStart lost the daemon --config form: $execStart" >&2
                exit 1
                ;;
              esac
              [ "$restart" = "always" ] || { echo "Restart=$restart, want always" >&2; exit 1; }
              [ "$timeoutStopSec" = "20" ] || { echo "TimeoutStopSec=$timeoutStopSec, want 20" >&2; exit 1; }
              [ "$wantedBy" = "default.target" ] || { echo "WantedBy=$wantedBy, want default.target" >&2; exit 1; }
              [ "$marker" = "present" ] || { echo "environment did not reach the unit" >&2; exit 1; }
              [ "$environmentFile" = "/home/mcpx-test/mcpx.env" ] || { echo "EnvironmentFile=$environmentFile, want the runtime file path" >&2; exit 1; }
              [ "$mcpxConfig" = "$configFile" ] || { echo "MCPX_CONFIG=$mcpxConfig does not name the rendered config $configFile" >&2; exit 1; }
              [ "$xdgSource" = "$configFile" ] || { echo "xdg config source=$xdgSource is not the rendered config $configFile" >&2; exit 1; }
              jq -e '.daemon.autostart == false and .mcpServers.example.command == "/bin/true" and .mcpServers.example.args == ["mcp"]' "$configFile" > /dev/null \
                || { echo "rendered config.json mismatch:" >&2; cat "$configFile" >&2; exit 1; }
              touch $out
            '';
        # darwin-nix#1776: the meta-quota-export home-manager module must
        # render the service + timer faithful to the live hand-installed
        # units on amd (oneshot, TimeoutStartSec=120, same ExecStart;
        # OnCalendar=*:0/15, RandomizedDelaySec=20, Persistent=true).
        meta-quota-export-home-manager-module =
          if !pkgs.stdenv.hostPlatform.isLinux then
            pkgs.runCommandLocal "meta-quota-export-home-manager-module-check" { } "touch $out"
          else
            let
              eval = inputs.home-manager.lib.homeManagerConfiguration {
                inherit pkgs;
                modules = [
                  inputs.self.homeManagerModules.meta-quota-export
                  {
                    services.meta-quota-export.enable = true;
                    home = {
                      username = "fleet-test";
                      homeDirectory = "/home/fleet-test";
                      stateVersion = "25.11";
                    };
                  }
                ];
              };
              svc = eval.config.systemd.user.services.meta-quota-export.Service;
              tim = eval.config.systemd.user.timers.meta-quota-export;
            in
            pkgs.runCommandLocal "meta-quota-export-home-manager-module-check"
              {
                svcExec = svc.ExecStart;
                svcType = svc.Type;
                svcTimeout = toString svc.TimeoutStartSec;
                onCalendar = tim.Timer.OnCalendar;
                randDelay = toString tim.Timer.RandomizedDelaySec;
                persistent = if tim.Timer.Persistent then "true" else "false";
                timerUnit = tim.Timer.Unit;
                wantedBy = pkgs.lib.concatStringsSep " " tim.Install.WantedBy;
              }
              ''
                [ "$svcExec" = "/run/current-system/sw/bin/node %h/atlas/meta-quota-export/meta-quota-export.mjs --cdp-port 19222 --out-dir %h/atlas/meta-quota-export" ] || { echo "ExecStart wrong: $svcExec" >&2; exit 1; }
                [ "$svcType" = "oneshot" ] || { echo "Type wrong: $svcType" >&2; exit 1; }
                [ "$svcTimeout" = "120" ] || { echo "TimeoutStartSec wrong: $svcTimeout" >&2; exit 1; }
                [ "$onCalendar" = "*:0/15" ] || { echo "OnCalendar wrong: $onCalendar" >&2; exit 1; }
                [ "$randDelay" = "20" ] || { echo "RandomizedDelaySec wrong: $randDelay" >&2; exit 1; }
                [ "$persistent" = "true" ] || { echo "Persistent wrong: $persistent" >&2; exit 1; }
                [ "$timerUnit" = "meta-quota-export.service" ] || { echo "Timer Unit wrong: $timerUnit" >&2; exit 1; }
                [ "$wantedBy" = "timers.target" ] || { echo "WantedBy wrong: $wantedBy" >&2; exit 1; }
                touch $out
              '';
        # darwin-nix#1777: the rustdesk-units home-manager module must
        # render both units faithful to the live hand-installed units on
        # amd and install the vendored picker script at the live path.
        rustdesk-units-home-manager-module =
          if !pkgs.stdenv.hostPlatform.isLinux then
            pkgs.runCommandLocal "rustdesk-units-home-manager-module-check" { } "touch $out"
          else
            let
              eval = inputs.home-manager.lib.homeManagerConfiguration {
                inherit pkgs;
                modules = [
                  inputs.self.homeManagerModules.rustdesk-units
                  {
                    services.rustdesk-units.enable = true;
                    home = {
                      username = "fleet-test";
                      homeDirectory = "/home/fleet-test";
                      stateVersion = "25.11";
                    };
                  }
                ];
              };
              rd = eval.config.systemd.user.services.rustdesk.Service;
              pk = eval.config.systemd.user.services.rd-picker-autogrant.Service;
              picker = eval.config.home.file.".local/bin/rd-picker-autogrant.py";
            in
            pkgs.runCommandLocal "rustdesk-units-home-manager-module-check"
              {
                rdExec = rd.ExecStart;
                rdType = rd.Type;
                rdRestart = rd.Restart;
                rdRestartSec = toString rd.RestartSec;
                rdEnv = pkgs.lib.concatStringsSep " " rd.Environment;
                pkExec = pk.ExecStart;
                pkRestart = pk.Restart;
                pkRestartSec = toString pk.RestartSec;
                pickerSource = picker.source;
                pickerExec = if picker.executable then "true" else "false";
                wantedBy = pkgs.lib.concatStringsSep " " eval.config.systemd.user.services.rustdesk.Install.WantedBy;
              }
              ''
                [ "$rdExec" = "/etc/profiles/per-user/user/bin/rustdesk --service" ] || { echo "rustdesk ExecStart wrong: $rdExec" >&2; exit 1; }
                [ "$rdType" = "simple" ] || { echo "rustdesk Type wrong: $rdType" >&2; exit 1; }
                [ "$rdRestart" = "on-failure" ] || { echo "rustdesk Restart wrong: $rdRestart" >&2; exit 1; }
                [ "$rdRestartSec" = "5" ] || { echo "rustdesk RestartSec wrong: $rdRestartSec" >&2; exit 1; }
                case "$rdEnv" in *"XDG_RUNTIME_DIR=/run/user/1337"*"WAYLAND_DISPLAY=wayland-1"*"DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1337/bus"*) ;; *) echo "rustdesk Environment wrong: $rdEnv" >&2; exit 1 ;; esac
                [ "$pkExec" = "/usr/bin/env python3 %h/.local/bin/rd-picker-autogrant.py" ] || { echo "picker ExecStart wrong: $pkExec" >&2; exit 1; }
                [ "$pkRestart" = "always" ] || { echo "picker Restart wrong: $pkRestart" >&2; exit 1; }
                [ "$pkRestartSec" = "3" ] || { echo "picker RestartSec wrong: $pkRestartSec" >&2; exit 1; }
                case "$pickerSource" in *"rd-picker-autogrant.py") ;; *) echo "picker source wrong: $pickerSource" >&2; exit 1 ;; esac
                [ "$pickerExec" = "true" ] || { echo "picker not executable" >&2; exit 1; }
                [ "$wantedBy" = "default.target" ] || { echo "WantedBy wrong: $wantedBy" >&2; exit 1; }
                touch $out
              '';
        # darwin-nix#2356: the agy-acp-units home-manager module must
        # render the Antigravity ACP lane stack units faithful to the
        # live hand-installed units on amd, pointing at the tracked
        # script copies in ~/git/code/bin, and must NOT manage the
        # user-editable spin target file ~/.config/fleet/agy-lanes-target.
        agy-acp-units-home-manager-module =
          if !pkgs.stdenv.hostPlatform.isLinux then
            pkgs.runCommandLocal "agy-acp-units-home-manager-module-check" { } "touch $out"
          else
            let
              eval = inputs.home-manager.lib.homeManagerConfiguration {
                inherit pkgs;
                modules = [
                  inputs.self.homeManagerModules.agy-acp-units
                  {
                    services.agy-acp-units.enable = true;
                    home = {
                      username = "fleet-test";
                      homeDirectory = "/home/fleet-test";
                      stateVersion = "25.11";
                    };
                  }
                ];
              };
              bridge = eval.config.systemd.user.services.agy-acp-bridge.Service;
              verify = eval.config.systemd.user.services.agy-auth-verify.Service;
              verifyTim = eval.config.systemd.user.timers.agy-auth-verify;
              keeper = eval.config.systemd.user.services.agy-lane-keeper.Service;
              keeperTim = eval.config.systemd.user.timers.agy-lane-keeper;
            in
            pkgs.runCommandLocal "agy-acp-units-home-manager-module-check"
              {
                bridgeExec = bridge.ExecStart;
                bridgeType = bridge.Type;
                bridgeRestart = bridge.Restart;
                bridgeRestartSec = toString bridge.RestartSec;
                bridgeWantedBy = pkgs.lib.concatStringsSep " " eval.config.systemd.user.services.agy-acp-bridge.Install.WantedBy;
                verifyExec = verify.ExecStart;
                verifyType = verify.Type;
                verifyOnBootSec = verifyTim.Timer.OnBootSec;
                verifyOnCalendar = verifyTim.Timer.OnCalendar;
                verifyPersistent = if verifyTim.Timer.Persistent then "true" else "false";
                verifyTimerUnit = verifyTim.Timer.Unit;
                verifyWantedBy = pkgs.lib.concatStringsSep " " verifyTim.Install.WantedBy;
                keeperExec = keeper.ExecStart;
                keeperType = keeper.Type;
                keeperOnCalendar = keeperTim.Timer.OnCalendar;
                keeperPersistent = if keeperTim.Timer.Persistent then "true" else "false";
                keeperTimerUnit = keeperTim.Timer.Unit;
                keeperWantedBy = pkgs.lib.concatStringsSep " " keeperTim.Install.WantedBy;
                targetManaged =
                  if eval.config.home.file ? ".config/fleet/agy-lanes-target" then "true" else "false";
              }
              ''
                [ "$bridgeExec" = "/run/current-system/sw/bin/node %h/git/code/bin/agy-acp-bridge.mjs" ] || { echo "bridge ExecStart wrong: $bridgeExec" >&2; exit 1; }
                [ "$bridgeType" = "simple" ] || { echo "bridge Type wrong: $bridgeType" >&2; exit 1; }
                [ "$bridgeRestart" = "on-failure" ] || { echo "bridge Restart wrong: $bridgeRestart" >&2; exit 1; }
                [ "$bridgeRestartSec" = "5" ] || { echo "bridge RestartSec wrong: $bridgeRestartSec" >&2; exit 1; }
                [ "$bridgeWantedBy" = "default.target" ] || { echo "bridge WantedBy wrong: $bridgeWantedBy" >&2; exit 1; }
                case "$verifyExec" in *agy-auth-verify-unit*"%h/git/code/bin/agy-auth-verify.sh") ;; *) echo "verify ExecStart wrong: $verifyExec" >&2; exit 1 ;; esac
                [ "$verifyType" = "oneshot" ] || { echo "verify Type wrong: $verifyType" >&2; exit 1; }
                [ "$verifyOnBootSec" = "2min" ] || { echo "verify OnBootSec wrong: $verifyOnBootSec" >&2; exit 1; }
                [ "$verifyOnCalendar" = "daily" ] || { echo "verify OnCalendar wrong: $verifyOnCalendar" >&2; exit 1; }
                [ "$verifyPersistent" = "true" ] || { echo "verify Persistent wrong: $verifyPersistent" >&2; exit 1; }
                [ "$verifyTimerUnit" = "agy-auth-verify.service" ] || { echo "verify timer Unit wrong: $verifyTimerUnit" >&2; exit 1; }
                [ "$verifyWantedBy" = "timers.target" ] || { echo "verify timer WantedBy wrong: $verifyWantedBy" >&2; exit 1; }
                [ "$keeperExec" = "/run/current-system/sw/bin/node %h/git/code/bin/agy-lane-keeper.mjs" ] || { echo "keeper ExecStart wrong: $keeperExec" >&2; exit 1; }
                [ "$keeperType" = "oneshot" ] || { echo "keeper Type wrong: $keeperType" >&2; exit 1; }
                [ "$keeperOnCalendar" = "*:0/5" ] || { echo "keeper OnCalendar wrong: $keeperOnCalendar" >&2; exit 1; }
                [ "$keeperPersistent" = "true" ] || { echo "keeper Persistent wrong: $keeperPersistent" >&2; exit 1; }
                [ "$keeperTimerUnit" = "agy-lane-keeper.service" ] || { echo "keeper timer Unit wrong: $keeperTimerUnit" >&2; exit 1; }
                [ "$keeperWantedBy" = "timers.target" ] || { echo "keeper timer WantedBy wrong: $keeperWantedBy" >&2; exit 1; }
                [ "$targetManaged" = "false" ] || { echo "agy-lanes-target must stay a plain user-editable file, not home.file-managed" >&2; exit 1; }
                touch $out
              '';
        # code#5343: the laptop-agent must reject an empty token at startup
        # and authenticate requests by header (PR #1459 codex P1).
        laptop-agent-tests =
          pkgs.runCommandLocal "laptop-agent-tests"
            {
              nativeBuildInputs = [ pkgs.python3 ];
            }
            ''
              cp -r ${./pkgs/laptop-agent/src} src
              cp -r ${./pkgs/laptop-agent/tests} tests
              # The suite exercises real subprocess execs whose default cwd
              # is the server's home directory (str(Path.home()), the
              # documented restore-tail default), so HOME must exist. In
              # the build sandbox HOME is /homeless-shelter, which does not
              # (run 44780604603: 7 FileNotFoundError failures). Give the
              # suite a real home instead of changing the agent contract.
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              python3 -m unittest discover -s tests -v
              touch $out
            '';
      }
    );
    apps = eachSystem (
      pkgs:
      let
        selfPkgs = mkPackages pkgs;
      in
      ({
        flake-tidy = {
          type = "app";
          program = "${selfPkgs.flake-tidy}/bin/flake-tidy";
        };
        adopt = {
          type = "app";
          program = "${selfPkgs.adopt}/bin/adopt";
        };
        mcpx = {
          type = "app";
          program = "${selfPkgs.mcpx}/bin/mcpx";
        };
        opencode = {
          type = "app";
          program = "${selfPkgs.opencode}/bin/opencode";
        };
        openchamber = {
          type = "app";
          program = "${selfPkgs.openchamber}/bin/openchamber";
        };
        opencode-share = {
          type = "app";
          program = "${selfPkgs.opencode-share}/bin/opencode-share";
        };
        symlinker = {
          type = "app";
          program = "${selfPkgs.symlinker}/bin/symlinker";
        };
      })
      // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
        sidepulse = {
          type = "app";
          program = "${selfPkgs.sidepulse}/bin/sidepulse";
        };
        sidepulse-setup = {
          type = "app";
          program = "${selfPkgs.sidepulse-setup}/bin/sidepulse-setup";
        };
      }
      # #1393: the option-(c) deploy apps drive the laptop's systemd
      # user units through the stable entrypoints
      # (developing-today/code#14187), so they exist on Linux only;
      # on macOS the same services deploy via `just switch`.
      // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        deploy-openchamber = {
          type = "app";
          program = "${selfPkgs.deploy-openchamber}/bin/deploy-openchamber";
        };
        deploy-mcpx = {
          type = "app";
          program = "${selfPkgs.deploy-mcpx}/bin/deploy-mcpx";
        };
      }
    );
    devShells = eachSystem (
      pkgs:
      let
        selfPkgs = mkPackages pkgs;
      in
      {
        default = pkgs.mkShell {
          packages = [
            selfPkgs.opencode
            selfPkgs.flake-tidy
            selfPkgs.symlinker
            inputs.just.packages.${pkgs.stdenv.hostPlatform.system}.default
            pkgs.nixfmt
            pkgs.git
            pkgs.gh
          ]
          ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isDarwin [
            selfPkgs.sidepulse
            selfPkgs.sidepulse-setup
          ];
          shellHook = ''
            echo "devshell (${pkgs.stdenv.hostPlatform.system})"
            echo "  opencode   $(opencode --version 2>/dev/null || echo 'not found')"
            echo "  flake-tidy $(command -v flake-tidy >/dev/null 2>&1 && echo 'ok' || echo 'not found')"
            echo "  symlinker  $(command -v symlinker >/dev/null 2>&1 && echo 'ok' || echo 'not found')"
            echo "  just       $(just --version 2>/dev/null || echo 'not found')"
            echo "  nix        $(nix --version 2>/dev/null || echo 'not found')"
            echo "  git        $(git --version 2>/dev/null || echo 'not found')"
            echo "  gh         $(gh --version 2>/dev/null | head -1 || echo 'not found')"
          '';
        };
        # Lean shell for CI warming (fleet-build image + binary caches).
        # The default shell pulls this repo's own from-source builds
        # (selfPkgs.opencode), which a CI export job has to
        # compile from scratch — that realisation ran 2h+ and died
        # (dezren39/darwin-nix#1381). Everything below substitutes from
        # cache.nixos.org instead: same tools, no local builds.
        fleet = pkgs.mkShell {
          packages = [
            pkgs.opencode
            pkgs.just
            pkgs.nixfmt
            pkgs.git
            pkgs.gh
            pkgs.jq
            pkgs.ripgrep
          ];
        };
      }
    );
  };
}
