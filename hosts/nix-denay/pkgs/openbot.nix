{
  appimageTools,
  buildFHSEnv,
  callPackage,
  fetchurl,
  lib,
  nodejs,
}:

let
  release = callPackage ../../../common/pkgs/openbot { };
  contents = appimageTools.extract {
    inherit (release) pname version src;
    postExtract = ''
      chmod u+w "$out/resources/app.asar"
      ${lib.getExe nodejs} ${release.analyticsPatch} "$out/resources/app.asar" "$out/resources/app.asar"
    '';
  };
  license = fetchurl {
    url = "https://raw.githubusercontent.com/nightly-labs/openbot/v${release.version}/LICENSE";
    hash = "sha256-/+A07Pc18pbKU8vYVslEhJ8MgMfhSQzhYgOKma2Jxyg=";
  };
in
buildFHSEnv (appimageTools.defaultFhsEnvArgs // {
  inherit (release) pname version;
  runScript = "${contents}/openbot";
  extraInstallCommands = ''
    install -Dm444 ${contents}/openbot.desktop "$out/share/applications/openbot.desktop"
    substituteInPlace "$out/share/applications/openbot.desktop" \
      --replace-fail 'Exec=AppRun %U' 'Exec=openbot %U'
    install -Dm444 ${contents}/openbot.png "$out/share/pixmaps/openbot.png"
    install -Dm444 ${license} "$out/share/licenses/openbot/LICENSE"
  '';
  meta = {
    inherit (release) homepage;
    description = "Desktop workspace for coding agents and remote OpenBot servers";
    license = lib.licenses.unfree // { spdxId = "PolyForm-Noncommercial-1.0.0"; };
    mainProgram = "openbot";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
})
