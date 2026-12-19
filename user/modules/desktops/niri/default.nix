{
  pkgs,
  lib,
  config,
  extraConfig,
  flakeInputs,
  ...
}@args:
let
  scripts = import ../../scripts/packages.nix args;

  noctaliaCmd = lib.getExe config.programs.noctalia.package;
  niriCmd = lib.getExe pkgs.niri;
  displayMode = import ./display-mode.nix { inherit pkgs; };
  brightnessctl = lib.getExe pkgs.brightnessctl;
  systemctl = lib.getExe' pkgs.systemd "systemctl";

  noctaliaMsg =
    args:
    [
      noctaliaCmd
      "msg"
    ]
    ++ args;
in
{
  imports = [
    flakeInputs.niri.homeModules.niri
    ../../applications/noctalia.nix

    ../../applications/rofi.nix
    # ../../applications/pcmanfm.nix
    ../../applications/nemo.nix
    # ../../services/dunst.nix
    ../../services/gammastep.nix
    ../../services/kdeconnect.nix
    ../../services/lxqt-policykit.nix
    ../../services/nm-applet.nix
    ../../services/playerctld.nix
    ../../services/udiskie.nix
  ];

  services.swayidle = {
    enable = true;
    extraArgs = [ "-d" ];
    timeouts =
      let
        stayAwakeGuard = lib.optionalString (extraConfig.hostname == "portatilo") ''
          ${lib.getExe scripts.stay-awake} status && exit 0
        '';

        dim-screen = timeout: {
          inherit timeout;
          command = "${pkgs.writeShellScript "dim-screen"
            # sh
            ''
              ${stayAwakeGuard}${brightnessctl} --save && ${brightnessctl} set 25%
            ''
          }";
          resumeCommand = "${pkgs.writeShellScript "restore-screen"
            # sh
            ''
              ${stayAwakeGuard}${brightnessctl} --restore
            ''
          }";
        };
        power-off-screen = timeout: outputs: {
          inherit timeout;
          command = "${pkgs.writeShellScript "power-off-screen" (
            # sh
            ''
              ${stayAwakeGuard}${noctaliaCmd} msg session lock &&
            ''
            + (lib.strings.concatMapStringsSep " && " (output: "${niriCmd} msg output ${output} off") outputs)
          )}";
          resumeCommand = "${pkgs.writeShellScript "power-on-screen" (
            # sh
            "${stayAwakeGuard}"
            + (lib.strings.concatMapStringsSep " && " (output: "${niriCmd} msg output ${output} on") outputs)
          )}";

        };

        suspend-if-not-powered = timeout: {
          inherit timeout;
          command = "${pkgs.writeShellScript "suspend-if-not-powered"
            # sh
            ''
              ${stayAwakeGuard}[ "$(cat /sys/class/power_supply/AC*/online 2>/dev/null)" = 0 ] &&
                ${noctaliaCmd} msg session lock-and-suspend
            ''
          }";
        };
      in

      if (extraConfig.hostname == "portatilo") then
        [
          (dim-screen (2 * 60))
          (power-off-screen (3 * 60) [ "eDP-1" ])
          (suspend-if-not-powered (10 * 60))
        ]
      else if (extraConfig.hostname == "computerone") then
        [
          (power-off-screen (10 * 60) [
            "DP-1"
            "DP-2"
          ])
        ]
      else
        [ ];
  };

  # Stay-awake mode only needs the lid-switch inhibitor on the laptop. The unit
  # is not enabled at login: stay-awake mode is off until Mod+Shift+I or the bar
  # button starts it, and it is gone again after logout.
  systemd.user.services.stay-awake = lib.mkIf (extraConfig.hostname == "portatilo") {
    Unit = {
      Description = "Hold a logind lid-switch inhibitor for stay-awake mode";
    };
    Service = {
      ExecStart = "${lib.getExe' pkgs.systemd "systemd-inhibit"} --what=handle-lid-switch --mode=block --who=stay-awake --why=stay-awake ${lib.getExe' pkgs.coreutils "sleep"} infinity";
      ExecStartPost = "-${noctaliaCmd} msg caffeine-enable";
      ExecStopPost = "-${noctaliaCmd} msg caffeine-disable";
      Restart = "no";
    };
  };

  programs.niri = {
    enable = true;
    package = pkgs.niri;

    settings = {
      prefer-no-csd = true;
      binds = {
        "Mod+Shift+Slash".action.show-hotkey-overlay = { };

        "Mod+Return".action.spawn = "kitty";
        "Mod+Shift+Return".action.spawn = noctaliaMsg [
          "panel-toggle"
          "launcher"
        ];
        "Mod+Period".action.spawn = noctaliaMsg [
          "panel-toggle"
          "launcher"
          "/emo"
        ];
        "Mod+V".action.spawn = noctaliaMsg [
          "panel-toggle"
          "clipboard"
        ];

        "Mod+B".action.spawn = "firefox";
        "Mod+C".action.spawn = lib.getExe pkgs.qalculate-gtk;
        "Mod+E".action.spawn = "nemo";
        "Mod+D".action.spawn = lib.getExe scripts.open-document;
        "Mod+Y".action.spawn = lib.getExe scripts.mpv-url;

        "Mod+Shift+I" = lib.mkIf (extraConfig.hostname == "portatilo") {
          repeat = false;
          hotkey-overlay.title = "Toggle stay awake (disable idle and lid suspend)";
          action.spawn = [
            (lib.getExe scripts.stay-awake)
            "toggle"
          ];
        };

        "Mod+Shift+L".action.spawn = noctaliaMsg [
          "session"
          "lock"
        ];
        "Mod+Q".action.spawn = noctaliaMsg [
          "panel-toggle"
          "session"
        ];

        # Volume
        "XF86AudioRaiseVolume" = {
          allow-when-locked = true;
          action.spawn-sh = "wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.05+ -l 1.0";
        };

        "XF86AudioLowerVolume" = {
          allow-when-locked = true;
          action.spawn-sh = "wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.05-";
        };

        "XF86AudioMute" = {
          allow-when-locked = true;
          action.spawn-sh = "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle";
        };

        "XF86AudioMicMute" = {
          allow-when-locked = true;
          action.spawn-sh = "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle";
        };

        # Media
        "XF86AudioPlay".action.spawn = [
          "playerctl"
          "-p"
          "spotify,%any"
          "play-pause"
        ];
        "XF86AudioStop".action.spawn = [
          "playerctl"
          "-p"
          "spotify,%any"
          "stop"
        ];
        "XF86AudioPrev".action.spawn = [
          "playerctl"
          "-p"
          "spotify,%any"
          "previous"
        ];
        "XF86AudioNext".action.spawn = [
          "playerctl"
          "-p"
          "spotify,%any"
          "next"
        ];

        # Brightness
        "XF86MonBrightnessUp" = {
          allow-when-locked = true;
          action.spawn = [
            "brightnessctl"
            "--class=backlight"
            "set"
            "+5%"
          ];
        };

        "XF86MonBrightnessDown" = {
          allow-when-locked = true;
          action.spawn = [
            "brightnessctl"
            "--class=backlight"
            "set"
            "5%-"
          ];
        };

        # Overview / window management
        "Mod+O" = {
          repeat = false;
          action.toggle-overview = { };
        };

        "Mod+Shift+C" = {
          repeat = false;
          action.close-window = { };
        };

        # Focus
        "Mod+J".action.focus-window-down-or-column-right = { };
        "Mod+K".action.focus-window-up-or-column-left = { };

        "Mod+WheelScrollUp".action.focus-window-up-or-column-left = { };
        "Mod+WheelScrollDown".action.focus-window-down-or-column-right = { };

        "Mod+Comma".action.focus-monitor-next = { };
        "Mod+Ctrl+Comma".action.move-window-to-monitor-next = { };

        # Move
        "Mod+Ctrl+H".action.move-column-left = { };
        "Mod+Ctrl+J".action.move-window-down = { };
        "Mod+Ctrl+K".action.move-window-up = { };
        "Mod+Ctrl+L".action.move-column-right = { };

        # Workspaces
        "Mod+Page_Up".action.focus-workspace-up = { };
        "Mod+Page_Down".action.focus-workspace-down = { };

        "Mod+Shift+WheelScrollUp".action.focus-workspace-up = { };
        "Mod+Shift+WheelScrollDown".action.focus-workspace-down = { };

        "Mod+N".action.focus-workspace-down = { };
        "Mod+P".action.focus-workspace-up = { };
        "Mod+Shift+P" = lib.mkIf (extraConfig.hostname == "portatilo") {
          repeat = false;
          hotkey-overlay.title = "Choose display mode";
          action.spawn = lib.getExe displayMode;
        };
        "Mod+Shift+J".action.focus-workspace-down = { };
        "Mod+Shift+K".action.focus-workspace-up = { };

        # Width-height adjustments
        "Mod+Minus".action.set-column-width = "-10%";
        "Mod+Equal".action.set-column-width = "+10%";

        "Mod+Shift+Minus".action.set-window-height = "-10%";
        "Mod+Shift+Equal".action.set-window-height = "+10%";

        # Floating
        "Mod+F".action.toggle-window-floating = { };
        # "Mod+Shift+V".action.switch-focus-between-floating-and-tiling = { };

        # Layout tweaks
        "Mod+M".action.maximize-column = { };
        "Mod+Shift+M".action.fullscreen-window = { };
        # "Mod+M".action.maximize-window-to-edges = { };

        # "Mod+C".action.center-column = { };
        # "Mod+Ctrl+C".action.center-visible-columns = { };
        "Mod+Space".action.switch-preset-column-width = { };

        # Screenshots
        "Print".action.screenshot = { };
        "Ctrl+Print".action.screenshot-screen = { };
        "Ctrl+Shift+Print".action.screenshot-window = { };

        # Keyboard inhibitor escape
        "Mod+Escape" = {
          allow-inhibiting = false;
          action.toggle-keyboard-shortcuts-inhibit = { };
        };

        # Quit
        "Mod+Shift+Q".action.quit = { };
        "Ctrl+Alt+Delete".action.quit = { };
      };

      input = {
        keyboard = {
          numlock = true;
          xkb.layout = "us(intl),it";
        };

        touchpad = {
          click-method = "clickfinger";
          natural-scroll = true;
          scroll-method = "two-finger";
          tap = true;
          tap-button-map = "left-right-middle";
          accel-speed = if (extraConfig.hostname == "computerone") then 0.6 else 0;
        };

        focus-follows-mouse.enable = true;
        warp-mouse-to-focus = {
          enable = true;
          mode = "center-xy";
        };
      };

      outputs =
        if extraConfig.hostname == "computerone" then
          lib.mapAttrs
            (
              _: m:
              {
                mode = {
                  inherit (m) width height refresh;
                };
                position = {
                  inherit (m) x y;
                };
              }
              // lib.optionalAttrs (m.rotation != 0) {
                transform.rotation = m.rotation;
              }
            )
            (import ../../../../system/hosts/computerone/monitors.nix { inherit (extraConfig) rotateMonitor; })
        else
          { };

      layout = {
        gaps = 8;
        focus-ring = {
          enable = true;
          width = 1;
          active.color = "#FFFFFF";
          inactive = null;
          urgent.color = "#FF0000";
        };

        shadow.enable = true;

        preset-column-widths = [
          { proportion = 1. / 3.; }
          { proportion = 1. / 2.; }
          { proportion = 2. / 3.; }
          { proportion = 1.; }
        ];

        preset-window-heights = [
          { proportion = 1. / 3.; }
          { proportion = 1. / 2.; }
          { proportion = 2. / 3.; }
          { proportion = 1.; }
        ];

      };

      environment = {
        QT_QPA_PLATFORM = "wayland";
        MOZ_ENABLE_WAYLAND = "1";
        NIXOS_OZONE_WL = "1";
      };

      xwayland-satellite = {
        enable = true;
        path = lib.getExe pkgs.xwayland-satellite;
      };

      debug.honor-xdg-activation-with-invalid-serial = true;

      screenshot-path = "~/Pictures/Screenshots/%Y-%m-%d_%H-%M-%S.png";

      window-rules = [
        {
          matches = [ { title = "^niri-display-mirror$"; } ];
          open-focused = false;
        }
        {
          default-column-width = {
            proportion = 2. / 3.;
          };

          background-effect = {
            blur = true;
            xray = false;
          };

          clip-to-geometry = true;
          geometry-corner-radius =
            let
              radius = 8.0;
            in
            {
              bottom-left = radius;
              bottom-right = radius;
              top-left = radius;
              top-right = radius;
            };
        }
        {
          matches = [
            { app-id = "org.keepassxc.KeePassXC"; }
            { app-id = "qalculate-gtk"; }
          ];
          open-floating = true;
          open-focused = true;
        }
        {
          matches = [
            { app-id = "dev.noctalia.Noctalia"; }
          ];
          open-floating = true;
          default-column-width = {
            fixed = 1080;
          };
          default-window-height = {
            fixed = 920;
          };
        }

      ];

      layer-rules = [
        {
          matches = [
            { namespace = "^noctalia-(bar-.+|notification|dock|panel|attached-panel|osd)$"; }
          ];
          background-effect = {
            xray = false;
          };
        }
      ];

      spawn-at-startup = [
        {
          command = [
            systemctl
            "--user"
            "start"
            "noctalia.service"
          ];
        }
      ];

      hotkey-overlay.skip-at-startup = true;
    };
  };
}
