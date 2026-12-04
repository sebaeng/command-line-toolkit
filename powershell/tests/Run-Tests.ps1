<#
.SYNOPSIS
    Self-contained tests for install.ps1 and the toolkit functions (no Pester required).
.DESCRIPTION
    Uses temporary profiles and a local mock HTTP server; never touches the real $PROFILE or the network.
    Run with both editions:
        pwsh -NoProfile -File .\powershell\tests\Run-Tests.ps1
        powershell -NoProfile -File .\powershell\tests\Run-Tests.ps1
#>
[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $root 'install.ps1'
$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("clt-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmpRoot | Out-Null

$script:failures = 0
$script:passed = 0
function Assert([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passed++; Write-Host "  PASS $Message" -ForegroundColor Green }
    else { $script:failures++; Write-Host "  FAIL $Message" -ForegroundColor Red }
}
function Invoke-Installer([string]$ProfilePath, [hashtable]$Extra = @{}) {
    $warnings = $null
    $null = & $installer -ProfilePath $ProfilePath @Extra -WarningVariable warnings -WarningAction SilentlyContinue 6>$null
    , @($warnings)
}
function Get-Bytes([string]$Path) { , [System.IO.File]::ReadAllBytes($Path) }
function Test-BytesEqual($A, $B) { $A.Length -eq $B.Length -and -not (Compare-Object $A $B -SyncWindow 0) }
function Get-Backups([string]$ProfilePath) { , @(Get-ChildItem -Path "$ProfilePath.bak-*" -ErrorAction SilentlyContinue) }
function Get-MarkerCount([string]$Path, [string]$Token) {
    @([System.IO.File]::ReadAllLines($Path) | Where-Object { $_.StartsWith($Token) }).Count
}
$begin = '# >>> command-line-toolkit >>>'
$end = '# <<< command-line-toolkit <<<'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$listener = $null
$ps = $null

try {
    Write-Host "Edition: $($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)" -ForegroundColor Cyan

    # ---------------------------------------------------------------------------------------------
    Write-Host 'Installer: fresh install into a missing profile'
    $p1 = Join-Path $tmpRoot 'new\sub\profile.ps1'
    $null = Invoke-Installer $p1
    $bytes = Get-Bytes $p1
    Assert (Test-Path $p1) 'profile and parent folders created'
    Assert ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) 'new profile is UTF-8 with BOM'
    Assert ((Get-MarkerCount $p1 $begin) -eq 1 -and (Get-MarkerCount $p1 $end) -eq 1) 'exactly one block'
    Assert ((Get-Backups $p1).Count -eq 0) 'no backup for a new profile'

    # ---------------------------------------------------------------------------------------------
    Write-Host 'Installer: existing profile (CRLF, UTF-8 without BOM, non-ASCII) is preserved'
    $p2 = Join-Path $tmpRoot 'existing\profile.ps1'
    New-Item -ItemType Directory -Path (Split-Path $p2) | Out-Null
    $original = "# user profile caff$([char]0xE8)`r`nSet-Alias ll Get-ChildItem`r`n"
    [System.IO.File]::WriteAllText($p2, $original, $utf8NoBom)
    $origBytes = Get-Bytes $p2
    $null = Invoke-Installer $p2
    $after = Get-Bytes $p2
    $backups = Get-Backups $p2
    Assert ($backups.Count -eq 1) 'backup created'
    Assert (Test-BytesEqual (Get-Bytes $backups[0].FullName) $origBytes) 'backup is identical to the original'
    Assert (Test-BytesEqual ([byte[]]$after[0..($origBytes.Length - 1)]) $origBytes) 'user content kept byte-exact'
    Assert ($after[0] -ne 0xEF) 'no BOM added'
    $txt = [System.IO.File]::ReadAllText($p2)
    Assert (-not ($txt -replace "`r`n", '' -match "`n")) 'only CRLF line endings'
    Assert ($txt.Contains("Get-ChildItem`r`n`r`n$begin")) 'blank line separates user content and block'

    Write-Host 'Installer: re-install is idempotent'
    Start-Sleep -Milliseconds 1100
    $before = Get-Bytes $p2
    $null = Invoke-Installer $p2
    Assert (Test-BytesEqual (Get-Bytes $p2) $before) 'profile unchanged'
    Assert ((Get-Backups $p2).Count -eq 1) 'no extra backup'

    Write-Host 'Installer: outdated block is replaced in place, content after it is kept'
    $txt = [System.IO.File]::ReadAllText($p2)
    $txt = $txt -replace '(?s)(# >>> command-line-toolkit >>>[^\n]*\n).*?(# <<< command-line-toolkit <<<)', "`$1function Old-Stuff {}`r`n`$2"
    $txt += "# trailing user line`r`n"
    [System.IO.File]::WriteAllText($p2, $txt, $utf8NoBom)
    Start-Sleep -Milliseconds 1100
    $null = Invoke-Installer $p2
    $txt = [System.IO.File]::ReadAllText($p2)
    Assert (-not $txt.Contains('Old-Stuff')) 'old block content removed'
    Assert ($txt.Contains('function Get-MavenArtifactVersion') -and $txt.Contains('function Set-JavaMavenEnv')) 'new functions present'
    Assert ((Get-MarkerCount $p2 $begin) -eq 1) 'still exactly one block'
    Assert ($txt.EndsWith("$end`r`n# trailing user line`r`n")) 'content after block kept'
    Assert ((Get-Backups $p2).Count -eq 2) 'backup created on update'

    Write-Host 'Installer: uninstall restores the original profile'
    $txt = [System.IO.File]::ReadAllText($p2).Replace("# trailing user line`r`n", '')
    [System.IO.File]::WriteAllText($p2, $txt, $utf8NoBom)
    $null = Invoke-Installer $p2 @{ Uninstall = $true }
    Assert (Test-BytesEqual (Get-Bytes $p2) $origBytes) 'profile identical to the original'
    $null = Invoke-Installer $p2 @{ Uninstall = $true }
    Assert (Test-BytesEqual (Get-Bytes $p2) $origBytes) 'second uninstall is a no-op'

    # ---------------------------------------------------------------------------------------------
    Write-Host 'Installer: LF profile keeps LF'
    $p3 = Join-Path $tmpRoot 'lf.ps1'
    [System.IO.File]::WriteAllText($p3, "# lf profile`n", $utf8NoBom)
    $null = Invoke-Installer $p3
    Assert (-not ([System.IO.File]::ReadAllText($p3)).Contains("`r")) 'no CR introduced'

    Write-Host 'Installer: -WhatIf changes nothing'
    $p4 = Join-Path $tmpRoot 'whatif.ps1'
    [System.IO.File]::WriteAllText($p4, "# whatif`r`n", $utf8NoBom)
    $b4 = Get-Bytes $p4
    $null = Invoke-Installer $p4 @{ WhatIf = $true }
    Assert (Test-BytesEqual (Get-Bytes $p4) $b4) 'profile unchanged'
    Assert ((Get-Backups $p4).Count -eq 0) 'no backup'

    Write-Host 'Installer: corrupted markers abort without changes'
    $p5 = Join-Path $tmpRoot 'corrupt.ps1'
    foreach ($bad in @("$begin`r`n$begin`r`n$end`r`n", "$end`r`n$begin`r`n", "$begin`r`nfunction x {}`r`n")) {
        [System.IO.File]::WriteAllText($p5, $bad, $utf8NoBom)
        $threw = $false
        try { $null = Invoke-Installer $p5 } catch { $threw = $_.Exception.Message -match 'corrupted' }
        Assert ($threw -and [System.IO.File]::ReadAllText($p5) -eq $bad) "rejected: $($bad -replace "`r`n", ' | ')"
    }

    Write-Host 'Installer: warns about definitions outside the block'
    $p6 = Join-Path $tmpRoot 'dup.ps1'
    [System.IO.File]::WriteAllText($p6, "function Set-JavaMavenEnv { }`r`nSet-Alias -Name mvn-art-ver -Value foo`r`n", $utf8NoBom)
    $w = Invoke-Installer $p6
    Assert (@($w | Where-Object { "$_" -match "Function 'Set-JavaMavenEnv'.*line 1" }).Count -eq 1) 'function duplicate reported'
    Assert (@($w | Where-Object { "$_" -match "Alias 'mvn-art-ver'.*line 2" }).Count -eq 1) 'alias duplicate reported'
    Assert ([System.IO.File]::ReadAllText($p6).StartsWith("function Set-JavaMavenEnv { }")) 'user definitions untouched'

    Write-Host 'Installer: installed profile loads in both PowerShell editions'
    $check = "`$ErrorActionPreference='Stop'; . '$p1'; (Get-Alias use-java-mvn).Definition; (Get-Alias mvn-art-ver).Definition"
    foreach ($exe in @('pwsh', 'powershell')) {
        if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) { Write-Host "  SKIP $exe not found"; continue }
        $out = & $exe -NoProfile -NonInteractive -Command $check 2>&1
        Assert ($LASTEXITCODE -eq 0 -and "$out" -eq 'Set-JavaMavenEnv Get-MavenArtifactVersion') "$exe loads functions and aliases"
    }

    # ---------------------------------------------------------------------------------------------
    Write-Host 'mvn-art-ver: mock repositories'
    . (Join-Path $root 'functions\Get-MavenArtifactVersion.ps1')

    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $base = "http://127.0.0.1:$port"
    $auth = { param($u, $p) 'Basic ' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("${u}:$p")) }
    $versions = '1.0.0,1.0.0-rc10,1.0.0-rc2,1.0.0-SNAPSHOT,1.0.0-alpha1,1.0.0-beta,1.0.0-M1,1.0.0-sp1,1.0.1,1.0.0.redhat-00001,0.9,10.0,2.0,1.0.0-foo,99999999999999999999.0,1.0,1.0-ga,1.0.0-cr1,1.0.0-b2,1.0.0-a1,1-zeta,1-final' -split ','
    $expectedSorted = '0.9,1.0.0-alpha1,1.0.0-a1,1.0.0-beta,1.0.0-b2,1.0.0-M1,1.0.0-cr1,1.0.0-rc2,1.0.0-rc10,1.0.0-SNAPSHOT,1.0.0,1.0,1.0-ga,1-final,1.0.0-sp1,1.0.0-foo,1.0.0.redhat-00001,1.0.1,1-zeta,2.0,10.0,99999999999999999999.0' -split ','
    $metadata = '<?xml version="1.0"?><metadata xmlns="http://maven.apache.org/METADATA/1.1.0"><versioning><versions>' +
        (($versions | ForEach-Object { "<version>$_</version>" }) -join '') + '</versions></versioning></metadata>'
    $listing = '<html><body><a href="../">../</a><a href="2.1/">2.1/</a><a href="2.0%2Bx/">2.0+x/</a><a href="maven-metadata.xml.sha1">x</a><a href="http://h/g/y/2.1/">dup</a></body></html>'
    $routes = [hashtable]::Synchronized(@{
        '/a/g/x/maven-metadata.xml' = @{ Status = 200; Body = $metadata; Auth = (& $auth 'ua' 'pa') }
        '/b/g/x/maven-metadata.xml' = @{ Status = 404; Body = ''; Auth = (& $auth 'ub' 'pb') }
        '/b/g/x/'                   = @{ Status = 200; Body = $listing; Auth = (& $auth 'ub' 'pb') }
        '/d/g/x/maven-metadata.xml' = @{ Status = 200; Body = $metadata; Auth = 'nobody' }
        '/e/g/x/maven-metadata.xml' = @{ Status = 200; Body = 'not xml'; Auth = $null }
        '/e/g/x/'                   = @{ Status = 200; Body = '<html>empty</html>'; Auth = $null }
    })
    $ps = [PowerShell]::Create()
    $null = $ps.AddScript({
        param($listener, $routes)
        while ($true) {
            try { $client = $listener.AcceptTcpClient() } catch { break }
            try {
                $stream = $client.GetStream()
                $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::ASCII)
                $requestLine = $reader.ReadLine(); $authHeader = $null
                while (($line = $reader.ReadLine())) { if ($line -match '^Authorization:\s*(.+)$') { $authHeader = $Matches[1] } }
                $path = ($requestLine -split ' ')[1]
                $r = $routes[$path]
                if (-not $r) { $status = 404; $body = 'not found' }
                elseif ($r.Auth -and $r.Auth -ne $authHeader) { $status = 401; $body = 'unauthorized' }
                else { $status = $r.Status; $body = $r.Body }
                $payload = [System.Text.Encoding]::UTF8.GetBytes($body)
                $head = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status X`r`nContent-Length: $($payload.Length)`r`nConnection: close`r`n`r`n")
                $stream.Write($head, 0, $head.Length); $stream.Write($payload, 0, $payload.Length); $stream.Flush()
            } catch { } finally { $client.Close() }
        }
    }).AddArgument($listener).AddArgument($routes)
    $null = $ps.BeginInvoke()
    $settings = Join-Path $tmpRoot 'settings.xml'
    @"
<settings xmlns="http://maven.apache.org/SETTINGS/1.0.0">
  <servers>
    <server><id>ra</id><username>ua</username><password>pa</password></server>
    <server><id>rb</id><username>ub</username><password>wrong</password></server>
    <server><id>rc</id><username>ub</username><password>pb</password></server>
    <server><id>rd</id><username>ud</username><password>{encrypted}</password></server>
  </servers>
  <mirrors>
    <mirror><id>ra</id><url>$base/a/</url></mirror>
    <mirror><id>dup</id><url>$base/a</url></mirror>
  </mirrors>
  <profiles>
    <profile><repositories>
      <repository><id>rb</id><url>$base/b</url></repository>
      <repository><id>rc</id><url>$base/c</url></repository>
    </repositories></profile>
    <profile><repositories>
      <repository><id>rd</id><url>$base/d</url></repository>
      <repository><id>re</id><url>$base/e</url></repository>
      <repository><id>closed</id><url>http://127.0.0.1:1/x</url></repository>
    </repositories></profile>
  </profiles>
</settings>
"@ | Set-Content -LiteralPath $settings -Encoding UTF8

    $w = $null
    $out = @(Get-MavenArtifactVersion g:x -Settings $settings -TimeoutSec 5 -WarningVariable w -WarningAction SilentlyContinue)
    $code = $LASTEXITCODE
    $expected = @('Artifact: g:x', "Repository: $base/a", 'Available versions:') + ($expectedSorted | ForEach-Object { "  $_" }) +
        @('', 'Artifact: g:x', "Repository: $base/b", 'Available versions:', '  2.0+x', '  2.1')
    Assert ($code -eq 0) 'exit code 0 when found'
    Assert (($out -join "`n") -eq ($expected -join "`n")) 'output: metadata (Maven sort, auth, dedup) + listing fallback with same-host credentials'
    $w = @($w | ForEach-Object { "$_" })
    Assert (@($w | Where-Object { $_ -eq "$base/d: authentication failed (HTTP 401)" }).Count -eq 1) 'auth failure warned'
    Assert (@($w | Where-Object { $_ -eq "encrypted password for user 'ud' is not supported" }).Count -eq 1) 'encrypted password warned once'
    Assert (@($w | Where-Object { $_ -like 'http://127.0.0.1:1/x: *' }).Count -eq 1) 'network error warned'

    $out = @(Get-MavenArtifactVersion g:x -Settings $settings -TimeoutSec 5 -Insecure -WarningAction SilentlyContinue)
    Assert ($LASTEXITCODE -eq 0 -and $out.Count -eq $expected.Count) '-Insecure works'

    $out = @(Get-MavenArtifactVersion g:missing -Settings $settings -TimeoutSec 5 -WarningAction SilentlyContinue)
    Assert ($LASTEXITCODE -eq 1 -and $out.Count -eq 0) 'exit code 1 when not found'

    $null = Get-MavenArtifactVersion 'not-valid' -Settings $settings -ErrorAction SilentlyContinue
    Assert ($LASTEXITCODE -eq 2) 'exit code 2 for invalid artifact'
    $null = Get-MavenArtifactVersion g:x -Settings (Join-Path $tmpRoot 'nope.xml') -ErrorAction SilentlyContinue
    Assert ($LASTEXITCODE -eq 2) 'exit code 2 for missing settings'
    $empty = Join-Path $tmpRoot 'empty-settings.xml'
    Set-Content -LiteralPath $empty -Value '<settings/>'
    $null = Get-MavenArtifactVersion g:x -Settings $empty -ErrorAction SilentlyContinue
    Assert ($LASTEXITCODE -eq 2) 'exit code 2 for settings without repositories'
} finally {
    if ($listener) { $listener.Stop() }
    if ($ps) { $ps.Dispose() }
    Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($script:failures -gt 0) {
    Write-Host "$script:failures test(s) FAILED, $script:passed passed" -ForegroundColor Red
    exit 1
}
Write-Host "All $script:passed tests passed" -ForegroundColor Green
exit 0
