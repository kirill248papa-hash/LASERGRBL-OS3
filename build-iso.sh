#!/bin/bash
# ============================================================
#  LASERGRBL OS3 — сборка загрузочного ISO
#  Debian 12 (bookworm) + LXDE + Wine + LASERGRBL + bCNC
#  Версия 11
#
#  Исправлено: перед записью grub.cfg создаётся каталог
#  boot/grub (в v10 из-за его отсутствия падала сборка ISO).
#
#  Запуск: sudo -E ./build-iso.sh
# ============================================================
set -euo pipefail

# ------------------- Настройки -------------------
SUITE="bookworm"
MIRROR="http://deb.debian.org/debian"
WORK="/tmp/laseros-build"
CHROOT="$WORK/chroot"
ISO_TREE="$WORK/iso-tree"
OUT_DIR="$(pwd)/out"
USER_NAME="laser"
USER_PASS="laser"
ROOT_PASS="laser"
HOSTNAME="laseros"
TARGET_ISO="$OUT_DIR/laseros.iso"

log()  { echo; echo "=== [$1] $2 ==="; }
warn() { echo "ВНИМАНИЕ: $*"; }
die()  { echo "ОШИБКА: $*" >&2; exit 1; }

# ---------- 0. Проверка прав ----------
if [ "$(id -u)" -ne 0 ]; then
  die "Скрипт должен запускаться от root. Запускай: sudo -E ./build-iso.sh"
fi

# ---------- 1. Зависимости хоста ----------
log 1/6 "Установка зависимостей на хост"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq debootstrap xorriso squashfs-tools \
  grub-pc-bin grub-common grub-efi-amd64-bin \
  mtools syslinux-common dosfstools rsync wget curl unzip >/dev/null

# ---------- 2. Рабочие каталоги ----------
log 2/6 "Подготовка рабочих каталогов"
rm -rf "$WORK"
mkdir -p "$CHROOT" "$ISO_TREE/boot/grub" "$ISO_TREE/live" "$OUT_DIR"

# ---------- 3. Базовая система ----------
log 3/6 "Базовая система Debian $SUITE (debootstrap)"
debootstrap --arch=amd64 --variant=minbase "$SUITE" "$CHROOT" "$MIRROR"

cp /etc/resolv.conf "$CHROOT/etc/resolv.conf" 2>/dev/null || true
echo "$HOSTNAME" > "$CHROOT/etc/hostname"
echo "127.0.0.1  localhost  $HOSTNAME" > "$CHROOT/etc/hosts"

cat > "$CHROOT/etc/apt/sources.list" <<EOF
deb $MIRROR $SUITE main contrib non-free non-free-firmware
deb $MIRROR $SUITE-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security $SUITE-security main contrib non-free non-free-firmware
EOF

mount --bind /dev      "$CHROOT/dev"
mount --bind /dev/pts  "$CHROOT/dev/pts"
mount -t proc proc     "$CHROOT/proc"
mount -t sysfs sys     "$CHROOT/sys"

cleanup() {
  umount "$CHROOT/dev/pts" "$CHROOT/proc" "$CHROOT/sys" "$CHROOT/dev" 2>/dev/null || true
}
trap cleanup EXIT

# ---------- 4. Настройка системы внутри chroot ----------
log 4/6 "Установка системы и окружения в chroot"

cat > "$CHROOT/root/setup.sh" <<'SETUP'
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive
export HOME=/root
export LANG=C.UTF-8

echo "[1/9] Обновление индексов пакетов"
dpkg --add-architecture i386
apt-get update -qq

echo "[2/9] Ядро, live-boot и графическое окружение"
apt-get install -y -qq --no-install-recommends \
  linux-image-amd64 initramfs-tools live-boot \
  systemd systemd-sysv sudo \
  xserver-xorg xserver-xorg-video-all \
  lxde-core lxde-icon-theme \
  lightdm lightdm-gtk-greeter \
  network-manager network-manager-gnome wpasupplicant \
  plymouth plymouth-themes fonts-dejavu \
  nano less pciutils usbutils ca-certificates curl wget unzip \
  firmware-linux firmware-linux-free \
  > /tmp/apt1.log 2>&1 || { echo "Сбой базовых пакетов:"; tail -60 /tmp/apt1.log; exit 1; }

echo "[3/9] Wine и winetricks (для LASERGRBL)"
apt-get install -y -qq --no-install-recommends \
  wine wine64 wine32 winetricks cabextract xvfb \
  > /tmp/apt2.log 2>&1 || echo "Wine не установился — LASERGRBL работать не будет, останется bCNC (см. /tmp/apt2.log)"

echo "[4/9] Удаление brltty (он перехватывает платы CH340)"
apt-get remove -y -qq brltty >/dev/null 2>&1 || true

echo "[5/9] Пользователь, пароли и автологин"
useradd -m -s /bin/bash -G dialout,audio,video,plugdev,netdev laser 2>/dev/null || true
echo "laser:laser" | chpasswd
echo "root:laser"   | chpasswd
echo "laser ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/laser
chmod 440 /etc/sudoers.d/laser
groupadd -r autologin 2>/dev/null || true
usermod -aG autologin laser

mkdir -p /etc/lightdm/lightdm.conf.d
cat > /etc/lightdm/lightdm.conf.d/50-autologin.conf <<'EOF'
[Seat:*]
autologin-user=laser
autologin-user-timeout=0
autologin-session=LXDE
EOF

echo "[6/9] Plymouth — анимация загрузки"
plymouth-set-default-theme spinner 2>/dev/null \
  || plymouth-set-default-theme glow 2>/dev/null \
  || plymouth-set-default-theme fade-in 2>/dev/null || true
update-initramfs -u >/dev/null 2>&1 || true

echo "[7/9] Правила udev для Arduino (CH340, CP210x, FTDI)"
mkdir -p /etc/udev/rules.d
cat > /etc/udev/rules.d/99-arduino.rules <<'EOF'
# CH340 / CH341
SUBSYSTEM=="tty", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="7523", MODE="0666", SYMLINK+="arduino0"
SUBSYSTEM=="tty", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="7522", MODE="0666", SYMLINK+="arduino0"
# CP210x
SUBSYSTEM=="tty", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60", MODE="0666", SYMLINK+="arduino0"
# FTDI
SUBSYSTEM=="tty", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6001", MODE="0666", SYMLINK+="arduino0"
SUBSYSTEM=="tty", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6015", MODE="0666", SYMLINK+="arduino0"
# Arduino Uno/Mega (оригинальные)
SUBSYSTEM=="tty", ATTRS{idVendor}=="2341", MODE="0666", SYMLINK+="arduino0"
EOF

echo "[8/9] Рабочий стол: справка, установщик, ярлык LASERGRBL"
mkdir -p /home/laser/Desktop /opt/LASERGRBL /usr/local/share/laseros

# Справка "G-code из картинок"
cat > /usr/local/share/laseros/gcode-help.txt <<'EOF'
КАК СДЕЛАТЬ G-КОД ИЗ КАРТИНКИ В LASERGRBL
==========================================
1. Запусти LASERGRBL (ярлык на рабочем столе).
2. Подключи Arduino (гравер на GRBL): File -> Connect, выбери порт.
3. Меню File -> Import Image (или иконка с картинкой на панели).
4. Выбери картинку (png, jpg, bmp) — откроется мастер:
   - режим: Grayscale (сепия/штрих),
   - разрешение: плотность точек на мм,
   - максимальная яркость/контраст — подбери под материал.
5. LaserGRBL сам переведёт картинку в G-код.
6. Нажми Send/Run — станок начнёт гравировку.

В bCNC (если LASERGRBL не запустился):
Tools -> Raster — растеризация картинки в G-код.
EOF
chmod 644 /usr/local/share/laseros/gcode-help.txt
chown laser:laser /usr/local/share/laseros/gcode-help.txt || true

cat > /home/laser/Desktop/Как-сделать-G-код.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=G-код из картинок — справка
Exec=leafpad /usr/local/share/laseros/gcode-help.txt
Terminal=false
Categories=Utility;
EOF
chmod +x /home/laser/Desktop/Как-сделать-G-код.desktop

# Установщик на диск
cat > /usr/local/bin/install-to-disk <<'EOF'
#!/bin/bash
# Установка LASERGRBL OS на жёсткий диск из live-сессии.
set -e
if [ "$(id -u)" -ne 0 ]; then exec sudo -E bash "$0" "$@"; fi

echo "=== Установка LASERGRBL OS на диск ==="
echo
lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,MODEL
echo
read -p "Введите имя диска для установки (например sda или nvme0n1): " DISK
DISK="/dev/$DISK"
[ -b "$DISK" ] || { echo "Диск $DISK не найден!"; exit 1; }
echo
echo "!!! ВСЁ НА ДИСКЕ $DISK БУДЕТ СТЁРТО !!!"
read -p "Для подтверждения введите ДА: " ANSWER
[ "$ANSWER" = "ДА" ] || { echo "Отменено."; exit 1; }

read -p "Загрузка UEFI или BIOS? [B/U, по умолчанию B]: " MODE
MODE="${MODE:-B}"

echo "[1/5] Разметка диска"
if [ "$MODE" = "U" ]; then
  parted -s "$DISK" mklabel gpt
  parted -s "$DISK" mkpart primary fat32 1MiB 513MiB
  parted -s "$DISK" set 1 esp on
  parted -s "$DISK" mkpart primary ext4 513MiB 100%
  mkfs.vfat -F32 "${DISK}p1"
  mkfs.ext4 -F "${DISK}p2"
  ROOTPART="${DISK}p2"; EFIPART="${DISK}p1"
else
  parted -s "$DISK" mklabel msdos
  parted -s "$DISK" mkpart primary ext4 1MiB 100%
  mkfs.ext4 -F "${DISK}1"
  ROOTPART="${DISK}1"; EFIPART=""
fi

echo "[2/5] Монтирование и копирование системы"
mkdir -p /mnt/target
mount "$ROOTPART" /mnt/target
[ -n "$EFIPART" ] && { mkdir -p /mnt/target/boot/efi; mount "$EFIPART" /mnt/target/boot/efi; }

rsync -aHAX --exclude=/proc --exclude=/sys --exclude=/dev \
      --exclude=/run --exclude=/tmp --exclude=/mnt \
      --exclude=/media --exclude=/lost+found \
      / /mnt/target/

mkdir -p /mnt/target/{proc,sys,dev,run,tmp,mnt,media}

echo "[3/5] fstab по UUID"
ROOTUUID=$(blkid -s UUID -o value "$ROOTPART")
grep -v "$ROOTPART" /etc/fstab > /mnt/target/etc/fstab 2>/dev/null || true
echo "UUID=$ROOTUUID / ext4 defaults,noatime 0 1" >> /mnt/target/etc/fstab
if [ -n "$EFIPART" ]; then
  EFIUUID=$(blkid -s UUID -o value "$EFIPART")
  echo "UUID=$EFIUUID /boot/efi vfat defaults 0 2" >> /mnt/target/etc/fstab
fi

echo "[4/5] Установка GRUB"
mount --bind /dev      /mnt/target/dev
mount --bind /dev/pts  /mnt/target/dev/pts
mount -t proc proc     /mnt/target/proc
mount -t sysfs sys     /mnt/target/sys
mount --bind /run      /mnt/target/run

if [ "$MODE" = "U" ]; then
  chroot /mnt/target grub-install --target=x86_64-efi \
    --efi-directory=/boot/efi --bootloader-id=LASERGRBL_OS --recheck
else
  chroot /mnt/target grub-install --target=i386-pc "$DISK" --recheck
fi
chroot /mnt/target update-grub 2>/dev/null || true

echo "[5/5] Готово!"
echo "Система установлена на $DISK. Можно перезагружаться без флешки."
umount /mnt/target/dev/pts /mnt/target/proc /mnt/target/sys /mnt/target/dev /mnt/target/run 2>/dev/null || true
[ -n "$EFIPART" ] && umount /mnt/target/boot/efi 2>/dev/null || true
umount /mnt/target 2>/dev/null || true
EOF
chmod +x /usr/local/bin/install-to-disk

cat > /home/laser/Desktop/Установить-на-диск.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Установить на диск
Comment=Установить LASERGRBL OS на жёсткий диск станка
Exec=xterm -hold -e /usr/local/bin/install-to-disk
Terminal=false
Categories=System;
Icon=drive-removable-media
EOF
chmod +x /home/laser/Desktop/Установить-на-диск.desktop
chown -R laser:laser /home/laser/Desktop || true

echo "[9/9] Ярлык LASERGRBL (ставится после установки программы)"

# Очистка кэша apt и man-страниц — меньше вес squashfs
apt-get clean
rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb \
       /usr/share/man/* /usr/share/doc/* 2>/dev/null || true
SETUP

chmod +x "$CHROOT/root/setup.sh"

if ! chroot "$CHROOT" /root/setup.sh; then
  die "Настройка chroot завершилась с ошибкой — смотри лог выше"
fi
rm -f "$CHROOT/root/setup.sh"

# ---------- 5. LASERGRBL ----------
log 5/6 "Установка LASERGRBL"

# Если пользователь положил exe в папку project — берём его
if [ -d "./project" ]; then
  find ./project -iname "*.exe" -exec cp {} "$CHROOT/opt/LASERGRBL/" \; 2>/dev/null || true
fi

EXE_FOUND=$(find "$CHROOT/opt/LASERGRBL" -iname "LaserGRBL.exe" 2>/dev/null | head -n1 || true)
if [ -z "$EXE_FOUND" ]; then
  echo "LaserGRBL.exe не найден в project/ — скачиваю с GitHub"
  LATEST=$(curl -s https://api.github.com/repos/arkypita/LaserGRBL/releases/latest \
           | grep -o '"browser_download_url": *"[^"]*zip"' \
           | grep -o 'https[^"]*' | head -n1 || true)
  if [ -n "$LATEST" ]; then
    wget -q -O /tmp/lasergrbl.zip "$LATEST"
    unzip -o -q /tmp/lasergrbl.zip -d "$CHROOT/opt/LASERGRBL"
    rm -f /tmp/lasergrbl.zip
    EXE_FOUND=$(find "$CHROOT/opt/LASERGRBL" -iname "LaserGRBL.exe" 2>/dev/null | head -n1 || true)
  else
    warn "Не удалось получить ссылку на релиз LaserGRBL"
  fi
fi

if [ -n "$EXE_FOUND" ]; then
  echo "LaserGRBL найден: $EXE_FOUND — настраиваю Wine"
  cat > "$CHROOT/root/lasergbl-setup.sh" <<'WINESETUP'
#!/bin/bash
set -e
export HOME=/home/laser
export WINEPREFIX=/home/laser/.wine
export LANG=C.UTF-8
mkdir -p "$WINEPREFIX"
chown -R laser:laser "$HOME"

echo "Инициализация Wine-префикса (32-бит)"
sudo -u laser wineboot -u >/dev/null 2>&1 || true

echo "Установка .NET Framework 4.8 (может занять 5-15 минут)"
if xvfb-run -a sudo -u laser winetricks -q dotnet48; then
  echo "dotnet48: OK"
else
  echo "dotnet48 не установился — LASERGRBL может не запуститься. Останется bCNC."
fi

cat > /home/laser/Desktop/LASERGRBL.desktop <<EOF
[Desktop Entry]
Type=Application
Name=LASERGRBL
Exec=wine /opt/LASERGRBL/LaserGRBL.exe
Terminal=false
Categories=Utility;Engineering;
Icon=wine
EOF
chmod +x /home/laser/Desktop/LASERGRBL.desktop
chown -R laser:laser /home/laser/Desktop
WINESETUP
  chmod +x "$CHROOT/root/lasergbl-setup.sh"
  chroot "$CHROOT" /root/lasergbl-setup.sh || warn "Настройка Wine прошла с ошибками — см. лог"
  rm -f "$CHROOT/root/lasergbl-setup.sh"
else
  warn "LaserGRBL не скачался — ставлю bCNC как рабочую программу"
  cat > "$CHROOT/root/bcnc-setup.sh" <<'BCNC'
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get install -y -qq python3 python3-pip python3-serial python3-tk >/dev/null 2>&1 || true
pip3 install --break-system-packages bCNC 2>/dev/null || pip3 install bCNC 2>/dev/null || true
cat > /home/laser/Desktop/bCNC.desktop <<EOF
[Desktop Entry]
Type=Application
Name=bCNC
Exec=bCNC
Terminal=false
Categories=Utility;Engineering;
EOF
chmod +x /home/laser/Desktop/bCNC.desktop
chown -R laser:laser /home/laser/Desktop
BCNC
  chmod +x "$CHROOT/root/bcnc-setup.sh"
  chroot "$CHROOT" /root/bcnc-setup.sh || warn "bCNC не установился"
  rm -f "$CHROOT/root/bcnc-setup.sh"
fi

# ---------- 6. Сборка ISO ----------
log 6/6 "Сборка ISO через grub-mkrescue"

echo "Копирую ядро и initrd в ISO-дерево"
KERNEL=$(ls "$CHROOT/boot/vmlinuz-"* 2>/dev/null | sort -V | tail -n1) \
  || die "Ядро не найдено в chroot/boot"
INITRD=$(ls "$CHROOT/boot/initrd.img-"* 2>/dev/null | sort -V | tail -n1) \
  || die "initrd не найден в chroot/boot"
cp "$KERNEL"  "$ISO_TREE/live/vmlinuz"
cp "$INITRD"  "$ISO_TREE/live/initrd.img"
chmod 644 "$ISO_TREE/live/vmlinuz" "$ISO_TREE/live/initrd.img"

# Ключевое исправление v11: каталог boot/grub создаётся явно перед записью grub.cfg
mkdir -p "$ISO_TREE/boot/grub"

cat > "$ISO_TREE/boot/grub/grub.cfg" <<EOF
set timeout=3
set default=0

menuentry "LASERGRBL OS3 (графика)" {
    linux /live/vmlinuz boot=live quiet splash
    initrd /live/initrd.img
}

menuentry "LASERGRBL OS3 (текстовая загрузка, если splash завис)" {
    linux /live/vmlinuz boot=live nomodeset text
    initrd /live/initrd.img
}
EOF

echo "Собираю squashfs (это самая долгая часть, ждём)"
mksquashfs "$CHROOT" "$ISO_TREE/live/filesystem.squashfs" \
  -comp zstd -Xcompression-level 19 -noappend -e proc -e sys -e dev -e run -e tmp

echo "Создаю ISO"
grub-mkrescue -o "$TARGET_ISO" "$ISO_TREE" \
  --compress=zstd -- -volid LASERGRBL_OS3

echo "Проверяю ISO"
test -f "$TARGET_ISO" || die "ISO не создан!"
ISO_SIZE=$(stat -c%s "$TARGET_ISO")
if [ "$ISO_SIZE" -lt 100000000 ]; then
  die "ISO подозрительно маленький ($ISO_SIZE байт)"
fi

echo "Проверяю squashfs внутри ISO"
mkdir -p /tmp/check_squashfs
xorriso -osirrox on -indev "$TARGET_ISO" \
  -extract /live/filesystem.squashfs /tmp/check_squashfs >/dev/null 2>&1 \
  || die "Не удалось извлечь squashfs из ISO — образ битый"

echo
echo "=== ГОТОВО: ISO собран и проверен ==="
ls -lh "$TARGET_ISO"
echo
echo "ISO готов: $TARGET_ISO"
rm -rf /tmp/check_squashfs
