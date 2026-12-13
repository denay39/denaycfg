{
  appimageTools,
  fetchurl,
  lib,
}:

appimageTools.wrapType2 (finalAttrs: {
  pname = "strata-desktop";
  version = "0.2.23";

  src = fetchurl {
    url = "https://github.com/Niko1221/Strata/releases/download/v${finalAttrs.version}/Strata-${finalAttrs.version}-linux-x86_64.AppImage";
    hash = "sha256-M1yaJCzImye6jHbpqM7rvHpPqISpn4cBJl5leaFnBAk=";
  };

  extraInstallCommands =
    let
      license = fetchurl {
        url = "https://raw.githubusercontent.com/Niko1221/Strata/v${finalAttrs.version}/LICENSE";
        hash = "sha256-lJubCq2nR2AGRp5Y7k/7Dg9owtkTfpCjVnV7YaCdN/A=";
      };
    in
    ''
      install -Dm444 ${finalAttrs.contents}/Strata.desktop "$out/share/applications/strata-desktop.desktop"
      install -Dm444 ${finalAttrs.contents}/usr/share/icons/hicolor/512x512/apps/strata-desktop.png \
        "$out/share/icons/hicolor/512x512/apps/strata-desktop.png"
      install -Dm444 ${license} "$out/share/licenses/strata-desktop/LICENSE"
    '';

  meta = {
    description = "Desktop app for running AI models locally";
    homepage = "https://github.com/Niko1221/Strata";
    license = lib.licenses.mit;
    mainProgram = "strata-desktop";
    platforms = [ "x86_64-linux" ];
  };
})
