#!/usr/bin/env bash
# Тесты механики автоотката Редактора (наряд АСС-4.4, C.1) против
# настоящего mlog serve tests/polygon/editor_rollback/serve_app.mlog с
# МОКОМ GitHub (tests/editorrollbackapi/mock_github.py, порт 18598) и
# МОКОМ сайта полигона (mock_site.py, порт 18608; serve — 18588, только
# localhost; паспорт полигона — тестовый, url сайт-мока):
#   1. bootstrap идемпотентен: двойной EdRollbackBootstrap → одна джоба
#      EdRollbackTick (created → exists), BOOTSTRAP OK idem=1 (run-режим
#      до старта serve; тик внутри fail-closed без токена — без запросов);
#   2. happy (site ok): запись editor_merge PR#42 → тик → checked=1;
#      журнал editor_pagecheck = 1 (ok); сайт GET /prices.html ровно 1;
#      GitHub — только GET /pulls/42 (без commits/git/*); карточек 0;
#      повторный тик → checked=0 (курсор, повторной обработки нет);
#   3. broken: PR#43 → тик 1–2 wait (деплой Pages асинхронен), тик 3 →
#      reverted=1 sent=1; цепочка GitHub [pulls/43, commits/{head},
#      commits/{parent}, git/commits, git/refs, pulls]: тела — tree =
#      дерево родителя (main до мержа), parents = [head_sha], ref
#      refs/heads/acc-edit/revert-…, PR title "editor: revert
#      prices.html", base main; журнал editor_rollback = 1; карточка = 1;
#   4. skip: PR#45 (contacts.html — вне checks.pages паспорта) → skip=1,
#      сайт-мок НЕ звался, журнал editor_pagecheck +1;
#   5. контроль отката: revert-запись PR#44 при site ok → checked=1
#      (страница вернулась), без commits/git/*;
#   6. сломалась даже после отката: revert-запись PR#46 при site broken →
#      wait×2 → failed (err=1 sent=1), НЕТ git/commits (запрет отката
#      отката); журнал editor_rollback = 2, карточек = 2;
#   7. пустой ACC_GITHUB_TOKEN → понятная ошибка, моки не вызваны;
#      значение токена не встречается в логах (grep).
# Запуск из корня репо: bash tests/editorrollbackapi/run.sh [путь к mlog]
# Ожидаемо: EDITORROLLBACK OK 7/7
set -uo pipefail

ML="${1:-mlog}"
GHPORT=18598
SITEPORT=18608
PORT=18588
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LOG="$(mktemp /tmp/acc_edr.XXXXXX.log)"
GHLOG="$(mktemp /tmp/acc_mock_edr.XXXXXX.jsonl)"
SITELOG="$(mktemp /tmp/acc_mock_site.XXXXXX.jsonl)"
FAKELOG="$(mktemp /tmp/acc_edr_mock.XXXXXX.log)"
FAKE2LOG="$(mktemp /tmp/acc_edr_site.XXXXXX.log)"
AUG1="$(mktemp /tmp/acc_edr_aug.XXXXXX.mlog)"
TOKEN="acc-rollback-test-token-0123456789"

cd "$ROOT"
# чистое окружение (тестовая гигиена, как tests/editormergeapi/run.sh)
for f in data/acc.db data/memory.db; do
  if [ -e "$f" ]; then
    echo "EDITORROLLBACK FAIL: $f уже существует — нужен чистый data/ (в CI чекаут свежий)"; exit 1
  fi
done
if [ -e data/registry ]; then
  echo "EDITORROLLBACK FAIL: data/registry уже существует"; exit 1
fi
mkdir -p data/registry data/sites/journal data/sites/polygon
# фикстура реестра: api.github.com — источник (ADR-0002); приватные хосты
# моков открываются флагом METALOGOS_HTTP_ALLOW_PRIVATE
cat > data/registry/sources.json <<'EOS'
[
{"domain":"data.iana.org","frequency":"weekly","id":"rdap-iana","kind":"registry","read_method":"http","status":"active","terms_checked":true},
{"domain":"whois.cctld.by","frequency":"weekly","id":"whois-cctld-by","kind":"registry","read_method":"whois","status":"active","terms_checked":true},
{"domain":"api.github.com","frequency":"on-demand","id":"github-api","kind":"registry","read_method":"http","status":"active","terms_checked":true}
]
EOS
# тестовый паспорт полигона: url — сайт-мок, checks.pages — как в проде
cat > data/sites/polygon/passport.json <<'EOS'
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

# ── тест 1: bootstrap идемпотентен (run-режим до serve; два процесса по
# data/acc.db не гоняем — как в 4.3) ──
"$ML" run tests/editorrollbackapi/bootstrap.mlog > bootstrap.out 2> bootstrap.err
ok=0; fail=0
chk() { if [ "$1" = "0" ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $2"; fi }
grep -q "BOOTSTRAP OK idem=1" bootstrap.out
chk "$?" "1: BOOTSTRAP OK idem=1 (created → exists, одна джоба EdRollbackTick)"

# схема журнала + мок Telegram (mock_sends) — до serve, как в 4.3
"$ML" run tests/polygon/editor_rollback/prologue.mlog > /dev/null 2> prologue.err || { echo "EDITORROLLBACK FAIL: prologue"; grep -v REDACT prologue.err | tail -3; exit 1; }

# Мост №325/ADR-0161 (как tests/editormergeapi/run.sh): serve-копия несёт
# окно egress permissive_with_audit — цепочка sha→URL в EdRollbackOnce.
{ printf '%s\n' "profile legacy { egress: permissive_with_audit }"; cat tests/polygon/editor_rollback/serve_app.mlog; } > "$AUG1"

: > "$GHLOG"
: > "$SITELOG"
MOCK_LOG="$GHLOG" python3 tests/editorrollbackapi/mock_github.py > "$FAKELOG" 2>&1 &
MOCK=$!
MOCK_LOG="$SITELOG" python3 tests/editorrollbackapi/mock_site.py > "$FAKE2LOG" 2>&1 &
SITEMOCK=$!
trap 'kill "$SRV" "$MOCK" "$SITEMOCK" 2>/dev/null || true; rm -rf data/registry data/sites/journal data/sites/polygon; rm -f "$AUG1" data/acc.db data/acc.db-wal data/acc.db-shm data/memory.db data/checkpoints.db' EXIT

up=0
for _ in $(seq 1 80); do
  [ "$(curl -s "http://127.0.0.1:$GHPORT/health" || true)" != "" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORROLLBACK FAIL: мок GitHub не поднялся"; tail -5 "$FAKELOG"; exit 1; }
up=0
for _ in $(seq 1 80); do
  [ "$(curl -s "http://127.0.0.1:$SITEPORT/health" || true)" != "" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORROLLBACK FAIL: мок сайта не поднялся"; tail -5 "$FAKE2LOG"; exit 1; }

METALOGOS_ENV_ALLOWLIST="ACC_GITHUB_TOKEN,ACC_GITHUB_API_BASE,ACC_OWNER_TG_ID" \
METALOGOS_HTTP_ALLOW_PRIVATE=1 \
ACC_GITHUB_TOKEN="$TOKEN" \
ACC_GITHUB_API_BASE="http://127.0.0.1:$GHPORT" \
ACC_OWNER_TG_ID="424242" \
METALOGOS_SERVE_ALLOW_ENV=1 \
"$ML" serve "$AUG1" > "$LOG" 2>&1 &
SRV=$!

up=0
for _ in $(seq 1 80); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/test/mock-sends" || true)"
  [ "$code" = "200" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORROLLBACK FAIL: сервер не поднялся"; tail -10 "$LOG"; exit 1; }
# мок шва SecSend — в serve-процессе (АСС-1.13: засев prologue до serve
# не доживает — run-полоса не материализует memory { persist })
curl -s "http://127.0.0.1:$PORT/test/seed" > /dev/null

tick() { curl -s -X POST "http://127.0.0.1:$PORT/test/rollback-tick"; }
pcount() { curl -s "http://127.0.0.1:$PORT/test/event-count?slug=journal&kind=editor_pagecheck" | sed 's/^200 //'; }
rcount() { curl -s "http://127.0.0.1:$PORT/test/event-count?slug=journal&kind=editor_rollback" | sed 's/^200 //'; }
mcount() { curl -s "http://127.0.0.1:$PORT/test/mock-sends" | sed 's/^200 //'; }
scount() { wc -l < "$SITELOG" | tr -d ' '; }
ghcalls() { wc -l < "$GHLOG" | tr -d ' '; }
sitelog() { curl -s -X POST -H "Content-Type: application/json" -d "{\"mode\":\"$1\"}" "http://127.0.0.1:$SITEPORT/mock/site" > /dev/null; }
seed() { curl -s "http://127.0.0.1:$PORT/test/merge-log?n=$1&sha=$2" > /dev/null; }

# ── тест 2: happy — страница ok → проверка без отката ──
seed 42 headsha4242424242
r1="$(tick)"
echo "t2: $r1"
echo "$r1" | grep -q "rollback: checked=1 wait=0 reverted=0 skip=0 err=0 sent=0"
chk "$?" "2a: happy → checked=1 (страница ok)"
[ "$(pcount)" = "1" ]; chk "$?" "2b: журнал editor_pagecheck = 1"
python3 - "$GHLOG" "$SITELOG" <<'PY'
import json, sys
gh = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
site = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
assert all(r["auth"] == "yes" for r in gh), "вызов без Authorization Bearer"
assert all(r["method"] == "GET" for r in gh), "POST при ok-вердикте"
assert all("/pulls/42" in r["path"] for r in gh), f"лишние вызовы GitHub: {[r['path'] for r in gh]}"
assert not any("/git/" in r["path"] or "/commits/" in r["path"] for r in gh), "git-вызовы при ok"
gets = [r for r in site if r["method"] == "GET" and r["path"] == "/prices.html"]
assert len(gets) == 1, f"GET /prices.html вызван {len(gets)} раз"
print("HAPPY OK: страница проверена по паспорту, GitHub — только pulls/42")
PY
chk "$?" "2c: сайт GET /prices.html ×1, GitHub только pulls/42 без git/*"
[ "$(mcount)" = "0" ]; chk "$?" "2d: карточек владельцу 0"
r1b="$(tick)"
echo "$r1b" | grep -q "rollback: checked=0 wait=0 reverted=0 skip=0 err=0 sent=0"
chk "$?" "2e: повторный тик → checked=0 (курсор, повторов нет)"
[ "$(pcount)" = "1" ]; chk "$?" "2f: журнал editor_pagecheck не растёт (1)"

# ── тест 3: broken — wait×2 → revert на 3-й попытке ──
sitelog broken
seed 43 headsha4343434343
n3="$(ghcalls)"
r2="$(tick)"
echo "t3.1: $r2"
echo "$r2" | grep -q "rollback: checked=0 wait=1 reverted=0 skip=0 err=0 sent=0"
chk "$?" "3a: попытка 1/3 → wait"
r3="$(tick)"
echo "$r3" | grep -q "rollback: checked=0 wait=1 reverted=0 skip=0 err=0 sent=0"
chk "$?" "3b: попытка 2/3 → wait (ложный откат исключён)"
sitelog broken
r4="$(tick)"
echo "t3.3: $r4"
echo "$r4" | grep -q "rollback: checked=0 wait=0 reverted=1 skip=0 err=0 sent=1"
chk "$?" "3c: попытка 3/3 → reverted=1 sent=1"
[ "$(rcount)" = "1" ]; chk "$?" "3d: журнал editor_rollback = 1"
[ "$(mcount)" = "1" ]; chk "$?" "3e: карточка владельцу = 1"
python3 - "$GHLOG" <<PY
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
new = recs[$n3:]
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
assert keys == ["pulls", "pulls", "pulls", "commits-head", "commits-parent", "git-commits", "git-refs", "pulls-create"], f"цепочка: {keys}"
# три GET pulls/43 — по одному на каждую попытку (тики 1–2 wait, тик 3 откат);
# хвост — sha-цепочка: commits/{head_sha}, затем commits/{parent}
assert keys[-5:] == ["commits-head", "commits-parent", "git-commits", "git-refs", "pulls-create"], f"хвост: {keys[-5:]}"
assert any("/commits/headsha4343434343" in r["path"] for r in new), "нет GET commits/{head_sha}"
assert any("/commits/p1sha4343434343" in r["path"] for r in new), "нет GET commits/{parent}"
cbody = json.loads(next(r for r in new if r["path"].endswith("/git/commits"))["body"])
assert cbody["tree"] == "p1tree4343434343", "revert tree != дерево родителя (main до мержа)"
assert cbody["parents"] == ["headsha4343434343"], "revert parents != [head_sha]"
rbody = json.loads(next(r for r in new if r["path"].endswith("/git/refs"))["body"])
assert rbody["ref"].startswith("refs/heads/acc-edit/revert-prices-html-"), rbody["ref"]
assert rbody["sha"] == "revertcommit5555555", "ветка не на revert-коммите"
pbody = json.loads(next(r for r in new if r["path"].endswith("/pulls") and r["body"])["body"])
assert pbody["title"] == "editor: revert prices.html", pbody["title"]
assert pbody["base"] == "main", "PR base не main"
assert pbody["head"].startswith("acc-edit/revert-"), pbody["head"]
assert all(r["auth"] == "yes" for r in new), "вызов без Authorization"
print("REVERT CHAIN OK: pulls → commits(head→parent→tree) → git/commits(tree=parent,parents=[head]) → git/refs → pulls(editor: revert)")
PY
chk "$?" "3f: цепочка и тела отката (sha/tree-гард, revert-PR проходит фильтр 4.3)"

# ── тест 4: skip — path вне checks.pages паспорта ──
site_n="$(scount)"
seed 45 contactsha455555555
r5="$(tick)"
echo "t4: $r5"
echo "$r5" | grep -q "rollback: checked=0 wait=0 reverted=0 skip=1 err=0 sent=0"
chk "$?" "4a: contacts.html вне паспорта → skip=1"
[ "$(pcount)" = "4" ]; chk "$?" "4b: журнал editor_pagecheck = 4 (ok+wait+wait+skip)"
curl -s -X POST -H "Content-Type: application/json" -d '{"mode":"ok"}' "http://127.0.0.1:$SITEPORT/mock/site" > /dev/null
site_n2="$(scount)"
[ "$site_n2" = "$site_n" ]; chk "$?" "4c: сайт-мок не звался при skip"

# ── тест 5: контроль отката — revert-запись при ok-странице ──
seed 44 revertsha4444444444
n5="$(ghcalls)"
r6="$(tick)"
echo "t5: $r6"
echo "$r6" | grep -q "rollback: checked=1 wait=0 reverted=0 skip=0 err=0 sent=0"
chk "$?" "5a: revert-запись, страница вернулась → checked=1"
python3 - "$GHLOG" <<PY
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
new = recs[$n5:]
assert all("/pulls/44" in r["path"] for r in new), f"лишние вызовы: {[r['path'] for r in new]}"
assert not any("/git/" in r["path"] or "/commits/" in r["path"] for r in new), "git-вызовы при ok после отката"
print("REVERT-CONTROL OK: отката отката нет")
PY
chk "$?" "5b: GitHub только pulls/44, git/* нет"

# ── тест 6: сломалась даже после отката → failed, без отката отката ──
sitelog broken
seed 46 revertsha4666666666
n6="$(ghcalls)"
r7="$(tick)"
echo "$r7" | grep -q "rollback: checked=0 wait=1 reverted=0 skip=0 err=0 sent=0"
chk "$?" "6a: revert-запись broken → wait (деплой отката)"
r8="$(tick)"
echo "$r8" | grep -q "rollback: checked=0 wait=1 reverted=0 skip=0 err=0 sent=0"
chk "$?" "6b: revert-запись broken → wait 2/3"
sitelog broken
r9="$(tick)"
echo "t6.3: $r9"
echo "$r9" | grep -q "rollback: checked=0 wait=0 reverted=0 skip=0 err=1 sent=1"
chk "$?" "6c: 3/3 → failed (err=1 sent=1), НЕТ отката отката"
python3 - "$GHLOG" <<PY
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
new = recs[$n6:]
assert not any("/git/" in r["path"] or r["path"].endswith("/pulls") and r["method"] == "POST" for r in new), "попытка отката отката!"
assert all("/pulls/46" in r["path"] for r in new), f"лишние вызовы: {[r['path'] for r in new]}"
print("NO-LOOP OK: failed без git-вызовов")
PY
chk "$?" "6d: гвард отката отката (только pulls/46)"
[ "$(rcount)" = "2" ]; chk "$?" "6e: журнал editor_rollback = 2 (revert+failed)"
[ "$(mcount)" = "2" ]; chk "$?" "6f: карточек владельцу = 2 (автооткат + ручной разбор)"

# ── тест 7: пустой ACC_GITHUB_TOKEN → понятная ошибка, моки не вызваны ──
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null || true
n7_gh="$(ghcalls)"; n7_site="$(scount)"
METALOGOS_ENV_ALLOWLIST="ACC_GITHUB_API_BASE,ACC_OWNER_TG_ID" \
METALOGOS_HTTP_ALLOW_PRIVATE=1 \
ACC_GITHUB_API_BASE="http://127.0.0.1:$GHPORT" \
ACC_OWNER_TG_ID="424242" \
METALOGOS_SERVE_ALLOW_ENV=1 \
"$ML" serve "$AUG1" >> "$LOG" 2>&1 &
SRV=$!
up=0
for _ in $(seq 1 80); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/test/mock-sends" || true)"
  [ "$code" = "200" ] && up=1 && break
  sleep 0.25
done
[ "$up" = "1" ] || { echo "EDITORROLLBACK FAIL: второй сервер не поднялся"; exit 1; }
r10="$(tick)"
echo "no-token: $r10"
echo "$r10" | grep -q "ACC_GITHUB_TOKEN"
chk "$?" "7a: понятная ошибка про ACC_GITHUB_TOKEN"
n7b_gh="$(ghcalls)"; n7b_site="$(scount)"
[ "$n7b_gh" = "$n7_gh" ]; chk "$?" "7b: мок GitHub не вызван ($n7_gh → $n7b_gh)"
[ "$n7b_site" = "$n7_site" ]; chk "$?" "7c: мок сайта не вызван"

# ── токен не в логах ──
if grep -qF "$TOKEN" "$GHLOG" "$SITELOG" "$LOG" bootstrap.out bootstrap.err 2>/dev/null; then
  fail=$((fail+1)); echo "FAIL: токен в логах"
else
  ok=$((ok+1))
fi

if [ "$fail" = 0 ]; then
  echo "EDITORROLLBACK OK 7/7"
  exit 0
fi
echo "EDITORROLLBACK FAIL (ok=$ok fail=$fail)"
tail -10 "$LOG"
exit 1
