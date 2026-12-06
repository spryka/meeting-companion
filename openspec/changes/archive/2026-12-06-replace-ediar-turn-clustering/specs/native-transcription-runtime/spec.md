## MODIFIED Requirements

### Requirement: Offline eDIAR recognition pipeline

Пресет `gigaam-multilingual-v2-ru-en-ediar` («GigaAM Multilingual-v2 ru-en + WeSpeaker») SHALL использовать закреплённый ASR Multilingual‑v2 ru-en и сегментный `Nemotron + WeSpeaker` в отдельном Swift worker. Application SHALL фиксировать пресет до подготовки аудио. Worker SHALL брать ту же recognition-дорожку для диаризации и ASR, включая результат AEC. Число голосов SHALL выводиться из аудио без границы по календарю.

#### Scenario: Select eDIAR for a retry

- **GIVEN** обрабатывается запись с пресетом Multilingual-v2 ru-en и Nemotron
- **WHEN** пользователь выбирает «GigaAM Multilingual-v2 ru-en + WeSpeaker» (`gigaam-multilingual-v2-ru-en-ediar`) и после завершения явно запускает повтор
- **THEN** активное задание завершает выбранный ранее маршрут, повтор получает новый ID и фиксирует `Nemotron + WeSpeaker`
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

## ADDED Requirements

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
