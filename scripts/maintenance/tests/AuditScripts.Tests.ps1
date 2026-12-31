#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Tests for scripts/ci/dependency-audit.ps1 and dependency-audit-issue.ps1, each run as a child
# `pwsh -File` the way the workflow's steps run them, so that exit codes are the real ones.
#
# No network and no GitHub: GH_TOKEN and GITHUB_TOKEN are removed for the children, and every issue
# script call passes -DryRun, under which a missing GH_TOKEN means no `gh` call at all.
#
# Every failure test also matches the message: `pwsh -File` on a script that does not exist exits
# non-zero too, so the exit code alone would pass for the wrong reason.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'Maintenance.psm1') -Force

    $repo = Join-Path $PSScriptRoot '..' '..' '..'
    $auditScript = Join-Path $repo 'scripts/ci/dependency-audit.ps1'
    $issueScript = Join-Path $repo 'scripts/ci/dependency-audit-issue.ps1'
    $init = Join-Path $repo 'src/InTest.Cli/Commands/InitCommand.cs'

    $savedTokens = @{ GH_TOKEN = $env:GH_TOKEN; GITHUB_TOKEN = $env:GITHUB_TOKEN }
    Remove-Item Env:GH_TOKEN, Env:GITHUB_TOKEN -ErrorAction SilentlyContinue

    function Invoke-Issue([string[]]$Arguments) {
        $text = & pwsh -NoProfile -File $issueScript @Arguments -MainSha abc1234 -Repo o/r `
            -InitCommandPath $init -DryRun 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = $text -join "`n" }
    }

    function Write-Findings([string]$Name, [object[]]$Findings) {
        $path = Join-Path $TestDrive $Name
        ConvertTo-Json -InputObject @($Findings) -Depth 5 | Set-Content -LiteralPath $path
        $path
    }

    function New-Finding($PackageId, $Project = 'samples/S/S.csproj',
        $Url = "https://github.com/advisories/GHSA-aaaa-bbbb-cccc") {
        [pscustomobject]@{
            Ref = 'main'; Project = $Project; PackageId = $PackageId; ResolvedVersion = '1.0.0'
            Kind = 'vulnerable'; Severity = 'high'; AdvisoryUrl = $Url; IsTransitive = $false
            Alternative = ''
        }
    }

    # The body a previous run would have left on the issue.
    function New-IssueBody([object[]]$Main = @(), [object[]]$Tag = @(), $FirstSeen) {
        $entries = @(Merge-AuditFindings -Main $Main -Tag $Tag -ScaffoldPinIds @())
        foreach ($entry in $entries) { $entry.FirstSeen = $FirstSeen }
        Format-AuditIssueBody -Entries $entries -MainSha old -TagName '1.0.0' `
            -GeneratedAt ([datetime]'2026-12-01')
    }

    # Real recorded `dotnet list` output (see Audit.Tests.ps1), turned into a findings file.
    $recorded = Get-Content -Raw (Join-Path $PSScriptRoot 'fixtures' 'vulnerable-sln.json')
    $twoFixture = Write-Findings 'two.json' @(ConvertFrom-PackageListJson -Json $recorded `
            -Kind vulnerable -TreeRoot 'C:/work/intest-65957a7' -Ref main)
    $none = Write-Findings 'none.json' @()
}

AfterAll {
    foreach ($name in $savedTokens.Keys) {
        if ($savedTokens[$name]) { Set-Item "Env:$name" $savedTokens[$name] }
    }
}

Describe 'dependency-audit.ps1' {
    It 'fails and writes nothing when the tree cannot be restored <switches>' -ForEach @(
        @{ switches = @() }, @{ switches = @('-SkipExamples') }
    ) {
        $empty = New-Item -ItemType Directory -Force -Path (Join-Path $TestDrive 'empty')
        $out = Join-Path $TestDrive 'findings.json'
        $text = & pwsh -NoProfile -File $auditScript -TreeRoot $empty.FullName -Ref main `
            -OutputPath $out @switches 2>&1
        $LASTEXITCODE | Should -Not -Be 0
        ($text -join "`n") | Should -Match 'dotnet restore InTest\.sln exited'
        Test-Path $out | Should -BeFalse
    }
}

Describe 'dependency-audit-issue.ps1' {
    It 'refuses a findings file that does not exist rather than reading it as empty' {
        $r = Invoke-Issue '-MainFindings', (Join-Path $TestDrive 'missing.json')
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match 'Findings file not found'
    }

    It 'refuses an empty findings file rather than reading it as no findings' {
        $blank = Join-Path $TestDrive 'blank.json'
        New-Item -ItemType File -Path $blank | Out-Null
        $r = Invoke-Issue '-MainFindings', $blank
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match 'is not a JSON array'
    }

    It 'refuses a tag name with no findings for it' {
        $r = Invoke-Issue '-MainFindings', $none, '-TagName', '1.0.0'
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match 'go together'
    }

    It 'audits main only and says so when there is no tag' {
        $r = Invoke-Issue '-MainFindings', $twoFixture
        $r.ExitCode | Should -Be 0
        $r.Text | Should -Match 'Action: create'
        $r.Text | Should -Match 'Entries: 2'
        $r.Text | Should -Match 'No release tag was audited'
    }

    It 'lists a finding whose advisory date cannot be fetched' {
        $odd = Write-Findings 'odd.json' @(New-Finding 'P' -Url 'https://example.test/advisory/1')
        $r = Invoke-Issue '-MainFindings', $odd
        $r.ExitCode | Should -Be 0
        $r.Text | Should -Match '1\|P \| fixture \| open \| published: unknown'
    }

    It 'would close the issue only when both refs are clean' {
        $clean = '-MainFindings', $none, '-TagFindings', $none, '-TagName', '1.0.0'
        $open = New-IssueBody -Main @(New-Finding 'P')
        (Invoke-Issue ($clean + '-ExistingIssueBody' + $open)).Text | Should -Match 'Action: close'
        (Invoke-Issue $clean).Text | Should -Match 'Action: none'
        $dirty = '-MainFindings', $none, '-TagFindings', $twoFixture, '-TagName', '1.0.0'
        (Invoke-Issue ($dirty + '-ExistingIssueBody' + $open)).Text | Should -Not -Match 'Action: close'
    }

    # Review Focus 4, over three runs: A is only in the release, B is in the release and on main.
    It 'keeps release findings while the release cannot be audited, and never closes over them' {
        $firstSeen = [datetime]'2026-12-03'
        $onMain = New-Finding 'B'
        $run1 = New-IssueBody -Main @($onMain) -FirstSeen $firstSeen `
            -Tag @((New-Finding 'A'), (New-Finding 'B' -Project 'src/L/L.csproj'))
        $mainHasB = Write-Findings 'b.json' @($onMain)

        $run2 = Invoke-Issue '-MainFindings', $mainHasB, '-ExistingIssueBody', $run1
        $run2.Text | Should -Match 'Action: update'
        $run2.Text | Should -Match 'No release tag was audited'
        $run2.Text | Should -Match 'last known state'
        $entries = Read-AuditIssueMarker -Body $run2.Text
        $a = $entries | Where-Object PackageId -EQ 'A'
        $a.State | Should -Be 'fixed-on-main-unreleased'
        $a.FirstSeen | Should -Be $firstSeen
        $b = $entries | Where-Object PackageId -EQ 'B'
        $b.State | Should -Be 'open'
        $b.OnTag | Should -BeTrue
        $b.Classification | Should -Be 'shipped'

        $mainHasC = Write-Findings 'bc.json' @($onMain, (New-Finding 'C'))
        $added = Invoke-Issue '-MainFindings', $mainHasC, '-ExistingIssueBody', $run1
        $added.Text | Should -Match 'Action: comment'
        $added.Text | Should -Match '- `GHSA-aaaa-bbbb-cccc\|C`'
        $added.Text | Should -Not -Match '- `GHSA-aaaa-bbbb-cccc\|A`'

        $run3 = Invoke-Issue '-MainFindings', $none, '-ExistingIssueBody', $run2.Text
        $run3.Text | Should -Match 'Action: update'
        $entries = Read-AuditIssueMarker -Body $run3.Text
        $entries.PackageId | Sort-Object | Should -Be @('A', 'B')
        $entries.State | Should -Be @('fixed-on-main-unreleased', 'fixed-on-main-unreleased')
        $entries.FirstSeen | Should -Be @($firstSeen, $firstSeen)
    }

    It 'still closes with no tag when the open issue lists no release finding' {
        $open = New-IssueBody -Main @(New-Finding 'P')
        $r = Invoke-Issue '-MainFindings', $none, '-ExistingIssueBody', $open
        $r.Text | Should -Match 'Action: close'
        $r.Text | Should -Not -Match 'last known state'
    }

    It 'comments only about new findings and keeps the first-seen date of old ones' {
        $old = New-Finding 'Old'
        $open = New-IssueBody -Main @($old) -FirstSeen ([datetime]'2026-12-03')
        $same = Write-Findings 'old.json' @($old)
        $more = Write-Findings 'more.json' @($old, (New-Finding 'New'))

        $unchanged = Invoke-Issue '-MainFindings', $same, '-ExistingIssueBody', $open
        $unchanged.Text | Should -Match 'Action: update'

        $added = Invoke-Issue '-MainFindings', $more, '-ExistingIssueBody', $open
        $added.Text | Should -Match 'Action: comment'
        $added.Text | Should -Match '- `GHSA-aaaa-bbbb-cccc\|New`'
        $added.Text | Should -Not -Match '- `GHSA-aaaa-bbbb-cccc\|Old`'
        $entries = Read-AuditIssueMarker -Body $added.Text
        ($entries | Where-Object PackageId -EQ 'Old').FirstSeen |
            Should -Be ([datetime]'2026-12-03')
        ($entries | Where-Object PackageId -EQ 'New').FirstSeen |
            Should -BeGreaterThan ([datetime]'2026-12-03')
    }

    # The reading half of the `gh` path, against a function that shadows the real `gh`. GH_TOKEN is a
    # dummy and -DryRun stays on, so even a real `gh` could write nothing.
    It 'fails on a failed gh read, and lists a finding whose date gh cannot give' {
        $findings = Write-Findings 'gh.json' @(New-Finding 'P')
        $command = {
            param($Stub)
            "`$env:GH_TOKEN = 'dummy'; function gh { $Stub }; " +
            "& '$issueScript' -MainFindings '$findings' -MainSha abc -Repo o/r " +
            "-InitCommandPath '$init' -DryRun"
        }

        $text = & pwsh -NoProfile -Command (& $command '$global:LASTEXITCODE = 1') 2>&1
        $LASTEXITCODE | Should -Not -Be 0
        ($text -join "`n") | Should -Match 'gh issue list exited 1'

        $stub = 'if ($args[0] -eq ''api'') { $global:LASTEXITCODE = 1 } ' +
        'else { $global:LASTEXITCODE = 0; ''[]'' }'
        $text = (& pwsh -NoProfile -Command (& $command $stub) 2>&1) -join "`n"
        $text | Should -Match 'Action: create'
        $text | Should -Match 'GHSA-aaaa-bbbb-cccc\|P \| fixture \| open \| published: unknown'
    }

    It 'fails instead of sending a body GitHub would refuse' {
        $many = Write-Findings 'many.json' @(1..300 | ForEach-Object { New-Finding "Package$_" })
        $r = Invoke-Issue '-MainFindings', $many
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match '65536'
    }
}
