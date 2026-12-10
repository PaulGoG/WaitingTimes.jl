# Pipeline

A run is driven by one TOML file ([Configuration](@ref)): it prepares the
series, then generates the distributions; validation is a separate check on
the same configuration.

## Prepare

[`prepare`](@ref) reads the input (CSV, DAT, Arrow or MarketTickStreamer
tick files) with the configured value and time columns and applies the
preprocessing steps in order ([Preprocessing steps](@ref)); each returns a
new `PreparationRecord` with the step appended. The values are then
quantised to the grid, detected and declared gaps attached with their kinds
([Gap kinds](@ref)), and the series placed on the configured
[Time axis](@ref). `scripts/prepare.jl` prints sampling and value
diagnostics, the gap table longest first, and an in-terminal overview, so
large gaps can be located and cut before a run.

## Generate

[`generate`](@ref) computes every configured threshold not yet present in the
collection, writes one partition per threshold, runs reference checks, and
records the session. With the Fenwick sweep a session's thresholds are
computed in one pass per batch, the batch as large as `[limits].max_ram_gb`
leaves room for. The collection directory (provenance schema
`waitingtimes-provenance/7`) is

```
data/<collection id>/
├── README.md                   what the collection is and how to load it, rewritten by every session
├── config.toml                 effective configuration of the first session
├── metadata.toml               identity, series, dataset, source, producer, environment, sessions
├── source.toml                 the source descriptor of the input, when configured
├── manifest_snapshot.toml      resolved manifest of the latest session
├── hardware.txt                fingerprint of the latest session
├── sessions/<id>.toml          per-session record: kernel, backend, code identity, timings, reference checks
├── sessions/<id>.config.toml   effective configuration of that session
├── sessions/<id>.manifest.toml resolved manifest of that session
├── sessions/<id>.hardware.txt  hardware fingerprint of that session
├── series.<csv|arrow>          values, times, row, time_original
├── series.toml                 description of the series and its preparation record
├── gaps.csv                    start, stop, kind, source
├── segments.csv                start, stop, length, positions, kind_before, kind_after
├── gaps_original.csv           gaps of the original clock (index axis only)
├── distributions/delta=<fixed>.<csv|arrow>   tau, count, pmf, cdf, ccdf, count_exact, count_gap_crossing
├── censoring/delta=<fixed>.<csv|arrow>       lower, count
├── waiting_times/              optional dense waiting-time vectors with classes and bounds
├── index.toml                  partitions with checksums and per-threshold statistics
├── summary.csv                 one row per threshold
└── run.log
```

In `:elapsed` mode `count_exact + count_gap_crossing = count` at every
support value; in `:exact` mode the distribution holds exact waits only and
`count_gap_crossing` is zero. The candidate indices
([`candidate_indices`](@ref)) are ``1, \dots, N-1``, and ``N`` as well when an
observable instant follows the last observation, that is when the observation
span, outside its gaps, reaches beyond ``t_N``; index ``N`` is then
right-censored. The censoring histogram counts the candidate indices the
distribution leaves out by the time at which their wait is censored, so that
the partition and the histogram form a right-censored sample for an estimator
such as Kaplan–Meier. In `:elapsed` mode these are the indices without an
observed passage, censored at the elapsed time to the last observable instant
of the record, the last instant of the sampling lattice in the observation
span that lies in no gap: ``t_N - t_n`` without a declared span. In `:exact`
mode
they are the gap-crossing and the right-censored indices, censored at
``C_n``, the elapsed time to the end of the stretch of observed time that
holds the index ([Observation record](@ref)), possibly zero for index ``N``:
an exact wait is one that ends within that stretch, given that the record is
complete outside its gaps, as the gap list asserts.
``C_n`` is also the `lower` bound of the dense files.

Kaplan–Meier and similar estimators require the censoring time of an index to
be independent of its wait [KaplanMeier1958, KalbfleischPrentice2002](@cite).
The conditions below are sufficient, not necessary. In `:exact` mode the
censoring times ``C_n`` are independent of the waits when (a) the record is
complete outside its gaps ([Observation record](@ref)); (b) the observable
set, span and gaps, is independent of the values and of the times of the
samples of the source; and (c) the wait has one law ``p`` at every admissible
start. A Kaplan–Meier estimate from the partition and the histogram then
identifies ``p`` up to the longest stretch of the record. A span that ends at
the last event breaks (b); so does a gap detected from the silence of an
event-driven record, whose start follows the last event, and pruning that
keeps the slot (`clip_*` with `splice = false`), whose gaps follow the values.
A law of the wait that follows a schedule of gaps, as under a diurnal profile
against sessions, breaks (c). No censoring time computed from the record
removes such a dependence. A sampled record whose losses do not depend on the
values, detected at the cadence of its step, satisfies (b). In `:elapsed`
mode the censored sample is valid on a complete record without gaps whose last
observable instant is fixed independently of the observations, with one law
of the wait at every start: the last sample of a regular sampling grid, or the
end of a declared span fixed by a calendar or a requested interval. The last
observable instant is the last lattice instant of the span that lies in no
gap, so a loss table that reaches the end of the span, or a detected gap that
ends the last stretch, moves it. On a record with gaps the pooled `:elapsed`
estimate mixes starts with different laws and different censoring times; it is
not the mixture of their laws. In either mode the waits of overlapping starts
are serially dependent, so the standard errors of Greenwood's formula, which
assume independent waits, do not hold for the estimate, in either direction.

Index ``N`` is a candidate whenever observable time follows the last
observation, so no start is left out: on an event-driven record whose span is
fixed by a calendar the estimate holds with index ``N`` counted. On 20 000
sessions of ten time units, with an arrival at each unit with probability 0.2
and continuous independent values, separated by declared closures, the exact
survival at ``\delta = 0`` after five steps is 0.615. With the calendar and
the span declared, an `:exact` Kaplan–Meier estimate from the stored products
gives 0.613 under `detect = "none"`. A cadence of 100 units detects nothing and
gives 0.613; one of ten units detects the 2 074 sessions without an arrival
and nothing else, which moves no censoring time, and gives 0.613 as well. A
cadence of seven units gives 0.566, and one of four units 0.389: a gap
detected inside or beside a session starts after the last arrival, so its
censoring depends on the waits. The bounds of [`classify`](@ref) do not depend
on these conditions: they rest on the completeness of the record outside its
gaps alone ([Gap kinds](@ref)). The dense files `waiting_times/delta=<δ>`
(`[output].store_waiting_times = true`) hold one row per index (`tau`,
`class`, `lower`, `upper`), with the bounds of [`classify`](@ref) in either
mode: the wait itself for an exact index (`lower = upper = tau`),
``\mathrm{lower} < T \le \mathrm{upper}`` for a gap-crossing one,
``T > \mathrm{lower}`` for a right-censored one, whose `upper` is the
sentinel `typemax`; `lower` is ``C_n`` for every index that is not exact.
Index ``N``, when it is not a candidate, has both bounds zero.
They are needed only for statistics of individual indices. At about 25 bytes per index
and threshold in Arrow and 30 to 40 in CSV, a series of 10⁶ points over a
grid of 1000 thresholds writes some 25 to 40 GB.

The admissible starts, the number of candidate indices from which a wait of
``k`` is observable, are not stored per threshold, being a property of the record:
`admissible_starts(load_series(c), k; mode)` computes them
([`admissible_starts`](@ref)), and on a regularly sampled record whose every
missing sample is a gap the `length` column of `segments.csv` gives those of
the `:exact` convention in closed form ([Observation record](@ref)).

Rerunning with a wider threshold grid adds partitions and appends a session;
existing partitions are skipped unless `[output].overwrite = true`, in which
case they are backed up as `<name>#k.<ext>` first. Before it extends a
collection, a session compares the series it prepared with the stored one in
values, times, gaps, gap kinds, declared step and declared span, and stops if
they differ (the gap sources, file names that the identifiers leave out, are
not compared): the identifiers hash the configuration, and another
version of the preprocessing code can give another series under the same
identifier.

`index.toml` and `summary.csv` are rewritten at every checkpoint
(`[run].checkpoint_seconds`, 10 s by default), at the end of the session, and
when the session stops on an error or an interrupt (Ctrl-C, or `SIGINT`, in
the REPL or under `scripts/run_pipeline.jl`, which then exits with status 130),
so an interrupted run resumes from the partitions already written. A process ended by another signal
(`SIGTERM`, `SIGKILL`; the way to stop a run of `scripts/launch_run.jl` other
than `kill -INT`) resumes from its last checkpoint. A threshold enters the index once
all its files are written, and the thresholds rewritten under
`[output].overwrite` leave the index files before the first of them is written
again, so a killed process, or an error while the
files of one threshold are written, leaves those files out of the index; the
next run computes that threshold again and backs up the files it finds in their
place. An overwrite session that stops also leaves out the thresholds it has
not written again yet: their old files stay, and the next run computes them
and backs the files up. A session that stores the series first moves a series
file of the other format, which a session stopped before `series.toml` may
have left, to `series#k.<ext>`, so that a collection holds one series file.
A collection of another provenance schema is refused before anything in its
directory changes, and so is a directory that holds a stored series or
distributions and no `metadata.toml`, the file that states the schema, the
record of the series and the sessions; the identity, the stored series and
the memory bound are checked before a session writes any file but its log,
which records the refusal.
`metadata.toml` lists the sessions that
completed; an interrupted one is known by its record under `sessions/`, still
at `status = "running"`, and by the index entries that name it. With reference
checks enabled the kernel is first compared with the reference kernel on the
largest pending threshold whose reference work is within
`[limits].max_reference_work`, before any partition is written, and on further
thresholds after the last one. A disagreement there removes every threshold of
the session from the index before the error is raised, so the next run
computes them again. Thresholds indexed by earlier sessions stay: each session
checks the thresholds it computes.

## Validate

[`validate`](@ref) compares the configured kernel, or a given list of kernels
(`kernels`), with the reference kernel on chosen
thresholds and reports equality, the number of differing indices and the
reference kernel's cost. It returns a [`ValidationReport`](@ref) with one
[`ComparisonResult`](@ref WaitingTimes.Orchestrator.ComparisonResult) per
kernel and threshold and one
[`KernelSummary`](@ref WaitingTimes.Orchestrator.KernelSummary) per kernel.
`scripts/validate.jl` exits non-zero on any disagreement.

## Scripts

```
julia --threads=auto scripts/run_pipeline.jl --config configs/geisenheim_wind.toml
julia scripts/launch_run.jl --config configs/geisenheim_wind.toml
julia scripts/prepare.jl --config configs/geisenheim_wind.toml
julia --threads=auto scripts/validate.jl --config configs/quickstart.toml --deltas 0.001,0.005
julia --threads=auto scripts/crosscheck.jl --config configs/quickstart.toml
julia scripts/lineage.jl data/<collection id>
```

Every script activates the scripts environment itself
(`scripts/activate.jl`). `launch_run.jl` starts the pipeline as a detached
process with a console log and a job record (`run_<timestamp>.toml`: process
identifier, command, start time) under `data/logs/`. `run_pipeline.jl` loads
KernelAbstractions and the GPU package named by `[algorithm].backend` when
the configuration uses the device kernel and they are installed, which
activates the corresponding extensions. `crosscheck.jl` compares every kernel
with the configured reference kernel index by index on the threshold grid of
a configuration, or on every K-th threshold with `--every K`; `--env` runs it
in another environment, such as `test/device` for a GPU package.
