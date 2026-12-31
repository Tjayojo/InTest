#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Tests for ../Maintenance.psm1, the dependency audit's logic ([pester-for-scripts]).
#
# fixtures/*.json are recorded, not hand-written: `dotnet list InTest.sln package` with
# --vulnerable or --deprecated, plus `--include-transitive --no-restore --format json`, in a
# worktree at 65957a7 after `dotnet restore -p:NuGetAudit=false` (clean-project.json is the same
# command against src/InTest.Runtime alone). --no-restore is required: measured, without it the
# implicit restore fails on the advisories and the output is only a "problems" entry.
# The recorded tree has no deprecation that names a replacement, so the one test needing
# "alternativePackage" hand-writes its JSON below; that key's shape is not verified by a recording.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'Maintenance.psm1') -Force

    function Read-Fixture([string]$Name) {
        Get-Content -Raw (Join-Path $PSScriptRoot 'fixtures' $Name)
    }

    function New-Finding {
        param($Project, $PackageId, $Ref = 'main', $Severity = 'high', $Kind = 'vulnerable',
            $Ghsa = 'GHSA-aaaa-bbbb-cccc', $Alternative = '')

        [pscustomobject]@{
            Ref             = $Ref
            Project         = $Project
            PackageId       = $PackageId
            ResolvedVersion = '1.0.0'
            Kind            = $Kind
            Severity        = $Severity
            AdvisoryUrl     = $Kind -eq 'deprecated' ? '' : "https://github.com/advisories/$Ghsa"
            IsTransitive    = $false
            Alternative     = $Alternative
        }
    }

    function New-Entry {
        param($Classification = 'shipped', $Severity = 'high', $Kind = 'vulnerable',
            $Alternative = '', $FirstSeen = $null, $PackageId = 'P', $Key = 'GHSA-x|P')

        [pscustomobject]@{
            Key            = $Key
            PackageId      = $PackageId
            Kind           = $Kind
            Severity       = $Severity
            AdvisoryUrl    = ''
            Alternative    = $Alternative
            Classification = $Classification
            OnMain         = $true
            OnTag          = $false
            Projects       = @('src/A/A.csproj')
            FirstSeen      = $FirstSeen
            State          = 'open'
        }
    }

    # The fixtures are real recordings from a worktree at 65957a7, with its machine-specific tree root
    # substituted by this neutral one (`dotnet list` writes absolute project paths).
    $root = 'C:/work/intest-65957a7'
    $vulnerable = Read-Fixture 'vulnerable-sln.json'
    $clean = Read-Fixture 'clean-project.json'
    $deprecated = Read-Fixture 'deprecated.json'
}

Describe 'ConvertFrom-PackageListJson' {
    It 'reads two fixture findings from the pre-fix tree' {
        $f = ConvertFrom-PackageListJson -Json $vulnerable -Kind vulnerable -TreeRoot $root -Ref main
        ($f.PackageId | Sort-Object -Unique) | Should -Be @('Microsoft.Bcl.Cryptography', 'YamlDotNet')
        $f | ForEach-Object { $_.Severity | Should -Be 'high' }
        $f | ForEach-Object { Get-FindingClassification $_ -ScaffoldPinIds @() | Should -Be 'fixture' }
    }

    It 'fills every Finding property' {
        $f = @(ConvertFrom-PackageListJson -Json $vulnerable -Kind vulnerable -TreeRoot $root -Ref v1)
        $yaml = $f | Where-Object PackageId -EQ 'YamlDotNet'
        $yaml.Ref | Should -Be 'v1'
        $yaml.Project | Should -Be 'samples/Inventory.Api/Inventory.Api.csproj'
        $yaml.ResolvedVersion | Should -Be '16.3.0'
        $yaml.Kind | Should -Be 'vulnerable'
        $yaml.AdvisoryUrl | Should -Be 'https://github.com/advisories/GHSA-r5w3-c3gf-w53h'
        $yaml.IsTransitive | Should -BeTrue
        $yaml.Alternative | Should -Be ''
    }

    It 'reads a clean project as no findings, not an error' {
        @(ConvertFrom-PackageListJson -Json $clean -Kind vulnerable -TreeRoot $root -Ref main).Count |
            Should -Be 0
    }

    It 'reads recorded deprecations, top-level and transitive' {
        $f = @(ConvertFrom-PackageListJson -Json $deprecated -Kind deprecated -TreeRoot $root -Ref main)
        $duende = $f | Where-Object PackageId -EQ 'Duende.IdentityServer'
        $duende.Project | Should -Be 'samples/Identity.Server/Identity.Server.csproj'
        $duende.Severity | Should -Be 'n/a'
        $duende.AdvisoryUrl | Should -Be ''
        $duende.Alternative | Should -Be ''
        $duende.IsTransitive | Should -BeFalse
        @($f | Where-Object PackageId -EQ 'Microsoft.Testing.Platform')[0].IsTransitive | Should -BeTrue
    }

    It 'reads the replacement a deprecation names, from backslashed paths' {
        $json = @'
{ "version": 1, "projects": [ { "path": "C:\\t\\src\\A\\A.csproj", "frameworks": [ {
  "framework": "net10.0", "topLevelPackages": [ { "id": "Old", "resolvedVersion": "1.0.0",
  "deprecationReasons": [ "Legacy" ],
  "alternativePackage": { "id": "New", "versionRange": ">= 2.0.0" } } ] } ] } ] }
'@
        $f = @(ConvertFrom-PackageListJson -Json $json -Kind deprecated -TreeRoot 'C:\t\' -Ref main)
        $f[0].Project | Should -Be 'src/A/A.csproj'
        $f[0].Alternative | Should -Be 'New'
    }

    It 'throws on a failed restore instead of reporting no findings' {
        $json = '{ "version": 1, "problems": [ { "text": "Restore failed.", "level": "error" } ] }'
        { ConvertFrom-PackageListJson -Json $json -Kind vulnerable -TreeRoot $root -Ref main } |
            Should -Throw '*Restore failed.*'
    }

    It 'throws when the report covers no project, rather than reading it as clean' {
        $json = '{ "version": 1, "projects": [] }'
        { ConvertFrom-PackageListJson -Json $json -Kind vulnerable -TreeRoot $root -Ref main } |
            Should -Throw '*no usable result*'
    }

    It 'throws when a project is outside TreeRoot' {
        { ConvertFrom-PackageListJson -Json $clean -Kind vulnerable -TreeRoot 'D:/elsewhere' -Ref main } |
            Should -Throw '*not under*'
    }
}

Describe 'Get-FindingClassification' {
    It 'classifies a src project as shipped' {
        Get-FindingClassification (New-Finding 'src/A/A.csproj' 'Any') -ScaffoldPinIds @() |
            Should -Be 'shipped'
    }

    It 'classifies a scaffold pin as shipped even in a tests project' {
        Get-FindingClassification (New-Finding 'tests/X/X.csproj' 'NUnit') -ScaffoldPinIds @('NUnit') |
            Should -Be 'shipped'
    }
}

Describe 'Merge-AuditFindings' {
    It 'keeps shipped when a package is vulnerable in src and in a sample, in either order' {
        $src = New-Finding 'src/A/A.csproj' 'P'
        $sample = New-Finding 'samples/S/S.csproj' 'P'
        foreach ($order in @(@($src, $sample), @($sample, $src))) {
            $e = @(Merge-AuditFindings -Main $order -Tag @() -ScaffoldPinIds @())
            $e.Count | Should -Be 1
            $e[0].Classification | Should -Be 'shipped'
            $e[0].Projects | Should -Be @('samples/S/S.csproj', 'src/A/A.csproj')
        }
    }

    It 'collapses one advisory across several projects into one entry' {
        $main = @(
            New-Finding 'samples/A/A.csproj' 'P'
            New-Finding 'samples/B/B.csproj' 'P'
            New-Finding 'samples/A/A.csproj' 'P'
        )
        $e = @(Merge-AuditFindings -Main $main -Tag @() -ScaffoldPinIds @())
        $e.Count | Should -Be 1
        $e[0].Key | Should -Be 'GHSA-aaaa-bbbb-cccc|P'
        $e[0].Projects | Should -Be @('samples/A/A.csproj', 'samples/B/B.csproj')
        $e[0].Classification | Should -Be 'fixture'
        $e[0].State | Should -Be 'open'
        $e[0].OnMain | Should -BeTrue
        $e[0].OnTag | Should -BeFalse
        $e[0].FirstSeen | Should -BeNullOrEmpty
        $e[0].PSObject.Properties.Name | Should -Contain 'FirstSeen'
    }

    It 'keeps two advisories on one package apart, and keys a deprecation by package' {
        $main = @(
            New-Finding 'src/A/A.csproj' 'P' -Ghsa 'GHSA-1'
            New-Finding 'src/A/A.csproj' 'P' -Ghsa 'GHSA-2'
            New-Finding 'src/A/A.csproj' 'P' -Kind deprecated -Severity 'n/a'
        )
        (Merge-AuditFindings -Main $main -ScaffoldPinIds @()).Key |
            Should -Be @('deprecated|P', 'GHSA-1|P', 'GHSA-2|P')
    }

    It 'marks an entry on the tag but not on main as fixed-on-main-unreleased' {
        $tag = New-Finding 'src/A/A.csproj' 'P' -Ref 'v1.0.0'
        $e = @(Merge-AuditFindings -Main @() -Tag @($tag) -ScaffoldPinIds @())
        $e[0].State | Should -Be 'fixed-on-main-unreleased'
        $e[0].OnMain | Should -BeFalse
        $e[0].OnTag | Should -BeTrue
    }

    It 'drops a fixture finding that only the release still has, keeping a shipped one' {
        $tag = @(
            New-Finding 'samples/S/S.csproj' 'Fix' -Ref 'v1.0.0'
            New-Finding 'src/A/A.csproj' 'Ship' -Ref 'v1.0.0'
            New-Finding 'samples/S/S.csproj' 'Ship' -Ref 'v1.0.0'
        )
        $e = @(Merge-AuditFindings -Main @() -Tag $tag -ScaffoldPinIds @())
        $e.PackageId | Should -Be @('Ship')
        $e[0].Classification | Should -Be 'shipped'
        $e[0].Projects | Should -Be @('samples/S/S.csproj', 'src/A/A.csproj')
    }

    It 'classifies a scaffold pin found only in tests as shipped' {
        $main = New-Finding 'tests/X/X.csproj' 'NUnit'
        (Merge-AuditFindings -Main @($main) -ScaffoldPinIds @('NUnit')).Classification |
            Should -Be 'shipped'
    }

    It 'keeps the distinct resolved versions, and is transitive only if every finding is' {
        $main = @(
            New-Finding 'src/A/A.csproj' 'P'
            New-Finding 'src/B/B.csproj' 'P'
            New-Finding 'src/C/C.csproj' 'P'
        )
        $main[0].ResolvedVersion = '2.0.0'
        $main | ForEach-Object { $_.IsTransitive = $true }
        $e = Merge-AuditFindings -Main $main -ScaffoldPinIds @()
        $e.Versions | Should -Be @('1.0.0', '2.0.0')
        , $e.Versions | Should -BeOfType [string[]]
        $e.IsTransitive | Should -BeTrue

        $main[1].IsTransitive = $false
        (Merge-AuditFindings -Main $main -ScaffoldPinIds @()).IsTransitive | Should -BeFalse
    }

    It 'sets OnMainOutsideExamples <expected> for main in <main> and the tag in <tag>' -ForEach @(
        @{ main = @('src/A/A.csproj'); tag = @(); expected = $true }
        @{ main = @('examples/E/E.csproj'); tag = @(); expected = $false }
        @{ main = @('examples/E/E.csproj', 'samples/S/S.csproj'); tag = @(); expected = $true }
        # The tag's copy is not on main.
        @{ main = @('examples/E/E.csproj'); tag = @('src/A/A.csproj'); expected = $false }
    ) {
        $onMain = @($main | ForEach-Object { New-Finding $_ 'P' })
        $onTag = @($tag | ForEach-Object { New-Finding $_ 'P' -Ref 'v1.0.0' })
        $e = Merge-AuditFindings -Main $onMain -Tag $onTag -ScaffoldPinIds @('P')
        $e.OnMainOutsideExamples | Should -Be $expected
        $body = Format-AuditIssueBody -Entries $e -MainSha a -GeneratedAt ([datetime]'2026-12-05')
        $read = Read-AuditIssueMarker -Body $body
        $read[0].OnMainOutsideExamples | Should -Be $expected
    }

    It 'returns nothing when both refs are clean, including when passed $null' {
        @(Merge-AuditFindings -Main $null -Tag @() -ScaffoldPinIds @()).Count | Should -Be 0
    }
}

Describe 'Get-ResponseDue' {
    It 'gives a shipped <severity> finding 2 and 7 days' -ForEach @(
        @{ severity = 'high' }, @{ severity = 'critical' }
    ) {
        $d = Get-ResponseDue -Entry (New-Entry -Severity $severity) -PublishedAt ([datetime]'2026-12-02')
        $d.ReadyPrBy | Should -Be ([datetime]'2026-12-04')
        $d.ReleaseBy | Should -Be ([datetime]'2026-12-09')
    }

    It 'gives a shipped <severity> finding no PR deadline and 30 days' -ForEach @(
        @{ severity = 'moderate' }, @{ severity = 'low' }
    ) {
        $d = Get-ResponseDue -Entry (New-Entry -Severity $severity) -PublishedAt ([datetime]'2026-12-02')
        $d.ReadyPrBy | Should -BeNullOrEmpty
        $d.ReleaseBy | Should -Be ([datetime]'2027-01-01')
    }

    It 'gives a fixture finding no deadlines' {
        $d = Get-ResponseDue -Entry (New-Entry -Classification fixture) -PublishedAt ([datetime]'2026-12-02')
        $d.ReadyPrBy | Should -BeNullOrEmpty
        $d.ReleaseBy | Should -BeNullOrEmpty
    }

    It 'returns null deadlines when the publication date is unknown' {
        $d = Get-ResponseDue -Entry (New-Entry) -PublishedAt $null
        $d.ReadyPrBy | Should -BeNullOrEmpty
        $d.ReleaseBy | Should -BeNullOrEmpty
    }

    It 'gives a shipped deprecation with a replacement 30 days from first seen' {
        $entry = New-Entry -Kind deprecated -Severity 'n/a' -Alternative 'New' -FirstSeen ([datetime]'2027-01-01')
        $d = Get-ResponseDue -Entry $entry -PublishedAt $null
        $d.ReadyPrBy | Should -BeNullOrEmpty
        $d.ReleaseBy | Should -Be ([datetime]'2027-01-31')
    }

    It 'gives a shipped deprecation with no replacement no deadline' {
        $entry = New-Entry -Kind deprecated -Severity 'n/a' -FirstSeen ([datetime]'2027-01-01')
        $d = Get-ResponseDue -Entry $entry -PublishedAt $null
        $d.ReadyPrBy | Should -BeNullOrEmpty
        $d.ReleaseBy | Should -BeNullOrEmpty
    }
}

Describe 'the issue body' {
    BeforeAll {
        $entries = @(
            New-Entry -Classification fixture -Severity critical -PackageId 'Fix' -Key 'GHSA-f|Fix'
            New-Entry -Severity low -PackageId 'Low' -Key 'GHSA-l|Low'
            New-Entry -Severity high -PackageId 'Zed' -Key 'GHSA-z|Zed'
            New-Entry -Severity high -PackageId 'Abc' -Key 'GHSA-a|Abc' -FirstSeen ([datetime]'2026-12-03')
        )
        $arguments = @{
            Entries     = $entries
            Published   = @{ 'GHSA-a|Abc' = [datetime]'2026-12-02'; 'GHSA-z|Zed' = $null }
            MainSha     = 'abc1234'
            TagName     = 'v1.0.0'
            GeneratedAt = [datetime]'2026-12-05T06:23:00'
        }
        $body = Format-AuditIssueBody @arguments
    }

    It 'orders shipped first, then severity, then package id' {
        $rows = $body -split "`n" | Where-Object { $_ -match '^\| (Abc|Zed|Low|Fix) ' }
        $rows | ForEach-Object { ($_ -split ' ')[1] } | Should -Be @('Abc', 'Zed', 'Low', 'Fix')
    }

    It 'shows due dates, and unknown where the publication date is missing' {
        $body | Should -Match '\| Abc .*\| 2026-12-02 \| 2026-12-04 \| 2026-12-09 \|'
        $body | Should -Match '\| Zed .*\| unknown \| unknown \| unknown \|'
        $body | Should -Match '\| Fix .*\| unknown \| - \| - \|'
    }

    It 'shows the version, marks a transitive entry and says how to find its parent' {
        $entry = New-Entry -PackageId 'Deep' -Key 'GHSA-d|Deep'
        $entry | Add-Member Versions ([string[]]@('1.0.0', '2.0.0'))
        $entry | Add-Member IsTransitive $true
        $direct = New-Entry -PackageId 'Top' -Key 'GHSA-t|Top'
        $direct | Add-Member Versions ([string[]]@('3.0.0'))
        $direct | Add-Member IsTransitive $false
        $text = Format-AuditIssueBody -Entries $entry, $direct -MainSha a `
            -GeneratedAt ([datetime]'2026-12-05')

        $text | Should -Match '\| Package \| Version \| Severity \|'
        $text | Should -Match '\| Deep \| 1\.0\.0<br>2\.0\.0 \(transitive\) \|'
        $text | Should -Match '\| Top \| 3\.0\.0 \| high \|'
        $text | Should -Match 'dotnet nuget why src/A/A\.csproj Deep'
        $text | Should -Not -Match 'dotnet nuget why \S+ Top'
        $read = Read-AuditIssueMarker -Body $text
        $read[0].Versions | Should -Be @('1.0.0', '2.0.0')
        $read[0].IsTransitive | Should -BeTrue
    }

    It 'says when no release tag was audited' {
        $body | Should -Match 'release `v1.0.0`'
        $arguments.TagName = $null
        Format-AuditIssueBody @arguments | Should -Match 'No release tag was audited'
        $arguments.TagName = 'v1.0.0'
    }

    It 'round-trips entries through the issue body marker' {
        $body | Should -Match '<!-- intest-audit:v1 [A-Za-z0-9+/=]+ -->$'
        $read = Read-AuditIssueMarker -Body $body
        $read.Count | Should -Be 4
        $read.Key | Should -Be @('GHSA-a|Abc', 'GHSA-z|Zed', 'GHSA-l|Low', 'GHSA-f|Fix')
        $read[0].FirstSeen | Should -Be ([datetime]'2026-12-03')
        $read[0].Projects | Should -Be @('src/A/A.csproj')
        $read[0].OnMain | Should -BeTrue
    }

    It 'reads a marker with no entries as an empty array, not $null' {
        $arguments2 = $arguments.Clone()
        $arguments2.Entries = @()
        $read = Read-AuditIssueMarker -Body (Format-AuditIssueBody @arguments2)
        $null -eq $read | Should -BeFalse
        $read.Count | Should -Be 0
    }

    It 'returns $null for a body with no marker' {
        $null -eq (Read-AuditIssueMarker -Body 'edited by hand') | Should -BeTrue
    }

    It 'renders the same body for the same input' {
        Format-AuditIssueBody @arguments | Should -BeExactly $body
    }
}

Describe 'Get-ScaffoldPinIds' {
    It 'reads the scaffold pin ids from InitCommand.cs' {
        $repo = Join-Path $PSScriptRoot '..' '..' '..'
        $ids = Get-ScaffoldPinIds -InitCommandPath (Join-Path $repo 'src/InTest.Cli/Commands/InitCommand.cs')
        foreach ($id in 'MSTest.TestFramework', 'MSTest.TestAdapter', 'MSTest.Analyzers', 'xunit.v3',
            'NUnit', 'NUnit3TestAdapter', 'Microsoft.NET.Test.Sdk', 'Shouldly') {
            $ids | Should -Contain $id
        }
        $ids | Where-Object { $_ -like 'InTest.Runtime*' } | Should -BeNullOrEmpty
    }

    It 'throws when it finds no pin, rather than calling every scaffold pin a fixture' {
        $file = Join-Path $TestDrive 'Empty.cs'
        Set-Content -Path $file -Value 'class Empty { }'
        { Get-ScaffoldPinIds -InitCommandPath $file } | Should -Throw '*No scaffold pins*'
    }
}
