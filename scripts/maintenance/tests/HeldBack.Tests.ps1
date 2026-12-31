#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Tests for Format-HeldBackChecklist and scripts/ci/held-back-review.ps1. The script is run as a child
# `pwsh -File` with -DryRun (no `gh` call) and -OutdatedJsonPath (no `dotnet` call), against a small
# tree written into TestDrive.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'Maintenance.psm1') -Force

    $script = Join-Path $PSScriptRoot '..' '..' 'ci' 'held-back-review.ps1'

    $tree = Join-Path $TestDrive 'tree'
    New-Item -ItemType Directory -Path (Join-Path $tree 'scripts' 'maintenance') | Out-Null
    Set-Content (Join-Path $tree 'scripts' 'maintenance' 'holds.json') `
        '[{ "id": "Held.*", "kind": "major", "liftWhen": "The moon turns blue." }]'
    Set-Content (Join-Path $tree 'global.json') '{ "sdk": { "version": "10.0.400" } }'
    $props = @'
<Project>
  <ItemGroup>
    <!-- Transitive pin for GHSA-aaaa-bbbb-cccc (high): a parent
         resolves an old one. -->
    <PackageVersion Include="Pinned.Lib" Version="18.1.2" />
  </ItemGroup>
</Project>
'@
    Set-Content (Join-Path $tree 'Directory.Packages.props') $props

    function New-Package($Id, $Resolved, $Latest) {
        @{ id = $Id; resolvedVersion = $Resolved; latestVersion = $Latest }
    }

    function New-Report([hashtable]$Body) {
        $path = Join-Path $TestDrive "$([guid]::NewGuid()).json"
        ConvertTo-Json -InputObject $Body -Depth 8 | Set-Content -LiteralPath $path
        $path
    }

    function Invoke-Review([string[]]$Arguments, [string]$Root = $tree) {
        $text = & pwsh -NoProfile -File $script -TreeRoot $Root -DryRun @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = $text -join "`n" }
    }

    # Two projects, so that the same package is seen twice; one project with nothing outdated.
    $outdated = New-Report @{
        version  = 1
        projects = @(
            @{ path = 'a.csproj'; frameworks = @(@{ topLevelPackages = @(
                            (New-Package 'Major.Lib' '1.2.0' '3.0.0')
                            (New-Package 'Minor.Lib' '1.0.0' '1.9.0')
                            (New-Package 'Gone.Lib' '1.0.0' 'Not found at the sources')
                        ) }) }
            @{ path = 'b.csproj'; frameworks = @(@{ topLevelPackages = @(
                            (New-Package 'Major.Lib' '1.2.0' '3.0.0')
                        ) }) }
            @{ path = 'c.csproj' }
        )
    }
}

Describe 'Format-HeldBackChecklist' {
    BeforeAll {
        $text = Format-HeldBackChecklist -Quarter '2027-Q1' -SdkPin '10.0.400' `
            -Holds @(
            [pscustomobject]@{ id = 'A.*'; kind = 'major'; liftWhen = 'When A.' }
            [pscustomobject]@{ id = 'B'; kind = 'from-version'; liftWhen = 'When B.' }
        ) `
            -MajorsAvailable @(
            [pscustomobject]@{ Id = 'C'; Current = '1.0.0'; Latest = '2.0.0' }
            [pscustomobject]@{ Id = 'D'; Current = '3.1.0'; Latest = '4.0.0' }
        ) `
            -TransitivePins 'E 1.0.0 (GHSA-1)', 'F 2.0.0 (GHSA-2)'
        $items = @($text -split "`n" | Where-Object { $_ -like '- `[ `] *' })
    }

    It 'has one unchecked item per hold, showing its liftWhen' {
        # A backtick is -like's escape character: `` is a literal backtick, `* a literal asterisk.
        @($items -like '*``A.`*``*When A.') | Should -HaveCount 1
        @($items -like '*``B``*When B.') | Should -HaveCount 1
    }

    It 'has one unchecked item per available major' {
        @($items -like '*``C``*1.0.0*2.0.0*') | Should -HaveCount 1
        @($items -like '*``D``*3.1.0*4.0.0*') | Should -HaveCount 1
    }

    It 'has the SDK pin' {
        @($items -like '*10.0.400*') | Should -HaveCount 1
    }

    It 'has one item per transitive pin' {
        @($items -like '*E 1.0.0 (GHSA-1)*') | Should -HaveCount 1
        @($items -like '*F 2.0.0 (GHSA-2)*') | Should -HaveCount 1
    }

    It 'has the fixed item <_> verbatim' -ForEach @(
        '`nuget-release` still has a required reviewer'
        'the `InTest` ID-prefix reservation'
        'the audit workflow is enabled and ran this week'
        'the scheduled routine ran this week'
    ) {
        $items | Should -Contain "- [ ] $_"
    }

    It 'renders with nothing held, outdated or pinned' {
        $empty = Format-HeldBackChecklist -Quarter '2027-Q1' -SdkPin '10.0.400'
        $empty | Should -Match 'ran this week'
    }
}

Describe 'held-back-review.ps1' {
    It 'prints the title and the checklist for the tree' {
        $run = Invoke-Review '-Quarter', '2027-Q1', '-OutdatedJsonPath', $outdated
        $run.ExitCode | Should -Be 0 -Because $run.Text
        $run.Text | Should -Match 'Held-back review: 2027-Q1'
        $run.Text | Should -Match 'The moon turns blue\.'
        $run.Text | Should -Match '10\.0\.400'
        $run.Text | Should -Match 'Pinned\.Lib 18\.1\.2 \(GHSA-aaaa-bbbb-cccc\)'
    }

    It 'lists a package with a newer major once, and nothing else' {
        $run = Invoke-Review '-Quarter', '2027-Q1', '-OutdatedJsonPath', $outdated
        @($run.Text -split "`n" | Select-String 'Major\.Lib') | Should -HaveCount 1
        $run.Text | Should -Match 'Major\.Lib` 1\.2\.0 -> 3\.0\.0'
        $run.Text | Should -Not -Match 'Minor\.Lib|Gone\.Lib'
    }

    It 'takes the quarter from the UTC date' {
        $before = [datetime]::UtcNow
        $run = Invoke-Review '-OutdatedJsonPath', $outdated
        $expected = '{0}-Q{1}' -f $before.Year, [math]::Ceiling($before.Month / 3)
        $run.Text | Should -Match "Held-back review: $expected"
    }

    It 'fails when dotnet list could not read the projects' {
        $bad = New-Report @{ version = 1; problems = @(@{ level = 'error'; text = 'restore broke' }) }
        $run = Invoke-Review '-OutdatedJsonPath', $bad
        $run.ExitCode | Should -Not -Be 0
        $run.Text | Should -Match 'restore broke'
    }

    It 'fails when a transitive pin comment has no package version after it' {
        $broken = Join-Path $TestDrive 'broken'
        Copy-Item -Recurse $tree $broken
        Set-Content (Join-Path $broken 'Directory.Packages.props') `
            '<Project><!-- Transitive pin for GHSA-aaaa-bbbb-cccc: gone. --></Project>'
        $run = Invoke-Review '-OutdatedJsonPath', $outdated -Root $broken
        $run.ExitCode | Should -Not -Be 0
        $run.Text | Should -Match 'transitive pin'
    }
}
