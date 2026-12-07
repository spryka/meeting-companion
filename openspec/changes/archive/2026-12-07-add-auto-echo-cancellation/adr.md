# ADR Review Manifest

- Status: completed
- Review date: 2026-12-06

## Review Summary

ADR review completed for this change. Автоматический режим эхоподавления («Авто», opt-in) и исправления AEC/микса целиком укладываются в действующую модульную и процессную архитектуру приложения: захват и сохранение оригиналов остаются неизменными, детектор и вызов `meeting-aec` изолированы в `MeetingTranscriptionPipeline`/`MeetingTranscriptionWorker`, микс строится от фактически использованной ASR дорожки при сохранении оригиналов в `raw/`.

## In-Force ADRs Reviewed

- [ADR-0001](../../../adr/0001-preserve-recognition-and-user-edits.md), [ADR-0004](../../../adr/0004-single-current-transcript.md) и [ADR-0005](../../../adr/0005-standard-recording-layout.md) — оригинальные `host_record.wav` и `remote_record.wav` в `raw/` никогда не перезаписываются; `host_aec.wav` и `mix.m4a` изолируются внутри версии `raw/transcripts/<resultID>/`, явный retry может переключать режим `Выкл`/`Авто`/`Вкл`.
- [ADR-0002](../../../adr/0002-isolated-swift-transcription-worker.md), [ADR-0003](../../../adr/0003-separate-application-from-ui.md) и [ADR-0013](../../../adr/0013-coreml-in-isolated-transcription-worker.md) — вся аудиообработка и детектор маршрута выполняются вне `MainActor` внутри worker/pipeline без импорта MLX в App/Application/Platform/CLI.
- [ADR-0007](../../../adr/0007-workspace-settings-modal.md) и [ADR-0008](../../../adr/0008-local-voice-identity-profiles.md) — трёхпозиционная настройка встраивается в раздел «Запись» существующей Settings-модалки; сохранение побитового `host` на чистых участках не искажает голосовой профиль WeSpeaker.
- [ADR-0006](../../../adr/0006-independent-workspace-and-recording-overlay.md), [ADR-0009](../../../adr/0009-enrol-voices-through-name-edits.md) и [ADR-0012](../../../adr/0012-opt-in-recording-retention.md) — соблюдены без изменений. (`ADR-0010` и `ADR-0011` имеют статус `proposed` и данным изменением не затрагиваются.)

## New Durable ADRs Created

- None - no major durable architectural decisions were introduced; алгоритм детекции, режимы `EchoCancellationMode` и исправления `EchoCanceller`/`PipelineRunner` зафиксированы в delta specs и `design.md` этого изменения.
