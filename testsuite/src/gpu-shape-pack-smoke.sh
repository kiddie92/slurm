#!/usr/bin/env bash
# Run only on an isolated Linux host with MUNGE and no active Slurm daemons.
# The Slurm build must use --enable-multiple-slurmd.
set -euo pipefail

prefix=${1:?pass the absolute Slurm install prefix}
export PATH="$prefix/bin:$prefix/sbin:$PATH"
if pgrep -x 'slurmctld|slurmd' >/dev/null; then
    echo 'The placement smoke test needs an isolated host without Slurm daemons.' >&2
    exit 1
fi
test_dir=$(mktemp -d)
export SLURM_CONF="$test_dir/slurm.conf"
touch "$test_dir/jobs"
slurmd_wrappers=()

cleanup() {
    local status=$?
    if (( status != 0 )); then
        scontrol show nodes || true
        squeue -l || true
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
EOF

slurmctld -f "$SLURM_CONF"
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

expect_node "$(submit --gres=gpu:4 -w gpu01)" gpu01
expect_node "$(submit --gres=gpu:3 -w gpu02)" gpu02

# Starting from [4, 5, 8] free GPUs, preserve the 4-GPU opening on gpu01 and
# the full node. All subsequent jobs use unconstrained node selection.
expect_node "$(submit --gpus-per-node=1)" gpu02
expect_node "$(submit --gres=gpu:4)" 'gpu0[12]'
expect_node "$(submit --gpus-per-node=4)" 'gpu0[12]'
expect_node "$(submit --gpus=8)" gpu03
