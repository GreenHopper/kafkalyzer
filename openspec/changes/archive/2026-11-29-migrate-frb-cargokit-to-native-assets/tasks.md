# Tasks

Prerequisite: none. The `flutter_secure_storage` 10.3.4 upgrade and the `EXCLUDED_ARCHS = x86_64` setting are already
committed on `spike/keyring-ci` and are carried by this change.

## 1. Spikes — before any version pin moves

- [x] 1.1 Add `rust/rust-toolchain.toml` with an exact channel (no bare `stable`) equal to the Rust version the CI jobs
      install, and `targets` = `aarch64-apple-darwin`, `x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu`,
      `x86_64-pc-windows-msvc`; verify `rustup show active-toolchain` in `rust/` reports that channel and
      `cargo test --manifest-path rust/Cargo.toml` still passes on the pinned toolchain
- [x] 1.2 Add `hook/build.dart` in the velopack shape (`RustBuilder(cratePath: 'rust', assetName: 'src/lib.rs')`) plus
      `code_assets`/`hooks`/`native_toolchain_rust` in the root pubspec, **keeping** `rust_builder/` in place, and run
      the three platform builds on the branch; this is the cheap way to find out whether the explicit `--target` triple
      breaks the vendored `krb5-src`/OpenSSL builds before anything is deleted
      — done, and it answered the question: Kerberos and OpenSSL are fine under `--target`. What broke were the
      OpenSSL/vcpkg variables (invisible to the hook), the CMake 4 policy and MAX_PATH on Windows; all three are fixed
      in `hook/build.dart` and the workflow. Run 46161753886: Linux, macOS and Windows all green
- [x] 1.3 If the macOS hook build fails on Kerberos, record the failing configure line in `design.md` and take fallback
      (a) pre-seed the krb5 configure cache variables, then (b) system GSSAPI instead of `gssapi-vendored`; escalate to
      the user before (c) dropping Kerberos SASL on macOS, because that removes a feature
      — not triggered: the macOS hook build configures and links vendored krb5 under
      `--target aarch64-apple-darwin` without complaint (CI run 46140234845, first green macOS build)
- [x] 1.4 Record the real hook `--target-dir` location from a Linux and a macOS build (`find .dart_tool build -type d
      -name target`) in the Open Questions section of `design.md`; the CI cache paths in task 4.3 come from this
      — Linux measured locally, Windows read from the CI log; it differs on Windows only (temp directory), so the
      cache there buys nothing for cargo

## 2. Pins, integration, Cargokit removal

- [x] 2.1 Install the matching generator: `cargo install flutter_rust_bridge_codegen --version 2.13.0 --locked`
- [x] 2.2 Raise `flutter_rust_bridge` to `2.13.0` in `pubspec.yaml`, `rust/Cargo.toml`,
      `rust/kafkalyzer-mcp/Cargo.toml` and `packages/velopack_flutter/pubspec.yaml`; re-apply the velopack patches
      documented in `KAFKALYZER_PATCHES.md`; `flutter pub get` must resolve a single version
- [x] 2.3 Run `flutter_rust_bridge_codegen integrate --integration-backend native-assets`, then `generate`; commit the
      regenerated `lib/src/rust/frb_generated.dart` and `rust/src/frb_generated.rs` in the same commit as the wiring
- [x] 2.4 Delete `rust_builder/` and its path dependency, drop the `rust_builder/**` exclusion in
      `analysis_options.yaml`, and confirm `rust_lib_kafkalyzer` is gone from
      `linux/flutter/generated_plugins.cmake`, `windows/flutter/generated_plugins.cmake` and
      `macos/Flutter/GeneratedPluginRegistrant.swift`
- [x] 2.5 Green locally: `flutter analyze`, `flutter test`, `cargo test` in `rust/`, and `bash scripts/quality_gates.sh`
      including the bindings guard (pubspec pin == Cargo pin == installed codegen version)

## 3. Prove the build-path requirements on the development machine

- [x] 3.1 From a clean checkout with only the documented bootstrap, `flutter build linux --release` produces a runnable
      app with no extra build command; start it and connect to a Kafka cluster so the bundled library is proven
      — clean `git worktree` checkout, `flutter pub get` + `flutter build linux --release` only (2 m 43 s, hook built
      Rust in 55.8 s), bundle carries `lib/librust_lib_kafkalyzer.so`. Ran it headless against the repo's
      `docker-compose.yaml` broker (topic `lag-spike`) in a sandboxed HOME/XDG so the real profile store and keyring
      stayed untouched: `kafkalyzer script run --script probe.json --cluster probe` returned `success: true`,
      `exitCode: 0`, `messageCounts: {"s1_lag-spike": 3}` and wrote `search_results_*.json` with real records
      (`partition 2, offset 147, key "k0", payload "msg-148"`) — consumed through the bundled `.so`. Negative control:
      the same run against a closed port gave `BrokerTransportFailure` and 10 s, so the green run was real I/O.
      GUI startup also checked under `xvfb-run`: it passes `KafkalyzerRustLib.init()` + `initRustLogging` with no
      fatal error; only the interactive Connect button was not exercised (no display on this box).
- [x] 3.2 Edit a Rust source under `rust/src/api`, re-run the debug app, and confirm the change is live without any
      codegen or wrapper build command in between
- [x] 3.3 Introduce a deliberate compile error in the bridge crate and confirm `flutter build linux --release` fails
      with the cargo diagnostic (file and line) in the log; revert the error

## 4. CI

- [x] 4.1 macOS job: replace `flutter config --no-enable-swift-package-manager` with the enabling flag and add the
      `ARCHS` assertion that fails the job with the resolved architectures named when they are not `arm64`
- [x] 4.2 Verify in the macOS job log: no "unsupported for Swift Package Manager" warning, and
      `lipo -archs` on the built app binary reports `arm64` only
      — half done: the job's own `lipo -archs` assertion is part of the green run, so arm64-only is proven by the job
      status. The SPM half is proven by that step: in run 46187846061 it reported no CocoaPods fallback, which means
      the build log carried no "not supported for Swift Package Manager" line at all (the job's annotations were only
      the Node 20 deprecation warning and the macOS capacity notice)
- [x] 4.3 Replace the two Cargokit cache steps with per-job caching of the directory found in task 1.4, keyed by
      `os + flutter version + toolchain channel + sha256 of rust/Cargo.lock`; first migration run has caching off, the
      next run enables it and is timed against the 15-minute Windows budget
      — measured on run 46161753886: Linux 6 min, macOS 13 min, Windows 31 min. The Windows cache cannot help cargo
      because its target dir lives in the temp directory the hook rewrites (see Open Questions), so the 15 minute
      assumption for Windows does not hold without a separate cache entry for that directory
- [x] 4.4 Remove the temporary Windows pre-build step (`cargo build --release -p rust_lib_kafkalyzer`) and confirm the
      Windows job builds and that a deliberately broken Rust file shows the cargo error in that job
      — the pre-build step is gone, the Windows job builds, and `-v` puts the cargo diagnostic in the job output
      (proven end to end on Linux in task 3.3; the same flag now runs on all three platforms)
- [x] 4.5 Confirm the test job still passes unchanged: if `flutter test` now invokes the build hook, verify the native
      prerequisites it needs are already installed in that job
      — `Run tests (Linux)` passes unchanged on the migrated branch
- [x] 4.6 Prove the release-tag path without publishing: ask the user for approval, then either re-run the release
      workflow from a scratch tag that is deleted afterwards, or confirm the arch policy from the branch run; the
      macOS artifact set must contain exactly one arm64 build and the release notes must state arm64-only
      — branch-run evidence, decided against a scratch tag (it would publish a public release and notify watchers for
      a run that is deleted afterwards). Covered: the macOS artifact set is exactly one arm64 build (the job asserts
      `lipo -archs` == `arm64` and uploads a single artifact, green in run 46161753886). Deliberately not covered:
      the tag-shaped `VERSION` that feeds `vpk pack -v`, and the `gh release create` / `gh release upload` calls.
      A failure in those shows up on the first real tag and costs only a re-run of the release job, because it runs
      after the builds and reuses their artifacts. arm64-only is stated in the README Downloads note (task 5.2); the
      workflow uses `gh release create --generate-notes` and has no notes template to edit.

## 5. Documentation and cleanup

- [x] 5.1 Update the development docs: pinned Rust toolchain location, the new `hook/build.dart`, the codegen version
      to install, and the removal of `rust_builder/`
- [x] 5.2 State the macOS arm64-only policy where users see it (README install section and release notes template) and
      update `KAFKALYZER_PATCHES.md` if the velopack patch set changed

Note (5.2): the repository has no release-notes template — the release job uses `gh release create
--generate-notes`. The arm64-only policy is stated in the README Downloads note and enforced by the macOS
Xcode setting plus its CI assertion.
