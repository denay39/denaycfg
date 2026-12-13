{ pkgs }:

let
  newTabPage = pkgs.writeText "chromium-new-tab.html" ''
    <!doctype html>
    <html lang="en">
    <meta charset="utf-8">
    <meta name="color-scheme" content="dark">
    <title>New Tab</title>
    <style>html { background: #000; }</style>
    <body></body>
    </html>
  '';
in
{
  searchUrl = "https://www.google.com/search?q={searchTerms}";
  ubolId = "ddkjiahejlhfcafbddmgiahcphecmpfh";
  ubolPolicy = {
    defaultFiltering = "complete";
    disableFirstRunPage = true;
    rulesets = [
      "+annoyances-cookies"
      "+annoyances-overlays"
      "+annoyances-social"
      "+annoyances-widgets"
      "+annoyances-notifications"
      "+annoyances-others"
      "+annoyances-ai"
      "+rus-0"
      "+rus-1"
    ];
  };
  policies = {
    TranslateEnabled = false;
    PasswordManagerEnabled = false;
    AutofillAddressEnabled = false;
    AutofillSettings = [
      {
        url_pattern = "*";
        blocked_types = [ "payments" ];
      }
    ];
    SavingBrowserHistoryDisabled = true;
    SearchSuggestEnabled = false;
    DefaultSearchProviderName = "Google";
    RemoteDebuggingAllowed = false;
    DefaultWebBluetoothGuardSetting = 2;
    WebHidAskForUrls = [
      "https://wootility.io"
      "https://control.openmouse.app"
    ];
    ExtensionSettings = {
      "*".installation_mode = "blocked";
      ddkjiahejlhfcafbddmgiahcphecmpfh = {
        installation_mode = "normal_installed";
        update_url = "https://clients2.google.com/service/update2/crx";
      };
      nngceckbapebfimnlniiiahkandclblb.installation_mode = "allowed";
    };
    NewTabPageLocation = "file://${newTabPage}";
  };
}
