"""
Pipeline orchestration: prepare a series from a configuration, generate the
collection of waiting-time distributions with resume and reference checks, and
validate kernels against the reference kernel.
"""
module Orchestrator

using Dates: DateTime, UTC, now
using DocStringExtensions: TYPEDFIELDS, TYPEDSIGNATURES
using Logging: @info, @warn
using ProgressMeter: finish!, next!
using Random: AbstractRNG, MersenneTwister, shuffle
using TimerOutputs: TimerOutputs, TimerOutput, @timeit, ncalls
using ..WaitingTimes: WaitingTimes, AbstractSearch, DeviceSearch, FenwickSweep, GapEntry,
                      GuardedSearch, INT32_NARROWING_LIMIT,
                      NaiveSearch,
                      PreparationRecord, QuantizedSeries, SegmentTreeSearch,
                      StreamingSearch, Threshold,
                      WaitingTimeDistribution, censoring_counts, class_columns, classify,
                      empirical_distribution, format_threshold, gap_entries, nsamples,
                      parse_threshold, record_length, sampling_step, scan_work,
                      segment_lengths, support, waiting_times!, with_step, workspace,
                      workspace_bytes
using ..Config: Settings, load_settings, resolved_step, step_tag, threshold_decimals,
                threshold_list
using ..Provenance: SourceSummary, active_manifest, artefact_id, backup_existing!,
                    content_hash,
                    file_sha256, hardware_fingerprint, package_git_state, package_identity,
                    read_toml, record_to_dict, session_id, slugify, source_summary,
                    toml_ready, write_hardware_fingerprint, write_toml
using ..Preprocessing: RawSeries, apply_steps, index_series, quantized_series,
                       read_gap_intervals, read_gap_span, read_series, resolution_digits,
                       suggest_digits
using ..Storage: MANIFEST_FILE, SOURCE_FILE, censoring_path, partition_path, read_index,
                 read_series_files, series_declarations, write_censoring,
                 write_collection_readme,
                 write_distribution,
                 write_index, write_series_files, write_summary, write_waiting_times
using ..Monitoring: run_progress, with_run_logging
using ..Backends: backend_name, device_fingerprint, host_backend, reclaim_device_memory!

export CollectionHandle, PreparedSeries, SourceRecord, ValidationReport, ComparisonResult,
       KernelSummary, run_pipeline, prepare, generate, validate

"provenance schema written into metadata files"
const SCHEMA = "waitingtimes-provenance/7"

"""
    CollectionHandle

Result of a generation run: identifiers, directory and what the session did.

$(TYPEDFIELDS)
"""
struct CollectionHandle
    "collection identifier"
    id::String
    "collection directory"
    dir::String
    "series identifier"
    series_id::String
    "dataset identifier"
    dataset_id::String
    "session identifier"
    session::String
    "thresholds computed in this session (fixed-decimal strings)"
    computed::Vector{String}
    "thresholds skipped because partitions existed"
    skipped::Vector{String}
    "reference check records"
    reference_checks::Vector{Dict{String, Any}}
end

# --- dataset descriptors -----------------------------------------------------

"""
$(TYPEDSIGNATURES)

Dataset descriptor named by `[input].dataset`, read from
`<config dir>/datasets/<name>.toml`; `nothing` when the setting is empty.
"""
function dataset_descriptor(settings::Settings)
    isempty(settings.dataset) && return nothing
    path = joinpath(settings.config_dir, "datasets", settings.dataset * ".toml")
    isfile(path) || throw(ArgumentError("dataset descriptor not found: $path"))
    return read_toml(path)
end

"""
    SourceRecord

The source descriptor of an input as `prepare` records it.

$(TYPEDFIELDS)
"""
struct SourceRecord
    "absolute path of the descriptor"
    path::String
    "SHA-256 of the descriptor file"
    sha256::String
    "the descriptor's table"
    descriptor::Dict{String, Any}
    "its normalised identity"
    summary::SourceSummary
end

"""
$(TYPEDSIGNATURES)

Source descriptor named by `[input].source_descriptor` as a
[`SourceRecord`](@ref): its path and checksum, the parsed table and its
normalised identity ([`source_summary`](@ref WaitingTimes.Provenance.source_summary));
`nothing` when the setting is empty. Any TOML file is accepted and recorded
verbatim; a producer version below the minimum the package reads is reported
with a warning and recorded, a descriptor without code identity with a note.
"""
function source_record(settings::Settings)
    isempty(settings.source_descriptor) && return nothing
    path = settings.source_descriptor
    descriptor = read_toml(path)
    summary = source_summary(descriptor)
    summary.compat_checked && !summary.compat_satisfied &&
        @warn "[input] source_descriptor names a producer version this version of WaitingTimes does not read" producer=summary.producer version=summary.producer_version minimum=summary.producer_compat
    summary.identity ||
        @info "[input] source_descriptor records no git_tree_sha1; the producer's code is not identified" producer=summary.producer
    return SourceRecord(path, file_sha256(path), descriptor, summary)
end

# --- kernels -----------------------------------------------------------------

"""
$(TYPEDSIGNATURES)

Search kernel named by `[algorithm].search`; `:device` is a `DeviceSearch` on
`[algorithm].backend`, which needs KernelAbstractions loaded in the session
(`:none` for its CPU backend; a GPU backend also needs its package loaded).
"""
function make_kernel(settings::Settings)
    s = settings.search
    s === :naive && return NaiveSearch(; chunk_size = settings.chunk_size)
    s === :guarded && return GuardedSearch(; chunk_size = settings.chunk_size)
    s === :segment_tree && return SegmentTreeSearch(; chunk_size = settings.chunk_size)
    s === :fenwick_sweep && return FenwickSweep()
    s === :streaming && return StreamingSearch()
    s === :device && return WaitingTimes.device_search(settings.backend)
    throw(ArgumentError("unknown search $s"))
end

function make_reference_kernel(settings::Settings)
    settings.reference_kernel === :naive ? NaiveSearch(; chunk_size = settings.chunk_size) :
    settings.reference_kernel === :guarded ?
    GuardedSearch(; chunk_size = settings.chunk_size) :
    WaitingTimes.device_search(settings.backend)
end

"""
    kernel_name(alg::AbstractSearch)

Name of a kernel as `[algorithm].search` spells it (`naive`, `guarded`,
`segment_tree`, `fenwick_sweep`, `streaming`, `device`); the lowercased type
name for any other kernel.
"""
function kernel_name end
kernel_name(::NaiveSearch) = "naive"
kernel_name(::GuardedSearch) = "guarded"
kernel_name(::SegmentTreeSearch) = "segment_tree"
kernel_name(::FenwickSweep) = "fenwick_sweep"
kernel_name(::StreamingSearch) = "streaming"
kernel_name(::DeviceSearch) = "device"
kernel_name(alg::AbstractSearch) = lowercase(string(nameof(typeof(alg))))

"""
$(TYPEDSIGNATURES)

Host memory estimate in bytes for one threshold of `s` with `alg`: the series
arrays (values and times) and the result vector, ``N (\\mathrm{sizeof}(T_v) +
2\\,\\mathrm{sizeof}(T_t))``, and the gap intervals; the workspace of `alg`
(`workspace_bytes`), which is device memory for a device kernel on a GPU and
which `memory_budget` then counts against the device bound instead; and the
transients of one threshold
(`transient_bytes`), which include the dense waiting-time table when
`store_waiting_times` is set.
"""
function estimate_memory_bytes(s::QuantizedSeries{Tv, Tt}, alg::AbstractSearch;
        store_waiting_times::Bool = false) where {Tv, Tt}
    N = length(s)
    base = N * (sizeof(Tv) + 2 * sizeof(Tt)) + 2 * sizeof(Tt) * length(s.gaps)
    return base + workspace_bytes(alg, s) +
           transient_bytes(s; store_waiting_times = store_waiting_times)
end

"""
$(TYPEDSIGNATURES)

Bytes allocated per threshold after the search, as an upper bound with a
support of at most ``N`` values: `classify` (classes, ``N`` bytes; lower and
upper bounds, ``2N\\,\\mathrm{sizeof}(T_t)``; gap starts, 8 bytes per gap),
`empirical_distribution` (the sorted sample and the support,
``2N\\,\\mathrm{sizeof}(T_t)``; counts, probability mass and cumulative
distribution, ``24N``), `class_columns` (``16N``), `censoring_counts` (the
censoring times and their distinct values, ``2N\\,\\mathrm{sizeof}(T_t)``;
their counts, ``8N``) and, when `store_waiting_times` is set, the dense table
of `tau`, `class`, `lower` and `upper`, ``N (1 + 3\\,\\mathrm{sizeof}(T_t))``,
about ``25N``.
"""
function transient_bytes(s::QuantizedSeries{Tv, Tt};
        store_waiting_times::Bool = false) where {Tv, Tt}
    N = length(s)
    classification = N + 2N * sizeof(Tt) + 8 * length(s.gaps)
    distribution = 2N * sizeof(Tt) + 3 * 8N
    columns = 2 * 8N
    censoring = 2N * sizeof(Tt) + 8N
    dense = store_waiting_times ? N * (1 + 3 * sizeof(Tt)) : 0
    return classification + distribution + columns + censoring + dense
end

# --- prepare -----------------------------------------------------------------

"""
    PreparedSeries

The series of a configuration after reading, preprocessing and quantisation,
with its identifiers and what a collection stores beside it. Returned by
[`prepare`](@ref).

$(TYPEDFIELDS)
"""
struct PreparedSeries{S <: QuantizedSeries}
    "the prepared series on the configured time axis"
    series::S
    "dataset identifier"
    dataset_id::String
    "dataset slug"
    dataset_slug::String
    "hashed identity of the dataset"
    dataset_identity::Dict{String, Any}
    "series identifier"
    series_id::String
    "series slug: the dataset slug and the tags of the preprocessing steps"
    series_slug::String
    "hashed identity of the series"
    series_identity::Dict{String, Any}
    "dataset descriptor, `nothing` without one"
    descriptor::Union{Nothing, Dict{String, Any}}
    "source descriptor record, `nothing` without one"
    source::Union{Nothing, SourceRecord}
    "the series after preprocessing, before quantisation"
    raw::RawSeries
    "`:elapsed` or `:index`"
    time_axis::Symbol
    "row ordinal of every observation in the prepared input"
    rows::Vector{Int}
    "time of every observation on the clock of the input"
    time_original::Vector{Int64}
    "gaps of the clock of the input, with kinds"
    gaps_original::Vector{GapEntry{Int64}}
    "time unit of the clock of the input"
    time_unit_original::Symbol
    "epoch of the clock of the input, `nothing` for none"
    epoch::Union{Nothing, DateTime}
end

"""
$(TYPEDSIGNATURES)

Path of the input file of `settings` as the preparation record names it:
relative to `[output].root`, the directory that holds the collection, with `/`
as separator, so that `normpath(joinpath(dirname(collection), path))` names the
input (resolved lexically, symbolic links not followed). When the input and the
root share no directory below the filesystem root, or lie on different drives,
the relative path would spell out the input's absolute path, and the file name
alone is recorded.
"""
function recorded_input_path(settings::Settings)
    input = normpath(abspath(settings.input_path))
    root = normpath(abspath(settings.output_root))
    a, b = splitpath(input), splitpath(root)
    same(x, y) = Sys.iswindows() ? uppercase(x) == uppercase(y) : x == y
    shared = 0
    while shared < min(length(a), length(b)) && same(a[shared + 1], b[shared + 1])
        shared += 1
    end
    shared <= 1 && return basename(input)
    # built from the components compared above, so the rule and the path agree
    return join([fill("..", length(b) - shared); a[(shared + 1):end]], "/")
end

"""
$(TYPEDSIGNATURES)

Read, preprocess and quantise the series described by `settings`. Returns a
[`PreparedSeries`](@ref): the series on the configured time axis, its
identifiers and slugs, and what the collection stores beside it (the row
ordinal and the original clock of every observation, the gaps of that clock
with their kinds, and that clock's unit and epoch).
"""
function prepare(settings::Settings)
    descriptor = dataset_descriptor(settings)
    rs = read_series(settings.input_path; format = settings.input_format,
        value_column = settings.value_column, time_column = settings.time_column,
        time_unit = settings.time_unit, time_format = settings.time_format,
        epoch_unit = settings.epoch_unit, delimiter = settings.delimiter,
        header = settings.header, missing_policy = settings.missing_policy,
        tie_policy = settings.tie_policy)
    # the record names the input relative to the output root, which holds the
    # collection, not by its place on this machine
    rs = RawSeries(rs.values, rs.times, rs.time_unit, rs.epoch,
        PreparationRecord(recorded_input_path(settings), rs.record.source_sha256,
            rs.record.steps))
    if descriptor !== nothing && haskey(descriptor, "sha256") &&
       !isempty(descriptor["sha256"])
        descriptor["sha256"] == rs.record.source_sha256 || throw(ArgumentError(
            "input file checksum $(rs.record.source_sha256) differs from the descriptor's $(descriptor["sha256"])",
        ))
    end
    rs = apply_steps(rs, settings.steps)
    digits, rs = resolve_digits(settings, rs)
    resolution = resolution_digits(rs)
    resolution === nothing || resolution <= digits ||
        @warn "[quantization] digits is below the recorded resolution of the prepared series; quantisation merges distinct values" digits resolution
    declared = isempty(settings.declared_gaps) ? Tuple{Int64, Int64}[] :
               read_gap_intervals(settings.declared_gaps)
    span = isempty(settings.declared_gaps) ? nothing : read_gap_span(settings.declared_gaps)
    check_declarations(rs, settings, span, declared)
    # Int32 values only where q_n + d stays within Int32 for every configured threshold
    δ_max = settings.threshold_mode === :explicit ? maximum(settings.threshold_values) :
            settings.threshold_max
    narrow = δ_max * 10.0^digits < INT32_NARROWING_LIMIT
    s_clock = quantized_series(rs, digits; detect = settings.gap_detect,
        cadence = settings.gap_cadence, declared = declared,
        step = settings.sampling_step, span = span, narrow = narrow)
    s = settings.time_axis === :index ?
        index_series(rs, s_clock; detect = settings.gap_detect !== :none) : s_clock

    source = source_record(settings)
    dataset_identity = Dict{String, Any}("sha256" => rs.record.source_sha256,
        "value_column" => settings.value_column, "time_column" => settings.time_column,
        "format" => settings.input_format, "delimiter" => settings.delimiter,
        "header" => settings.header)
    source === nothing || (dataset_identity["source_sha256"] = source.sha256)
    dataset_slug = String(descriptor === nothing ?
                          slugify(splitext(basename(settings.input_path))[1] * "-" *
                                  string(settings.value_column)) :
                          slugify(get(descriptor, "slug", settings.dataset)))
    dataset_id = artefact_id("dataset", dataset_slug, dataset_identity)
    series_identity = Dict{String, Any}("dataset" => dataset_id,
        "time_unit" => settings.time_unit, "epoch_unit" => settings.epoch_unit,
        "missing_policy" => settings.missing_policy, "tie_policy" => settings.tie_policy,
        "steps" => resolved_step.(settings.steps), "digits" => digits,
        "declared_gaps_sha256" =>
            isempty(settings.declared_gaps) ? "" :
            file_sha256(settings.declared_gaps),
        "gap_detect" => settings.gap_detect, "gap_cadence" => settings.gap_cadence,
        "time_axis" => settings.time_axis, "time_format" => settings.time_format)
    # only when declared, so that the identifiers of configurations without it stay
    settings.sampling_step === nothing ||
        (series_identity["sampling_step"] = settings.sampling_step)
    series_slug = String(isempty(settings.steps) ? dataset_slug :
                         dataset_slug * "+" * join(step_tag.(settings.steps), "+"))
    series_id = artefact_id("series", series_slug, series_identity)
    return PreparedSeries(s, dataset_id, dataset_slug, dataset_identity, series_id,
        series_slug, series_identity, descriptor, source, rs, settings.time_axis,
        findall(!ismissing, rs.values), s_clock.times, gap_entries(s_clock),
        rs.time_unit, rs.epoch)
end

"""
Refuse, naming the configuration key or the file, a declared sampling step that
a spacing of the observations of `rs` does not follow, a declared observation
span that does not hold them, and an interval of `declared` (the gaps of the
file `settings.declared_gaps`, pairs or named tuples with `start` and `stop`)
that lies outside the observation span (the declared `span`, else from the
first to the last observation) or contains an observation. Spacings are tested
in `Int128`, so that one beyond `typemax(Int64)` that is a multiple of the step
passes here; the series constructor refuses a record of that extent.
"""
function check_declarations(rs, settings::Settings, span, declared = ())
    observed = findall(!ismissing, rs.values)
    isempty(observed) && return nothing            # refused when the series is built
    row_times = rs.times
    # times of the observations: the stamps, or the row ordinal from the first observation
    t = row_times === nothing ? Int64.(observed .- (first(observed) - 1)) :
        row_times[observed]
    step = settings.sampling_step
    if step !== nothing
        for k in 2:length(observed)
            a, b = t[k - 1], t[k]
            spacing = Int128(b) - Int128(a)   # cannot wrap
            rem(spacing, step) == 0 || throw(ArgumentError(
                "[input] sampling_step = $step: the observations at $a and $b (rows " *
                "$(observed[k - 1]) and $(observed[k]) of the prepared input) are " *
                "$spacing apart, not a multiple of it",
            ))
        end
    end
    t_first, t_last = first(t), last(t)
    if span !== nothing
        (span[1] <= t_first && span[2] > t_last) || throw(ArgumentError(
            "span = [$(span[1]), $(span[2])] of $(settings.declared_gaps) does not hold " *
            "the observations, which run from $t_first to $t_last",
        ))
    end
    file = settings.declared_gaps
    for iv in declared
        a, b = iv isa NamedTuple ? (iv.start, iv.stop) : (iv[1], iv[2])
        # [a, b) within the span: b <= stop, or b - 1 <= t_last in Int128, which cannot wrap
        inside = span === nothing ? (a >= t_first && Int128(b) - 1 <= t_last) :
                 (a >= span[1] && b <= span[2])
        inside || throw(ArgumentError(
            span === nothing ?
            "$file: the declared gap [$a, $b) lies outside the observation span, " *
            "which runs from the first observation at $t_first to the last at $t_last" :
            "$file: the declared gap [$a, $b) lies outside the observation span " *
            "[$(span[1]), $(span[2]))",
        ))
        i = searchsortedfirst(t, a)
        i <= length(t) && t[i] < b &&
            throw(ArgumentError(
                "$file: the declared gap [$a, $b) contains the observation at $(t[i]) " *
                "(row $(observed[i]) of the prepared input)",
            ))
    end
    return nothing
end

"""
$(TYPEDSIGNATURES)

The `digits` of the run: the configured value, or for `digits = "auto"` the
choice of [`suggest_digits`](@ref WaitingTimes.Preprocessing.suggest_digits)
under the threshold grid and the `auto_*` keys, recorded in the preparation
record of `rs` and logged. An automatic choice that meets the tolerance at no
grid up to `auto_max_digits` is an error. Returns the digits and `rs`, with
the choice recorded when it was automatic.
"""
function resolve_digits(settings::Settings, rs)
    settings.digits === nothing || return settings.digits, rs
    choice = suggest_digits(rs; min_digits = threshold_decimals(settings),
        tolerance = settings.auto_tolerance, step_ratio = settings.auto_step_ratio,
        max_digits = settings.auto_max_digits)
    choice.rule === :max_digits && throw(ArgumentError(
        "[quantization] digits = \"auto\" meets auto_tolerance = $(settings.auto_tolerance) at no grid up to auto_max_digits = $(settings.auto_max_digits) (last distance $(choice.ks)); raise auto_max_digits or set digits",
    ))
    summary = Dict{String, Any}("digits" => choice.digits, "rule" => String(choice.rule))
    for key in (:resolution, :dispersion_digits, :increment_scale, :ks)
        value = getfield(choice, key)
        value === nothing || (summary[String(key)] = value)
    end
    record = with_step(rs.record, :suggest_digits,
        Dict{String, Any}("min_digits" => choice.min_digits,
            "tolerance" => settings.auto_tolerance, "step_ratio" =>
                settings.auto_step_ratio,
            "max_digits" => settings.auto_max_digits),
        summary)
    @info "[quantization] digits = \"auto\"" digits=choice.digits rule=choice.rule ks=choice.ks
    return choice.digits, RawSeries(rs.values, rs.times, rs.time_unit, rs.epoch, record)
end

# --- generate ----------------------------------------------------------------

function collection_identity(p::PreparedSeries, settings::Settings)
    return Dict{String, Any}("series" => p.series_id, "mode" => String(settings.mode))
end

"""
$(TYPEDSIGNATURES)

The description of the prepared series written to `series.toml` and into the
`[series]` section of `metadata.toml`: record, grid, time axis and the clock
of the input, the record structure (sampling step and whether it is declared,
record length, number of segments or stretches of observed time, and the
observation span `[start, stop)` and whether it is declared) and the number of
gaps of each kind.
"""
function series_summary(p::PreparedSeries)
    s = p.series
    kinds = Dict{String, Any}()
    for k in s.gap_kinds
        kinds[k] = get(kinds, k, 0) + 1
    end
    declared_span = s.span
    span = declared_span === nothing ?
           [first(s.times), Base.checked_add(last(s.times), 1)] :
           [declared_span[1], declared_span[2]]
    out = Dict{String, Any}("id" => p.series_id, "record" => record_to_dict(s.record),
        "digits" => s.digits, "value_type" => string(eltype(s.values)),
        "time_axis" => String(p.time_axis), "time_unit" => String(s.time_unit),
        "time_unit_original" => String(p.time_unit_original),
        "n_observed" => length(s),
        "n_gaps" => length(s.gaps), "gap_kinds" => kinds,
        "sampling_step" => Int(sampling_step(s)),
        "sampling_step_declared" => s.step !== nothing,
        "record_length" => record_length(s),
        "n_segments" => length(segment_lengths(s)),
        "span" => span, "span_declared" => declared_span !== nothing)
    s.epoch === nothing || (out["epoch"] = s.epoch)
    p.epoch === nothing || (out["epoch_original"] = p.epoch)
    return out
end

"`[series]` table of `metadata.toml`: the summary of the prepared series with its slug and identity"
function series_metadata(p::PreparedSeries)
    series = series_summary(p)
    series["slug"] = p.series_slug
    series["identity"] = p.series_identity
    return series
end

"""
whether the collection directory `dir` holds a stored series: `series.toml`, which the
session that stores the series writes last, or a file under `distributions/`
"""
function series_stored(dir::AbstractString)
    partitions = joinpath(dir, "distributions")
    return isfile(joinpath(dir, "series.toml")) ||
           (isdir(partitions) && !isempty(readdir(partitions)))
end

function initial_metadata(id, p::PreparedSeries, settings::Settings)
    meta = Dict{String, Any}(
        "schema" => SCHEMA,
        "artefact" => Dict{String, Any}("id" => id, "kind" => "collection",
            "created" => now(UTC), "parents" => [p.series_id]),
        "identity" => collection_identity(p, settings),
        "series" => series_metadata(p),
        "dataset" => Dict{String, Any}("id" => p.dataset_id, "slug" => p.dataset_slug,
            "identity" => p.dataset_identity,
            "descriptor" =>
                p.descriptor === nothing ? Dict{String, Any}() : p.descriptor),
        "sessions" => Any[]
    )
    if p.source !== nothing
        meta["source"] = merge(
            Dict{String, Any}("file" => SOURCE_FILE,
                "sha256" => p.source.sha256, "descriptor" => p.source.descriptor),
            Dict{String, Any}(String(k) => v for (k, v) in pairs(p.source.summary)))
    end
    return meta
end

"""
$(TYPEDSIGNATURES)

Entry of `index.toml` for the partition of `δ`: file, checksum, session, mode,
the accounting of the indices, the number of waiting times and their minimum,
maximum, mean and median, the seconds spent and the kernel.
"""
function index_entry(
        δ::Threshold, d::WaitingTimeDistribution, file, sha, session, seconds, kernel)
    sup = support(d)
    K = nsamples(d)
    expanded_median = K == 0 ? missing : weighted_median(sup, d.counts)
    return Dict{String, Any}(
        "delta" => format_threshold(δ), "file" => file, "sha256" => sha, "session" =>
            session,
        "mode" => String(d.mode), "n_candidates" => d.n_candidates, "n_exact" => d.n_exact,
        "n_gap_crossing" => d.n_gap_crossing, "n_right_censored" => d.n_right_censored,
        "n_waiting" => K, "tau_min" => K == 0 ? missing : first(sup),
        "tau_max" => K == 0 ? missing : last(sup),
        "tau_mean" => K == 0 ? missing : sum(Float64.(sup) .* d.counts) / K,
        "tau_median" => expanded_median, "seconds" => seconds, "kernel" => kernel)
end

function weighted_median(values, weights)
    half = sum(weights) / 2
    acc = 0
    for (v, w) in zip(values, weights)
        acc += w
        acc >= half && return v
    end
    return last(values)
end

"""
$(TYPEDSIGNATURES)

Rewrite `index.toml` and `summary.csv` of the collection in `dir` from the
partition entries `existing` (keyed by threshold string), sorted on the grid
integer of the threshold for a grid of `digits` decimals. Returns the sorted
entries.
"""
function write_index_files(dir::AbstractString, existing::AbstractDict, digits::Integer)
    entries = sort!(collect(values(existing));
        by = e -> parse_threshold(e["delta"], digits).d)
    write_index(dir, entries)
    write_summary(dir, entries)
    return entries
end

"""
$(TYPEDSIGNATURES)

Record of the session `session` written to `sessions/<id>.toml`: identifier,
creation time, kernel and backend of `alg`, threads, chunk size, package
version, git state, code identity, Julia version, configuration hash, memory
estimate and `status` (`"running"` while the session computes, `"completed"`
once the record is final). Further entries are passed as keywords (`hardware`,
`deltas_computed`, `reference_checks`, `timings`, ...).
"""
function session_record(session::AbstractString, created, alg::AbstractSearch,
        settings::Settings, git::AbstractString, identity::AbstractDict,
        memory_bytes::Integer; status::AbstractString, entries...)
    record = Dict{String, Any}("id" => session, "created" => created,
        "kernel" => kernel_name(alg),
        "backend" =>
            alg isa DeviceSearch ? backend_name(alg.backend) : String(settings.backend),
        "threads" => Threads.nthreads(), "chunk_size" => settings.chunk_size,
        "package_version" => string(pkgversion(WaitingTimes)), "git" => git,
        "producer" => identity, "julia" => string(VERSION),
        "config_hash" => content_hash(settings.raw),
        "memory_estimate_bytes" => memory_bytes, "status" => String(status))
    for (key, value) in entries
        record[String(key)] = value
    end
    return record
end

"""
$(TYPEDSIGNATURES)

Memory budget of a session: the host estimate of `alg` on `s`, with the
workspace of a host `reference` and the `held_bytes` the caller keeps beside
the series, against `[limits].max_ram_gb`, the bound in
bytes, and the device kernels among `alg` and `reference`, those on a GPU each
checked against `[limits].max_vram_gb` with its backend logged. Throws
`ArgumentError` above either bound.
"""
function memory_budget(settings::Settings, s::QuantizedSeries, alg::AbstractSearch,
        reference::Union{Nothing, AbstractSearch}; held_bytes::Integer = 0)
    on_host(k) = !(k isa DeviceSearch) || host_backend(k.backend)
    bytes = held_bytes + estimate_memory_bytes(s, alg;
        store_waiting_times = settings.store_waiting_times)
    # the workspace of a GPU kernel is device memory, checked below
    on_host(alg) || (bytes -= workspace_bytes(alg, s))
    # the reference workspace is held through the session
    reference !== nothing && on_host(reference) && (bytes += workspace_bytes(reference, s))
    limit = settings.max_ram_gb * 2^30
    bytes <= limit || throw(ArgumentError(
        "estimated memory $(round(bytes / 2^30; digits = 2)) GiB exceeds [limits] max_ram_gb = $(settings.max_ram_gb)",
    ))
    devices = DeviceSearch[k for k in (alg, reference) if k isa DeviceSearch]
    for k in devices
        host_backend(k.backend) && continue
        vram = workspace_bytes(k, s)
        vram <= settings.max_vram_gb * 2^30 || throw(ArgumentError(
            "estimated device memory $(round(vram / 2^30; digits = 2)) GiB exceeds [limits] max_vram_gb = $(settings.max_vram_gb)",
        ))
        @info "device backend" name=backend_name(k.backend) device_gib=round(vram/2^30; digits = 3)
    end
    return (; bytes, limit, devices)
end

"""
$(TYPEDSIGNATURES)

Classify the waiting times `τ` of threshold `δ`, build the distribution in the
configured mode, write the partition, its censoring histogram (the bounds in the
convention of the mode, `censoring_counts`) and, under
`[output].store_waiting_times`, the dense file with the bounds of `classify` in
either mode (a file found in the place of any of them is
backed up first), and return the index entry with the censoring file and its
checksum. `search_seconds` is the search time attributed to the threshold.
"""
function write_partition!(timer, dir, id, session, δ::Threshold, τ, s::QuantizedSeries,
        settings::Settings, alg::AbstractSearch, search_seconds::Float64)
    key = format_threshold(δ)
    seconds = search_seconds + @elapsed begin
        class, lower, upper = @timeit timer "distribution" classify(τ, s)
        d = @timeit timer "distribution" empirical_distribution(τ, δ, s, class;
            mode = settings.mode)
        exact, gap_crossing = class_columns(τ, class, d)
        bounds, bound_counts = censoring_counts(class, s, settings.mode)
    end
    path = partition_path(dir, δ, settings.output_format)
    cens_path = censoring_path(dir, δ, settings.output_format)
    # a file already here is a partition rewritten under [output].overwrite, or one an
    # interrupted session left out of the index; neither is overwritten
    backup_existing!(path)
    backup_existing!(cens_path)
    metadata = Dict("schema" => SCHEMA, "collection" => id, "delta" => key,
        "session" => session, "mode" => String(settings.mode))
    sha = @timeit timer "write" write_distribution(path, d,
        settings.output_format; metadata = metadata, exact = exact,
        gap_crossing = gap_crossing)
    cens_sha = @timeit timer "write" write_censoring(cens_path, bounds,
        bound_counts, settings.output_format; metadata = metadata)
    if settings.store_waiting_times
        wt_path = joinpath(dir, "waiting_times",
            "delta=" * key * "." *
            (settings.output_format === :arrow ? "arrow" : "csv"))
        backup_existing!(wt_path)
        @timeit timer "write" write_waiting_times(
            wt_path, τ, class, lower, upper,
            settings.output_format; metadata = metadata)
    end
    entry = index_entry(δ, d, relpath(path, dir), sha, session, seconds,
        kernel_name(alg))
    entry["censoring_file"] = relpath(cens_path, dir)
    entry["censoring_sha256"] = cens_sha
    return entry
end

"""
$(TYPEDSIGNATURES)

Close the session: rewrite the index files, copy the manifest and the hardware
fingerprint, write the final session record (`status = "completed"`), merge the
producer, environment and session entries into `meta` and write
`metadata.toml`, and regenerate the collection README.
"""
function finish_session!(timer, ctx, meta::AbstractDict, p::PreparedSeries,
        settings::Settings, alg::AbstractSearch, existing::AbstractDict, computed, skipped,
        checks)
    (; dir, session, session_path, created, git, identity, manifest, bytes) = ctx
    entries = write_index_files(dir, existing, p.series.digits)

    manifest_sha = ""
    if manifest === nothing
        @warn "no resolved manifest for the active environment; the session records no dependency versions"
    else
        cp(manifest, joinpath(dir, "sessions", session * ".manifest.toml"); force = true)
        cp(manifest, joinpath(dir, MANIFEST_FILE); force = true)
        manifest_sha = file_sha256(manifest)
    end
    hardware = hardware_fingerprint()
    device_report = alg isa DeviceSearch ? device_fingerprint(alg.backend) : ""
    write_hardware_fingerprint(joinpath(dir, "sessions", session * ".hardware.txt");
        device_report = device_report)
    cp(joinpath(dir, "sessions", session * ".hardware.txt"), joinpath(dir, "hardware.txt"); force = true)
    record = session_record(session, created, alg, settings, git, identity, bytes;
        status = "completed", manifest_sha256 = manifest_sha, hardware = hardware,
        deltas_computed = computed, deltas_skipped = skipped,
        reference_checks = checks, timings = timings(timer))
    write_toml(session_path, record)
    meta["producer"] = merge(
        Dict{String, Any}("name" => "WaitingTimes",
            "version" => string(pkgversion(WaitingTimes)), "session" => session),
        identity)
    meta["environment"] = Dict{String, Any}("manifest_sha256" => manifest_sha,
        "manifest_file" => manifest === nothing ? "" : MANIFEST_FILE,
        "julia" => string(VERSION), "session" => session)
    push!(meta["sessions"],
        Dict{String, Any}("id" => session, "created" => record["created"],
            "kernel" => record["kernel"], "git" => git, "n_computed" =>
                length(computed),
            "n_skipped" => length(skipped), "n_reference_checks" => length(checks)))
    write_toml(joinpath(dir, "metadata.toml"), meta)
    write_collection_readme(dir, meta, entries, settings.output_format)
    @info "session complete" computed=length(computed) skipped=length(skipped) reference_checks=length(checks) seconds=round(
        TimerOutputs.tottime(timer)/1e9; digits = 2)
    return nothing
end

"""
$(TYPEDSIGNATURES)

Refuse to extend the collection in `dir`, whose metadata `meta` have been read,
when the series `s` prepared in this session differs from the one stored there
in values, times, gap intervals, gap kinds, declared sampling step or declared
observation span. The stored series is read as the collection
states it, with the declared step and span of the `[series]` table of `meta`
([`load_series`](@ref WaitingTimes.Storage.load_series) restores the same), and
the message names what differs.
The identifiers hash the configuration, not the series: a change of the
preprocessing code between two sessions can give another series under the same
identifier, and its
distributions must not join those already written. Gap sources are not
compared: they are labels (the base name of the input for detected gaps, the
name of the gap file for declared ones unless it sets `source`), which the
identifiers leave out, so that a copy of the gap file under another name
extends the collection, and so does a copy of the input whose name leaves the
dataset slug as it was (the slug of the descriptor under `[input].dataset`,
otherwise that of the file name without its extension and the value column).
The stored sources stay. Throws `ArgumentError`.
"""
function check_stored_series(dir::AbstractString, s::QuantizedSeries, meta::AbstractDict)
    # the stored gaps lie inside the stored span, on the stored step
    step, span = series_declarations(meta, joinpath(dir, "metadata.toml"))
    stored = read_series_files(dir, s.digits, s.time_unit; step = step, span = span)
    differing = String[]
    stored.values == s.values || push!(differing, "values")
    stored.times == s.times || push!(differing, "times")
    stored.gaps == s.gaps || push!(differing, "gap intervals")
    stored.gap_kinds == s.gap_kinds || push!(differing, "gap kinds")
    stored.step == s.step || push!(differing, "declared step")
    stored.span == s.span || push!(differing, "declared span")
    isempty(differing) || throw(ArgumentError(
        "the series prepared from this configuration differs from the one stored in " *
        "$dir in its $(join(differing, ", ")) ($(length(s)) against " *
        "$(length(stored)) observations, $(length(s.gaps)) against " *
        "$(length(stored.gaps)) gaps): the collection was " *
        "written from another input or by another version of the preprocessing; " *
        "move it aside to generate it again",
    ))
    return nothing
end

"""
$(TYPEDSIGNATURES)

Identifier of a new session of the collection in `dir`: the candidate `stamp`
(a [`session_id`](@ref)), or `stamp` with the suffix `-2`, `-3`, … when a
session started within the same UTC second holds it, so that no session
overwrites the record or the configuration snapshot of another. Sessions of
one collection are assumed to start one after the other.
"""
function free_session_id(dir::AbstractString, stamp::AbstractString)
    taken(id) = isfile(joinpath(dir, "sessions", id * ".toml")) ||
                isfile(joinpath(dir, "sessions", id * ".config.toml"))
    session, k = String(stamp), 1
    while taken(session)
        k += 1
        session = string(stamp, '-', k)
    end
    return session
end

"""
$(TYPEDSIGNATURES)

Generate (or extend) the collection of waiting-time distributions described
by `settings`: prepare the series, compute every configured threshold not yet
present (every one under `[output].overwrite`, the existing files backed up
first), write partitions, run reference checks, and record the session.
`kernel` replaces the configured search kernel (`[algorithm].search`).
Returns a [`CollectionHandle`](@ref).

The session is resumable: `index.toml` and `summary.csv` are rewritten after a
chunk of thresholds once `[run].checkpoint_seconds` have passed since the
previous rewrite (after every chunk when it is 0), and once more when the
session ends by an error or an interrupt. A threshold enters the index once all
its files are written, and the thresholds rewritten under `[output].overwrite`
leave the index files before the first of them is written again, so a killed
process, or an error while the files of one threshold are written, leaves those
files out of the index. An overwrite session that stops also leaves out the
thresholds it has not written again yet; their old files stay in place. The
next run computes what the index does not list, and backs up a file it finds in
the place of a partition before writing it. A collection of another provenance
schema than `SCHEMA` is refused before anything in its directory changes, and
so is a directory that holds a stored series (`series.toml`, or a file under
`distributions/`) and no `metadata.toml`, the file that states the schema, the
record of the series and the sessions of a collection; the identity, the
stored series and the memory bound are checked before the session writes any
file but its log. The
session record is written with `status = "running"` before the first threshold
and rewritten with `status = "completed"` at the end. With
`[algorithm].reference_checks > 0` the kernel is compared with the reference
kernel on the largest pending threshold within `[limits].max_reference_work`
before any partition is written, and on further thresholds after the last one; a
disagreement raises, and after the last threshold it first removes every
threshold of the session from the index, so that the next run computes them
again.
"""
function generate(settings::Settings; kernel::AbstractSearch = make_kernel(settings))
    p = prepare(settings)
    s = p.series
    id = artefact_id("collection", p.series_slug, collection_identity(p, settings))
    dir = joinpath(settings.output_root, id)
    # a collection of another provenance schema is refused before anything in it changes
    meta_path = joinpath(dir, "metadata.toml")
    if isfile(meta_path)
        schema = get(read_toml(meta_path), "schema", "")
        schema == SCHEMA || throw(ArgumentError(
            "directory $dir holds a collection of provenance schema $(repr(schema)); " *
            "this version extends collections of $SCHEMA only, whose candidate " *
            "indices, detected gaps and merged declarations follow other rules than " *
            "those of earlier schemas: generate the collection again under another " *
            "[output].root, or move the directory away",
        ))
    elseif series_stored(dir)
        # the file that states the schema, the series record and the sessions is gone;
        # the copy a session writes before it moves it into place may be left
        left = isfile(meta_path * ".tmp") ?
               " (metadata.toml.tmp is there, the copy a session writes and then moves " *
               "into place: if it is complete, renaming it to metadata.toml restores " *
               "the file)" : ""
        throw(ArgumentError(
            "directory $dir holds a stored series or distributions and no " *
            "metadata.toml, the file that states the provenance schema of the " *
            "collection, the record of its series and its sessions$left; restore the " *
            "file, or move the directory away to generate the collection again",
        ))
    end
    mkpath(joinpath(dir, "distributions"))
    mkpath(joinpath(dir, "sessions"))
    git = package_git_state(WaitingTimes.package_root())
    identity = package_identity()
    code = isempty(identity["git_commit"]) ? identity["git_tree_sha1"] :
           identity["git_commit"]
    session = free_session_id(dir, session_id(code))
    created = now(UTC)
    manifest = active_manifest()
    session_path = joinpath(dir, "sessions", session * ".toml")
    timer = TimerOutput()
    computed = String[]
    skipped = String[]
    checks = Dict{String, Any}[]
    with_run_logging(joinpath(dir, "run.log"); level = settings.log_level) do
        @info "collection" id dir session series=p.series_id observations=length(s) gaps=length(s.gaps)
        # identity, series and memory bound are checked before the session writes anything
        meta = isfile(meta_path) ? read_toml(meta_path) : initial_metadata(id, p, settings)
        toml_ready(meta["identity"]) == toml_ready(collection_identity(p, settings)) ||
            throw(ArgumentError(
                "directory $dir holds a collection with a different identity",
            ))
        # a collection with distributions keeps its series, with or without series.toml
        stored = series_stored(dir)
        stored && check_stored_series(dir, s, meta)

        alg = kernel
        thresholds = threshold_list(settings, s)
        entries = read_index(dir)
        existing = Dict(e["delta"] => e for e in entries)
        todo = eltype(thresholds)[]
        for δ in thresholds
            key = format_threshold(δ)
            if haskey(existing, key) && !settings.overwrite
                push!(skipped, key)
            else
                push!(todo, δ)
            end
        end
        reference = settings.reference_checks > 0 && !isempty(todo) ?
                    make_reference_kernel(settings) : nothing
        # the prepared input stays referenced until the session ends
        budget = memory_budget(settings, s, alg, reference;
            held_bytes = Base.summarysize(p) - Base.summarysize(s))
        @info "thresholds" total=length(thresholds) existing=length(existing) kernel=kernel_name(alg) memory_gib=round(
            budget.bytes/2^30; digits = 3)

        config_snapshot = joinpath(dir, "config.toml")
        isfile(config_snapshot) || write_toml(config_snapshot, settings.raw)
        write_toml(joinpath(dir, "sessions", session * ".config.toml"), settings.raw)
        p.source === nothing || isfile(joinpath(dir, SOURCE_FILE)) ||
            cp(p.source.path, joinpath(dir, SOURCE_FILE))
        # the session that stores the series writes the [series] table: an earlier one
        # that stopped before its series files were complete left the table of its own
        stored || (meta["series"] = series_metadata(p))
        # loadable from the first session on; a stored series has its metadata
        stored || write_toml(meta_path, meta)
        if !stored
            @timeit timer "series files" begin
                write_series_files(dir, s, settings.output_format; rows = p.rows,
                    time_original = p.time_original,
                    gaps_original = p.time_axis === :index ? p.gaps_original : nothing)
                write_toml(joinpath(dir, "series.toml"), series_summary(p))
            end
        end

        ws = @timeit timer "workspace" workspace(alg, s)
        ws_ref = reference === nothing ? nothing :
                 @timeit timer "workspace" workspace(reference, s)
        # The Fenwick sweep serves every threshold of a batch in one pass; the
        # batch is as large as the memory bound leaves room for, counting the
        # result vector and the per-threshold transients of each threshold.
        Tt = eltype(s.times)
        transient = transient_bytes(s; store_waiting_times = settings.store_waiting_times)
        batch = alg isa FenwickSweep ?
                clamp(
            floor(Int, (budget.limit - budget.bytes) /
                       (length(s) * sizeof(Tt) + transient)),
            1, max(1, length(todo))) : 1
        τs = [Vector{Tt}(undef, length(s)) for _ in 1:min(batch, max(1, length(todo)))]
        write_toml(session_path,
            session_record(session, created, alg, settings, git, identity, budget.bytes;
                status = "running", deltas_skipped = skipped))
        if reference !== nothing
            early = early_reference_check(timer, s, todo, alg, ws, reference, ws_ref,
                settings)
            early === nothing || push!(checks, early)
        end
        progress = run_progress(length(thresholds))
        foreach(_ -> next!(progress), skipped)
        last_checkpoint = time()
        # the thresholds rewritten under [output].overwrite leave the index files before
        # any of their files is backed up, so that no process, killed or not, leaves an
        # entry naming a file moved aside or partly written
        rewritten = filter(key -> haskey(existing, key), format_threshold.(todo))
        if !isempty(rewritten)
            foreach(key -> delete!(existing, key), rewritten)
            @timeit timer "write" write_index_files(dir, existing, s.digits)
        end
        unindexed = false   # whether `existing` differs from the index files
        try
            for chunk in Iterators.partition(todo, batch)
                outs = τs[1:length(chunk)]
                search_seconds = @elapsed @timeit timer "search" begin
                    if alg isa FenwickSweep
                        waiting_times!(outs, s, collect(chunk), alg; workspace = ws)
                    else
                        waiting_times!(only(outs), s, only(chunk), alg; workspace = ws)
                    end
                end
                for (δ, τ) in zip(chunk, outs)
                    entry = write_partition!(
                        timer, dir, id, session, δ, τ, s, settings, alg,
                        search_seconds / length(chunk))
                    key = entry["delta"]
                    existing[key] = entry
                    unindexed = true
                    push!(computed, key)
                    next!(progress)
                end
                # resume checkpoint: the index files are rewritten with every
                # partition written so far, at most every [run].checkpoint_seconds
                if time() - last_checkpoint >= settings.checkpoint_seconds
                    @timeit timer "write" write_index_files(dir, existing, s.digits)
                    last_checkpoint = time()
                    unindexed = false
                end
            end
        catch
            # an error or an interrupt between two checkpoints still leaves an index of
            # every partition written; failing to write it does not replace the error
            if unindexed
                try
                    write_index_files(dir, existing, s.digits)
                catch index_error
                    @error "index files not written after the session stopped" error=sprint(
                        showerror, index_error, catch_backtrace())
                end
            end
            rethrow()
        end
        unindexed && write_index_files(dir, existing, s.digits)
        finish!(progress)

        if reference !== nothing && !isempty(computed)
            early_key = isempty(checks) ? nothing : checks[1]["delta"]
            append!(checks,
                reference_check!(timer, s, thresholds, computed, alg, ws, reference,
                    ws_ref, settings; exclude = early_key,
                    on_disagreement = () -> unindex_session!(dir, existing, computed,
                        s.digits)))
        end

        ctx = (; id, dir, session, session_path, created, git, identity, manifest,
            bytes = budget.bytes)
        finish_session!(timer, ctx, meta, p, settings, alg, existing, computed, skipped,
            checks)
        for k in budget.devices
            reclaim_device_memory!(k.backend)
        end
    end
    return CollectionHandle(
        id, dir, p.series_id, p.dataset_id, session, computed, skipped, checks)
end

function timings(timer::TimerOutput)
    out = Dict{String, Any}()
    for name in keys(timer.inner_timers)
        section = timer[name]
        out[name] = Dict{String, Any}("seconds" => TimerOutputs.time(section) / 1e9,
            "calls" => ncalls(section))
    end
    out["total_seconds"] = TimerOutputs.tottime(timer) / 1e9
    return out
end

"""
$(TYPEDSIGNATURES)

Compare the kernel `alg` (workspace `ws`) with the kernel `reference`
(workspace `ws_ref`) on the threshold `δ` of `s`, index by index. The scan
work of the comparison ([`scan_work`](@ref), in element comparisons, guarded
unless `reference` is a `NaiveSearch`) is computed from the result of `alg`;
above `max_work` the reference kernel is not run and the comparison is
skipped. Returns `(equal, n_differences, work, skipped, seconds)`: whether the
results agree, the number of differing indices, the work, whether the
comparison was skipped (then `equal = false` and `n_differences = 0`), and the
seconds the reference kernel took.
"""
function compare_with_reference(s::QuantizedSeries, δ::Threshold, alg::AbstractSearch,
        ws, reference::AbstractSearch, ws_ref; max_work::Real)
    τ = Vector{eltype(s.times)}(undef, length(s))
    waiting_times!(τ, s, δ, alg; workspace = ws)
    work = Float64(scan_work(τ, s; guarded = !(reference isa NaiveSearch)))
    work > max_work &&
        return (equal = false, n_differences = 0, work = work, skipped = true,
            seconds = 0.0)
    τ_reference = similar(τ)
    seconds = @elapsed waiting_times!(τ_reference, s, δ, reference; workspace = ws_ref)
    n_differences = count(i -> τ_reference[i] != τ[i], eachindex(τ))
    return (equal = n_differences == 0, n_differences = n_differences, work = work,
        skipped = false, seconds = seconds)
end

"""
$(TYPEDSIGNATURES)

Thresholds for reference comparisons among `thresholds`: the largest, always
included, followed by `n - 1` others drawn without replacement with `rng`
(none for `n <= 1`). Empty when `thresholds` is.
"""
function reference_thresholds(thresholds::AbstractVector, n::Integer, rng::AbstractRNG)
    isempty(thresholds) && return eltype(thresholds)[]
    sorted = sort(thresholds)
    chosen = [last(sorted)]
    append!(chosen, first(shuffle(rng, sorted[1:(end - 1)]), max(0, n - 1)))
    return chosen
end

"session record of one reference comparison `r` at threshold `key`"
function check_record(key::AbstractString, reference::AbstractSearch, r; early::Bool = false)
    record = Dict{String, Any}("delta" => key, "kernel" => kernel_name(reference),
        "skipped" => r.skipped, "work" => r.work)
    if !r.skipped
        record["equal"] = r.equal
        record["seconds"] = r.seconds
    end
    early && (record["early"] = true)
    return record
end

function reference_disagreement(key, alg::AbstractSearch, reference::AbstractSearch)
    error("reference disagreement at delta = $key between $(kernel_name(alg)) and $(kernel_name(reference))")
end

"""
$(TYPEDSIGNATURES)

Scan work of a reference comparison at `δ` ([`scan_work`](@ref), guarded
unless `reference` is a `NaiveSearch`), computed from a run of `alg` alone.
"""
function reference_work(s::QuantizedSeries, δ::Threshold, alg::AbstractSearch, ws,
        reference::AbstractSearch)
    τ = Vector{eltype(s.times)}(undef, length(s))
    waiting_times!(τ, s, δ, alg; workspace = ws)
    return Float64(scan_work(τ, s; guarded = !(reference isa NaiveSearch)))
end

"""
$(TYPEDSIGNATURES)

Compare `alg` with the reference kernel on the largest threshold of `todo`
whose scan work lies within `[limits].max_reference_work`, before any
partition is written. Under `NaiveSearch` the unguarded work does not decrease
with the threshold (a higher target moves a passage to the right or censors
the index), so that threshold is found by bisection over the sorted
thresholds in at most ``\\lfloor \\log_2 |todo| \\rfloor + 1`` runs of `alg`,
with one more for the comparison; under
another reference kernel the work is not monotone and the thresholds are
tried from the largest down. Returns the check record (with `early = true`),
or `nothing` with a warning when no threshold is within the bound; a
disagreement raises.
"""
function early_reference_check(timer, s, todo, alg, ws, reference, ws_ref,
        settings::Settings)
    sorted = sort(todo)
    max_work = settings.max_reference_work
    within(δ) = (@timeit timer "reference" reference_work(s, δ, alg, ws, reference)) <=
                max_work
    chosen = nothing
    if reference isa NaiveSearch
        lo, hi = 1, length(sorted)
        while lo <= hi
            mid = (lo + hi) >>> 1
            if within(sorted[mid])
                chosen = sorted[mid]
                lo = mid + 1
            else
                hi = mid - 1
            end
        end
    else
        at = findlast(within, sorted)
        at === nothing || (chosen = sorted[at])
    end
    if chosen === nothing
        @warn "early reference check skipped: no pending threshold within [limits] max_reference_work"
        return nothing
    end
    r = @timeit timer "reference" compare_with_reference(s, chosen, alg, ws, reference,
        ws_ref; max_work)
    key = format_threshold(chosen)
    @info "reference check" delta=key kernel=kernel_name(reference) equal=r.equal seconds=round(
        r.seconds; digits = 3) early=true
    r.equal || reference_disagreement(key, alg, reference)
    return check_record(key, reference, r; early = true)
end

"""
$(TYPEDSIGNATURES)

Recompute `settings.reference_checks` thresholds among those just computed with
the reference kernel (always including the largest, see
`reference_thresholds`) and compare exactly (`compare_with_reference`); the
threshold `exclude`, already compared by the early check, is not repeated. A
disagreement is logged, `on_disagreement()` is called, and the error is raised; a check
whose scan work ([`scan_work`](@ref), in element comparisons) exceeds
`[limits].max_reference_work` is skipped with a warning.
"""
function reference_check!(timer, s, thresholds, computed, alg, ws, reference, ws_ref,
        settings::Settings; exclude = nothing, on_disagreement = () -> nothing)
    by_key = Dict(format_threshold(δ) => δ for δ in thresholds)
    keys_ = sort(computed; by = k -> parse_threshold(k, s.digits).d)
    chosen = reference_thresholds([by_key[k] for k in keys_], settings.reference_checks,
        MersenneTwister(settings.seed))
    checks = Dict{String, Any}[]
    for δ in chosen
        key = format_threshold(δ)
        key == exclude && continue
        r = @timeit timer "reference" compare_with_reference(s, δ, alg, ws, reference,
            ws_ref; max_work = settings.max_reference_work)
        push!(checks, check_record(key, reference, r))
        if r.skipped
            @warn "reference check skipped: scan work exceeds [limits] max_reference_work" delta=key work=r.work
            continue
        end
        @info "reference check" delta=key kernel=kernel_name(reference) equal=r.equal seconds=round(
            r.seconds; digits = 3)
        r.equal || (on_disagreement(); reference_disagreement(key, alg, reference))
    end
    return checks
end

"""
$(TYPEDSIGNATURES)

Remove the thresholds `computed` in a session from the index entries `existing` and
rewrite the index files of `dir`, after the session's kernel disagreed with the
reference kernel: a later session computes them again instead of keeping the
partitions this session wrote with a kernel shown wrong. Entries of earlier
sessions at thresholds this session did not compute stay indexed. A failure to
write the index is logged.
"""
function unindex_session!(dir::AbstractString, existing::AbstractDict,
        computed::AbstractVector, digits::Integer)
    foreach(key -> delete!(existing, key), computed)
    try
        write_index_files(dir, existing, digits)
    catch index_error
        @error "index files not written after a reference disagreement" exception=(
            index_error, catch_backtrace())
    end
    return nothing
end

"""
    ComparisonResult

One kernel compared with the reference kernel at one threshold.

$(TYPEDFIELDS)
"""
struct ComparisonResult
    "kernel name"
    kernel::String
    "threshold as a fixed-decimal string"
    delta::String
    "whether the results agree index by index (`false` when skipped)"
    equal::Bool
    "number of differing indices"
    n_differences::Int
    "scan work of the comparison, in element comparisons"
    work::Float64
    "whether the comparison was skipped above `[limits].max_reference_work`"
    skipped::Bool
    "seconds the reference kernel took (0 when skipped)"
    seconds::Float64
    "seconds the compared kernel took at this threshold (the first threshold includes compilation)"
    kernel_seconds::Float64
end

"""
    KernelSummary

Summary of one kernel over the thresholds compared.

$(TYPEDFIELDS)
"""
struct KernelSummary
    "kernel name"
    name::String
    "whether every comparison made agreed"
    equal::Bool
    "thresholds compared"
    n_checked::Int
    "differing indices summed over the comparisons"
    n_differences::Int
    "thresholds skipped above the work bound"
    n_skipped::Int
    "seconds of the reference kernel summed over the comparisons"
    seconds::Float64
    "seconds of the kernel summed over every threshold, compared or skipped"
    kernel_seconds::Float64
end

"""
    ValidationReport

Report of [`validate`](@ref).

$(TYPEDFIELDS)
"""
struct ValidationReport
    "series identifier"
    series::String
    "name of the reference kernel"
    reference_kernel::String
    "every kernel compared on at least one threshold, with no disagreement"
    all_equal::Bool
    "one result per kernel and threshold"
    results::Vector{ComparisonResult}
    "one summary per kernel"
    kernels::Vector{KernelSummary}
end

"""
$(TYPEDSIGNATURES)

Compare kernels with the reference kernel (`[algorithm].reference_kernel`) on
the series of `settings`, within the work bound
`[limits].max_reference_work`. `deltas` are the thresholds compared
(`Threshold`s, real values or decimal strings on the grid of the series); by
default the largest configured threshold and `reference_checks - 1` random
ones (`reference_thresholds`). `kernels` is a vector of `name => alg`
pairs compared in turn; by default the configured kernel alone. The reference
kernel runs once per threshold, every kernel being compared with that result.

Returns a [`ValidationReport`](@ref): the series identifier, the name of the
reference kernel, whether every kernel was compared on at least one threshold
with no disagreement, one [`ComparisonResult`](@ref) per kernel and threshold
and one [`KernelSummary`](@ref) per kernel. Disagreements are reported, not
thrown.
"""
function validate(settings::Settings; deltas = nothing, kernels = nothing)
    p = prepare(settings)
    reference = make_reference_kernel(settings)
    named = if kernels === nothing
        configured = make_kernel(settings)
        Pair{String, AbstractSearch}[kernel_name(configured) => configured]
    else
        Pair{String, AbstractSearch}[String(first(k)) => last(k) for k in kernels]
    end
    results, summaries = compare_kernels(p.series, deltas, named, reference, settings)
    return ValidationReport(p.series_id, kernel_name(reference),
        all(k -> k.equal && k.n_checked > 0, summaries), results, summaries)
end

"""
Comparison loop of [`validate`](@ref) on the series `s`: the thresholds are
placed on the grid of `s` (`deltas`, or the sampled set of `reference_thresholds`
when `nothing`), the reference kernel runs once per threshold within
`[limits].max_reference_work`, and every kernel of `named` is compared with
that result. Returns the per-threshold [`ComparisonResult`](@ref)s and the
per-kernel [`KernelSummary`](@ref)s.
"""
function compare_kernels(s::QuantizedSeries{Tv, Tt}, deltas, named, reference,
        settings::Settings) where {Tv, Tt}
    thresholds = deltas === nothing ?
                 reference_thresholds(threshold_list(settings, s),
        settings.reference_checks, MersenneTwister(settings.seed)) :
                 Threshold[δ isa Threshold ? δ : WaitingTimes.threshold(δ, s)
                           for δ in deltas]
    ws_ref = workspace(reference, s)
    wss = [workspace(alg, s) for (_, alg) in named]
    results = ComparisonResult[]
    n_kernels = length(named)
    all_agree = fill(true, n_kernels)
    n_checked = zeros(Int, n_kernels)
    n_differing = zeros(Int, n_kernels)
    n_skipped = zeros(Int, n_kernels)
    reference_seconds = zeros(Float64, n_kernels)
    kernel_seconds = zeros(Float64, n_kernels)
    τ = Vector{Tt}(undef, length(s))
    τ_reference = similar(τ)
    guarded = !(reference isa NaiveSearch)
    for δ in thresholds
        key = format_threshold(δ)
        first_seconds = @elapsed waiting_times!(τ, s, δ, last(named[1]); workspace = wss[1])
        work = Float64(scan_work(τ, s; guarded = guarded))
        skipped = work > settings.max_reference_work
        seconds = skipped ? 0.0 :
                  @elapsed waiting_times!(τ_reference, s, δ, reference; workspace = ws_ref)
        for (k, (name, alg)) in enumerate(named)
            elapsed = k == 1 ? first_seconds :
                      @elapsed waiting_times!(τ, s, δ, alg; workspace = wss[k])
            n_differences = skipped ? 0 : count(i -> τ_reference[i] != τ[i], eachindex(τ))
            equal = !skipped && n_differences == 0
            push!(results,
                ComparisonResult(name, key, equal, n_differences, work, skipped, seconds,
                    elapsed))
            kernel_seconds[k] += elapsed
            if skipped
                n_skipped[k] += 1
            else
                n_checked[k] += 1
                n_differing[k] += n_differences
                reference_seconds[k] += seconds
                all_agree[k] &= equal
            end
        end
    end
    summaries = [KernelSummary(name, all_agree[k], n_checked[k], n_differing[k],
                     n_skipped[k], reference_seconds[k], kernel_seconds[k])
                 for (k, (name, _)) in enumerate(named)]
    return results, summaries
end

"""
$(TYPEDSIGNATURES)

Load the configuration at `config_path` (output root overridden by
`output_dir` when given) and run [`generate`](@ref); returns its
[`CollectionHandle`](@ref).
"""
function run_pipeline(config_path::AbstractString; output_dir = nothing)
    return generate(load_settings(config_path; output_dir = output_dir))
end

end # module
