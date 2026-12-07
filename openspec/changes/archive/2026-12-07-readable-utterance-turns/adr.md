# ADR Review Manifest

- Status: completed
- Review date: 2026-12-07

## Review Summary

ADR review completed for this change. Переход к utterance-first группировке реплик по границам предложений, отказ от синтетических маркеров `…`, абзацная группировка заголовков в экспорте/редакторе и одновременная подсветка перекрывающихся реплик полностью укладываются в существующую архитектуру без изменения форматов `result.json` v1 и `edits.json` v2 и без пересечения границ модулей.

## In-Force ADRs Reviewed

- [ADR-0001](../../../adr/0001-preserve-recognition-and-user-edits.md) и [ADR-0004](../../../adr/0004-single-current-transcript.md) (отменяет только правила истории версий из ADR-0001 и ADR-0003) — опубликованные `result.json` и `edits.json` остаются неизменяемыми; новая нарезка абзацев применяется только к новым результатам и retry, а старые документы открываются без записи и без переноса правок между версиями.
- [ADR-0005](../../../adr/0005-standard-recording-layout.md) (отменяет только правило автоповтора для flat-записей из ADR-0004) и [ADR-0012](../../../adr/0012-opt-in-recording-retention.md) (уточняет политику хранения из ADR-0004) — размещение записей, исходников и версий не затрагивается.
- [ADR-0002](../../../adr/0002-isolated-swift-transcription-worker.md), [ADR-0003](../../../adr/0003-separate-application-from-ui.md) и [ADR-0013](../../../adr/0013-coreml-in-isolated-transcription-worker.md) (отменяет только правило однократной загрузки Core ML из ADR-0002) — логика группировки и форматирования живёт в Foundation-only `MeetingCompanionCore` и вызывается из `MeetingTranscriptionPipeline` / `MeetingCompanionApp` без смешения слоёв.
- [ADR-0006](../../../adr/0006-independent-workspace-and-recording-overlay.md), [ADR-0007](../../../adr/0007-workspace-settings-modal.md) (уточняет повторное использование окна Settings из ADR-0006), [ADR-0008](../../../adr/0008-local-voice-identity-profiles.md) (уточняет состав разделов Settings из ADR-0007) и [ADR-0009](../../../adr/0009-enrol-voices-through-name-edits.md) (уточняет триггеры обучения из ADR-0008) — метаданные `speakerID`, `personID` и `nameOrigin` сохраняются полностью; серии продолжений и экспорт учитывают их границы строго по `TRP02`. (`ADR-0010` и `ADR-0011` имеют статус `proposed`, поэтому не входят в действующие ограничения.)

## New Durable ADRs Created

- None - no major durable architectural decisions were introduced; алгоритм группировки реплик, правила экспорта и одновременная подсветка зафиксированы в delta specs и `design.md` этого изменения.
