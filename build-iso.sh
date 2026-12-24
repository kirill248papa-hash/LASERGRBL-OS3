#!/bin/bash
# ==========================================================
# LASERGRBL OS3 — build-iso.sh v9
# Живой ISO с: LXDE, Plymouth (анимация загрузки), LaserGRBL
# под Wine (+ bCNC как запасной), автоопределением Arduino,
# установщиком на жёсткий диск и генератором G-кода из картинок.
# ==========================================================
set -e
export DEBIAN_FRONTEND=noninteractive

if [ "$(id -u)" -ne 0 ]; then
  echo "Скрипт должен запускаться от root"; exit 1
fi

CH=/tmp/laseros-chroot
OUTDIR=out
mkdir -p "$OUTDIR"

echo "=== [1/9] Зависимости хоста ==="
apt-get update -qq
apt-get install -y -qq debootstrap squashfs-tools xorriso \
  grub-pc-bin grub-common mtools unzip >/dev/null

echo "=== [2/9] Очистка и debootstrap (базовая система) ==="
rm -rf "$CH"
debootstrap --variant=minbase stable "$CH" http://deb.debian.org/debian

mount --bind /dev  "$CH/dev"  2>/dev/null || true
mount --bind /proc "$CH/proc" 2>/dev/null || true
mount --bind /sys  "$CH/sys"  2>/dev/null || true
cp /etc/resolv.conf "$CH/etc/resolv.conf"

# Если в репозитории есть папка project — отдаём её внутрь
if [ -d project ]; then
  mkdir -p "$CH/tmp/project"
  cp -a project/. "$CH/tmp/project/"
fi

echo "=== [3/9] Установка системы и окружения в chroot ==="
chroot "$CH" bash -e <<'CHROOT1'
export DEBIAN_FRONTEND=noninteractive
echo "laseros" > /etc/hostname
dpkg --add-architecture i386
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  linux-image-amd64 live-boot systemd-sysv sudo \
  lxde-core lightdm lightdm-gtk-greeter \
  networkmanager network-manager-gnome \
  xterm mousepad pcmanfm xdg-utils \
  plymouth plymouth-themes plymouth-label \
  xvfb \
  wine wine32 wine64 winetricks cabextract unzip p7zip-full \
  python3 python3-pip python3-tk python3-serial \
  parted dosfstools rsync \
  grub-efi-amd64-bin grub-pc-bin \
  firmware-linux-free >/dev/null

# --- Пользователь и пароли ---
useradd -m -s /bin/bash -G dialout laser
echo "laser:laser" | chpasswd
echo "root:laser"  | chpasswd
echo "laser ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/laser
chmod 440 /etc/sudoers.d/laser

# --- Автологин в графике ---
mkdir -p /etc/lightdm
cat > /etc/lightdm/lightdm.conf <<EOF
[Seat:*]
autologin-user=laser
autologin-user-timeout=0
autologin-session=lxde
user-session=lxde
EOF

# --- Автоопределение Arduino ---
# Убираем brltty: он перехватывает платы CH340
apt-get purge -y -qq brltty >/dev/null 2>&1 || true
cat > /etc/udev/rules.d/99-arduino.rules <<'EOF'
# Arduino (официальные)
SUBSYSTEM=="tty", ATTRS{idVendor}=="2341", MODE="0666", SYMLINK+="arduino%n"
# CH340/CH341
SUBSYSTEM=="tty", ATTRS{idVendor}=="1a86", MODE="0666", SYMLINK+="arduino%n"
# CP210x
SUBSYSTEM=="tty", ATTRS{idVendor}=="10c4", MODE="0666", SYMLINK+="arduino%n"
# FTDI
SUBSYSTEM=="tty", ATTRS{idVendor}=="0403", MODE="0666", SYMLINK+="arduino%n"
EOF

# --- Анимация загрузки (Plymouth) ---
plymouth-set-default-theme spinner
update-initramfs -u >/dev/null 2>&1

# --- Запасной контроллер bCNC ---
pip3 install --break-system-packages bCNC >/dev/null 2>&1 \
  || pip3 install bCNC >/dev/null 2>&1 || true
CHROOT1

echo "=== [4/9] LaserGRBL: скачивание и установка ==="
chroot "$CH" bash -e <<'CHROOT2'
export DEBIAN_FRONTEND=noninteractive
mkdir -p /opt/LaserGRBL
GOT=0
if wget -q --timeout=60 -O /tmp/lasergrbl.zip \
     https://github.com/LaserGRBL/LaserGRBL/releases/latest/download/LaserGRBL.zip; then
  if unzip -o -q /tmp/lasergrbl.zip -d /opt/LaserGRBL; then GOT=1; fi
fi
if [ "$GOT" -eq 0 ] && ls /tmp/project/*.exe >/dev/null 2>&1; then
  cp /tmp/project/*.exe /opt/LaserGRBL/LaserGRBL.exe
  GOT=1
  echo "LaserGRBL взят из папки project"
fi
if [ "$GOT" -eq 1 ] && [ -f /opt/LaserGRBL/LaserGRBL.exe ]; then
  echo "LaserGRBL: файлы на месте"
else
  echo "ПРЕДУПРЕЖДЕНИЕ: LaserGRBL не найден — останется только bCNC"
fi
CHROOT2

echo "=== [5/9] Wine-префикс: .NET для LaserGRBL (это долго, 5-15 минут) ==="
cat > "$CH/opt/setup-wine.sh" <<'WINESETUP'
#!/bin/bash
export HOME=/home/laser
export WINEPREFIX=/home/laser/.wine
export WINEARCH=win32
export WINEDEBUG=-all
wineboot -i >/dev/null 2>&1 || true
sleep 5
wineserver -w >/dev/null 2>&1 || true
if xvfb-run -a winetricks -q dotnet48; then
  echo "dotnet48: OK"
else
  echo "ПРЕДУПРЕЖДЕНИЕ: dotnet48 не установился — LaserGRBL может не запуститься"
fi
wineserver -w >/dev/null 2>&1 || true
# Сопоставление COM-порта для Arduino
wine reg add 'HKCU\Software\Wine\Ports' /v COM1 /t REG_SZ /d '/dev/ttyUSB0' /f >/dev/null 2>&1 || true
echo "Wine-префикс готов"
WINESETUP
chmod +x "$CH/opt/setup-wine.sh"
chroot "$CH" su laser -c 'xvfb-run -a /opt/setup-wine.sh' || true

echo "=== [6/9] Ярлыки и установщик на диск ==="
cat > "$CH/usr/local/bin/laseros-install" <<'INSTALLER'
#!/bin/bash
# LASERGRBL OS3 — установка системы на жёсткий диск
set -e
export DEBIAN_FRONTEND=noninteractive
if [ "$(id -u)" -ne 0 ]; then exec sudo bash "$0" "$@"; fi
echo "=== Диски в системе: ==="
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT
echo ""
read -p "Имя диска для установки (например sda): " D
DISK="/dev/$D"
[ -b "$DISK" ] || { echo "Диск $DISK не найден!"; exit 1; }
read -p "ВНИМАНИЕ: все данные на $DISK будут стёрты. Введите ДА: " OK
[ "$OK" = "ДА" ] || { echo "Отменено."; exit 1; }

case "$D" in
  *[0-9]) P1="${DISK}p1"; P2="${DISK}p2" ;;
  *)      P1="${DISK}1"; P2="${DISK}2" ;;
esac

echo "=== Разметка $DISK ==="
parted -s "$DISK" mklabel msdos
parted -s "$DISK" mkpart primary fat32 1MiB 513MiB
parted -s "$DISK" set 1 esp on
parted -s "$DISK" mkpart primary ext4 513MiB 100%
sleep 2
mkfs.vfat -F32 "$P1"
mkfs.ext4 -F "$P2"

echo "=== Копирование системы (несколько минут) ==="
mkdir -p /mnt/target/boot/efi
mount "$P2" /mnt/target
mount "$P1" /mnt/target/boot/efi
rsync -a --exclude '/proc/*' --exclude '/sys/*' --exclude '/dev/*' \
  --exclude '/tmp/*' --exclude '/mnt/*' --exclude '/run/*' \
  --exclude '/media/*' --exclude '/lost+found' / /mnt/target/
mkdir -p /mnt/target/{proc,sys,dev,tmp,mnt,media,run}

ROOTUUID=$(blkid -s UUID -o value "$P2")
ESPUUID=$(blkid -s UUID -o value "$P1")
cat > /mnt/target/etc/fstab <<FSTAB
UUID=$ROOTUUID / ext4 defaults 0 1
UUID=$ESPUUID /boot/efi vfat umask=0077 0 2
FSTAB

echo "=== GRUB ==="
grub-install --target=x86_64-efi --efi-directory=/mnt/target/boot/efi \
  --boot-directory=/mnt/target/boot --removable --no-nvram "$DISK" \
  && echo "UEFI-загрузчик: OK" || echo "UEFI-загрузчик не установлен"
grub-install --target=i386-pc --boot-directory=/mnt/target/boot "$DISK" \
  && echo "BIOS-загрузчик: OK" || echo "BIOS-загрузчик не установлен"

cat > /mnt/target/boot/grub/grub.cfg <<GRUB
set default=0
set timeout=5
menuentry "LASERGRBL OS3" {
  search --no-floppy --fs-uuid --set=root $ROOTUUID
  linux /vmlinuz root=UUID=$ROOTUUID quiet splash
  initrd /initrd.img
}
GRUB
cp /boot/vmlinuz-* /mnt/target/vmlinuz
cp /boot/initrd.img-* /mnt/target/initrd.img

umount /mnt/target/boot/efi
umount /mnt/target
echo "=== ГОТОВО: система установлена на $DISK ==="
echo "Пароли: laser/laser и root/laser. Перезагрузи и загрузись с диска."
INSTALLER
chmod +x "$CH/usr/local/bin/laseros-install"

# --- Ярлыки на рабочий стол ---
mkdir -p "$CH/home/laser/Desktop" "$CH/usr/share/applications"
cat > "$CH/usr/share/applications/lasergrbl.desktop" <<'DESK1'
[Desktop Entry]
Name=LASERGRBL
Comment=Управление лазерным станком
Exec=env WINEPREFIX=/home/laser/.wine wine /opt/LaserGRBL/LaserGRBL.exe
Type=Application
Categories=Utility;Engineering;
DESK1
cat > "$CH/usr/share/applications/bcnc.desktop" <<'DESK2'
[Desktop Entry]
Name=bCNC (запасной)
Comment=G-code отправитель для станка
Exec=bcnc
Type=Application
Categories=Utility;Engineering;
DESK2
cat > "$CH/usr/share/applications/install2disk.desktop" <<'DESK3'
[Desktop Entry]
Name=Установить на диск
Comment=Установка LASERGRBL OS3 на жёсткий диск
Exec=lxterminal --command="sudo /usr/local/bin/laseros-install"
Type=Application
Categories=System;
DESK3
cp "$CH/usr/share/applications/"*.desktop "$CH/home/laser/Desktop/"
chroot "$CH" chown -R laser:laser /home/laser/Desktop

echo "=== [7/9] Очистка и упаковка squashfs (видно прогресс) ==="
umount -l "$CH/dev"  2>/dev/null || true
umount -l "$CH/proc" 2>/dev/null || true
umount -l "$CH/sys"  2>/dev/null || true
# Убираем мусор, чтобы образ не толстел
chroot "$CH" bash -c 'apt-get clean; rm -rf /var/lib/apt/lists/* /tmp/* 2>/dev/null; true'
rm -f "$CH/root.squashfs"
mksquashfs "$CH" "$OUTDIR/root.squashfs" \
  -comp zstd -Xcompression-level 15 -b 1M -noappend </dev/null

echo "=== [8/9] Сборка ISO через grub-mkrescue ==="
ISOTREE=/tmp/laseros-iso-tree
rm -rf "$ISOTREE"
mkdir -p "$ISOTREE/live" "$ISOTREE/boot/grub"
cp "$OUTDIR/root.squashfs" "$ISOTREE/live/filesystem.squashfs"
cp "$CH"/boot/vmlinuz-*  "$ISOTREE/boot/vmlinuz"
cp "$CH"/boot/initrd.img-* "$ISOTREE/boot/initrd.img"

cat > "$ISOTREE/boot/grub/grub.cfg" <<'GRUBLIVE'
set timeout=5
set default=0
menuentry "LASERGRBL OS3 (Live)" {
  linux /boot/vmlinuz boot=live quiet splash
  initrd /boot/initrd.img
}
GRUBLIVE

rm -f "$OUTDIR/laseros.iso"
grub-mkrescue -o "$OUTDIR/laseros.iso" "$ISOTREE"

echo "=== [9/9] Проверка образа ==="
ls -lh "$OUTDIR/laseros.iso"
test -s "$OUTDIR/laseros.iso" || { echo "ISO пустой!"; exit 1; }
xorriso -indev "$OUTDIR/laseros.iso" \
  -osirrox on -extract /live/filesystem.squashfs /tmp/check_squashfs \
  >/dev/null 2>&1
test -s /tmp/check_squashfs || { echo "squashfs не найден в ISO!"; exit 1; }
echo "squashfs внутри образа: OK ($(ls -lh /tmp/check_squashfs | awk '{print $5}'))"
rm -f /tmp/check_squashfs

echo ""
echo "=== ГОТОВО: ISO собран и проверен ==="
echo "Внутри: LXDE + Plymouth + LaserGRBL (Wine) + bCNC + установщик на диск"
echo "Пароли: laser/laser и root/laser"
