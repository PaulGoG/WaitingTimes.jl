# The observation model: declared sampling step and observation span, detection
# outside the declarations, classes and bounds from the stretches of observed
# time, censoring times and admissible starts. The expected values are derived
# by hand from the definitions, or by a brute-force enumeration of the lattice
# written from them, not from the implementation.

@testset "Observation model" begin
    E, G, R = WT.CLASS_EXACT, WT.CLASS_GAP_CROSSING, WT.CLASS_RIGHT_CENSORED
    # the one-pass constructor of the pipeline, on integer values and times
    function observed(values, times; kwargs...)
        return quantized_series(
            raw_from(Float64.(values); times = Vector{Int64}(times), unit = :second),
            0; kwargs...)
    end
    entry(a, b, kind = "declared") = (start = a, stop = b, kind = kind, source = "test")
    totals(d) = (d.n_exact, d.n_gap_crossing, d.n_right_censored)
    histogram(class, s, mode) = Dict(zip(WT.censoring_counts(class, s, mode)...))
    stretch_rows(s) = [(r.start, r.stop, r.positions, r.length)
                       for r in WT.segment_table(s)]
    function cut(s, d, H, mode)
        τ = waiting_times(s, d)
        return totals(empirical_distribution(τ, threshold(d, s), s; mode, horizon = H))
    end

    @testset "Declared step and horizon" begin
        # times 0 60 180, step 60: the gap [61, 180) hides the sample at 120 alone, so
        # the wait from 0 exceeds 60 and is at least 120, beyond the horizon 90
        s = observed([0, 0, 5], [0, 60, 180]; step = 60)
        @test s.gaps == [(61, 180)] && s.gap_kinds == ["detected"]
        @test s.step == 60 && s.span === nothing && WT.sampling_step(s) == 60
        @test stretch_rows(s) == [(0, 61, 2, 2), (180, 181, 1, 1)]
        τ = waiting_times(s, 5)
        @test τ == [180, 120, 0]
        class, lower, upper = classify(τ, s)
        @test class[1:2] == [G, G] && lower[1:2] == [60, 0] && upper[1:2] == [180, 120]
        @test cut(s, 5, 90, :exact) == (0, 1, 1)
        @test histogram(class, s, :exact) == Dict(0 => 1, 60 => 1)
        @test isempty(histogram(class, s, :elapsed))
        @test admissible_starts(s, [30, 60, 120, 180]; mode = :exact) == [0, 1, 0, 0]
        @test admissible_starts(s, [30, 60, 120, 180]; mode = :elapsed) == [0, 1, 1, 1]
        # without the declaration every time unit of the gap may hold the passage
        plain = observed([0, 0, 5], [0, 60, 180]; cadence = 60)
        @test plain.gaps == [(61, 180)] && plain.step === nothing
        @test classify(waiting_times(plain, 5), plain)[2][1:2] == [60, 0]
        @test cut(plain, 5, 90, :exact) == (0, 2, 0)
        @test admissible_starts(plain, 30; mode = :exact) == 1
    end

    @testset "Declared gap that starts after the last observation before it" begin
        values, times = [0, 0, 0, 5, 5], [0, 1, 2, 10, 11]
        # without detection the record is complete outside the declaration: the
        # stretch [0, 5] is observed and the bounds reach its end
        s = observed(values, times; detect = :none, declared = [entry(6, 10)])
        @test s.gaps == [(6, 10)]
        @test stretch_rows(s) == [(0, 6, 6, 3), (10, 12, 2, 2)]
        τ = waiting_times(s, 5)
        @test τ == [10, 9, 8, 0, 0]
        class, lower, upper = classify(τ, s)
        @test class[1:4] == [G, G, G, R]
        @test lower[1:4] == [5, 4, 3, 1] && upper[1:3] == [10, 9, 8]
        @test cut(s, 5, 5, :exact) == (0, 2, 2)
        @test histogram(class, s, :exact) == Dict(1 => 1, 3 => 1, 4 => 1, 5 => 1)
        @test histogram(class, s, :elapsed) == Dict(1 => 1)
        @test admissible_starts(s, 1:6; mode = :exact) == [4, 3, 3, 2, 1, 0]
        @test admissible_starts(s, 1:12; mode = :elapsed) ==
              [4, 3, 3, 2, 1, 0, 0, 1, 2, 2, 1, 0]
        # with detection the samples 3 to 5, which no declaration covers, are a gap
        # of their own and the declared one keeps its extent
        detected = observed(values, times; cadence = 1, declared = [entry(6, 10)])
        @test detected.gaps == [(3, 6), (6, 10)]
        @test detected.gap_kinds == ["detected", "declared"]
        class, lower, _ = classify(waiting_times(detected, 5), detected)
        @test lower[1:4] == [2, 1, 0, 1]
        @test cut(detected, 5, 5, :exact) == (0, 3, 1)
    end

    @testset "Gap that hides no instant of the lattice" begin
        s = observed([0, 0, 5], [0, 2, 4]; detect = :none, declared = [entry(1, 2)])
        τ = waiting_times(s, 5)
        @test τ == [4, 2, 0]
        class, lower, upper = classify(τ, s)
        @test class[1:2] == [G, E] && lower[1:2] == [0, 2] && upper[1:2] == [4, 2]
        @test stretch_rows(s) == [(0, 1, 1, 1), (2, 5, 3, 2)]
        on_step = observed([0, 0, 5], [0, 2, 4]; detect = :none, declared = [entry(1, 2)],
            step = 2)
        @test on_step.gaps == [(1, 2)]
        class, lower, _ = classify(τ, on_step)
        @test class[1:2] == [E, E] && lower[1:2] == [4, 2]
        @test stretch_rows(on_step) == [(0, 5, 3, 3)]
        # a detected part that hides none is dropped when a declaration cuts it
        cutting = declare_gaps(
            QuantizedSeries([0, 0], [0, 6], 0; gaps = [(1, 6)], gap_kinds = ["detected"],
                step = 3),
            [(3, 4)])
        @test cutting.gaps == [(3, 4)] && cutting.gap_kinds == ["declared"]
        @test cutting.step == 3
    end

    @testset "Right-censored indices before a gap" begin
        for kwargs in ((; step = 10), (; cadence = 10))
            s = observed(zeros(Int, 5), [0, 10, 20, 50, 60]; kwargs...)
            @test s.gaps == [(21, 50)]
            class, lower, _ = classify(waiting_times(s, 1), s)
            @test all(==(R), class) && lower[1:4] == [20, 10, 0, 10]
            @test histogram(class, s, :elapsed) ==
                  Dict(60 => 1, 50 => 1, 40 => 1, 10 => 1)
        end
    end

    @testset "Event-driven record in sessions" begin
        # sessions [0, 10) and [25, 35), events at 2, 7, 27, 30: the closure keeps its
        # extent under detection, since the silences outside it (8, 9, 25, 26) stay
        # within the cadence, and the stretches end at the session bounds
        values, times = [0, 0, 0, 5], [2, 7, 27, 30]
        closure = [entry(10, 25, "session")]
        s = observed(values, times; cadence = 10, declared = closure, span = (0, 35))
        @test s.gaps == [(10, 25)] && s.gap_kinds == ["session"] && s.span == (0, 35)
        @test stretch_rows(s) == [(0, 10, 10, 2), (25, 35, 10, 2)]
        τ = waiting_times(s, 5)
        @test τ == [28, 23, 3, 0]
        class, lower, upper = classify(τ, s)
        @test class[1:3] == [G, G, E]
        @test lower[1:3] == [7, 2, 3] && upper[1:3] == [28, 23, 3]
        # the session stays open for four units after the last event: index 4 is a
        # candidate, right-censored at the close
        @test candidate_indices(s) == 1:4
        @test (class[4], lower[4], upper[4]) == (R, 4, typemax(Int64))
        @test histogram(class, s, :exact) == Dict(2 => 1, 4 => 1, 7 => 1)
        @test histogram(class, s, :elapsed) == Dict(4 => 1)
        none = classify(waiting_times(s, 6), s)[1]
        @test histogram(none, s, :exact) == Dict(2 => 1, 4 => 1, 7 => 2)
        # the record ends at the close of the last session, not at the last event
        @test histogram(none, s, :elapsed) == Dict(4 => 1, 7 => 1, 27 => 1, 32 => 1)
        bare = observed(values, times; detect = :none, declared = closure)
        @test histogram(classify(waiting_times(bare, 6), bare)[1], bare, :elapsed) ==
              Dict(3 => 1, 23 => 1, 28 => 1)
        @test candidate_indices(bare) == 1:3
        # horizons 7, 2, 7, 4; instants 5, 30 and 33 observable three units on
        @test admissible_starts(s, 1:8; mode = :exact) == [4, 4, 3, 3, 2, 2, 2, 0]
        @test admissible_starts(s, [3, 8, 23, 28]; mode = :elapsed) == [3, 0, 2, 1]
        # a cadence below the silences marks them: an inference from silence. The
        # silences {3, …, 6} and {31, …, 34} hold four instants; {8, 9} and {25, 26},
        # on the two sides of the closure, hold two each and are judged one by one
        fine = observed(values, times; cadence = 4, declared = closure, span = (0, 35))
        @test fine.gaps == [(3, 7), (10, 25), (31, 35)]
        @test fine.gap_kinds == ["detected", "session", "detected"]
        # the detected gap [31, 35) leaves no observable instant after the last event
        @test candidate_indices(fine) == 1:3
    end

    @testset "Candidate set" begin
        tally4(d) = (d.n_candidates, d.n_exact, d.n_gap_crossing, d.n_right_censored)
        # the candidates are the completed waits and the censored indices
        function partitions(τ, class, s)
            return all((:exact, :elapsed)) do mode
                d = empirical_distribution(τ, threshold(1, s), s, class; mode)
                d.n_candidates == length(candidate_indices(s)) ==
                sum(d.counts) + sum(last(WT.censoring_counts(class, s, mode)))
            end
        end
        values, times = [3, 1, 2], [0, 1, 2]
        # no span: the record ends at its last observation, candidates 1:N-1
        s = observed(values, times; detect = :none)
        τ = waiting_times(s, 1)
        @test τ == [0, 1, 0]
        class, lower, upper = classify(τ, s)
        @test candidate_indices(s) == 1:2 && (class[3], lower[3], upper[3]) == (R, 0, 0)
        @test tally4(empirical_distribution(τ, threshold(1, s), s)) == (2, 1, 0, 1)
        @test class_totals(class, s) ==
              (n_candidates = 2, n_exact = 1, n_gap_crossing = 0, n_right_censored = 1)
        @test histogram(class, s, :exact) == Dict(2 => 1)
        @test admissible_starts(s, 1:3; mode = :exact) == [2, 1, 0] &&
              partitions(τ, class, s)
        # span [0, 6): the three instants after the last observation are observable,
        # index 3 is a candidate with C_3 = 3
        s = observed(values, times; detect = :none, span = (0, 6))
        class, lower, upper = classify(τ, s)
        @test candidate_indices(s) == 1:3
        @test class == [R, E, R] && lower == [5, 1, 3]
        @test upper == [typemax(Int64), 1, typemax(Int64)]
        @test class_totals(class, s) ==
              (n_candidates = 3, n_exact = 1, n_gap_crossing = 0, n_right_censored = 2)
        for mode in (:exact, :elapsed)
            d = empirical_distribution(τ, threshold(1, s), s; mode)
            @test tally4(d) == (3, 1, 0, 2) && d.support == [1] && d.counts == [1]
            @test histogram(class, s, mode) == Dict(3 => 1, 5 => 1)
            @test admissible_starts(s, 1:6; mode) == [3, 3, 3, 2, 1, 0]
        end
        @test partitions(τ, class, s)
        # a class of index N other than right-censored, or a wait from it, is refused
        @test_throws ArgumentError empirical_distribution(τ, threshold(1, s), s,
            UInt8[R, E, E])
        @test_throws ArgumentError classify([0, 1, 1], s)
        @test_throws DimensionMismatch class_totals(class[1:2], s)
        @test_throws MethodError class_totals(class)
        # a declared gap follows the last observation and observable time follows the
        # gap: a candidate with C_3 = 0, censored at 5 - 2 on the elapsed clock
        s = observed(values, times; detect = :none, span = (0, 6), declared = [entry(3, 5)])
        class, lower, upper = classify(τ, s)
        @test candidate_indices(s) == 1:3 && class == [R, E, R] && lower == [2, 1, 0]
        @test tally4(empirical_distribution(τ, threshold(1, s), s)) == (3, 1, 0, 2)
        @test histogram(class, s, :exact) == Dict(0 => 1, 2 => 1)
        @test histogram(class, s, :elapsed) == Dict(3 => 1, 5 => 1)
        @test admissible_starts(s, 1:3; mode = :exact) == [2, 1, 0]
        @test admissible_starts(s, 1:6; mode = :elapsed) == [2, 1, 1, 1, 1, 0]
        @test partitions(τ, class, s)
        # a gap that reaches the end of the span leaves nothing after the last observation
        s = observed(values, times; detect = :none, span = (0, 6), declared = [entry(3, 6)])
        @test candidate_indices(s) == 1:2
        # a sampled record: the lattice instants after the last sample are a detected gap
        s = observed(values, times; step = 1, span = (0, 5))
        @test s.gaps == [(3, 5)] && s.gap_kinds == ["detected"]
        class, lower, upper = classify(τ, s)
        @test candidate_indices(s) == 1:2 && (class[3], lower[3], upper[3]) == (R, 0, 0)
        @test tally4(empirical_distribution(τ, threshold(1, s), s)) == (2, 1, 0, 1)
        # one observation inside a span
        s = observed([0], [1]; detect = :none, span = (0, 4))
        τ1 = waiting_times(s, 1)
        class, lower, upper = classify(τ1, s)
        @test τ1 == [0] && candidate_indices(s) == 1:1
        @test (class[1], lower[1], upper[1]) == (R, 2, typemax(Int64))
        for mode in (:exact, :elapsed)
            @test tally4(empirical_distribution(τ1, threshold(1, s), s; mode)) ==
                  (1, 0, 0, 1)
            @test admissible_starts(s, 1:3; mode) == [1, 1, 0]
        end
        @test partitions(τ1, class, s)
        # one observation without a span: no candidate
        s = observed([0], [1]; detect = :none)
        @test isempty(candidate_indices(s)) && admissible_starts(s, 1:3) == [0, 0, 0]
        @test tally4(empirical_distribution(waiting_times(s, 1), threshold(1, s), s)) ==
              (0, 0, 0, 0)
        # the span end as an anchor of detection: span [0, 10), event at 5, closure
        # [7, 8), cadence 2 detects [0, 5) and [8, 10); instant 6 stays observable
        s = observed([0], [5]; cadence = 2, declared = [entry(7, 8)], span = (0, 10))
        @test s.gaps == [(0, 5), (7, 8), (8, 10)]
        τ5 = waiting_times(s, 1)
        class, lower, upper = classify(τ5, s)
        @test candidate_indices(s) == 1:1 && (class[1], lower[1]) == (R, 1)
        @test partitions(τ5, class, s)
    end

    @testset "Losses before the first and after the last sample" begin
        values, times = [0, 1, 0], [10, 15, 20]
        holes = [entry(0, 10, "gap"), entry(25, 35, "gap")]
        s = observed(values, times; step = 5, span = (0, 35), declared = holes)
        @test s.gaps == [(0, 10), (25, 35)] && s.gap_kinds == ["gap", "gap"]
        @test stretch_rows(s) == [(10, 21, 3, 3)]
        τ = waiting_times(s, 1)
        @test τ == [5, 0, 0]
        class, lower, _ = classify(τ, s)
        @test class[1:2] == [E, R] && lower[1:2] == [5, 5]
        @test histogram(class, s, :exact) == Dict(5 => 1)
        @test histogram(class, s, :elapsed) == Dict(5 => 1)
        @test admissible_starts(s, [5, 10]; mode = :exact) == [2, 1]
        @test admissible_starts(s, [5, 10]; mode = :elapsed) == [2, 1]
        # undeclared, the lost samples of the span are found by the spacing
        undeclared = observed(values, times; step = 5, span = (0, 35))
        @test undeclared.gaps == [(0, 10), (21, 35)]
        @test undeclared.gap_kinds == ["detected", "detected"]
        @test classify(τ, undeclared) == classify(τ, s)
    end

    @testset "Declarations are validated" begin
        @test_throws ArgumentError observed([0, 0, 5], [0, 60, 170]; step = 60)
        @test_throws ArgumentError observed([0, 0, 5], [0, 60, 180]; step = 0)
        @test_throws ArgumentError observed([0, 0, 5], [0, 60, 180]; step = 60, cadence = 30)
        @test_throws ArgumentError observed([0, 1, 0], [10, 15, 20]; span = (11, 35))
        @test_throws ArgumentError observed([0, 1, 0], [10, 15, 20]; span = (0, 20))
        # a declared interval outside the span, or over an observation
        @test_throws ArgumentError observed([0, 1, 0], [10, 15, 20]; span = (0, 35),
            declared = [entry(30, 36)])
        @test_throws ArgumentError observed([0, 1, 0], [10, 15, 20];
            declared = [entry(14, 16)])
        @test_throws ArgumentError observed([0, 1, 0], [10, 15, 20];
            declared = [entry(5, 8)])
        @test_throws ArgumentError QuantizedSeries(Int8[0, 0], Int8[-100, 100], 0)
        @test_throws ArgumentError QuantizedSeries(Int8[0, 0], Int8[0, 100], 0;
            span = (-100, 101))
        s = observed([0, 1, 0], [10, 15, 20])
        @test_throws ArgumentError admissible_starts(s, 0)
        @test_throws ArgumentError admissible_starts(s, [1, -1])
        @test_throws ArgumentError admissible_starts(s, 1; mode = :other)
        @test admissible_starts(QuantizedSeries([0], [3], 0), 1) == 0
        # the constructors keep the declarations; so do the copies with declared gaps
        declared = declare_gaps(
            QuantizedSeries([0, 0], [10, 20], 0; step = 5, span = (0, 30)), [(0, 10)])
        @test declared.step == 5 && declared.span == (0, 30) && declared.gaps == [(0, 10)]
        @test occursin("step = 5", sprint(show, declared)) &&
              occursin("span = [0, 30)", sprint(show, declared))
        @test !occursin("step", sprint(show, s))
        # a declared step states a sampled source: the raw constructor then detects
        # at its cadence, with explicit times as well
        @test QuantizedSeries([0.0, 0.0, 5.0], 0; times = [0, 60, 180], step = 60).gaps ==
              [(61, 180)]
        @test isempty(QuantizedSeries([0.0, 0.0, 5.0], 0; times = [0, 60, 180]).gaps)
        # without detection the record is taken as complete outside the declared gaps;
        # a row without a value outside them contradicts that and is reported
        unexplained = @test_logs (:warn, r"complete outside the declared gaps") quantized_series(
            raw_from([1.0, missing, 2.0]), 0; detect = :none)
        @test isempty(unexplained.gaps)
        explained = @test_logs quantized_series(raw_from([1.0, missing, 2.0]), 0;
            detect = :none, declared = [(2, 3)])
        @test explained.gaps == [(2, 3)]
        # a sample lost without a row shows as an instant of the declared lattice
        # that holds no observation: samples 3 to 5 lost, the declaration from 4
        late = raw_from([0.0, 0.0, 0.0, 5.0]; times = [0, 1, 2, 6], unit = :second)
        @test_logs (:info, r"hold no observation") quantized_series(late, 0;
            detect = :none, step = 1, declared = [(4, 6)])
        @test_logs quantized_series(late, 0; detect = :none, step = 1, declared = [(3, 6)])
        # the last observable instant is on the lattice: a span that ends off it
        off = QuantizedSeries([0, 0, 0], [10, 15, 20], 0; step = 5, span = (0, 23))
        @test WT.censoring_counts(classify(zeros(Int, 3), off)[1], off, :elapsed) ==
              ([5, 10], [1, 1])
        # the index axis of a sample-index series with a declared span: the rows of the
        # span, no step declared
        rs = raw_from([missing, 1.0, missing, 2.0, 3.0, missing])
        clock = quantized_series(rs, 0; span = (0, 6))
        @test clock.times == [1, 3, 4] && clock.gaps == [(0, 1), (2, 3), (5, 6)]
        index = WaitingTimes.Preprocessing.index_series(rs, clock)
        @test index.span == (0, 6) && index.step === nothing && index.gaps == clock.gaps
    end

    @testset "Detection and merging" begin
        # without declarations, step or span: the cadence rule on the spacings
        rng = StableRNG(20261205)
        for _ in 1:200
            times = cumsum(rand(rng, 1:9, rand(rng, 2:30)))
            c = rand(rng, 1:6)
            expected = [(times[k - 1] + 1, times[k])
                        for k in 2:length(times) if times[k] - times[k - 1] > c]
            @test detect_gaps(times, c) == expected
        end
        @test detect_gaps(Int8[-100, 100], 1) == [(Int8(-99), Int8(100))]
        @test_throws ArgumentError detect_gaps([0, 10], 0)
        @test_throws ArgumentError detect_gaps([0, 10], 5; span = (1, 20))
        # a silence is measured outside the declarations and on the lattice
        @test detect_gaps([0, 180], 60; step = 60, declared = [(100, 130)]) == [(1, 100)]
        @test detect_gaps([0, 120], 60; step = 60, declared = [(50, 70)]) == []
        @test detect_gaps([10, 15, 20], 5; step = 5, span = (0, 35)) == [(0, 10), (21, 35)]
        @test detect_gaps([10, 15, 20], 5; step = 5, span = (6, 25)) == []
        # each silence beside a declared interval is judged alone: {1, 2, 3} and
        # {6, …, 9} on the two sides of [4, 6)
        @test detect_gaps([0, 10], 3; declared = [(4, 6)]) == [(1, 4), (6, 10)]
        @test detect_gaps([0, 10], 4; declared = [(4, 6)]) == [(6, 10)]
        @test detect_gaps([0, 10], 5; declared = [(4, 6)]) == []
        # a declared interval that hides no lattice instant does not end a silence
        @test detect_gaps([0, 50], 40; declared = [(12, 18)], step = 10) ==
              [(1, 12), (18, 50)]
        @test detect_gaps([0, 50], 50; declared = [(12, 18)], step = 10) == []
        # one that hides the instant 20 does: silences {10} and {30, 40}
        @test detect_gaps([0, 50], 20; declared = [(12, 28)], step = 10) == [(28, 50)]
        @test detect_gaps([0, 50], 30; declared = [(12, 28)], step = 10) == []
        # the ends of the span are anchors as well
        @test detect_gaps([5], 2; declared = [(7, 8)], span = (0, 10)) == [(0, 5), (8, 10)]
        @test detect_gaps([5], 5; declared = [(7, 8)], span = (0, 10)) == [(0, 5)]
        # a silence of nine instants has its ends ten units apart
        @test detect_gaps([0], 9; span = (0, 10)) == [(1, 10)]
        @test detect_gaps([0], 10; span = (0, 10)) == []
        # a session without an arrival is one silence; detected, it leaves the
        # observable set, which moves the last observable instant
        closure = [entry(10, 15, "session")]
        empty_session = observed([0], [3]; cadence = 10, declared = closure, span = (0, 25))
        @test empty_session.gaps == [(10, 15), (15, 25)]
        @test empty_session.gap_kinds == ["session", "detected"]
        open_session = observed(
            [0], [3]; detect = :none, declared = closure, span = (0, 25))
        @test [(r.start, r.stop) for r in WT.segment_table(empty_session)] == [(0, 10)]
        @test [(r.start, r.stop) for r in WT.segment_table(open_session)] ==
              [(0, 10), (15, 25)]
        # the series method measures the silences outside the declared gaps of the series
        late = observed([0, 0], [0, 10]; cadence = 4, declared = [entry(4, 6, "hole")])
        @test late.gaps == [(4, 6), (6, 10)] && late.gap_kinds == ["hole", "detected"]
        @test detect_gaps(late, 4) == [(6, 10)] && detect_gaps(late, 3) == [(1, 4), (6, 10)]
        # declared afterwards, the detected gap is cut around the declaration and stays
        after = declare_gaps(observed([0, 0], [0, 10]; cadence = 4), [entry(4, 6, "hole")])
        @test after.gaps == [(1, 4), (4, 6), (6, 10)]
        @test after.gap_kinds == ["detected", "hole", "detected"]
        # a detected entry is cut around the declared ones, which keep their extent
        gap(a, b, kind) = (start = a, stop = b, kind = kind, source = kind)
        merged = WT.merge_gaps([gap(0, 10, "detected"), gap(3, 5, "session"),
            gap(7, 12, "hole")])
        @test [(e.start, e.stop, e.kind) for e in merged] ==
              [(0, 3, "detected"), (3, 5, "session"), (5, 7, "detected"), (7, 12, "hole")]
        @test WT.merge_gaps(merged) == merged
        inside = WT.merge_gaps([gap(2, 4, "detected"), gap(0, 10, "gap")])
        @test [(e.start, e.stop, e.kind) for e in inside] == [(0, 10, "gap")]
        # declarations among themselves: overlapping ones join their kinds, touching
        # ones merge when they have a kind in common ([6, 8) with the session of
        # [0, 6)) and stay apart otherwise ([8, 9))
        joined = WT.merge_gaps([
            gap(0, 4, "hole"), gap(2, 6, "session"), gap(6, 8, "session"),
            gap(8, 9, "gap")])
        @test [(e.start, e.stop, e.kind) for e in joined] ==
              [(0, 8, "session+hole"), (8, 9, "gap")]
    end

    @testset "Brute force on the lattice" begin
        # everything the model defines, by enumeration of the lattice instants of the span
        function brute(times, values, d, Δb, span, declared, cadence, H)
            N = length(times)
            a, b = span
            lattice = [x for x in a:(b - 1) if mod(x - times[1], Δb) == 0]
            covered(x) = any(g.start <= x < g.stop for g in declared)
            unobservable = Set(x for x in lattice if covered(x))
            if cadence !== nothing
                # a silence: a maximal run of consecutive lattice instants that hold no
                # observation and lie in no declared interval; unobserved when the
                # spacing of its ends, Δ_b(u + 1), exceeds the cadence
                observed_at = Set(times)
                silence = Int[]
                function close!()
                    Δb * (length(silence) + 1) > cadence && union!(unobservable, silence)
                    empty!(silence)
                end
                for x in lattice
                    (covered(x) || x in observed_at) ? close!() : push!(silence, x)
                end
                close!()
            end
            # the rule of 0.9.0, which added the uncovered instants of a whole region
            # between two anchors: its unobservable set holds that of the silences
            summed = Set(x for x in lattice if covered(x))
            anchors = [a - 1; times; b]
            if cadence !== nothing
                for i in 1:(length(anchors) - 1)
                    free = [x
                            for x in lattice
                            if anchors[i] < x < anchors[i + 1] && !covered(x)]
                    Δb * (length(free) + 1) > cadence && union!(summed, free)
                end
            end
            # detected gaps: the maximal runs of time units of a region outside the
            # declared intervals that hold an unobserved instant of a silence
            detected = Tuple{Int, Int}[]
            flagged = Set(x for x in unobservable if !covered(x))
            for i in 1:(length(anchors) - 1)
                x, hi = anchors[i] + 1, anchors[i + 1]
                while x < hi
                    if covered(x)
                        x += 1
                        continue
                    end
                    y = x
                    while y + 1 < hi && !covered(y + 1)
                        y += 1
                    end
                    any(in(flagged), x:y) && push!(detected, (x, y + 1))
                    x = y + 1
                end
            end
            O = [x for x in lattice if !(x in unobservable)]
            inO = Set(O)
            # index N is a candidate when an observable instant follows it
            nc = maximum(O) > times[N] ? N : N - 1
            C = map(1:nc) do n
                k = 0
                while (times[n] + (k + 1) * Δb) in inO
                    k += 1
                end
                k * Δb
            end
            τ = map(1:nc) do n
                m = findfirst(j -> values[j] >= values[n] + d, (n + 1):N)
                m === nothing ? 0 : times[n + m] - times[n]
            end
            class = [τ[n] == 0 ? R : τ[n] > C[n] ? G : E for n in 1:nc]
            lower = [class[n] == E ? τ[n] : C[n] for n in 1:nc]
            upper = [class[n] == R ? typemax(Int64) : τ[n] for n in 1:nc]
            exact_cut = map(1:nc) do n
                class[n] == R && return R
                class[n] == E && return τ[n] > H ? R : E
                return C[n] + Δb > H ? R : G
            end
            elapsed_cut = [class[n] == R || τ[n] > H ? R : class[n] for n in 1:nc]
            tally(v) = (count(==(E), v), count(==(G), v), count(==(R), v))
            hist(v) = Dict(x => count(==(x), v) for x in unique(v))
            ks = 1:(b - a)
            runs = Tuple{Int, Int, Int, Int}[]
            for x in O
                if !isempty(runs) && runs[end][2] == x - Δb + 1
                    o, _, p, l = runs[end]
                    runs[end] = (o, x + 1, p + 1, l + (x in times))
                else
                    push!(runs, (x, x + 1, 1, Int(x in times)))
                end
            end
            O_summed = [x for x in lattice if !(x in summed)]
            hiding = any(covered, lattice)
            return (; O, O_summed, hiding, detected, nc, τ, class, lower, upper,
                exact = tally(exact_cut),
                elapsed = tally(elapsed_cut),
                exact_hist = hist([C[n] for n in 1:nc if class[n] != E]),
                elapsed_hist = hist([maximum(O) - times[n]
                                     for n in 1:nc if class[n] == R]),
                w_exact = [mod(k, Δb) == 0 ? count(>=(k), C) : 0 for k in ks],
                w_elapsed = [mod(k, Δb) == 0 ?
                             count(n -> (times[n] + k) in inO, 1:nc) : 0 for k in ks],
                runs, ks)
        end
        function random_case(rng)
            Δ = rand(rng, (1, 2, 3, 5))
            declared_step = rand(rng, Bool)
            slots = rand(rng, 4:14)
            t1 = rand(rng, -20:20)
            # one case in ten is a single observation
            keep = rand(rng) < 0.1 ? [1] :
                   unique([1; sort(rand(rng, 2:(slots - 1), rand(rng, 0:slots))); slots])
            times = t1 .+ Δ .* (keep .- 1)
            span = rand(rng, Bool) ? nothing :
                   (times[1] - rand(rng, 0:3) * Δ - rand(rng, 0:(Δ - 1)),
                times[end] + 1 + rand(rng, 0:3) * Δ + rand(rng, 0:(Δ - 1)))
            a, b = span === nothing ? (times[1], times[end] + 1) : span
            declared = NamedTuple[]
            for _ in 1:rand(rng, 0:3)
                lo = rand(rng, a:(b - 1))
                hi = rand(rng, (lo + 1):min(b, lo + 3Δ + 1))
                any(t -> lo <= t < hi, times) && continue
                push!(declared,
                    entry(lo, hi, rand(rng, ("declared", "hole", "gap", "session"))))
            end
            Δb = declared_step ? Δ : 1
            return (; Δ, Δb, declared_step, times, values = rand(rng, 0:3, length(times)),
                span, a, b, declared,
                # any cadence from the step of the bounds to four sampling periods, or none
                cadence = rand(rng) < 0.2 ? nothing : rand(rng, Δb:(4Δ)),
                d = rand(rng, 0:3), H = rand(rng, 1:(b - a)))
        end
        function agrees(c)
            s = observed(c.values, c.times;
                detect = c.cadence === nothing ? :none : :cadence, cadence = c.cadence,
                declared = c.declared, step = c.declared_step ? c.Δ : nothing, span = c.span)
            ref = brute(
                c.times, c.values, c.d, c.Δb, (c.a, c.b), c.declared, c.cadence, c.H)
            N = length(c.times)
            lattice = [x for x in c.a:(c.b - 1) if mod(x - c.times[1], c.Δb) == 0]
            O = [x for x in lattice if !any(g -> g[1] <= x < g[2], s.gaps)]
            τ = waiting_times(s, c.d)
            class, lower, upper = classify(τ, s)
            δ = threshold(c.d, s)
            declared_units = Set(x for g in c.declared for x in g.start:(g.stop - 1))
            kept_units = Set(x for (g, k) in zip(s.gaps, s.gap_kinds) if k != "detected"
            for x in g[1]:(g[2] - 1))
            ks = collect(ref.ks)
            nc = ref.nc
            detected = [g for (g, k) in zip(s.gaps, s.gap_kinds) if k == "detected"]
            # the candidates are the completed waits and the censored indices, in both modes
            partition = all((:exact, :elapsed)) do mode
                d = empirical_distribution(τ, δ, s; mode)
                d.n_candidates == nc ==
                sum(d.counts) + sum(last(WT.censoring_counts(class, s, mode)))
            end
            # the detected gaps are a subset of those of the region-sum rule, and the
            # two rules agree where no declared interval hides a lattice instant and
            # where the cadence is below twice the step
            rules = issubset(ref.O_summed, ref.O) &&
                    (ref.hiding && c.cadence !== nothing && fld(c.cadence, c.Δb) > 1 ||
                     ref.O_summed == ref.O)
            return O == ref.O && declared_units == kept_units && partition && rules &&
                   detected == ref.detected &&
                   WT.last_observable_instant(s) == maximum(ref.O) &&
                   candidate_indices(s) == 1:nc &&
                   (c.cadence === nothing || detect_gaps(s, c.cadence) == detected) &&
                   (nc == N || (τ[N], class[N], lower[N], upper[N]) == (0, R, 0, 0)) &&
                   τ[1:nc] == ref.τ && class[1:nc] == ref.class &&
                   lower[1:nc] == ref.lower && upper[1:nc] == ref.upper &&
                   totals(empirical_distribution(τ, δ, s; mode = :exact, horizon = c.H)) ==
                   ref.exact &&
                   totals(empirical_distribution(
                       τ, δ, s; mode = :elapsed, horizon = c.H)) ==
                   ref.elapsed &&
                   histogram(class, s, :exact) == ref.exact_hist &&
                   histogram(class, s, :elapsed) == ref.elapsed_hist &&
                   admissible_starts(s, ks; mode = :exact) == ref.w_exact &&
                   admissible_starts(s, ks; mode = :elapsed) == ref.w_elapsed &&
                   [admissible_starts(s, k; mode = :exact) for k in ks] == ref.w_exact &&
                   stretch_rows(s) == ref.runs
        end
        rng = StableRNG(20261205)
        cases = [random_case(rng) for _ in 1:3000]
        # the cases reach every feature of the model
        @test count(c -> c.span !== nothing, cases) > 1000
        @test count(c -> c.declared_step && c.Δ > 1, cases) > 800
        @test count(c -> !isempty(c.declared) && c.cadence !== nothing, cases) > 600
        @test count(c -> length(c.times) == 1, cases) > 150
        @test count(
            c -> c.cadence !== nothing && fld(c.cadence, c.Δb) > 1 &&
                 !isempty(c.declared), cases) > 600
        @test count(
            c -> c.cadence !== nothing && any(
                g -> WT.first_hidden_instant(
                    g.start, g.stop, c.times[1], c.Δb) === nothing, c.declared),
            cases) > 100
        failing = findfirst(!agrees, cases)
        failing === nothing || @info "first disagreeing case" cases[failing]
        @test failing === nothing

        # the same records on narrow and unsigned time types, shifted to either end of
        # the type: the lattice arithmetic must not wrap
        function assembled(c, ::Type{T}, shift) where {T}
            times = T.(c.times .+ shift)
            declared = WT.merge_gaps(WT.declared_entries(T,
                [(start = g.start + shift, stop = g.stop + shift, kind = g.kind,
                     source = g.source) for g in c.declared]))
            step = c.declared_step ? c.Δ : nothing
            span = c.span === nothing ? nothing : (c.span[1] + shift, c.span[2] + shift)
            detected = c.cadence === nothing ? Tuple{T, T}[] :
                       detect_gaps(times, c.cadence; declared, step, span)
            entries = WT.merge_gaps(vcat(declared,
                WT.GapEntry{T}[(start = a, stop = b, kind = "detected", source = "")
                               for (a, b) in detected]))
            return QuantizedSeries(c.values, times, 0;
                gaps = Tuple{T, T}[(e.start, e.stop) for e in entries],
                gap_kinds = String[e.kind for e in entries],
                gap_sources = String[e.source for e in entries], step, span)
        end
        function agrees_on(c, ::Type{T}, shift; table = true) where {T}
            s = assembled(c, T, shift)
            declared = [entry(g.start + shift, g.stop + shift, g.kind) for g in c.declared]
            ref = brute(c.times .+ shift, c.values, c.d, c.Δb, (c.a + shift, c.b + shift),
                declared, c.cadence, c.H)
            N = length(c.times)
            τ = waiting_times(s, c.d)
            class, lower, upper = classify(τ, s)
            δ = threshold(c.d, s)
            widened(h) = Dict(Int(k) => v for (k, v) in h)
            ks = collect(ref.ks)
            return Int.(τ[1:ref.nc]) == ref.τ && class[1:ref.nc] == ref.class &&
                   Int.(lower[1:ref.nc]) == ref.lower &&
                   all(
                       n -> class[n] == R ? upper[n] == typemax(T) :
                            Int(upper[n]) == ref.upper[n],
                       1:ref.nc) &&
                   totals(empirical_distribution(τ, δ, s; mode = :exact, horizon = c.H)) ==
                   ref.exact &&
                   widened(histogram(class, s, :exact)) == ref.exact_hist &&
                   widened(histogram(class, s, :elapsed)) == ref.elapsed_hist &&
                   admissible_starts(s, ks; mode = :exact) == ref.w_exact &&
                   admissible_starts(s, ks; mode = :elapsed) == ref.w_elapsed &&
                   (!table ||
                    [(Int(r.start), Int(r.stop), r.positions, r.length)
                     for r in WT.segment_table(s)] == ref.runs)
        end
        for T in (Int8, UInt8, Int16, UInt32)
            # the lowest instant at typemin, or the highest at typemax - 1, where the
            # stop of the last segment still fits
            low = [typemin(T) - c.a for c in cases[1:600]]
            high = [(typemax(T) - 1) - (c.b - 1) for c in cases[1:600]]
            @test all(agrees_on(c, T, shift) for (c, shift) in zip(cases[1:600], low))
            @test all(agrees_on(c, T, shift) for (c, shift) in zip(cases[1:600], high))
            # the last observation at typemax itself, for the records without a declared
            # span (the stop of a declared one would not fit), without the segment table
            top = [(c, typemax(T) - (c.b - 1)) for c in cases[1:600] if c.span === nothing]
            @test length(top) > 200
            @test all(agrees_on(c, T, shift; table = false) for (c, shift) in top)
        end

        # declarations made on a series that already holds detected gaps: the detected
        # gaps are cut around them, and the observable set loses the declared instants
        function declared_after(c)
            base = observed(c.values, c.times;
                detect = c.cadence === nothing ? :none : :cadence, cadence = c.cadence,
                step = c.declared_step ? c.Δ : nothing, span = c.span)
            s = declare_gaps(base, c.declared)
            lattice = [x for x in c.a:(c.b - 1) if mod(x - c.times[1], c.Δb) == 0]
            inside(x, gaps) = any(g -> g[1] <= x < g[2], gaps)
            expected = [x
                        for x in lattice
                        if !inside(x, base.gaps) &&
                !any(g -> g.start <= x < g.stop, c.declared)]
            declared_units = Set(x for g in c.declared for x in g.start:(g.stop - 1))
            kept_units = Set(x for (g, k) in zip(s.gaps, s.gap_kinds) if k != "detected"
            for x in g[1]:(g[2] - 1))
            return [x for x in lattice if !inside(x, s.gaps)] == expected &&
                   declared_units == kept_units && s.step == base.step &&
                   s.span == base.span
        end
        @test all(declared_after, filter(c -> !isempty(c.declared), cases)[1:500])
    end

    @testset "Merging of declared gaps" begin
        # the merged list depends on the set of entries alone, does not change when
        # merged again, and covers the time units of the entries
        rng = StableRNG(11)
        gap(a, b, kind) = (start = a, stop = b, kind = kind, source = kind)
        tuples(entries) = [(e.start, e.stop, e.kind, e.source) for e in entries]
        for _ in 1:500
            entries = WT.GapEntry{Int}[]
            for _ in 1:rand(rng, 1:7)
                a = rand(rng, 0:20)
                push!(entries,
                    gap(a, a + rand(rng, 1:6), rand(rng, (
                        "declared", "hole", "gap", "session"))))
            end
            merged = WT.merge_gaps(entries)
            @test WT.merge_gaps(merged) == merged
            @test tuples(WT.merge_gaps(reverse(entries))) == tuples(merged)
            @test tuples(WT.merge_gaps(entries[sortperm(rand(rng, length(entries)))])) ==
                  tuples(merged)
            units(list) = Set(x for e in list for x in e.start:(e.stop - 1))
            @test units(merged) == units(entries)
            @test all(merged[k].stop <= merged[k + 1].start for k in 1:(length(merged) - 1))
        end
        # overlapping declarations of two kinds that touch: one gap of the joined kind
        joined = WT.merge_gaps([gap(0, 5, "session"), gap(1, 4, "hole"),
            gap(5, 8, "session"), gap(6, 9, "hole")])
        @test [(e.start, e.stop, e.kind) for e in joined] == [(0, 9, "session+hole")]

        # a kind is the set of its parts: touching entries merge when the sets
        # intersect, in whatever order the entries are given or declared
        ent(a, b, kind, source) = (start = a, stop = b, kind = kind, source = source)
        Entry = WT.GapEntry{Int}
        A, B, C = ent(0, 5, "hole", "a"), ent(5, 10, "hole", "b"),
        ent(5, 10, "session", "c")
        one = [(0, 10, "session+hole", "a;b;c")]
        @test tuples(WT.merge_gaps(Entry[A, B, C])) == one
        @test tuples(WT.merge_gaps(Entry[C, B, A])) == one
        @test tuples(WT.merge_gaps(Entry[A; WT.merge_gaps(Entry[B, C])])) == one
        @test tuples(WT.merge_gaps(Entry[WT.merge_gaps(Entry[A, B]); C])) == one
        base = QuantizedSeries([0, 0], [-5, 20], 0)
        listed(q) = collect(zip(q.gaps, q.gap_kinds, q.gap_sources))
        whole = [((0, 10), "session+hole", "a;b;c")]
        @test listed(declare_gaps(base, [A, B, C])) == whole
        @test listed(declare_gaps(declare_gaps(base, [B, C]), [A])) == whole
        @test listed(declare_gaps(declare_gaps(base, [A, B]), [C])) == whole
        # the names of the kinds exchanged
        @test tuples(WT.merge_gaps(Entry[
            ent(0, 5, "session", "a"), ent(5, 10, "session", "b"),
            ent(5, 10, "hole", "c")])) == one
        # no common kind: apart; a kind gained by an overlap lets a touching entry merge
        @test tuples(WT.merge_gaps(Entry[A, ent(5, 10, "session", "c")])) ==
              [(0, 5, "hole", "a"), (5, 10, "session", "c")]
        @test tuples(WT.merge_gaps(Entry[
            A, ent(5, 10, "session", "c"), ent(7, 12, "gap", "d"),
            ent(10, 15, "hole", "e")])) == [(0, 15, "session+gap+hole", "a;c;d;e")]
        # the kind of a gap read without one stays in the union, last
        unknown = Entry[ent(0, 5, "unknown", "e"), ent(5, 10, "unknown", "g"),
            ent(2, 4, "hole", "f")]
        @test tuples(WT.merge_gaps(unknown)) == [(0, 10, "hole+unknown", "e;f;g")]
        @test tuples(WT.merge_gaps(Entry[WT.merge_gaps(unknown[1:2]); unknown[3]])) ==
              [(0, 10, "hole+unknown", "e;f;g")]
        @test WT.check_gap_kind("hole+unknown") == "hole+unknown"
        @test_throws ArgumentError WT.check_gap_kind("hole+other")
        # sources: an entry that merges with nothing keeps its source as given, a
        # merged one lists the sorted distinct sources of its parts
        @test tuples(WT.merge_gaps(Entry[ent(0, 5, "hole", "q;p;q")])) ==
              [(0, 5, "hole", "q;p;q")]
        @test tuples(WT.merge_gaps(Entry[ent(0, 5, "session", "calendar; half days"),
            ent(8, 9, "hole", "b;a")])) ==
              [(0, 5, "session", "calendar; half days"), (8, 9, "hole", "b;a")]
        @test tuples(WT.merge_gaps(Entry[ent(0, 5, "hole", "q;p;q"), ent(5, 6, "hole", "a")])) ==
              [(0, 6, "hole", "a;p;q")]
        first_hole, closure, second_hole = ent(0, 5, "hole", "p"),
        ent(5, 10, "session", "r"),
        ent(5, 12, "hole", "q")
        @test tuples(WT.merge_gaps(Entry[first_hole, closure, second_hole])) ==
              [(0, 12, "session+hole", "p;q;r")]
        @test tuples(WT.merge_gaps(Entry[WT.merge_gaps(Entry[first_hole, second_hole]);
                                         closure])) ==
              [(0, 12, "session+hole", "p;q;r")]
        # random entries: a split into successive calls gives the entries of one call
        kinds = ("declared", "hole", "gap", "session", "unknown")
        for _ in 1:500
            entries = Entry[let a = rand(rng, 0:14)
                                ent(a, a + rand(rng, 1:5), rand(rng, kinds),
                                    rand(rng, ("p", "q", "p;q", "q;p", "", ";a")))
                            end
                            for _ in 1:rand(rng, 1:6)]
            k = rand(rng, 0:length(entries))
            merged = WT.merge_gaps(entries)
            @test WT.merge_gaps(Entry[WT.merge_gaps(entries[1:k]); entries[(k + 1):end]]) ==
                  merged
            # the rule itself: no two results can merge, and each has the kinds and the
            # sources of the entries it holds
            parts(e) = Set(split(e.kind, '+'))
            @test all(1:(length(merged) - 1)) do i
                a, b = merged[i], merged[i + 1]
                a.stop < b.start || (a.stop == b.start && isdisjoint(parts(a), parts(b)))
            end
            @test all(merged) do m
                held = [e for e in entries if m.start <= e.start && e.stop <= m.stop]
                parts(m) == union(parts.(held)...) &&
                    (length(held) == 1 ? m.source == only(held).source :
                     filter(!isempty, split(m.source, ';')) ==
                     sort!(unique!(filter!(!isempty,
                        vcat((split(e.source, ';') for e in held)...)))))
            end
        end
    end

    @testset "Admissible starts at the ends of the time type" begin
        # Int8 times over the whole range of the type, no gap: C = 127, 77, 27
        s = QuantizedSeries(Int8[0, 0, 0, 0], Int8[-100, -50, 0, 27], 0)
        @test admissible_starts(s, [27, 77, 100, 127, 200]; mode = :exact) ==
              [3, 2, 1, 1, 0]
        # t_n + k observable: k = 100 from -100 alone, k = 127 likewise, k = 28 from
        # -100 and -50
        @test admissible_starts(s, [28, 100, 127, 128, 200]; mode = :elapsed) ==
              [2, 1, 1, 0, 0]
        # unsigned times with a step that does not divide a power of two
        u = QuantizedSeries([0, 0, 0, 0], UInt32[0, 3, 6, 12], 0;
            gaps = [(UInt32(7), UInt32(12))], step = 3)
        @test [(r.start, r.stop, r.positions) for r in WT.segment_table(u)] ==
              [(0, 7, 3), (12, 13, 1)]
        @test classify(UInt32[0, 0, 0, 0], u)[2][1:3] == [6, 3, 0]
        @test detect_gaps(UInt32[0, 3, 6, 12], 6; step = 3) == []
        @test detect_gaps(UInt8[0, 3, 6], 3; step = 3) == []
        @test detect_gaps(UInt32[0, 3, 6, 12], 3; step = 3) == [(7, 12)]
    end

    @testset "Expected counts under the admissible starts" begin
        # a ±1 walk with every tenth sample lost, d = 1. In :exact mode the count of
        # waits of k steps is w(k) p(k) in expectation, p the hitting-time law
        # (p(1) = 1/2, p(3) = 1/8, p(2) = 0): the waits of one step are independent
        # trials, those of three overlap by at most two steps
        rng = StableRNG(5)
        n = 200_000
        x = Vector{Union{Missing, Float64}}(cumsum(rand(rng, (-1.0, 1.0), n)))
        x[10:10:n] .= missing
        s = QuantizedSeries(x, 0)
        τ = waiting_times(s, 1)
        class = first(classify(τ, s))
        exact = empirical_distribution(τ, threshold(1, s), s, class; mode = :exact)
        count_of(d, k) = sum(d.counts[d.support .== k]; init = 0)
        w = admissible_starts(s, 1:3; mode = :exact)
        @test abs(count_of(exact, 1) / w[1] - 1 / 2) < 5 * sqrt(0.25 / w[1])
        @test abs(count_of(exact, 3) / w[3] - 1 / 8) <
              5 * sqrt(5 * (1 / 8) * (7 / 8) / w[3])
        @test count_of(exact, 2) == 0
        # in :elapsed mode a start beside a lost sample reaches +1 after two steps with
        # probability 1/4, although the law gives no wait of two steps: the admissible
        # starts say where a wait can be recorded, not how often it is
        elapsed = empirical_distribution(τ, threshold(1, s), s, class)
        w_e = admissible_starts(s, 2; mode = :elapsed)
        @test 0.02 < count_of(elapsed, 2) / w_e < 0.045
        # the :exact identity needs gaps that do not follow the observation times: on
        # an event-driven record (an arrival per time unit with probability 0.2,
        # independent values, δ = 0, p(1) = 0.2 / 2) it holds without detection, and
        # gaps detected at a cadence of four units raise the ratio to 0.1 / (1 - 0.8⁴),
        # a wait of one unit implying a spacing within the cadence
        rng = StableRNG(6)
        t = [u for u in 1:400_000 if rand(rng) < 0.2]
        events = raw_from(rand(rng, length(t)); times = t, unit = :second)
        function unit_ratio(s)
            τ = waiting_times(s, 0)
            d = empirical_distribution(τ, threshold(0, s), s; mode = :exact)
            w = admissible_starts(s, 1; mode = :exact)
            return count_of(d, 1) / w, w
        end
        ratio, w1 = unit_ratio(quantized_series(events, 12; detect = :none))
        @test abs(ratio - 0.1) < 5 * sqrt(3 * 0.1 * 0.9 / w1)
        ratio, w1 = unit_ratio(quantized_series(events, 12; cadence = 4))
        @test abs(ratio - 0.1 / (1 - 0.8^4)) < 5 * sqrt(3 * 0.17 * 0.83 / w1)
    end

    @testset "Admissible starts on regular records" begin
        # a complete regular record: N - k/Δ in both modes
        s = observed(zeros(Int, 9), 7 .+ 3 .* (0:8); step = 3)
        for mode in (:exact, :elapsed)
            @test admissible_starts(s, 3 .* (1:9); mode) == [8, 7, 6, 5, 4, 3, 2, 1, 0]
            @test admissible_starts(s, [1, 2, 4]; mode) == [0, 0, 0]
        end
        # a regular record in stretches: the :exact count is Σ (positions - k/Δ)₊, the
        # :elapsed one the number of pairs of observations k apart
        rng = StableRNG(7)
        for _ in 1:50
            Δ = rand(rng, (1, 4))
            present = unique!(sort!([1; rand(rng, 1:60, 40); 60]))
            times = Δ .* present
            s = observed(zeros(Int, length(times)), times; step = Δ)
            positions = [r.positions for r in WT.segment_table(s)]
            @test positions == [r.length for r in WT.segment_table(s)]
            ks = Δ .* (1:60)
            @test admissible_starts(s, ks; mode = :exact) ==
                  [sum(max(p - k ÷ Δ, 0) for p in positions) for k in ks]
            @test admissible_starts(s, ks; mode = :elapsed) ==
                  [count(t -> (t + k) in times, times) for k in ks]
        end
    end

    @testset "Censored sample of an event-driven record" begin
        # sessions of ten time units with an arrival at each unit with probability 0.2,
        # separated by closures of five; independent continuous values, δ = 0:
        # S(k) = E[1/(M + 1)], M ~ Binomial(k, 0.2), = (1 - 0.8^(k+1)) / (0.2 (k + 1))
        rng = StableRNG(20261203)
        sessions = 20_000
        t, x = Int[], Float64[]
        for j in 0:(sessions - 1), u in 0:9

            rand(rng) < 0.2 || continue
            push!(t, 15j + u)
            push!(x, rand(rng))
        end
        closures = [entry(15j + 10, 15j + 15, "session") for j in 0:(sessions - 2)]
        span = (0, 15 * (sessions - 1) + 10)
        function series(; kwargs...)
            return quantized_series(raw_from(x; times = t, unit = :second), 12;
                declared = closures, span, kwargs...)
        end
        law(k) = (1 - 0.8^(k + 1)) / (0.2 * (k + 1))
        # Kaplan–Meier with Greenwood errors from the distribution and the histogram
        function survival(s, kmax)
            τ = waiting_times(s, 0)
            class = first(classify(τ, s))
            d = empirical_distribution(τ, threshold(0, s), s, class; mode = :exact)
            c_times, c_counts = WT.censoring_counts(class, s, :exact)
            at_risk = sum(d.counts) + sum(c_counts[c_times .>= 1])
            S, greenwood = 1.0, 0.0
            out = Tuple{Float64, Float64}[]
            for k in 1:kmax
                events = sum(d.counts[d.support .== k])
                S *= 1 - events / at_risk
                greenwood += events / (at_risk * (at_risk - events))
                push!(out, (S, S * sqrt(greenwood)))
                at_risk -= events + sum(c_counts[c_times .== k])
            end
            return out
        end
        calendar = series(; detect = :none)
        @test calendar.gap_kinds == fill("session", sessions - 1)
        for (k, (S, se)) in enumerate(survival(calendar, 9))
            @test abs(S - law(k)) < 5se
        end
        # a cadence above every silence of the observed time detects nothing, whatever
        # the length of the closures: the declared calendar is the gap list
        @test series(; cadence = 100).gaps == calendar.gaps
        # a cadence of the length of a session leaves every silence beside an arrival
        # (at most nine instants) observed and detects the sessions without an
        # arrival, each one silence of ten instants; these bound no stretch that
        # holds an index, so the censored sample is that of the calendar
        whole = series(; cadence = 10)
        empty_sessions = [(15j, 15j + 10)
                          for j in 0:(sessions - 1) if !any(in(t), 15j .+ (0:9))]
        @test [g for (g, k) in zip(whole.gaps, whole.gap_kinds) if k == "detected"] ==
              empty_sessions
        @test !isempty(empty_sessions) && survival(whole, 9) == survival(calendar, 9)
        # the limit of detection on an event-driven record: a cadence of four marks the
        # silences inside the sessions and beside their bounds, whose starts follow the
        # arrivals, and the estimate falls short of the law by far more than its error
        marked = series(; cadence = 4)
        @test count(==("detected"), marked.gap_kinds) > length(empty_sessions)
        S5, se5 = survival(marked, 5)[5]
        @test law(5) - S5 > 5se5
        # elapsed mode: the record ends at the close of the last session
        none = fill(R, length(t))
        last_instant = span[2] - 1
        times_e, counts_e = WT.censoring_counts(none, calendar, :elapsed)
        @test maximum(times_e) == last_instant - t[1]
        @test sum(counts_e) == length(candidate_indices(calendar)) ==
              length(t) - (t[end] == last_instant)
    end

    @testset "Pipeline with a declared step and span" begin
        mktempdir() do dir
            # every sample of the span [0, 35) at step 5; the first two and the last two
            # are lost and declared
            write(joinpath(dir, "x.csv"), "t,value\n0,\n5,\n10,0\n15,1\n20,0\n25,\n30,\n")
            write(joinpath(dir, "holes.toml"),
                "span = [0, 35]\nkind = \"gap\"\nsource = \"loss table\"\n" *
                "intervals = [[0, 10], [25, 35]]\n")
            write(joinpath(dir, "span.toml"), "span = [0, 35]\n")
            function config(name; axis = "elapsed", mode = "elapsed", step = 5,
                    declared = "holes.toml", values = [1.0], root = name)
                path = joinpath(dir, name * ".toml")
                input = Dict{String, Any}("path" => "x.csv", "format" => "csv",
                    "value_column" => "value", "time_column" => "t",
                    "time_unit" => "second", "epoch_unit" => "second", "time_axis" => axis)
                step === nothing || (input["sampling_step"] = step)
                open(path, "w") do io
                    TOML.print(io,
                        Dict{String, Any}("input" => input,
                            "gaps" => Dict{String, Any}("declared" => declared,
                                "mode" => mode),
                            "quantization" => Dict{String, Any}("digits" => 0),
                            "thresholds" => Dict{String, Any}("mode" => "explicit",
                                "values" => values),
                            "algorithm" => Dict{String, Any}("reference_checks" => 0),
                            "output" => Dict{String, Any}("root" => "collections_" * root,
                                "format" => "csv")))
                end
                return path
            end
            settings = load_settings(config("clock"))
            @test settings.sampling_step == 5 && settings.gap_cadence == 5
            p = prepare(settings)
            s = p.series
            @test s.times == [10, 15, 20] && s.step == 5 && s.span == (0, 35)
            @test s.gaps == [(0, 10), (25, 35)] && s.gap_kinds == ["gap", "gap"]
            c = load_collection(generate(settings).dir)
            series = c.metadata["series"]
            @test c.metadata["schema"] == "waitingtimes-provenance/7"
            @test series["sampling_step"] == 5 && series["sampling_step_declared"]
            @test series["span"] == [0, 35] && series["span_declared"]
            @test series["n_segments"] == 1 && series["record_length"] == 3
            segments = CSV.read(joinpath(c.dir, "segments.csv"), DataFrame)
            @test names(segments) ==
                  ["start", "stop", "length", "positions", "kind_before", "kind_after"]
            @test (segments.start, segments.stop, segments.length, segments.positions) ==
                  ([10], [21], [3], [3])
            stored = WaitingTimes.Storage.load_series(c)
            @test stored.step == 5 && stored.span == (0, 35) && stored.gaps == s.gaps
            # δ = 1: the wait from t = 10 is 5; the index at t = 15 has no passage and
            # is censored at the last observable instant, t = 20
            d = distribution(c, 1.0)
            @test WT.support(d) == [5] && totals(d) == (1, 0, 1)
            ch = WaitingTimes.censoring_histogram(c, 1.0)
            @test ch.lower == [5] && ch.count == [1]
            @test occursin("positions", read(joinpath(c.dir, "README.md"), String))
            # a later session reads the stored series with the declared step and span,
            # extends the collection, and refuses a stored series that differs
            wider = load_settings(config("wider"; values = [1.0, 2.0], root = "clock"))
            extended = generate(wider)
            @test extended.id == c.id && extended.computed == ["2"]
            series_file = joinpath(c.dir, "series.csv")
            table = CSV.read(series_file, DataFrame)
            table.values[end] += 1
            CSV.write(series_file, table)
            widest = load_settings(config("widest"; values = [1.0, 2.0, 3.0], root = "clock"))
            err = try
                generate(widest)
                nothing
            catch e
                e
            end
            @test err isa ArgumentError && occursin("differs from the one stored", err.msg)
            # the same record in :exact mode
            exact = load_collection(generate(load_settings(config("exact";
                mode = "exact"))).dir)
            @test WaitingTimes.censoring_histogram(exact, 1.0).lower == [5]
            # the span alone: the lost samples are found by the spacing
            alone = prepare(load_settings(config("alone"; declared = "span.toml"))).series
            @test alone.gaps == [(0, 10), (21, 35)] && alone.span == (0, 35)
            @test alone.gap_kinds == ["detected", "detected"]
            # on the index axis the row ordinal is the lattice: step 1, the span over
            # the rows of the file, the declared gaps over the rows they cover
            index = prepare(load_settings(config("index"; axis = "index"))).series
            # without a declared step the index axis declares none either
            @test prepare(load_settings(config("index_auto"; axis = "index",
                step = nothing))).series.step === nothing
            @test index.times == [1, 2, 3] && index.step == 1 && index.span == (-1, 6)
            @test index.gaps == [(-1, 1), (4, 6)] && index.gap_kinds == ["gap", "gap"]
            ci = load_collection(generate(load_settings(config("index";
                axis = "index"))).dir)
            @test ci.metadata["series"]["sampling_step_declared"] &&
                  ci.metadata["series"]["span"] == [-1, 6]
            # the declared step enters the identity; without it the identifier is the
            # one of a configuration that never named the key
            auto = prepare(load_settings(config("auto"; step = "auto")))
            absent = prepare(load_settings(config("absent"; step = nothing)))
            @test auto.series_id == absent.series_id != p.series_id
            @test !haskey(absent.series_identity, "sampling_step")
            # undeclared, every time unit may hold a sample: the default cadence of one
            # unit marks the four units between consecutive samples
            @test absent.series.step === nothing &&
                  absent.series.gaps == auto.series.gaps ==
                  [(0, 10), (11, 15), (16, 20), (21, 25), (25, 35)]
            # a step the stamps do not follow and a span that does not hold the
            # observations are refused by the key and the file; a cadence below the
            # step and a bad value when the configuration is loaded
            message(f) =
                try
                    f()
                    ""
                catch e
                    e isa ArgumentError ? e.msg : rethrow()
                end
            @test occursin("[input] sampling_step = 4",
                message(() -> prepare(load_settings(config("off"; step = 4)))))
            write(joinpath(dir, "short_span.toml"), "span = [11, 35]\n")
            short = message(() -> prepare(load_settings(config("short";
                declared = "short_span.toml"))))
            @test occursin("span = [11, 35]", short) && occursin("short_span.toml", short)
            # a misspelt key of the gap file is named, not silently dropped
            write(joinpath(dir, "misspelt_span.toml"),
                "spans = [0, 35]\nintervals = [[11, 14]]\n")
            @test_logs (:warn, r"unknown keys") match_mode=:any prepare(
                load_settings(config("misspelt"; declared = "misspelt_span.toml")))
            # a file that is no gap file, here a configuration with its [gaps] section
            @test_throws ArgumentError prepare(load_settings(config("selfref";
                declared = "selfref.toml")))
            bad = replace(read(config("clock"), String), "[gaps]" => "[gaps]\ncadence = 2")
            write(joinpath(dir, "below.toml"), bad)
            @test_throws ArgumentError load_settings(joinpath(dir, "below.toml"))
            @test_throws ArgumentError load_settings(config("zero"; step = 0))
            @test_throws ArgumentError load_settings(config("word"; step = "hourly"))
            write(joinpath(dir, "bad_span.toml"), "span = [35, 0]\n")
            @test_throws ArgumentError prepare(load_settings(config("bad";
                declared = "bad_span.toml")))
        end
    end
end
