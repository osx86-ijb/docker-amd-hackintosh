#!/bin/bash
# =============================================================================
#  docker-on-amd-hackintosh — install.sh
#  by osx86-ijb (GitHub) / youarethecarbontheywanttoreduce (Codeberg)
#
#  Installs Docker on an AMD Hackintosh via QEMU + Colima, bypassing
#  Apple's Hypervisor.framework entirely using TCG software emulation.
# =============================================================================

set -e

BOLD="\033[1m"
GREEN="\033[0;32m"
YELLOW="\033[0;33m"
RED="\033[0;31m"
CYAN="\033[0;36m"
RESET="\033[0m"

COLIMA_LIMA_HOME="$HOME/.colima/_lima"
QEMU_WRAPPER="$HOME/bin/qemu-system-x86_64"
REAL_QEMU="/usr/local/bin/qemu-system-x86_64"
FIRMWARE_SRC="/usr/local/share/qemu/edk2-x86_64-code.fd"
FIRMWARE_DST="$HOME/.local/share/qemu/edk2-x86_64-code.fd"
DOCKER_SOCK="$HOME/.colima/default/docker.sock"
SSH_CONFIG="$HOME/.colima/_lima/colima/ssh.config"
ENTITLEMENTS="/tmp/hypervisor.entitlements"
WRAPPER_SRC="/tmp/qemu_wrapper.c"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/com.docker.sock-forward.plist"
COLIMA_YAML="$HOME/.colima/default/colima.yaml"

CPU_COUNT=4
MEMORY_GB=8
DISK_GB=60

print_step() { echo -e "\n${CYAN}${BOLD}==> $1${RESET}"; }
print_ok()   { echo -e "${GREEN}✔ $1${RESET}"; }
print_warn() { echo -e "${YELLOW}⚠ $1${RESET}"; }
print_err()  { echo -e "${RED}✘ $1${RESET}"; }

# =============================================================================
print_step "Checking prerequisites"
# =============================================================================

if ! command -v brew &>/dev/null; then
    print_err "Homebrew not found. Install it first: https://brew.sh"
    exit 1
fi
print_ok "Homebrew found"

if ! command -v gcc &>/dev/null; then
    print_err "gcc not found. Install Xcode Command Line Tools: xcode-select --install"
    exit 1
fi
print_ok "gcc found"

# =============================================================================
print_step "Installing qemu, colima, docker, docker-compose, docker-credential-helper"
# =============================================================================

brew install qemu colima docker docker-compose docker-credential-helper 2>&1 || true
print_ok "Brew packages installed"

# =============================================================================
print_step "Configuring docker-compose plugin"
# =============================================================================

mkdir -p "$HOME/.docker"
if [ ! -f "$HOME/.docker/config.json" ]; then
    cat > "$HOME/.docker/config.json" << 'EOF'
{
  "cliPluginsExtraDirs": [
    "/usr/local/lib/docker/cli-plugins"
  ]
}
EOF
else
    # Merge if already exists
    tmp=$(mktemp)
    python3 -c "
import json, sys
with open('$HOME/.docker/config.json') as f:
    cfg = json.load(f)
cfg.setdefault('cliPluginsExtraDirs', [])
if '/usr/local/lib/docker/cli-plugins' not in cfg['cliPluginsExtraDirs']:
    cfg['cliPluginsExtraDirs'].append('/usr/local/lib/docker/cli-plugins')
print(json.dumps(cfg, indent=2))
" > "$tmp" && mv "$tmp" "$HOME/.docker/config.json"
fi
print_ok "Docker config written"

# =============================================================================
print_step "Building QEMU wrapper (intercepts HVF → TCG)"
# =============================================================================
# Lima hardcodes -machine q35,accel=hvf which crashes on AMD Hackintosh.
# This C wrapper intercepts the QEMU launch, strips the HVF accel flag,
# and injects -accel tcg,thread=multi instead — pure software emulation.

mkdir -p "$HOME/bin"

cat > "$WRAPPER_SRC" << 'CSRC'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char *argv[]) {
    char **newargs = malloc(sizeof(char*) * (argc + 4));
    int j = 0;
    for (int i = 0; i < argc; i++) {
        if (strcmp(argv[i], "q35,accel=hvf") == 0) {
            newargs[j++] = "q35";
        } else {
            newargs[j++] = argv[i];
        }
        if (i > 0 && strcmp(argv[i-1], "-machine") == 0
                  && strcmp(argv[i], "q35,accel=hvf") == 0) {
            newargs[j++] = "-accel";
            newargs[j++] = "tcg,thread=multi";
        }
    }
    newargs[j] = NULL;
    newargs[0] = "/usr/local/bin/qemu-system-x86_64";
    execv("/usr/local/bin/qemu-system-x86_64", newargs);
    return 1;
}
CSRC

gcc -o "$QEMU_WRAPPER" "$WRAPPER_SRC"
print_ok "QEMU wrapper compiled at $QEMU_WRAPPER"

# =============================================================================
print_step "Signing QEMU wrapper with hypervisor entitlement"
# =============================================================================

cat > "$ENTITLEMENTS" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.hypervisor</key>
    <true/>
</dict>
</plist>
EOF

codesign -s - --entitlements "$ENTITLEMENTS" "$QEMU_WRAPPER"
print_ok "QEMU wrapper signed"

# =============================================================================
print_step "Adding ~/bin to PATH in ~/.zshrc"
# =============================================================================

if ! grep -q 'export PATH="$HOME/bin:$PATH"' "$HOME/.zshrc" 2>/dev/null; then
    echo 'export PATH="$HOME/bin:$PATH"' >> "$HOME/.zshrc"
    print_ok "PATH updated in ~/.zshrc"
else
    print_warn "PATH already set in ~/.zshrc, skipping"
fi
export PATH="$HOME/bin:$PATH"

# =============================================================================
print_step "Symlinking QEMU firmware"
# =============================================================================

mkdir -p "$HOME/.local/share/qemu"
if [ ! -f "$FIRMWARE_DST" ]; then
    ln -s "$FIRMWARE_SRC" "$FIRMWARE_DST"
    print_ok "Firmware symlinked"
else
    print_warn "Firmware symlink already exists, skipping"
fi

# =============================================================================
print_step "Writing Colima config (qemu64 CPU, TCG-friendly)"
# =============================================================================

mkdir -p "$HOME/.colima/default"
cat > "$COLIMA_YAML" << EOF
cpu: $CPU_COUNT
memory: $MEMORY_GB
disk: $DISK_GB
vmType: qemu
arch: x86_64
cpuType: qemu64
runtime: docker
mountType: sshfs
EOF
print_ok "Colima config written"

# =============================================================================
print_step "Deleting any broken Colima instance"
# =============================================================================

colima delete -f 2>/dev/null || true
print_ok "Cleaned up old instances"

# =============================================================================
print_step "Starting Colima (this will take 2-4 minutes — TCG is software emulation)"
# =============================================================================

colima start || true
# Colima may exit with an error about Docker state on first boot — that's OK
# as long as the VM itself started. We handle Docker socket separately.

# =============================================================================
print_step "Waiting for VM to fully boot..."
# =============================================================================

sleep 10

VM_STATUS=$(LIMA_HOME="$COLIMA_LIMA_HOME" limactl list 2>/dev/null | grep colima | awk '{print $2}')
if [ "$VM_STATUS" != "Running" ]; then
    print_err "VM does not appear to be running. Check: LIMA_HOME=~/.colima/_lima limactl list"
    exit 1
fi
print_ok "VM is running"

# =============================================================================
print_step "Adding user to docker group inside VM"
# =============================================================================

LIMA_HOME="$COLIMA_LIMA_HOME" limactl shell colima sudo usermod -aG docker "$USER" || true
print_ok "User added to docker group"

# =============================================================================
print_step "Forwarding Docker socket"
# =============================================================================

mkdir -p "$HOME/.colima/default"
rm -f "$DOCKER_SOCK"

ssh -F "$SSH_CONFIG" \
    -o ControlMaster=no \
    -o ControlPath=none \
    -L "$DOCKER_SOCK:/run/docker.sock" \
    -N lima-colima &

sleep 3

if [ -S "$DOCKER_SOCK" ]; then
    print_ok "Docker socket forwarded"
else
    print_err "Socket forward failed. Try manually: ssh -F $SSH_CONFIG -o ControlMaster=no -o ControlPath=none -L $DOCKER_SOCK:/run/docker.sock -N lima-colima &"
fi

# =============================================================================
print_step "Installing LaunchAgent for persistent socket forwarding"
# =============================================================================

mkdir -p "$HOME/Library/LaunchAgents"

cat > "$LAUNCH_AGENT" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.docker.sock-forward</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>-c</string>
        <string>rm -f $DOCKER_SOCK; /usr/bin/ssh -F $SSH_CONFIG -o ControlMaster=no -o ControlPath=none -L $DOCKER_SOCK:/run/docker.sock -N lima-colima</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardErrorPath</key>
    <string>/tmp/docker-sock-forward.log</string>
</dict>
</plist>
EOF

launchctl unload "$LAUNCH_AGENT" 2>/dev/null || true
launchctl load "$LAUNCH_AGENT"
print_ok "LaunchAgent installed and loaded"

# =============================================================================
print_step "Enabling Colima auto-start on login"
# =============================================================================

brew services start colima || true
print_ok "Colima registered as brew service"

# =============================================================================
print_step "Verifying Docker"
# =============================================================================

sleep 2
if docker ps &>/dev/null; then
    print_ok "docker ps works!"
    echo ""
    echo -e "${GREEN}${BOLD}"
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║   Docker is running on your AMD Hackintosh!  🎉      ║"
    echo "║   Run: docker run --rm hello-world                   ║"
    echo "╚══════════════════════════════════════════════════════╝"
    echo -e "${RESET}"
else
    print_warn "docker ps not working yet — the VM may still be booting."
    echo ""
    echo "Try in 30 seconds:"
    echo "  docker ps"
    echo ""
    echo "If it still fails, run:"
    echo "  rm -f $DOCKER_SOCK"
    echo "  ssh -F $SSH_CONFIG -o ControlMaster=no -o ControlPath=none -L $DOCKER_SOCK:/run/docker.sock -N lima-colima &"
fi
