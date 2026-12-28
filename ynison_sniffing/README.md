# Ynison sniffer

Пассивный наблюдатель сессии аккаунта Ynison. Отдельный процесс,
не зависящий от LMS: подключается к той же «звезде», что и плеер,
регистрируется как собственное устройство и пишет всё, что видит,
в JSONL-лог.

## Что это

- Пассивный наблюдатель: не управляет плеерами и не влияет на сессию.
  Для Ynison он невидим — отправляет два кадра регистрации при старте
  и дальше только слушает.
- Декодирует протокол тем же кодом, что и плагин (`Ynison/` в корне
  репозитория), поэтому лог — это честно раскодированные сообщения,
  а не догадки.

## Быстрый старт

```bash
sudo apt install libio-socket-ssl-perl
# положить OAuth-токен в test/token.txt (одна строка)
perl ynison_sniffing/sniffer.pl --selfcheck
perl ynison_sniffing/sniffer.pl --transport grpc --raw
```

`--selfcheck` проверяет окружение (Perl-модули, токен) и выполняет одну
реальную TLS-рукопожатие с редиректором Ynison под вашим токеном, т.е.
использует сеть и проверяет, что токен принят. Остановка — `Ctrl+C`: это чистая остановка, логи
закрываются корректно. Код выхода `2` означает, что токен отклонён.

## Фоновый режим

```bash
cp ynison_sniffing/ynison-sniff.service ~/.config/systemd/user/
# поправить два абсолютных пути внутри unit-файла на свой чекаут
systemctl --user daemon-reload
loginctl enable-linger      # работать без активной сессии
systemctl --user start ynison-sniff
```

Смотреть консоль: `journalctl --user -u ynison-sniff -f`.
При падении сервис перезапускается через 10 секунд.

## Формат лога

Логи пишутся в `ynison_sniffing/logs/events-YYYYMMDD.jsonl` — файл на
каждый день (ротация по дате). С `--raw` рядом появляются
`raw-*.jsonl` с дампами на уровне байт. Три вида строк, различаются
полем `kind`:

- `frame` — раскодированное сообщение протокола:

```json
{"ts":"2026-12-25T12:00:00.123Z","kind":"frame","dir":"in","transport":"grpc","conn":2,"type":"update_full_state","rid":"...","frame":{...}}
```

- `event` — событие самого сниффера (соединение, обрыв, ошибка):

```json
{"ts":"2026-12-25T12:00:01.456Z","kind":"event","event":"connect","detail":{"transport":"grpc","conn":2,"host":"..."}}
```

- `raw` — кусок трафика в base64 (только с `--raw`):

```json
{"ts":"2026-12-25T12:00:02.789Z","kind":"raw","dir":"in","conn":1,"len":512,"bytes_b64":"..."}
```

Внимание: raw-дамп содержит секреты (см. раздел «Секреты» ниже).

## Анализ

`sniff_summary.pl` читает логи и печатает сводку:

```bash
perl ynison_sniffing/sniff_summary.pl ynison_sniffing/logs/             # сводка по файлам
perl ynison_sniffing/sniff_summary.pl --last 20 ynison_sniffing/logs/   # последние 20 кадров
perl ynison_sniffing/sniff_summary.pl --type update_playing_status ynison_sniffing/logs/
perl ynison_sniffing/sniff_summary.pl --device DEVICE_ID ynison_sniffing/logs/
perl ynison_sniffing/sniff_summary.pl --json ynison_sniffing/logs/      # машинный вывод
```

## Перенос на другую машину

Скопируйте репозиторий целиком — sniffer использует `Ynison/` из
корня и не требует ничего вне чекаута, кроме системных Perl-модулей.
`--selfcheck` покажет, чего не хватает; он выполняет одну реальную
TLS-рукопожатие с редиректором Ynison под вашим токеном. Токен ищется по цепочке:
`--token-file` → переменная окружения `YNISON_TOKEN_FILE` →
`test/token.txt`. `device_id` генерируется на месте при первом запуске
(или задаётся через `--device-id`).

## Как это работает

Ynison — «звезда»: клиенты подключаются к серверу и получают события
друг друга. Сниффер регистрируется как отдельное устройство-наблюдатель
с `mute_events_if_passive=false` — ему приходят все события сессии
(`update_full_state`, `update_playing_status` и т.д.), при этом само
его присутствие на плееры не влияет. Подробнее — в спеке `Ynison`
в корне репозитория; чистая логика подключения — в модулях
`ynison_sniffing/SniffApp.pm`, `SniffWS.pm`, `SniffGrpc.pm`.

Коды выхода:

| Код | Значение |
|-----|----------|
| 0   | чистая остановка (Ctrl+C / SIGTERM) |
| 1   | фатальная ошибка (окружение, сеть); `--selfcheck` тоже даёт 1 |
| 2   | токен отклонён сервером |

## Секреты

Raw-дамп (`--raw`) содержит трафик как есть, включая
`Authorization`-заголовки с вашим OAuth-токеном. Не коммитьте и не
пересылайте логи без редактирования. `ynison_sniffing/logs/` уже в
`.gitignore`; не отключайте это.
