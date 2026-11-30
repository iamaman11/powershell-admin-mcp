# WindowsAdminMCP: native effect contract acceptance

This is a generic Windows/Chrome contract. No condition is specialized to the
a particular Chrome profile, staging CRM, Camoufox, or ProfileBridge. Those applications
provide separate end-to-end evidence once the native contract passes.

## One action, four evidence layers

1. **PREPARE:** resolve exact native window identity, USER session, Chrome profile,
   consent generation, tab ID, origin, fresh element, and optional postcondition.
   Any definitive rejection is `NO_EFFECT / NOT_DISPATCHED`.
2. **DISPATCH ONCE:** one UIA/CDP/Win32 attempt. ACK proves only that the provider
   accepted the call; not that a React handler ran, an external protocol was
   approved, or another process launched.
3. **OBSERVE:** use independent evidence. For `PROCESS_STARTED` / `WINDOW_CREATED`,
   compare complete before/after snapshots and require a *new* identity. An
   already-running same-name process or matching pre-existing window is not
   proof of this action. An incomplete snapshot cannot prove success.
4. **RESULT:** `effect_state=NO_EFFECT|EFFECT_UNKNOWN|EFFECT_VERIFIED`, with distinct
   `effect_evidence` and `safe_to_retry`. Lost ACK, Chrome prompt, timeout, and
   unobserved postcondition cannot cause an automatic repeated click.

## Contract checks

| Scenario | Expected native result | Independent acceptance |
| --- | --- | --- |
| Argument invalid (CDP/UIA/file) | `INVALID_ARGUMENT`, field/reason/allowed/next step; `NO_EFFECT` | No provider action or file write |
| Chrome background CDP click ACK | Provider ACK only; `EFFECT_UNKNOWN` until postcondition | No claim that Windows launched an app |
| User-approved `profilebridge://` launch | CDP ACK, then new process/window evidence | Readiness remains owned by ProfileBridge |
| Prompt denied / permission pending | Unknown or explicit pre-dispatch refusal, never fake verified | Inspect Chrome and process state before new action |
| Existing same-name process | Not enough to assert `PROCESS_STARTED` | New PID with creation identity required |
| Native semantic UIA in `BACKGROUND_ONLY` | `AutoSetFocus=false`, typed focus risk and observed effect | No OS mouse/keyboard input or explicit window activation; provider may change foreground |
| Physical-only native control in `BACKGROUND_ONLY` | `FOREGROUND_INPUT_DISALLOWED` before input | No OS mouse/keyboard input |
| Windows foreground policy denied | Typed `FOREGROUND_UNAVAILABLE` | No workaround or covert focus change |
| CDP target changes, socket disappears, or ACK lost | Typed cause with `safe_to_retry=false` if dispatched | Read-only inspection, no blind redispatch |
| Durable job interrupted | `NEEDS_RECONCILIATION` with retained history | Human-reviewed independent evidence, no replay |
| File write | Version/SHA-256 and durable receipt | Atomicity, idempotency, and readback separately tested |

`tests/RunnerTests/EffectContractsAcceptanceFixture.cs` is an offline contract
fixture. Actual external-protocol permission, Windows process creation and
ProfileBridge readiness are **live acceptance gates**, not simulated PASSes.
This distinction also applies to published MCP client schema versus local
service tool-catalog metadata.

## Diagnostics without sensitive content

Retain a common action/trace identifier for resolve, dispatch and postcondition
observation, plus bounded elapsed time and typed stage. Never log CDP JavaScript,
page text, URLs with query/fragment, credentials, browser data, or interrupted
PowerShell command source by default. Historical reconciliation evidence must
survive updates, including observations that cannot prove a side effect.
