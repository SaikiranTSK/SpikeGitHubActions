# Bhargava remoting alternatives diagnostic

`.github\workflows\bhargava-remoting-check.yml` is a manual diagnostic for
the approved Bhargava inventory entry. Each dispatch selects connectivity,
HTTP Negotiate, HTTPS Negotiate, HTTPS Basic, or PowerShell remoting over SSH
with a key. It does not install software, create registration tokens, or
register runners. It runs only on `main` in this repository and verifies both
the original and rerun initiators are repository administrators.

## Prerequisites

- This workflow uses repository secrets and no GitHub environment. Protect
  `main`, workflow changes and repository secrets; anyone who can modify
  trusted workflows can potentially expose repository secrets. There are no
  environment-level deployment branch restrictions or required reviewers.
  Administrator checks do not replace those protections.
- Obtain IT and target-owner approval for the selected diagnostic, the Code
  Hub runner, network access and credentials. The runner must have the
  `philips-code-hub` and `servercore-2025` labels, PowerShell 7 for
  authenticated checks, and permission to edit its hosts file. HTTP Negotiate
  also requires permission to change the local WinRM TrustedHosts setting.
  Confirm the inventory hostname and PGN address are current.
- Existing deployment and connectivity policy requires Kerberos over HTTP;
  HTTPS Negotiate and HTTPS Basic are diagnostic alternatives, not approved
  installer settings. HTTP Negotiate may select NTLM and does not reliably
  authenticate the server. Do not use it unless IT explicitly approves an
  exception to the HTTP policy and accepts that risk. Only after approval set
  repository secret `SIDEPC_HTTP_NEGOTIATE_AUTHORIZED` to `true`. This gate
  records an operator assertion, not an automatic policy approval.
- Negotiate and HTTPS Basic use repository secrets `SIDEPC_USER` and
  `SIDEPC_PASSWORD`. Verify the account and password are approved for the
  chosen method. HTTPS Basic requires a local account: `SIDEPC_USER` must be
  in `INGBTCPIC5DT152\username` form. A domain account cannot be assumed
  valid for Basic; the same secret values may not work for both methods.
  SSH uses `SIDEPC_USER` and additionally requires repository secrets
  `SIDEPC_SSH_PRIVATE_KEY` and `SIDEPC_SSH_KNOWN_HOSTS`. A password is not
  an SSH private key. The host-key secret is a single OpenSSH public
  host-key line for the exact inventory FQDN, independently verified through
  a trusted channel; the inventory hostname is not a host key. The SSH
  server must expose the PowerShell remoting subsystem and the runner must
  have an OpenSSH client. HTTPS requires a trusted, valid server certificate
  for the FQDN; validation is never disabled.
- For any authenticated check, repository secret `RUNNERS_READ_TOKEN1` must
  contain a fine-grained PAT with **repository Administration: read** access to this
  repository, authorized for the organization where required. A classic PAT
  with `repo` scope may work if organization policy permits. This token is
  only used on the runner to list repository runners; it cannot detect
  organization-level registrations. The GitHub Actions token must also be
  able to read repository contents and verify the initiators' effective
  permissions; otherwise the job fails closed.
- Dummy delivery is optional. Before enabling it, security and the target
  owner must approve transmission and review logging, transcripts, memory,
  endpoint access and retention on both machines. Set repository secret
  `SIDEPC_DUMMY_DELIVERY_AUTHORIZED` to `true` only after approval and set
  `SIDEPC_DUMMY_TOKEN` to a dedicated non-credential dummy value. Never use a
  real credential or registration token: PowerShell remoting parameters and
  memory may be recorded and GitHub masking is not a security boundary.

## Operation and limitations

After merge and prerequisites, choose one check in Actions. Connectivity
reports DNS and TCP only; neither proves authentication or server identity.
Authenticated checks also inspect remote identity, machine `TAF_SUT_NAME`,
runner directory and services, and list matching repository runner names or
labels. Missing `TAF_SUT_NAME`, organization runners, and nonmatching names
can make that duplicate check incomplete. A successful Negotiate session does
not identify whether Kerberos or NTLM was selected.

Optional copy creates a uniquely named harmless file in the remote temporary
directory, verifies its contents and attempts removal. Dummy delivery sends
the dummy value to the remote session for comparison; it is not a credential
delivery or registration test. Neither option applies to connectivity alone.
WinRM and SSH sessions can produce normal audit logs.

Authenticated checks temporarily pin the FQDN to the inventory PGN address
in the runner hosts file; HTTP Negotiate may also add the FQDN to TrustedHosts.
The workflow attempts to restore both, removes temporary SSH key files and
reports cleanup errors. Abrupt termination, runner failure, or concurrent
changes can prevent cleanup; inspect and repair residual state on the runner
before reuse. Coordinate with other jobs that modify those machine-wide files
or settings. The workflow's own concurrency group only serializes its runs.
