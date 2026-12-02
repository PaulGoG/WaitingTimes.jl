# Search kernels. Every kernel writes τ[n] for each index into its own slot
# (sentinel 0 = no observed passage), so results are deterministic and
# comparable with == across kernels and backends.

"""
    AbstractSearch

Supertype of the search kernels. A kernel `K <: AbstractSearch` implements
`waiting_times!(τ, s, δ, alg::K; workspace)`, `workspace(alg::K, s)` and
`workspace_bytes(alg::K, s)`, and its results equal those of
[`NaiveSearch`](@ref), the reference kernel, bit for bit.
"""
abstract type AbstractSearch end

"""
    NaiveSearch(; chunk_size = 4096)

Direct evaluation of the definition: for each index scan forward until the
first value at least `δ` above it. Cost ``O(\\sum_n (m_n - n))`` element
comparisons, where ``m_n`` is the position at which the scan from index ``n``
stops: its passage, or the end ``N`` of the record when it is right-censored
(on a sample index without missing samples, ``m_n - n = \\tau_n`` for an index
with a passage and ``N - n`` for a right-censored one); worst case
``O(N^2)``. It is the reference kernel every other kernel is checked
against.
Indices are processed in chunks of `chunk_size` under dynamic scheduling,
because the cost per index is heavy-tailed.
"""
struct NaiveSearch <: AbstractSearch
    chunk_size::Int
    function NaiveSearch(; chunk_size::Integer = 4096)
        chunk_size >= 1 ||
            throw(ArgumentError("chunk_size must be positive, got $chunk_size"))
        return new(Int(chunk_size))
    end
end

"""
    GuardedSearch(; chunk_size = 4096)

The naive scan preceded by an O(1) censoring test: with the suffix maximum
``M_n = \\max_{m \\ge n} q_m`` computed once per series, an index whose target
exceeds ``M_{n+1}`` has no passage and is skipped. Nothing else differs from
[`NaiveSearch`](@ref).
"""
struct GuardedSearch <: AbstractSearch
    chunk_size::Int
    function GuardedSearch(; chunk_size::Integer = 4096)
        chunk_size >= 1 ||
            throw(ArgumentError("chunk_size must be positive, got $chunk_size"))
        return new(Int(chunk_size))
    end
end

"""
    SearchWorkspace{Tv}

Series-level precomputation reused across thresholds.

$(TYPEDFIELDS)
"""
struct SearchWorkspace{Tv <: Integer}
    "values the workspace was built on"
    values::Vector{Tv}
    "``M_n = \\max_{m \\ge n} q_m``"
    suffix_maximum::Vector{Tv}
end

"""
    SearchWorkspace(q::Vector{<:Integer})

Workspace of the guarded scan on the values `q`: the array itself, by which a
kernel recognises the series, and its suffix maxima.
"""
function SearchWorkspace(q::Vector{Tv}) where {Tv <: Integer}
    SearchWorkspace{Tv}(q, suffix_maximum(q))
end

"""
$(TYPEDSIGNATURES)

Suffix maxima ``M_n = \\max_{m \\ge n} q_m`` of the values.
"""
function suffix_maximum(q::AbstractVector{Tv}) where {Tv}
    N = length(q)
    M = Vector{Tv}(undef, N)
    N == 0 && return M
    @inbounds M[N] = q[N]
    @inbounds for n in (N - 1):-1:1
        M[n] = max(q[n], M[n + 1])
    end
    return M
end

"""
    workspace(alg::AbstractSearch, s::QuantizedSeries)

Series-level precomputation of `alg` on `s`, reused across thresholds:
`nothing` for [`NaiveSearch`](@ref) and [`StreamingSearch`](@ref), the suffix
maxima (`SearchWorkspace`) for [`GuardedSearch`](@ref), a `MaxTree` for
[`SegmentTreeSearch`](@ref), a `FenwickWorkspace` for [`FenwickSweep`](@ref),
and the device-resident arrays for [`DeviceSearch`](@ref). A kernel refuses a
workspace built on another values array (and, for the device kernel, another
times array) with an `ArgumentError`; the host kernels throw a `TypeError` from
their keyword instead when the workspace holds another element type than the
series. The check is by identity, so a workspace
stays valid only while that array is not mutated in place, and a series derived
by [`declare_gaps`](@ref) or another constructor that copies the values holds
another array, for which the workspace is built again.
"""
workspace(::NaiveSearch, ::QuantizedSeries) = nothing
workspace(::GuardedSearch, s::QuantizedSeries) = SearchWorkspace(s.values)

"""
    workspace_bytes(alg::AbstractSearch, s::QuantizedSeries)::Int

Bytes of working memory of `alg` on `s` beyond the series and the result, as
`estimate_memory_bytes` counts them: the workspace, the worst-case pending heap
for [`StreamingSearch`](@ref) (whose workspace is `nothing`), the backend arrays
for [`DeviceSearch`](@ref).
"""
function workspace_bytes end
workspace_bytes(::NaiveSearch, ::QuantizedSeries) = 0
workspace_bytes(::GuardedSearch, s::QuantizedSeries{Tv}) where {Tv} = length(s) * sizeof(Tv)

"""
$(TYPEDSIGNATURES)

[`Threshold`](@ref) of `s` from a real value or decimal string on the grid of
`s`, in the unit of the series values.
"""
threshold(δ::Union{Real, AbstractString}, s::QuantizedSeries) = threshold(δ, s.digits)

"""
$(TYPEDSIGNATURES)

Verify that `δ` lives on the grid of `s` and that neither `d` nor `q_n + d` can
overflow the value type (`OverflowError` otherwise); return `d` as the value type
of `s`.
"""
function check_threshold(s::QuantizedSeries{Tv}, δ::Threshold) where {Tv}
    δ.digits == s.digits || throw(ArgumentError(
        "threshold has $(δ.digits) digits, series has $(s.digits)",
    ))
    # below a negative maximum the headroom exceeds the type: then only d must fit
    headroom, wrapped = Base.Checked.sub_with_overflow(typemax(Tv), maximum(s.values))
    δ.d <= (wrapped ? typemax(Tv) : headroom) || throw(OverflowError(
        "threshold $(format_threshold(δ)) exceeds the headroom of $Tv values; rebuild the " *
        "series with narrow = false",
    ))
    return Tv(δ.d)
end

@inline function scan_forward(q::AbstractVector{Tv}, t::AbstractVector{Tt}, i::Int, d::Tv,
        stop::Int) where {Tv, Tt}
    target = q[i] + d
    @inbounds for j in (i + 1):stop
        q[j] >= target && return t[j] - t[i]
    end
    return zero(Tt)
end

"""
    waiting_times!(τ, s::QuantizedSeries, δ::Threshold, alg::AbstractSearch;
                   workspace = nothing) -> τ

Waiting times of every index of `s` at threshold `δ` into `τ` (length `N`),
in the time unit of `s` and of the element type of `s.times`, with `0` where
no passage is observed. `workspace` is built on demand for kernels that need
one; a workspace passed in must be `workspace(alg, s)` of this series, which
is checked by the identity of the values array: an `ArgumentError` otherwise,
or, for the host kernels, a `TypeError` from the keyword when the workspace
holds another element type; the device kernel also checks the times array and
always throws an `ArgumentError`.
"""
function waiting_times!(τ::AbstractVector{Tt}, s::QuantizedSeries{Tv, Tt}, δ::Threshold,
        alg::NaiveSearch; workspace = nothing) where {Tv, Tt}
    q, t = s.values, s.times
    N = length(q)
    length(τ) == N || throw(DimensionMismatch("τ has length $(length(τ)), series has $N"))
    d = check_threshold(s, δ)
    τ[N] = zero(Tt)
    tforeach(1:(N - 1); chunksize = alg.chunk_size) do i
        @inbounds τ[i] = scan_forward(q, t, i, d, N)
    end
    return τ
end

function waiting_times!(τ::AbstractVector{Tt}, s::QuantizedSeries{Tv, Tt}, δ::Threshold,
        alg::GuardedSearch; workspace::Union{Nothing, SearchWorkspace{Tv}} = nothing) where {
        Tv, Tt}
    q, t = s.values, s.times
    N = length(q)
    length(τ) == N || throw(DimensionMismatch("τ has length $(length(τ)), series has $N"))
    d = check_threshold(s, δ)
    ws = workspace === nothing ? WaitingTimes.workspace(alg, s) : workspace
    ws.values === q || throw(ArgumentError("workspace was built on another series"))
    M = ws.suffix_maximum
    τ[N] = zero(Tt)
    tforeach(1:(N - 1); chunksize = alg.chunk_size) do i
        @inbounds τ[i] = q[i] + d > M[i + 1] ? zero(Tt) : scan_forward(q, t, i, d, N)
    end
    return τ
end

"""
$(TYPEDSIGNATURES)

Allocating form of [`waiting_times!`](@ref): returns a vector of the element
type of `s.times`, in the time unit of `s`. `δ` may be a [`Threshold`](@ref),
a real value in the unit of the series values or a decimal string, both on the
grid of `s`; `alg` defaults to [`SegmentTreeSearch`](@ref).

```jldoctest
julia> s = QuantizedSeries([1, 3, 2, 5, 4, 4, 6], 0);

julia> waiting_times(s, 3) == [3, 5, 1, 0, 0, 0, 0]
true
```
"""
function waiting_times(s::QuantizedSeries{Tv, Tt}, δ::Threshold,
        alg::AbstractSearch = SegmentTreeSearch(); workspace = nothing) where {Tv, Tt}
    τ = Vector{Tt}(undef, length(s))
    return waiting_times!(τ, s, δ, alg; workspace = workspace)
end
function waiting_times(s::QuantizedSeries, δ::Union{Real, AbstractString},
        alg::AbstractSearch = SegmentTreeSearch(); kwargs...)
    waiting_times(s, threshold(δ, s), alg; kwargs...)
end

"""
$(TYPEDSIGNATURES)

Number of element comparisons a forward scan performs to reproduce the result
`τ` on `s`: an index resolved at position ``m`` costs ``m - n``; a
right-censored index costs ``N - n`` under [`NaiveSearch`](@ref) and nothing
under the guarded kernels (`guarded = true`), whose suffix-maximum test settles
it in ``O(1)``. Positions are recovered from the time axis, so the count is in
index units for any time unit of `s`. This is the cost model that bounds a
reference check before it is launched.
"""
function scan_work(τ::AbstractVector{Tt}, s::QuantizedSeries{Tv, Tt};
        guarded::Bool = false) where {Tv, Tt}
    t = s.times
    N = length(t)
    length(τ) == N || throw(DimensionMismatch("τ has length $(length(τ)), series has $N"))
    work = 0
    @inbounds for n in 1:(N - 1)
        if τ[n] > 0
            work += searchsortedfirst(t, t[n] + τ[n]) - n
        elseif !guarded
            work += N - n
        end
    end
    return work
end
