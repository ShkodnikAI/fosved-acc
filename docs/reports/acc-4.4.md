# Отчёт АСС-4.4 — Редактор: автооткат после деплоя (проверка страницы, revert, карточка владельцу)

Наряд: fosved-acc#86 (волна 4 «Конвейер правок» #78, этап 3 ТЗ, шаг 6 конвейера правок + страховка решения Б §17 п. 8).
Ветка: `feat/acc-44-rollback`. Дата: 03.01.2027.

## A — модуль автоотката

`modules/editor/rollback.mlog` (новый, 500 строк):

- `EdRollbackOnce() -> String` (400–471) — один проход: токен `ACC_GITHUB_TOKEN` fail-closed (пусто/Err → `error: …` БЕЗ запроса, рецепт OpenPRRepo) → паспорт полигона из зеркала `data/sites/polygon/passport.json` (рецепт `DutyReadPassport`; источник истины — `sites/polygon/passport.json`, CI/сид) → новые записи `editor_merge` сайта journal (`query id > kv-курсор ed_rb_cursor`, each — рецепт `SecSiteDetail`) → обработка по одной (`EdHandleMerge`) → свод `rollback: checked=N wait=M reverted=K skip=S err=E sent=F` (карточки уходят при reverted/failed → sent = reverted + err).
- `EdPageVerdict(base, path, expect_text) -> String` (95–118) — вердикт страницы ok|down|no_text|slow, дословно рецепт `DutyCheckPage` (копия с указанием источника; импорт duty/* запрещён — области кода волн не пересекаются). GET — только `http.SafeGet` (домен `shkodnikai.github.io` разрешён гардом `HttpAllowed` из паспорта полигона; тест — `METALOGOS_HTTP_ALLOW_PRIVATE` + сайт-мок).
- `EdHandleMerge(id_f, text, …) -> String` (227–398) — разбор `PR#<n> <sha>` → `GET /pulls/{n}` → title `editor: <path>` (`EdTitlePath`; revert-PR — `editor: revert <path>`, `EdIsRevert`) → expect по `checks.pages` паспорта (`EdPageOf`, матч `"/"+path` или `path`); вне паспорта → `editor_pagecheck skip` без GET страницы; вердикт ok → `editor_pagecheck ok`; не ok → попытки `kv ed_rb_att_<n>`: 1–2 → wait (деплой Pages асинхронен ~1–3 мин, тик */5), 3-я → решение: revert-запись → `failed(после отката)` + карточка «ручной разбор» (запрет отката отката), обычная → откат.
- Откат (334–398) — Git Data API целиком GET+POST (прецедент `OpenPRRepo`): `GET /commits/{head_sha}` → `parents[0]` (P1 — main до мержа, ветка PR «один коммит», 4.2) → `GET /commits/{P1}` → `tree.sha` → `POST /git/commits {message, tree, parents:[head_sha]}` → `POST /git/refs acc-edit/revert-<slug>-<ts>` → `POST /pulls {title: "editor: revert <path>", base: main}`. Сбой любого шага → `editor_rollback failed(<шаг>)` + карточка «откат не удался — ручной revert». Успех → `editor_rollback PR#n revert PR#R <url>` + карточка.
- `EdRollbackTick()` (473) — zero-arg таргет крона (прецедент `DutyTickAll`, #54 B.1).
- `EdRollbackBootstrap()` (478–500) — идемпотентно: `cron_list` перед `cron_add` (дубль prompt создаёт вторую джобу), нет `EdRollbackTick` → `cron_add("*/5 * * * *", "EdRollbackTick", "Europe/Minsk", "skip")`; затем один проход сразу (ТЗ §15).
- Хелперы: `EdJson` (74) — parse_json от http-ответа (рецепт GhField, №952); `EdKvFloat` (165) — kv-чтение в float через try-гвард `.ok`/`.value` (TryResult-Struct); `EdCursorMove` (183) — сдвиг курсора только вперёд; `EdCard` (203) — шов `bot.SecSend` (рецепт EdReject 4.2: owner пуст → «0», полигон — mock_sends); `EdLogPageCheck`/`EdLogRollback` — журналы journal (slug journal, как editor_merge 4.3).

Курсор и состояние — kv (персист data/memory.db): `ed_rb_cursor`, `ed_rb_att_<n>`, `ed_rb_done_<n>`. Завершённая запись (ok/skip/reverted/failed) никогда не обрабатывается повторно.

## B — прод-обвязка

- `app.mlog`: import (28) + маршрут `/internal/editor/bootstrap` (205–226) — после `edmerge.EdBootstrap()` вызывается `edroll.EdRollbackBootstrap()`, ответ — конкатенация двух блоков. Больше НИЧЕГО.
- `scripts/start.sh` — НЕ изменён: пятый bootstrap-вызов не заводится, обе регистрации Редактора идут в существующем маршруте `/internal/editor/bootstrap` (строка `bootstrap: … editor=200 …` и 4 шаблона Docker-джобы остаются прежними — урок АСС-4.3: инцидент grep-строки не повторяется). Docker-джоба CI: без правок.

## C — тесты (прогоны на mlog v0.43.0, SHA256 = пин CI 365d6d9d…)

| Проверка | Мутация (негатив) | Гейт |
| --- | --- | --- |
| Bootstrap идемпотентен (двойной вызов → одна джоба `EdRollbackTick`, created → exists) | — | EDITORROLLBACK 1 (`BOOTSTRAP OK idem=1`) |
| Страница ok → проверка без отката: `editor_pagecheck ok`, сайт GET ×1, GitHub только `pulls/{n}`, карточек 0, повторный тик — курсор (checked=0) | — | EDITORROLLBACK 2a–2f |
| Задержка деплоя: попытки 1–2 → wait, откат только на 3-й; цепочка GitHub [pulls, commits/{head}, commits/{parent}, git/commits, git/refs, pulls] с телами `tree = дерево родителя (main до мержа)`, `parents = [head_sha]`, ветка `acc-edit/revert-…`, PR `editor: revert <path>` base main; журнал `editor_rollback`; карточка | **(а)** порог попыток снят (`att < 1.0` — откат с 1-й неудачи) → `EDITORROLLBACK FAIL (ok=20 fail=8)` — блок 3 красный до фикса; **(б)** revert-коммит с чужим деревом (`tree: sha`) → `FAIL (ok=27 fail=1)` — красный ровно на assert 3f (tree/parents) | EDITORROLLBACK 3a–3f |
| path вне `checks.pages` → skip, сайт-мок не звался | — | EDITORROLLBACK 4a–4c |
| Контроль отката: revert-запись при ok-странице → checked=1, git/* нет | — | EDITORROLLBACK 5a–5b |
| Сломалась даже после отката → failed, без отката отката (только `pulls/{n}`, карточка «ручной разбор») | — | EDITORROLLBACK 6a–6f |
| Fail-closed без токена: понятная ошибка, моки не вызваны; токен не в логах | **(в)** карточка владельцу убрана → `FAIL (ok=26 fail=2)` — красные 3e/6f | EDITORROLLBACK 7a–7c + grep |
| Жизненный цикл на моках: merge 4.3 → проверка ok → сломанная правка смержена (CI зелёный) → wait×2 → revert-PR → revert-PR смержен конвейером 4.3 (`merged=1`, фильтры title+head пропускают revert) → контроль: страница вернулась (checked=1, git/* нет) → skip вне паспорта | — | POLYGON editor-rollback 12/12 |

Команды и статусы:

| Команда | Статус |
| --- | --- |
| `bash tests/editorrollbackapi/run.sh mlog` (C.1) | `EDITORROLLBACK OK 7/7` — зелёный |
| `bash tests/polygon/editor_rollback/run.sh mlog` (C.2) | `POLYGON editor-rollback 12/12` — зелёный |
| Регрессия без правок: `tests/editorapi`, `tests/editormergeapi`, `tests/polygon/editor`, `tests/polygon/editor_merge`, `tests/registryapi`, `tests/intakeapi`, `tests/polygon/secretary`, `tests/allowlist`, `tests/polygon/heartbeat` | `EDITORAPI OK 5/5`, `EDITORMERGE OK 6/6`, `POLYGON editor 14/14`, `POLYGON editor-merge 9/9`, `REGISTRYAPI OK 5/5`, `INTAKEAPI OK 6/6`, `POLYGON secretary 6/6`, `POLYGON allowlist 6/6`, `POLYGON heartbeat 3/3` |
| Гарды CI: `check_store_access.sh`, `check_http.sh`, `check_exec.sh`, `check_layout.sh` | OK |
| `mlog check` + `mlog audit` (все *.mlog, цикл как CI-джоба) + `mlog check app.mlog --root app.mlog` | OK; audit без [ERROR] (штатный WARN csrf app.mlog и WARN тестовых serve — задокументированный класс) |

Инфраструктура: `tests/editorrollbackapi/mock_github.py` — stateful мок (детерминированная цепочка коммитов head→parent→tree; `POST /mock/mode` green|pending|failure для merge-тика; `POST /mock/open-set` — ровно один PR за сценарий; `POST /mock/open` — посадка revert-PR; успешный merge убирает PR из открытых); `tests/editorrollbackapi/mock_site.py` — сайт полигона (`POST /mock/site` ok|broken: broken = страница жива, expect_text удалён); `tests/editorrollbackapi/bootstrap.mlog` — юнит идемпотентности в run-режиме (тик внутри fail-closed без токена — без запросов, рецепт 4.3); `tests/polygon/editor_rollback/{prologue,serve_app,run.sh}` — serve-полигон (порт 18588, моки 18598/18608, AUG-мост №325, capability `http_post`, паспорт полигона — тестовый с url сайт-мока).

## Решения исполнителя (режим «без вопросов»)

1. Revert-коммит — `parents:[head_sha]` + дерево родителя, а не классический revert поверх merge-коммита M: при чистом merge 4.3 `tree(M) == tree(head_sha)`, ours не отличим от базы three-way merge → merge берёт theirs → дерево P1 (main до мержа); экономит поиск M (GET списка коммитов + парсинг) и даёт детерминированную цепочку из двух GET. Если main ушёл вперёд — конфликт как у классического revert (ручной разбор, карточка).
2. Порог отката — 3 неудачных проверки (2 тика wait + откат на 3-м): классический деплой Pages из ветки ~1–3 мин, тик */5 → до ~15 мин ожидания. Ложный откат на первой неудаче запрещён и покрыт мутацией (а) красной до фикса.
3. revert-запись (`editor: revert <path>`) проверяется той же проверкой страницы после её мержа — это контроль качества отката (сценарий 8 полигона); при повторном сбое — карточка «ручной разбор» без отката отката (запрет зацикливания, гвард `EdIsRevert`).
4. path вне `checks.pages` — skip с журналом: ожидаемого текста нет, вердикт невозможен; запрос к странице не делается (тест 4c). Реальные сайты вне полигона — этап 7 (границы решения Д).
5. `sha`/`tree`-ша — БЕЗ моста `redact(…,"all")`: 40-символьный hex попадает в энтропийную сеть (Uw-18) и был бы замаскирован — API-вызовы сломались бы (решение merge.mlog 4.3, «sha не секрет»; именно эти ша нужны revert-цепочке). `title`/`path`/`url`/тексты карточек — только через мост.
6. Журнал wait-попыток (`editor_pagecheck PR#n wait no_text (1/3)`) — диагностическая ценность: по журналу видно, чем «деплой не доехал» отличается от сломанной страницы.
7. `EdCard` возвращает факт отправки («1»/«0»), свод `sent` считает вердикты reverted/failed (карточка предусмотрена на каждом) — факт доставки контролирует тест напрямую (`mock_sends`, 3e/6f).
8. Мок-шов SecSend — seed в serve-процессе (`/test/seed`, АСС-1.13: засев prologue до serve не доживает — run-полоса не материализует `memory { persist }`; прецедент полигона Секретаря).
9. try-результаты (`to_int`, `to_float`) — TryResult-Struct: ok-гвард + `.value` (рецепт GhField №952); сравнение Struct со String — рантайм TYPE_MISMATCH (поймано тестом 3, серверный лог №955), проверка нечитаемости — `type_of == "Struct"`.

## Не сделано / допущения

- Прод-критерий волны «1 искусственно сломанная откатилась» — прогон на живом полигоне (мерж реальной карточки 4.2 с поломкой после деплоя), не в юните; механика покрыта моками полностью (цепочка revert-тела, фильтры, карточка, журналы).
- Деплой Pages отслеживается ретраями (2 wait-тика), а не `GET /pages/builds` — API builds требует `Administration: read` (у токена АСС — Contents:write полигона, приёмка 4.3); таймер-гард достаточен, ложный откат исключён порогом попыток.
- Реестр `expect_text` пополняется паспортом (PR — как АСС-1.12); страницы вне списка не проверяются (skip) — расширение списка не требует кода.
- Steps CI (блок D наряда) — в PR-ветке `.github/workflows/ci.yml` (право Workflows — PAT владельца, как в 4.2/4.3); до мержа новые шаги в CI не гонялись, локальные прогоны зафиксированы выше.
- `merge.mlog`/`edit.mlog`/`github_pr.mlog`/duty — не изменены (границы наряда); проверка страницы — копия рецепта `DutyCheckPage` с указанием источника, импорт duty не заводился.
