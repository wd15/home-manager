{ config, lib, pkgs, hostName, ... }:

let
  isOldLily = hostName == "oldLily";
  isPippi = hostName == "pippi";
  kittyFontSize = if isOldLily then 14 else 11;
  isLily = hostName == "lily";
  rightMonitorX = if isLily then "4096" else "4480";
  nvidiaEnv = lib.optionalString isPippi ''
    hl.env("LIBVA_DRIVER_NAME", "nvidia")
    hl.env("GBM_BACKEND", "nvidia-drm")
    hl.env("__GLX_VENDOR_LIBRARY_NAME", "nvidia")
  '';
in
{
  imports = [
    ./waybar.nix
    ./wofi.nix
    ./gtk.nix
    ./keybindings.nix
    ./hypridle.nix
    ./browsers.nix
    ./workspace-icons.nix
  ];

  systemd.user.services.blueman-manager = {
    Unit = {
      Description = "Bluetooth Manager";
    };
    Service = {
      Type = "dbus";
      BusName = "org.blueman.Manager";
      ExecStart = "${pkgs.blueman}/bin/blueman-manager";
    };
  };

  fonts.fontconfig.enable = true;

  home.packages = with pkgs; [
#    kitty
    brightnessctl
    nwg-displays
    pavucontrol
    networkmanagerapplet
    blueman
    font-awesome
    xdg-utils
    polkit_gnome
    nerd-fonts.jetbrains-mono
    xdg-desktop-portal-gtk
    hypridle
  ];

  programs.kitty = {
     # font_si = "16.0"; # The default is usually 11.
    enable = true;
    font = {
      name = "monospace"; # Or specify your preferred font, e.g., "FiraCode Nerd Font"
      size = kittyFontSize;
    };
  };

  programs.hyprlock = {
    enable = true;
    settings = {
      general = {
        hide_cursor = true;
      };
      background = [
        {
          path = "/home/wd15/.config/wallpaper.jpg";
          blur_passes = 0;
          blur_size = 0;
        }
      ];
      input-field = [
        {
          size = "250, 50";
          position = "0, -20";
          monitor = "";
          dots_center = true;
          fade_on_empty = false;
          outline_thickness = 2;
          placeholder_text = "Input Password...";
        }
      ];
    };
  };

  services.mako = {
    enable = true;
    settings = {
      "default-timeout" = 5000;
      "max-visible" = 5;
      sort = "-time";
      "on-button-left" = "dismiss";
    };
  };

  services.hyprpaper = {
    enable = true;
    settings = {
      splash = false;
      wallpaper = [
        {
          monitor = "";
          path = "/home/wd15/.config/wallpaper.jpg";
        }
      ];
    };
  };


wayland.windowManager.hyprland = {
    configType = "lua";
    enable = true;

    extraConfig = ''
      -- Monitors
      hl.monitor({ output = "desc:BOE 0x0A15", mode = "1920x1080@144", position = "2560x0", scale = 1 })
      hl.monitor({ output = "desc:China Star Optoelectronics Technology Co. Ltd MND508ZB1-1", mode = "2880x1920@120", position = "2560x0", scale = 1.875 })

      -- Work monitors
      hl.monitor({ output = "desc:ASUSTek COMPUTER INC VG32VQ1B RCLMTF029491", mode = "2560x1440@60", position = "${rightMonitorX}x0", scale = 1 })
      hl.monitor({ output = "desc:ASUSTek COMPUTER INC ASUS VG32VQ1B 0x0000F8B4", mode = "2560x1440@60", position = "0x0", scale = 1 })

      -- Home monitors
      hl.monitor({ output = "desc:ASUSTek COMPUTER INC ASUS VG32VQ1B 0x0004F2A8", mode = "2560x1440@60", position = "0x0", scale = 1 })
      hl.monitor({ output = "desc:Samsung Electric Company C32H71x HTPJ500129", mode = "2560x1440@60", position = "${rightMonitorX}x0", scale = 1 })

      -- Fallback
      hl.monitor({ output = "", mode = "preferred", position = "auto", scale = 1 })

      -- Autostart
      hl.on("hyprland.start", function()
        hl.exec_cmd("mako")
        hl.exec_cmd("${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1")
        hl.exec_cmd("nm-applet --indicator")
        hl.exec_cmd("blueman-applet")
      end)

      -- Environment variables
      hl.env("XDG_CURRENT_DESKTOP", "Hyprland")
      hl.env("XDG_SESSION_TYPE", "wayland")
      hl.env("XDG_SESSION_DESKTOP", "Hyprland")
      hl.env("XCURSOR_THEME", "Bibata-Modern-Ice")
      hl.env("XCURSOR_SIZE", "24")
      hl.env("GTK_THEME", "adw-gtk3-dark")
      ${nvidiaEnv}

      -- General settings
      hl.config({
        cursor = {
          no_hardware_cursors = 2,
        },
      })
    '';
  };
}
