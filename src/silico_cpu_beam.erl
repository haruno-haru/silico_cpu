-module(silico_cpu_beam).

-export([probe_raw/0, beam_schedulers/0, flatten_otp_topology/1, detect_arch/1]).

-spec beam_schedulers() -> map().
beam_schedulers() ->
    #{
        schedulers => safe_sysinfo(schedulers, 1),
        schedulers_online => safe_sysinfo(schedulers_online, 1),
        dirty_cpu_schedulers_online => safe_sysinfo(dirty_cpu_schedulers_online, 0)
    }.

-spec probe_raw() -> {ok, map()}.
probe_raw() ->
    SysArch = safe_sysinfo(system_architecture, "unknown"),
    {Arch, IsWasm} = detect_arch(SysArch),
    Os = detect_os(IsWasm),
    WordBytes = safe_sysinfo(wordsize, 8),
    Endian = detect_endian(),
    SchedOnline = safe_sysinfo(schedulers_online, 1),
    LogicalOnline = pick_logical_count(SchedOnline),
    RawOtpTopo = safe_sysinfo(cpu_topology, undefined),
    {Cpus, Warnings} =
        case RawOtpTopo of
            List when is_list(List), List =/= [] ->
                Parsed = flatten_otp_topology(List),
                case Parsed of
                    [] ->
                        {synth_cpus(LogicalOnline), [<<"otp_cpu_topology_empty">>]};
                    _ ->
                        {Parsed, [<<"beam_vm_fallback_no_heterogeneous_metadata">>]}
                end;
            _ ->
                Warn =
                    case IsWasm of
                        true -> <<"wasm_virtual_cpu_topology">>;
                        false -> <<"beam_vm_fallback_no_os_topology">>
                    end,
                {synth_cpus(LogicalOnline), [Warn]}
        end,
    AffinityIds = [maps:get(id, C) || C <- Cpus],
    Raw = #{
        os => Os,
        arch => Arch,
        endian => Endian,
        ptr_bits => WordBytes * 8,
        logical_cpus => length(Cpus),
        physical_cores => count_distinct_cores(Cpus),
        beam_cpus => Cpus,
        affinity_cpu_ids => AffinityIds,
        warnings => Warnings
    },
    {ok, Raw}.

safe_sysinfo(Key, Default) ->
    try
        erlang:system_info(Key)
    catch
        _:_ -> Default
    end.

detect_arch(SysArch) ->
    Lower = string:lowercase(SysArch),
    case {has_sub(Lower, "wasm64"), has_sub(Lower, "wasm32") orelse has_sub(Lower, "wasm")} of
        {true, _} -> {wasm64, true};
        {_, true} -> {wasm32, true};
        _ -> {match_native_arch(Lower), false}
    end.

has_sub(Str, Sub) ->
    string:find(Str, Sub) =/= nomatch.

match_native_arch(Lower) ->
    Rules = [
        {"aarch64", aarch64},
        {"arm64", aarch64},
        {"x86_64", x86_64},
        {"amd64", x86_64},
        {"riscv64", riscv64},
        {"riscv32", riscv32},
        {"arm", arm},
        {"i686", x86},
        {"i386", x86}
    ],
    find_arch_rule(Lower, Rules).

find_arch_rule(_Lower, []) ->
    unknown;
find_arch_rule(Lower, [{Sub, Arch} | Rest]) ->
    case has_sub(Lower, Sub) of
        true -> Arch;
        false -> find_arch_rule(Lower, Rest)
    end.

detect_os(true) ->
    wasm;
detect_os(false) ->
    case os:type() of
        {unix, darwin} -> macos;
        {unix, linux} -> linux;
        {unix, freebsd} -> freebsd;
        {win32, _} -> windows;
        {_, Other} -> Other
    end.

detect_endian() ->
    case <<1:16/native>> of
        <<1, 0>> -> little;
        _ -> big
    end.

pick_logical_count(SchedOnline) ->
    Candidates = [
        safe_sysinfo(logical_processors_online, unknown),
        safe_sysinfo(logical_processors_available, unknown),
        safe_sysinfo(logical_processors, unknown),
        SchedOnline
    ],
    case [N || N <- Candidates, is_integer(N), N > 0] of
        [First | _] -> First;
        [] -> 1
    end.

synth_cpus(Count) ->
    [
        #{
            id => Id,
            online => true,
            schedulable => true,
            package_id => 0,
            core_id => Id
        }
        || Id <- lists:seq(0, max(0, Count - 1))
    ].

count_distinct_cores(Cpus) ->
    Keys = lists:usort([
        {maps:get(package_id, C, 0), maps:get(core_id, C, maps:get(id, C))}
        || C <- Cpus
    ]),
    max(1, length(Keys)).

-spec flatten_otp_topology(term()) -> [map()].
flatten_otp_topology(Tree) when is_list(Tree) ->
    {_Ctx, Acc} = walk_otp(Tree, #{numa => undefined, pkg => 0, core => 0}, []),
    lists:sort(fun(A, B) -> maps:get(id, A) =< maps:get(id, B) end, Acc);
flatten_otp_topology(_) ->
    [].

walk_otp([], Ctx, Acc) ->
    {Ctx, Acc};
%% Documented 3-tuple form: {LevelTag, InfoList, SubLevel}
walk_otp([{Tag, _Info, Sub} | Rest], Ctx, Acc) when is_atom(Tag) ->
    walk_otp([{Tag, Sub} | Rest], Ctx, Acc);
walk_otp([{node, Sub} | Rest], Ctx, Acc) ->
    NumaId = case maps:get(numa, Ctx) of undefined -> 0; N -> N + 1 end,
    {Ctx1, Acc1} = walk_sub(Sub, Ctx#{numa => NumaId}, Acc),
    walk_otp(Rest, Ctx1, Acc1);
walk_otp([{processor, Sub} | Rest], Ctx, Acc) ->
    PkgId = maps:get(pkg, Ctx, 0),
    {Ctx1, Acc1} = walk_sub(Sub, Ctx#{pkg => PkgId, core => 0}, Acc),
    walk_otp(Rest, Ctx1#{pkg => PkgId + 1}, Acc1);
walk_otp([{core, Sub} | Rest], Ctx, Acc) ->
    CoreId = maps:get(core, Ctx, 0),
    {Ctx1, Acc1} = walk_sub(Sub, Ctx#{core => CoreId}, Acc),
    walk_otp(Rest, Ctx1#{core => CoreId + 1}, Acc1);
walk_otp([{thread, Sub} | Rest], Ctx, Acc) ->
    {Ctx1, Acc1} = walk_sub(Sub, Ctx, Acc),
    walk_otp(Rest, Ctx1, Acc1);
walk_otp([{logical, Id} | Rest], Ctx, Acc) when is_integer(Id) ->
    Entry = make_otp_cpu(Id, Ctx),
    walk_otp(Rest, Ctx, [Entry | Acc]);
walk_otp([_Other | Rest], Ctx, Acc) ->
    walk_otp(Rest, Ctx, Acc).

walk_sub(Sub, Ctx, Acc) when is_list(Sub) ->
    walk_otp(Sub, Ctx, Acc);
walk_sub(Single, Ctx, Acc) when is_tuple(Single) ->
    walk_otp([Single], Ctx, Acc);
walk_sub(_, Ctx, Acc) ->
    {Ctx, Acc}.

make_otp_cpu(Id, Ctx) ->
    Base = #{
        id => Id,
        online => true,
        schedulable => true,
        package_id => maps:get(pkg, Ctx, 0),
        core_id => maps:get(core, Ctx, Id)
    },
    case maps:get(numa, Ctx) of
        undefined -> Base;
        N -> Base#{numa_node => N}
    end.
