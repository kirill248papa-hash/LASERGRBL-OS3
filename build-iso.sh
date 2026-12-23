#!/usr/bin/env bash
# build-iso.sh — сборка LASERGRBL OS (Debian live, i386, BIOS/GRUB)
# Версия 4
# Использование: build-iso.sh laseros-core2duo-fixed.zip

set -euo pipefail

# ============================================================
# Параметры
# ============================================================
ZIP="${1:-}"
ARCH="i386"
DEBIAN_SUITE="bookworm"
DEBIAN_MIRROR="http://deb.debian.org/debian"
WORK="${WORKDIR:-/tmp/laseros-build}"
CHROOT="$WORK/chroot"
ISODIR="$WORK/iso"
OUT="$WORK/output"
USERNAME="laser"

log()  { echo -e "\n=== $* ==="; }
die()  { echo -e "ОШИБКА: $*" >&2; exit 1; }

# ============================================================
# Проверка 1: окружение и исходные файлы
# ============================================================
log "Проверка окружения"

[ -n "$ZIP" ]  || die "Не указан zip-архив. Запуск: build-iso.sh laseros-core2duo-fixed.zip"
[ -f "$ZIP" ]  || die "Архив не найден: $ZIP"

for tool in debootstrap mksquashfs xorriso grub-mkrescue unzip rsync chroot; do
    command -v "$tool" >/dev/null 2>&1 \
        || die "Не найден инструмент: $tool (установи пакет: debootstrap, squashfs-tools, xorriso, grub-common, grub-pc-bin, mtools, unzip, rsync)"
done
echo "R1: все инструменты на месте."

# ============================================================
# Подготовка рабочего каталога
# ============================================================
rm -rf "$WORK"
mkdir -p "$CHROOT" "$ISODIR" "$OUT"

log "R2: Распаковка базовой системы."
export DEBIAN_FRONTEND=noninteractive
debootstrap --arch="$ARCH" --variant=minbase "$DEBIAN_SUITE" "$CHROOT" "$DEBIAN_MIRROR"

# В chroot монтируем только то, что безопасно (НЕ /run и НЕ /run/credentials!)
mount --bind /dev  "$CHROOT/dev"  2>/dev/null || true
mount -t proc proc "$CHROOT/proc" 2>/dev/null || true
mount -t sysfs sys "$CHROOT/sys"  2>/dev/null || true
cleanup_mounts() {
    umount -l "$CHROOT/dev"  2>/dev/null || true
    umount -l "$CHROOT/proc" 2>/dev/null || true
    umount -l "$CHROOT/sys"  2>/dev/null || true
}
trap cleanup_mounts EXIT

# DNS для chroot (файлом, без bind-mount /run/resolv.conf)
cp -L /etc/resolv.conf "$CHROOT/etc/resolv.conf" 2>/dev/null || \
    echo "nameserver 8.8.8.8" > "$CHROOT/etc/resolv.conf"

# Запрещаем демонам запускаться при установке пакетов
cat > "$CHROOT/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod +x "$CHROOT/usr/sbin/policy-rc.d"

# ============================================================
# Установка пакетов
# ============================================================
log "Установка ядра, live-boot, LXDE и инструментов"

cat > "$CHROOT/etc/apt/sources.list" <<EOF
deb $DEBIAN_MIRROR $DEBIAN_SUITE main
deb $DEBIAN_MIRROR $DEBIAN_SUITE-updates main
deb http://security.debian.org $DEBIAN_SUITE-security main
EOF

# Начальный набор — base, без wpa_supplicant (для USB-гравера не обязателен)
BASE_PKGS="ca-certificates"
PKGS="linux-image-686-pae linux-headers-686-pae \
live-boot live-boot-initramfs-tools \
lxde lxterminal pcmanfm xserver-xorg xserver-xorg-video-fbdev x11-xserver-utils \
plymouth plymouth-themes \
python3 python3-pil python3-serial \
zstd e2fsprogs dosfstools parted \
network-manager connman dbus-x11 \
alsa-utils"

chroot "$CHROOT" apt-get update

install_pkgs() {
    local pkgs="$1"
    chroot "$CHROOT" apt-get install -y --no-install-recommends $pkgs 2>&1 || return 1
}
install_pkgs "$BASE_PKGS" || die "Не установились базовые пакеты"
install_pkgs "$PKGS" \
  || { echo "Повторная попытка без wpa_supplicant-зависимых (сетевые):"; \
       install_pkgs "$(echo "$PKGS" | sed 's/network-manager connman//')" || die "Повторная установка пакетов не удалась"; }
echo "R3: пакеты установлены."

# ============================================================
# Распаковка пользовательских файлов из zip
# ============================================================
log "Распаковка файлов из $ZIP"
STAGE="$WORK/stage"
mkdir -p "$STAGE"
unzip -o "$ZIP" -d "$STAGE" >/dev/null

find_file() { # $1 — суффикс имени (например .rules), $2 — подстрока (например rules)
    find "$STAGE" -type f -name "*$1" | head -n1
}

RULES_FILE=$(find_file ".rules" rules)     || RULES_FILE=""
SVC_FILE=$(find_file ".service" service)   || SVC_FILE=""
PY1_FILE=$(find_file "png2gcode.py" png2)  || PY1_FILE=""
PY2_FILE=$(find_file "laser-watcher.py" watcher) || PY2_FILE=""
THEME_DIR=$(find "$STAGE" -type d -name "laseros-theme" | head -n1) || THEME_DIR=""

# ============================================================
# Настройка системы
# ============================================================
log "Настройка системы"

echo "laseros" > "$CHROOT/etc/hostname"
cat > "$CHROOT/etc/hosts" <<EOF
127.0.0.1   localhost
127.0.1.1   laseros
EOF
cat > "$CHROOT/etc/fstab" <<'EOF'
# Live-система: постоянного диска нет
EOF

# --- пользователь laser + dialout ---
chroot "$CHROOT" groupadd -f dialout
chroot "$CHROOT" useradd -m -s /bin/bash -G dialout,video,audio "$USERNAME" \
    || echo "пользователь $USERNAME уже существует"
echo "$USERNAME:laser" | chroot "$CHROOT" chpasswd

# sudo без пароля (для настройки на месте)
chroot "$CHROOT" apt-get install -y --no-install-recommends sudo >/dev/null 2>&1 || true
echo "$USERNAME ALL=(ALL) NOPASSWD:ALL" > "$CHROOT/etc/sudoers.d/$USERNAME"
chmod 440 "$CHROOT/etc/sudoers.d/$USERNAME"

# --- автологин на tty1 (без display manager — экономим RAM) ---
mkdir -p "$CHROOT/etc/systemd/system/getty@tty1.service.d"
cat > "$CHROOT/etc/systemd/system/getty@tty1.service.d/autologin.conf" <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin $USERNAME --noclear %I \$TERM
EOF

# --- автозапуск LXDE после логина ---
cat > "$CHROOT/home/$USERNAME/.bash_profile" <<'EOF'
if [ -z "$DISPLAY" ] && [ "$(tty)" = "/dev/tty1" ]; then
    startx -- -background none
fi
EOF
chown 1000:1000 "$CHROOT/home/$USERNAME/.bash_profile"

mkdir -p "$CHROOT/home/$USERNAME/.config/lxsession/LXDE"
cat > "$CHROOT/home/$USERNAME/.config/lxsession/LXDE/autostart" <<'EOF'
@lxpanel --profile LXDE
@pcmanfm --desktop --profile LXDE
EOF
chown -R 1000:1000 "$CHROOT/home/$USERNAME/.config"

mkdir -p "$CHROOT/home/$USERNAME/LaserJobs"
chown 1000:1000 "$CHROOT/home/$USERNAME/LaserJobs"

# --- файлы из zip: rules, сервис, python-скрипты ---
if [ -n "$RULES_FILE" ]; then
    mkdir -p "$CHROOT/etc/udev/rules.d"
    cp "$RULES_FILE" "$CHROOT/etc/udev/rules.d/99-lasergrbl.rules"
    echo "R4: udev-правило установлено."
fi

if [ -n "$SVC_FILE" ]; then
    mkdir -p "$CHROOT/etc/systemd/system"
    cp "$SVC_FILE" "$CHROOT/etc/systemd/system/laseros-watcher.service"
fi

PY_DEST=/usr/local/bin
mkdir -p "$CHROOT$PY_DEST"
[ -n "$PY1_FILE" ] && cp "$PY1_FILE" "$CHROOT$PY_DEST/png2gcode.py"
[ -n "$PY2_FILE" ] && cp "$PY2_FILE" "$CHROOT$PY_DEST/laser-watcher.py"
chmod 755 "$CHROOT$PY_DEST"/*.py 2>/dev/null || true

# --- тема plymouth ---
if [ -n "$THEME_DIR" ] && [ -d "$THEME_DIR" ]; then
    mkdir -p "$CHROOT/usr/share/plymouth/themes/laseros"
    cp "$THEME_DIR"/* "$CHROOT/usr/share/plymouth/themes/laseros/" || true
    echo "laseros" > "$CHROOT/usr/share/plymouth/themes/laseros/theme.list" 2>/dev/null || true
    if [ -f "$CHROOT/usr/share/plymouth/themes/laseros/laseros.plymouth" ]; then
        sed -i 's/^default=.*/default=laseros/' /dev/null 2>/dev/null || true
        chroot "$CHROOT" plymouth-set-default-theme laseros 2>/dev/null \
            || echo "laseros" > "$CHROOT/etc/plymouth/plymouthd.conf" 2>/dev/null || true
        echo "R5: тема plymouth установлена."
    fi
fi

# --- zram: сжатая RAM вместо swap (для 2 ГБ памяти) ---
mkdir -p "$CHROOT/etc/systemd/system"
cat > "$CHROOT/etc/systemd/system/zram.service" <<'EOF'
[Unit]
Description=Compressed RAM (zram 1G)
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'modprobe zram && echo zstd > /sys/block/zram0/comp_algorithm && echo 1G > /sys/block/zram0/disksize && mkswap /dev/zram0 && swapon -p 100 /dev/zram0'
ExecStop=/bin/sh -c 'swapoff /dev/zram0 || true'

[Install]
WantedBy=multi-user.target
EOF

# --- маскируем тяжёлые службы (экономия RAM) ---
for svc in cups cups-browsed bluetooth ModemManager avahi-daemon; do
    ln -sf /dev/null "$CHROOT/etc/systemd/system/$svc.service"
done

# --- включаем нужное ---
chroot "$CHROOT" systemctl enable zram.service laseros-watcher.service 2>/dev/null || true

# --- чистим apt-кэш перед squashfs ---
chroot "$CHROOT" apt-get clean
rm -rf "$CHROOT/var/lib/apt/lists"/*
rm -f  "$CHROOT/usr/sbin/policy-rc.d"

echo "R6: Настройка системы завершена."

# ============================================================
# Сборка live-дерева
# ============================================================
log "Подготовка live-дерева"

KERNEL=$(ls -1 "$CHROOT/boot/vmlinuz-"* | sort -V | tail -n1)
INITRD=$(ls -1 "$CHROOT/boot/initrd.img-"* | sort -V | tail -n1)
[ -f "$KERNEL" ]  || die "R7: ядро не найдено в /boot chroot"
[ -f "$INITRD" ]  || die "R7: initrd не найден в /boot chroot"
echo "R7: ядро и initrd найдены: $(basename "$KERNEL")"

mkdir -p "$ISODIR/live" "$ISODIR/boot/grub"
cp "$KERNEL"  "$ISODIR/live/vmlinuz"
cp "$INITRD"  "$ISODIR/live/initrd.img"

log "Сборка squashfs"
mksquashfs "$CHROOT" "$ISODIR/live/filesystem.squashfs" \
    -comp zstd -Xcompression-level 19 -noappend -e boot/.keep 2>/dev/null \
    || mksquashfs "$CHROOT" "$ISODIR/live/filesystem.squashfs" -comp zstd -noappend

[ -s "$ISODIR/live/filesystem.squashfs" ] || die "squashfs пуст — сборка не удалась"
echo "R8: squashfs собран: $(du -h "$ISODIR/live/filesystem.squashfs" | cut -f1)"

# ============================================================
# Конфигурация GRUB
# ============================================================
cat > "$ISODIR/boot/grub/grub.cfg" <<'EOF'
set timeout=5
set default=0

menuentry "LASERGRBL OS — запуск" {
    linux /live/vmlinuz boot=live quiet splash
    initrd /live/initrd.img
}

menuentry "LASERGRBL OS — safe mode (nomodeset)" {
    linux /live/vmlinuz boot=live nomodeset
    initrd /live/initrd.img
}
EOF

[ -s "$ISODIR/boot/grub/grub.cfg" ] || die "grub.cfg пуст"
echo "R9: grub.cfg записан."

# ============================================================
# Сборка ISO
# ============================================================
log "Сборка ISO (grub-mkrescue)"
ISO="$OUT/laseros.iso"

grub-mkrescue -o "$ISO" "$ISODIR" \
    --compress=zstd -volid LASERGRBL_OS \
    --grub-mkimage-opts="..." 2>/dev/null \
  || grub-mkrescue -o "$ISO" "$ISODIR" -volid LASERGRBL_OS

[ -s "$ISO" ] || die "ISO не создан"
ISO_SIZE=$(stat -c%s "$ISO")
[ "$ISO_SIZE" -ge 104857600 ] || die "ISO подозрительно мал: $ISO_SIZE байт (<100 МБ)"
echo "R10: ISO собран: $(du -h "$ISO" | cut -f1)"

# ============================================================
# Финальные проверки готового образа
# ============================================================
log "Контроль содержимого ISO"
rm -rf "$WORK/verify"
mkdir -p "$WORK/verify"
xorriso -osirrox on -indev "$ISO" -extract / "$WORK/verify" >/dev/null 2>&1

for need in "boot/grub/grub.cfg" "live/vmlinuz" "live/initrd.img" "live/filesystem.squashfs"; do
    find "$WORK/verify" -path "*$need" -type f | grep -q . \
        || die "В ISO отсутствует $need — образ НЕ загрузится"
done
echo "R11: grub.cfg, ядро, initrd и squashfs внутри ISO — всё на месте."

# ============================================================
# Артефакт
# ============================================================
log "Готово"
cp "$ISO" "$OUT/laseros.iso"
echo "Итог: $OUT/laseros.iso"
exit 0
