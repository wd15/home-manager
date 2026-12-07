{ config, pkgs, ... }:

{
  wayland.windowManager.hyprland.extraConfig = ''
    -- Keyboard & touchpad options
    hl.config({
      input = {
        kb_options = "ctrl:nocaps",
        touchpad = {
          clickfinger_behavior = true,
          tap_to_click = true,
        },
      },
    })

    local mod = "SUPER"

    -- Hardware controls (volume & brightness)
    hl.bind("XF86AudioRaiseVolume", hl.dsp.exec_cmd("wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ 5%+"), { locked = true, repeating = true })
    hl.bind("XF86AudioLowerVolume", hl.dsp.exec_cmd("wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-"), { locked = true, repeating = true })
    hl.bind("XF86AudioMute", hl.dsp.exec_cmd("wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"), { locked = true, repeating = true })
    hl.bind("XF86MonBrightnessUp", hl.dsp.exec_cmd("brightnessctl set 5%+"), { locked = true, repeating = true })
    hl.bind("XF86MonBrightnessDown", hl.dsp.exec_cmd("brightnessctl set 5%-"), { locked = true, repeating = true })

    -- Basic essentials
    hl.bind(mod .. " + Return", hl.dsp.exec_cmd("kitty"))
    hl.bind(mod .. " + D", hl.dsp.exec_cmd("wofi --show drun"))
    hl.bind(mod .. " + Q", hl.dsp.window.close())
    hl.bind(mod .. " + SHIFT + E", hl.dsp.exit())
    hl.bind(mod .. " + E", hl.dsp.exec_cmd("emacsclient -c -a 'emacs'"))

    -- Reload Waybar & Hyprpaper safely
    hl.bind(mod .. " + SHIFT + W", hl.dsp.exec_cmd("pkill -f waybar; systemctl --user restart waybar && systemctl --user restart hyprpaper"))

    -- Focus & window movement (Vim keys)
    for dir, key in pairs({ left = "H", right = "L", up = "K", down = "J" }) do
      hl.bind(mod .. " + " .. key, hl.dsp.focus({ direction = dir }))
      hl.bind(mod .. " + SHIFT + " .. key, hl.dsp.window.move({ direction = dir }))
    end

    -- Focus & window movement (Arrow keys)
    for dir, key in pairs({ left = "Left", right = "Right", up = "Up", down = "Down" }) do
      hl.bind(mod .. " + " .. key, hl.dsp.focus({ direction = dir }))
      hl.bind(mod .. " + SHIFT + " .. key, hl.dsp.window.move({ direction = dir }))
    end

    -- Workspace navigation (1-9 & empty)
    for i = 1, 9 do
      hl.bind(mod .. " + " .. i, hl.dsp.focus({ workspace = i }))
      hl.bind(mod .. " + SHIFT + " .. i, hl.dsp.window.move({ workspace = i }))
    end
    hl.bind(mod .. " + grave", hl.dsp.focus({ workspace = "empty" }))
    hl.bind(mod .. " + SHIFT + grave", hl.dsp.window.move({ workspace = "empty" }))

    -- Lock screen
    hl.bind(mod .. " + escape", hl.dsp.exec_cmd("smart-lock"))

    -- Projector controls
    hl.bind(mod .. " + P", function()
      hl.monitor({ output = "", mode = "1920x1080@60", position = "auto", scale = 1, mirror = "eDP-1" })
    end)
    hl.bind(mod .. " + SHIFT + P", function()
      hl.monitor({ output = "", mode = "1920x1080@60", position = "auto", scale = 1 })
    end)

    -- Screenshots
    hl.bind(mod .. " + SHIFT + S", hl.dsp.exec_cmd("grimblast copysave area"))
    hl.bind("Print", hl.dsp.exec_cmd("grimblast copysave area"))
  '';
}
