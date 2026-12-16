#!/usr/bin/env bash
# Для отдельного учебного проекта mm-p4. Пароли в лог не выводятся.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
export MM_STATE="${MM_STATE:-$HOME/.local/state/mm-p4}"
mkdir -p "$MM_STATE"
exec 9>"$MM_STATE/migration.lock"
flock -n 9 || { echo "Another migration is running"; exit 1; }
marker="$MM_STATE/.migration_completed"
legacy() { docker compose -p mm-p4 -f legacy/docker-compose.yml "$@"; }
prod() { docker compose -p mm-p4 -f docker-compose.prod.yml "$@"; }
sql() { prod exec -T db-postgres psql -X -v ON_ERROR_STOP=1 -U mmuser -d mattermost "$@"; }
check_env() {
  local key
  for key in "$@"; do
    [[ ${!key:-} =~ ^[a-zA-Z0-9._~-]{12,128}$ ]] || { echo "Missing or non URL-safe value: $key"; exit 1; }
  done
}
prepare() {
  legacy up -d
  if [[ ! -s "$MM_STATE/control.json" ]]; then
    python3 check.py seed
  else
    echo "Using original control.json"
  fi
}
backup() {
  legacy stop mattermost
  out="$MM_STATE/mattermost_mysql_backup_$(date -u +%Y%m%dT%H%M%SZ)_${GITHUB_RUN_ID:-local}.sql.gz"
  legacy exec -T mattermost-mysql sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysqldump --single-transaction --no-tablespaces -uroot mattermost' | gzip > "$out.tmp"
  gzip -t "$out.tmp"
  mv "$out.tmp" "$out"
  echo "MySQL backup: $(basename "$out") ($(wc -c < "$out") bytes)"
  legacy rm -f mattermost
  prod up -d --wait db-postgres
}
schema() {
  echo "Creating the native PostgreSQL schema with Mattermost 9.5.0"
  # На повторе работаем только в специальной БД лабораторного стенда.
  sql -qc 'DROP SCHEMA IF EXISTS public CASCADE; CREATE SCHEMA public AUTHORIZATION mmuser;' 2>"$MM_STATE/schema.log"
  export MM_SQLSETTINGS_DRIVERNAME=postgres
  export MM_SQLSETTINGS_DATASOURCE="postgres://mmuser:${DB_POSTGRES_PASSWORD}@db-postgres:5432/mattermost?sslmode=disable"
  docker run --rm --network mm-p4_default -e MM_SQLSETTINGS_DRIVERNAME -e MM_SQLSETTINGS_DATASOURCE \
    --entrypoint /mattermost/bin/mattermost "${MM9_IMAGE:-mattermost/mattermost-team-edition:9.5.0}" db migrate > "$MM_STATE/mm-schema.log" 2>&1
  unset MM_SQLSETTINGS_DRIVERNAME MM_SQLSETTINGS_DATASOURCE
  sql -Atc "select count(*) || ' native tables' from pg_tables where schemaname='public'"
}
load() {
  echo 'pgloader: --with "include drop" -> staging schema mattermost'
  export MYSQL_URL="mysql://mmuser:${DB_MYSQL_USER_PASSWORD}@mattermost-mysql:3306/mattermost"
  export PG_URL="postgresql://mmuser:${DB_POSTGRES_PASSWORD}@db-postgres:5432/mattermost"
  # Сырые диагностические сообщения загрузчика могут содержать DSN.
  # Не показываем URI и не сохраняем пароль в файлах отчёта.
  if ! docker run --rm --network mm-p4_default -e MYSQL_URL -e PG_URL \
    "${LOADER_IMAGE:-mattermost/mattermost-pgloader:latest}" \
    sh -ec 'pgloader --with "include drop" --with "create no indexes" --with "no foreign keys" --with "workers = 2" --with "concurrency = 1" "$MYSQL_URL" "$PG_URL"' 2>&1 |
      python3 -c 'import sys,os
for line in sys.stdin:
    for name in ("DB_MYSQL_USER_PASSWORD","DB_POSTGRES_PASSWORD"):
        line=line.replace(os.environ[name],"***")
    print(line,end="")' > "$MM_STATE/loader.log"
  then
    tail -n 12 "$MM_STATE/loader.log"
    return 1
  fi
  unset MYSQL_URL PG_URL
  grep -Ei 'mattermost\.(users|posts|teams|channels) |total import time' "$MM_STATE/loader.log"
  if grep -Eq 'ERROR|FATAL|KABOOM' "$MM_STATE/loader.log"; then return 1; fi
}
transfer() {
  sql < transfer.sql
  count=$(sql -Atc "SELECT count(*) FROM public.posts WHERE type='' AND channelid=(SELECT id FROM public.channels WHERE type='P' AND name='migration-check')")
  [[ "$count" == 4 ]] || { echo "Unexpected post count: $count"; exit 1; }
  echo "PostgreSQL: $count private test messages"
  # Состояние после COMMIT. При обрыве во время обновления не перезаписываем БД.
  touch "$MM_STATE/.copied"
}
deploy() {
  prod up -d --build --remove-orphans
  python3 check.py verify
  sql -Atc "SELECT 'PostgreSQL ' || current_setting('server_version')"
  [[ -z $(docker ps -aq --filter label=com.docker.compose.project=mm-p4 --filter label=com.docker.compose.service=mattermost-mysql) ]]
  echo "MySQL container absent"
  prod ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'
}
main() {
  check_env DB_POSTGRES_PASSWORD MM_ADMIN_PASSWORD
  if [[ -f "$marker" ]]; then
    echo ".migration_completed found: SKIP backup, pgloader and data transfer"
    docker volume inspect mm-p4_postgres_data mm-p4_mattermost_data > /dev/null
  elif [[ -f "$MM_STATE/.copied" ]]; then
    echo "SQL transaction already committed. Resuming deployment."
    docker volume inspect mm-p4_postgres_data mm-p4_mattermost_data > /dev/null
  else
    check_env DB_MYSQL_ROOT_PASSWORD DB_MYSQL_USER_PASSWORD
    if docker volume inspect mm-p4_postgres_data >/dev/null 2>&1 && [[ ! -e "$MM_STATE/.started" ]]; then
      echo "Unmanaged target volume: refusing to replace data"; exit 1
    fi
    touch "$MM_STATE/.started"
    prepare
    backup
    schema
    load
    transfer
  fi
  deploy
  if [[ ! -f "$marker" ]]; then
    date -u +%FT%TZ > "$marker.tmp"
    mv "$marker.tmp" "$marker"
    echo "Created .migration_completed after successful verification"
  fi
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main; fi
