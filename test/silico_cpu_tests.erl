-module(silico_cpu_tests).

-include_lib("eunit/include/eunit.hrl").

live_host_probe_test() ->
    {ok, Topo} = silico_cpu:topology(),
    #{probe := Probe, host := Host, memory := Mem, isa := Isa, topology := T, affinity := Aff} = Topo,
    ?assert(lists:member(maps:get(method, Probe), [nif, pure_erlang, beam])),
    ?assertNot(maps:is_key(verified, Probe)),
    ?assert(maps:get(logical_cpus, T) >= 1),
    ?assert(maps:get(physical_cores, T) >= 1),
    ?assert(length(maps:get(perf_levels, T)) >= 1),
    ?assert(length(maps:get(clusters, T)) >= 1),
    ?assert(length(maps:get(cpus, T)) >= 1),
    ?assert(length(maps:get(cpu_ids, Aff)) >= 1),
    ?assert(is_list(maps:get(features, Isa))),
    ?assert(is_list(maps:get(vendor_extensions, Isa))),
    ?assert(lists:member(maps:get(ptr_bits, Host), [32, 64])),
    case maps:get(method, Probe) of
        nif ->
            ?assert(maps:get(page_size, Mem) >= 4096);
        pure_erlang ->
            ok;
        beam ->
            ok
    end,
    {ok, Caps} = silico_cpu:capabilities(Topo),
    ?assert(maps:is_key(<<"cpu.arch">>, Caps)),
    ?assert(maps:is_key(<<"topology.logical_cpus">>, Caps)),
    ?assert(maps:is_key(<<"topology.affinity_cpu_ids">>, Caps)),
    ?assertNot(maps:is_key(<<"cpu.verified">>, Caps)),
    ?assert(maps:is_key(<<"abi.os">>, Caps)),
    {ok, Summary} = silico_cpu:format_topology(Topo),
    ?assert(is_binary(Summary) andalso byte_size(Summary) > 20),
    ?assert(binary:match(Summary, <<"method=">>) =/= nomatch),
    ?assert(binary:match(Summary, <<"Affinity:">>) =/= nomatch),
    ?assertEqual(nomatch, binary:match(Summary, <<"verified=">>)),
    {ok, Sct} = silico_cpu:beam_sct(Topo),
    ?assert(is_binary(Sct) andalso byte_size(Sct) >= 5).

beam_fallback_and_option_validation_test() ->
    {ok, Topo} = silico_cpu:topology(#{method => beam}),
    ?assertEqual(beam, maps:get(method, maps:get(probe, Topo))),
    ?assertEqual(virtual, maps:get(scheduling_model, maps:get(affinity, Topo))),
    %% Cached read returns identical snapshot; force_refresh re-probes cleanly
    {ok, Topo2} = silico_cpu:topology(#{method => beam}),
    ?assertEqual(Topo, Topo2),
    {ok, Topo3} = silico_cpu:topology(#{method => beam, force_refresh => true}),
    ?assertEqual(beam, maps:get(method, maps:get(probe, Topo3))),
    %% Strict option validation
    ?assertMatch({error, {invalid_method, bogus}}, silico_cpu:topology(#{method => bogus})),
    ?assertMatch({error, {unknown_options, [force]}}, silico_cpu:topology(#{force => true})),
    ?assertMatch({error, {invalid_option, {force_refresh, yes}}}, silico_cpu:topology(#{force_refresh => yes})),
    %% Live affinity probe accepts opts and reads directly from snapshot
    {ok, LiveAff} = silico_cpu:affinity(#{method => beam}),
    ?assertEqual(virtual, maps:get(scheduling_model, LiveAff)),
    {ok, SnapAff} = silico_cpu:affinity(Topo),
    ?assertEqual(maps:get(affinity, Topo), SnapAff).

logical_cpu_and_has_feature_helpers_test() ->
    Raw = #{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        isa_features => [<<"neon">>, <<"bf16">>, <<"i8mm">>],
        vendor_extensions => [<<"apple.amx_v2">>],
        beam_cpus => [
            #{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0},
            #{id => 4, online => true, schedulable => true, package_id => 0, core_id => 1},
            #{id => 7, online => true, schedulable => true, package_id => 0, core_id => 2}
        ]
    },
    Topo = silico_cpu:normalize_raw(Raw, pure_erlang),
    %% Sparse logical CPU lookup (id 4 is at index 1, id 2 does not exist)
    ?assertMatch({ok, #{id := 4}}, silico_cpu:logical_cpu(Topo, 4)),
    ?assertMatch({ok, #{id := 7}}, silico_cpu:logical_cpu(Topo, 7)),
    ?assertEqual(error, silico_cpu:logical_cpu(Topo, 2)),
    %% has_feature checks standard features (atom or binary), excludes vendor_extensions
    ?assertEqual(true, silico_cpu:has_feature(Topo, bf16)),
    ?assertEqual(true, silico_cpu:has_feature(Topo, <<"bf16">>)),
    ?assertEqual(false, silico_cpu:has_feature(Topo, sve2)),
    ?assertEqual(false, silico_cpu:has_feature(Topo, <<"apple.amx_v2">>)),
    ?assertEqual(false, silico_cpu:has_feature(Topo, <<"definitely_not_an_existing_atom_xyz">>)).

nif_disable_precedence_test() ->
    %% Default enabled
    ?assertEqual(false, silico_cpu_nif:resolve_nif_disabled(#{}, true)),
    %% Config nif: false disables NIF when env is unset
    ?assertEqual(true, silico_cpu_nif:resolve_nif_disabled(#{}, false)),
    %% Wasm target disables NIF when explicit env bools are unset
    ?assertEqual(true, silico_cpu_nif:resolve_nif_disabled(#{mix_target => "WASM32"}, true)),
    %% Env SILICO_CPU_NO_NIF strictly overrides config nif: false and wasm target
    ?assertEqual(false, silico_cpu_nif:resolve_nif_disabled(#{no_nif => "0", mix_target => "wasm"}, false)),
    ?assertEqual(false, silico_cpu_nif:resolve_nif_disabled(#{no_nif => " false "}, false)),
    ?assertEqual(true, silico_cpu_nif:resolve_nif_disabled(#{no_nif => "1"}, true)),
    ?assertEqual(true, silico_cpu_nif:resolve_nif_disabled(#{no_nif => "YES"}, true)),
    %% SILICO_CPU_NO_NIF takes precedence over SILICO_CPU_PURE_ERLANG
    ?assertEqual(false, silico_cpu_nif:resolve_nif_disabled(#{no_nif => "0", pure_erlang => "1"}, false)),
    ?assertEqual(true, silico_cpu_nif:resolve_nif_disabled(#{no_nif => "1", pure_erlang => "0"}, true)),
    %% SILICO_CPU_PURE_ERLANG overrides config nif: false
    ?assertEqual(false, silico_cpu_nif:resolve_nif_disabled(#{pure_erlang => "no"}, false)),
    ?assertEqual(true, silico_cpu_nif:resolve_nif_disabled(#{pure_erlang => "true"}, true)).

otp_cpu_topology_shapes_test() ->
    %% Single-core socket with non-list {logical, Id} directly under processor/node
    Cpus1 = silico_cpu_beam:flatten_otp_topology([{processor, {logical, 0}}, {processor, {logical, 1}}]),
    ?assertEqual(2, length(Cpus1)),
    ?assertEqual([0, 1], [maps:get(package_id, C) || C <- Cpus1]),

    Cpus2 = silico_cpu_beam:flatten_otp_topology([{node, {logical, 0}}]),
    ?assertEqual([#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0, numa_node => 0}], Cpus2),

    %% Documented 3-tuple form {Tag, InfoList, Sub}
    Cpus3 = silico_cpu_beam:flatten_otp_topology([
        {node, [{memory, local}], [
            {processor, [{fast, true}], [
                {core, [], [{thread, [], {logical, 0}}, {thread, [], {logical, 1}}]}
            ]}
        ]}
    ]),
    ?assertEqual(2, length(Cpus3)),
    ?assertEqual([0, 0], [maps:get(core_id, C) || C <- Cpus3]),
    ?assertEqual([0, 0], [maps:get(numa_node, C) || C <- Cpus3]).

darwin_three_cluster_super_perf_fixture_test() ->
    IokitCpus =
        [#{id => I, online => true, schedulable => true, cluster_id => 0, cluster_type => <<"M">>, die_id => 0} || I <- lists:seq(0, 5)] ++
        [#{id => I, online => true, schedulable => true, cluster_id => 1, cluster_type => <<"M">>, die_id => 0} || I <- lists:seq(6, 11)] ++
        [#{id => I, online => true, schedulable => true, cluster_id => 2, cluster_type => <<"P">>, die_id => 0} || I <- lists:seq(12, 17)],
    Raw = #{
        os => macos,
        arch => aarch64,
        endian => little,
        ptr_bits => 64,
        brand => <<"ARM64 Desktop 18c">>,
        vendor => <<"Apple">>,
        logical_cpus => 18,
        physical_cores => 18,
        packages => 1,
        page_size => 16384,
        cache_line_size => 128,
        darwin_perf_levels => [
            #{index => 0, name => <<"Super">>, physical_cores => 6, logical_cpus => 6, l1i_bytes => 196608, l1d_bytes => 131072, l2_bytes => 16777216, cpus_per_l2 => 6},
            #{index => 1, name => <<"Performance">>, physical_cores => 12, logical_cpus => 12, l1i_bytes => 131072, l1d_bytes => 65536, l2_bytes => 8388608, cpus_per_l2 => 6}
        ],
        darwin_iokit_cpus => IokitCpus,
        isa_features => [<<"neon">>, <<"lse">>, <<"fp16">>, <<"dotprod">>, <<"bf16">>, <<"i8mm">>, <<"sme">>, <<"sme2">>],
        vendor_extensions => [],
        vlen_bits => 128,
        sme_svl_bits => 512
    },
    Topo = silico_cpu:normalize_raw(Raw, nif),
    #{topology := T, isa := Isa, memory := Mem} = Topo,
    ?assertEqual(true, maps:get(is_hybrid, T)),
    ?assertEqual(16384, maps:get(page_size, Mem)),
    ?assertEqual(<<"armv9.2-a">>, maps:get(profile, Isa)),
    ?assertEqual(128, maps:get(vlen_bits, Isa)),
    ?assertEqual(512, maps:get(sme_svl_bits, Isa)),
    ?assertNot(lists:member(sve, maps:get(features, Isa))),
    ?assert(lists:member(sme2, maps:get(features, Isa))),
    [Pl0, Pl1] = maps:get(perf_levels, T),
    ?assertEqual(0, maps:get(rank, Pl0)),
    ?assertEqual(<<"Super">>, maps:get(name, Pl0)),
    ?assertEqual(super, maps:get(role, Pl0)),
    ?assertNot(maps:is_key(microarch, Pl0)),
    ?assertEqual(lists:seq(12, 17), maps:get(cpu_ids, Pl0)),
    ?assertEqual(1, maps:get(rank, Pl1)),
    ?assertEqual(<<"Performance">>, maps:get(name, Pl1)),
    ?assertEqual(performance, maps:get(role, Pl1)),
    ?assertNot(maps:is_key(microarch, Pl1)),
    ?assertEqual(lists:seq(0, 11), maps:get(cpu_ids, Pl1)),
    %% Dense cluster IDs 0, 1, 2 fastest-first
    [Cl0, Cl1, Cl2] = maps:get(clusters, T),
    ?assertEqual([0, 1, 2], [maps:get(id, C) || C <- [Cl0, Cl1, Cl2]]),
    ?assertEqual(lists:seq(12, 17), maps:get(cpu_ids, Cl0)),
    ?assertEqual(lists:seq(0, 5), maps:get(cpu_ids, Cl1)),
    ?assertEqual(lists:seq(6, 11), maps:get(cpu_ids, Cl2)).

darwin_pmgr_and_intel_frequency_normalization_test() ->
    %% 1. Three-cluster Apple Silicon with acc-clusters (exact cluster_id mapping)
    Iokit3 =
        [#{id => I, online => true, schedulable => true, cluster_id => 0, cluster_type => <<"M">>, die_id => 0} || I <- lists:seq(0, 5)] ++
        [#{id => I, online => true, schedulable => true, cluster_id => 1, cluster_type => <<"M">>, die_id => 0} || I <- lists:seq(6, 11)] ++
        [#{id => I, online => true, schedulable => true, cluster_id => 2, cluster_type => <<"P">>, die_id => 0} || I <- lists:seq(12, 17)],
    Raw3 = #{
        os => macos, arch => aarch64, endian => little, ptr_bits => 64,
        logical_cpus => 18, physical_cores => 18, packages => 1,
        page_size => 16384, cache_line_size => 128,
        darwin_perf_levels => [
            #{index => 0, name => <<"Super">>, physical_cores => 6, logical_cpus => 6, l2_bytes => 16777216, cpus_per_l2 => 6},
            #{index => 1, name => <<"Performance">>, physical_cores => 12, logical_cpus => 12, l2_bytes => 8388608, cpus_per_l2 => 6}
        ],
        darwin_iokit_cpus => Iokit3,
        darwin_pmgr_domains => [
            #{cluster_id => 0, min_freq_khz => 1344000, max_freq_khz => 4380000},
            #{cluster_id => 1, min_freq_khz => 1344000, max_freq_khz => 4380000},
            #{cluster_id => 2, min_freq_khz => 1308000, max_freq_khz => 4608000}
        ]
    },
    Topo3 = silico_cpu:normalize_raw(Raw3, nif),
    T3 = maps:get(topology, Topo3),
    [Pl3a, Pl3b] = maps:get(perf_levels, T3),
    ?assertEqual(4608000, maps:get(max_freq_khz, Pl3a)),
    ?assertEqual(4380000, maps:get(max_freq_khz, Pl3b)),
    [Cd0, Cd1, Cd2] = maps:get(clock_domains, T3),
    ?assertEqual(0, maps:get(id, Cd0)),
    ?assertEqual(1308000, maps:get(min_freq_khz, Cd0)),
    ?assertEqual(4608000, maps:get(max_freq_khz, Cd0)),
    ?assertEqual(lists:seq(12, 17), maps:get(cpu_ids, Cd0)),
    ?assertEqual(1, maps:get(id, Cd1)),
    ?assertEqual(4380000, maps:get(max_freq_khz, Cd1)),
    ?assertEqual(2, maps:get(id, Cd2)),
    {ok, Cpu12} = silico_cpu:logical_cpu(Topo3, 12),
    ?assertEqual(1308000, maps:get(min_freq_khz, Cpu12)),
    ?assertEqual(4608000, maps:get(max_freq_khz, Cpu12)),
    ?assertEqual(0, maps:get(clock_domain_id, Cpu12)),
    {ok, Summary3} = silico_cpu:format_topology(Topo3),
    ?assert(binary:match(Summary3, <<"max=4.61GHz">>) =/= nomatch),
    ?assert(binary:match(Summary3, <<"max=4.38GHz">>) =/= nomatch),

    %% 2. Two-cluster Apple Silicon with perf-domains only (no acc-clusters)
    Iokit2 =
        [#{id => I, online => true, schedulable => true, cluster_id => 0, cluster_type => <<"E">>, die_id => 0} || I <- lists:seq(0, 3)] ++
        [#{id => I, online => true, schedulable => true, cluster_id => 1, cluster_type => <<"P">>, die_id => 0} || I <- lists:seq(4, 5)],
    Raw2 = #{
        os => macos, arch => aarch64, endian => little, ptr_bits => 64,
        logical_cpus => 6, physical_cores => 6, packages => 1,
        darwin_perf_levels => [
            #{index => 0, name => <<"Performance">>, physical_cores => 2, logical_cpus => 2},
            #{index => 1, name => <<"Efficiency">>, physical_cores => 4, logical_cpus => 4}
        ],
        darwin_iokit_cpus => Iokit2,
        darwin_pmgr_domains => [
            #{name => <<"ECPU">>, min_freq_khz => 816000, max_freq_khz => 2424000},
            #{name => <<"PCPU">>, min_freq_khz => 744000, max_freq_khz => 4044000}
        ]
    },
    Topo2 = silico_cpu:normalize_raw(Raw2, nif),
    T2 = maps:get(topology, Topo2),
    [Pl2a, Pl2b] = maps:get(perf_levels, T2),
    ?assertEqual(4044000, maps:get(max_freq_khz, Pl2a)),
    ?assertEqual(2424000, maps:get(max_freq_khz, Pl2b)),
    ?assertEqual(2, length(maps:get(clock_domains, T2))),

    %% 3. macOS VM without pmgr domains: frequencies cleanly omitted
    RawVm = Raw2#{darwin_pmgr_domains => []},
    TopoVm = silico_cpu:normalize_raw(RawVm, nif),
    TVm = maps:get(topology, TopoVm),
    ?assertEqual([], maps:get(clock_domains, TVm)),
    [PlVm0, _] = maps:get(perf_levels, TVm),
    ?assertNot(maps:is_key(max_freq_khz, PlVm0)),

    %% 4. Intel Mac sysctl frequencies via pure-Erlang parser
    SampleX86 = <<
        "hw.pagesize: 4096\n"
        "hw.logicalcpu: 8\n"
        "hw.physicalcpu: 4\n"
        "hw.packages: 1\n"
        "hw.cpufrequency_min: 1200000000\n"
        "hw.cpufrequency_max: 3800000000\n"
    >>,
    BeamX86 = #{os => macos, arch => x86_64, endian => little, ptr_bits => 64, logical_cpus => 8, physical_cores => 4},
    {ok, ParsedX86} = silico_cpu_darwin_pure:parse_sysctl_output(SampleX86, BeamX86),
    ?assertEqual(1200000, maps:get(darwin_cpu_min_freq_khz, ParsedX86)),
    ?assertEqual(3800000, maps:get(darwin_cpu_max_freq_khz, ParsedX86)),
    TopoX86 = silico_cpu:normalize_raw(ParsedX86, pure_erlang),
    TX86 = maps:get(topology, TopoX86),
    [PlX86] = maps:get(perf_levels, TX86),
    ?assertEqual(3800000, maps:get(max_freq_khz, PlX86)),
    [CdX86] = maps:get(clock_domains, TX86),
    ?assertEqual(1200000, maps:get(min_freq_khz, CdX86)),
    ?assertEqual(3800000, maps:get(max_freq_khz, CdX86)),

    %% 5. Intel Mac nominal base clock (min == max) is not misreported as a DVFS range
    SampleX86Flat = <<
        "hw.pagesize: 4096\n"
        "hw.logicalcpu: 8\n"
        "hw.physicalcpu: 4\n"
        "hw.cpufrequency_min: 2400000000\n"
        "hw.cpufrequency_max: 2400000000\n"
    >>,
    {ok, ParsedX86Flat} = silico_cpu_darwin_pure:parse_sysctl_output(SampleX86Flat, BeamX86),
    ?assertNot(maps:is_key(darwin_cpu_max_freq_khz, ParsedX86Flat)),

    %% 6. Cluster type "S" must not invent frequencies by inheriting a "PCPU" domain
    IokitS = [#{id => 0, online => true, schedulable => true, cluster_id => 0, cluster_type => <<"S">>, die_id => 0}],
    RawS = #{
        os => macos, arch => aarch64, endian => little, ptr_bits => 64,
        logical_cpus => 1, physical_cores => 1, packages => 1,
        darwin_perf_levels => [#{index => 0, name => <<"Super">>, physical_cores => 1, logical_cpus => 1}],
        darwin_iokit_cpus => IokitS,
        darwin_pmgr_domains => [#{name => <<"PCPU">>, min_freq_khz => 744000, max_freq_khz => 4044000}]
    },
    TopoS = silico_cpu:normalize_raw(RawS, nif),
    ?assertEqual([], maps:get(clock_domains, maps:get(topology, TopoS))).

linux_heterogeneous_prime_highest_id_ranking_test() ->
    MakeCpu = fun(Id, Cap, MaxF, Rel, Midr) ->
        #{id => Id, online => true, schedulable => true, package_id => 0, die_id => 0, cluster_id => 0, core_id => Id,
          capacity => Cap, min_freq_khz => 300000, max_freq_khz => MaxF, related_cpus => Rel, midr => Midr, caches => []}
    end,
    Cpus =
        [MakeCpu(I, 382, 1958400, [0, 1, 2, 3], 16#412fd050) || I <- [0, 1, 2, 3]] ++
        [MakeCpu(I, 889, 2400000, [4, 5, 6], 16#411fd411) || I <- [4, 5, 6]] ++
        [MakeCpu(7, 1024, 2707200, [7], 16#411fd411)],
    Raw = #{
        os => linux,
        arch => aarch64,
        endian => little,
        ptr_bits => 64,
        page_size => 4096,
        linux_cpus => Cpus,
        affinity_cpu_ids => lists:seq(0, 7),
        numa_nodes => [#{id => 0, cpu_ids => lists:seq(0, 7), distances => [10]}]
    },
    Topo = silico_cpu:normalize_raw(Raw, nif),
    #{topology := T} = Topo,
    ?assertEqual(true, maps:get(is_hybrid, T)),
    [P0, P1, P2] = maps:get(perf_levels, T),
    ?assertEqual([7], maps:get(cpu_ids, P0)),
    ?assertEqual(super, maps:get(role, P0)),
    ?assertEqual(<<"Cortex-A78">>, maps:get(microarch, P0)),
    ?assertEqual([4, 5, 6], maps:get(cpu_ids, P1)),
    ?assertEqual(performance, maps:get(role, P1)),
    ?assertEqual([0, 1, 2, 3], maps:get(cpu_ids, P2)),
    ?assertEqual(efficiency, maps:get(role, P2)),
    ?assertEqual(<<"Cortex-A55">>, maps:get(microarch, P2)),
    ?assertEqual(3, length(maps:get(clusters, T))),
    ?assertEqual(sysfs_cpufreq, maps:get(source, hd(maps:get(clusters, T)))).

linux_homogeneous_boost_jitter_and_offline_cpu_test() ->
    %% Homogeneous x86_64 with Intel TBM3 / AMD CPPC favored core speeds + 2 offline CPUs.
    MakeHomog = fun(Id, CoreId, Sibs, MaxF, Cppc) ->
        #{id => Id, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => CoreId,
          thread_siblings => Sibs, max_freq_khz => MaxF, cppc_highest_perf => Cppc,
          caches => [
              #{level => 2, type => <<"Unified">>, size_str => <<"1024K">>, line_size_bytes => 64, shared_cpu_ids => Sibs}
          ]}
    end,
    Cpus = [
        MakeHomog(0, 0, [0, 1], 5400000, 196),
        MakeHomog(1, 0, [0, 1], 5400000, 196),
        MakeHomog(2, 1, [2, 3], 5200000, 185),
        MakeHomog(3, 1, [2, 3], 5200000, 185),
        %% Offline CPUs lack topology/cpufreq/caches in sysfs
        #{id => 4, online => false, schedulable => false, caches => []},
        #{id => 5, online => false, schedulable => false, caches => []}
    ],
    Raw = #{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        page_size => 4096, linux_cpus => Cpus,
        affinity_cpu_ids => [0, 1, 2, 3, 4, 5],
        cgroup_cpuset => [0, 1, 2]
    },
    Topo = silico_cpu:normalize_raw(Raw, pure_erlang),
    #{topology := T, affinity := Aff} = Topo,
    ?assertEqual(false, maps:get(is_hybrid, T)),
    ?assertEqual(4, maps:get(logical_cpus, T)),
    ?assertEqual(2, maps:get(physical_cores, T)),
    ?assertEqual(1, length(maps:get(perf_levels, T))),
    [Pl0] = maps:get(perf_levels, T),
    ?assertEqual(homogeneous, maps:get(role, Pl0)),
    ?assertEqual(5400000, maps:get(max_freq_khz, Pl0)),
    %% cgroup_cpuset intersected with online + process affinity
    ?assertEqual([0, 1, 2], maps:get(cpu_ids, Aff)).

linux_per_cluster_core_id_beam_sct_test() ->
    MakeDtCpu = fun(Id, ClId, LocalCoreId, Cap, MaxF, Midr) ->
        #{id => Id, online => true, schedulable => true, package_id => 0, die_id => 0,
          cluster_id => ClId, core_id => LocalCoreId, thread_siblings => [Id],
          capacity => Cap, max_freq_khz => MaxF, midr => Midr, caches => []}
    end,
    Cpus =
        [MakeDtCpu(I, 0, I, 397, 1800000, 16#412fd050) || I <- [0, 1, 2, 3]] ++
        [MakeDtCpu(4, 1, 0, 1024, 2400000, 16#414fd0b0),
         MakeDtCpu(5, 1, 1, 1024, 2400000, 16#414fd0b0),
         MakeDtCpu(6, 2, 0, 1024, 2400000, 16#414fd0b0),
         MakeDtCpu(7, 2, 1, 1024, 2400000, 16#414fd0b0)],
    Raw = #{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        page_size => 4096, linux_cpus => Cpus, affinity_cpu_ids => lists:seq(0, 7)
    },
    Topo = silico_cpu:normalize_raw(Raw, nif),
    ?assertEqual(8, maps:get(physical_cores, maps:get(topology, Topo))),
    {ok, Sct} = silico_cpu:beam_sct(Topo),
    ?assertEqual(<<"L0c0p0:L1c1p0:L2c2p0:L3c3p0:L4c4p0:L5c5p0:L6c6p0:L7c7p0">>, Sct),
    assert_erts_accepts_sct(Sct).

linux_arm64_hwcap_bit_decoding_and_sve_vlen_test() ->
    Hw1NoSha3 = (1 bsl 1) bor (1 bsl 15) bor (1 bsl 16),
    Raw1 = #{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        linux_hwcap => Hw1NoSha3, linux_hwcap2 => 0,
        beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
    },
    Isa1 = maps:get(isa, silico_cpu:normalize_raw(Raw1, nif)),
    Feats1 = maps:get(features, Isa1),
    ?assert(lists:member(neon, Feats1)),
    ?assert(lists:member(rcpc, Feats1)),
    ?assertNot(lists:member(sha3, Feats1)),
    ?assertEqual(128, maps:get(vlen_bits, Isa1)),

    %% SVE2 + SME2 + EBF16 without explicit vlen_bits: must resolve to armv9.2-a and omit unknown vlen_bits
    Hw1Full = (1 bsl 1) bor (1 bsl 8) bor (1 bsl 9) bor (1 bsl 13) bor (1 bsl 14) bor (1 bsl 17) bor (1 bsl 20) bor (1 bsl 22),
    Hw2Full = (1 bsl 1) bor (1 bsl 9) bor (1 bsl 12) bor (1 bsl 13) bor (1 bsl 14) bor (1 bsl 17) bor (1 bsl 23) bor (1 bsl 32) bor (1 bsl 37),
    Raw2 = #{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        linux_hwcap => Hw1Full, linux_hwcap2 => Hw2Full,
        beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
    },
    Isa2 = maps:get(isa, silico_cpu:normalize_raw(Raw2, pure_erlang)),
    Feats2 = maps:get(features, Isa2),
    ?assertEqual(<<"armv9.2-a">>, maps:get(profile, Isa2)),
    ?assertNot(maps:is_key(vlen_bits, Isa2)),
    ?assert(lists:member(ebf16, Feats2)),
    ?assert(lists:member(jscvt, Feats2)),
    ?assert(lists:member(fcma, Feats2)),
    ?assert(lists:member(sha3, Feats2)),
    ?assert(lists:member(sve2, Feats2)),
    ?assert(lists:member(sve_i8mm, Feats2)),
    ?assert(lists:member(sme2, Feats2)).

linux_proc_auxv_and_cgroup_v1_parser_test() ->
    Aux64 = <<
        6:64/unsigned-little, 16384:64/unsigned-little,
        16:64/unsigned-little, 16#1234:64/unsigned-little,
        26:64/unsigned-little, 16#5678:64/unsigned-little,
        0:64/unsigned-little, 0:64/unsigned-little,
        6:64/unsigned-little, 4096:64/unsigned-little
    >>,
    Parsed64 = silico_cpu_linux_pure:parse_auxv(Aux64, 64, little),
    ?assertEqual(16384, maps:get(page_size, Parsed64)),
    ?assertEqual(16#1234, maps:get(hwcap, Parsed64)),
    ?assertEqual(16#5678, maps:get(hwcap2, Parsed64)),

    Aux32Be = <<
        6:32/unsigned-big, 4096:32/unsigned-big,
        16:32/unsigned-big, 16#ff:32/unsigned-big,
        0:32/unsigned-big, 0:32/unsigned-big
    >>,
    Parsed32 = silico_cpu_linux_pure:parse_auxv(Aux32Be, 32, big),
    ?assertEqual(4096, maps:get(page_size, Parsed32)),
    ?assertEqual(16#ff, maps:get(hwcap, Parsed32)),

    CgV1 = <<"5:cpuacct,cpu:/docker/abc123\n2:memory:/docker/abc123\n">>,
    ?assertEqual("/docker/abc123", silico_cpu_linux_pure:parse_cgroup_v1_cpu_path(CgV1)).

darwin_pure_sysctl_parser_and_mailbox_isolation_test() ->
    SampleArm = <<
        "hw.pagesize: 16384\n"
        "hw.cachelinesize: 128\n"
        "hw.logicalcpu: 10\n"
        "hw.physicalcpu: 10\n"
        "hw.packages: 1\n"
        "hw.nperflevels: 2\n"
        "machdep.cpu.brand_string: ARM64 SoC 10c\n"
        "hw.perflevel0.name: Performance\n"
        "hw.perflevel0.physicalcpu: 6\n"
        "hw.perflevel0.logicalcpu: 6\n"
        "hw.perflevel0.l2cachesize: 16777216\n"
        "hw.perflevel0.cpusperl2: 6\n"
        "hw.perflevel1.name: Efficiency\n"
        "hw.perflevel1.physicalcpu: 4\n"
        "hw.perflevel1.logicalcpu: 4\n"
        "hw.perflevel1.l2cachesize: 4194304\n"
        "hw.perflevel1.cpusperl2: 4\n"
        "hw.optional.neon: 1\n"
        "hw.optional.armv8_crc32: 1\n"
        "hw.optional.arm.FEAT_FP16: 1\n"
        "hw.optional.arm.FEAT_BF16: 1\n"
        "hw.optional.arm.FEAT_I8MM: 1\n"
        "hw.optional.arm.FEAT_SME: 1\n"
        "hw.optional.arm.FEAT_SME2: 1\n"
        "hw.optional.arm.sme_max_svl_b: 64\n"
        "hw.optional.amx_version: 2\n"
    >>,
    {ok, RawArm} = silico_cpu_darwin_pure:parse_sysctl_output(SampleArm, #{arch => aarch64, endian => little, ptr_bits => 64}),
    TopoArm = silico_cpu:normalize_raw(RawArm, pure_erlang),
    ?assertEqual(16384, maps:get(page_size, maps:get(memory, TopoArm))),
    ?assertEqual(512, maps:get(sme_svl_bits, maps:get(isa, TopoArm))),
    ?assertEqual([<<"apple.amx_v2">>], maps:get(vendor_extensions, maps:get(isa, TopoArm))),
    ?assert(lists:member(crc32, maps:get(features, maps:get(isa, TopoArm)))),

    %% Intel Mac dotted tokens + extfeatures lzcnt + lazy AVX-512 sysctls + L3 cache
    SampleIntel = <<
        "hw.pagesize: 4096\n"
        "hw.cachelinesize: 64\n"
        "hw.logicalcpu: 8\n"
        "hw.physicalcpu: 4\n"
        "hw.packages: 1\n"
        "hw.l3cachesize: 16777216\n"
        "machdep.cpu.brand_string: Intel Core x86_64\n"
        "machdep.cpu.features: SSE SSE2 SSE3 SSSE3 SSE4.1 SSE4.2 POPCNT CX16 AVX1.0 FMA F16C MOVBE XSAVE\n"
        "machdep.cpu.leaf7_features: AVX2 BMI1 BMI2 AVX512VNNI\n"
        "machdep.cpu.extfeatures: SYSCALL XD 1GBPAGE EM64T LAHF LZCNT\n"
        "hw.optional.avx512f: 1\n"
        "hw.optional.avx512dq: 1\n"
        "hw.optional.avx512cd: 1\n"
        "hw.optional.avx512bw: 1\n"
        "hw.optional.avx512vl: 1\n"
    >>,
    {ok, RawIntel} = silico_cpu_darwin_pure:parse_sysctl_output(SampleIntel, #{arch => x86_64, endian => little, ptr_bits => 64}),
    TopoIntel = silico_cpu:normalize_raw(RawIntel, pure_erlang),
    ?assertEqual(<<"x86-64-v4">>, maps:get(profile, maps:get(isa, TopoIntel))),
    ?assertEqual(512, maps:get(vlen_bits, maps:get(isa, TopoIntel))),
    ?assert(lists:member(avx512_vnni, maps:get(features, maps:get(isa, TopoIntel)))),
    ?assert(lists:member(lzcnt, maps:get(features, maps:get(isa, TopoIntel)))),
    ?assertEqual(8, maps:get(logical_cpus, maps:get(topology, TopoIntel))),
    ?assertEqual(1, length(maps:get(caches, maps:get(topology, TopoIntel)))),

    %% Verify calling pure_erlang under trap_exit leaves zero stray EXIT messages
    case os:type() of
        {unix, darwin} ->
            OldTrap = process_flag(trap_exit, true),
            try
                {ok, _} = silico_cpu:topology(#{method => pure_erlang}),
                receive
                    Msg -> ?assertEqual(no_stray_message, Msg)
                after 0 ->
                    ok
                end
            after
                process_flag(trap_exit, OldTrap)
            end;
        _ ->
            ok
    end.

linux_x86_hybrid_cgroup_numa_and_erts_sct_test() ->
    MakeX86 = fun(Id, CoreId, Sibs, MaxF, L2Shared) ->
        #{id => Id, online => true, schedulable => Id =< 5, package_id => 0, die_id => 0, core_id => CoreId,
          thread_siblings => Sibs, max_freq_khz => MaxF,
          caches => [
              #{level => 1, type => <<"Data">>, size_str => <<"48K">>, line_size_bytes => 64, shared_cpu_ids => Sibs},
              #{level => 2, type => <<"Unified">>, size_str => <<"1280K">>, line_size_bytes => 64, shared_cpu_ids => L2Shared}
          ]}
    end,
    Cpus = [
        MakeX86(0, 0, [0, 1], 5200000, [0, 1]),
        MakeX86(1, 0, [0, 1], 5200000, [0, 1]),
        MakeX86(2, 1, [2, 3], 5200000, [2, 3]),
        MakeX86(3, 1, [2, 3], 5200000, [2, 3]),
        MakeX86(4, 2, [4], 4100000, [4, 5, 6, 7]),
        MakeX86(5, 3, [5], 4100000, [4, 5, 6, 7]),
        MakeX86(6, 4, [6], 4100000, [4, 5, 6, 7]),
        MakeX86(7, 5, [7], 4100000, [4, 5, 6, 7])
    ],
    ProcBin = <<"processor\t: 0\nflags\t\t: sse sse2 pni ssse3 sse4_1 sse4_2 cx16 lahf_lm movbe xsave abm popcnt avx avx2 fma bmi1 bmi2 f16c avx512f\n\n"
                "processor\t: 4\nflags\t\t: sse sse2 pni ssse3 sse4_1 sse4_2 cx16 lahf_lm movbe xsave abm popcnt avx avx2 fma bmi1 bmi2 f16c\n">>,
    Raw = #{
        os => linux,
        arch => x86_64,
        endian => little,
        ptr_bits => 64,
        page_size => 4096,
        libc_abi => <<"gnu2.43">>,
        linux_cpus => Cpus,
        intel_core_cpu_ids => [0, 1, 2, 3],
        intel_atom_cpu_ids => [4, 5, 6, 7],
        affinity_cpu_ids => [0, 1, 2, 3, 4, 5],
        cgroup_cpu_quota => #{quota_us => 250000, period_us => 100000},
        numa_nodes => [
            #{id => 0, cpu_ids => [0, 1, 2, 3], distances => [10, 20]},
            #{id => 1, cpu_ids => [4, 5, 6, 7], distances => [20, 10]}
        ],
        proc_cpuinfo => ProcBin,
        %% CPUID on core 0 reports avx512f + vlen_bits=512, but intersection with /proc/cpuinfo
        %% must drop avx512f AND derive vlen_bits=256 from the final feature set.
        vlen_bits => 512,
        isa_features => [<<"sse">>, <<"sse2">>, <<"sse3">>, <<"ssse3">>, <<"sse4_1">>, <<"sse4_2">>,
                         <<"cx16">>, <<"lahf_lm">>, <<"movbe">>, <<"xsave">>, <<"lzcnt">>, <<"popcnt">>,
                         <<"avx">>, <<"avx2">>, <<"fma">>, <<"bmi1">>, <<"bmi2">>, <<"f16c">>, <<"avx512f">>]
    },
    Topo = silico_cpu:normalize_raw(Raw, nif),
    #{topology := T, isa := Isa, affinity := Aff, memory := Mem} = Topo,
    ?assertEqual(tso, maps:get(memory_model, Mem)),
    ?assertEqual(64, maps:get(cache_line_size, Mem)),
    ?assertEqual(<<"x86-64-v3">>, maps:get(profile, Isa)),
    ?assertEqual(256, maps:get(vlen_bits, Isa)),
    ?assertNot(lists:member(avx512f, maps:get(features, Isa))),
    ?assertNot(maps:is_key(sme_svl_bits, Isa)),
    ?assertEqual(8, maps:get(logical_cpus, T)),
    ?assertEqual(6, maps:get(physical_cores, T)),
    [P0, P1] = maps:get(perf_levels, T),
    ?assertEqual(performance, maps:get(role, P0)),
    ?assertNot(maps:is_key(name, P0)),
    ?assertNot(maps:is_key(microarch, P0)),
    ?assertEqual([0, 1, 2, 3], maps:get(cpu_ids, P0)),
    ?assertEqual(efficiency, maps:get(role, P1)),
    ?assertNot(maps:is_key(name, P1)),
    ?assertNot(maps:is_key(microarch, P1)),
    ?assertEqual([4, 5, 6, 7], maps:get(cpu_ids, P1)),
    ?assertEqual([0, 1, 2, 3, 4, 5], maps:get(cpu_ids, Aff)),
    ?assertEqual(2.5, maps:get(effective_cpus, maps:get(cgroup_cpu_quota, Aff))),
    {ok, Summary} = silico_cpu:format_topology(Topo),
    ?assert(binary:match(Summary, <<"Affinity: cpus=[0-5], quota=2.50, model=hard_affinity">>) =/= nomatch),
    %% Sub-NUMA (2 NUMA nodes in package 0) + SMT must produce valid L..t..c..N..p string accepted by ERTS!
    {ok, Sct} = silico_cpu:beam_sct(Topo),
    ?assertEqual(<<"L0t0c0N0p0:L1t1c0N0p0:L2t0c1N0p0:L3t1c1N0p0:L4t0c0N1p0:L5t0c1N1p0:L6t0c2N1p0:L7t0c3N1p0">>, Sct),
    assert_erts_accepts_sct(Sct).

cross_socket_multi_numa_and_beam_sct_erts_test() ->
    %% 2 sockets, 1 NUMA node per socket, 2 SMT threads per core -> L..t..c..p..N
    MakeCpu = fun(Id, Pkg, CoreId, Sibs) ->
        #{id => Id, online => true, schedulable => true, package_id => Pkg, die_id => 0, core_id => CoreId,
          thread_siblings => Sibs, caches => []}
    end,
    Raw = #{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64, page_size => 4096,
        linux_cpus => [
            MakeCpu(0, 0, 0, [0, 1]), MakeCpu(1, 0, 0, [0, 1]),
            MakeCpu(2, 1, 0, [2, 3]), MakeCpu(3, 1, 0, [2, 3])
        ],
        numa_nodes => [
            #{id => 0, cpu_ids => [0, 1], distances => [10, 21]},
            #{id => 1, cpu_ids => [2, 3], distances => [21, 10]}
        ]
    },
    Topo = silico_cpu:normalize_raw(Raw, nif),
    {ok, Sct} = silico_cpu:beam_sct(Topo),
    ?assertEqual(<<"L0t0c0p0N0:L1t1c0p0N0:L2t0c0p1N1:L3t1c0p1N1">>, Sct),
    assert_erts_accepts_sct(Sct),

    %% Pure BEAM fallback with NUMA nodes emits lowercase 'n' (accepted by ERTS)
    BeamRaw = #{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        beam_cpus => [
            #{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0, numa_node => 0},
            #{id => 1, online => true, schedulable => true, package_id => 1, core_id => 0, numa_node => 1}
        ]
    },
    BeamTopo = silico_cpu:normalize_raw(BeamRaw, beam),
    {ok, BeamSct} = silico_cpu:beam_sct(BeamTopo),
    ?assertEqual(<<"L0c0p0n0:L1c0p1n1">>, BeamSct),
    assert_erts_accepts_sct(BeamSct),
    %% Pure BEAM multi-NUMA topology populates topology.numa_nodes
    BeamNuma = maps:get(numa_nodes, maps:get(topology, BeamTopo)),
    ?assertEqual([0, 1], [maps:get(id, N) || N <- BeamNuma]),
    ?assertEqual([[0], [1]], [maps:get(cpu_ids, N) || N <- BeamNuma]).

linux_x86_capacity_per_cpu_dvfs_and_l3_ccd_test() ->
    %% 1. Dual-CCD x86_64 with uniform cpu_capacity=1024 (Linux >= 6.13), invalid cluster_id=65535,
    %%    per-CPU DVFS (amd-pstate), and asymmetric L3 caches (96 MiB vs 32 MiB).
    MakeCcd = fun(Id, Die, Core, Sibs, L3SizeStr, L3Shared) ->
        #{
            id => Id, online => true, schedulable => true,
            package_id => 0, die_id => Die, cluster_id => 65535, core_id => Core,
            thread_siblings => Sibs, capacity => 1024,
            min_freq_khz => 400000, max_freq_khz => 5400000,
            related_cpus => [Id], cppc_highest_perf => 166,
            caches => [
                #{level => 2, type => <<"Unified">>, size_str => <<"1024K">>, line_size_bytes => 64, shared_cpu_ids => Sibs},
                #{level => 3, type => <<"Unified">>, size_str => L3SizeStr, line_size_bytes => 64, shared_cpu_ids => L3Shared}
            ]
        }
    end,
    Cpus = [
        MakeCcd(0, 0, 0, [0, 2], <<"98304K">>, [0, 1, 2, 3]),
        MakeCcd(1, 0, 1, [1, 3], <<"98304K">>, [0, 1, 2, 3]),
        MakeCcd(2, 0, 0, [0, 2], <<"98304K">>, [0, 1, 2, 3]),
        MakeCcd(3, 0, 1, [1, 3], <<"98304K">>, [0, 1, 2, 3]),
        MakeCcd(4, 1, 2, [4, 6], <<"32768K">>, [4, 5, 6, 7]),
        MakeCcd(5, 1, 3, [5, 7], <<"32768K">>, [4, 5, 6, 7]),
        MakeCcd(6, 1, 2, [4, 6], <<"32768K">>, [4, 5, 6, 7]),
        MakeCcd(7, 1, 3, [5, 7], <<"32768K">>, [4, 5, 6, 7])
    ],
    Topo = silico_cpu:normalize_raw(#{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        page_size => 4096, linux_cpus => Cpus, affinity_cpu_ids => lists:seq(0, 7)
    }, nif),
    T = maps:get(topology, Topo),
    ?assertEqual(true, maps:get(is_hybrid, T)),
    [Pl0, Pl1] = maps:get(perf_levels, T),
    ?assertEqual([0, 1, 2, 3], maps:get(cpu_ids, Pl0)),
    ?assertEqual([4, 5, 6, 7], maps:get(cpu_ids, Pl1)),
    %% Per-CPU DVFS must NOT produce 8 fake clusters; L3 CCD clustering produces 2 clusters.
    [Cl0, Cl1] = maps:get(clusters, T),
    ?assertEqual(sysfs_cache, maps:get(source, Cl0)),
    ?assertEqual([0, 1, 2, 3], maps:get(cpu_ids, Cl0)),
    ?assertEqual([4, 5, 6, 7], maps:get(cpu_ids, Cl1)),
    ?assertNot(maps:is_key(clock_domain_id, Cl0)),
    ?assertEqual(8, length(maps:get(clock_domains, T))),

    %% 2. Homogeneous x86_64 with ITMT favored-core cpu_capacity jitter and per-CPU DVFS must NOT split.
    MakeItmt = fun(Id, Cap) ->
        #{
            id => Id, online => true, schedulable => true,
            package_id => 0, die_id => 0, cluster_id => 65535, core_id => Id,
            thread_siblings => [Id], capacity => Cap,
            min_freq_khz => 800000, max_freq_khz => 5000000,
            related_cpus => [Id],
            caches => [
                #{level => 2, type => <<"Unified">>, size_str => <<"1024K">>, line_size_bytes => 64, shared_cpu_ids => [Id]},
                #{level => 3, type => <<"Unified">>, size_str => <<"16384K">>, line_size_bytes => 64, shared_cpu_ids => [0, 1, 2, 3]}
            ]
        }
    end,
    TopoItmt = silico_cpu:normalize_raw(#{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        page_size => 4096,
        linux_cpus => [MakeItmt(0, 1024), MakeItmt(1, 1024), MakeItmt(2, 980), MakeItmt(3, 980)],
        affinity_cpu_ids => [0, 1, 2, 3]
    }, nif),
    TItmt = maps:get(topology, TopoItmt),
    ?assertEqual(false, maps:get(is_hybrid, TItmt)),
    ?assertEqual(1, length(maps:get(perf_levels, TItmt))),
    ?assertEqual(1, length(maps:get(clusters, TItmt))).

linux_intel_three_tier_lowpower_and_darwin_edge_cases_test() ->
    %% 1. Intel 3-tier hybrid (cpu_core, cpu_atom, cpu_lowpower) with equal max_freq_khz
    %%    verifies hint_priority ordering: p_core > e_core > lp_e_core.
    MakeHybrid = fun(Id, L2Str, L2Shared) ->
        #{
            id => Id, online => true, schedulable => true,
            package_id => 0, die_id => 0, core_id => Id,
            thread_siblings => [Id], max_freq_khz => 4000000,
            caches => [#{level => 2, type => <<"Unified">>, size_str => L2Str, line_size_bytes => 64, shared_cpu_ids => L2Shared}]
        }
    end,
    Topo3 = silico_cpu:normalize_raw(#{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        page_size => 4096,
        intel_core_cpu_ids => [0, 1],
        intel_atom_cpu_ids => [2, 3],
        intel_lowpower_cpu_ids => [4, 5],
        linux_cpus => [
            MakeHybrid(0, <<"2048K">>, [0]),
            MakeHybrid(1, <<"2048K">>, [1]),
            MakeHybrid(2, <<"4096K">>, [2, 3]),
            MakeHybrid(3, <<"4096K">>, [2, 3]),
            MakeHybrid(4, <<"2048K">>, [4, 5]),
            MakeHybrid(5, <<"2048K">>, [4, 5])
        ],
        affinity_cpu_ids => [0, 1, 2, 3, 4, 5]
    }, nif),
    [TierP, TierE, TierLP] = maps:get(perf_levels, maps:get(topology, Topo3)),
    ?assertEqual([0, 1], maps:get(cpu_ids, TierP)),
    ?assertEqual(performance, maps:get(role, TierP)),
    ?assertEqual([2, 3], maps:get(cpu_ids, TierE)),
    ?assertEqual(efficiency, maps:get(role, TierE)),
    ?assertEqual([4, 5], maps:get(cpu_ids, TierLP)),
    ?assertEqual(efficiency, maps:get(role, TierLP)),

    %% 2. Darwin x86_64: missing machdep.cpu.*features (e.g. Rosetta) must omit vlen_bits,
    %%    and avx512 sub-features must be gated on hw.optional.avx512f.
    SampleRosetta = <<
        "hw.pagesize: 4096\n"
        "hw.logicalcpu: 8\n"
        "hw.physicalcpu: 4\n"
        "hw.packages: 1\n"
        "hw.optional.avx512dq: 1\n"
        "hw.optional.avx512vl: 1\n"
    >>,
    {ok, RawRos} = silico_cpu_darwin_pure:parse_sysctl_output(
        SampleRosetta, #{os => macos, arch => x86_64, endian => little, ptr_bits => 64}
    ),
    TopoRos = silico_cpu:normalize_raw(RawRos, pure_erlang),
    IsaRos = maps:get(isa, TopoRos),
    ?assertEqual([], maps:get(features, IsaRos)),
    ?assertNot(maps:is_key(vlen_bits, IsaRos)),
    %% Intel Mac HT pairing in flat synthesis: 8 logical CPUs over 4 physical cores -> core_id 0,0,1,1,2,2,3,3
    CoreIds = [maps:get(core_id, C) || C <- maps:get(cpus, maps:get(topology, TopoRos))],
    ?assertEqual([0, 0, 1, 1, 2, 2, 3, 3], CoreIds).

flat_fallback_multi_socket_cluster_integrity_test() ->
    Raw = #{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        logical_cpus => 4, physical_cores => 4,
        beam_cpus => [
            #{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0},
            #{id => 1, online => true, schedulable => true, package_id => 0, core_id => 1},
            #{id => 2, online => true, schedulable => true, package_id => 1, core_id => 0},
            #{id => 3, online => true, schedulable => true, package_id => 1, core_id => 1}
        ]
    },
    Topo = silico_cpu:normalize_raw(Raw, beam),
    #{clusters := Cls, cpus := Cpus} = maps:get(topology, Topo),
    ?assertEqual(2, length(Cls)),
    ValidClIds = [maps:get(id, Cl) || Cl <- Cls],
    ?assert(lists:all(fun(C) -> lists:member(maps:get(cluster_id, C), ValidClIds) end, Cpus)).

riscv_vendor_ext_and_cross_hart_intersection_test() ->
    RawThead = #{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdc_zba_zbb_xtheadvector\n">>,
        beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
    },
    TopoThead = silico_cpu:normalize_raw(RawThead, pure_erlang),
    IsaT = maps:get(isa, TopoThead),
    ?assertNot(lists:member(v1_0, maps:get(features, IsaT))),
    ?assert(lists:member(<<"thead.vector071">>, maps:get(vendor_extensions, IsaT))),

    %% Hart 0 has full RVA23U64 (explicit _supm), hart 1 has full RVA22U64
    %% (lacks V and RVA23 additions) -> cross-hart intersection drops v1_0 and downgrades to rva22u64.
    Rva22Ext = "zba_zbb_zbs_zicntr_zihpm_zihintpause_zicbom_zicbop_zicboz_zfhmin_zkt_"
               "za64rs_zic64b_ziccamoa_ziccif_zicclsm_ziccrse",
    Rva23Ext = Rva22Ext ++ "_zvbb_zvfhmin_zvkt_zicond_zfa_zcb_zihintntl_zimop_zcmop_zawrs_supm",
    RawAsym = #{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        proc_cpuinfo => iolist_to_binary([
            "processor\t: 0\nisa\t\t: rv64imafdcv_", Rva23Ext, "\n\n",
            "processor\t: 1\nisa\t\t: rv64imafdc_", Rva22Ext, "\n"
        ]),
        beam_cpus => [
            #{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0},
            #{id => 1, online => true, schedulable => true, package_id => 0, core_id => 1}
        ]
    },
    IsaAsym = maps:get(isa, silico_cpu:normalize_raw(RawAsym, pure_erlang)),
    ?assertNot(lists:member(v1_0, maps:get(features, IsaAsym))),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, IsaAsym)),

    RawRva23 = #{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        proc_cpuinfo => iolist_to_binary(["processor\t: 0\nisa\t\t: rv64imafdcv_", Rva23Ext, "\n"]),
        beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
    },
    IsaR = maps:get(isa, silico_cpu:normalize_raw(RawRva23, pure_erlang)),
    ?assert(lists:member(v1_0, maps:get(features, IsaR))),
    ?assert(lists:member(supm, maps:get(features, IsaR))),
    ?assertEqual(<<"rva23u64">>, maps:get(profile, IsaR)),

    %% Partial extension sets must never overstate RVA22U64 or RVA23U64 conformance.
    IsaPartial22 = maps:get(isa, silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdcv_zba_zbb_zbs_zicond\n">>,
        beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
    }, pure_erlang)),
    ?assertEqual(<<"rva20u64">>, maps:get(profile, IsaPartial22)),

    IsaMissingZicbop = maps:get(isa, silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdcv_zba_zbb_zbs_zicntr_zihpm_zihintpause_"
                          "zicbom_zicboz_zfhmin_zkt_za64rs_zic64b_ziccamoa_ziccif_zicclsm_ziccrse_"
                          "zvbb_zvfhmin_zvkt_zicond_zfa_zcb_zihintntl_zimop_zcmop_zawrs_supm\n">>,
        beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
    }, pure_erlang)),
    ?assertEqual(<<"rva20u64">>, maps:get(profile, IsaMissingZicbop)),

    IsaMissingZvbb = maps:get(isa, silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        proc_cpuinfo => iolist_to_binary([
            "processor\t: 0\nisa\t\t: rv64imafdcv_", Rva22Ext,
            "_zvfhmin_zvkt_zicond_zfa_zcb_zihintntl_zimop_zcmop_zawrs_supm\n"
        ]),
        beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
    }, pure_erlang)),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, IsaMissingZvbb)).

isa_extended_x86_64_features_test() ->
    %% Linux x86_64 Leaf 7.0 & 7.1 compute/crypto/matrix flags (NIF + /proc/cpuinfo parity)
    ProcFlags = <<"processor\t: 0\nflags\t\t: sse sse2 pni ssse3 sse4_1 sse4_2 cx16 lahf_lm movbe xsave "
                  "abm popcnt avx avx2 fma bmi1 bmi2 f16c avx512f avx512dq avx512cd avx512bw avx512vl "
                  "avx512ifma avx512vbmi avx512_vbmi2 gfni vaes vpclmulqdq avx512_vnni avx512_bitalg "
                  "avx512_vpopcntdq avx512_bf16 avx_vnni sha512 sm3 sm4 avx_ifma amx_tile amx_fp16\n">>,
    NifFeats = [
        <<"sse">>, <<"sse2">>, <<"sse3">>, <<"ssse3">>, <<"sse4_1">>, <<"sse4_2">>,
        <<"cx16">>, <<"lahf_lm">>, <<"movbe">>, <<"xsave">>, <<"lzcnt">>, <<"popcnt">>,
        <<"avx">>, <<"avx2">>, <<"fma">>, <<"bmi1">>, <<"bmi2">>, <<"f16c">>,
        <<"avx512f">>, <<"avx512dq">>, <<"avx512cd">>, <<"avx512bw">>, <<"avx512vl">>,
        <<"avx512_ifma">>, <<"avx512_vbmi">>, <<"avx512_vbmi2">>, <<"gfni">>, <<"vaes">>,
        <<"vpclmulqdq">>, <<"avx512_vnni">>, <<"avx512_bitalg">>, <<"avx512_vpopcntdq">>,
        <<"avx512_bf16">>, <<"avx_vnni">>, <<"sha512">>, <<"sm3">>, <<"sm4">>,
        <<"avx_ifma">>, <<"amx_tile">>, <<"amx_fp16">>
    ],
    BaseCpu = [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}],
    IsaNif = maps:get(isa, silico_cpu:normalize_raw(#{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        proc_cpuinfo => ProcFlags, isa_features => NifFeats, beam_cpus => BaseCpu
    }, nif)),
    IsaPure = maps:get(isa, silico_cpu:normalize_raw(#{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        proc_cpuinfo => ProcFlags, beam_cpus => BaseCpu
    }, pure_erlang)),
    ?assertEqual(maps:get(features, IsaNif), maps:get(features, IsaPure)),
    ?assertEqual(<<"x86-64-v4">>, maps:get(profile, IsaNif)),
    ?assertEqual(512, maps:get(vlen_bits, IsaNif)),
    ExpectedNew = [
        avx512_ifma, avx512_vbmi, avx512_vbmi2, avx512_bitalg, avx512_vpopcntdq,
        gfni, vaes, vpclmulqdq, sha512, sm3, sm4, avx_ifma, amx_fp16
    ],
    lists:foreach(fun(F) -> ?assert(lists:member(F, maps:get(features, IsaNif))) end, ExpectedNew),

    %% Darwin x86_64 lazy AVX-512 sysctls + leaf7 crypto tokens
    SampleIntelExt = <<
        "hw.pagesize: 4096\n"
        "hw.logicalcpu: 4\n"
        "hw.physicalcpu: 4\n"
        "hw.packages: 1\n"
        "machdep.cpu.features: SSE SSE2 SSE3 SSSE3 SSE4.1 SSE4.2 POPCNT CX16 AVX1.0 FMA F16C MOVBE XSAVE\n"
        "machdep.cpu.leaf7_features: AVX2 BMI1 BMI2 GFNI VAES VPCLMULQDQ\n"
        "machdep.cpu.extfeatures: LAHF LZCNT\n"
        "hw.optional.avx512f: 1\n"
        "hw.optional.avx512dq: 1\n"
        "hw.optional.avx512ifma: 1\n"
        "hw.optional.avx512cd: 1\n"
        "hw.optional.avx512bw: 1\n"
        "hw.optional.avx512vl: 1\n"
        "hw.optional.avx512vbmi: 1\n"
        "hw.optional.avx512vbmi2: 1\n"
        "hw.optional.avx512bitalg: 1\n"
        "hw.optional.avx512vpopcntdq: 1\n"
    >>,
    {ok, RawIntelExt} = silico_cpu_darwin_pure:parse_sysctl_output(
        SampleIntelExt, #{os => macos, arch => x86_64, endian => little, ptr_bits => 64}
    ),
    IntelFeats = maps:get(features, maps:get(isa, silico_cpu:normalize_raw(RawIntelExt, pure_erlang))),
    lists:foreach(
        fun(F) -> ?assert(lists:member(F, IntelFeats)) end,
        [avx512_ifma, avx512_vbmi, avx512_vbmi2, avx512_bitalg, avx512_vpopcntdq, gfni, vaes, vpclmulqdq]
    ).

isa_extended_arm64_hwcap_and_darwin_test() ->
    %% Verify 1:1 parity between Linux ARM64 HWCAP/HWCAP2 bits and /proc/cpuinfo feature strings
    Hw1 =
        (1 bsl 1) bor (1 bsl 12) bor (1 bsl 16) bor (1 bsl 31) bor
        (1 bsl 35) bor (1 bsl 36) bor (1 bsl 37) bor (1 bsl 41) bor (1 bsl 42),
    Hw2 =
        (1 bsl 0) bor (1 bsl 16) bor (1 bsl 20) bor (1 bsl 21) bor (1 bsl 22) bor
        (1 bsl 26) bor (1 bsl 27) bor (1 bsl 28) bor (1 bsl 29) bor (1 bsl 30) bor
        (1 bsl 31) bor (1 bsl 33) bor (1 bsl 34) bor (1 bsl 36) bor (1 bsl 39) bor
        (1 bsl 40) bor (1 bsl 43) bor (1 bsl 44) bor (1 bsl 45) bor (1 bsl 46) bor
        (1 bsl 47) bor (1 bsl 48) bor (1 bsl 49) bor (1 bsl 50) bor (1 bsl 51) bor
        (1 bsl 52) bor (1 bsl 53) bor (1 bsl 54) bor (1 bsl 55) bor (1 bsl 56) bor
        (1 bsl 57) bor (1 bsl 58) bor (1 bsl 59) bor (1 bsl 60) bor (1 bsl 61) bor
        (1 bsl 62),
    ProcArm =
        <<"processor\t: 0\nFeatures\t: asimd asimdrdm dcpop pacg f8mm8 f8mm4 svef16mm sve2p2 sme2p2 "
          "dcpodp rng afp rpres mte3 smei8i32 smef16f32 smeb16f32 smef32f32 smefa64 wfxt sveebf16 "
          "cssc sve2p1 smei16i32 smebi32i32 mops hbc sveb16b16 lrcpc3 lse128 fpmr lut faminmax "
          "f8cvt f8fma f8dp4 f8dp2 f8e4m3 f8e5m2 smelutv2 smef8f16 smef8f32 smesf8fma smesf8dp4 smesf8dp2\n">>,
    BaseCpu = [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}],
    FeatsHwcap = maps:get(features, maps:get(isa, silico_cpu:normalize_raw(#{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        linux_hwcap => Hw1, linux_hwcap2 => Hw2, beam_cpus => BaseCpu
    }, nif))),
    FeatsProc = maps:get(features, maps:get(isa, silico_cpu:normalize_raw(#{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        proc_cpuinfo => ProcArm, beam_cpus => BaseCpu
    }, pure_erlang))),
    ?assertEqual(FeatsHwcap, FeatsProc),
    lists:foreach(
        fun(F) -> ?assert(lists:member(F, FeatsHwcap)) end,
        [rdm, dpb, dpb2, pacg, rng, afp, rpres, mte3, wfxt, cssc, mops, hbc, rcpc3, lse128,
         sve2p1, sve2p2, sve_ebf16, sve_b16b16, sve_f16mm, sme2p2, sme_fa64, sme_i8i32,
         sme_i16i32, sme_bi32i32, sme_f16f32, sme_b16f32, sme_f32f32, sme_f8f16, sme_f8f32,
         sme_lutv2, sme_sf8fma, sme_sf8dp4, sme_sf8dp2, fpmr, lut, faminmax, f8cvt, f8fma,
         f8dp4, f8dp2, f8e4m3, f8e5m2, f8mm8, f8mm4]
    ),

    %% Darwin aarch64 extended hw.optional.arm.* sysctls
    SampleMacArm = <<
        "hw.pagesize: 16384\n"
        "hw.logicalcpu: 8\n"
        "hw.physicalcpu: 8\n"
        "hw.packages: 1\n"
        "hw.optional.neon: 1\n"
        "hw.optional.arm.FEAT_PAuth2: 1\n"
        "hw.optional.arm.FEAT_FPAC: 1\n"
        "hw.optional.arm.FEAT_MTE3: 1\n"
        "hw.optional.arm.FEAT_MTE4: 1\n"
        "hw.optional.arm.FEAT_RDM: 1\n"
        "hw.optional.arm.FEAT_DPB: 1\n"
        "hw.optional.arm.FEAT_DPB2: 1\n"
        "hw.optional.arm.FEAT_AFP: 1\n"
        "hw.optional.arm.FEAT_RPRES: 1\n"
        "hw.optional.arm.FEAT_CSSC: 1\n"
        "hw.optional.arm.FEAT_HBC: 1\n"
        "hw.optional.arm.FEAT_WFxT: 1\n"
        "hw.optional.arm.FEAT_SVE_B16B16: 1\n"
        "hw.optional.arm.SME_I8I32: 1\n"
        "hw.optional.arm.SME_I16I32: 1\n"
        "hw.optional.arm.SME_BI32I32: 1\n"
        "hw.optional.arm.SME_F16F32: 1\n"
        "hw.optional.arm.SME_B16F32: 1\n"
        "hw.optional.arm.SME_F32F32: 1\n"
        "hw.optional.arm.FEAT_SME_F8F16: 1\n"
        "hw.optional.arm.FEAT_SME_F8F32: 1\n"
        "hw.optional.arm.FEAT_SME_LUTv2: 1\n"
        "hw.optional.arm.FEAT_FP8: 1\n"
        "hw.optional.arm.FEAT_FPMR: 1\n"
        "hw.optional.arm.FEAT_LUT: 1\n"
        "hw.optional.arm.FEAT_FAMINMAX: 1\n"
    >>,
    {ok, RawMacArm} = silico_cpu_darwin_pure:parse_sysctl_output(
        SampleMacArm, #{os => macos, arch => aarch64, endian => little, ptr_bits => 64}
    ),
    MacFeats = maps:get(features, maps:get(isa, silico_cpu:normalize_raw(RawMacArm, pure_erlang))),
    lists:foreach(
        fun(F) -> ?assert(lists:member(F, MacFeats)) end,
        [pauth2, fpac, mte3, mte4, rdm, dpb, dpb2, afp, rpres, cssc, hbc, wfxt, sve_b16b16,
         sme_i8i32, sme_i16i32, sme_bi32i32, sme_f16f32, sme_b16f32, sme_f32f32,
         sme_f8f16, sme_f8f32, sme_lutv2, fp8, fpmr, lut, faminmax]
    ).

isa_extended_riscv_and_rv32_test() ->
    BaseCpu = [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}],
    Rv64Isa =
        <<"processor\t: 0\nisa\t\t: rv64imafdcvbh_supm_za64rs_zaamo_zabha_zacas_zalasr_zalrsc_zawrs_"
          "zba_zbb_zbc_zbkb_zbkc_zbkx_zbs_zca_zcb_zcd_zcmop_zfa_zfbfmin_zfh_zfhmin_"
          "zic64b_zicbom_zicbop_zicboz_ziccamoa_ziccif_zicclsm_ziccrse_zicntr_zicond_zicsr_zifencei_"
          "zihintntl_zihintpause_zihpm_zimop_"
          "zk_zkn_zknd_zkne_zknh_zkr_zks_zksed_zksh_zkt_ztso_"
          "zvbb_zvbc_zve64d_zvfbfmin_zvfbfwma_zvfh_zvfhmin_zvkb_zvkg_zvkn_zvknc_zvkned_zvkng_"
          "zvknha_zvknhb_zvks_zvksc_zvksed_zvksg_zvksh_zvkt_xsmtmat_xsfvcp\n">>,
    Isa64 = maps:get(isa, silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        proc_cpuinfo => Rv64Isa, beam_cpus => BaseCpu
    }, pure_erlang)),
    Feats64 = maps:get(features, Isa64),
    ?assertEqual(<<"rva23u64">>, maps:get(profile, Isa64)),
    lists:foreach(
        fun(F) -> ?assert(lists:member(F, Feats64)) end,
        [rvb, rvh, supm, v1_0, za64rs, zaamo, zabha, zacas, zalasr, zalrsc, zawrs,
         zba, zbb, zbc, zbkb, zbkc, zbkx, zbs, zca, zcb, zcd, zcmop, zfa, zfbfmin, zfh, zfhmin,
         zic64b, zicbom, zicbop, zicboz, zicntr, zicond, zicsr, zifencei, zihintntl, zihintpause,
         zihpm, zimop, zk, zkn, zknd, zkne, zknh, zkr, zks, zksed, zksh, zkt, ztso,
         zvbb, zvbc, zve64d, zvfbfmin, zvfbfwma, zvfh, zvfhmin, zvkb, zvkg, zvkn, zvknc,
         zvkned, zvkng, zvknha, zvknhb, zvks, zvksc, zvksed, zvksg, zvksh, zvkt]
    ),
    ?assertEqual([<<"sifive.xsfvcp">>, <<"spacemit.xsmtmat">>], maps:get(vendor_extensions, Isa64)),

    %% riscv32 support with zcf + zve32f + generic vendor x* extension
    Isa32 = maps:get(isa, silico_cpu:normalize_raw(#{
        os => linux, arch => riscv32, endian => little, ptr_bits => 32,
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv32imafdc_zba_zbb_zbs_zcf_zve32f_xcustom\n">>,
        beam_cpus => BaseCpu
    }, pure_erlang)),
    Feats32 = maps:get(features, Isa32),
    ?assertNot(maps:is_key(profile, Isa32)),
    lists:foreach(fun(F) -> ?assert(lists:member(F, Feats32)) end, [rvi, rvm, rva, rvf, rvd, rvc, zba, zbb, zbs, zcf, zve32f]),
    ?assertEqual([<<"xcustom">>], maps:get(vendor_extensions, Isa32)).

linux_riscv_visionfive2_jh7110_hardware_dump_test() ->
    ProcCpuinfo = <<
        "processor\t: 0\n"
        "hart\t\t: 2\n"
        "isa\t\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb\n"
        "mmu\t\t: sv39\n"
        "uarch\t\t: sifive,u74-mc\n"
        "mvendorid\t: 0x489\n"
        "marchid\t\t: 0x8000000000000007\n"
        "mimpid\t\t: 0x4210427\n"
        "hart isa\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb\n\n"
        "processor\t: 1\n"
        "hart\t\t: 1\n"
        "isa\t\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb\n"
        "mmu\t\t: sv39\n"
        "uarch\t\t: sifive,u74-mc\n"
        "mvendorid\t: 0x489\n"
        "marchid\t\t: 0x8000000000000007\n"
        "mimpid\t\t: 0x4210427\n"
        "hart isa\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb\n\n"
        "processor\t: 2\n"
        "hart\t\t: 3\n"
        "isa\t\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb\n"
        "mmu\t\t: sv39\n"
        "uarch\t\t: sifive,u74-mc\n"
        "mvendorid\t: 0x489\n"
        "marchid\t\t: 0x8000000000000007\n"
        "mimpid\t\t: 0x4210427\n"
        "hart isa\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb\n\n"
        "processor\t: 3\n"
        "hart\t\t: 4\n"
        "isa\t\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb\n"
        "mmu\t\t: sv39\n"
        "uarch\t\t: sifive,u74-mc\n"
        "mvendorid\t: 0x489\n"
        "marchid\t\t: 0x8000000000000007\n"
        "mimpid\t\t: 0x4210427\n"
        "hart isa\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb\n"
    >>,
    MakeVf2Cpu = fun(Id, RawCoreId) ->
        #{
            id => Id, online => true, schedulable => true,
            package_id => 0, die_id => 0, cluster_id => 0, core_id => RawCoreId,
            thread_siblings => [Id], capacity => 1024,
            min_freq_khz => 375000, max_freq_khz => 1500000,
            related_cpus => [0, 1, 2, 3],
            caches => [
                #{level => 1, type => <<"Instruction">>, size_str => <<"32K">>, line_size_bytes => 64, shared_cpu_ids => [Id]},
                #{level => 1, type => <<"Data">>, size_str => <<"32K">>, line_size_bytes => 64, shared_cpu_ids => [Id]},
                #{level => 2, type => <<"Unified">>, size_str => <<"2048K">>, line_size_bytes => 64, shared_cpu_ids => [0, 1, 2, 3]}
            ]
        }
    end,
    Vf2AuxvBin = <<
        40:64/unsigned-little, 16#8000:64/unsigned-little,
        41:64/unsigned-little, 16#00080040:64/unsigned-little,
        42:64/unsigned-little, 16#8000:64/unsigned-little,
        43:64/unsigned-little, 16#00080040:64/unsigned-little,
        44:64/unsigned-little, 16#200000:64/unsigned-little,
        45:64/unsigned-little, 16#00100040:64/unsigned-little,
        16:64/unsigned-little, 16#112d:64/unsigned-little,
        6:64/unsigned-little, 4096:64/unsigned-little,
        0:64/unsigned-little, 0:64/unsigned-little
    >>,
    Vf2Auxv = silico_cpu_linux_pure:parse_auxv(Vf2AuxvBin, 64, little),
    RawPure0 = #{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [
            MakeVf2Cpu(0, 2),
            MakeVf2Cpu(1, 1),
            MakeVf2Cpu(2, 3),
            MakeVf2Cpu(3, 4)
        ],
        affinity_cpu_ids => [0, 1, 2, 3],
        numa_nodes => [#{id => 0, cpu_ids => [0, 1, 2, 3], distances => [10]}],
        proc_cpuinfo => ProcCpuinfo,
        dt_model => <<"StarFive VisionFive 2 v1.3B", 0>>
    },
    RawPure = silico_cpu_linux_pure:apply_auxv(RawPure0, riscv64, Vf2Auxv),
    %% NIF raw adds SYS_riscv_hwprobe values from the same JH7110 hardware (IMA_EXT_0=0x030c28000000001b)
    RawNif = RawPure#{
        riscv_mvendorid => 16#489,
        riscv_marchid => 16#8000000000000007,
        riscv_mimpid => 16#4210427,
        riscv_hwprobe_features => [
            <<"rvi">>, <<"rvm">>, <<"rva">>, <<"rvf">>, <<"rvd">>, <<"rvc">>,
            <<"zba">>, <<"zbb">>, <<"zca">>, <<"zcd">>, <<"zicntr">>, <<"zihpm">>,
            <<"zaamo">>, <<"zalrsc">>
        ]
    },
    TopoPure = silico_cpu:normalize_raw(RawPure, pure_erlang),
    TopoNif = silico_cpu:normalize_raw(RawNif, nif),
    %% Strict NIF / pure_erlang parity on standard Linux (only probe.method differs)
    ?assertEqual(maps:remove(probe, TopoPure), maps:remove(probe, TopoNif)),

    #{host := Host, memory := Mem, isa := Isa, topology := T} = TopoNif,
    ?assertEqual(<<"SiFive">>, maps:get(vendor, Host)),
    ?assertEqual(<<"StarFive VisionFive 2 v1.3B">>, maps:get(brand, Host)),
    ?assertEqual(4096, maps:get(page_size, Mem)),
    ?assertEqual(64, maps:get(cache_line_size, Mem)),
    ?assertEqual(weak, maps:get(memory_model, Mem)),
    ?assertEqual(<<"rva20u64">>, maps:get(profile, Isa)),
    ?assertEqual(
        [rva, rvc, rvd, rvf, rvi, rvm, zaamo, zalrsc, zba, zbb, zca, zcd, zicntr, zicsr, zifencei, zihpm],
        maps:get(features, Isa)
    ),
    ?assertEqual(false, maps:get(is_hybrid, T)),
    ?assertEqual(4, maps:get(logical_cpus, T)),
    ?assertEqual(4, maps:get(physical_cores, T)),
    ?assertEqual([0, 1, 2, 3], [maps:get(core_id, C) || C <- maps:get(cpus, T)]),
    ?assert(lists:all(fun(C) -> maps:get(microarch, C) =:= <<"SiFive U74-MC">> end, maps:get(cpus, T))),
    [Pl0] = maps:get(perf_levels, T),
    ?assertEqual(homogeneous, maps:get(role, Pl0)),
    ?assertEqual(<<"SiFive U74-MC">>, maps:get(microarch, Pl0)),
    ?assertEqual(1024, maps:get(capacity, Pl0)),
    ?assertEqual(1500000, maps:get(max_freq_khz, Pl0)),
    ?assertEqual(32768, maps:get(l1i_bytes, Pl0)),
    ?assertEqual(32768, maps:get(l1d_bytes, Pl0)),
    ?assertEqual(2097152, maps:get(l2_bytes, Pl0)),
    ?assertEqual(4, maps:get(cpus_per_l2, Pl0)),
    {ok, Caps} = silico_cpu:capabilities(TopoNif),
    ?assertEqual(<<"SiFive">>, maps:get(<<"cpu.vendor">>, Caps)),
    ?assertEqual(<<"StarFive VisionFive 2 v1.3B">>, maps:get(<<"cpu.brand">>, Caps)),
    ?assertEqual(<<"rva20u64">>, maps:get(<<"cpu.isa">>, Caps)),
    {ok, Summary} = silico_cpu:format_topology(TopoNif),
    ?assert(binary:match(Summary, <<"StarFive VisionFive 2 v1.3B">>) =/= nomatch),
    ?assert(binary:match(Summary, <<"SiFive U74-MC (homogeneous)">>) =/= nomatch),
    {ok, Sct} = silico_cpu:beam_sct(TopoNif),
    ?assertEqual(<<"L0c0p0:L1c1p0:L2c2p0:L3c3p0">>, Sct),
    assert_erts_accepts_sct(Sct).

linux_riscv_heterogeneous_big_little_hart_isa_test() ->
    %% Heterogeneous RISC-V SoC: 2x SiFive P670 (RVV + Zbs + Zicond) + 2x SiFive P550 (Zba + Zbb, no Zbs/RVV)
    %% plus 1 offline S7 monitor core (must be excluded from ISA intersection and perf levels).
    ProcHetero = <<
        "processor\t: 0\n"
        "isa\t\t: rv64imafdc\n"
        "uarch\t\t: sifive,p670\n"
        "mvendorid\t: 0x489\n"
        "hart isa\t: rv64imafdcv_zba_zbb_zbs_zicond\n\n"
        "processor\t: 1\n"
        "isa\t\t: rv64imafdc\n"
        "uarch\t\t: sifive,p670\n"
        "mvendorid\t: 0x489\n"
        "hart isa\t: rv64imafdcv_zba_zbb_zbs_zicond\n\n"
        "processor\t: 2\n"
        "isa\t\t: rv64imafdc\n"
        "uarch\t\t: sifive,p550\n"
        "mvendorid\t: 0x489\n"
        "marchid\t\t: 0x8000000000000008\n"
        "hart isa\t: rv64imafdc_zba_zbb\n\n"
        "processor\t: 3\n"
        "isa\t\t: rv64imafdc\n"
        "uarch\t\t: sifive,p550\n"
        "mvendorid\t: 0x489\n"
        "marchid\t\t: 0x8000000000000008\n"
        "hart isa\t: rv64imafdc_zba_zbb\n\n"
        "processor\t: 4\n"
        "isa\t\t: rv64imac\n"
        "uarch\t\t: sifive,s7\n"
        "mvendorid\t: 0x489\n"
        "marchid\t\t: 0x8000000000000007\n"
        "hart isa\t: rv64imac\n"
    >>,
    MakeCpu = fun(Id, Cap, MaxF, Rel) ->
        #{
            id => Id, online => true, schedulable => true,
            package_id => 0, die_id => 0, cluster_id => Id div 2, core_id => Id,
            thread_siblings => [Id], capacity => Cap,
            min_freq_khz => 500000, max_freq_khz => MaxF, related_cpus => Rel,
            caches => []
        }
    end,
    Raw = #{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        page_size => 4096,
        linux_cpus => [
            MakeCpu(0, 1024, 2000000, [0, 1]),
            MakeCpu(1, 1024, 2000000, [0, 1]),
            MakeCpu(2, 512, 1500000, [2, 3]),
            MakeCpu(3, 512, 1500000, [2, 3]),
            #{id => 4, online => false, schedulable => false, caches => []}
        ],
        affinity_cpu_ids => [0, 1, 2, 3],
        proc_cpuinfo => ProcHetero
    },
    Topo = silico_cpu:normalize_raw(Raw, pure_erlang),
    #{host := Host, isa := Isa, topology := T} = Topo,
    ?assertEqual(<<"SiFive">>, maps:get(vendor, Host)),
    %% Without dt_model or model name, brand falls back to fastest tier microarch
    ?assertEqual(<<"SiFive P670">>, maps:get(brand, Host)),
    ?assertEqual(true, maps:get(is_hybrid, T)),
    ?assertEqual(4, maps:get(logical_cpus, T)),
    [Pl0, Pl1] = maps:get(perf_levels, T),
    ?assertEqual(performance, maps:get(role, Pl0)),
    ?assertEqual(<<"SiFive P670">>, maps:get(microarch, Pl0)),
    ?assertEqual([0, 1], maps:get(cpu_ids, Pl0)),
    ?assertEqual(efficiency, maps:get(role, Pl1)),
    ?assertEqual(<<"SiFive P550">>, maps:get(microarch, Pl1)),
    ?assertEqual([2, 3], maps:get(cpu_ids, Pl1)),
    %% Online hart isa intersection keeps zba/zbb/rvf/rvd (offline S7 excluded) and drops v1_0/zbs/zicond
    Feats = maps:get(features, Isa),
    ?assertEqual(<<"rva20u64">>, maps:get(profile, Isa)),
    ?assert(lists:member(zba, Feats)),
    ?assert(lists:member(zbb, Feats)),
    ?assert(lists:member(rvf, Feats)),
    ?assert(lists:member(rvd, Feats)),
    ?assertNot(lists:member(zbs, Feats)),
    ?assertNot(lists:member(v1_0, Feats)),
    ?assertNot(lists:member(zicond, Feats)),

    %% Heterogeneous split works via microarch even when EAS cpu_capacity is absent
    NoCapCpus = [maps:remove(capacity, C) || C <- maps:get(linux_cpus, Raw)],
    TopoNoCap = silico_cpu:normalize_raw(Raw#{linux_cpus => NoCapCpus}, pure_erlang),
    ?assertEqual(true, maps:get(is_hybrid, maps:get(topology, TopoNoCap))),
    ?assertEqual(2, length(maps:get(perf_levels, maps:get(topology, TopoNoCap)))),
    %% Multi-tier topology must suppress process-global auxv cache-size fallback
    TopoHeteroAuxv = silico_cpu:normalize_raw(
        Raw#{l1i_bytes => 32768, l1d_bytes => 32768, l2_bytes => 2097152},
        pure_erlang
    ),
    [HPl0, HPl1] = maps:get(perf_levels, maps:get(topology, TopoHeteroAuxv)),
    ?assertNot(maps:is_key(l1d_bytes, HPl0)),
    ?assertNot(maps:is_key(l1d_bytes, HPl1)).

linux_riscv_auxv_hwprobe_and_metadata_fallbacks_test() ->
    %% 1. Real VisionFive 2 auxv binary without /proc/cpuinfo or sysfs cache/
    Vf2AuxvBin = <<
        40:64/unsigned-little, 16#8000:64/unsigned-little,
        41:64/unsigned-little, 16#00080040:64/unsigned-little,
        42:64/unsigned-little, 16#8000:64/unsigned-little,
        43:64/unsigned-little, 16#00080040:64/unsigned-little,
        44:64/unsigned-little, 16#200000:64/unsigned-little,
        45:64/unsigned-little, 16#00100040:64/unsigned-little,
        16:64/unsigned-little, 16#112d:64/unsigned-little,
        6:64/unsigned-little, 4096:64/unsigned-little,
        0:64/unsigned-little, 0:64/unsigned-little
    >>,
    Auxv = silico_cpu_linux_pure:parse_auxv(Vf2AuxvBin, 64, little),
    ?assertEqual(4096, maps:get(page_size, Auxv)),
    ?assertEqual(16#112d, maps:get(hwcap, Auxv)),
    ?assertEqual(32768, maps:get(l1i_cache_size, Auxv)),
    ?assertEqual(16#00080040, maps:get(l1i_cache_geometry, Auxv)),
    ?assertEqual(32768, maps:get(l1d_cache_size, Auxv)),
    ?assertEqual(16#00080040, maps:get(l1d_cache_geometry, Auxv)),
    ?assertEqual(2097152, maps:get(l2_cache_size, Auxv)),
    ?assertEqual(16#00100040, maps:get(l2_cache_geometry, Auxv)),

    MinimalCpus = [
        #{id => Id, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => Id, caches => []}
        || Id <- [0, 1]
    ],
    PureNoProc = silico_cpu_linux_pure:apply_auxv(
        #{os => linux, arch => riscv64, endian => little, ptr_bits => 64, linux_cpus => MinimalCpus, proc_cpuinfo => <<>>},
        riscv64,
        Auxv
    ),
    TopoPureFb = silico_cpu:normalize_raw(PureNoProc, pure_erlang),
    ?assertEqual(64, maps:get(cache_line_size, maps:get(memory, TopoPureFb))),
    %% AT_HWCAP-only fallback exposes only single-letter base bits, so profile stays absent.
    ?assertNot(maps:is_key(profile, maps:get(isa, TopoPureFb))),
    ?assertNot(maps:is_key(<<"cpu.isa">>, silico_cpu_normalize:capabilities(TopoPureFb))),
    ?assertEqual([rva, rvc, rvd, rvf, rvi, rvm], maps:get(features, maps:get(isa, TopoPureFb))),
    [PlFb] = maps:get(perf_levels, maps:get(topology, TopoPureFb)),
    ?assertEqual(32768, maps:get(l1i_bytes, PlFb)),
    ?assertEqual(32768, maps:get(l1d_bytes, PlFb)),
    ?assertEqual(2097152, maps:get(l2_bytes, PlFb)),

    %% 2. /proc/cpuinfo-absent NIF fallback using SYS_riscv_hwprobe IDs and IMA_EXT_0 bits
    NifNoProc = PureNoProc#{
        riscv_mvendorid => 16#489,
        riscv_marchid => 16#8000000000000007,
        riscv_mimpid => 16#4210427,
        riscv_hwprobe_features => [
            <<"rvi">>, <<"rvm">>, <<"rva">>, <<"rvf">>, <<"rvd">>, <<"rvc">>,
            <<"zba">>, <<"zbb">>, <<"zca">>, <<"zcd">>, <<"zicntr">>, <<"zihpm">>,
            <<"zaamo">>, <<"zalrsc">>
        ]
    },
    TopoNifFb = silico_cpu:normalize_raw(NifNoProc, nif),
    ?assertEqual(<<"SiFive">>, maps:get(vendor, maps:get(host, TopoNifFb))),
    ?assertEqual(<<"SiFive 7-Series">>, maps:get(brand, maps:get(host, TopoNifFb))),
    [PlNifFb] = maps:get(perf_levels, maps:get(topology, TopoNifFb)),
    ?assertEqual(<<"SiFive 7-Series">>, maps:get(microarch, PlNifFb)),
    ?assertEqual(<<"rva20u64">>, maps:get(profile, maps:get(isa, TopoNifFb))),
    ?assertEqual(
        [rva, rvc, rvd, rvf, rvi, rvm, zaamo, zalrsc, zba, zbb, zca, zcd, zicntr, zihpm],
        maps:get(features, maps:get(isa, TopoNifFb))
    ),

    %% 3. JEDEC JEP106 mvendorid table + uarch vendor/microarch fallbacks + model name precedence
    ?assertEqual(<<"Microchip">>, silico_cpu_normalize:decode_riscv_mvendorid(16#029)),
    ?assertEqual(<<"MIPS">>, silico_cpu_normalize:decode_riscv_mvendorid(16#127)),
    ?assertEqual(<<"Andes">>, silico_cpu_normalize:decode_riscv_mvendorid(16#31e)),
    ?assertEqual(<<"SiFive">>, silico_cpu_normalize:decode_riscv_mvendorid(16#489)),
    ?assertEqual(<<"T-Head">>, silico_cpu_normalize:decode_riscv_mvendorid(16#5b7)),
    ?assertEqual(<<"OpenHW Group">>, silico_cpu_normalize:decode_riscv_mvendorid(16#602)),
    ?assertEqual(<<"Ventana">>, silico_cpu_normalize:decode_riscv_mvendorid(16#61f)),
    ?assertEqual(<<"StarFive">>, silico_cpu_normalize:decode_riscv_mvendorid(16#67e)),
    ?assertEqual(<<"Rivos">>, silico_cpu_normalize:decode_riscv_mvendorid(16#6cf)),
    ?assertEqual(<<"SpacemiT">>, silico_cpu_normalize:decode_riscv_mvendorid(16#710)),
    ?assertEqual(<<"Tenstorrent">>, silico_cpu_normalize:decode_riscv_mvendorid(16#7a1)),
    ?assertEqual(<<"SOPHGO">>, silico_cpu_normalize:decode_riscv_mvendorid(16#8e0)),
    ?assertEqual(undefined, silico_cpu_normalize:decode_riscv_mvendorid(0)),

    %% Zero mvendorid falls back to uarch vendor prefix; unknown uarch preserved cleanly
    TopoTheadZero = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 0, caches => []}],
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdc\nuarch\t\t: thead,c910\nmvendorid\t: 0x0\nmarchid\t\t: 0x0\n">>
    }, pure_erlang),
    ?assertEqual(<<"T-Head">>, maps:get(vendor, maps:get(host, TopoTheadZero))),
    ?assertEqual(<<"T-Head C910">>, maps:get(brand, maps:get(host, TopoTheadZero))),

    TopoUnknownUarch = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 0, caches => []}],
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdc\nuarch\t\t: acme,rvcore1\nmvendorid\t: 0x0\n">>
    }, pure_erlang),
    ?assertEqual(<<"Acme">>, maps:get(vendor, maps:get(host, TopoUnknownUarch))),
    ?assertEqual(<<"acme,rvcore1">>, maps:get(brand, maps:get(host, TopoUnknownUarch))),

    %% /proc/cpuinfo model name takes precedence over dt_model
    TopoSpacemit = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 0, caches => []}],
        proc_cpuinfo => <<"processor\t: 0\nmodel name\t: Spacemit(R) X60\nisa\t\t: rv64imafdcv_zba_zbb_zbs_zicond\nmvendorid\t: 0x710\nmarchid\t\t: 0x8000000058000001\n">>,
        dt_model => <<"SpacemiT K1 Eval Board">>
    }, pure_erlang),
    ?assertEqual(<<"SpacemiT">>, maps:get(vendor, maps:get(host, TopoSpacemit))),
    ?assertEqual(<<"Spacemit(R) X60">>, maps:get(brand, maps:get(host, TopoSpacemit))),
    [PlSm] = maps:get(perf_levels, maps:get(topology, TopoSpacemit)),
    ?assertEqual(<<"SpacemiT X60">>, maps:get(microarch, PlSm)),

    %% ARM64 snapshots without /proc/cpuinfo model name keep host.brand absent even if dt_model is present
    TopoArmDt = silico_cpu:normalize_raw(#{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 0, midr => 16#414fd0b0, caches => []}],
        dt_model => <<"ARM64 SBC Board">>
    }, pure_erlang),
    ?assertNot(maps:is_key(brand, maps:get(host, TopoArmDt))).

linux_riscv_offline_hwprobe_and_incomplete_cpuinfo_test() ->
    %% 1. Offline CPU parity: /proc/cpuinfo only lists online CPU 0; CPU 3 is offline.
    %%    NIF hwprobe IDs must NOT label offline CPU 3, preserving strict NIF/pure_erlang parity.
    ProcOnlyOnline = <<
        "processor\t: 0\n"
        "isa\t\t: rv64imafdc_zba_zbb\n"
        "uarch\t\t: sifive,u74-mc\n"
        "mvendorid\t: 0x489\n"
        "marchid\t\t: 0x8000000000000007\n"
    >>,
    RawPureOff = #{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [
            #{id => 0, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 0, caches => []},
            #{id => 3, online => false, schedulable => false, package_id => 0, die_id => 0, core_id => 3, caches => []}
        ],
        proc_cpuinfo => ProcOnlyOnline
    },
    RawNifOff = RawPureOff#{
        riscv_mvendorid => 16#489,
        riscv_marchid => 16#8000000000000007
    },
    TopoPureOff = silico_cpu:normalize_raw(RawPureOff, pure_erlang),
    TopoNifOff = silico_cpu:normalize_raw(RawNifOff, nif),
    ?assertEqual(maps:remove(probe, TopoPureOff), maps:remove(probe, TopoNifOff)),
    {ok, Cpu0Off} = silico_cpu:logical_cpu(TopoNifOff, 0),
    {ok, Cpu3Off} = silico_cpu:logical_cpu(TopoNifOff, 3),
    ?assertEqual(<<"SiFive U74-MC">>, maps:get(microarch, Cpu0Off)),
    ?assertNot(maps:is_key(microarch, Cpu3Off)),

    %% Even when /proc/cpuinfo is empty, offline CPUs never inherit online harts' hwprobe microarch.
    TopoNifEmptyProc = silico_cpu:normalize_raw(RawNifOff#{proc_cpuinfo => <<>>}, nif),
    {ok, Cpu0NoProc} = silico_cpu:logical_cpu(TopoNifEmptyProc, 0),
    {ok, Cpu3NoProc} = silico_cpu:logical_cpu(TopoNifEmptyProc, 3),
    ?assertEqual(<<"SiFive 7-Series">>, maps:get(microarch, Cpu0NoProc)),
    ?assertNot(maps:is_key(microarch, Cpu3NoProc)),

    %% 2. Incomplete online-CPU /proc/cpuinfo coverage must not drop unmatched online CPUs.
    ProcMissingCpu1 = <<
        "processor\t: 0\n"
        "isa\t\t: rv64imac\n"
        "hart isa\t: rv64imacv\n\n"
        "isa\t\t: rv64imac\n"
    >>,
    TopoIncompNoAuxv = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [
            #{id => 0, online => true, schedulable => true, caches => []},
            #{id => 1, online => true, schedulable => true, caches => []}
        ],
        proc_cpuinfo => ProcMissingCpu1
    }, pure_erlang),
    ?assertEqual([], maps:get(features, maps:get(isa, TopoIncompNoAuxv))),

    %% With AT_HWCAP present, incomplete /proc/cpuinfo falls back cleanly to kernel baseline.
    TopoIncompAuxv = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#112d,
        linux_cpus => [
            #{id => 0, online => true, schedulable => true, caches => []},
            #{id => 1, online => true, schedulable => true, caches => []}
        ],
        proc_cpuinfo => ProcMissingCpu1
    }, pure_erlang),
    ?assertEqual([rva, rvc, rvd, rvf, rvi, rvm], maps:get(features, maps:get(isa, TopoIncompAuxv))),
    ?assertNot(silico_cpu:has_feature(TopoIncompAuxv, v1_0)),

    %% 3. Offline-only /proc/cpuinfo blocks must never leak into online ISA features.
    TopoOfflineOnly = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [
            #{id => 0, online => true, schedulable => true, caches => []},
            #{id => 1, online => true, schedulable => true, caches => []},
            #{id => 4, online => false, schedulable => false, caches => []}
        ],
        proc_cpuinfo => <<"processor\t: 4\nisa\t\t: rv64imac\n">>
    }, pure_erlang),
    ?assertEqual([], maps:get(features, maps:get(isa, TopoOfflineOnly))).

linux_riscv_rvv_hwcap_gating_and_hwprobe_ext_test() ->
    %% 1. RVV disabled for process (AT_HWCAP bit 21 = 0): fail closed and strip v1_0 and zv*/zve*.
    %%    Realistic Linux /proc/cpuinfo prints _ssnpm (never _supm) on S-mode kernels.
    Rva23BaseIsa =
        "rv64imafdcv_zba_zbb_zbs_zicbom_zicbop_zicboz_zicntr_zihpm_zihintpause_zfhmin_zkt_"
        "za64rs_zic64b_ziccamoa_ziccif_zicclsm_ziccrse_zicond_zvbb_zve64d_zvfhmin_zvkt_"
        "zfa_zcb_zihintntl_zimop_zcmop_zawrs",
    ProcRvv = iolist_to_binary([
        "processor\t: 0\nmmu\t\t: sv48\nisa\t\t: ", Rva23BaseIsa, "_ssnpm\n"
    ]),
    Cpu0 = [#{id => 0, online => true, schedulable => true, caches => []}],
    TopoProcDisabled = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#112d,
        linux_cpus => Cpu0,
        proc_cpuinfo => ProcRvv
    }, pure_erlang),
    ?assertNot(silico_cpu:has_feature(TopoProcDisabled, v1_0)),
    ?assertNot(silico_cpu:has_feature(TopoProcDisabled, zvbb)),
    ?assertNot(silico_cpu:has_feature(TopoProcDisabled, zve64d)),
    ?assertNot(silico_cpu:has_feature(TopoProcDisabled, zvfhmin)),
    ?assert(silico_cpu:has_feature(TopoProcDisabled, zicond)),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, maps:get(isa, TopoProcDisabled))),

    TopoHwprobeDisabled = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#112d,
        riscv_hwprobe_features => [
            <<"rvi">>, <<"rvm">>, <<"rva">>, <<"rvf">>, <<"rvd">>, <<"rvc">>,
            <<"v1_0">>, <<"zvbb">>, <<"zve64d">>, <<"zicond">>
        ],
        linux_cpus => Cpu0
    }, nif),
    ?assertNot(silico_cpu:has_feature(TopoHwprobeDisabled, v1_0)),
    ?assertNot(silico_cpu:has_feature(TopoHwprobeDisabled, zvbb)),
    ?assertNot(silico_cpu:has_feature(TopoHwprobeDisabled, zve64d)),
    ?assert(silico_cpu:has_feature(TopoHwprobeDisabled, zicond)),

    %% Zero AT_HWCAP (or unreadable /proc/self/auxv via apply_auxv) fails closed on vector features.
    TopoZeroHwcap = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 0,
        linux_cpus => Cpu0,
        proc_cpuinfo => ProcRvv
    }, nif),
    ?assertNot(silico_cpu:has_feature(TopoZeroHwcap, v1_0)),
    ?assertNot(silico_cpu:has_feature(TopoZeroHwcap, zvbb)),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, maps:get(isa, TopoZeroHwcap))),

    RawEmptyAuxv = silico_cpu_linux_pure:apply_auxv(
        #{os => linux, arch => riscv64, endian => little, ptr_bits => 64,
          linux_cpus => Cpu0, proc_cpuinfo => ProcRvv},
        riscv64,
        #{}
    ),
    ?assertEqual(0, maps:get(linux_hwcap, RawEmptyAuxv)),
    TopoEmptyAuxv = silico_cpu:normalize_raw(RawEmptyAuxv, pure_erlang),
    ?assertNot(silico_cpu:has_feature(TopoEmptyAuxv, v1_0)),
    ?assertNot(silico_cpu:has_feature(TopoEmptyAuxv, zvbb)),
    ?assertEqual(maps:remove(probe, TopoZeroHwcap), maps:remove(probe, TopoEmptyAuxv)),

    %% 2. RVV enabled for process (AT_HWCAP bit 21 = 1) preserves v1_0 and zv*/zve*.
    %%    Without authoritative hwprobe EXT_SUPM, /proc/cpuinfo _ssnpm fails closed
    %%    (no supm, profile stays rva22u64); NIF with hwprobe EXT_SUPM grants supm + rva23u64.
    HwcapWithV = 16#112d bor (1 bsl 21),
    RawProcEnabled = #{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => HwcapWithV,
        linux_cpus => Cpu0,
        proc_cpuinfo => ProcRvv
    },
    TopoProcEnabled = silico_cpu:normalize_raw(RawProcEnabled, pure_erlang),
    TopoProcEnabledNif = silico_cpu:normalize_raw(
        RawProcEnabled#{
            riscv_hwprobe_ima_ext_0 => true,
            riscv_hwprobe_features => [<<"rvi">>, <<"v1_0">>, <<"supm">>]
        },
        nif
    ),
    ?assert(silico_cpu:has_feature(TopoProcEnabled, v1_0)),
    ?assert(silico_cpu:has_feature(TopoProcEnabled, zvbb)),
    ?assert(silico_cpu:has_feature(TopoProcEnabled, zve64d)),
    ?assert(silico_cpu:has_feature(TopoProcEnabled, zvfhmin)),
    ?assertNot(silico_cpu:has_feature(TopoProcEnabled, supm)),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, maps:get(isa, TopoProcEnabled))),
    ?assert(silico_cpu:has_feature(TopoProcEnabledNif, supm)),
    ?assertEqual(<<"rva23u64">>, maps:get(profile, maps:get(isa, TopoProcEnabledNif))),
    ?assertEqual(
        lists:sort([supm | maps:get(features, maps:get(isa, TopoProcEnabled))]),
        maps:get(features, maps:get(isa, TopoProcEnabledNif))
    ),

    %% When authoritative hwprobe IMA_EXT_0 reports EXT_SUPM clear (e.g. CONFIG_RISCV_ISA_SUPM=n),
    %% NIF stays fail-closed (even vetoing an explicit _supm token) and stays at rva22u64.
    ProcExplicitSupm = iolist_to_binary([
        "processor\t: 0\nmmu\t\t: sv48\nisa\t\t: ", Rva23BaseIsa, "_supm\n"
    ]),
    TopoSupmVetoed = silico_cpu:normalize_raw(
        RawProcEnabled#{
            proc_cpuinfo => ProcExplicitSupm,
            riscv_hwprobe_ima_ext_0 => true,
            riscv_hwprobe_features => [<<"rvi">>, <<"v1_0">>]
        },
        nif
    ),
    ?assertNot(silico_cpu:has_feature(TopoSupmVetoed, supm)),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, maps:get(isa, TopoSupmVetoed))),

    TopoSupmVetoedEmpty = silico_cpu:normalize_raw(
        RawProcEnabled#{proc_cpuinfo => ProcExplicitSupm, riscv_hwprobe_ima_ext_0 => true},
        nif
    ),
    ?assertNot(silico_cpu:has_feature(TopoSupmVetoedEmpty, supm)),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, maps:get(isa, TopoSupmVetoedEmpty))),

    %% Malformed non-list and improper-list riscv_hwprobe_features must not crash normalization.
    TopoBadHwprobe = silico_cpu:normalize_raw(
        RawProcEnabled#{riscv_hwprobe_features => undefined},
        nif
    ),
    ?assert(silico_cpu:has_feature(TopoBadHwprobe, v1_0)),
    TopoImproperHwprobe = silico_cpu:normalize_raw(
        RawProcEnabled#{riscv_hwprobe_features => [rvi | undefined]},
        nif
    ),
    ?assert(silico_cpu:has_feature(TopoImproperHwprobe, v1_0)),
    TopoImproperFallback = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#112d,
        riscv_hwprobe_features => [rvi | undefined],
        linux_cpus => Cpu0
    }, nif),
    ?assertEqual([rva, rvc, rvd, rvf, rvi, rvm], maps:get(features, maps:get(isa, TopoImproperFallback))),
    ?assertNot(maps:is_key(profile, maps:get(isa, TopoImproperFallback))),

    %% Hardware _smnpm (with sv48, missing mmu, or mmu: none) must NOT infer userspace supm
    %% without authoritative hwprobe EXT_SUPM; hwprobe supm DOES grant supm + rva23u64.
    ProcSmnpmSmode = iolist_to_binary([
        "processor\t: 0\nmmu\t\t: sv48\nisa\t\t: ", Rva23BaseIsa, "_smnpm\n"
    ]),
    TopoSmnpmSmodePure = silico_cpu:normalize_raw(
        RawProcEnabled#{proc_cpuinfo => ProcSmnpmSmode},
        pure_erlang
    ),
    TopoSmnpmSmodeNif = silico_cpu:normalize_raw(
        RawProcEnabled#{proc_cpuinfo => ProcSmnpmSmode, riscv_hwprobe_features => [<<"rvi">>, <<"v1_0">>]},
        nif
    ),
    ?assertNot(silico_cpu:has_feature(TopoSmnpmSmodePure, supm)),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, maps:get(isa, TopoSmnpmSmodePure))),
    ?assertEqual(maps:remove(probe, TopoSmnpmSmodePure), maps:remove(probe, TopoSmnpmSmodeNif)),

    ProcSmnpmNoMmu = iolist_to_binary([
        "processor\t: 0\nisa\t\t: ", Rva23BaseIsa, "_smnpm\n"
    ]),
    TopoSmnpmNoMmu = silico_cpu:normalize_raw(
        RawProcEnabled#{proc_cpuinfo => ProcSmnpmNoMmu},
        pure_erlang
    ),
    ?assertNot(silico_cpu:has_feature(TopoSmnpmNoMmu, supm)),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, maps:get(isa, TopoSmnpmNoMmu))),

    TopoSmnpmHwprobeSupm = silico_cpu:normalize_raw(
        RawProcEnabled#{proc_cpuinfo => ProcSmnpmNoMmu, riscv_hwprobe_features => [<<"supm">>]},
        nif
    ),
    ?assert(silico_cpu:has_feature(TopoSmnpmHwprobeSupm, supm)),
    ?assertEqual(<<"rva23u64">>, maps:get(profile, maps:get(isa, TopoSmnpmHwprobeSupm))),

    ProcSmnpmMmode = iolist_to_binary([
        "processor\t: 0\nmmu\t\t: none\nisa\t\t: ", Rva23BaseIsa, "_smnpm\n"
    ]),
    TopoSmnpmMmodePure = silico_cpu:normalize_raw(
        RawProcEnabled#{proc_cpuinfo => ProcSmnpmMmode},
        pure_erlang
    ),
    TopoSmnpmMmodeNif = silico_cpu:normalize_raw(
        RawProcEnabled#{proc_cpuinfo => ProcSmnpmMmode, riscv_hwprobe_features => [<<"supm">>]},
        nif
    ),
    ?assertNot(silico_cpu:has_feature(TopoSmnpmMmodePure, supm)),
    ?assertEqual(<<"rva22u64">>, maps:get(profile, maps:get(isa, TopoSmnpmMmodePure))),
    ?assert(silico_cpu:has_feature(TopoSmnpmMmodeNif, supm)),
    ?assertEqual(<<"rva23u64">>, maps:get(profile, maps:get(isa, TopoSmnpmMmodeNif))),

    %% Big-endian riscv64 must never receive little-endian RVA20U64/RVA22U64/RVA23U64 profiles.
    TopoBigRva23 = silico_cpu:normalize_raw(
        RawProcEnabled#{endian => big, riscv_hwprobe_ima_ext_0 => true, riscv_hwprobe_features => [<<"supm">>]},
        nif
    ),
    TopoBigRva22 = silico_cpu:normalize_raw(RawProcEnabled#{endian => big, linux_hwcap => 0}, pure_erlang),
    ?assert(silico_cpu:has_feature(TopoBigRva23, supm)),
    ?assert(silico_cpu:has_feature(TopoBigRva23, v1_0)),
    ?assertNot(maps:is_key(profile, maps:get(isa, TopoBigRva23))),
    ?assertNot(maps:is_key(profile, maps:get(isa, TopoBigRva22))),

    %% Synthetic fixtures omitting linux_hwcap keep parsed ISA features.
    TopoNoHwcap = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => Cpu0,
        proc_cpuinfo => ProcRvv
    }, pure_erlang),
    ?assert(silico_cpu:has_feature(TopoNoHwcap, v1_0)),

    %% Embedded zve*-only cores (AT_HWCAP bit 21 = 0): fail closed identically on NIF and pure_erlang.
    TopoZveOnlyPure = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#100,
        linux_cpus => Cpu0,
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64i_zvbb_zve32x\n">>
    }, pure_erlang),
    TopoZveOnlyNif = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#100,
        riscv_hwprobe_features => [<<"rvi">>, <<"zvbb">>, <<"zve32x">>],
        linux_cpus => Cpu0
    }, nif),
    ?assertEqual([rvi], maps:get(features, maps:get(isa, TopoZveOnlyPure))),
    ?assertEqual([rvi], maps:get(features, maps:get(isa, TopoZveOnlyNif))),
    ?assertEqual(maps:remove(probe, TopoZveOnlyPure), maps:remove(probe, TopoZveOnlyNif)),

    %% 3. AT_HWCAP bit 7 is not defined upstream (no rvh); bit 1 (B) implies zba/zbb/zbs consistently.
    TopoBit7 = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#80,
        linux_cpus => Cpu0
    }, pure_erlang),
    ?assertEqual([], maps:get(features, maps:get(isa, TopoBit7))),

    TopoHwcapB = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#112f,
        linux_cpus => Cpu0
    }, pure_erlang),
    TopoProcB = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => Cpu0,
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdcb\n">>
    }, pure_erlang),
    TopoHwprobeB = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => Cpu0,
        riscv_hwprobe_features => [<<"rvi">>, <<"rvm">>, <<"rva">>, <<"rvf">>, <<"rvd">>, <<"rvc">>, <<"rvb">>]
    }, nif),
    ExpectedB = [rva, rvb, rvc, rvd, rvf, rvi, rvm, zba, zbb, zbs],
    ?assertEqual(ExpectedB, maps:get(features, maps:get(isa, TopoHwcapB))),
    ?assertEqual(ExpectedB, maps:get(features, maps:get(isa, TopoProcB))),
    ?assertEqual(ExpectedB, maps:get(features, maps:get(isa, TopoHwprobeB))),

    %% 4. RV32-only zilsd/zclsd and newly added Linux hwprobe.h UAPI extensions decode cleanly
    %%    (RV32 strips RV64-only supm; RV64 grants supm only via explicit _supm or hwprobe).
    NewEightRv32 = [zclsd, ziccamoa, ziccif, zicclsm, ziccrse, zicfilp, zicfiss, zilsd],
    ProcNewRv32 = <<"processor\t: 0\nisa\t\t: rv32imafdc_ssnpm_zilsd_zclsd_zicfilp_zicfiss_zicclsm_ziccamoa_ziccif_ziccrse\n">>,
    TopoNewProc = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv32, endian => little, ptr_bits => 32,
        linux_cpus => Cpu0,
        proc_cpuinfo => ProcNewRv32
    }, pure_erlang),
    TopoNewProcSupm = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv32, endian => little, ptr_bits => 32,
        linux_cpus => Cpu0,
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv32imafdc_supm_zilsd_zclsd_zicfilp_zicfiss_zicclsm_ziccamoa_ziccif_ziccrse\n">>
    }, pure_erlang),
    TopoNewHwprobe = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv32, endian => little, ptr_bits => 32,
        linux_cpus => Cpu0,
        riscv_hwprobe_features => [
            <<"rvi">>, <<"rvm">>, <<"rva">>, <<"rvf">>, <<"rvd">>, <<"rvc">>,
            <<"supm">>, <<"zilsd">>, <<"zclsd">>, <<"zicfilp">>, <<"zicfiss">>,
            <<"zicclsm">>, <<"ziccamoa">>, <<"ziccif">>, <<"ziccrse">>
        ]
    }, nif),
    ?assertEqual(maps:get(features, maps:get(isa, TopoNewProc)), maps:get(features, maps:get(isa, TopoNewHwprobe))),
    ?assertEqual(maps:get(features, maps:get(isa, TopoNewProc)), maps:get(features, maps:get(isa, TopoNewProcSupm))),
    ?assertNot(silico_cpu:has_feature(TopoNewProc, supm)),
    ?assertNot(silico_cpu:has_feature(TopoNewHwprobe, supm)),
    lists:foreach(fun(F) -> ?assert(silico_cpu:has_feature(TopoNewProc, F)) end, NewEightRv32),

    %% RV32-only zcf/zilsd/zclsd must be stripped on riscv64 from both /proc/cpuinfo and hwprobe.
    TopoRv64StripProc = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => Cpu0,
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdc_zcf_zilsd_zclsd_zba\n">>
    }, pure_erlang),
    TopoRv64StripHwprobe = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => Cpu0,
        riscv_hwprobe_features => [<<"rvi">>, <<"rvm">>, <<"rva">>, <<"rvf">>, <<"rvd">>, <<"rvc">>,
                                   <<"zcf">>, <<"zilsd">>, <<"zclsd">>, <<"zba">>]
    }, nif),
    lists:foreach(
        fun(F) ->
            ?assertNot(silico_cpu:has_feature(TopoRv64StripProc, F)),
            ?assertNot(silico_cpu:has_feature(TopoRv64StripHwprobe, F))
        end,
        [zcf, zilsd, zclsd]
    ),
    ?assert(silico_cpu:has_feature(TopoRv64StripProc, zba)),
    ?assert(silico_cpu:has_feature(TopoRv64StripHwprobe, zba)),
    %% RV32-only noise, gated-out vector features, unrecognized atoms, or base-only hwprobe
    %% matching AT_HWCAP must not unlock profile inference on riscv64 fallback.
    TopoRv64OnlyRv32Hwprobe = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#112d,
        riscv_hwprobe_features => [<<"zcf">>, <<"zilsd">>, <<"zclsd">>],
        linux_cpus => Cpu0
    }, nif),
    ?assertNot(maps:is_key(profile, maps:get(isa, TopoRv64OnlyRv32Hwprobe))),

    TopoRv64GatedVecHwprobe = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#112d,
        riscv_hwprobe_features => [<<"v1_0">>, <<"zvbb">>, v, bogus, ssnpm, smnpm],
        linux_cpus => Cpu0
    }, nif),
    ?assertEqual([rva, rvc, rvd, rvf, rvi, rvm], maps:get(features, maps:get(isa, TopoRv64GatedVecHwprobe))),
    ?assertNot(maps:is_key(profile, maps:get(isa, TopoRv64GatedVecHwprobe))),

    TopoRv64BaseOnlyHwprobe = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_hwcap => 16#112d,
        riscv_hwprobe_features => [<<"rvi">>, <<"rvm">>, <<"rva">>, <<"rvf">>, <<"rvd">>, <<"rvc">>],
        linux_cpus => Cpu0
    }, nif),
    ?assertEqual([rva, rvc, rvd, rvf, rvi, rvm], maps:get(features, maps:get(isa, TopoRv64BaseOnlyHwprobe))),
    ?assertNot(maps:is_key(profile, maps:get(isa, TopoRv64BaseOnlyHwprobe))),

    %% Atom features in hwprobe canonicalize identically to binaries and respect ima_ext_0 => false.
    TopoRv32AtomFilter = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv32, endian => little, ptr_bits => 32,
        linux_hwcap => 16#112d,
        riscv_hwprobe_features => [rvi, ssnpm, smnpm, supm, v, bogus],
        linux_cpus => Cpu0
    }, nif),
    ?assertEqual([rva, rvc, rvd, rvf, rvi, rvm], maps:get(features, maps:get(isa, TopoRv32AtomFilter))),

    TopoImaExt0False = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        riscv_hwprobe_ima_ext_0 => false,
        riscv_hwprobe_features => [<<"rvi">>, <<"supm">>],
        linux_cpus => Cpu0
    }, nif),
    ?assertNot(silico_cpu:has_feature(TopoImaExt0False, supm)).

linux_riscv_marchid_hart_pairing_dt_hex_and_cache_edge_cases_test() ->
    %% 1. Arch-aware commercial marchid & global open-source marchid (CVA6).
    ?assertEqual(<<"SiFive 7-Series">>, silico_cpu_normalize:decode_riscv_marchid(riscv64, 16#489, 16#8000000000000007)),
    ?assertEqual(<<"SiFive P550">>, silico_cpu_normalize:decode_riscv_marchid(riscv64, 16#489, 16#8000000000000008)),
    ?assertEqual(undefined, silico_cpu_normalize:decode_riscv_marchid(riscv64, 16#489, 16#80000007)),
    ?assertEqual(undefined, silico_cpu_normalize:decode_riscv_marchid(riscv64, 16#489, 16#80000008)),
    ?assertEqual(<<"SiFive 7-Series">>, silico_cpu_normalize:decode_riscv_marchid(riscv32, 16#489, 16#80000007)),
    ?assertEqual(<<"SiFive P550">>, silico_cpu_normalize:decode_riscv_marchid(riscv32, 16#489, 16#80000008)),
    ?assertEqual(undefined, silico_cpu_normalize:decode_riscv_marchid(riscv32, 16#489, 16#8000000000000007)),
    ?assertEqual(undefined, silico_cpu_normalize:decode_riscv_marchid(riscv32, 16#489, 16#8000000000000008)),
    ?assertEqual(<<"CVA6">>, silico_cpu_normalize:decode_riscv_marchid(riscv64, 0, 16#3)),
    ?assertEqual(<<"CVA6">>, silico_cpu_normalize:decode_riscv_marchid(riscv64, undefined, 16#3)),
    ?assertEqual(<<"CVA6">>, silico_cpu_normalize:decode_riscv_marchid(riscv64, 16#602, 16#3)),
    ?assertEqual(<<"CVA6">>, silico_cpu_normalize:decode_riscv_marchid(riscv32, 0, 16#3)),

    %% RV32 auxv + 32-bit commercial marchid end-to-end normalization
    Auxv32Bin = <<
        42:32/unsigned-little, 16#4000:32/unsigned-little,
        43:32/unsigned-little, 16#00040020:32/unsigned-little,
        16:32/unsigned-little, 16#112d:32/unsigned-little,
        6:32/unsigned-little, 4096:32/unsigned-little,
        0:32/unsigned-little, 0:32/unsigned-little
    >>,
    Auxv32 = silico_cpu_linux_pure:parse_auxv(Auxv32Bin, 32, little),
    RawRv32 = silico_cpu_linux_pure:apply_auxv(
        #{
            os => linux, arch => riscv32, endian => little, ptr_bits => 32,
            linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
            proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv32imafdc\nmvendorid\t: 0x489\nmarchid\t\t: 0x80000007\n">>
        },
        riscv32,
        Auxv32
    ),
    TopoRv32 = silico_cpu:normalize_raw(RawRv32, pure_erlang),
    ?assertEqual(<<"SiFive">>, maps:get(vendor, maps:get(host, TopoRv32))),
    ?assertEqual(<<"SiFive 7-Series">>, maps:get(brand, maps:get(host, TopoRv32))),
    ?assertEqual(32, maps:get(cache_line_size, maps:get(memory, TopoRv32))),
    [PlRv32] = maps:get(perf_levels, maps:get(topology, TopoRv32)),
    ?assertEqual(16384, maps:get(l1d_bytes, PlRv32)),

    %% 2. Never mix mvendorid from CPU 0 with marchid from CPU 1.
    ProcMixedHarts = <<
        "processor\t: 0\n"
        "isa\t\t: rv64imafdc\n"
        "mvendorid\t: 0x489\n\n"
        "processor\t: 1\n"
        "isa\t\t: rv64imafdc\n"
        "marchid\t\t: 0x8000000000000008\n"
    >>,
    TopoMixedLinux = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [
            #{id => 0, online => true, schedulable => true, caches => []},
            #{id => 1, online => true, schedulable => true, caches => []}
        ],
        proc_cpuinfo => ProcMixedHarts
    }, pure_erlang),
    ?assertEqual(<<"SiFive">>, maps:get(vendor, maps:get(host, TopoMixedLinux))),
    ?assertNot(maps:is_key(brand, maps:get(host, TopoMixedLinux))),

    TopoMixedBeam = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        beam_cpus => [
            #{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0},
            #{id => 1, online => true, schedulable => true, package_id => 0, core_id => 1}
        ],
        proc_cpuinfo => ProcMixedHarts
    }, pure_erlang),
    ?assertNot(maps:is_key(brand, maps:get(host, TopoMixedBeam))),

    %% CRLF-delimited /proc/cpuinfo must isolate blocks identically to LF-delimited blocks.
    ProcMixedCrlf = <<
        "processor\t: 0\r\n"
        "isa\t\t: rv64imafdc\r\n"
        "mvendorid\t: 0x489\r\n\r\n"
        "processor\t: 1\r\n"
        "isa\t\t: rv64imafdc\r\n"
        "marchid\t\t: 0x8000000000000008\r\n"
    >>,
    TopoMixedCrlf = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [
            #{id => 0, online => true, schedulable => true, caches => []},
            #{id => 1, online => true, schedulable => true, caches => []}
        ],
        proc_cpuinfo => ProcMixedCrlf
    }, pure_erlang),
    ?assertEqual(<<"SiFive">>, maps:get(vendor, maps:get(host, TopoMixedCrlf))),
    ?assertNot(maps:is_key(brand, maps:get(host, TopoMixedCrlf))),

    %% Open-source CVA6 with mvendorid=0 resolves cleanly via single hart.
    TopoCva6 = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdc\nmvendorid\t: 0x0\nmarchid\t\t: 0x3\n">>
    }, pure_erlang),
    ?assertEqual(<<"CVA6">>, maps:get(brand, maps:get(host, TopoCva6))),

    %% 3. UTF-8-safe ASCII-only dt_model trimming + 255-byte parity cap + JSON encodability.
    NonUtf8Dt = <<" \tBoard ", 16#E9, " X\r\n", 0, "ignored">>,
    ?assertEqual(undefined, silico_cpu_normalize:clean_dt_string(NonUtf8Dt)),
    ?assertEqual(undefined, silico_cpu_normalize:clean_dt_string(<<"Board ", 16#FF>>)),
    ?assertEqual(<<16#C2, 16#A0, "NBSP", 16#C2, 16#A0>>,
                 silico_cpu_normalize:clean_dt_string(<<16#C2, 16#A0, "NBSP", 16#C2, 16#A0>>)),
    LongDt = binary:copy(<<"A">>, 300),
    ?assertEqual(255, byte_size(silico_cpu_normalize:clean_dt_string(LongDt))),
    ?assertEqual(undefined, silico_cpu_normalize:clean_dt_string(<<" \t\r\n", 0, "after">>)),
    %% Truncating a valid 2-, 3-, or 4-byte UTF-8 sequence at byte 255 strips only the incomplete tail
    %% identically for raw pure_erlang input and C-255-byte-capped NIF input.
    Prefix254 = binary:copy(<<"A">>, 254),
    SplitUtf8_2 = <<Prefix254/binary, 16#C3, 16#A9>>,
    ?assertEqual(Prefix254, silico_cpu_normalize:clean_dt_string(SplitUtf8_2)),
    ?assertEqual(Prefix254, silico_cpu_normalize:clean_dt_string(binary:part(SplitUtf8_2, 0, 255))),
    Prefix253 = binary:copy(<<"B">>, 253),
    SplitUtf8_3 = <<Prefix253/binary, 16#E2, 16#82, 16#AC>>,
    ?assertEqual(Prefix253, silico_cpu_normalize:clean_dt_string(SplitUtf8_3)),
    ?assertEqual(Prefix253, silico_cpu_normalize:clean_dt_string(binary:part(SplitUtf8_3, 0, 255))),
    Prefix252 = binary:copy(<<"C">>, 252),
    SplitUtf8_4 = <<Prefix252/binary, 16#F0, 16#9F, 16#98, 16#80>>,
    ?assertEqual(Prefix252, silico_cpu_normalize:clean_dt_string(SplitUtf8_4)),
    ?assertEqual(Prefix252, silico_cpu_normalize:clean_dt_string(binary:part(SplitUtf8_4, 0, 255))),
    PrefixWithSpace = <<Prefix253/binary, " ">>,
    SplitUtf8Space = <<PrefixWithSpace/binary, 16#C3, 16#A9>>,
    ?assertEqual(Prefix253, silico_cpu_normalize:clean_dt_string(SplitUtf8Space)),
    ?assertEqual(Prefix253, silico_cpu_normalize:clean_dt_string(binary:part(SplitUtf8Space, 0, 255))),

    TopoNonUtf8Dt = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        dt_model => NonUtf8Dt
    }, nif),
    ?assertNot(maps:is_key(brand, maps:get(host, TopoNonUtf8Dt))),

    TopoSplitUtf8Nif = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        dt_model => binary:part(SplitUtf8_2, 0, 255)
    }, nif),
    TopoSplitUtf8Pure = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        dt_model => SplitUtf8_2
    }, pure_erlang),
    ?assertEqual(maps:remove(probe, TopoSplitUtf8Pure), maps:remove(probe, TopoSplitUtf8Nif)),
    ?assertEqual(Prefix254, maps:get(brand, maps:get(host, TopoSplitUtf8Nif))),
    %% Malformed UTF-8 in /proc/cpuinfo uarch must not leak invalid bytes or break JSON encoding.
    TopoBadUarch = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        dt_model => NonUtf8Dt,
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdc\nuarch\t\t: acme,", 16#FF, "\n">>
    }, pure_erlang),
    ?assertNot(maps:is_key(brand, maps:get(host, TopoBadUarch))),
    ?assertNot(maps:is_key(vendor, maps:get(host, TopoBadUarch))),
    {ok, BadUarchCpu0} = silico_cpu:logical_cpu(TopoBadUarch, 0),
    ?assertNot(maps:is_key(microarch, BadUarchCpu0)),

    TopoBadUarchVendor = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdc\nuarch\t\t: acm", 16#FF, ",core1\nmvendorid\t: 0x489\nmarchid\t\t: 0x8000000000000007\n">>
    }, pure_erlang),
    ?assertEqual(<<"SiFive">>, maps:get(vendor, maps:get(host, TopoBadUarchVendor))),
    ?assertEqual(<<"SiFive 7-Series">>, maps:get(brand, maps:get(host, TopoBadUarchVendor))),

    ValidUtf8Uarch = <<"acme,caf", 16#C3, 16#A9>>,
    TopoUtf8Uarch = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdc\nuarch\t\t: ", ValidUtf8Uarch/binary, "\n">>
    }, pure_erlang),
    ?assertEqual(<<"Acme">>, maps:get(vendor, maps:get(host, TopoUtf8Uarch))),
    ?assertEqual(ValidUtf8Uarch, maps:get(brand, maps:get(host, TopoUtf8Uarch))),

    %% Malformed and multi-byte UTF-8 x* vendor extensions in isa and hart isa stay JSON-safe.
    TopoBadVendorHartIsa = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        proc_cpuinfo => <<
            "processor\t: 0\n"
            "isa\t\t: rv64i\n"
            "hart isa\t: rv64i_x", 16#FF, "_xthead", 16#FF, "_xsmt", 16#FF,
            "_xsfv", 16#FF, "_x", 16#C3, "_xcustom\n"
        >>
    }, pure_erlang),
    ?assertEqual([<<"xcustom">>], maps:get(vendor_extensions, maps:get(isa, TopoBadVendorHartIsa))),

    TopoBadVendorIsa = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64i_x", 16#FF, "\n">>
    }, pure_erlang),
    ?assertEqual([], maps:get(vendor_extensions, maps:get(isa, TopoBadVendorIsa))),

    TopoUtf8VendorHartIsa = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        proc_cpuinfo => <<
            "processor\t: 0\n"
            "isa\t\t: rv64i\n"
            "hart isa\t: rv64i_x", 16#C3, 16#A9, "_XTHEAD", 16#C3, 16#A9, "\n"
        >>
    }, pure_erlang),
    ?assertEqual(
        [<<"thead.xthead", 16#C3, 16#A9>>, <<"x", 16#C3, 16#A9>>],
        maps:get(vendor_extensions, maps:get(isa, TopoUtf8VendorHartIsa))
    ),

    TopoUtf8VendorIsa = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64i_x", 16#C3, 16#A9, "\n">>
    }, pure_erlang),
    ?assertEqual(
        [<<"x", 16#C3, 16#A9>>],
        maps:get(vendor_extensions, maps:get(isa, TopoUtf8VendorIsa))
    ),

    %% Bounded read_file_prefix/2 caps reads at 255 bytes (matching C read_file_dt_str) and rejects directories.
    TmpDtPath = filename:join(tmp_base_dir(), "silico_dt_prefix_" ++ integer_to_list(erlang:unique_integer([positive]))),
    try
        ok = file:write_file(TmpDtPath, LongDt),
        ?assertEqual({ok, binary:part(LongDt, 0, 255)}, silico_cpu_linux_pure:read_file_prefix(TmpDtPath, 255)),
        ok = file:write_file(TmpDtPath, <<"short\0rest">>),
        ?assertEqual({ok, <<"short\0rest">>}, silico_cpu_linux_pure:read_file_prefix(TmpDtPath, 255)),
        ok = file:write_file(TmpDtPath, <<>>),
        ?assertEqual({ok, <<>>}, silico_cpu_linux_pure:read_file_prefix(TmpDtPath, 255)),
        ?assertMatch({error, _}, silico_cpu_linux_pure:read_file_prefix(tmp_base_dir(), 255))
    after
        _ = file:delete(TmpDtPath)
    end,

    case code:ensure_loaded(json) of
        {module, json} ->
            ?assert(is_binary(iolist_to_binary(json:encode(TopoNonUtf8Dt)))),
            ?assert(is_binary(iolist_to_binary(json:encode(TopoSplitUtf8Nif)))),
            ?assert(is_binary(iolist_to_binary(json:encode(TopoSplitUtf8Pure)))),
            ?assert(is_binary(iolist_to_binary(json:encode(TopoBadUarch)))),
            ?assert(is_binary(iolist_to_binary(json:encode(TopoBadUarchVendor)))),
            ?assert(is_binary(iolist_to_binary(json:encode(TopoUtf8Uarch)))),
            ?assert(is_binary(iolist_to_binary(json:encode(TopoBadVendorHartIsa)))),
            ?assert(is_binary(iolist_to_binary(json:encode(TopoBadVendorIsa)))),
            ?assert(is_binary(iolist_to_binary(json:encode(TopoUtf8VendorHartIsa)))),
            ?assert(is_binary(iolist_to_binary(json:encode(TopoUtf8VendorIsa))));
        _ ->
            ok
    end,

    %% 4. Signed hex prefixes ("0x+489", "0x-1") must be rejected.
    TopoBadHex = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}],
        proc_cpuinfo => <<"processor\t: 0\nisa\t\t: rv64imafdc\nmvendorid\t: 0x+489\nmarchid\t\t: 0x-1\n">>
    }, pure_erlang),
    ?assertNot(maps:is_key(vendor, maps:get(host, TopoBadHex))),
    ?assertNot(maps:is_key(brand, maps:get(host, TopoBadHex))),

    %% 5. Non-binary raw brand/vendor (e.g. []) cleanly fall back to /proc/cpuinfo.
    TopoNonBinFallback = silico_cpu:normalize_raw(#{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        brand => [],
        vendor => [],
        proc_cpuinfo => <<"processor\t: 0\nvendor_id\t: GenuineIntel\nmodel name\t: Example CPU\n">>
    }, pure_erlang),
    ?assertEqual(<<"Example CPU">>, maps:get(brand, maps:get(host, TopoNonBinFallback))),
    ?assertEqual(<<"GenuineIntel">>, maps:get(vendor, maps:get(host, TopoNonBinFallback))),

    %% 6. Cache-line precedence & per-level auxv cache fallback (0K / partial sysfs / offline CPU).
    AppliedKeepLine = silico_cpu_linux_pure:apply_auxv(
        #{cache_line_size => 128}, riscv64, #{l1d_cache_geometry => 64}
    ),
    ?assertEqual(128, maps:get(cache_line_size, AppliedKeepLine)),
    ?assertEqual(64, maps:get(auxv_cache_line_size, AppliedKeepLine)),

    %% Sysfs coherency_line_size (128) takes precedence over auxv geometry (64) on both NIF and pure_erlang.
    RawSysfsOverAuxv = silico_cpu_linux_pure:apply_auxv(
        #{
            os => linux, arch => riscv64, endian => little, ptr_bits => 64,
            linux_cpus => [
                #{id => 0, online => true, schedulable => true,
                  caches => [#{level => 1, type => <<"Data">>, size_str => <<"32K">>, line_size_bytes => 128, shared_cpu_ids => [0]}]}
            ]
        },
        riscv64,
        #{l1d_cache_geometry => 64}
    ),
    TopoSysfsOverAuxvPure = silico_cpu:normalize_raw(RawSysfsOverAuxv, pure_erlang),
    TopoSysfsOverAuxvNif = silico_cpu:normalize_raw(RawSysfsOverAuxv, nif),
    ?assertEqual(128, maps:get(cache_line_size, maps:get(memory, TopoSysfsOverAuxvPure))),
    ?assertEqual(128, maps:get(cache_line_size, maps:get(memory, TopoSysfsOverAuxvNif))),

    %% When sysfs lacks coherency_line_size, auxv_cache_line_size supplies the fallback.
    RawAuxvFallbackLine = silico_cpu_linux_pure:apply_auxv(
        #{
            os => linux, arch => riscv64, endian => little, ptr_bits => 64,
            linux_cpus => [#{id => 0, online => true, schedulable => true, caches => []}]
        },
        riscv64,
        #{l1d_cache_geometry => 64}
    ),
    TopoAuxvFallbackLine = silico_cpu:normalize_raw(RawAuxvFallbackLine, pure_erlang),
    ?assertEqual(64, maps:get(cache_line_size, maps:get(memory, TopoAuxvFallbackLine))),

    TopoOffLine = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        linux_cpus => [
            #{id => 0, online => false, schedulable => false,
              caches => [#{level => 1, type => <<"Data">>, size_str => <<"64K">>, line_size_bytes => 128, shared_cpu_ids => [0]}]},
            #{id => 1, online => true, schedulable => true,
              caches => [#{level => 1, type => <<"Data">>, size_str => <<"32K">>, line_size_bytes => 64, shared_cpu_ids => [1]}]}
        ]
    }, pure_erlang),
    ?assertEqual(64, maps:get(cache_line_size, maps:get(memory, TopoOffLine))),

    %% Zero sysfs cache ("0K") falls back per-level to auxv while positive sysfs L1I is kept.
    TopoZeroCache = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        l1i_bytes => 16384, l1d_bytes => 32768, l2_bytes => 2097152,
        linux_cpus => [
            #{id => 0, online => true, schedulable => true,
              caches => [
                  #{level => 1, type => <<"Instruction">>, size_str => <<"64K">>, line_size_bytes => 64, shared_cpu_ids => [0]},
                  #{level => 1, type => <<"Data">>, size_str => <<"0K">>, line_size_bytes => 64, shared_cpu_ids => [0]}
              ]}
        ]
    }, pure_erlang),
    [PlZero] = maps:get(perf_levels, maps:get(topology, TopoZeroCache)),
    ?assertEqual(65536, maps:get(l1i_bytes, PlZero)),
    ?assertEqual(32768, maps:get(l1d_bytes, PlZero)),
    ?assertEqual(2097152, maps:get(l2_bytes, PlZero)),

    %% Partial tier caches: CPU 0 lacks L1D, CPU 1 has 64K L1D + shared L2 size; sysfs beats auxv.
    TopoPartialTier = silico_cpu:normalize_raw(#{
        os => linux, arch => riscv64, endian => little, ptr_bits => 64,
        l1d_bytes => 32768, l2_bytes => 1048576,
        linux_cpus => [
            #{id => 0, online => true, schedulable => true,
              caches => [
                  #{level => 2, type => <<"Unified">>, shared_cpu_ids => [0, 1]}
              ]},
            #{id => 1, online => true, schedulable => true,
              caches => [
                  #{level => 1, type => <<"Data">>, size_str => <<"64K">>, line_size_bytes => 64, shared_cpu_ids => [1]},
                  #{level => 2, type => <<"Unified">>, size_str => <<"2048K">>, line_size_bytes => 64, shared_cpu_ids => [0, 1]}
              ]}
        ]
    }, pure_erlang),
    [PlPartial] = maps:get(perf_levels, maps:get(topology, TopoPartialTier)),
    ?assertEqual(65536, maps:get(l1d_bytes, PlPartial)),
    ?assertEqual(2097152, maps:get(l2_bytes, PlPartial)).

wasm_virtual_cpu_fallback_test() ->
    ?assertEqual({wasm32, true}, silico_cpu_beam:detect_arch("wasm32-unknown-wasi")),
    ?assertEqual({wasm64, true}, silico_cpu_beam:detect_arch("wasm64-unknown-wasi")),

    RawWasm32 = #{
        os => wasm,
        arch => wasm32,
        endian => little,
        ptr_bits => 32,
        logical_cpus => 4,
        physical_cores => 4,
        beam_cpus => [#{id => I, online => true, schedulable => true, package_id => 0, core_id => I} || I <- [0, 1, 2, 3]],
        affinity_cpu_ids => [0, 1, 2, 3],
        warnings => [<<"wasm_virtual_cpu_topology">>]
    },
    Topo32 = silico_cpu:normalize_raw(RawWasm32, beam),
    ?assertEqual(beam, maps:get(method, maps:get(probe, Topo32))),
    ?assertEqual(wasm, maps:get(os, maps:get(host, Topo32))),
    ?assertEqual(wasm32, maps:get(arch, maps:get(host, Topo32))),
    ?assertEqual(32, maps:get(ptr_bits, maps:get(host, Topo32))),
    ?assertEqual(4, maps:get(logical_cpus, maps:get(topology, Topo32))),
    ?assertEqual(virtual, maps:get(scheduling_model, maps:get(affinity, Topo32))),

    RawWasm64 = #{
        os => wasm,
        arch => wasm64,
        endian => little,
        ptr_bits => 64,
        logical_cpus => 2,
        physical_cores => 2,
        beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0},
                      #{id => 1, online => true, schedulable => true, package_id => 0, core_id => 1}],
        affinity_cpu_ids => [0, 1],
        warnings => [<<"wasm_virtual_cpu_topology">>]
    },
    Topo64 = silico_cpu:normalize_raw(RawWasm64, beam),
    ?assertEqual(beam, maps:get(method, maps:get(probe, Topo64))),
    ?assertEqual(wasm64, maps:get(arch, maps:get(host, Topo64))),
    ?assertEqual(64, maps:get(ptr_bits, maps:get(host, Topo64))),
    ?assertEqual(2, maps:get(logical_cpus, maps:get(topology, Topo64))).

midr_and_size_helpers_test() ->
    ?assertEqual(<<"Cortex-A720">>, silico_cpu_normalize:decode_midr(16#410fd811)),
    ?assertEqual(<<"Cortex-A520">>, silico_cpu_normalize:decode_midr(16#410fd801)),
    ?assertEqual(<<"Cortex-A76">>, silico_cpu_normalize:decode_midr(16#414fd0b0)),
    ?assertEqual(<<"Denver">>, silico_cpu_normalize:decode_midr(16#4e0f0000)),
    ?assertEqual(<<"Denver">>, silico_cpu_normalize:decode_midr(16#4e000000)),
    ?assertEqual(<<"Denver 2">>, silico_cpu_normalize:decode_midr(16#4e0f0030)),
    ?assertEqual(<<"Carmel">>, silico_cpu_normalize:decode_midr(16#4e0f0040)),
    ?assertEqual(undefined, silico_cpu_normalize:decode_midr(16#61000230)),
    ?assertEqual(<<"NVIDIA">>, silico_cpu_normalize:decode_midr_vendor(16#4e0f0040)),
    ?assertEqual(<<"NVIDIA">>, silico_cpu_normalize:decode_midr_vendor(16#4e0f0030)),
    ?assertEqual(<<"NVIDIA">>, silico_cpu_normalize:decode_midr_vendor(16#4e0f0000)),
    ?assertEqual(<<"ARM">>, silico_cpu_normalize:decode_midr_vendor(16#410fd811)),
    ?assertEqual(<<"Qualcomm">>, silico_cpu_normalize:decode_midr_vendor(16#51000010)),
    ?assertEqual(<<"Ampere">>, silico_cpu_normalize:decode_midr_vendor(16#c00fac30)),
    ?assertEqual(<<"NVIDIA">>, silico_cpu_normalize:decode_arm_implementer(16#4e)),
    ?assertEqual(undefined, silico_cpu_normalize:decode_arm_implementer(16#00)),
    ?assertEqual(undefined, silico_cpu_normalize:decode_midr_vendor(0)),
    ?assertEqual(65536, silico_cpu_normalize:parse_size_bytes(<<"64K">>)),
    ?assertEqual(16777216, silico_cpu_normalize:parse_size_bytes(<<"16M">>)),
    ?assertEqual([0, 1, 2, 3, 6, 7], silico_cpu_linux_pure:parse_cpulist("0-3,6-7")).

linux_arm64_nvidia_midr_vendor_and_microarch_test() ->
    %% 1. Homogeneous 8-core NVIDIA Carmel (midr = 0x4e0f0040) with strict NIF / pure_erlang parity.
    MakeCarmel = fun(Id) ->
        PairStart = (Id div 2) * 2,
        #{
            id => Id, online => true, schedulable => true,
            package_id => Id div 2, die_id => 0, core_id => Id rem 2,
            thread_siblings => [Id], capacity => 1024,
            min_freq_khz => 115200, max_freq_khz => 2265600,
            related_cpus => lists:seq(0, 7), midr => 16#4e0f0040,
            caches => [
                #{level => 1, type => <<"Data">>, size_str => <<"64K">>, line_size_bytes => 64, shared_cpu_ids => [Id]},
                #{level => 1, type => <<"Instruction">>, size_str => <<"128K">>, line_size_bytes => 64, shared_cpu_ids => [Id]},
                #{level => 2, type => <<"Unified">>, size_str => <<"2048K">>, line_size_bytes => 64, shared_cpu_ids => [PairStart, PairStart + 1]},
                #{level => 3, type => <<"Unified">>, size_str => <<"4096K">>, line_size_bytes => 64, shared_cpu_ids => lists:seq(0, 7)}
            ]
        }
    end,
    ProcCarmel = iolist_to_binary([
        io_lib:format(
            "processor\t: ~B\n"
            "model name\t: ARMv8 Processor rev 0 (v8l)\n"
            "Features\t: fp asimd evtstrm aes pmull sha1 sha2 crc32 atomics fphp asimdhp cpuid asimdrdm dcpop\n"
            "CPU implementer\t: 0x4e\n"
            "CPU architecture: 8\n"
            "CPU variant\t: 0x0\n"
            "CPU part\t: 0x004\n"
            "CPU revision\t: 0\n\n",
            [Id]
        )
        || Id <- lists:seq(0, 7)
    ]),
    RawCarmel = #{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        page_size => 4096,
        linux_hwcap => 16#117fb,
        linux_hwcap2 => 0,
        linux_cpus => [MakeCarmel(Id) || Id <- lists:seq(0, 7)],
        affinity_cpu_ids => lists:seq(0, 7),
        proc_cpuinfo => ProcCarmel
    },
    TopoNif = silico_cpu:normalize_raw(RawCarmel, nif),
    TopoPure = silico_cpu:normalize_raw(RawCarmel, pure_erlang),
    ?assertEqual(maps:remove(probe, TopoPure), maps:remove(probe, TopoNif)),
    ?assertEqual(<<"NVIDIA">>, maps:get(vendor, maps:get(host, TopoNif))),
    ?assertEqual(<<"ARMv8 Processor rev 0 (v8l)">>, maps:get(brand, maps:get(host, TopoNif))),
    [Pl0] = maps:get(perf_levels, maps:get(topology, TopoNif)),
    ?assertEqual(homogeneous, maps:get(role, Pl0)),
    ?assertEqual(<<"Carmel">>, maps:get(microarch, Pl0)),
    ?assert(lists:all(fun(C) -> maps:get(microarch, C) =:= <<"Carmel">> end, maps:get(cpus, maps:get(topology, TopoNif)))),
    {ok, Caps} = silico_cpu:capabilities(TopoNif),
    ?assertEqual(<<"NVIDIA">>, maps:get(<<"cpu.vendor">>, Caps)),

    %% 2. /proc/cpuinfo fallback without sysfs midr_el1 for Denver (0x000) and Denver 2 (0x003).
    CheckProcOnly = fun(PartHex, ExpectedMicroarch) ->
        ProcBin = iolist_to_binary([
            "processor\t: 0\n"
            "Features\t: fp asimd aes pmull sha1 sha2 crc32\n"
            "CPU implementer\t: 0x4e\n"
            "CPU part\t: ", PartHex, "\n"
        ]),
        Topo = silico_cpu:normalize_raw(#{
            os => linux, arch => aarch64, endian => little, ptr_bits => 64,
            linux_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 0, caches => []}],
            proc_cpuinfo => ProcBin
        }, pure_erlang),
        ?assertEqual(<<"NVIDIA">>, maps:get(vendor, maps:get(host, Topo))),
        [Pl] = maps:get(perf_levels, maps:get(topology, Topo)),
        ?assertEqual(ExpectedMicroarch, maps:get(microarch, Pl))
    end,
    CheckProcOnly("0x000", <<"Denver">>),
    CheckProcOnly("0x003", <<"Denver 2">>),
    CheckProcOnly("0x004", <<"Carmel">>),

    %% 3. Heterogeneous Denver 2 (rank 0) + Cortex-A57 (rank 1) resolves vendor from fastest tier.
    TopoHybrid = silico_cpu:normalize_raw(#{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        linux_cpus => [
            #{id => 0, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 0,
              capacity => 768, max_freq_khz => 2035200, related_cpus => [0, 3], midr => 16#411fd073, caches => []},
            #{id => 1, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 1,
              capacity => 1024, max_freq_khz => 2035200, related_cpus => [1, 2], midr => 16#4e0f0030, caches => []},
            #{id => 2, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 2,
              capacity => 1024, max_freq_khz => 2035200, related_cpus => [1, 2], midr => 16#4e0f0030, caches => []},
            #{id => 3, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 3,
              capacity => 768, max_freq_khz => 2035200, related_cpus => [0, 3], midr => 16#411fd073, caches => []}
        ],
        affinity_cpu_ids => [0, 1, 2, 3]
    }, nif),
    ?assertEqual(<<"NVIDIA">>, maps:get(vendor, maps:get(host, TopoHybrid))),
    [HybridP0, HybridP1] = maps:get(perf_levels, maps:get(topology, TopoHybrid)),
    ?assertEqual(<<"Denver 2">>, maps:get(microarch, HybridP0)),
    ?assertEqual(<<"Cortex-A57">>, maps:get(microarch, HybridP1)),

    %% 4. Offline CPU MIDR must not override online CPU vendor; explicit raw vendor takes precedence.
    TopoOffline = silico_cpu:normalize_raw(#{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        linux_cpus => [
            #{id => 0, online => false, schedulable => false, midr => 16#4e0f0040, caches => []},
            #{id => 1, online => true, schedulable => true, package_id => 0, die_id => 0, core_id => 1, midr => 16#414fd0b0, caches => []}
        ]
    }, pure_erlang),
    ?assertEqual(<<"ARM">>, maps:get(vendor, maps:get(host, TopoOffline))),

    TopoExplicitVendor = silico_cpu:normalize_raw(RawCarmel#{vendor => <<"CustomVendor">>}, nif),
    ?assertEqual(<<"CustomVendor">>, maps:get(vendor, maps:get(host, TopoExplicitVendor))).

arm64_cntfrq_hz_and_dt_clock_frequency_test() ->
    %% 1. Live ARM64 NIF host exposes positive cntfrq_hz (e.g. 24 MHz, 54 MHz, 1 GHz)
    {ok, LiveTopo} = silico_cpu:topology(),
    LiveHost = maps:get(host, LiveTopo),
    LiveIsa = maps:get(isa, LiveTopo),
    LiveMethod = maps:get(method, maps:get(probe, LiveTopo)),
    case {maps:get(arch, LiveHost), LiveMethod} of
        {aarch64, nif} ->
            Freq = maps:get(cntfrq_hz, LiveIsa),
            ?assert(is_integer(Freq) andalso Freq > 0),
            {ok, LiveCaps} = silico_cpu:capabilities(LiveTopo),
            ?assertEqual(Freq, maps:get(<<"cpu.cntfrq_hz">>, LiveCaps)),
            {ok, LiveSummary} = silico_cpu:format_topology(LiveTopo),
            ?assert(binary:match(LiveSummary, <<"cntfrq=">>) =/= nomatch);
        _ ->
            ok
    end,

    %% 2. Fixture normalization, capabilities, formatting, and JSON encoding across ARM64 frequencies
    MakeArmRaw = fun(FreqOpt) ->
        Base = #{
            os => linux, arch => aarch64, endian => little, ptr_bits => 64,
            page_size => 4096,
            linux_hwcap => (1 bsl 1),
            linux_hwcap2 => 0,
            beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
        },
        case FreqOpt of
            undefined -> Base;
            F -> Base#{cntfrq_hz => F}
        end
    end,
    lists:foreach(
        fun({Freq, ExpectedFmt}) ->
            Topo = silico_cpu:normalize_raw(MakeArmRaw(Freq), nif),
            ?assertEqual(Freq, maps:get(cntfrq_hz, maps:get(isa, Topo))),
            {ok, Caps} = silico_cpu:capabilities(Topo),
            ?assertEqual(Freq, maps:get(<<"cpu.cntfrq_hz">>, Caps)),
            {ok, Summary} = silico_cpu:format_topology(Topo),
            ?assert(binary:match(Summary, ExpectedFmt) =/= nomatch),
            case code:ensure_loaded(json) of
                {module, json} ->
                    Decoded = json:decode(iolist_to_binary(json:encode(Topo))),
                    ?assertEqual(Freq, maps:get(<<"cntfrq_hz">>, maps:get(<<"isa">>, Decoded)));
                _ ->
                    ok
            end
        end,
        [
            {24000000, <<"cntfrq=24MHz">>},
            {54000000, <<"cntfrq=54MHz">>},
            {1000000000, <<"cntfrq=1000MHz">>},
            {19200000, <<"cntfrq=19.20MHz">>}
        ]
    ),

    %% 3. Omitted on zero/invalid values and on non-ARM64 architectures
    TopoZero = silico_cpu:normalize_raw(MakeArmRaw(0), nif),
    ?assertNot(maps:is_key(cntfrq_hz, maps:get(isa, TopoZero))),
    TopoOmit = silico_cpu:normalize_raw(MakeArmRaw(undefined), pure_erlang),
    ?assertNot(maps:is_key(cntfrq_hz, maps:get(isa, TopoOmit))),
    TopoX86 = silico_cpu:normalize_raw(#{
        os => linux, arch => x86_64, endian => little, ptr_bits => 64,
        cntfrq_hz => 24000000,
        beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
    }, nif),
    ?assertNot(maps:is_key(cntfrq_hz, maps:get(isa, TopoX86))),

    %% 4. Device-tree big-endian clock-frequency parser (pure_erlang Linux fallback)
    ?assertEqual({ok, 24000000}, silico_cpu_linux_pure:parse_dt_be_uint(<<24000000:32/unsigned-big>>)),
    ?assertEqual({ok, 54000000}, silico_cpu_linux_pure:parse_dt_be_uint(<<54000000:32/unsigned-big>>)),
    ?assertEqual({ok, 1000000000}, silico_cpu_linux_pure:parse_dt_be_uint(<<1000000000:64/unsigned-big>>)),
    ?assertEqual(error, silico_cpu_linux_pure:parse_dt_be_uint(<<0:32/unsigned-big>>)),
    ?assertEqual(error, silico_cpu_linux_pure:parse_dt_be_uint(<<1, 2, 3>>)),

    %% 5. Darwin pure_erlang sysctl omits cntfrq_hz (hw.tbfrequency can diverge from CNTFRQ_EL0)
    SampleTb = <<"hw.pagesize: 16384\nhw.logicalcpu: 4\nhw.physicalcpu: 4\nhw.tbfrequency: 24000000\n">>,
    {ok, RawMacArm} = silico_cpu_darwin_pure:parse_sysctl_output(
        SampleTb, #{arch => aarch64, endian => little, ptr_bits => 64}
    ),
    ?assertNot(maps:is_key(cntfrq_hz, RawMacArm)),

    %% 6. Gleam FFI Isa record includes cntfrq_hz as 6th field (7-tuple)
    {ok, BeamGleam} = silico_cpu_gleam_ffi:topology(beam),
    GleamIsaBeam = element(5, BeamGleam),
    ?assertEqual(isa, element(1, GleamIsaBeam)),
    ?assertEqual(7, tuple_size(GleamIsaBeam)),
    ?assertEqual({error, nil}, element(7, GleamIsaBeam)).

android_soc_and_host_brand_normalization_test() ->
    %% 1. Google Tensor GS101..GS501 normalization (case-insensitive & optional manufacturer)
    lists:foreach(
        fun({Mfr, Model, ExpectedBrand}) ->
            ?assertEqual(
                {ExpectedBrand, <<"Google">>},
                silico_cpu_normalize:decode_android_soc(Mfr, Model)
            )
        end,
        [
            {<<"Google">>, <<"GS101">>, <<"Google Tensor">>},
            {<<"Google">>, <<"GS201">>, <<"Google Tensor G2">>},
            {<<"Google">>, <<"GS301">>, <<"Google Tensor G3">>},
            {<<"google">>, <<"gs401">>, <<"Google Tensor G4">>},
            {undefined, <<"GS501">>, <<"Google Tensor G5">>}
        ]
    ),

    %% Non-Google manufacturer with GS201 is treated generically, not as Google Tensor
    ?assertEqual(
        {<<"Acme GS201">>, <<"Acme">>},
        silico_cpu_normalize:decode_android_soc(<<"Acme">>, <<"GS201">>)
    ),

    %% 2. Generic manufacturer + model fallback, prefix dedup, and product model fallback
    ?assertEqual(
        {<<"Qualcomm SM8650">>, <<"Qualcomm">>},
        silico_cpu_normalize:decode_android_soc(<<"Qualcomm">>, <<"SM8650">>, <<"Generic Handset">>)
    ),
    ?assertEqual(
        {<<"MediaTek MT6989">>, <<"MediaTek">>},
        silico_cpu_normalize:decode_android_soc(<<"MediaTek">>, <<"MediaTek MT6989">>, <<"Generic Handset">>)
    ),
    ?assertEqual(
        {<<"MT6989">>, undefined},
        silico_cpu_normalize:decode_android_soc(undefined, <<"MT6989">>, <<"Generic Handset">>)
    ),
    ?assertEqual(
        {<<"Generic Handset">>, <<"Samsung">>},
        silico_cpu_normalize:decode_android_soc(<<"Samsung">>, undefined, <<"Generic Handset">>)
    ),
    ?assertEqual(
        {<<"Generic Handset">>, undefined},
        silico_cpu_normalize:decode_android_soc(undefined, undefined, <<"Generic Handset">>)
    ),
    ?assertEqual(
        {undefined, undefined},
        silico_cpu_normalize:decode_android_soc(<<"  ">>, <<"\n">>, <<>>)
    ),
    %% Invalid UTF-8 is dropped cleanly so output stays JSON-encodable
    ?assertEqual(
        {<<"SM8650">>, undefined},
        silico_cpu_normalize:decode_android_soc(<<16#ff, 16#fe>>, <<"SM8650">>, undefined)
    ),

    %% 3. Full Android ARM64 topology fixture with NIF / pure_erlang parity
    MakeCpu = fun(Id, Cap, MaxF, Rel, Midr) ->
        #{
            id => Id, online => true, schedulable => true,
            package_id => 0, die_id => 0, core_id => Id,
            thread_siblings => [Id], capacity => Cap,
            min_freq_khz => 300000, max_freq_khz => MaxF,
            related_cpus => Rel, midr => Midr, caches => []
        }
    end,
    AndroidRaw = #{
        os => linux, arch => aarch64, endian => little, ptr_bits => 64,
        page_size => 4096,
        cntfrq_hz => 24576000,
        android_product_model => <<"Generic Handset">>,
        android_soc_manufacturer => <<"Google">>,
        android_soc_model => <<"GS201">>,
        linux_hwcap => (1 bsl 1) bor (1 bsl 8) bor (1 bsl 9) bor (1 bsl 20),
        linux_hwcap2 => 0,
        linux_cpus =>
            [MakeCpu(I, 355, 1803000, [0, 1, 2, 3], 16#412fd050) || I <- [0, 1, 2, 3]] ++
            [MakeCpu(I, 754, 2350000, [4, 5], 16#411fd411) || I <- [4, 5]] ++
            [MakeCpu(I, 1024, 2850000, [6, 7], 16#411fd440) || I <- [6, 7]],
        affinity_cpu_ids => lists:seq(0, 7)
    },
    TopoNif = silico_cpu:normalize_raw(AndroidRaw, nif),
    TopoPure = silico_cpu:normalize_raw(AndroidRaw, pure_erlang),
    ?assertEqual(maps:remove(probe, TopoPure), maps:remove(probe, TopoNif)),
    ?assertEqual(<<"Google Tensor G2">>, maps:get(brand, maps:get(host, TopoNif))),
    ?assertEqual(<<"Google">>, maps:get(vendor, maps:get(host, TopoNif))),
    ?assertEqual(24576000, maps:get(cntfrq_hz, maps:get(isa, TopoNif))),
    {ok, Caps} = silico_cpu:capabilities(TopoNif),
    ?assertEqual(<<"Google Tensor G2">>, maps:get(<<"cpu.brand">>, Caps)),
    ?assertEqual(<<"Google">>, maps:get(<<"cpu.vendor">>, Caps)),
    ?assertEqual(24576000, maps:get(<<"cpu.cntfrq_hz">>, Caps)),

    %% Explicit raw brand/vendor still takes precedence over Android props
    TopoExplicit = silico_cpu:normalize_raw(
        AndroidRaw#{brand => <<"Explicit Brand">>, vendor => <<"Explicit Vendor">>},
        nif
    ),
    ?assertEqual(<<"Explicit Brand">>, maps:get(brand, maps:get(host, TopoExplicit))),
    ?assertEqual(<<"Explicit Vendor">>, maps:get(vendor, maps:get(host, TopoExplicit))),

    %% Model-only Android SoC falls back to ARM MIDR vendor
    TopoModelOnly = silico_cpu:normalize_raw(
        maps:without([android_soc_manufacturer], AndroidRaw#{android_soc_model => <<"MT6989">>}),
        pure_erlang
    ),
    ?assertEqual(<<"MT6989">>, maps:get(brand, maps:get(host, TopoModelOnly))),
    ?assertEqual(<<"ARM">>, maps:get(vendor, maps:get(host, TopoModelOnly))).

stdlib_json_encodable_test() ->
    %% Normalized Erlang maps contain only JSON-encodable terms and omit undefined keys
    {ok, Topo} = silico_cpu:topology(),
    {ok, Caps} = silico_cpu:capabilities(Topo),
    case code:ensure_loaded(json) of
        {module, json} ->
            TopoJson = iolist_to_binary(json:encode(Topo)),
            ?assertEqual(nomatch, binary:match(TopoJson, <<"\"undefined\"">>)),
            Decoded = json:decode(TopoJson),
            ?assert(is_map(maps:get(<<"probe">>, Decoded))),
            ?assert(is_map(maps:get(<<"topology">>, Decoded))),
            ?assert(is_list(maps:get(<<"cpu_ids">>, maps:get(<<"affinity">>, Decoded)))),
            CapsJson = iolist_to_binary(json:encode(Caps)),
            ?assert(is_map(json:decode(CapsJson)));
        _ ->
            ok
    end.

prebuilt_nif_fetcher_test() ->
    case filelib:is_regular("scripts/fetch_nif.erl") of
        false ->
            ok;
        true ->
            ok = load_fetch_nif_module("scripts/fetch_nif.erl"),
            %% Target detection across all 6 prebuilt triples
            ?assertEqual({ok, "x86_64-linux-gnu"}, fetch_nif:detect_target({{unix, linux}, gnu}, "x86_64-pc-linux-gnu")),
            ?assertEqual({ok, "aarch64-linux-gnu"}, fetch_nif:detect_target({{unix, linux}, gnu}, "aarch64-unknown-linux-gnu")),
            ?assertEqual({ok, "x86_64-linux-musl"}, fetch_nif:detect_target({{unix, linux}, musl}, "x86_64-alpine-linux-musl")),
            ?assertEqual({ok, "aarch64-linux-musl"}, fetch_nif:detect_target({{unix, linux}, musl}, "aarch64-alpine-linux-musl")),
            ?assertEqual({ok, "aarch64-apple-darwin"}, fetch_nif:detect_target({{unix, darwin}, none}, "aarch64-apple-darwin24.0.0")),
            ?assertEqual({ok, "x86_64-apple-darwin"}, fetch_nif:detect_target({{unix, darwin}, none}, "x86_64-apple-darwin23.0.0")),
            ?assertMatch({error, _}, fetch_nif:detect_target({{win32, nt}, none}, "x86_64-pc-win32")),

            %% NIF ABI forward compatibility (2.16 artifact loads on 2.16+)
            ?assertEqual(true, fetch_nif:nif_abi_compatible("2.16")),
            ?assertEqual(true, fetch_nif:nif_abi_compatible("2.17")),
            ?assertEqual(false, fetch_nif:nif_abi_compatible("2.15")),
            ?assertEqual(false, fetch_nif:nif_abi_compatible("3.0")),

            %% Checksum parser (standard sha256sum format, comments, '*' binary marker, uppercase)
            ShaA = string:copies("a", 64),
            ShaB = string:copies("b", 64),
            Checksums = fetch_nif:parse_checksums(iolist_to_binary([
                "# comment\n\n",
                string:uppercase(ShaA), "  silico_cpu-nif-2.16-x86_64-linux-gnu.tar.gz\n",
                ShaB, " *silico_cpu-nif-2.16-aarch64-apple-darwin.tar.gz\n",
                "short_bad_hash  ignored.tar.gz\n"
            ])),
            ?assertEqual(ShaA, maps:get("silico_cpu-nif-2.16-x86_64-linux-gnu.tar.gz", Checksums)),
            ?assertEqual(ShaB, maps:get("silico_cpu-nif-2.16-aarch64-apple-darwin.tar.gz", Checksums)),
            ?assertNot(maps:is_key("ignored.tar.gz", Checksums)),

            %% Proxy URI and NO_PROXY matching
            ?assertEqual(none, fetch_nif:parse_proxy_uri("")),
            ?assertEqual(
                {ok, #{host => "proxy.corp", port => 8080, userinfo => ""}},
                fetch_nif:parse_proxy_uri("http://proxy.corp:8080")
            ),
            ?assertEqual(
                {ok, #{host => "proxy.corp", port => 8443, userinfo => "alice:secret"}},
                fetch_nif:parse_proxy_uri("https://alice:secret@proxy.corp:8443")
            ),
            ?assertEqual(true, fetch_nif:host_bypassed("objects.githubusercontent.com", ".githubusercontent.com")),
            ?assertEqual(true, fetch_nif:host_bypassed("github.com", "localhost,github.com:443")),
            ?assertEqual(true, fetch_nif:host_bypassed("anything.example", "*")),
            ?assertEqual(false, fetch_nif:host_bypassed("github.com", "gitlab.com,internal.local")),

            %% Cross-compilation guard (including Nerves environment variables)
            ?assertEqual(false, fetch_nif:is_cross_compiling(#{})),
            ?assertEqual(false, fetch_nif:is_cross_compiling(#{mix_target => "host"})),
            ?assertEqual(true, fetch_nif:is_cross_compiling(#{crosscompile => "aarch64-linux-gnu-"})),
            ?assertEqual(true, fetch_nif:is_cross_compiling(#{nerves_sdk_sysroot => "/opt/nerves/sysroot"})),
            ?assertEqual(true, fetch_nif:is_cross_compiling(#{nerves_system => "/opt/nerves/system"})),
            ?assertEqual(true, fetch_nif:is_cross_compiling(#{rebar_target_arch => "aarch64-nerves-linux-gnu"})),
            ?assertEqual(true, fetch_nif:is_cross_compiling(#{mix_target => "rpi5"})),
            ?assertEqual(true, fetch_nif:is_cross_compiling(#{rebar_target => "wasm32"})),

            %% Safe in-memory tar.gz extraction (accepts silico_cpu_nif.so, rejects traversal)
            FakeSo = <<"ELF_OR_MACHO_TEST_PAYLOAD">>,
            ValidTarGz = make_tar_gz([{"silico_cpu_nif.so", FakeSo}]),
            ?assertEqual({ok, FakeSo}, fetch_nif:extract_so_from_tar_gz(ValidTarGz)),
            DotTarGz = make_tar_gz([{"./silico_cpu_nif.so", FakeSo}]),
            ?assertEqual({ok, FakeSo}, fetch_nif:extract_so_from_tar_gz(DotTarGz)),
            EvilTarGz = make_tar_gz([{"../silico_cpu_nif.so", FakeSo}]),
            ?assertMatch({error, _}, fetch_nif:extract_so_from_tar_gz(EvilTarGz)),

            %% Live local HTTP + 302 redirect + SHA-256 verification + offline cache + tamper rejection
            run_live_fetch_e2e(ValidTarGz, FakeSo)
    end.

load_fetch_nif_module(Path) ->
    {ok, Bin} = file:read_file(Path),
    %% Strip shebang and %%! escript header lines before compiling in-memory
    Lines = binary:split(Bin, <<"\n">>, [global]),
    Src = iolist_to_binary(lists:join(<<"\n">>, [
        case L of
            <<"#!", _/binary>> -> <<"%% shebang">>;
            <<"%%!", _/binary>> -> <<"%% escript_flags">>;
            _ -> L
        end
        || L <- Lines
    ])),
    TmpSrc = filename:join(tmp_base_dir(), "fetch_nif_" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".erl"),
    ok = file:write_file(TmpSrc, Src),
    try
        {ok, fetch_nif, Beam} = compile:file(TmpSrc, [binary, return_errors]),
        {module, fetch_nif} = code:load_binary(fetch_nif, TmpSrc, Beam),
        ok
    after
        _ = file:delete(TmpSrc)
    end.

make_tar_gz(Entries) ->
    TmpTar = filename:join(tmp_base_dir(), "silico_test_" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".tar.gz"),
    try
        ok = erl_tar:create(TmpTar, Entries, [compressed]),
        {ok, Bin} = file:read_file(TmpTar),
        Bin
    after
        _ = file:delete(TmpTar)
    end.

run_live_fetch_e2e(TarGzBin, ExpectedSo) ->
    SysArch = erlang:system_info(system_architecture),
    Libc =
        case os:type() of
            {unix, linux} ->
                case prim_file:read_file("/proc/self/maps") of
                    {ok, M} ->
                        case binary:match(M, [<<"ld-musl">>, <<"libc.musl">>]) of
                            nomatch -> gnu;
                            _ -> musl
                        end;
                    _ -> gnu
                end;
            _ -> none
        end,
    case fetch_nif:detect_target({os:type(), Libc}, SysArch) of
        {ok, Target} ->
            Filename = "silico_cpu-nif-2.16-" ++ Target ++ ".tar.gz",
            GoodSha = fetch_nif:sha256_hex(TarGzBin),
            BadSha = string:copies("0", 64),
            WorkDir = filename:join(tmp_base_dir(), "silico_fetch_e2e_" ++ integer_to_list(erlang:unique_integer([positive]))),
            Priv1 = filename:join(WorkDir, "priv1"),
            Priv2 = filename:join(WorkDir, "priv2"),
            Priv3 = filename:join(WorkDir, "priv3"),
            CacheDir = filename:join(WorkDir, "cache"),
            ok = filelib:ensure_dir(filename:join(WorkDir, "src/dummy")),
            {ok, AppSrc} = file:read_file("src/silico_cpu.app.src"),
            ok = file:write_file(filename:join([WorkDir, "src", "silico_cpu.app.src"]), AppSrc),
            ok = file:write_file(filename:join(WorkDir, "checksums.sha256"), iolist_to_binary([GoodSha, "  ", Filename, "\n"])),
            {ListenSock, Port, ServerPid} = start_test_http_server(Filename, TarGzBin),
            OldBase = os:getenv("SILICO_CPU_PREBUILT_BASE_URL"),
            OldCache = os:getenv("SILICO_CPU_PREBUILT_CACHE_DIR"),
            OldBuild = os:getenv("SILICO_CPU_BUILD_FROM_SOURCE"),
            try
                os:putenv("SILICO_CPU_PREBUILT_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(Port)),
                os:putenv("SILICO_CPU_PREBUILT_CACHE_DIR", CacheDir),
                os:unsetenv("SILICO_CPU_BUILD_FROM_SOURCE"),

                %% 1) Live download via 302 redirect -> 200 -> SHA-256 verified -> installed
                ?assertEqual(ok, fetch_nif:fetch_into(WorkDir, Priv1)),
                ?assertEqual({ok, ExpectedSo}, file:read_file(filename:join(Priv1, "silico_cpu_nif.so"))),

                %% 2) Stop HTTP server -> offline cache hit succeeds
                stop_test_http_server(ListenSock, ServerPid),
                ?assertEqual(ok, fetch_nif:fetch_into(WorkDir, Priv2)),
                ?assertEqual({ok, ExpectedSo}, file:read_file(filename:join(Priv2, "silico_cpu_nif.so"))),

                %% 3) Wrong SHA-256 -> strict fail-closed rejection (no file written)
                {ListenSock2, Port2, ServerPid2} = start_test_http_server(Filename, TarGzBin),
                try
                    os:putenv("SILICO_CPU_PREBUILT_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(Port2)),
                    ok = file:write_file(filename:join(WorkDir, "checksums.sha256"), iolist_to_binary([BadSha, "  ", Filename, "\n"])),
                    ?assertMatch({error, "SHA-256 mismatch" ++ _}, fetch_nif:fetch_into(WorkDir, Priv3)),
                    ?assertEqual(false, filelib:is_regular(filename:join(Priv3, "silico_cpu_nif.so")))
                after
                    stop_test_http_server(ListenSock2, ServerPid2)
                end
            after
                restore_env("SILICO_CPU_PREBUILT_BASE_URL", OldBase),
                restore_env("SILICO_CPU_PREBUILT_CACHE_DIR", OldCache),
                restore_env("SILICO_CPU_BUILD_FROM_SOURCE", OldBuild),
                try stop_test_http_server(ListenSock, ServerPid) catch _:_ -> ok end,
                _ = file:del_dir_r(WorkDir)
            end;
        {error, _} ->
            ok
    end.

start_test_http_server(Filename, Body) ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {packet, line}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() -> accept_loop(LSock, Port, Filename, Body) end),
    {LSock, Port, Pid}.

stop_test_http_server(LSock, Pid) ->
    try gen_tcp:close(LSock) catch _:_ -> ok end,
    try exit(Pid, kill) catch _:_ -> ok end,
    ok.

accept_loop(LSock, Port, Filename, Body) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            spawn(fun() -> serve_http(Sock, Port, Filename, Body) end),
            accept_loop(LSock, Port, Filename, Body);
        _ ->
            ok
    end.

serve_http(Sock, Port, Filename, Body) ->
    try
        case gen_tcp:recv(Sock, 0, 2000) of
            {ok, ReqLine} ->
                drain_headers(Sock),
                Target1 = list_to_binary("GET /" ++ Filename ++ " "),
                Target2 = list_to_binary("GET /cdn/" ++ Filename ++ " "),
                Resp =
                    case {binary:match(ReqLine, Target1), binary:match(ReqLine, Target2)} of
                        {{0, _}, _} ->
                            Loc = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/cdn/" ++ Filename,
                            ["HTTP/1.1 302 Found\r\nLocation: ", Loc, "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"];
                        {_, {0, _}} ->
                            ["HTTP/1.1 200 OK\r\nContent-Length: ", integer_to_list(byte_size(Body)),
                             "\r\nConnection: close\r\n\r\n", Body];
                        _ ->
                            "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    end,
                _ = gen_tcp:send(Sock, Resp);
            _ ->
                ok
        end
    after
        _ = gen_tcp:close(Sock)
    end.

drain_headers(Sock) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, <<"\r\n">>} -> ok;
        {ok, <<"\n">>} -> ok;
        {ok, _} -> drain_headers(Sock);
        _ -> ok
    end.

format_topology_l2_cache_size_formatting_test() ->
    lists:foreach(
        fun({L2Bytes, Expected}) ->
            Raw = #{
                os => linux,
                arch => x86_64,
                endian => little,
                ptr_bits => 64,
                l2_bytes => L2Bytes,
                beam_cpus => [#{id => 0, online => true, schedulable => true, package_id => 0, core_id => 0}]
            },
            Topo = silico_cpu:normalize_raw(Raw, nif),
            {ok, Summary} = silico_cpu:format_topology(Topo),
            ?assert(binary:match(Summary, Expected) =/= nomatch)
        end,
        [
            {1048576, <<"L2=1MiB">>},
            {1310720, <<"L2=1.25MiB">>},
            {1572864, <<"L2=1.50MiB">>},
            {2097152, <<"L2=2MiB">>},
            {524288, <<"L2=512KiB">>},
            {1500, <<"L2=1500B">>}
        ]
    ).

tmp_base_dir() ->
    case os:getenv("TMPDIR") of
        false -> "/tmp";
        "" -> "/tmp";
        D -> D
    end.

restore_env(Key, false) -> os:unsetenv(Key);
restore_env(Key, Val) -> os:putenv(Key, Val).

assert_erts_accepts_sct(SctBin) ->
    case os:find_executable("erl") of
        false ->
            ok;
        ErlPath ->
            Port = erlang:open_port(
                {spawn_executable, ErlPath},
                [
                    {args, ["+sct", binary_to_list(SctBin), "-noshell", "-eval", "halt(0)."]},
                    binary,
                    exit_status,
                    hide,
                    stderr_to_stdout
                ]
            ),
            Status = collect_exit(Port),
            ?assertEqual(0, Status)
    end.

collect_exit(Port) ->
    receive
        {Port, {data, _}} -> collect_exit(Port);
        {Port, {exit_status, Status}} -> Status
    after 5000 ->
        try erlang:port_close(Port) catch _:_ -> ok end,
        timeout
    end.
