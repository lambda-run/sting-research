# Current native feature builds

Captured 2026-09-26T22:43:04.235417+00:00.

These are the current C, Go, Rust and Zen feature builds. The older runtime/deployment benchmark measured different builds; its timings and footprints must not be attached to these hashes.

| Agent | Artifact | Bytes | SHA-256 |
|---|---|---:|---|
| c | cli: `bench/agent-c/build/minagent-c` | 97,512 | `3d8ad3162fdb807f037921a3eea6ed02cf640e1e2eaddff7eea1b35b2629ea80` |
| c | sdk_host: `bench/agent-c/build/sdk_host` | 77,000 | `3e34f7eeef8bc8bf139a9dae48e5559ca1019c2bd51ae95ace4253da261fc764` |
| c | sdk_static_archive: `bench/agent-c/build/libminagent.a` | 407,838 | `48016d76c44ebadfe42c58372a03123cfa6610723bfa586ac3f7df71b5e101f2` |
| go | cli: `bench/agent-go/build/minagent-go` | 6,357,284 | `3c75d9e027f2d822287366989d58c2b758404cbf783668ed6353abd69417bf72` |
| go | sdk_host: `bench/agent-go/build/sdk-host` | 6,250,788 | `e35247bd7262d69562a4c072eca3543c95b287c64b11d6e869c6d44b568c0269` |
| rust | cli: `bench/agent-rs/target/release/minagent-rs` | 2,614,000 | `93668c6b11b13bdb6c2fd25691935bd08e4238c10dfb69c5d7fe5d448e5cce26` |
| rust | sdk_host: `bench/agent-rs/target/release/examples/sdk_host` | 2,495,416 | `832e93ee0846387d90202cb64083f65887d75ae7436ef3a039ad22bd20960aeb` |
| rust | cargo_internal_sdk_archive: `bench/agent-rs/target/release/deps/libminagent_rs-9ad5eba3bc3ff8ae.rlib` | 3,296,762 | `3ab15b486256cd368359c68f26e6d200bdeb2b9b90b976c7ddc6f41060f3c6bd` |
| zen | cli: `bench/agent-zen/build/agent-zen` | 399,648 | `16551426d72d919be1609528296b125f9a4c981882e282924fa850e11f79dd5f` |
| zen | sdk_host: `bench/agent-zen/build/agent-zen-sdk-host` | 317,648 | `d8a988050d4c00462e724432956dafa8fe7cdb031e7e1a836915d341072f0d5e` |

Each size is one artifact, not an installed deployment total. SDK hosts are separate example executables; archives are build inputs and are not added to CLI footprint. Source SDKs without a separate library artifact are recorded as source APIs.

## SDK and dependency scope

- **c:** Public agent.h API; libminagent.a links the same native core into a host. CLI direct ELF dependencies: `libssl.so.3`, `libcrypto.so.3`, `libjansson.so.4`, `libnghttp2.so.14`, `libc.so.6`.
- **go:** Source package API in sdk.go; no separately published library archive. CLI direct ELF dependencies: `libc.so.6`.
- **rust:** Source library API in src/lib.rs and automation module. Cargo-internal rlib is a build artifact, not a CLI runtime dependency. CLI direct ELF dependencies: `libgcc_s.so.1`, `libc.so.6`.
- **zen:** Native source module src/sdk.zen linked into a host; no separate .a/.so artifact. CLI direct ELF dependencies: `libssl.so.3`, `libcrypto.so.3`, `libc.so.6`.

`inventory.json` includes artifact hashes, source/build/documentation file hashes, installed tool versions, Cargo manifest/lock packages, Go embedded build information, C pkg-config versions, exact ldd/readelf output and resolved host library hashes. Lockfile entries do not imply all packages are linked. Installed compiler versions describe available tools, not evidence that those tools produced these artifacts. For Go, use each artifact's embedded build information: its build toolchain can differ from both the installed launcher and the command used to inspect it.

Zen toolchain base: `3e8cc1e31d897c20595d7694f56d15c4a27fa58b`. Current patch: `bench/agent-zen/patches/native-interaction.patch`; SHA-256 `b703d0ba5dc8aeba101ccd8112f6ea698fc67d00673fd6e23aa4a730e93ec48c`. The compiler binary, checkout status, modified standard-library source hashes and reverse patch check are recorded. Compiler/source correspondence was not independently rebuilt or attested.

## Security and measurement limits

All four agents can use files and shell tools with their host account's permissions. These artifacts provide no OS sandbox. Native SDKs execute inside their embedding host process. The inventory is not a vulnerability audit or a statement that a small binary has a small security attack surface.

Executable extensions require explicit opt-in and run as trusted host subprocesses. An enabled extension can add its own interpreter, libraries and shell utilities; those dependencies and package resource bytes are additional to the recorded native artifacts. This inventory does not install, execute or audit extension packages, and does not claim an exhaustive deployment footprint for arbitrary extensions.

Dynamic loader resolution is specific to this host. Runtime-loaded libraries, CA certificates, shell utilities, task compilers, model endpoints and credential provisioning are not exhaustively enumerated. No full deployment byte total, runtime cost, CPU, memory, latency or feature ranking is inferred here.

Collection performed no install, rebuild, network requests or model calls. Source inventories may include existing test files; collection did not execute them. Source and artifact hashes describe the current workspace; they do not alone prove which sources produced a binary.

Files remained unchanged during collection: **true**. Missing/ambiguous artifacts: **0**.
