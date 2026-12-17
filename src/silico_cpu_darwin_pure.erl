-module(silico_cpu_darwin_pure).

-export([probe_raw/0, parse_sysctl_output/2]).

-define(SYSCTL_PATH, "/usr/sbin/sysctl").
-define(SYSCTL_TIMEOUT_MS, 2000).

-spec probe_raw() -> {ok, map()} | {error, term()}.
probe_raw() ->
    case os:type() of
        {unix, darwin} ->
            case filelib:is_file(?SYSCTL_PATH) of
                true ->
                    {ok, BeamBase} = silico_cpu_beam:probe_raw(),
                    case run_sysctl() of
                        {ok, Bin} ->
                            parse_sysctl_output(Bin, BeamBase);
                        {error, Reason} ->
                            {error, Reason}
                    end;
                false ->
                    {error, sysctl_unavailable}
            end;
        _ ->
            {error, unsupported_os}
    end.

%% Run the port inside an isolated monitored helper process so open_port/2 never
%% links to the caller or leaves {'EXIT', Port, _} messages in the caller mailbox.
run_sysctl() ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, MonRef} = spawn_monitor(fun() ->
        Parent ! {Ref, exec_sysctl()}
    end),
    receive
        {Ref, Result} ->
            demonitor(MonRef, [flush]),
            Result;
        {'DOWN', MonRef, process, Pid, Reason} ->
            {error, {sysctl_worker_exit, Reason}}
    after ?SYSCTL_TIMEOUT_MS + 500 ->
        exit(Pid, kill),
        receive
            {'DOWN', MonRef, process, Pid, _} -> ok
        end,
        receive
            {Ref, _} -> ok
        after 0 ->
            ok
        end,
        {error, sysctl_timeout}
    end.

exec_sysctl() ->
    Args = [
        "-i",
        "hw.pagesize",
        "hw.cachelinesize",
        "hw.logicalcpu",
        "hw.physicalcpu",
        "hw.packages",
        "hw.nperflevels",
        "hw.l1icachesize",
        "hw.l1dcachesize",
        "hw.l2cachesize",
        "hw.l3cachesize",
        "hw.cpufrequency_min",
        "hw.cpufrequency_max",
        "machdep.cpu.brand_string",
        "machdep.cpu.vendor",
        "machdep.cpu.features",
        "machdep.cpu.leaf7_features",
        "machdep.cpu.extfeatures",
        "hw.perflevel0",
        "hw.perflevel1",
        "hw.perflevel2",
        "hw.perflevel3",
        "hw.perflevel4",
        "hw.perflevel5",
        "hw.perflevel6",
        "hw.perflevel7",
        "hw.optional.arm",
        "hw.optional.armv8_crc32",
        "hw.optional.neon",
        "hw.optional.neon_fp16",
        "hw.optional.amx_version",
        "hw.optional.avx512f",
        "hw.optional.avx512dq",
        "hw.optional.avx512ifma",
        "hw.optional.avx512cd",
        "hw.optional.avx512bw",
        "hw.optional.avx512vl",
        "hw.optional.avx512vbmi",
        "hw.optional.avx512vbmi2",
        "hw.optional.avx512vnni",
        "hw.optional.avx512bitalg",
        "hw.optional.avx512vpopcntdq"
    ],
    try
        Port = erlang:open_port(
            {spawn_executable, ?SYSCTL_PATH},
            [{args, Args}, binary, exit_status, hide, use_stdio]
        ),
        collect_port(Port, [])
    catch
        _:Reason ->
            {error, {sysctl_spawn_failed, Reason}}
    end.

collect_port(Port, Acc) ->
    receive
        {Port, {data, Chunk}} ->
            collect_port(Port, [Chunk | Acc]);
        {Port, {exit_status, 0}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, Status}} ->
            {error, {sysctl_exit, Status}}
    after ?SYSCTL_TIMEOUT_MS ->
        try erlang:port_close(Port) catch _:_ -> ok end,
        {error, sysctl_timeout}
    end.

-spec parse_sysctl_output(binary(), map()) -> {ok, map()} | {error, term()}.
parse_sysctl_output(Bin, BeamBase) when is_binary(Bin), is_map(BeamBase) ->
    KV = parse_kv(Bin),
    Arch = maps:get(arch, BeamBase, unknown),
    Endian = maps:get(endian, BeamBase, little),
    PtrBits = maps:get(ptr_bits, BeamBase, 64),
    Logical = kv_pos_int(KV, <<"hw.logicalcpu">>, maps:get(logical_cpus, BeamBase, 1)),
    Physical = kv_pos_int(KV, <<"hw.physicalcpu">>, maps:get(physical_cores, BeamBase, Logical)),
    Packages = kv_pos_int(KV, <<"hw.packages">>, 1),
    NPerf = kv_pos_int(KV, <<"hw.nperflevels">>, 0),
    PerfLevels =
        case NPerf > 0 of
            true ->
                lists:filtermap(
                    fun(Idx) -> parse_perf_level(KV, Idx) end,
                    lists:seq(0, min(NPerf, 8) - 1)
                );
            false ->
                []
        end,
    {Features, VendorExts, Vlen, SmeSvl} = extract_darwin_isa(Arch, KV),
    Brand = maps:get(<<"machdep.cpu.brand_string">>, KV, undefined),
    Vendor =
        case maps:get(<<"machdep.cpu.vendor">>, KV, undefined) of
            V when is_binary(V), byte_size(V) > 0 -> V;
            _ -> undefined
        end,
    Base0 = #{
        os => macos,
        arch => Arch,
        endian => Endian,
        ptr_bits => PtrBits,
        logical_cpus => Logical,
        physical_cores => Physical,
        packages => Packages,
        darwin_perf_levels => PerfLevels,
        isa_features => Features,
        vendor_extensions => VendorExts,
        vlen_bits => Vlen,
        warnings => [
            <<"pure_erlang_darwin_sysctl_no_iokit_subclusters">>,
            <<"pure_erlang_darwin_sysctl_synthesized_cpu_ids">>
        ]
    },
    Base1 = maybe_put(Base0, brand, Brand),
    Base2 = maybe_put(Base1, vendor, Vendor),
    Base3 = maybe_put(Base2, page_size, kv_opt_pos_int(KV, <<"hw.pagesize">>)),
    Base4 = maybe_put(Base3, cache_line_size, kv_opt_pos_int(KV, <<"hw.cachelinesize">>)),
    Base5 = maybe_put(Base4, l1i_bytes, kv_opt_pos_int(KV, <<"hw.l1icachesize">>)),
    Base6 = maybe_put(Base5, l1d_bytes, kv_opt_pos_int(KV, <<"hw.l1dcachesize">>)),
    Base7 = maybe_put(Base6, l2_bytes, kv_opt_pos_int(KV, <<"hw.l2cachesize">>)),
    Base8 = maybe_put(Base7, l3_bytes, kv_opt_pos_int(KV, <<"hw.l3cachesize">>)),
    Base9 = maybe_put(Base8, sme_svl_bits, SmeSvl),
    MinKhz = hz_to_khz(kv_opt_pos_int(KV, <<"hw.cpufrequency_min">>)),
    MaxKhz = hz_to_khz(kv_opt_pos_int(KV, <<"hw.cpufrequency_max">>)),
    Base10 =
        case {MinKhz, MaxKhz} of
            {MinK, MaxK} when is_integer(MinK), is_integer(MaxK), MaxK > MinK ->
                Base9#{darwin_cpu_min_freq_khz => MinK, darwin_cpu_max_freq_khz => MaxK};
            _ ->
                Base9
        end,
    {ok, Base10}.

parse_kv(Bin) ->
    Lines = binary:split(Bin, <<"\n">>, [global, trim_all]),
    lists:foldl(
        fun(Line, Acc) ->
            case binary:split(Line, <<":">>) of
                [K0, V0] ->
                    K = trim_bin(K0),
                    V = trim_bin(V0),
                    case byte_size(K) > 0 of
                        true -> Acc#{K => V};
                        false -> Acc
                    end;
                _ ->
                    Acc
            end
        end,
        #{},
        Lines
    ).

parse_perf_level(KV, Idx) ->
    Prefix = iolist_to_binary([<<"hw.perflevel">>, integer_to_binary(Idx), <<".">>]),
    PhysOpt = kv_opt_pos_int(KV, <<Prefix/binary, "physicalcpu">>),
    LogOpt = kv_opt_pos_int(KV, <<Prefix/binary, "logicalcpu">>),
    case {PhysOpt, LogOpt} of
        {undefined, undefined} ->
            false;
        _ ->
            Phys = case PhysOpt of undefined -> LogOpt; P -> P end,
            Log = case LogOpt of undefined -> PhysOpt; L -> L end,
            M0 = #{
                index => Idx,
                physical_cores => Phys,
                logical_cpus => Log
            },
            M0a = maybe_put(M0, name, maps:get(<<Prefix/binary, "name">>, KV, undefined)),
            M1 = maybe_put(M0a, l1i_bytes, kv_opt_pos_int(KV, <<Prefix/binary, "l1icachesize">>)),
            M2 = maybe_put(M1, l1d_bytes, kv_opt_pos_int(KV, <<Prefix/binary, "l1dcachesize">>)),
            M3 = maybe_put(M2, l2_bytes, kv_opt_pos_int(KV, <<Prefix/binary, "l2cachesize">>)),
            {true, maybe_put(M3, cpus_per_l2, kv_opt_pos_int(KV, <<Prefix/binary, "cpusperl2">>))}
    end.

extract_darwin_isa(aarch64, KV) ->
    ArmMap = [
        {<<"hw.optional.neon">>, <<"neon">>},
        {<<"hw.optional.neon_fp16">>, <<"fp16">>},
        {<<"hw.optional.arm.FEAT_FP16">>, <<"fp16">>},
        {<<"hw.optional.arm.FEAT_AES">>, <<"aes">>},
        {<<"hw.optional.arm.FEAT_PMULL">>, <<"pmull">>},
        {<<"hw.optional.arm.FEAT_SHA1">>, <<"sha1">>},
        {<<"hw.optional.arm.FEAT_SHA256">>, <<"sha2">>},
        {<<"hw.optional.arm.FEAT_SHA3">>, <<"sha3">>},
        {<<"hw.optional.arm.FEAT_SHA512">>, <<"sha512">>},
        {<<"hw.optional.arm.FEAT_CRC32">>, <<"crc32">>},
        {<<"hw.optional.armv8_crc32">>, <<"crc32">>},
        {<<"hw.optional.arm.FEAT_LSE">>, <<"lse">>},
        {<<"hw.optional.arm.FEAT_LSE2">>, <<"lse2">>},
        {<<"hw.optional.arm.FEAT_DotProd">>, <<"dotprod">>},
        {<<"hw.optional.arm.FEAT_FHM">>, <<"fhm">>},
        {<<"hw.optional.arm.FEAT_FCMA">>, <<"fcma">>},
        {<<"hw.optional.arm.FEAT_JSCVT">>, <<"jscvt">>},
        {<<"hw.optional.arm.FEAT_LRCPC">>, <<"rcpc">>},
        {<<"hw.optional.arm.FEAT_LRCPC2">>, <<"rcpc2">>},
        {<<"hw.optional.arm.FEAT_FlagM">>, <<"flagm">>},
        {<<"hw.optional.arm.FEAT_FlagM2">>, <<"flagm2">>},
        {<<"hw.optional.arm.FEAT_FRINTTS">>, <<"frintts">>},
        {<<"hw.optional.arm.FEAT_BF16">>, <<"bf16">>},
        {<<"hw.optional.arm.FEAT_EBF16">>, <<"ebf16">>},
        {<<"hw.optional.arm.FEAT_I8MM">>, <<"i8mm">>},
        {<<"hw.optional.arm.FEAT_BTI">>, <<"bti">>},
        {<<"hw.optional.arm.FEAT_PAuth">>, <<"paca">>},
        {<<"hw.optional.arm.FEAT_PAuth2">>, <<"pauth2">>},
        {<<"hw.optional.arm.FEAT_FPAC">>, <<"fpac">>},
        {<<"hw.optional.arm.FEAT_MTE">>, <<"mte">>},
        {<<"hw.optional.arm.FEAT_MTE2">>, <<"mte2">>},
        {<<"hw.optional.arm.FEAT_MTE3">>, <<"mte3">>},
        {<<"hw.optional.arm.FEAT_MTE4">>, <<"mte4">>},
        {<<"hw.optional.arm.FEAT_RDM">>, <<"rdm">>},
        {<<"hw.optional.arm.FEAT_DPB">>, <<"dpb">>},
        {<<"hw.optional.arm.FEAT_DPB2">>, <<"dpb2">>},
        {<<"hw.optional.arm.FEAT_AFP">>, <<"afp">>},
        {<<"hw.optional.arm.FEAT_RPRES">>, <<"rpres">>},
        {<<"hw.optional.arm.FEAT_CSSC">>, <<"cssc">>},
        {<<"hw.optional.arm.FEAT_HBC">>, <<"hbc">>},
        {<<"hw.optional.arm.FEAT_WFxT">>, <<"wfxt">>},
        {<<"hw.optional.arm.FEAT_SB">>, <<"sb">>},
        {<<"hw.optional.arm.FEAT_DIT">>, <<"dit">>},
        {<<"hw.optional.arm.FEAT_SSBS">>, <<"ssbs">>},
        {<<"hw.optional.arm.FEAT_SVE">>, <<"sve">>},
        {<<"hw.optional.arm.FEAT_SVE2">>, <<"sve2">>},
        {<<"hw.optional.arm.FEAT_SVE_B16B16">>, <<"sve_b16b16">>},
        {<<"hw.optional.arm.FEAT_F32MM">>, <<"f32mm">>},
        {<<"hw.optional.arm.FEAT_F64MM">>, <<"f64mm">>},
        {<<"hw.optional.arm.FEAT_SME">>, <<"sme">>},
        {<<"hw.optional.arm.FEAT_SME2">>, <<"sme2">>},
        {<<"hw.optional.arm.FEAT_SME2p1">>, <<"sme2p1">>},
        {<<"hw.optional.arm.FEAT_SME_F64F64">>, <<"sme_f64f64">>},
        {<<"hw.optional.arm.FEAT_SME_I16I64">>, <<"sme_i16i64">>},
        {<<"hw.optional.arm.FEAT_SME_F16F16">>, <<"sme_f16f16">>},
        {<<"hw.optional.arm.FEAT_SME_B16B16">>, <<"sme_b16b16">>},
        {<<"hw.optional.arm.SME_I8I32">>, <<"sme_i8i32">>},
        {<<"hw.optional.arm.SME_I16I32">>, <<"sme_i16i32">>},
        {<<"hw.optional.arm.SME_BI32I32">>, <<"sme_bi32i32">>},
        {<<"hw.optional.arm.SME_F16F32">>, <<"sme_f16f32">>},
        {<<"hw.optional.arm.SME_B16F32">>, <<"sme_b16f32">>},
        {<<"hw.optional.arm.SME_F32F32">>, <<"sme_f32f32">>},
        {<<"hw.optional.arm.FEAT_SME_F8F16">>, <<"sme_f8f16">>},
        {<<"hw.optional.arm.FEAT_SME_F8F32">>, <<"sme_f8f32">>},
        {<<"hw.optional.arm.FEAT_SME_LUTv2">>, <<"sme_lutv2">>},
        {<<"hw.optional.arm.FEAT_FP8">>, <<"fp8">>},
        {<<"hw.optional.arm.FEAT_FPMR">>, <<"fpmr">>},
        {<<"hw.optional.arm.FEAT_LUT">>, <<"lut">>},
        {<<"hw.optional.arm.FEAT_FAMINMAX">>, <<"faminmax">>}
    ],
    Feats = lists:usort([Name || {Key, Name} <- ArmMap, kv_flag(KV, Key)]),
    VendorExts =
        case kv_opt_pos_int(KV, <<"hw.optional.amx_version">>) of
            V when is_integer(V), V > 0 ->
                [iolist_to_binary([<<"apple.amx_v">>, integer_to_binary(V)])];
            _ ->
                []
        end,
    SmeSvl =
        case kv_opt_pos_int(KV, <<"hw.optional.arm.sme_max_svl_b">>) of
            Bytes when is_integer(Bytes), Bytes >= 16 -> Bytes * 8;
            _ -> undefined
        end,
    {Feats, VendorExts, 128, SmeSvl};
extract_darwin_isa(x86_64, KV) ->
    F1 = split_ws(maps:get(<<"machdep.cpu.features">>, KV, <<>>)),
    F2 = split_ws(maps:get(<<"machdep.cpu.leaf7_features">>, KV, <<>>)),
    F3 = split_ws(maps:get(<<"machdep.cpu.extfeatures">>, KV, <<>>)),
    Avx512Map = [
        {<<"hw.optional.avx512f">>, <<"avx512f">>},
        {<<"hw.optional.avx512dq">>, <<"avx512dq">>},
        {<<"hw.optional.avx512ifma">>, <<"avx512_ifma">>},
        {<<"hw.optional.avx512cd">>, <<"avx512cd">>},
        {<<"hw.optional.avx512bw">>, <<"avx512bw">>},
        {<<"hw.optional.avx512vl">>, <<"avx512vl">>},
        {<<"hw.optional.avx512vbmi">>, <<"avx512_vbmi">>},
        {<<"hw.optional.avx512vbmi2">>, <<"avx512_vbmi2">>},
        {<<"hw.optional.avx512vnni">>, <<"avx512_vnni">>},
        {<<"hw.optional.avx512bitalg">>, <<"avx512_bitalg">>},
        {<<"hw.optional.avx512vpopcntdq">>, <<"avx512_vpopcntdq">>}
    ],
    F4 =
        case kv_flag(KV, <<"hw.optional.avx512f">>) of
            true -> [Name || {Key, Name} <- Avx512Map, kv_flag(KV, Key)];
            false -> []
        end,
    Feats = lists:usort([
        list_to_binary(string:lowercase(binary_to_list(T)))
        || T <- F1 ++ F2 ++ F3 ++ F4
    ]),
    Vlen =
        case Feats of
            [] ->
                undefined;
            _ ->
                case lists:member(<<"avx512f">>, Feats) of
                    true -> 512;
                    false ->
                        case lists:member(<<"avx2">>, Feats) orelse lists:member(<<"avx1.0">>, Feats) of
                            true -> 256;
                            false -> 128
                        end
                end
        end,
    {Feats, [], Vlen, undefined};
extract_darwin_isa(_, _KV) ->
    {[], [], undefined, undefined}.

split_ws(<<>>) ->
    [];
split_ws(Bin) ->
    [list_to_binary(T) || T <- string:tokens(binary_to_list(Bin), " \t")].

kv_flag(KV, Key) ->
    case kv_opt_pos_int(KV, Key) of
        V when is_integer(V), V > 0 -> true;
        _ -> false
    end.

kv_pos_int(KV, Key, Default) ->
    case kv_opt_pos_int(KV, Key) of
        undefined -> Default;
        V -> V
    end.

kv_opt_pos_int(KV, Key) ->
    case maps:get(Key, KV, undefined) of
        undefined ->
            undefined;
        Bin ->
            try binary_to_integer(Bin) of
                V when V > 0 -> V;
                _ -> undefined
            catch
                _:_ -> undefined
            end
    end.

trim_bin(Bin) ->
    list_to_binary(string:trim(binary_to_list(Bin))).

hz_to_khz(V) when is_integer(V), V >= 50000000 ->
    V div 1000;
hz_to_khz(_) ->
    undefined.

maybe_put(Map, _Key, undefined) -> Map;
maybe_put(Map, Key, Val) -> Map#{Key => Val}.
