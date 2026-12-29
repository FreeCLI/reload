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

/// Reload's signature aesthetic surface background (Deep Spruce Mint).
enum string reloadSurfaceBg = "#0B1512";

/// Color depth tiers for human-readable stdout background gating.
enum ReloadColorDepth
{
    none,
    ansi16,
    ansi256,
    truecolor,
}

private ubyte clampByte(int v, int lo, int hi) @safe pure nothrow
{
    if (v < lo) return cast(ubyte) lo;
    if (v > hi) return cast(ubyte) hi;
    return cast(ubyte) v;
}

/// Quantize RGB strictly to xterm extended 256-color indices (16..255), never base 0..15.
ubyte rgbToAnsi256Extended(ubyte r, ubyte g, ubyte b) @safe pure nothrow
{
    static immutable int[6] cubeLevels = [0, 95, 135, 175, 215, 255];
    int nearestCubeIdx(int v)
    {
        int best = 0;
        int bestDist = int.max;
        foreach (i, lvl; cubeLevels)
        {
            int d = v - lvl;
            int dist = d * d;
            if (dist < bestDist)
            {
                bestDist = dist;
                best = cast(int) i;
            }
        }
        return best;
    }
    int ri = nearestCubeIdx(r), gi = nearestCubeIdx(g), bi = nearestCubeIdx(b);
    int cr = cubeLevels[ri], cg = cubeLevels[gi], cb = cubeLevels[bi];
    int cubeDist = (r - cr) * (r - cr) + (g - cg) * (g - cg) + (b - cb) * (b - cb);
    ubyte cubeIdx = cast(ubyte)(16 + 36 * ri + 6 * gi + bi);

    int avg = (cast(int) r + cast(int) g + cast(int) b) / 3;
    int grayStep = (avg - 8 + 5) / 10;
    if (grayStep < 0) grayStep = 0;
    if (grayStep > 23) grayStep = 23;
    int gv = 8 + grayStep * 10;
    int grayDist = (r - gv) * (r - gv) + (g - gv) * (g - gv) + (b - gv) * (b - gv);
    ubyte grayIdx = cast(ubyte)(232 + grayStep);

    ubyte chosen = (grayDist <= cubeDist) ? grayIdx : cubeIdx;
    if (chosen == 16 && (cast(int) r + cast(int) g + cast(int) b) > 12)
        chosen = (cast(int) r + cast(int) g + cast(int) b) >= 42 ? 233 : 232;
    return chosen < 16 ? 16 : chosen;
}

/// Detect light theme via PROHELP_THEME / RELOAD_THEME / COLORFGBG.
bool detectLightTheme() @safe
{
    import std.conv : to;
    import std.algorithm : canFind, startsWith;
    import std.process : environment;
    import std.string : split, strip;

    auto explicit = environment.get("RELOAD_THEME", "").strip().toLower();
    if (!explicit.length)
        explicit = environment.get("PROHELP_THEME", "").strip().toLower();
    if (explicit == "light") return true;
    if (explicit == "dark") return false;
    auto fgbg = environment.get("COLORFGBG", "").strip();
    if (fgbg.length)
    {
        foreach_reverse (part; fgbg.split(";"))
        {
            auto s = part.strip();
            if (!s.length) continue;
            try
            {
                int bg = s.to!int;
                if (bg == 7 || (bg >= 9 && bg <= 15)) return true;
                if ((bg >= 0 && bg <= 6) || bg == 8) return false;
            }
            catch (Exception) {}
            break;
        }
    }
    return false;
}

/// Detect active terminal color depth for stdout surface gating.
ReloadColorDepth detectReloadColorDepth(bool isTTY) @safe
{
    import std.algorithm : canFind, startsWith;
    import std.process : environment;
    import std.string : startsWith, strip;

    if (environment.get("NO_COLOR", "").length > 0)
        return ReloadColorDepth.none;
    if (environment.get("TERM", "") == "dumb")
        return ReloadColorDepth.none;
    bool forced = environment.get("FORCE_COLOR", "").length > 0 && environment.get("FORCE_COLOR", "") != "0";
    if (!forced && environment.get("CLICOLOR_FORCE", "").length > 0 && environment.get("CLICOLOR_FORCE", "") != "0")
        forced = true;
    if (!isTTY && !forced)
        return ReloadColorDepth.none;

    auto mode = environment.get("RELOAD_COLOR_MODE", "").strip().toLower();
    if (!mode.length)
        mode = environment.get("PROHELP_COLOR_MODE", "").strip().toLower();
    if (!mode.length)
        mode = environment.get("PLUSH_COLOR_MODE", "").strip().toLower();
    if (mode == "16" || mode == "ansi" || mode == "ansi16" || mode == "user16")
        return ReloadColorDepth.ansi16;
    if (mode == "256" || mode == "ansi256" || mode == "8bit")
        return ReloadColorDepth.ansi256;
    if (mode == "truecolor" || mode == "24bit" || mode == "24" || mode == "rgb" || mode == "themed")
        return ReloadColorDepth.truecolor;

    auto ct = environment.get("COLORTERM", "").toLower();
    if (ct.canFind("truecolor") || ct.canFind("24bit"))
        return ReloadColorDepth.truecolor;

    auto term = environment.get("TERM", "").toLower();
    if (term.length)
    {
        foreach (tok; ["direct", "truecolor", "kitty", "alacritty", "ghostty", "wezterm"])
            if (term.canFind(tok)) return ReloadColorDepth.truecolor;
        if (term.canFind("256color") || term.canFind("256"))
            return ReloadColorDepth.ansi256;
        foreach (tok; ["16color", "vt100", "vt220", "linux", "ansi", "xterm", "screen", "tmux", "rxvt"])
            if (term == tok || term.startsWith(tok ~ "-")) return ReloadColorDepth.ansi16;
    }
    foreach (v; ["WT_SESSION", "KITTY_WINDOW_ID", "WEZTERM_EXECUTABLE", "GHOSTTY_RESOURCES_DIR", "ALACRITTY_SOCKET", "KONSOLE_VERSION", "VTE_VERSION"])
        if (environment.get(v, "").length > 0) return ReloadColorDepth.truecolor;
    version (Windows)
        return ReloadColorDepth.truecolor;
    else
        return ReloadColorDepth.ansi16;
}

/// Build reload's `#0B1512` background SGR for `depth` (`""` in `none` and `ansi16`).
string reloadBgSgr(ReloadColorDepth depth, bool lightTheme = false) @safe pure
{
    import std.conv : to;

    if (depth != ReloadColorDepth.ansi256 && depth != ReloadColorDepth.truecolor)
        return "";
    ubyte r = 0x0B, g = 0x15, b = 0x12;
    if (lightTheme)
    {
        int avg = (cast(int) r + cast(int) g + cast(int) b) / 3;
        r = clampByte(246 + (cast(int) r - avg), 232, 253);
        g = clampByte(246 + (cast(int) g - avg), 232, 253);
        b = clampByte(246 + (cast(int) b - avg), 232, 253);
    }
    if (depth == ReloadColorDepth.ansi256)
        return "\x1b[48;5;" ~ rgbToAnsi256Extended(r, g, b).to!string ~ "m";
    return "\x1b[48;2;" ~ r.to!string ~ ";" ~ g.to!string ~ ";" ~ b.to!string ~ "m";
}

/// Paint human-readable stdout text with reload's `#0B1512` surface when >16-color mode is active.
string paintReloadSurface(string text, bool isTTY) @safe
{
    import std.array : appender;
    import std.string : endsWith, replace, split;

    if (!text.length)
        return text;
    auto depth = detectReloadColorDepth(isTTY);
    auto bgSgr = reloadBgSgr(depth, detectLightTheme());
    if (!bgSgr.length)
        return text;
    bool trailingNl = text.endsWith("\n");
    auto parts = text.split("\n");
    if (trailingNl && parts.length > 0 && parts[$ - 1].length == 0)
        parts.length -= 1;
    auto sb = appender!string();
    foreach (i, ln; parts)
    {
        sb.put(bgSgr);
        sb.put(ln.replace("\x1b[0m", "\x1b[0m" ~ bgSgr).replace("\x1b[m", "\x1b[m" ~ bgSgr));
        sb.put("\x1b[24m\x1b[K\x1b[0m");
        if (i + 1 < parts.length || trailingNl)
            sb.put("\n");
    }
    return sb.data;
}

/// Optionally emits a FreeCLI Component Output v1 JSONL notice to `FREECLI_UI_STREAM` when hosted inside Plush.
void maybeEmitComponentNotice(const EnvDiff d, bool dryRun) @trusted
{
    import std.file : append;
    import std.algorithm : canFind, startsWith;
    import std.process : environment;

    if (environment.get("FREECLI_UI_PROTOCOL", "") != "1")
        return;
    string stream = environment.get("FREECLI_UI_STREAM", "");
    if (stream.length == 0)
        return;
    try
    {
        JSONValue surface = JSONValue.emptyObject;
        surface["v"] = 1;
        surface["type"] = "surface";
        surface["background"] = reloadSurfaceBg;

        JSONValue notice = JSONValue.emptyObject;
        notice["v"] = 1;
        notice["type"] = "notice";
        notice["tone"] = d.hasChanges() ? (dryRun ? "info" : "ok") : "info";
        notice["text"] = formatSummaryLine(d, false, dryRun);
        append(stream, surface.toString() ~ "\n" ~ notice.toString() ~ "\n");
    }
    catch (Exception)
    {
    }
}

unittest
{
    import std.conv : to;
    import std.algorithm : canFind, startsWith;
    import std.process : environment;

    // 256-color quantization strictly avoids base 0..15.
    foreach (s; [[0,0,0],[11,21,18],[240,248,245],[255,255,255]])
        assert(rgbToAnsi256Extended(cast(ubyte) s[0], cast(ubyte) s[1], cast(ubyte) s[2]) >= 16);

    assert(reloadBgSgr(ReloadColorDepth.none) == "");
    assert(reloadBgSgr(ReloadColorDepth.ansi16) == "");
    auto bgTc = reloadBgSgr(ReloadColorDepth.truecolor, false);
    assert(bgTc == "\x1b[48;2;11;21;18m", bgTc);
    auto bg256 = reloadBgSgr(ReloadColorDepth.ansi256, false);
    assert(bg256.startsWith("\x1b[48;5;") && bg256[$ - 1] == 'm', bg256);
    int idx = bg256["\x1b[48;5;".length .. $ - 1].to!int;
    assert(idx >= 16 && idx <= 255);
    auto bgLight = reloadBgSgr(ReloadColorDepth.truecolor, true);
    assert(bgLight != bgTc && bgLight.startsWith("\x1b[48;2;2"), bgLight);

    auto savedMode = environment.get("RELOAD_COLOR_MODE", "");
    auto savedNc = environment.get("NO_COLOR", "");
    auto savedTerm = environment.get("TERM", "");
    scope (exit)
    {
        if (savedMode.length) environment["RELOAD_COLOR_MODE"] = savedMode; else environment.remove("RELOAD_COLOR_MODE");
        if (savedNc.length) environment["NO_COLOR"] = savedNc; else environment.remove("NO_COLOR");
        if (savedTerm.length) environment["TERM"] = savedTerm; else environment.remove("TERM");
    }
    environment.remove("NO_COLOR");
    environment.remove("TERM");
    environment["RELOAD_COLOR_MODE"] = "16";
    assert(paintReloadSurface("ok\n", true) == "ok\n");
    environment["RELOAD_COLOR_MODE"] = "truecolor";
    assert(paintReloadSurface("ok\n", false) == "ok\n");
    assert(paintReloadSurface("ok\n", true).canFind("\x1b[48;2;"));
    environment["TERM"] = "dumb";
    assert(paintReloadSurface("ok\n", true) == "ok\n");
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
