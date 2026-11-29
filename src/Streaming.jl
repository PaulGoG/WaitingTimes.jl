# Streaming search: pending indices wait in a heap keyed by their target value;
# every arriving sample resolves all pending indices whose target it reaches.
# One pass, no lookahead, so it is the kernel for live pipelines and, replayed
# over a stored record, a batch kernel independent of the two trees.

"""
    StreamingSearch()

Online kernel. Pending indices are kept in a min-heap keyed by their target
``q_n + d``; when sample ``(t_m, q_m)`` arrives every pending index whose
target is at most ``q_m`` resolves with ``\\tau = t_m - t_n``, then index `m`
joins the heap. Each index is pushed and popped once: ``O(N \\log N)`` per
threshold in a single pass without lookahead. The heap contents are, at any
instant, the indices without an observed passage so far. Replayed over a
stored record the result equals [`NaiveSearch`](@ref) bit for bit, on every
prefix.
"""
struct StreamingSearch <: AbstractSearch end

workspace(::StreamingSearch, ::QuantizedSeries) = nothing
function workspace_bytes(::StreamingSearch, s::QuantizedSeries{Tv, Tt}) where {Tv, Tt}
    length(s) * (sizeof(Tv) + 8 + sizeof(Tt))
end

"heap length below which a state with a horizon is never compacted"
const MIN_COMPACTION = 1024

"""
    StreamingState{Tv,Tt}

Mutable state of an online evaluation at one threshold. Feed samples with
[`update!`](@ref); pending indices are those not yet resolved.

Without options the pending set grows as ``E[\\min(\\tau, t)]`` after ``t``
samples: logarithmically for independent continuous values at ``\\delta = 0``
(faster at ``\\delta > 0``, by an amount set by their upper tail), as
``\\sqrt{t}`` for a random walk, and linearly when a fraction of the indices
never resolves (a downward drift, or bounded values at a threshold near their
range). `upper_bound` declares the largest attainable value on the grid: an
index whose target exceeds it cannot resolve and is counted as censored on
arrival instead of being stored, which leaves every result unchanged as long
as the data respect the bound. It bounds the pending set in the second case
only: under a drift the unreached targets lie below any bound. `horizon` is
the longest wait, in time units, kept pending, and bounds the pending set in
either case: an index older than the horizon is evicted and counted as
censored, so resolved waits satisfy ``\\tau \\le H`` and the heap holds at most
twice the largest number of samples that have fallen within one horizon, or
`MIN_COMPACTION` entries, whichever is larger.

Waiting times are differences of times of type `Tt`. A pending index whose wait
would exceed `typemax(Tt)` lies beyond any horizon and is evicted; without a
horizon, a sample that would resolve such an index raises an `OverflowError`
and leaves the state as it was.

$(TYPEDFIELDS)
"""
mutable struct StreamingState{Tv <: Integer, Tt <: Integer}
    "threshold on the grid"
    const delta::Threshold
    "largest attainable value on the grid, `nothing` when undeclared"
    const upper_bound::Union{Nothing, Tv}
    "longest wait kept pending, in time units; `nothing` for none"
    const horizon::Union{Nothing, Tt}
    "pending indices as `(target, index, time)`"
    pending::BinaryMinHeap{Tuple{Tv, Int, Tt}}
    "samples seen so far"
    n_seen::Int
    "time of the last sample"
    last_time::Tt
    "time of the first sample"
    first_time::Tt
    "indices resolved so far"
    n_resolved::Int
    "indices whose target exceeds `upper_bound`, censored on arrival"
    n_unreachable::Int
    "indices evicted at the horizon without a passage"
    n_evicted::Int
    "heap length at which expired entries are next removed"
    compact_at::Int
end

"""
$(TYPEDSIGNATURES)

Fresh state for threshold `δ` with value type `Tv` and time type `Tt`;
`upper_bound` is on the integer grid, `horizon` in time units.
`StreamingState(s, δ; upper_bound, horizon)` takes `Tv` and `Tt` from the
series `s`.
"""
function StreamingState{Tv, Tt}(
        δ::Threshold; upper_bound::Union{Nothing, Integer} = nothing,
        horizon::Union{Nothing, Integer} = nothing) where {Tv <: Integer, Tt <: Integer}
    horizon === nothing || horizon >= 1 ||
        throw(ArgumentError("horizon must be at least 1, got $horizon"))
    δ.d <= typemax(Tv) || throw(ArgumentError(
        "threshold $(format_threshold(δ)) exceeds the value type $Tv",
    ))
    ub = upper_bound === nothing ? nothing : Tv(upper_bound)
    H = horizon === nothing ? nothing : Tt(horizon)
    return StreamingState{Tv, Tt}(δ, ub, H,
        BinaryMinHeap{Tuple{Tv, Int, Tt}}(), 0, zero(Tt), zero(Tt), 0, 0, 0, MIN_COMPACTION)
end
function StreamingState(s::QuantizedSeries{Tv, Tt}, δ::Threshold; kwargs...) where {Tv, Tt}
    StreamingState{Tv, Tt}(δ; kwargs...)
end

"""
$(TYPEDSIGNATURES)

Number of indices awaiting a passage (within the horizon, when one is set).
With a horizon, expired entries are evicted first and counted in `n_evicted`.
"""
function pending(state::StreamingState)
    state.horizon === nothing || compact!(state)
    return length(state.pending)
end

"""
$(TYPEDSIGNATURES)

Remove the pending indices older than the horizon at the time of the last
sample and count them as evicted. Called by [`pending`](@ref) and by
[`update!`](@ref) once the heap has doubled since the previous compaction and
holds at least `MIN_COMPACTION` entries, so the cost is amortised
``O(\\log h)`` per sample, ``h`` the heap length.
"""
function compact!(state::StreamingState{Tv, Tt}) where {Tv, Tt}
    H = state.horizon
    H === nothing && return state
    entries = extract_all!(state.pending)
    n_before = length(entries)
    t = state.last_time
    filter!(e -> within_horizon(t, e[3], H), entries)
    state.n_evicted += n_before - length(entries)
    state.pending = BinaryMinHeap{Tuple{Tv, Int, Tt}}(entries)
    state.compact_at = max(2 * length(entries), MIN_COMPACTION)
    return state
end

"""
$(TYPEDSIGNATURES)

Feed the sample `(t, q)` to the state; `f(n, τ)` is called for every index
`n` resolved by this sample with its waiting time `τ`. Times must strictly
increase between calls, and `q` must not exceed a declared upper bound.
Returns the number of indices resolved.
"""
function update!(f, state::StreamingState{Tv, Tt}, t::Tt, q::Tv) where {Tv, Tt}
    return feed!(f, state, t, q, true)
end

# `update!`; `checked = false` skips `check_waits`, for a caller that has run it on
# this sample already
function feed!(f, state::StreamingState{Tv, Tt}, t::Tt, q::Tv, checked::Bool) where {Tv, Tt}
    state.n_seen > 0 && t <= state.last_time &&
        throw(ArgumentError(
            "times must strictly increase; got $t after $(state.last_time)",
        ))
    d = Tv(state.delta.d)   # fits by construction
    ub, H = state.upper_bound, state.horizon
    ub === nothing || q <= ub ||
        throw(ArgumentError("value $q exceeds the declared upper bound $ub"))
    # a target beyond the value type lies above any declared bound
    target, overflowed = Base.Checked.add_with_overflow(q, d)
    overflowed && ub === nothing &&
        throw(OverflowError(
            "value $q plus threshold $(format_threshold(state.delta)) overflows $Tv",
        ))
    checked && check_waits(state, t, q)
    heap = state.pending
    resolved = 0
    while !isempty(heap) && first(heap)[1] <= q
        _, n, t_n = pop!(heap)
        if H === nothing || within_horizon(t, t_n, H)
            f(n, t - t_n)
            resolved += 1
        else
            state.n_evicted += 1
        end
    end
    state.n_seen == 0 && (state.first_time = t)
    state.n_seen += 1
    state.last_time = t
    state.n_resolved += resolved
    if !overflowed && (ub === nothing || target <= ub)
        push!(heap, (target, state.n_seen, t))
    else
        state.n_unreachable += 1
    end
    H === nothing || length(heap) < state.compact_at || compact!(state)
    return resolved
end

# a wait t - t_n beyond typemax(Tt) is also beyond any horizon H::Tt
function within_horizon(t::Tt, t_n::Tt, H::Tt) where {Tt}
    τ, wrapped = Base.Checked.sub_with_overflow(t, t_n)
    return !wrapped && τ <= H
end

"""
$(TYPEDSIGNATURES)

Without a horizon, raise an `OverflowError` when the sample `(t, q)` would
resolve a pending index whose waiting time does not fit `Tt`; the state is left
as it was. Under a horizon such an index is evicted instead, and nothing is
checked.
"""
function check_waits(state::StreamingState{Tv, Tt}, t::Tt, q::Tv) where {Tv, Tt}
    state.horizon === nothing && state.n_seen > 0 || return nothing
    # every pending time lies at or after the first, so within typemax(Tt) of it no
    # wait wraps; beyond, the indices this sample resolves are looked at
    Base.Checked.sub_with_overflow(t, state.first_time)[2] || return nothing
    heap = state.pending
    resolvable = Tuple{Tv, Int, Tt}[]
    while !isempty(heap) && first(heap)[1] <= q
        push!(resolvable, pop!(heap))
    end
    foreach(e -> push!(heap, e), resolvable)
    for (_, n, t_n) in resolvable
        Base.Checked.sub_with_overflow(t, t_n)[2] && throw(OverflowError(
            "the waiting time of index $n from time $t_n to $t does not fit $Tt",
        ))
    end
    return nothing
end

"""
$(TYPEDSIGNATURES)

Feed the sample `(t, q)` and return the resolved `(index, τ)` pairs.
"""
function update!(state::StreamingState{Tv, Tt}, t::Tt, q::Tv) where {Tv, Tt}
    out = Tuple{Int, Tt}[]
    update!((n, τ) -> push!(out, (n, τ)), state, t, q)
    return out
end

"""
    DistributionAccumulator{Tt}

Incremental counts of waiting times for online evaluation; feed it with
`push!` or through [`update!`](@ref) and turn it into a
[`WaitingTimeDistribution`](@ref) with [`empirical_distribution`](@ref).

$(TYPEDFIELDS)
"""
struct DistributionAccumulator{Tt <: Integer}
    "occurrences of each waiting time"
    counts::Dict{Tt, Int}
end
function DistributionAccumulator{Tt}() where {Tt <: Integer}
    DistributionAccumulator{Tt}(Dict{Tt, Int}())
end

function Base.push!(acc::DistributionAccumulator{Tt}, τ::Integer) where {Tt}
    τ > 0 || throw(ArgumentError("waiting times are positive, got $τ"))
    acc.counts[Tt(τ)] = get(acc.counts, Tt(τ), 0) + 1
    return acc
end

"""
$(TYPEDSIGNATURES)

Number of waiting times accumulated in `acc`.
"""
nsamples(acc::DistributionAccumulator) = sum(values(acc.counts); init = 0)

"""
$(TYPEDSIGNATURES)

Feed the sample `(t, q)` and push every resolved waiting time into `acc`;
returns the number of indices resolved.
"""
function update!(acc::DistributionAccumulator, state::StreamingState{Tv, Tt}, t::Tt, q::Tv) where {
        Tv, Tt}
    update!((_, τ) -> push!(acc, τ), state, t, q)
end

"""
$(TYPEDSIGNATURES)

Distribution of the waiting times accumulated so far, with the accounting of
the streaming state: candidates are the samples seen but the last, resolved
indices count as exact (gaps are not known to a stream), the rest (pending,
evicted at the horizon, or with a target above the upper bound) are
right-censored.
`time_unit` labels the support (default `:sample`).
"""
function empirical_distribution(
        acc::DistributionAccumulator{Tt}, state::StreamingState{Tv, Tt};
        time_unit::Symbol = :sample) where {Tv, Tt}
    support = sort!(collect(keys(acc.counts)))
    counts = [acc.counts[k] for k in support]
    K = sum(counts; init = 0)
    pmf = K == 0 ? Float64[] : counts ./ K
    cdf = K == 0 ? Float64[] : cumsum(counts) ./ K
    n_candidates = max(state.n_seen - 1, 0)
    n_pending = n_candidates - state.n_resolved
    return WaitingTimeDistribution{Tt}(
        state.delta, time_unit, :elapsed, support,
        counts, pmf, cdf, n_candidates, state.n_resolved, 0, n_pending,
        state.horizon === nothing ? nothing : Int64(state.horizon))
end

function waiting_times!(τ::AbstractVector{Tt}, s::QuantizedSeries{Tv, Tt}, δ::Threshold,
        ::StreamingSearch; workspace = nothing) where {Tv, Tt}
    q, t = s.values, s.times
    N = length(q)
    length(τ) == N || throw(DimensionMismatch("τ has length $(length(τ)), series has $N"))
    check_threshold(s, δ)
    fill!(τ, zero(Tt))
    state = StreamingState{Tv, Tt}(δ)
    sink = (n, τ_n) -> (@inbounds τ[n] = τ_n)
    @inbounds for m in 1:N
        update!(sink, state, t[m], q[m])
    end
    return τ
end
