<#
.SYNOPSIS
    Installs, updates or removes the command-line-toolkit PowerShell functions/aliases in a PowerShell profile.
.DESCRIPTION
    Concatenates every powershell/functions/*.ps1 file into a single managed block delimited by

        # >>> command-line-toolkit >>> ...
        # <<< command-line-toolkit <<<

    and writes it into the profile (default: $PROFILE of the current user and host).
    - If the block already exists it is replaced in place, otherwise it is appended.
    - The profile is left untouched when the block is already up to date.
    - Aborts without changes if the markers are missing/duplicated/out of order or the new block has syntax errors.
    - Warns (without changing anything) about functions/aliases with the same name defined OUTSIDE the block.
    - Before any change the current profile is backed up to "<profile>.bak-yyyyMMdd-HHmmss".
    - The new profile is written to a temporary file and then swapped in, preserving encoding and line endings.
.PARAMETER ProfilePath
    Profile file to modify. Default: $PROFILE.CurrentUserCurrentHost
.PARAMETER Uninstall
    Removes the managed block instead of installing it.
.EXAMPLE
    .\powershell\install.ps1
.EXAMPLE
    .\powershell\install.ps1 -WhatIf
.EXAMPLE
    .\powershell\install.ps1 -Uninstall
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$ProfilePath = $PROFILE.CurrentUserCurrentHost,

    [switch]$Uninstall
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$BeginToken = '# >>> command-line-toolkit >>>'
$EndToken = '# <<< command-line-toolkit <<<'
$BeginLine = "$BeginToken (managed by install.ps1 - do not edit, changes inside this block are overwritten)"
$InstalledPrefix = '# Installed: '
$FunctionsDir = Join-Path $PSScriptRoot 'functions'

function Get-MarkerPattern([string]$Token) {
    '(?m)^[ \t]*' + [regex]::Escape($Token) + '[^\r\n]*(?:\r?\n|\z)'
}

# Returns @{ Text; Encoding; HasBom } preserving the original bytes as much as possible.
function Read-ProfileFile([string]$Path) {
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $boms = @(
        @{ Bom = [byte[]](0xEF, 0xBB, 0xBF); Enc = New-Object System.Text.UTF8Encoding($true) },
        @{ Bom = [byte[]](0xFF, 0xFE); Enc = New-Object System.Text.UnicodeEncoding($false, $true) },
        @{ Bom = [byte[]](0xFE, 0xFF); Enc = New-Object System.Text.UnicodeEncoding($true, $true) }
    )
    foreach ($b in $boms) {
        $n = $b.Bom.Length
        if ($bytes.Length -ge $n -and -not (Compare-Object $b.Bom ([byte[]]$bytes[0..($n - 1)]) -SyncWindow 0)) {
            return @{ Text = $b.Enc.GetString($bytes, $n, $bytes.Length - $n); Encoding = $b.Enc; HasBom = $true }
        }
    }
    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
    try {
        return @{ Text = $strictUtf8.GetString($bytes); Encoding = (New-Object System.Text.UTF8Encoding($false)); HasBom = $false }
    } catch {
        # Not UTF-8 (e.g. ANSI): Latin-1 maps every byte 1:1, so untouched content round-trips byte-exact.
        return @{ Text = [System.Text.Encoding]::GetEncoding(28591).GetString($bytes); Encoding = [System.Text.Encoding]::GetEncoding(28591); HasBom = $false; Latin1 = $true }
    }
}

function Write-ProfileFile([string]$Path, [string]$Text, $FileInfo) {
    $body = $FileInfo.Encoding.GetBytes($Text)
    $preamble = New-Object byte[] 0
    if ($FileInfo.HasBom) { $preamble = $FileInfo.Encoding.GetPreamble() }
    $bytes = New-Object byte[] ($preamble.Length + $body.Length)
    [Array]::Copy($preamble, 0, $bytes, 0, $preamble.Length)
    [Array]::Copy($body, 0, $bytes, $preamble.Length, $body.Length)

    $tmp = "$Path.tmp-" + [guid]::NewGuid().ToString('N')
    [System.IO.File]::WriteAllBytes($tmp, $bytes)
    try {
        if (Test-Path -LiteralPath $Path) {
            try {
                [System.IO.File]::Replace($tmp, $Path, [NullString]::Value)
            } catch [System.PlatformNotSupportedException], [System.IO.IOException] {
                # Some file systems (e.g. network shares) do not support File.Replace
                [System.IO.File]::Copy($tmp, $Path, $true)
            }
        } else {
            [System.IO.File]::Move($tmp, $Path)
        }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    }
}

function Get-ParsedAst([string]$Text) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    @{ Ast = $ast; Errors = $errors }
}

# Returns the name of an alias created by a Set-Alias/New-Alias command, or $null.
function Get-AliasName($CommandAst) {
    $cmd = $CommandAst.GetCommandName()
    if ($cmd -notin @('Set-Alias', 'New-Alias', 'sal', 'nal')) { return $null }
    $elements = @($CommandAst.CommandElements | Select-Object -Skip 1)
    for ($i = 0; $i -lt $elements.Count; $i++) {
        $e = $elements[$i]
        if ($e -is [System.Management.Automation.Language.CommandParameterAst]) {
            if ('Name' -like "$($e.ParameterName)*" -and $e.ParameterName) {
                if ($e.Argument) { return $e.Argument.Extent.Text.Trim('''"') }
                if ($i + 1 -lt $elements.Count) { return $elements[$i + 1].Extent.Text.Trim('''"') }
            }
            if (-not $e.Argument -and $i + 1 -lt $elements.Count -and
                $elements[$i + 1] -isnot [System.Management.Automation.Language.CommandParameterAst] -and
                $e.ParameterName -notin @('Force', 'PassThru', 'WhatIf', 'Confirm')) { $i++ }
            continue
        }
        return $e.Extent.Text.Trim('''"')
    }
    return $null
}

# Top-level functions and aliases defined by a script.
function Get-Definition($Ast) {
    $functions = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Name })
    $aliases = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
        ForEach-Object { Get-AliasName $_ } | Where-Object { $_ })
    @{ Functions = $functions; Aliases = $aliases }
}

function Get-GitCommit {
    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { return $null }
    try {
        $sha = & git -C $PSScriptRoot rev-parse --short HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $sha) {
            $dirty = & git -C $PSScriptRoot status --porcelain -- $FunctionsDir 2>$null
            if ($dirty) { $sha = "$sha (with uncommitted changes)" }
            return $sha
        }
    } catch { }
    return $null
}

function Remove-InstalledLine([string]$Block) {
    ($Block -split '\r?\n' | Where-Object { -not $_.StartsWith($InstalledPrefix) }) -join "`n"
}

# --- Resolve the profile path --------------------------------------------------------------------
if (-not $ProfilePath) { throw 'Profile path is empty: pass -ProfilePath.' }
$ProfilePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ProfilePath)
$profileItem = Get-Item -LiteralPath $ProfilePath -Force -ErrorAction SilentlyContinue
if ($profileItem -and $profileItem.PSObject.Properties['LinkType'] -and $profileItem.LinkType) {
    $target = @($profileItem.Target)[0]
    if ($target) {
        $ProfilePath = if ([System.IO.Path]::IsPathRooted($target)) { $target } else { Join-Path (Split-Path $ProfilePath) $target }
        Write-Verbose "Profile is a link, using its target: $ProfilePath"
    }
}

# --- Read the current profile --------------------------------------------------------------------
$exists = Test-Path -LiteralPath $ProfilePath -PathType Leaf
if ($exists) {
    $fileInfo = Read-ProfileFile $ProfilePath
} else {
    $fileInfo = @{ Text = ''; Encoding = (New-Object System.Text.UTF8Encoding($true)); HasBom = $true }
}
$text = $fileInfo.Text
$nl = if ($text -match '\r\n') { "`r`n" } elseif ($text -match '\n') { "`n" } else { "`r`n" }

$begins = [regex]::Matches($text, (Get-MarkerPattern $BeginToken))
$ends = [regex]::Matches($text, (Get-MarkerPattern $EndToken))
if ($begins.Count -gt 1 -or $ends.Count -gt 1 -or $begins.Count -ne $ends.Count -or
    ($begins.Count -eq 1 -and $ends[0].Index -lt $begins[0].Index)) {
    throw "Profile '$ProfilePath' contains a corrupted command-line-toolkit block ($($begins.Count) begin / $($ends.Count) end markers). Fix the markers manually, nothing was changed."
}
$hasBlock = $begins.Count -eq 1
if ($hasBlock) {
    $blockStart = $begins[0].Index
    $blockEnd = $ends[0].Index + $ends[0].Length
    $before = $text.Substring(0, $blockStart)
    $after = $text.Substring($blockEnd)
    $oldBlock = $text.Substring($blockStart, $blockEnd - $blockStart)
}

# --- Compute the new profile ---------------------------------------------------------------------
if ($Uninstall) {
    if (-not $hasBlock) {
        Write-Host "No command-line-toolkit block found in $ProfilePath, nothing to do." -ForegroundColor Yellow
        return
    }
    # Drop the blank separator line added on install
    if ($after -eq '' -and $before.EndsWith("$nl$nl")) { $before = $before.Substring(0, $before.Length - $nl.Length) }
    elseif ($after -eq '' -and $before -eq $nl) { $before = '' }
    $newText = $before + $after
    $action = 'Remove command-line-toolkit block'
} else {
    $files = @(Get-ChildItem -LiteralPath $FunctionsDir -Filter '*.ps1' -File | Sort-Object Name)
    if ($files.Count -eq 0) { throw "No *.ps1 files found in $FunctionsDir." }

    $parts = foreach ($f in $files) {
        $content = [System.IO.File]::ReadAllText($f.FullName).Trim()
        if ($content.Contains($BeginToken) -or $content.Contains($EndToken)) {
            throw "$($f.Name) contains a command-line-toolkit marker string, refusing to install."
        }
        if ($fileInfo.ContainsKey('Latin1') -and $content -match '[^\x00-\x7F]') {
            throw "$($f.Name) contains non-ASCII characters and the profile is not UTF-8 encoded: convert the profile to UTF-8 first."
        }
        "# --- $($f.Name) ---$nl$content"
    }
    $code = (($parts -join "$nl$nl") -split '\r?\n') -join $nl

    $parsed = Get-ParsedAst $code
    if ($parsed.Errors.Count -gt 0) {
        $msg = ($parsed.Errors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join '; '
        throw "The toolkit code has syntax errors, nothing was changed: $msg"
    }
    $defs = Get-Definition $parsed.Ast

    $commit = Get-GitCommit
    $header = @($BeginLine, "# Source   : $PSScriptRoot")
    if ($commit) { $header += "# Commit   : $commit" }
    $header += "$InstalledPrefix$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))"
    $newBlock = (($header + $code + $EndToken) -join $nl) + $nl

    if ($hasBlock -and (Remove-InstalledLine $oldBlock).TrimEnd() -eq (Remove-InstalledLine $newBlock).TrimEnd()) {
        Write-Host "command-line-toolkit is already up to date in $ProfilePath." -ForegroundColor Green
        return
    }

    # Warn about same-named definitions outside the managed block (user-owned code is never touched)
    $profileAst = (Get-ParsedAst $text).Ast
    $inBlock = { param($n) $hasBlock -and $n.Extent.StartOffset -ge $blockStart -and $n.Extent.StartOffset -lt $blockEnd }
    foreach ($fn in $profileAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        if (-not (& $inBlock $fn) -and $defs.Functions -contains $fn.Name) {
            Write-Warning "Function '$($fn.Name)' is also defined outside the managed block (line $($fn.Extent.StartLineNumber)); the definition loaded last wins."
        }
    }
    foreach ($cmd in $profileAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $alias = Get-AliasName $cmd
        if ($alias -and -not (& $inBlock $cmd) -and $defs.Aliases -contains $alias) {
            Write-Warning "Alias '$alias' is also defined outside the managed block (line $($cmd.Extent.StartLineNumber)); the definition loaded last wins."
        }
    }

    if ($hasBlock) {
        $newText = $before + $newBlock + $after
        $action = 'Update command-line-toolkit block'
    } else {
        $prefix = $text
        if ($prefix -ne '' -and -not $prefix.EndsWith("`n")) { $prefix += $nl }
        if ($prefix -ne '') { $prefix += $nl }
        $newText = $prefix + $newBlock
        $action = 'Add command-line-toolkit block'
    }
}

# --- Backup and write ----------------------------------------------------------------------------
if (-not $PSCmdlet.ShouldProcess($ProfilePath, $action)) { return }

$dir = Split-Path -Parent $ProfilePath
if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

if ($exists) {
    $backup = "$ProfilePath.bak-$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
    if (Test-Path -LiteralPath $backup) { $backup = "$ProfilePath.bak-$((Get-Date).ToString('yyyyMMdd-HHmmss-fff'))" }
    Copy-Item -LiteralPath $ProfilePath -Destination $backup
    Write-Host "Backup  : $backup" -ForegroundColor Cyan
}

Write-ProfileFile $ProfilePath $newText $fileInfo

if ($Uninstall) {
    Write-Host "Removed command-line-toolkit block from $ProfilePath" -ForegroundColor Green
    Write-Host 'Open a new shell to drop the functions/aliases from the current session.' -ForegroundColor Yellow
} else {
    Write-Host "$(if ($hasBlock) { 'Updated' } else { 'Added' }) command-line-toolkit block in $ProfilePath" -ForegroundColor Green
    Write-Host "  Functions: $($defs.Functions -join ', ')" -ForegroundColor Cyan
    Write-Host "  Aliases  : $($defs.Aliases -join ', ')" -ForegroundColor Cyan
    Write-Host 'Run  . $PROFILE  (or open a new shell) to load them.' -ForegroundColor Yellow
}
