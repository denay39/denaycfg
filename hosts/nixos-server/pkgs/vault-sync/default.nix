{
  lib,
  python3Packages,
  runCommand,
  writers,
}:

let
  bin = writers.writePython3Bin "vault-sync" {
    libraries = [ python3Packages.aiohttp ];
  } (builtins.readFile ./vault_sync.py);

  plugin = runCommand "vault-sync-plugin-1.2.0" { } ''
    mkdir -p "$out"
    cp ${./plugin/manifest.json} "$out/manifest.json"
    cp ${./plugin/main.js} "$out/main.js"
    cp ${./plugin/styles.css} "$out/styles.css"
  '';
in
runCommand "vault-sync-1.2.0" {
  passthru = { inherit plugin; };
  meta = {
    description = "Self-hosted Obsidian vault sync server and plugin";
    mainProgram = "vault-sync";
    platforms = lib.platforms.linux;
  };
} ''
  mkdir -p "$out/bin" "$out/share/vault-sync"
  ln -s ${bin}/bin/vault-sync "$out/bin/vault-sync"
  ln -s ${plugin} "$out/share/vault-sync/plugin"
''
