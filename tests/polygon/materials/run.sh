#!/usr/bin/env bash
# Полигон списка материалов (наряд АСС-3.2, A.4): фикстура-выгрузка
# работ калькулятора вместо сети (запрет наряда), детерминированный
# черновик, валидатор реестра.
#
# Запуск из корня репо: bash tests/polygon/materials/run.sh [путь к mlog]
# Ожидаемо: POLYGON materials 6/6
set -uo pipefail

ML="${1:-mlog}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
WORK="$(mktemp -d /tmp/acc_polygon_materials.XXXXXX)"
ERRLOG="$(mktemp /tmp/acc_polygon_materials.XXXXXX.err)"
trap 'rm -rf "$WORK"' EXIT

# дерево запуска: прод-модули + фикстура выгрузки работ
mkdir -p "$WORK/registry"
cp -r "$ROOT/modules" "$WORK/modules"
cp -r "$HERE/fixtures" "$WORK/fixtures"
cp "$HERE/run.mlog" "$WORK/run.mlog"

cd "$WORK"
"$ML" run run.mlog 2>"$ERRLOG"
status=$?
grep -v REDACT "$ERRLOG" | grep "\[try\]\|error" | head -5 || true
exit $status
