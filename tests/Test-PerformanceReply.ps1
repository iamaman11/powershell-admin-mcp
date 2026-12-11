# The first reader has no reply while the second receives its matching response.
$ErrorActionPreference='Stop'
if (-not ('PerformanceReader' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'PerformanceReader.cs') -ReferencedAssemblies System.Text.Json,System.Memory,System.Collections,System.Threading,System.Threading.Thread
}
$servers=@()
$clients=@()
$readers=@()
try{
    foreach($index in 0,1){
        $name='wmcp-perf-'+[guid]::NewGuid().ToString('N')
        $server=[IO.Pipes.NamedPipeServerStream]::new($name,[IO.Pipes.PipeDirection]::In)
        $servers+=$server
        $client=[IO.Pipes.NamedPipeClientStream]::new('.',$name,[IO.Pipes.PipeDirection]::Out)
        $clients+=$client
        $client.Connect(3000)
        $server.WaitForConnection()
        $readers+=[PerformanceReader]::new([IO.StreamReader]::new($server))
    }
    $slow=$readers[0].Expect(8)
    $fast=$readers[1].Expect(8)
    $lines=[Text.Encoding]::UTF8.GetBytes((@('{"method":"notification"}','{"id":7}','{"id":8}','') -join [Environment]::NewLine))
    $clients[1].Write($lines)
    $clients[1].Flush()
    $fast.WaitAsync([TimeSpan]::FromSeconds(3)).GetAwaiter().GetResult() | Out-Null
    if($slow.IsCompleted){throw 'EARLY_REPLY_BEFORE_WRITE'}
    Start-Sleep -Milliseconds 200
    $clients[0].Write($lines)
    $clients[0].Flush()
    $last=$slow.GetAwaiter().GetResult()
    $first=$fast.GetAwaiter().GetResult()
    if($first.Line -cne '{"id":8}' -or $last.ElapsedMilliseconds-$first.ElapsedMilliseconds -lt 150){
        throw 'PER_CLIENT_ARRIVAL_NOT_PRESERVED'
    }
    Write-Host 'PASS performance.independent_matching_reply_times'
}finally{
    foreach($client in $clients){$client.Dispose()}
    foreach($server in $servers){$server.Dispose()}
}
