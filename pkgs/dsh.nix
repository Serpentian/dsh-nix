# The DeepSeek Harness CLI as a Nix package: pnpm monorepo build of the
# deepseek-harness repo, producing `bin/dsh`.
#
# - `fetchPnpmDeps` materialises the pnpm store from pnpm-lock.yaml.
# - `pnpmConfigHook` points the offline install at that store.
# - The HMR service requires Node internals access, so the wrapper launches
#   node with `--expose-internals` (dsh itself never sets this flag).
{ lib
, autoPatchelfHook
, stdenv
, ncurses
, libxcb
, libX11
, libXi
, libxkbcommon
, nodejs
, pnpm_11
, pnpmConfigHook
, fetchPnpmDeps
, makeBinaryWrapper
, musl
, python3
, node-gyp
, src
, writeShellScriptBin
}:

let
  version = "0.4.0-rc.1";
  pnpm = pnpm_11;
  # GCC >= 16 implicitly links -latomic_asneeded, which musl-gcc's sysroot
  # lacks. DSH builds its static Landlock launcher and musl Node-API addon
  # with musl-gcc.
  muslGcc = writeShellScriptBin "musl-gcc" ''
    exec ${lib.getDev musl}/bin/musl-gcc -fno-link-libatomic "$@"
  '';
  pnpmDeps = fetchPnpmDeps {
    pname = "deepseek-harness";
    inherit version src pnpm;
    fetcherVersion = 4;
    pnpmInstallFlags = [
      "--fetch-timeout=600000"
      "--fetch-retries=10"
    ];
    hash = "sha256-NsJdcUyez25Xjg4t12noUw13K8PWqdZptPJ71rhzSWk=";
  };
in
stdenv.mkDerivation {
  pname = "dsh";
  inherit version src;

  nativeBuildInputs = [
    nodejs
    pnpm
    pnpmConfigHook
    makeBinaryWrapper
    python3
    node-gyp
  ] ++ lib.optionals stdenv.hostPlatform.isLinux [
    autoPatchelfHook
    muslGcc
  ];
  buildInputs = lib.optionals stdenv.hostPlatform.isLinux [
    (lib.getLib stdenv.cc.cc)
    ncurses
    libxcb
    libX11
    libXi
    libxkbcommon
  ];
  inherit pnpmDeps;
  # Musl variants are fallbacks on glibc systems.
  autoPatchelfIgnoreMissingDeps = [ "libc.musl-*.so.1" ];
  autoPatchelfFlags = [
    "--preserve-origin"
    "--relativize-rpath"
  ];
  # Build-phase prebuilt npm binaries are patched explicitly below; the
  # installed tree is their copy.
  dontAutoPatchelf = true;

  buildPhase = ''
    runHook preBuild
    pnpm install --offline --frozen-lockfile
    # Prebuilt npm binaries carry FHS interpreters and library paths.
    autoPatchelf "$PWD"
    # node-pty ships no linux prebuilds in its npm tarball, so its install
    # script must fall back to node-gyp — which needs python3 and the node
    # headers. Build it explicitly: pty.node and the unix spawn-helper both
    # come out of this rebuild, and the dsh patch loads both from
    # build/Release.
    (
      cd node_modules/.pnpm/node-pty@*/node_modules/node-pty
      export HOME="$TMPDIR"
      export npm_config_nodedir=${nodejs}
      export npm_config_python=python3
      node-gyp rebuild
    )
    # node-addon-require-builtin attempts to scan V8 memory dynamically to locate
    # internal module getters, which fails on Nixpkgs-built Node.js binaries
    # with `Unsupported/no-getter (x64 sysv getter is not a recognized this->field accessor)`.
    # Since the CLI wrapper launches Node with `--expose-internals`, try standard
    # `require(moduleId)` first to load internal modules directly.
    sed -i 's|function requireBuiltin(moduleId) {|function requireBuiltin(moduleId) { try { return require(moduleId); } catch {}|' \
      node_modules/.pnpm/node-addon-require-builtin@*/node_modules/node-addon-require-builtin/lib/index.js
    # Avoid spawning git inside the sandboxed build to query the HEAD commit.
    export DSH_CLIENT_COMMIT_HASH="a27af8b"
    pnpm run build
    # The root build compiles only the host Node-API addon; also build the
    # Landlock launcher and musl addon that upstream release packages ship.
    pnpm --dir native/system run build:native
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out"
    # The CLI resolves workspace packages through the pnpm node_modules
    # layout at runtime, so ship the built repo together with node_modules.
    cp -r . "$out/"
    rm -rf "$out/.git" "$out/.github" "$out/website" \
      "$out/.agents" "$out/.claude" \
      "$out/node_modules/.pnpm/node_modules/@deepseek-ai/website" \
      "$out/node_modules/.cache"
    mkdir -p "$out/bin"
    makeBinaryWrapper "${nodejs}/bin/node" "$out/bin/dsh" \
      --add-flag "--expose-internals" \
      --add-flag "$out/apps/cli/lib/bin.js"
    runHook postInstall
  '';

  meta = {
    description = "DeepSeek Harness CLI (dsh)";
    homepage = "https://github.com/deepseek-ai/deepseek-harness";
    license = lib.licenses.mit;
    mainProgram = "dsh";
    platforms = lib.platforms.all;
  };
}
