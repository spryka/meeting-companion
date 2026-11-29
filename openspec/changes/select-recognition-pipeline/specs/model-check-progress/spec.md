## MODIFIED Requirements

### Requirement: Visible local model check progress
The application SHALL show discrete progress while local model assets are checked,
without hiding the current operation inside a collapsed details disclosure. Настройки SHALL показывать компоненты выбранного пайплайна. Состояние готовности, текущий файл, счётчик, подробности и итог SHALL относиться к выбранному ASR-пайплайну и конкретной операции. Форма записи SHALL использовать то же состояние готовности с названием выбранного пайплайна.

#### Scenario: Check a large local asset
- **WHEN** the worker begins checking a required file
- **THEN** it emits and flushes the file name and file count before reading its bytes
- **AND** checksum validation remains enabled and local

#### Scenario: Preparation checks existing files
- **WHEN** preparation first verifies existing model assets
- **THEN** it forwards the same per-file progress instead of silently hashing them

#### Scenario: Settings reports progress and completion
- **WHEN** the owner starts Check
- **THEN** Settings shows checking state and the latest output outside Details
- **AND** completion displays success or failure with details retained

#### Scenario: Queue snapshots arrive during a check
- **GIVEN** the worker has reported a file or completed the check
- **WHEN** the Application service publishes another busy or idle snapshot
- **THEN** the snapshot does not replace progress or the final result with a generic starting message

#### Scenario: Start with a different asset set

- **GIVEN** ранее другой пайплайн отображался как готовый
- **WHEN** приложение запускается или пользователь меняет выбор
- **THEN** готовность подтверждается свежей локальной проверкой текущего набора; до её результата виден статус ожидания или проверки
- **AND** если тяжёлая операция уже выполняется, проверка ожидает доступности; переключение само по себе не скачивает моделей

#### Scenario: Old check finishes after switching back

- **GIVEN** автоматическая проверка была запущена для A
- **WHEN** выбор меняется A → B → A и приходит поздний прогресс или результат первой проверки
- **THEN** прежняя операция не меняет готовность, прогресс или итог текущего выбора

#### Scenario: Check and prepare use the same asset set

- **GIVEN** выбран Multilingual-v2 ru-en, а файлы GigaAM v3 и Parakeet уже есть
- **WHEN** пользователь проверяет или явно скачивает модели
- **THEN** имя недостающего или повреждённого компонента, счётчик и итог относятся к Multilingual-v2 ru-en и общему Nemotron
- **AND** файлы двух других режимов не определяют готовность и не входят в счётчик
