using System.Diagnostics;
using System.Windows.Automation;

// Read-only postcondition checks live in the disposable UIA worker. The
// dispatch path runs at most once, even when the provider reports an error.
internal sealed record WindowEffectBaseline(string[] Identities, bool Complete = true);

internal static class WindowEffectObserver
{
    // Do not infer a *new* native window from a snapshot truncated by the
    // desktop inventory limit. A pre-existing window beyond the limit could
    // otherwise look like a newly created one after windows are reordered.
    private const int NativeWindowSnapshotLimit = 2048;

    internal static WindowEffectBaseline Capture(WindowActionRequest request)
    {
        if (request.ExpectedName is null) return new([]);
        return request.ExpectedKind switch
        {
            WindowExpectedKind.PROCESS_STARTED => ProcessIdentities(request.ExpectedName),
            WindowExpectedKind.WINDOW_CREATED => WindowIdentities(request.ExpectedName),
            _ => new([])
        };
    }

    // Pure comparison used by both the UIA and the consented CDP action paths.
    // Incomplete snapshots are deliberately not enough to claim an effect.
    internal static bool NewlyObserved(WindowEffectBaseline before, WindowEffectBaseline after) =>
        before.Complete && after.Complete &&
        after.Identities.Except(before.Identities, StringComparer.Ordinal).Any();

    internal static bool Check(WindowActionRequest request, WindowEffectBaseline baseline)
    {
        if (request.ExpectedKind is WindowExpectedKind.PROCESS_STARTED or WindowExpectedKind.WINDOW_CREATED)
        {
            WindowEffectBaseline current = request.ExpectedKind == WindowExpectedKind.PROCESS_STARTED
                ? ProcessIdentities(request.ExpectedName!) : WindowIdentities(request.ExpectedName!);
            return NewlyObserved(baseline, current);
        }
        if (request.ExpectedKind == WindowExpectedKind.WINDOW_TITLE)
            return WindowAction.WindowTitlePresent(request.WindowId, request.ExpectedName!);
        if (request.ExpectedKind == WindowExpectedKind.PROCESS_NAME)
            return WindowAction.ExternalStatePresent(request.ExpectedKind, request.ExpectedName!);
        using var currentProcess = Process.GetCurrentProcess();
        if (WindowCatalog.ResolveId(request.WindowId, currentProcess.SessionId, out var hwnd) != WindowResolveCode.OK)
            return false;
        var root = AutomationElement.FromHandle(hwnd);
        return root is not null && WindowAction.ExpectedStatePresent(root, request);
    }

    internal static bool EnabledState(string windowId, string name, bool enabled)
    {
        using var current = Process.GetCurrentProcess();
        if (WindowCatalog.ResolveId(windowId, current.SessionId, out var hwnd) != WindowResolveCode.OK)
            return false;
        var root = AutomationElement.FromHandle(hwnd);
        return root is not null && WindowAction.ExpectedEnabledPresent(root, name, enabled);
    }

    private static WindowEffectBaseline WindowIdentities(string title)
    {
        using var current = Process.GetCurrentProcess();
        var inventory = WindowCatalog.List(NativeWindowSnapshotLimit, current.SessionId);
        return new(inventory.Windows
            .Where(w => string.Equals(w.Title, title, StringComparison.Ordinal))
            .Select(w => w.WindowId).ToArray(),
            inventory.Status == WindowListCode.COMPLETED &&
            inventory.Windows.Length < NativeWindowSnapshotLimit);
    }

    private static WindowEffectBaseline ProcessIdentities(string name)
    {
        if (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) name = name[..^4];
        using var current = Process.GetCurrentProcess();
        Process[] processes;
        try { processes = Process.GetProcessesByName(name); }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException)
        { return new([], Complete: false); }
        try
        {
            var result = new List<string>();
            bool complete = true;
            foreach (var process in processes)
            {
                try
                {
                    if (process.SessionId == current.SessionId)
                        result.Add($"{process.Id}:{process.StartTime.ToFileTimeUtc()}");
                }
                catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException)
                { complete = false; /* An omitted identity cannot prove creation. */ }
            }
            return new(result.ToArray(), Complete: complete);
        }
        finally { foreach (var process in processes) process.Dispose(); }
    }
}
