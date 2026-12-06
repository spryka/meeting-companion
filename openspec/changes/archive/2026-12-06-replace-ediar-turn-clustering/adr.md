# ADR Review Manifest

- Status: completed
- Review date: 2026-12-05

## Review Summary

ADR review completed for `replace-ediar-turn-clustering`. Замена плотного `eDIAR` и `EMeans` на сегментную silence-safe диаризацию целых реплик (`turn_core_ahc_v4`) полностью укладывается в действующую архитектуру без новых корневых ADR: все изменения остаются внутри `MeetingTranscriptionPipeline` (удаляются временные вендорные модули плотного `KyuDan1/eDIAR`, добавляется opt-in маскирование цифровой тишины в `MelFeatureExtractor` и чистая нативная кластеризация на Swift/`Accelerate`), без изменения границ модулей, протоколов worker, формата `JSON v1`, `edits.json` и пространства профилей `VoiceProfiles`.

## In-Force ADRs Reviewed

Граф замещений по всем 13 записям в `adr/` (`0001..0013`; в силе `accepted`: `0001–0009, 0012, 0013`; статус `proposed` без действия: `0010, 0011`):

- [ADR-0001](../../../adr/0001-preserve-recognition-and-user-edits.md) *(accepted, частично замещён ADR-0004)* и [ADR-0004](../../../adr/0004-single-current-transcript.md) *(accepted, частично замещён ADR-0005 и ADR-0012)* — единый текущий результат, неизменяемость прошлых версий и раздельное хранение `edits.json` сохраняются; повторная обработка с новым движком создаёт новый `resultID`.
- [ADR-0002](../../../adr/0002-isolated-swift-transcription-worker.md) *(accepted, частично замещён ADR-0013 для Core ML)* — MLX, `Nemotron` и `WeSpeaker` остаются изолированными в `MeetingTranscriptionPipeline` / `MeetingTranscriptionWorker`; на каждом этапе выполняется **одна загрузка модели на обе дорожки за этап** с последовательным циклом `Nemotron → выгрузка → WeSpeaker → выгрузка → ASR`.
- [ADR-0003](../../../adr/0003-separate-application-from-ui.md) *(accepted, частично замещён ADR-0004)* — `MeetingCompanionApplication` и UI/CLI не затрагиваются и не импортируют MLX или детали кластеризации.
- [ADR-0005](../../../adr/0005-standard-recording-layout.md) *(accepted)* и [ADR-0012](../../../adr/0012-opt-in-recording-retention.md) *(accepted)* — владение канонической папкой записи и правила ретеншна `raw/` сохраняются без изменений.
- [ADR-0006](../../../adr/0006-independent-workspace-and-recording-overlay.md) *(accepted, частично замещён ADR-0007)* и [ADR-0007](../../../adr/0007-workspace-settings-modal.md) *(accepted, частично замещён ADR-0008)* — селектор настроек и оверлей записи не меняются.
- [ADR-0008](../../../adr/0008-local-voice-identity-profiles.md) *(accepted, частично замещён ADR-0009)* и [ADR-0009](../../../adr/0009-enrol-voices-through-name-edits.md) *(accepted)* — `VoiceEmbeddingWorker` сохраняет прежний вызов `MelFeatureExtractor` без маскирования тишины и прежний `embeddingSpaceID`; сохранённые профили и ручной приоритет имён не мигрируют и не ломаются.
- [ADR-0013](../../../adr/0013-coreml-in-isolated-transcription-worker.md) *(accepted)* — разрешает ограниченный пул экземпляров для профиля Core ML (поводом для решения был Community-1); обновлённый MLX-пресет `eDIAR` работает с последовательной одиночной загрузкой моделей и освобождением памяти между фазами.

Контекст непротиворечия (`status: proposed`, ещё не приняты): [ADR-0010](../../../adr/0010-confirm-existing-speaker-name.md) и [ADR-0011](../../../adr/0011-group-voice-matching-and-clean-subwindows.md) продолжают опираться на интервалы речи/перекрытий из `PipelineRunner.voiceIntervals` и неизменённый `VoiceEmbeddingWorker`.

## New Durable ADRs Created

- None - no major durable architectural decisions were introduced. Внутренний алгоритм сегментации, пороги кластеризации и план удаления временных вендорных файлов зафиксированы в [design.md](design.md).
