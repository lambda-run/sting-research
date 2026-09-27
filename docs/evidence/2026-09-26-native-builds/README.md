# Current native feature builds

Captured 2026-09-26T22:17:28.219646+00:00.

These are the current C, Go, Rust and Zen feature builds. The older runtime/deployment benchmark measured different builds; its timings and footprints must not be attached to these hashes.

| Agent | Artifact | Bytes | SHA-256 |
|---|---|---:|---|
| c | cli: `bench/agent-c/build/minagent-c` | 76,776 | `c6746cf6339a6edd11cf8a44e9afa66bb52884b164f6c015ff755b884a579ea2` |
| c | sdk_host: `bench/agent-c/build/sdk_host` | 56,264 | `884e35101ea5c359c31aeae2b6a9a4c9ae34cc5180bb40407353f7dc822eb2b5` |
| c | sdk_static_archive: `bench/agent-c/build/libminagent.a` | 312,166 | `ee7bc317c1412ac2907f969e6b0de17e5d52c45dec1d1a1831b4129e79111154` |
| go | cli: `bench/agent-go/build/minagent-go` | 6,263,076 | `4b98a57d2c6fc87da2cccd9a660d244e339cf27b04e4a67985ab40ba0d0c4bcb` |
| go | sdk_host: `bench/agent-go/build/sdk-host` | 6,193,444 | `075c4ed061cadc91ddc4bf6ce0ec92c495aec4053f8f52a0bf4570a69931a5e7` |
| rust | cli: `bench/agent-rs/target/release/minagent-rs` | 2,494,536 | `ead8b0e45989f86156d86becbd5e617e499d824662fcbe8e703ebec3c5792218` |
| rust | sdk_host: `bench/agent-rs/target/release/examples/sdk_host` | 2,396,024 | `55a1dfdd2b6e8cd84c1551d04e320d16637ba04722a3b48a062062dea0323b79` |
| rust | cargo_internal_sdk_archive: `bench/agent-rs/target/release/deps/libminagent_rs-6c48cbf8d00ff878.rlib` | 2,395,038 | `2970ee059473b6cc029d024aa8515a1b29c623ed80425a68c4a10e4219450844` |
| zen | cli: `bench/agent-zen/build/agent-zen` | 297,168 | `88981a8d8ab9e9a5c9675e17df8a0b7eefbe0fe9123f3d0ef475786423f932a8` |
| zen | sdk_host: `bench/agent-zen/build/agent-zen-sdk-host` | 239,824 | `21b60344af948a8d3a5bc56b34d2419a904c52e204e9d590922499f87559696d` |

Each size is one artifact, not an installed deployment total. SDK hosts are separate example executables; archives are build inputs and are not added to CLI footprint. Source SDKs without a separate library artifact are recorded as source APIs.

## SDK and dependency scope

- **c:** Public agent.h API; libminagent.a links the same native core into a host. CLI direct ELF dependencies: `libssl.so.3`, `libcrypto.so.3`, `libjansson.so.4`, `libnghttp2.so.14`, `libc.so.6`.
- **go:** Source package API in sdk.go; no separately published library archive. CLI direct ELF dependencies: `libc.so.6`.
- **rust:** Source library API in src/lib.rs and automation module. Cargo-internal rlib is a build artifact, not a CLI runtime dependency. CLI direct ELF dependencies: `libgcc_s.so.1`, `libc.so.6`.
- **zen:** Native source module src/sdk.zen linked into a host; no separate .a/.so artifact. CLI direct ELF dependencies: `libssl.so.3`, `libc.so.6`.

`inventory.json` includes artifact hashes, source/build/documentation file hashes, installed tool versions, Cargo manifest/lock packages, Go embedded build information, C pkg-config versions, exact ldd/readelf output and resolved host library hashes. Lockfile entries do not imply all packages are linked. Installed compiler versions describe available tools, not evidence that those tools produced these artifacts. For Go, use each artifact's embedded build information: its build toolchain can differ from both the installed launcher and the command used to inspect it.

Zen toolchain base: `3e8cc1e31d897c20595d7694f56d15c4a27fa58b`. Current patch: `bench/agent-zen/patches/native-interaction.patch`; SHA-256 `f70bc4b0204dedb8f9628a3920423f8842e8c53b2ad278801a5f070e5c901daf`. The compiler binary, checkout status, modified standard-library source hashes and reverse patch check are recorded. Compiler/source correspondence was not independently rebuilt or attested.

## Security and measurement limits

All four agents can use files and shell tools with their host account's permissions. These artifacts provide no OS sandbox. Native SDKs execute inside their embedding host process. The inventory is not a vulnerability audit or a statement that a small binary has a small security attack surface.

Dynamic loader resolution is specific to this host. Runtime-loaded libraries, CA certificates, shell utilities, task compilers, model endpoints and credential provisioning are not exhaustively enumerated. No full deployment byte total, runtime cost, CPU, memory, latency or feature ranking is inferred here.

Collection performed no install, rebuild, network requests or model calls. Source inventories may include existing test files; collection did not execute them. Source and artifact hashes describe the current workspace; they do not alone prove which sources produced a binary.

Files remained unchanged during collection: **true**. Missing/ambiguous artifacts: **0**.
