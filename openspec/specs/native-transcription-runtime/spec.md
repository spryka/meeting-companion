# native-transcription-runtime Specification

## Purpose

Изолированный native worker, подготовка моделей и локальная обработка с сохранением данных.

Принятый контракт beta.30; снятые проверки и исследовательский scope зафиксированы в [итоговой приёмке](../../../docs/beta30-acceptance.md).

## Requirements

### Requirement: Enforced module dependencies

Приложение SHALL разделять контракты/хранение (Core), сценарии (Application),
macOS adapters (Platform), обработку (Pipeline) и UI отдельными SwiftPM targets
с зависимостями по design.md. Core/Application SHALL собираться без AppKit,
SwiftUI, Combine, AVFoundation, ScreenCaptureKit и MLX. App/CLI SHALL использовать
общие application services; MLX SHALL входить только в dependency closure worker.

#### Scenario: Build the application layer independently
- **WHEN** собираются Core/Application и выполняются их tests
- **THEN** они не требуют App target, окон, capture frameworks или model weights
- **AND** Package graph и imports соответствуют разрешённым зависимостям

#### Scenario: Replace the presentation
- **WHEN** UI заменяется другим представлением тех же команд и snapshots
- **THEN** запись/остановка, очередь, подготовка, retry/cancel и review services доступны через Application без вызова view model
- **AND** JSON v1, edits/CAS, неизменяемые resultID/edits и пути обоих audio previews сохраняются; GUI следует [refresh W01/W04](../desktop-workspace/spec.md) без saved undo/history/special Cmd-Z, со стандартным field undo и Cancel

### Requirement: Application-owned processing lifecycle

Application service SHALL владеть последовательной очередью export/transcription, состоянием заданий и историей независимо от окон. Настройки фиксируются при enqueue, кроме пайплайна: приложение фиксирует его при старте задания до подготовки входа и сохраняет до завершения, отмены или ошибки. Capture работает независимо от очереди. Process I/O, обработка аудио и чтение больших файлов выполняются вне MainActor.

#### Scenario: Close and reopen the processing UI
- **GIVEN** job выполняется с зафиксированным пайплайном и настройкой AEC
- **WHEN** окно закрыто, настройки UI изменены и создан новый view model
- **THEN** тот же job продолжается с прежними settings, новый подписчик получает текущий snapshot
- **AND** завершение сохраняется в общей истории; новый worker для того же job не запускается

#### Scenario: Cancel and retry without stale updates
- **WHEN** job явно отменён и после подтверждённого завершения worker запрошен retry
- **THEN** retry получает собственную идентичность и фиксирует актуальный пайплайн при старте, поздние события предыдущего запуска не меняют его состояние
- **AND** проверенный атомарно опубликованный результат означает завершение, в том числе с предупреждением при прерванном подтверждении exit; до публикации отмена или сбой сохраняют предыдущий результат

#### Scenario: History persistence fails
- **WHEN** application service не может сохранить metadata или выбор версии
- **THEN** ошибка доступна UI/CLI через application state, успешное сохранение не заявляется
- **AND** прежние результаты/правки/аудио сохраняются, повторная команда использует текущее подтверждённое состояние

#### Scenario: Change selection while another job waits

- **GIVEN** задание A уже запущено с GigaAM v3, а задание B ожидает в очереди
- **WHEN** пользователь выбирает GigaAM Multilingual-v2 ru-en до старта B
- **THEN** A завершает работу с GigaAM v3, а B при старте фиксирует Multilingual-v2 ru-en
- **AND** изменение выбора после старта B не меняет его worker, модель или маршрут

#### Scenario: Explicit reprocessing with missing assets

- **GIVEN** запись уже имеет результат и точную пару исходных WAV, а после смены режима выбранный набор моделей недоступен
- **WHEN** пользователь явно повторяет распознавание
- **THEN** попытка сообщает, какой набор нужно подготовить, сохраняет прежний результат, правки и аудио и допускает повтор после подготовки
- **AND** никакая другая модель не запускается вместо выбранной; смена настройки сама не запускает обработку

#### Scenario: Reprocess a completed recording with another pipeline

- **GIVEN** запись уже обработана GigaAM v3, исходные WAV доступны и подготовлен Multilingual-v2 ru-en
- **WHEN** пользователь выбирает Multilingual-v2 ru-en и явно запускает «Повторно распознать»
- **THEN** новый worker использует Multilingual-v2 ru-en и публикует новый текущий результат
- **AND** прежняя публикация и её сохранённые правки остаются на диске

### Requirement: Reuse editor and recording boundaries

Выделение модулей SHALL сохранять текущие repositories, review session,
playback transport и capture backend с их validation/locking/actor isolation.
Application SHALL владеть recording session и состоянием start/stop/mute;
окна, drafts, follow и форматирование SHALL принадлежать App. Busy guards
SHALL основываться на application state для recording/preparation/processing.

#### Scenario: Finalize a recording during processing
- **GIVEN** другая запись уже находится в очереди обработки
- **WHEN** recording session завершает текущий capture
- **THEN** финализированные WAV добавляются в общую очередь без остановки текущего job
- **AND** сохранены timeline/mute/capture warnings; установка и завершение приложения защищены текущими guards

#### Scenario: Review after extraction
- **WHEN** существующий редактор открывает версию после переноса компонентов
- **THEN** current selection, правки/CAS, export и playback сохраняют контракты; workspace/modal editing следует refresh W01/W04 без saved undo
- **AND** закрытие workspace после разрешения modal input завершает review session/playback, сохраняя processing jobs

### Requirement: Isolated native worker

Приложение SHALL запускать bundled Swift worker для одной записи, без Python,
uv и shell launcher. Модели и MLX SHALL находиться только в worker process.

#### Scenario: Successful processing
- **GIVEN** локальные модели подготовлены
- **WHEN** очередь запускает обработку записи
- **THEN** worker последовательно обрабатывает host и remote внутри каждого этапа модели, сохраняет результат и завершается
- **AND** процесс UI/capture не загружает MLX и веса

#### Scenario: Worker failure
- **WHEN** worker завершается с ошибкой или сигналом
- **THEN** UI сохраняет запись и лог, показывает сбой и допускает повторную обработку
- **AND** recorder process остаётся работоспособным

### Requirement: Model-scoped lifetime and independent source state

Worker SHALL выполнять Nemotron с отбором окон (и сегментный WeSpeaker для пресета `+ WeSpeaker`) → выбранный ASR → Parakeet только для GigaAM v3 + Parakeet, последовательно обрабатывая host и remote одной загруженной моделью на этапе. Worker SHALL создавать чистое state для каждого источника, сохранять раздельные метки голосов и освобождать модель/tensors до следующей модели; baseline ASR SHALL сохраняться до Parakeet.

#### Scenario: One load per enabled model
- **GIVEN** две непустые дорожки и выбран один из поддерживаемых пайплайнов
- **WHEN** запись успешно обработана
- **THEN** каждая нужная модель загружена один раз: две загрузки в GigaAM v3 и Multilingual-v2 ru-en, три в GigaAM v3 + Parakeet и Multilingual-v2 ru-en + WeSpeaker
- **AND** отключённые модели не загружаются, inference разных источников не выполняется одновременно

#### Scenario: Source state isolation
- **WHEN** источники обработаны одной моделью в прямом и обратном порядке
- **THEN** каждый источник получает чистое inference state независимо от порядка обработки
- **AND** история голосов, интервалы gate и decoder state другой дорожки не влияют на результат

#### Scenario: Failure before the second source
- **WHEN** inference первого источника завершается допустимым для продолжения сбоем Nemotron или Parakeet
- **THEN** warning/fallback привязаны к затронутому источнику, второй получает чистое состояние
- **AND** исходный GigaAM сохранён при сбое Parakeet, fatal ASR не публикует успешную версию

### Requirement: Explicit preparation and offline inference

Система SHALL скачивать только веса pinned manifest при явной подготовке, проверять immutable revision, файлы и SHA-256 и публиковать snapshot атомарно. Inference SHALL использовать local directory API без сетевых запросов.

#### Scenario: Empty isolated cache
- **GIVEN** app-owned cache пуст и Python/uv отсутствуют
- **WHEN** пользователь выполняет подготовку
- **THEN** скачиваются нужные snapshots и диагностика подтверждает strict local load всех выбранных моделей
- **AND** не устанавливаются interpreter и Python packages

#### Scenario: Offline run
- **GIVEN** snapshots подготовлены и сеть для test process недоступна
- **WHEN** выполняются диагностика и полная обработка для поддерживаемых пайплайнов
- **THEN** результат формируется только локально без попыток скачивания

#### Scenario: Missing or corrupted model
- **WHEN** нужного файла нет или его hash не совпадает
- **THEN** диагностика указывает модель и предлагает подготовку
- **AND** нет незаявленного fallback на другую модель, online download или Python

#### Scenario: Interrupted preparation
- **GIVEN** имеется исправный ранее опубликованный snapshot
- **WHEN** загрузка прерывается, возвращает HTTP error или отменена
- **THEN** staging не считается готовой моделью, исправный snapshot сохраняется и retry возможен
- **AND** paths manifest не могут выйти из snapshot через traversal или symlink

#### Scenario: Only active model assets are prepared
- **GIVEN** чистая изолированная папка моделей
- **WHEN** выполняются проверка и явная подготовка для поддерживаемых пайплайнов
- **THEN** manifest, file counts и запросы загрузки содержат только общий Nemotron, ASR выбранного пайплайна, Parakeet только для v3 + Parakeet и WeSpeaker для + WeSpeaker
- **AND** посторонние ранее сохранённые файлы не читаются, не скачиваются и не удаляются

### Requirement: Preserve source timeline and window plan

Worker SHALL принимать раздельные host/remote PCM16 mono WAV 16 kHz на общей шкале, сохранять тишину и применять окна 25 с с шагом 24 с. Все пути ASR SHALL склеивать перекрытия распознанных окон, сохраняя исходную временную шкалу, неубывающий `start` и `0 <= start <= end`.

#### Scenario: Selection order at an overlap
- **GIVEN** GigaAM v3, Multilingual-v2 или Parakeet распознают окна с перекрытием в одну секунду
- **WHEN** оба соседних перекрывающихся окна непустые
- **THEN** сначала применяется общий текстово-временной якорь, затем строгий префиксный fallback для нечислового обрезанного края через midpoint
- **AND** при отсутствии обоих совпадений, на границе одиночного окна и при пропуске соседнего окна маской действует правило `[lower, upper)` по midpoint. Если одно из двух допущенных перекрывающихся окон распознано пустым, сохраняются слова непустой стороны

#### Scenario: Speech at a seam
- **GIVEN** соседние перекрывающиеся ASR-окна `k` и `k+1` содержат 1–3 совпадающих слова в зоне стыка из-за задержки холодного старта декодера (в т.ч. с ложной заглавной буквой в начале `k+1` или ложной финальной точкой в конце `k`)
- **WHEN** `stitchWindows` объединяет распознанные окна дорожки (включая `GigaAM v3`, `Multilingual-v2` и донорский поток `Parakeet`)
- **THEN** повторяющийся якорный фрагмент склеивается без дублей, на стыковом слове сохраняется регистр левого контекста (с защитой акронимов и начала предложений) и конечная пунктуация правого контекста. Если закрывающая кавычка или скобка есть только слева, она сохраняется, а пунктуация справа ставится после неё без повторения левых знаков
- **AND** абсолютные `start`/`end` не сдвигаются из-за отбора окон или удаления тишины, а последовательность `start` остаётся неубывающей и валидной для `TranscriptDocument`

#### Scenario: Legitimate repeated speech across a seam
- **WHEN** говорящий произносит легитимный повтор («да, да», «ага, ага», «перевод, перевод») вблизи стыка или внутри окна, и оба окна распознают два разных экземпляра либо повторы разделены по времени за пределами допуска сдвига
- **THEN** склейка сопоставляет смежные окна по максимальному согласованному якорю и не схлопывает два разных произнесения в одно слово

#### Scenario: Signed numbers across a seam
- **WHEN** перекрывающиеся по времени числа из двух окон различаются ведущим знаком
- **THEN** они не образуют общий якорь, а `−` и `-` считаются одним знаком

#### Scenario: Truncated edge word and cold-start noise
- **WHEN** на правом краю окна `k` слово обрезано по длине или имеет искажённый хвост, а в начале окна `k+1` перед якорным совпадением присутствует артефакт холодного старта
- **THEN** при наличии якорного совпадения левое и правое ответвления вокруг якоря заменяют краевой шум и обрезанный хвост полным словом из окна `k+1`, сохраняя несопоставленные слова по свою сторону midpoint без перекрытия с соседним окном
- **AND** при отсутствии точного якоря для обрезанного последнего слова окна `k` (перекрывающего midpoint) срабатывает строгий префиксный fallback, при этом обрезанный правый префикс никогда не заменяет полное левое слово, а короткие самостоятельные слова вроде «на» и «наш» не схлопываются

#### Scenario: Masked adjacent window and midpoint fallback
- **WHEN** соседнее окно отсутствует (одиночное окно или пропуск маской диаризации), либо одно из двух смежных допущенных окон распознано пустым, либо в непустом перекрытии отсутствует подходящий текстово-временной якорь
- **THEN** непарные границы при пропуске окна маской диаризации и несогласованные непустые перекрытия отбираются по midpoint-границе `[lower, upper)` без сдвига таймкодов, а при пустом результате одного из двух допущенных смежных окон сохраняются слова непустой стороны без потери слов

#### Scenario: Empty and invalid input
- **WHEN** вход пуст, короче окна frontend, повреждён или имеет неверный PCM format либо модель возвращает некорректные таймкоды
- **THEN** пустой/короткий допустимый вход обрабатывается как baseline, включая необходимый padding копии
- **AND** неверный формат или некорректные таймкоды получают явную ошибку без изменения исходника

### Requirement: Nemotron speech-window selection

Worker SHALL использовать объединение интервалов всех голосов Nemotron соответствующей дорожки для отбора прежних целых ASR-окон. Любое строгое пересечение в секундах SHALL допускать окно без padding и фильтра минимальной длительности. GigaAM и Parakeet SHALL получать одну маску и исходные samples на прежней абсолютной шкале; состояние другой дорожки не участвует.

#### Scenario: Quiet speech, silence and noise
- **WHEN** обработаны контрольные фрагменты речи исходной громкости, 25% и 5%, тишины и шума
- **THEN** gate допускает целые окна по интервалам Nemotron на общей шкале времени; пустая диаризация допускает все окна
- **AND** GigaAM, Parakeet и сохранённое аудио получают исходные samples

#### Scenario: Short speech and window boundaries
- **GIVEN** успешная непустая диаризация, в том числе реплика короче 250 ms
- **WHEN** её интервал строго пересекает окно
- **THEN** целое окно допускается; одно касание границы и нулевой интервал не допускают окно
- **AND** порядок окон, хвост и общая склейка перекрытий окон остаются прежними

#### Scenario: Missing speech intervals
- **WHEN** диаризация недоступна, завершилась ошибкой либо не вернула интервалов
- **THEN** распознаются все исходные окна этой дорожки; существующее предупреждение/статус диаризации сохраняется
- **AND** пустой аудиовход имеет пустую маску, cancellation останавливает обработку

#### Scenario: Gate progress
- **WHEN** рассчитана маска дорожки
- **THEN** terminal-событие разделения голосов отправляется после расчёта маски; предупреждения о причине допуска всех окон сохраняются на этом этапе
- **AND** отдельная модель определения речи, её manifest/download и отдельное progress-событие отсутствуют

### Requirement: Pinned product inference profile

Worker SHALL использовать профили из design. Для GigaAM v3 веса остаются в F16, FFT и активации работают в F32. Nemotron использует исходный BF16 checkpoint, опциональный Parakeet — Q8/group64 с F16 waveform/dense. Для Multilingual-v2 закреплены совместимые с runtime графы Zapformer FP16 и RNN-T e2e FP32. Артефакт фиксирует подсказку ru-en, точность компонентов и SHA-256 файлов.

#### Scenario: No silent precision change
- **WHEN** готовится или загружается профиль worker
- **THEN** revisions, hashes, branches, quantization и dtype проверяются строго, без скрытого cast всего cache или смены checkpoint
- **AND** режим с F16 weights не объявляется полностью F16 inference, память не уменьшается за счёт изменения результатов или отключения выбранного Parakeet
- **AND** stored dtype, effective compute/promotion, frontend assets и patches записаны раздельно; Parakeet waveform приводится к F16 до frontend
- **AND** GigaAM selection через public API сохраняет score, blank и первый максимум при равных scores

### Requirement: GigaAM emission timing compatibility

GigaAM adapter SHALL сохранять token IDs/pieces и emission frames,
собирать слова по прежним границам subword, считать конец как last emission+0.1 с
с clamp по окну и проверять finite/order/bounds.

#### Scenario: Multiple emissions and punctuation
- **WHEN** в одном кадре выданы несколько токенов и пунктуация продолжает слово
- **THEN** порядок, текст и временные границы совпадают с прежней сборкой слов
- **AND** native default word end в один encoder frame не меняет контракт

#### Scenario: Invalid model timings
- **WHEN** модель возвращает non-finite, unordered или out-of-window timings
- **THEN** результаты не публикуются как корректное распознавание и исходники сохраняются

### Requirement: Nemotron offline behavior and source-local speakers

Worker SHALL использовать offline geometry 340/40, cache 264/FIFO 40/update 300,
threshold 0.5 и min speech/merge gap 0, без удаления overlap и коротких интервалов.
Голоса SHALL иметь отдельные пространства host/remote, до 8 на каждой дорожке.

#### Scenario: Simultaneous voices and limit
- **WHEN** обе дорожки содержат overlaps и Nemotron обнаруживает 8 голосов на одной из них
- **THEN** overlaps сохраняются, голоса другой дорожки независимы, count фиксируется до назначения слов
- **AND** предупреждение лимита присутствует в final/baseline, JSON и progress

#### Scenario: Diarization failure or no intervals
- **WHEN** модель не вернула допустимые интервалы или завершилась с ошибкой
- **THEN** сохраняются прежний warning/fallback и неизвестность подтверждённого voice count
- **AND** распознавание продолжается без ложного подтверждения личности или нуля голосов

### Requirement: Optional Parakeet correction and original GigaAM

Parakeet SHALL получать те же original windows/mask/seams, использовать
проверенный Q8 профиль с FP16 dense/input и предоставлять timed donor words.
Каскад SHALL сохранять прежние нормализацию, STOP/цифры, пороги, порядок
кандидатов, неоднозначные замены и журнал.

#### Scenario: Correction enabled
- **WHEN** допустимая локальная латинская замена выбрана каскадом
- **THEN** сохранены original GigaAM и journal с исходником, donor и причинами решений
- **AND** исправление не меняет времена исходных слов и не затрагивает другие варианты

#### Scenario: Correction or journal failure
- **WHEN** Parakeet, его timings или запись journal завершаются сбоем
- **THEN** итог для источника совпадает с исходным GigaAM и сохранено предупреждение

#### Scenario: Correction respects original speaker boundaries
- **GIVEN** соседние исходные GigaAM слова имеют разные speaker identities, включая различие nil и явного ID
- **WHEN** donor перекрывает эти слова
- **THEN** пересекающий границу кандидат отклоняется до отбора и разрешения конфликтов
- **AND** допустимая замена внутри одного исходного голоса продолжает применяться

#### Scenario: Complete final and baseline speaker registry
- **GIVEN** completed correction оставила голос только в baseline host или remote
- **WHEN** общая production сборка Stage6 создаёт JSON v1
- **THEN** registry содержит все ссылки final и фактически сериализуемого baseline каждого источника с nil → 1
- **AND** remote display offset равен максимуму того же полного host registry, source-local IDs сохраняются
- **AND** roundtrip и обычный publisher проходят неизменённую строгую валидацию; неизвестная ссылка по-прежнему отклоняется
- **AND** disabled/failed correction сохраняет совпадающие final/baseline signatures без добавления неиспользуемых голосов

### Requirement: Compatible artifacts and immutable versions

Система SHALL сохранять legacy TXT/per-source/baseline/correction форматы,
merge слов до paragraph grouping и существующий контракт JSON v1 редактора
из `master` `520f7d3a9d826d14c26380dc502aa3007b531760`. Recognition, edits и audio
прежней версии SHALL не изменяться. Формат SHALL не требовать миграции reader/UI.
Правила publisher/fixtures и пути зафиксированы в design.md.

#### Scenario: Retry and partial output failure
- **GIVEN** предыдущая успешная версия с пользовательскими правками существует
- **WHEN** новая обработка успешна, прервана или не смогла записать результат
- **THEN** предыдущая версия побайтово сохранна, новая публикуется только атомарно после проверки
- **AND** incomplete staging не виден как успешный результат

#### Scenario: Mix failure and legacy layout
- **WHEN** готовый микс canonical результата собрать не удалось или открыта legacy flat запись
- **THEN** canonical результат сохраняет text-ready/playback-unavailable warning; flat допускает только list и собственный contained standalone saved TXT read-only по ADR0005, без structured/audio lookup или processing
- **AND** worker не дополняет опубликованную версию задним числом

#### Scenario: Current paragraph boundaries
- **GIVEN** одна дорожка с непрерывной речью одного голоса и абсолютными word timestamps
- **WHEN** native producer формирует turns
- **THEN** по согласованному `chronological-transcript-turns` слова объединяются до grouping по start → host перед remote → source ordinal; пауза от 1,5 s начинает абзац, сохраняются max turn 30 s и завершение по конечной пунктуации после 15 s, включая closing quotes/brackets
- **AND** чужой speakerID, включая голос на той же дорожке, разделяет абзац; каждый wordID входит ровно один раз, turn.end охватывает все слова и реальные перекрытия

#### Scenario: Native result opens in the existing editor
- **GIVEN** native worker создал `raw/transcripts/<resultID>/result.json` с `schemaVersion: 1`
- **WHEN** существующие `TranscriptDocument` и `TranscriptResultStorage` читают результат
- **THEN** документ проходит текущую валидацию, результат становится текущим после atomic rename по creation-date/name authority, без selectedResultID
- **AND** ID слов/реплик стабильны внутри версии, host/remote speaker IDs раздельны, `detectedVoiceCount: null` отличается от подтверждённого `0`, baseline GigaAM не теряется
- **AND** обязательные nullable поля и относительные contained paths сохранены; traversal, symlink escape, неверные ссылки и интервалы отклоняются

#### Scenario: Editing, reopening and export after native processing
- **GIVEN** текущий редактор открыл native JSON v1
- **WHEN** пользователь исправил текст/имя, сохранил, закрыл/открыл и экспортировал результат
- **THEN** существующий `edits.json` и revision/CAS/export продолжают работать без смены формата или миграции; field undo/Cancel сохраняются, saved undo GUI исключён по refresh W04
- **AND** native retry создаёт новый resultID, не переносит правки автоматически и не изменяет result/edits/audio предыдущей версии

#### Scenario: Preserve history audio preview and version playback
- **GIVEN** в истории доступен `<base>.m4a`, а опубликованная версия ссылается на свой `mix.m4a`
- **WHEN** выполняется native processing/retry или заново открывается текущий результат редактора
- **THEN** Quick Look истории продолжает читать прежний `RecordingEntry.recording`, его файл не перезаписывается и не подменяется миксом версии
- **AND** редактор воспроизводит только `playback.mixPath` текущего результата; отсутствующий/повреждённый микс не подменяется общей записью или одиночной дорожкой

### Requirement: Progress, cancellation and bounded termination

Worker SHALL сохранять `MEETING_PROGRESS` stages/fields и предупреждения,
реагировать на отмену с ожиданием exit/EOF и не публиковать false success.
Если SIGTERM не завершил worker за 2 с, runner SHALL завершить его принудительно.

#### Scenario: Cancel during model work or preparation
- **WHEN** caller отменяет загрузку, inference или сохранение staging
- **THEN** worker и его child завершаются, исходники и опубликованные версии сохраняются
- **AND** retry не конфликтует с ещё работающим прежним worker

#### Scenario: Progress without verbose model output
- **WHEN** worker выполняет этап с нулём или несколькими work units
- **THEN** события остаются допустимыми для текущего decoder и discrete UI
- **AND** warning не теряется при throttling или смене этапа

#### Scenario: Progress under model-first scheduling
- **WHEN** worker переходит между источниками и моделями, включая пустую дорожку, skipped/fallback этапы и Parakeet/AEC on/off
- **THEN** общий прогресс по `step/steps/completed/total` не уменьшается и остаётся совместим с текущим decoder
- **AND** `channel` и warning относятся к правильному источнику, отмена не выдаёт успешное завершение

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

### Requirement: Native distribution with stable identity

Bundle SHALL содержать native worker и AEC helpers, сохранять bundle ID
local.meeting-companion и прежнюю signing identity. Python, uv, Python packages
и runtime installers SHALL отсутствовать.

#### Scenario: Build the native application
- **WHEN** приложение собрано штатным build-app.sh и упаковано для распространения
- **THEN** bundle и helpers проходят проверку подписей и metadata, worker доступен без Python/uv
- **AND** замена установленного приложения допускается только при отсутствии recording/preparation/processing

### Requirement: Artifact compatibility and current result

Совместимость SHALL определяться JSON v1 и contained файлами вне MainActor, независимо от
producer/metadata markers. recordingFormatVersion SHALL не создаваться и не быть gate.
Unknown tokens/duplicates SHALL сохраняться без discovery writes. Current SHALL выбираться
по creation date/name до schema validation, без selectedResultID/fallback. Commit SHALL быть
atomic no-replace rename staging JSON/text/mandatory files; root TXT SHALL быть derived cache.

#### Scenario: Supported old or minimal metadata
- **GIVEN** стандартная отдельная папка записи, валидный JSON v1, пустая metadata или старые marker/selection поля, включая дубликаты
- **WHEN** история выполняет повторные lifecycle saves и actual disk reload
- **THEN** поддерживаемые editor/edit/export/playback capabilities сохраняются без миграции
- **AND** неизвестные точные metadata и оригиналы сохранны

#### Scenario: Unsupported or missing current with sources
- **GIVEN** новый неподдерживаемый/повреждённый/отсутствующий structured result
- **WHEN** история оценивает actual artifacts
- **THEN** доступный saved TXT открыт только contained read-only reader с объяснением
- **AND** manual retry в стандартной отдельной папке независимо разрешён при exact readable contained raw host+remote pair

#### Scenario: Precommit failure
- **WHEN** ошибка обязательного файла или отмена возникает до directory rename
- **THEN** прежний current и его правки/источники сохранны, staging не становится current

#### Scenario: Postcommit export or acknowledgement failure
- **WHEN** B committed, но root export, ack, status persistence или отмена мешает подтверждению
- **THEN** B остаётся current, App/CLI читают его committed text и показывают warning
- **AND** fresh reopen разрешает B, а не stale root TXT или A

#### Scenario: Retry with an open editor
- **WHEN** workspace/menu/programmatic caller запрашивает retry при открытой review session
- **THEN** modal input сначала разрешается явным Save/Cancel по refresh W04.9; запрос при input отклоняется без enqueue или deferred separate-window prompt, save failure сохраняет draft
- **AND** общий Application admission после разрешения ввода закрывает прежнюю session до enqueue; editable reopen запрещён до terminal teardown
- **AND** CAS/lock, result/draft/confirmation identity и stale-callback guards ADR0004 сохраняются; terminal reopen разрешает current заново без переноса старых правок

#### Scenario: Transient terminal persistence failure
- **WHEN** финальная metadata completion/cancellation не записывается
- **THEN** authoritative snapshot содержит terminal state и warning, worker освобождён и retry доступен

#### Scenario: Presentation recreation during any work
- **WHEN** новый RecorderViewModel присоединяется к существующим recording/preparing/checking/processing services
- **THEN** он получает текущие snapshots и дальнейшие события без пропуска или двойного счёта jobs
- **AND** quit/reset/update guards закрыты до первоначального snapshot и отражают authoritative работу

### Requirement: Standard recording ownership cutoff
Full recording operations SHALL require canonical folder basename equal to recording stem, independently of raw existence, age, producer or marker. Unsupported placement SHALL offer only list and contained saved TXT read-only. Standard retry SHALL require exact contained raw originals. Explicit developer pair mode remains separate.

#### Scenario: Flat neighbour rejection before side effects
- **GIVEN** supported owner D/D.m4a and flat neighbour D/other.m4a
- **WHEN** Application enqueue/start/history, Recorder, Platform runner or Worker recording mode is called for other
- **THEN** it rejects before capture creation, logs, durable writes, preparation or pipeline execution
- **AND** the owner retains full functions; a standard capture can start before raw exists

#### Scenario: Unsupported entry remains unchanged
- **GIVEN** a flat entry with precise root descriptive metadata and optional TXT
- **WHEN** raw appears or processing, editing, playback/export, context or metadata mutation is attempted
- **THEN** those operations are denied; root metadata remains at the exact read path and unchanged
- **AND** discovery performs no writes or migration

### Requirement: Active detector-free dependency closure

The shipped worker and its executable dependency closure SHALL contain no obsolete standalone speech detector implementation, target, model specification or download entry point. Vendor adaptations SHALL retain applicable licenses and reproducible provenance.

#### Scenario: Inspect shipped model closure
- **WHEN** the release worker is built from the task source and the structured package graph and linked model code are inspected
- **THEN** the direct and transitive obsolete detector implementations and their obsolete tests/patches are absent; required Nemotron/GigaAM/Parakeet functionality remains buildable
- **AND** the existing model/window/timeline, result publication and cancellation regressions pass

### Requirement: Optional isolated voice embedding capability
Swift worker SHALL поддерживать версионированное извлечение признаков одной записи
без записи edits/каталога и без перезапуска ASR. MLX/model ownership SHALL оставаться
в Pipeline/Worker; App/CLI/Core/Application SHALL не импортировать MLX.
Задания SHALL использовать общий Application исполнитель тяжёлой работы.

#### Scenario: Независимое извлечение
- **WHEN** переданы валидные source/result snapshot и интервалы
- **THEN** worker выдаёт конечные нормированные векторы, PCM fingerprints и embeddingSpaceID
- **AND** читает ограниченные окна, не декодирует всю встречу в память и не пишет пользовательские данные

#### Scenario: Отмена или несовместимый протокол
- **WHEN** запрос отменён, нарушена схема/containment либо версия capability неизвестна
- **THEN** задание завершается явной ошибкой/отменой без fallback source/runtime
- **AND** запись, чужая транскрибация и ручное сохранение имён не прерываются

#### Scenario: Новый результат той же записи
- **WHEN** после ASR для записи поставлено автоназначение
- **THEN** общий исполнитель отличает voice job от ASR той же записи по виду и resultID
- **AND** isProcessing ASR и история не получают фиктивный результат voice job

### Requirement: Explicit optional voice model preparation
Voice-модель SHALL иметь закреплённые revision/SHA-256/frontend/policy и отдельное
проверяемое состояние готовности. Включение функции/просмотр SHALL не скачивать
её; базовая транскрибация SHALL работать без неё. После явной подготовки voice
inference SHALL работать offline. Распространение весов SHALL требовать разрешения
лицензионного расхождения PoC и включения notices.

#### Scenario: Модель отсутствует или повреждена
- **WHEN** запрошено voice extraction без корректных локальных весов
- **THEN** показана причина и явный путь подготовки в «Голосах»
- **AND** ASR готовность не заменена ошибкой необязательной voice-модели, сеть сама не используется

#### Scenario: Подготовленная модель offline
- **WHEN** voice job выполняется без сети после подготовки
- **THEN** используются только проверенные закреплённые локальные assets и bundled Metal resources
- **AND** отмена не удаляет каталог профилей и shared caches

### Requirement: Multilingual-v2 local recognition

Worker SHALL выполнять Multilingual-v2 с Zapformer и RNN-T e2e в Swift/MLX. Этот режим SHALL использовать Nemotron, общую сетку окон и правила владения перекрытиями. Адаптер SHALL сохранять разметку слов Multilingual-v2, переносить её на общую шкалу записи и проверять конечность, порядок и границы.

#### Scenario: Delayed punctuation after a spoken word

- **GIVEN** декодер добавил к слову знак препинания после паузы более 0.5 с с момента последнего текстового токена
- **WHEN** worker определяет границы слова
- **THEN** знак сохраняется в тексте, а его поздний кадр не продлевает слово
- **AND** близкая пунктуация и поздняя произнесённая часть слова сохраняют своё время

#### Scenario: Recognize two tracks with Multilingual-v2

- **GIVEN** подготовлены Nemotron и Multilingual-v2 ru-en
- **WHEN** выбранный режим запускается без сети
- **THEN** worker обрабатывает обе дорожки с ru-en, публикует слова с таймкодами и сохраняет общий baseline
- **AND** GigaAM v3 и Parakeet не требуются и не загружаются, код Python не исполняется

#### Scenario: Selected graph is incompatible

- **GIVEN** локальные файлы графа повреждены или несовместимы с поставляемым MLX runtime
- **WHEN** выполняется проверка или worker пытается загрузить этот режим
- **THEN** ошибка относится к Multilingual-v2 ru-en, готовность или успешная новая публикация не объявляется

### Requirement: Offline eDIAR recognition pipeline

Пресет `gigaam-multilingual-v2-ru-en-ediar` («GigaAM Multilingual-v2 ru-en + WeSpeaker») SHALL использовать закреплённый ASR Multilingual‑v2 ru-en и сегментный `Nemotron + WeSpeaker` в отдельном Swift worker. Application SHALL фиксировать пресет до подготовки аудио. Worker SHALL брать ту же recognition-дорожку для диаризации и ASR, включая результат AEC. Число голосов SHALL выводиться из аудио без границы по календарю.

#### Scenario: Select eDIAR for a retry

- **GIVEN** обрабатывается запись с пресетом Multilingual-v2 ru-en и Nemotron
- **WHEN** пользователь выбирает «GigaAM Multilingual-v2 ru-en + WeSpeaker» (`gigaam-multilingual-v2-ru-en-ediar`) и после завершения явно запускает повтор
- **THEN** активное задание завершает прежний маршрут, повтор получает новый ID и фиксирует `Nemotron + WeSpeaker`
- **AND** оба задания используют один ASR-профиль Multilingual‑v2 ru-en и штатный порядок назначения слов и публикации

#### Scenario: Independent sources with overlap and a guest

- **GIVEN** системная дорожка содержит девять групп, голос гостя вне списка приглашённых и перекрытие, а микрофон содержит другие голоса
- **WHEN** worker выполняет `Nemotron + WeSpeaker` и назначает голоса словам
- **THEN** метки и число голосов отражают независимые результаты по источникам, исходная абсолютная шкала и интервалы перекрытий сохранены
- **AND** календарный список и отсутствие календаря дают одинаковые интервалы на том же аудио

#### Scenario: Local execution and model lifetime

- **GIVEN** подготовлены все обязательные локальные модели
- **WHEN** worker обрабатывает оба источника при недоступной сети
- **THEN** он завершает диаризацию в Swift/MLX, переиспользует веса внутри каждого этапа с изоляцией источников и освобождает модели диаризации до ASR
- **AND** чтение аудио и расчёт RMS ограничены рабочим блоком, а кластеризация работает на уровне целых реплик всей дорожки

### Requirement: eDIAR window selection and failure isolation

Worker SHALL подавать интервалы `Nemotron + WeSpeaker` в общий gate окон 25/24 и в действующую логику назначения голоса. Gate SHALL допускать все исходные окна источника при пустых или недоступных интервалах. Ошибка исполнения SHALL быть локальной для источника. Отмена SHALL проходить через общий механизм отмены задания.

#### Scenario: Original windows and clean identity samples

- **GIVEN** диаризатор пресета `+ WeSpeaker` вернул валидные интервалы с перекрытием
- **WHEN** worker выбирает ASR-окна, назначает слова и формирует доступные сигналы качества
- **THEN** строгое пересечение с речью допускает целое окно на исходной шкале, а интервалы речи и перекрытий доступны существующему отбору чистых подокон
- **AND** при включённых автоименах действующий WeSpeaker worker извлекает признаки из подокон прежним способом, применяет совместимые профили и сохраняет ручной приоритет

#### Scenario: Runtime failure and silence

- **GIVEN** модели прошли подготовку и один источник завершился ошибкой диаризации
- **WHEN** worker рассчитывает план окон для обоих источников
- **THEN** он допускает все окна сбойного источника с предупреждением для него и использует собственные интервалы второго
- **AND** успешно подтверждённое отсутствие речи допускает все окна с числом голосов 0, а сбой с неполной разметкой сохраняет неизвестное число

#### Scenario: Cancel during diarization

- **WHEN** обработка отменена во время выдачи вероятностей, извлечения признаков или кластеризации
- **THEN** worker завершает отменённое задание штатным путём без публикации неполного результата

### Requirement: Retire the experimental Community-1 preset

The application and worker SHALL expose four recognition presets and SHALL preserve the provenance of existing transcripts.

#### Scenario: Open a local beta library

- **GIVEN** a local beta saved a transcript with Community-1 diarization
- **WHEN** the user opens that transcript after updating
- **THEN** the document retains its original diarization model

#### Scenario: Explicit worker selection

- **WHEN** a caller supplies the retired preset identifier to the worker
- **THEN** the worker rejects it and its help lists only the supported presets

### Requirement: Silence-safe WeSpeaker segment extraction for eDIAR

Для пресета `gigaam-multilingual-v2-ru-en-ediar` worker SHALL выполнять один проход `Nemotron` (`corePosteriors80ms`) и извлекать `WeSpeaker ResNet34-LM` только по сегментам речи (без плотного ResNet-прохода по тишине), масштабируя мощность в новом режиме на `0.25` до пола `1e-10`, маскируя цифровую тишину в CMN и отсекая пики адаптивным RMS; `VoiceEmbeddingWorker` SHALL сохранять прежний путь и `embeddingSpaceID`.

#### Scenario: Digital silence from Core Audio Tap or DTX does not collapse speakers

- **GIVEN** на входе источника присутствует 40% и более точных нулевых семплов (цифровая тишина DTX / мьюта / Tap) и несколько разных голосов, в том числе тихих около порога `1e-10`
- **WHEN** worker извлекает сегментные признаки WeSpeaker с `maskDigitalSilence = true` (`×0.25` мощности до `1e-10` и маскирование тишины в CMN) и выполняет кластеризацию целых реплик
- **THEN** кадры цифровой тишины исключаются из расчёта среднего CMN, mel-признаки совпадают с Python-эталоном в заданном допуске и не смещают спектральные признаки речи
- **AND** отличные по голосу участники разделяются в отдельные кластеры без ложного схлопывания

#### Scenario: Adaptive RMS floor rejects silence spikes without dropping quiet microphones

- **GIVEN** дорожка с нормальной громкостью (`p90_rms ~ 0.10`, ложный спайк тишины `-64 dBFS` с `rms < 0.001`) и отдельная тихая гарнитурная дорожка уровня `-47..-55 dBFS` (где живые сегменты имеют `rms ~ 0.0015..0.003`)
- **WHEN** вычисляется адаптивный порог `min(0.001, max(1e-4, 0.02 * p90_rms))` для фильтрации сольных подокон и overflow-кандидатов
- **THEN** ложный пик тишины на обычной дорожке отфильтровывается и не создаёт лишнего спикера, а живые реплики на тихом микрофоне сохраняют опорные эмбеддинги

#### Scenario: Voice identification embedding space stays bit-compatible

- **GIVEN** подготовлены общие веса `voice/model.safetensors` и существующий каталог `VoiceProfiles`
- **WHEN** автоимена вызывают `VoiceEmbeddingWorker` после завершения диаризации на том же PCM
- **THEN** `VoiceEmbeddingWorker` использует прежний путь `MelFeatureExtractor` (`maskDigitalSilence = false`, без новой компенсации `0.25` и новых проверок длины `< 400`), выдаёт побитово прежний эмбеддинг и сохраняет `embeddingSpaceID` без миграции профилей

### Requirement: Whole-turn agglomerative clustering and >8 overflow rescue

Кластеризация SHALL работать на уровне целых реплик (без разрезания сольных участков по слотам Nemotron), удерживать односпикерную дорожку (`core_slots <= 1`, `core p10 >= 0.35`), поглощать одиночный осколок `< 3.0 с` в том же слоте с `cos >= 0.28`, разделять `>8` голосов с overflow (`max < 0.50 & sum >= 0.55`) и редких гостей (`>= 2.0 с`) без 15%-порога слота, применять пороги периферии (`0.50 / 0.35`) и `120.0 с` fallback cap.

#### Scenario: Saturated >8-speaker meeting rescues overflow speech and separates rare guests

- **GIVEN** в одной дорожке активно более восьми говорящих, все восемь слотов Nemotron насыщены, часть речи размыта между слотами (`max < 0.50`, `sum >= 0.55`), и присутствует редкий участник с чистой речью от `2.0 с` (менее 15% кадров слота)
- **WHEN** кластеризатор строит реплики, перехватывает `>8` overflow-участки на виртуальный слот и объединяет ядро по UPGMA с последующей проверкой кросс-слотовых и локальных слияний
- **THEN** overflow-участки атрибутируются к верному голосу по эмбеддингу или ближайшему речевому контексту, редкий участник не отбрасывается порогом доли слота, а fallback в тот же физический слот ограничен расстоянием `120.0 с`
- **AND** интервалы сохраняют абсолютные временные метки и одновременную речь разных спикеров без ограничения 8 голосами и без внутрифразовых разрезов на сольных участках физических слотов

#### Scenario: Single-speaker track stays unified

- **GIVEN** все базовые (`>= 2.0 с`) реплики дорожки принадлежат не более чем одному физическому слоту Nemotron (`core_slots <= 1`, пустые всплески слотов без core-реплик игнорируются) и 10-й процентиль попарного косинусного сходства базовых реплик не ниже `0.35` (или базовых реплик меньше четырёх)
- **WHEN** запускается кластеризация дорожки
- **THEN** срабатывает защита односпикерной записи и все реплики источника объединяются в один кластер `speaker = 0`

#### Scenario: Same-slot short singleton outlier is absorbed without losing distinct rare voices

- **GIVEN** на многослотовой дорожке одиночный кластер (`n_core == 1`, `< 3.0 с`) разделяет доминирующий физический слот с крупным кластером (`>= 4.0 с`) при сходстве центроидов `>= 0.28` и одновременно присутствует редкий другой голос с `cos < 0.28`
- **WHEN** выполняется этап поглощения мелких кластеров
- **THEN** одиночный осколок с `cos >= 0.28` поглощается в крупный кластер того же слота, а отдельный голос с `cos < 0.28` сохраняется как самостоятельный спикер

#### Scenario: Short peripheral turns require confidence before overriding their Nemotron slot

- **GIVEN** периферийная реплика имеет чистую длительность менее `0.96 с` и косинусное сходство `0.41` к чужому кластеру при наличии активного собственного слота Nemotron в пределах окна fallback
- **WHEN** выполняется этап назначения периферийных реплик
- **THEN** при пороге `< 0.96 с` равном `0.50` реплика не переносится в чужой кластер по шумному сходству и наследует кластер ближайшей уверенной реплики своего слота

#### Scenario: Overlapping turns with identical assigned speaker stay valid

- **GIVEN** две одновременные реплики с пересечением более 3 кадров (`> 0.24 с`) получают одну и ту же твёрдую метку кластера (`1-hot`)
- **WHEN** формируются итоговые интервалы диаризации и маска `PipelineRunner.voiceIntervals`
- **THEN** переназначение по второму недостижимому score не выполняется, интервалы обеих реплик сохраняются с этим спикером, а `voiceIntervals` не регистрирует ложное перекрытие разных голосов

### Requirement: Turn-clustered diarization lifecycle, failure isolation and dead-code removal

Worker SHALL выполнять этап последовательно (`Nemotron → выгрузка → WeSpeaker → выгрузка → ASR`) с изоляцией `host`/`remote` и отменой. Тишина SHALL давать `0` голосов, короткая речь без подокон — бинаризованный Nemotron, overflow-речь без ядра — интервалы overflow, а невалидный вход или потеря активного хвоста — локальный сбой с допуском 25/24 окон. Весь dead code `KyuDan1/eDIAR`, `EMeans.swift` и `ediar-mel80.f32` SHALL быть удалён.

#### Scenario: Confirmed silence, short speech, overflow-only and invalid inputs have distinct outcomes

- **GIVEN** независимые входы: (a) нулевой или `T == 0` при `partialFramePeak <= 0.4`; (b) `T == 0` при `partialFramePeak > 0.4`; (c) не-конечные значения, вне `[0, 1]` или длина `probabilities` не кратна 8; (d) активная речь `>= 0.50` без подокон WeSpeaker; (e) `T > 0` с пустым итоговым выходом (в т.ч. после клиппинга) при `partialFramePeak > 0.55` или `max >= 0.50`; (f) только `ov_turns` при `core` пустом
- **WHEN** вызывается кластеризатор нового движка и проверка `PipelineRunner`
- **THEN** (a) даёт `[]` (`completed`, `voiceCount = 0`, все окна); (b, c, e) дают локальный сбой источника (`failed`, `voiceCount = nil`, все окна и warning); (d) возвращает бинаризованный Nemotron (`completed`, `voiceCount >= 1`); (f) возвращает `ov_turns` с `speaker = 0` (`completed`, `voiceCount = 1`)

#### Scenario: Cancellation and single-source failure preserve the other source and gate

- **GIVEN** запись с непустыми дорожками `host` и `remote` (каждая не менее `10` активных кадров) обрабатывается новым движком диаризации
- **WHEN** на одном из источников возникает допустимый сбой Nemotron или WeSpeaker либо пользователь отменяет задачу в фазе Nemotron, WeSpeaker (включая расчёт RMS) или кластеризации
- **THEN** при локальном сбое первого источника второй получает чистое состояние и собственные интервалы, а сбойный допускает все окна с предупреждением
- **AND** при отмене обработка завершается штатно через `CancellationError` без публикации неполного результата

#### Scenario: Shipped worker and bundle omit obsolete vendored eDIAR and E-means artifacts

- **WHEN** выполнена штатная и инкрементальная (поверх старого `.build/`) упаковка `./scripts/build-app.sh` и проверены исходники `Sources/`, `Tests/`, `Package.swift`, `Vendor/vendor-manifest.json`, `scripts/check-bundle.sh` и содержимое `.app`
- **THEN** отсутствуют исходники и dead-code символы `KyuDan1/eDIAR` / `EMeans.swift` / `EDIARFeatureExtractor`, устаревшие dense-frame тесты, ресурс `ediar-mel80.f32`, старый ресурсный `.bundle` и каталог `Vendor/LICENSES/ediar/`, при сохранённом `WeSpeakerNetwork.frameFeatures(_:)` и переводе `verifyLocalLoad` на `WeSpeakerNetwork.load(weights:)`
- **AND** негативные проверки в `scripts/check-bundle.sh` подтверждают их отсутствие в `.app`, а `ModelVendorGraphTests` проходит после пересчёта `sha256`/`size` для всех изменённых файлов в `Vendor/vendor-manifest.json`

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
