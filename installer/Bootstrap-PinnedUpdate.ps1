# One-time transition only: a verified full-SHA checkout schedules the SAME
# native operator under the current interactive admin, without invoking the
# legacy unpinned REQUEST or weakening Update-Native's Scheduler identity guard.
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('Start','Finalize')][string]$Action,
      [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string]$ExpectedCommit,
      [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{32}$')][string]$OperationId)
$ErrorActionPreference='Stop';Set-StrictMode -Version Latest
$bootstrapAction=$Action;$bootstrapCommit=$ExpectedCommit;$bootstrapOperation=$OperationId
$root=Join-Path $env:ProgramFiles 'WindowsAdminMCP'
$checkout=Split-Path -Parent $PSScriptRoot
$bootstrapUpdater=Join-Path $PSScriptRoot 'Update-Native.ps1'
$oldUpdater=Join-Path $root 'native/installer/Update-Native.ps1'
$pwsh=Join-Path $env:ProgramFiles 'PowerShell/7/pwsh.exe'
$taskName='WindowsAdminMCP-OperatorUpdate'
. (Join-Path $PSScriptRoot 'Update-OperatorTask.ps1')

function Assert-BootstrapSource([string]$target,[string]$directory){
    $head=(& git -C $directory rev-parse HEAD).Trim()
    if($LASTEXITCODE -ne 0 -or $head -cne $target){throw 'BOOTSTRAP_SOURCE_COMMIT_MISMATCH'}
    $dirty=@(& git -C $directory status --porcelain --untracked-files=no)
    if($LASTEXITCODE -ne 0 -or $dirty.Count){throw 'BOOTSTRAP_SOURCE_DIRTY'}
    $origin=(& git -C $directory remote get-url origin).Trim()
    if($LASTEXITCODE -ne 0 -or $origin -cne 'https://github.com/iamaman11/powershell-admin-mcp.git'){
        throw 'BOOTSTRAP_SOURCE_ORIGIN_MISMATCH'
    }
}
function Assert-BootstrapPrevious($task,$receipt,[string]$installedUpdater,$user,[string]$sid,[string]$exe,
                                  [string]$installedCommit){
    if($null -eq $task){
        if($receipt -and $receipt.state -eq 'RUNNING'){throw 'BOOTSTRAP_PREVIOUS_OUTCOME_UNKNOWN'}
        return
    }
    if($task.State.ToString() -eq 'Running' -or
       -not(Test-OperatorDefinition $task $user $exe $installedUpdater $sid)){
        throw 'BOOTSTRAP_EXISTING_OPERATOR_UNTRUSTED_OR_BUSY'
    }
    if($null -eq $receipt){throw 'BOOTSTRAP_PREVIOUS_OUTCOME_UNKNOWN'}
    $recordId=[regex]::Match($task.Actions[0].Arguments,'-OperationId ([a-f0-9]{32})$').Groups[1].Value
    if($recordId -cne $receipt.operation_id){throw 'BOOTSTRAP_PREVIOUS_OUTCOME_UNKNOWN'}
    if($receipt.state -ceq 'COMPLETED'){return}
    # A failed preflight/acquisition has not stopped ingress or modified the
    # installation. Permit a verified bootstrap to supersede only that exact
    # failed REQUEST; all later or uncertain effects still require review.
    if($receipt.state -cne 'FAILED' -or $receipt.stage -cnotin @('preflight','acquire') -or
       $receipt.operation_action -cne 'REQUEST' -or $receipt.rollback_pending -cne $false -or
       $receipt.commit -cne $installedCommit -or
       -not $task.Actions[0].Arguments.Contains(' -Action update -ExpectedCommit ')){
        throw 'BOOTSTRAP_PREVIOUS_OUTCOME_UNKNOWN'
    }
}
function Assert-BootstrapFinish($task,$receipt,[string]$script,[string]$user,[string]$sid,[string]$exe,
                                [string]$commit,[string]$operation){
    if($null -eq $task -or $task.State.ToString() -eq 'Running' -or
       -not(Test-OperatorDefinition $task $user $exe $script $sid)){
        throw 'BOOTSTRAP_TASK_NOT_FINISHED_OR_CHANGED'
    }
    if($task.Actions[0].Arguments -cne (New-OperatorArguments $script 'update' $operation $commit) -or
       $null -eq $receipt -or $receipt.operation_id -cne $operation -or
       $receipt.operation_action -cne 'REQUEST' -or $receipt.state -cne 'COMPLETED' -or
       $receipt.commit -cne $commit){throw 'BOOTSTRAP_RESULT_NOT_VERIFIED'}
}
if($MyInvocation.InvocationName -eq '.'){return}
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
$principal=[Security.Principal.WindowsPrincipal]::new($identity)
if(-not [Environment]::UserInteractive -or [Diagnostics.Process]::GetCurrentProcess().SessionId -le 0 -or
   $identity.IsSystem -or -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){
    throw 'BOOTSTRAP_INTERACTIVE_ADMIN_REQUIRED'
}
Assert-BootstrapSource $bootstrapCommit $checkout
if(-not(Test-Path -LiteralPath $pwsh -PathType Leaf) -or
   -not(Test-Path -LiteralPath $oldUpdater -PathType Leaf) -or
   -not(Test-Path -LiteralPath $bootstrapUpdater -PathType Leaf)){throw 'BOOTSTRAP_HELPER_MISSING'}
$lock=[IO.File]::Open((Join-Path $root '.operator-task.lock'),[IO.FileMode]::OpenOrCreate,
    [IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
try{
    $task=Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    $receipt=Get-OperatorReceipt
    if($bootstrapAction -eq 'Finalize'){
        Assert-BootstrapFinish $task $receipt $bootstrapUpdater $identity.Name $identity.User.Value $pwsh $bootstrapCommit $bootstrapOperation
        # The current installation must be the exact verified candidate, and
        # the task must no longer be running; cleanup never asserts ACCEPTED.
        $installed=(Get-Content -LiteralPath (Join-Path $root 'manifest.json') -Raw|ConvertFrom-Json)
        if($installed.commit -cne $bootstrapCommit){throw 'BOOTSTRAP_INSTALLED_COMMIT_MISMATCH'}
        $PSNativeCommandUseErrorActionPreference=$false
        $doctor=& (Join-Path $root 'native/WindowsAdminMCP.exe') doctor|ConvertFrom-Json
        if($doctor.package.status -cne 'VERIFIED' -or $doctor.package.commit -cne $bootstrapCommit){
            throw 'BOOTSTRAP_INSTALLED_PACKAGE_NOT_VERIFIED'
        }
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        [pscustomobject]@{status='FINALIZED';operation_id=$bootstrapOperation;commit=$bootstrapCommit;
            acceptance_required=(Test-Path -LiteralPath (Join-Path $root '.rollback/journal.json'))}|ConvertTo-Json -Compress
        return
    }
    # Verify the OLD installation's protected package using its own native
    # doctor. A corrupt or partially installed base is not a bootstrap target.
    $native=Join-Path $root 'native/WindowsAdminMCP.exe'
    $PSNativeCommandUseErrorActionPreference=$false
    $doctor=& $native doctor|ConvertFrom-Json
    if($doctor.package.status -cne 'VERIFIED' -or $doctor.package.commit -cnotmatch '^[a-f0-9]{40}$'){
        throw 'BOOTSTRAP_INSTALLED_PACKAGE_NOT_VERIFIED'
    }
    if(Test-Path -LiteralPath (Join-Path $root '.rollback/journal.json')){
        throw 'BOOTSTRAP_UNACCEPTED_INSTALL_REQUIRES_REVIEW'
    }
    Assert-BootstrapPrevious $task $receipt $oldUpdater $identity.Name $identity.User.Value $pwsh $doctor.package.commit
    if($task){Unregister-ScheduledTask -TaskName $taskName -Confirm:$false}
    $arguments=New-OperatorArguments $bootstrapUpdater 'update' $bootstrapOperation $bootstrapCommit
    $taskAction=New-ScheduledTaskAction -Execute $pwsh -Argument $arguments
    $user=New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Highest
    $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::FromMinutes(15)) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $taskName -Action $taskAction -Principal $user -Settings $settings|Out-Null
    $registered=Get-ScheduledTask -TaskName $taskName
    if(-not(Test-OperatorDefinition $registered $identity.Name $pwsh $bootstrapUpdater $identity.User.Value) -or
       $registered.Actions[0].Arguments -cne $arguments){throw 'BOOTSTRAP_TASK_READBACK_MISMATCH'}
    Start-ScheduledTask -TaskName $taskName
    [pscustomobject]@{status='REQUESTED';operation_id=$bootstrapOperation;commit=$bootstrapCommit;
        installed_before=$doctor.package.commit;task=$taskName}|ConvertTo-Json -Compress
}finally{$lock.Dispose()}
