# Empirical distribution of waiting times at one threshold.

"""
    WaitingTimeDistribution{Tt<:Integer}

Empirical distribution of the waiting times of one series at one threshold:
sorted support, counts, probability mass and cumulative distribution, together
with the accounting of every candidate index. In `:elapsed` mode (the
convention of the original analysis) every observed passage contributes; in
`:exact` mode only the waits that end within the stretch of observed time
holding the index do ([`classify`](@ref)). Under a `horizon` ``H`` the waits
known to exceed ``H`` are counted as right-censored, so the support ends at
``H``: in `:elapsed` mode every wait longer than ``H``, the time across a gap
counting as elapsed; in `:exact` mode an exact wait longer than ``H``, and a
gap-crossing one only when its smallest possible value, ``C_n + Δ_b``, exceeds
``H``, with ``C_n`` the elapsed time to the end of the stretch of observed time
that holds the index and ``Δ_b`` the declared sampling step (one time unit
without one); otherwise the passage may lie in the gap within ``H``, and the
wait stays gap-crossing. `n_right_censored` also counts the indices without an
observed passage. Without a horizon the distribution and the histogram of
[`censoring_counts`](@ref) form a right-censored sample, valid under the
conditions stated there: in `:elapsed` mode the
indices without an observed passage are censored at the elapsed time to the
last observable instant of the record (the last instant of the sampling
lattice in the observation span that lies in no gap; the last observation when
no span is declared), in
`:exact` mode the gap-crossing and right-censored ones at the end of the
stretch of observed time that holds them; an estimator treats the waits
censored by a horizon as censored at ``H``.

$(TYPEDFIELDS)
"""
struct WaitingTimeDistribution{Tt <: Integer}
    "threshold"
    delta::Threshold
    "time unit of the support"
    time_unit::Symbol
    "`:elapsed` or `:exact`"
    mode::Symbol
    "sorted distinct waiting times"
    support::Vector{Tt}
    "occurrences of each support value"
    counts::Vector{Int}
    "probability mass `counts / nsamples`"
    pmf::Vector{Float64}
    "cumulative distribution ``P(\\tau \\le k)``"
    cdf::Vector{Float64}
    "candidate indices ([`candidate_indices`](@ref)): `N - 1`, or `N` when an observable instant follows the last observation"
    n_candidates::Int
    "waits with no gap before the passage"
    n_exact::Int
    "waits crossing at least one gap and not known to exceed the horizon, when one is set"
    n_gap_crossing::Int
    "indices without an observed passage, and the waits known to exceed the horizon"
    n_right_censored::Int
    "longest wait counted as observed, in `time_unit`; `nothing` without a horizon"
    horizon::Union{Nothing, Int64}
end

function WaitingTimeDistribution{Tt}(delta, time_unit, mode, support, counts, pmf, cdf,
        n_candidates, n_exact, n_gap_crossing, n_right_censored) where {Tt <: Integer}
    return WaitingTimeDistribution{Tt}(delta, time_unit, mode, support, counts, pmf, cdf,
        n_candidates, n_exact, n_gap_crossing, n_right_censored, nothing)
end

"""
$(TYPEDSIGNATURES)

Empirical distribution of the waiting times `τ` (as returned by
[`waiting_times`](@ref)) of `s` at `δ`; other vectors are outside its domain
(every `τ[n]` is zero or `t_m - t_n` for an observation `m` after `n`). `mode = :elapsed` counts every observed
passage; `mode = :exact` keeps only the waits that end within the stretch of
observed time holding the index (the exact class of [`classify`](@ref)). With
`horizon = H` (in the time unit of `s`) the waits known to exceed `H` are
counted as right-censored, as [`WaitingTimeDistribution`](@ref) states for each
mode, which reproduces the snapshot of an [`OnlineWaitingTimes`](@ref)
estimator with the same horizon on a series without gaps and without observable
time after its last observation (a stream declares no end of observation, so
its candidates are the samples seen but the last; it counts every resolved wait
as exact). A horizon below 1 or above `typemax(Int64)`, the
type in which the distribution records it, is refused with an `ArgumentError`.
"""
function empirical_distribution(
        τ::AbstractVector{Tt}, δ::Threshold, s::QuantizedSeries{Tv, Tt};
        mode::Symbol = :elapsed, horizon::Union{Nothing, Integer} = nothing) where {Tv, Tt}
    class, _, _ = classify(τ, s)
    return empirical_distribution(τ, δ, s, class; mode, horizon)
end

"""
$(TYPEDSIGNATURES)

Empirical distribution from waiting times whose classes ([`classify`](@ref))
are already known. `class` must be the classification `classify(τ, s)` gives at
every index; any other is refused with an `ArgumentError`, and
waiting times or classes of another length than the series with a
`DimensionMismatch`, a `horizon` below 1 or above `typemax(Int64)` with an
`ArgumentError`. `class` is left unchanged: the waits a `horizon` censors
are counted in `n_right_censored` of the result, censored at the horizon, while
[`censoring_counts`](@ref) of `class` describes the record without one.
"""
function empirical_distribution(
        τ::AbstractVector{Tt}, δ::Threshold, s::QuantizedSeries{Tv, Tt},
        class::AbstractVector{UInt8}; mode::Symbol = :elapsed,
        horizon::Union{Nothing, Integer} = nothing) where {Tv, Tt}
    mode in (:elapsed, :exact) ||
        throw(ArgumentError("mode must be :elapsed or :exact, got :$mode"))
    horizon === nothing || horizon >= 1 ||
        throw(ArgumentError("horizon must be at least 1, got $horizon"))
    # the field horizon is an Int64
    horizon === nothing || horizon <= typemax(Int64) ||
        throw(ArgumentError(
            "horizon must be at most typemax(Int64) = $(typemax(Int64)), got $horizon",
        ))
    length(class) == length(τ) ||
        throw(DimensionMismatch("$(length(class)) classes for $(length(τ)) waiting times"))
    length(τ) == length(s) ||
        throw(DimensionMismatch("$(length(τ)) waiting times for $(length(s)) observations"))
    check_classes(class, τ, s)
    class = horizon === nothing ? class : censor_beyond(class, τ, s, horizon, mode)
    acc = class_totals(class, s)
    keep = mode === :elapsed ? (CLASS_EXACT, CLASS_GAP_CROSSING) : (CLASS_EXACT,)
    N = length(τ)
    sample = Tt[]
    sizehint!(sample, acc.n_exact + acc.n_gap_crossing)
    @inbounds for n in 1:(N - 1)
        class[n] in keep && push!(sample, τ[n])
    end
    sort!(sample)
    support, counts = run_lengths(sample)
    K = length(sample)
    pmf = K == 0 ? Float64[] : counts ./ K
    cdf = K == 0 ? Float64[] : cumsum(counts) ./ K
    return WaitingTimeDistribution{Tt}(δ, s.time_unit, mode,
        support, counts, pmf, cdf, acc.n_candidates, acc.n_exact, acc.n_gap_crossing,
        acc.n_right_censored, horizon === nothing ? nothing : Int64(horizon))
end

"""
Refuse classes other than those [`classify`](@ref) gives `τ` on `s` at every
index, index `N` included, so that a wrong class of `N` cannot enter the totals
of a series on which it is a candidate ([`candidate_indices`](@ref)):
right-censored exactly where `τ` is zero, gap-crossing where `τ[n]` exceeds the
horizon ``C_n`` of the index (the elapsed time to the end of the stretch of
observed time that holds `t_n`), exact otherwise. A waiting time that is
negative or reaches beyond the last observation belongs to no index of `s` and
is refused as well; in particular `τ[N]` must be zero and `class[N]`
right-censored. One pass over the stretches and the indices.
"""
function check_classes(class::AbstractVector{UInt8}, τ::AbstractVector{Tt},
        s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    C = stretch_horizons(s)
    times = s.times
    t_last = last(times)
    # index N included: τ[N] must be zero and class[N] right-censored
    for n in 1:length(τ)
        # the record fits the time type, so the difference cannot wrap
        0 <= τ[n] <= t_last - times[n] || throw(ArgumentError(
            "waiting time $(τ[n]) of index $n is not one of the series: the last " *
            "observation lies $(t_last - times[n]) after it",
        ))
        expected = τ[n] == 0 ? CLASS_RIGHT_CENSORED :
                   τ[n] > C[n] ? CLASS_GAP_CROSSING : CLASS_EXACT
        class[n] == expected || throw(ArgumentError(
            "class $(Int(class[n])) of index $n disagrees with its waiting time " *
            "$(τ[n]) on the series, which is of class $(Int(expected))",
        ))
    end
    return nothing
end

"copy of `class` with the waits known to exceed `horizon` marked right-censored"
function censor_beyond(class::AbstractVector{UInt8}, τ::AbstractVector{Tt},
        s::QuantizedSeries{Tv, Tt}, horizon::Integer, mode::Symbol) where {Tv, Tt}
    censored = Vector{UInt8}(class)
    C = mode === :exact ? stretch_horizons(s) : Tt[]
    Δ = bound_step(s)
    for n in 1:(length(τ) - 1)
        τ[n] > horizon || continue
        if mode === :exact && class[n] == CLASS_GAP_CROSSING
            # the passage may lie in the gap: the wait exceeds the horizon only when
            # its smallest possible value C_n + Δ_b does; widened, so that the sum
            # cannot wrap
            widen(C[n]) + widen(Δ) > horizon || continue
        end
        censored[n] = CLASS_RIGHT_CENSORED
    end
    return censored
end

"distinct values and their multiplicities of a sorted vector"
function run_lengths(sorted::AbstractVector{Tt}) where {Tt}
    support = Tt[]
    counts = Int[]
    for v in sorted
        if !isempty(support) && support[end] == v
            counts[end] += 1
        else
            push!(support, v)
            push!(counts, 1)
        end
    end
    return support, counts
end

"""
$(TYPEDSIGNATURES)

Counts of exact and of gap-crossing waits at every support value of `d`,
which was computed from `τ` with the classes `class`: in `:elapsed` mode they
add up to `counts(d)`; in `:exact` mode the gap-crossing column is zero, the
distribution holding exact waits only.
"""
function class_columns(τ::AbstractVector, class::AbstractVector{UInt8},
        d::WaitingTimeDistribution)
    exact = zeros(Int, length(d.support))
    gap_crossing = zeros(Int, length(d.support))
    @inbounds for n in 1:(length(τ) - 1)
        c = class[n]
        c == CLASS_RIGHT_CENSORED && continue
        c == CLASS_GAP_CROSSING && d.mode === :exact && continue
        d.horizon !== nothing && τ[n] > d.horizon && continue
        i = searchsortedfirst(d.support, τ[n])
        c == CLASS_EXACT ? (exact[i] += 1) : (gap_crossing[i] += 1)
    end
    return exact, gap_crossing
end

"""
$(TYPEDSIGNATURES)

Histogram of the censoring times of the candidate indices of `s`
([`candidate_indices`](@ref): `1:N-1`, and `N` as well when an observable
instant follows the last observation) that the distribution of `mode` does not
count, so that the distribution and the
histogram form a right-censored sample. In `:elapsed` mode these are the indices
without an observed passage, censored at the elapsed time to the last
observable instant of the record, the last instant of its last stretch of
observed time, whatever the gaps between: ``t_N - t_n`` without a declared
observation span, and with one the time to the last instant of the sampling
lattice in the span that lies in no gap. In
`:exact` mode they are the
gap-crossing and the right-censored indices, censored at ``C_n``, the elapsed
time to the end of the stretch of observed time that holds the index, the lower
bound of [`classify`](@ref): an exact wait is one that ends within that
stretch, given that the record is complete outside its gaps, as the gap list
asserts. A Kaplan–Meier estimate needs censoring times independent of the
waits; the conditions that follow are sufficient, not necessary. In `:exact`
mode the censoring times are independent of the waits when (a) the record is
complete outside its gaps, (b) the observable set (span and gaps) is
independent of the values and of the times of the samples of the source, and
(c) the wait has one law at every admissible start; the estimate then
identifies that law up to the longest stretch of the record. A span that ends
at the last event, a gap detected from the silence of an event-driven record,
whose start follows the last event, and pruning that keeps the slot break (b); a wait law that follows a schedule of gaps breaks (c); no censoring
time computed from the record removes the dependence. In `:elapsed` mode the
sample is valid on a complete record without gaps whose last observable
instant is fixed independently of the observations, under (c): the last sample of a
regular sampling grid, or the end of a declared span fixed by a calendar or a
requested interval. A loss table that reaches the end of the span, or a
detected gap that ends the last stretch, moves that instant; on a record with
gaps the pooled estimate mixes starts with different laws and censoring times
and is not the mixture of their laws. Overlapping waits are serially
dependent, so the standard errors of Greenwood's formula, which assume
independent waits, do not hold for the estimate, in either direction. The bounds of
[`classify`](@ref) do not depend on these conditions; they rest on the
completeness of the record outside its gaps alone (Pipeline page). Returns the distinct
times in increasing order and their counts. Another `mode` is refused with an
`ArgumentError`, a `class` of another length than `s` with a `DimensionMismatch`,
and a class code at a candidate index other than `CLASS_EXACT`,
`CLASS_GAP_CROSSING` and `CLASS_RIGHT_CENSORED`, or a class of index `N` other
than `CLASS_RIGHT_CENSORED`, with an `ArgumentError` naming the index and the
code.
"""
function censoring_counts(class::AbstractVector{UInt8},
        s::QuantizedSeries{Tv, Tt}, mode::Symbol) where {Tv, Tt}
    length(class) == length(s) || throw(DimensionMismatch(
        "$(length(class)) classes for $(length(s)) observations",
    ))
    times = s.times
    candidates = candidate_indices(s)
    check_class_codes(class, candidates, length(s))
    bounds = if mode === :exact
        C = stretch_horizons(s)
        Tt[C[n] for n in candidates if class[n] != CLASS_EXACT]
    elseif mode === :elapsed
        # last instant of the observable set; every candidate lies at or before it
        e_last = last_observable_instant(s)
        Tt[e_last - times[n] for n in candidates if class[n] == CLASS_RIGHT_CENSORED]
    else
        throw(ArgumentError("mode must be :elapsed or :exact, got :$mode"))
    end
    return run_lengths(sort!(bounds))
end

"""
$(TYPEDSIGNATURES)

Sorted distinct waiting times of `d`, in its `time_unit`.
"""
support(d::WaitingTimeDistribution) = d.support

"""
$(TYPEDSIGNATURES)

Multiplicity of each support value of `d`.
"""
counts(d::WaitingTimeDistribution) = d.counts

"""
$(TYPEDSIGNATURES)

Probability mass at each support value, `counts(d) / nsamples(d)`.
"""
probabilities(d::WaitingTimeDistribution) = d.pmf

"""
$(TYPEDSIGNATURES)

Cumulative distribution ``P(\\tau \\le k)`` at each support value ``k``.
"""
cumulative(d::WaitingTimeDistribution) = d.cdf

"""
$(TYPEDSIGNATURES)

Survival function ``P(\\tau > k)`` at each support value ``k``; a new vector on
every call.
"""
survival(d::WaitingTimeDistribution) = 1.0 .- d.cdf

"""
$(TYPEDSIGNATURES)

Number of waiting times in `d`, the sum of its counts.
"""
nsamples(d::WaitingTimeDistribution) = sum(d.counts)

"""
$(TYPEDSIGNATURES)

Mean waiting time of the distribution in its `time_unit` (`NaN` when empty).
"""
function mean_waiting_time(d::WaitingTimeDistribution)
    K = nsamples(d)
    K == 0 && return NaN
    return sum(Float64.(d.support) .* d.counts) / K
end
Statistics.mean(d::WaitingTimeDistribution) = mean_waiting_time(d)

Base.length(d::WaitingTimeDistribution) = length(d.support)

"""
$(TYPEDSIGNATURES)

Two distributions are equal when their thresholds, units, modes, supports,
counts, accounting and horizons agree (the probability columns follow from the
counts).
"""
function Base.:(==)(a::WaitingTimeDistribution, b::WaitingTimeDistribution)
    return a.delta == b.delta && a.time_unit === b.time_unit && a.mode === b.mode &&
           a.support == b.support && a.counts == b.counts &&
           a.n_candidates == b.n_candidates && a.n_exact == b.n_exact &&
           a.n_gap_crossing == b.n_gap_crossing &&
           a.n_right_censored == b.n_right_censored && a.horizon == b.horizon
end
function Base.hash(d::WaitingTimeDistribution, h::UInt)
    return hash(
        (d.delta, d.time_unit, d.mode, d.support, d.counts, d.n_candidates,
            d.n_exact, d.n_gap_crossing, d.n_right_censored, d.horizon),
        h)
end

function Base.show(io::IO, d::WaitingTimeDistribution)
    print(io, "WaitingTimeDistribution(δ = ", format_threshold(d.delta), ", ", nsamples(d),
        " waits over ", length(d), " distinct times [", d.time_unit, "], mode = :", d.mode,
        ", censored = ", d.n_right_censored, "/", d.n_candidates,
        d.horizon === nothing ? "" : ", horizon = $(d.horizon)", ")")
end

"""
$(TYPEDSIGNATURES)

Two-sample Kolmogorov–Smirnov distance ``\\sup_k |F_a(k) - F_b(k)|`` between
the cumulative distributions of two waiting-time distributions on the same
time unit, evaluated exactly on the union of their integer supports over the
full range of their time types; `NaN` when either is empty.
"""
function ks_distance(a::WaitingTimeDistribution, b::WaitingTimeDistribution)
    a.time_unit === b.time_unit || throw(ArgumentError(
        "distributions on different time units (:$(a.time_unit), :$(b.time_unit))",
    ))
    (isempty(a.support) || isempty(b.support)) && return NaN
    i = j = 1
    Fa = Fb = D = 0.0
    na, nb = length(a.support), length(b.support)
    while i <= na || j <= nb
        # smallest head among the supports not exhausted; comparisons across
        # integer types are exact, so no common type is formed
        k = if i > na
            b.support[j]
        elseif j > nb
            a.support[i]
        else
            a.support[i] <= b.support[j] ? a.support[i] : b.support[j]
        end
        if i <= length(a.support) && a.support[i] == k
            Fa = a.cdf[i]
            i += 1
        end
        if j <= length(b.support) && b.support[j] == k
            Fb = b.cdf[j]
            j += 1
        end
        D = max(D, abs(Fa - Fb))
    end
    return D
end
