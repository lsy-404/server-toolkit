#!/bin/bash
# Firewall Whitelist Worker Script - Persistent Security Synchronization
# (Formerly: SSH Security Worker)
# This script handles ongoing IP whitelist synchronization

[ -r /etc/server-toolkit/device.env ] && . /etc/server-toolkit/device.env

# Configuration constants
DOCKER_NETWORK_CIDR="172.16.0.0/12"
HTTP_PORTS="80,443"  # Publicly accessible web service ports in strict mode
SSH_PORT="22"        # SSH port, always restricted to whitelist

# Module identifiers (for backward compatibility)
MODULE_ID="firewall-whitelist"
LEGACY_MODULE_ID="ssh-security"
IPTABLES_TAG="#firewall-whitelist"
LEGACY_IPTABLES_TAG="#ssh-security"

VAULT_URL="${SYS_VAULT_URL}"
TOKEN="${SYS_DEVICE_UUID}"
IPSET_NAME="vault_global_whitelist"

# Read firewall mode (default to loose if not set)
WORKDIR="${SYS_TOOLKIT_DIR:-/srv/server-toolkit}"
STORAGE_DIR="$WORKDIR/storage/$MODULE_ID"
LEGACY_STORAGE_DIR="$WORKDIR/storage/$LEGACY_MODULE_ID"

# Check both new and legacy storage directories
if [ -f "$STORAGE_DIR/firewall_mode.conf" ]; then
    MODE_CONFIG="$STORAGE_DIR/firewall_mode.conf"
elif [ -f "$LEGACY_STORAGE_DIR/firewall_mode.conf" ]; then
    MODE_CONFIG="$LEGACY_STORAGE_DIR/firewall_mode.conf"
else
    MODE_CONFIG="$STORAGE_DIR/firewall_mode.conf"
fi

if [ -f "$MODE_CONFIG" ]; then
    FIREWALL_MODE=$(cat "$MODE_CONFIG")
else
    FIREWALL_MODE="loose"
fi

CACHE_FILE="$STORAGE_DIR/whitelist.last"

# Extra ports that, like SSH, only whitelisted sources may reach in loose mode, one or more per line
RESTRICTED_FILE="$STORAGE_DIR/restricted_ports.conf"
RESTRICTED_PORTS=$(grep -v '^#' "$RESTRICTED_FILE" 2>/dev/null | grep -oE '[0-9]+' | awk '$1 >= 1 && $1 <= 65535' | sort -un)

# Remove every rule this module owns from one table, including the legacy tag
clean_rules() {
    "$1" -S INPUT | grep -e "$LEGACY_IPTABLES_TAG" -e "$IPTABLES_TAG" | sed "s/-A/$1 -D/" | bash 2>/dev/null
}

# 1. Get response
umask 077
IPS=""
if [ -n "$VAULT_URL" ] && [ -n "$TOKEN" ]; then
    CURL_CONFIG=$(mktemp)
    trap 'rm -f "$CURL_CONFIG"' 0
    trap 'exit 1' HUP INT TERM
    printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" >"$CURL_CONFIG"
    chmod 600 "$CURL_CONFIG"
    RESPONSE=$(curl -s -m 10 --config "$CURL_CONFIG" -X POST "$VAULT_URL" \
        -H "Content-Type: application/json" \
        -d "{\"ops\": [{\"id\": \"get_wl\", \"type\": \"read\", \"module\": \"ip\", \"key\": \"whitelist\"}]}")
    rm -f "$CURL_CONFIG"

    # 2. Parse IP list (compatible with spaces and commas)
    IPS=$(echo "$RESPONSE" | jq -r ".[0].data.content" 2>/dev/null | tr " ," "\n" | tr -d "\r\"" | grep -E "^[0-9./]+$")
else
    echo "[$(date)] 警告: 设备尚未注册，无法更新白名单。"
fi

# 3. Keep enforcing the last valid list when the sync fails
if [ -n "$IPS" ]; then
    mkdir -p "$STORAGE_DIR"
    echo "$IPS" >"$CACHE_FILE.tmp" && mv -f "$CACHE_FILE.tmp" "$CACHE_FILE"
elif [ -s "$CACHE_FILE" ]; then
    echo "[$(date)] 警告: 同步失败或白名单为空，沿用上次有效的白名单。"
    IPS=$(cat "$CACHE_FILE")
else
    echo "[$(date)] 错误: 同步失败且没有可用的白名单，现有规则保持不变。"
    exit 1
fi

# 4. Update IPSET (force ensure type is hash:net)
EXISTING_TYPE=$(ipset list "$IPSET_NAME" -terse 2>/dev/null | grep Type | cut -d: -f2 | tr -d " ")
if [ -n "$EXISTING_TYPE" ] && [ "$EXISTING_TYPE" != "hash:net" ]; then
    # If type doesn't match, first delete iptables rules referencing it before destroying
    # Try both old and new tags
    iptables -D INPUT -m set --match-set "$IPSET_NAME" src -j ACCEPT -m comment --comment "$LEGACY_IPTABLES_TAG" 2>/dev/null
    iptables -D INPUT -m set --match-set "$IPSET_NAME" src -j ACCEPT -m comment --comment "$IPTABLES_TAG" 2>/dev/null
    ipset destroy "$IPSET_NAME" 2>/dev/null
fi

ipset create "$IPSET_NAME" hash:net -exist
ipset create "${IPSET_NAME}_tmp" hash:net -exist
ipset flush "${IPSET_NAME}_tmp"
for ip in $IPS; do
    ipset add "${IPSET_NAME}_tmp" "$ip" -exist
done
ipset swap "${IPSET_NAME}_tmp" "$IPSET_NAME"
ipset destroy "${IPSET_NAME}_tmp"

# 5. Rebuild Iptables chain
clean_rules iptables
clean_rules ip6tables

# Level 1: Top priority whitelist ACCEPT (always first)
iptables -I INPUT 1 -m set --match-set "$IPSET_NAME" src -j ACCEPT -m comment --comment "$IPTABLES_TAG"

# Level 2+: Apply rules based on firewall mode
if [ "$FIREWALL_MODE" = "strict" ]; then
    # 严格模式：全局防火墙规则
    # 允许已建立的连接（系统可能已有此规则，但显式添加确保一致性）
    iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT -m comment --comment "$IPTABLES_TAG" 2>/dev/null || true
    
    # 允许本机访问
    iptables -A INPUT -i lo -j ACCEPT -m comment --comment "$IPTABLES_TAG"
    
    # 允许 Docker 网络访问
    iptables -A INPUT -s "$DOCKER_NETWORK_CIDR" -j ACCEPT -m comment --comment "$IPTABLES_TAG"
    
    # 严格模式: 仅允许 HTTP/HTTPS 从任何来源访问，SSH 仅限白名单
    iptables -A INPUT -p tcp -m multiport --dports "$HTTP_PORTS" -j ACCEPT -m comment --comment "$IPTABLES_TAG"
    
    # SSH 端口拒绝（白名单已在最前面放行）
    iptables -A INPUT -p tcp --dport "$SSH_PORT" -j DROP -m comment --comment "$IPTABLES_TAG"
    
    # 其他所有端口拒绝（白名单已在最前面放行）
    iptables -A INPUT -j DROP -m comment --comment "$IPTABLES_TAG"
    
    # The whitelist holds IPv4 addresses only, so IPv6 admits web traffic and ICMPv6
    ip6tables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT -m comment --comment "$IPTABLES_TAG"
    ip6tables -A INPUT -i lo -j ACCEPT -m comment --comment "$IPTABLES_TAG"
    ip6tables -A INPUT -p ipv6-icmp -j ACCEPT -m comment --comment "$IPTABLES_TAG"
    ip6tables -A INPUT -p tcp -m multiport --dports "$HTTP_PORTS" -j ACCEPT -m comment --comment "$IPTABLES_TAG"
    ip6tables -A INPUT -j DROP -m comment --comment "$IPTABLES_TAG"

    echo "[$(date)] 规则已应用 (严格模式)。有效白名单 IP 数量: $(echo "$IPS" | wc -l)"
else
    # 宽松模式：仅限制 SSH 端口
    # Level 2: Loopback stays open so local tunnels can reach SSH
    iptables -I INPUT 2 -i lo -j ACCEPT -m comment --comment "$IPTABLES_TAG"
    # Level 3: Only enable DROP for SSH port
    iptables -I INPUT 3 -p tcp --dport "$SSH_PORT" -j DROP -m comment --comment "$IPTABLES_TAG"
    
    ip6tables -I INPUT 1 -i lo -j ACCEPT -m comment --comment "$IPTABLES_TAG"
    ip6tables -I INPUT 2 -p tcp --dport "$SSH_PORT" -j DROP -m comment --comment "$IPTABLES_TAG"

    # The whitelist holds IPv4 addresses only, so restricted ports are closed over IPv6
    for port in $RESTRICTED_PORTS; do
        for proto in tcp udp; do
            iptables -I INPUT 4 -p "$proto" --dport "$port" -j DROP -m comment --comment "$IPTABLES_TAG"
            ip6tables -I INPUT 3 -p "$proto" --dport "$port" -j DROP -m comment --comment "$IPTABLES_TAG"
        done
    done

    echo "[$(date)] 规则已应用 (宽松模式)。有效白名单 IP 数量: $(echo "$IPS" | wc -l)，受限端口: $(echo $RESTRICTED_PORTS | wc -w)"
fi
