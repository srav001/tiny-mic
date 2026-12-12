#!/bin/bash
# Use a dedicated local signing identity so permission grants survive rebuilds.
set -euo pipefail
cd "$(dirname "$0")/.."
NAME="TinyMic Dev"
KC="$HOME/Library/Keychains/tinymic-dev.keychain-db"
# Never put the signing password in version control or use the Mac login password.
PASS=${TINYMIC_KEYCHAIN_PASSWORD:-}
if [[ -z "$PASS" && -f .env.signing ]]; then PASS=$(<.env.signing); fi
if [[ -z "$PASS" ]]; then
    [[ -t 0 ]] || { echo "Set TINYMIC_KEYCHAIN_PASSWORD for noninteractive builds." >&2; exit 1; }
    read -rsp "Dedicated TinyMic Dev keychain password: " PASS
    echo
    [[ -n "$PASS" ]] || { echo "A signing password is required." >&2; exit 1; }
fi
if [ ! -f "$KC" ]; then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    cat > "$tmp/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/cert.cnf" -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
    openssl pkcs12 -export -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
        -name "$NAME" -passout pass:"$PASS" -out "$tmp/id.p12" 2>/dev/null
    security create-keychain -p "$PASS" "$KC"
    security set-keychain-settings "$KC"   # never auto-lock
    security unlock-keychain -p "$PASS" "$KC"
    security import "$tmp/id.p12" -k "$KC" -P "$PASS" -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASS" "$KC" >/dev/null
    echo "Created signing identity: $NAME"
fi
security unlock-keychain -p "$PASS" "$KC"
