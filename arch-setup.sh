#!/usr/bin/env bash
# =============================================================================
#  arch-setup.sh  —  "Seven Seas" Arch setup for Ernie
#
#  Hyprland (Lua config, 0.55+) with an original purple / gold / turquoise
#  theme, basic apps, dev tools, and hardening:
#    Btrfs snapshots (snapper + snap-pac), nftables firewall, AppArmor,
#    sysctl hardening, linux-hardened kernel, Secure Boot with sbctl.
#
#  RUN IT AFTER a fresh base install (archinstall is fine). Best choices there:
#    - Filesystem: Btrfs (default subvolumes)   -> needed for snapshots
#    - Disk encryption: ON (LUKS)
#    - Bootloader: systemd-boot                 -> fully automated here
#    - Audio: pipewire,  Network: NetworkManager
#    - Profile: minimal (no desktop)
#
#  Usage (as your normal user, NOT root):
#    chmod +x arch-setup.sh
#    ./arch-setup.sh              # everything
#    ./arch-setup.sh desktop      # just one part. Parts:
#        update snapshots desktop apps dev firewall sysctl hardened apparmor
#        fingerprint secureboot   (and 'theme' to only rewrite the look)
#
#  Every system file it replaces is backed up next to the original as
#  <file>.bak.<timestamp>. Full log goes to ~/arch-setup.log
# =============================================================================
set -Eeuo pipefail

LOG="$HOME/arch-setup.log"
STAMP="$(date +%Y%m%d-%H%M%S)"
NOTES=()   # things to tell you at the end

# ---------- pretty output ----------------------------------------------------
info() { printf '\n\e[1;33m==> %s\e[0m\n' "$*"; }
ok()   { printf '\e[1;36m  ✓ %s\e[0m\n' "$*"; }
warn() { printf '\e[1;31m  ! %s\e[0m\n' "$*"; }
note() { NOTES+=("$*"); }
die()  { warn "$*"; exit 1; }
trap 'warn "Failed on line $LINENO. Check $LOG"' ERR

# ---------- helpers ----------------------------------------------------------
# Install only packages that exist in the repos; warn about the rest.
pkg() {
  local have=() missing=() p
  for p in "$@"; do
    if pacman -Si "$p" &>/dev/null || pacman -Qi "$p" &>/dev/null; then
      have+=("$p")
    else
      missing+=("$p")
    fi
  done
  ((${#missing[@]})) && warn "Not in repos, skipped: ${missing[*]}"
  ((${#have[@]})) && sudo pacman -S --needed --noconfirm "${have[@]}"
  return 0
}
has_pkg() { pacman -Qi "$1" &>/dev/null; }

# Write a file in your home folder from stdin (backs up an existing one).
put() {
  local dest="$1"
  mkdir -p "$(dirname "$dest")"
  [[ -e $dest ]] && cp -a "$dest" "$dest.bak.$STAMP"
  cat >"$dest"
}

# Same, for system files (needs root).
put_root() {
  local dest="$1"
  sudo mkdir -p "$(dirname "$dest")"
  sudo test -e "$dest" && sudo cp -a "$dest" "$dest.bak.$STAMP"
  sudo tee "$dest" >/dev/null
}

enable_svc() { sudo systemctl enable "$@" && ok "enabled: $*"; }

# grub | systemd-boot | uki | unknown
detect_bootloader() {
  if [[ -f /etc/default/grub ]] && sudo test -d /boot/grub; then
    echo grub; return
  fi
  if sudo bootctl is-installed &>/dev/null; then
    local dir
    dir="$(sudo bootctl --print-boot-path 2>/dev/null)/loader/entries"
    if [[ -n "$(sudo find "$dir" -maxdepth 1 -name '*.conf' 2>/dev/null)" ]]; then
      echo systemd-boot; return
    fi
    [[ -f /etc/kernel/cmdline ]] && { echo uki; return; }
    echo systemd-boot; return
  fi
  echo unknown
}

# add_kernel_param "key=value"  -> adds or replaces it on every boot entry
add_kernel_param() {
  local param="$1" key="${1%%=*}" bl
  bl="$(detect_bootloader)"
  case "$bl" in
    systemd-boot)
      local dir f
      dir="$(sudo bootctl --print-boot-path)/loader/entries"
      while IFS= read -r f; do
        if sudo grep -qE "^options.* $key=" "$f"; then
          sudo sed -i -E "/^options/ s# $key=[^ ]*# $param#" "$f"
        else
          sudo sed -i "/^options/ s#\$# $param#" "$f"
        fi
        ok "kernel param in $(basename "$f")"
      done < <(sudo find "$dir" -maxdepth 1 -name '*.conf')
      ;;
    grub)
      sudo cp -a /etc/default/grub "/etc/default/grub.bak.$STAMP"
      if grep -qE "^GRUB_CMDLINE_LINUX_DEFAULT=.*[\" ]$key=" /etc/default/grub; then
        sudo sed -i -E "/^GRUB_CMDLINE_LINUX_DEFAULT=/ s#$key=[^ \"]*#$param#" /etc/default/grub
      else
        sudo sed -i -E "s#^(GRUB_CMDLINE_LINUX_DEFAULT=\"[^\"]*)\"#\1 $param\"#" /etc/default/grub
      fi
      sudo grub-mkconfig -o /boot/grub/grub.cfg
      ok "kernel param added to GRUB"
      ;;
    uki)
      sudo cp -a /etc/kernel/cmdline "/etc/kernel/cmdline.bak.$STAMP"
      if grep -q " $key=\|^$key=" /etc/kernel/cmdline; then
        sudo sed -i -E "s#(^| )$key=[^ ]*#\1$param#" /etc/kernel/cmdline
      else
        sudo sed -i "s#\$# $param#" /etc/kernel/cmdline
      fi
      sudo mkinitcpio -P
      ok "kernel param added to /etc/kernel/cmdline"
      ;;
    *)
      warn "Unknown bootloader. Add this kernel parameter yourself: $param"
      note "Add kernel parameter by hand: $param"
      ;;
  esac
}

# =============================================================================
#  0. PREFLIGHT
# =============================================================================
preflight() {
  [[ $EUID -ne 0 ]] || die "Run as your normal user (it uses sudo), not as root."
  [[ -f /etc/arch-release ]] || die "This is not Arch Linux."
  command -v sudo >/dev/null || die "sudo is missing. Install it and add yourself to wheel first."
  curl -sfI --max-time 8 https://archlinux.org >/dev/null || die "No internet. Connect first (nmtui or iwctl)."
  info "Asking for sudo once (kept alive while the script runs)"
  sudo -v
  while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done 2>/dev/null &
}

# =============================================================================
#  1. UPDATE + BASE
# =============================================================================
do_update() {
  info "Updating the system"
  sudo pacman -Syu --noconfirm
  local ucode=intel-ucode
  grep -q AuthenticAMD /proc/cpuinfo && ucode=amd-ucode
  # AMD GPU: mesa covers OpenGL + video decode, vulkan-radeon adds Vulkan
  pkg base-devel git "$ucode" mesa vulkan-radeon linux-firmware
}

# =============================================================================
#  2. BTRFS SNAPSHOTS  (done early, so every later install gets snapshotted)
# =============================================================================
do_snapshots() {
  info "Btrfs snapshots (snapper + snap-pac)"
  if [[ "$(findmnt -no FSTYPE /)" != btrfs ]]; then
    warn "Root is not Btrfs. Skipping snapshots."
    note "No snapshots: root isn't Btrfs. Pick Btrfs in archinstall next time."
    return 0
  fi
  pkg snapper snap-pac

  if ! sudo test -f /etc/snapper/configs/root; then
    # archinstall mounts a @.snapshots subvolume at /.snapshots, and snapper
    # wants to create its own. Classic fix: unmount, let snapper create its
    # config, delete snapper's subvolume, then mount ours back.
    local had_mount=0
    if mountpoint -q /.snapshots; then sudo umount /.snapshots; had_mount=1; fi
    [[ -d /.snapshots ]] && sudo rmdir /.snapshots
    sudo snapper -c root create-config /
    if ((had_mount)); then
      sudo btrfs subvolume delete /.snapshots
      sudo mkdir /.snapshots
      sudo mount -a
    fi
    sudo chmod 750 /.snapshots
    ok "snapper config created"
  else
    ok "snapper root config already exists"
  fi

  # Keep a sane number of snapshots so the disk doesn't fill up
  sudo snapper -c root set-config \
    TIMELINE_CREATE=yes TIMELINE_LIMIT_HOURLY=5 TIMELINE_LIMIT_DAILY=7 \
    TIMELINE_LIMIT_WEEKLY=2 TIMELINE_LIMIT_MONTHLY=0 TIMELINE_LIMIT_YEARLY=0 \
    NUMBER_LIMIT=10 NUMBER_LIMIT_IMPORTANT=5
  enable_svc --now snapper-timeline.timer snapper-cleanup.timer

  if [[ "$(detect_bootloader)" == grub ]]; then
    # Adds your snapshots to the GRUB menu, so you can boot into an old one
    pkg grub-btrfs inotify-tools
    enable_svc --now grub-btrfsd
    sudo grub-mkconfig -o /boot/grub/grub.cfg
  fi

  sudo snapper -c root create -d "before arch-setup" --cleanup-algorithm number
  ok "first snapshot taken"
  note "Snapshots: every pacman run makes a pre/post pair. Undo a bad update with:  sudo snapper list  then  sudo snapper -c root undochange PRE..POST"
}

# =============================================================================
#  3. DESKTOP  (Hyprland + theme)
# =============================================================================
do_desktop() {
  info "Installing Hyprland desktop"
  pkg hyprland xdg-desktop-portal-hyprland xdg-desktop-portal-gtk uwsm \
      hyprlock hypridle hyprpolkitagent \
      waybar wofi mako swaybg kitty \
      greetd greetd-tuigreet \
      pipewire pipewire-pulse pipewire-alsa pipewire-jack wireplumber pavucontrol \
      brightnessctl playerctl grim slurp wl-clipboard \
      networkmanager network-manager-applet bluez bluez-utils blueman \
      ttf-jetbrains-mono-nerd noto-fonts noto-fonts-emoji papirus-icon-theme \
      qt5-wayland qt6-wayland imagemagick

  write_theme

  # --- network: only turn on NetworkManager if nothing else is managing it
  local other=0 s
  for s in systemd-networkd iwd dhcpcd connman; do
    systemctl is-enabled --quiet "$s" 2>/dev/null && other=1
  done
  if systemctl is-enabled --quiet NetworkManager 2>/dev/null; then
    ok "NetworkManager already on"
  elif ((other)); then
    note "Another network service is enabled, so NetworkManager was NOT turned on. The tray applet needs NetworkManager."
  else
    enable_svc NetworkManager
  fi

  # --- login screen: greetd + tuigreet (tiny text greeter)
  local launch="Hyprland"
  command -v start-hyprland >/dev/null && launch="start-hyprland"
  command -v uwsm >/dev/null && launch="uwsm start hyprland.desktop"
  put_root /etc/greetd/config.toml <<EOF
[terminal]
vt = 1

[default_session]
command = "tuigreet --time --remember --remember-session --asterisks --greeting 'Welcome back, voyager' --cmd '$launch'"
user = "greeter"
EOF
  local dm=0
  for s in sddm gdm lightdm ly; do
    systemctl is-enabled --quiet "$s" 2>/dev/null && dm=1
  done
  if ((dm)); then
    note "Another login manager is enabled, so greetd was NOT turned on."
  else
    enable_svc greetd   # not --now: that would kill this terminal
  fi

  note "Bluetooth is installed but OFF (less attack surface). Turn on with: sudo systemctl enable --now bluetooth"
}

write_theme() {
  info "Writing the Seven Seas theme"
  local C="$HOME/.config"

  # ---------------- Hyprland (Lua config, 0.55+) ----------------------------
  put "$C/hypr/hyprland.lua" <<'EOF'
-- =========================================================
--  Seven Seas — Hyprland config (Lua, Hyprland 0.55+)
--  Palette:
--    night  #17112b   deep    #211a3d   surface #2e2457
--    sand   #f2e6cc   gold    #e8b64c   amber   #f0883e
--    sea    #3a7cc2   turq    #38c6c0   violet  #9b7be0
-- =========================================================

---- MONITORS ----
hl.monitor({ output = "", mode = "preferred", position = "auto", scale = "auto" })

---- PROGRAMS ----
local terminal    = "kitty"
local fileManager = "thunar"
local menu        = "wofi --show drun"
local browser     = "firefox"

-- Run apps through uwsm when it's there (proper systemd scopes)
local function app(cmd)
    return "if command -v uwsm >/dev/null; then exec uwsm app -- " .. cmd ..
           "; else exec " .. cmd .. "; fi"
end

---- AUTOSTART ----
hl.on("hyprland.start", function()
    hl.exec_cmd(app("waybar"))
    hl.exec_cmd(app("mako"))
    hl.exec_cmd(app("swaybg -m fill -i ~/.config/hypr/wallpaper.png"))
    hl.exec_cmd(app("hypridle"))
    hl.exec_cmd(app("nm-applet --indicator"))
    hl.exec_cmd("systemctl --user start hyprpolkitagent")
end)

---- ENVIRONMENT ----
hl.env("XCURSOR_SIZE", "24")
hl.env("HYPRCURSOR_SIZE", "24")
hl.env("QT_QPA_PLATFORM", "wayland;xcb")
hl.env("ELECTRON_OZONE_PLATFORM_HINT", "auto")

---- LOOK AND FEEL ----
hl.config({
    general = {
        gaps_in     = 6,
        gaps_out    = 14,
        border_size = 2,
        col = {
            -- gold to turquoise, like moonlight on water
            active_border   = { colors = {"rgba(e8b64cff)", "rgba(38c6c0ff)"}, angle = 45 },
            inactive_border = "rgba(2e2457cc)",
        },
        resize_on_border = true,
        allow_tearing    = false,
        layout           = "dwindle",
    },

    decoration = {
        rounding         = 12,
        rounding_power   = 2,
        active_opacity   = 1.0,
        inactive_opacity = 0.92,
        shadow = {
            enabled      = true,
            range        = 12,
            render_power = 3,
            color        = 0xcc0a0616,
        },
        blur = {
            enabled  = true,
            size     = 6,
            passes   = 2,
            vibrancy = 0.2,
        },
    },

    animations = { enabled = true },
})

hl.curve("easeOutQuint", { type = "bezier", points = { {0.23, 1},  {0.32, 1} } })
hl.curve("linear",       { type = "bezier", points = { {0, 0},     {1, 1}    } })
hl.curve("almostLinear", { type = "bezier", points = { {0.5, 0.5}, {0.75, 1} } })
hl.curve("quick",        { type = "bezier", points = { {0.15, 0},  {0.1, 1}  } })
hl.curve("easy",         { type = "spring", mass = 1, stiffness = 238.1191, damping = 24.21279333 })

hl.animation({ leaf = "global",        enabled = true, speed = 10,   bezier = "default" })
hl.animation({ leaf = "border",        enabled = true, speed = 5.39, bezier = "easeOutQuint" })
hl.animation({ leaf = "windows",       enabled = true, speed = 4.79, spring = "easy" })
hl.animation({ leaf = "windowsIn",     enabled = true, speed = 4.1,  spring = "easy",         style = "popin 87%" })
hl.animation({ leaf = "windowsOut",    enabled = true, speed = 1.49, bezier = "linear",       style = "popin 87%" })
hl.animation({ leaf = "fadeIn",        enabled = true, speed = 1.73, bezier = "almostLinear" })
hl.animation({ leaf = "fadeOut",       enabled = true, speed = 1.46, bezier = "almostLinear" })
hl.animation({ leaf = "fade",          enabled = true, speed = 3.03, bezier = "quick" })
hl.animation({ leaf = "layers",        enabled = true, speed = 3.81, bezier = "easeOutQuint" })
hl.animation({ leaf = "workspaces",    enabled = true, speed = 1.94, bezier = "almostLinear", style = "fade" })

hl.config({ dwindle = { preserve_split = true } })
hl.config({ master  = { new_status = "master" } })

hl.config({
    misc = {
        force_default_wallpaper = 0,
        disable_hyprland_logo   = true,
    },
})

---- INPUT ----
hl.config({
    input = {
        kb_layout    = "us",
        follow_mouse = 1,
        sensitivity  = 0,
        touchpad     = { natural_scroll = true },
    },
})

hl.gesture({ fingers = 3, direction = "horizontal", action = "workspace" })

---- KEYBINDINGS ----
local mod = "SUPER"

hl.bind(mod .. " + Return", hl.dsp.exec_cmd(app(terminal)))
hl.bind(mod .. " + D",      hl.dsp.exec_cmd(app(menu)))
hl.bind(mod .. " + E",      hl.dsp.exec_cmd(app(fileManager)))
hl.bind(mod .. " + B",      hl.dsp.exec_cmd(app(browser)))
hl.bind(mod .. " + Q",      hl.dsp.window.close())
hl.bind(mod .. " + V",      hl.dsp.window.float({ action = "toggle" }))
hl.bind(mod .. " + P",      hl.dsp.window.pseudo())
hl.bind(mod .. " + J",      hl.dsp.layout("togglesplit"))
hl.bind(mod .. " + L",      hl.dsp.exec_cmd("loginctl lock-session"))
hl.bind(mod .. " + SHIFT + M", hl.dsp.exec_cmd("command -v hyprshutdown >/dev/null 2>&1 && hyprshutdown || hyprctl dispatch 'hl.dsp.exit()'"))

-- Screenshots: Print = pick an area, SHIFT+Print = whole screen.
-- Both go to the clipboard and ~/Pictures/Screenshots
hl.bind("Print", hl.dsp.exec_cmd([[mkdir -p ~/Pictures/Screenshots && f=~/Pictures/Screenshots/$(date +%F_%H-%M-%S).png && grim -g "$(slurp)" "$f" && wl-copy < "$f"]]))
hl.bind("SHIFT + Print", hl.dsp.exec_cmd([[mkdir -p ~/Pictures/Screenshots && f=~/Pictures/Screenshots/$(date +%F_%H-%M-%S).png && grim "$f" && wl-copy < "$f"]]))

-- Focus with arrows
hl.bind(mod .. " + left",  hl.dsp.focus({ direction = "left" }))
hl.bind(mod .. " + right", hl.dsp.focus({ direction = "right" }))
hl.bind(mod .. " + up",    hl.dsp.focus({ direction = "up" }))
hl.bind(mod .. " + down",  hl.dsp.focus({ direction = "down" }))

-- Workspaces 1-10, SHIFT moves the window there
for i = 1, 10 do
    local key = i % 10
    hl.bind(mod .. " + " .. key,         hl.dsp.focus({ workspace = i }))
    hl.bind(mod .. " + SHIFT + " .. key, hl.dsp.window.move({ workspace = i }))
end

-- Scratchpad
hl.bind(mod .. " + S",         hl.dsp.workspace.toggle_special("magic"))
hl.bind(mod .. " + SHIFT + S", hl.dsp.window.move({ workspace = "special:magic" }))

-- Scroll through workspaces, drag/resize with mouse
hl.bind(mod .. " + mouse_down", hl.dsp.focus({ workspace = "e+1" }))
hl.bind(mod .. " + mouse_up",   hl.dsp.focus({ workspace = "e-1" }))
hl.bind(mod .. " + mouse:272",  hl.dsp.window.drag(),   { mouse = true })
hl.bind(mod .. " + mouse:273",  hl.dsp.window.resize(), { mouse = true })

-- Media + brightness keys
hl.bind("XF86AudioRaiseVolume", hl.dsp.exec_cmd("wpctl set-volume -l 1 @DEFAULT_AUDIO_SINK@ 5%+"), { locked = true, repeating = true })
hl.bind("XF86AudioLowerVolume", hl.dsp.exec_cmd("wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-"),      { locked = true, repeating = true })
hl.bind("XF86AudioMute",        hl.dsp.exec_cmd("wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"),     { locked = true })
hl.bind("XF86AudioMicMute",     hl.dsp.exec_cmd("wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle"),   { locked = true })
hl.bind("XF86MonBrightnessUp",  hl.dsp.exec_cmd("brightnessctl -e4 -n2 set 5%+"),                  { locked = true, repeating = true })
hl.bind("XF86MonBrightnessDown",hl.dsp.exec_cmd("brightnessctl -e4 -n2 set 5%-"),                  { locked = true, repeating = true })
hl.bind("XF86AudioNext",        hl.dsp.exec_cmd("playerctl next"),       { locked = true })
hl.bind("XF86AudioPause",       hl.dsp.exec_cmd("playerctl play-pause"), { locked = true })
hl.bind("XF86AudioPlay",        hl.dsp.exec_cmd("playerctl play-pause"), { locked = true })
hl.bind("XF86AudioPrev",        hl.dsp.exec_cmd("playerctl previous"),   { locked = true })

---- WINDOW RULES ----
hl.window_rule({
    name  = "suppress-maximize-events",
    match = { class = ".*" },
    suppress_event = "maximize",
})

hl.window_rule({
    name  = "fix-xwayland-drags",
    match = { class = "^$", title = "^$", xwayland = true, float = true, fullscreen = false, pin = false },
    no_focus = true,
})

hl.window_rule({
    name  = "float-small-tools",
    match = { class = "^(pavucontrol|org.pulseaudio.pavucontrol|nm-connection-editor|blueman-manager)$" },
    float = true,
})
EOF
  ok "hyprland.lua"

  # ---------------- lock screen + idle -------------------------------------
  put "$C/hypr/hyprlock.conf" <<'EOF'
# Seven Seas lock screen
general {
    hide_cursor = true
}

background {
    monitor =
    path = ~/.config/hypr/wallpaper.png
    blur_passes = 2
    brightness = 0.7
}

label {
    monitor =
    text = $TIME
    font_family = JetBrainsMono Nerd Font
    font_size = 72
    color = rgb(e8b64c)
    position = 0, 120
    halign = center
    valign = center
}

input-field {
    monitor =
    size = 320, 52
    outline_thickness = 2
    outer_color = rgb(e8b64c)
    inner_color = rgb(211a3d)
    font_color = rgb(f2e6cc)
    check_color = rgb(38c6c0)
    fail_color = rgb(d9534f)
    placeholder_text = <i>Speak the password...</i>
    rounding = 12
    position = 0, -40
    halign = center
    valign = center
}
EOF
  put "$C/hypr/hypridle.conf" <<'EOF'
general {
    lock_cmd = pidof hyprlock || hyprlock
    before_sleep_cmd = loginctl lock-session
}

# dim after 4 min
listener {
    timeout = 240
    on-timeout = brightnessctl -s set 15%
    on-resume = brightnessctl -r
}

# lock after 5 min
listener {
    timeout = 300
    on-timeout = loginctl lock-session
}

# sleep after 15 min
listener {
    timeout = 900
    on-timeout = systemctl suspend
}
EOF
  ok "hyprlock + hypridle"

  # ---------------- waybar --------------------------------------------------
  put "$C/waybar/config.jsonc" <<'EOF'
{
  "layer": "top",
  "position": "top",
  "height": 34,
  "margin-top": 8,
  "margin-left": 14,
  "margin-right": 14,
  "spacing": 6,

  "modules-left":   ["hyprland/workspaces", "hyprland/window"],
  "modules-center": ["clock"],
  "modules-right":  ["cpu", "memory", "pulseaudio", "network", "battery", "tray"],

  "hyprland/workspaces": { "format": "{id}", "on-click": "activate" },
  "hyprland/window":     { "max-length": 40, "separate-outputs": true },

  "clock": {
    "format": "  {:%H:%M}",
    "format-alt": "  {:%A %d %B %Y}",
    "tooltip-format": "<tt>{calendar}</tt>"
  },
  "cpu":    { "format": "  {usage}%", "interval": 3 },
  "memory": { "format": "  {percentage}%", "interval": 5 },
  "pulseaudio": {
    "format": "{icon}  {volume}%",
    "format-muted": "  muted",
    "format-icons": { "default": ["", "", ""] },
    "on-click": "pavucontrol"
  },
  "network": {
    "format-wifi": "  {signalStrength}%",
    "format-ethernet": "󰈀  wired",
    "format-disconnected": "󰖪  offline",
    "tooltip-format": "{ifname}  {ipaddr}",
    "on-click": "nm-connection-editor"
  },
  "battery": {
    "states": { "warning": 25, "critical": 10 },
    "format": "{icon}  {capacity}%",
    "format-charging": "󰂄  {capacity}%",
    "format-icons": ["", "", "", "", ""]
  },
  "tray": { "spacing": 8 }
}
EOF
  put "$C/waybar/style.css" <<'EOF'
/* Seven Seas */
* {
  font-family: "JetBrainsMono Nerd Font", "Noto Sans", sans-serif;
  font-size: 13px;
  min-height: 0;
}

window#waybar {
  background: rgba(23, 17, 43, 0.85);
  border: 2px solid rgba(232, 182, 76, 0.55);
  border-radius: 14px;
  color: #f2e6cc;
}

#workspaces button {
  padding: 0 9px;
  color: #a99cc8;
  border-radius: 10px;
  margin: 4px 2px;
}
#workspaces button.active {
  background: linear-gradient(90deg, #e8b64c, #f0883e);
  color: #17112b;
}
#workspaces button:hover {
  background: #2e2457;
  color: #38c6c0;
}

#window { color: #a99cc8; padding: 0 10px; }

#clock {
  color: #e8b64c;
  font-weight: bold;
  padding: 0 14px;
}

#cpu, #memory, #pulseaudio, #network, #battery, #tray {
  padding: 0 10px;
  margin: 4px 0;
  border-radius: 10px;
  background: #211a3d;
}
#cpu        { color: #9b7be0; }
#memory     { color: #38c6c0; }
#pulseaudio { color: #e8b64c; }
#network    { color: #3a7cc2; }
#battery    { color: #8fcf7a; }
#battery.warning  { color: #f0883e; }
#battery.critical { color: #d9534f; }
#tray { margin-right: 6px; }
EOF
  ok "waybar"

  # ---------------- kitty ---------------------------------------------------
  put "$C/kitty/kitty.conf" <<'EOF'
# Seven Seas
font_family       JetBrainsMono Nerd Font
font_size         11.5
background_opacity 0.92
window_padding_width 12
confirm_os_window_close 0
enable_audio_bell no
cursor_shape beam

foreground  #f2e6cc
background  #17112b
cursor      #e8b64c
selection_foreground #17112b
selection_background #e8b64c
url_color   #38c6c0

color0  #211a3d
color8  #4a3d7a
color1  #d9534f
color9  #ef6f6a
color2  #8fcf7a
color10 #a8e094
color3  #e8b64c
color11 #f5cd6e
color4  #3a7cc2
color12 #5a9be0
color5  #9b7be0
color13 #b89cf0
color6  #38c6c0
color14 #5ee0da
color7  #f2e6cc
color15 #fff6e0
EOF
  ok "kitty"

  # ---------------- wofi ----------------------------------------------------
  put "$C/wofi/config" <<'EOF'
show=drun
width=560
height=380
prompt=Where to, captain?
allow_images=true
image_size=24
insensitive=true
no_actions=true
EOF
  put "$C/wofi/style.css" <<'EOF'
window {
  background-color: rgba(23, 17, 43, 0.95);
  border: 2px solid #e8b64c;
  border-radius: 14px;
  font-family: "JetBrainsMono Nerd Font";
}
#input {
  margin: 10px;
  padding: 8px;
  border: none;
  border-radius: 10px;
  background-color: #211a3d;
  color: #f2e6cc;
}
#inner-box, #outer-box { margin: 4px 8px; }
#entry { padding: 6px; border-radius: 10px; }
#entry:selected { background: linear-gradient(90deg, #2e2457, #3a7cc2); }
#text { color: #f2e6cc; }
#text:selected { color: #e8b64c; }
EOF
  ok "wofi"

  # ---------------- mako (notifications) ------------------------------------
  put "$C/mako/config" <<'EOF'
font=JetBrainsMono Nerd Font 11
background-color=#211a3dee
text-color=#f2e6cc
border-color=#e8b64c
border-size=2
border-radius=12
padding=12
margin=14
default-timeout=5000

[urgency=high]
border-color=#d9534f
default-timeout=0
EOF
  ok "mako"

  # ---------------- GTK dark + icons ----------------------------------------
  local gtk
  for gtk in gtk-3.0 gtk-4.0; do
    put "$C/$gtk/settings.ini" <<'EOF'
[Settings]
gtk-application-prefer-dark-theme=1
gtk-icon-theme-name=Papirus-Dark
gtk-font-name=Noto Sans 11
EOF
  done
  ok "GTK dark mode"

  make_wallpaper "$C/hypr/wallpaper.png"
  ok "wallpaper"
}

# Original wallpaper: crescent moon over a domed harbor city and a night sea.
make_wallpaper() {
  local out="$1" IM
  if command -v magick >/dev/null; then IM=magick; else IM=convert; fi
  local W=2560 H=1440 HZ=1000
  local stars="" x y k half
  RANDOM=7
  for _ in $(seq 1 260); do
    x=$((RANDOM % W)); y=$((RANDOM % (HZ - 120)))
    stars+="circle $x,$y $((x+1)),$y "
  done
  local city="fill #0a0616 stroke none
    rectangle 180,940 520,1000   ellipse 350,940 120,95 180,360
    rectangle 330,820 370,940    ellipse 350,820 26,30 180,360  rectangle 346,760 354,795
    rectangle 560,900 640,1000   ellipse 600,900 40,40 180,360
    rectangle 700,700 735,1000   ellipse 717,700 22,26 180,360  rectangle 714,650 720,678
    rectangle 760,960 1100,1000  ellipse 930,960 150,110 180,360
    rectangle 920,800 940,850
    rectangle 1150,930 1300,1000 ellipse 1225,930 75,70 180,360
    rectangle 1340,740 1372,1000 ellipse 1356,740 20,24 180,360
    rectangle 1400,975 2560,1000
    rectangle 2280,880 2420,1000 ellipse 2350,880 70,66 180,360"
  local shimmer=""
  for k in $(seq 0 22); do
    y=$((HZ + 18 + k*18)); half=$((40 + k*9)); x=$((1950 + (RANDOM % 60) - 30))
    shimmer+="line $((x-half)),$y $((x+half)),$y "
  done
  $IM \( -size ${W}x${HZ} gradient:'#0d0722-#4b2468' \
         \( -size 1000x1000 radial-gradient:'rgba(240,136,62,0.6)-rgba(240,136,62,0)' -resize 3600x1100! \) \
         -gravity center -geometry +0+$((HZ/2)) -compose screen -composite -compose over \) \
      \( -size ${W}x$((H-HZ)) gradient:'#1b3a66-#060c1e' \) -gravity northwest -geometry +0+0 -append \
      -fill '#f2e6cc' -stroke none -draw "$stars" \
      \( -size ${W}x${H} xc:none -fill 'rgba(232,182,76,0.35)' -draw "circle 1950,300 1950,470" -blur 0x60 \) -composite \
      \( -size ${W}x${H} xc:none -fill '#e8b64c' -draw "circle 1950,300 1950,392" \
         \( -size ${W}x${H} xc:none -fill black -draw "circle 1992,276 1992,366" \) -compose DstOut -composite \) \
      -compose over -composite \
      -stroke 'rgba(232,182,76,0.45)' -strokewidth 3 -draw "$shimmer" -stroke none \
      -draw "$city" \
      -stroke 'rgba(56,198,192,0.35)' -strokewidth 2 -draw "line 0,$HZ $W,$HZ" \
      "$out"
}

# =============================================================================
#  4. APPS
# =============================================================================
do_apps() {
  info "Installing apps"
  pkg firefox thunar thunar-archive-plugin thunar-volman gvfs file-roller \
      mpv imv zathura zathura-pdf-mupdf \
      btop fastfetch unzip p7zip keepassxc
}

# =============================================================================
#  5. DEV TOOLS
# =============================================================================
do_dev() {
  info "Installing dev tools"
  pkg base-devel git github-cli python python-pip python-pipx \
      neovim code docker docker-compose docker-buildx
  enable_svc docker.socket   # starts Docker only when something uses it
  # Not adding you to the docker group on purpose: that group = root access.
  note "Docker: use 'sudo docker ...'. Adding yourself to the docker group is basically giving yourself root without a password."
}

# =============================================================================
#  6. FIREWALL (nftables)
# =============================================================================
do_firewall() {
  info "Firewall (nftables, default deny incoming)"
  pkg nftables
  local s
  for s in ufw firewalld iptables ip6tables; do
    if systemctl is-enabled --quiet "$s" 2>/dev/null; then
      sudo systemctl disable --now "$s"; ok "disabled $s (replaced by nftables)"
    fi
  done

  put_root /etc/nftables.conf <<'EOF'
#!/usr/bin/nft -f
# Seven Seas host firewall
# - Blocks all incoming connections you didn't start.
# - Only touches its own table, so Docker's rules aren't wiped on reload.
# - Outgoing traffic is allowed.

table inet host_fw
delete table inet host_fw

table inet host_fw {
    chain input {
        type filter hook input priority filter; policy drop;

        ct state invalid drop
        ct state { established, related } accept
        iif "lo" accept

        # IPv6 breaks without neighbor discovery etc.
        meta l4proto ipv6-icmp accept
        # Some ping / error messages, rate limited
        icmp type { echo-request, destination-unreachable, time-exceeded } limit rate 5/second accept

        # DHCP replies (IPv4 + IPv6)
        udp dport 68 accept
        ip6 saddr fe80::/10 udp dport 546 accept

        # Example: allow SSH only from your home LAN. Uncomment to use.
        # ip saddr 10.0.0.0/24 tcp dport 22 accept

        # Log a sample of what gets blocked (see: journalctl -k | grep fw-drop)
        limit rate 5/minute log prefix "fw-drop: " level info
        counter
    }
}
EOF
  sudo nft -c -f /etc/nftables.conf && ok "rules syntax OK"
  enable_svc --now nftables
  sudo systemctl reload nftables 2>/dev/null || sudo nft -f /etc/nftables.conf
  note "Firewall: if you restart nftables while Docker runs, restart Docker too (sudo systemctl restart docker)."
}

# =============================================================================
#  7. SYSCTL HARDENING
# =============================================================================
do_sysctl() {
  info "Kernel/network hardening (sysctl)"
  put_root /etc/sysctl.d/90-hardening.conf <<'EOF'
# --- kernel info leaks ---
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.kexec_load_disabled = 1
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
dev.tty.ldisc_autoload = 0
# 1 = processes can only debug their own children (gdb still works)
kernel.yama.ptrace_scope = 1

# --- filesystem ---
fs.protected_fifos = 2
fs.protected_regular = 2
fs.suid_dumpable = 0

# --- network ---
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1

# --- linux-hardened blocks unprivileged user namespaces by default. ---
# That's safer, but Electron apps (VS Code) and Flatpak may refuse to start.
# If VS Code won't open on the hardened kernel, uncomment this line and run:
#   sudo sysctl --system
# kernel.unprivileged_userns_clone = 1
EOF
  if sudo sysctl --system >/dev/null; then ok "sysctl applied"
  else warn "Some sysctl keys didn't apply (fine on some kernels). Check: sudo sysctl --system"; fi
}

# =============================================================================
#  8. LINUX-HARDENED KERNEL
# =============================================================================
do_hardened() {
  info "linux-hardened kernel"
  pkg linux-hardened linux-hardened-headers
  local bl; bl="$(detect_bootloader)"
  case "$bl" in
    systemd-boot)
      local boot dir src dest="arch-hardened.conf"
      boot="$(sudo bootctl --print-boot-path)"
      dir="$boot/loader/entries"
      sudo test -f "$boot/vmlinuz-linux-hardened" \
        || warn "vmlinuz-linux-hardened not found in $boot. Check where your kernels live."
      if ! sudo test -f "$dir/$dest"; then
        src="$(sudo find "$dir" -maxdepth 1 -name '*.conf' \
               -exec grep -lE '^linux[[:space:]]+/vmlinuz-linux$' {} + 2>/dev/null \
               | grep -v fallback | head -1 || true)"
        if [[ -z $src ]]; then
          warn "No normal 'linux' boot entry to copy. Make one for linux-hardened by hand."
          note "Create a systemd-boot entry for linux-hardened (no template found)."
          return 0
        fi
        sudo sed -e 's#/vmlinuz-linux$#/vmlinuz-linux-hardened#' \
                 -e 's#/initramfs-linux\.img#/initramfs-linux-hardened.img#' \
                 -e 's#/initramfs-linux-fallback\.img#/initramfs-linux-hardened-fallback.img#' \
                 -e 's#^title.*#title   Arch Linux (hardened)#' \
                 "$src" | sudo tee "$dir/$dest" >/dev/null
        ok "boot entry: $dest"
      fi
      sudo bootctl set-default "$dest"
      ok "hardened kernel is now the default. Normal kernel stays in the menu as backup."
      ;;
    grub)
      sudo grub-mkconfig -o /boot/grub/grub.cfg
      note "GRUB: the hardened kernel is under 'Advanced options' in the boot menu."
      ;;
    uki)
      note "UKI setup: edit /etc/mkinitcpio.d/linux-hardened.preset to build a UKI, then mkinitcpio -P."
      ;;
    *)
      note "Unknown bootloader: add a boot entry for linux-hardened yourself."
      ;;
  esac
}

# =============================================================================
#  9. APPARMOR
# =============================================================================
do_apparmor() {
  info "AppArmor"
  pkg apparmor
  enable_svc apparmor.service
  add_kernel_param "lsm=landlock,lockdown,yama,integrity,apparmor,bpf"
  note "AppArmor: after reboot, check with  aa-enabled  and  sudo aa-status"
}

# =============================================================================
# 10. FINGERPRINT READER (fprintd)
# =============================================================================
do_fingerprint() {
  info "Fingerprint reader"
  pkg fprintd usbutils

  # fprintd only sees readers that libfprint supports
  local me list
  me="$(id -un)"
  list="$(fprintd-list "$me" 2>&1 || true)"
  if grep -qi "no devices" <<<"$list"; then
    warn "No supported fingerprint reader found."
    echo "  Your USB devices (look for Goodix, Synaptics, Elan, FPC...):"
    lsusb | sed 's/^/    /'
    note "Fingerprint: sensor not supported by libfprint (yet). Search its ID (like 27c6:xxxx) on the libfprint supported devices list."
    return 0
  fi
  ok "reader found"

  if grep -qE "^ *- *#[0-9]+:" <<<"$list"; then
    ok "you already have a finger enrolled"
  else
    read -rp "  Enroll a finger now? You'll tap the sensor a few times. [Y/n] " ans
    if [[ ${ans,,} != n ]]; then
      fprintd-enroll
      echo "  Now test it:"
      fprintd-verify || warn "Verify failed. Try again later with: fprintd-enroll"
    else
      note "Fingerprint: enroll later with  fprintd-enroll  then test with  fprintd-verify"
    fi
  fi

  # Lock screen only. Login, sudo and disk unlock keep the password on purpose.
  local lock="$HOME/.config/hypr/hyprlock.conf"
  if [[ ! -f $lock ]]; then
    note "Fingerprint: hyprlock.conf not found. Run  ./arch-setup.sh theme  first, then this part again."
  elif grep -q "fingerprint" "$lock"; then
    ok "hyprlock already has fingerprint on"
  else
    cp -a "$lock" "$lock.bak.$STAMP"
    cat >>"$lock" <<'HYPR'

# Unlock with fingerprint OR password
auth {
    fingerprint {
        enabled = true
    }
}
HYPR
    ok "fingerprint unlock added to the lock screen"
  fi
  note "Fingerprint works on the lock screen only. Boot (LUKS), login and sudo still use your password. That's on purpose."
}

# =============================================================================
# 11. SECURE BOOT (sbctl)
# =============================================================================
do_secureboot() {
  info "Secure Boot (sbctl)"
  pkg sbctl
  local status bl
  status="$(sudo sbctl status 2>&1 || true)"
  echo "$status"
  bl="$(detect_bootloader)"

  if [[ $bl == grub ]]; then
    warn "GRUB needs a special reinstall for sbctl. Not doing that automatically."
    note "Secure Boot + GRUB: see the ArchWiki 'Unified Extensible Firmware Interface/Secure Boot' page, section on sbctl + GRUB (grub-install --disable-shim-lock)."
    return 0
  fi

  if ! grep -qE 'Setup Mode:.*Enabled' <<<"$status"; then
    warn "Firmware is NOT in Setup Mode, so keys can't be enrolled yet."
    note "Secure Boot: reboot into BIOS, set Secure Boot to 'Setup Mode' (or 'Reset/clear keys'), boot back, run:  ./arch-setup.sh secureboot"
    return 0
  fi

  echo
  warn "This creates your own Secure Boot keys and writes them to the firmware."
  warn "Microsoft keys are kept too (-m), so GPU firmware and Windows still boot."
  read -rp "  Enroll keys now? [y/N] " ans
  [[ ${ans,,} == y ]] || { note "Secure Boot skipped. Run  ./arch-setup.sh secureboot  when ready."; return 0; }

  grep -qE 'Installed:.*sbctl is installed' <<<"$status" || sudo sbctl create-keys
  sudo sbctl enroll-keys -m
  ok "keys enrolled"

  # Sign systemd-boot (bootctl prefers the .signed copy on updates)
  local sdb=/usr/lib/systemd/boot/efi/systemd-bootx64.efi
  [[ -f $sdb ]] && sudo sbctl sign -s -o "$sdb.signed" "$sdb"
  sudo bootctl update --graceful || true

  # Sign every kernel and EFI binary sbctl says is unsigned.
  # -s saves them, so sbctl's pacman hook re-signs after every update.
  local f
  while IFS= read -r f; do
    [[ -n $f ]] && sudo sbctl sign -s "$f"
  done < <(sudo sbctl verify 2>/dev/null | sed -n 's/^✗ \(.*\) is not signed$/\1/p')

  sudo sbctl verify || true
  note "Secure Boot: reboot into BIOS and turn Secure Boot ON. Then check with  sbctl status"
}

# =============================================================================
#  SUMMARY
# =============================================================================
summary() {
  info "Done. Reboot to start Hyprland:  reboot"
  echo
  echo "  Keybinds (SUPER = Windows key)"
  echo "    SUPER+Enter   terminal        SUPER+D   app launcher"
  echo "    SUPER+B       Firefox         SUPER+E   files"
  echo "    SUPER+Q       close window    SUPER+V   float/tile"
  echo "    SUPER+L       lock (finger)   SUPER+1-0 workspaces"
  echo "    SUPER+S       scratchpad      Print     screenshot area"
  echo "    SUPER+SHIFT+M exit Hyprland"
  echo
  if ((${#NOTES[@]})); then
    echo "  Notes:"
    local n
    for n in "${NOTES[@]}"; do echo "    - $n"; done
  fi
  echo
  echo "  Log: $LOG"
}

# =============================================================================
#  MAIN
# =============================================================================
main() {
  exec > >(tee -a "$LOG") 2>&1
  preflight
  local parts=("$@")
  ((${#parts[@]})) || parts=(update snapshots desktop apps dev firewall sysctl hardened apparmor fingerprint secureboot)
  local p
  for p in "${parts[@]}"; do
    case "$p" in
      update)     do_update ;;
      snapshots)  do_snapshots ;;
      desktop)    do_desktop ;;
      theme)      write_theme ;;
      apps)       do_apps ;;
      dev)        do_dev ;;
      firewall)   do_firewall ;;
      sysctl)     do_sysctl ;;
      hardened)   do_hardened ;;
      apparmor)   do_apparmor ;;
      fingerprint) do_fingerprint ;;
      secureboot) do_secureboot ;;
      *) die "Unknown part: $p" ;;
    esac
  done
  summary
}

main "$@"
