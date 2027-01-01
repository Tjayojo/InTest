#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Tests for scripts/ci/dependency-audit.ps1 and dependency-audit-issue.ps1, each run as a child
# `pwsh -File` the way the workflow's steps run them, so that exit codes are the real ones.
#
# No network and no GitHub: GH_TOKEN and GITHUB_TOKEN are removed for the children, and every issue
# script call passes -DryRun, under which a missing GH_TOKEN means no `gh` call at all. The write
# path, without -DryRun, is run only through GhStub.ps1.
#
# Every failure test also matches the message: `pwsh -File` on a script that does not exist exits
# non-zero too, so the exit code alone would pass for the wrong reason.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'Maintenance.psm1') -Force
    . (Join-Path $PSScriptRoot 'GhStub.ps1')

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
        $shipped = Write-Findings 'shipped.json' @(New-Finding 'Q' -Project 'src/L/L.csproj')
        $dirty = '-MainFindings', $none, '-TagFindings', $shipped, '-TagName', '1.0.0'
        (Invoke-Issue ($dirty + '-ExistingIssueBody' + $open)).Text | Should -Match 'Action: comment'
        # [tag-only-fixture-is-noise]
        $noise = '-MainFindings', $none, '-TagFindings', $twoFixture, '-TagName', '1.0.0'
        (Invoke-Issue ($noise + '-ExistingIssueBody' + $open)).Text | Should -Match 'Action: close'
    }

    It 'rewrites, not closes, an issue with no readable marker while no tag is audited' {
        $r = Invoke-Issue '-MainFindings', $none, '-ExistingIssueBody', 'edited by hand'
        $r.Text | Should -Match 'Action: update'
        $r.Text | Should -Match 'No release tag was audited'
        $r.Text | Should -Match '<!-- intest-audit:v1 '

        $tagged = '-MainFindings', $none, '-TagFindings', $none, '-TagName', '1.0.0'
        (Invoke-Issue ($tagged + '-ExistingIssueBody' + 'edited by hand')).Text |
            Should -Match 'Action: close'
    }

    It 'comments when a listed finding changes from fixture to shipped' {
        $open = New-IssueBody -Main @(New-Finding 'P')
        $now = Write-Findings 'class.json' @(New-Finding 'P' -Project 'src/L/L.csproj')
        $r = Invoke-Issue '-MainFindings', $now, '-ExistingIssueBody', $open
        $r.Text | Should -Match 'Action: comment'
        $r.Text | Should -Match '- `GHSA-aaaa-bbbb-cccc\|P` .*changed class from fixture to shipped'
    }

    It 'carries only shipped release findings, with their versions' {
        $deep = New-Finding 'Deep' -Project 'src/L/L.csproj'
        $deep.IsTransitive = $true
        $open = New-IssueBody -Tag @($deep)
        # A marker from before the fixture rule could still list a tag-only fixture entry.
        $stale = [pscustomobject]@{
            Key = 'GHSA-s|Stale'; PackageId = 'Stale'; Kind = 'vulnerable'; Severity = 'high'
            AdvisoryUrl = ''; Alternative = ''; Classification = 'fixture'; OnMain = $false
            OnTag = $true; Projects = @('samples/S/S.csproj'); FirstSeen = $null
            State = 'fixed-on-main-unreleased'; Versions = @('1.0.0'); IsTransitive = $false
        }
        $listed = Read-AuditIssueMarker -Body $open
        $entries = @($listed) + $stale
        $open = Format-AuditIssueBody -Entries $entries -MainSha old -GeneratedAt ([datetime]'2026-12-01')

        $r = Invoke-Issue '-MainFindings', $none, '-ExistingIssueBody', $open
        $read = Read-AuditIssueMarker -Body $r.Text
        $read.PackageId | Should -Be @('Deep')
        $read[0].Versions | Should -Be @('1.0.0')
        $read[0].IsTransitive | Should -BeTrue
    }

    # Review Focus 4, over three runs: A is only in the release, B is in the release and on main.
    It 'keeps release findings while the release cannot be audited, and never closes over them' {
        $firstSeen = [datetime]'2026-12-03'
        $onMain = New-Finding 'B'
        $run1 = New-IssueBody -Main @($onMain) -FirstSeen $firstSeen `
            -Tag @((New-Finding 'A' -Project 'src/L/L.csproj'), (New-Finding 'B' -Project 'src/L/L.csproj'))
        $mainHasB = Write-Findings 'b.json' @($onMain)

        $run2 = Invoke-Issue '-MainFindings', $mainHasB, '-ExistingIssueBody', $run1
        $run2.Text | Should -Match 'Action: update'
        $run2.Text | Should -Match 'No release tag was audited'
        $run2.Text | Should -Match 'last known state'
        $entries = Read-AuditIssueMarker -Body $run2.Text
        $a = $entries | Where-Object PackageId -EQ 'A'
        $a.State | Should -Be 'fixed-on-main-unreleased'
        $a.FirstSeen | Should -Be $firstSeen
        # Carried from a release nobody re-checked, so no longer on main anywhere.
        # -Be, not -BeFalse: a missing property must fail this.
        $a.OnMainOutsideExamples | Should -Be $false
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

    Context 'writing, against a stub gh' {
        BeforeAll {
            $one = Write-Findings 'w-one.json' @(New-Finding 'P')
            $two = Write-Findings 'w-two.json' @((New-Finding 'P'), (New-Finding 'New'))

            function Invoke-Write([string]$Main, [string]$IssueBody, [switch]$Tagged) {
                $reply = $IssueBody ?
                    (ConvertTo-Json -InputObject @(@{ number = 7; body = $IssueBody })) : '[]'
                $tag = $Tagged ? "-TagFindings '$none' -TagName '1.0.0'" : ''
                Invoke-WithGhStub -ListReply $reply -Command (
                    "& '$issueScript' -MainFindings '$Main' $tag -MainSha abc -Repo o/r " +
                    "-InitCommandPath '$init'")
            }
        }

        It 'creates the label, then the issue with that label' {
            $r = Invoke-Write $one
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r.Verbs | Should -Be @('issue list', "api advisories/GHSA-aaaa-bbbb-cccc", 'label create',
                'issue create')
            $r.Calls[2].args | Should -Be @('label', 'create', 'dependency-audit', '--force', '--repo', 'o/r')
            $r.Calls[3].args | Should -Be @('issue', 'create', '--repo', 'o/r', '--title',
                'Dependency audit', '--label', 'dependency-audit', '--body-file', '-')
            $r.Calls[3].stdin | Should -Match '<!-- intest-audit:v1 '
        }

        It 'posts the comment before editing the body when a finding is new' {
            $r = Invoke-Write $two (New-IssueBody -Main @(New-Finding 'P'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $writes = @($r.Calls | Where-Object { $_.args[0] -eq 'issue' -and $_.args[1] -ne 'list' })
            $writes[0].args | Should -Be @('issue', 'comment', '7', '--repo', 'o/r', '--body-file', '-')
            $writes[0].stdin | Should -Match 'New since the last run'
            $writes[1].args | Should -Be @('issue', 'edit', '7', '--repo', 'o/r', '--body-file', '-')
            $writes[1].stdin | Should -Match '<!-- intest-audit:v1 '
            $writes.Count | Should -Be 2
        }

        It 'edits without a comment when nothing is new' {
            $r = Invoke-Write $one (New-IssueBody -Main @(New-Finding 'P'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r.Verbs | Should -Be @('issue list', "api advisories/GHSA-aaaa-bbbb-cccc", 'issue edit')
        }

        It 'closes with a comment when everything is clean' {
            $r = Invoke-Write $none (New-IssueBody -Main @(New-Finding 'P')) -Tagged
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r.Verbs | Should -Be @('issue list', 'issue close')
            $r.Calls[1].args[0..5] | Should -Be @('issue', 'close', '7', '--repo', 'o/r', '--comment')
            $r.Calls[1].args[6] | Should -Match 'both clean'
        }

        It 'treats empty gh issue list output as a failed read, and writes nothing' {
            $r = Invoke-WithGhStub -ListReply '' -Command (
                "& '$issueScript' -MainFindings '$one' -MainSha abc -Repo o/r -InitCommandPath '$init'")
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match 'gh issue list printed nothing'
            $r.Verbs | Should -Be @('issue list')
        }
    }

    It 'fails instead of sending a body GitHub would refuse' {
        $many = Write-Findings 'many.json' @(1..300 | ForEach-Object { New-Finding "Package$_" })
        $r = Invoke-Issue '-MainFindings', $many
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match '65536'
    }
}
