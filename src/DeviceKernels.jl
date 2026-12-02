# Device search: DeviceSearch, its workspace type and the backend selection; the
# kernel itself lives in ext/WaitingTimesKernelAbstractionsExt.jl.

using .Backends: get_best_backend

"""
    DeviceSearch(backend = get_best_backend(; prefer = :none))

The guarded scan as a KernelAbstractions kernel: one work-item per index scans
forward from its position until the target is reached, after an O(1)
censoring test on the host-computed suffix maxima. Provided by the
KernelAbstractions extension (`using KernelAbstractions`) on its CPU backend
and on every GPU backend probed through the CUDA, AMDGPU, oneAPI or Metal
extension. Results equal [`NaiveSearch`](@ref) bit for bit. Value and time
types wider than 64 bits are refused with an `ArgumentError`: the SPIR-V
targets (oneAPI, and the CPU backend of KernelAbstractions 0.10) have no
128-bit integers. Work is that of
the guarded scan ([`scan_work`](@ref) with `guarded = true`); as a reference
kernel it is bounded by `[limits].max_reference_work` before a check is
launched.
"""
struct DeviceSearch{B} <: AbstractSearch
    backend::B
end
DeviceSearch() = DeviceSearch(get_best_backend(; prefer = :none))

"refuse value or time types the device kernel cannot compile for"
function check_device_types(::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    sizeof(Tv) <= 8 && sizeof(Tt) <= 8 || throw(ArgumentError(
        "DeviceSearch takes value and time types of at most 64 bits, got $Tv values " *
        "and $Tt times; use another kernel",
    ))
    return nothing
end

# values, times, suffix maxima and result buffer on the backend: host memory on
# the CPU backend, device memory on a GPU (bounded there by [limits].max_vram_gb)
function workspace_bytes(::DeviceSearch, s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    length(s) * (2 * sizeof(Tv) + 2 * sizeof(Tt))
end

"""
    DeviceWorkspace

Series arrays resident on the device, the suffix maxima and the result
buffer, uploaded once per series and reused across thresholds, with the host
arrays they were uploaded from.

$(TYPEDFIELDS)
"""
struct DeviceWorkspace{Q, T, M, R, HV, HT}
    "host values the workspace was uploaded from"
    host_values::HV
    "host times the workspace was uploaded from"
    host_times::HT
    "values on the device"
    values::Q
    "times on the device"
    times::T
    "suffix maxima on the device"
    suffix::M
    "result buffer on the device"
    result::R
    "number of observations"
    N::Int
end

"""
Device access is serialised: GPU drivers are not reliably safe under
concurrent multi-task launches (observed with Level Zero).
"""
const DEVICE_LOCK = ReentrantLock()

"""
$(TYPEDSIGNATURES)

[`DeviceSearch`](@ref) on the backend selected by `backend` (`:none` for the CPU,
`:auto` for the first functional GPU, or a named backend), following
[`Backends.get_best_backend`](@ref).
"""
device_search(backend::Symbol = :auto) = DeviceSearch(get_best_backend(; prefer = backend))
