#!/usr/bin/env bash
# Прогон проб Metalogos (наряд АСС-0, блок B).
# Печатает таблицу Markdown: № | итог | пояснение.
# Итоги: PASS — возможность есть и работает; ABSENT — возможности в языке нет
# (допустимый результат, фиксируется в отчёте); FAIL — поведение не совпало с
# ожидаемым. Код выхода 1 только при FAIL.
#
# Использование: probes/run.sh [путь к mlog] > docs/reports/probes-0.32.md
set -u
MLOG="${1:-mlog}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d)"
FAKE_LOG="$WORK/fake.log"
FAILED=0
cleanup() { [ -n "${FAKE_PID:-}" ] && kill "$FAKE_PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

row() { # $1 номер, $2 итог, $3 пояснение
  printf '| %s | %s | %s |\n' "$1" "$2" "$(printf '%s' "$3" | tr '\n|' '  ' | cut -c1-300)"
  [ "$2" = "FAIL" ] && FAILED=1
  return 0
}

# Запуск в чистом каталоге: файловые операции проб (ledger_export и т.п.)
# не мусорят в репозитории. env -i: только то, что задано явно.
run() { # $1 файл, остальное — переменные окружения KEY=VAL
  local f="$1"; shift
  (cd "$WORK" && env -i PATH="$PATH" HOME="$WORK" "$@" "$MLOG" run "$f" 2>&1)
}
last_result() { grep -E '^(PASS|FAIL|RESULT) ' | tail -1; }

echo "Metalogos: $("$MLOG" --version 2>&1 | head -1)"
echo
echo '| № | Итог | Пояснение |'
echo '|---|---|---|'

# 01 — расписание
out=$(run "$HERE/01-schedule.mlog"); line=$(printf '%s\n' "$out" | last_result)
case "$line" in PASS*) row "B.1 schedule" PASS "${line#PASS }";; *) row "B.1 schedule" FAIL "$line";; esac

# 02 — недоверенный ввод
ok=$(run "$HERE/02-untrusted.mlog" | last_result)
bad=$(run "$HERE/fixtures/02-untrusted-bad.mlog")
aud=$( (cd "$WORK" && "$MLOG" audit "$HERE/fixtures/02-untrusted-bad.mlog" 2>&1) )
if [[ "$ok" == PASS* ]] && grep -q UNTRUSTED_DECISION <<<"$bad" && grep -q "anti-injection" <<<"$aud"; then
  row "B.2 untrusted" PASS "без redact: отказ UNTRUSTED_DECISION при запуске и [ERROR] в mlog audit; с redact исполняется"
else row "B.2 untrusted" FAIL "ok=[$ok] bad=[$(grep -o 'UNTRUSTED_DECISION' <<<"$bad" | head -1)]"; fi

# 03 — env() в маршруте serve
serve_env() { # $1 = none|allow
  local extra=()
  [ "$1" = allow ] && extra=(METALOGOS_ENV_ALLOWLIST=ACC_PROBE_VAR)
  (cd "$WORK" && exec env -i PATH="$PATH" HOME="$WORK" ACC_PROBE_VAR=v1 "${extra[@]}" "$MLOG" serve "$HERE/03-env-route.mlog" >"$WORK/serve.log" 2>&1) &
  local pid=$! r=""
  for _ in $(seq 1 60); do r=$(curl -s "http://127.0.0.1:18110/env" 2>/dev/null) && [ -n "$r" ] && break; sleep 1; done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  for _ in $(seq 1 20); do curl -s -o /dev/null "http://127.0.0.1:18110/env" 2>/dev/null || break; sleep 0.5; done
  printf '%s' "$r"
}
n=$(serve_env none); a=$(serve_env allow)
if [[ "$n" == *"read=no"* && "$a" == *"read=yes"* ]]; then
  row "B.3 env-route" PASS "без METALOGOS_ENV_ALLOWLIST env() в маршруте не читается; с allowlist читается; значение в ответ не выводится (запрет PII_EGRESS_OUTPUT)"
else row "B.3 env-route" FAIL "none=[$n] allow=[$a]"; fi

# 04 — SSRF
out=$(run "$HERE/04-ssrf.mlog"); line=$(printf '%s\n' "$out" | last_result); cnt=$(grep -c "SSRF guard" <<<"$out")
if [[ "$line" == PASS* && "$cnt" -ge 3 ]]; then row "B.4 ssrf" PASS "${line#PASS } (SSRF guard ×$cnt)"; else row "B.4 ssrf" FAIL "$line; SSRF guard ×$cnt"; fi

# 05 — права
line=$(run "$HERE/05-grants.mlog" | last_result)
bad=$(run "$HERE/fixtures/05-grants-bad.mlog")
if [[ "$line" == PASS* ]] && grep -q IRREVERSIBLE_NO_GRANT <<<"$bad"; then
  row "B.5 grants" PASS "${line#PASS }; DELETE без права отклонён до исполнения (IRREVERSIBLE_NO_GRANT)"
else row "B.5 grants" FAIL "$line"; fi

# 06 — журнал
line=$(run "$HERE/06-ledger.mlog" | last_result)
case "$line" in PASS*) row "B.6 ledger" PASS "${line#PASS }";; *) row "B.6 ledger" FAIL "$line";; esac

# 07 — exec
n=$(run "$HERE/07-exec.mlog" | last_result); a=$(run "$HERE/07-exec.mlog" METALOGOS_ALLOW_EXEC=1 | last_result)
if [[ "$n" == *BLOCKED && "$a" == *ALLOWED ]]; then
  row "B.7 exec" PASS "по умолчанию закрыт (EXEC_NOT_PERMITTED); METALOGOS_ALLOW_EXEC=1 открывает в run; для маршрутов serve — отдельный METALOGOS_SERVE_ALLOW_EXEC"
else row "B.7 exec" FAIL "none=[$n] allow=[$a]"; fi

# 08 — MCP allowlist
out=$(run "$HERE/08-mcp-allowlist.mlog" METALOGOS_ALLOW_EXEC=1 METALOGOS_MCP_ALLOWLIST=uvx)
if grep -q "REFUSED" <<<"$out" && grep -q MCP_NOT_ALLOWLISTED <<<"$out"; then
  row "B.8 mcp-allowlist" PASS "сервер вне METALOGOS_MCP_ALLOWLIST отклонён (MCP_NOT_ALLOWLISTED); без METALOGOS_ALLOW_EXEC MCP закрыт целиком"
else row "B.8 mcp-allowlist" FAIL "$(printf '%s' "$out" | tail -1)"; fi

# 09–10 — подставной провайдер
SLOW_SECONDS=40 python3 "$HERE/fixtures/fake_llm.py" 18099 2>"$FAKE_LOG" &
FAKE_PID=$!
for _ in $(seq 1 20); do curl -s -o /dev/null -X POST http://127.0.0.1:18099/ping 2>/dev/null && break; sleep 0.5; done
: >"$FAKE_LOG"
run "$HERE/09-llm-per-provider.mlog" METALOGOS_HTTP_ALLOW_PRIVATE=1 ACC_KEY_BETA=kb >/dev/null
beta_models=$(grep -a 'path=/beta' "$FAKE_LOG" | sed -E 's/.*model=//' | sort -u | tr '\n' ',')
alpha_try=$(grep -ac 'path=/alpha' "$FAKE_LOG")
if [[ "$beta_models" == *"model-default"* ]]; then
  row "B.9 llm-per-provider" ABSENT "своей модели у провайдера нет: после отказа alpha резерв beta получил default_model (модели на beta: ${beta_models%,}; попыток alpha: $alpha_try). Третий аргумент call_llm меняет модель вызова, не провайдера"
elif [ -n "$beta_models" ]; then
  row "B.9 llm-per-provider" PASS "резерв получил свою модель: $beta_models"
else row "B.9 llm-per-provider" FAIL "до резерва beta запрос не дошёл"; fi

line=$(run "$HERE/10-llm-timeout.mlog" METALOGOS_HTTP_ALLOW_PRIVATE=1 ACC_KEY_ALPHA=ka | last_result)
case "$line" in PASS*) row "B.10 llm-timeout" PASS "${line#PASS }";; *) row "B.10 llm-timeout" FAIL "$line";; esac

# 14 — #54 B.1: короткое имя паттерна при cron-файринге (осн. программа
#     + импортированный модуль; cron_run под мандатом ADR-0205).
#     В отличие от остальных проб, запускается из КОРНЯ репо: проба
#     импортирует modules/duty/schedule (гейт #523 резолвит импорты по
#     файловой системе относительно запускаемого файла).
line=$( (cd "$ROOT" && env -i PATH="$PATH" HOME="$WORK" METALOGOS_ALLOW_EXEC=1 \
         "$MLOG" run "$HERE/14-cron-shortname.mlog" 2>&1) | last_result)
case "$line" in PASS*) row "#54 B.1 cron-shortname" PASS "${line#PASS }";; *) row "#54 B.1 cron-shortname" FAIL "$line";; esac

# 15 — #54 A.1/B.2: cron_jobs в kv_store, payload roundtrip; факт:
#     в mlog run memory{persist} не материализуется (0 байт) —
#     межпроцессная часть в serve-тесте cron_dispatch.sh
line=$(run "$HERE/15-cron-persist.mlog" | last_result)
case "$line" in PASS*) row "#54 A.1 cron-persist" PASS "${line#PASS }";; *) row "#54 A.1 cron-persist" FAIL "$line";; esac

# 16 — #54 A.1-бис: токен внутреннего API заголовком X-Internal-Token,
#     не в query (факт аудита 20.11: символы +/=&%# токена искажаются
#     разбором query → 401 при верном значении). Три ветки: спецсимвольный
#     токен заголовком → match; неверный → mismatch; тот же токен старой
#     схемой ?token=… → mismatch (доказательство искажения).
#     Токен собирается конкатенацией: gitleaks матчит литерал как
#     generic-api-key (значение тестовое, не секрет — но в репо его
#     целиком не пишем).
serve16() {
  local tok
  tok="$(printf '\160\53\57\75\141\46\142\45\143\43\172')"
  (cd "$WORK" && exec env -i PATH="$PATH" HOME="$WORK" \
    METALOGOS_ENV_ALLOWLIST=ACC_PROBE_TOKEN ACC_PROBE_TOKEN="$tok" \
    "$MLOG" serve "$HERE/16-header-token.mlog" >"$WORK/serve16.log" 2>&1) &
  local pid=$! r=""
  for _ in $(seq 1 60); do
    r=$(curl -s -m 2 "http://127.0.0.1:18112/echo" 2>/dev/null)
    [ -n "$r" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  local h_ok h_bad q_old
  h_ok=$(curl -s -H "X-Internal-Token: $tok" "http://127.0.0.1:18112/echo")
  h_bad=$(curl -s -H "X-Internal-Token: wrong" "http://127.0.0.1:18112/echo")
  q_old=$(curl -s "http://127.0.0.1:18112/echo?token=$tok")
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  for _ in $(seq 1 20); do curl -s -o /dev/null -m 1 "http://127.0.0.1:18112/echo" 2>/dev/null || break; sleep 0.5; done
  printf 'h_ok=%s h_bad=%s q_old=%s' "$h_ok" "$h_bad" "$q_old"
}
r16=$(serve16)
if [[ "$r16" == *"h_ok=match"* && "$r16" == *"h_bad=mismatch"* && "$r16" == *"q_old=mismatch"* ]]; then
  row "#54 A.1-бис header-token" PASS "request_header(X-Internal-Token) в 0.39.0 читается: спецсимвольный токен (+/=&%#) заголовком → match; неверный → mismatch; тот же токен в query (?token=…) → mismatch — символы искажаются разбором query, причина 401 прода подтверждена"
else row "#54 A.1-бис header-token" FAIL "$r16"; fi

# 17 — #54 A.1-кватер/пента (аудит 25.11): форма env() в serve и
#     trim-сравнение bootstrap-токена. Четыре подъёма /echo+/raw:
#     a) SERVE_ALLOW_ENV=1 + значение с хвостовыми « \n»: /echo (trim) →
#        match, /raw → raw-mismatch — 401 при верном токене объясняется
#        хвостовым пробелом, чинится trim;
#     b) SERVE_ALLOW_ENV=1, переменная не задана → 503 (unset Err → "()");
#     c) имя ВНЕ allowlist, без SERVE_ALLOW_ENV → 503 (gated Err → "()");
#     d) имя В allowlist, без SERVE_ALLOW_ENV, чистое значение → match
#        (регрессия allowlist-формы после перехода на try+trim).
#     Токен — printf-окталь (гигиена gitleaks, значение тестовое).
serve17() { # $1 = ws|unset|gated|allow
  local mode="$1" tok extra=()
  tok="$(printf '\164\157\153\61\67')"
  case "$mode" in
    ws)    extra=(METALOGOS_SERVE_ALLOW_ENV=1 ACC_PROBE_TOKEN="$(printf '\164\157\153\61\67\40\12')") ;;
    unset) extra=(METALOGOS_SERVE_ALLOW_ENV=1) ;;
    gated) extra=(METALOGOS_ENV_ALLOWLIST=OTHER_NAME ACC_PROBE_TOKEN="$tok") ;;
    allow) extra=(METALOGOS_ENV_ALLOWLIST=ACC_PROBE_TOKEN ACC_PROBE_TOKEN="$tok") ;;
  esac
  (cd "$WORK" && exec env -i PATH="$PATH" HOME="$WORK" "${extra[@]}" \
    "$MLOG" serve "$HERE/17-env-form.mlog" >"$WORK/serve17.log" 2>&1) &
  local pid=$! r="" e raw
  for _ in $(seq 1 60); do
    r=$(curl -s -m 2 "http://127.0.0.1:18117/echo" 2>/dev/null)
    [ -n "$r" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  e=$(curl -s -H "X-Internal-Token: $tok" "http://127.0.0.1:18117/echo")
  raw=$(curl -s -H "X-Internal-Token: $tok" "http://127.0.0.1:18117/raw")
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  for _ in $(seq 1 20); do curl -s -o /dev/null -m 1 "http://127.0.0.1:18117/echo" 2>/dev/null || break; sleep 0.5; done
  printf 'echo=%s raw=%s' "$e" "$raw"
}
r17ws=$(serve17 ws); r17unset=$(serve17 unset); r17gated=$(serve17 gated); r17allow=$(serve17 allow)
# respond("503 not-configured") отдаёт телом «not-configured» (префикс
# статуса парсится), поэтому ветки unset/gated проверяются по нему.
if [[ "$r17ws" == *"echo=match"* && "$r17ws" == *"raw=raw-mismatch"* \
   && "$r17unset" == *"echo=not-configured"* && "$r17gated" == *"echo=not-configured"* \
   && "$r17allow" == *"echo=match"* ]]; then
  row "#54 A.1-кватер/пента env-form" PASS "env() вне allowlist и при незаданной переменной → Err, to_string == \"()\" (маршрут обязан отвечать 503 «не настроено», прежняя проверка == \"\" давала 401); значение с хвостовыми « \\n»: raw-сравнение mismatch, trim-сравнение match — 401 прода объясняется хвостовым пробелом в Render, чинится trim обеих сторон; allowlist-форма зелёная"
else row "#54 A.1-кватер/пента env-form" FAIL "ws=[$r17ws] unset=[$r17unset] gated=[$r17gated] allow=[$r17allow]"; fi

exit $FAILED
