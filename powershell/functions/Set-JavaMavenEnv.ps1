function Set-JavaMavenEnv {
    <#
    .SYNOPSIS
        Switches the current session to a specific JDK and Maven version.
    .DESCRIPTION
        Looks up a JDK folder and a Maven folder under -JavaRoot, sets JAVA_HOME and M2_HOME
        for the current session and puts their bin folders at the beginning of PATH
        (removing any other entry located under -JavaRoot).
        Changes only affect the current PowerShell session.
    .PARAMETER JavaVersion
        JDK version, matched against folder names "<v>", "jdk-<v>*", "jdk<v>*". "7" and "8" are mapped to "1.7" and "1.8".
    .PARAMETER MavenVersion
        Maven version, matched against folder names "<v>" and "apache-maven-<v>*".
    .PARAMETER JavaRoot
        Folder containing the JDK and Maven installations. Default: $env:USERPROFILE\Java
    .EXAMPLE
        use-java-mvn 17 3.9
    .EXAMPLE
        use-java-mvn -JavaVersion 8 -MavenVersion 3.6.3
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string]$JavaVersion,

        [Parameter(Mandatory = $true, Position = 1)]
        [string]$MavenVersion,

        [string]$JavaRoot = "$env:USERPROFILE\Java"
    )

    # Shortcuts "7" -> "1.7" and "8" -> "1.8"
    if ($JavaVersion -eq "7") {
        $JavaVersion = "1.7"
    } elseif ($JavaVersion -eq "8") {
        $JavaVersion = "1.8"
    }

    # 1. Exact JDK folder lookup, avoiding false positives
    $matchedJdk = Get-ChildItem -Path $JavaRoot -Directory | Where-Object {
        $name = $_.Name
        $name -eq $JavaVersion -or
        $name -like "jdk-$JavaVersion*" -or
        $name -like "jdk$JavaVersion*"
    } | Select-Object -First 1

    if (-not $matchedJdk) {
        Write-Error "No JDK matching '$JavaVersion' found in $JavaRoot."
        return
    }

    $javaHomePath = $matchedJdk.FullName

    # 2. Maven folder lookup
    $matchedMaven = Get-ChildItem -Path $JavaRoot -Directory | Where-Object {
        $_.Name -eq $MavenVersion -or
        $_.Name -like "apache-maven-$MavenVersion*"
    } | Select-Object -First 1

    if (-not $matchedMaven) {
        Write-Error "No Maven matching '$MavenVersion' found in $JavaRoot."
        return
    }

    $mavenHomePath = $matchedMaven.FullName
    $mavenBinPath = Join-Path $mavenHomePath "bin"
    $javaBinPath = Join-Path $javaHomePath "bin"

    # 3. Session environment variables
    $env:JAVA_HOME = $javaHomePath
    $env:M2_HOME = $mavenHomePath

    # 4. Clean PATH and prepend the selected bin folders
    $cleanPath = ($env:Path -split ';' | Where-Object { $_ -notlike "$JavaRoot*" }) -join ';'
    $env:Path = "$javaBinPath;$mavenBinPath;$cleanPath"

    # 5. Summary
    Write-Host "Environment configured successfully!" -ForegroundColor Green
    Write-Host "  JAVA_HOME : $env:JAVA_HOME" -ForegroundColor Cyan
    Write-Host "  M2_HOME   : $env:M2_HOME" -ForegroundColor Cyan
    Write-Host "  Java ver. : $(java -version 2>&1 | Select-Object -First 1)" -ForegroundColor Yellow
    Write-Host "  Maven ver.: $(mvn -version | Select-Object -First 1)" -ForegroundColor Yellow
}

Set-Alias -Name use-java-mvn -Value Set-JavaMavenEnv
