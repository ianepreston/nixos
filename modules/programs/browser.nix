# Firefox with XDG MIME associations
_: {
  flake.modules.homeManager.browser = _: {
    programs.firefox.enable = true;
    # Keep the existing profile directory; using the XDG default requires
    # moving on-disk profiles separately. Explicitness also silences HM's warning.
    programs.firefox.configPath = ".mozilla/firefox";
    xdg.mimeApps.defaultApplications = {
      "text/html" = [ "firefox.desktop" ];
      "x-scheme-handler/http" = [ "firefox.desktop" ];
      "x-scheme-handler/https" = [ "firefox.desktop" ];
    };
  };
}
