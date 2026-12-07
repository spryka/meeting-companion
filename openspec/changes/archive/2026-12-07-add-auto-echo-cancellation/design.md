## Context

Штатный `EchoCanceller` сейчас управляется одним `Bool` и при включении прогоняет через `meeting-aec` (WebRTC AEC3) всю дорожку микрофона целиком. На стендах `aec-eval-v1`, `aec-eval-v2` и `aec-eval-v2b` на 208+ слепых клипах `ICASSP 2022` / `INTERSPEECH 2021` и 52 локальных записях подтверждены эффекты и границы:
1. При разговоре в наушниках или сольной речи сплошной AEC3 вносит искажения в чистую речь (WeSpeaker max cosine distance `0.1202` против `0.0000000` при обходе) и изменяет чистые сэмплы (`37.5M` изменённых сэмплов после переключения с динамиков на наушники на контрольной записи).
2. Единый эталонный детектор (`D1v2b-qbf-multitap`, БПФ `NFFT = 32768`, без слепой пометки `matched_j + 1`, с `quiet backfill` строго в `[−76, −53) dBFS` и ограниченным кольцевым буфером `ring_keep = 38` активных субблоков) и однократный `Continuous-Masked` прогон `meeting-aec` (`delay = 0`) убрали `93.4%` дублей на контрольной записи с переключением динамиков на наушники (`61 → 4`, `0` внутри маски, `0` изменённых сэмплов после `41.5 с`), `97.3%` на 48.6-минутной встрече без наушников (`1277 → 35`, голоса `7 → 2`, `77%` встречи побитово нетронуты) и прошли `11/11` эталонных + `37/37` контрольных записей с обходом (`0.00 с/ч` закрытого FP и `0.00 с` позднего FP на `echo-clean-40`).
3. Повторный оффлайн-прогон на едином эталоне `NFFT = 32768 + both_tightened + online(38)` дал **побитовую эквивалентность (`diff_frames = 0`, `dropped_evals = 0`, `intervals_equal = true`)** на контрольной записи с переключением устройств (`7` интервалов, `32.04 с`, RTF `0.002641`), длинной встрече без наушников (`423` интервала, `673.60 с`, RTF `0.001255`), чистой встрече в наушниках (`0` интервалов, RTF `0.000929`) и детерминированной TTS-free синтетической фикстуре (`160000` отсчётов, интервалы `[[0, 141], [200, 621]]`, `quiet_prefix_covered_frames = 141`, `late_clean_after_6_8s_frames = 0`).
4. Устраняются расхождения текущего кода: `EchoCanceller.swift:200` (`.applied` вместо `.bypassed` при тихом `remote`), `PipelineRunner.swift:400` (`prepareMix(host: hostURL)` вместо `recognitionHostURL`), `TranscriptPublisher.swift:155` (молчаливый пропуск отсутствующего `host_aec.wav`), преждевременное `output.fill(0)` в `Sources/WebRTCAEC/aec.cpp:60` и учёт коротких mute `< 160` отсчётов внутри 10-мс кадра.

## Goals / Non-Goals

**Goals:**
- Добавить opt-in настройку `Выкл` / `Авто` / `Вкл` (`off` / `auto` / `on`) по умолчанию `Выкл` с миграцией старого `echoCancellation`, UI-блокировкой на активных заданиях и snapshot при `enqueue` в `ProcessingService`.
- Реализовать в `MeetingTranscriptionPipeline` единый нативный потоковый Swift/vDSP-детектор (`D1v2b-qbf-multitap`, `NFFT = 32768`, `ring_keep = 38`, `both_tightened`) без Python/MLX вне worker.
- Обеспечить единый эталон `both_tightened (full) == online(38) == Swift/vDSP` на детерминированной синтетической фикстуре и внешнюю сверку на реальных встречах.
- Сохранять фактические `muteSampleRanges` `[startFrame, endFrame)` 16 кГц host PCM16 от захвата до `EchoCanceller` и убрать преждевременное обнуление до сдвига из `aec.cpp:60`.
- Завершить таблицу `(mode, requested, outcome)` в JSON v1, добавить pre-commit проверку читаемости `host_aec.wav` в `TranscriptPublisher`, исправить `.bypassed`, `prepareMix(host: recognitionHostURL)` и прогресс `.echo/.skipped`.

**Non-Goals:**
- Изменение DSP-параметров конфига WebRTC AEC3 (`Factory::Create` в `Sources/WebRTCAEC/aec.cpp`) и `delay = 0` (`floor_first_increase = 0.01f` отклонён).
- Включение `Авто` по умолчанию для новых установок.
- Переключение источников в `transcript-review` (остаётся один микс из фактически использованного микрофона).

## Decisions

- **Модульная граница и настройки (`Core`, `Application`, `App`, `CLI`):**
  - В `MeetingCompanionCore` ввести `EchoCancellationMode: String, Codable, Sendable, CaseIterable` (`off`, `auto`, `on`).
  - В App Settings хранить строковый ключ `echoCancellationMode` (default `.off`), мигрируя прежний ключ `echoCancellation` (`true -> .on`, `false/nil -> .off`). Селектор в `SettingsView` блокируется при `isRecording || isBusy || transcriptionJobs > 0`. Независимо от UI-блокировки `ProcessingService` фиксирует снимок `EchoCancellationMode` в `ProcessingJobSettings` при `enqueue`; изменение настройки после `enqueue` не меняет поставленное или активное задание, но захватывается при следующем `enqueue`/retry.
  - CLI (`--echo-cancel-mode off|auto|on`, сохраняя `--echo-cancel` как эквивалент `--echo-cancel-mode on`).

- **Точные границы mute: `Platform → capture-report.json → RecordingSourceResolver → Pipeline → aec.cpp`:**
  - *Проблема текущей реализации:* в `Sources/MeetingCompanionPlatform/SourceAudioFiles.swift:73` при любом пересечении захваченного буфера с `muteIntervals` вызывается `host.appendSilence(until: max(0, end))`, заглушая фактически написанный диапазон сэмплов (который из-за размера буфера/задержки доставки и округления конвертера шире или смещён относительно нажатия кнопки); при этом в `Sources/WebRTCAEC/aec.cpp:60` стоит `if (all_of(mic == 0)) output.fill(0)` *до* отбрасывания `128` выходных отсчётов задержки — из-за сдвига нули затирали `128` отсчётов речи *непосредственно перед* mute, а короткие серии `< 160` отсчётов внутри 10-мс кадра вообще оставались ненулевыми (`80/80`).
  - *Решение:*
    1. В `SourceAudioFiles.swift` записывать точные фактически заглушённые интервалы на 16 кГц PCM16-шкале `host` как `[startFrame, endFrame)` вокруг каждого вызова `host.appendSilence(...)` при mute (`let before = host.framePosition; try host.appendSilence(...); let after = host.framePosition`), нормализуя (объединяя смежные/пересекающиеся диапазоны в отсортированные `[Int64]`/`SampleRange(startFrame, endFrame)`), и передавать их в `CaptureReport.muteSampleRanges` (`capture-report.json`).
    2. `RecordingSourceResolver` (при чтении `capture-report.json`, в т.ч. для ручного retry) декодирует `muteSampleRanges: [MuteSampleRange]?`: при наличии и валидности массива (`0 <= startFrame < endFrame <= hostFrames`, упорядоченные непересекающиеся, либо пустой `[]`) передаёт его в `RecordingSources.hostMuteSampleRanges`; если `capture-report.json` отсутствует или поле `muteSampleRanges` отсутствует/повреждено (старая запись или невалидный JSON/типы), `RecordingSourceResolver` ставит `hostMuteSampleRanges = nil` без срыва распознавания.
    3. В `Sources/WebRTCAEC/aec.cpp` **удалить** преждевременное до-сдвиговое `if (std::all_of(mic.begin(), mic.end(), ...)) output.fill(0)` (и пересобрать бинарник `./scripts/build-aec.sh`), чтобы речь непосредственно перед mute не съедалась компенсацией задержки `128` отсчётов.
    4. В `EchoCanceller` **после** `128`-отсчётной компенсации (и `1-LSB` flush хвоста длиной `128`) применить финальное зануление на шкале `host`: если `hostMuteSampleRanges != nil`, занулить ровно `out[startFrame..<min(endFrame, hostFrames)]` (включая частичные mute `< 160` отсчётов внутри 10-мс кадра без изменения не-muted префикса/суффикса этого же кадра); если `hostMuteSampleRanges == nil` (legacy запись без диапазонов), занулить только непрерывные серии `host[i] == 0` длиной `>= 16` отсчётов. То же правило применяется к результату `Auto` (где вне маски `out == host`, а внутри/на краях маски mute не может восстановить шум).

- **Единый эталон детектора `EchoRouteDetector` (`MeetingTranscriptionPipeline`, `Accelerate/vDSP`):**
  - Параметры единого эталона (`D1v2b-qbf-multitap`, `pow2`, `both_tightened`):
    - `SUB = 6400` (`0.4 с`), `PAD = 8000` (`±500 мс`), `BLOCK = 12800` (`0.8 с`), **фиксированное БПФ степени двойки `NFFT_SUB = 32768`, `NFFT_BLK = 32768`** (подходит напрямую под `vDSP.FFT` без произвольных простых множителей).
    - Пороги и правила: `tol = ±96` отсчётов (`±6 мс`, `±32` у нуля `<= 32`), вход `−53 dBFS`, `ncc >= 0.13`, cluster `psr >= 1.16` (для нуля `>= 3` полосы и narrow `psr`), `msc_enter >= 0.20`, подтверждение во 2-м широкополосном блоке на шаге `2..6` при `<= 1` промежуточном активном субблоке; сопровождение `k_exit = 4`, `ncc_cont >= 0.09`, `psr_cont >= 1.12`, `msc_cont >= 0.20`, однополосная поддержка `<= 2` подряд без обновления лага, `tail = 160 мс`, `gap_frames = 0`, пред-отступ `-40 мс`.
    - **Оба ужесточения включены в единственный алгоритм:** (a) при входе проверяется каждый активный `[matched_j..k-1]` через `passes_continuation` или `passes_quiet_backfill` без слепой пометки неподтверждённого `matched_j + 1`, (b) `passes_quiet_backfill` проверяет строгое полуоткрытое окно `[−76 dBFS, −53 dBFS)` (`rms >= −76 dBFS && rms < −53 dBFS`), `bands >= 2`, `psr_cluster >= 1.40`, `msc_n35 >= 2`, `max(ncc, cv_ncc) >= 0.05`, до `30` субблоков до `matched_j`, без обновления лага, продления вперёд или склеивания пропусков.
    - Потоковый кольцевой буфер `ring_keep = 38` активных субблоков вытесняет старые PCM/FFT-кривые синхронно по мере чтения и совпадает побитово с полным расчётом (`0` diff frames на контрольной записи с переключением устройств, длинной встрече без наушников, чистой встрече в наушниках и детерминированной LCG-фикстуре с интервалами `[[0, 141], [200, 621]]`).

- **JSON v1 `TranscriptDocument`, `TranscriptPublisher`, `PipelineRunner` и прогресс:**
  - Полная таблица `(mode, requested, outcome)`:
    - Новые публикации обязаны записывать `aec.mode` (`off | auto | on`):
      - `mode == .off` ⇔ `requested == false && outcome == .disabled`;
      - `mode == .auto || mode == .on` ⇔ `requested == true && outcome ∈ {.applied, .bypassed, .failed}`.
    - При наличии `mode` в JSON v1 `TranscriptDocument.load` отклоняет любое нарушение этой таблицы с `LoadError.malformed`.
    - Старые документы JSON v1 с `aec.mode == nil` декодируются по прежним правилам (`requested == (outcome != .disabled)`), в том числе сохраняя прежнюю проверку `validateAudioConsistency` (допускающую любой отдельный файл внутри каталога версии при `outcome == .applied`). Для нового writer при `outcome == .applied` обязательно имя `raw/transcripts/<resultID>/host_aec.wav`.
  - В `TranscriptPublisher.publish` (до `Darwin.renamex_np` commit): если `document.aec.outcome == .applied`, файл `stagingDir/host_aec.wav` обязан существовать и быть читаемым (`isReadableFile` + непустой читаемый аудиофайл); при отсутствии/ошибке публикация прерывается с `TranscriptPublishError.validationFailed` и staging удаляется.
  - В `PipelineRunner`: `AudioMixer.prepareMix` всегда получает `recognitionHostURL` (равный `host_aec.wav` при `.applied` и `hostURL` во всех остальных случаях).
  - Прогресс этапа `.echo`: при `.bypassed` (нулевой `remote` либо пустая маска `auto`) emit `.skipped` с явным русским `skipReason` (например, «Эхо на дорожке микрофона не обнаружено.» или «Системный звук пуст — эхоподавление пропущено.») и **0** `TranscriptDocument.Warning`; при ошибке детектора или `meeting-aec` — откат на исходный `host`, сохранение `TranscriptDocument.Warning(code: "aec_fallback", ...)` и завершение/пропуск этапа со статусом сбоя без срыва дальнейшего ASR.

## Risks / Trade-offs

- **[Принятые ограничения штатного WebRTC AEC3 — оба FAIL Цикла 2b]** -> Медианный `near gain = −5.50 dB` на громком синтетическом doubletalk (цель `>= −3 dB`) и потеря первых слогов на резком холодном старте `0.17 с` (`0/2`, общие с `On` и `Oracle-Masked`; `EN 3 с` также провален и у `Off`, и у `Auto`). Митигация: opt-in режим (`Выкл` по умолчанию), честная подсказка в Settings, сохранность оригиналов в `raw/` и свободный retry с `Выкл`.
- **[Удаление обнуления до сдвига в `aec.cpp:60`]** -> Если раньше пользователь полагался на поведение старого `meeting-aec` вне `EchoCanceller`, зануление mute теперь целиком гарантируется постобработкой `EchoCanceller` после компенсации `128` отсчётов на шкале `host` (все старые и новые пути через `EchoCanceller` покрыты unit-тестами).
- **[Задержка входа 3–4 с и остаточные кластеры на переключении устройств (2 → 3 host-кластера)]** -> Консервативные два широкополосных подтверждения защищают от ложных срабатываний (`0.00 с/ч` FP и `0.00 с` позднего FP на `echo-clean-40`); неблокирующий trade-off, дополнительно контролируется на ручном UAT.

## Migration Plan

1. Новый ключ `echoCancellationMode` (`off` по умолчанию); чтение-миграция прежнего `echoCancellation`.
2. JSON v1 сохраняет чтение старых документов без `aec.mode` и прежнюю валидацию их путей; новые записи всегда пишут `aec.mode` и при `.applied` проверяют `host_aec.wav` перед commit.
3. Старые записи без `muteSampleRanges` в `capture-report.json` безопасно используют fallback по нулевым сериям `>= 16` отсчётов входа при повторной обработке.

## Open Questions

- После реализации выполнить ручной UAT на реальном Mac: 1 свежая встреча со сменой «динамики ↔ наушники», отмеченными near-репликами (вкл. ранний doubletalk), кратковременным mute и прослушиванием готового `mix.m4a`.
- Новых repo-level ADR не требуется (зафиксировано в `adr.md`).
