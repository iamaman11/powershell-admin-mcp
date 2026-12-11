using System;
using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

// Capture arrival on the reader's continuation, before PowerShell collects other clients.
public sealed class PerformanceReply
{
    public string Line { get; }
    public double ElapsedMilliseconds { get; }

    private PerformanceReply(string line, double elapsedMilliseconds)
    {
        Line = line;
        ElapsedMilliseconds = elapsedMilliseconds;
    }

    public static async Task<PerformanceReply> ReadAsync(StreamReader reader, int id, long started)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        while (true)
        {
            string line = await reader.ReadLineAsync(timeout.Token).ConfigureAwait(false);
            double elapsed = Stopwatch.GetElapsedTime(started).TotalMilliseconds;
            if (line == null)
                throw new EndOfStreamException("PERF_EOF");

            using var message = JsonDocument.Parse(line);
            if (message.RootElement.TryGetProperty("id", out var responseId) &&
                responseId.ValueKind == JsonValueKind.Number &&
                responseId.TryGetInt32(out int actualId) && actualId == id)
                return new PerformanceReply(line, elapsed);
        }
    }
}
