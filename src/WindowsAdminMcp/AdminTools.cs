using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using ModelContextProtocol.Server;
using ModelContextProtocol.Protocol;

[McpServerToolType]
public sealed class AdminTools
{
    internal static async Task<AdminResponse> Call(AdminRequest request,CancellationToken ct,bool includeTrace=false)
    {
        string correlation=Guid.NewGuid().ToString("N");
        var started=DateTimeOffset.UtcNow;
        var clock=Stopwatch.StartNew();
        long? scm=null,ipc=null;
        long ipcStarted=0;
        bool sent=false;
        double? scmPrecise=null,ipcPrecise=null,encodedMs=null,decodedMs=null;
        int? requestBytes=null,responseBytes=null;
        PipeWire.PipePhases? phases=null;
        ServiceTrace? servicePhases=null;
        TransportTrace? Trace()
        {
            if(!includeTrace)return null;
            double? unattributed=scmPrecise is not null && ipcPrecise is not null &&
                encodedMs is not null && decodedMs is not null
                ?Math.Round(Math.Max(0,clock.Elapsed.TotalMilliseconds-
                    (scmPrecise.Value+ipcPrecise.Value+encodedMs.Value+decodedMs.Value)),3):null;
            return new(1,correlation,TransportTimingSource.MONOTONIC_PROCESS_LOCAL,
                requestBytes,responseBytes,encodedMs,phases?.ConnectMs,phases?.WriteMs,
                phases?.ReadMs,decodedMs,servicePhases?.ReadMs,servicePhases?.DecodeMs,
                servicePhases?.AuthMs,servicePhases?.DispatchMs,unattributed);
        }
        ToolTiming Timing(AdminResponse? response=null) => (response?.Job?.Timing??new ToolTiming()) with
        {
            StartedUtc=started,ToolMs=clock.ElapsedMilliseconds,ScmMs=scm,
            IpcMs=ipc??(sent?clock.ElapsedMilliseconds-ipcStarted:null),
            ServiceMs=response?.ServiceElapsedMs,IpcCalls=sent?1:0,Transport=Trace()
        };
        AdminResponse Fail(StatusCode code,int? native=null)
        {
            if(sent && request.Action==JobAction.submit) code=StatusCode.ADMISSION_UNCONFIRMED;
            var timing=Timing();
            return new(code,correlation,new AdminStatus(code,correlation,NativeError:native,Timing:timing),
                new JobReply(code,correlation,OperationKey:request.Key,NativeError:native,Timing:timing));
        }
        try
        {
            uint pid=ServiceIdentity.RunningProcessId();
            scm=clock.ElapsedMilliseconds;
            scmPrecise=clock.Elapsed.TotalMilliseconds;
            long encodeStarted=includeTrace?Stopwatch.GetTimestamp():0;
            string payload=JsonSerializer.Serialize(request with {TraceId=correlation,
                TraceTiming=includeTrace},PipeWire.Json);
            if(includeTrace)
            {
                encodedMs=Math.Round(Stopwatch.GetElapsedTime(encodeStarted).TotalMilliseconds,3);
                requestBytes=Encoding.UTF8.GetByteCount(payload);
            }
            ipcStarted=clock.ElapsedMilliseconds;sent=true;
            double ipcStartedPrecise=clock.Elapsed.TotalMilliseconds;
            Action<PipeWire.PipePhases>? observe=includeTrace?value=>phases=value:null;
            string raw=await PipeWire.RoundTripAsync(ServiceIdentity.Pipe,payload,pid,ct,
                request.Operation is AdminOperation.File or AdminOperation.FileWrite or AdminOperation.FileManage ?35:5,observe);
            ipc=clock.ElapsedMilliseconds-ipcStarted;
            ipcPrecise=clock.Elapsed.TotalMilliseconds-ipcStartedPrecise;
            if(includeTrace)responseBytes=Encoding.UTF8.GetByteCount(raw);
            long decodeStarted=includeTrace?Stopwatch.GetTimestamp():0;
            var reply=JsonSerializer.Deserialize<AdminResponse>(raw,PipeWire.Json);
            if(includeTrace)
            {
                decodedMs=Math.Round(Stopwatch.GetElapsedTime(decodeStarted).TotalMilliseconds,3);
                servicePhases=reply?.ServiceTrace;
            }
            if(reply is null || reply.Correlation!=correlation ||
                (reply.Info?.Status==StatusCode.OK && reply.Info.ServicePid!=pid))
                return Fail(StatusCode.IPC_PROTOCOL_ERROR);
            var timing=Timing(reply);
            return reply with {Info=reply.Info is {} info?info with {Timing=timing}:null,
                Job=reply.Job is {} job?job with {Timing=timing}:null};
        }
        catch(Win32Exception e){return Fail(e.NativeErrorCode==5?StatusCode.ACCESS_DENIED:StatusCode.SERVICE_UNAVAILABLE,e.NativeErrorCode);}
        catch(UnauthorizedAccessException){return Fail(StatusCode.ACCESS_DENIED);}
        catch(OperationCanceledException) when(!ct.IsCancellationRequested){return Fail(StatusCode.IPC_TIMEOUT);}
        catch(JsonException){return Fail(StatusCode.IPC_PROTOCOL_ERROR);}
        catch(DecoderFallbackException){return Fail(StatusCode.IPC_PROTOCOL_ERROR);}
        catch(IOException e){return Fail(StatusCode.IPC_FAILED,e.HResult);}
    }

    private static CommandContext DefaultContext()
    {
        using var identity=WindowsIdentity.GetCurrent();
        return identity.IsSystem?CommandContext.SYSTEM:CommandContext.USER;
    }

    internal static Task<AdminResponse> Diagnostics(CancellationToken ct) => Call(new(AdminOperation.Diagnostics),ct);

    [McpServerTool(Name="powershell_status",UseStructuredContent=true),
        Description("Service identity; optional typed read-only doctor diagnostics.")]
    public static async Task<AdminStatus> Status(bool include_diagnostics=false,bool include_trace=false,
        bool include_tunnel_metrics=false,
        CancellationToken cancellationToken=default)
    {
        var reply=await Call(new(AdminOperation.Status),cancellationToken,include_trace);
        var status=reply.Info??new(reply.Code,reply.Correlation);
        using var identity=WindowsIdentity.GetCurrent();
        using var process=Process.GetCurrentProcess();
        var frontend=new FrontendContext(process.Id,identity.Name,identity.User?.Value,process.SessionId,
            new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator));
        // The service owns queue/identity checks. A user frontend is not proof
        // that a matching user-side runner is currently available.
        var result=status with {Frontend=frontend,ExecutionContext=status.Status!=StatusCode.OK?CommandContext.UNCONFIRMED:
            identity.IsSystem?CommandContext.SYSTEM:
            status.UserContextAvailable==true?CommandContext.USER:CommandContext.UNCONFIRMED};
        if(result.Status!=StatusCode.OK)return result;
        if(include_tunnel_metrics)
            result=result with {TunnelMetrics=await TunnelMetrics.ObserveAsync(cancellationToken)};
        if(include_diagnostics)
            result=result with {Diagnostics=DoctorSnapshot.FromReport(await Doctor.ObserveAsync())};
        return result;
    }

    [McpServerTool(Name="powershell_job",UseStructuredContent=true),
        Description("Durable PS jobs; no replay. submit: operation_key and exactly one of command/steps; status/logs/cancel/resume/reconcile: exactly one of job_id/operation_key; list/prune: neither.")]
    public static async Task<JobReply> Job(JobAction action,
        [Description("Required for submit; stable idempotency key, 1..100 characters.")] [StringLength(100,MinimumLength=1)] string? operation_key=null,
        [StringLength(64,MinimumLength=1)] string? job_id=null,
        [Description("submit only; mutually exclusive with steps, 1..64000 characters.")] [StringLength(JobLimits.MaxCommandChars,MinimumLength=1)] string? command=null,
        [Range(1,JobLimits.MaxTimeoutSeconds)] int timeout_seconds=30,
        [StringLength(1024)] string? working_directory=null,
        [Description("submit only; mutually exclusive with command. 1..32 steps, 200000 characters and 250000 UTF-8 bytes total.")] [MaxLength(JobLimits.MaxSteps)] JobStep[]? steps=null,
        [Description("Logs: 1-based step.")] [Range(1,JobLimits.MaxSteps)] int? step_index=null,
        [Range(1,JobLimits.MaxSteps)] int? expected_completed_steps=null,
        JobState? state_filter=null,[Range(1,100)] int? page_size=null,[Range(1,long.MaxValue)] long? before_seq=null,
        ReconciliationDecision? decision=null,[StringLength(4000,MinimumLength=1)] string? evidence=null,
        [Range(0,JobCoordinator.RetentionDays)] int? retain_days=null,
        [Description("USER default; SYSTEM explicit.")] CommandContext? execution_context=null,
        [Description("Logs require authorization.")] bool include_interrupted_command=false,
        [Description("Serialize jobs; * exclusive.")] [StringLength(128,MinimumLength=1)] string? resource_key=null,
        bool include_trace=false,
        [Description("logs only: stdout character offset, from 0.")] [Range(0,PowerShellRunner.OutputLimit)] int? stdout_offset=null,
        [Description("logs only: stderr character offset, from 0.")] [Range(0,PowerShellRunner.OutputLimit)] int? stderr_offset=null,
        [Description("logs only: characters per stream, 1..16000; default 16000.")] [Range(1,PowerShellRunner.OutputPageChars)] int? output_page_chars=null,
        CancellationToken cancellationToken=default)
    {
        var reply=await Call(new(AdminOperation.Job,action,operation_key,job_id,command,timeout_seconds,working_directory,steps,step_index,expected_completed_steps,state_filter,page_size,before_seq,decision,evidence,retain_days,
            execution_context??(action==JobAction.submit?DefaultContext():null),IncludeInterruptedCommand:include_interrupted_command,ResourceKey:resource_key,
            StdoutOffset:stdout_offset,StderrOffset:stderr_offset,OutputPageChars:output_page_chars),cancellationToken,include_trace);
        return reply.Job??new(reply.Code,reply.Correlation,OperationKey:operation_key);
    }

    [McpServerTool(Name="powershell_screenshot",UseStructuredContent=true,OutputSchemaType=typeof(CaptureDescriptor)),
        Description("Desktop PNG capture.")]
    public static async Task<CallToolResult> Screenshot(int monitor=0,int x=0,int y=0,int? width=null,int? height=null,
        int max_width=1280,CancellationToken cancellationToken=default)
    {
        string correlation=Guid.NewGuid().ToString("N");
        var clock=Stopwatch.StartNew();
        var started=DateTimeOffset.UtcNow;
        if(!DesktopCapture.ValidArguments(monitor,x,y,width,height,max_width))
            return DesktopCapture.Error(CaptureCode.INVALID_ARGUMENT,correlation,timing:new(StartedUtc:started,ToolMs:clock.ElapsedMilliseconds));
        var status=await Status(cancellationToken: cancellationToken);
        if(status.Status!=StatusCode.OK)
            return DesktopCapture.Error(CaptureCode.SERVICE_CHECK_FAILED,correlation,status.Status,
                timing:(status.Timing??new()) with {StartedUtc=started,ToolMs=clock.ElapsedMilliseconds},serviceCorrelation:status.CorrelationId);
        cancellationToken.ThrowIfCancellationRequested();
        return DesktopCapture.Capture(monitor,x,y,width,height,max_width,correlation,
            (status.Timing??new()) with {StartedUtc=started,ToolMs=clock.ElapsedMilliseconds},status.CorrelationId);
    }

    internal static TimeSpan ExecWaitBudget(int executionSeconds) => TimeSpan.FromSeconds(Math.Min(executionSeconds + 5, 90));

    [McpServerTool(Name="powershell_exec",UseStructuredContent=true),
        Description("PS step; USER default; poll PENDING.")]
    public static async Task<ExecutionResult> Exec([StringLength(JobLimits.MaxCommandChars,MinimumLength=1)] string command,
        [Range(1,JobLimits.MaxTimeoutSeconds)] int timeout_seconds=30,
        string? working_directory=null,string? operation_key=null,CommandContext? execution_context=null,string? resource_key=null,CancellationToken cancellationToken=default)
    {
        var clock=Stopwatch.StartNew();
        var started=DateTimeOffset.UtcNow;
        long scmMs=0,ipcMs=0,serviceMs=0,storeMs=0,storeWaitMs=0;
        int ipcCalls=0;
        void Observe(ToolTiming? timing)
        {
            if(timing is null)return;
            scmMs+=timing.ScmMs??0;ipcMs+=timing.IpcMs??0;serviceMs+=timing.ServiceMs??0;
            storeMs+=timing.StoreMs??0;storeWaitMs+=timing.StoreWaitMs??0;ipcCalls+=timing.IpcCalls??0;
        }
        ExecutionResult Finish(ExecutionResult result)=>result with
        {Timing=new(started,clock.ElapsedMilliseconds,scmMs,ipcMs,serviceMs,storeWaitMs,storeMs,IpcCalls:ipcCalls)};
        string hash=Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(command))).ToLowerInvariant();
        operation_key??=Guid.NewGuid().ToString("N");
        if(timeout_seconds is <1 or >JobLimits.MaxTimeoutSeconds)
            return Finish(new(ExecutionState.INVALID_ARGUMENT,hash,clock.ElapsedMilliseconds,OperationKey:operation_key));
        var admitted=await Job(JobAction.submit,operation_key,command:command,timeout_seconds:timeout_seconds,
            working_directory:working_directory,execution_context:execution_context,resource_key:resource_key,cancellationToken:cancellationToken);
        Observe(admitted.Timing);
        if(admitted.Status!=StatusCode.OK || admitted.Job is null)
        {
            var error=Enum.TryParse<ExecutionState>(admitted.Status.ToString(),out var parsed)?parsed:ExecutionState.IPC_PROTOCOL_ERROR;
            return Finish(new(error,hash,clock.ElapsedMilliseconds,Stage:"ADMISSION",NativeError:admitted.NativeError,
                OperationKey:operation_key,CorrelationId:admitted.CorrelationId));
        }
        var job=admitted.Job;
        ExecutionResult Pending(string stage,string correlation) => Finish(new(ExecutionState.PENDING,hash,clock.ElapsedMilliseconds,
            Stage:stage,JobId:job.JobId,OperationKey:operation_key,CorrelationId:correlation));
        var remaining=ExecWaitBudget(timeout_seconds)-clock.Elapsed;
        if(remaining<=TimeSpan.Zero)return Pending("SYNCHRONOUS_WAIT_LIMIT",admitted.CorrelationId);
        using var waitDeadline=CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        waitDeadline.CancelAfter(remaining);
        try
        {
            while(true)
            {
                var read=await Job(JobAction.logs,job_id:job.JobId,cancellationToken:waitDeadline.Token);
                Observe(read.Timing);
                if(read.Status==StatusCode.HISTORY_PRUNED)
                    return Finish(new(ExecutionState.HISTORY_PRUNED,hash,clock.ElapsedMilliseconds,Stage:"HISTORY_PRUNED",
                        JobId:job.JobId,OperationKey:operation_key,CorrelationId:read.CorrelationId));
                if(read.Status==StatusCode.OK && read.Job is {} current)
                {
                    if(current.Execution is {} result) return Finish(result with {JobId=job.JobId,OperationKey=operation_key,
                        CorrelationId=read.CorrelationId});
                    if(current.State is JobState.CANCELLED or JobState.NEEDS_RECONCILIATION or JobState.RECONCILED or JobState.FAILED)
                        return Finish(new(current.State==JobState.CANCELLED?ExecutionState.CANCELLED:
                            current.State==JobState.RECONCILED?ExecutionState.RECONCILED:ExecutionState.NEEDS_RECONCILIATION,
                            hash,clock.ElapsedMilliseconds,JobId:job.JobId,OperationKey:operation_key,CorrelationId:read.CorrelationId));
                }
                else return Pending(read.Status.ToString(),read.CorrelationId);
                await Task.Delay(500,waitDeadline.Token);
            }
        }
        catch(OperationCanceledException) when(waitDeadline.IsCancellationRequested && !cancellationToken.IsCancellationRequested)
        {
            return Pending("SYNCHRONOUS_WAIT_LIMIT",admitted.CorrelationId);
        }
    }
}
