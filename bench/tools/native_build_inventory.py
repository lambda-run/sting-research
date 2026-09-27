#!/usr/bin/env python3
"""Record existing native feature builds; never build, install, or contact a network."""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tomllib


ROOT = Path(__file__).resolve().parents[2]
ZEN_BASE = "3e8cc1e31d897c20595d7694f56d15c4a27fa58b"
EXCLUDED = {"build", "target", ".git", "__pycache__", ".cache"}
SOURCE_SUFFIXES = {".c", ".h", ".go", ".rs", ".zen", ".patch", ".md"}
SOURCE_NAMES = {"Makefile", "Cargo.toml", "Cargo.lock", "go.mod", "go.sum"}
AGENTS = {
    "c": {
        "directory": "bench/agent-c",
        "artifacts": [("build/minagent-c", "cli"), ("build/sdk_host", "sdk_host"),
                      ("build/libminagent.a", "sdk_static_archive")],
        "sdk": "Public agent.h API; libminagent.a links the same native core into a host.",
    },
    "go": {
        "directory": "bench/agent-go",
        "artifacts": [("build/minagent-go", "cli"), ("build/sdk-host", "sdk_host")],
        "sdk": "Source package API in sdk.go; no separately published library archive.",
    },
    "rust": {
        "directory": "bench/agent-rs",
        "artifacts": [("target/release/minagent-rs", "cli"),
                      ("target/release/examples/sdk_host", "sdk_host")],
        "sdk": "Source library API in src/lib.rs and automation module. Cargo-internal rlib is a build artifact, not a CLI runtime dependency.",
    },
    "zen": {
        "directory": "bench/agent-zen",
        "artifacts": [("build/agent-zen", "cli"), ("build/agent-zen-sdk-host", "sdk_host")],
        "sdk": "Native source module src/sdk.zen linked into a host; no separate .a/.so artifact.",
    },
}


def digest(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def relative(path: Path) -> str:
    try:
        return str(path.relative_to(ROOT))
    except ValueError:
        return str(path)


def file_record(path: Path) -> dict:
    result = {"path": relative(path), "exists": path.is_file()}
    if path.is_symlink():
        result["symlink_target"] = os.readlink(path)
    if path.is_file():
        stat = path.stat()
        result.update(bytes=stat.st_size, sha256=digest(path),
                      mode=oct(stat.st_mode & 0o777), mtime_ns=stat.st_mtime_ns)
    return result


def run(argv: list[str], cwd: Path = ROOT) -> dict:
    result = {"argv": argv, "cwd": str(cwd)}
    try:
        env = dict(os.environ, GOTOOLCHAIN="local", GOPROXY="off", CARGO_NET_OFFLINE="true")
        p = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True,
                           errors="replace", timeout=20, check=False)
        result.update(returncode=p.returncode, stdout=p.stdout, stderr=p.stderr)
    except (OSError, subprocess.TimeoutExpired) as e:
        result.update(returncode=None, error=str(e))
    return result


def command(name: str, fallback: str | None = None) -> str:
    return shutil.which(name) or (fallback if fallback and Path(fallback).exists() else name)


def sources(directory: Path) -> list[dict]:
    found = []
    for base, dirs, names in os.walk(directory, followlinks=False):
        dirs[:] = sorted(d for d in dirs if d not in EXCLUDED)
        for name in sorted(names):
            path = Path(base) / name
            if path.suffix in SOURCE_SUFFIXES or name in SOURCE_NAMES:
                found.append(file_record(path))
    return found


def elf_details(path: Path) -> dict:
    with path.open("rb") as f:
        if f.read(4) != b"\x7fELF":
            return {"applicable": False, "reason": "Not a standalone ELF executable; archive members are not deployed independently."}
    dynamic = run(["readelf", "-d", str(path)])
    linked = run(["ldd", str(path)])
    libraries = []
    for line in linked.get("stdout", "").splitlines():
        match = re.search(r"(?:=>\s+)?(/\S+)\s+\(", line)
        if match:
            lib = Path(match.group(1))
            entry = file_record(lib)
            entry["resolved_path"] = str(lib.resolve())
            libraries.append(entry)
    return {"applicable": True, "readelf": dynamic, "ldd": linked,
            "direct_needed": re.findall(r"\(NEEDED\).*?\[(.*?)\]", dynamic.get("stdout", "")),
            "resolved_libraries": libraries,
            "scope": "Host loader resolution, including transitive dependencies. Sizes are individual host files, never added to CLI bytes. dlopen resources, CA certificates and task tools are not exhaustively enumerated."}


def package_metadata(agent: str, directory: Path, go: str) -> dict:
    if agent == "c":
        return {"pkg_config": {name: run(["pkg-config", "--modversion", name])
                               for name in ["openssl", "jansson", "libnghttp2"]},
                "link_flags": run(["pkg-config", "--libs", "openssl", "jansson", "libnghttp2"])}
    if agent == "go":
        return {"go_mod": (directory / "go.mod").read_text(),
                "go_sum": file_record(directory / "go.sum"),
                "inspected_tool_environment": run([go, "env", "GOOS", "GOARCH", "GOVERSION", "CGO_ENABLED"], directory),
                "scope": "The inspected installed Go command is not necessarily the builder. Per-artifact go version -m records the embedded build toolchain and flags; installed launcher versions may differ from automatically selected build toolchains."}
    if agent == "rust":
        with (directory / "Cargo.toml").open("rb") as f:
            manifest = tomllib.load(f)
        with (directory / "Cargo.lock").open("rb") as f:
            lock = tomllib.load(f)
        return {"manifest": manifest, "lockfile_version": lock.get("version"),
                "locked_packages": lock.get("package", []),
                "scope": "Lockfile packages are dependency resolution metadata, not proof that every package is linked into each artifact."}
    return {"build_file": file_record(directory / "build.zen"),
            "scope": "Native Zen compiler/standard library and linked host libraries; toolchain provenance is recorded separately."}


def zen_provenance(home: Path, base: str) -> dict:
    patch = ROOT / "bench/agent-zen/patches/native-interaction.patch"
    targets = sorted({target for pair in re.findall(r"^diff --git a/(\S+) b/(\S+)$",
                                                     patch.read_text(), re.MULTILINE)
                      for target in pair
                      if not Path(target).is_absolute() and ".." not in Path(target).parts})
    if not targets:
        raise ValueError("Zen patch has no supported relative file headers")
    changed = run(["git", "diff", "--binary", base, "--", *targets], home)
    diff_text = changed.pop("stdout", "")
    changed["diff_sha256"] = hashlib.sha256(diff_text.encode()).hexdigest()
    changed["diff_bytes"] = len(diff_text.encode())
    changed["equals_recorded_patch_bytes"] = patch.exists() and diff_text.encode() == patch.read_bytes()
    return {"directory": str(home), "declared_base_commit": base,
            "head": run(["git", "rev-parse", "HEAD"], home),
            "status": run(["git", "status", "--short"], home),
            "compiler": file_record(home / "zen"), "patch": file_record(patch),
            "patched_sources": [file_record(home / p) for p in targets],
            "reverse_patch_check": run(["git", "apply", "--reverse", "--check", str(patch)], home),
            "base_diff": changed,
            "scope": "Records the installed compiler, source checkout and required standard-library patch without rebuilding. This is provenance evidence, not a reproducible-build attestation tying the compiler executable to its checkout. Older toolchain-patches files in the source inventory are historical and are not asserted as current requirements."}


def markdown(data: dict) -> str:
    lines = ["# Current native feature builds", "", f"Captured {data['captured_at']}.", "",
             "These are the current C, Go, Rust and Zen feature builds. The older runtime/deployment benchmark measured different builds; its timings and footprints must not be attached to these hashes.", "",
             "| Agent | Artifact | Bytes | SHA-256 |", "|---|---|---:|---|"]
    for name, agent in data["agents"].items():
        for art in agent["artifacts"]:
            lines.append(f"| {name} | {art['role']}: `{art['path']}` | {art.get('bytes', 'unavailable'):,} | `{art.get('sha256', 'unavailable')}` |" if art.get("exists") else f"| {name} | {art['role']}: `{art['path']}` | unavailable | unavailable |")
    lines += ["", "Each size is one artifact, not an installed deployment total. SDK hosts are separate example executables; archives are build inputs and are not added to CLI footprint. Source SDKs without a separate library artifact are recorded as source APIs.", "",
              "## SDK and dependency scope", ""]
    for name, agent in data["agents"].items():
        cli = next(a for a in agent["artifacts"] if a["role"] == "cli")
        needed = cli.get("dynamic_linking", {}).get("direct_needed", [])
        linker = cli.get("dynamic_linking", {}).get("ldd", {})
        description = ", ".join(f"`{n}`" for n in needed) or "no DT_NEEDED entries observed; consult recorded loader output"
        lines += [f"- **{name}:** {agent['sdk']} CLI direct ELF dependencies: {description}."]
        if linker.get("returncode") not in (0, None):
            lines += [f"  The loader command returned {linker['returncode']}; its exact output is retained in JSON (a static executable may produce this result)."]
    lines += ["", "`inventory.json` includes artifact hashes, source/build/documentation file hashes, installed tool versions, Cargo manifest/lock packages, Go embedded build information, C pkg-config versions, exact ldd/readelf output and resolved host library hashes. Lockfile entries do not imply all packages are linked. Installed compiler versions describe available tools, not evidence that those tools produced these artifacts. For Go, use each artifact's embedded build information: its build toolchain can differ from both the installed launcher and the command used to inspect it.", "",
              f"Zen toolchain base: `{data['zen_toolchain']['declared_base_commit']}`. Current patch: `{data['zen_toolchain']['patch']['path']}`; SHA-256 `{data['zen_toolchain']['patch'].get('sha256', 'unavailable')}`. The compiler binary, checkout status, modified standard-library source hashes and reverse patch check are recorded. Compiler/source correspondence was not independently rebuilt or attested.", "",
              "## Security and measurement limits", "",
              "All four agents can use files and shell tools with their host account's permissions. These artifacts provide no OS sandbox. Native SDKs execute inside their embedding host process. The inventory is not a vulnerability audit or a statement that a small binary has a small security attack surface.", "",
              "Executable extensions require explicit opt-in and run as trusted host subprocesses. An enabled extension can add its own interpreter, libraries and shell utilities; those dependencies and package resource bytes are additional to the recorded native artifacts. This inventory does not install, execute or audit extension packages, and does not claim an exhaustive deployment footprint for arbitrary extensions.", "",
              "Dynamic loader resolution is specific to this host. Runtime-loaded libraries, CA certificates, shell utilities, task compilers, model endpoints and credential provisioning are not exhaustively enumerated. No full deployment byte total, runtime cost, CPU, memory, latency or feature ranking is inferred here.", "",
              "Collection performed no install, rebuild, network requests or model calls. Source inventories may include existing test files; collection did not execute them. Source and artifact hashes describe the current workspace; they do not alone prove which sources produced a binary.", "",
              f"Files remained unchanged during collection: **{str(data['consistency']['unchanged']).lower()}**. Missing/ambiguous artifacts: **{len(data['warnings'])}**.", ""]
    lines.extend(f"- {warning}" for warning in data["warnings"])
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--zen-toolchain", type=Path, default=Path("/home/ubuntu/zenc"))
    parser.add_argument("--zen-base", default=ZEN_BASE)
    parser.add_argument("--rust-sdk-library", type=Path,
                        help="Explicit Cargo-internal rlib; otherwise record only an unambiguous single matching archive.")
    args = parser.parse_args()
    go = command("go", "/home/ubuntu/.local/go/bin/go")
    data = {"schema_version": 1, "captured_at": dt.datetime.now(dt.timezone.utc).isoformat(),
            "repository": str(ROOT), "collector": file_record(Path(__file__).resolve()),
            "host": {"system": platform.system(), "release": platform.release(),
                                               "machine": platform.machine(), "python": platform.python_version()},
            "repository_head": run(["git", "rev-parse", "HEAD"]),
            "tool_versions": {"gcc": run(["gcc", "--version"]),
                              "go_inspection_command": run([go, "version"]),
                              "go_usr_local_launcher": run(["/usr/local/go/bin/go", "version"]),
                              "rustc": run([command("rustc", "/home/ubuntu/.cargo/bin/rustc"), "--version", "--verbose"]),
                              "cargo": run([command("cargo", "/home/ubuntu/.cargo/bin/cargo"), "--version"]),
                              "ldd": run(["ldd", "--version"])},
            "agents": {}, "warnings": []}
    tracked = []
    for name, spec in AGENTS.items():
        directory = ROOT / spec["directory"]
        artifacts = [(directory / p, role) for p, role in spec["artifacts"]]
        if name == "rust":
            libraries = ([args.rust_sdk_library.resolve()] if args.rust_sdk_library else
                         sorted((directory / "target/release/deps").glob("libminagent_rs-*.rlib")))
            if len(libraries) == 1:
                artifacts.append((libraries[0], "cargo_internal_sdk_archive"))
            else:
                data["warnings"].append(f"Rust SDK archive selection has {len(libraries)} candidates; pass --rust-sdk-library to identify the current build. No archive attributed automatically.")
        agent = {"directory": spec["directory"], "sdk": spec["sdk"],
                 "sources": sources(directory), "artifacts": [],
                 "package_metadata": package_metadata(name, directory, go)}
        for path, role in artifacts:
            art = file_record(path)
            art["role"] = role
            if art["exists"]:
                art["dynamic_linking"] = elf_details(path)
                if name == "go":
                    art["embedded_build_info"] = run([go, "version", "-m", str(path)])
            else:
                data["warnings"].append(f"Missing {name} {role}: {path}")
            agent["artifacts"].append(art)
        tracked.extend(agent["sources"] + agent["artifacts"])
        data["agents"][name] = agent
    data["zen_toolchain"] = zen_provenance(args.zen_toolchain.resolve(), args.zen_base)
    if data["zen_toolchain"]["reverse_patch_check"].get("returncode") != 0:
        data["warnings"].append("Zen patch reverse check failed; inspect toolchain provenance before attributing the recorded patch to this checkout.")
    if not data["zen_toolchain"]["base_diff"]["equals_recorded_patch_bytes"]:
        data["warnings"].append("Zen recorded patch differs from the checkout's base diff across its listed files.")
    tracked.extend([data["zen_toolchain"]["compiler"], data["zen_toolchain"]["patch"],
                    *data["zen_toolchain"]["patched_sources"]])
    changed = []
    for before in tracked:
        path = Path(before["path"])
        after = file_record(path if path.is_absolute() else ROOT / path)
        if any(before.get(k) != after.get(k) for k in ("exists", "bytes", "sha256", "symlink_target")):
            changed.append(before["path"])
    data["consistency"] = {"unchanged": not changed, "changed_paths": sorted(set(changed))}
    data["completed_at"] = dt.datetime.now(dt.timezone.utc).isoformat()
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "inventory.json").write_text(json.dumps(data, indent=2) + "\n")
    (args.output / "README.md").write_text(markdown(data))
    print(f"Wrote {args.output / 'inventory.json'} and README.md; unchanged={not changed}; warnings={len(data['warnings'])}")
    return 1 if changed or data["warnings"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
