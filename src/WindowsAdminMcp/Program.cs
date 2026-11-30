using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Hosting.WindowsServices;
using Microsoft.Extensions.Logging;
using ModelContextProtocol.Server;

if (args is ["service"])
{
    if (!WindowsServiceHelpers.IsWindowsService())
        throw new InvalidOperationException("Service mode requires SCM.");
    var builder = Host.CreateApplicationBuilder();
    builder.Logging.ClearProviders();
    builder.Logging.AddEventLog(settings =>
    {
        settings.SourceName = "WindowsAdminMCP";
        settings.Filter = (_, level) => level >= LogLevel.Information;
    });
    builder.Services.AddWindowsService(options => options.ServiceName = ServiceIdentity.Name);
    builder.Services.AddSingleton<JobCoordinator>();
    builder.Services.AddHostedService<AdminService>();
    await builder.Build().RunAsync();
}
else if (args is ["tunnel"])
{
    Environment.ExitCode = await TunnelHost.RunAsync();
}
else if (args is ["maintenance", "store-schema"])
{
    var schema=StoreSchema.ObserveOffline();
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(schema,PipeWire.Json));
    Environment.ExitCode=schema.Status==StoreSchemaCode.READBACK_FAILED?1:0;
}
else if (args is ["maintenance", "legacy-unknown", "plan"])
{
    var result = LegacyUnknownCleanup.Execute(apply: false, fingerprint: null);
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(result, PipeWire.Json));
    Environment.ExitCode = result.Status is LegacyCleanupCode.READY or LegacyCleanupCode.ALREADY_CLEARED ? 0 : 1;
}
else if (args is ["maintenance", "legacy-unknown", "apply", var expectedFingerprint])
{
    var result = LegacyUnknownCleanup.Execute(apply: true, fingerprint: expectedFingerprint);
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(result, PipeWire.Json));
    Environment.ExitCode = result.Status == LegacyCleanupCode.CLEARED ? 0 : 1;
}
else if(args is ["maintenance", "drain"] || args is ["maintenance", "resume"])
{
    var result=await MaintenanceDrain.ExecuteAsync(args[1]=="drain"?MaintenanceAction.Drain:MaintenanceAction.Resume);
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(result,PipeWire.Json));
    Environment.ExitCode=result.Status==StatusCode.OK?0:1;
}
else if (args is ["doctor"] || args is ["doctor","--evidence",_])
{
    var report=await Doctor.ObserveAsync(args.Length==3?args[2]:null);
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(report,PipeWire.Json));
    Environment.ExitCode=report.Status==DoctorState.OK?0:1;
}
else if (args is ["maintenance", "recovery"] || args is ["maintenance", "configure-recovery"])
{
    var recovery=args[1]=="configure-recovery"?ServiceRecovery.Configure():ServiceRecovery.Observe();
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(recovery,PipeWire.Json));
}
else if (args is ["doctor", "boot"])
{
    // The first read-only component of the unified native doctor.
    var boot = BootEvidence.Observe();
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(boot, PipeWire.Json));
    Environment.ExitCode = boot.Status == BootEvidenceCode.FULL_BOOT_OBSERVED ? 0 : 1;
}
else if (args is ["window-inspect-worker", var legacyWindowId, var legacyDepth, var legacyMax])
{
    // Compatibility with the original bounded worker wire used by native
    // acceptance and an already-installed frontend during staged upgrades.
    WindowInspectResult result = int.TryParse(legacyDepth, out int depth) &&
        int.TryParse(legacyMax, out int maxElements)
        ? WindowInspector.InspectInWorker(legacyWindowId, depth, maxElements)
        : new(WindowInspectCode.INVALID_ARGUMENT, []);
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(result, PipeWire.Json));
}
else if (args is ["window-inspect-worker"])
{
    // New filtered requests use bounded stdin, not command-line parameters
    // that could expose a page's accessible name in the process list.
    WindowInspectResult result;
    try
    {
        char[] chars = new char[8193];
        int length = 0;
        while (length < chars.Length)
        {
            int read = await Console.In.ReadAsync(chars.AsMemory(length));
            if (read == 0) break;
            length += read;
        }
        var req = length <= 8192 ? System.Text.Json.JsonSerializer.Deserialize<WindowInspectRequest>(
            new string(chars, 0, length), PipeWire.Json) : null;
        result = req is null ? new(WindowInspectCode.INVALID_ARGUMENT, []) :
            WindowInspector.InspectInWorker(req.WindowId, req.MaxDepth, req.MaxElements,
                req.StartPath, req.StartElementId, req.Offset, req.IncludeDetails,
                req.NameContains, req.RoleFilter, req.WaitMs, req.Scope, req.TabId,
                req.ExpectedProfile, req.ExpectedOrigin, req.ExpectedUrl);
    }
    catch (System.Text.Json.JsonException)
    { result = new(WindowInspectCode.INVALID_ARGUMENT, []); }
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(result, PipeWire.Json));
}
else if (args is ["window-inspect-worker", var windowId, var depthText, var maxText,
    var pathText, var refText, var offsetText])
{
    // Short-lived on-demand UIA reader; independently validates USER desktop.
    WindowInspectResult result = int.TryParse(depthText, out int depth) &&
        int.TryParse(maxText, out int maxElements) && int.TryParse(offsetText, out int offset)
        ? WindowInspector.InspectInWorker(windowId, depth, maxElements,
            pathText == "-" ? null : pathText, refText == "-" ? null : refText, offset)
        : new(WindowInspectCode.INVALID_ARGUMENT, []);
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(result, PipeWire.Json));
}
else if (args is ["window-inspect-worker", var detailedWindowId, var detailedDepth,
    var detailedMax, var detailedPath, var detailedRef, var detailedOffset, var includeDetailsText])
{
    WindowInspectResult result = int.TryParse(detailedDepth, out int depth) &&
        int.TryParse(detailedMax, out int maxElements) &&
        int.TryParse(detailedOffset, out int offset) && includeDetailsText is "0" or "1"
        ? WindowInspector.InspectInWorker(detailedWindowId, depth, maxElements,
            detailedPath == "-" ? null : detailedPath, detailedRef == "-" ? null : detailedRef,
            offset, includeDetailsText == "1")
        : new(WindowInspectCode.INVALID_ARGUMENT, []);
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(result, PipeWire.Json));
}
else if (args is ["window-capture-worker", var captureId, var widthText])
{
    // Runs only on the authorized USER desktop; WGC never calls desktop CopyFromScreen.
    var wire = int.TryParse(widthText, out int maxWidth)
        ? await WindowCapture.CaptureInWorkerAsync(captureId, maxWidth)
        : new WindowCaptureWire(new(WindowCaptureCode.INVALID_ARGUMENT));
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(wire, PipeWire.Json));
}
else if (args is ["window-action-worker"])
{
    // No action values in process arguments. Parent sends bounded JSON via stdin.
    WindowActionResult result;
    try
    {
        char[] chars = new char[16001];
        int length = 0;
        while (length < chars.Length)
        {
            int read = await Console.In.ReadAsync(chars.AsMemory(length));
            if (read == 0) break;
            length += read;
        }
        var request = length <= 16000
            ? System.Text.Json.JsonSerializer.Deserialize<WindowActionRequest>(
                new string(chars, 0, length), PipeWire.Json)
            : null;
        result = request is null ? new(WindowActionCode.INVALID_ARGUMENT) :
            WindowAction.InvokeInWorker(request);
    }
    catch (System.Text.Json.JsonException)
    {
        result = new(WindowActionCode.INVALID_ARGUMENT);
    }
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(result, PipeWire.Json));
}
else if (args is ["window-cdp-worker", var parentPid] &&
    int.TryParse(parentPid, out int cdpParentPid) && cdpParentPid > 0)
{
    // User-session broker lives with its parent. No listener, Chrome restart or
    // credential access; exits when the MCP frontend exits.
    await WindowChromeBroker.RunWorkerAsync(cdpParentPid);
}
else if (args is ["window-chrome-profiles-worker"])
{
    // No CDP access or permission request: only read the native Chrome avatar
    // labels on the current USER desktop in a bounded disposable process.
    var profiles = ChromeProfileCatalog.ListInWorker();
    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(profiles, PipeWire.Json));
}
else if (args is ["stdio"])
{
    // The SDK frontend is not a runtime credential owner.
    Environment.SetEnvironmentVariable("CONTROL_PLANE_API_KEY", null);
    Environment.SetEnvironmentVariable("OPENAI_API_KEY", null);
    var builder = Host.CreateApplicationBuilder();
    builder.Logging.ClearProviders();
    builder.Logging.AddConsole(options => options.LogToStandardErrorThreshold = LogLevel.Trace);
    builder.Services.AddMcpServer(options =>
    {
        options.ServerInfo = new() { Name = "windows-admin-mcp", Version = BuildIdentity.McpVersion };
    }).WithStdioServerTransport().WithTools(AdminToolRegistration.Create()).WithTools<WindowTools>()
      .WithTools<ChromeConnectionTools>().WithTools<ChromeTabTools>()
      .WithTools<ChromeProtocolTools>()
      .WithTools<UpdateTools>().WithTools<FileTools>()
      .WithTools<SystemTools>().WithTools<TcpConnectionTools>()
      .WithTools<ExpertDiagnosticsTools>().WithTools<NetworkProbeTools>()
      .WithTools<NativeAdminTools>();
    await builder.Build().RunAsync();
}
else
{
    Console.Error.WriteLine("Usage: WindowsAdminMCP.exe service|stdio|tunnel|doctor [boot|--evidence path]|maintenance store-schema|legacy-unknown plan|legacy-unknown apply <fingerprint>|drain|resume|recovery|configure-recovery");
    Environment.ExitCode = 2;
}
