using System.Text.Json;

// Pure-contract tests: no browser, local socket, user profile or OS UI actions.
internal static class CdpContractFixture
{
    internal static void Run(string freshWindowId)
    {
        var basic = new ChromeProtocolRequest(freshWindowId, "Fixture Profile",
            ChromeProtocolAction.CALL, Method:"Page.navigate", ParametersJson:"{}");
        void Rejected(ChromeProtocolRequest request, string field, string reason)
        {
            var response = WindowChromeCdp.InvalidProtocolRequest(request);
            if (WindowChromeCdp.ValidProtocolRequest(request) ||
                response.Status != ChromeProtocolCode.INVALID_ARGUMENT ||
                response.ArgumentError?.Field != field ||
                response.ArgumentError.Reason != reason ||
                response.ArgumentError.NextStep != "FIX_ARGUMENTS" ||
                response.EffectState != WindowEffectState.NO_EFFECT ||
                response.EffectEvidence != WindowEffectEvidence.NOT_DISPATCHED ||
                !response.SafeToRetry)
                throw new InvalidOperationException("FAIL chrome.cdp_invalid_field_" + field);
        }

        Rejected(basic with { WindowId="invalid" }, "window_id", "INVALID_FORMAT");
        Rejected(basic with { ExpectedProfile=" " }, "expected_profile", "INVALID_FORMAT");
        Rejected(basic with { Action=(ChromeProtocolAction)987 }, "action", "UNSUPPORTED_VALUE");
        Rejected(basic with { Method="Page--navigate" }, "method", "INVALID_FORMAT");
        Rejected(basic with { TabId="invalid" }, "tab_id", "INVALID_FORMAT");
        Rejected(basic with { BrowserWindowId=-1 }, "browser_window_id", "OUT_OF_RANGE");
        Rejected(basic with { ExpectedOrigin="https://example.com/path" },
            "expected_origin", "INVALID_FORMAT");
        Rejected(basic with { Offset=-1 }, "offset", "OUT_OF_RANGE");
        Rejected(basic with { PageSize=101 }, "page_size", "OUT_OF_RANGE");
        Rejected(basic with { AfterSequence=-1 }, "after_sequence", "OUT_OF_RANGE");
        Rejected(basic with { SubscriptionId="bad id" }, "subscription_id", "INVALID_FORMAT");
        Rejected(basic with { Method=null }, "method", "REQUIRED");
        Rejected(basic with { Domain="Page" }, "domain", "NOT_ALLOWED_FOR_ACTION");
        Rejected(basic with { Action=ChromeProtocolAction.SUBSCRIBE, Domain="Page" },
            "domain", "CONFLICT");
        Rejected(basic with { Action=ChromeProtocolAction.EVENTS, Method=null },
            "subscription_id", "REQUIRED");
        Rejected(basic with { ParametersJson=new string('x', 17000) },
            "parameters_json", "TOO_LARGE");
        Console.WriteLine("PASS chrome.cdp_field_specific_preflight_no_effect");

        var parameterError = WindowChromeCdp.ProtocolParameterDiagnostic(
            "customerName:PARAMETER_TYPE_MISMATCH:string");
        var nestedError = WindowChromeCdp.ProtocolParameterDiagnostic(
            "entry:MISSING_PARAMETER:priority");
        var secretError = WindowChromeCdp.ProtocolParameterDiagnostic(
            "sensitive:verylong-user-supplied@secret:PARAMETER_TYPE_MISMATCH:string");
        if (parameterError.Field != "parameters_json.customerName" ||
            parameterError.Reason != "PARAMETER_TYPE_MISMATCH" || parameterError.Allowed != "string" ||
            nestedError.Field != "parameters_json.entry.priority" ||
            nestedError.Reason != "MISSING_PARAMETER" ||
            secretError.Field != "parameters_json" ||
            secretError.Allowed != "string" ||
            secretError.NextStep != "DESCRIBE_METHOD")
            throw new InvalidOperationException("FAIL chrome.cdp_parameter_error_paths_redacted");
        Console.WriteLine("PASS chrome.cdp_parameter_error_paths_redacted");

        var ack = new ChromeProtocolResult(ChromeProtocolCode.COMPLETED,
            ChromeProtocolAction.CALL);
        var tooLargeAfterAck = new ChromeProtocolResult(ChromeProtocolCode.RESULT_TOO_LARGE,
            ChromeProtocolAction.CALL);
        var noEffect = new ChromeProtocolResult(ChromeProtocolCode.METHOD_NOT_SUPPORTED,
            ChromeProtocolAction.CALL);
        var providerRejected = new ChromeProtocolResult(ChromeProtocolCode.METHOD_NOT_SUPPORTED,
            ChromeProtocolAction.CALL, Detail:"CHROME_REJECTED_UNKNOWN_METHOD");
        var unknown = new ChromeProtocolResult(ChromeProtocolCode.EFFECT_UNKNOWN,
            ChromeProtocolAction.CALL);
        var read = new ChromeProtocolResult(ChromeProtocolCode.COMPLETED,
            ChromeProtocolAction.TARGETS);
        if (ack.EffectState != WindowEffectState.EFFECT_UNKNOWN ||
            ack.EffectEvidence != WindowEffectEvidence.PROVIDER_ACK_ONLY || ack.SafeToRetry ||
            ack.ProviderOutcome != WindowProviderOutcome.ACKNOWLEDGED ||
            ack.NextStep != WindowNextStep.INSPECT_AND_SUPPLY_POSTCONDITION ||
            tooLargeAfterAck.EffectState != WindowEffectState.EFFECT_UNKNOWN ||
            tooLargeAfterAck.EffectEvidence != WindowEffectEvidence.PROVIDER_ACK_ONLY ||
            noEffect.EffectState != WindowEffectState.NO_EFFECT ||
            noEffect.EffectEvidence != WindowEffectEvidence.NOT_DISPATCHED ||
            noEffect.ProviderOutcome != WindowProviderOutcome.NOT_DISPATCHED ||
            providerRejected.EffectState != WindowEffectState.NO_EFFECT ||
            providerRejected.EffectEvidence != WindowEffectEvidence.PROVIDER_REJECTED ||
            providerRejected.ProviderOutcome != WindowProviderOutcome.REJECTED ||
            unknown.EffectState != WindowEffectState.EFFECT_UNKNOWN || unknown.SafeToRetry ||
            unknown.ProviderOutcome != WindowProviderOutcome.UNKNOWN ||
            unknown.NextStep != WindowNextStep.INSPECT_STATE_DO_NOT_RETRY ||
            read.EffectState != WindowEffectState.NO_EFFECT)
            throw new InvalidOperationException("FAIL chrome.cdp_ack_is_not_native_open");
        string wire = JsonSerializer.Serialize(ack, PipeWire.Json);
        if (!wire.Contains("\"effect_state\":\"EFFECT_UNKNOWN\"", StringComparison.Ordinal) ||
            !wire.Contains("\"effect_evidence\":\"PROVIDER_ACK_ONLY\"", StringComparison.Ordinal) ||
            !wire.Contains("\"provider_outcome\":\"ACKNOWLEDGED\"", StringComparison.Ordinal) ||
            wire.Contains("\"effect_state\":\"PROVIDER_ACK_ONLY\"", StringComparison.Ordinal))
            throw new InvalidOperationException("FAIL chrome.cdp_canonical_effect_wire");
        Console.WriteLine("PASS chrome.cdp_ack_is_not_native_open");
        Console.WriteLine("PASS chrome.cdp_canonical_effect_wire");
    }
}
