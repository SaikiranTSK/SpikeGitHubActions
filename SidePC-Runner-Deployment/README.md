# Side PC runner lifecycle workflow

This is a repository-scoped installation, not an organization runner group.
The runner name is the Side PC machine environment variable `TAF_SUT_NAME`,
read during remote preflight. If it differs from the inventory name, the
workflow logs a note and still uses `TAF_SUT_NAME`. The install stops, with
nothing changed, if it is missing or not a valid name. The runner's custom
labels are only the runner name and the Side PC host FQDN from the inventory
`host` (for example `INGBTCPIC5DT152.code1.emi.philips.com`, matching the
Jenkins node label). The install also stops if a registered runner already
uses the inventory name, the runner name or the host label. The workflow
serializes requests and never removes or replaces existing runners.

The workflow is `.github\workflows\sidepc-runner-lifecycle.yml` (**Side PC
runner lifecycle**). Select a Side PC and an action. Only `install` is
implemented today; `update` and `uninstall` will be added later as further
`action` options. No GitHub environment is used. The
deployment script `deploy-sidepc.ps1`, its tests and the inventory live in
`SidePC-Runner-Deployment`; the workflow uses the existing installer in
`GitHub-Runner-Client`. No credentials are stored in the repository. The
workflow must be merged to `main` before it can be dispatched.

For the separate read-only connectivity checks, see `CONNECTIVITY-CHECK.md`
and `.github\workflows\sidepc-readiness.yml`.

### Dedicated Bhargava HTTP Kerberos installation

`.github\workflows\bhargava-http-kerberos-install.yml` uses the existing
deployment script in strict Bhargava mode. It requires the exact approved
Bhargava inventory entry and explicitly selects `Kerberos` over HTTP 5985;
it never falls back to Negotiate or NTLM. The inventory username and
`SIDEPC_PASSWORD` must be a working domain account. Kerberos requires working
domain/KDC connectivity, DNS, a valid HTTP SPN and appropriate domain trust.
Run [45816030802](https://github.com/philips-internal/STA-jenkinsToGithubActions/actions/runs/45816030802)
reached TCP 5985 and pinned the hostname, but Kerberos failed with
`0x80090311` ("your domain isn't available"); the precise underlying cause
has not been established. A subsequent read-only
[Code Hub check](https://github.com/philips-internal/STA-jenkinsToGithubActions/actions/runs/46121454329)
returned Kerberos and LDAP DNS SRV records, but domain controller discovery
failed with `ERROR_NO_SUCH_DOMAIN`; that runner reported `WORKGROUP`. This
does not identify the cause of the earlier failure or establish KDC
reachability, clock synchronization, SPN ownership, trust or credentials.

If opening the strict Kerberos session fails, the workflow runs read-only
diagnostics on the same Code Hub runner: domain membership, DNS SRV lookups,
domain-controller discovery and a bounded TCP sample on ports 88 and 389.
It prints the runner's UTC time but does not measure domain-controller clock
skew, test UDP, obtain tickets, or validate credentials, SPN ownership or trust.
Results are observations, not proof of the root cause. The installation still
fails, and these checks do not change the Side PC or network settings.

The strict path repeats the runner-list check after remote preflight, hashes
the staged installer before requesting a registration token, rechecks the
remote preconditions and hashes before execution, and attempts to remove its
owned staging directory. Protect `C:\STA-Runner-Setup` and its parents from
untrusted writes and reparse points. Interruption or uncertain staging can
leave files or a partial installation; investigate before retrying. The
existing runner directory and service remain stop conditions, never removal
targets. The earlier diagnostic reported both already present on Bhargava.
This workflow requires a first attempt on `main`; a new unmerged workflow cannot
be dispatched. The actual Kerberos connection and full install remain unverified.

## Flow

Dispatch on `main` -> verify both initiators are repository administrators ->
Code Hub Windows 2025 runner (`philips-code-hub`, `servercore-2025`) ->
approved inventory entry -> no matching GitHub runner -> PGN address check and
hostname pin -> inventory-configured WinRM to the Side PC -> remote preflight
(matching reported computer name, elevated admin, no `C:\actions-runner`,
no `actions.runner.*` service; otherwise stop) ->
stage installer -> registration token -> install service -> verify service running.

## Prerequisites

1. Use an approved, scoped deployment account rather than a fleet-wide shared
   administrator password. Rotate any previously disclosed password.
2. Add the repository secrets `SIDEPC_PASSWORD` (password of
   the inventory `username`) and `RUNNER_REGISTRATION_PAT` (repository
   Administration read/write, authorized for the organization). People able to
   modify trusted workflow code can potentially expose repository secrets;
   protect `main` and restrict who can change workflows.
3. Complete the inventory entry: `approved: true` (owner decision), a fully
   qualified `host`, `username`, `winrmPort`, `winrmTransport`,
   `winrmAuthentication` (HTTP requires Kerberos) and `pgnAddress`, the IPv4
   address of the Side PC allowlisted on PGN for Code Hub. A Side PC hostname
   can resolve to several addresses (for example a room network address that
   is not allowlisted). The workflow requires `pgnAddress` to be one of the DNS
   answers, checks the WinRM port on it, then pins the hostname to it in the
   ephemeral runner's hosts file so Kerberos still uses the hostname. The pin
   is removed at the end. The workflow fails if any of these steps fail.
4. Code Hub must reach the domain KDC/DNS for Kerberos, and the runner process
   must be allowed to update its hosts file.
5. Confirm the installer package and runner version are approved. The current
   installer defaults to 2.337.0 and downloads it from github.com on the Side
   PC. Only `install.cmd` and `install.ps1` are copied.

### Bhargava HTTP Negotiate exception

The optional `bhargava-http-negotiate` connection is restricted to the approved
Bhargava inventory entry, its documented PGN address and HTTP port 5985; other
targets and the default `inventory` selection retain their existing settings.
It uses repository secrets `SIDEPC_USER` and `SIDEPC_PASSWORD`. It temporarily
adds only Bhargava's FQDN to the Code Hub runner's TrustedHosts if necessary,
then attempts to restore its original value and remove the hosts pin. The
runner must permit those changes. The workflow fails if cleanup fails and will
not overwrite a concurrent TrustedHosts change. Abrupt termination or other
jobs modifying those machine-wide settings can prevent cleanup; inspect and
repair the runner before reuse. The lifecycle concurrency group does not
serialize other workflows.

HTTP Negotiate can use Kerberos or NTLM, and does not independently verify the
server. The remote computer-name check is not independent proof of identity.
A successful diagnostic does not identify which protocol was used.
The user stated the HTTP diagnostic was approved, but before **installation**,
security and the SidePC owner must separately approve transmitting a real
short-lived registration token over this session and review endpoint logging,
transcripts, memory and command-line exposure. The PAT stays on Code Hub;
the registration token goes to the remote host. After this separate approval,
set repository secret `SIDEPC_HTTP_NEGOTIATE_INSTALL_AUTHORIZED` to `true`.
This is an operator assertion, not automatic proof of approval.

The diagnostic established a remote administrator session and temporary copy,
not actual token delivery, installation or SidePC outbound HTTPS access. The
last observed Bhargava state included an existing runner directory and service:
the installer must stop until those are investigated and removed through the
approved process. Do not bypass preflight or remove them with this workflow.

## Run and verify

Select **Side PC runner lifecycle** on `main`, choose the Side PC and `install`.
The workflow stages the
two installer files under `C:\STA-Runner-Setup\<run-id>-<attempt>` on the Side
PC, then installs into `C:\actions-runner` as a Windows service. Staging files
remain for inspection. The work directory defaults to
`C:\actions-runner\_work`. The PAT stays on the Code Hub runner; a one-hour
registration token is generated after remote preflight and passed to the target.

The workflow rejects unapproved names, existing matching repository runners,
any Actions runner service on the target, and any existing
`C:\actions-runner` directory. Success means the installer exited with code 0
and the runner's Windows service is running; the workflow does not wait for
GitHub to report the runner Online. Check **Settings > Actions > Runners** to
confirm it is Online. An online runner is not proof GUI tests work: verify
the logged-in user session, network shares, hardware and a representative test.
Prevent Jenkins and GitHub Actions from using the same Side PC simultaneously.

The existing installer passes the registration token on the command line.
Process inspection, remote PowerShell logging or transcripts may expose it.
Review logging, endpoint access and secret redaction with security before use;
masking is not guaranteed. Never publish sensitive logs.

## Existing or failed installation

Drain jobs and coordinate a maintenance window. Use GitHub's documented
removal process and the existing `uninstall.cmd` with a fresh removal token.
Confirm the GitHub registration and Windows service are gone. Only after
checking the contents and preserving any needed data, remove the old
`C:\actions-runner` directory using the approved procedure. Deleting only a
service or only a GitHub entry does not remove all installation state. The
workflow deliberately does not perform cleanup, replace a registration, or
retry partial installations automatically.

GitHub reference: https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/remove-runners
