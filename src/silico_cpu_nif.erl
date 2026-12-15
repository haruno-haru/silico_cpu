-module(silico_cpu_nif).

-export([is_loaded/0, probe_raw/0, nif_disabled/0, resolve_nif_disabled/2]).

-on_load(init/0).

-spec init() -> ok.
init() ->
    Disabled =
        try
            nif_disabled()
        catch
            _:_ -> false
        end,
    case Disabled of
        true ->
            ok;
        false ->
            case find_nif_path() of
                {ok, Path} ->
                    _ = erlang:load_nif(Path, 0),
                    ok;
                error ->
                    ok
            end
    end.

-spec is_loaded() -> boolean().
is_loaded() ->
    false.

-spec probe_raw() -> {ok, map()} | {error, term()}.
probe_raw() ->
    {error, nif_not_loaded}.

-spec nif_disabled() -> boolean().
nif_disabled() ->
    Env = #{
        no_nif => os:getenv("SILICO_CPU_NO_NIF"),
        pure_erlang => os:getenv("SILICO_CPU_PURE_ERLANG"),
        mix_target => os:getenv("MIX_TARGET"),
        rebar_target => os:getenv("REBAR_TARGET")
    },
    AppNif = application:get_env(silico_cpu, nif, true),
    resolve_nif_disabled(Env, AppNif).

%% Precedence (highest to lowest):
%% 1. SILICO_CPU_NO_NIF (1/true/yes -> disabled; 0/false/no -> enabled, overrides config/wasm)
%% 2. SILICO_CPU_PURE_ERLANG (same tri-state)
%% 3. Wasm cross-target env vars (MIX_TARGET / REBAR_TARGET)
%% 4. Application config {silico_cpu, [{nif, false}]}
%% 5. Default: enabled (false)
-spec resolve_nif_disabled(map(), term()) -> boolean().
resolve_nif_disabled(Env, AppNif) ->
    case parse_env_bool(maps:get(no_nif, Env, false)) of
        {ok, Disabled} ->
            Disabled;
        unset ->
            case parse_env_bool(maps:get(pure_erlang, Env, false)) of
                {ok, Disabled} ->
                    Disabled;
                unset ->
                    case is_wasm_target(Env) of
                        true -> true;
                        false -> AppNif =:= false
                    end
            end
    end.

parse_env_bool(false) ->
    unset;
parse_env_bool(undefined) ->
    unset;
parse_env_bool(Val) when is_list(Val) ->
    case string:lowercase(string:trim(Val)) of
        "" -> unset;
        "1" -> {ok, true};
        "true" -> {ok, true};
        "yes" -> {ok, true};
        "0" -> {ok, false};
        "false" -> {ok, false};
        "no" -> {ok, false};
        _ -> unset
    end;
parse_env_bool(_) ->
    unset.

is_wasm_target(Env) ->
    lists:any(
        fun(Key) ->
            case maps:get(Key, Env, false) of
                Val when is_list(Val) ->
                    string:find(string:lowercase(Val), "wasm") =/= nomatch;
                _ ->
                    false
            end
        end,
        [mix_target, rebar_target]
    ).

find_nif_path() ->
    case code:priv_dir(silico_cpu) of
        {error, _} ->
            case code:which(?MODULE) of
                Filename when is_list(Filename) ->
                    EbinDir = filename:dirname(Filename),
                    AppDir = filename:dirname(EbinDir),
                    {ok, filename:join([AppDir, "priv", "silico_cpu_nif"])};
                _ ->
                    error
            end;
        PrivDir ->
            {ok, filename:join(PrivDir, "silico_cpu_nif")}
    end.
