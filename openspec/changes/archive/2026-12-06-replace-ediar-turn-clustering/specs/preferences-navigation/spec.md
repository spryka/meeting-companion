## MODIFIED Requirements

### Requirement: P04 Transcription settings continuity

Раздел «Транскрибация» SHALL показывать один селектор «Пайплайн распознавания» с вариантами «GigaAM v3», «GigaAM v3 + Parakeet», «GigaAM Multilingual-v2 ru-en» и «GigaAM Multilingual-v2 ru-en + WeSpeaker» (прежний ID `gigaam-multilingual-v2-ru-en-ediar`). Выбор SHALL сохраняться между запусками; состояние и подготовка SHALL относиться к текущему выбору и выполняться нативным worker.

#### Scenario: P04.1 Prepare and fail

- **GIVEN** модели не готовы
- **WHEN** пользователь запускает подготовку
- **THEN** показан фактический прогресс или ошибка, успех не определяется таймером, допустим повтор, offline-работа после подготовки сохраняется

#### Scenario: P04.2 Check progress survives snapshots

- **GIVEN** запущена локальная проверка готовых native моделей
- **WHEN** приходят file/count progress, затем terminal result и новый queue snapshot
- **THEN** latest progress и success/failure summary видны вне Details и не заменены generic starting; checksum validation остаётся локальной, подробный журнал доступен

#### Scenario: P04.3 Migrate the selection

- **GIVEN** новая настройка ещё отсутствует
- **WHEN** приложение читает прежнюю настройку Parakeet
- **THEN** включённая галочка даёт GigaAM v3 + Parakeet, выключённая или отсутствующая — GigaAM v3
- **AND** сохранённый корректный выбор имеет приоритет при следующем запуске

#### Scenario: P04.4 Choose a different pipeline during work

- **GIVEN** идёт запись или уже запущено распознавание
- **WHEN** пользователь выбирает другой пайплайн
- **THEN** новый выбор сохранён для будущих запусков, текущая работа продолжается по зафиксированным настройкам
- **AND** скачивание требует отдельной команды; проверка и скачивание соблюдают ограничения операций с моделями

#### Scenario: Explain the optional Parakeet cascade

- **WHEN** пользователь выбирает GigaAM v3 + Parakeet
- **THEN** доступно пояснение о размере загрузки Parakeet (около 740 МБ), риске неверных замен и сохранении исходного GigaAM
- **AND** проверка и подготовка используют штатный нативный маршрут

#### Scenario: Opt in to eDIAR

- **GIVEN** сохранён другой активный пресет
- **WHEN** приложение обновляется с поддержкой расширенной диаризации
- **THEN** сохранённый выбор продолжает действовать, а «GigaAM Multilingual-v2 ru-en + WeSpeaker» (`gigaam-multilingual-v2-ru-en-ediar`) доступен для явного выбора
- **AND** после выбора перезапуск восстанавливает этот пресет, форма записи показывает его название и готовность
