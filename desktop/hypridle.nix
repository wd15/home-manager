{ config, pkgs, ... }:

{
  services.hypridle = {
    enable = true;
    settings = {
      general = {
        # Point directly to your custom Ubuntu-native binary
        lock_cmd = "pidof hyprlock || smart-lock";
        before_sleep_cmd = "loginctl lock-session";                      # Lock before the laptop suspends
        after_sleep_cmd = "hyprctl dispatch 'hl.dsp.dpms({ action = \"on\" })'";
      };

      listener = [
        # --- Screen Off (10 Minutes) ---
        {
          timeout = 600;
          on-timeout = "hyprctl dispatch 'hl.dsp.dpms({ action = \"off\" })'";
          on-resume = "hyprctl dispatch 'hl.dsp.dpms({ action = \"on\" })'";
        }

        # --- Lock Session (10 Minutes) ---
        {
          timeout = 600;
          on-timeout = "loginctl lock-session";                          # Fire the custom lock_cmd
        }
      ];
    };
  };
}
