<#
.SYNOPSIS
  Runs PerfUtils tests in a Linux container (Windows PowerShell 5.1 and PowerShell 7+).

.DESCRIPTION
  Entry point for the Linux container test workflow. This file lives next to linuxtest.dockerfile in the
  Source directory and has the same modes and options as linuxtest.sh.

  Modes:
    unit    Run the standard test suite in the Linux container (default): verify the setup, build the image,
            verify the SDK and runtimes inside it, run the suite with the results directory and the NuGet cache
            volume mounted, and print a PASS or FAIL summary. Explicit tests are not run. -Tfm limits the run to
            one test target framework. -TestFilter is passed to --filter and still does not execute Explicit tests.
            -Coverage collects Cobertura XML under the results tree.
    all     Run the unit suite as 'unit' does, then the Explicit stress tests (TestMode=Explicit) of the five CI
            projects, one project per container, serialized, in the CI invocation shape. Every segment runs even
            when an earlier one fails. Explicit results are written to <results>/explicit. Prints one result line
            per segment and a PASS or FAIL summary (exit 2 when any segment could not be tested, else 1 when any
            segment failed). Expect a long run time. -Tfm applies to the unit segment and every Explicit project.
            -TestFilter applies to the unit segment as --filter and to Explicit projects as
            (TestMode=Explicit)&(<expression>). -Coverage collects Cobertura XML for the unit segment only;
            Explicit runs stay coverage-off.
    check   Verify the setup without building or running tests: derive the SDK line and runtime channels from
            the target frameworks, verify Source/global.json is on that SDK line, verify Docker is reachable in
            Linux containers mode, and verify the results directory can be used.
    clean   Remove the Linux test image (perfutils-linux-tests). A missing image is not an error. Refuses (exit 2)
            when containers created from the image exist; it never removes containers or host results. Without
            -RemoveNugetVolume the NuGet cache volume is left in place. With -RemoveNugetVolume the volume
            perfutils-linux-nuget is also removed; a missing volume is not an error.

  Options (parsed by this script, not by the PowerShell parameter binder, so that usage errors exit 2):
    -ResultsDir <path>   Results directory (default: <repo>/TestResults/linux).
    -Tfm <tfm>           Limit unit and all runs to one derived test target framework (for example net8.0).
    -TestFilter <expr>   Restrict unit tests with a --filter expression. With all, Explicit projects combine it
                         with TestMode=Explicit.
    -Coverage            Collect Cobertura coverage for unit and the all unit segment (default off). Explicit runs
                         stay coverage-off. Cannot be used with clean.
    -RemoveNugetVolume   With 'clean', also remove the NuGet cache volume perfutils-linux-nuget.
    -Help                Show usage and exit 0.

  Exit codes: 0 = pass, 1 = the test run executed and failed, 2 = no test verdict exists (guard, usage, or
  environment problem, image build or assertion failure, the container could not run, no result files were
  produced). For 'all', the exit code is 2 when any segment could not be tested, else 1 when any segment failed, else 0.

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
$script:LtImageName = 'perfutils-linux-tests'
$script:LtNugetVolumeName = 'perfutils-linux-nuget'
$script:LtNugetPackagesPath = '/nuget'
$script:LtContainerResultsPath = '/app/Tst/linux-tests-results'
$script:LtResultFilePattern = '.results.xml'
# Directory names excluded by Source/.dockerignore (exact, case-sensitive segment match).
$script:LtDockerIgnoredNames = @('bin', 'obj', 'TestResults', 'linux-tests-results', 'BenchmarkDotNet.Artifacts', '.vs', '.idea', '.vscode')
# Projects that define TestMode=Explicit tests; must equal the explicit_projects list of the CI job test-explicit
# (.github/workflows/ci.yml), in the same order. Each is Tst/<name>/<name>.csproj under the Source directory.
$script:LtExplicitProjects = @(
    'KZDev.PerfUtils.Memory.Heap.Sequential.UnitTests',
    'KZDev.PerfUtils.Memory.Heap.UnitTests',
    'KZDev.PerfUtils.Memory.Native.UnitTests',
    'KZDev.PerfUtils.Memory.Fixed.UnitTests',
    'KZDev.PerfUtils.Memory.UnitTests')
$script:LtExplicitHelperName = 'linuxtest-explicit.sh'
$script:LtContainerExplicitHelperPath = '/app/linuxtest-explicit.sh'
$script:LtExplicitResultsFolder = 'explicit'
$script:LtExplicitRunnerOverlayPath = 'Tst/xunit.runner.explicit.json'
$script:LtContainerChownHelperPath = '/app/linuxtest-chown.sh'
$script:LtCoverageCollectArgument = 'XPlat Code Coverage;Format=cobertura'
$script:LtCoverageFileSuffix = '.cobertura.xml'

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
        '  unit     Run the standard test suite in the Linux container.',
        '  all      Run the standard test suite, then the Explicit tests of the CI projects, one per container.',
        '  check    Verify SDK/runtime derivation, global.json, Docker, and the results directory.',
        '  clean    Remove the Linux test image (perfutils-linux-tests).',
        '',
        'Options:',
        '  -ResultsDir <path>   Results directory (default: <repo>/TestResults/linux).',
        '  -Tfm <tfm>           Limit unit and all runs to one test target framework (for example net8.0).',
        '  -TestFilter <expr>   Restrict unit tests with a --filter expression. With all, Explicit projects keep',
        '                       TestMode=Explicit and combine the expression as (TestMode=Explicit)&(<expression>).',
        '  -Coverage            Collect Cobertura coverage for unit and the all unit segment (default off).',
        '                       Explicit runs stay coverage-off. Cannot be used with clean.',
        '  -RemoveNugetVolume   With clean, also remove the NuGet cache volume perfutils-linux-nuget.',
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
        Mode                       = $null
        ResultsDir                 = $null
        Tfm                        = $null
        TestFilter                 = $null
        Coverage                   = $false
        RemoveNugetVolume          = $false
        Help                       = $false
        Error                      = $null
        FirstReserved              = $null
        TfmSpecified               = $false
        TestFilterSpecified        = $false
        TfmSpelling                = $null
        TestFilterSpelling         = $null
        RemoveNugetVolumeSpelling  = $null
        CoverageSpelling           = $null
        FirstCleanFilterSpelling   = $null
    }
    $reservedKeys = @()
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
            if (($reservedKeys -contains $key) -and ($null -eq $parsed.FirstReserved)) {
                $parsed.FirstReserved = '-' + $body
            }
            if ($key -eq 'Tfm') {
                $parsed.TfmSpecified = $true
                if ($null -eq $parsed.TfmSpelling) {
                    $parsed.TfmSpelling = '-' + $body
                }
                if ($null -eq $parsed.FirstCleanFilterSpelling) {
                    $parsed.FirstCleanFilterSpelling = '-' + $body
                }
            }
            if ($key -eq 'TestFilter') {
                $parsed.TestFilterSpecified = $true
                if ($null -eq $parsed.TestFilterSpelling) {
                    $parsed.TestFilterSpelling = '-' + $body
                }
                if ($null -eq $parsed.FirstCleanFilterSpelling) {
                    $parsed.FirstCleanFilterSpelling = '-' + $body
                }
            }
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
            if (($reservedKeys -contains $key) -and ($null -eq $parsed.FirstReserved)) {
                $parsed.FirstReserved = '-' + $body
            }
            if ($key -eq 'RemoveNugetVolume') {
                if ($null -eq $parsed.RemoveNugetVolumeSpelling) {
                    $parsed.RemoveNugetVolumeSpelling = '-' + $body
                }
            }
            if ($key -eq 'Coverage') {
                if ($null -eq $parsed.CoverageSpelling) {
                    $parsed.CoverageSpelling = '-' + $body
                }
                if ($null -eq $parsed.FirstCleanFilterSpelling) {
                    $parsed.FirstCleanFilterSpelling = '-' + $body
                }
            }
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

# The only place the run-time expectations for linuxtest-assert.sh are constructed. They come from the same derivation
# as the build arguments; LINUXTEST_RUNTIME_CHANNELS is always supplied (possibly empty).
function Get-LtDockerAssertArgs {
    param([object]$Derivation)
    return @(
        '-e', ('LINUXTEST_SDK_LINE=' + $Derivation.SdkLine),
        '-e', ('LINUXTEST_RUNTIME_CHANNELS=' + $Derivation.RuntimeChannels))
}

function Get-LtNoTfmsMessage {
    return 'no .NET 5+ target framework is declared in Directory.Build.props, Directory.Build.targets, or ' +
        '*.csproj files under the Source directory.'
}

function Get-LtNoTestTfmsMessage {
    return 'no .NET 5+ target framework is declared under Tst; runtime channels cannot be derived.'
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

#endregion

#region Docker process helpers

# Returns the resolved path of the docker executable, or $null when the CLI is not on PATH.
function Get-LtDockerPath {
    $command = Get-Command -Name 'docker' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) {
        return $null
    }
    return [string]$command.Path
}

# Quotes one argument using the Windows CommandLineToArgvW rules (Windows PowerShell 5.1 has no ProcessStartInfo.ArgumentList).
function ConvertTo-LtQuotedArgument {
    param([string]$Argument)

    if (($Argument.Length -gt 0) -and ($Argument.IndexOfAny([char[]]@(' ', "`t", "`n", "`v", '"')) -lt 0)) {
        return $Argument
    }
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append([char]'"')
    $backslashes = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq [char]'\') {
            $backslashes++
            continue
        }
        if ($character -eq [char]'"') {
            [void]$builder.Append([char]'\', ($backslashes * 2) + 1)
            [void]$builder.Append([char]'"')
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) {
            [void]$builder.Append([char]'\', $backslashes)
            $backslashes = 0
        }
        [void]$builder.Append($character)
    }
    if ($backslashes -gt 0) {
        [void]$builder.Append([char]'\', $backslashes * 2)
    }
    [void]$builder.Append([char]'"')
    return $builder.ToString()
}

function New-LtDockerStartInfo {
    param([string]$DockerPath, [string[]]$Arguments, [bool]$Capture)

    $quoted = @($Arguments | ForEach-Object { ConvertTo-LtQuotedArgument -Argument $_ })
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $DockerPath
    $startInfo.Arguments = $quoted -join ' '
    $startInfo.UseShellExecute = $false
    if ($Capture) {
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.CreateNoWindow = $true
    }
    return $startInfo
}

# Runs docker with stdout and stderr captured. Returns Started, Error (when it could not start), StdOut, StdErr, ExitCode.
function Invoke-LtDockerCapture {
    param([string[]]$Arguments)

    $result = [pscustomobject]@{ Started = $false; Error = ''; StdOut = ''; StdErr = ''; ExitCode = 0 }
    $dockerPath = Get-LtDockerPath
    if ($null -eq $dockerPath) {
        $result.Error = 'Docker CLI not found on PATH.'
        return $result
    }
    $startInfo = New-LtDockerStartInfo -DockerPath $dockerPath -Arguments $Arguments -Capture $true
    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
        try {
            $outTask = $process.StandardOutput.ReadToEndAsync()
            $errTask = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit()
            $result.StdOut = $outTask.Result
            $result.StdErr = $errTask.Result
            $result.ExitCode = $process.ExitCode
            $result.Started = $true
        }
        finally {
            $process.Dispose()
        }
    }
    catch {
        $result.Error = "Cannot run the Docker CLI '" + $dockerPath + "': " + $_.Exception.Message
    }
    return $result
}

# Runs docker with the console inherited (output appears live and is not captured). Returns only the exit code;
# 127 when docker cannot be started (the reason is written to stderr).
function Invoke-LtDocker {
    param([string[]]$Arguments)

    $dockerPath = Get-LtDockerPath
    if ($null -eq $dockerPath) {
        Write-LtErr 'linuxtest: error: Docker CLI not found on PATH.'
        return 127
    }
    $startInfo = New-LtDockerStartInfo -DockerPath $dockerPath -Arguments $Arguments -Capture $false
    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
        try {
            $process.WaitForExit()
            return [int]$process.ExitCode
        }
        finally {
            $process.Dispose()
        }
    }
    catch {
        Write-LtErr ("linuxtest: error: Cannot run the Docker CLI '" + $dockerPath + "': " + $_.Exception.Message)
        return 127
    }
}

#endregion

#region Guard checks (Docker and results directory)

function Test-LtDockerPreflight {
    $capture = Invoke-LtDockerCapture -Arguments @('info', '--format', '{{.OSType}}|{{.ServerVersion}}')
    if (-not $capture.Started) {
        return New-LtResult 'Docker' 'FAIL' $capture.Error ''
    }
    $stdout = $capture.StdOut
    $stderr = $capture.StdErr
    $exitCode = $capture.ExitCode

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
    if ($Path.IndexOfAny([char[]]@(',', '"')) -ge 0) {
        return New-LtResult 'Results directory' 'FAIL' ("the path contains ',' or '""', " +
            'which cannot be used in a Docker --mount value.') $Path
    }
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
        Write-LtReportLine 'Highest TFM' ('FAIL: ' + (Get-LtNoTfmsMessage))
        Write-LtReportLine 'SDK line' 'SKIPPED (no TFMs)'
        Write-LtReportLine 'Test TFMs' 'SKIPPED (no TFMs)'
        Write-LtReportLine 'Runtime channels' 'SKIPPED (no TFMs)'
        $problems++
    }
    else {
        Write-LtReportLine 'Highest TFM' ($derivation.HighestTfm + ' (declared in: ' + ($derivation.HighestSources -join ', ') + ')')
        Write-LtReportLine 'SDK line' $derivation.SdkLine
        if ($derivation.Failure -eq 'NoTestTfms') {
            Write-LtReportLine 'Test TFMs' ('FAIL: ' + (Get-LtNoTestTfmsMessage))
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
    $directoryWarning = Get-LtResultsDirectoryWarning -ResultsPath $resultsPath -SourceRoot $SourceRoot
    if ($directoryWarning.Length -gt 0) {
        Write-LtOut $directoryWarning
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

# Returns the warning text when the results directory is inside the Source build context and no path segment below
# Source is excluded by Source/.dockerignore; otherwise an empty string.
function Get-LtResultsDirectoryWarning {
    param([string]$ResultsPath, [string]$SourceRoot)

    $separators = [char[]]@([char]'\', [char]'/')
    $prefix = $SourceRoot.TrimEnd($separators)
    $inside = $false
    $relative = ''
    if ($ResultsPath.Equals($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        $inside = $true
    }
    elseif (($ResultsPath.Length -gt ($prefix.Length + 1)) -and
        $ResultsPath.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -and
        ($separators -contains $ResultsPath[$prefix.Length])) {
        $inside = $true
        $relative = $ResultsPath.Substring($prefix.Length + 1)
    }
    if (-not $inside) {
        return ''
    }
    foreach ($segment in $relative.Split($separators)) {
        if ($script:LtDockerIgnoredNames -ccontains $segment) {
            return ''
        }
    }
    return ("WARNING: results directory '" + $ResultsPath + "' is inside the Source build context and is not excluded by " +
        'Source/.dockerignore; it will be sent to Docker on every build and will invalidate the image cache layers ' +
        'after the source copy. Use the default location or a path outside Source.')
}

function Write-LtFailSummary {
    param([string]$Mode, [string]$Reason, [string]$ResultsPath)

    $text = 'linuxtest: FAIL (' + $Mode + ') - ' + $Reason
    if (-not [string]::IsNullOrEmpty($ResultsPath)) {
        $text += ' - results: ' + $ResultsPath
    }
    Write-LtOut $text
}

# Shared guard sequence for the run modes: layout, derivation, global.json drift, Docker preflight, and results
# directory preflight, fail-fast. Prints the run header (and the failing labeled line on failure). Returns Ok, Reason,
# Derivation, and ResultsPath.
function Invoke-LtGuardSequence {
    param([string]$Mode, [string]$SourceRoot, [string]$ResultsDir)

    $outcome = [pscustomobject]@{ Ok = $false; Reason = ''; Derivation = $null; ResultsPath = '' }
    Write-LtOut ('linuxtest ' + $Mode)
    Write-LtReportLine 'Source root' $SourceRoot

    $layout = Test-LtLayout -SourceRoot $SourceRoot
    if ($layout.Status -eq 'FAIL') {
        Write-LtReportLine 'Layout' (Get-LtResultText $layout)
        $outcome.Reason = 'layout check failed'
        return $outcome
    }

    $derivation = Get-LtDerivation -SourceRoot $SourceRoot
    if ($derivation.Failure -eq 'NoTfms') {
        Write-LtReportLine 'Highest TFM' ('FAIL: ' + (Get-LtNoTfmsMessage))
        $outcome.Reason = 'no target frameworks found'
        return $outcome
    }
    Write-LtReportLine 'Highest TFM' ($derivation.HighestTfm + ' (declared in: ' + ($derivation.HighestSources -join ', ') + ')')
    Write-LtReportLine 'SDK line' $derivation.SdkLine
    if ($derivation.Failure -eq 'NoTestTfms') {
        Write-LtReportLine 'Test TFMs' ('FAIL: ' + (Get-LtNoTestTfmsMessage))
        $outcome.Reason = 'no test target frameworks found'
        return $outcome
    }
    $channelText = $derivation.RuntimeChannels
    if ($channelText.Length -eq 0) {
        $channelText = '(none)'
    }
    Write-LtReportLine 'Runtime channels' $channelText

    $drift = Test-LtGlobalJson -SourceRoot $SourceRoot -Derivation $derivation
    if ($drift.Status -eq 'FAIL') {
        Write-LtReportLine 'global.json SDK' (Get-LtResultText $drift)
        $outcome.Reason = 'global.json check failed'
        return $outcome
    }

    $docker = Test-LtDockerPreflight
    if ($docker.Status -eq 'FAIL') {
        Write-LtReportLine 'Docker' (Get-LtResultText $docker)
        $outcome.Reason = 'Docker preflight failed'
        return $outcome
    }

    $resultsPath = Resolve-LtResultsDirectory -ResultsDir $ResultsDir -SourceRoot $SourceRoot
    $results = Test-LtResultsDirectory -Path $resultsPath
    if ($results.Status -eq 'FAIL') {
        Write-LtReportLine 'Results directory' (Get-LtResultText $results)
        $outcome.Reason = 'results directory check failed'
        return $outcome
    }

    Write-LtReportLine 'Image' $script:LtImageName
    Write-LtReportLine 'NuGet volume' $script:LtNugetVolumeName
    Write-LtReportLine 'Results directory' $resultsPath
    foreach ($warning in $derivation.Warnings) {
        Write-LtOut $warning
    }
    $directoryWarning = Get-LtResultsDirectoryWarning -ResultsPath $resultsPath -SourceRoot $SourceRoot
    if ($directoryWarning.Length -gt 0) {
        Write-LtOut $directoryWarning
    }

    $outcome.Ok = $true
    $outcome.Derivation = $derivation
    $outcome.ResultsPath = $resultsPath
    return $outcome
}

# Checks the files that 'all' needs beyond the standard run: the Explicit test projects, the explicit runner overlay, and
# the in-image Explicit helper. Returns an empty string when they all exist; otherwise the problem text.
function Test-LtExplicitLayout {
    param([string]$SourceRoot)

    $required = New-Object System.Collections.Generic.List[string]
    foreach ($project in $script:LtExplicitProjects) {
        $required.Add('Tst/' + $project + '/' + $project + '.csproj')
    }
    $required.Add($script:LtExplicitRunnerOverlayPath)
    $required.Add($script:LtExplicitHelperName)

    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($relative in $required) {
        if (-not [System.IO.File]::Exists((Join-Path $SourceRoot $relative))) {
            $missing.Add($relative)
        }
    }
    if ($missing.Count -eq 0) {
        return ''
    }
    return 'missing required file(s) in ' + $SourceRoot + ': ' + ($missing -join ', ') + '.'
}

# Validates a -Tfm value against the derived test target frameworks. Returns Ok, Normalized, and Reason.
function Test-LtTfmFilter {
    param([string]$Value, [string[]]$TestTfms)

    $result = [pscustomobject]@{ Ok = $false; Normalized = ''; Reason = '' }
    $match = [regex]::Match($Value, '^net([0-9]+)\.([0-9]+)$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $match.Success) {
        $result.Reason = "invalid target framework filter '" + $Value + "'"
        return $result
    }
    $normalized = 'net' + [string][int]$match.Groups[1].Value + '.' + [string][int]$match.Groups[2].Value
    if ($TestTfms -cnotcontains $normalized) {
        $result.Reason = "unknown test target framework '" + $Value + "'"
        return $result
    }
    $result.Ok = $true
    $result.Normalized = $normalized
    return $result
}

# Returns the unit-segment start line. Unfiltered wording stays comparable with earlier phases.
function Get-LtUnitStartLine {
    param([string]$Tfm, [string]$TestFilter, [bool]$Coverage)

    if ([string]::IsNullOrEmpty($Tfm) -and [string]::IsNullOrEmpty($TestFilter)) {
        if ($Coverage) {
            return 'linuxtest: running unit tests in the container (Release, all test TFMs, Explicit tests excluded, coverage: Cobertura) ...'
        }
        return 'linuxtest: running unit tests in the container (Release, all test TFMs, Explicit tests excluded) ...'
    }
    $tfmText = 'all test TFMs'
    if (-not [string]::IsNullOrEmpty($Tfm)) {
        $tfmText = $Tfm
    }
    $text = 'linuxtest: running unit tests in the container (Release, ' + $tfmText + ', Explicit tests excluded'
    if (-not [string]::IsNullOrEmpty($TestFilter)) {
        $text += ', filter: ' + $TestFilter
    }
    if ($Coverage) {
        $text += ', coverage: Cobertura'
    }
    return $text + ') ...'
}

# Returns $true when this PowerShell process is running on Windows, where Docker Desktop presents bind-mounted
# results to the Windows user and Unix ownership is not applied.
function Test-LtWindowsHost {
    return ($env:OS -eq 'Windows_NT')
}

# Returns $true when the file name ends with the Cobertura coverage suffix.
function Test-LtCoverageFileName {
    param([string]$Name)
    return $Name.EndsWith($script:LtCoverageFileSuffix, [System.StringComparison]::OrdinalIgnoreCase)
}

# Returns $true when the path is the explicit results folder or a file under it.
function Test-LtPathUnderExplicitResults {
    param([string]$ResultsPath, [string]$CandidatePath)

    $explicitRoot = [System.IO.Path]::GetFullPath((Join-Path $ResultsPath $script:LtExplicitResultsFolder))
    $full = [System.IO.Path]::GetFullPath($CandidatePath)
    if ($full.Equals($explicitRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    $prefix = $explicitRoot.TrimEnd([char]'\', [char]'/') + [System.IO.Path]::DirectorySeparatorChar
    $altPrefix = $explicitRoot.TrimEnd([char]'\', [char]'/') + [char]'/'
    if ($full.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    return $full.StartsWith($altPrefix, [System.StringComparison]::OrdinalIgnoreCase)
}

# Removes prior Cobertura artifacts so the coverage evidence check refers to this run. Leaves unit XML and explicit/.
function Remove-LtPriorCoverageArtifacts {
    param([string]$ResultsPath)

    if (-not [System.IO.Directory]::Exists($ResultsPath)) {
        return
    }
    foreach ($file in [System.IO.Directory]::GetFiles($ResultsPath)) {
        if (Test-LtCoverageFileName -Name ([System.IO.Path]::GetFileName($file))) {
            [System.IO.File]::Delete($file)
        }
    }
    foreach ($directory in [System.IO.Directory]::GetDirectories($ResultsPath)) {
        $directoryName = [System.IO.Path]::GetFileName($directory)
        if ($directoryName.Equals($script:LtExplicitResultsFolder, [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }
        $containsCoverage = $false
        foreach ($nested in [System.IO.Directory]::GetFiles($directory, '*' + $script:LtCoverageFileSuffix,
            [System.IO.SearchOption]::AllDirectories)) {
            if (Test-LtCoverageFileName -Name ([System.IO.Path]::GetFileName($nested))) {
                $containsCoverage = $true
                break
            }
        }
        if ($containsCoverage) {
            [System.IO.Directory]::Delete($directory, $true)
        }
    }
}

# Returns Cobertura files under the results tree, excluding anything under explicit/.
function Get-LtCoverageFiles {
    param([string]$ResultsPath)

    $found = New-Object System.Collections.Generic.List[string]
    if (-not [System.IO.Directory]::Exists($ResultsPath)) {
        return @()
    }
    foreach ($file in [System.IO.Directory]::GetFiles($ResultsPath, '*' + $script:LtCoverageFileSuffix,
        [System.IO.SearchOption]::AllDirectories)) {
        if (-not (Test-LtCoverageFileName -Name ([System.IO.Path]::GetFileName($file)))) {
            continue
        }
        if (Test-LtPathUnderExplicitResults -ResultsPath $ResultsPath -CandidatePath $file) {
            continue
        }
        $found.Add($file)
    }
    return $found.ToArray()
}

# Applies host-friendly ownership of the bind-mounted results tree. Windows hosts skip the chown helper.
# Returns $true when ownership is usable (or skipped on Windows); otherwise $false.
function Invoke-LtResultsOwnership {
    param([string]$ResultsPath)

    if (Test-LtWindowsHost) {
        return $true
    }
    $uidText = ''
    $gidText = ''
    try {
        $uidText = [string](& id -u)
        $gidText = [string](& id -g)
    }
    catch {
        return $false
    }
    $uidText = $uidText.Trim()
    $gidText = $gidText.Trim()
    if (($uidText -notmatch '^[0-9]+$') -or ($gidText -notmatch '^[0-9]+$')) {
        return $false
    }
    $chownArguments = @(
        'run', '--rm',
        '--mount', ('type=bind,source=' + $ResultsPath + ',target=' + $script:LtContainerResultsPath),
        '-e', ('LINUXTEST_HOST_UID=' + $uidText),
        '-e', ('LINUXTEST_HOST_GID=' + $gidText),
        $script:LtImageName, 'bash', $script:LtContainerChownHelperPath)
    $exitCode = Invoke-LtDocker -Arguments $chownArguments
    return ($exitCode -eq 0)
}

# Applies results ownership after a segment outcome is known. A passing segment becomes ERROR when ownership fails;
# a failed or errored segment keeps its status and prints a warning.
function Update-LtSegmentOwnership {
    param([object]$Segment, [string]$ResultsPath)

    if (Invoke-LtResultsOwnership -ResultsPath $ResultsPath) {
        return
    }
    if ($Segment.Status -eq 'PASS') {
        $Segment.Status = 'ERROR'
        $Segment.Reason = 'could not set results ownership'
        return
    }
    Write-LtOut 'linuxtest: warning: could not set results ownership'
}

# Shared prepare sequence of the run modes: guard sequence, optional Explicit file preflight, TFM filter validation,
# results directory creation, one image build, and one in-image assertion. Prints the FAIL summary itself when a step
# fails. Returns Ok, ResultsPath, Derivation, and NormalizedTfm.
function Invoke-LtPrepare {
    param([string]$Mode, [string]$SourceRoot, [string]$ResultsDir, [bool]$CheckExplicit, [string]$Tfm)

    $outcome = [pscustomobject]@{ Ok = $false; ResultsPath = ''; Derivation = $null; NormalizedTfm = '' }
    $guard = Invoke-LtGuardSequence -Mode $Mode -SourceRoot $SourceRoot -ResultsDir $ResultsDir
    if (-not $guard.Ok) {
        Write-LtFailSummary -Mode $Mode -Reason $guard.Reason -ResultsPath ''
        return $outcome
    }
    $resultsPath = $guard.ResultsPath

    if (-not [string]::IsNullOrEmpty($Tfm)) {
        $shape = [regex]::Match($Tfm, '^net([0-9]+)\.([0-9]+)$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $shape.Success) {
            Write-LtFailSummary -Mode $Mode -Reason ("invalid target framework filter '" + $Tfm + "'") -ResultsPath ''
            return $outcome
        }
        $tfmCheck = Test-LtTfmFilter -Value $Tfm -TestTfms $guard.Derivation.TestTfms
        if (-not $tfmCheck.Ok) {
            Write-LtFailSummary -Mode $Mode -Reason $tfmCheck.Reason -ResultsPath ''
            return $outcome
        }
        $outcome.NormalizedTfm = $tfmCheck.Normalized
    }

    if ($CheckExplicit) {
        $problem = Test-LtExplicitLayout -SourceRoot $SourceRoot
        if ($problem.Length -gt 0) {
            Write-LtReportLine 'Explicit projects' ('FAIL: ' + $problem)
            Write-LtFailSummary -Mode $Mode -Reason 'explicit project check failed' -ResultsPath $resultsPath
            return $outcome
        }
    }

    try {
        [void][System.IO.Directory]::CreateDirectory($resultsPath)
    }
    catch {
        Write-LtErr ('linuxtest: error: ' + $_.Exception.Message)
        Write-LtFailSummary -Mode $Mode -Reason 'could not create the results directory' -ResultsPath ''
        return $outcome
    }

    Write-LtOut ("linuxtest: building image '" + $script:LtImageName + "' ...")
    $buildArguments = @('build') + (Get-LtDockerBuildArgs -Derivation $guard.Derivation) +
        @('-t', $script:LtImageName, '-f', (Join-Path $SourceRoot 'linuxtest.dockerfile'), $SourceRoot)
    $exitCode = Invoke-LtDocker -Arguments $buildArguments
    if ($exitCode -ne 0) {
        Write-LtFailSummary -Mode $Mode -Reason ('image build failed (docker build exit code ' + $exitCode + ')') `
            -ResultsPath $resultsPath
        return $outcome
    }

    Write-LtOut 'linuxtest: verifying image SDK and runtimes ...'
    $assertArguments = @('run', '--rm') + (Get-LtDockerAssertArgs -Derivation $guard.Derivation) +
        @($script:LtImageName, 'bash', '/app/linuxtest-assert.sh')
    $exitCode = Invoke-LtDocker -Arguments $assertArguments
    if ($exitCode -ne 0) {
        Write-LtFailSummary -Mode $Mode -Reason 'image assertion failed' -ResultsPath $resultsPath
        return $outcome
    }

    $outcome.Ok = $true
    $outcome.ResultsPath = $resultsPath
    $outcome.Derivation = $guard.Derivation
    return $outcome
}

# Runs the standard unit suite in the container with a script-owned command that matches the image default CMD when no
# filter is set. Returns Status (PASS, FAIL, or ERROR), Reason, and ResultFiles (the result files directly in the results
# directory, counted for PASS).
function Invoke-LtUnitSegment {
    param([string]$ResultsPath, [string]$Tfm, [string]$TestFilter, [bool]$Coverage)

    $segment = [pscustomobject]@{ Status = 'PASS'; Reason = ''; ResultFiles = 0 }
    if ($Coverage) {
        Remove-LtPriorCoverageArtifacts -ResultsPath $ResultsPath
    }
    Write-LtOut (Get-LtUnitStartLine -Tfm $Tfm -TestFilter $TestFilter -Coverage $Coverage)
    $runArguments = @(
        'run', '--rm',
        '--mount', ('type=volume,source=' + $script:LtNugetVolumeName + ',target=' + $script:LtNugetPackagesPath),
        '-e', ('NUGET_PACKAGES=' + $script:LtNugetPackagesPath),
        '--mount', ('type=bind,source=' + $ResultsPath + ',target=' + $script:LtContainerResultsPath),
        $script:LtImageName,
        'dotnet', 'test', 'KZDev.PerfUtils.slnx', '-c', 'Release', '--no-build',
        '--logger', 'xunit;LogFileName={assembly}.{framework}.results.xml',
        '--results-directory', $script:LtContainerResultsPath)
    if (-not [string]::IsNullOrEmpty($Tfm)) {
        $runArguments += @('--framework', $Tfm)
    }
    if (-not [string]::IsNullOrEmpty($TestFilter)) {
        $runArguments += @('--filter', $TestFilter)
    }
    if ($Coverage) {
        $runArguments += @('--collect', $script:LtCoverageCollectArgument)
    }
    $exitCode = Invoke-LtDocker -Arguments $runArguments
    if (($exitCode -ge 125) -and ($exitCode -le 127)) {
        $segment.Status = 'ERROR'
        $segment.Reason = 'container could not run the test command (docker run exit code ' + $exitCode + ')'
        Update-LtSegmentOwnership -Segment $segment -ResultsPath $ResultsPath
        return $segment
    }
    if ($exitCode -ne 0) {
        $segment.Status = 'FAIL'
        $segment.Reason = 'tests failed (container exit code ' + $exitCode + ')'
        Update-LtSegmentOwnership -Segment $segment -ResultsPath $ResultsPath
        return $segment
    }

    $resultFiles = @([System.IO.Directory]::GetFiles($ResultsPath, '*' + $script:LtResultFilePattern) |
            Where-Object { $_.EndsWith($script:LtResultFilePattern, [System.StringComparison]::OrdinalIgnoreCase) })
    if ($resultFiles.Count -eq 0) {
        $segment.Status = 'ERROR'
        $segment.Reason = 'no test result files were produced'
        Update-LtSegmentOwnership -Segment $segment -ResultsPath $ResultsPath
        return $segment
    }
    $segment.ResultFiles = $resultFiles.Count
    if ($Coverage) {
        $coverageFiles = @(Get-LtCoverageFiles -ResultsPath $ResultsPath)
        if ($coverageFiles.Count -eq 0) {
            $segment.Status = 'ERROR'
            $segment.Reason = 'no coverage files were produced'
            Update-LtSegmentOwnership -Segment $segment -ResultsPath $ResultsPath
            return $segment
        }
    }
    Update-LtSegmentOwnership -Segment $segment -ResultsPath $ResultsPath
    return $segment
}

# Runs the Explicit tests of one project in its own container through the in-image helper. Returns Status (PASS, FAIL, or
# ERROR), Reason, and ResultFiles (the project's result files in the explicit results folder, counted for PASS).
function Invoke-LtExplicitSegment {
    param([string]$ResultsPath, [string]$Project, [string]$Tfm, [string]$TestFilter)

    $segment = [pscustomobject]@{ Status = 'PASS'; Reason = ''; ResultFiles = 0 }
    Write-LtOut ('linuxtest: running Explicit tests for ' + $Project + ' in the container (serialized, TestMode=Explicit) ...')
    $runArguments = @(
        'run', '--rm',
        '--mount', ('type=volume,source=' + $script:LtNugetVolumeName + ',target=' + $script:LtNugetPackagesPath),
        '-e', ('NUGET_PACKAGES=' + $script:LtNugetPackagesPath),
        '--mount', ('type=bind,source=' + $ResultsPath + ',target=' + $script:LtContainerResultsPath))
    if (-not [string]::IsNullOrEmpty($Tfm)) {
        $runArguments += @('-e', ('LINUXTEST_TFM=' + $Tfm))
    }
    if (-not [string]::IsNullOrEmpty($TestFilter)) {
        $runArguments += @('-e', ('LINUXTEST_TEST_FILTER=' + $TestFilter))
    }
    $runArguments += @($script:LtImageName, 'bash', $script:LtContainerExplicitHelperPath, $Project)
    $exitCode = Invoke-LtDocker -Arguments $runArguments
    if (($exitCode -ge 125) -and ($exitCode -le 127)) {
        $segment.Status = 'ERROR'
        $segment.Reason = 'explicit runner could not run or could not show executed tests (docker run exit code ' +
            $exitCode + ')'
        Update-LtSegmentOwnership -Segment $segment -ResultsPath $ResultsPath
        return $segment
    }
    if ($exitCode -ne 0) {
        $segment.Status = 'FAIL'
        $segment.Reason = 'tests failed (container exit code ' + $exitCode + ')'
        Update-LtSegmentOwnership -Segment $segment -ResultsPath $ResultsPath
        return $segment
    }

    $explicitPath = Join-Path $ResultsPath $script:LtExplicitResultsFolder
    $resultFiles = @()
    if ([System.IO.Directory]::Exists($explicitPath)) {
        $resultFiles = @([System.IO.Directory]::GetFiles($explicitPath, $Project + '.*' + $script:LtResultFilePattern) |
                Where-Object { $_.EndsWith($script:LtResultFilePattern, [System.StringComparison]::OrdinalIgnoreCase) })
    }
    if ($resultFiles.Count -eq 0) {
        $segment.Status = 'ERROR'
        $segment.Reason = 'no test result files were produced'
        Update-LtSegmentOwnership -Segment $segment -ResultsPath $ResultsPath
        return $segment
    }
    $segment.ResultFiles = $resultFiles.Count
    Update-LtSegmentOwnership -Segment $segment -ResultsPath $ResultsPath
    return $segment
}

function Invoke-LtUnit {
    param([string]$SourceRoot, [string]$ResultsDir, [string]$Tfm, [string]$TestFilter, [bool]$Coverage)

    $prepared = Invoke-LtPrepare -Mode 'unit' -SourceRoot $SourceRoot -ResultsDir $ResultsDir -CheckExplicit $false -Tfm $Tfm
    if (-not $prepared.Ok) {
        return 2
    }
    $resultsPath = $prepared.ResultsPath

    $segment = Invoke-LtUnitSegment -ResultsPath $resultsPath -Tfm $prepared.NormalizedTfm -TestFilter $TestFilter `
        -Coverage $Coverage
    if ($segment.Status -eq 'ERROR') {
        Write-LtFailSummary -Mode 'unit' -Reason $segment.Reason -ResultsPath $resultsPath
        return 2
    }
    if ($segment.Status -eq 'FAIL') {
        Write-LtFailSummary -Mode 'unit' -Reason $segment.Reason -ResultsPath $resultsPath
        return 1
    }
    Write-LtOut ('linuxtest: PASS (unit) - results: ' + $resultsPath + ' (' + $segment.ResultFiles + ' result file(s))')
    return 0
}

# Formats a duration as hh:mm:ss (hours are not wrapped at 24).
function Format-LtElapsed {
    param([TimeSpan]$Elapsed)
    return ('{0:00}:{1:00}:{2:00}' -f [int][math]::Floor($Elapsed.TotalHours), $Elapsed.Minutes, $Elapsed.Seconds)
}

# Runs the unit segment and then the Explicit segment of every CI project (serialized, one container each). Every segment
# runs even when an earlier one fails. Exit code: 2 when any segment could not be tested (or a step before the first
# segment failed), else 1 when any segment failed, else 0.
function Invoke-LtAll {
    param([string]$SourceRoot, [string]$ResultsDir, [string]$Tfm, [string]$TestFilter, [bool]$Coverage)

    $prepared = Invoke-LtPrepare -Mode 'all' -SourceRoot $SourceRoot -ResultsDir $ResultsDir -CheckExplicit $true -Tfm $Tfm
    if (-not $prepared.Ok) {
        return 2
    }
    $resultsPath = $prepared.ResultsPath
    $normalizedTfm = $prepared.NormalizedTfm

    $names = @('unit') + @($script:LtExplicitProjects)
    $total = $names.Count
    $segments = New-Object System.Collections.Generic.List[object]
    for ($index = 0; $index -lt $total; $index++) {
        $name = [string]$names[$index]
        $label = $name
        if ($index -gt 0) {
            $label = 'explicit: ' + $name
        }
        $prefix = 'linuxtest: [' + ($index + 1) + '/' + $total + '] ' + $label
        Write-LtOut ($prefix + ' ...')

        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        if ($index -eq 0) {
            $segment = Invoke-LtUnitSegment -ResultsPath $resultsPath -Tfm $normalizedTfm -TestFilter $TestFilter `
                -Coverage $Coverage
        }
        else {
            $segment = Invoke-LtExplicitSegment -ResultsPath $resultsPath -Project $name -Tfm $normalizedTfm `
                -TestFilter $TestFilter
        }
        $stopwatch.Stop()
        $elapsed = Format-LtElapsed -Elapsed $stopwatch.Elapsed

        if ($segment.Status -eq 'PASS') {
            Write-LtOut ($prefix + ' - PASS (' + $segment.ResultFiles + ' result file(s), ' + $elapsed + ')')
        }
        else {
            Write-LtOut ($prefix + ' - ' + $segment.Status + ' (' + $segment.Reason + ', ' + $elapsed + ')')
        }
        $segments.Add([pscustomobject]@{
                Name        = $name
                Label       = $label
                Status      = [string]$segment.Status
                ResultFiles = [int]$segment.ResultFiles
            })
    }

    $width = 0
    foreach ($entry in $segments) {
        if ($entry.Label.Length -gt $width) {
            $width = $entry.Label.Length
        }
    }
    Write-LtOut 'linuxtest: segment results:'
    foreach ($entry in $segments) {
        Write-LtOut ('  ' + $entry.Label.PadRight($width) + ': ' + $entry.Status)
    }

    $failed = @($segments | Where-Object { $_.Status -eq 'FAIL' })
    $errored = @($segments | Where-Object { $_.Status -eq 'ERROR' })
    if (($failed.Count -eq 0) -and ($errored.Count -eq 0)) {
        $unitFiles = 0
        $explicitFiles = 0
        $explicitProjects = 0
        foreach ($entry in $segments) {
            if ($entry.Name -ceq 'unit') {
                $unitFiles += $entry.ResultFiles
            }
            else {
                $explicitProjects++
                $explicitFiles += $entry.ResultFiles
            }
        }
        $explicitPath = Join-Path $resultsPath $script:LtExplicitResultsFolder
        Write-LtOut ('linuxtest: PASS (all) - results: ' + $resultsPath + ' (unit: ' + $unitFiles + ' result file(s); explicit: ' +
            $explicitProjects + ' project(s), ' + $explicitFiles + ' result file(s) in ' + $explicitPath + ')')
        return 0
    }

    $failedNames = (@($failed | ForEach-Object { $_.Name })) -join ', '
    if ($errored.Count -gt 0) {
        $erroredNames = (@($errored | ForEach-Object { $_.Name })) -join ', '
        $reason = $errored.Count.ToString() + ' of ' + $total + ' segment(s) could not be tested: ' + $erroredNames
        if ($failed.Count -gt 0) {
            $reason += '; tests failed in ' + $failed.Count + ': ' + $failedNames
        }
        Write-LtFailSummary -Mode 'all' -Reason $reason -ResultsPath $resultsPath
        return 2
    }
    Write-LtFailSummary -Mode 'all' -ResultsPath $resultsPath `
        -Reason ('tests failed in ' + $failed.Count + ' of ' + $total + ' segment(s): ' + $failedNames)
    return 1
}

function Invoke-LtClean {
    param([bool]$RemoveNugetVolume)

    Write-LtOut 'linuxtest clean'

    $docker = Test-LtDockerPreflight
    if ($docker.Status -eq 'FAIL') {
        Write-LtReportLine 'Docker' (Get-LtResultText $docker)
        Write-LtFailSummary -Mode 'clean' -Reason 'Docker preflight failed' -ResultsPath ''
        return 2
    }

    $containers = Invoke-LtDockerCapture -Arguments @('ps', '-a', '-q', '--filter', ('ancestor=' + $script:LtImageName))
    if ((-not $containers.Started) -or ($containers.ExitCode -ne 0)) {
        Write-LtFailSummary -Mode 'clean' -ResultsPath '' `
            -Reason ('could not list containers (docker ps exit code ' + $containers.ExitCode + ')')
        return 2
    }
    $containerIds = @($containers.StdOut -split "\r?\n" | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
    if ($containerIds.Count -gt 0) {
        Write-LtOut ("linuxtest: containers created from image '" + $script:LtImageName +
            "' exist and were not stopped or removed:")
        foreach ($containerId in $containerIds) {
            Write-LtOut ('  ' + $containerId + '   (remove with: docker rm -f ' + $containerId + ')')
        }
        Write-LtFailSummary -Mode 'clean' -ResultsPath '' -Reason ('leftover container(s) use the image (' + $containerIds.Count + ')')
        return 2
    }

    $image = Invoke-LtDockerCapture -Arguments @('image', 'ls', '-q', $script:LtImageName)
    if ((-not $image.Started) -or ($image.ExitCode -ne 0)) {
        Write-LtFailSummary -Mode 'clean' -ResultsPath '' `
            -Reason ('could not query the image (docker image ls exit code ' + $image.ExitCode + ')')
        return 2
    }
    $imageAbsent = $image.StdOut.Trim().Length -eq 0
    if (-not $imageAbsent) {
        $exitCode = Invoke-LtDocker -Arguments @('rmi', $script:LtImageName)
        if ($exitCode -ne 0) {
            Write-LtFailSummary -Mode 'clean' -ResultsPath '' `
                -Reason ('could not remove the image (docker rmi exit code ' + $exitCode + ')')
            return 2
        }
    }

    if (-not $RemoveNugetVolume) {
        if ($imageAbsent) {
            Write-LtOut ("linuxtest: PASS (clean) - image '" + $script:LtImageName + "' not found; nothing to remove")
        }
        else {
            Write-LtOut ("linuxtest: PASS (clean) - image '" + $script:LtImageName + "' removed")
        }
        return 0
    }

    $volumeInspect = Invoke-LtDockerCapture -Arguments @('volume', 'inspect', $script:LtNugetVolumeName)
    $volumeAbsent = (-not $volumeInspect.Started) -or ($volumeInspect.ExitCode -ne 0)
    if (-not $volumeAbsent) {
        $volumeExit = Invoke-LtDocker -Arguments @('volume', 'rm', $script:LtNugetVolumeName)
        if ($volumeExit -ne 0) {
            Write-LtFailSummary -Mode 'clean' -ResultsPath '' `
                -Reason ('could not remove the NuGet volume (docker volume rm exit code ' + $volumeExit + ')')
            return 2
        }
    }

    $imageText = "image '" + $script:LtImageName + "' removed"
    if ($imageAbsent) {
        $imageText = "image '" + $script:LtImageName + "' not found; nothing to remove"
    }
    $volumeText = "NuGet volume '" + $script:LtNugetVolumeName + "' removed"
    if ($volumeAbsent) {
        $volumeText = "NuGet volume '" + $script:LtNugetVolumeName + "' not found; nothing to remove"
    }
    Write-LtOut ('linuxtest: PASS (clean) - ' + $imageText + '; ' + $volumeText)
    return 0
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

    if ((($parsed.Mode -eq 'unit') -or ($parsed.Mode -eq 'all') -or ($parsed.Mode -eq 'clean')) -and
        ($null -ne $parsed.FirstReserved)) {
        Write-LtErr ("linuxtest: error: option '" + $parsed.FirstReserved + "' is not implemented yet and cannot be used with '" +
            $parsed.Mode + "'.")
        foreach ($line in (Get-LtUsageLines)) {
            Write-LtErr $line
        }
        return 2
    }

    if (($parsed.Mode -eq 'clean') -and ($null -ne $parsed.FirstCleanFilterSpelling)) {
        Write-LtErr ("linuxtest: error: option '" + $parsed.FirstCleanFilterSpelling + "' cannot be used with 'clean'.")
        foreach ($line in (Get-LtUsageLines)) {
            Write-LtErr $line
        }
        return 2
    }
    if ((($parsed.Mode -eq 'unit') -or ($parsed.Mode -eq 'all')) -and $parsed.RemoveNugetVolume) {
        $spelling = $parsed.RemoveNugetVolumeSpelling
        if ([string]::IsNullOrEmpty($spelling)) {
            $spelling = '-RemoveNugetVolume'
        }
        Write-LtErr ("linuxtest: error: option '" + $spelling + "' cannot be used with '" + $parsed.Mode + "'.")
        foreach ($line in (Get-LtUsageLines)) {
            Write-LtErr $line
        }
        return 2
    }

    $sourceRoot = Get-LtSourceRoot
    if ($parsed.Mode -eq 'check') {
        return (Invoke-LtCheck -SourceRoot $sourceRoot -ResultsDir $parsed.ResultsDir)
    }
    if ($parsed.Mode -eq 'unit') {
        return (Invoke-LtUnit -SourceRoot $sourceRoot -ResultsDir $parsed.ResultsDir -Tfm $parsed.Tfm `
            -TestFilter $parsed.TestFilter -Coverage $parsed.Coverage)
    }
    if ($parsed.Mode -eq 'all') {
        return (Invoke-LtAll -SourceRoot $sourceRoot -ResultsDir $parsed.ResultsDir -Tfm $parsed.Tfm `
            -TestFilter $parsed.TestFilter -Coverage $parsed.Coverage)
    }
    return (Invoke-LtClean -RemoveNugetVolume $parsed.RemoveNugetVolume)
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
