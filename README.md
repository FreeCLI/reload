# reload

Cross-shell environment and `PATH` reloader for Windows and POSIX (`reload` and `env reload`).
Supersedes Chocolatey's broken `refreshenv` (which relied on removed `wmic.exe`).

## Why

- Reads Windows Machine (`HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment`), User (`HKCU\Environment`), and Volatile (`HKCU\Volatile Environment`) Registry hives directly via Win32 Unicode APIs — zero `wmic`, zero PowerShell subprocess lag.
- Expands `REG_EXPAND_SZ` (`%VAR%`) references using Windows precedence order with cycle protection.
- Merges `PATH` and `PATHEXT` (`Machine` + `;` + `User`), deduplicates case-insensitively on Windows, and recovers User `PATH` entries dropped by Windows Explorer's 2047/4094-char truncation bug.
- Preserves active session-only variables (`VIRTUAL_ENV`, `SSH_AUTH_SOCK`, `BW_SESSION`, `WT_SESSION`, `PROHELP_AS_HELP`, etc.) unless `--clean` is passed, and masks secret-named variable values (`<redacted>`) in human diff tables.
- Bridges the OS parent-process boundary cleanly with shell wrappers for PowerShell (`wrapper.pwsh.ps1`), Nushell (`wrapper.nu`), bash/zsh, fish, and `cmd.exe`, plus a native built-in inside [Plush Shell](https://github.com/FreeCLI/plush).
- Registers as the `env-reload` Helper in DevCentr (`helpersd`), implementing the DevCentr Helper Probe Contract v1.0 (`compat --json`, `verify --json`, `status --json`).

## Install

```powershell
dub build --build=release --compiler=ldc2
ibex shim add reload "$PWD\bin\reload.exe" --stub="$env:USERPROFILE\.local\bin\reload.exe" --force
reload wrapper install
```

`reload` also ships built into [Plush Shell](https://github.com/FreeCLI/plush) and bundled with [DevHome / DevCentr](https://github.com/dev-centr/devhome).

## Usage

```powershell
reload                  # Reload Machine + User + Volatile env into the current shell
env reload              # Same reload through the shell wrapper (other `env` calls pass through)
reload --diff           # Preview changes without modifying the environment
reload --json           # Machine-readable diff output
reload --clean          # Also unset session-only variables (except protected OS keys)
reload --path-only      # Only update PATH
reload --emit=pwsh      # Print shell-native apply script (pwsh|nu|bash|zsh|fish|cmd|json)
reload wrapper status   # Inspect installed shell wrappers
reload wrapper install  # Install wrapper (auto-detects shell, or --shell=pwsh|nu|bash|zsh|fish|cmd)
reload status --json    # Wrapper status and live environment drift snapshot
reload compat --json    # DevCentr Helper Probe Contract Tier-2 structural probe
reload verify --json    # DevCentr Helper Probe Contract Tier-3 behavioral self-test
```

## Coreutils `env` Compatibility (PowerShell 7)

If uutils `coreutils` is installed in PowerShell 7 with a `PSConsoleHostReadLine` interceptor that rewrites `env` to `env.cmd`, `reload`'s PowerShell wrapper (`~/.config/freecli-reload/wrapper.pwsh.ps1`) chains a lightweight ReadLine wrapper *without* modifying the `# DO NOT MODIFY -- coreutils` block:

- `env reload [args...]` is rewritten back to `reload [args...]` so it mutates the live session.
- All other `env` calls (`env`, `env --version`, `env FOO=1 cmd`) pass straight through to the real `env` binary unchanged.

## License

MIT — Copyright (c) 2026 FreeCLI.
