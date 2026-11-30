using System.Diagnostics;
using System.Text.Json;

// Pure contract checks: no real Chrome consent, native clicks, external protocol
// launch, file modification, job replay, or foreground activation is performed.
internal static class EffectContractsAcceptanceFixture
{
    internal static void Run(Action<bool, string> check)
    {
        static JsonElement Wire<T>(T result) =>
            JsonSerializer.SerializeToElement(result, PipeWire.Json);

        var acknowledged = new ChromeProtocolResult(ChromeProtocolCode.COMPLETED,
            ChromeProtocolAction.CALL, Method: "Page.navigate");
        var lostReply = new ChromeProtocolResult(ChromeProtocolCode.EFFECT_UNKNOWN,
            ChromeProtocolAction.CALL, Method: "Page.navigate");
        var unsupported = new ChromeProtocolResult(ChromeProtocolCode.METHOD_NOT_SUPPORTED,
            ChromeProtocolAction.CALL, Method: "Page.unknownMethod");
        var readOnly = new ChromeProtocolResult(ChromeProtocolCode.COMPLETED,
            ChromeProtocolAction.DESCRIBE);
        var acknowledgedWire = Wire(acknowledged);

        check(acknowledged.EffectState == WindowEffectState.EFFECT_UNKNOWN &&
            acknowledged.EffectEvidence == WindowEffectEvidence.PROVIDER_ACK_ONLY &&
            !acknowledged.SafeToRetry &&
            acknowledgedWire.GetProperty("effect_state").GetString() == "EFFECT_UNKNOWN" &&
            acknowledgedWire.GetProperty("effect_evidence").GetString() == "PROVIDER_ACK_ONLY" &&
            lostReply.EffectState == WindowEffectState.EFFECT_UNKNOWN &&
            lostReply.EffectEvidence == WindowEffectEvidence.DISPATCH_OUTCOME_UNKNOWN &&
            !lostReply.SafeToRetry &&
            unsupported.EffectState == WindowEffectState.NO_EFFECT && unsupported.SafeToRetry &&
            readOnly.EffectState == WindowEffectState.NO_EFFECT,
            "contracts.cdp_ack_is_not_external_process_verification");

        var nativeAcknowledged = new WindowActionResult(WindowActionCode.COMPLETED,
            ForegroundChanged: false, ExecutionMethod: WindowExecutionMethod.CHROME_CDP);
        var nativeVerified = nativeAcknowledged with { ExpectedStateObserved = true };
        var nativeNotObserved = nativeAcknowledged with { ExpectedStateObserved = false };
        var nativeLostReply = new WindowActionResult(WindowActionCode.CDP_FAILED_UNKNOWN_EFFECT,
            EffectUnknown: true, ExecutionMethod: WindowExecutionMethod.CHROME_CDP);
        check(nativeAcknowledged.EffectState == WindowEffectState.EFFECT_UNKNOWN &&
            nativeAcknowledged.EffectEvidence == WindowEffectEvidence.PROVIDER_ACK_ONLY &&
            nativeAcknowledged.ProviderOutcome == WindowProviderOutcome.ACKNOWLEDGED &&
            nativeAcknowledged.NextStep == WindowNextStep.INSPECT_AND_SUPPLY_POSTCONDITION &&
            !nativeAcknowledged.SafeToRetry &&
            nativeVerified.EffectState == WindowEffectState.EFFECT_VERIFIED &&
            nativeVerified.EffectEvidence == WindowEffectEvidence.POSTCONDITION_VERIFIED &&
            nativeNotObserved.EffectState == WindowEffectState.EFFECT_UNKNOWN &&
            nativeNotObserved.EffectEvidence == WindowEffectEvidence.POSTCONDITION_NOT_OBSERVED &&
            !nativeNotObserved.SafeToRetry &&
            nativeLostReply.EffectState == WindowEffectState.EFFECT_UNKNOWN &&
            nativeLostReply.EffectEvidence == WindowEffectEvidence.DISPATCH_OUTCOME_UNKNOWN &&
            !nativeLostReply.SafeToRetry,
            "contracts.native_ack_postcondition_and_lost_reply_distinct");

        var syntheticRequest = new WindowActionRequest("invalid-window-id", "invalid-element-id",
            WindowActionKind.INVOKE, null, InputMode: WindowInputMode.BACKGROUND_ONLY);
        var rejectedCdpOnly = WindowAction.BlockNativePatternForMode(syntheticRequest with
            { InputMode = WindowInputMode.CDP_ONLY }, Stopwatch.StartNew());
        var uiPatternAcknowledged = new WindowActionResult(WindowActionCode.COMPLETED,
            ExecutionMethod: WindowExecutionMethod.UIA_PATTERN, ForegroundChanged: false);
        check(WindowAction.BlockNativePatternForMode(syntheticRequest, Stopwatch.StartNew()) is null &&
            rejectedCdpOnly is { Status: WindowActionCode.CDP_ONLY_UNAVAILABLE,
                ExecutionMethod: null } &&
            rejectedCdpOnly.EffectState == WindowEffectState.NO_EFFECT &&
            rejectedCdpOnly.EffectEvidence == WindowEffectEvidence.NOT_DISPATCHED &&
            uiPatternAcknowledged.FocusBehavior == WindowFocusBehavior.UIA_PROVIDER_MAY_ACTIVATE &&
            uiPatternAcknowledged.EffectState == WindowEffectState.EFFECT_UNKNOWN &&
            !uiPatternAcknowledged.SafeToRetry,
            "contracts.background_uia_semantic_allowed_without_physical_input_or_false_focus_guarantee");

        // A positive process/window observation requires a NEW identity after
        // dispatch, not merely a pre-existing process with a matching name.
        var before = new WindowEffectBaseline(["pid:100:10", "hwnd:200:10"], true);
        var unchanged = new WindowEffectBaseline(["pid:100:10", "hwnd:200:10"], true);
        var additional = new WindowEffectBaseline(["pid:100:10", "hwnd:200:10",
            "pid:101:11"], true);
        check(!WindowEffectObserver.NewlyObserved(before, unchanged) &&
            WindowEffectObserver.NewlyObserved(before, additional) &&
            !WindowEffectObserver.NewlyObserved(before, new(["pid:101:11"], false)) &&
            !WindowEffectObserver.NewlyObserved(new(["pid:100:10"], false), additional),
            "contracts.native_launch_requires_complete_fresh_identity_evidence");

        // These three frontends reject invalid requests *before* a dispatch.
        // The error must identify the repairable field, not just say INVALID_ARGUMENT.
        var cdpArgument = ChromeProtocolTools.ChromeCdp("bad-window", "FixtureProfile",
            ChromeProtocolAction.SUBSCRIBE, method: "Page.loadEventFired", domain: "Page",
            confirm: false).GetAwaiter().GetResult();
        var uiaArgument = WindowAction.InvalidResult(syntheticRequest);
        var fileArgument = FileTools.Write(FileWriteAction.STATUS,
            @"C:\wmcp-contract-fixture-unused", "invalid-guid").GetAwaiter().GetResult();
        var validSyntheticWindow = WindowCatalog.FormatId(
            new WindowIdentity(0x12345, 4242, 133700000000000000, 1));
        var missingValue = WindowAction.InvalidResult(new WindowActionRequest(validSyntheticWindow,
            "locator", WindowActionKind.SET_VALUE, null, LocatorName: "FixtureEditable"));
        var malformedBase64 = FileTools.Write(FileWriteAction.WRITE_ATOMIC,
            @"C:\wmcp-contract-fixture-unused", Guid.NewGuid().ToString("N"),
            data_base64: "@@invalid-base64@@").GetAwaiter().GetResult();
        var cdpWire = Wire(cdpArgument);
        var uiaWire = Wire(uiaArgument);
        var fileWire = Wire(fileArgument);
        check(cdpArgument.Status == ChromeProtocolCode.INVALID_ARGUMENT &&
            cdpArgument.EffectState == WindowEffectState.NO_EFFECT &&
            cdpWire.GetProperty("argument_error").GetProperty("field").GetString() == "window_id" &&
            cdpWire.GetProperty("argument_error").GetProperty("next_step").GetString() == "FIX_ARGUMENTS",
            "contracts.cdp_invalid_argument_field_and_next_step");
        check(uiaArgument.Status == WindowActionCode.INVALID_ARGUMENT &&
            uiaArgument.EffectState == WindowEffectState.NO_EFFECT &&
            uiaWire.GetProperty("argument_error").GetProperty("field").GetString() == "window_id" &&
            uiaWire.GetProperty("argument_error").GetProperty("next_step").GetString() == "LIST_WINDOWS",
            "contracts.uia_invalid_argument_field_and_next_step");
        check(fileArgument.Status == FileWriteCode.INVALID_ARGUMENT &&
            fileArgument.EffectState == WindowEffectState.NO_EFFECT &&
            fileWire.GetProperty("argument_error").GetProperty("field").GetString() == "operation_id" &&
            fileWire.GetProperty("argument_error").GetProperty("next_step").GetString() == "FIX_ARGUMENTS",
            "contracts.file_invalid_argument_field_and_next_step");

        check(missingValue.Status == WindowActionCode.INVALID_ARGUMENT &&
            missingValue.ArgumentError?.Field == "value" &&
            missingValue.EffectState == WindowEffectState.NO_EFFECT &&
            malformedBase64.Status == FileWriteCode.INVALID_ARGUMENT &&
            malformedBase64.ArgumentError?.Field == "data_base64" &&
            malformedBase64.EffectState == WindowEffectState.NO_EFFECT,
            "contracts.invalid_text_and_atomic_payload_are_pre_dispatch");
    }
}
