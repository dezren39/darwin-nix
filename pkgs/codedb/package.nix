{
  lib,
  stdenvNoCC,
  fetchurl,
  nodejs,
  makeWrapper,
  git,
  writableTmpDirAsHomeHook,
}:

let
  versionData = builtins.fromJSON (builtins.readFile ./hashes.json);
  inherit (versionData) version hashes;

  # Upstream asset naming: codedb-<os>-<arch> (no version suffix, no
  # extension except on Windows, which this package does not ship).
  assetName =
    {
      "aarch64-darwin" = "codedb-darwin-arm64";
      "x86_64-darwin" = "codedb-darwin-x86_64";
      "aarch64-linux" = "codedb-linux-arm64";
      "x86_64-linux" = "codedb-linux-x86_64";
    }
    .${stdenvNoCC.hostPlatform.system}
      or (throw "Unsupported platform for codedb: ${stdenvNoCC.hostPlatform.system}");
in
stdenvNoCC.mkDerivation {
  pname = "codedb";
  inherit version;

  src = fetchurl {
    url = "https://github.com/justrach/codedb/releases/download/v${version}/${assetName}";
    hash =
      hashes.${stdenvNoCC.hostPlatform.system}
        or (throw "Missing codedb hash for ${stdenvNoCC.hostPlatform.system}");
  };

  dontUnpack = true;
  dontStrip = true;
  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    runHook preInstall
    install -Dm755 "$src" "$out/bin/codedb"
    install -Dm644 ${./auto-mcp.mjs} "$out/libexec/codedb/auto-mcp.mjs"
    makeWrapper ${nodejs}/bin/node "$out/bin/codedb-mcp-auto" \
      --add-flags "$out/libexec/codedb/auto-mcp.mjs" \
      --set CODEDB_BIN "$out/bin/codedb" \
      --prefix PATH : ${lib.makeBinPath [ git ]}
    runHook postInstall
  '';

  doInstallCheck = true;
  nativeInstallCheckInputs = [
    nodejs
    git
    writableTmpDirAsHomeHook
  ];
  installCheckPhase = ''
    mkdir -p auto-tests
    cp ${./auto-mcp.mjs} auto-tests/auto-mcp.mjs
    cp ${./auto-mcp.test.mjs} auto-tests/auto-mcp.test.mjs
    # CodeDB intentionally refuses the temporary Nix build root. The native
    # integration test stays opt-in for a durable repository outside the sandbox.
    node --test auto-tests/auto-mcp.test.mjs
  '';

  meta = {
    description = "codedb — prebuilt binary release of justrach/codedb";
    homepage = "https://github.com/justrach/codedb";
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    mainProgram = "codedb";
    platforms = builtins.attrNames hashes;
  };
}
