module reload.winenv;

import reload.model;
import std.algorithm : canFind, sort;
import std.array : array, join, split;
import std.conv : to;
import std.process : environment;
import std.string : indexOf, replace, strip, toLower;

/// Keys that must never be unset even with `--clean`.
immutable string[] protectedEnvKeys = [
    "systemroot", "windir", "comspec", "userprofile", "username",
    "homedrive", "homepath", "appdata", "localappdata", "temp", "tmp",
    "systemdrive", "computername", "processor_architecture", "pathext", "path",
    "programdata", "programfiles", "programfiles(x86)", "programw6432",
    "commonprogramfiles", "commonprogramfiles(x86)", "commonprogramw6432",
    "public", "allusersprofile", "os", "number_of_processors",
    "home", "shell", "user", "term", "reload_shell_wrapper"
];

bool isProtectedEnvKey(string name) @safe pure
{
    string low = name.strip().toLower();
    foreach (k; protectedEnvKeys)
        if (k == low)
            return true;
    return false;
}

/// Normalizes a single PATH segment for case-insensitive deduplication on Windows
/// (strips trailing slashes except for drive roots like `C:\` or POSIX `/`).
string normalizePathSegmentForKey(string seg) @safe pure
{
    string s = seg.strip();
    if (s.length == 0)
        return "";
    version (Windows)
    {
        s = s.replace("/", `\`);
        while (s.length > 1 && s[$ - 1] == '\\')
        {
            if (s.length == 3 && s[1] == ':')
                break;
            s = s[0 .. $ - 1];
        }
        return s.toLower();
    }
    else
    {
        while (s.length > 1 && s[$ - 1] == '/')
            s = s[0 .. $ - 1];
        return s;
    }
}

/// Splits a PATH-like value into trimmed non-empty segments.
string[] splitPathList(string raw, char sep = ';') @safe pure
{
    string[] outList;
    foreach (part; raw.split(sep))
    {
        string trimmed = part.strip();
        if (trimmed.length > 0)
            outList ~= trimmed;
    }
    return outList;
}

/// Merges Machine and User PATH (or PATHEXT) preserving order and deduplicating cleanly.
string mergePathLists(string machineList, string userList, char sep = ';') @safe pure
{
    string[] merged;
    bool[string] seen;

    void addAll(string list)
    {
        foreach (part; splitPathList(list, sep))
        {
            string key = normalizePathSegmentForKey(part);
            if (key.length == 0)
                continue;
            if (key in seen)
                continue;
            seen[key] = true;
            merged ~= part;
        }
    }

    addAll(machineList);
    addAll(userList);
    return merged.join(sep.to!string);
}

/// Expands `%VAR%` references case-insensitively using `lookup` with cycle protection.
string expandPercentVars(string raw, const string[string] lookup, int maxDepth = 8) @safe pure
{
    string[string] lowerMap;
    foreach (k, v; lookup)
        lowerMap[k.toLower()] = v;

    string cur = raw;
    foreach (_; 0 .. maxDepth)
    {
        string next;
        size_t pos = 0;
        bool changed = false;

        while (pos < cur.length)
        {
            auto p1 = cur[pos .. $].indexOf('%');
            if (p1 < 0)
            {
                next ~= cur[pos .. $];
                break;
            }
            size_t start = pos + cast(size_t) p1;
            next ~= cur[pos .. start];
            auto p2 = cur[start + 1 .. $].indexOf('%');
            if (p2 < 0)
            {
                next ~= cur[start .. $];
                break;
            }
            size_t end = start + 1 + cast(size_t) p2;
            string token = cur[start + 1 .. end];
            if (token.length == 0)
            {
                // Keep literal %% as single % only if needed; preserve token as-is for round-tripping.
                next ~= "%%";
                pos = end + 1;
                continue;
            }
            string low = token.toLower();
            if (auto found = low in lowerMap)
            {
                // Guard self-reference loops like FOO=%FOO%;bar
                if ((*found).toLower().indexOf("%" ~ low ~ "%") < 0)
                {
                    next ~= *found;
                    changed = true;
                    pos = end + 1;
                    continue;
                }
            }
            next ~= cur[start .. end + 1];
            pos = end + 1;
        }

        cur = next;
        if (!changed)
            break;
    }
    return cur;
}

/// On Windows, resolves any remaining `%VAR%` tokens via Win32 `ExpandEnvironmentStringsW`.
string expandWithOsFallback(string raw, const string[string] lookup) @trusted
{
    string expanded = expandPercentVars(raw, lookup);
    version (Windows)
    {
        if (expanded.indexOf('%') >= 0)
        {
            import std.utf : toUTF16z, toUTF8;
            import core.sys.windows.windows : DWORD, ExpandEnvironmentStringsW;

            const(wchar)* src = toUTF16z(expanded);
            DWORD needed = ExpandEnvironmentStringsW(src, null, 0);
            if (needed > 0 && needed <= 65536)
            {
                auto buf = new wchar[needed];
                DWORD got = ExpandEnvironmentStringsW(src, buf.ptr, needed);
                if (got > 0 && got <= needed)
                {
                    size_t len = got;
                    if (len > 0 && buf[len - 1] == 0)
                        len--;
                    return toUTF8(buf[0 .. len]);
                }
            }
        }
    }
    return expanded;
}

/// Helper to look up a key case-insensitively in `map`, returning `true` if found along with its canonical key name.
bool findKeyCaseInsensitive(const string[string] map, string name, out string foundKey, out string foundVal) @safe pure
{
    if (auto p = name in map)
    {
        foundKey = name;
        foundVal = *p;
        return true;
    }
    string low = name.toLower();
    foreach (k, v; map)
    {
        if (k.toLower() == low)
        {
            foundKey = k;
            foundVal = v;
            return true;
        }
    }
    foundKey = null;
    foundVal = null;
    return false;
}

private void setCaseInsensitive(ref string[string] map, string key, string value) @safe pure
{
    string existingKey;
    string existingVal;
    if (findKeyCaseInsensitive(map, key, existingKey, existingVal))
    {
        map.remove(existingKey);
    }
    map[key] = value;
}

/// Holds the assembled target environment plus raw expanded User PATH entries for truncation detection.
struct AssembledEnv
{
    string[string] target;
    string[] userRegPathEntries;
}

/// Pure assembler turning Machine, User, and Volatile Registry entries into the desired process environment.
/// - Machine entries expand first against seeded OS vars + Machine raw values.
/// - Volatile and User entries expand against Machine + Volatile + User.
/// - `PATH` and `PATHEXT` are concatenated (`Machine` + `;` + `User`) and deduplicated.
/// - When `!clean`, active session-only variables not present in any Registry hive are preserved.
AssembledEnv assembleWindowsTargetEnv(
    const RawRegEntry[] machine,
    const RawRegEntry[] user,
    const RawRegEntry[] volatile_,
    const string[string] currentProcessEnv,
    bool clean
) @trusted
{
    AssembledEnv result;
    string[string] machineSeed;

    // Seed protected OS vars from current process env so %SystemRoot%, %USERPROFILE%, etc. always expand.
    foreach (k, v; currentProcessEnv)
    {
        if (isProtectedEnvKey(k))
            setCaseInsensitive(machineSeed, k, v);
    }

    // 1. Machine raw values (excluding PATH/PATHEXT which are merged separately)
    string machineRawPath = "";
    string machineRawPathext = "";
    string[string] machineNonPathRaw;
    foreach (e; machine)
    {
        string low = e.name.toLower();
        if (low == "path")
            machineRawPath = e.rawValue;
        else if (low == "pathext")
            machineRawPathext = e.rawValue;
        else
        {
            setCaseInsensitive(machineSeed, e.name, e.rawValue);
            setCaseInsensitive(machineNonPathRaw, e.name, e.rawValue);
        }
    }

    string[string] machineExpanded;
    foreach (k, v; machineSeed)
        setCaseInsensitive(machineExpanded, k, v);
    foreach (k, v; machineNonPathRaw)
        setCaseInsensitive(machineExpanded, k, expandWithOsFallback(v, machineSeed));

    string[string] combined = machineExpanded.dup;

    // 2. Volatile environment overrides Machine (non-PATH)
    foreach (e; volatile_)
    {
        string low = e.name.toLower();
        if (low == "path" || low == "pathext")
            continue;
        setCaseInsensitive(combined, e.name, e.rawValue);
    }

    // 3. User raw values override Machine/Volatile (except PATH/PATHEXT which concatenate)
    string userRawPath = "";
    string userRawPathext = "";
    string[string] userNonPathRaw;
    foreach (e; user)
    {
        string low = e.name.toLower();
        if (low == "path")
            userRawPath = e.rawValue;
        else if (low == "pathext")
            userRawPathext = e.rawValue;
        else
        {
            setCaseInsensitive(combined, e.name, e.rawValue);
            setCaseInsensitive(userNonPathRaw, e.name, e.rawValue);
        }
    }

    // Build final target map with expanded values
    string[string] target;
    foreach (k, v; machineExpanded)
        setCaseInsensitive(target, k, v);
    foreach (e; volatile_)
    {
        string low = e.name.toLower();
        if (low == "path" || low == "pathext")
            continue;
        setCaseInsensitive(target, e.name, expandWithOsFallback(e.rawValue, combined));
    }
    foreach (k, v; userNonPathRaw)
        setCaseInsensitive(target, k, expandWithOsFallback(v, combined));

    // Seed lookup with expanded non-PATH values so %LOCALAPPDATA% etc. resolve cleanly in PATH.
    string[string] pathLookup;
    foreach (k, v; combined)
        setCaseInsensitive(pathLookup, k, v);
    foreach (k, v; target)
        setCaseInsensitive(pathLookup, k, v);

    string expandedMachinePath = machineRawPath.length ? expandWithOsFallback(machineRawPath, pathLookup) : "";
    string expandedUserPath = userRawPath.length ? expandWithOsFallback(userRawPath, pathLookup) : "";
    result.userRegPathEntries = splitPathList(expandedUserPath, ';');

    string mergedPath = mergePathLists(expandedMachinePath, expandedUserPath, ';');
    if (mergedPath.length > 0)
    {
        setCaseInsensitive(target, "PATH", mergedPath);
        // Preserve existing process PATH key casing (e.g. "Path" vs "PATH") if present.
        string existingPathKey, existingPathVal;
        if (findKeyCaseInsensitive(currentProcessEnv, "PATH", existingPathKey, existingPathVal) && existingPathKey != "PATH")
        {
            target.remove("PATH");
            target[existingPathKey] = mergedPath;
        }
    }

    string expandedMachineExt = machineRawPathext.length ? expandWithOsFallback(machineRawPathext, pathLookup) : "";
    string expandedUserExt = userRawPathext.length ? expandWithOsFallback(userRawPathext, pathLookup) : "";
    string mergedExt = mergePathLists(expandedMachineExt, expandedUserExt, ';');
    if (mergedExt.length > 0)
        setCaseInsensitive(target, "PATHEXT", mergedExt);

    // 4. Preserve session-only variables not present in Registry unless `--clean`.
    if (!clean)
    {
        foreach (k, v; currentProcessEnv)
        {
            string ek, ev;
            if (!findKeyCaseInsensitive(target, k, ek, ev))
                target[k] = v;
        }
    }
    else
    {
        // Even with --clean, never remove protected OS keys.
        foreach (k, v; currentProcessEnv)
        {
            if (isProtectedEnvKey(k))
            {
                string ek, ev;
                if (!findKeyCaseInsensitive(target, k, ek, ev))
                    target[k] = v;
            }
        }
    }

    result.target = target;
    return result;
}

/// Returns current OS build signature (`<CurrentBuildNumber>.<UBR>` on Windows, `"posix"` otherwise).
string osBuildSignature() @trusted
{
    version (Windows)
    {
        import core.sys.windows.windows : DWORD, HKEY, HKEY_LOCAL_MACHINE, KEY_READ,
            ERROR_SUCCESS, RegCloseKey, RegOpenKeyExW, RegQueryValueExW, REG_DWORD, REG_SZ;
        import std.utf : toUTF16z, toUTF8;
        import std.format : format;

        HKEY hKey;
        if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, toUTF16z(`SOFTWARE\Microsoft\Windows NT\CurrentVersion`), 0, KEY_READ, &hKey) != ERROR_SUCCESS)
            return "windows-unknown";
        scope (exit) RegCloseKey(hKey);

        string buildNum = "";
        DWORD type = 0;
        DWORD size = 256;
        auto buf = new wchar[size / wchar.sizeof];
        if (RegQueryValueExW(hKey, toUTF16z("CurrentBuildNumber"), null, &type, cast(ubyte*) buf.ptr, &size) == ERROR_SUCCESS && type == REG_SZ)
        {
            size_t len = size / wchar.sizeof;
            if (len > 0 && buf[len - 1] == 0)
                len--;
            buildNum = toUTF8(buf[0 .. len]).strip();
        }

        DWORD ubr = 0;
        DWORD ubrSize = DWORD.sizeof;
        if (RegQueryValueExW(hKey, toUTF16z("UBR"), null, &type, cast(ubyte*) &ubr, &ubrSize) != ERROR_SUCCESS || type != REG_DWORD)
            ubr = 0;

        if (buildNum.length > 0)
            return format("%s.%u", buildNum, ubr);
        return "windows-unknown";
    }
    else
    {
        return "posix";
    }
}

version (Windows)
{
    import core.sys.windows.windows : DWORD, HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE,
        KEY_READ, ERROR_MORE_DATA, ERROR_NO_MORE_ITEMS, ERROR_SUCCESS,
        RegCloseKey, RegEnumValueW, RegOpenKeyExW, REG_EXPAND_SZ, REG_SZ;

    /// Reads all REG_SZ / REG_EXPAND_SZ values from a Windows Registry key using Unicode APIs.
    RawRegEntry[] readWindowsRegEnvKey(HKEY root, string subKey, string scopeName, out bool ok) @trusted
    {
        import std.utf : toUTF16z, toUTF8;

        RawRegEntry[] entries;
        ok = false;
        HKEY hKey;
        if (RegOpenKeyExW(root, toUTF16z(subKey), 0, KEY_READ, &hKey) != ERROR_SUCCESS)
            return entries;
        scope (exit) RegCloseKey(hKey);
        ok = true;

        wchar[] nameBuf = new wchar[16384];
        ubyte[] dataBuf = new ubyte[65536];

        for (DWORD index = 0; ; index++)
        {
            DWORD nameLen = cast(DWORD) nameBuf.length;
            DWORD dataLen = cast(DWORD) dataBuf.length;
            DWORD valType = 0;
            LONG rc = RegEnumValueW(hKey, index, nameBuf.ptr, &nameLen, null, &valType, dataBuf.ptr, &dataLen);
            if (rc == ERROR_MORE_DATA)
            {
                if (dataLen > dataBuf.length)
                    dataBuf.length = dataLen + 2;
                nameLen = cast(DWORD) nameBuf.length;
                dataLen = cast(DWORD) dataBuf.length;
                rc = RegEnumValueW(hKey, index, nameBuf.ptr, &nameLen, null, &valType, dataBuf.ptr, &dataLen);
            }
            if (rc == ERROR_NO_MORE_ITEMS)
                break;
            if (rc != ERROR_SUCCESS)
                continue;
            if (valType != REG_SZ && valType != REG_EXPAND_SZ)
                continue;

            string name = toUTF8(nameBuf[0 .. nameLen]);
            size_t wlen = dataLen / wchar.sizeof;
            const(wchar)[] wdata = (cast(const(wchar)*) dataBuf.ptr)[0 .. wlen];
            while (wdata.length > 0 && wdata[$ - 1] == 0)
                wdata = wdata[0 .. $ - 1];
            string val = toUTF8(wdata);
            if (name.length > 0)
                entries ~= RawRegEntry(name, val, valType == REG_EXPAND_SZ, scopeName);
        }
        return entries;
    }

    private alias LONG = int;

    /// Probes whether Machine and User environment Registry keys are readable.
    bool probeWindowsRegAccess(out string detail) @trusted
    {
        bool okMachine, okUser;
        auto m = readWindowsRegEnvKey(HKEY_LOCAL_MACHINE, `SYSTEM\CurrentControlSet\Control\Session Manager\Environment`, "machine", okMachine);
        auto u = readWindowsRegEnvKey(HKEY_CURRENT_USER, `Environment`, "user", okUser);
        if (okMachine && okUser)
        {
            import std.format : format;
            detail = format("Readable: Machine (%d keys) and User (%d keys).", m.length, u.length);
            return true;
        }
        detail = "Failed to open Machine or User environment Registry keys.";
        return false;
    }
}

/// Captures the current process environment map.
string[string] currentProcessEnvMap() @trusted
{
    string[string] env;
    foreach (k, v; environment.toAA())
        env[k] = v;
    return env;
}

/// Reads the live OS environment store and assembles the refreshed target environment.
AssembledEnv loadTargetEnvironment(const string[string] currentEnv, bool clean) @trusted
{
    version (Windows)
    {
        bool okM, okU, okV;
        auto machine = readWindowsRegEnvKey(HKEY_LOCAL_MACHINE, `SYSTEM\CurrentControlSet\Control\Session Manager\Environment`, "machine", okM);
        auto user = readWindowsRegEnvKey(HKEY_CURRENT_USER, `Environment`, "user", okU);
        auto vol = readWindowsRegEnvKey(HKEY_CURRENT_USER, `Volatile Environment`, "volatile", okV);
        return assembleWindowsTargetEnv(machine, user, vol, currentEnv, clean);
    }
    else
    {
        import std.file : exists, readText;
        import std.process : Config, execute;
        import std.string : splitLines;

        AssembledEnv res;
        string[string] target = currentEnv.dup;

        if (exists("/etc/environment"))
        {
            try
            {
                foreach (line; readText("/etc/environment").splitLines())
                {
                    auto s = line.strip();
                    if (s.length == 0 || s[0] == '#')
                        continue;
                    auto eq = s.indexOf('=');
                    if (eq > 0)
                    {
                        string k = s[0 .. eq].strip();
                        string v = s[eq + 1 .. $].strip();
                        if (v.length >= 2 && ((v[0] == '"' && v[$ - 1] == '"') || (v[0] == '\'' && v[$ - 1] == '\'')))
                            v = v[1 .. $ - 1];
                        target[k] = v;
                    }
                }
            }
            catch (Exception)
            {
            }
        }

        string sh = environment.get("SHELL", "/bin/sh");
        try
        {
            auto r = execute([sh, "-lc", "env -0"], null, Config.suppressConsole);
            if (r.status == 0)
            {
                foreach (entry; r.output.split('\0'))
                {
                    auto eq = entry.indexOf('=');
                    if (eq > 0)
                        target[entry[0 .. eq]] = entry[eq + 1 .. $];
                }
            }
        }
        catch (Exception)
        {
        }

        res.target = target;
        return res;
    }
}

unittest
{
    // Percent expansion with case-insensitivity and cycle safety
    string[string] vars = ["SystemRoot": `C:\Windows`, "SELF": `%SELF%;x`];
    assert(expandPercentVars(`%systemroot%\System32`, vars) == `C:\Windows\System32`);
    assert(expandPercentVars(`%SELF%`, vars) == `%SELF%`);

    // Path merge & dedup preserving order
    version (Windows)
    {
        string merged = mergePathLists(`C:\Windows\System32;C:\Tools\`, `c:\tools;C:\Users\me\.local\bin;;`);
        assert(merged == `C:\Windows\System32;C:\Tools\;C:\Users\me\.local\bin`);
    }
    else
    {
        string merged = mergePathLists("/usr/bin:/opt/tools/", "/opt/tools:/home/me/.local/bin::", ':');
        assert(merged == "/usr/bin:/opt/tools/:/home/me/.local/bin");
    }

    // Assemble Windows target env: Machine+User PATH merge, User overrides Machine, session preserved
    RawRegEntry[] mach = [
        RawRegEntry("PATH", `%SystemRoot%\System32;C:\Mach`, true, "machine"),
        RawRegEntry("SHARED", "from-machine", false, "machine"),
        RawRegEntry("ONLY_M", "m", false, "machine"),
    ];
    RawRegEntry[] usr = [
        RawRegEntry("PATH", `C:\UserBin;c:\mach`, false, "user"),
        RawRegEntry("SHARED", "from-user", false, "user"),
    ];
    RawRegEntry[] vol = [
        RawRegEntry("VOL_KEY", "v", false, "volatile"),
    ];
    string[string] cur = [
        "SystemRoot": `C:\Windows`,
        "PATH": `C:\Windows\System32`,
        "VIRTUAL_ENV": `C:\venv`,
    ];

    auto keep = assembleWindowsTargetEnv(mach, usr, vol, cur, false);
    assert(keep.target["SHARED"] == "from-user");
    assert(keep.target["ONLY_M"] == "m");
    assert(keep.target["VOL_KEY"] == "v");
    assert(keep.target["VIRTUAL_ENV"] == `C:\venv`);
    version (Windows)
    {
        assert(keep.target["PATH"] == `C:\Windows\System32;C:\Mach;C:\UserBin`);
    }
    else
    {
        assert(keep.target["PATH"] == `C:\Windows\System32;C:\Mach;C:\UserBin;c:\mach`);
    }
    assert(keep.userRegPathEntries.length == 2);

    auto cleaned = assembleWindowsTargetEnv(mach, usr, vol, cur, true);
    assert("VIRTUAL_ENV" !in cleaned.target);
    assert("SystemRoot" in cleaned.target);
}
