## MODIFIED Requirements

### Requirement: Preserve capture and AEC algorithm

Изменение SHALL не менять захват, устройства, маршрутизацию и DSP-параметры `aec.cpp` (`delay = 0`), но SHALL убрать обнуление до сдвига (`aec.cpp:60`) ради сохранности речи перед mute.
Wrapper SHALL сохранять checks, args (`--echo-cancel` и `--echo-cancel-mode`), прогресс и `.bypassed` при нулевом `remote`, а после сдвига `128` отсчётов (`1-LSB` flush) занулять `muteSampleRanges` `[startFrame, endFrame)` фактического mute из `CaptureReport` (или `>= 16` нулей входа при отсутствии/сбое поля).

#### Scenario: Existing AEC helper
- **WHEN** Swift wrapper вызывает тот же helper на тех же WAV с AEC on/off/bypass/failure
- **THEN** при выключении или сбое поведение совпадает с baseline, исходные host/remote не перезаписаны
- **AND** полностью нулевой `remote` даёт исход `.bypassed` и побитовый `host` без запуска `meeting-aec`

#### Scenario: Delayed capture mute, retry preservation, and pre-mute impulse
- **GIVEN** входной `host` содержит импульс сразу перед полным `160`-отсчётным mute и короткий `< 160` mute внутри 10-мс кадра, зафиксированные как фактические заглушённые `[startFrame, endFrame)` в `capture-report.json` (вкл. отложенный буфер)
- **WHEN** `EchoCanceller` (первично или на retry через `RecordingSourceResolver`) применяет `meeting-aec` со сдвигом `128` и `1-LSB` flush
- **THEN** импульс перед mute переживает выравнивание, хвост сохраняется через `1-LSB` flush, а в `muteSampleRanges` остаётся `0` ненулевых сэмплов без искажения соседних звуков кадра
- **AND** при отсутствующем, повреждённом либо устаревшем `capture-report.json` без валидного `muteSampleRanges` fallback обнуляет только непрерывные серии `>= 16` нулевых отсчётов входа и не срывает распознавание

## ADDED Requirements

### Requirement: Automatic masked echo cancellation

В режиме `auto` worker SHALL выполнять единый потоковый Swift/vDSP-детектор `D1v2b-qbf-multitap` (`NFFT = 32768`, `ring_keep = 38` активных субблоков, без слепой пометки `matched_j + 1`, с `quiet backfill` строго в `[−76, −53) dBFS`), эквивалентный полному расчёту. При пустой маске `meeting-aec` не запускается (`.bypassed`), а при непустой — запускается ровно один раз (`Continuous-Masked`, `delay = 0`) с `10 мс` crossfade и `0` правок вне маски.

#### Scenario: Empty mask bypasses helper and preserves host bit-for-bit
- **GIVEN** режим `auto` и активный `remote` без подтверждённого эха (например, наушники)
- **WHEN** потоковый детектор возвращает пустую маску интервалов
- **THEN** `meeting-aec` не запускается, распознавание и микс используют исходный `host` побитово
- **AND** документ сохраняет `aec = { requested: true, mode: "auto", outcome: "bypassed" }`

#### Scenario: Non-empty mask runs Continuous-Masked once with canonical parity
- **GIVEN** режим `auto` и запись с эхом на части встречи (включая quiet backfill и переход посреди блока)
- **WHEN** потоковый детектор (`ring_keep = 38`, `NFFT = 32768`) формирует 10-мс интервалы маски
- **THEN** его интервалы побитово совпадают с полным расчётом и с эталоном `both_tightened`
- **AND** `meeting-aec` выполняется однократно от `preroll` `2 с` перед первым интервалом с сохранением `muteSampleRanges`, а сэмплы вне маски побитово совпадают с исходным `host`
