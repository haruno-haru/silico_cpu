# silico_cpu

Read-only CPU topology, heterogeneous core/cluster detection, ISA feature
probing, memory geometry, and process affinity for Erlang, Elixir, and Gleam.

Ships as a single zero-dependency Hex package (`mix`, `rebar3`, `gleam`) with an
optional C11 NIF, pure-Erlang OS probes, and a sandbox-safe BEAM fallback.

```elixir
iex> {:ok, summary} = Silico.CPU.format_topology(); IO.puts(summary)
Silico.CPU (macos/aarch64, method=nif)
  Brand:    Apple A18 Pro
  Memory:   page=16384 B, cache_line=128 B, model=weak
  ISA:      profile=armv9.2-a, features=[aes,bf16,bti,crc32,dit,dotprod,fcma,fhm,flagm,flagm2,fp16,frintts,i8mm,jscvt,lse,lse2,neon,paca,pmull,rcpc,rcpc2,sb,sha1,sha2,sha3,sha512,sme,sme2,sme_f64f64,sme_i16i64] vlen=128b sme_svl=512b
  CPUs:     logical=6, physical=6, hybrid=true
  Affinity: cpus=[0-5], model=qos_tiers
  Perf Levels (fastest-first):
    [0] Performance (performance) cpus=[4-5] phys=2 max=4.04GHz L2=16MiB
    [1] Efficiency (efficiency) cpus=[0-3] phys=4 max=2.42GHz L2=4MiB
  Clusters:
    cluster 0 (tier=0 die=0 type=P src=iokit): cpus=[4-5]
    cluster 1 (tier=1 die=0 type=E src=iokit): cpus=[0-3]
:ok
```

<details>
<summary>Show full topology output</summary>

```elixir
iex> Silico.CPU.topology()
{:ok,
 #Silico.CPU.Types.Topology<
   probe: %Silico.CPU.Types.Probe{method: :nif, warnings: []},
   host: %Silico.CPU.Types.Host{
     os: :macos,
     arch: :aarch64,
     endian: :little,
     ptr_bits: 64,
     brand: "Apple A18 Pro",
     vendor: nil,
     libc_abi: nil
   },
   memory: %Silico.CPU.Types.Memory{page_size: 16384, cache_line_size: 128, memory_model: :weak},
   isa: %Silico.CPU.Types.ISA{
     profile: "armv9.2-a",
     vlen_bits: 128,
     sme_svl_bits: 512,
     features: [:aes, :bf16, :bti, :crc32, :dit, :dotprod, :fcma, :fhm, :flagm, :flagm2, :fp16,
      :frintts, :i8mm, :jscvt, :lse, :lse2, :neon, :paca, :pmull, :rcpc, :rcpc2, :sb, :sha1,
      :sha2, :sha3, :sha512, :sme, :sme2, :sme_f64f64, :sme_i16i64],
     vendor_extensions: []
   },
   is_hybrid: true,
   logical_cpus: 6,
   physical_cores: 6,
   packages: 1,
   dies: 1,
   affinity: %Silico.CPU.Types.Affinity{
     scheduling_model: :qos_tiers,
     cgroup_cpu_quota: nil,
     beam_schedulers: %{dirty_cpu_schedulers_online: 6, schedulers_online: 6, schedulers: 6},
     cpu_ids: [0, 1, 2, 3, 4, 5]
   },
   perf_levels: [
     %Silico.CPU.Types.PerfLevel{
       rank: 0,
       name: "Performance",
       role: :performance,
       microarch: nil,
       capacity: nil,
       max_freq_khz: 4044000,
       physical_cores: 2,
       logical_cpus: 2,
       l1i_bytes: 196608,
       l1d_bytes: 131072,
       l2_bytes: 16777216,
       cpus_per_l2: 2,
       cpu_ids: [4, 5]
     },
     %Silico.CPU.Types.PerfLevel{
       rank: 1,
       name: "Efficiency",
       role: :efficiency,
       microarch: nil,
       capacity: nil,
       max_freq_khz: 2424000,
       physical_cores: 4,
       logical_cpus: 4,
       l1i_bytes: 131072,
       l1d_bytes: 65536,
       l2_bytes: 4194304,
       cpus_per_l2: 4,
       cpu_ids: [0, 1, 2, 3]
     }
   ],
   clusters: [
     %Silico.CPU.Types.Cluster{
       id: 0,
       package_id: 0,
       die_id: 0,
       perf_level_rank: 0,
       cluster_type: "P",
       clock_domain_id: 0,
       source: :iokit,
       cpu_ids: [4, 5],
       shared_cache_ids: [0]
     },
     %Silico.CPU.Types.Cluster{
       id: 1,
       package_id: 0,
       die_id: 0,
       perf_level_rank: 1,
       cluster_type: "E",
       clock_domain_id: 1,
       source: :iokit,
       cpu_ids: [0, 1, 2, 3],
       shared_cache_ids: [1]
     }
   ],
   caches: [
     %Silico.CPU.Types.Cache{
       id: 0,
       level: 2,
       type: :unified,
       size_bytes: 16777216,
       line_size_bytes: 128,
       shared_cpu_ids: [4, 5]
     },
     %Silico.CPU.Types.Cache{
       id: 1,
       level: 2,
       type: :unified,
       size_bytes: 4194304,
       line_size_bytes: 128,
       shared_cpu_ids: [0, 1, 2, 3]
     }
   ],
   clock_domains: [
     %Silico.CPU.Types.ClockDomain{
       id: 0,
       min_freq_khz: 744000,
       max_freq_khz: 4044000,
       cpu_ids: [4, 5]
     },
     %Silico.CPU.Types.ClockDomain{
       id: 1,
       min_freq_khz: 816000,
       max_freq_khz: 2424000,
       cpu_ids: [0, 1, 2, 3]
     }
   ],
   numa_nodes: [],
   cpus: [
     %Silico.CPU.Types.LogicalCPU{
       id: 0,
       online: true,
       schedulable: true,
       package_id: 0,
       die_id: 0,
       cluster_id: 1,
       core_id: 0,
       numa_node: nil,
       perf_level_rank: 1,
       capacity: nil,
       microarch: nil,
       midr: nil,
       min_freq_khz: 816000,
       max_freq_khz: 2424000,
       clock_domain_id: 1
     },
     %Silico.CPU.Types.LogicalCPU{
       id: 1,
       online: true,
       schedulable: true,
       package_id: 0,
       die_id: 0,
       cluster_id: 1,
       core_id: 1,
       numa_node: nil,
       perf_level_rank: 1,
       capacity: nil,
       microarch: nil,
       midr: nil,
       min_freq_khz: 816000,
       max_freq_khz: 2424000,
       clock_domain_id: 1
     },
     %Silico.CPU.Types.LogicalCPU{
       id: 2,
       online: true,
       schedulable: true,
       package_id: 0,
       die_id: 0,
       cluster_id: 1,
       core_id: 2,
       numa_node: nil,
       perf_level_rank: 1,
       capacity: nil,
       microarch: nil,
       midr: nil,
       min_freq_khz: 816000,
       max_freq_khz: 2424000,
       clock_domain_id: 1
     },
     %Silico.CPU.Types.LogicalCPU{
       id: 3,
       online: true,
       schedulable: true,
       package_id: 0,
       die_id: 0,
       cluster_id: 1,
       core_id: 3,
       numa_node: nil,
       perf_level_rank: 1,
       capacity: nil,
       microarch: nil,
       midr: nil,
       min_freq_khz: 816000,
       max_freq_khz: 2424000,
       clock_domain_id: 1
     },
     %Silico.CPU.Types.LogicalCPU{
       id: 4,
       online: true,
       schedulable: true,
       package_id: 0,
       die_id: 0,
       cluster_id: 0,
       core_id: 4,
       numa_node: nil,
       perf_level_rank: 0,
       capacity: nil,
       microarch: nil,
       midr: nil,
       min_freq_khz: 744000,
       max_freq_khz: 4044000,
       clock_domain_id: 0
     },
     %Silico.CPU.Types.LogicalCPU{
       id: 5,
       online: true,
       schedulable: true,
       package_id: 0,
       die_id: 0,
       cluster_id: 0,
       core_id: 5,
       numa_node: nil,
       perf_level_rank: 0,
       capacity: nil,
       microarch: nil,
       midr: nil,
       min_freq_khz: 744000,
       max_freq_khz: 4044000,
       clock_domain_id: 0
     }
   ],
   ...
 >}
```

</details>

## Quick Start

### Elixir (`mix`)

```elixir
# mix.exs
def deps do
  [{:silico_cpu, "~> 0.1.6"}]
end
```

```elixir
{:ok, summary} = Silico.CPU.format_topology()
IO.puts(summary)

{:ok, topo} = Silico.CPU.topology()
{:ok, cpu0} = Silico.CPU.logical_cpu(topo, 0)
has_bf16? = Silico.CPU.has_feature?(topo, :bf16)

{:ok, aff} = Silico.CPU.affinity()                     # always probes live
{:ok, fresh} = Silico.CPU.topology(force_refresh: true)
{:ok, caps} = Silico.CPU.capabilities(topo)
{:ok, sct} = Silico.CPU.beam_sct(topo)
json = Jason.encode!(topo)                             # also supports Elixir 1.18+ JSON.encode!/1
```

### Erlang (`rebar3`)

```erlang
%% rebar.config
{deps, [{silico_cpu, "0.1.6"}]}.
```

```erlang
{ok, Summary} = silico_cpu:format_topology(),
io:format("~ts~n", [Summary]),

{ok, Topo} = silico_cpu:topology(),
{ok, Cpu0} = silico_cpu:logical_cpu(Topo, 0),
HasBf16    = silico_cpu:has_feature(Topo, bf16),

{ok, Aff}   = silico_cpu:affinity(),                   %% always probes live
{ok, Fresh} = silico_cpu:topology(#{force_refresh => true}),
{ok, Caps}  = silico_cpu:capabilities(Topo),
{ok, Sct}   = silico_cpu:beam_sct(Topo),
Json        = iolist_to_binary(json:encode(Topo)).     %% OTP 27+ stdlib json
```

### Gleam (`gleam`)

```toml
# gleam.toml
[dependencies]
silico_cpu = ">= 0.1.0 and < 1.0.0"
```

```gleam
import silico/cpu
import silico/cpu/types.{Auto, Beam}

pub fn inspect() {
  let assert Ok(summary) = cpu.format_topology()
  let assert Ok(topo) = cpu.topology()
  let cpu0 = cpu.logical_cpu(topo, 0)
  let has_bf16 = cpu.has_feature(topo, "bf16")
  let assert Ok(aff) = cpu.affinity()
  let assert Ok(fresh) = cpu.refresh_topology(Auto)
  let assert Ok(caps) = cpu.capabilities()
  let assert Ok(beam_only) = cpu.topology_with(Beam)
  #(summary, topo, cpu0, has_bf16, aff, fresh, caps, beam_only)
}
```

## What It Probes

- **Performance tiers (`perf_levels`)**: ranked fastest-first (`rank: 0` is fastest), grouped by hardware core class rather than per-core boost jitter.
- **Clusters, caches, and clock domains (`clusters`, `caches`, `clock_domains`)**: `IOKit` sub-clusters and `pmgr` DVFS clock domains on macOS; Linux `sysfs` topology clusters, DVFS `related_cpus` domains, and shared caches.
- **ISA (`isa`)**: cumulative architecture `profile`, cross-core safe `features`, separate `vendor_extensions`, SIMD width (`vlen_bits`), SME streaming width (`sme_svl_bits`), and ARM64 generic timer frequency (`cntfrq_hz`).
- **Memory (`memory`)**: kernel page size, cache line size, and memory model (`weak` / `tso`).
- **Affinity and quotas (`affinity`)**: schedulable process affinity CPUs intersected with online CPUs and `cpuset`, Linux cgroup v2/v1 CPU quota, OS scheduling model, and BEAM scheduler counts.
- **Projections**: flat namespaced `capabilities/0,1` (`cpu.*`, `topology.*`, `mem.*`, `abi.*`) and Erlang `+sct` strings via `beam_sct/0,1`. Returned maps and Elixir structs are directly JSON-encodable (`Jason.encode!/1` when `:jason` is installed, Elixir 1.18+ `JSON.encode!/1`, and OTP 27+ `json:encode/1`).

## Caching and IDs

- `topology/0,1` caches successful, non-degraded snapshots per probe method in `persistent_term` (written only on change; zero-copy reads, no supervisor needed). Errors and degraded fallbacks are never cached.
- Pass `force_refresh: true` (Erlang `#{force_refresh => true}`, Gleam `cpu.refresh_topology(Auto)`) to re-probe after CPU hotplug, VM migration, or container rescaling.
- `affinity/0` and `affinity/1` (options form) always probe live without touching the cache; passing a topology snapshot to `affinity/1` reads its recorded affinity.
- `perf_levels`, `clusters`, `caches`, and `clock_domains` use dense `0..N-1` IDs. OS `cpus` and `numa_nodes` IDs may have gaps; look up logical CPUs with `logical_cpu/2`.

## Probe Methods and Disabling the NIF

| Method | Behavior |
| --- | --- |
| `auto` (default) | Uses C11 NIF if loaded, then `pure_erlang`, then `beam`. |
| `nif` | Optional C11 NIF (`sysctlbyname` + `IOKit` on macOS; `sysfs`, `sched_getaffinity`, `getauxval`/`CPUID`/`prctl`, NUMA, and cgroups on Linux). |
| `pure_erlang` | No C code; reads Linux `sysfs`/`/proc` via `prim_file` or macOS `/usr/sbin/sysctl` in an isolated helper process. |
| `beam` | Pure `erlang:system_info/1` fallback; safe for Wasm and strict sandboxes. |

NIF opt-out precedence (highest to lowest):

1. `SILICO_CPU_NO_NIF` (`1`/`true`/`yes` disables; `0`/`false`/`no` enables, overriding config/target)
2. `SILICO_CPU_PURE_ERLANG` (same tri-state override)
3. `MIX_TARGET` or `REBAR_TARGET` containing `wasm`
4. App config: `config :silico_cpu, nif: false` (Elixir `config.exs` / `runtime.exs`) or `[{silico_cpu, [{nif, false}]}]` (Erlang `sys.config`)
5. Default: download a SHA-256 verified prebuilt NIF (for `mix` and `rebar3` on Linux glibc/musl and macOS `aarch64`/`x86_64`, no C compiler required), falling back to local C compilation and then `pure_erlang` if no C toolchain is available. Set `SILICO_CPU_BUILD_FROM_SOURCE=1` to skip prebuilt downloads, or `SILICO_CPU_REQUIRE_NIF=1` to fail the build if the NIF cannot be installed. `gleam build` does not invoke `Makefile` hooks, so pure-Gleam projects run on `pure_erlang` without native hooks by default.

## Platform Support

- **Live hardware tested**: macOS (`aarch64`), Linux (`aarch64`, `x86_64`, `riscv64`).
- **Fixture tested**: hybrid `x86_64` (SMT, cgroup quotas, multi-NUMA/sub-NUMA `+sct`), heterogeneous `riscv64` / `riscv32`, and `wasm32`/`wasm64` fallback.

## License

Apache License 2.0 -- see [LICENSE](LICENSE).
