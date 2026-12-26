//// Structured types for `silico/cpu`.
////
//// Optional hardware metadata uses Gleam's built-in `Result(a, Nil)` so the
//// unified `silico_cpu` Hex package requires zero external runtime dependencies.

pub type ProbeMethod {
  Auto
  Nif
  PureErlang
  Beam
}

pub type ActiveMethod {
  MethodNif
  MethodPureErlang
  MethodBeam
}

pub type Endian {
  Little
  Big
}

pub type MemoryModel {
  Weak
  Tso
}

pub type CoreRole {
  Super
  Performance
  Efficiency
  Homogeneous
}

pub type CacheType {
  Instruction
  Data
  Unified
}

pub type SchedulingModel {
  HardAffinity
  QosTiers
  Virtual
}

pub type ProbeError {
  NifNotLoaded
  UnsupportedOs
  InvalidMethod(String)
  ProbeFailed(String)
}

pub type CapabilityValue {
  CapString(String)
  CapInt(Int)
  CapFloat(Float)
  CapBool(Bool)
  CapStringList(List(String))
  CapIntList(List(Int))
}

pub type Probe {
  Probe(method: ActiveMethod, warnings: List(String))
}

pub type Host {
  Host(
    os: String,
    arch: String,
    endian: Endian,
    ptr_bits: Int,
    brand: Result(String, Nil),
    vendor: Result(String, Nil),
    libc_abi: Result(String, Nil),
  )
}

pub type Memory {
  Memory(
    page_size: Result(Int, Nil),
    cache_line_size: Result(Int, Nil),
    memory_model: Result(MemoryModel, Nil),
  )
}

pub type Isa {
  Isa(
    profile: Result(String, Nil),
    features: List(String),
    vendor_extensions: List(String),
    vlen_bits: Result(Int, Nil),
    sme_svl_bits: Result(Int, Nil),
    cntfrq_hz: Result(Int, Nil),
  )
}

pub type PerfLevel {
  PerfLevel(
    rank: Int,
    name: Result(String, Nil),
    role: CoreRole,
    microarch: Result(String, Nil),
    capacity: Result(Int, Nil),
    max_freq_khz: Result(Int, Nil),
    physical_cores: Int,
    logical_cpus: Int,
    cpu_ids: List(Int),
    l1i_bytes: Result(Int, Nil),
    l1d_bytes: Result(Int, Nil),
    l2_bytes: Result(Int, Nil),
    cpus_per_l2: Result(Int, Nil),
  )
}

pub type Cluster {
  Cluster(
    id: Int,
    package_id: Int,
    die_id: Int,
    perf_level_rank: Int,
    cluster_type: Result(String, Nil),
    cpu_ids: List(Int),
    shared_cache_ids: List(Int),
    clock_domain_id: Result(Int, Nil),
    source: String,
  )
}

pub type Cache {
  Cache(
    id: Int,
    level: Int,
    cache_type: CacheType,
    size_bytes: Result(Int, Nil),
    line_size_bytes: Result(Int, Nil),
    shared_cpu_ids: List(Int),
  )
}

pub type ClockDomain {
  ClockDomain(
    id: Int,
    min_freq_khz: Result(Int, Nil),
    max_freq_khz: Result(Int, Nil),
    cpu_ids: List(Int),
  )
}

pub type NumaNode {
  NumaNode(id: Int, cpu_ids: List(Int), distances: List(Int))
}

pub type LogicalCpu {
  LogicalCpu(
    id: Int,
    online: Bool,
    schedulable: Bool,
    package_id: Int,
    die_id: Int,
    cluster_id: Int,
    core_id: Int,
    numa_node: Result(Int, Nil),
    perf_level_rank: Int,
    capacity: Result(Int, Nil),
    microarch: Result(String, Nil),
    midr: Result(Int, Nil),
    min_freq_khz: Result(Int, Nil),
    max_freq_khz: Result(Int, Nil),
    clock_domain_id: Result(Int, Nil),
  )
}

pub type CgroupQuota {
  CgroupQuota(quota_us: Int, period_us: Int, effective_cpus: Float)
}

pub type BeamSchedulers {
  BeamSchedulers(
    schedulers: Int,
    schedulers_online: Int,
    dirty_cpu_schedulers_online: Int,
  )
}

pub type Affinity {
  Affinity(
    cpu_ids: List(Int),
    cgroup_cpu_quota: Result(CgroupQuota, Nil),
    scheduling_model: SchedulingModel,
    beam_schedulers: BeamSchedulers,
  )
}

pub type Topology {
  Topology(
    probe: Probe,
    host: Host,
    memory: Memory,
    isa: Isa,
    is_hybrid: Bool,
    logical_cpus: Int,
    physical_cores: Int,
    packages: Int,
    dies: Int,
    perf_levels: List(PerfLevel),
    clusters: List(Cluster),
    caches: List(Cache),
    clock_domains: List(ClockDomain),
    numa_nodes: List(NumaNode),
    cpus: List(LogicalCpu),
    affinity: Affinity,
  )
}
