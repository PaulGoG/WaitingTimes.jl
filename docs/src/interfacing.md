# Interfacing from downstream tools

A consumer of this package touches a small surface, in one of three
settings: a series in memory, a collection on disk, or a live stream. The
rest (configuration, provenance, storage layout, orchestration) is
infrastructure for reproducible batch runs.

## In memory

```julia
using WaitingTimes

s = QuantizedSeries(values, 4)            # values::Vector{Union{Missing,Float64}}, 4 decimals
δ = threshold(0.0005, s)                  # a Threshold on the grid of s
τ = waiting_times(s, δ)                   # Vector{Int64}; 0 = no observed passage
d = empirical_distribution(τ, δ, s)       # WaitingTimeDistribution
```

| Accessor | Meaning |
|---|---|
| `WaitingTimes.support(d)` | sorted distinct waiting times ``k`` |
| `WaitingTimes.counts(d)` | occurrences of each ``k`` |
| `WaitingTimes.probabilities(d)` | ``P(\tau = k)`` |
| `WaitingTimes.cumulative(d)` | ``P(\tau \le k)`` (from the integer counts, so it is exact) |
| `WaitingTimes.survival(d)` | ``P(\tau > k)`` |
| `WaitingTimes.nsamples(d)` | number of waiting times |
| `d.n_candidates`, `d.n_exact`, `d.n_gap_crossing`, `d.n_right_censored` | accounting of the indices |
| `d.delta`, `d.time_unit`, `d.mode` | threshold, unit of ``k``, elapsed or exact |

With Distributions.jl loaded, `WaitingTimes.discrete_distribution(d)` is a
`DiscreteNonParametric` with the standard `cdf`, `ccdf`, `quantile`, `mean`
and `rand`; expanding the support by its counts gives the sample itself,
ready for `fit_mle` or any other estimator.

## On disk

A run of the pipeline writes a collection directory whose `README.md`
describes its own files. From Julia:

```julia
using WaitingTimes

list_collections("data")                  # every collection under a root, as a table
c = load_collection("data/<collection id>")
c                                         # overview: series, steps, thresholds, sessions
thresholds(c)                             # sorted Threshold vector
d = distribution(c, "1.0")                # a WaitingTimeDistribution, by fixed-decimal string,
d = distribution(c, 1.0)                  #   by real value on the grid,
d = distribution(c, threshold(1.0, c.digits))   # or by Threshold
summary_table(c)                          # one row per threshold: counts and statistics
s = load_series(c)                        # the prepared QuantizedSeries, as stored
c.time_axis                               # :elapsed or :index
c.n_observed                              # observations of the prepared series
class_counts(c, "1.0")                    # (support, exact, gap_crossing) per support value
WaitingTimes.censoring_histogram(c, "1.0")   # (lower, count): censoring times of the indices left out
WaitingTimes.segment_lengths(c)           # observations in each segment (stretch of observed time)
WaitingTimes.record_length(c)             # grid positions from the first to the last observation
admissible_starts(s, k; mode = :exact)    # starts from which a wait of k time units is observable
source_descriptor(c)                      # the producer's descriptor, verbatim, or nothing
WaitingTimes.source_summary(c)            # its normalised identity, or nothing
c.metadata["producer"]                    # code identity of WaitingTimes in the latest session
```

`class_counts` and `censoring_histogram` return `nothing` for a collection of
provenance schema 2. The histogram and the distribution form a right-censored
sample in either mode, under the conditions stated on the
[Pipeline](pipeline.md) page; in a collection of schema 5 or 6 the histogram
follows the rule of the version that wrote it ([Provenance](provenance.md)),
and in a collection of schema 3 or 4 it holds the right-censored indices
alone, at the lower bound of [`classify`](@ref), in both modes.
`candidate_indices(s)` returns the candidate indices of a series, and
`class_totals(class, s)` the counts of the classes over them.
`WaitingTimes.describe(s)` summarises a series (observations, record length,
time span, value statistics, sampling step, gaps by kind), and with CairoMakie
loaded `WaitingTimes.plot_values(s)` draws its value histogram.

The finite record enters an analysis in one of two ways. By truncation, the
completed waits are fitted with a model weighted by ``w(k)``, the number of
candidate indices from which a wait of ``k`` is observable
([Observation record](@ref)), from [`admissible_starts`](@ref). In `:exact`
mode the expected number of exact waits of length ``k`` is
``\mathrm{E}[w(k)]\,p(k)``, provided the record is complete outside its gaps,
the observable set (span and gaps) is independent of the values and of the
times of the samples of the source, and the wait has one law ``p`` at every
admissible start; on a sampled record ``w(k)`` is fixed by the gaps and the
expected count is ``w(k)\,p(k)``. On a complete regular record of ``N``
samples with the declared step ``Δ`` the weight is ``N - k/Δ`` for ``k`` a
positive multiple of ``Δ`` up to
``(N - 1)Δ``, and on a regularly sampled record whose every missing sample is
a gap ``w(k) = \sum_s (L_s - k/Δ)_+`` with ``L_s`` the `length` column of
`segments.csv` and ``Δ`` the sampling period; neither form holds for irregular
time stamps. In `:elapsed` mode ``w(k)`` states where a wait of ``k`` can be
recorded, and no more: on a record without gaps the two modes coincide and the
identity holds under the same conditions, whereas on a record with gaps
between its observations the expected `:elapsed` count at ``k`` is in general
not ``\mathrm{E}[w(k)]\,p(k)``, a passage hidden in a loss
lengthening the recorded wait and a closure adding its length to the waits
that cross it, whose law then depends on the distance of the start to the
closure ([Observation record](@ref)). By censoring, the distribution and the censoring
histogram are taken as a right-censored sample, under the conditions stated on
the [Pipeline](pipeline.md) page. Both follow from the same record: in
`:exact` mode ``w(k)`` counts the candidate indices with ``C_n \ge k``, and
``C_n`` is the censoring time of every index the distribution leaves out.

A collection generated with `[input].source_descriptor` names its source.
`source_descriptor(c)` returns the descriptor's table, and `source.toml` in
the collection directory is the file as the producer wrote it; for a
DeepSpaceTelemetry.jl run the table holds `run_id`, `package_version`,
`git_tree_sha1`, `git_dirty`, `git_commit`, `config_sha256`, `rng_seed` and
the checksums of the run's tables. A key the descriptor lacks is unknown.
`source_summary(c)` gives the same identity for every producer
([Source descriptors](@ref)). A downstream tool keys a collection's producer
by `git_tree_sha1` and `git_dirty`, shows `git_commit` when it is not empty,
and reports a source without `git_tree_sha1` (DeepSpaceTelemetry.jl 2.6.0
and earlier, MarketTickStreamer.jl) as having no code identity.

## The public contract

Downstream tools may rely on the names exported from `WaitingTimes` and its
submodules and on those declared `public`, the names of the [API](api.md)
page, among them

| Group | Names |
|---|---|
| read side of collections | `load_collection`, `thresholds`, `distribution`, `class_counts`, `censoring_histogram`, `source_descriptor`, `source_summary`, `segment_lengths`, `record_length` |
| series tools | `classify`, `candidate_indices`, `class_totals`, `gap_table`, `observed_mask`, `describe` |
| accessors of a distribution | `support`, `counts`, `probabilities`, `cumulative`, `survival`, `nsamples`, `ks_distance` |
| figures (CairoMakie extension) | `figure_theme`, `stroke_color`, `power_of_ten_ticks`, `save_figure`, `plot_series`, `plot_distribution`, `plot_values` |
| provenance | `Provenance.artefact_id`, `content_hash`, `canonical_toml`, `git_state`, `hardware_fingerprint`, `backup_existing!` |

The field layout of [`WaitingTimeDistribution`](@ref) (twelve fields,
`horizon` last) and its twelve- and eleven-argument constructors, the latter
without a horizon, are part of the contract, as are the file layout and
column names of a collection of provenance schema 7 (schemas 2 to 6 are
also read): among them the `[series]` keys `sampling_step`,
`sampling_step_declared`, `span`, `span_declared`, `record_length` and
`n_segments` of `metadata.toml`, and the columns `start`, `stop`, `length`,
`positions`, `kind_before` and `kind_after` of `segments.csv`.
[`load_collection`](@ref) refuses a collection of schema 6 or later whose
`sampling_step_declared`, `span_declared` or `span` is missing or malformed.

Two lower-level readers suit tabular work:

```julia
using WaitingTimes.Storage: load_distributions, read_index

table = load_distributions(dir)                      # delta, tau, count, pmf, cdf, ccdf
table = load_distributions(dir; deltas = ["1.0"])    # a subset
stats = read_index(dir)                              # per-threshold counts and statistics
```

Outside Julia, the partitions `distributions/delta=<δ>.csv` (or Arrow) are
plain tables with a header row; `delta` in the file name has exactly
`digits` decimals. `censoring/delta=<δ>` holds the censoring histograms, with
bounds in the convention of the collection's mode,
`gaps.csv` and `segments.csv` the gaps with their kinds and the segments
between them, each with its numbers of observations (`length`) and of lattice
instants (`positions`: those of the declared step, else time units), and
`summary.csv` the per-threshold statistics.

### The format of the original analysis

Tools written against the 2024 generator read one space-delimited file per
threshold, `WTS_<slug>_deltais<δ>.dat`, with the columns `time pdf cdf`.
[`export_legacy`](@ref) writes exactly those files from a collection, so an
existing tool can consume a new collection unchanged. The threshold in a file
name is printed as that code printed its floating-point value
(`deltais0.005`), not with the fixed decimals of the partition names:

```julia
export_legacy(c, "outputData/ftEURUSD_clsng_raw"; slug = "ftEURUSD_clsng_raw")
```

## Live

[`OnlineWaitingTimes`](@ref) keeps one streaming state per threshold and
consumes raw `(time, value)` samples; memory is set by the pending indices,
not by stored samples.

```julia
est = OnlineWaitingTimes([0.5, 5.0, 50.0], 2; time_unit = :nanosecond, late_policy = :skip)
for trade in channel                      # e.g. a Channel{Trade} of MarketTickStreamer.jl
    push!(est, trade.time_ns, trade.price)
end
snapshot(est)                             # Vector{WaitingTimeDistribution}, one per threshold
status(est)                               # per threshold: seen, resolved, pending, mean wait
pending(est)                              # indices without a passage yet, per threshold
```

`push!(est, x)` takes sample-indexed streams; `append!(est, times, values)`
feeds whole batches. A sample whose time does not exceed the previous one is
rejected under `late_policy = :error` or counted in `est.n_late` and skipped
under `:skip`; a consolidated tape interleaves venues, so `:skip` is the
setting for market data. The distributions of a replayed record equal the
batch result of `StreamingSearch`, which equals the reference kernel on
every prefix (tested).

The pending set grows with the stream wherever a fraction of the indices
never resolves: under a downward drift (a random walk with drift
``-0.5\,\sigma`` per sample leaves two thirds of its indices pending at
``\delta = 0.5\,\sigma``), or when bounded values meet a threshold near
their range. A declared upper bound of the values removes the indices whose
target lies above it, which settles the second case; under a drift the
targets stay within the range and only a horizon bounds the memory:

```julia
est = OnlineWaitingTimes([0.5, 5.0, 50.0], 2;
    upper_bound = 250.0, bound_policy = :skip,   # largest attainable value
    horizon = 86_400)                            # longest wait kept, in time_unit
```

`upper_bound` is exact: an index whose target lies above the bound cannot
resolve and is counted as censored on arrival; a value above the bound is an
error under `bound_policy = :error` and a missing observation under `:skip`.
`horizon` evicts indices pending longer than ``H`` and counts them as
censored at ``H``; the distributions carry `horizon = H` and, on a series
without gaps and without observable time after its last observation, equal
`empirical_distribution(τ, δ, s; horizon = H)` of the batch evaluation (the
indices still pending at the end are censored at their elapsed time). A
stream declares no end of observation, so its candidates are the samples seen
but the last. A stream counts every resolved wait as exact, whereas a value
skipped under `:skip` is a missing observation, which makes the batch series
gapped and its waits across it gap-crossing. The heap holds at most twice the
largest number of samples that have fallen within one horizon, or 1024
entries, whichever is larger.
`status(est)` reports the evicted and unreachable indices per threshold.

The lower-level pieces are a [`StreamingState`](@ref) at one
threshold fed with [`update!`](@ref WaitingTimes.update!), and a
[`DistributionAccumulator`](@ref) turned into a distribution by
[`empirical_distribution`](@ref).

## Worked consumers

`examples/` holds two runnable consumers with their own environment.
`tick_stream.jl` drives the online estimator from a `Channel{Trade}` of
MarketTickStreamer.jl (a synthetic tape, a replayed recording or a followed
session) under the producer's snapshot convention and checks it against the
batch result on the same ticks; it also takes the session through the
producer's persistence (raw sink, sidecar, compaction, corpus read).
`telemetry_run.jl` runs a DeepSpaceTelemetry.jl mission on the tick clock and
reads its run directory through the producer's adapter. The series declares
the sample period as its step and the span from the payload origin to the
last generated row; its gaps are the holes of the record that the run lists in
`masks/gaps.csv` (lost, undelivered, pruned, generation gaps), checked against
the gaps found from the sample spacing, and the generated collection carries
the run's
`descriptor.toml` as its source. The [Downstream example](@ref) reads a
collection back into the objects a downstream analysis works with.
