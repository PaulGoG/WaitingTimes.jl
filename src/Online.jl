# Online estimation: one streaming state and one accumulator per threshold,
# fed with raw (time, value) samples, for embedding in real-time pipelines.

"""
    OnlineWaitingTimes(deltas, digits; time_unit = :sample, value_type = Int64,
                       time_type = Int64, late_policy = :error,
                       upper_bound = nothing, bound_policy = :error, horizon = nothing)

Online estimator of the waiting-time distributions of a scalar stream at
several thresholds. Samples arrive as `(t, x)` with an integer time `t` in
`time_unit` and a real value `x`; `x` is quantised to the `digits` grid and
fed to one [`StreamingState`](@ref) per threshold, whose resolved waits are
counted by a [`DistributionAccumulator`](@ref).

Memory is set by the pending indices, not stored samples. Their number
grows with the stream wherever a fraction of the indices never resolves (a
downward drift, bounded values at thresholds near their range; see
[`StreamingState`](@ref)). `upper_bound`, a real value, declares the largest
attainable value: indices whose target lies above it cannot resolve and are
counted as censored on arrival, and the results are unchanged. This bounds
the memory for bounded values near their range, not under a drift, whose
unreached targets lie below any bound. `horizon`, in `time_unit`, evicts
indices pending longer than it as censored and bounds the memory in either
case; the distributions then carry the horizon and, on a series without gaps,
equal `empirical_distribution(τ, δ, s; horizon)` of the batch evaluation.

`late_policy` governs a sample whose time does not exceed the previous one
(a late print on an interleaved tape): `:error` throws, `:skip` counts it in
`n_late` and ignores it. `bound_policy` governs a value above `upper_bound`,
`Inf` and values beyond the value type included: `:error` throws, `:skip`
counts it in `n_above_bound` and treats it as a missing observation (on a
sample-indexed stream it keeps its index). Below the bound, a non-finite value
or one beyond the `Int64` grid raises an `ArgumentError`, and a value beyond the
value type an `OverflowError`.

Feed with `push!(est, t, x)` with the time of every observation, or on a
sample-indexed stream with `push!(est, x)` and `push!(est, missing)` for a
missing sample, which advances the index so that time passes through it.
Waiting times are of `time_type`: under a horizon a wait beyond
`typemax(time_type)` is evicted with the other waits beyond the horizon;
without one, a sample that would resolve such a wait raises an
`OverflowError` and leaves the estimator unchanged. Read with [`snapshot`](@ref) (the distributions so far), [`pending`](@ref) and
[`status`](@ref).

$(TYPEDFIELDS)
"""
mutable struct OnlineWaitingTimes{Tv <: Integer, Tt <: Integer}
    "decimal digits of the grid"
    const digits::Int
    "time unit, one of `TIME_UNITS`"
    const time_unit::Symbol
    "thresholds in the order given"
    const thresholds::Vector{Threshold}
    "one streaming state per threshold"
    const states::Vector{StreamingState{Tv, Tt}}
    "one distribution accumulator per threshold"
    const accumulators::Vector{DistributionAccumulator{Tt}}
    "`:error` or `:skip`, for a sample with a non-increasing time"
    const late_policy::Symbol
    "declared upper bound on the grid, `nothing` when none"
    const upper_bound::Union{Nothing, Tv}
    "`:error` or `:skip`, for a value above the upper bound"
    const bound_policy::Symbol
    "samples accepted"
    n_seen::Int
    "samples rejected for a non-increasing time"
    n_late::Int
    "samples rejected for a value above the upper bound"
    n_above_bound::Int
    "missing samples of a sample-indexed stream (`push!(est, missing)`)"
    n_missing::Int
    "time of the last accepted sample"
    last_time::Tt
end

function OnlineWaitingTimes(deltas::AbstractVector, digits::Integer;
        time_unit::Symbol = :sample, value_type::Type{Tv} = Int64,
        time_type::Type{Tt} = Int64, late_policy::Symbol = :error,
        upper_bound::Union{Nothing, Real} = nothing, bound_policy::Symbol = :error,
        horizon::Union{Nothing, Integer} = nothing) where {Tv <: Integer, Tt <: Integer}
    isempty(deltas) && throw(ArgumentError("at least one threshold is required"))
    time_unit in TIME_UNITS ||
        throw(ArgumentError("time_unit must be one of $(TIME_UNITS), got :$time_unit"))
    late_policy in (:error, :skip) ||
        throw(ArgumentError("late_policy must be :error or :skip, got :$late_policy"))
    bound_policy in (:error, :skip) ||
        throw(ArgumentError("bound_policy must be :error or :skip, got :$bound_policy"))
    thresholds = Threshold[threshold(δ, digits) for δ in deltas]
    allunique(thresholds) || throw(ArgumentError("thresholds must be distinct"))
    ub = upper_bound === nothing ? nothing :
         grid_value(Tv, check_digits(digits), upper_bound)
    states = [StreamingState{Tv, Tt}(δ; upper_bound = ub, horizon) for δ in thresholds]
    accumulators = [DistributionAccumulator{Tt}() for _ in thresholds]
    return OnlineWaitingTimes{Tv, Tt}(check_digits(digits), time_unit, thresholds, states,
        accumulators, late_policy, ub, bound_policy, 0, 0, 0, 0, zero(Tt))
end

"""
Whether the real value `x` lies above the declared upper bound on the grid of
the estimator: `quantize(x, digits) > upper_bound`, also for `Inf` and for
values beyond the value type or the `Int64` grid, which `quantize` and
`grid_value` refuse. `NaN` and `-Inf` lie above no bound.
"""
function above_bound(est::OnlineWaitingTimes, x::Real)
    ub = est.upper_bound
    (ub === nothing || isnan(x)) && return false
    isinf(x) && return x > 0
    scaled = round(Float64(x); digits = est.digits) * 10.0^est.digits
    abs(scaled) < 9.0e18 || return scaled > 0
    return round(Int64, scaled) > ub
end

"quantise one real value to the grid of the estimator, as `quantize` does"
grid_value(est::OnlineWaitingTimes{Tv}, x::Real) where {Tv} = grid_value(Tv, est.digits, x)
function grid_value(::Type{Tv}, digits::Integer, x::Real) where {Tv <: Integer}
    q = quantize(x, digits)
    (typemin(Tv) <= q <= typemax(Tv)) ||
        throw(OverflowError("value $x does not fit the value type $Tv"))
    return Tv(q)
end

"""
$(TYPEDSIGNATURES)

Feed the sample `(t, x)`; returns the number of waiting times resolved across
all thresholds. A time not exceeding the last accepted one follows
`late_policy`, a value above the upper bound `bound_policy`.
"""
function Base.push!(est::OnlineWaitingTimes{Tv, Tt}, t::Integer, x::Real) where {Tv, Tt}
    if est.n_seen > 0 && t <= est.last_time
        est.late_policy === :error && throw(ArgumentError(
            "time $t does not exceed the last accepted time $(est.last_time)",
        ))
        est.n_late += 1
        return 0
    end
    # the bound is tested on the real value, so that a value above it is skipped
    # also when it does not fit the value type
    ub = est.upper_bound
    if above_bound(est, x)
        est.bound_policy === :error && throw(ArgumentError(
            "value $x at time $t exceeds the declared upper bound $(ub / 10.0^est.digits)",
        ))
        est.n_above_bound += 1
        return 0
    end
    q = grid_value(est, x)
    # without a bound an overflowing target is an error: raise it before any state is fed
    if ub === nothing
        d_max = Tv(maximum(δ -> δ.d, est.thresholds))
        q <= typemax(Tv) - d_max || throw(OverflowError(
            "value $x plus the largest threshold overflows the value type $Tv",
        ))
    end
    # a time beyond the time type (`InexactError`) or a wait that does not fit it
    # (`OverflowError`, at any threshold) is refused before any state is fed
    foreach(state -> check_waits(state, Tt(t), q), est.states)
    resolved = 0
    for (state, acc) in zip(est.states, est.accumulators)
        resolved += feed!((_, τ) -> push!(acc, τ), state, Tt(t), q, false)
    end
    est.n_seen += 1
    est.last_time = Tt(t)
    return resolved
end

"""
    push!(est::OnlineWaitingTimes, x::Union{Real, Missing}) -> Int

Feed the value `x` at the next sample index (`time_unit = :sample`). A
`missing` value advances the index without an observation, so the elapsed
time of later waits counts the missing sample as in the batch evaluation
(where a missing row keeps its slot); it is counted in `n_missing`.
"""
function Base.push!(est::OnlineWaitingTimes, x::Real)
    est.time_unit === :sample ||
        throw(ArgumentError("a time is required for time_unit = :$(est.time_unit)"))
    return push!(est, est.n_seen + est.n_above_bound + est.n_missing + 1, x)
end

function Base.push!(est::OnlineWaitingTimes, ::Missing)
    est.time_unit === :sample || throw(ArgumentError(
        "a missing sample advances a sample-indexed stream only; on time_unit = :$(est.time_unit) feed push!(est, t, x) with the times of the observations",
    ))
    est.n_missing += 1
    return 0
end

"""
$(TYPEDSIGNATURES)

Feed every `(t, x)` pair of the iterables in order; returns the total number
of waiting times resolved.
"""
function Base.append!(est::OnlineWaitingTimes, times, values)
    total = 0
    for (t, x) in zip(times, values)
        total += push!(est, t, x)
    end
    return total
end

"""
$(TYPEDSIGNATURES)

Number of indices awaiting a passage (within the horizon, when one is set), per
threshold in threshold order; the latest sample is among them unless its target
exceeds `upper_bound`.
"""
pending(est::OnlineWaitingTimes) = [pending(state) for state in est.states]

"""
$(TYPEDSIGNATURES)

The distributions accumulated so far, one [`WaitingTimeDistribution`](@ref)
per threshold in threshold order; each carries the accounting of its state:
resolved indices as exact, pending, evicted and unreachable ones as
right-censored.
"""
function snapshot(est::OnlineWaitingTimes)
    return [empirical_distribution(acc, state; time_unit = est.time_unit)
            for (acc, state) in zip(est.accumulators, est.states)]
end

"""
$(TYPEDSIGNATURES)

Per-threshold status as a vector of named tuples `(delta, n_seen, resolved,
pending, evicted, unreachable, mean_waiting_time)`: `delta` is the fixed-decimal
string, `evicted` counts indices censored at the horizon, `unreachable` those
whose target exceeds the upper bound, and `mean_waiting_time` is in `time_unit`.
"""
function status(est::OnlineWaitingTimes)
    return [(delta = format_threshold(δ), n_seen = est.n_seen,
                resolved = state.n_resolved,
                pending = pending(state),
                evicted = state.n_evicted,
                unreachable = state.n_unreachable,
                mean_waiting_time = mean_waiting_time(acc))
            for (δ, state, acc) in zip(est.thresholds, est.states, est.accumulators)]
end

"""
$(TYPEDSIGNATURES)

Mean of the waiting times accumulated so far (`NaN` when none).
"""
function mean_waiting_time(acc::DistributionAccumulator)
    K = nsamples(acc)
    K == 0 && return NaN
    return sum(Float64(k) * c for (k, c) in acc.counts) / K
end

function Base.show(io::IO, est::OnlineWaitingTimes{Tv, Tt}) where {Tv, Tt}
    print(io, "OnlineWaitingTimes{", Tv, ",", Tt, "}(", length(est.thresholds),
        " thresholds, digits = ", est.digits, ", unit = :", est.time_unit, ", ",
        est.n_seen, " samples, ", est.n_late, " late, ",
        est.upper_bound === nothing ? "" : "$(est.n_above_bound) above bound, ",
        "pending = ", sum(pending(est)), ")")
end
