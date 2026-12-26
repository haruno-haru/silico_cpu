defmodule Silico.CPUTest do
  use ExUnit.Case, async: true

  alias Silico.CPU
  alias Silico.CPU.Types.{Affinity, Cluster, ISA, LogicalCPU, PerfLevel, Topology}

  test "probes live host topology, capabilities, formatted summary, JSON, and BEAM +sct" do
    assert {:ok, %Topology{} = topo} = CPU.topology()
    assert topo.logical_cpus >= 1
    assert topo.physical_cores >= 1
    assert [%PerfLevel{rank: 0} | _] = topo.perf_levels
    assert [%Cluster{} | _] = topo.clusters
    assert %ISA{} = topo.isa
    assert %Affinity{} = topo.affinity
    assert topo.affinity.cpu_ids != []

    assert {:ok, %Topology{} = refreshed} = CPU.topology(force_refresh: true)
    assert refreshed.logical_cpus == topo.logical_cpus

    assert {:ok, %Affinity{} = live_aff} = CPU.affinity()
    assert live_aff.cpu_ids != []

    assert {:ok, caps} = CPU.capabilities(topo)
    assert is_binary(caps["cpu.arch"])
    assert is_integer(caps["topology.logical_cpus"])
    assert is_list(caps["topology.affinity_cpu_ids"])
    refute Map.has_key?(caps, "cpu.verified")

    assert {:ok, summary} = CPU.format_topology(topo)
    assert summary =~ "Silico.CPU"
    assert summary =~ "method="
    assert summary =~ "Affinity:"
    refute summary =~ "verified="
    assert summary =~ "Perf Levels"

    refute inspect(topo) =~ "raw_erlang"

    if Code.ensure_loaded?(Jason) do
      encoded = Jason.encode!(topo)
      refute encoded =~ "raw_erlang"
      decoded = Jason.decode!(encoded)
      assert decoded["logical_cpus"] == topo.logical_cpus
      assert is_list(decoded["affinity"]["cpu_ids"])
    end

    if Code.ensure_loaded?(JSON) do
      encoded = JSON.encode!(topo)
      refute encoded =~ "raw_erlang"
      decoded = JSON.decode!(encoded)
      assert decoded["logical_cpus"] == topo.logical_cpus
      assert is_list(decoded["affinity"]["cpu_ids"])
    end

    assert {:ok, sct} = CPU.beam_sct(topo)
    assert sct =~ "L0"
  end

  test "supports :pure_erlang and :beam methods and validates options" do
    assert {:ok, %Topology{} = pure} = CPU.topology(method: :pure_erlang)
    assert pure.probe.method in [:pure_erlang, :beam]
    assert pure.logical_cpus >= 1

    assert {:ok, %Topology{} = topo} = CPU.topology(method: :beam)
    assert topo.probe.method == :beam
    assert topo.affinity.scheduling_model == :virtual
    assert topo.host.brand == nil
    assert [%PerfLevel{name: nil, microarch: nil, role: :homogeneous}] = topo.perf_levels
    {:ok, beam_summary} = CPU.format_topology(topo)
    refute beam_summary =~ "Unknown CPU"

    assert {:error, {:unknown_options, [:alpha, :zeta]}} =
             CPU.topology(zeta: 1, alpha: 2, zeta: 3)

    assert {:error, {:invalid_method, :nope}} = CPU.topology(method: :nope)
    assert {:error, {:invalid_option, {:force_refresh, :yes}}} = CPU.topology(force_refresh: :yes)
  end

  test "provides snapshot-only logical_cpu/2 and has_feature?/2 helpers" do
    raw = %{
      os: :linux,
      arch: :aarch64,
      endian: :little,
      ptr_bits: 64,
      isa_features: ["neon", "bf16"],
      vendor_extensions: ["apple.amx_v2"],
      beam_cpus: [
        %{id: 0, online: true, schedulable: true, package_id: 0, core_id: 0},
        %{id: 4, online: true, schedulable: true, package_id: 0, core_id: 1}
      ]
    }

    topo = :silico_cpu.normalize_raw(raw, :pure_erlang) |> CPU.from_erlang()
    assert {:ok, %LogicalCPU{id: 4}} = CPU.logical_cpu(topo, 4)
    assert :error = CPU.logical_cpu(topo, 2)
    assert :error = CPU.logical_cpu(topo, -1)
    assert CPU.has_feature?(topo, :bf16) == true
    assert CPU.has_feature?(topo, "bf16") == true
    assert CPU.has_feature?(topo, :sve2) == false
    assert CPU.has_feature?(topo, "apple.amx_v2") == false
    assert CPU.has_feature?(topo, "nonexistent_feature_no_atom_leak") == false
  end

  test "enforces env-over-config NIF disable precedence" do
    assert :silico_cpu_nif.resolve_nif_disabled(%{}, true) == false
    assert :silico_cpu_nif.resolve_nif_disabled(%{}, false) == true
    assert :silico_cpu_nif.resolve_nif_disabled(%{no_nif: ~c"0"}, false) == false
    assert :silico_cpu_nif.resolve_nif_disabled(%{no_nif: ~c"1"}, true) == true
    assert :silico_cpu_nif.resolve_nif_disabled(%{pure_erlang: ~c"false"}, false) == false
    assert :silico_cpu_nif.resolve_nif_disabled(%{mix_target: ~c"wasm32"}, true) == true
  end

  test "converts Erlang undefined fields cleanly to Elixir nil" do
    raw = %{
      os: :wasm,
      arch: :wasm32,
      endian: :little,
      ptr_bits: 32,
      logical_cpus: 2,
      physical_cores: 2,
      beam_cpus: [
        %{id: 0, online: true, schedulable: true, package_id: 0, core_id: 0},
        %{id: 1, online: true, schedulable: true, package_id: 0, core_id: 1}
      ],
      affinity_cpu_ids: [0, 1],
      warnings: ["wasm_virtual_cpu_topology"]
    }

    topo = :silico_cpu.normalize_raw(raw, :beam) |> CPU.from_erlang()
    assert topo.host.os == :wasm
    assert topo.host.arch == :wasm32
    assert topo.host.brand == nil
    assert topo.memory.page_size == nil
    assert topo.isa.sme_svl_bits == nil
    assert topo.affinity.cgroup_cpu_quota == nil
  end

  test "exposes extended x86_64, ARM64, and RISC-V ISA features through has_feature?/2" do
    base_cpu = [%{id: 0, online: true, schedulable: true, package_id: 0, core_id: 0}]

    x86_topo =
      :silico_cpu.normalize_raw(
        %{
          os: :linux,
          arch: :x86_64,
          endian: :little,
          ptr_bits: 64,
          proc_cpuinfo:
            "processor\t: 0\nflags\t\t: sse sse2 avx avx2 avx512f avx512_vbmi2 gfni vaes vpclmulqdq sha512 amx_fp16\n",
          beam_cpus: base_cpu
        },
        :pure_erlang
      )
      |> CPU.from_erlang()

    for feat <- [:avx512_vbmi2, :gfni, :vaes, :vpclmulqdq, :sha512, :amx_fp16] do
      assert CPU.has_feature?(x86_topo, feat)
    end

    rv_topo =
      :silico_cpu.normalize_raw(
        %{
          os: :linux,
          arch: :riscv64,
          endian: :little,
          ptr_bits: 64,
          proc_cpuinfo:
            "processor\t: 0\nisa\t\t: rv64imafdcv_zba_zbb_zbs_zacas_zvfbfwma_zvkn_zicond\n",
          beam_cpus: base_cpu
        },
        :pure_erlang
      )
      |> CPU.from_erlang()

    for feat <- [:v1_0, :zacas, :zvfbfwma, :zvkn, :zicond] do
      assert CPU.has_feature?(rv_topo, feat)
    end

    if CPU.nif_loaded?() do
      assert {:ok, nif_topo} = CPU.topology(method: :nif)
      assert {:ok, pure_topo} = CPU.topology(method: :pure_erlang)
      assert pure_topo.probe.method in [:pure_erlang, :beam]
      assert pure_topo.logical_cpus >= 1
      assert pure_topo.physical_cores >= 1
      assert pure_topo.host.os == nif_topo.host.os
      assert pure_topo.host.arch == nif_topo.host.arch

      if pure_topo.probe.method == :pure_erlang do
        assert nif_topo.logical_cpus == pure_topo.logical_cpus
        assert nif_topo.physical_cores == pure_topo.physical_cores
        assert nif_topo.host.vendor == pure_topo.host.vendor

        assert Enum.map(nif_topo.perf_levels, & &1.microarch) ==
                 Enum.map(pure_topo.perf_levels, & &1.microarch)

        if nif_topo.host.arch in [:riscv64, :riscv32] do
          assert MapSet.subset?(
                   MapSet.new(pure_topo.isa.features),
                   MapSet.new(nif_topo.isa.features)
                 )

          if nif_topo.isa.features == pure_topo.isa.features do
            assert nif_topo.isa.profile == pure_topo.isa.profile
          end
        else
          assert nif_topo.isa.features == pure_topo.isa.features
          assert nif_topo.isa.profile == pure_topo.isa.profile
        end
      end
    end
  end

  test "normalizes RISC-V vendor, brand, microarch, heterogeneous tiers, and auxv/hwprobe fallbacks" do
    proc_cpuinfo = """
    processor\t: 0
    hart\t\t: 2
    isa\t\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb
    mmu\t\t: sv39
    uarch\t\t: sifive,u74-mc
    mvendorid\t: 0x489
    marchid\t\t: 0x8000000000000007
    mimpid\t\t: 0x4210427
    hart isa\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb

    processor\t: 1
    hart\t\t: 1
    isa\t\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb
    mmu\t\t: sv39
    uarch\t\t: sifive,u74-mc
    mvendorid\t: 0x489
    marchid\t\t: 0x8000000000000007
    mimpid\t\t: 0x4210427
    hart isa\t: rv64imafdc_zicntr_zicsr_zifencei_zihpm_zaamo_zalrsc_zca_zcd_zba_zbb
    """

    vf2_raw = %{
      os: :linux,
      arch: :riscv64,
      endian: :little,
      ptr_bits: 64,
      page_size: 4096,
      cache_line_size: 64,
      dt_model: "StarFive VisionFive 2 v1.3B\0",
      proc_cpuinfo: proc_cpuinfo,
      linux_cpus: [
        %{
          id: 0,
          online: true,
          schedulable: true,
          package_id: 0,
          die_id: 0,
          cluster_id: 0,
          core_id: 2,
          thread_siblings: [0],
          capacity: 1024,
          min_freq_khz: 375_000,
          max_freq_khz: 1_500_000,
          related_cpus: [0, 1],
          caches: [
            %{
              level: 1,
              type: "Instruction",
              size_str: "32K",
              line_size_bytes: 64,
              shared_cpu_ids: [0]
            },
            %{level: 1, type: "Data", size_str: "32K", line_size_bytes: 64, shared_cpu_ids: [0]},
            %{
              level: 2,
              type: "Unified",
              size_str: "2048K",
              line_size_bytes: 64,
              shared_cpu_ids: [0, 1]
            }
          ]
        },
        %{
          id: 1,
          online: true,
          schedulable: true,
          package_id: 0,
          die_id: 0,
          cluster_id: 0,
          core_id: 1,
          thread_siblings: [1],
          capacity: 1024,
          min_freq_khz: 375_000,
          max_freq_khz: 1_500_000,
          related_cpus: [0, 1],
          caches: [
            %{
              level: 1,
              type: "Instruction",
              size_str: "32K",
              line_size_bytes: 64,
              shared_cpu_ids: [1]
            },
            %{level: 1, type: "Data", size_str: "32K", line_size_bytes: 64, shared_cpu_ids: [1]},
            %{
              level: 2,
              type: "Unified",
              size_str: "2048K",
              line_size_bytes: 64,
              shared_cpu_ids: [0, 1]
            }
          ]
        }
      ],
      affinity_cpu_ids: [0, 1]
    }

    topo = :silico_cpu.normalize_raw(vf2_raw, :pure_erlang) |> CPU.from_erlang()
    assert topo.host.vendor == "SiFive"
    assert topo.host.brand == "StarFive VisionFive 2 v1.3B"
    assert topo.memory.cache_line_size == 64
    assert topo.isa.profile == "rva20u64"
    assert [%PerfLevel{microarch: "SiFive U74-MC", role: :homogeneous}] = topo.perf_levels
    assert Enum.all?(topo.cpus, fn cpu -> cpu.microarch == "SiFive U74-MC" end)

    hwprobe_fallback =
      :silico_cpu.normalize_raw(
        %{
          os: :linux,
          arch: :riscv64,
          endian: :little,
          ptr_bits: 64,
          page_size: 4096,
          cache_line_size: 64,
          linux_hwcap: 0x112D,
          riscv_mvendorid: 0x489,
          riscv_marchid: 0x8000000000000007,
          riscv_hwprobe_features: ["rvi", "rvm", "rva", "rvf", "rvd", "rvc", "zba", "zbb"],
          linux_cpus: [
            %{
              id: 0,
              online: true,
              schedulable: true,
              package_id: 0,
              die_id: 0,
              core_id: 0,
              caches: []
            }
          ]
        },
        :nif
      )
      |> CPU.from_erlang()

    assert hwprobe_fallback.host.vendor == "SiFive"
    assert hwprobe_fallback.host.brand == "SiFive 7-Series"
    assert hwprobe_fallback.isa.profile == "rva20u64"
    assert CPU.has_feature?(hwprobe_fallback, :zba)
    assert CPU.has_feature?(hwprobe_fallback, :zbb)
  end

  test "decodes NVIDIA ARM64 MIDR vendor and microarchitecture (Denver, Denver 2, Carmel)" do
    carmel_raw = %{
      os: :linux,
      arch: :aarch64,
      endian: :little,
      ptr_bits: 64,
      page_size: 4096,
      linux_hwcap: 0x117FB,
      linux_hwcap2: 0,
      proc_cpuinfo: """
      processor\t: 0
      model name\t: ARMv8 Processor rev 0 (v8l)
      Features\t: fp asimd evtstrm aes pmull sha1 sha2 crc32 atomics fphp asimdhp cpuid asimdrdm dcpop
      CPU implementer\t: 0x4e
      CPU architecture: 8
      CPU variant\t: 0x0
      CPU part\t: 0x004
      CPU revision\t: 0
      """,
      linux_cpus: [
        %{
          id: 0,
          online: true,
          schedulable: true,
          package_id: 0,
          die_id: 0,
          core_id: 0,
          thread_siblings: [0],
          capacity: 1024,
          min_freq_khz: 115_200,
          max_freq_khz: 2_265_600,
          related_cpus: [0],
          midr: 0x4E0F0040,
          caches: [
            %{
              level: 1,
              type: "Data",
              size_str: "64K",
              line_size_bytes: 64,
              shared_cpu_ids: [0]
            },
            %{
              level: 1,
              type: "Instruction",
              size_str: "128K",
              line_size_bytes: 64,
              shared_cpu_ids: [0]
            },
            %{
              level: 2,
              type: "Unified",
              size_str: "2048K",
              line_size_bytes: 64,
              shared_cpu_ids: [0]
            }
          ]
        }
      ],
      affinity_cpu_ids: [0]
    }

    nif_topo = :silico_cpu.normalize_raw(carmel_raw, :nif) |> CPU.from_erlang()
    pure_topo = :silico_cpu.normalize_raw(carmel_raw, :pure_erlang) |> CPU.from_erlang()

    for topo <- [nif_topo, pure_topo] do
      assert topo.host.vendor == "NVIDIA"
      assert [%PerfLevel{microarch: "Carmel", role: :homogeneous}] = topo.perf_levels
      assert [%LogicalCPU{midr: 0x4E0F0040, microarch: "Carmel"}] = topo.cpus
      assert {:ok, caps} = CPU.capabilities(topo)
      assert caps["cpu.vendor"] == "NVIDIA"
    end

    for {midr, part_hex, expected_microarch} <- [
          {0x4E0F0000, "0x000", "Denver"},
          {0x4E0F0030, "0x003", "Denver 2"},
          {0x4E0F0040, "0x004", "Carmel"}
        ] do
      assert :silico_cpu_normalize.decode_midr(midr) == expected_microarch
      assert :silico_cpu_normalize.decode_midr_vendor(midr) == "NVIDIA"

      from_proc =
        :silico_cpu.normalize_raw(
          %{
            os: :linux,
            arch: :aarch64,
            endian: :little,
            ptr_bits: 64,
            proc_cpuinfo: "processor\t: 0\nCPU implementer\t: 0x4e\nCPU part\t: #{part_hex}\n",
            linux_cpus: [
              %{
                id: 0,
                online: true,
                schedulable: true,
                package_id: 0,
                die_id: 0,
                core_id: 0,
                caches: []
              }
            ]
          },
          :pure_erlang
        )
        |> CPU.from_erlang()

      assert from_proc.host.vendor == "NVIDIA"
      assert [%PerfLevel{microarch: ^expected_microarch}] = from_proc.perf_levels
    end
  end

  test "exposes ARM64 cntfrq_hz on live hosts, fixtures, capabilities, and JSON" do
    assert {:ok, %Topology{} = live} = CPU.topology()

    case {live.host.arch, live.probe.method} do
      {:aarch64, :nif} ->
        assert is_integer(live.isa.cntfrq_hz) and live.isa.cntfrq_hz > 0
        assert {:ok, caps} = CPU.capabilities(live)
        assert caps["cpu.cntfrq_hz"] == live.isa.cntfrq_hz

        if Code.ensure_loaded?(JSON) do
          decoded = live |> JSON.encode!() |> JSON.decode!()
          assert decoded["isa"]["cntfrq_hz"] == live.isa.cntfrq_hz
        end

      _ ->
        :ok
    end

    arm_raw = %{
      os: :linux,
      arch: :aarch64,
      endian: :little,
      ptr_bits: 64,
      cntfrq_hz: 54_000_000,
      beam_cpus: [%{id: 0, online: true, schedulable: true, package_id: 0, core_id: 0}]
    }

    arm_topo = :silico_cpu.normalize_raw(arm_raw, :nif) |> CPU.from_erlang()
    assert arm_topo.isa.cntfrq_hz == 54_000_000
    assert {:ok, arm_caps} = CPU.capabilities(arm_topo)
    assert arm_caps["cpu.cntfrq_hz"] == 54_000_000

    if Code.ensure_loaded?(JSON) do
      decoded = arm_topo |> JSON.encode!() |> JSON.decode!()
      assert decoded["isa"]["cntfrq_hz"] == 54_000_000
    end

    x86_topo =
      :silico_cpu.normalize_raw(%{arm_raw | arch: :x86_64}, :nif)
      |> CPU.from_erlang()

    assert x86_topo.isa.cntfrq_hz == nil

    assert {:ok, %Topology{} = beam_topo} = CPU.topology(method: :beam)
    assert beam_topo.isa.cntfrq_hz == nil
  end

  test "normalizes Android Google Tensor GS101..GS501 and generic SoC brand/vendor" do
    base = %{
      os: :linux,
      arch: :aarch64,
      endian: :little,
      ptr_bits: 64,
      page_size: 4096,
      cntfrq_hz: 24_576_000,
      linux_cpus: [
        %{
          id: 0,
          online: true,
          schedulable: true,
          package_id: 0,
          die_id: 0,
          core_id: 0,
          midr: 0x412FD050,
          caches: []
        }
      ],
      affinity_cpu_ids: [0]
    }

    for {soc_id, expected_brand} <- [
          {"GS101", "Google Tensor"},
          {"GS201", "Google Tensor G2"},
          {"GS301", "Google Tensor G3"},
          {"GS401", "Google Tensor G4"},
          {"GS501", "Google Tensor G5"}
        ] do
      topo =
        base
        |> Map.merge(%{
          android_product_model: "Generic Handset",
          android_soc_manufacturer: "Google",
          android_soc_model: soc_id
        })
        |> :silico_cpu.normalize_raw(:nif)
        |> CPU.from_erlang()

      assert topo.host.brand == expected_brand
      assert topo.host.vendor == "Google"
      assert topo.isa.cntfrq_hz == 24_576_000
    end

    generic =
      base
      |> Map.merge(%{
        android_product_model: "Generic Handset",
        android_soc_manufacturer: "Qualcomm",
        android_soc_model: "SM8650"
      })
      |> :silico_cpu.normalize_raw(:pure_erlang)
      |> CPU.from_erlang()

    assert generic.host.brand == "Qualcomm SM8650"
    assert generic.host.vendor == "Qualcomm"

    product_fallback =
      base
      |> Map.put(:android_product_model, "Generic Handset")
      |> :silico_cpu.normalize_raw(:pure_erlang)
      |> CPU.from_erlang()

    assert product_fallback.host.brand == "Generic Handset"
    assert product_fallback.host.vendor == "ARM"
  end
end
