#!/usr/bin/env bash
# Полигон Редактора (наряд АСС-4.2, C.2+C.3): serve-приложение полигона +
# HTTP-сценарии политики Б (§17 п. 8, решение Б). Мок GitHub —
# tests/editorapi/mock_github.py (contents + Git Data API, порт 18478,
# ACC_GITHUB_API_BASE). Мок Telegram — на уровне шва bot.SecSend
# (kv acc_mock_send=1, таблица mock_sends; карточки владельцу при отказах).
#
# Сценарии:
#  1. happy: карточка цены 18.50→19.20 (prices.html) → "pr_url: …/acc-polygon/pull/42";
#     мок получил цепочку [contents, ref, base-commit, blob, tree, commit,
#     branch, pull] с repo=ShkodnikAI/acc-polygon в каждом пути, Bearer везде,
#     blob = base64 нового текста (19.20), pulls head acc-edit/prices-html-…;
#  2. журнал editor_pr = 1, карточек владельцу 0 (мелкая — сама);
#  3. дифф 22 строки (> 20: цена заменяется 21 строкой текста) → "card_large: дифф";
#  4. разметка в new (<b>) → "new содержит разметку";
#  5. old не найден → "old не найден";
#  6. old дважды ("12.00" в фикс-таблице) → "встречается 2 раз";
#  7. path assets/style.css → "файл вне белого списка" (мок не звался);
#  8. news.html (в белом списке) при 404 мока → "файл не существует";
#  9. журнал editor_card_large = 6, карточек владельцу 6.
#
# Запуск из корня репо: bash tests/polygon/editor/run.sh [путь к mlog]
# Ожидаемо: POLYGON editor 14/14
set -uo pipefail

ML="${1:-mlog}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
WORK="$(mktemp -d /tmp/acc_polygon_ed.XXXXXX)"
MOCKLOG="$WORK/mock.jsonl"
trap 'kill "$SERVE_PID" "$MOCK_PID" 2>/dev/null || true; rm -rf "$WORK"' EXIT
SERVE_PID=""; MOCK_PID=""

# дерево запуска: продовые модули + журнал
mkdir -p "$WORK/data/sites/journal"
cp -r "$ROOT/core" "$WORK/core"
cp -r "$ROOT/modules" "$WORK/modules"
cp "$ROOT/tests/polygon/editor/serve_app.mlog" "$WORK/"
cp "$ROOT/tests/polygon/editor/prologue.mlog" "$WORK/"
cp "$ROOT/tests/editorapi/mock_github.py" "$WORK/"

cd "$WORK"

# 1) prologue: мок-шов + схема журнала
"$ML" run prologue.mlog > prologue.out 2> prologue.err
if [ $? != 0 ]; then
  echo "POLYGON editor FAIL: prologue"
  grep -v REDACT prologue.err | tail -3
  exit 1
fi

# 2) мок GitHub
: > "$MOCKLOG"
MOCK_LOG="$MOCKLOG" python3 mock_github.py > mock.err 2>&1 &
MOCK_PID=$!
up=0
for _ in $(seq 1 40); do
  [ "$(curl -s "http://127.0.0.1:18478/health" || true)" != "" ] && up=1 && break
  sleep 0.25
done
if [ "$up" != "1" ]; then
  echo "POLYGON editor FAIL: мок GitHub не поднялся"
  tail -5 mock.err
  exit 1
fi

# 3) serve полигона (AUG-копия с мостом №325 — окно egress, как в
# tests/registryapi/run.sh; env читается модулями редактора)
{ printf '%s\n' "profile legacy { egress: permissive_with_audit }"; cat serve_app.mlog; } > serve_aug.mlog
METALOGOS_ENV_ALLOWLIST="ACC_OWNER_TG_ID,ACC_GITHUB_TOKEN,ACC_GITHUB_API_BASE" \
METALOGOS_HTTP_ALLOW_PRIVATE=1 \
ACC_OWNER_TG_ID="111222333" \
ACC_GITHUB_TOKEN="acc-ed-test-token-0123456789" \
ACC_GITHUB_API_BASE="http://127.0.0.1:18478" \
METALOGOS_SERVE_ALLOW_ENV=1 \
"$ML" serve serve_aug.mlog > serve.log 2>&1 &
SERVE_PID=$!

BASE="http://127.0.0.1:18458"
up=0
for _ in $(seq 1 40); do
  code="$(curl -s -o /dev/null -w "%{http_code}" "$BASE/test/mock-count" 2>/dev/null || true)"
  if [ "$code" = "200" ]; then up=1; break; fi
  sleep 0.25
done
if [ "$up" != "1" ]; then
  echo "POLYGON editor FAIL: serve не поднялся"
  grep -v REDACT serve.log | tail -5
  exit 1
fi

# засев мок-шва в serve-процессе (АСС-1.13, идемпотентно)
curl -s -o /dev/null -X POST "$BASE/test/seed"

ok=0
fail=0
mark() { if [ "$1" = "$2" ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $3 (got [$1], want [$2])"; fi }
contains() { echo "$1" | grep -q "$2"; if [ $? = 0 ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $3 (нет «$2» в [$1])"; fi }
mcalls() { wc -l < "$MOCKLOG" | tr -d ' '; }

card() { python3 - "$@" <<PYEOF
import json, sys
print(json.dumps(json.loads(sys.argv[1]), ensure_ascii=False))
PYEOF
}

HAPPY='{"slug":"polygon","path":"prices.html","old":"18.50","new":"19.20","reason":"цена цемента обновлена поставщиком","source":"снабженец: прайс Складной"}'

# ── сценарий 1: happy — мелкая правка → PR ──
r1="$(curl -s -X POST -H "Content-Type: application/json" -d "$HAPPY" "$BASE/test/apply")"
contains "$r1" "pr_url: https://github.com/ShkodnikAI/acc-polygon/pull/42" "1a: happy → pr_url полигона"
# цепочка мока: последние 8 вызовов, repo полигона, Bearer, blob, pulls
python3 - "$MOCKLOG" <<'PYCHK'
import json, sys, base64
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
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
assert keys[-8:] == expected, f"порядок (посл. 8): {keys}"
assert all("/repos/ShkodnikAI/acc-polygon/" in r["path"] for r in recs), "чужой repo в пути вызова"
assert all(r["auth"] == "yes" for r in recs), "вызов без Authorization Bearer"
blob = next(r for r in recs if "/git/blobs" in r["path"])
bbody = json.loads(blob["body"])
assert bbody["encoding"] == "base64", "encoding не base64"
assert base64.b64decode(bbody["content"]).decode("utf-8").find("19.20") >= 0, "нового текста нет в blob"
pull = next(r for r in recs if "/pulls" in r["path"])
pbody = json.loads(pull["body"])
assert pbody["base"] == "main", "PR base не main"
assert pbody["head"].startswith("acc-edit/prices-html-"), "PR head не acc-edit/: " + pbody["head"]
assert pbody["title"] == "editor: prices.html", "PR title: " + pbody["title"]
print("MOCK CHAIN OK")
PYCHK
chk_rc=$?
if [ $chk_rc = 0 ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: 1b: цепочка мока"; fi

# ── сценарий 2: журнал + нет карточки владельцу ──
mark "$(curl -s "$BASE/test/event-count?slug=journal&kind=editor_pr")" "1" "2a: журнал editor_pr = 1"
mark "$(curl -s "$BASE/test/mock-count")" "0" "2b: карточек владельцу 0"

# ── сценарий 3: дифф 22 > 20 (цена заменяется 21 строкой текста; строки
# без тегов — чтобы отказ случился именно на пороге диффа, а не на B.4) ──
CARD21="$(python3 - <<PYEOF
import json, sys
lines = ["строка перечня %d: стоимость по новому прейскуранту" % k for k in range(1, 22)]
print(json.dumps({"slug":"polygon","path":"prices.html","old":"18.50","new":"\n".join(lines),"reason":"проверка порога диффа","source":"тест"}, ensure_ascii=False))
PYEOF
)"
r3="$(curl -s -X POST -H "Content-Type: application/json" -d "$CARD21" "$BASE/test/apply")"
contains "$r3" "card_large: дифф" "3: дифф > 20 → card_large"

# ── сценарий 4: разметка в new ──
CARDTAG="$(card '{"slug":"polygon","path":"prices.html","old":"18.50","new":"<b>19.20</b>","reason":"выделить цену","source":"тест"}')"
r4="$(curl -s -X POST -H "Content-Type: application/json" -d "$CARDTAG" "$BASE/test/apply")"
contains "$r4" "card_large: new содержит разметку" "4: разметка в new → card_large"

# ── сценарий 5: old не найден ──
CARDNO="$(card '{"slug":"polygon","path":"prices.html","old":"99.99","new":"89.99","reason":"нет такой цены","source":"тест"}')"
r5="$(curl -s -X POST -H "Content-Type: application/json" -d "$CARDNO" "$BASE/test/apply")"
contains "$r5" "card_large: old не найден" "5: old не найден → card_large"

# ── сценарий 6: old дважды ("12.00" у Песка и Кирпича) ──
CARD2X="$(card '{"slug":"polygon","path":"prices.html","old":"12.00","new":"13.00","reason":"неоднозначная цена","source":"тест"}')"
r6="$(curl -s -X POST -H "Content-Type: application/json" -d "$CARD2X" "$BASE/test/apply")"
contains "$r6" "встречается 2 раз" "6: old дважды → card_large"

# ── сценарий 7: path вне белого списка (мок не звался) ──
n7_before="$(mcalls)"
CARDCSS="$(card '{"slug":"polygon","path":"assets/style.css","old":"red","new":"blue","reason":"цвет","source":"тест"}')"
r7="$(curl -s -X POST -H "Content-Type: application/json" -d "$CARDCSS" "$BASE/test/apply")"
contains "$r7" "card_large: файл вне белого списка" "7a: style.css → card_large"
n7_after="$(mcalls)"
mark "$n7_after" "$n7_before" "7b: мок не вызван (было $n7_before, стало $n7_after)"

# ── сценарий 8: файл не существует (news.html в белом списке, мок 404;
# contacts.html отпадает раньше — вне белого списка, это сценарий 7) ──
CARD404="$(card '{"slug":"polygon","path":"news.html","old":"А","new":"Б","reason":"новая страница?","source":"тест"}')"
r8="$(curl -s -X POST -H "Content-Type: application/json" -d "$CARD404" "$BASE/test/apply")"
contains "$r8" "card_large: файл не существует" "8: news.html при 404 → card_large (новая страница)"

# ── сценарий 9: журналы отказов + карточки владельцу ──
mark "$(curl -s "$BASE/test/event-count?slug=journal&kind=editor_card_large")" "6" "9a: журнал editor_card_large = 6"
mark "$(curl -s "$BASE/test/mock-count")" "6" "9b: карточек владельцу 6 (по одной на отказ)"
mark "$(curl -s "$BASE/test/event-count?slug=journal&kind=editor_pr")" "1" "9c: editor_pr не разросся (1)"

if [ "$fail" = 0 ]; then
  echo "POLYGON editor 14/14"
  exit 0
fi
echo "POLYGON editor FAIL (OK=$ok FAIL=$fail)"
grep -v REDACT serve.log | grep -E "error|Error" | head -5 || true
tail -5 mock.err
exit 1
