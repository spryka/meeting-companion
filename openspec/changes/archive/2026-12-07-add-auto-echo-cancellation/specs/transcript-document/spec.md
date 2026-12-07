## ADDED Requirements

### Requirement: Echo cancellation mode provenance

Новые публикации `result.json` v1 SHALL записывать поле `aec.mode` (`off | auto | on`), соблюдая полную таблицу согласованности `(mode, requested, outcome)`: `off` допускает только `(false, disabled)`, а `auto` и `on` допускают только `requested = true` с `outcome` из `{applied, bypassed, failed}`. Декодер `TranscriptDocument` SHALL отклонять противоречивые тройки с `LoadError.malformed`, а старые документы v1 без `aec.mode` SHALL оставаться читаемыми по прежним правилам.

#### Scenario: Auto mode bypassed on headphones or silent remote
- **GIVEN** задание запущено с режимом `auto`, а детектор вернул пустую маску или `remote` содержит только нули
- **WHEN** публикуется `result.json` v1
- **THEN** сохраняется `aec = { requested: true, mode: "auto", outcome: "bypassed" }`
- **AND** `sources[host].recognitionAudioPath` совпадает с `originalAudioPath`

#### Scenario: Legacy JSON v1 without aec.mode
- **GIVEN** сохранён старый `result.json` v1 без поля `aec.mode` и со ссылкой при `.applied` на отдельный аудиофайл внутри своей версии
- **WHEN** приложение декодирует и открывает запись
- **THEN** документ проходит валидацию, отображается и экспортируется в обычном режиме без выдумывания `aec.mode`

#### Scenario: Reject contradictory AEC triple
- **GIVEN** `result.json` содержит противоречивую комбинацию (например, `mode: "off", requested: true, outcome: "applied"` или `mode: "auto", requested: false, outcome: "disabled"`)
- **WHEN** вызывается `TranscriptDocument.load`
- **THEN** декодирование завершается ошибкой `LoadError.malformed`

### Requirement: Applied AEC audio staging and validation

При `aec.outcome == "applied"` новый writer SHALL сохранять обработанную дорожку строго под именем `raw/transcripts/<resultID>/host_aec.wav`. `TranscriptPublisher` перед атомарным commit SHALL проверять существование и читаемость `host_aec.wav` в staging и прерывать публикацию ошибкой `TranscriptPublishError.validationFailed` при его отсутствии.

#### Scenario: Abort commit when applied host_aec.wav is missing
- **GIVEN** документ объявляет `aec = { requested: true, mode: "auto", outcome: "applied" }` с `recognitionAudioPath: "raw/transcripts/<resultID>/host_aec.wav"`
- **WHEN** вызывается `TranscriptPublisher.publish`, но файл `aecAudioURL` отсутствует или нечитаем
- **THEN** публикация отклоняется до переименования ошибкой `TranscriptPublishError.validationFailed`
- **AND** staging удаляется, а предыдущий текущий результат на диске остаётся нетронутым
