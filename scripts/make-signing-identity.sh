#!/bin/bash
# Creates a self-signed identity for signing the app, in a keychain file of its own.
#
#   scripts/make-signing-identity.sh <folder> [name]
#
# Why: macOS ties the permissions of an app (microphone, accessibility, input monitoring) to its
# signature. An unsigned or ad-hoc signed app is a new app after every build, and the user has
# to grant everything again. Signed with the same identity, every build is the same app.
#
# The identity lives in <folder>/signing.keychain-db and nowhere else: the login keychain and
# the keychain search list are not touched. Keep the folder private and keep a copy of it:
# whoever has it can sign an app that macOS takes for this one, and without it the next build
# is a new app again.
set -euo pipefail
FOLDER="${1:?folder for the identity}"
NAME="${2:-LocDict Development}"
KEYCHAIN="$FOLDER/signing.keychain-db"

if [ -e "$KEYCHAIN" ]; then
  echo "An identity already exists in $FOLDER. Nothing changed."
  exit 0
fi
mkdir -p "$FOLDER"
chmod 700 "$FOLDER"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASSWORD="$(/usr/bin/openssl rand -hex 24)"
TRANSFER="$(/usr/bin/openssl rand -hex 24)"
( umask 077; printf '%s\n' "$PASSWORD" > "$FOLDER/keychain-password" )

# The system's own openssl: its PKCS#12 files are the kind `security import` reads.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$NAME" \
  -addext "basicConstraints=critical,CA:false" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" \
  -keyout "$WORK/key.pem" -out "$WORK/certificate.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/certificate.pem" \
  -name "$NAME" -out "$WORK/identity.p12" -passout "pass:$TRANSFER"

security create-keychain -p "$PASSWORD" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"   # no automatic lock
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$TRANSFER" -T /usr/bin/codesign >/dev/null
# Lets codesign use the key without a dialog.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null

cp "$WORK/certificate.pem" "$FOLDER/certificate.pem"
echo "Identity \"$NAME\" created in $FOLDER"
