param([Parameter(Mandatory)][string]$Package,[Parameter(Mandatory)][string]$Sha256,
      [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string]$Commit,
      [switch]$SmokeOnly)
$ErrorActionPreference='Stop';Set-StrictMode -Version Latest
if($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_OS -ne 'Windows'){throw 'CI_ONLY'}
. (Join-Path $PSScriptRoot '../installer/NativeFileSwap.ps1')
$installer=Join-Path $PSScriptRoot '../installer/Install-Native.ps1'
$root=Join-Path $env:ProgramFiles 'WindowsAdminMCP'
$data=Join-Path $env:ProgramData 'WindowsAdminMCP.Data'
if(Test-Path -LiteralPath $data){throw 'FIXTURE_DATA_EXISTS'}
if(Test-Path -LiteralPath $root){throw 'FIXTURE_ROOT_EXISTS'}
if(Get-Service WindowsAdminMCP -ErrorAction SilentlyContinue){throw 'FIXTURE_SERVICE_EXISTS'}
function Check($ok,$name){if(-not $ok){throw "FAIL $name"};Write-Host "PASS $name"}
$startupText=Get-Content -LiteralPath (Join-Path $PSScriptRoot '../installer/NativeStartup.ps1') -Raw
Check ($startupText.Contains('$m.details.child_state -ne ''running''') -and
    $startupText.Contains('$m.details.evidence -ne ''same_child''') -and
    $startupText.Contains('[string]::IsNullOrWhiteSpace([string]$m.details.child_generation)') -and
    $startupText.Contains('$delivery.details.accepted -lt 1') -and
    $startupText.Contains("status='REMOTE_ACCEPTED'") -and
    -not $startupText.Contains('tools_list') -and
    -not $startupText.Contains('$m.state -ne ''discovered''')) 'r6.accept_does_not_require_fresh_tool_discovery'
$rejected=$false
try{& $installer -PackagePath $Package -ExpectedSha256 $Sha256|Out-Null}catch{if($_.Exception.Message -eq 'EXPECTED_COMMIT_REQUIRED'){$rejected=$true}else{throw}}
Check ($rejected -and -not(Test-Path -LiteralPath $root)) 'fresh.missing_commit_rejected_without_install'
$rejected=$false
try{& $installer -PackagePath $Package -ExpectedSha256 $Sha256 -ExpectedCommit ('0'*40)|Out-Null}catch{if($_.Exception.Message -eq 'PACKAGE_COMMIT_MISMATCH'){$rejected=$true}else{throw}}
Check ($rejected -and -not(Test-Path -LiteralPath $root)) 'fresh.mismatched_commit_rejected_without_install'
$verified=& (Join-Path $PSScriptRoot '../Install-WindowsAdminMCP.ps1') -Action Verify -PackagePath $Package -ExpectedSha256 $Sha256 -ExpectedCommit $Commit|ConvertFrom-Json
Check ($verified.status -eq 'VERIFIED' -and -not(Test-Path -LiteralPath $root)) 'r6.package_verify_no_install'
$entry=Join-Path $PSScriptRoot '../Install-WindowsAdminMCP.ps1'
$rejected=$false
try{& $entry -Action Deploy -PackagePath $Package -ExpectedCommit $Commit|Out-Null}catch{if($_.Exception.Message -eq 'DEPLOY_PACKAGE_PIN_REQUIRED'){$rejected=$true}else{throw}}
Check ($rejected -and -not(Test-Path -LiteralPath $root)) 'fresh.deploy_requires_pin_before_mutation'
$rejected=$false
try{& $entry -Action Deploy -PackagePath $Package -ExpectedCommit $Commit -ExpectedSha256 $Sha256|Out-Null}catch{if($_.Exception.Message -eq 'DEPLOY_TUNNEL_AND_MODE_REQUIRED'){$rejected=$true}else{throw}}
Check ($rejected -and -not(Test-Path -LiteralPath $root)) 'fresh.deploy_requires_explicit_tunnel_mode'
$rejected=$false
try{& $entry -Action Deploy -PackagePath $Package -ExpectedCommit $Commit -ExpectedSha256 $Sha256 -TunnelId ('tunnel_'+('0'*32)) -NetworkMode INTERNET -RemoteAcceptanceConfirmed|Out-Null}catch{if($_.Exception.Message -eq 'DEPLOY_UNEXPECTED_SWITCH'){$rejected=$true}else{throw}}
Check ($rejected -and -not(Test-Path -LiteralPath $root)) 'fresh.deploy_never_auto_accepts'

$rejected=$false
try{& $installer -PackagePath $Package -ExpectedSha256 ('0'*64) -ExpectedCommit $Commit|Out-Null}catch{if($_.Exception.Message -eq 'PACKAGE_SHA256_MISMATCH'){$rejected=$true}else{throw}}
Check $rejected 'r6.wrong_package_digest_rejected'
if(-not $SmokeOnly){
$fixture=Join-Path $env:RUNNER_TEMP ('swap-'+[guid]::NewGuid().ToString('N'))
$old=Join-Path $fixture 'root';$new=Join-Path $fixture 'incoming'
try{
    foreach($dir in @($old,$new)){
        foreach($name in @('native','client')){[void][IO.Directory]::CreateDirectory((Join-Path $dir $name))}
        [IO.File]::WriteAllText((Join-Path $dir 'manifest.json'),$dir)
    }
    [IO.File]::WriteAllText((Join-Path $old 'client\old.txt'),'old')
    [IO.File]::WriteAllText((Join-Path $new 'client\new.txt'),'new')
    [IO.File]::WriteAllText((Join-Path $old 'sentinel.txt'),'keep')
    $rolled=$false
    try{Invoke-NativeFileSwap -Root $old -Incoming $new -Validate {throw 'FIXTURE_VALIDATION_FAILED'}}catch{if($_.Exception.Message -eq 'FIXTURE_VALIDATION_FAILED'){$rolled=$true}else{throw}}
    Check ($rolled -and (Test-Path (Join-Path $old 'client\old.txt')) -and -not(Test-Path (Join-Path $old 'client\new.txt')) -and -not(Test-Path (Join-Path $old '.rollback')) -and (Get-Content (Join-Path $old 'sentinel.txt') -Raw) -eq 'keep') 'r6.actual_file_swap_rollback'

    # Genuine process exit after directory swaps: kill a separate PowerShell
    # in the validation callback before any exception rollback can execute.
    foreach($name in @('native','client')){[void][IO.Directory]::CreateDirectory((Join-Path $new $name))}
    [IO.File]::WriteAllText((Join-Path $new 'manifest.json'),'replacement')
    [IO.File]::WriteAllText((Join-Path $new 'client\new.txt'),'next')
    $marker=Join-Path $fixture 'entered'
    $childScript=Join-Path $fixture 'interrupted.ps1'
    $source=@'
param($Helper,$Root,$Incoming,$Marker)
$ErrorActionPreference='Stop'
. $Helper
Invoke-NativeFileSwap -Root $Root -Incoming $Incoming -ServiceExisted $true -Validate {
    [IO.File]::WriteAllText($Marker,'entered')
    Start-Sleep -Seconds 120
}
'@
    [IO.File]::WriteAllText($childScript,$source)
    $si=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $si.UseShellExecute=$false
    foreach($arg in @('-NoProfile','-NonInteractive','-File',$childScript,(Join-Path $PSScriptRoot '../installer/NativeFileSwap.ps1'),$old,$new,$marker)){$si.ArgumentList.Add($arg)}
    $p=[Diagnostics.Process]::Start($si)
    try{
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while(-not(Test-Path -LiteralPath $marker) -and -not $p.HasExited -and $clock.Elapsed.TotalSeconds -lt 10){Start-Sleep -Milliseconds 50}
        Check (Test-Path -LiteralPath $marker) 'r6.interruption_after_swap_reached'
        $p.Kill();if(-not $p.WaitForExit(5000)){throw 'CHILD_NOT_TERMINATED'}
        $j=Get-NativeSwapJournal $old
        Check ($j.service_existed -and $j.original.Count -eq 3) 'r6.interrupted_journal_persists'
        Restore-NativeFileSwap -Root $old
        Check ((Test-Path (Join-Path $old 'client\old.txt')) -and -not(Test-Path (Join-Path $old 'client\new.txt')) -and -not(Test-Path (Join-Path $old '.rollback'))) 'r6.recover_after_process_kill'
    }finally{if(-not $p.HasExited){$p.Kill();$p.WaitForExit()};$p.Dispose()}
}finally{Remove-Item -LiteralPath $fixture -Recurse -Force}
}
try{
    $result=& (Join-Path $PSScriptRoot '../Install-WindowsAdminMCP.ps1') -Action Install -PackagePath $Package -ExpectedSha256 $Sha256 -ExpectedCommit $Commit|ConvertFrom-Json
    $svc=Get-CimInstance Win32_Service -Filter "Name='WindowsAdminMCP'"
    Check ($result.status -eq 'INSTALLED_OFFLINE' -and $svc.StartMode -eq 'Manual' -and $svc.State -eq 'Stopped' -and $svc.StartName -eq 'LocalSystem') 'r6.actual_offline_install'
    Check ((Test-Path (Join-Path $root 'client\tunnel-client-runtime.exe')) -and (Test-Path (Join-Path $root 'native\WindowsAdminMCP.exe')) -and (Test-Path (Join-Path $root '.rollback'))) 'r6.stable_install_paths_and_backup'
    # The original primary credential predates optional profile_id/health_port
    # fields. Exercise the real DPAPI reader under StrictMode using a synthetic
    # key on this isolated CI machine; never use a user's live credential.
    $tunnelConfig=Join-Path $env:ProgramData 'WindowsAdminMCP'
    if(Test-Path -LiteralPath $tunnelConfig){throw 'FIXTURE_TUNNEL_CONFIG_EXISTS'}
    [void][IO.Directory]::CreateDirectory($tunnelConfig)
    try{
        $configAcl=Get-Acl -LiteralPath $tunnelConfig
        $configAcl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
        Set-Acl -LiteralPath $tunnelConfig -AclObject $configAcl
        $credentialFile=Join-Path $tunnelConfig 'tunnel-credential.dpapi'
        function Write-FixtureCredential($record){
            $plain=[Text.Encoding]::UTF8.GetBytes(($record|ConvertTo-Json -Compress))
            try{
                $cipher=[Security.Cryptography.ProtectedData]::Protect($plain,$null,[Security.Cryptography.DataProtectionScope]::LocalMachine)
                [IO.File]::WriteAllBytes($credentialFile,$cipher)
            }finally{[Security.Cryptography.CryptographicOperations]::ZeroMemory($plain)}
        }
        $startup=Join-Path $root 'native\NativeStartup.ps1'
        $legacy=@{version=1;tunnel_id=('tunnel_'+('a'*32));runtime_key='ci-only-test-key'}
        Write-FixtureCredential $legacy
        $legacyProfiles=@(& $startup -Action Profiles|ConvertFrom-Json)
        Check ($legacyProfiles.Count -eq 1 -and $legacyProfiles[0].profile_id -ceq 'primary' -and
            $legacyProfiles[0].health_port -eq 8080) 'r6.legacy_primary_tunnel_optional_defaults_under_strictmode'
        $legacyStatus=& $startup -Action Status|ConvertFrom-Json
        Check ($null -eq $legacyStatus.tunnel_config_error -and
            @($legacyStatus.tunnel_profiles).Count -eq 1 -and
            $legacyStatus.tunnel_profiles[0].profile_id -ceq 'primary') 'r6.legacy_primary_tunnel_status_readback'
        $current=@{version=1;tunnel_id=('tunnel_'+('b'*32));runtime_key='ci-only-test-key';profile_id='primary';health_port=8080}
        Write-FixtureCredential $current
        $currentProfiles=@(& $startup -Action Profiles|ConvertFrom-Json)
        Check ($currentProfiles.Count -eq 1 -and $currentProfiles[0].profile_id -ceq 'primary' -and
            $currentProfiles[0].health_port -eq 8080) 'r6.current_primary_tunnel_explicit_fields'
        $current.profile_id=$null
        Write-FixtureCredential $current
        $rejected=$false
        try{& $startup -Action Profiles|Out-Null}catch{
            if($_.Exception.Message -eq 'TUNNEL_PROFILE_CONFLICT'){$rejected=$true}else{throw}
        }
        Check $rejected 'r6.explicit_invalid_profile_not_defaulted'
    }finally{
        Remove-Item -LiteralPath $tunnelConfig -Recurse -Force
    }
    $installedManifest=Get-Content -LiteralPath (Join-Path $root 'manifest.json') -Raw|ConvertFrom-Json
    $installedHelpers=@('native/installer/Install-Native.ps1','native/installer/Update-Native.ps1',
                        'native/installer/NativeFileSwap.ps1','native/installer/VendorLock.Generated.ps1',
                        'native/installer/Check-LocalClient.ps1')
    foreach($relative in $installedHelpers){
        $file=Join-Path $root ($relative.Replace('/','\'))
        $expectedHash=$installedManifest.files.PSObject.Properties[$relative].Value
        Check ((Test-Path -LiteralPath $file -PathType Leaf) -and
            (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ceq $expectedHash) "r6.packaged_update_helper_$([IO.Path]::GetFileName($file))"
    }
    if($SmokeOnly){
        $rollback=& $installer -Action Rollback|ConvertFrom-Json
        Check ($rollback.status -eq 'ROLLED_BACK_OFFLINE' -and -not(Test-Path (Join-Path $root 'native')) -and
            -not(Test-Path (Join-Path $root 'client')) -and -not(Test-Path (Join-Path $root '.rollback'))) 'r6.smoke_offline_install_rollback'
        Write-Host 'R6_NATIVE_PACKAGE_SMOKE=PASS (exact-commit ZIP; manifest, install, rollback)'
        return
    }
    Check (Test-Path -LiteralPath (Join-Path $root 'native\WindowsAdminMCP.ps1') -PathType Leaf) 'r6.installed_operator_entrypoint'
    Check (-not(Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel' -ErrorAction SilentlyContinue)) 'r6.no_unaccepted_autostart'
    $repeat=& $installer -Action Install -PackagePath $Package -ExpectedSha256 $Sha256 -ExpectedCommit $Commit|ConvertFrom-Json
    Check ($repeat.status -eq 'NOOP' -and $repeat.rollback_retained) 'r6.repeat_install_keeps_rollback'
    # An idle connected stdio frontend holds native DLLs on Windows. Refuse
    # before the first file rename; never kill a client's process in the installer.
    $frontendInfo=[Diagnostics.ProcessStartInfo]::new((Join-Path $root 'native\WindowsAdminMCP.exe'))
    $frontendInfo.ArgumentList.Add('stdio');$frontendInfo.UseShellExecute=$false
    $frontendInfo.RedirectStandardInput=$true;$frontendInfo.RedirectStandardOutput=$true;$frontendInfo.RedirectStandardError=$true
    $frontend=[Diagnostics.Process]::Start($frontendInfo)
    $null=$frontend.StandardError.ReadToEndAsync()
    try{
        $blocked=$false
        try{& $installer -Action Install -PackagePath $Package -ExpectedSha256 $Sha256 -ExpectedCommit $Commit|Out-Null}catch{if($_.Exception.Message -eq 'ACTIVE_FRONTEND_MAINTENANCE_REQUIRED'){$blocked=$true}else{throw}}
        Check ($blocked -and (Test-Path (Join-Path $root 'native\WindowsAdminMCP.exe')) -and (Get-Content (Join-Path $root 'manifest.json') -Raw|ConvertFrom-Json).commit -eq $result.commit) 'r6.idle_frontend_blocks_before_swap'
    }finally{$frontend.StandardInput.Close();if(-not $frontend.WaitForExit(3000)){$frontend.Kill($true);$frontend.WaitForExit()};$frontend.Dispose()}
    $before=@(Get-ChildItem -LiteralPath $env:ProgramFiles -Directory -Filter 'WindowsAdminMCP.incoming-*').Count
    $null=& $installer -PackagePath $Package -ExpectedSha256 $Sha256 -ExpectedCommit $Commit
    $after=@(Get-ChildItem -LiteralPath $env:ProgramFiles -Directory -Filter 'WindowsAdminMCP.incoming-*').Count
    Check ($before -eq $after) 'r6.verify_cleans_temporary_tree'
    $blocked=$false
    try{& $installer -Action Accept -ExpectedCommit $result.commit|Out-Null}catch{if($_.Exception.Message -eq 'REMOTE_ACCEPTANCE_REQUIRED'){$blocked=$true}else{throw}}
    Check $blocked 'r6.accept_requires_explicit_remote_confirmation'
    $prepare=& $installer -Action Prepare -ExpectedCommit $result.commit|ConvertFrom-Json
    $task=Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel'
    Check ($prepare.status -eq 'TRIAL_PREPARED' -and $prepare.logon_enabled -and $task.Triggers[0].Enabled -and
        $task.State.ToString() -ne 'Running' -and $prepare.service_start -eq 'Auto' -and
        (Get-CimInstance Win32_Service -Filter "Name='WindowsAdminMCP'").StartMode -eq 'Auto') 'r6.trial_autostart_independent_of_acceptance'
    $repeatPrepare=& $installer -Action Prepare -ExpectedCommit $result.commit|ConvertFrom-Json
    Check ($repeatPrepare.status -eq 'TRIAL_PREPARED' -and $repeatPrepare.logon_enabled -and
        $repeatPrepare.service_start -eq 'Auto') 'r6.prepare_idempotent'
    # Recreate the exact old failure state, plus an administratively disabled
    # task. A verified unaccepted trial must repair both on the next Prepare.
    Set-Service WindowsAdminMCP -StartupType Manual
    $task=Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel'
    $trigger=$task.Triggers[0];$trigger.Enabled=$false
    Set-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel' -Trigger $trigger|Out-Null
    Disable-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel'|Out-Null
    $degraded=& (Join-Path $root 'native\NativeStartup.ps1') -Action Status|ConvertFrom-Json
    Check (-not $degraded.startup_ready -and -not $degraded.logon_enabled -and
        $degraded.service_start -eq 'Manual') 'r6.reproduce_stopped_manual_disabled_startup'
    $degradedStartup=& (Join-Path $root 'native\NativeStartup.ps1') -Action StartupStatus|ConvertFrom-Json
    Check (-not $degradedStartup.startup_ready -and -not $degradedStartup.logon_enabled -and
        $degradedStartup.service_start -eq 'Manual' -and
        $degradedStartup.definition_valid -eq $degraded.definition_valid -and
        $degradedStartup.service_binding_valid -eq $degraded.service_binding_valid -and
        -not $degradedStartup.PSObject.Properties['tunnel_profiles']) 'r6.startup_only_preserves_degraded_evidence'
    $repaired=& $installer -Action Prepare -ExpectedCommit $result.commit|ConvertFrom-Json
    $task=Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel'
    Check ($repaired.status -eq 'TRIAL_PREPARED' -and $repaired.logon_enabled -and
        $repaired.service_start -eq 'Auto' -and $task.State.ToString() -ne 'Disabled' -and
        (Test-Path (Join-Path $root '.rollback'))) 'r6.prepare_repairs_unaccepted_startup'
    $native=Join-Path $root 'native\WindowsAdminMCP.exe'
    $recovery=& $native maintenance recovery|ConvertFrom-Json
    Check ($LASTEXITCODE -eq 0 -and $recovery.ready -and $recovery.nonCrashFailures -and $recovery.resetSeconds -eq 86400 -and @($recovery.actions).Count -eq 4 -and $recovery.actions[3].type -eq 0) 'r6.scm_recovery_native_readback'
    $blocked=$false
    try{& $installer -Action Accept -ExpectedCommit $result.commit -RemoteAcceptanceConfirmed|Out-Null}catch{if($_.Exception.Message -eq 'TRIAL_TASK_NOT_RUNNING'){$blocked=$true}else{throw}}
    Check ($blocked -and (Test-Path (Join-Path $root '.rollback')) -and
        (Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel').Triggers[0].Enabled) 'r6.operator_attestation_alone_cannot_accept'
    $native=Join-Path $root 'native\WindowsAdminMCP.exe'
    $startup=Join-Path $root 'native\NativeStartup.ps1'
    $state=& $startup -Action Status|ConvertFrom-Json
    Check ($state.definition_valid -and $state.service_binding_valid -and $state.startup_ready -and
        $state.logon_enabled -and $state.service_start -eq 'Auto') 'r6.trial_startup_readback_durable'
    $startupOnly=& $startup -Action StartupStatus|ConvertFrom-Json
    Check ($startupOnly.startup_ready -and $startupOnly.definition_valid -and
        $startupOnly.service_binding_valid -and $startupOnly.logon_enabled -and
        $startupOnly.service_start -eq $state.service_start -and $startupOnly.recovery.ready -and
        -not $startupOnly.PSObject.Properties['tunnel_instances'] -and
        $null -ne $state.PSObject.Properties['tunnel_profiles']) 'r6.startup_only_preserves_ready_evidence'
    $doctorInfo=[Diagnostics.ProcessStartInfo]::new($native)
    $doctorInfo.ArgumentList.Add('doctor');$doctorInfo.UseShellExecute=$false
    $doctorInfo.RedirectStandardOutput=$true;$doctorInfo.RedirectStandardError=$true
    function Read-Doctor {
        $process=[Diagnostics.Process]::Start($doctorInfo)
        try{
            $out=$process.StandardOutput.ReadToEndAsync();$err=$process.StandardError.ReadToEndAsync()
            if(-not $process.WaitForExit(25000)){throw 'DOCTOR_TIMEOUT'}
            return ($out.GetAwaiter().GetResult()|ConvertFrom-Json)
        }finally{if(-not $process.HasExited){$process.Kill($true);$process.WaitForExit()};$process.Dispose()}
    }
    $doctor=Read-Doctor
    Check ($doctor.package.status -eq 'VERIFIED' -and $doctor.package.commit -eq $result.commit -and
        $doctor.startup.definitionValid -and $doctor.startup.ready) 'r6.doctor_installed_manifest_and_startup'
    $startupCheck=@($doctor.checks|Where-Object {$_.component -eq 'Startup'})
    Check ($startupCheck.Count -eq 1 -and $startupCheck[0].reason -eq 'OBSERVED' -and
        $startupCheck[0].elapsedMs -ge 0 -and $startupCheck[0].elapsedMs -le $doctor.elapsedMs) 'r6.doctor_startup_timing'
    Write-Host ('DOCTOR_TIMING total_ms='+$doctor.elapsedMs+' startup_ms='+$startupCheck[0].elapsedMs)
    $unexpected=Join-Path $root 'native\unexpected-fixture.txt'
    try{
        [IO.File]::WriteAllText($unexpected,'fixture')
        $acl=Get-Acl -LiteralPath $unexpected
        $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
        Set-Acl -LiteralPath $unexpected -AclObject $acl
        $doctor=Read-Doctor
        Check ($doctor.package.status -eq 'FILE_SET_MISMATCH' -and $null -eq $doctor.startup -and
            @($doctor.checks|Where-Object {$_.component -eq 'Startup' -and $_.reason -eq 'STARTUP_NOT_TESTED'}).Count -eq 1) 'r6.doctor_unexpected_file_blocks_script'
    }finally{Remove-Item -LiteralPath $unexpected -Force}
    $offline=& $installer -Action Maintenance -ExpectedCommit $result.commit|ConvertFrom-Json
    Check ($offline.status -eq 'MAINTENANCE_READY' -and $offline.service_start -eq 'Manual' -and
        -not(Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel' -ErrorAction SilentlyContinue)) 'r6.quiesce_unaccepted_autostart_for_offline_rollback'
    $rollback=& $installer -Action Rollback|ConvertFrom-Json
    Check ($rollback.status -eq 'ROLLED_BACK_OFFLINE' -and -not(Test-Path (Join-Path $root 'native')) -and -not(Test-Path (Join-Path $root 'client')) -and -not(Test-Path (Join-Path $root '.rollback'))) 'r6.explicit_clean_install_rollback'

    # A separate actual installation/upgrade/rollback exercise. CI only:
    # use a genuine historical package, never a new binary with an old manifest.
    # The immutable ZIP is cached after a successful CI run so main does not
    # rebuild and re-download the same historical release on every commit.
    $legacyCommit='fed40dc07d9a6f6651430e54b0c48529b80f0327'
    $legacyPackage=Join-Path $env:RUNNER_TEMP ('wmcp-legacy-'+$legacyCommit+'.zip')
    $legacyDigestPath=Join-Path $env:RUNNER_TEMP ('wmcp-legacy-'+$legacyCommit+'.sha256')
    if((Test-Path -LiteralPath $legacyPackage) -and (Test-Path -LiteralPath $legacyDigestPath)){
        $legacySha=(Get-Content -LiteralPath $legacyDigestPath -Raw).Trim()
        Check ($legacySha -match '^[0-9a-fA-F]{64}$' -and
            (Get-FileHash -LiteralPath $legacyPackage -Algorithm SHA256).Hash -eq $legacySha) 'h1.cached_legacy_package_digest'
    }else{
        if((Test-Path -LiteralPath $legacyPackage) -or (Test-Path -LiteralPath $legacyDigestPath)){
            throw 'LEGACY_CACHE_INCOMPLETE'
        }
        $legacyRoot=Join-Path $env:RUNNER_TEMP ('legacy-'+[guid]::NewGuid().ToString('N'))
        $legacyPublish=$legacyRoot+'-publish'
        $legacyAdded=$false
        try{
            & git fetch --no-tags --depth=1 origin $legacyCommit
            if($LASTEXITCODE -ne 0){throw 'LEGACY_FETCH_FAILED'}
            & git worktree add --detach $legacyRoot $legacyCommit
            if($LASTEXITCODE -ne 0){throw 'LEGACY_WORKTREE_FAILED'}
            $legacyAdded=$true
            $observedCommit=(& git -C $legacyRoot rev-parse HEAD).Trim()
            Check ($LASTEXITCODE -eq 0 -and $observedCommit -ceq $legacyCommit) 'h1.exact_legacy_source'
            Push-Location $legacyRoot
            try{
                & dotnet publish src/WindowsAdminMcp/WindowsAdminMcp.csproj -c Release -r win-x64 --self-contained true -p:RestoreLockedMode=true -o $legacyPublish
                if($LASTEXITCODE -ne 0){throw 'LEGACY_BUILD_FAILED'}
                $receipt=& ./installer/New-NativePackage.ps1 -PublishDirectory $legacyPublish -Output $legacyPackage -Commit $legacyCommit|ConvertFrom-Json
                $legacySha=$receipt.sha256
                [IO.File]::WriteAllText($legacyDigestPath,$legacySha)
            }finally{Pop-Location}
        }finally{
            if($legacyAdded){& git worktree remove --force $legacyRoot;if($LASTEXITCODE -ne 0){throw 'LEGACY_WORKTREE_CLEANUP_FAILED'}}
            if(Test-Path -LiteralPath $legacyPublish){Remove-Item -LiteralPath $legacyPublish -Recurse -Force}
        }
    }
    $baseline=& $installer -Action Install -PackagePath $legacyPackage -ExpectedSha256 $legacySha -ExpectedCommit $legacyCommit|ConvertFrom-Json
    Check ($baseline.commit -ceq $legacyCommit) 'h1.actual_legacy_package_installed'
    $null=& $installer -Action Prepare -ExpectedCommit $baseline.commit
    $task=Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel'
    $trigger=$task.Triggers[0];$trigger.Enabled=$true
    Set-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel' -Trigger $trigger|Out-Null
    Set-Service WindowsAdminMCP -StartupType Automatic
    Move-NativePath (Join-Path $root '.rollback') (Join-Path $root ('.accepted-backup-'+$baseline.commit))
    Write-Host 'FIXTURE_ONLY accepted baseline registration; no remote acceptance'
    $meta=@{'io.modelcontextprotocol/protocolVersion'='2026-07-28';'io.modelcontextprotocol/clientCapabilities'=@{};'io.modelcontextprotocol/clientInfo'=@{name='package-upgrade-fixture';version='1'}}
    function With-Client([scriptblock]$Body){
        $si=[Diagnostics.ProcessStartInfo]::new((Join-Path $root 'native\WindowsAdminMCP.exe'))
        $si.ArgumentList.Add('stdio');$si.UseShellExecute=$false
        $si.RedirectStandardInput=$true;$si.RedirectStandardOutput=$true;$si.RedirectStandardError=$true
        $p=[Diagnostics.Process]::Start($si)
        $err=$p.StandardError.ReadToEndAsync()
        try{& $Body $p}finally{$p.StandardInput.Close();if(-not $p.WaitForExit(3000)){$p.Kill($true);$p.WaitForExit()};$p.Dispose()}
    }
    function Call-Tool($p,$id,$name,$arguments){
        if($name -eq 'powershell_exec' -or ($name -eq 'powershell_job' -and $arguments.action -eq 'submit')){$arguments.execution_context='SYSTEM'}
        $msg=@{jsonrpc='2.0';id=$id;method='tools/call';params=@{name=$name;arguments=$arguments;_meta=$meta}}
        $p.StandardInput.WriteLine(($msg|ConvertTo-Json -Depth 10 -Compress));$p.StandardInput.Flush()
        # Exec's documented synchronous wait is min(timeout + 5, 90) seconds.
        # The client must not abandon its response before that budget expires.
        $replySeconds=10
        if($name -eq 'powershell_exec'){
            $replySeconds=[Math]::Min([int]$arguments.timeout_seconds+5,90)+5
        }
        do{
            $line=$p.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds($replySeconds)).GetAwaiter().GetResult()
            if($null -eq $line){throw 'RPC_EOF'}
            $m=$line|ConvertFrom-Json -AsHashtable
        }while(-not $m.Contains('id') -or $m.id -ne $id)
        if($m.Contains('error') -or ($m.result.Contains('isError') -and $m.result.isError)){throw 'RPC_FAILURE'}
        return $m.result.structuredContent
    }
    Start-Service WindowsAdminMCP
    $saved=With-Client {
        param($p)
        $clock=[Diagnostics.Stopwatch]::StartNew()
        do{
            $s=Call-Tool $p 1 'powershell_status' @{}
            if($s.status -eq 'OK'){break}
            Start-Sleep -Milliseconds 100
        }while($clock.Elapsed.TotalSeconds -lt 10)
        if($s.status -ne 'OK'){throw 'SERVICE_NOT_READY'}
        Check ($s.versions.informational_version.EndsWith('+'+$legacyCommit)) 'h1.legacy_binary_running'
        Call-Tool $p 2 'powershell_exec' @{command="Write-Output 'upgrade-preserved'";operation_key='package-upgrade-durable';timeout_seconds=10}
    }
    Check ($saved.status -eq 'COMPLETED' -and $saved.stdout.Trim() -ceq 'upgrade-preserved') 'r6.update_durable_job_created'
    # Forced crash stays in isolated CI, after the deliberate clean-install
    # rollback test: starting SCM creates a database that must never be erased.
    $crashedPid=(Get-CimInstance Win32_Service -Filter "Name='WindowsAdminMCP'").ProcessId
    Stop-Process -Id $crashedPid -Force
    $watch=[Diagnostics.Stopwatch]::StartNew()
    do{
        $restarted=Get-CimInstance Win32_Service -Filter "Name='WindowsAdminMCP'"
        if($restarted.State -eq 'Running' -and $restarted.ProcessId -ne 0 -and $restarted.ProcessId -ne $crashedPid){break}
        Start-Sleep -Milliseconds 200
    }while($watch.Elapsed.TotalSeconds -lt 20)
    Check ($restarted.State -eq 'Running' -and $restarted.ProcessId -ne $crashedPid -and $restarted.ProcessId -ne 0) 'r6.scm_restarts_after_isolated_crash'
    $afterCrash=With-Client {param($p) Call-Tool $p 1 'powershell_job' @{action='logs';job_id=$saved.job_id}}
    Check ($afterCrash.status -eq 'OK' -and $afterCrash.job.execution.stdout.Trim() -ceq 'upgrade-preserved') 'r6.scm_recovery_preserves_durable_result'
    $blocked=$false
    try{& $installer -Action Maintenance -ExpectedCommit $baseline.commit|Out-Null}catch{if($_.Exception.Message -eq 'SCM_MAINTENANCE_REQUIRED'){$blocked=$true}else{throw}}
    Check $blocked 'r6.maintenance_refuses_running_service'
    Stop-Service WindowsAdminMCP
    $maintenance=& $installer -Action Maintenance -ExpectedCommit $baseline.commit|ConvertFrom-Json
    Check ($maintenance.status -eq 'MAINTENANCE_READY' -and $maintenance.service_start -eq 'Manual' -and -not(Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel' -ErrorAction SilentlyContinue)) 'r6.accepted_registration_offline_maintenance'
    $again=& $installer -Action Maintenance -ExpectedCommit $baseline.commit|ConvertFrom-Json
    Check ($again.status -eq 'MAINTENANCE_READY') 'r6.maintenance_idempotent'
    $replacementRoot=Join-Path $env:RUNNER_TEMP ('upgrade-'+[guid]::NewGuid().ToString('N'))
    $replacementZip=$replacementRoot+'.zip'
    try{
        [IO.Compression.ZipFile]::ExtractToDirectory($Package,$replacementRoot)
        $manifestFile=Join-Path $replacementRoot 'manifest.json'
        $manifest=Get-Content -LiteralPath $manifestFile -Raw|ConvertFrom-Json -AsHashtable
        $candidateCommit=$manifest.commit
        Check ($candidateCommit -cne $legacyCommit) 'h1.candidate_distinct_from_legacy'
        $marker=Join-Path $replacementRoot 'native\upgrade-fixture.txt'
        [IO.File]::WriteAllText($marker,'second package fixture')
        $manifest.files['native/upgrade-fixture.txt']=(Get-FileHash -LiteralPath $marker).Hash
        [IO.File]::WriteAllText($manifestFile,($manifest|ConvertTo-Json -Depth 5))
        [IO.Compression.ZipFile]::CreateFromDirectory($replacementRoot,$replacementZip)
        $newDigest=(Get-FileHash -LiteralPath $replacementZip).Hash
        $updated=& $installer -Action Install -PackagePath $replacementZip -ExpectedSha256 $newDigest -ExpectedCommit $manifest.commit|ConvertFrom-Json
        Check ($updated.status -eq 'INSTALLED_OFFLINE' -and $updated.commit -eq $manifest.commit -and (Test-Path -LiteralPath (Join-Path $root 'native\upgrade-fixture.txt'))) 'r6.actual_second_package_installed'
        function Read-SavedJob([string]$JobId=$saved.job_id) {
            Start-Service WindowsAdminMCP
            try{
                With-Client {
                    param($p)
                    $clock=[Diagnostics.Stopwatch]::StartNew()
                    do{
                        $s=Call-Tool $p 1 'powershell_status' @{}
                        if($s.status -eq 'OK'){break}
                        Start-Sleep -Milliseconds 100
                    }while($clock.Elapsed.TotalSeconds -lt 10)
                    if($s.status -ne 'OK'){throw 'SERVICE_NOT_READY'}
                    Call-Tool $p 2 'powershell_job' @{action='logs';job_id=$JobId}
                }
            }finally{Stop-Service WindowsAdminMCP}
        }
        $read=Read-SavedJob
        Check ($read.status -eq 'OK' -and $read.job.job_id -eq $saved.job_id -and $read.job.execution.stdout.Trim() -ceq 'upgrade-preserved') 'r6.job_preserved_after_package_update'
        function Write-CandidateEvidence([string]$Phase,[System.Collections.IDictionary]$Execution){
            # Only bounded metadata from the synthetic command; no output, scripts or credentials.
            $evidence=[ordered]@{phase=$Phase}
            foreach($key in @('status','stage','exit_code','job_id','correlation_id','audit_persisted',
                'output_truncated','stdout_total_chars','stderr_total_chars','stdout_next_offset','stderr_next_offset',
                'elapsed_ms','timing')){
                if($Execution.Contains($key)){$evidence[$key]=$Execution[$key]}
            }
            $evidence.stdout_length=([string]$Execution['stdout']).Length
            $evidence.stderr_length=([string]$Execution['stderr']).Length
            Write-Host ('H1_RESULT '+($evidence|ConvertTo-Json -Depth 6 -Compress))
        }
        function Assert-CandidateResult([System.Collections.IDictionary]$Execution,[string]$Label){
            Write-CandidateEvidence $Label $Execution
            Check ($Execution['status'] -ceq 'COMPLETED' -and $Execution['exit_code'] -eq 0 -and
                $Execution['audit_persisted'] -eq $true -and $Execution['output_truncated'] -eq $false -and
                ([string]$Execution['stdout']).Trim() -ceq 'candidate-preserved' -and
                [string]$Execution['stderr'] -ceq ('e'*16000) -and
                $Execution['stderr_total_chars'] -eq 16000 -and
                $null -eq $Execution['stderr_next_offset']) $Label
        }
        Start-Service WindowsAdminMCP
        try{
            $candidateSaved=With-Client {
                param($p)
                $clock=[Diagnostics.Stopwatch]::StartNew()
                do{
                    $s=Call-Tool $p 1 'powershell_status' @{}
                    if($s.status -eq 'OK'){break}
                    Start-Sleep -Milliseconds 100
                }while($clock.Elapsed.TotalSeconds -lt 10)
                if($s.status -ne 'OK'){throw 'SERVICE_NOT_READY'}
                $buildTree=(& git rev-parse 'HEAD^{tree}').Trim()
                Check ($LASTEXITCODE -eq 0 -and $s.versions.informational_version.EndsWith('+'+$buildTree)) 'h1.candidate_binary_running'
                $initial=Call-Tool $p 2 'powershell_exec' @{command="[Console]::Error.Write(('e'*16000)); Write-Output 'candidate-preserved'";operation_key='h1-candidate-durable';timeout_seconds=10}
                Write-CandidateEvidence 'exec' $initial
                $jobId=[string]$initial['job_id']
                Check (-not [string]::IsNullOrWhiteSpace($jobId)) 'h1.candidate_job_identity'
                if($initial['status'] -ceq 'COMPLETED'){
                    Assert-CandidateResult $initial 'h1.candidate_inline_result'
                }else{
                    # PENDING is the published async contract, not execution failure.
                    # Never submit the command again; read its original durable job.
                    Check ($initial['status'] -ceq 'PENDING') 'h1.candidate_exec_completed_or_pending'
                }
                $readClock=[Diagnostics.Stopwatch]::StartNew()
                $id=2
                do{
                    $id++
                    $receipt=Call-Tool $p $id 'powershell_job' @{action='logs';job_id=$jobId}
                    Check ($receipt['status'] -ceq 'OK' -and $receipt['job']['job_id'] -ceq $jobId) 'h1.candidate_read_identity'
                    $job=$receipt['job']
                    if($job['state'] -ceq 'COMPLETED'){break}
                    Check ($job['state'] -in @('QUEUED','RUNNING')) ('h1.candidate_nonterminal_'+$job['state'])
                    if($readClock.Elapsed.TotalSeconds -ge 15){throw 'H1_DURABLE_READ_TIMEOUT'}
                    Start-Sleep -Milliseconds 250
                }while($true)
                Assert-CandidateResult $job['execution'] 'h1.candidate_durable_result_written'
                return $jobId
            }
        }finally{Stop-Service WindowsAdminMCP}
        # A separate service lifetime and client must read the same persisted bytes.
        $candidateRead=Read-SavedJob $candidateSaved
        Check ($candidateRead['status'] -ceq 'OK' -and
            $candidateRead['job']['job_id'] -ceq $candidateSaved -and
            $candidateRead['job']['state'] -ceq 'COMPLETED') 'h1.candidate_restart_read_identity'
        Assert-CandidateResult $candidateRead['job']['execution'] 'h1.candidate_durable_result_after_restart'
        # Negative metadata fixture: target claims schema 2, current SQLite
        # is now schema 5. No old executable or DB is actually restored.
        $priorManifest=Join-Path $root '.rollback\manifest.json'
        $original=[IO.File]::ReadAllText($priorManifest)
        try{
            $prior=$original|ConvertFrom-Json -AsHashtable
            $prior.store_schema=2
            [IO.File]::WriteAllText($priorManifest,($prior|ConvertTo-Json -Depth 5))
            $blocked=$false
            try{& $installer -Action Rollback|Out-Null}catch{if($_.Exception.Message -eq 'STORE_SCHEMA_DOWNGRADE_FORBIDDEN'){$blocked=$true}else{throw}}
            Check ($blocked -and (Test-Path (Join-Path $root '.rollback')) -and (Test-Path (Join-Path $root 'native\upgrade-fixture.txt'))) 'r6.actual_installer_blocks_schema_downgrade'
        }finally{[IO.File]::WriteAllText($priorManifest,$original)}
        $blocked=$false
        try{& $installer -Action Rollback|Out-Null}catch{if($_.Exception.Message -eq 'STORE_SCHEMA_DOWNGRADE_FORBIDDEN'){$blocked=$true}else{throw}}
        Check ($blocked -and (Test-Path (Join-Path $root '.rollback')) -and
            (Test-Path (Join-Path $root 'native\upgrade-fixture.txt'))) 'issue129.schema5_blocks_legacy_schema4_rollback'
        $read=Read-SavedJob
        Check ($read.status -eq 'OK' -and $read.job.job_id -eq $saved.job_id -and
            $read.job.execution.stdout.Trim() -ceq 'upgrade-preserved') 'issue129.schema5_job_preserved_after_blocked_rollback'
        $null=& $installer -Action Prepare -ExpectedCommit $candidateCommit
        $null=& $installer -Action Maintenance -ExpectedCommit $candidateCommit
        # A failed schema-5 trial can be repaired forward without falsely Accepting it.
        $manifest.commit='2222222222222222222222222222222222222222'
        [IO.File]::WriteAllText($manifestFile,($manifest|ConvertTo-Json -Depth 5))
        Remove-Item -LiteralPath $replacementZip
        [IO.Compression.ZipFile]::CreateFromDirectory($replacementRoot,$replacementZip)
        $repairDigest=(Get-FileHash -LiteralPath $replacementZip).Hash
        $blocked=$false
        try{& $installer -Action Install -PackagePath $replacementZip -ExpectedSha256 $repairDigest -ExpectedCommit $manifest.commit|Out-Null}catch{if($_.Exception.Message -eq 'UNACCEPTED_PREVIOUS_INSTALLATION'){$blocked=$true}else{throw}}
        Check $blocked 'r6.forward_trial_repair_requires_explicit_switch'
        $held=[IO.File]::Open((Join-Path $root 'native\WindowsAdminMCP.dll'),[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        try{
            $failed=$false
            try{& $installer -Action Install -PackagePath $replacementZip -ExpectedSha256 $repairDigest -ExpectedCommit $manifest.commit -ReplaceUnaccepted|Out-Null}catch{$failed=$true}
            Check ($failed -and (Test-Path (Join-Path $root '.rollback\journal.json')) -and -not(Test-Path (Join-Path $root ('.trial-backup-'+$candidateCommit))) -and (Get-Content (Join-Path $root 'manifest.json') -Raw|ConvertFrom-Json).commit -eq $candidateCommit) 'r6.failed_forward_repair_restores_prior_trial_journal'
        }finally{$held.Dispose()}
        $repair=& $installer -Action Install -PackagePath $replacementZip -ExpectedSha256 $repairDigest -ExpectedCommit $manifest.commit -ReplaceUnaccepted|ConvertFrom-Json
        Check ($repair.status -eq 'INSTALLED_OFFLINE' -and $repair.commit -eq $manifest.commit -and -not $repair.autostart -and (Test-Path (Join-Path $root ('.trial-backup-'+$candidateCommit+'\journal.json')))) 'r6.forward_trial_repair_retains_backup_without_acceptance'
        $read=Read-SavedJob
        Check ($read.job.job_id -eq $saved.job_id -and $read.job.execution.stdout.Trim() -ceq 'upgrade-preserved') 'r6.forward_trial_repair_preserves_jobs'
        $rollback=& $installer -Action Rollback|ConvertFrom-Json
        Check ($rollback.status -eq 'ROLLED_BACK_OFFLINE' -and
            (Get-Content (Join-Path $root 'manifest.json') -Raw|ConvertFrom-Json).commit -ceq $candidateCommit) 'h5.rollback_restores_prior_unaccepted_candidate'
        $prepared=& $installer -Action Prepare -ExpectedCommit $candidateCommit|ConvertFrom-Json
        Check ($prepared.status -eq 'TRIAL_PREPARED' -and $prepared.rollback_retained -and $prepared.logon_enabled -and
            $prepared.service_start -eq 'Auto' -and
            (Test-Path -LiteralPath (Join-Path $root '.rollback\journal.json')) -and
            -not(Test-Path -LiteralPath (Join-Path $root ('.trial-backup-'+$candidateCommit)))) 'h5.prior_trial_journal_reattached_without_acceptance'
        $read=Read-SavedJob
        Check ($read.job.job_id -eq $saved.job_id -and $read.job.execution.stdout.Trim() -ceq 'upgrade-preserved') 'h5.prior_trial_restart_preserves_jobs'
    }finally{
        if(Test-Path -LiteralPath $replacementZip){Remove-Item -LiteralPath $replacementZip -Force}
        if(Test-Path -LiteralPath $replacementRoot){Remove-Item -LiteralPath $replacementRoot -Recurse -Force}
    }

}finally{
    $task=Get-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel' -ErrorAction SilentlyContinue
    if($task -and $task.State.ToString() -ne 'Running'){Unregister-ScheduledTask -TaskName 'WindowsAdminMCP-Tunnel' -Confirm:$false}
    if(Get-Service WindowsAdminMCP -ErrorAction SilentlyContinue){Stop-Service WindowsAdminMCP -ErrorAction SilentlyContinue;& sc.exe delete WindowsAdminMCP|Out-Host}
    if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}
    if(Test-Path -LiteralPath $data){Remove-Item -LiteralPath $data -Recurse -Force}
}
