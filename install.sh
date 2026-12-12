#!/usr/bin/env bash
set -euo pipefail
#
# MiniCluster One-Line Installer — Linux and macOS
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/innovatekswd/mini-cluster/main/install.sh | bash
#
# Environment overrides:
#   MINICLUSTER_VERSION=1.0.14   install a specific version (default: latest)
#   MINICLUSTER_PORT=2016        port written to config (default: 2016; on an
#                                upgrade the existing config keeps its port
#                                unless this is set)
#   MINICLUSTER_NO_SERVICE=1     skip service setup (systemd / launchd)
#   MINICLUSTER_UNINSTALL=1      macOS: remove MiniCluster, keep its data
#   MINICLUSTER_PURGE=1          macOS, with UNINSTALL: remove the data too
#   MINICLUSTER_BASE_URL=...     download packages from here instead of the
#                                GitHub Release (a URL or file:///dir), e.g.
#                                to test a release before publishing it
#
# Windows: use install.ps1 or install.bat.
#
# This file must run under macOS's /bin/bash 3.2: no associative arrays,
# no ${var,,}, no mapfile, and no `sed -i` (BSD and GNU disagree on it).

GITHUB_REPO="innovatekswd/mini-cluster"
VERSION="${MINICLUSTER_VERSION:-latest}"
PORT="${MINICLUSTER_PORT:-2016}"
PORT_SET="${MINICLUSTER_PORT:+yes}"
NO_SERVICE="${MINICLUSTER_NO_SERVICE:-}"
UNINSTALL="${MINICLUSTER_UNINSTALL:-}"
PURGE="${MINICLUSTER_PURGE:-}"
BASE_URL_OVERRIDE="${MINICLUSTER_BASE_URL:-}"

# macOS layout. The label and paths must stay in step with packaging/macos in
# the main repo and with update.LaunchdLabel / config.MacSupportDir.
MAC_LABEL="com.innovatek.minicluster"
MAC_PREFIX="/usr/local/minicluster"
MAC_SUPPORT="/Library/Application Support/MiniCluster"
MAC_LOGS="/Library/Logs/MiniCluster"
MAC_PLIST="/Library/LaunchDaemons/${MAC_LABEL}.plist"
MAC_NEWSYSLOG="/etc/newsyslog.d/minicluster.conf"

# ── Detect arch ───────────────────────────────────────────────────────────────
detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
    esac
}

# ── Resolve latest version from GitHub Releases ──────────────────────────────
# Deliberately not api.github.com/repos/.../releases/latest: that endpoint
# shares GitHub's unauthenticated API rate limit (60 req/hour) across every
# installer run from the same IP, so one busy office/VPN egress starves
# everyone behind it with a 403. The releases page redirect isn't API traffic
# and isn't subject to that limit.
resolve_version() {
    local ver
    ver=$(curl -fsSL -o /dev/null -w '%{url_effective}' \
        "https://github.com/$GITHUB_REPO/releases/latest" \
        | sed -E 's#.*/releases/tag/v?##')
    if [ -z "$ver" ]; then
        echo "Error: could not resolve latest version from GitHub." >&2
        exit 1
    fi
    echo "$ver"
}

banner() {
    echo ""
    echo "  ╔══════════════════════════════════════════╗"
    echo "  ║        MiniCluster Installer             ║"
    echo "  ╚══════════════════════════════════════════╝"
    echo ""
}

package_base_url() {
    if [ -n "$BASE_URL_OVERRIDE" ]; then
        echo "${BASE_URL_OVERRIDE%/}"
    else
        echo "https://github.com/${GITHUB_REPO}/releases/download/v${VERSION}"
    fi
}

# ══ Linux ═════════════════════════════════════════════════════════════════════
install_linux() {
    local arch
    arch=$(detect_arch)

    if [ "$VERSION" = "latest" ]; then
        echo "  → Resolving latest version..."
        VERSION=$(resolve_version)
    fi
    echo "  Version : $VERSION"
    echo "  Arch    : $arch"
    echo "  Port    : $PORT"
    echo ""

    local base_url
    base_url=$(package_base_url)

    # ── Prefer .deb on Debian/Ubuntu ─────────────────────────────────────────
    if command -v dpkg &>/dev/null && [ "$arch" = "amd64" ]; then
        local deb="minicluster_${VERSION}_amd64.deb"
        local url="${base_url}/${deb}"
        local tmp
        tmp=$(mktemp)

        echo "  → Downloading $deb ..."
        curl -fsSL "$url" -o "$tmp"

        echo "  → Installing .deb ..."
        sudo dpkg -i "$tmp"
        rm -f "$tmp"

        if [ "$PORT" != "2016" ]; then
            sudo sed -i "s/^port:.*/port: $PORT/" /etc/minicluster/config.yaml 2>/dev/null || true
        fi

    # ── Fallback: tar.gz for non-debian or arm64 ─────────────────────────────
    else
        local tarball="minicluster-api-${VERSION}-linux-${arch}.tar.gz"
        local url="${base_url}/${tarball}"
        local tmpdir
        tmpdir=$(mktemp -d)

        echo "  → Downloading $tarball ..."
        curl -fsSL "$url" -o "${tmpdir}/${tarball}"

        echo "  → Extracting..."
        tar -xzf "${tmpdir}/${tarball}" -C "${tmpdir}" --strip-components=1 || \
            tar -xzf "${tmpdir}/${tarball}" -C "${tmpdir}"

        echo "  → Installing to /opt/minicluster ..."
        sudo mkdir -p /opt/minicluster
        sudo cp -r "${tmpdir}"/* /opt/minicluster/
        sudo ln -sf /opt/minicluster/minicluster-api /usr/bin/minicluster-api
        rm -rf "$tmpdir"

        if [ "$PORT" != "2016" ]; then
            sudo mkdir -p /etc/minicluster
            echo "port: $PORT" | sudo tee /etc/minicluster/config.yaml >/dev/null
        fi
    fi

    # ── Systemd service ───────────────────────────────────────────────────────
    if [ -z "$NO_SERVICE" ] && command -v systemctl &>/dev/null; then
        echo "  → Enabling systemd service..."
        sudo systemctl daemon-reload 2>/dev/null || true
        sudo systemctl enable minicluster 2>/dev/null || true
        sudo systemctl start minicluster 2>/dev/null || true
        echo "  ✓ Service enabled and started"
    fi

    echo ""
    echo "  ═══════════════════════════════════════════"
    echo "  ✓ MiniCluster v${VERSION} installed!"
    echo ""
    echo "  Open: http://localhost:${PORT}"
    echo "  Login: admin / admin"
    echo ""
    if command -v systemctl &>/dev/null; then
        echo "  Manage service:"
        echo "    sudo systemctl status minicluster"
        echo "    sudo systemctl restart minicluster"
        echo ""
    fi
    echo "  ═══════════════════════════════════════════"
    echo ""
}

# ══ macOS ═════════════════════════════════════════════════════════════════════

# Stop the launchd job and wait for the process to be gone, so the binary can
# be replaced and the port is free. bootout returns before the process exits.
mac_stop() {
    if sudo launchctl print "system/${MAC_LABEL}" >/dev/null 2>&1; then
        echo "  → Stopping the running service ..."
        sudo launchctl bootout "system/${MAC_LABEL}" 2>/dev/null || true
    fi
    local i=0
    while pgrep -f "^${MAC_PREFIX}/minicluster-api" >/dev/null 2>&1; do
        i=$((i + 1))
        if [ "$i" -ge 60 ]; then
            echo "  ! The old process did not exit in 30s; stopping it." >&2
            sudo pkill -9 -f "^${MAC_PREFIX}/minicluster-api" 2>/dev/null || true
            sleep 1
            break
        fi
        sleep 0.5
    done
}

# bootstrap can fail briefly right after a bootout ("Input/output error")
# while launchd finishes tearing the old job down; retry for a few seconds.
mac_start() {
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if sudo launchctl bootstrap system "$MAC_PLIST" 2>/dev/null; then
            sudo launchctl enable "system/${MAC_LABEL}" 2>/dev/null || true
            return 0
        fi
        sleep 1
    done
    echo "  ! launchctl bootstrap failed. Details:" >&2
    sudo launchctl bootstrap system "$MAC_PLIST" || true
    return 1
}

# The config is root-only (0600: it holds the JWT secret), so read it as root.
mac_config_port() {
    local cfg="${MAC_SUPPORT}/config.yaml"
    if sudo test -f "$cfg"; then
        sudo sed -n -E 's/^port:[[:space:]]*([0-9]+).*/\1/p' "$cfg" | head -1
    fi
}

uninstall_macos() {
    echo "  → Uninstalling MiniCluster ..."
    sudo -v
    mac_stop
    sudo rm -f "$MAC_PLIST" "$MAC_NEWSYSLOG"
    sudo rm -rf "$MAC_PREFIX"
    if [ "$(readlink /usr/local/bin/mc 2>/dev/null || true)" = "${MAC_PREFIX}/mc" ]; then
        sudo rm -f /usr/local/bin/mc
    fi
    if [ -n "$PURGE" ]; then
        sudo rm -rf "$MAC_SUPPORT" "$MAC_LOGS"
        echo "  ✓ Removed, including data and logs"
    else
        echo "  ✓ Removed. Data kept in: $MAC_SUPPORT"
        echo "    (MINICLUSTER_UNINSTALL=1 MINICLUSTER_PURGE=1 removes it too)"
    fi
    echo ""
}

install_macos() {
    local arch
    arch=$(detect_arch)

    if [ "$VERSION" = "latest" ]; then
        echo "  → Resolving latest version..."
        VERSION=$(resolve_version)
    fi

    echo "  → Administrator rights are needed for /usr/local and launchd."
    sudo -v

    local existing_port
    existing_port=$(mac_config_port)
    if [ -z "$PORT_SET" ] && [ -n "$existing_port" ]; then
        PORT="$existing_port"
    fi

    echo "  Version : $VERSION"
    echo "  Arch    : $arch ($( [ "$arch" = arm64 ] && echo "Apple Silicon" || echo "Intel" ))"
    echo "  Port    : $PORT"
    echo ""

    local tarball="minicluster-api-${VERSION}-darwin-${arch}.tar.gz"
    local url
    url="$(package_base_url)/${tarball}"
    local tmpdir
    tmpdir=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$tmpdir'" EXIT

    echo "  → Downloading $tarball ..."
    if ! curl -fsSL "$url" -o "${tmpdir}/${tarball}"; then
        echo "Error: could not download $url" >&2
        echo "       v${VERSION} may predate macOS support; try a newer version." >&2
        exit 1
    fi
    mkdir -p "${tmpdir}/pkg"
    tar -xzf "${tmpdir}/${tarball}" -C "${tmpdir}/pkg" --strip-components=1
    if [ ! -x "${tmpdir}/pkg/minicluster-api" ]; then
        echo "Error: the package has no minicluster-api binary." >&2
        exit 1
    fi

    mac_stop

    echo "  → Installing to ${MAC_PREFIX} ..."
    sudo mkdir -p "$MAC_PREFIX" "$MAC_SUPPORT" "$MAC_LOGS" /usr/local/bin /etc/newsyslog.d
    # Copy beside, then rename: an interrupted copy never leaves a half
    # written binary at the path launchd starts.
    local f
    for f in minicluster-api mc; do
        if [ -f "${tmpdir}/pkg/${f}" ]; then
            sudo cp "${tmpdir}/pkg/${f}" "${MAC_PREFIX}/.${f}.new"
            sudo chmod 0755 "${MAC_PREFIX}/.${f}.new"
            sudo mv -f "${MAC_PREFIX}/.${f}.new" "${MAC_PREFIX}/${f}"
        fi
    done
    sudo cp "${tmpdir}/pkg/config.yaml.example" "${MAC_PREFIX}/config.yaml.example"
    # curl does not quarantine, but a package fetched some other way might.
    sudo xattr -dr com.apple.quarantine "$MAC_PREFIX" 2>/dev/null || true
    sudo ln -sf "${MAC_PREFIX}/mc" /usr/local/bin/mc

    # ── Config: keep an existing one; an explicit port still applies ─────────
    local cfg="${MAC_SUPPORT}/config.yaml"
    if [ ! -f "$cfg" ]; then
        sed -E "s/^port:.*/port: ${PORT}/" "${tmpdir}/pkg/config.yaml.example" > "${tmpdir}/config.yaml"
        sudo cp "${tmpdir}/config.yaml" "$cfg"
        sudo chmod 0600 "$cfg"
        echo "  → Wrote $cfg"
    elif [ -n "$PORT_SET" ]; then
        sudo sed -E "s/^port:.*/port: ${PORT}/" "$cfg" > "${tmpdir}/config.yaml"
        sudo cp "${tmpdir}/config.yaml" "$cfg"
        echo "  → Set port ${PORT} in existing $cfg"
    else
        echo "  → Keeping existing $cfg"
    fi

    # ── launchd ──────────────────────────────────────────────────────────────
    sudo cp "${tmpdir}/pkg/${MAC_LABEL}.plist" "$MAC_PLIST"
    sudo chown root:wheel "$MAC_PLIST"
    sudo chmod 0644 "$MAC_PLIST"
    sudo cp "${tmpdir}/pkg/minicluster.newsyslog.conf" "$MAC_NEWSYSLOG"
    sudo chmod 0644 "$MAC_NEWSYSLOG"

    local healthy=""
    if [ -z "$NO_SERVICE" ]; then
        echo "  → Starting the launchd service ..."
        mac_start
        local i
        for i in $(seq 1 60); do
            if curl -fsS -o /dev/null "http://127.0.0.1:${PORT}/api/health" 2>/dev/null; then
                healthy=yes
                break
            fi
            sleep 1
        done
        if [ -n "$healthy" ]; then
            echo "  ✓ Service running and healthy"
        else
            echo "  ! The service did not answer on port ${PORT} within 60s." >&2
            echo "    Log: ${MAC_LOGS}/minicluster-api.log" >&2
        fi
    fi

    echo ""
    echo "  ═══════════════════════════════════════════"
    echo "  ✓ MiniCluster v${VERSION} installed!"
    echo ""
    echo "  Open: http://localhost:${PORT}"
    echo "  Login: admin / admin"
    echo ""
    echo "  Manage service:"
    echo "    sudo launchctl kickstart -k system/${MAC_LABEL}   # restart"
    echo "    sudo launchctl bootout system/${MAC_LABEL}        # stop"
    echo "    Log: ${MAC_LOGS}/minicluster-api.log"
    echo ""
    echo "  Privacy: to browse Desktop, Documents and Downloads, add"
    echo "    ${MAC_PREFIX}/minicluster-api"
    echo "  in System Settings → Privacy & Security → Full Disk Access."
    local fw=/usr/libexec/ApplicationFirewall/socketfilterfw
    if [ -x "$fw" ] && "$fw" --getglobalstate 2>/dev/null | grep -qi "enabled"; then
        echo ""
        echo "  Firewall is on. To allow other machines to connect:"
        echo "    sudo $fw --add ${MAC_PREFIX}/minicluster-api"
        echo "    sudo $fw --unblockapp ${MAC_PREFIX}/minicluster-api"
    fi
    echo "  ═══════════════════════════════════════════"
    echo ""

    [ -n "$NO_SERVICE" ] || [ -n "$healthy" ]
}

main() {
    banner
    case "$(uname -s)" in
        Linux)
            if [ -n "$UNINSTALL" ]; then
                echo "On Linux, remove the package: sudo apt remove minicluster" >&2
                exit 1
            fi
            install_linux
            ;;
        Darwin)
            if [ -n "$UNINSTALL" ]; then
                uninstall_macos
            else
                install_macos
            fi
            ;;
        *)
            echo "This script is for Linux and macOS. For Windows, use install.ps1 or install.bat." >&2
            exit 1
            ;;
    esac
}

main "$@"
