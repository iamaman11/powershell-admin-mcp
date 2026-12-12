using System.Security.Principal;
using System.Diagnostics;
using System.Text.Json;

 // Runs within the already-authorized interactive tunnel host. No new process
 // identity, credential access, token duplication or additional network listener.
internal enum WorkerStopSignal { NONE, OPERATOR_CANCELLED, WATCHDOG_EXPIRED, LEASE_LOST, WORKER_STOPPING, IPC_REJECTED }

internal sealed record WorkerTiming(long ClaimRoundTripMs,long DispatchDelayMs,long RunnerPrologueMs,
    int HeartbeatCount,long MaxHeartbeatSchedulingDelayMs,long MaxHeartbeatIpcMs,long LastConfirmedAgeMs,
    long RunnerObservedMs,long UploadMs,long CompletionMs);
internal sealed record WorkerObservation(WorkerStopSignal Signal,int TransientFailures,StatusCode? LastFailure,
    string? Correlation,WorkerTiming? Timing=null);

internal static class UserWorker
{
    private const int WatchdogMs=12000;
    private static readonly TimeSpan PulseInterval=TimeSpan.FromMilliseconds(1500);

    internal static async Task RunAsync(CancellationToken stop)
    {
        using var identity=WindowsIdentity.GetCurrent();
        using var process=Process.GetCurrentProcess();
        if(identity.IsSystem || process.SessionId==0 || !Environment.UserInteractive ||
            !new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator))return;
        using var lifetime=CancellationTokenSource.CreateLinkedTokenSource(stop);
        var running=new HashSet<Task>();
        try
        {
            while(!stop.IsCancellationRequested)
            {
                foreach(var done in running.Where(x=>x.IsCompleted).ToArray())
                {
                    running.Remove(done);
                    await done;
                }
                long sent=Environment.TickCount64;
                var reply=await Request(new(WorkerAction.poll),stop);
                long received=Environment.TickCount64;
                if(reply.Code==StatusCode.OK && reply.Worker?.Work is {} work)
                    running.Add(Task.Run(()=>RunIsolatedAsync(
                        ()=>ExecuteAsync(work,sent,Request,PowerShellRunner.RunAsync,lifetime.Token,PulseInterval,ReadCompletion,observation=>Report(work,"USER_WORKER_OBSERVATION",observation:observation),received),
                        e=>Report(work,"USER_JOB_FAULT",error:e))));
                else
                    await Task.Delay(500,stop);
            }
        }
        catch(OperationCanceledException) when(stop.IsCancellationRequested){}
        finally
        {
            await lifetime.CancelAsync();
            try { await Task.WhenAll(running); }
            catch(OperationCanceledException) when(lifetime.IsCancellationRequested){}
        }
    }

    // Contain a single job's failure; the coordinator still owns its durable
    // outcome and will reconcile any lease for which no result was committed.
    internal static async Task RunIsolatedAsync(Func<Task> execute,Action<Exception> report)
    {
        try { await execute(); }
        catch(Exception e) when(e is not OutOfMemoryException)
        { report(e); }
    }

    private static Task<AdminResponse> Request(WorkerRequest request,CancellationToken token)=>
        AdminTools.Call(new(AdminOperation.UserWorker,Worker:request),token);

    private static void Report(UserWork work,string code,AdminResponse? reply=null,Exception? error=null,WorkerObservation? observation=null)
    {
        // No command, output, exception message or credential in Event Log.
        try
        {
            var timing=observation?.Timing;
            string phases=timing is null?"":
                $" claim_round_trip_ms={timing.ClaimRoundTripMs} dispatch_delay_ms={timing.DispatchDelayMs} runner_prologue_ms={timing.RunnerPrologueMs} heartbeat_count={timing.HeartbeatCount} heartbeat_schedule_delay_max_ms={timing.MaxHeartbeatSchedulingDelayMs} heartbeat_ipc_max_ms={timing.MaxHeartbeatIpcMs} last_confirmed_age_ms={timing.LastConfirmedAgeMs} runner_observed_ms={timing.RunnerObservedMs} upload_ms={timing.UploadMs} completion_ms={timing.CompletionMs}";
            EventLog.WriteEntry("WindowsAdminMCP",
                $"{code} job_id={work.JobId} step={work.Step} worker_pid={Environment.ProcessId} status={reply?.Code??observation?.LastFailure} correlation_id={reply?.Correlation??observation?.Correlation} signal={observation?.Signal} transient_failures={observation?.TransientFailures} error_type={error?.GetType().Name} hresult={error?.HResult}{phases}",
                EventLogEntryType.Warning);
        }
        catch(Exception e) when(e is System.Security.SecurityException or System.ComponentModel.Win32Exception or
            InvalidOperationException or UnauthorizedAccessException or ArgumentException) { }
    }

    internal static bool IsTransient(StatusCode code)=>code is
        StatusCode.IPC_TIMEOUT or StatusCode.IPC_FAILED or StatusCode.STORE_UNAVAILABLE;

    internal static long RemainingAuthorityMs(long requestSent,long now)=>
        Math.Max(0,WatchdogMs-(now-requestSent));

    internal static async Task ExecuteAsync(UserWork work,long claimSent,
        Func<WorkerRequest,CancellationToken,Task<AdminResponse>> request,
        Func<string,int,string?,CancellationToken,Task<ExecutionResult>> run,
        CancellationToken stop,TimeSpan pulseInterval,
        Func<UserWork,CancellationToken,Task<ExecutionResult?>>? readback=null,
        Action<WorkerObservation>? observe=null,long? claimReceived=null)
    {
        long entered=Environment.TickCount64;
        long claimArrival=claimReceived??entered;
        int heartbeatCount=0;
        long maxScheduleDelay=0,maxHeartbeatIpc=0;
        long pulseMs=(long)Math.Ceiling(pulseInterval.TotalMilliseconds);
        using var cancel=new CancellationTokenSource();
        using var watchdog=new CancellationTokenSource();
        int observedSignal=0;
        int transientFailures=0;
        StatusCode? lastFailure=null;
        string? failureCorrelation=null;
        long confirmedAt=claimSent;
        void Signal(WorkerStopSignal signal)
        {
            Interlocked.CompareExchange(ref observedSignal,(int)signal,0);
            cancel.Cancel();
        }
        using var watchdogRegistration=watchdog.Token.Register(()=>Signal(WorkerStopSignal.WATCHDOG_EXPIRED));
        using var stopRegistration=stop.Register(()=>Signal(WorkerStopSignal.WORKER_STOPPING));
        void Renew(long requestSent)
        {
            long remaining=RemainingAuthorityMs(requestSent,Environment.TickCount64);
            if(remaining==0)Signal(WorkerStopSignal.WATCHDOG_EXPIRED);
            else if(!cancel.IsCancellationRequested)
            {
                confirmedAt=requestSent;
                watchdog.CancelAfter(TimeSpan.FromMilliseconds(remaining));
            }
        }
        // Start the conservative local authority window at request dispatch,
        // not response arrival. A delayed acknowledgement cannot create extra authority.
        Renew(claimSent);
        string cwd=work.Cwd.Length==0?Environment.GetFolderPath(Environment.SpecialFolder.UserProfile):work.Cwd;
        long runnerStarted=Environment.TickCount64;
        var running=run(work.Command,work.TimeoutSeconds,cwd,cancel.Token);
        long runnerPrologue=Environment.TickCount64-runnerStarted;
        try
        {
            while(!running.IsCompleted && !cancel.IsCancellationRequested)
            {
                long waitStarted=Environment.TickCount64;
                await Task.WhenAny(running,Task.Delay(pulseInterval,stop));
                if(running.IsCompleted || cancel.IsCancellationRequested)break;
                stop.ThrowIfCancellationRequested();
                long sent=Environment.TickCount64;
                maxScheduleDelay=Math.Max(maxScheduleDelay,Math.Max(0,sent-waitStarted-pulseMs));
                if(RemainingAuthorityMs(confirmedAt,sent)==0)
                {
                    Signal(WorkerStopSignal.WATCHDOG_EXPIRED);
                    break;
                }
                heartbeatCount++;
                var pulse=await request(new(WorkerAction.heartbeat,work.LeaseId),stop);
                maxHeartbeatIpc=Math.Max(maxHeartbeatIpc,Environment.TickCount64-sent);
                // Do not revive a cancelled or expired local authority window.
                if(RemainingAuthorityMs(confirmedAt,Environment.TickCount64)==0)
                    Signal(WorkerStopSignal.WATCHDOG_EXPIRED);
                if(pulse.Code==StatusCode.OK && pulse.Worker is {Status:StatusCode.OK} confirmed)
                {
                    if(confirmed.CancelRequested)Signal(WorkerStopSignal.OPERATOR_CANCELLED);
                    else if(!cancel.IsCancellationRequested)Renew(sent);
                }
                else
                {
                    lastFailure=pulse.Code==StatusCode.OK?StatusCode.IPC_PROTOCOL_ERROR:pulse.Code;
                    failureCorrelation=pulse.Correlation;
                    if(IsTransient(lastFailure.Value))
                        transientFailures++; // bounded by the existing watchdog; no extension
                    else
                        Signal(lastFailure==StatusCode.LEASE_LOST?WorkerStopSignal.LEASE_LOST:WorkerStopSignal.IPC_REJECTED);
                }
            }
            var result=await running;
            // Result metadata remains separate from potentially large output.
            // Only attribute a runner-observed cancellation to a stop signal,
            // never replace a real exit or a separate stream-drain failure.
            watchdog.CancelAfter(Timeout.InfiniteTimeSpan);
            var signal=(WorkerStopSignal)Volatile.Read(ref observedSignal);
            long runnerObserved=Environment.TickCount64;
            long confirmedAge=runnerObserved-confirmedAt;
            if(signal!=WorkerStopSignal.NONE &&
                result.Status is (ExecutionState.CANCELLED_UNKNOWN_EFFECT or ExecutionState.CANCELLED_BEFORE_EXECUTION) &&
                result.Stage is (null or "PROCESS_INTERRUPTED" or "BEFORE_START"))
                result=result with {Stage="USER_"+signal};
            long uploadMs=0,completionMs=0;
            bool deliveryUnconfirmed=false;
            try
            {
                if(!stop.IsCancellationRequested)
                {
                    deliveryUnconfirmed=true;
                    bool upload=result.Stdout.Length>PowerShellRunner.OutputPageChars ||
                        result.Stderr.Length>PowerShellRunner.OutputPageChars;
                    if(upload)
                    {
                        long uploadStarted=Environment.TickCount64;
                        try
                        {
                            await UploadStreamAsync(work,"stdout",result.Stdout,request,stop);
                            await UploadStreamAsync(work,"stderr",result.Stderr,request,stop);
                        }
                        finally {uploadMs=Environment.TickCount64-uploadStarted;}
                    }
                    long completionStarted=Environment.TickCount64;
                    AdminResponse? ack;
                    try {ack=await ConfirmCompletionAsync(work,result,request,readback,stop,upload);}
                    finally {completionMs=Environment.TickCount64-completionStarted;}
                    deliveryUnconfirmed=ack is not null;
                    if(ack is not null)Report(work,"USER_COMPLETION_UNCONFIRMED",ack);
                }
            }
            finally
            {
                // Capture phases only for a failure or a delay exceeding one pulse.
                // Event Log writes occur after delivery, never on the heartbeat path.
                var timing=new WorkerTiming(claimArrival-claimSent,entered-claimArrival,
                    runnerPrologue,heartbeatCount,maxScheduleDelay,maxHeartbeatIpc,confirmedAge,
                    runnerObserved-runnerStarted,uploadMs,completionMs);
                if(signal!=WorkerStopSignal.NONE || lastFailure is not null || deliveryUnconfirmed ||
                    timing.ClaimRoundTripMs>=pulseMs || timing.DispatchDelayMs>=pulseMs ||
                    runnerPrologue>=pulseMs || maxScheduleDelay>=pulseMs || maxHeartbeatIpc>=pulseMs ||
                    uploadMs>=pulseMs || completionMs>=pulseMs)
                    observe?.Invoke(new(signal,transientFailures,lastFailure,failureCorrelation,timing));
            }
        }
        finally
        {
            cancel.Cancel();
            await running;
        }
    }

    private static async Task UploadStreamAsync(UserWork work,string stream,string content,
        Func<WorkerRequest,CancellationToken,Task<AdminResponse>> request,CancellationToken stop)
    {
        for(int offset=0;offset<content.Length;)
        {
            int length=Math.Min(PowerShellRunner.OutputPageChars,content.Length-offset);
            if(offset+length<content.Length && char.IsHighSurrogate(content[offset+length-1]))length--;
            var piece=new WorkerRequest(WorkerAction.chunk,work.LeaseId,Stream:stream,Offset:offset,
                Text:content.Substring(offset,length));
            var ack=await request(piece,stop);
            if(ack.Code!=StatusCode.OK && IsTransient(ack.Code))ack=await request(piece,stop);
            if(ack.Code!=StatusCode.OK || ack.Worker is not {Status:StatusCode.OK})
                throw new InvalidOperationException("USER_OUTPUT_UPLOAD_UNCONFIRMED: "+ack.Code);
            offset+=length;
        }
    }

    // The coordinator has exactly one immutable result per step. Retry the same
    // completion request, never the command. A lost ACK after commit is verified
    // against that exact step and payload through the existing durable logs API.
    internal static async Task<AdminResponse?> ConfirmCompletionAsync(UserWork work,ExecutionResult result,
        Func<WorkerRequest,CancellationToken,Task<AdminResponse>> request,
        Func<UserWork,CancellationToken,Task<ExecutionResult?>>? readback,CancellationToken stop,bool uploadedOutput=false)
    {
        var completion=new WorkerRequest(WorkerAction.complete,work.LeaseId,
            uploadedOutput?result with {Stdout="",Stderr=""}:result,UploadedOutput:uploadedOutput);
        var ack=await request(completion,stop);
        for(int attempt=0;;attempt++)
        {
            if(ack.Code==StatusCode.OK && ack.Worker is {Status:StatusCode.OK})return null;
            if(readback is not null && await readback(work,stop) is {} saved &&
                CompletionMatches(result,saved))return null;
            if(attempt>=1 || !IsTransient(ack.Code))return ack;
            // One bounded retry; the coordinator rejects expired/unknown leases.
            // The process has already stopped, even if confirmation is impossible.
            ack=await request(completion,stop);
        }
    }

    private static async Task<ExecutionResult?> ReadCompletion(UserWork work,CancellationToken stop)
    {
        var response=await AdminTools.Job(JobAction.logs,job_id:work.JobId,step_index:work.Step,cancellationToken:stop);
        if(response.Status!=StatusCode.OK || response.Job is not {} current ||
            current.JobId!=work.JobId || current.ResultStep!=work.Step ||
            current.Execution is not {AuditPersisted:true,ExecutionContext:CommandContext.USER} first)return null;
        var stdout=new System.Text.StringBuilder(first.Stdout);
        var stderr=new System.Text.StringBuilder(first.Stderr);
        int? nextOut=first.StdoutNextOffset,nextErr=first.StderrNextOffset;
        while(nextOut is not null || nextErr is not null)
        {
            response=await AdminTools.Job(JobAction.logs,job_id:work.JobId,step_index:work.Step,
                stdout_offset:nextOut??stdout.Length,stderr_offset:nextErr??stderr.Length,cancellationToken:stop);
            if(response.Status!=StatusCode.OK || response.Job?.Execution is not {} page)return null;
            stdout.Append(page.Stdout);stderr.Append(page.Stderr);
            nextOut=page.StdoutNextOffset;nextErr=page.StderrNextOffset;
        }
        return first with {Stdout=stdout.ToString(),Stderr=stderr.ToString(),
            StdoutTotalChars=null,StderrTotalChars=null,StdoutNextOffset=null,StderrNextOffset=null};
    }

    internal static bool CompletionMatches(ExecutionResult submitted,ExecutionResult saved)
    {
        if(!saved.AuditPersisted || saved.ExecutionContext!=CommandContext.USER)return false;
        // Only remove metadata owned/added by the coordinator. Preserve state,
        // hash, exit code, output, warnings and stage exactly.
        static ExecutionResult Payload(ExecutionResult value)=>value with
        {
            AuditPersisted=false,ExecutionContext=null,ExecutionSid=null,ExecutionSessionId=null,
            QueueWaitMs=null,StepStartedUtc=null,StepFinishedUtc=null,Timing=null
        };
        return string.Equals(JsonSerializer.Serialize(Payload(submitted),PipeWire.Json),
            JsonSerializer.Serialize(Payload(saved),PipeWire.Json),StringComparison.Ordinal);
    }
}
