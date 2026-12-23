# LASERGRBL OS

Минимальная live-ОС на Debian 12 (bookworm, amd64) для старых ПК
(Core 2 Duo, 2 ГБ RAM) с лазерным гравёром на GRBL.

## Состав репозитория

```
build-iso.sh                     — сборщик ISO (вся логика настройки встроена)
laseros-core2duo-fixed.zip       — данные: udev-правила, сервис, скрипты, тема plymouth
.github/workflows/main.yml       — GitHub Actions workflow сборки
```

Внутри `laseros-core2duo-fixed.zip`:

| Файл | Куда попадает в системе |
|---|---|
| `99-lasergrbl.rules` | `/etc/udev/rules.d` — доступ к ttyUSB/ttyACM |
| `laseros-watcher.service` | `/etc/systemd/system` — автозапуск watcher |
| `png2gcode.py` | `/usr/local/bin` — конвертер PNG -> G-code |
| `laser-watcher.py` | `/usr/local/bin` — слежение за папкой задач |
| `setup-grblos.sh` | `/opt/laseros` — ручная настройка (запасной) |
| `laseros-theme/*` | тема plymouth (лазерная анимация загрузки) |

## Сборка

GitHub Actions: Actions -> Build LASERGRBL OS ISO -> Run workflow.
Готовый ISO появится в артефактах задачи (`laseros-iso`).

## Запись флешки

Rufus или balenaEtcher, режим **DD** (побитовая копия).
Загрузка BIOS/Legacy (для UEFI-only не подходит).

## Вход

Пользователь: `laser` / пароль: `laser`, sudo без пароля.

## Как работает

1. Кладёшь PNG/JPG в `/home/laser/LaserJobs`.
2. Watcher конвертирует картинку в G-code (100 мм, зигзаг-растер).
3. Отправляет его в плату GRBL (Arduino) на 115200 бод.
4. Обработанные файлы переезжают в `LaserJobs/done`.

## Загрузка

Меню GRUB: обычный режим или safe mode (`nomodeset`) для старых мониторов.
