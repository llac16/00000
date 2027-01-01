#!/usr/bin/env bash
# Gentoo amd64 installer. Run as root from a Gentoo live USB with internet.
#   bash gentoo-install.sh            fresh install (ERASES the chosen disk)
#   bash gentoo-install.sh --resume   continue after a failure
set -Eeuo pipefail
trap 'echo; echo "FAILED at line $LINENO. Fix the error, then run: bash $0 --resume"' ERR

MNT=/mnt/gentoo
CONF_NAME=root/install.conf
MIRROR=https://distfiles.gentoo.org/releases/amd64/autobuilds

die() { echo "ERROR: $*" >&2; exit 1; }
part() { if [[ $1 =~ [0-9]$ ]]; then echo "${1}p$2"; else echo "$1$2"; fi; }

ui() { dialog --stdout --backtitle "Gentoo Installer" "$@"; }
menu() { local t=$1; shift; ui --title "$t" --menu "Use the arrow keys, then Enter" 18 70 10 "$@"; }
input() { ui --title "$1" --inputbox "$1" 9 60 "$2"; }
msg() { ui --msgbox "$1" 8 60 >/dev/tty; }

new_hash() {
  local a b
  while true; do
    a=$(ui --insecure --passwordbox "Password for $1" 9 60) || return 1
    b=$(ui --insecure --passwordbox "Type the password for $1 again" 9 60) || return 1
    [[ -n $a && $a == "$b" ]] && break
    msg "Empty or did not match. Try again."
  done
  openssl passwd -6 -stdin <<< "$a"
}

has() { [[ " $DESKTOP " == *" $1 "* ]]; }

find_esp() {
  lsblk -lnpo NAME,PARTTYPE "$1" | awk 'tolower($2)=="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"{print $1; exit}'
}

# Largest unallocated area on a disk, as: start_sector sector_count
free_space() {
  sfdisk -qF "$1" | awk '$1 ~ /^[0-9]+$/ && $3+0 > m {m=$3+0; s=$1} END {print s+0, m+0}'
}

# Make swap and root inside free space only. Sets SWAP_PART and ROOT_PART.
make_dual_partitions() {
  local disk=$1 swap_gb=$2 start count mib end swap_len root_start
  mib=$(( 1048576 / $(blockdev --getss "$disk" 2>/dev/null || echo 512) ))
  read -r start count < <(free_space "$disk")
  end=$(( (start + count) / mib * mib ))
  start=$(( (start + mib - 1) / mib * mib ))
  swap_len=$(( swap_gb * 1024 * mib ))
  root_start=$(( start + swap_len ))
  (( end - root_start >= 30 * 1024 * mib )) \
    || die "Not enough free space. You need 30 GB plus swap, unallocated."
  printf 'start=%s, size=%s, type=S\nstart=%s, size=%s, type=L\n' \
    "$start" "$swap_len" "$root_start" "$(( end - root_start ))" \
    | sfdisk --append --wipe-partitions always "$disk"
  SWAP_PART=$(sfdisk -d "$disk" | awk -F'[ ,=:]+' -v s="$start" '$2=="start" && $3==s {print $1}')
  ROOT_PART=$(sfdisk -d "$disk" | awk -F'[ ,=:]+' -v s="$root_start" '$2=="start" && $3==s {print $1}')
  [[ -n $SWAP_PART && -n $ROOT_PART ]] || die "Could not find the new partitions."
}

# Name the system stored in a mounted folder (prints nothing if none is found)
detect_os() {
  local r f n
  for r in "$1" "$1/@" "$1/root"; do   # the last two are common btrfs layouts
    if [[ -e $r/etc/NIXOS || -d $r/nix/store ]]; then echo "NixOS"; return; fi
    if [[ -d $r/Windows/System32 ]]; then echo "Windows"; return; fi
    for f in "$r/usr/lib/os-release" "$r/etc/os-release"; do
      [[ -f $f && ! -L $f ]] || continue
      n=$(sed -n 's/^PRETTY_NAME=//p' "$f" | tr -d "\"'")
      echo "${n:-Linux}"; return
    done
  done
}

# One line for every partition on a disk, without writing to any of them
scan_disk() {
  local part fs size os dir opts tmp
  tmp=$(mktemp -d)
  for part in $(lsblk -lnpo NAME,TYPE "$1" | awk '$2=="part"{print $1}'); do
    fs=$(blkid -s TYPE -o value "$part" || true)
    size=$(lsblk -dno SIZE "$part" | tr -d ' ')
    os=""
    case $fs in
      ext*|xfs|btrfs|ntfs)
        opts=ro
        [[ $fs == ext[34] ]] && opts=ro,noload
        [[ $fs == xfs ]] && opts=ro,norecovery
        dir=$(findmnt -nfo TARGET "$part" || true)
        if [[ -n $dir ]]; then
          os=$(detect_os "$dir")
        elif mount -o "$opts" "$part" "$tmp" 2>/dev/null; then
          os=$(detect_os "$tmp")
          umount "$tmp"
        else
          os="could not look inside"
        fi ;;
      crypto_LUKS) os="encrypted, cannot look inside" ;;
      LVM2_member) os="LVM, cannot look inside" ;;
    esac
    echo "$part  $size  ${fs:-unknown}  ${os:-no system found}"
  done
  rmdir "$tmp"
}

# ---------------- inside the new system ----------------
inside() {
  # shellcheck disable=SC1090
  source "/$CONF_NAME"
  set +u; source /etc/profile; set -u
  export FEATURES="-ipc-sandbox -network-sandbox -pid-sandbox"
  install() { emerge --noreplace --autounmask-write --autounmask-continue "$@"; }

  mkdir -p /etc/portage/{package.use,package.license,binrepos.conf} /etc/dracut.conf.d
  emerge-webrsync

  local profile=default/linux/amd64/23.0
  if has plasma; then profile+=/desktop/plasma
  elif has gnome; then profile+=/desktop/gnome
  elif [[ -n $DESKTOP ]]; then profile+=/desktop
  fi
  [[ $INIT == systemd ]] && profile+=/systemd
  eselect profile set "$profile"
  getuto   # trust keys for binary packages

  [[ -n $VIDEO ]] && echo "*/* VIDEO_CARDS: $VIDEO" > /etc/portage/package.use/00video
  install app-portage/cpuid2cpuflags
  echo "*/* $(cpuid2cpuflags)" > /etc/portage/package.use/00cpuflags

  echo "$TIMEZONE" > /etc/timezone
  ln -sf "../usr/share/zoneinfo/$TIMEZONE" /etc/localtime
  printf '%s UTF-8\nen_US.UTF-8 UTF-8\n' "$LOCALE" > /etc/locale.gen
  locale-gen
  echo "LANG=$LOCALE" > /etc/env.d/02locale
  echo "LANG=$LOCALE" > /etc/locale.conf
  env-update

  emerge --update --deep --newuse --autounmask-write --autounmask-continue @world

  echo "sys-kernel/installkernel dracut grub" > /etc/portage/package.use/installkernel
  echo "kernel_cmdline=\" root=UUID=$(findmnt -no UUID /) rw \"" > /etc/dracut.conf.d/00-root.conf
  echo "sys-kernel/linux-firmware linux-fw-redistributable" > /etc/portage/package.license/firmware
  echo "sys-firmware/intel-microcode intel-ucode" >> /etc/portage/package.license/firmware
  install sys-kernel/linux-firmware sys-firmware/sof-firmware
  grep -q GenuineIntel /proc/cpuinfo && install sys-firmware/intel-microcode
  install sys-kernel/installkernel sys-kernel/gentoo-kernel-bin

  if [[ $VIDEO == nvidia ]]; then
    echo "x11-drivers/nvidia-drivers NVIDIA-2025 NVIDIA-r2" > /etc/portage/package.license/nvidia
    install x11-drivers/nvidia-drivers
  fi

  echo "$HOST" > /etc/hostname
  echo "hostname=\"$HOST\"" > /etc/conf.d/hostname
  install net-misc/networkmanager app-admin/sudo net-misc/chrony app-editors/nano dev-vcs/git

  local d DM="" pkgs=()
  for d in $DESKTOP; do
    case $d in
      plasma)   pkgs+=(kde-plasma/plasma-meta kde-apps/konsole kde-apps/dolphin) ;;
      gnome)    pkgs+=(gnome-base/gnome) ;;
      xfce)     pkgs+=(xfce-base/xfce4-meta x11-terms/xfce4-terminal) ;;
      lxqt)     pkgs+=(lxqt-base/lxqt-meta) ;;
      mate)     pkgs+=(mate-base/mate) ;;
      cinnamon) pkgs+=(gnome-extra/cinnamon x11-terms/gnome-terminal) ;;
      i3)       pkgs+=(x11-wm/i3 x11-misc/i3status x11-misc/dmenu x11-terms/alacritty) ;;
      openbox)  pkgs+=(x11-wm/openbox x11-terms/alacritty) ;;
      awesome)  pkgs+=(x11-wm/awesome x11-terms/alacritty) ;;
      sway)     pkgs+=(gui-wm/sway gui-apps/foot gui-apps/wmenu) ;;
    esac
  done
  if [[ -n $DESKTOP ]]; then
    if has gnome; then DM=gdm; pkgs+=(gnome-base/gdm)
    elif has plasma; then DM=sddm; pkgs+=(gui-apps/sddm)
    else DM=lightdm; pkgs+=(x11-misc/lightdm x11-misc/lightdm-gtk-greeter)
    fi
    install x11-base/xorg-server media-video/pipewire media-video/wireplumber "${pkgs[@]}"
  fi

  if [[ $INIT == systemd ]]; then
    echo "KEYMAP=$KEYMAP" > /etc/vconsole.conf
    systemd-machine-id-setup
    systemctl preset-all --preset-mode=enable-only
    systemctl enable NetworkManager chronyd
    [[ -n $DM ]] && systemctl enable "$DM"
  else
    sed -i "s/^keymap=.*/keymap=\"$KEYMAP\"/" /etc/conf.d/keymaps
    rc-update add NetworkManager default
    rc-update add chronyd default
    if [[ -n $DM ]]; then
      install gui-libs/display-manager-init sys-auth/elogind
      rc-update add elogind boot
      rc-update add dbus default
      echo "DISPLAYMANAGER=\"$DM\"" > /etc/conf.d/display-manager
      rc-update add display-manager default
    fi
  fi

  if [[ $MODE == dual ]]; then
    echo "sys-boot/grub mount" > /etc/portage/package.use/grub
    install sys-boot/grub sys-boot/os-prober
    sed -i '/GRUB_DISABLE_OS_PROBER/d' /etc/default/grub
    echo "GRUB_DISABLE_OS_PROBER=false" >> /etc/default/grub
  else
    install sys-boot/grub
  fi
  if [[ $FIRMWARE == uefi ]]; then
    grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=Gentoo
    # The fallback path may belong to the other OS when dual booting, so leave it alone
    [[ $MODE == dual ]] || grub-install --target=x86_64-efi --efi-directory=/efi --removable
  else
    grub-install --target=i386-pc "$DISK"
  fi
  grub-mkconfig -o /boot/grub/grub.cfg
  if [[ $MODE == dual ]] && ! grep -q '(on /dev/' /boot/grub/grub.cfg; then
    echo "WARNING: your other OS was not added to GRUB. Use your PC's boot menu key to start it." >> /root/install-warnings.txt
  fi

  id "$USERNAME" &>/dev/null || useradd -m -G wheel,audio,video,usb -s /bin/bash "$USERNAME"
  mkdir -p -m 750 /etc/sudoers.d
  echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/wheel
  chmod 440 /etc/sudoers.d/wheel
  # Extras go last: a failure here must not stop the system from booting
  optional() { install "$@" || echo "WARNING: could not install: $*" >> /root/install-warnings.txt; }
  add_repo() {
    install app-eselect/eselect-repository dev-vcs/git
    eselect repository enable "$1" && emaint sync -r "$1" || return 1
    mkdir -p /etc/portage/package.accept_keywords
    echo "*/*::$1 ~amd64" > "/etc/portage/package.accept_keywords/$1"
  }
  if has hyprland; then
    add_repo hyproverlay && optional gui-wm/hyprland x11-terms/kitty gui-apps/wofi
  fi
  if has niri; then
    add_repo guru && optional gui-wm/niri x11-terms/alacritty gui-apps/fuzzel
  fi
  local x
  for x in $EXTRA; do optional "$x"; done

  printf '%s:%s\n' root "$ROOT_HASH" "$USERNAME" "$USER_HASH" | chpasswd -e
  rm -f "/$CONF_NAME"
  rm -f /stage3-*.tar.xz*
}

# ---------------- on the live USB ----------------
enter_chroot() {
  cp --dereference /etc/resolv.conf "$MNT/etc/"
  cp "$SELF" "$MNT/root/gentoo-install.sh"
  mountpoint -q "$MNT/proc" || mount --types proc /proc "$MNT/proc"
  for d in sys dev run; do
    mountpoint -q "$MNT/$d" || { mount --rbind "/$d" "$MNT/$d"; mount --make-rslave "$MNT/$d"; }
  done
  chroot "$MNT" /bin/bash /root/gentoo-install.sh --inside
  local warn; warn=$(mktemp)
  cat "$MNT/root/install-warnings.txt" > "$warn" 2>/dev/null || true
  sync
  umount -R "$MNT"
  [[ -s $warn ]] && cat "$warn"
  echo; echo "Done! Remove the USB stick and type: reboot"
}

mount_root() {
  mkdir -p "$MNT"
  mountpoint -q "$MNT" || mount "$1" "$MNT"
}

mount_rest() {
  if [[ -n $1 ]]; then
    mkdir -p "$MNT/efi"
    mountpoint -q "$MNT/efi" || mount "$1" "$MNT/efi"
  fi
  swapon "$2" 2>/dev/null || true
}

main() {
  [[ $EUID -eq 0 ]] || die "Run as root."
  [[ $(uname -m) == x86_64 ]] || die "This script is for 64-bit Intel/AMD PCs only."
  curl -sfI "$MIRROR/" >/dev/null || die "No internet. Run net-setup (or nmtui) first."
  local firmware=bios; [[ -d /sys/firmware/efi ]] && firmware=uefi

  if [[ ${1:-} == --resume ]]; then
    lsblk -po NAME,SIZE,FSTYPE
    local r; read -rp "Your Gentoo ROOT partition (the big ext4 one, e.g. /dev/sda3): " r
    mount_root "$r"
    [[ -f $MNT/$CONF_NAME ]] || die "Nothing to resume. Start again without --resume."
    local EFI_PART SWAP_PART
    # shellcheck disable=SC1090
    source "$MNT/$CONF_NAME"
    mount_rest "${EFI_PART:-}" "${SWAP_PART:-}"
    enter_chroot; return
  fi

  command -v dialog >/dev/null || die "'dialog' is missing. Use an official Gentoo live USB."
  trap - ERR   # pressing Cancel in a menu just quits
  local MODE=erase EFI_PART="" SWAP_PART="" ROOT_PART=""
  local DISK="" INIT=openrc DESKTOP="plasma" EXTRA="" HOST=gentoo USERNAME="" VIDEO=intel
  local TIMEZONE=Europe/London LOCALE=en_GB.UTF-8 KEYMAP=uk SWAP=8
  local ROOT_HASH="" USER_HASH="" choice=disk v h name info state args disks
  while true; do
    choice=$(ui --title "Main menu" --default-item "$choice" --ok-label Select --cancel-label Quit \
      --menu "Pick a setting to change, then choose Install" 24 72 15 \
      disk    "Disk:          ${DISK:-NOT SET}" \
      mode    "Install type:  $([[ $MODE == dual ]] && echo 'dual boot, keep other OS' || echo 'erase whole disk')" \
      init    "Init system:   $INIT" \
      desktop "Desktops/WMs:  ${DESKTOP:-none (text only)}" \
      extra   "Extra apps:    ${EXTRA:-none}" \
      video   "Graphics:      $VIDEO" \
      host    "Computer name: $HOST" \
      user    "User account:  ${USERNAME:-NOT SET}" \
      root    "Root password: $([[ -n $ROOT_HASH ]] && echo set || echo 'NOT SET')" \
      time    "Timezone:      $TIMEZONE" \
      locale  "Language:      $LOCALE" \
      keymap  "Keyboard:      $KEYMAP" \
      swap    "Swap:          $SWAP GB" \
      install ">>> INSTALL <<<") || die "Quit. Nothing changed."

    case $choice in
      disk)
        disks=()
        while read -r name info; do disks+=("$name" "${info:-disk}"); done \
          < <(lsblk -dpno NAME,SIZE,MODEL -e 7,11)
        v=$(menu "Disk to install to" "${disks[@]}") || continue
        DISK=$v
        ui --no-collapse --title "Found on $DISK" --msgbox "$(scan_disk "$DISK")" 18 76 >/dev/tty ;;
      mode)
        v=$(menu "Install type" erase "Wipe the whole disk" dual "Keep Windows or Linux, use free space") && MODE=$v ;;
      init)
        v=$(menu "Init system" openrc "Gentoo default" systemd "Needed for GNOME") && INIT=$v
        if [[ $INIT == openrc ]] && has gnome; then INIT=systemd; msg "GNOME needs systemd. Untick GNOME first to use OpenRC."; fi ;;
      desktop)
        args=()
        while IFS='|' read -r name info; do
          state=off; has "$name" && state=on
          args+=("$name" "$info" "$state")
        done <<'LIST'
plasma|KDE Plasma desktop
gnome|GNOME desktop (uses systemd)
xfce|XFCE desktop
lxqt|LXQt desktop
mate|MATE desktop
cinnamon|Cinnamon desktop
i3|i3 tiling WM
openbox|Openbox WM
awesome|awesome WM
sway|Sway (Wayland)
hyprland|Hyprland (Wayland, community repo)
niri|niri (Wayland, community repo)
LIST
        v=$(ui --title "Desktops and window managers" --checklist \
          "Space ticks or unticks. Tick none for text only." 21 70 12 "${args[@]}") && DESKTOP=$v
        if has gnome && [[ $INIT == openrc ]]; then INIT=systemd; msg "Init system changed to systemd for GNOME."; fi ;;
      extra)
        v=$(input "Extra packages, full names with spaces between, e.g. www-client/firefox-bin" "$EXTRA") && EXTRA=$v ;;
      video)
        v=$(menu "Graphics card" intel "Intel" "amdgpu radeonsi" "AMD" nvidia "Newer NVIDIA" virgl "QEMU or virt-manager VM" vmware "VirtualBox or VMware VM") && VIDEO=$v ;;
      host)
        v=$(input "Computer name" "$HOST") && [[ $v =~ ^[A-Za-z0-9-]+$ ]] && HOST=$v ;;
      user)
        v=$(input "Username (lowercase, no spaces)" "$USERNAME") || continue
        if [[ $v =~ ^[a-z_][a-z0-9_-]*$ && $v != root ]]; then
          h=$(new_hash "$v") && { USERNAME=$v; USER_HASH=$h; }
        else
          msg "That username will not work."
        fi ;;
      root)
        h=$(new_hash "root (the admin account)") && ROOT_HASH=$h ;;
      time)
        v=$(input "Timezone" "$TIMEZONE") || continue
        if [[ -f /usr/share/zoneinfo/$v ]]; then TIMEZONE=$v; else msg "Unknown timezone."; fi ;;
      locale)
        v=$(menu "Language" en_GB.UTF-8 "English (UK)" en_US.UTF-8 "English (US)") && LOCALE=$v ;;
      keymap)
        v=$(menu "Keyboard" uk "UK" us "US") && KEYMAP=$v ;;
      swap)
        v=$(input "Swap size in GB" "$SWAP") && [[ $v =~ ^[1-9][0-9]*$ ]] && SWAP=$v ;;
      install)
        if [[ -z $DISK || -z $USER_HASH || -z $ROOT_HASH ]]; then
          msg "Set the disk, user account and root password first."
          continue
        fi
        local found warning="EVERYTHING on $DISK will be destroyed. THESE WILL BE DELETED:"
        found=$(scan_disk "$DISK")
        if [[ $MODE == dual ]]; then
          if [[ $firmware != uefi ]]; then msg "Dual boot needs UEFI mode."; continue; fi
          EFI_PART=$(find_esp "$DISK")
          if [[ -z $EFI_PART ]]; then msg "No EFI partition on $DISK. Pick the disk your other OS is on."; continue; fi
          read -r v h < <(free_space "$DISK")
          if (( h * $(blockdev --getss "$DISK") < (30 + SWAP) * 1073741824 )); then
            msg "Not enough free space. Shrink your other OS first, leaving at least $((30 + SWAP)) GB unallocated."
            continue
          fi
          warning="Gentoo will go in the free space on $DISK. THESE EXISTING PARTITIONS WILL BE KEPT (back up anyway):"
        fi
        ui --no-collapse --title "LAST WARNING" --defaultno --yesno "$warning\n\n$found\n\nInstall now?" 20 76 >/dev/tty && break ;;
    esac
  done
  clear
  trap 'echo; echo "FAILED at line $LINENO. Fix the error, then run: bash $SELF --resume"' ERR

  if [[ $MODE == dual ]]; then
    make_dual_partitions "$DISK" "$SWAP"
    udevadm settle
  else
    local first="size=1GiB, type=U"
    [[ $firmware == bios ]] && first="size=1MiB, type=21686148-6449-6E6F-744E-656564454649"
    printf 'label: gpt\n%s\nsize=%sGiB, type=S\ntype=L\n' "$first" "$SWAP" \
      | sfdisk --wipe always --wipe-partitions always "$DISK"
    udevadm settle
    [[ $firmware == uefi ]] && { EFI_PART=$(part "$DISK" 1); mkfs.vfat -F 32 "$EFI_PART"; }
    SWAP_PART=$(part "$DISK" 2)
    ROOT_PART=$(part "$DISK" 3)
  fi
  mkswap "$SWAP_PART"
  mkfs.ext4 -F "$ROOT_PART"
  mount_root "$ROOT_PART"
  mount_rest "$EFI_PART" "$SWAP_PART"
  chronyd -q || true

  local flavour=$INIT
  [[ -n $DESKTOP ]] && flavour=desktop-$INIT
  local file
  file=$(curl -sf "$MIRROR/latest-stage3-amd64-$flavour.txt" | awk '/\.tar\.xz/{print $1; exit}')
  [[ -n $file ]] || die "Could not find the stage3 download."
  cd "$MNT"
  wget -c "$MIRROR/$file" "$MIRROR/$file.asc"
  gpg --import /usr/share/openpgp-keys/gentoo-release.asc
  gpg --verify "${file##*/}.asc" "${file##*/}" || die "Stage3 signature check failed."
  tar xpf "${file##*/}" --xattrs-include='*.*' --numeric-owner -C "$MNT"

  local cores ram jobs
  cores=$(nproc)
  ram=$(awk '/MemTotal/{print int($2/1024/1024)}' /proc/meminfo)
  jobs=$(( ram / 2 < cores ? ram / 2 : cores )); (( jobs < 1 )) && jobs=1
  sed -i 's/^COMMON_FLAGS=.*/COMMON_FLAGS="-march=native -O2 -pipe"/' etc/portage/make.conf
  cat >> etc/portage/make.conf <<CONF
MAKEOPTS="-j$jobs"
USE="dist-kernel"
FEATURES="\${FEATURES} getbinpkg binpkg-request-signature"
GRUB_PLATFORMS="$([[ $firmware == uefi ]] && echo efi-64 || echo pc)"
CONF

  {
    echo "UUID=$(blkid -s UUID -o value "$ROOT_PART") / ext4 defaults,noatime 0 1"
    echo "UUID=$(blkid -s UUID -o value "$SWAP_PART") none swap sw 0 0"
    [[ $firmware == uefi ]] && echo "UUID=$(blkid -s UUID -o value "$EFI_PART") /efi vfat umask=0077 0 2"
    true
  } > etc/fstab

  local FIRMWARE=$firmware
  declare -p MODE EFI_PART SWAP_PART ROOT_PART EXTRA DISK INIT DESKTOP HOST USERNAME TIMEZONE LOCALE KEYMAP VIDEO FIRMWARE ROOT_HASH USER_HASH \
    | sed 's/^declare -[-a-z]* //' > "$MNT/$CONF_NAME"
  cd /
  enter_chroot
}

SELF=$(readlink -f "$0")
if [[ ${1:-} == --inside ]]; then inside; else main "$@"; fi
