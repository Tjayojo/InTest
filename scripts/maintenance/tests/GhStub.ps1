# Runs a script without -DryRun against a stub `gh`, so its write path is tested without GitHub.
# Dot-sourced by AuditScripts.Tests.ps1 and HeldBack.Tests.ps1.
#
# A real `gh` cannot run: a function outranks an application, and PATH is emptied first, so even a
# call that missed the function would fail as "not recognized". `dotnet` is stubbed the same way for
# held-back-review.ps1, which would otherwise restore and list for real.

function Invoke-WithGhStub {
    param(
        [Parameter(Mandatory)][string]$Command,
        [AllowEmptyString()][string]$ListReply = '[]',
        [string]$OutdatedPath
    )

    $id = [guid]::NewGuid()
    $log = Join-Path $TestDrive "$id.log"
    $reply = Join-Path $TestDrive "$id.reply"
    Set-Content -LiteralPath $reply -Value $ListReply -NoNewline

    $stub = @"
`$env:PATH = ''
`$env:GH_TOKEN = 'dummy'
function gh {
    `$stdin = @(`$input) -join "``n"
    `$global:LASTEXITCODE = 0
    `$call = @{ args = @(`$args | ForEach-Object { "`$_" }); stdin = `$stdin }
    ConvertTo-Json -InputObject `$call -Compress | Add-Content -LiteralPath '$log'
    if (`$args[0] -eq 'api') { '2026-12-02T00:00:00Z' }
    elseif (`$args[1] -eq 'list') { Get-Content -Raw -LiteralPath '$reply' }
}
function dotnet {
    `$global:LASTEXITCODE = 0
    if (`$args[0] -eq 'list') { Get-Content -Raw -LiteralPath '$OutdatedPath' }
}
"@
    $text = & pwsh -NoProfile -Command "$stub`n$Command" 2>&1
    $exit = $LASTEXITCODE
    $calls = @(if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log | ConvertFrom-Json })

    [pscustomobject]@{
        ExitCode = $exit
        Text     = $text -join "`n"
        Calls    = $calls
        Verbs    = @($calls | ForEach-Object { "$($_.args[0]) $($_.args[1])" })
    }
}
