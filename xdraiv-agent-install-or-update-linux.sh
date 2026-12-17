#!/usr/bin/env bash
# =============================================================================
# XDRAIV agent - install OR update, one script (Linux)               XDRDEV-3536
#
#   No Wazuh agent -> installs Wazuh agent 4.11.2 the same way as the dashboard
#                     "Add New Agent" Linux command (packages.wazuh.com repo, APT /
#                     DNF / Yum / ZYpp auto-detected), enrolled to the manager given
#                     with --manager in the company's agent group, starts it, verifies the
#                     connection and installs the XDRAIV active-response scripts.
#   Agent present  -> in-place update (as migration/xdraiv-agent-update-linux.sh,
#                     without exits 12/14 and --force): whatever the manager address
#                     is, it becomes --manager; AR scripts installed; backup + automatic
#                     rollback; never reinstalls / re-enrolls, never touches client.keys.
#
# The manager address and the enrollment password are NOT stored in this script: they come
# from --manager / --password (or XDRAIV_MANAGER / XDRAIV_ENROLL_PASS), e.g. from the website.
#
# Usage:  sudo bash xdraiv-agent-install-or-update-linux.sh --manager HOST --password PASS [--company NAME] [options]
#   curl -fsSL <url>/xdraiv-agent-install-or-update-linux.sh | sudo bash -s -- --manager <host> --password <pass> --company <client-id>
#
# Run with --help for options and exit codes. See unified-installer/README.md.
# =============================================================================
SCRIPT_VERSION="1.0.2"
OS_FLAVOR="linux"
DEFAULT_OSSEC_DIR="/var/ossec"
DEFAULT_LOG_DIR="/var/log/xdraiv/agent-install-or-update"

# ===== BEGIN UNIX COMMON (identical in the linux/macos install-or-update scripts; enforced by tools/embed.py --check) =====
export LC_ALL=C
# Per-client builds (client-installers/) fix the company here. Empty = --company NAME or a prompt.
HARDCODED_COMPANY=""   # @@COMPANY@@
# Same package as the dashboard "Add New Agent" commands (Wazuh 4.11.2, packages.wazuh.com 4.x repo).
WAZUH_VERSION="4.11.2"
WAZUH_PIN="$WAZUH_VERSION-1"
WAZUH_REPO="https://packages.wazuh.com"
# Manager address and enrollment password: never stored here; set by --manager / --password
# (aliases --manager-fqdn / --enroll-pass) or the env vars XDRAIV_MANAGER / XDRAIV_ENROLL_PASS.
MANAGER_FQDN=""; ENROLL_PASS=""
AR_FILES="xdraiv-kill-process xdraiv-isolate xdraiv-unisolate"

# Shown to the client in the final popup. Add a phone number / e-mail here later.
SUPPORT_CONTACT="XDRAIV support"

# Aligned with the Windows install-or-update tool. 12 and 14 are retired (never returned).
EXIT_OK=0; EXIT_USAGE=2; EXIT_NOT_ADMIN=10; EXIT_NO_AGENT=11; EXIT_NO_ADDR=13
EXIT_DNS=20; EXIT_PORT=21; EXIT_WRITE=30; EXIT_NOT_CONNECTED=31; EXIT_ROLLBACK_FAILED=32
EXIT_IDENTITY=33; EXIT_ROLLBACK_NOT_CONNECTED=34; EXIT_AR=40; EXIT_NO_BACKUP=50
EXIT_CANCELLED=60; EXIT_DOWNLOAD=61; EXIT_PKG=62; EXIT_SERVICE=63; EXIT_UNVERIFIED=64
EXIT_INVALID_GROUP=65; EXIT_UNABLE_TO_ADD=66; EXIT_DUPLICATE=67; EXIT_RENAME=68; EXIT_LEFTOVER=70

COMPANY=""; AGENT_NAME_OPT=""; PKG_MGR_OPT=""; UPDATE_ONLY=0; MANAGER_SET=0; PASS_SET=0
TIMEOUT=90; DRY_RUN=0; DO_ROLLBACK=0
SKIP_AR=0; ONLY_AR=0; SKIP_ENROLLMENT=0; TEST_ROOT=""; OSSEC_DIR=""; SYS_ROOT=""
WORK=""; BACKUP_DIR=""; RESULT_MSG=""; ADDR_CHANGED=0; AR_CHANGED=""
CONNECTED_LINE=""; AGENT_VERSION="unknown"; AGENT_ID="?"; AGENT_NAME="?"; KEYS_HASH=""
AR_PLANNED=0; AR_TODO=""; EXIT_CODE=""; NOTES=""; OUTCOME=""; FAIL_REASON=""; PROMPT="auto"; change_lines_planned=""
FINAL_LEVEL=""; FINAL_HEADLINE=""; FINAL_BODY=""
BRANCH="update"; CHECK_HOST=""; INSTALL_HOST=""; INSTALL_GROUP=""; INSTALL_NAME=""; INSTALL_PKG=""
INSTALL_STAGE=""; INSTALLED=0; INSTALL_ERR=""; LOG_DIR=""; ENVS_FILE=""; PROMPT_REPLY=""
POPUP_TITLE="XDRAIV Agent Update"

log() {
    local m
    m=$(printf '[%s] %s' "$(date '+%Y-%m-%d %H:%M:%S')" "$*")
    printf '%s\n' "$m" >&2
    if [ -n "$WORK" ] && [ -d "$WORK" ]; then printf '%s\n' "$m" >>"$WORK/run.log"; fi
}
info() { log "INFO  $*"; }
warn() { log "WARN  $*"; }
err()  { log "ERROR $*"; }

usage() {
    cat <<USAGE
XDRAIV agent install-or-update ($OS_FLAVOR) v$SCRIPT_VERSION - XDRDEV-3536

No Wazuh agent on this computer -> installs Wazuh agent $WAZUH_VERSION enrolled to the XDRAIV
manager in the company's group, starts it, checks the connection, installs the AR scripts.
Agent already installed -> switches the manager address to --manager and installs/updates the
active-response scripts (backup + automatic rollback; never re-enrolls, never touches client.keys).

Usage:
  sudo bash xdraiv-agent-install-or-update-$OS_FLAVOR.sh --manager HOST --password PASS [--company NAME] [options]
  curl -fsSL <url>/xdraiv-agent-install-or-update-$OS_FLAVOR.sh | sudo bash -s -- \\
      --manager <host> --password <pass> --company <client-id>

The manager address and the enrollment password are not stored in this script.

Options:
  --manager HOST        manager hostname or IP (fallback: env XDRAIV_MANAGER).
                        Fresh install: the agent enrolls to it. Update: <address> and
                        <manager_address> are changed to it. Required (except --rollback)
  --password PASS       enrollment password (alias --enroll-pass; fallback: env
                        XDRAIV_ENROLL_PASS). Required for a fresh install, not used by an
                        update. Never logged or shown
  --company NAME        company (XDRAIV client ID) = agent group; asked when missing
                        (fixed in per-client builds)
  --agent-name NAME     agent name for a fresh install (default: <company>-<host>-<user>)
  --manager-fqdn NAME   alias of --manager
  --package-manager PM  Linux fresh install: apt, dnf, yum or zypp (default: auto-detect)
  --update-only         never install: exit 11 when no agent is found
  --timeout SECONDS     wait for "Connected to the server" (default: 90)
  --dry-run             run all checks and show the planned change; write nothing
  --rollback            restore the latest backup made by the update and restart
  --skip-ar             do not install the active-response scripts
  --only-ar             update: only install/update the active-response scripts
  --skip-enrollment     update: leave <enrollment><manager_address> unchanged
  --update-enrollment   accepted for compatibility; enrollment is updated by default
  --force               accepted and ignored (retired: every address is changed to --manager)
  --prompt              always show the final popup (also after a dry-run)
  --no-prompt           never show prompts or the final popup (XDRAIV_NO_PROMPT=1: no popup)
  --ossec-dir DIR       agent install dir (default: $DEFAULT_OSSEC_DIR)
  --root DIR            TEST MODE: treat DIR as filesystem root, mock DNS/TCP and the update restart
  -h, --help            this help

Exit codes:
  0  success, or nothing to do
  2  bad arguments (also: no --manager; fresh install without --password; no agent,
     no --company and nobody to ask)
  10 not running as root
  11 no Wazuh agent found with --update-only / --rollback, or this is a Wazuh manager
  13 no <client><server><address> found in ossec.conf
  20 DNS resolution of the --manager hostname failed (nothing changed / installed)
  21 TCP 1514 to the manager failed (nothing changed / installed)
  30 writing/validating ossec.conf failed (original restored)
  31 agent did not reconnect after the update, or failed to start with the new
     configuration (even after one retry); configuration rolled back
  32 rollback failed - manual action needed
  33 client.keys changed during the run (agent identity) - investigate
  34 --rollback restored the backup but the agent did not reconnect in time
  40 active-response install failed (update: manager address untouched;
     install: agent installed and connected)
  50 --rollback: no backup found
  60 installation cancelled by the user
  61 package download / repository setup failed (nothing installed)
  62 package install failed (or no supported package manager)
  63 agent service did not start after install
  64 installed, but the connection to the manager could not be verified
  65 manager rejected the agent: invalid group
  66 manager rejected the agent: unable to add agent
  67 duplicate agent name (agent installed but stopped)
  68 changing the agent name for the retry failed
  70 leftover/damaged agent install found (no usable ossec.conf): not touched
  (12 and 14 are retired: never returned.)
USAGE
}

finish() { # exit code
    local code="$1" final
    EXIT_CODE="$code"
    if [ -n "$ENVS_FILE" ]; then rm -f "$ENVS_FILE"; ENVS_FILE=""; fi
    print_summary "$code"
    build_final "$code"
    final="$FINAL_HEADLINE
$FINAL_BODY"
    print_colored "$FINAL_LEVEL" "$final" >&2
    [ -n "$WORK" ] && [ -d "$WORK" ] && printf '%s\n' "$final" >>"$WORK/run.log"
    if [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ] && [ -f "$WORK/run.log" ]; then
        cat "$WORK/run.log" >>"$BACKUP_DIR/run.log" 2>/dev/null
    fi
    save_run_log
    show_popup || true
    [ -n "$WORK" ] && rm -rf "$WORK"
    exit "$code"
}

save_run_log() { # copy of the run log in LOG_DIR (no secrets are ever logged)
    local f
    [ -n "$LOG_DIR" ] && [ -n "$WORK" ] && [ -f "$WORK/run.log" ] || return 0
    mkdir -p "$LOG_DIR" 2>/dev/null || return 0
    f="$LOG_DIR/run-$(date '+%Y%m%d-%H%M%S')-$$.log"
    if cp "$WORK/run.log" "$f" 2>/dev/null; then
        chmod 600 "$f" 2>/dev/null
        printf 'Run log: %s\n' "$f" >&2
    fi
    return 0
}

target_label() {
    printf '%s' "${MANAGER_FQDN:-?}"
}

print_summary() {
    local code="$1"
    {
        echo "================ XDRAIV agent install-or-update summary ================"
        echo " Mode             : $BRANCH"
        echo " OS / agent       : $OS_FLAVOR / Wazuh $AGENT_VERSION"
        if [ "$BRANCH" = install ]; then
            echo " Package          : wazuh-agent $WAZUH_PIN${INSTALL_PKG:+ ($INSTALL_PKG)} - $([ "$INSTALLED" = 1 ] && echo installed || echo 'not installed')"
            echo " Manager          : $INSTALL_HOST"
            echo " Group / name     : ${INSTALL_GROUP:-?} / ${INSTALL_NAME:-?}"
        else
            echo " Agent            : id=$AGENT_ID name=$AGENT_NAME"
            echo " client.keys      : sha256 ${KEYS_HASH:0:16}... (unchanged by this script)"
            echo " Target manager   : $(target_label)"
            echo " Address changed  : $([ "$ADDR_CHANGED" = 1 ] && echo yes || echo no)"
        fi
        echo " AR scripts       : ${AR_CHANGED:-no changes}"
        echo " Backup           : ${BACKUP_DIR:-none}"
        [ -n "$CONNECTED_LINE" ] && echo " Connection       : $CONNECTED_LINE"
        echo " Result           : ${RESULT_MSG:-} (exit $code)"
        echo "========================================================================"
        echo "XDRAIV_RESULT exit=$code"
    } >&2
}

usage_error() { # message
    echo "$1" >&2
    usage >&2
    OUTCOME="usage"; FAIL_REASON="$1"
    finish $EXIT_USAGE
}

print_colored() { # level text
    local c="" r=""
    if [ -t 2 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]; then
        case "$1" in
            SUCCESS) c=$(printf '\033[1;32m') ;;
            WARNING) c=$(printf '\033[1;33m') ;;
            *) c=$(printf '\033[1;31m') ;;
        esac
        r=$(printf '\033[0m')
    fi
    printf '\n%s%s%s\n' "$c" "$2" "$r"
}

note() { # key text  (aggregated warning shown in the summary/final message/popup)
    case "$NOTES" in *"$1|"*) return 0 ;; esac
    NOTES="$NOTES$1|$2
"
}

fmt_list() { printf '%s' "$1" | sed 's/^ *//; s/ *$//; s/  */, /g'; }

# build_final <code>: sets FINAL_LEVEL (SUCCESS|WARNING|FAILED), FINAL_HEADLINE, FINAL_BODY
build_final() {
    local code="$1" head="" changed="" next="" warns="" ar_state="" h="$CHECK_HOST" what="changed"
    [ -z "$h" ] && h="$MANAGER_FQDN"
    [ "$BRANCH" = install ] && what="installed"
    case "$AR_CHANGED" in
        "") if [ "$AR_PLANNED" = 0 ]; then ar_state="not checked"
            elif [ "$SKIP_AR" = 1 ]; then ar_state="skipped (--skip-ar)"
            elif [ -n "$AR_TODO" ]; then ar_state="would install/update: $(fmt_list "$AR_TODO")"
            else ar_state="already current"; fi ;;
        "failed (restored)") ar_state="install failed (previous files restored)" ;;
        *) ar_state="$( [ "$DRY_RUN" = 1 ] && echo 'would install/update' || echo 'installed/updated'): $AR_CHANGED" ;;
    esac
    case "$OUTCOME" in
        success)
            if [ "$ADDR_CHANGED" = 1 ] && [ "$AR_CHANGED" != "" ]; then
                head="Agent successfully migrated to $MANAGER_FQDN, connected, and active-response scripts installed."
            elif [ "$ADDR_CHANGED" = 1 ]; then
                head="Agent successfully migrated to $MANAGER_FQDN and connected."
            else
                head="Active-response scripts installed/updated ($AR_CHANGED). Manager address was not changed."
            fi ;;
        noop)
            if [ "$ONLY_AR" = 1 ]; then head="Active-response scripts already current. Nothing to do."
            elif [ "$SKIP_AR" = 1 ]; then head="Agent already up to date ($MANAGER_FQDN). Nothing to do."
            else head="Agent already up to date ($MANAGER_FQDN, active-response scripts current). Nothing to do."; fi ;;
        installed|installed_renamed)
            head="XDRAIV agent installed (Wazuh $WAZUH_VERSION), enrolled to $INSTALL_HOST in group '$INSTALL_GROUP' as '$INSTALL_NAME' and connected$([ -n "$AR_CHANGED" ] && echo ', active-response scripts installed')." ;;
        install_ar_fail)
            head="XDRAIV agent installed and connected, but the active-response scripts could not be installed."; next="Run this script again: it will update the agent and retry the active-response scripts." ;;
        dry_install)
            head="Dry run: no agent found. Would install wazuh-agent $WAZUH_PIN${INSTALL_PKG:+ via $INSTALL_PKG} against $INSTALL_HOST (group '$INSTALL_GROUP', name '$INSTALL_NAME'). Nothing was installed."
            next="Re-run without --dry-run to install." ;;
        install_cancelled) head="Installation cancelled. Nothing was installed." ;;
        install_download) head="Could not download the Wazuh agent / set up the package repository (${FAIL_REASON:-download failed}). Nothing was installed."; next="Check internet / proxy access to packages.wazuh.com and re-run." ;;
        install_pkg) head="Installing the Wazuh agent package failed (${FAIL_REASON:-package error})."; next="See the package manager output in the run log." ;;
        install_service) head="The Wazuh agent was installed but its service did not start."; next="Check the wazuh-agent service and $OSSEC_DIR/logs/ossec.log." ;;
        install_unverified) head="Agent installed and running, but no 'Connected to the server' line appeared within ${TIMEOUT}s."; next="Check connectivity to $INSTALL_HOST:1514/1515 and $OSSEC_DIR/logs/ossec.log." ;;
        install_invalid_group) head="The manager rejected the agent: group '$INSTALL_GROUP' does not exist (invalid group)."; next="Check the company name (it must match the XDRAIV client ID / agent group), or create the group on the manager." ;;
        install_unable_to_add) head="The manager refused to add the agent (unable to add agent)."; next="Contact XDRAIV support." ;;
        install_duplicate) head="The manager already has an agent named '$INSTALL_NAME'. The agent is installed but stopped."; next="Set a unique <agent_name> in $OSSEC_DIR/etc/ossec.conf and start the agent, or contact XDRAIV support." ;;
        install_rename_failed) head="Changing the agent name in ossec.conf for the retry failed. The agent is installed but stopped."; next="Contact XDRAIV support." ;;
        leftover) head="A Wazuh agent package or folder exists but has no usable ossec.conf. Nothing was touched."; next="Remove or repair the leftover agent install, then re-run; or contact XDRAIV support." ;;
        dry_run)
            head="Dry run complete. Nothing was written."; next="Re-run without --dry-run to apply the change." ;;
        dry_rollback)
            head="Dry run complete. Nothing was restored."; next="Re-run --rollback without --dry-run to restore the backup." ;;
        rollback_ok)
            head="Rollback complete. The previous configuration was restored and the agent reconnected." ;;
        rollback_ar_ok)
            head="Rollback complete. Active-response scripts restored (no agent restart needed)." ;;
        usage) head="Bad arguments: ${FAIL_REASON:-see usage}"; next="Run with --help for the available options." ;;
        not_admin) head="Not running as root. Nothing was changed."; next="Re-run with sudo." ;;
        no_agent) head="Wazuh agent not found at $OSSEC_DIR. Nothing was changed."; next="Run without --update-only to install it (or pass --ossec-dir)." ;;
        manager_install) head="$OSSEC_DIR is a Wazuh manager, not an agent. Nothing was changed."; next="Run this script only on endpoints." ;;
        no_addr) head="No <client><server><address> found in ossec.conf. Nothing was changed."; next="Check ossec.conf manually or contact XDRAIV support." ;;
        dns) head="DNS resolution of $h failed. Nothing was $what."; next="Check DNS on this endpoint and re-run." ;;
        port) head="TCP 1514 to $h is not reachable. Nothing was $what."; next="Check firewall/proxy rules for $h:1514 and re-run." ;;
        write_fail) head="Could not write or validate ossec.conf (${RESULT_MSG:-write failed}). The original configuration is in place."; next="Check disk space and permissions on ossec.conf." ;;
        not_connected) head="Agent did not reconnect to $MANAGER_FQDN. Changes were rolled back."; next="Check connectivity to $MANAGER_FQDN:1514 and ossec.log, then re-run." ;;
        start_failed) head="Agent failed to start with the new configuration. Changes were rolled back."; next="Check the run log and $OSSEC_DIR/logs/ossec.log, then re-run." ;;
        rollback_failed) head="Rollback failed. Manual action needed."; next="Copy $BACKUP_DIR/ossec.conf to $CONF and restart the agent." ;;
        identity) head="client.keys changed during the run (agent identity). Investigate."; next="Contact XDRAIV support; a copy is in $BACKUP_DIR/client.keys.readonly-copy." ;;
        rollback_not_connected) head="Rollback restored the backup, but the agent did not reconnect in time."; next="Check the agent's connection in ossec.log." ;;
        ar_fail) head="Active-response install failed. Manager address was not changed by this step."; next="Check permissions on $AR_BIN and re-run with --only-ar." ;;
        no_backup) head="No backup found to roll back to. Nothing was changed."; next="Nothing to restore: this script has not changed this agent." ;;
        *) head="${RESULT_MSG:-finished}" ;;
    esac

    if [ "$code" -ne 0 ]; then FINAL_LEVEL="FAILED"
    else FINAL_LEVEL="SUCCESS"; fi
    # a rollback that restored the files but left the agent disconnected is a warning
    [ "$OUTCOME" = rollback_not_connected ] && FINAL_LEVEL="WARNING"
    FINAL_HEADLINE="$FINAL_LEVEL: $head (exit $code)"

    if [ "$BRANCH" = install ]; then
        if [ "$INSTALLED" = 1 ]; then changed="Wazuh agent $WAZUH_PIN installed (manager $INSTALL_HOST, group $INSTALL_GROUP, name $INSTALL_NAME)"
        else changed="nothing installed"; fi
    elif [ "$ADDR_CHANGED" = 1 ]; then changed="manager address -> $MANAGER_FQDN"
    elif [ -n "$change_lines_planned" ] && [ "$DRY_RUN" = 1 ]; then changed="would change manager address -> $MANAGER_FQDN (lines $change_lines_planned)"
    else changed="manager address not changed"; fi
    FINAL_BODY="  Changed : $changed
  AR scripts: $ar_state
  Backup  : ${BACKUP_DIR:-none}"
    [ -n "$next" ] && FINAL_BODY="$FINAL_BODY
  Next    : $next"
    warns=$(printf '%s' "$NOTES" | sed -n 's/^[^|]*| */  - /p')
    [ -n "$warns" ] && FINAL_BODY="$FINAL_BODY
  Warnings:
$warns"
    return 0
}

# --manager HOST: a DNS hostname / single-label name, an IPv4 address, or an IPv6 address
# (optionally in [brackets]). No scheme, port, path or spaces.
is_ip_literal() { # host
    local h="$1"
    case "$h" in
        *:*) printf '%s' "$h" | grep -Eq '^\[?[0-9A-Fa-f:]+\]?$' && return 0; return 1 ;;
    esac
    printf '%s' "$h" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'
}
valid_manager() { # host
    local h="$1"
    is_ip_literal "$h" && return 0
    [ ${#h} -le 253 ] || return 1
    printf '%s' "$h" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$'
}

require_manager() { # install|update
    [ -n "$MANAGER_FQDN" ] && return 0
    if [ "$1" = install ]; then
        usage_error "--manager HOST is required for a fresh install (or set XDRAIV_MANAGER); nothing was installed"
    fi
    usage_error "--manager HOST is required for an update (or set XDRAIV_MANAGER); nothing was changed"
}

# shellcheck disable=SC2317  # used by the macOS os_install_agent (outside this common block)
# single-quote escaping for /tmp/wazuh_envs (macOS): a'b -> a'\''b
sq_quote() { local s=$1 out='' q; q=$(printf "\047"); while [ -n "$s" ]; do case $s in *"$q"*) out="$out${s%%"$q"*}$q\\$q$q"; s=${s#*"$q"} ;; *) out="$out$s"; s='' ;; esac; done; printf '%s' "$out"; }

need_value() { [ "$1" -ge 2 ] || usage_error "$2 needs a value"; }

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --company) need_value $# "$1"; COMPANY="$2"; shift ;;
            --company=*) COMPANY="${1#*=}" ;;
            --agent-name) need_value $# "$1"; AGENT_NAME_OPT="$2"; shift ;;
            --agent-name=*) AGENT_NAME_OPT="${1#*=}" ;;
            --manager|--manager-fqdn) need_value $# "$1"; MANAGER_FQDN="$2"; MANAGER_SET=1; shift ;;
            --manager=*|--manager-fqdn=*) MANAGER_FQDN="${1#*=}"; MANAGER_SET=1 ;;
            --password|--enroll-pass) need_value $# "$1"; ENROLL_PASS="$2"; PASS_SET=1; shift ;;
            --password=*|--enroll-pass=*) ENROLL_PASS="${1#*=}"; PASS_SET=1 ;;
            --package-manager) need_value $# "$1"; PKG_MGR_OPT="$2"; shift ;;
            --package-manager=*) PKG_MGR_OPT="${1#*=}" ;;
            --timeout) need_value $# "$1"; TIMEOUT="$2"; shift ;;
            --timeout=*) TIMEOUT="${1#*=}" ;;
            --update-only) UPDATE_ONLY=1 ;;
            --dry-run) DRY_RUN=1 ;;
            --rollback) DO_ROLLBACK=1 ;;
            --force) warn "--force is retired and ignored: whatever the current address is, it is changed to the FQDN" ;;
            --skip-ar) SKIP_AR=1 ;;
            --only-ar) ONLY_AR=1 ;;
            --update-enrollment) ;;  # compatibility: enrollment is updated by default
            --skip-enrollment) SKIP_ENROLLMENT=1 ;;
            --prompt) PROMPT="force" ;;
            --no-prompt) PROMPT="never" ;;
            --ossec-dir) need_value $# "$1"; OSSEC_DIR="$2"; shift ;;
            --ossec-dir=*) OSSEC_DIR="${1#*=}" ;;
            --root) need_value $# "$1"; TEST_ROOT="$2"; shift ;;
            --root=*) TEST_ROOT="${1#*=}" ;;
            -h|--help) usage; exit $EXIT_OK ;;
            *) usage_error "unknown option: $1" ;;
        esac
        shift
    done
    case "$TIMEOUT" in ''|*[!0-9]*) usage_error "--timeout must be a number of seconds" ;; esac
    [ "$TIMEOUT" -ge 1 ] || usage_error "--timeout must be >= 1"
    if [ "$SKIP_AR" = 1 ] && [ "$ONLY_AR" = 1 ]; then usage_error "--skip-ar and --only-ar are mutually exclusive"; fi
    # fallback to the environment (lets callers keep the password out of the process list)
    if [ "$MANAGER_SET" = 0 ] && [ -n "${XDRAIV_MANAGER:-}" ]; then MANAGER_FQDN="$XDRAIV_MANAGER"; fi
    if [ "$PASS_SET" = 0 ] && [ -n "${XDRAIV_ENROLL_PASS:-}" ]; then ENROLL_PASS="$XDRAIV_ENROLL_PASS"; fi
    MANAGER_FQDN=$(trim "$MANAGER_FQDN")
    # "[v6]" -> v6
    case "$MANAGER_FQDN" in \[*:*) case "$MANAGER_FQDN" in *\]) MANAGER_FQDN=${MANAGER_FQDN#\[}; MANAGER_FQDN=${MANAGER_FQDN%\]} ;; esac ;; esac
    if [ -n "$MANAGER_FQDN" ] && ! valid_manager "$MANAGER_FQDN"; then
        usage_error "--manager must be a hostname or IP address (got: $MANAGER_FQDN)"
    fi
    MANAGER_FQDN=$(printf '%s' "$MANAGER_FQDN" | tr '[:upper:]' '[:lower:]')
    INSTALL_HOST="$MANAGER_FQDN"
    case "$PKG_MGR_OPT" in ''|apt|dnf|yum|zypp) ;; *) usage_error "--package-manager must be apt, dnf, yum or zypp (got: $PKG_MGR_OPT)" ;; esac
    if [ -n "$AGENT_NAME_OPT" ]; then
        AGENT_NAME_OPT=$(printf '%s' "$AGENT_NAME_OPT" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9-' | cut -c1-64)
        [ -n "$AGENT_NAME_OPT" ] || usage_error "--agent-name must contain letters or digits"
    fi
    if [ -z "$HARDCODED_COMPANY" ] && [ -n "$COMPANY" ] && [ -z "$(slug_company "$COMPANY")" ]; then
        usage_error "--company must contain letters or digits"
    fi
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
    else openssl dgst -sha256 "$1" | awk '{print $NF}'; fi
}

lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
trim() { printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }

# --- names (same rules as the Windows installer / dashboard commands) -----------
clean_token() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9'; }

# Company -> agent group. Windows Get-NormalizedAgentName: one word -> the word; several words ->
# first word + first 2 characters of the second (e.g. "Acme Corp" -> "acmeco"). Max 64.
slug_company() {
    local words w1 w2
    words=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' ' ')
    # shellcheck disable=SC2086  # intentional word splitting (tokens are [a-z0-9] only)
    set -- $words
    w1="${1:-}"; w2="${2:-}"
    printf '%s%s' "$w1" "$(printf '%s' "$w2" | cut -c1-2)" | cut -c1-64
}

# <company>-<host>-<user>: each part lowercase a-z0-9 (as the dashboard command), max 64 like Windows.
build_agent_name() { # company host user
    local c h u name maxc
    c=$(clean_token "$1"); [ -z "$c" ] && c="company"
    h=$(clean_token "$2"); [ -z "$h" ] && h="pc"
    u=$(clean_token "$3"); [ -z "$u" ] && u="user"
    name="$c-$h-$u"
    if [ ${#name} -gt 64 ]; then
        maxc=$((64 - ${#h} - ${#u} - 2)); [ "$maxc" -lt 10 ] && maxc=10
        c=$(printf '%s' "$c" | cut -c1-"$maxc")
        name=$(printf '%s' "$c-$h-$u" | cut -c1-64)
    fi
    printf '%s' "$name"
}

desktop_user() { # the person running the installer (not root when run through sudo)
    local u="${SUDO_USER:-}"
    [ "$u" = root ] && u=""
    [ -z "$u" ] && u=$(os_console_user)
    [ -z "$u" ] && u=$(id -un 2>/dev/null)
    printf '%s' "$u"
}

# --- prompts / popups -----------------------------------------------------------
# Precedence: --no-prompt > --prompt > XDRAIV_NO_PROMPT=1 > dry-run (skipped).
popup_wanted() { # 0 = show, 1 = skip
    [ "$PROMPT" = never ] && return 1
    [ "$PROMPT" = force ] && return 0
    [ "${XDRAIV_NO_PROMPT:-0}" = 1 ] && return 1
    [ "$DRY_RUN" = 1 ] && return 1
    return 0
}

stdin_is_tty() { [ -t 0 ] && [ -r /dev/tty ]; }
tty_usable() { [ -z "$TEST_ROOT" ] && { : </dev/tty; } 2>/dev/null; }

# ask <question> <default>: sets PROMPT_REPLY. 0 answered, 1 cancelled, 2 nobody to ask.
# GUI dialog first (macOS), then the terminal (/dev/tty, so it also works under curl | sudo bash).
ask() {
    local rc
    PROMPT_REPLY=""
    if [ -n "${XDRAIV_PROMPT_CMD:-}" ]; then   # test hook
        PROMPT_REPLY=$("$XDRAIV_PROMPT_CMD" "$1" "$2"); rc=$?
        [ "$rc" -le 1 ] && return "$rc"
        return 2
    fi
    [ "$PROMPT" = never ] && return 2
    [ -n "$TEST_ROOT" ] && return 2   # test mode: never block on a real prompt
    os_ask "$1" "$2"; rc=$?
    [ "$rc" -le 1 ] && return "$rc"
    if tty_usable; then
        if [ -n "$2" ]; then printf '\n%s [%s] ' "$1" "$2" >/dev/tty; else printf '\n%s ' "$1" >/dev/tty; fi
        read -r PROMPT_REPLY </dev/tty || return 1
        [ -z "$PROMPT_REPLY" ] && PROMPT_REPLY="$2"
        return 0
    fi
    return 2
}

notify() { # non-blocking "Updating..." / "Installing..." hint
    info "$1"
    [ -n "$TEST_ROOT" ] && return 0
    popup_wanted || return 0
    os_notify "$1" >/dev/null 2>&1 || true
    return 0
}

# Returns 0 if a GUI dialog was shown (os_show_popup), 1 if no GUI is usable.
gui_popup() { # text level
    if [ -n "${XDRAIV_POPUP_CMD:-}" ]; then
        # test hook: stands in for a GUI dialog; XDRAIV_POPUP_GUI=0 simulates "no GUI"
        [ "${XDRAIV_POPUP_GUI:-1}" = 0 ] && return 1
        "$XDRAIV_POPUP_CMD" "$1" "$2" "$POPUP_TITLE" >/dev/null 2>&1 || true
        return 0
    fi
    [ -n "$TEST_ROOT" ] && return 1   # test mode: never open a real dialog
    os_show_popup "$1" "$2"
}

console_prompt() { # client message + "Press Enter to close" when stdin is a terminal
    stdin_is_tty || return 0
    printf '\n=== %s ===\n%s\n' "$POPUP_TITLE" "$CLIENT_POPUP" >&2
    printf '\nPress Enter to close ' >&2
    read -r _ </dev/tty || true
    printf '\n' >&2
}

# One popup after the summary; never changes the exit code.
show_popup() {
    local text
    popup_wanted || return 0
    build_client_popup "$EXIT_CODE"
    text="$CLIENT_POPUP"
    if [ "$PROMPT" = force ]; then
        gui_popup "$text" "$FINAL_LEVEL" || console_prompt
        return 0
    fi
    if gui_popup "$text" "$FINAL_LEVEL"; then return 0; fi
    console_prompt
    return 0
}

# Client-facing popup text: short and friendly, no technical details. The console/run log keep those.
CLIENT_POPUP=""
build_client_popup() { # exit code
    local code="$1" msg contact_sentence
    contact_sentence="Please contact $SUPPORT_CONTACT and mention error code $code."
    if [ "$BRANCH" = install ]; then
        if [ "$code" -eq 0 ]; then
            case "$OUTCOME" in
                dry_install) msg="Check completed. Nothing was installed." ;;
                *) msg="The XDRAIV security agent was installed successfully. No further action is needed." ;;
            esac
        elif [ "$code" -eq 60 ]; then
            msg="The XDRAIV security agent installation was cancelled. Nothing was installed."
        else
            msg="The XDRAIV security agent installation could not be completed. $contact_sentence"
            case "$code" in 2|10|20|21|61|70) msg="$msg Nothing was installed." ;; esac
        fi
        CLIENT_POPUP="$msg"; return 0
    fi
    if [ "$code" -eq 0 ]; then
        case "$OUTCOME" in
            noop) msg="Your XDRAIV security agent is already up to date. No further action is needed." ;;
            rollback_ok|rollback_ar_ok) msg="The XDRAIV agent update was undone successfully." ;;
            dry_run|dry_rollback) msg="Check completed. No changes were made to your XDRAIV security agent." ;;
            *) msg="Your XDRAIV security agent was updated successfully. No further action is needed." ;;
        esac
    else
        msg="The XDRAIV security agent update could not be completed. $contact_sentence"
        case "$code" in
            # nothing was written, or the previous configuration was restored successfully
            2|10|11|13|20|21|30|31|40|50|70) msg="$msg Your computer was left unchanged." ;;
        esac
    fi
    CLIENT_POPUP="$msg"
}

# --- config parsing -----------------------------------------------------------
# Prints "LINE<TAB>KIND<TAB>VALUE" for <client><server><address> (KIND=server)
# and <client><enrollment><manager_address> (KIND=enrollment). XML comments ignored.
list_addresses() {
    awk '
    { s=$0; out=""
      while (length(s)>0) {
        if (inc) { p=index(s,"-->"); if (p==0) { s="" } else { s=substr(s,p+3); inc=0 } }
        else { p=index(s,"<!--"); if (p==0) { out=out s; s="" } else { out=out substr(s,1,p-1); s=substr(s,p+4); inc=1 } }
      }
      t=out
      while (match(t, /<[^>]*>/)) {
        tag=substr(t,RSTART,RLENGTH); t=substr(t,RSTART+RLENGTH)
        n=tag; sub(/^<\/?/,"",n); sub(/[ \t\/>].*$/,"",n)
        if (substr(tag,2,1)=="/") { if (n=="client") c=0; if (n=="server") sv=0; if (n=="enrollment") en=0; continue }
        if (substr(tag,length(tag)-1,1)=="/") continue
        if (n=="client") c=1
        if (n=="server" && c) sv=1
        if (n=="enrollment" && c) en=1
        v=t; sub(/<.*$/,"",v); gsub(/^[ \t\r]+|[ \t\r]+$/,"",v)
        if (n=="address" && c && sv) printf "%d\tserver\t%s\n", NR, v
        if (n=="manager_address" && c && en) printf "%d\tenrollment\t%s\n", NR, v
      }
    }' "$1"
}

# rewrite_conf <in> <out> <lines "12 30"> <target>
# Replaces the tag value only on the given lines; every other byte is kept.
rewrite_conf() {
    local total has_nl=1
    total=$(awk 'END{print NR}' "$1")
    [ -n "$(tail -c 1 "$1")" ] && has_nl=0
    awk -v L=" $3 " -v T="$4" -v total="$total" -v has_nl="$has_nl" '
    {
        line=$0
        if (index(L, " " NR " ")) {
            gsub(/<address>[^<]*<\/address>/, "<address>" T "</address>", line)
            gsub(/<manager_address>[^<]*<\/manager_address>/, "<manager_address>" T "</manager_address>", line)
        }
        printf "%s", line
        if (NR < total || has_nl) printf "\n"
    }' "$1" >"$2"
}

# only_lines_changed <old> <new> <lines>: 0 if the files differ only on <lines>
only_lines_changed() {
    awk -v L=" $3 " '
    NR==FNR { a[FNR]=$0; n=FNR; next }
    { if (a[FNR] != $0 && !index(L, " " FNR " ")) bad=1; m=FNR }
    END { if (n != m) bad=1; exit bad }' "$1" "$2" || return 1
    [ "$(tail -c 1 "$1" | od -An -c)" = "$(tail -c 1 "$2" | od -An -c)" ]
}

# Well-formedness check. ossec.conf may hold several <ossec_config> roots, so
# it is wrapped in a synthetic root first.
# Strict well-formedness check with xmllint (or python3). ossec.conf may hold several
# <ossec_config> roots, so it is wrapped in a synthetic root first. A UTF-8 BOM and
# <?xml ...?> declarations are dropped (they are not allowed inside the wrapper).
# Returns 0 = valid, 1 = not well-formed, 2 = no strict parser on this host.
xml_strict() {
    local f="$1" wrapped="$WORK/validate.xml" bom
    bom=$(printf '\357\273\277')
    { printf '<xdraiv_root>\n'; sed '1s/^'"$bom"'//; s/<?xml[^?]*?>//g' "$f"; printf '\n</xdraiv_root>\n'; } >"$wrapped"
    if command -v xmllint >/dev/null 2>&1; then
        xmllint --noout "$wrapped" 2>>"$WORK/run.log" && return 0
        return 1
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys,xml.etree.ElementTree as E; E.parse(sys.argv[1])' "$wrapped" 2>>"$WORK/run.log" && return 0
        return 1
    fi
    return 2
}

# Lenient tag-balance check (comments skipped). Wazuh's own parser is lenient, e.g. the
# default macOS ossec.conf has unescaped && in a <command>, which strict XML rejects.
xml_balanced() {
    local f="$1" wrapped="$WORK/validate-balanced.xml"
    { echo "<xdraiv_root>"; cat "$f"; echo "</xdraiv_root>"; } >"$wrapped"
    awk '
    { s=$0; out=""
      while (length(s)>0) {
        if (inc) { p=index(s,"-->"); if (p==0) { s="" } else { s=substr(s,p+3); inc=0 } }
        else { p=index(s,"<!--"); if (p==0) { out=out s; s="" } else { out=out substr(s,1,p-1); s=substr(s,p+4); inc=1 } }
      }
      t=out
      while (match(t, /<[^>]*>/)) {
        tag=substr(t,RSTART,RLENGTH); t=substr(t,RSTART+RLENGTH)
        if (substr(tag,2,1)=="?" || substr(tag,2,1)=="!") continue
        if (substr(tag,length(tag)-1,1)=="/") continue
        n=tag; sub(/^<\/?/,"",n); sub(/[ \t\/>].*$/,"",n)
        if (substr(tag,2,1)=="/") { if (d<1 || st[d]!=n) { bad=1; exit } d-- } else { st[++d]=n }
      }
    }
    END { if (bad || d!=0 || inc) exit 1 }' "$wrapped"
}

# validate_rewrite <original> <new>: the rewrite must not make ossec.conf worse.
# Original passes strict validation -> the new file must pass it too.
# Original fails strict validation -> strict validation is not required; the new file must
# pass the tag-balance check (the caller has already checked that only the address lines changed).
validate_rewrite() {
    local orig="$1" new="$2" rc
    xml_strict "$orig"; rc=$?
    if [ "$rc" = 0 ]; then
        xml_strict "$new" && { info "XML validation: strict check passed"; return 0; }
        err "new ossec.conf failed XML validation (the original passed it)"
        return 1
    fi
    if [ "$rc" = 2 ]; then
        info "XML validation: no xmllint/python3, using the tag-balance check"
    else
        info "XML validation: the original ossec.conf is not strict XML (accepted by Wazuh); using the tag-balance check"
    fi
    xml_balanced "$new" && return 0
    err "new ossec.conf failed the tag-balance check"
    return 1
}

# --- environment checks -------------------------------------------------------
check_admin() {
    if [ -n "$TEST_ROOT" ]; then
        [ "${XDRAIV_TEST_NOT_ADMIN:-0}" = 1 ] && { err "must run as root"; RESULT_MSG="not root"; OUTCOME="not_admin"; finish $EXIT_NOT_ADMIN; }
        return 0
    fi
    if [ "$(id -u)" -ne 0 ]; then
        err "must run as root (use sudo)"; RESULT_MSG="not root"; OUTCOME="not_admin"; finish $EXIT_NOT_ADMIN
    fi
}

resolve_fqdn() { # prints IPv4/IPv6 addresses, one per line
    if [ -n "$TEST_ROOT" ]; then
        [ "${XDRAIV_TEST_DNS:-}" = FAIL ] && return 1
        printf '%s\n' "${XDRAIV_TEST_DNS:-192.0.2.10}" | tr ' ' '\n' | grep -v '^$'
        return 0
    fi
    os_resolve "$1"
}

tcp_check() { # host port
    if [ -n "$TEST_ROOT" ]; then
        local v
        if [ "$2" = 1514 ]; then v="${XDRAIV_TEST_TCP_1514:-ok}"; else v="${XDRAIV_TEST_TCP_1515:-ok}"; fi
        [ "$v" = ok ]; return
    fi
    if command -v nc >/dev/null 2>&1; then
        os_nc_check "$1" "$2" && return 0
    fi
    # bash /dev/tcp fallback with a 5s guard
    ( exec 3<>"/dev/tcp/$1/$2" ) 2>/dev/null &
    local pid=$! i=0
    while [ $i -lt 10 ]; do
        if ! kill -0 "$pid" 2>/dev/null; then wait "$pid"; return $?; fi
        sleep 0.5; i=$((i + 1))
    done
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    return 1
}

restart_agent() { # update branch
    if [ -n "$TEST_ROOT" ]; then
        "$OSSEC_DIR/bin/wazuh-control" restart >>"$WORK/run.log" 2>&1; return $?
    fi
    os_restart_agent >>"$WORK/run.log" 2>&1
}

# --- restart hardening (v1.0.2) -------------------------------------------------
# Seen on macOS with Wazuh 4.11.2: "wazuh-control restart" printed
# "wazuh-agentd: Process <pid> not used by Wazuh, removing .. / wazuh-agentd did not start",
# returned nonzero and left agentd dead, while a later start worked. So after every restart:
# if the restart command failed or agentd is not running, retry once (stop, wait, remove stale
# agentd pid files, start; macOS: then launchctl kickstart). If agentd is still not running,
# there is no point waiting for a connection.
RESTART_RETRY_SLEEP=3

ctl_log() { # run a service command, output -> run log
    "$@" >>"$WORK/run.log" 2>&1
}

agent_running() { # os_agent_running; an agentd that is still starting up gets 2s
    os_agent_running && return 0
    sleep 2
    os_agent_running
}

stop_agent_svc() {
    if [ -n "$TEST_ROOT" ] && [ "$BRANCH" = update ]; then ctl_log "$OSSEC_DIR/bin/wazuh-control" stop
    else ctl_log os_stop_agent; fi
}

start_agent_svc() {
    local rc=0
    if [ -n "$TEST_ROOT" ]; then ctl_log "$OSSEC_DIR/bin/wazuh-control" start || rc=$?
    elif [ "$BRANCH" = update ] && [ -x "$OSSEC_DIR/bin/wazuh-control" ]; then ctl_log "$OSSEC_DIR/bin/wazuh-control" start || rc=$?
    else ctl_log os_start_agent || rc=$?; fi
    return $rc
}

remove_stale_agentd_pids() { # $OSSEC_DIR/var/run agentd pid files whose process is not a live agentd
    local f pid cmd found=0
    for f in "$OSSEC_DIR"/var/run/*agentd*.pid "$OSSEC_DIR"/var/run/*/*agentd*.pid; do
        [ -f "$f" ] || continue
        pid=$(tr -cd '0-9' <"$f" 2>/dev/null)
        [ -n "$pid" ] || pid=$(printf '%s' "${f##*/}" | tr -cd '0-9')
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            cmd=$(ps -p "$pid" -o comm= 2>/dev/null)
            case "$cmd" in *agentd*) continue ;; esac
            [ -z "$cmd" ] && continue   # cannot tell: leave it to wazuh-control
        fi
        if rm -f "$f" 2>/dev/null; then info "removed stale pid file $f"; found=1; fi
    done
    [ "$found" = 1 ] || info "no stale agentd pid files in $OSSEC_DIR/var/run"
    return 0
}

retry_agent_start() { # why -> 0 if agentd is running afterwards
    local rc
    warn "agent $1; retrying once: stop, wait ${RESTART_RETRY_SLEEP}s, clear stale pid files, start"
    stop_agent_svc || info "the agent stop command reported an error (continuing)"
    sleep "$RESTART_RETRY_SLEEP"
    remove_stale_agentd_pids
    info "starting the Wazuh agent again"
    if start_agent_svc; then rc=0; else rc=1; warn "the agent start command reported an error"; fi
    if agent_running; then info "wazuh-agentd is running after the retry"; return 0; fi
    if [ "$OS_FLAVOR" = macos ] && [ -z "$TEST_ROOT" ] && command -v launchctl >/dev/null 2>&1; then
        info "wazuh-agentd still not running; trying: launchctl kickstart -k system/com.wazuh.agent"
        ctl_log launchctl kickstart -k system/com.wazuh.agent || warn "launchctl kickstart reported an error"
        if agent_running; then info "wazuh-agentd is running after launchctl kickstart"; return 0; fi
    fi
    err "wazuh-agentd is not running after the retry (start rc=$rc)"
    return 1
}

ensure_agent_started() { # restart-command-rc -> 0 if agentd is running (after a retry if needed)
    local why=""
    if ! agent_running; then why="is not running after the restart"
    elif [ "$1" -ne 0 ]; then why="restart command failed"
    fi
    [ -z "$why" ] && return 0
    retry_agent_start "$why"
}

set_agent_paths() {
    CONF="$OSSEC_DIR/etc/ossec.conf"
    KEYS="$OSSEC_DIR/etc/client.keys"
    OSSEC_LOG="$OSSEC_DIR/logs/ossec.log"
    AR_BIN="$OSSEC_DIR/active-response/bin"
}

read_agent_version() {
    local v
    v=$("$OSSEC_DIR/bin/wazuh-control" info -v 2>/dev/null | head -n 1)
    [ -z "$v" ] && v=$(sed -n 's/^VERSION="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${TEST_ROOT}/etc/ossec-init.conf" 2>/dev/null | head -n 1)
    [ -n "$v" ] && AGENT_VERSION="$v"
    return 0
}

detect_agent() { # update branch: ossec.conf exists
    if [ -x "$OSSEC_DIR/bin/wazuh-analysisd" ] || [ -x "$OSSEC_DIR/bin/ossec-analysisd" ]; then
        err "$OSSEC_DIR is a Wazuh MANAGER install, not an agent; refusing"; RESULT_MSG="manager install"; OUTCOME="manager_install"; finish $EXIT_NO_AGENT
    fi
    if [ ! -e "$OSSEC_DIR/bin/wazuh-agentd" ] && [ ! -e "$OSSEC_DIR/bin/ossec-agentd" ]; then
        err "$CONF exists but the Wazuh agent binaries are missing in $OSSEC_DIR/bin (damaged install); not touching it"
        RESULT_MSG="damaged agent install"; OUTCOME="leftover"; finish $EXIT_LEFTOVER
    fi
    read_agent_version
    info "Wazuh agent found: $OSSEC_DIR (version $AGENT_VERSION) -> update flow"
}

identity_snapshot() {
    if [ -f "$KEYS" ]; then
        KEYS_HASH=$(sha256_of "$KEYS")
        AGENT_ID=$(awk 'NF>=4 && $1 !~ /^#/ {print $1; exit}' "$KEYS")
        AGENT_NAME=$(awk 'NF>=4 && $1 !~ /^#/ {print $2; exit}' "$KEYS")
        info "Agent identity: id=${AGENT_ID:-?} name=${AGENT_NAME:-?} client.keys sha256=${KEYS_HASH:0:16}..."
    else
        warn "client.keys not found ($KEYS); agent may not be enrolled yet"
        note keys "client.keys not found; the agent may not be enrolled yet"
        KEYS_HASH="(none)"
    fi
}

# precheck_host <host>: DNS (names only) + TCP 1514 (exit 20/21); TCP 1515 is info only.
precheck_host() {
    local ips what="changed"
    [ "$BRANCH" = install ] && what="installed"
    CHECK_HOST="$1"
    if ! is_ip_literal "$1"; then
        ips=$(resolve_fqdn "$1")
        if [ -z "$ips" ]; then
            err "DNS resolution of $1 failed; nothing was $what"; RESULT_MSG="DNS failure"; OUTCOME="dns"; finish $EXIT_DNS
        fi
        info "DNS $1 -> $(printf '%s' "$ips" | tr '\n' ' ')"
    fi
    if tcp_check "$1" 1514; then
        info "TCP $1:1514 reachable"
    else
        err "TCP $1:1514 not reachable; nothing was $what"; RESULT_MSG="port 1514 unreachable"; OUTCOME="port"; finish $EXIT_PORT
    fi
    if tcp_check "$1" 1515; then info "TCP $1:1515 reachable (enrollment)"
    elif [ "$BRANCH" = install ]; then
        warn "TCP $1:1515 (enrollment) not reachable; the new agent may fail to register"
        note p1515 "TCP 1515 (enrollment port) not reachable; the agent may fail to register"
    else
        warn "TCP $1:1515 not reachable (enrollment port; info only, not needed for this change)"
        note p1515 "TCP 1515 (enrollment port) not reachable; not needed for this change"
    fi
}

# --- active-response payloads -------------------------------------------------
ar_plan() { # sets AR_TODO (names that are missing or differ)
    AR_TODO=""
    mkdir -p "$WORK/ar"
    local n
    for n in $AR_FILES; do
        ar_payload "$n" >"$WORK/ar/$n"
        if [ ! -f "$AR_BIN/$n" ]; then
            AR_TODO="$AR_TODO $n"; info "AR script $n: missing -> will install"
        elif [ "$(sha256_of "$AR_BIN/$n")" != "$(sha256_of "$WORK/ar/$n")" ]; then
            AR_TODO="$AR_TODO $n"; info "AR script $n: differs -> will update"
        else
            info "AR script $n: up to date"
        fi
    done
    AR_TODO="${AR_TODO# }"
}

ar_install() {
    local n grp
    [ -d "$AR_BIN" ] || { err "active-response dir not found: $AR_BIN"; return 1; }
    grp=$(os_file_group "$AR_BIN")
    [ -z "$grp" ] && grp="wazuh"
    for n in $AR_TODO; do
        if [ -f "$AR_BIN/$n" ]; then
            cp -p "$AR_BIN/$n" "$BACKUP_DIR/ar/$n" || return 1
            echo "ar_replaced $n" >>"$BACKUP_DIR/manifest"
        else
            echo "ar_new $n" >>"$BACKUP_DIR/manifest"
        fi
        cat "$WORK/ar/$n" >"$AR_BIN/$n.xdraiv-tmp" || return 1
        if [ "$(id -u)" -eq 0 ]; then
            chown "root:$grp" "$AR_BIN/$n.xdraiv-tmp" || return 1
        fi
        chmod 750 "$AR_BIN/$n.xdraiv-tmp" || return 1
        mv -f "$AR_BIN/$n.xdraiv-tmp" "$AR_BIN/$n" || return 1
        [ "$(sha256_of "$AR_BIN/$n")" = "$(sha256_of "$WORK/ar/$n")" ] || return 1
        AR_CHANGED="$AR_CHANGED${AR_CHANGED:+, }$n"
        if [ "$(id -u)" -eq 0 ]; then info "Installed AR script $AR_BIN/$n (root:$grp 750)"
        else info "Installed AR script $AR_BIN/$n (750; chown skipped: not root)"; fi
    done
    return 0
}

ar_restore_from_backup() { # backup dir
    local kind n ok=0
    [ -f "$1/manifest" ] || return 0
    while read -r kind n; do
        case "$kind" in
            ar_replaced) cat "$1/ar/$n" >"$AR_BIN/$n" || ok=1 ;;
            ar_new) rm -f "$AR_BIN/$n" || ok=1 ;;
        esac
    done <"$1/manifest"
    return $ok
}

# --- connection check ---------------------------------------------------------
file_size() { if [ -f "$1" ]; then wc -c <"$1" | tr -d ' '; else echo 0; fi; }

wait_connected() { # offset timeout -> 0 if a NEW "Connected to the server" line appears
    local off="$1" to="$2" start now size line
    start=$(date +%s)
    while :; do
        size=$(file_size "$OSSEC_LOG")
        [ "$size" -lt "$off" ] && off=0   # log rotated/truncated
        line=$(tail -c +"$((off + 1))" "$OSSEC_LOG" 2>/dev/null | grep 'Connected to the server' | tail -n 1)
        if [ -n "$line" ]; then CONNECTED_LINE="$line"; return 0; fi
        now=$(date +%s)
        [ $((now - start)) -ge "$to" ] && break
        sleep 2
    done
    CONNECTED_LINE="no new 'Connected to the server' line within ${to}s"
    tail -c +"$((off + 1))" "$OSSEC_LOG" 2>/dev/null | grep -E 'ERROR|WARNING' | tail -n 5 | while read -r l; do warn "ossec.log: $l"; done
    return 1
}

restart_and_wait() { # timeout -> 0 connected; 1 not connected; 2 agentd not running (no wait)
    local off rc=0
    off=$(file_size "$OSSEC_LOG")
    info "Restarting the Wazuh agent ..."
    restart_agent || rc=$?
    if [ "$rc" -ne 0 ]; then
        warn "agent restart command failed (exit $rc)"
        note restart "the agent restart command reported an error"
    fi
    if ! ensure_agent_started "$rc"; then
        CONNECTED_LINE="wazuh-agentd not running after the restart and one retry"
        return 2
    fi
    info "Waiting up to ${1}s for a new 'Connected to the server' line in $OSSEC_LOG"
    wait_connected "$off" "$1"
}

# --- backup / rollback --------------------------------------------------------
make_backup_dir() {
    BACKUP_DIR="$OSSEC_DIR/backup/xdraiv-update/$(date '+%Y%m%d-%H%M%S')"
    [ -e "$BACKUP_DIR" ] && BACKUP_DIR="$BACKUP_DIR-$$"
    mkdir -p "$BACKUP_DIR/ar" || return 1
    chmod 700 "$OSSEC_DIR/backup/xdraiv-update" "$BACKUP_DIR" 2>/dev/null
    {
        echo "# XDRAIV agent install-or-update backup - script v$SCRIPT_VERSION - $(date)"
        echo "# mode=$BRANCH target=$(target_label)"
    } >"$BACKUP_DIR/manifest"
    if [ -f "$KEYS" ]; then
        cp -p "$KEYS" "$BACKUP_DIR/client.keys.readonly-copy" && chmod 400 "$BACKUP_DIR/client.keys.readonly-copy"
    fi
    info "Backup directory: $BACKUP_DIR"
}

restore_conf() { # backup file -> overwrite in place (keeps owner/mode/SELinux label)
    cat "$1" >"$CONF" && cmp -s "$1" "$CONF"
}

do_rollback() {
    local latest="" d
    for d in "$OSSEC_DIR/backup/xdraiv-update/"2*; do   # glob expands sorted
        [ -d "$d" ] && latest="$d"
    done
    if [ -z "$latest" ] || [ ! -f "$latest/manifest" ]; then
        err "no backup found under $OSSEC_DIR/backup/xdraiv-update"; RESULT_MSG="no backup"; OUTCOME="no_backup"; finish $EXIT_NO_BACKUP
    fi
    BACKUP_DIR="$latest"
    info "Rolling back from $latest"
    if [ "$DRY_RUN" = 1 ]; then
        info "[dry-run] would restore: $(grep -v '^#' "$latest/manifest" | tr '\n' ' ')"
        RESULT_MSG="dry-run rollback"; OUTCOME="dry_rollback"; finish $EXIT_OK
    fi
    if [ -f "$latest/ossec.conf" ]; then
        restore_conf "$latest/ossec.conf" || { err "could not restore ossec.conf"; RESULT_MSG="rollback failed"; OUTCOME="rollback_failed"; finish $EXIT_ROLLBACK_FAILED; }
        info "Restored ossec.conf"
    fi
    ar_restore_from_backup "$latest" || { err "could not restore AR scripts"; RESULT_MSG="rollback failed"; OUTCOME="rollback_failed"; finish $EXIT_ROLLBACK_FAILED; }
    echo "# rolled back $(date)" >>"$latest/manifest"
    if grep -q '^conf ' "$latest/manifest"; then
        restart_and_wait "$TIMEOUT"; rc=$?
        if [ "$rc" = 0 ]; then
            RESULT_MSG="rolled back and reconnected"; OUTCOME="rollback_ok"; finish $EXIT_OK
        fi
        if [ "$rc" = 2 ]; then note conn "agent is not running after the rollback restart and one retry"
        else note conn "agent has not logged a new connection since the rollback restart"; fi
        RESULT_MSG="rolled back but agent did not reconnect"; OUTCOME="rollback_not_connected"; finish $EXIT_ROLLBACK_NOT_CONNECTED
    fi
    RESULT_MSG="rolled back (AR scripts only, no restart needed)"; OUTCOME="rollback_ar_ok"; finish $EXIT_OK
}

# --- install (no agent) ---------------------------------------------------------
resolve_company() {
    local tries=0 rc
    if [ -n "$HARDCODED_COMPANY" ]; then COMPANY="$HARDCODED_COMPANY"; info "Company: $COMPANY (fixed in this build)"; return 0; fi
    if [ -n "$COMPANY" ]; then info "Company: $COMPANY (--company)"; return 0; fi
    while [ "$tries" -lt 3 ]; do
        tries=$((tries + 1))
        ask "XDRAIV agent installation - enter your company name (as provided by XDRAIV):" ""; rc=$?
        case "$rc" in
            0) COMPANY=$(trim "$PROMPT_REPLY")
               if [ -n "$(slug_company "$COMPANY")" ]; then info "Company: $COMPANY (entered)"; return 0; fi
               warn "a company name with letters or digits is required" ;;
            1) err "installation cancelled at the company prompt"; RESULT_MSG="cancelled by the user"; OUTCOME="install_cancelled"; finish $EXIT_CANCELLED ;;
            *) err "no Wazuh agent found and no company given; pass --company NAME (no terminal or GUI to ask)"
               RESULT_MSG="bad arguments"; OUTCOME="usage"; FAIL_REASON="--company NAME is required to install the agent (no terminal or GUI to ask)"
               finish $EXIT_USAGE ;;
        esac
    done
    err "no valid company name entered"; RESULT_MSG="cancelled (no company)"; OUTCOME="install_cancelled"; finish $EXIT_CANCELLED
}

# install_wait <offset> <seconds>: 0 connected, 2 manager error (INSTALL_ERR), 1 neither in time.
install_wait() {
    local off="$1" to="$2" start now size txt
    start=$(date +%s)
    while :; do
        size=$(file_size "$OSSEC_LOG")
        [ "$size" -lt "$off" ] && off=0
        txt=$(tail -c +"$((off + 1))" "$OSSEC_LOG" 2>/dev/null)
        if printf '%s\n' "$txt" | grep -Eq 'ERROR: Invalid group:.*\(from manager\)'; then INSTALL_ERR="invalid_group"; return 2; fi
        if printf '%s\n' "$txt" | grep -Eq 'ERROR: Duplicate agent name:.*\(from manager\)'; then INSTALL_ERR="duplicate"; return 2; fi
        if printf '%s\n' "$txt" | grep -Eq 'ERROR: Unable to add agent \(from manager\)'; then INSTALL_ERR="unable_to_add"; return 2; fi
        CONNECTED_LINE=$(printf '%s\n' "$txt" | grep 'Connected to the server' | tail -n 1)
        [ -n "$CONNECTED_LINE" ] && return 0
        now=$(date +%s)
        [ $((now - start)) -ge "$to" ] && return 1
        sleep 2
    done
}

# Changes <agent_name> in ossec.conf (or adds it to <enrollment>). Name is [a-z0-9-] only.
set_agent_name_in_conf() { # name
    local new="$WORK/ossec.conf.rename"
    if grep -q '<agent_name>[^<]*</agent_name>' "$CONF"; then
        sed "s#<agent_name>[^<]*</agent_name>#<agent_name>$1</agent_name>#" "$CONF" >"$new" || return 1
    elif grep -q '<enrollment>' "$CONF"; then
        awk -v n="$1" '{ print } !done && /<enrollment>/ { print "      <agent_name>" n "</agent_name>"; done=1 }' "$CONF" >"$new" || return 1
    else
        return 1
    fi
    validate_rewrite "$CONF" "$new" || return 1
    cat "$new" >"$CONF" && grep -q "<agent_name>$1</agent_name>" "$CONF"
}

install_fail() { # code outcome result [reason]
    OUTCOME="$2"; RESULT_MSG="$3"
    [ -n "${4:-}" ] && FAIL_REASON="$4"
    finish "$1"
}

install_agent() {
    local off rc first tries=0 newname
    BRANCH="install"; POPUP_TITLE="XDRAIV Agent Install"
    info "No Wazuh agent found ($CONF does not exist) -> install flow"
    if os_leftover; then
        err "a Wazuh agent package, folder or service exists but $CONF is missing; refusing to install over it"
        install_fail $EXIT_LEFTOVER leftover "damaged or leftover agent install"
    fi
    resolve_company
    INSTALL_GROUP=$(slug_company "$COMPANY")
    if [ -n "$AGENT_NAME_OPT" ]; then INSTALL_NAME="$AGENT_NAME_OPT"
    else INSTALL_NAME=$(build_agent_name "$INSTALL_GROUP" "$(os_hostname)" "$(desktop_user)"); fi
    INSTALL_PKG=$(os_pkg_label)
    info "Install plan: wazuh-agent $WAZUH_PIN${INSTALL_PKG:+ ($INSTALL_PKG)}, manager $INSTALL_HOST, group '$INSTALL_GROUP', agent name '$INSTALL_NAME'"
    if [ "$DRY_RUN" = 1 ]; then
        info "[dry-run] would install the agent against $INSTALL_HOST; nothing installed"
        install_fail $EXIT_OK dry_install "dry-run, nothing installed"
    fi
    precheck_host "$INSTALL_HOST"
    notify "Installing the XDRAIV security agent..."
    off=$(file_size "$OSSEC_LOG")
    if ! os_install_agent; then
        err "install failed: ${FAIL_REASON:-unknown error}"
        if [ "$INSTALL_STAGE" = download ]; then install_fail $EXIT_DOWNLOAD install_download "package download failed"; fi
        install_fail $EXIT_PKG install_pkg "package install failed"
    fi
    INSTALLED=1
    set_agent_paths
    if [ ! -f "$CONF" ]; then
        err "the package installed but $CONF does not exist"
        install_fail $EXIT_PKG install_pkg "package install failed" "the package did not create $CONF"
    fi
    read_agent_version
    info "Installed: $OSSEC_DIR (version $AGENT_VERSION); ossec.conf manager address: $(list_addresses "$CONF" | awk -F '\t' '$2=="server"{print $3; exit}')"

    # active-response scripts right away (no restart needed: execd runs them on demand)
    if [ "$SKIP_AR" = 0 ]; then
        if make_backup_dir; then
            ar_plan; AR_PLANNED=1
            if [ -n "$AR_TODO" ] && ! ar_install; then
                err "active-response install failed; restoring"
                ar_restore_from_backup "$BACKUP_DIR"; AR_CHANGED="failed (restored)"
            fi
        else
            warn "cannot create backup directory; active-response scripts not installed"; AR_CHANGED="failed (restored)"
        fi
    fi

    info "Starting the Wazuh agent ..."
    os_start_agent >>"$WORK/run.log" 2>&1 || warn "the agent start command reported an error"
    if ! os_agent_running; then
        sleep 3
        if ! os_agent_running; then
            retry_agent_start "is not running after the start" || install_fail $EXIT_SERVICE install_service "agent service not running"
        fi
    fi
    while :; do
        first=10; [ "$TIMEOUT" -lt "$first" ] && first="$TIMEOUT"
        info "Waiting up to ${TIMEOUT}s for 'Connected to the server' (or a manager error) in $OSSEC_LOG"
        install_wait "$off" "$first"; rc=$?
        if [ "$rc" = 1 ]; then
            # same as the dashboard command: no connection after the first seconds -> one restart
            info "not connected after ${first}s; restarting the agent once"
            rc=0; os_restart_agent >>"$WORK/run.log" 2>&1 || rc=$?
            [ "$rc" = 0 ] || warn "agent restart reported an error (exit $rc)"
            ensure_agent_started "$rc" || install_fail $EXIT_SERVICE install_service "agent service not running after the restart"
            install_wait "$off" "$((TIMEOUT - first))"; rc=$?
        fi
        case "$rc" in
            0)
                info "Agent connected: $CONNECTED_LINE"
                if [ "$AR_CHANGED" = "failed (restored)" ]; then install_fail $EXIT_AR install_ar_fail "installed, AR install failed"; fi
                if [ "$tries" -gt 0 ]; then install_fail $EXIT_OK installed_renamed "installed (renamed)"; fi
                install_fail $EXIT_OK installed "installed" ;;
            2)
                case "$INSTALL_ERR" in
                    invalid_group) err "manager: invalid group '$INSTALL_GROUP'"; install_fail $EXIT_INVALID_GROUP install_invalid_group "invalid group" ;;
                    unable_to_add) err "manager: unable to add agent"; install_fail $EXIT_UNABLE_TO_ADD install_unable_to_add "unable to add agent" ;;
                esac
                warn "the manager already has an agent named '$INSTALL_NAME'"
                os_stop_agent >>"$WORK/run.log" 2>&1 || true
                tries=$((tries + 1))
                if [ "$tries" -gt 3 ]; then install_fail $EXIT_DUPLICATE install_duplicate "duplicate agent name"; fi
                ask "The name '$INSTALL_NAME' is already used by another XDRAIV agent. Enter a different agent name:" "$INSTALL_NAME-2"; rc=$?
                [ "$rc" = 0 ] || install_fail $EXIT_DUPLICATE install_duplicate "duplicate agent name$([ "$rc" = 1 ] && echo ', retry cancelled')"
                newname=$(printf '%s' "$PROMPT_REPLY" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9-' | cut -c1-64)
                if [ -z "$newname" ] || [ "$newname" = "$INSTALL_NAME" ]; then install_fail $EXIT_DUPLICATE install_duplicate "duplicate agent name, no new name"; fi
                set_agent_name_in_conf "$newname" || install_fail $EXIT_RENAME install_rename_failed "agent name change failed"
                INSTALL_NAME="$newname"
                info "agent name changed to '$INSTALL_NAME' in ossec.conf; starting the agent again"
                off=$(file_size "$OSSEC_LOG")
                os_start_agent >>"$WORK/run.log" 2>&1 || warn "the agent start command reported an error"
                ;;
            *)
                CONNECTED_LINE="no 'Connected to the server' line within ${TIMEOUT}s"
                install_fail $EXIT_UNVERIFIED install_unverified "connection could not be verified" ;;
        esac
    done
}

# --- main ---------------------------------------------------------------------
main() {
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/xdraiv-install-or-update.XXXXXX") || WORK=""
    parse_args "$@"
    chmod 700 "$WORK"
    [ -z "$OSSEC_DIR" ] && OSSEC_DIR="$DEFAULT_OSSEC_DIR"
    SYS_ROOT="$TEST_ROOT"
    if [ -n "$TEST_ROOT" ]; then OSSEC_DIR="$TEST_ROOT$OSSEC_DIR"; XDRAIV_MOCK_ROOT="$TEST_ROOT"; export XDRAIV_MOCK_ROOT; fi
    LOG_DIR="$SYS_ROOT$DEFAULT_LOG_DIR"
    info "XDRAIV agent install-or-update v$SCRIPT_VERSION ($OS_FLAVOR) manager=$(target_label)$([ "$DRY_RUN" = 1 ] && echo ' [DRY-RUN]')$([ -n "$TEST_ROOT" ] && echo " [TEST MODE root=$TEST_ROOT]")"

    check_admin
    set_agent_paths
    if [ ! -f "$CONF" ]; then
        if [ "$UPDATE_ONLY" = 1 ] || [ "$DO_ROLLBACK" = 1 ]; then
            err "Wazuh agent not found: $CONF does not exist"; RESULT_MSG="agent not found"; OUTCOME="no_agent"; finish $EXIT_NO_AGENT
        fi
        require_manager install
        [ -n "$ENROLL_PASS" ] || usage_error "--password PASS is required for a fresh install (or set XDRAIV_ENROLL_PASS); nothing was installed"
        install_agent   # always ends in finish
    fi
    detect_agent
    # --rollback restores a backup and does not need the manager address
    [ "$DO_ROLLBACK" = 1 ] || require_manager update
    notify "Updating the XDRAIV security agent..."
    [ "$DO_ROLLBACK" = 1 ] && do_rollback
    identity_snapshot

    # 1. manager address plan: whatever the current address is, it is changed to the FQDN
    local change_lines="" entries line kind val server_count=0 l
    if [ "$ONLY_AR" = 0 ]; then
        entries=$(list_addresses "$CONF")
        while IFS="$(printf '\t')" read -r line kind val; do
            [ -z "$line" ] && continue
            l=$(lc "$val")
            [ "$kind" = server ] && server_count=$((server_count + 1))
            info "ossec.conf line $line: <$([ "$kind" = server ] && echo 'client><server><address' || echo 'enrollment><manager_address')> = $val"
            if [ "$kind" = enrollment ] && [ "$SKIP_ENROLLMENT" = 1 ]; then
                if [ "$l" != "$MANAGER_FQDN" ]; then
                    info "  enrollment manager_address left unchanged (--skip-enrollment)"
                    note enroll "enrollment <manager_address> is still '$val' (left unchanged because --skip-enrollment was given)"
                fi
                continue
            fi
            [ "$l" = "$MANAGER_FQDN" ] && continue
            info "  '$val' will be changed to $MANAGER_FQDN (whatever the current address is)"
            change_lines="$change_lines $line"
        done <<ENTRIES
$entries
ENTRIES
        if [ "$server_count" -eq 0 ]; then
            err "no <client><server><address> found in $CONF"; RESULT_MSG="no manager address in config"; OUTCOME="no_addr"; finish $EXIT_NO_ADDR
        fi
        # shellcheck disable=SC2086  # intentional word splitting of a number list
        change_lines=$(printf '%s\n' $change_lines | sort -un | tr '\n' ' ' | sed 's/ *$//')
    fi

    # 2. AR plan
    AR_TODO=""
    if [ "$SKIP_AR" = 0 ]; then ar_plan; AR_PLANNED=1; fi

    if [ -z "$change_lines" ] && [ -z "$AR_TODO" ]; then
        info "Nothing to do: agent already up to date ($(target_label))$([ "$SKIP_AR" = 0 ] && echo ', AR scripts current')"
        CONNECTED_LINE=$(grep 'Connected to the server' "$OSSEC_LOG" 2>/dev/null | tail -n 1)
        RESULT_MSG="no-op (already up to date)"; OUTCOME="noop"; finish $EXIT_OK
    fi

    # 3. pre-checks before any write
    [ -n "$change_lines" ] && precheck_host "$MANAGER_FQDN"

    # 4. dry run
    if [ "$DRY_RUN" = 1 ]; then
        if [ -n "$change_lines" ]; then
            rewrite_conf "$CONF" "$WORK/ossec.conf.new" "$change_lines" "$MANAGER_FQDN"
            info "[dry-run] planned ossec.conf change:"
            diff "$CONF" "$WORK/ossec.conf.new" 2>/dev/null | sed 's/^/    /' >&2
        fi
        [ -n "$AR_TODO" ] && info "[dry-run] would install/update AR scripts: $AR_TODO"
        change_lines_planned="$change_lines"
        RESULT_MSG="dry-run, nothing written"; OUTCOME="dry_run"; finish $EXIT_OK
    fi

    make_backup_dir || { err "cannot create backup directory"; RESULT_MSG="backup failed"; OUTCOME="write_fail"; finish $EXIT_WRITE; }

    # 5. AR scripts (no agent restart needed; execd runs them on demand)
    if [ -n "$AR_TODO" ]; then
        if ! ar_install; then
            err "active-response install failed; restoring previous AR files"
            ar_restore_from_backup "$BACKUP_DIR"
            AR_CHANGED="failed (restored)"
            RESULT_MSG="AR install failed"; OUTCOME="ar_fail"; finish $EXIT_AR
        fi
    fi

    # 6. manager address
    if [ -n "$change_lines" ]; then
        cp -p "$CONF" "$BACKUP_DIR/ossec.conf" || { err "cannot back up ossec.conf"; RESULT_MSG="backup failed"; OUTCOME="write_fail"; finish $EXIT_WRITE; }
        echo "conf ossec.conf" >>"$BACKUP_DIR/manifest"
        rewrite_conf "$CONF" "$WORK/ossec.conf.new" "$change_lines" "$MANAGER_FQDN"
        if ! only_lines_changed "$CONF" "$WORK/ossec.conf.new" "$change_lines"; then
            err "internal check failed: rewrite touched more than the address lines; nothing written"
            RESULT_MSG="rewrite check failed"; OUTCOME="write_fail"; finish $EXIT_WRITE
        fi
        if ! validate_rewrite "$CONF" "$WORK/ossec.conf.new"; then
            err "new ossec.conf failed XML validation; nothing written"; RESULT_MSG="validation failed"; OUTCOME="write_fail"; finish $EXIT_WRITE
        fi
        if ! restore_conf "$WORK/ossec.conf.new"; then
            err "writing ossec.conf failed; restoring backup"
            restore_conf "$BACKUP_DIR/ossec.conf" || { RESULT_MSG="write AND restore failed"; OUTCOME="rollback_failed"; finish $EXIT_ROLLBACK_FAILED; }
            RESULT_MSG="write failed (restored)"; OUTCOME="write_fail"; finish $EXIT_WRITE
        fi
        ADDR_CHANGED=1
        info "ossec.conf updated (lines $change_lines -> $MANAGER_FQDN)"

        restart_and_wait "$TIMEOUT"; rc=$?
        if [ "$rc" != 0 ]; then
            START_FAILED=0
            if [ "$rc" = 2 ]; then
                START_FAILED=1
                err "agent failed to start with the new configuration (wazuh-agentd not running after the restart and one retry); rolling back ossec.conf"
            else
                err "agent did not reconnect to $MANAGER_FQDN within ${TIMEOUT}s; rolling back ossec.conf"
            fi
            if ! restore_conf "$BACKUP_DIR/ossec.conf"; then
                err "ROLLBACK FAILED: copy $BACKUP_DIR/ossec.conf to $CONF manually and restart the agent"
                RESULT_MSG="rollback failed"; OUTCOME="rollback_failed"; finish $EXIT_ROLLBACK_FAILED
            fi
            ADDR_CHANGED=0
            echo "# auto-rolled back $(date)" >>"$BACKUP_DIR/manifest"
            restart_and_wait "$TIMEOUT"; rc=$?
            if [ "$rc" = 0 ]; then
                info "previous configuration restored and agent reconnected"
            elif [ "$rc" = 2 ]; then
                warn "previous configuration restored, but the agent is not running (restart and retry failed)"
                note conn "previous configuration restored, but the agent is not running"
            else
                warn "previous configuration restored, but agent has not reconnected yet"
                note conn "previous configuration restored, but the agent has not reconnected yet"
            fi
            if [ "$START_FAILED" = 1 ]; then
                RESULT_MSG="agent failed to start with the new configuration; rolled back"; OUTCOME="start_failed"; finish $EXIT_NOT_CONNECTED
            fi
            RESULT_MSG="not connected via $MANAGER_FQDN; rolled back"; OUTCOME="not_connected"; finish $EXIT_NOT_CONNECTED
        fi
        info "Agent reconnected: $CONNECTED_LINE"
    fi

    # 7. identity unchanged?
    if [ -f "$KEYS" ] && [ "$(sha256_of "$KEYS")" != "$KEYS_HASH" ]; then
        err "client.keys changed during the run (agent re-enrolled?). Previous copy: $BACKUP_DIR/client.keys.readonly-copy"
        RESULT_MSG="agent identity changed"; OUTCOME="identity"; finish $EXIT_IDENTITY
    fi
    RESULT_MSG="success"; OUTCOME="success"
    finish $EXIT_OK
}
# ===== END UNIX COMMON =====


# ===== OS SPECIFIC: Linux =====
os_resolve() {
    {
        if command -v getent >/dev/null 2>&1; then
            getent ahosts "$1" 2>/dev/null | awk '{print $1}'
        elif command -v dig >/dev/null 2>&1; then
            dig +short A "$1" 2>/dev/null; dig +short AAAA "$1" 2>/dev/null
        elif command -v host >/dev/null 2>&1; then
            host "$1" 2>/dev/null | awk '/has (IPv6 )?address/{print $NF}'
        elif command -v nslookup >/dev/null 2>&1; then
            nslookup "$1" 2>/dev/null | awk '/^Address: /{print $2}'
        fi
    } | grep -E '^[0-9A-Fa-f:.]+$' | sort -u
}
os_nc_check() { nc -z -w 5 "$1" "$2" >/dev/null 2>&1; }
os_restart_agent() {
    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files wazuh-agent.service >/dev/null 2>&1 \
        && systemctl list-unit-files wazuh-agent.service 2>/dev/null | grep -q wazuh-agent; then
        systemctl restart wazuh-agent
    elif command -v service >/dev/null 2>&1 && [ -e /etc/init.d/wazuh-agent ]; then
        service wazuh-agent restart
    else
        "$OSSEC_DIR/bin/wazuh-control" restart
    fi
}
os_file_group() { stat -c %G "$1" 2>/dev/null; }

run_as_desktop_user() { # cmd...
    if [ -n "$GUI_USER" ] && [ "$(id -un)" != "$GUI_USER" ] && command -v sudo >/dev/null 2>&1; then
        sudo -n -u "$GUI_USER" env DISPLAY="$GUI_DISPLAY" WAYLAND_DISPLAY="$GUI_WAYLAND" \
            XAUTHORITY="$GUI_XAUTH" DBUS_SESSION_BUS_ADDRESS="$GUI_DBUS" "$@"
    else
        env DISPLAY="$GUI_DISPLAY" WAYLAND_DISPLAY="$GUI_WAYLAND" "$@"
    fi
}

# Final OK popup on Linux: zenity, then kdialog, then xmessage, as the desktop user.
# Returns 1 when no graphical session/tool is usable (caller falls back to the console).
GUI_USER=""; GUI_DISPLAY=""; GUI_WAYLAND=""; GUI_XAUTH=""; GUI_DBUS=""

proc_env() { # pid name
    tr '\0' '\n' <"/proc/$1/environ" 2>/dev/null | sed -n "s/^$2=//p" | head -n 1
}

find_desktop_session() {
    local uid pids p u
    GUI_DISPLAY="${DISPLAY:-}"; GUI_WAYLAND="${WAYLAND_DISPLAY:-}"
    GUI_XAUTH="${XAUTHORITY:-}"; GUI_DBUS="${DBUS_SESSION_BUS_ADDRESS:-}"
    if [ -n "$GUI_DISPLAY$GUI_WAYLAND" ] && [ "$(id -u)" -ne 0 ]; then return 0; fi
    # under sudo: find a graphical session of SUDO_USER (or of any logged-in user)
    GUI_USER="${SUDO_USER:-}"
    [ "$GUI_USER" = root ] && GUI_USER=""
    if [ -n "$GUI_USER" ]; then uid=$(id -u "$GUI_USER" 2>/dev/null); else uid=""; fi
    if [ -n "$uid" ]; then pids=$(pgrep -u "$uid" 2>/dev/null)
    else
        pids=""
        for d in /proc/[0-9]*; do pids="$pids ${d#/proc/}"; done
    fi
    for p in $pids; do
        u=$(proc_env "$p" DISPLAY); [ -z "$u" ] && u=""
        if [ -n "$u" ] || [ -n "$(proc_env "$p" WAYLAND_DISPLAY)" ]; then
            GUI_DISPLAY=$(proc_env "$p" DISPLAY)
            GUI_WAYLAND=$(proc_env "$p" WAYLAND_DISPLAY)
            GUI_XAUTH=$(proc_env "$p" XAUTHORITY)
            GUI_DBUS=$(proc_env "$p" DBUS_SESSION_BUS_ADDRESS)
            [ -z "$GUI_USER" ] && GUI_USER=$(stat -c %U "/proc/$p" 2>/dev/null)
            return 0
        fi
    done
    [ -n "$GUI_DISPLAY$GUI_WAYLAND" ] && return 0
    return 1
}

os_show_popup() { # text level
    local text="$1" level="$2" zicon tool="" rc=0
    find_desktop_session || return 1
    for tool in zenity kdialog xmessage; do
        if run_as_desktop_user sh -c "command -v $tool" >/dev/null 2>&1; then break; fi
        tool=""
    done
    [ -z "$tool" ] && return 1
    case "$level" in SUCCESS) zicon=info ;; WARNING) zicon=warning ;; *) zicon=error ;; esac
    case "$tool" in
        zenity) run_as_desktop_user zenity "--$zicon" --title="$POPUP_TITLE" --text="$text" --ok-label=OK --width=520 >/dev/null 2>&1; rc=$? ;;
        kdialog) run_as_desktop_user kdialog --title "$POPUP_TITLE" "--$([ "$zicon" = info ] && echo msgbox || echo "$zicon")" "$text" >/dev/null 2>&1; rc=$? ;;
        xmessage) run_as_desktop_user xmessage -center -buttons OK:0 -default OK -title "$POPUP_TITLE" "$text" >/dev/null 2>&1; rc=$? ;;
    esac
    # 0 = OK, 1 = closed (Esc / window close / xmessage OK value); >1 = could not display
    [ "$rc" -le 1 ] && return 0
    return 1
}

# --- install-or-update (Linux) ----------------------------------------------------
WAZUH_KEY_URL="$WAZUH_REPO/key/GPG-KEY-WAZUH"

fetch() { # url -> stdout
    if command -v curl >/dev/null 2>&1; then curl -fsSL "$1"
    elif command -v wget >/dev/null 2>&1; then wget -qO- "$1"
    else return 1; fi
}

os_hostname() { hostname 2>/dev/null || uname -n; }
os_console_user() { printf ''; }
os_notify() { return 0; }            # headless: the console log shows the progress
os_ask() { return 2; }               # Linux is terminal only: ask() falls back to /dev/tty
systemd_ok() { command -v systemctl >/dev/null 2>&1 && [ -d "$SYS_ROOT/run/systemd/system" ]; }

os_pkg_mgr() { # prints apt|dnf|yum|zypp (the dashboard's "Select Package Manager" choices)
    local pm="$PKG_MGR_OPT"
    if [ -z "$pm" ]; then
        if command -v apt-get >/dev/null 2>&1; then pm=apt
        elif command -v dnf >/dev/null 2>&1; then pm=dnf
        elif command -v yum >/dev/null 2>&1; then pm=yum
        elif command -v zypper >/dev/null 2>&1; then pm=zypp
        else return 1; fi
    fi
    case "$pm" in
        apt) command -v apt-get >/dev/null 2>&1 || return 1 ;;
        zypp) command -v zypper >/dev/null 2>&1 || return 1 ;;
        *) command -v "$pm" >/dev/null 2>&1 || return 1 ;;
    esac
    printf '%s' "$pm"
}
os_pkg_label() { os_pkg_mgr || printf 'no supported package manager'; }

# A package / folder from an earlier agent without ossec.conf: never install over it.
os_leftover() {
    if [ -d "$OSSEC_DIR" ] && [ -n "$(ls -A "$OSSEC_DIR" 2>/dev/null)" ]; then return 0; fi
    # shellcheck disable=SC2016  # dpkg-query format string, not a shell expansion
    if command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W -f='${Status}' wazuh-agent 2>/dev/null | grep -q 'install ok installed'; then return 0; fi
    if command -v rpm >/dev/null 2>&1 && rpm -q wazuh-agent >/dev/null 2>&1; then return 0; fi
    return 1
}

pkg_step() { # stage description cmd...  (output goes to the run log only)
    local stage="$1" what="$2"
    shift 2
    if ! "$@" >>"$WORK/run.log" 2>&1; then INSTALL_STAGE="$stage"; FAIL_REASON="$what failed"; return 1; fi
    return 0
}

# Repository setup, exactly as the dashboard APT command (signed-by keyring + wazuh.list).
linux_repo_apt() {
    local keyring="$SYS_ROOT/usr/share/keyrings/wazuh.gpg"
    if ! command -v gpg >/dev/null 2>&1; then
        info "gpg not found; installing gnupg"
        pkg_step download "apt-get install gnupg" env DEBIAN_FRONTEND=noninteractive apt-get install -y gnupg || return 1
    fi
    install -d -m 0755 "$SYS_ROOT/usr/share/keyrings" "$SYS_ROOT/etc/apt/sources.list.d" 2>/dev/null || mkdir -p "$SYS_ROOT/usr/share/keyrings" "$SYS_ROOT/etc/apt/sources.list.d"
    info "Importing the Wazuh GPG key ($WAZUH_KEY_URL)"
    if ! fetch "$WAZUH_KEY_URL" >"$WORK/GPG-KEY-WAZUH" 2>>"$WORK/run.log" || [ ! -s "$WORK/GPG-KEY-WAZUH" ]; then
        INSTALL_STAGE=download; FAIL_REASON="download of $WAZUH_KEY_URL failed"; return 1
    fi
    pkg_step download "gpg --import of the Wazuh key" gpg --batch --no-default-keyring --keyring "gnupg-ring:$keyring" --import "$WORK/GPG-KEY-WAZUH" || return 1
    chmod 644 "$keyring" 2>/dev/null
    printf 'deb [signed-by=/usr/share/keyrings/wazuh.gpg] %s/4.x/apt/ stable main\n' "$WAZUH_REPO" >"$SYS_ROOT/etc/apt/sources.list.d/wazuh.list" || {
        INSTALL_STAGE=download; FAIL_REASON="cannot write /etc/apt/sources.list.d/wazuh.list"; return 1; }
    info "apt-get update"
    pkg_step download "apt-get update" apt-get update
}

# Repository setup, exactly as the dashboard Yum / DNF / ZYpp commands.
linux_repo_rpm() { # dnf|yum|zypp
    local file
    info "Importing the Wazuh GPG key ($WAZUH_KEY_URL)"
    pkg_step download "rpm --import $WAZUH_KEY_URL" rpm --import "$WAZUH_KEY_URL" || return 1
    if [ "$1" = zypp ]; then
        file="$SYS_ROOT/etc/zypp/repos.d/wazuh.repo"
        mkdir -p "$(dirname "$file")"
        cat >"$file" <<EOF || { INSTALL_STAGE=download; FAIL_REASON="cannot write $file"; return 1; }
[wazuh]
name=Wazuh repository
baseurl=$WAZUH_REPO/4.x/zypp/
enabled=1
autorefresh=1
gpgcheck=1
gpgkey=$WAZUH_KEY_URL
EOF
        info "zypper refresh"
        pkg_step download "zypper refresh" zypper -n refresh
    else
        file="$SYS_ROOT/etc/yum.repos.d/wazuh.repo"
        mkdir -p "$(dirname "$file")"
        cat >"$file" <<EOF || { INSTALL_STAGE=download; FAIL_REASON="cannot write $file"; return 1; }
[wazuh]
name=Wazuh repository
baseurl=$WAZUH_REPO/4.x/yum/
gpgcheck=1
gpgkey=$WAZUH_KEY_URL
enabled=1
EOF
        info "$1 makecache"
        pkg_step download "$1 makecache" "$1" -y makecache
    fi
}

# Installs wazuh-agent $WAZUH_PIN with the dashboard's deployment variables (--manager instead of the IP,
# plus WAZUH_REGISTRATION_SERVER like the Windows msi). Never removes an existing agent.
os_install_agent() {
    local pm
    if ! pm=$(os_pkg_mgr); then
        INSTALL_STAGE=pkg; FAIL_REASON="no supported package manager found (apt, dnf, yum, zypper)${PKG_MGR_OPT:+ / --package-manager $PKG_MGR_OPT not available}"
        return 1
    fi
    INSTALL_PKG="$pm"
    case "$pm" in
        apt) linux_repo_apt || return 1 ;;
        *) linux_repo_rpm "$pm" || return 1 ;;
    esac
    case "$pm" in
        apt) set -- env DEBIAN_FRONTEND=noninteractive apt-get install -y "wazuh-agent=$WAZUH_PIN" ;;
        dnf) set -- dnf -y install "wazuh-agent-$WAZUH_PIN" ;;
        yum) set -- yum -y install "wazuh-agent-$WAZUH_PIN" ;;
        zypp) set -- zypper -n install "wazuh-agent=$WAZUH_PIN" ;;
    esac
    info "Installing wazuh-agent $WAZUH_PIN ($pm): WAZUH_MANAGER=$INSTALL_HOST WAZUH_REGISTRATION_SERVER=$INSTALL_HOST WAZUH_MANAGER_PORT=1514 WAZUH_PROTOCOL=tcp WAZUH_AGENT_GROUP=$INSTALL_GROUP WAZUH_AGENT_NAME=$INSTALL_NAME"
    if ! WAZUH_MANAGER="$INSTALL_HOST" WAZUH_REGISTRATION_SERVER="$INSTALL_HOST" WAZUH_MANAGER_PORT=1514 WAZUH_PROTOCOL=tcp \
        WAZUH_REGISTRATION_PASSWORD="$ENROLL_PASS" WAZUH_AGENT_NAME="$INSTALL_NAME" WAZUH_AGENT_GROUP="$INSTALL_GROUP" \
        "$@" >>"$WORK/run.log" 2>&1; then
        INSTALL_STAGE=pkg; FAIL_REASON="$* failed"; return 1
    fi
    return 0
}

os_start_agent() { # as the dashboard command: daemon-reload + enable --now
    if systemd_ok; then
        systemctl daemon-reload; systemctl enable --now wazuh-agent
    elif command -v service >/dev/null 2>&1 && [ -e "$SYS_ROOT/etc/init.d/wazuh-agent" ]; then
        service wazuh-agent start
    else
        "$OSSEC_DIR/bin/wazuh-control" start
    fi
}
os_stop_agent() {
    if systemd_ok; then systemctl stop wazuh-agent
    elif command -v service >/dev/null 2>&1 && [ -e "$SYS_ROOT/etc/init.d/wazuh-agent" ]; then service wazuh-agent stop
    else "$OSSEC_DIR/bin/wazuh-control" stop; fi
}
os_agent_running() {
    if systemd_ok; then systemctl is-active --quiet wazuh-agent; return; fi
    "$OSSEC_DIR/bin/wazuh-control" status 2>/dev/null | grep -q 'wazuh-agentd is running'
}

# ===== ACTIVE-RESPONSE PAYLOADS (generated from migration/active-response/unix by unified-installer/tools/embed.py; do not edit here) =====
ar_payload() {
    case "$1" in
# @@AR_PAYLOADS_BEGIN@@
    xdraiv-kill-process)
        cat <<'XDRAIV_AR_PAYLOAD_EOF'
#!/bin/bash
# XDRAIV active response: kill a process (XDRDEV-3495).
# Linux + macOS. Installed into <ossec>/active-response/bin by xdraiv-agent-update-*.sh
#
# Wazuh 4.x active-response protocol: one JSON line on stdin, then (for "add")
# a check_keys control message to stdout and a continue/abort reply on stdin.
#
# Target selection (first match wins):
#   1. extra_args from the manager/API:  "pid=1234"  or  "name=evil-binary"
#   2. alert data (only if no extra_args): data.process.pid, data.audit.pid,
#      data.pid, data.process.name  (needs jq or python3 to read nested JSON)
# Name kills use an exact process-name match (never a pattern). Protected system
# and Wazuh processes are always refused.
XDRAIV_AR_VERSION="1.0.0"
AR_NAME="xdraiv-kill-process"
BIN_DIR=$(cd "$(dirname "$0")" && pwd)
OSSEC_DIR=$(cd "$BIN_DIR/../.." && pwd)
SELF="$BIN_DIR/$(basename "$0")"
AR_LOG="$OSSEC_DIR/logs/active-responses.log"
PROTECTED_NAMES=" init systemd launchd kernel_task kthreadd sshd loginwindow WindowServer wazuh-agentd wazuh-execd wazuh-logcollector wazuh-syscheckd wazuh-modulesd wazuh-control ossec-agentd ossec-execd ossec-logcollector ossec-syscheckd "

log_ar() { printf '%s %s: %s\n' "$(date '+%Y/%m/%d %H:%M:%S')" "$SELF" "$1" >>"$AR_LOG" 2>/dev/null; }

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\000-\037'; }

# json_get <json> <jq-path> <python-path-list>   (structured readers only)
json_get() {
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$1" | jq -r "$2 // empty" 2>/dev/null | head -n 1
    elif command -v python3 >/dev/null 2>&1; then
        printf '%s' "$1" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
    for k in sys.argv[1].split("."):
        if not k: continue
        d=d[k]
    if isinstance(d,(dict,list)): sys.exit(0)
    print(d)
except Exception:
    pass' "$3" 2>/dev/null
    fi
}

# extra_args are plain strings; read them without jq/python as a fallback.
extra_args() {
    printf '%s' "$1" | grep -o '"extra_args"[[:space:]]*:[[:space:]]*\[[^]]*\]' | head -n 1 \
        | sed -e 's/^[^[]*\[//' -e 's/\]$//' | grep -o '"[^"]*"' | tr -d '"'
}

top_command() {
    printf '%s' "$1" | grep -o '"command"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/'
}

result() { # status, details-json-fragment
    log_ar "{\"xdraiv_ar\":\"$AR_NAME\",\"version\":\"$XDRAIV_AR_VERSION\",\"status\":\"$1\"${2:+,$2}}"
}

send_check_keys() { # key -> 0 continue / 1 abort
    printf '{"version":1,"origin":{"name":"%s","module":"active-response"},"command":"check_keys","parameters":{"keys":["%s"]}}\n' "$AR_NAME" "$(json_escape "$1")"
    local resp=""
    read -r -t 60 resp || true
    case "$resp" in
        *'"abort"'*) return 1 ;;
    esac
    return 0
}

proc_name() { ps -p "$1" -o comm= 2>/dev/null | head -n 1 | sed 's#.*/##; s/^[[:space:]]*//; s/[[:space:]]*$//'; }

is_protected() { # pid name
    local pid="$1" name="$2"
    [ "$pid" -le 1 ] 2>/dev/null && return 0
    [ "$pid" = "$$" ] && return 0
    [ "$pid" = "$PPID" ] && return 0
    case "$PROTECTED_NAMES" in *" $name "*) return 0 ;; esac
    case "$name" in wazuh-*|ossec-*) return 0 ;; esac
    return 1
}

kill_pid() { # pid -> 0 killed
    local pid="$1"
    kill -TERM "$pid" 2>/dev/null || return 1
    local i=0
    while [ $i -lt 5 ]; do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 1; i=$((i + 1))
    done
    kill -KILL "$pid" 2>/dev/null
    sleep 1
    kill -0 "$pid" 2>/dev/null && return 1
    return 0
}

main() {
    set -f
    local input="" cmd pid="" name="" arg
    read -r input || true
    log_ar "$input"
    cmd=$(top_command "$input")
    if [ "$cmd" != "add" ]; then
        # Killing a process has nothing to undo; "delete" is a no-op.
        result "ignored" "\"command\":\"$(json_escape "$cmd")\""
        exit 0
    fi

    for arg in $(extra_args "$input"); do
        case "$arg" in
            pid=*) pid="${arg#pid=}" ;;
            name=*) name="${arg#name=}" ;;
        esac
    done
    if [ -z "$pid" ] && [ -z "$name" ]; then
        pid=$(json_get "$input" '.parameters.alert.data.process.pid' 'parameters.alert.data.process.pid')
        [ -z "$pid" ] && pid=$(json_get "$input" '.parameters.alert.data.audit.pid' 'parameters.alert.data.audit.pid')
        [ -z "$pid" ] && pid=$(json_get "$input" '.parameters.alert.data.pid' 'parameters.alert.data.pid')
        [ -z "$pid" ] && name=$(json_get "$input" '.parameters.alert.data.process.name' 'parameters.alert.data.process.name')
        name="${name##*/}"
    fi

    if [ -n "$pid" ]; then
        case "$pid" in *[!0-9]*|'') result "refused" "\"reason\":\"invalid pid\""; exit 1 ;; esac
        if [ "$pid" -le 1 ] || [ "$pid" = "$$" ]; then result "refused" "\"pid\":$pid,\"reason\":\"protected process\""; exit 1; fi
        send_check_keys "pid:$pid" || { result "aborted" "\"pid\":$pid"; exit 0; }
        local pname
        pname=$(proc_name "$pid")
        if [ -z "$pname" ]; then result "not_found" "\"pid\":$pid"; exit 0; fi
        if is_protected "$pid" "$pname"; then
            result "refused" "\"pid\":$pid,\"name\":\"$(json_escape "$pname")\",\"reason\":\"protected process\""; exit 1
        fi
        if kill_pid "$pid"; then
            result "success" "\"pid\":$pid,\"name\":\"$(json_escape "$pname")\""; exit 0
        fi
        result "failed" "\"pid\":$pid,\"name\":\"$(json_escape "$pname")\""; exit 1
    fi

    if [ -n "$name" ]; then
        if ! printf '%s' "$name" | grep -Eq '^[A-Za-z0-9._+-]{1,64}$'; then
            result "refused" "\"reason\":\"invalid process name\""; exit 1
        fi
        send_check_keys "name:$name" || { result "aborted" "\"name\":\"$name\""; exit 0; }
        if is_protected 999999 "$name"; then
            result "refused" "\"name\":\"$name\",\"reason\":\"protected process\""; exit 1
        fi
        local pids p killed="" failed=""
        pids=$(pgrep -x "$name" 2>/dev/null)
        if [ -z "$pids" ]; then result "not_found" "\"name\":\"$name\""; exit 0; fi
        for p in $pids; do
            is_protected "$p" "$name" && continue
            if kill_pid "$p"; then killed="$killed${killed:+,}$p"; else failed="$failed${failed:+,}$p"; fi
        done
        if [ -n "$failed" ]; then
            result "failed" "\"name\":\"$name\",\"killed\":[$killed],\"failed\":[$failed]"; exit 1
        fi
        result "success" "\"name\":\"$name\",\"killed\":[$killed]"; exit 0
    fi

    result "failed" "\"reason\":\"no pid or name in extra_args or alert\""
    exit 1
}

main "$@"
XDRAIV_AR_PAYLOAD_EOF
        ;;
    xdraiv-isolate)
        cat <<'XDRAIV_AR_PAYLOAD_EOF'
#!/bin/bash
# XDRAIV active response: isolate host from the network (XDRDEV-3495).
# Linux (iptables or nftables) + macOS (pf anchor). Installed into
# <ossec>/active-response/bin by xdraiv-agent-update-*.sh
#
# Modes:
#   (no args)    Wazuh 4.x AR protocol on stdin. "add" = isolate, "delete" = restore.
#   --restore    remove isolation now (used by xdraiv-unisolate and the watchdog)
#   --watchdog   internal: background safety loop started by "add"
#
# While isolated only these are allowed: loopback, the Wazuh manager IPs (taken
# from <client><server><address> in ossec.conf and resolved AT ISOLATE TIME),
# DNS (53/udp+tcp) and DHCP. Everything else, including forwarding, is dropped.
#
# Safety: a watchdog restores the network automatically when
#   - the hard deadline passes (extra_args "max=SECONDS", default 14400 = 4h), or
#   - the agent has been disconnected from the manager for "grace=SECONDS"
#     (default 600), i.e. we lost the channel needed to undo the isolation.
# Linux iptables/nft rules and macOS pf anchors are not persistent, so a reboot
# also removes the isolation.
XDRAIV_AR_VERSION="1.0.0"
AR_NAME="xdraiv-isolate"
BIN_DIR=$(cd "$(dirname "$0")" && pwd)
OSSEC_DIR=$(cd "$BIN_DIR/../.." && pwd)
SELF="$BIN_DIR/$(basename "$0")"
AR_LOG="$OSSEC_DIR/logs/active-responses.log"
STATE_FILE="$OSSEC_DIR/var/run/xdraiv-isolation.state"
AGENT_STATE="$OSSEC_DIR/var/run/wazuh-agentd.state"
DEFAULT_MAX=14400
DEFAULT_GRACE=600
WATCHDOG_INTERVAL="${XDRAIV_AR_WATCHDOG_INTERVAL:-30}"
PF_ANCHOR="com.apple/xdraiv.isolation"
NFT_TABLE="xdraiv_isolation"

log_ar() { printf '%s %s: %s\n' "$(date '+%Y/%m/%d %H:%M:%S')" "$SELF" "$1" >>"$AR_LOG" 2>/dev/null; }
json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\000-\037'; }
result() { log_ar "{\"xdraiv_ar\":\"$AR_NAME\",\"version\":\"$XDRAIV_AR_VERSION\",\"status\":\"$1\"${2:+,$2}}"; }

extra_args() {
    printf '%s' "$1" | grep -o '"extra_args"[[:space:]]*:[[:space:]]*\[[^]]*\]' | head -n 1 \
        | sed -e 's/^[^[]*\[//' -e 's/\]$//' | grep -o '"[^"]*"' | tr -d '"'
}
top_command() {
    printf '%s' "$1" | grep -o '"command"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/'
}
send_check_keys() {
    printf '{"version":1,"origin":{"name":"%s","module":"active-response"},"command":"check_keys","parameters":{"keys":["%s"]}}\n' "$AR_NAME" "$1"
    local resp=""
    read -r -t 60 resp || true
    case "$resp" in *'"abort"'*) return 1 ;; esac
    return 0
}

is_ipv4() { printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
is_ipv6() { printf '%s' "$1" | grep -Eq '^[0-9A-Fa-f:]+:[0-9A-Fa-f:.]*$'; }

# Manager addresses from <client><server><address> (comments ignored).
manager_hosts() {
    awk '
    { s=$0; out=""
      while (length(s)>0) {
        if (inc) { p=index(s,"-->"); if (p==0) { s="" } else { s=substr(s,p+3); inc=0 } }
        else { p=index(s,"<!--"); if (p==0) { out=out s; s="" } else { out=out substr(s,1,p-1); s=substr(s,p+4); inc=1 } }
      }
      t=out
      while (match(t, /<[^>]*>/)) {
        tag=substr(t,RSTART,RLENGTH); t=substr(t,RSTART+RLENGTH)
        n=tag; sub(/^<\/?/,"",n); sub(/[ \t\/>].*$/,"",n)
        if (substr(tag,2,1)=="/") { if (n=="client") c=0; if (n=="server") sv=0; continue }
        if (substr(tag,length(tag)-1,1)=="/") continue
        if (n=="client") c=1
        if (n=="server" && c) sv=1
        if (n=="address" && c && sv) { v=t; sub(/<.*$/,"",v); gsub(/^[ \t\r]+|[ \t\r]+$/,"",v); if (v!="") print v }
      }
    }' "$OSSEC_DIR/etc/ossec.conf" 2>/dev/null
}

resolve_host() { # prints IPs, one per line
    local h="$1"
    if is_ipv4 "$h" || is_ipv6 "$h"; then printf '%s\n' "$h"; return 0; fi
    {
        if command -v getent >/dev/null 2>&1; then
            getent ahosts "$h" 2>/dev/null | awk '{print $1}'
        elif command -v dscacheutil >/dev/null 2>&1; then
            dscacheutil -q host -a name "$h" 2>/dev/null | awk '/^ip(v6)?_address:/{print $2}'
        fi
        if command -v dig >/dev/null 2>&1; then
            dig +short A "$h" 2>/dev/null; dig +short AAAA "$h" 2>/dev/null
        elif command -v host >/dev/null 2>&1; then
            host "$h" 2>/dev/null | awk '/has (IPv6 )?address/{print $NF}'
        fi
    } | while read -r ip; do
        if is_ipv4 "$ip" || is_ipv6 "$ip"; then printf '%s\n' "$ip"; fi
    done | sort -u
}

state_get() { [ -f "$STATE_FILE" ] && sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1; }

agent_connected() { # 0 connected, 1 disconnected, 2 unknown
    [ -f "$AGENT_STATE" ] || return 2
    grep -q "^status='connected'" "$AGENT_STATE" && return 0
    grep -q "^status=" "$AGENT_STATE" && return 1
    return 2
}

detect_backend() {
    case "$(uname -s)" in
        Darwin) command -v pfctl >/dev/null 2>&1 && { echo pf; return; } ;;
        *)
            if command -v iptables >/dev/null 2>&1 && iptables -w -L -n >/dev/null 2>&1; then echo iptables; return; fi
            if command -v iptables >/dev/null 2>&1 && iptables -L -n >/dev/null 2>&1; then echo iptables-nowait; return; fi
            if command -v nft >/dev/null 2>&1; then echo nft; return; fi
            ;;
    esac
    echo none
}

IPT_W="-w"
ipt() { if [ -n "$IPT_W" ]; then iptables -w "$@"; else iptables "$@"; fi; }
ip6t() { if [ -n "$IPT_W" ]; then ip6tables -w "$@"; else ip6tables "$@"; fi; }

apply_iptables() { # v4list v6list
    local ip v4="$1" v6="$2"
    remove_iptables
    ipt -N XDRAIV_ISO_IN && ipt -N XDRAIV_ISO_OUT && ipt -N XDRAIV_ISO_FWD || return 1
    ipt -A XDRAIV_ISO_IN -i lo -j ACCEPT || return 1
    ipt -A XDRAIV_ISO_OUT -o lo -j ACCEPT || return 1
    for ip in $v4; do
        ipt -A XDRAIV_ISO_IN -s "$ip" -j ACCEPT || return 1
        ipt -A XDRAIV_ISO_OUT -d "$ip" -j ACCEPT || return 1
    done
    ipt -A XDRAIV_ISO_OUT -p udp --dport 53 -j ACCEPT || return 1
    ipt -A XDRAIV_ISO_OUT -p tcp --dport 53 -j ACCEPT || return 1
    ipt -A XDRAIV_ISO_IN -p udp --sport 53 -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null \
        || ipt -A XDRAIV_ISO_IN -p udp --sport 53 -m state --state ESTABLISHED -j ACCEPT || return 1
    ipt -A XDRAIV_ISO_IN -p tcp --sport 53 -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null \
        || ipt -A XDRAIV_ISO_IN -p tcp --sport 53 -m state --state ESTABLISHED -j ACCEPT || return 1
    ipt -A XDRAIV_ISO_OUT -p udp --sport 68 --dport 67 -j ACCEPT || return 1
    ipt -A XDRAIV_ISO_IN -p udp --sport 67 --dport 68 -j ACCEPT || return 1
    ipt -A XDRAIV_ISO_IN -j DROP && ipt -A XDRAIV_ISO_OUT -j DROP && ipt -A XDRAIV_ISO_FWD -j DROP || return 1
    ipt -I INPUT 1 -j XDRAIV_ISO_IN && ipt -I OUTPUT 1 -j XDRAIV_ISO_OUT && ipt -I FORWARD 1 -j XDRAIV_ISO_FWD || return 1
    if command -v ip6tables >/dev/null 2>&1 && ip6t -L -n >/dev/null 2>&1; then
        ip6t -N XDRAIV_ISO_IN && ip6t -N XDRAIV_ISO_OUT && ip6t -N XDRAIV_ISO_FWD || return 1
        ip6t -A XDRAIV_ISO_IN -i lo -j ACCEPT && ip6t -A XDRAIV_ISO_OUT -o lo -j ACCEPT || return 1
        for ip in $v6; do
            ip6t -A XDRAIV_ISO_IN -s "$ip" -j ACCEPT && ip6t -A XDRAIV_ISO_OUT -d "$ip" -j ACCEPT || return 1
        done
        ip6t -A XDRAIV_ISO_OUT -p udp --dport 53 -j ACCEPT && ip6t -A XDRAIV_ISO_OUT -p tcp --dport 53 -j ACCEPT || return 1
        ip6t -A XDRAIV_ISO_IN -p udp --sport 53 -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null || true
        ip6t -A XDRAIV_ISO_IN -p tcp --sport 53 -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null || true
        ip6t -A XDRAIV_ISO_IN -j DROP && ip6t -A XDRAIV_ISO_OUT -j DROP && ip6t -A XDRAIV_ISO_FWD -j DROP || return 1
        ip6t -I INPUT 1 -j XDRAIV_ISO_IN && ip6t -I OUTPUT 1 -j XDRAIV_ISO_OUT && ip6t -I FORWARD 1 -j XDRAIV_ISO_FWD || return 1
    fi
    return 0
}

remove_iptables() {
    local c
    if command -v iptables >/dev/null 2>&1; then
        for c in INPUT:XDRAIV_ISO_IN OUTPUT:XDRAIV_ISO_OUT FORWARD:XDRAIV_ISO_FWD; do
            while ipt -D "${c%%:*}" -j "${c##*:}" >/dev/null 2>&1; do :; done
            ipt -F "${c##*:}" >/dev/null 2>&1; ipt -X "${c##*:}" >/dev/null 2>&1
        done
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        for c in INPUT:XDRAIV_ISO_IN OUTPUT:XDRAIV_ISO_OUT FORWARD:XDRAIV_ISO_FWD; do
            while ip6t -D "${c%%:*}" -j "${c##*:}" >/dev/null 2>&1; do :; done
            ip6t -F "${c##*:}" >/dev/null 2>&1; ip6t -X "${c##*:}" >/dev/null 2>&1
        done
    fi
    return 0
}

apply_nft() { # v4list v6list
    local v4set v6set f
    v4set=$(printf '%s' "$1" | tr -s ' \n' ',' | sed 's/^,//; s/,$//')
    v6set=$(printf '%s' "$2" | tr -s ' \n' ',' | sed 's/^,//; s/,$//')
    f=$(mktemp "${TMPDIR:-/tmp}/xdraiv-nft.XXXXXX") || return 1
    {
        echo "table inet $NFT_TABLE {"
        echo "  chain input { type filter hook input priority -10; policy drop;"
        echo "    iif \"lo\" accept"
        [ -n "$v4set" ] && echo "    ip saddr { $v4set } accept"
        [ -n "$v6set" ] && echo "    ip6 saddr { $v6set } accept"
        echo "    udp sport 53 ct state established accept"
        echo "    tcp sport 53 ct state established accept"
        echo "    udp sport 67 udp dport 68 accept"
        echo "  }"
        echo "  chain output { type filter hook output priority -10; policy drop;"
        echo "    oif \"lo\" accept"
        [ -n "$v4set" ] && echo "    ip daddr { $v4set } accept"
        [ -n "$v6set" ] && echo "    ip6 daddr { $v6set } accept"
        echo "    udp dport 53 accept"
        echo "    tcp dport 53 accept"
        echo "    udp sport 68 udp dport 67 accept"
        echo "  }"
        echo "  chain forward { type filter hook forward priority -10; policy drop; }"
        echo "}"
    } >"$f"
    remove_nft
    nft -f "$f"; local rc=$?
    rm -f "$f"
    return $rc
}
remove_nft() { command -v nft >/dev/null 2>&1 && nft delete table inet "$NFT_TABLE" >/dev/null 2>&1; return 0; }

apply_pf() { # v4list v6list
    local f ip token
    if ! pfctl -s rules 2>/dev/null | grep -q 'anchor "com.apple/\*"'; then
        log_ar "pf main ruleset has no anchor \"com.apple/*\"; refusing to isolate (rules would not be evaluated)"
        return 1
    fi
    f=$(mktemp "${TMPDIR:-/tmp}/xdraiv-pf.XXXXXX") || return 1
    {
        echo "pass quick on lo0 all"
        for ip in $1 $2; do
            echo "pass out quick to $ip keep state"
            echo "pass in quick from $ip keep state"
        done
        echo "pass out quick proto { udp tcp } to any port 53 keep state"
        echo "pass out quick proto udp from any port 68 to any port 67 keep state"
        echo "block drop quick all"
    } >"$f"
    pfctl -a "$PF_ANCHOR" -f "$f" >/dev/null 2>&1; local rc=$?
    rm -f "$f"
    [ $rc -eq 0 ] || return 1
    token=$(pfctl -E 2>&1 | sed -n 's/^Token[[:space:]]*:[[:space:]]*//p' | head -n 1)
    printf 'pf_token=%s\n' "$token" >>"$STATE_FILE"
    # Drop existing connections so they are re-evaluated against the isolation rules.
    pfctl -F states >/dev/null 2>&1
    return 0
}
remove_pf() {
    command -v pfctl >/dev/null 2>&1 || return 0
    pfctl -a "$PF_ANCHOR" -F all >/dev/null 2>&1
    local token
    token=$(state_get pf_token)
    [ -n "$token" ] && pfctl -X "$token" >/dev/null 2>&1
    return 0
}

do_restore() { # reason
    local reason="${1:-manual}" wpid backend
    backend=$(state_get backend)
    wpid=$(state_get watchdog_pid)
    case "$backend" in
        iptables|iptables-nowait) [ "$backend" = iptables-nowait ] && IPT_W=""; remove_iptables ;;
        nft) remove_nft ;;
        pf) remove_pf ;;
        *)  # no state: clean up anything we may have left behind
            case "$(uname -s)" in Darwin) remove_pf ;; *) remove_iptables; remove_nft ;; esac ;;
    esac
    rm -f "$STATE_FILE"
    if [ -n "$wpid" ] && [ "$wpid" != "$$" ] && kill -0 "$wpid" 2>/dev/null; then
        if ps -p "$wpid" -o args= 2>/dev/null | grep -q -- '--watchdog'; then kill "$wpid" 2>/dev/null; fi
    fi
    result "restored" "\"reason\":\"$(json_escape "$reason")\",\"backend\":\"${backend:-unknown}\""
    return 0
}

do_isolate() { # max grace
    local max="$1" grace="$2" backend hosts h ips v4="" v6="" ip now deadline
    if [ -f "$STATE_FILE" ]; then
        result "already_isolated" "\"backend\":\"$(state_get backend)\""
        return 0
    fi
    backend=$(detect_backend)
    if [ "$backend" = none ]; then
        result "failed" "\"reason\":\"no supported firewall (iptables, nft, pf) found\""
        return 1
    fi
    # manager address(es) from ossec.conf only (no built-in fallback address)
    hosts=$(manager_hosts)
    for h in $hosts; do
        ips=$(resolve_host "$h")
        for ip in $ips; do
            if is_ipv4 "$ip"; then v4="$v4 $ip"; else v6="$v6 $ip"; fi
        done
    done
    v4=$(printf '%s' "$v4" | tr ' ' '\n' | grep -v '^$' | sort -u | tr '\n' ' ' | sed 's/ *$//')
    v6=$(printf '%s' "$v6" | tr ' ' '\n' | grep -v '^$' | sort -u | tr '\n' ' ' | sed 's/ *$//')
    if [ -z "$v4$v6" ]; then
        result "failed" "\"reason\":\"could not resolve manager address(es); not isolating\",\"hosts\":\"$(json_escape "$hosts")\""
        return 1
    fi
    now=$(date +%s); deadline=$((now + max))
    mkdir -p "$(dirname "$STATE_FILE")" 2>/dev/null
    {
        echo "backend=$backend"
        echo "started=$now"
        echo "deadline=$deadline"
        echo "grace=$grace"
        echo "manager_ips=$v4 $v6"
    } >"$STATE_FILE"
    chmod 600 "$STATE_FILE" 2>/dev/null
    local rc=0
    case "$backend" in
        iptables) apply_iptables "$v4" "$v6" || rc=1 ;;
        iptables-nowait) IPT_W=""; apply_iptables "$v4" "$v6" || rc=1 ;;
        nft) apply_nft "$v4" "$v6" || rc=1 ;;
        pf) apply_pf "$v4" "$v6" || rc=1 ;;
    esac
    if [ $rc -ne 0 ]; then
        do_restore "isolate-failed" >/dev/null
        result "failed" "\"reason\":\"firewall rules could not be applied\",\"backend\":\"$backend\""
        return 1
    fi
    # Start the safety watchdog, detached from execd.
    if command -v setsid >/dev/null 2>&1; then
        setsid nohup "$SELF" --watchdog </dev/null >/dev/null 2>&1 &
    else
        nohup "$SELF" --watchdog </dev/null >/dev/null 2>&1 &
    fi
    echo "watchdog_pid=$!" >>"$STATE_FILE"
    result "isolated" "\"backend\":\"$backend\",\"manager_ips\":\"$(json_escape "$v4 $v6")\",\"deadline\":$deadline,\"grace\":$grace"
    return 0
}

do_watchdog() {
    local now deadline grace since=""
    while :; do
        sleep "$WATCHDOG_INTERVAL"
        [ -f "$STATE_FILE" ] || exit 0
        now=$(date +%s)
        deadline=$(state_get deadline); grace=$(state_get grace)
        if [ -n "$deadline" ] && [ "$now" -ge "$deadline" ]; then
            do_restore "safety-deadline"; exit 0
        fi
        agent_connected; case $? in
            1) [ -z "$since" ] && since=$now
               if [ $((now - since)) -ge "${grace:-$DEFAULT_GRACE}" ]; then
                   do_restore "manager-unreachable"; exit 0
               fi ;;
            *) since="" ;;
        esac
    done
}

clamp() { # value min max default
    local v="$1"
    case "$v" in ''|*[!0-9]*) v="$4" ;; esac
    if [ -z "$XDRAIV_AR_TEST" ]; then
        [ "$v" -lt "$2" ] && v="$2"
        [ "$v" -gt "$3" ] && v="$3"
    fi
    printf '%s' "$v"
}

main() {
    set -f
    case "$1" in
        --restore) do_restore "${2:-manual}"; exit $? ;;
        --watchdog) do_watchdog; exit 0 ;;
    esac
    local input="" cmd arg max="" grace=""
    read -r input || true
    log_ar "$input"
    cmd=$(top_command "$input")
    for arg in $(extra_args "$input"); do
        case "$arg" in
            max=*) max="${arg#max=}" ;;
            grace=*) grace="${arg#grace=}" ;;
        esac
    done
    max=$(clamp "$max" 300 86400 "$DEFAULT_MAX")
    grace=$(clamp "$grace" 120 86400 "$DEFAULT_GRACE")
    case "$cmd" in
        add)
            send_check_keys "xdraiv-isolate" || { result "aborted" "\"reason\":\"already active\""; exit 0; }
            do_isolate "$max" "$grace"; exit $? ;;
        delete)
            do_restore "timeout"; exit $? ;;
        *)
            result "ignored" "\"command\":\"$(json_escape "$cmd")\""; exit 0 ;;
    esac
}

main "$@"
XDRAIV_AR_PAYLOAD_EOF
        ;;
    xdraiv-unisolate)
        cat <<'XDRAIV_AR_PAYLOAD_EOF'
#!/bin/bash
# XDRAIV active response: restore network after xdraiv-isolate (XDRDEV-3495).
# Linux + macOS. Stateless: "add" restores; anything else is ignored.
XDRAIV_AR_VERSION="1.0.0"
AR_NAME="xdraiv-unisolate"
BIN_DIR=$(cd "$(dirname "$0")" && pwd)
OSSEC_DIR=$(cd "$BIN_DIR/../.." && pwd)
SELF="$BIN_DIR/$(basename "$0")"
AR_LOG="$OSSEC_DIR/logs/active-responses.log"

log_ar() { printf '%s %s: %s\n' "$(date '+%Y/%m/%d %H:%M:%S')" "$SELF" "$1" >>"$AR_LOG" 2>/dev/null; }

input=""
read -r input || true
log_ar "$input"
cmd=$(printf '%s' "$input" | grep -o '"command"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/')
if [ "$cmd" != "add" ]; then
    log_ar "{\"xdraiv_ar\":\"$AR_NAME\",\"version\":\"$XDRAIV_AR_VERSION\",\"status\":\"ignored\"}"
    exit 0
fi
printf '{"version":1,"origin":{"name":"%s","module":"active-response"},"command":"check_keys","parameters":{"keys":["xdraiv-unisolate"]}}\n' "$AR_NAME"
resp=""
read -r -t 60 resp || true
case "$resp" in *'"abort"'*) exit 0 ;; esac
if [ ! -x "$BIN_DIR/xdraiv-isolate" ]; then
    log_ar "{\"xdraiv_ar\":\"$AR_NAME\",\"version\":\"$XDRAIV_AR_VERSION\",\"status\":\"failed\",\"reason\":\"xdraiv-isolate missing\"}"
    exit 1
fi
"$BIN_DIR/xdraiv-isolate" --restore "unisolate-command"
exit $?
XDRAIV_AR_PAYLOAD_EOF
        ;;
# @@AR_PAYLOADS_END@@
    esac
}
# ===== END ACTIVE-RESPONSE PAYLOADS =====

main "$@"
