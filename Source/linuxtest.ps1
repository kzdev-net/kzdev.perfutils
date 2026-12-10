<#
.SYNOPSIS
  Runs PerfUtils tests in a Linux container (Windows PowerShell 5.1 and PowerShell 7+).

.DESCRIPTION
  Entry point for the Linux container test workflow. This file lives next to linuxtest.dockerfile in the
  Source directory and has the same modes and options as linuxtest.sh.

  Modes:
    unit    Run the standard test suite in the Linux container (default). Not implemented yet.
    all     Run the standard and explicit suites. Not implemented yet.
    check   Verify the setup without building or running tests: derive the SDK line and runtime channels from
            the target frameworks, verify Source/global.json is on that SDK line, verify Docker is reachable in
            Linux containers mode, and verify the results directory can be used.
    clean   Remove the Linux test artifacts. Not implemented yet.

  Options (parsed by this script, not by the PowerShell parameter binder, so that usage errors exit 2):
    -ResultsDir <path>   Results directory (default: <repo>/TestResults/linux).
    -Tfm <tfm>           Target framework filter (reserved for a later phase).
    -TestFilter <expr>   Test filter expression (reserved for a later phase).
    -Coverage            Collect coverage (reserved for a later phase).
    -RemoveNugetVolume   With 'clean', also remove the NuGet cache volume (reserved for a later phase).
    -Help                Show usage and exit 0.

  Exit codes: 0 = pass, 1 = test failure (reserved for run modes), 2 = guard, usage, or environment problem, or a
  mode that is not implemented yet (nothing was tested).

.EXAMPLE
  .\linuxtest.ps1 check
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:LtExcludedDirectoryNames = @(
    'bin', 'obj', '.vs', '.idea', '.vscode', 'TestResults', 'linux-tests-results', 'BenchmarkDotNet.Artifacts',
    'node_modules', '.git')
$script:LtModes = @('unit', 'all', 'check', 'clean')
$script:LtLabelWidth = 19

#region Output helpers

function Write-LtOut {
    param([string]$Text)
    [Console]::Out.WriteLine($Text)
}

function Write-LtErr {
    param([string]$Text)
    [Console]::Error.WriteLine($Text)
}

function Get-LtUsageLines {
    return @(
        'Usage: linuxtest.ps1 [unit|all|check|clean] [options]',
        '',
        'Modes (default: unit):',
        '  unit     Run the standard test suite in the Linux container (not implemented yet).',
        '  all      Run the standard and explicit test suites (not implemented yet).',
        '  check    Verify SDK/runtime derivation, global.json, Docker, and the results directory.',
        '  clean    Remove Linux test artifacts (not implemented yet).',
        '',
        'Options:',
        '  -ResultsDir <path>   Results directory (default: <repo>/TestResults/linux).',
        '  -Tfm <tfm>           Target framework filter (reserved).',
        '  -TestFilter <expr>   Test filter expression (reserved).',
        '  -Coverage            Collect coverage (reserved).',
        '  -RemoveNugetVolume   With clean, also remove the NuGet cache volume (reserved).',
        '  -Help                Show this help and exit 0.',
        '',
        'Exit codes: 0 = pass, 1 = test failure, 2 = guard, usage, or environment problem (nothing was tested).')
}

function Write-LtReportLine {
    param([string]$Label, [string]$Text)
    Write-LtOut ('  ' + $Label.PadRight($script:LtLabelWidth) + ': ' + $Text)
}

#endregion

#region Result helpers

function New-LtResult {
    param([string]$Name, [string]$Status, [string]$Message, [string]$Value)
    return [pscustomobject]@{
        Name    = $Name
        Status  = $Status
        Message = $Message
        Value   = $Value
    }
}

function Get-LtResultText {
    param([object]$Result)
    if ($Result.Status -eq 'PASS') {
        return $Result.Value
    }
    if ($Result.Status -eq 'SKIPPED') {
        return 'SKIPPED (' + $Result.Message + ')'
    }
    if ([string]::IsNullOrEmpty($Result.Value)) {
        return 'FAIL: ' + $Result.Message
    }
    return $Result.Value + ' - FAIL: ' + $Result.Message
}

#endregion

#region Argument parsing

function Set-LtFirstError {
    param([hashtable]$Parsed, [string]$Message)
    if ($null -eq $Parsed.Error) {
        $Parsed.Error = $Message
    }
}

function ConvertFrom-LtArguments {
    param([object[]]$Arguments)

    $parsed = @{
        Mode              = $null
        ResultsDir        = $null
        Tfm               = $null
        TestFilter        = $null
        Coverage          = $false
        RemoveNugetVolume = $false
        Help              = $false
        Error             = $null
    }
    $valueOptions = @{ 'resultsdir' = 'ResultsDir'; 'tfm' = 'Tfm'; 'testfilter' = 'TestFilter' }
    $flagOptions = @{ 'coverage' = 'Coverage'; 'removenugetvolume' = 'RemoveNugetVolume'; 'help' = 'Help'; 'h' = 'Help' }

    $index = 0
    while ($index -lt $Arguments.Count) {
        $arg = [string]$Arguments[$index]
        $index++

        if ($arg -ceq '--help') {
            $parsed.Help = $true
            continue
        }

        if (-not $arg.StartsWith('-')) {
            if ($null -ne $parsed.Mode) {
                Set-LtFirstError $parsed ("more than one mode specified ('" + $parsed.Mode + "' and '" + $arg + "')")
            }
            else {
                $parsed.Mode = $arg
            }
            continue
        }

        $body = $arg.Substring(1)
        $inline = $null
        $colon = $body.IndexOf(':')
        if ($colon -ge 0) {
            $inline = $body.Substring($colon + 1)
            $body = $body.Substring(0, $colon)
        }

        if ($valueOptions.ContainsKey($body)) {
            $key = [string]$valueOptions[$body]
            $value = $null
            if ($null -ne $inline) {
                $value = $inline
            }
            elseif (($index -lt $Arguments.Count) -and (-not ([string]$Arguments[$index]).StartsWith('-'))) {
                $value = [string]$Arguments[$index]
                $index++
            }
            else {
                Set-LtFirstError $parsed ("option '-" + $key + "' requires a value")
                continue
            }
            if ([string]::IsNullOrWhiteSpace($value)) {
                Set-LtFirstError $parsed ("option '-" + $key + "' requires a non-empty value")
                continue
            }
            $parsed[$key] = $value
            continue
        }

        if ($flagOptions.ContainsKey($body)) {
            $key = [string]$flagOptions[$body]
            if ($null -ne $inline) {
                Set-LtFirstError $parsed ("option '" + $arg + "' does not take a value")
                continue
            }
            $parsed[$key] = $true
            continue
        }

        Set-LtFirstError $parsed ("unknown option '" + $arg + "'")
    }

    if ($null -eq $parsed.Mode) {
        $parsed.Mode = 'unit'
    }
    else {
        $parsed.Mode = ([string]$parsed.Mode).ToLowerInvariant()
        if (($script:LtModes -notcontains $parsed.Mode) -and ($null -eq $parsed.Error)) {
            $parsed.Error = "unknown mode '" + $parsed.Mode + "'"
        }
    }

    return $parsed
}

#endregion

#region Paths

function Get-LtSourceRoot {
    $root = $PSScriptRoot
    if ([string]::IsNullOrEmpty($root)) {
        $root = Split-Path -Parent $MyInvocation.MyCommand.Path
    }
    $root = [System.IO.Path]::GetFullPath($root)
    $trimmed = $root.TrimEnd([char]'\', [char]'/')
    if ($trimmed.Length -eq 0) {
        return $root
    }
    return $trimmed
}

function Resolve-LtResultsDirectory {
    param([string]$ResultsDir, [string]$SourceRoot)

    $path = $ResultsDir
    if ([string]::IsNullOrEmpty($path)) {
        $repoRoot = [System.IO.Path]::GetDirectoryName($SourceRoot)
        $path = Join-Path (Join-Path $repoRoot 'TestResults') 'linux'
    }
    elseif (-not [System.IO.Path]::IsPathRooted($path)) {
        $path = Join-Path (Get-Location).ProviderPath $path
    }
    $full = [System.IO.Path]::GetFullPath($path)
    $trimmed = $full.TrimEnd([char]'\', [char]'/')
    if ($trimmed.Length -eq 0 -or $trimmed.EndsWith(':')) {
        return $full
    }
    return $trimmed
}

#endregion

#region Derivation

function Get-LtScanFiles {
    param([string]$Root)

    $fullPaths = New-Object System.Collections.Generic.List[string]
    $relativePaths = New-Object System.Collections.Generic.List[string]
    $pending = New-Object System.Collections.Generic.Stack[string]
    $pending.Push($Root)
    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        foreach ($file in [System.IO.Directory]::GetFiles($directory)) {
            $name = [System.IO.Path]::GetFileName($file)
            if (($name -ceq 'Directory.Build.props') -or ($name -ceq 'Directory.Build.targets') -or
                $name.EndsWith('.csproj', [System.StringComparison]::Ordinal)) {
                $fullPaths.Add($file)
                $relative = $file.Substring($Root.Length).TrimStart([char]'\', [char]'/').Replace('\', '/')
                $relativePaths.Add($relative)
            }
        }
        foreach ($subDirectory in [System.IO.Directory]::GetDirectories($directory)) {
            $subName = [System.IO.Path]::GetFileName($subDirectory)
            if ($script:LtExcludedDirectoryNames -cnotcontains $subName) {
                $pending.Push($subDirectory)
            }
        }
    }

    $keys = $relativePaths.ToArray()
    $items = $fullPaths.ToArray()
    [System.Array]::Sort($keys, $items, [System.StringComparer]::Ordinal)
    $result = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $keys.Length; $i++) {
        $result.Add([pscustomobject]@{ Full = $items[$i]; Relative = $keys[$i] })
    }
    return $result.ToArray()
}

function Get-LtDerivation {
    param([string]$SourceRoot)

    $declarations = New-Object System.Collections.Generic.List[object]
    $ignored = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    $commentPattern = '<!--.*?(?:-->|\z)'
    $elementPattern = '<TargetFrameworks?(?:\s[^>]*)?>([^<]*)</TargetFrameworks?\s*>'
    $tokenPattern = '^net([0-9]+)\.([0-9]+)(-.+)?$'

    foreach ($file in @(Get-LtScanFiles -Root $SourceRoot)) {
        $text = [System.IO.File]::ReadAllText($file.Full)
        $text = [regex]::Replace($text, $commentPattern, '', [System.Text.RegularExpressions.RegexOptions]::Singleline)
        $elements = [regex]::Matches($text, $elementPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        foreach ($element in $elements) {
            foreach ($rawToken in $element.Groups[1].Value.Split(';')) {
                $token = $rawToken.Trim()
                if ($token.Length -eq 0) {
                    continue
                }
                if ($token.Contains('$(')) {
                    $ignored.Add($token)
                    $warnings.Add("WARNING: unresolved MSBuild property in target framework value '" + $token + "' in " +
                        $file.Relative + '; it was ignored.')
                    continue
                }
                $match = [regex]::Match($token, $tokenPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if ($match.Success -and ([int]$match.Groups[1].Value -ge 5)) {
                    $version = [string][int]$match.Groups[1].Value + '.' + [string][int]$match.Groups[2].Value
                    if ($match.Groups[3].Success -and $match.Groups[3].Value.Length -gt 0) {
                        $warnings.Add("WARNING: platform-specific target framework '" + $token + "' in " + $file.Relative +
                            ' was normalized to net' + $version + '; it generally cannot build in a Linux container.')
                    }
                    $declarations.Add([pscustomobject]@{ Relative = $file.Relative; Version = $version })
                }
                else {
                    $ignored.Add($token)
                }
            }
        }
    }

    $allVersions = @($declarations | ForEach-Object { $_.Version } | Select-Object -Unique |
            Sort-Object -Property @{ Expression = { [version]$_ } } -Descending)
    $testVersions = @($declarations | Where-Object { $_.Relative.StartsWith('Tst/', [System.StringComparison]::Ordinal) } |
            ForEach-Object { $_.Version } | Select-Object -Unique |
            Sort-Object -Property @{ Expression = { [version]$_ } } -Descending)

    $failure = ''
    $highest = ''
    $sdkLine = ''
    $sources = @()
    $channels = ''
    if ($allVersions.Count -eq 0) {
        $failure = 'NoTfms'
    }
    else {
        $sdkLine = [string]$allVersions[0]
        $highest = 'net' + $sdkLine
        $sources = @($declarations | Where-Object { $_.Version -eq $sdkLine } | ForEach-Object { $_.Relative } |
                Select-Object -Unique)
        if ($testVersions.Count -eq 0) {
            $failure = 'NoTestTfms'
        }
        else {
            $channelVersions = @($testVersions | Where-Object { $_ -ne $sdkLine } |
                    Sort-Object -Property @{ Expression = { [version]$_ } })
            $channels = $channelVersions -join ','
        }
    }

    $ignoredUnique = @($ignored | Select-Object -Unique)
    if ($ignoredUnique.Count -gt 0) {
        $ignoredKeys = [string[]]$ignoredUnique
        [System.Array]::Sort($ignoredKeys, [System.StringComparer]::Ordinal)
        $ignoredUnique = $ignoredKeys
    }

    return [pscustomobject]@{
        Failure          = $failure
        AllTfms          = @($allVersions | ForEach-Object { 'net' + $_ })
        HighestTfm       = $highest
        SdkLine          = $sdkLine
        TestTfms         = @($testVersions | ForEach-Object { 'net' + $_ })
        RuntimeChannels  = $channels
        HighestSources   = $sources
        IgnoredTfms      = $ignoredUnique
        Warnings         = @($warnings | Select-Object -Unique)
    }
}

function Get-LtDockerBuildArgs {
    param([object]$Derivation)
    return @(
        '--build-arg', ('SDK_VERSION=' + $Derivation.SdkLine),
        '--build-arg', ('RUNTIME_CHANNELS=' + $Derivation.RuntimeChannels))
}

#endregion

#region Guard checks

function Test-LtLayout {
    param([string]$SourceRoot)

    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('linuxtest.dockerfile', 'global.json')) {
        if (-not [System.IO.File]::Exists((Join-Path $SourceRoot $name))) {
            $missing.Add($name)
        }
    }
    if ($missing.Count -gt 0) {
        return New-LtResult 'Layout' 'FAIL' ('missing required file(s) in ' + $SourceRoot + ': ' + ($missing -join ', ') +
            '. linuxtest must run from the Source directory next to linuxtest.dockerfile and global.json.') ''
    }
    return New-LtResult 'Layout' 'PASS' '' 'OK'
}

function Test-LtGlobalJson {
    param([string]$SourceRoot, [object]$Derivation)

    $path = Join-Path $SourceRoot 'global.json'
    if (-not [System.IO.File]::Exists($path)) {
        return New-LtResult 'global.json' 'SKIPPED' 'global.json is missing' ''
    }
    $text = [System.IO.File]::ReadAllText($path)
    $match = [regex]::Match($text, '"sdk"\s*:\s*\{[^}]*"version"\s*:\s*"([^"]*)"')
    if (-not $match.Success) {
        return New-LtResult 'global.json' 'FAIL' ('Source/global.json has no sdk.version value. Set sdk.version to a ' +
            $Derivation.SdkLine + '.x SDK.') ''
    }
    $actual = $match.Groups[1].Value
    $versionMatch = [regex]::Match($actual, '^([0-9]+)\.([0-9]+)([.-].*)?$')
    if (-not $versionMatch.Success) {
        return New-LtResult 'global.json' 'FAIL' ("Source/global.json sdk.version '" + $actual +
            "' is not a parsable version (expected <major>.<minor>.<patch>). Set it to a " + $Derivation.SdkLine +
            '.x SDK.') ''
    }
    $actualLine = [string][int]$versionMatch.Groups[1].Value + '.' + [string][int]$versionMatch.Groups[2].Value
    $value = $actual + ' (line ' + $actualLine + ')'
    if ($actualLine -ne $Derivation.SdkLine) {
        $message = 'DRIFT: highest target framework is ' + $Derivation.HighestTfm + ' (SDK line ' + $Derivation.SdkLine +
            ', declared in ' + $Derivation.HighestSources[0] + '), but Source/global.json sdk.version is ' + $actual +
            ' (line ' + $actualLine + '). Update sdk.version in Source/global.json to a ' + $Derivation.SdkLine +
            '.x SDK, or correct the TargetFrameworks declaration.'
        return New-LtResult 'global.json' 'FAIL' $message $value
    }
    return New-LtResult 'global.json' 'PASS' '' ($value + ' - OK')
}

function Test-LtDockerPreflight {
    $command = Get-Command -Name 'docker' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) {
        return New-LtResult 'Docker' 'FAIL' 'Docker CLI not found on PATH.' ''
    }

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $command.Path
    $startInfo.Arguments = 'info --format "{{.OSType}}|{{.ServerVersion}}"'
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true

    $stdout = ''
    $stderr = ''
    $exitCode = 0
    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
        try {
            $outTask = $process.StandardOutput.ReadToEndAsync()
            $errTask = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit()
            $stdout = $outTask.Result
            $stderr = $errTask.Result
            $exitCode = $process.ExitCode
        }
        finally {
            $process.Dispose()
        }
    }
    catch {
        return New-LtResult 'Docker' 'FAIL' ("Cannot run the Docker CLI '" + $command.Path + "': " + $_.Exception.Message) ''
    }

    $errorLine = ''
    foreach ($line in ($stderr -split "\r?\n")) {
        if ($line.Trim().Length -gt 0) {
            $errorLine = $line.Trim()
            break
        }
    }
    $outputLine = ''
    foreach ($line in ($stdout -split "\r?\n")) {
        if ($line.Trim().Length -gt 0) {
            $outputLine = $line.Trim()
            break
        }
    }

    $separator = $outputLine.IndexOf('|')
    if (($exitCode -ne 0) -or ($outputLine.Length -eq 0) -or ($separator -lt 0)) {
        $message = 'Cannot reach the Docker daemon'
        if ($errorLine.Length -gt 0) {
            $message += ': ' + $errorLine.TrimEnd('.')
        }
        $message += '. Start Docker Desktop or the Docker service.'
        return New-LtResult 'Docker' 'FAIL' $message ''
    }

    $osType = $outputLine.Substring(0, $separator).Trim()
    $serverVersion = $outputLine.Substring($separator + 1).Trim()
    if ($osType.ToLowerInvariant() -ne 'linux') {
        return New-LtResult 'Docker' 'FAIL' ('Docker is not in Linux containers mode (OSType=' + $osType +
            '). Switch Docker to Linux containers.') ''
    }
    return New-LtResult 'Docker' 'PASS' '' ('OK - Linux containers, server ' + $serverVersion)
}

function Test-LtResultsDirectory {
    param([string]$Path)

    $probeDirectory = $null
    $willCreate = $false
    if ([System.IO.File]::Exists($Path)) {
        return New-LtResult 'Results directory' 'FAIL' 'the path exists and is a file, not a directory.' $Path
    }
    if ([System.IO.Directory]::Exists($Path)) {
        $probeDirectory = $Path
    }
    else {
        $willCreate = $true
        $ancestor = [System.IO.Path]::GetDirectoryName($Path)
        while (($null -ne $ancestor) -and (-not [System.IO.Directory]::Exists($ancestor)) -and
            (-not [System.IO.File]::Exists($ancestor))) {
            $ancestor = [System.IO.Path]::GetDirectoryName($ancestor)
        }
        if ($null -eq $ancestor) {
            return New-LtResult 'Results directory' 'FAIL' 'no existing parent directory was found for the path.' $Path
        }
        if (-not [System.IO.Directory]::Exists($ancestor)) {
            return New-LtResult 'Results directory' 'FAIL' ("cannot create the results directory because '" + $ancestor +
                "' is not a directory.") $Path
        }
        $probeDirectory = $ancestor
    }

    $probeFile = Join-Path $probeDirectory ('.linuxtest-probe-' + [guid]::NewGuid().ToString('N'))
    $writable = $true
    try {
        [System.IO.File]::Create($probeFile).Dispose()
    }
    catch {
        $writable = $false
    }
    finally {
        if ([System.IO.File]::Exists($probeFile)) {
            [System.IO.File]::Delete($probeFile)
        }
    }
    if (-not $writable) {
        return New-LtResult 'Results directory' 'FAIL' ("'" + $probeDirectory + "' is not writable.") $Path
    }
    if ($willCreate) {
        return New-LtResult 'Results directory' 'PASS' '' ($Path + ' - OK (will be created)')
    }
    return New-LtResult 'Results directory' 'PASS' '' ($Path + ' - OK')
}

#endregion

#region Modes

function Format-LtTfmList {
    param([string[]]$Tfms)
    return ($Tfms -join ', ')
}

function Invoke-LtCheck {
    param([string]$SourceRoot, [string]$ResultsDir)

    $problems = 0
    Write-LtOut 'linuxtest check'
    Write-LtReportLine 'Source root' $SourceRoot

    $layout = Test-LtLayout -SourceRoot $SourceRoot
    if ($layout.Status -eq 'FAIL') {
        Write-LtReportLine 'Layout' (Get-LtResultText $layout)
        $problems++
    }

    $derivation = Get-LtDerivation -SourceRoot $SourceRoot

    if ($derivation.Failure -eq 'NoTfms') {
        $message = 'no .NET 5+ target framework is declared in Directory.Build.props, Directory.Build.targets, or ' +
            '*.csproj files under the Source directory.'
        Write-LtReportLine 'Highest TFM' ('FAIL: ' + $message)
        Write-LtReportLine 'SDK line' 'SKIPPED (no TFMs)'
        Write-LtReportLine 'Test TFMs' 'SKIPPED (no TFMs)'
        Write-LtReportLine 'Runtime channels' 'SKIPPED (no TFMs)'
        $problems++
    }
    else {
        Write-LtReportLine 'Highest TFM' ($derivation.HighestTfm + ' (declared in: ' + ($derivation.HighestSources -join ', ') + ')')
        Write-LtReportLine 'SDK line' $derivation.SdkLine
        if ($derivation.Failure -eq 'NoTestTfms') {
            Write-LtReportLine 'Test TFMs' ('FAIL: no .NET 5+ target framework is declared under Tst; ' +
                'runtime channels cannot be derived.')
            Write-LtReportLine 'Runtime channels' 'SKIPPED (no test TFMs)'
            $problems++
        }
        else {
            Write-LtReportLine 'Test TFMs' (Format-LtTfmList $derivation.TestTfms)
            $channelText = $derivation.RuntimeChannels
            if ($channelText.Length -eq 0) {
                $channelText = '(none)'
            }
            Write-LtReportLine 'Runtime channels' $channelText
        }
    }

    if ($derivation.IgnoredTfms.Count -gt 0) {
        Write-LtReportLine 'Ignored TFMs' (Format-LtTfmList $derivation.IgnoredTfms)
    }
    else {
        Write-LtReportLine 'Ignored TFMs' '(none)'
    }

    if ($derivation.Failure -eq 'NoTfms') {
        Write-LtReportLine 'global.json SDK' 'SKIPPED (no TFMs)'
        Write-LtReportLine 'Docker build args' 'SKIPPED (no TFMs)'
    }
    elseif ($derivation.Failure -eq 'NoTestTfms') {
        Write-LtReportLine 'global.json SDK' 'SKIPPED (no test TFMs)'
        Write-LtReportLine 'Docker build args' 'SKIPPED (no test TFMs)'
    }
    else {
        $drift = Test-LtGlobalJson -SourceRoot $SourceRoot -Derivation $derivation
        Write-LtReportLine 'global.json SDK' (Get-LtResultText $drift)
        if ($drift.Status -eq 'FAIL') {
            $problems++
        }
        Write-LtReportLine 'Docker build args' ((Get-LtDockerBuildArgs -Derivation $derivation) -join ' ')
    }

    $docker = Test-LtDockerPreflight
    Write-LtReportLine 'Docker' (Get-LtResultText $docker)
    if ($docker.Status -eq 'FAIL') {
        $problems++
    }

    $resultsPath = Resolve-LtResultsDirectory -ResultsDir $ResultsDir -SourceRoot $SourceRoot
    $results = Test-LtResultsDirectory -Path $resultsPath
    Write-LtReportLine 'Results directory' (Get-LtResultText $results)
    if ($results.Status -eq 'FAIL') {
        $problems++
    }

    foreach ($warning in $derivation.Warnings) {
        Write-LtOut $warning
    }

    if ($problems -eq 0) {
        Write-LtOut 'linuxtest: PASS (check)'
        return 0
    }
    Write-LtOut ('linuxtest: FAIL (check) - ' + $problems + ' problem(s)')
    return 2
}

function Invoke-LtMain {
    param([object[]]$Arguments)

    $parsed = ConvertFrom-LtArguments -Arguments $Arguments
    if ($parsed.Help) {
        foreach ($line in (Get-LtUsageLines)) {
            Write-LtOut $line
        }
        return 0
    }
    if ($null -ne $parsed.Error) {
        Write-LtErr ('linuxtest: error: ' + $parsed.Error)
        foreach ($line in (Get-LtUsageLines)) {
            Write-LtErr $line
        }
        return 2
    }

    if ($parsed.Mode -ne 'check') {
        Write-LtOut ("linuxtest: '" + $parsed.Mode + "' is not implemented yet.")
        Write-LtOut ('linuxtest: FAIL (' + $parsed.Mode + ') - mode not implemented yet')
        return 2
    }

    $sourceRoot = Get-LtSourceRoot
    return (Invoke-LtCheck -SourceRoot $sourceRoot -ResultsDir $parsed.ResultsDir)
}

#endregion

$script:LtExitCode = 2
try {
    $script:LtExitCode = [int](Invoke-LtMain -Arguments @($args))
}
catch {
    Write-LtErr ('linuxtest: error: unexpected failure: ' + $_.Exception.Message)
    $script:LtExitCode = 2
}
exit $script:LtExitCode
