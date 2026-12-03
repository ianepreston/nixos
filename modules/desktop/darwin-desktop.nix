# Darwin Desktop - Simple Aspect
# macOS system settings for keyboard-driven workflow.
#
# Native macOS Spaces for workspaces (ctrl+number, ctrl+arrows).
# Hammerspoon handles window tiling (hyper+hjk) and alt+tab switching.
_: {
  flake.modules.darwin.desktop =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # Symbolic hotkeys this host owns, keyed by AppleSymbolicHotKeys ID. Only
      # these IDs are written (merged per key, see set-symbolic-hotkeys.sh);
      # every other hotkey the user has configured is left untouched (#1144).
      # parameters = [ ascii-code key-code modifier-mask ]; 262144 = ctrl.
      ctrl = 262144;
      symbolicHotkeys = {
        # Switch to Desktop 1-5: ctrl+1..5
        "118".parameters = [
          49
          18
          ctrl
        ];
        "119".parameters = [
          50
          19
          ctrl
        ];
        "120".parameters = [
          51
          20
          ctrl
        ];
        "121".parameters = [
          52
          21
          ctrl
        ];
        "122".parameters = [
          53
          23
          ctrl
        ];
        # Mission Control: move left / right a space: ctrl+left / ctrl+right
        "79".parameters = [
          65535
          123
          ctrl
        ];
        "81".parameters = [
          65535
          124
          ctrl
        ];
      };
      hotkeyPlist =
        hotkey:
        builtins.replaceStrings [ "\n" "\t" ] [ "" "" ] (
          lib.generators.toPlist { escape = true; } {
            enabled = true;
            value = {
              type = "standard";
              inherit (hotkey) parameters;
            };
          }
        );
      setSymbolicHotkeys = pkgs.writeShellScript "set-symbolic-hotkeys" (
        builtins.readFile ./_darwin-desktop/set-symbolic-hotkeys.sh
      );
    in
    {
      system.defaults = {
        NSGlobalDomain = {
          # Fast key repeat — essential for comfortable hjkl navigation
          KeyRepeat = 2; # ~30ms repeat interval
          InitialKeyRepeat = 15; # ~225ms before repeat starts
          ApplePressAndHoldEnabled = false; # disable accented char picker on hold

          # Reduce window open/close animations for snappier feel
          NSAutomaticWindowAnimationsEnabled = false;
        };

        # Mission Control hot corner (top-left) + fast animation
        # corner values: 0=disabled, 2=Mission Control, 4=Desktop, 5=Screen Saver
        CustomUserPreferences."com.apple.dock" = {
          # Speed up Mission Control / space-switch animation
          expose-animation-duration = "0.1";
          # Auto-switch to a Space when an app receives focus (e.g. clicking
          # launcher icons, opening links from Slack). Disabled briefly but
          # re-enabled — the real culprit for unwanted switches is Obsidian CLI
          # stealing focus; see note in workflows.md.
          workspaces-auto-swoosh = true;
        };

        # Dock — left, small icons, always visible
        dock = {
          orientation = "left";
          tilesize = 32;
          autohide = false;
          minimize-to-application = true; # keep dock tidy
          show-recents = false; # hide recent apps section
          mru-spaces = false; # don't rearrange Spaces based on most recent use
          wvous-tl-corner = 2; # Mission Control
        };

      };

      # Merge the hotkeys above into the user's existing set, then apply them
      # immediately. activateSettings re-reads the
      # global preferences of whichever user runs it, and darwin-rebuild
      # activates as root: run bare, it reloads root's prefs (where e.g.
      # com.apple.swipescrolldirection is absent) and macOS applies its defaults
      # live, flipping the user's scrolling to natural while the stored pref
      # stays off (#1097). So run it as the primary user in their GUI session,
      # wrapped the way nix-darwin wraps its own user defaults writes
      # (modules/system/defaults-write.nix). postActivation runs after the
      # defaults writes, so the new values are in place when it fires.
      system.activationScripts.postActivation.text =
        let
          user = lib.escapeShellArg config.system.primaryUser;
          asUser = ''launchctl asuser "$(id -u -- ${user})" sudo --user=${user} --'';
          hotkeyArgs = lib.concatStringsSep " " (
            lib.mapAttrsToList (id: hotkey: "${id} ${lib.escapeShellArg (hotkeyPlist hotkey)}") symbolicHotkeys
          );
        in
        ''
          ${asUser} ${setSymbolicHotkeys} ${hotkeyArgs}
          ${asUser} /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u
        '';
    };
}
