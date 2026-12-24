#!/usr/bin/env bash
# build-iso.sh — сборка LASERGRBL OS3 (Debian 12 live, LXDE, plymouth, GRUB)
# Версия 5 — ускоренная сборка: zstd-компрессия, -processors, чистка мусора
set -euo pipefail

echo "=== Проверка окружения ==="
for t in debootstrap grub-mkrescue xorriso mksquashfs unsquashfs curl unzip; do
  command -v "$t" >/dev/null 2>&1 || MISSING="$MISSING $t"
done
if [ -n "${MISSING:-}" ]; then
  echo "Доустанавливаю:$MISSING"
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    debootstrap grub-pc-bin grub-common xorriso squashfs-tools dosfstools mtools unzip curl
fi
echo "Я: Схема сборки успешно установлена."

WORKDIR="$PWD/build-work"
CHROOT="$WORKDIR/chroot"
ISO="$WORKDIR/iso"
OUT="$PWD/artifacts"
mkdir -p "$WORKDIR" "$OUT"

# ---------- 1. debootstrap ----------
if [ ! -d "$CHROOT/bin" ]; then
  echo "=== Debootstrap Debian 12 (bookworm) ==="
  sudo debootstrap --arch=amd64 --variant=minbase bookworm "$CHROOT" http://deb.debian.org/debian
else
  echo "=== Debootstrap уже выполнен, пропускаю ==="
fi
echo "I: Распаковка базовой системы..."

# ---------- 2. chroot-окружение ----------
echo "=== Настройка окружения в chroot ==="
# DNS обычным файлом, /run НЕ монтируем (на GitHub-раннере там credentials-монтирования)
echo "nameserver 8.8.8.8" | sudo tee "$CHROOT/etc/resolv.conf" >/dev/null
echo "deb http://deb.debian.org/debian bookworm main" | sudo tee "$CHROOT/etc/apt/sources.list" >/dev/null

# Запуск демонов при установке пакетов запрещён
sudo tee "$CHROOT/usr/sbin/policy-rc.d" >/dev/null <<'EOF'
#!/bin/sh
exit 101
EOF
sudo chmod 755 "$CHROOT/usr/sbin/policy-rc.d"

# НЕ монтируем /run! proc/sys/dev нужны для apt и systemd
sudo mount -t proc proc "$CHROOT/proc" || true
sudo mount --bind /dev "$CHROOT/dev" || true
sudo mount --bind /sys "$CHROOT/sys" || true

sudo chroot "$CHROOT" env DEBIAN_FRONTEND=noninteractive apt-get update -qq

# ---------- 3. Ядро, live-boot, LXDE ----------
echo "=== Установка ядра, live-boot, LXDE и инструментов ==="
BASE_PKGS="linux-image-amd64 live-boot systemd-sysv sudo"
DESK_PKGS="lxde plymouth plymouth-themes xinit x11-xserver-utils network-manager"
TOOL_PKGS="zram-tools"
NET_PKGS="wpa_supplicant"

sudo chroot "$CHROOT" env DEBIAN_FRONTEND=noninteractive \
  apt-get install -y -qq --no-install-recommends $BASE_PKGS $DESK_PKGS $TOOL_PKGS $NET_PKGS \
  || echo "W: часть сетевых пакетов не установилась, повтор без wpa_supplicant" \
  && sudo chroot "$CHROOT" env DEBIAN_FRONTEND=noninteractive \
       apt-get install -y --no-install-recommends $BASE_PKGS $DESK_PKGS $TOOL_PKGS

echo "=== Облегчение системы ==="
# Чистка: man, doc, apt-кэш и списки — в образ они не нужны
sudo chroot "$CHROOT" bash -c '
  rm -rf /usr/share/man/* /usr/share/doc/* /var/lib/apt/lists/* /var/cache/apt/archives/*.deb
  apt-get clean
' || true

# ---------- 4. Пользователь и автологин ----------
echo "=== Пользователь laser, автологин, права ==="
sudo chroot "$CHROOT" bash -c '
  id laser >/dev/null 2>&1 || useradd -m -s /bin/bash -G dialout laser
  echo "laser:laser" | chpasswd
'
sudo mkdir -p "$CHROOT/etc/systemd/system/getty@tty1.service.d"
sudo tee "$CHROOT/etc/systemd/system/getty@tty1.service.d/autologin.conf" >/dev/null <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin laser --noclear %I $TERM
EOF

# ---------- 5. Файлы проекта ----------
echo "=== Установка файлов проекта из архива ==="
if [ -f "$PWD/laseros-core2duo-fixed.zip" ]; then
  TMPZIP="$WORKDIR/unzip"; mkdir -p "$TMPZIP"
  unzip -oq "$PWD/laseros-core2duo-fixed.zip" -d "$TMPZIP"
  # 99-lasergrbl.rules
  sudo mkdir -p "$CHROOT/etc/udev/rules.d"
  find "$TMPZIP" -name '99-lasergrbl.rules' -exec sudo cp {} "$CHROOT/etc/udev/rules.d/" \;
  # сервис
  sudo find "$TMPZIP" -name 'laseros-watcher.service' -exec sudo cp {} "$CHROOT/etc/systemd/system/" \;
  sudo mkdir -p "$CHROOT/opt/laseros"
  for f in png2gcode.py laser-watcher.py setup-grblos.sh; do
    sudo find "$TMPZIP" -name "$f" -exec sudo cp {} "$CHROOT/opt/laseros/" \;
  done
  # plymouth-тема
  if [ -d "$PWD/laseros-theme" ]; then
    sudo mkdir -p "$CHROOT/usr/share/plymouth/themes/laseros"
    sudo cp "$PWD"/laseros-theme/* "$CHROOT/usr/share/plymouth/themes/laseros/" 2>/dev/null || true
  fi
  sudo chroot "$CHROOT" bash -c '
    [ -d /usr/share/plymouth/themes/laseros ] && \
      update-alternatives --install /usr/share/plymouth/default.plymouth default.plymouth \
        /usr/share/plymouth/themes/laseros/laseros.plymouth 100 || true
    systemctl enable laseros-watcher.service 2>/dev/null || true
  '
else
  echo "W: laseros-core2duo-fixed.zip не найден, файлы проекта пропущены"
fi

# ---------- 6. zram, маскировка лишних служб ----------
echo "=== zram и маскировка тяжёлых служб ==="
sudo chroot "$CHROOT" bash -c '
  systemctl enable zramswap 2>/dev/null || true
  for s in cups bluetooth ModemManager wpa_supplicant@; do
    ln -sf /dev/null "/etc/systemd/system/$s.service"
  done
' || true

# ---------- 7. squashfs (быстро: zstd, 2 потока, без man/doc) ----------
echo "=== mksquashfs: zstd, 2 процессора ==="
sudo mkdir -p "$ISO/live"
sudo chroot "$CHROOT" env DEBIAN_FRONTEND=noninteractive \
  apt-get install -y -qq --no-install-recommends linux-image-amd64 live-boot 2>/dev/null || true

# vmlinuz и initrd наружу
for k in "$CHROOT"/boot/vmlinuz-*; do
  [ -e "$k" ] && sudo cp "$k" "$ISO/live/vmlinuz" && break
done
for i in "$CHROOT"/boot/initrd.img-*; do
  [ -e "$i" ] && sudo cp "$i" "$ISO/live/initrd.img" && break
done
[ -e "$ISO/live/vmlinuz" ] || { echo "Ошибка: ядро не найдено в /boot"; exit 1; }
[ -e "$ISO/live/initrd.img" ] || { echo "Ошибка: initrd не найден в /boot"; exit 1; }
echo "I: Ядро и initrd найдены."

# Исключаем то, что не нужно в squashfs — меньше данных, быстрее сборка
sudo mksquashfs "$CHROOT" "$ISO/live/filesystem.squashfs" \
  -comp zstd -Xcompression-level 9 \
  -processors 2 -mem 1G \
  -no-duplicates -noappend \
  -e usr/share/man usr/share/doc var/cache/apt var/lib/apt/lists \
  > "$WORKDIR/mksquashfs.log" 2>&1
echo "I: squashfs собран ($(du -h "$ISO/live/filesystem.squashfs" | cut -f1))."

# ---------- 8. GRUB и ISO ----------
echo "=== GRUB и сборка ISO ==="
sudo mkdir -p "$ISO/boot/grub"
sudo tee "$ISO/boot/grub/grub.cfg" >/dev/null <<'EOF'
set timeout=5
set default=0

menuentry "LASERGRBL OS3" {
  linux /live/vmlinuz boot=live quiet splash
  initrd /live/initrd.img
}
menuentry "LASERGRBL OS3 (safe mode)" {
  linux /live/vmlinuz boot=live nomodeset
  initrd /live/initrd.img
}
EOF
[ -s "$ISO/boot/grub/grub.cfg" ] || { echo "Ошибка: grub.cfg пуст"; exit 1; }

sudo grub-mkrescue -o "$OUT/laseros.iso" "$ISO" --compress=xz 2>/dev/null
[ -s "$OUT/laseros.iso" ] || { echo "Ошибка: ISO не создан"; exit 1; }
echo "I: ISO собран ($(du -h "$OUT/laseros.iso" | cut -f1))."

# ---------- 9. Финальные проверки ----------
echo "=== Контроль содержимого ISO ==="
CHK="$WORKDIR/check"; mkdir -p "$CHK"
sudo xorriso -osirrox on -indev "$OUT/laseros.iso" -extract / "$CHK" >/dev/null 2>&1 || true
for f in boot/grub/grub.cfg live/vmlinuz live/initrd.img live/filesystem.squashfs; do
  [ -s "$CHK/$f" ] || { echo "Ошибка: в ISO нет $f"; exit 1; }
done
MINSZ=$((100*1024*1024))
[ "$(stat -c %s "$OUT/laseros.iso")" -ge "$MINSZ" ] || { echo "Ошибка: ISO меньше 100 МБ"; exit 1; }
echo "I: Все проверки пройдены."

echo "=== Готово: $OUT/laseros.iso ==="
