module reload.model;

/// A single raw variable read from an OS environment source (Windows Registry hive or POSIX env file).
struct RawRegEntry
{
    string name;
    string rawValue;
    bool expandSz;
    string scopeName; /// "machine" | "user" | "volatile" | "etc"
}

/// A single changed environment variable between current process env and assembled target env.
struct EnvChange
{
    string name;
    string oldValue;
    string newValue;
    string kind; /// "added" | "updated" | "removed"
}

/// Options controlling how reload computes and emits environment updates.
struct ReloadOptions
{
    bool clean;
    bool pathOnly;
    bool quiet;
    bool asJson;
    bool diffOnly;
    string emitFormat;
    string cmdFilePath;
    bool fromWrapper;
    bool summaryToStderr;
}

/// Computed delta between the current process environment and the refreshed OS target environment.
struct EnvDiff
{
    EnvChange[] changes;
    string[] pathAdded;
    string[] pathRemoved;
    string oldPath;
    string newPath;
    bool pathChanged;
    bool truncatedRecovered;
    size_t unchangedCount;
    string[string] toSet;
    string[] toUnset;

    bool hasChanges() const @safe pure nothrow
    {
        return toSet.length > 0 || toUnset.length > 0;
    }
}
