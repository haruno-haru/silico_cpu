#!/usr/bin/env escript
%%! -noshell
-module(fetch_nif).
-mode(compile).

-export([
    main/1,
    fetch_into/2,
    detect_target/2,
    nif_abi_compatible/1,
    parse_checksums/1,
    parse_proxy_uri/1,
    host_bypassed/2,
    extract_so_from_tar_gz/1,
    sha256_hex/1,
    read_app_version/1,
    is_cross_compiling/1
]).

-define(PREBUILT_NIF_ABI, "2.16").
-define(DEFAULT_REPO_URL, "https://github.com/haruno-haru/silico_cpu/releases/download").
-define(MAX_REDIRECTS, 5).
-define(MAX_DOWNLOAD_BYTES, 4 * 1024 * 1024).
-define(CONNECT_TIMEOUT_MS, 15000).
-define(REQUEST_TIMEOUT_MS, 30000).

main([PrivDir]) ->
    ScriptPath = escript:script_name(),
    RootDir = filename:dirname(filename:dirname(filename:absname(ScriptPath))),
    case fetch_into(RootDir, PrivDir) of
        ok ->
            halt(0);
        {skip, Reason} ->
            io:format("[silico_cpu] Prebuilt NIF skipped (~s)~n", [Reason]),
            halt(1);
        {error, Reason} ->
            io:format("[silico_cpu] Prebuilt NIF unavailable (~s)~n", [Reason]),
            halt(1)
    end;
main(_) ->
    io:format(standard_error, "usage: fetch_nif.erl <priv_dir>~n", []),
    halt(2).

-spec fetch_into(string(), string()) -> ok | {skip, string()} | {error, string()}.
fetch_into(RootDir, PrivDir) ->
    Env = current_env(),
    case env_truthy(maps:get(build_from_source, Env, "")) of
        true ->
            {skip, "SILICO_CPU_BUILD_FROM_SOURCE enabled"};
        false ->
            case is_cross_compiling(Env) of
                true ->
                    {skip, "cross-compilation detected"};
                false ->
                    fetch_host_prebuilt(RootDir, PrivDir, Env)
            end
    end.

fetch_host_prebuilt(RootDir, PrivDir, Env) ->
    NifVsn = erlang:system_info(nif_version),
    case nif_abi_compatible(NifVsn) of
        false ->
            {skip, "incompatible runtime NIF ABI " ++ NifVsn};
        true ->
            case detect_host_target() of
                {error, Reason} ->
                    {skip, Reason};
                {ok, Target} ->
                    Filename = "silico_cpu-nif-" ++ ?PREBUILT_NIF_ABI ++ "-" ++ Target ++ ".tar.gz",
                    ChecksumPath = filename:join(RootDir, "checksums.sha256"),
                    case lookup_checksum(ChecksumPath, Filename) of
                        {error, Reason} ->
                            {skip, Reason};
                        {ok, ExpectedSha} ->
                            install_verified_tarball(RootDir, PrivDir, Filename, ExpectedSha, Env)
                    end
            end
    end.

install_verified_tarball(RootDir, PrivDir, Filename, ExpectedSha, Env) ->
    CacheDir = resolve_cache_dir(Env),
    CacheFile = filename:join(CacheDir, ExpectedSha ++ "-" ++ Filename),
    case read_verified_cache(CacheFile, ExpectedSha) of
        {ok, TarGzBin} ->
            install_tarball_bytes(PrivDir, TarGzBin, "cache");
        miss ->
            case resolve_download_url(RootDir, Filename, Env) of
                {error, Reason} ->
                    {error, Reason};
                {ok, Url} ->
                    case download_url(Url, Env) of
                        {error, Reason} ->
                            {error, Reason};
                        {ok, TarGzBin} ->
                            ActualSha = sha256_hex(TarGzBin),
                            case ActualSha =:= ExpectedSha of
                                false ->
                                    {error, "SHA-256 mismatch for " ++ Filename};
                                true ->
                                    maybe_store_cache(CacheFile, TarGzBin),
                                    install_tarball_bytes(PrivDir, TarGzBin, Url)
                            end
                    end
            end
    end.

install_tarball_bytes(PrivDir, TarGzBin, Source) ->
    case extract_so_from_tar_gz(TarGzBin) of
        {error, Reason} ->
            {error, Reason};
        {ok, SoBin} ->
            DestPath = filename:join(PrivDir, "silico_cpu_nif.so"),
            case atomic_write_exec(DestPath, SoBin) of
                ok ->
                    io:format("[silico_cpu] Installed verified prebuilt NIF from ~s~n", [Source]),
                    ok;
                {error, Reason} ->
                    {error, Reason}
            end
    end.

%% ---------------- Target & ABI Detection ----------------

-spec nif_abi_compatible(string()) -> boolean().
nif_abi_compatible(Str) when is_list(Str) ->
    case string:split(string:trim(Str), ".") of
        [MajStr, MinStr] ->
            try {list_to_integer(MajStr), list_to_integer(MinStr)} of
                {2, Min} when Min >= 16 -> true;
                _ -> false
            catch
                _:_ -> false
            end;
        _ ->
            false
    end;
nif_abi_compatible(_) ->
    false.

detect_host_target() ->
    SysArch = erlang:system_info(system_architecture),
    Libc = detect_linux_libc(os:type()),
    detect_target({os:type(), Libc}, SysArch).

-spec detect_target({{atom(), atom()}, gnu | musl | none}, string()) ->
    {ok, string()} | {error, string()}.
detect_target({{unix, darwin}, _}, SysArch) ->
    case normalize_arch(SysArch) of
        {ok, Arch} -> {ok, Arch ++ "-apple-darwin"};
        error -> {error, "unsupported macOS architecture: " ++ SysArch}
    end;
detect_target({{unix, linux}, Libc}, SysArch) when Libc =:= gnu; Libc =:= musl ->
    case normalize_arch(SysArch) of
        {ok, Arch} -> {ok, Arch ++ "-linux-" ++ atom_to_list(Libc)};
        error -> {error, "unsupported Linux architecture: " ++ SysArch}
    end;
detect_target({OsType, _}, _SysArch) ->
    {error, io_lib:format("unsupported platform: ~p", [OsType])}.

normalize_arch(SysArch) ->
    Lower = string:lowercase(SysArch),
    case {has_sub(Lower, "aarch64") orelse has_sub(Lower, "arm64"),
          has_sub(Lower, "x86_64") orelse has_sub(Lower, "amd64")} of
        {true, _} -> {ok, "aarch64"};
        {_, true} -> {ok, "x86_64"};
        _ -> error
    end.

detect_linux_libc({unix, linux}) ->
    case prim_file:read_file("/proc/self/maps") of
        {ok, Bin} ->
            case binary:match(Bin, [<<"ld-musl">>, <<"libc.musl">>]) of
                nomatch -> gnu;
                _ -> musl
            end;
        _ ->
            case filelib:wildcard("/lib/ld-musl-*.so.1") of
                [_ | _] -> musl;
                [] -> gnu
            end
    end;
detect_linux_libc(_) ->
    none.

%% ---------------- Checksums & Tar Extraction ----------------

lookup_checksum(Path, Filename) ->
    case file:read_file(Path) of
        {ok, Bin} ->
            Map = parse_checksums(Bin),
            case maps:get(Filename, Map, undefined) of
                undefined -> {error, "no checksum entry for " ++ Filename};
                Sha -> {ok, Sha}
            end;
        {error, enoent} ->
            {error, "checksums.sha256 not found"};
        {error, Reason} ->
            {error, io_lib:format("failed to read checksums.sha256: ~p", [Reason])}
    end.

-spec parse_checksums(binary()) -> #{string() => string()}.
parse_checksums(Bin) when is_binary(Bin) ->
    Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global, trim_all]),
    lists:foldl(fun parse_checksum_line/2, #{}, Lines).

parse_checksum_line(LineBin, Acc) ->
    Line = string:trim(binary_to_list(LineBin)),
    case Line of
        "" ->
            Acc;
        [$# | _] ->
            Acc;
        _ ->
            case string:tokens(Line, " \t") of
                [Hex0, File0] ->
                    Hex = string:lowercase(Hex0),
                    File =
                        case File0 of
                            [$* | Rest] -> Rest;
                            _ -> File0
                        end,
                    case is_valid_sha256(Hex) andalso File =/= "" of
                        true -> Acc#{File => Hex};
                        false -> Acc
                    end;
                _ ->
                    Acc
            end
    end.

is_valid_sha256(Hex) when length(Hex) =:= 64 ->
    lists:all(
        fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,
        Hex
    );
is_valid_sha256(_) ->
    false.

-spec sha256_hex(binary()) -> string().
sha256_hex(Bin) when is_binary(Bin) ->
    Digest = crypto:hash(sha256, Bin),
    lists:flatten([io_lib:format("~2.16.0b", [B]) || <<B:8>> <= Digest]).

-spec extract_so_from_tar_gz(binary()) -> {ok, binary()} | {error, string()}.
extract_so_from_tar_gz(TarGzBin) when is_binary(TarGzBin) ->
    case erl_tar:extract({binary, TarGzBin}, [compressed, memory]) of
        {ok, Entries} ->
            case find_safe_so(Entries) of
                {ok, SoBin} -> {ok, SoBin};
                error -> {error, "tarball missing silico_cpu_nif.so"}
            end;
        {error, Reason} ->
            {error, lists:flatten(io_lib:format("failed to extract tarball: ~p", [Reason]))}
    end.

find_safe_so([]) ->
    error;
find_safe_so([{Name0, Bin} | Rest]) when is_binary(Bin) ->
    Name = normalize_tar_name(Name0),
    case Name =:= "silico_cpu_nif.so" of
        true -> {ok, Bin};
        false -> find_safe_so(Rest)
    end;
find_safe_so([_ | Rest]) ->
    find_safe_so(Rest).

normalize_tar_name(Name) when is_binary(Name) ->
    normalize_tar_name(binary_to_list(Name));
normalize_tar_name("./" ++ Rest) ->
    Rest;
normalize_tar_name(Name) when is_list(Name) ->
    Name.

atomic_write_exec(DestPath, Bin) ->
    case file:read_file(DestPath) of
        {ok, Existing} when Existing =:= Bin ->
            ok;
        _ ->
            case filelib:ensure_dir(DestPath) of
                ok ->
                    TmpPath = DestPath ++ ".tmp." ++ os:getpid(),
                    case file:write_file(TmpPath, Bin) of
                        ok ->
                            _ = file:change_mode(TmpPath, 8#755),
                            case file:rename(TmpPath, DestPath) of
                                ok ->
                                    ok;
                                {error, Reason} ->
                                    _ = file:delete(TmpPath),
                                    {error, lists:flatten(io_lib:format("rename failed: ~p", [Reason]))}
                            end;
                        {error, Reason} ->
                            _ = file:delete(TmpPath),
                            {error, lists:flatten(io_lib:format("write failed: ~p", [Reason]))}
                    end;
                {error, Reason} ->
                    {error, lists:flatten(io_lib:format("mkdir failed: ~p", [Reason]))}
            end
    end.

%% ---------------- Cache & Version ----------------

resolve_cache_dir(Env) ->
    case string:trim(maps:get(cache_dir, Env, "")) of
        "" -> filename:basedir(user_cache, "silico_cpu");
        Dir -> Dir
    end.

read_verified_cache(CacheFile, ExpectedSha) ->
    case file:read_file(CacheFile) of
        {ok, Bin} ->
            case sha256_hex(Bin) =:= ExpectedSha of
                true ->
                    {ok, Bin};
                false ->
                    _ = file:delete(CacheFile),
                    miss
            end;
        _ ->
            miss
    end.

maybe_store_cache(CacheFile, Bin) ->
    case filelib:ensure_dir(CacheFile) of
        ok ->
            Tmp = CacheFile ++ ".tmp." ++ os:getpid(),
            case file:write_file(Tmp, Bin) of
                ok ->
                    case file:rename(Tmp, CacheFile) of
                        ok -> ok;
                        _ -> _ = file:delete(Tmp), ok
                    end;
                _ ->
                    _ = file:delete(Tmp),
                    ok
            end;
        _ ->
            ok
    end.

-spec read_app_version(string()) -> {ok, string()} | {error, string()}.
read_app_version(RootDir) ->
    AppSrc = filename:join([RootDir, "src", "silico_cpu.app.src"]),
    case file:consult(AppSrc) of
        {ok, [{application, silico_cpu, Props}]} ->
            case proplists:get_value(vsn, Props) of
                Vsn when is_list(Vsn), Vsn =/= "" -> {ok, Vsn};
                _ -> {error, "missing vsn in silico_cpu.app.src"}
            end;
        {error, Reason} ->
            {error, lists:flatten(io_lib:format("failed to read silico_cpu.app.src: ~p", [Reason]))}
    end.

resolve_download_url(RootDir, Filename, Env) ->
    case string:trim(maps:get(base_url, Env, "")) of
        "" ->
            case read_app_version(RootDir) of
                {ok, Vsn} -> {ok, ?DEFAULT_REPO_URL ++ "/v" ++ Vsn ++ "/" ++ Filename};
                Err -> Err
            end;
        Custom ->
            Trimmed = string:trim(Custom, trailing, "/"),
            {ok, Trimmed ++ "/" ++ Filename}
    end.

%% ---------------- HTTPS Client (Proxy + Strict TLS + Redirects) ----------------

download_url(Url, Env) ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    AllowHttp = starts_with_ci(Url, "http://"),
    download_loop(Url, AllowHttp, ?MAX_REDIRECTS, Env).

download_loop(_Url, _AllowHttp, 0, _Env) ->
    {error, "too many redirects"};
download_loop(Url, AllowHttp, Rem, Env) ->
    case uri_string:parse(Url) of
        #{scheme := Scheme0, host := Host0} ->
            Scheme = string:lowercase(Scheme0),
            Host = string:lowercase(Host0),
            case {Scheme, AllowHttp} of
                {"http", false} ->
                    {error, "refusing HTTPS to HTTP downgrade"};
                {"http", true} ->
                    do_http_get(Url, Scheme, Host, AllowHttp, Rem, Env);
                {"https", _} ->
                    do_http_get(Url, Scheme, Host, AllowHttp, Rem, Env);
                _ ->
                    {error, "unsupported URL scheme: " ++ Scheme}
            end;
        _ ->
            {error, "invalid download URL: " ++ Url}
    end.

do_http_get(Url, Scheme, Host, AllowHttp, Rem, Env) ->
    case build_http_opts(Scheme, Env) of
        {error, Reason} ->
            {error, Reason};
        {ok, HttpOpts} ->
            Profile = list_to_atom("silico_cpu_fetch_" ++ integer_to_list(erlang:unique_integer([positive]))),
            case inets:start(httpc, [{profile, Profile}]) of
                {ok, _Pid} ->
                    try
                        {ProxyHeaders, ProxyOpts} = resolve_proxy_for(Scheme, Host, Env),
                        case ProxyOpts of
                            [] -> ok;
                            _ -> _ = httpc:set_options(ProxyOpts, Profile)
                        end,
                        Headers = [{"User-Agent", "silico_cpu-fetch"} | ProxyHeaders],
                        case httpc:request(get, {Url, Headers}, HttpOpts, [{body_format, binary}], Profile) of
                            {ok, {{_, 200, _}, _RespHeaders, Body}} when byte_size(Body) =< ?MAX_DOWNLOAD_BYTES ->
                                {ok, Body};
                            {ok, {{_, 200, _}, _RespHeaders, _Body}} ->
                                {error, "downloaded artifact exceeds maximum allowed size"};
                            {ok, {{_, Status, _}, RespHeaders, _Body}}
                              when Status =:= 301; Status =:= 302; Status =:= 303; Status =:= 307; Status =:= 308 ->
                                case header_ci("location", RespHeaders) of
                                    undefined ->
                                        {error, "redirect without Location header"};
                                    Loc ->
                                        NextUrl = resolve_redirect_url(Url, Loc),
                                        download_loop(NextUrl, AllowHttp, Rem - 1, Env)
                                end;
                            {ok, {{_, Status, _}, _RespHeaders, _Body}} ->
                                {error, lists:flatten(io_lib:format("HTTP ~B", [Status]))};
                            {error, Reason} ->
                                {error, lists:flatten(io_lib:format("download failed: ~p", [Reason]))}
                        end
                    after
                        _ = inets:stop(httpc, Profile)
                    end;
                {error, Reason} ->
                    {error, lists:flatten(io_lib:format("httpc start failed: ~p", [Reason]))}
            end
    end.

build_http_opts("http", _Env) ->
    {ok, [
        {timeout, ?REQUEST_TIMEOUT_MS},
        {connect_timeout, ?CONNECT_TIMEOUT_MS},
        {autoredirect, false}
    ]};
build_http_opts("https", Env) ->
    case resolve_ca_opt(Env) of
        {error, Reason} ->
            {error, Reason};
        {ok, CaOpt} ->
            SslOpts = [
                {verify, verify_peer},
                CaOpt,
                {depth, 10},
                {versions, ['tlsv1.3', 'tlsv1.2']},
                {customize_hostname_check, [
                    {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
                ]}
            ],
            {ok, [
                {timeout, ?REQUEST_TIMEOUT_MS},
                {connect_timeout, ?CONNECT_TIMEOUT_MS},
                {autoredirect, false},
                {ssl, SslOpts}
            ]}
    end.

resolve_ca_opt(Env) ->
    case string:trim(maps:get(ssl_cert_file, Env, "")) of
        Path when Path =/= "" ->
            case filelib:is_regular(Path) of
                true -> {ok, {cacertfile, Path}};
                false -> {error, "SSL_CERT_FILE not readable: " ++ Path}
            end;
        "" ->
            case try_os_cacerts() of
                {ok, Certs} ->
                    {ok, {cacerts, Certs}};
                error ->
                    find_system_ca_file([
                        "/etc/ssl/certs/ca-certificates.crt",
                        "/etc/pki/tls/certs/ca-bundle.crt",
                        "/etc/ssl/cert.pem",
                        "/etc/ssl/ca-bundle.pem"
                    ])
            end
    end.

try_os_cacerts() ->
    try public_key:cacerts_get() of
        [_ | _] = Certs -> {ok, Certs};
        _ -> error
    catch
        _:_ -> error
    end.

find_system_ca_file([]) ->
    {error, "no trusted CA certificate bundle found"};
find_system_ca_file([Path | Rest]) ->
    case filelib:is_regular(Path) of
        true -> {ok, {cacertfile, Path}};
        false -> find_system_ca_file(Rest)
    end.

resolve_proxy_for(Scheme, TargetHost, Env) ->
    NoProxy = maps:get(no_proxy, Env, ""),
    case host_bypassed(TargetHost, NoProxy) of
        true ->
            {[], []};
        false ->
            ProxyStr =
                case Scheme of
                    "https" -> first_nonempty([maps:get(https_proxy, Env, ""), maps:get(http_proxy, Env, "")]);
                    "http" -> maps:get(http_proxy, Env, "")
                end,
            case parse_proxy_uri(ProxyStr) of
                {ok, #{host := PHost, port := PPort, userinfo := UserInfo}} ->
                    ProxyKey = case Scheme of "https" -> https_proxy; "http" -> proxy end,
                    AuthHeaders =
                        case UserInfo of
                            "" -> [];
                            UI -> [{"Proxy-Authorization", "Basic " ++ base64:encode_to_string(UI)}]
                        end,
                    {AuthHeaders, [{ProxyKey, {{PHost, PPort}, []}}]};
                none ->
                    {[], []}
            end
    end.

-spec parse_proxy_uri(string()) ->
    {ok, #{host := string(), port := pos_integer(), userinfo := string()}} | none.
parse_proxy_uri(Raw) when is_list(Raw) ->
    Trimmed = string:trim(Raw),
    case Trimmed of
        "" ->
            none;
        _ ->
            Normalized =
                case has_sub(Trimmed, "://") of
                    true -> Trimmed;
                    false -> "http://" ++ Trimmed
                end,
            case uri_string:parse(Normalized) of
                #{host := Host} = Parsed when Host =/= "" ->
                    DefaultPort =
                        case string:lowercase(maps:get(scheme, Parsed, "http")) of
                            "https" -> 443;
                            _ -> 8080
                        end,
                    Port =
                        case maps:get(port, Parsed, undefined) of
                            P when is_integer(P), P > 0 -> P;
                            _ -> DefaultPort
                        end,
                    UserInfo = maps:get(userinfo, Parsed, ""),
                    {ok, #{host => Host, port => Port, userinfo => UserInfo}};
                _ ->
                    none
            end
    end;
parse_proxy_uri(_) ->
    none.

-spec host_bypassed(string(), string()) -> boolean().
host_bypassed(_Host, "") ->
    false;
host_bypassed(Host0, NoProxy) when is_list(Host0), is_list(NoProxy) ->
    Host = string:lowercase(string:trim(Host0)),
    Entries = [string:lowercase(string:trim(E)) || E <- string:tokens(NoProxy, ",")],
    lists:any(fun(Entry) -> no_proxy_match(Host, Entry) end, Entries).

no_proxy_match(_Host, "*") ->
    true;
no_proxy_match(_Host, "") ->
    false;
no_proxy_match(Host, Entry0) ->
    Entry = strip_optional_port(Entry0),
    case Entry of
        [$. | Suffix] ->
            Host =:= Suffix orelse ends_with(Host, "." ++ Suffix);
        _ ->
            Host =:= Entry orelse ends_with(Host, "." ++ Entry)
    end.

strip_optional_port(Entry) ->
    case string:split(Entry, ":", trailing) of
        [Base, PortStr] ->
            case lists:all(fun(C) -> C >= $0 andalso C =< $9 end, PortStr) andalso PortStr =/= "" of
                true -> Base;
                false -> Entry
            end;
        _ ->
            Entry
    end.

resolve_redirect_url(BaseUrl, Loc) ->
    case has_sub(Loc, "://") of
        true ->
            Loc;
        false ->
            case uri_string:resolve(Loc, BaseUrl) of
                Res when is_list(Res) -> Res;
                _ -> Loc
            end
    end.

header_ci(_Name, []) ->
    undefined;
header_ci(Name, [{K, V} | Rest]) ->
    case string:lowercase(K) =:= Name of
        true -> V;
        false -> header_ci(Name, Rest)
    end.

%% ---------------- Environment Helpers ----------------

current_env() ->
    #{
        build_from_source => env_str("SILICO_CPU_BUILD_FROM_SOURCE"),
        base_url => env_str("SILICO_CPU_PREBUILT_BASE_URL"),
        cache_dir => env_str("SILICO_CPU_PREBUILT_CACHE_DIR"),
        crosscompile => env_str("CROSSCOMPILE"),
        nerves_sdk_sysroot => env_str("NERVES_SDK_SYSROOT"),
        nerves_system => env_str("NERVES_SYSTEM"),
        rebar_target_arch => env_str("REBAR_TARGET_ARCH"),
        mix_target => env_str("MIX_TARGET"),
        rebar_target => env_str("REBAR_TARGET"),
        https_proxy => first_nonempty([env_str("HTTPS_PROXY"), env_str("https_proxy")]),
        http_proxy => first_nonempty([env_str("HTTP_PROXY"), env_str("http_proxy")]),
        no_proxy => first_nonempty([env_str("NO_PROXY"), env_str("no_proxy")]),
        ssl_cert_file => env_str("SSL_CERT_FILE")
    }.

-spec is_cross_compiling(map()) -> boolean().
is_cross_compiling(Env) ->
    Cross = string:trim(maps:get(crosscompile, Env, "")),
    NervesSysroot = string:trim(maps:get(nerves_sdk_sysroot, Env, "")),
    NervesSystem = string:trim(maps:get(nerves_system, Env, "")),
    RebarTargetArch = string:trim(maps:get(rebar_target_arch, Env, "")),
    MixT = string:lowercase(string:trim(maps:get(mix_target, Env, ""))),
    RebarT = string:lowercase(string:trim(maps:get(rebar_target, Env, ""))),
    Cross =/= "" orelse
        NervesSysroot =/= "" orelse
        NervesSystem =/= "" orelse
        RebarTargetArch =/= "" orelse
        (MixT =/= "" andalso MixT =/= "host") orelse
        (RebarT =/= "" andalso RebarT =/= "host").

env_str(Key) ->
    case os:getenv(Key) of
        false -> "";
        Val -> Val
    end.

env_truthy(Val) ->
    lists:member(string:lowercase(string:trim(Val)), ["1", "true", "yes"]).

first_nonempty([]) ->
    "";
first_nonempty([H | T]) ->
    case string:trim(H) of
        "" -> first_nonempty(T);
        V -> V
    end.

has_sub(Str, Sub) ->
    string:find(Str, Sub) =/= nomatch.

starts_with_ci(Str, Prefix) ->
    lists:prefix(Prefix, string:lowercase(Str)).

ends_with(Str, Suffix) ->
    SLen = length(Str),
    SuLen = length(Suffix),
    SLen >= SuLen andalso lists:nthtail(SLen - SuLen, Str) =:= Suffix.
