# Kanava-to-SidePC TCP survey

The manual `Kanava Side PC TCP survey` runs from the existing `Kanava_BLR`
Windows runner. It checks DNS and TCP only; it does not authenticate, install,
register runners, use SidePC credentials or make remote configuration changes.
An `ALL` selection means all inventory entries are considered, **not** that all
are authorized or probed. TCP attempts and DNS lookups can generate network
and security logs. Nothing has been tested by adding this workflow.

## Authorize first

1. The Kanava owner, each target owner and network/security team must approve
   the source, target FQDN, address policy and every TCP port to be checked.
   Verify Kanava's runner identity, network path and isolation; runner labels
   alone are not proof. Confirm test timing and scope, and do not expose WinRM
   or SSH publicly. Existing runner-install `approved` flags do **not** authorize
   this survey.
2. Protect `main`, this workflow, scripts and inventory with review. Restrict
   access to the Kanava runner group and trusted workflows. Confirm organization
   plan/policy enforces these controls. Both the original and rerun initiators
   must be repository administrators; if GitHub cannot verify their permissions
   the job stops. There is no environment review gate: admin status is not
   target or network authorization and does not provide independent approval.
3. For each individually approved target, have owners verify the inventory
   host and change it to its real FQDN. Add the separate `kanavaTcpCheck`
   object shown below via reviewed change. **Example only, not real approval:**

   ```json
   {
     "name": "ExamplePC",
     "host": "examplepc.example.test",
     "approved": false,
     "kanavaTcpCheck": {
       "hostname": "examplepc.example.test",
       "addresses": ["10.1.2.3"],
       "ports": [5985, 5986, 22]
     }
   }
   ```

   Alternatively, an entry may explicitly authorize current DNS answers:

   ```json
   "kanavaTcpCheck": {
     "hostname": "examplepc.example.test",
     "addressMode": "dns",
     "ports": [5985, 5986, 22]
   }
   ```

   DNS mode permits connections to every permitted A-record address returned
   at run time, not just a previously reviewed IP. DNS changes or compromise
   can redirect probes, including to public addresses; use exact-IP mode when
   that risk is not authorized. The FQDN and system mapping require owner
   review: matching a dashboard short hostname is corroboration, not proof of
   current identity. The script does not identify subnet-specific network or
   directed-broadcast addresses. Target and network owners must confirm DNS
   answers and unicast destinations before the run.

   Exact-IP mode authorizes the Cartesian product of the listed addresses and
   ports, **only from Kanava**. If different IPs have different permitted
   ports, use the common subset only or separately review the broader scope.
   The FQDN must exactly match `host`; exact-mode addresses must be explicit,
   unique canonical unicast IPv4 addresses (maximum eight); ports must be unique
   integers selected from `5985`, `5986`, `22`. DNS mode must not also specify
   `addresses`; it rejects the entire set if any A record is disallowed or
   there are more than eight. Entries without this object are skipped; their
   `kanavaTcpSkipReason` is included in the report. RFC1918 addresses are
   allowed, as are non-RFC1918 addresses outside
   the special-purpose, multicast and reserved ranges blocked by the script.
   The blocked special-purpose ranges reflect the [IANA IPv4 Special-Purpose
   Address Registry](https://www.iana.org/assignments/iana-ipv4-special-registry/)
   as of October 2025, except RFC1918; changes require review.
   Owners must verify each address is a host unicast address for its actual
   subnet, not a network or directed-broadcast address. The ten new short
   hostnames are integration dashboard observations, not verified mappings,
   FQDNs, IPs, or approvals. Resolve conflicts and shared hosts with owners
   before authorizing any entry. DNS-mode entries in the inventory are scoped
   to existing FQDNs whose system/type and short hostname match the supplied
   dashboard observations. Known conflicting, shared-host or uncorroborated
   mappings and short-only names remain skipped pending verification.
   The separate install-service prototype does not enforce the inventory's
   `approved` flag on its install path; `approved:false` is not a security
   boundary for that service. Do not rely on it until the service is fixed
   and reviewed, and do not send install requests to survey targets.

## Run and interpret

Once merged to `main`, dispatch with the exact SystemName or `ALL`. The job
reports status counts and uploads a
seven-day JSON artifact with selection, source runner/computer, UTC start/end,
and results per system/address/port. The JSON is sensitive internal network
metadata: restrict repository and artifact access according to policy.

The survey resolves each authorized hostname. In exact-IP mode it tests only
approved addresses present in DNS; in DNS mode it tests the allowed current
A-record addresses. Missing or unapproved exact-mode addresses and unconfigured
entries are reported. Different hostnames resolving to the same IP can cause
repeated checks; successful results do not prove unique physical PCs.
Unapproved ports and entries are shown as skips. A
two-second timeout is applied per TCP connection. DNS errors, missing approved
addresses, invalid authorization, rejected DNS answer sets, failed TCP attempts, and zero attempted
checks cause job failure; unapproved entries and ports remain visible as skips.
The artifact is attempted even on failure. Workflow cancellation, preflight
failure or a crash before report creation may leave no artifact.

`reachable` means TCP accepted a connection, not that WinRM/SSH is the service,
that authentication or encryption works, or that Code Hub can reach the same
address. `unreachable` and `timeout` do not identify a firewall, route or
listener problem. Only the Kanava vantage point is tested. Each machine and
port needs its own approval and evidence; results for four cannot establish
connectivity for the remainder. IPv6 and blocked special-purpose destinations
are not probed by this workflow. A non-RFC1918 address is not automatically
authorized, and its acceptance does not prove that it belongs to a target,
is privately routed, or is safe to contact.
