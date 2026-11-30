# First installation on a new Windows computer

This is the canonical **first-install** path for WindowsAdminMCP. It uses the
same offline `Install-WindowsAdminMCP.ps1` / `installer/Install-Native.ps1`
implementation tested by Windows CI. It does **not** introduce a second
installer, compile source on the destination, install another MCP service, or
touch Docker, Windows routing, Chrome, or the INTERNET application.

## 1. Prerequisites and identity

- Windows x64, PowerShell **7** installed at
  `C:\Program Files\PowerShell\7\pwsh.exe`, and an **interactive elevated**
  administrator console. Windows PowerShell 5.1 is not a substitute.
- A genuinely new target: no running/registered WindowsAdminMCP service,
  tunnel, active frontend or partially installed package. An existing target
  must use the pinned updater or explicit offline maintenance, not this flow.
- A trusted, **successful run on `main`** (`push`, or an explicitly
  operator-triggered `workflow_dispatch` when an older artifact has expired) of
  [Windows offline acceptance](../.github/workflows/windows-acceptance.yml).
  Record its exact 40-character `head_sha` (`$commit`) and run ID (`$runId`).
  A green pull-request run, tag, or local checkout alone is not sufficient.
- Download that run's `WindowsAdminMCP-offline-package` artifact through
  GitHub Actions. The outer GitHub artifact ZIP has an independent
  `digest: sha256:<64-hex>` in the Actions artifact API. Obtain this digest
  from the same run, independently of the downloaded ZIP, and record its
  64-character value (`$artifactSha`). Downloading can be done on another
  computer and transferred offline; the destination needs **no Git, .NET SDK,
  or GitHub CLI**.

For example, an authorized administrator can obtain independent run and hash
metadata on the **download computer** with an authenticated GitHub CLI:

```powershell
gh api 'repos/iamaman11/powershell-admin-mcp/actions/runs/<run-id>' --jq '{event,head_branch,head_sha,status,conclusion}'
gh api 'repos/iamaman11/powershell-admin-mcp/actions/runs/<run-id>/artifacts' --jq '.artifacts[] | select(.name == "WindowsAdminMCP-offline-package" and .expired == false) | .digest'
```

Require `event=push` or `workflow_dispatch`, `head_branch=main`, `status=completed`,
`conclusion=success`, and the matching `head_sha`. The second response must
contain exactly one matching artifact digest. Extract only its `sha256:` value.
If this artifact has expired, run the existing `workflow_dispatch` on the
*exact current main* and use its newly successful run and digest; never fall
back to an arbitrary stale or unverified ZIP. This is for **offline first
installation**; the autonomous installed updater separately requires a
successful `main` **push** run for the target commit.

Do not download a script from a floating branch and execute it directly as an
administrator. Do not put GitHub tokens or tunnel runtime keys in scripts,
command-line arguments, logs or this repository.

## 2. Verify the outer artifact and exact package before installation

Run from the elevated PowerShell 7 console. Replace all angle-bracket values
with values from the **same successful main run**:

```powershell
$commit = '<40-character-main-commit>'
$runId = '<successful-main-workflow-run-id>'
$artifactSha = '<64-character-GitHub-artifact-SHA256>'
$artifactZip = 'C:\Downloads\WindowsAdminMCP-offline-package.zip'

if ($commit -cnotmatch '^[a-f0-9]{40}$' -or
    $runId -notmatch '^[0-9]+$' -or
    $artifactSha -notmatch '^[A-Fa-f0-9]{64}$') { throw 'FIRST_INSTALL_PIN_INVALID' }
if ((Get-FileHash -LiteralPath $artifactZip -Algorithm SHA256).Hash -cne
    $artifactSha.ToUpperInvariant()) { throw 'FIRST_INSTALL_ARTIFACT_SHA256_MISMATCH' }

$bundle = Join-Path $env:TEMP ('WindowsAdminMCP-first-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath $artifactZip -DestinationPath $bundle
$receipt = Get-Content -LiteralPath (Join-Path $bundle 'WindowsAdminMCP-update.json') -Raw | ConvertFrom-Json
if ($receipt.schema -ne 1 -or $receipt.commit -cne $commit -or
    [string]$receipt.run_id -cne $runId -or
    $receipt.sha256 -cnotmatch '^[A-Fa-f0-9]{64}$') { throw 'FIRST_INSTALL_RECEIPT_MISMATCH' }

$package = Join-Path $bundle 'WindowsAdminMCP-win-x64.zip'
$installer = Join-Path $bundle 'Install-WindowsAdminMCP.ps1'
& $installer -Action Verify -PackagePath $package -ExpectedSha256 $receipt.sha256 -ExpectedCommit $commit
```

`Verify` must return `VERIFIED` with the exact expected commit and **must not**
install anything. The installer checks the inner ZIP SHA-256, manifest commit,
build source-tree identity, every packaged file hash, vendor lock and package
layout. `PACKAGE_COMMIT_MISMATCH` or any integrity failure means **stop**;
never substitute a different commit or download an unpinned candidate.

## 3. Install the verified package once

```powershell
& $installer -Action Install -PackagePath $package -ExpectedSha256 $receipt.sha256 -ExpectedCommit $commit
```

Require `INSTALLED_OFFLINE` and the exact commit. At this point one Windows
SCM service (`WindowsAdminMCP`, LocalSystem) is registered **stopped/manual**;
the verified native files are under `C:\Program Files\WindowsAdminMCP`.
There is no connected tunnel or implicit remote acceptance. If the response
is lost, inspect the installed manifest, SCM service and journal **before**
considering another request. Do not treat a second `Install` as an automatic
retry.

## 4. Configure only the intended interactive user's tunnel

Use the official OpenAI control plane to obtain a unique `tunnel_` ID and its
runtime key. The runtime key is entered **only into the local protected prompt**,
not the command line. This is an explicit separate authority from the SYSTEM
service and its durable store:

```powershell
$admin = Join-Path $env:ProgramFiles 'WindowsAdminMCP\native\WindowsAdminMCP.ps1'
& $admin -Action configure -TunnelId 'tunnel_<32-lowercase-hex>' -NetworkMode STANDARD
& $installer -Action Prepare -ExpectedCommit $commit
& $admin -Action start
& $admin -Action status
& $admin -Action doctor
```

`configure` encrypts the key locally with DPAPI in the chosen administrator's
USER profile. `Prepare` configures the existing **Automatic** SCM start and
the one elevated interactive **logon** tunnel task, including native recovery;
`start` starts those verified registrations. No Windows restart is required.

`STANDARD` uses the normal Windows network and requires no INTERNET/TUN
installation. Use `-NetworkMode INTERNET` only for a tunnel deliberately routed
through the existing `internet-tun` adapter and `C:\internet\sing-box.exe`.
Legacy credentials without a `network_mode` remain INTERNET for compatibility;
the operator preserves an existing mode on credential rotation unless the
administrator explicitly supplies another. Either mode still requires the
official tunnel ID, encrypted runtime key and external connection acceptance.

## 5. External acceptance, not just a local green light

1. Verify the native service/USER worker and `diagnostics.installed_commit`
   equal the exact `$commit`; confirm the declared MCP tool catalog.
2. Verify the configured OpenAI tunnel is connected from the **external**
   ChatGPT/Codex MCP client, with its own consent and published schema.
3. Exercise representative read-only and durable USER/SYSTEM operations with
   exact identities, audit evidence and a safe timeout. Test Chrome/CDP only
   if Chrome use is intended, with the genuine browser consent prompt; never
   restart Chrome, capture focus or assume consent.
4. Only after the above independently succeeds, accept the first install:

   ```powershell
   & $installer -Action Accept -ExpectedCommit $commit -RemoteAcceptanceConfirmed
   & $admin -Action status
   & $admin -Action doctor
   ```

   Require `ACCEPTED` for the exact commit, durable autostart registration and
   no pending `.rollback` journal. The operator's explicit confirmation is
   evidence of **external** testing, not an automatic result of `doctor`.

## Failure and repeat policy

| Observation | Safe next step |
| --- | --- |
| Wrong artifact/inner digest, commit, manifest or vendor hash | Stop before service or file changes; obtain the correct exact-main artifact |
| Existing installation, service, task, frontend or tunnel | Use the established pinned updater/offline maintenance flow; do not run first install over it |
| Missing elevated USER console or machine PowerShell 7 | Correct the prerequisite; never switch to SYSTEM implicitly |
| Service ready but INTERNET/TUN missing | Leave the local service intact; bring up INTERNET separately, then check tunnel readiness |
| Install or acceptance acknowledgement lost | Read manifest, service status, rollback journal and scheduled task first; no blind replay |
| Chrome consent unavailable | Preserve the installation and report the exact browser/foreground blocker |

The official Windows CI already exercises installation on an empty Windows
runner, offline file swap, service registration, recovery, forward repair,
rollback, the protected package and native MCP schema. The first-install
acceptance boundary above also requires **real external client evidence** on
the destination machine; Windows CI cannot prove the user's tunnel or browser
consent.
