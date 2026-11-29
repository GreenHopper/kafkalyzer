# selective-release-builds Specification

## Purpose
TBD - created by archiving change optimize-windows-ci. Update Purpose after archive.
## Requirements
### Requirement: Schnelle Test-Pipeline
Für reguläre Pushes und Pull-Requests auf `main` MUST das CI-System nur die plattformunabhängigen Unit-Tests ausführen und keine vollständigen Plattform-Binärdateien kompilieren.

#### Scenario: Test-Pipeline bei Push auf main
- **WHEN** ein Push auf `main` erfolgt, der kein Release-Tag ist
- **THEN** MUSS der CI-Workflow einen dedizierten Test-Job starten, der `flutter test` und `cargo test` ausführt, und keine Release-Builds für Linux/macOS/Windows triggern

### Requirement: Automatischer Release-Build bei Tags
Das CI-System MUST bei Push eines Release-Tags (z. B. `v1.0.0`) automatisch die Release-Binärdateien für alle Zielplattformen bauen und ein entsprechendes GitHub-Release erstellen.

#### Scenario: Release-Pipeline bei Tag-Push
- **WHEN** ein Git-Tag vom Muster `v*` gepusht wird
- **THEN** MUSS das CI-System die Release-Builds für Linux, macOS und Windows parallel starten
- **THEN** MUSS das CI-System nach erfolgreichen Builds automatisch ein GitHub Release mit der entsprechenden Tag-Version erstellen und alle gebauten Archive hochladen

### Requirement: MacOS-Release-Artefakte Nur Für Arm64
Der Release-Build für macOS MUST ausschließlich für die arm64-Architektur produzieren und Swift Package Manager verwenden. Ein Build für weitere macOS-Architekturen ist nicht Teil der Pipeline.

#### Scenario: Release-Build bei Tag-Push liefert ein arm64-Artefakt
- **WHEN** ein Git-Tag vom Muster `v*` gepusht wird
- **THEN** MUSS der macOS-Job ein Release-Artefakt für arm64 bauen und hochladen
- **AND** MUSS der Swift-Package-Manager-Modus in diesem Job eingeschaltet sein

#### Scenario: Aufgeloeste Architektur ist nicht arm64
- **WHEN** der macOS-Build andere Architekturen als arm64 aufloest
- **THEN** MUSS der Job mit einer Meldung fehlschlagen, die die aufgelösten Architekturen nennt
- **AND** DÜRFEN keine Artefakte für die nicht unterstützte Architektur hochgeladen werden

#### Scenario: Intel-Mac wird nicht geliefert
- **WHEN** ein Nutzer ein Release-Artefakt für einen Intel-Mac sucht
- **THEN** existiert kein solches Artefakt
- **AND** die Release-Beschreibung MUSS die arm64-Beschränkung nennen
