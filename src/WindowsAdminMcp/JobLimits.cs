using System.Text;
using System.Text.Json;

// One canonical set of admission limits for the MCP frontend, the SYSTEM
// coordinator, and the USER runner. Long jobs remain durable and cancellable;
// an individual IPC frame stays below the existing 512 KiB wire limit.
internal static class JobLimits
{
    internal const int MaxCommandChars=64000;
    internal const int MaxPlanChars=200000;
    internal const int MaxPlanUtf8Bytes=250000;
    internal const int MaxSteps=32;
    internal const int MaxTimeoutSeconds=86400;

    internal static bool ValidSteps(JobStep[] steps) =>
        steps.Length is >=1 and <=MaxSteps &&
        steps.All(s=>s is not null && s.Command is {Length: >0 and <=MaxCommandChars} &&
            s.TimeoutSeconds is >=1 and <=MaxTimeoutSeconds) &&
        steps.Sum(s=>s.Command.Length)<=MaxPlanChars &&
        steps.Sum(s=>Encoding.UTF8.GetByteCount(s.Command))<=MaxPlanUtf8Bytes &&
        JsonSerializer.SerializeToUtf8Bytes(steps,PipeWire.Json).Length<=400000 &&
        JobCoordinator.ValidBoundaries(steps);
}
