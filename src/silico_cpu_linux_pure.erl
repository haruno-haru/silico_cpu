-module(silico_cpu_linux_pure).

-export([
    probe_raw/0,
    parse_cpulist/1,
    parse_auxv/3,
    apply_auxv/3,
    parse_cgroup_v1_cpu_path/1,
    parse_dt_be_uint/1,
    read_file_prefix/2
]).

-define(ANDROID_GETPROP_PATH, "/system/bin/getprop").
-define(ANDROID_GETPROP_TIMEOUT_MS, 1000).

-spec probe_raw() -> {ok, map()} | {error, term()}.
probe_raw() ->
    case os:type() of
        {unix, linux} ->
            case scan_cpu_ids() of
                {ok, CpuIds} when CpuIds =/= [] ->
                    {ok, do_probe(CpuIds)};
                _ ->
                    {error, sysfs_unavailable}
            end;
        _ ->
            {error, unsupported_os}
    end.

do_probe(CpuIds) ->
    {ok, BeamBase} = silico_cpu_beam:probe_raw(),
    OnlineIds = read_cpulist_file("/sys/devices/system/cpu/online"),
    OnlineSet = sets:from_list(OnlineIds),
    RawAffinity =
        case read_proc_self_affinity() of
            [] -> CpuIds;
            List -> List
        end,
    AffinitySet0 = sets:from_list(RawAffinity),
    Cpus = [read_cpu_entry(Id, OnlineSet, AffinitySet0) || Id <- CpuIds],
    AffinityIds = [maps:get(id, C) || C <- Cpus, maps:get(online, C, true) andalso maps:get(schedulable, C, false)],
    Arch = maps:get(arch, BeamBase, unknown),
    Endian = maps:get(endian, BeamBase, little),
    PtrBits = maps:get(ptr_bits, BeamBase, 64),
    Auxv = read_proc_self_auxv(PtrBits, Endian),
    Base0 = #{
        os => linux,
        arch => Arch,
        endian => Endian,
        ptr_bits => PtrBits,
        affinity_cpu_ids => AffinityIds,
        linux_cpus => Cpus,
        numa_nodes => probe_numa(),
        proc_cpuinfo => read_bin_file("/proc/cpuinfo", <<>>)
    },
    Base0a = apply_auxv(Base0, Arch, Auxv),
    Base0b = probe_arm64_vector_lengths(Base0a, Arch),
    Base0c = probe_arm64_cntfrq(Base0b, Arch),
    Base0d = maybe_put_dt_string(Base0c, dt_model, "/proc/device-tree/model"),
    Base0e = probe_android_props(Base0d),
    Base1 = maybe_put_cpulist(Base0e, intel_core_cpu_ids, "/sys/devices/cpu_core/cpus"),
    Base2 = maybe_put_cpulist(Base1, intel_atom_cpu_ids, "/sys/devices/cpu_atom/cpus"),
    Base3 = maybe_put_cpulist(Base2, intel_lowpower_cpu_ids, "/sys/devices/cpu_lowpower/cpus"),
    probe_cgroup(Base3).

scan_cpu_ids() ->
    case prim_file:list_dir("/sys/devices/system/cpu") of
        {ok, Names} ->
            Ids = lists:sort([
                Id
                || Name <- Names,
                   {ok, Id} <- [parse_cpu_dir(Name)]
            ]),
            {ok, Ids};
        Err ->
            Err
    end.

parse_cpu_dir("cpu" ++ Rest) when Rest =/= [] ->
    case lists:all(fun(C) -> C >= $0 andalso C =< $9 end, Rest) of
        true -> {ok, list_to_integer(Rest)};
        false -> error
    end;
parse_cpu_dir(_) ->
    error.

read_cpu_entry(Id, OnlineSet, AffinitySet) ->
    Prefix = "/sys/devices/system/cpu/cpu" ++ integer_to_list(Id),
    Online =
        case read_int_file(Prefix ++ "/online") of
            {ok, V} -> V =/= 0;
            error ->
                case sets:size(OnlineSet) of
                    0 -> true;
                    _ -> sets:is_element(Id, OnlineSet)
                end
        end,
    Base = #{
        id => Id,
        online => Online,
        schedulable => Online andalso sets:is_element(Id, AffinitySet),
        caches => read_cpu_caches(Prefix)
    },
    M1 = maybe_put_topo_id(Base, package_id, Prefix ++ "/topology/physical_package_id"),
    M2 = maybe_put_topo_id(M1, die_id, Prefix ++ "/topology/die_id"),
    M3 = maybe_put_topo_id(M2, cluster_id, Prefix ++ "/topology/cluster_id"),
    M4 = maybe_put_topo_id(M3, core_id, Prefix ++ "/topology/core_id"),
    M5 =
        case read_cpulist_file(Prefix ++ "/topology/core_cpus_list") of
            [] -> maybe_put_cpulist(M4, thread_siblings, Prefix ++ "/topology/thread_siblings_list");
            Sibs -> M4#{thread_siblings => Sibs}
        end,
    M6 = maybe_put_pos_int(M5, capacity, Prefix ++ "/cpu_capacity"),
    M7 = maybe_put_pos_int(M6, min_freq_khz, Prefix ++ "/cpufreq/cpuinfo_min_freq"),
    M8 = maybe_put_pos_int(M7, max_freq_khz, Prefix ++ "/cpufreq/cpuinfo_max_freq"),
    M9 = maybe_put_space_cpulist(M8, related_cpus, Prefix ++ "/cpufreq/related_cpus"),
    M10 = maybe_put_pos_int(M9, cppc_highest_perf, Prefix ++ "/cpufreq/amd_pstate_highest_perf"),
    maybe_put_hex_int(M10, midr, Prefix ++ "/regs/identification/midr_el1").

read_cpu_caches(Prefix) ->
    lists:filtermap(
        fun(Idx) ->
            CDir = Prefix ++ "/cache/index" ++ integer_to_list(Idx),
            case read_pos_int_file(CDir ++ "/level") of
                {ok, Level} ->
                    Info0 = #{level => Level},
                    Info1 = maybe_put_trimmed_bin(Info0, type, CDir ++ "/type"),
                    Info2 = maybe_put_trimmed_bin(Info1, size_str, CDir ++ "/size"),
                    Info3 = maybe_put_pos_int(Info2, line_size_bytes, CDir ++ "/coherency_line_size"),
                    Info4 = maybe_put_cpulist(Info3, shared_cpu_ids, CDir ++ "/shared_cpu_list"),
                    {true, Info4};
                error ->
                    false
            end
        end,
        lists:seq(0, 7)
    ).

probe_numa() ->
    case prim_file:list_dir("/sys/devices/system/node") of
        {ok, Names} ->
            NodeIds = lists:sort([
                NId
                || Name <- Names,
                   {ok, NId} <- [parse_node_dir(Name)]
            ]),
            [read_numa_node(NId) || NId <- NodeIds];
        _ ->
            []
    end.

parse_node_dir("node" ++ Rest) when Rest =/= [] ->
    case lists:all(fun(C) -> C >= $0 andalso C =< $9 end, Rest) of
        true -> {ok, list_to_integer(Rest)};
        false -> error
    end;
parse_node_dir(_) ->
    error.

read_numa_node(NId) ->
    BaseDir = "/sys/devices/system/node/node" ++ integer_to_list(NId),
    M0 = #{
        id => NId,
        cpu_ids => read_cpulist_file(BaseDir ++ "/cpulist")
    },
    case read_trimmed_str(BaseDir ++ "/distance") of
        {ok, Str} ->
            Dists = [
                list_to_integer(T)
                || T <- string:tokens(Str, " \t"),
                   lists:all(fun(C) -> C >= $0 andalso C =< $9 end, T)
            ],
            M0#{distances => Dists};
        error ->
            M0
    end.

read_proc_self_affinity() ->
    case prim_file:read_file("/proc/self/status") of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            find_cpus_allowed(Lines);
        _ ->
            []
    end.

find_cpus_allowed([]) ->
    [];
find_cpus_allowed([<<"Cpus_allowed_list:", Rest/binary>> | _]) ->
    parse_cpulist(string:trim(binary_to_list(Rest)));
find_cpus_allowed([_ | Rest]) ->
    find_cpus_allowed(Rest).

probe_cgroup(Map0) ->
    CgBin = read_bin_file("/proc/self/cgroup", <<>>),
    Lines = binary:split(CgBin, <<"\n">>, [global, trim_all]),
    CgV2Rel = find_cgroup_v2_path(Lines),
    CgV1Rel = parse_cgroup_v1_cpu_path(CgBin),

    V2Quota =
        case CgV2Rel of
            Rel when is_list(Rel) -> walk_cgroup_v2_quota(Rel);
            undefined -> undefined
        end,
    Quota =
        case V2Quota of
            undefined ->
                V1Start = case CgV1Rel of undefined -> ""; R -> R end,
                walk_cgroup_v1_quota(V1Start);
            Q ->
                Q
        end,
    Map1 =
        case Quota of
            undefined -> Map0;
            QM -> Map0#{cgroup_cpu_quota => QM}
        end,
    case CgV2Rel of
        Rel2 when is_list(Rel2) ->
            case walk_cgroup_v2_cpuset(Rel2) of
                [] -> Map1;
                Cpuset -> Map1#{cgroup_cpuset => Cpuset}
            end;
        _ ->
            Map1
    end.

find_cgroup_v2_path([]) ->
    undefined;
find_cgroup_v2_path([<<"0::", Rest/binary>> | _]) ->
    string:trim(binary_to_list(Rest));
find_cgroup_v2_path([_ | Rest]) ->
    find_cgroup_v2_path(Rest).

-spec parse_cgroup_v1_cpu_path(binary()) -> string() | undefined.
parse_cgroup_v1_cpu_path(Bin) when is_binary(Bin) ->
    Lines = binary:split(Bin, <<"\n">>, [global, trim_all]),
    find_cgroup_v1_cpu(Lines).

find_cgroup_v1_cpu([]) ->
    undefined;
find_cgroup_v1_cpu([Line | Rest]) ->
    case binary:split(Line, <<":">>, [global]) of
        [_Id, Ctrls, PathBin | _] ->
            CtrlList = binary:split(Ctrls, <<",">>, [global]),
            case lists:member(<<"cpu">>, CtrlList) of
                true -> string:trim(binary_to_list(PathBin));
                false -> find_cgroup_v1_cpu(Rest)
            end;
        _ ->
            find_cgroup_v1_cpu(Rest)
    end.

cgroup_ancestors(Rel) ->
    Clean = string:trim(Rel, trailing, "/"),
    cgroup_ancestors(Clean, []).

cgroup_ancestors("", Acc) ->
    lists:reverse(["" | Acc]);
cgroup_ancestors("/", Acc) ->
    lists:reverse(["" | Acc]);
cgroup_ancestors(Path, Acc) ->
    Parent =
        case string:split(Path, "/", trailing) of
            [P, _Leaf] -> P;
            _ -> ""
        end,
    cgroup_ancestors(Parent, [Path | Acc]).

walk_cgroup_v2_quota(Rel) ->
    lists:foldl(
        fun(Dir, Best) ->
            Full = "/sys/fs/cgroup" ++ Dir ++ "/cpu.max",
            case read_trimmed_str(Full) of
                {ok, S} ->
                    case string:tokens(S, " \t") of
                        ["max" | _] ->
                            Best;
                        [QStr, PStr | _] ->
                            case {safe_int(QStr), safe_int(PStr)} of
                                {{ok, Q}, {ok, P}} when Q > 0, P > 0 ->
                                    pick_tighter_quota(Best, #{quota_us => Q, period_us => P});
                                _ ->
                                    Best
                            end;
                        _ ->
                            Best
                    end;
                error ->
                    Best
            end
        end,
        undefined,
        cgroup_ancestors(Rel)
    ).

walk_cgroup_v1_quota(Rel) ->
    lists:foldl(
        fun(Dir, Best) ->
            Base = "/sys/fs/cgroup/cpu" ++ Dir,
            case {read_int_file(Base ++ "/cpu.cfs_quota_us"),
                  read_int_file(Base ++ "/cpu.cfs_period_us")} of
                {{ok, Q}, {ok, P}} when Q > 0, P > 0 ->
                    pick_tighter_quota(Best, #{quota_us => Q, period_us => P});
                _ ->
                    Best
            end
        end,
        undefined,
        cgroup_ancestors(Rel)
    ).

pick_tighter_quota(undefined, Cand) ->
    Cand;
pick_tighter_quota(#{quota_us := Q1, period_us := P1} = Best, #{quota_us := Q2, period_us := P2} = Cand) ->
    case (Q2 / P2) < (Q1 / P1) of
        true -> Cand;
        false -> Best
    end.

walk_cgroup_v2_cpuset(Rel) ->
    find_first_cpuset(cgroup_ancestors(Rel)).

find_first_cpuset([]) ->
    [];
find_first_cpuset([Dir | Rest]) ->
    case read_cpulist_file("/sys/fs/cgroup" ++ Dir ++ "/cpuset.cpus.effective") of
        [] -> find_first_cpuset(Rest);
        List -> List
    end.

probe_arm64_vector_lengths(Base0, aarch64) ->
    Hw1 = maps:get(linux_hwcap, Base0, 0),
    Hw2 = maps:get(linux_hwcap2, Base0, 0),
    Base1 =
        case (Hw1 band (1 bsl 22)) =/= 0 of
            true ->
                case read_pos_int_file("/proc/sys/abi/sve_default_vector_length") of
                    {ok, Bytes} when Bytes >= 16 -> Base0#{vlen_bits => Bytes * 8};
                    _ -> Base0
                end;
            false ->
                Base0
        end,
    case (Hw2 band (1 bsl 23)) =/= 0 of
        true ->
            case read_pos_int_file("/proc/sys/abi/sme_default_vector_length") of
                {ok, SBytes} when SBytes >= 16 -> Base1#{sme_svl_bits => SBytes * 8};
                _ -> Base1
            end;
        false ->
            Base1
    end;
probe_arm64_vector_lengths(Base0, _) ->
    Base0.

probe_arm64_cntfrq(Base0, aarch64) ->
    case read_file_prefix("/proc/device-tree/timer/clock-frequency", 9) of
        {ok, Bin} ->
            case parse_dt_be_uint(Bin) of
                {ok, Freq} -> Base0#{cntfrq_hz => Freq};
                error -> Base0
            end;
        _ ->
            Base0
    end;
probe_arm64_cntfrq(Base0, _) ->
    Base0.

-spec parse_dt_be_uint(binary()) -> {ok, pos_integer()} | error.
parse_dt_be_uint(<<Val:32/unsigned-big>>) when Val > 0 ->
    {ok, Val};
parse_dt_be_uint(<<Val:64/unsigned-big>>) when Val > 0 ->
    {ok, Val};
parse_dt_be_uint(_) ->
    error.

probe_android_props(Map0) ->
    case filelib:is_file(?ANDROID_GETPROP_PATH) of
        false ->
            Map0;
        true ->
            M1 = maybe_put_android_prop(Map0, android_product_model, "ro.product.model"),
            M2 = maybe_put_android_prop(M1, android_soc_manufacturer, "ro.soc.manufacturer"),
            maybe_put_android_prop(M2, android_soc_model, "ro.soc.model")
    end.

maybe_put_android_prop(Map, Key, PropName) ->
    case run_android_getprop(PropName) of
        {ok, Bin} ->
            FirstLine =
                case binary:split(Bin, [<<"\r\n">>, <<"\n">>, <<"\r">>]) of
                    [H | _] -> H;
                    _ -> Bin
                end,
            case silico_cpu_normalize:clean_dt_string(FirstLine) of
                undefined -> Map;
                Clean -> Map#{Key => Clean}
            end;
        error ->
            Map
    end.

run_android_getprop(PropName) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, MonRef} = spawn_monitor(fun() ->
        Parent ! {Ref, exec_android_getprop(PropName)}
    end),
    receive
        {Ref, Result} ->
            demonitor(MonRef, [flush]),
            Result;
        {'DOWN', MonRef, process, Pid, _Reason} ->
            error
    after ?ANDROID_GETPROP_TIMEOUT_MS + 250 ->
        exit(Pid, kill),
        receive
            {'DOWN', MonRef, process, Pid, _} -> ok
        end,
        receive
            {Ref, _} -> ok
        after 0 ->
            ok
        end,
        error
    end.

exec_android_getprop(PropName) ->
    try
        Port = erlang:open_port(
            {spawn_executable, ?ANDROID_GETPROP_PATH},
            [{args, [PropName]}, binary, exit_status, hide, use_stdio]
        ),
        collect_getprop_port(Port, [], 0)
    catch
        _:_ ->
            error
    end.

collect_getprop_port(Port, Acc, Bytes) ->
    receive
        {Port, {data, Chunk}} ->
            case Bytes < 512 of
                true -> collect_getprop_port(Port, [Chunk | Acc], Bytes + byte_size(Chunk));
                false -> collect_getprop_port(Port, Acc, Bytes)
            end;
        {Port, {exit_status, 0}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, _Status}} ->
            error
    after ?ANDROID_GETPROP_TIMEOUT_MS ->
        try erlang:port_close(Port) catch _:_ -> ok end,
        error
    end.

-spec parse_cpulist(string() | binary()) -> [non_neg_integer()].
parse_cpulist(Bin) when is_binary(Bin) ->
    parse_cpulist(binary_to_list(Bin));
parse_cpulist(Str) when is_list(Str) ->
    Tokens = string:tokens(string:trim(Str), ", \t\r\n"),
    Ids = lists:flatmap(fun parse_range/1, Tokens),
    lists:usort(Ids).

parse_range(Tok) ->
    case string:split(Tok, "-") of
        [A, B] ->
            case {safe_int(A), safe_int(B)} of
                {{ok, IA}, {ok, IB}} when IA >= 0, IB >= IA, IB =< 65535 ->
                    lists:seq(IA, IB);
                _ ->
                    []
            end;
        [A] ->
            case safe_int(A) of
                {ok, IA} when IA >= 0, IA =< 65535 -> [IA];
                _ -> []
            end;
        _ ->
            []
    end.

read_cpulist_file(Path) ->
    case read_trimmed_str(Path) of
        {ok, Str} -> parse_cpulist(Str);
        error -> []
    end.

maybe_put_cpulist(Map, Key, Path) ->
    case read_cpulist_file(Path) of
        [] -> Map;
        List -> Map#{Key => List}
    end.

maybe_put_space_cpulist(Map, Key, Path) ->
    case read_trimmed_str(Path) of
        {ok, Str} ->
            Norm = [case C of $\s -> $,; _ -> C end || C <- Str],
            case parse_cpulist(Norm) of
                [] -> Map;
                List -> Map#{Key => List}
            end;
        error ->
            Map
    end.

maybe_put_topo_id(Map, Key, Path) ->
    case read_int_file(Path) of
        {ok, V} when V >= 0, V =/= 16#ffff, V =/= 16#ffffffff -> Map#{Key => V};
        _ -> Map
    end.

maybe_put_pos_int(Map, Key, Path) ->
    case read_pos_int_file(Path) of
        {ok, V} -> Map#{Key => V};
        error -> Map
    end.

maybe_put_hex_int(Map, Key, Path) ->
    case read_trimmed_str(Path) of
        {ok, "0x" ++ Hex} ->
            maybe_put_hex_digits(Map, Key, Hex);
        {ok, "0X" ++ Hex} ->
            maybe_put_hex_digits(Map, Key, Hex);
        _ ->
            Map
    end.

maybe_put_hex_digits(Map, _Key, []) ->
    Map;
maybe_put_hex_digits(Map, Key, Hex) ->
    case lists:all(fun is_hex_digit/1, Hex) of
        true ->
            try list_to_integer(Hex, 16) of
                V when V > 0 -> Map#{Key => V};
                _ -> Map
            catch
                _:_ -> Map
            end;
        false ->
            Map
    end.

is_hex_digit(C) ->
    (C >= $0 andalso C =< $9) orelse
    (C >= $a andalso C =< $f) orelse
    (C >= $A andalso C =< $F).

maybe_put_trimmed_bin(Map, Key, Path) ->
    case read_trimmed_str(Path) of
        {ok, S} when S =/= "" -> Map#{Key => list_to_binary(S)};
        _ -> Map
    end.

maybe_put_dt_string(Map, Key, Path) ->
    case read_file_prefix(Path, 255) of
        {ok, Bin} when byte_size(Bin) > 0 ->
            case silico_cpu_normalize:clean_dt_string(Bin) of
                undefined -> Map;
                Clean -> Map#{Key => Clean}
            end;
        _ ->
            Map
    end.

-spec read_file_prefix(file:filename_all(), pos_integer()) -> {ok, binary()} | {error, term()}.
read_file_prefix(Path, MaxBytes) when is_integer(MaxBytes), MaxBytes > 0 ->
    case prim_file:open(Path, [read, raw, binary]) of
        {ok, Fd} ->
            try
                read_file_prefix_loop(Fd, MaxBytes, [])
            after
                _ = prim_file:close(Fd)
            end;
        Err ->
            Err
    end.

read_file_prefix_loop(_Fd, 0, Acc) ->
    {ok, iolist_to_binary(lists:reverse(Acc))};
read_file_prefix_loop(Fd, Remaining, Acc) ->
    case prim_file:read(Fd, Remaining) of
        {ok, Chunk} when byte_size(Chunk) =:= 0 ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {ok, Chunk} ->
            read_file_prefix_loop(Fd, Remaining - byte_size(Chunk), [Chunk | Acc]);
        eof ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {error, Reason} ->
            {error, Reason}
    end.

read_pos_int_file(Path) ->
    case read_int_file(Path) of
        {ok, V} when V > 0 -> {ok, V};
        _ -> error
    end.

read_int_file(Path) ->
    case read_trimmed_str(Path) of
        {ok, S} -> safe_int(S);
        error -> error
    end.

read_trimmed_str(Path) ->
    case prim_file:read_file(Path) of
        {ok, Bin} ->
            S = string:trim(binary_to_list(Bin)),
            case S of
                "" -> error;
                _ -> {ok, S}
            end;
        _ ->
            error
    end.

read_bin_file(Path, Default) ->
    case prim_file:read_file(Path) of
        {ok, Bin} -> Bin;
        _ -> Default
    end.

safe_int(Str) ->
    try
        {ok, list_to_integer(string:trim(Str))}
    catch
        _:_ -> error
    end.

read_proc_self_auxv(PtrBits, Endian) ->
    case prim_file:read_file("/proc/self/auxv") of
        {ok, Bin} when byte_size(Bin) > 0 ->
            parse_auxv(Bin, PtrBits, Endian);
        _ ->
            #{}
    end.

-spec parse_auxv(binary(), 32 | 64, little | big) -> map().
parse_auxv(Bin, PtrBits, Endian) when is_binary(Bin) ->
    parse_auxv_loop(Bin, PtrBits, Endian, #{}).

parse_auxv_loop(<<Type:64/unsigned-little, Val:64/unsigned-little, Rest/binary>>, 64, little, Acc) ->
    handle_auxv_entry(Type, Val, Rest, 64, little, Acc);
parse_auxv_loop(<<Type:64/unsigned-big, Val:64/unsigned-big, Rest/binary>>, 64, big, Acc) ->
    handle_auxv_entry(Type, Val, Rest, 64, big, Acc);
parse_auxv_loop(<<Type:32/unsigned-little, Val:32/unsigned-little, Rest/binary>>, 32, little, Acc) ->
    handle_auxv_entry(Type, Val, Rest, 32, little, Acc);
parse_auxv_loop(<<Type:32/unsigned-big, Val:32/unsigned-big, Rest/binary>>, 32, big, Acc) ->
    handle_auxv_entry(Type, Val, Rest, 32, big, Acc);
parse_auxv_loop(_, _, _, Acc) ->
    Acc.

handle_auxv_entry(0, _Val, _Rest, _PtrBits, _Endian, Acc) ->
    Acc;
handle_auxv_entry(6, Val, Rest, PtrBits, Endian, Acc) when Val > 0 ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc#{page_size => Val});
handle_auxv_entry(16, Val, Rest, PtrBits, Endian, Acc) ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc#{hwcap => Val});
handle_auxv_entry(26, Val, Rest, PtrBits, Endian, Acc) ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc#{hwcap2 => Val});
handle_auxv_entry(40, Val, Rest, PtrBits, Endian, Acc) when Val > 0 ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc#{l1i_cache_size => Val});
handle_auxv_entry(41, Val, Rest, PtrBits, Endian, Acc) when Val > 0 ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc#{l1i_cache_geometry => Val});
handle_auxv_entry(42, Val, Rest, PtrBits, Endian, Acc) when Val > 0 ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc#{l1d_cache_size => Val});
handle_auxv_entry(43, Val, Rest, PtrBits, Endian, Acc) when Val > 0 ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc#{l1d_cache_geometry => Val});
handle_auxv_entry(44, Val, Rest, PtrBits, Endian, Acc) when Val > 0 ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc#{l2_cache_size => Val});
handle_auxv_entry(45, Val, Rest, PtrBits, Endian, Acc) when Val > 0 ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc#{l2_cache_geometry => Val});
handle_auxv_entry(_Type, _Val, Rest, PtrBits, Endian, Acc) ->
    parse_auxv_loop(Rest, PtrBits, Endian, Acc).

-spec apply_auxv(map(), atom(), map()) -> map().
apply_auxv(Base0, Arch, Auxv) ->
    Base1 =
        case maps:get(page_size, Auxv, undefined) of
            PS when is_integer(PS), PS > 0 -> Base0#{page_size => PS};
            _ -> Base0
        end,
    case Arch of
        aarch64 ->
            Base2 =
                case maps:get(hwcap, Auxv, undefined) of
                    H1 when is_integer(H1) -> Base1#{linux_hwcap => H1};
                    _ -> Base1
                end,
            case maps:get(hwcap2, Auxv, undefined) of
                H2 when is_integer(H2) -> Base2#{linux_hwcap2 => H2};
                _ -> Base2
            end;
        R when R =:= riscv64; R =:= riscv32 ->
            Base2 =
                case maps:get(hwcap, Auxv, undefined) of
                    H1 when is_integer(H1) -> Base1#{linux_hwcap => H1};
                    _ -> Base1#{linux_hwcap => maps:get(linux_hwcap, Base1, 0)}
                end,
            Base3 = maybe_put_auxv_cache_line(Base2, Auxv),
            Base4 = maybe_put_auxv_pos(Base3, l1i_bytes, maps:get(l1i_cache_size, Auxv, undefined)),
            Base5 = maybe_put_auxv_pos(Base4, l1d_bytes, maps:get(l1d_cache_size, Auxv, undefined)),
            maybe_put_auxv_pos(Base5, l2_bytes, maps:get(l2_cache_size, Auxv, undefined));
        _ ->
            Base1
    end.

maybe_put_auxv_cache_line(Map, Auxv) ->
    Geoms = [
        maps:get(l1d_cache_geometry, Auxv, 0),
        maps:get(l1i_cache_geometry, Auxv, 0),
        maps:get(l2_cache_geometry, Auxv, 0)
    ],
    Lines = [G band 16#ffff || G <- Geoms, is_integer(G), (G band 16#ffff) > 0],
    case Lines of
        [Line | _] -> maybe_put_auxv_pos(Map, auxv_cache_line_size, Line);
        [] -> Map
    end.

maybe_put_auxv_pos(Map, Key, Val) when is_integer(Val), Val > 0 ->
    case maps:get(Key, Map, undefined) of
        Existing when is_integer(Existing), Existing > 0 -> Map;
        _ -> Map#{Key => Val}
    end;
maybe_put_auxv_pos(Map, _Key, _Val) ->
    Map.
