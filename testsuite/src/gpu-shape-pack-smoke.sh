#!/usr/bin/env bash
# Run only on an isolated Linux host with MUNGE and no active Slurm daemons.
# The Slurm build must use --enable-multiple-slurmd. The optional --qos run
# requires the local MariaDB test database and user created by the workflow.
set -euo pipefail

prefix=${1:?pass the absolute Slurm install prefix}
export PATH="$prefix/bin:$prefix/sbin:$PATH"
if pgrep -x 'slurmctld|slurmd|slurmdbd' >/dev/null; then
    echo 'The placement smoke test needs an isolated host without Slurm daemons.' >&2
    exit 1
fi
test_dir=$(mktemp -d)
export SLURM_CONF="$test_dir/slurm.conf"
touch "$test_dir/jobs"
slurmd_wrappers=()
team_defaults=()

cleanup() {
    local status=$?
    if (( status != 0 )); then
        if [[ -s "$test_dir/slurmctld.pid" ]]; then
            scontrol show nodes || true
            squeue -l || true
        fi
        sudo tail -n 120 "$test_dir"/*.log || true
    fi
    while read -r job; do
        scancel "$job" >/dev/null 2>&1 || true
    done < "$test_dir/jobs"
    for pidfile in "$test_dir"/slurm*.pid; do
        if [[ -s "$pidfile" ]]; then
            sudo kill "$(<"$pidfile")" 2>/dev/null || true
        fi
    done
    for pid in "${slurmd_wrappers[@]}"; do
        kill "$pid" 2>/dev/null || true
    done
}
trap cleanup EXIT

mkdir "$test_dir/state"
for i in {0..7}; do touch "$test_dir/fake-gpu$i"; done
printf 'Name=gpu File=%s/fake-gpu[0-7]\n' "$test_dir" > "$test_dir/gres.conf"
printf 'CgroupPlugin=disabled\n' > "$test_dir/cgroup.conf"

cat > "$SLURM_CONF" <<EOF
ClusterName=shape-pack-smoke
SlurmctldHost=$(hostname -s)(127.0.0.1)
SlurmctldPort=26617
SlurmUser=$(id -un)
SlurmctldPidFile=$test_dir/slurmctld.pid
SlurmctldLogFile=$test_dir/slurmctld.log
StateSaveLocation=$test_dir/state
MailProg=/bin/true
SlurmdPidFile=$test_dir/slurmd-%n.pid
SlurmdLogFile=$test_dir/slurmd-%n.log
SlurmdSpoolDir=$test_dir/spool-%n
AuthType=auth/munge
SchedulerType=sched/builtin
SchedulerParameters=gpu_shape_pack
TopologyPlugin=topology/default
SelectType=select/cons_tres
SelectTypeParameters=CR_CPU_Memory
ProctrackType=proctrack/pgid
TaskPlugin=task/none
GresTypes=gpu
ReturnToService=2
SlurmdParameters=config_overrides
SlurmctldDebug=verbose
DebugFlags=SelectType
NodeName=DEFAULT CPUs=4 RealMemory=128 Gres=gpu:8
NodeName=gpu01 NodeAddr=127.0.0.1 Port=26621
NodeName=gpu02 NodeAddr=127.0.0.1 Port=26622
NodeName=gpu03 NodeAddr=127.0.0.1 Port=26623
PartitionName=gpu Nodes=gpu[01-03] Default=YES State=UP
PartitionName=overlap Nodes=gpu[01-03] State=UP
EOF

if [[ ${2:-} == --qos ]]; then
    cat >> "$SLURM_CONF" <<EOF
AccountingStorageType=accounting_storage/slurmdbd
AccountingStorageHost=127.0.0.1
AccountingStoragePort=26618
AccountingStorageTRES=gres/gpu
AccountingStorageEnforce=associations,limits,qos
PreemptType=preempt/qos
PreemptMode=CANCEL
EOF
    (umask 077; cat > "$test_dir/slurmdbd.conf" <<EOF
AuthType=auth/munge
DbdHost=$(hostname -s)
DbdAddr=127.0.0.1
DbdPort=26618
SlurmUser=$(id -un)
PidFile=$test_dir/slurmdbd.pid
LogFile=$test_dir/slurmdbd.log
StorageType=accounting_storage/mysql
StorageHost=localhost
StorageLoc=shape_pack_smoke
StorageUser=shape_pack_smoke
StoragePass=ci-only
EOF
    )
    slurmdbd
    for _ in {1..20}; do
        if sacctmgr -nP show cluster >/dev/null 2>&1; then break; fi
        sleep 1
    done
    sacctmgr -i add cluster shape-pack-smoke
fi

slurmctld -f "$SLURM_CONF"
if [[ ${2:-} == --qos ]]; then
    # slurmctld registers the configured GPU TRES with slurmdbd.
    gpu_tres=
    for _ in {1..20}; do
        gpu_tres=$(sacctmgr -nP show tres format=Type,Name)
        if [[ $'\n'$gpu_tres$'\n' == *$'\ngres|gpu\n'* ]]; then break; fi
        sleep 1
    done
    [[ $'\n'$gpu_tres$'\n' == *$'\ngres|gpu\n'* ]]
    sacctmgr -i add account team_a,team_b
    sacctmgr -i add qos pack_spot PreemptMode=CANCEL
    sacctmgr -i add qos team_a_normal GrpTRES=gres/gpu=24 Preempt=pack_spot
    sacctmgr -i add qos team_b_normal GrpTRES=gres/gpu=8 Preempt=pack_spot
    sacctmgr -i add user "$(id -un)" Account=team_a QOS=team_a_normal DefaultQOS=team_a_normal
    sacctmgr -i add user "$(id -un)" Account=team_b QOS=team_b_normal,pack_spot DefaultQOS=team_b_normal
    team_defaults=(-A team_a --qos=team_a_normal)
fi

for node in gpu01 gpu02 gpu03; do
    sudo "$prefix/sbin/slurmd" -D -N "$node" -f "$SLURM_CONF" \
        > "$test_dir/$node.console.log" 2>&1 &
    slurmd_wrappers+=("$!")
done

for _ in {1..60}; do
    if [[ $(sinfo -N -h -o '%T' | sort -u) == idle ]]; then break; fi
    for pid in "${slurmd_wrappers[@]}"; do kill -0 "$pid"; done
    sleep 1
done
[[ $(sinfo -N -h -o '%T' | sort -u) == idle ]]

submit() {
    local job
    job=$(sbatch --parsable -N1 -n1 --mem=16M -t5 --chdir="$test_dir" \
        "${team_defaults[@]}" \
        --wrap='sleep 180' "$@") || return 1
    [[ $job =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$job" >> "$test_dir/jobs"
    printf '%s\n' "$job"
}

expect_node() {
    local job=$1 node=$2 output
    [[ -n $job ]] || return 1
    for _ in {1..30}; do
        output=$(squeue -h -j "$job" -o '%T %N')
        if [[ $output =~ ^RUNNING\ ($node)$ ]]; then
            printf 'Job %s: %s\n' "$job" "$output"
            return 0
        fi
        if [[ $output == RUNNING* ]]; then break; fi
        sleep 1
    done
    printf 'Expected job %s on %s; got %s\n' "$job" "$node" "$output" >&2
    return 1
}

expect_wait() {
    local job=$1 expected=$2 reason=
    for _ in {1..20}; do
        reason=$(squeue -h -j "$job" -o '%T %r')
        if [[ $reason == "PENDING $expected" ]]; then
            printf 'Job %s: %s\n' "$job" "$reason"
            return 0
        fi
        if [[ $reason == RUNNING* ]]; then break; fi
        sleep 1
    done
    printf 'Expected job %s to wait with %s; got %s\n' "$job" "$expected" "$reason" >&2
    return 1
}

expect_node "$(submit --gres=gpu:4 -w gpu01)" gpu01
expect_node "$(submit --gres=gpu:3 -w gpu02)" gpu02

# Starting from [4, 5, 8] free GPUs, preserve the 4-GPU opening on gpu01 and
# the full node. All subsequent jobs use unconstrained node selection.
expect_node "$(submit --gpus-per-node=1)" gpu02
expect_node "$(submit --gres=gpu:4)" 'gpu0[12]'
expect_node "$(submit --gpus-per-node=4)" 'gpu0[12]'
expect_node "$(submit --gpus=8)" gpu03

if [[ ${2:-} != --qos ]]; then exit 0; fi

while read -r job; do scancel "$job"; done < "$test_dir/jobs"
for _ in {1..30}; do
    if [[ $(sinfo -N -h -o '%T' | sort -u) == idle ]]; then break; fi
    sleep 1
done
[[ $(sinfo -N -h -o '%T' | sort -u) == idle ]]

sacctmgr -i modify qos where name=team_a_normal set GrpTRES=gres/gpu=8
scontrol update NodeName=gpu03 State=DRAIN Reason=shape-pack-test
ordinary=$(submit --gres=gpu:4 -w gpu01)
wait_spot=$(submit -A team_b --qos=pack_spot --gres=gpu:3 -w gpu02)
expect_node "$ordinary" gpu01
expect_node "$wait_spot" gpu02

# With [4,5] free, only gpu02 can recover all eight GPUs by preempting Spot.
# A one-GPU normal job should stay on gpu01 despite losing a four-GPU opening.
small=$(submit --gpus-per-node=1)
expect_node "$small" gpu01
expect_node "$wait_spot" gpu02

# Team A has five normal GPUs in use, so the cap must hold even though a
# four-GPU job could fit immediately on gpu02.
over_quota=$(submit --gres=gpu:4)
expect_wait "$over_quota" QOSGrpGRES
scancel "$over_quota"

# Team B's own Spot usage does not consume its normal QoS cap. Slurm can
# reclaim that job once it has confirmed the full eight-GPU allocation fits.
whole=$(submit -A team_b --qos=team_b_normal --gpus=8)
expect_node "$whole" gpu02
[[ -z $(squeue -h -j "$wait_spot" -o '%T') ]]
expect_node "$ordinary" gpu01
expect_node "$small" gpu01

clear_jobs() {
    scancel --user "$(id -un)"
    for _ in {1..30}; do
        if [[ -z $(squeue -h) ]]; then break; fi
        sleep 1
    done
    [[ -z $(squeue -h) ]]
}

submit_b() {
    submit -A team_b --qos=team_b_normal "$@"
}

clear_jobs
sed -i 's/^SchedulerParameters=.*/SchedulerParameters=gpu_shape_pack,defer,gpu_account_fair=gpu,gpu_account_protect_age=3,sched_interval=2/' "$SLURM_CONF"
scontrol reconfigure

# Same shared pool, with B using an overlapping partition. B has no allocated
# normal GPUs and must take the first opening even though A submitted first.
busy_a=$(submit --gres=gpu:4 -c4 -w gpu01)
busy_b=$(submit --gres=gpu:1 -c4 -w gpu02)
expect_node "$busy_a" gpu01
expect_node "$busy_b" gpu02
older=$(submit --gres=gpu:1 -c4 -w gpu02)
expect_wait "$older" Resources
younger=$(submit_b --partition=overlap --gres=gpu:1 -c4 -w gpu02)
expect_wait "$younger" Resources
scancel "$busy_b"
expect_node "$younger" gpu02
expect_wait "$older" Resources

# An eight-GPU request must be allowed to accumulate its account's whole
# quota. A newer single-GPU request could otherwise keep using the last card.
clear_jobs
scontrol update NodeName=gpu03 State=RESUME
used_a=$(submit --gres=gpu:4 -w gpu01)
used_b=$(submit --gres=gpu:3 -w gpu02)
expect_node "$used_a" gpu01
expect_node "$used_b" gpu02
quota_head=$(submit --gres=gpu:8)
expect_wait "$quota_head" QOSGrpGRES
sleep 4
quota_tail=$(submit --partition=overlap --gres=gpu:1 -w gpu03)
expect_wait "$quota_tail" Priority
expect_node "$(submit_b --gres=gpu:1 -w gpu03)" gpu03
scancel "$used_a" "$used_b"
expect_node "$quota_head" 'gpu0[12]'
expect_wait "$quota_tail" QOSGrpGRES

# A's ready eight-GPU request ages while neither node can run it. The scheduler
# protects gpu01, with one occupied GPU, leaving gpu02 open to B.
clear_jobs
scontrol update NodeName=gpu03 State=DRAIN Reason=account-fair-test
anchor=$(submit_b --gres=gpu:1 -w gpu01)
expect_node "$anchor" gpu01
expect_node "$(submit_b --gres=gpu:2 -w gpu02)" gpu02
node_head=$(submit --gres=gpu:8)
expect_wait "$node_head" Resources
for _ in {1..30}; do
    if grep -Fq "GPU account protection: JobId=$node_head on gpu01" "$test_dir/slurmctld.log"; then break; fi
    sleep 1
done
grep -Fq "GPU account protection: JobId=$node_head on gpu01" "$test_dir/slurmctld.log"
conflict=$(submit_b --partition=overlap --gres=gpu:1 -w gpu01)
expect_wait "$conflict" Resources
expect_node "$(submit_b --partition=overlap --gres=gpu:1 -w gpu02)" gpu02
scancel "$anchor"
expect_node "$node_head" gpu01
expect_wait "$conflict" Resources
scancel "$node_head"
expect_node "$conflict" gpu01
