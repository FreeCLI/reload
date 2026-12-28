module reload.wrapper;

import prohelp.termout;
import std.algorithm : canFind;
import std.array : join;
import std.file : append, exists, mkdirRecurse, readText, remove, write;
import std.json : JSONValue;
import std.path : baseName, buildPath, dirName;
import std.process : environment;
import std.string : indexOf, strip, stripLeft, toLower;

enum blockStart = "# >>> freecli-reload wrapper >>>";
enum blockEnd = "# <<< freecli-reload wrapper <<<";

struct WrapperStatus
{
    string[] supportedShells;
    string[] configuredShells;
    string[string] snippetPaths;
    string[string] rcPaths;
    bool anyConfigured;
}

string homeDir() @trusted
{
    return environment.get("HOME", environment.get("USERPROFILE", "."));
}

string configDir() @trusted
{
    return buildPath(homeDir(), ".config", "freecli-reload");
}

string snippetPath(string shell) @trusted
{
    if (shell == "pwsh")
        return buildPath(configDir(), "wrapper.pwsh.ps1");
    if (shell == "cmd")
        return buildPath(configDir(), "reload.cmd");
    return buildPath(configDir(), "wrapper." ~ shell);
}

private string nushellConfigDir() @trusted
{
    if (auto xdg = environment.get("XDG_CONFIG_HOME", ""))
        if (xdg.length)
            return buildPath(xdg, "nushell");
    version (Windows)
    {
        if (auto appdata = environment.get("APPDATA", ""))
            if (appdata.length)
                return buildPath(appdata, "nushell");
    }
    return buildPath(homeDir(), ".config", "nushell");
}

private string pwshProfilePath() @trusted
{
    version (Windows)
    {
        auto docs = environment.get("USERPROFILE", homeDir());
        auto ps7 = buildPath(docs, "Documents", "PowerShell", "Microsoft.PowerShell_profile.ps1");
        auto winPs = buildPath(docs, "Documents", "WindowsPowerShell", "Microsoft.PowerShell_profile.ps1");
        if (exists(dirName(ps7)) || !exists(dirName(winPs)))
            return ps7;
        return winPs;
    }
    else
    {
        return buildPath(homeDir(), ".config", "powershell", "Microsoft.PowerShell_profile.ps1");
    }
}

string rcPathFor(string shell) @trusted
{
    auto home = homeDir();
    if (shell == "bash") return buildPath(home, ".bashrc");
    if (shell == "zsh") return buildPath(home, ".zshrc");
    if (shell == "fish") return buildPath(home, ".config", "fish", "config.fish");
    if (shell == "nu") return buildPath(nushellConfigDir(), "config.nu");
    if (shell == "pwsh") return pwshProfilePath();
    if (shell == "cmd") return buildPath(configDir(), "reload.cmd");
    return buildPath(home, ".bashrc");
}

string detectShell() @trusted
{
    if (environment.get("NU_VERSION", "").length
        || environment.get("NU_LIB_DIRS", "").length
        || environment.get("NU_PLUGIN_DIRS", "").length)
        return "nu";

    auto sh = environment.get("SHELL", "");
    auto base = baseName(sh).toLower();
    if (base.canFind("zsh")) return "zsh";
    if (base.canFind("fish")) return "fish";
    if (base.canFind("nu")) return "nu";
    if (base.canFind("bash") || base == "sh") return "bash";
    version (Windows)
        return "pwsh";
    else
    {
        if (environment.get("PSModulePath", "").length)
            return "pwsh";
        return "bash";
    }
}

string pwshSnippet() @safe pure
{
    return q"EOS
# >>> freecli-reload wrapper >>>
# Installed by: reload wrapper install --shell=pwsh
function global:reload {
  param([Parameter(ValueFromRemainingArguments=$true)]$ArgsList)
  $reloadCmd = Get-Command -CommandType Application reload -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($reloadCmd) {
    $reloadExe = $reloadCmd.Source
  } else {
    $shimFallback = Join-Path $env:USERPROFILE '.local\bin\reload.exe'
    $progFallback = Join-Path $env:LOCALAPPDATA 'Programs\DevCentr\reload.exe'
    if (Test-Path -LiteralPath $shimFallback -PathType Leaf) { $reloadExe = $shimFallback }
    elseif (Test-Path -LiteralPath $progFallback -PathType Leaf) { $reloadExe = $progFallback }
    else {
      Write-Error "reload executable not found on PATH."
      return
    }
  }
  $passthrough = @('-h', '--help', '-help', '?', 'help', '-V', '--version', 'wrapper', 'status', 'compat', 'verify', 'diff', '--diff', '--json', '--as-env')
  if ($ArgsList -and $ArgsList.Count -gt 0) {
    $first = [string]$ArgsList[0]
    if ($passthrough -contains $first -or $first.StartsWith('--emit')) {
      & $reloadExe @ArgsList
      return
    }
  }
  $prevWrap = $env:RELOAD_SHELL_WRAPPER
  $env:RELOAD_SHELL_WRAPPER = '1'
  try {
    $raw = & $reloadExe --emit=json @ArgsList | Out-String
    $code = $LASTEXITCODE
  } finally {
    if ($null -eq $prevWrap) { Remove-Item Env:\RELOAD_SHELL_WRAPPER -ErrorAction SilentlyContinue }
    else { $env:RELOAD_SHELL_WRAPPER = $prevWrap }
  }
  if ($code -ne 0) {
    if ($raw -and $raw.Trim().Length -gt 0) { Write-Output $raw.TrimEnd() }
    return
  }
  if (-not $raw -or $raw.Trim().Length -eq 0) { return }
  $res = $raw | ConvertFrom-Json
  if ($res.set) {
    foreach ($p in $res.set.PSObject.Properties) {
      [System.Environment]::SetEnvironmentVariable($p.Name, [string]$p.Value, 'Process')
    }
  }
  if ($res.unset) {
    foreach ($k in $res.unset) {
      [System.Environment]::SetEnvironmentVariable([string]$k, $null, 'Process')
    }
  }
  $quiet = $false
  if ($ArgsList) {
    foreach ($a in $ArgsList) {
      if ($a -eq '-q' -or $a -eq '--quiet') { $quiet = $true; break }
    }
  }
  if (-not $quiet -and $res.summary) {
    Write-Output $res.summary
  }
}

function global:env {
  param([Parameter(ValueFromRemainingArguments=$true)]$ArgsList)
  if ($ArgsList -and $ArgsList.Count -ge 1 -and ([string]$ArgsList[0]).ToLowerInvariant() -eq 'reload') {
    $rest = if ($ArgsList.Count -gt 1) { $ArgsList[1..($ArgsList.Count - 1)] } else { @() }
    reload @rest
    return
  }
  $coreutilsEnv = 'C:\Program Files\coreutils\bin\env.exe'
  if (Test-Path -LiteralPath $coreutilsEnv -PathType Leaf) {
    & $coreutilsEnv @ArgsList
    return
  }
  $reloadCmd = Get-Command -CommandType Application reload -ErrorAction SilentlyContinue | Select-Object -First 1
  $reloadPath = if ($reloadCmd) { $reloadCmd.Source.ToLowerInvariant() } else { '' }
  $realEnv = Get-Command -CommandType Application -All env -ErrorAction SilentlyContinue |
    Where-Object {
      $src = $_.Source.ToLowerInvariant()
      $src -ne $reloadPath -and -not $src.EndsWith('\.local\bin\env.exe')
    } | Select-Object -First 1
  if ($realEnv) {
    & $realEnv.Source @ArgsList
    return
  }
  Write-Error "env executable not found on PATH."
}

# Read-only interop with uutils coreutils PSConsoleHostReadLine interceptor (never modifies coreutils block).
if ((Test-Path Function:\PSConsoleHostReadLine) -and -not $global:__FREECLI_RELOAD_READLINE_WRAPPED__) {
  $global:__FREECLI_RELOAD_READLINE_WRAPPED__ = $true
  $global:__FREECLI_RELOAD_PREV_READLINE__ = (Get-Item Function:\PSConsoleHostReadLine).ScriptBlock
  function global:PSConsoleHostReadLine {
    $line = & $global:__FREECLI_RELOAD_PREV_READLINE__
    if ($line -and $line.IndexOf('env.cmd', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
      $line = [regex]::Replace(
        $line,
        "(?i)&\s*'[^']*coreutils[^']*env\.cmd'\s+reload(?=$|\s|;|\||&|\))",
        'reload'
      )
    }
    return $line
  }
}
# <<< freecli-reload wrapper <<<
EOS";
}

string nuSnippet() @safe pure
{
    return q"EOS
# >>> freecli-reload wrapper >>>
# Installed by: reload wrapper install --shell=nu
def --env reload [...args: string] {
  let passthrough = ['-h' '--help' '-help' '?' 'help' '-V' '--version' 'wrapper' 'status' 'compat' 'verify' 'diff' '--diff' '--json' '--as-env']
  if ($args | is-not-empty) {
    let first = ($args | first)
    if ($passthrough | any {|p| $p == $first}) or ($first | str starts-with '--emit') {
      ^reload ...$args
      return
    }
  }
  let res = (with-env { RELOAD_SHELL_WRAPPER: "1" } { ^reload --emit=json ...$args } | from json)
  if ($res.set | columns | is-not-empty) {
    load-env $res.set
  }
  for k in $res.unset {
    hide-env --ignore-errors $k
  }
  let quiet = ($args | any {|a| $a == '-q' or $a == '--quiet'})
  if (not $quiet) and ($res.summary | is-not-empty) {
    print $res.summary
  }
}

def --env env [...args: string] {
  if ($args | is-not-empty) and (($args | first | str downcase) == "reload") {
    reload ...($args | skip 1)
    return
  }
  ^env ...$args
}
# <<< freecli-reload wrapper <<<
EOS";
}

string bashZshSnippet() @safe pure
{
    return q"EOS
# >>> freecli-reload wrapper >>>
# Installed by: reload wrapper install
reload() {
  case "${1:-}" in
    -h|--help|-help|\?|help|-V|--version|wrapper|status|compat|verify|diff|--diff|--json|--as-env|--emit*)
      command reload "$@"
      return $?
      ;;
  esac
  local _freecli_reload_script
  _freecli_reload_script="$(RELOAD_SHELL_WRAPPER=1 command reload --emit=bash --summary-stderr "$@")" || return $?
  eval "$_freecli_reload_script"
}

env() {
  if [ "${1:-}" = "reload" ]; then
    shift
    reload "$@"
    return $?
  fi
  command env "$@"
}
# <<< freecli-reload wrapper <<<
EOS";
}

string fishSnippet() @safe pure
{
    return q"EOS
# >>> freecli-reload wrapper >>>
# Installed by: reload wrapper install --shell=fish
function reload
  if test (count $argv) -ge 1
    switch $argv[1]
      case -h --help -help '?' help -V --version wrapper status compat verify diff --diff --json --as-env '--emit*'
        command reload $argv
        return $status
    end
  end
  set -lx RELOAD_SHELL_WRAPPER 1
  command reload --emit=fish --summary-stderr $argv | source
end

function env
  if test (count $argv) -ge 1; and test "$argv[1]" = "reload"
    reload $argv[2..-1]
    return $status
  end
  command env $argv
end
# <<< freecli-reload wrapper <<<
EOS";
}

string cmdSnippet() @safe pure
{
    return "@echo off\r\n"
        ~ "rem FreeCLI reload wrapper for cmd.exe (zero wmic)\r\n"
        ~ "setlocal\r\n"
        ~ "set \"_FR_STATE=%LOCALAPPDATA%\\FreeCLI\\reload\"\r\n"
        ~ "if not exist \"%_FR_STATE%\" mkdir \"%_FR_STATE%\" >nul 2>&1\r\n"
        ~ "set \"_FR_APPLY=%_FR_STATE%\\apply-%RANDOM%-%RANDOM%.cmd\"\r\n"
        ~ "set \"RELOAD_SHELL_WRAPPER=1\"\r\n"
        ~ "reload.exe --emit=cmd-file=\"%_FR_APPLY%\" --summary-stderr %*\r\n"
        ~ "set \"_FR_RC=%ERRORLEVEL%\"\r\n"
        ~ "endlocal & set \"_FR_APPLY=%_FR_APPLY%\" & set \"_FR_RC=%_FR_RC%\"\r\n"
        ~ "if \"%_FR_RC%\"==\"0\" if exist \"%_FR_APPLY%\" (\r\n"
        ~ "  call \"%_FR_APPLY%\"\r\n"
        ~ "  del /q \"%_FR_APPLY%\" >nul 2>&1\r\n"
        ~ ")\r\n"
        ~ "set \"_FR_APPLY=\"\r\n"
        ~ "exit /b %_FR_RC%\r\n";
}

string snippetFor(string shell) @safe pure
{
    if (shell == "pwsh") return pwshSnippet();
    if (shell == "nu") return nuSnippet();
    if (shell == "fish") return fishSnippet();
    if (shell == "cmd") return cmdSnippet();
    return bashZshSnippet();
}

string sourceLine(string shell, string snip) @safe pure
{
    if (shell == "fish")
        return "\n" ~ blockStart ~ "\ntest -f \"" ~ snip ~ "\"; and source \"" ~ snip ~ "\"\n" ~ blockEnd ~ "\n";
    if (shell == "nu")
        return "\n" ~ blockStart ~ "\nif ('" ~ snip ~ "' | path exists) { source '" ~ snip ~ "' }\n" ~ blockEnd ~ "\n";
    if (shell == "pwsh")
        return "\n" ~ blockStart ~ "\nif (Test-Path '" ~ snip ~ "') { . '" ~ snip ~ "' }\n" ~ blockEnd ~ "\n";
    return "\n" ~ blockStart ~ "\n[ -f \"" ~ snip ~ "\" ] && . \"" ~ snip ~ "\"\n" ~ blockEnd ~ "\n";
}

WrapperStatus probeWrapperStatus() @trusted
{
    WrapperStatus st;
    st.supportedShells = ["pwsh", "nu", "bash", "zsh", "fish", "cmd"];
    foreach (sh; st.supportedShells)
    {
        auto sp = snippetPath(sh);
        auto rc = rcPathFor(sh);
        st.snippetPaths[sh] = sp;
        st.rcPaths[sh] = rc;
        bool installed = exists(sp);
        if (sh != "cmd" && installed && exists(rc))
        {
            try
            {
                installed = readText(rc).indexOf(blockStart) >= 0;
            }
            catch (Exception)
            {
                installed = false;
            }
        }
        if (installed)
            st.configuredShells ~= sh;
    }
    st.anyConfigured = st.configuredShells.length > 0;
    return st;
}

private string parseShellFlag(string[] args) @safe pure
{
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i].length > 8 && args[i][0 .. 8] == "--shell=")
            return args[i][8 .. $].toLower();
        if (args[i] == "--shell" && i + 1 < args.length)
            return args[i + 1].toLower();
    }
    return "";
}

int wrapperStatus(bool asJson) @trusted
{
    auto st = probeWrapperStatus();
    if (asJson)
    {
        JSONValue j = JSONValue.emptyObject;
        j["anyConfigured"] = st.anyConfigured;
        JSONValue[] cfg;
        foreach (s; st.configuredShells)
            cfg ~= JSONValue(s);
        j["configuredShells"] = JSONValue(cfg);
        JSONValue snips = JSONValue.emptyObject;
        foreach (k, v; st.snippetPaths)
            snips[k] = v;
        j["snippets"] = snips;
        writeln(j.toPrettyString());
        return st.anyConfigured ? 0 : 1;
    }
    writeln("freecli-reload wrapper status");
    writefln("  configured shells: %s", st.configuredShells.length ? st.configuredShells.join(", ") : "(none)");
    foreach (sh; st.configuredShells)
        writefln("    - %-5s  %s", sh, st.snippetPaths[sh]);
    if (!st.anyConfigured)
    {
        writeln();
        writeln("Run: reload wrapper install");
        writeln("Or:  reload wrapper install --shell=pwsh|nu|bash|zsh|fish|cmd");
    }
    return st.anyConfigured ? 0 : 1;
}

int wrapperInstall(string shellArg) @trusted
{
    auto shell = shellArg.length ? shellArg.toLower() : detectShell();
    auto allowed = ["pwsh", "nu", "bash", "zsh", "fish", "cmd"];
    if (!allowed.canFind(shell))
    {
        stderr.writeln("reload wrapper: unsupported shell '", shell, "'. Use: pwsh | nu | bash | zsh | fish | cmd");
        return 2;
    }

    mkdirRecurse(configDir());
    auto snip = snippetPath(shell);
    if (shell == "pwsh")
    {
        auto stale = buildPath(configDir(), "wrapper.pwsh");
        if (exists(stale))
            remove(stale);
    }
    write(snip, snippetFor(shell));
    writefln("Wrote snippet: %s", snip);

    if (shell == "cmd")
    {
        writeln("Add a doskey macro or call directly:");
        writefln("  doskey reload=call \"%s\" $*", snip);
        return 0;
    }

    auto rc = rcPathFor(shell);
    mkdirRecurse(dirName(rc));
    string block = sourceLine(shell, snip);
    string existing = exists(rc) ? readText(rc) : "";
    auto startIdx = existing.indexOf(blockStart);
    auto endIdx = existing.indexOf(blockEnd);
    if (startIdx >= 0 && endIdx > startIdx)
    {
        size_t after = cast(size_t) endIdx + blockEnd.length;
        while (after < existing.length && (existing[after] == '\n' || existing[after] == '\r'))
            after++;
        string trimmedBlock = block.stripLeft("\r\n");
        write(rc, existing[0 .. startIdx] ~ trimmedBlock ~ existing[after .. $]);
        writefln("Updated reload wrapper block in %s", rc);
    }
    else if (startIdx < 0)
    {
        if (existing.length > 0 && existing[$ - 1] != '\n')
            block = "\n" ~ block;
        append(rc, block);
        writefln("Appended reload wrapper block to %s", rc);
    }
    else
    {
        writeln("Profile already contains a reload wrapper marker: ", rc);
    }

    writeln("Restart or re-source your shell, then run: reload");
    return 0;
}

int wrapperUninstall(string shellArg) @trusted
{
    auto shell = shellArg.length ? shellArg.toLower() : detectShell();
    auto snip = snippetPath(shell);
    if (exists(snip))
    {
        remove(snip);
        writeln("Removed ", snip);
    }
    if (shell != "cmd")
    {
        auto rc = rcPathFor(shell);
        if (exists(rc))
        {
            auto text = readText(rc);
            auto startIdx = text.indexOf(blockStart);
            auto endIdx = text.indexOf(blockEnd);
            if (startIdx >= 0 && endIdx > startIdx)
            {
                size_t after = cast(size_t) endIdx + blockEnd.length;
                while (after < text.length && (text[after] == '\n' || text[after] == '\r'))
                    after++;
                write(rc, text[0 .. startIdx] ~ text[after .. $]);
                writeln("Removed block from ", rc);
            }
        }
    }
    return 0;
}

int runWrapperCommand(string[] args) @trusted
{
    bool asJson = false;
    foreach (a; args)
        if (a == "--json" || a == "-json")
            asJson = true;

    if (args.length == 0 || args[0] == "status")
        return wrapperStatus(asJson);
    if (args[0] == "install")
        return wrapperInstall(parseShellFlag(args[1 .. $]));
    if (args[0] == "uninstall")
        return wrapperUninstall(parseShellFlag(args[1 .. $]));

    stderr.writeln("Usage: reload wrapper status|install|uninstall [--shell=pwsh|nu|bash|zsh|fish|cmd] [--json]");
    return 2;
}

unittest
{
    import std.string : endsWith;
    assert(snippetPath("pwsh").endsWith(".ps1"));
    assert(pwshSnippet().canFind("function global:reload"));
    assert(pwshSnippet().canFind("function global:env"));
    assert(pwshSnippet().canFind("PSConsoleHostReadLine"));
    assert(sourceLine("pwsh", `C:\x\wrapper.pwsh.ps1`).canFind(". 'C:\\x\\wrapper.pwsh.ps1'"));
    assert(nuSnippet().canFind("def --env reload"));
    assert(nuSnippet().canFind("def --env env"));
    assert(bashZshSnippet().canFind("reload()"));
    assert(fishSnippet().canFind("function reload"));
}
