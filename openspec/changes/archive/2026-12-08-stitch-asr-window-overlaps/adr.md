# ADR Review Manifest

- Status: completed
- Review date: 2026-12-08

## Review Summary

ADR review completed for this change. Переход к склейке перекрытий соседних 25-секундных ASR-окон по текстово-временному якорю остаётся локальным для этапа распознавания в `MeetingTranscriptionPipeline`, не меняет форматы `result.json` v1 и `edits.json` v2, не затрагивает сетку окон 25/24, маску диаризации, границы SwiftPM-модулей и изоляцию MLX в worker.

## In-Force ADRs Reviewed

- [ADR-0001](../../../../adr/0001-preserve-recognition-and-user-edits.md), [ADR-0004](../../../../adr/0004-single-current-transcript.md), [ADR-0005](../../../../adr/0005-standard-recording-layout.md), [ADR-0012](../../../../adr/0012-opt-in-recording-retention.md) — опубликованные `result.json`, `edits.json`, текущее размещение и политика хранения записей не изменяются; новая склейка применяется только к новым результатам и явному повторному распознаванию.
- [ADR-0002](../../../../adr/0002-isolated-swift-transcription-worker.md), [ADR-0003](../../../../adr/0003-separate-application-from-ui.md), [ADR-0013](../../../../adr/0013-coreml-in-isolated-transcription-worker.md) — логика склейки живёт внутри `MeetingTranscriptionPipeline`, не меняет процессную границу worker, число загрузок моделей и зависимости Core/Application/Platform/App.
- [ADR-0006](../../../../adr/0006-independent-workspace-and-recording-overlay.md), [ADR-0007](../../../../adr/0007-workspace-settings-modal.md), [ADR-0008](../../../../adr/0008-local-voice-identity-profiles.md), [ADR-0009](../../../../adr/0009-enrol-voices-through-name-edits.md) — UI, настройки, контракты голосовых профилей и ручного редактирования не затрагиваются. (`ADR-0010` и `ADR-0011` имеют статус `proposed` и не входят в действующие ограничения.)

## New Durable ADRs Created

- None - no major durable architectural decisions were introduced; алгоритм склейки перекрытий ASR-окон зафиксирован в delta specs и `design.md` этого изменения.
