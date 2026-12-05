# Formulation

## Definition

For an observed series ``\{A_n\}_{n=1}^N`` at strictly increasing integer
times ``\{t_n\}`` and a threshold ``\delta \ge 0``,

```math
\tau_n(\delta) = t_m - t_n, \qquad m = \min\{\, m > n : A_m \ge A_n + \delta \,\},
\qquad n = 1, \dots, N-1 .
```

The comparison is ``\ge``: at ``\delta = 0`` a repeated value ends the wait at
the next equal-or-greater sample. Index ``N`` has no successor and is never a
candidate. An index without such an ``m`` is right-censored and contributes no
waiting time; its count is reported with every distribution.

## Decimal integer grid

The precision parameter is `digits`. Values are quantised once,

```math
q_n = \operatorname{round}\!\left(A_n \cdot 10^{\mathrm{digits}}\right),
```

with the same half-to-even rounding as `round(x; digits)`, so grid assignment
equals the rounding of the original analysis. Thresholds are integers
``d = \delta \cdot 10^{\mathrm{digits}}``, validated to be exact. After
quantisation no floating-point arithmetic occurs in any kernel on any backend:
every kernel writes the same result vector and equivalence is tested with
`==`. A threshold is stored as its integer and rendered as a fixed-decimal
string with exactly `digits` decimals (`delta=0.0005`), so matching
thresholds across files is integer matching.

## Time axis, missing samples and gaps

`t_n` is the sample index by default, a regular cadence read from a timestamp
column (`:hour`, `:day`, …), or raw irregular time stamps (`:nanosecond`
since the UNIX epoch for tick data). Irregular spacing is accepted as such.
Equal time stamps are resolved only by an explicit, recorded step
(`tie_policy`).

Semantics follow the original analysis: the search runs over the observed
samples and time passes through missing samples and data gaps, so a waiting
time is the *elapsed* time to the first observed passage. Every observation
is used. Gaps (runs of missing samples, declared intervals from schedules or
quality logs, or intervals detected by a threshold) are stored with the
series and reported; they never alter a waiting time. The classification
[`classify`](@ref) qualifies every index as exact, gap-crossing (a gap lies
between the index and its observed passage, so the true waiting time is only
bracketed) or right-censored, and the distribution records the three counts.
An `:exact` mode that keeps only exact waits exists for comparison studies
and is not the default.

## Observation record

Two declarations state how the source was observed
([Configuration](configuration.md)). A sampling step ``Δ``
(`[input].sampling_step`) states that every sample of the source, observed or
not, lies on the lattice ``t_1 + Δ\mathbb{Z}``; it is validated on the
spacings, each of which must be a multiple of ``Δ``. Without it every time
unit may hold a sample. An observation span ``[a, b)`` (`span` in the file of
declared gaps) states the interval over which the source was observed; by
default it runs from the first observation to one time unit after the last.
Gaps lie inside the span and contain no observation.

The observable set is the set of lattice instants of the span that lie in no
gap; every observation belongs to it, and a gap that hides no lattice instant
changes nothing but the gap table. Its maximal runs of consecutive instants
are the stretches of observed time, the segments of
[`segment_table`](@ref WaitingTimes.segment_table), each with its number of
lattice instants (`positions`) and of observations (`length`). The gap list
asserts that an observable instant without an observation held nothing to
observe. With detection this is the statement that a silence longer than the
cadence is unobserved time; without detection, that the record is complete
outside the declared gaps.

The horizon ``C_n`` of a candidate ``n`` is the elapsed time from ``t_n`` to
the last instant of the stretch that holds it, a multiple of ``Δ``. A passage
at or before ``t_n + C_n`` is observed, so with ``T`` the true wait (the first
passage among observed and unobserved samples) and ``\tau`` the observed one,
[`classify`](@ref) assigns

| Class | Condition | Bound on ``T`` |
|---|---|---|
| exact | ``0 < \tau \le C_n`` | ``T = \tau`` |
| gap-crossing | ``\tau > C_n`` | ``C_n < T \le \tau`` |
| right-censored | no observed passage | ``T > C_n`` |

and on a declared step ``T \ge C_n + Δ`` in the last two classes.

A wait of ``k`` time units is observable from ``n`` in the `:exact`
convention when every lattice instant of ``(t_n, t_n + k]`` is observable,
that is ``k \le C_n``, and in the `:elapsed` convention when the instant
``t_n + k`` is observable. The number ``w(k)`` of candidates from which it is
observable ([`admissible_starts`](@ref)) is a property of the record alone and
vanishes for a ``k`` off the lattice. On a complete regular record of ``N``
samples both conventions give

```math
w(k) = N - k/Δ ,
```

and on a regularly sampled record whose every missing sample is a gap, in
segments of ``L_s`` consecutive samples, the `:exact` convention gives

```math
w(k) = \sum_s \left(L_s - k/Δ\right)_+ ,
```

with ``Δ`` the sampling period; ``L_s`` is the `length` of a segment, and its
`positions` as well once the step is declared (without a declared step
`positions` counts time units).

In the `:exact` convention, when the gaps depend neither on the values nor on
the times of the observations and the wait has one law ``p`` at every start,
the expected number of exact waits of length ``k`` is ``w(k)\,p(k)``: the
distribution of the completed waits is the law truncated by the record, with
``w`` as its weight. Gaps detected from the silence of an event-driven record
follow the times of the observations and break the identity, as they break the
censored sample ([Pipeline](pipeline.md)). In the `:elapsed`
convention ``w(k)`` states where a wait of ``k`` can be recorded and no more.
The chance that the first observed passage from ``t_n`` falls at ``t_n + k``
depends on which instants between are observed, so the same identity holds on
a record without gaps and approximately where the gaps are short and few.

## Pruning versus gaps

A recorded gap is time that passed unobserved. The observation is absent but
its slot remains; the clock runs through it, and the classification reports
which waiting times crossed it. Pruning (`clip_quantile`, `clip_sigma`,
`clip_extremes`) discards a measurement as invalid. By default the value
becomes missing and its slot remains, so with gap detection a pruned value is
a gap like any missing sample; the 2024 analysis did the same, and its
published results rest on this treatment. Under `detect = "none"` such a slot
is no gap, and the run warns of the rows without a value that no declared gap
covers. With `splice = true` the slot is deleted as well and the
clock closes over it, for rows that never corresponded to an instant of the
record; `exclude_intervals` offers the same choice for whole intervals.

## Empirical distribution

For each threshold the multiset ``\{\tau_n\}`` over uncensored indices is
summarised by its sorted distinct values, their counts, the probability mass
``p_k``, the cumulative distribution ``P(\tau \le k)`` and the survival
function ``P(\tau > k)``, together with the counts of candidates, exact,
gap-crossing and right-censored indices. Counts are stored so that later
fits can weight and resample.

## Invariants

The test suite enforces

- constant series (``\delta = 0`` yields the sample spacing, ``\delta > 0``
  censors everything) and strictly increasing series;
- pointwise monotonicity ``\tau_n(d) \ge \tau_n(d')`` for ``d \ge d'``
  whenever both exist, with a censored set growing in ``d``;
- the accounting identities;
- equality of ``\delta = 0`` with the monotonic-stack next-greater-or-equal
  solution;
- rejection of thresholds off the grid;
- invariance of every waiting time under declaration or detection of gaps;
- equality of the classes, bounds, censoring times and admissible starts with
  a brute-force enumeration of the lattice on random records with declared
  steps, spans and gaps;
- equality of the streaming kernel with the batch reference kernel on every
  prefix of a record.
