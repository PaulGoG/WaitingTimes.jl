# Checks the pipeline makes on what it reads back and on what it is given: a
# collection whose stored series differs from the prepared one, `[series]` keys
# of a collection, gap files, and the declarations against the input.

using WaitingTimes.Preprocessing: index_series, read_gap_intervals, read_gap_span
using WaitingTimes.Storage: load_series, read_series_files, write_series_files

@testset "Record checks" begin
    function inputs(dir)
        write(joinpath(dir, "x.csv"), "t,value\n0,0\n5,1\n10,0\n")
        write(joinpath(dir, "span20.toml"), "span = [0, 20]\n")
        write(joinpath(dir, "hole.toml"),
            "span = [0, 20]\nkind = \"hole\"\nsource = \"loss table\"\nintervals = [[15, 20]]\n")
    end
    function config(dir, name; values = [1.0], declared = "span20.toml", detect = "none",
            step = 5, root = "c", cadence = nothing, unit = "second", axis = "elapsed")
        path = joinpath(dir, name * ".toml")
        input = Dict{String, Any}("path" => "x.csv", "format" => "csv",
            "value_column" => "value", "time_column" => "t", "time_unit" => unit,
            "epoch_unit" => unit, "time_axis" => axis)
        step === nothing || (input["sampling_step"] = step)
        gaps = Dict{String, Any}("declared" => declared, "detect" => detect)
        cadence === nothing || (gaps["cadence"] = cadence)
        open(path, "w") do io
            TOML.print(io,
                Dict{String, Any}("input" => input, "gaps" => gaps,
                    "quantization" => Dict{String, Any}("digits" => 0),
                    "thresholds" => Dict{String, Any}("mode" => "explicit",
                        "values" => values),
                    "algorithm" => Dict{String, Any}("reference_checks" => 0),
                    "output" => Dict{String, Any}("root" => "collections_" * root,
                        "format" => "csv")))
        end
        return path
    end
    function rewrite(f, path)
        table = TOML.parsefile(path)
        f(table)
        open(io -> TOML.print(io, table), path, "w")
    end
    message(f) =
        try
            f()
            ""
        catch err
            err isa ArgumentError ? err.msg : rethrow()
        end
    "log records of `f` at info level and above, as (level, message, keywords)"
    function logged(f)
        records, _ = Test.collect_test_logs(f; min_level = Base.CoreLogging.Info)
        return [(r.level, r.message, Dict(r.kwargs)) for r in records]
    end

    @testset "A session compares the series as stored" begin
        mktempdir() do dir
            inputs(dir)
            made = generate(load_settings(config(dir, "a"; declared = "hole.toml"))).dir
            wider() = generate(load_settings(config(dir, "b"; declared = "hole.toml",
                values = [1.0, 2.0])))
            # each difference stops the session, whose message names it
            function refused(file, change, named)
                path = joinpath(made, file)
                kept = read(path, String)
                change(path)
                msg = message(wider)
                write(path, kept)
                return occursin("differs from the one stored", msg) && occursin(named, msg)
            end
            meta(f) = path -> rewrite(f, path)
            table(f) = path -> (t = CSV.read(path, DataFrame); f(t); CSV.write(path, t))
            @test refused("metadata.toml", meta(t -> t["series"]["span"] = [0, 25]), "span")
            @test refused("metadata.toml",
                meta(t -> t["series"]["sampling_step_declared"] = false), "step")
            @test refused("series.csv", table(t -> t.values[end] += 1), "values")
            @test refused("gaps.csv", table(t -> t.start .= 16), "gap intervals")
            @test refused("gaps.csv", table(t -> t.kind .= "gap"), "gap kinds")
            # the stored times off the declared step: the series cannot be read back
            @test !isempty(message(() -> begin
                path = joinpath(made, "series.csv")
                kept = read(path, String)
                t = CSV.read(path, DataFrame)
                t.times[end] += 1
                CSV.write(path, t)
                try
                    wider()
                finally
                    write(path, kept)
                end
            end))
            # the refused sessions left the collection as it was, and it is extended
            @test load_collection(made).metadata["series"]["span"] == [0, 20]
            @test wider().computed == ["2"]
        end
        # the source of a gap is a label outside the identity: a copy of the gap file
        # under another name, hence with another source, extends the collection
        mktempdir() do dir
            inputs(dir)
            text = "span = [0, 20]\nkind = \"hole\"\nintervals = [[15, 20]]\n"
            write(joinpath(dir, "first.toml"), text)
            write(joinpath(dir, "copy.toml"), text)
            one = generate(load_settings(config(dir, "a"; declared = "first.toml")))
            @test load_series(load_collection(one.dir)).gap_sources == ["first.toml"]
            two = generate(load_settings(config(dir, "b"; declared = "copy.toml",
                values = [1.0, 2.0])))
            @test two.id == one.id && two.computed == ["2"]
            # the stored gap table is that of the first session
            @test load_series(load_collection(one.dir)).gap_sources == ["first.toml"]
            # the restored series equals that of the first session; that of the second
            # differs from it in the gap source alone
            restored = load_series(load_collection(one.dir))
            first_series = prepare(load_settings(config(dir, "a"; declared = "first.toml"))).series
            copy_series = prepare(load_settings(config(dir, "b"; declared = "copy.toml",
                values = [1.0, 2.0]))).series
            @test restored == first_series && restored.record == first_series.record
            @test restored != copy_series && copy_series.gap_sources == ["copy.toml"]
            @test all(getfield(restored, f) == getfield(copy_series, f)
            for f in (:values, :times, :gaps, :gap_kinds, :digits, :time_unit, :epoch,
                :step, :span))
            # the index axis: a second session reads back what the first stored
            first_index = generate(load_settings(config(dir, "i"; declared = "first.toml",
                axis = "index", root = "index")))
            second_index = generate(load_settings(config(dir, "j"; declared = "first.toml",
                axis = "index", root = "index", values = [1.0, 2.0])))
            @test second_index.id == first_index.id && second_index.computed == ["2"]
            on_index = prepare(load_settings(config(dir, "i"; declared = "first.toml",
                axis = "index", root = "index"))).series
            restored_index = load_series(load_collection(first_index.dir))
            @test on_index.time_unit === :sample && restored_index == on_index &&
                  restored_index.record == on_index.record
        end
        # a first session that stopped before its series files were complete: the
        # session that stores the series writes the [series] table as well
        mktempdir() do dir
            inputs(dir)
            text = "span = [0, 20]\nkind = \"hole\"\nintervals = [[15, 20]]\n"
            write(joinpath(dir, "first.toml"), text)
            write(joinpath(dir, "copy.toml"), text)
            one = generate(load_settings(config(dir, "a"; declared = "first.toml")))
            for file in ("series.toml", "series.csv", "gaps.csv", "segments.csv",
                "index.toml", "summary.csv")
                rm(joinpath(one.dir, file); force = true)
            end
            foreach(f -> rm(joinpath(one.dir, "distributions", f)),
                readdir(joinpath(one.dir, "distributions")))
            # the table the interrupted session left describes its own series
            rewrite(joinpath(one.dir, "metadata.toml")) do t
                t["series"]["record"]["source"] = "elsewhere.csv"
            end
            second = prepare(load_settings(config(dir, "b"; declared = "copy.toml"))).series
            two = generate(load_settings(config(dir, "b"; declared = "copy.toml")))
            @test two.id == one.id && two.computed == ["1"]
            c = load_collection(two.dir)
            restored = load_series(c)
            @test restored == second && restored.gap_sources == ["copy.toml"]
            @test restored.record == second.record &&
                  c.metadata["series"]["record"]["source"] == second.record.source
            # a later session leaves the table of the stored series as it is
            rewrite(joinpath(one.dir, "metadata.toml")) do t
                t["series"]["record"]["source"] = "kept.csv"
            end
            three = generate(load_settings(config(dir, "c"; declared = "first.toml",
                values = [1.0, 2.0])))
            @test three.id == one.id && three.computed == ["2"]
            @test load_collection(three.dir).metadata["series"]["record"]["source"] ==
                  "kept.csv"
        end
    end

    @testset "A stored series without its metadata is refused" begin
        mktempdir() do dir
            inputs(dir)
            made = generate(load_settings(config(dir, "a"; declared = "hole.toml"))).dir
            wider() = generate(load_settings(config(dir, "b"; declared = "hole.toml",
                values = [1.0, 2.0])))
            listing() = sort!([relpath(joinpath(root, file), made)
                               for (root, _, files) in walkdir(made) for file in files])
            aside = joinpath(dir, "metadata.toml")
            mv(joinpath(made, "metadata.toml"), aside)
            before = listing()
            log = read(joinpath(made, "run.log"), String)
            @test occursin("no metadata.toml", message(wider)) &&
                  !occursin("metadata.toml.tmp", message(wider))
            # refused before anything in the directory changes, its log included
            @test listing() == before && read(joinpath(made, "run.log"), String) == log
            # distributions alone make a stored series
            rm(joinpath(made, "series.toml"))
            @test occursin("no metadata.toml", message(wider))
            @test listing() == filter(!=("series.toml"), before)
            # with the file back the collection is extended
            mv(aside, joinpath(made, "metadata.toml"))
            @test wider().computed == ["2"]
            # the copy a session was moving into place when it stopped is named
            mv(joinpath(made, "metadata.toml"), joinpath(made, "metadata.toml.tmp"))
            @test occursin("metadata.toml.tmp is there", message(wider))
            mv(joinpath(made, "metadata.toml.tmp"), joinpath(made, "metadata.toml"))
            @test isempty(wider().computed)
        end
        # the files of a session that stored nothing are no collection yet
        mktempdir() do dir
            inputs(dir)
            made = generate(load_settings(config(dir, "a"))).dir
            for file in ("metadata.toml", "series.toml", "index.toml", "summary.csv")
                rm(joinpath(made, file))
            end
            foreach(f -> rm(joinpath(made, "distributions", f)),
                readdir(joinpath(made, "distributions")))
            again = generate(load_settings(config(dir, "a")))
            @test again.dir == made && again.computed == ["1"]
            @test load_series(load_collection(made)) ==
                  prepare(load_settings(config(dir, "a"))).series
        end
    end

    @testset "One series file per collection" begin
        series_files(dir) = filter(startswith("series"), readdir(dir))
        # a session that stopped after its series file and before series.toml, then a
        # session with the other format: the file of the first is set aside
        mktempdir() do dir
            inputs(dir)
            arrow = config(dir, "a"; declared = "hole.toml")
            rewrite(t -> t["output"]["format"] = "arrow", arrow)
            one = generate(load_settings(arrow))
            @test series_files(one.dir) == ["series.arrow", "series.toml"]
            for file in ("series.toml", "index.toml", "summary.csv")
                rm(joinpath(one.dir, file))
            end
            foreach(f -> rm(joinpath(one.dir, "distributions", f)),
                readdir(joinpath(one.dir, "distributions")))
            csv = config(dir, "b"; declared = "hole.toml")
            two = generate(load_settings(csv))
            @test two.id == one.id && two.computed == ["1"]
            @test series_files(two.dir) == ["series#1.arrow", "series.csv", "series.toml"]
            stored = load_series(load_collection(two.dir))
            @test stored == prepare(load_settings(csv)).series
            # the state a version before 0.10.3 left, both files in place: the file of the
            # first session holds the table of the second, and a session extends the
            # collection
            twin = joinpath(two.dir, "series.arrow")
            cp(joinpath(two.dir, "series#1.arrow"), twin)
            @test load_series(load_collection(two.dir)) == stored
            wider(values) = generate(load_settings(config(dir, "c"; declared = "hole.toml",
                values = values)))
            @test wider([1.0, 2.0]).computed == ["2"]
            # with another series in the file of the first, the reader and a session
            # refuse the collection and name both files
            other = QuantizedSeries(reverse(stored.values), stored.times, stored.digits;
                time_unit = stored.time_unit)
            cp(write_series_files(mktempdir(), other, :arrow), twin; force = true)
            named(text) = occursin("series.arrow and series.csv", text)
            @test named(message(() -> load_series(load_collection(two.dir))))
            @test named(message(() -> wider([1.0, 2.0, 3.0])))
        end
        mktempdir() do dir
            s = QuantizedSeries([1, 2, 3], [0, 5, 10], 0)
            write_series_files(dir, s, :arrow)
            write_series_files(dir, s, :csv)
            @test series_files(dir) == ["series#1.arrow", "series.csv"]
            # the smallest free number, as for a partition
            write_series_files(dir, s, :arrow)
            write_series_files(dir, s, :csv)
            @test series_files(dir) ==
                  ["series#1.arrow", "series#1.csv", "series#2.arrow", "series.csv"]
            # two series files, as a version before 0.10.3 could leave them: read when
            # they agree, refused when they differ in values or in times
            elsewhere = mktempdir()
            twin(other) = cp(write_series_files(elsewhere, other, :arrow),
                joinpath(dir, "series.arrow"); force = true)
            twin(s)
            @test read_series_files(dir, 0, :sample) == s
            # values stored in a narrower type are the same table
            twin(QuantizedSeries(Int8[1, 2, 3], [0, 5, 10], 0))
            @test read_series_files(dir, 0, :sample) == s
            for other in (QuantizedSeries([1, 2, 4], [0, 5, 10], 0),
                QuantizedSeries([1, 2, 3], [0, 5, 15], 0))
                twin(other)
                refusal = message(() -> read_series_files(dir, 0, :sample))
                @test occursin("series.arrow and series.csv", refusal) &&
                      occursin("differ", refusal)
            end
        end
        # the whole table is compared, the original clock included, and a file cut short
        # is refused by name like one that differs
        mktempdir() do dir
            s = QuantizedSeries([1, 2, 3], [0, 5, 10], 0)
            elsewhere = mktempdir()
            write_series_files(
                dir, s, :csv; rows = [1, 2, 3], time_original = [100, 105, 110])
            twin(clock) = cp(
                write_series_files(elsewhere, s, :arrow; rows = [1, 2, 3],
                    time_original = clock),
                joinpath(dir, "series.arrow"); force = true)
            refusal() = message(() -> read_series_files(dir, 0, :sample))
            named(text) = occursin("series.arrow and series.csv", text)
            twin([100, 105, 110])
            @test read_series_files(dir, 0, :sample) == s
            twin([101, 106, 111])
            @test named(refusal()) && occursin("differ", refusal())
            twin([100, 105, 110])
            csv = joinpath(dir, "series.csv")
            whole = read(csv, String)
            @test whole ==
                  "values,times,row,time_original\n1,0,1,100\n2,5,2,105\n3,10,3,110\n"
            # the last field lost: the tables differ
            write(csv, chopsuffix(whole, "110\n"))
            @test named(refusal()) && occursin("which differ", refusal())
            # the header cut, nothing written: the file holds no series
            for cut in ("val", "")
                write(csv, cut)
                @test named(refusal()) &&
                      occursin("series.csv holds no values and times", refusal())
            end
            # neither file holds one
            arrow = joinpath(dir, "series.arrow")
            saved = read(arrow)
            write(arrow, "")
            @test named(refusal()) && occursin("holds no values and times", refusal())
            # an Arrow file cut short reads as a table without rows or without columns,
            # by where the cut falls
            write(csv, whole)
            for part in (2, 4)
                write(arrow, saved[1:(end ÷ part)])
                @test named(refusal()) &&
                      occursin(r"which differ|series.arrow holds no values and times",
                    refusal())
            end
            # a file that cannot be read at all: the message carries the cause, and says
            # which session record identifies the stored file
            rm(arrow)
            mkdir(arrow)
            @test named(refusal()) &&
                  occursin("series.arrow cannot be read (", refusal()) &&
                  occursin("lists the timing \"series files\"", refusal())
        end
    end

    @testset "An interrupt is not taken for an unreadable file" begin
        interrupted = WaitingTimes.Storage.interrupted
        @test interrupted(InterruptException()) && !interrupted(ErrorException("other"))
        @test interrupted(CompositeException([
            ErrorException("other"), InterruptException()]))
        @test !interrupted(CompositeException([ErrorException("other")]))
        failed(f) =
            try
                wait(Threads.@spawn f())
            catch err
                err
            end
        stopped = failed(() -> throw(InterruptException()))
        @test stopped isa TaskFailedException && interrupted(stopped)
        @test !interrupted(failed(() -> error("other")))
    end

    @testset "Gap sources and kinds are read back as text" begin
        for source in ("2024", "2026-12-05", "true", "1e5")
            mktempdir() do dir
                inputs(dir)
                write(joinpath(dir, "hole.toml"),
                    "span = [0, 20]\nkind = \"hole\"\nsource = \"$source\"\n" *
                    "intervals = [[15, 20]]\n")
                made = generate(load_settings(config(dir, "a"; declared = "hole.toml"))).dir
                stored = load_series(load_collection(made))
                @test stored.gap_sources == [source] && stored.gap_kinds == ["hole"]
                @test generate(load_settings(config(dir, "b"; declared = "hole.toml",
                    values = [1.0, 2.0]))).computed == ["2"]
            end
        end
    end

    @testset "A joined kind stored out of order is read in canonical form" begin
        # versions before 0.10 stored a joined kind as it was declared
        for (stored, canonical) in ("hole+session" => "session+hole", "hole+hole" => "hole",
            "detected+hole" => "hole", "session+hole" => "session+hole",
            "detected+detected" => "declared")
            mktempdir() do dir
                inputs(dir)
                made = generate(load_settings(config(dir, "a"; declared = "hole.toml"))).dir
                gaps = joinpath(made, "gaps.csv")
                write(gaps, replace(read(gaps, String), ",hole," => "," * stored * ","))
                @test occursin(stored, read(gaps, String))
                @test load_series(load_collection(made)).gap_kinds == [canonical]
            end
        end
    end

    @testset "[series] keys are validated on load" begin
        mktempdir() do dir
            inputs(dir)
            made = generate(load_settings(config(dir, "a"))).dir
            function variant(f)
                copy = joinpath(dir, "copy")
                rm(copy; force = true, recursive = true)
                cp(made, copy)
                rewrite(f, joinpath(copy, "metadata.toml"))
                return copy
            end
            s = load_series(load_collection(variant(identity)))
            @test s.step == 5 && s.span == (0, 20)
            for (key,
                f) in (
                "span" => t -> delete!(t["series"], "span"),
                "span" => t -> t["series"]["span"] = [0, 35, 99],
                "span" => t -> t["series"]["span"] = [false, true],
                "span" => t -> t["series"]["span"] = [20, 0],
                "span" => t -> t["series"]["span"] = [0, big(2)^63],
                "span_declared" => t -> t["series"]["span_declared"] = "true",
                "span_declared" => t -> delete!(t["series"], "span_declared"),
                "sampling_step_declared" =>
                t -> t["series"]["sampling_step_declared"] = "true",
                "sampling_step" => t -> t["series"]["sampling_step"] = "5",
                "sampling_step" => t -> t["series"]["sampling_step"] = 0,
                "sampling_step" => t -> t["series"]["sampling_step"] = big(2)^63,
                "series" => t -> delete!(t, "series"))
                copy = variant(f)
                msg = message(() -> load_collection(copy))
                @test occursin(key, msg) && occursin("metadata.toml", msg)
            end
            # a collection of schema 6 is read with its declarations, an earlier one
            # declares neither whatever its [series] table carries
            six = load_series(load_collection(variant(t -> t["schema"] = "waitingtimes-provenance/6")))
            @test six.step == 5 && six.span == (0, 20)
            five = load_series(load_collection(variant(t -> t["schema"] = "waitingtimes-provenance/5")))
            @test five.step === nothing && five.span === nothing
        end
    end

    @testset "Types of a gap file" begin
        mktempdir() do dir
            path = joinpath(dir, "g.toml")
            for (key,
                text) in ("intervals" => "intervals = [\"ab\"]\n",
                "intervals" => "intervals = [[false, true]]\n",
                "intervals" => "intervals = \"\"\n",
                "interval" => "intervals = [[1.0, 2.0]]\n",
                "interval" => "intervals = [[1.5, 2.5]]\n",
                "interval" => "intervals = [[1, 2, 3]]\n",
                "interval" => "intervals = [1, 2]\n",
                "interval" => "intervals = [[0, 9223372036854775808]]\n",
                "kind" => "kind = 1\nintervals = [[1, 2]]\n",
                "source" => "source = 1\nintervals = [[1, 2]]\n",
                "start" => "[[gaps]]\nstart = false\nstop = true\n",
                "start" => "[[gaps]]\nstart = 1.5\nstop = 3\n",
                "stop" => "[[gaps]]\nstart = 1\nstop = 9223372036854775808\n",
                "kind" => "[[gaps]]\nstart = 1\nstop = 3\nkind = 2\n",
                "source" => "[[gaps]]\nstart = 1\nstop = 3\nsource = 2\n")
                write(path, text)
                msg = message(() -> read_gap_intervals(path))
                @test occursin("g.toml", msg) && occursin(key, msg)
            end
            for text in ("span = [0, 9223372036854775808]\n", "span = [0.0, 5.0]\n",
                "span = [5, 0]\n", "span = [0, 5, 9]\n")
                write(path, text)
                msg = message(() -> read_gap_span(path))
                @test occursin("g.toml", msg) && occursin("span", msg)
            end
            write(path,
                "kind = \"hole\"\nintervals = [[1, 2]]\n[[gaps]]\nstart = 4\nstop = 6\n" *
                "kind = \"session\"\nsource = \"calendar\"\n")
            @test [(e.start, e.stop, e.kind, e.source) for e in read_gap_intervals(path)] ==
                  [(1, 2, "hole", "g.toml"), (4, 6, "session", "calendar")]
            write(path, "span = [0, 9]\n")
            @test isempty(read_gap_intervals(path)) && read_gap_span(path) == (0, 9)
        end
    end

    @testset "Cadence is checked where it is used" begin
        mktempdir() do dir
            write(joinpath(dir, "x.csv"), "t,value\n0,0\n60,1\n120,0\n")
            loaded = load_settings(config(
                dir, "none"; declared = "", step = 60, cadence = 1))
            @test loaded.sampling_step == 60
            @test occursin("cadence",
                message(() -> load_settings(config(dir, "cadence";
                    declared = "", step = 60, cadence = 1, detect = "cadence"))))
        end
    end

    @testset "Rows without a value under detect = :none" begin
        raw(values, times) = raw_from(values; times = Vector{Int64}(times), unit = :second)
        warned(logs, pattern) = [k[:rows]
                                 for (l, m, k) in logs
                                 if l == Base.CoreLogging.Warn && occursin(pattern, m)]
        informed(logs) = [k[:instants] for (l, m, k) in logs if l == Base.CoreLogging.Info]
        missing_sample, off_lattice = r"rows without a value lie outside",
        r"off the declared"
        # a row without a value off the declared lattice is no missing sample of it,
        # and is reported as such: on the index axis it keeps a row slot
        logs = logged(() -> quantized_series(raw([1.0, missing, 2.0], [0, 2, 5]), 0;
            detect = :none, step = 5))
        @test isempty(warned(logs, missing_sample)) && warned(logs, off_lattice) == [1]
        @test isempty(informed(logs))
        # on the lattice it is a missing sample, and the instant has a row
        logs = logged(() -> quantized_series(raw([1.0, missing, 2.0], [0, 5, 10]), 0;
            detect = :none, step = 5))
        @test warned(logs, missing_sample) == [1] && isempty(warned(logs, off_lattice))
        @test isempty(informed(logs))
        # an instant of the lattice without a row
        logs = logged(() -> quantized_series(raw([1.0, 2.0], [0, 10]), 0; detect = :none,
            step = 5))
        @test isempty(warned(logs, missing_sample)) && informed(logs) == [1]
        # the sample index: rows 0 … 5 with observations at 1, 3, 4. Without a span the
        # row at 2 alone lies between the observations; the span [0, 6) holds the three
        # rows without a value and nothing else; the span [-2, 8) four instants more
        sampled = raw_from([missing, 1.0, missing, 2.0, 3.0, missing])
        logs = logged(() -> quantized_series(sampled, 0; detect = :none, step = 1))
        @test warned(logs, missing_sample) == [1] && isempty(informed(logs))
        logs = logged(() -> quantized_series(sampled, 0; detect = :none, step = 1,
            span = (0, 6)))
        @test warned(logs, missing_sample) == [3] && isempty(informed(logs))
        logs = logged(() -> quantized_series(sampled, 0; detect = :none, step = 1,
            span = (-2, 8)))
        @test warned(logs, missing_sample) == [3] && informed(logs) == [4]
        # arguments beyond Int64 are refused by name
        for kwargs in ((; step = big(2)^70), (; span = (0, big(2)^70)),
            (; declared = [(big(2)^70, big(2)^70 + 1)]))
            @test_throws ArgumentError quantized_series(raw([1.0, 2.0], [0, 10]), 0;
                detect = :none, kwargs...)
        end
    end

    @testset "Declarations against the input" begin
        mktempdir() do dir
            inputs(dir)
            write(joinpath(dir, "outside.toml"), "span = [0, 20]\nintervals = [[18, 24]]\n")
            write(joinpath(dir, "covering.toml"), "span = [0, 20]\nintervals = [[4, 6]]\n")
            # without a declared span the record ends at its last observation
            write(joinpath(dir, "beyond.toml"), "intervals = [[11, 14]]\n")
            for name in ("outside.toml", "covering.toml", "beyond.toml")
                @test occursin(name,
                    message(() -> prepare(load_settings(config(dir, name; declared = name)))))
            end
            # a spacing beyond typemax(Int64) that is a multiple of the step is refused
            # for the extent of the record, not as a violation of the step
            write(joinpath(dir, "x.csv"),
                "t,value\n-5000000000000000000,0\n5000000000000000000,1\n")
            msg = message(() -> prepare(load_settings(config(dir, "far"; declared = "",
                step = 10, unit = "nanosecond"))))
            @test occursin("record spans", msg) && !occursin("multiple", msg)
        end
    end

    @testset "Gaps that close on the index axis" begin
        rs = raw_from([1.0, 2.0, 3.0, 4.0]; times = Int64[0, 5, 15, 20], unit = :second)
        s = quantized_series(rs, 0; step = 5, span = (-5, 30),
            declared = [(start = 10, stop = 15, kind = "hole", source = "loss")])
        index = @test_logs (:info, r"close") match_mode = :any index_series(rs, s)
        @test isempty(index.gaps) && index.times == [1, 2, 3, 4]
        @test index.record.steps[end].summary["n_closed"] == 1
    end

    @testset "Stored integer types" begin
        mktempdir() do dir
            narrow = QuantizedSeries(UInt8[1, 2], UInt8[0, 10], 0; gaps = [(0x03, 0x05)])
            write_series_files(dir, narrow, :csv)
            back = read_series_files(dir, 0, :sample)
            @test back.times == [0, 10] && eltype(back.times) == Int64
            @test back.values == [1, 2] && back.gaps == [(3, 5)]
            far = QuantizedSeries([1, 2], UInt64[0, UInt64(typemax(Int64)) + 1], 0)
            @test_throws ArgumentError write_series_files(mktempdir(), far, :csv)
            wide = QuantizedSeries(Int128[1, Int128(2) ^ 70], [0, 10], 0)
            @test_throws ArgumentError write_series_files(mktempdir(), wide, :csv)
        end
    end
end
