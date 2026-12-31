<#
.SYNOPSIS
    Merges the findings of `main` and the latest release tag and maintains one rolling issue.

.DESCRIPTION
    The second half of the daily audit (.github/workflows/audit.yml); dependency-audit.ps1 writes the
    findings files. Merging, due dates and rendering live in scripts/maintenance/Maintenance.psm1.

    The issue is the open one labelled `dependency-audit`. The action taken is one of:

        none     no findings and no open issue
        create   findings and no open issue
        update   the body is replaced
        comment  the body is replaced and a comment names the findings that are new
                 ([comment-on-new]: editing a body notifies nobody)
        close    no findings and an open issue: comment that both refs are clean, then close

    With no tag audited, release findings already listed in the open issue are carried over as they
    were, so the issue cannot close over a release nobody re-checked.

    Any failure (a missing or malformed findings file, a failed `gh` read, an oversized body) ends
    the script non-zero before the issue is touched. The one tolerated failure is an advisory's
    publication date, which is shown as unknown: the finding is still listed.

.PARAMETER MainFindings
    Findings file for `main`.

.PARAMETER TagFindings
    Findings file for the latest release tag. Omit, with -TagName, when no tag was audited.

.PARAMETER MainSha
    Commit of `main` that was audited.

.PARAMETER TagName
    Release tag that was audited.

.PARAMETER Repo
    owner/name of the repository holding the issue.

.PARAMETER InitCommandPath
    src/InTest.Cli/Commands/InitCommand.cs from `main`; its scaffold pins count as shipped.

.PARAMETER DryRun
    Print the action and the body, and write nothing to GitHub. `gh` is called (to read only) when
    GH_TOKEN is set, and not at all otherwise.

.PARAMETER ExistingIssueBody
    Test seam, valid only with -DryRun: with GH_TOKEN unset, this stands for the open issue's body;
    absent or empty means there is no open issue. With GH_TOKEN set it is ignored.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MainFindings,
    [string]$TagFindings,
    [Parameter(Mandatory)][string]$MainSha,
    [string]$TagName,
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][string]$InitCommandPath,
    [switch]$DryRun,
    [string]$ExistingIssueBody
)

$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..' 'maintenance' 'Maintenance.psm1') -Force

$label = 'dependency-audit'
$useGh = -not $DryRun -or [bool]$env:GH_TOKEN

if ($ExistingIssueBody -and -not $DryRun) { throw '-ExistingIssueBody is only valid with -DryRun.' }
if ([bool]$TagFindings -ne [bool]$TagName) { throw '-TagFindings and -TagName go together.' }

function Read-Findings([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Findings file not found: $Path" }
    $text = Get-Content -Raw -LiteralPath $Path
    # An empty or truncated file must not parse as "no findings".
    if ("$text".TrimStart() -notlike '`[*') { throw "Findings file is not a JSON array: $Path" }
    ConvertFrom-Json -InputObject $text
}

function Invoke-Gh {
    $output = $input | & gh @args
    if ($LASTEXITCODE -ne 0) { throw "gh $($args[0]) $($args[1]) exited $LASTEXITCODE." }
    $output
}

$main = @(Read-Findings $MainFindings)
$tag = @(if ($TagFindings) { Read-Findings $TagFindings })
$pins = @(Get-ScaffoldPinIds -InitCommandPath $InitCommandPath)
$entries = @(Merge-AuditFindings -Main $main -Tag $tag -ScaffoldPinIds $pins)

$number = $null
$existingBody = $ExistingIssueBody
$hasIssue = [bool]$ExistingIssueBody
if ($useGh) {
    $json = Invoke-Gh issue list --repo $Repo --label $label --state open --json 'number,body' --limit 1
    $issue = @($json | ConvertFrom-Json) | Select-Object -First 1
    $number = $issue.number
    $existingBody = $issue.body
    $hasIssue = $null -ne $issue
}

# Assigned directly: the module returns the array itself, and $null means "no marker".
$previous = Read-AuditIssueMarker -Body $existingBody

# Review Focus 4: with no tag audited, what the issue last said about the release cannot be
# re-checked (failed checkout, or a release since deleted), so it is carried over, not dropped.
# Dropping it would let a later clean `main` close the issue, and would reset FirstSeen.
$carried = @(if (-not $TagName) { $previous | Where-Object { $_.OnTag } })
foreach ($old in $carried) {
    $entry = $entries | Where-Object Key -CEQ $old.Key
    if ($entry) {
        $entry.OnTag = $true
        if ($old.Classification -eq 'shipped') { $entry.Classification = 'shipped' }
    }
    else {
        $old.OnMain = $false
        $old.State = 'fixed-on-main-unreleased'
        $entries += $old
    }
}

$now = [datetime]::UtcNow
$firstSeen = @{}
foreach ($old in $previous) { $firstSeen[$old.Key] = $old.FirstSeen }
foreach ($entry in $entries) { $entry.FirstSeen = $firstSeen[$entry.Key] ?? $now }
$new = @($entries | Where-Object { -not $firstSeen.ContainsKey($_.Key) })

$published = @{}
$dates = @{}
foreach ($entry in $entries) {
    $id = ($entry.AdvisoryUrl.TrimEnd('/') -split '/')[-1]
    if (-not $useGh -or $id -notlike 'GHSA-*') { continue }
    if (-not $dates.ContainsKey($id)) {
        # No leading slash: Git Bash would rewrite it into a filesystem path.
        $value = & gh api "advisories/$id" --jq .published_at
        if ($LASTEXITCODE -eq 0 -and $value) {
            $dates[$id] = [datetimeoffset]::Parse($value, [cultureinfo]::InvariantCulture).UtcDateTime
        }
        else {
            Write-Warning "No publication date for $id; shown as unknown."
            $dates[$id] = $null
        }
    }
    $published[$entry.Key] = $dates[$id]
}

$body = Format-AuditIssueBody -Entries $entries -Published $published -MainSha $MainSha `
    -TagName $TagName -GeneratedAt $now
if ($carried.Count -gt 0) {
    $head, $rest = $body -split "`n", 2
    $body = "$head Findings shown for the release are its last known state, not a fresh result.`n$rest"
}

# The body holds every entry twice (table row and base64 marker), and GitHub caps it.
if ($body.Length -gt 65536) {
    throw "The issue body is $($body.Length) characters; GitHub accepts at most 65536. Not sent."
}

$action = if ($entries.Count -eq 0) {
    if (-not $hasIssue) { 'none' } else { 'close' }
}
elseif (-not $hasIssue) { 'create' }
elseif ($new.Count -gt 0) { 'comment' }
else { 'update' }

$comment = if ($action -eq 'comment') {
    (@('New since the last run:', '') + @($new | ForEach-Object {
                "- ``$($_.Key)`` ($($_.Severity), $($_.Classification), $($_.State))"
            })) -join "`n"
}

Write-Host "Action: $action"
Write-Host "Entries: $($entries.Count)"
foreach ($entry in $entries) {
    $at = $published[$entry.Key]
    # A deprecation has no publication date ("-"); an advisory without one is "unknown".
    $day = $at ? $at.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture) :
        ($entry.Kind -eq 'vulnerable' ? 'unknown' : '-')
    Write-Host "  $($entry.Key) | $($entry.Classification) | $($entry.State) | published: $day"
}
if ($DryRun) {
    Write-Host ''
    Write-Host $body
    if ($comment) {
        Write-Host ''
        Write-Host $comment
    }
    return
}

switch ($action) {
    'create' {
        Invoke-Gh label create $label --force --repo $Repo
        $body | Invoke-Gh issue create --repo $Repo --title 'Dependency audit' --label $label --body-file -
    }
    'comment' {
        # Comment first: if the edit then fails, the next run repeats the comment. The other order
        # would record the findings as seen and never announce them.
        $comment | Invoke-Gh issue comment $number --repo $Repo --body-file -
        $body | Invoke-Gh issue edit $number --repo $Repo --body-file -
    }
    'update' { $body | Invoke-Gh issue edit $number --repo $Repo --body-file - }
    'close' {
        $clean = $TagName ? "``main`` at ``$MainSha`` and release ``$TagName`` are both clean." :
        "``main`` at ``$MainSha`` is clean. No release tag was audited."
        Invoke-Gh issue close $number --repo $Repo --comment $clean
    }
}
