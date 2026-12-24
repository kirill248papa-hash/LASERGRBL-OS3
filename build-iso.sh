#!/usr/bin/env bash
###############################################################
# LASERGRBL OS3 — сборка ISO, версия 10
# Debian 12 (bookworm) + LXDE + Plymouth + Wine + LaserGRBL
#   - анимация загрузки (Plymouth, quiet splash)
#   - автоопределение Arduino (udev-правила, CH340/CP210x/FTDI, без brltty)
#   - LaserGRBL из папки project или с GitHub + Wine/.NET 4.8
#   - запасной G-code отправитель: bCNC
#   - установка на жёсткий диск (ярлык «Установить на диск»)
#   - пользователь laser, пароль laser; root: laser
###############################################################

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "Скрипт должен запускаться от root" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SUITE="bookworm"
MIRROR="http://deb.debian.org/debian"
CHROOT="/tmp/laseros-chroot"
WORK="/tmp/laseros-iso-tree"
OUT="$SCRIPT_DIR/out"
ISO_NAME="laseros.iso"

export DEBIAN_FRONTEND=noninteractive

echo "=== [1/6] Подготовка ==="
rm -rf "$CHROOT" "$WORK"
mkdir -p "$OUT" "$CHROOT" "$WORK/live/boot/grub"

echo "=== [2/6] debootstrap базовой системы ==="
debootstrap --arch=amd64 --variant=minbase "$SUITE" "$CHROOT" "$MIRROR"

mount --bind /dev  "$CHROOT/dev"  || true
mount -t proc proc "$CHROOT/proc" || true
mount --bind /sys  "$CHROOT/sys"  || true

cat > "$CHROOT/etc/resolv.conf" <<'EOF'
nameserver 8.8.8.8
nameserver 1.1.1.1
EOF

cat > "$CHROOT/etc/apt/sources.list" <<EOF
deb $MIRROR $SUITE main contrib non-free non-free-firmware
deb $MIRROR ${SUITE}-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security ${SUITE}-security main contrib non-free non-free-firmware
EOF

cat > "$CHROOT/etc/hostname" <<'EOF'
laseros
EOF
cat > "$CHROOT/etc/hosts" <<'EOF'
127.0.0.1 localhost
127.0.1.1 laseros
EOF

# пользовательский LaserGRBL из репозитория (если есть)
if [ -d "$SCRIPT_DIR/project" ]; then
  echo "Найдена папка project — копирую в образ"
  rm -rf "$CHROOT/opt/project"
  cp -r "$SCRIPT_DIR/project" "$CHROOT/opt/project"
fi

echo "=== [3/6] Установка системы и окружения в chroot ==="
cat > "$CHROOT/root/setup.sh" <<'SETUP_EOF'
#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "--- apt update ---"
apt-get update
apt-get -y install ca-certificates curl gnupg unzip locales tzdata

echo "--- локаль и время ---"
sed -i 's/^# *ru_RU.UTF-8 UTF-8/ru_RU.UTF-8 UTF-8/' /etc/locale.gen
sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
update-locale LANG=ru_RU.UTF-8 LC_ALL=ru_RU.UTF-8
ln -sf /usr/share/zoneinfo/Asia/Yakutsk /etc/localtime

echo "--- i386 для Wine ---"
dpkg --add-architecture i386
apt-get update

echo "--- установка системы (без initscripts, Debian 12) ---"
apt-get -y install --no-install-recommends \
  linux-image-amd64 linux-headers-amd64 live-boot systemd-sysv \
  sudo network-manager network-manager-gnome \
  xserver-xorg xserver-xorg-video-all xserver-xorg-input-all \
  lxde-core lightdm lightdm-gtk-greeter lxterminal \
  plymouth plymouth-themes plymouth-label \
  fonts-dejavu fonts-liberation \
  xterm mousepad arandr file-roller \
  pciutils usbutils xdg-user-dirs \
  dosfstools e2fsprogs parted rsync \
  grub-common grub-pc-bin grub-efi-amd64-bin os-prober \
  firmware-linux-free firmware-linux-nonfree \
  wine wine64 wine32 winetricks cabextract xvfb \
  git python3 python3-pip python3-serial python3-pil

echo "--- удаление brltty (перехватывает Arduino CH340) ---"
apt-get -y purge brltty || true

echo "--- пользователи и пароли ---"
useradd -m -s /bin/bash -G sudo,dialout laser || true
echo "laser:laser" | chpasswd
echo "root:laser" | chpasswd

echo "--- автологин LightDM ---"
groupadd -r autologin 2>/dev/null || true
gpasswd -a laser autologin 2>/dev/null || true
mkdir -p /etc/lightdm/lightdm.conf.d
cat > /etc/lightdm/lightdm.conf.d/50-autologin.conf <<'DMEOF'
[Seat:*]
autologin-user=laser
autologin-user-timeout=0
DMEOF

echo "--- анимация загрузки: Plymouth ---"
plymouth-set-default-theme spinner || true
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"/' /etc/default/grub || true

echo "--- правила udev для Arduino ---"
cat > /etc/udev/rules.d/99-arduino.rules <<'UDEVEOF'
SUBSYSTEM=="tty", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="7523", MODE="0666", SYMLINK+="arduino0"
SUBSYSTEM=="tty", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60", MODE="0666", SYMLINK+="arduino1"
SUBSYSTEM=="tty", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6001", MODE="0666", SYMLINK+="arduino2"
SUBSYSTEM=="tty", ATTRS{idVendor}=="2341", MODE="0666", SYMLINK+="arduino3"
SUBSYSTEM=="tty", ATTRS{idVendor}=="2a03", MODE="0666", SYMLINK+="arduino4"
UDEVEOF

echo "--- LaserGRBL ---"
mkdir -p /opt/lasergrbl
if [ -f /opt/project/LaserGRBL.exe ]; then
  cp -r /opt/project/. /opt/lasergrbl/
elif [ -f /opt/project/*/LaserGRBL.exe ]; then
  cp -r /opt/project/. /opt/lasergrbl/
else
  URL=$(curl -s https://api.github.com/repos/arkasp/LaserGRBL/releases/latest \
        | grep -o '"browser_download_url": *"[^"]*\.zip"' \
        | head -n1 | cut -d'"' -f4 || true)
  if [ -n "${URL:-}" ]; then
    echo "Скачиваю LaserGRBL: $URL"
    curl -sL -o /tmp/lasergrbl.zip "$URL"
    unzip -oq /tmp/lasergrbl.zip -d /opt/lasergrbl
  else
    echo "ПРЕДУПРЕЖДЕНИЕ: LaserGRBL не найден ни в project, ни на GitHub"
  fi
fi

echo "--- Wine: .NET 4.8 для LaserGRBL (долго, 5-15 минут) ---"
if [ -f /opt/lasergrbl/LaserGRBL.exe ]; then
  sudo -u laser -H bash -c 'export WINEPREFIX=/home/laser/.wine; \
    xvfb-run -a winetricks --unattended dotnet48' \
    || echo "ПРЕДУПРЕЖДЕНИЕ: dotnet48 не установился — LaserGRBL может не запуститься"
  mkdir -p /home/laser/Desktop /etc/skel/Desktop
  cat > /home/laser/Desktop/LASERGRBL.desktop <<'DESKEOF'
[Desktop Entry]
Type=Application
Name=LASERGRBL
Exec=sh -c 'cd /opt/lasergrbl && wine LaserGRBL.exe'
Icon=wine
Terminal=false
Categories=Utility;Engineering;
DESKEOF
  chmod +x /home/laser/Desktop/LASERGRBL.desktop
  chown -R laser:laser /home/laser
else
  echo "--- запасной вариант: bCNC ---"
  git clone --depth 1 https://github.com/vlachoudis/bCNC.git /opt/bCNC || true
  cat > /usr/local/bin/bcnc <<'BCEOF'
#!/bin/bash
exec python3 /opt/bCNC/bCNC.py "$@"
BCEOF
  chmod +x /usr/local/bin/bcnc
  mkdir -p /home/laser/Desktop /etc/skel/Desktop
  cat > /home/laser/Desktop/bCNC.desktop <<'DESKEOF'
[Desktop Entry]
Type=Application
Name=bCNC
Exec=bcnc
Icon=applications-engineering
Terminal=false
Categories=Utility;Engineering;
DESKEOF
  chmod +x /home/laser/Desktop/bCNC.desktop
  chown -R laser:laser /home/laser
fi

echo "--- генератор G-кода из картинок ---"
# В LASERGRBL: меню File -> Import Image.
# В bCNC: Tools -> Raster. Дополнительно кладём справку на рабочий стол.
cat > /home/laser/Desktop/СПРАВКА-G-code.desktop <<'HELPEOF'
[Desktop Entry]
Type=Application
Name=Справка: G-code из картинок
Exec=sh -c 'echo "G-code из картинки:"; echo "LASERGRBL: меню File -> Import Image"; echo "bCNC: Tools -> Raster"; read' 
Terminal=true
HELPEOF
chmod +x /home/laser/Desktop/СПРАВКА-G-code.desktop
chown -R laser:laser /home/laser

echo "--- скрипт установки на диск ---"
cat > /usr/local/bin/laseros-install <<'INSEOF'
#!/bin/bash
set -e
echo "Диски в системе:"
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT
echo
read -r -p "Введите имя диска (например sda): " D
DISK="/dev/$D"
[ -b "$DISK" ] || { echo "Диск не найден"; exit 1; }
read -r -p "ВНИМАНИЕ: $DISK будет ПОЛНОСТЬЮ стёрт. Введите ДА: " C
[ "$C" = "ДА" ] || { echo "Отменено"; exit 1; }

echo "=== Разметка ==="
wipefs -a "$DISK"
parted -s "$DISK" mklabel gpt \
  mkpart ESP fat32 1MiB 513MiB set 1 esp on \
  mkpart root ext4 513MiB 100%
P1="${DISK}p1"; P2="${DISK}p2"
[ -b "$P1" ] || { P1="${DISK}1"; P2="${DISK}2"; }
mkfs.vfat -F32 "$P1"
mkfs.ext4 -F "$P2"

echo "=== Копирование системы ==="
mount "$P2" /mnt
mkdir -p /mnt/boot/efi
mount "$P1" /mnt/boot/efi
rsync -aHAX --info=progress2 \
  --exclude=/proc --exclude=/sys --exclude=/dev --exclude=/run \
  --exclude=/mnt --exclude=/media --exclude=/tmp --exclude=/lost+found \
  / /mnt/

R_UUID=$(blkid -s UUID -o value "$P2")
E_UUID=$(blkid -s UUID -o value "$P1")
cat > /mnt/etc/fstab <<FSTEOF
UUID=$R_UUID / ext4 defaults,noatime 0 1
UUID=$E_UUID /boot/efi vfat umask=0077 0 2
FSTEOF

mount --bind /dev  /mnt/dev
mount -t proc proc /mnt/proc
mount --bind /sys  /mnt/sys
if [ -d /sys/firmware/efi ]; then
  echo "=== GRUB: UEFI ==="
  chroot /mnt grub-install --target=x86_64-efi --efi-directory=/boot/efi \
    --bootloader-id=LASERGRBL-OS3 || true
else
  echo "=== GRUB: BIOS ==="
  chroot /mnt grub-install --target=i386-pc "$DISK" || true
fi
chroot /mnt update-grub
umount -l /mnt/dev /mnt/proc /mnt/sys /mnt/boot/efi /mnt 2>/dev/null || true
echo "=== ГОТОВО: система установлена на $DISK. Можно перезагружаться ==="
INSEOF
chmod +x /usr/local/bin/laseros-install

cat > /home/laser/Desktop/install-to-disk.desktop <<'INSEOF2'
[Desktop Entry]
Type=Application
Name=Установить на диск
Exec=sudo /usr/local/bin/laseros-install
Icon=drive-harddisk
Terminal=true
Categories=System;
INSEOF2
chmod +x /home/laser/Desktop/install-to-disk.desktop
chown -R laser:laser /home/laser

echo "--- очистка machine-id ---"
truncate -s 0 /etc/machine-id 2>/dev/null || true
rm -f /var/lib/dbus/machine-id 2>/dev/null || true

echo "Базовая система успешно установлена."
SETUP_EOF

chmod +x "$CHROOT/root/setup.sh"
chroot "$CHROOT" /bin/bash /root/setup.sh

echo "=== [4/6] Очистка и упаковка squashfs ==="
rm -f "$CHROOT/root/setup.sh"
rm -rf "$CHROOT/tmp/"* "$CHROOT/var/lib/apt/lists/"* "$CHROOT/var/cache/apt/archives/"*.deb 2>/dev/null || true
truncate -s 0 "$CHROOT/etc/machine-id" 2>/dev/null || true

umount -l "$CHROOT/dev" "$CHROOT/proc" "$CHROOT/sys" 2>/dev/null || true

mksquashfs "$CHROOT" "$OUT/squashfs.img" \
  -comp zstd -Xcompression-level 19 -noappend \
  -e proc -e sys -e dev -e run -e tmp

echo "=== [5/6] Сборка ISO через grub-mkrescue ==="
KVER=$(ls -1 "$CHROOT/boot" | grep '^vmlinuz-' | sort -V | tail -n1)
KV="${KVER#vmlinuz-}"
cp "$CHROOT/boot/vmlinuz-$KV"   "$WORK/live/vmlinuz"
cp "$CHROOT/boot/initrd.img-$KV" "$WORK/live/initrd.img"
cp "$OUT/squashfs.img" "$WORK/live/filesystem.squashfs"

cat > "$WORK/boot/grub/grub.cfg" <<'GRUBEOF'
set timeout=5
set default=0
menuentry "LASERGRBL OS3" {
  linux /live/vmlinuz boot=live quiet splash
  initrd /live/initrd.img
}
menuentry "LASERGRBL OS3 (текстовая загрузка)" {
  linux /live/vmlinuz boot=live
  initrd /live/initrd.img
}
GRUBEOF

grub-mkrescue -o "$OUT/$ISO_NAME" "$WORK" -- -volid LASERGRBL_OS3

echo "=== [6/6] Проверка ==="
rm -rf /tmp/check_squashfs
xorriso -osirrox on -indev "$OUT/$ISO_NAME" -extract /live/filesystem.squashfs /tmp/check_squashfs
unsquashfs -s /tmp/check_squashfs > /dev/null
rm -rf /tmp/check_squashfs

echo "=== ГОТОВО: ISO собран и проверен ==="
ls -lh "$OUT"
