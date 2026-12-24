#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C AZURE_AUTO_UPGRADE_ENABLE=false
[[ $EUID -eq 0 ]] || { echo "Maintenance requires root" >&2; exit 1; }
state=/var/lib/keyvault-cert-maintenance
lock=/run/keyvault-acme-update.lock
read -r run_id < /proc/sys/kernel/random/uuid
previous="" target="" installed="" work="" rollback="Not required"
auth=false vault=false pending=0 failure=1108
SECONDS=0

audit() {
  local priority=err message
  case "$1" in
    1100|1101|1102|1103|1200) priority=info ;;
    1105|1108) priority=warning ;;
  esac
  printf -v message '{"Operation":"AzureCliUpgrade","EventId":%d,"RunId":"%s","Outcome":"%s","PreviousVersion":"%s","TargetVersion":"%s","InstalledVersion":"%s","AuthenticationVerified":%s,"KeyVaultAccessVerified":%s,"Rollback":"%s","DurationMs":%d}' \
    "$1" "$run_id" "$2" "$previous" "$target" "$installed" "$auth" "$vault" "$rollback" "$((SECONDS * 1000))"
  echo "$message"
  logger --socket-errors=on -p "local6.$priority" -t KeyVaultCertRenewal -- "$message"
}

health() {
  local result rc
  local login=(login --identity)
  if [[ -n ${AZURE_CLIENT_ID:-} ]]; then login+=(--client-id "$AZURE_CLIENT_ID"); fi
  installed="" auth=false vault=false failure=1106
  result=$(timeout -k 5s 60s az version --query '"azure-cli"' -o tsv 2>/dev/null) || return 1
  [[ $result =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  installed=$result
  [[ -z ${1:-} || $installed == "$1" ]] || return 1
  failure=1201
  timeout -k 5s 60s az "${login[@]}" -o none >/dev/null 2>&1 || return 1
  auth=true failure=1202
  result=$(timeout -k 5s 60s az keyvault certificate show --vault-name "$KEY_VAULT_NAME" \
    --name "$AZURE_CLI_PROBE_CERTIFICATE" --query id -o tsv 2>/dev/null) || {
      rc=$?
      if (( rc == 124 || rc == 137 )); then failure=1205; fi
      return 1
    }
  [[ -n "$result" ]] || return 1
  vault=true
}

stage_deb() {
  local version=$1 dest=$2 package
  local -a matches
  if [[ "$version" == "$previous" ]]; then
    package=$(dpkg-query -W -f='${Version}' azure-cli)
  else
    package=$(apt-cache "${apt_options[@]}" madison azure-cli | awk -v v="$version-" 'index($3,v)==1 && !found {print $3; found=1}')
  fi
  [[ "$package" == "$version-"* ]] || { echo "No matching Microsoft DEB for $version" >&2; exit 1; }
  mkdir "$dest"
  (cd "$dest" && apt-get "${apt_options[@]}" download "azure-cli=$package")
  matches=("$dest"/*.deb)
  failure=1109
  [[ ${#matches[@]} == 1 && -f "${matches[0]}" ]]
  [[ $(dpkg-deb -f "${matches[0]}" Package) == azure-cli && $(dpkg-deb -f "${matches[0]}" Version) == "$package" ]]
  mv "${matches[0]}" "$dest/package.deb"
  failure=1108
}

stage_rpm() {
  local version=$1 dest=$2 spec=azure-cli-$1 identity
  local -a matches
  if [[ "$version" == "$previous" ]]; then spec=$(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' azure-cli); fi
  mkdir "$dest"
  if command -v dnf >/dev/null; then
    dnf download --destdir "$dest" "$spec"
  else
    local build=${spec#azure-cli-}
    zypper --non-interactive --pkg-cache-dir "$dest" download "azure-cli=${build%."$rpm_arch"}"
  fi
  shopt -s globstar
  matches=("$dest"/**/*.rpm)
  failure=1109
  [[ ${#matches[@]} == 1 && -f "${matches[0]}" ]]
  # Only the administrator-provisioned Microsoft key is trusted for this check.
  rpmkeys --dbpath "$work/rpmdb" --checksig --verbose "${matches[0]}" > "$work/signature"
  grep -Ei 'signature.*: OK$' "$work/signature" >/dev/null
  identity=$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "${matches[0]}")
  [[ $identity == "azure-cli-$version-"*".$rpm_arch" ]]
  [[ $version != "$previous" || $identity == "$spec" ]]
  mv "${matches[0]}" "$dest/package.rpm"
  failure=1108
}

install_package() {
  if [[ -f "$1/package.deb" ]]; then
    DEBIAN_FRONTEND=noninteractive dpkg -i "$1/package.deb"
  else
    rpm -U --oldpackage --replacepkgs "$1/package.rpm"
  fi
}

finish() {
  local rc=$? outcome=Failed
  trap - EXIT
  trap '' TERM INT
  if (( pending )); then
      audit "$failure" UpgradeFailed || echo "Audit delivery failed; proceeding with recovery" >&2
    rollback=Incomplete
    if install_package "$work/previous" && health "$previous" && mv -f "$state/pending" "$state/failed"; then
      rollback=Completed failure=1105 outcome=Recovered
    else
      failure=1106
      echo "Manual recovery required: $work" >&2
    fi
    rc=1
  fi
  if (( rc != 0 )); then audit "$failure" "$outcome" || echo "Audit delivery failed" >&2; fi
  if [[ -n "$work" && $rollback != Incomplete ]]; then rm -rf -- "$work"; fi
  exit "$rc"
}

trap finish EXIT
trap 'exit 1' TERM INT
exec 9>"$lock"
flock -n 9 || { echo "Renewal lock busy; maintenance deferred" >&2; exit 1; }
install -d -m 0700 "$state"
if [[ -e "$state/pending" ]]; then failure=1106; echo "Unresolved CLI upgrade; inspect $state" >&2; exit 1; fi
[[ ${KEY_VAULT_NAME:-} =~ ^[A-Za-z][A-Za-z0-9-]{2,23}$ && ${AZURE_CLI_PROBE_CERTIFICATE:-} =~ ^[A-Za-z0-9-]{1,127}$ ]] \
  || { echo "Configure KEY_VAULT_NAME and AZURE_CLI_PROBE_CERTIFICATE" >&2; exit 1; }
health
previous=$installed failure=1108
audit 1200 PreflightPassed
release=$(curl --proto '=https' -fsS --max-time 30 https://api.github.com/repos/Azure/azure-cli/releases/latest |
  jq -er 'select(.draft == false and .prerelease == false) | .tag_name')
[[ $release =~ ^azure-cli-([0-9]+\.[0-9]+\.[0-9]+)$ ]] || { echo "Invalid stable release tag" >&2; exit 1; }
target=${BASH_REMATCH[1]}
if [[ $(printf '%s\n' "$previous" "$target" | sort -V | tail -1) == "$previous" ]]; then
  audit 1100 Compliant
  exit 0
fi
if [[ -f "$state/failed" && $(<"$state/failed") == "$target" ]]; then
  echo "Previously failed version is quarantined" >&2
  exit 1
fi
audit 1101 Available
work=$(mktemp -d "$state/run.XXXXXXXX")
if command -v apt-get >/dev/null; then
  [[ $(dpkg-query -S "$(command -v az)") == "azure-cli: $(command -v az)" ]]
  holds=$(apt-mark showhold)
  if grep -qx azure-cli <<< "$holds"; then echo "Azure CLI package is held" >&2; exit 1; fi
  # Use an isolated list to exclude other repositories and require signed metadata.
  # shellcheck disable=SC1091
  . /etc/os-release
  key=${AZURE_CLI_SIGNING_KEY:-/usr/share/keyrings/microsoft.gpg}
  [[ -f "$key" && $key =~ ^/[a-zA-Z0-9_./-]+$ && $VERSION_CODENAME =~ ^[a-z]+$ ]]
  echo "deb [signed-by=$key] https://packages.microsoft.com/repos/azure-cli/ $VERSION_CODENAME main" > "$work/azure.list"
  mkdir "$work/lists"
  apt_options=(-o "Dir::Etc::sourcelist=$work/azure.list" -o Dir::Etc::sourceparts=- -o "Dir::State::lists=$work/lists" \
    -o Acquire::AllowInsecureRepositories=false -o APT::Get::AllowUnauthenticated=false -o APT::Update::Error-Mode=any)
  apt-get "${apt_options[@]}" update
  stage_deb "$previous" "$work/previous"
  stage_deb "$target" "$work/target"
  dpkg --no-act -i "$work/target/package.deb"
elif command -v rpm >/dev/null; then
  [[ $(rpm -qf --qf '%{NAME}' "$(command -v az)") == azure-cli ]]
  rpm_arch=$(rpm -q --qf '%{ARCH}' azure-cli)
  mkdir "$work/rpmdb"
  rpmkeys --dbpath "$work/rpmdb" --import "${AZURE_CLI_SIGNING_KEY:-/etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY}"
  stage_rpm "$previous" "$work/previous"
  stage_rpm "$target" "$work/target"
  rpm -U --test "$work/target/package.rpm"
else
  echo "Unsupported CLI package manager" >&2
  exit 1
fi
echo "$target" > "$state/pending"
failure=1106
audit 1102 Started
pending=1 failure=1104
install_package "$work/target"
failure=1107
if ! health "$target"; then failure=1107; exit 1; fi
pending=0 failure=1106
rm "$state/pending"
failure=1108
audit 1103 Upgraded
