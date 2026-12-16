# Changelog

All notable changes to `silico_cpu` are documented in this file.

## [0.1.1] - 2026-12-16

### Added
- macOS Apple Silicon DVFS CPU min/max frequency and clock-domain detection via IOKit `pmgr` (`acc-clusters`, `perf-domains`, and `voltage-states*` / `voltage-states*-sram`, supporting both Hz and kHz encodings across generations while gracefully omitting frequencies inside macOS VMs).
- macOS Intel `hw.cpufrequency_min` / `hw.cpufrequency_max` frequency detection in both the C11 NIF and pure-Erlang `sysctl` probes.

### Fixed
- Cross-compilation support for Nerves and Buildroot toolchains: detect target OS/arch from `$(CC) -dumpmachine`, resolve `CROSSCOMPILE` prefixes with or without a trailing hyphen, forward `CPPFLAGS`/`CFLAGS`/`LDFLAGS`/`ERL_CFLAGS`/`NERVES_SDK_SYSROOT`, skip host prebuilt downloads during cross-builds, and align 64-bit Linux ELF `PT_LOAD` segments to 64 KiB for 4 KiB / 16 KiB / 64 KiB page-size kernels.

## [0.1.0] - 2026-12-15

### Added
- Single unified zero-dependency Hex package (`silico_cpu`) supporting Erlang (`rebar3`), Elixir (`mix`), and Gleam (`gleam`) from one repository root.
- Stateless read-only C11 NIF (`c_src/silico_cpu_nif.c`) probing macOS (`sysctlbyname` + `IOKit` per-CPU clusters) and Linux (`sysfs`, `possible`-sized dynamic `CPU_ALLOC` `sched_getaffinity(getpid(), ...)`, `getauxval`, `prctl` SVE/SME vector lengths, `CPUID` + `XGETBV`, NUMA, cgroup v2/v1 ancestor walks).
- Pure-Erlang Linux probe (`prim_file` `sysfs`, `/proc/self/auxv`, `/proc/sys/abi/{sve,sme}_default_vector_length`, `/proc/cpuinfo`, `/proc/self/status`, NUMA, cgroup) and isolated pure-Erlang macOS `sysctl` probe.
- Zero-copy versioned `persistent_term` snapshot caching (written only when changed, never caching errors or degraded fallbacks), explicit `force_refresh` (`refresh_topology/1` in Gleam), and always-live `affinity/0,1`.
- Snapshot-only query helpers `logical_cpu/2` and `has_feature/2` (`has_feature?/2` in Elixir).
- Zero-dependency pure-Erlang prebuilt NIF fetcher (`scripts/fetch_nif.erl`) shared by `mix` and `rebar3` with strict SHA-256 verification (`checksums.sha256`), proxy/TLS support, content-addressed caching, and seamless fallback to local C compilation (`SILICO_CPU_BUILD_FROM_SOURCE=1`) or `pure_erlang`.
- Sandbox-safe pure BEAM VM fallback (`method: :beam`) and tri-state env-over-config NIF opt-out (`SILICO_CPU_NO_NIF` > `SILICO_CPU_PURE_ERLANG` > Wasm targets > `config :silico_cpu, nif: false`).
- Fastest-first heterogeneous tier ranking, cluster/cache/clock/NUMA model, cumulative ISA feature detection, open namespaced `capabilities/0,1` projection, `format_topology/0,1`, JSON-encodable topology structures (including optional `Jason.Encoder` and Elixir `JSON.Encoder`), and ERTS-validated `beam_sct/0,1`.
