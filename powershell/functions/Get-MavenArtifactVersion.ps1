function Get-MavenArtifactVersion {
    <#
    .SYNOPSIS
        Lists the available versions of a Maven artifact in every repository/mirror configured in settings.xml.
    .DESCRIPTION
        Reads <mirrors>, the <repositories> of ALL <profiles> and the <servers> credentials from settings.xml
        (duplicate URLs are ignored). For each repository it downloads <groupId>/<artifactId>/maven-metadata.xml
        and, if missing, parses the HTML directory listing.
        Basic authentication uses the server whose id matches the repository/mirror id; on HTTP 401/403 the
        credentials of the other servers on the same host are tried.
        Versions are sorted Maven-style (3.0.0-rc2 < 3.0.0-rc10 < 3.0.0 < 3.0.1).
        One block is printed for each repository containing the artifact.

        $LASTEXITCODE is set to: 0 = found in at least one repository, 1 = not found,
        2 = invalid arguments or settings.xml missing / without repositories.
        Network and authentication errors are reported as warnings and the repository is skipped.

        Limitations: encrypted passwords ({...}, settings-security.xml) are not supported; <proxies> in
        settings.xml are ignored (the system proxy is used); Maven Central is queried only if explicitly configured.
    .PARAMETER Artifact
        Artifact to look up, in the form groupId:artifactId (e.g. tools.jackson.core:jackson-databind).
    .PARAMETER Settings
        Path to settings.xml. Default: $env:USERPROFILE\.m2\settings.xml
    .PARAMETER TimeoutSec
        HTTP timeout in seconds. Default: 30
    .PARAMETER Insecure
        Disables TLS certificate verification.
    .EXAMPLE
        mvn-art-ver tools.jackson.core:jackson-databind
    .EXAMPLE
        mvn-art-ver org.slf4j:slf4j-api -Settings C:\work\settings.xml -TimeoutSec 60 -Insecure
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string]$Artifact,

        [string]$Settings,

        [double]$TimeoutSec = 30,

        [switch]$Insecure
    )

    $qualifierRank = @{
        'alpha' = 1; 'a' = 1
        'beta' = 2; 'b' = 2
        'milestone' = 3; 'm' = 3
        'rc' = 4; 'cr' = 4
        'snapshot' = 5
        'ga' = 6; 'final' = 6; 'release' = 6
        'sp' = 7
    }

    function Get-ChildElements($Node, [string]$Name) {
        foreach ($c in $Node.ChildNodes) {
            if ($c.NodeType -eq [System.Xml.XmlNodeType]::Element -and $c.LocalName -eq $Name) { $c }
        }
    }

    function Get-ChildText($Node, [string]$Name) {
        $c = Get-ChildElements $Node $Name | Select-Object -First 1
        if ($null -ne $c -and $c.InnerText) { return $c.InnerText.Trim() }
        return $null
    }

    # Namespace-agnostic path lookup
    function Find-All($Node, [string[]]$Path) {
        $nodes = @(, $Node)
        foreach ($name in $Path) {
            $nodes = @(foreach ($n in $nodes) { Get-ChildElements $n $name })
        }
        $nodes
    }

    function ConvertTo-XmlDocument([string]$Text) {
        $readerSettings = New-Object System.Xml.XmlReaderSettings
        $readerSettings.DtdProcessing = [System.Xml.DtdProcessing]::Ignore
        $readerSettings.XmlResolver = $null
        $reader = [System.Xml.XmlReader]::Create((New-Object System.IO.StringReader($Text)), $readerSettings)
        try {
            $doc = New-Object System.Xml.XmlDocument
            $doc.Load($reader)
            return $doc
        } finally {
            $reader.Dispose()
        }
    }

    function Get-Netloc([string]$Url) {
        if ($Url -match '^[^:/?#]+://([^/?#]*)') { return $Matches[1] }
        return ''
    }

    function Get-BasicAuth($Creds) {
        $user = $Creds[0]; $pass = $Creds[1]
        if (-not $user -or $null -eq $pass) { return $null }
        if ($pass.StartsWith('{') -and $pass.EndsWith('}')) {
            if ($encryptedWarned.Add($user)) { Write-Warning "encrypted password for user '$user' is not supported" }
            return $null
        }
        return 'Basic ' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("${user}:${pass}"))
    }

    # Returns @{ Status = <int>; Body = <string> } for any HTTP response; throws on network errors.
    function Invoke-HttpGet([string]$Url, $Auth) {
        $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.UserAgent = 'mvn-inspector'
        $req.Timeout = [int]($TimeoutSec * 1000)
        $req.ReadWriteTimeout = [int]($TimeoutSec * 1000)
        if ($Auth) { $req.Headers['Authorization'] = $Auth }
        if ($Insecure) { $req.ServerCertificateValidationCallback = [CommandLineToolkit.InsecureTls]::Callback }
        $resp = $null
        try {
            try {
                $resp = $req.GetResponse()
            } catch {
                $ex = $_.Exception
                while ($ex -and -not ($ex -is [System.Net.WebException])) { $ex = $ex.InnerException }
                if ($ex -and $ex.Response -is [System.Net.HttpWebResponse]) {
                    $status = [int]$ex.Response.StatusCode
                    $ex.Response.Dispose()
                    return @{ Status = $status; Body = $null }
                }
                if ($ex) { throw $ex }
                throw
            }
            $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
            return @{ Status = [int]$resp.StatusCode; Body = $body }
        } finally {
            if ($resp) { $resp.Dispose() }
        }
    }

    function Get-VersionsFromMetadata([string]$Text) {
        $doc = ConvertTo-XmlDocument $Text
        $nodes = @(Find-All $doc.DocumentElement @('versioning', 'versions', 'version'))
        return , @(foreach ($v in $nodes) { if ($v.InnerText) { $v.InnerText.Trim() } })
    }

    function Get-VersionsFromListing([string]$Text) {
        $versions = New-Object System.Collections.Generic.List[string]
        foreach ($m in [regex]::Matches($Text, 'href="([^"?#]+)/"')) {
            $name = [Uri]::UnescapeDataString(($m.Groups[1].Value.TrimEnd('/') -split '/')[-1])
            if ($name -and $name -ne '..' -and -not $versions.Contains($name)) { $versions.Add($name) }
        }
        return , $versions.ToArray()
    }

    # Returns @{ Versions = <string[] or $null> } or @{ AuthFailed = <status> }; throws on network errors.
    function Get-RepoVersions([string]$BaseUrl, [string]$Path, $Auth) {
        $r = Invoke-HttpGet "$BaseUrl/${Path}maven-metadata.xml" $Auth
        if ($r.Status -eq 401 -or $r.Status -eq 403) { return @{ AuthFailed = $r.Status } }
        if ($r.Status -ge 200 -and $r.Status -lt 300) {
            $parsed = $null
            try { $parsed = Get-VersionsFromMetadata $r.Body } catch { $parsed = $null }
            if ($null -ne $parsed) { return @{ Versions = $parsed } }
        }
        $r = Invoke-HttpGet "$BaseUrl/$Path" $Auth
        if ($r.Status -eq 401 -or $r.Status -eq 403) { return @{ AuthFailed = $r.Status } }
        if ($r.Status -ge 200 -and $r.Status -lt 300) {
            $listed = Get-VersionsFromListing $r.Body
            if ($listed.Count -gt 0) { return @{ Versions = $listed } }
        }
        return @{ Versions = $null }
    }

    # Auth for the repo's own server id first, then servers of other entries on the same host.
    function Get-CandidateAuths($RepoId, [string]$Url) {
        $host_ = Get-Netloc $Url
        $ids = @($RepoId) + @(foreach ($r in $repos) { if ($r.Id -ne $RepoId -and (Get-Netloc $r.Url) -eq $host_) { $r.Id } })
        $auths = New-Object System.Collections.Generic.List[string]
        foreach ($sid in $ids) {
            if ($null -ne $sid -and $servers.ContainsKey($sid)) {
                $a = Get-BasicAuth $servers[$sid]
                if ($a -and -not $auths.Contains($a)) { $auths.Add($a) }
            }
        }
        return , $auths.ToArray()
    }

    function Invoke-RepoQuery($RepoId, [string]$Url, [string]$Path) {
        $own = if ($null -ne $RepoId -and $servers.ContainsKey($RepoId)) { Get-BasicAuth $servers[$RepoId] } else { $null }
        $attempts = New-Object System.Collections.Generic.List[object]
        $attempts.Add($own)
        foreach ($a in (Get-CandidateAuths $RepoId $Url)) { if (-not $attempts.Contains($a)) { $attempts.Add($a) } }
        $last = $null
        foreach ($auth in $attempts) {
            $result = Get-RepoVersions $Url $Path $auth
            if (-not $result.ContainsKey('AuthFailed')) { return $result.Versions }
            $last = $result.AuthFailed
        }
        Write-Warning "${Url}: authentication failed (HTTP $last)"
        return $null
    }

    # Key element: @(rank, normalizedNumber, qualifier). Numbers are kept as strings to support any size.
    function Get-VersionKey([string]$Version) {
        $key = New-Object System.Collections.Generic.List[object]
        foreach ($m in [regex]::Matches($Version, '\d+|[a-zA-Z]+')) {
            $t = $m.Value
            if ($t -match '^\d+$') {
                $n = $t.TrimStart('0'); if (-not $n) { $n = '0' }
                $key.Add(@(6, $n, ''))
            } else {
                $t = $t.ToLowerInvariant()
                if ($qualifierRank.ContainsKey($t)) { $key.Add(@($qualifierRank[$t], '0', '')) } else { $key.Add(@(8, '0', $t)) }
            }
        }
        while ($key.Count -gt 0 -and $key[$key.Count - 1][0] -eq 6 -and $key[$key.Count - 1][1] -eq '0' -and $key[$key.Count - 1][2] -eq '') {
            $key.RemoveAt($key.Count - 1)
        }
        return , $key.ToArray()
    }

    function Compare-VersionKey($A, $B) {
        $release = @(6, '0', '')
        $width = [Math]::Max($A.Count, $B.Count)
        for ($i = 0; $i -lt $width; $i++) {
            $x = if ($i -lt $A.Count) { $A[$i] } else { $release }
            $y = if ($i -lt $B.Count) { $B[$i] } else { $release }
            if ($x[0] -ne $y[0]) { return [Math]::Sign($x[0] - $y[0]) }
            if ($x[1].Length -ne $y[1].Length) { return [Math]::Sign($x[1].Length - $y[1].Length) }
            $c = [string]::CompareOrdinal($x[1], $y[1]); if ($c -ne 0) { return [Math]::Sign($c) }
            $c = [string]::CompareOrdinal($x[2], $y[2]); if ($c -ne 0) { return [Math]::Sign($c) }
        }
        return 0
    }

    function Sort-MavenVersions([string[]]$Versions) {
        $items = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt $Versions.Count; $i++) {
            $items.Add([pscustomobject]@{ Version = $Versions[$i]; Key = (Get-VersionKey $Versions[$i]); Index = $i })
        }
        # Stable insertion sort (lists are small)
        for ($i = 1; $i -lt $items.Count; $i++) {
            $cur = $items[$i]; $j = $i - 1
            while ($j -ge 0 -and (Compare-VersionKey $items[$j].Key $cur.Key) -gt 0) { $items[$j + 1] = $items[$j]; $j-- }
            $items[$j + 1] = $cur
        }
        return , @($items | ForEach-Object { $_.Version })
    }

    if ($Artifact -notmatch '^[\w.\-]+:[\w.\-]+\z') {
        $global:LASTEXITCODE = 2
        Write-Error "artifact must be in the form groupId:artifactId"
        return
    }

    if (-not $Settings) {
        $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
        $Settings = Join-Path (Join-Path $userHome '.m2') 'settings.xml'
    }
    $Settings = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Settings)
    if (-not (Test-Path -LiteralPath $Settings -PathType Leaf)) {
        $global:LASTEXITCODE = 2
        Write-Error "settings file not found: $Settings"
        return
    }

    try {
        $root = (ConvertTo-XmlDocument ([System.IO.File]::ReadAllText($Settings))).DocumentElement
    } catch {
        $global:LASTEXITCODE = 2
        Write-Error "cannot parse ${Settings}: $($_.Exception.Message)"
        return
    }

    $servers = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    $encryptedWarned = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($s in (Find-All $root @('servers', 'server'))) {
        $sid = Get-ChildText $s 'id'
        if ($sid) { $servers[$sid] = @((Get-ChildText $s 'username'), (Get-ChildText $s 'password')) }
    }

    $repos = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $entries = @(Find-All $root @('mirrors', 'mirror')) + @(Find-All $root @('profiles', 'profile', 'repositories', 'repository'))
    foreach ($e in $entries) {
        $url = Get-ChildText $e 'url'
        if (-not $url) { continue }
        $url = $url.TrimEnd('/')
        if (-not $seen.Add($url)) { continue }
        $repos.Add([pscustomobject]@{ Id = (Get-ChildText $e 'id'); Url = $url })
    }
    if ($repos.Count -eq 0) {
        $global:LASTEXITCODE = 2
        Write-Error "no repositories or mirrors configured in $Settings"
        return
    }

    if ($Insecure -and -not ('CommandLineToolkit.InsecureTls' -as [type])) {
        Add-Type -TypeDefinition @'
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;
namespace CommandLineToolkit {
    public static class InsecureTls {
        public static bool Accept(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors) { return true; }
        public static RemoteCertificateValidationCallback Callback { get { return Accept; } }
    }
}
'@
    }
    if ($PSVersionTable.PSEdition -ne 'Core') {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    }

    $groupId, $artifactId = $Artifact -split ':'
    $path = "$($groupId.Replace('.', '/'))/$artifactId/"

    $found = $false
    foreach ($repo in $repos) {
        try {
            $versions = @(Invoke-RepoQuery $repo.Id $repo.Url $path)
            $versions = @($versions -ne $null)
        } catch {
            $ex = $_.Exception
            while ($ex.InnerException -and $ex -is [System.Management.Automation.MethodInvocationException]) { $ex = $ex.InnerException }
            Write-Warning "$($repo.Url): $($ex.Message)"
            continue
        }
        if ($versions.Count -eq 0) { continue }
        if ($found) { '' }
        $found = $true
        "Artifact: $Artifact"
        "Repository: $($repo.Url)"
        'Available versions:'
        foreach ($v in (Sort-MavenVersions $versions)) { "  $v" }
    }
    $global:LASTEXITCODE = if ($found) { 0 } else { 1 }
}

Set-Alias -Name mvn-art-ver -Value Get-MavenArtifactVersion
