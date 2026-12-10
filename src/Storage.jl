"""
Collection storage. The write side covers the per-threshold distribution
partitions (CSV or Arrow with schema metadata), optional dense waiting-time
files, the prepared series, the regenerated `index.toml` and `summary.csv` and
the collection `README.md`. The read side opens a [`Collection`](@ref) with
[`load_collection`](@ref) and gives access to it through
[`distribution`](@ref), [`source_descriptor`](@ref) and [`export_legacy`](@ref).
"""
module Storage

using Arrow: Arrow
using CSV: CSV
using DataFrames: DataFrame, nrow
using Dates: DateTime
using DocStringExtensions: TYPEDFIELDS, TYPEDSIGNATURES
using ..WaitingTimes: WaitingTimes, INT32_NARROWING_LIMIT, QuantizedSeries, Threshold,
                      canonical_kind,
                      WaitingTimeDistribution,
                      counts,
                      cumulative, format_threshold, gap_entries, parse_threshold,
                      probabilities, record_length, segment_lengths, segment_table, support,
                      survival, nsamples, threshold
using ..Provenance: Provenance, backup_existing!, dict_to_record, file_sha256, read_toml,
                    toml_ready, write_toml

export Collection, load_collection, list_collections, distribution, thresholds,
       summary_table, load_series, export_legacy, source_descriptor, censoring_histogram,
       load_distributions, read_index
public partition_path, write_collection_readme

function file_extension(format::Symbol)
    format === :arrow ? "arrow" :
    format === :csv ? "csv" :
    throw(ArgumentError("format must be :csv or :arrow, got :$format"))
end

"""
$(TYPEDSIGNATURES)

Table form of a distribution: columns `tau`, `count`, `pmf`, `cdf`, `ccdf`,
and, when the per-class counts are given (see `class_columns`),
`count_exact` and `count_gap_crossing`.
"""
function distribution_table(d::WaitingTimeDistribution; exact = nothing,
        gap_crossing = nothing)
    table = DataFrame(tau = support(d), count = counts(d),
        pmf = probabilities(d), cdf = cumulative(d), ccdf = survival(d))
    exact === nothing || (table.count_exact = Vector{Int}(exact))
    gap_crossing === nothing || (table.count_gap_crossing = Vector{Int}(gap_crossing))
    return table
end

"""
$(TYPEDSIGNATURES)

Path of the partition of threshold `δ` inside the collection directory.
"""
function partition_path(dir::AbstractString, δ::Threshold, format::Symbol)
    joinpath(dir, "distributions", "delta=" * format_threshold(δ) * "." *
                                   file_extension(format))
end

function write_table(path::AbstractString, table::DataFrame, format::Symbol;
        metadata::AbstractDict = Dict{String, String}())
    mkpath(dirname(path))
    if format === :arrow
        Arrow.write(path, table; metadata = [String(k) => String(v) for (k, v) in metadata])
    else
        CSV.write(path, table)
    end
    return file_sha256(path)
end

# Text columns are plain `String` and unpooled under every supported CSV version,
# so that consumers of the read side see the same column types.
const CSV_READ_TYPES = (; stringtype = String, pool = false)

function read_table(path::AbstractString)
    endswith(path, ".arrow") ? DataFrame(Arrow.Table(path)) :
    CSV.read(path, DataFrame; CSV_READ_TYPES...)
end

"""
$(TYPEDSIGNATURES)

Write the table of `d` to `path` as `:csv` or `:arrow` (with `metadata` in the
Arrow schema); returns the file's SHA-256.
"""
function write_distribution(
        path::AbstractString, d::WaitingTimeDistribution, format::Symbol;
        metadata::AbstractDict = Dict{String, String}(), exact = nothing,
        gap_crossing = nothing)
    return write_table(path, distribution_table(d; exact, gap_crossing), format;
        metadata = metadata)
end

"""
$(TYPEDSIGNATURES)

Path of the censoring histogram of threshold `δ` inside the collection
directory.
"""
function censoring_path(dir::AbstractString, δ::Threshold, format::Symbol)
    joinpath(dir, "censoring", "delta=" * format_threshold(δ) * "." *
                               file_extension(format))
end

"""
$(TYPEDSIGNATURES)

Write the censoring histogram, the censoring times of the indices the
distribution leaves out and their counts (columns `lower`, `count`); returns the
file's SHA-256.
"""
function write_censoring(path::AbstractString, lower::AbstractVector,
        count::AbstractVector, format::Symbol;
        metadata::AbstractDict = Dict{String, String}())
    return write_table(path, DataFrame(lower = lower, count = Vector{Int}(count)), format;
        metadata = metadata)
end

"""
$(TYPEDSIGNATURES)

Read a distribution partition as a table.
"""
read_distribution(path::AbstractString) = read_table(path)

"""
$(TYPEDSIGNATURES)

Write the dense waiting-time vector with its classification and bounds
(`tau`, `class`, `lower`, `upper`, one row per index); returns the file's SHA-256.
"""
function write_waiting_times(
        path::AbstractString, τ::AbstractVector, class::AbstractVector,
        lower::AbstractVector, upper::AbstractVector, format::Symbol;
        metadata::AbstractDict = Dict{String, String}())
    table = DataFrame(tau = τ, class = class, lower = lower, upper = upper)
    return write_table(path, table, format; metadata = metadata)
end

"""
$(TYPEDSIGNATURES)

Dense waiting-time file written by `write_waiting_times`, as a table (`tau`,
`class`, `lower`, `upper`).
"""
read_waiting_times(path::AbstractString) = read_table(path)

"text column read back from a table, `missing` (an empty CSV field) as empty"
text_column(col) = String[ismissing(x) ? "" : String(x) for x in col]

"""
$(TYPEDSIGNATURES)

Write a gap list as a CSV table `start, stop, kind, source` at `path`, the
bounds as `Int64`; a bound outside `Int64` is refused with an `ArgumentError`.
"""
function write_gap_file(path::AbstractString, entries::AbstractVector)
    for e in entries
        check_int64(e.start, "gap bound")
        check_int64(e.stop, "gap bound")
    end
    CSV.write(path,
        DataFrame(
            start = Int64[e.start for e in entries], stop = Int64[e.stop for e in entries],
            kind = String[e.kind for e in entries], source = String[e.source
                                                                    for e in entries]))
    return path
end

"""
$(TYPEDSIGNATURES)

Gap list of a table written by [`write_gap_file`](@ref), as named tuples
`(start, stop, kind, source)`; tables of collections written before the kinds
were recorded (columns `start, stop` only) read back with kind `"unknown"`.
`kind` and `source` are read as text whatever they hold (`"2024"`, `"true"`),
`start` and `stop` as integers. A joined kind is returned in canonical form
(`"hole+session"` as `"session+hole"`): versions before 0.10 stored it as it was
declared.
"""
function read_gap_file(path::AbstractString)
    # free text is not inferred; older tables lack the two columns, so only those
    # the table has are pinned, under the names CSV.jl itself reads from the header
    header = CSV.File(path; limit = 1).names
    pinned = Dict(c => String for c in (:kind, :source) if c in header)
    table = CSV.read(path, DataFrame; types = pinned, CSV_READ_TYPES...)
    n = nrow(table)
    starts = n == 0 ? Int64[] : Vector{Int64}(table.start)
    stops = n == 0 ? Int64[] : Vector{Int64}(table.stop)
    kinds = hasproperty(table, :kind) && n > 0 ?
            canonical_kind.(text_column(table.kind)) : fill("unknown", n)
    sources = hasproperty(table, :source) && n > 0 ? text_column(table.source) : fill("", n)
    return [(start = a, stop = b, kind = k, source = src)
            for (a, b, k, src) in zip(starts, stops, kinds, sources)]
end

"integer types the values of a series file are written in; any other is written as `Int64`"
const STORED_VALUE_TYPES = (Int8, Int16, Int32, Int64)

"refuse `x`, a `quantity` of the series, when it lies outside `Int64`"
function check_int64(x::Integer, quantity::AbstractString)
    typemin(Int64) <= x <= typemax(Int64) || throw(ArgumentError(
        "the series has the $quantity $x, outside Int64; series files hold Int64 times and gap bounds and values of Int8 to Int64",
    ))
    return nothing
end

"""
$(TYPEDSIGNATURES)

Write the prepared series into `dir`: `series.<ext>` with the grid values and
times on the collection's time axis and, when given, the row ordinal of every
observation in the prepared input (`row`) and its time on the original clock
(`time_original`), so the collection can be rebuilt on the other axis;
`gaps.csv` (`start, stop, kind, source`); `segments.csv` (`start, stop,
length, positions, kind_before, kind_after`, one row per stretch of observed
time, see [`segment_table`](@ref)); and, when
given, `gaps_original.csv`, the gaps of the original clock. Times and gap
bounds are written as `Int64`, values in their own type when it is one of
`Int8` to `Int64` and as `Int64` otherwise; a series with a time, a gap bound or
a value outside `Int64` is refused with an `ArgumentError` naming the quantity
and the value. A series file of the other format found in `dir`, which a
session that stopped before the series was stored may have left, is moved to
`series#<k>.<ext>` first, so that the directory holds one series file. Returns
the path of the series file.
"""
function write_series_files(dir::AbstractString, s::QuantizedSeries, format::Symbol;
        rows = nothing, time_original = nothing, gaps_original = nothing)
    # times increase strictly: the ends bound them
    check_int64(first(s.times), "time")
    check_int64(last(s.times), "time")
    for (a, b) in s.gaps
        check_int64(a, "gap bound")
        check_int64(b, "gap bound")
    end
    stored_values = if eltype(s.values) in STORED_VALUE_TYPES
        s.values
    else
        lo, hi = extrema(s.values)
        check_int64(lo, "value")
        check_int64(hi, "value")
        convert(Vector{Int64}, s.values)
    end
    mkpath(dir)
    series_path = joinpath(dir, "series." * file_extension(format))
    # one series file per directory: that of the other format, left by a session that
    # stopped before the series was stored, is set aside
    for extension in ("csv", "arrow")
        extension == file_extension(format) ||
            backup_existing!(joinpath(dir, "series." * extension))
    end
    table = DataFrame(values = stored_values, times = convert(Vector{Int64}, s.times))
    rows === nothing || (table.row = Vector{Int64}(rows))
    time_original === nothing || (table.time_original = Vector{Int64}(time_original))
    write_table(series_path, table, format;
        metadata = Dict("digits" => string(s.digits), "time_unit" => String(s.time_unit)))
    write_gap_file(joinpath(dir, "gaps.csv"), gap_entries(s))
    segments = segment_table(s)
    CSV.write(joinpath(dir, "segments.csv"),
        DataFrame(start = [r.start for r in segments], stop = [r.stop for r in segments],
            length = [r.length for r in segments],
            positions = [r.positions for r in segments],
            kind_before = [r.kind_before for r in segments],
            kind_after = [r.kind_after for r in segments]))
    gaps_original === nothing ||
        write_gap_file(joinpath(dir, "gaps_original.csv"), gaps_original)
    return series_path
end

"whether `err` is an interrupt, or a task failure or a composite exception that holds one"
function interrupted(err)
    err isa InterruptException && return true
    err isa TaskFailedException &&
        return any(e -> interrupted(e.exception), current_exceptions(err.task))
    err isa CompositeException && return any(interrupted, err.exceptions)
    return false
end

"""
The table that the series files `candidates` of `dir` all hold. Throws an
`ArgumentError` naming the files when one of them cannot be read (with the
first line of the cause) or holds no `values` and `times` columns, or when two
of them differ in their columns or in a value of a column. An interrupt and an
`OutOfMemoryError` pass through.
"""
function common_table(dir::AbstractString, candidates::AbstractVector{<:AbstractString})
    refuse(reason) = throw(ArgumentError(
        "$dir holds the series files $(join(candidates, " and ")), $reason: a session " *
        "that stopped before the series was stored left one of them. The stored file " *
        "has the format of the session whose record under sessions/ lists the timing " *
        "\"series files\" ([output].format in its sessions/<id>.config.toml); where " *
        "no record lists it, the stored file is the one written just before " *
        "series.toml. Move the other away, or move the directory away to generate " *
        "the collection again",
    ))
    tables = map(candidates) do file
        table = try
            read_table(joinpath(dir, file))
        catch err
            (interrupted(err) || err isa OutOfMemoryError) && rethrow()
            cause = first(split(sprint(showerror, err), '\n'))
            refuse("of which $file cannot be read ($cause)")
        end
        issubset(("values", "times"), names(table)) ||
            refuse("of which $file holds no values and times")
        table
    end
    table = first(tables)
    for other in tables[2:end]
        (sort(names(other)) == sort(names(table)) &&
         all(name -> isequal(other[!, name], table[!, name]), names(table))) ||
            refuse("which differ")
    end
    return table
end

"""
$(TYPEDSIGNATURES)

Read the series written by [`write_series_files`](@ref) back into a
`QuantizedSeries` with the gap kinds and sources of `gaps.csv`, values of
`value_type`, the given `epoch` and `record` (an empty record unless one is
given), and the declared sampling `step` and observation `span` (`nothing`:
not declared). Times are read as `Int64` and values as `value_type` whatever
the types of the series written: one with narrower or unsigned times or values
reads back with `Int64` times and values of `value_type`, which
[`load_series`](@ref) takes from the stored value type. A directory with two
series files (`series.csv` and `series.arrow`, which a session of a version
before 0.10.3 that stopped before the series was stored could leave beside the
stored one) is read when the two hold the same table, column for column, and
refused with an `ArgumentError` naming them when they differ, or when one of
them cannot be read or holds no `values` and `times`.
"""
function read_series_files(dir::AbstractString, digits::Integer, time_unit::Symbol;
        epoch::Union{Nothing, DateTime} = nothing, record = nothing,
        value_type::Type{<:Integer} = Int64, step::Union{Nothing, Integer} = nothing,
        span::Union{Nothing, Tuple{Integer, Integer}} = nothing)
    candidates = filter(f -> occursin(r"^series\.(csv|arrow)$", f), readdir(dir))
    isempty(candidates) && throw(ArgumentError("no series file in $dir"))
    # two series files: before 0.10.3 a session that stopped before the series was stored
    # left the file of its format beside the stored one
    table = length(candidates) == 1 ? read_table(joinpath(dir, only(candidates))) :
            common_table(dir, candidates)
    gaps = read_gap_file(joinpath(dir, "gaps.csv"))
    kwargs = record === nothing ? (;) : (; record = record)
    return QuantizedSeries(Vector{value_type}(table.values), Vector{Int64}(table.times),
        digits; gaps = Tuple{Int64, Int64}[(e.start, e.stop) for e in gaps],
        gap_kinds = [e.kind for e in gaps], gap_sources = [e.source for e in gaps],
        time_unit = time_unit, epoch = epoch, step = step, span = span, kwargs...)
end

"""
$(TYPEDSIGNATURES)

Write `index.toml` with the partition entries. The file is written beside its
destination and moved into place, so a reader never sees a partial index.
"""
function write_index(dir::AbstractString, entries::AbstractVector)
    return write_toml(joinpath(dir, "index.toml"),
        Dict{String, Any}("partitions" => Any[toml_ready(e) for e in entries]))
end

"""
$(TYPEDSIGNATURES)

Partition entries of `index.toml`, empty when the file is absent.
"""
function read_index(dir::AbstractString)
    path = joinpath(dir, "index.toml")
    isfile(path) || return Dict{String, Any}[]
    return Dict{String, Any}[Dict{String, Any}(e)
                             for e in get(read_toml(path), "partitions", Any[])]
end

const SUMMARY_COLUMNS = ["delta", "mode", "n_candidates", "n_exact", "n_gap_crossing",
    "n_right_censored", "n_waiting", "tau_min", "tau_max", "tau_mean", "tau_median",
    "seconds", "kernel", "session"]

"""
$(TYPEDSIGNATURES)

Write `summary.csv` from the index entries, one row per entry in the order
given (`generate` passes them sorted by threshold), through a temporary file
moved into place; returns the path.
"""
function write_summary(dir::AbstractString, entries::AbstractVector)
    table = DataFrame([Symbol(c) => [get(e, c, missing) for e in entries]
                       for c in SUMMARY_COLUMNS])
    path = joinpath(dir, "summary.csv")
    tmp = path * ".tmp"
    CSV.write(tmp, table)
    mv(tmp, path; force = true)
    return path
end

"""
$(TYPEDSIGNATURES)

Long table of every partition of the collection (`delta` as a fixed-decimal
string, then `tau`, `count`, `pmf`, `cdf`, `ccdf`), optionally restricted to
the given `deltas` strings.
"""
function load_distributions(dir::AbstractString; deltas = nothing)
    entries = read_index(dir)
    frames = DataFrame[]
    for e in entries
        deltas === nothing || e["delta"] in deltas || continue
        table = read_table(joinpath(dir, e["file"]))
        table.delta = fill(String(e["delta"]), nrow(table))
        push!(frames, table[:, [:delta, :tau, :count, :pmf, :cdf, :ccdf]])
    end
    isempty(frames) && return DataFrame(delta = String[], tau = Int64[], count = Int[],
        pmf = Float64[], cdf = Float64[], ccdf = Float64[])
    return reduce(vcat, frames)
end

# --- the read side -------------------------------------------------------------

"""
    Collection

A collection of waiting-time distributions on disk: its identifiers, the
series it was computed from and the partition index, opened with
[`load_collection`](@ref). Access the distributions with
[`distribution`](@ref), the per-threshold statistics with
[`summary_table`](@ref), the prepared series with [`load_series`](@ref), and
write the tables of the original analysis with [`export_legacy`](@ref).

$(TYPEDFIELDS)
"""
struct Collection
    "collection directory"
    dir::String
    "collection identifier"
    id::String
    "series slug (dataset and preprocessing steps)"
    slug::String
    "distribution mode, `:elapsed` or `:exact`"
    mode::Symbol
    "decimal digits of the grid"
    digits::Int
    "time unit of the waiting times"
    time_unit::Symbol
    "time axis of the series: `:elapsed` (the clock of the input) or `:index` (row ordinal)"
    time_axis::Symbol
    "number of observations of the prepared series"
    n_observed::Int
    "number of recorded gaps"
    n_gaps::Int
    "preprocessing steps of the series, in order"
    steps::Vector{String}
    "partition entries of `index.toml`, sorted by threshold"
    index::Vector{Dict{String, Any}}
    "contents of `metadata.toml`"
    metadata::Dict{String, Any}
end

"the transformation steps of a series record, without the ingestion and quantisation entries"
function preprocessing_steps(series::AbstractDict)
    steps = get(get(series, "record", Dict()), "steps", Any[])
    return String[String(st["op"])
                  for st in steps
                  if String(st["op"]) ∉
                     ("read_series", "quantize", "declare_gaps", "index_axis")]
end

"file name of the verbatim copy of the source descriptor in a collection directory"
const SOURCE_FILE = "source.toml"

"file name of the copy of the resolved manifest of the latest session"
const MANIFEST_FILE = "manifest_snapshot.toml"

"provenance schemas the read side understands"
const READABLE_SCHEMAS = ("waitingtimes-provenance/2", "waitingtimes-provenance/3",
    "waitingtimes-provenance/4", "waitingtimes-provenance/5", "waitingtimes-provenance/6",
    "waitingtimes-provenance/7")

"keys of the `[series]` section a collection of schema 3 or later must carry"
const SERIES_KEYS = ("time_axis", "time_unit", "time_unit_original", "record_length",
    "n_observed", "n_segments", "sampling_step", "gap_kinds", "value_type")

"number `n` of a provenance schema `waitingtimes-provenance/<n>`, 0 when it has none"
function schema_version(schema::AbstractString)
    return something(tryparse(Int, last(split(schema, '/'))), 0)
end

"""
Declared sampling step and observation span of the series of a collection, as
the `[series]` table of its metadata `meta` (read from `meta_path`) states
them: `(step, span)`, each `nothing` when not declared. Metadata without a
`[series]` table are refused with an `ArgumentError` naming `meta_path`. A
collection of schema 6 or later must carry `sampling_step_declared` and
`span_declared`, each a `Bool`, `span`, two integers within `Int64` with
`span[1] < span[2]`, and, where the step is declared, a `sampling_step` that is
an integer of at least 1 within `Int64`; a missing key, another type, another
length or a value outside `Int64` is refused with an `ArgumentError` naming
`meta_path`, the key and the value. A collection of an earlier schema declares
neither, whatever keys its `[series]` carries.
"""
function series_declarations(meta::AbstractDict, meta_path::AbstractString)
    get(meta, "series", nothing) isa AbstractDict ||
        throw(ArgumentError("$meta_path has no [series] table"))
    schema_version(String(get(meta, "schema", ""))) >= 6 || return (nothing, nothing)
    series = meta["series"]
    is_int64(x) = x isa Integer && !(x isa Bool) && typemin(Int64) <= x <= typemax(Int64)
    for key in ("sampling_step_declared", "span_declared", "span")
        haskey(series, key) ||
            throw(ArgumentError("$meta_path: [series] lacks $key"))
    end
    for key in ("sampling_step_declared", "span_declared")
        series[key] isa Bool || throw(ArgumentError(
            "$meta_path: [series] $key must be true or false, got $(repr(series[key]))",
        ))
    end
    span = series["span"]
    (span isa AbstractVector && length(span) == 2 && all(is_int64, span) &&
     span[1] < span[2]) ||
        throw(ArgumentError(
            "$meta_path: [series] span must be [start, stop], two integers within Int64 with start < stop; got $(repr(span))",
        ))
    step = nothing
    if series["sampling_step_declared"]
        value = get(series, "sampling_step", nothing)
        (is_int64(value) && value >= 1) || throw(ArgumentError(
            "$meta_path: [series] sampling_step must be an integer of at least 1 within " *
            "Int64 where sampling_step_declared is true, got $(repr(value))",
        ))
        step = Int64(value)
    end
    declared_span = series["span_declared"] ? (Int64(span[1]), Int64(span[2])) : nothing
    return (step, declared_span)
end

"""
$(TYPEDSIGNATURES)

Open the collection at `dir` (a directory holding `metadata.toml`). The
metadata are validated: the provenance schema must be one this version reads
(`waitingtimes-provenance/2` to `/7`), a collection of schema 3 or
later must state its time axis (`elapsed` or `index`), time units and record
structure, and one of schema 6 or later its declarations: `sampling_step_declared` and
`span_declared`, each a `Bool`, and `span`, two integers with
`span[1] < span[2]`. Collections of schema 2 are read with time axis
`:elapsed`. Returns a [`Collection`](@ref). Throws an `ArgumentError` when
`metadata.toml` is absent or has no `[series]` table, the schema is not one of
these, a required `[series]` key is missing or of another type or length, a
declared span or step lies outside `Int64`, or the time axis is neither
`elapsed` nor `index`.
"""
function load_collection(dir::AbstractString)
    meta_path = joinpath(dir, "metadata.toml")
    isfile(meta_path) || throw(ArgumentError("no metadata.toml in $dir; not a collection"))
    meta = read_toml(meta_path)
    schema = String(get(meta, "schema", ""))
    schema in READABLE_SCHEMAS || throw(ArgumentError(
        "$meta_path has provenance schema $(repr(schema)); this version reads $(join(READABLE_SCHEMAS, ", "))",
    ))
    get(meta, "series", nothing) isa AbstractDict ||
        throw(ArgumentError("$meta_path has no [series] table"))
    series = meta["series"]
    if schema != "waitingtimes-provenance/2"
        missing_keys = filter(k -> !haskey(series, k), SERIES_KEYS)
        isempty(missing_keys) || throw(ArgumentError(
            "$meta_path: [series] lacks $(join(missing_keys, ", "))",
        ))
    end
    series_declarations(meta, meta_path)
    time_axis = Symbol(get(series, "time_axis", "elapsed"))
    time_axis in (:elapsed, :index) || throw(ArgumentError(
        "$meta_path: [series] time_axis = $(repr(String(time_axis))) is not \"elapsed\" or \"index\"",
    ))
    digits = Int(series["digits"])
    entries = read_index(dir)
    sort!(entries; by = e -> parse_threshold(e["delta"], digits).d)
    steps = preprocessing_steps(series)
    # schema 2 wrote n_observations only
    n_observed = Int(haskey(series, "n_observed") ? series["n_observed"] :
                     series["n_observations"])
    return Collection(String(abspath(dir)), String(meta["artefact"]["id"]),
        String(series["slug"]), Symbol(meta["identity"]["mode"]), digits,
        Symbol(series["time_unit"]), time_axis, n_observed,
        Int(series["n_gaps"]), steps, entries, meta)
end

"""
$(TYPEDSIGNATURES)

Thresholds of the collection, sorted.
"""
thresholds(c::Collection) = [parse_threshold(e["delta"], c.digits) for e in c.index]

"""
$(TYPEDSIGNATURES)

Index entry of the partition at `δ` in `c`; throws `ArgumentError` when `δ` is
on another grid or has no partition.
"""
function find_partition(c::Collection, δ::Threshold)
    δ.digits == c.digits ||
        throw(ArgumentError("threshold has $(δ.digits) digits, the collection has $(c.digits)"))
    key = format_threshold(δ)
    i = findfirst(e -> e["delta"] == key, c.index)
    i === nothing && throw(ArgumentError("no partition for delta = $key in $(c.id)"))
    return c.index[i]
end

"""
$(TYPEDSIGNATURES)

The [`WaitingTimeDistribution`](@ref) of the collection at threshold `δ` (a
`Threshold`, a real value or a fixed-decimal string), read from its partition
with the accounting recorded in the index.
"""
function distribution(c::Collection, δ::Threshold)
    entry = find_partition(c, δ)
    table = read_table(joinpath(c.dir, entry["file"]))
    support = Vector{Int64}(table.tau)
    counts = Vector{Int}(table.count)
    return WaitingTimeDistribution{Int64}(δ, c.time_unit,
        Symbol(entry["mode"]), support, counts, Vector{Float64}(table.pmf),
        Vector{Float64}(table.cdf), Int(entry["n_candidates"]), Int(entry["n_exact"]),
        Int(entry["n_gap_crossing"]), Int(entry["n_right_censored"]))
end
function distribution(c::Collection, δ::AbstractString)
    distribution(c, parse_threshold(δ, c.digits))
end
distribution(c::Collection, δ::Real) = distribution(c, threshold(δ, c.digits))

as_threshold(c::Collection, δ::Threshold) = δ
as_threshold(c::Collection, δ::AbstractString) = parse_threshold(δ, c.digits)
as_threshold(c::Collection, δ::Real) = threshold(δ, c.digits)

"""
$(TYPEDSIGNATURES)

Per-class counts of the partition at `δ` (a `Threshold`, a real value or a
fixed-decimal string): `(support, exact, gap_crossing)`, the exact and
gap-crossing waits at each support value (their sum is the `count` of the
distribution in `:elapsed` mode). `nothing` for a collection written before
the counts were recorded (provenance schema 2).
"""
function WaitingTimes.class_counts(c::Collection, δ)
    entry = find_partition(c, as_threshold(c, δ))
    table = read_table(joinpath(c.dir, entry["file"]))
    hasproperty(table, :count_exact) || return nothing
    return (support = Vector{Int64}(table.tau), exact = Vector{Int}(table.count_exact),
        gap_crossing = Vector{Int}(table.count_gap_crossing))
end

"""
$(TYPEDSIGNATURES)

Censoring histogram at `δ`: `(lower, count)`, the distinct censoring times in
increasing order and their counts. From provenance schema 5 it holds every
candidate index the distribution leaves out, so that the two form a
right-censored sample: in `:elapsed` mode the indices without an observed
passage, at the elapsed time to the end of the record; in `:exact` mode the
gap-crossing and right-censored indices, at the end of the stretch observed
before their first gap. From schema 6 the stretch is the stretch of observed
time of [`classify`](@ref WaitingTimes.classify), on the declared sampling
lattice and within the declared observation span, and the end of the record
in `:elapsed` mode its last observable instant. From schema 7 the last
observation is among the candidate indices when an observable instant follows it
([`candidate_indices`](@ref WaitingTimes.candidate_indices)), and detected gaps
are those of the silences judged one by one
([`detect_gaps`](@ref WaitingTimes.detect_gaps)). A collection of schema 3 or 4 holds the right-censored
indices alone, at the lower bound of [`classify`](@ref WaitingTimes.classify),
in both modes. `nothing` for a collection written before the
histograms were recorded (provenance schema 2).
"""
function censoring_histogram(c::Collection, δ)
    entry = find_partition(c, as_threshold(c, δ))
    file = get(entry, "censoring_file", "")
    isempty(file) && return nothing
    table = read_table(joinpath(c.dir, file))
    return (lower = Vector{Int64}(table.lower), count = Vector{Int}(table.count))
end

"""
$(TYPEDSIGNATURES)

`DataFrame` with one row per threshold, the counts and statistics of
`summary.csv`, or of the index entries when that file is absent.
"""
function summary_table(c::Collection)
    path = joinpath(c.dir, "summary.csv")
    isfile(path) &&
        return CSV.read(path, DataFrame; types = Dict(:delta => String), CSV_READ_TYPES...)
    return DataFrame([Symbol(col) => [get(e, col, missing) for e in c.index]
                      for col in SUMMARY_COLUMNS])
end

"""
$(TYPEDSIGNATURES)

Normalised identity of the source of the collection's input as a
[`SourceSummary`](@ref WaitingTimes.Provenance.SourceSummary) named tuple (see
[`source_summary`](@ref WaitingTimes.Provenance.source_summary)); its
`git_tree_sha1` identifies the producer's code when `git_dirty` is false.
`nothing` without a source descriptor. For a collection written before the
summary was recorded it is computed from the stored descriptor.
"""
function Provenance.source_summary(c::Collection)
    source = get(c.metadata, "source", nothing)
    source === nothing && return nothing
    if haskey(source, "producer")
        return Provenance.SourceSummary(Tuple(source[String(k)]
        for k in Provenance.SOURCE_SUMMARY_KEYS))
    end
    return Provenance.source_summary(source["descriptor"])
end

"""
$(TYPEDSIGNATURES)

The source descriptor of the collection's input, as configured by
`[input].source_descriptor`, or `nothing` when the collection was generated
without one. It is the producer's identity of the data; the `descriptor.toml`
of a DeepSpaceTelemetry.jl run holds the run identifier, producer version and
code identity, configuration hash, seed and product checksums. The file itself
is copied verbatim to `source.toml` in the collection directory, and its
SHA-256 is recorded in the `[source]` table of `metadata.toml`. Keys are the
producer's; an absent key means unknown.

```julia
c = load_collection(dir)
source = source_descriptor(c)
# DeepSpaceTelemetry.jl run: git_tree_sha1 with git_dirty = false identifies the producer's code
source === nothing || println(source["run_id"], " ", get(source, "git_tree_sha1", "unknown"))
```
"""
function source_descriptor(c::Collection)
    source = get(c.metadata, "source", nothing)
    source === nothing && return nothing
    return Dict{String, Any}(source["descriptor"])
end

"integer value types a series may be stored with"
const VALUE_TYPES = Dict("Int8" => Int8, "Int16" => Int16, "Int32" => Int32,
    "Int64" => Int64)

"""
$(TYPEDSIGNATURES)

The prepared series of the collection as a `QuantizedSeries`: values of the
stored integer type (`Int64` when a threshold of the collection exceeds the
`Int32` headroom), times, gaps with their kinds and sources, digits, time
unit, epoch and preparation record, as written by the session that stored the
series, the first of the collection to complete its series files. The series
equals (`==`) the one that session computed from, and its record equals the
record of that series. A later session extends the collection only with a
series that agrees with the stored one in values, times, gap intervals, gap
kinds and declarations. Where the integer types of the two differ they are
still equal; where their gap sources differ they are not. Gap sources are
labels that the identifiers leave out: the base name of the input for detected
gaps, and the name of the gap file for declared ones unless the file sets
`source`. A session that reads a copy of the gap file under another name
extends the collection, and so does one that reads a copy of the input whose
name leaves the dataset slug as it was (the slug of the descriptor under
`[input].dataset`, otherwise that of the file name without its extension and
the value column). A collection of schema 6 or later restores the declared
sampling step and observation span of its `[series]` metadata; one of an
earlier schema declares neither, whatever keys its `[series]` carries. A
joined gap kind that a version before 0.10 stored in another form reads back
in the canonical one (`"hole+session"` as `"session+hole"`). A schema-2
collection has no stored epoch and its gaps read back with kind `"unknown"`.
A collection directory with two series files that differ, or of which one
cannot be read (a state a version before 0.10.3 could leave), is refused with
an `ArgumentError` naming them.
"""
function load_series(c::Collection)
    series = c.metadata["series"]
    epoch = get(series, "epoch", nothing)
    step, span = series_declarations(c.metadata, joinpath(c.dir, "metadata.toml"))
    value_type = get(VALUE_TYPES, String(get(series, "value_type", "Int64")), Int64)
    # a later session with a threshold beyond the Int32 headroom ran on Int64 values
    any(δ -> δ.d >= INT32_NARROWING_LIMIT, thresholds(c)) && (value_type = Int64)
    return read_series_files(c.dir, c.digits, c.time_unit;
        epoch = epoch === nothing ? nothing : DateTime(epoch),
        record = dict_to_record(series["record"]), value_type = value_type, step = step,
        span = span)
end

"""
$(TYPEDSIGNATURES)

Length of the record of a collection's series in sampling steps (see
[`record_length`](@ref WaitingTimes.record_length)), from its metadata, or
from the series for a schema-2 collection.
"""
function WaitingTimes.record_length(c::Collection)
    haskey(c.metadata["series"], "record_length") &&
        return Int(c.metadata["series"]["record_length"])
    return record_length(load_series(c))
end

"""
$(TYPEDSIGNATURES)

Numbers of observations in the segments of a collection's series (see
[`segment_lengths`](@ref WaitingTimes.segment_lengths)), read from
`segments.csv`, or computed from the series for a schema-2 collection. On a
regularly sampled record whose every missing sample is a gap they give the
admissible-start weight of the `:exact` convention without the series,
``\\sum_s (L_s - k/Δ)_+`` for a wait of ``k`` time units, ``Δ`` the sampling
period. From schema 6 the segments are the stretches of observed time, and the
`positions` column of `segments.csv` holds their numbers of lattice instants:
those of the declared step, and time units when none is declared.
"""
function WaitingTimes.segment_lengths(c::Collection)
    path = joinpath(c.dir, "segments.csv")
    isfile(path) || return segment_lengths(load_series(c))
    table = read_table(path)
    return nrow(table) == 0 ? Int[] : Vector{Int}(table.length)
end

"""
$(TYPEDSIGNATURES)

Every collection directly under `root` as a `DataFrame` with the columns `id`,
`series`, `mode`, `n_thresholds`, `delta_min`, `delta_max`, `n_observed`,
`n_gaps`, `sessions`, `created` and `dir`; empty when `root` does not exist.
"""
function list_collections(root::AbstractString)
    rows = DataFrame(
        id = String[], series = String[], mode = String[], n_thresholds = Int[],
        delta_min = String[], delta_max = String[], n_observed = Int[], n_gaps = Int[],
        sessions = Int[], created = String[], dir = String[])
    isdir(root) || return rows
    for name in sort(readdir(root))
        dir = joinpath(root, name)
        isfile(joinpath(dir, "metadata.toml")) || continue
        c = load_collection(dir)
        push!(rows,
            (c.id, c.slug, String(c.mode), length(c.index),
                isempty(c.index) ? "" : c.index[1]["delta"],
                isempty(c.index) ? "" : c.index[end]["delta"], c.n_observed, c.n_gaps,
                length(get(c.metadata, "sessions", Any[])),
                string(get(c.metadata["artefact"], "created", "")), c.dir))
    end
    return rows
end

"""
$(TYPEDSIGNATURES)

Write the distributions of the collection in the format of the original
analysis: one space-delimited file `WTS_<slug>_deltais<δ>.dat` per threshold
under `out_dir`, `δ` printed as that code printed its floating-point value
(`0.005`, `1.0`, not the fixed decimals of the partition names), with the
header `time pdf cdf` and CRLF line ends, where
`time` is the waiting time, `pdf` its probability mass and `cdf` the
cumulative distribution. Thresholds without an observed wait are skipped.
`slug` defaults to the series slug. Returns the paths written.
"""
function export_legacy(c::Collection, out_dir::AbstractString; slug::AbstractString = c.slug)
    mkpath(out_dir)
    paths = String[]
    for δ in thresholds(c)
        d = distribution(c, δ)
        nsamples(d) == 0 && continue
        path = joinpath(out_dir, "WTS_" * slug * "_deltais" * string(float(δ)) * ".dat")
        K = nsamples(d)
        cumulative_counts = cumsum(counts(d))
        open(path, "w") do io
            print(io, "time pdf cdf\r\n")
            for (k, n, m) in zip(support(d), counts(d), cumulative_counts)
                print(io, k, ' ', n / K, ' ', m / K, "\r\n")
            end
        end
        push!(paths, path)
    end
    return paths
end

function Base.show(io::IO, ::MIME"text/plain", c::Collection)
    println(io, "Collection ", c.id)
    println(io, "  directory   ", c.dir)
    println(io, "  series      ", c.slug, " (", c.n_observed, " observations, ",
        c.n_gaps, " gaps, digits = ", c.digits, ", unit = :", c.time_unit, ")")
    c.time_axis === :index &&
        println(io, "  time axis   index (row ordinal of the input; its clock in ",
            get(c.metadata["series"], "time_unit_original", "?"), "s kept in the series file)")
    isempty(c.steps) || println(io, "  steps       ", join(c.steps, " → "))
    println(io, "  mode        :", c.mode)
    source = source_descriptor(c)
    source === nothing || println(io, "  source      ", source_label(source))
    if isempty(c.index)
        println(io, "  thresholds  none")
    else
        println(
            io, "  thresholds  ", length(c.index), " from ", c.index[1]["delta"], " to ",
            c.index[end]["delta"])
    end
    print(io, "  sessions    ", length(get(c.metadata, "sessions", Any[])))
end
"producer, version and run or session of a source descriptor, as far as it states them"
function source_label(descriptor::AbstractDict)
    summary = Provenance.source_summary(descriptor)
    label = isempty(summary.producer) ?
            (isempty(summary.schema) ? "descriptor without schema" : summary.schema) :
            strip(summary.producer * " " * summary.producer_version)
    run = string(get(descriptor, "run_id", ""))
    session = get(descriptor, "session", nothing)
    isempty(run) && session isa AbstractDict && (run = string(get(session, "id", "")))
    identity = summary.identity ? "" : ", no code identity"
    return (isempty(run) ? label : label * ", run " * run) * identity
end

function Base.show(io::IO, c::Collection)
    print(io, "Collection(", c.id, ", ", length(c.index),
        " thresholds)")
end

"""
$(TYPEDSIGNATURES)

Write `README.md` into the collection directory: what the collection is, its
files in one paragraph, and how to load it; regenerated after every session.
The file formats named are those of the files present (sessions configured
with different `[output].format` write partitions of both formats), `format`
where there is none yet.
"""
function write_collection_readme(dir::AbstractString, meta::AbstractDict,
        entries::AbstractVector, format::Symbol)
    series = meta["series"]
    steps = preprocessing_steps(series)
    ext = file_extension(format)
    partition_exts = sort!(unique(String[lstrip(last(splitext(String(e["file"]))), '.')
                                         for e in entries]))
    isempty(partition_exts) && push!(partition_exts, ext)
    stored = filter(x -> isfile(joinpath(dir, "series." * x)), ["arrow", "csv"])
    series_ext = isempty(stored) ? ext : first(stored)
    deltas = [e["delta"] for e in entries]
    unit = String(series["time_unit"])
    axis = String(get(series, "time_axis", "elapsed"))
    open(joinpath(dir, "README.md"), "w") do io
        println(io, "# ", meta["artefact"]["id"], "\n")
        println(io, "Waiting-time distributions of the series `", series["slug"],
            "` (dataset `", meta["dataset"]["slug"], "`), one per threshold δ, in `",
            meta["identity"]["mode"], "` mode, written by WaitingTimes.jl (provenance schema `",
            meta["schema"], "`).\n")
        println(io, "- Series: ", series["n_observed"], " observations, ",
            series["n_gaps"], " recorded gaps, values on a grid of ", series["digits"],
            " decimals, time in ", unit, "s",
            axis == "index" ?
            " (index axis: the row ordinal of the input; its clock in " *
            String(get(series, "time_unit_original", "")) * "s is `time_original`)." : ".")
        kinds = get(series, "gap_kinds", Dict{String, Any}())
        isempty(kinds) || println(io, "- Gaps by kind: ",
            join(["$(k) $(kinds[k])" for k in sort!(collect(keys(kinds)))], ", "), ".")
        step_declared = get(series, "sampling_step_declared", false) === true
        span_declared = get(series, "span_declared", false) === true
        haskey(series, "n_segments") && println(io, "- Record: ", series["record_length"],
            " grid positions (sampling step ", series["sampling_step"],
            step_declared ? ", declared" : "", "), ", series["n_segments"],
            " segments (stretches of observed time between gaps)",
            span_declared ?
            "; declared observation span [" * string(series["span"][1]) * ", " *
            string(series["span"][2]) * ")." : ".")
        isempty(steps) || println(io, "- Preprocessing: ", join(steps, " → "), ".")
        isempty(deltas) ||
            println(io, "- Thresholds: ", length(deltas), " from ", first(deltas), " to ",
                last(deltas), ".")
        haskey(meta, "source") &&
            println(io, "- Source: ", source_label(meta["source"]["descriptor"]),
                "; the descriptor is copied verbatim to `", SOURCE_FILE, "`.")
        println(io, "- Sessions: ", length(get(meta, "sessions", Any[])), ".\n")
        println(io, "## Files\n")
        println(io, "One partition per threshold under `distributions/delta=<δ>.",
            join(partition_exts, "` or `."), "`",
            length(partition_exts) > 1 ?
            " (sessions wrote different formats; `index.toml` names the file of each threshold)" :
            "",
            " (`tau` in ", unit, "s, `count`, `pmf`, `cdf`, `ccdf`, `count_exact`, ",
            "`count_gap_crossing`) with its censoring histogram (`lower`, `count`) under ",
            "`censoring/`; the prepared series (`series.", series_ext, "`, `series.toml`) with its ",
            "gaps and segments (`gaps.csv`; `segments.csv`, whose `positions` column counts ",
            "the instants of each segment on the declared sampling step, and its time units ",
            "when none is declared); `index.toml` and `summary.csv` ",
            "with the per-threshold statistics; the provenance in `metadata.toml`, ",
            "`config.toml`, `", MANIFEST_FILE, "`, `hardware.txt` and `sessions/`",
            haskey(meta, "source") ?
            "; the source descriptor verbatim in `" * SOURCE_FILE * "`" : "",
            ". The Pipeline page of the WaitingTimes.jl documentation describes every file and column.\n")
        println(io, "## Loading\n")
        println(io, "```julia")
        println(io, "using WaitingTimes")
        println(io, "c = load_collection(\"<this directory>\")")
        println(io, "d = distribution(c, \"", isempty(deltas) ? "0" : first(deltas),
            "\")            # a WaitingTimeDistribution")
        println(io, "WaitingTimes.support(d), WaitingTimes.probabilities(d), WaitingTimes.survival(d)")
        println(io, "summary_table(c)                    # the per-threshold statistics")
        println(
            io, "WaitingTimes.class_counts(c, \"", isempty(deltas) ? "0" : first(deltas),
            "\")    # exact and gap-crossing waits per support value")
        println(io, "export_legacy(c, \"out\")            # WTS_<slug>_deltais<δ>.dat files: time pdf cdf")
        println(io, "```\n")
        println(io,
            "Outside Julia, the partitions are plain tables with a header row; `delta` in a file name has exactly ",
            series["digits"], " decimals.")
    end
    return joinpath(dir, "README.md")
end

end # module
