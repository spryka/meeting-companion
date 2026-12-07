## Context

Сейчас сборка реплик (`turns`) в `PipelineRunner.assembleDocument` и `PipelineLogic.mergeTwoChannels` сначала сливает все распознанные слова дорожек `host` и `remote` в единый хронологический поток, а затем `TranscriptParagraphs.groupWordIndices` / `shouldBreak` начинает новую реплику при любой смене `speakerID` либо паузе `>= 1,5 с` без учёта конечной пунктуации.

На практике (включая 48,6-минутную встречу с `Авто` AEC):
- короткое перебивание или поддакивание («Угу», «Да») посреди чужой фразы режет её на 3–8 фрагментов по 1–2 слова с синтетическими `…` из `TranscriptTextPresentation`;
- редкие недоподавленные слова вне маски `Авто` AEC превращают диалог в «ёлочку» по одному слову;
- паузы на раздумье `1,5–4 с` внутри предложения разрывают текст на блоки с повтором имени и таймкода;
- `TranscriptIntervalIndex` уже предоставляет `activeTurnIDs(at:)`, но `TranscriptReviewWindowModel` ограничивал подсветку одной строкой через `readingFocusTurnID(at:)`.

## Goals / Non-Goals

**Goals:**
- Сделать реплики связными через utterance-first группировку по границам предложений без пословных «ёлочек» и без парных синтетических `…`.
- Разделить правила пауз внутри одного говорящего: законченная мысль (`gap >= 1,5 с`) начинает новый абзац, а незавершённая фраза склеивается до `5,0 с`, если за паузу не вступил другой говорящий (`turn-yield >= 1,5 с`).
- Сохранять в продолжениях (`< 15,0 с` того же говорящего) общий заголовок в экспорте/копировании и скрытый в покое визуальный таймкод в редакторе (включая безымянных `Speaker N`), не нарушая доступность и верстку.
- Подсвечивать одновременно все активные реплики при прослушивании с непрыгающим якорем `follow` и корректным отпусканием явной навигации.

**Non-Goals:**
- Без кросс-канальной текстовой/акустической дедупликации остаточного эха (`host` vs `remote`).
- Без фильтрации одиночных ASR-галлюцинаций по энергии/confidence.
- Без изменения схемы `result.json` (v1), `edits.json` (v2) или миграции опубликованных результатов.
- Без пословной караоке-подсветки.

## Decisions

### 1. Utterance-first группировка в `TranscriptParagraphs` и `PipelineLogic`
Вместо пословного разрезания до группировки применяю трёхшаговый алгоритм (Вариант А). На всех шагах конец уже накопленного фрагмента вычисляется через `currentMaxEnd = max(word.end)`, а не только по `end` последнего по `start` слова (защита от перекрывающихся слов одного говорящего), так что `gap = next.start - currentMaxEnd`.

#### Двойной `O(log N)` индекс для проверки `otherSpeakerSpoke`
Чтобы проверка «началось ли слово другого говорящего в `[lower, upper)`» работала за `O(log N)` независимо от длины встречи и числа слов с одним `speakerID`:
- Предварительно строятся отсортированные по возрастанию массив всех времён старта `allStarts: [Double]` и словарь по говорящему `startsBySpeaker: [SpeakerID: [Double]]` (каждый вектор отсортирован по возрастанию).
- Количество всех слов с `start` в `[lower, upper)` за два бинарных поиска `lowerBound`:
  `totalInGap = lowerBound(allStarts, upper) - lowerBound(allStarts, lower)` (где `lowerBound(arr, x)` — первый индекс с `arr[i] >= x`).
- Количество слов текущего говорящего с `start` в `[lower, upper)`:
  `ownInGap = lowerBound(ownStarts, upper) - lowerBound(ownStarts, lower)`.
- `otherSpeakerSpoke(excluding: speakerID, in: lower..<upper) = (lower < upper) && (totalInGap - ownInGap > 0)`.

#### Обязательные границы `turn-yield` и `externalBreaks` на обоих этапах (`mustStartTurn`)
Возможны две ловушки, когда Шаг 1 уже поставил разрыв, а Шаг 3 способен его «заклеить»:
1. Фраза `B` начинается в `8,0 с` и содержит слово в `10,5 с`, а `A` заканчивает `A₁` в `10,0 с` и продолжает `A₂` в `11,8 с` (`gap = 1,8 с < 5,0 с`). После сортировки `B, A₁, A₂` единицы `A₁` и `A₂` встают рядом.
2. Более длинное перекрывающееся слово раздувает `turnMaxEnd`: у `B` есть слово в `0 с` и второе слово в `5 с`; у `A` идут `A₀ [1; 8]` с точкой, `A₁ [2; 3]` без точки и `A₂ [6; 7]`. На Шаге 1 перед `A₂` в паузе `[3; 6)` сработает `turn-yield` (`B` в `5 с`). Но после сортировки `B, A₀, A₁, A₂` Шаг 3 склеит `A₀ + A₁` с `turnMaxEnd = 8`, и повторный расчёт `gap = 6 - 8 = -2` перед `A₂` потерял бы границу! То же верно для внешней метки `externalBreaks` ровно на `next.start`.

Поэтому на Шаге 1 перед разрывом независимо (без short-circuit после `endsSentence`) вычисляется признак принудительной границы абзаца:
- `hasExternalBreak(from turnStart: Double, to nextStart: Double) -> Bool`: `externalBreaks.contains { $0 > turnStart && $0 <= nextStart }` (значение равно `nextStart` разрывает перед этим словом/единицей).
- `hasTurnYield(speakerID: ..., currentMaxEnd: Double, nextStart: Double) -> Bool`: `let gap = nextStart - currentMaxEnd; return gap >= 1.5 && otherSpeakerSpoke(excluding: speakerID, in: currentMaxEnd..<nextStart)`.
- `let forcedTurnStart = hasTurnYield(speakerID, currentMaxEnd, next.start) || hasExternalBreak(from: unitFirstStart, to: next.start)`.

Если Шаг 1 разрывает единицу, новая единица получает `mustStartTurn = forcedTurnStart` (первая единица спикера имеет `mustStartTurn = false`). На Шаге 3 проверка `nextUnit.mustStartTurn` (вместе с `hasExternalBreak(from: turnStart, to: nextUnit.firstStart)` и `hasTurnYield(speakerID, turnMaxEnd, nextUnit.firstStart)`) безусловно открывает новый абзац независимо от `turnMaxEnd` уже склеенных ранних слов.

#### Шаг 1 — неделимые фразовые единицы внутри каждого `speakerID`
Слова каждого `speakerID` сортируются по `(start, originalOrder)`. Единица хранит `firstStart = words[0].start`, `currentMaxEnd = max(words.map(\.end))` и `mustStartTurn: Bool`. Перед очередным словом `next` независимо считается `forcedTurnStart = hasTurnYield(speakerID, currentMaxEnd, next.start) || hasExternalBreak(from: unitFirstStart, to: next.start)`. Разрыв происходит при `forcedTurnStart == true` либо при **любом** из остальных условий (и тогда новая единица открывается с `mustStartTurn = forcedTurnStart`):
1. `TranscriptParagraphs.endsSentence(prev.text)` (`.`, `!`, `?`, `…`, включая закрывающие кавычки/скобки);
2. `gap = next.start - currentMaxEnd >= 5.0` (`unpunctuatedPause = 5.0`);
3. предохранитель непунктированного монолога: при `projectedEnd = max(currentMaxEnd, next.end)` и `projectedDuration = projectedEnd - unitFirstStart`:
   - если `projectedDuration > 30.0` и (`gap >= 0.6` или `prev.text` оканчивается на `,`, `;`, `:`), разрываем;
   - жёсткий предел `projectedDuration > 40.0` (`unpunctuatedHardCap = 40.0`) разрывает перед словом `next`, оставляя единицу до `40,0 с` (одиночное слово длиннее `40 с` в пустой единице не делится и сохраняется целиком).

#### Шаг 2 — детерминированная сортировка фразовых единиц
Все единицы сортируются по ключу:
- `unit.firstStart` по возрастанию;
- источник `host` перед `remote` (когда `sourceBySpeaker` передан);
- исходный порядковый номер первого слова единицы в источнике.

#### Шаг 3 — склейка смежных единиц одного `speakerID` в абзацы (`turns`)
Идём по отсортированным единицам. Текущий незакрытый абзац (`turnStart`, `turnMaxEnd`, `lastWordText`) можно дополнить следующей **целой** единицей `nextUnit` того же `speakerID` только если **ни одно** условие разрыва не сработало:
- `nextUnit.mustStartTurn` → **безусловный запрет склейки** (открывает новый абзац независимо от `turnMaxEnd` предыдущих слов);
- `hasExternalBreak(from: turnStart, to: nextUnit.firstStart)` → запрет склейки;
- `hasTurnYield(speakerID, turnMaxEnd, nextUnit.firstStart)` → запрет склейки (защищает от склейки `A₁` + `A₂`, когда `B` начался раньше `8,0 с`, но говорил в `10,5 с`);
- `ended = endsSentence(lastWordText)`:
  - `gap = nextUnit.firstStart - turnMaxEnd`;
  - если `ended && gap >= 1.5` → запрет склейки;
  - если `!ended && gap >= 5.0` → запрет склейки;
- **пороги длительности (`15 с` на уже собранном, `30 с` после присоединения):**
  - `currentDuration = turnMaxEnd - turnStart`: если `ended && currentDuration >= 15.0` → запрет склейки (точка сработает на ближайшем конце предложения **после** достижения `15 с`, а не ретроактивно отсечёт короткое `[0; 2]` перед `[2; 16]`);
  - `mergedDuration = max(turnMaxEnd, nextUnit.maxEnd) - turnStart`: если `mergedDuration > 30.0` → запрет склейки, кроме единственной целой непунктированной единицы (которая сама на Шаге 1 могла дойти до `40 с` и не дробится на Шаге 3).

#### Контрольные численные примеры
| Кейс | Входные единицы / слова | Ожидаемые `turns` | Почему |
|---|---|---|---|
| Порог `15 с` на уже собранном | `A`: «Первая.» `[0; 2]`, «Вторая.» `[2; 16]`, «Третья.» `[16,1; 18]` | `[0; 16]`, `[16,1; 18]` | После `[0; 2]` `currentDuration = 2 < 15` (склейка разрешена); после `[2; 16]` `currentDuration = 16 >= 15 && ended` (разрыв перед `[16,1; 18]`) |
| Порог `30 с` по итогам склейки | `A`: «Первая.» `[0; 12]`, «Вторая.» `[12,1; 31]` | `[0; 12]`, `[12,1; 31]` | `currentDuration = 12 < 15`, но `mergedDuration = 31 > 30`, значит вторая единица уходит в новый абзац |
| Непунктированный монолог + длинное слово | Без `. ! ?`: `0..41` с шагом 1 с без `,`; отдельное слово `[0; 45]` | До `40 с` в одной единице (`[0; 40]`, `[40; 41]`); слово `[0; 45]` не режется | На Шаге 1 разрез при `projectedDuration > 40`; пустая единица всегда принимает первое слово |
| Перекрытие внутри одного голоса | `A`: `[0; 5]`, `[2; 3]`, `[6,6; 7]` (без точки) | Один абзац `[0; 7]` | `currentMaxEnd = max(5, 3) = 5`, `gap = 6,6 - 5,0 = 1,6 < 5,0` |
| Ранний старт чужого `B` перед паузой `A` | `B` `[8,0..11,0]` (слово в `10,5`); `A₁` `[9,0..10,0]`, `A₂` `[11,8..13,0]` | `B`, `A₁`, `A₂` (не склеены) | Шаг 1 делит `A₁`/`A₂` и ставит `mustStartTurn = true` на `A₂`; Шаг 3 сохраняет разрыв |
| Контрпример `turnMaxEnd` от раннего слова | `B`: слово в `0` и слово в `5`; `A`: `A₀ [1; 8].`, `A₁ [2; 3]`, `A₂ [6; 7]` | `B \| A₀+A₁ \| A₂` | Шаг 1 ставит перед `A₂` `mustStartTurn = true` (в `[3; 6)` есть слово B); Шаг 3 склеивает `A₀+A₁` (`turnMaxEnd = 8`), но не склеивает `A₂`, несмотря на `6 - 8 = -2` |
| `externalBreaks` на `next.start` | `A`: `[10,0..10,8]` + `[11,8..12,5]`, `externalBreaks = [11,8]` | `[10,0; 10,8]`, `[11,8; 12,5]` | Шаг 1 ставит `mustStartTurn = true` на `[11,8..12,5]`; Шаг 3 открывает новый абзац |

*Примечание по слоям:* единая логика группировки размещается в `TranscriptParagraphs` (в `MeetingCompanionCore`), а `PipelineRunner.assembleDocument` и `PipelineLogic` (`groupTurns` / `groupTurnIndices` / `mergeTwoChannels`) делегируют ему напрямую без копипаста констант.

### 2. Отказ от синтетических маркеров продолжения `…`
В `TranscriptTextPresentation` удаляется постобработка с добавлением парных `…` к разделённым фрагментам: `readingText` совпадает с `editableText` (текст правки из `edits.overrides` при наличии либо объединение слов реплики через пробел). Распознанные моделью или вручную сохранённые `…`/`...` остаются без изменений; публичный API `editableText` / `readingText` сохраняется.

### 3. Абзацная группировка заголовков в `TranscriptExportFormatter` vs `TranscriptPublisher.renderText`
- **`TranscriptExportFormatter.format(document:edits:)`** (экспорт, копирование и `RecordingSearch`): две подряд идущие реплики делят общий заголовок `[HH:MM:SS] Имя:`, если совпадают `turn.speakerID`, `hasSavedName`, итоговое отображаемое имя (trimmed), `assignment?.personID`, `assignment?.origin` и пауза `next.start - previous.end < 15.0` (`headerContinuationGap = 15.0`). Первая реплика серии печатается с заголовком, следующие абзацы — через `\n\n<текст>`.
- **`TranscriptPublisher.renderText`** (`raw/transcripts/<resultID>/transcript.txt` и `NAME.sources.transcript.txt`) сохраняет компактный построчный вид `[HH:MM:SS] Speaker N: <text>` (1 строка = 1 turn) без синтетических `…`.

### 4. Одновременная подсветка, отпускание `turnNavigation` и `TRP02` в `TranscriptReviewWindow`
- **Активные реплики и `follow`:**
  - `activeTurnIDs = index?.activeTurnIDs(at: playback.position) ?? []`.
  - `highlightedTurnIDs: Set<String>`: пока `turnNavigation != nil`, равна `[turnNavigation.turnID]`; иначе — `Set(activeTurnIDs)`.
  - `TranscriptFollowState.update(activeIDs:playing:)` держит якорь на `activeIDs.first` (первой активной в порядке отображения).
- **Отпускание `turnNavigation` без обратного прыжка скролла (`TranscriptReviewWindow.swift:2108-2114`):**
  Сейчас `.onChange(of: model.turnNavigation?.id)` при переходе `turnNavigation` в `nil` безусловно вызывает `proxy.scrollTo(model.follow.targetID, anchor: .center)`. Если пользователь явно кликнул или перешёл стрелкой на короткую перекрывающуюся реплику `B` внутри длинной `A`, а затем навигация отпускается, когда `B` уже в `activeTurnIDs`, то `follow.targetID` указывает на `A` (`activeTurnIDs.first`), и окно сразу дёргает скролл обратно к `A`.
  Фикс: отслеживать предыдущий `TurnNavigation` (`Equatable` на `TurnNavigation` + `.onChange(of: model.turnNavigation) { previous, current in ... }`):
  - если `let target = current?.turnID` → `proxy.scrollTo(target, anchor: .center)`;
  - иначе (`current == nil`), скроллить к `model.follow.targetID` **только если** `model.follow.isFollowing`, `previous?.turnID` не входит в `model.activeTurnIDs` (например, пользователь до этого отмотал/ушёл с неактивной реплики и освободил навигацию уже при ушедшем дальше playback). Пока `previous?.turnID` среди активных (`activeTurnIDs.contains(prevID)`), прокрутка остаётся на месте.
- **Серии продолжений (`TRP02`) и скрытый таймкод:**
  - `TranscriptReviewWindowModel.continuationTurnIDs(in:)` убирает ограничение `hasSavedName`: продолжением считается соседняя строка при `row.start - previous.end < 15.0` и совпадении `hasSavedName`, `name`, `personID`, `nameOrigin`, `speakerID`, `sourceID`.
  - В `transcriptTurn` у продолжения в покое скрывается визуальный `Text(timecode)` через `.opacity(showTimecode ? 1 : 0)` внутри `Button`, где `showTimecode = !continuesSpeaker || hoveredTurnID == row.id || focusedControl?.turnID == row.id || accessibilityControl?.turnID == row.id || model.highlightedTurnIDs.contains(row.id)`. Кнопка сохраняет фиксированный `frame`, `.disabled(!model.playbackEnabled)`, участие в focus loop клавиатуры (`Tab`/`Shift-Tab`) и доступность VoiceOver; `turnText(row, announceSpeaker: true)` сохраняет объявление `Speaker N` (или назначенного имени) для VoiceOver на строках-продолжениях.

## Risks / Trade-offs

- **[Risk] Конфликт delta-спеки `transcript-review / Synchronized local playback` с `add-auto-echo-cancellation`** → Зафиксирован обязательный порядок архивации **`add-auto-echo-cancellation` → `readable-utterance-turns`**. Дельта `readable-utterance-turns/specs/transcript-review/spec.md` уже перенесла полный актуальный AEC-контракт из дельты AEC, меняя только подсветку и follow, поэтому последовательная архивация не теряет требования AEC.
- **[Risk] Растянутый моделью `word.end` одного слова до следующего реального слова** → Склеиваем и измеряем паузы от естественных таймкодов `max(word.end)`; постобработка `word.end` по энергии не вводится.
- **[Risk] Старые документы остаются с прежними `turns`** → По `ADR-0001`/`ADR-0004` старые `result.json` и `edits.json` не меняются при открытии; пользователь сразу получает отказ от авто-`…`, чистый экспорт и одновременную подсветку, а новую нарезку даёт «Повторно распознать».

## Migration Plan

1. Архивация строго после `add-auto-echo-cancellation`: сначала `openspec archive add-auto-echo-cancellation`, затем после реализации и UAT — `openspec archive readable-utterance-turns`.
2. Обновление затронутых тестов, проверявших старые правила (`PipelineLogicTests`, `TranscriptContinuationTests`, `TranscriptContinuationPublicationTests`, `TranscriptExportTests`, `ProductionCompositionTests`, `TranscriptRowParityTests`, `TranscriptReadingFocusTests` — саму `TranscriptIntervalIndex.readingFocusTurnID(at:)` можно оставить с её unit-тестами для совместимости Core API либо пересмотреть явно, в UI используется `activeTurnIDs`).
3. Обновление `docs/transcription-pipeline.md`, инварианта `AGENTS.md` и `CHANGELOG.md` (`[Unreleased]`).

## Open Questions

- Новых ADR уровня репозитория не требуется (`adr.md`).
