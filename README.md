# kafkalyzer

kafkalyzer is a high-performance, cross-platform Desktop Client for Apache Kafka, built with **Flutter** for the UI and **Rust** for the backend logic and heavy lifting. It is designed to handle large-scale Kafka environments with a focus on developer productivity and performance.

## 🚀 Supported Platforms

- **Linux**: Ubuntu, Debian, and other major distributions.
- **macOS**: Native support for both Intel and Apple Silicon (M1/M2/M3).
- **Windows**: Windows 10 and 11.

## 📥 Downloads

Grab the latest stable release for your platform — the links below always resolve to the newest published build:

| Platform | Asset | |
| --- | --- | --- |
| 🐧 Linux | AppImage | [Download](https://github.com/GreenHopper/kafkalyzer/releases/latest/download/Kafkalyzer.AppImage) |
| 🍎 macOS | Portable App | [Download](https://github.com/GreenHopper/kafkalyzer/releases/latest/download/Kafkalyzer-osx-Portable.zip) |
| 🪟 Windows | Installer | [Download](https://github.com/GreenHopper/kafkalyzer/releases/latest/download/Kafkalyzer-win-Setup.exe) |

> **Note:** The macOS archive contains a ready-to-use app bundle — unzip it and move the app into your `Applications`
> folder. macOS builds target Apple silicon (arm64) only; there is no Intel build. All links use GitHub's
> `/releases/latest/download/` redirect, so they never expire when a new version ships.

## 🏗️ Architecture

The application leverages the power of two ecosystems:

- **Frontend (Flutter)**: Provides a responsive, beautiful, and native-feeling user interface using Material 3. Handles state management and user interactions.
- **Backend (Rust)**: Handles Kafka connectivity via `rdkafka`, message consumption, protocol deserialization (Avro/Protobuf), and high-performance filtering.
- **Bridge**: Communication between Dart and Rust is seamlessly handled by `flutter_rust_bridge` v2.

## 🛡️ Read-Only by Design

kafkalyzer is engineered specifically for observability, diagnostics, and stream analysis. **Write operations against connected Kafka clusters are excluded by architectural design.**

### Technical Invariants

1. **No Kafka Producers**: No producer clients (`Producer`, `ThreadedProducer`, `BaseProducer`, `FutureProducer`, `FutureRecord`) exist in the codebase.
2. **Explicit Partition Assignment**: The consumer uses manual partition assignment (`assign()`). It never uses consumer group subscriptions (`subscribe()`), ensuring that running kafkalyzer never triggers partition rebalances or disrupts consumer group topologies.
3. **No Offset Commits**: Consumer clients explicitly configure `enable.auto.commit=false`, and zero offset commit methods (`commit()`, `commit_message()`, `commit_consumer_state()`) are implemented. Consuming or seeking messages never moves consumer group progress on the broker.
4. **Read-Only Metadata**: Broker interactions are strictly limited to `fetch_metadata`, `fetch_watermarks`, and `describe_configs`.

### Verifiable CI Enforcement Gate

To prevent accidental regressions, kafkalyzer includes an automated static analysis verification script that runs on every pull request and build before compilation:

```bash
# Verify read-only invariants locally
./scripts/check_read_only.sh
```

### Recommended Least-Privilege Service Account (Defense-in-Depth)

While kafkalyzer cannot write to Kafka, enterprise best practice recommends configuring broker-side ACLs so that the connecting service account has only read permissions:

```bash
# Allow read and metadata access on topics
kafka-acls.sh --bootstrap-server <bootstrap:9092> \
  --add --allow-principal User:kafkalyzer \
  --operation Describe --operation Read --operation DescribeConfigs \
  --topic "*"

# Allow inspecting consumer groups and lag
kafka-acls.sh --bootstrap-server <bootstrap:9092> \
  --add --allow-principal User:kafkalyzer \
  --operation Describe \
  --group "*"
```

> [!TIP]
> Do **NOT** grant `Write`, `AlterConfigs`, `Alter`, or `IdempotentWrite` permissions. They are never required by kafkalyzer.

## MCP server

Release packages ship a side-by-side `kafkalyzer-mcp` binary (stdio). The GUI only decides which profiles are shared and shows a client snippet; it does not host the server.

### Connect a client

1. In the app, enable **Share with MCP** for a cluster and copy the snippet.
2. Paste it into your MCP client config. Shape:

```json
{
  "mcpServers": {
    "kafkalyzer": {
      "command": "/path/to/kafkalyzer-mcp",
      "args": ["--cluster", "my-cluster"]
    }
  }
}
```

On Linux AppImage installs the command is the AppImage itself with a leading `--mcp` arg (the `AppRun` execs `usr/bin/kafkalyzer-mcp`). macOS / Windows use `kafkalyzer-mcp` next to the app executable.

On Linux, `flutter run` / `flutter build linux` place the sidecar via `linux/CMakeLists.txt` (calls `scripts/ensure_mcp_sidecar.sh`). `./scripts/build_linux.sh` does the same for release. On macOS/Windows, run `./scripts/ensure_mcp_sidecar.sh` (add `--release` for release) after a desktop build until those packagers gain the same hook.

### Prerequisites

- **Read-only service account** on the broker (same ACL set as above). The server never produces, commits, or mutates topics/groups/schemas.
- **Shared profiles**: only clusters marked shared in the app appear. Secrets stay in the OS keyring under the `kafkalyzer-shared-profiles` service name; the MCP process must be allowed to read them (macOS Keychain may prompt once; Windows Credential Manager is silent for the same user; Linux Secret Service needs the session bus — `kafkalyzer-mcp` restores the default `/run/user/<uid>/bus` when MCP clients strip `DBUS_SESSION_BUS_ADDRESS`).

### Data flow

Every tool description states that returned data becomes part of the conversation and is therefore sent to the provider of the client's language model. Do not share clusters whose payloads you would not paste into a chat.

### Tools and limits

| Tool | Role |
| --- | --- |
| `kafka_list_clusters` | Shared clusters (non-secret metadata) |
| `kafka_test_connection` | Broker reachability |
| `kafka_list_topics` | Topics (optional name filter) |
| `kafka_list_consumer_groups` | Consumer groups (sorted; optional `name_filter`, `state_filter`, `offset`, `max_list_entries`; no 500 ceiling) |
| `kafka_get_consumer_lag` | Per-partition lag (optional `topic_filter`, `only_lagging`) |
| `kafka_calculate_partition` | Default partitioner assignment |
| `kafka_consume_messages` | Read messages from one topic |
| `kafka_search_messages` | Filter across topics |
| `kafka_inspect_lagging_message` | Next unprocessed message for a group/partition |
| `kafka_analyze_topic` | Content analysis |
| `kafka_list_schemas` / `kafka_get_schema` | Schema Registry subjects / schema text |

Defaults (ceilings): 20 returned messages (100), 10 000 analysed (100 000), 15 s (60 s), 4 096 B text (32 768 B), 65 536 B schema, 500 list entries for topics/schemas (consumer groups have no 500-entry ceiling and are bounded by the 1 MB complete-result budget), 5 search topics, 1 MB result, 2 parallel calls. Requests above a ceiling are reduced, not rejected.

### Verification

Manual acceptance (roadmap §6.4 phase 4): Linux debug bundle + MCP Inspector against a shared DEV cluster whose broker credentials are limited to read/describe — tool list, consume/analyze under default limits, and “not available” after unshare all succeeded (2026-11-27).

## ✨ Key Features

### 🔌 Cluster Management & Enterprise Security

- Manage connections to multiple Kafka clusters.
- **Authentication**: Support for PLAIN, SASL/SCRAM, Kerberos (GSSAPI), SASL OAuthBearer, AWS MSK IAM, and mTLS via PEM certificate/key pairs.
- **Schema Registry**: Support for Basic Auth and HTTPS with TLS certificate inheritance.

### 📈 Consumer Lag Monitoring

- Real-time KPI dashboard tracking active consumer groups, total lag, and lag rate deltas over time.
- **Poison Pill Identification**: Directly inspect messages at current consumer offsets without advancing committed offsets.
- **Query Throttling**: Configurable concurrency limits for background lag queries in Settings.

### 📂 Topic Explorer & Schema Registry

- Browse topics, partitions, log-end offsets, and partition details.
- Schema integration with Confluent Schema Registry (Avro, Protobuf, and Confluent JSON Schema).

### ⚖️ Compare Two Topics

Check whether two topics hold the same content, e.g. after replacing a producer. Open a topic, select **Compare**, use **Choose topic to compare with** (same cluster or another saved profile) and press **Start comparison**.

- **By content, across formats**: JSON text, Avro, JSON Schema and Protobuf values are decoded first. A JSON-string topic and an Avro topic with the same fields and values are equal.
- **Latest value per key** for compacted topics, or **Full sequence per key** for CDC and other non-compacted topics, where every record of a key must be there in the same order.
- **Result**: each key is *Equal*, *Only in A*, *Only in B*, *Structure differs*, *Value differs* or *Sequence differs*, with a field-level structure summary and up to 100 examples per group.
- **Which records?** limits both sides to a time window. On compacted topics, a window within `min.compaction.lag.ms` makes a sequence comparison reliable.
- **Options**: ignore fields such as `producedAt` or `items[].ts`, and treat a missing field and `null` as equal (useful for JSON against Avro).
- **Save result** / **Load saved result** keep a result as a file that opens without cluster access. The file contains the keys and values of the examples.
- **Different points in time**: a warning appears when one topic was last written more than 24 hours before the other, because the differences then say nothing about the producers.
- **Good to know**: at most 2,000,000 keys are compared; a reached limit is shown and counts become "at least". An Avro `float` keeps only single precision, so 12.1 decodes to 12.100000381… and differs from the JSON number 12.1; `double` is not affected.
- The comparison only reads, like every other function.

### 📨 Message Viewer & Inspection

- Real-time consumption with ad-hoc seeking and multiple inspection modes (Table, Diff, and Timeline views).
- **Format Decoding**: Automatic deserialization of Avro, Protobuf, JSON, Hex, and UTF-8 decoded headers.
- **Large Message Handling**: Non-blocking background processing in Dart Isolates with visual progress and safe output truncation (>500k chars) while preserving raw exports.

### 🔍 Multi-Search

- Powerful search functionality across multiple topics simultaneously with configurable stream start/end conditions.
- **Regex & Structured Filter Expressions**: Filter keys and values with substring, exact, or regex matching, or combine typed conditions on payloads, keys, headers, and metadata (`AND`/`OR`/`NOT`), e.g.:
  `(header.eventType = "OrderCreated" OR value.status = "FAILED") AND NOT partition = 0`
- **Fast Trace**: Hash-based partition verification for targeted key lookup.

### 📜 Scripting & Automated Outputs

- Multi-step scripting environment with execution history, parameter prompts, and output diffing.
- **Unified Output Directory**: Automatic structured file export under `Documents/kafkalyzer/<Script_Name>/<Run_ID>`.

### 📦 Export, Import & Customization

- **Data Export**: Export single-topic messages as `.json` or multi-topic selections as `.zip` archives.
- **Profile Backup**: Export and import cluster profiles (including SSL certificates) and saved scripts for team sharing.
- **Localization & Themes**: Built-in English and German (i18n) support with Dark and Light mode themes.

## 💾 Local Data Storage

The application uses `shared_preferences` to store local configurations and cluster profiles. The files are located in:

- **Linux**: `~/.local/share/at.greenhopper.kafkalyzer/shared_preferences.json`
- **macOS**: `~/Library/Preferences/at.greenhopper.kafkalyzer.plist`
- **Windows**: `C:\Users\<User>\AppData\Roaming\at.greenhopper\kafkalyzer\shared_preferences.json`

## Sharing a cluster with an MCP client

Opt in per cluster from **Settings → Clusters → Share with MCP**. Only shared clusters are visible to headless kafkalyzer binaries (for example `kafkalyzer-mcp`).

**What is written where**

- Non-secret connection settings go to one JSON file under the user config directory:
  - **Linux**: `$XDG_CONFIG_HOME/kafkalyzer/shared-profiles.json` if `XDG_CONFIG_HOME` is set and absolute, otherwise `~/.config/kafkalyzer/shared-profiles.json`
  - **macOS**: `~/Library/Application Support/kafkalyzer/shared-profiles.json`
  - **Windows**: `%APPDATA%\kafkalyzer\shared-profiles.json`
- Secrets (passwords, tokens, key passwords) go to the OS keyring under the dedicated service name `kafkalyzer-shared-profiles` (not the GUI app’s own keyring entries).

**Linux keyring precondition**

Sharing needs a running Secret Service (for example GNOME Keyring or KWallet). Without it, sharing fails with “keyring unavailable”; the same precondition already applies to storing secrets for the GUI.

**Data flow to the LLM provider**

An MCP client that uses a shared cluster can read message keys, payloads, headers and cluster metadata and may send that data to the language-model provider the client is configured with. Only share clusters you accept exposing that way.

**After moving the app**

The dialog’s MCP client snippet embeds the absolute path of the server program next to the GUI binary. If you move or reinstall the app, open the sharing dialog again and copy the snippet so the client keeps a valid `command` path.

## 🛠️ Getting Started

### Prerequisites

- **Flutter SDK**: [Install Flutter](https://flutter.dev/docs/get-started/install)
- **Rust Toolchain**: [Install Rust](https://www.rust-lang.org/tools/install). The exact version is pinned in
  `rust/rust-toolchain.toml`; `rustup` installs that toolchain and the desktop targets on its own, so plain
  `cargo test` in `rust/` and the app build always use the same compiler.
- **Codegen Tools**: `flutter_rust_bridge_codegen` 2.13.0, matching the pin in `pubspec.yaml` and
  `rust/Cargo.toml` — install with
  `cargo install flutter_rust_bridge_codegen --version 2.13.0 --locked` (only if modifying the bridge).
- **No separate Rust build step**: `hook/build.dart` compiles `rust/` into the app through Flutter's Native Assets,
  for `flutter run`, `flutter test` and release builds alike. The old Cargokit plugin (`rust_builder/`) is gone.
- **Linux — native packages**: the Kafka client links OpenSSL, Cyrus SASL and zlib, so a
  Linux build also needs `libssl-dev libsasl2-dev libz-dev` next to the usual
  `libgtk-3-dev libsecret-1-dev libblkid-dev`. Without them the build fails while compiling
  `rdkafka-sys`, most often as `Could not find libsasl2 ... via pkg-config`.
  `scripts/build_linux.sh` checks all five before it starts. If a package is installed but
  still reported missing — typical for a Homebrew install — add its library directory to
  `PKG_CONFIG_PATH`.

### Installation

1. Clone the repository:

    ```bash
    git clone https://github.com/greenhopper/kafkalyzer.git
    cd kafkalyzer
    ```

2. Install dependencies:

    ```bash
    flutter pub get
    ```

3. Run the application:

    ```bash
    # For Linux
    flutter run -d linux
    # For macOS
    flutter run -d macos
    # For Windows
    flutter run -d windows
    ```

## 🏗️ Build & CI/CD

We use **GitHub Actions** for continuous integration and automated release packaging across Linux, macOS, and Windows.

- **Selective CI**: Pull requests and main pushes execute unit tests (`flutter test` and `cargo test`).
- **Source Quality Gates**: The `Source quality gates` job runs `bash scripts/quality_gates.sh`, the same script you can run locally before pushing:

  ```bash
  bash scripts/quality_gates.sh
  ```

  It checks Dart formatting (`dart format --output=none --set-exit-if-changed lib test`), the Dart analyzer (`flutter analyze`), Rust formatting (`cargo fmt --all --manifest-path rust/Cargo.toml --check`), a source-file size guard and a session-wide state locator guard, and stops at the first finding. Release builds wait for it. The size guard allows 800 lines per hand-written Dart file under `lib/`: it fails a change that takes a file from at or below 800 lines to above it, or adds a new file above 800 lines, and it leaves files that were already oversized at the merge base editable. Generated sources (`*.g.dart`, `*.freezed.dart`, `lib/src/rust/**`, `lib/l10n/**`) are exempt, and there is no exception list to add a file to. Locally the base revision is `origin/main`; set `KAFKALYZER_BASE_REF` to compare against another revision. The Rust lint check (`cargo clippy --workspace --all-targets -- -D warnings`) is not enabled yet: 30 pre-existing findings must be removed first.

  The locator guard fails a change that adds a container lookup of a type listed in `sessionWideState` (`lib/src/dependency_injection.dart`) to a hand-written file under `lib/src/features/*/presentation/`. Passing the object in as a constructor parameter with a container default (`this.x ?? getIt<T>()`) stays allowed, and the composition root and `test/` are not checked paths. To run that guard alone, or against a scratch revision:

  ```bash
  KAFKALYZER_BASE_REF=<revision> bash scripts/quality_gates.sh locator-guard
  bash scripts/test_quality_gates.sh   # guard self-test against a throwaway repo
  ```
- **Automated Releases**: Pushing a version tag (`v*`) automatically builds release binaries for all target platforms and creates a GitHub Release.
- **Artifacts**: You can find the latest binaries in the "Actions" tab or the "Releases" section of the repository.

### 🔒 TLS Verification

- **Enabled by Default**: TLS certificate and hostname verification are enabled by default for all `SSL` / `SASL_SSL` Kafka connections and `https://` Schema Registry connections.
- **Private CAs**: Configure a custom CA bundle or truststore via **Truststore Location (PEM or JKS)** in the cluster configuration dialog.
- **Per-Profile Opt-Out (Insecure)**: If you need to connect to a broker or registry with an untrusted or self-signed certificate without configuring a truststore, you can disable **Verify TLS certificates** in the cluster's SSL settings. Profiles with verification disabled are marked with an **Insecure TLS** badge in cluster settings, the configuration dialog, and open topic tabs.
- **Upgrade Transition**: Existing profiles created before TLS verification was restored are checked once on upgrade; if certificate verification fails, Kafkalyzer prompts you to either keep verification enabled or explicitly disable it for that profile.

### ⚠️ Windows SSL Requirements

On Windows, when no custom truststore is configured in the cluster profile, `librdkafka` falls back to `cacert.pem` next to the executable (pending final Windows/macOS spike confirmation).

- **Release Builds**: The automated build scripts bundle `cacert.pem` automatically.
- **Debug/Local Runs**: Place `cacert.pem` next to the executable if connecting to public-CA TLS brokers without an explicit truststore.

## 🧩 Local Schema Decoding (Offline)

kafkalyzer can decode Kafka message keys and values using local schema files without requiring a Schema Registry connection (or alongside one).

- **Supported Formats**:
  - **Avro (`.avsc`)**: Supports Confluent 5-byte wire-prefixed payloads, raw Avro binary payloads, or automatic detection (`Auto`).
  - **Protobuf Source (`.proto`)**: Single-file `proto3` definitions. When multiple top-level messages exist, select the target message type in the assignment dialog.
  - **Protobuf Descriptor Set (`.desc`, `.pb`, `.binpb`)**: Compiled `FileDescriptorSet` binaries — required for `proto2` schemas or `.proto` files with external imports. Compile with:

    ```bash
    protoc --include_imports --descriptor_set_out=schema.desc path/to/schema.proto
    ```

  - **JSON Schema (`.json`)**: Validates UTF-8 JSON payloads against a local JSON Schema file.
- **Precedence**:
  - **Fallback** (default): Uses Schema Registry when available and falls back to the local schema when no registry is configured or no schema is registered for the subject.
  - **Always**: Always decodes with the assigned local schema and skips Schema Registry lookups.
- **Machine-Local Paths**: Local schema assignments reference file paths on the current machine; headless/script runs share those persisted assignments on the same host.

## 📄 License

This project is licensed under the Apache License 2.0 - see the [LICENSE](LICENSE) file for details.
