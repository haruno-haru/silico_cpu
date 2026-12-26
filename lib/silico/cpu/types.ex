defmodule Silico.CPU.Types do
  @moduledoc """
  Structured types returned by `Silico.CPU`.
  """

  defmodule Probe do
    @moduledoc "Metadata describing how the CPU snapshot was collected."
    @enforce_keys [:method]
    defstruct [:method, warnings: []]

    @type method :: :nif | :pure_erlang | :beam
    @type t :: %__MODULE__{
            method: method(),
            warnings: [String.t()]
          }
  end

  defmodule Host do
    @moduledoc "Host OS, architecture, endianness, pointer width, and branding."
    @enforce_keys [:os, :arch, :endian, :ptr_bits]
    defstruct [:os, :arch, :endian, :ptr_bits, :brand, :vendor, :libc_abi]

    @type t :: %__MODULE__{
            os: atom(),
            arch: atom(),
            endian: :little | :big,
            ptr_bits: 32 | 64 | pos_integer(),
            brand: String.t() | nil,
            vendor: String.t() | nil,
            libc_abi: String.t() | nil
          }
  end

  defmodule Memory do
    @moduledoc "Memory granule, cache line size, and architectural memory ordering model."
    defstruct [:page_size, :cache_line_size, :memory_model]

    @type t :: %__MODULE__{
            page_size: pos_integer() | nil,
            cache_line_size: pos_integer() | nil,
            memory_model: :weak | :tso | nil
          }
  end

  defmodule ISA do
    @moduledoc """
    Structured ISA description.

    Standard `features` represent the safe cross-core intersection across online CPUs
    (intersecting CPUID + XGETBV with `/proc/cpuinfo` on Linux x86_64, kernel-sanitized
    HWCAPs on Linux ARM64, and cross-hart `isa` strings on RISC-V). On Linux x86_64,
    `amx_*` flags reflect OS XSTATE support; per-process tile execution also requires
    `arch_prctl(ARCH_REQ_XCOMP_PERM)`. On Linux RISC-V, vector features (`v1_0`, `zv*`,
    `zve*`) are gated fail-closed on process-wide `AT_HWCAP` bit 21
    (`COMPAT_HWCAP_ISA_V`), avoiding VM-wide caching of per-thread
    `prctl(PR_RISCV_V_GET_CONTROL)` state. Userspace pointer masking (`supm`) is
    kernel-gated by `CONFIG_RISCV_ISA_SUPM` independently of `/proc/cpuinfo`
    `ssnpm`/`smnpm` flags, so it requires authoritative `SYS_riscv_hwprobe` `EXT_SUPM`
    (or an explicit `supm` token when `IMA_EXT_0` is unavailable; authoritative
    `IMA_EXT_0` without `EXT_SUPM` vetoes `supm`), and `AT_HWCAP`-only fallback omits
    `profile`. Vendor-specific extensions are segregated into
    `vendor_extensions`, vector width (`vlen_bits`) is kept separate from streaming
    matrix width (`sme_svl_bits`), and `cntfrq_hz` reports the ARM64 architectural
    generic timer frequency (`CNTFRQ_EL0`) in Hz when available.
    """
    defstruct [
      :profile,
      :vlen_bits,
      :sme_svl_bits,
      :cntfrq_hz,
      features: [],
      vendor_extensions: []
    ]

    @type t :: %__MODULE__{
            profile: String.t() | nil,
            features: [atom()],
            vendor_extensions: [String.t()],
            vlen_bits: pos_integer() | nil,
            sme_svl_bits: pos_integer() | nil,
            cntfrq_hz: pos_integer() | nil
          }
  end

  defmodule PerfLevel do
    @moduledoc "Heterogeneous performance tier ranked fastest-first (`rank: 0` is fastest)."
    @enforce_keys [:rank, :role, :physical_cores, :logical_cpus]
    defstruct [
      :rank,
      :name,
      :role,
      :microarch,
      :capacity,
      :max_freq_khz,
      :physical_cores,
      :logical_cpus,
      :l1i_bytes,
      :l1d_bytes,
      :l2_bytes,
      :cpus_per_l2,
      cpu_ids: []
    ]

    @type role :: :super | :performance | :efficiency | :homogeneous
    @type t :: %__MODULE__{
            rank: non_neg_integer(),
            name: String.t() | nil,
            role: role(),
            microarch: String.t() | nil,
            capacity: pos_integer() | nil,
            max_freq_khz: pos_integer() | nil,
            physical_cores: pos_integer(),
            logical_cpus: pos_integer(),
            cpu_ids: [non_neg_integer()],
            l1i_bytes: pos_integer() | nil,
            l1d_bytes: pos_integer() | nil,
            l2_bytes: pos_integer() | nil,
            cpus_per_l2: pos_integer() | nil
          }
  end

  defmodule Cluster do
    @moduledoc "Physical CPU cluster grouping with explicit provenance (`source`)."
    @enforce_keys [:id, :package_id, :die_id, :perf_level_rank, :source]
    defstruct [
      :id,
      :package_id,
      :die_id,
      :perf_level_rank,
      :cluster_type,
      :clock_domain_id,
      :source,
      cpu_ids: [],
      shared_cache_ids: []
    ]

    @type t :: %__MODULE__{
            id: non_neg_integer(),
            package_id: non_neg_integer(),
            die_id: non_neg_integer(),
            perf_level_rank: non_neg_integer(),
            cluster_type: String.t() | nil,
            cpu_ids: [non_neg_integer()],
            shared_cache_ids: [non_neg_integer()],
            clock_domain_id: non_neg_integer() | nil,
            source: atom()
          }
  end

  defmodule Cache do
    @moduledoc "Deduplicated CPU cache domain."
    @enforce_keys [:id, :level, :type]
    defstruct [:id, :level, :type, :size_bytes, :line_size_bytes, shared_cpu_ids: []]

    @type t :: %__MODULE__{
            id: non_neg_integer(),
            level: pos_integer(),
            type: :instruction | :data | :unified,
            size_bytes: non_neg_integer() | nil,
            line_size_bytes: pos_integer() | nil,
            shared_cpu_ids: [non_neg_integer()]
          }
  end

  defmodule ClockDomain do
    @moduledoc "DVFS clock sharing domain (`cpufreq/related_cpus` on Linux, `IOKit` `pmgr` on macOS)."
    @enforce_keys [:id]
    defstruct [:id, :min_freq_khz, :max_freq_khz, cpu_ids: []]

    @type t :: %__MODULE__{
            id: non_neg_integer(),
            min_freq_khz: pos_integer() | nil,
            max_freq_khz: pos_integer() | nil,
            cpu_ids: [non_neg_integer()]
          }
  end

  defmodule NumaNode do
    @moduledoc "NUMA node CPU membership and relative distance vector."
    @enforce_keys [:id]
    defstruct [:id, cpu_ids: [], distances: []]

    @type t :: %__MODULE__{
            id: non_neg_integer(),
            cpu_ids: [non_neg_integer()],
            distances: [non_neg_integer()]
          }
  end

  defmodule LogicalCPU do
    @moduledoc """
    Per-logical-CPU topology, microarchitecture, capacity, and frequency metadata.

    For offline CPUs (`online: false`), `cluster_id` and `perf_level_rank` hold
    placeholder `0` values and those CPUs are excluded from active `perf_levels`
    and `clusters` membership lists.
    """
    @enforce_keys [
      :id,
      :online,
      :schedulable,
      :package_id,
      :die_id,
      :cluster_id,
      :core_id,
      :perf_level_rank
    ]
    defstruct [
      :id,
      :online,
      :schedulable,
      :package_id,
      :die_id,
      :cluster_id,
      :core_id,
      :numa_node,
      :perf_level_rank,
      :capacity,
      :microarch,
      :midr,
      :min_freq_khz,
      :max_freq_khz,
      :clock_domain_id
    ]

    @type t :: %__MODULE__{
            id: non_neg_integer(),
            online: boolean(),
            schedulable: boolean(),
            package_id: non_neg_integer(),
            die_id: non_neg_integer(),
            cluster_id: non_neg_integer(),
            core_id: non_neg_integer(),
            numa_node: non_neg_integer() | nil,
            perf_level_rank: non_neg_integer(),
            capacity: pos_integer() | nil,
            microarch: String.t() | nil,
            midr: non_neg_integer() | nil,
            min_freq_khz: pos_integer() | nil,
            max_freq_khz: pos_integer() | nil,
            clock_domain_id: non_neg_integer() | nil
          }
  end

  defmodule CgroupQuota do
    @moduledoc "Container cgroup CPU quota (`cpu.max` / `cfs_quota_us`)."
    @enforce_keys [:quota_us, :period_us, :effective_cpus]
    defstruct [:quota_us, :period_us, :effective_cpus]

    @type t :: %__MODULE__{
            quota_us: pos_integer(),
            period_us: pos_integer(),
            effective_cpus: float()
          }
  end

  defmodule Affinity do
    @moduledoc "Read-only OS affinity, cgroup quota, scheduling model, and BEAM scheduler counts."
    @enforce_keys [:scheduling_model, :beam_schedulers]
    defstruct [:scheduling_model, :cgroup_cpu_quota, :beam_schedulers, cpu_ids: []]

    @type scheduling_model :: :hard_affinity | :qos_tiers | :virtual
    @type t :: %__MODULE__{
            cpu_ids: [non_neg_integer()],
            cgroup_cpu_quota: CgroupQuota.t() | nil,
            scheduling_model: scheduling_model(),
            beam_schedulers: %{
              schedulers: pos_integer(),
              schedulers_online: pos_integer(),
              dirty_cpu_schedulers_online: non_neg_integer()
            }
          }
  end

  defmodule Topology do
    @moduledoc "Complete read-only CPU topology, ISA, memory granule, and affinity snapshot."
    @derive {Inspect, except: [:raw_erlang]}
    @enforce_keys [
      :probe,
      :host,
      :memory,
      :isa,
      :is_hybrid,
      :logical_cpus,
      :physical_cores,
      :packages,
      :dies,
      :affinity
    ]
    defstruct [
      :probe,
      :host,
      :memory,
      :isa,
      :is_hybrid,
      :logical_cpus,
      :physical_cores,
      :packages,
      :dies,
      :affinity,
      perf_levels: [],
      clusters: [],
      caches: [],
      clock_domains: [],
      numa_nodes: [],
      cpus: [],
      raw_erlang: nil
    ]

    @type t :: %__MODULE__{
            probe: Probe.t(),
            host: Host.t(),
            memory: Memory.t(),
            isa: ISA.t(),
            is_hybrid: boolean(),
            logical_cpus: non_neg_integer(),
            physical_cores: non_neg_integer(),
            packages: pos_integer(),
            dies: pos_integer(),
            perf_levels: [PerfLevel.t()],
            clusters: [Cluster.t()],
            caches: [Cache.t()],
            clock_domains: [ClockDomain.t()],
            numa_nodes: [NumaNode.t()],
            cpus: [LogicalCPU.t()],
            affinity: Affinity.t(),
            raw_erlang: map() | nil
          }
  end
end

if Code.ensure_loaded?(Jason.Encoder) do
  for mod <- [
        Silico.CPU.Types.Probe,
        Silico.CPU.Types.Host,
        Silico.CPU.Types.Memory,
        Silico.CPU.Types.ISA,
        Silico.CPU.Types.PerfLevel,
        Silico.CPU.Types.Cluster,
        Silico.CPU.Types.Cache,
        Silico.CPU.Types.ClockDomain,
        Silico.CPU.Types.NumaNode,
        Silico.CPU.Types.LogicalCPU,
        Silico.CPU.Types.CgroupQuota,
        Silico.CPU.Types.Affinity
      ] do
    defimpl Jason.Encoder, for: mod do
      def encode(struct, opts) do
        struct |> Map.from_struct() |> Jason.Encode.map(opts)
      end
    end
  end

  defimpl Jason.Encoder, for: Silico.CPU.Types.Topology do
    def encode(topo, opts) do
      topo
      |> Map.from_struct()
      |> Map.delete(:raw_erlang)
      |> Jason.Encode.map(opts)
    end
  end
end

if Code.ensure_loaded?(JSON.Encoder) do
  for mod <- [
        Silico.CPU.Types.Probe,
        Silico.CPU.Types.Host,
        Silico.CPU.Types.Memory,
        Silico.CPU.Types.ISA,
        Silico.CPU.Types.PerfLevel,
        Silico.CPU.Types.Cluster,
        Silico.CPU.Types.Cache,
        Silico.CPU.Types.ClockDomain,
        Silico.CPU.Types.NumaNode,
        Silico.CPU.Types.LogicalCPU,
        Silico.CPU.Types.CgroupQuota,
        Silico.CPU.Types.Affinity
      ] do
    defimpl JSON.Encoder, for: mod do
      def encode(struct, encoder) do
        struct |> Map.from_struct() |> encoder.(encoder)
      end
    end
  end

  defimpl JSON.Encoder, for: Silico.CPU.Types.Topology do
    def encode(topo, encoder) do
      topo
      |> Map.from_struct()
      |> Map.delete(:raw_erlang)
      |> encoder.(encoder)
    end
  end
end
