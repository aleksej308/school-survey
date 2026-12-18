#!/usr/bin/env bash
#
# Резервная копия данных инстансов «Школьные опросы»: согласованный снапшот
# SQLite (VACUUM INTO внутри контейнера) + загруженные логотип/фото; также
# bp-editor (bind-папка) и demo-equipment (pg_dump + uploads).
# Ставится в cron от root; хранит последние KEEP_DAYS копий.
#
# Отказ одного приложения не роняет бэкап остальных; о каждом сбое приходит
# уведомление в Telegram (реквизиты из /etc/school-survey-monitor.conf).
#
# Ручной запуск:  bash scripts/server-backup.sh [инстанс1 инстанс2 ...]
# По умолчанию бэкапятся все контейнеры school-survey и vika-opros.
#
set -uo pipefail

KEEP_DAYS="${KEEP_DAYS:-14}"
OUT_DIR="${BACKUP_DIR:-/var/backups/school-survey}"
STAMP="$(date +%Y-%m-%d)"
INSTANCES=("$@")

if [ ${#INSTANCES[@]} -eq 0 ]; then
  INSTANCES=(school-survey vika-opros)
fi

mkdir -p "$OUT_DIR"

# Уведомление в Telegram (молча пропускается, если нет конфига монитора).
notify_tg() {
  if [ -f /etc/school-survey-monitor.conf ]; then
    # shellcheck disable=SC1091
    . /etc/school-survey-monitor.conf
    curl -sf --max-time 15 "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
      -d chat_id="${TG_CHAT_ID}" -d text="$1" >/dev/null 2>&1 || true
  fi
}

for name in "${INSTANCES[@]}"; do
  if [ "$(docker ps -q -f name="^/$name$")" = "" ]; then
    echo "ПРОПУСК: контейнер $name не запущен" >&2
    notify_tg "⚠️ Бэкап: контейнер $name не запущен — копия не создана"
    continue
  fi

  # Согласованный снапшот БД: VACUUM INTO пишет консистентную копию,
  # не прерывая работу приложения. Файл-остаток от прошлого прогона
  # обязательно убираем — VACUUM INTO не перезаписывает существующее.
  docker exec "$name" rm -f /tmp/backup-snap.db /app/data/backup-snap.db
  if ! docker exec "$name" node -e "
    const { DatabaseSync } = require('node:sqlite');
    const db = new DatabaseSync('/app/data/app.db');
    db.exec(\"VACUUM INTO '/tmp/backup-snap.db'\");
    db.close();
  " 2>/dev/null; then
    echo "ОШИБКА: снапшот $name не создан" >&2
    notify_tg "⚠️ Бэкап: не удалось снять снапшот БД $name"
    continue
  fi

  # Снапшот БД + папка uploads одним архивом. busybox tar не умеет два -C,
  # поэтому временный файл кладём рядом с uploads и убираем после упаковки.
  if docker exec "$name" sh -c '
    mkdir -p /app/data/uploads
    cp /tmp/backup-snap.db /app/data/backup-snap.db
    tar czf - -C /app/data backup-snap.db uploads
    rm -f /app/data/backup-snap.db /tmp/backup-snap.db
  ' > "$OUT_DIR/$name-$STAMP.tar.gz"; then
    ln -sf "$name-$STAMP.tar.gz" "$OUT_DIR/$name-latest.tar.gz"
    echo "OK: $name -> $OUT_DIR/$name-$STAMP.tar.gz ($(du -h "$OUT_DIR/$name-$STAMP.tar.gz" | cut -f1))"
  else
    echo "ОШИБКА: архив $name не создан" >&2
    notify_tg "⚠️ Бэкап: не удалось упаковать архив $name"
  fi
done

# ---------- bp-editor: bind-папка с данными (SQLite и файлы) ----------
if [ -d /opt/bp-editor-repo/docker-data ]; then
  tar czf "$OUT_DIR/bp-editor-$STAMP.tar.gz" -C /opt/bp-editor-repo docker-data \
    && { ln -sf "bp-editor-$STAMP.tar.gz" "$OUT_DIR/bp-editor-latest.tar.gz"; \
         echo "OK: bp-editor ($(du -h "$OUT_DIR/bp-editor-$STAMP.tar.gz" | cut -f1))"; } \
    || { echo "ОШИБКА: bp-editor" >&2; notify_tg "⚠️ Бэкап: не удалось упаковать bp-editor"; }
fi

# ---------- demo-equipment: PostgreSQL dump + uploads ----------
if [ "$(docker ps -q -f name=^/demo-equipment-db-1$)" != "" ]; then
  if docker exec demo-equipment-db-1 pg_dump -U demo -d demo | gzip > "$OUT_DIR/demo-equipment-db-$STAMP.sql.gz"; then
    ln -sf "demo-equipment-db-$STAMP.sql.gz" "$OUT_DIR/demo-equipment-db-latest.sql.gz"
    echo "OK: demo-equipment-db ($(du -h "$OUT_DIR/demo-equipment-db-$STAMP.sql.gz" | cut -f1))"
  else
    echo "ОШИБКА: pg_dump demo" >&2
    notify_tg "⚠️ Бэкап: не удалось снять дамп demo-equipment"
  fi
fi
if docker volume inspect demo-equipment_uploads >/dev/null 2>&1; then
  # postgres:16-alpine уже есть на сервере — используем его как одноразовый tar
  docker run --rm -v demo-equipment_uploads:/src:ro -v "$OUT_DIR":/backup postgres:16-alpine \
    tar czf "/backup/demo-equipment-uploads-$STAMP.tar.gz" -C /src . \
    && { ln -sf "demo-equipment-uploads-$STAMP.tar.gz" "$OUT_DIR/demo-equipment-uploads-latest.tar.gz"; \
         echo "OK: demo-equipment-uploads"; } \
    || { echo "ОШИБКА: demo-equipment-uploads" >&2; notify_tg "⚠️ Бэкап: не удалось упаковать uploads demo-equipment"; }
fi

# ---------- чистка: оставляем последние KEEP_DAYS ----------
find "$OUT_DIR" \( -name "*-20*.tar.gz" -o -name "*-20*.sql.gz" \) -mtime +"$KEEP_DAYS" -delete

# ---------- Яндекс.Диск (WebDAV): копия в облако, там храним CLOUD_KEEP_DAYS ----------
# Реквизиты: /etc/yadisk-credentials (chmod 600). Значения с пробелами — в кавычках:
#   YADISK_USER=aleksej308
#   YADISK_PASS=пароль_приложения
#   YADISK_DIR="AI проекты/Backups"   (папка на Диске, кириллица допустима)
# Нет файла — загрузка пропускается, локальные копии продолжают создаваться.
CLOUD_KEEP_DAYS="${CLOUD_KEEP_DAYS:-30}"
if [ -f /etc/yadisk-credentials ]; then
  # shellcheck disable=SC1091
  . /etc/yadisk-credentials
  WEBDAV="https://webdav.yandex.ru"
  AUTH="$YADISK_USER:$YADISK_PASS"
  # URL-кодируем путь (кириллица/пробелы) по компонентам, сохраняя слэши
  CLOUD_DIR_ENC=$(python3 -c "
import urllib.parse, sys
print('/'.join(urllib.parse.quote(p) for p in sys.argv[1].split('/')))
" "${YADISK_DIR:-backups/school-survey}")

  upload() { # до 4 попыток с паузами — WebDAV Яндекса бывает капризен
    local src="$1" dst="$2" i
    for i in 1 2 3 4; do
      curl -sf --max-time 300 -u "$AUTH" -T "$src" "$WEBDAV/$CLOUD_DIR_ENC/$dst" && return 0
      sleep 10
    done
    return 1
  }
  # создаём папку и её родителей (если пользователь удалил папку на Диске —
  # скрипт сам пересоздаст путь); 405 «уже есть» — норм
  python3 -c "
import urllib.parse, sys
enc = '/'.join(urllib.parse.quote(p) for p in sys.argv[1].split('/'))
path = ''
for part in enc.split('/'):
    path += '/' + part
    print(path)
" "${YADISK_DIR:-backups/school-survey}" | while read -r dir; do
    curl -s -u "$AUTH" -X MKCOL "$WEBDAV$dir" >/dev/null 2>&1
  done

  cloud_fail=0
  for f in "$OUT_DIR"/*-latest.tar.gz "$OUT_DIR"/*-latest.sql.gz; do
    [ -e "$f" ] || continue
    name="$(basename "$f" | sed 's/-latest\./'"-$STAMP."'/')"
    if upload "$f" "$name"; then
      echo "CLOUD: $name загружен на Яндекс.Диск"
    else
      echo "CLOUD: не удалось загрузить $name (проверьте /etc/yadisk-credentials)" >&2
      notify_tg "⚠️ Бэкап: $name не загружен на Яндекс.Диск"
      cloud_fail=1
    fi
  done

  # Чистка облака: дата зашита в имени файла (-YYYY-MM-DD.), удаляем старше N дней
  cutoff=$(date -d "$CLOUD_KEEP_DAYS days ago" +%Y-%m-%d)
  cloud_list=$(curl -sf -u "$AUTH" -X PROPFIND -H "Depth: 1" "$WEBDAV/$CLOUD_DIR_ENC" \
    | grep -oE '[a-zA-Z0-9._-]+-20[0-9]{2}-[0-9]{2}-[0-9]{2}\.(tar\.gz|sql\.gz)' | sort -u)
  for name in $cloud_list; do
    fdate=$(echo "$name" | grep -oE '20[0-9]{2}-[0-9]{2}-[0-9]{2}')
    if [ "$fdate" \< "$cutoff" ]; then
      curl -sf -u "$AUTH" -X DELETE "$WEBDAV/$CLOUD_DIR_ENC/$name" \
        && echo "CLOUD: удалена старая копия $name"
    fi
  done
  [ $cloud_fail -eq 1 ] && notify_tg "⚠️ Бэкап: часть копий не попала на Яндекс.Диск — проверьте сервер"
else
  echo "CLOUD: пропущено — нет /etc/yadisk-credentials"
fi
