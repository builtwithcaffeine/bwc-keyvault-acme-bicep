#!/usr/bin/env bash
# Run as an ordinary user. Only OpenSSL and the temporary filesystem are real.
set -euo pipefail
(( EUID != 0 )) || { echo "Run these offline tests without sudo" >&2; exit 1; }
export PATH=/usr/bin:/bin
for tool in jq openssl timeout flock; do command -v "$tool" >/dev/null; done
source_dir=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
listener=""
cleanup() {
  if [[ -n "$listener" ]]; then kill "$listener" 2>/dev/null || :; wait "$listener" 2>/dev/null || :; fi
  rm -rf -- "$work"
}
trap cleanup EXIT
cd "$work"
export work TMPDIR="$work/tmp" CERT_DIR="$work/certs" SSL_CERT_FILE="$work/ca.crt"
export KEY_VAULT_NAME=kv-test host=site.example.test version=0123456789abcdef0123456789abcdef
export TLS_ENDPOINT="127.0.0.1:$((20000 + RANDOM))"
mkdir bin tmp certs backups

# Redirect privileged locations in an isolated copy; never add a bypass to production.
sed -e '/^\[\[ [$]EUID -eq 0 \]\]/d' \
    -e 's/ -o root -g root//g' \
    -e "s|/var/log/keyvault-acme-update.log|$work/diagnostics|g" \
    -e "s|/run/keyvault-acme-update.lock|$work/lock|g" \
    -e "s|/etc/logrotate.d/keyvault-acme-update|$work/logrotate|g" \
    -e "s|/var/backups/keyvault-acme-update|$work/backups|g" \
    "$source_dir/Invoke-KeyVaultCertRenewal.sh" > renewal.sh

openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=TestCA \
  -keyout ca.key -out ca.crt 2>/dev/null
for name in old latest wrong; do
  dns=$host
  if [[ $name == wrong ]]; then dns=other.example.test; fi
  openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$dns" -keyout "$name.key" -out "$name.csr" 2>/dev/null
  printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$dns" > ext
  openssl x509 -req -in "$name.csr" -CA ca.crt -CAkey ca.key -days 5 -extfile ext -out "$name.crt" 2>/dev/null
  openssl x509 -in "$name.crt" -outform DER | base64 -w0 > "$name.cer"
  openssl pkcs12 -export -in "$name.crt" -inkey "$name.key" -passout pass: | base64 -w0 > "$name.pfx"
done

cat > bin/az <<'MOCK'
#!/bin/bash
echo "$*" >> calls
case "$*" in
  version*) echo 2.90.0 ;;
  'login --identity')
    if [[ $scenario == auth ]]; then echo 'private diagnostics' >&2; exit 1; fi ;;
  'keyvault certificate show'*)
    [[ $* == *'--query [[cer,sid]]'* ]] || exit 2
    case "$scenario" in
      network) echo 'Host not found' >&2; exit 1 ;;
      timeout) exit 124 ;;
      missing) echo '(CertificateNotFound)' >&2; exit 1 ;;
      badid) version=invalid ;;
    esac
    printf '%s\thttps://kv-test.vault.azure.net/secrets/site-example-test/%s\n' "$(cat "$fixture.cer")" "$version" ;;
  'keyvault secret show'*)
    [[ $* == *"--version $version "* ]] || exit 2
    cat "$secret.pfx"; echo ;;
  *) exit 2 ;;
esac
MOCK
cat > bin/logger <<'MOCK'
#!/bin/bash
echo "${!#}" >> events
MOCK
cat > bin/systemctl <<'MOCK'
#!/bin/bash
case "$1" in
  list-units) echo apache2.service ;;
  is-active)
    if [[ $scenario == stopped ]]; then echo inactive; exit 3; fi
    echo active ;;
  reload)
    echo "$2" >> reloads
    if [[ $scenario == concurrent ]]; then echo '# changed' >> site.conf; exit 1; fi
    if [[ $scenario == reload && $(wc -l < reloads) == 1 ]]; then exit 1; fi ;;
  *) exit 2 ;;
esac
MOCK
cat > bin/web <<'MOCK'
#!/bin/bash
case "$1" in
  -T) echo "# configuration file $work/site.conf:"; cat site.conf ;;
  -S) echo "*:443 $host ($work/site.conf:1)" ;;
  -t) if [[ $scenario == config ]] && grep -q "$CERT_DIR" site.conf; then exit 1; fi ;;
  *) exit 2 ;;
esac
MOCK
chmod 700 bin/*
ln -s web bin/nginx
# Only expose the tools used by the renewal workflow, never a real CLI or service manager.
for tool in bash install chmod flock mktemp timeout date tr cut cat awk sort realpath mv grep \
            openssl base64 shred rm sed cmp mkdir cp find head sleep wc; do
  ln -s "$(command -v "$tool")" "bin/$tool"
done

cat > original <<EOF
server {
    listen 443 ssl;
    server_name $host;
    ssl_certificate /old/fullchain.pem;
    ssl_certificate_key /old/privkey.pem;
}
EOF
cp original site.conf
export fixture=latest secret=latest
run() {
  local expected=$2 rc=0
  export scenario="$1"
  shift 2
  : > events; : > calls; : > reloads
  PATH="$work/bin" bash renewal.sh --syslog --verify-tls "$@" > output 2>&1 || rc=$?
  if ! jq -es --argjson id "$expected" --argjson rc "$rc" '
      (map(select(.EventId != 1003 and .EventId != 1004)) | length) == 1 and
      (last | .EventId == $id and .ExitCode == $rc and .DurationMs >= 0 and
       (.RunId | length) == 36 and ((.ExitCode != 0) == ($id == 1002 or $id == 1005)))' events >/dev/null ||
      [[ -n "$(ls -A tmp)" ]]; then
    cat output events >&2
    exit 1
  fi
  echo "Passed: $scenario"
}
summary() { tail -1 events | jq -e "$1" >/dev/null; }

run auth 1002
summary '.ErrorCategory == "AuthenticationFailed"'
! grep -q 'private diagnostics' events || exit 1
run network 1002
summary '.Warnings == 0 and .ErrorCategory == "KeyVaultAccessFailed"'
run timeout 1002
grep -q 'timed out after 60 seconds' output
run missing 1002
summary '.Warnings == 1'
run badid 1002
summary '.ErrorCategory == "CertificateValidationFailed"'
fixture=wrong run hostname 1002
grep -q 'does not cover' output
summary '.ErrorCategory == "CertificateValidationFailed"'
run preview 1000 --dry-run
summary '.DryRun and .Updated == 0 and .NeedsUpdate == 1'
[[ $(wc -l < events) == 1 && ! -d "$CERT_DIR/$host" && ! -s reloads ]]
! grep -q 'secret show' calls || exit 1
secret=old run mismatch 1002
summary '.ErrorCategory == "CertificateValidationFailed"'
grep -q 'does not match Key Vault' output
SSL_CERT_FILE="$work/old.crt" run untrusted 1002
grep -q 'Certificate validation failed' output
[[ ! -d "$CERT_DIR/$host" ]]
mkdir "$CERT_DIR/$host"
ln -s "$work/old.key" "$CERT_DIR/$host/privkey.pem"
run partial-install 1002
summary '.Rollback == "Completed" and .ErrorCategory == "InstallationFailed"'
[[ ! -e "$CERT_DIR/$host/fullchain.pem" && -L "$CERT_DIR/$host/privkey.pem" ]]
rm "$CERT_DIR/$host/privkey.pem"
run config 1002
summary '.Rollback == "Completed" and .Updated == 0'
cmp original site.conf
[[ ! -e "$CERT_DIR/$host/privkey.pem" && ! -e "$CERT_DIR/$host/fullchain.pem" && ! -s reloads ]]
cp old.crt "$CERT_DIR/$host/fullchain.pem"
cp old.key "$CERT_DIR/$host/privkey.pem"
run reload 1002
summary '.Rollback == "Completed" and .ErrorCategory == "ReloadFailed"'
[[ $(wc -l < reloads) == 2 ]]
cmp old.key "$CERT_DIR/$host/privkey.pem"
cmp old.crt "$CERT_DIR/$host/fullchain.pem"
[[ -z "$(find backups -name '*privkey.pem' -print -quit)" ]]

openssl s_server -accept "$TLS_ENDPOINT" -cert latest.crt -key latest.key -www >listener.log 2>&1 &
listener=$!
sleep 0.3
kill -0 "$listener"
run success 1000
summary '.Updated == 1 and .TlsVerified == 1 and .Rollback == "Not required"'
jq -es 'first | .EventId == 1004 and .Certificate.Hostname == "site.example.test"' events >/dev/null
[[ $(stat -c %a "$CERT_DIR/$host/privkey.pem") == 600 ]]
run unchanged 1001
summary '.Updated == 0 and .NeedsUpdate == 0 and .TlsVerified == 1'
[[ ! -s reloads ]]
! grep -q 'secret show' calls || exit 1
fixture=old secret=old run tls-mismatch 1002
summary '.Rollback == "Completed" and .ErrorCategory == "TlsVerificationFailed" and .Updated == 0'
cmp latest.crt "$CERT_DIR/$host/fullchain.pem"
[[ $(wc -l < reloads) == 2 ]]
rm bin/nginx
ln -s web bin/apachectl
printf 'ServerName %s\nSSLCertificateFile /old/cert\nSSLCertificateKeyFile /old/key\n' "$host" > site.conf
run apache 1001
grep -Fxq apache2.service reloads
summary '.TlsVerified == 1'
fixture=old secret=old run stopped 1001
summary '.Outcome == "Pending activation" and .Pending == 1 and .Updated == 0'
[[ ! -s reloads ]]
echo 'SSLCertificateFile /old/cert' >> site.conf
run concurrent 1005
summary '.Rollback == "Incomplete" and .ErrorCategory == "RollbackIncomplete"'
grep -qx '# changed' site.conf
