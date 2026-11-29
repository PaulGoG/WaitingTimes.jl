"""
Logging and progress: a terminal logger teed to a plain-text run log, and
progress bars that stay silent when the output is not a terminal.
"""
module Monitoring

using DocStringExtensions: TYPEDSIGNATURES
using Logging: ConsoleLogger, Debug, Info, Warn, with_logger
using LoggingExtras: FileLogger, MinLevelLogger, TeeLogger
using ProgressMeter: Progress
using TerminalLoggers: TerminalLogger

"""
$(TYPEDSIGNATURES)

Logging level of `:debug`, `:info` or `:warn`; any other symbol throws an `ArgumentError`.
"""
function log_level(level::Symbol)
    level === :debug && return Debug
    level === :info && return Info
    level === :warn && return Warn
    throw(ArgumentError("log level must be :debug, :info or :warn, got :$level"))
end

"""
$(TYPEDSIGNATURES)

Run `f()` with a logger that writes to the terminal (a `TerminalLogger` when
`stderr` is a TTY, else a plain `ConsoleLogger`) and appends plain text to
`log_path`, both at `level`. An error raised by `f` is written to the file
with its backtrace before it propagates, so that the log of a session states
why it stopped. Returns the value of `f()`.
"""
function with_run_logging(f, log_path::AbstractString; level::Symbol = :info)
    min_level = log_level(level)
    console = stderr isa Base.TTY ? TerminalLogger(stderr, min_level) :
              ConsoleLogger(stderr, min_level)
    io = open(log_path, "a")
    try
        file = MinLevelLogger(FileLogger(io), min_level)
        return with_logger(TeeLogger(console, file)) do
            try
                f()
            catch err
                # the console shows the error as it propagates; the file keeps it,
                # formatted, since the file logger prints an exception tuple raw
                with_logger(file) do
                    @error "stopped" error = sprint(showerror, err, catch_backtrace())
                end
                rethrow()
            end
        end
    finally
        close(io)
    end
end

"""
$(TYPEDSIGNATURES)

Progress bar over `n` steps labelled `desc`, enabled only when `stdout` is a
terminal.
"""
function run_progress(n::Integer; desc::AbstractString = "thresholds")
    return Progress(n; desc = desc * ": ", dt = 0.5, enabled = stdout isa Base.TTY)
end

end # module
