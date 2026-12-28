module reload.diff;

import reload.model;
import reload.winenv : findKeyCaseInsensitive, isProtectedEnvKey, normalizePathSegmentForKey, splitPathList;
import std.algorithm : canFind, sort;
import std.array : join;
import std.format : format;
import std.json : JSONValue;
import std.string : toLower;

/// Masks values of likely secret environment variables in human-readable diff output.
string redactDisplayValue(string name, string value) @safe pure
{
    if (value.length == 0)
        return value;
    string low = name.toLower();
    immutable string[] secretHints = [
        "secret", "token", "password", "passwd", "api_key", "apikey",
        "access_key", "private_key", "bw_session", "credential", "auth_key"
    ];
    foreach (h; secretHints)
        if (low.canFind(h))
            return "<redacted>";
    return value;
}

private char pathSep() @safe pure nothrow
{
    version (Windows)
        return ';';
    else
        return ':';
}

/// Computes structured environment diff between `currentEnv` and `targetEnv`.
EnvDiff computeEnvDiff(
    const string[string] currentEnv,
    const string[string] targetEnv,
    const ReloadOptions opts,
    const string[] userRegPathEntries = null
) @safe pure
{
    EnvDiff d;
    char sep = pathSep();

    string curPathKey, curPathVal;
    string tgtPathKey, tgtPathVal;
    findKeyCaseInsensitive(currentEnv, "PATH", curPathKey, curPathVal);
    findKeyCaseInsensitive(targetEnv, "PATH", tgtPathKey, tgtPathVal);

    d.oldPath = curPathVal;
    d.newPath = tgtPathVal;

    auto oldSegs = splitPathList(curPathVal, sep);
    auto newSegs = splitPathList(tgtPathVal, sep);
    bool[string] oldSet;
    bool[string] newSet;
    foreach (s; oldSegs)
        oldSet[normalizePathSegmentForKey(s)] = true;
    foreach (s; newSegs)
        newSet[normalizePathSegmentForKey(s)] = true;

    foreach (s; newSegs)
    {
        auto k = normalizePathSegmentForKey(s);
        if (k.length && (k !in oldSet))
            d.pathAdded ~= s;
    }
    foreach (s; oldSegs)
    {
        auto k = normalizePathSegmentForKey(s);
        if (k.length && (k !in newSet))
            d.pathRemoved ~= s;
    }

    version (Windows)
        d.pathChanged = (curPathVal.toLower() != tgtPathVal.toLower()) || d.pathAdded.length > 0 || d.pathRemoved.length > 0;
    else
        d.pathChanged = (curPathVal != tgtPathVal);

    // Detect recovery of User Registry PATH entries that were missing from the stale process PATH.
    foreach (ue; userRegPathEntries)
    {
        auto k = normalizePathSegmentForKey(ue);
        if (k.length && (k !in oldSet) && (k in newSet))
        {
            d.truncatedRecovered = true;
            break;
        }
    }

    if (opts.pathOnly)
    {
        if (d.pathChanged && tgtPathVal.length > 0)
        {
            string outKey = curPathKey.length ? curPathKey : (tgtPathKey.length ? tgtPathKey : "PATH");
            d.toSet[outKey] = tgtPathVal;
            d.changes ~= EnvChange(outKey, curPathVal, tgtPathVal, curPathKey.length ? "updated" : "added");
        }
        else
        {
            d.unchangedCount = currentEnv.length;
        }
        return d;
    }

    foreach (k, newVal; targetEnv)
    {
        bool isPath = (k.toLower() == "path");
        string oldKey, oldVal;
        bool existed = findKeyCaseInsensitive(currentEnv, k, oldKey, oldVal);
        if (!existed)
        {
            d.toSet[k] = newVal;
            d.changes ~= EnvChange(k, "", newVal, "added");
        }
        else if (isPath ? d.pathChanged : (oldVal != newVal))
        {
            string canonical = oldKey.length ? oldKey : k;
            d.toSet[canonical] = newVal;
            d.changes ~= EnvChange(canonical, oldVal, newVal, "updated");
        }
        else
        {
            d.unchangedCount++;
        }
    }

    if (opts.clean)
    {
        foreach (k, oldVal; currentEnv)
        {
            string tgtKey, tgtVal;
            if (!findKeyCaseInsensitive(targetEnv, k, tgtKey, tgtVal) && !isProtectedEnvKey(k))
            {
                d.toUnset ~= k;
                d.changes ~= EnvChange(k, oldVal, "", "removed");
            }
        }
    }

    d.changes.sort!((a, b) => a.name.toLower() < b.name.toLower());
    d.toUnset.sort!((a, b) => a.toLower() < b.toLower());
    return d;
}

/// Concise single-line human summary of an environment reload or dry-run diff.
string formatSummaryLine(const EnvDiff d, bool color = false, bool dryRun = false) @safe pure
{
    size_t added = 0, updated = 0, removed = 0;
    foreach (c; d.changes)
    {
        if (c.name.toLower() == "path")
            continue;
        if (c.kind == "added") added++;
        else if (c.kind == "updated") updated++;
        else if (c.kind == "removed") removed++;
    }

    if (!d.hasChanges())
        return color ? "\x1b[2mEnvironment is already up to date.\x1b[0m" : "Environment is already up to date.";

    string[] parts;
    if (d.pathAdded.length > 0)
        parts ~= format("+%d PATH entr%s", d.pathAdded.length, d.pathAdded.length == 1 ? "y" : "ies");
    if (d.pathRemoved.length > 0)
        parts ~= format("-%d PATH entr%s", d.pathRemoved.length, d.pathRemoved.length == 1 ? "y" : "ies");
    if (d.pathChanged && d.pathAdded.length == 0 && d.pathRemoved.length == 0)
        parts ~= "PATH reordered";
    if (added > 0)
        parts ~= format("+%d var%s", added, added == 1 ? "" : "s");
    if (updated > 0)
        parts ~= format("%d var%s updated", updated, updated == 1 ? "" : "s");
    if (removed > 0)
        parts ~= format("-%d var%s removed", removed, removed == 1 ? "" : "s");

    string verb = dryRun ? "Pending changes" : "Reloaded environment";
    string extra = d.truncatedRecovered ? "; recovered missing User PATH" : "";
    string body = format("%s (%s%s)", verb, parts.join(", "), extra);
    return color ? ("\x1b[32m" ~ verb ~ "\x1b[0m (" ~ parts.join(", ") ~ extra ~ ")") : body;
}

/// Multi-line human-readable diff report.
string formatHumanDiff(const EnvDiff d, bool color = false, bool dryRun = false) @safe pure
{
    string[] lines;
    lines ~= formatSummaryLine(d, color, dryRun);
    if (!d.hasChanges())
        return lines.join("\n");

    if (d.pathAdded.length > 0 || d.pathRemoved.length > 0)
    {
        lines ~= "";
        lines ~= color ? "\x1b[1mPATH changes:\x1b[0m" : "PATH changes:";
        foreach (p; d.pathAdded)
            lines ~= (color ? "  \x1b[32m+ " : "  + ") ~ p ~ (color ? "\x1b[0m" : "");
        foreach (p; d.pathRemoved)
            lines ~= (color ? "  \x1b[31m- " : "  - ") ~ p ~ (color ? "\x1b[0m" : "");
    }

    EnvChange[] nonPath;
    foreach (c; d.changes)
        if (c.name.toLower() != "path")
            nonPath ~= c;

    if (nonPath.length > 0)
    {
        lines ~= "";
        lines ~= color ? "\x1b[1mVariable changes:\x1b[0m" : "Variable changes:";
        foreach (c; nonPath)
        {
            if (c.kind == "added")
                lines ~= (color ? "  \x1b[32m+ " : "  + ") ~ c.name ~ "=" ~ redactDisplayValue(c.name, c.newValue) ~ (color ? "\x1b[0m" : "");
            else if (c.kind == "removed")
                lines ~= (color ? "  \x1b[31m- " : "  - ") ~ c.name ~ (color ? "\x1b[0m" : "");
            else
                lines ~= (color ? "  \x1b[33m~ " : "  ~ ") ~ c.name ~ ": " ~ redactDisplayValue(c.name, c.oldValue) ~ " -> " ~ redactDisplayValue(c.name, c.newValue) ~ (color ? "\x1b[0m" : "");
        }
    }
    return lines.join("\n");
}

/// Serializes an EnvDiff to structured JSON matching reload's schema v1.0.0.
JSONValue diffToJson(const EnvDiff d, bool dryRun = false) @trusted
{
    JSONValue root = JSONValue.emptyObject;
    root["schemaVersion"] = "1.0.0";
    root["dryRun"] = dryRun;
    root["changed"] = d.hasChanges();
    root["pathChanged"] = d.pathChanged;
    root["truncatedRecovered"] = d.truncatedRecovered;
    root["unchangedCount"] = d.unchangedCount;
    root["summary"] = formatSummaryLine(d, false, dryRun);

    JSONValue setObj = JSONValue.emptyObject;
    foreach (k, v; d.toSet)
        setObj[k] = v;
    root["set"] = setObj;

    JSONValue[] unsetArr;
    foreach (k; d.toUnset)
        unsetArr ~= JSONValue(k);
    root["unset"] = JSONValue(unsetArr);

    JSONValue[] addedArr;
    foreach (p; d.pathAdded)
        addedArr ~= JSONValue(p);
    root["pathAdded"] = JSONValue(addedArr);

    JSONValue[] removedArr;
    foreach (p; d.pathRemoved)
        removedArr ~= JSONValue(p);
    root["pathRemoved"] = JSONValue(removedArr);

    JSONValue[] chArr;
    foreach (c; d.changes)
    {
        JSONValue o = JSONValue.emptyObject;
        o["name"] = c.name;
        o["kind"] = c.kind;
        o["oldValue"] = c.oldValue;
        o["newValue"] = c.newValue;
        chArr ~= o;
    }
    root["changes"] = JSONValue(chArr);
    return root;
}

/// Optionally emits a FreeCLI Component Output v1 JSONL notice to `FREECLI_UI_STREAM` when hosted inside Plush.
void maybeEmitComponentNotice(const EnvDiff d, bool dryRun) @trusted
{
    import std.file : append;
    import std.process : environment;

    if (environment.get("FREECLI_UI_PROTOCOL", "") != "1")
        return;
    string stream = environment.get("FREECLI_UI_STREAM", "");
    if (stream.length == 0)
        return;
    try
    {
        JSONValue notice = JSONValue.emptyObject;
        notice["v"] = 1;
        notice["kind"] = "notice";
        notice["tone"] = d.hasChanges() ? (dryRun ? "info" : "ok") : "info";
        notice["body"] = formatSummaryLine(d, false, dryRun);
        append(stream, notice.toString() ~ "\n");
    }
    catch (Exception)
    {
    }
}

unittest
{
    version (Windows)
    {
        string[string] cur = ["PATH": `C:\Windows\System32`, "FOO": "1", "SESSION": "keep"];
        string[string] tgt = ["PATH": `C:\Windows\System32;C:\UserBin`, "FOO": "2", "BAR": "3", "SESSION": "keep"];
        ReloadOptions opts;
        auto d = computeEnvDiff(cur, tgt, opts, [`C:\UserBin`]);
        assert(d.hasChanges());
        assert(d.pathAdded == [`C:\UserBin`]);
        assert(d.truncatedRecovered);
        assert(d.toSet["FOO"] == "2");
        assert(d.toSet["BAR"] == "3");
        assert(d.toUnset.length == 0);
    }
    else
    {
        string[string] cur = ["PATH": "/usr/bin:/bin", "FOO": "1", "SESSION": "keep"];
        string[string] tgt = ["PATH": "/usr/bin:/bin:/home/me/.local/bin", "FOO": "2", "BAR": "3", "SESSION": "keep"];
        ReloadOptions opts;
        auto d = computeEnvDiff(cur, tgt, opts, ["/home/me/.local/bin"]);
        assert(d.hasChanges());
        assert(d.pathAdded == ["/home/me/.local/bin"]);
        assert(d.truncatedRecovered);
        assert(d.toSet["FOO"] == "2");
        assert(d.toSet["BAR"] == "3");
        assert(d.toUnset.length == 0);
    }
}
