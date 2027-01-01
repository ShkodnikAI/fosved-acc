#!/usr/bin/env bash
# Полигон отката Редактора (наряд АСС-4.4, C.2): serve-приложение полигона
# + HTTP-сценарии жизненного цикла «мерж → проверка страницы → сбой →
# откат → мерж revert-PR → контроль». Моки: GitHub — tests/editorrollbackapi/
# mock_github.py (порт 18598, STATEFUL: /mock/mode green|pending|failure,
# /mock/open — посадка PR; успешный merge убирает PR из открытых), сайт
# полигона — mock_site.py (порт 18608: /mock/site ok|broken). Паспорт
# полигона — тестовый, url сайт-мока (serve/env в run.sh).
#
# Жизненный цикл (замыкание конвейера):
#   1. merge-tick (PR42 green) → merged=1, журнал editor_merge = 1 (4.3);
#   2. rollback-tick (сайт ok) → checked=1, pagecheck=1, сайт GET ×1,
#      GitHub — только pulls/42, git/* нет;
#   3. сайт broken; merge-tick (PR43 green) → merged=1, editor_merge = 2;
#   4-5. rollback-tick ×2 → wait×1 (деплой Pages асинхронен, ложный
#      откат исключён);
#   6. rollback-tick №3 → reverted=1 sent=1: цепочка GitHub
#      [pulls/43, commits/{head}, commits/{parent}, git/commits, git/refs,
#      pulls] с телами tree=дерево родителя, parents=[head_sha], ref
#      refs/heads/acc-edit/revert-…, PR "editor: revert prices.html" base
#      main; журнал editor_rollback = 1; карточка владельцу = 1;
#   7. сайт ok; revert-PR №49 посажен в открытые (/mock/open) →
#      merge-tick → merged=1 (фильтры 4.3 пропускают revert-PR),
#      editor_merge = 3;
#   8. rollback-tick → checked=1 (страница вернулась после отката),
#      git-вызовов нет (запрет отката отката);
#   9. посадка записи PR#45 (contacts.html вне паспорта) → skip=1, сайт
#      не звался.
#
# Запуск из корня временного дерева: bash tests/polygon/editor_rollback/run.sh [mlog]
# Ожидаемо: POLYGON editor-rollback 12/12
set -uo pipefail

ML="${1:-mlog}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
WORK="$(mktemp -d /tmp/acc_polygon_edr.XXXXXX)"
GHLOG="$WORK/mock.jsonl"
SITELOG="$WORK/site.jsonl"
trap 'kill "$SERVE_PID" "$MOCK_PID" "$SITEMOCK_PID" 2>/dev/null || true; rm -rf "$WORK"' EXIT
SERVE_PID=""; MOCK_PID=""; SITEMOCK_PID=""

# дерево запуска: продовые модули + журнал + паспорт полигона (сайт-мок)
mkdir -p "$WORK/data/sites/journal" "$WORK/data/sites/polygon"
cp -r "$ROOT/core" "$WORK/core"
cp -r "$ROOT/modules" "$WORK/modules"
cp "$ROOT/tests/polygon/editor_rollback/serve_app.mlog" "$WORK/"
cp "$ROOT/tests/polygon/editor_rollback/prologue.mlog" "$WORK/"
cp "$ROOT/tests/editorrollbackapi/mock_github.py" "$WORK/"
cp "$ROOT/tests/editorrollbackapi/mock_site.py" "$WORK/"
cat > "$WORK/data/sites/polygon/passport.json" <<'EOS'
{
  "slug": "polygon",
  "name": "Полигон АСС (тест)",
  "url": "http://127.0.0.1:18608",
  "timezone": "Europe/Minsk",
  "repo": {"github": "ShkodnikAI/acc-polygon", "branch": "main", "deploy": "github_pages", "health_url": "http://127.0.0.1:18608/health"},
  "checks": {"uptime_every_min": 15, "daily_at": "07:00", "pages": [
    {"path": "/prices.html", "expect_text": "Прайс-лист"}
  ]},
  "modules": ["duty", "editor"],
  "profile": "sandbox",
  "participation": "pr_auto_merge"
}
EOS

cd "$WORK"

# 1) prologue: схема журнала + мок Telegram (mock_sends)
"$ML" run prologue.mlog > prologue.out 2> prologue.err
if [ $? != 0 ]; then
  echo "POLYGON editor-rollback FAIL: prologue"
  grep -v REDACT prologue.err | tail -3
  exit 1
fi

# 2) моки: GitHub (green по умолчанию) + сайт полигона (ok)
: > "$GHLOG"
: > "$SITELOG"
MOCK_LOG="$GHLOG" python3 mock_github.py > mock.err 2>&1 &
MOCK_PID=$!
MOCK_LOG="$SITELOG" python3 mock_site.py > site.err 2>&1 &
SITEMOCK_PID=$!
up=0
for _ in $(seq 1 40); do
  [ "$(curl -s "http://127.0.0.1:18598/health" || true)" != "" ] && up=1 && break
  sleep 0.25
done
if [ "$up" != "1" ]; then
  echo "POLYGON editor-rollback FAIL: мок GitHub не поднялся"
  tail -5 mock.err
  exit 1
fi
up=0
for _ in $(seq 1 40); do
  [ "$(curl -s "http://127.0.0.1:18608/health" || true)" != "" ] && up=1 && break
  sleep 0.25
done
if [ "$up" != "1" ]; then
  echo "POLYGON editor-rollback FAIL: мок сайта не поднялся"
  tail -5 site.err
  exit 1
fi

# 3) serve полигона (AUG-копия с мостом №325 — окно egress; env читают
# модули мержа/отката: токен, база GitHub, владелец карточек)
{ printf '%s\n' "profile legacy { egress: permissive_with_audit }"; cat serve_app.mlog; } > serve_aug.mlog
METALOGOS_ENV_ALLOWLIST="ACC_GITHUB_TOKEN,ACC_GITHUB_API_BASE,ACC_OWNER_TG_ID" \
METALOGOS_HTTP_ALLOW_PRIVATE=1 \
ACC_GITHUB_TOKEN="acc-rollback-test-token-0123456789" \
ACC_GITHUB_API_BASE="http://127.0.0.1:18598" \
ACC_OWNER_TG_ID="424242" \
METALOGOS_SERVE_ALLOW_ENV=1 \
"$ML" serve serve_aug.mlog > serve.log 2>&1 &
SERVE_PID=$!

BASE="http://127.0.0.1:18588"
up=0
for _ in $(seq 1 40); do
  code="$(curl -s -o /dev/null -w "%{http_code}" "$BASE/test/mock-sends" 2>/dev/null || true)"
  if [ "$code" = "200" ]; then up=1; break; fi
  sleep 0.25
done
if [ "$up" != "1" ]; then
  echo "POLYGON editor-rollback FAIL: serve не поднялся"
  grep -v REDACT serve.log | tail -5
  exit 1
fi
# мок шва SecSend — в serve-процессе (АСС-1.13: засев prologue до serve
# не доживает — run-полоса не материализует memory { persist })
curl -s "$BASE/test/seed" > /dev/null

ok=0
fail=0
mark() { if [ "$1" = "$2" ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $3 (got [$1], want [$2])"; fi }
contains() { echo "$1" | grep -q "$2"; if [ $? = 0 ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $3 (нет «$2» в [$1])"; fi }
mcount() { curl -s "$BASE/test/event-count?slug=journal&kind=$1" | sed 's/^200 //'; }
cards() { curl -s "$BASE/test/mock-sends" | sed 's/^200 //'; }
scount() { wc -l < "$SITELOG" | tr -d ' '; }
ghcalls() { wc -l < "$GHLOG" | tr -d ' '; }
mtick() { curl -s -X POST "$BASE/test/merge-tick"; }
rtick() { curl -s -X POST "$BASE/test/rollback-tick"; }
ghmode() { curl -s -X POST -H "Content-Type: application/json" -d "{\"mode\":\"$1\"}" "http://127.0.0.1:18598/mock/mode" > /dev/null; }
sitemode() { curl -s -X POST -H "Content-Type: application/json" -d "{\"mode\":\"$1\"}" "http://127.0.0.1:18608/mock/site" > /dev/null; }

# ── сценарий 1: мерж PR42 (4.3) — зелёный CI → merge + журнал ──
curl -s -X POST -H "Content-Type: application/json" -d '{"nums":[42]}' "http://127.0.0.1:18598/mock/open-set" > /dev/null
r1="$(mtick)"
contains "$r1" "merge: merged=1 wait=0 err=0" "1a: merge-tick PR42 → merged=1"
mark "$(mcount editor_merge)" "1" "1b: журнал editor_merge = 1"

# ── сценарий 2: проверка страницы после деплоя — ok ──
n2="$(ghcalls)"
r2="$(rtick)"
contains "$r2" "rollback: checked=1 wait=0 reverted=0 skip=0 err=0 sent=0" "2a: rollback-tick → checked=1"
mark "$(mcount editor_pagecheck)" "1" "2b: журнал editor_pagecheck = 1"
python3 - "$GHLOG" "$SITELOG" <<PYCHK
import json, sys
gh = [json.loads(l) for l in open(sys.argv[1]) if l.strip()][${n2}:]
site = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
assert all(r["auth"] == "yes" for r in gh), "вызов без Authorization"
assert not any("/git/" in r["path"] or "/commits/" in r["path"] for r in gh), f"git-вызовы при ok: {[r['path'] for r in gh]}"
assert all("/pulls/42" in r["path"] for r in gh), f"лишние вызовы: {[r['path'] for r in gh]}"
gets = [r for r in site if r["method"] == "GET" and r["path"] == "/prices.html"]
assert len(gets) == 1, f"GET /prices.html ×{len(gets)}"
print("LIFE 2 OK: страница проверена, git-вызовов нет")
PYCHK
chk_rc=$?
if [ $chk_rc = 0 ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: 2c: happy-проверка без git"; fi

# ── сценарий 3: правка сломала страницу; мерж PR43 прошёл (CI зелёный) ──
sitemode broken
curl -s -X POST -H "Content-Type: application/json" -d '{"nums":[43]}' "http://127.0.0.1:18598/mock/open-set" > /dev/null
r3="$(mtick)"
contains "$r3" "merge: merged=1 wait=0 err=0" "3a: merge-tick PR43 → merged=1 (CI зелёный, страница сломается после деплоя)"
mark "$(mcount editor_merge)" "2" "3b: журнал editor_merge = 2"

# ── сценарии 4-5: деплой асинхронен — wait×2, ложного отката нет ──
r4="$(rtick)"
contains "$r4" "rollback: checked=0 wait=1 reverted=0" "4: попытка 1/3 → wait"
r5="$(rtick)"
contains "$r5" "rollback: checked=0 wait=1 reverted=0" "5: попытка 2/3 → wait (ложный откат исключён)"

# ── сценарий 6: третья неудача → автооткат (revert-PR) + карточка ──
n6="$(ghcalls)"
sitemode broken
r6="$(rtick)"
contains "$r6" "rollback: checked=0 wait=0 reverted=1 skip=0 err=0 sent=1" "6a: попытка 3/3 → reverted=1 sent=1"
mark "$(mcount editor_rollback)" "1" "6b: журнал editor_rollback = 1"
mark "$(cards)" "1" "6c: карточка владельцу = 1"
python3 - "$GHLOG" <<PYCHK
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
new = recs[$n6:]
keys = []
for r in new:
    p = r["path"]
    if "/pulls/43" in p: keys.append("pulls")
    elif "/commits/headsha43" in p: keys.append("commits-head")
    elif "/commits/p1sha43" in p: keys.append("commits-parent")
    elif p.endswith("/git/commits"): keys.append("git-commits")
    elif p.endswith("/git/refs"): keys.append("git-refs")
    elif p.endswith("/pulls"): keys.append("pulls-create")
    else: keys.append("other:" + p)
assert keys == ["pulls", "commits-head", "commits-parent", "git-commits", "git-refs", "pulls-create"], f"цепочка: {keys}"
cbody = json.loads(next(r for r in new if r["path"].endswith("/git/commits"))["body"])
assert cbody["tree"] == "p1tree4343434343", "revert tree != дерево родителя"
assert cbody["parents"] == ["headsha4343434343"], "revert parents != [head_sha]"
rbody = json.loads(next(r for r in new if r["path"].endswith("/git/refs"))["body"])
assert rbody["ref"].startswith("refs/heads/acc-edit/revert-prices-html-"), rbody["ref"]
pbody = json.loads(next(r for r in new if r["path"].endswith("/pulls") and r["body"])["body"])
assert pbody["title"] == "editor: revert prices.html", pbody["title"]
assert pbody["base"] == "main" and pbody["head"].startswith("acc-edit/revert-"), pbody
assert all(r["auth"] == "yes" for r in new), "вызов без Authorization"
print("REVERT CHAIN OK")
PYCHK
chk_rc=$?
if [ $chk_rc = 0 ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: 6d: цепочка/тела отката"; fi

# ── сценарий 7: revert-PR в открытых → конвейер 4.3 мержит его ──
sitemode ok
curl -s -X POST -H "Content-Type: application/json" -d '{"nums":[49]}' "http://127.0.0.1:18598/mock/open-set" > /dev/null
curl -s -X POST -H "Content-Type: application/json" -d '{"number": 49, "title": "editor: revert prices.html", "state": "open", "head": {"ref": "acc-edit/revert-prices-html-1735700700", "sha": "revertsha4977777777"}}' "http://127.0.0.1:18598/mock/open" > /dev/null
r7="$(mtick)"
contains "$r7" "merge: merged=1 wait=0 err=0" "7a: merge-tick revert-PR №49 → merged=1 (фильтры 4.3 пропускают revert-PR)"
mark "$(mcount editor_merge)" "3" "7b: журнал editor_merge = 3"

# ── сценарий 8: контроль отката — страница вернулась, git-вызовов нет ──
seed_n="$(ghcalls)"
r8="$(rtick)"
contains "$r8" "rollback: checked=1 wait=0 reverted=0 skip=0 err=0 sent=0" "8a: rollback-tick revert-записи → checked=1"
python3 - "$GHLOG" <<PYCHK
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
new = recs[$seed_n:]
assert all("/pulls/49" in r["path"] for r in new), f"лишние вызовы: {[r['path'] for r in new]}"
assert not any("/git/" in r["path"] or "/commits/" in r["path"] for r in new), "git-вызовы при ok после отката"
print("NO-LOOP OK: отката отката нет")
PYCHK
chk_rc=$?
if [ $chk_rc = 0 ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: 8b: запрет отката отката"; fi

# ── сценарий 9: path вне паспорта → skip, сайт не звался ──
site_n="$(scount)"
curl -s "$BASE/test/merge-log?n=45&sha=contactsha455555555" > /dev/null
r9="$(rtick)"
contains "$r9" "rollback: checked=0 wait=0 reverted=0 skip=1 err=0 sent=0" "9a: contacts.html вне паспорта → skip=1"
site_n2="$(scount)"
mark "$site_n2" "$site_n" "9b: сайт-мок не звался при skip"

if [ "$fail" = 0 ]; then
  echo "POLYGON editor-rollback 12/12"
  exit 0
fi
echo "POLYGON editor-rollback FAIL (OK=$ok FAIL=$fail)"
grep -v REDACT serve.log | grep -E "error|Error" | head -5 || true
tail -5 mock.err site.err
exit 1
