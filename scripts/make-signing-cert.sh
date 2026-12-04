#!/bin/bash
# Creates a self-signed code-signing certificate in your login keychain.
#
# Why: macOS ties privacy permissions (Full Disk Access) to an app's code signature. An ad-hoc
# signature changes with every build, so every rebuild loses the permission. Builds signed with
# this certificate keep the same identity ("certificate root = <this cert>"), so the permission
# survives rebuilds. scripts/bundle.sh picks the certificate up automatically.
#
# The certificate is only for signing your own local builds; it is not trusted for anything else.
# Remove it any time in Keychain Access (login keychain → My Certificates).
set -euo pipefail

NAME="${1:-Hoardscope Local Code Signing}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

# Exact name match (find-certificate -c would also match longer names that contain this one).
EXISTING="$( (security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null || true) | grep -F "\"$NAME\"" | awk 'NR == 1 {print $2}')"
if [ -n "$EXISTING" ]; then
  echo "Already there: $NAME"
  echo "SHA-1: $EXISTING"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

# The system LibreSSL writes PKCS#12 files the macOS keychain can import (OpenSSL 3 needs -legacy).
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASSWORD="$(/usr/bin/openssl rand -hex 16)"  # only protects the file during the import below
/usr/bin/openssl pkcs12 -export -name "$NAME" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -out "$TMP/identity.p12" -passout "pass:$PASSWORD"

# -T: let codesign use the private key.
security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$PASSWORD" -T /usr/bin/codesign >/dev/null

echo "Created: $NAME"
security find-certificate -c "$NAME" -Z "$KEYCHAIN" | awk '/SHA-1/ {print "SHA-1: " $3}'
