# Provenance, configuration, preprocessing, storage, orchestration and the
# package extensions.

using WaitingTimes.Provenance: artefact_id, backup_existing!, canonical_toml, content_hash,
                               dict_to_record, effective_config, record_to_dict, slugify,
                               toml_ready, write_toml
using WaitingTimes.Preprocessing: RawSeries, apply_steps, detrend_moving_average,
                                  clip_extremes, clip_quantile, clip_sigma, collapse_ties,
                                  differences,
                                  exclude_intervals, log_levels, log_returns,
                                  quantized_series,
                                  read_series, resolution_digits, round_values,
                                  digits_sensitivity, increment_scale, suggest_digits,
                                  sampling_summary, select_range, terminal_overview,
                                  trailing_mean_fluctuations, value_summary
using WaitingTimes.Storage: load_distributions, partition_path, read_distribution,
                            read_index, read_series_files, write_distribution,
                            write_series_files
using WaitingTimes.Orchestrator: estimate_memory_bytes, make_kernel
using WaitingTimes.Config: KNOWN_KEYS
using CSV: CSV
using DataFrames: DataFrame, nrow
using Dates: DateTime
using TOML: TOML
using Logging: NullLogger, Warn, with_logger
using Statistics: std
import Distributions
using CairoMakie: CairoMakie
using UnicodePlots: UnicodePlots

const CONFIGS = joinpath(dirname(@__DIR__), "configs")

function raw_from(values; times = nothing, unit = :sample)
    RawSeries(Vector{Union{Missing, Float64}}(values), times,
        unit, nothing, PreparationRecord("test"))
end

@testset "Provenance" begin
    a = Dict("b" => 1, "a" => [1, 2], "c" => Dict("z" => :sym, "y" => nothing))
    b = Dict("c" => Dict("y" => nothing, "z" => :sym), "a" => [1, 2], "b" => 1)
    @test canonical_toml(a) == canonical_toml(b)
    @test content_hash(a) == content_hash(b)
    @test content_hash(Dict("b" => 2)) != content_hash(Dict("b" => 1))
    # forty keys do not iterate in sorted order; the serialisation lists them sorted
    wide = Dict(string("key", k) => k for k in 40:-1:1)
    @test collect(keys(wide)) != sort!(collect(keys(wide)))
    @test [first(split(line, " = ")) for line in split(chomp(canonical_toml(wide)), '\n')] ==
          sort!(collect(keys(wide)))
    # an identity with a float and a step table, serialised by hand: the identifier is
    # the first eight digits of `printf '<text>' | sha256sum`
    steps = Dict{String, Any}("digits" => 1,
        "steps" => [Dict{String, Any}("op" => "clip_extremes", "fraction" => 0.004,
            "digits" => 1)])
    @test canonical_toml(steps) ==
          "digits = 1\n\n[[steps]]\ndigits = 1\nfraction = 0.004\nop = \"clip_extremes\"\n"
    @test artefact_id("series", "x", steps) == "series-x-641e418e"
    @test toml_ready((x = 1, y = :z)) == Dict("x" => 1, "y" => "z")
    @test toml_ready((1, 2)) == [1, 2]
    @test slugify("geisenheim wind speed (km/h)") == "geisenheim_wind_speed_km_h"
    @test_throws ArgumentError slugify("   ")
    id = artefact_id("collection", "geisenheim wind", Dict("k" => 1))
    @test startswith(id, "collection-geisenheim_wind-") &&
          length(id) == length("collection-geisenheim_wind-") + 8
    mktempdir() do dir
        path = joinpath(dir, "f.txt")
        write(path, "one")
        backup_existing!(path)
        write(path, "two")
        backup_existing!(path)
        @test isfile(joinpath(dir, "f#1.txt")) && isfile(joinpath(dir, "f#2.txt"))
        base = joinpath(dir, "base.toml")
        overlay = joinpath(dir, "overlay.toml")
        write(base, "[input]\npath = \"a\"\nformat = \"csv\"\n[gaps]\ncadence = 1\n")
        write(overlay, "base_config = \"base.toml\"\n[input]\nformat = \"dat\"\n")
        cfg = effective_config(overlay)
        @test cfg["input"]["path"] == "a" && cfg["input"]["format"] == "dat"
        @test cfg["gaps"]["cadence"] == 1 && !haskey(cfg, "base_config")
        write(joinpath(dir, "bad.toml"), "base_config = \"missing.toml\"\n")
        @test_throws ArgumentError effective_config(joinpath(dir, "bad.toml"))
        write(joinpath(dir, "chain.toml"), "base_config = \"overlay.toml\"\n")
        @test_throws ArgumentError effective_config(joinpath(dir, "chain.toml"))
    end
    record = WaitingTimes.with_step(PreparationRecord("source"; sha256 = "abc"), :op,
        Dict{String, Any}("w" => 3), Dict{String, Any}("n" => 4))
    back = dict_to_record(record_to_dict(record))
    @test back.source == "source" && back.source_sha256 == "abc"
    @test back.steps[1].op === :op && back.steps[1].parameters["w"] == 3
end

@testset "Configuration" begin
    settings = load_settings(joinpath(CONFIGS, "quickstart.toml"))
    @test settings.input_format === :dat && settings.digits == 4
    @test settings.value_column == "Data" && settings.time_column === nothing
    @test settings.threshold_mode === :linear && settings.search === :segment_tree
    @test isfile(settings.input_path)
    @test endswith(settings.output_root, "data")
    s = QuantizedSeries([1.0, 2.0], 4)
    ts = threshold_list(settings, s)
    @test length(ts) == 10 && format_threshold(first(ts)) == "0.0005" &&
          format_threshold(last(ts)) == "0.0050"
    mktempdir() do dir
        base_dict = Dict{String, Any}(
            "input" => Dict{String, Any}("path" => settings.input_path, "format" => "dat",
                "value_column" => "Data"),
            "quantization" => Dict{String, Any}("digits" => 4),
            "thresholds" => Dict{String, Any}("mode" => "linear", "min" => 0.0005,
                "max" => 0.005, "step" => 0.0005))
        write_config(extra) = begin
            path = joinpath(dir, "c.toml")
            merged = WaitingTimes.Provenance.merge_config(base_dict, extra)
            open(path, "w") do io
                TOML.print(io, merged)
            end
            path
        end
        D(pairs...) = Dict{String, Any}(pairs...)
        @test_logs (:warn, r"unknown configuration key") match_mode = :any load_settings(write_config(D("input" =>
            D("unknown" => 1))))
        @test_throws ArgumentError load_settings(write_config(D("thresholds" =>
            D("mode" => "linear", "min" => 1.0, "max" => 0.5, "step" => 0.1))))
        @test_throws ArgumentError load_settings(write_config(D("thresholds" =>
            D("mode" => "explicit"))))
        @test_throws ArgumentError load_settings(write_config(D("thresholds" =>
            D("min" => 0.00001, "max" => 1.0, "step" => 0.1))))
        @test_throws ArgumentError load_settings(write_config(D("algorithm" =>
            D("search" => "quantum"))))
        @test load_settings(write_config(D("algorithm" => D("search" => "device")))).search ===
              :device
        # detect accepts "none" and "cadence" only
        @test_throws ArgumentError load_settings(write_config(D("gaps" =>
            D("detect" => "threshold"))))
        @test_throws ArgumentError load_settings(write_config(D("input" =>
            D("time_column" => "Time"))))
        ticks = joinpath(dir, "ticks.csv")
        write(ticks,
            "symbol,time_ns,price,size\nX,1000000000,10.0,1\nX,1000000000,10.5,2\nX,2500000000,11.0,1\n")
        tick = load_settings(write_config(D("input" =>
            D("path" => ticks, "format" => "tick", "value_column" => "price",
                "tie_policy" => "last"))))
        @test tick.time_column == "time_ns" && tick.time_unit === :nanosecond &&
              tick.epoch_unit === :nanosecond
        @test_throws ArgumentError load_settings(write_config(D("input" =>
            D("path" => ticks, "format" => "tick", "value_column" => "price",
                "epoch_unit" => "second"))))
        # an empty time column on tick files, alone or with the time unit "sample" a
        # base configuration such as quickstart.toml passes on: advice that an overlay
        # can follow
        for extra in (D("time_column" => ""), D("time_column" => "", "time_unit" => "sample"))
            err = try
                load_settings(write_config(D("input" => merge(
                    D("path" => ticks, "format" => "tick", "value_column" => "price"),
                    extra))))
                nothing
            catch e
                e
            end
            @test err isa ArgumentError && occursin("time_column = \"time_ns\"", err.msg)
        end
        @test_throws ArgumentError load_settings(write_config(D("preprocessing" =>
            D("steps" => Any[D("op" => "teleport")]))))
        @test_throws ArgumentError load_settings(write_config(D("preprocessing" =>
            D("steps" => Any[D("op" => "clip_quantile", "q" => 1.5)]))))
        @test_throws ArgumentError load_settings(write_config(D("preprocessing" =>
            D("steps" => Any[D("op" => "trailing_mean_fluctuations", "window" => 5,
                "denominator" => "scale", "offset" => "auto")]))))
        @test_throws ArgumentError load_settings(write_config(D("preprocessing" =>
            D("steps" => Any[D("op" => "log_levels", "reference" => 0.0)]))))
        @test_throws ArgumentError load_settings(write_config(D("preprocessing" =>
            D("steps" => Any[D("op" => "log_levels", "reference" => "last")]))))
        @test length(load_settings(write_config(D("preprocessing" =>
            D("steps" => Any[D("op" => "log_levels", "reference" => 100.0)])))).steps) == 1
        @test_throws ArgumentError load_settings(write_config(D("preprocessing" =>
            D("steps" => Any[D("op" => "detrend_moving_average", "window" => 4)]))))
        @test_throws ArgumentError load_settings(write_config(D("preprocessing" =>
            D("steps" => Any[D("op" => "round", "digits" => 16)]))))
        @test length(load_settings(write_config(D("preprocessing" =>
            D("steps" =>
                Any[D("op" => "clip_sigma", "k" => 2.5, "center" => "median",
                    "scale" => "mad", "splice" => false)])))).steps) == 1
        # digits = "auto": the threshold grid needs 4 decimals and the fixture's 26
        # values finer than 10^-4 move the δ = 0 distribution by less than the
        # tolerance, so 4 is kept
        auto = load_settings(write_config(D("quantization" => D("digits" => "auto"))))
        @test auto.digits === nothing && auto.auto_max_digits == 8 &&
              WaitingTimes.Config.threshold_decimals(auto) == 4
        s_auto = prepare(auto).series
        @test s_auto.digits == 4
        chosen = only(filter(step -> step.op === :suggest_digits, s_auto.record.steps))
        @test chosen.summary["rule"] == "sensitivity" && chosen.summary["digits"] == 4
        @test_throws ArgumentError load_settings(write_config(D("quantization" =>
            D("digits" => "manual"))))
        @test_throws ArgumentError load_settings(write_config(D("quantization" =>
            D("digits" => "auto", "auto_max_digits" => 3))))
        @test_throws ArgumentError load_settings(write_config(D("quantization" =>
            D("digits" => "auto", "auto_tolerance" => 0.0))))
        @test_throws ArgumentError load_settings(write_config(D("quantization" =>
            D("digits" => "auto", "auto_step_ratio" => 0.0))))
        strict = load_settings(write_config(D("quantization" =>
            D("digits" => "auto", "auto_max_digits" => 4, "auto_tolerance" => 1e-5))))
        @test_throws ArgumentError prepare(strict)
        log_grid = D("mode" => "log", "min" => 0.001, "max" => 1.0)
        log_settings = load_settings(write_config(D("thresholds" =>
            merge(log_grid, D("points_per_power_of_ten" => 3)))))
        ts = threshold_list(log_settings, s)
        @test issorted([t.d for t in ts]) && allunique(ts) && first(ts).d == 10 &&
              last(ts).d == 10_000
        # three points per power of ten over three powers of ten, on the grid of 4 decimals:
        # 10^(-3 + k/3) for k = 0 … 9, rounded half to even
        @test [t.d for t in ts] == [10, 22, 46, 100, 215, 464, 1_000, 2_154, 4_642, 10_000]
        # the earlier name of the key is read with a warning and gives the same grid; the
        # two names together are refused, and the key is reported as ignored outside its mode
        earlier = @test_logs (:warn, r"points_per_decade is deprecated") match_mode=:any load_settings(
            write_config(D("thresholds" => merge(log_grid, D("points_per_decade" => 3)))))
        @test earlier.points_per_power_of_ten == log_settings.points_per_power_of_ten == 3
        @test threshold_list(earlier, s) == ts
        @test_throws ArgumentError load_settings(write_config(D("thresholds" =>
            merge(log_grid, D("points_per_decade" => 3, "points_per_power_of_ten" => 3)))))
        # a value out of bounds is refused under the name the configuration wrote
        @test_throws "[thresholds] points_per_power_of_ten = 0" load_settings(write_config(D(
            "thresholds" => merge(log_grid, D("points_per_power_of_ten" => 0)))))
        @test_logs (:warn, r"points_per_power_of_ten is ignored under mode") match_mode=:any load_settings(
            write_config(D("thresholds" => D("points_per_power_of_ten" => 3))))
        @test_logs (:warn, r"points_per_decade is ignored under mode") match_mode=:any load_settings(
            write_config(D("thresholds" => D("points_per_decade" => 3))))
        @test_throws "[thresholds] points_per_decade = 0" load_settings(write_config(D(
            "thresholds" => merge(log_grid, D("points_per_decade" => 0)))))
        # neither name: ten points per power of ten, 31 thresholds from 0.001 to 1
        default_grid = load_settings(write_config(D("thresholds" => log_grid)))
        @test default_grid.points_per_power_of_ten == 10
        @test length(threshold_list(default_grid, s)) == 31
        # the field under its earlier name
        @test (@test_deprecated earlier.points_per_decade) == 3
        # a base configuration and its overlay under different names are refused
        mktempdir() do overlay_dir
            base = write_config(D("thresholds" =>
                merge(log_grid, D("points_per_decade" => 5))))
            overlay = joinpath(overlay_dir, "overlay.toml")
            open(overlay, "w") do io
                TOML.print(io, D("base_config" => base,
                    "thresholds" => D("points_per_power_of_ten" => 20)))
            end
            @test_throws "base_config must use the same name" load_settings(overlay)
        end
        explicit = load_settings(write_config(D("thresholds" =>
            D("mode" => "explicit", "values" => [0.5, 0.0005, 0.5]))))
        @test [format_threshold(t) for t in threshold_list(explicit, s)] ==
              ["0.0005", "0.5000"]
        @test_throws ArgumentError load_settings(joinpath(dir, "absent.toml"))
    end
    @test "input" in KNOWN_KEYS[""]
end

@testset "Preprocessing" begin
    rs = raw_from([1.0, 2.0, missing, 4.0, 8.0])
    @test sampling_summary(rs).n_missing == 1
    @test value_summary(rs).max == 8.0
    d = differences(rs)
    @test isequal(d.values, [missing, 1.0, missing, 2.0, 4.0])
    lr = log_returns(raw_from([1.0, 2.0, 4.0]))
    @test lr.values[2] ≈ 100 * log(2) && lr.values[3] ≈ 100 * log(2) &&
          ismissing(lr.values[1])
    @test_throws ArgumentError log_returns(raw_from([1.0, -1.0]))
    ll = log_levels(raw_from([2.0, 4.0, missing, 1.0]))
    @test ll.values[1] == 0.0 && ll.values[2] ≈ 100 * log(2) && ismissing(ll.values[3]) &&
          ll.values[4] ≈ -100 * log(2)
    @test ll.record.steps[end].parameters["reference"] == "first" &&
          ll.record.steps[end].summary["reference_value"] == 2.0 &&
          ll.record.steps[end].summary["unit"] == "percent" &&
          ll.record.steps[end].summary["min"] ≈ -100 * log(2) &&
          ll.record.steps[end].summary["max"] ≈ 100 * log(2)
    ll2 = log_levels(raw_from([missing, 2.0, 4.0]); reference = 4.0)
    @test ismissing(ll2.values[1]) && ll2.values[2] ≈ -100 * log(2) && ll2.values[3] == 0.0
    @test ll2.record.steps[end].parameters["reference"] == 4.0
    @test_throws ArgumentError log_levels(raw_from([1.0, 0.0]))
    @test_throws ArgumentError log_levels(raw_from([1.0, 2.0]); reference = -1.0)
    @test_throws ArgumentError log_levels(raw_from([1.0, 2.0]); reference = :last)
    tm = trailing_mean_fluctuations(raw_from([10.0, 11.0, 12.0, 6.0]); window = 2)
    @test tm.values[1] == 0.0 && tm.values[2] ≈ 10.0 &&
          tm.values[3] ≈ (12 - 10.5) * 100 / 10.5
    @test tm.values[4] ≈ (6 - 11.5) * 100 / 11.5
    @test_throws ArgumentError trailing_mean_fluctuations(raw_from([0.0, 1.0]); window = 1)
    # an unsigned window is the same window, also while fewer values precede
    x5 = [10.0, 11.0, 12.0, 6.0, 9.0]
    @test isequal(trailing_mean_fluctuations(raw_from(x5); window = UInt(3)).values,
        trailing_mean_fluctuations(raw_from(x5); window = 3).values)
    # after a spike the trailing mean carries the rounding of its own window: the
    # deviation is x_k minus the mean of the two values before it, summed directly (a
    # running sum through 1e12 is off by 1e-5 here)
    x = [1.1, 1.3, 1e12, 1.7, 1.9, 1.6, 1.8, 1.4]
    dev = trailing_mean_fluctuations(raw_from(x); window = 2, denominator = :none).values
    @test all(abs(dev[k] - (x[k] - (x[k - 1] + x[k - 2]) / 2)) <= 4 * eps(2.0) for k in 6:8)
    # the shift of the original analysis: the minimum becomes 1 before the percentage
    sh = trailing_mean_fluctuations(raw_from([-4.0, 1.0, 6.0]); window = 1, offset = :auto)
    @test sh.record.steps[end].summary["shift"] == 5.0
    @test sh.values[2] ≈ (6 - 1) * 100 / 1 && sh.values[3] ≈ (11 - 6) * 100 / 6
    num = trailing_mean_fluctuations(raw_from([-4.0, 1.0]); window = 1, offset = 10)
    @test num.values[2] ≈ (11 - 6) * 100 / 6
    @test_throws ArgumentError trailing_mean_fluctuations(raw_from([1.0, 2.0]); window = 1,
        denominator = :scale, offset = :auto)
    @test_throws ArgumentError trailing_mean_fluctuations(raw_from([1.0, 2.0]); window = 1,
        denominator = :ratio)
    # absolute deviations and scale-normalised deviations
    ab = trailing_mean_fluctuations(raw_from([1.0, 3.0, 2.0, 6.0]); window = 2,
        denominator = :none)
    @test ab.values == [0.0, 2.0, 0.0, 3.5]
    sc = trailing_mean_fluctuations(raw_from([1.0, 3.0, 2.0, 6.0]); window = 2,
        denominator = :scale)
    dev = [2.0, 0.0, 3.5]
    @test sc.values[2:end] ≈ dev ./ std(dev) && sc.values[1] == 0.0
    @test_throws ArgumentError trailing_mean_fluctuations(
        raw_from([1.0, 1.0, 1.0]); window = 1,
        denominator = :scale)
    # non-positive trailing mean: abort, or record as missing
    @test_throws ArgumentError trailing_mean_fluctuations(raw_from([1.0, -1.0, 2.0]); window = 1)
    np = trailing_mean_fluctuations(raw_from([1.0, -1.0, 2.0]); window = 1,
        on_nonpositive = :missing)
    @test isequal(np.values, [0.0, -200.0, missing]) &&
          np.record.steps[end].summary["n_nonpositive"] == 1
    # rounding step
    rd = round_values(raw_from([1.26, missing, 2.35]); digits = 1)
    @test isequal(rd.values, [1.3, missing, 2.4])
    @test_throws ArgumentError round_values(rd; digits = 16)
    cma = detrend_moving_average(raw_from([1.0, 2.0, 3.0, 4.0, 5.0]); window = 3)
    @test cma.values[3] == 0.0 && cma.values[1] ≈ 1 - 1.5
    @test_throws ArgumentError detrend_moving_average(rs; window = 2)
    # pruning keeps the slot by default (the 2024 semantics); splice deletes it
    cq2 = clip_quantile(raw_from([1.0, 2.0, 3.0, 100.0]); q = 0.75)
    @test isequal(cq2.values, [1.0, 2.0, 3.0, missing])
    @test cq2.record.steps[end].summary["n_removed"] == 1 &&
          cq2.record.steps[end].summary["positions"] == [4] &&
          cq2.record.steps[end].parameters["splice"] == false
    cq = clip_quantile(raw_from([1.0, 2.0, 3.0, 100.0]); q = 0.75, splice = true)
    @test cq.values == [1.0, 2.0, 3.0] && cq.times === nothing
    timed = raw_from([1.0, 50.0, 2.0, 3.0, 60.0, 4.0]; times = [1, 2, 4, 7, 11, 16], unit = :second)
    ct = clip_quantile(timed; q = 0.6, splice = true)
    @test ct.values == [1.0, 2.0, 3.0, 4.0] && ct.times == [1, 3, 6, 11]
    # consecutive removals close their slots cumulatively
    ct2 = clip_quantile(
        raw_from([1.0, 50.0, 60.0, 2.0]; times = [1, 2, 4, 8], unit = :second);
        q = 0.5, splice = true)
    @test ct2.values == [1.0, 2.0] && ct2.times == [1, 5]
    # removing the first row drops it without shifting
    ct3 = clip_quantile(
        raw_from([50.0, 1.0, 2.0]; times = [1, 3, 4], unit = :second); q = 0.6,
        splice = true)
    @test ct3.values == [1.0, 2.0] && ct3.times == [3, 4]
    # a spanning waiting time shortens by the removed slots when spliced, and keeps
    # its elapsed length when the slot stays
    spliced = quantized_series(
        clip_quantile(raw_from([1.0, 2.0, 9.0, 9.0, 3.0]); q = 0.6,
            splice = true), 0)
    @test spliced.times == [1, 2, 3] && waiting_times(spliced, 2) == [2, 0, 0]
    kept = quantized_series(clip_quantile(raw_from([1.0, 2.0, 9.0, 9.0, 3.0]); q = 0.6), 0)
    @test kept.times == [1, 2, 5] && kept.gaps == [(3, 5)] &&
          waiting_times(kept, 2) == [4, 0, 0]
    @test_throws ArgumentError clip_quantile(raw_from([1.0, 2.0]); q = 0.0)
    cs = clip_sigma(raw_from([0.0, 0.1, -0.1, 0.05, 100.0]); k = 1, splice = true)
    @test cs.values == [0.0, 0.1, -0.1, 0.05]
    cs_robust = clip_sigma(
        raw_from([0.0, 0.1, -0.1, 0.05, 100.0]); k = 3, center = :median,
        scale = :mad)
    @test isequal(cs_robust.values, [0.0, 0.1, -0.1, 0.05, missing]) &&
          cs_robust.record.steps[end].parameters["center"] == "median"
    @test_throws ArgumentError clip_sigma(raw_from([1.0, 1.0]); k = 3)
    # the 2024 pruning loop removes whole magnitude levels until the fraction is reached
    ce = clip_extremes(raw_from([1.0, 9.7, 2.0, 9.2, -9.9, 3.0, 4.0, 5.0, 6.0, 7.0]);
        fraction = 0.25, digits = 0, splice = true)
    @test ce.values == [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0]
    @test ce.record.steps[end].summary["passes"] == 1 &&
          ce.record.steps[end].summary["n_removed"] == 3
    ce2 = clip_extremes(raw_from([1.0, 9.7, 2.0, 9.2, -9.9, 3.0, 4.0, 5.0, 6.0, 7.0]);
        fraction = 0.35, digits = 1)
    @test isequal(ce2.values, [
        1.0, missing, 2.0, missing, missing, 3.0, 4.0, 5.0, 6.0, missing]) &&
          ce2.record.steps[end].summary["passes"] == 2
    @test_throws ArgumentError clip_extremes(raw_from([1.0, 2.0]); fraction = 1.0, digits = 0)
    @test_throws ArgumentError clip_sigma(raw_from([1.0, 2.0]); k = 0)
    @test_throws ArgumentError clip_sigma(raw_from([1.0, 2.0]); center = :mode)
    sr = select_range(raw_from([1.0, 2.0, 3.0, 4.0]); from = 2, to = 3)
    @test sr.values == [2.0, 3.0]
    @test_throws ArgumentError select_range(rs; from = 10, to = 20)
    # a spliced cut closes the time axis
    ex = exclude_intervals(
        raw_from([1.0, 2.0, 3.0, 4.0, 5.0]; times = [1, 2, 3, 4, 10], unit = :second),
        [(2, 4)])
    @test ex.values == [1.0, 4.0, 5.0] && ex.times == [1, 2, 8]
    ex2 = exclude_intervals(raw_from([1.0, 2.0, 3.0]), [(2, 3)]; splice = false)
    @test isequal(ex2.values, [1.0, missing, 3.0])
    @test_throws ArgumentError exclude_intervals(rs, [(3, 2)])
    # ties
    tied = raw_from([1.0, 2.0, 3.0, 4.0]; times = [1, 1, 2, 2], unit = :second)
    @test_throws ArgumentError collapse_ties(tied, :error)
    @test collapse_ties(tied, :last).values == [2.0, 4.0]
    @test collapse_ties(tied, :first).values == [1.0, 3.0]
    @test collapse_ties(tied, :mean).values == [1.5, 3.5] &&
          collapse_ties(tied, :mean).times == [1, 2]
    # apply_steps and quantisation
    stepped = apply_steps(raw_from([1.0, 2.0, 4.0, 8.0]),
        [Dict("op" => "log_returns"), Dict("op" => "clip_quantile", "q" => 1.0)])
    @test length(stepped.record.steps) == 2
    levelled = apply_steps(raw_from([1.0, 2.0, 4.0]),
        [Dict("op" => "log_levels", "reference" => 0.5)])
    @test levelled.values ≈ 100 .* log.([2.0, 4.0, 8.0]) &&
          levelled.record.steps[end].op == :log_levels
    @test apply_steps(raw_from([1.0, 2.0]), [Dict("op" => "log_levels")]).values[2] ≈
          100 * log(2)
    @test WaitingTimes.Orchestrator.step_tag(Dict("op" => "log_levels")) == "loglevels"
    paper = apply_steps(raw_from([-4.26, 1.0, 6.04, 2.0]),
        [Dict("op" => "round", "digits" => 1),
            Dict("op" => "trailing_mean_fluctuations",
                "window" => 1, "denominator" => "mean",
                "offset" => "auto"),
            Dict("op" => "clip_sigma", "k" => 1.0, "center" => "median", "scale" => "mad",
                "splice" => true)])
    @test [st.op for st in paper.record.steps] ==
          [:round, :trailing_mean_fluctuations, :clip_sigma]
    @test_throws ArgumentError apply_steps(raw_from([1.0, 2.0]), [Dict("op" => "warp")])
    @test_throws ArgumentError WaitingTimes.Preprocessing.check_finite(raw_from([1.0, Inf]), "x")
    qs = quantized_series(stepped, 2; detect = :cadence, cadence = 1)
    @test qs.times == [1, 2, 3] && isempty(qs.gaps) && qs.digits == 2
    qs2 = @test_logs (:warn, r"complete outside the declared gaps") quantized_series(
        raw_from([1.0, missing, 2.0]), 0; detect = :none)
    @test isempty(qs2.gaps) && qs2.times == [1, 3]
    qs3 = quantized_series(raw_from([1.0, 2.0, 3.0]; times = [1, 5, 9], unit = :second), 0;
        detect = :cadence, cadence = 2, declared = [(6, 8)])
    # the declared gap keeps its extent; the one unit of silence outside it, t = 8,
    # is within the cadence
    @test qs3.gaps == [(2, 5), (6, 8)] && qs3.gap_kinds == ["detected", "declared"]
    @test_throws ArgumentError quantized_series(rs, 0; detect = :undefined)
    # recorded resolution
    @test resolution_digits(raw_from([1.0857, 1.0900, 12.0])) == 4
    @test resolution_digits(raw_from([3.0, 5.0, missing])) == 0
    @test resolution_digits(raw_from([0.1, 0.2, 0.3])) == 1
    @test resolution_digits(raw_from([1 / 3, 2 / 3])) === nothing
    @test resolution_digits(raw_from([1 / 3, 2 / 3]); max_digits = 15, tolerance = 1.0) == 0
    @test_throws ArgumentError resolution_digits(raw_from([1.0]); max_digits = 16)
    @test_throws ArgumentError resolution_digits(raw_from([missing, missing]))
    # automatic digits
    walk = cumsum(randn(StableRNG(5), 20_000))
    on_grid = raw_from(round.(walk; digits = 2))
    @test suggest_digits(on_grid).digits == 2 &&
          suggest_digits(on_grid).rule === :recorded_resolution
    @test suggest_digits(on_grid; min_digits = 3).digits == 3
    off_grid = raw_from(walk .* π)
    choice = suggest_digits(off_grid)
    @test choice.rule === :sensitivity && choice.ks < 1e-3 &&
          choice.digits >= choice.dispersion_digits
    @test 10.0^-choice.dispersion_digits <= 0.1 * increment_scale(off_grid) <
          10.0^(1 - choice.dispersion_digits)
    scan = digits_sensitivity(off_grid; digits = 0:(choice.digits), deltas = [0.0, 0.5])
    at_zero = scan[scan.delta .== 0.0, :]
    @test at_zero.ks[end] == choice.ks
    @test all(at_zero.ks[(at_zero.digits .>= choice.dispersion_digits) .& (at_zero.digits .< choice.digits)] .>=
              1e-3)
    @test ismissing(only(scan.ks[(scan.digits .== 0) .& (scan.delta .== 0.5)]))
    @test issorted(at_zero.n_distinct) && isempty(off_grid.record.steps)
    @test suggest_digits(off_grid; max_digits = choice.dispersion_digits - 1).rule ===
          :max_digits
    @test increment_scale(raw_from([1.0, 1.0, 1.0, 2.0])) == 1.0
    @test_throws ArgumentError increment_scale(raw_from([1.0, 1.0, 1.0]))
    @test_throws ArgumentError suggest_digits(off_grid; tolerance = 0)
    @test_throws ArgumentError suggest_digits(off_grid; step_ratio = 2)
    @test_throws ArgumentError suggest_digits(off_grid; max_digits = 15)
    @test_throws ArgumentError suggest_digits(off_grid; min_digits = 9)
    @test_throws ArgumentError digits_sensitivity(off_grid; digits = 14:15)
    io = IOBuffer()
    terminal_overview(io, raw_from(sin.(1:200)))
    @test occursin("value", String(take!(io)))
    # ingestion
    mktempdir() do dir
        csv = joinpath(dir, "series.csv")
        write(csv,
            "stamp,value,label\n2020-01-01T00:00:00,1.5,a\n2020-01-01T01:00:00,,b\n2020-01-01T03:00:00,2.5,c\n")
        rs_csv = read_series(csv; value_column = "value", time_column = "stamp", time_unit = :hour)
        @test isequal(rs_csv.values, [1.5, missing, 2.5]) &&
              rs_csv.times[2] - rs_csv.times[1] == 1 &&
              rs_csv.times[3] - rs_csv.times[1] == 3
        @test rs_csv.epoch == DateTime(1970)
        @test_throws ArgumentError read_series(csv; value_column = "value", missing_policy = :error)
        @test_throws ArgumentError read_series(csv; value_column = "nope")
        @test_throws ArgumentError read_series(csv; value_column = 7)
        @test_throws ArgumentError read_series(
            csv; value_column = "value", time_column = "stamp", time_unit = :day)
        @test_throws ArgumentError read_series(csv; value_column = "value", time_column = "stamp")
        @test_throws ArgumentError read_series(
            csv; value_column = "value", time_column = "nope", time_unit = :hour)
        # sub-millisecond ISO fractions, integral epochs, digit-only formats
        fine = joinpath(dir, "fine.csv")
        write(fine, "stamp,value\n2020-01-01T00:00:00.000001,1\n2020-01-01T00:00:00.000004,2\n")
        rs_fine = read_series(fine; value_column = 2, time_column = 1, time_unit = :microsecond)
        @test rs_fine.times[2] - rs_fine.times[1] == 3
        @test_throws ArgumentError read_series(
            fine; value_column = 2, time_column = 1, time_unit = :millisecond)
        epochs = joinpath(dir, "epochs.dat")
        write(epochs, "t v\n1599999960 1\n1600000020.0 2\n")
        rs_epochs = read_series(epochs; value_column = "v", time_column = "t",
            time_unit = :minute)
        @test rs_epochs.times == [26666666, 26666667]
        dated = joinpath(dir, "dated.csv")
        write(dated, "20200101,1\n20200103,2\n")
        rs_dated = read_series(dated; header = false, value_column = 2, time_column = 1,
            time_unit = :day, time_format = "yyyymmdd")
        @test rs_dated.times == [18262, 18264]
        tick = joinpath(dir, "ticks.csv")
        write(tick,
            "symbol,time_ns,price,size\nX,1000000000,10.0,1\nX,1000000000,10.5,2\nX,2500000000,11.0,1\n")
        rs_tick = read_series(tick; format = :tick, value_column = "price", tie_policy = :last)
        @test rs_tick.time_unit === :nanosecond && rs_tick.values == [10.5, 11.0]
        @test_throws ArgumentError read_series(tick; format = :tick, value_column = "price")
        @test_throws ArgumentError read_series(
            tick; format = :tick, value_column = "price",
            tie_policy = :last, epoch_unit = :second)
        by_index = read_series(
            joinpath(dirname(@__DIR__), "test", "fixtures", "fiatEURUSD.dat");
            value_column = 2)
        @test length(by_index) == 11572 && by_index.record.steps[1].op === :read_series
        @test_throws ArgumentError read_series(joinpath(dir, "absent.csv"); value_column = 1)
        @test_throws ArgumentError read_series(joinpath(dir, "x.bin"); value_column = 1)
    end
end

@testset "Storage" begin
    rng = StableRNG(5)
    s = QuantizedSeries(rounded_walk(rng, 2_000), 2)
    δ = threshold(0.5, s)
    d = empirical_distribution(waiting_times(s, δ), δ, s)
    mktempdir() do dir
        for format in (:csv, :arrow)
            path = partition_path(dir, δ, format)
            @test endswith(path, "delta=0.50." * String(format))
            sha = write_distribution(path, d, format; metadata = Dict("collection" => "c", "delta" => "0.50"))
            @test length(sha) == 64
            table = read_distribution(path)
            @test table.tau == WaitingTimes.support(d) &&
                  table.count == WaitingTimes.counts(d)
            @test table.ccdf ≈ WaitingTimes.survival(d)
            write_series_files(joinpath(dir, String(format)), s, format)
            back = read_series_files(joinpath(dir, String(format)), s.digits, s.time_unit)
            @test back.values == s.values && back.times == s.times && back.gaps == s.gaps
        end
        @test isempty(read_index(dir))
        @test nrow(load_distributions(dir)) == 0
    end
end

@testset "Orchestration end to end" begin
    mktempdir() do dir
        settings = load_settings(joinpath(CONFIGS, "quickstart.toml"); output_dir = dir)
        @test settings.output_root == dir
        @test make_kernel(settings) isa SegmentTreeSearch
        prepared = prepare(settings)
        series = prepared.series
        @test length(series) == 11572 &&
              startswith(prepared.series_id, "series-eur_usd-closing_rate-")
        @test estimate_memory_bytes(series, make_kernel(settings)) > 0
        handle = generate(settings)
        @test isdir(handle.dir) && startswith(handle.id, "collection-eur_usd-closing_rate-")
        @test length(handle.computed) == 10 && isempty(handle.skipped)
        @test length(handle.reference_checks) == 2 &&
              all(c -> c["equal"] && c["work"] > 0, handle.reference_checks)
        for name in ("config.toml", "metadata.toml", "hardware.txt", "index.toml", "summary.csv",
            "series.csv", "gaps.csv", "series.toml", "run.log")
            @test isfile(joinpath(handle.dir, name))
        end
        @test isfile(joinpath(handle.dir, "distributions", "delta=0.0005.csv"))
        meta = TOML.parsefile(joinpath(handle.dir, "metadata.toml"))
        @test meta["artefact"]["id"] == handle.id && length(meta["sessions"]) == 1
        @test meta["dataset"]["descriptor"]["slug"] == "eur_usd-closing_rate"
        session = TOML.parsefile(joinpath(handle.dir, "sessions", handle.session * ".toml"))
        @test isfile(joinpath(handle.dir, "sessions", handle.session * ".config.toml"))
        @test session["kernel"] == "segment_tree" &&
              length(session["deltas_computed"]) == 10
        @test haskey(session["timings"], "search") &&
              session["hardware"]["threads"] == Threads.nthreads()
        # the partition reproduces the legacy fixture
        legacy = read_legacy_table(joinpath(FIXTURES, "legacy", "WTS_ftEURUSD_clsng_raw_deltais0.0005.dat"))
        table = read_distribution(joinpath(handle.dir, "distributions", "delta=0.0005.csv"))
        @test table.tau == parse.(Int, legacy["time"])
        @test table.pmf ≈ parse.(Float64, legacy["pdf"]) atol = 1e-12
        long = load_distributions(handle.dir; deltas = ["0.0005", "0.0010"])
        @test Set(long.delta) == Set(["0.0005", "0.0010"])
        summary = CSV.read(joinpath(handle.dir, "summary.csv"), DataFrame)
        @test nrow(summary) == 10 && summary.n_candidates[1] == 11571
        # second run: everything skipped, session appended
        again = generate(settings)
        @test again.id == handle.id && isempty(again.computed) &&
              length(again.skipped) == 10
        @test again.session != handle.session
        @test isfile(joinpath(handle.dir, "sessions", handle.session * ".toml")) &&
              isfile(joinpath(handle.dir, "sessions", again.session * ".toml"))
        @test length(TOML.parsefile(joinpath(handle.dir, "metadata.toml"))["sessions"]) == 2
        # extension of the grid adds partitions without touching existing ones
        wider = load_settings(joinpath(CONFIGS, "quickstart.toml"); output_dir = dir)
        raw = copy(wider.raw)
        mktempdir() do cdir
            cp(joinpath(CONFIGS, "datasets"), joinpath(cdir, "datasets"))
            cfg = joinpath(cdir, "wider.toml")
            base = TOML.parsefile(joinpath(CONFIGS, "quickstart.toml"))
            base["input"]["path"] = settings.input_path
            base["thresholds"]["max"] = 0.006
            base["output"]["root"] = dir
            open(cfg, "w") do io
                TOML.print(io, base)
            end
            third = run_pipeline(cfg)
            @test third.id == handle.id && third.computed == ["0.0055", "0.0060"] &&
                  length(third.skipped) == 10
            @test length(read_index(handle.dir)) == 12
            # overwrite backs up
            base["output"]["overwrite"] = true
            base["thresholds"]["max"] = 0.001
            open(cfg, "w") do io
                TOML.print(io, base)
            end
            fourth = run_pipeline(cfg)
            @test length(fourth.computed) == 2
            @test isfile(joinpath(handle.dir, "distributions", "delta=0.0005#1.csv"))
        end
        # the read side: collection object, distributions, legacy export
        @test isfile(joinpath(handle.dir, "README.md")) &&
              occursin("delta=", read(joinpath(handle.dir, "README.md"), String))
        c = load_collection(handle.dir)
        @test c.id == handle.id && c.digits == 4 && c.time_unit === :sample &&
              c.mode === :elapsed && c.n_observed == 11572 && isempty(c.steps)
        @test length(thresholds(c)) == 12 && first(thresholds(c)) == Threshold(5, 4)
        d = distribution(c, "0.0005")
        @test d == distribution(c, 0.0005) == distribution(c, Threshold(5, 4))
        @test WaitingTimes.support(d) == parse.(Int, legacy["time"]) &&
              d.n_candidates == 11571 && d.delta == Threshold(5, 4)
        @test_throws ArgumentError distribution(c, "0.0007")
        @test_throws ArgumentError distribution(c, Threshold(5, 3))
        st = summary_table(c)
        @test nrow(st) == 12 && st.delta[1] == "0.0005"
        @test st.delta isa Vector{String} && st.mode isa Vector{String}
        loaded = load_series(c)
        @test length(loaded) == 11572 && loaded.digits == 4
        listing = list_collections(dir)
        @test nrow(listing) == 1 && listing.id[1] == handle.id &&
              listing.n_thresholds[1] == 12
        @test isempty(list_collections(joinpath(dir, "absent")))
        @test occursin("thresholds  12", sprint(show, MIME("text/plain"), c))
        @test_throws ArgumentError load_collection(dir)
        mktempdir() do out
            paths = export_legacy(c, out; slug = "ftEURUSD_clsng_raw")
            @test length(paths) == 12
            exported = joinpath(out, "WTS_ftEURUSD_clsng_raw_deltais0.0005.dat")
            @test read(exported, String) ==
                  read(joinpath(FIXTURES, "legacy", "WTS_ftEURUSD_clsng_raw_deltais0.0005.dat"), String)
        end
        report = validate(settings; deltas = [0.001, 0.005])
        @test report.all_equal && length(report.results) == 2
        @test all(r -> r.n_differences == 0, report.results)
        @test report.reference_kernel == "naive" &&
              [k.name for k in report.kernels] == ["segment_tree"]
        # the time of each kernel at each threshold, summed in the kernel summary
        @test all(r -> r.kernel_seconds > 0, report.results)
        @test only(report.kernels).kernel_seconds ≈
              sum(r.kernel_seconds for r in report.results)
        report2 = validate(settings)
        @test report2.all_equal && length(report2.results) == 2
        # thresholds skipped above the work bound: the kernel still runs and its time
        # enters the sum
        cfg = TOML.parsefile(joinpath(CONFIGS, "quickstart.toml"))
        cfg["input"]["path"] = settings.input_path
        cfg["input"]["dataset"] = ""
        cfg["limits"]["max_reference_work"] = 1.0
        tight_path = joinpath(dir, "tight.toml")
        open(io -> TOML.print(io, cfg), tight_path, "w")
        tight = load_settings(tight_path; output_dir = dir)
        skipped = validate(tight; deltas = [0.001, 0.005])
        @test only(skipped.kernels).n_skipped == 2
        @test only(skipped.kernels).kernel_seconds ≈
              sum(r.kernel_seconds for r in skipped.results) > 0
    end
end

@testset "Source descriptor" begin
    mktempdir() do dir
        cp(joinpath(CONFIGS, "datasets"), joinpath(dir, "datasets"))
        base = TOML.parsefile(joinpath(CONFIGS, "quickstart.toml"))
        base["input"]["path"] = load_settings(joinpath(CONFIGS, "quickstart.toml")).input_path
        base["thresholds"] = Dict{String, Any}("mode" => "explicit",
            "values" => [0.0005, 0.001])
        base["output"]["root"] = joinpath(dir, "collections")
        function write_config(name, cfg)
            path = joinpath(dir, name)
            open(io -> TOML.print(io, cfg), path, "w")
            return path
        end
        descriptor = joinpath(dir, "descriptor.toml")
        write(descriptor,
            """
            schema = "deepspacetelemetry-run/1"
            run_id = "RUN_cfg=b8e9871f_pid=1_t=20261014_120000"
            git_commit = "48fd43696544e64dff59e8833396531a70b48de0"
            payload_columns = ["Amplitude"]

            [products."masks/gaps.csv"]
            bytes = 13702
            sha256 = "78bdc59ad081c57d3b5254afa45a2a121deedaa682fc82e6845a7fd9220dcef1"
            """)
        plain = run_pipeline(write_config("plain.toml", base))
        @test source_descriptor(load_collection(plain.dir)) === nothing
        @test !isfile(joinpath(plain.dir, "source.toml"))

        base["input"]["source_descriptor"] = "descriptor.toml"   # relative to the config
        cfg = write_config("sourced.toml", base)
        settings = load_settings(cfg)
        @test settings.source_descriptor == descriptor
        prepared = prepare(settings)
        @test prepared.dataset_identity["source_sha256"] ==
              WaitingTimes.Provenance.file_sha256(descriptor)
        handle = run_pipeline(cfg)
        @test handle.id != plain.id && handle.series_id != plain.series_id
        @test read(joinpath(handle.dir, "source.toml")) == read(descriptor)
        c = load_collection(handle.dir)
        source = source_descriptor(c)
        @test source["run_id"] == "RUN_cfg=b8e9871f_pid=1_t=20261014_120000" &&
              source["git_commit"] == "48fd43696544e64dff59e8833396531a70b48de0"
        @test source["products"]["masks/gaps.csv"]["bytes"] == 13702
        @test c.metadata["source"]["sha256"] ==
              WaitingTimes.Provenance.file_sha256(descriptor)
        @test occursin("source      DeepSpaceTelemetry, run RUN_cfg",
            sprint(show, MIME("text/plain"), c))
        @test occursin("`source.toml`", read(joinpath(handle.dir, "README.md"), String))
        @test run_pipeline(cfg).id == handle.id                 # resumes the same collection

        write(descriptor, replace(read(descriptor, String), "pid=1" => "pid=2"))
        @test run_pipeline(cfg).id ∉ (handle.id, plain.id)      # another source, another collection

        base["input"]["source_descriptor"] = "absent.toml"
        @test_throws ArgumentError load_settings(write_config("absent_source.toml", base))
        write(joinpath(dir, "broken.toml"), "schema = \n")
        base["input"]["source_descriptor"] = "broken.toml"
        @test_throws ArgumentError load_settings(write_config("broken_source.toml", base))
    end
end

@testset "Distributions extension" begin
    rng = StableRNG(9)
    s = QuantizedSeries(rounded_walk(rng, 3_000), 2)
    δ = threshold(1.0, s)
    d = empirical_distribution(waiting_times(s, δ), δ, s)
    dn = WaitingTimes.discrete_distribution(d)
    @test dn isa Distributions.DiscreteNonParametric
    @test Distributions.support(dn) == WaitingTimes.support(d)
    @test Distributions.probs(dn) ≈ WaitingTimes.probabilities(d)
    @test Distributions.cdf(dn, maximum(WaitingTimes.support(d))) ≈ 1.0
    @test Distributions.DiscreteNonParametric(d) isa Distributions.DiscreteNonParametric
    empty = empirical_distribution(zeros(Int64, length(s)), δ, s)
    @test_throws ArgumentError WaitingTimes.discrete_distribution(empty)
end

@testset "CairoMakie extension" begin
    rng = StableRNG(10)
    x = Vector{Union{Missing, Float64}}(rounded_walk(rng, 5_000))
    x[100:120] .= missing
    s = QuantizedSeries(x, 2)
    δ = threshold(1.0, s)
    d = empirical_distribution(waiting_times(s, δ), δ, s)
    @test WaitingTimes.figure_theme() isa CairoMakie.Theme
    # ticks at powers of ten: the exponent is a superscript of the label's own font, and
    # every character of every label has a glyph in the text font of the theme
    rich, superscript = CairoMakie.rich, CairoMakie.superscript
    # Rich-text labels are compared part by part: Makie compares two `RichText` values by
    # content only since 0.24.8, and by identity before.
    same_label(a::AbstractString, b::AbstractString) = a == b
    function same_label(a, b)
        a isa CairoMakie.Makie.RichText && b isa CairoMakie.Makie.RichText || return false
        return a.type === b.type && a.attributes == b.attributes &&
               length(a.children) == length(b.children) &&
               all(map(same_label, a.children, b.children))
    end
    positions, labels = WaitingTimes.power_of_ten_ticks(-1, 2)
    @test positions == [0.1, 1.0, 10.0, 100.0]
    @test labels isa Vector{CairoMakie.Makie.RichText} && length(labels) == 4
    @test all(map(same_label, labels,
        [rich("10", superscript("−1")), rich("1"),
            rich("10"), rich("10", superscript("2"))]))
    @test !same_label(labels[1], rich("10", "−1")) && !same_label(labels[1], "10⁻¹")
    @test same_label(only(WaitingTimes.power_of_ten_ticks(-12, -12)[2]),
        rich("10", superscript("−12")))
    @test_throws ArgumentError WaitingTimes.power_of_ten_ticks(2, 1)
    text_font = CairoMakie.Makie.to_font(
        CairoMakie.Makie.to_value(WaitingTimes.figure_theme().fonts.regular))
    has_glyph(c) = CairoMakie.Makie.FreeTypeAbstraction.glyph_index(text_font, c) != 0
    @test all(has_glyph, join(String.(WaitingTimes.power_of_ten_ticks(-9, 9)[2])))
    # the deprecated name keeps its labels as strings in Unicode superscript characters
    old_ticks, old_labels = @test_deprecated WaitingTimes.decade_ticks(-9, 9)
    @test old_ticks == 10.0 .^ (-9:9)
    @test old_labels == ["10⁻⁹", "10⁻⁸", "10⁻⁷", "10⁻⁶", "10⁻⁵", "10⁻⁴", "10⁻³", "10⁻²",
        "10⁻¹", "1", "10", "10²", "10³", "10⁴", "10⁵", "10⁶", "10⁷", "10⁸", "10⁹"]
    @test_throws ArgumentError with_logger(
        () -> WaitingTimes.decade_ticks(2, 1), NullLogger())
    # outline colour: same hue and opacity, value scaled by the factor (HSV from Colors)
    Colors = CairoMakie.Makie.Colors
    # the last two have no zero channel, so their saturation is below 1 and tested
    for (c, f) in (("#0072B2", 0.6), ("#E69F00", 0.6), ("#009E73", 0.4),
        ("#CC79A7", 0.6), ("#56B4E9", 0.5))
        base = CairoMakie.Makie.to_color(c)
        dark = WaitingTimes.stroke_color(c; factor = f)
        hb, hd = Colors.HSV(Colors.RGB(base)), Colors.HSV(Colors.RGB(dark))
        @test hd.h ≈ hb.h atol = 1e-3
        @test hd.s ≈ hb.s atol = 1e-5
        @test hd.v ≈ f * hb.v atol = 1e-5
    end
    @test WaitingTimes.stroke_color((:red, 0.5)).alpha ≈ 0.5
    @test WaitingTimes.stroke_color(:black) == CairoMakie.Makie.to_color(:black)
    @test_throws ArgumentError WaitingTimes.stroke_color(:red; factor = 0)
    @test_throws ArgumentError WaitingTimes.stroke_color(:red; factor = 1.5)
    @test WaitingTimes.stroke_color([:red, :blue]) ==
          [WaitingTimes.stroke_color(:red), WaitingTimes.stroke_color(:blue)]
    @test WaitingTimes.stroke_color(CairoMakie.Makie.Vec3f(1, 0, 0)) ==
          WaitingTimes.stroke_color(:red)
    @test_throws ArgumentError WaitingTimes.stroke_color(0.5)
    @test_throws ArgumentError WaitingTimes.stroke_color([0.5, 0.2])
    @test_throws ArgumentError WaitingTimes.stroke_color(nothing)
    # markers are outlined only on request; the caps of range bars, drawn by Makie as
    # markers, are not outlined in black
    CairoMakie.with_theme(WaitingTimes.figure_theme()) do
        f = CairoMakie.Figure()
        ax = CairoMakie.Axis(f[1, 1])
        sc = CairoMakie.scatter!(ax, [1.0], [1.0]; color = :red)
        @test CairoMakie.Makie.to_color(sc.strokecolor[]).alpha == 0
        @test sc.strokewidth[] == 1.5
        own = CairoMakie.scatter!(ax, [1.0], [1.0]; color = :red,
            strokecolor = WaitingTimes.stroke_color(:red))
        @test CairoMakie.Makie.to_color(own.strokecolor[]) ==
              WaitingTimes.stroke_color(:red)
        # recipes with markers: the scatter that draws them is outlined on request
        sl = CairoMakie.scatterlines!(ax, [1.0, 2.0], [1.0, 2.0]; strokecolor = :red)
        markers = only(filter(p -> p isa CairoMakie.Scatter, sl.plots))
        @test markers.strokewidth[] == 1.5
        @test CairoMakie.Makie.to_color(markers.strokecolor[]) ==
              CairoMakie.Makie.to_color(:red)
        st = CairoMakie.stem!(ax, [1.0], [1.0]; strokecolor = :red)
        @test st.strokewidth[] == 1.5
        rb = CairoMakie.rangebars!(ax, [1.0], [0.0], [2.0]; color = :red, whiskerwidth = 8)
        caps = only(filter(p -> p isa CairoMakie.Scatter, rb.plots))
        @test CairoMakie.Makie.to_color(caps.strokecolor[]).alpha == 0
    end
    fig = WaitingTimes.plot_series(s; quantity_label = "level", unit_label = "cm")
    @test fig isa CairoMakie.Figure
    fig2 = WaitingTimes.plot_distribution(d)
    @test fig2 isa CairoMakie.Figure
    # both panels are ticked at powers of ten with rich-text labels on both axes
    axes = filter(c -> c isa CairoMakie.Axis, fig2.content)
    @test length(axes) == 2
    @test all(
        ax -> ax.xticks[][2] isa Vector{CairoMakie.Makie.RichText} &&
              ax.yticks[][2] isa Vector{CairoMakie.Makie.RichText},
        axes)
    # the variables of the labels are italic: the formulas are LaTeX strings; the label
    # of the time axis is a plain string with the italic k of the math alphabet
    # (U+1D458) and the unit as it is given
    unit = String(d.time_unit)
    @test all(
        ax -> ax.xlabel[] isa String &&
              ax.xlabel[] == "Waiting time \U1d458 [$unit]", axes)
    @test [ax.ylabel[] for ax in axes] == ["\$P(\\tau = k)\$", "\$P(\\tau > k)\$"]
    @test all(ax -> ax.ylabel[] isa CairoMakie.Makie.LaTeXString, axes)
    # the text font of the theme holds that k
    @test CairoMakie.Makie.FreeTypeAbstraction.glyph_index(
        CairoMakie.Makie.MathTeXEngine.texfont(:text), '\U1d458') != 0
    # a unit of free text, which the streaming method takes, is printed and not parsed
    state = StreamingState{Int64, Int64}(threshold(1, 0))
    acc = DistributionAccumulator{Int64}()
    for (t, q) in enumerate([0, 1, 0, 2, 1, 3, 0, 1, 2, 4])
        WaitingTimes.update!(acc, state, t, q)
    end
    odd = WaitingTimes.plot_distribution(
        empirical_distribution(acc, state; time_unit = Symbol("m_{\\s")))
    @test first(filter(c -> c isa CairoMakie.Axis, odd.content)).xlabel[] ==
          "Waiting time \U1d458 [m_{\\s]"
    mktempdir() do dir
        path = joinpath(dir, "unit.png")
        WaitingTimes.save_figure(path, odd; sidecar = Dict("kind" => "distribution"))
        @test isfile(path)
    end
    # the annotation: three lines of the first panel, the threshold in math mode
    # (Makie holds the text of a plot as a vector of one string)
    lines = [only(p.text[])
             for p in axes[1].scene.plots if p isa CairoMakie.Makie.Text]
    # and the two counts grouped by thousands
    @test WaitingTimes.nsamples(d) == 4947 && d.n_right_censored == 31
    @test lines == ["\$\\delta = $(format_threshold(d.delta))\$",
        "\$4\\ 947\$ waiting times", "\$31\$ right-censored"]
    @test all(line -> line isa CairoMakie.Makie.LaTeXString, lines)
    mktempdir() do dir
        path = joinpath(dir, "figures", "series.png")
        WaitingTimes.save_figure(path, fig; sidecar = Dict("kind" => "series", "delta" => "1.00"))
        @test isfile(path) && isfile(path * ".toml")
        @test TOML.parsefile(path * ".toml")["delta"] == "1.00"
        pdf = joinpath(dir, "distribution.pdf")
        WaitingTimes.save_figure(pdf, fig2; sidecar = Dict("kind" => "distribution"))
        @test isfile(pdf)
    end
    # one distinct waiting time: the survival function vanishes on the whole support
    s1 = QuantizedSeries(collect(1.0:10.0), 0)
    single = empirical_distribution(waiting_times(s1, 0), threshold(0, s1), s1)
    fig3 = WaitingTimes.plot_distribution(single)
    @test fig3 isa CairoMakie.Figure
    mktempdir() do dir
        path = joinpath(dir, "single.png")
        WaitingTimes.save_figure(path, fig3; sidecar = Dict("kind" => "distribution"))
        @test isfile(path)
    end
    empty = empirical_distribution(zeros(Int64, length(s)), δ, s)
    @test_throws ArgumentError WaitingTimes.plot_distribution(empty)
end

@testset "Value type follows the largest configured threshold" begin
    mktempdir() do dir
        write(joinpath(dir, "series.csv"), "value\n-10.0\n10.0\n-9.5\n6.0\n5.0\n")
        function config(values)
            path = joinpath(dir, "c.toml")
            write(path,
                "[input]\npath = \"series.csv\"\nvalue_column = \"value\"\n" *
                "[quantization]\ndigits = 8\n" *
                "[thresholds]\nmode = \"explicit\"\nvalues = $values\n")
            return path
        end
        small = prepare(load_settings(config("[0.5]"))).series
        @test eltype(small.values) == Int32
        @test_throws OverflowError waiting_times(small, 15.0, NaiveSearch())
        large = prepare(load_settings(config("[0.5, 15.0]"))).series
        @test eltype(large.values) == Int64
        # from -10 the level 5 is reached one sample later, from -9.5 the level 5.5 likewise
        @test waiting_times(large, 15.0, NaiveSearch()) == [1, 0, 1, 0, 0]
        # a collection extended past the Int32 headroom loads a series that admits
        # every one of its thresholds
        output = "[algorithm]\nreference_checks = 0\n[output]\nroot = \"out\"\n"
        # the series of each session, from the configuration the session ran with: the
        # record names the input by its path from the output root
        first_series = prepare(load_settings(config("[0.5]\n" * output))).series
        first_session = generate(load_settings(config("[0.5]\n" * output)))
        loaded = WaitingTimes.Storage.load_series(load_collection(first_session.dir))
        @test eltype(loaded.values) == Int32
        @test loaded == first_series && loaded.record == first_series.record
        extended = generate(load_settings(config("[0.5, 15.0]\n" * output)))
        @test extended.id == first_session.id && extended.computed == ["15.00000000"]
        loaded = WaitingTimes.Storage.load_series(load_collection(extended.dir))
        @test eltype(loaded.values) == Int64
        # equal by value to the series of both sessions; the stored record is that of
        # the first, whose quantize step states the narrow value type
        second_series = prepare(load_settings(config("[0.5, 15.0]\n" * output))).series
        @test eltype(first_series.values) == Int32 && eltype(second_series.values) == Int64
        @test loaded == first_series && loaded == second_series &&
              first_series == second_series
        @test loaded.record == first_series.record && loaded.record != second_series.record
        quantize_step(s) = only(st for st in s.record.steps if st.op === :quantize)
        @test quantize_step(loaded).parameters["narrow"] == true &&
              quantize_step(second_series).parameters["narrow"] == false
        @test waiting_times(loaded, "15.00000000", NaiveSearch()) == [1, 0, 1, 0, 0]
    end
end

@testset "Time format in the series identity" begin
    mktempdir() do dir
        write(joinpath(dir, "series.csv"),
            "time,value\n2020-01-01T00:00:00,1.0\n2020-01-01T01:00:00,2.0\n" *
            "2020-01-01T02:00:00,1.5\n2020-01-01T03:00:00,3.0\n")
        function config(name, format_line)
            path = joinpath(dir, name * ".toml")
            write(path,
                "[input]\npath = \"series.csv\"\nvalue_column = \"value\"\n" *
                "time_column = \"time\"\ntime_unit = \"hour\"\n$format_line" *
                "[quantization]\ndigits = 1\n" *
                "[thresholds]\nmode = \"explicit\"\nvalues = [0.5]\n")
            return path
        end
        iso = prepare(load_settings(config("iso", "")))
        formatted = prepare(load_settings(config("formatted",
            "time_format = \"yyyy-mm-ddTHH:MM:SS\"\n")))
        # the same time axis, recorded as obtained from another rule
        @test formatted.series.times == iso.series.times ==
              [0, 1, 2, 3] .+ iso.series.times[1]
        @test iso.series_identity["time_format"] == ""
        @test formatted.series_identity["time_format"] == "yyyy-mm-ddTHH:MM:SS"
        @test formatted.series_id != iso.series_id
        @test formatted.dataset_id == iso.dataset_id
    end
    # the identity fields of the quickstart dataset, as the Provenance page lists them
    quick = prepare(load_settings(joinpath(CONFIGS, "quickstart.toml")))
    @test toml_ready(quick.dataset_identity) ==
          Dict{String, Any}(   # sha256sum of test/fixtures/fiatEURUSD.dat
        "sha256" => "f4238c5d29f2867ba536ab51db8360f7a1e4561e87e3ffb16202418efcabfcac",
        "value_column" => "Data", "time_column" => "", "format" => "dat",
        "delimiter" => "", "header" => true)
    # the canonical identities of the quickstart dataset, series and collection,
    # written out by hand from configs/quickstart.toml and the defaults; the
    # identifiers are the first eight digits of `printf '<text>' | sha256sum` of these
    # texts
    @test canonical_toml(quick.dataset_identity) ==
          """
          delimiter = ""
          format = "dat"
          header = true
          sha256 = "f4238c5d29f2867ba536ab51db8360f7a1e4561e87e3ffb16202418efcabfcac"
          time_column = ""
          value_column = "Data"
          """
    @test canonical_toml(quick.series_identity) ==
          """
          dataset = "dataset-eur_usd-closing_rate-a2656cab"
          declared_gaps_sha256 = ""
          digits = 4
          epoch_unit = "second"
          gap_cadence = 1
          gap_detect = "cadence"
          missing_policy = "drop"
          steps = []
          tie_policy = "error"
          time_axis = "elapsed"
          time_format = ""
          time_unit = "sample"
          """
    @test quick.dataset_id == "dataset-eur_usd-closing_rate-a2656cab"
    @test quick.series_id == "series-eur_usd-closing_rate-3f06e7bc"
    @test canonical_toml(WaitingTimes.Orchestrator.collection_identity(quick,
        load_settings(joinpath(CONFIGS, "quickstart.toml")))) ==
          """
          mode = "elapsed"
          series = "series-eur_usd-closing_rate-3f06e7bc"
          """
    mktempdir() do dir
        handle = generate(load_settings(joinpath(CONFIGS, "quickstart.toml");
            output_dir = dir))
        @test handle.id == "collection-eur_usd-closing_rate-9cbbc32c"
    end
end

@testset "Step defaults in the series identity" begin
    mktempdir() do dir
        file = joinpath(dir, "x.csv")
        write(file,
            "value\n" *
            join(
                string.(round.(cumsum(randn(StableRNG(11), 400)) .+ 50;
                    digits = 2)), "\n") * "\n")
        function config(name, steps)
            path = joinpath(dir, name * ".toml")
            open(path, "w") do io
                TOML.print(io,
                    Dict{String, Any}(
                        "input" => Dict{String, Any}("path" => "x.csv",
                            "value_column" => "value"),
                        "preprocessing" => Dict{String, Any}("steps" => steps),
                        "quantization" => Dict{String, Any}("digits" => 2),
                        "thresholds" => Dict{String, Any}("mode" => "explicit",
                            "values" => [0.5])))
            end
            return prepare(load_settings(path))
        end
        sigma = Dict{String, Any}("op" => "clip_sigma", "k" => 2)
        implicit = config("implicit", [sigma])
        explicit = config("explicit",
            [merge(sigma, Dict{String, Any}("center" => "mean", "scale" => "std",
                "splice" => false))])
        ignored = (@test_logs (:warn, r"unknown preprocessing step key") match_mode=:any config(
            "ignored", [merge(sigma, Dict{String, Any}("centre" => "median"))]))
        other = config("other", [merge(sigma, Dict{String, Any}("scale" => "mad"))])
        # with or without its defaults, or with a key the operation ignores, a step
        # names the series it gives; another value names another series
        @test implicit.series_id == explicit.series_id == ignored.series_id
        @test implicit.series.values == explicit.series.values == ignored.series.values
        @test other.series_id != implicit.series_id
        @test only(implicit.series_identity["steps"]) ==
              Dict{String, Any}("op" => "clip_sigma", "k" => 2, "center" => "mean",
            "scale" => "std", "splice" => false)
    end
    @test_throws ArgumentError WaitingTimes.Config.resolved_step(Dict("op" => "nope"))
    @test_throws ArgumentError WaitingTimes.Config.resolved_step(Dict("k" => 2))
    @test_throws ArgumentError WaitingTimes.Config.resolved_step(Dict("op" => 1))
    # the defaults a resolved step writes out are the ones the step is applied with
    rs = RawSeries(Union{Missing, Float64}[1.0, 5.0, 2.0, 40.0, 3.0, 2.5, 4.0, 0.5, 6.0],
        collect(Int64, 1:9), :sample, nothing, PreparationRecord("steps"))
    for (name, op) in WaitingTimes.Config.PREPROCESSING_OPS
        step = Dict{String, Any}("op" => name)
        name == "exclude_intervals" && (step["intervals"] = [[2, 3]])
        name == "round" && (step["digits"] = 1)
        name == "trailing_mean_fluctuations" && (step["window"] = 3)
        name == "detrend_moving_average" && (step["window"] = 3)
        name == "clip_quantile" && (step["q"] = 0.2)
        name == "clip_extremes" && (step["digits"] = 0)
        name == "collapse_ties" && (step["policy"] = "first")
        resolved = WaitingTimes.Config.resolved_step(step)
        @test Set(keys(resolved)) ⊆ Set([op.keys; "op"])
        @test isequal(apply_steps(rs, [step]).values, apply_steps(rs, [resolved]).values)
    end
end

@testset "Session identifier already taken" begin
    free_session_id = WaitingTimes.Orchestrator.free_session_id
    mktempdir() do dir
        mkpath(joinpath(dir, "sessions"))
        id = "20260101T000000_0123456789ab"
        @test free_session_id(dir, id) == id
        touch(joinpath(dir, "sessions", id * ".toml"))
        @test free_session_id(dir, id) == id * "-2"
        # the configuration snapshot of a session that wrote no record reserves it too
        touch(joinpath(dir, "sessions", id * "-2.config.toml"))
        @test free_session_id(dir, id) == id * "-3"
    end
end

# Test kernels: one that fails after `after` thresholds, as an interrupted run
# does, and one whose results are wrong everywhere.
struct FailingSearch <: WaitingTimes.AbstractSearch
    after::Int
end
const FAILING_CALLS = Ref(0)
WaitingTimes.workspace(::FailingSearch, ::QuantizedSeries) = nothing
WaitingTimes.workspace_bytes(::FailingSearch, ::QuantizedSeries) = 0
function WaitingTimes.waiting_times!(τ::AbstractVector, s::QuantizedSeries, δ::Threshold,
        alg::FailingSearch; workspace = nothing)
    FAILING_CALLS[] += 1
    FAILING_CALLS[] == alg.after + 1 && throw(ErrorException("simulated interruption"))
    return waiting_times!(τ, s, δ, NaiveSearch())
end

# fails at its second threshold after putting a directory where the index is written
struct IndexBlockingSearch <: WaitingTimes.AbstractSearch
    root::String
end
WaitingTimes.workspace(::IndexBlockingSearch, ::QuantizedSeries) = nothing
WaitingTimes.workspace_bytes(::IndexBlockingSearch, ::QuantizedSeries) = 0
function WaitingTimes.waiting_times!(τ::AbstractVector, s::QuantizedSeries, δ::Threshold,
        alg::IndexBlockingSearch; workspace = nothing)
    FAILING_CALLS[] += 1
    if FAILING_CALLS[] == 2
        cdir = only(filter(isdir, readdir(alg.root; join = true)))
        mkdir(joinpath(cdir, "index.toml.tmp"))
        throw(ErrorException("simulated interruption"))
    end
    return waiting_times!(τ, s, δ, NaiveSearch())
end

# puts a directory where the censoring file of threshold `key` is written
struct CensoringBlockingSearch <: WaitingTimes.AbstractSearch
    root::String
    key::String
end
WaitingTimes.workspace(::CensoringBlockingSearch, ::QuantizedSeries) = nothing
WaitingTimes.workspace_bytes(::CensoringBlockingSearch, ::QuantizedSeries) = 0
function WaitingTimes.waiting_times!(τ::AbstractVector, s::QuantizedSeries, δ::Threshold,
        alg::CensoringBlockingSearch; workspace = nothing)
    if format_threshold(δ) == alg.key
        path = joinpath(alg.root, "censoring", "delta=" * alg.key * ".csv")
        rm(path; force = true)
        mkdir(path)
    end
    return waiting_times!(τ, s, δ, NaiveSearch())
end

# records the threshold and session of every entry of the index files on disk when it
# is called for threshold `key`
struct IndexProbeSearch <: WaitingTimes.AbstractSearch
    root::String
    key::String
    seen::Vector{Any}
end
WaitingTimes.workspace(::IndexProbeSearch, ::QuantizedSeries) = nothing
WaitingTimes.workspace_bytes(::IndexProbeSearch, ::QuantizedSeries) = 0
function WaitingTimes.waiting_times!(τ::AbstractVector, s::QuantizedSeries, δ::Threshold,
        alg::IndexProbeSearch; workspace = nothing)
    format_threshold(δ) == alg.key &&
        append!(alg.seen, [(e["delta"], e["session"]) for e in read_index(alg.root)])
    return waiting_times!(τ, s, δ, NaiveSearch())
end

# the reference kernel's result with one index off at the threshold of grid integer `d`
struct WrongAtSearch <: WaitingTimes.AbstractSearch
    d::Int64
end
WaitingTimes.workspace(::WrongAtSearch, ::QuantizedSeries) = nothing
WaitingTimes.workspace_bytes(::WrongAtSearch, ::QuantizedSeries) = 0
function WaitingTimes.waiting_times!(τ::AbstractVector, s::QuantizedSeries, δ::Threshold,
        alg::WrongAtSearch; workspace = nothing)
    waiting_times!(τ, s, δ, NaiveSearch())
    δ.d == alg.d && (τ[1] += 1)
    return τ
end

struct WrongSearch <: WaitingTimes.AbstractSearch end
WaitingTimes.workspace(::WrongSearch, ::QuantizedSeries) = nothing
WaitingTimes.workspace_bytes(::WrongSearch, ::QuantizedSeries) = 0
function WaitingTimes.waiting_times!(τ::AbstractVector, s::QuantizedSeries, δ::Threshold,
        ::WrongSearch; workspace = nothing)
    return fill!(τ, zero(eltype(τ)))
end

"quickstart configuration in `dir` with explicit thresholds, reference checks and limits"
function quickstart_variant(dir, name; values = [0.0005, 0.001, 0.0015, 0.002],
        reference_checks = 0, limits = Dict{String, Any}(), checkpoint_seconds = 0.0)
    isdir(joinpath(dir, "datasets")) ||
        cp(joinpath(CONFIGS, "datasets"), joinpath(dir, "datasets"))
    base = TOML.parsefile(joinpath(CONFIGS, "quickstart.toml"))
    base["input"]["path"] = load_settings(joinpath(CONFIGS, "quickstart.toml")).input_path
    base["thresholds"] = Dict{String, Any}("mode" => "explicit", "values" => values)
    base["algorithm"]["reference_checks"] = reference_checks
    merge!(base["limits"], limits)
    base["run"]["checkpoint_seconds"] = checkpoint_seconds   # 0: after every chunk
    base["output"]["root"] = joinpath(dir, "collections")
    path = joinpath(dir, name * ".toml")
    open(io -> TOML.print(io, base), path, "w")
    return path
end

"the only collection directory under `dir`/collections"
function only_collection(dir)
    only(filter(isdir, readdir(joinpath(dir, "collections"); join = true)))
end

@testset "Resumable generation and reference comparison" begin
    @testset "Interrupted run and resume" begin
        mktempdir() do dir
            settings = load_settings(quickstart_variant(dir, "four"))
            FAILING_CALLS[] = 0
            @test_throws ErrorException generate(settings; kernel = FailingSearch(2))
            cdir = only_collection(dir)
            index = read_index(cdir)
            @test [e["delta"] for e in index] == ["0.0005", "0.0010"]
            @test all(e -> isfile(joinpath(cdir, e["file"])), index)
            records = filter(
                f -> endswith(f, ".toml") && !endswith(f, ".config.toml") &&
                     !endswith(f, ".manifest.toml"),
                readdir(joinpath(cdir, "sessions")))
            interrupted = TOML.parsefile(joinpath(cdir, "sessions", only(records)))
            @test interrupted["status"] == "running"
            @test load_collection(cdir).id == basename(cdir)   # loadable while interrupted
            handle = generate(settings)
            @test handle.id == basename(cdir) && length(handle.computed) == 2 &&
                  length(handle.skipped) == 2
            @test handle.session != interrupted["id"]
            @test TOML.parsefile(joinpath(cdir, "sessions",
                interrupted["id"] * ".toml"))["status"] == "running"
            index = read_index(cdir)
            @test length(index) == 4
            @test all(e -> e["session"] == interrupted["id"], index[1:2])
            session = TOML.parsefile(joinpath(cdir, "sessions", handle.session * ".toml"))
            @test session["status"] == "completed"
            @test length(thresholds(load_collection(cdir))) == 4
        end
    end

    @testset "Interruption between checkpoints, files outside the index" begin
        mktempdir() do dir
            settings = load_settings(
                quickstart_variant(dir, "sparse"; checkpoint_seconds = 1_000.0))
            FAILING_CALLS[] = 0
            @test_throws ErrorException generate(settings; kernel = FailingSearch(2))
            cdir = only_collection(dir)
            # no checkpoint was due: the index is written as the session stops
            @test [e["delta"] for e in read_index(cdir)] == ["0.0005", "0.0010"]
            # a partition file the index does not list, as a killed process leaves it,
            # is backed up by the session that computes its threshold
            orphan = joinpath(cdir, "distributions", "delta=0.0015.csv")
            write(orphan, "left by a killed session\n")
            handle = generate(settings)
            @test handle.computed == ["0.0015", "0.0020"] && length(handle.skipped) == 2
            partitions = readdir(joinpath(cdir, "distributions"))
            @test filter(contains("#"), partitions) == ["delta=0.0015#1.csv"]
            @test read(joinpath(cdir, "distributions", "delta=0.0015#1.csv"), String) ==
                  "left by a killed session\n"
            c = load_collection(cdir)
            series = load_series(c)
            δ = Threshold(15, 4)
            @test distribution(c, δ) ==
                  empirical_distribution(waiting_times(series, δ, NaiveSearch()), δ, series)
            # the interrupted session has its record, the completed one is in the metadata
            @test length(c.metadata["sessions"]) == 1
        end
    end

    @testset "An index that cannot be written does not hide the interruption" begin
        mktempdir() do dir
            settings = load_settings(
                quickstart_variant(dir, "blocked"; checkpoint_seconds = 1_000.0))
            FAILING_CALLS[] = 0
            err = try
                generate(settings;
                    kernel = IndexBlockingSearch(joinpath(dir, "collections")))
                nothing
            catch e
                e
            end
            @test err isa ErrorException && err.msg == "simulated interruption"
            cdir = only_collection(dir)
            @test occursin("index files not written", read(joinpath(cdir, "run.log"), String))
            rm(joinpath(cdir, "index.toml.tmp"))
            @test length(generate(settings).computed) == 4
        end
    end

    @testset "Thresholds rewritten under overwrite leave the index first" begin
        mktempdir() do dir
            settings = load_settings(quickstart_variant(dir, "first"))
            generate(settings)
            cdir = only_collection(dir)
            raw = TOML.parsefile(joinpath(dir, "first.toml"))
            raw["output"]["overwrite"] = true
            again = joinpath(dir, "again.toml")
            open(io -> TOML.print(io, raw), again, "w")
            rewrite = load_settings(again)
            # the index files on disk while 0.0015 is computed, as a killed process
            # would leave them: the thresholds written again, none still to be written
            probe = IndexProbeSearch(cdir, "0.0015", Any[])
            handle = generate(rewrite; kernel = probe)
            @test probe.seen == [("0.0005", handle.session), ("0.0010", handle.session)]
            # the censoring file of 0.0010 cannot be written once its partition has been
            # backed up and written again
            err = try
                generate(rewrite; kernel = CensoringBlockingSearch(cdir, "0.0010"))
                nothing
            catch e
                e
            end
            @test err isa Union{Base.IOError, SystemError}
            index = read_index(cdir)
            @test [e["delta"] for e in index] == ["0.0005"]
            # the entry is that of the failed session, still at status = "running"
            records = [TOML.parsefile(joinpath(cdir, "sessions", f))
                       for f in readdir(joinpath(cdir, "sessions"))
                       if endswith(f, ".toml") && count('.', f) == 1]
            failed = only(r["id"] for r in records if r["status"] == "running")
            @test only(index)["session"] == failed
            sha(file) = WaitingTimes.Provenance.file_sha256(joinpath(cdir, file))
            consistent(index) = all(
                e -> sha(e["file"]) == e["sha256"] &&
                     sha(e["censoring_file"]) == e["censoring_sha256"],
                index)
            @test consistent(index)
            rm(joinpath(cdir, "censoring", "delta=0.0010.csv"))
            @test generate(settings).computed == ["0.0010", "0.0015", "0.0020"]

            # the Fenwick sweep writes the four thresholds of one batch: the error at
            # 0.0010 leaves 0.0005, written in the same batch, as the only entry
            blocked = joinpath(cdir, "censoring", "delta=0.0010.csv")
            rm(blocked)
            mkdir(blocked)
            @test_throws Union{Base.IOError, SystemError} generate(rewrite;
                kernel = FenwickSweep())
            index = read_index(cdir)
            @test [e["delta"] for e in index] == ["0.0005"] && consistent(index)
            rm(joinpath(cdir, "censoring", "delta=0.0010.csv"))
            @test generate(settings).computed == ["0.0010", "0.0015", "0.0020"]

            # an early reference check that fails leaves the index as it was
            before = [(e["delta"], e["session"], e["sha256"]) for e in read_index(cdir)]
            raw["algorithm"]["reference_checks"] = 1
            checked = joinpath(dir, "checked.toml")
            open(io -> TOML.print(io, raw), checked, "w")
            @test_throws ErrorException generate(load_settings(checked);
                kernel = WrongSearch())
            @test [(e["delta"], e["session"], e["sha256"]) for e in read_index(cdir)] ==
                  before
        end
    end

    @testset "A collection is not extended by another series" begin
        mktempdir() do dir
            file = joinpath(dir, "x.csv")
            write(file, "1.0\n2.0\n3.0\n4.0\n")
            function config(name, header, values)
                path = joinpath(dir, name * ".toml")
                open(path, "w") do io
                    TOML.print(io,
                        Dict{String, Any}(
                            "input" => Dict{String, Any}("path" => "x.csv",
                                "format" => "csv", "value_column" => 1, "header" =>
                                    header),
                            "quantization" => Dict{String, Any}("digits" => 1),
                            "thresholds" => Dict{String, Any}("mode" => "explicit",
                                "values" => values),
                            "algorithm" => Dict{String, Any}("reference_checks" => 0),
                            "output" => Dict{String, Any}("root" => "collections",
                                "format" => "csv")))
                end
                return path
            end
            # header = true takes the first row for the column name: another series,
            # and the reader options are part of the identity
            whole = load_settings(config("whole", false, [0.5]))
            short = load_settings(config("short", true, [0.5, 1.0]))
            @test length(prepare(whole).series) == 4 && length(prepare(short).series) == 3
            @test prepare(whole).dataset_id != prepare(short).dataset_id
            @test prepare(whole).series_id != prepare(short).series_id
            first_run = generate(whole)
            # a stored series that differs from the one prepared, as another version of
            # the preprocessing code would have written it under the same identifier
            series_file = joinpath(first_run.dir, "series.csv")
            table = CSV.read(series_file, DataFrame)
            table.values[end] += 1
            CSV.write(series_file, table)
            stored = read(series_file)
            wider = load_settings(config("wider", false, [0.5, 1.0]))
            err = try
                generate(wider)
                nothing
            catch e
                e
            end
            @test err isa ArgumentError && occursin("differs from the one stored", err.msg)
            @test [e["delta"] for e in read_index(first_run.dir)] == ["0.5"]
            # the refused session leaves no configuration of its own in the collection
            sessions = readdir(joinpath(first_run.dir, "sessions"))
            @test count(endswith(".config.toml"), sessions) == 1
            # without series.toml the stored series still guards the distributions
            rm(joinpath(first_run.dir, "series.toml"))
            @test_throws ArgumentError generate(wider)
            @test read(series_file) == stored
            # the stored series restored, the collection is extended as before
            table.values[end] -= 1
            CSV.write(series_file, table)
            extended = generate(wider)
            @test extended.id == first_run.id && extended.computed == ["1.0"]
            # the record names the input relative to the output root, with its size
            record = load_collection(first_run.dir).metadata["series"]["record"]
            @test record["source"] == "../x.csv"
            @test joinpath(dirname(first_run.dir), record["source"]) |> normpath ==
                  normpath(file)
            @test record["steps"][1]["summary"]["bytes"] == filesize(file)
            # an output root that shares only the filesystem root with the input: the
            # relative path would spell out the absolute one, so the file name alone
            elsewhere = load_settings(joinpath(dir, "wider.toml");
                output_dir = "/nonexistent-root/out")
            @test prepare(elsewhere).series.record.source == "x.csv"
        end
    end

    @testset "Older provenance schema is not extended" begin
        mktempdir() do dir
            settings = load_settings(quickstart_variant(dir, "older"; values = [
                0.0005, 0.001]))
            handle = generate(settings)
            cdir = handle.dir
            meta_path = joinpath(cdir, "metadata.toml")
            @test TOML.parsefile(meta_path)["schema"] == "waitingtimes-provenance/7"
            write(meta_path,
                replace(read(meta_path, String),
                    "waitingtimes-provenance/7" => "waitingtimes-provenance/6"))
            listing(root) = sort!([relpath(joinpath(r, f), root)
                                   for (r, ds, fs) in walkdir(root) for f in vcat(ds, fs)])
            # nothing in the directory changes, the log included; a directory without
            # sessions/ (as a schema-2 collection) does not gain one
            rm(joinpath(cdir, "sessions"); recursive = true)
            before = listing(cdir)
            stamp = mtime(joinpath(cdir, "index.toml"))
            log_size = filesize(joinpath(cdir, "run.log"))
            @test_throws ArgumentError generate(settings)
            @test listing(cdir) == before && !isdir(joinpath(cdir, "sessions"))
            @test mtime(joinpath(cdir, "index.toml")) == stamp
            @test filesize(joinpath(cdir, "run.log")) == log_size
            @test load_collection(cdir).id == handle.id
            # a newer schema is refused alike, the message naming both schemas
            write(meta_path,
                replace(read(meta_path, String),
                    "waitingtimes-provenance/6" => "waitingtimes-provenance/8"))
            err = try
                generate(settings)
                nothing
            catch e
                e
            end
            @test err isa ArgumentError && occursin("provenance/8", err.msg) &&
                  occursin("provenance/7", err.msg)
        end
    end

    @testset "Censoring histogram follows the mode of the collection" begin
        mktempdir() do dir
            # sample index, gap [3, 5) after the second observation, Δ = 1
            write(joinpath(dir, "x.csv"),
                "value,label\n0.0,a\n0.0,b\n,c\n,d\n0.0,e\n1.0,f\n0.0,g\n0.0,h\n")
            function config(mode)
                path = joinpath(dir, "$mode.toml")
                open(path, "w") do io
                    TOML.print(io,
                        Dict{String, Any}(
                            "input" => Dict{String, Any}("path" => "x.csv",
                                "format" => "csv", "value_column" => "value"),
                            "gaps" => Dict{String, Any}("mode" => String(mode)),
                            "quantization" => Dict{String, Any}("digits" => 1),
                            "thresholds" => Dict{String, Any}("mode" => "explicit",
                                "values" => [0.5, 2.0]),
                            "algorithm" => Dict{String, Any}("reference_checks" => 0),
                            "output" => Dict{String, Any}("root" => "collections_$mode",
                                "format" => "csv", "store_waiting_times" => true)))
                end
                return path
            end
            elapsed = load_settings(config(:elapsed))
            times = prepare(elapsed).series.times
            @test times == [1, 2, 5, 6, 7, 8] && prepare(elapsed).series.gaps == [(3, 5)]
            c = load_collection(generate(elapsed).dir)
            @test c.metadata["schema"] == "waitingtimes-provenance/7" && c.mode === :elapsed
            # at δ = 2 no index has a passage; every wait exceeds t_N - t_n, gaps or not
            ch = WaitingTimes.censoring_histogram(c, "2.0")
            @test ch.lower == sort(last(times) .- times[1:(end - 1)]) == [1, 2, 3, 6, 7]
            @test ch.count == [1, 1, 1, 1, 1]
            # at δ = 0.5 the indices before the passage are resolved, the two after it
            # have no gap behind them
            @test WaitingTimes.censoring_histogram(c, "0.5") ==
                  (lower = [1, 2], count = [1, 1])

            exact = load_collection(generate(load_settings(config(:exact))).dir)
            @test exact.mode === :exact
            # detected gap [3, 5): the stretch before it ends at t = 2, the last
            # observation, as the bound of classify; at δ = 2
            # every index is right-censored
            ch = WaitingTimes.censoring_histogram(exact, "2.0")
            @test ch.lower == [0, 1, 2, 3] && ch.count == [1, 2, 1, 1]
            # at δ = 0.5 waits 5 and 4 cross the gap (bounds 1, 0), the wait at t = 5 is
            # exact, t = 6 and 7 have no passage (bounds 2, 1): the :exact histogram
            # holds the gap-crossing and the right-censored indices
            @test WaitingTimes.censoring_histogram(exact, "0.5") ==
                  (lower = [0, 1, 2], count = [1, 2, 1])
            # the dense files carry the bounds of classify in both modes
            for coll in (c, exact)
                for (δ, lower) in (("0.5", [1, 0, 1, 2, 1, 0]), ("2.0", [1, 0, 3, 2, 1, 0]))
                    table = WaitingTimes.Storage.read_waiting_times(
                        joinpath(coll.dir, "waiting_times", "delta=$δ.csv"))
                    @test table.lower == lower
                end
            end
        end
    end

    @testset "Censoring at a declared gap that starts after the last observation" begin
        mktempdir() do dir
            # times 0 1 2 10 11, the closure [6, 10) declared, no detection: the stretch
            # observed before it ends at 5, the last observation is at 2
            write(joinpath(dir, "x.csv"), "t,value\n0,0\n1,0\n2,0\n10,5\n11,5\n")
            open(
                io -> TOML.print(io,
                    Dict("kind" => "declared", "source" => "schedule",
                        "intervals" => [[6, 10]])),
                joinpath(dir, "gaps.toml"),
                "w")
            open(joinpath(dir, "late.toml"), "w") do io
                TOML.print(io,
                    Dict{String, Any}(
                        "input" => Dict{String, Any}("path" => "x.csv", "format" => "csv",
                            "value_column" => "value", "time_column" => "t",
                            "time_unit" => "second", "epoch_unit" => "second"),
                        "gaps" => Dict{String, Any}("declared" => "gaps.toml",
                            "detect" => "none", "mode" => "exact"),
                        "quantization" => Dict{String, Any}("digits" => 0),
                        "thresholds" => Dict{String, Any}("mode" => "explicit",
                            "values" => [5.0]),
                        "algorithm" => Dict{String, Any}("reference_checks" => 0),
                        "output" => Dict{String, Any}("root" => "collections",
                            "format" => "csv", "store_waiting_times" => true)))
            end
            c = load_collection(generate(load_settings(joinpath(dir, "late.toml"))).dir)
            @test load_series(c).gaps == [(6, 10)]
            # waits 10, 9, 8 cross the closure (censored at 5, 4, 3), t = 10 has no
            # passage (censored at 11 - 10 = 1)
            @test WaitingTimes.censoring_histogram(c, "5") ==
                  (lower = [1, 3, 4, 5], count = [1, 1, 1, 1])
            table = WaitingTimes.Storage.read_waiting_times(
                joinpath(c.dir, "waiting_times", "delta=5.csv"))
            # the dense bounds are those of classify, to the end of the same stretch
            @test table.lower == [5, 4, 3, 1, 0]
        end
    end

    @testset "Legacy export: the names and bytes of the 2024 files" begin
        mktempdir() do dir
            handle = run_pipeline(
                quickstart_variant(dir, "legacy"; values = [0.0005, 0.005, 0.05, 0.5]))
            paths = export_legacy(load_collection(handle.dir), joinpath(dir, "out");
                slug = "ftEURUSD_clsng_raw")
            legacy = joinpath(FIXTURES, "legacy")
            @test sort(basename.(paths)) == sort(readdir(legacy))
            @test all(p -> read(p) == read(joinpath(legacy, basename(p))), paths)
        end
    end

    @testset "Early reference check" begin
        mktempdir() do dir
            settings = load_settings(quickstart_variant(dir, "wrong"; reference_checks = 1))
            @test_throws ErrorException generate(settings; kernel = WrongSearch())
            partitions = joinpath(only_collection(dir), "distributions")
            @test !isdir(partitions) || isempty(readdir(partitions))
        end
        # the largest threshold beyond the work bound, a smaller one within it: the
        # bisection takes the largest that fits, and the scan work grows with the threshold
        mktempdir() do dir
            series = prepare(load_settings(quickstart_variant(dir, "probe"))).series
            works = [WT.scan_work(waiting_times(series, Threshold(k, 4), NaiveSearch()),
                         series) for k in (5, 10, 15, 20)]
            @test issorted(works) && works[2] < works[3]
            handle = run_pipeline(quickstart_variant(dir, "bounded"; reference_checks = 1,
                limits = Dict{String, Any}(
                    "max_reference_work" => (works[2] + works[3]) / 2)))
            early, late = handle.reference_checks
            @test early["early"] == true && early["delta"] == "0.0010" && early["equal"]
            @test late["delta"] == "0.0020" && late["skipped"]
        end
        # a disagreement after the last threshold removes the session's thresholds from
        # the index, so the next session computes them with its own kernel
        mktempdir() do dir
            settings = load_settings(quickstart_variant(dir, "late";
                values = [0.0005, 0.001], reference_checks = 2))
            err = try
                generate(settings; kernel = WrongAtSearch(5))
                nothing
            catch e
                e
            end
            @test err isa ErrorException && occursin("0.0005", err.msg)
            cdir = only_collection(dir)
            @test isempty(read_index(cdir))
            handle = generate(settings)
            @test sort(handle.computed) == ["0.0005", "0.0010"]
            c = load_collection(cdir)
            series = load_series(c)
            δ = Threshold(5, 4)
            @test distribution(c, δ) ==
                  empirical_distribution(waiting_times(series, δ, NaiveSearch()), δ, series)
        end
    end

    @testset "Memory accounting" begin
        s = QuantizedSeries(rounded_walk(StableRNG(3), 2_000), 2)
        Tv, Tt = eltype(s.values), eltype(s.times)
        for alg in (NaiveSearch(), GuardedSearch(), SegmentTreeSearch(), FenwickSweep(),
            StreamingSearch(), DeviceSearch())
            bytes = estimate_memory_bytes(s, alg)
            @test bytes >=
                  WaitingTimes.workspace_bytes(alg, s) +
                  length(s) * (sizeof(Tv) + 2 * sizeof(Tt))
            @test estimate_memory_bytes(s, alg; store_waiting_times = true) > bytes
        end
        let settings = load_settings(joinpath(CONFIGS, "quickstart.toml")),
            budget = WaitingTimes.Orchestrator.memory_budget

            @test budget(settings, s, NaiveSearch(), nothing; held_bytes = 10^6).bytes ==
                  budget(settings, s, NaiveSearch(), nothing).bytes + 10^6
            @test budget(settings, s, FenwickSweep(), GuardedSearch()).bytes ==
                  budget(settings, s, FenwickSweep(), nothing).bytes +
                  WaitingTimes.workspace_bytes(GuardedSearch(), s)
            # a device kernel on a GPU (any backend but the CPU of KernelAbstractions)
            # holds its workspace in device memory, outside the host estimate
            gpu = DeviceSearch(:gpu_stand_in)
            @test budget(settings, s, gpu, nothing).bytes ==
                  budget(settings, s, NaiveSearch(), nothing).bytes -
                  WaitingTimes.workspace_bytes(NaiveSearch(), s)
            @test budget(settings, s, NaiveSearch(), gpu).bytes ==
                  budget(settings, s, NaiveSearch(), nothing).bytes
        end
        # each gap interval costs its two times in the series and its start in
        # `classify` (8 bytes)
        plain = QuantizedSeries([1.0, 2.0, 3.0], 0)
        gapped = QuantizedSeries(Union{Missing, Float64}[1.0, missing, 2.0, missing, 3.0], 0)
        @test length(gapped) == length(plain) && length(gapped.gaps) == 2
        @test estimate_memory_bytes(gapped, NaiveSearch()) -
              estimate_memory_bytes(plain, NaiveSearch()) ==
              length(gapped.gaps) * (2 * sizeof(eltype(gapped.times)) + 8)
        mktempdir() do dir
            path = quickstart_variant(dir, "tight";
                limits = Dict{String, Any}("max_ram_gb" => 1e-9))
            err = try
                run_pipeline(path)
                nothing
            catch e
                e
            end
            @test err isa ArgumentError && occursin("max_ram_gb", err.msg)
            # the refused session has written nothing but its log, which states why
            cdir = only_collection(dir)
            log = read(joinpath(cdir, "run.log"), String)
            @test occursin("max_ram_gb", log) && occursin("Stacktrace", log)
            @test isempty(readdir(joinpath(cdir, "sessions")))
            @test !isfile(joinpath(cdir, "config.toml")) &&
                  !isfile(joinpath(cdir, "metadata.toml")) &&
                  !isfile(joinpath(cdir, "series.toml"))
        end
    end

    @testset "Collection README after sessions of two output formats" begin
        mktempdir() do dir
            run_pipeline(quickstart_variant(dir, "csv"; values = [0.0005, 0.001]))
            arrow = TOML.parsefile(quickstart_variant(dir, "arrow"; values = [0.0015]))
            arrow["output"]["format"] = "arrow"
            open(io -> TOML.print(io, arrow), joinpath(dir, "arrow.toml"), "w")
            run_pipeline(joinpath(dir, "arrow.toml"))
            cdir = only_collection(dir)
            @test sort!(last.(splitext.(readdir(joinpath(cdir, "distributions"))))) ==
                  [".arrow", ".csv", ".csv"]
            readme = read(joinpath(cdir, "README.md"), String)
            @test occursin("`distributions/delta=<δ>.arrow` or `.csv`", readme)
            @test occursin("`series.csv`", readme) && !occursin("series.arrow", readme)
        end
    end

    @testset "Validation of several kernels" begin
        mktempdir() do dir
            settings = load_settings(quickstart_variant(dir, "validate"))
            report = validate(settings; deltas = [Threshold(5, 4), Threshold(20, 4)],
                kernels = ["naive" => NaiveSearch(), "tree" => SegmentTreeSearch()])
            @test length(report.kernels) == 2
            @test all(k -> k.equal && k.n_checked == 2, report.kernels)
            @test report.all_equal && length(report.results) == 4
            # a kernel whose results are wrong is reported, not thrown
            δ = Threshold(5, 4)
            wrong = validate(settings; deltas = [δ],
                kernels = ["tree" => SegmentTreeSearch(), "wrong" => WrongSearch()])
            series = prepare(settings).series
            @test !wrong.all_equal && [k.equal for k in wrong.kernels] == [true, false]
            @test wrong.kernels[2].n_differences ==
                  count(!=(0), waiting_times(series, δ, NaiveSearch()))
        end
    end

    @testset "Session record of a completed run" begin
        mktempdir() do dir
            handle = run_pipeline(quickstart_variant(dir, "checked"; reference_checks = 1))
            record = TOML.parsefile(joinpath(handle.dir, "sessions", handle.session *
                                                                     ".toml"))
            @test record["status"] == "completed"
            @test length(record["reference_checks"]) == 1
            check = only(record["reference_checks"])
            @test check["early"] == true && check["equal"] && check["delta"] == "0.0020"
        end
    end
end
