#!/usr/bin/env bash
# Create the local cosign key pair that stands in for CI's signing identity.
# The key lives in keys/, which is git-ignored. Never commit it.
source "$(dirname "$0")/lib.sh"
require cosign

if [[ -f $COSIGN_KEY && -f $COSIGN_PUB ]]; then
  say "Key pair already exists: $COSIGN_PUB"
  exit 0
fi

mkdir -p "$KEY_DIR"
say "Generating a cosign key pair in $KEY_DIR"
( cd "$KEY_DIR" && cosign generate-key-pair >/dev/null )
chmod 600 "$COSIGN_KEY"
note "private: $COSIGN_KEY (git-ignored)"
note "public:  $COSIGN_PUB"
