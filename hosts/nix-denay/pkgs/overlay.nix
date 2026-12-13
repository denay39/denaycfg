final: prev: {
  strata = final.callPackage ./strata.nix { };
  openbot = final.callPackage ./openbot.nix { };
  discord = prev.discord.override {
    unwrappedDiscord = prev.discord.unwrappedDiscord.overrideAttrs (old: {
      postInstall = old.postInstall + ''
        info="$out/opt/Discord/resources/build_info.json"
        ${final.lib.getExe final.jq} --arg modules "$out/opt/Discord/modules" \
          '. + {disableUpdater: true, localModulesRoot: $modules}' "$info" > "$info.new"
        mv "$info.new" "$info"
      '';
    });
  };
}
