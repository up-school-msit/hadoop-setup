#!/usr/bin/env bash
# Hadoop 3-node cluster setup helper.
# Usage: ./setup.sh <init|config> [options]
#   init    Step 2: install Java 17, download + verify Hadoop, install to $HADOOP_HOME, set environment
#   config  Step 3: copy configs/*.xml + workers into Hadoop's conf dir, filling in the paths
set -euo pipefail

# ---- Settings (override from the environment, e.g. YARN_MEM=1536 ./setup.sh config) ----
HADOOP_VERSION="${HADOOP_VERSION:-3.5.0}"
HADOOP_HOME="${HADOOP_HOME:-/opt/hadoop}"
DATA_DIR="${DATA_DIR:-/var/lib/hadoop}"
HADOOP_USER="${HADOOP_USER:-hadoop}"
MASTER_HOST="${MASTER_HOST:-hadoopmaster}"
YARN_MEM="${YARN_MEM:-2048}"          # use 1536 if workers have only 2 GB RAM
HEAP_MAX="${HEAP_MAX:-512m}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_SRC="${CONFIG_SRC:-$SCRIPT_DIR/configs}"

log() { printf '\033[1;32m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

check_user() {
  [ "$(id -un)" = "$HADOOP_USER" ] || die "Run as user '$HADOOP_USER' (you are '$(id -un)')."
  sudo -v || die "sudo is required."
}

# ---------------------------------------------------------------------------
# init: Step 2
# ---------------------------------------------------------------------------
cmd_init() {
  check_user
  local arch file url
  arch="$(dpkg --print-architecture)"

  log "Syncing system clock (apt rejects repos if the VM clock is behind)"
  sudo timedatectl set-timezone Asia/Phnom_Penh 2>/dev/null || true
  sudo timedatectl set-ntp true 2>/dev/null || true
  sudo systemctl restart systemd-timesyncd 2>/dev/null || true
  for _ in $(seq 1 30); do
    [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ] && break
    sleep 2
  done
  date

  log "Installing Java 17 and tools"
  sudo apt-get update
  sudo DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y openjdk-17-jdk-headless wget nano \
    || die "apt failed. Try: sudo add-apt-repository universe"

  case "$arch" in
    arm64) file="hadoop-${HADOOP_VERSION}-aarch64.tar.gz" ;;
    amd64) file="hadoop-${HADOOP_VERSION}.tar.gz" ;;
    *) die "Unsupported architecture: $arch" ;;
  esac
  url="https://downloads.apache.org/hadoop/common/hadoop-${HADOOP_VERSION}"

  if [ -x "$HADOOP_HOME/bin/hadoop" ]; then
    log "Hadoop already installed at $HADOOP_HOME, skipping download"
  else
    log "Downloading $file"
    cd "$HOME"
    [ -f "$file" ] || wget "$url/$file"
    wget -q -O "$file.sha512" "$url/$file.sha512"
    log "Verifying checksum"
    [ "$(sha512sum "$file" | cut -d' ' -f1)" = "$(awk '{print $NF}' "$file.sha512")" ] \
      || die "Checksum MISMATCH. Delete $HOME/$file and run again."
    echo "checksum OK"

    log "Installing to $HADOOP_HOME"
    sudo mkdir -p "$HADOOP_HOME"
    sudo tar -xzf "$file" -C "$HADOOP_HOME" --strip-components=1
  fi

  sudo mkdir -p "$DATA_DIR"/{namenode,datanode,tmp}
  sudo chown -R "$HADOOP_USER:$HADOOP_USER" "$HADOOP_HOME" "$DATA_DIR"

  log "Setting environment"
  sudo tee /etc/profile.d/hadoop.sh >/dev/null <<EOF
export HADOOP_HOME=$HADOOP_HOME
export HADOOP_CONF_DIR=\$HADOOP_HOME/etc/hadoop
export PATH=\$PATH:\$HADOOP_HOME/bin:\$HADOOP_HOME/sbin
EOF

  local envfile="$HADOOP_HOME/etc/hadoop/hadoop-env.sh"
  if ! grep -q '^# --- setup.sh ---' "$envfile"; then
    cat >> "$envfile" <<EOF
# --- setup.sh ---
export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-$arch
export HADOOP_HEAPSIZE_MAX=$HEAP_MAX
EOF
  fi

  # shellcheck disable=SC1091
  source /etc/profile.d/hadoop.sh
  log "Done. Version check:"
  hadoop version | head -n 1
}

# ---------------------------------------------------------------------------
# config: Step 3
# ---------------------------------------------------------------------------
cmd_config() {
  check_user
  [ -d "$CONFIG_SRC" ] || die "Config folder not found: $CONFIG_SRC"
  local dest="$HADOOP_HOME/etc/hadoop"
  [ -d "$dest" ] || die "$dest not found. Run './setup.sh init' first."

  log "Copying configs from $CONFIG_SRC to $dest"
  local f name
  for f in "$CONFIG_SRC"/*.xml "$CONFIG_SRC"/workers; do
    [ -f "$f" ] || continue
    name="$(basename "$f")"
    sed -e "s|@HADOOP_HOME@|$HADOOP_HOME|g" \
        -e "s|@DATA_DIR@|$DATA_DIR|g" \
        -e "s|@MASTER_HOST@|$MASTER_HOST|g" \
        -e "s|@YARN_MEM@|$YARN_MEM|g" \
        "$f" > "$dest/$name"
    echo "  $name"
  done

  if grep -l '@[A-Z_]*@' "$dest"/*.xml "$dest/workers" 2>/dev/null; then
    die "Unreplaced @PLACEHOLDER@ left in the files above."
  fi
  log "Config done (YARN memory ${YARN_MEM} MB, master ${MASTER_HOST})"
}

# ---------------------------------------------------------------------------
# hosts: Step 4a (run on the master BEFORE cloning)
# ---------------------------------------------------------------------------
HOSTS_BEGIN="# BEGIN hadoop-setup"
HOSTS_END="# END hadoop-setup"

confirm() { # confirm "question"; auto-no when not interactive
  [ -t 0 ] || return 1
  read -r -p "$1 [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]]
}

cmd_hosts() {
  check_user
  local src="$CONFIG_SRC/hosts"
  [ -f "$src" ] || die "Not found: $src"

  log "Disabling cloud-init (so it does not overwrite network settings)"
  sudo touch /etc/cloud/cloud-init.disabled

  log "Updating /etc/hosts"
  sudo sed -i -e '/^127\.0\.1\.1/d' -e "/^$HOSTS_BEGIN/,/^$HOSTS_END/d" /etc/hosts
  { echo "$HOSTS_BEGIN"; cat "$src"; echo "$HOSTS_END"; } | sudo tee -a /etc/hosts >/dev/null
  cat /etc/hosts

  log "Hosts done. Next: power off, clone the VM in UTM, then run './setup.sh network <role>' on each VM."
  if confirm "Power off now?"; then sudo poweroff; fi
}

# ---------------------------------------------------------------------------
# network: Step 4b (run on each VM's UTM console after cloning)
#   ./setup.sh network master|slave1|slave2
# ---------------------------------------------------------------------------
cmd_network() {
  check_user
  local role="${1:-}" name ip gw nic
  case "$role" in
    master) name="hadoopmaster" ;;
    slave1) name="hadoopslave1" ;;
    slave2) name="hadoopslave2" ;;
    *) die "Usage: $0 network <master|slave1|slave2>" ;;
  esac

  [ -f "$CONFIG_SRC/hosts" ]       || die "Not found: $CONFIG_SRC/hosts"
  [ -f "$CONFIG_SRC/netplan.yaml" ] || die "Not found: $CONFIG_SRC/netplan.yaml"
  ip="$(awk -v n="$name" '$2==n {print $1; exit}' "$CONFIG_SRC/hosts")"
  [ -n "$ip" ] || die "No IP for $name in configs/hosts"

  gw="$(ip -4 route show default | awk '{print $3; exit}')"
  nic="$(ip -4 route show default | awk '{print $5; exit}')"
  if [ -z "$gw" ] || [ -z "$nic" ]; then
    # Already on a static config or no DHCP lease: fall back to the first non-lo NIC
    nic="${NIC:-$(ip -o link show | awk -F': ' '$2!="lo"{print $2; exit}')}"
    gw="${GW:-${ip%.*}.1}"
    echo "No default route found, using NIC=$nic GW=$gw (override with NIC=... GW=...)"
  fi
  [ -n "$nic" ] && [ -n "$gw" ] || die "Could not determine NIC/gateway. Set NIC=... GW=..."
  log "$name  ip=$ip  gw=$gw  nic=$nic"

  sudo hostnamectl set-hostname "$name"

  log "Writing /etc/netplan/01-hadoop.yaml"
  sudo mkdir -p /root/netplan-old
  for f in /etc/netplan/*.yaml; do
    [ -e "$f" ] || continue
    [ "$(basename "$f")" = "01-hadoop.yaml" ] && continue
    sudo mv "$f" /root/netplan-old/
  done
  sed -e "s|@NIC@|$nic|g" -e "s|@IP@|$ip|g" -e "s|@GW@|$gw|g" \
      "$CONFIG_SRC/netplan.yaml" | sudo tee /etc/netplan/01-hadoop.yaml >/dev/null
  sudo chmod 600 /etc/netplan/01-hadoop.yaml

  if [ "$role" != "master" ]; then
    log "Giving this clone its own SSH host keys and machine-id"
    sudo rm -f /etc/ssh/ssh_host_* /etc/machine-id
    sudo ssh-keygen -A
    sudo systemd-machine-id-setup
  fi

  log "Network done for $name ($ip)."
  if confirm "Reboot now?"; then sudo reboot; else echo "Run 'sudo reboot' to apply."; fi
}

# ---------------------------------------------------------------------------
# check: Step 4c (run on the master after all VMs are up)
# ---------------------------------------------------------------------------
cmd_check() {
  local h bad=0
  log "Hostname: $(hostname)"
  log "Hadoop lines in /etc/hosts:"
  grep -E 'hadoop' /etc/hosts
  grep -q '^127\.0\.1\.1' /etc/hosts && { echo "WARNING: 127.0.1.1 present, master will only listen on itself"; bad=1; }

  for h in $(awk '{print $2}' "$CONFIG_SRC/hosts") archive.ubuntu.com; do
    if ping -c 2 -W 2 "$h" >/dev/null 2>&1; then echo "  ping $h: OK"
    else echo "  ping $h: FAILED"; bad=1; fi
  done
  [ "$bad" -eq 0 ] && log "All checks passed" || die "Some checks failed"
}

# ---------------------------------------------------------------------------
# Cluster commands (Steps 5 and 6): run on the master only
# ---------------------------------------------------------------------------
export PATH="$PATH:$HADOOP_HOME/bin:$HADOOP_HOME/sbin"

all_nodes()    { awk 'NF {print $2}' "$CONFIG_SRC/hosts"; }
worker_nodes() { awk 'NF' "$CONFIG_SRC/workers"; }

require_master() {
  check_user
  [ "$(hostname)" = "$MASTER_HOST" ] || die "Run this on $MASTER_HOST (this is $(hostname))."
  [ -x "$HADOOP_HOME/bin/hdfs" ] || die "Hadoop not found in $HADOOP_HOME. Run './setup.sh init' first."
}

is_formatted() { [ -d "$DATA_DIR/namenode/current" ]; }

# ssh: Step 5, passwordless login from the master to every node (incl. itself)
cmd_ssh() {
  require_master
  [ -f "$HOME/.ssh/id_ed25519" ] || { log "Creating SSH key"; ssh-keygen -t ed25519 -N "" -f "$HOME/.ssh/id_ed25519"; }

  local h
  for h in $(all_nodes); do
    if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new "$h" true 2>/dev/null; then
      echo "  $h: already works"
    else
      log "Copying key to $h (enter the $HADOOP_USER password)"
      ssh-copy-id -o StrictHostKeyChecking=accept-new "$HADOOP_USER@$h" || die "ssh-copy-id to $h failed"
    fi
  done

  log "Testing passwordless login"
  for h in $(all_nodes); do
    printf '  %s -> ' "$h"
    ssh -o BatchMode=yes "$h" hostname || die "Passwordless login to $h failed"
  done
}

# format: Step 6. Refuses to erase existing HDFS data unless --force.
cmd_format() {
  require_master
  local force=0
  [ "${1:-}" = "--force" ] && force=1

  if is_formatted && [ "$force" -eq 0 ]; then
    die "HDFS is already formatted. Formatting again ERASES all HDFS data. Use './setup.sh format --force' if you really want that."
  fi

  if [ "$force" -eq 1 ]; then
    log "FORCE: stopping Hadoop and wiping old HDFS data on every node"
    stop-yarn.sh 2>/dev/null || true
    stop-dfs.sh 2>/dev/null || true
    rm -rf "${DATA_DIR:?}/namenode/"* "${DATA_DIR:?}/datanode/"*
    local h
    for h in $(worker_nodes); do
      ssh "$h" "rm -rf '${DATA_DIR:?}/datanode/'*" || die "Could not clear datanode data on $h"
    done
  fi

  log "Formatting HDFS"
  hdfs namenode -format -nonInteractive 2>&1 | tee /tmp/hdfs-format.log | tail -n 5
  grep -q 'successfully formatted' /tmp/hdfs-format.log || die "Format failed, see /tmp/hdfs-format.log"
}

show_jps() {
  local h
  for h in $(all_nodes); do echo "== $h"; ssh "$h" jps | grep -v Jps; done
}

cmd_start() {
  require_master
  is_formatted || die "HDFS is not formatted. Run './setup.sh format' first."
  log "Starting HDFS and YARN"
  start-dfs.sh
  start-yarn.sh
  show_jps
}

cmd_stop() {
  require_master
  log "Stopping YARN and HDFS"
  stop-yarn.sh
  stop-dfs.sh
}

# test: confirm both workers joined, then run wordcount
cmd_test() {
  require_master
  local want live nodes i jar
  want="$(worker_nodes | wc -l | tr -d ' ')"

  log "Waiting for HDFS to leave safe mode"
  hdfs dfsadmin -safemode wait

  log "Waiting for $want DataNodes and $want NodeManagers"
  for i in $(seq 1 30); do
    live="$(hdfs dfsadmin -report 2>/dev/null | sed -n 's/^Live datanodes (\([0-9]*\)).*/\1/p')"
    nodes="$(yarn node -list 2>/dev/null | grep -c RUNNING || true)"
    [ "${live:-0}" -ge "$want" ] && [ "${nodes:-0}" -ge "$want" ] && break
    sleep 2
  done
  echo "  Live datanodes: ${live:-0}/$want   Running NodeManagers: ${nodes:-0}/$want"
  [ "${live:-0}" -ge "$want" ] || die "Not all DataNodes joined. See Troubleshooting: check 'grep hadoop /etc/hosts' on every VM."
  [ "${nodes:-0}" -ge "$want" ] || die "Not all NodeManagers joined. Check 'yarn node -list'."

  log "Running wordcount"
  jar="$(ls "$HADOOP_HOME"/share/hadoop/mapreduce/hadoop-mapreduce-examples-*.jar | head -n 1)"
  hdfs dfs -mkdir -p "/user/$HADOOP_USER/input"
  hdfs dfs -put -f "$HADOOP_HOME"/etc/hadoop/*.xml input
  hdfs dfs -rm -r -f output >/dev/null
  hadoop jar "$jar" wordcount input output
  log "Result (first lines):"
  hdfs dfs -cat 'output/part-r-*' | head
  log "Test passed. Web pages: http://$(awk -v n="$MASTER_HOST" '$2==n {print $1}' "$CONFIG_SRC/hosts"):9870 (HDFS), :8088 (YARN)"
}

# cluster: everything from SSH to a working test, in order
cmd_cluster() {
  cmd_ssh
  if is_formatted; then log "HDFS already formatted, skipping format"; else cmd_format; fi
  cmd_start
  cmd_test
}

usage() {
  cat <<EOF
Usage: $0 <command>
Setup (per VM):
  init                       Install Java 17 + Hadoop ${HADOOP_VERSION} to ${HADOOP_HOME}, set environment
  config                     Copy configs/ into ${HADOOP_HOME}/etc/hadoop with paths filled in
  hosts                      Write /etc/hosts from configs/hosts (run on master before cloning)
  network <master|slave1|slave2>
                             Set hostname + static IP from configs/netplan.yaml (run on each VM console)
Cluster (run on ${MASTER_HOST}):
  check                      Ping all nodes and the internet
  ssh                        Passwordless SSH from the master to every node
  format [--force]           Format HDFS (refuses if data exists; --force erases it)
  start | stop               Start or stop HDFS + YARN on all nodes
  test                       Check both workers joined, then run wordcount
  cluster                    ssh + format (if needed) + start + test
EOF
}

case "${1:-}" in
  init)    cmd_init ;;
  config)  cmd_config ;;
  hosts)   cmd_hosts ;;
  network) shift; cmd_network "$@" ;;
  check)   cmd_check ;;
  ssh)     cmd_ssh ;;
  format)  shift; cmd_format "$@" ;;
  start)   cmd_start ;;
  stop)    cmd_stop ;;
  test)    cmd_test ;;
  cluster) cmd_cluster ;;
  *)       usage; exit 1 ;;
esac
