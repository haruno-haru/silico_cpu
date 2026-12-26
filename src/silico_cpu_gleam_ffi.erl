-module(silico_cpu_gleam_ffi).

-export([
    nif_loaded/0,
    topology/1,
    refresh_topology/1,
    affinity/1,
    capabilities/1,
    format_topology/1,
    beam_sct/1
]).

nif_loaded() ->
    silico_cpu:nif_loaded().

topology(MethodTag) ->
    Opts = #{method => decode_method_opt(MethodTag)},
    case silico_cpu:topology(Opts) of
        {ok, ErlTopo} -> {ok, to_gleam_topology(ErlTopo)};
        {error, Reason} -> {error, to_gleam_error(Reason)}
    end.

refresh_topology(MethodTag) ->
    Opts = #{method => decode_method_opt(MethodTag), force_refresh => true},
    case silico_cpu:topology(Opts) of
        {ok, ErlTopo} -> {ok, to_gleam_topology(ErlTopo)};
        {error, Reason} -> {error, to_gleam_error(Reason)}
    end.

affinity(MethodTag) ->
    Opts = #{method => decode_method_opt(MethodTag)},
    case silico_cpu:affinity(Opts) of
        {ok, ErlAff} -> {ok, to_affinity(ErlAff)};
        {error, Reason} -> {error, to_gleam_error(Reason)}
    end.

capabilities(MethodTag) ->
    Opts = #{method => decode_method_opt(MethodTag)},
    case silico_cpu:capabilities(Opts) of
        {ok, CapsMap} ->
            Pairs = lists:sort(maps:to_list(CapsMap)),
            {ok, [{K, to_cap_val(K, V)} || {K, V} <- Pairs]};
        {error, Reason} ->
            {error, to_gleam_error(Reason)}
    end.

format_topology(MethodTag) ->
    Opts = #{method => decode_method_opt(MethodTag)},
    case silico_cpu:format_topology(Opts) of
        {ok, Bin} -> {ok, Bin};
        {error, Reason} -> {error, to_gleam_error(Reason)}
    end.

beam_sct(MethodTag) ->
    Opts = #{method => decode_method_opt(MethodTag)},
    case silico_cpu:beam_sct(Opts) of
        {ok, Bin} -> {ok, Bin};
        {error, Reason} -> {error, to_gleam_error(Reason)}
    end.

decode_method_opt(auto) -> auto;
decode_method_opt(nif) -> nif;
decode_method_opt(pure_erlang) -> pure_erlang;
decode_method_opt(beam) -> beam.

to_gleam_error(nif_not_loaded) -> nif_not_loaded;
to_gleam_error(unsupported_os) -> unsupported_os;
to_gleam_error({invalid_method, M}) -> {invalid_method, iolist_to_binary(io_lib:format("~p", [M]))};
to_gleam_error(Other) -> {probe_failed, iolist_to_binary(io_lib:format("~p", [Other]))}.

opt(undefined) -> {error, nil};
opt(V) -> {ok, V}.

atom_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
atom_bin(B) when is_binary(B) -> B.

to_cap_val(_K, V) when is_binary(V) -> {cap_string, V};
to_cap_val(_K, V) when is_boolean(V) -> {cap_bool, V};
to_cap_val(_K, V) when is_integer(V) -> {cap_int, V};
to_cap_val(_K, V) when is_float(V) -> {cap_float, V};
to_cap_val(<<"topology.affinity_cpu_ids">>, []) -> {cap_int_list, []};
to_cap_val(_K, []) -> {cap_string_list, []};
to_cap_val(_K, [H | _] = L) when is_binary(H) -> {cap_string_list, L};
to_cap_val(_K, [H | _] = L) when is_integer(H) -> {cap_int_list, L};
to_cap_val(_K, Other) -> {cap_string, iolist_to_binary(io_lib:format("~p", [Other]))}.

to_gleam_topology(#{
    probe := Probe,
    host := Host,
    memory := Mem,
    isa := Isa,
    topology := Topo,
    affinity := Aff
}) ->
    {topology,
        to_probe(Probe),
        to_host(Host),
        to_memory(Mem),
        to_isa(Isa),
        maps:get(is_hybrid, Topo, false),
        maps:get(logical_cpus, Topo, 0),
        maps:get(physical_cores, Topo, 0),
        maps:get(packages, Topo, 1),
        maps:get(dies, Topo, 1),
        [to_perf_level(P) || P <- maps:get(perf_levels, Topo, [])],
        [to_cluster(C) || C <- maps:get(clusters, Topo, [])],
        [to_cache(Ca) || Ca <- maps:get(caches, Topo, [])],
        [to_clock_domain(D) || D <- maps:get(clock_domains, Topo, [])],
        [to_numa_node(N) || N <- maps:get(numa_nodes, Topo, [])],
        [to_logical_cpu(Cpu) || Cpu <- maps:get(cpus, Topo, [])],
        to_affinity(Aff)}.

to_probe(P) ->
    M = case maps:get(method, P, beam) of
        nif -> method_nif;
        pure_erlang -> method_pure_erlang;
        _ -> method_beam
    end,
    {probe, M, maps:get(warnings, P, [])}.

to_host(H) ->
    Endian = case maps:get(endian, H, little) of big -> big; _ -> little end,
    {host,
        atom_bin(maps:get(os, H, unknown)),
        atom_bin(maps:get(arch, H, unknown)),
        Endian,
        maps:get(ptr_bits, H, 64),
        opt(maps:get(brand, H, undefined)),
        opt(maps:get(vendor, H, undefined)),
        opt(maps:get(libc_abi, H, undefined))}.

to_memory(M) ->
    MM = case maps:get(memory_model, M, undefined) of
        weak -> {ok, weak};
        tso -> {ok, tso};
        _ -> {error, nil}
    end,
    {memory,
        opt(maps:get(page_size, M, undefined)),
        opt(maps:get(cache_line_size, M, undefined)),
        MM}.

to_isa(I) ->
    {isa,
        opt(maps:get(profile, I, undefined)),
        [atom_bin(F) || F <- maps:get(features, I, [])],
        maps:get(vendor_extensions, I, []),
        opt(maps:get(vlen_bits, I, undefined)),
        opt(maps:get(sme_svl_bits, I, undefined)),
        opt(maps:get(cntfrq_hz, I, undefined))}.

to_perf_level(P) ->
    Role = case maps:get(role, P, homogeneous) of
        super -> super;
        performance -> performance;
        efficiency -> efficiency;
        _ -> homogeneous
    end,
    {perf_level,
        maps:get(rank, P, 0),
        opt(maps:get(name, P, undefined)),
        Role,
        opt(maps:get(microarch, P, undefined)),
        opt(maps:get(capacity, P, undefined)),
        opt(maps:get(max_freq_khz, P, undefined)),
        maps:get(physical_cores, P, 1),
        maps:get(logical_cpus, P, 1),
        maps:get(cpu_ids, P, []),
        opt(maps:get(l1i_bytes, P, undefined)),
        opt(maps:get(l1d_bytes, P, undefined)),
        opt(maps:get(l2_bytes, P, undefined)),
        opt(maps:get(cpus_per_l2, P, undefined))}.

to_cluster(C) ->
    {cluster,
        maps:get(id, C, 0),
        maps:get(package_id, C, 0),
        maps:get(die_id, C, 0),
        maps:get(perf_level_rank, C, 0),
        opt(maps:get(cluster_type, C, undefined)),
        maps:get(cpu_ids, C, []),
        maps:get(shared_cache_ids, C, []),
        opt(maps:get(clock_domain_id, C, undefined)),
        atom_bin(maps:get(source, C, unknown))}.

to_cache(Ca) ->
    CType = case maps:get(type, Ca, unified) of
        instruction -> instruction;
        data -> data;
        _ -> unified
    end,
    {cache,
        maps:get(id, Ca, 0),
        maps:get(level, Ca, 1),
        CType,
        opt(maps:get(size_bytes, Ca, undefined)),
        opt(maps:get(line_size_bytes, Ca, undefined)),
        maps:get(shared_cpu_ids, Ca, [])}.

to_clock_domain(D) ->
    {clock_domain,
        maps:get(id, D, 0),
        opt(maps:get(min_freq_khz, D, undefined)),
        opt(maps:get(max_freq_khz, D, undefined)),
        maps:get(cpu_ids, D, [])}.

to_numa_node(N) ->
    {numa_node,
        maps:get(id, N, 0),
        maps:get(cpu_ids, N, []),
        maps:get(distances, N, [])}.

to_logical_cpu(Cpu) ->
    {logical_cpu,
        maps:get(id, Cpu, 0),
        maps:get(online, Cpu, true),
        maps:get(schedulable, Cpu, true),
        maps:get(package_id, Cpu, 0),
        maps:get(die_id, Cpu, 0),
        maps:get(cluster_id, Cpu, 0),
        maps:get(core_id, Cpu, 0),
        opt(maps:get(numa_node, Cpu, undefined)),
        maps:get(perf_level_rank, Cpu, 0),
        opt(maps:get(capacity, Cpu, undefined)),
        opt(maps:get(microarch, Cpu, undefined)),
        opt(maps:get(midr, Cpu, undefined)),
        opt(maps:get(min_freq_khz, Cpu, undefined)),
        opt(maps:get(max_freq_khz, Cpu, undefined)),
        opt(maps:get(clock_domain_id, Cpu, undefined))}.

to_affinity(Aff) ->
    Quota = case maps:get(cgroup_cpu_quota, Aff, undefined) of
        #{quota_us := Q, period_us := P, effective_cpus := Eff} ->
            {ok, {cgroup_quota, Q, P, float(Eff)}};
        _ ->
            {error, nil}
    end,
    SchedModel = case maps:get(scheduling_model, Aff, virtual) of
        hard_affinity -> hard_affinity;
        qos_tiers -> qos_tiers;
        _ -> virtual
    end,
    BS = maps:get(beam_schedulers, Aff, #{}),
    BeamSched = {beam_schedulers,
        maps:get(schedulers, BS, 1),
        maps:get(schedulers_online, BS, 1),
        maps:get(dirty_cpu_schedulers_online, BS, 0)},
    {affinity,
        maps:get(cpu_ids, Aff, []),
        Quota,
        SchedModel,
        BeamSched}.
