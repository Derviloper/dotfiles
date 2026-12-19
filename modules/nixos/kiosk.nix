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

  # The units are (re)started from here rather than wanted by
  # graphical-session.target. The xsession wrapper reaches that target before it
  # launches bspwm, which does not manage windows mapped before it. And the target
  # outlives an X session that is killed rather than ended -- a display-manager
  # restart while admin is logged in over SSH -- so the next session's start of it
  # is a no-op; restart is what binds the units to this X server.
  bspwmrc = pkgs.writeShellScript "kiosk-bspwmrc" ''
    bspc monitor -d kiosk
    bspc desktop kiosk -l monocle

    bspc config border_width       0
    bspc config window_gap         0
    bspc config borderless_monocle true
    bspc config gapless_monocle    true

    systemctl --user restart kiosk-browser.service kiosk-idle.service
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

  # Idle goes black through the gamma ramp, never DPMS: the panel cuts power to
  # its touch controller as soon as the HDMI signal stops, which leaves nothing
  # that could wake it. The backlight stays lit.
  brightness = pkgs.writeShellApplication {
    name = "kiosk-brightness";
    runtimeInputs = with pkgs; [
      gawk
      xrandr
    ];
    text = ''
      xrandr --current | awk '$2 == "connected" { print $1 }' | while read -r output; do
        xrandr --output "$output" --brightness "$1"
      done
    '';
  };

  # The touch that brightens the panel also lands on the page. Not
  # --not-when-fullscreen: the browser always is.
  idle = pkgs.writeShellApplication {
    name = "kiosk-idle";
    runtimeInputs = [
      brightness
      pkgs.xidlehook
    ];
    text = ''
      # Restarted while dimmed, the panel would otherwise stay black until the
      # next timeout and touch.
      kiosk-brightness 1
      exec xidlehook --timer 600 "kiosk-brightness 0" "kiosk-brightness 1"
    '';
  };

  # Units for Restart= and a journal. Only the bspwmrc above starts them, so an
  # SSH login never does. Never rate-limited: while X restarts they fail every
  # couple of seconds, and a unit that gave up would stay down once X is back.
  sessionUnit = description: exe: {
    inherit description;
    partOf = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    startLimitIntervalSec = 0;
    serviceConfig = {
      ExecStart = lib.getExe exe;
      Restart = "always";
      RestartSec = 2;
    };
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

        displayManager.xserverArgs = [
          # Touch only, and every touch warps the pointer to where it lands.
          "-nocursor"
          # No DPMS and no screensaver blanking; kiosk-idle handles idle instead.
          "-dpms"
          "-s 0"
        ];
        displayManager.lightdm.enable = true;

        windowManager.bspwm = {
          enable = true;
          configFile = bspwmrc;
          # The session starts sxhkd regardless; without bindings a plugged-in
          # keyboard opens nothing.
          sxhkd.configFile = pkgs.writeText "kiosk-sxhkdrc" "";
        };
      };

      displayManager = {
        autoLogin = {
          enable = true;
          user = username;
        };
        defaultSession = "none+bspwm";
      };
    };

    systemd.user.services = {
      kiosk-browser = sessionUnit "Full-screen browser on the kiosk display" browser;
      kiosk-idle = sessionUnit "Dim the kiosk display to black when idle" idle;
    };
  };
}
