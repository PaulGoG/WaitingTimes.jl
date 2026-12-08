"""
Raw-data preparation: ingestion of CSV, DAT, Arrow and tick files into a
[`RawSeries`](@ref), diagnostics, and recorded transformations that end in a
`QuantizedSeries`. Every transformation is pure and appends a step to the
series' preparation record.
"""
module Preprocessing

using Arrow: Arrow
using CSV: CSV
using DataFrames: DataFrame
using Dates: DateTime, DateFormat, Dates, unix2datetime
using DocStringExtensions: TYPEDFIELDS, TYPEDSIGNATURES
using Statistics: mean, median, quantile, std
using ..WaitingTimes: MAX_DIGITS, GRID_TOLERANCE, AbstractSearch, GapEntry,
                      PreparationRecord,
                      QuantizedSeries, SegmentTreeSearch, TIME_UNITS, Threshold,
                      check_digits, declared_entries, detect_gaps, is_whole, merge_gaps,
                      stretches,
                      empirical_distribution, ks_distance, narrow_integer, on_grid,
                      quantize, threshold, waiting_times, with_step
using ..Provenance: file_sha256, read_toml
using ..Config: PREPROCESSING_OPS

export RawSeries, read_series, select_range, exclude_intervals, round_values,
       trailing_mean_fluctuations, log_returns, log_levels, differences,
       detrend_moving_average,
       clip_quantile, clip_sigma, clip_extremes, collapse_ties, sampling_summary,
       value_summary,
       resolution_digits, increment_scale, digits_sensitivity, suggest_digits,
       quantized_series, read_gap_intervals, read_gap_span, index_series

"""
    RawSeries

Real-valued series before quantisation: values (with `missing`), optional
integer times, time unit and epoch, and the preparation record.

$(TYPEDFIELDS)
"""
struct RawSeries
    "observed values, `missing` where absent"
    values::Vector{Union{Missing, Float64}}
    "integer times in `time_unit`, or `nothing` for the sample index"
    times::Union{Nothing, Vector{Int64}}
    "time unit"
    time_unit::Symbol
    "origin of absolute times, when known"
    epoch::Union{Nothing, DateTime}
    "preparation record"
    record::PreparationRecord
    function RawSeries(values, times, time_unit, epoch, record)
        isempty(values) && throw(ArgumentError("a series needs at least one row"))
        times === nothing || length(times) == length(values) ||
            throw(DimensionMismatch("times ($(length(times))) and values ($(length(values))) differ"))
        time_unit in TIME_UNITS ||
            throw(ArgumentError("time_unit must be one of $(TIME_UNITS), got :$time_unit"))
        return new(values, times, time_unit, epoch, record)
    end
end

Base.length(rs::RawSeries) = length(rs.values)

"nanoseconds per unit"
const UNIT_NANOSECONDS = Dict(:nanosecond => 1, :microsecond => 10^3, :millisecond => 10^6,
    :second => 10^9, :minute => 60 * 10^9, :hour => 3600 * 10^9, :day => 86400 * 10^9)

# --- ingestion ---------------------------------------------------------------

"""
$(TYPEDSIGNATURES)

Read a series from `path` into a [`RawSeries`](@ref). `format` is `:csv`,
`:dat`, `:arrow`, `:tick` or `:auto`, the last inferred from the file extension
(`.csv`, `.dat`, `.arrow`, `.feather`). DAT files are space-delimited unless
`delimiter` is given, with runs of delimiters collapsed. Tick files are the
processed day files of MarketTickStreamer: integer nanosecond stamps in
`time_ns` unless `time_column` is given, values in `price` when
`value_column = ""`, and `time_unit = :sample` taken as `:nanosecond`. Columns
are selected by 1-based index or name. Time stamps are parsed with
`time_format` when it is given; otherwise they are integers in `epoch_unit` or
ISO 8601 date-times with up to nine fractional digits. `epoch_unit` defaults
to `:second`, and to `:nanosecond` for tick files, where no other value is
accepted. Time stamps are converted to `time_unit` since the UNIX epoch, must
be exact multiples of the unit, and must not decrease. Absent or unparsable
values become `missing` under `missing_policy = :drop` and raise under
`:error`. Equal time stamps are resolved by `tie_policy` (`:error`, `:first`,
`:last`, `:mean`).
"""
function read_series(path::AbstractString; format::Symbol = :auto,
        value_column::Union{Integer, AbstractString},
        time_column::Union{Nothing, Integer, AbstractString} = nothing,
        time_unit::Symbol = :sample, time_format::AbstractString = "",
        epoch_unit::Union{Nothing, Symbol} = nothing, delimiter::AbstractString = "",
        header::Bool = true, missing_policy::Symbol = :drop, tie_policy::Symbol = :error)
    isfile(path) || throw(ArgumentError("input file not found: $path"))
    format === :auto && (format = infer_format(path))
    if format === :tick
        time_column === nothing && (time_column = "time_ns")
        value_column == "" && (value_column = "price")
        time_unit === :sample && (time_unit = :nanosecond)
        epoch_unit === nothing && (epoch_unit = :nanosecond)
        epoch_unit === :nanosecond || throw(ArgumentError(
            "epoch_unit must be :nanosecond for tick files, got :$epoch_unit",
        ))
    else
        epoch_unit === nothing && (epoch_unit = :second)
    end
    table = read_table(path, format; delimiter, header, time_column)
    values = parse_values(column(table, value_column, "value_column"), missing_policy)
    record = PreparationRecord(path; sha256 = file_sha256(path))
    times = nothing
    epoch = nothing
    if time_column !== nothing
        time_unit === :sample &&
            throw(ArgumentError("a time column requires a time unit other than :sample"))
        times, epoch = parse_times(column(table, time_column, "time_column"), time_unit,
            epoch_unit, time_format)
    end
    record = with_step(record, :read_series,
        Dict{String, Any}("format" => String(format), "value_column" => value_column,
            "time_column" => time_column, "time_unit" => String(time_unit),
            "epoch_unit" => String(epoch_unit), "missing_policy" => String(missing_policy),
            "tie_policy" => String(tie_policy)),
        Dict{String, Any}("n_rows" => length(values),
            "n_missing" => count(ismissing, values), "bytes" => filesize(path)))
    rs = RawSeries(values, times, time_unit, epoch, record)
    times === nothing && return rs
    return collapse_ties(rs, tie_policy)
end

function infer_format(path::AbstractString)
    ext = lowercase(splitext(path)[2])
    ext == ".csv" && return :csv
    ext == ".dat" && return :dat
    ext in (".arrow", ".feather") && return :arrow
    throw(ArgumentError("cannot infer the format of $path; pass format explicitly"))
end

# Unparsable cells become `missing` and are handled by `parse_values`; CSV 1
# replaced `silencewarnings` by `on_error`.
const QUIET_PARSE = pkgversion(CSV) < v"1" ? (; silencewarnings = true) :
                    (; on_error = :collect)

# The time column is read as text (integers for tick files) and converted by
# `time_to_ns`, so that time stamps do not depend on the date-time inference of
# the installed CSV version (`DateTime` in 0.10, nanosecond time stamps in 1.x).
function read_table(path, format; delimiter, header, time_column = nothing)
    format === :arrow && return DataFrame(Arrow.Table(path))
    types = time_column === nothing ? nothing :
            Dict(time_column => format === :tick ? Int64 : String)
    common = (; header, stringtype = String, types, validate = false, QUIET_PARSE...)
    if format === :dat
        return CSV.read(
            path, DataFrame; delim = isempty(delimiter) ? ' ' : only(delimiter),
            ignorerepeated = true, common...)
    else
        kwargs = isempty(delimiter) ? (;) : (; delim = only(delimiter))
        return CSV.read(path, DataFrame; ignoreemptyrows = false, common..., kwargs...)
    end
end

function column(table::DataFrame, selector, what)
    if selector isa Integer
        1 <= selector <= length(names(table)) || throw(ArgumentError(
            "$what = $selector is outside 1:$(length(names(table)))",
        ))
        return table[!, selector]
    end
    selector in names(table) ||
        throw(ArgumentError("$what = $(repr(selector)) is not a column; columns are $(names(table))"))
    return table[!, selector]
end

function parse_values(col, missing_policy::Symbol)
    n = length(col)
    values = Vector{Union{Missing, Float64}}(undef, n)
    for (i, v) in enumerate(col)
        parsed = to_float(v)
        if parsed === missing
            missing_policy === :error &&
                throw(ArgumentError("missing or unparsable value at row $i: $(repr(v))"))
        end
        values[i] = parsed
    end
    return values
end

to_float(::Missing) = missing
to_float(v::Real) = isfinite(v) ? Float64(v) : missing
function to_float(v::AbstractString)
    s = strip(v)
    isempty(s) && return missing
    parsed = tryparse(Float64, s)
    return parsed === nothing || !isfinite(parsed) ? missing : parsed
end
to_float(v) = missing

function parse_times(col, time_unit::Symbol, epoch_unit::Symbol, time_format::AbstractString)
    n = length(col)
    times = Vector{Int64}(undef, n)
    unit_ns = UNIT_NANOSECONDS[time_unit]
    fmt = isempty(time_format) ? nothing : DateFormat(time_format)
    for (i, v) in enumerate(col)
        ns = time_to_ns(v, epoch_unit, fmt, i)
        rem(ns, unit_ns) == 0 || throw(ArgumentError(
            "time stamp at row $i ($(repr(v))) is not a whole number of $(time_unit)s",
        ))
        times[i] = div(ns, unit_ns)
    end
    return times, unix2datetime(0)
end

function time_to_ns(v::Real, epoch_unit, _, i)
    v isa Integer || isinteger(v) ||
        throw(ArgumentError("numeric time stamp at row $i is not an integer: $v"))
    # from 2^p on (p the precision) a float also stands for the odd integer above it
    v isa AbstractFloat && abs(v) >= maxintfloat(typeof(v)) &&
        throw(ArgumentError(
            "floating-point time stamp $v at row $i is not below 2^$(precision(v)), " *
            "where neighbouring integers are not distinguished; write the stamps as integers",
        ))
    unit = UNIT_NANOSECONDS[epoch_unit]
    bound = typemax(Int64) ÷ unit
    -bound <= v <= bound || throw(ArgumentError(
        "time stamp $v at row $i exceeds the Int64 nanosecond range with epoch_unit = :$epoch_unit; check [input] epoch_unit",
    ))
    return Int64(v) * unit
end
function time_to_ns(v::DateTime, _, _, i)
    ms = Dates.value(v - unix2datetime(0))
    bound = typemax(Int64) ÷ 10^6
    -bound <= ms <= bound || throw(ArgumentError(
        "time stamp $v at row $i lies outside the Int64 nanosecond range (1677-09-21 to 2262-04-11)",
    ))
    return ms * 10^6
end

"ISO 8601 date-time with a fraction finer than the millisecond held by `DateTime`"
const ISO_SUBMILLISECOND = r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})\.(\d{4,9})$"

# With `time_format` the stamps are text in that format; otherwise integers
# (or integral numbers) in `epoch_unit`, else ISO 8601 up to nanoseconds.
function time_to_ns(v::AbstractString, epoch_unit, fmt, i)
    s = strip(v)
    if fmt === nothing
        numeric = tryparse(Int64, s)
        numeric === nothing && (numeric = tryparse(Float64, s))
        numeric === nothing || return time_to_ns(numeric, epoch_unit, fmt, i)
        m = match(ISO_SUBMILLISECOND, s)
        if m !== nothing
            whole = tryparse(DateTime, m[1])
            if whole !== nothing
                ns = time_to_ns(whole, epoch_unit, fmt, i)
                fraction = parse(Int64, rpad(m[2], 9, '0'))
                ns <= typemax(Int64) - fraction || throw(ArgumentError(
                    "time stamp $(repr(v)) at row $i lies outside the Int64 nanosecond range (1677-09-21 to 2262-04-11)",
                ))
                return ns + fraction
            end
        end
    end
    dt = fmt === nothing ? tryparse(DateTime, s) : tryparse(DateTime, s, fmt)
    dt === nothing && throw(ArgumentError("cannot parse time stamp at row $i: $(repr(v))"))
    return time_to_ns(dt, epoch_unit, fmt, i)
end
function time_to_ns(v, _, _, i)
    throw(ArgumentError("unsupported time stamp at row $i: $(repr(v))"))
end

# --- transformations ---------------------------------------------------------

function with_values(rs::RawSeries, values, op::Symbol, parameters, summary)
    record = with_step(rs.record, op, Dict{String, Any}(parameters), Dict{String, Any}(summary))
    return RawSeries(values, rs.times, rs.time_unit, rs.epoch, record)
end

"""
$(TYPEDSIGNATURES)

Resolve equal time stamps: `:error` rejects them, `:first`/`:last` keep one
observation, `:mean` averages the observed values. Rows are merged, so the
series length may shrink. Time stamps must be non-decreasing; a series
without times is returned unchanged.
"""
function collapse_ties(rs::RawSeries, policy::Symbol)
    rs.times === nothing && return rs
    policy in (:error, :first, :last, :mean) ||
        throw(ArgumentError("tie policy must be :error, :first, :last or :mean, got :$policy"))
    times = rs.times
    for i in 2:length(times)
        times[i] >= times[i - 1] ||
            throw(ArgumentError("time stamps must be non-decreasing; row $i precedes row $(i - 1)"))
    end
    n_ties = count(i -> times[i] == times[i - 1], 2:length(times))
    n_ties == 0 && return rs
    policy === :error && throw(ArgumentError(
        "$n_ties equal time stamps; set tie_policy to :first, :last or :mean",
    ))
    new_values = Union{Missing, Float64}[]
    new_times = Int64[]
    i = 1
    while i <= length(times)
        j = i
        while j < length(times) && times[j + 1] == times[i]
            j += 1
        end
        group = collect(skipmissing(view(rs.values, i:j)))
        value = isempty(group) ? missing :
                policy === :first ? first(group) :
                policy === :last ? last(group) : mean(group)
        push!(new_values, value)
        push!(new_times, times[i])
        i = j + 1
    end
    record = with_step(
        rs.record, :collapse_ties, Dict{String, Any}("policy" => String(policy)),
        Dict{String, Any}("n_ties" => n_ties, "n_rows" => length(new_values)))
    return RawSeries(new_values, new_times, rs.time_unit, rs.epoch, record)
end

"""
$(TYPEDSIGNATURES)

Keep the rows with time (or index, for sample-indexed series) in `[from, to]`.
"""
function select_range(rs::RawSeries; from::Real = -Inf, to::Real = Inf)
    axis = rs.times === nothing ? (1:length(rs)) : rs.times
    keep = [from <= a <= to for a in axis]
    any(keep) || throw(ArgumentError("select_range [$from, $to] keeps no row"))
    values = rs.values[keep]
    times = rs.times === nothing ? nothing : rs.times[keep]
    record = with_step(
        rs.record, :select_range, Dict{String, Any}("from" => from, "to" => to),
        Dict{String, Any}("n_rows" => length(values)))
    return RawSeries(values, times, rs.time_unit, rs.epoch, record)
end

"""
$(TYPEDSIGNATURES)

Remove the rows whose time (or index) lies in any `[a, b)` interval; the
intervals, in the time unit of `rs` (rows without a time axis), may touch but
not overlap. With `splice = true` (the default) the time axis closes over each
cut (later times shift back by the cut length, so no elapsed time is counted
across it); with `splice = false` the rows are set to `missing` and the cut
remains a gap.
"""
function exclude_intervals(rs::RawSeries, intervals::AbstractVector; splice::Bool = true)
    ivs = [(Int64(a), Int64(b)) for (a, b) in intervals]
    for (a, b) in ivs
        a < b || throw(ArgumentError("interval [$a, $b) is empty"))
    end
    sort!(ivs; by = first)
    for k in 2:length(ivs)
        ivs[k][1] >= ivs[k - 1][2] || throw(ArgumentError(
            "intervals [$(ivs[k - 1][1]), $(ivs[k - 1][2])) and [$(ivs[k][1]), $(ivs[k][2])) overlap; merge them",
        ))
    end
    n = length(rs)
    axis = rs.times === nothing ? collect(Int64, 1:n) : rs.times
    inside = falses(n)
    for (a, b) in ivs
        for i in searchsortedfirst(axis, a):(searchsortedfirst(axis, b) - 1)
            inside[i] = true
        end
    end
    removed = count(inside)
    if splice
        keep = .!inside
        any(keep) || throw(ArgumentError("exclude_intervals removes every row"))
        values = rs.values[keep]
        if rs.times === nothing
            times = nothing
        else
            shift = zeros(Int64, n)
            offset = zero(Int64)
            k = 1
            for i in 1:n
                while k <= length(ivs) && ivs[k][2] <= axis[i]
                    offset += ivs[k][2] - ivs[k][1]
                    k += 1
                end
                shift[i] = offset
            end
            times = (axis .- shift)[keep]
            for i in 2:length(times)
                times[i] > times[i - 1] || throw(ArgumentError(
                    "splicing produced non-increasing times at row $i; cut intervals overlap observations",
                ))
            end
        end
    else
        values = copy(rs.values)
        values[inside] .= missing
        times = rs.times
    end
    record = with_step(rs.record, :exclude_intervals,
        Dict{String, Any}("intervals" => [[a, b] for (a, b) in ivs], "splice" => splice),
        Dict{String, Any}("n_removed" => removed, "n_rows" => length(values)))
    return RawSeries(values, times, rs.time_unit, rs.epoch, record)
end

"observed positions and values"
function observed(rs::RawSeries)
    idx = findall(!ismissing, rs.values)
    return idx, Float64[rs.values[i] for i in idx]
end

"""
$(TYPEDSIGNATURES)

Round the observed values to `digits` decimals (half to even). The original
analysis rounded the raw data before detrending and again after; placing
this step before a transformation reproduces that order, while the final
quantisation always rounds once more at the end of the pipeline.
"""
function round_values(rs::RawSeries; digits::Integer)
    check_digits(digits)
    values = Union{Missing, Float64}[ismissing(v) ? missing : round(v; digits = digits)
                                     for v in rs.values]
    return with_values(rs, values, :round, Dict("digits" => Int(digits)),
        Dict("n_rows" => length(values)))
end

"""
$(TYPEDSIGNATURES)

Deviation of every observation from the mean of the previous `window`
observations, or of all previous ones while fewer exist (the trailing mean
``\\mathrm{RA}_k``); the first observation is set to zero. `denominator`
selects the normalisation:

- `:mean`, the percentage fluctuation ``(x_k - \\mathrm{RA}_k) \\cdot 100 / \\mathrm{RA}_k``
  of the original analysis (Pană, Gogîță, Nicolin-Żaczek, Rom. J. Phys. 69,
  111 (2024), eq. 6, doi:10.59277/RomJPhys.2024.69.111), undefined where the
  trailing mean is not positive;
- `:scale`, the deviation divided by the standard deviation of all
  deviations, dimensionless and defined for any series;
- `:none`, the deviation in data units.

`offset` shifts the series before the computation and applies to `:mean`
only: `:auto` adds ``1 - \\min_k x_k`` when the smallest value is below 1, so
that it becomes 1, and leaves a series whose smallest value is at least 1
unshifted (the rule of the original analysis, which avoids a division by zero
when the trailing mean crosses zero); a number is added as given; `:none`
shifts nothing.
`on_nonpositive` decides what happens at a non-positive trailing mean under
`:mean`: `:error` aborts naming the observation, `:missing` records the
observation as missing (a recorded gap) and continues, for live pipelines.
The window totals are taken from compensated partial sums restarted every
`window` values, as in [`detrend_moving_average`](@ref
WaitingTimes.Preprocessing.detrend_moving_average), so the rounding error of a trailing mean comes from its neighbourhood alone.
"""
function trailing_mean_fluctuations(rs::RawSeries; window::Integer,
        denominator::Symbol = :mean, offset::Union{Symbol, Real} = :none,
        on_nonpositive::Symbol = :error)
    window >= 1 || throw(ArgumentError("window must be at least 1, got $window"))
    window = Int(window)   # an unsigned window would wrap the index arithmetic below
    denominator in (:mean, :scale, :none) ||
        throw(ArgumentError("denominator must be :mean, :scale or :none, got :$denominator"))
    on_nonpositive in (:error, :missing) ||
        throw(ArgumentError("on_nonpositive must be :error or :missing, got :$on_nonpositive"))
    offset isa Symbol && offset ∉ (:none, :auto) &&
        throw(ArgumentError("offset must be :none, :auto or a number, got :$offset"))
    offset === :none || denominator === :mean ||
        throw(ArgumentError("offset applies to denominator = :mean only"))
    idx, x = observed(rs)
    isempty(x) && throw(ArgumentError("the series has no observed value"))
    shift = offset === :none ? 0.0 :
            offset === :auto ? max(0.0, 1.0 - minimum(x)) : Float64(offset)
    isfinite(shift) || throw(ArgumentError("offset must be finite, got $offset"))
    x = x .+ shift
    y = Vector{Union{Missing, Float64}}(undef, length(x))
    y[1] = 0.0
    sums = BlockSums(x, window)
    n_nonpositive = 0
    for k in 2:length(x)
        first_in = max(1, k - window)
        count_in = k - first_in
        baseline = window_total(sums, first_in, k - 1) / count_in
        deviation = x[k] - baseline
        if denominator === :mean
            if baseline > 0
                y[k] = deviation * 100 / baseline
            elseif on_nonpositive === :error
                throw(ArgumentError(
                    "non-positive trailing mean $baseline before observation $k; " *
                    "percentage fluctuations are undefined (set offset or on_nonpositive)",
                ))
            else
                y[k] = missing
                n_nonpositive += 1
            end
        else
            y[k] = deviation
        end
    end
    scale = NaN
    if denominator === :scale
        deviations = Float64[v for v in view(y, 2:length(y)) if !ismissing(v)]
        scale = length(deviations) >= 2 ? std(deviations) : NaN
        (isfinite(scale) && scale > 0) || throw(ArgumentError(
            "the deviations have no positive standard deviation; denominator = :scale is undefined",
        ))
        for k in 2:length(y)
            ismissing(y[k]) || (y[k] = y[k] / scale)
        end
    end
    values = Vector{Union{Missing, Float64}}(missing, length(rs))
    values[idx] .= y
    finite = Float64[v for v in values if !ismissing(v)]
    return with_values(rs, values, :trailing_mean_fluctuations,
        Dict("window" => Int(window), "denominator" => String(denominator),
            "offset" => offset isa Symbol ? String(offset) : Float64(offset),
            "on_nonpositive" => String(on_nonpositive)),
        Dict("shift" => shift, "scale" => scale, "n_nonpositive" => n_nonpositive,
            "min" => minimum(finite), "max" => maximum(finite)))
end

"""
$(TYPEDSIGNATURES)

Logarithmic returns in percent, `100 log(x_k / x_{k-1})` between consecutive
observations; the first observation becomes `missing`. Values must be positive.
"""
function log_returns(rs::RawSeries)
    idx, x = observed(rs)
    all(>(0), x) || throw(ArgumentError("log returns need positive values"))
    values = Vector{Union{Missing, Float64}}(missing, length(rs))
    for k in 2:length(x)
        values[idx[k]] = 100 * log(x[k] / x[k - 1])
    end
    return with_values(rs, values, :log_returns, Dict(), Dict("n_rows" => length(values)))
end

"""
$(TYPEDSIGNATURES)

Logarithmic levels in percent, `100 log(x_k / x_ref)`, of every observation
against one fixed reference: the first observed value (`reference = :first`)
or a positive number. Values must be positive; missing observations stay
missing. The series keeps its path and its trends, so a threshold ``\\delta``
is a move of ``\\delta`` percent of the level (to first order), whereas the
reference of [`trailing_mean_fluctuations`](@ref) moves with the series. The
quantisation grid must resolve the typical one-step move, about 0.03 %
between consecutive BTC minute closes, so three to four decimals or
`digits = "auto"`. The step records the reference, its value and the unit
(`"percent"`).
"""
function log_levels(rs::RawSeries; reference::Union{Symbol, Real} = :first)
    reference isa Symbol && reference !== :first &&
        throw(ArgumentError("reference must be :first or a positive number, got :$reference"))
    idx, x = observed(rs)
    isempty(x) && throw(ArgumentError("the series has no observed value"))
    all(>(0), x) || throw(ArgumentError("log levels need positive values"))
    x_ref = reference === :first ? x[1] : Float64(reference)
    (isfinite(x_ref) && x_ref > 0) ||
        throw(ArgumentError("reference must be a positive finite number, got $reference"))
    values = Vector{Union{Missing, Float64}}(missing, length(rs))
    for (k, i) in enumerate(idx)
        values[i] = 100 * log(x[k] / x_ref)
    end
    return with_values(rs, values, :log_levels,
        Dict("reference" => reference === :first ? "first" : Float64(reference)),
        Dict("reference_value" => x_ref, "unit" => "percent", "n_rows" => length(values),
            "min" => 100 * log(minimum(x) / x_ref), "max" => 100 * log(maximum(x) / x_ref)))
end

"""
$(TYPEDSIGNATURES)

Differences between consecutive observations; the first becomes `missing`.
"""
function differences(rs::RawSeries)
    idx, x = observed(rs)
    values = Vector{Union{Missing, Float64}}(missing, length(rs))
    for k in 2:length(x)
        values[idx[k]] = x[k] - x[k - 1]
    end
    return with_values(rs, values, :differences, Dict(), Dict("n_rows" => length(values)))
end

"""
    BlockSums(x, window)

Compensated (Neumaier) partial sums of `x` restarted every `window` values, with
their accumulated rounding error. A run of at most `window` consecutive values
spans at most two blocks, so its total (`window_total`) carries the rounding
error of those blocks alone: a spike or a high level elsewhere in the series does not reach it.
"""
struct BlockSums
    prefix::Vector{Float64}
    lost::Vector{Float64}
    window::Int
end

function BlockSums(x::AbstractVector{Float64}, window::Int)
    n = length(x)
    prefix = Vector{Float64}(undef, n)
    lost = Vector{Float64}(undef, n)
    sum_k = err_k = 0.0
    for k in 1:n
        if (k - 1) % window == 0
            sum_k = err_k = 0.0
        end
        t = sum_k + x[k]
        err_k += abs(sum_k) >= abs(x[k]) ? (sum_k - t) + x[k] : (x[k] - t) + sum_k
        sum_k = t
        prefix[k] = sum_k
        lost[k] = err_k
    end
    return BlockSums(prefix, lost, window)
end

"total of `x[lo:hi]`, a run of at most `sums.window` values"
function window_total(sums::BlockSums, lo::Int, hi::Int)
    w = sums.window
    # total of x[a:b], a and b in one block
    function block_total(a, b)
        (a - 1) % w == 0 && return sums.prefix[b] + sums.lost[b]
        return (sums.prefix[b] - sums.prefix[a - 1]) + (sums.lost[b] - sums.lost[a - 1])
    end
    block_end = ((lo - 1) ÷ w + 1) * w
    return hi <= block_end ? block_total(lo, hi) :
           block_total(lo, block_end) + block_total(block_end + 1, hi)
end

"""
$(TYPEDSIGNATURES)

Detrend by subtracting the centred moving average of the observed values over
an odd `window` (truncated at the ends); the result is the residual.

The window totals come from compensated (Neumaier) partial sums restarted every
`window` values. A window spans at most two such blocks, so its rounding error
is set by the values of those blocks alone: a spike or a high level elsewhere
in the series does not reach it.
"""
function detrend_moving_average(rs::RawSeries; window::Integer)
    window >= 1 && isodd(window) ||
        throw(ArgumentError("window must be odd and positive, got $window"))
    window = Int(window)   # an unsigned window would wrap the index arithmetic below
    idx, x = observed(rs)
    half = window ÷ 2
    n = length(x)
    sums = BlockSums(x, window)
    values = Vector{Union{Missing, Float64}}(missing, length(rs))
    for k in 1:n
        lo = max(1, k - half)
        hi = min(n, k + half)
        values[idx[k]] = x[k] - window_total(sums, lo, hi) / (hi - lo + 1)
    end
    return with_values(rs, values, :detrend_moving_average, Dict("window" => Int(window)),
        Dict("n_rows" => length(values)))
end

"""
$(TYPEDSIGNATURES)

Remove the rows selected by `remove` (a mask over the rows of `rs`) and record
the step `op` with `parameters` and `summary`, the latter extended by
`n_removed`, `fraction_removed` (the share of all rows of `rs`, missing ones
included) and `positions`. With `splice = false` the
value is set to `missing` and its time position remains: the measurement is
discarded as invalid but its time has passed, and the cut is a recorded gap.
The 2024 analysis did this (its time column kept the original row indices),
and its published results rest on it. With `splice = true` the row and its
slot vanish. On a sample-indexed series the later indices
close up; on an explicit time axis every later time moves back by the span
from the removed row's predecessor to the removed row, and no elapsed time is
counted for it.
"""
function remove_rows(rs::RawSeries, remove::AbstractVector{Bool}, op::Symbol, parameters,
        summary; splice::Bool)
    length(remove) == length(rs) ||
        throw(DimensionMismatch("mask ($(length(remove))) and series ($(length(rs))) differ"))
    n_removed = count(remove)
    positions = findall(remove)
    summary = Dict{String, Any}(summary)
    summary["n_removed"] = n_removed
    summary["fraction_removed"] = n_removed / length(rs)
    summary["positions"] = positions
    parameters = Dict{String, Any}(parameters)
    parameters["splice"] = splice
    if !splice
        values = copy(rs.values)
        values[remove] .= missing
        return with_values(rs, values, op, parameters, summary)
    end
    keep = .!remove
    any(keep) || throw(ArgumentError("$op removes every row"))
    values = rs.values[keep]
    if rs.times === nothing
        times = nothing
    else
        t = rs.times
        shifted = similar(t)
        removed_span = zero(eltype(t))
        for i in eachindex(t)
            remove[i] && i > 1 && (removed_span += t[i] - t[i - 1])
            shifted[i] = t[i] - removed_span
        end
        times = shifted[keep]
    end
    record = with_step(rs.record, op, parameters, summary)
    return RawSeries(values, times, rs.time_unit, rs.epoch, record)
end

"""
$(TYPEDSIGNATURES)

Prune observations whose magnitude exceeds the `q` quantile of ``|x|``
(`q = 0.9996` removes the extreme 0.04 % of both signs). The pruned values
become missing with their slots kept by default (`splice = false`); see
[`remove_rows`](@ref).
"""
function clip_quantile(rs::RawSeries; q::Real, splice::Bool = false)
    0 < q <= 1 || throw(ArgumentError("q must lie in (0, 1], got $q"))
    idx, x = observed(rs)
    isempty(x) && throw(ArgumentError("the series has no observed value"))
    cut = quantile(abs.(x), q)
    remove = falses(length(rs))
    for (k, i) in enumerate(idx)
        abs(x[k]) > cut && (remove[i] = true)
    end
    return remove_rows(rs, remove, :clip_quantile, Dict("q" => Float64(q)),
        Dict("cut" => cut); splice = splice)
end

"""
$(TYPEDSIGNATURES)

The pruning loop of the 2024 analysis code, reproduced for continuity with
the published results: while more than `1 - fraction` of the observed values
remain, every observation with magnitude at least the current cut is removed,
where the cut is the integer floor of the largest magnitude on the first pass
and its floor at `digits` decimals afterwards. The share is taken of the
observed values, since that code dropped the rows without a value before it
counted. The batches remove whole magnitude levels at once, so the removed
share can exceed `fraction` by far: the first pass removes every magnitude
from the integer part of the largest one upwards, and a series whose
magnitudes all lie below 1 is refused, since that pass would remove every
observation. The rule suits the percentage fluctuations it was
written for; [`clip_quantile`](@ref) removes a stated share.
`fraction = 0.004` is the rule of the 2024 code, with which the published
tables were computed; the 0.04 % stated in Rom. J. Phys. 69, 111 (2024),
§2.3 (doi:10.59277/RomJPhys.2024.69.111), is a misprint of the paper. With
`splice = false` (the default) the rows are removed as the 2024 code removed
them; see [`remove_rows`](@ref).
"""
function clip_extremes(rs::RawSeries; fraction::Real = 0.004, digits::Integer,
        splice::Bool = false)
    0 < fraction < 1 || throw(ArgumentError("fraction must lie in (0, 1), got $fraction"))
    check_digits(digits)
    idx, x = observed(rs)
    isempty(x) && throw(ArgumentError("the series has no observed value"))
    n_initial = length(x)   # the 2024 code counted after dropping the missing rows
    remove = falses(length(rs))
    alive = trues(length(x))
    remaining = n_initial
    cut = floor(maximum(abs, x))
    passes = 0
    while remaining / n_initial > 1 - fraction
        hit = false
        for (j, i) in enumerate(idx)
            alive[j] || continue
            if abs(x[j]) >= cut
                alive[j] = false
                remove[i] = true
                remaining -= 1
                hit = true
            end
        end
        passes += 1
        hit || throw(ArgumentError("clip_extremes made no progress at cut $cut"))
        any(alive) || throw(ArgumentError("clip_extremes removes every observation"))
        cut = floor(maximum(abs(x[j]) for j in eachindex(x) if alive[j]); digits = digits)
    end
    return remove_rows(rs, remove, :clip_extremes,
        Dict("fraction" => Float64(fraction), "digits" => Int(digits)),
        Dict("passes" => passes, "final_cut" => cut); splice = splice)
end

"""
$(TYPEDSIGNATURES)

Prune observations farther than `k` scale units from the centre of the
observed values: `center = :mean` with `scale = :std`, or the robust pair
`center = :median` with `scale = :mad` (median absolute deviation scaled by
1.4826 to estimate the standard deviation of a normal sample). `k = 3` keeps
the central 99.73 % of a normal sample. The pruned values become missing
with their slots kept by default (`splice = false`); see
[`remove_rows`](@ref).
"""
function clip_sigma(
        rs::RawSeries; k::Real = 3, center::Symbol = :mean, scale::Symbol = :std,
        splice::Bool = false)
    k > 0 || throw(ArgumentError("k must be positive, got $k"))
    center in (:mean, :median) ||
        throw(ArgumentError("center must be :mean or :median, got :$center"))
    scale in (:std, :mad) || throw(ArgumentError("scale must be :std or :mad, got :$scale"))
    idx, x = observed(rs)
    length(x) >= 2 || throw(ArgumentError("clip_sigma needs at least two observed values"))
    c = center === :mean ? mean(x) : median(x)
    s = scale === :std ? std(x) : 1.4826 * median(abs.(x .- median(x)))
    (isfinite(s) && s > 0) ||
        throw(ArgumentError("the observed values have no positive $scale; clip_sigma is undefined"))
    remove = falses(length(rs))
    for (j, i) in enumerate(idx)
        abs(x[j] - c) > k * s && (remove[i] = true)
    end
    return remove_rows(rs, remove, :clip_sigma,
        Dict("k" => Float64(k), "center" => String(center), "scale" => String(scale)),
        Dict("center_value" => c, "scale_value" => s, "lower" => c - k * s,
            "upper" => c + k * s); splice = splice)
end

"symbol for a textual parameter, the number itself otherwise"
symbol_or_number(value) = value isa AbstractString ? Symbol(value) : value

"transform of every preprocessing operation: `(rs, p) -> RawSeries`, `p` the step merged over the operation's defaults"
const STEP_TRANSFORMS = Dict{String, Function}(
    "select_range" => (rs, p) -> select_range(rs; from = p["from"], to = p["to"]),
    "exclude_intervals" =>
        (rs, p) -> exclude_intervals(
            rs, [Tuple(iv) for iv in p["intervals"]]; splice = p["splice"]),
    "round" => (rs, p) -> round_values(rs; digits = p["digits"]),
    "trailing_mean_fluctuations" =>
        (rs, p) -> trailing_mean_fluctuations(rs;
            window = p["window"], denominator = Symbol(p["denominator"]),
            offset = symbol_or_number(p["offset"]),
            on_nonpositive = Symbol(p["on_nonpositive"])),
    "log_returns" => (rs, p) -> log_returns(rs),
    "log_levels" => (rs, p) -> log_levels(rs; reference = symbol_or_number(p["reference"])),
    "differences" => (rs, p) -> differences(rs),
    "detrend_moving_average" =>
        (rs, p) -> detrend_moving_average(rs; window = p["window"]),
    "clip_quantile" => (rs, p) -> clip_quantile(rs; q = p["q"], splice = p["splice"]),
    "clip_extremes" =>
        (rs, p) -> clip_extremes(rs; fraction = p["fraction"],
            digits = p["digits"], splice = p["splice"]),
    "clip_sigma" =>
        (rs, p) -> clip_sigma(rs; k = p["k"], center = Symbol(p["center"]),
            scale = Symbol(p["scale"]), splice = p["splice"]),
    "collapse_ties" => (rs, p) -> collapse_ties(rs, Symbol(p["policy"]))
)

"""
$(TYPEDSIGNATURES)

Apply preprocessing `steps` (tables with an `op` key) in order, each merged
over the defaults of its operation in `PREPROCESSING_OPS`. After every step
the observed values must be finite; a non-finite value aborts naming the step
and the row.
"""
function apply_steps(rs::RawSeries, steps::AbstractVector)
    for step in steps
        op = String(step["op"])
        (haskey(PREPROCESSING_OPS, op) && haskey(STEP_TRANSFORMS, op)) ||
            throw(ArgumentError("unknown preprocessing op $(repr(op))"))
        p = merge(PREPROCESSING_OPS[op].defaults, Dict{String, Any}(step))
        rs = STEP_TRANSFORMS[op](rs, p)::RawSeries
        check_finite(rs, op)
    end
    return rs
end

"abort when an observed value is not finite after `op`"
function check_finite(rs::RawSeries, op::AbstractString)
    for (i, v) in enumerate(rs.values)
        ismissing(v) && continue
        isfinite(v) || throw(ArgumentError(
            "step $op produced the non-finite value $v at row $i",
        ))
    end
    return nothing
end

"top-level keys of a gap file"
const GAP_FILE_KEYS = ["kind", "source", "intervals", "gaps", "span"]
"keys of a `[[gaps]]` table of a gap file"
const GAP_TABLE_KEYS = ["start", "stop", "kind", "source"]

"""
$(TYPEDSIGNATURES)

Declared gap intervals `[start, stop)` from a TOML file, as named tuples
`(start, stop, kind, source)` in the time unit of the series. The file holds
`intervals = [[a, b], ...]`, whose kind and source are the top-level `kind`
(default `"declared"`) and `source` (default the file's base name), and/or
`[[gaps]]` tables with `start`, `stop` and optionally their own `kind` and
`source`. Kinds are those of `GAP_KINDS` other than `"detected"`. The file may
also declare the observation span (`span`, read by `read_gap_span`), and
one that holds the span alone declares no interval. A key other than these is
ignored with a warning that names it. The series
identity hashes the bytes of the file, not its name: the default source of a
renamed copy differs while the identifier does not, so a file meant to name
its source sets `source`. `intervals` must be an array of arrays of exactly two
integers, `start` and `stop` of a table integers, and `kind` and `source`, at
the top level or in a table, strings; anything else (a `Bool` among the
integers) is refused with an `ArgumentError` naming the file, the key and the
value.
"""
function read_gap_intervals(path::AbstractString)
    table = read_toml(path)
    haskey(table, "intervals") || haskey(table, "gaps") || haskey(table, "span") ||
        throw(ArgumentError("$path has none of intervals, [[gaps]] tables and span"))
    unknown = sort!(setdiff(collect(keys(table)), GAP_FILE_KEYS))
    isempty(unknown) ||
        @warn "$path: unknown keys are ignored; a gap file holds $(join(GAP_FILE_KEYS, ", "))" unknown
    kind = gap_file_string(table, "kind", "declared", path, "kind")
    source = gap_file_string(table, "source", basename(path), path, "source")
    entries = NamedTuple{
        (:start, :stop, :kind, :source), Tuple{Int64, Int64, String, String}}[]
    intervals = get(table, "intervals", Any[])
    intervals isa AbstractVector || throw(ArgumentError(
        "$path: intervals must be an array of [start, stop] pairs of integers; got $(repr(intervals))",
    ))
    for iv in intervals
        (iv isa AbstractVector && length(iv) == 2 && all(is_gap_file_integer, iv)) ||
            throw(ArgumentError(
                "$path: an interval must be [start, stop], two integers; intervals holds $(repr(iv))",
            ))
        push!(entries, (
            start = Int64(iv[1]), stop = Int64(iv[2]), kind = kind, source = source))
    end
    tables = get(table, "gaps", Any[])
    (tables isa AbstractVector && all(g -> g isa AbstractDict, tables)) ||
        throw(ArgumentError("$path: gaps must be [[gaps]] tables, one per gap"))
    for (k, g) in enumerate(tables)
        (haskey(g, "start") && haskey(g, "stop")) ||
            throw(ArgumentError("$path: every [[gaps]] table needs start and stop"))
        unknown = sort!(setdiff(collect(keys(g)), GAP_TABLE_KEYS))
        isempty(unknown) ||
            @warn "$path: unknown keys of a [[gaps]] table are ignored; it holds $(join(GAP_TABLE_KEYS, ", "))" unknown
        for key in ("start", "stop")
            is_gap_file_integer(g[key]) || throw(ArgumentError(
                "$path: $key of [[gaps]] table $k must be an integer, got $(repr(g[key]))",
            ))
        end
        where_ = "of [[gaps]] table $k"
        push!(entries,
            (start = Int64(g["start"]), stop = Int64(g["stop"]),
                kind = gap_file_string(g, "kind", kind, path, "kind $where_"),
                source = gap_file_string(g, "source", source, path, "source $where_")))
    end
    return entries
end

"an integer of a gap file: an integer within `Int64`, not a `Bool`"
function is_gap_file_integer(x)
    return x isa Integer && !(x isa Bool) && typemin(Int64) <= x <= typemax(Int64)
end

"the string `table[key]`, or `default` when absent; another type is refused naming `path` and `name`"
function gap_file_string(table::AbstractDict, key::AbstractString, default::AbstractString,
        path::AbstractString, name::AbstractString)
    haskey(table, key) || return String(default)
    value = table[key]
    value isa AbstractString ||
        throw(ArgumentError("$path: $name must be a string, got $(repr(value))"))
    return String(value)
end

"""
$(TYPEDSIGNATURES)

Observation span declared in the gap file at `path`: the top-level
`span = [start, stop]`, the half-open interval `[start, stop)` of the time axis
over which the source was observed, in the time unit of the series, as a
`(start, stop)` tuple; `nothing` when the file declares none. Anything but two
integers within `Int64` with `start < stop` is refused with an `ArgumentError`.
"""
function read_gap_span(path::AbstractString)
    table = read_toml(path)
    haskey(table, "span") || return nothing
    span = table["span"]
    (span isa AbstractVector && length(span) == 2 &&
     all(is_gap_file_integer, span) && span[1] < span[2]) ||
        throw(ArgumentError(
            "$path: span must be [start, stop], two integers within Int64 with start < stop; got $(repr(span))",
        ))
    return (Int64(span[1]), Int64(span[2]))
end

"""
Numbers of rows of `rs` without a value that lie in the observation span (the
declared `span`, else from the first to the last observation at `times`) and in
none of the `declared` gaps, as `(on_lattice, off_lattice)`. `on_lattice`
counts those on the lattice `t_1 + step·ℤ` of the first observation `t_1` (every
one when no sampling `step` is declared): the samples a record taken as
complete outside its declared gaps is known to lack. `off_lattice` counts those
off the lattice of a declared step, which are no samples of it.
"""
function undeclared_missing_rows(rs::RawSeries, observed::AbstractVector{Int},
        times::AbstractVector{Int64}, declared::AbstractVector, span,
        step::Union{Nothing, Int64} = nothing)
    t1 = first(times)
    offset = first(observed) - 1                     # sample-index axis: first observation at 1
    row_times = rs.times
    on_lattice = off_lattice = 0
    for (i, v) in enumerate(rs.values)
        ismissing(v) || continue
        t = row_times === nothing ? Int64(i - offset) : row_times[i]
        (span === nothing ? first(times) <= t <= last(times) : span[1] <= t < span[2]) ||
            continue
        any(g -> g.start <= t < g.stop, declared) && continue
        # in Int128, so that the difference cannot wrap
        if step === nothing || rem(Int128(t) - t1, step) == 0
            on_lattice += 1
        else
            off_lattice += 1
        end
    end
    return (on_lattice = on_lattice, off_lattice = off_lattice)
end

"""
`x` as an `Int64`, compared in its own type first: a value that is not an
integer or lies outside `Int64` is refused with an `ArgumentError` naming the
argument `name` and the value.
"""
function int64_argument(x, name::AbstractString)
    is_whole(x) || throw(ArgumentError("$name must be an integer, got $(repr(x))"))
    typemin(Int64) <= x <= typemax(Int64) ||
        throw(ArgumentError("$name = $x lies outside Int64"))
    return Int64(x)
end

"""
$(TYPEDSIGNATURES)

Quantise a prepared series: values to the `digits` grid, missing rows kept as
elapsed time, and the gap list built in one pass. The `declared` intervals
(pairs, or named tuples with `kind` and `source` as returned by
[`read_gap_intervals`](@ref)) are authoritative and keep their extent; with
`detect = :cadence` the silences outside them are measured on the lattice of
the sampling `step` within the observation `span`
([`detect_gaps`](@ref WaitingTimes.detect_gaps)), and with `detect = :none`
nothing is detected: the record is then taken as complete outside the declared
gaps, and rows without a value that lie in the observation span outside them
(on the lattice of the step, when one is declared) are reported with a warning,
the waits across them counting as exact; with a declared step, such rows off
its lattice are reported with a second warning, being no samples of it on the
elapsed axis while they keep a row slot on the index axis, and the number of
lattice instants outside the declared gaps that hold no observation and no row
is logged as well, when it is not zero. `cadence` defaults to the
step when one is declared, else to 1. `step` and `span` declare the sampling step and the observation span of
the series (see [`QuantizedSeries`](@ref WaitingTimes.QuantizedSeries)), in its
time unit. `step` and the bounds of `span` are integers, by the type of the
keywords; the bounds of the `declared` intervals may be whole numbers of any
real type. Each is compared in its own type and refused with an `ArgumentError`
naming the argument when it is a `Bool` or lies outside `Int64`, a declared
bound also when it is not a whole number; a step below 1 is refused as well. With `narrow = true` the values are stored as `Int32` when they fit
([`narrow_integer`](@ref WaitingTimes.narrow_integer)). The record gains a
`quantize` step and, with declared intervals, a `declare_gaps` step.
"""
function quantized_series(rs::RawSeries, digits::Integer; detect::Symbol = :cadence,
        cadence::Union{Nothing, Integer} = nothing,
        declared::AbstractVector = Tuple{Int64, Int64}[],
        step::Union{Nothing, Integer} = nothing,
        span::Union{Nothing, Tuple{Integer, Integer}} = nothing, narrow::Bool = true)
    detect in (:none, :cadence) ||
        throw(ArgumentError("detect must be :none or :cadence, got :$detect"))
    cadence_used = detect === :none ? nothing :
                   cadence === nothing ? (step === nothing ? 1 : step) : cadence
    cadence_used === nothing || cadence_used >= 1 ||
        throw(ArgumentError("gap detection needs a positive cadence"))
    # converted to Int64 only after the range checks, so that no InexactError escapes
    step64 = step === nothing ? nothing : int64_argument(step, "step")
    step64 === nothing || step64 >= 1 ||
        throw(ArgumentError("the sampling step must be at least 1, got $step64"))
    span64 = span === nothing ? nothing :
             (int64_argument(span[1], "span[1]"), int64_argument(span[2], "span[2]"))
    for (k, iv) in enumerate(declared)
        a, b = iv isa NamedTuple ? (iv.start, iv.stop) : (iv[1], iv[2])
        int64_argument(a, "declared[$k] start")
        int64_argument(b, "declared[$k] stop")
    end
    x = rs.values
    observed = findall(!ismissing, x)
    isempty(observed) && throw(ArgumentError("the series has no non-missing value"))
    if rs.times === nothing
        t = Vector{Int64}(observed)
        t .-= t[1] - 1
    else
        t = Vector{Int64}(rs.times[observed])
    end
    q64 = quantize(collect(skipmissing(x)), digits)
    q = narrow ? narrow_integer(q64) : q64
    new = declared_entries(Int64, declared)
    merged_declared = merge_gaps(new)   # merged among themselves
    unexplained = 0   # rows without a value outside the declared gaps, under detect = :none
    if cadence_used === nothing
        unexplained, off_lattice = undeclared_missing_rows(
            rs, observed, t, merged_declared, span64, step64)
        unexplained == 0 ||
            @warn "detect = :none takes the record as complete outside the declared gaps, yet rows without a value lie outside them; the waits across them count as exact" rows=unexplained
        off_lattice == 0 ||
            @warn "detect = :none with a declared sampling step: rows without a value lie off the declared sampling lattice; they are no samples of it on the elapsed axis and keep a row slot on the index axis" rows=off_lattice
    end
    detected = cadence_used === nothing ? Tuple{Int64, Int64}[] :
               detect_gaps(t, cadence_used; declared = merged_declared, step = step64,
        span = span64)
    source = basename(rs.record.source)
    detected_entries = GapEntry{Int64}[(start = a, stop = b, kind = "detected",
                                           source = source) for (a, b) in detected]
    parameters = Dict{String, Any}("digits" => Int(digits), "cadence" => cadence_used,
        "narrow" => narrow)
    step64 === nothing || (parameters["step"] = step64)
    span64 === nothing || (parameters["span"] = [span64[1], span64[2]])
    record = with_step(rs.record, :quantize, parameters,
        Dict{String, Any}("n_rows" => length(x), "n_observed" => length(observed),
            "n_missing" => length(x) - length(observed), "n_gaps" => length(detected),
            "value_type" => string(eltype(q))))
    gaps = detected_entries
    if !isempty(new)
        # the detected gaps lie outside the declared ones: the merge only sorts them in
        gaps = merge_gaps(vcat(merged_declared, detected_entries))
        record = with_step(record, :declare_gaps,
            Dict{String, Any}("n_intervals" => length(declared),
                "kinds" => sort!(unique(e.kind for e in new))),
            Dict{String, Any}("n_gaps" => length(gaps)))
    end
    s = QuantizedSeries(q, t, digits; gaps = [(e.start, e.stop) for e in gaps],
        gap_kinds = [e.kind for e in gaps], gap_sources = [e.source for e in gaps],
        time_unit = rs.time_unit, epoch = rs.epoch, record = record, step = step64,
        span = span64)
    if cadence_used === nothing && step64 !== nothing
        # samples lost without a row leave no trace but an instant of the lattice; the
        # instants are counted in Int128, which an Int64 span cannot overflow, and the
        # rows without a value reported above are not counted again
        lattice = sum((Int128(r.last) - r.start) ÷ step64 + 1 for r in stretches(s);
            init = Int128(0))
        silent = lattice - length(s) - unexplained
        silent > 0 &&
            @info "detect = :none with a declared sampling step: instants of the lattice without a row lie outside the declared gaps and hold no observation; they are taken as observed silence" instants=silent
    end
    return s
end

"""
$(TYPEDSIGNATURES)

The series `s`, quantised from `rs` on the clock of `rs`, placed on the index
axis: every observation at the ordinal of its row in `rs`, counted from the
first observed row (time 1, time unit `:sample`). When `s` declares a sampling
step, the row ordinal is the declared lattice of the index series, with step 1;
otherwise the index series declares none. When `s` declares an observation span
`[a, b)`, the span of the index series runs over the ordinals of the rows of
`rs` whose time lies in `[a, b)`; otherwise it is not declared. Gaps of `s` other than detected ones are carried over with their
kinds and sources, mapped to the ordinals of the rows they cover; a gap that
covers no row of `rs` (a closure, a stretch of the clock without rows) closes,
the waits across it counting no time, and the closed gaps are logged by kind.
On the index axis the samples of the source are the rows of `rs`, so a sample
that was lost must have a row (a row without a value) for its gap to keep a
slot; an interval in which the source produced no sample (a closure) rightly
closes. With `detect = true` the runs of rows without a value outside the
carried gaps become detected gaps (cadence 1). The record gains an
`index_axis` step with the numbers of carried and closed gaps.
"""
function index_series(rs::RawSeries, s::QuantizedSeries; detect::Bool = true)
    observed_rows = findall(!ismissing, rs.values)
    length(observed_rows) == length(s) || throw(DimensionMismatch(
        "the raw series has $(length(observed_rows)) observed rows, the series $(length(s)) observations",
    ))
    first_row = observed_rows[1]
    row_times = rs.times === nothing ? collect(Int64, 1:length(rs)) .- (first_row - 1) :
                rs.times
    t = Vector{Int64}(observed_rows .- (first_row - 1))
    source = basename(rs.record.source)
    clock_span = s.span
    span = if clock_span === nothing
        nothing
    else
        # the rows whose time lies in [a, b); they include every observed row
        lo = searchsortedfirst(row_times, clock_span[1])
        hi = searchsortedfirst(row_times, clock_span[2]) - 1
        (Int64(lo - first_row + 1), Int64(hi - first_row + 2))
    end
    mapped = GapEntry{Int64}[]
    n_closed = 0
    closed = Dict{String, Int}()   # closed gaps by kind
    for ((a, b), kind, src) in zip(s.gaps, s.gap_kinds, s.gap_sources)
        kind == "detected" && continue
        lo = searchsortedfirst(row_times, a)
        hi = searchsortedfirst(row_times, b) - 1
        if hi < lo
            n_closed += 1
            closed[kind] = get(closed, kind, 0) + 1
            continue
        end
        push!(mapped,
            (start = Int64(lo - first_row + 1), stop = Int64(hi - first_row + 2),
                kind = kind, source = src))
    end
    n_closed > 0 &&
        @info "on the index axis a gap that covers no row of the input closes, and the waits across it count no time" closed
    entries = merge_gaps(mapped)
    # a step declared on the clock makes the row ordinal the declared lattice
    step = s.step === nothing ? nothing : 1
    if detect
        detected = detect_gaps(t, 1; declared = entries, step = step, span = span)
        # outside the carried gaps: the merge only sorts the detected ones in
        entries = merge_gaps(vcat(entries,
            GapEntry{Int64}[(start = a, stop = b, kind = "detected", source = source)
                            for (a, b) in detected]))
    end
    record = with_step(s.record, :index_axis, Dict{String, Any}("detect" => detect),
        Dict{String, Any}("n_gaps" => length(entries), "n_closed" => n_closed,
            "n_rows" => length(rs)))
    return QuantizedSeries(
        s.values, t, s.digits; gaps = [(e.start, e.stop) for e in entries],
        gap_kinds = [e.kind for e in entries], gap_sources = [e.source for e in entries],
        time_unit = :sample, epoch = nothing, record = record, step = step, span = span)
end

# --- diagnostics -------------------------------------------------------------

"""
$(TYPEDSIGNATURES)

Sampling diagnostics as a named tuple `(n_rows, n_observed, n_missing,
spacing_min, spacing_median, spacing_max, n_wide_spacings, time_unit)`: rows,
observed and missing counts, and for the observed time axis the minimum, median
and maximum spacing and the number of spacings above `gap_factor` times the
median. Spacings are in the time unit of `rs`, or in rows when it has no time
axis.
"""
function sampling_summary(rs::RawSeries; gap_factor::Real = 2)
    idx, _ = observed(rs)
    axis = rs.times === nothing ? collect(Int64, 1:length(rs)) : rs.times
    spacing = length(idx) >= 2 ? diff(axis[idx]) : Int64[]
    med = isempty(spacing) ? 0.0 : median(spacing)
    return (n_rows = length(rs), n_observed = length(idx),
        n_missing = length(rs) - length(idx),
        spacing_min = isempty(spacing) ? 0 : minimum(spacing),
        spacing_median = med,
        spacing_max = isempty(spacing) ? 0 : maximum(spacing),
        n_wide_spacings = count(>(gap_factor * med), spacing),
        time_unit = rs.time_unit)
end

"""
$(TYPEDSIGNATURES)

Value diagnostics of the observed values: count, minimum, quartiles, median,
maximum, mean.
"""
function value_summary(rs::RawSeries)
    _, x = observed(rs)
    isempty(x) &&
        return (n = 0, min = NaN, q25 = NaN, median = NaN, q75 = NaN, max = NaN, mean = NaN)
    return (n = length(x), min = minimum(x), q25 = quantile(x, 0.25), median = median(x),
        q75 = quantile(x, 0.75), max = maximum(x), mean = mean(x))
end

"""
$(TYPEDSIGNATURES)

Recorded resolution of the observed values: the smallest number of decimals
`d ≤ max_digits` such that every value lies on the ``10^{-d}`` grid to within
`tolerance` grid units, or `nothing` when no such `d` exists (values off any
decimal grid, as after most transformations). Quantising with `digits = d`
reproduces every observed value, a coarser grid moves at least one, and a
finer grid only enlarges the integers; `d` is therefore the natural choice of
`digits` for a series used as recorded.
"""
function resolution_digits(rs::RawSeries; max_digits::Integer = MAX_DIGITS,
        tolerance::Real = GRID_TOLERANCE)
    0 <= max_digits <= MAX_DIGITS ||
        throw(ArgumentError("max_digits must lie in 0:$(MAX_DIGITS), got $max_digits"))
    _, x = observed(rs)
    isempty(x) && throw(ArgumentError("the series has no observed value"))
    for d in 0:max_digits
        all(v -> on_grid(v, d; tolerance), x) && return Int(d)
    end
    return nothing
end

"""
$(TYPEDSIGNATURES)

Scale on which the series moves between samples: the median absolute
difference of consecutive observed values, or of the non-zero differences
when more than half of them vanish.
"""
function increment_scale(rs::RawSeries)
    _, x = observed(rs)
    length(x) >= 2 || throw(ArgumentError("at least two observed values are required"))
    Δ = abs.(diff(x))
    m = median(Δ)
    m > 0 && return m
    moving = filter(>(0), Δ)
    isempty(moving) && throw(ArgumentError("the observed values are constant"))
    return median(moving)
end

# The series quantised at `digits` for a trial, with a record of its own so the
# preparation record of `rs` is left untouched; no gap detection (the elapsed
# distribution does not depend on it).
function trial_series(rs::RawSeries, digits::Integer)
    return QuantizedSeries(rs.values, digits; times = rs.times, cadence = nothing,
        time_unit = rs.time_unit, epoch = rs.epoch, record = PreparationRecord())
end

function trial_distribution(s::QuantizedSeries, δ::Threshold, kernel::AbstractSearch)
    return empirical_distribution(waiting_times(s, δ, kernel), δ, s)
end

"""
$(TYPEDSIGNATURES)

Sensitivity of the waiting-time distributions to the grid: one row per
`digits` value ``d`` and threshold `δ` (real units) with the distinct values
retained at ``d``, the ratio of the grid step to the increment scale
(`step_ratio`, see [`increment_scale`](@ref)), and the Kolmogorov–Smirnov
distance `ks` between the elapsed distributions at ``d`` and ``d + 1``
(`missing` when `δ` is not on the ``10^{-d}`` grid). A distance that stays
below the analysis tolerance from some ``d`` on marks the grids at which the
distribution no longer depends on the choice. Returns a `DataFrame`.
"""
function digits_sensitivity(rs::RawSeries; digits = 0:8, deltas = [0.0],
        kernel::AbstractSearch = SegmentTreeSearch())
    ds = sort!(unique(collect(Int, digits)))
    isempty(ds) && throw(ArgumentError("digits must not be empty"))
    (first(ds) >= 0 && last(ds) < MAX_DIGITS) ||
        throw(ArgumentError("digits must lie in 0:$(MAX_DIGITS - 1)"))
    scale = increment_scale(rs)
    cache = Dict{Int, QuantizedSeries}()
    series_at(d) = get!(() -> trial_series(rs, d), cache, d)
    rows = NamedTuple[]
    for d in ds, δ in deltas

        s_d = series_at(d)
        δ_on_grid = on_grid(δ, d)
        ks = δ_on_grid ?
             ks_distance(trial_distribution(s_d, threshold(δ, d), kernel),
            trial_distribution(series_at(d + 1), threshold(δ, d + 1), kernel)) :
             missing
        push!(rows,
            (digits = d, delta = Float64(δ), n_distinct = length(unique(s_d.values)),
                step_ratio = 10.0^-d / scale, ks = ks))
    end
    return DataFrame(rows)
end

"smallest number of decimals whose grid step does not exceed `step`"
function dispersion_digits(step::Real)
    d = 0
    while 10.0^-d > step * (1 + 1e-12)
        d += 1
    end
    return d
end

"""
$(TYPEDSIGNATURES)

Choice of `digits` for `digits = "auto"`. A series whose
values lie on a decimal grid (as recorded, rounded, or differenced) takes its
recorded resolution ([`resolution_digits`](@ref)), raised to `min_digits`
(the decimals the threshold grid needs). Otherwise the choice is the smallest
``d \\ge`` `min_digits` whose grid step is at most `step_ratio` times the
increment scale and at which the δ = 0 distribution changes by less than
`tolerance` in Kolmogorov–Smirnov distance when one more decimal is kept.

Returns a named tuple `(digits, rule, resolution, min_digits,
dispersion_digits, increment_scale, ks)` with `rule` one of
`:recorded_resolution`, `:sensitivity`, or `:max_digits` when no
``d \\le`` `max_digits` meets the tolerance (then `digits = max_digits`).
"""
function suggest_digits(rs::RawSeries; min_digits::Integer = 0, tolerance::Real = 1e-3,
        step_ratio::Real = 0.1, max_digits::Integer = 8,
        kernel::AbstractSearch = SegmentTreeSearch())
    0 <= max_digits < MAX_DIGITS ||
        throw(ArgumentError("max_digits must lie in 0:$(MAX_DIGITS - 1), got $max_digits"))
    0 <= min_digits <= max_digits || throw(ArgumentError(
        "min_digits must lie in 0:$max_digits, got $min_digits",
    ))
    0 < tolerance < 1 ||
        throw(ArgumentError("tolerance must lie in (0, 1), got $tolerance"))
    0 < step_ratio <= 1 ||
        throw(ArgumentError("step_ratio must lie in (0, 1], got $step_ratio"))
    resolution = resolution_digits(rs; max_digits = max_digits)
    if resolution !== nothing
        return (digits = max(resolution, Int(min_digits)), rule = :recorded_resolution,
            resolution = resolution, min_digits = Int(min_digits), dispersion_digits = nothing,
            increment_scale = nothing, ks = nothing)
    end
    scale = increment_scale(rs)
    dispersion = dispersion_digits(step_ratio * scale)
    result(d, rule, ks) = (digits = d, rule = rule, resolution = nothing,
        min_digits = Int(min_digits), dispersion_digits = dispersion,
        increment_scale = scale, ks = ks)
    d = max(Int(min_digits), dispersion)
    d > max_digits && return result(Int(max_digits), :max_digits, nothing)
    δ0(k) = Threshold(0, k)
    current = trial_distribution(trial_series(rs, d), δ0(d), kernel)
    ks = NaN
    while d <= max_digits
        finer = trial_distribution(trial_series(rs, d + 1), δ0(d + 1), kernel)
        ks = ks_distance(current, finer)
        ks < tolerance && return result(d, :sensitivity, ks)
        current = finer
        d += 1
    end
    return result(Int(max_digits), :max_digits, ks)
end

"""
    terminal_overview([io::IO], rs::RawSeries; width = 80, points = 2000)

Print an in-terminal overview of `rs`: a decimated line plot of the observed
values against time and a histogram of the values; provided by the UnicodePlots
extension (`using UnicodePlots`).
"""
function terminal_overview end

end # module
