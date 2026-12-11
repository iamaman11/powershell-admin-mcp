# Hold the first reply until the second reader has received its matching ID.
$ErrorActionPreference='Stop'
if (-not ('PerformanceReply' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'PerformanceReply.cs') -ReferencedAssemblies System.Text.Json,System.Memory
}
$name='wmcp-perf-'+[guid]::NewGuid().ToString('N')
$server=[IO.Pipes.NamedPipeServerStream]::new($name,[IO.Pipes.PipeDirection]::In,1,
    [IO.Pipes.PipeTransmissionMode]::Byte,[IO.Pipes.PipeOptions]::Asynchronous)
$client=[IO.Pipes.NamedPipeClientStream]::new('.',$name,[IO.Pipes.PipeDirection]::Out)
$payload=[Text.Encoding]::UTF8.GetBytes((@('{"method":"notification"}','{"id":7}','{"id":8}') -join [Environment]::NewLine))
$fastReader=[IO.StreamReader]::new([IO.MemoryStream]::new($payload))
try{
    $connected=$server.WaitForConnectionAsync()
    $client.Connect(3000)
    $connected.GetAwaiter().GetResult()
    $slowReader=[IO.StreamReader]::new($server)
    $started=[Diagnostics.Stopwatch]::GetTimestamp()
    $slow=[PerformanceReply]::ReadAsync($slowReader,8,$started)
    $fast=[PerformanceReply]::ReadAsync($fastReader,8,$started)
    $fast.WaitAsync([TimeSpan]::FromSeconds(3)).GetAwaiter().GetResult() | Out-Null
    if($slow.IsCompleted){throw 'EARLY_REPLY_BEFORE_WRITE'}
    Start-Sleep -Milliseconds 200
    $line=[Text.Encoding]::UTF8.GetBytes('{"id":8}'+[Environment]::NewLine)
    $client.Write($line,0,$line.Length)
    $client.Flush()
    $last=$slow.GetAwaiter().GetResult()
    $first=$fast.GetAwaiter().GetResult()
    if($first.Line -cne '{"id":8}' -or $last.ElapsedMilliseconds-$first.ElapsedMilliseconds -lt 150){
        throw 'PER_CLIENT_ARRIVAL_NOT_PRESERVED'
    }
    Write-Host 'PASS performance.independent_matching_reply_times'
}finally{
    if($slowReader){$slowReader.Dispose()}
    $fastReader.Dispose()
    $client.Dispose()
    $server.Dispose()
}
