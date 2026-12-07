# Series at the full width of the time type, and arguments outside the range of
# the time type. The expected values are those version 0.8.0 computed on the
# same series, each also derivable by hand from the definitions.

@testset "Full width and input checks" begin
    E, R = WT.CLASS_EXACT, WT.CLASS_RIGHT_CENSORED
    brief(d) = (d.support, d.counts, d.n_exact, d.n_gap_crossing, d.n_right_censored)
    tmax = typemax(Int64)

    @testset "One stretch of more than typemax(Int64) instants" begin
        s = QuantizedSeries([0, 5], Int64[typemin(Int64), -1], 0)
        τ = waiting_times(s, 5)
        @test τ == [tmax, 0]
        @test classify(τ, s) == (UInt8[E, R], [tmax, 0], [tmax, 0])
        for mode in (:elapsed, :exact)
            @test brief(empirical_distribution(τ, threshold(5, s), s; mode)) ==
                  ([tmax], [1], 1, 0, 0)
            @test admissible_starts(s, 1; mode) == 1
            @test admissible_starts(s, tmax; mode) == 1
        end
        @test WT.censoring_counts(first(classify(τ, s)), s, :exact) == (Int64[], Int[])
        @test WT.segment_lengths(s) == [2]
        # the number of lattice instants does not fit an Int64
        @test_throws OverflowError WT.segment_table(s)
    end

    @testset "Unsigned times beyond typemax(Int64)" begin
        far = UInt64(10)^19
        s = QuantizedSeries([0, 5], UInt64[0, far], 0)
        τ = waiting_times(s, 5)
        @test τ == UInt64[far, 0]
        @test classify(τ, s) == (UInt8[E, R], UInt64[far, 0], UInt64[far, 0])
        for mode in (:elapsed, :exact)
            @test brief(empirical_distribution(τ, threshold(5, s), s; mode)) ==
                  (UInt64[far], [1], 1, 0, 0)
            @test admissible_starts(s, 1; mode) == 1
        end
        @test WT.censoring_counts(first(classify(τ, s)), s, :exact) == (UInt64[], Int[])
        @test WT.segment_lengths(s) == [2]
        @test_throws Union{OverflowError, InexactError} WT.segment_table(s)
    end

    @testset "Record ending at typemax" begin
        s = QuantizedSeries(Int32[1, 2, 3], [0, 1, tmax], 0)
        τ = waiting_times(s, 5)
        @test τ == [0, 0, 0]
        @test classify(τ, s) == (UInt8[R, R, R], [tmax, tmax - 1, 0], [tmax, tmax, 0])
        for mode in (:elapsed, :exact)
            @test brief(empirical_distribution(τ, threshold(5, s), s; mode)) ==
                  (Int64[], Int[], 0, 0, 2)
        end
        @test WT.censoring_counts(first(classify(τ, s)), s, :exact) ==
              ([tmax - 1, tmax], [1, 1])
        @test admissible_starts(s, [1, tmax - 1, tmax]; mode = :exact) == [2, 2, 1]
        @test admissible_starts(s, [1, tmax - 1, tmax]; mode = :elapsed) == [2, 2, 1]
        @test WT.segment_lengths(s) == [3]
        @test_throws OverflowError WT.segment_table(s)

        s = QuantizedSeries([0, 0], [tmax - 1, tmax], 0)
        τ = waiting_times(s, 5)
        @test classify(τ, s) == (UInt8[R, R], [1, 0], [tmax, 0])
        @test WT.censoring_counts(first(classify(τ, s)), s, :exact) == ([1], [1])
        @test WT.segment_lengths(s) == [2]
        @test_throws OverflowError WT.segment_table(s)
    end

    @testset "Kolmogorov–Smirnov distance on supports beyond typemax(Int64)" begin
        δ = threshold(5, QuantizedSeries([0, 5], [0, 5], 0))
        point(k) = WT.WaitingTimeDistribution{UInt64}(δ, :sample, :elapsed, UInt64[k], [1],
            [1.0], [1.0], 1, 1, 0, 0)
        a, b = point(UInt64(10)^19), point(UInt64(5))
        @test WT.ks_distance(a, a) == 0.0
        @test WT.ks_distance(a, b) == 1.0
        @test WT.ks_distance(b, a) == 1.0
    end

    @testset "Arguments beyond the time type are refused by name" begin
        sU = QuantizedSeries([0, 5], UInt64[0, 10], 0)
        τ = waiting_times(sU, 5)
        @test_throws ArgumentError empirical_distribution(τ, threshold(5, sU), sU;
            horizon = typemax(UInt64))
        @test brief(empirical_distribution(τ, threshold(5, sU), sU; horizon = tmax)) ==
              (UInt64[10], [1], 1, 0, 0)
        @test_throws ArgumentError detect_gaps(Int8[-100, 100], 200; step = 200)
        @test detect_gaps(Int8[-100, 100], 100; step = 100) == [(-99, 100)]
        @test_throws ArgumentError detect_gaps(Int8[127], 1; span = (0, 128))
        @test_throws ArgumentError detect_gaps(UInt8[0, 10], 5; declared = [(0, 256)])
        @test_throws ArgumentError QuantizedSeries([0, 0], UInt8[0, 10], 0; step = -1)
        @test_throws ArgumentError QuantizedSeries([0, 0], Int8[0, 10], 0; step = 200)
        @test_throws ArgumentError QuantizedSeries([0, 0], UInt8[0, 10], 0; span = (-1, 20))
        s8 = QuantizedSeries([0, 0], UInt8[0, 10], 0)
        @test_throws ArgumentError declare_gaps(s8, [(-1, 5)])
        @test_throws ArgumentError declare_gaps(s8, [(1, 300)])
        # the message names the argument
        err = try
            QuantizedSeries([0, 0], Int8[0, 10], 0; step = 200)
        catch e
            e
        end
        @test err isa ArgumentError && occursin("step", err.msg) && occursin("200", err.msg)
    end

    @testset "Input checks" begin
        s = QuantizedSeries([0, 0], [0, 10], 0)
        @test_throws ArgumentError declare_gaps(s, [(2, 5)]; kind = "detected+hole")
        @test_throws ArgumentError declare_gaps(s, [(2, 5)]; kind = "detected")
        @test_throws ArgumentError detect_gaps([10, 5, 20], 1)
        @test_throws ArgumentError detect_gaps([10, 10, 20], 1)
        @test_throws ArgumentError classify([-1, 0], s)
        @test_throws DimensionMismatch WT.censoring_counts(UInt8[R], s, :exact)
        @test_throws DimensionMismatch WT.censoring_counts(UInt8[R, R, R], s, :exact)
    end

    @testset "Gap share on the span of the model" begin
        values, times = zeros(Int, 5), [0, 1, 2, 6, 7]
        plain = QuantizedSeries(values, times, 0; gaps = [(3, 6)])
        spanned = QuantizedSeries(values, times, 0; gaps = [(3, 6)], span = (0, 8))
        @test WT.describe(plain).gap_share == 3 / 8
        @test WT.describe(spanned).gap_share == 3 / 8
    end
end
