#!/usr/bin/env bash
# GridKeeper for Linux - installer
#
#   ./install.sh <gridkeeper-linux-pack.tar.gz> [install-dir]
#
# or straight from GitHub:
#   curl -fsSL https://raw.githubusercontent.com/T3R4Bit/gridkeeper/main/linux/install.sh | bash -s -- <pack.tar.gz>
#
# The pack is made on Windows by GridKeeper (Track, cars & settings > Export Linux pack).
# It holds the Linux acServer that ships with Assetto Corsa plus your cars'/tracks' server
# data. Running this again with a new pack updates the content and keeps your settings.
set -euo pipefail

REPO="T3R4Bit/gridkeeper"
BRANCH="main"
RAW="https://raw.githubusercontent.com/$REPO/$BRANCH/linux"

PACK_FILE="${1:-}"
DIR="${2:-$HOME/gridkeeper}"

say()  { printf '%s\n' "$*"; }
ok()   { printf '\033[32m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*"; }
fail() { printf '\033[31merror: %s\033[0m\n' "$*" >&2; exit 1; }

say ""
say "  GridKeeper - Assetto Corsa server for Linux"
say "  ==========================================="
say ""

[ -n "$PACK_FILE" ] || fail "usage: install.sh <gridkeeper-linux-pack.tar.gz> [install-dir]
  Make the pack on Windows: GridKeeper > Track, cars & settings > Export Linux pack"
[ -f "$PACK_FILE" ] || fail "pack not found: $PACK_FILE"
command -v python3 >/dev/null || fail "python3 is required (e.g. sudo apt install python3)"
command -v tar >/dev/null || fail "tar is required"
[ "$(uname -m)" = "x86_64" ] || warn "acServer is a 64-bit x86 program; this machine is $(uname -m) and may not run it."

mkdir -p "$DIR"
DIR="$(cd "$DIR" && pwd)"

# ---- app files: from this checkout if we're in one, otherwise from GitHub
SRC_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/gridkeeper.py" ]; then
  SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
for f in gridkeeper.py plugin.py; do
  if [ -n "$SRC_DIR" ]; then
    cp "$SRC_DIR/$f" "$DIR/$f"
  else
    command -v curl >/dev/null || fail "curl is required to download GridKeeper"
    curl -fsSL "$RAW/$f" -o "$DIR/$f"
  fi
  chmod +x "$DIR/$f"
done
ok "GridKeeper installed to $DIR"

# ---- unpack the content pack
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
say "Unpacking $(basename "$PACK_FILE") ..."
tar -xzf "$PACK_FILE" -C "$TMP"
P="$TMP/gridkeeper-pack"
[ -f "$P/index.json" ] && [ -f "$P/server/acServer" ] || fail "that doesn't look like a GridKeeper Linux pack"

rm -rf "$DIR/pack"
mkdir -p "$DIR/pack" "$DIR/server/cfg" "$DIR/server/logs/session" "$DIR/server/logs/error" "$DIR/server/results"
cp -r "$P/content" "$DIR/pack/"
cp "$P/index.json" "$DIR/pack/"
cp "$P/server/acServer" "$DIR/server/acServer"
chmod +x "$DIR/server/acServer"
rm -rf "$DIR/server/system"
cp -r "$P/server/system" "$DIR/server/"
[ -f "$DIR/server/blacklist.txt" ] || : > "$DIR/server/blacklist.txt"
if [ -f "$DIR/settings.json" ]; then
  ok "Kept your existing settings.json"
else
  cp "$P/settings.json" "$DIR/settings.json"
  ok "Settings copied from Windows (track, cars, admins, incident limit...)"
fi
ok "Pack installed: $(python3 -c "import json;d=json.load(open('$DIR/pack/index.json'));print(len(d['tracks']),'track layouts,',len(d['cars']),'cars')")"

# ---- `gridkeeper` command
mkdir -p "$HOME/.local/bin"
ln -sf "$DIR/gridkeeper.py" "$HOME/.local/bin/gridkeeper"
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ok "Command installed: gridkeeper" ;;
  *) warn "Add ~/.local/bin to your PATH to use 'gridkeeper' (or run $DIR/gridkeeper.py)" ;;
esac

# ---- systemd user service (optional, for running in the background / at boot)
if command -v systemctl >/dev/null && systemctl --user show-environment >/dev/null 2>&1; then
  mkdir -p "$HOME/.config/systemd/user"
  cat > "$HOME/.config/systemd/user/gridkeeper.service" <<EOF
[Unit]
Description=GridKeeper - Assetto Corsa server
After=network-online.target

[Service]
ExecStart=$(command -v python3) $DIR/gridkeeper.py run
WorkingDirectory=$DIR
Restart=on-failure

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  ok "systemd service added (not enabled). To run it in the background and at boot:"
  say "     systemctl --user enable --now gridkeeper"
  say "     sudo loginctl enable-linger $USER"
fi

# ---- Tailscale + firewall hints
say ""
if command -v tailscale >/dev/null; then
  IP="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
  if [ -n "$IP" ]; then ok "Tailscale connected: friends will join at $IP:8081"; else warn "Tailscale is installed but not up: sudo tailscale up"; fi
else
  warn "Tailscale is not installed. Friends connect through it:"
  say  "     curl -fsSL https://tailscale.com/install.sh | sh && sudo tailscale up"
fi
if command -v ufw >/dev/null && sudo -n ufw status 2>/dev/null | grep -q "Status: active"; then
  warn "ufw is active. Allow the server on the Tailscale interface only:"
  say  "     sudo ufw allow in on tailscale0 to any port 9600 && sudo ufw allow in on tailscale0 to any port 8081 proto tcp"
fi

say ""
ok "Done. Try:"
say "     gridkeeper start        gridkeeper status       gridkeeper invite"
say "     gridkeeper tracks drift gridkeeper set track <id> [layout]   gridkeeper help"
