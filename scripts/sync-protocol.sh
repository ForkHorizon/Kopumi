#!/bin/sh
# The only way to copy protocol/ (canonical here) to the Android app and the relay. Rehashes first.
set -eu
cd "$(dirname "$0")/.."
node protocol/check-hash.mjs --write
for repo in ../KopumiAndroind ../KopumiWeb; do
  rsync -a --delete --exclude '.*' protocol/ "$repo/protocol/"
  echo "copied protocol/ to $repo"
done
