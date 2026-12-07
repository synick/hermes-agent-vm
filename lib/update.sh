# shellcheck shell=bash
# update.sh - keep both VMs patched and Hermes's image current, then prove the isolation still holds.
#   hermes-vm update [TAG]          Ubuntu updates on the router and Hermes, then Hermes's image (TAG, default the
#                                   configured tag), then the security health check
#   hermes-vm update --os-only      Ubuntu updates only, then the health check
#   hermes-vm update --image-only [TAG]   Hermes's image only, then the health check
#   hermes-vm update --rollback     go back to the image used before the last image update (optionally its data)
#   hermes-vm update --revert       put BOTH VMs back to the 'pre-update' snapshot taken before the last update
#   hermes-vm health                the security health check on its own
#
# Before changing anything, both VMs are shut down and snapshotted ('pre-update'; powered off, so no memory image and
# no secrets from RAM land on the Mac's disk). If the health check fails afterwards, Hermes is powered off and you're
# offered that snapshot.
#
# The image stays pinned by digest in ~/hermes/compose.yaml, as the build pins it. Each image update appends a line to
# /var/lib/hermes-vm/image-history: "<UTC time> <previous image@digest> <data backup path>".

# Runs as root in the Hermes VM through vm_sudo. Printed by a function rather than held in VAR=$(cat <<...),
# because macOS bash 3.2 mis-parses 'case' inside $(...).
_hermes_update_script() {
  cat <<'EOS'
set -u
REPO=nousresearch/hermes-agent
HOME_DIR=/home/hermes/hermes
BACKUPS=/var/backups/hermes-vm
HISTORY=/var/lib/hermes-vm/image-history
KEEP=3
u=$(id -u hermes)
run() { sudo -u hermes env XDG_RUNTIME_DIR=/run/user/$u DOCKER_HOST=unix:///run/user/$u/docker.sock "$@"; }
cd "$HOME_DIR" || { echo "No $HOME_DIR" >&2; exit 1; }

current_image() { sed -n 's/^    image: *\(nousresearch\/hermes-agent@sha256:[0-9a-f]*\).*/\1/p' compose.yaml | head -1; }
# The image carries no version label, so ask it: a throwaway container with no network and no volume. Its hermes
# wrapper starts as root and drops to the hermes user, which needs SETUID and SETGID; every other capability is dropped.
version_of() {
  run docker run --rm --network none --cap-drop ALL --cap-add SETUID --cap-add SETGID --security-opt no-new-privileges --entrypoint hermes "$1" --version 2>/dev/null |
    sed -n 's/^Hermes Agent \(v[^ ]*\)\( (\([^)]*\))\)\{0,1\}.*/\1 (\3)/p' | sed 's/ ()$//' | head -1
}
data_dir() { ls -d /home/hermes/.local/share/docker/volumes/*hermes-data/_data 2>/dev/null | head -1; }
pin() { sed -i "s#^\(    image: *\)nousresearch/hermes-agent@sha256:[0-9a-f]*#\1$1#" compose.yaml; }
healthy() {
  i=0
  while [ "$i" -lt 60 ]; do
    if [ -n "$(run docker compose ps -q --status running hermes 2>/dev/null)" ] &&
       run docker compose exec -T hermes hermes config get model.default >/dev/null 2>&1; then return 0; fi
    i=$((i + 1)); sleep 3
  done
  return 1
}
backup_data() {
  d=$(data_dir); [ -n "$d" ] || { echo "Couldn't find Hermes's data volume" >&2; return 1; }
  install -d -m 700 "$BACKUPS"
  need=$(du -sk "$d" | cut -f1); free=$(df -Pk "$BACKUPS" | awk 'NR==2 {print $4}')
  [ "$free" -gt $((need * 2)) ] || { echo "Not enough disk space for a backup (need ~${need} KB free x2, have ${free} KB)" >&2; return 1; }
  f="$BACKUPS/hermes-data-$(date -u +%Y%m%dT%H%M%SZ).tgz"
  tar --numeric-owner -czf "$f" -C "$d" . || return 1
  chmod 600 "$f"
  ls -1t "$BACKUPS"/hermes-data-*.tgz 2>/dev/null | tail -n +$((KEEP + 1)) | xargs -r rm -f
  echo "$f"
}

case "$ACTION" in
  check)
    cur=$(current_image)
    [ -n "$cur" ] || { echo "No pinned hermes-agent image in compose.yaml" >&2; exit 1; }
    ok=no
    for attempt in 1 2 3; do
      if run docker pull -q "$REPO:$TAG" >/dev/null 2>&1; then ok=yes; break; fi
      sleep $((attempt * 10))
    done
    [ "$ok" = yes ] || { echo "Couldn't pull $REPO:$TAG (network, Docker Hub, or the tag doesn't exist)" >&2; exit 1; }
    new=$(run docker image inspect --format '{{index .RepoDigests 0}}' "$REPO:$TAG")
    echo "CUR=$cur"
    echo "NEW=$new"
    echo "CURVER=$(version_of "$cur")"
    echo "NEWVER=$(version_of "$new")"
    ;;
  apply)
    cur=$(current_image)
    case "$NEW" in "$REPO"@sha256:*) ;; *) echo "Bad image reference: $NEW" >&2; exit 1 ;; esac
    run docker image inspect "$NEW" >/dev/null 2>&1 || { echo "$NEW isn't in the VM; run the check again" >&2; exit 1; }
    echo "Stopping Hermes for the backup"
    run docker compose stop hermes >/dev/null 2>&1 || true
    if ! f=$(backup_data); then
      run docker compose start hermes >/dev/null 2>&1 || true
      echo "Backup failed; nothing changed" >&2; exit 1
    fi
    echo "Data backed up to $f"
    cp -p compose.yaml compose.yaml.before-update
    pin "$NEW"
    install -d -m 755 /var/lib/hermes-vm
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $cur $f" >> "$HISTORY"
    echo "Starting Hermes on the new image"
    run docker compose up -d >/dev/null 2>&1
    if healthy; then
      echo "RESULT=updated"
    else
      echo "Hermes didn't come up healthy on the new image; switching back" >&2
      pin "$cur"
      run docker compose up -d >/dev/null 2>&1
      sed -i '$d' "$HISTORY"
      if healthy; then echo "RESULT=reverted"; else echo "RESULT=broken"; fi
      exit 1
    fi
    ;;
  rollback)
    [ -s "$HISTORY" ] || { echo "No previous image recorded; nothing to roll back to" >&2; exit 1; }
    last=$(tail -1 "$HISTORY"); prev=$(echo "$last" | awk '{print $2}'); f=$(echo "$last" | awk '{print $3}')
    run docker image inspect "$prev" >/dev/null 2>&1 || run docker pull -q "$prev" >/dev/null 2>&1 ||
      { echo "The previous image $prev isn't available any more" >&2; exit 1; }
    if [ "${RESTORE:-no}" = yes ]; then
      [ -f "$f" ] || { echo "Backup $f is missing; not restoring data" >&2; exit 1; }
      d=$(data_dir); [ -n "$d" ] || { echo "Couldn't find Hermes's data volume" >&2; exit 1; }
      run docker compose stop hermes >/dev/null 2>&1 || true
      find "$d" -mindepth 1 -delete && tar --numeric-owner -xzf "$f" -C "$d" || { echo "Restore failed" >&2; exit 1; }
      echo "Data restored from $f"
    fi
    pin "$prev"
    run docker compose up -d >/dev/null 2>&1
    sed -i '$d' "$HISTORY"
    if healthy; then echo "RESULT=rolledback"; else echo "RESULT=broken"; exit 1; fi
    ;;
  *) echo "Unknown action" >&2; exit 1 ;;
esac
EOS
}


# Ubuntu updates, run as root in either VM through vm_sudo. Uses the same apt options as provisioning (10-base.sh):
# --force-confold keeps our hardened config files when a package ships a new version of one.
_os_update_script() {
  cat <<'EOS'
set -u
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
install -d -m 750 /var/log/hermes-vm
LOG=/var/log/hermes-vm/os-update.log
pending() { apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null | grep '^Inst ' || true; }
# Package versions that need the rootless Docker daemon (a user service, which needrestart doesn't restart) restarted.
docker_versions() { dpkg-query -W -f='${Package}=${Version}\n' docker-ce docker-ce-rootless-extras containerd.io 2>/dev/null || true; }

case "$ACTION" in
  check)
    apt-get update >"$LOG" 2>&1 || { tail -20 "$LOG" >&2; echo "apt-get update failed (network or mirror)" >&2; exit 1; }
    p=$(pending)
    echo "PKGS=$(printf '%s' "$p" | grep -c .)"
    echo "SEC=$(printf '%s' "$p" | grep -c -- '-security')"
    echo "LIST=$(printf '%s\n' "$p" | awk 'NF {print $2}' | head -12 | tr '\n' ' ')"
    if [ -f /var/run/reboot-required ]; then echo "REBOOT=yes"; else echo "REBOOT=no"; fi
    ;;
  apply)
    before=$(docker_versions)
    {
      echo "=== $(date -u +%Y-%m-%dT%H:%M:%SZ) hermes-vm update"
      apt-get update &&
        apt-get -y -o Dpkg::Options::=--force-confold dist-upgrade &&
        apt-get -y autoremove --purge
    } >"$LOG" 2>&1 || { tail -30 "$LOG" >&2; echo "apt failed; full log in the VM at $LOG" >&2; exit 1; }
    echo "UPGRADED=$(grep -c '^Setting up ' "$LOG")"
    if [ -f /var/run/reboot-required ] || [ "$before" != "$(docker_versions)" ]; then echo "REBOOT=yes"; else echo "REBOOT=no"; fi
    ;;
  *) echo "Unknown action" >&2; exit 1 ;;
esac
EOS
}

_short() { printf '%s' "${1##*@sha256:}" | cut -c1-12; }
_flag_of() { if [ "$1" = router ]; then echo --router; fi; }
_field() { printf '%s\n' "$2" | sed -n "s/^$1=//p" | head -1; }   # _field NAME OUTPUT

# --- Ubuntu updates -----------------------------------------------------------------------------------------------

# _os_check ROLE : sets OS_PKGS OS_SEC OS_LIST OS_REBOOT for that VM
_os_check() {
  local out
  # shellcheck disable=SC2046
  out=$(vm_sudo $(_flag_of "$1") "ACTION=check; $(_os_update_script)" 2>&1) || {
    printf '%s\n' "$out" | sed 's/^/    /'; die "Couldn't check $(vm_name_of "$1") for updates"; }
  OS_PKGS=$(_field PKGS "$out"); OS_SEC=$(_field SEC "$out"); OS_LIST=$(_field LIST "$out"); OS_REBOOT=$(_field REBOOT "$out")
  [ -n "$OS_PKGS" ] || { printf '%s\n' "$out" | sed 's/^/    /'; die "Unexpected answer from $(vm_name_of "$1")"; }
}

_boot_id() { # _boot_id ROLE
  # shellcheck disable=SC2046
  vm_ssh $(_flag_of "$1") -o BatchMode=yes -o ConnectTimeout=5 "cat /proc/sys/kernel/random/boot_id" 2>/dev/null || true
}

# _reboot_vm ROLE : restart the guest and wait until it's back (a new boot ID, so we don't catch it on the way down)
_reboot_vm() {
  local role=$1 before now waited=0
  before=$(_boot_id "$role")
  info "Restarting $(vm_name_of "$role") to load the updates"
  # shellcheck disable=SC2046
  vm_sudo $(_flag_of "$role") "systemctl --no-block reboot" >/dev/null 2>&1 || true
  sleep 10
  while [ "$waited" -lt 240 ]; do
    now=$(_boot_id "$role")
    if [ -n "$now" ] && [ "$now" != "$before" ]; then ok "$(vm_name_of "$role") is back up"; return 0; fi
    sleep 5; waited=$((waited + 5))
  done
  return 1
}

# _os_apply ROLE
_os_apply() {
  local role=$1 out
  say "Ubuntu updates: $(vm_name_of "$role")"
  info "Running apt dist-upgrade (a few minutes; log in the VM at /var/log/hermes-vm/os-update.log)"
  # shellcheck disable=SC2046
  out=$(vm_sudo $(_flag_of "$role") "ACTION=apply; $(_os_update_script)" 2>&1) || {
    printf '%s\n' "$out" | sed 's/^/    /'; return 1; }
  ok "$(_field UPGRADED "$out") package(s) updated"
  if [ "$(_field REBOOT "$out")" = yes ]; then
    _reboot_vm "$role" || { warn "$(vm_name_of "$role") didn't come back within 4 minutes"; return 1; }
    if [ "$role" = hermes ]; then
      _check_hermes_isolation          # powers Hermes off and stops if it came back anywhere it shouldn't be
      vm_wait_ssh hermes || return 1
    fi
  else
    ok "No restart needed"
  fi
}

# --- Hermes's image -----------------------------------------------------------------------------------------------

# _image_check TAG : sets IMG_CUR IMG_NEW IMG_CURVER IMG_NEWVER
_image_check() {
  local out
  info "Pulling nousresearch/hermes-agent:$1 inside the VM; this can take a few minutes the first time."
  out=$(vm_sudo "ACTION=check TAG=$(printf '%q' "$1"); $(_hermes_update_script)" 2>&1) || {
    printf '%s\n' "$out" | sed 's/^/    /'; die "Couldn't check for a new Hermes image"; }
  IMG_CUR=$(_field CUR "$out"); IMG_NEW=$(_field NEW "$out")
  IMG_CURVER=$(_field CURVER "$out"); IMG_NEWVER=$(_field NEWVER "$out")
  [ -n "$IMG_CUR" ] && [ -n "$IMG_NEW" ] || { printf '%s\n' "$out" | sed 's/^/    /'; die "Unexpected answer from the VM"; }
}

# _image_apply TAG : 0 updated; 1 failed (Hermes is back on the previous image, or not running)
_image_apply() {
  local out rc=0 result
  say "Hermes image: ${IMG_CURVER:-?} -> ${IMG_NEWVER:-$(_short "$IMG_NEW")}"
  out=$(vm_sudo "ACTION=apply NEW=$(printf '%q' "$IMG_NEW"); $(_hermes_update_script)" 2>&1) || rc=$?
  printf '%s\n' "$out" | grep -v '^RESULT=' | sed 's/^/    /' || true
  result=$(_field RESULT "$out")
  if [ "$result" = updated ]; then
    ok "Hermes updated to ${IMG_NEWVER:-$(_short "$IMG_NEW")}"
    if [ "$1" != "$HERMES_TAG" ]; then HERMES_TAG=$1; save_config; fi
    return 0
  fi
  if [ "$result" = reverted ]; then warn "The new image didn't start cleanly, so Hermes is back on the previous one"
  else warn "The image update didn't complete (exit $rc); Hermes may not be running"; fi
  return 1
}

_image_rollback() {
  load_config; _require_vm
  if ! vm_running hermes || ! vm_locked hermes; then die "Hermes isn't running. Start it first: ./hermes-vm.sh start"; fi
  say "Roll back Hermes to the image used before the last image update"
  local restore=no out
  if no_default "Also restore Hermes's data (config, memory, sessions) from the backup taken before that update?
    Anything Hermes saved since then would be lost"; then restore=yes; fi
  out=$(vm_sudo "ACTION=rollback RESTORE=$restore; $(_hermes_update_script)" 2>&1) || {
    printf '%s\n' "$out" | sed 's/^/    /'
    die "Rollback didn't complete. Check: ./hermes-vm.sh ssh, then: sudo machinectl shell hermes@ and docker compose ps"
  }
  printf '%s\n' "$out" | grep -v '^RESULT=' | sed 's/^/    /' || true
  ok "Hermes is back on the previous image"
  _health_report || _health_failed nosnapshot
}

# --- The pre-update snapshot --------------------------------------------------------------------------------------

_has_pre_update() { vm_snapshots hermes | grep -qx pre-update && vm_snapshots router | grep -qx pre-update; }

_pre_update_snapshot() {
  local model
  model=$(_hermes_model_get)
  say "Snapshot before updating"
  info "Both VMs shut down for a minute: a powered-off snapshot holds no memory image, so nothing from Hermes's"
  info "RAM (keys, tokens) is written to the Mac. Replaces the previous 'pre-update' snapshot."
  vm_stop hermes
  vm_stop router
  _snapshot router pre-update
  _snapshot hermes pre-update
  ok "Snapshots taken: 'pre-update' on both VMs (./hermes-vm.sh update --revert)"
  # Come back on the same model without asking again.
  if [ -n "$model" ] && _ollama_models | cut -f1 | grep -qxF "$model"; then HERMES_VM_MODEL=$model cmd_start
  else cmd_start; fi
}

_revert_to_pre_update() {
  local role
  say "Reverting both VMs to 'pre-update'"
  vm_stop hermes
  vm_stop router
  for role in router hermes; do
    vm_clear_stale_locks "$role"
    "$VMRUN" -T fusion revertToSnapshot "$(vmx_path "$role")" pre-update || die "Couldn't revert $(vm_name_of "$role")"
    vm_clear_stale_locks "$role"
  done
  ok "Both VMs are back to how they were before the update"
  cmd_start
}

_os_revert() {
  load_config; _require_vm
  _has_pre_update || die "There's no 'pre-update' snapshot on both VMs; nothing to revert to"
  say "Revert to the snapshot taken before the last update"
  warn "This rolls BOTH VMs' disks back: Ubuntu packages, Hermes's image, and Hermes's data."
  warn "Anything Hermes saved since that update (memory, sessions, config) is lost."
  no_default "Revert now?" || { info "Nothing changed."; return 0; }
  _revert_to_pre_update
  _health_report || _health_failed nosnapshot
}

# --- Security health check ----------------------------------------------------------------------------------------

_hresult() { # same output format as the guest checks
  case "$2" in
    pass) printf '    %sPASS%s  %-46s %s\n' "$GRN" "$X" "$1" "${3-}" ;;
    *)    printf '    %sFAIL%s  %-46s %s\n' "$RED" "$X" "$1" "${3-}" ;;
  esac
}

# _host_health : the Mac's side of the boundary. Returns the number of failures.
_host_health() {
  local f=0 hv rv n anchor
  echo; echo "  Mac and VMware"
  hv=$(vmx_path hermes); rv=$(vmx_path router)
  if grep -iqE '^ethernet[0-9]+\.bsdname' "$hv" "$rv"; then _hresult "No VM adapter bridged to a Mac interface" fail; f=$((f + 1))
  else _hresult "No VM adapter bridged to a Mac interface" pass; fi
  n=$(grep -ciE '^ethernet[0-9]+\.present = "true"' "$hv" || true)
  if [ "$n" = 1 ] && grep -iq "^ethernet0\.vnet = \"$FUSION_VMNET\"" "$hv" && grep -iq '^ethernet0\.connectionType = "custom"' "$hv"; then
    _hresult "Hermes: one adapter, on $FUSION_VMNET only" pass
  else _hresult "Hermes: one adapter, on $FUSION_VMNET only" fail "$n adapter(s); check $hv"; f=$((f + 1)); fi
  if ifconfig 2>/dev/null | awk '/inet /{print $2}' | grep -q "^${VM_SUBNET%.*}\."; then
    _hresult "Mac has no address on the Hermes network" fail "untick 'Connect Macs' for $FUSION_VMNET"; f=$((f + 1))
  else _hresult "Mac has no address on the Hermes network" pass; fi
  anchor=$(sudo pfctl -a "$PF_ANCHOR_NAME" -sr 2>/dev/null | grep -c '^block' || true)
  if [ "${anchor:-0}" -gt 0 ]; then _hresult "Mac firewall (pf) rules loaded" pass "$anchor block rules"
  else _hresult "Mac firewall (pf) rules loaded" fail "none in $PF_ANCHOR_NAME; run ./hermes-vm.sh host"; f=$((f + 1)); fi
  return "$f"
}

# _guest_health ROLE : copies health-guest.sh in, runs it as root, removes it. Returns its failure count.
_guest_health() {
  local role=$1 rc=0
  echo; printf '  %s%s%s\n' "$B" "$(vm_name_of "$role")" "$X"
  # shellcheck disable=SC2046
  vm_scp $(_flag_of "$role") "$REPO/guest/health-guest.sh" /tmp/hermes-health.sh || { warn "Couldn't copy the check in"; return 1; }
  # shellcheck disable=SC2046
  vm_sudo $(_flag_of "$role") "ROLE=$role ADMIN_USER='$ADMIN_USER' HERMES_IP='$HERMES_IP' bash /tmp/hermes-health.sh" || rc=$?
  # shellcheck disable=SC2046
  vm_ssh $(_flag_of "$role") -o BatchMode=yes "rm -f /tmp/hermes-health.sh" || true
  return "$rc"
}

# _health_report : everything, then a one-line verdict. Returns the total number of failures (capped at 255).
_health_report() {
  local total=0 rc
  { vm_running hermes && vm_running router; } || cmd_start
  say "Security health check"
  info "Each VM's hardening (SSH, kernel, firewall, accounts, and Hermes's container), the Mac's side, then the"
  info "isolation tests from 'verify'."
  rc=0; _guest_health router || rc=$?; total=$((total + rc))
  rc=0; _guest_health hermes || rc=$?; total=$((total + rc))
  rc=0; _host_health || rc=$?; total=$((total + rc))
  rc=0; _isolation_tests || rc=$?; total=$((total + rc))
  [ "$total" -gt 255 ] && total=255
  echo
  if [ "$total" -eq 0 ]; then ok "Health check passed: patched, hardened and isolated"; else warn "Health check: $total failure(s)"; fi
  return "$total"
}

# _health_failed [nosnapshot] : power Hermes off; offer the pre-update snapshot when there is one
_health_failed() {
  "$VMRUN" -T fusion stop "$(vmx_path hermes)" hard >/dev/null 2>&1 || true
  warn "SECURITY: Hermes has been powered off because the health check failed (FAIL lines above)."
  warn "The router is still running; it's the boundary and holds no secrets."
  if [ "${1:-}" != nosnapshot ] && _has_pre_update; then
    info "The 'pre-update' snapshot has both VMs as they were before this update (anything Hermes saved since is lost)."
    if yes_default "Revert both VMs to it now?"; then
      _revert_to_pre_update
      if ! _health_report; then
        "$VMRUN" -T fusion stop "$(vmx_path hermes)" hard >/dev/null 2>&1 || true
        die "Still failing after the revert, so this update isn't the cause. Hermes is powered off again.
    Look at the FAIL lines above; once fixed: ./hermes-vm.sh start && ./hermes-vm.sh health"
      fi
      die "Reverted: both VMs are as they were before the update, and the health check passes.
    The update is NOT applied. Check the FAIL lines above before trying again."
    fi
    die "Hermes stays off. When you're ready:
      ./hermes-vm.sh update --revert   back to the pre-update snapshot
      ./hermes-vm.sh start, then ./hermes-vm.sh health   if you've fixed the cause by hand"
  fi
  die "Hermes stays off. Fix the FAIL lines above, then: ./hermes-vm.sh start && ./hermes-vm.sh health"
}

cmd_health() {
  load_config; _require_vm; ensure_agent_key
  vm_locked hermes || die "Hermes isn't locked down yet. Run: ./hermes-vm.sh lockdown"
  _health_report && return 0
  if yes_default "Power Hermes off until this is sorted?"; then
    "$VMRUN" -T fusion stop "$(vmx_path hermes)" hard >/dev/null 2>&1 || true
    warn "Hermes powered off. ./hermes-vm.sh update --revert goes back to the last pre-update snapshot, if that's the cause."
  fi
  exit 1
}

# --- update -------------------------------------------------------------------------------------------------------

cmd_update() {
  local mode=all tag="" a
  for a in "$@"; do
    case "$a" in
      --rollback)   _image_rollback; return ;;
      --revert)     _os_revert; return ;;
      --os-only)    mode=os ;;
      --image-only) mode=image ;;
      -*)           die "Unknown option: $a  (see ./hermes-vm.sh help)" ;;
      *)            tag=$a ;;
    esac
  done
  [ "$mode" = os ] && [ -n "$tag" ] && die "--os-only doesn't take an image tag"

  load_config; _require_vm; ensure_agent_key
  vm_locked hermes || die "Hermes isn't locked down yet. Run: ./hermes-vm.sh"
  if ! vm_running hermes || ! vm_running router; then die "Hermes isn't running. Start it first: ./hermes-vm.sh start"; fi
  tag=${tag:-$HERMES_TAG}

  local r_pkgs=0 r_sec=0 r_reboot=no r_list="" h_pkgs=0 h_sec=0 h_reboot=no h_list="" need_os=no need_img=no
  say "Checking for updates"
  if [ "$mode" != image ]; then
    _os_check router; r_pkgs=$OS_PKGS; r_sec=$OS_SEC; r_reboot=$OS_REBOOT; r_list=$OS_LIST
    _os_check hermes; h_pkgs=$OS_PKGS; h_sec=$OS_SEC; h_reboot=$OS_REBOOT; h_list=$OS_LIST
    info "Router: $r_pkgs package(s) to update ($r_sec security)$([ "$r_reboot" = yes ] && echo ', restart pending')"
    [ "$r_pkgs" -gt 0 ] && info "        $r_list"
    info "Hermes: $h_pkgs package(s) to update ($h_sec security)$([ "$h_reboot" = yes ] && echo ', restart pending')"
    [ "$h_pkgs" -gt 0 ] && info "        $h_list"
    if [ "$r_pkgs" -gt 0 ] || [ "$h_pkgs" -gt 0 ] || [ "$r_reboot" = yes ] || [ "$h_reboot" = yes ]; then need_os=yes; fi
  fi
  if [ "$mode" != os ]; then
    _image_check "$tag"
    if [ "$IMG_CUR" = "$IMG_NEW" ]; then info "Image:  up to date (${IMG_CURVER:-version unknown}, $(_short "$IMG_CUR"))"
    else
      info "Image:  ${IMG_CURVER:-version unknown} ($(_short "$IMG_CUR")) -> ${IMG_NEWVER:-version unknown} ($(_short "$IMG_NEW"))"
      need_img=yes
    fi
  fi

  if [ "$need_os" = no ] && [ "$need_img" = no ]; then
    ok "Everything is up to date"
    _health_report || _health_failed nosnapshot
    return 0
  fi

  echo
  info "Plan: shut both VMs down and snapshot them ('pre-update'), start them,"
  [ "$need_os" = yes ]  && info "      apply Ubuntu updates (router first, then Hermes; each restarts if it needs to),"
  [ "$need_img" = yes ] && info "      back up Hermes's data and switch to the new image,"
  info "      then run the security health check. If it fails, Hermes is powered off and you're offered the snapshot."
  info "Hermes is offline for roughly 5-10 minutes."
  yes_default "Update now?" || { info "Nothing changed."; return 0; }

  _pre_update_snapshot

  local problems=""
  if [ "$need_os" = yes ]; then
    _os_apply router || problems="$problems router-os"
    _os_apply hermes || problems="$problems hermes-os"
  fi
  if [ "$need_img" = yes ]; then
    _image_apply "$tag" || problems="$problems image"
  fi
  [ -z "$problems" ] || warn "Some steps didn't complete:$problems (details above). Checking security anyway."

  _health_report || _health_failed
  if [ -n "$problems" ]; then
    warn "Secure, but not fully updated:$problems. Re-run ./hermes-vm.sh update, or ./hermes-vm.sh update --revert"
    return 1
  fi
  say "Updated"
  info "The 'pre-update' snapshot stays until the next update: ./hermes-vm.sh update --revert"
  [ "$need_img" = yes ] && info "Start a fresh session in Discord (/new) to pick up any new Hermes behaviour."
  return 0
}
