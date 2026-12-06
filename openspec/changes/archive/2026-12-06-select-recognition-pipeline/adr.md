# ADR Review Manifest

- Status: completed
- Review date: 2026-11-28

## Review Summary

Проверка ADR завершена. Новый режим использует текущий изолированный Swift worker и его локальные pinned snapshots. Application владеет очередью и фиксирует пайплайн при переходе задания в активное. Публикация и пользовательские данные следуют действующим контрактам.

## In-Force ADRs Reviewed

- [ADR-0001](../../../adr/0001-preserve-recognition-and-user-edits.md) и [ADR-0004](../../../adr/0004-single-current-transcript.md) — неизменяемый baseline, отдельные edits, единый текущий результат и явный retry. ADR-0004 частично заменяет ADR-0001 и ADR-0003.
- [ADR-0002](../../../adr/0002-isolated-swift-transcription-worker.md) и [ADR-0003](../../../adr/0003-separate-application-from-ui.md) — процессная и модульная границы, владение очередью и одноразовая загрузка модели на этап. Импорт готового графа Zapformer соответствует использованию существующей реализации.
- [ADR-0005](../../../adr/0005-standard-recording-layout.md) и [ADR-0012](../../../adr/0012-opt-in-recording-retention.md) — стандартная папка, точная пара WAV для retry и явно включённый срок хранения. Оба частично заменяют ADR-0004.
- [ADR-0006](../../../adr/0006-independent-workspace-and-recording-overlay.md) и [ADR-0007](../../../adr/0007-workspace-settings-modal.md) — независимый overlay и действующая модалка Settings. ADR-0007 заменяет только выбор presentation для настроек.
- [ADR-0008](../../../adr/0008-local-voice-identity-profiles.md) и [ADR-0009](../../../adr/0009-enrol-voices-through-name-edits.md) — отдельная модель и состояние голосовых профилей. ADR-0008 уточняет состав Settings, ADR-0009 частично заменяет политику обучения ADR-0008. ASR-готовность не зависит от WeSpeaker.

ADR-0010 и ADR-0011 имеют статус proposed. Действующие решения предъявляют требования к границам модуля, готовности и сохранению данных для всех трёх режимов.

## New Durable ADRs Created

Новых архитектурных решений уровня репозитория нет. Фиксация выбора, UI и третий профиль определены в требованиях и дизайне этого изменения.
