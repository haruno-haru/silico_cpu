-module(silico_cpu).

-export([
    topology/0,
    topology/1,
    capabilities/0,
    capabilities/1,
    perf_levels/0,
    perf_levels/1,
    clusters/0,
    clusters/1,
    caches/0,
    caches/1,
    isa/0,
    isa/1,
    affinity/0,
    affinity/1,
    logical_cpu/2,
    has_feature/2,
    format_topology/0,
    format_topology/1,
    beam_sct/0,
    beam_sct/1,
    nif_loaded/0,
    normalize_raw/2
]).

-define(SNAPSHOT_VSN, 1).

-type method_opt() :: auto | nif | pure_erlang | beam.
-type opts() :: #{method => method_opt(), force_refresh => boolean()}.

-spec nif_loaded() -> boolean().
nif_loaded() ->
    (not silico_cpu_nif:nif_disabled()) andalso silico_cpu_nif:is_loaded().

-spec topology() -> {ok, map()} | {error, term()}.
topology() ->
    topology(#{}).

-spec topology(opts()) -> {ok, map()} | {error, term()}.
topology(Opts) when is_map(Opts) ->
    case validate_opts(Opts) of
        {ok, Method, false} -> cached(Method);
        {ok, Method, true} -> refresh(Method);
        {error, _} = Err -> Err
    end.

-spec normalize_raw(map(), nif | pure_erlang | beam) -> map().
normalize_raw(Raw, Method) ->
    silico_cpu_normalize:normalize(Raw, Method).

-spec capabilities() -> {ok, map()} | {error, term()}.
capabilities() ->
    capabilities(#{}).

-spec capabilities(map()) -> {ok, map()} | {error, term()}.
capabilities(#{probe := _, host := _, memory := _, isa := _, topology := _, affinity := _} = Topo) ->
    {ok, silico_cpu_normalize:capabilities(Topo)};
capabilities(Opts) when is_map(Opts) ->
    case topology(Opts) of
        {ok, Topo} -> {ok, silico_cpu_normalize:capabilities(Topo)};
        Err -> Err
    end.

-spec perf_levels() -> {ok, [map()]} | {error, term()}.
perf_levels() -> perf_levels(#{}).

-spec perf_levels(map()) -> {ok, [map()]} | {error, term()}.
perf_levels(#{topology := #{perf_levels := Pl}}) -> {ok, Pl};
perf_levels(Opts) when is_map(Opts) ->
    case topology(Opts) of
        {ok, #{topology := #{perf_levels := Pl}}} -> {ok, Pl};
        Err -> Err
    end.

-spec clusters() -> {ok, [map()]} | {error, term()}.
clusters() -> clusters(#{}).

-spec clusters(map()) -> {ok, [map()]} | {error, term()}.
clusters(#{topology := #{clusters := Cl}}) -> {ok, Cl};
clusters(Opts) when is_map(Opts) ->
    case topology(Opts) of
        {ok, #{topology := #{clusters := Cl}}} -> {ok, Cl};
        Err -> Err
    end.

-spec caches() -> {ok, [map()]} | {error, term()}.
caches() -> caches(#{}).

-spec caches(map()) -> {ok, [map()]} | {error, term()}.
caches(#{topology := #{caches := Ca}}) -> {ok, Ca};
caches(Opts) when is_map(Opts) ->
    case topology(Opts) of
        {ok, #{topology := #{caches := Ca}}} -> {ok, Ca};
        Err -> Err
    end.

-spec isa() -> {ok, map()} | {error, term()}.
isa() -> isa(#{}).

-spec isa(map()) -> {ok, map()} | {error, term()}.
isa(#{isa := #{features := _} = Isa}) -> {ok, Isa};
isa(Opts) when is_map(Opts) ->
    case topology(Opts) of
        {ok, #{isa := Isa}} -> {ok, Isa};
        Err -> Err
    end.

%% Always probes live when called with options (affinity, cgroup quotas, and
%% schedulers_online change at runtime). Passing a Topology snapshot reads from it.
-spec affinity() -> {ok, map()} | {error, term()}.
affinity() -> affinity(#{}).

-spec affinity(map()) -> {ok, map()} | {error, term()}.
affinity(#{affinity := #{cpu_ids := _} = Aff}) ->
    {ok, Aff};
affinity(Opts) when is_map(Opts) ->
    case validate_opts(Opts) of
        {ok, Method, _Force} ->
            case probe(Method) of
                {ok, #{affinity := Aff}} -> {ok, Aff};
                Err -> Err
            end;
        {error, _} = Err ->
            Err
    end.

-spec logical_cpu(map(), non_neg_integer()) -> {ok, map()} | error.
logical_cpu(#{topology := #{cpus := Cpus}}, CpuId) when is_integer(CpuId), CpuId >= 0 ->
    find_cpu_by_id(Cpus, CpuId);
logical_cpu(_, _) ->
    error.

-spec has_feature(map(), atom() | binary()) -> boolean().
has_feature(#{isa := #{features := Feats}}, Feat) when is_atom(Feat) ->
    lists:member(Feat, Feats);
has_feature(#{isa := #{features := Feats}}, Feat) when is_binary(Feat) ->
    lists:any(fun(A) -> is_atom(A) andalso atom_to_binary(A, utf8) =:= Feat end, Feats);
has_feature(_, _) ->
    false.

-spec format_topology() -> {ok, binary()} | {error, term()}.
format_topology() -> format_topology(#{}).

-spec format_topology(map()) -> {ok, binary()} | {error, term()}.
format_topology(#{probe := _, host := _, memory := _, isa := _, topology := _, affinity := _} = Topo) ->
    {ok, silico_cpu_normalize:format_topology(Topo)};
format_topology(Opts) when is_map(Opts) ->
    case topology(Opts) of
        {ok, Topo} -> {ok, silico_cpu_normalize:format_topology(Topo)};
        Err -> Err
    end.

-spec beam_sct() -> {ok, binary()} | {error, term()}.
beam_sct() -> beam_sct(#{}).

-spec beam_sct(map()) -> {ok, binary()} | {error, term()}.
beam_sct(#{topology := #{cpus := _}} = Topo) ->
    {ok, silico_cpu_normalize:beam_sct(Topo)};
beam_sct(Opts) when is_map(Opts) ->
    case topology(Opts) of
        {ok, Topo} -> {ok, silico_cpu_normalize:beam_sct(Topo)};
        Err -> Err
    end.

%% ---------------- Option Validation & Versioned Cache ----------------

validate_opts(Opts) ->
    Unknown = lists:sort([K || K <- maps:keys(Opts), K =/= method, K =/= force_refresh]),
    case Unknown of
        [_ | _] ->
            {error, {unknown_options, Unknown}};
        [] ->
            Method = maps:get(method, Opts, auto),
            Force = maps:get(force_refresh, Opts, false),
            case validate_method(Method) of
                ok ->
                    case is_boolean(Force) of
                        true -> {ok, Method, Force};
                        false -> {error, {invalid_option, {force_refresh, Force}}}
                    end;
                Err ->
                    Err
            end
    end.

validate_method(auto) -> ok;
validate_method(nif) -> ok;
validate_method(pure_erlang) -> ok;
validate_method(beam) -> ok;
validate_method(Other) -> {error, {invalid_method, Other}}.

cache_key(Method) ->
    {silico_cpu, ?SNAPSHOT_VSN, Method}.

cached(Method) ->
    Key = cache_key(Method),
    Expected = expected_method(Method),
    case persistent_term:get(Key, undefined) of
        #{probe := #{method := Got}} = Topo when Got =:= Expected ->
            {ok, Topo};
        _ ->
            refresh(Method)
    end.

refresh(Method) ->
    case probe(Method) of
        {ok, Topo} = Ok ->
            store(Method, Topo),
            Ok;
        Err ->
            Err
    end.

store(Method, #{probe := #{method := Got}} = Topo) ->
    Key = cache_key(Method),
    case Got =:= expected_method(Method) andalso persistent_term:get(Key, undefined) =/= Topo of
        true -> persistent_term:put(Key, Topo);
        false -> ok
    end.

expected_method(auto) ->
    case nif_loaded() of
        true -> nif;
        false -> expected_method(pure_erlang)
    end;
expected_method(pure_erlang) ->
    case os:type() of
        {unix, linux} -> pure_erlang;
        {unix, darwin} -> pure_erlang;
        _ -> beam
    end;
expected_method(nif) ->
    nif;
expected_method(beam) ->
    beam.

probe(auto) ->
    probe_auto();
probe(nif) ->
    case silico_cpu_nif:nif_disabled() of
        true ->
            {error, nif_not_loaded};
        false ->
            case silico_cpu_nif:probe_raw() of
                {ok, Raw} -> {ok, silico_cpu_normalize:normalize(Raw, nif)};
                {error, Reason} -> {error, Reason}
            end
    end;
probe(pure_erlang) ->
    probe_pure_erlang();
probe(beam) ->
    fallback_beam().

probe_auto() ->
    case silico_cpu_nif:nif_disabled() of
        true ->
            probe_pure_erlang();
        false ->
            case silico_cpu_nif:probe_raw() of
                {ok, Raw} ->
                    {ok, silico_cpu_normalize:normalize(Raw, nif)};
                {error, _} ->
                    probe_pure_erlang()
            end
    end.

probe_pure_erlang() ->
    case os:type() of
        {unix, linux} ->
            case silico_cpu_linux_pure:probe_raw() of
                {ok, Raw} -> {ok, silico_cpu_normalize:normalize(Raw, pure_erlang)};
                {error, _} -> fallback_beam()
            end;
        {unix, darwin} ->
            case silico_cpu_darwin_pure:probe_raw() of
                {ok, Raw} -> {ok, silico_cpu_normalize:normalize(Raw, pure_erlang)};
                {error, _} -> fallback_beam()
            end;
        _ ->
            fallback_beam()
    end.

fallback_beam() ->
    {ok, Raw} = silico_cpu_beam:probe_raw(),
    {ok, silico_cpu_normalize:normalize(Raw, beam)}.

find_cpu_by_id([], _Id) ->
    error;
find_cpu_by_id([#{id := Id} = Cpu | _], Id) ->
    {ok, Cpu};
find_cpu_by_id([_ | Rest], Id) ->
    find_cpu_by_id(Rest, Id).
