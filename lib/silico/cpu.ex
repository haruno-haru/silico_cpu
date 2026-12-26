defmodule Silico.CPU do
  @moduledoc """
  Read-only CPU topology, heterogeneous core and cluster detection, ISA
  features, memory granule, and process affinity introspection for the BEAM.

  `silico_cpu` ships as a single Hex package usable directly from Erlang
  (`:silico_cpu`), Elixir (`Silico.CPU`), and Gleam (`silico/cpu`) with zero
  runtime dependencies.

  ## Caching & Freshness

  - `topology/1` (and helpers derived from it) caches successful, non-degraded
    snapshots per probe method in `:persistent_term` (written only when the
    snapshot actually changes). Pass `force_refresh: true` after CPU hotplug,
    VM live migration, or container rescaling to re-probe and update the cached
    snapshot.
  - `affinity/0` and `affinity/1` (options form) **always probe live** without
    reading or writing the cache, because process affinity, cgroup quotas, and
    `schedulers_online` can change while the node runs. Passing a `%Topology{}`
    snapshot to `affinity/1` reads the snapshot's recorded affinity.

  ## ID Invariants

  - `perf_levels` (`rank`), `clusters` (`id`), `caches` (`id`), and
    `clock_domains` (`id`) are assigned dense consecutive IDs `0..N-1` matching
    their list positions.
  - `cpus` (`id`) and `numa_nodes` (`id`) come from the OS and may contain gaps
    (for example, hotplug or memory-only NUMA nodes). Use `logical_cpu/2` rather
    than positional indexing into `topo.cpus`.

  ## Probe Methods

  - `:auto` (default) -- uses the optional zero-dependency C11 NIF when loaded,
    falling back to pure-Erlang OS probing (Linux `sysfs`/`/proc` or macOS
    `/usr/sbin/sysctl`) and finally pure BEAM VM introspection (sandbox-safe).
  - `:nif` -- requires the C11 NIF (`sysctlbyname` + `IOKit` on macOS; `sysfs` +
    `sched_getaffinity` + `getauxval`/`CPUID`/`prctl` on Linux).
  - `:pure_erlang` -- never uses the NIF; reads Linux `sysfs`/`/proc` or macOS
    `sysctl` in pure Erlang, falling back to BEAM VM metadata.
  - `:beam` -- zero NIF, zero filesystem, and zero external executable access;
    safe in strict sandboxes and synthetic Wasm targets.

  To disable NIF compilation and loading, set `SILICO_CPU_NO_NIF=1` or
  `SILICO_CPU_PURE_ERLANG=1`, or configure `config :silico_cpu, nif: false`.
  Environment variables strictly take precedence over application configuration
  (for example, `SILICO_CPU_NO_NIF=0` overrides `config :silico_cpu, nif: false`).
  """

  alias Silico.CPU.Types.{
    Affinity,
    Cache,
    CgroupQuota,
    ClockDomain,
    Cluster,
    Host,
    ISA,
    LogicalCPU,
    Memory,
    NumaNode,
    PerfLevel,
    Probe,
    Topology
  }

  @type opt :: {:method, :auto | :nif | :pure_erlang | :beam} | {:force_refresh, boolean()}

  @doc "Returns `true` if the optional C11 NIF is loaded and enabled in the current BEAM node."
  @spec nif_loaded?() :: boolean()
  def nif_loaded? do
    :silico_cpu.nif_loaded()
  end

  @doc "Probes the host CPU topology, ISA features, memory granule, and process affinity."
  @spec topology([opt()]) :: {:ok, Topology.t()} | {:error, term()}
  def topology(opts \\ []) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts),
         {:ok, erl_map} <- :silico_cpu.topology(erl_opts) do
      {:ok, from_erlang(erl_map)}
    end
  end

  @doc "Bang variant of `topology/1`."
  @spec topology!([opt()]) :: Topology.t()
  def topology!(opts \\ []) do
    case topology(opts) do
      {:ok, topo} -> topo
      {:error, reason} -> raise RuntimeError, "Silico.CPU probe failed: #{inspect(reason)}"
    end
  end

  @doc """
  Projects a topology snapshot into an open namespaced capability map
  (`"cpu.*"`, `"topology.*"`, `"mem.*"`, `"abi.*"`).
  """
  @spec capabilities(Topology.t() | [opt()]) :: {:ok, %{String.t() => term()}} | {:error, term()}
  def capabilities(arg \\ [])

  def capabilities(%Topology{raw_erlang: raw}) when is_map(raw),
    do: :silico_cpu.capabilities(raw)

  def capabilities(opts) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts) do
      :silico_cpu.capabilities(erl_opts)
    end
  end

  @doc "Returns performance tiers ordered fastest-first (`rank: 0` is fastest)."
  @spec perf_levels(Topology.t() | [opt()]) :: {:ok, [PerfLevel.t()]} | {:error, term()}
  def perf_levels(arg \\ [])
  def perf_levels(%Topology{perf_levels: levels}), do: {:ok, levels}

  def perf_levels(opts) when is_list(opts) do
    with {:ok, %Topology{perf_levels: levels}} <- topology(opts), do: {:ok, levels}
  end

  @doc "Returns physical CPU clusters."
  @spec clusters(Topology.t() | [opt()]) :: {:ok, [Cluster.t()]} | {:error, term()}
  def clusters(arg \\ [])
  def clusters(%Topology{clusters: clusters}), do: {:ok, clusters}

  def clusters(opts) when is_list(opts) do
    with {:ok, %Topology{clusters: clusters}} <- topology(opts), do: {:ok, clusters}
  end

  @doc "Returns deduplicated CPU cache domains."
  @spec caches(Topology.t() | [opt()]) :: {:ok, [Cache.t()]} | {:error, term()}
  def caches(arg \\ [])
  def caches(%Topology{caches: caches}), do: {:ok, caches}

  def caches(opts) when is_list(opts) do
    with {:ok, %Topology{caches: caches}} <- topology(opts), do: {:ok, caches}
  end

  @doc "Returns normalized ISA capabilities."
  @spec isa(Topology.t() | [opt()]) :: {:ok, ISA.t()} | {:error, term()}
  def isa(arg \\ [])
  def isa(%Topology{isa: isa}), do: {:ok, isa}

  def isa(opts) when is_list(opts) do
    with {:ok, %Topology{isa: isa}} <- topology(opts), do: {:ok, isa}
  end

  @doc """
  Returns read-only affinity, cgroup quota, and BEAM scheduler summary.

  When passed a `%Topology{}` snapshot, returns that snapshot's affinity.
  When passed options (or called with no arguments), always probes live without
  reading or writing the cache.
  """
  @spec affinity(Topology.t() | [opt()]) :: {:ok, Affinity.t()} | {:error, term()}
  def affinity(arg \\ [])
  def affinity(%Topology{affinity: aff}), do: {:ok, aff}

  def affinity(opts) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts),
         {:ok, erl_aff} <- :silico_cpu.affinity(erl_opts) do
      {:ok, to_affinity(erl_aff)}
    end
  end

  @doc """
  Looks up a `%LogicalCPU{}` by its OS logical CPU ID in a `%Topology{}` snapshot.

  Prefer this over positional indexing (`Enum.at(topo.cpus, id)`) because OS CPU
  IDs may contain gaps.
  """
  @spec logical_cpu(Topology.t(), integer()) :: {:ok, LogicalCPU.t()} | :error
  def logical_cpu(%Topology{cpus: cpus}, id) when is_integer(id) and id >= 0 do
    case Enum.find(cpus, fn %LogicalCPU{id: cpu_id} -> cpu_id == id end) do
      nil -> :error
      cpu -> {:ok, cpu}
    end
  end

  def logical_cpu(%Topology{}, _id), do: :error

  @doc """
  Checks whether a standard ISA feature is present in a `%Topology{}` snapshot's
  `isa.features` list (does not search `vendor_extensions` and never creates new
  atoms from string input).
  """
  @spec has_feature?(Topology.t(), atom() | String.t()) :: boolean()
  def has_feature?(%Topology{isa: %ISA{features: features}}, feature) when is_atom(feature) do
    feature in features
  end

  def has_feature?(%Topology{isa: %ISA{features: features}}, feature) when is_binary(feature) do
    Enum.any?(features, fn f -> is_atom(f) and Atom.to_string(f) == feature end)
  end

  def has_feature?(%Topology{}, _feature), do: false

  @doc "Formats a topology snapshot as a human-readable multi-line summary."
  @spec format_topology(Topology.t() | [opt()]) :: {:ok, String.t()} | {:error, term()}
  def format_topology(arg \\ [])

  def format_topology(%Topology{raw_erlang: raw}) when is_map(raw),
    do: :silico_cpu.format_topology(raw)

  def format_topology(opts) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts) do
      :silico_cpu.format_topology(erl_opts)
    end
  end

  @doc "Generates an Erlang `+sct` CPU topology specification string."
  @spec beam_sct(Topology.t() | [opt()]) :: {:ok, String.t()} | {:error, term()}
  def beam_sct(arg \\ [])
  def beam_sct(%Topology{raw_erlang: raw}) when is_map(raw), do: :silico_cpu.beam_sct(raw)

  def beam_sct(opts) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts) do
      :silico_cpu.beam_sct(erl_opts)
    end
  end

  @doc "Converts a normalized `:silico_cpu` map into a `%Silico.CPU.Types.Topology{}` struct."
  @spec from_erlang(map()) :: Topology.t()
  def from_erlang(
        %{
          probe: probe,
          host: host,
          memory: memory,
          isa: isa,
          topology: topo,
          affinity: affinity
        } = raw
      ) do
    %Topology{
      probe: %Probe{
        method: probe.method,
        warnings: Map.get(probe, :warnings, [])
      },
      host: %Host{
        os: host.os,
        arch: host.arch,
        endian: host.endian,
        ptr_bits: host.ptr_bits,
        brand: u(Map.get(host, :brand)),
        vendor: u(Map.get(host, :vendor)),
        libc_abi: u(Map.get(host, :libc_abi))
      },
      memory: %Memory{
        page_size: u(Map.get(memory, :page_size)),
        cache_line_size: u(Map.get(memory, :cache_line_size)),
        memory_model: u(Map.get(memory, :memory_model))
      },
      isa: %ISA{
        profile: u(Map.get(isa, :profile)),
        features: Map.get(isa, :features, []),
        vendor_extensions: Map.get(isa, :vendor_extensions, []),
        vlen_bits: u(Map.get(isa, :vlen_bits)),
        sme_svl_bits: u(Map.get(isa, :sme_svl_bits)),
        cntfrq_hz: u(Map.get(isa, :cntfrq_hz))
      },
      is_hybrid: topo.is_hybrid,
      logical_cpus: topo.logical_cpus,
      physical_cores: topo.physical_cores,
      packages: topo.packages,
      dies: topo.dies,
      perf_levels: Enum.map(topo.perf_levels, &to_perf_level/1),
      clusters: Enum.map(topo.clusters, &to_cluster/1),
      caches: Enum.map(topo.caches, &to_cache/1),
      clock_domains: Enum.map(topo.clock_domains, &to_clock_domain/1),
      numa_nodes: Enum.map(topo.numa_nodes, &to_numa_node/1),
      cpus: Enum.map(topo.cpus, &to_cpu/1),
      affinity: to_affinity(affinity),
      raw_erlang: raw
    }
  end

  defp normalize_opts(opts) do
    case Keyword.validate(opts, method: :auto, force_refresh: false) do
      {:ok, valid} ->
        force = Keyword.fetch!(valid, :force_refresh)

        if is_boolean(force) do
          {:ok, Map.new(valid)}
        else
          {:error, {:invalid_option, {:force_refresh, force}}}
        end

      {:error, bad_keys} ->
        {:error, {:unknown_options, bad_keys |> Enum.uniq() |> Enum.sort()}}
    end
  end

  defp u(:undefined), do: nil
  defp u(val), do: val

  defp to_perf_level(m) do
    %PerfLevel{
      rank: m.rank,
      name: u(Map.get(m, :name)),
      role: m.role,
      microarch: u(Map.get(m, :microarch)),
      capacity: u(Map.get(m, :capacity)),
      max_freq_khz: u(Map.get(m, :max_freq_khz)),
      physical_cores: m.physical_cores,
      logical_cpus: m.logical_cpus,
      cpu_ids: Map.get(m, :cpu_ids, []),
      l1i_bytes: u(Map.get(m, :l1i_bytes)),
      l1d_bytes: u(Map.get(m, :l1d_bytes)),
      l2_bytes: u(Map.get(m, :l2_bytes)),
      cpus_per_l2: u(Map.get(m, :cpus_per_l2))
    }
  end

  defp to_cluster(m) do
    %Cluster{
      id: m.id,
      package_id: m.package_id,
      die_id: m.die_id,
      perf_level_rank: m.perf_level_rank,
      cluster_type: u(Map.get(m, :cluster_type)),
      cpu_ids: Map.get(m, :cpu_ids, []),
      shared_cache_ids: Map.get(m, :shared_cache_ids, []),
      clock_domain_id: u(Map.get(m, :clock_domain_id)),
      source: m.source
    }
  end

  defp to_cache(m) do
    %Cache{
      id: m.id,
      level: m.level,
      type: m.type,
      size_bytes: u(Map.get(m, :size_bytes)),
      line_size_bytes: u(Map.get(m, :line_size_bytes)),
      shared_cpu_ids: Map.get(m, :shared_cpu_ids, [])
    }
  end

  defp to_clock_domain(m) do
    %ClockDomain{
      id: m.id,
      min_freq_khz: u(Map.get(m, :min_freq_khz)),
      max_freq_khz: u(Map.get(m, :max_freq_khz)),
      cpu_ids: Map.get(m, :cpu_ids, [])
    }
  end

  defp to_numa_node(m) do
    %NumaNode{
      id: m.id,
      cpu_ids: Map.get(m, :cpu_ids, []),
      distances: Map.get(m, :distances, [])
    }
  end

  defp to_cpu(m) do
    %LogicalCPU{
      id: m.id,
      online: m.online,
      schedulable: m.schedulable,
      package_id: m.package_id,
      die_id: m.die_id,
      cluster_id: m.cluster_id,
      core_id: m.core_id,
      numa_node: u(Map.get(m, :numa_node)),
      perf_level_rank: m.perf_level_rank,
      capacity: u(Map.get(m, :capacity)),
      microarch: u(Map.get(m, :microarch)),
      midr: u(Map.get(m, :midr)),
      min_freq_khz: u(Map.get(m, :min_freq_khz)),
      max_freq_khz: u(Map.get(m, :max_freq_khz)),
      clock_domain_id: u(Map.get(m, :clock_domain_id))
    }
  end

  defp to_affinity(m) do
    quota =
      case u(Map.get(m, :cgroup_cpu_quota)) do
        nil ->
          nil

        q ->
          %CgroupQuota{
            quota_us: q.quota_us,
            period_us: q.period_us,
            effective_cpus: q.effective_cpus
          }
      end

    %Affinity{
      cpu_ids: Map.get(m, :cpu_ids, []),
      cgroup_cpu_quota: quota,
      scheduling_model: m.scheduling_model,
      beam_schedulers: m.beam_schedulers
    }
  end
end
