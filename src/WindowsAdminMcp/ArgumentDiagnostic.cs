using System.Text.Json.Serialization;

// One compact, machine-readable explanation for a rejected request. This is
// only populated when no effect was dispatched and never contains user data.
public sealed record ArgumentDiagnostic(
    [property: JsonPropertyName("field")] string Field,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("allowed")] string? Allowed = null,
    [property: JsonPropertyName("next_step")] string NextStep = "FIX_ARGUMENTS");
