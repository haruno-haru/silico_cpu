-module(silico_cpu_normalize).

-export([
    normalize/2,
    capabilities/1,
    beam_sct/1,
    format_topology/1,
    decode_midr/1,
    decode_midr_vendor/1,
    decode_arm_implementer/1,
    decode_riscv_mvendorid/1,
    decode_riscv_microarch/3,
    decode_riscv_microarch/4,
    decode_riscv_marchid/3,
    decode_android_soc/2,
    decode_android_soc/3,
    clean_dt_string/1,
    parse_size_bytes/1
]).

-spec normalize(map(), nif | pure_erlang | beam) -> map().
normalize(Raw, Method) when is_map(Raw) ->
    Os = maps:get(os, Raw, unknown),
    Arch = maps:get(arch, Raw, unknown),
    Endian = maps:get(endian, Raw, little),
    PtrBits = maps:get(ptr_bits, Raw, 64),
    ProcInfo = parse_proc_cpuinfo(maps:get(proc_cpuinfo, Raw, <<>>)),
    Memory = build_memory(Raw, Arch),
    Isa = build_isa(Raw, ProcInfo, Arch, Endian),
    {Topo, AffinityIds} = build_topology(Raw, ProcInfo, Os, Arch, Memory),
    Host = build_host(Raw, ProcInfo, Topo, Os, Arch, Endian, PtrBits),
    Affinity = build_affinity(Raw, Os, AffinityIds, Method),
    Probe = #{
        method => Method,
        warnings => maps:get(warnings, Raw, [])
    },
    strip_undefined(#{
        probe => Probe,
        host => Host,
        memory => Memory,
        isa => Isa,
        topology => Topo,
        affinity => Affinity
    }).

%% ---------------- Host & Memory ----------------

build_host(Raw, ProcInfo, Topo, Os, Arch, Endian, PtrBits) ->
    {AndroidBrand, AndroidVendor} = infer_android_host(Raw),
    Brand0 = first_bin(
        maps:get(brand, Raw, undefined),
        first_bin(AndroidBrand, maps:get(brand, ProcInfo, undefined))
    ),
    Brand =
        case {Brand0, Arch} of
            {B, _} when is_binary(B), byte_size(B) > 0 ->
                B;
            {_, R} when R =:= riscv64; R =:= riscv32 ->
                infer_riscv_brand(Raw, ProcInfo, Topo, Arch);
            _ ->
                undefined
        end,
    Vendor0 = first_bin(
        maps:get(vendor, Raw, undefined),
        first_bin(AndroidVendor, maps:get(vendor, ProcInfo, undefined))
    ),
    Vendor =
        case {Vendor0, Arch} of
            {V, _} when is_binary(V), byte_size(V) > 0 ->
                V;
            {_, A} when A =:= aarch64; A =:= arm ->
                infer_arm_vendor(Raw, ProcInfo, Topo);
            {_, R2} when R2 =:= riscv64; R2 =:= riscv32 ->
                infer_riscv_vendor(Raw, ProcInfo);
            _ ->
                undefined
        end,
    Base = #{
        os => Os,
        arch => Arch,
        endian => Endian,
        ptr_bits => PtrBits,
        brand => Brand,
        vendor => Vendor
    },
    case maps:get(libc_abi, Raw, undefined) of
        Abi when is_binary(Abi), byte_size(Abi) > 0 -> Base#{libc_abi => Abi};
        _ -> Base
    end.

infer_android_host(Raw) ->
    decode_android_soc(
        maps:get(android_soc_manufacturer, Raw, undefined),
        maps:get(android_soc_model, Raw, undefined),
        maps:get(android_product_model, Raw, undefined)
    ).

-spec decode_android_soc(binary() | undefined, binary() | undefined) ->
    {binary() | undefined, binary() | undefined}.
decode_android_soc(SocMfr, SocModel) ->
    decode_android_soc(SocMfr, SocModel, undefined).

-spec decode_android_soc(binary() | undefined, binary() | undefined, binary() | undefined) ->
    {binary() | undefined, binary() | undefined}.
decode_android_soc(SocMfr0, SocModel0, ProductModel0) ->
    SocMfr = sanitize_utf8_bin(SocMfr0),
    SocModel = sanitize_utf8_bin(SocModel0),
    ProductModel = sanitize_utf8_bin(ProductModel0),
    case decode_google_tensor_soc(SocMfr, SocModel) of
        {Brand, Vendor} ->
            {Brand, Vendor};
        undefined ->
            Brand =
                case {SocMfr, SocModel, ProductModel} of
                    {Mfr, Model, _} when is_binary(Mfr), is_binary(Model) ->
                        case has_vendor_prefix(Model, Mfr) of
                            true -> Model;
                            false -> <<Mfr/binary, " ", Model/binary>>
                        end;
                    {undefined, Model, _} when is_binary(Model) ->
                        Model;
                    {_, undefined, Prod} when is_binary(Prod) ->
                        Prod;
                    _ ->
                        undefined
                end,
            {Brand, SocMfr}
    end.

decode_google_tensor_soc(SocMfr, SocModel) when is_binary(SocModel) ->
    AllowGoogle =
        case SocMfr of
            undefined -> true;
            M -> ascii_lowercase(M) =:= <<"google">>
        end,
    case AllowGoogle of
        true ->
            case ascii_lowercase(SocModel) of
                <<"gs101">> -> {<<"Google Tensor">>, <<"Google">>};
                <<"gs201">> -> {<<"Google Tensor G2">>, <<"Google">>};
                <<"gs301">> -> {<<"Google Tensor G3">>, <<"Google">>};
                <<"gs401">> -> {<<"Google Tensor G4">>, <<"Google">>};
                <<"gs501">> -> {<<"Google Tensor G5">>, <<"Google">>};
                _ -> undefined
            end;
        false ->
            undefined
    end;
decode_google_tensor_soc(_, _) ->
    undefined.

has_vendor_prefix(Model, Mfr) ->
    MLen = byte_size(Mfr),
    case byte_size(Model) >= MLen of
        false ->
            false;
        true ->
            LowerModel = ascii_lowercase(Model),
            LowerMfr = ascii_lowercase(Mfr),
            case binary:part(LowerModel, 0, MLen) =:= LowerMfr of
                false ->
                    false;
                true ->
                    case byte_size(Model) =:= MLen of
                        true ->
                            true;
                        false ->
                            Sep = binary:at(Model, MLen),
                            Sep =:= $\s orelse Sep =:= $- orelse Sep =:= $_
                    end
            end
    end.

infer_arm_vendor(Raw, ProcInfo, Topo) ->
    OnlineCpus = ordered_online_cpus(Topo),
    PerCpu = maps:get(per_cpu, ProcInfo, #{}),
    FromTopo = first_defined([
        cpu_arm_vendor(C, PerCpu)
        || C <- OnlineCpus
    ]),
    case FromTopo of
        V when is_binary(V), byte_size(V) > 0 ->
            V;
        _ ->
            case maps:get(linux_cpus, Raw, []) of
                [] ->
                    first_defined([
                        decode_arm_implementer(Impl)
                        || {_ProcId, Impl} <- maps:get(arm_implementers, ProcInfo, [])
                    ]);
                _ ->
                    undefined
            end
    end.

ordered_online_cpus(Topo) ->
    OnlineCpus = [C || C <- maps:get(cpus, Topo, []), maps:get(online, C, true)],
    CpuById = maps:from_list([{maps:get(id, C), C} || C <- OnlineCpus]),
    RankedIds = [
        Id
        || Pl <- maps:get(perf_levels, Topo, []),
           Id <- maps:get(cpu_ids, Pl, [])
    ],
    {RankedCpusRev, Seen} = lists:foldl(
        fun(Id, {Acc, SeenSet}) ->
            case not sets:is_element(Id, SeenSet) andalso maps:is_key(Id, CpuById) of
                true -> {[maps:get(Id, CpuById) | Acc], sets:add_element(Id, SeenSet)};
                false -> {Acc, SeenSet}
            end
        end,
        {[], sets:new()},
        RankedIds
    ),
    Remaining = [C || C <- OnlineCpus, not sets:is_element(maps:get(id, C), Seen)],
    lists:reverse(RankedCpusRev) ++ Remaining.

cpu_arm_vendor(Cpu, PerCpu) ->
    case maps:get(midr, Cpu, undefined) of
        Midr when is_integer(Midr), Midr > 0 ->
            decode_midr_vendor(Midr);
        _ ->
            PInfo = maps:get(maps:get(id, Cpu), PerCpu, #{}),
            first_defined([
                decode_midr_vendor(maps:get(midr, PInfo, undefined)),
                decode_arm_implementer(maps:get(arm_implementer, PInfo, undefined))
            ])
    end.

online_proc_riscv_harts(Raw, ProcInfo) ->
    Harts = maps:get(riscv_harts, ProcInfo, []),
    case maps:get(linux_cpus, Raw, []) of
        [] ->
            [H || {_ProcId, H} <- Harts];
        LinuxCpus ->
            OnlineSet = sets:from_list([
                maps:get(id, C)
                || C <- LinuxCpus,
                   maps:get(online, C, true)
            ]),
            [
                H
                || {ProcId, H} <- Harts,
                   ProcId =:= undefined orelse sets:is_element(ProcId, OnlineSet)
            ]
    end.

has_online_or_flat_cpu(Raw) ->
    case maps:get(linux_cpus, Raw, []) of
        [] -> true;
        LinuxCpus -> lists:any(fun(C) -> maps:get(online, C, true) end, LinuxCpus)
    end.

infer_riscv_vendor(Raw, ProcInfo) ->
    OnlineHarts = online_proc_riscv_harts(Raw, ProcInfo),
    FromMvid = first_defined([
        decode_riscv_mvendorid(maps:get(mvendorid, H, undefined))
        || H <- OnlineHarts
    ]),
    case FromMvid of
        V when is_binary(V), byte_size(V) > 0 ->
            V;
        _ ->
            FromUarch = first_defined([
                decode_riscv_vendor_from_uarch(maps:get(uarch, H, undefined))
                || H <- OnlineHarts
            ]),
            case FromUarch of
                V2 when is_binary(V2), byte_size(V2) > 0 ->
                    V2;
                _ ->
                    case map_size(maps:get(per_cpu, ProcInfo, #{})) =:= 0 andalso has_online_or_flat_cpu(Raw) of
                        true ->
                            decode_riscv_mvendorid(opt_pos_int(maps:get(riscv_mvendorid, Raw, undefined)));
                        false ->
                            undefined
                    end
            end
    end.

infer_riscv_brand(Raw, ProcInfo, Topo, Arch) ->
    case clean_dt_string(maps:get(dt_model, Raw, undefined)) of
        DtModel when is_binary(DtModel), byte_size(DtModel) > 0 ->
            DtModel;
        _ ->
            TopoMicroarch = first_defined([
                maps:get(microarch, Pl, undefined)
                || Pl <- maps:get(perf_levels, Topo, [])
            ]),
            case TopoMicroarch of
                M when is_binary(M), byte_size(M) > 0 ->
                    M;
                _ ->
                    OnlineHarts = online_proc_riscv_harts(Raw, ProcInfo),
                    FromHart = first_defined([
                        decode_riscv_microarch(
                            Arch,
                            maps:get(uarch, H, undefined),
                            maps:get(mvendorid, H, undefined),
                            maps:get(marchid, H, undefined)
                        )
                        || H <- OnlineHarts
                    ]),
                    case FromHart of
                        M2 when is_binary(M2), byte_size(M2) > 0 ->
                            M2;
                        _ ->
                            case map_size(maps:get(per_cpu, ProcInfo, #{})) =:= 0 andalso has_online_or_flat_cpu(Raw) of
                                true ->
                                    decode_riscv_microarch(
                                        Arch,
                                        undefined,
                                        opt_pos_int(maps:get(riscv_mvendorid, Raw, undefined)),
                                        opt_pos_int(maps:get(riscv_marchid, Raw, undefined))
                                    );
                                false ->
                                    undefined
                            end
                    end
            end
    end.

%% Pure byte-level DT string sanitizer matching C read_file_dt_str(..., 256):
%% cap to 255 bytes, stop at the first NUL byte, trim ASCII whitespace only,
%% and enforce valid UTF-8 so normalized snapshots remain JSON-encodable.
-spec clean_dt_string(term()) -> binary() | undefined.
clean_dt_string(Bin) when is_binary(Bin), byte_size(Bin) > 0 ->
    Capped =
        case byte_size(Bin) > 255 of
            true -> binary:part(Bin, 0, 255);
            false -> Bin
        end,
    Head =
        case binary:split(Capped, <<0>>) of
            [H | _] -> H;
            _ -> Capped
        end,
    sanitize_dt_utf8(trim_ascii_ws(Head));
clean_dt_string(_) ->
    undefined.

sanitize_dt_utf8(<<>>) ->
    undefined;
sanitize_dt_utf8(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Valid when is_binary(Valid), byte_size(Valid) > 0 ->
            Valid;
        {incomplete, Prefix, _Rest} when is_binary(Prefix) ->
            case trim_ascii_ws(Prefix) of
                <<>> -> undefined;
                Clean -> Clean
            end;
        _ ->
            undefined
    end.

sanitize_utf8_bin(Bin) when is_binary(Bin), byte_size(Bin) > 0 ->
    case trim_ascii_ws(Bin) of
        <<>> ->
            undefined;
        Trimmed ->
            case unicode:characters_to_binary(Trimmed, utf8, utf8) of
                Valid when is_binary(Valid), byte_size(Valid) > 0 -> Valid;
                _ -> undefined
            end
    end;
sanitize_utf8_bin(_) ->
    undefined.

ascii_lowercase(Bin) when is_binary(Bin) ->
    << <<(case C >= $A andalso C =< $Z of true -> C + 32; false -> C end)>> || <<C>> <= Bin >>.

trim_ascii_ws(Bin) ->
    trim_ascii_ws_right(trim_ascii_ws_left(Bin)).

trim_ascii_ws_left(<<C, Rest/binary>>) when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n ->
    trim_ascii_ws_left(Rest);
trim_ascii_ws_left(Bin) ->
    Bin.

trim_ascii_ws_right(<<>>) ->
    <<>>;
trim_ascii_ws_right(Bin) ->
    Size = byte_size(Bin),
    case binary:at(Bin, Size - 1) of
        C when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n ->
            trim_ascii_ws_right(binary:part(Bin, 0, Size - 1));
        _ ->
            Bin
    end.

build_memory(Raw, Arch) ->
    PageSize = maps:get(page_size, Raw, undefined),
    LineSize = first_defined([
        opt_pos_int(maps:get(cache_line_size, Raw, undefined)),
        infer_cache_line_from_linux_cpus(maps:get(linux_cpus, Raw, [])),
        opt_pos_int(maps:get(auxv_cache_line_size, Raw, undefined))
    ]),
    MemModel =
        case Arch of
            x86_64 -> tso;
            x86 -> tso;
            aarch64 -> weak;
            arm -> weak;
            riscv64 -> weak;
            riscv32 -> weak;
            _ -> undefined
        end,
    #{
        page_size => PageSize,
        cache_line_size => LineSize,
        memory_model => MemModel
    }.

infer_cache_line_from_linux_cpus(Cpus) ->
    Sorted = lists:sort(fun(A, B) -> maps:get(id, A, 0) =< maps:get(id, B, 0) end, Cpus),
    Candidates =
        case [C || C <- Sorted, maps:get(online, C, true)] of
            [] -> Sorted;
            Online -> Online
        end,
    find_first_cache_line(Candidates).

find_first_cache_line([]) ->
    undefined;
find_first_cache_line([Cpu | Rest]) ->
    Caches = maps:get(caches, Cpu, []),
    case [L || #{line_size_bytes := L} <- Caches, is_integer(L), L > 0] of
        [First | _] -> First;
        [] -> find_first_cache_line(Rest)
    end.

%% ---------------- ISA Normalization ----------------

build_isa(Raw, ProcInfo, Arch, Endian) ->
    {StdFeats, VendorExts, AllowProfile} = extract_isa_features(Raw, ProcInfo, Arch),
    Profile =
        case AllowProfile of
            true -> infer_isa_profile(Arch, Endian, StdFeats);
            false -> undefined
        end,
    Base0 = #{
        profile => Profile,
        features => StdFeats,
        vendor_extensions => VendorExts
    },
    Base1 =
        case Arch of
            x86_64 ->
                %% Always derive x86_64 vector width from the final cross-core intersected
                %% feature set so vlen_bits never contradicts features.
                case infer_vlen_bits(x86_64, StdFeats) of
                    undefined -> Base0;
                    V2 -> Base0#{vlen_bits => V2}
                end;
            _ ->
                case maps:get(vlen_bits, Raw, undefined) of
                    V when is_integer(V), V > 0 -> Base0#{vlen_bits => V};
                    _ ->
                        case infer_vlen_bits(Arch, StdFeats) of
                            undefined -> Base0;
                            V2 -> Base0#{vlen_bits => V2}
                        end
                end
        end,
    Base2 =
        case {Arch, maps:get(sme_svl_bits, Raw, undefined)} of
            {aarch64, S} when is_integer(S), S > 0 ->
                Base1#{sme_svl_bits => S};
            _ ->
                Base1
        end,
    case {Arch, maps:get(cntfrq_hz, Raw, undefined)} of
        {aarch64, F} when is_integer(F), F > 0 ->
            Base2#{cntfrq_hz => F};
        _ ->
            Base2
    end.

extract_isa_features(Raw, ProcInfo, aarch64) ->
    RawList = [normalize_arm_feat(F) || F <- maps:get(isa_features, Raw, [])],
    HwcapFeats = decode_linux_arm64_hwcap(
        maps:get(linux_hwcap, Raw, 0),
        maps:get(linux_hwcap2, Raw, 0)
    ),
    ProcFeats = [normalize_arm_feat(F) || F <- maps:get(common_features, ProcInfo, [])],
    All = lists:usort([F || F <- RawList ++ HwcapFeats ++ ProcFeats, F =/= undefined]),
    VExt = lists:usort(maps:get(vendor_extensions, Raw, [])),
    {All, VExt, true};
extract_isa_features(Raw, ProcInfo, x86_64) ->
    RawList = [F || F <- [normalize_x86_feat(X) || X <- maps:get(isa_features, Raw, [])], F =/= undefined],
    ProcFeats = [F || F <- [normalize_x86_feat(X) || X <- maps:get(common_features, ProcInfo, [])], F =/= undefined],
    All =
        case {RawList, ProcFeats} of
            {[], _} ->
                lists:usort(ProcFeats);
            {_, []} ->
                lists:usort(RawList);
            _ ->
                %% Intersect CPUID+XGETBV with /proc/cpuinfo cross-core common flags
                %% so hybrid CPUs expose only OS-enabled features supported by all cores.
                ProcSet = sets:from_list(ProcFeats),
                lists:usort([F || F <- RawList, sets:is_element(F, ProcSet)])
        end,
    VExt = lists:usort(maps:get(vendor_extensions, Raw, [])),
    {All, VExt, true};
extract_isa_features(Raw, ProcInfo, Arch) when Arch =:= riscv64; Arch =:= riscv32 ->
    IsaStrs = select_online_riscv_isas(Raw, ProcInfo),
    HwprobeList =
        case maps:get(riscv_hwprobe_features, Raw, []) of
            L when is_list(L) ->
                case is_proper_list(L) of
                    true -> L;
                    false -> []
                end;
            _ ->
                []
        end,
    HwprobeHasSupm = lists:any(
        fun(X) -> normalize_riscv_feat(X) =:= supm end,
        HwprobeList
    ),
    %% SYS_riscv_hwprobe IMA_EXT_0 is authoritative for userspace pointer masking
    %% (RISCV_HWPROBE_EXT_SUPM requires CONFIG_RISCV_ISA_SUPM=y and 64-bit).
    AuthoritativeExt0 =
        maps:get(riscv_hwprobe_ima_ext_0, Raw, false) =:= true orelse
            (HwprobeList =/= [] andalso maps:get(riscv_hwprobe_ima_ext_0, Raw, undefined) =/= false),
    {Std0, Vend, AllowProfile} =
        case IsaStrs of
            [] ->
                HwprobeFeats0 = filter_riscv_arch_feats(
                    Arch,
                    lists:flatmap(
                        fun(X) -> expand_riscv_feat(normalize_riscv_feat(X)) end,
                        HwprobeList
                    )
                ),
                HwprobeFeats1 =
                    case maps:get(riscv_hwprobe_ima_ext_0, Raw, undefined) of
                        false -> [F || F <- HwprobeFeats0, F =/= supm];
                        _ -> HwprobeFeats0
                    end,
                HwprobeGated = gate_riscv_vector(lists:usort(HwprobeFeats1), Raw),
                HwcapFeats = gate_riscv_vector(
                    lists:usort(decode_linux_riscv_hwcap(maps:get(linux_hwcap, Raw, 0))),
                    Raw
                ),
                %% Suppress profile inference unless hwprobe contributed at least one
                %% surviving extension beyond AT_HWCAP (or AT_HWCAP was absent).
                Allow = (HwprobeGated -- HwcapFeats) =/= [],
                {lists:usort(HwprobeGated ++ HwcapFeats), [], Allow};
            _ ->
                Parsed = [parse_riscv_isa(S) || S <- IsaStrs],
                StdLists = [S || {S, _} <- Parsed],
                VendLists = [V || {_, V} <- Parsed],
                CommonStd = intersect_lists(StdLists),
                StdWithSupm =
                    case {AuthoritativeExt0, HwprobeHasSupm} of
                        {true, true} ->
                            [supm | CommonStd];
                        {true, false} ->
                            [F || F <- CommonStd, F =/= supm];
                        {false, _} ->
                            CommonStd
                    end,
                {StdWithSupm, intersect_lists(VendLists), true}
        end,
    StdArch = filter_riscv_arch_feats(Arch, Std0),
    Std = gate_riscv_vector(lists:usort(StdArch), Raw),
    VExt = lists:usort(Vend ++ maps:get(vendor_extensions, Raw, [])),
    {Std, VExt, AllowProfile};
extract_isa_features(Raw, _ProcInfo, _Other) ->
    {[], lists:usort(maps:get(vendor_extensions, Raw, [])), true}.

is_proper_list([]) ->
    true;
is_proper_list([_ | T]) ->
    is_proper_list(T);
is_proper_list(_) ->
    false.

%% Smnpm/Ssnpm/Supm (and Linux CONFIG_RISCV_ISA_SUPM) are RV64-only;
%% Zcf/Zilsd/Zclsd are RV32-only per ratified RISC-V specs and Linux cpufeature.c.
filter_riscv_arch_feats(riscv64, Feats) ->
    [F || F <- Feats, not is_riscv32_only_feat(F)];
filter_riscv_arch_feats(riscv32, Feats) ->
    [F || F <- Feats, F =/= supm].

is_riscv32_only_feat(zcf) -> true;
is_riscv32_only_feat(zilsd) -> true;
is_riscv32_only_feat(zclsd) -> true;
is_riscv32_only_feat(_) -> false.

normalize_arm_feat(F) when is_atom(F) -> F;
normalize_arm_feat(Bin) when is_binary(Bin) ->
    case string:lowercase(binary_to_list(Bin)) of
        "asimd" -> neon;
        "neon" -> neon;
        "asimdhp" -> fp16;
        "fphp" -> fp16;
        "fp16" -> fp16;
        "asimddp" -> dotprod;
        "dotprod" -> dotprod;
        "atomics" -> lse;
        "lse" -> lse;
        "uscat" -> lse2;
        "lse2" -> lse2;
        "bf16" -> bf16;
        "ebf16" -> ebf16;
        "i8mm" -> i8mm;
        "asimdfhm" -> fhm;
        "fhm" -> fhm;
        "fcma" -> fcma;
        "jscvt" -> jscvt;
        "lrcpc" -> rcpc;
        "rcpc" -> rcpc;
        "ilrcpc" -> rcpc2;
        "rcpc2" -> rcpc2;
        "crc32" -> crc32;
        "aes" -> aes;
        "pmull" -> pmull;
        "sha1" -> sha1;
        "sha2" -> sha2;
        "sha256" -> sha2;
        "sha3" -> sha3;
        "sha512" -> sha512;
        "sm3" -> sm3;
        "sm4" -> sm4;
        "sve" -> sve;
        "sve2" -> sve2;
        "sve2p1" -> sve2p1;
        "sve2p2" -> sve2p2;
        "sveaes" -> sve_aes;
        "sve_aes" -> sve_aes;
        "svepmull" -> sve_pmull;
        "sve_pmull" -> sve_pmull;
        "svebitperm" -> sve_bitperm;
        "sve_bitperm" -> sve_bitperm;
        "svesha3" -> sve_sha3;
        "sve_sha3" -> sve_sha3;
        "svesm4" -> sve_sm4;
        "sve_sm4" -> sve_sm4;
        "svebf16" -> sve_bf16;
        "sve_bf16" -> sve_bf16;
        "sveebf16" -> sve_ebf16;
        "sve_ebf16" -> sve_ebf16;
        "sveb16b16" -> sve_b16b16;
        "sve_b16b16" -> sve_b16b16;
        "svei8mm" -> sve_i8mm;
        "sve_i8mm" -> sve_i8mm;
        "svef16mm" -> sve_f16mm;
        "sve_f16mm" -> sve_f16mm;
        "svef32mm" -> f32mm;
        "svef64mm" -> f64mm;
        "f32mm" -> f32mm;
        "f64mm" -> f64mm;
        "sme" -> sme;
        "sme2" -> sme2;
        "sme2p1" -> sme2p1;
        "sme2p2" -> sme2p2;
        "smefa64" -> sme_fa64;
        "sme_fa64" -> sme_fa64;
        "smef64f64" -> sme_f64f64;
        "sme_f64f64" -> sme_f64f64;
        "smei16i64" -> sme_i16i64;
        "sme_i16i64" -> sme_i16i64;
        "smei8i32" -> sme_i8i32;
        "sme_i8i32" -> sme_i8i32;
        "smei16i32" -> sme_i16i32;
        "sme_i16i32" -> sme_i16i32;
        "smebi32i32" -> sme_bi32i32;
        "sme_bi32i32" -> sme_bi32i32;
        "smef16f32" -> sme_f16f32;
        "sme_f16f32" -> sme_f16f32;
        "smeb16f32" -> sme_b16f32;
        "sme_b16f32" -> sme_b16f32;
        "smef32f32" -> sme_f32f32;
        "sme_f32f32" -> sme_f32f32;
        "smef16f16" -> sme_f16f16;
        "sme_f16f16" -> sme_f16f16;
        "smeb16b16" -> sme_b16b16;
        "sme_b16b16" -> sme_b16b16;
        "smef8f16" -> sme_f8f16;
        "sme_f8f16" -> sme_f8f16;
        "smef8f32" -> sme_f8f32;
        "sme_f8f32" -> sme_f8f32;
        "smelutv2" -> sme_lutv2;
        "sme_lutv2" -> sme_lutv2;
        "smesf8fma" -> sme_sf8fma;
        "sme_sf8fma" -> sme_sf8fma;
        "smesf8dp4" -> sme_sf8dp4;
        "sme_sf8dp4" -> sme_sf8dp4;
        "smesf8dp2" -> sme_sf8dp2;
        "sme_sf8dp2" -> sme_sf8dp2;
        "fp8" -> fp8;
        "fpmr" -> fpmr;
        "lut" -> lut;
        "faminmax" -> faminmax;
        "f8cvt" -> f8cvt;
        "f8fma" -> f8fma;
        "f8dp4" -> f8dp4;
        "f8dp2" -> f8dp2;
        "f8e4m3" -> f8e4m3;
        "f8e5m2" -> f8e5m2;
        "f8mm8" -> f8mm8;
        "f8mm4" -> f8mm4;
        "asimdrdm" -> rdm;
        "rdm" -> rdm;
        "dcpop" -> dpb;
        "dpb" -> dpb;
        "dcpodp" -> dpb2;
        "dpb2" -> dpb2;
        "afp" -> afp;
        "rpres" -> rpres;
        "cssc" -> cssc;
        "hbc" -> hbc;
        "mops" -> mops;
        "wfxt" -> wfxt;
        "lrcpc3" -> rcpc3;
        "rcpc3" -> rcpc3;
        "lse128" -> lse128;
        "rng" -> rng;
        "bti" -> bti;
        "paca" -> paca;
        "pacg" -> pacg;
        "pauth2" -> pauth2;
        "fpac" -> fpac;
        "mte" -> mte;
        "mte2" -> mte2;
        "mte3" -> mte3;
        "mte4" -> mte4;
        "dit" -> dit;
        "sb" -> sb;
        "ssbs" -> ssbs;
        "flagm" -> flagm;
        "flagm2" -> flagm2;
        "frint" -> frintts;
        "frintts" -> frintts;
        _ -> undefined
    end;
normalize_arm_feat(_) -> undefined.

decode_linux_arm64_hwcap(Hw1, Hw2) ->
    %% Verified against Linux kernel UAPI arch/arm64/include/uapi/asm/hwcap.h
    Bits1 = [
        {1, neon},
        {3, aes},
        {4, pmull},
        {5, sha1},
        {6, sha2},
        {7, crc32},
        {8, lse},
        {9, fp16},
        {10, fp16},
        {12, rdm},
        {13, jscvt},
        {14, fcma},
        {15, rcpc},
        {16, dpb},
        {17, sha3},
        {18, sm3},
        {19, sm4},
        {20, dotprod},
        {21, sha512},
        {22, sve},
        {23, fhm},
        {24, dit},
        {25, lse2},
        {26, rcpc2},
        {27, flagm},
        {28, ssbs},
        {29, sb},
        {30, paca},
        {31, pacg},
        {35, f8mm8},
        {36, f8mm4},
        {37, sve_f16mm},
        {41, sve2p2},
        {42, sme2p2}
    ],
    Bits2 = [
        {0, dpb2},
        {1, sve2},
        {2, sve_aes},
        {3, sve_pmull},
        {4, sve_bitperm},
        {5, sve_sha3},
        {6, sve_sm4},
        {7, flagm2},
        {8, frintts},
        {9, sve_i8mm},
        {10, f32mm},
        {11, f64mm},
        {12, sve_bf16},
        {13, i8mm},
        {14, bf16},
        {16, rng},
        {17, bti},
        {18, mte},
        {20, afp},
        {21, rpres},
        {22, mte3},
        {23, sme},
        {24, sme_i16i64},
        {25, sme_f64f64},
        {26, sme_i8i32},
        {27, sme_f16f32},
        {28, sme_b16f32},
        {29, sme_f32f32},
        {30, sme_fa64},
        {31, wfxt},
        {32, ebf16},
        {33, sve_ebf16},
        {34, cssc},
        {36, sve2p1},
        {37, sme2},
        {38, sme2p1},
        {39, sme_i16i32},
        {40, sme_bi32i32},
        {41, sme_b16b16},
        {42, sme_f16f16},
        {43, mops},
        {44, hbc},
        {45, sve_b16b16},
        {46, rcpc3},
        {47, lse128},
        {48, fpmr},
        {49, lut},
        {50, faminmax},
        {51, f8cvt},
        {52, f8fma},
        {53, f8dp4},
        {54, f8dp2},
        {55, f8e4m3},
        {56, f8e5m2},
        {57, sme_lutv2},
        {58, sme_f8f16},
        {59, sme_f8f32},
        {60, sme_sf8fma},
        {61, sme_sf8dp4},
        {62, sme_sf8dp2}
    ],
    F1 = [Name || {Bit, Name} <- Bits1, (Hw1 band (1 bsl Bit)) =/= 0],
    F2 = [Name || {Bit, Name} <- Bits2, (Hw2 band (1 bsl Bit)) =/= 0],
    F1 ++ F2.

normalize_x86_feat(F) when is_atom(F) -> F;
normalize_x86_feat(Bin) when is_binary(Bin) ->
    case string:lowercase(binary_to_list(Bin)) of
        "sse" -> sse;
        "sse2" -> sse2;
        "sse3" -> sse3;
        "pni" -> sse3;
        "ssse3" -> ssse3;
        "sse4_1" -> sse4_1;
        "sse4.1" -> sse4_1;
        "sse4_2" -> sse4_2;
        "sse4.2" -> sse4_2;
        "cx16" -> cx16;
        "cmpxchg16b" -> cx16;
        "lahf" -> lahf_lm;
        "lahf_lm" -> lahf_lm;
        "movbe" -> movbe;
        "xsave" -> xsave;
        "osxsave" -> xsave;
        "popcnt" -> popcnt;
        "pclmulqdq" -> pclmulqdq;
        "aes" -> aes;
        "avx" -> avx;
        "avx1.0" -> avx;
        "avx2" -> avx2;
        "fma" -> fma;
        "f16c" -> f16c;
        "bmi1" -> bmi1;
        "bmi2" -> bmi2;
        "lzcnt" -> lzcnt;
        "abm" -> lzcnt;
        "adx" -> adx;
        "sha" -> sha;
        "sha_ni" -> sha;
        "rdrand" -> rdrand;
        "rdseed" -> rdseed;
        "avx512f" -> avx512f;
        "avx512dq" -> avx512dq;
        "avx512_ifma" -> avx512_ifma;
        "avx512ifma" -> avx512_ifma;
        "avx512cd" -> avx512cd;
        "avx512bw" -> avx512bw;
        "avx512vl" -> avx512vl;
        "avx512_vbmi" -> avx512_vbmi;
        "avx512vbmi" -> avx512_vbmi;
        "avx512_vbmi2" -> avx512_vbmi2;
        "avx512vbmi2" -> avx512_vbmi2;
        "gfni" -> gfni;
        "vaes" -> vaes;
        "vpclmulqdq" -> vpclmulqdq;
        "avx512_vnni" -> avx512_vnni;
        "avx512vnni" -> avx512_vnni;
        "avx512_bitalg" -> avx512_bitalg;
        "avx512bitalg" -> avx512_bitalg;
        "avx512_vpopcntdq" -> avx512_vpopcntdq;
        "avx512vpopcntdq" -> avx512_vpopcntdq;
        "avx512_bf16" -> avx512_bf16;
        "avx512bf16" -> avx512_bf16;
        "avx512_fp16" -> avx512_fp16;
        "avx512fp16" -> avx512_fp16;
        "avx_vnni" -> avx_vnni;
        "avxvnni" -> avx_vnni;
        "avx_ifma" -> avx_ifma;
        "avxifma" -> avx_ifma;
        "sha512" -> sha512;
        "sm3" -> sm3;
        "sm4" -> sm4;
        "avx10" -> avx10;
        "amx_tile" -> amx_tile;
        "amx_bf16" -> amx_bf16;
        "amx_int8" -> amx_int8;
        "amx_fp16" -> amx_fp16;
        _ -> undefined
    end;
normalize_x86_feat(_) -> undefined.

select_online_riscv_isas(Raw, ProcInfo) ->
    case maps:get(linux_cpus, Raw, []) of
        [] ->
            maps:get(riscv_isas, ProcInfo, []);
        LinuxCpus ->
            PerCpu = maps:get(per_cpu, ProcInfo, #{}),
            OnlineIds = lists:usort([
                maps:get(id, C)
                || C <- LinuxCpus,
                   maps:get(online, C, true)
            ]),
            case OnlineIds of
                [] ->
                    [];
                _ ->
                    OnlinePerCpuIsas = [
                        Isa
                        || Id <- OnlineIds,
                           PInfo <- [maps:get(Id, PerCpu, #{})],
                           Isa <- [maps:get(riscv_isa, PInfo, undefined)],
                           is_binary(Isa), byte_size(Isa) > 0
                    ],
                    %% Only trust per-CPU /proc/cpuinfo ISAs when every online CPU is covered;
                    %% otherwise fall back cleanly to hwprobe/AT_HWCAP so missing online CPUs
                    %% are never silently dropped and offline CPU blocks never leak in.
                    case length(OnlinePerCpuIsas) =:= length(OnlineIds) of
                        true -> OnlinePerCpuIsas;
                        false -> []
                    end
            end
    end.

gate_riscv_vector(Feats, Raw) ->
    case maps:get(linux_hwcap, Raw, undefined) of
        Hwcap when is_integer(Hwcap), Hwcap >= 0 ->
            %% Linux riscv_get_elf_hwcap() sets COMPAT_HWCAP_ISA_V (bit 21) at execve()
            %% only when full V is supported and allowed for the process. When bit 21 is
            %% clear (including hwcap = 0 or zve*-only cores where Linux exposes no
            %% process-wide vector policy query), fail closed by stripping standard
            %% v1_0 and zv*/zve* features so cached snapshots never advertise trapping
            %% standard RVV instructions (vendor extensions stay in vendor_extensions).
            case (Hwcap band (1 bsl 21)) =:= 0 of
                true -> [F || F <- Feats, not is_riscv_vector_feat(F)];
                false -> Feats
            end;
        _ ->
            Feats
    end.

is_riscv_vector_feat(v1_0) ->
    true;
is_riscv_vector_feat(F) when is_atom(F) ->
    case atom_to_binary(F, utf8) of
        <<"zv", _/binary>> -> true;
        _ -> false
    end;
is_riscv_vector_feat(_) ->
    false.

expand_riscv_feat(rvb) -> [rvb, zba, zbb, zbs];
expand_riscv_feat(undefined) -> [];
expand_riscv_feat(F) -> [F].

decode_linux_riscv_hwcap(Hw) when is_integer(Hw), Hw > 0 ->
    %% Verified against Linux kernel UAPI arch/riscv/include/uapi/asm/hwcap.h
    %% where each COMPAT_HWCAP_ISA_* bit sits at (letter - 'A').
    Bits = [
        {0, [rva]},
        {1, [rvb, zba, zbb, zbs]},
        {2, [rvc]},
        {3, [rvd]},
        {5, [rvf]},
        {8, [rvi]},
        {12, [rvm]},
        {21, [v1_0]}
    ],
    lists:flatmap(
        fun({Bit, Feats}) ->
            case (Hw band (1 bsl Bit)) =/= 0 of
                true -> Feats;
                false -> []
            end
        end,
        Bits
    );
decode_linux_riscv_hwcap(_) ->
    [].

normalize_riscv_feat(F) when is_atom(F) ->
    normalize_riscv_feat(atom_to_binary(F, utf8));
normalize_riscv_feat(Bin) when is_binary(Bin) ->
    case binary_to_list(ascii_lowercase(Bin)) of
        "rvi" -> rvi;
        "rvm" -> rvm;
        "rva" -> rva;
        "rvf" -> rvf;
        "rvd" -> rvd;
        "rvc" -> rvc;
        "rvb" -> rvb;
        "rvh" -> rvh;
        "v1_0" -> v1_0;
        "v" -> v1_0;
        Other -> normalize_riscv_multi_ext(Other)
    end;
normalize_riscv_feat(_) ->
    undefined.

%% Do not infer userspace pointer masking (supm) from hardware _ssnpm/_smnpm
%% tokens in /proc/cpuinfo because Linux gates userspace pointer masking on
%% CONFIG_RISCV_ISA_SUPM (and S-mode !MMU prints mmu: none without M-mode
%% smnpm aliasing). Require authoritative SYS_riscv_hwprobe EXT_SUPM or an
%% explicit supm token instead.
normalize_riscv_multi_ext("supm") -> supm;
normalize_riscv_multi_ext("za64rs") -> za64rs;
normalize_riscv_multi_ext("zaamo") -> zaamo;
normalize_riscv_multi_ext("zabha") -> zabha;
normalize_riscv_multi_ext("zacas") -> zacas;
normalize_riscv_multi_ext("zalasr") -> zalasr;
normalize_riscv_multi_ext("zalrsc") -> zalrsc;
normalize_riscv_multi_ext("zawrs") -> zawrs;
normalize_riscv_multi_ext("zba") -> zba;
normalize_riscv_multi_ext("zbb") -> zbb;
normalize_riscv_multi_ext("zbc") -> zbc;
normalize_riscv_multi_ext("zbkb") -> zbkb;
normalize_riscv_multi_ext("zbkc") -> zbkc;
normalize_riscv_multi_ext("zbkx") -> zbkx;
normalize_riscv_multi_ext("zbs") -> zbs;
normalize_riscv_multi_ext("zca") -> zca;
normalize_riscv_multi_ext("zcb") -> zcb;
normalize_riscv_multi_ext("zcd") -> zcd;
normalize_riscv_multi_ext("zcf") -> zcf;
normalize_riscv_multi_ext("zclsd") -> zclsd;
normalize_riscv_multi_ext("zcmop") -> zcmop;
normalize_riscv_multi_ext("zfa") -> zfa;
normalize_riscv_multi_ext("zfbfmin") -> zfbfmin;
normalize_riscv_multi_ext("zfh") -> zfh;
normalize_riscv_multi_ext("zfhmin") -> zfhmin;
normalize_riscv_multi_ext("zic64b") -> zic64b;
normalize_riscv_multi_ext("zicbom") -> zicbom;
normalize_riscv_multi_ext("zicbop") -> zicbop;
normalize_riscv_multi_ext("zicboz") -> zicboz;
normalize_riscv_multi_ext("ziccamoa") -> ziccamoa;
normalize_riscv_multi_ext("ziccif") -> ziccif;
normalize_riscv_multi_ext("zicclsm") -> zicclsm;
normalize_riscv_multi_ext("ziccrse") -> ziccrse;
normalize_riscv_multi_ext("zicfilp") -> zicfilp;
normalize_riscv_multi_ext("zicfiss") -> zicfiss;
normalize_riscv_multi_ext("zicntr") -> zicntr;
normalize_riscv_multi_ext("zicond") -> zicond;
normalize_riscv_multi_ext("zicsr") -> zicsr;
normalize_riscv_multi_ext("zifencei") -> zifencei;
normalize_riscv_multi_ext("zihintntl") -> zihintntl;
normalize_riscv_multi_ext("zihintpause") -> zihintpause;
normalize_riscv_multi_ext("zihpm") -> zihpm;
normalize_riscv_multi_ext("zilsd") -> zilsd;
normalize_riscv_multi_ext("zimop") -> zimop;
normalize_riscv_multi_ext("zk") -> zk;
normalize_riscv_multi_ext("zkn") -> zkn;
normalize_riscv_multi_ext("zknd") -> zknd;
normalize_riscv_multi_ext("zkne") -> zkne;
normalize_riscv_multi_ext("zknh") -> zknh;
normalize_riscv_multi_ext("zkr") -> zkr;
normalize_riscv_multi_ext("zks") -> zks;
normalize_riscv_multi_ext("zksed") -> zksed;
normalize_riscv_multi_ext("zksh") -> zksh;
normalize_riscv_multi_ext("zkt") -> zkt;
normalize_riscv_multi_ext("ztso") -> ztso;
normalize_riscv_multi_ext("zvbb") -> zvbb;
normalize_riscv_multi_ext("zvbc") -> zvbc;
normalize_riscv_multi_ext("zve32f") -> zve32f;
normalize_riscv_multi_ext("zve32x") -> zve32x;
normalize_riscv_multi_ext("zve64d") -> zve64d;
normalize_riscv_multi_ext("zve64f") -> zve64f;
normalize_riscv_multi_ext("zve64x") -> zve64x;
normalize_riscv_multi_ext("zvfbfmin") -> zvfbfmin;
normalize_riscv_multi_ext("zvfbfwma") -> zvfbfwma;
normalize_riscv_multi_ext("zvfh") -> zvfh;
normalize_riscv_multi_ext("zvfhmin") -> zvfhmin;
normalize_riscv_multi_ext("zvkb") -> zvkb;
normalize_riscv_multi_ext("zvkg") -> zvkg;
normalize_riscv_multi_ext("zvkn") -> zvkn;
normalize_riscv_multi_ext("zvknc") -> zvknc;
normalize_riscv_multi_ext("zvkned") -> zvkned;
normalize_riscv_multi_ext("zvkng") -> zvkng;
normalize_riscv_multi_ext("zvknha") -> zvknha;
normalize_riscv_multi_ext("zvknhb") -> zvknhb;
normalize_riscv_multi_ext("zvks") -> zvks;
normalize_riscv_multi_ext("zvksc") -> zvksc;
normalize_riscv_multi_ext("zvksed") -> zvksed;
normalize_riscv_multi_ext("zvksg") -> zvksg;
normalize_riscv_multi_ext("zvksh") -> zvksh;
normalize_riscv_multi_ext("zvkt") -> zvkt;
normalize_riscv_multi_ext(_) -> undefined.

parse_riscv_isa(<<>>) ->
    {[], []};
parse_riscv_isa(Bin) when is_binary(Bin) ->
    LowerBin = ascii_lowercase(Bin),
    RestBin =
        case LowerBin of
            <<"rv64", R/binary>> -> R;
            <<"rv32", R/binary>> -> R;
            R -> R
        end,
    Tokens = binary:split(RestBin, <<"_">>, [global, trim_all]),
    {BaseBin, MultiExt} =
        case Tokens of
            [First | More] -> {First, More};
            [] -> {<<>>, []}
        end,
    BaseStd = lists:flatmap(
        fun(C) ->
            case C of
                $i -> [rvi];
                $m -> [rvm];
                $a -> [rva];
                $f -> [rvf];
                $d -> [rvd];
                $c -> [rvc];
                $v -> [v1_0];
                $b -> [rvb, zba, zbb, zbs];
                $h -> [rvh];
                _ -> []
            end
        end,
        binary_to_list(BaseBin)
    ),
    {StdMore, VendMore} = lists:foldl(
        fun(TokBin, {SAcc, VAcc}) ->
            case TokBin of
                <<"x", _/binary>> ->
                    case sanitize_utf8_bin(TokBin) of
                        undefined ->
                            {SAcc, VAcc};
                        CleanTok ->
                            Vend =
                                case CleanTok of
                                    <<"xtheadvector">> -> <<"thead.vector071">>;
                                    <<"xthead", _/binary>> -> <<"thead.", CleanTok/binary>>;
                                    <<"xsmt", _/binary>> -> <<"spacemit.", CleanTok/binary>>;
                                    <<"xsfv", _/binary>> -> <<"sifive.", CleanTok/binary>>;
                                    _ -> CleanTok
                                end,
                            {SAcc, [Vend | VAcc]}
                    end;
                _ ->
                    case normalize_riscv_multi_ext(binary_to_list(TokBin)) of
                        undefined -> {SAcc, VAcc};
                        Feat -> {[Feat | SAcc], VAcc}
                    end
            end
        end,
        {[], []},
        MultiExt
    ),
    {BaseStd ++ StdMore, VendMore}.

infer_isa_profile(aarch64, _Endian, Feats) ->
    %% Cumulative checks ordered highest-first so SVE2+SME2 CPUs resolve to armv9.2-a.
    match_feature_rules(Feats, [
        {[neon, lse, fp16, dotprod, bf16, i8mm, sme2], <<"armv9.2-a">>},
        {[neon, lse, fp16, dotprod, bf16, i8mm, bti, sve2], <<"armv9.0-a">>},
        {[neon, lse, fp16, dotprod, bf16, i8mm], <<"armv8.6-a">>},
        {[neon, lse, fp16, dotprod, fhm], <<"armv8.4-a">>},
        {[neon, lse, fp16], <<"armv8.2-a">>},
        {[neon], <<"armv8.0-a">>}
    ]);
infer_isa_profile(x86_64, _Endian, Feats) ->
    %% Cumulative x86-64 psABI levels.
    V1 = [sse, sse2],
    V2 = V1 ++ [cx16, lahf_lm, popcnt, sse3, ssse3, sse4_1, sse4_2],
    V3 = V2 ++ [avx, avx2, bmi1, bmi2, f16c, fma, lzcnt, movbe, xsave],
    V4 = V3 ++ [avx512f, avx512bw, avx512cd, avx512dq, avx512vl],
    match_feature_rules(Feats, [
        {V4, <<"x86-64-v4">>},
        {V3, <<"x86-64-v3">>},
        {V2, <<"x86-64-v2">>},
        {V1, <<"x86-64">>}
    ]);
infer_isa_profile(riscv64, little, Feats) ->
    %% Cumulative little-endian RV64U profiles (zicsr is implied by rvf and omitted by Linux hwprobe).
    Rva20 = [rvi, rvm, rva, rvf, rvd, rvc],
    Rva22 = Rva20 ++ [
        zba, zbb, zbs, zicntr, zihpm, zihintpause, zicbom, zicbop, zicboz,
        zfhmin, zkt, za64rs, zic64b, ziccamoa, ziccif, zicclsm, ziccrse
    ],
    Rva23 = Rva22 ++ [
        v1_0, zvbb, zvfhmin, zvkt, zicond, zfa, zcb, zihintntl, zimop, zcmop, zawrs, supm
    ],
    match_feature_rules(Feats, [
        {Rva23, <<"rva23u64">>},
        {Rva22, <<"rva22u64">>},
        {Rva20, <<"rva20u64">>}
    ]);
infer_isa_profile(_, _, _) ->
    undefined.

match_feature_rules(_Feats, []) ->
    undefined;
match_feature_rules(Feats, [{Req, Profile} | Rest]) ->
    case lists:all(fun(F) -> lists:member(F, Feats) end, Req) of
        true -> Profile;
        false -> match_feature_rules(Feats, Rest)
    end.

infer_vlen_bits(aarch64, Feats) ->
    %% Do not assume 128-bit vector width when SVE is present and its VL is unknown.
    case {lists:member(sve, Feats), lists:member(neon, Feats)} of
        {true, _} -> undefined;
        {false, true} -> 128;
        _ -> undefined
    end;
infer_vlen_bits(x86_64, Feats) ->
    match_feature_rules(Feats, [
        {[avx512f], 512},
        {[avx2], 256},
        {[avx], 256},
        {[sse2], 128}
    ]);
infer_vlen_bits(_, _) ->
    undefined.

%% ---------------- Topology Normalization ----------------

build_topology(Raw, _ProcInfo, macos, Arch, Memory) ->
    case maps:get(darwin_perf_levels, Raw, []) of
        [] ->
            build_beam_or_flat_topology(Raw);
        PerfRaw ->
            build_darwin_topology(Raw, PerfRaw, Arch, Memory)
    end;
build_topology(Raw, ProcInfo, linux, Arch, Memory) ->
    case maps:get(linux_cpus, Raw, []) of
        [] ->
            build_beam_or_flat_topology(Raw);
        LinuxCpus ->
            build_linux_topology(Raw, LinuxCpus, ProcInfo, Arch, Memory)
    end;
build_topology(Raw, _ProcInfo, _Os, _Arch, _Memory) ->
    build_beam_or_flat_topology(Raw).

%% ---- macOS Topology (sysctl perflevels + IOKit per-CPU clusters) ----

build_darwin_topology(Raw, PerfRaw0, _Arch, Memory) ->
    PerfRaw = lists:sort(fun(A, B) -> maps:get(index, A, 0) =< maps:get(index, B, 0) end, PerfRaw0),
    IokitCpus = lists:sort(
        fun(A, B) -> maps:get(id, A, 0) =< maps:get(id, B, 0) end,
        maps:get(darwin_iokit_cpus, Raw, [])
    ),
    TotalLogical = maps:get(logical_cpus, Raw, length(IokitCpus)),
    TotalPhys = maps:get(physical_cores, Raw, TotalLogical),
    Packages = max(1, maps:get(packages, Raw, 1)),
    LineBytes = maps:get(cache_line_size, Memory, 128),

    {Cpus, Clusters, PerfLevels, Caches0, ClockDomains} =
        case IokitCpus of
            [_ | _] ->
                reconcile_darwin_iokit(IokitCpus, PerfRaw, Raw, LineBytes);
            [] ->
                synthesize_darwin_from_perflevels(PerfRaw, Raw, LineBytes)
        end,
    Caches = maybe_append_darwin_l3(Caches0, Raw, Cpus, LineBytes),

    Dies = max(1, length(lists:usort([maps:get(die_id, C, 0) || C <- Cpus]))),
    AffinityIds = [maps:get(id, C) || C <- Cpus, maps:get(schedulable, C, true)],
    Topo = #{
        is_hybrid => length(PerfLevels) > 1,
        logical_cpus => max(TotalLogical, length(Cpus)),
        physical_cores => max(1, TotalPhys),
        packages => Packages,
        dies => Dies,
        perf_levels => PerfLevels,
        clusters => Clusters,
        caches => Caches,
        clock_domains => ClockDomains,
        numa_nodes => [],
        cpus => Cpus
    },
    {Topo, AffinityIds}.

reconcile_darwin_iokit(IokitCpus, PerfRaw, Raw, LineBytes) ->
    PmgrDomains = maps:get(darwin_pmgr_domains, Raw, []),
    FallbackFreq = darwin_global_freq(Raw),
    %% Group IOKit CPUs by {die_id, cluster_id, cluster_type}
    ClusterGroups0 = group_by(
        fun(C) ->
            {maps:get(die_id, C, 0), maps:get(cluster_id, C, 0), maps:get(cluster_type, C, <<"">>)}
        end,
        IokitCpus
    ),
    %% Map distinct cluster_types (e.g. "P" > "M" > "E") to sysctl perflevel ranks 0, 1, ...
    DistinctTypes = lists:usort([CT || {{_, _, CT}, _} <- ClusterGroups0]),
    SortedTypes = lists:sort(
        fun(A, B) -> darwin_cluster_type_priority(A) >= darwin_cluster_type_priority(B) end,
        DistinctTypes
    ),
    MaxRank = max(0, length(PerfRaw) - 1),
    TypeToRank = maps:from_list([
        {CT, min(Idx, MaxRank)}
        || {CT, Idx} <- lists:zip(SortedTypes, lists:seq(0, length(SortedTypes) - 1))
    ]),
    PerfByRank = maps:from_list(lists:zip(lists:seq(0, MaxRank), PerfRaw)),

    %% Build clusters sorted fastest-first by {perf_level_rank, die_id, raw_cluster_id}
    %% and assign dense cluster IDs 0..N-1.
    RawClusters = lists:map(
        fun({{DieId, ClId, CType}, Members}) ->
            Rank = maps:get(CType, TypeToRank, 0),
            CpuIds = lists:sort([maps:get(id, M) || M <- Members]),
            {Rank, DieId, ClId, CType, #{
                package_id => 0,
                die_id => DieId,
                perf_level_rank => Rank,
                cluster_type => empty_to_undef(CType),
                cpu_ids => CpuIds,
                shared_cache_ids => [],
                source => iokit
            }}
        end,
        ClusterGroups0
    ),
    SortedRaw = lists:sort(
        fun({R1, D1, C1, _, _}, {R2, D2, C2, _, _}) -> {R1, D1, C1} =< {R2, D2, C2} end,
        RawClusters
    ),
    {SortedClusters0, CpuToDenseCluster, ClockDomainsRev, CpuFreqMap, _TypeCounts} = lists:foldl(
        fun({_Rank, _DieId, RawClId, CType, Cl0}, {CAcc, MAcc, CdAcc, FreqAcc, TCnt}) ->
            DenseId = length(CAcc),
            TypeIdx = maps:get(CType, TCnt, 0),
            TCnt2 = TCnt#{CType => TypeIdx + 1},
            CpuIds = maps:get(cpu_ids, Cl0),
            {Cl1, CdAcc2, FreqAcc2} =
                case match_darwin_cluster_freq(RawClId, CType, TypeIdx, PmgrDomains, FallbackFreq) of
                    {MinK, MaxK} when MinK =/= undefined orelse MaxK =/= undefined ->
                        DomId = length(CdAcc),
                        Dom = #{
                            id => DomId,
                            cpu_ids => CpuIds,
                            min_freq_khz => MinK,
                            max_freq_khz => MaxK
                        },
                        FA2 = lists:foldl(
                            fun(CpuId, A) -> A#{CpuId => {MinK, MaxK, DomId}} end,
                            FreqAcc,
                            CpuIds
                        ),
                        {Cl0#{id => DenseId, clock_domain_id => DomId}, [Dom | CdAcc], FA2};
                    undefined ->
                        {Cl0#{id => DenseId}, CdAcc, FreqAcc}
                end,
            MAcc2 = lists:foldl(fun(CpuId, A) -> A#{CpuId => DenseId} end, MAcc, CpuIds),
            {CAcc ++ [Cl1], MAcc2, CdAcc2, FreqAcc2, TCnt2}
        end,
        {[], #{}, [], #{}, #{}},
        SortedRaw
    ),
    ClockDomains = lists:reverse(ClockDomainsRev),

    %% Build shared L2 caches per cluster using sysctl perflevel sizes
    {Caches, SortedClusters} = build_darwin_caches(SortedClusters0, PerfByRank, LineBytes),

    %% Build PerfLevels
    PerfLevels = lists:map(
        fun({Rank, PM}) ->
            Name = empty_to_undef(maps:get(name, PM, undefined)),
            TierCpuIds = lists:sort(lists:flatmap(
                fun(Cl) ->
                    case maps:get(perf_level_rank, Cl) of
                        Rank -> maps:get(cpu_ids, Cl);
                        _ -> []
                    end
                end,
                SortedClusters
            )),
            TierMaxFreq = max_defined([
                element(2, maps:get(CpuId, CpuFreqMap, {undefined, undefined, undefined}))
                || CpuId <- TierCpuIds
            ]),
            Role = classify_darwin_role(Name, Rank, length(PerfRaw)),
            #{
                rank => Rank,
                name => Name,
                role => Role,
                microarch => undefined,
                capacity => undefined,
                max_freq_khz => TierMaxFreq,
                physical_cores => maps:get(physical_cores, PM, length(TierCpuIds)),
                logical_cpus => maps:get(logical_cpus, PM, length(TierCpuIds)),
                cpu_ids => TierCpuIds,
                l1i_bytes => maps:get(l1i_bytes, PM, undefined),
                l1d_bytes => maps:get(l1d_bytes, PM, undefined),
                l2_bytes => maps:get(l2_bytes, PM, undefined),
                cpus_per_l2 => maps:get(cpus_per_l2, PM, undefined)
            }
        end,
        lists:zip(lists:seq(0, length(PerfRaw) - 1), PerfRaw)
    ),

    %% Normalize per-CPU entries
    Cpus = lists:map(
        fun(M) ->
            Id = maps:get(id, M),
            CType = maps:get(cluster_type, M, <<"">>),
            Rank = maps:get(CType, TypeToRank, 0),
            {MinK, MaxK, DomId} = maps:get(Id, CpuFreqMap, {undefined, undefined, undefined}),
            #{
                id => Id,
                online => maps:get(online, M, true),
                schedulable => maps:get(schedulable, M, true),
                package_id => 0,
                die_id => maps:get(die_id, M, 0),
                cluster_id => maps:get(Id, CpuToDenseCluster, 0),
                core_id => Id,
                numa_node => undefined,
                perf_level_rank => Rank,
                capacity => undefined,
                microarch => undefined,
                min_freq_khz => MinK,
                max_freq_khz => MaxK,
                clock_domain_id => DomId
            }
        end,
        IokitCpus
    ),
    {Cpus, SortedClusters, PerfLevels, Caches, ClockDomains}.

synthesize_darwin_from_perflevels(PerfRaw, Raw, LineBytes) ->
    FallbackFreq = darwin_global_freq(Raw),
    {CpusRev, ClsRev, PLevelsRev, CdRev, _NextCpu, _NextCl} = lists:foldl(
        fun({Rank, PM}, {CpuAcc, ClAcc, PlAcc, CdAcc, NextCpu, NextCl}) ->
            NLog = max(1, maps:get(logical_cpus, PM, maps:get(physical_cores, PM, 1))),
            NPhys = max(1, maps:get(physical_cores, PM, NLog)),
            CpusPerL2 = max(1, maps:get(cpus_per_l2, PM, NLog)),
            Name = empty_to_undef(maps:get(name, PM, undefined)),
            Role = classify_darwin_role(Name, Rank, length(PerfRaw)),
            Ids = lists:seq(NextCpu, NextCpu + NLog - 1),
            {MinK, MaxK, DomIdOpt, CdAcc2} =
                case FallbackFreq of
                    {FMin, FMax} when FMin =/= undefined orelse FMax =/= undefined ->
                        DomId = length(CdAcc),
                        Dom = #{
                            id => DomId,
                            cpu_ids => Ids,
                            min_freq_khz => FMin,
                            max_freq_khz => FMax
                        },
                        {FMin, FMax, DomId, [Dom | CdAcc]};
                    undefined ->
                        {undefined, undefined, undefined, CdAcc}
                end,
            Chunks = chunk_list(Ids, CpusPerL2),
            {NewCls, NextCl2} = lists:mapfoldl(
                fun(ChunkIds, ClId) ->
                    Cl = #{
                        id => ClId,
                        package_id => 0,
                        die_id => 0,
                        perf_level_rank => Rank,
                        cluster_type => undefined,
                        cpu_ids => ChunkIds,
                        shared_cache_ids => [],
                        clock_domain_id => DomIdOpt,
                        source => perf_level
                    },
                    {Cl, ClId + 1}
                end,
                NextCl,
                Chunks
            ),
            ThreadsPerCore =
                case NPhys > 0 andalso NLog > NPhys andalso (NLog rem NPhys) =:= 0 of
                    true -> NLog div NPhys;
                    false -> 1
                end,
            NewCpus = lists:flatmap(
                fun(Cl) ->
                    ClId = maps:get(id, Cl),
                    [
                        #{
                            id => Id,
                            online => true,
                            schedulable => true,
                            package_id => 0,
                            die_id => 0,
                            cluster_id => ClId,
                            core_id =>
                                case ThreadsPerCore > 1 of
                                    true -> NextCpu + ((Id - NextCpu) div ThreadsPerCore);
                                    false -> Id
                                end,
                            numa_node => undefined,
                            perf_level_rank => Rank,
                            capacity => undefined,
                            microarch => undefined,
                            min_freq_khz => MinK,
                            max_freq_khz => MaxK,
                            clock_domain_id => DomIdOpt
                        }
                        || Id <- maps:get(cpu_ids, Cl)
                    ]
                end,
                NewCls
            ),
            Pl = #{
                rank => Rank,
                name => Name,
                role => Role,
                microarch => undefined,
                capacity => undefined,
                max_freq_khz => MaxK,
                physical_cores => NPhys,
                logical_cpus => NLog,
                cpu_ids => Ids,
                l1i_bytes => maps:get(l1i_bytes, PM, undefined),
                l1d_bytes => maps:get(l1d_bytes, PM, undefined),
                l2_bytes => maps:get(l2_bytes, PM, undefined),
                cpus_per_l2 => maps:get(cpus_per_l2, PM, undefined)
            },
            {lists:reverse(NewCpus) ++ CpuAcc, lists:reverse(NewCls) ++ ClAcc, [Pl | PlAcc], CdAcc2, NextCpu + NLog, NextCl2}
        end,
        {[], [], [], [], 0, 0},
        lists:zip(lists:seq(0, length(PerfRaw) - 1), PerfRaw)
    ),
    PerfByRank = maps:from_list(lists:zip(lists:seq(0, length(PerfRaw) - 1), PerfRaw)),
    {Caches, Clusters} = build_darwin_caches(lists:reverse(ClsRev), PerfByRank, LineBytes),
    {lists:reverse(CpusRev), Clusters, lists:reverse(PLevelsRev), Caches, lists:reverse(CdRev)}.

darwin_global_freq(Raw) ->
    MinK = opt_pos_int(maps:get(darwin_cpu_min_freq_khz, Raw, undefined)),
    MaxK = opt_pos_int(maps:get(darwin_cpu_max_freq_khz, Raw, undefined)),
    case {MinK, MaxK} of
        {undefined, undefined} -> undefined;
        _ -> {MinK, MaxK}
    end.

opt_pos_int(V) when is_integer(V), V > 0 -> V;
opt_pos_int(_) -> undefined.

match_darwin_cluster_freq(RawClId, CType, TypeIdx, PmgrDomains, FallbackFreq) ->
    case find_pmgr_by_cluster_id(RawClId, PmgrDomains) of
        {ok, Freq} ->
            Freq;
        error ->
            case find_pmgr_by_type(CType, TypeIdx, PmgrDomains) of
                {ok, Freq} -> Freq;
                error -> FallbackFreq
            end
    end.

find_pmgr_by_cluster_id(_RawClId, []) ->
    error;
find_pmgr_by_cluster_id(RawClId, [#{cluster_id := RawClId} = D | _]) ->
    extract_pmgr_freq(D);
find_pmgr_by_cluster_id(RawClId, [_ | Rest]) ->
    find_pmgr_by_cluster_id(RawClId, Rest).

find_pmgr_by_type(CType, TypeIdx, PmgrDomains) ->
    Prefixes =
        case CType of
            <<"E">> -> [<<"ECPU">>];
            <<"M">> -> [<<"MCPU">>];
            <<"P">> -> [<<"PCPU">>];
            <<"S">> -> [<<"SCPU">>];
            _ -> []
        end,
    case Prefixes of
        [] ->
            error;
        _ ->
            IdxBin = integer_to_binary(TypeIdx),
            ExactTargets = [<<P/binary, IdxBin/binary>> || P <- Prefixes],
            case find_pmgr_by_exact_names(ExactTargets, PmgrDomains) of
                {ok, Freq} ->
                    {ok, Freq};
                error ->
                    case find_pmgr_by_exact_names(Prefixes, PmgrDomains) of
                        {ok, Freq} -> {ok, Freq};
                        error -> find_pmgr_by_prefixes(Prefixes, PmgrDomains)
                    end
            end
    end.

find_pmgr_by_exact_names(_Targets, []) ->
    error;
find_pmgr_by_exact_names(Targets, [#{name := Name} = D | Rest]) ->
    case lists:member(Name, Targets) of
        true ->
            case extract_pmgr_freq(D) of
                {ok, _} = Ok -> Ok;
                error -> find_pmgr_by_exact_names(Targets, Rest)
            end;
        false ->
            find_pmgr_by_exact_names(Targets, Rest)
    end;
find_pmgr_by_exact_names(Targets, [_ | Rest]) ->
    find_pmgr_by_exact_names(Targets, Rest).

find_pmgr_by_prefixes(_Prefixes, []) ->
    error;
find_pmgr_by_prefixes(Prefixes, [#{name := Name} = D | Rest]) when is_binary(Name) ->
    Matches = lists:any(
        fun(P) ->
            PLen = byte_size(P),
            byte_size(Name) >= PLen andalso binary:part(Name, 0, PLen) =:= P
        end,
        Prefixes
    ),
    case Matches of
        true ->
            case extract_pmgr_freq(D) of
                {ok, _} = Ok -> Ok;
                error -> find_pmgr_by_prefixes(Prefixes, Rest)
            end;
        false ->
            find_pmgr_by_prefixes(Prefixes, Rest)
    end;
find_pmgr_by_prefixes(Prefixes, [_ | Rest]) ->
    find_pmgr_by_prefixes(Prefixes, Rest).

extract_pmgr_freq(D) ->
    MinK = opt_pos_int(maps:get(min_freq_khz, D, undefined)),
    MaxK = opt_pos_int(maps:get(max_freq_khz, D, undefined)),
    case {MinK, MaxK} of
        {undefined, undefined} -> error;
        _ -> {ok, {MinK, MaxK}}
    end.

build_darwin_caches(Clusters, PerfByRank, LineBytes) ->
    {CachesRev, UpdatedClusters, _NextId} = lists:foldl(
        fun(Cl, {CAcc, ClAcc, NextId}) ->
            Rank = maps:get(perf_level_rank, Cl),
            PM = maps:get(Rank, PerfByRank, #{}),
            CpuIds = maps:get(cpu_ids, Cl),
            case maps:get(l2_bytes, PM, undefined) of
                L2 when is_integer(L2), L2 > 0 ->
                    L2Cache = #{
                        id => NextId,
                        level => 2,
                        type => unified,
                        size_bytes => L2,
                        line_size_bytes => LineBytes,
                        shared_cpu_ids => CpuIds
                    },
                    Cl2 = Cl#{shared_cache_ids => [NextId]},
                    {[L2Cache | CAcc], ClAcc ++ [Cl2], NextId + 1};
                _ ->
                    {CAcc, ClAcc ++ [Cl], NextId}
            end
        end,
        {[], [], 0},
        Clusters
    ),
    {lists:reverse(CachesRev), UpdatedClusters}.

maybe_append_darwin_l3(Caches, Raw, Cpus, LineBytes) ->
    case maps:get(l3_bytes, Raw, undefined) of
        L3 when is_integer(L3), L3 > 0 ->
            CpuIds = [maps:get(id, C) || C <- Cpus],
            L3Cache = #{
                id => length(Caches),
                level => 3,
                type => unified,
                size_bytes => L3,
                line_size_bytes => LineBytes,
                shared_cpu_ids => CpuIds
            },
            Caches ++ [L3Cache];
        _ ->
            Caches
    end.

darwin_cluster_type_priority(<<"S">>) -> 40;
darwin_cluster_type_priority(<<"P">>) -> 30;
darwin_cluster_type_priority(<<"M">>) -> 20;
darwin_cluster_type_priority(<<"E">>) -> 10;
darwin_cluster_type_priority(_) -> 0.

classify_darwin_role(_Name, _Rank, Count) when Count =< 1 ->
    homogeneous;
classify_darwin_role(undefined, 0, _Count) ->
    performance;
classify_darwin_role(undefined, _Rank, _Count) ->
    efficiency;
classify_darwin_role(Name, Rank, _Count) when is_binary(Name) ->
    Lower = string:lowercase(binary_to_list(Name)),
    if
        Lower =:= "super" orelse Lower =:= "prime" -> super;
        Lower =:= "performance" -> performance;
        Lower =:= "efficiency" -> efficiency;
        Rank =:= 0 -> performance;
        true -> efficiency
    end.

%% ---- Linux Topology (sysfs + EAS capacity + MIDR + DVFS + Cache + NUMA) ----

build_linux_topology(Raw, LinuxCpus0, ProcInfo, Arch, _Memory) ->
    LinuxCpus = lists:sort(fun(A, B) -> maps:get(id, A, 0) =< maps:get(id, B, 0) end, LinuxCpus0),
    IntelCoreSet = sets:from_list(maps:get(intel_core_cpu_ids, Raw, [])),
    IntelAtomSet = sets:from_list(maps:get(intel_atom_cpu_ids, Raw, [])),
    IntelLowPowerSet = sets:from_list(maps:get(intel_lowpower_cpu_ids, Raw, [])),
    ProcPerCpu = maps:get(per_cpu, ProcInfo, #{}),
    NumaNodes = maps:get(numa_nodes, Raw, []),
    CpuToNuma = build_cpu_to_numa(NumaNodes),

    %% Enrich each CPU with microarch & core_type hint.
    %% Only apply online-hart hwprobe IDs when /proc/cpuinfo has no per-CPU records
    %% and the CPU itself is online, so offline CPUs never inherit online harts' microarch
    %% and NIF/pure_erlang keep parity whenever /proc/cpuinfo is readable.
    RiscvIdFallback = {
        opt_pos_int(maps:get(riscv_mvendorid, Raw, undefined)),
        opt_pos_int(maps:get(riscv_marchid, Raw, undefined))
    },
    UseRiscvFallback = map_size(ProcPerCpu) =:= 0,
    Enriched = lists:map(
        fun(C) ->
            Id = maps:get(id, C),
            IsOnline = maps:get(online, C, true),
            PInfo = maps:get(Id, ProcPerCpu, #{}),
            Midr = maps:get(midr, C, maps:get(midr, PInfo, undefined)),
            CpuRiscvFb =
                case UseRiscvFallback andalso IsOnline of
                    true -> RiscvIdFallback;
                    false -> {undefined, undefined}
                end,
            {Microarch, CoreHint} = infer_linux_microarch(
                Arch, Id, Midr, PInfo, CpuRiscvFb, IntelCoreSet, IntelAtomSet, IntelLowPowerSet
            ),
            C1 = C#{
                microarch => Microarch,
                core_hint => CoreHint,
                numa_node => maps:get(Id, CpuToNuma, undefined)
            },
            case Midr of
                M when is_integer(M), M > 0 -> C1#{midr => M};
                _ -> C1
            end
        end,
        LinuxCpus
    ),

    %% Exclude offline CPUs from tier ranking, clusters, and active logical/physical counts
    OnlineEnriched =
        case [C || C <- Enriched, maps:get(online, C, true)] of
            [] -> Enriched;
            Act -> Act
        end,

    %% Deduplicate caches across online CPUs
    Caches = deduplicate_linux_caches(OnlineEnriched),

    %% Build DVFS clock domains from related_cpus
    {ClockDomains, CpuToClockDom} = build_clock_domains(OnlineEnriched),

    %% Build performance tiers ranked fastest-first (immune to per-core boost jitter)
    {PerfLevels, CpuToRank} = build_linux_perf_levels(Raw, OnlineEnriched, Caches, ClockDomains, CpuToClockDom, Arch),

    %% Build hardware clusters (sysfs cluster_id -> DVFS -> perf_level)
    {Clusters, CpuToClusterId} = build_linux_clusters(OnlineEnriched, Caches, ClockDomains, CpuToClockDom, CpuToRank),

    %% Assign dense per-package physical core IDs so ARM64 DT per-cluster core_id restarts never collide
    CpuToCoreId = assign_linux_physical_core_ids(OnlineEnriched),

    %% Final per-CPU list
    Cpus = lists:map(
        fun(C) ->
            Id = maps:get(id, C),
            IsOnline = maps:get(online, C, true),
            Base = #{
                id => Id,
                online => IsOnline,
                schedulable => IsOnline andalso maps:get(schedulable, C, true),
                package_id => maps:get(package_id, C, 0),
                die_id => maps:get(die_id, C, 0),
                cluster_id => maps:get(Id, CpuToClusterId, 0),
                core_id => maps:get(Id, CpuToCoreId, maps:get(core_id, C, Id)),
                numa_node => maps:get(numa_node, C, undefined),
                perf_level_rank => maps:get(Id, CpuToRank, 0),
                capacity => maps:get(capacity, C, undefined),
                microarch => maps:get(microarch, C, undefined),
                min_freq_khz => maps:get(min_freq_khz, C, undefined),
                max_freq_khz => maps:get(max_freq_khz, C, undefined),
                clock_domain_id => maps:get(Id, CpuToClockDom, undefined)
            },
            case maps:get(midr, C, undefined) of
                M when is_integer(M), M > 0 -> Base#{midr => M};
                _ -> Base
            end
        end,
        Enriched
    ),

    OnlineIdsSet = sets:from_list([maps:get(id, C) || C <- OnlineEnriched]),
    PhysCores = count_linux_physical_cores(OnlineEnriched),
    Packages = max(1, length(lists:usort([maps:get(package_id, C, 0) || C <- OnlineEnriched]))),
    Dies = max(1, length(lists:usort([{maps:get(package_id, C, 0), maps:get(die_id, C, 0)} || C <- OnlineEnriched]))),
    AffinityIds0 =
        case maps:get(affinity_cpu_ids, Raw, []) of
            [] -> [maps:get(id, C) || C <- OnlineEnriched, maps:get(schedulable, C, true)];
            List -> [Id || Id <- lists:usort(List), sets:is_element(Id, OnlineIdsSet)]
        end,
    AffinityIds =
        case maps:get(cgroup_cpuset, Raw, []) of
            [_ | _] = Cpuset ->
                CpusetSet = sets:from_list(Cpuset),
                [Id || Id <- AffinityIds0, sets:is_element(Id, CpusetSet)];
            _ ->
                AffinityIds0
        end,
    AffinitySetFinal = sets:from_list(AffinityIds),
    CpusFinal = [C#{schedulable => maps:get(online, C, true) andalso sets:is_element(maps:get(id, C), AffinitySetFinal)} || C <- Cpus],

    Topo = #{
        is_hybrid => length(PerfLevels) > 1,
        logical_cpus => length(OnlineEnriched),
        physical_cores => PhysCores,
        packages => Packages,
        dies => Dies,
        perf_levels => PerfLevels,
        clusters => Clusters,
        caches => Caches,
        clock_domains => ClockDomains,
        numa_nodes => NumaNodes,
        cpus => CpusFinal
    },
    {Topo, AffinityIds}.

infer_linux_microarch(aarch64, _Id, Midr, _PInfo, _RiscvFb, _CoreSet, _AtomSet, _LpSet) when is_integer(Midr), Midr > 0 ->
    {decode_midr(Midr), arm};
infer_linux_microarch(x86_64, Id, _Midr, _PInfo, _RiscvFb, CoreSet, AtomSet, LpSet) ->
    case {sets:is_element(Id, CoreSet), sets:is_element(Id, AtomSet), sets:is_element(Id, LpSet)} of
        {true, _, _} -> {undefined, p_core};
        {_, true, _} -> {undefined, e_core};
        {_, _, true} -> {undefined, lp_e_core};
        _ -> {undefined, unknown}
    end;
infer_linux_microarch(Arch, _Id, _Midr, PInfo, {FbMvid, FbMarch}, _CoreSet, _AtomSet, _LpSet)
  when Arch =:= riscv64; Arch =:= riscv32 ->
    Uarch = maps:get(uarch, PInfo, undefined),
    {Mvid, March} =
        case {maps:get(mvendorid, PInfo, undefined), maps:get(marchid, PInfo, undefined)} of
            {undefined, undefined} -> {FbMvid, FbMarch};
            Pair -> Pair
        end,
    {decode_riscv_microarch(Arch, Uarch, Mvid, March), unknown};
infer_linux_microarch(_, _, _, _, _, _, _, _) ->
    {undefined, unknown}.

build_cpu_to_numa(NumaNodes) ->
    lists:foldl(
        fun(Node, Acc) ->
            NId = maps:get(id, Node, 0),
            lists:foldl(
                fun(CpuId, A2) -> A2#{CpuId => NId} end,
                Acc,
                maps:get(cpu_ids, Node, [])
            )
        end,
        #{},
        NumaNodes
    ).

deduplicate_linux_caches(Cpus) ->
    RawCaches = lists:flatmap(
        fun(C) ->
            Id = maps:get(id, C),
            lists:map(
                fun(CI) ->
                    Lvl = maps:get(level, CI, 0),
                    Type = parse_cache_type(maps:get(type, CI, <<"Unified">>)),
                    Shared =
                        case maps:get(shared_cpu_ids, CI, []) of
                            [] -> [Id];
                            List -> lists:usort(List)
                        end,
                    Size = opt_pos_int(parse_size_bytes(maps:get(size_str, CI, undefined))),
                    Line = opt_pos_int(maps:get(line_size_bytes, CI, undefined)),
                    {{Lvl, Type, Shared}, #{
                        level => Lvl,
                        type => Type,
                        size_bytes => Size,
                        line_size_bytes => Line,
                        shared_cpu_ids => Shared
                    }}
                end,
                maps:get(caches, C, [])
            )
        end,
        Cpus
    ),
    UniqueMap = lists:foldl(
        fun({Key, Val}, Acc) ->
            case maps:find(Key, Acc) of
                {ok, Prev} ->
                    Merged = Prev#{
                        size_bytes => first_defined([
                            opt_pos_int(maps:get(size_bytes, Prev, undefined)),
                            opt_pos_int(maps:get(size_bytes, Val, undefined))
                        ]),
                        line_size_bytes => first_defined([
                            opt_pos_int(maps:get(line_size_bytes, Prev, undefined)),
                            opt_pos_int(maps:get(line_size_bytes, Val, undefined))
                        ])
                    },
                    Acc#{Key => Merged};
                error ->
                    Acc#{Key => Val}
            end
        end,
        #{},
        RawCaches
    ),
    Sorted = lists:sort(
        fun({{L1, T1, S1}, _}, {{L2, T2, S2}, _}) -> {L1, T1, S1} =< {L2, T2, S2} end,
        maps:to_list(UniqueMap)
    ),
    {Caches, _} = lists:mapfoldl(
        fun({_Key, Val}, Idx) -> {Val#{id => Idx}, Idx + 1} end,
        0,
        Sorted
    ),
    Caches.

parse_cache_type(<<"Instruction">>) -> instruction;
parse_cache_type(<<"Data">>) -> data;
parse_cache_type(<<"Unified">>) -> unified;
parse_cache_type(_) -> unified.

build_clock_domains(Cpus) ->
    Groups0 = group_by(
        fun(C) ->
            case maps:get(related_cpus, C, []) of
                [] -> undefined;
                Rel -> lists:usort(Rel)
            end
        end,
        Cpus
    ),
    ValidGroups = [{Ids, Members} || {Ids, Members} <- Groups0, is_list(Ids), Ids =/= []],
    Sorted = lists:sort(fun({A, _}, {B, _}) -> A =< B end, ValidGroups),
    {Domains, CpuMap} = lists:foldl(
        fun({Ids, Members}, {DAcc, MAcc}) ->
            DomId = length(DAcc),
            MaxF = max_defined([maps:get(max_freq_khz, M, undefined) || M <- Members]),
            MinF = min_defined([maps:get(min_freq_khz, M, undefined) || M <- Members]),
            Dom = #{
                id => DomId,
                cpu_ids => Ids,
                min_freq_khz => MinF,
                max_freq_khz => MaxF
            },
            MAcc2 = lists:foldl(fun(CpuId, A) -> A#{CpuId => DomId} end, MAcc, Ids),
            {DAcc ++ [Dom], MAcc2}
        end,
        {[], #{}},
        Sorted
    ),
    {Domains, CpuMap}.

build_linux_perf_levels(Raw, Cpus, Caches, ClockDomains, CpuToClockDom, Arch) ->
    %% Avoid splitting homogeneous CPUs on per-core boost jitter (Intel Turbo Boost Max 3.0 /
    %% AMD preferred-core CPPC / Linux >= 6.13 x86 cpu_capacity ITMT values) or a single offline
    %% SMT sibling. Group by architectural signals:
    %% - x86_64: ALWAYS {core_hint, microarch, l2_size, l3_size} (Linux >= 6.13 exposes x86
    %%   cpu_capacity as uniform 1024 on AMD/SMT-Intel or ITMT-jittered on non-SMT Intel)
    %% - ARM/other with EAS capacity: {capacity, microarch, core_hint}
    %% - ARM/other without EAS capacity: {microarch, core_hint, l2_size, clock_domain_max_freq}
    HasAnyCapacity = lists:any(fun(C) -> maps:get(capacity, C, undefined) =/= undefined end, Cpus),
    DomMaxByDomId = maps:from_list([
        {maps:get(id, D), maps:get(max_freq_khz, D, undefined)}
        || D <- ClockDomains
    ]),
    Groups0 = group_by(
        fun(C) ->
            Id = maps:get(id, C),
            Hint = maps:get(core_hint, C, unknown),
            Microarch = maps:get(microarch, C, undefined),
            {_L1I, _L1D, L2Sz, _L2Share} = extract_tier_caches([Id], Caches),
            L3Sz = extract_cpu_l3_size(Id, Caches),
            case {Arch, HasAnyCapacity} of
                {x86_64, _} ->
                    {Hint, Microarch, L2Sz, L3Sz};
                {_, true} ->
                    {maps:get(capacity, C, undefined), Microarch, Hint};
                _ ->
                    DomId = maps:get(Id, CpuToClockDom, undefined),
                    DomMax = maps:get(DomId, DomMaxByDomId, undefined),
                    {Microarch, Hint, L2Sz, DomMax}
            end
        end,
        Cpus
    ),
    %% Rank groups fastest-first using group-level capacity, max frequency, CPPC perf, hint, and cache size.
    Annotated = lists:map(
        fun({_GroupKey, Members}) ->
            Cap = max_defined([maps:get(capacity, M, undefined) || M <- Members]),
            Freq = max_defined([maps:get(max_freq_khz, M, undefined) || M <- Members]),
            Cppc = max_defined([maps:get(cppc_highest_perf, M, undefined) || M <- Members]),
            Microarch = first_defined([maps:get(microarch, M, undefined) || M <- Members]),
            Hint = maps:get(core_hint, hd(Members), unknown),
            SampleId = maps:get(id, hd(Members)),
            {_L1I0, _L1D0, L2Sz0, _} = extract_tier_caches([SampleId], Caches),
            L3Sz0 = extract_cpu_l3_size(SampleId, Caches),
            SortKey = {
                undef_zero(Cap),
                undef_zero(Freq),
                undef_zero(Cppc),
                hint_priority(Hint),
                undef_zero(L3Sz0),
                undef_zero(L2Sz0),
                length(Members)
            },
            {SortKey, #{capacity => Cap, max_freq_khz => Freq, microarch => Microarch, core_hint => Hint}, Members}
        end,
        Groups0
    ),
    RankedGroups = lists:sort(fun({KA, _, _}, {KB, _, _}) -> KA >= KB end, Annotated),
    NumTiers = length(RankedGroups),
    {Levels, CpuToRank} = lists:foldl(
        fun({_Key, #{capacity := Cap, max_freq_khz := Freq, microarch := Microarch, core_hint := Hint}, Members}, {LAcc, MAcc}) ->
            Rank = length(LAcc),
            CpuIds = lists:sort([maps:get(id, M) || M <- Members]),
            PhysCores = count_linux_physical_cores(Members),
            Role = classify_linux_role(Rank, NumTiers, Cap, Hint),
            {L1I0, L1D0, L20, CpusPerL2} = extract_tier_caches(CpuIds, Caches),
            {L1I, L1D, L2} =
                case NumTiers of
                    1 ->
                        {
                            first_defined([opt_pos_int(L1I0), opt_pos_int(maps:get(l1i_bytes, Raw, undefined))]),
                            first_defined([opt_pos_int(L1D0), opt_pos_int(maps:get(l1d_bytes, Raw, undefined))]),
                            first_defined([opt_pos_int(L20), opt_pos_int(maps:get(l2_bytes, Raw, undefined))])
                        };
                    _ ->
                        {opt_pos_int(L1I0), opt_pos_int(L1D0), opt_pos_int(L20)}
                end,
            Pl = #{
                rank => Rank,
                name => undefined,
                role => Role,
                microarch => Microarch,
                capacity => Cap,
                max_freq_khz => Freq,
                physical_cores => PhysCores,
                logical_cpus => length(CpuIds),
                cpu_ids => CpuIds,
                l1i_bytes => L1I,
                l1d_bytes => L1D,
                l2_bytes => L2,
                cpus_per_l2 => CpusPerL2
            },
            MAcc2 = lists:foldl(fun(Id, A) -> A#{Id => Rank} end, MAcc, CpuIds),
            {LAcc ++ [Pl], MAcc2}
        end,
        {[], #{}},
        RankedGroups
    ),
    {Levels, CpuToRank}.

hint_priority(p_core) -> 4;
hint_priority(arm) -> 3;
hint_priority(e_core) -> 2;
hint_priority(lp_e_core) -> 1;
hint_priority(unknown) -> 0.

classify_linux_role(_Rank, 1, _Cap, _Hint) -> homogeneous;
classify_linux_role(_Rank, _N, _Cap, p_core) -> performance;
classify_linux_role(_Rank, _N, _Cap, e_core) -> efficiency;
classify_linux_role(_Rank, _N, _Cap, lp_e_core) -> efficiency;
classify_linux_role(0, N, _Cap, _Hint) when N >= 3 -> super;
classify_linux_role(0, 2, _Cap, _Hint) -> performance;
classify_linux_role(Rank, N, _Cap, _Hint) when Rank =:= N - 1 -> efficiency;
classify_linux_role(_, _, _, _) -> performance.

extract_tier_caches([], _Caches) ->
    {undefined, undefined, undefined, undefined};
extract_tier_caches(CpuIds, Caches) ->
    CpuSet = sets:from_list(CpuIds),
    ForTier = [
        C || C <- Caches,
             lists:any(fun(Id) -> sets:is_element(Id, CpuSet) end, maps:get(shared_cpu_ids, C, []))
    ],
    L1I = first_defined([
        opt_pos_int(maps:get(size_bytes, C, undefined))
        || C <- ForTier, maps:get(level, C) =:= 1, maps:get(type, C) =:= instruction
    ]),
    L1D = first_defined([
        opt_pos_int(maps:get(size_bytes, C, undefined))
        || C <- ForTier, maps:get(level, C) =:= 1, maps:get(type, C) =:= data
    ]),
    L2Entries = [C || C <- ForTier, maps:get(level, C) =:= 2],
    {L2Size, CpusPerL2} =
        case [C || C <- L2Entries, opt_pos_int(maps:get(size_bytes, C, undefined)) =/= undefined] of
            [L2C | _] ->
                {opt_pos_int(maps:get(size_bytes, L2C, undefined)), length(maps:get(shared_cpu_ids, L2C, []))};
            [] ->
                case L2Entries of
                    [L2C | _] -> {undefined, length(maps:get(shared_cpu_ids, L2C, []))};
                    [] -> {undefined, undefined}
                end
        end,
    {L1I, L1D, L2Size, CpusPerL2}.

extract_cpu_l3_size(CpuId, Caches) ->
    first_defined([
        opt_pos_int(maps:get(size_bytes, C, undefined))
        || C <- Caches,
           maps:get(level, C) =:= 3,
           lists:member(CpuId, maps:get(shared_cpu_ids, C, []))
    ]).

build_linux_clusters(Cpus, Caches, ClockDomains, CpuToClockDom, CpuToRank) ->
    %% Select the sharpest non-trivial grouping source:
    %% 1) sysfs topology cluster_id when it partitions CPUs at least as finely as perf tiers
    %% 2) sysfs cpufreq related_cpus when DVFS domains split heterogeneous clusters (e.g. ACPI cluster_id=-1 or shared-DSU SoCs)
    %% 3) sysfs topology cluster_id (single cluster)
    %% 4) perf_level fallback
    NumCpus = length(Cpus),
    TopoGroups = group_by(
        fun(C) ->
            case maps:get(cluster_id, C, undefined) of
                ClId when is_integer(ClId), ClId >= 0, ClId =/= 16#ffff, ClId =/= 16#ffffffff ->
                    {maps:get(package_id, C, 0), maps:get(die_id, C, 0), ClId};
                _ ->
                    undefined
            end
        end,
        Cpus
    ),
    ValidTopoGroups = [G || {K, _} = G <- TopoGroups, K =/= undefined],
    AllHaveTopoCluster = length(lists:flatmap(fun({_, Ms}) -> Ms end, ValidTopoGroups)) =:= NumCpus,
    NumTiers = length(lists:usort(maps:values(CpuToRank))),
    TopoSplitsHetero = length(ValidTopoGroups) >= NumTiers,

    %% Only treat cpufreq domains as hardware clusters when they represent shared multi-CPU
    %% DVFS groups (not per-CPU amd-pstate / intel_pstate policies where every CPU is its own domain).
    SharedDvfsDomains =
        length(ClockDomains) > 1 andalso
        length(ClockDomains) < NumCpus andalso
        lists:any(fun(D) -> length(maps:get(cpu_ids, D, [])) > 1 end, ClockDomains) andalso
        lists:all(fun(C) -> maps:is_key(maps:get(id, C), CpuToClockDom) end, Cpus),

    %% Shared L3 cache groups (e.g. AMD multi-CCD when cluster_id is -1 and DVFS is per-CPU).
    L3Caches = [Ca || Ca <- Caches, maps:get(level, Ca) =:= 3, length(maps:get(shared_cpu_ids, Ca, [])) > 1],
    CpuToL3Id = lists:foldl(
        fun(Ca, Acc) ->
            CaId = maps:get(id, Ca),
            lists:foldl(fun(Cid, A2) -> A2#{Cid => CaId} end, Acc, maps:get(shared_cpu_ids, Ca, []))
        end,
        #{},
        L3Caches
    ),
    L3CoversAll = length(L3Caches) > 1 andalso lists:all(fun(C) -> maps:is_key(maps:get(id, C), CpuToL3Id) end, Cpus),

    {Source, RawGroups} =
        if
            AllHaveTopoCluster andalso length(ValidTopoGroups) > 1 andalso TopoSplitsHetero ->
                {sysfs_topology, [
                    {maps:get(package_id, hd(Ms), 0), maps:get(die_id, hd(Ms), 0), ClId, Ms}
                    || {{_, _, ClId}, Ms} <- ValidTopoGroups
                ]};
            SharedDvfsDomains ->
                DomGroups = group_by(
                    fun(C) ->
                        {maps:get(package_id, C, 0), maps:get(die_id, C, 0), maps:get(maps:get(id, C), CpuToClockDom, undefined)}
                    end,
                    Cpus
                ),
                {sysfs_cpufreq, [
                    {Pkg, Die, DomId, Ms}
                    || {{Pkg, Die, DomId}, Ms} <- DomGroups
                ]};
            L3CoversAll ->
                L3Groups = group_by(
                    fun(C) ->
                        {maps:get(package_id, C, 0), maps:get(die_id, C, 0), maps:get(maps:get(id, C), CpuToL3Id, undefined)}
                    end,
                    Cpus
                ),
                {sysfs_cache, [
                    {Pkg, Die, CaId, Ms}
                    || {{Pkg, Die, CaId}, Ms} <- L3Groups
                ]};
            AllHaveTopoCluster andalso ValidTopoGroups =/= [] ->
                {sysfs_topology, [
                    {maps:get(package_id, hd(Ms), 0), maps:get(die_id, hd(Ms), 0), ClId, Ms}
                    || {{_, _, ClId}, Ms} <- ValidTopoGroups
                ]};
            true ->
                TierGroups = group_by(
                    fun(C) -> {maps:get(package_id, C, 0), maps:get(die_id, C, 0), maps:get(maps:get(id, C), CpuToRank, 0)} end,
                    Cpus
                ),
                {perf_level, [
                    {Pkg, Die, Rank, Ms}
                    || {{Pkg, Die, Rank}, Ms} <- TierGroups
                ]}
        end,

    %% Sort clusters fastest-first by perf_level_rank, then package/die/first cpu_id
    Prepared = lists:map(
        fun({Pkg, Die, _OrigId, Members}) ->
            CpuIds = lists:sort([maps:get(id, M) || M <- Members]),
            Ranks = lists:usort([maps:get(maps:get(id, M), CpuToRank, 0) || M <- Members]),
            MinRank = hd(Ranks),
            SharedCacheIds = [
                maps:get(id, Ca)
                || Ca <- Caches,
                   maps:get(level, Ca) >= 2,
                   is_subset(CpuIds, maps:get(shared_cpu_ids, Ca, []))
            ],
            ClkIds = lists:usort([maps:get(Cid, CpuToClockDom, undefined) || Cid <- CpuIds]),
            ClkId =
                case ClkIds of
                    [Single] when Single =/= undefined -> Single;
                    _ -> undefined
                end,
            {MinRank, Pkg, Die, hd(CpuIds), #{
                package_id => Pkg,
                die_id => Die,
                perf_level_rank => MinRank,
                cluster_type => undefined,
                cpu_ids => CpuIds,
                shared_cache_ids => SharedCacheIds,
                clock_domain_id => ClkId,
                source => Source
            }}
        end,
        RawGroups
    ),
    Sorted = lists:sort(
        fun({R1, P1, D1, Id1, _}, {R2, P2, D2, Id2, _}) ->
            {R1, P1, D1, Id1} =< {R2, P2, D2, Id2}
        end,
        Prepared
    ),
    {Clusters, CpuToCl} = lists:foldl(
        fun({_, _, _, _, Cl0}, {CAcc, MAcc}) ->
            ClId = length(CAcc),
            Cl = Cl0#{id => ClId},
            MAcc2 = lists:foldl(fun(CpuId, A) -> A#{CpuId => ClId} end, MAcc, maps:get(cpu_ids, Cl)),
            {CAcc ++ [Cl], MAcc2}
        end,
        {[], #{}},
        Sorted
    ),
    {Clusters, CpuToCl}.

linux_core_identity_key(C) ->
    Pkg = maps:get(package_id, C, 0),
    case maps:get(thread_siblings, C, []) of
        [_ | _] = Sibs ->
            {Pkg, lists:min(Sibs)};
        [] ->
            {Pkg, maps:get(die_id, C, 0), maps:get(cluster_id, C, 0), maps:get(core_id, C, maps:get(id, C))}
    end.

assign_linux_physical_core_ids(Cpus) ->
    ByPkg = group_by(fun(C) -> maps:get(package_id, C, 0) end, Cpus),
    lists:foldl(
        fun({_Pkg, Members}, Acc) ->
            CoreGroups = group_by(fun linux_core_identity_key/1, Members),
            SortedGroups = lists:sort(
                fun({_, MsA}, {_, MsB}) ->
                    lists:min([maps:get(id, M) || M <- MsA]) =< lists:min([maps:get(id, M) || M <- MsB])
                end,
                CoreGroups
            ),
            {Acc2, _} = lists:foldl(
                fun({_Key, Ms}, {M0, CoreIdx}) ->
                    M1 = lists:foldl(fun(C, A) -> A#{maps:get(id, C) => CoreIdx} end, M0, Ms),
                    {M1, CoreIdx + 1}
                end,
                {Acc, 0},
                SortedGroups
            ),
            Acc2
        end,
        #{},
        ByPkg
    ).

count_linux_physical_cores(Cpus) ->
    Keys = lists:usort([linux_core_identity_key(C) || C <- Cpus]),
    max(1, length(Keys)).

%% ---- BEAM / Wasm Fallback Topology ----

build_beam_or_flat_topology(Raw) ->
    BeamCpus0 =
        case maps:get(beam_cpus, Raw, []) of
            [_ | _] = List ->
                List;
            [] ->
                Count =
                    case maps:get(logical_cpus, Raw, 0) of
                        N when is_integer(N), N > 0 ->
                            N;
                        _ ->
                            {ok, Fallback} = silico_cpu_beam:probe_raw(),
                            maps:get(logical_cpus, Fallback, 1)
                    end,
                [
                    #{id => Id, online => true, schedulable => true, package_id => 0, core_id => Id}
                    || Id <- lists:seq(0, max(0, Count - 1))
                ]
        end,
    PkgIds = lists:usort([maps:get(package_id, C, 0) || C <- BeamCpus0]),
    PkgToClusterId = maps:from_list(lists:zip(PkgIds, lists:seq(0, length(PkgIds) - 1))),
    {FlatMinK, FlatMaxK, FlatDomId} =
        case darwin_global_freq(Raw) of
            {FMin, FMax} -> {FMin, FMax, 0};
            undefined -> {undefined, undefined, undefined}
        end,
    Cpus = lists:map(
        fun(C) ->
            Id = maps:get(id, C, 0),
            PkgId = maps:get(package_id, C, 0),
            #{
                id => Id,
                online => maps:get(online, C, true),
                schedulable => maps:get(schedulable, C, true),
                package_id => PkgId,
                die_id => 0,
                cluster_id => maps:get(PkgId, PkgToClusterId, 0),
                core_id => maps:get(core_id, C, Id),
                numa_node => maps:get(numa_node, C, undefined),
                perf_level_rank => 0,
                capacity => undefined,
                microarch => undefined,
                min_freq_khz => FlatMinK,
                max_freq_khz => FlatMaxK,
                clock_domain_id => FlatDomId
            }
        end,
        BeamCpus0
    ),
    CpuIds = [maps:get(id, C) || C <- Cpus],
    PhysCores = maps:get(physical_cores, Raw, max(1, length(Cpus))),
    %% If flat synthesis came from macOS Intel HT without per-core IDs, pair HT siblings onto physical cores.
    CpusWithCores =
        case lists:all(fun(C) -> maps:get(core_id, C) =:= maps:get(id, C) end, Cpus) andalso
             PhysCores > 0 andalso length(Cpus) > PhysCores andalso (length(Cpus) rem PhysCores) =:= 0 of
            true ->
                Tpc = length(Cpus) div PhysCores,
                [C#{core_id => maps:get(id, C) div Tpc} || C <- Cpus];
            false ->
                Cpus
        end,
    NumaNodeIds = lists:usort([
        N || C <- CpusWithCores,
             N <- [maps:get(numa_node, C, undefined)],
             is_integer(N), N >= 0
    ]),
    BeamNumaNodes = [
        #{
            id => NId,
            cpu_ids => lists:sort([maps:get(id, C) || C <- CpusWithCores, maps:get(numa_node, C, undefined) =:= NId]),
            distances => []
        }
        || NId <- NumaNodeIds
    ],
    ClockDomains =
        case FlatDomId of
            0 -> [#{id => 0, cpu_ids => CpuIds, min_freq_khz => FlatMinK, max_freq_khz => FlatMaxK}];
            undefined -> []
        end,
    PerfLevel = #{
        rank => 0,
        name => undefined,
        role => homogeneous,
        microarch => undefined,
        capacity => undefined,
        max_freq_khz => FlatMaxK,
        physical_cores => PhysCores,
        logical_cpus => length(CpusWithCores),
        cpu_ids => CpuIds,
        l1i_bytes => maps:get(l1i_bytes, Raw, undefined),
        l1d_bytes => maps:get(l1d_bytes, Raw, undefined),
        l2_bytes => maps:get(l2_bytes, Raw, undefined),
        cpus_per_l2 => undefined
    },
    Clusters = lists:map(
        fun(PkgId) ->
            ClId = maps:get(PkgId, PkgToClusterId, 0),
            PkgCpuIds = lists:sort([maps:get(id, C) || C <- CpusWithCores, maps:get(package_id, C, 0) =:= PkgId]),
            #{
                id => ClId,
                package_id => PkgId,
                die_id => 0,
                perf_level_rank => 0,
                cluster_type => undefined,
                cpu_ids => PkgCpuIds,
                shared_cache_ids => [],
                clock_domain_id => FlatDomId,
                source => beam_fallback
            }
        end,
        PkgIds
    ),
    Caches = maybe_append_darwin_l3([], Raw, CpusWithCores, maps:get(cache_line_size, Raw, undefined)),
    AffinityIds = maps:get(affinity_cpu_ids, Raw, CpuIds),
    Topo = #{
        is_hybrid => false,
        logical_cpus => length(CpusWithCores),
        physical_cores => PhysCores,
        packages => max(1, length(PkgIds)),
        dies => 1,
        perf_levels => [PerfLevel],
        clusters => Clusters,
        caches => Caches,
        clock_domains => ClockDomains,
        numa_nodes => BeamNumaNodes,
        cpus => CpusWithCores
    },
    {Topo, AffinityIds}.

%% ---------------- Affinity ----------------

build_affinity(Raw, Os, AffinityIds, Method) ->
    Quota =
        case maps:get(cgroup_cpu_quota, Raw, undefined) of
            #{quota_us := Q, period_us := P} when Q > 0, P > 0 ->
                #{quota_us => Q, period_us => P, effective_cpus => Q / P};
            _ ->
                undefined
        end,
    SchedModel =
        case {Os, Method} of
            {wasm, _} -> virtual;
            {_, beam} -> virtual;
            {linux, _} -> hard_affinity;
            {macos, _} -> qos_tiers;
            _ -> virtual
        end,
    #{
        cpu_ids => AffinityIds,
        cgroup_cpu_quota => Quota,
        scheduling_model => SchedModel,
        beam_schedulers => silico_cpu_beam:beam_schedulers()
    }.

%% ---------------- Open Namespaced Capabilities Projection ----------------

-spec capabilities(map()) -> map().
capabilities(#{host := Host, memory := Mem, isa := Isa, topology := Topo, affinity := Aff}) ->
    M0 = #{
        <<"cpu.arch">> => atom_to_binary(maps:get(arch, Host, unknown), utf8),
        <<"cpu.endian">> => atom_to_binary(maps:get(endian, Host, little), utf8),
        <<"cpu.features">> => [atom_to_binary(F, utf8) || F <- maps:get(features, Isa, [])],
        <<"cpu.vendor_extensions">> => maps:get(vendor_extensions, Isa, []),
        <<"topology.is_hybrid">> => maps:get(is_hybrid, Topo, false),
        <<"topology.logical_cpus">> => maps:get(logical_cpus, Topo, 0),
        <<"topology.physical_cores">> => maps:get(physical_cores, Topo, 0),
        <<"topology.packages">> => maps:get(packages, Topo, 1),
        <<"topology.dies">> => maps:get(dies, Topo, 1),
        <<"topology.perf_level_count">> => length(maps:get(perf_levels, Topo, [])),
        <<"topology.cluster_count">> => length(maps:get(clusters, Topo, [])),
        <<"topology.numa_node_count">> => length(maps:get(numa_nodes, Topo, [])),
        <<"topology.affinity_cpu_ids">> => maps:get(cpu_ids, Aff, []),
        <<"topology.scheduling_model">> => atom_to_binary(maps:get(scheduling_model, Aff, virtual), utf8),
        <<"abi.os">> => atom_to_binary(maps:get(os, Host, unknown), utf8),
        <<"abi.ptr_bits">> => maps:get(ptr_bits, Host, 64)
    },
    M1 = maybe_put_def(M0, <<"cpu.isa">>, maps:get(profile, Isa, undefined)),
    M2 = maybe_put_def(M1, <<"cpu.vlen_bits">>, maps:get(vlen_bits, Isa, undefined)),
    M3 = maybe_put_def(M2, <<"cpu.sme_svl_bits">>, maps:get(sme_svl_bits, Isa, undefined)),
    M3a = maybe_put_def(M3, <<"cpu.cntfrq_hz">>, maps:get(cntfrq_hz, Isa, undefined)),
    M4 = maybe_put_def(M3a, <<"cpu.brand">>, maps:get(brand, Host, undefined)),
    M5 = maybe_put_def(M4, <<"cpu.vendor">>, maps:get(vendor, Host, undefined)),
    M6 = maybe_put_def(M5, <<"mem.page_size">>, maps:get(page_size, Mem, undefined)),
    M7 = maybe_put_def(M6, <<"mem.cache_line_size">>, maps:get(cache_line_size, Mem, undefined)),
    M8 =
        case maps:get(memory_model, Mem, undefined) of
            undefined -> M7;
            MM -> M7#{<<"mem.model">> => atom_to_binary(MM, utf8)}
        end,
    maybe_put_def(M8, <<"abi.libc">>, maps:get(libc_abi, Host, undefined)).

%% ---------------- BEAM +sct Topology String Generator ----------------

-spec beam_sct(map()) -> binary().
beam_sct(#{topology := #{cpus := Cpus}} = Topo) ->
    Method = maps:get(method, maps:get(probe, Topo, #{}), nif),
    NumaTag = case Method =/= beam of true -> "N"; false -> "n" end,
    Online = [C || C <- Cpus, maps:get(online, C, true)],
    UniqueNuma = lists:usort([
        maps:get(numa_node, C, 0)
        || C <- Online,
           maps:get(numa_node, C, undefined) =/= undefined
    ]),
    HasMultiNuma = length(UniqueNuma) > 1,
    %% Detect sub-NUMA clustering (multiple NUMA nodes inside one physical package,
    %% e.g., AMD NPS2/NPS4 or Intel SNC), which requires L..t..c..N..p ordering in ERTS.
    SubNuma =
        HasMultiNuma andalso
        lists:any(
            fun({_Pkg, Ms}) ->
                length(lists:usort([undef_zero(maps:get(numa_node, M, 0)) || M <- Ms])) > 1
            end,
            group_by(fun(C) -> maps:get(package_id, C, 0) end, Online)
        ),
    ByScope = group_by(
        fun(C) ->
            {undef_zero(maps:get(numa_node, C, 0)), maps:get(package_id, C, 0)}
        end,
        Online
    ),
    {CpuToCoreThread, HasSmt} = lists:foldl(
        fun({_Scope, Members}, {Acc, SmtAcc}) ->
            CoreGroups = group_by(
                fun(C) ->
                    {maps:get(die_id, C, 0), maps:get(cluster_id, C, 0), maps:get(core_id, C, maps:get(id, C))}
                end,
                Members
            ),
            SortedCoreGroups = lists:sort(
                fun({_, MsA}, {_, MsB}) ->
                    lists:min([maps:get(id, M) || M <- MsA]) =< lists:min([maps:get(id, M) || M <- MsB])
                end,
                CoreGroups
            ),
            {Acc2, _, SmtAcc2} = lists:foldl(
                fun({_CoreKey, Ms}, {M0, CoreIdx, Smt0}) ->
                    SortedMs = lists:sort(fun(A, B) -> maps:get(id, A) =< maps:get(id, B) end, Ms),
                    {M1, _} = lists:foldl(
                        fun(C, {MA, ThrIdx}) ->
                            {MA#{maps:get(id, C) => {CoreIdx, ThrIdx}}, ThrIdx + 1}
                        end,
                        {M0, 0},
                        SortedMs
                    ),
                    {M1, CoreIdx + 1, Smt0 orelse length(SortedMs) > 1}
                end,
                {Acc, 0, SmtAcc},
                SortedCoreGroups
            ),
            {Acc2, SmtAcc2}
        end,
        {#{}, false},
        ByScope
    ),
    Sorted = lists:sort(
        fun(A, B) ->
            {CoreA, ThrA} = maps:get(maps:get(id, A), CpuToCoreThread, {maps:get(id, A), 0}),
            {CoreB, ThrB} = maps:get(maps:get(id, B), CpuToCoreThread, {maps:get(id, B), 0}),
            KeyA =
                case SubNuma of
                    true -> {maps:get(package_id, A, 0), undef_zero(maps:get(numa_node, A, 0)), CoreA, ThrA, maps:get(id, A, 0)};
                    false -> {undef_zero(maps:get(numa_node, A, 0)), maps:get(package_id, A, 0), CoreA, ThrA, maps:get(id, A, 0)}
                end,
            KeyB =
                case SubNuma of
                    true -> {maps:get(package_id, B, 0), undef_zero(maps:get(numa_node, B, 0)), CoreB, ThrB, maps:get(id, B, 0)};
                    false -> {undef_zero(maps:get(numa_node, B, 0)), maps:get(package_id, B, 0), CoreB, ThrB, maps:get(id, B, 0)}
                end,
            KeyA =< KeyB
        end,
        Online
    ),
    Parts = lists:map(
        fun(C) ->
            Id = maps:get(id, C),
            {CoreIdx, ThrIdx} = maps:get(Id, CpuToCoreThread, {Id, 0}),
            L = integer_to_list(Id),
            TPart = case HasSmt of true -> "t" ++ integer_to_list(ThrIdx); false -> "" end,
            Core = integer_to_list(CoreIdx),
            P = integer_to_list(maps:get(package_id, C, 0)),
            case {HasMultiNuma, SubNuma} of
                {true, true} ->
                    N = integer_to_list(undef_zero(maps:get(numa_node, C, 0))),
                    "L" ++ L ++ TPart ++ "c" ++ Core ++ NumaTag ++ N ++ "p" ++ P;
                {true, false} ->
                    N = integer_to_list(undef_zero(maps:get(numa_node, C, 0))),
                    "L" ++ L ++ TPart ++ "c" ++ Core ++ "p" ++ P ++ NumaTag ++ N;
                {false, _} ->
                    "L" ++ L ++ TPart ++ "c" ++ Core ++ "p" ++ P
            end
        end,
        Sorted
    ),
    list_to_binary(string:join(Parts, ":")).

%% ---------------- Formatted Topology Summary ----------------

-spec format_topology(map()) -> binary().
format_topology(#{probe := Probe, host := Host, memory := Mem, isa := Isa, topology := Topo, affinity := Aff}) ->
    BrandLine =
        case maps:get(brand, Host, undefined) of
            undefined -> "";
            B -> io_lib:format("  Brand:    ~s~n", [B])
        end,
    PageStr = case maps:get(page_size, Mem, undefined) of undefined -> "unknown"; PS -> integer_to_list(PS) ++ " B" end,
    LineStr = case maps:get(cache_line_size, Mem, undefined) of undefined -> "unknown"; LS -> integer_to_list(LS) ++ " B" end,
    IsaProf = case maps:get(profile, Isa, undefined) of undefined -> "unknown"; P -> binary_to_list(P) end,
    Header = io_lib:format(
        "Silico.CPU (~s/~s, method=~s)~n"
        "~s"
        "  Memory:   page=~s, cache_line=~s, model=~s~n"
        "  ISA:      profile=~s, features=[~s]~s~s~s~n"
        "  CPUs:     logical=~B, physical=~B, hybrid=~s~n"
        "  Affinity: cpus=~s~s, model=~s~n",
        [
            maps:get(os, Host),
            maps:get(arch, Host),
            maps:get(method, Probe),
            BrandLine,
            PageStr,
            LineStr,
            maps:get(memory_model, Mem, unknown),
            IsaProf,
            string:join([atom_to_list(F) || F <- maps:get(features, Isa, [])], ","),
            format_opt_bits(" vlen=", maps:get(vlen_bits, Isa, undefined)),
            format_opt_bits(" sme_svl=", maps:get(sme_svl_bits, Isa, undefined)),
            format_opt_hz(" cntfrq=", maps:get(cntfrq_hz, Isa, undefined)),
            maps:get(logical_cpus, Topo, 0),
            maps:get(physical_cores, Topo, 0),
            maps:get(is_hybrid, Topo, false),
            format_id_list(maps:get(cpu_ids, Aff, [])),
            format_opt_quota(maps:get(cgroup_cpu_quota, Aff, undefined)),
            maps:get(scheduling_model, Aff, virtual)
        ]
    ),
    TiersStr = [
        "  Perf Levels (fastest-first):\n"
        | [
            io_lib:format(
                "    [~B] ~s cpus=~s phys=~B~s~s~s~n",
                [
                    maps:get(rank, Pl),
                    format_tier_label(Pl),
                    format_id_list(maps:get(cpu_ids, Pl, [])),
                    maps:get(physical_cores, Pl, 0),
                    format_opt_int(" cap=", maps:get(capacity, Pl, undefined)),
                    format_opt_mhz(maps:get(max_freq_khz, Pl, undefined)),
                    format_opt_bytes(" L2=", maps:get(l2_bytes, Pl, undefined))
                ]
            )
            || Pl <- maps:get(perf_levels, Topo, [])
        ]
    ],
    ClustersStr = [
        "  Clusters:\n"
        | [
            io_lib:format(
                "    cluster ~B (tier=~B die=~B~s src=~s): cpus=~s~n",
                [
                    maps:get(id, Cl),
                    maps:get(perf_level_rank, Cl, 0),
                    maps:get(die_id, Cl, 0),
                    format_opt_bin(" type=", maps:get(cluster_type, Cl, undefined)),
                    maps:get(source, Cl, unknown),
                    format_id_list(maps:get(cpu_ids, Cl, []))
                ]
            )
            || Cl <- maps:get(clusters, Topo, [])
        ]
    ],
    iolist_to_binary([Header, TiersStr, ClustersStr]).

format_opt_bits(_Prefix, undefined) -> "";
format_opt_bits(Prefix, Bits) -> Prefix ++ integer_to_list(Bits) ++ "b".

format_opt_hz(_Prefix, undefined) -> "";
format_opt_hz(Prefix, Hz) when Hz >= 1000000, (Hz rem 1000000) =:= 0 ->
    io_lib:format("~s~BMHz", [Prefix, Hz div 1000000]);
format_opt_hz(Prefix, Hz) when Hz >= 1000000 ->
    io_lib:format("~s~.2fMHz", [Prefix, Hz / 1000000.0]);
format_opt_hz(Prefix, Hz) when Hz >= 1000, (Hz rem 1000) =:= 0 ->
    io_lib:format("~s~BkHz", [Prefix, Hz div 1000]);
format_opt_hz(Prefix, Hz) ->
    Prefix ++ integer_to_list(Hz) ++ "Hz".

format_opt_int(_Prefix, undefined) -> "";
format_opt_int(Prefix, N) -> Prefix ++ integer_to_list(N).

format_opt_mhz(undefined) -> "";
format_opt_mhz(Khz) -> io_lib:format(" max=~.2fGHz", [Khz / 1000000.0]).

format_opt_bytes(_Prefix, undefined) -> "";
format_opt_bytes(Prefix, B) when B >= 1048576, (B rem 1048576) =:= 0 ->
    io_lib:format("~s~BMiB", [Prefix, B div 1048576]);
format_opt_bytes(Prefix, B) when B >= 1048576 ->
    io_lib:format("~s~.2fMiB", [Prefix, B / 1048576.0]);
format_opt_bytes(Prefix, B) when B >= 1024, (B rem 1024) =:= 0 ->
    io_lib:format("~s~BKiB", [Prefix, B div 1024]);
format_opt_bytes(Prefix, B) ->
    Prefix ++ integer_to_list(B) ++ "B".

format_opt_bin(_Prefix, undefined) -> "";
format_opt_bin(Prefix, Bin) -> Prefix ++ binary_to_list(Bin).

format_opt_quota(#{effective_cpus := Eff}) when is_number(Eff) ->
    io_lib:format(", quota=~.2f", [float(Eff)]);
format_opt_quota(_) ->
    "".

format_tier_label(Pl) ->
    Role = maps:get(role, Pl, homogeneous),
    case first_defined([maps:get(name, Pl, undefined), maps:get(microarch, Pl, undefined)]) of
        undefined -> atom_to_list(Role);
        Label -> io_lib:format("~s (~s)", [Label, Role])
    end.

format_id_list([]) -> "[]";
format_id_list(Ids) ->
    Sorted = lists:usort(Ids),
    Ranges = collapse_ranges(Sorted),
    "[" ++ string:join(Ranges, ",") ++ "]".

collapse_ranges([]) -> [];
collapse_ranges([H | T]) -> collapse_ranges(T, H, H, []).

collapse_ranges([], Start, End, Acc) ->
    lists:reverse([fmt_range(Start, End) | Acc]);
collapse_ranges([H | T], Start, End, Acc) when H =:= End + 1 ->
    collapse_ranges(T, Start, H, Acc);
collapse_ranges([H | T], Start, End, Acc) ->
    collapse_ranges(T, H, H, [fmt_range(Start, End) | Acc]).

fmt_range(A, A) -> integer_to_list(A);
fmt_range(A, B) -> integer_to_list(A) ++ "-" ++ integer_to_list(B).

%% ---------------- /proc/cpuinfo Parser ----------------

parse_proc_cpuinfo(<<>>) ->
    #{per_cpu => #{}, common_features => [], riscv_isas => [], riscv_harts => [], arm_implementers => []};
parse_proc_cpuinfo(Bin) ->
    NormBin = binary:replace(Bin, <<"\r\n">>, <<"\n">>, [global]),
    Blocks = binary:split(NormBin, <<"\n\n">>, [global, trim_all]),
    {PerCpu, FeatLists, Brand, Vendor, RiscvIsas, RiscvHarts, ArmImpls} = lists:foldl(
        fun(Block, {PAcc, FAcc, BAcc, VAcc, RAcc, HAcc, AAcc}) ->
            KV = parse_cpuinfo_block(Block),
            ProcId = parse_opt_int(maps:get(<<"processor">>, KV, undefined)),
            Brand1 = first_bin(BAcc, sanitize_utf8_bin(maps:get(<<"model name">>, KV, maps:get(<<"hardware">>, KV, undefined)))),
            Vendor1 = first_bin(VAcc, sanitize_utf8_bin(maps:get(<<"vendor_id">>, KV, undefined))),
            HartIsa = maps:get(<<"hart isa">>, KV, undefined),
            GlobalIsa = maps:get(<<"isa">>, KV, undefined),
            EffIsa = first_bin(HartIsa, GlobalIsa),
            Riscv1 =
                case EffIsa of
                    RBin when is_binary(RBin), byte_size(RBin) > 0 -> [RBin | RAcc];
                    _ -> RAcc
                end,
            Uarch = empty_to_undef(maps:get(<<"uarch">>, KV, undefined)),
            MvendorId = parse_opt_pos_hex(maps:get(<<"mvendorid">>, KV, undefined)),
            MarchId = parse_opt_pos_hex(maps:get(<<"marchid">>, KV, undefined)),
            MimpId = parse_opt_pos_hex(maps:get(<<"mimpid">>, KV, undefined)),
            HartInfo0 = maybe_put_def(#{}, uarch, Uarch),
            HartInfo1 = maybe_put_def(HartInfo0, mvendorid, MvendorId),
            HartInfo2 = maybe_put_def(HartInfo1, marchid, MarchId),
            HartInfo = maybe_put_def(HartInfo2, mimpid, MimpId),
            HAcc1 =
                case map_size(HartInfo) > 0 of
                    true -> [{ProcId, HartInfo} | HAcc];
                    false -> HAcc
                end,
            FeatsBin = maps:get(<<"features">>, KV, maps:get(<<"flags">>, KV, undefined)),
            FAcc1 =
                case FeatsBin of
                    FB when is_binary(FB), byte_size(FB) > 0 ->
                        Toks = [list_to_binary(T) || T <- string:tokens(binary_to_list(FB), " \t")],
                        [Toks | FAcc];
                    _ ->
                        FAcc
                end,
            Impl = parse_opt_hex(maps:get(<<"cpu implementer">>, KV, undefined)),
            Part = parse_opt_hex(maps:get(<<"cpu part">>, KV, undefined)),
            ValidImpl =
                case Impl of
                    I0 when is_integer(I0), I0 > 0, I0 =< 16#ff -> I0;
                    _ -> undefined
                end,
            AAcc1 =
                case ValidImpl of
                    undefined -> AAcc;
                    I1 -> [{ProcId, I1} | AAcc]
                end,
            PAcc1 =
                case ProcId of
                    Id when is_integer(Id) ->
                        Info0 =
                            case {ValidImpl, Part} of
                                {I, P} when is_integer(I), is_integer(P), P >= 0, P =< 16#fff ->
                                    #{midr => (I bsl 24) bor (P bsl 4), arm_implementer => I};
                                {I, _} when is_integer(I) ->
                                    #{arm_implementer => I};
                                _ ->
                                    #{}
                            end,
                        Info1 = maps:merge(Info0, HartInfo),
                        Info2 = maybe_put_def(Info1, riscv_isa, EffIsa),
                        PAcc#{Id => Info2};
                    _ ->
                        PAcc
                end,
            {PAcc1, FAcc1, Brand1, Vendor1, Riscv1, HAcc1, AAcc1}
        end,
        {#{}, [], undefined, undefined, [], [], []},
        Blocks
    ),
    CommonFeats = intersect_lists(FeatLists),
    #{
        per_cpu => PerCpu,
        common_features => CommonFeats,
        brand => Brand,
        vendor => Vendor,
        riscv_isas => lists:reverse(RiscvIsas),
        riscv_harts => lists:reverse(RiscvHarts),
        arm_implementers => lists:reverse(ArmImpls)
    }.

parse_cpuinfo_block(Block) ->
    Lines = binary:split(Block, <<"\n">>, [global, trim_all]),
    lists:foldl(
        fun(Line, Acc) ->
            case binary:split(Line, <<":">>) of
                [K, V] ->
                    Key = ascii_lowercase(trim_ascii_ws(K)),
                    Val = trim_ascii_ws(V),
                    Acc#{Key => Val};
                _ ->
                    Acc
            end
        end,
        #{},
        Lines
    ).

intersect_lists([]) ->
    [];
intersect_lists([First | Rest]) ->
    Init = sets:from_list(First),
    Final = lists:foldl(fun(L, Acc) -> sets:intersection(Acc, sets:from_list(L)) end, Init, Rest),
    sets:to_list(Final).

%% ---------------- ARM MIDR_EL1 Decoder ----------------

-spec decode_midr(non_neg_integer()) -> binary() | undefined.
decode_midr(Midr) when is_integer(Midr), Midr > 0 ->
    Impl = (Midr bsr 24) band 16#FF,
    Part = (Midr bsr 4) band 16#FFF,
    decode_arm_part(Impl, Part);
decode_midr(_) ->
    undefined.

-spec decode_midr_vendor(non_neg_integer() | undefined) -> binary() | undefined.
decode_midr_vendor(Midr) when is_integer(Midr), Midr > 0 ->
    decode_arm_implementer((Midr bsr 24) band 16#FF);
decode_midr_vendor(_) ->
    undefined.

%% Verified against ARM Architecture Reference Manual MIDR_EL1 Implementer IDs
%% and Linux kernel arch/arm64/include/asm/cputype.h.
-spec decode_arm_implementer(non_neg_integer() | undefined) -> binary() | undefined.
decode_arm_implementer(16#41) -> <<"ARM">>;
decode_arm_implementer(16#42) -> <<"Broadcom">>;
decode_arm_implementer(16#43) -> <<"Cavium">>;
decode_arm_implementer(16#46) -> <<"Fujitsu">>;
decode_arm_implementer(16#48) -> <<"HiSilicon">>;
decode_arm_implementer(16#4e) -> <<"NVIDIA">>;
decode_arm_implementer(16#50) -> <<"Applied Micro">>;
decode_arm_implementer(16#51) -> <<"Qualcomm">>;
decode_arm_implementer(16#53) -> <<"Samsung">>;
decode_arm_implementer(16#56) -> <<"Marvell">>;
decode_arm_implementer(16#61) -> <<"Apple">>;
decode_arm_implementer(16#6d) -> <<"Microsoft">>;
decode_arm_implementer(16#70) -> <<"Phytium">>;
decode_arm_implementer(16#c0) -> <<"Ampere">>;
decode_arm_implementer(_) -> undefined.

decode_arm_part(16#41, 16#d03) -> <<"Cortex-A53">>;
decode_arm_part(16#41, 16#d04) -> <<"Cortex-A35">>;
decode_arm_part(16#41, 16#d05) -> <<"Cortex-A55">>;
decode_arm_part(16#41, 16#d07) -> <<"Cortex-A57">>;
decode_arm_part(16#41, 16#d08) -> <<"Cortex-A72">>;
decode_arm_part(16#41, 16#d09) -> <<"Cortex-A73">>;
decode_arm_part(16#41, 16#d0a) -> <<"Cortex-A75">>;
decode_arm_part(16#41, 16#d0b) -> <<"Cortex-A76">>;
decode_arm_part(16#41, 16#d0c) -> <<"Neoverse-N1">>;
decode_arm_part(16#41, 16#d0d) -> <<"Cortex-A77">>;
decode_arm_part(16#41, 16#d40) -> <<"Neoverse-V1">>;
decode_arm_part(16#41, 16#d41) -> <<"Cortex-A78">>;
decode_arm_part(16#41, 16#d44) -> <<"Cortex-X1">>;
decode_arm_part(16#41, 16#d46) -> <<"Cortex-A510">>;
decode_arm_part(16#41, 16#d47) -> <<"Cortex-A710">>;
decode_arm_part(16#41, 16#d48) -> <<"Cortex-X2">>;
decode_arm_part(16#41, 16#d49) -> <<"Neoverse-N2">>;
decode_arm_part(16#41, 16#d4a) -> <<"Neoverse-E1">>;
decode_arm_part(16#41, 16#d4b) -> <<"Cortex-A78C">>;
decode_arm_part(16#41, 16#d4d) -> <<"Cortex-A715">>;
decode_arm_part(16#41, 16#d4e) -> <<"Cortex-X3">>;
decode_arm_part(16#41, 16#d4f) -> <<"Neoverse-V2">>;
decode_arm_part(16#41, 16#d80) -> <<"Cortex-A520">>;
decode_arm_part(16#41, 16#d81) -> <<"Cortex-A720">>;
decode_arm_part(16#41, 16#d82) -> <<"Cortex-X4">>;
decode_arm_part(16#41, 16#d84) -> <<"Neoverse-V3">>;
decode_arm_part(16#41, 16#d85) -> <<"Cortex-X925">>;
decode_arm_part(16#41, 16#d87) -> <<"Cortex-A725">>;
decode_arm_part(16#41, 16#d8e) -> <<"Neoverse-N3">>;
decode_arm_part(16#4e, 16#000) -> <<"Denver">>;
decode_arm_part(16#4e, 16#003) -> <<"Denver 2">>;
decode_arm_part(16#4e, 16#004) -> <<"Carmel">>;
decode_arm_part(16#51, 16#001) -> <<"Qualcomm Oryon">>;
decode_arm_part(16#c0, 16#ac3) -> <<"AmpereOne">>;
decode_arm_part(16#c0, 16#ac4) -> <<"AmpereOne-M">>;
decode_arm_part(_, _) -> undefined.

%% ---------------- RISC-V Vendor & Microarchitecture Decoders ----------------

%% Verified against JEDEC JEP106 (((bank_1based - 1) << 7) | offset) and Linux kernel
%% arch/riscv/include/asm/vendorid_list.h + tools/perf/pmu-events/arch/riscv/mapfile.csv.
-spec decode_riscv_mvendorid(non_neg_integer() | undefined) -> binary() | undefined.
decode_riscv_mvendorid(16#029) -> <<"Microchip">>;
decode_riscv_mvendorid(16#127) -> <<"MIPS">>;
decode_riscv_mvendorid(16#31e) -> <<"Andes">>;
decode_riscv_mvendorid(16#489) -> <<"SiFive">>;
decode_riscv_mvendorid(16#4b5) -> <<"Canaan">>;
decode_riscv_mvendorid(16#5b7) -> <<"T-Head">>;
decode_riscv_mvendorid(16#602) -> <<"OpenHW Group">>;
decode_riscv_mvendorid(16#61f) -> <<"Ventana">>;
decode_riscv_mvendorid(16#62c) -> <<"ESWIN">>;
decode_riscv_mvendorid(16#67e) -> <<"StarFive">>;
decode_riscv_mvendorid(16#6cf) -> <<"Rivos">>;
decode_riscv_mvendorid(16#710) -> <<"SpacemiT">>;
decode_riscv_mvendorid(16#7a1) -> <<"Tenstorrent">>;
decode_riscv_mvendorid(16#804) -> <<"Tenstorrent">>;
decode_riscv_mvendorid(16#8e0) -> <<"SOPHGO">>;
decode_riscv_mvendorid(_) -> undefined.

decode_riscv_vendor_from_uarch(Uarch) ->
    case sanitize_utf8_bin(Uarch) of
        undefined ->
            undefined;
        Clean ->
            case binary:split(Clean, <<",">>) of
                [Prefix, _Rest] ->
                    case sanitize_utf8_bin(Prefix) of
                        undefined ->
                            undefined;
                        CleanPrefix ->
                            case ascii_lowercase(CleanPrefix) of
                                <<"riscv">> -> undefined;
                                <<"sifive">> -> <<"SiFive">>;
                                <<"thead">> -> <<"T-Head">>;
                                <<"t-head">> -> <<"T-Head">>;
                                <<"xuantie">> -> <<"T-Head">>;
                                <<"spacemit">> -> <<"SpacemiT">>;
                                <<"andes">> -> <<"Andes">>;
                                <<"andestech">> -> <<"Andes">>;
                                <<"starfive">> -> <<"StarFive">>;
                                <<"ventana">> -> <<"Ventana">>;
                                <<"rivos">> -> <<"Rivos">>;
                                <<"mips">> -> <<"MIPS">>;
                                <<"microchip">> -> <<"Microchip">>;
                                <<"canaan">> -> <<"Canaan">>;
                                <<"eswin">> -> <<"ESWIN">>;
                                <<"tenstorrent">> -> <<"Tenstorrent">>;
                                <<"sophgo">> -> <<"SOPHGO">>;
                                <<"openhwgroup">> -> <<"OpenHW Group">>;
                                <<"xiangshan">> -> <<"XiangShan">>;
                                _ ->
                                    case CleanPrefix of
                                        <<C, Tail/binary>> when C >= $a, C =< $z ->
                                            <<(C - 32), Tail/binary>>;
                                        _ ->
                                            CleanPrefix
                                    end
                            end
                    end;
                _ ->
                    undefined
            end
    end.

-spec decode_riscv_microarch(binary() | undefined, non_neg_integer() | undefined, non_neg_integer() | undefined) ->
    binary() | undefined.
decode_riscv_microarch(Uarch, MvendorId, MarchId) ->
    decode_riscv_microarch(riscv64, Uarch, MvendorId, MarchId).

-spec decode_riscv_microarch(atom(), binary() | undefined, non_neg_integer() | undefined, non_neg_integer() | undefined) ->
    binary() | undefined.
decode_riscv_microarch(Arch, Uarch, MvendorId, MarchId) ->
    case decode_riscv_uarch(Uarch) of
        undefined -> decode_riscv_marchid(Arch, MvendorId, MarchId);
        Name -> Name
    end.

decode_riscv_uarch(Uarch) ->
    case sanitize_utf8_bin(Uarch) of
        undefined ->
            undefined;
        Clean ->
            case ascii_lowercase(Clean) of
                <<"riscv">> -> undefined;
                <<"sifive,u74-mc">> -> <<"SiFive U74-MC">>;
                <<"sifive,u74">> -> <<"SiFive U74">>;
                <<"sifive,u54-mc">> -> <<"SiFive U54-MC">>;
                <<"sifive,u54">> -> <<"SiFive U54">>;
                <<"sifive,s7">> -> <<"SiFive S7">>;
                <<"sifive,s76">> -> <<"SiFive S76">>;
                <<"sifive,p550">> -> <<"SiFive P550">>;
                <<"sifive,p650">> -> <<"SiFive P650">>;
                <<"sifive,p670">> -> <<"SiFive P670">>;
                <<"sifive,p870">> -> <<"SiFive P870">>;
                <<"sifive,x280">> -> <<"SiFive X280">>;
                <<"spacemit,x60">> -> <<"SpacemiT X60">>;
                <<"spacemit,x100">> -> <<"SpacemiT X100">>;
                <<"thead,c906">> -> <<"T-Head C906">>;
                <<"thead,c908">> -> <<"T-Head C908">>;
                <<"thead,c910">> -> <<"T-Head C910">>;
                <<"thead,c920">> -> <<"T-Head C920">>;
                <<"xuantie,c906">> -> <<"T-Head C906">>;
                <<"xuantie,c908">> -> <<"T-Head C908">>;
                <<"xuantie,c910">> -> <<"T-Head C910">>;
                <<"xuantie,c920">> -> <<"T-Head C920">>;
                <<"starfive,dubhe-80">> -> <<"StarFive Dubhe-80">>;
                <<"starfive,dubhe-90">> -> <<"StarFive Dubhe-90">>;
                <<"andestech,ax45">> -> <<"Andes AX45">>;
                <<"andes,ax45">> -> <<"Andes AX45">>;
                <<"andestech,ax45mp">> -> <<"Andes AX45MP">>;
                <<"andes,ax45mp">> -> <<"Andes AX45MP">>;
                <<"ventana,veyron-v1">> -> <<"Ventana Veyron-V1">>;
                <<"tenstorrent,ascalon">> -> <<"Tenstorrent Ascalon">>;
                <<"xiangshan,nanhu">> -> <<"XiangShan Nanhu">>;
                <<"xiangshan,kunminghu">> -> <<"XiangShan Kunminghu">>;
                _ -> Clean
            end
    end.

-spec decode_riscv_marchid(atom(), non_neg_integer() | undefined, non_neg_integer() | undefined) ->
    binary() | undefined.
decode_riscv_marchid(riscv64, 16#489, 16#8000000000000007) -> <<"SiFive 7-Series">>;
decode_riscv_marchid(riscv32, 16#489, 16#80000007) -> <<"SiFive 7-Series">>;
decode_riscv_marchid(riscv64, 16#489, 16#8000000000000008) -> <<"SiFive P550">>;
decode_riscv_marchid(riscv32, 16#489, 16#80000008) -> <<"SiFive P550">>;
decode_riscv_marchid(riscv64, 16#710, 16#8000000058000001) -> <<"SpacemiT X60">>;
decode_riscv_marchid(riscv64, 16#31e, 16#8000000000008a45) -> <<"Andes AX45">>;
decode_riscv_marchid(riscv64, 16#67e, 16#80000000db000080) -> <<"StarFive Dubhe-80">>;
decode_riscv_marchid(riscv64, 16#67e, 16#80000000db000090) -> <<"StarFive Dubhe-90">>;
%% Open-source architecture IDs (MSB = 0) are allocated globally independent of mvendorid.
decode_riscv_marchid(Arch, _MvendorId, 16#3) when Arch =:= riscv64; Arch =:= riscv32 -> <<"CVA6">>;
decode_riscv_marchid(_, _, _) -> undefined.

%% ---------------- Size & Generic Helpers ----------------

-spec parse_size_bytes(binary() | string() | integer() | undefined) -> non_neg_integer() | undefined.
parse_size_bytes(undefined) -> undefined;
parse_size_bytes(N) when is_integer(N), N >= 0 -> N;
parse_size_bytes(Bin) when is_binary(Bin) -> parse_size_bytes(binary_to_list(Bin));
parse_size_bytes(Str) when is_list(Str) ->
    T = string:trim(Str),
    case T of
        "" -> undefined;
        _ ->
            Last = lists:last(T),
            {NumStr, Mult} =
                case Last of
                    $K -> {lists:droplast(T), 1024};
                    $k -> {lists:droplast(T), 1024};
                    $M -> {lists:droplast(T), 1048576};
                    $m -> {lists:droplast(T), 1048576};
                    $G -> {lists:droplast(T), 1073741824};
                    $g -> {lists:droplast(T), 1073741824};
                    _ -> {T, 1}
                end,
            try list_to_integer(string:trim(NumStr)) * Mult of
                V when V >= 0 -> V;
                _ -> undefined
            catch
                _:_ -> undefined
            end
    end.

group_by(KeyFn, List) ->
    Map = lists:foldl(
        fun(Item, Acc) ->
            K = KeyFn(Item),
            maps:update_with(K, fun(Vs) -> [Item | Vs] end, [Item], Acc)
        end,
        #{},
        List
    ),
    [{K, lists:reverse(Vs)} || {K, Vs} <- maps:to_list(Map)].

chunk_list([], _N) -> [];
chunk_list(List, N) when N > 0 ->
    {H, T} = safe_split(N, List),
    [H | chunk_list(T, N)].

safe_split(N, List) when length(List) =< N -> {List, []};
safe_split(N, List) -> lists:split(N, List).

is_subset(Sub, Super) ->
    Set = sets:from_list(Super),
    lists:all(fun(E) -> sets:is_element(E, Set) end, Sub).

undef_zero(undefined) -> 0;
undef_zero(N) when is_integer(N) -> N.

first_defined([]) -> undefined;
first_defined([undefined | Rest]) -> first_defined(Rest);
first_defined([V | _]) -> V.

max_defined(List) ->
    case [V || V <- List, is_integer(V)] of
        [] -> undefined;
        Nums -> lists:max(Nums)
    end.

min_defined(List) ->
    case [V || V <- List, is_integer(V)] of
        [] -> undefined;
        Nums -> lists:min(Nums)
    end.

empty_to_undef(undefined) -> undefined;
empty_to_undef(<<>>) -> undefined;
empty_to_undef(B) -> B.

maybe_put_def(Map, _Key, undefined) -> Map;
maybe_put_def(Map, Key, Val) -> Map#{Key => Val}.

strip_undefined(Map) when is_map(Map) ->
    maps:fold(
        fun
            (_K, undefined, Acc) -> Acc;
            (K, V, Acc) -> Acc#{K => strip_undefined(V)}
        end,
        #{},
        Map
    );
strip_undefined(List) when is_list(List) ->
    [strip_undefined(E) || E <- List];
strip_undefined(Other) ->
    Other.

first_bin(A, _B) when is_binary(A), byte_size(A) > 0 -> A;
first_bin(_A, B) when is_binary(B), byte_size(B) > 0 -> B;
first_bin(_, _) -> undefined.

parse_opt_int(undefined) -> undefined;
parse_opt_int(Bin) ->
    try list_to_integer(string:trim(binary_to_list(Bin))) catch _:_ -> undefined end.

parse_opt_hex(undefined) -> undefined;
parse_opt_hex(Bin) when is_binary(Bin) ->
    case string:trim(binary_to_list(Bin)) of
        "0x" ++ H -> parse_hex_digits(H);
        "0X" ++ H -> parse_hex_digits(H);
        _ -> undefined
    end;
parse_opt_hex(_) ->
    undefined.

parse_hex_digits([]) ->
    undefined;
parse_hex_digits(H) ->
    case lists:all(fun is_hex_digit/1, H) of
        true ->
            try list_to_integer(H, 16) of
                V when V >= 0, V =< 16#ffffffffffffffff -> V;
                _ -> undefined
            catch
                _:_ -> undefined
            end;
        false ->
            undefined
    end.

is_hex_digit(C) ->
    (C >= $0 andalso C =< $9) orelse
    (C >= $a andalso C =< $f) orelse
    (C >= $A andalso C =< $F).

parse_opt_pos_hex(Bin) ->
    case parse_opt_hex(Bin) of
        V when is_integer(V), V > 0 -> V;
        _ -> undefined
    end.
