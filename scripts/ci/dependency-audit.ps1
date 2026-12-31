<#
.SYNOPSIS
    Restores one checked-out tree and writes its vulnerable and deprecated packages as JSON.

.DESCRIPTION
    The first half of the daily audit (.github/workflows/audit.yml); the second half,
    dependency-audit-issue.ps1, turns the output into the rolling issue. Parsing lives in
    scripts/maintenance/Maintenance.psm1.

    [script-from-main] (docs/superpowers/plans/2026-12-31-maintenance-routine.md): this script and
    the module always come from `main`, even when the tree audited is the latest release tag, because
    an older tag does not contain them. -TreeRoot is therefore separate from the script's own
    location.

    [audit-restore-without-audit] (same plan): every restore passes -p:NuGetAudit=false and the
    findings are asked for afterwards with `dotnet list package`. With audit off, a restore failure is
    by construction not an advisory, so it can only mean the tree was not examined: the script fails.

    `dotnet list` is given --no-restore. Measured 2026-12-31: without it, after the restore above, the
    implicit restore fails on the advisories (exit 1, JSON holding only a "problems" entry).

    Both InTest.sln and every examples/* directory holding an intest.json are audited; the examples
    are discovered, not listed, as in examples.ps1. Any failed restore or list command, or an
    unreadable report, ends the script non-zero with no output file: a partial list must never read
    as a shorter list of findings.

    [tag-without-examples]: the release tag is audited with -SkipExamples, InTest.sln alone. At a
    tag, examples/ still pins the PREVIOUS release (the bump to the new version is the post-release
    pull request, after publish), so it describes the previous release's dependencies, not what the
    tag shipped. Measured at tag 1.0.0: all 34 findings came from examples/. `main` keeps its
    examples: there they resolve the latest published packages from nuget.org, the closest thing to an
    adopter's view. One consequence: between a tag push and the post-release pull request, `main`'s
    examples also pin the previous release, so a finding there is real signal that the bump is
    pending.

.PARAMETER SkipExamples
    Audit InTest.sln only. For a release tag, see [tag-without-examples].

.PARAMETER TreeRoot
    Root of the checkout to audit.

.PARAMETER Ref
    Label recorded on each finding, for example `main` or a tag name.

.PARAMETER OutputPath
    File to write the findings to, as a JSON array (`[]` when there are none).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TreeRoot,
    [Parameter(Mandatory)][string]$Ref,
    [Parameter(Mandatory)][string]$OutputPath,
    [switch]$SkipExamples
)

$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..' 'maintenance' 'Maintenance.psm1') -Force

# Both resolved before Push-Location, so relative arguments mean what the caller meant.
$TreeRoot = (Resolve-Path -LiteralPath $TreeRoot).Path
$OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)

# A file left by an earlier run must not survive a failure of this one.
if (Test-Path -LiteralPath $OutputPath) { Remove-Item -LiteralPath $OutputPath }

# Inside the tree, so that its own global.json picks the SDK.
Push-Location -LiteralPath $TreeRoot
try {
    function Restore-Target([string]$Target) {
        Write-Host "> dotnet restore $Target"
        dotnet restore $Target --force -p:NuGetAudit=false | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "dotnet restore $Target exited $LASTEXITCODE." }
    }

    Restore-Target 'InTest.sln'

    $examples = @()
    if (-not $SkipExamples) {
        $examples = @(Get-ChildItem -LiteralPath 'examples' -Directory |
                Where-Object { Test-Path (Join-Path $_.FullName 'intest.json') } |
                Sort-Object Name |
                ForEach-Object { "examples/$($_.Name)" })
        # Zero examples means discovery no longer matches the tree, not nothing to audit.
        if ($examples.Count -eq 0) { throw "No examples/*/intest.json under $TreeRoot." }
        foreach ($example in $examples) { Restore-Target $example }
    }

    $findings = foreach ($target in @('InTest.sln') + $examples) {
        foreach ($kind in 'vulnerable', 'deprecated') {
            Write-Host "> dotnet list $target package --$kind"
            $json = (dotnet list $target package "--$kind" --include-transitive --no-restore `
                    --format json) -join "`n"
            if ($LASTEXITCODE -ne 0) {
                Write-Host $json
                throw "dotnet list $target package --$kind exited $LASTEXITCODE."
            }
            ConvertFrom-PackageListJson -Json $json -Kind $kind -TreeRoot $TreeRoot -Ref $Ref
        }
    }
}
finally {
    Pop-Location
}

# -InputObject, not the pipeline: zero or one finding must still be written as an array.
ConvertTo-Json -InputObject @($findings) -Depth 5 | Set-Content -LiteralPath $OutputPath
Write-Host "Wrote $(@($findings).Count) finding(s) for '$Ref'."
