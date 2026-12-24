#!/usr/bin/env bash
# No network, credentials, root access or real package tools.
set -euo pipefail
(( EUID != 0 )) || { echo 'Run without sudo' >&2; exit 1; }
export PATH=/usr/bin:/bin
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
sed -e '/^\[\[ [$]EUID -eq 0 \]\]/d' \
    -e "s|^state=.*|state=$work/state|" -e "s|^lock=.*|lock=$work/lock|" \
    -e 's|^  \. /etc/os-release|  VERSION_CODENAME=fixture|' \
    "$(dirname "$0")/../Invoke-AzureCliMaintenance.sh" > "$work/run"
cd "$work"
mkdir bin
export root="$work" KEY_VAULT_NAME=kv-test AZURE_CLI_PROBE_CERTIFICATE=probe
export AZURE_CLI_SIGNING_KEY="$work/key"
touch key
for name in bash timeout jq cat mv mkdir rm install flock mktemp tail sort awk grep; do
  ln -s "$(command -v "$name")" "bin/$name"
done
cat > fake <<'EOF'
#!/bin/bash
set -eu
v=$(<"$root/version")
case "${0##*/}" in
  logger) echo "${!#}" >> "$root/events" ;;
  az)
    case "$1" in
      version) [[ $mode != broken ]] && echo "$v" ;;
      login)
        if [[ $mode == auth || ( $mode == recover && $v == 2.91.0 ) ]]; then exit 1; fi ;;
      keyvault) [[ $mode != vault && $* == *"certificate show --vault-name kv-test --name probe"* ]] && echo cert-id ;;
      *) exit 1 ;;
    esac ;;
  curl)
    if [[ $mode == outage ]]; then exit 1; fi
    echo '{"tag_name":"azure-cli-2.91.0","draft":false,"prerelease":false}' ;;
  dpkg-query)
    if [[ $1 == -S ]]; then echo "azure-cli: $root/bin/az"; else echo "$v-1~fixture"; fi ;;
  apt-mark) : ;;
  apt-cache) echo 'azure-cli | 2.91.0-1~fixture | repo' ;;
  apt-get)
    [[ $* == *"signed"* || $* == *"azure.list"* ]] || exit 2
    if [[ $* == *" download "* ]]; then
      if [[ $mode == no-rollback && ${!#} == *2.90.0* ]]; then exit 1; fi
      echo "${!#}" > fixture.deb
    fi ;;
  dpkg-deb)
    if [[ $mode == integrity ]]; then echo 'wrong-package'
    elif [[ $3 == Package ]]; then echo azure-cli
    else data=$(<"$2"); echo "${data#*=}"; fi ;;
  dnf|zypper)
    if [[ $1 == download ]]; then dest=$3; else dest=$3/cache; mkdir "$dest"; fi
    if [[ ${!#} == *2.90.0* ]]; then build=2.90.0; else build=2.91.0; fi
    echo "azure-cli-$build-1.x86_64" > "$dest/fixture.rpm" ;;
  rpmkeys)
    [[ $1 == --dbpath ]] || exit 1
    if [[ $3 == --checksig && $mode != unsigned ]]; then echo 'RSA Signature, key ID fixture: OK'; fi ;;
  rpm|dpkg)
    case "$1" in
      -qf) echo azure-cli; exit ;;
      -q)
        if [[ $3 == '%{ARCH}' ]]; then echo x86_64; else echo "azure-cli-$v-1.x86_64"; fi
        exit ;;
      -qp) cat "$4"; exit ;;
      --no-act) exit 0 ;;
      -U) if [[ $2 == --test ]]; then exit 0; fi ;;
    esac
    echo "${!#}" >> "$root/changes"
    if [[ ${!#} == */previous/* ]]; then
      [[ $mode != unrecovered ]] || exit 1
      echo 2.90.0 > "$root/version"
    else
      echo 2.91.0 > "$root/version"
      if [[ $mode == unrecovered ]]; then exit 1; fi
    fi ;;
  *) exit 2 ;;
esac
EOF
chmod 700 fake
for name in az logger curl dpkg-query apt-mark apt-cache apt-get dpkg-deb dpkg; do ln -s ../fake "bin/$name"; done

check() {
  local rc=0
  export mode=$1
  : > changes
  : > events
  PATH="$work/bin" bash run > output 2>&1 || rc=$?
  if ! jq -es --argjson id "$2" 'last.EventId == $id and (map(.RunId) | unique | length == 1)' events >/dev/null ||
     [[ $(wc -l < changes) != "$3" || ($2 == 110[03] && $rc != 0) || ($2 != 110[03] && $rc == 0) ]]; then
    cat output >&2
    exit 1
  fi
  echo "Passed: $mode"
}
echo 2.90.0 > version
check auth 1201 0
check vault 1202 0
check broken 1106 0
check outage 1108 0
check no-rollback 1108 0
check integrity 1109 0
check success 1103 1
jq -es 'last | .InstalledVersion == "2.91.0" and .AuthenticationVerified and .KeyVaultAccessVerified' events >/dev/null
check current 1100 0
echo 2.90.0 > version
check recover 1105 2
jq -es 'last | .Rollback == "Completed" and .InstalledVersion == "2.90.0"' events >/dev/null
check quarantined 1108 0
rm state/failed
check unrecovered 1106 2
check interrupted 1106 0
rm state/pending bin/apt-get
echo 2.90.0 > version
for name in rpm rpmkeys dnf; do ln -s ../fake "bin/$name"; done
check unsigned 1109 0
check dnf 1103 1
rm bin/dnf
ln -s ../fake bin/zypper
echo 2.90.0 > version
check recover 1105 2
