module reload.app;

import prohelp.config : InterceptConfig;
import prohelp.console : prepareConsoleOutput;
import prohelp.intercept : interceptHelp;
import prohelp.termout;
import reload.diff : computeEnvDiff, diffToJson, formatHumanDiff, formatSummaryLine, maybeEmitComponentNotice, paintReloadSurface;
import reload.emit : emitShellScript, writeCmdApplyFile;
import reload.envwrap : runAsEnv;
import reload.model;
import reload.probes : runCompatProbe, runStatusCommand, runVerifyProbe;
import reload.winenv : currentProcessEnvMap, loadTargetEnvironment;
import reload.wrapper : runWrapperCommand;
import std.algorithm : canFind;
import std.process : environment;
import std.string : startsWith, strip, toLower;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow;
import tgc.gcobj;

enum appVersion = import("VERSION").strip;
enum helpSchema = import("help.kdl");

private bool shouldColor(bool isStderr = false) @trusted
{
    if (environment.get("NO_COLOR", "").length > 0)
        return false;
    if (environment.get("TERM", "") == "dumb")
        return false;
    version (Windows)
    {
        import core.sys.windows.windows : DWORD, GetConsoleMode, GetStdHandle, STD_ERROR_HANDLE, STD_OUTPUT_HANDLE;
        auto h = GetStdHandle(isStderr ? STD_ERROR_HANDLE : STD_OUTPUT_HANDLE);
        DWORD mode = 0;
        return h !is null && GetConsoleMode(h, &mode) != 0;
    }
    else
    {
        import core.sys.posix.unistd : isatty, STDERR_FILENO, STDOUT_FILENO;
        return isatty(isStderr ? STDERR_FILENO : STDOUT_FILENO) != 0;
    }
}

private ReloadOptions parseReloadOptions(string[] args, out string unknownFlag) @trusted
{
    ReloadOptions opts;
    opts.fromWrapper = environment.get("RELOAD_SHELL_WRAPPER", "") == "1";
    unknownFlag = "";

    for (size_t i = 0; i < args.length; i++)
    {
        auto a = args[i];
        if (a == "--clean")
            opts.clean = true;
        else if (a == "--path-only")
            opts.pathOnly = true;
        else if (a == "-q" || a == "--quiet")
            opts.quiet = true;
        else if (a == "--json" || a == "-json")
            opts.asJson = true;
        else if (a == "--diff" || a == "diff")
            opts.diffOnly = true;
        else if (a == "--summary-stderr")
            opts.summaryToStderr = true;
        else if (a.startsWith("--emit="))
        {
            string val = a["--emit=".length .. $];
            if (val.startsWith("cmd-file="))
            {
                opts.emitFormat = "cmd-file";
                opts.cmdFilePath = val["cmd-file=".length .. $];
            }
            else
            {
                opts.emitFormat = val.toLower();
            }
        }
        else if (a == "--emit" && i + 1 < args.length)
        {
            opts.emitFormat = args[++i].toLower();
        }
        else if (a.startsWith("-"))
        {
            unknownFlag = a;
            return opts;
        }
        else
        {
            unknownFlag = a;
            return opts;
        }
    }
    return opts;
}

int runReloadAction(string[] args) @trusted
{
    string unknown;
    auto opts = parseReloadOptions(args, unknown);
    if (unknown.length > 0)
    {
        stderr.writeln("reload: unknown option or argument '", unknown, "'. Run `reload -h` for usage.");
        return 2;
    }

    auto cur = currentProcessEnvMap();
    auto assembled = loadTargetEnvironment(cur, opts.clean);
    auto d = computeEnvDiff(cur, assembled.target, opts, assembled.userRegPathEntries);

    if (opts.emitFormat.length > 0)
    {
        if (opts.emitFormat == "cmd-file")
        {
            if (opts.cmdFilePath.length == 0)
            {
                stderr.writeln("reload: --emit=cmd-file=<path> requires a non-empty file path.");
                return 2;
            }
            writeCmdApplyFile(opts.cmdFilePath, d);
            if (!opts.quiet)
                stderr.writeln(formatSummaryLine(d, shouldColor(true), false));
            return 0;
        }

        auto allowed = ["json", "pwsh", "powershell", "nu", "nushell", "bash", "zsh", "sh", "fish", "cmd"];
        if (!allowed.canFind(opts.emitFormat))
        {
            stderr.writeln("reload: unsupported --emit format '", opts.emitFormat, "'.");
            return 2;
        }
        string script = emitShellScript(d, opts.emitFormat, formatSummaryLine(d, false, false));
        if (script.length > 0)
            writeln(script);
        if (opts.summaryToStderr && !opts.quiet)
            stderr.writeln(formatSummaryLine(d, shouldColor(true), false));
        return 0;
    }

    if (opts.asJson)
    {
        writeln(diffToJson(d, opts.diffOnly || !opts.fromWrapper).toPrettyString());
        return 0;
    }

    if (opts.diffOnly)
    {
        maybeEmitComponentNotice(d, true);
        bool color = shouldColor(false);
        writeln(paintReloadSurface(formatHumanDiff(d, color, true), color));
        return 0;
    }

    maybeEmitComponentNotice(d, !opts.fromWrapper);
    if (!opts.quiet)
    {
        bool color = shouldColor(false);
        writeln(paintReloadSurface(formatSummaryLine(d, color, !opts.fromWrapper), color));
    }

    if (!opts.fromWrapper && !opts.quiet)
    {
        bool color = shouldColor(false);
        writeln();
        writeln(paintReloadSurface(
            "Note: a standalone process cannot modify its parent shell directly.\n"
            ~ "Run `reload wrapper install` once so `reload` and `env reload` update your live shell.",
            color));
    }
    return 0;
}

int main(string[] args)
{
    CliLaunchSpec spec;
    spec.toolName = "Reload";
    return runCliWithLaunchWindow(spec, () => runReloadCli(args));
}

int runReloadCli(string[] args)
{
    prepareConsoleOutput();
    if (args.length >= 2 && args[1] == "--as-env")
        return runAsEnv(args[2 .. $], (string[] rest) => runReloadAction(rest));

    // Version flags (read from VERSION at compile time)
    if (args.length >= 2 && (args[1] == "-V" || args[1] == "--version"))
    {
        writeln("reload ", appVersion);
        return 0;
    }

    auto helpRes = interceptHelp(args, InterceptConfig.fromContent(helpSchema, "help.kdl").withVersion(appVersion));
    if (helpRes.consumed)
        return helpRes.exitCode;

    string[] rest = args.length > 1 ? args[1 .. $] : [];
    if (rest.length > 0)
    {
        string cmd = rest[0].toLower();
        bool asJson = rest.canFind("--json") || rest.canFind("-json");
        if (cmd == "wrapper")
            return runWrapperCommand(rest[1 .. $]);
        if (cmd == "status")
            return runStatusCommand(appVersion, asJson);
        if (cmd == "compat")
            return runCompatProbe(asJson);
        if (cmd == "verify")
            return runVerifyProbe(asJson);
    }

    return runReloadAction(rest);
}
