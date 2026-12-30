# A touch display on a server: lightdm logs straight into a bspwm session with a
# Chromium for each of `local.kiosk.pages`, one per desktop, each filling the
# screen above a tab bar that switches between them and opens an on-screen
# keyboard.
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
  hasPresence = cfg.presence != null;

  browserUnit = page: "kiosk-browser-${page.name}.service";

  sessionUnits =
    map browserUnit cfg.pages
    ++ [
      "kiosk-bar.service"
      "kiosk-idle.service"
      "kiosk-keyboard.service"
    ]
    ++ lib.optional hasPresence "kiosk-presence.service";

  # The units are (re)started from here rather than wanted by
  # graphical-session.target. The xsession wrapper reaches that target before it
  # launches bspwm, which does not manage windows mapped before it. And the target
  # outlives an X session that is killed rather than ended -- a display-manager
  # restart while admin is logged in over SSH -- so the next session's start of it
  # is a no-op; restart is what binds the units to this X server.
  bspwmrc = pkgs.writeShellScript "kiosk-bspwmrc" ''
    bspc monitor -d ${lib.escapeShellArgs (map (page: page.name) cfg.pages)}

    bspc config border_width       0
    bspc config window_gap         0
    bspc config borderless_monocle true
    bspc config gapless_monocle    true
    # --kiosk asks for fullscreen, which would cover the tab bar. Refused, the
    # window stays tiled above the bar's strut, still without browser UI.
    bspc config ignore_ewmh_fullscreen all
    # Chromium asks to be activated when it starts, which would switch to its
    # page despite follow=off -- at login, or when a page in the background
    # restarts. Only the tab bar switches pages.
    bspc config ignore_ewmh_focus true

    ${lib.concatMapStrings (page: ''
      bspc desktop ${page.name} -l monocle
      bspc rule -a kiosk-${page.name} desktop=${page.name} follow=off
    '') cfg.pages}
    systemctl --user restart ${toString sessionUnits}
  '';

  # One Chromium process per page, each with its own profile: on a shared one, a
  # second `chromium` only hands its URL to the running instance and exits.
  browser =
    page:
    pkgs.writeShellApplication {
      name = "kiosk-browser-${page.name}";
      runtimeInputs = with pkgs; [
        chromium
        gnused
      ];
      text = ''
        profile="$HOME/.config/chromium-kiosk-${page.name}"

        # After a power cut Chromium offers to restore the last session in a bubble
        # over the page, which nobody can dismiss without a keyboard.
        prefs="$profile/Default/Preferences"
        if [ -f "$prefs" ]; then
          sed -i 's/"exited_cleanly":false/"exited_cleanly":true/; s/"exit_type":"[^"]*"/"exit_type":"Normal"/' "$prefs"
        fi

        # --class: the WM_CLASS bspwmrc's rule puts on this page's desktop.
        # --overscroll-history-navigation=0: a sideways swipe would otherwise go
        # back, off the page, with no address bar to return.
        # --force-renderer-accessibility: Chromium otherwise tells no one when a
        # text field gets the focus, and the on-screen keyboard would not open.
        # form-controls is the cheapest mode that does. Without the variable,
        # Chromium asks the accessibility bus once whether to report at all, and
        # never does if the bus is still starting, as it is at login.
        export ACCESSIBILITY_ENABLED=1
        exec chromium \
          --user-data-dir="$profile" \
          --class=kiosk-${page.name} \
          --kiosk \
          --no-first-run \
          --no-default-browser-check \
          --noerrdialogs \
          --password-store=basic \
          --overscroll-history-navigation=0 \
          --force-renderer-accessibility=form-controls \
          ${lib.escapeShellArg page.url}
      '';
    };

  # The active tab reloads its page by restarting the browser, which the profile
  # keeps logged in. Without a keyboard, that is the only way back from a page
  # that got stuck, say on a tab a link opened. --no-block: eww kills an onclick
  # command after 200ms, and Chromium takes longer than that to stop.
  tab = pkgs.writeShellApplication {
    name = "kiosk-tab";
    runtimeInputs = [ pkgs.bspwm ];
    text = ''
      if [ "$(bspc query -D -d focused --names)" = "$1" ]; then
        systemctl --user restart --no-block "kiosk-browser-$1.service"
      else
        bspc desktop -f "$1"
      fi
    '';
  };

  focusedDesktop = pkgs.writeShellApplication {
    name = "kiosk-focused-desktop";
    runtimeInputs = [ pkgs.bspwm ];
    text = ''
      bspc query -D -d focused --names
      bspc subscribe desktop_focus | while read -r _ _ desktop; do
        bspc query -D -d "$desktop" --names
      done
    '';
  };

  barHeight = 48;

  # The panel's resolution (xrandrHeads in hosts/homelab/default.nix). Onboard
  # takes its position from the top left corner only.
  screenWidth = 1920;
  screenHeight = 1080;

  # Five rows of 76px: large enough to hit with a finger, small enough to leave
  # the page usable above it.
  keyboardHeight = 380;

  # Onboard starts hidden and comes up when a text field gets the focus, or with
  # the bar's ⌨. The pages shrink to make room: bspwm keeps the bar's strut in the
  # monitor's padding, so the keyboard adds its height to that and takes it off
  # again, rather than setting a value. The trap does so however the unit ends.
  keyboard = pkgs.writeShellApplication {
    name = "kiosk-keyboard";
    runtimeInputs = with pkgs; [
      bspwm
      glib
      onboard
    ];
    text = ''
      pad() {
        bspc config -m focused bottom_padding \
          $(($(bspc config -m focused bottom_padding) + $1))
      }

      make_room() {
        shown=false
        trap 'if $shown; then pad -${toString keyboardHeight}; fi' EXIT
        while read -r line; do
          case $line in
            *"'Visible': <true>"*)
              $shown || pad ${toString keyboardHeight}
              shown=true
              ;;
            *"'Visible': <false>"*)
              if $shown; then pad -${toString keyboardHeight}; fi
              shown=false
              ;;
          esac
        done < <(gdbus monitor --session --dest org.onboard.Onboard \
          --object-path /org/onboard/Onboard/Keyboard)
      }

      make_room &
      exec onboard
    '';
  };

  # The strut is what keeps the tiled browsers above the bar, as on desktop01
  # (modules/home/eww).
  barConfig = pkgs.linkFarm "kiosk-bar" {
    "eww.yuck" = pkgs.writeText "eww.yuck" ''
      (deflisten desktop :initial "${(lib.head cfg.pages).name}"
        "${lib.getExe focusedDesktop}")

      (defwindow bar
        :monitor 0
        :stacking "fg"
        :windowtype "dock"
        :geometry (geometry :x "0%"
                            :y "0%"
                            :width "100%"
                            :height "${toString barHeight}px"
                            :anchor "bottom center")
        :reserve (struts :side "bottom" :distance "${toString barHeight}px")
        (box :orientation "h" :space-evenly false :spacing 0
          (box :class "tabs" :orientation "h" :space-evenly true :hexpand true :spacing 0
            ${
              lib.concatMapStrings (page: ''
                (button :class "tab ''${desktop == '${page.name}' ? 'active' : 'idle'}"
                        :onclick "${lib.getExe tab} ${page.name}"
                  ${builtins.toJSON page.label})
              '') cfg.pages
            })
          (button :class "keyboard" :width 160
                  :onclick "busctl --user call org.onboard.Onboard /org/onboard/Onboard/Keyboard org.onboard.Onboard.Keyboard ToggleVisible"
            "⌨")))
    '';

    "eww.scss" = pkgs.writeText "eww.scss" ''
      * {
        all: unset;
      }

      window {
        background-color: #000000;
        font-size: 20px;
      }

      .tab {
        color: #888888;
        border-top: 4px solid #000000;
      }

      .tab.active {
        color: #ffffff;
        font-weight: bold;
        border-top-color: #03a9f4;
      }

      .keyboard {
        color: #ffffff;
        font-size: 44px;
      }
    '';
  };

  bar = pkgs.writeShellApplication {
    name = "kiosk-bar";
    # bash for the daemon: eww runs a deflisten command with whatever `sh` is on
    # PATH, and a user unit's PATH has none, which leaves the tabs' highlight
    # stuck on the first page.
    runtimeInputs = with pkgs; [
      bash
      eww
    ];
    text = ''
      eww -c ${barConfig} daemon --no-daemonize &
      until eww -c ${barConfig} ping > /dev/null 2>&1; do
        sleep 0.2
      done
      eww -c ${barConfig} open bar
      wait
    '';
  };

  # Idle goes black through the gamma ramp, not DPMS: the panel cuts power to its
  # touch controller as soon as the HDMI signal stops, so no touch could wake it.
  # Only the presence sensor below can. The backlight stays lit.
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

  # The touch that brightens the panel also lands on the page.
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

  # Really switches the panel off while the presence sensor sees nobody. The
  # sensor repeats its state every 30s; without a message for 90s it, the network
  # or the broker is down, and the panel stays on so that touch works.
  #
  # Resetting the idle time on every ON keeps kiosk-idle from dimming in front of
  # someone, and undoes the dimming after a longer absence. Once the messages
  # stop, its timer runs again by itself.
  presence = pkgs.writeShellApplication {
    name = "kiosk-presence";
    runtimeInputs = with pkgs; [
      mosquitto
      xset
    ];
    text = ''
      panel=unknown
      power() {
        [ "$panel" != "$1" ] || return 0
        echo "Panel $1 ($2)"
        xset dpms force "$1"
        panel=$1
      }

      while true; do
        if read -r -t 90 state; then
          case $state in
            ON)
              power on "someone is there"
              xset s reset
              ;;
            OFF) power off "nobody is there" ;;
          esac
        else
          # Above 128 is the timeout, anything else the end of the loop below.
          [ $? -gt 128 ] || exit 1
          power on "no word from the sensor"
        fi
      done < <(
        # The options, password included, stay off the command line, which
        # Glances shows to the LAN on homelab.
        while true; do
          mosquitto_sub -o ${lib.escapeShellArg cfg.presence} || true
          sleep 5
        done
      )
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
  options.local.kiosk = {
    pages = lib.mkOption {
      type = lib.types.nonEmptyListOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              # It ends up in a desktop name, a unit name, a path and a shell line.
              type = lib.types.strMatching "[a-z0-9-]+";
              description = "Names the page's desktop, user unit, Chromium profile and window class.";
            };
            label = lib.mkOption {
              type = lib.types.str;
              description = "Text on the page's tab.";
            };
            url = lib.mkOption {
              type = lib.types.str;
              description = "What the page shows.";
            };
          };
        }
      );
      example = [
        {
          name = "homeassistant";
          label = "Home Assistant";
          url = "http://homeassistant.local:8123/dashboard-kiosk/0";
        }
      ];
      description = "Pages the kiosk display switches between with its tab bar. The first is shown when the session starts.";
    };

    presence = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/run/secrets/rendered/kiosk-presence";
      description = ''
        Path, on the host, of a mosquitto_sub options file that subscribes to a
        presence sensor publishing ON and OFF at least every 90 seconds. The
        panel is then switched off while nobody is there. The kiosk user must be
        able to read it.
      '';
    };
  };

  config = {
    services = {
      xserver = {
        enable = true;
        videoDrivers = [ "modesetting" ];
        # Onboard shows and types whatever layout X uses, and a plugged-in keyboard
        # types it too.
        xkb.layout = "de";

        # No DPMS and no screensaver blanking on a timer; kiosk-idle handles idle
        # instead. -dpms removes the extension altogether, and with it the
        # `xset dpms force` of kiosk-presence.
        displayManager.xserverArgs = [
          # Touch only, and every touch warps the pointer to where it lands.
          "-nocursor"
          "-s 0"
        ]
        ++ lib.optional (!hasPresence) "-dpms";
        serverFlagsSection = lib.mkIf hasPresence ''
          Option "StandbyTime" "0"
          Option "SuspendTime" "0"
          Option "OffTime" "0"
        '';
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

      # The accessibility bus, over which Chromium reports the focus to Onboard.
      gnome.at-spi2-core.enable = true;
    };

    # Locked, so that nothing changed at the panel outlives a deploy.
    programs.dconf.profiles.user.databases = [
      {
        lockAll = true;
        settings = {
          "org/onboard" = {
            schema-version = "2.3";
            use-system-defaults = false;
            layout = "Compact";
            theme = "Nightshade";
            # nixpkgs' defaults are Ubuntu's: its font, with its logo on the Win
            # key, and an offer to set up GNOME's lock screen.
            key-label-font = "DejaVu Sans";
            key-label-overrides = [ "LWIN:Win:super-group" ];
            xembed-onboard = false;
            show-status-icon = false;
          };
          # Not docked: Onboard would cover the bar, as bspwm publishes no work
          # area, and bspwm would keep its strut after it is hidden. force-to-top
          # makes it a window bspwm does not manage.
          "org/onboard/window" = {
            docking-enabled = false;
            force-to-top = true;
            window-handles = "";
          };
          "org/onboard/window/landscape" = lib.mapAttrs (_: lib.gvariant.mkInt32) {
            x = 0;
            y = screenHeight - barHeight - keyboardHeight;
            width = screenWidth;
            height = keyboardHeight;
          };
          "org/onboard/auto-show" = {
            enabled = true;
            reposition-method-floating = "none";
            # Typing on a plugged-in keyboard would keep it away for half an hour.
            hide-on-key-press = false;
            tablet-mode-detection-enabled = false;
          };
          # No settings window over the page. Its default for disable-keys, not
          # repeated here, is Ctrl+Alt+F1 to F12: a text console has no keyboard
          # to leave it with.
          "org/onboard/lockdown" = {
            disable-preferences = true;
            disable-quit = true;
            disable-touch-handles = true;
            disable-hover-click = true;
          };
          # Without it, Onboard asks in a dialog whether to turn it on.
          "org/gnome/desktop/interface".toolkit-accessibility = true;
        };
      }
    ];

    systemd.user.services =
      lib.listToAttrs (
        map (
          page:
          lib.nameValuePair "kiosk-browser-${page.name}" (
            sessionUnit "Kiosk page ${page.label}" (browser page)
          )
        ) cfg.pages
      )
      // {
        kiosk-bar = sessionUnit "Tab bar of the kiosk display" bar;
        kiosk-idle = sessionUnit "Dim the kiosk display to black when idle" idle;
        kiosk-keyboard = sessionUnit "On-screen keyboard of the kiosk display" keyboard;
      }
      // lib.optionalAttrs hasPresence {
        # ExecStopPost runs however the unit ends, so a crash never leaves the
        # panel off with nothing to wake it.
        kiosk-presence = lib.recursiveUpdate (sessionUnit "Switch the kiosk display by presence" presence) {
          serviceConfig.ExecStopPost = "-${lib.getExe pkgs.xset} dpms force on";
        };
      };
  };
}
