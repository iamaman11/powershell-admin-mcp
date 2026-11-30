using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Serialization;

[JsonConverter(typeof(JsonStringEnumConverter<ExecutionState>))]
public enum ExecutionState
{
    COMPLETED, COMMAND_ERROR, INVALID_ARGUMENT, POWERSHELL_NOT_FOUND,
    EXECUTION_FAILED, TIMEOUT_BEFORE_EXECUTION, CANCELLED_BEFORE_EXECUTION,
    TIMEOUT_UNKNOWN_EFFECT, CANCELLED_UNKNOWN_EFFECT, OUTPUT_INCOMPLETE,
    PENDING, NEEDS_RECONCILIATION, SERVICE_UNAVAILABLE, ACCESS_DENIED, IPC_TIMEOUT, IPC_PROTOCOL_ERROR,
    IPC_FAILED, NOT_FOUND, CONFLICT, BUSY, STORE_FULL, NOT_CANCELLABLE, ADMISSION_UNCONFIRMED, CANCELLED, RECONCILED, HISTORY_PRUNED, STORE_UNAVAILABLE, USER_CONTEXT_UNAVAILABLE, LEASE_LOST
}

public sealed record ExecutionResult(
    [property:JsonPropertyName("status")] ExecutionState Status,
    [property:JsonPropertyName("command_sha256")] string CommandSha256,
    [property:JsonPropertyName("elapsed_ms")] long ElapsedMs,
    [property:JsonPropertyName("exit_code")] int? ExitCode = null,
    [property:JsonPropertyName("stdout")] string Stdout = "",
    [property:JsonPropertyName("stderr")] string Stderr = "",
    [property:JsonPropertyName("warnings")] string[]? Warnings = null,
    [property:JsonPropertyName("output_truncated")] bool OutputTruncated = false,
    [property:JsonPropertyName("stage")] string? Stage = null,
    [property:JsonPropertyName("native_error")] int? NativeError = null,
    [property:JsonPropertyName("job_id")] string? JobId = null,
    [property:JsonPropertyName("operation_key")] string? OperationKey = null,
    [property:JsonPropertyName("correlation_id")] string? CorrelationId = null,
    // True only when the returned step result is read from, or committed to, the durable store.
    // Admission, pending waits and synthetic replies without a stored result are not execution audit.
    [property:JsonPropertyName("audit_persisted")] bool AuditPersisted = false,
    [property:JsonPropertyName("execution_context")] CommandContext? ExecutionContext = null,
    [property:JsonPropertyName("execution_sid")] string? ExecutionSid = null,
    [property:JsonPropertyName("execution_session_id")] int? ExecutionSessionId = null,
    [property:JsonPropertyName("queue_wait_ms")] long? QueueWaitMs=null,
    [property:JsonPropertyName("step_started_utc")] string? StepStartedUtc=null,
    [property:JsonPropertyName("step_finished_utc")] string? StepFinishedUtc=null,
    [property:JsonPropertyName("timing")] ToolTiming? Timing=null,
    [property:JsonPropertyName("pruned_output")] PrunedOutput? PrunedOutput=null,
    [property:JsonPropertyName("stdout_total_chars"),JsonIgnore(Condition=JsonIgnoreCondition.WhenWritingNull)] int? StdoutTotalChars=null,
    [property:JsonPropertyName("stderr_total_chars"),JsonIgnore(Condition=JsonIgnoreCondition.WhenWritingNull)] int? StderrTotalChars=null,
    [property:JsonPropertyName("stdout_next_offset"),JsonIgnore(Condition=JsonIgnoreCondition.WhenWritingNull)] int? StdoutNextOffset=null,
    [property:JsonPropertyName("stderr_next_offset"),JsonIgnore(Condition=JsonIgnoreCondition.WhenWritingNull)] int? StderrNextOffset=null);

internal static class PowerShellRunner
{
    // The durable result retains at least 1 MiB of each stream. A logs page
    // is separately bounded so neither the local IPC nor MCP output grows unbounded.
    internal const int OutputLimit = 1_048_576;
    internal const int OutputPageChars = 16000;
    internal static string Executable => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
        "PowerShell", "7", "pwsh.exe");

    // Constant command-line argument. Command text itself travels exclusively over stdin.
    private const string Bootstrap = """
        $ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';$WarningPreference='Continue';
        $PSNativeCommandUseErrorActionPreference=$true;$PSStyle.OutputRendering='PlainText';
        [Console]::InputEncoding=[Text.UTF8Encoding]::new($false);[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false);
        $OutputEncoding=[Text.UTF8Encoding]::new($false);$global:LASTEXITCODE=$null;
        try {
          $script:unhandledMcpError=$false;
          $body=[ScriptBlock]::Create([Console]::In.ReadToEnd());
          & $body 2>&1 3>&1 | ForEach-Object {
            if($_ -is [System.Management.Automation.WarningRecord]){[Console]::Error.WriteLine('MCP_WARNING:'+ $_.Message)}
            elseif($_ -is [System.Management.Automation.ErrorRecord]){
              if($_.FullyQualifiedErrorId -eq 'NativeCommandError'){[Console]::Error.WriteLine($_.ToString())}
              else{$script:unhandledMcpError=$true;[Console]::Error.WriteLine($_.ToString())}
            }else{$_}
          };
          if($script:unhandledMcpError){exit 1};
          if($null -ne $global:LASTEXITCODE -and $global:LASTEXITCODE -ne 0){exit $global:LASTEXITCODE};
          exit 0
        }catch{
          [Console]::Error.WriteLine($_.ToString());
          if($null -ne $global:LASTEXITCODE -and $global:LASTEXITCODE -ne 0){exit $global:LASTEXITCODE};
          exit 1
        }
        """;

    internal static async Task<ExecutionResult> RunAsync(string command, int timeoutSeconds, string? cwd, CancellationToken cancel)
    {
        var clock = Stopwatch.StartNew();
        string hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(command))).ToLowerInvariant();
        ExecutionResult Fail(ExecutionState state, string stage, int? code = null)
            => new(state, hash, clock.ElapsedMilliseconds, Stage: stage, NativeError: code);
        cwd ??= Environment.SystemDirectory;
        if (command.Length is < 1 or > JobLimits.MaxCommandChars ||
            timeoutSeconds is < 1 or > JobLimits.MaxTimeoutSeconds ||
            !Path.IsPathFullyQualified(cwd) || !Directory.Exists(cwd))
            return Fail(ExecutionState.INVALID_ARGUMENT, "VALIDATION");
        string executable = Executable;
        if (!File.Exists(executable)) return Fail(ExecutionState.POWERSHELL_NOT_FOUND, "MACHINE_WIDE_PWSH");
        if (cancel.IsCancellationRequested) return Fail(ExecutionState.CANCELLED_BEFORE_EXECUTION, "BEFORE_START");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancel);
        deadline.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));
        string line = "\"" + executable + "\" -NoLogo -NoProfile -NonInteractive -Command \"" +
            Bootstrap.Replace("\r", " ").Replace("\n", " ") + "\"";
        NativeChildProcess child;
        try { child = NativeChildProcess.Start(executable, line, cwd); }
        catch (NativeFailure e) { return Fail(ExecutionState.EXECUTION_FAILED, e.Stage, e.NativeErrorCode); }
        catch (Exception e) when (e is IOException or InvalidOperationException or System.ComponentModel.Win32Exception)
        { return Fail(ExecutionState.EXECUTION_FAILED, "PROCESS_START", e.HResult); }
        using (child)
        {
            var @out = DrainAsync(child.Output);
            var err = DrainAsync(child.Error);
            var sent = SendAsync(child.Input, command);
            ExecutionState? interrupted = null;
            int? exit = null;
            try
            {
                await child.Process.WaitForExitAsync(deadline.Token);
                exit = child.Process.ExitCode;
            }
            catch (OperationCanceledException)
            {
                interrupted = cancel.IsCancellationRequested ? ExecutionState.CANCELLED_UNKNOWN_EFFECT :
                    ExecutionState.TIMEOUT_UNKNOWN_EFFECT;
            }
            finally { child.StopTree(); } // closes inherited endpoints even for orphaned descendants
            try
            {
                await child.Process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(5));
                await Task.WhenAll(@out, err, sent).WaitAsync(TimeSpan.FromSeconds(5));
            }
            catch (Exception e) when (e is TimeoutException or IOException or InvalidOperationException)
            {
                return Fail(interrupted ?? ExecutionState.OUTPUT_INCOMPLETE, "PROCESS_OR_STREAM_DRAIN", e.HResult);
            }
            var output = await @out;
            var errors = await err;
            var warnings = new List<string>();
            var diagnostic = new StringBuilder();
            int warningChars=0;
            bool warningTruncated=false;
            // Preserve the retained stream's actual line endings, including
            // an unterminated last line. Filtering warnings must never expand
            // the raw capture beyond the shared result contract.
            string[] lines = errors.Text.Split('\n');
            for (int i = 0; i < lines.Length; i++)
            {
                string text = lines[i];
                if (text.StartsWith("MCP_WARNING:", StringComparison.Ordinal))
                {
                    string message=text[12..].TrimEnd('\r');
                    int available=Math.Max(0,8192-warningChars);
                    if(available==0){warningTruncated=true;continue;}
                    if(message.Length>available)
                    {
                        message=message[..available];
                        if(message.Length>0 && char.IsHighSurrogate(message[^1]))message=message[..^1];
                        warningTruncated=true;
                    }
                    warnings.Add(message);
                    warningChars+=message.Length;
                }
                else
                {
                    diagnostic.Append(text);
                    if (i < lines.Length - 1) diagnostic.Append('\n');
                }
            }
            ExecutionState state = interrupted ?? (await sent ?
                (exit == 0 ? ExecutionState.COMPLETED : ExecutionState.COMMAND_ERROR) : ExecutionState.OUTPUT_INCOMPLETE);
            return new(state, hash, clock.ElapsedMilliseconds, exit, output.Text, diagnostic.ToString(),
                warnings.ToArray(), output.Truncated || errors.Truncated || warningTruncated,
                interrupted is not null ? "PROCESS_INTERRUPTED" : null);
        }
    }

    private static async Task<bool> SendAsync(Stream input, string command)
    {
        try
        {
            await input.WriteAsync(Encoding.UTF8.GetBytes(command));
            await input.FlushAsync();
            return true;
        }
        catch (IOException) { return false; }
        finally { input.Dispose(); }
    }

    private sealed record Capture(string Text, bool Truncated);
    private static async Task<Capture> DrainAsync(Stream stream)
    {
        using var reader = new StreamReader(stream, new UTF8Encoding(false), false, 4096, leaveOpen: true);
        char[] buffer = new char[4096];
        var retained = new StringBuilder();
        bool truncated = false;
        while (await reader.ReadAsync(buffer.AsMemory()) is int count && count > 0)
        {
            int keep = Math.Min(count, OutputLimit - retained.Length);
            retained.Append(buffer, 0, keep);
            truncated |= keep != count;
        }
        if (retained.Length > 0 && char.IsHighSurrogate(retained[^1])) { retained.Length--; truncated = true; }
        return new(retained.ToString(), truncated);
    }
}

public sealed record PrunedOutput(int StdoutBytes,string StdoutSha256,int StderrBytes,string StderrSha256,int WarningCount);
