# command-line-toolkit

A collection of functions and aliases for several shells, kept in one repository and installed into the
user's shell profile.

Currently available:

| Shell      | Function                   | Alias          | Purpose                                                              |
|------------|----------------------------|----------------|----------------------------------------------------------------------|
| PowerShell | `Set-JavaMavenEnv`         | `use-java-mvn` | Switch the current session to a given JDK + Maven version            |
| PowerShell | `Get-MavenArtifactVersion` | `mvn-art-ver`  | List available versions of a Maven artifact in the configured repos  |

## Repository layout

```
powershell/
  functions/        one .ps1 file per tool (function + alias)
  install.ps1       installs / updates / removes the tools in $PROFILE
  tests/            self-contained tests (no Pester needed)
bash/               reserved for Bash tools (none yet)
to-be-imported/     original sources the PowerShell tools were ported from
```

## PowerShell installation

Requires Windows PowerShell 5.1 or PowerShell 7+. Run from the repository root:

```powershell
.\powershell\install.ps1            # install or update
.\powershell\install.ps1 -WhatIf    # show what would change, without touching anything
.\powershell\install.ps1 -Uninstall # remove the tools from the profile
. $PROFILE                          # load them into the current session
```

If script execution is blocked, run it with
`powershell -ExecutionPolicy Bypass -File .\powershell\install.ps1` (or `pwsh ...`).

By default the installer updates the profile of the **shell that runs it** (`$PROFILE.CurrentUserCurrentHost`).
Windows PowerShell 5.1 and PowerShell 7 use different profiles: run the installer from each one you use, or
pass a profile path explicitly with `-ProfilePath <path>`.

### How it works

- The code of every `powershell/functions/*.ps1` file is **copied** into a single managed block in the profile:

  ```powershell
  # >>> command-line-toolkit >>> (managed by install.ps1 - do not edit, changes inside this block are overwritten)
  # Source   : C:\...\command-line-toolkit\powershell
  # Commit   : <git commit>
  # Installed: <timestamp>
  ...functions and aliases...
  # <<< command-line-toolkit <<<
  ```

  The profile does not depend on the repository location. Run the installer again after pulling changes.
- **Update**: if the block already exists it is replaced in place, so old versions of the functions and aliases are
  removed. Everything outside the block stays byte-for-byte the same. If the block is already up to date, nothing is written.
- **Safety checks**: the installer aborts without changing anything if the markers are duplicated, unbalanced or out of
  order, or if the new code has syntax errors. It warns, but does not modify anything, when a function or alias with the
  same name is also defined **outside** the block. Whichever definition loads last wins.
- **Backup**: before any change the current profile is copied to `<profile>.bak-yyyyMMdd-HHmmss`
  (e.g. `Microsoft.PowerShell_profile.ps1.bak-20261204-104230`). To restore, copy it back over `$PROFILE`.
- The new profile is written to a temporary file and then swapped in. The original encoding (BOM or no BOM) and line
  endings are kept. A newly created profile is UTF-8 with BOM.

### Adding a new PowerShell tool

1. Create `powershell/functions/<Verb-Noun>.ps1` containing one function, with comment-based help, followed by
   `Set-Alias -Name <alias> -Value <Verb-Noun>`. Keep helper functions nested inside the main function so they
   don't pollute the session.
2. Run the tests (both editions):

   ```powershell
   pwsh -NoProfile -File .\powershell\tests\Run-Tests.ps1
   powershell -NoProfile -ExecutionPolicy Bypass -File .\powershell\tests\Run-Tests.ps1
   ```

3. Run `.\powershell\install.ps1`, then add the tool to the table above and to the reference below.

---

## Tools reference

### PowerShell

The tools are defined in the user's PowerShell profile. If the current session has not loaded it
(e.g. a shell started with `-NoProfile`), load it first:

```powershell
. $PROFILE
```

Check that they are available with `Get-Command use-java-mvn, mvn-art-ver`. Full help: `Get-Help <alias> -Full`.

#### `use-java-mvn` (`Set-JavaMavenEnv`): select JDK and Maven versions

Sets `JAVA_HOME` and `M2_HOME` and puts their `bin` folders at the front of `PATH`, **for the current session only**.
Run it before any `java`/`mvn` command, in the same session.

```powershell
use-java-mvn <JavaVersion> <MavenVersion> [-JavaRoot <dir>]
use-java-mvn 17 3.9          # JDK 17 + Maven 3.9.x
use-java-mvn 8 3.6.3         # "8"/"7" are mapped to "1.8"/"1.7"
```

- Looks up folders under `-JavaRoot` (default `$env:USERPROFILE\Java`): JDK `<v>`, `jdk-<v>*`, `jdk<v>*`;
  Maven `<v>`, `apache-maven-<v>*`. The first match is used.
- Prints the selected `JAVA_HOME`, `M2_HOME`, `java -version` and `mvn -version`. If no matching folder is found,
  it writes an error and leaves the environment unchanged. List the available versions with `Get-ChildItem $env:USERPROFILE\Java`.

#### `mvn-art-ver` (`Get-MavenArtifactVersion`): list the versions of a Maven artifact

Queries every mirror and repository (from all profiles) in `settings.xml`, using the credentials in `<servers>`,
and prints the versions available in each repository, sorted Maven-style (oldest first, latest last).

```powershell
mvn-art-ver <groupId:artifactId> [-Settings <path>] [-TimeoutSec <sec>] [-Insecure]
mvn-art-ver tools.jackson.core:jackson-databind
mvn-art-ver org.slf4j:slf4j-api -TimeoutSec 60
```

| Parameter     | Default                                | Meaning                          |
|---------------|----------------------------------------|----------------------------------|
| `-Settings`   | `$env:USERPROFILE\.m2\settings.xml`    | Maven settings file              |
| `-TimeoutSec` | `30`                                   | HTTP timeout per request         |
| `-Insecure`   | off                                    | Skip TLS certificate validation  |

Output (one block per repository containing the artifact, separated by a blank line):

```
Artifact: tools.jackson.core:jackson-databind
Repository: https://repo.example.com/artifactory/remote-repos
Available versions:
  3.0.0-rc1
  3.0.0
  3.1.0
```

- `$LASTEXITCODE`: `0` found, `1` not found in any repository, `2` invalid argument, or settings file missing or
  without repositories.
- Network and authentication problems are printed as `WARNING:` and that repository is skipped. On timeouts, increase `-TimeoutSec`.
  On name-resolution errors, check VPN/DNS.
- Not supported: encrypted passwords (`{...}`), `<proxies>` from settings.xml (the system proxy is used).

### Bash

No Bash tools yet.

---

## Agent instructions

> Copy everything below this note into the AI agent's instructions.

### PowerShell

Before using the tools below, load the user profile in the same session: `. $PROFILE`

- **`use-java-mvn <JavaVersion> <MavenVersion>`**: sets the JDK and Maven versions for the current session
  (`JAVA_HOME`, `M2_HOME`, `PATH`). Run it before any `java`/`mvn` command in the same session.
  Example: `use-java-mvn 17 3.9`. Prints `JAVA_HOME`, `M2_HOME`, the `java -version` line and the `mvn -version` line.
- **`mvn-art-ver <groupId:artifactId>`**: lists the versions of a Maven artifact available in the repositories
  configured in `~/.m2/settings.xml`. Example: `mvn-art-ver org.slf4j:slf4j-api`. Output, one block per repository,
  versions sorted oldest to newest:

  ```
  Artifact: org.slf4j:slf4j-api
  Repository: <repository url>
  Available versions:
    2.0.16
    2.0.17
  ```

  No output and `$LASTEXITCODE` 1 if the artifact is not found. Warnings report repositories that could not be reached.

### Bash

No Bash tools yet.
