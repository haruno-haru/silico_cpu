defmodule SilicoCpu.MixProject do
  use Mix.Project

  def project do
    [
      app: :silico_cpu,
      version: "0.1.2",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      compilers: [:silico_cpu_nif | Mix.compilers()],
      erlc_paths: ["src"],
      elixirc_paths: ["lib"],
      deps: deps(),
      name: "Silico.CPU",
      description:
        "Read-only CPU topology, heterogeneous core and cluster detection, ISA features, and affinity introspection for Erlang, Elixir, and Gleam.",
      package: package(),
      docs: docs()
    ]
  end

  def application do
    [
      extra_applications: []
    ]
  end

  defp deps do
    [
      {:jason, "~> 1.4", optional: true},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      name: "silico_cpu",
      licenses: ["Apache-2.0"],
      build_tools: ["mix", "rebar3", "gleam"],
      links: %{
        "GitHub" => "https://github.com/haruno-haru/silico_cpu"
      },
      files: ~w(
        c_src
        lib
        scripts
        src
        Makefile
        checksums.sha256
        mix.exs
        rebar.config
        gleam.toml
        README.md
        LICENSE
        CHANGELOG.md
      )
    ]
  end

  defp docs do
    [
      main: "readme",
      source_url: "https://github.com/haruno-haru/silico_cpu",
      source_ref: "v0.1.2",
      extras: ["README.md", "CHANGELOG.md", "LICENSE"]
    ]
  end
end

defmodule Mix.Tasks.Compile.SilicoCpuNif do
  @moduledoc false
  use Mix.Task.Compiler

  @sources [
    "c_src/silico_cpu_nif.c",
    "Makefile",
    "scripts/fetch_nif.erl",
    "checksums.sha256"
  ]

  @impl true
  def run(_args) do
    cond do
      not supported_os?() ->
        remove_stale_nif()
        {:noop, []}

      skip_nif?() ->
        remove_stale_nif()
        {:noop, []}

      true ->
        build_nif()
    end
  end

  @impl true
  def clean do
    remove_stale_nif()
    :ok
  end

  defp priv_dir do
    Path.join(Mix.Project.app_path(), "priv")
  end

  defp nif_path do
    Path.join(priv_dir(), "silico_cpu_nif.so")
  end

  defp ensure_isolated_priv_dir do
    dir = priv_dir()

    case File.lstat(dir) do
      {:ok, %{type: :symlink}} ->
        File.rm!(dir)
        File.mkdir_p!(dir)

      {:ok, %{type: :directory}} ->
        :ok

      _ ->
        File.mkdir_p!(dir)
    end

    dir
  end

  defp remove_stale_nif do
    dir = priv_dir()

    case File.lstat(dir) do
      {:ok, %{type: :symlink}} ->
        File.rm(dir)
        File.mkdir_p(dir)

      _ ->
        File.rm(nif_path())
    end

    File.rm(stamp_path())
    :ok
  end

  defp supported_os? do
    cross_compiling?() or
      case :os.type() do
        {:unix, :linux} -> true
        {:unix, :darwin} -> true
        _ -> false
      end
  end

  defp cross_compiling? do
    nonempty_env?("CROSSCOMPILE") or
      nonempty_env?("NERVES_SDK_SYSROOT") or
      nonempty_env?("NERVES_SYSTEM") or
      nonempty_env?("REBAR_TARGET_ARCH") or
      nonhost_target_env?("MIX_TARGET") or
      nonhost_target_env?("REBAR_TARGET")
  end

  defp nonempty_env?(key) do
    case System.get_env(key) do
      val when is_binary(val) -> String.trim(val) != ""
      _ -> false
    end
  end

  defp nonhost_target_env?(key) do
    case System.get_env(key) do
      val when is_binary(val) ->
        trimmed = val |> String.trim() |> String.downcase()
        trimmed != "" and trimmed != "host"

      _ ->
        false
    end
  end

  # Precedence (highest to lowest):
  # 1. SILICO_CPU_NO_NIF (1/true/yes -> skip; 0/false/no -> build, overriding config/wasm)
  # 2. SILICO_CPU_PURE_ERLANG (same tri-state)
  # 3. Wasm cross-target env vars (MIX_TARGET / REBAR_TARGET)
  # 4. Application config `config :silico_cpu, nif: false`
  # 5. Default: build NIF
  defp skip_nif? do
    case parse_env_bool("SILICO_CPU_NO_NIF") do
      {:ok, skip?} ->
        skip?

      :unset ->
        case parse_env_bool("SILICO_CPU_PURE_ERLANG") do
          {:ok, skip?} ->
            skip?

          :unset ->
            wasm_target?() or Application.get_env(:silico_cpu, :nif, true) == false
        end
    end
  end

  defp parse_env_bool(key) do
    case System.get_env(key) do
      nil ->
        :unset

      val ->
        case String.downcase(String.trim(val)) do
          v when v in ["1", "true", "yes"] -> {:ok, true}
          v when v in ["0", "false", "no"] -> {:ok, false}
          _ -> :unset
        end
    end
  end

  defp wasm_target? do
    ["MIX_TARGET", "REBAR_TARGET"]
    |> Enum.any?(fn key ->
      case System.get_env(key) do
        nil -> false
        val -> String.contains?(String.downcase(val), "wasm")
      end
    end)
  end

  defp build_nif do
    erts_spec = erts_include_spec()
    fingerprint = build_fingerprint(erts_spec)

    if up_to_date?(fingerprint) do
      {:noop, []}
    else
      dir = ensure_isolated_priv_dir()

      case try_fetch_prebuilt(dir) do
        :ok ->
          write_stamp(fingerprint)
          {:ok, []}

        :fallback ->
          compile_from_source(dir, erts_spec, fingerprint)
      end
    end
  end

  defp try_fetch_prebuilt(dir) do
    if cross_compiling?() do
      :fallback
    else
      script = Path.expand("scripts/fetch_nif.erl")
      escript = find_escript()

      if is_binary(escript) and File.regular?(script) do
        case System.cmd(escript, [script, dir], stderr_to_stdout: true) do
          {out, 0} ->
            trimmed = String.trim(out)
            if trimmed != "", do: Mix.shell().info(trimmed)
            :ok

          {_out, _status} ->
            :fallback
        end
      else
        :fallback
      end
    end
  end

  defp find_escript do
    otp_escript = Path.join([to_string(:code.root_dir()), "bin", "escript"])

    if File.regular?(otp_escript) do
      otp_escript
    else
      System.find_executable("escript")
    end
  end

  defp compile_from_source(dir, erts_spec, fingerprint) do
    case find_toolchain() do
      {:ok, make_path, cc_override} ->
        erts_env =
          case erts_spec do
            {:include_dir, erts_inc} -> [{"ERTS_INCLUDE_DIR", erts_inc}]
            :use_erl_cflags -> []
          end

        env = erts_env ++ cc_override

        case System.cmd(make_path, ["-B", "PRIV_DIR=#{dir}", "all"],
               env: env,
               stderr_to_stdout: true
             ) do
          {_out, 0} ->
            write_stamp(fingerprint)
            {:ok, []}

          {out, status} ->
            handle_build_failure("Failed to compile silico_cpu C NIF (exit #{status}).\n#{out}")
        end

      {:error, reason} ->
        handle_build_failure(reason)
    end
  end

  defp handle_build_failure(reason) do
    if parse_env_bool("SILICO_CPU_REQUIRE_NIF") == {:ok, true} do
      Mix.raise(reason)
    else
      remove_stale_nif()

      Mix.shell().info(
        "[silico_cpu] Optional C NIF skipped (#{reason}); using pure-Erlang method."
      )

      {:noop, []}
    end
  end

  defp find_toolchain do
    make_path = System.find_executable("make")
    cc = System.get_env("CC")

    {cc_path, cc_override} =
      case cc do
        val when is_binary(val) ->
          case val |> String.trim() |> String.split(~r/\s+/, parts: 2) do
            [first | _] when first != "" ->
              {System.find_executable(first), []}

            _ ->
              find_cross_cc() || find_default_cc(true)
          end

        _ ->
          find_cross_cc() || find_default_cc(false)
      end

    cond do
      is_nil(make_path) -> {:error, "make not found in PATH"}
      is_nil(cc_path) -> {:error, "no C compiler found in PATH"}
      true -> {:ok, make_path, cc_override}
    end
  end

  defp find_cross_cc do
    case System.get_env("CROSSCOMPILE") do
      val when is_binary(val) ->
        prefix = String.trim(val)

        if prefix == "" do
          nil
        else
          candidates =
            if String.ends_with?(prefix, "-") do
              ["#{prefix}gcc", "#{prefix}cc"]
            else
              ["#{prefix}-gcc", "#{prefix}gcc", "#{prefix}-cc"]
            end

          Enum.find_value(candidates, fn cand ->
            case System.find_executable(cand) do
              nil -> nil
              path -> {path, [{"CC", path}]}
            end
          end)
        end

      _ ->
        nil
    end
  end

  defp find_default_cc(force_override?) do
    case Enum.find_value(["cc", "clang", "gcc"], fn name ->
           case System.find_executable(name) do
             nil -> nil
             path -> {path, name}
           end
         end) do
      nil -> {nil, []}
      {path, "cc"} when not force_override? -> {path, []}
      {path, _other} -> {path, [{"CC", path}]}
    end
  end

  defp erts_include_spec do
    cond do
      nonempty_env?("ERTS_INCLUDE_DIR") ->
        {:include_dir, String.trim(System.get_env("ERTS_INCLUDE_DIR"))}

      sysroot_erts = find_nerves_erts_include() ->
        {:include_dir, sysroot_erts}

      cross_compiling?() and nonempty_env?("ERL_CFLAGS") ->
        :use_erl_cflags

      true ->
        {:include_dir,
         Path.join([
           to_string(:code.root_dir()),
           "erts-#{:erlang.system_info(:version)}",
           "include"
         ])}
    end
  end

  defp find_nerves_erts_include do
    case System.get_env("NERVES_SDK_SYSROOT") do
      val when is_binary(val) ->
        sysroot = String.trim(val)

        if sysroot != "" do
          Path.join([sysroot, "usr", "lib", "erlang", "erts-*", "include"])
          |> Path.wildcard()
          |> Enum.sort()
          |> List.first()
        end

      _ ->
        nil
    end
  end

  defp stamp_path do
    Path.join(Mix.Project.manifest_path(), "silico_cpu_nif.stamp")
  end

  defp build_fingerprint(erts_spec) do
    erts_key =
      case erts_spec do
        {:include_dir, dir} -> "dir:" <> dir
        :use_erl_cflags -> "erl_cflags"
      end

    Enum.join(
      [
        erts_key,
        System.get_env("CC") || "",
        System.get_env("CPPFLAGS") || "",
        System.get_env("CFLAGS") || "",
        System.get_env("LDFLAGS") || "",
        System.get_env("LDLIBS") || "",
        System.get_env("ERL_CFLAGS") || "",
        System.get_env("CROSSCOMPILE") || "",
        System.get_env("NERVES_SDK_SYSROOT") || "",
        System.get_env("NERVES_SYSTEM") || "",
        System.get_env("REBAR_TARGET_ARCH") || "",
        System.get_env("MIX_TARGET") || "",
        System.get_env("REBAR_TARGET") || "",
        System.get_env("SILICO_CPU_BUILD_FROM_SOURCE") || "",
        System.get_env("SILICO_CPU_PREBUILT_BASE_URL") || "",
        System.get_env("SILICO_CPU_PREBUILT_CACHE_DIR") || ""
      ],
      "\n"
    )
  end

  defp write_stamp(fingerprint) do
    path = stamp_path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, fingerprint)
  end

  defp up_to_date?(fingerprint) do
    with {:ok, saved} when saved == fingerprint <- File.read(stamp_path()),
         {:ok, %{type: :regular, mtime: nif_mtime}} <- File.lstat(nif_path(), time: :posix) do
      Enum.all?(@sources, fn src ->
        case File.stat(src, time: :posix) do
          {:ok, %{mtime: src_mtime}} -> nif_mtime >= src_mtime
          {:error, :enoent} -> src == "checksums.sha256"
          _ -> false
        end
      end)
    else
      _ -> false
    end
  end
end
