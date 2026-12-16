# XDRAIV agent installers (Linux and macOS)

One script per OS that installs the XDRAIV agent (Wazuh agent 4.11.2) when none is present, or updates an
existing agent in place (manager address -> `--manager`, XDRAIV active-response scripts installed/updated,
backup and automatic rollback). An existing agent is never removed or re-enrolled.

The scripts contain **no manager address and no enrollment password**. Both are passed on the command line
(or through environment variables), normally by the command shown on the XDRAIV website.

| File | OS |
|---|---|
| `xdraiv-agent-install-or-update-linux.sh` | Linux (APT, DNF, Yum or ZYpp, auto-detected) |
| `xdraiv-agent-install-or-update-macos.sh` | macOS (arm64 / intel64 `.pkg`, stock `/bin/bash` 3.2 compatible) |

## Usage

```bash
# Linux
curl -fsSL https://github.com/inforcetech/xdraiv-agent-installers/releases/latest/download/xdraiv-agent-install-or-update-linux.sh | sudo bash -s -- --manager <manager> --password <enrollment-password> --company <client-id>

# macOS
curl -fsSL https://github.com/inforcetech/xdraiv-agent-installers/releases/latest/download/xdraiv-agent-install-or-update-macos.sh | sudo bash -s -- --manager <manager> --password <enrollment-password> --company <client-id>

# downloaded file
sudo bash xdraiv-agent-install-or-update-linux.sh --manager <manager> --password <enrollment-password> --company <client-id>
```

`<manager>` is the manager hostname or IP, `<enrollment-password>` the enrollment password and
`<client-id>` the company (XDRAIV client ID), which becomes the agent's group. Run with `--help` for details.

## Options

| Option | Meaning |
|---|---|
| `--manager HOST` | Manager hostname or IP (IPv4, or IPv6 optionally in `[...]`). Alias: `--manager-fqdn`. Fallback: env `XDRAIV_MANAGER`. A fresh install enrolls to it; an update changes the manager address to it. Required, except for `--rollback`. |
| `--password PASS` | Enrollment password. Alias: `--enroll-pass`. Fallback: env `XDRAIV_ENROLL_PASS`. Required for a fresh install, not used by an update. Never logged or shown. |
| `--company NAME` | Company (XDRAIV client ID) = agent group. Asked when missing. |
| `--agent-name NAME` | Agent name for a fresh install (default `<company>-<host>-<user>`). |
| `--package-manager PM` | Linux fresh install: `apt`, `dnf`, `yum` or `zypp` (default: auto-detect). |
| `--update-only` | Never install: exit 11 when no agent is found. |
| `--timeout SECONDS` | Wait for "Connected to the server" (default 90). |
| `--dry-run` | Run all checks and show the planned change; write nothing. |
| `--rollback` | Restore the latest backup made by the update and restart. |
| `--skip-ar` | Do not install the active-response scripts. |
| `--only-ar` | Update: only install/update the active-response scripts. |
| `--skip-enrollment` | Update: leave `<enrollment><manager_address>` unchanged. |
| `--prompt` / `--no-prompt` | Always / never show the final popup (`XDRAIV_NO_PROMPT=1`: no popup). |
| `-h`, `--help` | Show help. |

A command-line option wins over the matching environment variable. `sudo` drops environment variables unless
they are given after `sudo` (e.g. `sudo XDRAIV_ENROLL_PASS=... bash ...`) or `sudo -E` is used.

Missing required arguments end with exit 2 and change nothing:
fresh install without `--manager` or without `--password`, update without `--manager`.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | success, or nothing to do |
| 2 | bad arguments (also: no `--manager`; fresh install without `--password`; no agent, no `--company` and nobody to ask) |
| 10 | not running as root |
| 11 | no Wazuh agent found with `--update-only` / `--rollback`, or this is a Wazuh manager |
| 13 | no `<client><server><address>` found in ossec.conf |
| 20 | DNS resolution of the `--manager` hostname failed (nothing changed / installed) |
| 21 | TCP 1514 to the manager failed (nothing changed / installed) |
| 30 | writing/validating ossec.conf failed (original restored) |
| 31 | agent did not reconnect after the update; configuration rolled back |
| 32 | rollback failed - manual action needed |
| 33 | client.keys changed during the run (agent identity) - investigate |
| 34 | `--rollback` restored the backup but the agent did not reconnect in time |
| 40 | active-response install failed (update: manager address untouched; install: agent installed and connected) |
| 50 | `--rollback`: no backup found |
| 60 | installation cancelled by the user |
| 61 | package download / repository setup failed (nothing installed) |
| 62 | package install failed (or no supported package manager) |
| 63 | agent service did not start after install |
| 64 | installed, but the connection to the manager could not be verified |
| 65 | manager rejected the agent: invalid group |
| 66 | manager rejected the agent: unable to add agent |
| 67 | duplicate agent name (agent installed but stopped) |
| 68 | changing the agent name for the retry failed |
| 70 | leftover/damaged agent install found (no usable ossec.conf): not touched |

12 and 14 are retired and never returned.

## Logs

A copy of every run log is written to `/var/log/xdraiv/agent-install-or-update/` (Linux) or
`/Library/Logs/XDRAIV/agent-install-or-update/` (macOS). The enrollment password is never written there.
