# Data gaps: detection, declaration with kinds, the structure of the record
# between them, and the post-hoc classification of waiting times. Gaps never
# change a waiting time; they qualify it.

"observed passage with no gap between the index and its passage"
const CLASS_EXACT = 0x01
"observed passage with at least one gap between the index and its passage"
const CLASS_GAP_CROSSING = 0x02
"no passage observed before the end of the record"
const CLASS_RIGHT_CENSORED = 0x03

"""
$(TYPEDSIGNATURES)

Gaps of a strictly increasing time vector under a cadence rule: every pair of
consecutive observations further apart than `cadence` encloses the gap
`[t_k + 1, t_{k+1})`. For a regular series `cadence = 1` marks every missing
sample; for irregular timestamps a larger `cadence` acts as a threshold.
`cadence` is in the unit of `times`; the gaps are returned as `(start, stop)`
pairs in that unit, each the half-open interval `[start, stop)`.
"""
function detect_gaps(times::AbstractVector{Tt}, cadence::Integer) where {Tt <: Integer}
    cadence >= 1 || throw(ArgumentError("cadence must be at least 1, got $cadence"))
    gaps = Tuple{Tt, Tt}[]
    for k in 2:length(times)
        # a spacing beyond typemax(Tt) wraps around; it is wider than any cadence
        spacing, wrapped = Base.Checked.sub_with_overflow(times[k], times[k - 1])
        if wrapped || spacing > cadence
            push!(gaps, (times[k - 1] + one(Tt), times[k]))
        end
    end
    return gaps
end
detect_gaps(s::QuantizedSeries, cadence::Integer) = detect_gaps(s.times, cadence)

"one gap with its provenance while gap lists are merged"
const GapEntry{Tt} = NamedTuple{
    (:start, :stop, :kind, :source), Tuple{Tt, Tt, String, String}}

"precedence of the gap kinds when overlapping declarations are joined, most specific first"
const KIND_PRECEDENCE = reverse(GAP_KINDS)

function join_kinds(a::AbstractString, b::AbstractString)
    parts = unique!(String.(vcat(split(a, '+'), split(b, '+'))))
    length(parts) > 1 && filter!(!=("unknown"), parts)
    rank(p) = something(findfirst(==(p), KIND_PRECEDENCE), length(KIND_PRECEDENCE) + 1)
    return join(sort!(parts; by = rank), '+')
end

function join_sources(a::AbstractString, b::AbstractString)
    return join(unique!(filter!(!isempty, String.(vcat(split(a, ';'), split(b, ';'))))), ';')
end

"""
$(TYPEDSIGNATURES)

Merge gap entries into a sorted, disjoint list. Declared entries (every kind
but `"detected"`) that overlap, or touch with the same kind, are merged; when
their kinds differ the kinds are joined (`"session+hole"`), whereas touching
entries of different kinds stay separate gaps. A detected entry (a gap found
from the spacing of the time stamps) that overlaps declared gaps is absorbed
into them: the first extends to its start, the last to its stop, and the
space between consecutive ones inside it is given to the earlier; declared
gaps of one kind that touch after this are merged, so the result does not
change when it is merged again. Detected entries overlapping no declaration
remain detected gaps.
"""
function merge_gaps(entries::AbstractVector{GapEntry{Tt}}) where {Tt}
    declared = sort!(filter(e -> e.kind != "detected", entries); by = e -> (
        e.start, e.stop))
    detected = sort!(filter(e -> e.kind == "detected", entries); by = e -> (
        e.start, e.stop))
    merged = GapEntry{Tt}[]
    for e in declared
        if !isempty(merged) &&
           (e.start < merged[end].stop ||
            (e.start == merged[end].stop && e.kind == merged[end].kind))
            g = merged[end]
            merged[end] = (start = g.start, stop = max(g.stop, e.stop),
                kind = g.kind == e.kind ? g.kind : join_kinds(g.kind, e.kind),
                source = join_sources(g.source, e.source))
        else
            push!(merged, e)
        end
    end
    spans = GapEntry{Tt}[]
    for e in detected
        if !isempty(spans) && e.start <= spans[end].stop
            g = spans[end]
            spans[end] = (start = g.start, stop = max(g.stop, e.stop), kind = g.kind,
                source = join_sources(g.source, e.source))
        else
            push!(spans, e)
        end
    end
    # The declared gaps are extended in place: the last one that absorbed a detected
    # gap can still overlap the next detected gap, which it then absorbs as well.
    out = GapEntry{Tt}[]
    i = 1
    for d in spans
        while i <= length(merged) && merged[i].stop <= d.start
            i += 1
        end
        j = i
        while j <= length(merged) && merged[j].start < d.stop
            j += 1
        end
        if j == i
            push!(out, d)
            continue
        end
        for m in i:(j - 1)
            g = merged[m]
            start = m == i ? min(g.start, d.start) : g.start
            stop = m == j - 1 ? max(g.stop, d.stop) : merged[m + 1].start
            merged[m] = (start = start, stop = stop, kind = g.kind, source = g.source)
        end
        i = j - 1
    end
    append!(out, merged)
    sort!(out; by = e -> (e.start, e.stop))
    # absorbing a detected gap can leave declared gaps of one kind touching
    joined = GapEntry{Tt}[]
    for e in out
        if !isempty(joined) && e.kind == joined[end].kind && e.start <= joined[end].stop
            g = joined[end]
            joined[end] = (start = g.start, stop = max(g.stop, e.stop), kind = g.kind,
                source = join_sources(g.source, e.source))
        else
            push!(joined, e)
        end
    end
    return joined
end

"entries of the gap list of `s`"
function gap_entries(s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    return GapEntry{Tt}[(start = a, stop = b, kind = k, source = src)
                        for ((a, b), k, src) in zip(s.gaps, s.gap_kinds, s.gap_sources)]
end

"""
$(TYPEDSIGNATURES)

Copy of the series with `intervals` `[start, stop)` merged into its gap list
(declared gaps from schedules, session boundaries, producer gap tables or
quality logs). `intervals` holds `(start, stop)` pairs in the time unit of `s`,
which take `kind` and `source`, or named tuples `(start, stop, kind, source)`.
Kinds are those of [`GAP_KINDS`](@ref) other than `"detected"`; overlapping
intervals are merged as described in [`merge_gaps`](@ref). An interval
containing an observation or reaching outside the record is rejected. The
series' record gains a `declare_gaps` step; the argument is unchanged.
"""
function declare_gaps(s::QuantizedSeries{Tv, Tt}, intervals::AbstractVector;
        kind::AbstractString = "declared", source::AbstractString = "") where {Tv, Tt}
    new = GapEntry{Tt}[]
    for iv in intervals
        entry = iv isa NamedTuple ?
                (start = Tt(iv.start), stop = Tt(iv.stop),
            kind = String(get(iv, :kind, kind)), source = String(get(iv, :source, source))) :
                (start = Tt(iv[1]), stop = Tt(iv[2]),
            kind = String(kind), source = String(source))
        check_gap_kind(entry.kind)
        entry.kind == "detected" &&
            throw(ArgumentError("declared gaps cannot have the kind \"detected\""))
        entry.start < entry.stop ||
            throw(ArgumentError("declared gap [$(entry.start), $(entry.stop)) is empty"))
        push!(new, entry)
    end
    out = merge_gaps(vcat(gap_entries(s), new))
    kinds = sort!(unique(e.kind for e in new))
    record = with_step(s.record, :declare_gaps,
        Dict{String, Any}("n_intervals" => length(intervals), "kinds" => kinds),
        Dict{String, Any}("n_gaps" => length(out)))
    return QuantizedSeries(
        s.values, s.times, s.digits; gaps = [(e.start, e.stop) for e in out],
        gap_kinds = [e.kind for e in out], gap_sources = [e.source for e in out],
        time_unit = s.time_unit, epoch = s.epoch, record = record)
end

"""
$(TYPEDSIGNATURES)

Gaps of the series as named tuples `(start, stop, length, kind, source)`,
longest first; `start`, `stop` and `length` are in the time unit of `s`.
"""
function gap_table(s::QuantizedSeries)
    rows = [(start = a, stop = b, length = b - a, kind = k, source = src)
            for ((a, b), k, src) in zip(s.gaps, s.gap_kinds, s.gap_sources)]
    return sort!(rows; by = r -> r.length, rev = true)
end

# --- record structure ----------------------------------------------------------

"""
$(TYPEDSIGNATURES)

Sampling step of the time axis: the greatest common divisor of the
differences between consecutive observation times (1 for a single
observation). On a regular grid with gaps it is the cadence of the grid.
"""
function sampling_step(s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    length(s) == 1 && return one(Tt)
    step = zero(Tt)
    @inbounds for n in 2:length(s)
        step = gcd(step, s.times[n] - s.times[n - 1])
        step == 1 && break
    end
    return step
end

"""
$(TYPEDSIGNATURES)

Number of positions of the sampling grid from the first to the last
observation, ``N = (t_N - t_1)/\\Delta + 1`` with ``\\Delta`` the
[`sampling_step`](@ref); on a unit-cadence axis ``N = t_N - t_1 + 1``, the
elapsed length of the record. A record of more than `typemax(Int64)` positions
is refused: an `OverflowError`, or an `InexactError` from a time type wider than
`Int64`.
"""
function record_length(s::QuantizedSeries)
    Base.checked_add(Int((last(s.times) - first(s.times)) ÷ sampling_step(s)), 1)
end

"""
$(TYPEDSIGNATURES)

Observed positions of the sampling grid: a `BitVector` of length
[`record_length`](@ref) that is `true` where an observation lies. Records
longer than `max_length` positions (an irregular or finely resolved time
axis) are refused.
"""
function observed_mask(s::QuantizedSeries; max_length::Integer = 10^9)
    N = record_length(s)
    N <= max_length || throw(ArgumentError(
        "the record spans $N grid positions (sampling step $(sampling_step(s))), more than max_length = $max_length",
    ))
    Δ = sampling_step(s)
    mask = falses(N)
    t1 = first(s.times)
    @inbounds for t in s.times
        mask[Int((t - t1) ÷ Δ) + 1] = true
    end
    return mask
end

"""
$(TYPEDSIGNATURES)

Maximal runs of observations not separated by a gap of any kind, as named
tuples `(first, last, kind_before, kind_after)`: indices of the first and last
observation of the run, and the kinds of the gaps that bound it (empty at the
ends of the record).
"""
function segment_runs(s::QuantizedSeries)
    runs = NamedTuple{(:first, :last, :kind_before, :kind_after),
        Tuple{Int, Int, String, String}}[]
    times, gaps = s.times, s.gaps
    g = 1
    first_index = 1
    kind_before = ""
    for n in 1:(length(s) - 1)
        while g <= length(gaps) && gaps[g][1] <= times[n]
            g += 1
        end
        (g <= length(gaps) && gaps[g][1] < times[n + 1]) || continue
        h = g
        while h < length(gaps) && gaps[h + 1][1] < times[n + 1]
            h += 1
        end
        push!(runs, (first = first_index, last = n, kind_before = kind_before,
            kind_after = s.gap_kinds[g]))
        first_index = n + 1
        kind_before = s.gap_kinds[h]
        g = h + 1
    end
    push!(runs, (first = first_index, last = length(s), kind_before = kind_before,
        kind_after = ""))
    return runs
end

"""
$(TYPEDSIGNATURES)

Lengths, in observations, of the maximal runs of observations not separated
by a gap of any kind, in record order; they sum to `length(s)`. The erosion
weight of a lag of `k` observations is ``w(k) = \\sum_s (L_s - k)_+``.
"""
segment_lengths(s::QuantizedSeries) = [r.last - r.first + 1 for r in segment_runs(s)]

"""
$(TYPEDSIGNATURES)

The segments of the series as named tuples `(start, stop, length, kind_before,
kind_after)`: `[start, stop)` from the first observation of the run to one
time unit after its last, the number of observations, and the kinds of the
bounding gaps (empty at the ends of the record). A run ending at
`typemax(Int64)`, whose stop does not fit, raises an `OverflowError`.
"""
function segment_table(s::QuantizedSeries)
    return [(start = s.times[r.first], stop = Base.checked_add(s.times[r.last], 1),
                length = r.last - r.first + 1, kind_before = r.kind_before,
                kind_after = r.kind_after) for r in segment_runs(s)]
end

"""
first grid point of each gap that hides one: for every gap `[a, b)` of `s`, the first point
`p` of the sampling grid `t_1 + Δℤ` (`Δ = sampling_step(s)`) with `a ≤ p`, kept when `p < b`.
Returns `(starts, firsts)`, the start `a` and the point `p` of every gap that hides a grid
point, both increasing.
"""
function hidden_starts(s::QuantizedSeries{Tv, Tt}, Δ::Tt = sampling_step(s)) where {Tv, Tt}
    starts = Tt[]
    firsts = Tt[]
    isempty(s.gaps) && return starts, firsts
    t₁ = first(s.times)
    for (a, b) in s.gaps
        # a - t₁ and b - a lie within the record, which fits Tt
        r = (a - t₁) % Δ
        inc = r == 0 ? zero(Tt) : Δ - r
        if inc < b - a
            push!(starts, a)
            push!(firsts, a + inc)   # below b ≤ t_N, so it cannot overflow
        end
    end
    return starts, firsts
end

"""
$(TYPEDSIGNATURES)

Classify the waiting times `τ` of `s` (sentinel `0` for no observed passage)
against its gap list. Unobserved samples are taken to lie on the sampling grid
``t_1 + \\Delta\\mathbb{Z}``, ``\\Delta`` the [`sampling_step`](@ref): a gap
hides the grid points it contains, and a gap that holds no grid point hides
nothing and does not qualify a wait. Returns `(class, lower, upper)` with
`class` one of `CLASS_EXACT`, `CLASS_GAP_CROSSING`, `CLASS_RIGHT_CENSORED` and
bounds on the true waiting time ``T \\in (\\mathrm{lower}, \\mathrm{upper}]``:
the wait exceeds `lower`, and on the grid its earliest possible value is
`lower + Δ`. A wait is gap-crossing when a grid point hidden by a gap lies
between `t_n` and its observed passage; its lower bound is the first hidden
grid point after `t_n`, minus `t_n`, minus `Δ`, and its upper bound `τ[n]`. For
an exact wait both bounds equal `τ[n]`. A right-censored index (no observed
passage) has the upper bound `typemax` and the lower bound of a gap-crossing
wait when a gap hiding a grid point follows `t_n`, `t_N - t_n` without one.
These bound the true wait including the passages a gap may hide (the `:exact`
convention); in `:elapsed` mode an index without an observed passage is
censored at `t_N - t_n` (see [`WaitingTimeDistribution`](@ref)). Index `N` is
never a candidate and is reported as right-censored with both bounds zero.
`class` is a `Vector{UInt8}`; `lower` and `upper` are in the time unit of `s`,
with the element type of `s.times`.
"""
function classify(τ::AbstractVector{Tt}, s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    N = length(s)
    length(τ) == N || throw(DimensionMismatch("τ has length $(length(τ)), series has $N"))
    times = s.times
    Δ = sampling_step(s)
    starts, firsts = hidden_starts(s, Δ)
    class = Vector{UInt8}(undef, N)
    lower = Vector{Tt}(undef, N)
    upper = Vector{Tt}(undef, N)
    @inbounds for n in 1:(N - 1)
        t_n = times[n]
        # first gap after t_n that hides a grid point; a gap holds no observation, so
        # starting after t_n is lying after it
        g = searchsortedfirst(starts, t_n + one(Tt))
        has_gap = g <= length(starts)
        p = has_gap ? firsts[g] : zero(Tt)
        if τ[n] == 0
            class[n] = CLASS_RIGHT_CENSORED
            lower[n] = has_gap ? (p - t_n) - Δ : times[N] - t_n
            upper[n] = typemax(Tt)
        elseif has_gap && p - t_n < τ[n]   # p - t_n lies within the record
            class[n] = CLASS_GAP_CROSSING
            lower[n] = (p - t_n) - Δ
            upper[n] = τ[n]
        else
            class[n] = CLASS_EXACT
            lower[n] = τ[n]
            upper[n] = τ[n]
        end
    end
    class[N] = CLASS_RIGHT_CENSORED
    lower[N] = zero(Tt)
    upper[N] = zero(Tt)
    return class, lower, upper
end

"""
$(TYPEDSIGNATURES)

Counts of the classes over the candidate indices `1:N-1`, as the named tuple
`(n_candidates, n_exact, n_gap_crossing, n_right_censored)`.
"""
function class_totals(class::AbstractVector{UInt8})
    N = length(class)
    n_exact = n_gap = n_cens = 0
    @inbounds for n in 1:(N - 1)
        c = class[n]
        n_exact += c == CLASS_EXACT
        n_gap += c == CLASS_GAP_CROSSING
        n_cens += c == CLASS_RIGHT_CENSORED
    end
    return (n_candidates = N - 1, n_exact = n_exact, n_gap_crossing = n_gap,
        n_right_censored = n_cens)
end

"""
    class_counts(c::Collection, δ)

Per-class counts of the partition at `δ` of a collection; the method is
defined with the read side of collections ([`Collection`](@ref)).
"""
function class_counts end
