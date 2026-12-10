# Provenance

## Identifiers

Every artefact carries an identifier `<kind>-<slug>-<hash8>` where `hash8`
is the first eight hexadecimal digits of the SHA-256 of the canonical TOML
serialisation of its identity fields (keys sorted, values only).

| Kind | Identity |
|---|---|
| `dataset` | SHA-256 of the raw file, value column, time column, the reader options `format`, `delimiter` and `header`, and the SHA-256 of the source descriptor when one is configured |
| `series` | dataset identifier, time unit and epoch unit, time format, time axis, missing and tie policies, preprocessing steps with the default of every key they omit ([`resolved_step`](@ref WaitingTimes.Config.resolved_step)), digits, the sampling step when one is declared, gap declaration and detection settings |
| `collection` | series identifier, distribution mode |

The identity covers what determines the series, as the configuration states
it, with the defaults of the preprocessing steps written out and the keys a
step's operation ignores left out: a step given with or without its defaults
names the same series, and a later change of a default names another. Values
are hashed as written, so `k = 3` and `k = 3.0`, or a reader option that a
format does not use (`header` of an Arrow file), give one series two
identifiers. The converse holds within one version of the preprocessing code,
up to the eight hexadecimal digits of the hash: configurations that give
different series do not share an identifier. A declared-gap file enters by
its SHA-256, not its name; the source label of the gaps it declares defaults
to that name, so a renamed copy gives the same identifier, and `gaps.csv`
keeps the labels of the session that created the collection (set `source` in
the file to make the label part of the identity). A declared sampling step
enters the series identity; a configuration without one keeps its
identifier, and the schema tells the content apart. Kernel, backend, machine and commit are recorded in the session
and not hashed, since every kernel must give the same result; the thresholds
are left out too, so that a collection can be extended later. The version of
the preprocessing code is not hashed: a session that extends a collection
therefore compares the series it prepared with the stored one and stops when
they differ ([Pipeline](pipeline.md)).

## Files

`metadata.toml` (schema `waitingtimes-provenance/7`) holds the schema
version, the `[artefact]` section (identifier, kind, creation time, parents),
the `[identity]`, the `[series]` section, the `[dataset]` section with the
descriptor, the `[source]` section when `[input].source_descriptor` is set,
`[producer]`, `[environment]` and the `[[sessions]]` list of the sessions
that completed.

- `[series]`, written by the session that stores the series: the full
  preparation record (the input file, with its size and
  SHA-256, and every step), digits
  and value type, the time
  axis (`elapsed` or `index`) with the time unit of the series and the time
  unit and epoch of the input's clock (`time_unit_original`,
  `epoch_original`), the number of observations and gaps, the gaps by kind,
  and the record structure: sampling step and whether it is declared
  (`sampling_step`, `sampling_step_declared`), record length in sampling
  steps, number of segments, the stretches of observed time (`n_segments`),
  and the observation span `[start, stop)` and whether it is declared
  (`span`, `span_declared`); [`load_collection`](@ref) refuses a collection of
  schema 6 or later whose `sampling_step_declared`, `span_declared` or `span`
  is missing or malformed. The input file is named by its path relative to
  `[output].root`, the directory that holds the collection, with `/`
  separators: `normpath(joinpath(dirname(collection), source))` names the
  input as long as the two keep their places (the path is resolved lexically,
  so a symbolic link on the way is not followed). When the input and the
  output root share no directory below the filesystem root, or lie on
  different drives, the record names the file alone, and its size and SHA-256
  identify it. Collections of 0.6.2 record the path as the configuration
  wrote it, earlier ones the absolute path.
- `[source]`: the descriptor's table, its file `source.toml` and its
  SHA-256, and the normalised summary of the producer's identity
  ([Source descriptors](@ref)).
- `[producer]`: the code identity of WaitingTimes in the latest session:
  `name`, `version`, `git_tree_sha1`, `git_dirty`, `git_commit`, `repo_url`,
  `repo_rev` and `identity_source` ([Code identity](@ref)).
- `[environment]`: the SHA-256 of the resolved manifest of the latest
  session, the file it is copied to (`manifest_snapshot.toml`) and the Julia
  version.

`segments.csv` holds one row per stretch of observed time, with its numbers
of observations (`length`) and of lattice instants (`positions`: those of the
declared step, else time units).
`index.toml` lists every partition with its file, checksum, session and
per-threshold statistics; `summary.csv` is regenerated from it after every
checkpoint of a session and at its end.

Each session also has its own file under `sessions/`. It records the kernel
and backend, thread count, package version, code identity, git state, Julia
version and configuration hash, the thresholds computed and skipped, the
reference checks and stage timings. It holds the SHA-256 of the session's
manifest, copied to `sessions/<id>.manifest.toml`, and the hardware
fingerprint: host, CPU, cores, memory, BLAS threads and a GPU backend's
device report. Its `status` is `"running"` while the session
computes and `"completed"` once the record is final; a session file still at
`"running"` belongs to an interrupted run, whose partitions `index.toml`
lists up to its last rewrite; `run.log` ends with the error that stopped it,
unless the process was killed. `sessions/<id>.hardware.txt`, and `hardware.txt`
for the latest session, carry `versioninfo` and the device report. Arrow partitions also carry the
collection identifier, threshold and session in their schema metadata; CSV
partitions carry none. A collection of schema 2 (WaitingTimes 0.2) is read
with time axis `elapsed`, gaps of kind `unknown`, and without class counts
or censoring histograms. A collection of schema 3 (0.3 and 0.4) reads as
written; schema 4 drops the catalogue and the duplicate observation count
and records kernels as the configuration spells them. A collection of schema 3
or 4 (0.3 to 0.7) reads as written; its censoring histograms hold the
right-censored indices alone, at the lower bound of [`classify`](@ref), in both
modes. A collection of schema 5 (0.8) reads as written; its histogram holds
every index the distribution leaves out, at its censoring time in the
convention of the mode, but the histograms and the bounds of its dense files
follow the rule of that version: a declared gap overlapped by a detected one
was merged into it, and the bounds of [`classify`](@ref) ran to the last
observation before the first gap. It declares neither sampling step nor
observation span. From schema 6 the histograms and the bounds follow the
stretches of observed time on the declared step and within the declared span
([Observation record](@ref), [Pipeline](pipeline.md)). A collection of schema
6 (0.9) reads as written. From schema 7 the last observation is a candidate
when an observable instant follows it, detection judges each side of a
declared interval apart, and touching declared gaps merge when their kinds
share a part ([Gap kinds](@ref)). "Read as written" concerns the files of a
collection: functions evaluated on its loaded series ([`classify`](@ref),
[`admissible_starts`](@ref), `censoring_counts`) follow the rules of the
installed version.
The identifier names the series and the mode, not the code, so collections of
two schemas can share an identifier and differ in their content: a consumer
keys stored results on the identifier and the schema. Between schemas 6 and 7
one configuration gives different files in three cases. On a record with
observable time after its last observation, index ``N`` is a candidate:
`n_candidates`, `n_right_censored`, both censoring histograms and the
admissible starts count it, and the dense files give it `lower` ``= C_N`` and
the sentinel `upper`. With declared gaps and a cadence of at least twice the
step of the lattice, detection judges the two sides of a declared interval
apart, between two observations or beside an end of the span, and the detected
gaps, with the segments, classes, bounds
and histograms that follow from them, can differ; the detected gaps of schema 7
are a subset of those of schema 6. Declared gaps that touch and share a kind
only through a joined kind (`session+hole` beside `hole`) now merge, and the
source of a merged gap is the sorted list of the distinct sources of its parts,
where schema 6 listed them in the order of the merge.
Between schemas 5 and 6 the waiting times, the classes, the distributions with
their class columns and, without a `span` key, the `:elapsed` censoring
histograms of one configuration are the same. With detected gaps alone
everything else is the same as well, except the `positions` column of
`segments.csv` and the `[series]` keys `sampling_step_declared`, `span` and
`span_declared`, which schema 5 lacks. With declared gaps the rows of
`segments.csv` and `n_segments` differ, a segment being a stretch of observed
time where 0.8 took it from its first to its last observation, and where
declared gaps overlap detected ones so does the gap table (the declared gaps
keep their extent). Where a declared gap starts later than one time unit after
an observation the `lower` bounds of the dense files and the `:exact` totals
under a horizon differ as well; the `:exact` censoring histograms differ only
where 0.8 merged a detected gap into a declared one and 0.9 detects nothing
before it, or through a `span` key. A `span` key in a gap file written for
0.8, ignored by that version, is honoured under the same identifier: it moves
the `:elapsed` censoring times and, with them, the last stretch (the `:exact`
censoring times, the `lower` bounds, `segments.csv` and `n_segments`), adds
detected gaps before the first and after the last observation under
`detect = "cadence"`, and is refused when it does not hold the observations.
A session of
this version does not extend a collection of another schema: the session
stops before anything in its directory changes, and the collection is generated
again under another `[output].root` or after its directory is moved away.

## Code identity

The code that computed a collection is identified by the same fields however
the package was obtained
([`source_identity`](@ref WaitingTimes.Provenance.source_identity)); they are
read:

- from git when the package directory is the top level of a work tree
  (`identity_source = "work_tree"`): `git_commit` is the `HEAD`,
  `git_tree_sha1` its tree, `git_dirty` flags uncommitted changes to tracked
  files;
- from the active manifest's entry for a copy installed by Pkg
  (`"manifest"`): `git_tree_sha1` is the entry's `git-tree-sha1`,
  `git_commit` its `repo-rev` when that is a full commit hash, `git_dirty`
  flags an installed tree that differs from the entry;
- otherwise from the content of the directory (`"directory"`), the tree hash
  computed as git computes it.

`git_tree_sha1` is never empty and, with `git_dirty = false`, fixes the code
exactly; together with the manifest snapshot it makes a collection
attributable to code and environment. Producers of source descriptors are
keyed the same way; DeepSpaceTelemetry.jl records these fields since 2.6.1.

## Lineage

`scripts/lineage.jl <path>` prints the collection, its series with every
preparation step, the dataset with its descriptor, the source descriptor,
the code identity and environment of WaitingTimes in the latest session, the
partitions, and the sessions.
