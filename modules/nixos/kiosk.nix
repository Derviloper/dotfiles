# A touch display on a server: lightdm logs straight into a bspwm session whose
# only window is a full-screen Chromium on `local.kiosk.url`.
#
# Kept apart from modules/nixos/desktop/xserver.nix: that one enables
# gnome-keyring, whose login keyring an autologin session never unlocks, so
# Chromium would sit behind an unlock prompt nobody can type into.
{
  config,
  lib,
  pkgs,
  username,
  ...
}:
let
  cfg = config.local.kiosk;

  # The browser is started from here rather than wanted by
  # graphical-session.target: the xsession wrapper reaches that target before it
  # launches bspwm, and bspwm does not manage windows that were mapped first.
  bspwmrc = pkgs.writeShellScript "kiosk-bspwmrc" ''
    bspc monitor -d kiosk
    bspc desktop kiosk -l monocle

    bspc config border_width       0
    bspc config window_gap         0
    bspc config borderless_monocle true
    bspc config gapless_monocle    true

    systemctl --user start kiosk-browser.service
  '';

  browser = pkgs.writeShellApplication {
    name = "kiosk-browser";
    runtimeInputs = with pkgs; [
      chromium
      gnused
    ];
    text = ''
      # After a power cut Chromium offers to restore the last session in a bubble
      # over the page, which nobody can dismiss without a keyboard.
      prefs="$HOME/.config/chromium/Default/Preferences"
      if [ -f "$prefs" ]; then
        sed -i 's/"exited_cleanly":false/"exited_cleanly":true/; s/"exit_type":"[^"]*"/"exit_type":"Normal"/' "$prefs"
      fi

      # --overscroll-history-navigation=0: a sideways swipe would otherwise go
      # back, off the dashboard, with no address bar to return.
      exec chromium \
        --kiosk \
        --no-first-run \
        --no-default-browser-check \
        --noerrdialogs \
        --password-store=basic \
        --overscroll-history-navigation=0 \
        ${lib.escapeShellArg cfg.url}
    '';
  };
in
{
  options.local.kiosk.url = lib.mkOption {
    type = lib.types.str;
    example = "http://homeassistant.local:8123/dashboard-kiosk/0";
    description = "Page the kiosk display shows full screen.";
  };

  config = {
    services = {
      xserver = {
        enable = true;
        videoDrivers = [ "modesetting" ];
        # As on desktop01, for the keyboard plugged in to log in once.
        xkb = {
          layout = "de";
          variant = "us";
        };

        # Touch only, and every touch warps the pointer to where it lands.
        displayManager.xserverArgs = [ "-nocursor" ];
        displayManager.lightdm.enable = true;

        windowManager.bspwm = {
          enable = true;
          configFile = bspwmrc;
          # The session starts sxhkd regardless; without bindings a plugged-in
          # keyboard opens nothing.
          sxhkd.configFile = pkgs.writeText "kiosk-sxhkdrc" "";
        };

        # Power the panel off after 10 idle minutes; a touch wakes it, and that
        # same touch lands on the page too. The screensaver's blanking only paints
        # black with the backlight on, so it is off in favour of DPMS.
        serverFlagsSection = ''
          Option "BlankTime"   "0"
          Option "StandbyTime" "0"
          Option "SuspendTime" "0"
          Option "OffTime"     "10"
        '';
      };

      displayManager = {
        autoLogin = {
          enable = true;
          user = username;
        };
        defaultSession = "none+bspwm";
      };
    };

    # A unit for Restart= and a journal. Only the bspwmrc above starts it, so an
    # SSH login never does, and it stops with the X session.
    systemd.user.services.kiosk-browser = {
      description = "Full-screen browser on the kiosk display";
      partOf = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      serviceConfig = {
        ExecStart = lib.getExe browser;
        Restart = "always";
        RestartSec = 2;
      };
    };
  };
}
