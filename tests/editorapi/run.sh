#!/usr/bin/env bash
# Тесты механики Редактора через GitHub API (наряд АСС-4.2, C.1) против
# настоящего mlog serve tests/polygon/editor/serve_app.mlog с МОКОМ GitHub
# (tests/editorapi/mock_github.py, порт 18478; serve — 18458, только localhost):
#   1. happy: карточка 18.50→19.20 → "pr_url: …/acc-polygon/pull/42";
#   2. мок получил цепочку [contents, ref, base-commit, blob, tree, commit,
#      branch, pull] в порядке, repo=ShkodnikAI/acc-polygon в каждом пути,
#      Bearer везде, blob = base64 нового текста (19.20), pulls head
#      acc-edit/prices-html-…, base main, title "editor: prices.html";
#   3. path вне белого списка (assets/style.css) → "card_large", мок не вызван;
#   4. пустой ACC_GITHUB_TOKEN → понятная ошибка, мок не вызван;
#   5. в выводе теста нет значения токена (grep).
# Политика Б — сценарии полигона: tests/polygon/editor/run.sh (шаг CI).
# Запуск из корня репо: bash tests/editorapi/run.sh [путь к mlog]
# Ожидаемо: EDITORAPI OK 5/5
set -uo pipefail

ML="${1:-mlog}"
MOCKPORT=18478
PORT=18458
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LOG="$(mktemp /tmp/acc_edapi.XXXXXX.log)"
MOCKLOG="$(mktemp /tmp/acc_mock_ed.XXXXXX.jsonl)"
FAKELOG="$(mktemp /tmp/acc_edapi_mock.XXXXXX.log)"
AUG1="$(mktemp /tmp/acc_edapi_aug.XXXXXX.mlog)"
TOKEN="acc-edit-test-token-0123456789"

cd "$ROOT"
# чистое окружение (тестовая гигиена)
for f in data/acc.db data/memory.db; do
  if [ -e "$f" ]; then
    echo "EDITORAPI FAIL: $f уже существует — нужен чистый data/ (в CI чекаут свежий)"; exit 1
  fi
done
if [ -e data/registry ]; then
  echo "EDITORAPI FAIL: data/registry уже существует"; exit 1
fi
mkdir -p data/registry data/sites/journal
# фикстура реестра: api.github.com — источник полигона (ADR-0002);
# приватный хост мока открывается флагом METALOGOS_HTTP_ALLOW_PRIVATE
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
# prologue: таблица mock_sends (маршруты /test/mock-count читают её) —
# тот же файл, что у полигона; trap ниже чистит data/acc.db
"$ML" run tests/polygon/editor/prologue.mlog > /dev/null 2> prologue.err || { echo "EDITORAPI FAIL: prologue"; grep -v REDACT prologue.err | tail -3; exit 1; }
MOCK_LOG="$MOCKLOG" python3 tests/editorapi/mock_github.py > "$FAKELOG" 2>&1 &
MOCK=$!
# Мост №325/ADR-0161 (как tests/registryapi/run.sh): serve-копия несёт
# окно egress permissive_with_audit — цепочка sha→URL OpenPRRepo.
{ printf '%s\n' "profile legacy { egress: permissive_with_audit }"; cat tests/polygon/editor/serve_app.mlog; } > "$AUG1"

METALOGOS_ENV_ALLOWLIST="ACC_OWNER_TG_ID,ACC_GITHUB_TOKEN,ACC_GITHUB_API_BASE" \
METALOGOS_HTTP_ALLOW_PRIVATE=1 \
ACC_OWNER_TG_ID="111222333" \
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
[ "$up" = "1" ] || { echo "EDITORAPI FAIL: мок не поднялся"; tail -5 "$FAKELOG"; exit 1; }
up=0
for _ in $(seq 1 80); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/test/mock-count" || true)"
  [ "$code" = "200" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORAPI FAIL: сервер не поднялся"; tail -10 "$LOG"; exit 1; }

ok=0; fail=0
chk() { if [ "$1" = "0" ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $2"; fi }

calls() { wc -l < "$MOCKLOG" | tr -d ' '; }

apply() { curl -s -X POST -H "Content-Type: application/json" -d "$1" "http://127.0.0.1:$PORT/test/apply"; }

# ── тест 1: happy → pr_url полигона ──
r1="$(apply '{"slug":"polygon","path":"prices.html","old":"18.50","new":"19.20","reason":"цена цемента обновлена поставщиком","source":"снабженец: прайс Складной"}')"
echo "t1: $r1"
echo "$r1" | grep -q "pr_url: https://github.com/ShkodnikAI/acc-polygon/pull/42"
chk "$?" "1: pr_url полигона в ответе"

# ── тест 2: порядок/содержимое вызовов мока ──
python3 - "$MOCKLOG" <<'PY'
import json, sys, base64
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
paths = [r["path"] for r in recs]
keys = []
for r in recs:
    p = r["path"]
    if "/contents/" in p: keys.append("contents")
    elif "/git/ref/heads/main" in p: keys.append("ref")
    elif "/git/commits/" in p: keys.append("base-commit")
    elif "/git/blobs" in p: keys.append("blob")
    elif "/git/trees" in p: keys.append("tree")
    elif "/git/commits" in p: keys.append("commit")
    elif "/git/refs" in p: keys.append("branch")
    elif "/pulls" in p: keys.append("pull")
expected = ["contents", "ref", "base-commit", "blob", "tree", "commit", "branch", "pull"]
# №325-окно: мост egress греется — каноническая последовательность по
# ПОСЛЕДНИМ восьми вызовам (прецедент: tests/registryapi/run.sh)
assert keys[-8:] == expected, f"порядок вызовов (посл. 8): {keys}"
assert all("/repos/ShkodnikAI/acc-polygon/" in p for p in paths), "чужой repo в пути вызова"
assert all(r["auth"] == "yes" for r in recs), "нет Authorization Bearer в вызовах"
blob = next(r for r in recs if "/git/blobs" in r["path"])
bbody = json.loads(blob["body"])
content = base64.b64decode(bbody["content"]).decode("utf-8")
assert "19.20" in content and "18.50" not in content, "нового текста нет в blob"
assert bbody["encoding"] == "base64", "encoding не base64"
pull = next(r for r in recs if "/pulls" in r["path"])
pbody = json.loads(pull["body"])
assert pbody["base"] == "main", "PR base не main"
assert pbody["head"].startswith("acc-edit/prices-html-"), "PR head не acc-edit/"
assert pbody["title"] == "editor: prices.html", "PR title: " + pbody["title"]
print("MOCK SEQUENCE OK: " + " → ".join(keys))
PY
chk "$?" "2: порядок/содержимое вызовов мока"

# ── тест 3: path вне белого списка → card_large, мок не вызван ──
n_before="$(calls)"
r3="$(apply '{"slug":"polygon","path":"assets/style.css","old":"red","new":"blue","reason":"цвет","source":"тест"}')"
echo "t3: $r3"
echo "$r3" | grep -q "card_large: файл вне белого списка"
chk "$?" "3: style.css → card_large (вне белого списка)"
n3="$(calls)"; [ "$n3" = "$n_before" ]; chk "$?" "3: мок не вызван (было $n_before, стало $n3)"

# ── тест 4: пустой ACC_GITHUB_TOKEN → понятная ошибка, мок не вызван ──
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null || true
n4_before="$(calls)"
METALOGOS_ENV_ALLOWLIST="ACC_OWNER_TG_ID,ACC_GITHUB_API_BASE" \
METALOGOS_HTTP_ALLOW_PRIVATE=1 \
ACC_OWNER_TG_ID="111222333" \
ACC_GITHUB_API_BASE="http://127.0.0.1:$MOCKPORT" \
METALOGOS_SERVE_ALLOW_ENV=1 \
"$ML" serve "$AUG1" >> "$LOG" 2>&1 &
SRV=$!
up=0
for _ in $(seq 1 80); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/test/mock-count" || true)"
  [ "$code" = "200" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORAPI FAIL: второй сервер не поднялся"; exit 1; }
r4="$(apply '{"slug":"polygon","path":"prices.html","old":"18.50","new":"19.20","reason":"повтор","source":"тест"}')"
echo "no-token: $r4"
echo "$r4" | grep -q "ACC_GITHUB_TOKEN"
chk "$?" "4: понятная ошибка про ACC_GITHUB_TOKEN"
n4="$(calls)"; [ "$n4" = "$n4_before" ]; chk "$?" "4: мок не вызван (было $n4_before, стало $n4)"

# ── тест 5: в выводе теста нет значения токена ──
if grep -qF "$TOKEN" "$MOCKLOG" "$LOG" 2>/dev/null; then
  fail=$((fail+1)); echo "FAIL: 5: токен в логах"
else
  ok=$((ok+1))
fi

if [ "$fail" = 0 ]; then
  echo "EDITORAPI OK 5/5"
  exit 0
fi
echo "EDITORAPI FAIL (ok=$ok fail=$fail)"
tail -10 "$LOG"
exit 1
