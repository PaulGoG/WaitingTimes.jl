# Changelog

All notable changes to this project are documented here. The format follows
Keep a Changelog and the project adheres to Semantic Versioning.

## [0.10.3] - 2026-12-10

Two repairs of the write path of a collection and the typography of the
figure labels. No computed result changes, and no collection that complete
sessions wrote.

### Changed

- The variables in the labels of `plot_distribution` and `plot_values` are set
  in italic: `P(τ = k)`, `P(τ > k)`, `k`, `δ` and `N` were upright. The
  formulas are LaTeX strings. The label of the time axis stays a plain string,
  with the italic k of the math alphabet, so that the unit is printed as it is
  given and the label takes the room it took. The threshold-sweep animation of
  the README and the figure of the downstream example set the same variables
  in italic. The annotation of `plot_distribution` is drawn as three lines of
  text at fixed baselines, with its two counts grouped by thousands.
- The annotation of `plot_values` groups the count by thousands, as the tick
  labels do, and states the median exactly: the midpoint of the two central
  values where the count is even, in its shortest decimals, with a minus sign
  where it is negative and as a mantissa times a power of ten below 10⁻⁴. It
  stated the lower of the two central values, as a floating-point number and
  in exponent notation for small values.

### Fixed

- `generate` extended a directory that held a stored series (`series.toml`, or
  files under `distributions/`) and no `metadata.toml`. It wrote new metadata
  from its own preparation, so that the `[series]` table, the list of sessions
  and the creation time described the running session and not what was
  stored, and a collection of an earlier provenance schema passed the schema
  check, which reads that file. Such a directory is now refused with an
  `ArgumentError` before anything in it changes. Since 0.4.0 a session writes
  `metadata.toml` before the series files, in place up to 0.5.1 and by a
  rename since 0.6.0, so that it leaves a stored series without the file only
  where a rename that is not atomic is interrupted; the message names a
  `metadata.toml.tmp` it finds. A first session of a version before 0.4.0
  that stopped did leave this state, and its partitions are of a schema this
  version does not extend.
- A session that stopped after it had written its series file and before
  `series.toml`, followed by a session with the other `[output].format`, left
  `series.csv` and `series.arrow` side by side, and the read side took the
  first in name order, `series.arrow`, which could be the file of the
  interrupted session beside the gaps of the other. `write_series_files` now
  moves a series file of the other format to `series#<k>.<ext>` before it
  writes its own. `read_series_files`, behind `load_series` and the check of
  the stored series, reads a directory with two series files when they hold
  the same table, column for column, and refuses it with an `ArgumentError`
  naming them when they differ, or when one of them cannot be read or holds
  no series.

## [0.10.2] - 2026-12-10

Series and preparation records compare by content. No computed result
changes, and no stored collection apart from the `[series]` metadata of one
whose first session was interrupted before it stored the series.

### Added

- `==` and `hash` of `QuantizedSeries`. Two series are equal when their values,
  times, gaps with kinds and sources, digits, time unit, epoch, declared
  sampling step and declared observation span agree. Integers are compared by
  value, whatever the value and time types of the two series, and the
  preparation record takes no part. A `Set`, or the keys of a `Dict`, now hold
  one of several equal series.
- `==` and `hash` of `PreparationStep` and `PreparationRecord`, on the stored
  form of a step: the form `metadata.toml` holds, in which a symbol is its
  name, a tuple a vector and `nothing` the empty string, with numbers compared
  by `isequal`. A record the pipeline wrote equals itself as read back from
  the collection.

### Fixed

- Two series with the same content compared unequal, and so did two
  preparation records: the types had no `==` of their own, and the fallback
  compares their vectors and dictionaries by identity. `load_series` described
  its result as equal to the series the collection was computed from, which no
  comparison returned. `load_series(c) == s` now holds for the series `s` of
  the session that stored the series, and for the series of a later session
  unless its gap sources differ from the stored ones.
- A session that found a collection without its series files, left by a first
  session that stopped before it had written them, stored its own series and
  kept the `[series]` table that the interrupted session had written to
  `metadata.toml`. The session that stores the series now writes that table,
  so that `load_series` returns the series and the preparation record of one
  session. A collection that an earlier version left in that state stays as
  it is.
- A preparation step whose parameters or summary held a dictionary with keys
  other than strings and symbols could not be written to `metadata.toml`
  (`MethodError`). Such keys are written as their text. Two keys of one
  dictionary with the same text are refused with an `ArgumentError`, in every
  dictionary written to TOML: of a symbol and a string of the same name, one
  entry was dropped silently.
- The docstring of `load_series` says which session wrote what it restores and
  when the series of a later session differs from it: gap sources are labels
  outside the identifiers, so a session that reads a copy of the gap file, or
  of the input, under another name can extend the collection with other
  sources than the stored ones. A session that extends a collection past the
  `Int32` headroom prepares its series with `Int64` values and says so in the
  `quantize` step of its own record; the stored record stays as it was
  written. The docstring also names the canonical form in which a joined gap
  kind of a collection written before 0.10 is read. The docstring of
  `check_stored_series` said that any renamed copy of the input extends the
  collection, which holds for a copy whose name leaves the dataset slug as it
  was. The provenance page said that `gaps.csv` keeps the labels of the
  session that created the collection; they are those of the session that
  stored the series.

## [0.10.1] - 2026-12-08

Ticks at powers of ten are labelled in one font, and the density of the
logarithmic threshold grid is named `points_per_power_of_ten`. The earlier
names remain, deprecated: configurations that write them and code that reads
them keep working, and no stored collection changes.

### Added

- `power_of_ten_ticks(lo, hi)` (CairoMakie extension): tick positions
  `10^lo, …, 10^hi` of a logarithmic axis whose labels carry the exponent as a
  superscript in the font of the tick label. The labels are `Makie.RichText`
  values, where those of `decade_ticks` are strings. `plot_distribution` uses
  it.
- `[thresholds].points_per_power_of_ten`, the density of the logarithmic
  threshold grid, and the field `Settings.points_per_power_of_ten`.

### Deprecated

- `decade_ticks`: use `power_of_ten_ticks`. The function still returns its
  labels in Unicode superscript characters.
- `[thresholds].points_per_decade`: write `points_per_power_of_ten`. The earlier
  name is read with a warning. A configuration that gives both names is
  refused, also when one comes from its `base_config`: the two files must use
  the same name. `Settings.points_per_decade` reads the renamed field with a
  deprecation warning; the field itself carries the new name, which is the
  one `fieldnames`, `getfield`, `hasproperty` and the keyword constructor of
  `Settings` know.

### Fixed

- Tick labels at powers of ten were drawn in two fonts. `decade_ticks` wrote
  the exponent in Unicode superscript characters, of which the text font of
  `figure_theme` holds ¹, ² and ³ alone: the exponents 0, 4 to 9 and the minus
  sign came from a fallback font. The labels of `power_of_ten_ticks` use the
  digits of the text font.

## [0.10.0] - 2026-12-08

The last observation is a candidate when observable time follows it, detection
judges every silence alone, and declared gaps merge whatever the order of the
declarations (provenance schema 7). Every entry under Changed is breaking.

### Added

- `candidate_indices(s)`: the candidate indices of a series, `1:N-1`, or `1:N`
  when an observable instant follows the last observation.

### Changed

- Index `N` is a candidate when an observable instant follows the last
  observation, that is when the observation span, outside its gaps, reaches
  beyond `t_N`. It is then right-censored, with `lower = C_N` (the time to the
  end of its stretch, possibly 0) and the sentinel `upper`, and in `:elapsed`
  mode censored at the time to the last observable instant of the record;
  `n_candidates`, `n_right_censored`, both censoring histograms and
  `admissible_starts` count it. 0.9.0 left it out, one start per record, a
  relative effect of order `1/N` on one record that pooling short records does
  not remove, whereas now the `:exact` weight and the censored sample of an
  event-driven record with a span fixed by a calendar hold with index `N`
  counted. Nothing changes without observable time after `t_N`: without a
  declared span, with a span that ends one unit after the last observation, and
  on a sampled record with a declared step, detected at the cadence of that
  step, whose lattice instants after `t_N` are gaps. The online estimator declares no end of observation and keeps
  `n_seen - 1` candidates. On `time_axis = "index"` the span ends with the last
  row inside the clock span, so an event-driven record with a declared end has
  `N` candidates on the elapsed axis and `N - 1` on the index axis.
- Detection judges every silence alone. A silence is a maximal run of
  consecutive instants of the sampling lattice, inside the observation span,
  that hold no observation and lie in no declared interval; it ends at an
  observation, at a lattice instant hidden by a declared interval, or at an end
  of the span, and is unobserved time when the spacing of its two ends,
  `step·(u + 1)` for `u` instants, exceeds the cadence. 0.9.0 added the
  uncovered instants on the two sides of a declared interval between two
  consecutive anchors, an anchor being an observation or an end of the span;
  0.10.0 judges each side alone. The two agree where no declared interval
  hides a lattice instant between two consecutive anchors, and wherever the
  cadence is less than twice the step of the lattice (the default cadence in
  particular); elsewhere the detected gaps of 0.10.0 are a subset of those of
  0.9.0. On 20 000 sessions of ten time units
  with an arrival at each unit with probability 0.2 and continuous independent
  values, separated by declared closures, the exact survival at `δ = 0` after
  five steps is 0.615. The `:exact` Kaplan–Meier estimate from the stored
  products was 0.554 with a cadence of ten units and 0.302 with one of four
  under 0.9.0. It is now 0.613 under `detect = "none"` and with cadences of 100
  and of ten units, the latter detecting the 2 074 sessions without an arrival
  and nothing else, which moves no censoring time; a cadence of seven units
  gives 0.566 and one of four 0.389. `declare_gaps` on a series that already
  holds detected gaps still does not apply the cadence again: a detected gap is
  cut around the new declaration and its parts stay.
- Declared entries merge when they overlap, or when they touch and have a kind
  in common, a kind being the set of its `+`-joined parts; the merged entry
  has the union of the kinds, in the order of `GAP_KINDS` reversed, and the
  sorted distinct sources of its parts, joined by `;`; an entry that merges with
  nothing keeps its source as given. The result no longer depends on the order
  of successive `declare_gaps` calls nor on the names of the kinds; since 0.9.0
  it did not depend on the order of the entries within one call. `unknown` is kept in a joined kind
  (`hole+unknown`). Touching entries without a common kind stay separate.
- `class_totals(class, s)` takes the series, over whose candidate indices it
  counts; the one-argument method is removed.
- Provenance schema 7 (`waitingtimes-provenance/7`). Identifiers are unchanged.
  A collection of schema 6 or earlier is read as written and is not extended
  (a joined kind that such a collection stores out of order, with a repeated
  part or with `detected` among its parts is read in canonical form,
  `hole+session` as `session+hole` and `detected+hole` as `hole`);
  functions evaluated on its loaded series (`classify`, `admissible_starts`,
  `censoring_counts`) follow the rules of this version.
- `describe` takes the share of gaps over the span of the model, `[t_1, t_N + 1)`
  without a declared span.

### Fixed

- Series at the full width of the time type are classified as under 0.8.0, a
  regression of 0.9.0; `segment_table` alone refuses a segment whose `stop` or
  `positions` does not fit. `ks_distance` compares supports beyond
  `typemax(Int64)` exactly.
- Arguments outside the time type are refused with an `ArgumentError` naming
  them, and a declared interval whose end is not a whole number likewise. A joined
  kind must be canonical, its parts distinct, none of them `detected`, in the
  order of the merge: a series or a declaration with another one
  (`detected+hole`, `hole+session`) is refused. `detect_gaps` refuses times that
  do not strictly increase or that leave the lattice of a declared step,
  `classify` a negative waiting time or a wait from index `N`, and
  `class_totals` and `censoring_counts` a class vector of another length than
  the series, a class code they do not know, and a class of index `N` other
  than right-censored.
- A session that extends a collection compares the prepared series with the
  stored one in values, times, gaps, gap kinds, declared step and declared
  span; gap sources are file names, which the identifiers leave out, and are
  not compared. The sources and kinds of `gaps.csv` are read back as text: a
  source that reads as a number, a date or a Boolean (`"2024"`) made the stored
  collection impossible to load or to extend. `load_collection` validates `sampling_step_declared`,
  `span_declared` and `span` of a collection of schema 6 or later. A gap file is
  type-checked: intervals as pairs of integers, `kind` and `source` strings.
  `[gaps].cadence` is checked against the step only under
  `detect = "cadence"`. Under `detect = "none"` the warning counts the rows
  without a value in the observation span, on the declared lattice and outside
  the declared gaps, and the log of the silent lattice instants does not count
  them again. The check of the declarations tests spacings beyond
  `typemax(Int64)` without overflow and names the gap file. Series files hold
  `Int64` times and gap bounds and values of `Int8` to `Int64`; a quantity
  outside `Int64` is refused with an `ArgumentError`.
- The documentation states the conditions under which the `:exact` and
  `:elapsed` weights and the censored sample hold, as sufficient conditions:
  completeness of the record outside its gaps, an observable set independent
  of the samples of the source, and one law of the wait at every admissible
  start; the closed forms of the weight on complete regular records only; and
  the index axis, on which a declared interval that covers no row closes. In
  the 0.9.0 entry, the `:elapsed` count of `admissible_starts` is no longer
  said to be fewer than `N - k/step` on a gapped record, the `:exact` weight
  is stated for a sampled record and gains the conditions on the span and of
  one law of the wait at every start, completeness
  under detection is stated as it is used (a silence whose ends are at most the
  cadence apart hides no sample, not its converse), and the estimate of 0.554
  at a cadence of ten units is attributed to silences joined across a closure,
  not to silences inside the sessions.

## [0.9.0] - 2026-12-05

A series declares how it was observed, by its sampling step and its observation
span, and the bounds of every wait, the censoring times and the number of starts
from which a wait is observable follow from the stretches of observed time
(provenance schema 6). Every entry under Changed is breaking.

### Added

- Declared sampling step: `[input].sampling_step` (keyword `step` of
  `QuantizedSeries` and of `Preprocessing.quantized_series`) states that every
  sample of the source, observed or not, lies on the lattice `t_1 + step·ℤ`. The
  declaration is checked on the spacings. A gap that hides no instant of the
  lattice then leaves the classes alone, the bounds are multiples of the step,
  and a gap-crossing wait is at least `lower + step`. Without it every time unit
  may hold a sample, as before, and `sampling_step` remains the greatest common
  divisor of the spacings, which says nothing of the unobserved samples. A step
  declared on the clock makes the row ordinal the declared lattice of an
  index-axis series.
- Declared observation span: `span = [start, stop]` in the `[gaps].declared` file
  (keyword `span`) states the interval over which the source was observed where
  it differs from the first and last observation: a session that opens before its
  first print, an acquisition that ends after its last event, samples lost before
  the first or after the last delivered one. Gaps may lie anywhere in the span.
- `admissible_starts(s, k; mode)`: the number of indices from which a wait of `k`
  time units is observable, a property of the record alone. In `:exact` mode it
  is the weight of a law truncated by a sampled record, provided the span and
  the gaps depend neither on the values nor on the times of the samples and
  the wait has one law at every start: `N - k/step` on a complete regular
  record with a declared step, and the sum of `(length - k/step)_+` over the
  segments of a regular record whose every missing sample is a gap. On an
  event-driven record this version leaves the last observation out of the
  count, which 0.10.0 changes.
- `segments.csv` gains the column `positions`, the number of lattice instants of
  a segment (those of the declared step, else time units), and `[series]` the
  keys `sampling_step_declared`, `span` and `span_declared`.
  `Preprocessing.read_gap_span` reads the span of a gap file.
- The examples declare what their producers state. `telemetry_run.jl` declares
  the sample period as the step, the span from the payload origin to the last
  generated row, and every hole of the record listed in `masks/gaps.csv`, those
  before the first and after the last delivered sample included (85 of the 167
  holes of the shipped scenario); `tick_stream.jl` declares the calendar's
  closures and the span from the first open to the last print.

### Changed

- Provenance schema 6 (`waitingtimes-provenance/6`). A collection of schema 5 is
  read as written, with the censoring histograms and dense bounds of 0.8, and is
  not extended. The identifier of a configuration that declares no sampling step
  is unchanged; a declared step enters the series identity. For such a
  configuration the waiting times, the classes, the distributions and the
  `:elapsed` censoring histograms are those of 0.8.0, and with detected gaps
  alone so is everything else; the entries below say what differs with declared
  gaps. A `span` key in a gap file written for 0.8.0 was ignored by that version
  and is honoured now, under the same identifier.
- Declared gaps keep their extent. A detected gap is no longer merged into the
  declared ones it overlaps: it is cut around them, and detection measures the
  silence outside the declarations, on the lattice and within the span. A closure
  is therefore not detected because of its own length, and the stretch before it
  ends at its declared start instead of one unit after the last observation. Gap
  tables and `segments.csv` of series with both kinds list them apart. On
  sessions of ten time units of random arrivals separated by declared closures, a
  Kaplan–Meier estimate from the stored products gives 0.613 after five steps
  against an exact 0.615, with detection off or with a cadence of 100 units,
  whatever the length of the closures; 0.8.0 gave 0.39 with closures of fifteen
  units and a cadence of ten. A cadence of ten units, which detects silences
  joined across a closure, still biases the estimate (0.554), and one of four
  units gives 0.302: a detected gap on an event-driven record is an inference
  from silence and follows the last event.
- `classify`, the `:exact` horizon rule and the dense files take their bounds
  from the end of the stretch of observed time that holds the index, as the
  `:exact` censoring histogram of 0.8.0 already did; `lower` of an index that is
  not exact equals its censoring time. The bounds grow for a declared gap that
  starts later than one time unit after the last observation before it, where
  0.8.0 stopped at that observation; this rests on what the gap list asserts, now
  documented: with `detect = "cadence"` a silence whose ends are at most the
  cadence apart hides no sample, and with `detect = "none"` the record is
  complete outside the declared gaps. A run under `detect = "none"` warns of the rows without a value
  that no declared gap covers and, with a declared step, logs the number of
  lattice instants outside the declared gaps that hold no observation.
- In `:elapsed` mode an index without an observed passage is censored at the last
  observable instant of the record: `t_N - t_n` as before without a declared
  span, and with one the time to the last instant of the sampling lattice in
  the span that lies in no gap. The censoring is independent of the waits only when that instant is fixed
  by a calendar or a requested interval, not when the span ends at the last
  event.
- `segment_table` and `segment_runs` describe the stretches of observed time,
  where 0.8.0 took a segment from its first to its last observation: with
  declared gaps the rows of `segments.csv` and `n_segments` differ. A
  segment of an event-driven record may hold no observation, and `segment_runs`
  returns `(first, last, start, stop, positions, kind_before, kind_after)`.
  `merge_gaps` cuts detected entries around declared ones and its result no
  longer depends on the order of the entries; `declare_gaps` accepts an interval
  anywhere in the span.
- `[gaps].cadence` defaults to the declared sampling step; a cadence below it is
  refused. `Preprocessing.quantized_series` builds the gap list in one pass, so
  that detection sees the declarations, and `QuantizedSeries(x, digits; times,
  step)` detects at the cadence of a declared step by default. A key of the gap
  file other than `kind`, `source`, `intervals`, `gaps` and `span` is ignored
  with a warning.
- `detect_gaps` compares a spacing wider than the time type with the cadence;
  0.8.0 took it for a gap whatever the cadence.
- `empirical_distribution` refuses, with classes handed in, a waiting time that
  is negative or reaches beyond the last observation.
- The examples run against DeepSpaceTelemetry 3.5.1 and MarketTickStreamer
  2.4.1, pinned by commit; their collection contract asserts schema 6.

## [0.8.0] - 2026-12-02

Censoring histograms that form, with the distribution, a right-censored sample
in either mode (provenance schema 5), and a guard against reusing a workspace on
another series. Every entry under Changed is breaking.

### Changed

- Provenance schema 5 (`waitingtimes-provenance/5`). The censoring histogram
  holds every candidate index the distribution leaves out, at the time at which
  its wait is censored, so that a Kaplan–Meier or another right-censored
  estimator runs on the partition and the histogram alone. In `:elapsed` mode
  these are the indices without an observed passage, at the elapsed time to the
  end of the record, `t_N - t_n`; 0.7.2 stored the time to the last observation
  before the first gap after the index, too short wherever a gap followed it. In
  `:exact` mode they are the gap-crossing and the right-censored indices, at the
  end of the stretch observed before the first gap, one time unit before the gap
  starts; 0.7.2 stored the right-censored ones alone, at the last observation
  before the gap. Leaving out the gap-crossing waits made the survival estimate
  fall short (on independent values split by gaps, 0.15 instead of 0.5 after one
  step), and censoring at the last observation depends on the waits when a
  declared gap starts after it, as a closure does on an event-driven record
  (0.39 instead of 0.61 after five steps on sessions of random arrivals). Partitions, class counts, summaries and dense files are those of
  0.7.2; only the censoring histograms of series with gaps change. The censoring
  is independent of the waits, as a Kaplan–Meier estimate needs, only under the
  conditions the Pipeline page states: in `:elapsed` mode on a regular sampling
  grid; in `:exact` mode when, in addition, the gaps depend neither on the values
  nor on the times of the observations (missing samples unrelated to the values,
  gaps declared from schedules or closures without detection) and the law of the
  wait is the same at every position relative to the gaps. Gaps detected on an
  event-driven record, the end of such a record, pruning that keeps the slot and
  waits that follow a schedule of gaps break it, whatever censoring time is
  chosen from the record.
  Identifiers are unchanged, so a consumer keys stored results on the
  identifier and the schema. `generate` refuses to extend a collection of
  another schema before anything in its directory changes; such a collection is
  read as written.
- A kernel refuses a workspace built on another values array, and the device
  kernel one built on another times array, with an `ArgumentError` (0.7.2 threw
  a `DimensionMismatch` for another length and accepted another series of the
  same length, giving wrong waiting times); the host kernels throw a `TypeError`
  from their keyword instead when the workspace holds another element type. The check compares the arrays by
  identity, in O(1). The workspaces of the guarded scan (`SearchWorkspace`), the
  segment tree, the Fenwick sweep and the device kernel hold these arrays, which
  changes their constructors; a series derived by `declare_gaps` copies its
  values and needs a workspace of its own.
- `ComparisonResult` and `KernelSummary` gain the field `kernel_seconds`, which
  changes their positional constructors.

### Added

- `kernel_seconds`: the time of each compared kernel at each threshold, and its
  sum over every threshold in the kernel summary. `scripts/crosscheck.jl` writes
  it in the new column `kernel_seconds`; `seconds` stays the time of the
  reference kernel.
- `SearchWorkspace(q)` builds the workspace of the guarded scan on the values `q`.

### Fixed

- The Geisenheim dataset descriptor replaces `retrieved = 2024-11-08`, which
  precedes the last row of the file (2024-11-12 22:00), by
  `retrieved_not_before = 2024-11-12`; the date of the download is not recorded.
- The `classify` docstring and the Pipeline page state what the bounds mean: an
  exact wait is the point `lower = upper = τ`, a gap-crossing wait lies in
  (`lower`, `upper`], and a right-censored index exceeds `lower`, its `upper`
  being the sentinel `typemax`.
- The examples run against DeepSpaceTelemetry 3.5.0 and MarketTickStreamer
  2.4.0, pinned by commit; their collection contract asserts schema 5.
- The README and the Validation page cite the dense crosscheck at version 0.7.2.

## [0.7.2] - 2026-11-29

Fixes found in a review of every change since 0.6.1.

### Fixed

- `scripts/run_pipeline.jl` writes the index files when it is stopped with
  Ctrl-C (`SIGINT`). A script run ended on that signal without raising an
  `InterruptException`, so the partitions written since the last checkpoint
  stayed out of the index (55 files, none indexed, in a run stopped before its
  first checkpoint), and the next run computed them again. The script then exits
  with status 130. A process ended by another signal still resumes from its
  last checkpoint.
- The error that stops a session, or refuses it before it writes anything, is
  written to `run.log` with its stack trace. The log of a session refused by the
  memory bound, the identity or the stored series did not say why, and the
  file logger wrote the backtrace of a failed index write as raw pointers.
- The `README.md` of a collection names the formats of the files it holds.
  Sessions configured with different `[output].format` (`configs/quickstart.toml`
  writes CSV and `configs/eur_usd.toml`, which names the same collection, Arrow)
  write partitions of both formats, and the README named only the format of the
  latest session, also for the series file the first session wrote.
- `OnlineWaitingTimes` tests `upper_bound` on the real value before quantising
  it: under `bound_policy = :skip` a value above the bound that does not fit the
  value type, and `Inf`, raised an `OverflowError` or an `ArgumentError` and
  stopped the stream instead of being skipped.
- `DeviceSearch` refuses value and time types wider than 64 bits with an
  `ArgumentError`; the SPIR-V targets, among them the CPU backend of
  KernelAbstractions 0.10, have no 128-bit integers, and the kernel failed to
  compile.
- `QuantizedSeries` refuses `Bool` values and times: `Bool + Bool` is an
  `Int`, and the segment tree raised a `MethodError` where the other kernels
  returned waiting times.
- A tick configuration whose time column is empty, set in the file or passed
  on by a base configuration such as `quickstart.toml` with
  `time_unit = "sample"`, is refused with advice an overlay can follow (set
  `time_column = "time_ns"` and `time_unit = "nanosecond"`); the message asked
  to omit keys inherited from the base, or named a time unit the file did not
  set.

### Changed

- The four-argument `empirical_distribution` refuses classes other than those
  `classify(τ, s)` gives, at every candidate index and with or without a
  horizon (`ArgumentError`). It refused a gap-crossing class with no gap after
  it only when the wait exceeded the horizon, and accepted an exact class on
  an index without a passage, or a code that is no class.
- Documentation: the horizon rule of `:exact` mode takes a passage to be
  possible at every time unit of a gap, as the lower bounds of `classify` do,
  so that on a time axis whose sampling step exceeds one unit, or before a
  declared gap that starts after the last observation, a wait whose first
  possible passage on the sampling grid lies beyond the horizon stays
  gap-crossing (the shipped configurations use unit steps, where the rule is
  exact); a kernel checks a workspace it is passed against the series by its
  length only; the distributions of `OnlineWaitingTimes` equal those of the
  batch evaluation on a series without gaps, and a value skipped under
  `bound_policy = :skip` makes the batch series gapped; the pending heap under
  a horizon holds at most, not below, twice the samples of one horizon or 1024
  entries; interrupts and signals on the Pipeline page, the session log on the
  Provenance page.

### Added

- Tests: every kernel against the definition evaluated in `BigInt` at the
  ends of nine value types and five time types, with the threshold one beyond
  the headroom raising an `OverflowError`; the gap-crossing lower bound and
  the horizon on series with two gaps inside one wait; the horizon on a time
  axis of step 60; inconsistent classes; the upper bound before the value type;
  128-bit types refused by the device kernel and `Bool` series refused; the
  tick message; the session log of a refused session; the README of a
  collection written in two formats.

## [0.7.1] - 2026-11-28

Fixes found in a review of 0.6.2 and 0.7.0, and the small items left open by
them.

### Fixed

- Under a `horizon` in `:exact` mode a gap-crossing wait longer than the
  horizon is right-censored only when the observations before its gap already
  span the horizon; otherwise its passage may lie in the gap within the
  horizon, and it stays gap-crossing. It was counted as censored at the horizon
  whatever its gap, so that `n_right_censored` was too large and
  `n_gap_crossing` too small. `:elapsed` mode, where the time across a gap
  counts as elapsed, and series without gaps, like the streams of
  `OnlineWaitingTimes`, are unchanged. The documentation no longer states that
  every right-censored index of such a distribution is censored at the horizon:
  an index without an observed passage is censored at its lower bound from
  `classify`, which can be shorter.
- `select_range` compares its bounds as written when the configuration is
  loaded: integer bounds beyond 2^53 (nanosecond epochs) that differ but share
  one `Float64` passed the check with `from > to` and failed in `prepare`.
- An empty `[input].value_column` is refused on load. On a tick file the reader
  read the column `price` while the identity hashed `""`, so that one series
  had two identifiers.
- A threshold whose grid integer leaves `Int64` (`1e4` at 15 decimals) is
  refused on load, or under `digits = "auto"` when the grid is built; it raised
  an `InexactError`.
- `check_threshold` accepts every threshold that fits a 128-bit value type: on
  a negative `Int128` series the headroom wrapped around and every threshold
  was refused, and `UInt128` values raised an `InexactError`.
- `record_length` and `segment_table` raise an `OverflowError` on a record
  whose number of grid positions, or whose stop after the last observation,
  leaves `Int64`; both wrapped around to `typemin(Int64)`. `detect_gaps` takes
  a spacing beyond the time type for a gap; it wrapped around and the gap was
  missed.
- `trailing_mean_fluctuations` takes an unsigned `window` as the same signed
  one, and its window totals from compensated partial sums restarted every
  `window` values, as `detrend_moving_average` does since 0.6.2: after a spike
  the running sum carried its rounding error through the rest of the series
  (1.2·10⁻⁵ after a value of 10¹² among values near 1). On integer data, like
  the Trieste record of the shipped configuration, both sums are exact.

### Changed

- A collection written by 0.7.0 whose series changes under these fixes
  (`trailing_mean_fluctuations` on non-integer data, where the rounding of a
  window total flips a value at the grid) is not extended by a session of this
  version, which stops with an `ArgumentError`; generate it again in another
  directory.
- The four-argument `empirical_distribution` refuses waiting times of another
  length than the series (`DimensionMismatch`) and, under a horizon in `:exact`
  mode, a class that marks an index gap-crossing with no gap after it
  (`ArgumentError`).
- `OnlineWaitingTimes` checks each threshold for waits beyond the time type
  once per sample instead of twice.
- Documentation: the cost of the naive scan states `m_n − n` for a
  right-censored index; the late reference check covers the thresholds of its
  own session; a declared-gap file enters the identity by its bytes, while the
  default source label of its gaps, the file's base name, does not.

### Added

- Tests: the horizon on the hand-computed gapped series at two horizons in
  both modes, and on classes that do not belong to the series; integer `select_range` bounds beyond 2^53; an empty value
  column, also of a tick file; a threshold beyond the `Int64` grid; 128-bit
  value types; the record length, the segment stop and a gap at the end of the
  time type; an unsigned window and a spike in `trailing_mean_fluctuations`.

## [0.7.0] - 2026-11-27

The identifiers name the series they stand for: the reader options and the
defaults of the preprocessing steps enter the identity, so every identifier
changes. Collections of 0.6 load as before (except the series of one whose
record spans more than `typemax` of its time type, see below); generate them
again to extend them. Every entry under Changed and Removed is breaking.

### Changed

- The dataset identity hashes the reader options `format`, `delimiter` and
  `header`; the same file read with and without a header row gave two series
  under one identifier. The series identity hashes the time format and the
  time axis always (they entered only when set away from their defaults), and
  every preprocessing step with the default of each key it omits and without
  the keys its operation ignores (`Config.resolved_step`, the form in which
  the step is applied): a step written with or without its defaults names the
  same series, and a later change of a default names another. Values are
  hashed as written, so `k = 3` and `k = 3.0`, or a reader option a format
  does not use, still give one series two identifiers. Every dataset, series
  and collection identifier changes.
- The four-argument `empirical_distribution` leaves `class` unchanged. Under a
  `horizon` it used to mark the waits it censors in `class`, so that
  `censoring_counts(class, lower)` counted them at their lower bound (the
  observed waiting time of an exact wait, the time to the last observation
  before the first gap of a gap-crossing one) instead of the horizon; the
  result's `n_right_censored` counts them, censored at the horizon.
- The preparation record names the input file by its path relative to
  `[output].root`, the directory that holds the collection, instead of the
  path written in the configuration, which was relative to a configuration
  directory that is not recorded. When the two share no directory below the
  filesystem root, it names the file alone. The schema string is unchanged.
- A `QuantizedSeries` whose record spans more than `typemax` of its time type
  is refused. Every batch kernel wrapped `t_m − t_n` around on such a series,
  while the streaming kernel raised. It arises with `Int32` times built
  directly, or from a configuration with nanosecond times over more than 292
  years; the series of a collection of 0.6 holding one no longer loads
  (`load_series`), and the collection cannot be extended.

### Removed

- `PACKAGE_ROOT`: it named the package directory at precompilation, which a
  moved depot or a system image leaves behind. The code identity reads the
  directory of the loaded code (`pkgdir(WaitingTimes)`).

### Added

- `Config.resolved_step`.
- Tests: reader options in the dataset identity; the quickstart identity
  written out by hand and its identifiers pinned against `sha256sum`; a step
  with and without its defaults and with an ignored key names one series; for
  every operation, the resolved step gives the series the configured step
  gives; the record span against the time type; the horizon on a gapped series
  in both modes; `resolved_step` on a step without a valid op; the removed
  `PACKAGE_ROOT`; the recorded input path for an output root on another tree.

## [0.6.2] - 2026-11-27

Fixes found in an audit of the whole package, among them the pruned share of
`clip_extremes` on a series with missing values, now tested against the 2024
generator on the Trieste record; timings measured again.

### Fixed

- `export_legacy` names its files as the 2024 generator did, with the
  threshold printed as a floating-point value (`…deltais0.005.dat`), so that
  the tools written against that generator find them; the fixed decimals of
  the partition names (`…deltais0.0050.dat`) matched only thresholds without
  trailing zeros. The bytes of the files are unchanged.
- A session no longer extends a collection with the distributions of another
  series. The identifiers hash the configuration, and a reader option outside
  the identity (`format`, `delimiter`, `header`) or another version of the
  preprocessing can give another series under the same identifier: `generate`
  compares the series it prepared with the stored one and stops when they
  differ, also when the collection has lost its `series.toml`. A session
  refused by the identity, the stored series or the memory bound writes
  no file into the collection but its log; it used to leave its configuration
  snapshot, and on a new collection the metadata and the series files.
- The index files are rewritten when a session stops on an error or an
  interrupt, not only at the checkpoints, and a partition file that the index
  does not list (left by a killed process) is backed up as `<name>#k.<ext>`
  before its threshold is written again; it used to be replaced. When the
  index cannot be written, the failure is logged and the error that stopped
  the session is the one raised. Under `[output].overwrite` the thresholds to
  rewrite leave the index files before the first of them is written again;
  after an error, or a killed process, while their files were written, the
  index named a file that had been moved aside or rewritten under the old
  checksum, and the next session skipped the threshold. An overwrite session
  that stops thus leaves out of the index the thresholds it has not written
  again yet; their old files stay in place. A disagreement of a reference
  check after the last threshold removes every threshold of the session from
  the index, so that the next session computes them again; those indexed at a
  checkpoint were kept.
- `parse_threshold` refuses a literal beyond the `Int64` grid; `"20000"` with
  15 decimals wrapped around to another threshold. `narrow_integer` accepts
  `typemin(Int64)`, where `abs` failed.
- `OnlineWaitingTimes` refuses a sample whose target overflows the value type
  before any threshold has been fed (the first states had already taken it),
  and under a declared upper bound such a target counts as unreachable instead
  of raising. `check_threshold` raises `OverflowError`, not `InexactError`,
  for a threshold beyond the value type of a negative series.
- Declared gaps of one kind that come to touch when they absorb a detected
  gap are one gap; they stayed two, and a second merge joined them. A
  declared gap across two detected gaps absorbs both; the second stayed a
  detected gap overlapping it, and `declare_gaps` refused the result.
- Configuration values that validated and failed later are refused on load:
  `select_range` with `from > to`, an `[input].dataset` without its
  descriptor file, and a section that is not a table. Tick files given an
  empty time column are refused as well: the reader put the defaults
  (`time_ns`, nanoseconds) in its place while the identity recorded the time
  unit `sample`; omit both keys for the defaults. The `chunk_size` warning is
  no longer raised while the reference kernel uses the key.
- Floating-point time stamps from `maxintfloat` of their type on (2^53 for
  `Float64`, nanosecond epochs written as `…789.0`; 2^24 for a `Float32`
  column of an Arrow file), where one float stands for two or more integers,
  are refused;
  they were rounded to the nearest representable integer. The refusal holds
  for every such stamp, also one that happens to be exact (whole seconds in
  nanoseconds); write these stamps as integers.
- `detrend_moving_average` sums its windows with compensated partial sums
  restarted every `window` values, so that the rounding error of a window
  comes from its neighbourhood alone; on a long series at a high level the
  residuals carried the rounding error of prefix sums over the whole series
  (4·10⁻⁷ at 10⁶ points near 6·10⁴), and after a spike or a level drop that
  of the values before it.
- The host memory estimate counts the prepared input held through a session
  and both ends of a gap interval, and no longer charges the workspace of a
  GPU kernel to the host.
- `clip_extremes` takes the pruned share of the observed values, as the 2024
  code did, which dropped the rows without a value before it counted; the
  share was taken of every row, so that on a series with missing values the
  loop could run a pass longer and remove one more magnitude level (73 values
  against 70 on the years 1927 and 1928 of the Trieste record). The series of
  the shipped configurations are unchanged: on the whole Trieste record both
  rules stop at the same pass, and the fuel-consumption record has no missing
  value.
- `scripts/launch_run.jl` starts its run again. Since 0.4.0 it stopped with a
  `MethodError`, because `detach` was applied to the redirected command
  instead of the command.
- `scripts/crosscheck.jl` runs with KernelAbstractions in its environment
  (`--env test`) and then includes the device kernel on the CPU. It loaded
  the package inside the function that went on to build the kernel, where the
  backend probes defined by the extension are not yet visible, and stopped
  with an `ArgumentError`.
- Waiting times beyond `typemax` of the time type, possible with a narrow
  `time_type`, wrapped around in `StreamingState` and `OnlineWaitingTimes`:
  `update!` of a state returned them negative, compaction under a horizon
  kept the index, and the estimator raised only after the pending index had
  left the heap. Under a horizon such an index is now evicted; without one, a
  sample that would resolve it raises an `OverflowError` before any state
  changes. `StreamingState` records the time of its first sample
  (`first_time`, a new field, so that its positional default constructor takes
  one argument more).
- `detrend_moving_average` takes an unsigned `window` as the same signed one;
  the index arithmetic wrapped around (`BoundsError`).
- The code identity of a session is read from the directory of the loaded
  code, so a depot moved after precompilation still records it; the
  precompiled `PACKAGE_ROOT` named the old location, and `generate` stopped
  with an `ArgumentError`. A session records the git state `"unknown"` for a
  package directory inside a repository with another top level (a depot under
  version control), not the state of that repository; `git_state` itself is
  unchanged.

### Changed

- A collection written by 0.6.1 whose series changes under these fixes
  (`clip_extremes` on a series with missing values, `detrend_moving_average`
  where the rounding of a window sum flips a value at the grid, declared gaps
  that now merge) is not extended by a session of this version, which stops
  with an `ArgumentError`; generate it again in another directory.
- The preparation record names the input file as the configuration does, not
  by its absolute path, and records its size in bytes.
- `threshold_list` builds its thresholds from the grid integers.
- Documentation: installation by URL in the README and on the home page; the
  collection layout lists `README.md` and `sessions/<id>.hardware.txt`; the
  memory bound of a horizon is stated against the largest number of samples
  within one horizon, and the logarithmic growth of the pending set for
  independent values at `δ = 0`; declared gaps and `time_original` refer to
  the clock after the preprocessing steps; the dense verification on the
  dataset grids is dated, and was repeated on 2026-11-25 at commit `8b506cb`
  with zero differing indices on all 7 124 thresholds; the docstrings of the
  figure functions are kept with their declarations, so that the API page
  shows them in full; the README states what each component has been tested
  on; a broken cross-reference fails the documentation build; the timing
  figure of the README and the timings on the Kernels page come from one
  measurement on an idle machine.
- Dependabot also watches the environments of `test/device`, `bench`,
  `scripts` and `examples`, except the two producers, whose pinned commits
  are moved by hand.

### Added

- Tests: every kernel on one- and two-point series and at the ends of the
  `Int32` range; the streaming state and the online estimator against the
  reference kernel on every prefix of a record; the heap bound after a burst;
  gaps next to the first and the last observation; the four 2024 EUR-USD files
  by name and by byte through `export_legacy`; a kernel that disagrees in
  `validate`; the early reference check when the largest threshold exceeds
  the work bound; an identifier with a float and a step table pinned against
  `sha256sum`.
- Test fixture for the published treatment of a pruned series: the first two
  years of the Trieste record (`test/fixtures/sealevelTrieste_1927_1928.csv`)
  and four distributions written from them by the 2024 generator with the
  rolling-average fluctuations and the pruning switched on
  (`test/fixtures/legacy_trieste/`). The steps of the shipped
  `trieste_sea_level.toml` reproduce their supports and probabilities;
  `test/fixtures/README.md` records the origin of every fixture.

## [0.6.1] - 2026-11-17

Marker outlines of the figure theme; housekeeping of the README assets and the
test fixtures.

### Added

- `stroke_color(color; factor = 0.6)`: the outline colour of a marker drawn in
  `color`, the same hue with the red, green and blue components scaled by
  `factor`, opacity kept; elementwise for a vector of colours.
- `.gitattributes` turns off line-ending conversion for the test fixtures, so
  a checkout with `core.autocrlf` keeps their bytes, their checksums and the
  identifiers pinned from them.

### Changed

- `docs/make_readme_assets.jl` records the run that produced each asset
  (time, commit, version and, for the sweep, the collection) in that asset's
  entry of `docs/src/assets/PROVENANCE.toml`; a run with `--only` used to
  overwrite one stamp shared by all assets. The sweep animation is rendered
  again from the current Geisenheim collection and is byte-identical to the
  0.1.0 rendering.

### Fixed

- `figure_theme()` outlined every scatter marker in black, including the
  markers that Makie draws inside other recipes: the caps of `errorbars` and
  `rangebars` came out as black bars instead of in the series colour. The
  outline keeps its width of 1.5 but has no colour of its own, so a marker is
  outlined only when a stroke colour is given; the documentation example
  outlines its markers with `stroke_color`. Figures that relied on the
  default black outline now draw markers without one. The width is now the
  theme's `markerstrokewidth`, so `scatterlines` and the other recipes with
  markers take it too; before, their markers had no outline even when a
  stroke colour was given.
- `docs/make_readme_assets.jl --only` with two or more comma-separated names
  took the list for the collection directory; an unknown name now stops the
  run instead of regenerating nothing, and only the sweep reads a collection.
  Without a directory argument, several Geisenheim collections under `data/`
  are refused instead of taking the first by name.

## [0.6.0] - 2026-11-16

The package ends at the distributions: model fitting leaves it for a
downstream package.

### Removed

- `examples/legacy_fit.jl` and `examples/published_fits.jl`, the fitting
  recipe of the 2024 analysis and the reproduction of Table 1 of the 2026
  paper; the README figure with the scale-free and Pareto-Tsallis fits; the
  tail fit of the downstream example, which now reads a collection back into
  its distributions. Optim leaves the examples and documentation
  environments.
- Names documented as internals are no longer exported from the submodules
  or declared `public`: `Provenance.write_toml`, `read_toml`, `file_sha256`,
  `session_id`, `toml_ready`, `record_to_dict`, `dict_to_record`,
  `write_hardware_fingerprint`; `Orchestrator.make_kernel`,
  `estimate_memory_bytes`, `dataset_descriptor`; `Monitoring`
  (`with_run_logging`, `run_progress`, `log_level`), which is no longer a
  public module; `Preprocessing.apply_steps`, `terminal_overview`;
  `Backends.cpu_backend`; and every `Storage` name except
  `partition_path` and `write_collection_readme` beside the exported read
  side. They remain reachable qualified or by explicit import, outside the
  contract.

### Fixed

- Two sessions of one collection started within the same UTC second took the
  same identifier, and the second overwrote the session record of the first.
  A session whose identifier is taken gets the suffix `-2`, `-3`, ….
- `metadata.toml` and the session records are written beside their
  destination and moved into place, as `index.toml` was; a run killed while
  writing no longer leaves a collection that cannot be loaded or resumed.
- A run interrupted between `gaps.csv` and `series.toml` left the later
  series files unwritten in every later session; a resumed session writes
  them.
- Configuration values that validated and failed later are rejected on load
  with the key named: a choice that is not a string (`detect = false`), a
  delimiter of more than one character, interval pairs of
  `exclude_intervals` that are not integers with `start < stop`, and step
  parameters in another letter case than the transforms read
  (`denominator = "Mean"`).
- `exclude_intervals` rejects overlapping intervals (they may touch). With
  `splice = true` on a time axis the overlap was subtracted twice, so the
  later times, and the waiting times across the cut, came out too short; a
  collection built that way should be regenerated. A configuration with
  overlapping intervals no longer loads, also where the overlap was harmless
  (`splice = false`, or a series without a time column); merging the
  intervals changes the series identifier, the step being hashed as written.
- Time stamps beyond the `Int64` nanosecond range raise an error naming
  `[input].epoch_unit` (millisecond stamps read under the default `"second"`
  wrapped around silently, as did dates after 2262-04-11).
- `prepare` stores values as `Int32` only when the largest configured
  threshold leaves `q_n + d` within `Int32`; a signed series with a large
  threshold raised `OverflowError` with no configuration key to avoid it.
  `load_series` returns `Int64` values for a collection that holds such a
  threshold.
- `plot_distribution` draws a distribution with a single distinct waiting
  time instead of throwing.
- The host memory estimate checked against `[limits].max_ram_gb` counts the
  workspace of the reference kernel; the run-log stream is closed at the end
  of the session.
- `CITATION.cff` gives the co-authors of the 2026 paper their published
  names (Tudor-Gabriel Dumitru, Florin-Ioan Constantin, Tudor-Andrei Diac,
  Alexandra-Florentina Neagoe).

### Added

- Tests of the kernels against exact first-passage laws: complete ensembles
  of independent values on a finite grid and of simple random walks
  (hitting-time theorem), and the Sparre Andersen survival probability of
  walks with continuous symmetric steps.
- `Format.yml` checks the committed JuliaFormatter style; the test jobs run
  on two threads.

### Changed

- `[input].time_format`, when set, enters the series identity: it decides how
  textual time stamps become the time axis. Collections generated with a
  time format change identifier; those without one keep theirs.
- Documentation: the waiting time with a threshold is traced to the
  investment horizon of Simonsen, Jensen and Johansen (2002); docstrings and
  pages corrected against the code; the cost of the naive scan counts the
  right-censored indices; under a downward drift only a horizon bounds the
  memory of the streaming state, a declared upper bound helping only near the
  range of bounded values; `read_index` and the public submodules are
  documented with the API; the references page is built with DocumenterCitations from a BibTeX file;
  the README follows the file tree with the setup, the entry points and the
  status of the components.

## [0.5.1] - 2026-11-03

### Changed

- The examples environment pins DeepSpaceTelemetry 3.1.2, a documentation
  release of the producer; nothing changes at run time.

## [0.5.0] - 2026-11-02

### Changed

- The examples environment pins DeepSpaceTelemetry 3.1.1. A copy of 2.6.1
  to 3.1.0 installed by Pkg and run with its default data root stamped
  `git_dirty = true` while its directory was pristine; 3.1.1 fixes the
  identity hash. The producers page states that the flag of such descriptors
  is spurious and that their `git_tree_sha1` and `git_commit` are correct.
- Provenance schema 4. `metadata.toml` and the partition metadata carry
  `waitingtimes-provenance/4`; the `[series]` table carries `n_observed`
  only; `catalog.csv` is no longer written (it repeated `index.toml`);
  kernels are recorded as `[algorithm].search` spells them (`segment_tree`,
  not `segmenttreesearch`) in `index.toml`, `summary.csv`, the session
  records and the reference-check records; the collection README names the
  files in one paragraph. The read side reads schemas 2, 3 and 4; a
  schema-3 collection written by 0.4.0 is a test fixture.
- Every series and collection identifier changes: the removed
  `gap_threshold` key leaves the hashed series identity, and tick series
  hash their resolved time column, time unit and epoch unit. Collections of
  0.4.0 load as before; regenerate them to extend them.
- `[gaps].detect = "threshold"` with `[gaps].threshold` is gone: it
  duplicated `detect = "cadence"` with `[gaps].cadence`. `Settings` loses
  `gap_threshold` and `config_path`; `quantized_series` loses `threshold`.
- For `format = "tick"` the parser resolves the defaults (`time_column =
  "time_ns"`, `time_unit = "nanosecond"`, `epoch_unit = "nanosecond"`) and
  rejects any other `epoch_unit`, so `Settings` and the identities record
  what the reader uses; `read_series` rejects a non-nanosecond `epoch_unit`
  for tick files instead of overriding it.
- `centered_moving_average` is `detrend_moving_average` (operation,
  function, slug tag `detrend<window>`): it returns the residual.
- `prepare` returns a `PreparedSeries` (the series with its identifiers,
  slugs, identities, descriptor, source record, the preprocessed raw series
  and the original clock) instead of a tuple; `validate` returns a
  `ValidationReport` (`series`, `reference_kernel`, `all_equal`, `results`
  of `ComparisonResult`, `kernels` of `KernelSummary`) instead of a
  dictionary.
- `Threshold` has no type parameter: `Threshold(d, digits)` with
  `d::Int64`; a kernel converts through `check_threshold`.
- `source_summary` returns a `SourceSummary` named tuple for a descriptor,
  as it did for a collection.
- `Collection.n_observations` is `n_observed`, and so is the column of
  `list_collections`.
- The vector form of `class_counts` is `class_totals`; `class_counts(c, δ)`
  is the collection method.
- `Backends`: the extensions define `probe(::Val{name})` methods, and
  `:auto` tries `GPU_PRIORITY` (`:cuda`, `:amdgpu`, `:oneapi`, `:metal`) in
  that order whatever the load order. `register_backend!`, `BACKEND_PROBES`
  and `to_backend` are gone; uploads use `KernelAbstractions.allocate` and
  `copyto!`.
- `terminal_overview` is provided by the UnicodePlots extension
  (`using UnicodePlots`); UnicodePlots leaves the dependencies, a third of
  the load time. The scripts have their own environment
  (`scripts/Project.toml`, instantiated by `scripts/activate.jl`).
- `Storage` exports the read side only; the writers stay public, qualified.
  `MaxTree`, `FenwickWorkspace` and `first_at_least` leave the public names.
- The file-name grammar `Naming` moves to WaitingTimeFits; nothing in the
  package named a file with it.

### Removed

- `catalog.csv`; `[gaps].threshold`; `Settings.config_path`;
  `Backends.register_backend!`, `Backends.BACKEND_PROBES`,
  `Backends.to_backend`; `WaitingTimes.Naming`.

### Internal

- `load_settings` is nine per-section parsers; `generate` is
  `memory_budget`, `write_partition!` and `finish_session!` around the
  threshold loop; the streaming state converts the threshold to the value
  type once per update and rejects a wider threshold at construction.

## [0.4.0] - 2026-11-02

### Added

- `[run].checkpoint_seconds`: seconds between the resume checkpoints of a
  session (10 by default; 0 checkpoints after every chunk of thresholds).
- `generate(settings; kernel)` runs the pipeline with a given kernel.
- `validate(settings; deltas, kernels)` compares several kernels with the
  reference kernel on given thresholds. The report keeps its keys and gains
  `kernels`, one summary per kernel, and `skipped` per result.
- `workspace_bytes(alg, s)`, part of the kernel interface beside
  `waiting_times!` and `workspace`.
- `Backends.host_backend`, `Backends.load_device_packages` and
  `Backends.GPU_PACKAGES`.
- `GRID_TOLERANCE`, `on_grid` and a scalar `quantize`.
- `Config.PREPROCESSING_OPS`, `Config.step_tag` and
  `Preprocessing.STEP_TRANSFORMS`.
- The session record carries `status` (`"running"` until the record is
  final, then `"completed"`) and marks the early reference check with
  `early = true`. `scripts/launch_run.jl` writes `run_<timestamp>.toml` beside
  its log, with the process identifier, the command, the log, the start time
  and the configuration.
- An Internals page in the documentation; a hand-written schema-2 collection
  among the test fixtures.

### Changed

- KernelAbstractions is a weak dependency. `DeviceSearch` keeps its type,
  workspace and backend selection in the package; the kernel, the CPU backend
  probe and the CPU methods of the backend registry live in the
  KernelAbstractions extension, enabled by `using KernelAbstractions`.
  KernelAbstractions 0.10 brings the pocl CPU backend with its LLVM and SPIR-V
  binaries, about 800 MiB that only the device kernel needs. `DeviceSearch()`
  and `device_search` throw without the extension. `run_pipeline.jl` loads
  KernelAbstractions and the GPU package named by `[algorithm].backend` when
  the configuration uses the device kernel. The CPU backend is named
  `CPU (<model>)` in the session records.
- KernelAbstractions 0.10 and DocStringExtensions 0.10 are admitted beside
  0.9; the device workspace is allocated through `allocate`, as `zeros` is no
  longer public in KernelAbstractions 0.10.
- DrWatson, Adapt and Printf are no longer dependencies; `git_state` runs git
  itself.
- The auxiliary environments state `julia = "1.12"`, so dependency updates no
  longer propose the `<0.0.1` bounds of pre-1.10 standard libraries.
- The examples environment pins MarketTickStreamer.jl 2.0.3 and
  DeepSpaceTelemetry.jl 3.1.0, with `[compat]` bounds `2` and `3`.
  `examples/tick_stream.jl` passes the replay pace as a `Symbol` and compacts
  through the configuration form of `compact_raw`, as MarketTickStreamer 2.0
  asks; the file contract is that of 1.0.0. `examples/telemetry_run.jl`
  places the shipped scenario under the output directory with
  `run_mission(cfg; data_root)` and skips its figure stages
  (`figures = false`). Since DeepSpaceTelemetry 2.8 the producer runs its
  components on one thread, so the `--threads=3` advice is gone from the
  README, the example and CI; since 2.9 the reader (`TelemetryCore`,
  `RunAdapter`) is the subpackage `DeepSpaceTelemetryReader`, reached under
  the same qualified names, which a consumer that only reads run directories
  can add alone; since 3.0 the adapter admits runs of 2.6.0 and later.
- `MINIMUM_PRODUCER_VERSION` admits MarketTickStreamer.jl from 1.0.0, the
  release that fixed the file contract, instead of 0.3.0.
- `generate` is resumable. `index.toml`, `summary.csv` and `catalog.csv` are
  rewritten atomically at every checkpoint and at the end of a session;
  `metadata.toml` is written at the first session; an interrupted run leaves
  a loadable collection whose next session computes only the rest.
- With reference checks enabled, the kernel is compared with the reference
  kernel on the largest pending threshold within
  `[limits].max_reference_work` before any partition is written.
- `estimate_memory_bytes` counts the workspace of the kernel and the
  per-threshold transients (classification, distribution, class columns,
  censoring counts, the dense table when `store_waiting_times` is set). The
  Fenwick batch is sized with them. The device-memory check applies to
  whichever kernel runs on a device, whose memory pools are reclaimed at the
  end of the session.
- The pipeline's reference checks go through
  `Orchestrator.compare_with_reference` and draw their thresholds with
  `reference_thresholds`; `validate` draws its thresholds the same way, runs
  the reference kernel once per threshold and compares every kernel with that
  result, and reports `all_equal` only when at least one threshold was
  compared. The early check finds the largest pending threshold within
  `[limits].max_reference_work` by bisection under the naive reference
  kernel, in logarithmically many runs of the kernel instead of one per
  pending threshold. `scripts/crosscheck.jl` is a front end of `validate`;
  its CSV columns changed, and both scripts end with an error when every
  threshold lies above the work bound.
- `[input].dataset` names a descriptor in `datasets/` beside the
  configuration; the package's own `configs/datasets/` is no longer searched
  as a fallback.
- `update!` is `public` and no longer exported, so that `using WaitingTimes`
  beside DataStructures does not clash on the name.
- `scripts/run_pipeline.jl` loads the device packages from the validated
  settings instead of a second, case-sensitive parse of the configuration.
- The preprocessing operations are described once, in
  `Config.PREPROCESSING_OPS` (keys, defaults, validator, slug tag), consumed
  by the configuration validation, by `Preprocessing.apply_steps` and by
  `Config.step_tag`. Tags and hashed step tables are unchanged, so series
  identities are stable.
- `load_settings` warns about keys the active mode ignores: `chunk_size`
  under the Fenwick, streaming or device kernel, `backend` without a device
  kernel, `cadence` or `threshold` under the other gap detection, and
  `step`, `points_per_decade` or `values` outside their threshold mode.
- `scripts/launch_run.jl` detaches the child and logs both streams through
  one descriptor; `scripts/lineage.jl` reads collections through the read
  side.
- Thresholds are sorted on their grid integer wherever a collection or a
  session orders them.
- The benchmark measures with Chairmarks (minimum over samples within a
  two-second budget, with allocations), times the multi-threshold Fenwick
  sweep and gates the naive kernel by its scan work (`--naive-work-limit`).
  BenchmarkTools leaves the environment.
- The documentation checks every exported and `public` name; the API page
  lists them all, the Base methods on the package's types included, and the
  producers page is listed in the contents.
- At 10⁵ points the kernel-equivalence tests run two series families and omit
  the fully censored threshold; those cases took most of the CI time.
- Documentation corrections: `DeviceSearch` is described as the guarded scan
  it implements, and the 0.04 % pruning share of Rom. J. Phys. 69, 111
  (2024) is called a misprint.

### Removed

- The synthetic gap generators (`duty_cycle_mask`, `bernoulli_mask`,
  `gilbert_elliott_mask`, `stationary_loss_rate`, `Disruption`,
  `disruption_mask`, `apply_mask`, `gap_scenario`) and the references that
  only they cited; nothing but their own tests used them once
  DeepSpaceTelemetry.jl supplied real gapped records. `WaitingTimes.Synthetic`
  keeps `random_walk`, `iid_series`, `insert_missing` and `irregular_times`.
- `[input].quantity_label` and `[input].unit_label`, which nothing read; the
  figure functions take the labels as keywords and the dataset descriptors
  carry `quantity` and `unit`. A configuration that still has them gets the
  unknown-key warning.
- `Storage.schema`, unused.
- `record!`; a preparation record is extended with `with_step`.

### Fixed

- `source_summary` recognises a DeepSpaceTelemetry.jl run descriptor by the
  prefix of its schema, so the `deepspacetelemetry-run/2` descriptors written
  since 3.0 are summarised as the `/1` ones are.
- `validate` reported agreement when every threshold had been skipped above
  the work bound.
- The device kernel copied its result through an extra host array on every
  threshold.
- `CITATION.cff` quotes the article number `035007`, so that YAML keeps the
  leading zero.
- Docstrings: the suffix maximum of `GuardedSearch` runs over `m ≥ n`, not
  `m > n`; `pending` does not list the latest sample when its target exceeds
  `upper_bound`; `narrow_integer` returns a copy when it does not narrow;
  `irregular_times` rounds to the nearest unit; `[run].seed` drives the
  choice of reference-check thresholds.

## [0.3.2] - 2026-10-23

### Changed

- The examples environment pins MarketTickStreamer.jl 1.0.0, whose exported
  API and file contract are fixed from that release; DeepSpaceTelemetry.jl
  stays at 2.6.2, its latest.
- `examples/tick_stream.jl` follows the MarketTickStreamer 1.0.0 interface.
  It reaches the session plumbing qualified (`write_session_meta` is no
  longer exported) and feeds the online estimator under the producer's
  snapshot convention (`snapshots`). The tape goes through the producer's
  raw sink, sidecar and compaction and is read back through `read_processed`
  and `follow_source`; the tick file is written in the processed schema
  (`trades_table`); `--follow RAW_DIR [SESSION]` follows a session's raw
  files as the source.
- `examples/telemetry_run.jl` reads the run through
  `DeepSpaceTelemetry.RunAdapter` (public since 2.6.2) and its tables with
  `TelemetryCore.read_table`.
- The producers page states the three sources of a tick stream, the snapshot
  convention, the corpus read and the adapter.
- The test suite skips the JET package analysis on a pre-release Julia where
  JET loads as empty stubs (1.14.0-alpha1 at the time of writing) and still
  fails on a release with an unsupported JET.

## [0.3.1] - 2026-10-15

### Added

- `log_levels`, the level of every observation in per cent of one fixed
  reference, `100 log(x_k / x_ref)`, with `reference = "first"` (the first
  observed value) or a positive number. Values must be positive, missing
  observations stay missing, and the step records the reference, its value
  and the unit. A threshold on log levels is a move of a given share of the
  level while the path keeps its trends, unlike `trailing_mean_fluctuations`,
  whose reference moves with the series; the configuration page states the
  grid the one-step move needs.

### Changed

- The configuration page and the docstrings of `clip_quantile` and
  `clip_extremes` state one pruning rule: the published tables were computed
  with the 0.4 % rule of the 2024 code, and the 0.04 % stated in Rom. J.
  Phys. 69, 111 (2024), §2.3, is an omission of the paper. The shipped
  configurations are unchanged.

## [0.3.0] - 2026-10-14

### Added

- Gap kinds and sources. Every gap carries a kind (`detected`, `declared`,
  `hole`, `gap`, `session`; overlapping declarations join theirs with `+`)
  and the source it came from; `gaps.csv` has the columns `kind` and
  `source`. A gap found from the spacing of the time stamps that overlaps a
  declared interval is absorbed into it. Declared-gap files take a kind and a
  source per file or per `[[gaps]]` table; `declare_gaps` takes `kind` and
  `source` or named tuples.
- Record structure: `sampling_step`, `record_length` (grid positions in
  sampling steps), `observed_mask`, `segment_lengths` and `segment_table`;
  `segments.csv` in every collection and `record_length`, `n_observed`,
  `n_segments`, `sampling_step` in its metadata, so the erosion weight
  ``w(k) = \sum_s (L_s - k)_+`` needs no series. `record_length(c)` and
  `segment_lengths(c)` read them from a collection.
- `[input].time_axis = "index"`: the series on the row ordinal of the input
  (the payload row of a telemetry run, the trade count of a tick stream),
  rows with missing values kept as gaps, closures closed. `series.<ext>`
  keeps the row ordinal and the original clock of every observation, and
  `gaps_original.csv` the gaps of the original clock; `[series]` records the
  time axis and the time unit and epoch of the input's clock.
- Per-class counts in every partition, `count_exact` and
  `count_gap_crossing`, and the histogram of the lower bounds of the
  right-censored indices under `censoring/`; `class_counts(c, δ)` and
  `censoring_histogram(c, δ)` read them (`nothing` on schema-2 collections).
- Code identity of every session: `Provenance.source_identity` and
  `package_identity` (`git_tree_sha1`, `git_commit`, `git_dirty`,
  `repo_url`, `repo_rev`, `identity_source`) for a git checkout, a copy
  installed by Pkg and a bare directory, with `tree_hash`,
  `active_manifest` and `manifest_entry`. `metadata.toml` gains
  `[producer]` and `[environment]`, and every session a copy of the resolved
  manifest (`manifest_snapshot.toml`, `sessions/<id>.manifest.toml`).
- Normalised identity of a source descriptor, `source_summary` (in
  `[source]` of `metadata.toml` and as `source_summary(c)`): producer,
  version, `git_tree_sha1`, `git_dirty`, `git_commit`, whether an identity
  is present, and the version check against `MINIMUM_PRODUCER_VERSION`
  (DeepSpaceTelemetry.jl 2.5.0, MarketTickStreamer.jl 0.3.0).
- `describe(s)`, a summary of a series, and `plot_values(s)`, its value
  histogram, in the CairoMakie extension.
- `push!(est, missing)` advances a sample-indexed online estimator over a
  missing sample.
- `load_collection` validates the provenance schema and the time axis.
- The producer examples run in CI against the pinned producer versions and
  assert the collection contract; `tick_stream.jl` writes a MarketTickStreamer
  session sidecar and declares the exchange closures as session gaps.
- Public declarations of the read side, the series tools and the figure
  functions; the documentation states the public contract, including the
  field layout and constructors of `WaitingTimeDistribution`. A page on the
  producers.

### Changed

- Provenance schema `waitingtimes-provenance/3`. Collections of schema 2 are
  still read (time axis `elapsed`, gap kinds `unknown`).
- `QuantizedSeries` has the fields `gap_kinds` and `gap_sources`; its
  keyword constructor takes them (default kind `declared`), the positional
  inner constructor takes them after `gaps`. `gap_table` rows carry `kind` and
  `source`; `read_gap_intervals` returns named tuples with them.
- `Collection` has the field `time_axis`; `Settings` has `time_axis`.
- Preparation transforms return a new record instead of appending to their
  argument's (`with_step`); `record!` remains for explicit in-place use.
- Session identifiers carry the commit or tree hash of the code instead of
  the `git describe` string, which an installed copy did not have.
- With the Fenwick sweep the pipeline serves the thresholds of a session in
  one pass per batch, the batch bounded by `[limits].max_ram_gb`.
- The configurations `trieste_sea_level.toml` and `trustee_fuel.toml` carry a
  one-line description; the configuration page notes the pruned share stated
  in Rom. J. Phys. 69, 111 (2024), §2.3, against the rule of the code.

### Fixed

- `load_series` returned the series without its epoch, preparation record
  and value type; it now reproduces the stored series.
- The `offset = :auto` docstring of `trailing_mean_fluctuations` stated that
  the minimum is shifted to 1 in every case; the shift applies when the
  minimum is below 1.

## [0.2.1] - 2026-10-14

### Added

- `[input].source_descriptor` names a TOML file that identifies where the
  input came from (a producer's run, version, code and configuration). The
  collection keeps it byte for byte as `source.toml`, records its table and
  SHA-256 in the `[source]` section of `metadata.toml`, and includes the
  SHA-256 in the dataset identity; `source_descriptor(c)` returns the table
  of a loaded collection. Collections generated without one keep their
  identifiers.

### Changed

- `Settings` has a field `source_descriptor`, the absolute path of the
  configured descriptor or `""`; code that constructs `Settings` directly
  instead of through `load_settings` passes it.
- `examples/telemetry_run.jl` follows DeepSpaceTelemetry.jl 2.6: the
  scenario runs on the tick clock, the series is placed on the payload grid,
  the holes of `masks/gaps.csv` are its declared gaps (counted by cause and
  checked against the gaps found from the sample spacing, and against the
  settled `holes.csv` feed), and the collection carries the run's
  `descriptor.toml` as its source, whose producer identity (source tree hash,
  commit, dirty flag) it reports. The examples environment pins
  DeepSpaceTelemetry.jl 2.6.2 and MarketTickStreamer.jl 0.3.0, both on
  CSV.jl 1.1, and reads JSON with JSON.jl.

### Fixed

- A relative `--out` of `examples/telemetry_run.jl` was resolved against the
  temporary configuration directory instead of the working directory.
- The Distributions extension defined its `DiscreteNonParametric` method
  through an unqualified name, which Julia 1.12 and later deprecate.

## [0.2.0] - 2026-10-01

### Added

- Bounded memory for online evaluation. `StreamingState` and
  `OnlineWaitingTimes` accept `upper_bound`, the largest attainable value:
  indices whose target lies above it are counted as censored on arrival
  instead of being stored, with unchanged results; `bound_policy` (`:error`
  or `:skip`) governs a value above the bound. `horizon` evicts indices
  pending longer than it as censored, bounding the heap by twice the samples
  within one horizon; `status` reports evicted and unreachable indices.
- `WaitingTimeDistribution` carries the `horizon` at which it is censored;
  `empirical_distribution(τ, δ, s; horizon)` gives the batch counterpart of
  an online snapshot under a horizon.
- `digits = "auto"` in `[quantization]`, with `auto_max_digits`,
  `auto_tolerance` and `auto_step_ratio`: values on a decimal grid take their
  recorded resolution, other values the smallest grid that places the
  thresholds, keeps the step below a fraction of the increment scale, and
  leaves the δ = 0 distribution unchanged to within a Kolmogorov–Smirnov
  tolerance when one more decimal is kept. The choice is recorded in the
  preparation record. `suggest_digits`, `digits_sensitivity` and
  `increment_scale` expose the rule; `scripts/prepare.jl --digits-scan`
  prints the sensitivity table.
- `WaitingTimes.ks_distance`, the exact two-sample Kolmogorov–Smirnov
  distance between two waiting-time distributions.

### Changed

- `WaitingTimeDistribution` has a twelfth field, `horizon` (`nothing`
  without one), included in equality and hashing; the eleven-argument
  constructor remains.
- `Settings.digits` is `nothing` under `digits = "auto"`; the resolved value
  is the `digits` of the prepared series.
- The test matrix includes the minimum supported Julia version (1.12).

### Fixed

- The documentation described `FenwickSweep` as parallel over thresholds;
  the sweep is sequential.

## [0.1.1] - 2026-09-30

### Changed

- CSV.jl 1.1 is supported alongside 0.10. Time columns are read as text and
  converted by the package, so time stamps do not depend on the date-time
  inference of the installed CSV version; the six dataset configurations
  prepare identical series under both versions.
- Tables read from a collection (`summary_table`, partitions, series files)
  hold plain `String` text columns without pooling under both CSV versions.

### Fixed

- A `time_format` made only of digits (`yyyymmdd`) is honoured; such stamps
  were previously read as integers in `epoch_unit`.
- ISO 8601 time stamps keep fractions finer than a millisecond (up to
  nanoseconds) instead of failing to parse; integral numbers written with a
  decimal point are accepted as epoch stamps.

## [0.1.0] - 2026-09-26

First release.

### Added

- Decimal integer grid (`quantize`, `Threshold`, `format_threshold`,
  `parse_threshold`): values and thresholds handled as integers with exactly
  `digits` decimals.
- `QuantizedSeries` with explicit time axis, recorded gaps and a
  `PreparationRecord`; construction from raw values with `missing` keeps time
  positions.
- Gap detection by cadence, declaration of external gap intervals,
  classification of waiting times (exact, gap-crossing, right-censored) with
  bounds.
- `NaiveSearch`, the reference kernel, and `GuardedSearch` (suffix-maximum
  censoring proof), multithreaded with chunked dynamic scheduling;
  `scan_work`, the cost model of a reference check in element comparisons.
- `WaitingTimeDistribution` and `empirical_distribution` with class accounting
  and elapsed or exact mode.
- `SegmentTreeSearch` (production kernel, `O(log N)` per index, parallel),
  `FenwickSweep` (one sweep for many thresholds) and `StreamingSearch` with
  `StreamingState`, `update!` and `DistributionAccumulator` for online
  evaluation; all bit-identical to the reference kernel.
- `Synthetic` module: random walks with drift, trend, cycles, noise, jumps
  and heavy tails, independent samples, missing runs, irregular time stamps,
  and gap generators modelled on a duty-cycled telemetry link (contact-window
  duty cycle, Bernoulli and Gilbert-Elliott packet loss with the analytic
  stationary loss rate, scheduled disruptions with blackout and linear
  recovery, `gap_scenario` composing them).
- `bench/` environment with kernel benchmarks and exact cross-checks.
- Preprocessing after the published treatment, configurable: a `round` step;
  `trailing_mean_fluctuations` with `denominator` (`"mean"`, the percentage
  fluctuation of the papers; `"scale"`; `"none"`), `offset` (`"auto"`, the
  papers' shift to a minimum of 1, or a number) and `on_nonpositive`
  (`"error"` or `"missing"`); pruning by `clip_quantile`, the new `clip_sigma`
  (`k`, `center`, `scale`) and `clip_extremes` (the pruning loop of the 2024
  code), which discard the value and keep its slot as a recorded gap
  (`splice = false`, the published semantics) or delete the slot
  (`splice = true`); a finite-value check after every step; step parameters
  validated when the configuration loads. The Trieste and fuel-consumption
  configurations state the published treatment.
- `OnlineWaitingTimes`: online estimation at several thresholds from raw
  `(time, value)` samples, with `snapshot`, `status`, `pending`, a late-sample
  policy and bounded memory, for live pipelines.
- Collection read side: `Collection`, `load_collection`, `list_collections`,
  `distribution`, `thresholds`, `summary_table`, `load_series`, and
  `export_legacy`, which writes the `WTS_<slug>_deltais<δ>.dat` tables of the
  2024 analysis bit for bit; every collection directory carries a generated
  `README.md`. The cumulative distribution is computed from the integer
  counts, so it is exact.
- Pipeline: validated TOML configuration with overlays (`Config`), identity
  hashing, git and hardware fingerprints and metadata files (`Provenance`),
  self-describing file names (`Naming`), ingestion of CSV, DAT, Arrow and
  tick files with recorded transformations and diagnostics (`Preprocessing`),
  per-threshold partitions with index, summary and catalogue (`Storage`),
  and generation with resume, session records with per-session configuration
  snapshots, and reference checks bounded by `scan_work` (`Orchestrator`);
  scripts for running, launching, preparing, validating, cross-checking and
  tracing lineage; example configurations and dataset descriptors.
- Extensions: `discrete_distribution` (Distributions.jl); `figure_theme`,
  `decade_ticks`, `plot_series`, `plot_distribution` and `save_figure`
  (CairoMakie) following one publication theme.
- `DeviceSearch`: the naive scan as a KernelAbstractions kernel with a backend
  registry (`Backends`) filled by the CUDA, oneAPI, AMDGPU and Metal
  extensions; a named backend that is unavailable is an error, `:auto` falls
  back to the CPU; CPU backend in the default tests, opt-in device tests
  under `test/device/`.
- Precompile workload (PrecompileTools) over the kernels, the distribution,
  the online estimator and a small pipeline run: the first waiting-time call
  after loading drops from 0.7 s to below 0.1 s and the first configuration
  load with preparation from 7 s to below 1 s.
- Documentation site (formulation, kernels, pipeline, configuration,
  provenance, validation, interfacing, an executable downstream example,
  API, references).
- Test suite: static QA (Aqua, JET, ExplicitImports), unit and invariant
  tests, kernel equivalence on synthetic series, exact regression against
  legacy EUR-USD outputs; every kernel verified against the reference kernel
  on every threshold of every dataset configuration.
