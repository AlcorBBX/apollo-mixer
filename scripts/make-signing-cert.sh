#!/bin/sh
# Creates a self-signed code-signing certificate once and puts it into the login keychain.
# After that scripts/bundle.sh signs the app with it, and the designated requirement doesn't change
# between builds: macOS remembers the microphone permission and doesn't ask again after a rebuild.
#
# Usage: scripts/make-signing-cert.sh
#   SIGNING_IDENTITY — certificate name ("Apollo Mixer Local Signing" by default)
#   KEYCHAIN         — keychain (the login keychain by default)
#
# The certificate lives on this machine only. There is no need to recreate it: a new certificate is a new
# signing requirement, and macOS will ask about the microphone once more.
set -eu
NAME="${SIGNING_IDENTITY:-Apollo Mixer Local Signing}"
KEYCHAIN="${KEYCHAIN:-$(security default-keychain -d user | tr -d ' "')}"
OPENSSL=/usr/bin/openssl   # system LibreSSL: its PKCS#12 is read by security import without complaints

# Since macOS 10.12 the -T list of `security import` is not enough: without codesign in the key's
# partition list every codesign call shows a password prompt. Setting it needs the keychain password once.
allow_codesign() {
    echo "Allowing codesign to use the key without prompts (enter the login keychain password)…"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -l "$NAME" "$KEYCHAIN" >/dev/null
}

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "Certificate “${NAME}” is already in $KEYCHAIN — only refreshing the key access."
    allow_codesign
    security find-identity -p codesigning "$KEYCHAIN" | grep "$NAME" || true
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<CNF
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
subjectKeyIdentifier = hash
CNF

echo "Creating the key and the certificate “${NAME}” (RSA 2048, 20 years)…"
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 7300 -sha256 \
    -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASS="$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)"
"$OPENSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
    -passout "pass:$PASS" -out "$TMP/identity.p12"

echo "Importing into ${KEYCHAIN} (codesign will get access to the key without prompts)…"
security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$PASS" -f pkcs12 \
    -T /usr/bin/codesign -T /usr/bin/security
allow_codesign

# The system doesn't need to trust the certificate: codesign signs with untrusted ones too, and TCC checks
# the signing requirement (the leaf certificate hash), not the trust chain.
echo "Done. Verification:"
security find-identity -p codesigning "$KEYCHAIN" | grep "$NAME" || true
cat <<'TXT'

The line above may end with CSSMERR_TP_NOT_TRUSTED — that's normal for a self-signed certificate.
If a build still asks for access to the key, run this script again: it refreshes the key access.
Now build the app: scripts/bundle.sh release
TXT
