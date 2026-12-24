#!/usr/bin/env bash
set -e -o pipefail

# ============================================================
# LASERGRBL OS3 — сборка live-ISO для старых ПК (Core 2 Duo)
# Версия 6:
#  - прогресс mksquashfs снова виден прямо в логе Actions
#  - добавлены -noappend и </dev/null — mksquashfs больше не может
#    зависнуть на невидимом вопросе «перезаписать?»
#  - монтируются только /proc, /sys, /dev (без /run — из-за него
#    падала установка пакетов в версии 3 и раньше)
# ============================================================

CHROOT="$PWD/rootfs"
LIVE="$PWD/iso-staging"
OUT="${GITHUB_WORKSPACE:-$PWD}/out"
THEME_ZIP="laseros-core2duo-fixed.zip"

log() { echo; echo "=== $1 ==="; echo; }

log "Шаг 1/9: установка инструментов на раннере"
echo "I: LASERGRBL OS3 build script v6"
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y -qq debootstrap squashfs-tools xorriso grub-pc-bin grub-common mtools unzip

log "Шаг 2/9: debootstrap Debian bookworm"
sudo rm -rf "$CHROOT" "$LIVE"
mkdir -p "$CHROOT" "$LIVE/live" "$OUT"
sudo debootstrap --arch=amd64 --variant=minbase bookworm "$CHROOT" http://deb.debian.org/debian

log "Шаг 3/9: сеть и apt внутри chroot"
echo "nameserver 1.1.1.1" | sudo tee "$CHROOT/etc/resolv.conf" >/dev/null
sudo tee "$CHROOT/etc/apt/sources.list" >/dev/null <<'EOF'
deb http://deb.debian.org/debian bookworm main
deb http://deb.debian.org/debian bookworm-updates main
deb http://security.debian.org/debian-security bookworm-security main
EOF

sudo mount --bind /proc "$CHROOT/proc"
sudo mount --bind /sys  "$CHROOT/sys"
sudo mount --bind /dev  "$CHROOT/dev"

umount_all() {
    sudo umount -lf "$CHROOT/proc" 2>/dev/null || true
    sudo umount -lf "$CHROOT/sys"  2>/dev/null || true
    sudo umount -lf "$CHROOT/dev"  2>/dev/null || true
}
trap umount_all EXIT

# запрет автозапуска сервисов при установке пакетов
printf '#!/bin/sh\nexit 101\n' | sudo tee "$CHROOT/usr/sbin/policy-rc.d" >/dev/null
sudo chmod 755 "$CHROOT/usr/sbin/policy-rc.d"

log "Шаг 4/9: apt-get update внутри chroot"
sudo chroot "$CHROOT" apt-get update

log "Шаг 5/9: ядро, live-boot, LXDE, инструменты"
PKGS=(linux-image-amd64 initramfs-tools live-boot live-config live-tools
      systemd dbus e2fsprogs
      lxde-core lightdm lightdm-gtk-greeter xserver-xorg xterm
      plymouth plymouth-themes
      network-manager wpa_supplicant
      zram-tools pciutils usbutils nano firmware-linux-free)
if ! sudo chroot "$CHROOT" env DEBIAN_FRONTEND=noninteractive \
        apt-get install -y --no-install-recommends "${PKGS[@]}"; then
    log "Повторная попытка без сетевых пакетов (wpa_supplicant не обязателен)"
    REST=()
    for p in "${PKGS[@]}"; do
        skip=0
        for n in network-manager wpa_supplicant firmware-linux-free; do
            [ "$p" = "$n" ] && skip=1
        done
        [ "$skip" = "0" ] && REST+=("$p")
    done
    sudo chroot "$CHROOT" env DEBIAN_FRONTEND=noninteractive \
        apt-get install -y --no-install-recommends "${REST[@]}" || true
fi

log "Шаг 6/9: тема plymouth и файлы проекта"
sudo chroot "$CHROOT" mkdir -p /usr/share/plymouth/themes/laseros /opt/laseros
if [ -f "$THEME_ZIP" ]; then
    sudo unzip -o -q "$THEME_ZIP" -d "$CHROOT/usr/share/plymouth/themes/laseros"
    # если архив содержит одну вложенную папку — поднимаем её содержимое
    sudo bash -c "cd '$CHROOT/usr/share/plymouth/themes/laseros' && \
        if [ \$(ls -A | wc -l) -eq 1 ] && [ -d \$(ls -A) ]; then mv \$(ls -A)/. . ; fi"
    THEME_FILE=$(sudo find "$CHROOT/usr/share/plymouth/themes/laseros" -name '*.plymouth' | head -n1)
    if [ -n "$THEME_FILE" ]; then
        REL="${THEME_FILE#$CHROOT}"
        sudo chroot "$CHROOT" update-alternatives --install \
            /usr/share/plymouth/themes/default.plymouth default.plymouth "$REL" 200
        sudo chroot "$CHROOT" update-alternatives --set default.plymouth "$REL" || true
        echo "I: тема plymouth установлена: $REL"
    else
        echo "W: .plymouth не найден в архиве, останется стандартная тема"
    fi
else
    echo "W: $THEME_ZIP не найден в корне репозитория, тема пропущена"
fi

# файлы проекта в /opt/laseros
for f in png2gcode.py laser-watcher.py setup-grblos.sh; do
    [ -f "$f" ] && sudo cp "$f" "$CHROOT/opt/laseros/"
done
[ -f 99-lasergrbl.rules ] && \
    sudo install -m 644 99-lasergrbl.rules "$CHROOT/etc/udev/rules.d/99-lasergrbl.rules"
[ -f laseros-watcher.service ] && \
    sudo install -m 644 laseros-watcher.service "$CHROOT/etc/systemd/system/"

log "Шаг 7/9: пользователь laser, автологин, права"
echo "laseros" | sudo tee "$CHROOT/etc/hostname" >/dev/null
printf '127.0.0.1\tlocalhost laseros\n' | sudo tee "$CHROOT/etc/hosts" >/dev/null
sudo chroot "$CHROOT" useradd -m -s /bin/bash -G dialout,video,plugdev,cdrom laser 2>/dev/null || true
sudo chroot "$CHROOT" bash -c 'echo laser:laser | chpasswd'
sudo mkdir -p "$CHROOT/etc/systemd/system/getty@tty1.service.d"
sudo tee "$CHROOT/etc/systemd/system/getty@tty1.service.d/autologin.conf" >/dev/null <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin laser --noclear %I $TERM
EOF

log "Шаг 8/9: zram и маскировка тяжёлых служб"
printf 'ALGO=zstd\nPERCENT=50\n' | sudo tee "$CHROOT/etc/default/zramswap" >/dev/null
sudo chroot "$CHROOT" systemctl mask cups cups-browsed bluetooth ModemManager 2>/dev/null || true

log "Очистка системы"
sudo rm -rf "$CHROOT/usr/share/man" "$CHROOT/usr/share/doc" "$CHROOT/var/cache/apt/*"
sudo rm -f "$CHROOT/usr/sbin/policy-rc.d"
umount_all
trap - EXIT

log "Шаг 9/9: initramfs, squashfs, ISO"
sudo chroot "$CHROOT" update-initramfs -u

K=$(sudo ls "$CHROOT"/boot/vmlinuz-* | sort -V | tail -n1)
I=$(sudo ls "$CHROOT"/boot/initrd.img-* | sort -V | tail -n1)
sudo cp "$K" "$LIVE/live/vmlinuz"
sudo cp "$I" "$LIVE/live/initrd.img"
echo "I: Ядро и initrd найдены."

echo "I: mksquashfs запущен, прогресс виден ниже (проценты в скобках)..."
sudo mksquashfs "$CHROOT" "$LIVE/live/filesystem.squashfs" \
    -comp zstd -Xcompression-level 19 -processors 2 -mem 1G \
    -no-duplicates -noappend -wildcards \
    -e "usr/share/man/*" "usr/share/doc/*" "var/cache/apt/*" \
    </dev/null

mkdir -p "$LIVE/boot/grub"
cat > grub.cfg <<'EOF'
set timeout=10
set default=0

menuentry "LASERGRBL OS3" {
    linux /live/vmlinuz boot=live quiet splash
    initrd /live/initrd.img
}

menuentry "LASERGRBL OS3 (safe mode)" {
    linux /live/vmlinuz boot=live nomodeset single
    initrd /live/initrd.img
}
EOF
sudo cp grub.cfg "$LIVE/boot/grub/grub.cfg"

log "Сборка ISO через grub-mkrescue"
sudo grub-mkrescue -o "$OUT/laseros.iso" "$LIVE"

log "Проверка образа"
sudo xorriso -osirrox on -indev "$OUT/laseros.iso" -extract /boot/grub/grub.cfg /tmp/check_grub.cfg >/dev/null
sudo xorriso -osirrox on -indev "$OUT/laseros.iso" -extract /live/vmlinuz /tmp/check_vmlinuz >/dev/null
sudo xorriso -osirrox on -indev "$OUT/laseros.iso" -extract /live/filesystem.squashfs /tmp/check_squashfs >/dev/null
[ -s /tmp/check_grub.cfg ]    || { echo "ОШИБКА: в ISO нет grub.cfg";   exit 1; }
[ -s /tmp/check_vmlinuz ]     || { echo "ОШИБКА: в ISO нет ядра";      exit 1; }
[ -s /tmp/check_squashfs ]    || { echo "ОШИБКА: в ISO нет squashfs";  exit 1; }
grep -q "LASERGRBL" /tmp/check_grub.cfg || { echo "ОШИБКА: grub.cfg без пунктов LASERGRBL"; exit 1; }

echo
echo "=== ГОТОВО: ISO собран и проверен ==="
ls -lh "$OUT"
echo "Файл: $OUT/laseros.iso"
