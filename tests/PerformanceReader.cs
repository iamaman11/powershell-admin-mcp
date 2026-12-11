using System;
using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

// Process redirects Windows stdio through synchronous pipes. Keep their blocking reads
// off the benchmark thread pool so idle clients cannot delay other arrival timestamps.
public sealed class PerformanceReader
{
    public sealed record Reply(string Line, double ElapsedMilliseconds);

    private readonly object gate = new();
    private TaskCompletionSource<Reply> pending;
    private int expectedId;
    private long started;
    private Exception closed;

    public PerformanceReader(StreamReader output)
    {
        new Thread(() => ReadOutput(output)) { IsBackground = true }.Start();
    }

    public static void DrainError(Stream stream)
    {
        new Thread(() => {
            try { stream.CopyTo(Stream.Null); }
            catch (IOException) { }
            catch (ObjectDisposedException) { }
        }) { IsBackground = true }.Start();
    }

    public Task<Reply> Expect(int id)
    {
        lock (gate)
        {
            if (closed != null) throw new IOException("PERF_READER_CLOSED", closed);
            if (pending != null) throw new InvalidOperationException("PERF_ALREADY_WAITING");
            expectedId = id;
            pending = new TaskCompletionSource<Reply>(TaskCreationOptions.RunContinuationsAsynchronously);
            started = Stopwatch.GetTimestamp();
            return pending.Task.WaitAsync(TimeSpan.FromSeconds(10));
        }
    }

    private void ReadOutput(StreamReader output)
    {
        try
        {
            string line;
            while ((line = output.ReadLine()) != null)
            {
                long arrived = Stopwatch.GetTimestamp();
                using var message = JsonDocument.Parse(line);
                if (!message.RootElement.TryGetProperty("id", out var responseId) ||
                    responseId.ValueKind != JsonValueKind.Number || !responseId.TryGetInt32(out int id))
                    continue;

                lock (gate)
                {
                    if (pending == null || id != expectedId) continue;
                    pending.SetResult(new Reply(line, Stopwatch.GetElapsedTime(started, arrived).TotalMilliseconds));
                    pending = null;
                }
            }
            throw new EndOfStreamException("PERF_EOF");
        }
        catch (Exception error)
        {
            lock (gate)
            {
                closed = error;
                pending?.TrySetException(error);
                pending = null;
            }
        }
    }
}
