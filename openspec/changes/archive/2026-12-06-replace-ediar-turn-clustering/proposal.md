## Why

Текущая реализация диаризации в пресете `gigaam-multilingual-v2-ru-en-ediar` (`DiarizationModel.ediar`) деградирует сразу по двум причинам:

1. **Искажение CMN цифровыми нулями:** плотный проход WeSpeaker по 80 мс применяет `log(max(..., 1e-10))` (`-23.03`) и блочный CMN длиной 48 с ко всей дорожке, включая 38–66% точных нулевых кадров от Core Audio Tap / Telemost DTX. Это смещает mel-признаки речи на `+20..+30`, схлопывая разных говорящих (включая разные полы) в 2–3 кластера.
2. **Жёсткая привязка к 8 слотам Nemotron на насыщенных встречах:** даже после маскирования тишины в CMN алгоритм `KyuDan1/eDIAR` + `EMeans` проваливается на встречах с `>8` спикерами (`67.1%` DEV Gold, `78.0%` HOLDOUT Gold, `15` `MidSplits`): его 15%-ный порог внутри слота отбрасывает редких гостей, а при насыщении слотов Nemotron размазывает вероятности ниже `0.50` (`max < 0.50`, `sum >= 0.55`), теряя целые реплики.

## What Changes

- Заменить внутренний движок диаризации пресета `gigaam-multilingual-v2-ru-en-ediar` (`DiarizationModel.ediar`) in-place на нативную Swift/MLX кластеризацию чистых целых реплик (`turn_core_ahc_v4`) поверх одного прохода `Nemotron` и общих весов `WeSpeaker ResNet34-LM` (`voice/model.safetensors`).
- Заменить плотный full-track проход WeSpeaker (работавший в том числе по тишине) на извлечение эмбеддингов из чистых сольных подокон (`>= 0.80 с`, адаптивный порог `rms >= min(0.001, max(1e-4, 0.02 * p90_rms))`) плюс перехват `>8` overflow-речи (`max < 0.50`, `sum >= 0.55`) через `MelFeatureExtractor` с opt-in `maskDigitalSilence = true` (включая компенсацию `×0.25` мощности `vDSP_fft_zrip` до пола `1e-10` и маскирование тишины в CMN); для `VoiceEmbeddingWorker` и `VoiceProfiles` сохранить прежний путь (`maskDigitalSilence = false`) и прежний `embeddingSpaceID`.
- Перевести диагностику `PipelineRunner.verifyLocalLoad` на строгую загрузку `WeSpeakerNetwork.load(weights:)`, сохранив `WeSpeakerNetwork.frameFeatures(_:)` (используется `callAsFunction`).
- Провести полную очистку dead code старого плотного `eDIAR` / `EMeans`: удалить устаревшие Swift-файлы (`EMeans.swift`, плотный `FeatureExtractor.swift`), ресурс `ediar-mel80.f32`, ресурсную секцию в `Package.swift`, неиспользуемые внутренние символы/хелперы (`EDIARFeatureExtractor`, `makeEDIARFeatureExtractor`, `eMeans`, старую плотную сигнатуру `EDIARClustering.fit`), старые dense-frame тесты в `EDIARTests.swift`, все 7 записей `eDIAR`/`Faiss` в `Vendor/vendor-manifest.json` (с пересчётом хешей сохранённых изменённых файлов), каталог `Vendor/LICENSES/ediar/`, упоминания в `Vendor/dependency-licenses.json` / `Vendor/README.md` / `THIRD_PARTY.md`, защитить инкрементальную сборку в `scripts/build-app.sh` от копирования старого resource bundle из `.build/` и добавить негативные проверки в `scripts/check-bundle.sh`.
- Сохранить все 4 UI-пресета, идентификаторы `RecognitionPipeline.multilingualV2RuEnEDIAR` и `DiarizationModel.ediar`, формат `JSON v1`, хранение `edits.json`, независимость `host`/`remote`, отсутствие потолка в 8 голосов и последовательную загрузку моделей.

## Capabilities

### New Capabilities

### Modified Capabilities

- `native-transcription-runtime`: замена алгоритма извлечения признаков и кластеризации пресета `gigaam-multilingual-v2-ru-en-ediar` на silence-safe сегментный WeSpeaker, перехват `>8` overflow-речи, кластеризацию целых реплик (`turn_core_ahc_v4`) и полное удаление dead code и устаревших vendored-артефактов `eDIAR`/`Faiss`.

## Impact

- Наслаивается на незаархивированный change [add-ediar-recognition-pipeline](../add-ediar-recognition-pipeline/proposal.md). Порядок архивации OpenSpec до архивации этого change: закрыть `4.3` и архивировать в последовательности `select-recognition-pipeline` → `add-ediar-recognition-pipeline` → `retire-community1-pipeline`, затем преобразовать дельту `replace-ediar-turn-clustering` в `MODIFIED` полной заменой требования `Offline eDIAR recognition pipeline` (убрав 15%-ный порог внутри слота и сохранив сценарии retry, AEC, изоляции и загрузки моделей + сверив итоговую матрицу четырёх пресетов) и провалидировать `--strict`.
- Затрагивает `Sources/MeetingTranscriptionPipeline/` (`EDIAR/`, `Voice/MelFeatureExtractor.swift`, `PipelineRunner.swift`), `Package.swift`, `Vendor/vendor-manifest.json`, `Vendor/dependency-licenses.json`, `Vendor/LICENSES/ediar/`, `Vendor/README.md`, `THIRD_PARTY.md`, `scripts/check-bundle.sh`, `scripts/build-app.sh`, `Tests/MeetingTranscriptionPipelineTests/EDIARTests.swift`, `Tests/ModelVendorTests/`, `docs/transcription-pipeline.md`, `CHANGELOG.md`.
- Вне области данного change: `MeetingCompanionCore`, `MeetingCompanionApplication`, `MeetingCompanionApp`, `MeetingCompanionCLI`, каталог `VoiceProfiles`, а также будущие улучшения группировки реплик по паузам и перекрытиям `…` (`chronological-transcript` — отдельный последующий change).
