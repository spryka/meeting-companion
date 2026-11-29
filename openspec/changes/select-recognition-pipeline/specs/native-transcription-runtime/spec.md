## MODIFIED Requirements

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

### Requirement: Model-scoped lifetime and independent source state

Worker SHALL выполнять Nemotron с отбором окон → выбранный GigaAM → Parakeet только для режима GigaAM v3 + Parakeet,
последовательно обрабатывая host и remote одной загруженной моделью на этапе.
Worker SHALL создавать чистое inference state для каждого источника, сохранять
раздельные метки голосов и освобождать модель/state/tensors до следующей модели.
Исходный GigaAM с назначенными спикерами SHALL сохраняться в staging до Parakeet.

#### Scenario: One load per enabled model
- **GIVEN** две непустые дорожки и выбран один из трёх пайплайнов
- **WHEN** запись успешно обработана
- **THEN** каждая нужная модель загружена один раз, две загрузки в GigaAM v3 и Multilingual-v2 ru-en, три в GigaAM v3 + Parakeet, без дополнительной модели определения речи
- **AND** отключённый Parakeet не загружается, inference разных источников не выполняется одновременно

#### Scenario: Source state isolation
- **WHEN** источники обработаны одной моделью в прямом и обратном порядке
- **THEN** каждый источник получает чистое inference state независимо от порядка обработки
- **AND** история голосов, интервалы gate и decoder state другой дорожки не влияют на результат

#### Scenario: Failure before the second source
- **WHEN** inference первого источника завершается допустимым для продолжения сбоем Nemotron или Parakeet
- **THEN** warning/fallback привязаны к затронутому источнику, второй получает чистое состояние
- **AND** исходный GigaAM сохранён при сбое Parakeet, fatal ASR не публикует успешную версию

### Requirement: Explicit preparation and offline inference

Система SHALL скачивать только веса pinned manifest при явной подготовке,
проверять immutable revision, файлы и SHA-256 и публиковать snapshot атомарно.
Inference SHALL использовать local directory API без сетевых запросов.

#### Scenario: Empty isolated cache
- **GIVEN** app-owned cache пуст и Python/uv отсутствуют
- **WHEN** пользователь выполняет подготовку
- **THEN** скачиваются нужные snapshots и диагностика подтверждает strict local load всех выбранных моделей
- **AND** не устанавливаются interpreter и Python packages

#### Scenario: Offline run
- **GIVEN** snapshots подготовлены и сеть для test process недоступна
- **WHEN** выполняются диагностика и полная обработка для каждого из трёх пайплайнов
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
- **WHEN** выполняются проверка и явная подготовка для каждого из трёх пайплайнов
- **THEN** manifest, file counts и запросы загрузки содержат только общий Nemotron и ASR выбранного пайплайна, плюс Parakeet исключительно для режима GigaAM v3 + Parakeet
- **AND** посторонние ранее сохранённые файлы не читаются, не скачиваются и не удаляются

### Requirement: Pinned product inference profile

Worker SHALL использовать pinned profile из design: GigaAM v3 F16 weights с F32
FFT frontend/activations, Nemotron исходного BF16 checkpoint и
необязательный Parakeet Q8/group64 с F16 waveform/dense. GigaAM v3 SHALL не
расширять весь weight cache в F32. Multilingual-v2 ru-en SHALL иметь отдельный
pinned профиль модели и совместимого с runtime графа. Артефакт SHALL фиксировать
языковую подсказку ru-en и голову e2e.

#### Scenario: No silent precision change
- **WHEN** готовится или загружается профиль worker
- **THEN** revisions, hashes, branches, quantization и dtype проверяются строго, без скрытого cast всего cache или смены checkpoint
- **AND** режим с F16 weights не объявляется полностью F16 inference, память не уменьшается за счёт изменения результатов или отключения выбранного Parakeet
- **AND** stored dtype, effective compute/promotion, frontend assets и patches записаны раздельно; Parakeet waveform приводится к F16 до frontend
- **AND** GigaAM selection через public API сохраняет score, blank и первый максимум при равных scores

### Requirement: GigaAM emission timing compatibility

Адаптер GigaAM v3 SHALL сохранять token IDs/pieces и emission frames,
собирать слова по прежним границам subword, считать конец как last emission+0.1 с
с clamp по окну и проверять finite/order/bounds.

#### Scenario: Multiple emissions and punctuation
- **WHEN** в одном кадре выданы несколько токенов и пунктуация продолжает слово
- **THEN** порядок, текст и временные границы совпадают с прежней сборкой слов
- **AND** native default word end в один encoder frame не меняет контракт

#### Scenario: Invalid model timings
- **WHEN** модель возвращает non-finite, unordered или out-of-window timings
- **THEN** результаты не публикуются как корректное распознавание и исходники сохраняются

## ADDED Requirements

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
