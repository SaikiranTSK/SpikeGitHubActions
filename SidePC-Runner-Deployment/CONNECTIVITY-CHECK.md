# Side PC connectivity check

This manual, read-only workflow checks both WinRM hops from a Windows
GitHub-hosted runner through Bhargava to an approved target. It checks DNS,
TCP connectivity, authentication, bridge identity, target elevated
administrator access and machine-level `TAF_SUT_NAME`.
It does not generate runner tokens, install software or intentionally change
the target's files or configuration. WinRM creates a remote session and may
produce normal operating-system and security audit logs. Results and the first
failure appear in the job log and step summary. It stops after the first
failed check.

## Prerequisites

1. IT must approve a **Windows GitHub-hosted runner** with private routing,
   DNS, firewall and authentication access to Bhargava
   (`INGBTCPIC5DT152.code1.emi.philips.com`), and approve Bhargava as a
   bridge to the target. Set repository variable `SIDEPC_HOSTED_RUNNER_LABEL`
   to its label. The job rejects self-hosted and non-Windows runners.
2. Configure the `sidepc-connectivity-check` GitHub environment with the secret
   `SIDEPC_PASSWORD`, and environment variables
   `SIDEPC_WINRM_PORT`, `SIDEPC_WINRM_TRANSPORT` (`https` or `http`) and
   `SIDEPC_WINRM_AUTHENTICATION` (`Kerberos` or `Negotiate`). Use settings
   approved by IT; HTTP requires Kerberos and Negotiate requires HTTPS.
   HTTPS uses normal certificate validation: no validation bypass is provided.
   Kerberos additionally requires appropriate domain/DNS/KDC connectivity
   from the relevant machine; network reachability alone does not establish it.
   Add environment variable `SIDEPC_BRIDGE_USERNAME` and secret
   `SIDEPC_BRIDGE_PASSWORD` for an account authorized for Bhargava WinRM.
   Set `SIDEPC_BRIDGE_WINRM_PORT`, `SIDEPC_BRIDGE_WINRM_TRANSPORT`, and
   `SIDEPC_BRIDGE_WINRM_AUTHENTICATION` to its IT-approved settings using the
   same transport and authentication rules. Both hops need their own
   credentials and independently verified authentication. The target
   credential is transmitted to the trusted bridge over the authenticated
   PowerShell remoting session for the second hop; it must not be logged.
   Do not expose WinRM publicly.
3. Protect `main`, the workflow, scripts, inventory and environment. Restrict
   environment deployment branches to `main`, protect the environment secrets,
   and configure reviewers as appropriate. Confirm these controls are available
   under the repository's GitHub plan and organization policies. Users with Write
   may still see or start a workflow; the authorization job checks both the
   original and rerun initiators for repository admin permission and fails
   closed if the GitHub API cannot verify them. This is not a substitute for
   protecting workflow code and environment secrets against other workflows.
4. Review the inventory entry's SystemName, hostname and WinRM `username`,
   then set `approved` to `true` through the repository's normal review
   process. Add a `username` string to each entry before using it. Spreadsheet
   mappings can be stale; do not approve an unreviewed entry.

The job uses the automatically provided `GITHUB_TOKEN` to query the triggering
users' effective repository permissions. If organization policy or token
permissions prevent that API call, it fails before accessing credentials or
the Side PC; do not bypass the check. Repository admins can also change the
workflow and environment, so their access must be governed separately.

## Run

After merging the workflow into `main` and completing the prerequisites, select
**Check Side PC connectivity** in Actions, enter the exact approved SystemName,
and approve the environment deployment if required. The hosted runner connects
to Bhargava; Bhargava connects only to the inventoried target hostname.

An unapproved or duplicate name, unreachable port, failed session, non-elevated
session, or missing/mismatched machine-level `TAF_SUT_NAME` fails the check.
DNS or TCP success alone does not prove that WinRM authentication works, and a
successful check is only a point-in-time result for that PC and runner setup.
The successful earlier test used Bhargava's self-hosted runner and does not
verify hosted runner connectivity to Bhargava or this two-hop workflow.

The installation workflow (`sidepc-runner-lifecycle.yml`) is separate and runs
on the Code Hub Windows 2025 runner. This connectivity check does not implement install,
update, uninstall, inventory search or automatic Side PC enrollment.
