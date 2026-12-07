# Checks the pipeline makes on what it reads back and on what it is given: a
# collection whose stored series differs from the prepared one, `[series]` keys
# of a collection, gap files, and the declarations against the input.

using WaitingTimes.Preprocessing: index_series, read_gap_intervals
using WaitingTimes.Storage: load_series, read_series_files, write_series_files

@testset "Record checks" begin
    function inputs(dir)
        write(joinpath(dir, "x.csv"), "t,value\n0,0\n5,1\n10,0\n")
        write(joinpath(dir, "span20.toml"), "span = [0, 20]\n")
        write(joinpath(dir, "hole.toml"),
            "span = [0, 20]\nkind = \"hole\"\nsource = \"loss table\"\nintervals = [[15, 20]]\n")
    end
    function config(dir, name; values = [1.0], declared = "span20.toml", detect = "none",
            step = 5, root = "c", cadence = nothing)
        path = joinpath(dir, name * ".toml")
        input = Dict{String, Any}("path" => "x.csv", "format" => "csv",
            "value_column" => "value", "time_column" => "t", "time_unit" => "second",
            "epoch_unit" => "second", "time_axis" => "elapsed")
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

    @testset "A session compares the series as stored" begin
        mktempdir() do dir
            inputs(dir)
            made = generate(load_settings(config(dir, "a"; declared = "hole.toml"))).dir
            meta = joinpath(made, "metadata.toml")
            original = read(meta, String)
            wider() = generate(load_settings(config(dir, "b"; declared = "hole.toml",
                values = [1.0, 2.0])))
            # another stored span, another stored step declaration
            rewrite(t -> t["series"]["span"] = [0, 25], meta)
            @test occursin("span", message(wider))
            write(meta, original)
            rewrite(t -> t["series"]["sampling_step_declared"] = false, meta)
            @test occursin("step", message(wider))
            write(meta, original)
            # another kind, another source of a stored gap
            gaps = joinpath(made, "gaps.csv")
            table = CSV.read(gaps, DataFrame)
            @test table.kind == ["hole"] && table.source == ["loss table"]
            kept = read(gaps, String)
            table.kind .= "gap"
            CSV.write(gaps, table)
            @test occursin("kind", message(wider))
            write(gaps, kept)
            table = CSV.read(gaps, DataFrame)
            table.source .= "another table"
            CSV.write(gaps, table)
            @test occursin("source", message(wider))
            write(gaps, kept)
            # nothing was computed by the refused sessions, and the collection as
            # written is extended
            @test load_collection(made).metadata["series"]["span"] == [0, 20]
            @test wider().computed == ["2"]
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
            for (key, f) in (
                "span" => t -> delete!(t["series"], "span"),
                "span" => t -> t["series"]["span"] = [0, 35, 99],
                "span" => t -> t["series"]["span"] = [false, true],
                "span" => t -> t["series"]["span"] = [20, 0],
                "span_declared" => t -> t["series"]["span_declared"] = "true",
                "span_declared" => t -> delete!(t["series"], "span_declared"),
                "sampling_step_declared" =>
                t -> t["series"]["sampling_step_declared"] = "true",
                "sampling_step" => t -> t["series"]["sampling_step"] = "5",
                "sampling_step" => t -> t["series"]["sampling_step"] = 0)
                copy = variant(f)
                @test occursin(key, message(() -> load_collection(copy)))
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
            for text in ("intervals = [\"ab\"]\n", "intervals = [[false, true]]\n",
                "intervals = \"\"\n", "intervals = [[1.0, 2.0]]\n",
                "intervals = [[1.5, 2.5]]\n", "intervals = [[1, 2, 3]]\n",
                "intervals = [1, 2]\n", "kind = 1\nintervals = [[1, 2]]\n",
                "source = 1\nintervals = [[1, 2]]\n",
                "[[gaps]]\nstart = false\nstop = true\n", "[[gaps]]\nstart = 1.5\nstop = 3\n",
                "[[gaps]]\nstart = 1\nstop = 3\nkind = 2\n",
                "[[gaps]]\nstart = 1\nstop = 3\nsource = 2\n")
                write(path, text)
                @test occursin("g.toml", message(() -> read_gap_intervals(path)))
            end
            write(path,
                "kind = \"hole\"\nintervals = [[1, 2]]\n[[gaps]]\nstart = 4\nstop = 6\n" *
                "kind = \"session\"\nsource = \"calendar\"\n")
            @test [(e.start, e.stop, e.kind, e.source) for e in read_gap_intervals(path)] ==
                  [(1, 2, "hole", "g.toml"), (4, 6, "session", "calendar")]
            write(path, "span = [0, 9]\n")
            @test isempty(read_gap_intervals(path))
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
        # a row without a value off the declared lattice is no missing sample of it
        @test_logs min_level = Base.CoreLogging.Info quantized_series(
            raw([1.0, missing, 2.0], [0, 2, 5]), 0; detect = :none, step = 5)
        # on the lattice it is one, and the instant has a row: the warning alone
        @test_logs (:warn, r"rows without a value") min_level = Base.CoreLogging.Info quantized_series(
            raw([1.0, missing, 2.0], [0, 5, 10]), 0; detect = :none, step = 5)
        # an instant of the lattice without a row: the info message alone
        @test_logs (:info, r"without a row") min_level = Base.CoreLogging.Info quantized_series(
            raw([1.0, 2.0], [0, 10]), 0; detect = :none, step = 5)
    end

    @testset "Declarations against the input" begin
        mktempdir() do dir
            inputs(dir)
            write(joinpath(dir, "outside.toml"), "span = [0, 20]\nintervals = [[18, 24]]\n")
            write(joinpath(dir, "covering.toml"), "span = [0, 20]\nintervals = [[4, 6]]\n")
            for name in ("outside.toml", "covering.toml")
                @test occursin(name,
                    message(() -> prepare(load_settings(config(dir, name; declared = name)))))
            end
            # a spacing beyond typemax(Int64) that is a multiple of the step is refused
            # for the extent of the record, not as a violation of the step
            write(joinpath(dir, "x.csv"),
                "t,value\n-5000000000000000000,0\n5000000000000000000,1\n")
            msg = message(() -> prepare(load_settings(config(dir, "far"; declared = "",
                step = 10))))
            @test !isempty(msg) && !occursin("multiple", msg)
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
            narrow = QuantizedSeries(UInt8[1, 2], UInt8[0, 10], 0)
            write_series_files(dir, narrow, :csv)
            back = read_series_files(dir, 0, :sample)
            @test back.times == [0, 10] && eltype(back.times) == Int64
            far = QuantizedSeries([1, 2], UInt64[0, UInt64(typemax(Int64)) + 1], 0)
            @test_throws ArgumentError write_series_files(mktempdir(), far, :csv)
        end
    end
end
