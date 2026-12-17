#!/usr/bin/env sh
# Применяет db/schema_postgres.sql к чистому PostgreSQL 16 и прогоняет db/smoke_postgres.sql.
# Нужен только Docker. Контейнер одноразовый (--rm).
set -eu
cd "$(dirname "$0")/.."
DB_DIR="$(pwd)/db"

MSYS_NO_PATHCONV=1 docker run --rm \
  -e POSTGRES_HOST_AUTH_METHOD=trust \
  -v "$DB_DIR:/sql:ro" \
  postgres:16-alpine sh -c '
    docker-entrypoint.sh postgres >/dev/null 2>&1 &
    for i in $(seq 1 30); do pg_isready -U postgres -q && break; sleep 1; done
    sleep 2
    psql -U postgres -q -v ON_ERROR_STOP=1 -f /sql/schema_postgres.sql
    echo "schema: OK"
    psql -U postgres -q -v ON_ERROR_STOP=1 -f /sql/smoke_postgres.sql 2>&1 | sed "s/^psql:[^:]*:[0-9]*: //"
  '
