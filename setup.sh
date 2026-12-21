#!/usr/bin/env bash
# setup.sh — first-time dev setup for NOOP on macOS
# Requires: Xcode already installed (xcodebuild must be on PATH).
# Run once after cloning; re-running is safe.
set -euo pipefail

# --- 1. XcodeGen ---------------------------------------------------------------
if ! command -v xcodegen &>/dev/null; then
    if ! command -v brew &>/dev/null; then
        echo "error: Homebrew not found. Install it from https://brew.sh then re-run." >&2
        exit 1
    fi
    echo "Installing XcodeGen via Homebrew…"
    brew install xcodegen
else
    echo "XcodeGen already installed: $(xcodegen version 2>/dev/null || true)"
fi

# --- 2. GarminSecrets.xcconfig -------------------------------------------------
SECRETS="Strand/Garmin/GarminSecrets.xcconfig"
EXAMPLE="Strand/Garmin/GarminSecrets.example.xcconfig"
if [ ! -f "$SECRETS" ]; then
    echo "Creating $SECRETS from example (Garmin API lane enabled; no key stored here)…"
    cp "$EXAMPLE" "$SECRETS"
else
    echo "GarminSecrets.xcconfig already present, leaving it untouched."
fi

# --- 3. Generate Xcode project -------------------------------------------------
echo "Generating Strand.xcodeproj from project.yml…"
xcodegen generate

echo ""
echo "Done. Open Strand.xcodeproj in Xcode and build the 'Strand' scheme."
echo "To add your Garmin API key: open the app → Data Sources → Garmin → paste key."
