# ADR Review Manifest

- Status: completed
- Review date: 2026-11-29

## Review Summary

eDIAR использует существующие нейронные реализации и закреплённые веса внутри Swift/MLX worker. Новый код адаптирует признаки, выдачу вероятностей и кластеризацию offline eDIAR. Порядок загрузки Nemotron → WeSpeaker → ASR сохраняет обработку обоих источников по одной загрузке каждой модели и изолирует их состояние.

## In-Force ADRs Reviewed

- [ADR-0001](../../../adr/0001-preserve-recognition-and-user-edits.md) и [ADR-0004](../../../adr/0004-single-current-transcript.md) — действующие правила публикации, неизменяемость артефактов и отдельные правки применяются к результату eDIAR.
- [ADR-0002](../../../adr/0002-isolated-swift-transcription-worker.md) и [ADR-0003](../../../adr/0003-separate-application-from-ui.md) — библиотека моделей остаётся в Pipeline, Application владеет снимком задания, Platform запускает изолированный Swift worker.
- [ADR-0005](../../../adr/0005-standard-recording-layout.md) и [ADR-0012](../../../adr/0012-opt-in-recording-retention.md) — retry следует правилам владения источниками и проверяет наличие пригодного аудио штатным путём.
- [ADR-0006](../../../adr/0006-independent-workspace-and-recording-overlay.md) и [ADR-0007](../../../adr/0007-workspace-settings-modal.md) — новый выбор входит в существующую модалку и общий снимок состояния формы записи.
- [ADR-0008](../../../adr/0008-local-voice-identity-profiles.md) и [ADR-0009](../../../adr/0009-enrol-voices-through-name-edits.md) — текущие признаки для имён, идентификатор пространства, правила обучения и ручной приоритет используются как прежде. Плотные векторы eDIAR используются внутри кластеризации.
- [ADR-0013](../../../adr/0013-coreml-in-isolated-transcription-worker.md) — исключение для пула Core ML применяется к Community‑1. Выбранный профиль eDIAR работает в MLX с последовательной загрузкой моделей.

[ADR-0010](../../../adr/0010-confirm-existing-speaker-name.md) и [ADR-0011](../../../adr/0011-group-voice-matching-and-clean-subwindows.md) просмотрены как контекст существующего алгоритма автоимён. Статус обоих — `proposed`.

## New Durable ADRs Created

Нового долгосрочного решения нет. Параметры eDIAR и границы эксперимента зафиксированы в [design.md](design.md).
