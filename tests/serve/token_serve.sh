#!/usr/bin/env bash
# #54 A.1-кватер/пента (аудит 25.11): гвард ACC_INTERNAL_TOKEN внутренних
# маршрутов app.mlog под НАСТОЯЩИМ mlog serve (продовое приложение).
#
#   1. env-значение с хвостовым « \n» (как бывает в Render) против чистого
#      заголовка → 200 (trim ОБЕИХ сторон; до фикса — 401: оба старта
#      прода 20.11 duty=401 deadlines=401 secretary=401; проба 17:
#      curl/HTTP обрезают значение заголовка, env() хранит как есть);
#   2. неверный токен → 401;
#   3. без заголовка → 401;
#   4. пробельно-пустой токен (только пробелы/перевод строки) → 503
#      «internal token not configured» (fail-closed различим, не 401);
#   5. имя вне METALOGOS_ENV_ALLOWLIST (переменная задана) → 503 «не
#      настроено» (до фикса: 500 [ENV_NOT_PERMITTED] — проба 17; в логе
#      маршрута не должно быть ROUTE_HANDLER_ERROR).
#
# Маршрут проверки — /internal/ledger/verify (лёгкий: экспорт+верификация
# журнала; без сайтов, кронов и фейк-сайта).
#
# Запуск из корня репо: bash tests/serve/token_serve.sh [путь к mlog]
# Ожидаемо: SERVE token OK 5/5
set -uo pipefail

ML="${1:-mlog}"
PORT=10000
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LOG="$(mktemp /tmp/acc_serve_token.XXXXXX.log)"

cd "$ROOT"

# ── тестовая гигиена: продовый data/ должен быть чист (CI — свежий чекаут)
for f in data/acc.db data/acc.db-wal data/acc.db-shm data/memory.db; do
  if [ -e "$f" ]; then
    echo "SERVE token FAIL: $f уже существует — нужен чистый data/ (в CI чекаут свежий)"; exit 1
  fi
done

up() {
  for _ in $(seq 1 80); do
    code="$(curl -s -o /dev/null -w '%{http_code}' -m 2 "http://127.0.0.1:$PORT/health" || true)"
    [ "$code" = "200" ] && return 0
    sleep 0.25
  done
  echo "SERVE token FAIL: сервер не поднялся"; tail -10 "$LOG"; exit 1
}

kill_srv() {
  if [ -n "${SRV:-}" ]; then kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null || true; fi
  for _ in $(seq 1 20); do
    curl -s -o /dev/null -m 1 "http://127.0.0.1:$PORT/health" 2>/dev/null || break
    sleep 0.5
  done
}
trap kill_srv EXIT

ok=0; fail=0
chk() { if [ "$1" = "$2" ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $3 (got [$1], want [$2])"; fi }

# ── serve 1: имя в allowlist, значение с хвостовым « \n» (кейсы 1–3)
# Токен тестовый, не секрет; собран printf, чтобы не выглядеть
# токен-подобным литералом (гигиена gitleaks, как в cron_dispatch.sh).
TOKVAL="$(printf '\160\157\154\171\40\164\157\153\40\12')"   # "poly tok \n"
METALOGOS_SERVE_BACKEND=interpreter \
METALOGOS_ENV_ALLOWLIST="ACC_INTERNAL_TOKEN,ACC_HEARTBEAT_URL" \
ACC_INTERNAL_TOKEN="$TOKVAL" \
"$ML" serve app.mlog > "$LOG" 2>&1 &
SRV=$!
up

c1="$(curl -s -o /dev/null -w '%{http_code}' -m 30 -H "X-Internal-Token: poly tok" "http://127.0.0.1:$PORT/internal/ledger/verify" || true)"
chk "$c1" "200" "1: env с хвостом « \\n» против чистого заголовка → 200 (trim обеих сторон)"
b1="$(curl -s -m 30 -H "X-Internal-Token: poly tok" "http://127.0.0.1:$PORT/internal/ledger/verify" || true)"
echo "1: тело → $b1"
echo "$b1" | grep -q '"ok":true' && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: 1: тело {\"ok\":true}"; }
c2="$(curl -s -o /dev/null -w '%{http_code}' -m 30 -H "X-Internal-Token: wrong" "http://127.0.0.1:$PORT/internal/ledger/verify" || true)"
chk "$c2" "401" "2: неверный токен → 401"
c3="$(curl -s -o /dev/null -w '%{http_code}' -m 30 "http://127.0.0.1:$PORT/internal/ledger/verify" || true)"
chk "$c3" "401" "3: без заголовка → 401"
kill_srv

# ── serve 2: пробельно-пустой токен (кейс 4)
TOKVAL="$(printf '\40\40\40\12')"   # "   \n"
METALOGOS_SERVE_BACKEND=interpreter \
METALOGOS_ENV_ALLOWLIST="ACC_INTERNAL_TOKEN,ACC_HEARTBEAT_URL" \
ACC_INTERNAL_TOKEN="$TOKVAL" \
"$ML" serve app.mlog > "$LOG" 2>&1 &
SRV=$!
up
c4="$(curl -s -o /dev/null -w '%{http_code}' -m 30 -H "X-Internal-Token: poly tok" "http://127.0.0.1:$PORT/internal/ledger/verify" || true)"
chk "$c4" "503" "4: пробельно-пустой токен → 503 «не настроено» (не 401)"
kill_srv

# ── serve 3: имя вне allowlist, переменная задана (кейс 5)
TOKVAL="poly tok"
METALOGOS_SERVE_BACKEND=interpreter \
METALOGOS_ENV_ALLOWLIST="ACC_HEARTBEAT_URL" \
ACC_INTERNAL_TOKEN="$TOKVAL" \
"$ML" serve app.mlog > "$LOG" 2>&1 &
SRV=$!
up
c5="$(curl -s -o /dev/null -w '%{http_code}' -m 30 -H "X-Internal-Token: poly tok" "http://127.0.0.1:$PORT/internal/ledger/verify" || true)"
chk "$c5" "503" "5: имя вне allowlist → 503 «не настроено» (до фикса 500)"
if grep -q 'ROUTE_HANDLER_ERROR' "$LOG"; then
  fail=$((fail+1)); echo "FAIL: 5: ROUTE_HANDLER_ERROR в логе маршрута (500-путь не закрыт)"
else
  ok=$((ok+1))
fi
kill_srv

if [ "$fail" = 0 ]; then
  echo "SERVE token OK 5/5 (проверок: $ok)"
  exit 0
fi
echo "SERVE token FAIL (ok=$ok fail=$fail)"; tail -10 "$LOG"
exit 1
