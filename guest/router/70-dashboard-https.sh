#!/usr/bin/env bash
# 70-dashboard-https.sh - runs as root on the ROUTER VM (pushed by `hermes-vm.sh dashboard`).
#   70-dashboard-https.sh enable    install Caddy, make a self-signed certificate for the router's uplink address, serve
#                                   HTTPS there and proxy it to the Webapp in Hermes ($HERMES_IP:9121)
#   70-dashboard-https.sh disable   stop and disable Caddy (the certificate is kept)
#   70-dashboard-https.sh status    prints "https=yes|no"
# enable also re-renders and loads the router firewall (FW_FILES holds nftables.conf.tpl).
# Who can connect is decided by the router's firewall (nftables.conf: tcp 443 on wan, from the Mac only), not by Caddy.
# The certificate is a single self-signed leaf for the router's address, so the Mac can trust exactly that certificate
# and no certificate authority.
set -euo pipefail
MODE=${1:?mode: enable | disable | status}
: "${ROUTER_WAN_IP:?ROUTER_WAN_IP not set}" "${HERMES_IP:?HERMES_IP not set}"
for v in ROUTER_WAN_IP HERMES_IP; do
  case "${!v}" in *[!0-9.]*|"") echo "ERROR: $v isn't an IPv4 address" >&2; exit 1 ;; esac
done
CRT=/etc/caddy/dashboard.crt KEY=/etc/caddy/dashboard.key
log() { echo "==> [70-dashboard-https] $*"; }

case "$MODE" in
  status)
    printf 'https=%s\n' "$(systemctl is-active --quiet caddy && [ -f /etc/caddy/Caddyfile ] && grep -q hermes-vm /etc/caddy/Caddyfile && echo yes || echo no)"
    ;;

  enable)
    if ! command -v caddy >/dev/null 2>&1; then
      log "Installing Caddy from Ubuntu's repositories"
      apt-get update >/dev/null
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends caddy openssl >/dev/null
    fi
    install -d -m 0755 /etc/caddy
    # (Re)make the certificate if it is missing, is for another address, or has under 30 days left.
    if ! [ -f "$CRT" ] || ! openssl x509 -in "$CRT" -noout -checkend $((30 * 86400)) >/dev/null 2>&1 \
       || ! openssl x509 -in "$CRT" -noout -ext subjectAltName 2>/dev/null | grep -qF "IP Address:$ROUTER_WAN_IP"; then
      log "Making a self-signed certificate for $ROUTER_WAN_IP (800 days)"
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 800 \
        -subj "/CN=hermes-router" -addext "subjectAltName=IP:$ROUTER_WAN_IP" \
        -keyout "$KEY" -out "$CRT" 2>/dev/null
    fi
    chown root:caddy "$KEY" "$CRT"; chmod 0640 "$KEY"; chmod 0644 "$CRT"
    cat > /etc/caddy/Caddyfile <<CADDY
# hermes-vm: HTTPS for the Hermes Webapp. Only the router's uplink address, only port 443; the router's firewall
# lets only the Mac reach it. Nothing else is served.
{
	admin off
	auto_https off
}

https://$ROUTER_WAN_IP {
	bind $ROUTER_WAN_IP
	tls $CRT $KEY
	reverse_proxy $HERMES_IP:9121
}
CADDY
    chmod 0644 /etc/caddy/Caddyfile
    caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 \
      || { echo "ERROR: the generated Caddyfile isn't valid" >&2; exit 1; }
    log "Starting Caddy"
    systemctl enable caddy >/dev/null 2>&1
    systemctl restart caddy
    sleep 1
    systemctl is-active --quiet caddy || { echo "ERROR: Caddy didn't start (journalctl -u caddy)" >&2; exit 1; }
    # Re-render the router's firewall from the current template (installs from before this feature lack the 443 rule)
    # and load it now. The load is atomic and this SSH session is covered by "established", so it can't cut us off.
    : "${FW_FILES:?FW_FILES not set}" "${VM_GW:?VM_GW not set}" "${UPLINK_GW:?UPLINK_GW not set}" "${LLM_PORT:?LLM_PORT not set}"
    tmpfw=$(mktemp)
    sed -e 's/^\( *\)#HTTPS# /\1/' -e "s/@VM_GW@/${VM_GW}/g" -e "s/@HERMES_IP@/${HERMES_IP}/g" -e "s/@UPLINK_GW@/${UPLINK_GW}/g" \
        -e "s/@LLM_PORT@/${LLM_PORT}/g" "$FW_FILES/nftables.conf.tpl" > "$tmpfw"
    if grep -q '@[A-Z_]*@' "$tmpfw"; then echo "ERROR: unrendered placeholder in nftables.conf" >&2; exit 1; fi
    nft -c -f "$tmpfw"
    install -m 0600 "$tmpfw" /etc/nftables.conf
    rm -f "$tmpfw"
    nft -f /etc/nftables.conf
    log "HTTPS is up on $ROUTER_WAN_IP:443"
    ;;

  disable)
    systemctl disable --now caddy >/dev/null 2>&1 || true
    log "Caddy stopped and disabled"
    if [ -n "${FW_FILES:-}" ] && [ -f "$FW_FILES/nftables.conf.tpl" ]; then
      # Close the HTTPS path in the router firewall too: render without the "#HTTPS# " lines.
      tmpfw=$(mktemp)
      sed -e '/^ *#HTTPS# /d' -e "s/@VM_GW@/${VM_GW}/g" -e "s/@HERMES_IP@/${HERMES_IP}/g" -e "s/@UPLINK_GW@/${UPLINK_GW}/g" \
          -e "s/@LLM_PORT@/${LLM_PORT}/g" "$FW_FILES/nftables.conf.tpl" > "$tmpfw"
      nft -c -f "$tmpfw"
      install -m 0600 "$tmpfw" /etc/nftables.conf
      rm -f "$tmpfw"
      nft -f /etc/nftables.conf
      log "Router firewall reloaded without the HTTPS rules"
    fi
    ;;

  *) echo "unknown mode: $MODE" >&2; exit 2 ;;
esac
