{ config, lib, pkgs, hostName, ... }:
let
  isOldLily = hostName == "oldLily";
  isPippi = hostName == "pippi";
  kittyFontSize = if isOldLily then 14 else 11;
  isLily = hostName == "lily";
  rightMonitorX = if isLily then "4096" else "4480";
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
        disable_loading_bar = true;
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
    configType = "hyprlang";
    enable = true;

    settings = {


      monitor = [
     # --- LAPTOP SCREENS (Center) ---
     "desc:BOE 0x0A15, 1920x1080@144, 2560x0, 1"
     "desc:China Star Optoelectronics Technology Co. Ltd MND508ZB1-1, 2880x1920@120, 2560x0, 1.875"

     # --- WORK MONITORS ---
     # Right Monitor
     "desc:ASUSTek COMPUTER INC VG32VQ1B RCLMTF029491, 2560x1440@60, ${rightMonitorX}x0, 1"
     # Left Monitor
     "desc:ASUSTek COMPUTER INC ASUS VG32VQ1B 0x0000F8B4, 2560x1440@60, 0x0, 1"

     # --- HOME MONITORS (Kept from your original config) ---
     "desc:ASUSTek COMPUTER INC ASUS VG32VQ1B 0x0004F2A8, 2560x1440@60, 0x0, 1"
     "desc:Samsung Electric Company C32H71x HTPJ500129, 2560x1440@60, ${rightMonitorX}x0, 1"

     # --- FALLBACK ---
     ", preferred, auto, 1"
      ];


      # monitor = [
      #   # --- LAPTOP SCREEN (Center) ---
      #   "desc:BOE 0x0A15, 1920x1080@144, 2560x0, 1"

      #   # --- WORK MONITORS ---
      #   # Right Monitor
      #   "desc:ASUSTek COMPUTER INC VG32VQ1B RCLMTF029491, 2560x1440@60, 4480x0, 1"
      #   # Left Monitor
      #   "desc:ASUSTek COMPUTER INC ASUS VG32VQ1B 0x0000F8B4, 2560x1440@60, 0x0, 1"

      #   # --- HOME MONITORS (Kept from your original config) ---
      #   "desc:ASUSTek COMPUTER INC ASUS VG32VQ1B 0x0004F2A8, 2560x1440@60, 0x0, 1"
      #   "desc:Samsung Electric Company C32H71x HTPJ500129, 2560x1440@60, 4480x0, 1"

      #   # --- FALLBACK ---
      #   ", preferred, auto, 1"
      # ];

      exec-once = [
        "mako"
        "${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1"
        "nm-applet --indicator"
        "blueman-applet"
      ];

      env = [
        "XDG_CURRENT_DESKTOP,Hyprland"
         "XDG_SESSION_TYPE,wayland"
        "XDG_SESSION_DESKTOP,Hyprland"
        "XCURSOR_THEME,Bibata-Modern-Ice"
        "XCURSOR_SIZE,24"
        "GTK_THEME,adw-gtk3-dark"
      ] ++ lib.optionals isPippi [
        "LIBVA_DRIVER_NAME,nvidia"
        "GBM_BACKEND,nvidia-drm"
        "__GLX_VENDOR_LIBRARY_NAME,nvidia"
      ];

      cursor = {
        no_hardware_cursors = true;
      };

    };
  };
}
