#!/bin/bash
#
# setup.sh — configure the cliamp ListenBrainz plugin.
#
# ListenBrainz has no OAuth dance and no API key/secret: you authenticate with
# a single personal API token from your ListenBrainz settings page. This
# script walks you through grabbing it and writes it to cliamp's config.
#
# Requirements: bash, sed. No curl, no jq.
#
# Run it from anywhere:
#   ./setup.sh

set -e

CONFIG_FILE="$HOME/.config/cliamp/config.toml"
SECTION="[plugins.listenbrainz]"
# Regex-escaped section header for grep/sed (brackets are regex metacharacters).
SECTION_RE='\[plugins\.listenbrainz\]'
TOKEN_URL="https://listenbrainz.org/settings/"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

print_header() {
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}  ListenBrainz Setup for cliamp${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo ""
}

print_success() { echo -e "${GREEN}✓ $1${NC}"; }
print_error()   { echo -e "${RED}✗ $1${NC}"; }
print_info()    { echo -e "${BLUE}ℹ $1${NC}"; }
print_step()    { echo -e "${YELLOW}$1${NC}"; }

# Open a URL in the user's browser.
open_browser() {
    local url="$1"
    if command -v xdg-open > /dev/null; then
        xdg-open "$url" > /dev/null 2>&1 &
    elif command -v open > /dev/null; then
        open "$url"
    elif command -v start > /dev/null; then
        start "$url"
    else
        print_info "Please open this URL in your browser: $url"
    fi
}

# Portable in-place sed (GNU vs BSD/macOS).
sed_inplace() {
    if sed --version > /dev/null 2>&1; then
        sed -i "$@"
    else
        sed -i '' "$@"
    fi
}

# Make sure the config file and plugin section exist.
ensure_section() {
    mkdir -p "$(dirname "$CONFIG_FILE")"
    if [[ ! -f "$CONFIG_FILE" ]]; then
        print_step "Creating $CONFIG_FILE ..."
        touch "$CONFIG_FILE"
    fi
    if ! grep -Eq "^$SECTION_RE" "$CONFIG_FILE"; then
        print_step "Adding $SECTION to config..."
        {
            echo ""
            echo "$SECTION"
        } >> "$CONFIG_FILE"
    fi
}

# Update (or insert after the section header) a key = "value" line.
update_config() {
    local key="$1"
    local value="$2"
    value="${value//\"/\\\"}"   # escape embedded quotes

    if grep -q "^$key = " "$CONFIG_FILE"; then
        sed_inplace "s/^$key = .*/$key = \"$value\"/" "$CONFIG_FILE"
    else
        sed_inplace "/^$SECTION_RE/a $key = \"$value\"" "$CONFIG_FILE"
    fi
}

# Ensure the top-level [plugins] section allows curl, which the plugin uses
# via cliamp.exec for all HTTP. Defaults are yt-dlp/ffmpeg; we merge curl in.
ensure_allowed_binaries() {
    if ! grep -q "^\[plugins\]" "$CONFIG_FILE"; then
        {
            echo ""
            echo "[plugins]"
        } >> "$CONFIG_FILE"
    fi
    local cur
    cur=$(sed -n 's/^allowed_binaries = "\(.*\)"/\1/p' "$CONFIG_FILE" | tail -1)
    if [[ -z "$cur" ]]; then
        sed_inplace "/^\[plugins\]/a allowed_binaries = \"curl\"" "$CONFIG_FILE"
        print_success "curl added to [plugins] allowed_binaries"
    elif [[ "$cur" != *"curl"* ]]; then
        sed_inplace "s/^allowed_binaries = \"\(.*\)\"/allowed_binaries = \"\1, curl\"/" "$CONFIG_FILE"
        print_success "curl merged into [plugins] allowed_binaries"
    else
        print_success "curl already allowed"
    fi
}

print_header

# Step 1: API token
print_step "Step 1: Your ListenBrainz API token"
print_info "Opening your ListenBrainz settings page..."
open_browser "$TOKEN_URL"
echo ""
print_info "Log in, scroll to 'API Token' and copy it."
echo ""
read -r -p "Paste your API token: " token
if [[ -z "$token" ]]; then
    print_error "Token cannot be empty"
    exit 1
fi
print_success "Token received"
echo ""

# Step 2: Username (optional, enables stats + pinning)
print_step "Step 2: Your ListenBrainz username (optional)"
print_info "Find it in your profile URL: https://listenbrainz.org/user/<username>"
print_info "Leave empty to skip — scrobbling still works."
echo ""
read -r -p "ListenBrainz username [optional]: " username
echo ""

# Step 3: Save
print_step "Step 3: Saving to config..."
ensure_section
update_config "token" "$token"
if [[ -n "$username" ]]; then
    update_config "username" "$username"
fi
print_success "Credentials saved to $CONFIG_FILE"
echo ""

# Step 4: Allow curl for cliamp.exec (the plugin runs its HTTP through curl
# subprocesses so a slow ListenBrainz can never stall playback).
ensure_allowed_binaries

# Summary
print_header
echo -e "${GREEN}Setup Complete!${NC}"
echo ""
echo "  Config file:  $CONFIG_FILE"
echo "  Token:        ${token:0:8}..."
[[ -n "$username" ]] && echo "  Username:     $username"
echo ""
print_info "Restart cliamp to start scrobbling!"
print_info "Verify the token from a running cliamp:"
echo "    cliamp plugins call listenbrainz test"
echo ""
