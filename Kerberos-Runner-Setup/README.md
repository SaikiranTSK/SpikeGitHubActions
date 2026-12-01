# Standalone Kerberos runner installation

This is a new, independent [workflow](../.github/workflows/kerberos-runner-install.yml)
with its own [installer](install-runner.ps1), [target policy](approved-targets.json)
and [offline tests](install-runner.Tests.ps1). It does not call any existing deployment
workflow, installer or inventory. It installs one **repository-scoped Windows
x64 runner** as **NETWORK SERVICE**, named after the approved target, with its
FQDN as a custom label. It does not configure GUI logon or change existing runners.

## One-time setup

1. Review `approved-targets.json` with the PC owner. Bhargava's known FQDN is
   provided, but `approved` is deliberately `false` until installation and the
   network route are authorized. Confirm the hostname still identifies that PC,
   then set `approved: true` through reviewed code. The repository must exactly
   match the destination repository (initially `SaikiranTSK/SpikeGitHubActions`).
2. Provide an **approved Windows bootstrap runner** with Windows PowerShell 5.1,
   WinRM client support and a domain/trust configuration supporting Kerberos.
   Set repository variable `KERBEROS_BOOTSTRAP_LABELS` to its JSON label array,
   for example `["self-hosted","Windows","X64","kerberos-bootstrap"]`.
   Without the variable, that example is the required label set; jobs wait until
   a matching runner is available. Code Hub is usable only if it meets these
   requirements. An approved domain-connected management runner is also valid.
   Do not put the bootstrap label on the PC being installed.
3. Configure GitHub environment **`kerberos-runner-install`** with required
   reviewers, prevent self-review where supported, and allow deployment from
   protected `main` only. Restrict workflow/config changes and Actions dispatch
   permissions. Environment protection must be configured by an administrator;
   naming an environment in YAML alone does not enforce approval.
4. Add these **environment secrets**:
   `KERBEROS_USERNAME` (`DOMAIN\deployment-account` or domain UPN),
   `KERBEROS_PASSWORD`, and `RUNNER_ADMIN_TOKEN` (fine-grained token restricted
   to this repository with Administration read/write and required organization
   authorization). The domain account needs remote administrator access on
   approved PCs, not domain administrator rights. Do not use personal passwords
   or place credentials in workflow inputs.
5. Set repository variables `KERBEROS_RUNNER_VERSION` and
   `KERBEROS_RUNNER_SHA256` to an approved Actions runner release and the
   published **Windows x64** SHA256 checksum, verified through your approved
   package review process. The bootstrap downloads the package over HTTPS;
   both bootstrap and target verify the pinned checksum. No version or checksum
   is silently selected.

## Network and target prerequisites

The actual **bootstrap runner**, not just the laptop over VPN, must resolve the
target FQDN and reach its approved WinRM endpoint (HTTP 5985 or HTTPS 5986).
Kerberos additionally needs usable domain DNS/DC discovery, KDC reachability
(normally TCP/UDP 88), correct clocks, HTTP SPN ownership and domain trust.
Have the domain/network team confirm the complete required AD traffic, rather
than treating a two-port check as sufficient.

The previous Code Hub attempt reached WinRM 5985 but failed Kerberos with
`0x80090311`; DC connectivity remains unverified. Requested firewall access is
not proof that access was granted. Verify the allowlists from the selected
bootstrap network to the target **and** required domain services. PGN is not
mandatory: use any explicitly approved route that supports these requirements.
This workflow uses normal DNS and never pins addresses, edits TrustedHosts,
enables Basic/NTLM, changes SPNs, opens firewalls or bypasses certificate checks.
If DNS chooses an inaccessible route, have its owner fix DNS/routing or use an
approved bootstrap location; do not switch to connecting by IP.

The target needs elevated 64-bit PowerShell remoting already enabled through the
approved administration process. Kerberos authenticates the FQDN and protects
WinRM messages even on HTTP; HTTPS also requires a trusted matching certificate.
`C:\actions-runner` must not exist, and no Actions runner service or listener/
worker process may already be present. Other non-running portable runner
directories cannot be automatically discovered: the PC owner must check those.
Existing Bhargava runner state has previously been observed; investigate and
remove it only through the separately approved removal process before using
this installer. It never replaces a registration or removes old installations.

The target's NETWORK SERVICE identity needs outbound HTTPS 443 to GitHub's
[self-hosted runner endpoints](https://docs.github.com/en/actions/reference/runners/self-hosted-runners#communication-requirements).
The bootstrap needs HTTPS access to api.github.com and the Actions runner
release download/redirect endpoints. No credential delegation/CredSSP or SMB
double hop is used: the bootstrap downloads and copies the archive over WinRM.

## Run

Merge the standalone files to `main`, then select **Actions > Standalone
Kerberos runner installation > Run workflow**. Choose `Bhargava` and **Validate**
first. This checks approval, existing GitHub registrations, a real Kerberos
session, remote hostname, administrator access and existing runner state.
Validate makes no target changes, downloads no package and creates no
registration token. Remoting/security audit logs may still be written by Windows.
It does not prove outbound GitHub access or complete installation readiness.

After review, dispatch **Install** and type the exact target name in
`confirmation`. A fresh run is required; reruns are rejected. The workflow
rechecks registrations and target state, verifies package integrity before
requesting a short-lived registration token, installs the service, and verifies
it is running. Confirm **Online** in **Settings > Actions > Runners**, then run
an approved representative job. GUI tests may require a separately designed
interactive session; NETWORK SERVICE does not supply one.

The admin token stays on the bootstrap. Only the short-lived registration token
goes to the target. It is masked in Actions and supplied to runner configuration
through `ACTIONS_RUNNER_INPUT_TOKEN`, not a command-line argument or saved file.
Endpoint administrators, process memory, PowerShell script-block logging and
transcripts can still expose credentials/tokens: review logging and retention
with security. Installer output is not published on failure. Never upload
target diagnostic logs without reviewing them for secrets.

Temporary archive cleanup is attempted and cleanup failures fail the job.
Cancellation, connection loss, or failed service setup can leave staging or
`C:\actions-runner` and a GitHub registration behind. Inspect both the PC and
GitHub before a new dispatch; partial installation is deliberately not deleted
or rolled back automatically. Serialize other management tools externally;
the concurrency group only covers this new workflow.

## Later test PCs

Add a unique target entry with its owner-verified FQDN, `approved: true` and
approved WinRM transport/port. Use HTTP/5985 or HTTPS/5986 only. Keep the
bootstrap route and domain account scoped to those targets; use a different
protected environment/secret set if a different trust boundary requires it.
Dispatch the new exact `name`; no workflow/script edits are needed.

## Offline tests

From the repository root in Windows PowerShell, using the existing Pester module:

```powershell
Invoke-Pester .\Kerberos-Runner-Setup\install-runner.Tests.ps1
```

Tests mock remoting, downloads, token creation and service installation. They
do not contact Bhargava or change network/infrastructure configuration.
