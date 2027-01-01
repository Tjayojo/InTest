<#
.SYNOPSIS
    Says which mode of the maintenance routine is due, as JSON.

.DESCRIPTION
    The routine's read-only first step: it gathers the inputs with `gh`, `dotnet` and one nuget.org
    request, and Get-MaintenanceDue (Maintenance.psm1) decides. It writes nothing to GitHub. One
    known effect on disk: it restores InTest.sln in the tree it judges (-TreeRoot), which writes the
    git-ignored obj/ directories (and fills the package cache below); obj/project.assets.json then
    points at that temp cache, so once temp is cleaned a `--no-restore` build there fails until it is
    restored again.

    A failed input is an error, never "nothing due": the script then exits non-zero and prints no
    JSON. The one benign failure is HTTP 404 for the latest release, meaning there is none yet.

.PARAMETER Repo
    owner/name of the repository to ask about. Default: the one `gh` reports for -TreeRoot.

.PARAMETER TreeRoot
    Root of the checkout to judge: its examples, holds.json and outdated packages. Default: the one
    this script is in. The routine passes a fresh worktree of origin/main, because the checkout it
    starts in may be on another branch or behind. The module is always the one beside this script.
#>
[CmdletBinding()]
param([string]$Repo, [string]$TreeRoot)

$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Maintenance.psm1') -Force

if (-not $TreeRoot) { $TreeRoot = Join-Path $PSScriptRoot '..' '..' }
$root = (Resolve-Path -LiteralPath $TreeRoot).Path

function Invoke-Gh {
    $output = & gh @args
    if ($LASTEXITCODE -ne 0) { throw "gh $($args[0]) $($args[1]) exited $LASTEXITCODE." }
    $output
}

function Get-GhList {
    $json = "$(Invoke-Gh @args)"
    # "Nothing found" is printed as `[]`; nothing at all is not an answer.
    if (-not $json.Trim()) { throw "gh $($args[0]) $($args[1]) printed nothing." }
    $json | ConvertFrom-Json
}

# An isolated cache, so that an unattended run never reads or writes the maintainer's own
# (~/.nuget/packages). A caller that already chose one keeps it.
$ownCache = -not $env:NUGET_PACKAGES
if ($ownCache) {
    $env:NUGET_PACKAGES = Join-Path ([IO.Path]::GetTempPath()) 'intest-maintenance-nuget'
}

# Inside the judged tree, so that its global.json picks the SDK and `gh` finds the repository.
Push-Location -LiteralPath $root
try {
    if (-not $Repo) { $Repo = Invoke-Gh repo view --json nameWithOwner --jq .nameWithOwner }

    # --limit: gh's default of 30 would forget a declined security PR once 30 newer ones exist.
    $labelled = { param($label, $state, $fields)
        Get-GhList pr list --repo $Repo --label "maintenance:$label" --state $state --limit 1000 `
            --json $fields
    }
    $weekly = @(& $labelled weekly all createdAt)
    $security = @(& $labelled security all body)
    $postRelease = @(& $labelled post-release open number)

    # A run that had nothing to open leaves an issue instead, which answers like its pull request
    # would have: an open one holds its findings or the post-release PR back, and a weekly one counts
    # as that week's attempt whether or not it was closed. They go into Get-MaintenanceDue's *Pr*
    # inputs, whose names are from before issues did this.
    $needsYou = @(Get-GhList issue list --repo $Repo --label maintenance:needs-you --state all `
            --limit 1000 --json 'number,state,createdAt,body')
    $needsYouOpen = @($needsYou | Where-Object state -EQ 'OPEN')
    $weeklyAttempts = @($weekly) +
        @($needsYou | Where-Object { "$($_.body)".Contains('<!-- mode:weekly -->') })
    $postReleaseAnswered = $postRelease.Count -gt 0 -or
        @($needsYouOpen | Where-Object { "$($_.body)".Contains('<!-- mode:post-release -->') }).Count -gt 0

    # `--label` takes no wildcard, so every open PR is listed and filtered here. CANCELLED is left
    # out: a superseded run is not something to repair. `state` is what a commit status (not a check
    # run) reports.
    $bad = 'FAILURE', 'TIMED_OUT', 'STARTUP_FAILURE', 'ACTION_REQUIRED', 'ERROR'
    $openPrs = @(Get-GhList pr list --repo $Repo --state open --limit 1000 `
            --json 'number,labels,statusCheckRollup')
    $failing = @($openPrs | Where-Object {
            $_.labels.name -like 'maintenance:*' -and
            $_.labels.name -notcontains 'maintenance:repair-attempted' -and
            @($_.statusCheckRollup | Where-Object { $_.conclusion -in $bad -or $_.state -in $bad })
        } | ForEach-Object number | Sort-Object)

    # No open issue means no findings: the audit closes it when both refs are clean. An open one
    # that cannot be read is not the same thing.
    $issue = @(Get-GhList issue list --repo $Repo --label dependency-audit --state open --limit 1 `
            --json body)
    $entries = @()
    if ($issue.Count -gt 0) {
        # Assigned directly: the module returns the array itself, and $null means "no marker".
        $entries = Read-AuditIssueMarker -Body $issue[0].body
        if ($null -eq $entries) { throw 'The open dependency-audit issue has no readable marker.' }
    }

    # Known limit: `completed` includes a failed run, and the quarterly job in the same workflow.
    $runs = @(Get-GhList run list --repo $Repo --workflow audit.yml --status completed --limit 1 `
            --json createdAt)
    $lastAudit = $runs.Count -gt 0 ? $runs[0].createdAt : $null

    # As in audit.yml: only a 404 means "there is no release".
    $reply = gh api "repos/$Repo/releases/latest" --jq .tag_name 2>&1
    $tag = $null
    # Strings only: a warning on stderr must not become part of the tag name.
    if ($LASTEXITCODE -eq 0) { $tag = "$($reply | Where-Object { $_ -is [string] })".Trim() }
    elseif ("$reply" -notmatch 'HTTP 404') { throw "Could not read the latest release: $reply" }

    # The registration index, not the flat container: a package is listed there minutes before
    # `dotnet tool install` can resolve it (CLAUDE.md). Measured 2026-12-31: a HEAD request answers
    # 200 for intest.cli 1.0.0 and 404 for 9.9.9; -SkipHttpErrorCheck makes the 404 a result
    # instead of an exception. A network failure or a timeout still throws (measured with an
    # unroutable address and -TimeoutSec 2). The URL is lowercased because the path is
    # case-sensitive: measured 2026-12-31, InTest.Cli/1.0.0 answers 404 and intest.cli/1.0.0 200.
    $installable = $false
    if ($tag) {
        $leaf = "https://api.nuget.org/v3/registration5-gz-semver2/intest.cli/$($tag.ToLowerInvariant()).json"
        $status = (Invoke-WebRequest -Uri $leaf -Method Head -SkipHttpErrorCheck -TimeoutSec 60).StatusCode
        if ($status -notin 200, 404) { throw "$leaf answered HTTP $status." }
        $installable = $status -eq 200
    }

    $versions = @(Get-ChildItem -Path 'examples/*/intest.json' |
            ForEach-Object { (Get-Content -Raw -LiteralPath $_ | ConvertFrom-Json).intestVersion } |
            Sort-Object -Unique)
    if ($versions.Count -ne 1 -or -not $versions[0]) {
        throw "The examples do not share one intestVersion: '$($versions -join "', '")'."
    }

    # [audit-restore-without-audit], as in dependency-audit.ps1. Output is captured so that stdout
    # holds only the JSON.
    $log = dotnet restore InTest.sln -p:NuGetAudit=false
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet restore InTest.sln exited $LASTEXITCODE.`n$($log -join "`n")"
    }
    $outdated = (dotnet list InTest.sln package --outdated --highest-minor --no-restore `
            --format json) -join "`n"
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet list InTest.sln package --outdated exited $LASTEXITCODE.`n$outdated"
    }
    $holds = Get-Content -Raw 'scripts/maintenance/holds.json' | ConvertFrom-Json

    $due = Get-MaintenanceDue -Now ([datetime]::UtcNow) `
        -WeeklyPrCreatedAt @($weeklyAttempts | ForEach-Object createdAt) `
        -OutdatedInPolicy (Get-OutdatedInPolicyCount -Json $outdated -Holds $holds) `
        -AuditEntries $entries `
        -SecurityPrBodies @(@($security) + $needsYouOpen | ForEach-Object body) `
        -LatestReleaseTag $tag `
        -ReleaseInstallable $installable `
        -ExamplesVersion $versions[0] `
        -PostReleasePrOpen $postReleaseAnswered `
        -FailingMaintenancePrs $failing `
        -LastAuditRunAt $lastAudit
    ConvertTo-Json -InputObject $due
}
finally {
    Pop-Location
    if ($ownCache) { Remove-Item Env:NUGET_PACKAGES }
}
