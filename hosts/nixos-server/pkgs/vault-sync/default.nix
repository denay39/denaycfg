{
  buildGoModule,
  lib,
  pkg-config,
  sqlite,
}:

buildGoModule {
  pname = "vault-sync";
  version = "1.2.0";
  src = lib.cleanSource ./.;
  vendorHash = "sha256-XD78w6O/FM6GWPdmmhXW4VkigvIIveV6GtX8A/koUyU=";
  tags = [ "libsqlite3" ];
  nativeBuildInputs = [ pkg-config ];
  buildInputs = [ sqlite ];
  doCheck = false;
  postInstall = ''
    mkdir -p "$out/share/vault-sync/plugin"
    cp ${./plugin/manifest.json} "$out/share/vault-sync/plugin/manifest.json"
    cp ${./plugin/main.js} "$out/share/vault-sync/plugin/main.js"
    cp ${./plugin/styles.css} "$out/share/vault-sync/plugin/styles.css"
  '';
  meta = {
    description = "Self-hosted Obsidian vault sync server and plugin";
    mainProgram = "vault-sync";
    platforms = lib.platforms.linux;
  };
}
