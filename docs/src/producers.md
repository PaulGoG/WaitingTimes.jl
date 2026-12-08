# Producers

Series reach WaitingTimes through files, sampled or event-driven, and
through two producers whose output the package reads directly:
DeepSpaceTelemetry.jl, which simulates the telemetry chain of a deep-space
mission and writes run directories, and MarketTickStreamer.jl, which
captures, replays and compacts trade ticks. A consumer sees only the
collection, whose fields do not depend on the input. The
two worked examples, `examples/telemetry_run.jl` and `examples/tick_stream.jl`,
run in continuous integration against the producer versions pinned in
`examples/Project.toml` and assert the contract below; a producer change that
breaks it fails there.

## The collection contract

Whatever the input, a collection of provenance schema
`waitingtimes-provenance/7` holds

- the source descriptor of the input verbatim (`source.toml`) and its
  normalised summary (`[source]` of `metadata.toml`: producer, version, code
  identity, version check), when the input names one;
- the code identity of WaitingTimes and the resolved manifest of every
  session (`[producer]`, `[environment]`, `manifest_snapshot.toml`);
- the gaps with their kinds and sources (`gaps.csv`), the segments between
  them (`segments.csv`) and the record structure in `[series]`, with the
  sampling step and the observation span and whether each is declared;
- the time axis and the clock of the input (`[series]`, `series.<ext>`, and
  `gaps_original.csv` on the index axis);
- per threshold the distribution with its counts split by class and the
  histogram of the censoring bounds.

From a producer it needs the samples with their times, the sampling step when
the samples lie on one, the observation span (the start and end of the
observation), and the losses by their exact extent, those before the first
and after the last delivered sample included.

## DeepSpaceTelemetry.jl

A finished run directory (`RUN_COMPLETE`) of DeepSpaceTelemetry 2.6 or later
provides everything a collection needs. The delivered batches under
`ground/<BATCH>/` hold `metadata.json` (`content_epoch`, `payload_row`) and
`seg_<id>.csv` (one column per payload column); sample `k` of a batch lies
at `content_epoch + (k - 1) / sample_rate`, with the sample rate and the
payload origin from `config_snapshot.toml`. `masks/gaps.csv` declares every
hole of the delivered record with its cause, in payload rows (`RowFirst`,
`RowLast`, inclusive) and in mission time (`ContentStart`, `ContentEnd`,
half-open); `holes.csv` is the same table as a feed, each hole with the
instant it was declared. `descriptor.toml` is the run's identity (schema
`deepspacetelemetry-run/1`; `/2` since 3.0, when the point-wise masks left
the run directory).

| Collection | From the run |
|---|---|
| series | the delivered samples, time in milliseconds from the payload origin; the rows of the holes as missing values |
| sampling step | the sample period in milliseconds |
| observation span | from the payload origin (row 1, time zero) to the last generated row: the last row a delivered batch or a hole of the record covers |
| gaps | every hole of `masks/gaps.csv`, kind `gap` (or of `holes.csv`, kind `hole`), source the file, those before the first and after the last delivered sample included; within the span the spacing of the samples finds the same holes, adjacent ones merged. The rows of an external payload that the mission never generated (cause `not_generated`) lie after the span and are no gap of it |
| `time_axis = "elapsed"` | mission time on the payload grid |
| `time_axis = "index"` | the payload row, counted from the first delivered row |
| source | `descriptor.toml`; the producer's code is `git_tree_sha1` with `git_dirty`, and `git_commit` when the run was made from a copy pinned by a full commit hash (2.6.1 and later) |

A copy of 2.6.1 to 3.1.0 installed by Pkg and run with its default data root
stamped `git_dirty = true` while its directory was pristine, because the
identity hash left out a tracked placeholder under that root; 3.1.1 fixes
the hash. The flag of such descriptors is spurious; their `git_tree_sha1` and
`git_commit` are correct and remain the keys of the producer's code. The fix
is in the reader subpackage, which the producer bounds by `3.1`: an
environment that keeps the 3.1.0 reader beside 3.1.1 stamps the flag until
the reader is resolved again.

`examples/telemetry_run.jl` declares `sampling_step` as the sample period in
milliseconds, the span from the payload origin to the last generated row, and
every hole of the record in `masks/gaps.csv` as a gap of kind `gap`. In the
shipped scenario these are 167 holes, 85 of them before the
first or after the last delivered sample, and 74 gaps once adjacent holes
merge; the gaps found by the spacing within that span are the same holes. The
contract asserts that none is left to detection, that `positions == length`
in every segment, and that the admissible starts of the `:exact` convention
follow from the segments. The tick clock of the
producer (`simulation.mode = "tick"`) runs a scenario deterministically: two
runs of one configuration agree on every product but the wall-clock column of
`mission_profile.csv`.

A Julia consumer reads the run through the producer's adapter,
`DeepSpaceTelemetry.RunAdapter` (public since 2.6.2), as
`examples/telemetry_run.jl` does. `open_run` checks the producer's version
(2.6.0 or later by default since 3.0) and the lifecycle sentinel.
`run_geometry` returns the sample rate, the payload origin and the clock
mode, `list_batches` and `read_batch` the delivered payload with its payload
rows (`row_time` the instant of a row), `declared_holes` the feed, and
`delivered_rows` the payload rows on the ground at a mission instant.
`TelemetryCore.read_table` reads the tables of the run and states their
column types. Since 3.0 the producer is in maintenance, and
the file contract and the adapter are stable within 3.x. Since
DeepSpaceTelemetry 2.9 the adapter and `TelemetryCore` form the subpackage
`DeepSpaceTelemetryReader` (`reader/` of the repository), re-exported under
the same qualified names; a consumer that only reads run directories adds it
alone,
`Pkg.add(url = ..., subdir = "reader")`, without the simulator's figure and
HDF5 dependencies. A consumer in any other language works from the file
contract.

## MarketTickStreamer.jl

A consumer meets a capture in three ways, all through one `Channel{Trade}`:
the wire (`live_source`), a recording (`replay_source`: a session from its
raw files, or a corpus from the processed tree one trading day at a time),
and the raw files of a session another process is writing
(`follow_source`). A followed source ends when the session's sidecar leaves
`running`; a finished session is read whole. Since MarketTickStreamer 2.0 the
mode keywords are `Symbol`s (`replay_source(files; pace = :max)`,
`compact_raw(cfg, files)` with the format from the configuration) and an
operational refusal throws a subtype of `MarketTickStreamerError`; the file
contract and the configuration are those of 1.x, and the package is in
maintenance. `OnlineWaitingTimes` consumes
the channel under the producer's snapshot convention (`snapshots`): the state
at every multiple of a period on the exchange clock and once at close. The
snapshots are a function of the sequence alone, so a replay reproduces those
of the live session.

The batch pipeline uses the file contract, fixed by MarketTickStreamer 1.0.0
and kept by 2.0. The processed day files
`processed/<SYMBOL>/<YYYY-MM-DD>.csv|.arrow`
hold `time_ns`, `price` and the other trade columns, rows sorted by
`time_ns` and exact duplicates removed. They are read with `format = "tick"`,
every print a row, equal time stamps resolved by `tie_policy`. A series over
several days is the corpus read (`read_processed(cfg, symbol; from, to)`)
written as one file in the same schema (`trades_table`). A capture, backfill
or import session writes its sidecar `<session>.meta.toml` with the session,
the producer's version, commit and dirty flag, the venue's timestamp unit,
the hardware and the configuration snapshot, the seed of the backoff jitter
included. It records no tree hash, so a collection from it has no code
identity of the producer beside the version.

| Collection | From the session |
|---|---|
| series | the price-forming prints, time in nanoseconds since the UNIX epoch, at the venue's resolution (`timestamp_unit` of the sidecar: nanoseconds on the SIP, microseconds on Binance) |
| observation span | from the open of the first session to the end of the capture: the close of the last session or the end of the last requested date of a backfill, both fixed by the calendar. A tape that stops before either ends at its last print, and its censoring then depends on the arrivals ([Pipeline](pipeline.md)). The producer writes no end of the record on the exchange clock; it follows from the venue's calendar or from the requested dates |
| gaps | the exchange closures between sessions, kind `session`, from the venue's calendar (`provider_spec`: time zone, regular session; `session_days`). A declared closure keeps the extent of the calendar, and the cadence measures the silence of the open market alone. Set `detect = "none"`, or a cadence at or above the largest spacing, within the open sessions, between consecutive prints and between a print and the nearest instant of the adjacent closure: nothing is then detected inside or beside a session with prints, and the `:exact` censored sample is that of `detect = "none"`. A session without a print is one silence, detected when the spacing of its two ends exceeds the cadence; this leaves the `:exact` sample unchanged and removes the session from the observable set of the `:elapsed` mode. A gap detected inside or beside a session starts after the last print, and its censoring depends on the waits ([Pipeline](pipeline.md)). The producer writes no loss intervals. What it states of completeness is the status of the session in the sidecar (`completed`), the marker `<day>.incomplete.toml` beside a day file that is not whole, and the count of trade-identifier breaks of a bulk backfill; `detect = "none"` is justified for a completed session without markers, and an outage of the feed within it is otherwise known only by its silence |
| `time_axis = "elapsed"` | exchange time at the stream's resolution |
| `time_axis = "index"` | the trade count; closures close |
| source | the session sidecar |

`examples/tick_stream.jl` resolves equal time stamps by the first print
(`tie_policy = "first"`), as its stream does (`late_policy = :skip` keeps the
first print of a tie), and declares the closures of the calendar and the span
from the open of the first session to the last print of its tape, which stops
inside a session. Under `detect = "cadence"` with a cadence of one minute the
closures keep the extent of the calendar. The contract asserts schema 7, every
segment of the elapsed axis but the last from open to close, and the last from
its open to the end of the span.

The prints of one matching event share the exchange timestamp (on a liquid
crypto pair most consecutive prints), so on the elapsed axis `tie_policy`
decides which print of an instant the series keeps; the producer's
`event_bars` collapses them into one bar per instant upstream.

## Sampled files

A CSV, DAT or Arrow file with a value column and an optional time column is
read as it is: the time axis is the time column (or the row), missing values
keep their row, and gaps are detected from the cadence or declared in a
gap file with their kinds ([Gap kinds](@ref)). A file sampled on a regular
grid declares its step ([Sampling step](@ref)). On the index axis the row of
the file is the time.
