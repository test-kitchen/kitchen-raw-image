#!/usr/bin/env bash
set -euo pipefail

destination=$(realpath "$1")
root=$(mktemp -d)
container=$(docker create ubuntu@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391)
trap 'docker rm "$container" >/dev/null; sudo rm -rf "$root"' EXIT

docker export "$container" | sudo tar -xf - -C "$root"
sudo mkdir -p "$root"/{boot,opt,run,dev,proc,sys}
truncate -s 384M "$destination/fixture.img"
printf 'label: gpt\nstart=2048, size=782336, type=linux\n' | sfdisk "$destination/fixture.img"
sudo mkfs.ext4 -q -F -d "$root" -E offset=1048576 "$destination/fixture.img" 97792
truncate -s 32M "$destination/unsupported.img"
