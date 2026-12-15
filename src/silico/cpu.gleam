//// Read-only CPU topology, heterogeneous core and cluster detection,
//// ISA feature probing, and affinity introspection for Gleam on the BEAM.
////
//// Successful, non-degraded topology snapshots are cached per probe method in
//// Erlang `persistent_term` (written only when the probed snapshot changes).
//// Call `refresh_topology/1` to force a fresh OS probe. `affinity/0` and
//// `affinity_with/1` always probe live without reading or writing the cache.

import silico/cpu/types.{
  type Affinity, type CapabilityValue, type LogicalCpu, type ProbeError,
  type ProbeMethod, type Topology, Auto,
}

/// Returns `True` when the optional C11 NIF is loaded and enabled in the current BEAM node.
@external(erlang, "silico_cpu_gleam_ffi", "nif_loaded")
pub fn nif_loaded() -> Bool

/// Probes CPU topology, heterogeneous clusters, ISA features, and affinity
/// using the default `Auto` method (cached after first successful, non-degraded probe).
pub fn topology() -> Result(Topology, ProbeError) {
  topology_with(Auto)
}

/// Probes CPU topology using an explicit method (`Auto`, `Nif`, `PureErlang`, `Beam`),
/// reading from the per-method cache when available.
@external(erlang, "silico_cpu_gleam_ffi", "topology")
pub fn topology_with(method: ProbeMethod) -> Result(Topology, ProbeError)

/// Forces a fresh OS probe for the given method, updating the per-method cache
/// if the topology snapshot changed.
@external(erlang, "silico_cpu_gleam_ffi", "refresh_topology")
pub fn refresh_topology(method: ProbeMethod) -> Result(Topology, ProbeError)

/// Always probes live process affinity, cgroup CPU quota, and BEAM scheduler counts
/// using the default `Auto` method (never reads or writes the topology cache).
pub fn affinity() -> Result(Affinity, ProbeError) {
  affinity_with(Auto)
}

/// Always probes live affinity using an explicit method.
@external(erlang, "silico_cpu_gleam_ffi", "affinity")
pub fn affinity_with(method: ProbeMethod) -> Result(Affinity, ProbeError)

/// Looks up a `LogicalCpu` by its OS logical CPU ID in a `Topology` snapshot.
///
/// OS CPU IDs may contain gaps; prefer this over positional indexing into `topo.cpus`.
pub fn logical_cpu(topo: Topology, id: Int) -> Result(LogicalCpu, Nil) {
  find_logical_cpu(topo.cpus, id)
}

/// Checks whether a standard ISA feature is present in a `Topology` snapshot's
/// `isa.features` list (does not search `vendor_extensions`).
pub fn has_feature(topo: Topology, feature: String) -> Bool {
  list_contains_string(topo.isa.features, feature)
}

/// Returns the open namespaced capability vector (`cpu.*`, `topology.*`, `mem.*`, `abi.*`).
pub fn capabilities() -> Result(List(#(String, CapabilityValue)), ProbeError) {
  capabilities_with(Auto)
}

/// Returns capabilities collected with an explicit method.
@external(erlang, "silico_cpu_gleam_ffi", "capabilities")
pub fn capabilities_with(
  method: ProbeMethod,
) -> Result(List(#(String, CapabilityValue)), ProbeError)

/// Formats the host CPU topology as a human-readable multi-line summary.
pub fn format_topology() -> Result(String, ProbeError) {
  format_topology_with(Auto)
}

/// Formats the host CPU topology using an explicit method.
@external(erlang, "silico_cpu_gleam_ffi", "format_topology")
pub fn format_topology_with(method: ProbeMethod) -> Result(String, ProbeError)

/// Generates an Erlang `+sct` CPU topology specification string.
pub fn beam_sct() -> Result(String, ProbeError) {
  beam_sct_with(Auto)
}

/// Generates an Erlang `+sct` string using an explicit method.
@external(erlang, "silico_cpu_gleam_ffi", "beam_sct")
pub fn beam_sct_with(method: ProbeMethod) -> Result(String, ProbeError)

fn find_logical_cpu(
  cpus: List(LogicalCpu),
  id: Int,
) -> Result(LogicalCpu, Nil) {
  case cpus {
    [] -> Error(Nil)
    [cpu, ..rest] ->
      case cpu.id == id {
        True -> Ok(cpu)
        False -> find_logical_cpu(rest, id)
      }
  }
}

fn list_contains_string(items: List(String), target: String) -> Bool {
  case items {
    [] -> False
    [head, ..rest] ->
      case head == target {
        True -> True
        False -> list_contains_string(rest, target)
      }
  }
}
