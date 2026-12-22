#!/usr/bin/env bash
# Тесты Mini App (наряды АСС-2.2, АСС-2.3; выдача креденшела — наряд #61,
# редизайн: кнопка web_app без токена, initData Telegram в X-ACC-Session):
# 7 тестов против настоящего mlog serve app.mlog + юниты валидации.
# Фикстуры initData собираются openssl-рецептом наряда #61 (клиент —
# как Telegram: secret = HMAC("WebAppData", bot), hash = HMAC(secret, dcs)).
#
#  1. валидный initData → /api/whoami 200 {"ok":true}
#  2. просроченный auth_date (> 3600 с) → 401
#  3. подпись чужим секретом бота → 401
#  4. мусор → 401; негативы наряда: битый hash → 401, чужой id (подпись
#     верная) → 401, substring-ловушка id (owner+цифра, подпись верная) → 401
#  5. пустой TELEGRAM_BOT_TOKEN_ACC → 503 (/api/whoami и /app)
#  6. юниты валидации initData — tests/miniapp/session.mlog (roundtrip в
#     mlog: hmac == openssl; негативы t2–t6)
#  7. в ответах /app* нет внешних URL: grep -E "https?://" modules/miniapp/static/ → пусто
#
# Плюс: статика /app /app.js /app.css — 200 и Cache-Control: no-store.
#
# Запуск из корня репо: bash tests/miniapp/run.sh [путь к mlog]
# Ожидаемо: MINIAPP OK 7/7
set -uo pipefail

ML="${1:-mlog}"
PORT=10000
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LOG="$(mktemp /tmp/acc_miniapp.XXXXXX.log)"
# тестовые значения (не секреты; без формы <digits>:AA… — gitleaks)
BOT="acc-initdata-test-bot-token"
OWNER="111222333"

cd "$ROOT"
# чистое окружение (тестовая гигиена): зеркало статики в data/
for f in data/acc.db data/memory.db; do
  if [ -e "$f" ]; then
    echo "MINIAPP FAIL: $f уже существует — нужен чистый data/ (в CI чекаут свежий)"; exit 1
  fi
done
mkdir -p data/miniapp-static
cp modules/miniapp/static/app.html modules/miniapp/static/app.js modules/miniapp/static/app.css data/miniapp-static/

METALOGOS_ENV_ALLOWLIST="ACC_INTERNAL_TOKEN,ACC_HEARTBEAT_URL,TELEGRAM_BOT_TOKEN_ACC,ACC_OWNER_TG_ID,ACC_PUBLIC_URL" \
TELEGRAM_BOT_TOKEN_ACC="$BOT" \
ACC_OWNER_TG_ID="$OWNER" \
ACC_PUBLIC_URL="https://acc-test.example" \
METALOGOS_SERVE_ALLOW_EXEC=1 \
"$ML" serve app.mlog > "$LOG" 2>&1 &
SRV=$!
trap 'kill "$SRV" 2>/dev/null || true; rm -rf data/miniapp-static; rm -f data/acc.db data/acc.db-wal data/acc.db-shm data/memory.db data/checkpoints.db' EXIT

up=0
for _ in $(seq 1 80); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/health" || true)"
  [ "$code" = "200" ] && up=1 && break
  sleep 0.25
done
if [ "$up" != "1" ]; then
  echo "MINIAPP FAIL: сервер не поднялся"; tail -10 "$LOG"; exit 1
fi

# ── фикстуры initData (рецепт наряда #61): dcs отсортирован,
#    secret = HMAC("WebAppData", bot) [hex], hash = HMAC(secret, dcs)
mku() { # $1 = auth_date, $2 = id пользователя, $3 = токен бота (дефолт $BOT)
  local ad="$1" oid="$2" bt="${3:-$BOT}"
  local ue dcs secret hash
  ue='%7B%22id%22%3A'"$oid"'%2C%22first_name%22%3A%22O%22%7D'
  dcs="auth_date=$ad
user=$ue"
  secret="$(printf '%s' "$bt" | openssl dgst -sha256 -hmac "WebAppData" | awk '{print $NF}')"
  hash="$(printf '%s' "$dcs" | openssl dgst -sha256 -hmac "$secret" | awk '{print $NF}')"
  echo "auth_date=$ad&hash=$hash&user=$ue"
}
now="$(date +%s)"
tok_ok="$(mku "$now" "$OWNER")"
tok_old="$(mku "$((now - 4000))" "$OWNER")"
tok_forg="$(mku "$now" "$OWNER" "acc-wrong-bot-secret")"
tok_foreign="$(mku "$now" "999999999")"
tok_trap="$(mku "$now" "${OWNER}0")"
# битый hash: последний hex-символ валидного hash инвертирован 0↔1
h_ok="$(printf '%s' "$tok_ok" | sed -n 's/.*hash=\([0-9a-f]*\).*/\1/p')"
last_c="${h_ok: -1}"
alt_c="1"; [ "$last_c" = "1" ] && alt_c="0"
h_bad="${h_ok:0:63}$alt_c"
tok_badhash="auth_date=$now&hash=$h_bad&user=%7B%22id%22%3A$OWNER%2C%22first_name%22%3A%22O%22%7D"

ok=0; fail=0
chk() { if [ "$1" = "$2" ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $3 (got [$1], want [$2])"; fi }

# 1: валидный initData → 200 {"ok":true}
r1="$(curl -s -o /dev/null -w '%{http_code}' -H "X-ACC-Session: $tok_ok" "http://127.0.0.1:$PORT/api/whoami" || true)"
chk "$r1" "200" "1: валидный initData → 200"
b1="$(curl -s -H "X-ACC-Session: $tok_ok" "http://127.0.0.1:$PORT/api/whoami" || true)"
chk "$b1" '{"ok":true}' "1: тело → {\"ok\":true}"
# 2: просроченный auth_date → 401
r2="$(curl -s -o /dev/null -w '%{http_code}' -H "X-ACC-Session: $tok_old" "http://127.0.0.1:$PORT/api/whoami" || true)"
chk "$r2" "401" "2: просроченный auth_date → 401"
# 3: подпись чужим секретом бота → 401
r3="$(curl -s -o /dev/null -w '%{http_code}' -H "X-ACC-Session: $tok_forg" "http://127.0.0.1:$PORT/api/whoami" || true)"
chk "$r3" "401" "3: чужой секрет бота → 401"
# 4: мусор и негативы наряда → 401
r4="$(curl -s -o /dev/null -w '%{http_code}' -H "X-ACC-Session: garbage" "http://127.0.0.1:$PORT/api/whoami" || true)"
chk "$r4" "401" "4: мусор → 401"
r4b="$(curl -s -o /dev/null -w '%{http_code}' -H "X-ACC-Session: $tok_badhash" "http://127.0.0.1:$PORT/api/whoami" || true)"
chk "$r4b" "401" "4b: битый hash → 401"
r4c="$(curl -s -o /dev/null -w '%{http_code}' -H "X-ACC-Session: $tok_foreign" "http://127.0.0.1:$PORT/api/whoami" || true)"
chk "$r4c" "401" "4c: чужой id → 401"
r4d="$(curl -s -o /dev/null -w '%{http_code}' -H "X-ACC-Session: $tok_trap" "http://127.0.0.1:$PORT/api/whoami" || true)"
chk "$r4d" "401" "4d: substring-ловушка id → 401"
# статика: /app /app.js /app.css — 200 + Content-Type + Cache-Control: no-store
h_app="$(curl -s -D - -o /dev/null "http://127.0.0.1:$PORT/app" | tr -d '\r')"
echo "$h_app" | grep -qi "^HTTP/.* 200" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app 200"; }
echo "$h_app" | grep -qi "^Content-Type: text/html" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app Content-Type"; }
echo "$h_app" | grep -qi "^Cache-Control: no-store" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app Cache-Control"; }
h_js="$(curl -s -D - -o /dev/null "http://127.0.0.1:$PORT/app.js" | tr -d '\r')"
echo "$h_js" | grep -qi "^HTTP/.* 200" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app.js 200"; }
echo "$h_js" | grep -qi "application/javascript" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app.js Content-Type"; }
echo "$h_js" | grep -qi "^Cache-Control: no-store" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app.js Cache-Control"; }
h_css="$(curl -s -D - -o /dev/null "http://127.0.0.1:$PORT/app.css" | tr -d '\r')"
echo "$h_css" | grep -qi "^HTTP/.* 200" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app.css 200"; }
echo "$h_css" | grep -qi "text/css" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app.css Content-Type"; }
echo "$h_css" | grep -qi "^Cache-Control: no-store" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app.css Cache-Control"; }
# тело /app — HTML каркаса дошёл без искажений
body_app="$(curl -s "http://127.0.0.1:$PORT/app")"
# NB (АСС-2.6): here-string вместо `echo | grep -q` — под set -o pipefail
# grep -q закрывает stdin после совпадения, echo получает SIGPIPE (rc 141)
# и проверка ложно краснеет на большом теле (проба наряда: app.js > 30 КБ)
grep -q 'id="tabs"' <<<"$body_app" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app тело каркаса"; }
# JS дошёл без маскирования (токен-подобных констант в JS нет — bridge не должен резать)
body_js="$(curl -s "http://127.0.0.1:$PORT/app.js")"
grep -q "X-ACC-Session" <<<"$body_js" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app.js тело"; }
grep -q "tgWebAppData" <<<"$body_js" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: /app.js читает tgWebAppData"; }

# 5: пустой TELEGRAM_BOT_TOKEN_ACC → 503 (второй сервер без токена бота)
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null || true
METALOGOS_ENV_ALLOWLIST="ACC_INTERNAL_TOKEN,ACC_HEARTBEAT_URL,ACC_OWNER_TG_ID,ACC_PUBLIC_URL" \
ACC_OWNER_TG_ID="$OWNER" \
ACC_PUBLIC_URL="https://acc-test.example" \
METALOGOS_SERVE_ALLOW_EXEC=1 \
"$ML" serve app.mlog > "$LOG" 2>&1 &
SRV=$!
up=0
for _ in $(seq 1 80); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/health" || true)"
  [ "$code" = "200" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "MINIAPP FAIL: второй сервер не поднялся"; tail -10 "$LOG"; exit 1; }
r5a="$(curl -s -o /dev/null -w '%{http_code}' -H "X-ACC-Session: $tok_ok" "http://127.0.0.1:$PORT/api/whoami" || true)"
chk "$r5a" "503" "5: пустой токен бота → whoami 503"
r5b="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/app" || true)"
chk "$r5b" "503" "5: пустой токен бота → /app 503"

# 6: юниты валидации initData (в mlog: roundtrip + негативы)
u="$(METALOGOS_ENV_ALLOWLIST="TELEGRAM_BOT_TOKEN_ACC,ACC_OWNER_TG_ID" TELEGRAM_BOT_TOKEN_ACC="acc-unit-test-bot-token" ACC_OWNER_TG_ID="111222333" "$ML" run tests/miniapp/session.mlog 2>/dev/null)"
echo "$u"
echo "$u" | grep -q "POLYGON miniapp-session 6/6" && ok=$((ok+1)) || { fail=$((fail+1)); echo "FAIL: 6: юниты initData"; }

# 7: нет внешних URL в статике (только относительные пути)
if grep -rnE "https?://" modules/miniapp/static/; then
  fail=$((fail+1)); echo "FAIL: 7: внешние URL в static/"
else
  ok=$((ok+1))
fi

if [ "$fail" = 0 ]; then
  echo "MINIAPP OK 7/7 (проверок: $ok)"
  exit 0
fi
echo "MINIAPP FAIL (ok=$ok fail=$fail)"; tail -10 "$LOG"
exit 1
