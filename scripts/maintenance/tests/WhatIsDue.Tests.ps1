#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Tests for Get-MaintenanceDue and Get-OutdatedInPolicyCount (Maintenance.psm1), and for
# what-is-due.ps1 run as a child `pwsh` against stubbed `gh`, `dotnet` and Invoke-WebRequest
# (GhStub.ps1 empties PATH, so nothing real can run).

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'Maintenance.psm1') -Force
    . (Join-Path $PSScriptRoot 'GhStub.ps1')

    $script = Join-Path $PSScriptRoot '..' 'what-is-due.ps1'

    # A Wednesday; its week began Monday 2027-01-04 12:00 UTC. Nothing is due with these inputs.
    function Get-Due([hashtable]$With = @{}) {
        $inputs = @{
            Now                   = [datetime]'2027-01-06T09:00:00Z'
            WeeklyPrCreatedAt     = @()
            OutdatedInPolicy      = 0
            AuditEntries          = @()
            SecurityPrBodies      = @()
            LatestReleaseTag      = '1.0.0'
            ReleaseInstallable    = $true
            ExamplesVersion       = '1.0.0'
            PostReleasePrOpen     = $false
            FailingMaintenancePrs = @()
            LastAuditRunAt        = [datetime]'2027-01-06T05:00:00Z'
        }
        foreach ($name in $With.Keys) { $inputs[$name] = $With[$name] }
        Get-MaintenanceDue @inputs
    }

    function New-Entry($Classification = 'shipped', $OnMain = $true, $Key = 'GHSA-a|P') {
        [pscustomobject]@{ Key = $Key; Classification = $Classification; OnMain = $OnMain }
    }
}

Describe 'Get-MaintenanceDue' {
    It 'is due for nothing when there is nothing to do' {
        $due = Get-Due
        $due.Modes | Should -BeNullOrEmpty
        $due.AuditStale | Should -BeFalse
        $due.Reasons | Should -BeNullOrEmpty
    }

    It 'is not due weekly when a weekly PR was opened this week' {
        $due = Get-Due @{ OutdatedInPolicy = 3; WeeklyPrCreatedAt = [datetime]'2027-01-05T00:00:00Z' }
        $due.Modes | Should -Not -Contain 'weekly'
    }

    It 'is due weekly when the last weekly PR predates this Monday' {
        $due = Get-Due @{ OutdatedInPolicy = 3; WeeklyPrCreatedAt = [datetime]'2026-12-29T00:00:00Z' }
        $due.Modes | Should -Contain 'weekly'
        @($due.Reasons).Count | Should -Be 1
    }

    It 'is due weekly for a fixture finding with nothing outdated' {
        (Get-Due @{ AuditEntries = @(New-Entry 'fixture') }).Modes | Should -Be @('weekly')
    }

    It 'ignores a fixture finding that is only on the tag' {
        (Get-Due @{ AuditEntries = @(New-Entry 'fixture' $false) }).Modes | Should -BeNullOrEmpty
    }

    It 'starts the week at Monday 12:00 UTC: <now> with a PR at <pr> is <due>' -ForEach @(
        # Monday morning still belongs to the week that began on 2026-12-28.
        @{ now = '2027-01-04T11:59:59Z'; pr = '2026-12-28T12:00:00Z'; due = $false }
        @{ now = '2027-01-04T11:59:59Z'; pr = '2026-12-28T11:59:59Z'; due = $true }
        @{ now = '2027-01-04T12:00:00Z'; pr = '2027-01-04T11:59:59Z'; due = $true }
        @{ now = '2027-01-04T12:00:00Z'; pr = '2027-01-04T12:00:00Z'; due = $false }
        # Sunday: DayOfWeek 0 must not be read as the start of a new week.
        @{ now = '2027-01-10T23:00:00Z'; pr = '2027-01-04T12:00:00Z'; due = $false }
    ) {
        $result = Get-Due @{ Now = [datetime]$now; WeeklyPrCreatedAt = [datetime]$pr; OutdatedInPolicy = 1 }
        ($result.Modes -contains 'weekly') | Should -Be $due
    }

    It 'is due security for a shipped finding with no PR' {
        $due = Get-Due @{ AuditEntries = @(New-Entry); SecurityPrBodies = @('', '<!-- finding:GHSA-b|P -->') }
        $due.Modes[0] | Should -Be 'security'
    }

    It 'is not due security for a shipped finding whose PR was declined' {
        $due = Get-Due @{ AuditEntries = @(New-Entry); SecurityPrBodies = @("x`n<!-- finding:GHSA-a|P -->") }
        $due.Modes | Should -Not -Contain 'security'
    }

    It 'ignores a shipped finding that is only on the tag' {
        (Get-Due @{ AuditEntries = @(New-Entry 'shipped' $false) }).Modes | Should -BeNullOrEmpty
    }

    It 'is due post-release when the tag is installable and the examples lag it' {
        (Get-Due @{ LatestReleaseTag = '1.1.0' }).Modes | Should -Be @('post-release')
    }

    It 'is not due post-release when <why>' -ForEach @(
        @{ why = 'there is no release'; with = @{ LatestReleaseTag = $null } }
        @{ why = 'the examples already use it'; with = @{ LatestReleaseTag = '1.0.0' } }
        @{ why = 'it is not installable'; with = @{ LatestReleaseTag = '1.1.0'; ReleaseInstallable = $false } }
        @{ why = 'its PR is open'; with = @{ LatestReleaseTag = '1.1.0'; PostReleasePrOpen = $true } }
    ) {
        (Get-Due $with).Modes | Should -BeNullOrEmpty
    }

    It 'is due repair when a maintenance PR is failing' {
        (Get-Due @{ FailingMaintenancePrs = @(7) }).Modes | Should -Be @('repair')
    }

    It 'orders security, repair, post-release, weekly, with a reason for each' {
        $due = Get-Due @{ OutdatedInPolicy = 1; FailingMaintenancePrs = @(7); LatestReleaseTag = '1.1.0'
            AuditEntries = @(New-Entry) }
        $due.Modes | Should -Be @('security', 'repair', 'post-release', 'weekly')
        @($due.Reasons).Count | Should -Be 4
    }

    It 'names the finding keys, failing PRs and release tag the decision rests on' {
        $due = Get-Due @{ LatestReleaseTag = '1.1.0'; FailingMaintenancePrs = @(7, 9)
            SecurityPrBodies = @('<!-- finding:GHSA-answered|P -->')
            AuditEntries = @((New-Entry), (New-Entry 'shipped' $true 'GHSA-b|Q'),
                (New-Entry 'shipped' $true 'GHSA-answered|P'), (New-Entry 'fixture' $true 'GHSA-f|F'),
                (New-Entry 'shipped' $false 'GHSA-tag|T')) }
        $due.SecurityFindingKeys | Should -Be @('GHSA-a|P', 'GHSA-b|Q')
        $due.FailingMaintenancePrs | Should -Be @(7, 9)
        $due.LatestReleaseTag | Should -Be '1.1.0'
    }

    It 'serialises empty lists as [] and no release as null' {
        $json = ConvertTo-Json -Compress -InputObject (Get-Due @{ LatestReleaseTag = $null })
        $json | Should -Match '"SecurityFindingKeys":\[\]'
        $json | Should -Match '"FailingMaintenancePrs":\[\]'
        $json | Should -Match '"LatestReleaseTag":null'
    }

    # Listed only (the design's [daily-audit]): a run could open no PR for it, so it would be due for
    # ever and, being first in the order, would starve every other mode.
    It 'is not due security for a deprecation that names no replacement, and is for one that does' {
        $entry = { param($alternative)
            [pscustomobject]@{ Key = 'deprecated|P'; Classification = 'shipped'; OnMain = $true
                Kind = 'deprecated'; Alternative = $alternative } }
        (Get-Due @{ AuditEntries = @(& $entry '') }).SecurityFindingKeys | Should -BeNullOrEmpty
        (Get-Due @{ AuditEntries = @(& $entry 'Q') }).SecurityFindingKeys | Should -Be @('deprecated|P')
    }

    It 'reports the audit stale <stale> when it last ran at <last>' -ForEach @(
        @{ last = '2027-01-02T00:00:00Z'; stale = $true }
        @{ last = '2027-01-03T09:00:00Z'; stale = $false }
        @{ last = '2027-01-03T08:59:59Z'; stale = $true }
        @{ last = $null; stale = $true }
    ) {
        $due = Get-Due @{ LastAuditRunAt = $last ? [datetime]$last : $null }
        $due.AuditStale | Should -Be $stale
        @($due.Reasons).Count | Should -Be ($stale ? 1 : 0)
    }
}

Describe 'Get-OutdatedInPolicyCount' {
    BeforeAll {
        function New-Report([object[]]$Packages) {
            ConvertTo-Json -Depth 6 @{ projects = @(
                    @{ path = 'a'; frameworks = @(@{ topLevelPackages = $Packages }) }
                    @{ path = 'b'; frameworks = @(@{ topLevelPackages = $Packages }) }
                    @{ path = 'clean' }
                ) }
        }
        function New-Package($Id, $Latest) { @{ id = $Id; resolvedVersion = '1.0.0'; latestVersion = $Latest } }
        $holds = @(
            [pscustomobject]@{ id = 'NSwag.*'; kind = 'from-version'; from = '14.8.0' }
            [pscustomobject]@{ id = 'Major.Held'; kind = 'major' }
        )
    }

    It 'counts each package once, less those held from the version on offer' {
        $json = New-Report @(
            (New-Package 'Free' '1.1.0'), (New-Package 'NSwag.MSBuild' '14.8.0'),
            (New-Package 'NSwag.AspNetCore' '14.7.9'), (New-Package 'Major.Held' '1.2.0'),
            (New-Package 'Gone' 'Not found at the sources'))
        Get-OutdatedInPolicyCount -Json $json -Holds $holds | Should -Be 3
    }

    It 'is zero when no project lists anything' {
        Get-OutdatedInPolicyCount -Json '{"projects":[{"path":"a"}]}' -Holds $holds | Should -Be 0
    }

    It 'refuses <json> rather than reading it as nothing outdated' -ForEach @(
        @{ json = '{"problems":[{"level":"error","text":"boom"}]}' }
        @{ json = '{"projects":[]}' }
    ) {
        { Get-OutdatedInPolicyCount -Json $json -Holds $holds } | Should -Throw '*no usable result*'
    }
}

Describe 'what-is-due.ps1' {
    BeforeAll {
        $outdated = Join-Path $TestDrive 'outdated.json'
        Set-Content -LiteralPath $outdated -Value '{"projects":[{"path":"a"}]}'

        $checks = { param($conclusion) @(@{ conclusion = 'SUCCESS' }, @{ conclusion = $conclusion }) }
        $pr = { param($number, $labels, $rollup)
            @{ number = $number; labels = @($labels | ForEach-Object { @{ name = $_ } })
                statusCheckRollup = $rollup }
        }
        $open = ConvertTo-Json -Depth 6 -Compress @(
            & $pr 1 'maintenance:weekly' (& $checks 'FAILURE')
            & $pr 2 'maintenance:weekly' (& $checks '')
            & $pr 3 @('maintenance:security', 'maintenance:repair-attempted') (& $checks 'FAILURE')
            & $pr 4 'dependencies' (& $checks 'FAILURE')
            & $pr 5 'maintenance:security' @(@{ state = 'ERROR' })
        )

        # Replaces GhStub's `gh` with one that answers each read differently.
        function Invoke-Due([string]$Release = "'1.0.0'", [int]$Status = 200, [string]$Issue = '[]',
            [hashtable]$Labelled = @{}, [string]$Extra = '') {
            $replies = @{ weekly = '[]'; security = '[]'; 'post-release' = '[]' }
            foreach ($name in $Labelled.Keys) { $replies[$name] = $Labelled[$name] }
            $stubs = @"
function gh {
    `$global:LASTEXITCODE = 0
    switch ("`$(`$args[0]) `$(`$args[1])") {
        'pr list' {
            `$at = [array]::IndexOf(`$args, '--label')
            if (`$at -lt 0) { '$open' }
            elseif (`$args[`$at + 1] -eq 'maintenance:weekly') { '$($replies.weekly)' }
            elseif (`$args[`$at + 1] -eq 'maintenance:security') { '$($replies.security)' }
            else { '$($replies['post-release'])' }
        }
        'issue list' { '$Issue' }
        'run list' { '[{"createdAt":"2020-01-01T00:00:00Z"}]' }
        default { if (`$args[0] -ne 'api') { `$global:LASTEXITCODE = 1 } else { $Release } }
    }
}
function Invoke-WebRequest { [pscustomobject]@{ StatusCode = $Status } }
"@
            Invoke-WithGhStub -OutdatedPath $outdated -Command "$stubs`n& '$script' -Repo o/r $Extra"
        }
    }

    It 'judges the tree given as -TreeRoot, not the checkout the script is in' {
        $tree = Join-Path $TestDrive 'tree'
        $null = New-Item -ItemType Directory -Force (Join-Path $tree 'examples' 'A'),
            (Join-Path $tree 'scripts' 'maintenance')
        Set-Content (Join-Path $tree 'examples' 'A' 'intest.json') '{"intestVersion":"0.0.1"}'
        Set-Content (Join-Path $tree 'scripts' 'maintenance' 'holds.json') '[]'

        # The release equals this tree's examples, which no checkout of the repository pins.
        $r = Invoke-Due -Release "'0.0.1'" -Extra "-TreeRoot '$tree'"
        $r.ExitCode | Should -Be 0 -Because $r.Text
        ($r.Text | ConvertFrom-Json).Modes | Should -Be @('repair')
    }

    It 'prints the decision as JSON, and picks out the failing maintenance PRs' {
        $r = Invoke-Due -Release "'9.9.9'"
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $due = $r.Text | ConvertFrom-Json
        $due.Modes | Should -Be @('repair', 'post-release')
        $due.AuditStale | Should -BeTrue
        ($due.Reasons -join ' ') | Should -Match '#1, #5\b'
        $due.FailingMaintenancePrs | Should -Be @(1, 5)
        $due.LatestReleaseTag | Should -Be '9.9.9'
        $r.Text | Should -Match '"SecurityFindingKeys":\s*\[\]'
    }

    It 'feeds the audit issue and each labelled PR list into the decision' {
        $finding = { param($id, $project)
            [pscustomobject]@{ Project = $project; PackageId = $id; ResolvedVersion = '1.0.0'
                Kind = 'vulnerable'; Severity = 'high'; IsTransitive = $false; Alternative = ''
                AdvisoryUrl = "https://github.com/advisories/GHSA-$id" }
        }
        # One shipped and one fixture finding, both on main.
        $entries = @(Merge-AuditFindings -Main @(
                (& $finding 'ship' 'src/L/L.csproj'), (& $finding 'fix' 'samples/S/S.csproj')))
        $body = Format-AuditIssueBody -Entries $entries -MainSha abc -GeneratedAt ([datetime]'2027-01-01')
        $issue = ConvertTo-Json -Compress @(@{ body = $body })

        $r = Invoke-Due -Release "'9.9.9'" -Issue $issue
        $r.ExitCode | Should -Be 0 -Because $r.Text
        ($r.Text | ConvertFrom-Json).Modes | Should -Be @('security', 'repair', 'post-release', 'weekly')

        $r = Invoke-Due -Release "'9.9.9'" -Issue $issue -Labelled @{
            weekly         = '[{"createdAt":"2999-01-01T00:00:00Z"}]'
            security       = '[{"body":"<!-- finding:GHSA-ship|ship -->"}]'
            'post-release' = '[{"number":9}]'
        }
        $r.ExitCode | Should -Be 0 -Because $r.Text
        ($r.Text | ConvertFrom-Json).Modes | Should -Be @('repair')
    }

    It 'reads a 404 as no release yet' {
        $r = Invoke-Due -Release "`$global:LASTEXITCODE = 1; Write-Error 'gh: Not Found (HTTP 404)' -ErrorAction Continue"
        $r.ExitCode | Should -Be 0 -Because $r.Text
        ($r.Text | ConvertFrom-Json).Modes | Should -Be @('repair')
    }

    It 'is not due post-release while nuget.org answers 404' {
        $r = Invoke-Due -Release "'9.9.9'" -Status 404
        $r.ExitCode | Should -Be 0 -Because $r.Text
        ($r.Text | ConvertFrom-Json).Modes | Should -Be @('repair')
    }

    It 'fails, printing no JSON, when <why>' -ForEach @(
        @{ why = 'the release cannot be read'; with = @{ Release = '$global:LASTEXITCODE = 1' }
            message = 'latest release' }
        @{ why = 'nuget.org answers 500'; with = @{ Release = "'9.9.9'"; Status = 500 }; message = '500' }
        @{ why = 'the open issue has no marker'; with = @{ Issue = '[{"body":"edited by hand"}]' }
            message = 'marker' }
    ) {
        $r = Invoke-Due @with
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match $message
        $r.Text | Should -Not -Match '"Modes"'
    }

    It 'fails, printing no JSON, when <tool> fails' -ForEach @(
        @{ tool = 'gh' }, @{ tool = 'dotnet' }
    ) {
        $r = Invoke-WithGhStub -OutdatedPath $outdated -Command (
            "function $tool { `$global:LASTEXITCODE = 1 }; & '$script' -Repo o/r")
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match "$tool .* exited 1"
        $r.Text | Should -Not -Match '"Modes"'
    }
}
