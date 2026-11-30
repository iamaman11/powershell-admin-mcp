# Local operator orchestration only. The existing installer owns verification,
# protected file swaps and rollback. SCM/Task Scheduler own process lifetime.
[CmdletBinding()]
param([ValidateSet('update','rollback','accept','forget','prune')][string]$Action='update',
      [switch]$RemoteAcceptanceConfirmed,
      [switch]$ScheduledOperator,
       [ValidatePattern('^[a-f0-9]{32}$')][string]$OperationId,
       [ValidatePattern('^[a-f0-9]{40}$')][string]$ExpectedCommit,
       [ValidatePattern('^[a-f0-9]{64}$')][string]$ExpectedPlanSha256)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
function Select-UpdateRun($runs,[string]$commit){
    $matching=@($runs|Where-Object {$_ -and $_.head_sha -ceq $commit -and $_.head_branch -ceq 'main' -and
        $_.event -ceq 'push' -and $_.status -ceq 'completed' -and $_.conclusion -ceq 'success'}|Sort-Object id -Descending)
    if($matching.Count -eq 0){throw 'UPDATE_MAIN_CI_NOT_ACCEPTED'}
    return $matching[0].id
}
function Get-GhReadFailureCategory([string]$message){
    # Never persist raw CLI errors: proxy/credential diagnostics may contain secrets.
    if($message -match '(?i)\bHTTP\s*(401|403|404|407|408|429|5[0-9][0-9])\b'){
        return ('HTTP_'+$Matches[1])
    }
    if($message -match '(?i)certificate|x509|tls handshake'){return 'TLS'}
    if($message -match '(?i)timeout|timed out|connection reset|connection refused|temporary failure|no such host|lookup .* failed'){
        return 'NETWORK'
    }
    if($message -match '(?i)authentication|not logged in|credentials'){return 'AUTH'}
    return 'UNKNOWN'
}
function Invoke-GhJson([string]$endpoint){
    $PSNativeCommandUseErrorActionPreference=$false
    if(-not(Get-Command gh -ErrorAction SilentlyContinue)){throw 'UPDATE_GITHUB_CLI_UNAVAILABLE'}
    for($attempt=1;$attempt -le 4;$attempt++){
        $raw=@(& gh api --hostname github.com $endpoint 2>&1)
        $exitCode=$LASTEXITCODE
        if($exitCode -eq 0){
            if(-not $raw){throw 'UPDATE_GITHUB_RESPONSE_INVALID'}
            try{return ($raw|ConvertFrom-Json -ErrorAction Stop)}
            catch{throw 'UPDATE_GITHUB_RESPONSE_INVALID'}
        }
        $category=Get-GhReadFailureCategory ($raw|Out-String)
        # Authentication, authorization, identity and TLS errors need operator
        # intervention; retry only failures that could be temporary.
        if($category -in @('HTTP_401','HTTP_403','HTTP_404','HTTP_407','TLS','AUTH') -or $attempt -eq 4){
            throw "UPDATE_GITHUB_READ_FAILED category=$category attempt=$attempt exit=$exitCode"
        }
        Write-Warning "UPDATE_GITHUB_READ_RETRY category=$category attempt=$attempt"
        Start-Sleep -Seconds ([math]::Pow(2,$attempt-1))
    }
}
function Read-UpdateReceipt([string]$path,[string]$commit,[string]$runId){
    if((Get-Item -LiteralPath $path).Length -gt 4096){throw 'UPDATE_RECEIPT_SIZE'}
    $r=Get-Content -LiteralPath $path -Raw|ConvertFrom-Json -AsHashtable
    if($r['schema'] -ne 1 -or $r['commit'] -cne $commit -or [string]$r['run_id'] -cne $runId -or
        [string]$r['sha256'] -cnotmatch '^[A-Fa-f0-9]{64}$'){throw 'UPDATE_RECEIPT_MISMATCH'}
    return [string]$r.sha256
}
function Select-UpdateArtifact($artifacts,[string]$runId,[string]$commit){
    $candidates=@($artifacts|Where-Object {$_ -and $_.name -ceq 'WindowsAdminMCP-offline-package' -and
        $_.expired -eq $false -and [string]$_.workflow_run.id -ceq $runId -and
        $_.workflow_run.head_sha -ceq $commit})
    if($candidates.Count -ne 1 -or [long]$candidates[0].id -le 0 -or
        [long]$candidates[0].size_in_bytes -le 0 -or [long]$candidates[0].size_in_bytes -gt 268435456){
        throw 'UPDATE_ARTIFACT_IDENTITY_UNCONFIRMED'
    }
    if([string]$candidates[0].digest -cnotmatch '^sha256:[a-f0-9]{64}$'){
        throw 'UPDATE_ARTIFACT_DIGEST_UNAVAILABLE'
    }
    return $candidates[0]
}
function Assert-UpdateArtifactDigest([string]$archivePath,[string]$digest){
    if($digest -cnotmatch '^sha256:[a-f0-9]{64}$'){
        throw 'UPDATE_ARTIFACT_DIGEST_UNAVAILABLE'
    }
    $observed=(Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if($observed -cne $digest.Substring(7)){
        throw 'UPDATE_ARTIFACT_DIGEST_MISMATCH'
    }
}
function Copy-UpdateDownloadStream([IO.Stream]$source,[IO.Stream]$destination,
    [Threading.CancellationToken]$deadline,[long]$expectedBytes,[int]$stallSeconds=30,
    [long]$maxBytes=268435456,[long]$startingBytes=0){
    if($stallSeconds -lt 1 -or $maxBytes -le 0 -or $expectedBytes -gt $maxBytes -or
        $startingBytes -lt 0 -or ($expectedBytes -gt 0 -and $startingBytes -ge $expectedBytes)){
        throw 'UPDATE_DOWNLOAD_LIMIT_INVALID'
    }
    $buffer=[byte[]]::new(65536)
    $total=$startingBytes
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $lastReport=[long]0
    while($true){
        $readDeadline=[Threading.CancellationTokenSource]::CreateLinkedTokenSource($deadline)
        try{
            $readDeadline.CancelAfter([TimeSpan]::FromSeconds($stallSeconds))
            $count=$source.ReadAsync($buffer,0,$buffer.Length,$readDeadline.Token).GetAwaiter().GetResult()
        }finally{$readDeadline.Dispose()}
        if($count -eq 0){break}
        $total+=$count
        if($total -gt $maxBytes){throw 'UPDATE_DOWNLOAD_SIZE_LIMIT'}
        $destination.Write($buffer,0,$count)
        if($clock.ElapsedMilliseconds - $lastReport -ge 5000){
            $lastReport=$clock.ElapsedMilliseconds
            $percent=if($expectedBytes -gt 0){[math]::Min(99,[int](100*$total/$expectedBytes))}else{-1}
            Write-Progress -Activity 'WindowsAdminMCP update' -Status ("Downloading GitHub artifact: {0:N1} MiB" -f ($total/1MB)) -PercentComplete $percent
            Write-Host ("UPDATE_DOWNLOAD_PROGRESS bytes=$total expected_bytes=$expectedBytes elapsed_seconds=$([int]$clock.Elapsed.TotalSeconds)")
        }
    }
    if($total -eq 0 -or ($expectedBytes -gt 0 -and $total -ne $expectedBytes)){
        throw 'UPDATE_DOWNLOAD_INCOMPLETE'
    }
    Write-Progress -Activity 'WindowsAdminMCP update' -Completed
    Write-Host ("UPDATE_DOWNLOAD_COMPLETE bytes=$total elapsed_seconds=$([int]$clock.Elapsed.TotalSeconds)")
}
function Confirm-UpdateDownloadResponse([Net.Http.HttpResponseMessage]$response,
    [long]$offset,[long]$expectedTotal){
    if($offset -eq 0){
        if([int]$response.StatusCode -ne 200){throw 'UPDATE_DOWNLOAD_FULL_RESPONSE_INVALID'}
        $total=[long]($response.Content.Headers.ContentLength ?? 0)
        if($total -le 0 -or $total -gt 268435456){throw 'UPDATE_DOWNLOAD_LENGTH_UNCONFIRMED'}
        return $total
    }
    $range=$response.Content.Headers.ContentRange
    if([int]$response.StatusCode -ne 206 -or $null -eq $range -or
        -not $range.HasRange -or -not $range.HasLength -or
        $range.From -ne $offset -or $range.To -ne ($expectedTotal-1) -or
        $range.Length -ne $expectedTotal -or
        $response.Content.Headers.ContentLength -ne ($expectedTotal-$offset)){
        throw 'UPDATE_DOWNLOAD_RESUME_UNCONFIRMED'
    }
    return $expectedTotal
}
function Save-UpdateArtifact([string]$uri,[string]$token,[string]$output){
    $deadline=[Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(240))
    $expected=[long]0
    $complete=$false
    try{
        for($attempt=1;$attempt -le 8;$attempt++){
            $client=$null;$request=$null;$response=$null;$inputStream=$null;$outputStream=$null
            $retryable=$true
            $offset=if(Test-Path -LiteralPath $output){(Get-Item -LiteralPath $output).Length}else{[long]0}
            try{
                if($deadline.IsCancellationRequested){throw 'UPDATE_DOWNLOAD_TOTAL_TIMEOUT'}
                Write-Host "UPDATE_DOWNLOAD_START attempt=$attempt offset=$offset max_seconds=240 stall_seconds=15"
                $client=[Net.Http.HttpClient]::new()
                $client.Timeout=[Threading.Timeout]::InfiniteTimeSpan
                $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,[uri]$uri)
                $request.Headers.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$token)
                $request.Headers.UserAgent.ParseAdd('WindowsAdminMCP-Updater')
                $request.Headers.Accept.ParseAdd('application/vnd.github+json')
                if($offset -gt 0){$request.Headers.Range=[Net.Http.Headers.RangeHeaderValue]::new($offset,$null)}
                $response=$client.SendAsync($request,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$deadline.Token).GetAwaiter().GetResult()
                if(-not $response.IsSuccessStatusCode){
                    $retryable=[int]$response.StatusCode -eq 429 -or [int]$response.StatusCode -ge 500
                    throw "UPDATE_ARTIFACT_HTTP_$([int]$response.StatusCode)"
                }
                $expected=Confirm-UpdateDownloadResponse $response $offset $expected
                $inputStream=$response.Content.ReadAsStreamAsync($deadline.Token).GetAwaiter().GetResult()
                $mode=if($offset -eq 0){[IO.FileMode]::CreateNew}else{[IO.FileMode]::Open}
                $outputStream=[IO.File]::Open($output,$mode,[IO.FileAccess]::Write,[IO.FileShare]::None)
                if($offset -gt 0){[void]$outputStream.Seek(0,[IO.SeekOrigin]::End)}
                Copy-UpdateDownloadStream $inputStream $outputStream $deadline.Token $expected 15 268435456 $offset
                $outputStream.Flush()
                $complete=$true
                return
            }catch{
                $saved=if(Test-Path -LiteralPath $output){(Get-Item -LiteralPath $output).Length}else{[long]0}
                $reason=if($_.Exception.Message -match '^UPDATE_[A-Z0-9_]+$'){
                    $_.Exception.Message
                }else{
                    $cause=$_.Exception
                    while($cause.InnerException){$cause=$cause.InnerException}
                    $cause.GetType().Name
                }
                if($reason -match '^UPDATE_DOWNLOAD_(SIZE_LIMIT|LIMIT_INVALID|LENGTH_UNCONFIRMED|RESUME_UNCONFIRMED|FULL_RESPONSE_INVALID)$'){$retryable=$false}
                if(-not $retryable -or $attempt -eq 8 -or $deadline.IsCancellationRequested){
                    throw "UPDATE_ARTIFACT_DOWNLOAD_FAILED attempt=$attempt bytes=$saved reason=$reason"
                }
                Write-Warning "UPDATE_DOWNLOAD_RETRY attempt=$attempt bytes=$saved reason=$reason"
            }finally{
                if($outputStream){$outputStream.Dispose()}
                if($inputStream){$inputStream.Dispose()}
                if($response){$response.Dispose()}
                if($request){$request.Dispose()}
                if($client){$client.Dispose()}
            }
            Start-Sleep -Seconds 1
        }
    }finally{
        $deadline.Dispose()
        # Partial bytes are only useful inside this one verified artifact fetch.
        if(-not $complete -and (Test-Path -LiteralPath $output)){
            Remove-Item -LiteralPath $output -Force
        }
    }
}
function Expand-UpdateArtifact([string]$archivePath,[string]$destination){
    $archive=[IO.Compression.ZipFile]::OpenRead($archivePath)
    try{
        foreach($name in @('WindowsAdminMCP-win-x64.zip','WindowsAdminMCP-update.json')){
            $items=@($archive.Entries|Where-Object {$_.Name -ceq $name})
            $limit=if($name -ceq 'WindowsAdminMCP-update.json'){4096}else{268435456}
            if($items.Count -ne 1 -or $items[0].Length -le 0 -or $items[0].Length -gt $limit){
                throw 'UPDATE_ARTIFACT_CONTENT_INVALID'
            }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($items[0],(Join-Path $destination $name))
        }
    }finally{$archive.Dispose()}
}
function Assert-IdleStore($report){
    Assert-ValidStore $report
    if($report.store.running -ne 0 -or $report.store.queued -ne 0 -or $report.store.cancelRequested -ne 0){
        throw 'UPDATE_DRAIN_INCOMPLETE'
    }
}
function Assert-ValidStore($report){
    if($null -eq $report.service -or $report.service.status -ne 'OK' -or
        $null -eq $report.store -or $report.store.schemaVersion -notin @(4,5)){throw 'UPDATE_STORE_UNCONFIRMED'}
}
function Extract-VerifiedDrainTool([string]$package,[string]$destination){
    # Extract only the native publish directory from an already verified CI
    # package; a self-contained .NET publish can still have companion files.
    # The updater can drain a legacy installed service using a new verified
    # operator CLI, without modifying the protected installed helper first.
    $archive=[IO.Compression.ZipFile]::OpenRead($package)
    try{
        $files=@($archive.Entries|Where-Object {$_.FullName.StartsWith('native/',[StringComparison]::Ordinal) -and $_.Name})
        $metadata=@($archive.Entries|Where-Object FullName -ceq 'manifest.json')
        if(@($files|Where-Object FullName -ceq 'native/WindowsAdminMCP.exe').Count -ne 1 -or
            $metadata.Count -ne 1){throw 'UPDATE_DRAIN_TOOL_PACKAGE_SHAPE'}
        $stream=$metadata[0].Open()
        try{
            $reader=[IO.StreamReader]::new($stream)
            try{$manifest=$reader.ReadToEnd()|ConvertFrom-Json}finally{$reader.Dispose()}
        }finally{$stream.Dispose()}
        [void][IO.Directory]::CreateDirectory($destination)
        $prefix=[IO.Path]::GetFullPath($destination).TrimEnd([char]'\')+'\'
        foreach($file in $files){
            $relative=$file.FullName.Substring(7)
            if($relative -match '(^|/)\.\.?(/|$)' -or $relative.Contains('\')){throw 'UPDATE_DRAIN_TOOL_PATH'}
            $target=[IO.Path]::GetFullPath((Join-Path $destination ($relative.Replace('/','\'))))
            if(-not $target.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)){throw 'UPDATE_DRAIN_TOOL_PATH'}
            $entry=$manifest.files.PSObject.Properties[$file.FullName]
            if($null -eq $entry -or [string]$entry.Value -cnotmatch '^[A-Fa-f0-9]{64}$'){
                throw 'UPDATE_DRAIN_TOOL_MANIFEST'
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $target))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($file,$target)
            if((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ine [string]$entry.Value){
                throw 'UPDATE_DRAIN_TOOL_HASH_MISMATCH'
            }
        }
        return (Join-Path $destination 'WindowsAdminMCP.exe')
    }finally{$archive.Dispose()}
}
function Invoke-UpdateDrain([string]$tool,[ValidateSet('drain','resume')][string]$operation){
    $PSNativeCommandUseErrorActionPreference=$false
    $raw=& $tool maintenance $operation
    if($LASTEXITCODE -ne 0 -or -not $raw){throw 'UPDATE_NATIVE_DRAIN_FAILED'}
    $result=$raw|ConvertFrom-Json
    if($result.status -ne 'OK'){throw 'UPDATE_NATIVE_DRAIN_UNCONFIRMED'}
    return $result
}
function Select-UpdateClients($processes,[string]$executable,[int[]]$allowedParents){
    @($processes|Where-Object {$_ -and $_.ExecutablePath -ieq $executable -and
        $_.CommandLine -match '\sstdio\s*$' -and $_.ParentProcessId -notin $allowedParents})
}
function Assert-UpdateClientScope($client,[int]$sessionId,[string]$sid,[string]$ownerSid){
    if($client.SessionId -ne $sessionId){throw 'UPDATE_CLIENT_OTHER_SESSION'}
    if($ownerSid -cne $sid){throw 'UPDATE_CLIENT_OTHER_OWNER'}
}
function Assert-BlockingLauncherIdentity($launcher,$children){
    if($launcher.Name -in @('services.exe','svchost.exe','winlogon.exe','explorer.exe',
                           'WindowsAdminMCP.exe','tunnel-client-runtime.exe')){
        throw 'UPDATE_CLIENT_PARENT_PROTECTED'
    }
    if(-not $launcher.ExecutablePath){throw 'UPDATE_CLIENT_PARENT_PATH_UNCONFIRMED'}
    foreach($child in $children){
        if([datetime]$launcher.CreationDate -gt [datetime]$child.CreationDate){
            throw 'UPDATE_CLIENT_PARENT_IDENTITY_CHANGED'
        }
    }
}
function Assert-InstalledUpdateSource([string]$scriptDirectory,[string]$installRoot,$manifest){
    $expected=[IO.Path]::GetFullPath((Join-Path $installRoot 'native\installer')).TrimEnd([char]'\')
    $actual=[IO.Path]::GetFullPath($scriptDirectory).TrimEnd([char]'\')
    if($actual -ine $expected){return $false}
    # The script is already in the protected installation. Confirm it is part
    # of the verified package before relaxing the source-checkout requirement.
    foreach($relative in @('native/installer/Install-Native.ps1',
                           'native/installer/Update-Native.ps1',
                           'native/installer/NativeFileSwap.ps1',
                           'native/installer/VendorLock.Generated.ps1')){
        $entry=$manifest.files.PSObject.Properties[$relative]
        if($null -eq $entry -or [string]$entry.Value -cnotmatch '^[A-Fa-f0-9]{64}$'){
            throw 'UPDATE_INSTALLED_HELPER_NOT_IN_MANIFEST'
        }
        $file=Join-Path $installRoot ($relative.Replace('/','\'))
        if(-not(Test-Path -LiteralPath $file -PathType Leaf) -or
           (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ine [string]$entry.Value){
            throw 'UPDATE_INSTALLED_HELPER_HASH_MISMATCH'
        }
    }
    return $true
}
function Assert-InstalledRollbackTarget([string]$scriptDirectory,[string]$installRoot,$current,$previous){
    # An in-place updater must remain callable after the native directory has
    # been replaced. Legacy backups without helpers need a stable checkout.
    if(-not(Assert-InstalledUpdateSource $scriptDirectory $installRoot $current)){return}
    foreach($relative in @('native/installer/Install-Native.ps1',
                           'native/installer/NativeFileSwap.ps1')){
        if($previous['files'] -isnot [Collections.IDictionary] -or
           -not $previous['files'].Contains($relative)){
            throw 'UPDATE_LEGACY_ROLLBACK_REQUIRES_CHECKOUT'
        }
    }
}
function Test-UpdaterPrincipal([string]$userId,[string]$account,[string]$sid=''){
    if($userId -ieq $account -or ($sid -and $userId -ceq $sid)){return $true}
    if(-not $sid -or -not $userId){return $false}
    try{
        $resolved=([Security.Principal.NTAccount]::new($userId)).Translate([Security.Principal.SecurityIdentifier])
        return $resolved.Value -ceq $sid
    }catch{return $false}
}
function Test-ScheduledUpdateIdentity($task,[string]$account,[string]$updater,[string]$operation,
                                       [string]$sid='',[string]$pwsh='',
                                       [string]$mode='update',[string]$expectedCommit='',
                                       [string]$expectedPlan=''){
    $verb=if($mode -ceq 'accept'){
        '-Action accept -RemoteAcceptanceConfirmed -ExpectedCommit '+$expectedCommit
    }elseif($mode -ceq 'forget' -and $expectedCommit -cmatch '^[a-f0-9]{40}$'){
        '-Action forget -ExpectedCommit '+$expectedCommit
    }elseif($mode -ceq 'prune' -and $expectedCommit -cmatch '^[a-f0-9]{40}$' -and
             $expectedPlan -cmatch '^[a-f0-9]{64}$'){
        '-Action prune -ExpectedCommit '+$expectedCommit+' -ExpectedPlanSha256 '+$expectedPlan
    }elseif($mode -ceq 'update' -and $expectedCommit -cmatch '^[a-f0-9]{40}$'){
        '-Action update -ExpectedCommit '+$expectedCommit
    }else{return $false}
    $expectedArguments='-NoProfile -NonInteractive -File "'+$updater+'" '+$verb+
        ' -ScheduledOperator -OperationId '+$operation
    return $null -ne $task -and $task.State.ToString() -eq 'Running' -and
        (Test-UpdaterPrincipal $task.Principal.UserId $account $sid) -and
        ($pwsh -eq '' -or $task.Actions[0].Execute -ieq $pwsh) -and
        $task.Principal.LogonType.ToString() -eq 'Interactive' -and
        $task.Principal.RunLevel.ToString() -eq 'Highest' -and @($task.Actions).Count -eq 1 -and
        $task.Actions[0].Arguments -ceq $expectedArguments
}
function Assert-InstalledDoctorReport($d){
    # The updater consumes the package integrity field, not a particular
    # Doctor presentation schema. A new Doctor schema must not make a verified
    # installation look broken during the exact-commit readiness readback.
    if($null -eq $d -or ($d.schemaVersion -isnot [int] -and $d.schemaVersion -isnot [long]) -or
       $d.schemaVersion -lt 1 -or
       $d.package.status -ne 'VERIFIED'){throw 'UPDATE_INSTALLED_PACKAGE_UNVERIFIED'}
}
function Test-UpdateBuildIdentity($manifest,[string]$version){
    # New releases bind .NET assembly metadata to the source tree; the
    # manifest separately binds installation to the exact main commit.
    # Historical packages embedded the commit SHA in the binary instead.
    $tree=if($manifest.PSObject.Properties.Name -ccontains 'source_tree'){$manifest.source_tree}else{$manifest.commit}
    return ($tree -cmatch '^[a-f0-9]{40}$' -and $version.EndsWith('+'+$tree,[StringComparison]::Ordinal))
}
# Dot-sourcing exposes only the pure checks for isolated CI, not a way around
# the public local-console guard.
if($MyInvocation.InvocationName -eq '.'){return}
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
if(-not [Environment]::UserInteractive -or [Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0 -or
    $identity.IsSystem -or -not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){
    throw 'UPDATE_LOCAL_INTERACTIVE_ADMIN_REQUIRED'
}
if($ScheduledOperator){
    if($Action -notin @('update','accept','forget','prune') -or -not $OperationId -or
       ($Action -eq 'accept' -and (-not $RemoteAcceptanceConfirmed -or -not $ExpectedCommit)) -or
       ($Action -eq 'forget' -and ($RemoteAcceptanceConfirmed -or -not $ExpectedCommit -or $ExpectedPlanSha256)) -or
       ($Action -eq 'prune' -and ($RemoteAcceptanceConfirmed -or -not $ExpectedCommit -or -not $ExpectedPlanSha256)) -or
       ($Action -eq 'accept' -and $ExpectedPlanSha256) -or
       ($Action -eq 'update' -and ($RemoteAcceptanceConfirmed -or -not $ExpectedCommit -or $ExpectedPlanSha256))){
        throw 'UPDATE_SCHEDULED_OPERATION_INVALID'
    }
    $operatorTask=Get-ScheduledTask -TaskName 'WindowsAdminMCP-OperatorUpdate' -ErrorAction SilentlyContinue
    $verifiedOperator=Test-ScheduledUpdateIdentity $operatorTask $identity.Name $PSCommandPath $OperationId $identity.User.Value (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe') $Action $ExpectedCommit $ExpectedPlanSha256
    if(-not $verifiedOperator){
        throw 'UPDATE_SCHEDULED_TASK_NOT_CONFIRMED'
    }
}elseif([Console]::IsInputRedirected -or $OperationId){
    throw 'UPDATE_LOCAL_INTERACTIVE_ADMIN_REQUIRED'
}
if($Action -eq 'update' -and -not $ExpectedCommit){throw 'UPDATE_EXPECTED_COMMIT_REQUIRED'}
$root=Join-Path $env:ProgramFiles 'WindowsAdminMCP'
$native=Join-Path $root 'native\WindowsAdminMCP.exe'
$startup=Join-Path $root 'native\NativeStartup.ps1'
$installer=Join-Path $PSScriptRoot 'Install-Native.ps1'
$retention=Join-Path $PSScriptRoot 'BackupRetention.ps1'
$repo='iamaman11/powershell-admin-mcp'
$checkout=Split-Path -Parent $PSScriptRoot
$stage=if($Action -eq 'accept'){'accept_preflight'}elseif($Action -eq 'forget'){'legacy_preflight'}elseif($Action -eq 'prune'){'backup_preflight'}else{'preflight'}
$download=$null
$stopping=$false
$maintenance=$false
$closedClients=0
$closedLaunchers=0
$candidateNative=$null
$drainTool=$null
$drainRequested=$false
$cancelledQueued=0
$cancelRequested=0
$current=$null
$installed=$null
$legacyDeleted=$null
$legacyRemaining=$null
$backupPlan=$null
$backupCandidates=$null
$backupCandidateBytes=$null
$backupRetained=$null
$backupReclaimed=$null
function Write-OperatorStage([string]$state,[string]$reason=''){
    if(-not $ScheduledOperator){return}
    $target=Join-Path $root '.operator-update.json'
    $temp=Join-Path $root ('.operator-update-'+$OperationId+'.tmp')
    $commit=if($null -ne $current){$current.commit}elseif($null -ne $installed){$installed.commit}else{$null}
    $status=[ordered]@{schema=1;operation_id=$OperationId;state=$state;stage=$stage;
        operation_action=if($Action -eq 'accept'){'ACCEPT'}elseif($Action -eq 'forget'){'FORGET_LEGACY'}elseif($Action -eq 'prune'){'CLEANUP_BACKUPS'}else{'REQUEST'};
        commit=$commit;reason=$reason;deleted_count=$legacyDeleted;remaining_count=$legacyRemaining;
        plan_sha256=$backupPlan;candidate_count=$backupCandidates;candidate_bytes=$backupCandidateBytes;
        retained_count=$backupRetained;reclaimed_bytes=$backupReclaimed;
        rollback_pending=(Test-Path -LiteralPath (Join-Path $root '.rollback\journal.json'));
        updated_utc=[DateTimeOffset]::UtcNow.ToString('o')}
    [IO.File]::WriteAllText($temp,($status|ConvertTo-Json -Compress),[Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temp,$target,$true)
}
function Read-InstalledDoctor {
    # doctor deliberately returns nonzero for NOT_TESTED remote evidence.
    $PSNativeCommandUseErrorActionPreference=$false
    $raw=& $native doctor
    $d=$raw|ConvertFrom-Json
    Assert-InstalledDoctorReport $d
    return $d
}
function Get-UpdateClients([int[]]$allowedParents){
    @(Select-UpdateClients @(Get-CimInstance Win32_Process -Filter "Name='WindowsAdminMCP.exe'") $native $allowedParents)
}
function Assert-ClosedClients([int[]]$allowedParents){
    if(@(Get-UpdateClients $allowedParents).Count){throw 'UPDATE_LOCAL_CLIENTS_RESTARTED_OR_ACTIVE'}
}
function Stop-ProvenUpdateProcess($cim,[int]$session){
    $process=$null
    try{
        try{$process=[Diagnostics.Process]::GetProcessById($cim.ProcessId)}
        catch [ArgumentException]{return $false}
        if($process.HasExited){return $false}
        if($process.SessionId -ne $session -or
           $process.MainModule.FileName -ine $cim.ExecutablePath -or
           ($process.StartTime - [datetime]$cim.CreationDate).Duration().TotalSeconds -gt 2){
            throw 'UPDATE_CLIENT_IDENTITY_CHANGED'
        }
        try{$process.Kill()}
        catch [InvalidOperationException]{if(-not $process.HasExited){throw}}
        if(-not $process.WaitForExit(5000)){throw 'UPDATE_CLIENT_EXIT_TIMEOUT'}
        return $true
    }finally{if($process){$process.Dispose()}}
}
function Assert-NotUpdaterAncestor([int]$targetPid){
    # Closing the console hosting this updater would interrupt the file swap.
    $ancestor=$PID
    for($hop=0;$hop -lt 32;$hop++){
        if($ancestor -eq $targetPid){throw 'UPDATE_CLIENT_PARENT_IS_OPERATOR'}
        $current=Get-CimInstance Win32_Process -Filter ("ProcessId="+$ancestor) -ErrorAction Stop
        if(-not $current -or $current.ParentProcessId -le 4){return}
        $ancestor=[int]$current.ParentProcessId
    }
    throw 'UPDATE_OPERATOR_ANCESTRY_UNCONFIRMED'
}
function Stop-BlockingLaunchers($clients,[int]$session,[string]$sid){
    # Escalate only if the same leaf frontends have already been closed but
    # are being recreated. The responsible direct parents are then blockers.
    $closed=0
    $parentGroups=@($clients|Group-Object ParentProcessId)
    if($parentGroups.Count -gt 8){throw 'UPDATE_CLIENT_PARENT_COUNT_UNEXPECTED'}
    foreach($group in $parentGroups){
        $parentPid=[int]$group.Name
        $launcher=Get-CimInstance Win32_Process -Filter ("ProcessId="+$parentPid) -ErrorAction Stop
        if(-not $launcher){continue}
        Assert-BlockingLauncherIdentity $launcher $group.Group
        Assert-NotUpdaterAncestor $parentPid
        $owner=Invoke-CimMethod -InputObject $launcher -MethodName GetOwnerSid -ErrorAction Stop
        if($owner.ReturnValue -ne 0){throw 'UPDATE_CLIENT_PARENT_OWNER_UNCONFIRMED'}
        Assert-UpdateClientScope $launcher $session $sid ([string]$owner.Sid)
        if(Stop-ProvenUpdateProcess $launcher $session){$closed++}
    }
    return $closed
}
function Stop-LocalStdioClients {
    # First stop this package's own stdio frontends. If a launcher persistently
    # recreates them, stop that proven direct parent in the same user/session.
    # Never touch foreign sessions, protected processes or the update console.
    $session=[Diagnostics.Process]::GetCurrentProcess().SessionId
    $sid=$identity.User.Value
    $closed=0
    $launchers=0
    for($pass=0;$pass -lt 4;$pass++){
        $clients=@(Get-UpdateClients @())
        if(-not $clients.Count){return [pscustomobject]@{clients=$closed;launchers=$launchers}}
        if($clients.Count -gt 32){throw 'UPDATE_CLIENT_COUNT_UNEXPECTED'}
        # Validate every target before terminating any client in this pass.
        foreach($client in $clients){
            $owner=Invoke-CimMethod -InputObject $client -MethodName GetOwnerSid -ErrorAction Stop
            if($owner.ReturnValue -ne 0){throw 'UPDATE_CLIENT_OWNER_READBACK_FAILED'}
            Assert-UpdateClientScope $client $session $sid ([string]$owner.Sid)
        }
        if($pass -eq 2){$launchers+=Stop-BlockingLaunchers $clients $session $sid}
        foreach($client in $clients){
            $current=Get-CimInstance Win32_Process -Filter ("ProcessId="+$client.ProcessId) -ErrorAction Stop
            if(-not $current){continue}
            if($current.CreationDate -ne $client.CreationDate -or
               @(Select-UpdateClients @($current) $native @()).Count -ne 1){throw 'UPDATE_CLIENT_IDENTITY_CHANGED'}
            $owner=Invoke-CimMethod -InputObject $current -MethodName GetOwnerSid -ErrorAction Stop
            if($owner.ReturnValue -ne 0){throw 'UPDATE_CLIENT_OWNER_READBACK_FAILED'}
            Assert-UpdateClientScope $current $session $sid ([string]$owner.Sid)
            if(Stop-ProvenUpdateProcess $current $session){$closed++}
        }
        Start-Sleep -Milliseconds 250
    }
    Assert-ClosedClients @()
    return [pscustomobject]@{clients=$closed;launchers=$launchers}
}
function Read-Manifest {Get-Content -LiteralPath (Join-Path $root 'manifest.json') -Raw|ConvertFrom-Json}
try{
    Write-OperatorStage 'RUNNING'
    $installed=Read-Manifest
    if($Action -eq 'accept'){
        if(-not $RemoteAcceptanceConfirmed){throw 'REMOTE_ACCEPTANCE_REQUIRED'}
        if($ScheduledOperator -and $installed.commit -cne $ExpectedCommit){
            throw 'UPDATE_ACCEPT_COMMIT_MISMATCH'
        }
        if(-not(Test-Path -LiteralPath (Join-Path $root '.rollback\journal.json') -PathType Leaf)){
            throw 'UPDATE_ACCEPT_NO_PENDING_JOURNAL'
        }
        $d=Read-InstalledDoctor
        if($d.package.commit -cne $installed.commit -or
           -not $d.localOperationalReady -or -not $d.userWorkerReady -or
           -not(Test-UpdateBuildIdentity $installed $d.service.versions.informational_version)){
            throw 'UPDATE_ACCEPT_NOT_READY'
        }
        $stage='accept'
        Write-OperatorStage 'RUNNING'
        $accepted=& $installer -Action Accept -ExpectedCommit $installed.commit -RemoteAcceptanceConfirmed|ConvertFrom-Json
        if($accepted.status -cne 'ACCEPTED' -or $accepted.commit -cne $installed.commit){
            throw 'UPDATE_ACCEPT_OUTCOME_UNCONFIRMED'
        }
        $stage='accepted'
        Write-OperatorStage 'COMPLETED'
        $accepted|ConvertTo-Json -Compress
        return
    }
    if($Action -eq 'prune'){
        if($installed.commit -cne $ExpectedCommit -or -not $ExpectedPlanSha256){
            throw 'UPDATE_BACKUP_COMMIT_OR_PLAN_MISMATCH'
        }
        $d=Read-InstalledDoctor
        if($d.package.commit -cne $installed.commit -or -not $d.localOperationalReady){
            throw 'UPDATE_BACKUP_INSTALLED_PACKAGE_UNREADY'
        }
        $stage='backup_cleanup'
        Write-OperatorStage 'RUNNING'
        $removed=& $retention -Action Apply -ExpectedCommit $installed.commit -ExpectedPlanSha256 $ExpectedPlanSha256|ConvertFrom-Json
        if($removed.status -cne 'COMPLETED' -or $removed.installed_commit -cne $installed.commit -or
           $removed.plan_sha256 -cne $ExpectedPlanSha256 -or $removed.deleted_count -lt 0 -or
           $removed.reclaimed_bytes -lt 0){throw 'UPDATE_BACKUP_EFFECT_UNCONFIRMED'}
        $legacyDeleted=[int]$removed.deleted_count
        $legacyRemaining=[int]$removed.remaining_count
        $backupPlan=$removed.plan_sha256
        $backupReclaimed=[long]$removed.reclaimed_bytes
        $stage='backup_cleaned'
        Write-OperatorStage 'COMPLETED'
        $removed|ConvertTo-Json -Compress
        return
    }
    $d=Read-InstalledDoctor
    Assert-ValidStore $d
    if($d.package.commit -cne $installed.commit -or -not(Test-UpdateBuildIdentity $installed $d.service.versions.informational_version)){throw 'UPDATE_INSTALLED_IDENTITY_MISMATCH'}
    $before=& $startup -Action Status|ConvertFrom-Json
    if(-not $before.definition_valid -or -not $before.service_binding_valid){throw 'UPDATE_STARTUP_UNCONFIRMED'}
    $pending=Test-Path -LiteralPath (Join-Path $root '.rollback\journal.json')
    if($Action -eq 'forget'){
        if($ExpectedCommit -cne $installed.commit -or $pending){
            throw 'UPDATE_LEGACY_REQUIRES_ACCEPTED_COMMIT'
        }
        if($d.store.needsReconciliation -ne 17 -or $d.store.queued -ne 0 -or
           $d.store.running -ne 0 -or $d.store.cancelRequested -ne 0 -or
            $d.store.waitingForResume -ne 0 -or $d.store.waitingForReboot -ne 0){
            throw 'UPDATE_LEGACY_NOT_QUIESCENT_OR_COUNT_MISMATCH'
        }
    }
    if($Action -eq 'update'){
        $stage='acquire'
        $main=(Invoke-GhJson "repos/$repo/commits/main").sha
        if($main -cnotmatch '^[a-f0-9]{40}$'){throw 'UPDATE_MAIN_IDENTITY'}
        if($main -cne $ExpectedCommit){throw 'UPDATE_EXPECTED_COMMIT_MISMATCH'}
        if($main -ceq $installed.commit){
            Write-OperatorStage 'NO_UPDATE'
            [pscustomobject]@{status='NO_UPDATE';commit=$main;startup_ready=$before.startup_ready}|ConvertTo-Json -Compress
            return
        }
        if(-not(Assert-InstalledUpdateSource $PSScriptRoot $root $installed)){
            # Backward-compatible route for older installations whose package
            # does not contain the updater. Kept only for their first upgrade.
            $source=(& git -C $checkout rev-parse HEAD).Trim()
            if($LASTEXITCODE -ne 0 -or $source -cne $main){throw 'UPDATE_CHECKOUT_NOT_CURRENT_MAIN'}
            $dirty=@(& git -C $checkout status --porcelain --untracked-files=no)
            if($LASTEXITCODE -ne 0 -or $dirty.Count){throw 'UPDATE_CHECKOUT_NOT_CLEAN'}
        }
        $runs=(Invoke-GhJson "repos/$repo/actions/workflows/windows-acceptance.yml/runs?branch=main&event=push&head_sha=$main&per_page=20").workflow_runs
        $runId=[string](Select-UpdateRun $runs $main)
        $download=Join-Path $root ('update-'+[guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($download)
        $artifact=Select-UpdateArtifact (Invoke-GhJson "repos/$repo/actions/runs/$runId/artifacts?per_page=100").artifacts $runId $main
        $token=(& gh auth token --hostname github.com)
        if($LASTEXITCODE -ne 0 -or -not $token){throw 'UPDATE_GITHUB_AUTH_UNAVAILABLE'}
        $archivePath=Join-Path $download 'github-artifact.zip'
        try{
            Save-UpdateArtifact "https://api.github.com/repos/$repo/actions/artifacts/$($artifact.id)/zip" (([string]$token).Trim()) $archivePath
        }finally{$token=$null}
        Assert-UpdateArtifactDigest $archivePath ([string]$artifact.digest)
        Expand-UpdateArtifact $archivePath $download
        Remove-Item -LiteralPath $archivePath -Force
        $packages=@(Get-ChildItem -LiteralPath $download -File -Recurse -Filter 'WindowsAdminMCP-win-x64.zip')
        $receipts=@(Get-ChildItem -LiteralPath $download -File -Recurse -Filter 'WindowsAdminMCP-update.json')
        if($packages.Count -ne 1 -or $receipts.Count -ne 1){throw 'UPDATE_ARTIFACT_CONTENT_INVALID'}
        $digest=Read-UpdateReceipt $receipts[0].FullName $main $runId
        $verified=& $installer -Action Verify -PackagePath $packages[0].FullName -ExpectedSha256 $digest -ExpectedCommit $main|ConvertFrom-Json
        if($verified.status -ne 'VERIFIED' -or $verified.commit -cne $main){throw 'UPDATE_PACKAGE_IDENTITY'}
        $candidateNative=Extract-VerifiedDrainTool $packages[0].FullName (Join-Path $download 'candidate')
        # A moving main is not a license to install an unintended revision.
        if((Invoke-GhJson "repos/$repo/commits/main").sha -cne $main){throw 'UPDATE_MAIN_MOVED'}
    }elseif($Action -eq 'rollback'){
        if(-not $pending){throw 'UPDATE_PENDING_ROLLBACK_REQUIRED'}
        $priorPath=Join-Path $root '.rollback\manifest.json'
        if(-not(Test-Path -LiteralPath $priorPath -PathType Leaf)){throw 'UPDATE_ROLLBACK_TARGET_UNPROVEN'}
        $prior=Get-Content -LiteralPath $priorPath -Raw|ConvertFrom-Json -AsHashtable
        if($prior['store_schema'] -notin @(4,5) -or $prior['commit'] -cnotmatch '^[a-f0-9]{40}$'){
            throw 'UPDATE_ROLLBACK_TARGET_UNPROVEN'
        }
        # The live service has already reported the authoritative SQLite
        # version. Fail before stopping ingress if a rollback reader is older.
        if([int]$prior['store_schema'] -lt [int]$d.store.schemaVersion){
            throw 'UPDATE_ROLLBACK_STORE_DOWNGRADE_FORBIDDEN'
        }
        Assert-InstalledRollbackTarget $PSScriptRoot $root $installed $prior
    }
    $stage='drain'
    # Stop new ingress and disposable local clients first. The verified native
    # operator then atomically gates admission in a new service, or cancels
    # through the legacy typed queue API during the first upgrade.
    $stopping=$true
    $null=& $startup -Action Stop -ExpectedNativeSha256 $installed.files.'native/WindowsAdminMCP.exe'
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while(@(Get-Process -Name 'tunnel-client-runtime' -ErrorAction SilentlyContinue).Count -and $clock.Elapsed.TotalSeconds -lt 15){Start-Sleep -Milliseconds 200}
    if(@(Get-Process -Name 'tunnel-client-runtime' -ErrorAction SilentlyContinue).Count){throw 'UPDATE_TUNNEL_NOT_QUIESCENT'}
    $drained=Stop-LocalStdioClients
    $closedClients=$drained.clients
    $closedLaunchers=$drained.launchers
    Assert-ClosedClients @()
    $drainTool=if($candidateNative){$candidateNative}else{$native}
    $drain=Invoke-UpdateDrain $drainTool 'drain'
    $drainRequested=$true
    $cancelledQueued=[int]$drain.cancelled_queued
    $cancelRequested=[int]$drain.cancel_requested
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do{
        $d=Read-InstalledDoctor
        Assert-ValidStore $d
        if($d.store.running -eq 0 -and $d.store.queued -eq 0 -and $d.store.cancelRequested -eq 0){break}
        Start-Sleep -Milliseconds 500
    }while($clock.Elapsed.TotalSeconds -lt 60)
    if($d.store.running -ne 0 -or $d.store.queued -ne 0 -or $d.store.cancelRequested -ne 0){
        throw 'UPDATE_DRAIN_TIMEOUT'
    }
    $stage='maintenance'
    Stop-Service WindowsAdminMCP -ErrorAction Stop
    $receipt=& $installer -Action Maintenance -ExpectedCommit $installed.commit|ConvertFrom-Json
    if($receipt.status -ne 'MAINTENANCE_READY'){throw 'UPDATE_MAINTENANCE_UNCONFIRMED'}
    $maintenance=$true
    if($Action -eq 'forget'){
        $stage='legacy_plan'
        $PSNativeCommandUseErrorActionPreference=$false
        $planRaw=& $native maintenance legacy-unknown plan
        if($LASTEXITCODE -ne 0 -or -not $planRaw){throw 'UPDATE_LEGACY_PLAN_FAILED'}
        $plan=$planRaw|ConvertFrom-Json
        if($plan.status -cne 'READY' -or $plan.legacy_count -ne 17 -or
           $plan.fingerprint -cnotmatch '^[a-f0-9]{64}$'){throw 'UPDATE_LEGACY_PLAN_UNCONFIRMED'}
        $stage='legacy_apply'
        Write-OperatorStage 'RUNNING'
        $appliedRaw=& $native maintenance legacy-unknown apply $plan.fingerprint
        if($LASTEXITCODE -ne 0 -or -not $appliedRaw){throw 'UPDATE_LEGACY_APPLY_UNKNOWN'}
        $applied=$appliedRaw|ConvertFrom-Json
        if($applied.status -cne 'CLEARED' -or $applied.deleted_count -ne 17 -or
           $applied.remaining_count -ne 0 -or $applied.fingerprint -cne $plan.fingerprint){
            throw 'UPDATE_LEGACY_APPLY_UNCONFIRMED'
        }
        $legacyDeleted=17
        $legacyRemaining=0
    }
    $stage=if($Action -eq 'forget'){'legacy_prepare'}else{'swap'}
    if($Action -eq 'update'){
        $swapped=& $installer -Action Install -PackagePath $packages[0].FullName -ExpectedSha256 $digest -ExpectedCommit $main -ReplaceUnaccepted:$pending|ConvertFrom-Json
        if($swapped.status -ne 'INSTALLED_OFFLINE' -or $swapped.commit -cne $main){throw 'UPDATE_INSTALL_UNCONFIRMED'}
    }elseif($Action -eq 'rollback'){
        $rolled=& $installer -Action Rollback|ConvertFrom-Json
        if($rolled.status -ne 'ROLLED_BACK_OFFLINE'){throw 'UPDATE_ROLLBACK_UNCONFIRMED'}
    }
    $stage='prepare'
    $current=Read-Manifest
    $prepared=& $installer -Action Prepare -ExpectedCommit $current.commit|ConvertFrom-Json
    if($prepared.status -ne 'TRIAL_PREPARED'){throw 'UPDATE_PREPARE_UNCONFIRMED'}
    if($Action -eq 'update' -and (-not $prepared.logon_enabled -or $prepared.service_start -ne 'Auto')){
        throw 'UPDATE_TRIAL_AUTOSTART_UNCONFIRMED'
    }
    $stage='start'
    $null=& $startup -Action Start -ExpectedNativeSha256 $current.files.'native/WindowsAdminMCP.exe'
    $stage='readiness'
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do{
        $after=Read-InstalledDoctor
        if($null -ne $after.service -and $after.service.status -eq 'OK' -and
            (Test-UpdateBuildIdentity $current $after.service.versions.informational_version)){break}
        Start-Sleep -Milliseconds 500
    }while($clock.Elapsed.TotalSeconds -lt 20)
    if($null -eq $after.service -or $after.service.status -ne 'OK' -or
        -not(Test-UpdateBuildIdentity $current $after.service.versions.informational_version)){throw 'UPDATE_SERVICE_READBACK_FAILED'}
    $startupState=& $startup -Action Status|ConvertFrom-Json
    if($Action -eq 'update' -and -not $startupState.startup_ready){throw 'UPDATE_STARTUP_DURABILITY_READBACK_FAILED'}
    $ready=$false
    $configuredProfiles=@(& $startup -Action Profiles|ConvertFrom-Json)
    $needsInternet=@($configuredProfiles|Where-Object {$_.network_mode -eq 'INTERNET'}).Count -gt 0
    if($after.tun -eq 'READY' -or -not $needsInternet){
        $clock=[Diagnostics.Stopwatch]::StartNew()
        do{
            try{
                $state=& $startup -Action Status|ConvertFrom-Json
                $v=@($state.tunnel_instances)
                $profiles=$configuredProfiles
                if($state.task -eq 'Running' -and $v.Count -eq $profiles.Count -and $profiles.Count -gt 0 -and
                    @($v|Where-Object {$_.ExecutablePath -ine (Join-Path $root 'client\tunnel-client-runtime.exe')}).Count -eq 0){
                    $used=@{};$allReady=$true
                    foreach($profile in $profiles){
                        $port=[int]$profile.health_port
                        $listener=@(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
                        if($listener.Count -ne 1 -or $used.ContainsKey([string]$listener[0].OwningProcess) -or
                            @($v|Where-Object {$_.ProcessId -eq $listener[0].OwningProcess}).Count -ne 1){$allReady=$false;break}
                        $used[[string]$listener[0].OwningProcess]=$true
                        $health=Invoke-WebRequest -Uri "http://127.0.0.1:$port/readyz" -NoProxy -TimeoutSec 3
                        if($health.StatusCode -ne 200 -or $health.Content.Trim() -cne 'ready'){$allReady=$false;break}
                    }
                    if($allReady){$ready=$true;break}
                }
            }catch{ # A readiness failure is never acceptance.
            }
            Start-Sleep -Milliseconds 500
        }while($clock.Elapsed.TotalSeconds -lt 30)
        if(-not $ready){$after=Read-InstalledDoctor}
    }
    if($Action -eq 'forget'){
        if($after.store.needsReconciliation -ne 0 -or $legacyDeleted -ne 17){
            throw 'UPDATE_LEGACY_STORE_READBACK_FAILED'
        }
        $stage='legacy_cleared'
        Write-OperatorStage 'COMPLETED'
        [pscustomobject]@{status='COMPLETED';commit=$current.commit;
            operation_action='FORGET_LEGACY';deleted_count=17;remaining_count=0;
            startup_ready=$startupState.startup_ready;tun=$after.tun;
            local_ready=$ready}|ConvertTo-Json -Compress
        return
    }
    $trialStatus=if($ready){'TRIAL_LOCAL_READY'}elseif($needsInternet -and $after.tun -ne 'READY'){'TRIAL_WAITING_FOR_TUN'}else{'TRIAL_NOT_READY'}
    $stage=$trialStatus.ToLowerInvariant()
    Write-OperatorStage 'COMPLETED'
    [pscustomobject]@{status=$trialStatus;commit=$current.commit;tun=$after.tun;local_ready=$ready;
        startup_ready=$startupState.startup_ready;remote_accepted=$false;
        closed_local_clients=$closedClients;closed_blocking_launchers=$closedLaunchers;
        cancelled_queued=$cancelledQueued;cancel_requested=$cancelRequested;
        needs_reconciliation=$after.store.needsReconciliation;
        next_action='verify all ten MCP tools externally, then use powershell_update ACCEPT with confirmed exact commit'}|ConvertTo-Json -Compress
}catch{
    $reason=if($_.Exception.Message -match '^UPDATE_[A-Z0-9_]+$'){$_.Exception.Message}else{$_.Exception.GetType().Name}
    # Restore transport only when no maintenance/swap was attempted. Once
    # offline maintenance begins the installer journals are the source of truth;
    # do not auto-accept, erase history or guess a rollback after interruption.
    if($drainTool -and -not $maintenance){
        try{$null=Invoke-UpdateDrain $drainTool 'resume'}
        catch{Write-Warning 'UPDATE_PRE_SWAP_DRAIN_RELEASE_FAILED'}
    }
    if($Action -eq 'forget' -and $maintenance -and $installed -and $before.task -eq 'Running'){
        # No file swap occurred; restarting the verified owner is safe even
        # when cleanup outcome needs independent readback. Never retry delete.
        try{$null=& $startup -Action Start -ExpectedNativeSha256 $installed.files.'native/WindowsAdminMCP.exe'}
        catch{Write-Warning 'UPDATE_LEGACY_RESTART_FAILED'}
    }
    if($stopping -and -not $maintenance -and $stage -in @('drain','maintenance') -and $before.task -eq 'Running'){
        try{$null=& $startup -Action Start -ExpectedNativeSha256 $installed.files.'native/WindowsAdminMCP.exe'}catch{Write-Warning 'UPDATE_PRE_SWAP_RESTART_FAILED'}
    }
    try{Write-OperatorStage 'FAILED' $reason}catch{Write-Warning 'UPDATE_OPERATOR_RECEIPT_WRITE_FAILED'}
    Write-Error ("UPDATE_FAILED stage="+$stage+" reason="+$_.Exception.Message) -ErrorAction Continue
    throw
}finally{
    if($download -and (Test-Path -LiteralPath $download)){Remove-Item -LiteralPath $download -Recurse -Force}
}
