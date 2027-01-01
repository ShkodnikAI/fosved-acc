#!/usr/bin/env bash
# Тесты механики авто-мержа Редактора (наряд АСС-4.3, C.1) против
# настоящего mlog serve tests/polygon/editor_merge/serve_app.mlog с МОКОМ
# GitHub (tests/editormergeapi/mock_github.py, порт 18498; serve — 18488,
# только localhost):
#   1. happy (mode green): тик → "merge: merged=1 wait=0 err=0"; мок
#      получил [pulls, check-runs(headsha42…), merge /pulls/42/merge],
#      merge body sha = head_sha PR и merge_method "merge"; на чужой PR
#      (Update README, patch-1) — НОЛЬ вызовов check-runs и merge;
#      журнал editor_merge = 1;
#   2. mode pending: тик → merged=0 wait=1 err=0, merge-вызовов больше нет;
#   3. mode failure: тик → merged=0 wait=1 err=0, журнал editor_merge
#      не растёт (1);
#   4. пустой ACC_GITHUB_TOKEN → понятная ошибка, мок не вызван;
#   5. bootstrap идемпотентен: двойной EdBootstrap → одна джоба
#      EdMergeTick (created → exists), BOOTSTRAP OK idem=1;
#   6. в выводе теста нет значения токена (grep).
# Запуск из корня репо: bash tests/editormergeapi/run.sh [путь к mlog]
# Ожидаемо: EDITORMERGE OK 6/6
set -uo pipefail

ML="${1:-mlog}"
MOCKPORT=18498
PORT=18488
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LOG="$(mktemp /tmp/acc_edm.XXXXXX.log)"
MOCKLOG="$(mktemp /tmp/acc_mock_edm.XXXXXX.jsonl)"
FAKELOG="$(mktemp /tmp/acc_edm_mock.XXXXXX.log)"
AUG1="$(mktemp /tmp/acc_edm_aug.XXXXXX.mlog)"
TOKEN="acc-merge-test-token-0123456789"

cd "$ROOT"
# чистое окружение (тестовая гигиена, как tests/editorapi/run.sh)
for f in data/acc.db data/memory.db; do
  if [ -e "$f" ]; then
    echo "EDITORMERGE FAIL: $f уже существует — нужен чистый data/ (в CI чекаут свежий)"; exit 1
  fi
done
if [ -e data/registry ]; then
  echo "EDITORMERGE FAIL: data/registry уже существует"; exit 1
fi
mkdir -p data/registry data/sites/journal
# фикстура реестра: api.github.com — источник (ADR-0002); приватный хост
# мока открывается флагом METALOGOS_HTTP_ALLOW_PRIVATE
cat > data/registry/sources.json <<'EOS'
[
{"domain":"data.iana.org","frequency":"weekly","id":"rdap-iana","kind":"registry","read_method":"http","status":"active","terms_checked":true},
{"domain":"whois.cctld.by","frequency":"weekly","id":"whois-cctld-by","kind":"registry","read_method":"whois","status":"active","terms_checked":true},
{"domain":"api.github.com","frequency":"on-demand","id":"github-api","kind":"registry","read_method":"http","status":"active","terms_checked":true}
]
EOS
cat > data/registry/models.json <<'EOS'
[]
EOS

: > "$MOCKLOG"
MOCK_LOG="$MOCKLOG" python3 tests/editormergeapi/mock_github.py > "$FAKELOG" 2>&1 &
MOCK=$!
up=0
for _ in $(seq 1 80); do
  [ "$(curl -s "http://127.0.0.1:$MOCKPORT/health" || true)" != "" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORMERGE FAIL: мок не поднялся"; tail -5 "$FAKELOG"; exit 1; }

# тест 5 (bootstrap идемпотентен) — ДО старта serve, чтобы не гонять два
# процесса по data/acc.db; режим pending — тик внутри EdBootstrap ничего
# не мержит (после него green вернётся для теста 1)
curl -s -X POST -H "Content-Type: application/json" -d '{"mode":"pending"}' "http://127.0.0.1:$MOCKPORT/mock/mode" > /dev/null
"$ML" run tests/editormergeapi/bootstrap.mlog > bootstrap.out 2> bootstrap.err
grep -q "BOOTSTRAP OK idem=1" bootstrap.out
ok=0; fail=0
chk() { if [ "$1" = "0" ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $2"; fi }
chk "$?" "5: BOOTSTRAP OK idem=1 (created → exists, одна джоба)"
curl -s -X POST -H "Content-Type: application/json" -d '{"mode":"green"}' "http://127.0.0.1:$MOCKPORT/mock/mode" > /dev/null

# схема журнала (site.events для editor_merge) — до serve, как в editorapi
"$ML" run tests/polygon/editor_merge/prologue.mlog > /dev/null 2> prologue.err || { echo "EDITORMERGE FAIL: prologue"; grep -v REDACT prologue.err | tail -3; exit 1; }

# Мост №325/ADR-0161 (как tests/editorapi/run.sh): serve-копия несёт окно
# egress permissive_with_audit — цепочка sha→URL в EdMergeOnce.
{ printf '%s\n' "profile legacy { egress: permissive_with_audit }"; cat tests/polygon/editor_merge/serve_app.mlog; } > "$AUG1"

METALOGOS_ENV_ALLOWLIST="ACC_GITHUB_TOKEN,ACC_GITHUB_API_BASE" \
METALOGOS_HTTP_ALLOW_PRIVATE=1 \
ACC_GITHUB_TOKEN="$TOKEN" \
ACC_GITHUB_API_BASE="http://127.0.0.1:$MOCKPORT" \
METALOGOS_SERVE_ALLOW_ENV=1 \
"$ML" serve "$AUG1" > "$LOG" 2>&1 &
SRV=$!
trap 'kill "$SRV" "$MOCK" 2>/dev/null || true; rm -rf data/registry data/sites/journal; rm -f "$AUG1" data/acc.db data/acc.db-wal data/acc.db-shm data/memory.db data/checkpoints.db' EXIT

up=0
for _ in $(seq 1 80); do
  [ "$(curl -s "http://127.0.0.1:$MOCKPORT/health" || true)" != "" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORMERGE FAIL: мок не поднялся"; tail -5 "$FAKELOG"; exit 1; }
up=0
for _ in $(seq 1 80); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/test/event-count?slug=journal&kind=editor_merge" || true)"
  [ "$code" = "200" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORMERGE FAIL: сервер не поднялся"; tail -10 "$LOG"; exit 1; }

chk() { if [ "$1" = "0" ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $2"; fi }

tick() { curl -s -X POST "http://127.0.0.1:$PORT/test/merge-tick"; }
jcount() { curl -s "http://127.0.0.1:$PORT/test/event-count?slug=journal&kind=editor_merge" | sed 's/^200 //'; }
mcalls() { wc -l < "$MOCKLOG" | tr -d ' '; }
mode() { curl -s -X POST -H "Content-Type: application/json" -d "{\"mode\":\"$1\"}" "http://127.0.0.1:$MOCKPORT/mock/mode" > /dev/null; }

# ── тест 1: happy (green) → merge PR 42, чужой 43 пропущен молча ──
r1="$(tick)"
echo "t1: $r1"
echo "$r1" | grep -q "merge: merged=1 wait=0 err=0"
chk "$?" "1a: happy → merged=1 wait=0 err=0"
[ "$(jcount)" = "1" ]; chk "$?" "1b: журнал editor_merge = 1"
python3 - "$MOCKLOG" <<'PY'
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
keys = []
for r in recs:
    p = r["path"]
    if "/pulls?" in p: keys.append("pulls")
    elif "/check-runs" in p: keys.append("check-runs")
    elif "/merge" in p: keys.append("merge")
assert keys[-3:] == ["pulls", "check-runs", "merge"], f"порядок вызовов (хвост): {keys}"
assert sum(1 for k in keys if k == "merge") == 1, "merge-вызов не один (тик bootstrap смержил?)"
assert all("/repos/ShkodnikAI/acc-polygon/" in r["path"] for r in recs), "чужой repo в пути"
assert all(r["auth"] == "yes" for r in recs), "нет Authorization Bearer"
# чужой PR пропущен молча: ни check-runs на его sha, ни merge на 43
assert not any("othersha00000001" in r["path"] for r in recs), "check-runs по чужому sha"
assert not any("/pulls/43/" in r["path"] for r in recs), "merge по чужому PR 43"
merge = next(r for r in recs if r["path"].endswith("/merge"))
assert merge["path"] == "/repos/ShkodnikAI/acc-polygon/pulls/42/merge", merge["path"]
mbody = json.loads(merge["body"])
assert mbody["sha"] == "headsha4242424242", "merge body sha != head_sha"
assert mbody["merge_method"] == "merge", "merge_method не merge"
assert mbody["commit_title"].startswith("editor: prices.html"), "commit_title: " + mbody["commit_title"]
print("MERGE CHAIN OK: pulls → check-runs → merge(sha guard)")
PY
chk "$?" "1c: порядок/содержимое вызовов мока (sha-гард, чужие — мимо)"

# ── тест 2: pending CI → wait, без merge ──
n2="$(mcalls)"
mode pending
r2="$(tick)"
echo "t2: $r2"
echo "$r2" | grep -q "merge: merged=0 wait=1 err=0"
chk "$?" "2a: pending → merged=0 wait=1 err=0"
n2b="$(mcalls)"
python3 - "$MOCKLOG" <<PY
import json, sys
recs = [json.loads(l) for l in open("$MOCKLOG") if l.strip()]
new = recs[$n2:]
assert not any(r["path"].endswith("/merge") for r in new), "merge при pending CI"
assert any("/check-runs" in r["path"] for r in new), "check-runs не запрошен"
PY
chk "$?" "2b: check-runs есть, merge нет"
[ "$(jcount)" = "1" ]; chk "$?" "2c: журнал editor_merge не растёт (1)"

# ── тест 3: failure CI → wait, журнал не растёт ──
mode failure
r3="$(tick)"
echo "t3: $r3"
echo "$r3" | grep -q "merge: merged=0 wait=1 err=0"
chk "$?" "3a: failure → merged=0 wait=1 err=0"
[ "$(jcount)" = "1" ]; chk "$?" "3b: журнал editor_merge = 1"
mode green

# ── тест 4: пустой ACC_GITHUB_TOKEN → понятная ошибка, мок не вызван ──
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null || true
n4_before="$(mcalls)"
METALOGOS_ENV_ALLOWLIST="ACC_GITHUB_API_BASE" \
METALOGOS_HTTP_ALLOW_PRIVATE=1 \
ACC_GITHUB_API_BASE="http://127.0.0.1:$MOCKPORT" \
METALOGOS_SERVE_ALLOW_ENV=1 \
"$ML" serve "$AUG1" >> "$LOG" 2>&1 &
SRV=$!
up=0
for _ in $(seq 1 80); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/test/event-count?slug=journal&kind=editor_merge" || true)"
  [ "$code" = "200" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORMERGE FAIL: второй сервер не поднялся"; exit 1; }
r4="$(tick)"
echo "no-token: $r4"
echo "$r4" | grep -q "ACC_GITHUB_TOKEN"
chk "$?" "4a: понятная ошибка про ACC_GITHUB_TOKEN"
n4="$(mcalls)"; [ "$n4" = "$n4_before" ]; chk "$?" "4b: мок не вызван (было $n4_before, стало $n4)"

# ── тест 6: в выводе теста нет значения токена ──
if grep -qF "$TOKEN" "$MOCKLOG" "$LOG" bootstrap.out bootstrap.err 2>/dev/null; then
  fail=$((fail+1)); echo "FAIL: 6: токен в логах"
else
  ok=$((ok+1))
fi

if [ "$fail" = 0 ]; then
  echo "EDITORMERGE OK 6/6"
  exit 0
fi
echo "EDITORMERGE FAIL (ok=$ok fail=$fail)"
tail -10 "$LOG"
exit 1
