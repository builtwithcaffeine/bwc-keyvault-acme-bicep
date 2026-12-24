#!/usr/bin/env bash
#
# Renews an nginx/Apache TLS certificate from Azure Key Vault using the VM's managed identity.
#
# Usage:
#   sudo ./Invoke-KeyVaultCertRenewal.sh [--key-vault-name NAME] [--client-id GUID] [--cert-dir PATH]
#                                        [--no-tls-append] [--dry-run] [--syslog] [--verify-tls]
#
set -euo pipefail

# Parsing of openssl (notAfter=, sha256 Fingerprint=) and date output must not vary by locale
export LC_ALL=C AZURE_AUTO_UPGRADE_ENABLE=false
# Lock file, temp cert/key material and az scratch files are owner-only by default
umask 077

# ---- Configuration ----------------------------------------------------------

KEY_VAULT_NAME="${KEY_VAULT_NAME:-}"     # empty = auto-detect the single accessible vault
AZURE_CLIENT_ID="${AZURE_CLIENT_ID:-}"   # empty = system-assigned identity
CERT_DIR="${CERT_DIR:-/etc/ssl}"        # certificates are installed to <CERT_DIR>/<fqdn>/
APPEND_TLS=1                             # generate a TLS vhost when one is missing
LOG_FILE="/var/log/keyvault-acme-update.log"
LOCK_FILE="/run/keyvault-acme-update.lock"
LOGROTATE_FILE="/etc/logrotate.d/keyvault-acme-update"
DRY_RUN=0
SYSLOG=0
VERIFY_TLS=0
TLS_ENDPOINT="${TLS_ENDPOINT:-127.0.0.1:443}"
# Use elapsed time, not the wall clock, which can jump during time synchronisation.
uptime_ms() {
  local seconds fraction
  IFS='. ' read -r seconds fraction _ < /proc/uptime
  echo $((seconds * 1000 + 10#$fraction * 10))
}
START_MS=$(uptime_ms)

need_value() { [[ -n "${2:-}" ]] || { echo "$1 requires a value" >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --key-vault-name) need_value "$1" "${2:-}"; KEY_VAULT_NAME="$2"; shift 2 ;;
    --client-id)      need_value "$1" "${2:-}"; AZURE_CLIENT_ID="$2"; shift 2 ;;
    --cert-dir)       need_value "$1" "${2:-}"; CERT_DIR="$2"; shift 2 ;;
    --no-tls-append)  APPEND_TLS=0; shift ;;
    --dry-run)        DRY_RUN=1; shift ;;
    --syslog)         SYSLOG=1; shift ;;
    --verify-tls)     VERIFY_TLS=1; shift ;;
    -h|--help)        sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "This script must be run as root." >&2; exit 1; }

# ---- Logging helpers --------------------------------------------------------

STAGE="Prerequisites"
WARNINGS=0
TMP_DIR=""
MATCHED_HOSTS=()
STALE_HOSTS=()
UPDATED=0
TLS_VERIFIED=0
ROLLBACK="Not required"
TRANSACTION=0
RELOAD_ATTEMPTED=0
SSL_MODULE_ENABLED=0
ERROR_CATEGORY=""
PENDING=0
cli_version=""

if (( SYSLOG )); then
  if ! command -v logger >/dev/null || ! read -r RUN_ID < /proc/sys/kernel/random/uuid; then
    echo "Cannot initialise renewal Syslog reporting; check logger and the kernel UUID source." >&2
    SYSLOG=0
  fi
fi

# Only fixed stage names, validated hostnames and numeric fields go to Syslog, never CLI diagnostics.
renewal_event() {
  local priority="$1" id="$2" fields="$3" preview=false
  if (( DRY_RUN )); then preview=true; fi
  logger --socket-errors=on -p "local6.$priority" -t KeyVaultCertRenewal -- \
    "{\"EventId\":$id,\"RunId\":\"$RUN_ID\",\"DryRun\":$preview,$fields}" \
    || echo "Could not write renewal event $id to Syslog." >&2
}

finish() {
  local rc="$1" priority=info id=1000 outcome=Completed fields duration
  trap - EXIT
  trap '' INT TERM
  if (( TRANSACTION )); then
    if (( rc == 0 )); then rc=1; fi
    if rollback; then
      ROLLBACK=Completed
      remove_key_backups
    else
      ROLLBACK=Incomplete
      ERROR_CATEGORY=RollbackIncomplete
      echo "Rollback incomplete. Inspect $BACKUP_DIR and $LOG_FILE before retrying." >&2
    fi
  fi
  if [[ -n "$TMP_DIR" ]] && ! rm -rf -- "$TMP_DIR"; then
    echo "Could not remove temporary renewal files." >&2
    if (( rc == 0 )); then rc=1; fi
  fi
  if (( SYSLOG )); then
    if (( rc != 0 )); then
      priority=err; id=1002; outcome=Failed
      if [[ "$ROLLBACK" == Incomplete ]]; then id=1005; fi
      ERROR_CATEGORY="${ERROR_CATEGORY:-RenewalFailed}"
    elif (( WARNINGS )); then
      priority=warning; id=1001
    fi
    if (( rc == 0 )); then ERROR_CATEGORY=""; fi
    if (( rc == 0 && PENDING > 0 )); then outcome="Pending activation"; fi
    if (( DRY_RUN && rc == 0 )); then outcome="Dry run"; fi
    duration=$(( $(uptime_ms) - START_MS ))
    printf -v fields '"Outcome":"%s","Stage":"%s","ExitCode":%d,"Warnings":%d,"Matched":%d,"NeedsUpdate":%d,"DurationMs":%d,"Updated":%d,"TlsVerified":%d,"Rollback":"%s","ErrorCategory":"%s","Pending":%d' \
      "$outcome" "$STAGE" "$rc" "$WARNINGS" "${#MATCHED_HOSTS[@]}" "${#STALE_HOSTS[@]}" \
      "$duration" "$UPDATED" "$TLS_VERIFIED" "$ROLLBACK" "$ERROR_CATEGORY" "$PENDING"
    if [[ "$cli_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      fields+=",\"AzureCliVersion\":\"$cli_version\""
    fi
    renewal_event "$priority" "$id" "$fields"
  fi
  exit "$rc"
}
trap 'finish "$?"' EXIT

# Created only when absent - installing /dev/null over an existing log would truncate it
if [[ ! -f "$LOG_FILE" ]]; then
  install -m 0640 -o root -g root /dev/null "$LOG_FILE"
else
  chmod 0640 "$LOG_FILE"
fi

# Colour is applied to the console only, so the log file stays plain text
if [[ -t 1 ]] && [[ -n "${TERM:-}" && "$TERM" != dumb ]] && command -v tput >/dev/null 2>&1; then
  C_RESET=$(tput sgr0); C_CYAN=$(tput setaf 6); C_GREEN=$(tput setaf 2)
  C_YELLOW=$(tput setaf 3); C_RED=$(tput setaf 1)
else
  C_RESET=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi

ts() { date '+%Y-%m-%d %H:%M:%S'; }
# Warnings and failures go to stderr so systemd records them at the right priority
emit() {
  local tag="$1" colour="$2" text="$3" to_stderr="${4:-}" now line
  now="$(ts)"
  printf '%s %-3s %s\n' "$now" "$tag" "$text" >> "$LOG_FILE"
  line="$(printf '%s %b%-3s%b %s' "$now" "$colour" "$tag" "$C_RESET" "$text")"
  if [[ -n "$to_stderr" ]]; then printf '%s\n' "$line" >&2; else printf '%s\n' "$line"; fi
}

step()    { STAGE="$*"; echo; emit '==>' "$C_CYAN" "$*"; }
info()    { emit ''  ''          "$*"; }
detail()  { emit ''  ''          "  $*"; }
success() { emit 'OK' "$C_GREEN"  "$*"; }
warn()    { (( ++WARNINGS )); emit '!!' "$C_YELLOW" "$*" err; }
fail()    { emit 'XX' "$C_RED"    "$*" err; exit 1; }

# Prevent overlapping runs (e.g. a slow run still executing when the timer fires again)
exec 9>"$LOCK_FILE"
flock -n 9 || { warn "another run is already in progress, exiting"; exit 1; }
if (( SYSLOG )); then info "Run ID: $RUN_ID"; fi
[[ "$CERT_DIR" =~ ^/[a-zA-Z0-9_./-]+$ ]] || fail "Certificate directory must be an absolute path without spaces or special characters"
command -v timeout >/dev/null || fail "GNU timeout is required"

TMP_DIR="$(mktemp -d)"
chmod 0700 "$TMP_DIR"
# Key material must not survive a systemd stop or Ctrl-C
trap 'fail "interrupted"' INT TERM

# Runs an az query into a file, exposing the CLI's own error text in AZ_ERROR -
# without this a permissions failure is indistinguishable from an empty result
AZ_ERROR=""
run_az() {
  timeout -k 5s 60s az "$@"
}

az_tsv() {
  local out="$1"; shift
  local err="$TMP_DIR/az-err.txt" rc
  AZ_ERROR=""
  if run_az "$@" -o tsv > "$out" 2>"$err"; then return 0; else rc=$?; fi
  if (( rc == 124 || rc == 137 )); then
    AZ_ERROR="Azure CLI timed out after 60 seconds"
    return 1
  fi
  cat "$err" >> "$LOG_FILE"
  AZ_ERROR="$(tr '\n' ' ' < "$err" | tr -s ' ' | cut -c1-300)"
  return 1
}

# ---- Ensuring log rotation --------------------------------------------------

step "Ensuring log rotation"
if [[ ! -f "$LOGROTATE_FILE" ]]; then
  cat > "$LOGROTATE_FILE" <<EOF
$LOG_FILE {
    daily
    rotate 30
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    create 0640 root root
}
EOF
  chmod 0644 "$LOGROTATE_FILE"
  success "Created $LOGROTATE_FILE (30 days)"
else
  success "Log rotation already configured"
fi

# ---- Checking Azure CLI -----------------------------------------------------

step "Checking Azure CLI"
ERROR_CATEGORY=AzureCliUnavailable
if ! command -v az >/dev/null 2>&1; then
  warn "Azure CLI not found, installing..."
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates gnupg apt-transport-https >/dev/null
    # Registering the signed repo lets apt verify every package, unlike piping the
    # installer script straight into a root shell
    curl -fsSL https://packages.microsoft.com/keys/microsoft.asc \
      | gpg --dearmor --yes -o /usr/share/keyrings/microsoft.gpg \
      || fail "Could not import the Microsoft signing key"
    chmod 0644 /usr/share/keyrings/microsoft.gpg
    # shellcheck disable=SC1091
    . /etc/os-release
    codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
    [[ -n "$codename" ]] || fail "Could not determine the distribution codename from /etc/os-release"
    printf 'deb [arch=%s signed-by=/usr/share/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/azure-cli/ %s main\n' \
      "$(dpkg --print-architecture)" "$codename" > /etc/apt/sources.list.d/azure-cli.list
    apt-get update -qq
    apt-get install -y -qq azure-cli >>"$LOG_FILE" 2>&1 \
      || fail "Azure CLI install failed, see $LOG_FILE"
  elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
    PKG=$(command -v dnf || command -v yum)
    rpm --import https://packages.microsoft.com/keys/microsoft.asc
    "$PKG" install -y https://packages.microsoft.com/config/rhel/9/packages-microsoft-prod.rpm >>"$LOG_FILE" 2>&1 || true
    "$PKG" install -y azure-cli >>"$LOG_FILE" 2>&1 || fail "Azure CLI install failed, see $LOG_FILE"
  elif command -v zypper >/dev/null 2>&1; then
    rpm --import https://packages.microsoft.com/keys/microsoft.asc
    zypper install -y azure-cli >>"$LOG_FILE" 2>&1 || fail "Azure CLI install failed, see $LOG_FILE"
  else
    fail "Unsupported distribution - install the Azure CLI manually and re-run."
  fi
fi
command -v az >/dev/null 2>&1 || fail "Azure CLI installation could not be verified."
cli_version=$(run_az version --query '"azure-cli"' -o tsv 2>>"$LOG_FILE") || fail "Azure CLI version check failed, see $LOG_FILE"
[[ -n "$cli_version" ]] || fail "Azure CLI version response is empty"
ERROR_CATEGORY=""
command -v openssl >/dev/null 2>&1 || fail "openssl is required but not installed."
success "Azure CLI Installed: $cli_version"

# ---- Authenticating to Azure ------------------------------------------------

step "Authenticating to Azure"
ERROR_CATEGORY=AuthenticationFailed
if [[ -n "$AZURE_CLIENT_ID" ]]; then
  # Always re-login: a cached session may belong to a different identity on this VM
  # --client-id replaced --username in newer Azure CLI releases, so try both
  run_az login --identity --client-id "$AZURE_CLIENT_ID" >/dev/null 2>>"$LOG_FILE" \
    || run_az login --identity --username "$AZURE_CLIENT_ID" >/dev/null 2>>"$LOG_FILE" \
    || fail "az login --identity for $AZURE_CLIENT_ID failed, see $LOG_FILE"
  info "Using user-assigned identity: $AZURE_CLIENT_ID"
else
  run_az login --identity >/dev/null 2>>"$LOG_FILE" \
    || fail "az login --identity failed, see $LOG_FILE"
  info "Using system-assigned identity"
fi
ERROR_CATEGORY=""
success "Authenticated to Azure"

# ---- Detecting web server ---------------------------------------------------

step "Detecting web server"
WEB_SERVER=""
APACHE_BIN=""
if command -v nginx >/dev/null 2>&1; then
  WEB_SERVER="nginx"
elif command -v apachectl >/dev/null 2>&1; then
  WEB_SERVER="apache"; APACHE_BIN="apachectl"
elif command -v apache2ctl >/dev/null 2>&1; then
  WEB_SERVER="apache"; APACHE_BIN="apache2ctl"
elif command -v httpd >/dev/null 2>&1; then
  WEB_SERVER="apache"; APACHE_BIN="httpd"
else
  fail "Neither nginx nor Apache was found on this host"
fi
success "Detected web server: $WEB_SERVER"

# A config that is already broken must not be blamed on - or rolled back by - this run
CONFIG_OK=1
if [[ "$WEB_SERVER" == "nginx" ]]; then
  nginx -t >"$TMP_DIR/preflight.txt" 2>&1 || CONFIG_OK=0
else
  "$APACHE_BIN" -t >"$TMP_DIR/preflight.txt" 2>&1 || CONFIG_OK=0
fi
if (( CONFIG_OK )); then
  info "Existing configuration passes its config test"
else
  cat "$TMP_DIR/preflight.txt" >> "$LOG_FILE"
  warn "Existing configuration is already invalid, $WEB_SERVER cannot be reloaded until it is fixed:"
  warn "$(grep -m1 -iE 'emerg|error|syntax' "$TMP_DIR/preflight.txt" || head -n1 "$TMP_DIR/preflight.txt")"
fi

# ---- Collecting server names ------------------------------------------------

step "Collecting server names"
# Each entry is "hostname<TAB>config-file" so the matching vhost can be updated later
VHOST_MAP="$TMP_DIR/vhosts.tsv"
: > "$VHOST_MAP"

# Extracts "server_name a b c;" / "ServerName a" / "ServerAlias a b" from a config file
parse_server_names() {
  local conf="$1"
  awk -v conf="$conf" '
    /^[[:space:]]*(server_name|ServerName|ServerAlias)[[:space:]]/ {
      line = $0
      sub(/#.*$/, "", line); sub(/;.*$/, "", line)
      sub(/^[[:space:]]*(server_name|ServerName|ServerAlias)[[:space:]]+/, "", line)
      n = split(line, names, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        if (names[i] != "" && names[i] != "_" && names[i] !~ /^[*~]/) print names[i] "\t" conf
      }
    }
  ' "$conf"
}

if [[ "$WEB_SERVER" == "nginx" ]]; then
  # nginx -T dumps the fully resolved config, annotated with "# configuration file <path>:"
  if nginx -T > "$TMP_DIR/nginx-dump.txt" 2>"$TMP_DIR/nginx-err.txt"; then
    awk '
      /^# configuration file / { file = $4; sub(/:$/, "", file); next }
      /^[[:space:]]*server_name[[:space:]]/ {
        line = $0
        sub(/#.*$/, "", line); sub(/;.*$/, "", line)
        sub(/^[[:space:]]*server_name[[:space:]]+/, "", line)
        n = split(line, names, /[[:space:]]+/)
        for (i = 1; i <= n; i++) {
          if (names[i] != "" && names[i] != "_" && names[i] !~ /^[*~]/) print names[i] "\t" file
        }
      }
    ' "$TMP_DIR/nginx-dump.txt" | sort -u > "$VHOST_MAP"
  else
    # A config test failure is expected on first run, when the vhost still points at a
    # certificate path this script has not created yet - fall back to scanning the tree
    cat "$TMP_DIR/nginx-err.txt" >> "$LOG_FILE"
    warn "nginx -T failed: $(head -n 3 "$TMP_DIR/nginx-err.txt" | tr '\n' ' ')"
    warn "Falling back to scanning nginx config for server names"
    # Prefer sites-enabled so disabled vhosts are not given certificates;
    # -R (not -r) follows the symlinks it contains
    NGINX_SCAN_ROOT=/etc/nginx
    if [[ -d /etc/nginx/sites-enabled ]]; then NGINX_SCAN_ROOT=/etc/nginx/sites-enabled; fi
    while IFS= read -r conf; do
      parse_server_names "$conf"
    done < <(grep -RlE '^[[:space:]]*server_name[[:space:]]' "$NGINX_SCAN_ROOT" 2>/dev/null || true) \
      | sort -u > "$VHOST_MAP"
  fi
else
  # apachectl -S lines all end in "(<file>:<line>)" preceded by the host name, whether
  # they read "port 443 namevhost x.com (...)", "*:80 x.com (...)" or "default server x.com (...)"
  if "$APACHE_BIN" -S > "$TMP_DIR/apache-dump.txt" 2>&1; then
    awk '
      $NF ~ /^\(\/.*:[0-9]+\)$/ && NF >= 2 {
        host = $(NF - 1)
        file = $NF
        gsub(/[()]/, "", file)
        sub(/:[0-9]+$/, "", file)
        if (host ~ /\./ && host !~ /^[*:]/) print host "\t" file
      }
    ' "$TMP_DIR/apache-dump.txt" | sort -u > "$VHOST_MAP"
  else
    cat "$TMP_DIR/apache-dump.txt" >> "$LOG_FILE"
    warn "$APACHE_BIN -S failed: $(head -n 3 "$TMP_DIR/apache-dump.txt" | tr '\n' ' ')"
  fi

  # -S reports nothing useful when every vhost lacks a ServerName, so scan the tree
  if [[ ! -s "$VHOST_MAP" ]]; then
    warn "No server names in $APACHE_BIN -S output, scanning Apache config instead"
    APACHE_ROOT=$([[ -d /etc/apache2 ]] && echo /etc/apache2 || echo /etc/httpd)
    if [[ -d "$APACHE_ROOT/sites-enabled" ]]; then APACHE_ROOT="$APACHE_ROOT/sites-enabled"; fi
    while IFS= read -r conf; do
      parse_server_names "$conf"
    done < <(grep -RlE '^[[:space:]]*ServerName[[:space:]]' "$APACHE_ROOT" 2>/dev/null || true) \
      | sort -u > "$VHOST_MAP"
  fi
fi

if [[ ! -s "$VHOST_MAP" ]]; then
  if [[ "$WEB_SERVER" == "apache" ]]; then
    fail "No ServerName found in any enabled Apache vhost - add 'ServerName <fqdn>' to your site config and re-run"
  fi
  fail "No server_name found in any enabled nginx vhost - add 'server_name <fqdn>;' to your site config and re-run"
fi

# sites-enabled entries are symlinks into sites-available, so resolve to the real
# file to avoid staging the same config twice under two different paths
while IFS=$'\t' read -r vhost_name vhost_file; do
  printf '%s\t%s\n' "$vhost_name" "$(realpath -m "$vhost_file" 2>/dev/null || echo "$vhost_file")"
done < "$VHOST_MAP" | sort -u > "$VHOST_MAP.tmp"
mv "$VHOST_MAP.tmp" "$VHOST_MAP"

mapfile -t SERVER_NAMES < <(cut -f1 "$VHOST_MAP" | sort -u)
success "Found ${#SERVER_NAMES[@]} server name(s)"
for name in "${SERVER_NAMES[@]}"; do info "- $name"; done

# ---- Locating Key Vault -----------------------------------------------------

step "Locating Key Vault"
ERROR_CATEGORY=KeyVaultAccessFailed
if [[ -n "$KEY_VAULT_NAME" ]]; then
  info "Using manual override"
else
  az_tsv "$TMP_DIR/vaults.txt" keyvault list --query '[].name' \
    || fail "az keyvault list failed: $AZ_ERROR"
  mapfile -t VAULTS < <(grep -v '^$' "$TMP_DIR/vaults.txt" || true)
  (( ${#VAULTS[@]} > 0 )) || fail "No Key Vault accessible to this managed identity"
  (( ${#VAULTS[@]} == 1 )) || fail "Expected exactly one accessible Key Vault, found ${#VAULTS[@]}: ${VAULTS[*]}"
  KEY_VAULT_NAME="${VAULTS[0]}"
fi
[[ "$KEY_VAULT_NAME" =~ ^[A-Za-z][A-Za-z0-9-]{1,22}[A-Za-z0-9]$ ]] || fail "Invalid Key Vault name"
success "Using Key Vault: $KEY_VAULT_NAME"

# ---- Matching certificates --------------------------------------------------

step "Matching certificates"
declare -A CERT_BY_HOST CERT_FINGERPRINT CERT_EXPIRY CERT_DAYS CERT_VERSION

for host in "${SERVER_NAMES[@]}"; do
  # Rejects anything that is not a plain hostname, so it can never escape $CERT_DIR
  if [[ ! "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    warn "Skipping malformed server name: $host"
    continue
  fi

  # Key Vault names cannot contain dots, so site.example.com is stored as site-example-com
  cert="${host//./-}"

  # Reads only the public certificate (cer) - no secret access, no local changes
  ERROR_CATEGORY=KeyVaultAccessFailed
  if ! az_tsv "$TMP_DIR/metadata.tsv" keyvault certificate show --vault-name "$KEY_VAULT_NAME" --name "$cert" --query '[[cer,sid]]'; then
    case "$AZ_ERROR" in
      *CERTIFICATE_VERIFY_FAILED*|*SSLError*|*"certificate verify failed"*)
        # ARM reached the vault but the data plane did not, so this is name resolution
        # or TLS interception in front of <vault>.vault.azure.net
        info "$KEY_VAULT_NAME.vault.azure.net resolves to: $(getent hosts "$KEY_VAULT_NAME.vault.azure.net" | awk '{print $1}' | tr '\n' ' ')"
        fail "TLS validation failed reaching $KEY_VAULT_NAME.vault.azure.net - check private endpoint DNS or an intercepting proxy: $AZ_ERROR" ;;
      *Forbidden*|*AccessDenied*|*"not authorized"*|*"does not have"*)
        fail "Access denied reading '$cert' - grant the identity get on certificates and secrets: $AZ_ERROR" ;;
      *)
        if [[ "$AZ_ERROR" =~ (^|[^[:alnum:]_])CertificateNotFound([^[:alnum:]_]|$) ]]; then
          warn "$host: no certificate named '$cert' in $KEY_VAULT_NAME"
          continue
        fi
        fail "$host: could not read '$cert': $AZ_ERROR" ;;
    esac
  fi

  ERROR_CATEGORY=CertificateValidationFailed
  IFS=$'\t' read -r cer sid < "$TMP_DIR/metadata.tsv" || fail "Missing certificate metadata for $cert"
  sid_pattern="^https://${KEY_VAULT_NAME,,}\\.[a-z0-9.-]+/secrets/${cert,,}/([a-f0-9]{32})$"
  [[ "${sid,,}" =~ $sid_pattern ]] || fail "Invalid versioned secret ID for $cert"
  CERT_VERSION["$cert"]="${BASH_REMATCH[1]}"
  base64 -d <<< "$cer" > "$TMP_DIR/$cert.der" || fail "Could not decode certificate data for $cert"
  openssl x509 -inform DER -in "$TMP_DIR/$cert.der" -out "$TMP_DIR/$cert.vault.pem" \
    || fail "Could not parse certificate data for $cert"

  CERT_FINGERPRINT["$cert"]="$(openssl x509 -in "$TMP_DIR/$cert.vault.pem" -noout -fingerprint -sha256 | cut -d= -f2-)"
  raw_expiry="$(openssl x509 -in "$TMP_DIR/$cert.vault.pem" -noout -enddate | cut -d= -f2)"
  CERT_EXPIRY["$cert"]="$(date -d "$raw_expiry" '+%Y-%m-%d')"
  expires_at="$(date -d "$raw_expiry" +%s)"
  remaining=$(( expires_at - $(date +%s) ))
  days=$(( remaining / 86400 + (remaining % 86400 > 0) ))
  CERT_DAYS["$cert"]=$days
  if (( SYSLOG && !DRY_RUN && days <= 14 )); then
    printf -v expiry_fields '"Certificate":{"Hostname":"%s","ExpiresUtc":"%s","DaysRemaining":%d}' \
      "$host" "$(date -u -d "@$expires_at" '+%Y-%m-%dT%H:%M:%SZ')" "$days"
    if (( days <= 7 )); then
      renewal_event err 1004 "$expiry_fields"
    else
      renewal_event warning 1003 "$expiry_fields"
    fi
  fi

  (( remaining > 0 )) || fail "Certificate '$cert' has already expired"
  openssl x509 -in "$TMP_DIR/$cert.vault.pem" -noout -ext subjectAltName | grep -q 'DNS:' \
    || fail "No DNS SAN for $cert"
  openssl x509 -in "$TMP_DIR/$cert.vault.pem" -noout -checkhost "$host" | grep -q 'does match certificate' \
    || fail "Certificate '$cert' does not cover $host"
  CERT_BY_HOST["$host"]="$cert"
  MATCHED_HOSTS+=("$host")
  info "$host"
  detail "$cert, expires ${CERT_EXPIRY[$cert]} (${CERT_DAYS[$cert]} days)"
done

(( ${#MATCHED_HOSTS[@]} > 0 )) || fail "No certificate in $KEY_VAULT_NAME matches: ${SERVER_NAMES[*]}"
success "Matched ${#MATCHED_HOSTS[@]} of ${#SERVER_NAMES[@]} host(s)"

# ---- Checking certificate status --------------------------------------------

step "Checking certificate status"
ERROR_CATEGORY=CertificateValidationFailed

key_matches() {
  local public private
  public=$(openssl x509 -in "$1" -noout -pubkey) || return 1
  private=$(openssl pkey -in "$2" -passin pass: -pubout) || return 1
  [[ -n "$private" && "$public" == "$private" ]]
}

for host in "${MATCHED_HOSTS[@]}"; do
  cert="${CERT_BY_HOST[$host]}"
  local_fingerprint=""
  if [[ -f "$CERT_DIR/$host/fullchain.pem" ]]; then
    local_fingerprint="$(openssl x509 -in "$CERT_DIR/$host/fullchain.pem" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2- || true)"
  fi

  if [[ "${CERT_FINGERPRINT[$cert]}" == "$local_fingerprint" ]] &&
     key_matches "$CERT_DIR/$host/fullchain.pem" "$CERT_DIR/$host/privkey.pem" 2>/dev/null; then
    info "$host: up to date"
    # An up-to-date copy of a near-expiry certificate means the ACME issuance
    # side has not renewed it yet, which this script cannot fix
    (( ${CERT_DAYS[$cert]} > 14 )) \
      || warn "$host expires in ${CERT_DAYS[$cert]} days - check the ACME renewal job"
  else
    STALE_HOSTS+=("$host")
    info "$host: needs update"
  fi
done

STALE_CERTS=()
if (( ${#STALE_HOSTS[@]} > 0 )); then
  mapfile -t STALE_CERTS < <(for host in "${STALE_HOSTS[@]}"; do echo "${CERT_BY_HOST[$host]}"; done | sort -u)
fi
success "${#STALE_HOSTS[@]} of ${#MATCHED_HOSTS[@]} host(s) need a new certificate"

if (( DRY_RUN )); then
  for host in "${STALE_HOSTS[@]:-}"; do
    if [[ -n "$host" ]]; then
      info "Dry run: ${CERT_BY_HOST[$host]} would be installed to $CERT_DIR/$host"
    fi
  done
fi

# ---- Downloading certificates -----------------------------------------------

# OpenSSL 3 rejects the legacy RC2 encryption used by some PFX exports unless -legacy is passed
pkcs12() { openssl pkcs12 "$@" -passin pass: 2>/dev/null || openssl pkcs12 "$@" -passin pass: -legacy; }
# Strips OpenSSL's bag attribute preamble so nginx/Apache see clean PEM
strip_pem() { awk '/^-----BEGIN/,/^-----END/' "$1"; }

step "Downloading certificates"
for cert in "${STALE_CERTS[@]:-}"; do
  [[ -n "$cert" ]] || continue
  (( DRY_RUN )) && continue
  # Certificates are stored as PFX-encoded secrets alongside the certificate object
  pfx_b64="$TMP_DIR/$cert.b64"
  pfx_file="$TMP_DIR/$cert.pfx"
  ERROR_CATEGORY=KeyVaultAccessFailed
  az_tsv "$pfx_b64" keyvault secret show --vault-name "$KEY_VAULT_NAME" --name "$cert" --version "${CERT_VERSION[$cert]}" --query 'value' \
    || fail "Failed to read secret '$cert' from Key Vault '$KEY_VAULT_NAME': $AZ_ERROR"
  ERROR_CATEGORY=CertificateValidationFailed
  [[ -s "$pfx_b64" ]] || fail "Secret '$cert' is empty"
  base64 -d < "$pfx_b64" > "$pfx_file" || fail "Could not decode PFX data for $cert"
  shred -u "$pfx_b64" 2>/dev/null || rm -f "$pfx_b64"

  # -nokeys emits the leaf plus any chain certs in one pass, which is exactly a fullchain
  pkcs12 -in "$pfx_file" -nokeys -out "$TMP_DIR/$cert.chainbag.pem" || fail "Could not extract certificate from PFX for $cert"
  pkcs12 -in "$pfx_file" -nocerts -nodes -out "$TMP_DIR/$cert.rawkey.pem" || fail "Could not extract private key from PFX for $cert"
  shred -u "$pfx_file" 2>/dev/null || rm -f "$pfx_file"

  strip_pem "$TMP_DIR/$cert.chainbag.pem" > "$TMP_DIR/$cert.fullchain.pem"
  strip_pem "$TMP_DIR/$cert.rawkey.pem" > "$TMP_DIR/$cert.privkey.pem"

  new_fingerprint="$(openssl x509 -in "$TMP_DIR/$cert.fullchain.pem" -noout -fingerprint -sha256 | cut -d= -f2-)"
  [[ "$new_fingerprint" == "${CERT_FINGERPRINT[$cert]}" ]] \
    || fail "Downloaded $cert fingerprint ($new_fingerprint) does not match Key Vault (${CERT_FINGERPRINT[$cert]})"

  [[ $(grep -c '^-----BEGIN .*PRIVATE KEY-----' "$TMP_DIR/$cert.privkey.pem") == 1 ]] \
    || fail "Expected exactly one private key for $cert"
  key_matches "$TMP_DIR/$cert.fullchain.pem" "$TMP_DIR/$cert.privkey.pem" \
    || fail "Private key does not match the certificate for $cert"
  openssl verify -auth_level 2 -purpose sslserver -untrusted "$TMP_DIR/$cert.fullchain.pem" \
    "$TMP_DIR/$cert.vault.pem" >>"$LOG_FILE" 2>&1 || fail "Certificate validation failed for $cert, see $LOG_FILE"

  info "Downloaded and verified: $cert"
done
if (( DRY_RUN )); then
  info "Dry run: skipped downloading ${#STALE_CERTS[@]} certificate(s)"
else
  success "All certificates downloaded and verified"
fi

# ---- Validating site configuration ------------------------------------------

step "Validating site configuration"
ERROR_CATEGORY=ConfigurationFailed
# The rewrite is file-wide, so a file serving hosts that need different certificates
# cannot be edited safely and is skipped rather than given one host's certificate
declare -A FILE_HOST
declare -A CONFLICT_FILES
for host in "${MATCHED_HOSTS[@]}"; do
  while IFS= read -r conf; do
    [[ -n "$conf" ]] || continue
    existing="${FILE_HOST[$conf]:-}"
    if [[ -z "$existing" ]]; then
      FILE_HOST["$conf"]="$host"
    elif [[ "${CERT_BY_HOST[$existing]}" != "${CERT_BY_HOST[$host]}" ]]; then
      CONFLICT_FILES["$conf"]=1
      warn "$conf serves hosts needing different certificates ($existing, $host) - skipping, split it into one file per site"
    fi
  done < <(awk -F'\t' -v h="$host" '$1 == h { print $2 }' "$VHOST_MAP")
done

TARGET_FILES=()
for conf in "${!FILE_HOST[@]}"; do
  [[ -n "${CONFLICT_FILES[$conf]:-}" ]] || TARGET_FILES+=("$conf")
done

# Rewrites are staged in the temp dir first so nothing is touched until every file validates
STAGE_DIR="$TMP_DIR/stage"
mkdir -p "$STAGE_DIR"
declare -A STAGED ORIGINAL
declare -A TLS_HOSTS
PENDING_FILES=()
NO_TLS_FILES=()
APPENDED_FILES=()
STAGE_INDEX=0
TLS_ACTION=""

# Gives a config file a working TLS vhost: injects the certificate directives into an
# existing TLS listener, or generates a whole vhost when the site is HTTP-only
append_tls_block() {
  local conf="$1" host="$2" fullchain="$3" privkey="$4" staged="$5" root=""

  if [[ "$WEB_SERVER" == "nginx" ]]; then
    if grep -qE '^[[:space:]]*listen[[:space:]].*ssl' "$conf"; then
      # Inserted after the last of the consecutive listen directives, so an
      # IPv4/IPv6 pair is not split apart
      awk -v fc="$fullchain" -v pk="$privkey" '
        { lines[NR] = $0 }
        END {
          for (i = 1; i <= NR; i++) {
            if (!at && lines[i] ~ /^[[:space:]]*listen[[:space:]]/ && lines[i] ~ /ssl/) {
              j = i
              while (j + 1 <= NR && lines[j + 1] ~ /^[[:space:]]*listen[[:space:]]/) j++
              at = j
            }
          }
          for (i = 1; i <= NR; i++) {
            print lines[i]
            if (i == at) {
              match(lines[i], /^[[:space:]]*/)
              indent = substr(lines[i], 1, RLENGTH)
              print indent "ssl_certificate " fc ";"
              print indent "ssl_certificate_key " pk ";"
            }
          }
        }
      ' "$conf" > "$staged"
      TLS_ACTION="certificate directives added to existing ssl listener"
      return 0
    fi

    root="$(awk '/^[[:space:]]*root[[:space:]]/ { sub(/;.*$/, ""); sub(/^[[:space:]]*root[[:space:]]+/, ""); print; exit }' "$conf")"
    [[ -n "$root" ]] || root="/var/www/html"

    cat "$conf" > "$staged"
    cat >> "$staged" <<EOF

# TLS vhost generated by Invoke-KeyVaultCertRenewal.sh
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $host;

    ssl_certificate $fullchain;
    ssl_certificate_key $privkey;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;

    root $root;
    index index.html index.htm index.nginx-debian.html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
    TLS_ACTION="TLS vhost generated"
  else
    if grep -qiE '<VirtualHost[^>]*:443' "$conf"; then
      awk -v fc="$fullchain" -v pk="$privkey" '
        { print }
        !done && /<VirtualHost[^>]*:443/ {
          match($0, /^[[:space:]]*/)
          indent = substr($0, 1, RLENGTH) "    "
          print indent "SSLEngine on"
          print indent "SSLCertificateFile " fc
          print indent "SSLCertificateKeyFile " pk
          done = 1
        }
      ' "$conf" > "$staged"
      TLS_ACTION="certificate directives added to existing :443 vhost"
      return 0
    fi

    root="$(awk '/^[[:space:]]*DocumentRoot[[:space:]]/ { sub(/^[[:space:]]*DocumentRoot[[:space:]]+/, ""); gsub(/"/, ""); print; exit }' "$conf")"
    [[ -n "$root" ]] || root="/var/www/html"

    cat "$conf" > "$staged"
    cat >> "$staged" <<EOF

# TLS vhost generated by Invoke-KeyVaultCertRenewal.sh
<VirtualHost *:443>
    ServerName $host
    DocumentRoot $root

    SSLEngine on
    SSLCertificateFile $fullchain
    SSLCertificateKeyFile $privkey
    SSLProtocol -all +TLSv1.2 +TLSv1.3
</VirtualHost>
EOF
    TLS_ACTION="TLS vhost generated"
  fi
  return 0
}

for conf in "${TARGET_FILES[@]}"; do
  if [[ ! -f "$conf" ]]; then warn "Config file not found: $conf"; continue; fi

  cert_host="${FILE_HOST[$conf]}"
  fullchain="$CERT_DIR/$cert_host/fullchain.pem"
  privkey="$CERT_DIR/$cert_host/privkey.pem"
  staged="$STAGE_DIR/$((STAGE_INDEX++)).conf"
  ORIGINAL["$conf"]="$staged.original"
  cp -- "$conf" "${ORIGINAL[$conf]}"

  if ! grep -qiE '^[[:space:]]*(ssl_certificate|SSLCertificateFile)[[:space:]]' "$conf"; then
    if (( ! APPEND_TLS )); then
      NO_TLS_FILES+=("$conf")
      continue
    fi
    append_tls_block "$conf" "$cert_host" "$fullchain" "$privkey" "$staged"
    TLS_HOSTS["$cert_host"]=1
    STAGED["$conf"]="$staged"
    PENDING_FILES+=("$conf")
    APPENDED_FILES+=("$conf")
    info "$conf"
    detail "$TLS_ACTION"
    continue
  fi

  TLS_HOSTS["$cert_host"]=1
  if [[ "$WEB_SERVER" == "nginx" ]]; then
    sed -E \
      -e "s#^([[:space:]]*)ssl_certificate[[:space:]]+[^;]+;#\1ssl_certificate $fullchain;#" \
      -e "s#^([[:space:]]*)ssl_certificate_key[[:space:]]+[^;]+;#\1ssl_certificate_key $privkey;#" \
      "$conf" > "$staged"
  else
    sed -E \
      -e "s#^([[:space:]]*)SSLCertificateFile[[:space:]]+.*#\1SSLCertificateFile $fullchain#I" \
      -e "s#^([[:space:]]*)SSLCertificateKeyFile[[:space:]]+.*#\1SSLCertificateKeyFile $privkey#I" \
      -e "/^[[:space:]]*SSLCertificateChainFile[[:space:]]/Id" \
      "$conf" > "$staged"
  fi

  if cmp -s "$conf" "$staged"; then
    info "$conf"
    detail "already current"
  else
    STAGED["$conf"]="$staged"
    PENDING_FILES+=("$conf")
    info "$conf"
    detail "certificate paths to be updated"
  fi
done

if (( ${#NO_TLS_FILES[@]} > 0 )); then
  warn "${#NO_TLS_FILES[@]} vhost(s) left unchanged - add ssl_certificate/ssl_certificate_key pointing at $CERT_DIR/<fqdn>/:"
  for conf in "${NO_TLS_FILES[@]}"; do warn "  $conf (${FILE_HOST[$conf]})"; done
fi

success "Validated ${#TARGET_FILES[@]} config file(s), ${#PENDING_FILES[@]} to update (${#APPENDED_FILES[@]} new TLS vhost(s))"

if (( DRY_RUN )); then
  step "Done"
  success "Dry run complete, no certificates or site configuration changed"
  exit 0
fi

WEB_SERVICE=nginx
if [[ "$WEB_SERVER" == apache ]]; then
  WEB_SERVICE=$(systemctl list-units --type=service --all --no-legend --plain 'apache2.service' 'httpd.service' | awk 'NR == 1 {print $1}')
  WEB_SERVICE="${WEB_SERVICE:-apache2}"
fi

service_running() {
  local state
  if state=$(systemctl is-active "$WEB_SERVICE"); then return 0; fi
  [[ "$state" == inactive ]] || fail "Cannot confirm $WEB_SERVICE state: ${state:-unknown}"
  return 1
}

verify_tls() {
  local host fingerprint attempt
  (( VERIFY_TLS )) || return 0
  step "Verifying live TLS"
  ERROR_CATEGORY=TlsVerificationFailed
  for host in "${!TLS_HOSTS[@]}"; do
    if (( RELOAD_ATTEMPTED )) && [[ -z "${PUBLISHED[$CERT_DIR/$host/fullchain.pem]:-}" && -z "${CHANGED_TLS[$host]:-}" ]]; then
      continue
    fi
    for attempt in 1 2 3; do
      if timeout -k 1s 5s openssl s_client -connect "$TLS_ENDPOINT" -servername "$host" \
        -verify_hostname "$host" -verify_return_error -auth_level 2 </dev/null >"$TMP_DIR/served.txt" 2>>"$LOG_FILE" &&
        fingerprint=$(openssl x509 -in "$TMP_DIR/served.txt" -noout -fingerprint -sha256 | cut -d= -f2-) &&
        [[ "$fingerprint" == "${CERT_FINGERPRINT[${CERT_BY_HOST[$host]}]}" ]]; then
        (( ++TLS_VERIFIED ))
        break
      fi
      (( attempt < 3 )) || fail "Live TLS verification failed for $host at $TLS_ENDPOINT"
      sleep 1
    done
  done
}

if (( ${#STALE_HOSTS[@]} == 0 && ${#PENDING_FILES[@]} == 0 )); then
  (( CONFIG_OK )) || fail "Existing configuration is invalid"
  if (( VERIFY_TLS )); then
    if service_running; then verify_tls; else warn "$WEB_SERVICE is inactive; live TLS not checked"; fi
  fi
  step "Done"
  success "All certificates and site configuration are already up to date, nothing to do."
  exit 0
fi

# ---- Applying site configuration --------------------------------------------

BACKUP_DIR="/var/backups/keyvault-acme-update/$(date +%Y%m%d%H%M%S)-$$"
declare -A BACKUP_OF=() PUBLISHED=() CHANGED_TLS=()
TEMP_FILE=""

remove_key_backups() {
  local path
  for path in "${!BACKUP_OF[@]}"; do
    if [[ "$path" == */privkey.pem ]]; then
      shred -u "${BACKUP_OF[$path]}" 2>/dev/null || rm -f -- "${BACKUP_OF[$path]}" \
        || warn "Could not remove private key backup in $BACKUP_DIR"
    fi
  done
}

publish_file() {
  local source="$1" path="$2" mode="${3:-}" backup
  [[ ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || fail "Unsafe destination: $path"
  if [[ -f "$path" ]]; then
    backup="$BACKUP_DIR/${path//\//_}"
    [[ ! -e "$backup" ]] || fail "Backup name collision: $path"
    cp -p -- "$path" "$backup"
    BACKUP_OF["$path"]="$backup"
  fi
  # Rename on the destination filesystem so a failed write never truncates a live file.
  TEMP_FILE=$(mktemp "${path%/*}/.kvrenewal.XXXXXXXX")
  if [[ -n "$mode" ]]; then
    install -m "$mode" -o root -g root "$source" "$TEMP_FILE"
  else
    cp -p -- "$path" "$TEMP_FILE"
    cat "$source" > "$TEMP_FILE"
  fi
  PUBLISHED["$path"]="$source"
  mv -fT -- "$TEMP_FILE" "$path"
  TEMP_FILE=""
}

rollback() {
  local path failed=0 restore
  echo "Rolling back configuration and certificates" >&2
  if [[ -n "$TEMP_FILE" ]]; then rm -f -- "$TEMP_FILE" || failed=1; fi
  for path in "${!PUBLISHED[@]}"; do
    if [[ -L "$path" ]]; then failed=1; continue; fi
    if [[ -n "${BACKUP_OF[$path]:-}" ]] && cmp -s "$path" "${BACKUP_OF[$path]}"; then continue; fi
    if [[ ! -e "$path" && -z "${BACKUP_OF[$path]:-}" ]]; then continue; fi
    if ! cmp -s "$path" "${PUBLISHED[$path]}"; then
      echo "Refusing to overwrite a concurrent change: $path" >&2
      failed=1
    elif [[ -n "${BACKUP_OF[$path]:-}" ]]; then
      restore=$(mktemp "${path%/*}/.kvrestore.XXXXXXXX") || { failed=1; continue; }
      if ! cp -p -- "${BACKUP_OF[$path]}" "$restore" || ! mv -fT -- "$restore" "$path"; then
        rm -f -- "$restore"
        failed=1
      fi
    else
      rm -f -- "$path" || failed=1
    fi
  done
  if (( SSL_MODULE_ENABLED )); then a2dismod ssl >>"$LOG_FILE" 2>&1 || failed=1; fi
  if (( CONFIG_OK )); then "${APACHE_BIN:-nginx}" -t >>"$LOG_FILE" 2>&1 || failed=1; fi
  if (( RELOAD_ATTEMPTED && !failed )); then
    if (( !CONFIG_OK )) || ! systemctl reload "$WEB_SERVICE" >>"$LOG_FILE" 2>&1; then failed=1; fi
  fi
  (( !failed ))
}

step "Installing certificates"
ERROR_CATEGORY=InstallationFailed
install -d -m 0700 -o root -g root "$BACKUP_DIR"
TRANSACTION=1
for host in "${STALE_HOSTS[@]}"; do
  cert="${CERT_BY_HOST[$host]}"
  target_dir="$CERT_DIR/$host"
  [[ ! -L "$target_dir" ]] || fail "Refusing symlinked certificate directory: $target_dir"
  install -d -m 0750 -o root -g root "$target_dir"
  publish_file "$TMP_DIR/$cert.fullchain.pem" "$target_dir/fullchain.pem" 0644
  publish_file "$TMP_DIR/$cert.privkey.pem" "$target_dir/privkey.pem" 0600
  info "Installed: $target_dir"
done

step "Applying site configuration"
ERROR_CATEGORY=ConfigurationFailed
for conf in "${PENDING_FILES[@]:-}"; do
  [[ -n "$conf" ]] || continue
  cmp -s "$conf" "${ORIGINAL[$conf]}" || fail "Config changed during renewal: $conf"
  publish_file "${STAGED[$conf]}" "$conf"
  CHANGED_TLS["${FILE_HOST[$conf]}"]=1
  info "Applied: $conf"
done

if (( ${#PENDING_FILES[@]} == 0 )); then
  info "No config changes required, certificate files replaced in place"
fi

# A generated <VirtualHost *:443> is inert without mod_ssl, and apachectl -t
# still passes without it, so the module has to be enabled explicitly
if [[ "$WEB_SERVER" == "apache" ]] && (( ${#APPENDED_FILES[@]} > 0 )); then
  if "$APACHE_BIN" -M 2>/dev/null | grep -q ssl_module; then
    info "mod_ssl already enabled"
  elif command -v a2enmod >/dev/null 2>&1; then
    a2enmod ssl >>"$LOG_FILE" 2>&1 || fail "a2enmod ssl failed, see $LOG_FILE"
    SSL_MODULE_ENABLED=1
    info "Enabled mod_ssl (also adds Listen 443 via ports.conf)"
  else
    fail "mod_ssl is not loaded and a2enmod is unavailable - install it (e.g. 'dnf install mod_ssl') and re-run"
  fi

  apache_root=$([[ -d /etc/apache2 ]] && echo /etc/apache2 || echo /etc/httpd)
  grep -RqE '^[[:space:]]*Listen[[:space:]]+([0-9.]+:)?443' "$apache_root" 2>/dev/null \
    || warn "No 'Listen 443' directive found under $apache_root - the new TLS vhost will not bind"
fi

# The config test runs against the live tree, so it can only happen once changes are applied
if [[ "$WEB_SERVER" == "nginx" ]]; then
  nginx -t >"$TMP_DIR/posttest.txt" 2>&1 && CONFIG_TEST_OK=1 || CONFIG_TEST_OK=0
else
  "$APACHE_BIN" -t >"$TMP_DIR/posttest.txt" 2>&1 && CONFIG_TEST_OK=1 || CONFIG_TEST_OK=0
fi
cat "$TMP_DIR/posttest.txt" >> "$LOG_FILE"

if (( ! CONFIG_TEST_OK )); then
  if (( CONFIG_OK )); then
    fail "$WEB_SERVER config test failed after applying changes: $(grep -m1 -iE 'emerg|error|syntax' "$TMP_DIR/posttest.txt" || true)"
  fi
  # The config was already failing before this run, so the new certificates are
  # kept and only the reload is skipped
  TRANSACTION=0
  PENDING=${#STALE_HOSTS[@]}
  warn "Certificates installed, but $WEB_SERVER config was already invalid before this run"
  warn "Fix the config and run 'systemctl reload $WEB_SERVER' to activate them"
  exit 1
fi
success "Configuration applied and config test passed"

# ---- Reloading web server ---------------------------------------------------

step "Reloading $WEB_SERVER"
ERROR_CATEGORY=ReloadFailed

# A stopped server is not a failure - the certificates are in place and will be
# picked up whenever it is started, so there is nothing to roll back
if ! service_running; then
  PENDING=${#STALE_HOSTS[@]}
  warn "$WEB_SERVICE is not running, skipping reload - certificates are installed and will apply on next start"
else
  RELOAD_ATTEMPTED=1
  systemctl reload "$WEB_SERVICE" >>"$LOG_FILE" 2>&1 || fail "$WEB_SERVER reload failed, see $LOG_FILE"
  success "$WEB_SERVER reloaded"
  verify_tls
  UPDATED=${#STALE_HOSTS[@]}
fi
TRANSACTION=0
ERROR_CATEGORY=""

# Config backups are kept for post-mortem, but a superseded private key must not
# linger on disk once the replacement is confirmed live
if (( ${#BACKUP_OF[@]} > 0 )); then
  remove_key_backups
  info "Previous files backed up to $BACKUP_DIR"
fi
find /var/backups/keyvault-acme-update -mindepth 1 -maxdepth 1 -type d -mtime +30 \
  -exec rm -rf {} + 2>/dev/null || true

# ---- Summary ----------------------------------------------------------------

step "Done"
info "Key Vault   $KEY_VAULT_NAME"
info "Web server  $WEB_SERVER"
info "Log         $LOG_FILE"
for host in "${MATCHED_HOSTS[@]}"; do
  cert="${CERT_BY_HOST[$host]}"
  echo
  info "$host"
  detail "certificate  $cert"
  detail "installed    $CERT_DIR/$host"
  detail "expires      ${CERT_EXPIRY[$cert]} (${CERT_DAYS[$cert]} days)"
done
echo
success "Updated $UPDATED host(s), $PENDING pending activation, $TLS_VERIFIED verified by live TLS"
