# First installation on a new Windows computer

This is the canonical **first-install** path for WindowsAdminMCP. It uses the
same offline `Install-WindowsAdminMCP.ps1` / `installer/Install-Native.ps1`
implementation tested by Windows CI. It does **not** introduce a second
installer, compile source on the destination, install another MCP service, or
touch Docker, Windows routing, Chrome, or the INTERNET application.


## Fast path: verified permanent distribution + one Deploy command

Select a successful exact-main run and its commit using section 1. The release
publication job reuses the already tested distribution (no second build) and
creates a commit-addressed prerelease tag `windows-<commit>` (never a
floating latest or a clobbered asset). The archive is named
`WindowsAdminMCP-offline-package.zip`. Obtain the archive SHA-256 independently
from the GitHub Release asset API; the Actions artifact digest and the release
ZIP digest are **different**. For a release, verify the release tag resolves
to the exact SHA and read the original successful run ID from the release
notes/receipt. Example on the authenticated download computer:

```powershell
$commit = '<40-character-main-commit>'
gh api "repos/iamaman11/powershell-admin-mcp/git/ref/tags/windows-$commit" --jq '.object.sha'
gh api "repos/iamaman11/powershell-admin-mcp/releases/tags/windows-$commit" --jq '.assets[] | select(.name == "WindowsAdminMCP-offline-package.zip") | .digest'
```

Use the verified digest in the outer verification in section 2, **before**
executing any extracted script. The same receipt/commit/run checks apply to
both distributions. A release does not rely on the Actions artifact's expiry;
the updater still requires a successful main-push run with its Actions artifact.
The publisher never overwrites an asset. GitHub-level immutability additionally
depends on the repository's immutable-releases setting; do not assume it.
Check the release's `immutable` field via the GitHub Release API.

For the convenient online deployment, install machine-wide PowerShell 7
and GitHub CLI, then authenticate GitHub CLI for github.com in the intended
elevated USER account (use normal persistent gh authentication, not a transient
environment token). The preflight also checks the GitHub Actions read endpoint.
Retrieve the actual tunnel ID and runtime key from your
existing secret storage, e.g. C:\vault. Do **not** copy a previous Windows
DPAPI file. No vault format or secret path is assumed, and the installer
does not scan the vault or read its contents. Stop the previous client using
the same tunnel ID before connecting the new PC.

After section 2 verifies the outer bundle and receipt, run in that console:

```powershell
& $installer -Action Preflight -PackagePath $package -ExpectedSha256 $receipt.sha256 -ExpectedCommit $commit -TunnelId '<actual tunnel ID>' -NetworkMode INTERNET
& $installer -Action Deploy -PackagePath $package -ExpectedSha256 $receipt.sha256 -ExpectedCommit $commit -TunnelId '<actual tunnel ID>' -NetworkMode INTERNET
```

Preflight is optional and read-only; Deploy repeats the same checks, runs
the existing Verify → Install → configure → Prepare → start path and prompts
for the runtime key using the existing secure local prompt. Use STANDARD
explicitly instead of INTERNET when ordinary Windows connectivity supports
the OpenAI Tunnel. Deploy never configures the independent INTERNET app.
TRIAL_STARTED confirms service/startup registration, not external tunnel
readiness. Use the existing status/doctor/check-client and external client
checks in section 5, then Accept separately. If Deploy stops after Install,
do not run it again: read the manifest, service/task and resume only the
confirmed unfinished canonical step (sections 3–5). No automatic replay.
The manual offline path below remains available without GitHub CLI on
the target; configure persistent gh authentication before using the updater.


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
  GitHub Actions, or use the commit-pinned GitHub Release described below. The outer GitHub artifact ZIP has an independent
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

`configure` encrypts the key locally with machine-scope DPAPI (`LocalMachine`)
under the protected ProgramData configuration directory (SYSTEM and Administrators ACL). `Prepare` configures the existing **Automatic** SCM start and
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
