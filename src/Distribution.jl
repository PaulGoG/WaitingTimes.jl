# Empirical distribution of waiting times at one threshold.

"""
    WaitingTimeDistribution{Tt<:Integer}

Empirical distribution of the waiting times of one series at one threshold:
sorted support, counts, probability mass and cumulative distribution, together
with the accounting of every candidate index. In `:elapsed` mode (the
convention of the original analysis) every observed passage contributes; in
`:exact` mode only passages without an intervening gap do. Under a `horizon`
``H`` the waits known to exceed ``H`` are counted as right-censored, so the
support ends at ``H``: in `:elapsed` mode every wait longer than ``H``, the time
across a gap counting as elapsed; in `:exact` mode an exact wait longer than
``H``, and a gap-crossing one only when the last observation before its gap
lies at least ``H`` after the index (otherwise the passage may lie in the gap
within ``H``, and the wait stays gap-crossing). The rule takes a passage to be
possible at every time unit of a gap, as the lower bounds of
[`classify`](@ref) do: on a time axis whose sampling step exceeds one unit, or
before a declared gap that starts after the last observation, a wait whose
first possible passage on the sampling grid lies beyond ``H`` stays
gap-crossing. `n_right_censored` also counts the indices without an observed
passage. Without a horizon the distribution and the histogram of
[`censoring_counts`](@ref) form a right-censored sample: in `:elapsed` mode the
indices without an observed passage are censored at ``t_N - t_n``, in `:exact`
mode the gap-crossing and right-censored ones at the end of the stretch observed
before their first gap; an estimator treats the waits censored by a horizon as
censored at ``H``.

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
    "candidate indices, `N - 1`"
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
passage; `mode = :exact` keeps only passages without an intervening gap. With
`horizon = H` (in the time unit of `s`) the waits known to exceed `H` are
counted as right-censored, as [`WaitingTimeDistribution`](@ref) states for each
mode, which reproduces the snapshot of an [`OnlineWaitingTimes`](@ref)
estimator with the same horizon on a series without gaps (a stream counts
every resolved wait as exact).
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
every candidate index; any other is refused with an `ArgumentError`, and
waiting times or classes of another length than the series with a
`DimensionMismatch`. `class` is left unchanged: the waits a `horizon` censors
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
    length(class) == length(τ) ||
        throw(DimensionMismatch("$(length(class)) classes for $(length(τ)) waiting times"))
    length(τ) == length(s) ||
        throw(DimensionMismatch("$(length(τ)) waiting times for $(length(s)) observations"))
    check_classes(class, τ, s)
    class = horizon === nothing ? class : censor_beyond(class, τ, s, horizon, mode)
    acc = class_totals(class)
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
Refuse classes other than those [`classify`](@ref) gives `τ` on `s` at the
candidate indices `1:N-1`: right-censored exactly where `τ` is zero,
gap-crossing where a gap starts after `t_n` and before `t_n + τ[n]`, exact
otherwise. One pass over the indices and the gaps, both sorted.
"""
function check_classes(class::AbstractVector{UInt8}, τ::AbstractVector{Tt},
        s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    times, gaps = s.times, s.gaps
    g = 1
    for n in 1:(length(τ) - 1)
        t_n = times[n]
        while g <= length(gaps) && first(gaps[g]) <= t_n   # first gap starting after t_n
            g += 1
        end
        # first(gaps[g]) - t_n is positive and within the record, so it cannot wrap
        expected = τ[n] == 0 ? CLASS_RIGHT_CENSORED :
                   g <= length(gaps) && first(gaps[g]) - t_n < τ[n] ? CLASS_GAP_CROSSING :
                   CLASS_EXACT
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
    times = s.times
    starts = first.(s.gaps)
    for n in 1:(length(τ) - 1)
        τ[n] > horizon || continue
        if mode === :exact && class[n] == CLASS_GAP_CROSSING
            # the passage may lie in the gap: the wait exceeds the horizon only when
            # the observations before the gap already span it (the lower bound of
            # `classify`)
            # a gap follows t_n: the classes have passed `check_classes`
            t_n = times[n]
            g = searchsortedfirst(starts, t_n + one(Tt))
            last_observation_before(times, starts[g]) - t_n >= horizon || continue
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

Histogram of the censoring times of the candidate indices (`1:N-1`) of `s` that
the distribution of `mode` does not count, so that the distribution and the
histogram form a right-censored sample. In `:elapsed` mode these are the indices
without an observed passage, censored at the elapsed time to the end of the
record, ``t_N - t_n``, whatever the gaps. In `:exact` mode they are the
gap-crossing and the right-censored indices, censored at the end of the stretch
observed before the first gap after the index, one time unit before the gap
starts (or at ``t_N - t_n`` without a later gap): an exact wait is one that ends
within that stretch, given that the record is complete outside its gaps, as the
classes assume. For a gap that starts one unit after an observation, as every
detected gap does, the censoring time is the lower bound of [`classify`](@ref);
for a declared gap that starts later it is longer. The sample is non-informatively
censored, as Kaplan–Meier and similar estimators require, only when the gaps
and the end of the record depend neither on the values nor on the times of the
observations: on a regular sampling grid whose missing samples are unrelated to
the values, and for gaps declared from schedules or closures without detection
from the spacing. It is informative, whatever censoring time is chosen from the
record, when gaps are detected from the spacing of an event-driven record (a
detected gap starts one unit after the last event, and a declared closure
merges into it), at the end of such a record, whose last observation is an
event, and after pruning that keeps the slot (`clip_*` with `splice = false`),
whose gaps follow the values; the bounds of [`classify`](@ref) remain valid there.
Returns the distinct times in increasing order and their counts. Another `mode`
is refused with an `ArgumentError`.
"""
function censoring_counts(class::AbstractVector{UInt8},
        s::QuantizedSeries{Tv, Tt}, mode::Symbol) where {Tv, Tt}
    times = s.times
    starts = first.(s.gaps)
    candidates = 1:(length(class) - 1)
    # end of the stretch observed before the first gap after t_n; the gap starts after
    # t_n, so the difference is at least zero and within the record
    function stretch_end(n)
        g = searchsortedfirst(starts, times[n] + one(Tt))
        return g <= length(starts) ? (starts[g] - times[n]) - one(Tt) :
               times[end] - times[n]
    end
    bounds = if mode === :exact
        Tt[stretch_end(n) for n in candidates if class[n] != CLASS_EXACT]
    elseif mode === :elapsed
        Tt[times[end] - times[n] for n in candidates if class[n] == CLASS_RIGHT_CENSORED]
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
time unit, evaluated exactly on the union of their integer supports; `NaN`
when either is empty.
"""
function ks_distance(a::WaitingTimeDistribution, b::WaitingTimeDistribution)
    a.time_unit === b.time_unit || throw(ArgumentError(
        "distributions on different time units (:$(a.time_unit), :$(b.time_unit))",
    ))
    (isempty(a.support) || isempty(b.support)) && return NaN
    i = j = 1
    Fa = Fb = D = 0.0
    while i <= length(a.support) || j <= length(b.support)
        k = min(i <= length(a.support) ? a.support[i] : typemax(Int64),
            j <= length(b.support) ? b.support[j] : typemax(Int64))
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
