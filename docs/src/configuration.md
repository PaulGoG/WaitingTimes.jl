# Configuration

One TOML file per run, parsed and validated by [`load_settings`](@ref) into
an immutable [`Settings`](@ref). Relative paths resolve against the file's
directory. A top-level `base_config = "file.toml"` merges the file onto a
base (one level), so dataset files can share defaults with
`configs/quickstart.toml`; relative paths of the base resolve against the
directory of the file that names it. Unknown keys, and keys the active mode
ignores (`chunk_size` when neither the kernel nor the reference kernel is a
threaded scan, `backend` without the device kernel), produce warnings;
unusable values raise errors naming the key.

```toml
[input]
path = "../data/raw/meteostatGeisenheim.csv"   # relative to this file unless absolute
format = "csv"                    # one of: "csv" | "dat" | "arrow" | "tick"
dataset = "geisenheim-wind_speed" # descriptor datasets/<name>.toml beside this file, or ""
source_descriptor = ""            # TOML identity of the data's origin (e.g. a producer run), or ""
value_column = 9                  # column name or 1-based index
time_column = ""                  # column name or index; "" = sample index
time_unit = "sample"              # "sample" | "nanosecond" | "microsecond" | "millisecond" | "second" | "minute" | "hour" | "day"
time_axis = "elapsed"             # "elapsed" | "index"
sampling_step = "auto"            # "auto" | integer >= 1; declared sampling step in the time unit of the clock
time_format = ""                  # Dates format for textual stamps; "" = ISO 8601 or numeric
epoch_unit = "second"             # unit of numeric stamps: "nanosecond" | "microsecond" | "millisecond" | "second" | "minute" | "hour" | "day"
delimiter = ""                    # one character; "" = format default
header = false                    # first row is a header
missing_policy = "drop"           # "drop" | "error"
tie_policy = "error"              # "error" | "first" | "last" | "mean"

[preprocessing]
steps = [                         # applied in order; see Preprocessing steps below
  { op = "round", digits = 1 },
  { op = "trailing_mean_fluctuations", window = 708, denominator = "mean", offset = "auto" },
  { op = "clip_extremes", fraction = 0.004, digits = 1 },
]

[gaps]
declared = ""                     # TOML of declared gaps and of the observation span; "" = none
detect = "cadence"                # "none" | "cadence"
cadence = 1                       # >= 1, and >= sampling_step under detect = "cadence"; largest spacing of the ends of a silence that is not a gap, in time units; default: the declared sampling_step, else 1
mode = "elapsed"                  # "elapsed" | "exact"

[quantization]
digits = 1                        # 0:15, or "auto"
auto_max_digits = 8               # 0:14; largest automatic choice
auto_tolerance = 1e-3             # (0, 1); Kolmogorov-Smirnov tolerance of the automatic choice
auto_step_ratio = 0.1             # (0, 1]; largest grid step over the increment scale

[thresholds]
mode = "linear"                   # "linear" | "log" | "explicit"
min = 0.0                         # >= 0, on the grid
max = 50.0                        # > min, on the grid
step = 0.1                        # > 0, on the grid (linear)
points_per_power_of_ten = 10      # >= 1 (log)
values = []                       # explicit list, on the grid

[algorithm]
search = "segment_tree"           # "naive" | "guarded" | "segment_tree" | "fenwick_sweep" | "streaming" | "device"
backend = "none"                  # "none" | "auto" | "cuda" | "oneapi" | "amdgpu" | "metal"
chunk_size = 4096                 # >= 1
reference_checks = 2              # >= 0; thresholds recomputed with the reference kernel
reference_kernel = "naive"        # "naive" | "guarded" | "device"

[limits]
max_ram_gb = 16.0                 # >= 0
max_vram_gb = 8.0                 # >= 0
max_reference_work = 1e12         # >= 0; element comparisons of one reference check

[output]
root = "../data"                  # collections under root/<collection id>
format = "arrow"                  # "csv" | "arrow"
store_waiting_times = false       # write waiting_times/delta=<δ> (one row per index)
overwrite = false                 # rewrite existing partitions, backing them up first

[run]
seed = 12345                      # seed of the random choice of reference-check thresholds
log_level = "info"                # "debug" | "info" | "warn"
checkpoint_seconds = 10.0         # seconds between resume checkpoints; 0 = after every chunk
```

For `format = "tick"`, the processed day files of MarketTickStreamer.jl, the
defaults are `time_column = "time_ns"`, `time_unit = "nanosecond"` and
`epoch_unit = "nanosecond"`; `epoch_unit` admits no other value for tick
files. Numeric time stamps are integers in `epoch_unit`. Textual stamps
without a `time_format` are ISO 8601 date-times with up to nine fractional
digits, read as UTC; a stamp with a zone designator or an offset is refused.

## Time axis

`time_axis = "elapsed"` (the default) keeps the clock of the input: the time
column in `time_unit`, or the sample index when there is none, and waiting
times are elapsed times on that clock, closures and outages included. With
`time_axis = "index"` the series is placed on the row ordinal of the
prepared input: observation `k` at the position of its row, counted from the
first observed row. A row whose value is missing keeps its ordinal; under
`detect = "cadence"` it is a detected gap, the index axis detecting at cadence
1, and under `detect = "none"` it is no gap, the record being taken as complete
outside the declarations (a warning counts such rows, those off the lattice of
a declared step apart). A stretch of the clock
that holds no row at all (a market closure, a timestamp gap of an event
stream) closes, so a wait across it is shorter by its length. For the three
kinds of input this is

| Input | `elapsed` | `index` |
|---|---|---|
| sampled file | the time column, or the row | the row of the file |
| MarketTickStreamer.jl ticks | exchange time at the stream's resolution | the trade count |
| DeepSpaceTelemetry.jl payload | mission time on the payload grid | the payload row, when the hole rows are written as missing values (`examples/telemetry_run.jl`) |

The original clock is kept: `series.<ext>` carries the row ordinal (`row`)
and the time on the elapsed axis (`time_original`, the clock of the input
after the preprocessing steps) of every observation, so the
collection can be rebuilt on the other axis, and on the index axis the gaps
of the original clock are written to `gaps_original.csv`. The time axis
enters the series identity.

## Sampling step

`[input].sampling_step` declares that every sample of the source, observed or
not, lies on ``t_1 + Δ\mathbb{Z}``, with ``Δ`` the step in the time unit of the
clock ([Observation record](@ref)). The declaration is checked: a spacing of
consecutive observations that is not a multiple of ``Δ`` is an error naming
the pair. `"auto"` declares nothing; the bounds of the waits then take every
time unit as a possible sample, and the `sampling_step` stored with the series
is the greatest common divisor of the spacings, an inference about the
observed time stamps only. The step is that of the clock of the input: on
`time_axis = "index"` a declared step makes the row ordinal the declared
lattice of the series, with step 1, and without one the index axis declares
none. A declared step enters the series identity, whereas `"auto"` adds nothing
to it, so a configuration without a declared step keeps its identifier. A
spacing that does not follow the declared step is refused with an error that
names `[input] sampling_step` and the two observations.

On `time_axis = "index"` the samples of the source are the rows of the input:
a declared interval that covers no row closes, and the waits across it count
no time. That is right for an interval in which the source produced no sample
(a closure) and understates a loss whose samples have no row: a lost sample
needs a row, without a value, to keep its slot. The preparation logs the gaps
that close.

## Gap kinds

Every gap carries a kind and a source. Gaps detected from the spacing of
the time stamps (`detect`) are `detected`, with the input file as source.
Gaps declared in the `[gaps].declared` file take the kind and source given
there:

```toml
span = [0, 172800000]             # observation span [start, stop) in the series' time unit; optional
kind = "gap"                      # default kind of the intervals: "declared" | "hole" | "gap" | "session"
source = "masks/gaps.csv"         # default source; the file's name when absent
intervals = [[0, 600000], [7200000, 9600000]]   # [start, stop) in the series' time unit

[[gaps]]                          # or one table per gap, with its own kind and source
start = 151200000
stop = 153000000
kind = "session"
source = "exchange calendar"
```

`hole` and `gap` name the declared-hole feed (`holes.csv`) and the gap
table (`masks/gaps.csv`) of a DeepSpaceTelemetry.jl run, `session` a session
calendar or an exchange closure, `declared` any other declaration. Declared
intervals keep their extent, kind and source, and a detected gap is never
merged into them: detection measures the silence outside the declarations. A
silence is a maximal run of consecutive instants of the sampling lattice
(that of the declared step ``Δ``, every time unit without one), inside the
observation span, that hold no observation and lie in no declared interval; it
ends at an observation, at a lattice instant hidden by a declared interval,
or at an end of the span. When the spacing ``Δ(u + 1)`` of its two ends
exceeds the cadence, ``u`` being its number of instants, the time it spans
outside the declarations becomes detected gaps. The two sides of a declared
interval are thus judged apart, whether it lies between two observations or
between an observation and an end of the span. Declared entries merge when they overlap, or when they touch and have a
kind in common, a kind being the set of its `+`-joined parts; the merged
entry carries the union of the kinds, joined by `+` in the order of
[`GAP_KINDS`](@ref WaitingTimes.GAP_KINDS) reversed (`session+hole`), and the
sorted distinct sources of its parts, joined by `;` (a source should therefore
not contain `;`); a declaration that merges with nothing keeps its source as
given. Touching entries without a common kind stay separate gaps. `unknown`, the kind of gaps read from a collection of
schema 2, is kept in a joined kind (`hole+unknown`). The result does not
depend on the order of the entries, nor on how they are split between
successive declarations. A declared interval must lie inside the observation
span and contain no observation. It refers to the clock of the series after the preprocessing
steps: a step with `splice = true` moves the later times back, and a
declaration has to follow.

`span = [start, stop]` declares the observation span, the half-open interval
``[\mathrm{start}, \mathrm{stop})`` in the series' time unit; the file may
hold the span alone. It gives the start and end of the observation where they
differ from the first and last observation: a session that opens before its
first print, an acquisition that ends after its last event, samples lost
before the first or after the last delivered one. Without it the span runs
from the first observation to one time unit after the last. A span that does
not hold the observations is refused with an error naming the file, and a key
of the file other than `kind`, `source`, `intervals`, `gaps` and `span` is
ignored with a warning that names it. The file is type-checked: `intervals`
must hold pairs of integers, `start` and `stop` of a `[[gaps]]` table must be
integers, and `kind` and `source` strings; anything else is refused with an
error naming the file, the key and the value.

`[gaps].detect` states how the record is complete outside its gaps, and the
bounds of the waits rest on that completeness alone: the record holds every
sample of the source outside its gaps. With `"cadence"` the configuration
asserts that a silence whose ends are at most the cadence apart hides no
sample; a silence whose ends lie further apart is detected as a gap. With the
cadence equal to the step this describes a regularly sampled record whose
every missing sample is a gap. With `"none"` nothing is detected and the
record is taken as complete outside the declared gaps: an event-driven record,
or a sampled record whose every loss is declared. A sample lost outside the
gaps of such a record is taken as an instant at which nothing was to be
observed, and a wait across it counts as exact. Under `"none"` a row of the
input that holds no value and lies outside the declared gaps is no gap: it
contradicts the statement, and the run warns of the number of such rows; with
a declared step it warns apart of the rows without a value that lie off the
lattice, and logs how many instants of the lattice outside the declared gaps
hold neither an observation nor a row, which is how a sample lost without a
row shows. On an event-driven record a detected gap is an inference from silence
whose start follows the last event, so detection is set to `"none"`, or the
cadence is chosen at or above the largest spacing of the ends of a silence of
the observed time ([Producers](@ref)).

## Choosing `digits`

Values are quantised to ``q_n = \mathrm{round}(x_n \cdot 10^d)`` and
thresholds to ``\delta \cdot 10^d``. The grid step ``w = 10^{-d}`` decides
which observations count as equal (the ties, and with them the ``\delta = 0``
distribution), resolves the threshold grid, and bounds the rounding error by
``w/2``. A grid finer than the data's own resolution changes nothing but the
size of the integers; a coarser one merges observations. `digits = "auto"`
applies these rules after the preprocessing steps:

1. Values on a decimal grid (as recorded, rounded, or differenced) take their
   recorded resolution, [`resolution_digits`](@ref
   WaitingTimes.Preprocessing.resolution_digits), raised to the decimals the
   threshold grid needs.
2. Other values (fluctuations, returns, detrended series) take the smallest
   ``d`` that places the threshold grid, keeps ``w`` at most
   `auto_step_ratio` times the increment scale (the median absolute
   difference of consecutive values, so that the rounding variance
   ``w^2/12`` is negligible against the increments), and changes the
   ``\delta = 0`` distribution by less than `auto_tolerance` in
   Kolmogorov–Smirnov distance when one more decimal is kept.

The choice, the rule that decided it and the distance are recorded in the
preparation record of the series and logged; a configuration whose tolerance
is met at no grid up to `auto_max_digits` fails. `julia scripts/prepare.jl
--config PATH --digits-scan` prints the sensitivity table
([`digits_sensitivity`](@ref WaitingTimes.Preprocessing.digits_sensitivity))
from which a fixed value can also be read. For recorded series whose last
digit is instrument noise the table shows whether a coarser grid leaves the
distributions unchanged; that coarsening is left to the analyst.
The rationale follows the statistical theory of quantisation
[Widrow1996](@cite) and the rounding of statistics to measurement precision
[Cousineau2020](@cite).

## Preprocessing steps

Each entry of `steps` is a table with an `op` key; parameters are validated
when the configuration is loaded. A step is applied, and hashed into the series
identity, with the default of every key it omits and without the keys its
operation does not accept ([`resolved_step`](@ref WaitingTimes.Config.resolved_step));
its values are taken as written, so its choices are lower case as listed,
whereas the choices of the sections are read in any letter case.

| `op` | Parameters | Effect |
|---|---|---|
| `select_range` | `from`, `to` | keep the rows with time (or index) in `[from, to]`, `from <= to` |
| `exclude_intervals` | `intervals = [[a, b], ...]`, `splice = true` | remove the rows in `[a, b)`, with integers `a < b` in the time unit of the series and intervals that may touch but not overlap; with `splice` the time axis closes over the cut, otherwise the rows become missing values, a gap where detection finds their silence and none under `detect = "none"` |
| `round` | `digits` | round the values to `digits` decimals (the original analysis rounded before detrending) |
| `trailing_mean_fluctuations` | `window`, `denominator = "mean"`, `offset = "none"`, `on_nonpositive = "error"` | deviation from the mean of the previous `window` observations. `denominator = "mean"` gives the percentage fluctuation of the papers, `"scale"` divides by the standard deviation of the deviations, `"none"` keeps data units. `offset = "auto"` shifts a series whose minimum is below 1 so that its minimum becomes 1 before a `"mean"` computation (the papers' rule) and leaves any other series unchanged; a number is added as given. `on_nonpositive = "missing"` records a non-positive trailing mean as a missing observation instead of aborting |
| `log_returns` | | `100 log(x_k / x_{k-1})` |
| `log_levels` | `reference = "first"` | `100 log(x_k / x_ref)`, the level in per cent of the first observed value or of a positive number; values must be positive, missing observations stay missing |
| `differences` | | `x_k - x_{k-1}` |
| `detrend_moving_average` | `window` (odd) | subtract the centred moving average and keep the residual |
| `clip_quantile` | `q`, `splice = false` | prune the observations with magnitude above the `q` quantile of the magnitudes (`q = 0.9996`: the extreme 0.04 % of both signs) |
| `clip_extremes` | `fraction = 0.004`, `digits`, `splice = false` | the pruning loop of the 2024 code: remove whole magnitude levels from the top until at most `1 - fraction` of the observed values remain. Written for percentage fluctuations: the first level is the integer part of the largest magnitude, so the removed share can exceed `fraction` by far and a series with all magnitudes below 1 is refused |
| `clip_sigma` | `k = 3`, `center = "mean"`, `scale = "std"`, `splice = false` | prune the observations farther than `k` scale units from the centre; `"median"` with `"mad"` is the robust pair |
| `collapse_ties` | `policy` | resolve equal time stamps (`"error"`, `"first"`, `"last"`, `"mean"`) |

`log_levels` keeps the path of the series and its trends, so a threshold is a move
of a given share of the level, whereas the reference of
`trailing_mean_fluctuations` moves with the series. The grid must then
resolve the typical one-step move, about 0.03 % between consecutive BTC
minute closes: three to four decimals, or `digits = "auto"`.

Pruning discards a measurement as invalid. With `splice = false` (the
default) the value becomes missing and its slot remains, so the time passed;
detection at the cadence of the step records the cut as a gap, whereas under
`detect = "none"` it is no gap, the record being taken as complete outside the
declarations, and the run warns of the rows without a value. The 2024 code did
the same, its time column
keeping the original row indices, and the published results rest on this
treatment. With `splice = true` the row and its slot are deleted and the clock
closes over it. After every step the observed values must be finite; a
non-finite value aborts the run naming the step and the row.

The published treatment of the Trieste series is `round` to the grid,
percentage fluctuations from a 708-hour (lunar month) trailing mean with the
automatic shift, and `clip_extremes` with `fraction = 0.004`. Rom. J. Phys.
69, 111 (2024), §2.3
([doi:10.59277/RomJPhys.2024.69.111](https://doi.org/10.59277/RomJPhys.2024.69.111)),
states the pruned share as 0.04 % of both signs; that figure is a misprint.
The published tables were computed with the 0.4 % rule of the
code, in whole magnitude levels. The shipped `trieste_sea_level.toml` and
`trustee_fuel.toml` carry this treatment, and the test suite compares it on
the first two years of the Trieste record with the output of the 2024 code.

Thresholds are generated on the grid: a linear grid from `min` to `max` by
`step`; a logarithmic grid with `points_per_power_of_ten` between `min > 0` and
`max`, snapped to the grid and de-duplicated; or the explicit `values`.
The earlier name of the key, `points_per_decade`, is still read, with a warning.
[`threshold_list`](@ref) returns them sorted and distinct.

## Dataset descriptors

`configs/datasets/<slug>.toml` records the source, retrieval date, licence,
citation, quantity, unit, sampling and SHA-256 of a raw file. When
`[input].dataset` names one, the checksum is verified before the run and the
descriptor is copied into the collection's metadata; a name without a
descriptor file is refused when the configuration is loaded.

## Source descriptors

A dataset descriptor describes a raw file; a source descriptor identifies
where the data of a run came from when they were produced by another
program, so that every distribution of the collection traces to that
producer's run, version, code and configuration.
`[input].source_descriptor` names any TOML file, by a path relative to the
configuration or absolute; it must exist and parse. The file is recorded,
not interpreted: it is copied byte for byte to `source.toml` in the
collection directory, and its table and SHA-256 are written to the `[source]`
section of `metadata.toml`. The SHA-256 enters the dataset identity, so the
same input from another source run is another collection.
[`source_descriptor`](@ref) returns the table from a loaded collection.

Beside the verbatim table, `[source]` holds a summary in the same keys for
every producer ([`source_summary`](@ref WaitingTimes.Provenance.source_summary)):
`producer`, `producer_version`, `git_tree_sha1`, `git_dirty`, `git_commit`,
`schema` and `identity`, which states whether `git_tree_sha1` is present.
`producer_compat`, `compat_checked` and `compat_satisfied` record the check of
the producer's version against the oldest one whose file contract this
release reads
([`MINIMUM_PRODUCER_VERSION`](@ref WaitingTimes.Provenance.MINIMUM_PRODUCER_VERSION):
DeepSpaceTelemetry.jl 2.5.0, MarketTickStreamer.jl 1.0.0). A version below
the minimum is recorded with a warning; a descriptor without `git_tree_sha1`
is accepted and recorded as having no code identity.

From version 2.5, a finished DeepSpaceTelemetry.jl run directory holds
`descriptor.toml` (schema `deepspacetelemetry-run/1`, `/2` since 3.0, read
alike) with the run identifier, the producer's version and code identity,
the configuration hash, the clock mode, the seed, the payload geometry and
the size and SHA-256 of every table of the run (`examples/telemetry_run.jl`).
A MarketTickStreamer.jl session sidecar, `<session>.meta.toml`, records the
producer's version, commit and dirty flag but no tree hash
(`examples/tick_stream.jl`).

The authoritative key of the producer's code is `git_tree_sha1` with
`git_dirty = false`. `git_commit` adds the history and is filled when the
producer ran from a checkout or was pinned by a full commit hash.
DeepSpaceTelemetry has recorded both since 2.6.1, also for a copy installed
by Pkg; in a descriptor written by an earlier version a missing key means
unknown, and an installed copy leaves `git_commit` empty. An installed copy
of 2.6.1 to 3.1.0 run with its default data root stamps the flag true
spuriously ([Producers](@ref)).
