# The dependency audit's logic: parse `dotnet list package` JSON, classify, merge `main` with the
# latest release tag, date the response, render the rolling issue. No network and no `gh`, so that
# tests/*.Tests.ps1 can reach every branch ([pester-for-scripts]); callers gather the inputs.
# Design: docs/superpowers/specs/2026-12-31-maintenance-routine-design.md.

$MarkerPattern = '<!-- intest-audit:v1 ([A-Za-z0-9+/=]+) -->'
$SeverityRank = @{ critical = 4; high = 3; moderate = 2; low = 1; 'n/a' = 0 }

function Get-ScaffoldPinIds {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$InitCommandPath)

    # `[^"{]` skips `Version="{CliVersion.Current}"`: that is InTest's own version, not a pin.
    $pattern = '<PackageReference\s+Include="([^"]+)"\s+Version="[^"{]+"'
    $ids = @([regex]::Matches((Get-Content -Raw -LiteralPath $InitCommandPath), $pattern) |
            ForEach-Object { $_.Groups[1].Value } |
            Where-Object { $_ -notlike 'InTest.Runtime*' } |
            Sort-Object -Unique)

    # An empty list would quietly turn every scaffold pin into a fixture finding.
    if ($ids.Count -eq 0) { throw "No scaffold pins found in $InitCommandPath." }
    $ids
}

function ConvertFrom-PackageListJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][ValidateSet('vulnerable', 'deprecated')][string]$Kind,
        [Parameter(Mandatory)][string]$TreeRoot,
        [Parameter(Mandatory)][string]$Ref
    )

    $report = $Json | ConvertFrom-Json

    # A command that could not read the projects still writes well-formed JSON, with `problems` and
    # no `projects` (measured: `dotnet list` whose implicit restore failed). Never "clean".
    $errors = @($report.problems | Where-Object level -EQ 'error')
    # An empty `projects` covered nothing, so it is no more "clean" than a missing one.
    if ($errors.Count -gt 0 -or $null -eq $report.projects -or @($report.projects).Count -eq 0) {
        throw "dotnet list package reported no usable result: $($errors.text -join '; ')"
    }

    # String replacement, not [IO.Path]: a Linux runner does not treat `\` as a separator.
    $rootPrefix = $TreeRoot.Replace('\', '/').TrimEnd('/') + '/'

    foreach ($project in $report.projects) {
        $path = $project.path.Replace('\', '/')
        # A wrong -TreeRoot would leave no project starting `src/`, hiding every shipped finding.
        if (-not $path.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Project '$path' is not under TreeRoot '$TreeRoot'."
        }
        $relative = $path.Substring($rootPrefix.Length)

        foreach ($framework in $project.frameworks) {
            foreach ($list in 'topLevelPackages', 'transitivePackages') {
                foreach ($package in $framework.$list) {
                    # One finding per advisory; one per deprecated package.
                    $hits = if ($Kind -eq 'vulnerable') { $package.vulnerabilities }
                    elseif ($package.deprecationReasons) { $package }

                    foreach ($hit in $hits) {
                        [pscustomobject]@{
                            Ref             = $Ref
                            Project         = $relative
                            PackageId       = $package.id
                            ResolvedVersion = $package.resolvedVersion
                            Kind            = $Kind
                            Severity        = $Kind -eq 'vulnerable' ? $hit.severity.ToLowerInvariant() : 'n/a'
                            AdvisoryUrl     = $Kind -eq 'vulnerable' ? $hit.advisoryurl : ''
                            IsTransitive    = $list -eq 'transitivePackages'
                            Alternative     = [string]$package.alternativePackage.id
                        }
                    }
                }
            }
        }
    }
}

function Get-FindingClassification {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Finding,
        [AllowEmptyCollection()][string[]]$ScaffoldPinIds = @()
    )

    # A scaffold pin ships inside every adopter's project, wherever this repository references it.
    if ($Finding.Project -like 'src/*' -or $ScaffoldPinIds -contains $Finding.PackageId) { 'shipped' }
    else { 'fixture' }
}

function Merge-AuditFindings {
    [CmdletBinding()]
    param(
        [object[]]$Main = @(),
        [object[]]$Tag = @(),
        [AllowEmptyCollection()][string[]]$ScaffoldPinIds = @()
    )

    $all = @(
        $Main | Where-Object { $_ } | ForEach-Object { @{ Finding = $_; OnMain = $true } }
        $Tag | Where-Object { $_ } | ForEach-Object { @{ Finding = $_; OnMain = $false } }
    )

    $groups = $all | Group-Object {
        $f = $_.Finding
        $id = $f.Kind -eq 'deprecated' ? 'deprecated' : ($f.AdvisoryUrl.TrimEnd('/') -split '/')[-1]
        "$id|$($f.PackageId)"
    } | Sort-Object Name

    foreach ($group in $groups) {
        $findings = @($group.Group | ForEach-Object { $_.Finding })
        $first = $findings[0]
        $onMain = @($group.Group | Where-Object { $_.OnMain }).Count -gt 0
        $shipped = @($findings | Where-Object {
                (Get-FindingClassification $_ -ScaffoldPinIds $ScaffoldPinIds) -eq 'shipped'
            }).Count -gt 0

        # [tag-only-fixture-is-noise]: a fixture finding needs no release, so once `main` is fixed
        # there is nothing left to do, and listing it would hold the issue open until the next one.
        if (-not $onMain -and -not $shipped) { continue }

        [pscustomobject]@{
            Key            = $group.Name
            PackageId      = $first.PackageId
            Kind           = $first.Kind
            Severity       = $first.Severity
            AdvisoryUrl    = $first.AdvisoryUrl
            Alternative    = [string]($findings.Alternative | Where-Object { $_ } | Sort-Object |
                    Select-Object -First 1)
            Classification = $shipped ? 'shipped' : 'fixture'
            OnMain         = $onMain
            OnTag          = @($group.Group | Where-Object { -not $_.OnMain }).Count -gt 0
            Projects       = @($findings.Project | Sort-Object -Unique)
            FirstSeen      = $null
            State          = $onMain ? 'open' : 'fixed-on-main-unreleased'
            Versions       = [string[]]@($findings.ResolvedVersion | Sort-Object -Unique)
            IsTransitive   = @($findings | Where-Object { -not $_.IsTransitive }).Count -eq 0
            # examples/ pins the published release, so a finding that is on `main` only there is
            # fixed by a release and the post-release PR, never by a weekly or security run.
            OnMainOutsideExamples = @($group.Group | Where-Object {
                    $_.OnMain -and $_.Finding.Project -notlike 'examples/*'
                }).Count -gt 0
        }
    }
}

function Get-ResponseDue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Entry,
        [Nullable[datetime]]$PublishedAt
    )

    $due = @{ ReadyPrBy = $null; ReleaseBy = $null }
    if ($Entry.Classification -ne 'shipped') { return $due }

    if ($Entry.Kind -eq 'deprecated') {
        # No publication date exists, so the clock starts when the audit first saw it. With no
        # replacement to move to there is nothing to meet a deadline with: listed only.
        if ($Entry.Alternative -and $Entry.FirstSeen) {
            $due.ReleaseBy = ([datetime]$Entry.FirstSeen).AddDays(30)
        }
    }
    elseif ($null -ne $PublishedAt) {
        if ($Entry.Severity -in 'critical', 'high') {
            $due.ReadyPrBy = $PublishedAt.AddDays(2)
            $due.ReleaseBy = $PublishedAt.AddDays(7)
        }
        else { $due.ReleaseBy = $PublishedAt.AddDays(30) }
    }
    $due
}

function Format-AuditIssueBody {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][object[]]$Entries = @(),
        [hashtable]$Published = @{},
        [Parameter(Mandatory)][string]$MainSha,
        [string]$TagName,
        [Parameter(Mandatory)][datetime]$GeneratedAt
    )

    # Invariant culture: the body must not depend on the machine that rendered it.
    $day = { param($date) $date.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture) }

    $sorted = @($Entries | Sort-Object @(
            { $_.Classification -ne 'shipped' }
            @{ Expression = { $SeverityRank[$_.Severity] }; Descending = $true }
            'PackageId'
            'Key'
        ))

    $audited = $TagName ? "Audited ``main`` at ``$MainSha`` and release ``$TagName``." :
    "Audited ``main`` at ``$MainSha``. No release tag was audited, so nothing here describes a release."

    $lines = @(
        "$audited Generated $(& $day $GeneratedAt)."
        ''
        '| Package | Version | Severity | Class | State | Projects | Advisory | Published | Ready PR by | Release by |'
        '|---|---|---|---|---|---|---|---|---|---|'
    )

    foreach ($entry in $sorted) {
        $at = $Published[$entry.Key]
        $due = Get-ResponseDue -Entry $entry -PublishedAt $at

        # "unknown" is a deadline that exists but cannot be computed; "-" is no deadline at all.
        $undated = $entry.Kind -eq 'vulnerable' -and $null -eq $at
        $unknownRelease = $undated -and $entry.Classification -eq 'shipped'
        $unknownReady = $unknownRelease -and $entry.Severity -in 'critical', 'high'

        $cells = @(
            $entry.PackageId
            (($entry.Versions -join '<br>') + ($entry.IsTransitive ? ' (transitive)' : ''))
            $entry.Severity
            $entry.Classification
            $entry.State
            ($entry.Projects -join '<br>')
            ($entry.AdvisoryUrl ? $entry.AdvisoryUrl :
                ($entry.Alternative ? "deprecated, use $($entry.Alternative)" : 'deprecated'))
            ($at ? (& $day $at) : ($undated ? 'unknown' : '-'))
            ($due.ReadyPrBy ? (& $day $due.ReadyPrBy) : ($unknownReady ? 'unknown' : '-'))
            ($due.ReleaseBy ? (& $day $due.ReleaseBy) : ($unknownRelease ? 'unknown' : '-'))
        )
        $lines += "| $($cells -join ' | ') |"
    }

    # The path that drags a transitive package in is not in `dotnet list` output; this prints it.
    $transitive = @($sorted | Where-Object IsTransitive)
    if ($transitive.Count -gt 0) {
        $lines += ''
        $lines += $transitive | ForEach-Object {
            "- ``$($_.PackageId)`` is transitive; to see its parent: " +
            "``dotnet nuget why $($_.Projects[0]) $($_.PackageId)``"
        }
    }

    # -InputObject, not the pipeline: zero or one entry must still serialise as an array.
    $json = ConvertTo-Json -InputObject $sorted -Depth 5 -Compress
    $marker = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    $lines += '', "<!-- intest-audit:v1 $marker -->"
    $lines -join "`n"
}

# Returns the array itself, so that "a marker with no entries" (empty array) stays distinct from "no
# marker" ($null). Assign the result directly; @( ) around the call would nest it.
function Read-AuditIssueMarker {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Body)

    if ($Body -notmatch $MarkerPattern) { return $null }
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1]))
    , @($json | ConvertFrom-Json)
}

# The quarterly issue (scripts/ci/held-back-review.ps1): everything this repository holds still on
# purpose, as boxes for a person to tick. Nothing here is detected as wrong; the review is the check.
function Format-HeldBackChecklist {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][object[]]$Holds = @(),
        [AllowEmptyCollection()][object[]]$MajorsAvailable = @(),
        [Parameter(Mandatory)][string]$SdkPin,
        [AllowEmptyCollection()][string[]]$TransitivePins = @(),
        [Parameter(Mandatory)][string]$Quarter
    )

    $lines = @(
        "What is deliberately held back, for $Quarter. Tick each box once it has been checked."
        ''
        '## Holds'
        ''
        $Holds | ForEach-Object { "- [ ] ``$($_.id)`` ($($_.kind)). Lift when: $($_.liftWhen)" }
        ''
        '## Newer major versions'
        ''
        if ($MajorsAvailable.Count -eq 0) { 'None.' }
        $MajorsAvailable | ForEach-Object { "- [ ] ``$($_.Id)`` $($_.Current) -> $($_.Latest)" }
        ''
        '## Pins'
        ''
        "- [ ] The .NET SDK pin in ``global.json``, $SdkPin"
        $TransitivePins | ForEach-Object { "- [ ] Transitive pin $_ is still needed" }
        ''
        '## Checks'
        ''
        '- [ ] `nuget-release` still has a required reviewer'
        '- [ ] the `InTest` ID-prefix reservation'
        '- [ ] the audit workflow is enabled and ran this week'
        '- [ ] the scheduled routine ran this week'
    )
    $lines -join "`n"
}

# How many packages `dotnet list package --outdated --highest-minor` offers an update for that
# holds.json does not hold back.
function Get-OutdatedInPolicyCount {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Json,
        [AllowEmptyCollection()][object[]]$Holds = @()
    )

    $report = $Json | ConvertFrom-Json
    # As in ConvertFrom-PackageListJson: `problems` and no `projects` is not "nothing outdated".
    $errors = @($report.problems | Where-Object level -EQ 'error')
    if ($errors.Count -gt 0 -or $null -eq $report.projects -or @($report.projects).Count -eq 0) {
        throw "dotnet list package reported no usable result: $($errors.text -join '; ')"
    }

    # Only `from-version` holds can match here: a `major` hold blocks a new major, and
    # --highest-minor never offers one.
    # shortcut: a package offered at or past `from` counts as held, although a version between the
    # resolved one and `from` may exist (only the highest is listed); ask for all versions if that
    # ever hides an update that matters.
    $due = @($report.projects.frameworks.topLevelPackages | Where-Object {
            $package = $_
            $latest = $package.latestVersion -as [version]
            # "Not found at the sources" is not a number; held-back-review.ps1 skips it too.
            $latest -and -not ($Holds | Where-Object {
                    $_.kind -eq 'from-version' -and $package.id -like $_.id -and
                    $latest -ge [version]$_.from
                })
        })
    @($due.id | Sort-Object -Unique).Count
}

# Which of the scheduled routine's modes are due, in the order it should take them
# ([one-mode-per-run]: the caller takes the first). Every input is mandatory, so that a caller that
# forgets one fails instead of reading it as "nothing".
function Get-MaintenanceDue {
    [CmdletBinding()]
    # The *Pr* names are from when only pull requests answered; what-is-due.ps1 now folds the
    # `maintenance:needs-you` issues into them too.
    param(
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][AllowEmptyCollection()][datetime[]]$WeeklyPrCreatedAt,
        [Parameter(Mandatory)][int]$OutdatedInPolicy,
        # Not [AuditEntry[]]: entries read back from the issue's marker are plain JSON objects.
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$AuditEntries,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$SecurityPrBodies,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$LatestReleaseTag,
        [Parameter(Mandatory)][bool]$ReleaseInstallable,
        [Parameter(Mandatory)][string]$ExamplesVersion,
        [Parameter(Mandatory)][bool]$PostReleasePrOpen,
        [Parameter(Mandatory)][AllowEmptyCollection()][int[]]$FailingMaintenancePrs,
        [Parameter(Mandatory)][AllowNull()][Nullable[datetime]]$LastAuditRunAt
    )

    $utc = $Now.ToUniversalTime()
    # The latest Monday 12:00 UTC at or before now; DayOfWeek counts from Sunday = 0.
    $weekStart = $utc.Date.AddDays( - (([int]$utc.DayOfWeek + 6) % 7)).AddHours(12)
    if ($weekStart -gt $utc) { $weekStart = $weekStart.AddDays(-7) }

    $modes = @()
    $reasons = @()

    # What a run could act on. A mode made due by anything else would stay due for ever, and
    # `security`, being first, would starve every mode after it.
    $fixable = @($AuditEntries | Where-Object {
            $_.OnMain -and
            # -ne $false: an entry read from an older marker has no such property, and a missing one
            # is read as $true, the conservative answer.
            $_.OnMainOutsideExamples -ne $false -and
            # A deprecation with no replacement is listed only: no run could open a PR for it.
            -not ($_.Kind -eq 'deprecated' -and -not $_.Alternative)
        })

    # A closed, unmerged PR still carries the marker: the maintainer declined it, and
    # [no-fix-in-policy] says the run does not ask twice.
    $unanswered = @($fixable | Where-Object {
            $marker = "<!-- finding:$($_.Key) -->"
            $_.Classification -eq 'shipped' -and
            -not ($SecurityPrBodies | Where-Object { $_.Contains($marker) })
        })
    if ($unanswered.Count -gt 0) {
        $modes += 'security'
        $reasons += "Shipped findings on main that nothing has answered: $($unanswered.Key -join ', ')."
    }

    if ($FailingMaintenancePrs.Count -gt 0) {
        $modes += 'repair'
        $reasons += "Maintenance PRs with a failing check: #$($FailingMaintenancePrs -join ', #')."
    }

    # Only a NEWER release. A side that is not a version (a prerelease suffix) cannot be ordered, so
    # any difference counts then.
    $latest = $LatestReleaseTag -as [version]
    $examples = $ExamplesVersion -as [version]
    $newer = ($latest -and $examples) ? ($latest -gt $examples) : ($LatestReleaseTag -ne $ExamplesVersion)
    if ($LatestReleaseTag -and $newer -and $ReleaseInstallable -and -not $PostReleasePrOpen) {
        $modes += 'post-release'
        $reasons += "Release $LatestReleaseTag is installable and the examples use $ExamplesVersion."
    }

    $thisWeek = @($WeeklyPrCreatedAt | Where-Object { $_.ToUniversalTime() -ge $weekStart })
    $fixture = @($fixable | Where-Object { $_.Classification -eq 'fixture' })
    if ($thisWeek.Count -eq 0 -and ($OutdatedInPolicy -gt 0 -or $fixture.Count -gt 0)) {
        $modes += 'weekly'
        $reasons += "No weekly attempt since Monday: $OutdatedInPolicy package(s) outdated in policy, " +
        "$($fixture.Count) fixture finding(s) on main."
    }

    $stale = $null -eq $LastAuditRunAt -or ($utc - $LastAuditRunAt.ToUniversalTime()).TotalDays -gt 3
    if ($stale) {
        $reasons += 'The dependency audit has not completed a run in the last 3 days.'
    }

    # The last three are what the modes act on, so that the caller never asks `gh` a second time and
    # gets a different answer. ForEach-Object: `.Key` of an empty array would serialise as [null].
    # The release tag is re-nulled because a [string] parameter turns $null into ''.
    [ordered]@{
        Modes                 = [string[]]$modes
        AuditStale            = $stale
        Reasons               = [string[]]$reasons
        SecurityFindingKeys   = [string[]]@($unanswered | ForEach-Object Key)
        FailingMaintenancePrs = $FailingMaintenancePrs
        LatestReleaseTag      = $LatestReleaseTag ? $LatestReleaseTag : $null
    }
}

Export-ModuleMember -Function Get-ScaffoldPinIds, ConvertFrom-PackageListJson,
    Get-FindingClassification, Merge-AuditFindings, Get-ResponseDue, Format-AuditIssueBody,
    Read-AuditIssueMarker, Format-HeldBackChecklist, Get-OutdatedInPolicyCount, Get-MaintenanceDue
