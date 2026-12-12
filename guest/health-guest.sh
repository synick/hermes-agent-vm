#!/usr/bin/env bash
# Runs INSIDE a VM as root (copied in and removed by `hermes-vm.sh health` and `hermes-vm.sh update`).
# Checks that the hardening applied at build time is still what's running: an update can add an sshd drop-in, reset
# a sysctl, replace the firewall or change how the container runs. It compares the live system with the hardening
# files on disk, so it follows the repo's own configuration rather than a second copy of it.
#   ROLE=hermes|router  ADMIN_USER=<admin account>  HERMES_IP=<Hermes's address, router only>
set -uo pipefail
ROLE=${ROLE:?ROLE must be hermes or router}
ADMIN_USER=${ADMIN_USER:?ADMIN_USER not set}
HERMES_IP=${HERMES_IP-}
pass=0; fail=0; warns=0

result() { # result NAME pass|fail|warn [DETAIL]
  case "$2" in
    pass) printf '    \033[32mPASS\033[0m  %-46s %s\n' "$1" "${3-}"; pass=$((pass + 1)) ;;
    warn) printf '    \033[33mWARN\033[0m  %-46s %s\n' "$1" "${3-}"; warns=$((warns + 1)) ;;
    *)    printf '    \033[31mFAIL\033[0m  %-46s %s\n' "$1" "${3-}"; fail=$((fail + 1)) ;;
  esac
}
check() { # check NAME command...   (command succeeds = PASS)
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then result "$name" pass; else result "$name" fail; fi
}
norm() { tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }

# ---------------------------------------------------------------------------------------------------------------
echo; echo "  Patches"
if [ -f /var/run/reboot-required ]; then
  result "Running the patched kernel/libraries" warn "reboot pending: ./hermes-vm.sh update"
else
  result "Running the patched kernel/libraries" pass
fi
pending=$(apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null | grep -c '^Inst ')
sec=$(apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null | grep '^Inst ' | grep -c -- '-security')
# Outstanding updates are a reason to patch, not a sign the hardening is broken: a warning, never a failure.
if [ "$sec" -gt 0 ]; then result "No security updates outstanding" warn "$sec pending: ./hermes-vm.sh update"
elif [ "$pending" -gt 0 ]; then result "No updates outstanding" warn "$pending pending (may be phased; not security)"
else result "No updates outstanding" pass; fi
check "Automatic security updates enabled"       systemctl is-enabled --quiet unattended-upgrades
check "snapd not installed"                       bash -c '! dpkg -s snapd'

# ---------------------------------------------------------------------------------------------------------------
echo; echo "  Hardening files still in place"
for f in /etc/ssh/sshd_config.d/90-hermes-hardening.conf /etc/sysctl.d/90-hermes-hardening.conf \
         /etc/modprobe.d/90-hermes-blacklist.conf /etc/audit/rules.d/90-hermes.rules \
         /etc/apt/apt.conf.d/52-hermes-unattended /etc/default/grub.d/90-hermes-hardening.cfg; do
  check "${f#/etc/}" test -s "$f"
done

# ---------------------------------------------------------------------------------------------------------------
echo; echo "  SSH (effective config from sshd -T, so a new drop-in that overrides ours is caught)"
SSHD_T=$(sshd -T 2>/dev/null | tr '[:upper:]' '[:lower:]'); sshd_failed=""
sshd_is() { # sshd_is KEY VALUE
  local got
  got=$(printf '%s\n' "$SSHD_T" | awk -v k="$1" '$1 == k { $1 = ""; print; exit }' | norm)
  if [ "$got" = "$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]' | norm)" ]; then result "sshd $1" pass "$got"
  else result "sshd $1" fail "expected '$2', got '${got:-unset}'"; sshd_failed="$sshd_failed $1"; fi
}
if [ -z "$SSHD_T" ]; then
  result "sshd -T (effective config)" fail "sshd -T failed: config doesn't parse"
else
  # Everything our drop-in sets, as it is on disk ...
  while read -r key value; do
    case "$key" in ''|'#'*) continue ;; esac
    sshd_is "$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]')" "$value"
  done < /etc/ssh/sshd_config.d/90-hermes-hardening.conf
  # ... and the essentials, in case the drop-in itself was edited (reported only if they're wrong).
  for kv in "permitrootlogin no" "passwordauthentication no" "authenticationmethods publickey" \
            "permitemptypasswords no" "x11forwarding no" "permittunnel no" "allowusers $ADMIN_USER"; do
    case " $sshd_failed " in *" ${kv%% *} "*) continue ;; esac   # already reported above
    got=$(printf '%s\n' "$SSHD_T" | awk -v k="${kv%% *}" '$1 == k { $1 = ""; print; exit }' | norm)
    [ "$got" = "${kv#* }" ] || result "sshd ${kv%% *} (baseline)" fail "expected '${kv#* }', got '${got:-unset}'"
  done
  if [ "$ROLE" = router ]; then sshd_is permitopen "$HERMES_IP:22"; fi
  check "Host keys: Ed25519 only" bash -c '! ls /etc/ssh/ssh_host_rsa_key /etc/ssh/ssh_host_ecdsa_key'
fi

# ---------------------------------------------------------------------------------------------------------------
echo; echo "  Kernel"
# Expected values: our sysctl files in the order systemd applies them (the router's 95- file turns forwarding on).
sysctl_bad=""; sysctl_n=0
for f in /etc/sysctl.d/90-hermes-hardening.conf /etc/sysctl.d/95-hermes-router.conf; do
  [ -f "$f" ] || continue
  while IFS='=' read -r key value; do
    key=$(printf '%s' "$key" | norm); value=$(printf '%s' "$value" | norm)
    case "$key" in ''|'#'*) continue ;; esac
    printf '%s\n' "$key=$value"
  done < "$f"
done | awk -F= '{ v[$1] = $2; if (!($1 in seen)) { order[++n] = $1; seen[$1] = 1 } } END { for (i = 1; i <= n; i++) print order[i] "=" v[order[i]] }' \
  > /tmp/hermes-health-sysctl.$$
while IFS='=' read -r key value; do
  sysctl_n=$((sysctl_n + 1))
  got=$(sysctl -n "$key" 2>/dev/null | norm)
  [ "$got" = "$value" ] || sysctl_bad="$sysctl_bad $key=${got:-missing}(want $value)"
done < /tmp/hermes-health-sysctl.$$
rm -f /tmp/hermes-health-sysctl.$$
if [ "$sysctl_n" -eq 0 ]; then result "sysctl hardening live" fail "no expected values found"
elif [ -z "$sysctl_bad" ]; then result "sysctl hardening live" pass "$sysctl_n values"
else result "sysctl hardening live" fail "$sysctl_bad"; fi

want_cmdline=$(sed -n 's/.*\$GRUB_CMDLINE_LINUX_DEFAULT \([^"]*\)".*/\1/p' /etc/default/grub.d/90-hermes-hardening.cfg 2>/dev/null)
missing=""
for opt in $want_cmdline; do
  grep -qw -- "$opt" /proc/cmdline || missing="$missing $opt"
done
if [ -z "$want_cmdline" ]; then result "Kernel command line hardening" fail "can't read the expected flags"
elif [ -z "$missing" ]; then result "Kernel command line hardening" pass
else result "Kernel command line hardening" fail "missing:$missing"; fi
check "IPv6 off"                                  test ! -e /proc/net/if_inet6
check "AppArmor enabled"                          grep -qx Y /sys/module/apparmor/parameters/enabled
check "auditd running"                            systemctl is-active --quiet auditd
# Capture, then match: with pipefail, 'cmd | grep -q' can fail when grep exits early and cmd gets SIGPIPE.
audit_n=$(auditctl -l 2>/dev/null | grep -c '^-' || true)
if [ "${audit_n:-0}" -gt 0 ]; then result "Audit rules loaded" pass "$audit_n rules"
else result "Audit rules loaded" fail "auditctl -l shows none"; fi

# ---------------------------------------------------------------------------------------------------------------
echo; echo "  Accounts and mounts"
if [ "$(passwd -S root 2>/dev/null | awk '{print $2}')" = L ]; then result "root password locked" pass
else result "root password locked" fail; fi
uid0=$(awk -F: '$3 == 0 {print $1}' /etc/passwd | tr '\n' ' ' | norm)
[ "$uid0" = root ] && result "Only root has UID 0" pass || result "Only root has UID 0" fail "$uid0"
mnt_has() { findmnt -no OPTIONS "$1" 2>/dev/null | tr ',' '\n' | grep -qx "$2"; }
check "/tmp nosuid,nodev"                         bash -c "$(declare -f mnt_has); mnt_has /tmp nosuid && mnt_has /tmp nodev"
check "/dev/shm noexec"                           bash -c "$(declare -f mnt_has); mnt_has /dev/shm noexec"

# ---------------------------------------------------------------------------------------------------------------
echo; echo "  Firewall"
check "nftables enabled at boot"                  systemctl is-enabled --quiet nftables
# The strongest check: load /etc/nftables.conf into a scratch network namespace and compare it, rule for rule, with
# what's actually running. Anything that flushed, replaced or added rules (a package, Docker, a person) shows up.
NS=hermes-health-$$
if ip netns add "$NS" 2>/dev/null; then
  if ip netns exec "$NS" nft -f /etc/nftables.conf 2>/dev/null; then
    if diff <(ip netns exec "$NS" nft -s list ruleset) <(nft -s list ruleset) >/tmp/hermes-health-nft.$$ 2>&1; then
      result "Live firewall == /etc/nftables.conf" pass
    else
      result "Live firewall == /etc/nftables.conf" fail "differs: $(grep -c '^[<>]' /tmp/hermes-health-nft.$$) line(s)"
      sed 's/^/          /' /tmp/hermes-health-nft.$$ | head -20
    fi
  else
    result "Live firewall == /etc/nftables.conf" fail "/etc/nftables.conf doesn't load"
  fi
  ip netns del "$NS" 2>/dev/null || true
  rm -f /tmp/hermes-health-nft.$$
else
  result "Live firewall == /etc/nftables.conf" warn "couldn't make a scratch namespace; checked tables only"
fi
for t in $(awk '$1 == "table" {print $2 ":" $3}' /etc/nftables.conf); do
  check "nft table ${t#*:} loaded" bash -c "nft list table ${t%%:*} ${t#*:}"
done
drops=$(nft list ruleset 2>/dev/null | grep -c 'hook input .*policy drop')
[ "$drops" -ge 1 ] && result "Input policy drop" pass || result "Input policy drop" fail "no input chain with policy drop"

# Listeners on anything but loopback: SSH only, plus DHCP (client on Hermes, server on the router).
extra=""
while read -r proto addr; do
  port=${addr##*:}; host=${addr%:*}
  case "$host" in 127.*|'[::1]'|::1|'[::ffff:127.'*) continue ;; esac
  case "$proto:$port" in tcp:22) continue ;; esac
  if [ "$ROLE" = router ]; then case "$proto:$port" in udp:67) continue ;; esac
  else case "$proto:$port" in udp:68) continue ;; esac; fi
  extra="$extra $proto/$addr"
done < <(ss -Hlntu 2>/dev/null | awk '{print $1, $5}')
[ -z "$extra" ] && result "Only expected ports listening" pass "ssh/22$( [ "$ROLE" = router ] && echo ', dhcp/67')" \
                || result "Only expected ports listening" fail "unexpected:$extra"

# ---------------------------------------------------------------------------------------------------------------
if [ "$ROLE" = hermes ]; then
  echo; echo "  Docker and the Hermes container"
  HUID=$(id -u hermes)
  as_hermes() { runuser -u hermes -- env XDG_RUNTIME_DIR="/run/user/$HUID" DOCKER_HOST="unix:///run/user/$HUID/docker.sock" "$@"; }
  check "No rootful Docker daemon"                bash -c '! systemctl is-active --quiet docker.service'
  check "No rootful Docker socket"                test ! -S /var/run/docker.sock
  dinfo=$(as_hermes docker info --format '{{json .SecurityOptions}}' 2>/dev/null || true)
  if [[ $dinfo == *name=rootless* ]]; then result "Docker is rootless (user hermes)" pass
  else result "Docker is rootless (user hermes)" fail; fi
  hgroups=" $(id -nG hermes) "
  if [[ $hgroups == *" sudo "* || $hgroups == *" admin "* || $hgroups == *" wheel "* || $hgroups == *" docker "* || $hgroups == *" lxd "* ]]; then
    result "hermes user has no admin groups" fail "$(id -nG hermes)"
  else result "hermes user has no admin groups" pass; fi
  check "hermes user has no sudo"                 bash -c "! runuser -u hermes -- sudo -n true"

  # After a reboot the container takes a little while to come back.
  i=0
  while [ "$i" -lt 40 ] && [ "$(as_hermes docker inspect -f '{{.State.Running}}' hermes 2>/dev/null)" != true ]; do
    i=$((i + 1)); sleep 3
  done
  insp() { as_hermes docker inspect -f "$1" hermes 2>/dev/null; }
  if [ "$(insp '{{.State.Running}}')" != true ]; then
    result "Hermes container running" fail "not running after 2 minutes"
  else
    result "Hermes container running" pass
    [ "$(insp '{{.HostConfig.Privileged}}')" = false ] && result "Not privileged" pass || result "Not privileged" fail
    capdrop=$(insp '{{range .HostConfig.CapDrop}}{{.}} {{end}}' | sed 's/CAP_//g')
    case " $capdrop " in *" ALL "*) result "cap_drop ALL" pass ;; *) result "cap_drop ALL" fail "cap_drop: ${capdrop:-none}" ;; esac
    capadd=$(insp '{{range .HostConfig.CapAdd}}{{.}} {{end}}' | sed 's/CAP_//g')
    want_caps=$(sed -n 's/^ *cap_add: *\[\(.*\)\].*/\1/p' /home/hermes/hermes/compose.yaml | tr -d ' ' | tr ',' ' ')
    extra_caps=""
    for c in $capadd; do case " $want_caps " in *" $c "*) ;; *) extra_caps="$extra_caps $c" ;; esac; done
    [ -z "$extra_caps" ] && result "Only the compose file's capabilities" pass "$(echo "$capadd" | norm)" \
                         || result "Only the compose file's capabilities" fail "extra:$extra_caps"
    insp '{{range .HostConfig.SecurityOpt}}{{.}} {{end}}' | grep -q 'no-new-privileges' \
      && result "no-new-privileges" pass || result "no-new-privileges" fail
    netmode=$(insp '{{.HostConfig.NetworkMode}}')
    [ "$netmode" != host ] && result "Not on the host network" pass "$netmode" || result "Not on the host network" fail
    binds=$(insp '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}} {{end}}{{end}}')
    [ -z "$binds" ] && result "No host paths mounted" pass || result "No host paths mounted" fail "$binds"
    ports=$(insp '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{$p}}@{{.HostIp}} {{end}}{{end}}')
    bad_ports=""
    # Loopback, or this VM's own private-network address (the Webapp, which only the router's HTTPS proxy may reach).
    vm_ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/,"",$4); print $4; exit}')
    for p in $ports; do case "${p#*@}" in 127.0.0.1) ;; *) [ -n "$vm_ip" ] && [ "${p#*@}" = "$vm_ip" ] || bad_ports="$bad_ports $p" ;; esac; done
    [ -z "$bad_ports" ] && result "Ports published to loopback or the router link only" pass "${ports:-none}" \
                        || result "Ports published to loopback or the router link only" fail "$bad_ports"
    pids=$(insp '{{.HostConfig.PidsLimit}}')
    [ "${pids:-0}" -gt 0 ] 2>/dev/null && result "PID limit set" pass "$pids" || result "PID limit set" fail
    mem=$(insp '{{.HostConfig.Memory}}')
    [ "${mem:-0}" -gt 0 ] 2>/dev/null && result "Memory limit set" pass "$((mem / 1048576)) MB" || result "Memory limit set" fail
    pinned=$(sed -n 's/^    image: *\(nousresearch\/hermes-agent@sha256:[0-9a-f]*\).*/\1/p' /home/hermes/hermes/compose.yaml | head -1)
    running=$(insp '{{.Config.Image}}')
    if [ -n "$pinned" ] && [ "$running" = "$pinned" ]; then result "Running the pinned image digest" pass "${pinned##*sha256:}"
    else result "Running the pinned image digest" fail "running ${running:-?}, compose pins ${pinned:-nothing}"; fi
  fi
fi

failed_units=$(systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ' | norm)
echo
[ -z "$failed_units" ] && result "No failed services" pass || result "No failed services" warn "$failed_units"

echo; printf '  %s: %d passed, %d failed, %d warnings\n\n' "$ROLE" "$pass" "$fail" "$warns"
exit "$fail"
