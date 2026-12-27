# Hadoop 3-node cluster: setup guide

Three Ubuntu Server VMs (UTM) become one Hadoop 3.5.0 cluster using `hadoop-setup/setup.sh`.

| VM | Hostname | IP | Role | `network` argument |
|---|---|---|---|---|
| 1 | `hadoopmaster` | 192.168.64.3 | NameNode, ResourceManager | `master` |
| 2 | `hadoopslave1` | 192.168.64.5 | DataNode, NodeManager | `slave1` |
| 3 | `hadoopslave2` | 192.168.64.7 | DataNode, NodeManager | `slave2` |

Names and IPs come from `hadoop-setup/configs/hosts`. Edit that one file if yours differ.

## Before you start

- Every VM runs Ubuntu Server with the user `hadoop` (the script refuses any other user), has internet, and has its own MAC address.
- Do the steps on all three VMs. Master first is easiest, but the order does not matter until step 4.
- Each VM's current IP: run `ip -4 addr show` on its UTM console.

## Step 0: Get the project onto each VM (all 3 VMs)

Replace `<REPO-URL>` with your repository. Use the folder that contains `setup.sh` and `configs/`.

```bash
sudo apt install -y git
sudo git clone <REPO-URL> /opt/hadoop-setup
sudo chown -R hadoop:hadoop /opt/hadoop-setup
cd /opt/hadoop-setup
chmod +x setup.sh
```

If the repository root is the `midterm` folder, run `cd /opt/hadoop-setup/hadoop-setup` instead.

To update later: `cd /opt/hadoop-setup && git pull`.

No git? From your Mac: `scp -r hadoop-setup hadoop@<VM-IP>:/tmp/` then on the VM `sudo mv /tmp/hadoop-setup /opt/ && sudo chown -R hadoop:hadoop /opt/hadoop-setup`.

All commands below run from `/opt/hadoop-setup` as the `hadoop` user.

## Step 1: Hadoop Master (`hadoopmaster`)

```bash
cd /opt/hadoop-setup
./setup.sh init
./setup.sh config
./setup.sh hosts
./setup.sh network master
```

| Command | What it does | Expect |
|---|---|---|
| `init` | Installs Java 17 and Hadoop, sets the environment | Takes a few minutes. Ends with `Hadoop 3.5.0` |
| `config` | Copies `configs/*.xml` and `workers` into Hadoop | Lists 5 files, then `Config done` |
| `hosts` | Writes `/etc/hosts`, removes the `127.0.1.1` line | Answer `n` to "Power off now?" |
| `network master` | Sets hostname and static IP | Answer `y` to "Reboot now?" |

If the VM's current IP is not 192.168.64.3, the address changes at the reboot and an SSH session drops. Run `network` from the UTM console in that case.

## Step 2: Hadoop Worker1 (`hadoopslave1`)

```bash
cd /opt/hadoop-setup
./setup.sh init
./setup.sh config
./setup.sh hosts
./setup.sh network slave1
```

Same answers as the master: `n` to power off, `y` to reboot. `network` on a slave also generates new SSH host keys and a new machine-id.

## Step 3: Hadoop Worker2 (`hadoopslave2`)

```bash
cd /opt/hadoop-setup
./setup.sh init
./setup.sh config
./setup.sh hosts
./setup.sh network slave2
```

## Step 4: Start the cluster (on the Master only)

Wait until all three VMs have rebooted.

```bash
cd /opt/hadoop-setup
./setup.sh check
./setup.sh cluster
```

- `check` pings `hadoopmaster`, `hadoopslave1`, `hadoopslave2` and `archive.ubuntu.com`. All must print `OK`. Do not continue if one fails.
- `cluster` runs these in order:
  1. `ssh`: asks for the `hadoop` password once per node (3 times) and installs the key.
  2. `format`: formats HDFS, skipped if already formatted.
  3. `start`: starts HDFS and YARN, then lists `jps` per node.
  4. `test`: waits for the workers, then runs wordcount.
- Success: `Live datanodes: 2/2`, `Running NodeManagers: 2/2`, `Test passed`.

Expected `jps` output:

| VM | Processes |
|---|---|
| hadoopmaster | NameNode, SecondaryNameNode, ResourceManager |
| hadoopslave1 | DataNode, NodeManager |
| hadoopslave2 | DataNode, NodeManager |

Web pages (open from your Mac): HDFS `http://192.168.64.3:9870`, YARN `http://192.168.64.3:8088`.
Links inside those pages use VM names. To make them work, run on your Mac:

```bash
printf '192.168.64.3 hadoopmaster\n192.168.64.5 hadoopslave1\n192.168.64.7 hadoopslave2\n' | sudo tee -a /etc/hosts
```

## Daily use (on the Master)

```bash
cd /opt/hadoop-setup
./setup.sh start     # after the VMs boot
./setup.sh stop      # before shutting the VMs down
./setup.sh test      # check workers joined + run wordcount
```

Hadoop does not start by itself after a reboot.

## Command reference

| Command | Run on | Purpose |
|---|---|---|
| `init` | each VM | Java 17, Hadoop download + checksum, install to `/opt/hadoop`, environment |
| `config` | each VM | Copy configs into `/opt/hadoop/etc/hadoop`, filling in paths. Override with `YARN_MEM=1536 ./setup.sh config` for 2 GB workers |
| `hosts` | each VM | `/etc/hosts` from `configs/hosts`, disable cloud-init |
| `network <role>` | each VM | Hostname + static IP from `configs/netplan.yaml` |
| `check` | master | Ping all nodes and the internet |
| `ssh` | master | Passwordless SSH to every node |
| `format [--force]` | master | Format HDFS. Refuses if data exists. `--force` **erases all HDFS data** |
| `start` / `stop` | master | Start or stop HDFS + YARN on all nodes |
| `test` | master | Verify workers joined, run wordcount |
| `cluster` | master | `ssh` + `format` (if needed) + `start` + `test` |

All commands can be re-run safely, except `format --force`.

## Project layout

```
hadoop-setup/
  setup.sh
  configs/
    core-site.xml  hdfs-site.xml  yarn-site.xml  mapred-site.xml   # @PLACEHOLDERS@ filled by `config`
    workers          # hostnames of the workers (Hadoop 3 reads this exact filename, not "slaves")
    hosts            # IPs and names for all nodes
    netplan.yaml     # network template: @NIC@ @IP@ @GW@
```

## Troubleshooting

| Problem | Cause | Fix |
|---|---|---|
| `Run as user 'hadoop'` | Logged in as another user | Log in as `hadoop` |
| `Live datanodes (0)` or fewer than 2 | A VM still has the `127.0.1.1` line, or hosts differ | `grep hadoop /etc/hosts` on every VM. Only the three 192.168.64.x lines should appear. Re-run `./setup.sh hosts` |
| `check` fails on a ping | VM not running, or same MAC address on two VMs | Start the VM. In UTM, click Random on the MAC address, then re-run `network` |
| `Permission denied (publickey,password)` | Key not copied | `./setup.sh ssh` |
| `HDFS is already formatted` | Safety check, working as intended | Only use `./setup.sh format --force` if you want to erase HDFS |
| DataNode missing after a second format | Old cluster ID on the workers | `./setup.sh format --force` (clears data on all nodes) |
| `Not all NodeManagers joined` | Not enough RAM, or a worker is down | `yarn node -list`; raise worker RAM |
| `Name node is in safe mode` | Normal just after start | Wait 30 seconds |
| `JAVA_HOME is not set` | Wrong Java path | `ls /usr/lib/jvm` and compare with the end of `/opt/hadoop/etc/hadoop/hadoop-env.sh` |
| VM has no network after `network` | Wrong NIC name | Compare `ip link show` with `/etc/netplan/01-hadoop.yaml`, fix, then `sudo netplan apply`. Or re-run with `NIC=<name> ./setup.sh network <role>` |

Service logs are in `/opt/hadoop/logs` on each VM:

```bash
tail -n 50 /opt/hadoop/logs/*datanode*.log
```

This setup has no login or encryption. Keep it on UTM's Shared Network and use it for learning, not real data.
