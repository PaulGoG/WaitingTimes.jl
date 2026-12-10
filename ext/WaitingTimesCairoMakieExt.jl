# Figure functions of the package: the methods of the functions declared and
# documented in src/WaitingTimes.jl.
module WaitingTimesCairoMakieExt

using CairoMakie: CairoMakie, @L_str, Axis, Figure, Legend, LineElement, PolyElement, Theme,
                  hist!, linkxaxes!, lines!, rich, save, scatter!, stairs!, superscript,
                  text!, vspan!, with_theme
using CairoMakie.Makie: RGBAf, to_color
using CairoMakie.Makie.MathTeXEngine: texfont
using WaitingTimes: WaitingTimes, QuantizedSeries, WaitingTimeDistribution, duration,
                    format_threshold, nsamples, probabilities, support, survival
using WaitingTimes.Provenance: write_toml

"Unicode superscript characters of the labels of the deprecated `decade_ticks`"
const SUPERSCRIPTS = Dict('-' => '⁻', '0' => '⁰', '1' => '¹', '2' => '²', '3' => '³',
    '4' => '⁴', '5' => '⁵', '6' => '⁶', '7' => '⁷', '8' => '⁸', '9' => '⁹')

function WaitingTimes.figure_theme()
    return Theme(
        fonts = (;
            regular = texfont(:text), bold = texfont(:bold), italic = texfont(:italic)),
        fontsize = 26,
        figure_padding = 10,
        linewidth = 3,
        markersize = 14,
        markerstrokewidth = 1.5,
        markerstrokecolor = :transparent,
        Axis = (
            spinewidth = 1.5,
            xticklabelsize = 22, yticklabelsize = 22,
            xgridstyle = :dash, ygridstyle = :dash,
            xgridcolor = (:grey, 0.12), ygridcolor = (:grey, 0.12),
            xminorticksvisible = false, yminorticksvisible = false,
            xtickalign = 1, ytickalign = 1,
            topspinevisible = true, rightspinevisible = true
        ),
        Legend = (framevisible = false, orientation = :horizontal, titlefont = :bold)
    )
end

"""
label of the tick at `10^p`: `1`, `10`, then `10` with the exponent as a superscript in
the font of the label
"""
function power_of_ten_label(p::Integer)
    p == 0 && return rich("1")
    p == 1 && return rich("10")
    return rich("10", superscript(replace(string(p), '-' => '−')))
end

function WaitingTimes.stroke_color(color; factor::Real = 0.6)
    0 < factor <= 1 || throw(ArgumentError("factor must lie in (0, 1], got $factor"))
    darker(c::RGBAf) = RGBAf(factor * c.r, factor * c.g, factor * c.b, c.alpha)
    c = to_color(color)   # a colour, or a vector of colours
    c isa RGBAf && return darker(c)
    c isa AbstractVector{<:RGBAf} && return darker.(c)
    throw(ArgumentError("stroke_color needs a colour, got $(repr(color))"))
end

function WaitingTimes.power_of_ten_ticks(lo::Integer, hi::Integer)
    lo <= hi || throw(ArgumentError("empty range of exponents: $lo > $hi"))
    return (10.0 .^ (lo:hi), [power_of_ten_label(p) for p in lo:hi])
end

function WaitingTimes.decade_ticks(lo::Integer, hi::Integer)
    Base.depwarn("`decade_ticks` is deprecated, use `power_of_ten_ticks`", :decade_ticks)
    lo <= hi || throw(ArgumentError("empty range of exponents: $lo > $hi"))
    label(p) = p == 0 ? "1" : p == 1 ? "10" : "10" * map(c -> SUPERSCRIPTS[c], string(p))
    return (10.0 .^ (lo:hi), [label(p) for p in lo:hi])
end

"exponents of the powers of ten that enclose the positive values `x`"
function enclosing_powers_of_ten(x)
    lo = floor(Int, log10(minimum(x)))
    hi = ceil(Int, log10(maximum(x)))
    return lo, max(hi, lo + 1)
end

"integer tick labels with thousands separated by spaces"
function integer_ticks(values)
    return [replace(string(round(Int, v)), r"(?<=\d)(?=(\d{3})+$)" => " ") for v in values]
end

"the count `n` grouped by thousands as the tick labels are, for math mode"
count_text(n::Integer) = replace(only(integer_ticks((n,))), " " => "\\ ")

"""
math-mode text of the exact value `q / 10^digits` of the integer `q`: its shortest
decimals, the whole part grouped by thousands, a leading `-` where negative; below
`10^-4` in magnitude a mantissa times a power of ten (the power alone for a mantissa of 1)
"""
function decimal_text(q::Integer, digits::Integer)
    q == 0 && return "0"
    sign = q < 0 ? "-" : ""
    figures = string(abs(big(q)))
    exponent = length(figures) - 1 - digits
    if exponent < -4
        lead = rstrip(figures, '0')
        mantissa = length(lead) == 1 ? String(lead) : lead[1:1] * "." * lead[2:end]
        return mantissa == "1" ? sign * "10^{$exponent}" :
               sign * mantissa * " \\times 10^{$exponent}"
    end
    whole, frac = divrem(abs(big(q)), big(10)^digits)
    fraction = rstrip(lpad(string(frac), digits, '0'), '0')
    grouped = replace(string(whole), r"(?<=\d)(?=(\d{3})+$)" => "\\ ")
    return sign * (isempty(fraction) ? grouped : grouped * "." * fraction)
end

function WaitingTimes.plot_series(s::QuantizedSeries; quantity_label::AbstractString = "",
        unit_label::AbstractString = "", max_points::Integer = 5_000, size = (900, 600))
    N = length(s)
    stride = max(1, N ÷ max_points)
    idx = 1:stride:N
    scale = 10.0^s.digits
    label = isempty(quantity_label) ? "Value" : uppercasefirst(quantity_label)
    ylabel = isempty(unit_label) ? label : label * " [" * unit_label * "]"
    fig = with_theme(WaitingTimes.figure_theme()) do
        fig = Figure(; size = size)
        ax = Axis(
            fig[1, 1]; xlabel = "Time [" * String(s.time_unit) * "]", ylabel = ylabel,
            xtickformat = integer_ticks)
        for (a, b) in s.gaps
            vspan!(ax, a, b; color = (:grey, 0.25))
        end
        lines!(ax, Float64.(s.times[idx]), Float64.(s.values[idx]) ./ scale; color = :black)
        if !isempty(s.gaps)
            covered = sum(b - a for (a, b) in s.gaps)
            share = round(100 * covered / max(duration(s), 1); digits = 1)
            Legend(fig[0, 1],
                [LineElement(; color = :black), PolyElement(; color = (:grey, 0.25))],
                [label, "$(length(s.gaps)) gaps, $share % of the record"])
        end
        fig
    end
    return fig
end

function WaitingTimes.plot_values(s::QuantizedSeries; quantity_label::AbstractString = "",
        unit_label::AbstractString = "", bins = :auto, size = (900, 600))
    scale = 10.0^s.digits
    q = sort(s.values)
    N = length(q)
    lo, hi = Int64(first(q)), Int64(last(q))
    edges = if bins === :auto
        iqr = q[clamp(round(Int, 0.75 * N), 1, N)] - q[clamp(round(Int, 0.25 * N), 1, N)]
        width = max(1, ceil(Int64, 2 * iqr / cbrt(N)), cld(hi - lo + 1, 200))
        (lo - 0.5):width:(hi + width - 0.5)
    else
        bins isa Integer && bins >= 1 ||
            throw(ArgumentError("bins must be :auto or a positive integer, got $bins"))
        range(lo - 0.5, hi + 0.5; length = bins + 1)
    end
    label = isempty(quantity_label) ? "Value" : uppercasefirst(quantity_label)
    xlabel = isempty(unit_label) ? label : label * " [" * unit_label * "]"
    # the median, exact: twice its value on the grid is the sum of the two central values
    # (one value counted twice where the count is odd), and an odd sum has one decimal more
    central = big(q[cld(N, 2)]) + big(q[N ÷ 2 + 1])
    median_text = iseven(central) ? decimal_text(central ÷ 2, s.digits) :
                  decimal_text(5 * central, s.digits + 1)
    return with_theme(WaitingTimes.figure_theme()) do
        fig = Figure(; size = size)
        ax = Axis(fig[1, 1]; xlabel = xlabel, ylabel = "Count", ytickformat = integer_ticks)
        hist!(ax, Float64.(q) ./ scale; bins = collect(edges) ./ scale,
            color = (:steelblue, 0.35), strokecolor = :steelblue4, strokewidth = 2.5)
        text!(ax, 0.97, 0.95; space = :relative, align = (:right, :top), fontsize = 21,
            text = L"$N = %$(count_text(N))$, median $%$(median_text)$")
        fig
    end
end

function WaitingTimes.plot_distribution(d::WaitingTimeDistribution; size = (1200, 600))
    nsamples(d) > 0 || throw(ArgumentError("the distribution is empty"))
    k = Float64.(support(d))
    p = probabilities(d)
    F = survival(d)
    keep = F .> 0
    unit = String(d.time_unit)
    # the unit is free text (the streaming method takes any symbol), so the label is a
    # plain string, which is not parsed and takes the room it always took; its k is the
    # italic k of the math alphabet (U+1D458), which the text font of the theme holds
    xlabel = "Waiting time \U1d458 [" * unit * "]"
    xlo, xhi = enclosing_powers_of_ten(k)
    plo, phi = enclosing_powers_of_ten(p)
    Flo, Fhi = any(keep) ? enclosing_powers_of_ten(F[keep]) : (-1, 0)
    # variables in math italic: LaTeX strings, one per line of the annotation
    annotation = (L"\delta = %$(format_threshold(d.delta))",
        L"$%$(count_text(nsamples(d)))$ waiting times",
        L"$%$(count_text(d.n_right_censored))$ right-censored")
    fig = with_theme(WaitingTimes.figure_theme()) do
        fig = Figure(; size = size)
        ax1 = Axis(fig[1, 1]; xlabel = xlabel, ylabel = L"P(\tau = k)",
            xscale = log10, yscale = log10,
            xticks = WaitingTimes.power_of_ten_ticks(xlo, xhi),
            yticks = WaitingTimes.power_of_ten_ticks(plo, min(phi, 0)))
        scatter!(ax1, k, p; color = :black, strokecolor = :black)
        # baselines 25 units apart below the upper right corner
        for (i, line) in enumerate(annotation)
            text!(ax1, 0.97, 0.97; text = line, space = :relative,
                align = (:right, :baseline), fontsize = 21, offset = (0, 4 - 25 * i))
        end
        ax2 = Axis(fig[1, 2]; xlabel = xlabel, ylabel = L"P(\tau > k)",
            xscale = log10, yscale = log10,
            xticks = WaitingTimes.power_of_ten_ticks(xlo, xhi),
            yticks = WaitingTimes.power_of_ten_ticks(Flo, min(Fhi, 0)))
        any(keep) && stairs!(ax2, k[keep], F[keep]; color = :black, step = :post)
        linkxaxes!(ax1, ax2)
        fig
    end
    return fig
end

function WaitingTimes.save_figure(path::AbstractString, fig; sidecar::AbstractDict,
        px_per_unit::Real = 4)
    mkpath(dirname(path))
    save(path, fig; px_per_unit = px_per_unit)
    write_toml(path * ".toml", sidecar)
    return path
end

end # module
