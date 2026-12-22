<#
.SYNOPSIS
    Builds the System Application in a BC container and runs the Azure AD User Sync tests.
.DESCRIPTION
    Fork-only helper for microsoft/BCApps#10664.
    with-fix:    the new test must pass.
    without-fix: the fix is reverted in the working copy, and the new test must fail.
    Both runs also collect analyzer diagnostics, which Compare10664.ps1 compares.
    The other tests in the codeunit are only reported, because BCApps disables the whole
    codeunit in src/DisabledTests.
#>
param(
    [Parameter(Mandatory)]
    [ValidateSet('with-fix', 'without-fix')]
    [string] $Variant
)

$ErrorActionPreference = 'Stop'

# Also show the error on the run's summary page, not only in the log
trap {
    Write-Host "::error::$($_.Exception.Message.Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A'))"
    break
}
$ProgressPreference = 'SilentlyContinue'
# "git diff --quiet" exits with 1 when files differ, which is expected here
$PSNativeCommandUseErrorActionPreference = $false

$containerName = 'bctest'
$testCodeunitId = '132928'
$testMethod = 'TestSynchronizeLicensedUserFromDirectoryReturnsTrueForExistingUser'

$root = (Resolve-Path $env:GITHUB_WORKSPACE).Path
$appsFolder = Join-Path $root 'ci-out\apps'
$symbolsFolder = Join-Path $root 'ci-out\symbols'
$resultsFolder = Join-Path $root 'ci-out\results'
New-Item -ItemType Directory -Force -Path $appsFolder, $symbolsFolder, $resultsFolder | Out-Null

# --- For the comparison run, go back to the code before the change
$baseCommit = 'dea591d064987b0db6a020ae9c8029672ac007fa'
$fixedFile = 'src/System Application/App/Azure AD User Management/src/AzureADUserManagement.Codeunit.al'
$testFile = 'src/System Application/Test/Azure AD User Management/src/AzureADUserSyncTest.Codeunit.al'

# Downloaded directly, because the sparse checkout does not contain older file versions
function Restore-BaseFile {
    param([string] $Path)
    $urlPath = ($Path.Split('/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    $url = "https://raw.githubusercontent.com/$env:GITHUB_REPOSITORY/$baseCommit/$urlPath"
    Invoke-WebRequest -Uri $url -OutFile (Join-Path $root $Path) -UseBasicParsing
    git -C $root diff --quiet HEAD -- $Path
    if ($LASTEXITCODE -ne 1) { throw "$Path is the same before and after the change, so the comparison would be meaningless." }
}

if ($Variant -eq 'without-fix') {
    Restore-BaseFile -Path $fixedFile
    # The new test is also left out while analyzing, and put back before it is built and run
    Restore-BaseFile -Path $testFile
    Write-Host 'Reverted the change for the comparison run.'
}

# The test setup deletes all users, but BC refuses to delete a user who has logged in, and here
# the test runner itself is logged in. Keep that one user. Only this working copy is changed,
# in the same way for both variants. The product code and the new test stay as they are.
function Set-TestSetupForContainer {
    $path = Join-Path $root $testFile
    $code = Get-Content -Path $path -Raw
    $pattern = 'UserProperty\.DeleteAll\(\);\s+User\.DeleteAll\(\);'
    if ([regex]::Matches($code, $pattern).Count -ne 1) { throw "Expected the user cleanup exactly once in $testFile" }
    $replacement = @(
        "UserProperty.SetFilter(`"User Security ID`", '<>%1', UserSecurityId());"
        '        UserProperty.DeleteAll();'
        "        User.SetFilter(`"User Security ID`", '<>%1', UserSecurityId());"
        '        User.DeleteAll();'
    ) -join "`n"
    Set-Content -Path $path -Value ([regex]::Replace($code, $pattern, $replacement)) -NoNewline
}

# Runs Microsoft's analyzers in a separate compilation. The ruleset turns many warnings into
# errors, so a failed compilation is accepted here as long as it produced a log to compare.
function Invoke-Analysis {
    param([string] $Project)

    Write-Host "::group::Analyze $Project"
    $folder = Join-Path $root "ci-out\analysis\$($Project.Replace('\', '_').Replace(' ', ''))"
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    try {
        Compile-AppInBcContainer -containerName $containerName -credential $credential `
            -appProjectFolder (Join-Path $root $Project) `
            -appOutputFolder $folder `
            -appSymbolsFolder $symbolsFolder `
            -EnableCodeCop -EnableAppSourceCop -EnablePerTenantExtensionCop -EnableUICop `
            -rulesetFile (Join-Path $root 'src\rulesets\internal.module.ruleset.json') `
            -generateErrorLog | Out-Host
    }
    catch {
        Write-Host "Analyzer compilation reported errors: $($_.Exception.Message)"
    }
    $log = @(Get-ChildItem -Path $folder -Filter '*.errorLog.json' -File)
    if ($log.Count -ne 1) { throw "The analyzers produced no log for $Project" }
    Copy-Item -Path $log[0].FullName -Destination $resultsFolder
    Write-Host '::endgroup::'
}

Write-Host '::group::Install BcContainerHelper'
Install-Module BcContainerHelper -RequiredVersion 6.1.21 -Force -Scope CurrentUser
Import-Module BcContainerHelper -DisableNameChecking
Write-Host '::endgroup::'

# --- Same BC version as BCApps uses: "storageAccount/type/version/country/select"
$settings = Get-Content (Join-Path $root '.github\AL-Go-Settings.json') -Raw | ConvertFrom-Json
$storageAccount, $type, $version = $settings.artifact.Split('/')[0..2]
$artifactUrl = Get-BCArtifactUrl -storageAccount $storageAccount -type $type -version $version -country 'w1' -select Latest -accept_insiderEula
if (-not $artifactUrl) {
    throw "No BC artifact found for '$($settings.artifact)'"
}
Write-Host "Artifact: $artifactUrl"

$password = ConvertTo-SecureString "Aa1!$([guid]::NewGuid().ToString('N'))" -AsPlainText -Force
$credential = [pscredential]::new('admin', $password)

try {
    # Creates the container and removes all preinstalled apps
    Write-Host '::group::Create container'
    & (Join-Path $root 'build\scripts\NewBcContainer.ps1') -parameters @{
        accept_eula          = $true
        accept_insiderEula   = $true
        containerName        = $containerName
        artifactUrl          = $artifactUrl
        auth                 = 'UserPassword'
        credential           = $credential
        additionalParameters = @("--volume ""$($root):c:\sources""")
    }
    Write-Host '::endgroup::'

    # --- Compile and install, in dependency order
    $projects = @(
        'src\Tools\Test Framework\Test Libraries\Any'
        'src\Tools\Test Framework\Test Libraries\Assert'
        'src\Tools\Test Framework\Test Libraries\Variable Storage'
        'src\Tools\Test Framework\Test Libraries\Permissions Mock'
        'src\Tools\Test Framework\Test Runner'
        'src\System Application\App'
        'src\Tools\Test Framework\Test Libraries\LibraryBusinessSkill'
        'src\System Application\Test Library'
        'src\System Application\Test'
    )
    $analyzedProjects = @('src\System Application\App', 'src\System Application\Test')
    foreach ($project in $projects) {
        if ($project -in $analyzedProjects) {
            Invoke-Analysis -Project $project
        }
        if ($Variant -eq 'without-fix' -and $project -eq 'src\System Application\Test') {
            git -C $root checkout HEAD -- $testFile
            if ($LASTEXITCODE -ne 0) { throw "Could not put back $testFile" }
        }
        if ($project -eq 'src\System Application\Test') {
            Set-TestSetupForContainer
        }
        Write-Host "::group::Build $project"
        $appFile = Compile-AppInBcContainer -containerName $containerName -credential $credential `
            -appProjectFolder (Join-Path $root $project) `
            -appOutputFolder $appsFolder `
            -appSymbolsFolder $symbolsFolder `
            -CopyAppToSymbolsFolder | Select-Object -Last 1
        Publish-BcContainerApp -containerName $containerName -appFile $appFile -skipVerification -scope Global -sync -install
        Write-Host '::endgroup::'
    }

    # --- Run the codeunit. A codeunit range plus extension id uses the fast test runner path.
    $testAppId = (Get-Content (Join-Path $root 'src\System Application\Test\app.json') -Raw | ConvertFrom-Json).id
    $resultFile = Join-Path $resultsFolder "$Variant.xml"
    Run-TestsInBcContainer -containerName $containerName -credential $credential `
        -extensionId $testAppId `
        -testCodeunitRange $testCodeunitId `
        -XUnitResultFileName $resultFile `
        -GitHubActions 'warning' `
        -detailed
}
catch {
    try {
        $eventLog = Get-BcContainerEventLog -containerName $containerName -doNotOpen
        Copy-Item -Path $eventLog -Destination $resultsFolder
    }
    catch {
        Write-Host "Could not collect the event log: $($_.Exception.Message)"
    }
    throw
}

# --- Judge the new test by its own result, so a test that never ran cannot look like a pass
if (-not (Test-Path $resultFile)) {
    throw 'The test runner produced no results file.'
}
$tests = @(([xml](Get-Content $resultFile -Raw)).SelectNodes('//test'))
$newTest = @($tests | Where-Object { $_.GetAttribute('method') -eq $testMethod })
$actual = if ($newTest.Count -eq 1) { $newTest[0].GetAttribute('result') } else { 'Not run' }
$expected = if ($Variant -eq 'with-fix') { 'Pass' } else { 'Fail' }

$others = @($tests | Where-Object { $_.GetAttribute('method') -ne $testMethod })
$otherFailures = @($others | Where-Object { $_.GetAttribute('result') -eq 'Fail' } | ForEach-Object { $_.GetAttribute('method') })

$summary = @(
    "### $Variant"
    ''
    "New test: **$actual** (expected: $expected)"
    ''
    "Other tests in codeunit ${testCodeunitId}: $($others.Count) run, $($otherFailures.Count) failed (information only)"
)
$summary += $otherFailures | ForEach-Object { "- $_" }
$summary | Write-Host
if ($env:GITHUB_STEP_SUMMARY) {
    $summary | Add-Content -Path $env:GITHUB_STEP_SUMMARY
}

# "Fail" alone is not proof: make sure it failed on the assertion and not on something else
if ($Variant -eq 'without-fix' -and $actual -eq 'Fail' -and
    $newTest[0].InnerText -notlike '*Expected true for a user that exists in Azure AD*') {
    throw "The new test failed without the fix, but for an unexpected reason: $($newTest[0].InnerText)"
}
if ($actual -ne $expected) {
    throw "New test: $actual, expected: $expected"
}
