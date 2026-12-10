#!/bin/bash
# Builds MyrMyr Host (the Windows app) on this Mac. Needs the .NET SDK (~/.dotnet).
# Each version goes in its own folder, so older builds are never overwritten.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="0.2.2"
OUT="dist/MyrMyrHost-$VERSION"
DOTNET="${DOTNET:-$HOME/.dotnet/dotnet}"

if [ -e "$OUT" ]; then
  echo "$OUT already exists. Bump VERSION in build-host.sh so it isn't overwritten."
  exit 1
fi

echo "Building MyrMyr Host $VERSION…"
# Compile outside the project folder: Google Drive sync mangles build folders.
ARTIFACTS="$HOME/Library/Caches/MyrMyr/dotnet"
DOTNET_CLI_TELEMETRY_OPTOUT=1 "$DOTNET" publish MyrMyrHost/MyrMyrHost.csproj -c Release \
  -p:Version="$VERSION" --artifacts-path "$ARTIFACTS" -o "$OUT" -nologo
rm -f "$OUT"/*.pdb
echo
echo "Built $OUT/MyrMyrHost.exe"
