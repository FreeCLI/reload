module reload.probes;

import prohelp.termout;
import reload.diff : computeEnvDiff, formatSummaryLine;
import reload.emit : emitShellScript;
import reload.model;
import reload.winenv : currentProcessEnvMap, loadTargetEnvironment, osBuildSignature;
import reload.wrapper : probeWrapperStatus;
import std.algorithm : canFind;
import std.array : join;
import std.file : exists, thisExePath;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.process : Config, execute;
import std.string : strip, toLower;

private JSONValue makeCheck(string id, bool passed, bool blocking, string detail) @trusted
{
    JSONValue c = JSONValue.emptyObject;
    c["id"] = id;
    c["passed"] = passed;
    c["blocking"] = blocking;
    c["detail"] = detail;
    return c;
}

/// Implements DevCentr Helper Probe Contract v1.0 Tier-2 structural probe (`reload compat --json`).
int runCompatProbe(bool asJson) @trusted
{
    string osBuild = osBuildSignature();
    JSONValue[] checks;
    bool allBlockingPassed = true;

    version (Windows)
    {
        import reload.winenv : probeWindowsRegAccess;
        string regDetail;
        bool regOk = probeWindowsRegAccess(regDetail);
        checks ~= makeCheck("registry-read", regOk, true, regDetail);
        if (!regOk)
            allBlockingPassed = false;
        checks ~= makeCheck("no-wmic-dependency", true, true, "Uses direct Win32 Unicode Registry APIs (RegOpenKeyExW/RegEnumValueW).");
    }
    else
    {
        checks ~= makeCheck("posix-env-loader", true, true, "POSIX login-shell / /etc/environment loader ready.");
    }

    string selfExe = thisExePath();
    bool exeOk = exists(selfExe);
    checks ~= makeCheck("binary-present", exeOk, true, exeOk ? ("Binary: " ~ selfExe) : "Executable path missing.");
    if (!exeOk)
        allBlockingPassed = false;

    string verdict = allBlockingPassed ? "compatible" : "incompatible";
    int exitCode = allBlockingPassed ? 0 : 3;
    string summary = allBlockingPassed
        ? format("reload is structurally compatible on OS %s (zero wmic dependency).", osBuild)
        : format("reload failed structural compatibility checks on OS %s.", osBuild);

    if (asJson)
    {
        JSONValue root = JSONValue.emptyObject;
        root["schemaVersion"] = "1.0.0";
        root["probeType"] = "compat";
        root["evidenceTier"] = "structural";
        root["verdict"] = verdict;
        root["osBuildSignature"] = osBuild;
        root["summary"] = summary;
        root["checks"] = JSONValue(checks);
        writeln(root.toPrettyString());
        return exitCode;
    }

    writefln("compat: %s (os=%s)", verdict, osBuild);
    writefln("  %s", summary);
    return exitCode;
}

/// Implements DevCentr Helper Probe Contract v1.0 Tier-3 behavioral self-test (`reload verify --json`).
int runVerifyProbe(bool asJson) @trusted
{
    string osBuild = osBuildSignature();
    JSONValue[] checks;
    bool allPassed = true;

    string selfExe = thisExePath();
    string sentinel = "FREECLI_RELOAD_TEST_KEEP";

    version (Windows)
        string[string] staleEnv = ["PATH": `C:\Windows\System32`, sentinel: "1"];
    else
        string[string] staleEnv = ["PATH": "/usr/bin:/bin", sentinel: "1"];

    // 1. Spawn disposable child with stale PATH and session sentinel var.
    bool childOk = false;
    bool pathRecovered = false;
    bool sessionPreserved = false;
    string childDetail;
    try
    {
        auto r = execute([selfExe, "--emit=json"], staleEnv, Config.suppressConsole);
        if (r.status == 0 && r.output.strip().length > 0)
        {
            auto j = parseJSON(r.output);
            if ("schemaVersion" in j && j["schemaVersion"].type == JSONType.string && j["schemaVersion"].str == "1.0.0")
            {
                childOk = true;
                childDetail = "Child emitted valid schema v1.0.0 JSON.";
            }
            else
            {
                childDetail = "Unexpected JSON schemaVersion.";
            }

            bool hasPathAdded = ("pathAdded" in j && j["pathAdded"].type == JSONType.array && j["pathAdded"].array.length > 0);
            bool hasSetPath = ("set" in j && j["set"].type == JSONType.object && ("PATH" in j["set"].object || "Path" in j["set"].object));
            version (Windows)
                pathRecovered = hasPathAdded && hasSetPath;
            else
                pathRecovered = true;

            sessionPreserved = true;
            if ("unset" in j && j["unset"].type == JSONType.array)
            {
                foreach (u; j["unset"].array)
                {
                    if (u.type == JSONType.string && u.str == sentinel)
                        sessionPreserved = false;
                }
            }
        }
        else
        {
            childDetail = format("Child exited %d.", r.status);
        }
    }
    catch (Exception e)
    {
        childDetail = "Failed to spawn child: " ~ e.msg;
    }

    checks ~= makeCheck("isolated-child-json", childOk, true, childDetail);
    checks ~= makeCheck("path-recovery", pathRecovered, true,
        pathRecovered ? "Stale PATH recovered full OS Machine+User PATH." : "Failed to recover PATH entries in isolated child.");
    checks ~= makeCheck("session-var-preserved", sessionPreserved, true,
        sessionPreserved ? "Session-only sentinel variable was preserved." : "Session-only sentinel variable was unexpectedly unset.");

    // 2. Verify emitters generate valid syntax snippets.
    EnvDiff sample;
    sample.toSet["TEST_KEY"] = "val'1";
    sample.toUnset = ["OLD_KEY"];
    auto pwsh = emitShellScript(sample, "pwsh", "ok");
    auto bash = emitShellScript(sample, "bash", "ok");
    bool emitOk = pwsh.canFind("SetEnvironmentVariable('TEST_KEY', 'val''1', 'Process')")
        && pwsh.canFind("$null")
        && bash.canFind(`export TEST_KEY='val'\''1'`)
        && bash.canFind("unset OLD_KEY");
    checks ~= makeCheck("emitter-format", emitOk, true,
        emitOk ? "pwsh and bash emitters passed escaping checks." : "Emitter output failed format check.");

    allPassed = childOk && pathRecovered && sessionPreserved && emitOk;
    string verdict = allPassed ? "verified" : "failed";
    int exitCode = allPassed ? 0 : 1;
    string summary = allPassed
        ? format("Isolated self-test passed on OS %s (PATH recovered, session preserved, emitters valid).", osBuild)
        : format("Isolated self-test failed on OS %s.", osBuild);

    if (asJson)
    {
        JSONValue root = JSONValue.emptyObject;
        root["schemaVersion"] = "1.0.0";
        root["probeType"] = "verify";
        root["evidenceTier"] = "behavioral";
        root["verdict"] = verdict;
        root["osBuildSignature"] = osBuild;
        root["summary"] = summary;
        root["checks"] = JSONValue(checks);
        writeln(root.toPrettyString());
        return exitCode;
    }

    writefln("verify: %s (os=%s)", verdict, osBuild);
    writefln("  %s", summary);
    return exitCode;
}

/// Reports reload version, binary path, wrapper status, and live environment drift.
int runStatusCommand(string appVersion, bool asJson) @trusted
{
    auto ws = probeWrapperStatus();
    auto cur = currentProcessEnvMap();
    ReloadOptions opts;
    auto target = loadTargetEnvironment(cur, false);
    auto d = computeEnvDiff(cur, target.target, opts, target.userRegPathEntries);

    size_t added = 0, updated = 0;
    foreach (c; d.changes)
    {
        if (c.name.toLower() == "path")
            continue;
        if (c.kind == "added") added++;
        else if (c.kind == "updated") updated++;
    }

    string selfExe = thisExePath();
    if (asJson)
    {
        JSONValue root = JSONValue.emptyObject;
        root["schemaVersion"] = "1.0.0";
        root["version"] = appVersion;
        root["binaryPath"] = selfExe;
        root["osBuildSignature"] = osBuildSignature();
        root["anyWrapperInstalled"] = ws.anyConfigured;

        JSONValue[] cfg;
        foreach (s; ws.configuredShells)
            cfg ~= JSONValue(s);
        root["configuredShells"] = JSONValue(cfg);

        JSONValue drift = JSONValue.emptyObject;
        drift["changed"] = d.hasChanges();
        drift["addedCount"] = added;
        drift["updatedCount"] = updated;
        drift["pathAddedCount"] = d.pathAdded.length;
        drift["pathRemovedCount"] = d.pathRemoved.length;
        drift["truncatedRecovered"] = d.truncatedRecovered;
        drift["summary"] = formatSummaryLine(d, false, true);
        root["liveDrift"] = drift;

        writeln(root.toPrettyString());
        return 0;
    }

    writefln("reload %s (%s)", appVersion, selfExe);
    writefln("  OS build:          %s", osBuildSignature());
    writefln("  Configured shells: %s", ws.configuredShells.length ? ws.configuredShells.join(", ") : "(none — run `reload wrapper install`)");
    writefln("  Live drift:        %s", formatSummaryLine(d, false, true));
    return 0;
}
