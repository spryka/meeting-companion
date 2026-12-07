## Why

При записи через динамики эхо собеседников на дорожке микрофона порождает дубли реплик и фальшивых спикеров (`61` дубль за 40 с на контрольной записи с переключением динамиков на наушники и `1277` дублей / `7` кластеров за 48.6 мин на длинной встрече без наушников), а ручной режим «Вкл» обрабатывает и искажает речь на интервалах с наушниками и во время сольной речи. Нужен явно включаемый режим «Авто» (по умолчанию «Выкл»), который определяет подтверждённые интервалы акустического эха и применяет штатный WebRTC AEC3 только на них, сохраняя чистые участки микрофона побитово нетронутыми.

## What Changes

- **Трёхпозиционная настройка AEC (по умолчанию «Выкл»):** заменить бинарную галочку «Эхоподавление микрофона» на выбор `Выкл` / `Авто` / `Вкл` (`off` / `auto` / `on`) с миграцией прежнего ключа `echoCancellation` (`true -> on`, `false` или отсутствует `-> off`), блокировкой селектора в UI на время записи и активных заданий и фиксацией снимка режима в `ProcessingService` при постановке задания в очередь (`enqueue`).
- **Двухпроходный режим «Авто» в изолированном worker (`MeetingTranscriptionPipeline` / `MeetingTranscriptionWorker`):**
  - единый потоковый нативный Swift/vDSP-детектор (`D1v2b-qbf-multitap`, БПФ степени двойки `NFFT = 32768`, кольцевой буфер `ring_keep = 38` активных 0.4-с субблоков, без слепой пометки `matched_j + 1` и с `quiet backfill` строго в `[−76, −53) dBFS`, побитово эквивалентный полному оффлайн-проходу);
  - один запуск штатного бинарника `meeting-aec` (`Continuous-Masked`, `delay = 0`) от `2 с` preroll перед первым интервалом, с компенсацией `128` отсчётов, `1-LSB` flush хвоста, внутренним `10 мс` raised-cosine crossfade на границах маски и `0` изменённых PCM-сэмплов вне маски;
  - при пустой маске от детектора — немедленный обход `meeting-aec` с исходом `.bypassed`, побитово исходным `host` и статусом этапа `.skipped` с `skipReason` без `TranscriptDocument.Warning`.
- **Уточнение и исправление контрактов нативного AEC-пути и JSON v1:**
  - удаление преждевременного обнуления выхода до сдвига в `Sources/WebRTCAEC/aec.cpp:60` (чтобы речь непосредственно перед mute не терялась при сдвиге на `128` отсчётов);
  - передача фактических заглушённых интервалов `muteSampleRanges` (`[startFrame, endFrame)` в отсчётах 16 кГц host PCM16) через `Platform → capture-report.json → RecordingSourceResolver → Pipeline` и их обнуление на шкале `host` после компенсации задержки (эвристика `>= 16` нулей входа остаётся только как fallback для старых записей без `muteSampleRanges`);
  - полная таблица согласованности `(mode, requested, outcome)` в `TranscriptDocument` JSON v1 с отклонением противоречивых троек, точное имя `host_aec.wav` для нового writer и pre-commit проверка читаемости `host_aec.wav` в `TranscriptPublisher` до атомарного переименования;
  - устранение расхождения в `EchoCanceller.swift:200` (нулевой `remote` при `requested == true` даёт `.bypassed`) и в `PipelineRunner.swift:400` (`AudioMixer.prepareMix` получает фактическую дорожку `recognitionHostURL`, не затрагивая оригиналы в `raw/`).
- **Явно принятые ограничения штатного WebRTC AEC3 (`aec.cpp`):** параметры WebRTC AEC3 и `delay = 0` сохраняются штатными (`floor_first_increase = 0.01f` отклонён). Оба красных критерия замороженного стендового протокола Цикла 2b (`aec-eval-v2b`: медианный `near gain = −5.50 dB` на синтетическом doubletalk при цели `>= −3 dB` и `0/2` сохранённых первых слов на холодном старте `0.17 с` — общие для `On`, `Auto` и `Oracle-Masked` и проваленные также на `EN 3 с` для `Auto` и `Off`) явно зафиксированы и приняты для opt-in режима «Авто» после слепого и очного прослушивания длинной 48.6-минутной встречи и перехода динамиков на наушники (`0–45 с`).

## Capabilities

### New Capabilities

### Modified Capabilities

- `preferences-navigation`: замена галочки AEC селектором `Выкл` / `Авто` / `Вкл` (по умолчанию `Выкл`), миграция legacy-настройки, блокировка UI при активных заданиях и snapshot при `enqueue` в `ProcessingService`.
- `native-transcription-runtime`: режим `--echo-cancel-mode off|auto|on` с сохранением `--echo-cancel`, единый потоковый детектор `D1v2b-qbf-multitap` (`NFFT = 32768`, `ring_keep = 38`), `Continuous-Masked`, снятие обнуления до сдвига в `aec.cpp`, выравнивание `128` отсчётов + `1-LSB` flush, `muteSampleRanges` и `.bypassed` при тихом `remote` или пустой маске.
- `transcript-document`: полная таблица `(mode, requested, outcome)`, обязательный `aec.mode` для новых публикаций, pre-commit проверка читаемости `host_aec.wav` в `TranscriptPublisher` и совместимость со старым JSON v1 без `mode`.
- `transcript-review`: построение микса воспроизведения `mix.m4a` от фактической `recognitionHostURL` и отражение `.bypassed` для режима «Авто» без обнаруженного эха.
- `processing-progress`: учёт маршрута, `.skipped` со `skipReason` без warning при `.bypassed` и `.failed` с `aec_fallback` при ошибке детектора или `meeting-aec`.

## Impact

- Затрагиваемые модули: `MeetingCompanionCore`, `MeetingCompanionApplication`, `MeetingCompanionPlatform`, `MeetingCompanionApp`, `MeetingCompanionCLI`, `MeetingTranscriptionPipeline`, `MeetingTranscriptionWorker`, `WebRTCAEC`, тесты в `Tests/`.
- Затрагиваемая документация: `docs/transcription-pipeline.md`, `CHANGELOG.md` (`[Unreleased]`).
- Обратная совместимость: формат записей, структура `raw/`, существующий JSON v1 (включая документы без `aec.mode` и старые имена отдельных AEC-копий внутри версии) и сохранённые транскрипты полностью совместимы.
