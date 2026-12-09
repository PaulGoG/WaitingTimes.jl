# Series types: preparation record and the quantised series with explicit gaps.

"""
Recognised time units of a series. `:sample` means the time axis is the
observation index; the others are integer counts of the named unit from
`epoch` when one is recorded (the UNIX epoch for series read from files),
otherwise from an unstated origin.
"""
const TIME_UNITS = (:sample, :nanosecond, :microsecond, :millisecond, :second,
    :minute, :hour, :day)

"""
    PreparationStep

One recorded preparation operation: its name, parameters and summary
statistics after the step.

$(TYPEDFIELDS)
"""
struct PreparationStep
    "operation name, e.g. `:quantize`"
    op::Symbol
    "parameters the operation was called with"
    parameters::Dict{String, Any}
    "summary statistics recorded after the operation"
    summary::Dict{String, Any}
end

"""
    PreparationRecord

Ordered provenance of a series: the source it came from and every step applied
to it. Transformations return a new record with one more step
([`with_step`](@ref)) and leave their argument unchanged; the record travels
with the series.

$(TYPEDFIELDS)
"""
struct PreparationRecord
    "source description, e.g. a file path or `\"synthetic\"`"
    source::String
    "SHA-256 of the source file, empty when unknown"
    source_sha256::String
    "steps in application order"
    steps::Vector{PreparationStep}
end

function PreparationRecord(source::AbstractString = ""; sha256::AbstractString = "")
    PreparationRecord(String(source), String(sha256), PreparationStep[])
end

"""
$(TYPEDSIGNATURES)

Copy of `record` with the step `op` appended; `record` is unchanged.
"""
function with_step(record::PreparationRecord, op::Symbol, parameters::AbstractDict,
        summary::AbstractDict)
    step = PreparationStep(op, Dict{String, Any}(parameters), Dict{String, Any}(summary))
    return PreparationRecord(record.source, record.source_sha256, [record.steps; step])
end

"""
Kinds of a gap, by where it comes from: `"detected"` from the spacing of the
time stamps ([`detect_gaps`](@ref)), `"declared"` from a declaration without a
producer (`declare_gaps`, `[gaps].declared`), `"hole"` from the
declared-hole feed of a DeepSpaceTelemetry.jl run (`holes.csv`), `"gap"` from
its gap table (`masks/gaps.csv`), and `"session"` from a session calendar or
an exchange closure (MarketTickStreamer.jl). `"unknown"`, outside this tuple,
marks gaps read from collections written before the kinds were recorded. A
kind is the set of its `+`-separated parts: declarations merged into one gap
([`merge_gaps`](@ref)) give it the union of their kinds, joined with `+` in the
order of this tuple reversed, `"unknown"` last (`"hole+unknown"`).
"""
const GAP_KINDS = ("detected", "declared", "hole", "gap", "session")

"""
    QuantizedSeries{Tv<:Integer,Tt<:Integer}

Scalar series on the decimal integer grid with an explicit time axis and an
explicit list of data gaps. Gaps are intervals `[start, stop)` of the
observation span that contain no observation; they are diagnostics for the
analyst and never alter a waiting time (elapsed-time semantics, as in the
original analysis). Every gap carries its kind (one of [`GAP_KINDS`](@ref), or
several joined by `+`) and the source it was declared from. Times strictly
increase, and the record spans at most `typemax(Tt)`, so that every waiting time
fits the time type; a series outside either rule, or with `Bool` values or
times, is refused with an `ArgumentError`.

Two declarations describe how the source was observed. A sampling `step` ``Δ``
states that every sample of the source, observed or not, lies on the lattice
``t_1 + Δ\\mathbb{Z}``; every spacing of the times must then be a multiple of
``Δ``. Without it every time unit may hold a sample. An observation `span`
`[start, stop)` states the interval over which the source was observed; it
holds every observation and every gap, and its length must fit `Tt`. Without it
the span runs from the first observation to one time unit after the last. The
two declarations fix the stretches of observed time that bound the waiting
times ([`classify`](@ref)) and the starts from which a wait is observable
([`admissible_starts`](@ref)).

$(TYPEDFIELDS)
"""
struct QuantizedSeries{Tv <: Integer, Tt <: Integer}
    "grid values ``q_n = A_n \\cdot 10^{\\mathrm{digits}}``"
    values::Vector{Tv}
    "observation times, strictly increasing"
    times::Vector{Tt}
    "sorted, disjoint gap intervals `[start, stop)` inside the observation span"
    gaps::Vector{Tuple{Tt, Tt}}
    "kind of each gap (see [`GAP_KINDS`](@ref))"
    gap_kinds::Vector{String}
    "source each gap was detected in or declared from (a file name), or empty"
    gap_sources::Vector{String}
    "decimal digits of the grid"
    digits::Int
    "time unit, one of `TIME_UNITS`"
    time_unit::Symbol
    "absolute origin of the time axis when known"
    epoch::Union{Nothing, DateTime}
    "provenance of the series"
    record::PreparationRecord
    "declared sampling step: every sample of the source, observed or not, lies on `times[1] + step·ℤ`; `nothing` when none is declared"
    step::Union{Nothing, Tt}
    "declared observation span `[start, stop)`, the interval over which the source was observed; `nothing` for the default, from the first observation to one time unit after the last"
    span::Union{Nothing, Tuple{Tt, Tt}}

    function QuantizedSeries{Tv, Tt}(values::Vector{Tv}, times::Vector{Tt},
            gaps::Vector{Tuple{Tt, Tt}}, gap_kinds::Vector{String},
            gap_sources::Vector{String}, digits::Integer, time_unit::Symbol,
            epoch::Union{Nothing, DateTime}, record::PreparationRecord) where {
            Tv <: Integer, Tt <: Integer}
        return QuantizedSeries{Tv, Tt}(values, times, gaps, gap_kinds, gap_sources, digits,
            time_unit, epoch, record, nothing, nothing)
    end

    function QuantizedSeries{Tv, Tt}(values::Vector{Tv}, times::Vector{Tt},
            gaps::Vector{Tuple{Tt, Tt}}, gap_kinds::Vector{String},
            gap_sources::Vector{String}, digits::Integer, time_unit::Symbol,
            epoch::Union{Nothing, DateTime}, record::PreparationRecord,
            step::Union{Nothing, Tt}, span::Union{Nothing, Tuple{Tt, Tt}}) where {
            Tv <: Integer, Tt <: Integer}
        length(values) == length(times) || throw(DimensionMismatch(
            "values ($(length(values))) and times ($(length(times))) differ in length",
        ))
        isempty(values) && throw(ArgumentError("a series needs at least one observation"))
        # Bool + Bool is an Int: the kernels need targets of the value type
        (Tv === Bool || Tt === Bool) && throw(ArgumentError(
            "values and times must be integers other than Bool, got $Tv values and $Tt times",
        ))
        time_unit in TIME_UNITS ||
            throw(ArgumentError("time_unit must be one of $(TIME_UNITS), got :$time_unit"))
        for i in 2:length(times)
            times[i] > times[i - 1] || throw(ArgumentError(
                "times must be strictly increasing; violated at index $i " *
                "(t[$(i - 1)] = $(times[i - 1]), t[$i] = $(times[i]))",
            ))
        end
        # every waiting time t_m - t_n lies within the record, so the record must fit Tt
        Base.Checked.sub_with_overflow(last(times), first(times))[2] &&
            throw(ArgumentError(
                "the record spans $(widen(last(times)) - first(times)) time units, " *
                "beyond typemax($Tt) = $(typemax(Tt))",
            ))
        if step !== nothing
            step >= 1 ||
                throw(ArgumentError("the sampling step must be at least 1, got $step"))
            for i in 2:length(times)
                # within the record, which fits Tt: the spacing cannot wrap
                rem(times[i] - times[i - 1], step) == 0 || throw(ArgumentError(
                    "the spacing between t[$(i - 1)] = $(times[i - 1]) and t[$i] = " *
                    "$(times[i]) is not a multiple of the sampling step $step",
                ))
            end
        end
        if span === nothing
            first_instant, last_instant = first(times), last(times)
        else
            a, b = span
            a <= first(times) || throw(ArgumentError(
                "the observation span [$a, $b) starts after the first observation at $(first(times))",
            ))
            b > last(times) || throw(ArgumentError(
                "the observation span [$a, $b) does not hold the last observation at $(last(times))",
            ))
            Base.Checked.sub_with_overflow(b, a)[2] && throw(ArgumentError(
                "the observation span [$a, $b) spans $(widen(b) - a) time units, " *
                "beyond typemax($Tt) = $(typemax(Tt))",
            ))
            first_instant, last_instant = a, b - one(Tt)
        end
        validate_gaps(gaps, times, first_instant, last_instant)
        length(gap_kinds) == length(gaps) == length(gap_sources) || throw(DimensionMismatch(
            "$(length(gaps)) gaps with $(length(gap_kinds)) kinds and $(length(gap_sources)) sources",
        ))
        foreach(check_gap_kind, gap_kinds)
        return new{Tv, Tt}(values, times, gaps, gap_kinds, gap_sources,
            check_digits(digits), time_unit, epoch, record, step, span)
    end
end

"""
A gap kind is one of `GAP_KINDS` or `unknown`, or several of them joined by `+`
in canonical form: distinct parts, none of them `detected`, in the order of
`GAP_KINDS` reversed with `unknown` last (`session`, `gap`, `hole`, `declared`,
`unknown`), the form the merge of declarations writes. Any other kind is
refused with an `ArgumentError`, which gives the canonical form when there is
one (`"hole+session"` → `"session+hole"`).
"""
function check_gap_kind(kind::AbstractString)
    parts = split(kind, '+')
    all(p -> p in GAP_KINDS || p == "unknown", parts) || throw(ArgumentError(
        "gap kind $(repr(kind)) is not one of $(join(GAP_KINDS, ", ")), unknown (or several joined by +)",
    ))
    length(parts) == 1 && return kind
    order = join((p for p in reverse(GAP_KINDS) if p != "detected"), ", ") * ", unknown"
    "detected" in parts && throw(ArgumentError(
        "gap kind $(repr(kind)) joins \"detected\"; a joined kind holds distinct parts " *
        "other than detected, in the order $order",
    ))
    rank(p) = something(findfirst(==(p), reverse(GAP_KINDS)), length(GAP_KINDS) + 1)
    canonical = sort!(unique(parts); by = rank)
    parts == canonical || throw(ArgumentError(
        "gap kind $(repr(kind)) is not canonical: a joined kind holds distinct parts in " *
        "the order $order; its canonical form is $(repr(join(canonical, '+')))",
    ))
    return kind
end

"""
Canonical form of a gap kind read from a collection: its distinct `+`-joined
parts in the order [`check_gap_kind`](@ref) requires, `detected` dropped from a
joined kind (`"detected+hole"` as `"hole"`, and a join of `detected` alone as
`"declared"`). Versions before 0.10 stored a joined kind as it was declared and
treated every kind but the single `detected` as a declaration, which the
canonical form keeps. A kind with a part that is no kind at all is returned as
it is, for `check_gap_kind` to refuse.
"""
function canonical_kind(kind::AbstractString)
    parts = unique!(String.(split(kind, '+')))
    all(p -> p in GAP_KINDS || p == "unknown", parts) || return String(kind)
    kind == "detected" && return "detected"
    filter!(!=("detected"), parts)
    isempty(parts) && return "declared"
    rank(p) = something(findfirst(==(p), reverse(GAP_KINDS)), length(GAP_KINDS) + 1)
    return join(sort!(parts; by = rank), '+')
end

"""
A whole number other than a `Bool`: an integer, or a real with an integer
value. A float beyond the range in which its type holds every integer
(`maxintfloat`) is none: it may stand for another integer than the one meant.
"""
function is_whole(x)
    (x isa Real && !(x isa Bool) && isinteger(x)) || return false
    return !(x isa AbstractFloat) || abs(x) <= maxintfloat(typeof(x))
end

"""
Sampling step `step` converted to the time type `Tt`. A step that is not a
whole number, or is a `Bool`, is refused with an `ArgumentError`. On a time type of
finite range (`Bool` and the fixed-width integer types) a step outside the
range of `Tt` is refused with an `ArgumentError` before the conversion, as below
1 or as beyond `typemax(Tt)`; on any other (`BigInt`) it is converted directly.
A step below 1 that fits `Tt` is left to the checks of the caller.
"""
function checked_step(::Type{Tt}, step) where {Tt}
    is_whole(step) ||
        throw(ArgumentError("the sampling step must be an integer, got $(repr(step))"))
    Tt <: Union{Bool, Base.BitInteger} || return Tt(step)
    typemin(Tt) <= step <= typemax(Tt) && return Tt(step)
    step >= 1 || throw(ArgumentError("the sampling step must be at least 1, got $step"))
    throw(ArgumentError("the sampling step $step exceeds typemax($Tt) = $(typemax(Tt))"))
end

"""
Interval `(a, b)` converted to the time type `Tt`. An end that is not a whole
number, or is a `Bool`, is refused with an `ArgumentError` that names the
interval as `what`. On a time type of finite range (`Bool` and the fixed-width
integer types) an end outside the range of `Tt` is refused in the same way,
before the conversion; on any other (`BigInt`) the ends are converted directly.
"""
function checked_interval(::Type{Tt}, what::AbstractString, a, b) where {Tt}
    for x in (a, b)
        is_whole(x) || throw(ArgumentError(
            "$what [$a, $b) has the end $(repr(x)), which is not an integer",
        ))
    end
    Tt <: Union{Bool, Base.BitInteger} || return (Tt(a), Tt(b))
    (typemin(Tt) <= a <= typemax(Tt) && typemin(Tt) <= b <= typemax(Tt)) ||
        throw(ArgumentError(
            "$what [$a, $b) reaches outside the range [$(typemin(Tt)), $(typemax(Tt))] " *
            "of the time type $Tt",
        ))
    return (Tt(a), Tt(b))
end

"gaps non-empty, sorted, disjoint, free of observations and inside the span `[first_instant, last_instant]`"
function validate_gaps(gaps::AbstractVector{Tuple{Tt, Tt}}, times::AbstractVector{Tt},
        first_instant::Tt, last_instant::Tt) where {Tt}
    for (k, (a, b)) in enumerate(gaps)
        a < b || throw(ArgumentError("gap $k has start $a >= stop $b"))
        # b > a, so b - 1 cannot wrap
        (a >= first_instant && b - one(Tt) <= last_instant) || throw(ArgumentError(
            "gap $k [$a, $b) lies outside the observation span [$first_instant, $last_instant]",
        ))
        k > 1 && a < gaps[k - 1][2] &&
            throw(ArgumentError("gap $k [$a, $b) overlaps or precedes gap $(k - 1)"))
        i = searchsortedfirst(times, a)
        (i > length(times) || times[i] >= b) || throw(ArgumentError(
            "gap $k [$a, $b) contains the observation at time $(times[i])",
        ))
    end
    return nothing
end

"""
$(TYPEDSIGNATURES)

Series from grid integers and times. `gaps` default to none; their kinds
default to `"declared"` and their sources to empty; every gap lies inside the
observation span. `time_unit` defaults to `:sample`. `step` declares the
sampling step and `span` the observation span `(start, stop)`, both in the time
unit of `times` (see [`QuantizedSeries`](@ref)); `nothing` declares neither.
A step or a span end that is a `Bool`, or lies outside the range of a
fixed-width time type, is refused with an `ArgumentError` before it is
converted.
"""
function QuantizedSeries(
        values::AbstractVector{Tv}, times::AbstractVector{Tt}, digits::Integer;
        gaps::AbstractVector{Tuple{Tt, Tt}} = Tuple{Tt, Tt}[],
        gap_kinds::AbstractVector{<:AbstractString} = fill("declared", length(gaps)),
        gap_sources::AbstractVector{<:AbstractString} = fill("", length(gaps)),
        time_unit::Symbol = :sample, epoch::Union{Nothing, DateTime} = nothing,
        record::PreparationRecord = PreparationRecord(),
        step::Union{Nothing, Integer} = nothing,
        span::Union{Nothing, Tuple{Integer, Integer}} = nothing) where {
        Tv <: Integer, Tt <: Integer}
    return QuantizedSeries{Tv, Tt}(Vector{Tv}(values), Vector{Tt}(times),
        Vector{Tuple{Tt, Tt}}(gaps), Vector{String}(gap_kinds), Vector{String}(gap_sources),
        digits, time_unit, epoch, record, step === nothing ? nothing :
                                          checked_step(Tt, step),
        span === nothing ? nothing :
        checked_interval(Tt, "the observation span", span[1], span[2]))
end

"""
$(TYPEDSIGNATURES)

Series from raw real values that may contain `missing`. Missing entries are
removed from the observation set but keep their time position: with the default
sample-index axis the first observation gets time 1 and every later observation
keeps its original offset, so missing samples count as elapsed time. Runs of
missing samples inside the record become gaps (`cadence = 1`, or the declared
`step`); with explicit `times` and no declared step no gaps are detected unless
`cadence` is given, and with a declared step, which states a sampled source,
the cadence defaults to it. `step` and `span` declare the sampling step and the observation span (see
[`QuantizedSeries`](@ref)); detection measures the silences of the span on the
lattice of the step ([`detect_gaps`](@ref)); a step or a span end that is a
`Bool` or lies outside the range of `Int64`, the time type, and an observed time
outside `Int64`, are refused with an `ArgumentError`. Detected gaps have the kind
`"detected"` and the base name of the record's source as their source. Values
are quantised with [`quantize`](@ref) and narrowed to `Int32` when possible
(`narrow`).
"""
function QuantizedSeries(x::AbstractVector{<:Union{Missing, Real}}, digits::Integer;
        times::Union{Nothing, AbstractVector{<:Integer}} = nothing,
        step::Union{Nothing, Integer} = nothing,
        span::Union{Nothing, Tuple{Integer, Integer}} = nothing,
        cadence::Union{Nothing, Integer} = step !== nothing ? step :
                                           times === nothing ? 1 : nothing,
        time_unit::Symbol = :sample, epoch::Union{Nothing, DateTime} = nothing,
        record::PreparationRecord = PreparationRecord(), narrow::Bool = true)
    observed = findall(!ismissing, x)
    isempty(observed) && throw(ArgumentError("the series has no non-missing value"))
    if times === nothing
        t = Vector{Int64}(observed)
        t .-= t[1] - 1
    else
        length(times) == length(x) ||
            throw(DimensionMismatch("times ($(length(times))) and values ($(length(x))) differ in length"))
        t_observed = times[observed]
        any(x_t -> x_t isa Bool, t_observed) && throw(ArgumentError(
            "times must be integers other than Bool, got Bool times",
        ))
        for x_t in t_observed
            typemin(Int64) <= x_t <= typemax(Int64) || throw(ArgumentError(
                "the time $x_t lies outside Int64, the time type of the series",
            ))
        end
        t = Vector{Int64}(t_observed)
    end
    q64 = quantize(collect(skipmissing(x)), digits)
    q = narrow ? narrow_integer(q64) : q64
    step64 = step === nothing ? nothing : checked_step(Int64, step)
    span64 = span === nothing ? nothing :
             checked_interval(Int64, "the observation span", span[1], span[2])
    gaps = cadence === nothing ? Tuple{Int64, Int64}[] :
           detect_gaps(t, cadence; step = step64, span = span64)
    parameters = Dict{String, Any}("digits" => Int(digits), "cadence" => cadence,
        "narrow" => narrow)
    step64 === nothing || (parameters["step"] = step64)
    span64 === nothing || (parameters["span"] = [span64[1], span64[2]])
    record = with_step(record, :quantize, parameters,
        Dict{String, Any}("n_rows" => length(x), "n_observed" => length(observed),
            "n_missing" => length(x) - length(observed), "n_gaps" => length(gaps),
            "value_type" => string(eltype(q))))
    return QuantizedSeries(
        q, t, digits; gaps = gaps, gap_kinds = fill("detected", length(gaps)),
        gap_sources = fill(basename(record.source), length(gaps)), time_unit = time_unit,
        epoch = epoch, record = record, step = step64, span = span64)
end

Base.length(s::QuantizedSeries) = length(s.values)

"""
$(TYPEDSIGNATURES)

Two series are equal when they hold the same observations and declarations:
values, times, gaps with their kinds and sources, digits, time unit, epoch,
declared sampling step and declared observation span. Integers are compared by
value, so that two series with different value or time types can be equal. The
preparation record is provenance and takes no part in the comparison: compare
`a.record == b.record` for it. `hash` follows the same fields.
"""
function Base.:(==)(a::QuantizedSeries, b::QuantizedSeries)
    return a.digits == b.digits && a.time_unit === b.time_unit && a.epoch == b.epoch &&
           a.step == b.step && a.span == b.span && a.values == b.values &&
           a.times == b.times && a.gaps == b.gaps && a.gap_kinds == b.gap_kinds &&
           a.gap_sources == b.gap_sources
end
function Base.hash(s::QuantizedSeries, h::UInt)
    return hash(
        (s.values, s.times, s.gaps, s.gap_kinds, s.gap_sources, s.digits, s.time_unit,
            s.epoch, s.step, s.span),
        h)
end

"""
$(TYPEDSIGNATURES)

Elapsed time between the first and the last observation, in the time unit of
`s`.
"""
duration(s::QuantizedSeries) = last(s.times) - first(s.times)

function Base.show(io::IO, s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    print(io, "QuantizedSeries{", Tv, ",", Tt, "}(", length(s), " observations, digits = ",
        s.digits, ", unit = :", s.time_unit, ", duration = ", duration(s), ", gaps = ",
        length(s.gaps))
    step, span = s.step, s.span
    step === nothing || print(io, ", step = ", step)
    span === nothing || print(io, ", span = [", span[1], ", ", span[2], ")")
    print(io, ")")
end
