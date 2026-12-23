#!/bin/bash
# ============================================================
#  setup-grblos.sh — ручная настройка УЖЕ установленной
#  LASERGRBL OS (например, после загрузки в safe mode).
#  Сборка ISO настраивает всё сама; этот скрипт — запасной.
# ============================================================
set -e

echo "[1/4] Установка пакетов (apt, без pip)..."
apt-get update
apt-get install -y python3 python3-pil python3-serial unzip lxde-core xorg plymouth

echo "[2/4] Пользователь laser и права на последовательные порты..."
id laser >/dev/null 2>&1 || useradd -m -s /bin/bash laser
echo laser:laser | chpasswd
adduser laser dialout 2>/dev/null || true
adduser laser sudo 2>/dev/null || true

echo "[3/4] Сервисы и правила..."
[ -f /etc/udev/rules.d/99-lasergrbl.rules ] || echo "правил нет — возьми их из архива сборки"
systemctl enable laseros-watcher.service 2>/dev/null || true
systemctl daemon-reload

echo "[4/4] Готово. Файлы задач: /home/laser/LaserJobs"
