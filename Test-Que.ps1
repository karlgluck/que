<#
.SYNOPSIS
    Automated end-to-end testing script for the Que workspace tool.

.DESCRIPTION
    Test-Que.ps1 performs comprehensive testing of a QUE generator script (que57.ps1, que58.ps1), validating the full
    golden path workflow including forge repository creation, workspace initialization,
    SyncThing synchronization, and Git LFS operations.

    CURRENT CAPABILITIES:
    - Validates environment (PowerShell, Git, Git LFS, SyncThing)
    - Checks forge token validity and permissions
    - Ensures test repository doesn't already exist (prevents conflicts)
    - Creates isolated test environment in temp directory
    - Creates first QUE workspace by calling the generator's functions directly
    - Creates second workspace using generated que-<repo>.ps1 script
    - Tests Git LFS tracking with .uasset files
    - Validates LFS commit and push operations
    - Tests automatic SyncThing peer addition by launching .lnk files
    - Validates device ID registration, commit, and folder sharing
    - Tests SyncThing depot file synchronization between workspaces
    - Validates synced file contents and metadata
    - Tests SyncThing LFS cache synchronization between workspaces
    - Validates Git LFS pull with proper file checkout (not pointers)
    - Tests multiple clone creation within a workspace
    - Validates clone structure and git repository configuration
    - Validates workspace structure and Git repository setup
    - Provides detailed logging and error reporting
    - Cleans up test artifacts (with user confirmation)
    - Supports -WhatIf for safe dry-runs
    - Suitable for git bisect integration (meaningful exit codes)

    See PLAN.md for detailed implementation roadmap and future enhancements.

.PARAMETER QueScript
    Path to the QUE generator script under test (que57.ps1, que58.ps1). Defaults to ".\que58.ps1".

.PARAMETER TestRootPath
    Optional override for the temp folder location where test workspaces will be created.

.PARAMETER Token
    Access token with repository-creation rights on the forge under test (GitHub: 'repo';
    Forgejo/Gitea: write:user + write:repository). If not provided, the script checks the
    QUE_TEST_TOKEN and QUE_FORGE_TOKEN environment variables, then the token git stores for the
    forge host (Windows Credential Manager), and only then prompts securely and saves the token to
    QUE_TEST_TOKEN for this PowerShell session. -Token is accepted as an alias.

.PARAMETER ForgeHost
    Forge under test: github.com (default) or a Forgejo/Gitea hostname. Also read from the
    QUE_TEST_FORGE_HOST environment variable. -GitHost is accepted as an alias.

.PARAMETER AutoApprove
    Run in non-interactive mode; automatically answer all prompts and clean up every artifact,
    including the remote forge repository.

.PARAMETER KeepArtifacts
    Skip cleanup prompts and keep all test artifacts for inspection.

.PARAMETER Timeout
    Timeout in seconds to wait for SyncThing synchronization operations. Default is 60.

.EXAMPLE
    .\Test-Que.ps1 -Token "ghp_xxxxx"

    Runs the full test suite using the specified forge token.

.EXAMPLE
    .\Test-Que.ps1 -WhatIf

    Shows what would be done without actually executing the tests.

.EXAMPLE
    .\Test-Que.ps1 -KeepArtifacts

    Runs tests and keeps all artifacts without prompting for cleanup.

.EXAMPLE
    .\Test-Que.ps1 -Token "ghp_xxxxx" -AutoApprove

    Runs the full test suite without interactive prompts and removes the test artifacts afterward.

.EXAMPLE
    git bisect start
    git bisect bad HEAD
    git bisect good v1.0
    git bisect run pwsh -File Test-Que.ps1 -Token "ghp_xxxxx" -KeepArtifacts

    Uses git bisect to find the first bad commit, running this test at each step.

.NOTES
    Exit Codes:
    0 - All tests passed
    1 - Test failure (suitable for git bisect)
    2 - Pre-condition failure (e.g., repo already exists)
    3 - Environment validation failure

    Created: 2026-01-04
    Based on: PLAN.md implementation specification
#>

[CmdletBinding(SupportsShouldProcess=$true)]
param(
    [Parameter(Mandatory=$false)]
    [string]$QueScript = ".\que58.ps1",

    [Parameter(Mandatory=$false)]
    [string]$TestRootPath,

    [Parameter(Mandatory=$false)]
    [Alias('GitHubToken')]
    [string]$Token,

    [Parameter(Mandatory=$false)]
    [Alias('GitHost')]
    [string]$ForgeHost = "github.com",

    [Parameter(Mandatory=$false)]
    [switch]$AutoApprove,

    [Parameter(Mandatory=$false)]
    [switch]$KeepArtifacts,

    [Parameter(Mandatory=$false)]
    [int]$Timeout = 60
)

# Absolute path of the script under test, kept in its own name: PowerShell variable names are case-insensitive,
# so $script:queScript (the script's *content*, needed by New-QueRepoScript) is the same variable as $QueScript.
$script:QueScriptPath = (Resolve-Path $QueScript -ErrorAction Stop).Path
# Name of the project script every generator emits
$script:QueGeneratorName = Split-Path $script:QueScriptPath -Leaf
$script:ProjectScriptName = 'que-project.ps1'

# Script-level variables
$script:TestRoot = $null
$script:TestStartTime = Get-Date
$script:TestResults = @{
    StepsCompleted = 0
    StepsFailed = 0
    Workspace1Path = $null
    Workspace2Path = $null
    Workspace1ClonePath = $null
    Workspace2ClonePath = $null
    Workspace1CloneName = $null
    Workspace2CloneName = $null
    SyncThingPIDs = @()
    ForgeRepoName = "test-que-demo-repo"
    ForgeUser = $null
    TestRootPath = $null
}
$script:InitialSyncThingPIDs = @()

$script:NonInteractive = $AutoApprove.IsPresent
if ($script:NonInteractive) {
    Write-Host "Non-interactive mode enabled; prompts will be auto-approved." -ForegroundColor Gray
    if ($KeepArtifacts) { Write-Host "Artifacts will be kept (-KeepArtifacts)." -ForegroundColor Gray }
}

# Git host under test (github.com or a Forgejo/Gitea server); mirrors Initialize-QueForgeConfig in the generator
if (-not $PSBoundParameters.ContainsKey('ForgeHost') -and -not $PSBoundParameters.ContainsKey('GitHost') -and $env:QUE_TEST_FORGE_HOST) { $ForgeHost = $env:QUE_TEST_FORGE_HOST }
# Kept in a script-scoped variable so nothing dot-sourced later can shadow it.
$script:TestForgeHost = ($ForgeHost.Trim().ToLowerInvariant() -replace '^https?://', '' -replace '/.*$', '')
$script:TestIsGitHub = ($script:TestForgeHost -eq 'github.com')
$script:TestApiBase = if ($script:TestIsGitHub) { 'https://api.github.com' } else { "https://$($script:TestForgeHost)/api/v1" }
$script:TestWebBase = "https://$($script:TestForgeHost)"
Write-Host "Forge under test: $($script:TestForgeHost)" -ForegroundColor Gray

# Preload CIM cmdlets to avoid WhatIf noise from module alias setup.
$savedWhatIfPreference = $WhatIfPreference
try {
    $WhatIfPreference = $false
    Import-Module CimCmdlets -ErrorAction SilentlyContinue | Out-Null
}
finally {
    $WhatIfPreference = $savedWhatIfPreference
}

#region Helper Functions

function Write-TestStep {
    <#
    .SYNOPSIS
        Logs a test step with timestamp.
    #>
    param(
        [Parameter(Mandatory=$true)]
        [string]$Message
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $output = "[$timestamp] STEP: $Message"
    Write-Host $output -ForegroundColor Cyan

    if ($script:TestRoot) {
        $logFile = Join-Path $script:TestRoot "test-que-log.txt"
        Add-Content -Path $logFile -Value $output
    }
}

function Write-TestSuccess {
    <#
    .SYNOPSIS
        Logs a successful test validation.
    #>
    param(
        [Parameter(Mandatory=$true)]
        [string]$Message
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $output = "[$timestamp] SUCCESS: $Message"
    Write-Host $output -ForegroundColor Green

    if ($script:TestRoot) {
        $logFile = Join-Path $script:TestRoot "test-que-log.txt"
        Add-Content -Path $logFile -Value $output
    }

    $script:TestResults.StepsCompleted++
}

function Invoke-Cleanup {
    Write-Host "`n============================================" -ForegroundColor Yellow
    Write-Host "CLEANUP" -ForegroundColor Yellow
    Write-Host "============================================`n" -ForegroundColor Yellow

    # Stop SyncThing processes started by this test
    $syncProcesses = Get-Process -Name "syncthing" -ErrorAction SilentlyContinue
    if ($syncProcesses) {
        $instanceCount = Get-SyncThingProcessCount
        $testSyncPids = @($script:TestResults.SyncThingPIDs)
        # Also catch instances the test started but never recorded (e.g. failure mid-phase): match on the test root path
        if ($script:TestRoot) {
            $rootPath = "$($script:TestRoot)"
            $byCmd = @(Get-CimInstance Win32_Process -Filter "name='syncthing.exe'" -ErrorAction SilentlyContinue |
                       Where-Object { $_.CommandLine -like "*$rootPath*" } | ForEach-Object { [int]$_.ProcessId })
            $testSyncPids = @(@($testSyncPids) + $byCmd | Where-Object { $_ } | Select-Object -Unique)
        }
        Write-Host "Found $instanceCount SyncThing instance(s) running ($($syncProcesses.Count) processes total)" -ForegroundColor Yellow
        if (-not $testSyncPids -or $testSyncPids.Count -eq 0) {
            Write-Host "No SyncThing processes associated with this test were detected." -ForegroundColor Gray
        }
        elseif (-not $KeepArtifacts) {
            if ($script:NonInteractive) {
                Write-Host "Non-interactive mode: stopping SyncThing processes without prompting." -ForegroundColor Gray
                $stopSync = 'y'
            }
            else {
                $stopSync = Read-Host "Stop SyncThing processes started by this test? (y/N)"
            }
            if ($stopSync -eq 'y' -or $stopSync -eq 'Y') {
                foreach ($procId in $testSyncPids) {
                    $proc = $syncProcesses | Where-Object { $_.Id -eq $procId } | Select-Object -First 1
                    if ($proc -and $PSCmdlet.ShouldProcess("SyncThing (PID: $($proc.Id))", "stop process")) {
                        Stop-Process -Id $proc.Id -Force
                        Write-Host "Stopped SyncThing process: $($proc.Id)" -ForegroundColor Green
                    }
                }

                if (-not (Wait-ForProcessExit -ProcessIds $testSyncPids -TimeoutSeconds 15 -PollIntervalSeconds 1)) {
                    Write-Host "WARNING: SyncThing processes may still be exiting; cleanup might fail." -ForegroundColor Yellow
                }
            }
        }
    }

    # Local cleanup
    if ($script:TestRoot -and (Test-Path $script:TestRoot)) {
        if (-not $KeepArtifacts) {
            Write-Host "`nTest workspace location: $($script:TestRoot.FullName)" -ForegroundColor Cyan
            if ($script:NonInteractive) {
                Write-Host "Non-interactive mode: deleting local workspace without prompting." -ForegroundColor Gray
                $deleteLocal = 'y'
            }
            else {
                $deleteLocal = Read-Host "Delete local test workspace? (y/N)"
            }
            if ($deleteLocal -eq 'y' -or $deleteLocal -eq 'Y') {
                if ($PSCmdlet.ShouldProcess($script:TestRoot.FullName, "delete directory")) {
                    try {
                        Remove-Item -Path $script:TestRoot.FullName -Recurse -Force
                        Write-Host "Deleted test workspace" -ForegroundColor Green
                    }
                    catch {
                        Write-Host "Failed to delete test workspace: $_" -ForegroundColor Red
                        Write-Host "You may need to manually delete: $($script:TestRoot.FullName)" -ForegroundColor Yellow
                    }
                }
            }
            else {
                Write-Host "Test workspace preserved at: $($script:TestRoot.FullName)" -ForegroundColor Yellow
            }
        }
        else {
            Write-Host "Keeping test artifacts at: $($script:TestRoot.FullName)" -ForegroundColor Yellow
        }
    }

    # Forge cleanup
    $repoUrl = "$script:TestWebBase/$($script:TestResults.ForgeUser)/$($script:TestResults.ForgeRepoName)"
    $repoExists = Test-ForgeRepoExists -RepoName $script:TestResults.ForgeRepoName -Token $Token -Owner $script:TestResults.ForgeUser

    if ($repoExists) {
        if (-not $KeepArtifacts) {
            Write-Host "`nforge repository: $repoUrl" -ForegroundColor Cyan
            if ($script:NonInteractive) {
                Write-Host "Non-interactive mode: deleting forge repository without prompting." -ForegroundColor Gray
                $deleteRemote = 'y'
            }
            else {
                $deleteRemote = Read-Host "Delete forge repository '$($script:TestResults.ForgeRepoName)'? (y/N)"
            }
            if ($deleteRemote -eq 'y' -or $deleteRemote -eq 'Y') {
                if ($PSCmdlet.ShouldProcess($script:TestResults.ForgeRepoName, "delete from the forge")) {
                    try {
                        $headers = @{
                            Authorization = "token $Token"
                            Accept = "application/vnd.github.v3+json"
                        }
                        $deleteUrl = "$script:TestApiBase/repos/$($script:TestResults.ForgeUser)/$($script:TestResults.ForgeRepoName)"
                        Invoke-RestMethod -Method Delete -Uri $deleteUrl -Headers $headers -ErrorAction Stop
                        Write-Host "Deleted forge repository: $repoUrl" -ForegroundColor Green
                    }
                    catch {
                        Write-Host "Failed to delete forge repository: $_" -ForegroundColor Red
                        Write-Host "You may need to manually delete: $repoUrl/settings" -ForegroundColor Yellow
                    }
                }
            }
            else {
                Write-Host "forge repository preserved at: $repoUrl" -ForegroundColor Yellow
            }
        }
        else {
            Write-Host "forge repository preserved at: $repoUrl" -ForegroundColor Yellow
        }
    }

    Write-Host "`n============================================" -ForegroundColor Yellow
    Write-Host "CLEANUP COMPLETE" -ForegroundColor Yellow
    Write-Host "============================================`n" -ForegroundColor Yellow
}

function Write-TestFailure {
    <#
    .SYNOPSIS
        Logs a test failure and exits with code 1.
    #>
    param(
        [Parameter(Mandatory=$true)]
        [string]$Message,

        [Parameter(Mandatory=$false)]
        [int]$ExitCode = 1
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $output = "[$timestamp] FAILURE: $Message"
    Write-Host $output -ForegroundColor Red

    if ($script:TestRoot) {
        $logFile = Join-Path $script:TestRoot "test-que-log.txt"
        Add-Content -Path $logFile -Value $output
    }

    $script:TestResults.StepsFailed++

    # Display summary before exit
    Write-Host "`n============================================" -ForegroundColor Red
    Write-Host "TEST FAILED" -ForegroundColor Red
    Write-Host "============================================" -ForegroundColor Red
    Write-Host "Steps Completed: $($script:TestResults.StepsCompleted)"
    Write-Host "Steps Failed: $($script:TestResults.StepsFailed)"
    Write-Host "Error: $Message"
    Write-Host "============================================`n" -ForegroundColor Red

    # Leave nothing behind unless artifacts were explicitly requested
    if (-not $script:InCleanup) {
        $script:InCleanup = $true
        try { Invoke-Cleanup } catch { Write-Host "Cleanup after failure hit an error: $_" -ForegroundColor Yellow }
    }
    exit $ExitCode
}

function Wait-ForFile {
    <#
    .SYNOPSIS
        Polls for file existence with timeout.
    #>
    param(
        [Parameter(Mandatory=$true)]
        [string]$Path,

        [Parameter(Mandatory=$false)]
        [int]$TimeoutSeconds = 60,

        [Parameter(Mandatory=$false)]
        [int]$PollIntervalSeconds = 2
    )

    $elapsed = 0
    Write-Host "Waiting for file: $Path (timeout: ${TimeoutSeconds}s)" -ForegroundColor Yellow

    while ($elapsed -lt $TimeoutSeconds) {
        if (Test-Path $Path) {
            Write-TestSuccess "File appeared after ${elapsed}s: $Path"
            return $true
        }

        Start-Sleep -Seconds $PollIntervalSeconds
        $elapsed += $PollIntervalSeconds
        Write-Host "." -NoNewline -ForegroundColor Yellow
    }

    Write-Host ""
    return $false
}

function Wait-ForUserConfirmation {
    <#
    .SYNOPSIS
        Prompts user to continue on timeout.
    #>
    param(
        [Parameter(Mandatory=$true)]
        [string]$Message
    )

    Write-Host "`n$Message" -ForegroundColor Yellow
    if ($script:NonInteractive) {
        Write-Host "Non-interactive mode: proceeding automatically." -ForegroundColor Gray
        return $true
    }

    $response = Read-Host "Continue waiting? (y/N)"

    return ($response -eq 'y' -or $response -eq 'Y')
}

function Get-SyncThingProcessCount {
    <#
    .SYNOPSIS
        Counts running SyncThing instances (main processes only, not helper processes).
    #>
    $processes = @(Get-Process -Name "syncthing" -ErrorAction SilentlyContinue)

    # Count only parent processes (those whose parent is not another syncthing process)
    $syncthingPIDs = $processes | ForEach-Object { $_.Id }
    $parentProcesses = $processes | Where-Object {
        try {
            $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)" -ErrorAction SilentlyContinue |
                      Select-Object -ExpandProperty ParentProcessId
            # Include this process if its parent is not a syncthing process
            return $parent -notin $syncthingPIDs
        } catch {
            # If we can't determine parent, count it as a main process
            return $true
        }
    }

    return $parentProcesses.Count
}

function Get-SyncThingProcessDetails {
    <#
    .SYNOPSIS
        Gets SyncThing process details including command line when available.
    #>
    $processes = @(Get-CimInstance Win32_Process -Filter "Name='syncthing.exe'" -ErrorAction SilentlyContinue)
    if ($processes.Count -gt 0) {
        return $processes
    }

    return @(Get-Process -Name "syncthing" -ErrorAction SilentlyContinue | ForEach-Object {
        [pscustomobject]@{
            ProcessId = $_.Id
            Name = $_.ProcessName
            CommandLine = $null
        }
    })
}

function Get-TestSyncThingProcessIds {
    <#
    .SYNOPSIS
        Returns SyncThing PIDs that are likely started by this test.
    #>
    param(
        [Parameter(Mandatory=$false)]
        [string]$TestRootPath,

        [Parameter(Mandatory=$false)]
        [int[]]$BaselinePids = @()
    )

    $processes = Get-SyncThingProcessDetails
    if (-not $processes) {
        return @()
    }

    $testPids = @()
    foreach ($proc in $processes) {
        $procId = $proc.ProcessId
        $cmd = $proc.CommandLine
        $isNew = $BaselinePids -notcontains $procId
        $isTestPath = $false

        if ($TestRootPath -and $cmd) {
            $isTestPath = $cmd -like "*$TestRootPath*"
        }

        if ($isNew -or $isTestPath) {
            $testPids += $procId
        }
    }

    return $testPids | Sort-Object -Unique
}

function Wait-ForProcessExit {
    <#
    .SYNOPSIS
        Waits for specific process IDs to exit, with timeout.
    #>
    param(
        [Parameter(Mandatory=$true)]
        [int[]]$ProcessIds,

        [Parameter(Mandatory=$false)]
        [int]$TimeoutSeconds = 15,

        [Parameter(Mandatory=$false)]
        [int]$PollIntervalSeconds = 1
    )

    if (-not $ProcessIds -or $ProcessIds.Count -eq 0) {
        return $true
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $remaining = @()
        foreach ($procId in $ProcessIds) {
            if (Get-Process -Id $procId -ErrorAction SilentlyContinue) {
                $remaining += $procId
            }
        }

        if ($remaining.Count -eq 0) {
            return $true
        }

        Start-Sleep -Seconds $PollIntervalSeconds
    }

    return $false
}

function Assert-PlainAsciiScript {
    <#
    .SYNOPSIS
        Fails if a script file has a UTF-8 BOM or any non-ASCII byte (Windows PowerShell 5.1 reads BOM-less files as ANSI).
    #>
    param([Parameter(Mandatory=$true)][string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        throw "$Path starts with a UTF-8 BOM"
    }
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        if ($bytes[$i] -gt 0x7F -or ($bytes[$i] -lt 0x20 -and $bytes[$i] -notin 9, 10, 13)) { throw "$Path contains a non-ASCII or control byte at offset $i" }
    }
}

function Get-QueGeneratedConstants {
    <#
    .SYNOPSIS
        Reads the ###QUE_CONSTANTS### block of a generated project script without executing it.
    #>
    param([Parameter(Mandatory=$true)][string]$ScriptPath)
    $text = Get-Content -Path $ScriptPath -Raw
    $get = { param($name) if ($text -match ('(?m)^\$' + $name + '\s*=\s*"([^"]*)"')) { $matches[1] } else { $null } }
    return [pscustomobject]@{
        ForgeHost = & $get 'QueForgeHost'
        Owner     = & $get 'QueForgeOwner'
        Repo      = & $get 'QueForgeRepo'
        UEVersion = & $get 'QueUnrealEngineVersion'
    }
}

function Get-QueShortcutCommand {
    <#
    .SYNOPSIS
        Returns the -Command payload of the real open-<clone>.lnk so launches mirror the shortcut exactly.
    #>
    param([Parameter(Mandatory=$true)][string]$CloneRoot)
    $CloneName = Split-Path $CloneRoot -Leaf
    $WorkspaceRoot = Split-Path (Split-Path $CloneRoot -Parent) -Parent
    $LnkPath = Join-Path $WorkspaceRoot "open-$CloneName.lnk"
    if (-not (Test-Path $LnkPath)) { throw "Shortcut not found: $LnkPath" }
    $Arguments = (New-Object -ComObject WScript.Shell).CreateShortcut($LnkPath).Arguments
    if ($Arguments -notmatch '-Command\s+"(.*)"\s*$') { throw "Unexpected shortcut arguments: $Arguments" }
    $Payload = $matches[1]
    if ($Payload -match '&\s*\{') { throw "Shortcut wraps the dot-source in a scriptblock, which drops que's helper functions: $Arguments" }
    if ($Payload -notmatch 'QueLaunchSession') { throw "Shortcut does not set QueLaunchSession: $Arguments" }
    return $Payload
}

function Invoke-QueWorkspaceCreation {
    <#
    .SYNOPSIS
        Runs New-QueWorkspace in a child PowerShell process (the script under test never loads into this session for mutation).
    .DESCRIPTION
        The child dot-sources the given script, applies the forge host, overrides Get-UserSelectionIndex
        for automation, validates the token and calls New-QueWorkspace. The token travels via an
        environment variable, never on the command line. Output is streamed and logged.
    #>
    param(
        [Parameter(Mandatory=$true)][string]$ScriptPath,
        [Parameter(Mandatory=$true)][string]$Owner,
        [Parameter(Mandatory=$true)][string]$Repo,
        [Parameter(Mandatory=$true)][string]$Token,
        [Parameter(Mandatory=$true)][string]$ForgeHost,
        [Parameter(Mandatory=$true)][string]$WorkingDirectory
    )
    $ResolvedScript = (Resolve-Path $ScriptPath -ErrorAction Stop).Path
    $EscScript = $ResolvedScript -replace "'", "''"
    $EscDir    = $WorkingDirectory -replace "'", "''"
    $Driver = @"
Set-Location '$EscDir'
. '$EscScript'
Initialize-QueForgeConfig -ForgeHost '$ForgeHost'
`$script:queScript = Get-Content -Path '$EscScript' -Raw -Encoding UTF8
function Get-UserSelectionIndex { param([string[]]`$Options, [int]`$Default, [switch]`$DontShortcutSingleChoice) Write-Host "[Test automation] Auto-selecting: `$(`$Options[0])" -ForegroundColor Gray; return 0 }
`$UserInfo = Test-ForgeToken -Token `$env:QUE_TEST_CHILD_TOKEN
if (-not `$UserInfo) { Write-Host 'QUETEST_FAIL_TOKEN' -ForegroundColor Red; exit 97 }
try {
    New-QueWorkspace -ForgeOwner '$Owner' -ForgeRepo '$Repo' -Token `$env:QUE_TEST_CHILD_TOKEN -UserInfo `$UserInfo
} catch {
    Write-Host "QUETEST_FAIL_EXCEPTION: `$(`$_.Exception.Message)" -ForegroundColor Red
    exit 98
}
exit 0
"@
    $DriverFile = Join-Path ([System.IO.Path]::GetTempPath()) ("que-test-driver-" + [guid]::NewGuid().ToString('N') + ".ps1")
    [System.IO.File]::WriteAllText($DriverFile, $Driver, [System.Text.Encoding]::ASCII)
    $env:QUE_TEST_CHILD_TOKEN = $Token
    try {
        $Output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $DriverFile 2>&1
        $ExitCode = $LASTEXITCODE
    }
    finally {
        $env:QUE_TEST_CHILD_TOKEN = $null
        Remove-Item $DriverFile -Force -ErrorAction SilentlyContinue
    }
    $Output | ForEach-Object { Write-Host "  [workspace] $_" -ForegroundColor DarkGray }
    if ($script:TestRoot) {
        $logFile = Join-Path $script:TestRoot "test-que-log.txt"
        $Output | ForEach-Object { Add-Content -Path $logFile -Value "[workspace] $_" }
    }
    if ($ExitCode -eq 97) { throw "Token validation failed inside the workspace-creation child process" }
    if ($ExitCode -ne 0) { throw "Workspace creation failed (exit $ExitCode).`n$($Output -join "`n")" }
}

function Invoke-QueViaShortcut {
    <#
    .SYNOPSIS
        Runs a `que <subcommand>` through the same path as the real .lnk shortcut.
    .DESCRIPTION
        Spawns a powershell subprocess that mirrors the shortcut arguments
        (dot-sources the project script with $QueLaunchSession = $true), asserts
        that Mode 3 setup injected the `que` function, then invokes the
        requested subcommand and exits. Use this instead of direct Invoke-Que*
        calls so tests exercise the actual user entry path end-to-end.

        Non-zero exit codes throw; callers verify command effects post-hoc
        (git state, file existence) since the `que` function internally
        catches and prints errors rather than propagating them.
    .PARAMETER CloneRoot
        The clone directory whose project script to launch.
    .PARAMETER QueCommand
        The subcommand string to pass to `que` (e.g. "save", "publish lkg",
        "import foo"). Leave empty to just launch + verify setup.
    #>
    param(
        [Parameter(Mandatory=$true)][string]$CloneRoot,
        [string]$QueCommand = ""
    )

    $ScriptPath = Join-Path $CloneRoot $script:ProjectScriptName
    if (-not (Test-Path $ScriptPath)) {
        throw "$($script:ProjectScriptName) not found at: $ScriptPath"
    }

    $EscClone  = $CloneRoot  -replace "'", "''"
    $EscScript = $ScriptPath -replace "'", "''"
    # Use the real shortcut's -Command payload so the test launches exactly what the .lnk does
    $ShortcutCommand = Get-QueShortcutCommand -CloneRoot $CloneRoot

    # Inner command mirrors New-WindowsShortcut's arguments: dot-source with the
    # $QueLaunchSession sentinel so the entry-point guard runs Invoke-QueMain.
    $Inner = @"
Set-Location '$EscClone'
$ShortcutCommand
if (-not (Get-Command que -CommandType Function -ErrorAction SilentlyContinue)) {
    Write-Host 'QUETEST_FAIL_NO_QUE_FUNCTION' -ForegroundColor Red
    exit 97
}
"@
    if ($QueCommand) {
        $Inner += "`nque $QueCommand`n"
    }
    $Inner += "exit 0`n"

    $Output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $Inner 2>&1
    $ExitCode = $LASTEXITCODE

    if ($ExitCode -eq 97) {
        throw "Shortcut-style launch did NOT inject `que` function into the session. This means Mode 3 setup never ran (entry-point guard broken?). Script: $ScriptPath`nOutput:`n$($Output -join "`n")"
    }
    if ($ExitCode -ne 0) {
        throw "Shortcut-style launch of $ScriptPath failed with exit code $ExitCode.`nOutput:`n$($Output -join "`n")"
    }

    return [pscustomobject]@{
        ExitCode = $ExitCode
        Output   = @($Output)
    }
}

function Get-QueCompletionsViaShortcut {
    <#
    .SYNOPSIS
        Returns tab completion texts from the real shortcut-style QUE session.
    .PARAMETER CloneRoot
        The clone directory whose project script should be launched.
    .PARAMETER InputScript
        The command line text to pass to TabExpansion2.
    .PARAMETER CursorColumn
        Optional cursor position. Defaults to the end of InputScript.
    #>
    param(
        [Parameter(Mandatory=$true)][string]$CloneRoot,
        [Parameter(Mandatory=$true)][string]$InputScript,
        [int]$CursorColumn = -1
    )

    $ScriptPath = Join-Path $CloneRoot $script:ProjectScriptName
    if (-not (Test-Path $ScriptPath)) {
        throw "$($script:ProjectScriptName) not found at: $ScriptPath"
    }

    if ($CursorColumn -lt 0) {
        $CursorColumn = $InputScript.Length
    }

    $EscClone = $CloneRoot -replace "'", "''"
    $EscScript = $ScriptPath -replace "'", "''"
    $ShortcutCommand = Get-QueShortcutCommand -CloneRoot $CloneRoot
    $EscInput = $InputScript -replace "'", "''"

    $Inner = @"
Set-Location '$EscClone'
$ShortcutCommand
if (-not (Get-Command que -CommandType Function -ErrorAction SilentlyContinue)) {
    Write-Host 'QUETEST_FAIL_NO_QUE_FUNCTION' -ForegroundColor Red
    exit 97
}
`$Results = TabExpansion2 -InputScript '$EscInput' -CursorColumn $CursorColumn
`$CompletionTexts = @(`$Results.CompletionMatches | ForEach-Object { `$_.CompletionText })
Write-Output ('QUETEST_COMPLETIONS=' + (ConvertTo-Json -InputObject @(`$CompletionTexts) -Compress))
exit 0
"@

    $Output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $Inner 2>&1
    $ExitCode = $LASTEXITCODE

    if ($ExitCode -eq 97) {
        throw "Shortcut-style launch did NOT inject `que` function into the session. This means Mode 3 setup never ran (entry-point guard broken?). Script: $ScriptPath`nOutput:`n$($Output -join "`n")"
    }
    if ($ExitCode -ne 0) {
        throw "Shortcut-style completion query for $ScriptPath failed with exit code $ExitCode.`nOutput:`n$($Output -join "`n")"
    }

    $JsonLine = $Output | Where-Object { $_ -like 'QUETEST_COMPLETIONS=*' } | Select-Object -Last 1
    if (-not $JsonLine) {
        throw "Completion query did not return a parseable payload.`nOutput:`n$($Output -join "`n")"
    }

    $JsonPayload = $JsonLine.Substring('QUETEST_COMPLETIONS='.Length)
    return @((ConvertFrom-Json -InputObject $JsonPayload) | ForEach-Object { "$_" })
}

function Invoke-QueScriptWithInput {
    <#
    .SYNOPSIS
        Invokes the generator with automated input
    .DESCRIPTION
        Uses a temporary input file to automate responses to the generator's prompts
        This is the best approach since PowerShell's Start-Process doesn't support
        input redirection on Windows in the same way as Unix systems
    #>
    param(
        [Parameter(Mandatory=$true)]
        [string]$ScriptPath,

        [Parameter(Mandatory=$true)]
        [string[]]$InputLines,

        [Parameter(Mandatory=$false)]
        [string]$WorkingDirectory = (Get-Location)
    )

    # Create temporary input file
    $InputFile = [System.IO.Path]::GetTempFileName()
    $InputLines | Set-Content $InputFile

    try {
        # Build the PowerShell command
        $Command = @"
Set-Location '$WorkingDirectory'
Get-Content '$InputFile' | & '$ScriptPath' # que:native-pipe-ok (input to a PowerShell script, not a native program)
"@

        # Execute
        $Output = powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $Command 2>&1

        return @{
            Success = $LASTEXITCODE -eq 0
            Output = $Output
            ExitCode = $LASTEXITCODE
        }
    }
    finally {
        # Clean up temp file
        if (Test-Path $InputFile) {
            Remove-Item $InputFile -Force
        }
    }
}

function Test-ForgeRepoExists {
    <#
    .SYNOPSIS
        Checks if a forge repository exists.
    #>
    param(
        [Parameter(Mandatory=$true)]
        [string]$RepoName,

        [Parameter(Mandatory=$true)]
        [string]$Token,

        [Parameter(Mandatory=$true)]
        [string]$Owner
    )

    try {
        $headers = @{
            Authorization = "token $Token"
            Accept = "application/vnd.github.v3+json"
        }

        $url = "$script:TestApiBase/repos/$Owner/$RepoName"
        $response = Invoke-RestMethod -Uri $url -Headers $headers -Method Get -ErrorAction Stop
        return $true
    }
    catch {
        if ($_.Exception.Response.StatusCode -eq 404) {
            return $false
        }
        # Re-throw other errors
        throw
    }
}

function Get-ForgeUser {
    <#
    .SYNOPSIS
        Gets the authenticated GitHub user information.
    #>
    param(
        [Parameter(Mandatory=$true)]
        [string]$Token
    )

    try {
        $headers = @{
            Authorization = "token $Token"
            Accept = "application/vnd.github.v3+json"
        }

        $url = "$script:TestApiBase/user"
        $response = Invoke-RestMethod -Uri $url -Headers $headers -Method Get -ErrorAction Stop
        return $response
    }
    catch {
        throw "Failed to get GitHub user information: $_"
    }
}

#endregion

#region Phase 1: Pre-flight Checks

Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host "TEST-QUE: Automated End-to-End Testing" -ForegroundColor Cyan
Write-Host "============================================`n" -ForegroundColor Cyan

Write-TestStep "Starting pre-flight checks"

# Step 1.1: Validate Environment
Write-TestStep "Validating PowerShell version"
if ($PSVersionTable.PSVersion.Major -lt 5) {
    Write-TestFailure "PowerShell 5.1 or later is required. Current version: $($PSVersionTable.PSVersion)" -ExitCode 3
}
Write-TestSuccess "PowerShell version $($PSVersionTable.PSVersion) is compatible"

Write-TestStep "Verifying $($script:QueGeneratorName) exists at: $QueScript"
if (-not (Test-Path $QueScript)) {
    Write-TestFailure "$($script:QueGeneratorName) not found at path: $QueScript" -ExitCode 3
}
Write-TestSuccess "$($script:QueGeneratorName) found"

Write-TestStep "Verifying scripts are BOM-free ASCII"
try {
    Assert-PlainAsciiScript -Path $script:QueScriptPath
    Assert-PlainAsciiScript -Path $PSCommandPath
    Write-TestSuccess "$($script:QueGeneratorName) and Test-Que.ps1 are BOM-free ASCII"
}
catch {
    Write-TestFailure "Script encoding check failed: $_" -ExitCode 3
}

Write-TestStep "Verifying Git installation"
try {
    $gitVersion = & git --version 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-TestFailure "Git is not installed or not accessible" -ExitCode 3
    }
    Write-TestSuccess "Git is installed: $gitVersion"
}
catch {
    Write-TestFailure "Git is not installed or not accessible: $_" -ExitCode 3
}

Write-TestStep "Verifying Git LFS installation"
try {
    $gitLfsVersion = & git lfs version 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-TestFailure "Git LFS is not installed or not accessible" -ExitCode 3
    }
    Write-TestSuccess "Git LFS is installed: $gitLfsVersion"
}
catch {
    Write-TestFailure "Git LFS is not installed or not accessible: $_" -ExitCode 3
}

# que's shared helpers the self-test also uses, loaded on their own so nothing else in the script runs yet
Write-TestStep "Loading que's shared helpers"
try {
    $QueAst = [System.Management.Automation.Language.Parser]::ParseFile($script:QueScriptPath, [ref]$null, [ref]$null)
    $QueHelperDefs = @($QueAst.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    foreach ($HelperName in @('Invoke-QueNativeWithInput', 'Get-QueStoredForgeCredential')) {
        $HelperDef = $QueHelperDefs | Where-Object { $_.Name -eq $HelperName } | Select-Object -First 1
        if (-not $HelperDef) { throw "$HelperName not found in $($script:QueGeneratorName)" }
        . ([scriptblock]::Create($HelperDef.Extent.Text))
    }
    Write-TestSuccess "Loaded Invoke-QueNativeWithInput and Get-QueStoredForgeCredential from $($script:QueGeneratorName)"
}
catch {
    Write-TestFailure "Could not load que's shared helpers: $_" -ExitCode 3
}

# Windows PowerShell 5.1 on a UTF-8 console puts a BOM before text piped to a native program. git hash-object
# shows the exact bytes git received, so a stray BOM (or any other change) gives a different hash.
Write-TestStep "Checking that text piped to git through que's helper arrives unchanged"
$BomProbe = "que-bom-probe"
$Sha1 = [System.Security.Cryptography.SHA1]::Create()
$ExpectedHashes = foreach ($Tail in @('', "`n", "`r`n")) {
    $Body = [System.Text.Encoding]::ASCII.GetBytes($BomProbe + $Tail)
    $Blob = [byte[]]([System.Text.Encoding]::ASCII.GetBytes("blob $($Body.Length)`0") + $Body)
    ($Sha1.ComputeHash($Blob) | ForEach-Object { $_.ToString('x2') }) -join ''
}
$Hashed = Invoke-QueNativeWithInput -Exe "git" -Arguments @("hash-object", "--stdin") -InputText $BomProbe
if ($Hashed.ExitCode -ne 0 -or $ExpectedHashes -notcontains "$($Hashed.Output | Select-Object -First 1)") {
    Write-TestFailure "git received different bytes than que piped (hash $($Hashed.Output -join ' '), exit $($Hashed.ExitCode)); is a BOM being added?" -ExitCode 3
}
# The same text piped without the helper shows whether this console would have added a BOM
$RawHash = "$(@($BomProbe | & git hash-object --stdin) | Select-Object -First 1)" # que:native-pipe-ok (control for the check above)
if ($ExpectedHashes -contains $RawHash) {
    Write-TestSuccess "git received the piped text unchanged (this console adds no BOM even without the helper)"
} else {
    Write-TestSuccess "git received the piped text unchanged (without the helper this console would have added a BOM)"
}

Write-TestStep "Checking that every pipe into a native program goes through que's helper"
$UnsafePipes = @()
foreach ($PipeCheckPath in @($script:QueScriptPath, $PSCommandPath)) {
    $LineNumber = 0
    foreach ($Line in [System.IO.File]::ReadAllLines($PipeCheckPath)) {
        $LineNumber++
        if ($Line -match 'que:native-pipe-ok') { continue }
        if ($Line -match '\|\s*&\s' -or $Line -match '\|\s*(git|winget|syncthing|ssh|cmd|clip)(\.exe)?(\s|$)') {
            $UnsafePipes += "$(Split-Path $PipeCheckPath -Leaf):$LineNumber  $($Line.Trim())"
        }
    }
}
if ($UnsafePipes.Count -gt 0) {
    Write-TestFailure "Text is piped into a native program without Invoke-QueNativeWithInput:`n$($UnsafePipes -join "`n")" -ExitCode 3
}
Write-TestSuccess "No pipe into a native program bypasses Invoke-QueNativeWithInput"

Write-TestStep "Verifying SyncThing accessibility"
# Try common locations for syncthing
$syncthingFound = $false
$syncthingPaths = @(
    "syncthing",  # In PATH
    "$env:ProgramFiles\Syncthing\syncthing.exe",
    "$env:LOCALAPPDATA\Syncthing\syncthing.exe"
)

foreach ($path in $syncthingPaths) {
    try {
        $null = & $path --version 2>&1
        if ($LASTEXITCODE -eq 0) {
            $syncthingFound = $true
            Write-TestSuccess "SyncThing found at: $path"
            break
        }
    }
    catch {
        # Continue checking other paths
    }
}

if (-not $syncthingFound) {
    Write-Host "WARNING: SyncThing not found in common locations. Tests may fail if $($script:QueGeneratorName) cannot find it." -ForegroundColor Yellow
}

# Step 1.2: GitHub Token Acquisition
Write-TestStep "Acquiring forge token"
if (-not $Token) {
    # Environment variables: QUE_TEST_TOKEN, then QUE_FORGE_TOKEN (the variable que itself reads)
    foreach ($TokenVar in @('QUE_TEST_TOKEN', 'QUE_FORGE_TOKEN')) {
        $VarToken = [Environment]::GetEnvironmentVariable($TokenVar)
        if ($VarToken) {
            $Token = $VarToken
            Write-Host "Using forge token from environment variable $TokenVar" -ForegroundColor Gray
            break
        }
    }
    if (-not $Token) {
        # The token git already stores for this forge (Windows Credential Manager), read the way que reads it
        $StoredToken = Get-QueStoredForgeCredential -ForgeHost $script:TestForgeHost
        if ($StoredToken) {
            $Token = $StoredToken
            Write-Host "Using the forge token git stores for $($script:TestForgeHost)" -ForegroundColor Gray
        }
        $StoredToken = $null
    }
    if (-not $Token) {
        if ($script:NonInteractive) {
            Write-TestFailure "forge token must be provided using -Token, QUE_TEST_TOKEN, QUE_FORGE_TOKEN or a credential git stores for the host when running in non-interactive mode" -ExitCode 3
        }
        Write-Host "forge access token is required for testing." -ForegroundColor Yellow
        Write-Host "The token needs 'repo' permissions to create and delete repositories." -ForegroundColor Yellow
        Write-Host "To avoid re-entering the token in this session, it will be saved to environment variable QUE_TEST_TOKEN" -ForegroundColor Yellow
        $secureToken = Read-Host "Enter forge token" -AsSecureString
        $BSTR = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureToken)
        $Token = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($BSTR)
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($BSTR)

        # Save to session environment variable for this PowerShell session only
        $env:QUE_TEST_TOKEN = $Token
        Write-Host "forge token saved to session environment variable QUE_TEST_TOKEN" -ForegroundColor Green
    }
}

if ([string]::IsNullOrWhiteSpace($Token)) {
    Write-TestFailure "forge token is required but was not provided" -ExitCode 3
}

Write-TestStep "Validating forge token"
try {
    $user = Get-ForgeUser -Token $Token
    $script:TestResults.ForgeUser = $user.login
    Write-TestSuccess "forge token is valid. Authenticated as: $($user.login)"
}
catch {
    Write-TestFailure "forge token validation failed: $_" -ExitCode 3
}
if (-not $script:TestIsGitHub) {
    # Forgejo/Gitea tokens are scoped; creating and deleting the test repo needs write:user + write:repository
    Write-TestStep "Checking token scopes on $($script:TestForgeHost)"
    try {
        $tokens = Invoke-RestMethod -Uri "$script:TestApiBase/users/$($user.login)/tokens" -Headers @{ Authorization = "token $Token" } -ErrorAction Stop
        $mine = @($tokens | Where-Object { $Token.EndsWith($_.token_last_eight) }) | Select-Object -First 1
        if (-not $mine) { throw "could not find this token in the account's token list" }
        $missing = @('write:user', 'write:repository') | Where-Object { $mine.scopes -notcontains $_ }
        if ($missing) { Write-TestFailure "Token '$($mine.name)' is missing scope(s): $($missing -join ', ')" -ExitCode 3 }
        Write-TestSuccess "Token '$($mine.name)' has scopes: $($mine.scopes -join ', ')"
    }
    catch {
        Write-Host "WARNING: could not verify token scopes ($_). Continuing." -ForegroundColor Yellow
    }
}

# Step 1.3: Pre-condition Validation
Write-TestStep "Checking if test repository already exists"
$repoExists = Test-ForgeRepoExists -RepoName $script:TestResults.ForgeRepoName -Token $Token -Owner $script:TestResults.ForgeUser

if ($repoExists) {
    $repoUrl = "$script:TestWebBase/$($script:TestResults.ForgeUser)/$($script:TestResults.ForgeRepoName)"
    Write-Host "`nWARNING: Test repository already exists!" -ForegroundColor Yellow
    Write-Host "Repository: $repoUrl" -ForegroundColor Yellow

    if (-not $KeepArtifacts) {
        Write-Host "`nThe test repository needs to be deleted to run this test." -ForegroundColor Yellow
        if ($script:NonInteractive) {
            Write-Host "Non-interactive mode: deleting existing repository without prompting." -ForegroundColor Gray
            $deleteExisting = 'y'
        }
        else {
            $deleteExisting = Read-Host "Delete existing repository '$($script:TestResults.ForgeRepoName)'? (y/N)"
        }

        if ($deleteExisting -eq 'y' -or $deleteExisting -eq 'Y') {
            if ($PSCmdlet.ShouldProcess($script:TestResults.ForgeRepoName, "delete from the forge")) {
                Write-Host "Deleting existing repository..." -ForegroundColor Cyan
                try {
                    $headers = @{
                        Authorization = "token $Token"
                        Accept = "application/vnd.github.v3+json"
                    }
                    $deleteUrl = "$script:TestApiBase/repos/$($script:TestResults.ForgeUser)/$($script:TestResults.ForgeRepoName)"
                    Invoke-RestMethod -Method Delete -Uri $deleteUrl -Headers $headers -ErrorAction Stop
                    Write-TestSuccess "Deleted existing forge repository: $repoUrl"
                    $repoExists = $false
                }
                catch {
                    Write-TestFailure "Failed to delete forge repository: $_`nPlease delete manually: $repoUrl/settings" -ExitCode 2
                }
            }
        }
    }

    if ($repoExists) {
        Write-Host "`nPlease delete this repository manually before running the test:" -ForegroundColor Yellow
        Write-Host "  1. Visit: $repoUrl/settings" -ForegroundColor Yellow
        Write-Host "  2. Scroll to 'Danger Zone'" -ForegroundColor Yellow
        Write-Host "  3. Click 'Delete this repository'" -ForegroundColor Yellow
        Write-Host "`nOr delete it through the forge API." -ForegroundColor Yellow
        Write-TestFailure "Pre-condition failed: Test repository already exists at $repoUrl" -ExitCode 2
    }
}

if (-not $repoExists) {
    Write-TestSuccess "Test repository does not exist (pre-condition met)"
}

Write-TestSuccess "All pre-flight checks passed"

#endregion

Write-Host "`n============================================" -ForegroundColor Green
Write-Host "Pre-flight checks completed successfully" -ForegroundColor Green
Write-Host "Ready to begin testing..." -ForegroundColor Green
Write-Host "============================================`n" -ForegroundColor Green

# Capture any SyncThing processes running before tests start.
$script:InitialSyncThingPIDs = @(Get-Process -Name "syncthing" -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })

#region Phase 2: Test Environment Setup

Write-TestStep "Creating test environment"

# Step 2.1: Create Temp Folder Structure
if (-not $TestRootPath) {
    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $TestRootPath = Join-Path $env:TEMP "que-test-$timestamp"
}
$script:TestResults.TestRootPath = $TestRootPath

if ($PSCmdlet.ShouldProcess($TestRootPath, "create test root directory")) {
    $script:TestRoot = New-Item -ItemType Directory -Path $TestRootPath -Force
    Write-TestSuccess "Test root created at: $($script:TestRoot.FullName)"

    # Create log file
    $logFile = Join-Path $script:TestRoot "test-que-log.txt"
    "Test-Que.ps1 Log - Started at $script:TestStartTime" | Set-Content -Path $logFile
    Write-TestSuccess "Log file created: $logFile"
}
else {
    Write-Host "WhatIf: Would create test root at $TestRootPath" -ForegroundColor Yellow
}

#endregion

#region Phase 3: First Workspace Creation

Write-TestStep "Phase 3: Creating first workspace"

# Dot-source the generator to access its functions directly
Write-Host "Loading $($script:QueGeneratorName) functions..." -ForegroundColor Cyan
. $QueScript
Initialize-QueForgeConfig -ForgeHost $script:TestForgeHost

# Load the generator's content into $queScript variable (required by New-QueRepoScript)
$script:queScript = Get-Content -Path $QueScript -Raw -Encoding UTF8

# Override Get-UserSelectionIndex to automate initialization method selection (0 = blank project)
# This allows automated testing without user interaction
if (Get-Command Get-UserSelectionIndex -ErrorAction SilentlyContinue) {
    Write-Host "Overriding Get-UserSelectionIndex for test automation..." -ForegroundColor Gray
}
function Get-UserSelectionIndex {
    Param ([string[]]$Options, [int]$Default, [switch]$DontShortcutSingleChoice)
    Write-Host "[Test automation] Auto-selecting: $($Options[0])" -ForegroundColor Gray
    return 0
}

$testRootPushed = $false
try {
    if ($PSCmdlet.ShouldProcess("first workspace", "create")) {
        # Change to test root for workspace creation
        Push-Location $script:TestRoot
        $testRootPushed = $true

        # Create test user info object
        $TestUser = Test-ForgeToken -Token $Token
        if (-not $TestUser) {
            Write-TestFailure "Failed to validate forge token for workspace creation"
        }

        Write-TestSuccess "Validated forge token for user: $($TestUser.login)"

        # Create workspace directory and change to it
        $Workspace1Name = "workspace-1"
        $Workspace1Path = Join-Path $script:TestRoot $Workspace1Name
        New-Item -ItemType Directory -Force -Path $Workspace1Path | Out-Null
        Set-Location $Workspace1Path

        Write-Host "Creating workspace at: $Workspace1Path" -ForegroundColor Cyan

        # Create the workspace in a child PowerShell so the generator never runs inside this test's scope
        Invoke-QueWorkspaceCreation -ScriptPath $script:QueScriptPath -Owner $TestUser.login -Repo $script:TestResults.ForgeRepoName -Token $Token -ForgeHost $script:TestForgeHost -WorkingDirectory $Workspace1Path

        # Validate workspace was created
        if (-not (Test-Path "$Workspace1Path\.que")) {
            Write-TestFailure "Workspace .que folder not created"
        }
        Write-TestSuccess "Workspace .que folder created"
        $StoredHost = Get-Content "$Workspace1Path\.que\forge-host" -ErrorAction SilentlyContinue
        if ($StoredHost -ne $script:TestForgeHost) {
            Write-TestFailure "Workspace .que/forge-host is '$StoredHost', expected '$($script:TestForgeHost)'"
        }
        Write-TestSuccess "Workspace remembers git host: $StoredHost"

        if (-not (Test-Path "$Workspace1Path\repo")) {
            Write-TestFailure "Workspace repo folder not created"
        }
        Write-TestSuccess "Workspace repo folder created"

        # Validate first clone was created
        $FirstClone = Get-ChildItem "$Workspace1Path\repo" -Directory | Select-Object -First 1
        if (-not $FirstClone) {
            Write-TestFailure "No clone directory found in workspace"
        }

        $FirstClonePath = $FirstClone.FullName
        Write-TestSuccess "First clone created at: $FirstClonePath"
        $script:TestResults.Workspace1ClonePath = $FirstClonePath
        $script:TestResults.Workspace1CloneName = $FirstClone.Name

        # Validate Git repository
        if (-not (Test-Path "$FirstClonePath\.git")) {
            Write-TestFailure "Git repository not initialized in clone"
        }
        Write-TestSuccess "Git repository initialized"

        # Validate GitHub repo was created and pushed
        Push-Location $FirstClonePath
        $RemoteUrl = git remote get-url origin 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-TestFailure "Git remote not configured"
        }
        Write-TestSuccess "Git remote configured: $RemoteUrl"

        # Check that initial commit was pushed
        git log -1 --oneline 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-TestFailure "No commits found in repository"
        }
        Write-TestSuccess "Initial commit found"

        # Verify clone is on its own work branch
        $CurrentBranch = git rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($CurrentBranch -ne "que/$($script:TestResults.ForgeUser)/$($FirstClone.Name)") {
            Write-TestFailure "Clone did not switch to work branch after creation. Expected que/$($script:TestResults.ForgeUser)/$($FirstClone.Name), got $CurrentBranch"
        }
        Write-TestSuccess "Clone is on work branch: $CurrentBranch"

        Pop-Location

        # Store workspace path for later phases
        $script:TestResults.Workspace1Path = $Workspace1Path

        Write-TestStep "Checking the first clone left the forge credential in Windows Credential Manager"
        if ((Get-QueStoredForgeCredential -ForgeHost $script:TestForgeHost -Login $TestUser.login) -ne $Token) {
            Write-TestFailure "git's credential manager does not return the forge token for $($TestUser.login)@$($script:TestForgeHost)"
        }
        Write-TestSuccess "git returns the forge token for $($TestUser.login)@$($script:TestForgeHost)"

        # token.dat only decrypts for the user and machine that wrote it; que must fall back to the credential git
        # stores and rewrite the file. Later phases then use the rewritten file for their forge calls.
        Write-TestStep "Recovering from an unreadable env\forge\token.dat"
        $TokenDatPath = Join-Path $Workspace1Path "env\forge\token.dat"
        Set-Content -Path $TokenDatPath -Value "not-a-protected-string"
        $SavedForgeTokenVar = $env:QUE_FORGE_TOKEN
        $env:QUE_FORGE_TOKEN = $null
        try {
            $Recovered = Get-QueForgeToken -WorkspaceRoot $Workspace1Path 3>$null
        } finally {
            $env:QUE_FORGE_TOKEN = $SavedForgeTokenVar
        }
        if (-not $Recovered) {
            Write-TestFailure "Get-QueForgeToken found no working token after token.dat was corrupted (is a credential for $($script:TestForgeHost) stored in git?)"
        }
        if ($Recovered.Source -ne 'git') {
            Write-TestFailure "Expected the token from git's stored credential, got source '$($Recovered.Source)'"
        }
        $Rewritten = Get-SecureForgeToken -WorkspaceRoot $Workspace1Path
        if (-not $Rewritten -or -not (Test-ForgeToken -Token $Rewritten)) {
            Write-TestFailure "token.dat was not rewritten with a working token"
        }
        $Rewritten = $null; $Recovered = $null
        Write-TestSuccess "que recovered the forge token from git's stored credential and rewrote token.dat"

        Write-TestSuccess "First workspace created successfully"
    }
}
catch {
    Write-TestFailure "Workspace creation failed: $($_.Exception.Message)"
}
finally {
    if ($testRootPushed) {
        Pop-Location
    }
}

#endregion

#region Phase 4: Second Workspace from Generated Script

Write-TestStep "Phase 4: Creating second workspace using generated script"

try {
    if ($PSCmdlet.ShouldProcess("second workspace", "create")) {
        # Step 4.1: Locate the generated que-<repo>.ps1 script from first workspace
        $FirstClone = Get-ChildItem "$($script:TestResults.Workspace1Path)\repo" -Directory | Select-Object -First 1
        if (-not $FirstClone) {
            Write-TestFailure "Could not find first clone directory"
        }

        $GeneratedScript = Join-Path $FirstClone.FullName $script:ProjectScriptName
        if (-not (Test-Path $GeneratedScript)) {
            Write-TestFailure "Generated script not found at: $GeneratedScript"
        }
        Write-TestSuccess "Found generated script: $GeneratedScript"

        # Step 4.2: Create second workspace directory
        $Workspace2Path = Join-Path $script:TestRoot "workspace-2"
        New-Item -ItemType Directory -Force -Path $Workspace2Path | Out-Null
        Write-TestSuccess "Created workspace-2 directory: $Workspace2Path"

        # Change to the new workspace directory
        Push-Location $Workspace2Path

        # Remove functions from the generator to avoid conflicts (unload the namespace)
        # Get list of functions that were defined by the generator
        $FunctionsToRemove = @(
            'Find-QueWorkspace', 'Get-AvailableSyncThingPort', 'Get-SecureForgeToken',
            'Set-SecureForgeToken', 'Store-GitCredentials', 'Invoke-QueNativeWithInput', 'Get-QueStoredForgeCredential', 'Get-QueForgeToken', 'Test-ForgeToken',
            'Get-NextCloneName', 'Find-UProjectFile', 'New-WindowsShortcut',
            'Test-IsAdmin', 'Install-NetFx3WithElevation', 'Sync-WingetPackage',
            'Get-UserSelectionIndex', 'Get-EpicGamesLauncherExecutable', 'Get-UnrealEngineInstallDirectory',
            'Get-SyncThingExecutable', 'Ensure-SyncThingRunning', 'Invoke-WithLfsSkip', 'Get-QueLfsPointerFiles', 'Sync-QueLfsFiles',
            'Configure-SyncThingFolders', 'Update-SyncThingDevices', 'Get-QueSyncThingConfigProblems', 'Write-QueSyncThingConfigResult', 'Get-QueSyncThingInfo', 'Get-QueSyncThingDevicesFromScript', 'Sync-QueSyncThingDevicesAfterMerge', 'Get-QueSyncThingPeerState', 'Get-QueSyncThingAcceptWaitSeconds', 'Wait-QueSyncThingAccept', 'Write-GitConfigFiles',
            'Write-UEGitConfigFiles', 'Install-AllDependencies', 'New-QueRepoScript',
            'Ensure-QueCloneOnWorkBranch', 'Resolve-QueCloneName', 'Get-QueLogin', 'Get-QueDefaultWorkBranch',
            'Initialize-QueForgeConfig', 'Get-QueCloneUrl', 'Import-QueWorkspaceForge', 'Expand-QueReadme', 'Write-QueTokenError',
            'New-QueWorkspace', 'New-QueClone', 'Invoke-QueMain'
        )

        foreach ($FuncName in $FunctionsToRemove) {
            if (Get-Command $FuncName -ErrorAction SilentlyContinue) {
                Remove-Item "Function:\$FuncName" -ErrorAction SilentlyContinue
            }
        }
        Write-Host "Unloaded $($script:QueGeneratorName) functions to avoid namespace conflicts" -ForegroundColor Gray

        # Create the second workspace from the GENERATED script in a child PowerShell; its constants carry owner/repo/host
        . $GeneratedScript
        $script:queScript = Get-Content -Path $GeneratedScript -Raw -Encoding UTF8
        $GenConstants = Get-QueGeneratedConstants -ScriptPath $GeneratedScript
        Write-Host "Creating second workspace for $($GenConstants.Owner)/$($GenConstants.Repo) on $($GenConstants.ForgeHost)..." -ForegroundColor Cyan
        if ($GenConstants.ForgeHost -ne $script:TestForgeHost) {
            Write-TestFailure "Generated script carries forge host '$($GenConstants.ForgeHost)', expected '$($script:TestForgeHost)'"
        }
        Write-TestSuccess "Generated script carries forge host: $($GenConstants.ForgeHost)"
        Invoke-QueWorkspaceCreation -ScriptPath $GeneratedScript -Owner $GenConstants.Owner -Repo $GenConstants.Repo -Token $Token -ForgeHost $GenConstants.ForgeHost -WorkingDirectory $Workspace2Path
        Pop-Location

        # Step 4.3: Validate second workspace
        if (-not (Test-Path "$Workspace2Path\.que")) {
            Write-TestFailure "Second workspace .que folder not created"
        }
        Write-TestSuccess "Second workspace .que folder created"

        if (-not (Test-Path "$Workspace2Path\repo")) {
            Write-TestFailure "Second workspace repo folder not created"
        }
        Write-TestSuccess "Second workspace repo folder created"

        # Validate clone was created
        $SecondClone = Get-ChildItem "$Workspace2Path\repo" -Directory | Select-Object -First 1
        if (-not $SecondClone) {
            Write-TestFailure "No clone directory found in second workspace"
        }
        Write-TestSuccess "Second workspace clone created at: $($SecondClone.FullName)"
        $script:TestResults.Workspace2ClonePath = $SecondClone.FullName
        $script:TestResults.Workspace2CloneName = $SecondClone.Name

        # Verify second clone is on its own work branch
        Push-Location $SecondClone.FullName
        $CurrentBranch = git rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($CurrentBranch -ne "que/$($script:TestResults.ForgeUser)/$($SecondClone.Name)") {
            Pop-Location
            Write-TestFailure "Second clone did not switch to work branch after creation. Expected que/$($script:TestResults.ForgeUser)/$($SecondClone.Name), got $CurrentBranch"
        }
        Write-TestSuccess "Second clone is on work branch: $CurrentBranch"
        Pop-Location

        # Verify SyncThing is running (should have 2 instances now)
        Start-Sleep -Seconds 3  # Give SyncThing time to start
        $SyncCount = Get-SyncThingProcessCount
        if ($SyncCount -lt 2) {
            Write-Host "WARNING: Expected 2 SyncThing processes, found $SyncCount" -ForegroundColor Yellow
            Write-Host "This may be expected if SyncThing instances share the same process" -ForegroundColor Yellow
        } else {
            Write-TestSuccess "SyncThing processes running: $SyncCount"
        }

        # Store second workspace path
        $script:TestResults.Workspace2Path = $Workspace2Path

        Write-TestSuccess "Second workspace created successfully"
    }
}
catch {
    Write-TestFailure "Second workspace creation failed: $($_.Exception.Message)"
}

#endregion

#region Phase 5: Git LFS Commit Test

Write-TestStep "Phase 5: Creating and publishing LFS-tracked file"

try {
    if ($PSCmdlet.ShouldProcess("LFS test file", "create and push")) {
        # Step 5.1: Create LFS-tracked file in second workspace
        if (-not $script:TestResults.Workspace2Path) {
            Write-TestFailure "Second workspace not available for LFS test"
        }

        $SecondClonePath = $script:TestResults.Workspace2ClonePath
        $SecondCloneName = $script:TestResults.Workspace2CloneName
        if (-not $SecondClonePath -or -not (Test-Path $SecondClonePath)) {
            $SecondClone = Get-ChildItem "$($script:TestResults.Workspace2Path)\repo" -Directory | Select-Object -First 1
            if (-not $SecondClone) {
                Write-TestFailure "Could not find second workspace clone directory"
            }
            $SecondClonePath = $SecondClone.FullName
            $SecondCloneName = $SecondClone.Name
            $script:TestResults.Workspace2ClonePath = $SecondClonePath
            $script:TestResults.Workspace2CloneName = $SecondCloneName
        }

        Write-Host "Using second workspace clone: $SecondClonePath" -ForegroundColor Cyan

        Push-Location $SecondClonePath

        # Create a .uasset file (tracked by LFS per .gitattributes)
        $LfsFile = "TestAsset.uasset"
        $TestContent = "This is a test Unreal asset file for LFS tracking validation. Created at $(Get-Date -Format 'o')"
        Set-Content -Path $LfsFile -Value $TestContent
        Write-TestSuccess "Created test .uasset file: $LfsFile"

        # Step 5.2: Save work to que/<clone> and publish to main (with default tag)
        # Run via shortcut-style launch so we test the real user path (que save / que publish).
        Invoke-QueViaShortcut -CloneRoot $SecondClonePath -QueCommand "save" | Out-Null
        $SavedBranch = git -C $SecondClonePath rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($SavedBranch -ne "que/$($script:TestResults.ForgeUser)/$SecondCloneName") {
            Pop-Location
            Write-TestFailure "Unexpected save branch name. Expected que/$($script:TestResults.ForgeUser)/$SecondCloneName, got $SavedBranch"
        }
        Write-TestSuccess "Saved changes via 'que save' on branch: $SavedBranch"

        Invoke-QueViaShortcut -CloneRoot $SecondClonePath -QueCommand "publish lkg" | Out-Null
        Write-TestSuccess "Published via 'que publish lkg' to main and updated tag 'lkg'"

        # Ensure clone returns to its work branch after publish (new flow)
        Ensure-QueCloneOnWorkBranch -CloneRoot $SecondClonePath -SkipIfDirty:$true
        $CurrentBranch = git rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($CurrentBranch -ne "que/$($script:TestResults.ForgeUser)/$SecondCloneName") {
            Pop-Location
            Write-TestFailure "Clone did not return to work branch after publish. Expected que/$($script:TestResults.ForgeUser)/$SecondCloneName, got $CurrentBranch"
        }
        Write-TestSuccess "Clone is on work branch after publish: $CurrentBranch"

        # Verify remote work branch exists
        $BranchRef = "refs/remotes/origin/que/$($script:TestResults.ForgeUser)/$SecondCloneName"
        git show-ref --verify $BranchRef 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Pop-Location
            Write-TestFailure "Remote branch not found after publish: que/$($script:TestResults.ForgeUser)/$SecondCloneName"
        }
        Write-TestSuccess "Remote work branch exists: que/$($script:TestResults.ForgeUser)/$SecondCloneName"

        # Verify the file is tracked by LFS
        $LfsLs = git lfs ls-files
        if ($LfsLs -match $LfsFile) {
            Write-TestSuccess "File is tracked by LFS: $LfsFile"
        } else {
            Write-Host "WARNING: File may not be properly tracked by LFS" -ForegroundColor Yellow
            Write-Host "LFS files: $LfsLs" -ForegroundColor Gray
        }

        Pop-Location

        Write-TestSuccess "LFS commit test completed successfully"
    }
}
catch {
    if (Get-Location | Select-Object -ExpandProperty Path | Where-Object { $_ -ne $script:TestRoot }) {
        Pop-Location
    }
    Write-TestFailure "LFS commit test failed: $($_.Exception.Message)"
}

#endregion

#region Phase 6: SyncThing Peer Auto-Addition Test

Write-TestStep "Phase 6: Testing automatic SyncThing peer addition and folder sharing"

try {
    if ($PSCmdlet.ShouldProcess("SyncThing peer auto-addition", "test")) {
        # Step 6.1: Launch workspace 2's .lnk to trigger device ID registration
        Write-Host "`nStep 6.1: Launching workspace 2 to register its SyncThing device ID" -ForegroundColor Cyan

        $Workspace2Clone = Get-ChildItem "$($script:TestResults.Workspace2Path)\repo" -Directory | Select-Object -First 1
        if (-not $Workspace2Clone) {
            Write-TestFailure "Could not find workspace 2 clone directory"
        }

        $Workspace2ClonePath = $Workspace2Clone.FullName
        $Workspace2CloneName = $Workspace2Clone.Name
        $Workspace2LnkPath = Join-Path $script:TestResults.Workspace2Path "open-$Workspace2CloneName.lnk"
        $Workspace2ScriptPath = Join-Path $Workspace2ClonePath $script:ProjectScriptName

        if (-not (Test-Path $Workspace2LnkPath)) {
            Write-TestFailure "Workspace 2 .lnk file not found at: $Workspace2LnkPath"
        }
        Write-TestSuccess "Found workspace 2 shortcut: $Workspace2LnkPath"

        # Launch via the same code path as the .lnk shortcut (dot-source with
        # $QueLaunchSession). This triggers Mode 3 setup which registers the
        # current SyncThing device ID by rewriting the script's own device list.
        Write-Host "Launching workspace 2 via shortcut-style invocation..." -ForegroundColor Gray
        Push-Location $Workspace2ClonePath

        $LaunchResult = Invoke-QueViaShortcut -CloneRoot $Workspace2ClonePath
        $LaunchOutput = $LaunchResult.Output
        Write-TestSuccess "Shortcut-style launch completed; 'que' function was defined in session"

        Pop-Location

        Write-Host "Launch output (last 10 lines):" -ForegroundColor Gray
        $LaunchOutput | Select-Object -Last 10 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }

        # Step 6.2: Verify the script was modified (has local diff)
        Write-Host "`nStep 6.2: Verifying que script was modified with device ID" -ForegroundColor Cyan

        Push-Location $Workspace2ClonePath

        # Check git status for changes
        $GitStatus = git status --porcelain $script:ProjectScriptName 2>&1

        if ([string]::IsNullOrWhiteSpace($GitStatus)) {
            Write-Host "WARNING: No changes detected in que script. Device ID may already be registered." -ForegroundColor Yellow
            Write-Host "This may be expected if the script was already modified in an earlier phase." -ForegroundColor Yellow
        } else {
            Write-TestSuccess "Que script has local changes (device ID was added)"
            Write-Host "Git status: $GitStatus" -ForegroundColor Gray
        }

        # Check git diff to see what changed
        $GitDiff = git diff $script:ProjectScriptName 2>&1
        if ($GitDiff) {
            Write-Host "`nChanges in que script:" -ForegroundColor Gray
            $GitDiff | Select-Object -First 20 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }

            # Look for SyncThingDevices in the diff
            if ($GitDiff -match '\$SyncThingDevices') {
                Write-TestSuccess "Detected SyncThingDevices array modification in diff"
            }
        }

        # Step 6.3: Publish the change using que workflow commands
        Write-Host "`nStep 6.3: Publishing SyncThing device ID via 'que publish'" -ForegroundColor Cyan

        Invoke-QueViaShortcut -CloneRoot $Workspace2ClonePath -QueCommand "publish" | Out-Null
        Write-TestSuccess "Published device ID change via 'que publish'"

        # Ensure clone returns to its work branch after publish (new flow)
        Ensure-QueCloneOnWorkBranch -CloneRoot $Workspace2ClonePath -SkipIfDirty:$true
        $CurrentBranch = git rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($CurrentBranch -ne "que/$($script:TestResults.ForgeUser)/$Workspace2CloneName") {
            Pop-Location
            Write-TestFailure "Clone did not return to work branch after publish. Expected que/$($script:TestResults.ForgeUser)/$Workspace2CloneName, got $CurrentBranch"
        }
        Write-TestSuccess "Clone is on work branch after publish: $CurrentBranch"

        Pop-Location

        # Step 6.4: Switch to workspace 1 and update
        Write-Host "`nStep 6.4: Updating workspace 1" -ForegroundColor Cyan

        $Workspace1Clone = Get-ChildItem "$($script:TestResults.Workspace1Path)\repo" -Directory | Select-Object -First 1
        if (-not $Workspace1Clone) {
            Write-TestFailure "Could not find workspace 1 clone directory"
        }

        $Workspace1ClonePath = $Workspace1Clone.FullName
        $Workspace1CloneName = $Workspace1Clone.Name

        Push-Location $Workspace1ClonePath

        # 'que update' applies device IDs the merge brought in, so workspace 2 is usually added here rather than at the next launch
        $UpdateOutputString = (@((Invoke-QueViaShortcut -CloneRoot $Workspace1ClonePath -QueCommand "update").Output) | ForEach-Object { "$_" }) -join "`n"
        Write-TestSuccess "Updated workspace 1 via 'que update'"

        # Verify the que script was updated
        $Workspace1ScriptPath = Join-Path $Workspace1ClonePath $script:ProjectScriptName
        $ScriptContent = Get-Content $Workspace1ScriptPath -Raw

        if ($ScriptContent -match '\$SyncThingDevices\s*=\s*@\(') {
            Write-TestSuccess "Que script contains SyncThingDevices array"

            # Extract device IDs to see if there are multiple
            if ($ScriptContent -match '\$SyncThingDevices\s*=\s*@\(([^)]+)\)') {
                $DevicesBlock = $matches[1]
                $DeviceCount = ([regex]::Matches($DevicesBlock, '"([^"]+)"')).Count
                Write-Host "Found $DeviceCount device ID(s) in script" -ForegroundColor Gray

                if ($DeviceCount -ge 2) {
                    Write-TestSuccess "Multiple device IDs found (workspace 1 and workspace 2)"
                } elseif ($DeviceCount -eq 1) {
                    Write-Host "Only 1 device ID found. This may be expected if workspaces share device IDs." -ForegroundColor Yellow
                } else {
                    Write-Host "No device IDs found in array" -ForegroundColor Yellow
                }
            }
        }

        Pop-Location

        # Step 6.5: Launch workspace 1's .lnk to trigger peer addition
        Write-Host "`nStep 6.5: Launching workspace 1 to add workspace 2 as peer" -ForegroundColor Cyan

        $Workspace1LnkPath = Join-Path $script:TestResults.Workspace1Path "open-$Workspace1CloneName.lnk"

        if (-not (Test-Path $Workspace1LnkPath)) {
            Write-TestFailure "Workspace 1 .lnk file not found at: $Workspace1LnkPath"
        }
        Write-TestSuccess "Found workspace 1 shortcut: $Workspace1LnkPath"

        # Launch via shortcut path to trigger peer addition in Mode 3 setup.
        Write-Host "Launching workspace 1 via shortcut-style invocation..." -ForegroundColor Gray
        Push-Location $Workspace1ClonePath

        $LaunchResult = Invoke-QueViaShortcut -CloneRoot $Workspace1ClonePath
        $LaunchOutput = $LaunchResult.Output
        Write-TestSuccess "Shortcut-style launch completed; 'que' function was defined in session"

        Pop-Location

        Write-Host "Launch output (last 20 lines):" -ForegroundColor Gray
        $LaunchOutput | Select-Object -Last 20 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }

        # Step 6.6: Verify peer was added and folders were shared
        Write-Host "`nStep 6.6: Verifying SyncThing peer addition and folder sharing" -ForegroundColor Cyan

        # Look for specific messages in the launch output
        $LaunchOutputString = ($LaunchOutput -join "`n") + "`n" + $UpdateOutputString

        if ($LaunchOutputString -match "Adding SyncThing peer|Accepting teammate's new SyncThing device") {
            Write-TestSuccess "Detected peer addition in update or launch output"
        } else {
            Write-Host "No peer addition detected. Peer may already be configured." -ForegroundColor Yellow
        }

        if ($LaunchOutputString -match "Sharing.*folder with peer") {
            Write-TestSuccess "Detected folder sharing in update or launch output"
        } else {
            Write-Host "No folder sharing detected in output" -ForegroundColor Yellow
        }

        # Additional verification: Check SyncThing config directly
        Push-Location $Workspace1ClonePath

        # Get the syncthing executable path from the workspace
        $SyncThingHome = Join-Path $script:TestResults.Workspace1Path "env\syncthing-home"
        if (Test-Path $SyncThingHome) {
            # Try to list configured devices
            $SyncThingExe = $null
            $SyncThingPaths = @(
                "syncthing",
                "$env:ProgramFiles\Syncthing\syncthing.exe",
                "$env:LOCALAPPDATA\Syncthing\syncthing.exe"
            )

            foreach ($path in $SyncThingPaths) {
                try {
                    $null = & $path --version 2>&1
                    if ($LASTEXITCODE -eq 0) {
                        $SyncThingExe = $path
                        break
                    }
                }
                catch { }
            }

            if ($SyncThingExe) {
                # Read SyncThing config to get GUI address and API key
                $ConfigXml = Join-Path $SyncThingHome "config.xml"
                if (Test-Path $ConfigXml) {
                    [xml]$Config = Get-Content $ConfigXml
                    $GuiAddress = $Config.configuration.gui.address
                    $ApiKey = $Config.configuration.gui.apikey

                    if ($GuiAddress -and $ApiKey) {
                        $DeviceList = & $SyncThingExe cli --home="$SyncThingHome" --gui-address="$GuiAddress" --gui-apikey="$ApiKey" config devices list 2>&1

                        if ($DeviceList) {
                            $DeviceCount = @($DeviceList).Count
                            Write-Host "SyncThing has $DeviceCount configured device(s)" -ForegroundColor Gray

                            if ($DeviceCount -ge 2) {
                                Write-TestSuccess "Multiple devices configured in SyncThing"
                            }
                        }

                        # Verify required folders exist (catches missing CLI args/regressions)
                        $ExpectedLfsId = "$($script:TestResults.ForgeRepoName)-lfs"
                        $ExpectedDepotId = "$($script:TestResults.ForgeRepoName)-depot"
                        $FolderList = & $SyncThingExe cli --home="$SyncThingHome" --gui-address="$GuiAddress" --gui-apikey="$ApiKey" config folders list 2>&1
                        if (-not $FolderList) {
                            Write-TestFailure "SyncThing folder list is empty; expected $ExpectedLfsId and $ExpectedDepotId"
                        }
                        $HasLfs = $FolderList -contains $ExpectedLfsId
                        $HasDepot = $FolderList -contains $ExpectedDepotId
                        if (-not $HasLfs) {
                            Write-TestFailure "SyncThing LFS folder missing from config: $ExpectedLfsId"
                        }
                        if (-not $HasDepot) {
                            Write-TestFailure "SyncThing depot folder missing from config: $ExpectedDepotId"
                        }
                        Write-TestSuccess "SyncThing folders present: $ExpectedLfsId, $ExpectedDepotId"
                    }
                }
            }
        }

        Pop-Location

        # State, not log lines: read SyncThing's live configuration with que's own check
        Write-TestStep "Checking SyncThing's live configuration (folders, peer, sharing)"
        $StInfo1 = Get-QueSyncThingInfo -WorkspaceRoot $script:TestResults.Workspace1Path
        $StInfo2 = Get-QueSyncThingInfo -WorkspaceRoot $script:TestResults.Workspace2Path
        if (-not $StInfo1 -or -not $StInfo2) { Write-TestFailure "Could not read the SyncThing API key or port of a test workspace" }
        $StDevice2 = (Invoke-RestMethod -Uri "http://$($StInfo2.GuiAddress)/rest/system/status" -Headers @{ 'X-API-Key' = $StInfo2.ApiKey } -TimeoutSec 10 -ErrorAction Stop).myID
        $StProblems = @(Get-QueSyncThingConfigProblems -WorkspaceRoot $script:TestResults.Workspace1Path -SyncThingInfo $StInfo1 -DeviceIds @($StDevice2))
        $StProblems += @(Get-QueSyncThingConfigProblems -WorkspaceRoot $script:TestResults.Workspace2Path -SyncThingInfo $StInfo2 | ForEach-Object { "workspace 2: $_" })
        if ($StProblems.Count -gt 0) {
            Write-TestFailure "SyncThing configuration is incomplete:`n$($StProblems -join "`n")"
        }
        Write-TestSuccess "Both workspaces have both folders; workspace 1 has workspace 2's device and shares both folders with it"

        Write-TestStep "A failed SyncThing configuration is reported as a failure"
        $BadStInfo = @{ GuiAddress = $StInfo1.GuiAddress; ApiKey = 'not-the-api-key' }
        $BadStOutput = (@(Configure-SyncThingFolders -WorkspaceRoot $script:TestResults.Workspace1Path -SyncThingInfo $BadStInfo 6>&1 2>$null) | ForEach-Object { "$_" }) -join "`n"
        if ($BadStOutput -match 'configured successfully') {
            Write-TestFailure "que reported success with a wrong SyncThing API key:`n$BadStOutput"
        }
        if ($BadStOutput -notmatch 'SyncThing is not fully configured') {
            Write-TestFailure "que did not report the SyncThing failure with a wrong API key:`n$BadStOutput"
        }
        Write-TestSuccess "With a wrong API key que reports 'SyncThing is not fully configured' instead of success"

        Write-TestSuccess "SyncThing peer auto-addition test completed"
    }
}
catch {
    if (Get-Location | Select-Object -ExpandProperty Path | Where-Object { $_ -ne $script:TestRoot }) {
        Pop-Location
    }
    Write-TestFailure "SyncThing peer auto-addition test failed: $($_.Exception.Message)"
}

#endregion

#region Phase 7: SyncThing Depot Test

Write-TestStep "Phase 7: Testing SyncThing depot synchronization"

try {
    if ($PSCmdlet.ShouldProcess("SyncThing depot sync", "test")) {
        # Step 7.1: Create File in Second Workspace Depot
        Write-Host "`nStep 7.1: Creating test file in workspace 2 depot" -ForegroundColor Cyan

        if (-not $script:TestResults.Workspace2Path) {
            Write-TestFailure "Second workspace not available for depot sync test"
        }

        # Locate depot folder in second workspace
        $Workspace2DepotPath = Join-Path $script:TestResults.Workspace2Path "sync\depot"
        if (-not (Test-Path $Workspace2DepotPath)) {
            Write-TestFailure "Depot folder not found in workspace 2: $Workspace2DepotPath"
        }
        Write-TestSuccess "Found workspace 2 depot: $Workspace2DepotPath"

        # Create test file with timestamp
        $TestFileName = "test-syncthing-file.txt"
        $TestFileContent = "SyncThing test created at $(Get-Date -Format 'o')`nThis file validates depot synchronization between workspaces."
        $SourceFilePath = Join-Path $Workspace2DepotPath $TestFileName

        Set-Content -Path $SourceFilePath -Value $TestFileContent -Encoding UTF8
        Write-TestSuccess "Created test file: $SourceFilePath"
        Write-Host "File content: $TestFileContent" -ForegroundColor Gray

        # Step 7.2: Wait for Sync to First Workspace
        Write-Host "`nStep 7.2: Waiting for file to sync to workspace 1" -ForegroundColor Cyan

        if (-not $script:TestResults.Workspace1Path) {
            Write-TestFailure "First workspace not available for depot sync test"
        }

        $Workspace1DepotPath = Join-Path $script:TestResults.Workspace1Path "sync\depot"
        if (-not (Test-Path $Workspace1DepotPath)) {
            Write-TestFailure "Depot folder not found in workspace 1: $Workspace1DepotPath"
        }

        $TargetFilePath = Join-Path $Workspace1DepotPath $TestFileName
        Write-Host "Target path: $TargetFilePath" -ForegroundColor Gray

        # Use Wait-ForFile with configured timeout
        $Synced = Wait-ForFile -Path $TargetFilePath -TimeoutSeconds $Timeout -PollIntervalSeconds 2

        # If timeout occurs, offer to wait longer
        while (-not $Synced) {
            Write-Host "`nFile did not sync within ${Timeout}s timeout" -ForegroundColor Yellow

            # Display diagnostic information
            $SyncCount = Get-SyncThingProcessCount
            Write-Host "SyncThing instances running: $SyncCount" -ForegroundColor Yellow

            if ($SyncCount -lt 2) {
                Write-Host "WARNING: Expected 2 SyncThing instances for sync to work" -ForegroundColor Yellow
            }

            # Ask user if they want to continue waiting
            if (Wait-ForUserConfirmation -Message "SyncThing file sync timeout.") {
                Write-Host "Waiting another ${Timeout}s..." -ForegroundColor Cyan
                $Synced = Wait-ForFile -Path $TargetFilePath -TimeoutSeconds $Timeout -PollIntervalSeconds 2
            }
            else {
                Write-TestFailure "SyncThing depot sync failed: File did not appear in workspace 1 after timeout"
            }
        }

        # Step 7.3: Validate Sync Contents
        Write-Host "`nStep 7.3: Validating synced file contents" -ForegroundColor Cyan

        # Read both files
        $SourceContent = Get-Content -Path $SourceFilePath -Raw -Encoding UTF8
        $TargetContent = Get-Content -Path $TargetFilePath -Raw -Encoding UTF8

        # Compare contents
        if ($SourceContent -ne $TargetContent) {
            Write-Host "Source content: $SourceContent" -ForegroundColor Red
            Write-Host "Target content: $TargetContent" -ForegroundColor Red
            Write-TestFailure "File synced but contents don't match"
        }

        Write-TestSuccess "File contents match between workspaces"

        # Verify file metadata
        $SourceFile = Get-Item $SourceFilePath
        $TargetFile = Get-Item $TargetFilePath

        Write-Host "Source file size: $($SourceFile.Length) bytes" -ForegroundColor Gray
        Write-Host "Target file size: $($TargetFile.Length) bytes" -ForegroundColor Gray

        if ($SourceFile.Length -ne $TargetFile.Length) {
            Write-Host "WARNING: File sizes differ" -ForegroundColor Yellow
        }

        Write-TestSuccess "SyncThing depot synchronization test completed successfully"
    }
}
catch {
    Write-TestFailure "SyncThing depot sync test failed: $($_.Exception.Message)"
}

#endregion

#region Phase 8: Git Pull LFS Validation

Write-TestStep "Phase 8: Testing Git LFS pull with SyncThing cache synchronization"

try {
    if ($PSCmdlet.ShouldProcess("Git LFS pull", "test")) {
        # Step 8.1: Identify the LFS file and its cache object
        Write-Host "`nStep 8.1: Identifying LFS file from Phase 5" -ForegroundColor Cyan

        if (-not $script:TestResults.Workspace2Path) {
            Write-TestFailure "Second workspace not available for LFS pull test"
        }

        $Workspace2Clone = Get-ChildItem "$($script:TestResults.Workspace2Path)\repo" -Directory | Select-Object -First 1
        if (-not $Workspace2Clone) {
            Write-TestFailure "Could not find workspace 2 clone directory"
        }

        $Workspace2ClonePath = $Workspace2Clone.FullName
        $LfsFileName = "TestAsset.uasset"
        $LfsFilePath = Join-Path $Workspace2ClonePath $LfsFileName

        if (-not (Test-Path $LfsFilePath)) {
            Write-TestFailure "LFS test file not found at: $LfsFilePath (Phase 5 may have failed)"
        }
        Write-TestSuccess "Found LFS test file: $LfsFilePath"

        # Get the LFS object hash for this file
        Push-Location $Workspace2ClonePath
        $LfsLsOutput = git lfs ls-files -n 2>&1
        if ($LASTEXITCODE -ne 0) {
            Pop-Location
            Write-TestFailure "Failed to list LFS files in workspace 2"
        }

        # Extract the OID (object ID) for the test file
        $LfsInfo = git lfs ls-files -l | Where-Object { $_ -match $LfsFileName }
        if (-not $LfsInfo) {
            Pop-Location
            Write-TestFailure "Test file not tracked by LFS: $LfsFileName"
        }

        # Parse the OID from the ls-files output (format: "OID - filename")
        if ($LfsInfo -match '([a-f0-9]{64})') {
            $LfsOid = $matches[1]
            Write-TestSuccess "LFS object ID: $LfsOid"
        }
        else {
            Pop-Location
            Write-TestFailure "Could not parse LFS object ID from: $LfsInfo"
        }

        Pop-Location

        # Step 8.2: Wait for LFS cache object to sync via SyncThing
        Write-Host "`nStep 8.2: Waiting for LFS cache to sync from workspace 2 to workspace 1" -ForegroundColor Cyan

        if (-not $script:TestResults.Workspace1Path) {
            Write-TestFailure "First workspace not available for LFS pull test"
        }

        # LFS cache is in sync/git-lfs with structure: lfs/objects/XX/YY/XXYY...
        $LfsOidPrefix = $LfsOid.Substring(0, 2)
        $LfsOidSuffix = $LfsOid.Substring(2, 2)
        $LfsCacheRelativePath = "lfs\objects\$LfsOidPrefix\$LfsOidSuffix\$LfsOid"

        $Workspace1LfsCachePath = Join-Path $script:TestResults.Workspace1Path "sync\git-lfs\$LfsCacheRelativePath"
        Write-Host "Expected LFS cache path: $Workspace1LfsCachePath" -ForegroundColor Gray

        # Wait for the LFS object to sync
        $LfsSynced = Wait-ForFile -Path $Workspace1LfsCachePath -TimeoutSeconds $Timeout -PollIntervalSeconds 2

        # If timeout occurs, offer to wait longer
        while (-not $LfsSynced) {
            Write-Host "`nLFS cache file did not sync within ${Timeout}s timeout" -ForegroundColor Yellow

            # Display diagnostic information
            $SyncCount = Get-SyncThingProcessCount
            Write-Host "SyncThing instances running: $SyncCount" -ForegroundColor Yellow

            if ($SyncCount -lt 2) {
                Write-Host "WARNING: Expected 2 SyncThing instances for sync to work" -ForegroundColor Yellow
            }

            # Check if the source file exists in workspace 2
            $Workspace2LfsCachePath = Join-Path $script:TestResults.Workspace2Path "sync\git-lfs\$LfsCacheRelativePath"
            if (Test-Path $Workspace2LfsCachePath) {
                Write-Host "Source LFS cache file exists in workspace 2: $Workspace2LfsCachePath" -ForegroundColor Gray
            }
            else {
                Write-Host "WARNING: Source LFS cache file not found in workspace 2: $Workspace2LfsCachePath" -ForegroundColor Yellow
            }

            # Ask user if they want to continue waiting
            if (Wait-ForUserConfirmation -Message "LFS cache sync timeout.") {
                Write-Host "Waiting another ${Timeout}s..." -ForegroundColor Cyan
                $LfsSynced = Wait-ForFile -Path $Workspace1LfsCachePath -TimeoutSeconds $Timeout -PollIntervalSeconds 2
            }
            else {
                Write-TestFailure "LFS cache sync failed: File did not appear in workspace 1 LFS cache after timeout"
            }
        }

        Write-TestSuccess "LFS cache object synced to workspace 1 via SyncThing"

        # Step 8.3: Update workspace 1 and verify LFS file checkout
        Write-Host "`nStep 8.3: Running que update in workspace 1" -ForegroundColor Cyan

        $Workspace1ClonePath = $script:TestResults.Workspace1ClonePath
        if (-not $Workspace1ClonePath -or -not (Test-Path $Workspace1ClonePath)) {
            $Workspace1Clone = Get-ChildItem "$($script:TestResults.Workspace1Path)\repo" -Directory | Select-Object -First 1
            if (-not $Workspace1Clone) {
                Write-TestFailure "Could not find workspace 1 clone directory"
            }
            $Workspace1ClonePath = $Workspace1Clone.FullName
            $script:TestResults.Workspace1ClonePath = $Workspace1ClonePath
        }

        Push-Location $Workspace1ClonePath

        Invoke-QueViaShortcut -CloneRoot $Workspace1ClonePath -QueCommand "update" | Out-Null
        Write-TestSuccess "'que update' completed successfully"

        # Step 8.4: Verify LFS file is checked out (not a pointer)
        Write-Host "`nStep 8.4: Verifying LFS file is properly checked out" -ForegroundColor Cyan

        $Workspace1LfsFilePath = Join-Path $Workspace1ClonePath $LfsFileName

        if (-not (Test-Path $Workspace1LfsFilePath)) {
            Pop-Location
            Write-TestFailure "LFS file not found after pull: $Workspace1LfsFilePath"
        }
        Write-TestSuccess "LFS file exists in workspace 1: $Workspace1LfsFilePath"

        # Read the file content to verify it's not a pointer
        $FileContent = Get-Content -Path $Workspace1LfsFilePath -Raw -ErrorAction Stop

        # Check if it's an LFS pointer (pointers start with "version https://git-lfs.github.com")
        if ($FileContent -match "^version https://git-lfs\.github\.com") {
            Pop-Location
            Write-Host "File content (pointer detected):" -ForegroundColor Red
            Write-Host $FileContent -ForegroundColor Red
            Write-TestFailure "LFS file is still a pointer, not properly downloaded"
        }

        Write-TestSuccess "LFS file is properly checked out (not a pointer)"

        # Verify content matches between workspaces
        $Workspace2FileContent = Get-Content -Path $LfsFilePath -Raw -ErrorAction Stop
        if ($FileContent -ne $Workspace2FileContent) {
            Pop-Location
            Write-Host "Workspace 1 content: $FileContent" -ForegroundColor Red
            Write-Host "Workspace 2 content: $Workspace2FileContent" -ForegroundColor Red
            Write-TestFailure "LFS file content doesn't match between workspaces"
        }

        Write-TestSuccess "LFS file content matches between workspaces"

        # Display file info
        $FileInfo = Get-Item $Workspace1LfsFilePath
        Write-Host "LFS file size: $($FileInfo.Length) bytes" -ForegroundColor Gray
        Write-Host "LFS file content: $($FileContent.Substring(0, [Math]::Min(100, $FileContent.Length)))..." -ForegroundColor Gray

        Pop-Location

        Write-TestSuccess "Git LFS pull with SyncThing cache synchronization test completed successfully"
    }
}
catch {
    if (Get-Location | Select-Object -ExpandProperty Path | Where-Object { $_ -ne $script:TestRoot }) {
        Pop-Location
    }
    Write-TestFailure "Git LFS pull test failed: $($_.Exception.Message)"
}

#endregion

#region Phase 9: Multiple Clones Test

Write-TestStep "Phase 9: Testing multiple clones within a workspace"

try {
    if ($PSCmdlet.ShouldProcess("second clone in workspace 1", "create")) {
        # Step 9.1: Load the generated script and create second clone
        Write-Host "`nStep 9.1: Creating second clone in first workspace" -ForegroundColor Cyan

        if (-not $script:TestResults.Workspace1Path) {
            Write-TestFailure "First workspace not available for multiple clones test"
        }

        # Use the primary clone as the source for que clone
        $Workspace1PrimaryClonePath = $script:TestResults.Workspace1ClonePath
        $Workspace1PrimaryCloneName = $script:TestResults.Workspace1CloneName
        if (-not $Workspace1PrimaryClonePath -or -not (Test-Path $Workspace1PrimaryClonePath)) {
            $Workspace1Clone = Get-ChildItem "$($script:TestResults.Workspace1Path)\repo" -Directory | Select-Object -First 1
            if (-not $Workspace1Clone) {
                Write-TestFailure "Could not find first workspace clone directory"
            }
            $Workspace1PrimaryClonePath = $Workspace1Clone.FullName
            $Workspace1PrimaryCloneName = $Workspace1Clone.Name
            $script:TestResults.Workspace1ClonePath = $Workspace1PrimaryClonePath
            $script:TestResults.Workspace1CloneName = $Workspace1PrimaryCloneName
        }

        $GeneratedScript = Join-Path $Workspace1PrimaryClonePath $script:ProjectScriptName
        if (-not (Test-Path $GeneratedScript)) {
            Write-TestFailure "Generated script not found at: $GeneratedScript"
        }
        Write-TestSuccess "Found generated script: $GeneratedScript"

        # Count existing clones before creating new one
        $ExistingClones = @(Get-ChildItem "$($script:TestResults.Workspace1Path)\repo" -Directory)
        $ExistingCloneCount = $ExistingClones.Count
        Write-Host "Existing clones in workspace 1: $ExistingCloneCount" -ForegroundColor Gray

        # Remove any previously loaded functions to avoid conflicts
        $FunctionsToRemove = @(
            'Find-QueWorkspace', 'Get-AvailableSyncThingPort', 'Get-SecureForgeToken',
            'Set-SecureForgeToken', 'Store-GitCredentials', 'Invoke-QueNativeWithInput', 'Get-QueStoredForgeCredential', 'Get-QueForgeToken', 'Test-ForgeToken',
            'Get-NextCloneName', 'Find-UProjectFile', 'New-WindowsShortcut',
            'Test-IsAdmin', 'Install-NetFx3WithElevation', 'Sync-WingetPackage',
            'Get-UserSelectionIndex', 'Get-EpicGamesLauncherExecutable', 'Get-UnrealEngineInstallDirectory',
            'Get-SyncThingExecutable', 'Ensure-SyncThingRunning', 'Invoke-WithLfsSkip', 'Get-QueLfsPointerFiles', 'Sync-QueLfsFiles',
            'Configure-SyncThingFolders', 'Update-SyncThingDevices', 'Get-QueSyncThingConfigProblems', 'Write-QueSyncThingConfigResult', 'Get-QueSyncThingInfo', 'Get-QueSyncThingDevicesFromScript', 'Sync-QueSyncThingDevicesAfterMerge', 'Get-QueSyncThingPeerState', 'Get-QueSyncThingAcceptWaitSeconds', 'Wait-QueSyncThingAccept', 'Write-GitConfigFiles',
            'Write-UEGitConfigFiles', 'Install-AllDependencies', 'New-QueRepoScript',
            'Ensure-QueCloneOnWorkBranch', 'Resolve-QueCloneName', 'Get-QueLogin', 'Get-QueDefaultWorkBranch',
            'Initialize-QueForgeConfig', 'Get-QueCloneUrl', 'Import-QueWorkspaceForge', 'Expand-QueReadme', 'Write-QueTokenError',
            'New-QueWorkspace', 'New-QueClone', 'Invoke-QueMain', 'Invoke-QueGit',
            'Get-QueCurrentBranch', 'Resolve-QueWorkBranchInput', 'Get-QueRemoteWorkBranchNames',
            'Get-QueCloneNameFromPath', 'Invoke-QueMerge',
            'Invoke-QuePushWithRetry', 'Invoke-QueStashAll', 'Invoke-QueSaveCommand',
            'Invoke-QueLoadCommand', 'Invoke-QueImportCommand', 'Invoke-QueUpdateCommand',
            'Invoke-QueRenameCommand', 'Invoke-QueResetCommand', 'Invoke-QuePublishCommand',
            'Invoke-QueNewCommand', 'Invoke-QueCloneCommand'
        )

        foreach ($FuncName in $FunctionsToRemove) {
            if (Get-Command $FuncName -ErrorAction SilentlyContinue) {
                Remove-Item "Function:\$FuncName" -ErrorAction SilentlyContinue
            }
        }
        Write-Host "Cleared function namespace" -ForegroundColor Gray

        # Dot-source the generated script to load its functions
        Write-Host "Loading generated script functions..." -ForegroundColor Cyan
        . $GeneratedScript

        # Load the generated script content into $queScript variable
        $script:queScript = Get-Content -Path $GeneratedScript -Raw -Encoding UTF8

        # Validate forge token
        $TestUser = Test-ForgeToken -Token $Token
        if (-not $TestUser) {
            Write-TestFailure "Failed to validate forge token for clone creation"
        }

        # NOTE: Direct Invoke-QueCloneCommand call is a deliberate "last resort"
        # here -- the real `que clone` user path unconditionally launches the new
        # clone's .lnk shortcut in a detached window, which would leak a
        # powershell process and race with subsequent test assertions. -SkipLaunch
        # is not exposed through the hosted `que` function since real users
        # always want the new clone to open. The .lnk invocation path is already
        # covered by Phase 6's Invoke-QueViaShortcut calls.
        Write-Host "Creating second clone in workspace 1 (direct call with -SkipLaunch)..." -ForegroundColor Cyan
        $NewCloneRoot = Invoke-QueCloneCommand -WorkspaceRoot $script:TestResults.Workspace1Path `
                                              -SourceCloneRoot $Workspace1PrimaryClonePath `
                                              -SkipLaunch
        $NewCloneName = Split-Path $NewCloneRoot -Leaf
        Write-TestSuccess "Second clone created via que clone: $NewCloneRoot"

        # Verify the new clone is on its own work branch
        Push-Location $NewCloneRoot
        $CurrentBranch = git rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($CurrentBranch -ne "que/$($script:TestResults.ForgeUser)/$NewCloneName") {
            Pop-Location
            Write-TestFailure "New clone did not switch to work branch after creation. Expected que/$($script:TestResults.ForgeUser)/$NewCloneName, got $CurrentBranch"
        }
        Write-TestSuccess "New clone is on work branch: $CurrentBranch"

        # The new clone has full LFS files, not pointers
        $PointerLines = @(git lfs ls-files --long 2>$null | Where-Object { "$_" -match '^[0-9a-f]{64} - ' })
        if ($PointerLines.Count -gt 0) {
            Pop-Location
            Write-TestFailure "New clone still has $($PointerLines.Count) LFS pointer files, for example: $($PointerLines[0])"
        }
        $ClonedLfsFile = Join-Path $NewCloneRoot $LfsFileName
        if ((Test-Path $ClonedLfsFile) -and ((Get-Content -Path $ClonedLfsFile -Raw) -match "^version https://git-lfs\.github\.com")) {
            Pop-Location
            Write-TestFailure "LFS file in the new clone is a pointer: $ClonedLfsFile"
        }
        Write-TestSuccess "New clone has full LFS files"
        Pop-Location

        # Step 9.2: Validate Clone Structure
        Write-Host "`nStep 9.2: Validating clone structure" -ForegroundColor Cyan

        # Count clones after creation
        $AllClones = @(Get-ChildItem "$($script:TestResults.Workspace1Path)\repo" -Directory)
        $NewCloneCount = $AllClones.Count

        if ($NewCloneCount -le $ExistingCloneCount) {
            Write-TestFailure "Second clone was not created. Expected $($ExistingCloneCount + 1) clones, found $NewCloneCount"
        }
        Write-TestSuccess "Clone count increased from $ExistingCloneCount to $NewCloneCount"

        if ($NewCloneCount -ne 2) {
            Write-Host "WARNING: Expected exactly 2 clones in workspace 1, found $NewCloneCount" -ForegroundColor Yellow
        }

        # List all clones
        Write-Host "Clones in workspace 1:" -ForegroundColor Gray
        foreach ($clone in $AllClones) {
            Write-Host "  - $($clone.Name)" -ForegroundColor Gray
        }

        # Verify each clone is a valid git repository
        foreach ($clone in $AllClones) {
            $ClonePath = $clone.FullName
            $GitDir = Join-Path $ClonePath ".git"

            if (-not (Test-Path $GitDir)) {
                Write-TestFailure "Clone is not a valid git repository: $ClonePath"
            }

            # Verify remote URL
            Push-Location $ClonePath
            $RemoteUrl = git remote get-url origin 2>&1
            if ($LASTEXITCODE -ne 0) {
                Pop-Location
                Write-TestFailure "Git remote not configured in clone: $ClonePath"
            }
            Write-Host "  Clone $($clone.Name) remote: $RemoteUrl" -ForegroundColor Gray

            # Verify it's pointing to the correct repository
            if ($RemoteUrl -notmatch $script:TestResults.ForgeRepoName) {
                Pop-Location
                Write-TestFailure "Clone has incorrect remote URL: $RemoteUrl (expected: $($script:TestResults.ForgeRepoName))"
            }

            Pop-Location
        }

        Write-TestSuccess "All clones are valid git repositories with correct remotes"

        # Verify .lnk shortcuts exist for all clones
        foreach ($clone in $AllClones) {
            $LnkPath = Join-Path $script:TestResults.Workspace1Path "open-$($clone.Name).lnk"
            if (-not (Test-Path $LnkPath)) {
                Write-Host "WARNING: Shortcut not found for clone $($clone.Name): $LnkPath" -ForegroundColor Yellow
            } else {
                Write-Host "  Found shortcut: open-$($clone.Name).lnk" -ForegroundColor Gray
            }
        }

        # Verify directory structure matches expected pattern
        Write-Host "`nExpected directory structure:" -ForegroundColor Gray
        Write-Host "  $($script:TestResults.Workspace1Path)/" -ForegroundColor Gray
        Write-Host "    +-- repo/" -ForegroundColor Gray
        Write-Host "        +-- $($AllClones[0].Name)/" -ForegroundColor Gray
        if ($AllClones.Count -ge 2) {
            Write-Host "        +-- $($AllClones[1].Name)/" -ForegroundColor Gray
        }
        Write-Host "    +-- sync/" -ForegroundColor Gray
        Write-Host "    +-- env/" -ForegroundColor Gray
        Write-Host "    +-- .que/" -ForegroundColor Gray

        # Step 9.3: Validate que import between clone branches
        Write-Host "`nStep 9.3: Importing changes between clone branches" -ForegroundColor Cyan

        $PrimaryClonePath = $Workspace1PrimaryClonePath
        $PrimaryCloneName = $Workspace1PrimaryCloneName
        $SecondaryClone = $AllClones | Where-Object { $_.FullName -ne $PrimaryClonePath } | Select-Object -First 1
        if (-not $SecondaryClone) {
            Write-TestFailure "Could not locate secondary clone for import test"
        }
        $SecondaryClonePath = $SecondaryClone.FullName
        $SecondaryCloneName = $SecondaryClone.Name

        # Create change on the primary clone and save to its branch (via 'que save')
        Push-Location $PrimaryClonePath
        $ImportFile = "import-from-$PrimaryCloneName.txt"
        $ImportContent = "Import test from $PrimaryCloneName at $(Get-Date -Format 'o')"
        Set-Content -Path $ImportFile -Value $ImportContent -Encoding UTF8
        Invoke-QueViaShortcut -CloneRoot $PrimaryClonePath -QueCommand "save" | Out-Null
        $PrimaryBranch = git -C $PrimaryClonePath rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($PrimaryBranch -ne "que/$($script:TestResults.ForgeUser)/$PrimaryCloneName") {
            Pop-Location
            Write-TestFailure "Unexpected primary branch name. Expected que/$($script:TestResults.ForgeUser)/$PrimaryCloneName, got $PrimaryBranch"
        }
        Write-TestSuccess "Created and saved import change via 'que save' on $PrimaryBranch"
        Pop-Location

        # Ensure secondary branch exists (via 'que save'), then 'que import'
        Push-Location $SecondaryClonePath
        Invoke-QueViaShortcut -CloneRoot $SecondaryClonePath -QueCommand "save" | Out-Null
        $SecondaryBranch = git -C $SecondaryClonePath rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($SecondaryBranch -ne "que/$($script:TestResults.ForgeUser)/$SecondaryCloneName") {
            Pop-Location
            Write-TestFailure "Unexpected secondary branch name. Expected que/$($script:TestResults.ForgeUser)/$SecondaryCloneName, got $SecondaryBranch"
        }
        Write-TestSuccess "Ensured secondary branch exists via 'que save': $SecondaryBranch"

        Invoke-QueViaShortcut -CloneRoot $SecondaryClonePath -QueCommand "import $PrimaryCloneName" | Out-Null
        Write-TestSuccess "Imported que/$($script:TestResults.ForgeUser)/$PrimaryCloneName into $SecondaryBranch via 'que import'"

        $ImportedFilePath = Join-Path $SecondaryClonePath $ImportFile
        if (-not (Test-Path $ImportedFilePath)) {
            Pop-Location
            Write-TestFailure "Imported file missing after import: $ImportedFilePath"
        }
        Write-TestSuccess "Imported file present in secondary clone: $ImportedFilePath"

        Invoke-QueViaShortcut -CloneRoot $SecondaryClonePath -QueCommand "save" | Out-Null
        $PostImportBranch = git -C $SecondaryClonePath rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($PostImportBranch -ne $SecondaryBranch) {
            Pop-Location
            Write-TestFailure "Post-import save returned unexpected branch. Expected $SecondaryBranch, got $PostImportBranch"
        }
        Write-TestSuccess "Saved imported changes via 'que save' on branch: $PostImportBranch"
        Pop-Location

        # Step 9.4: Validate tab completion through the real shortcut session
        Write-Host "`nStep 9.4: Validating que tab completion" -ForegroundColor Cyan

        $PrimaryPrefixLength = [Math]::Min(2, $PrimaryCloneName.Length)
        $PrimaryPrefix = $PrimaryCloneName.Substring(0, $PrimaryPrefixLength)

        $LoadSubcommandCompletions = Get-QueCompletionsViaShortcut -CloneRoot $SecondaryClonePath -InputScript "que lo"
        if ($LoadSubcommandCompletions -notcontains "load") {
            Write-TestFailure "Tab completion for 'que lo' did not include 'load'. Results: $($LoadSubcommandCompletions -join ', ')"
        }
        Write-TestSuccess "Subcommand completion includes 'load'"

        $ImportSubcommandCompletions = Get-QueCompletionsViaShortcut -CloneRoot $SecondaryClonePath -InputScript "que imp"
        if ($ImportSubcommandCompletions -notcontains "import") {
            Write-TestFailure "Tab completion for 'que imp' did not include 'import'. Results: $($ImportSubcommandCompletions -join ', ')"
        }
        Write-TestSuccess "Subcommand completion includes 'import'"

        $LoadBranchCompletions = Get-QueCompletionsViaShortcut -CloneRoot $SecondaryClonePath -InputScript "que load $PrimaryPrefix"
        if ($LoadBranchCompletions -notcontains $PrimaryCloneName) {
            Write-TestFailure "Tab completion for 'que load $PrimaryPrefix' did not include '$PrimaryCloneName'. Results: $($LoadBranchCompletions -join ', ')"
        }
        if ($LoadBranchCompletions | Where-Object { $_ -like 'origin/que/*' -or $_ -like 'que/*' }) {
            Write-TestFailure "Bare load completion returned prefixed branch names. Results: $($LoadBranchCompletions -join ', ')"
        }
        Write-TestSuccess "Load completion returns normalized bare branch names"

        $ImportBranchCompletions = Get-QueCompletionsViaShortcut -CloneRoot $SecondaryClonePath -InputScript "que import $PrimaryPrefix"
        if ($ImportBranchCompletions -notcontains $PrimaryCloneName) {
            Write-TestFailure "Tab completion for 'que import $PrimaryPrefix' did not include '$PrimaryCloneName'. Results: $($ImportBranchCompletions -join ', ')"
        }
        if ($ImportBranchCompletions | Where-Object { $_ -like 'origin/que/*' -or $_ -like 'que/*' }) {
            Write-TestFailure "Bare import completion returned prefixed branch names. Results: $($ImportBranchCompletions -join ', ')"
        }
        Write-TestSuccess "Import completion returns normalized bare branch names"

        $FullLocalPrefixCompletions = Get-QueCompletionsViaShortcut -CloneRoot $SecondaryClonePath -InputScript "que load que/$($script:TestResults.ForgeUser)/$PrimaryPrefix"
        if ($FullLocalPrefixCompletions -notcontains "que/$($script:TestResults.ForgeUser)/$PrimaryCloneName") {
            Write-TestFailure "Tab completion for 'que load que/$($script:TestResults.ForgeUser)/$PrimaryPrefix' did not include 'que/$($script:TestResults.ForgeUser)/$PrimaryCloneName'. Results: $($FullLocalPrefixCompletions -join ', ')"
        }
        Write-TestSuccess "Load completion preserves a typed 'que/' prefix"

        $FullRemotePrefixCompletions = Get-QueCompletionsViaShortcut -CloneRoot $SecondaryClonePath -InputScript "que load origin/que/$($script:TestResults.ForgeUser)/$PrimaryPrefix"
        if ($FullRemotePrefixCompletions -notcontains "origin/que/$($script:TestResults.ForgeUser)/$PrimaryCloneName") {
            Write-TestFailure "Tab completion for 'que load origin/que/$($script:TestResults.ForgeUser)/$PrimaryPrefix' did not include 'origin/que/$($script:TestResults.ForgeUser)/$PrimaryCloneName'. Results: $($FullRemotePrefixCompletions -join ', ')"
        }
        Write-TestSuccess "Load completion preserves a typed 'origin/que/' prefix"

        # Step 9.5: Named clones get que/<login>/<name> branches and flat folders
        Write-Host "`nStep 9.5: Validating named clones" -ForegroundColor Cyan
        $Login = $script:TestResults.ForgeUser
        $NameCases = @(
            @{ Name = 'aurelia';                Login = $Login; Branch = "que/$Login/aurelia";  Folder = 'aurelia' }
            @{ Name = "$Login/aurelia";         Login = $Login; Branch = "que/$Login/aurelia";  Folder = 'aurelia' }
            @{ Name = "$Login\aurelia";         Login = $Login; Branch = "que/$Login/aurelia";  Folder = 'aurelia' }
            @{ Name = 'gaston/foo';                Login = $Login; Branch = 'que/gaston/foo';         Folder = 'gaston-foo' }
            @{ Name = "$Login/area/topic";      Login = $Login; Branch = "que/$Login/area/topic"; Folder = 'area-topic' }
            @{ Name = 'que/whuhaau';            Login = $Login; Branch = 'que/whuhaau';         Folder = 'whuhaau' }
            @{ Name = "origin/que/$Login/x";    Login = $Login; Branch = "que/$Login/x";        Folder = 'x' }
            @{ Name = 'solo';                   Login = $null;  Branch = 'que/solo';            Folder = 'solo' }
        )
        foreach ($Case in $NameCases) {
            $Spec = Resolve-QueCloneName -Name $Case.Name -Login $Case.Login
            if (-not $Spec -or $Spec.WorkBranch -ne $Case.Branch -or $Spec.Folder -ne $Case.Folder) {
                Write-TestFailure "Resolve-QueCloneName '$($Case.Name)' gave '$($Spec.WorkBranch)' in '$($Spec.Folder)', expected '$($Case.Branch)' in '$($Case.Folder)'"
            }
        }
        foreach ($BadName in @('', 'a b', '../x', 'x.lock', '.hidden', '-x')) {
            if (Resolve-QueCloneName -Name $BadName -Login $Login) {
                Write-TestFailure "Resolve-QueCloneName accepted invalid name '$BadName'"
            }
        }
        Write-TestSuccess "Resolve-QueCloneName maps names to branches and folders"

        foreach ($Case in @(@{ Name = "$Login/named-clone"; Branch = "que/$Login/named-clone"; Folder = 'named-clone' },
                            @{ Name = 'someone/feature'; Branch = 'que/someone/feature'; Folder = 'someone-feature' })) {
            $NamedCloneRoot = Invoke-QueCloneCommand -WorkspaceRoot $script:TestResults.Workspace1Path `
                                                       -SourceCloneRoot $Workspace1PrimaryClonePath `
                                                       -CloneName $Case.Name -SkipLaunch
            $ExpectedRoot = Join-Path $script:TestResults.Workspace1Path "repo\$($Case.Folder)"
            if ($NamedCloneRoot -ne $ExpectedRoot -or -not (Test-Path (Join-Path $ExpectedRoot '.git'))) {
                Write-TestFailure "que clone $($Case.Name) made '$NamedCloneRoot', expected '$ExpectedRoot'"
            }
            $NamedBranch = git -C $NamedCloneRoot rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
            if ($NamedBranch -ne $Case.Branch) {
                Write-TestFailure "que clone $($Case.Name) is on '$NamedBranch', expected '$($Case.Branch)'"
            }
            if (-not (Test-Path (Join-Path $script:TestResults.Workspace1Path "open-$($Case.Folder).lnk"))) {
                Write-TestFailure "que clone $($Case.Name) did not create open-$($Case.Folder).lnk"
            }
            Write-TestSuccess "que clone $($Case.Name) made repo\$($Case.Folder) on $($Case.Branch) with its shortcut"
        }

        # The branch a clone is on is its work branch: a rename and someone else's branch both stay put
        $NamedCloneRoot = Join-Path $script:TestResults.Workspace1Path 'repo\named-clone'
        $OtherCloneRoot = Join-Path $script:TestResults.Workspace1Path 'repo\someone-feature'
        Invoke-QueViaShortcut -CloneRoot $NamedCloneRoot -QueCommand "rename renamed-clone" | Out-Null
        Invoke-QueViaShortcut -CloneRoot $NamedCloneRoot -QueCommand "info" | Out-Null
        $RenamedBranch = git -C $NamedCloneRoot rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($RenamedBranch -ne "que/$Login/renamed-clone") {
            Write-TestFailure "After 'que rename renamed-clone' and another command the clone is on '$RenamedBranch', expected 'que/$Login/renamed-clone'"
        }
        Write-TestSuccess "Rename is kept across commands: $RenamedBranch"
        Invoke-QueViaShortcut -CloneRoot $OtherCloneRoot -QueCommand "info" | Out-Null
        $OtherBranch = git -C $OtherCloneRoot rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($OtherBranch -ne 'que/someone/feature') {
            Write-TestFailure "A clone on someone else's branch moved to '$OtherBranch' after a command, expected 'que/someone/feature'"
        }
        Write-TestSuccess "A clone on someone else's branch stays on it: $OtherBranch"

        # A clone on the older default que/<clone> is moved to que/<login>/<clone> without touching origin
        git -C $NamedCloneRoot switch -q -c que/named-clone 2>&1 | Out-Null
        git -C $NamedCloneRoot config branch.que/named-clone.remote origin
        git -C $NamedCloneRoot config branch.que/named-clone.merge refs/heads/que/named-clone
        Invoke-QueViaShortcut -CloneRoot $NamedCloneRoot | Out-Null
        $MigratedBranch = git -C $NamedCloneRoot rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if ($MigratedBranch -ne "que/$Login/named-clone") {
            Write-TestFailure "A clone on que/named-clone was not moved to que/$Login/named-clone when its session opened (on '$MigratedBranch')"
        }
        git -C $NamedCloneRoot show-ref --verify --quiet refs/heads/que/named-clone
        if ($LASTEXITCODE -eq 0) {
            Write-TestFailure "The old que/named-clone branch still exists after the move"
        }
        git -C $NamedCloneRoot rev-parse --abbrev-ref '@{upstream}' 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-TestFailure "The moved branch still tracks the old upstream"
        }
        Write-TestSuccess "A clone on que/<clone> moves to que/$Login/<clone> and drops the old upstream"

        # 'que save' is a backup and skips the repository's pre-push hook; 'que publish' runs it and stops there
        $HookPath = Join-Path $OtherCloneRoot '.git\hooks\pre-push'
        $SavedHook = if (Test-Path $HookPath) { [IO.File]::ReadAllText($HookPath) } else { $null }
        [IO.File]::WriteAllText($HookPath, "#!/bin/sh`nread line`necho ""QUETEST_HOOK_REFUSED [`$line]"" >&2`nexit 1`n")
        Set-Content -Path (Join-Path $OtherCloneRoot 'gated-change.txt') -Value "gated $(Get-Date -Format o)"
        $SaveOutput = (Invoke-QueViaShortcut -CloneRoot $OtherCloneRoot -QueCommand "save").Output -join "`n"
        $OtherHead = git -C $OtherCloneRoot rev-parse HEAD 2>&1 | Select-Object -First 1
        $RemoteOther = git -C $OtherCloneRoot ls-remote origin refs/heads/que/someone/feature 2>&1 | Select-Object -First 1
        if ($SaveOutput -match 'QUETEST_HOOK_REFUSED' -or "$RemoteOther" -notmatch "^$OtherHead") {
            Write-TestFailure "'que save' should push past a refusing pre-push hook. Remote: '$RemoteOther', HEAD $OtherHead. Output:`n$SaveOutput"
        }
        Write-TestSuccess "'que save' backs up the branch without running the pre-push hook"
        $MainBefore = git -C $OtherCloneRoot ls-remote origin refs/heads/main 2>&1 | Select-Object -First 1
        $PublishOutput = (Invoke-QueViaShortcut -CloneRoot $OtherCloneRoot -QueCommand "publish").Output -join "`n"
        $MainAfter = git -C $OtherCloneRoot ls-remote origin refs/heads/main 2>&1 | Select-Object -First 1
        if ($PublishOutput -notmatch [regex]::Escape("QUETEST_HOOK_REFUSED [refs/heads/que/someone/feature $OtherHead refs/heads/que/someone/feature $OtherHead]") -or $MainAfter -ne $MainBefore -or $PublishOutput -match 'merging origin') {
            Write-TestFailure "'que publish' should run the pre-push hook with git's ref line and stop when it refuses. main $MainBefore -> $MainAfter. Output:`n$PublishOutput"
        }
        Write-TestSuccess "'que publish' runs the pre-push hook and stops when it refuses"

        # With the hook passing, publish merges the branch through a pull request
        if ($null -ne $SavedHook) { [IO.File]::WriteAllText($HookPath, $SavedHook) } else { Remove-Item $HookPath }
        $PublishOutput = (Invoke-QueViaShortcut -CloneRoot $OtherCloneRoot -QueCommand "publish quetest-tag").Output -join "`n"
        git -C $OtherCloneRoot fetch -q origin main 2>&1 | Out-Null
        $TagSha = "$(git -C $OtherCloneRoot ls-remote origin refs/tags/quetest-tag 2>&1 | Select-Object -First 1)".Split("`t")[0]
        $MergeParent = git -C $OtherCloneRoot rev-parse "$TagSha^2" 2>&1 | Select-Object -First 1
        if ($MergeParent -ne $OtherHead) {
            Write-TestFailure "The publish tag should name the pull request's merge commit (second parent $OtherHead); it names $TagSha (second parent '$MergeParent')"
        }
        Write-TestSuccess "The publish tag names the pull request's merge commit"
        git -C $OtherCloneRoot merge-base --is-ancestor $OtherHead origin/main
        $InMain = $LASTEXITCODE -eq 0
        $MainSubject = git -C $OtherCloneRoot log -1 --format=%s origin/main 2>&1 | Select-Object -First 1
        $StillOnBranch = git -C $OtherCloneRoot rev-parse --abbrev-ref HEAD 2>&1 | Select-Object -First 1
        if (-not $InMain -or $PublishOutput -notmatch 'pull request #\d+' -or $StillOnBranch -ne 'que/someone/feature') {
            Write-TestFailure "'que publish' should merge the branch into main through a pull request and stay on it. In main: $InMain, main tip '$MainSubject', branch '$StillOnBranch'. Output:`n$PublishOutput"
        }
        Write-TestSuccess "'que publish' merged through a pull request ('$MainSubject') and stayed on $StillOnBranch"

        Write-TestSuccess "Multiple clones test completed successfully"
    }
}
catch {
    if (Get-Location | Select-Object -ExpandProperty Path | Where-Object { $_ -ne $script:TestRoot }) {
        Pop-Location
    }
    Write-TestFailure "Multiple clones test failed: $($_.Exception.Message)"
}

#endregion

#region Phase 10: Summary and Reporting

function Show-TestSummary {
    $duration = (Get-Date) - $script:TestStartTime
    $durationMinutes = [math]::Round($duration.TotalMinutes, 2)

    Write-Host "`n============================================" -ForegroundColor Cyan
    Write-Host "TEST-QUE SUMMARY REPORT" -ForegroundColor Cyan
    Write-Host "============================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Test Duration: $durationMinutes minutes"
    Write-Host "Steps Completed: $($script:TestResults.StepsCompleted)"
    Write-Host "Steps Failed: $($script:TestResults.StepsFailed)"

    if ($script:TestResults.StepsFailed -eq 0) {
        Write-Host "Status: SUCCESS" -ForegroundColor Green
    }
    else {
        Write-Host "Status: FAILED" -ForegroundColor Red
    }

    Write-Host ""
    Write-Host "Forge repository:" -ForegroundColor Cyan
    Write-Host "  - Name: $($script:TestResults.ForgeRepoName)"
    Write-Host "  - Owner: $($script:TestResults.ForgeUser)"
    Write-Host "  - URL: $script:TestWebBase/$($script:TestResults.ForgeUser)/$($script:TestResults.ForgeRepoName)"

    if ($script:TestResults.Workspace1Path) {
        Write-Host ""
        Write-Host "Workspaces Created:" -ForegroundColor Cyan
        Write-Host "  1. $($script:TestResults.Workspace1Path)"
        if ($script:TestResults.Workspace2Path) {
            Write-Host "  2. $($script:TestResults.Workspace2Path)"
        }
    }

    if ($script:TestResults.SyncThingPIDs.Count -gt 0) {
        Write-Host ""
        Write-Host "SyncThing Processes:" -ForegroundColor Cyan
        foreach ($SyncThingPid in $script:TestResults.SyncThingPIDs) {
            Write-Host "  - PID: $SyncThingPid"
        }
    }

    $testRootDisplay = $null
    if ($script:TestRoot) {
        $testRootDisplay = $script:TestRoot.FullName
    }
    elseif ($script:TestResults.TestRootPath) {
        $testRootDisplay = $script:TestResults.TestRootPath
    }

    Write-Host ""
    if ($testRootDisplay) {
        Write-Host "Test Root: $testRootDisplay"
    }
    else {
        Write-Host "Test Root: (not created)"
    }
    Write-Host "============================================`n" -ForegroundColor Cyan
}

#endregion

#region Phase 11: Cleanup and User Prompts


#endregion

# Show summary and cleanup
$testRootPath = $null
if ($script:TestRoot) {
    $testRootPath = $script:TestRoot.FullName
}
$script:TestResults.SyncThingPIDs = Get-TestSyncThingProcessIds -TestRootPath $testRootPath -BaselinePids $script:InitialSyncThingPIDs
Show-TestSummary
Invoke-Cleanup

# Exit with appropriate code
if ($script:TestResults.StepsFailed -eq 0) {
    Write-Host "All tests passed!" -ForegroundColor Green
    exit 0
}
else {
    Write-Host "Tests failed!" -ForegroundColor Red
    exit 1
}
