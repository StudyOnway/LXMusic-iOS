# Temari native library

This directory vendors the MIT-licensed Temari 0.3.1 sources from
`lumiliya2009/foo_lxmusic`, commit `67d9f0c38e0b0aa82e02724c82c6a06ec68d24ae`,
`bridge/Native/temari/`. `UPSTREAM.json` records original Git blob and SHA-256
values. The original source files and Cargo manifest are unchanged. This README
and the provenance manifest are additions by LXMusic-iOS.

The upstream library performs no network requests. The application passes a
validated template to the C ABI through `Sources/LXTemari`; the Swift
`TemariTemplate` owns the handle and bounds all buffers. An incomplete final
16-byte block is preserved by the upstream implementation.

## Build

Install Rust using rustup, then install the pinned compiler and target:

```sh
rustup toolchain install 1.85.1 --profile minimal
rustup target add --toolchain 1.85.1 aarch64-apple-ios
```

From the repository root, before the corresponding Swift build:

```sh
bash tools/build-temari.sh host
cd ios-native
swift test
```

```sh
bash tools/build-temari.sh ios
cd ios-native
xtool dev build -c release
```

Both commands work on Linux/WSL and macOS hosts. `ios` builds only the iOS arm64
device static library; simulator architectures are not included. The static
library compiler does not invoke the Apple linker; the final application link
uses the existing Xcode/xtool SDK. Rust standard libraries for the chosen targets
must be installed beforehand; Cargo builds with `--locked --offline`.

Outputs are under `ios-native/.build/temari`, independent of Swift's scratch
directory. They must not be committed. Re-run the relevant script after changing
the Rust sources or compiler. Ordinary Swift builds require the corresponding
native library to have been built; a missing library fails at link time.

`TemariTemplateTests` uses synthetic zero-filled tables to check validation,
native handle lifetime, sample boundaries and deterministic state reset. It does
not prove correctness against a production music sample; that requires a
separately authorized successful media response and playback validation.
