# Canonical offline installer and first-install convenience entry point.
[CmdletBinding()]
param([ValidateSet('Verify','Install','Rollback','Prepare','Accept','Maintenance','Preflight','Deploy')][string]$Action='Verify',
      [string]$PackagePath,
      [ValidatePattern('^[a-fA-F0-9]{64}$')][string]$ExpectedSha256,
      [ValidatePattern('^[a-f0-9]{40}$')][string]$ExpectedCommit,
      [switch]$RemoteAcceptanceConfirmed,
      [switch]$ReplaceUnaccepted,
      [ValidatePattern('^tunnel_[a-f0-9]{32}$')][string]$TunnelId,
      [ValidateSet('STANDARD','INTERNET')][string]$NetworkMode)
$ErrorActionPreference='Stop'
$installer=Join-Path $PSScriptRoot 'installer\Install-Native.ps1'
if($Action -notin @('Preflight','Deploy')){
    if($TunnelId -or $NetworkMode){throw 'DEPLOY_ARGUMENTS_ONLY'}
    & $installer @PSBoundParameters
    return
}
Set-StrictMode -Version Latest
if(-not $ExpectedCommit -or -not $ExpectedSha256){throw 'DEPLOY_PACKAGE_PIN_REQUIRED'}
if(-not $TunnelId -or -not $NetworkMode){throw 'DEPLOY_TUNNEL_AND_MODE_REQUIRED'}
if($RemoteAcceptanceConfirmed -or $ReplaceUnaccepted){throw 'DEPLOY_UNEXPECTED_SWITCH'}
if(-not $PackagePath){$PackagePath=Join-Path $PSScriptRoot 'WindowsAdminMCP-win-x64.zip'}
if(-not $IsWindows -or $PSVersionTable.PSVersion.Major -lt 7 -or
   [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64'){throw 'WINDOWS_X64_PWSH7_REQUIRED'}
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
if(-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'ADMIN_REQUIRED'}
if($identity.IsSystem -or [Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0){throw 'LOCAL_INTERACTIVE_CONSOLE_REQUIRED'}
if(-not(Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe') -PathType Leaf)){throw 'MACHINE_POWERSHELL_REQUIRED'}
$root=Join-Path $env:ProgramFiles 'WindowsAdminMCP'
foreach($path in @($root,(Join-Path $env:ProgramData 'WindowsAdminMCP'),(Join-Path $env:ProgramData 'WindowsAdminMCP.Data'))){
    if(Test-Path -LiteralPath $path){throw 'FIRST_INSTALL_EXISTING_STATE'}
}
if((Get-Service WindowsAdminMCP -ErrorAction SilentlyContinue) -or
   (Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel' -ErrorAction SilentlyContinue) -or
   @(Get-Process -Name 'tunnel-client-runtime','WindowsAdminMCP' -ErrorAction SilentlyContinue).Count){throw 'FIRST_INSTALL_EXISTING_STATE'}
# This entry point itself must come from an independently verified outer bundle.
# Do not execute an unverified downloaded script merely to verify its own bytes.
$verified=& $installer -Action Verify -PackagePath $PackagePath -ExpectedSha256 $ExpectedSha256 -ExpectedCommit $ExpectedCommit|ConvertFrom-Json
if($verified.status -ne 'VERIFIED' -or $verified.commit -cne $ExpectedCommit){throw 'DEPLOY_PACKAGE_UNVERIFIED'}
# The installed autonomous updater needs authenticated gh in this USER context.
# Suppress output: no credential material is requested or returned.
$gh=Get-Command gh -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1
if(-not $gh){throw 'UPDATE_GITHUB_CLI_UNAVAILABLE'}
if($env:GH_TOKEN -or $env:GITHUB_TOKEN){throw 'DEPLOY_EPHEMERAL_GITHUB_AUTH_UNSUPPORTED'}
$PSNativeCommandUseErrorActionPreference=$false
& $gh.Source auth status --hostname github.com *> $null
if($LASTEXITCODE -ne 0){throw 'UPDATE_GITHUB_AUTH_REQUIRED'}
$repoName=& $gh.Source api --hostname github.com 'repos/iamaman11/powershell-admin-mcp' --jq '.full_name' 2>$null
if($LASTEXITCODE -ne 0 -or $repoName -cne 'iamaman11/powershell-admin-mcp'){throw 'UPDATE_GITHUB_REPOSITORY_UNAVAILABLE'}
# Require persistent CLI authentication, not an ephemeral token from this shell.
# The updater performs its own exact-main/CI/digest checks when requested.
$runCount=& $gh.Source api --hostname github.com 'repos/iamaman11/powershell-admin-mcp/actions/runs?branch=main&event=push&per_page=1' --jq '.total_count' 2>$null
if($LASTEXITCODE -ne 0 -or $runCount -notmatch '^[1-9][0-9]*{
    [pscustomobject]@{status='PREFLIGHT_READY';commit=$ExpectedCommit;network_mode=$NetworkMode;
        package_verified=$true;github_cli_authenticated=$true;github_actions_readable=$true;vault_present=(Test-Path -LiteralPath 'C:\vault' -PathType Container);
        credential_source='LOCAL_PROTECTED_PROMPT';remote_acceptance_required=$true;mutated=$false}|ConvertTo-Json -Compress
    return
}
if([Console]::IsInputRedirected){throw 'LOCAL_INTERACTIVE_CONSOLE_REQUIRED'}
$stage='install'
try{
    $installed=& $installer -Action Install -PackagePath $PackagePath -ExpectedSha256 $ExpectedSha256 -ExpectedCommit $ExpectedCommit|ConvertFrom-Json
    if($installed.status -ne 'INSTALLED_OFFLINE' -or $installed.commit -cne $ExpectedCommit){throw 'DEPLOY_INSTALL_UNCONFIRMED'}
    $admin=Join-Path $root 'native\WindowsAdminMCP.ps1'
    $stage='configure'
    # Existing operator owns the prompt, ACLs and machine-local DPAPI. No key
    # argument, plaintext export, vault parser or extra secret store.
    & $admin -Action configure -TunnelId $TunnelId -NetworkMode $NetworkMode
    $stage='prepare'
    $prepared=& $installer -Action Prepare -ExpectedCommit $ExpectedCommit|ConvertFrom-Json
    if($prepared.status -ne 'TRIAL_PREPARED' -or $prepared.commit -cne $ExpectedCommit -or -not $prepared.logon_enabled){throw 'DEPLOY_PREPARE_UNCONFIRMED'}
    $stage='start'
    $started=& $admin -Action start|ConvertFrom-Json
    if(-not $started.startup_ready -or $started.service -ne 'Running'){throw 'DEPLOY_START_UNCONFIRMED'}
    [pscustomobject]@{status='TRIAL_STARTED';commit=$ExpectedCommit;network_mode=$NetworkMode;
        startup_ready=$true;service=$started.service;remote_acceptance_required=$true;
        next_action='VERIFY_EXTERNAL_MCP_THEN_ACCEPT'}|ConvertTo-Json -Compress
}catch{
    # Never silently replay installation or accept a partially completed step.
    # The original operator's readback/maintenance procedures remain canonical.
    throw "DEPLOY_STOPPED stage=$stage; inspect installed manifest, service and task before any further action. Error type: $($_.Exception.GetType().Name)"
}
){throw 'UPDATE_GITHUB_ACTIONS_UNAVAILABLE'}
if($Action -eq 'Preflight'){
    [pscustomobject]@{status='PREFLIGHT_READY';commit=$ExpectedCommit;network_mode=$NetworkMode;
        package_verified=$true;github_cli_authenticated=$true;vault_present=(Test-Path -LiteralPath 'C:\vault' -PathType Container);
        credential_source='LOCAL_PROTECTED_PROMPT';remote_acceptance_required=$true;mutated=$false}|ConvertTo-Json -Compress
    return
}
if([Console]::IsInputRedirected){throw 'LOCAL_INTERACTIVE_CONSOLE_REQUIRED'}
$stage='install'
try{
    $installed=& $installer -Action Install -PackagePath $PackagePath -ExpectedSha256 $ExpectedSha256 -ExpectedCommit $ExpectedCommit|ConvertFrom-Json
    if($installed.status -ne 'INSTALLED_OFFLINE' -or $installed.commit -cne $ExpectedCommit){throw 'DEPLOY_INSTALL_UNCONFIRMED'}
    $admin=Join-Path $root 'native\WindowsAdminMCP.ps1'
    $stage='configure'
    # Existing operator owns the prompt, ACLs and machine-local DPAPI. No key
    # argument, plaintext export, vault parser or extra secret store.
    & $admin -Action configure -TunnelId $TunnelId -NetworkMode $NetworkMode
    $stage='prepare'
    $prepared=& $installer -Action Prepare -ExpectedCommit $ExpectedCommit|ConvertFrom-Json
    if($prepared.status -ne 'TRIAL_PREPARED' -or $prepared.commit -cne $ExpectedCommit -or -not $prepared.logon_enabled){throw 'DEPLOY_PREPARE_UNCONFIRMED'}
    $stage='start'
    $started=& $admin -Action start|ConvertFrom-Json
    if(-not $started.startup_ready -or $started.service -ne 'Running'){throw 'DEPLOY_START_UNCONFIRMED'}
    [pscustomobject]@{status='TRIAL_STARTED';commit=$ExpectedCommit;network_mode=$NetworkMode;
        startup_ready=$true;service=$started.service;remote_acceptance_required=$true;
        next_action='VERIFY_EXTERNAL_MCP_THEN_ACCEPT'}|ConvertTo-Json -Compress
}catch{
    # Never silently replay installation or accept a partially completed step.
    # The original operator's readback/maintenance procedures remain canonical.
    throw "DEPLOY_STOPPED stage=$stage; inspect installed manifest, service and task before any further action. $($_.Exception.Message)"
}
