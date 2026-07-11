#!/bin/bash
set -euo pipefail  # Exit on error, undefined vars, and pipeline failures
IFS=$'\n\t'       # Stricter word splitting

# 1. Extract Docker DNS info BEFORE any flushing
DOCKER_DNS_RULES=$(iptables-save -t nat | grep "127\.0\.0\.11" || true)

# Flush existing rules and delete existing ipsets
iptables -F
iptables -X
iptables -t nat -F
iptables -t nat -X
iptables -t mangle -F
iptables -t mangle -X
ipset destroy allowed-domains 2>/dev/null || true

# 2. Selectively restore ONLY internal Docker DNS resolution
if [ -n "$DOCKER_DNS_RULES" ]; then
    echo "Restoring Docker DNS rules..."
    iptables -t nat -N DOCKER_OUTPUT 2>/dev/null || true
    iptables -t nat -N DOCKER_POSTROUTING 2>/dev/null || true
    echo "$DOCKER_DNS_RULES" | xargs -L 1 iptables -t nat
else
    echo "No Docker DNS rules to restore"
fi

# First allow DNS and localhost before any restrictions
# Allow outbound DNS
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT
# Allow inbound DNS responses
iptables -A INPUT -p udp --sport 53 -j ACCEPT
# Allow outbound SSH
iptables -A OUTPUT -p tcp --dport 22 -j ACCEPT
# Allow inbound SSH responses
iptables -A INPUT -p tcp --sport 22 -m state --state ESTABLISHED -j ACCEPT
# Allow localhost
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT

# Create ipset with CIDR support
ipset create allowed-domains hash:net

# Fetch GitHub meta information and aggregate + add their IP ranges
echo "Fetching GitHub IP ranges..."
gh_ranges=$(curl -s https://api.github.com/meta)
if [ -z "$gh_ranges" ]; then
    echo "ERROR: Failed to fetch GitHub IP ranges"
    exit 1
fi

if ! echo "$gh_ranges" | jq -e '.web and .api and .git' >/dev/null; then
    echo "ERROR: GitHub API response missing required fields"
    exit 1
fi

echo "Processing GitHub IPs..."
while read -r cidr; do
    if [[ ! "$cidr" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/[0-9]{1,2}$ ]]; then
        echo "ERROR: Invalid CIDR range from GitHub meta: $cidr"
        exit 1
    fi
    echo "Adding GitHub range $cidr"
    ipset add -exist allowed-domains "$cidr"
done < <(echo "$gh_ranges" | jq -r '(.web + .api + .git)[]' | aggregate -q)

# Resolve and add other allowed domains
#
# Python toolchain:
#   pypi.org                     - package index metadata (pip, uv)
#   files.pythonhosted.org       - the actual wheels/sdists
#   objects.githubusercontent.com - GitHub release assets; needed for
#                                  `uv python install` (python-build-standalone)
#                                  and any dependency installed from a GH release
#
# Claude Code:
#   api.anthropic.com            - the API itself
#   statsig.*, sentry.io         - telemetry/feature flags
#
# VS Code extension installs (devcontainer.json customizations.vscode.extensions):
#   marketplace.visualstudio.com   - gallery API (extension metadata/version lookup)
#   www.vscode-unpkg.net           - fallback gallery used when the above times out
#   *.gallerycdn.vsassets.io       - actual .vsix package download, one hostname per
#                                    publisher; add an entry here for any new publisher
#                                    added to devcontainer.json's extensions list
#
# npm's registry is deliberately absent: Claude Code installs from the signed
# apt repo and nothing in this image shells out to npx. Re-add
# "registry.npmjs.org" here the moment you add an npx-based MCP server.
for domain in \
    "pypi.org" \
    "files.pythonhosted.org" \
    "objects.githubusercontent.com" \
    "api.anthropic.com" \
    "sentry.io" \
    "statsig.com" \
    "marketplace.visualstudio.com" \
    "www.vscode-unpkg.net" \
    "anthropic.gallerycdn.vsassets.io" \
    "ms-python.gallerycdn.vsassets.io" \
    "ms-toolsai.gallerycdn.vsassets.io" \
    "charliermarsh.gallerycdn.vsassets.io"; do
    echo "Resolving $domain..."
    # `dig +short A` prints the CNAME chain before the A records (e.g.
    # files.pythonhosted.org -> dualstack.python.map.fastly.net.), so keep only
    # lines that are actually dotted-quad IPv4. `|| true` because grep exits 1 on
    # no match, which would trip `set -o pipefail` before our own error message.
    ips=$(dig +short A "$domain" | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true)
    if [ -z "$ips" ]; then
        echo "ERROR: Failed to resolve $domain"
        exit 1
    fi

    while read -r ip; do
        if [[ ! "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
            echo "ERROR: Invalid IP from DNS for $domain: $ip"
            exit 1
        fi
        echo "Adding $ip for $domain"
        # -exist: several allowlisted domains share Fastly anycast IPs (pypi.org
        # and files.pythonhosted.org routinely resolve to the same 151.101.x.x),
        # and a duplicate add is a non-zero exit that `set -e` would kill us on.
        ipset add -exist allowed-domains "$ip"
    done < <(echo "$ips")
done

# Get host IP from default route
HOST_IP=$(ip route | grep default | cut -d" " -f3)
if [ -z "$HOST_IP" ]; then
    echo "ERROR: Failed to detect host IP"
    exit 1
fi

HOST_NETWORK=$(echo "$HOST_IP" | sed "s/\.[0-9]*$/.0\/24/")
echo "Host network detected as: $HOST_NETWORK"

# Set up remaining iptables rules
iptables -A INPUT -s "$HOST_NETWORK" -j ACCEPT
iptables -A OUTPUT -d "$HOST_NETWORK" -j ACCEPT

# Set default policies to DROP first
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP

# First allow established connections for already approved traffic
iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT

# Then allow only specific outbound traffic to allowed domains
iptables -A OUTPUT -m set --match-set allowed-domains dst -j ACCEPT

echo "Firewall configuration complete"
echo "Verifying firewall rules..."
if curl --connect-timeout 5 https://example.com >/dev/null 2>&1; then
    echo "ERROR: Firewall verification failed - was able to reach https://example.com"
    exit 1
else
    echo "Firewall verification passed - unable to reach https://example.com as expected"
fi

# Verify GitHub API access
if ! curl --connect-timeout 5 https://api.github.com/zen >/dev/null 2>&1; then
    echo "ERROR: Firewall verification failed - unable to reach https://api.github.com"
    exit 1
else
    echo "Firewall verification passed - able to reach https://api.github.com as expected"
fi

# Verify PyPI access - without this, uv/pip are dead in the water
if ! curl --connect-timeout 5 https://pypi.org/simple/ >/dev/null 2>&1; then
    echo "ERROR: Firewall verification failed - unable to reach https://pypi.org"
    exit 1
else
    echo "Firewall verification passed - able to reach https://pypi.org as expected"
fi
