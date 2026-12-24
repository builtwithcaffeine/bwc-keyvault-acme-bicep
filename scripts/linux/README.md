# Invoke-KeyVaultCertRenewal.sh

Renews TLS certificates for nginx or Apache from Azure Key Vault, using the VM's managed identity. Handles multiple sites on one host, updates the site configuration, and reloads the web server.

## What it does

1. **Ensuring log rotation** - writes `/etc/logrotate.d/keyvault-acme-update` if missing (daily, 30 days, compressed).
2. **Checking Azure CLI** - installs the Azure CLI from Microsoft's signed apt/dnf/zypper repository if absent.
3. **Authenticating to Azure** - `az login --identity`, using the user-assigned identity when one is supplied.
4. **Detecting web server** - finds nginx or Apache, and records whether its config already passes its own config test.
5. **Collecting server names** - reads every `server_name` / `ServerName` / `ServerAlias`, pairing each hostname with the file that declares it.
6. **Locating Key Vault** - uses `--key-vault-name`, or the single vault the identity can see.
7. **Matching certificates** - reads the public certificate and versioned secret ID together. Rejects expired certificates and checks DNS SAN coverage.
8. **Checking certificate status** - compares SHA-256 fingerprints and verifies that the local private key matches.
9. **Downloading certificates** - reads the selected secret version for stale hosts only. Verifies the PFX leaf, private key, trust chain, validity and TLS server purpose.
10. **Validating site configuration** - stages edits before modifying certificate or configuration files.
11. **Installing certificates** - replaces `/etc/ssl/<fqdn>/fullchain.pem` (0644) and `privkey.pem` (0600).
12. **Applying site configuration** - publishes staged files and runs `nginx -t` or `apachectl -t`.
13. **Reloading web server** - reloads via `systemctl` and, with `--verify-tls`, checks the live certificate for affected TLS hosts.

## Certificate naming

Key Vault names cannot contain dots, so each hostname maps to a certificate by replacing them with dashes:

```
nginx-site-one.az.builtwithcaffeine.cloud  ->  nginx-site-one-az-builtwithcaffeine-cloud
```

The script fetches certificates by name, so it does not require data-plane list access. Only `CertificateNotFound` skips a hostname. No matches, missing metadata, network failures and denied access fail the run. CLI calls have a 60-second timeout with a five-second termination grace period. Each run logs in with the managed identity rather than relying on an existing CLI session.

## Site configuration handling

Each vhost falls into one of three cases:

| Existing config | Action |
| --- | --- |
| Has `ssl_certificate` / `SSLCertificateFile` | Rewrites the paths to `/etc/ssl/<fqdn>/` |
| Has a TLS listener but no certificate | Injects the certificate directives into that block |
| No TLS listener at all | Generates a complete `server { listen 443 ssl; ... }` / `<VirtualHost *:443>` block, reusing the existing document root |

Pass `--no-tls-append` to restrict the script to the first case only.

A config file serving hosts that need *different* certificates is skipped with a warning, because the rewrite is file-wide. Split those into one file per site.

For Apache, `mod_ssl` is enabled automatically via `a2enmod ssl` when a TLS vhost is generated. On distributions without `a2enmod`, the run fails with instructions to install it.

## Requirements

- nginx or Apache, and a managed identity with **get** on the target vault's certificates and secrets.
- The vault's data plane must be reachable. With a private endpoint, confirm `<vault>.vault.azure.net` resolves to the endpoint's address - a wrong answer surfaces as a TLS hostname mismatch.
- Bash, OpenSSL 1.1.1 or newer, a current system CA trust store, GNU coreutils (including `timeout`), `awk`, `sed`, `grep`, `flock`, `systemctl`. For private issuers, configure trust before rollout.
- Must run as root: it writes `/etc/ssl`, edits site configs, and reloads the web server.

## Usage

```bash
sudo ./Invoke-KeyVaultCertRenewal.sh [options]
```

| Option | Purpose |
| --- | --- |
| `--key-vault-name NAME` | Skip vault auto-detection |
| `--client-id GUID` | Authenticate as a specific user-assigned identity |
| `--cert-dir PATH` | Base directory for certificates (default `/etc/ssl`) |
| `--no-tls-append` | Never create or modify TLS vhosts, only update existing paths |
| `--dry-run` | Preview certificate and site changes. Setup, logging and authentication still run. |
| `--syslog` | Send structured renewal summaries and expiry events to local Syslog. Enabled by the supplied systemd service. |
| `--verify-tls` | Check live SNI, hostname, chain and SHA-256 certificate fingerprint. Enabled by the supplied service, not by default for manual runs. |

`KEY_VAULT_NAME`, `AZURE_CLIENT_ID`, and `CERT_DIR` work as environment variables too, which is how the systemd unit passes them.

**Check the local listener before enabling the service.** `TLS_ENDPOINT` defaults to `127.0.0.1:443`. If necessary, set `Environment=TLS_ENDPOINT=10.0.0.4:443` in the service for the local address serving all managed TLS names. Do not point it at a load balancer. A single endpoint must serve all checked names. A wrong endpoint can cause rollback. Each check allows three five-second attempts with a one-second pause between attempts. On an unchanged run all managed TLS sites are checked. Preview does not download PFXs, reload or probe endpoints.

Start with a dry run - it covers the configuration stage as well as certificate status:

```bash
sudo ./Invoke-KeyVaultCertRenewal.sh --dry-run
```

## Running on a schedule

Unit files live in [systemd/](systemd). The timer polls **every three hours** at 00:00, 03:00, 06:00, 09:00, 12:00, 15:00, 18:00 and 21:00 local time, each with up to 30 minutes of random delay. Allow roughly 3.5 hours between normal checks. Renewals can deploy during business hours. `Persistent=true` catches up after downtime.

```bash
sudo install -m 0750 Invoke-KeyVaultCertRenewal.sh /usr/local/sbin/
sudo install -m 0644 systemd/keyvault-cert-renewal.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now keyvault-cert-renewal.timer
```

For upgrades, preserve local overrides, update both units and the script together, reload systemd and `sudo systemctl restart keyvault-cert-renewal.timer`. If the VM has more than one managed identity, uncomment `Environment=AZURE_CLIENT_ID=...` in the service unit so the right one is used.

The service unit is sandboxed (`NoNewPrivileges`, `ProtectHome`, `PrivateTmp`, kernel and address-family restrictions). Because `ProtectHome=true` makes `/root` inaccessible, `AZURE_CONFIG_DIR` points the Azure CLI at a `RuntimeDirectory` under `/run` instead - which also means the token cache is discarded when the unit stops. `ProtectSystem` is deliberately left unset, since the script installs the Azure CLI into `/usr` on first run if it is missing.

Verify:

```bash
systemctl list-timers keyvault-cert-renewal      # next scheduled run
sudo systemctl start keyvault-cert-renewal       # run now
journalctl -u keyvault-cert-renewal -n 50        # output of the last run
```

## Azure CLI maintenance

Optional **machine-wide** updates run as root on Sunday at 01:00 local time plus up to 15 minutes, with catch-up after downtime. The [maintenance job](Invoke-AzureCliMaintenance.sh) shares the renewal lock but never deploys certificates. Do not combine it with another updater or use it on centrally pinned RPM installations: direct RPM transactions do not enforce package-manager version locks.

Require Bash, `flock`, GNU `timeout`, `logger`, `curl`, `jq`, an existing package-owned `az`, and access to the GitHub API, Microsoft package repositories, managed identity and Key Vault. Provision a trusted Microsoft signing key independently. Set `AZURE_CLI_SIGNING_KEY` to override its path.

- APT: `apt-get`, `apt-cache`, `apt-mark`, `dpkg` and `/usr/share/keyrings/microsoft.gpg`. The job uses an isolated signed Microsoft CLI source for the OS codename and respects `azure-cli` holds.
- RPM: configure the Microsoft repository, `dnf download` or `zypper download`, `rpm`, `rpmkeys` and `/etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY`. Signatures are checked in a separate key database. Pilot package selection and rollback on each distribution; local tests simulate these tools.

Create `/etc/keyvault-cert-maintenance.conf` owned by root, mode `0600`, with an existing certificate name and explicit vault. Add `AZURE_CLIENT_ID=<guid>` for a user-assigned identity. No private key or password is needed.

```ini
KEY_VAULT_NAME=kv-example
AZURE_CLI_PROBE_CERTIFICATE=site-example-com
```

After pilot approval, from this directory:

```bash
sudo install -m 0755 Invoke-AzureCliMaintenance.sh /usr/local/sbin/
sudo install -m 0644 systemd/keyvault-cert-maintenance.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now keyvault-cert-maintenance.timer
```

The job checks CLI version, managed identity and certificate metadata access before staging the exact previous package and a newer stable GitHub version from signed packages. If either package is unavailable, it defers. It uses `dpkg -i` or `rpm -U` without resolving new dependencies, repeats health checks and attempts rollback on failure. Only compliant or upgraded runs exit successfully. See `journalctl -u keyvault-cert-maintenance.service` and [Syslog alert mapping](../../infra/monitoring/README.md#alert-rules).

In `/var/lib/keyvault-cert-maintenance`, `failed` quarantines the recovered version until a different release appears or an operator approves a retry. `pending` blocks upgrades: stop the timer, inspect retained packages, repair the CLI as necessary and verify version, managed identity and certificate access before removing the marker and restarting the timer.

## Local tests

From `scripts/linux` on Linux or WSL, run both suites as a **non-root** user without `sudo`. Use Bash, GNU coreutils (including `timeout`), `flock`, `jq` and OpenSSL. No Azure credentials or installed web server are required.

```bash
(
  set -e
  for script in *.sh tests/*.sh; do bash -n "$script"; done
  bash tests/renewal.sh
  bash tests/maintenance.sh
)
```

Both suites use temporary copies with redirected system paths. [Renewal tests](tests/renewal.sh) generate certificates, use a real OpenSSL loopback listener and simulate Azure CLI, Syslog, web servers and service commands. [Maintenance tests](tests/maintenance.sh) simulate GitHub, Azure CLI, APT, DNF and Zypper. They check preflight, package rejection, upgrades, recovery, quarantine and interrupted runs without installing packages.

Run `shellcheck *.sh tests/*.sh` separately if ShellCheck is installed. On disposable VMs, validate both service/timer pairs, managed identity, real signed package upgrades and rollback, web server reloads, certificate trust and AMA ingestion before production rollout.

## Safety behaviour

- **Idempotent.** A current certificate and matching key require no secret read, installation or reload if the config is also current.
- **Staged edits.** Config changes are built in a temp directory and only applied once every file has been prepared.
- **Rollback.** During publication, errors and handled interruptions restore overwritten files and remove newly created files. A failed reload or live check also triggers a recovery reload if the original configuration was valid and restoration succeeded. Changes made by another writer are not overwritten during recovery. A completed rollback means restoration and any required config test/reload succeeded, not that the old endpoint was probed. Forced termination or power loss can still require manual recovery.
- **Pre-existing breakage isn't punished.** If the config was already failing before the run, certificates are kept, the reload is skipped, and the script exits non-zero telling you to fix it - rather than blaming and reverting its own changes.
- **Single instance.** `flock` on `/run/keyvault-acme-update.lock` prevents overlapping runs.
- **Verified material.** OpenSSL verifies downloaded chains at authentication level 2. Every certificate directory and managed PEM file must be a real path, not a symlink. Config files linked from `sites-enabled` are resolved before editing.
- **Expiry alerting.** A certificate that matches locally but expires within 14 days raises a warning - that indicates the ACME issuance side has stopped renewing, which this script cannot fix.

## Backups

Every file the script is about to overwrite - certificates, keys and site configs - is copied to `/var/backups/keyvault-acme-update/<timestamp>-<pid>/` (mode `0700`) before the write. The full path is flattened into the filename:

```
/var/backups/keyvault-acme-update/20260827221955-1234/_etc_nginx_sites-available_default
```

Backups are **not** written next to the original. Debian's nginx config ends with `include /etc/nginx/sites-enabled/*;`, with no extension filter, so a backup left in that directory would be parsed as a second config and produce duplicate `server` blocks.

Successful runs prune backup directories older than 30 days. Previous **private key** backups are removed after success (including pending activation) or completed rollback. If rollback is incomplete, protect the retained backup, inspect the diagnostic log and verify the served certificate before retrying. To restore a configuration by hand:

```bash
ls /var/backups/keyvault-acme-update/
sudo cp /var/backups/keyvault-acme-update/20260827221955-1234/_etc_nginx_sites-available_default \
        /etc/nginx/sites-available/default
sudo nginx -t && sudo systemctl reload nginx
```

## Logging

Output goes to the console and to `/var/log/keyvault-acme-update.log`:

```
2026-08-27 22:19:52 ==> Matching certificates
2026-08-27 22:19:54     apache-site-one.az.builtwithcaffeine.cloud
2026-08-27 22:19:54       apache-site-one-az-builtwithcaffeine-cloud, expires 2026-11-25 (89 days)
2026-08-27 22:19:54 OK  Matched 1 of 1 host(s)
```

`==>` marks a stage, `OK` success, `!!` a warning and `XX` a failure. Warnings and failures also go to stderr, so `journalctl -p warning -u keyvault-cert-renewal` shows just those. Colour is applied to the console only - the log file stays plain text, and Azure CLI stderr is appended to it for diagnosis.

### Syslog monitoring

`--syslog` uses util-linux `logger` with the tag `KeyVaultCertRenewal` and facility `local6`. The [shared monitoring DCR](../../infra/monitoring/README.md) routes these records to the renewal workspace's `Syslog` table. Existing installations must update the service's `ExecStart` to include `--syslog` and run `sudo systemctl daemon-reload`. No workspace key is required.

After argument and privilege checks, the script reports one JSON summary on exit: 1000 (info), 1001 (warning), 1002 (failure) or 1005 (incomplete rollback). `RunId` links to the local log. `DryRun`, `Stage`, `Outcome`, `ExitCode`, `ErrorCategory`, `DurationMs`, `Warnings` and `Rollback` describe the run. `Matched` and `NeedsUpdate` are discovery counts; `Updated` counts replaced hosts after successful reload and any requested verification. `Pending` counts replacements awaiting activation. `TlsVerified` counts successful hostname checks, not installed certificates. Raw errors, private keys and Azure CLI output stay out of these events.

Non-preview runs also report each selected vault certificate with 14 days or less remaining: 1003 (warning, more than 7 days) or 1004 (error, 7 days or less). The `Certificate` object includes `Hostname`, `ExpiresUtc` and `DaysRemaining`. Delivery failures warn on stderr without changing the renewal exit code.

```bash
sudo ./Invoke-KeyVaultCertRenewal.sh --dry-run --syslog
sudo journalctl -t KeyVaultCertRenewal -n 10 --no-pager
```

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `TLS validation failed reaching <vault>.vault.azure.net` | DNS returns the wrong address for the vault - check private endpoint records and overlapping VNet ranges. The script prints the resolved IP. |
| `Access denied reading '<cert>'` | The identity lacks **get** on certificates/secrets, or the access policy targets a different identity. |
| `no certificate named '<cert>'` | No vault certificate matches that hostname's dashed name. |
| `nginx -T failed` warning | The live config is invalid; the script falls back to scanning `sites-enabled` and still installs certificates, but cannot reload until you fix it. |
| `serves hosts needing different certificates` | One config file contains vhosts for hosts using different certificates - split it. |
| `is not running, skipping reload` | The web server is stopped. Certificates are installed and apply on next start. |
| `another run is already in progress` | A previous run still holds the lock. Check for a hung run before the next timer fires. |
| Auth fails under systemd but works by hand | `AZURE_CONFIG_DIR` is not reaching the unit - confirm the `RuntimeDirectory` lines are present, since `ProtectHome=true` blocks `/root/.azure`. |
