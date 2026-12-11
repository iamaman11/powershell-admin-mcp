using System.IO.Pipes;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

internal static class PipeWire
{
    internal sealed record PipePhases(double ConnectMs,double WriteMs,double ReadMs);
    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow
    };

    // Explicit small length-prefixed frames; no unbounded ReadLine or new protocol server.
    internal static async Task<string> ReadFrameAsync(Stream s, CancellationToken token)
    {
        byte[] header = new byte[4];
        await s.ReadExactlyAsync(header, token);
        int length = System.Buffers.Binary.BinaryPrimitives.ReadInt32LittleEndian(header);
        if (length is < 1 or > 524288) throw new IOException("Invalid IPC frame length");
        byte[] body = new byte[length];
        await s.ReadExactlyAsync(body, token);
        return new UTF8Encoding(false, true).GetString(body);
    }
    internal static async Task WriteFrameAsync(Stream s, string value, CancellationToken token)
    {
        int length = Encoding.UTF8.GetByteCount(value);
        if (length is < 1 or > 524288) throw new IOException("Invalid IPC frame length");
        byte[] frame = new byte[sizeof(int) + length];
        System.Buffers.Binary.BinaryPrimitives.WriteInt32LittleEndian(frame, length);
        Encoding.UTF8.GetBytes(value.AsSpan(), frame.AsSpan(sizeof(int)));
        await s.WriteAsync(frame, token);
        await s.FlushAsync(token);
    }


    internal static async Task<string> RoundTripAsync(string name, string payload, uint expectedServerPid,
        CancellationToken token, int timeoutSeconds = 5,Action<PipePhases>? observe=null)
    {
        long started=observe is null ? 0 : Stopwatch.GetTimestamp();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));
        using var pipe = new NamedPipeClientStream(".", name, PipeDirection.InOut,
            PipeOptions.Asynchronous, TokenImpersonationLevel.Identification);
        await pipe.ConnectAsync(deadline.Token);
        if (!GetNamedPipeServerProcessId(pipe.SafePipeHandle, out uint actualPid) || actualPid != expectedServerPid)
            throw new UnauthorizedAccessException("Named pipe server process does not match expected SCM process");
        long connected=observe is null ? 0 : Stopwatch.GetTimestamp();
        await WriteFrameAsync(pipe, payload, deadline.Token);
        long written=observe is null ? 0 : Stopwatch.GetTimestamp();
        string reply=await ReadFrameAsync(pipe, deadline.Token);
        if(observe is not null)
        {
            long received=Stopwatch.GetTimestamp();
            observe(new PipePhases(
                Math.Round(Stopwatch.GetElapsedTime(started,connected).TotalMilliseconds,3),
                Math.Round(Stopwatch.GetElapsedTime(connected,written).TotalMilliseconds,3),
                Math.Round(Stopwatch.GetElapsedTime(written,received).TotalMilliseconds,3)));
        }
        return reply;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint serverProcessId);
}
