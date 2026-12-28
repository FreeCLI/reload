module reload.emit;

import reload.diff : diffToJson;
import reload.model;
import std.algorithm : sort;
import std.array : join;
import std.file : mkdirRecurse, write;
import std.json : JSONValue;
import std.path : dirName;
import std.string : replace, toLower;

/// Escapes a single-quoted PowerShell literal (`'` -> `''`).
string quotePwsh(string s) @safe pure
{
    return "'" ~ s.replace("'", "''") ~ "'";
}

/// Escapes a single-quoted POSIX shell literal (`'` -> `'\''`).
string quotePosix(string s) @safe pure
{
    return "'" ~ s.replace("'", `'\''`) ~ "'";
}

/// Escapes a single-quoted Fish literal (`\` -> `\\`, `'` -> `\'`).
string quoteFish(string s) @safe pure
{
    return "'" ~ s.replace(`\`, `\\`).replace("'", `\'`) ~ "'";
}

/// Escapes `%` as `%%` for safe `cmd.exe` batch file `set "K=V"` emission.
string escapeCmdBatchValue(string s) @safe pure
{
    return s.replace("%", "%%");
}

private string[] sortedKeys(const string[string] map) @safe pure
{
    string[] keys;
    foreach (k, _; map)
        keys ~= k;
    keys.sort!((a, b) => a.toLower() < b.toLower());
    return keys;
}

/// Emits shell-native commands to apply `d` into the parent shell's live environment.
string emitShellScript(const EnvDiff d, string formatName, string summaryLine) @trusted
{
    string fmt = formatName.toLower();
    if (fmt == "json")
        return diffToJson(d, false).toString();

    string[] lines;
    if (fmt == "pwsh" || fmt == "powershell")
    {
        foreach (k; sortedKeys(d.toSet))
            lines ~= "[System.Environment]::SetEnvironmentVariable(" ~ quotePwsh(k) ~ ", " ~ quotePwsh(d.toSet[k]) ~ ", 'Process')";
        foreach (k; d.toUnset)
            lines ~= "[System.Environment]::SetEnvironmentVariable(" ~ quotePwsh(k) ~ ", $null, 'Process')";
        return lines.join("\n");
    }

    if (fmt == "nu" || fmt == "nushell")
    {
        if (d.toSet.length > 0)
        {
            JSONValue obj = JSONValue.emptyObject;
            foreach (k; sortedKeys(d.toSet))
                obj[k] = d.toSet[k];
            lines ~= "load-env " ~ obj.toString();
        }
        foreach (k; d.toUnset)
            lines ~= "hide-env --ignore-errors " ~ JSONValue(k).toString();
        return lines.join("\n");
    }

    if (fmt == "bash" || fmt == "zsh" || fmt == "sh")
    {
        foreach (k; sortedKeys(d.toSet))
            lines ~= "export " ~ k ~ "=" ~ quotePosix(d.toSet[k]);
        foreach (k; d.toUnset)
            lines ~= "unset " ~ k;
        return lines.join("\n");
    }

    if (fmt == "fish")
    {
        foreach (k; sortedKeys(d.toSet))
            lines ~= "set -gx " ~ k ~ " " ~ quoteFish(d.toSet[k]);
        foreach (k; d.toUnset)
            lines ~= "set -e " ~ k;
        return lines.join("\n");
    }

    if (fmt == "cmd")
    {
        foreach (k; sortedKeys(d.toSet))
            lines ~= `set "` ~ k ~ "=" ~ escapeCmdBatchValue(d.toSet[k]) ~ `"`;
        foreach (k; d.toUnset)
            lines ~= `set "` ~ k ~ `="`;
        return lines.join("\r\n");
    }

    return "";
}

/// Writes a CRLF `.cmd` apply script to `path` for safe `call` execution inside `cmd.exe`.
void writeCmdApplyFile(string path, const EnvDiff d) @trusted
{
    auto parent = dirName(path);
    if (parent.length > 0)
        mkdirRecurse(parent);
    string body = "@echo off\r\n" ~ emitShellScript(d, "cmd", "") ~ "\r\n";
    write(path, body);
}

unittest
{
    EnvDiff d;
    d.toSet["FOO"] = "a'b";
    d.toSet["PATH"] = `C:\Program Files (x86)\Tool;C:\$Home`;
    d.toUnset = ["OLD_VAR"];

    auto pwsh = emitShellScript(d, "pwsh", "ok");
    import std.algorithm : canFind;
    assert(pwsh.canFind("'a''b'"));
    assert(pwsh.canFind("$null"));
    assert(pwsh.canFind("SetEnvironmentVariable('PATH'"));

    auto bash = emitShellScript(d, "bash", "ok");
    assert(bash.canFind(`export FOO='a'\''b'`));
    assert(bash.canFind("unset OLD_VAR"));

    auto fish = emitShellScript(d, "fish", "ok");
    assert(fish.canFind(`set -gx FOO 'a\'b'`));
    assert(fish.canFind("set -e OLD_VAR"));

    auto cmd = emitShellScript(d, "cmd", "ok");
    assert(cmd.canFind(`set "OLD_VAR="`));
}
