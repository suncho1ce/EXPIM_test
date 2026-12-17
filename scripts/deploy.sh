#!/usr/bin/env sh
# Выкладка закоммиченного состояния на сервер: архив HEAD по SSH → пересборка контейнеров.
# На сервере нужны Docker и compose; доступ к репозиторию серверу не нужен.
# Использование: DEPLOY_HOST=user@host EXPIM_DOMAIN=example.com scripts/deploy.sh
set -eu
: "${DEPLOY_HOST:?укажите DEPLOY_HOST (ssh-адрес сервера)}"
: "${EXPIM_DOMAIN:?укажите EXPIM_DOMAIN (домен демо)}"
DEPLOY_DIR="${DEPLOY_DIR:-/opt/expim}"
cd "$(dirname "$0")/.."

git archive --format=tar HEAD | ssh "$DEPLOY_HOST" "set -e
  mkdir -p '$DEPLOY_DIR' && cd '$DEPLOY_DIR' && tar -x
  echo 'EXPIM_DOMAIN=$EXPIM_DOMAIN' > deploy/.env
  cd deploy && docker compose -f docker-compose.prod.yml up -d --build --remove-orphans
  docker image prune -f >/dev/null"

for i in $(seq 1 30); do
  curl -fsS "https://$EXPIM_DOMAIN/health" && echo && exit 0
  sleep 2
done
echo "демо не ответило на /health" >&2
exit 1
