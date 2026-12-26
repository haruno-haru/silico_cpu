import silico/cpu
import silico/cpu/types.{
  Auto, Beam, MethodBeam, MethodPureErlang, PureErlang, Virtual,
}

pub fn main() {
  test_live_topology()
  test_refresh_and_live_affinity()
  test_snapshot_helpers()
  test_pure_erlang_method()
  test_beam_fallback()
  Nil
}

fn test_live_topology() {
  let assert Ok(topo) = cpu.topology()
  let assert True = topo.logical_cpus >= 1
  let assert True = topo.physical_cores >= 1
  let assert [_, ..] = topo.perf_levels
  let assert [_, ..] = topo.clusters
  let assert [_, ..] = topo.affinity.cpu_ids

  let assert Ok(caps) = cpu.capabilities()
  let assert True = has_cap(caps, "cpu.arch")
  let assert True = has_cap(caps, "topology.logical_cpus")
  let assert True = has_cap(caps, "topology.affinity_cpu_ids")

  let assert Ok(summary) = cpu.format_topology()
  let assert True = summary != ""

  let assert Ok(sct) = cpu.beam_sct()
  let assert True = sct != ""
  Nil
}

fn test_refresh_and_live_affinity() {
  let assert Ok(refreshed) = cpu.refresh_topology(Auto)
  let assert True = refreshed.logical_cpus >= 1

  let assert Ok(aff) = cpu.affinity()
  let assert [_, ..] = aff.cpu_ids

  let assert Ok(beam_aff) = cpu.affinity_with(Beam)
  let assert Virtual = beam_aff.scheduling_model
  Nil
}

fn test_snapshot_helpers() {
  let assert Ok(topo) = cpu.topology()
  let assert [first, ..] = topo.cpus
  let assert Ok(found) = cpu.logical_cpu(topo, first.id)
  let assert True = found.id == first.id
  let assert Error(Nil) = cpu.logical_cpu(topo, 999_999)
  let assert False = cpu.has_feature(topo, "definitely_missing_feature")
  Nil
}

fn test_pure_erlang_method() {
  let assert Ok(topo) = cpu.topology_with(PureErlang)
  let assert True = case topo.probe.method {
    MethodPureErlang -> True
    MethodBeam -> True
    _ -> False
  }
  let assert True = topo.logical_cpus >= 1
  Nil
}

fn test_beam_fallback() {
  let assert Ok(topo) = cpu.topology_with(Beam)
  let assert MethodBeam = topo.probe.method
  let assert Virtual = topo.affinity.scheduling_model
  let assert Error(Nil) = topo.host.brand
  let assert Error(Nil) = topo.isa.cntfrq_hz
  let assert True = topo.logical_cpus >= 1
  Nil
}

fn has_cap(caps: List(#(String, a)), target: String) -> Bool {
  case caps {
    [] -> False
    [#(k, _), ..rest] ->
      case k == target {
        True -> True
        False -> has_cap(rest, target)
      }
  }
}
