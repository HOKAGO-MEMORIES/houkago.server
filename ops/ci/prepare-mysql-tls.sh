#!/usr/bin/env bash
# Issue one isolated MySQL server identity and a public-only JDBC trust store.
# Usage: prepare-mysql-tls.sh NEW_DIRECTORY [local JRE image ID]
set -euo pipefail
umask 077
dest=${1:?supply a new directory outside the checkout}
jre=${2:-}
[[ "$dest" = /* ]] || { echo "Expected an absolute path" >&2; exit 1; }
mkdir -m 0700 -- "$dest"
mkdir -m 0755 -- "$dest/server"

# Discard both signing keys after issuing this leaf. Rotate the whole bundle together.
scratch=${TMPDIR:-/tmp}
if [[ -d /dev/shm && -w /dev/shm ]]; then scratch=/dev/shm; fi
work=$(mktemp -d "$scratch/houkago-mysql-ca.XXXXXXXX")
trap 'rm -f -- "$work/ca-key.pem" "$work/issuer-key.pem" "$work/issuer.csr" "$work/issuer.ext" "$work/issuer.pem" "$work/server.csr" "$work/leaf.ext"; rmdir -- "$work"' EXIT
cd "$dest/server"
openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
    -subj '/CN=Houkago MySQL Root' -addext 'basicConstraints=critical,CA:TRUE,pathlen:1' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign' -keyout "$work/ca-key.pem" -out ca.pem
openssl req -new -newkey rsa:3072 -nodes -sha256 -subj '/CN=Houkago MySQL Issuer' \
    -keyout "$work/issuer-key.pem" -out "$work/issuer.csr"
cat > "$work/issuer.ext" <<'EXT'
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
EXT
openssl x509 -req -sha256 -days 1825 -in "$work/issuer.csr" \
    -CA ca.pem -CAkey "$work/ca-key.pem" -set_serial "0x$(openssl rand -hex 16)" \
    -extfile "$work/issuer.ext" -out "$work/issuer.pem"
openssl req -new -newkey rsa:3072 -nodes -sha256 -subj '/CN=mysql' \
    -keyout server-key.pem -out "$work/server.csr"
cat > "$work/leaf.ext" <<'EXT'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:mysql,IP:127.0.0.1
EXT
openssl x509 -req -sha256 -days 1095 -in "$work/server.csr" \
    -CA "$work/issuer.pem" -CAkey "$work/issuer-key.pem" -set_serial "0x$(openssl rand -hex 16)" \
    -extfile "$work/leaf.ext" -out server-cert.pem
# Send the leaf and issuer to clients. MySQL also needs the complete CA
# chain for its own startup verification. Clients trust only the root.
cat "$work/issuer.pem" >> server-cert.pem
cat "$work/issuer.pem" ca.pem > chain.pem
openssl verify -CAfile ca.pem -untrusted "$work/issuer.pem" -purpose sslserver -verify_hostname mysql server-cert.pem
openssl verify -CAfile ca.pem -untrusted "$work/issuer.pem" -purpose sslserver -verify_ip 127.0.0.1 server-cert.pem
chmod 0444 ca.pem chain.pem server-cert.pem
chmod 0400 server-key.pem

# The PKCS#12 holds a single public certificate. No password or private key is
# required at runtime. Only the public CA is piped into the optional Java image.
import_ca='
    keytool -J-Dkeystore.pkcs12.certProtectionAlgorithm=NONE \
        -J-Dkeystore.pkcs12.macAlgorithm=NONE -importcert -noprompt \
        -alias mysql-ca -storetype PKCS12 -storepass public-only -keystore "$1"
'
if [[ -n "$jre" ]]; then
    [[ "$jre" =~ ^sha256:[0-9a-f]{64}$ ]] || exit 1
    docker run --rm -i --network none --pull never --read-only --tmpfs /tmp \
        --entrypoint /bin/sh "$jre" -ec "$import_ca"'cat "$1"' sh /tmp/ca.p12 \
        < ca.pem > "$dest/client.p12"
else
    /bin/sh -ec "$import_ca" sh "$dest/client.p12" < ca.pem
fi
test -s "$dest/client.p12"
chmod 0444 "$dest/client.p12"
if [[ $EUID -eq 0 ]]; then
    # This UID must match both the MySQL image and the PID tmpfs in Compose.
    chown 999:999 server-key.pem
fi
