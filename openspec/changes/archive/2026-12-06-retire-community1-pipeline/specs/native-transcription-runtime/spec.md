## ADDED Requirements

### Requirement: Retire the experimental Community-1 preset

The application and worker SHALL expose four recognition presets and SHALL preserve the provenance of existing transcripts.

#### Scenario: Open a local beta library

- **GIVEN** a local beta saved a transcript with Community-1 diarization
- **WHEN** the user opens that transcript after updating
- **THEN** the document retains its original diarization model

#### Scenario: Explicit worker selection

- **WHEN** a caller supplies the retired preset identifier to the worker
- **THEN** the worker rejects it and its help lists only the supported presets
