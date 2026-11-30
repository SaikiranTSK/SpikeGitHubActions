# Bhargava HTTP NTLM installation

`.github\workflows\bhargava-http-ntlm-install.yml` is a separate manual
Bhargava-only installation path. It does not modify the existing lifecycle
workflow or its Kerberos-by-default policy. Its installation and NTLM transport
logic is inline in that YAML; it checks out the existing runner installer.
**Not ready for live deployment**:
the pypsrp client and full installation have not been validated against this
runner and SidePC. Review and validate the integration on an approved test
system before considering a live installation.

This uses pypsrp 0.8.1's `auth="ntlm"` provider and requires encrypted WinRM
messages over HTTP 5985; unlike PowerShell's `Negotiate`, it requests NTLM
explicitly. HTTP NTLM does **not** independently authenticate the server;
the IP, DNS, remote computer name and message encryption do not solve this.
An impersonator could receive the registration token and affect the SidePC
operations. Do not send a real token unless IT/security and the target owner
separately approve this exact installation, endpoint, runner, credentials,
token exposure and risk. Neither the diagnostic gate nor the existing HTTP
Negotiate install gate approves this operation. This workflow does not
automatically verify that approval has been obtained.

Protect `main`, workflow changes and repository secrets; the workflow uses
repository secrets without an environment approval gate. Only this repository
and `main` are allowed; both the initiating and rerun actors must be admins.
Re-runs are rejected. The workflow serializes with the existing lifecycle
workflow, but cannot serialize external deployments or other management
systems. Establish a maintenance window, ensure Jenkins and other agents do not
act concurrently, and independently confirm the PGN inventory and target.

IT must approve the runner, Python, pypsrp and its package supply chain. The
workflow uses the repository's pinned `actions/setup-python` action to obtain
Python 3.12, then installs pypsrp 0.8.1 and its dependencies into a unique
temporary virtual environment before installation secrets are exposed. Only
pypsrp itself is version-pinned; transitive dependencies are resolved by pip.
Configure and review an approved package source and credentials on the runner
before use; otherwise pip may use its default source. The setup action needs
access to its tool cache or GitHub releases, and pip needs access to the
approved source. Dependency setup fails closed if packages are unavailable.
Python warning messages are suppressed, including dependency deprecation
warnings; actual errors still fail the workflow. The HTTP NTLM server-identity
risk remains displayed as a security notice.
The workflow attempts to remove the virtual environment afterwards; runner
failure or cancellation can leave it behind.
`SIDEPC_USER` and `SIDEPC_PASSWORD` must identify the approved elevated
remoting account. `RUNNER_REGISTRATION_PAT` must have repository
Administration read and write and organization authorization where required.
It remains on the Code Hub runner; a separate short-lived token is created
only after duplicate and remote preflight checks and installer staging.
The runner and SidePC need access to GitHub. Verify that
`C:\STA-Runner-Setup` and its parents are protected against untrusted writes,
replacement and reparse points before running; the random staging folder and
hash checks do not replace ACL protection.

The workflow checks the exact approved inventory entry, DNS, TCP, repository
runner names and labels, then uses a single NTLM PSRP runspace to check
computer name, elevated administrator status, no `C:\actions-runner`, no
`actions.runner.*` service, and a valid machine `TAF_SUT_NAME`. Failed remote
preflight checks report their specific condition (computer identity mismatch,
non-administrator session, existing runner folder or service, or an unavailable
check) without printing remote exception details or command arguments. It repeats
the runner duplicate check with that name, stages the repository's
`install.cmd` and `install.ps1` with SHA-256 verification, and requests the
registration token. Before invoking `install.ps1` directly, it rechecks the
remote preconditions and staged hashes. Its runner name is `TAF_SUT_NAME`;
the FQDN is the additional custom label as in the lifecycle workflow.
Successful installation requires the matching Windows service to be running;
the operator must separately confirm GitHub reports the runner online.
Organization-level runners are not checked and duplicate checks are snapshots,
not reservations. A different actor can still change state after a check.

Files and token are sent as PSRP arguments, not interpolated into shell
commands; no token is intentionally written to workflow output or staging
files. WinRM/PowerShell logs, target memory, transcripts and process inspection
can expose the token. The existing installer passes it to `config.cmd` on the
target command line. The installer downloads its pinned runner release from
GitHub on the SidePC, registers it, and installs a LocalSystem service. It does
not use the optional dummy token. The workflow attempts to remove its staged
files and close the runspace; interrupted operations may leave files or remote
resources. Failed or interrupted installation can also leave a runner folder,
service or GitHub registration; inspect all three and the staging directory
before any retry. No automatic rollback or re-run is performed.

This separate client cannot reveal which mechanism an earlier Negotiate
connection used. Establishing that requires evidence correlated to the exact
earlier connection; an event reporting `Negotiate` is not conclusive.
See [Windows event 4624](https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/security/threat-protection/auditing/event-4624),
[WinRM security](https://learn.microsoft.com/en-us/powershell/scripting/security/remoting/winrm-security),
and [pypsrp's NTLM provider](https://github.com/jborean93/pypsrp/blob/v0.8.1/src/pypsrp/negotiate.py).
