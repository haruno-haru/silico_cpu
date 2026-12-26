# Changelog

All notable changes to `silico_cpu` are documented in this file.

## [0.1.6] - 2026-12-26

### Added
- ARM64 architectural counter frequency probing (`cntfrq_hz` via `CNTFRQ_EL0` / Linux sysfs / DeviceTree) exposed consistently across Erlang, Elixir, and Gleam types with full C NIF and `pure_erlang` parity.
- Android SoC host and CPU vendor/model detection (DeviceTree/sysfs and `ro.soc.*` / `ro.hardware` normalization) across both C NIF and `pure_erlang` backends.

## [0.1.5] - 2026-12-24

### Added
- ARM64 `MIDR_EL1` implementer vendor inference (`infer_arm_vendor/3`, `decode_arm_implementer/1`, `decode_midr_vendor/1`) prioritizing ranked online CPUs when explicit OS vendor strings are absent.
- NVIDIA ARM64 `MIDR_EL1` implementer `0x4E` decoding (`Denver`, `Denver 2`, `Carmel`) for Jetson SoCs with full C NIF and `pure_erlang` parity.

## [0.1.4] - 2026-12-21

### Added
- Full Linux RISC-V hardware probing across both the C11 NIF and pure-Erlang paths: `SYS_riscv_hwprobe` (all upstream `IMA_EXT_0` and `IMA_EXT_1` extension bits, `BASE_BEHAVIOR_IMA`, and vendor/arch/imp IDs), `/proc/self/auxv` (`AT_HWCAP`, `AT_L1I/L1D/L2_CACHESIZE`, and `AT_L1I/L1D/L2_CACHEGEOMETRY`), per-hart `hart isa`/`uarch`/`mvendorid`/`marchid`/`mimpid` parsing, JEDEC JEP106 `mvendorid` decoding, and `/proc/device-tree/model` brand fallback.
- Ratified little-endian `rva22u64` and `rva23u64` profile inference with full mandatory extension checks (`B` -> `zba`/`zbb`/`zbs`, `zicbop`, `supm` via authoritative `SYS_riscv_hwprobe` `EXT_SUPM`).

### Fixed
- Gate Linux RISC-V standard vector features (`v1_0`, `zv*`, `zve*`) fail-closed on process-wide `AT_HWCAP` bit 21 (`COMPAT_HWCAP_ISA_V`), keep `supm` fail-closed without authoritative `SYS_riscv_hwprobe` `EXT_SUPM`, suppress `isa.profile` on `AT_HWCAP`-only fallback, and filter XLEN-specific extensions (`supm` on RV32; `zcf`/`zilsd`/`zclsd` on RV64).
- Align bounded 255-byte `EINTR`-safe `/proc/device-tree/model` reads, `EIO`/CRLF-safe `/proc/cpuinfo` truncation handling, UTF-8/JSON sanitization for `dt_model`/`uarch`/`x*` vendor extensions, online-only CPU ISA intersection, and RISC-V cache-line precedence across NIF and `pure_erlang`.
- Bump internal `persistent_term` snapshot version (`?SNAPSHOT_VSN = 2`) for clean hot code upgrades.

## [0.1.3] - 2026-12-18

### Added
- Expanded `x86_64` CPUID leaf 7.0/7.1 and macOS `sysctl` ISA feature detection (`avx512_ifma`, `avx512_vbmi`, `avx512_vbmi2`, `avx512_bitalg`, `avx512_vpopcntdq`, `gfni`, `vaes`, `vpclmulqdq`, `sha512`, `sm3`, `sm4`, `amx_fp16`, `avx_ifma`).
- Expanded ARM64 Linux `HWCAP`/`HWCAP2` and macOS Darwin `hw.optional.arm.*` ISA detection (SVE2p1/2p2/crypto/B16B16/F16MM, SME matrix/FP8/LUTv2 sub-features, FP8/FPMR/LUT/FAMINMAX, MTE3/4, PAuth2/FPAC, RDM, DPB/DPB2, LSE128, RCPC3, CSSC, MOPS, RNG) with full C11 NIF and pure-Erlang parity.
- Expanded RISC-V ISA parsing across `riscv64` and `riscv32` multi-letter `z*` extensions.

## [0.1.2] - 2026-12-16

### Added
- Support for Intel 3-tier hybrid PMU low-power core lists (`/sys/devices/cpu_lowpower/cpus`) alongside `cpu_core` and `cpu_atom`.
- Shared L3 cache cluster grouping (`sysfs_cache`) on Linux when `topology/cluster_id` is absent or invalid and DVFS policies are per-CPU (such as multi-CCD `amd-pstate` systems).

### Fixed
- Linux `>= 6.13` `x86_64` `cpu_capacity` handling: always group `x86_64` performance tiers by architectural signals (`core_hint`, `microarch`, L2/L3 cache sizes) instead of collapsing asymmetric-cache CPUs on uniform `1024` capacity or splitting homogeneous CPUs on ITMT favored-core capacity jitter.
- Filter invalid Linux topology sentinel IDs (`0xffff` / `0xffffffff`), prevent per-CPU DVFS policies (`amd-pstate` / `intel_pstate`) from creating one cluster per logical CPU, and omit per-cluster `clock_domain_id` when cluster CPUs do not share a single clock domain.
- Gate `x86_64` `avx10` on OS AVX-512 state (`XCR0[7:5]`) plus CPUID leaf `0x24`, gate macOS `avx512*` sub-features on `hw.optional.avx512f`, avoid fabricating `vlen_bits = 128` under Rosetta or when ARM64 `prctl(PR_SVE_GET_VL)` fails, and add `/sys/devices/system/cpu/online` fallback in the C NIF.
- Populate `numa_nodes` in pure BEAM / flat topologies, prefer `logical_processors_available` over `logical_processors_online`, pair hyper-threaded `core_id`s in macOS flat synthesis, and fix hybrid `hint_priority` ordering (`p_core > arm > e_core > lp_e_core`).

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
