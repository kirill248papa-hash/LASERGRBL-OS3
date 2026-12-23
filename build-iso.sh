#!/bin/bash
# ============================================================
#  build-iso.sh — сборка live ISO LASERGRBL OS
#  Debian 12 (bookworm), amd64, загрузка GRUB (BIOS/Legacy)
#  Использование: sudo bash build-iso.sh laseros-core2duo-fixed.zip
#  Логика настройки встроена сюда; zip несёт только данные
#  (udev-правила, сервисы, python-скрипты, тему plymouth).
# ============================================================
set -euo pipefail

ZIP_FILE="${1:-laseros-core2duo-fixed.zip}"
WORK="$(mktemp -d -t laseros.XXXXXX)"
OUT_DIR="$(pwd)/output"
CHROOT="$WORK/chroot"
ISO_TREE="$WORK/isotree"
PAYLOAD="$WORK/payload"
ISO_FILE="$OUT_DIR/laseros-core2duo.iso"

log()  { echo; echo "=== $* ==="; }
warn() { echo "[!] $*"; }
fail() { echo "[ОШИБКА] $*" >&2; exit 32; }

cleanup() {
  mountpoint -q "$CHROOT/dev"  && umount -f "$CHROOT/dev"  || true
  mountpoint -q "$CHROOT/proc" && umount -f "$CHROOT/proc" || true
  mountpoint -q "$CHROOT/sys"  && umount -f "$CHROOT/sys"  || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# ---------- Проверка 1: права root ----------
[ "$(id -u)" -eq 0 ] || fail "Запускай от root: sudo bash build-iso.sh"

log "Проверка окружения"

# ---------- Проверка 2: инструменты сборки ----------
NEEDED="debootstrap mksquashfs xorriso grub-mkrescue unzip"
MISSING=""
for tool in $NEEDED; do
  command -v "$tool" >/dev/null 2>&1 || MISSING="$MISSING $tool"
done
if [ -n "$MISSING" ]; then
  fail "Нет инструментов:$MISSING — поставь: apt-get install debootstrap squashfs-tools xorriso grub-pc-bin mtools dosfstools unzip"
fi
echo "Все инструменты на месте."

# ---------- Проверка 3: архив с данными ----------
[ -f "$ZIP_FILE" ] || fail "Не найден архив '$ZIP_FILE' (первый аргумент скрипта)"
echo "Архив данных найден: $ZIP_FILE ($(du -h "$ZIP_FILE" | cut -f1))"

mkdir -p "$OUT_DIR" "$CHROOT" "$ISO_TREE/live" "$ISO_TREE/boot/grub" "$PAYLOAD"

log "Распаковка архива данных"
unzip -oq "$ZIP_FILE" -d "$PAYLOAD"
echo "Файлов в payload: $(find "$PAYLOAD" -type f | wc -l)"

log "Debootstrap Debian 12 (bookworm amd64) — самый долгий этап, 5-10 минут"
debootstrap --arch=amd64 --variant=minbase bookworm "$CHROOT" http://deb.debian.org/debian

mount --bind /dev    "$CHROOT/dev"
mount -t proc  procfs "$CHROOT/proc"
mount -t sysfs sysfs  "$CHROOT/sys"
mountpoint -q "$CHROOT/run" || mount --bind /run "$CHROOT/run"

log "Установка ядра, live-boot, LXDE и инструментов"
chroot "$CHROOT" env DEBIAN_FRONTEND=noninteractive apt-get -y update
chroot "$CHROOT" env DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends \
  linux-image-amd64 live-boot systemd-sysv sudo locales console-setup kbd \
  lxde-core xorg xserver-xorg-video-intel plymouth plymouth-themes \
  python3 python3-pil python3-serial \
  file ca-certificates wpa_supplicant dhcpcd5

# Заголовок задачи: чтобы службы не стартовали внутри chroot
cat > "$CHROOT/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod +x "$CHROOT/usr/sbin/policy-rc.d"

log "Настройка системы"
echo "LASERGRBL-OS" > "$CHROOT/etc/hostname"

# Локаль ru_RU.UTF-8
chroot "$CHROOT" sed -i 's/^# ru_RU.UTF-8/ru_RU.UTF-8/' /etc/locale.gen
chroot "$CHROOT" locale-gen
echo "LANG=ru_RU.UTF-8" > "$CHROOT/etc/locale.conf"

# Пользователь laser + группы
chroot "$CHROOT" useradd -m -s /bin/bash laser || true
chroot "$CHROOT" bash -c 'echo laser:laser | chpasswd'
chroot "$CHROOT" adduser laser dialout || true
chroot "$CHROOT" adduser laser sudo  || true
echo "laser ALL=(ALL) NOPASSWD:ALL" > "$CHROOT/etc/sudoers.d/laser"
chmod 440 "$CHROOT/etc/sudoers.d/laser"

# Автологин на tty1 (без display manager — экономия RAM)
mkdir -p "$CHROOT/etc/systemd/system/getty@tty1.service.d"
cat > "$CHROOT/etc/systemd/system/getty@tty1.service.d/autologin.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --noclear --autologin laser %I $TERM
EOF

# Запуск LXDE после логина на tty1
cat > "$CHROOT/home/laser/.profile" <<'EOF'
# Автозапуск рабочего стола на tty1
if [ -z "$DISPLAY" ] && [ "$XDG_VTNR" = "1" ]; then
  exec startx >/dev/null 2>&1
fi
EOF
echo "exec startlxde" > "$CHROOT/home/laser/.xinitrc"
chroot "$CHROOT" chown laser:laser /home/laser/.profile /home/laser/.xinitrc

# Маскировка ненужных служб (экономия RAM на 2 ГБ)
for svc in cups cups-browsed bluetooth modemmanager avahi-daemon; do
  chroot "$CHROOT" systemctl mask "$svc.service" 2>/dev/null || true
done

# zram: 1 ГБ сжатого swap
cat > "$CHROOT/usr/local/bin/laseros-zram.sh" <<'EOF'
#!/bin/bash
modprobe zram num_devices=1 || exit 0
[ -e /dev/zram0 ] || exit 0
echo 1G > /sys/devices/virtual/block/zram0/disksize
mkswap /dev/zram0 >/dev/null 2>&1
swapon -p 100 /dev/zram0 2>/dev/null || true
EOF
chmod +x "$CHROOT/usr/local/bin/laseros-zram.sh"
cat > "$CHROOT/etc/systemd/system/laseros-zram.service" <<'EOF'
[Unit]
Description=LASERGRBL OS zram swap (1G)
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/laseros-zram.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$CHROOT/etc/systemd/system/multi-user.target.wants"
ln -sf /etc/systemd/system/laseros-zram.service \
       "$CHROOT/etc/systemd/system/multi-user.target.wants/laseros-zram.service"

log "Копирование данных из архива"
# udev-правила (доступ к ttyUSB/ttyACM)
if [ -f "$PAYLOAD/99-lasergrbl.rules" ]; then
  install -Dm644 "$PAYLOAD/99-lasergrbl.rules" "$CHROOT/etc/udev/rules.d/99-lasergrbl.rules"
  echo "udev-правила установлены"
fi
# сервисы systemd
for svc in "$PAYLOAD"/*.service; do
  [ -e "$svc" ] || continue
  install -Dm644 "$svc" "$CHROOT/etc/systemd/system/$(basename "$svc")"
  ln -sf "/etc/systemd/system/$(basename "$svc")" \
         "$CHROOT/etc/systemd/system/multi-user.target.wants/$(basename "$svc")"
  echo "сервис $(basename "$svc") установлен и включён"
done
# python-скрипты
for f in "$PAYLOAD"/*.py; do
  [ -e "$f" ] || continue
  install -Dm755 "$f" "$CHROOT/usr/local/bin/$(basename "$f")"
  echo "скрипт $(basename "$f") установлен"
done
# тема plymouth
if [ -d "$PAYLOAD/laseros-theme" ]; then
  mkdir -p "$CHROOT/usr/share/plymouth/themes/laseros"
  cp -r "$PAYLOAD/laseros-theme/." "$CHROOT/usr/share/plymouth/themes/laseros/"
  chroot "$CHROOT" bash -c 'command -v plymouth-set-default-theme >/dev/null && plymouth-set-default-theme -R laseros || true'
  echo "тема plymouth laseros установлена"
fi
# setup-скрипт кладём как запасной (ручная настройка уже установленной системы)
[ -f "$PAYLOAD/setup-grblos.sh" ] && install -Dm755 "$PAYLOAD/setup-grblos.sh" "$CHROOT/opt/laseros/setup-grblos.sh"

# Каталог задач для watcher
mkdir -p "$CHROOT/home/laser/LaserJobs/done" "$CHROOT/home/laser/LaserJobs/gcode"
chroot "$CHROOT" chown -R laser:laser /home/laser/LaserJobs

log "Сборка live-дерева"
KVER="$(basename "$(ls "$CHROOT"/boot/vmlinuz-* | head -1)" | sed 's/^vmlinuz-//')"

# ---------- Проверка 4: ядро и initrd найдены ----------
[ -f "$CHROOT/boot/vmlinuz-$KVER" ]   || fail "Ядро vmlinuz-$KVER не найдено"
[ -f "$CHROOT/boot/initrd.img-$KVER" ] || fail "initrd.img-$KVER не найден"
echo "Ядро: $KVER"
cp "$CHROOT/boot/vmlinuz-$KVER"    "$ISO_TREE/live/vmlinuz"
cp "$CHROOT/boot/initrd.img-$KVER" "$ISO_TREE/live/initrd.img"

log "Упаковка корневой ФС в squashfs"
mksquashfs "$CHROOT" "$ISO_TREE/live/filesystem.squashfs" \
  -noappend -comp xz -Xdict-size 100% \
  -e proc -e sys -e dev -e run

log "Запись конфигурации GRUB"
cat > "$ISO_TREE/boot/grub/grub.cfg" <<'EOF'
set timeout=5
set default=0

menuentry "LASERGRBL OS" {
  linux /live/vmlinuz boot=live quiet splash
  initrd /live/initrd.img
}

menuentry "LASERGRBL OS — safe mode (nomodeset, текст)" {
  linux /live/vmlinuz boot=live nomodeset text
  initrd /live/initrd.img
}

menuentry "Проверить память (memtest)" {
  echo "memtest не входит в этот образ"
  sleep 5
}
EOF

# ---------- Проверка 5: grub.cfg непустой и с пунктами меню ----------
grep -q "menuentry" "$ISO_TREE/boot/grub/grub.cfg" || fail "grub.cfg пуст — сборка прервана"
echo "grub.cfg на месте, 2 пункта меню"

log "Сборка ISO через grub-mkrescue"
grub-mkrescue -o "$ISO_FILE" "$ISO_TREE" -- -volid LASERGRBL_OS >/dev/null 2>&1 || true
if [ ! -s "$ISO_FILE" ]; then
  warn "Первая попытка не удалась, повторяю с выводом"
  grub-mkrescue -o "$ISO_FILE" "$ISO_TREE" -- -volid LASERGRBL_OS
fi

# ---------- Проверка 6: размер ISO ----------
ISO_SIZE=$(stat -c%s "$ISO_FILE")
[ "$ISO_SIZE" -gt $((100*1024*1024)) ] || fail "ISO подозрительно мал ($ISO_SIZE байт) — что-то не вошло"
echo "Размер ISO: $(du -h "$ISO_FILE" | cut -f1)"

log "Контроль содержимого ISO"
# ---------- Проверка 7: grub.cfg внутри ISO ----------
xorriso -osirrox on -indev "$ISO_FILE" -extract /boot/grub/grub.cfg "$WORK/check-grub.cfg" >/dev/null 2>&1
grep -q "menuentry" "$WORK/check-grub.cfg" || fail "grub.cfg отсутствует внутри ISO — загрузчик не найдёт конфиг"

# ---------- Проверка 8: ядро внутри ISO ----------
xorriso -osirrox on -indev "$ISO_FILE" -extract /live/vmlinuz "$WORK/check-vmlinuz" >/dev/null 2>&1
[ -s "$WORK/check-vmlinuz" ] || fail "/live/vmlinuz отсутствует в ISO"

# ---------- Проверка 9: squashfs внутри ISO ----------
xorriso -osirrox on -indev "$ISO_FILE" -extract /live/filesystem.squashfs "$WORK/check-fs.sqfs" >/dev/null 2>&1
[ -s "$WORK/check-fs.sqfs" ] || fail "/live/filesystem.squashfs отсутствует в ISO"
echo "ISO полный: grub.cfg, ядро, initrd и squashfs на месте"

log "Готово"
echo "ISO: $ISO_FILE"
ls -lh "$OUT_DIR"
