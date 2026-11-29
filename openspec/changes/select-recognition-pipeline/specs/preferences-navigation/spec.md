## MODIFIED Requirements

### Requirement: P04 Transcription settings continuity

В «Транскрибации» SHALL быть один селектор «Пайплайн распознавания» с сохранением выбора между запусками. Варианты: GigaAM v3, GigaAM v3 + Parakeet и GigaAM Multilingual-v2 ru-en. Проверка и скачивание моделей в настройках доступны только здесь и относятся к выбранному режиму. Для каскада показано пояснение о загрузке Parakeet (около 740 МБ), риске неверных замен и сохранении исходного GigaAM. Настройки не требуют Python или uv.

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
- **THEN** включённая галочка даёт GigaAM v3 + Parakeet, выключенная или отсутствующая — GigaAM v3
- **AND** сохранённый корректный выбор имеет приоритет при следующем запуске

#### Scenario: P04.4 Choose a different pipeline during work

- **GIVEN** идёт запись или уже запущено распознавание
- **WHEN** пользователь выбирает другой пайплайн
- **THEN** новый выбор сохранён для будущих запусков, текущая работа продолжается по зафиксированным настройкам
- **AND** скачивание требует отдельной команды; проверка и скачивание соблюдают ограничения операций с моделями

### Requirement: P08 Operation specific locks

Настройки SHALL сохранять индивидуальные блокировки recording, busy, diagnosticRunning, transcriptionJobs и canResetCache. UI SHALL не разрешать опасные изменения и не блокировать тему и чтение данных общей демоблокировкой. Селектор пайплайна SHALL быть доступен при capture, активном задании и ожидании в очереди. Явная проверка, скачивание и сброс SHALL соблюдать текущие ограничения; селектор SHALL быть заблокирован на время этих явных операций.

#### Scenario: P08.1 Busy settings

- **GIVEN** идёт capture или обработка
- **WHEN** открываются настройки
- **THEN** доступность селектора и операций с моделями проверяется отдельно, backend и микрофон не меняются во время capture, ограничения объяснимы

#### Scenario: P08.2 Leave recording level check

- **GIVEN** проверка уровней начата из раздела Запись
- **WHEN** пользователь уходит из раздела/закрывает Settings/скрывает или minimize workspace либо проходит 30 секунд
- **THEN** тот же bounded monitoring останавливается, устаревшие уровни не показаны; остановка проверки не отменяет активный capture

#### Scenario: P08.3 Form monitoring after Settings

- **GIVEN** начальная форма по прежней policy запустила synthetic level monitoring
- **WHEN** Settings открываются поверх неё и затем закрываются
- **THEN** старый monitoring остановлен, закрытие Settings не начинает и не возобновляет новый; поздние levels прежнего owner игнорируются, допустимый явный check остаётся доступным
- **AND** первоначальное открытие новой формы и обычная прежняя visibility policy вне Settings не переписываются

#### Scenario: P08.4 Deferred form action ownership

- **GIVEN** сохранён callback формы start/active stop/short cancel либо другого deferred form action
- **WHEN** до исполнения открываются Settings
- **THEN** callback перепроверяет Settings ownership и не выполняет действие под модалкой; shared capsule/status stop/cancel/mute с правильной session identity остаются допустимыми, stale session по-прежнему отклоняется

#### Scenario: P08.5 User title and live calendar

- **GIVEN** пользователь изменил название в mounted форме и открыл Settings
- **WHEN** automatic boundary/refresh/expiry обновляет выбранную встречу или оставляет запись без встречи
- **THEN** user-owned название сохраняется; actual selected meeting/context и expiry не замораживаются, start проверяет актуальность встречи прежним способом
- **AND** до ручного ввода название может следовать текущей встрече; нет новых persistence keys/draft framework, source-only flags не доказывают mounted native input
