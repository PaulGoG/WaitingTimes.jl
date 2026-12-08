# Data gaps: detection, declaration with kinds, the structure of the record
# between them, and the post-hoc classification of waiting times. Gaps never
# change a waiting time; they qualify it.

"observed passage with no gap between the index and its passage"
const CLASS_EXACT = 0x01
"observed passage with at least one gap between the index and its passage"
const CLASS_GAP_CROSSING = 0x02
"no passage observed before the end of the record"
const CLASS_RIGHT_CENSORED = 0x03

# --- the sampling lattice --------------------------------------------------------

"step of the lattice the bounds use: the declared sampling step, else one time unit"
function bound_step(s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    step = s.step
    return step === nothing ? one(Tt) : step
end

"first and last instants of the observation span of `s`"
function span_instants(s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    span = s.span
    span === nothing && return (first(s.times), last(s.times))
    return (span[1], span[2] - one(Tt))
end

"""
Distance from `x` up to the first instant of `t1 + Δℤ` at or after it. Only
non-negative differences are formed, so that an unsigned time type does not
wrap.
"""
function lattice_offset(x::T, t1::T, Δ::T) where {T <: Integer}
    x <= t1 && return mod(t1 - x, Δ)
    r = mod(x - t1, Δ)
    return r == 0 ? r : Δ - r
end

"first instant of `t1 + Δℤ` in the gap `[a, b)`, or `nothing` when the gap hides none"
function first_hidden_instant(a::Tt, b::Tt, t1::Tt, Δ::Tt) where {Tt <: Integer}
    r = lattice_offset(a, t1, Δ)
    return b - a > r ? a + r : nothing
end

"last instant of `t1 + Δℤ` at or before `last`; non-negative differences only"
function last_lattice_instant(last::Tt, t1::Tt, Δ::Tt) where {Tt <: Integer}
    last >= t1 && return last - mod(last - t1, Δ)
    r = mod(t1 - last, Δ)
    return r == 0 ? last : last - (Δ - r)
end

"number of instants of `t1 + Δℤ` in `[x, y]`, zero when `y < x`"
function lattice_count(x::T, y::T, t1::T, Δ::T) where {T <: Integer}
    y < x && return zero(T)
    r = lattice_offset(x, t1, Δ)
    y - x < r && return zero(T)
    return (y - x - r) ÷ Δ + one(T)
end

# --- detection -----------------------------------------------------------------

"""
Sorted union of the intervals `declared` (pairs or named tuples) as disjoint
`(start, stop)` pairs of the time type `Tt`; an interval reaching outside the
range of `Tt` is refused with an `ArgumentError`.
"""
function declared_union(::Type{Tt}, declared) where {Tt}
    intervals = Tuple{Tt, Tt}[]
    for iv in declared
        a, b = iv isa NamedTuple ?
               checked_interval(Tt, "declared interval", iv.start, iv.stop) :
               checked_interval(Tt, "declared interval", iv[1], iv[2])
        a < b && push!(intervals, (a, b))
    end
    sort!(intervals)
    union = Tuple{Tt, Tt}[]
    for (a, b) in intervals
        if !isempty(union) && a <= union[end][2]
            union[end] = (union[end][1], max(union[end][2], b))
        else
            push!(union, (a, b))
        end
    end
    return union
end

"""
Detection in the region `[lo, hi)` between two anchors. The maximal parts of
the region outside the sorted, disjoint `cover` that hold an instant of the
lattice `t1 + Δℤ` are grouped into silences: a part of the cover that hides a
lattice instant of the region ends the current silence, one that hides none
does not. The parts of a silence are appended to `gaps`, in increasing order,
when the silence holds at least `needed` lattice instants. `cover` is searched
from index `j`; returns the index from which the next region searches it.
Counts are taken in the widened time type, so that a region wider than
`typemax(Tt)` is counted exactly.
"""
function detect_in_region!(gaps::Vector{Tuple{Tt, Tt}}, pieces::Vector{Tuple{Tt, Tt}},
        lo::Tt, hi::Tt, cover::Vector{Tuple{Tt, Tt}}, j::Int, t1::Tt, Δ::Tt,
        needed::Integer) where {Tt}
    while j <= length(cover) && cover[j][2] <= lo
        j += 1
    end
    lo < hi || return j
    W = widen(Tt)
    empty!(pieces)
    n_lattice = zero(W)   # lattice instants of the current silence
    cursor = lo
    k = j
    while cursor < hi
        if k <= length(cover) && cover[k][1] < hi
            cs, ce = cover[k]
            if cs > cursor
                c = lattice_count(W(cursor), W(cs) - one(W), W(t1), W(Δ))
                if c > 0
                    push!(pieces, (cursor, cs))
                    n_lattice += c
                end
            end
            # instants hidden inside the region; cover[k] ends after lo and starts before hi
            hidden = lattice_count(W(max(cs, lo)), W(min(ce, hi)) - one(W), W(t1), W(Δ))
            if hidden > 0
                n_lattice >= needed && append!(gaps, pieces)
                empty!(pieces)
                n_lattice = zero(W)
            end
            ce > cursor && (cursor = ce)
            k += 1
        else
            c = lattice_count(W(cursor), W(hi) - one(W), W(t1), W(Δ))
            if c > 0
                push!(pieces, (cursor, hi))
                n_lattice += c
            end
            cursor = hi
        end
    end
    n_lattice >= needed && append!(gaps, pieces)
    return j
end

"""
$(TYPEDSIGNATURES)

Gaps of a strictly increasing time vector under a cadence rule, measured
outside the `declared` intervals. Without keywords every pair of consecutive
observations further apart than `cadence` encloses the gap
`[t_k + 1, t_{k+1})`: for a regular series `cadence = 1` marks every missing
sample; for irregular timestamps a larger `cadence` acts as a threshold.

In general the samples lie on the lattice ``t_1 + Δ\\mathbb{Z}`` of the
sampling `step` ``Δ`` (every time unit without one, ``Δ = 1``), and an
observation `span` `(a, b)`, the half-open interval `[a, b)`, adds the regions
before the first and after the last observation (there are none without it).
The anchors ``x_0 = a - 1``, ``x_i = t_i`` and ``x_{N+1} = b`` divide the span
into the regions ``[x_i + 1, x_{i+1})``. A silence is a maximal run of
consecutive lattice instants of the span that hold no observation and lie in no
declared interval; it ends at an observation, at a lattice instant hidden by a
declared interval, or at an end of the span, so that a declared interval hiding
no lattice instant does not end it. A silence of ``u`` instants is unobserved
when the spacing ``Δ(u + 1)`` of its two ends exceeds `cadence`, that is
``u \\ge \\lfloor \\mathrm{cadence}/Δ \\rfloor``; every maximal part of its
region outside the declared intervals that holds one of its instants is then a
gap. The declared intervals themselves are never returned and keep their
extent. `declared` holds `(start, stop)` pairs or named tuples with
`start` and `stop`, which may overlap. `cadence` and `step` are in the unit of
`times`, `cadence` at least 1 and at least the step. The gaps are returned
sorted, as `(start, stop)` pairs in that unit, each the half-open interval
`[start, stop)`. `Bool` times, times that do not strictly increase, a spacing
of consecutive times that is not a multiple of a declared `step`, a step or a
span end outside the range of the time type, an empty span, and a declared
interval end that is not a whole number or lies outside that range, are refused
with an `ArgumentError`; `step`, `span` and `declared` are validated also when
`times` is empty.
"""
function detect_gaps(times::AbstractVector{Tt}, cadence::Integer; declared = (),
        step::Union{Nothing, Integer} = nothing,
        span::Union{Nothing, Tuple{Integer, Integer}} = nothing) where {Tt <: Integer}
    Tt === Bool &&
        throw(ArgumentError("times must be integers other than Bool, got Bool times"))
    cadence >= 1 || throw(ArgumentError("cadence must be at least 1, got $cadence"))
    Δ = one(Tt)
    if step !== nothing
        step >= 1 ||
            throw(ArgumentError("the sampling step must be at least 1, got $step"))
        cadence >= step || throw(ArgumentError(
            "cadence $cadence is below the sampling step $step",
        ))
        Δ = checked_step(Tt, step)
    end
    # the declarations are validated before the times, also for an empty time vector
    span_t = span === nothing ? nothing :
             checked_interval(Tt, "the observation span", span[1], span[2])
    span_t === nothing || span_t[1] < span_t[2] ||
        throw(ArgumentError(
            "the observation span [$(span_t[1]), $(span_t[2])) is empty",
        ))
    cover = declared_union(Tt, declared)
    gaps = Tuple{Tt, Tt}[]
    isempty(times) && return gaps
    for k in 2:length(times)
        times[k] > times[k - 1] || throw(ArgumentError(
            "times must be strictly increasing; violated at index $k " *
            "(t[$(k - 1)] = $(times[k - 1]), t[$k] = $(times[k]))",
        ))
        # in the widened type, so that the spacing cannot wrap
        step === nothing || rem(widen(times[k]) - times[k - 1], Δ) == 0 ||
            throw(ArgumentError(
                "the spacing between t[$(k - 1)] = $(times[k - 1]) and t[$k] = " *
                "$(times[k]) is not a multiple of the sampling step $step",
            ))
    end
    t1, tN = first(times), last(times)
    if span_t !== nothing
        (span_t[1] <= t1 && span_t[2] > tN) || throw(ArgumentError(
            "the observation span [$(span_t[1]), $(span_t[2])) does not hold the observations [$t1, $tN]",
        ))
    end
    # Δ(|U| + 1) > cadence ⟺ |U| ≥ fld(cadence, Δ), for positive integers
    needed = fld(cadence, Δ)
    pieces = Tuple{Tt, Tt}[]
    j = 1
    span_t === nothing ||
        (j = detect_in_region!(gaps, pieces, span_t[1], t1, cover, j, t1, Δ, needed))
    for k in 2:length(times)
        # times[k - 1] < times[k], so times[k - 1] + 1 cannot wrap; the width of the
        # region may exceed typemax(Tt) and is counted in the widened type
        j = detect_in_region!(gaps, pieces, times[k - 1] + one(Tt), times[k], cover, j,
            t1, Δ, needed)
    end
    span_t === nothing ||
        detect_in_region!(gaps, pieces, tN + one(Tt), span_t[2], cover, j, t1, Δ, needed)
    return gaps
end

"""
$(TYPEDSIGNATURES)

Gaps of the series `s` under `cadence`, measured on its sampling lattice and
observation span outside its gaps of every kind but `"detected"`, which act as
the declared intervals of the silences defined in the method on a time vector.
"""
function detect_gaps(s::QuantizedSeries, cadence::Integer)
    declared = [g for (g, k) in zip(s.gaps, s.gap_kinds) if k != "detected"]
    return detect_gaps(s.times, cadence; declared, step = s.step, span = s.span)
end

"one gap with its provenance while gap lists are merged"
const GapEntry{Tt} = NamedTuple{
    (:start, :stop, :kind, :source), Tuple{Tt, Tt, String, String}}

"precedence of the gap kinds when declarations are joined, most specific first; `unknown` and any other part sort after them"
const KIND_PRECEDENCE = reverse(GAP_KINDS)

"union of the `+`-separated parts of two kinds, in the order of `KIND_PRECEDENCE`, `unknown` last"
function join_kinds(a::AbstractString, b::AbstractString)
    parts = unique!(String.(vcat(split(a, '+'), split(b, '+'))))
    rank(p) = something(findfirst(==(p), KIND_PRECEDENCE), length(KIND_PRECEDENCE) + 1)
    return join(sort!(parts; by = rank), '+')
end

"sorted distinct non-empty `;`-separated parts of the two sources, joined by `;`"
function join_sources(a::AbstractString, b::AbstractString)
    parts = filter!(!isempty, String.(vcat(split(a, ';'), split(b, ';'))))
    return join(sort!(unique!(parts)), ';')
end

"""
$(TYPEDSIGNATURES)

Merge gap entries into a sorted, disjoint list. A kind is read as the set of
its `+`-separated parts. Declared entries (every kind but `"detected"`) are
authoritative: two of them merge when they overlap, or when they touch (the
`stop` of one is the `start` of the other) and their sets of kinds intersect;
touching entries without a common kind stay separate gaps. The merged entry
spans both, its kind is the union of the two sets written in the order of
[`GAP_KINDS`](@ref) reversed with `"unknown"` last (`"session+hole"`), and its
source is the union of the two sources. Merging is repeated until no two
declared entries can merge. Detected entries (gaps inferred from the silence of
the record) that overlap or touch one another are merged, their sources joined.
A detected entry is then cut around the declared entries it overlaps: its
remaining non-empty parts stay detected entries with its source, and no
declared entry changes its start or stop. An entry that merges with nothing
keeps its source as given. The source of two merged entries is the sorted list
of the distinct non-empty `;`-separated parts of both sources joined by `;`
(`"q;p"` and `"q"` give `"p;q"`), empty when there are none; a source label
should therefore not contain `;`. A merge only
widens an entry and enlarges its set of kinds, so it never prevents another:
the result is the same for every order of the entries and for every split of
the declared entries into successive calls
(`merge_gaps(vcat(merge_gaps(a), b)) == merge_gaps(vcat(a, b))` for declared
entries `b`), and it does not change when merged again.
"""
function merge_gaps(entries::AbstractVector{GapEntry{Tt}}) where {Tt}
    detected = sort!(filter(e -> e.kind == "detected", entries); by = e -> (
        e.start, e.stop, e.source))
    merged = filter(e -> e.kind != "detected", entries)
    # a merged entry may then touch a neighbour that shares one of its kinds: each
    # pass removes at least one entry, or is the last
    while true
        pass = merge_declared(merged)
        done = length(pass) == length(merged)
        merged = pass
        done && break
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
    out = copy(merged)
    i = 1
    for d in spans
        # a declared entry that ends after d may still overlap the next detected one,
        # so the search for the next starts at the first declared entry ending after d.start
        while i <= length(merged) && merged[i].stop <= d.start
            i += 1
        end
        cursor = d.start
        j = i
        while j <= length(merged) && merged[j].start < d.stop
            m = merged[j]
            m.start > cursor &&
                push!(out, (
                    start = cursor, stop = m.start, kind = d.kind, source = d.source))
            m.stop > cursor && (cursor = m.stop)
            j += 1
        end
        cursor < d.stop &&
            push!(out, (start = cursor, stop = d.stop, kind = d.kind, source = d.source))
    end
    return sort!(out; by = e -> (e.start, e.stop))
end

"one pass of the merge of declared entries: overlapping ones, and touching ones whose sets of kinds intersect"
function merge_declared(entries::AbstractVector{GapEntry{Tt}}) where {Tt}
    sorted = sort(entries; by = e -> (e.start, e.stop, e.kind, e.source))
    merged = GapEntry{Tt}[]
    for e in sorted
        if !isempty(merged) &&
           (e.start < merged[end].stop ||
            (e.start == merged[end].stop &&
             !isdisjoint(split(e.kind, '+'), split(merged[end].kind, '+'))))
            g = merged[end]
            merged[end] = (start = g.start, stop = max(g.stop, e.stop),
                kind = join_kinds(g.kind, e.kind),
                source = join_sources(g.source, e.source))
        else
            push!(merged, e)
        end
    end
    return merged
end

"""
Declared gap entries of the time type `Tt` from `intervals`: `(start, stop)`
pairs, which take `kind` and `source`, or named tuples `(start, stop, kind,
source)`. A declaration may carry every kind but `"detected"`: one of
[`GAP_KINDS`](@ref) other than `"detected"`, or `"unknown"`, alone or several
joined by `+` in canonical form (distinct parts in the order `session`, `gap`,
`hole`, `declared`, `unknown`). Any other kind, an interval end that is not an
integer or reaches outside the range of `Tt`, and an empty interval are refused
with an `ArgumentError`.
"""
function declared_entries(::Type{Tt}, intervals; kind::AbstractString = "declared",
        source::AbstractString = "") where {Tt}
    entries = GapEntry{Tt}[]
    for iv in intervals
        a, b = iv isa NamedTuple ? checked_interval(Tt, "declared gap", iv.start, iv.stop) :
               checked_interval(Tt, "declared gap", iv[1], iv[2])
        entry = iv isa NamedTuple ?
                (start = a, stop = b,
            kind = String(get(iv, :kind, kind)), source = String(get(iv, :source, source))) :
                (start = a, stop = b, kind = String(kind), source = String(source))
        check_gap_kind(entry.kind)
        entry.kind == "detected" &&
            throw(ArgumentError("declared gaps cannot have the kind \"detected\""))
        "detected" in split(entry.kind, '+') && throw(ArgumentError(
            "declared gaps cannot have a kind that joins \"detected\", got $(repr(entry.kind))",
        ))
        entry.start < entry.stop ||
            throw(ArgumentError("declared gap [$(entry.start), $(entry.stop)) is empty"))
        push!(entries, entry)
    end
    return entries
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
Kinds are those of [`GAP_KINDS`](@ref) other than `"detected"`, and
`"unknown"`, alone or joined by `+` in canonical form (see `declared_entries`).
An interval may lie anywhere in the observation span of `s`; one
containing an observation or reaching outside the span is rejected, one with an
end that is not an integer or reaches outside the range of the time type with an
`ArgumentError` before it is converted. Intervals are merged as
described in [`merge_gaps`](@ref): a declared interval keeps its extent, and a
detected gap it overlaps is cut around it, the parts that hide no instant of
the sampling lattice being dropped. The cadence is not applied again, since the
series does not keep it: to have the silence measured outside the declarations,
build the series with `Preprocessing.quantized_series(...; declared)`. The
result can therefore differ from a series built in one pass with the
declaration known. With times 0 and 10, cadence 4 and the declared interval
`[4, 6)`, one pass detects `[6, 10)` alone, whereas detection first gives
`[1, 10)` and the declaration then leaves `[1, 4)` and `[6, 10)`. The
result keeps the sampling step and the observation span of `s`, and its record
gains a `declare_gaps` step; the argument is unchanged.
"""
function declare_gaps(s::QuantizedSeries{Tv, Tt}, intervals::AbstractVector;
        kind::AbstractString = "declared", source::AbstractString = "") where {Tv, Tt}
    new = declared_entries(Tt, intervals; kind, source)
    t1, Δ = first(s.times), bound_step(s)
    # detected parts lie inside the gaps of s, hence inside its span: no wrap
    out = filter!(
        e -> e.kind != "detected" ||
             first_hidden_instant(e.start, e.stop, t1, Δ) !== nothing,
        merge_gaps(vcat(gap_entries(s), new)))
    kinds = sort!(unique(e.kind for e in new))
    record = with_step(s.record, :declare_gaps,
        Dict{String, Any}("n_intervals" => length(intervals), "kinds" => kinds),
        Dict{String, Any}("n_gaps" => length(out)))
    return QuantizedSeries(
        s.values, s.times, s.digits; gaps = [(e.start, e.stop) for e in out],
        gap_kinds = [e.kind for e in out], gap_sources = [e.source for e in out],
        time_unit = s.time_unit, epoch = s.epoch, record = record, step = s.step,
        span = s.span)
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

Sampling step of the time axis: the declared step of `s` when one is
declared; otherwise the greatest common divisor of the differences between
consecutive observation times (1 for a single observation). The greatest
common divisor is an inference about the observed time stamps, every observed
wait being a multiple of it; it never decides what a gap hides, which the
bounds of [`classify`](@ref) take from the declared step alone.
"""
function sampling_step(s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    declared = s.step
    declared === nothing || return declared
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

"one stretch of observed time, as `stretches` returns it"
const Stretch{Tt} = NamedTuple{
    (:start, :last, :first, :lastindex, :kind_before, :kind_after),
    Tuple{Tt, Tt, Int, Int, String, String}}

"the stretch `[o, e]` of `times`, bounded by gaps of the given kinds"
function stretch(times::AbstractVector{Tt}, o::Tt, e::Tt, kind_before::String,
        kind_after::String) where {Tt}
    return (start = o, last = e, first = searchsortedfirst(times, o),
        lastindex = searchsortedlast(times, e), kind_before = kind_before,
        kind_after = kind_after)::Stretch{Tt}
end

"""
Stretches of observed time of `s`, in order: the maximal runs of consecutive
instants of the observable set, the instants of the lattice
``t_1 + Δ_b\\mathbb{Z}`` (``Δ_b`` the declared step, else 1) in the observation
span that lie in no gap. Named tuples `(start, last, first, lastindex,
kind_before, kind_after)`: the first and last observable instants, the indices
of the first and last observation inside (`lastindex = first - 1` when the
stretch holds none, `first` then being the index of the next observation or
``N + 1``), and the kinds of the bounding gaps (empty at the ends of the span).
Only gaps that hide a lattice instant
bound a stretch; consecutive ones with no observable instant between them bound
one side, which takes the kind of the nearest. ``O(G \\log N)`` for ``G`` gaps.
"""
function stretches(s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    times = s.times
    t1 = first(times)
    Δ = bound_step(s)
    lo, hi = span_instants(s)
    # first and last lattice instants of the span; every difference lies in the span
    cursor = lo + lattice_offset(lo, t1, Δ)
    o_last = last_lattice_instant(hi, t1, Δ)
    out = Stretch{Tt}[]
    kind_before = ""
    remaining = true   # whether lattice instants of the span follow the last hiding gap
    for (g, (a, b)) in enumerate(s.gaps)
        p = first_hidden_instant(a, b, t1, Δ)
        p === nothing && continue
        kind = s.gap_kinds[g]
        p > cursor && push!(out, stretch(times, cursor, p - Δ, kind_before, kind))
        kind_before = kind
        q = last_lattice_instant(b - one(Tt), t1, Δ)
        if hi - q < Δ
            remaining = false
            break
        end
        cursor = q + Δ
    end
    remaining && push!(out, stretch(times, cursor, o_last, kind_before, ""))
    return out
end

"""
Last observable instant of `s`, `last(stretches(s)).last`, without the list of
stretches: `last(s.times)` when no span is declared, the last observation then
ending the span; otherwise the last lattice instant of the span, moved back to
the lattice instant before every gap that hides it, the gaps being walked from
the end. A gap that hides no lattice instant is skipped. The instant is never
before `t_N`, which no gap hides, so that no difference wraps. ``O(G)`` for
``G`` gaps.
"""
function last_observable_instant(s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    s.span === nothing && return last(s.times)
    t1 = first(s.times)
    Δ = bound_step(s)
    _, hi = span_instants(s)
    o = last_lattice_instant(hi, t1, Δ)
    for g in reverse(eachindex(s.gaps))
        a, b = s.gaps[g]
        p = first_hidden_instant(a, b, t1, Δ)
        p === nothing && continue
        p > o && continue                       # the gap lies after o
        # b > a, so b - 1 cannot wrap
        last_lattice_instant(b - one(Tt), t1, Δ) < o && return o   # o follows the gap
        # the gap hides o and starts after t_N: p - Δ >= t_N
        o = p - Δ
    end
    return o
end

"""
Horizon of every index of `s`, index ``N`` included: ``C_n = e(n) - t_n``, with
``e(n)`` the last instant of the stretch of observed time that holds ``t_n``
(see `stretches`). A wait from ``t_n`` of at most ``C_n`` is observable;
``C_n`` is a multiple of the declared step. ``C_N`` is zero when ``t_N`` ends
its stretch, in particular whenever index ``N`` is not a candidate
([`candidate_indices`](@ref)).
"""
function stretch_horizons(s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    N = length(s)
    times = s.times
    C = Vector{Tt}(undef, N)
    for r in stretches(s)
        @inbounds for n in r.first:r.lastindex
            C[n] = r.last - times[n]
        end
    end
    return C
end

"""
$(TYPEDSIGNATURES)

Candidate indices of `s`, the indices whose waiting time the distribution
accounts for: an index is a candidate when an observable instant follows it,
the observable set being the instants of the sampling lattice (that of the
declared step, else every time unit) in the observation span that lie in no
gap. Every index but the last is one, since the next observation follows it.
Index `N` is one when an observable instant follows the last observation
``t_N``, that is when the last stretch of observed time ends after ``t_N``;
it then has no observed passage and is right-censored. It is not one without a
declared observation span, with a span that ends one time unit after ``t_N``
(more generally, one that holds no lattice instant after ``t_N``), or when a gap
directly after ``t_N`` reaches the end of the span. Returns `1:N` or
`1:(N - 1)`.
"""
function candidate_indices(s::QuantizedSeries)
    N = length(s)
    return last_observable_instant(s) > last(s.times) ? (1:N) : (1:(N - 1))
end

"""
$(TYPEDSIGNATURES)

The segments of `s` as named tuples `(first, last, start, stop, positions,
kind_before, kind_after)`. A segment is a stretch of observed time: a maximal
run of consecutive instants of the sampling lattice (that of the declared step,
else every time unit) inside the observation span and outside every gap that
hides a lattice instant. `first` and `last` are the indices of its first and
last observation (`last = first - 1` when it holds none, as on an event-driven
record), `[start, stop)` runs from its first observable instant to one time
unit after its last, `positions` is its number of lattice instants, and the
kinds are those of the bounding gaps (empty at the ends of the span). Two kinds
of segment are refused: one ending at the largest value of the time type, whose
`stop` does not fit (an `OverflowError`; `stop` takes the type of
`last + 1`, so a time type narrower than `Int` does not overflow), and one of
more than `typemax(Int64)` lattice instants, whose `positions` does not fit an
`Int` (an `OverflowError`, or an `InexactError` from a time type with values
beyond `typemax(Int64)`).
"""
function segment_runs(s::QuantizedSeries)
    Δ = bound_step(s)
    return [(first = r.first, last = r.lastindex, start = r.start,
                stop = Base.checked_add(r.last, 1),
                positions = Base.checked_add(Int((r.last - r.start) ÷ Δ), 1),
                kind_before = r.kind_before, kind_after = r.kind_after)
            for r in stretches(s)]
end

"""
$(TYPEDSIGNATURES)

Numbers of observations in the segments of `s` (see [`segment_table`](@ref)),
in record order; they sum to `length(s)`, and a segment of an event-driven
record may hold none. Counted from the observation indices of the stretches of
observed time alone, so that every valid series has them, also one whose
[`segment_table`](@ref) is refused.
"""
segment_lengths(s::QuantizedSeries) = [r.lastindex - r.first + 1 for r in stretches(s)]

"""
$(TYPEDSIGNATURES)

The segments of the series as named tuples `(start, stop, length, positions,
kind_before, kind_after)`. A segment is a stretch of observed time: a maximal
run of consecutive instants of the sampling lattice inside the observation span
and outside every gap that hides one. `[start, stop)` runs from its first
observable instant to one time unit after its last, `length` is its number of
observations and `positions` its number of lattice instants: those of the
declared step, and time units when none is declared, so that on a clock whose
sampling period exceeds one unit `positions` is the duration of the segment and
not its number of samples. The kinds are those of the bounding gaps (empty at
the ends of the span). On a regularly sampled record whose every missing sample
is a gap, each segment holds `length` consecutive samples (`positions == length`
when the step is declared), and the admissible-start weight of the `:exact`
convention is ``\\sum_s (\\mathrm{length}_s - k/Δ)_+`` for a wait of ``k`` time
units, ``Δ`` the sampling period; [`admissible_starts`](@ref) gives it in
general. Two kinds of segment are refused: one ending at
the largest value of the time type, whose `stop` does not fit (an
`OverflowError`; a time type narrower than `Int` does not overflow), and one of
more than `typemax(Int64)` lattice instants, whose `positions` does not fit an
`Int` (an `OverflowError`, or an `InexactError` from a time type with values
beyond `typemax(Int64)`).
"""
function segment_table(s::QuantizedSeries)
    return [(start = r.start, stop = r.stop, length = r.last - r.first + 1,
                positions = r.positions, kind_before = r.kind_before,
                kind_after = r.kind_after) for r in segment_runs(s)]
end

"""
$(TYPEDSIGNATURES)

Classify the waiting times `τ` of `s` (sentinel `0` for no observed passage)
against its stretches of observed time. Returns `(class, lower, upper)` with
`class` one of `CLASS_EXACT`, `CLASS_GAP_CROSSING`, `CLASS_RIGHT_CENSORED` and
bounds on the true waiting time ``T``, the first passage among observed and
unobserved samples. The bounds follow from ``C_n``, the elapsed time from `t_n`
to the last instant of the stretch of observed time that holds it: the
instants of the sampling lattice (that of the declared step ``Δ``, else every
time unit) in the observation span outside every gap, of which the stretch is a
maximal run. An exact wait, `τ[n] ≤ C_n`, has ``T`` = `lower` = `upper` =
`τ[n]`. A gap-crossing wait, `τ[n] > C_n`, has
``\\mathrm{lower} < T \\le \\mathrm{upper}`` with `lower = C_n` and
`upper = τ[n]`. A right-censored index (no observed passage) has
``T > \\mathrm{lower}`` with `lower = C_n`; its `upper` is the sentinel
`typemax`, not a bound, as the index may have no passage at all. On a declared
step ``T \\ge \\mathrm{lower} + Δ`` in both cases. The bounds rest on
completeness alone, the record holding every sample of the source outside its
gaps, which is what the gap list asserts: under detection a silence whose ends
are at most the cadence apart is taken to hide no sample, and with
`detect = :none` the record is taken as complete outside the declarations. They
bound the true wait including the passages a gap may hide (the `:exact`
convention); in `:elapsed` mode an index without an observed passage is
censored at the last observable instant of the record (see
[`WaitingTimeDistribution`](@ref)). Index `N` has no later observation, so
`τ[N]` is zero and the index is right-censored: with `lower = C_N`, possibly
zero, and the sentinel `upper` when it is a candidate
([`candidate_indices`](@ref)), with both bounds zero otherwise. `class` is a
`Vector{UInt8}`; `lower` and `upper` are in the time unit of `s`, with the
element type of `s.times`. A negative waiting time, and a nonzero `τ[N]`, are
refused with an `ArgumentError` naming the index.
"""
function classify(τ::AbstractVector{Tt}, s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    N = length(s)
    length(τ) == N || throw(DimensionMismatch("τ has length $(length(τ)), series has $N"))
    if !(Tt <: Unsigned)
        for n in 1:N
            τ[n] >= 0 ||
                throw(ArgumentError("waiting time $(τ[n]) of index $n is negative"))
        end
    end
    τ[N] == 0 || throw(ArgumentError(
        "waiting time $(τ[N]) of index $N is not zero: no observation follows the last one",
    ))
    C = stretch_horizons(s)
    class = Vector{UInt8}(undef, N)
    lower = Vector{Tt}(undef, N)
    upper = Vector{Tt}(undef, N)
    @inbounds for n in 1:(N - 1)
        c = C[n]
        if τ[n] == 0
            class[n] = CLASS_RIGHT_CENSORED
            lower[n] = c
            upper[n] = typemax(Tt)
        elseif τ[n] > c
            class[n] = CLASS_GAP_CROSSING
            lower[n] = c
            upper[n] = τ[n]
        else
            class[n] = CLASS_EXACT
            lower[n] = τ[n]
            upper[n] = τ[n]
        end
    end
    class[N] = CLASS_RIGHT_CENSORED
    if N in candidate_indices(s)
        lower[N] = C[N]
        upper[N] = typemax(Tt)
    else
        lower[N] = zero(Tt)
        upper[N] = zero(Tt)
    end
    return class, lower, upper
end

"""
$(TYPEDSIGNATURES)

Number of candidate indices of `s` ([`candidate_indices`](@ref)), index `N`
among them when an observable instant follows the last observation, from which
a wait of `k` time units is observable, a property of the record alone (times, sampling step,
observation span, gaps). In `:exact` mode every lattice instant of
``(t_n, t_n + k]`` must be observable, that is ``k \\le C_n`` with ``C_n`` the
horizon of [`classify`](@ref); in `:elapsed` mode the instant ``t_n + k`` must
be observable. The lattice is that of the declared step ``Δ``, else every time
unit, and a `k` that is not a multiple of it gives 0. On a complete regular
record of ``N`` samples at step ``Δ`` both modes give ``N - k/Δ`` for ``k`` a
positive multiple of ``Δ`` up to ``(N - 1)Δ``, and 0 beyond; on a regular
record whose every missing sample is a gap, in stretches of ``L_s`` samples
(`length` of [`segment_table`](@ref), which equals `positions` when the step is
declared), the `:exact` count is ``\\sum_s (L_s - k/Δ)_+``. Neither form holds
for irregular time stamps. In `:exact` mode, with ``w(k)`` this count and
``\\mathrm{count}(k)`` the number of exact waits of length ``k``,
``\\mathrm{E}[\\mathrm{count}(k)] = \\mathrm{E}[w(k)]\\,p(k)`` provided (a) the
record is complete outside its gaps, (b) the observable set (span and gaps) is
independent of the values and of the times of the samples of the source, and
(c) the wait has one law ``p`` at every admissible start. On a sampled record
``w(k)`` is fixed by the gaps and the identity reads
``\\mathrm{E}[\\mathrm{count}(k)] = w(k)\\,p(k)``; on an event-driven record the
expectation runs over the arrivals, and the identity does not hold for the ratio
of the two on one record. A span that ends at the last event, gaps detected
from the silence of an event-driven record and pruning that keeps the slot
break (b); a law of the wait that follows a schedule of gaps breaks (c). In
`:elapsed` mode the count states where a wait of ``k`` can be recorded, and no
more. On a record without gaps, under (a), (b) for the span and (c), the two
modes coincide and the identity holds with this count; on a record with gaps
between its observations the expected `:elapsed` count at ``k`` is in general
not ``\\mathrm{E}[w(k)]\\,p(k)``: a passage hidden in a loss
lengthens the recorded wait, and a closure adds its length to the waits that
cross it, whose law then depends on the distance of the start to the closure.
`k < 1` or another `mode` is refused with an `ArgumentError`.
"""
function admissible_starts(s::QuantizedSeries, k::Integer; mode::Symbol = :elapsed)
    return only(admissible_starts(s, [k]; mode))
end

"""
$(TYPEDSIGNATURES)

Admissible starts of every wait length in `ks`, as [`admissible_starts`](@ref)
of one length; the stretches and the sorted horizons are computed once.
"""
function admissible_starts(s::QuantizedSeries{Tv, Tt}, ks::AbstractVector{<:Integer};
        mode::Symbol = :elapsed) where {Tv, Tt}
    mode in (:elapsed, :exact) ||
        throw(ArgumentError("mode must be :elapsed or :exact, got :$mode"))
    for k in ks
        k >= 1 || throw(ArgumentError("a wait length must be at least 1, got $k"))
    end
    Δ = bound_step(s)
    out = zeros(Int, length(ks))
    # empty for a single observation that is not a candidate: every count is then zero
    cands = candidate_indices(s)
    if mode === :exact
        sorted = sort!(stretch_horizons(s)[cands])
        for (i, k) in enumerate(ks)
            rem(k, Δ) == 0 || continue
            # candidates with C_n >= k
            out[i] = length(cands) - (searchsortedfirst(sorted, k) - 1)
        end
    else
        candidates = view(s.times, cands)
        runs = stretches(s)
        for (i, k) in enumerate(ks)
            rem(k, Δ) == 0 || continue
            # t_n + k lies in the span, whose length fits Tt
            k <= typemax(Tt) || continue
            kt = Tt(k)
            count = 0
            for r in runs
                # start ≤ t_n + k ≤ last ⟺ start - k ≤ t_n ≤ last - k; k > 0, so a
                # difference can only fall below typemin(Tt)
                hi, below = Base.Checked.sub_with_overflow(r.last, kt)
                below && continue
                lo, all_above = Base.Checked.sub_with_overflow(r.start, kt)
                first_n = all_above ? 1 : searchsortedfirst(candidates, lo)
                last_n = searchsortedlast(candidates, hi)
                last_n >= first_n && (count += last_n - first_n + 1)
            end
            out[i] = count
        end
    end
    return out
end

"""
$(TYPEDSIGNATURES)

Counts of the classes `class` of the indices of `s` over its candidate indices
([`candidate_indices`](@ref): `1:N-1`, and `N` as well when an observable
instant follows the last observation), as the named tuple
`(n_candidates, n_exact, n_gap_crossing, n_right_censored)` with
`n_candidates = length(candidate_indices(s))`. A `class` of another length than
`s` is refused with a `DimensionMismatch`; a class code at a candidate index
other than `CLASS_EXACT`, `CLASS_GAP_CROSSING` and `CLASS_RIGHT_CENSORED`, and
a class of index `N` other than `CLASS_RIGHT_CENSORED`, with an `ArgumentError`
naming the index and the code.
"""
function class_totals(class::AbstractVector{UInt8}, s::QuantizedSeries)
    length(class) == length(s) || throw(DimensionMismatch(
        "$(length(class)) classes for $(length(s)) observations",
    ))
    candidates = candidate_indices(s)
    check_class_codes(class, candidates, length(s))
    n_exact = n_gap = n_cens = 0
    @inbounds for n in candidates
        c = class[n]
        n_exact += c == CLASS_EXACT
        n_gap += c == CLASS_GAP_CROSSING
        n_cens += c == CLASS_RIGHT_CENSORED
    end
    return (n_candidates = length(candidates), n_exact = n_exact, n_gap_crossing = n_gap,
        n_right_censored = n_cens)
end

"""
Refuse, with an `ArgumentError` naming the index and the code, a class code at
one of the `candidates` other than `CLASS_EXACT`, `CLASS_GAP_CROSSING` and
`CLASS_RIGHT_CENSORED`, and a class of index `N` other than
`CLASS_RIGHT_CENSORED`, whether or not `N` is a candidate: index `N` has no
wait.
"""
function check_class_codes(class::AbstractVector{UInt8}, candidates, N::Integer)
    for n in candidates
        c = class[n]
        (c == CLASS_EXACT || c == CLASS_GAP_CROSSING || c == CLASS_RIGHT_CENSORED) ||
            throw(ArgumentError(
                "class code $(Int(c)) at index $n is not one of $(Int(CLASS_EXACT)) " *
                "(exact), $(Int(CLASS_GAP_CROSSING)) (gap-crossing) and " *
                "$(Int(CLASS_RIGHT_CENSORED)) (right-censored)",
            ))
    end
    class[N] == CLASS_RIGHT_CENSORED || throw(ArgumentError(
        "class code $(Int(class[N])) at index $N is not $(Int(CLASS_RIGHT_CENSORED)) " *
        "(right-censored): index $N has no wait",
    ))
    return nothing
end

"""
    class_counts(c::Collection, δ)

Per-class counts of the partition at `δ` of a collection; the method is
defined with the read side of collections ([`Collection`](@ref)).
"""
function class_counts end
