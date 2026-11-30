# Side PC install service

This is a **prototype**; the lifecycle extension has not been verified
end-to-end on a Side PC. Do not deploy it to production until the update and
uninstall paths and recovery have been validated on an approved test machine.
It is separate from the existing `SidePcEndToEndTest` service. One installation
was verified for `Blackeye_BLR` using the service hosted on Kanava; a different
host, account and target must be validated independently.
The local service installer now requests `--disableupdate` for new runners.
This does not change existing runners or the deployed service. GitHub may stop
sending jobs to a runner that is not updated within 30 days of a new release,
and critical security updates can have a shorter deadline. Do not deploy this
change without an operational update process and a plan to meet those deadlines.
The workflow publishes a request; the service polls GitHub and connects to the
Side PC with Kerberos WinRM. A successful workflow run means request
publication, not successful installation.

## Read-only Side PC diagnostics

This feature is disabled until explicitly configured on the service host. It
has not been verified end-to-end. After review and merge, an operator must
upgrade the service on Kanava with the matching inventory, `install-service.ps1`,
`sidepc-diagnostic-service.ps1`, `sidepc-diagnostic-commands.ps1` and
`sidepc-diagnostic-storage.ps1`, preserving the existing journal and following
the lifecycle upgrade procedure below. Merging alone does not deploy the service.
The service creates `diagnostics-start.txt` on its first start and ignores
earlier requests.

The service uses its existing local `winrm_username` and `winrm-password.txt`;
the GitHub Actions `SIDEPC_PASSWORD` secret does not configure that file.
Do not paste credentials into settings, reports or workflow inputs. For each
target, separately verify and authorize the inventory FQDN, the expected
hostname and ownership of the Kerberos HTTP SPN. Kerberos authenticates the
FQDN/SPN, not a pinned IP. DNS changes can redirect a connection; TCP survey
approval or a successful TCP check is not authorization or identity proof.

Add a `diagnostics` property to the existing protected `settings.json`, leaving
its other properties unchanged. This illustrative entry is not an approval:

```json
{
  "winrm_username": "<existing-domain-account>",
  "diagnostics": {
    "enabled": true,
    "targets": [
      {
        "name": "<exact-inventory-name>",
        "fqdn": "<reviewed-inventory-fqdn>",
        "expected_hostname": "<reviewed-short-hostname>",
        "approved": true
      }
    ]
  }
}
```

Only a unique configured inventory name with a matching FQDN, expected first
hostname label and boolean approval is contacted. Every other selected inventory
entry is reported as skipped; no install-approval flags are changed. The
service connects with Kerberos over HTTP port 5985, checks the authenticated
remote hostname before running the fixed commands, and records command or
connection errors. It never falls back to another authentication method.

Create `C:\ProgramData\SidePcInstallService\diagnostic-results` on Kanava and
review the ACLs of the directory, its parents and service files. The service
identity needs write/delete access and the Kanava runner needs read access.
The service and runner share a trusted management-host boundary: a privileged
runner, LocalSystem, and host administrators can modify reports and service
files regardless of ordinary read-only ACLs. The actual runner account has not
been verified. Restrict host access and review report readers before enabling.
Reports contain machine configuration and are uploaded as repository Actions
artifacts, accessible to users with artifact access. Protect `main` and restrict
workflow dispatch; there is no environment approval gate. Both workflow
initiators must be repository administrators.

After setup, dispatch **Request Side PC diagnostics** on `main` with `ALL` or
one exact inventory name. The successful request run means only publication.
Wait for commit status `sidepc-diagnostics/<request-run-id>` to show completion;
failure can still mean a report is ready with per-target errors. Then dispatch
**Retrieve Side PC diagnostics report** on `main` with that request run ID.
Download the `sidepc-diagnostics-report-<request-run-id>` artifact from the
retrieval run. If the service cannot create a report, the status reports the
failure and retrieval fails rather than returning an empty report. Service
interruptions and the 45-minute worker timeout are not retried automatically.
Local reports and abandoned report temporary files older than seven days are
removed on the service's next periodic cleanup (every six hours while running);
GitHub artifacts have a seven-day retention setting.

## Prerequisites

- The workflow is on `main` in `philips-internal/STA-jenkinsToGithubActions`.
- A designated Windows management PC, a Windows administrator on that PC, the
  .NET 9 runtime or a compatible later runtime, and network access to GitHub
  and the Side PCs. The host need not be Kanava or Bhargava.
- An IT-approved protected plaintext credential arrangement. Review service
  configuration, file and parent-directory ACLs before adding secrets. Other
  LocalService processes must not be able to read secrets or write the journal.
- A GitHub fine-grained PAT restricted to the repository, authorized for the
  organization, with Actions, Contents and Pull requests **read**,
  Administration **read and write**, and Commit statuses **read and write**. The workflow's
  `GITHUB_TOKEN` also needs statuses write. A single token can be used in the
  three files below for this test; separate tokens are preferable later.
- The PAT is stored on the service host, not as a GitHub Actions secret.
  `SidePC_Service_GitHub_Token` is a token name, not a required secret name;
  another authorized PAT can be used. The workflow uses its own `GITHUB_TOKEN`.
- One WinRM account and password that work for the target. Inventory supplies
  target hostnames and may include usernames; the service uses the **one**
  username and password configured below, not per-target inventory logins.
  Verify the inventory mapping before use.

Do not paste tokens or passwords into chat, screenshots, command history or
source files. The following private prompts read masked values; use them only
in an approved, non-transcribed administrator session.

## Setup on a management PC

Copy the updated separate-service ZIP to `C:\Temp\sidepc-install-separate.zip`. Open
Windows PowerShell **as administrator**, and run the following blocks in order.
Stop if any command fails; do not overwrite an existing service or folder. When
moving from an existing host, follow **Moving to a different host** below and
transfer the journal before starting this service.

### 1. Create a protected directory and extract

```powershell
$ErrorActionPreference = 'Stop'
$root = 'C:\ProgramData\SidePcInstallService'
if (Test-Path -LiteralPath $root) { throw 'Service folder already exists; inspect it first.' }
if (Get-Service -Name SidePcInstallService -ErrorAction SilentlyContinue) { throw 'Service already exists; inspect it first.' }
New-Item -ItemType Directory -Path $root | Out-Null
icacls $root /inheritance:r
if ($LASTEXITCODE -ne 0) { throw 'Could not remove inherited permissions.' }
icacls $root /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-19:(OI)(CI)RX'
if ($LASTEXITCODE -ne 0) { throw 'Could not set service folder permissions.' }
Expand-Archive -LiteralPath 'C:\Temp\sidepc-install-separate.zip' -DestinationPath $root
```

Inspect the root, extracted binaries and scripts with `icacls`, including
explicit child entries and relevant parent delete/replace rights. Only trusted
administrators and SYSTEM should be able to modify them. Do not proceed if an
untrusted identity can replace the service files.

### 2. Register the new service

```powershell
sc.exe create SidePcInstallService binPath= "$root\publish\InstallService.exe" start= demand obj= "NT AUTHORITY\LocalService"
if ($LASTEXITCODE -ne 0) { throw 'Service registration failed.' }
sc.exe sidtype SidePcInstallService unrestricted
if ($LASTEXITCODE -ne 0) { throw 'Service SID configuration failed.' }
if (-not [System.Diagnostics.EventLog]::SourceExists('SidePcInstallService')) {
    New-EventLog -LogName Application -Source SidePcInstallService
}
```

### 3. Prepare the journal and empty credential files

```powershell
$serviceSid = (New-Object System.Security.Principal.NTAccount('NT SERVICE', 'SidePcInstallService')).Translate([System.Security.Principal.SecurityIdentifier]).Value
$serviceGrant = "*${serviceSid}:R"
$journalGrant = "*${serviceSid}:(OI)(CI)M"
$journal = Join-Path $root 'journal'
New-Item -ItemType Directory -Path $journal | Out-Null
icacls $journal /inheritance:r
if ($LASTEXITCODE -ne 0) { throw 'Journal ACL setup failed.' }
icacls $journal /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' $journalGrant
if ($LASTEXITCODE -ne 0) { throw 'Journal ACL setup failed.' }
$credentialNames = @('github-token.txt', 'runner-admin-token.txt', 'status-token.txt', 'winrm-password.txt')
foreach ($name in $credentialNames) {
    $file = Join-Path $root $name
    New-Item -ItemType File -Path $file | Out-Null
    icacls $file /inheritance:r
    if ($LASTEXITCODE -ne 0) { throw "ACL setup failed for $name." }
    icacls $file /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' $serviceGrant
    if ($LASTEXITCODE -ne 0) { throw "ACL setup failed for $name." }
}
```

Inspect the ACL of each empty file and the journal with `icacls`. Confirm that
the service SID can read each file and write the journal, and unrelated
LocalService processes cannot. Resolve any unexpected access before entering
credentials. Never delete the journal: it prevents re-execution after restart.

### 4. Configure the username and credentials

Enter the domain username when prompted. This is the single WinRM account used
for every target:

```powershell
$user = Read-Host 'WinRM username (DOMAIN\account)'
if ([string]::IsNullOrWhiteSpace($user)) { throw 'Username is required.' }
@{ winrm_username = $user } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'settings.json') -Encoding UTF8
```

Enter the combined PAT and then the WinRM password at the masked prompts:

```powershell
function Read-PrivateValue([string] $prompt) {
    $secure = Read-Host $prompt -AsSecureString
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr); $secure.Dispose() }
}
$token = Read-PrivateValue 'GitHub fine-grained PAT'
if ([string]::IsNullOrWhiteSpace($token)) { throw 'Token is required.' }
foreach ($name in @('github-token.txt', 'runner-admin-token.txt', 'status-token.txt')) {
    [IO.File]::WriteAllText((Join-Path $root $name), $token, [Text.UTF8Encoding]::new($false))
}
Remove-Variable token
$password = Read-PrivateValue 'WinRM password'
if ([string]::IsNullOrEmpty($password)) { throw 'Password is required.' }
[IO.File]::WriteAllText((Join-Path $root 'winrm-password.txt'), $password, [Text.UTF8Encoding]::new($false))
Remove-Variable password
```

### 5. Start and check

```powershell
Start-Service -Name SidePcInstallService
Get-Service -Name SidePcInstallService
Get-WinEvent -FilterHashtable @{ LogName='Application'; ProviderName='SidePcInstallService'; StartTime=(Get-Date).AddMinutes(-5) } |
    Select-Object -First 10 TimeCreated, Id, LevelDisplayName, Message
```

Wait for **"Install service is ready to receive new requests."** This confirms
startup and file access, not GitHub or WinRM connectivity. Dispatch a *new*
request after the ready event; requests created before first startup are ignored.

## Operation and recovery

Select **Request Side PC runner installation** on `main` and choose a SystemName
from the dropdown. It defaults to `VTP01_BLR`; `Bhargava_BLR` is also available.
Both have previously had runners, so a request must stop if existing runner
state is found. Choose a verified PC without an existing runner for an actual
initial install. Keep the workflow dropdown and service inventory in sync when
targets change. The service validates the request and remote `TAF_SUT_NAME`,
and refuses existing runner state. It processes requests serially and reports
the result in commit status `sidepc-install/<workflow-run-id>`.
If the management host is also the target, WinRM self-connection and target
identity must be verified separately.

The service generates a short-lived registration token and passes it to
`config.cmd` on the target command line; process inspection and PowerShell
logging may expose it. Protect the trusted `main` branch, workflow, service
files and inventory. Do not run multiple service instances across machines:
the mutex and journal are local.

An interrupted installation is marked `error` on restart and is not retried.
Investigate the target and GitHub registration before retrying; partial installs
can leave files or registrations. Status reporting may be delayed when GitHub
is unavailable. Workflow re-runs are unsupported; dispatch a new request.
The previous probe service and its credentials are separate; remove temporary
probe credentials and revoke its test token when no longer needed.

## Lifecycle prototype

The source contains separate `sidepc-update-request.yml` and
`sidepc-uninstall-request.yml` workflows and service handlers. The existing
install-only service cannot process these requests until the management host
is upgraded with the matching scripts, runner client and inventory. The
previously shared install-only ZIP does not contain this lifecycle extension;
build and review a matching package before upgrading the host.
Dispatch access effectively grants the ability to invoke privileged WinRM
operations on inventory targets. Restrict repository and workflow dispatch
permissions, protect `main`, and arrange any required approval controls before
deployment. The checkbox is an operator acknowledgment, not authorization.

The management host needs Pull requests read and GitHub API access. The target
needs Kerberos WinRM, elevated access and, for update, access to the official
GitHub runner release download. Stop the service and preserve its entire
journal before upgrading. Copy `install-service.ps1`,
`deploy-service-sidepc.ps1`, `lifecycle-sidepc.ps1`, `lifecycle-target.ps1`,
`runner-version-gate.ps1`, `sidepc-inventory.json` and the matching
`GitHub-Runner-Client\install.ps1` under the protected service root. Verify
their ACLs, then restart one instance only. The new
`lifecycle-start.txt` watermark ignores lifecycle requests created before the
first start of this version. Preserve it together with `start.txt` and every
record during future host moves.

For either workflow, select the exact inventory SystemName and explicitly
confirm the maintenance window. The operator must prevent **both Jenkins and
GitHub** from starting work on the PC throughout the operation. GitHub's
`busy` check is a snapshot, not a reservation: a job can be assigned after
the check. The service processes requests serially but cannot enforce the
operator's maintenance window across schedulers or management hosts.

The update path requires a merged `runner-update-<version>` pull request that
modified the pinned installer version, is in current `main` history and whose
merge commit contains that version. It refuses equal/newer target versions
and requires the target's `.runner` configuration to have `DisableUpdate`
enabled. It checks the official Windows x64 release SHA-256, stages the package,
stops the service and replaces its `bin` and `externals` directories without
re-registering the runner or moving `_work`. Existing binaries are retained as
`bin.previous-<run-id>` and `externals.previous-<run-id>` inside the runner
folder. Updates currently require a LocalSystem runner service; other service
accounts are rejected. The staged binary folders inherit the protected backup
directory's ACL rather than preserving the original binary folder ACL.
Service configuration, runner registration and labels are not
recreated. The service is started only after the new binaries are in place.
GitHub online status is checked, but a representative workload must still be
tested. This in-place update implementation is a prototype and has not been
validated against all runner layouts or service configurations.

The uninstall path requires a matching online, idle registration, target
identity, expected `C:\actions-runner` service and `_work` path. It disables
and stops the service, copies `_work` to
`C:\actions-runner-backups\run-<run-id>\_work`, and compares directory names,
file lengths and SHA-256 hashes before unregistering. It refuses reparse
points in `_work`. It verifies GitHub registration and service removal before
moving the remaining installation folder to the same protected backup
directory as `installation`; it does not delete the user's files. The copied
backup inherits restrictive backup permissions rather than preserving the
source ACLs; alternate data streams and other metadata are not hash-verified.
Review backup access, available disk space and retention before use.

A green workflow run only publishes the request. Check the commit status
`sidepc-update/<run-id>` or `sidepc-uninstall/<run-id>` and the service event
log. No lifecycle operation is automatically retried after failure or service
interruption. A failure may leave the service disabled, binaries partially
swapped, a runner unregistered or a backup partially copied. Retain the
journal, request directory and original files; inspect the target, service,
GitHub registration and last logged phase before a manual recovery or a new
request. Do not blindly start the service or remove backups. The uninstall
removal token is passed to `config.cmd` and can be visible to process inspection
or PowerShell logging.

Existing runners, including Blackeye, are not changed by the installer update.
They must be separately reconfigured with `--disableupdate` in a planned
maintenance window before this update path can operate. Reconfiguration can
change runner registration and service settings; do not assume editing the
local `.runner` file alone changes GitHub's server-side policy. The team must
establish a safe reconfiguration procedure and meet GitHub's update deadlines.

## Moving to a different host

The journal and startup watermark are local. Starting a new host with an empty
journal can replay old requests. Keep **exactly one** install service active.

1. Stop submitting requests. On the old host, wait for any active installation
   and status reporting to finish. Inspect journal records and GitHub statuses;
   investigate any pending or interrupted request and target state before
   proceeding. Do not remove or edit journal records.
2. Stop and disable `SidePcInstallService` on the old host. Confirm it is stopped
   and will not restart automatically. Keep it disabled throughout the move.
3. Use a protected, IT-approved transfer method to copy the entire old
   `C:\ProgramData\SidePcInstallService\journal` directory, including
   `start.txt` and all journal files. Do not transfer the old credential files.
   Record file names and SHA-256 hashes on the old host and verify the copy on
   the new host. Retain the old journal as a protected backup.
4. Perform setup steps 1–4 on the new host, but **do not start the service**.
   After step 3, copy the verified journal contents into its empty protected
   journal directory. Preserve the directory's service-SID ACL; verify all
   transferred file names and SHA-256 hashes, and ensure the service SID can
   read and modify them. Do not replace the journal with an empty one.
5. Create or select an authorized PAT with the permissions above and enter it
   privately during step 4, along with a suitable WinRM account and password.
   Do not post credentials or put them in the ZIP or workflow.
6. With the old service still stopped and disabled, perform step 5 on the new
   host. Check the ready event, GitHub access and WinRM access to a chosen
   target. Dispatch a new request only after reviewing existing runner state.
   The workflow's successful completion is not the installation result.
7. After confirming the new host works and no old instance can run, revoke the
   old PAT in its owner's GitHub settings if it is no longer needed. Revocation
   affects every other service using that PAT. Remove the old protected token
   and password files only under the organization's approved retirement
   procedure; retain the journal. Revoking a PAT is not the same as deleting a
   GitHub Actions secret or removing a runner registration.

For step 2, once no request is in flight, run on the old host:

```powershell
Set-Service -Name SidePcInstallService -StartupType Disabled
Stop-Service -Name SidePcInstallService
Get-Service -Name SidePcInstallService
```

For step 3, run this on the old host after it is stopped and save the output
securely for comparison with the new host:

```powershell
$journal = 'C:\ProgramData\SidePcInstallService\journal'
if (-not (Test-Path -LiteralPath (Join-Path $journal 'start.txt'))) {
    throw 'Journal watermark is missing; stop and investigate.'
}
Get-ChildItem -LiteralPath $journal -File |
    Sort-Object Name |
    ForEach-Object { [pscustomobject]@{ Name = $_.Name; SHA256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash } }
```

After transferring the files in step 4, run the same hash command on the new
host and compare **every** name and hash. Transfer contents, not the old
directory's ACL; inspect the destination directory and each file for
unexpected explicit permissions or missing service-SID access. Do not start the
new service until the journal matches and its ACLs are verified.

The currently published workflow's pending status may say “Awaiting Bhargava
install service”; that is an old fixed label, not the actual management host.
