<#
.SYNOPSIS
    Reports analyzer warnings that exist with the fix for microsoft/BCApps#10664 but not without it.
.DESCRIPTION
    Line numbers are ignored, because the change moves existing code down.
#>
param(
    [Parameter(Mandatory)]
    [string] $ResultsFolder
)

$ErrorActionPreference = 'Stop'

# Also show the error on the run's summary page, not only in the log
trap {
    Write-Host "::error::$($_.Exception.Message.Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A'))"
    break
}

function Get-Issue {
    param([string] $Variant)

    $logs = @(Get-ChildItem -Path (Join-Path $ResultsFolder "results-$Variant") -Filter '*.errorLog.json' -File -Recurse)
    if ($logs.Count -ne 2) {
        throw "Expected 2 analyzer logs for '$Variant', found $($logs.Count)"
    }
    foreach ($log in $logs) {
        foreach ($issue in (Get-Content $log.FullName -Raw | ConvertFrom-Json).issues) {
            $file = 'no file'
            if ($issue.locations) {
                $file = "$($issue.locations[0].analysisTarget[0].uri)".Replace('\', '/') -replace '^.*/src/', 'src/'
            }
            $message = if ($issue.shortMessage) { $issue.shortMessage } else { $issue.fullMessage }
            "$($issue.ruleId) | $file | $message"
        }
    }
}

$before = @(Get-Issue -Variant 'without-fix')
$after = @(Get-Issue -Variant 'with-fix')

# Counts matter: a second identical warning in the same file is also new
$beforeCount = @{}
$before | Group-Object | ForEach-Object { $beforeCount[$_.Name] = $_.Count }
$new = @($after | Group-Object | Where-Object { $_.Count -gt [int]$beforeCount[$_.Name] } | ForEach-Object { $_.Name })

$summary = @(
    '### Analyzer comparison'
    ''
    "Without the change: $($before.Count) diagnostics. With the change: $($after.Count). New: **$($new.Count)**"
    ''
)
$summary += $new | ForEach-Object { "- $_" }
$summary | Write-Host
if ($env:GITHUB_STEP_SUMMARY) {
    $summary | Add-Content -Path $env:GITHUB_STEP_SUMMARY
}
if ($new.Count -gt 0) {
    throw "The change adds $($new.Count) new analyzer diagnostic(s)."
}
