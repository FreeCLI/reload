module reload.envwrap;

import prohelp.termout;
import std.algorithm : canFind;
import std.array : split;
import std.file : exists, readText, thisExePath;
import std.path : buildNormalizedPath, buildPath, dirName;
import std.process : environment, spawnProcess, wait;
import std.string : replace, strip, toLower;

private string normalizePath(string p) @safe pure
{
    version (Windows)
    {
        return p.replace("/", `\`).toLower();
    }
    else
    {
        return p;
    }
}

private bool shimPointsTo(string shimExe, string selfExe) @trusted
{
    if (shimExe.length < 4)
        return false;
    string kdl = shimExe[0 .. $ - 4] ~ ".shim.kdl";
    if (!exists(kdl))
        return false;
    try
    {
        auto txt = readText(kdl).toLower();
        return txt.canFind(normalizePath(selfExe));
    }
    catch (Exception)
    {
        return false;
    }
}

/// Finds the first external `env` executable on PATH that is not this `reload` binary or its shim.
string findExternalEnvBinary(string selfExe) @trusted
{
    string normSelf = normalizePath(buildNormalizedPath(selfExe));
    version (Windows)
    {
        string coreutilsEnv = `C:\Program Files\coreutils\bin\env.exe`;
        if (exists(coreutilsEnv) && normalizePath(coreutilsEnv) != normSelf)
            return coreutilsEnv;
        char sep = ';';
        string[] names = ["env.exe", "env.com"];
    }
    else
    {
        char sep = ':';
        string[] names = ["env"];
    }

    string pathVar = environment.get("PATH", "");
    foreach (dir; pathVar.split(sep))
    {
        auto d = dir.strip();
        if (d.length == 0)
            continue;
        foreach (n; names)
        {
            auto cand = buildPath(d, n);
            if (!exists(cand))
                continue;
            string normCand = normalizePath(buildNormalizedPath(cand));
            if (normCand == normSelf)
                continue;
            version (Windows)
            {
                if (shimPointsTo(cand, selfExe))
                    continue;
            }
            return cand;
        }
    }
    return "";
}

/// Handles `env ...` wrapper dispatch: routes `env reload ...` to `onReload`,
/// otherwise forwards straight to the real underlying `env` executable.
int runAsEnv(string[] args, int delegate(string[]) onReload) @trusted
{
    if (args.length >= 1 && args[0].toLower() == "reload")
        return onReload(args[1 .. $]);

    string realEnv = findExternalEnvBinary(thisExePath());
    if (realEnv.length == 0)
    {
        stderr.writeln("reload (env wrapper): could not locate underlying `env` binary on PATH.");
        return 127;
    }

    try
    {
        auto pid = spawnProcess([realEnv] ~ args);
        return wait(pid);
    }
    catch (Exception e)
    {
        stderr.writeln("reload (env wrapper): failed to execute ", realEnv, ": ", e.msg);
        return 126;
    }
}
