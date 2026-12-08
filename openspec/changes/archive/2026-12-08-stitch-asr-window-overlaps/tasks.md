## 1. Спецификации и ADR

- [x] 1.1 Оформить `proposal.md`, `specs/native-transcription-runtime/spec.md`, `design.md`, `adr.md` и `tasks.md` для change `stitch-asr-window-overlaps`
- [x] 1.2 Проверить спецификацию командой `openspec validate stitch-asr-window-overlaps --strict`

## 2. Регрессионные тесты (TDD)

- [x] 2.1 Выделить базовый контракт `RecognizedWindow`, `assembleWindow(_:start:end:)`, `placeWindow(_:start:end:)` и заглушку `stitchWindows(_:)` с прежним правилом `ownsWordStart`
- [x] 2.2 Добавить синтетические тесты `Tests/MeetingTranscriptionPipelineTests/WindowStitchingTests.swift` для 1–3-словных дублей, ложной капитализации/пунктуации, краевых обрывов, легитимных повторов, всех трёх путей ASR (`Multilingual-v2`, `GigaAM v3`, `Parakeet`), монотонности `start` и пропусков маской диаризации
- [x] 2.3 Запустить `swift test --filter WindowStitchingTests` и подтвердить ожидаемое падение на прежней обрезке окон

## 3. Реализация склейки перекрытий

- [x] 3.1 Реализовать `PipelineLogic.stitchWindows(_:)` (текстово-временной якорь, merge регистра/пунктуации стыкового слова, префиксный fallback, midpoint fallback, монотонность таймингов) в `Sources/MeetingTranscriptionPipeline/PipelineLogic.swift`
- [x] 3.2 Перевести все три пути ASR в `Sources/MeetingTranscriptionPipeline/PipelineRunner.swift` (`Multilingual-v2`, `GigaAM v3`, `Parakeet`) на сбор `RecognizedWindow` и вызов `PipelineLogic.stitchWindows(_:)`
- [x] 3.3 Подтвердить прохождение `WindowStitchingTests` и всех существующих тестов `MeetingTranscriptionPipelineTests` (включая `CascadeParityTests`, `NemotronGateTests`, `MultilingualTimingTests`)

## 4. Документация и проверка

- [x] 4.1 Обновить описание склейки окон в `docs/transcription-pipeline.md` и добавить запись в `CHANGELOG.md` под `[Unreleased]`
- [x] 4.2 Прогнать полную валидацию: `openspec validate stitch-asr-window-overlaps --strict`, `swift build -c release`, `swift test`, `bash scripts/check-module-boundaries.sh`, `swift skills/local-audio-transcriber/scripts/find-recording.swift --self-test`
- [x] 4.3 Проверить склейку на контрольной записи во временной папке `/tmp` для `Multilingual-v2` и `GigaAM v3 + Parakeet` без внесения артефактов в репозиторий
- [x] 4.4 Исправить замечания код-ревью по отбору несопоставленных слов и шума вокруг якоря, совпадениям с разрывом, пустым окнам, обрезанным префиксам, знакам и разделителям чисел, кавычкам и пунктуации. Проверить фикстуры кадров GigaAM и различения «мой» / «мои». Повторно пройти проверки и ревью.
