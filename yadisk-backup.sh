#!/usr/bin/env bash
# yadisk-backup — бэкап сайтов (файлы + БД) на Яндекс Диск через rclone.
# Рассчитан на Ubuntu + aaPanel (сайты в /www/wwwroot). Автоопределяет БД для UMI-CMS, WordPress, Bitrix.
#
# Команды:
#   ./yadisk-backup.sh install [--token '<json>']   установка: rclone, remote, конфиг, cron
#   yadisk-backup run [режим] [сайт ...]            запустить бэкап (все сайты или указанные)
#        режимы: --files-only | --db-only | --db-server | --all (по умолчанию берётся MODE из конфига)
#   yadisk-backup list                              показать найденные сайты и БД
#   yadisk-backup test                              проверить доступ к Яндекс Диску
#   yadisk-backup uninstall                         убрать cron и скрипт (конфиг и rclone остаются)

set -uo pipefail
export PATH="$PATH:/www/server/mysql/bin:/usr/local/mysql/bin"

CONF=/etc/yadisk-backup.conf
SELF=/usr/local/bin/yadisk-backup
CRON_FILE=/etc/cron.d/yadisk-backup
LOG=/var/log/yadisk-backup.log
LOCK=/var/lock/yadisk-backup.lock

# ---------- значения по умолчанию (переопределяются в $CONF) ----------
REMOTE="yadisk"
REMOTE_DIR="backups/$(hostname)"
WEBROOT="/www/wwwroot"
SITES=""                       # пусто = все каталоги в WEBROOT; иначе список через пробел
SKIP_SITES="default"           # какие каталоги пропускать
RETENTION_DAYS=14
TMP_DIR="/var/tmp/yadisk-backup"
CRON_SCHEDULE="30 3 * * *"
# что не класть в архив (пути относительно корня сайта)
EXCLUDES="sys-temp/cache sys-temp/runtime-cache sys-temp/session bitrix/cache bitrix/managed_cache bitrix/stack_cache wp-content/cache .git node_modules"
# дополнительные исключения: каталоги из корня каждого сайта (не затирают EXCLUDES)
EXCLUDES_EXTRA="images files"
# режим: all (файлы+БД) | files (только файлы) | db (только БД сайтов) | dbserver (все БД этого сервера, без сайтов)
MODE="all"
SKIP_DB_SITES=""               # сайты, у которых БД не выгружать (БД бэкапится на другом сервере)
SKIP_FILES_SITES=""            # сайты, у которых не архивировать файлы
# для режима dbserver: файл с доступом к MySQL (формат my.cnf: [client] user=... password=...)
DB_DEFAULTS_FILE=""
DB_LIST=""                     # какие БД выгружать через пробел; пусто = все, кроме системных
TG_TOKEN=""
TG_CHAT=""

[ -f "$CONF" ] && . "$CONF"

# ---------- утилиты ----------
log() { echo "[$(date '+%F %T')] $*" | tee -a "$LOG"; }

notify() {
  [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ] || return 0
  curl -s -m 15 "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TG_CHAT}" \
    --data-urlencode "text=[$(hostname)] $*" >/dev/null 2>&1 || true
}

need_root() { [ "$(id -u)" -eq 0 ] || { echo "Нужен root"; exit 1; }; }

ini_get() { # ini_get ключ файл
  grep -E "^[[:space:]]*$1[[:space:]]*=" "$2" 2>/dev/null | head -1 \
    | sed -E 's/^[^=]*=[[:space:]]*//; s/\r$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/'"; s/^'(.*)'\$/\\1/"
}
php_define() { # php_define ИМЯ файл
  grep -E "define\([[:space:]]*['\"]$1['\"]" "$2" 2>/dev/null | head -1 \
    | sed -E "s/.*define\([^,]*,[[:space:]]*['\"](.*)['\"][[:space:]]*\).*/\1/"
}
php_var() { # php_var ИМЯ файл  (для $DBName = "x";)
  grep -E "^[[:space:]]*\\\$$1[[:space:]]*=" "$2" 2>/dev/null | head -1 \
    | sed -E "s/^[^=]*=[[:space:]]*['\"](.*)['\"][[:space:]]*;.*/\1/"
}

# Определение БД сайта. Заполняет DB_HOST DB_USER DB_PASS DB_NAME, CMS.
detect_db() {
  local d="$1"
  DB_HOST=""; DB_USER=""; DB_PASS=""; DB_NAME=""; CMS=""
  if [ -f "$d/config.ini" ] && grep -q '^\s*core\.dbname' "$d/config.ini"; then
    CMS="umi"
    DB_HOST=$(ini_get 'core\.host' "$d/config.ini")
    DB_USER=$(ini_get 'core\.login' "$d/config.ini")
    DB_PASS=$(ini_get 'core\.password' "$d/config.ini")
    DB_NAME=$(ini_get 'core\.dbname' "$d/config.ini")
  elif [ -f "$d/wp-config.php" ]; then
    CMS="wordpress"
    DB_HOST=$(php_define DB_HOST "$d/wp-config.php")
    DB_USER=$(php_define DB_USER "$d/wp-config.php")
    DB_PASS=$(php_define DB_PASSWORD "$d/wp-config.php")
    DB_NAME=$(php_define DB_NAME "$d/wp-config.php")
  elif [ -f "$d/bitrix/php_interface/dbconn.php" ]; then
    CMS="bitrix"
    local f="$d/bitrix/php_interface/dbconn.php"
    DB_HOST=$(php_var DBHost "$f"); DB_USER=$(php_var DBLogin "$f")
    DB_PASS=$(php_var DBPassword "$f"); DB_NAME=$(php_var DBName "$f")
  fi
  [ -n "$DB_HOST" ] || DB_HOST="localhost"
  [ -n "$DB_NAME" ] && [ -n "$DB_USER" ]
}

site_list() {
  local s
  if [ -n "$SITES" ]; then
    for s in $SITES; do echo "$s"; done
  else
    for s in "$WEBROOT"/*/; do
      s=$(basename "$s")
      case " $SKIP_SITES " in *" $s "*) continue;; esac
      echo "$s"
    done
  fi
}

# ---------- бэкап одного сайта ----------
backup_site() {
  local site="$1" dir="$WEBROOT/$1" date out ex rc=0
  [ -d "$dir" ] || { log "[$site] каталог не найден"; return 1; }
  date=$(date +%F_%H-%M)
  local do_db=1 do_files=1
  [ "$MODE" = "files" ] && do_db=0
  [ "$MODE" = "db" ] && do_files=0
  case " $SKIP_DB_SITES " in *" $site "*) do_db=0;; esac
  case " $SKIP_FILES_SITES " in *" $site "*) do_files=0;; esac
  out="$TMP_DIR/$site"
  rm -rf "$out"; mkdir -p "$out"

  # --- БД ---
  if [ "$do_db" -eq 0 ]; then
    :
  elif detect_db "$dir"; then
    local host="$DB_HOST" port=""
    case "$host" in *:*) port="${host##*:}"; host="${host%%:*}";; esac
    local args=(-h "$host" -u "$DB_USER" --single-transaction --quick --routines --triggers --default-character-set=utf8mb4)
    [ -n "$port" ] && args+=(-P "$port")
    log "[$site] дамп БД $DB_NAME ($CMS)"
    if ! MYSQL_PWD="$DB_PASS" mysqldump "${args[@]}" "$DB_NAME" 2>"$out/dump.err" | gzip > "$out/${site}_db_${date}.sql.gz" \
       || [ "${PIPESTATUS[0]}" -ne 0 ]; then
      log "[$site] ОШИБКА дампа БД: $(head -c 300 "$out/dump.err")"
      rm -f "$out/${site}_db_${date}.sql.gz"; rc=1
    fi
    rm -f "$out/dump.err"
  else
    log "[$site] БД не определена автоматически — только файлы"
  fi

  # --- файлы ---
  if [ "$do_files" -eq 1 ]; then
    local tar_ex=() trc
    for ex in $EXCLUDES $EXCLUDES_EXTRA; do tar_ex+=(--exclude="$site/$ex"); done
    log "[$site] архивирую файлы"
    tar -czf "$out/${site}_files_${date}.tar.gz" "${tar_ex[@]}" -C "$WEBROOT" "$site" 2>"$out/tar.err"
    trc=$?
    # код 1 у tar = «файл изменился при чтении», не критично
    if [ "$trc" -gt 1 ]; then log "[$site] ОШИБКА tar: $(head -c 300 "$out/tar.err")"; rc=1; fi
    rm -f "$out/tar.err"
  fi

  # --- загрузка ---
  if ls "$out"/* >/dev/null 2>&1; then
    log "[$site] загрузка на $REMOTE:$REMOTE_DIR/$site/$date"
    if ! rclone copy "$out" "$REMOTE:$REMOTE_DIR/$site/$date" --transfers 2 --retries 3 --log-file "$LOG" --log-level ERROR; then
      log "[$site] ОШИБКА загрузки"; rc=1
    fi
  else
    log "[$site] нечего загружать"
    [ "$do_files" -eq 1 ] && rc=1
  fi
  rm -rf "$out"
  return $rc
}

# Режим dbserver: на сервере только БД, сайтов нет. Доступ берётся из DB_DEFAULTS_FILE.
backup_server_dbs() {
  [ -n "$DB_DEFAULTS_FILE" ] && [ -f "$DB_DEFAULTS_FILE" ] || { log "[db-server] не задан или не найден DB_DEFAULTS_FILE"; return 1; }
  local date out db dbs rc=0
  date=$(date +%F_%H-%M)
  out="$TMP_DIR/_databases"
  rm -rf "$out"; mkdir -p "$out"
  dbs="$DB_LIST"
  if [ -z "$dbs" ]; then
    dbs=$(mysql --defaults-extra-file="$DB_DEFAULTS_FILE" -N -e 'SHOW DATABASES' 2>/dev/null \
          | grep -Ev '^(information_schema|performance_schema|mysql|sys)$')
  fi
  [ -n "$dbs" ] || { log "[db-server] не удалось получить список баз"; return 1; }
  for db in $dbs; do
    log "[db-server] дамп $db"
    if ! mysqldump --defaults-extra-file="$DB_DEFAULTS_FILE" --single-transaction --quick --routines --triggers \
         --default-character-set=utf8mb4 "$db" 2>"$out/err" | gzip > "$out/${db}_${date}.sql.gz"; then
      log "[db-server] ОШИБКА дампа $db: $(head -c 300 "$out/err")"
      rm -f "$out/${db}_${date}.sql.gz"; rc=1
    fi
  done
  rm -f "$out/err"
  if ls "$out"/*.sql.gz >/dev/null 2>&1; then
    log "[db-server] загрузка на $REMOTE:$REMOTE_DIR/_databases/$date"
    rclone copy "$out" "$REMOTE:$REMOTE_DIR/_databases/$date" --transfers 2 --retries 3 --log-file "$LOG" --log-level ERROR || rc=1
  else
    rc=1
  fi
  rm -rf "$out"
  return $rc
}

cmd_run() {
  exec 9>"$LOCK"
  flock -n 9 || { log "Уже запущено"; exit 0; }
  command -v rclone >/dev/null || { log "rclone не установлен"; exit 1; }
  mkdir -p "$TMP_DIR"
  local sites=() failed=() s
  while [ $# -gt 0 ]; do
    case "$1" in
      --files-only) MODE=files;;
      --db-only)    MODE=db;;
      --db-server)  MODE=dbserver;;
      --all)        MODE=all;;
      *) break;;
    esac
    shift
  done
  sites=("$@")
  if [ "$MODE" = "dbserver" ]; then
    log "=== старт бэкапа БД сервера ==="
    backup_server_dbs || failed+=("db-server")
  else
    [ ${#sites[@]} -eq 0 ] && mapfile -t sites < <(site_list)
    log "=== старт бэкапа ($MODE): ${#sites[@]} сайт(ов) ==="
    for s in "${sites[@]}"; do
      backup_site "$s" || failed+=("$s")
    done
  fi
  # ротация в облаке
  rclone delete "$REMOTE:$REMOTE_DIR" --min-age "${RETENTION_DAYS}d" --rmdirs >>"$LOG" 2>&1 \
    || log "Ротация в облаке не удалась"
  if [ ${#failed[@]} -gt 0 ]; then
    log "=== завершено с ошибками: ${failed[*]} ==="
    notify "Бэкап завершён с ошибками: ${failed[*]}"
    exit 1
  fi
  log "=== бэкап завершён успешно ==="
}

cmd_list() {
  local s
  printf "%-32s %-10s %s\n" "САЙТ" "CMS" "БД"
  while read -r s; do
    if detect_db "$WEBROOT/$s"; then
      printf "%-32s %-10s %s@%s/%s\n" "$s" "$CMS" "$DB_USER" "$DB_HOST" "$DB_NAME"
    else
      printf "%-32s %-10s %s\n" "$s" "-" "(БД не найдена, будут только файлы)"
    fi
  done < <(site_list)
}

cmd_test() {
  rclone about "$REMOTE:" && rclone lsd "$REMOTE:" && echo "OK: доступ к Яндекс Диску есть"
}

# ---------- установка ----------
cmd_install() {
  need_root
  local token=""
  [ "${1:-}" = "--token" ] && token="${2:-}"

  if ! command -v rclone >/dev/null; then
    echo ">> Ставлю rclone"
    curl -fsSL https://rclone.org/install.sh | bash || { echo "Не удалось установить rclone"; exit 1; }
  fi

  if ! rclone listremotes | grep -q "^${REMOTE}:$"; then
    if [ -z "$token" ]; then
      cat <<EOF

>> Нужен токен Яндекс Диска. На своём компьютере (где есть браузер и rclone) выполните:

     rclone authorize "yandex"

   Откроется браузер, разрешите доступ. В консоли появится строка вида {"access_token":"...",...}
   Скопируйте её целиком и вставьте ниже.

EOF
      read -r -p "Токен: " token
    fi
    [ -n "$token" ] || { echo "Токен пустой"; exit 1; }
    rclone config create "$REMOTE" yandex token "$token" >/dev/null
  fi

  echo ">> Проверяю доступ"
  rclone lsd "$REMOTE:" >/dev/null || { echo "Нет доступа к Яндекс Диску, проверьте токен"; exit 1; }

  # скрипт в PATH
  install -m 0755 "$(readlink -f "$0")" "$SELF"

  # конфиг (не перезатираем существующий)
  if [ ! -f "$CONF" ]; then
    cat > "$CONF" <<EOF
# Конфиг yadisk-backup. Раскомментируйте и измените нужное.
REMOTE="$REMOTE"
REMOTE_DIR="$REMOTE_DIR"
WEBROOT="$WEBROOT"
#SITES="site1.ru site2.ru"      # пусто = все сайты в WEBROOT
SKIP_SITES="$SKIP_SITES"
RETENTION_DAYS=$RETENTION_DAYS
CRON_SCHEDULE="$CRON_SCHEDULE"
#EXCLUDES="$EXCLUDES"
EXCLUDES_EXTRA="$EXCLUDES_EXTRA"   # каталоги из корня сайта, которые не попадают в архив
#MODE="all"                     # all | files | db | dbserver
#SKIP_DB_SITES=""               # сайты без выгрузки БД
#SKIP_FILES_SITES=""            # сайты без выгрузки файлов
#DB_DEFAULTS_FILE="/root/.backup-my.cnf"   # для MODE=dbserver
#DB_LIST=""                     # для MODE=dbserver; пусто = все базы
#TG_TOKEN=""                    # токен Telegram-бота для уведомлений об ошибках
#TG_CHAT=""                     # chat_id
EOF
    chmod 600 "$CONF"
  fi
  . "$CONF"

  echo "$CRON_SCHEDULE root $SELF run >/dev/null 2>&1" > "$CRON_FILE"
  chmod 644 "$CRON_FILE"

  echo
  echo "Готово."
  echo "  Конфиг:   $CONF"
  echo "  Cron:     $CRON_SCHEDULE  (файл $CRON_FILE)"
  echo "  Лог:      $LOG"
  echo "  Проверка: yadisk-backup list && yadisk-backup run"
}

cmd_uninstall() {
  need_root
  rm -f "$CRON_FILE" "$SELF"
  echo "Cron и скрипт удалены. Конфиг $CONF и rclone-remote оставлены."
}

case "${1:-}" in
  install)   shift; cmd_install "$@";;
  run)       shift; cmd_run "$@";;
  list)      cmd_list;;
  test)      cmd_test;;
  uninstall) cmd_uninstall;;
  *) sed -n '2,12p' "$0";;
esac
