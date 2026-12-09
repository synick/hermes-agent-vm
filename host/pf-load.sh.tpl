#!/bin/sh
# hermes-vm pf loader - run by launchd as root at boot and every 30 seconds.
# Binds the anchor's interface-specific rules to whichever interface carries the VM gateway address
# (Fusion creates it when a VM starts), and reloads the anchor if anything flushed it.
GW="{{UPLINK_GW}}"
ANCHOR="com.apple/hermes-vm"
FILE="/etc/pf.anchors/hermes-vm"
STATE="/var/run/hermes-vm-pf.iface"

IF=none
for i in $(/sbin/ifconfig -l); do
  if /sbin/ifconfig "$i" 2>/dev/null | grep -q "inet $GW "; then IF=$i; break; fi
done

# Fusion normally has pf enabled already; take our own reference only if it isn't.
/sbin/pfctl -s info 2>/dev/null | grep -q 'Status: Enabled' || /sbin/pfctl -E >/dev/null 2>&1

# The Mac's own networks: every en* interface that has an IPv4 address (Wi-Fi, Ethernet, adapters), as pf
# "(ifN:network)" terms, so the rule that blocks "whatever network the Mac is on" follows you between them.
NETS=""
for i in $(/sbin/ifconfig -l); do
  case "$i" in en[0-9]*) ;; *) continue ;; esac
  /sbin/ifconfig "$i" 2>/dev/null | grep -q 'inet ' || continue
  NETS="${NETS:+$NETS, }($i:network)"
done

LAST=$(cat "$STATE" 2>/dev/null || true)
NOW="$IF|$NETS"
if [ "$NOW" != "$LAST" ] || ! /sbin/pfctl -a "$ANCHOR" -s rules 2>/dev/null | grep -q .; then
  # Lines that use a macro we can't fill are dropped; everything else loads.
  SKIP='^$'
  [ "$IF" = none ] && SKIP="$SKIP|vm_if"
  [ -z "$NETS" ] && SKIP="$SKIP|mac_nets"
  set --
  [ "$IF" != none ] && set -- "$@" -D "vm_if=$IF"
  [ -n "$NETS" ] && set -- "$@" -D "mac_nets=$NETS"
  grep -Ev "$SKIP" "$FILE" | /sbin/pfctl -a "$ANCHOR" "$@" -f - 2>&1 | grep -v -e 'ALTQ' -e '^$' -e 'Use of -f option' -e 'present in the main ruleset' -e 'See /etc/pf.conf' || true
  echo "$NOW" > "$STATE"
  /usr/bin/logger -t hermes-vm-pf "anchor loaded (vm_if=$IF, mac_nets=${NETS:-none})"
fi
