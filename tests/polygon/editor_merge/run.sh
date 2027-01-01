#!/usr/bin/env bash
# Полигон мержа Редактора (наряд АСС-4.3, C.2): serve-приложение полигона
# + HTTP-сценарии авто-мержа. Мок GitHub — tests/editormergeapi/
# mock_github.py (pulls/check-runs/merge, порт 18498, STATEFUL:
# POST /mock/mode {"mode": green|pending|failure}; успешный merge убирает
# PR из списка открытых).
#
# Сценарии:
#  1. happy (green): тик → "merge: merged=1 wait=0 err=0"; цепочка мока
#     [pulls, check-runs, merge], merge body sha = head_sha PR 42,
#     merge_method "merge"; журнал editor_merge = 1;
#  2. повторный тик → merged=0 (PR 42 больше не открыт — убран моком),
#     журнал editor_merge не растёт (1);
#  3. pending CI → merged=0 wait=1, журнал 1;
#  4. failure CI → merged=0 wait=1, журнал 1;
#  5. чужой PR (Update README, patch-1) пропущен молча: ни check-runs на
#     его sha, ни merge /pulls/43.
#
# Запуск из корня репо: bash tests/polygon/editor_merge/run.sh [путь к mlog]
# Ожидаемо: POLYGON editor-merge 9/9
set -uo pipefail

ML="${1:-mlog}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
WORK="$(mktemp -d /tmp/acc_polygon_edm.XXXXXX)"
MOCKLOG="$WORK/mock.jsonl"
trap 'kill "$SERVE_PID" "$MOCK_PID" 2>/dev/null || true; rm -rf "$WORK"' EXIT
SERVE_PID=""; MOCK_PID=""

# дерево запуска: продовые модули + журнал
mkdir -p "$WORK/data/sites/journal"
cp -r "$ROOT/core" "$WORK/core"
cp -r "$ROOT/modules" "$WORK/modules"
cp "$ROOT/tests/polygon/editor_merge/serve_app.mlog" "$WORK/"
cp "$ROOT/tests/polygon/editor_merge/prologue.mlog" "$WORK/"
cp "$ROOT/tests/editormergeapi/mock_github.py" "$WORK/"

cd "$WORK"

# 1) prologue: схема журнала (editor_merge)
"$ML" run prologue.mlog > prologue.out 2> prologue.err
if [ $? != 0 ]; then
  echo "POLYGON editor-merge FAIL: prologue"
  grep -v REDACT prologue.err | tail -3
  exit 1
fi

# 2) мок GitHub (green по умолчанию)
: > "$MOCKLOG"
MOCK_LOG="$MOCKLOG" python3 mock_github.py > mock.err 2>&1 &
MOCK_PID=$!
up=0
for _ in $(seq 1 40); do
  [ "$(curl -s "http://127.0.0.1:18498/health" || true)" != "" ] && up=1 && break
  sleep 0.25
done
if [ "$up" != "1" ]; then
  echo "POLYGON editor-merge FAIL: мок GitHub не поднялся"
  tail -5 mock.err
  exit 1
fi

# 3) serve полигона (AUG-копия с мостом №325 — окно egress, как в
# tests/registryapi/run.sh; env читается модулем мержа)
{ printf '%s\n' "profile legacy { egress: permissive_with_audit }"; cat serve_app.mlog; } > serve_aug.mlog
METALOGOS_ENV_ALLOWLIST="ACC_GITHUB_TOKEN,ACC_GITHUB_API_BASE" \
METALOGOS_HTTP_ALLOW_PRIVATE=1 \
ACC_GITHUB_TOKEN="acc-merge-test-token-0123456789" \
ACC_GITHUB_API_BASE="http://127.0.0.1:18498" \
METALOGOS_SERVE_ALLOW_ENV=1 \
"$ML" serve serve_aug.mlog > serve.log 2>&1 &
SERVE_PID=$!

BASE="http://127.0.0.1:18488"
up=0
for _ in $(seq 1 40); do
  code="$(curl -s -o /dev/null -w "%{http_code}" "$BASE/test/event-count?slug=journal&kind=editor_merge" 2>/dev/null || true)"
  if [ "$code" = "200" ]; then up=1; break; fi
  sleep 0.25
done
if [ "$up" != "1" ]; then
  echo "POLYGON editor-merge FAIL: serve не поднялся"
  grep -v REDACT serve.log | tail -5
  exit 1
fi

ok=0
fail=0
mark() { if [ "$1" = "$2" ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $3 (got [$1], want [$2])"; fi }
contains() { echo "$1" | grep -q "$2"; if [ $? = 0 ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: $3 (нет «$2» в [$1])"; fi }
mcalls() { wc -l < "$MOCKLOG" | tr -d ' '; }
tick() { curl -s -X POST "$BASE/test/merge-tick"; }
jcount() { curl -s "$BASE/test/event-count?slug=journal&kind=editor_merge" | sed 's/^200 //'; }
mode() { curl -s -X POST -H "Content-Type: application/json" -d "{\"mode\":\"$1\"}" "http://127.0.0.1:18498/mock/mode" > /dev/null; }

# ── сценарий 1: happy — CI зелёный → merge + журнал ──
r1="$(tick)"
contains "$r1" "merge: merged=1 wait=0 err=0" "1a: happy → merged=1"
mark "$(jcount)" "1" "1b: журнал editor_merge = 1"
python3 - "$MOCKLOG" <<'PYCHK'
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
keys = []
for r in recs:
    p = r["path"]
    if "/pulls?" in p: keys.append("pulls")
    elif "/check-runs" in p: keys.append("check-runs")
    elif "/merge" in p: keys.append("merge")
assert keys == ["pulls", "check-runs", "merge"], f"порядок: {keys}"
assert all(r["auth"] == "yes" for r in recs), "вызов без Authorization Bearer"
merge = next(r for r in recs if r["path"].endswith("/merge"))
assert merge["path"] == "/repos/ShkodnikAI/acc-polygon/pulls/42/merge", merge["path"]
mbody = json.loads(merge["body"])
assert mbody["sha"] == "headsha4242424242", "sha-гард: " + str(mbody)
assert mbody["merge_method"] == "merge", "merge_method"
print("MERGE CHAIN OK")
PYCHK
chk_rc=$?
if [ $chk_rc = 0 ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: 1c: цепочка мока"; fi

# ── сценарий 2: повторный тик — PR больше не открыт → merged=0 ──
r2="$(tick)"
contains "$r2" "merge: merged=0 wait=0 err=0" "2a: повторный тик → merged=0"
mark "$(jcount)" "1" "2b: журнал editor_merge не растёт (1)"

# ── сценарий 3: pending CI → wait ──
mode pending
r3="$(tick)"
contains "$r3" "merge: merged=0 wait=1 err=0" "3: pending → wait, без merge"

# ── сценарий 4: failure CI → wait ──
mode failure
r4="$(tick)"
contains "$r4" "merge: merged=0 wait=1 err=0" "4: failure → wait, без merge"

# ── сценарий 5: чужой PR пропущен молча (мок не звался на него) ──
python3 - "$MOCKLOG" <<'PYCHK2'
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert not any("othersha00000001" in r["path"] for r in recs), "check-runs по чужому sha"
assert not any("/pulls/43/" in r["path"] for r in recs), "merge по чужому PR 43"
assert all("/repos/ShkodnikAI/acc-polygon/" in r["path"] for r in recs), "чужой repo в пути"
print("FOREIGN PR SKIPPED OK")
PYCHK2
chk_rc=$?
if [ $chk_rc = 0 ]; then ok=$((ok+1)); else fail=$((fail+1)); echo "FAIL: 5: чужой PR не пропущен"; fi
mark "$(jcount)" "1" "5b: журнал editor_merge = 1 (итог)"

if [ "$fail" = 0 ]; then
  echo "POLYGON editor-merge 9/9"
  exit 0
fi
echo "POLYGON editor-merge FAIL (OK=$ok FAIL=$fail)"
grep -v REDACT serve.log | grep -E "error|Error" | head -5 || true
tail -5 mock.err
exit 1
