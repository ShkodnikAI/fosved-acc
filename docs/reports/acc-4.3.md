# Отчёт АСС-4.3 — Редактор: авто-мерж мелких правок полигона

Наряд: fosved-acc#84 (волна 4 «Конвейер правок» #78, этап 3 ТЗ §16).
Ветка: `feat/acc-43-automerge`. Дата: 02.01.2027.

## A — модуль авто-мержа

`modules/editor/merge.mlog` (новый):

- `EdMergeOnce() -> String` (строки 102–176) — один проход: токен `ACC_GITHUB_TOKEN` fail-closed (пусто/Err → `error: …` БЕЗ запроса, рецепт OpenPRRepo) → `GET /repos/ShkodnikAI/acc-polygon/pulls?state=open&base=main&per_page=20` → фильтр конвейера 4.2 B.5 (title `editor:` **И** head.ref `acc-edit/`; чужие — молча, ноль запросов) → на каждый конвейерный `GET /commits/{head_sha}/check-runs?per_page=50` → зелёный (`runs > 0`, все `completed`, `conclusion ∈ success|skipped|neutral`) → `POST /pulls/{n}/merge` `{merge_method:"merge", commit_title, sha: head_sha}` (sha-гард гонки: head сменился → GitHub 409 → тихий wait) → `merged:true` → `Journal("journal","editor_merge","PR#N <head_sha>")`; возврат `merge: merged=N wait=M err=K` (счётчики, без ПДн).
- `EdChecksGreen(cr)` (75–100) — зелёность check-runs; разбор массива рецептом `core/passport.mlog CheckSources` (`json_get` → `type_of == "List"` → `each` + `dict_get`). `err` — только нечитаемый ответ check-runs; красные/незавершённые — `wait`.
- `EdMergeTick()` (177) — zero-arg таргет крона (прецедент `DutyTickAll`, #54 B.1).
- `EdBootstrap()` (183–210) — идемпотентно: `cron_list` перед `cron_add` (дубль prompt создаёт вторую джобу — прецедент deliver/schedule), нет `EdMergeTick` → `cron_add("*/5 * * * *", "EdMergeTick", "Europe/Minsk", "skip")`; затем один проход сразу (ТЗ §15).
- `EdJson(resp: Any<public>)` (54–68) — parse_json от http-ответа, рецепт GhField (№952: граница public, барьер Err через redact).

## B — прод-обвязка

- `app.mlog`: import (строка 27) + маршрут `/internal/editor/bootstrap` (201–221) — дословно по соседям: `ACC_INTERNAL_TOKEN` пусто/Err → 503, чужой токен → 401 (сравнение hash_only после trim), иначе `edmerge.EdBootstrap()`.
- `scripts/start.sh`: четвёртый bootstrap-вызов (строка 73, заголовок `X-Internal-Token`, `-o /dev/null`) + `editor=${e}` в диагностической строке (85). Комментарий D.1.4 обновлён («четыре маршрута»).

## C — тесты (прогоны на mlog v0.43.0, SHA256 = пин CI)

| Проверка | Мутация (негатив) | Гейт |
| --- | --- | --- |
| Фильтр title `editor:` (чужой PR в конвейерной ветке `acc-edit/manual-…` не мержится, ноль check-runs на его sha) | `starts_with(title, "")` — фильтр снят | мутация: `EDITORMERGE FAIL (ok=5 fail=7)` — красная до фикса; после фикса `EDITORMERGE OK 6/6` (тесты 1c: «check-runs по чужому sha», «merge по чужому PR 43»; полигоны 5) |
| sha-гард в merge-теле (sha = head SHA) | поле `sha` убрано из merge-тела | мутация: `FAIL: 1c` (assert `sha == headsha…`) — красная; после фикса зелёная |
| Зелёный CI → merge (`merged:true`), журнал `editor_merge` | мок pending → wait без merge; мок failure → wait без merge; журнал не растёт | EDITORMERGE 2a/2c, 3a/3b; полигон 3, 4 |
| Повторный тик по смерженному PR — `merged=0` | — | полигон 2a/2b (мок убирает PR из открытых) |
| Fail-closed без токена, мок не вызван | — | EDITORMERGE 4a/4b |
| Bootstrap идемпотентен (двойной вызов → одна джоба `EdMergeTick`, created → exists) | — | EDITORMERGE 5 (`BOOTSTRAP OK idem=1`) |
| Токен не в логах (grep по mock/serve/bootstrap логам) | — | EDITORMERGE 6 |

Команды и статусы:

| Команда | Статус |
| --- | --- |
| `bash tests/polygon/editor_merge/run.sh mlog` | `POLYGON editor-merge 9/9` — зелёный |
| `bash tests/editormergeapi/run.sh mlog` | `EDITORMERGE OK 6/6` — зелёный |
| Регрессия: `tests/editorapi`, `tests/registryapi`, `tests/intakeapi`, `tests/polygon/editor` | `EDITORAPI OK 5/5`, `REGISTRYAPI OK 5/5`, `INTAKEAPI OK 6/6`, `POLYGON editor 14/14` — без правок |
| `mlog check` + `mlog audit` (merge/bootstrap/serve_app/prologue/app.mlog) | OK; audit без [ERROR]/[WARN] (кроме штатных WARN тестовых serve — класс существующих) |
| Гарды CI: `check_store_access.sh`, `check_exec.sh`, `check_http.sh` | OK |

Инфраструктура: `tests/editormergeapi/mock_github.py` — stateful мок (POST `/mock/mode` green|pending|failure; смена режима восстанавливает список открытых PR; успешный merge убирает PR; PR 43 — чужой title в конвейерной ветке `acc-edit/manual-…` — изоляция title-фильтра); `tests/editormergeapi/bootstrap.mlog` — юнит идемпотентности в run-режиме; `tests/polygon/editor_merge/{prologue,serve_app,run.sh}` — serve-полигон (порт 18488, мок 18498, AUG-мост №325, capability `http_post`).

## Решения исполнителя (режим «без вопросов»)

1. Период тика `*/5` (не `*/1` как доставка Секретаря): CI полигона ~1–2 мин, мерж не срочный, лимиты GitHub API бережём.
2. merge_method `merge` (не squash): PR конвейера — один коммит по построению (4.2, ветка сразу на новом коммите); откату 4.4 достаточно revert merge-коммита.
3. `head_sha` в merge-теле и журнале — без моста `redact(…,"all")`: 40-символьный hex попадает в энтропийную сеть redact (факт 29.11 — hmac64hex масируется как credential, находка Uw-18) → замаскированный sha сломал бы и merge, и будущий откат 4.4; sha из http-ответа — public/untrusted, не секрет. `commit_title` — `redact(title,"all")` + литерал.
4. `err` в своде — только нечитаемый ответ check-runs; красный/незавершённый CI и 409 гонки — `wait` (тик повторит); судьба вечно-красного PR — зона 4.4/владельца, здесь не решается.
5. Чужой PR пропускается молча (ни wait, ни err, ни журнала): счётчики swода описывают только конвейер.
6. Фикстура чужого PR изменена в ходе мутации (а): исходный `patch-1` отсекался head-ref-гардом и мутация не краснела — PR 43 теперь «чужой title в конвейерной ветке», что изолирует именно title-фильтр (наряд C.3(а)).
7. Bootstrap-юнит в run-режиме до старта serve (не concurrently): два процесса по data/acc.db — не гоняем; cron-джоба в тестовой БД на serve-тесты не влияет (*/5 не успевает).
8. PR 4.2 (тело) обещает «авто-мерж после зелёного CI полигона» — исполнено буквально: единственный источник решения — check-runs head-коммита.

## Не сделано / допущения

- **Инцидент CI (исправлен в этой же ветке):** первый PR-прогон — Store зелёный (обе новых гейта прошли), но «Docker build + /health» упал на «Проверке D.2.1»: grep ждал строку `bootstrap: duty=200 deadlines=200 secretary=200 token_len=…` без нового `editor=200` (следствие B.2 — четвёртый вызов в диагностической строке). Все 4 шаблона Docker-шага (ожидание циклом + grep в прогоне 1 и 2) обновлены на `secretary=200 editor=200 token_len=…` — единственная правка существующего шага, обязательная по B.2; сами проверки не ослаблялись. Строки `[cron] dispatch 'DeliverTickAll' error` / `[try] caught error: env("ACC_GITHUB_TOKEN")` в логе Docker — штатный перехваченный шум (ENV без токена владельца/GitHub в Docker-джобе; fail-closed отрабатывает, джоба на них не гейтит — на main до 4.3 шум DeliverTickAll присутствовал при зелёной джобе).
- Локальный смоук Docker-сценария в песочнице: на чистом main `/internal/duty/bootstrap` и `/internal/secretary/bootstrap` дают 500 (SINK_CLEARANCE на отчёте при фейле проверки сайта в /tmp-окружении) — артефакт локального смоука, не ветки (A/B на origin/main); в CI-Docker эти маршруты 200 (джоба main зелёная). Смоук подтвердил главное: `editor=200`, ответ `{"report":"editor-merge bootstrap: action=created|exists\n…"}`, fail-closed без токена — «error: не настроен ACC_GITHUB_TOKEN» без запроса.
- Прод-уровень «10 мелких правок прошли сами» (критерий волны) — проверяется на живом полигоне после деплоя, не в юните; механика покрыта моками.
- Отсутствие `base=main`-фильтра на клиенте: фильтр в query GitHub — PR с другой base не вернутся; дополнительная клиентская проверка не дублировалась (наряд определяет фильтр title+head).
- Steps CI (блок D наряда) — в PR-ветке `.github/workflows/ci.yml` (право Workflows — PAT владельца, как в АСС-4.2); до мержа новые шаги в CI не гонялись, локальные прогоны зафиксированы выше.
