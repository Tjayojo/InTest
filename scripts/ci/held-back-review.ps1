<#
.SYNOPSIS
    Opens the quarterly checklist of everything deliberately held back.

.DESCRIPTION
    Run by the `held-back-review` job of .github/workflows/audit.yml. It reads holds.json,
    global.json, the `Transitive pin for GHSA-` comments in Directory.Packages.props and the newer
    major versions `dotnet list` reports for InTest.sln, and opens an issue labelled
    `held-back-review` titled `Held-back review: <Quarter>`. If an open one with that title exists, it
    does nothing, so a manual re-dispatch in the same quarter cannot open a second. Rendering lives in
    scripts/maintenance/Maintenance.psm1.

    As in dependency-audit.ps1, the restore passes -p:NuGetAudit=false and `dotnet list` is given
    --no-restore: with audit on, an open shipped advisory fails the restore (and the implicit one in
    `dotnet list`), and the checklist must still be produced on such a day.

    --include-prerelease is not passed, so "latest" is the latest stable version.

.PARAMETER TreeRoot
    Root of the checkout to review. Default: the one holding this script.

.PARAMETER Quarter
    For example 2027-Q1. Default: the quarter of today's UTC date.

.PARAMETER Repo
    owner/name of the repository to open the issue in. Required without -DryRun.

.PARAMETER DryRun
    Print the title and the body, and make no `gh` call at all.

.PARAMETER OutdatedJsonPath
    Test seam, valid only with -DryRun: a file holding recorded `dotnet list package --outdated
    --format json` output, used instead of running `dotnet`.
#>
[CmdletBinding()]
param(
    [string]$TreeRoot = (Join-Path $PSScriptRoot '..' '..'),
    [string]$Quarter,
    [string]$Repo,
    [switch]$DryRun,
    [string]$OutdatedJsonPath
)

$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..' 'maintenance' 'Maintenance.psm1') -Force

if ($OutdatedJsonPath -and -not $DryRun) { throw '-OutdatedJsonPath is only valid with -DryRun.' }
if (-not $DryRun -and -not $Repo) { throw '-Repo is required without -DryRun.' }

$TreeRoot = (Resolve-Path -LiteralPath $TreeRoot).Path
if (-not $Quarter) {
    $now = [datetime]::UtcNow
    $Quarter = '{0}-Q{1}' -f $now.Year, [math]::Ceiling($now.Month / 3)
}

$holds = Get-Content -Raw (Join-Path $TreeRoot 'scripts/maintenance/holds.json') | ConvertFrom-Json
$sdk = (Get-Content -Raw (Join-Path $TreeRoot 'global.json') | ConvertFrom-Json).sdk.version

$props = Get-Content -Raw (Join-Path $TreeRoot 'Directory.Packages.props')
# The pin is the first PackageVersion after its comment; the lookahead stops a match reaching past it.
$pattern = 'Transitive pin for (GHSA-[\w-]+)(?:(?!<PackageVersion)[\s\S])*?-->\s*' +
    '<PackageVersion\s+Include="([^"]+)"\s+Version="([^"]+)"'
$found = [regex]::Matches($props, $pattern)
$pins = @($found | ForEach-Object {
        "$($_.Groups[2].Value) $($_.Groups[3].Value) ($($_.Groups[1].Value))"
    })
# A comment the pattern cannot read would silently drop its pin from the review.
if ($found.Count -ne [regex]::Matches($props, 'Transitive pin for GHSA-').Count) {
    throw 'Unreadable transitive pin comment in Directory.Packages.props.'
}

if ($OutdatedJsonPath) {
    $json = Get-Content -Raw -LiteralPath $OutdatedJsonPath
}
else {
    # Inside the tree, so that its own global.json picks the SDK.
    Push-Location -LiteralPath $TreeRoot
    try {
        dotnet restore InTest.sln -p:NuGetAudit=false | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "dotnet restore InTest.sln exited $LASTEXITCODE." }
        $json = (dotnet list InTest.sln package --outdated --no-restore --format json) -join "`n"
        if ($LASTEXITCODE -ne 0) {
            Write-Host $json
            throw "dotnet list InTest.sln package --outdated exited $LASTEXITCODE."
        }
    }
    finally {
        Pop-Location
    }
}

$report = $json | ConvertFrom-Json
# As in ConvertFrom-PackageListJson: `problems` and no `projects` is not "nothing outdated".
$errors = @($report.problems | Where-Object level -EQ 'error')
if ($errors.Count -gt 0 -or $null -eq $report.projects -or @($report.projects).Count -eq 0) {
    throw "dotnet list package reported no usable result: $($errors.text -join '; ')"
}

# A project with nothing outdated has no `frameworks`; a version that is not a number ("Not found at
# the sources") has no major and is skipped.
$majors = @($report.projects.frameworks.topLevelPackages |
        Where-Object {
            $latest = ($_.latestVersion -split '\.')[0] -as [int]
            $null -ne $latest -and $latest -gt [int]($_.resolvedVersion -split '\.')[0]
        } |
        Group-Object id |
        Sort-Object Name |
        ForEach-Object {
            [pscustomobject]@{
                Id      = $_.Name
                Current = ($_.Group.resolvedVersion | Sort-Object -Unique) -join ', '
                Latest  = $_.Group[0].latestVersion
            }
        })

$title = "Held-back review: $Quarter"
$body = Format-HeldBackChecklist -Holds $holds -MajorsAvailable $majors -SdkPin $sdk `
    -TransitivePins $pins -Quarter $Quarter

if ($DryRun) {
    Write-Host $title
    Write-Host ''
    Write-Host $body
    return
}

function Invoke-Gh {
    $output = $input | & gh @args
    if ($LASTEXITCODE -ne 0) { throw "gh $($args[0]) $($args[1]) exited $LASTEXITCODE." }
    $output
}

$label = 'held-back-review'
Invoke-Gh label create $label --force --repo $Repo
$open = Invoke-Gh issue list --repo $Repo --label $label --state open --json 'number,title' --limit 100
# "No issues" is printed as `[]`; nothing at all is not an answer.
if (-not "$open".Trim()) { throw 'gh issue list printed nothing.' }
$existing = @($open | ConvertFrom-Json) | Where-Object title -CEQ $title | Select-Object -First 1
if ($existing) {
    Write-Host "Issue #$($existing.number) '$title' is already open. Nothing to do."
    return
}
$body | Invoke-Gh issue create --repo $Repo --title $title --label $label --body-file -
