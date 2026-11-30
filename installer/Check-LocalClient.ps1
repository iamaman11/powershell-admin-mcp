# Probe a fresh local MCP frontend and optionally recover a durable job's identity.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Executable, [string]$OperationKey)
$ErrorActionPreference='Stop'
$protocol='2025-06-18'
$stage='START'
$start=[Diagnostics.ProcessStartInfo]::new($Executable)
$start.ArgumentList.Add('stdio')
$start.UseShellExecute=$false
$start.CreateNoWindow=$true
$start.RedirectStandardInput=$true
$start.RedirectStandardOutput=$true
$start.RedirectStandardError=$true
$start.StandardInputEncoding=[Text.UTF8Encoding]::new($false)
$start.StandardOutputEncoding=[Text.UTF8Encoding]::new($false)
$child=$null

function Send-Message($message){
    $child.StandardInput.WriteLine(($message | ConvertTo-Json -Compress -Depth 8))
    $child.StandardInput.Flush()
}
function Invoke-Rpc([int]$id,[string]$method,$arguments){
    Send-Message @{jsonrpc='2.0';id=$id;method=$method;params=$arguments}
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($clock.ElapsedMilliseconds -lt 15000){
        $remaining=[TimeSpan]::FromMilliseconds([Math]::Max(1,15000-$clock.ElapsedMilliseconds))
        $line=$child.StandardOutput.ReadLineAsync().WaitAsync($remaining).GetAwaiter().GetResult()
        if($null -eq $line){throw 'FRONTEND_CLOSED'}
        $reply=$line | ConvertFrom-Json -AsHashtable
        if($reply.jsonrpc -cne '2.0'){throw 'INVALID_RESPONSE'}
        if(!$reply.Contains('id') -and $reply['method']){continue}
        if($reply.Contains('error')){throw "RPC_ERROR $($reply.error.code)"}
        if($reply['id'] -ne $id -or !$reply.Contains('result')){throw 'UNEXPECTED_RESPONSE'}
        return $reply.result
    }
    throw 'RESPONSE_TIMEOUT'
}
try{
    $child=[Diagnostics.Process]::Start($start)
    $child.BeginErrorReadLine()
    $stage='INITIALIZE'
    $init=Invoke-Rpc 1 'initialize' @{protocolVersion=$protocol;capabilities=@{};clientInfo=@{name='local-operator';version='1'}}
    if($init.protocolVersion -cne $protocol){throw 'PROTOCOL_MISMATCH'}
    Send-Message @{jsonrpc='2.0';method='notifications/initialized'}
    $stage='TOOLS_LIST'
    $catalog=Invoke-Rpc 2 'tools/list' @{}
    if('powershell_status' -cnotin $catalog.tools.name){throw 'STATUS_TOOL_MISSING'}
    $stage='SERVICE_STATUS'
    $response=Invoke-Rpc 3 'tools/call' @{name='powershell_status';arguments=@{}}
    $service=$response.structuredContent
    if($response['isError'] -or $service.status -cne 'OK'){throw "SERVICE_CHECK_FAILED $($service.status)"}
    $report=[ordered]@{scope='FRESH_LOCAL_STDIO';service_status=$service.status;tool_count=$catalog.tools.Count
        execution_context=$service.command_context;user_worker_ready=$service.user_context_available}
    if($OperationKey){
        $stage='JOB_STATUS'
        $response=Invoke-Rpc 4 'tools/call' @{name='powershell_job';arguments=@{action='status';operation_key=$OperationKey}}
        $lookup=$response.structuredContent
        if($lookup.status -cnotin @('OK','NOT_FOUND','HISTORY_PRUNED')){throw "JOB_LOOKUP_FAILED $($lookup.status)"}
        if($lookup.status -ceq 'OK' -and (!$lookup.job.job_id -or !$lookup.job.state)){throw 'JOB_DETAILS_MISSING'}
        $report.job_lookup=$lookup.status
        $report.job_id=if($lookup['job']){$lookup.job.job_id}
        $report.job_state=if($lookup['job']){$lookup.job.state}
    }
    [pscustomobject]$report | ConvertTo-Json -Compress
}catch{
    throw "LOCAL_CLIENT_CHECK_FAILED [$stage] $($_.Exception.Message)"
}finally{
    if($child){
        try{
            $child.StandardInput.Close()
            if(!$child.WaitForExit(2000)){$child.Kill();$child.WaitForExit(2000) | Out-Null}
        }finally{$child.Dispose()}
    }
}
