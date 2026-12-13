final: prev: {
  strata = final.callPackage ./strata.nix { };
  openbot = final.callPackage ./openbot.nix { };
  discord =
    let
      base = prev.discord.override { withTTS = false; };
    in
    base.override {
      unwrappedDiscord = base.unwrappedDiscord.overrideAttrs (old: {
        postInstall = old.postInstall + ''
          info="$out/opt/Discord/resources/build_info.json"
          ${final.lib.getExe final.jq} --arg modules "$out/opt/Discord/modules" \
            '. + {disableUpdater: true, localModulesRoot: $modules}' "$info" > "$info.new"
          mv "$info.new" "$info"
          rm "$out/bin/Discord" "$out/bin/discord"
          makeWrapper "$out/opt/Discord/Discord" "$out/bin/Discord" \
            --set LIBVA_DRIVER_NAME radeonsi \
            --set __EGL_VENDOR_LIBRARY_FILENAMES /run/opengl-driver/share/glvnd/egl_vendor.d/50_mesa.json \
            --set __GLX_VENDOR_LIBRARY_NAME mesa \
            --set VK_DRIVER_FILES /run/opengl-driver/share/vulkan/icd.d/radeon_icd.x86_64.json \
            --set CUDA_VISIBLE_DEVICES ""
          ln -s Discord "$out/bin/discord"
        '';
      });
    };
}
