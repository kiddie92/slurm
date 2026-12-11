# 共享池配置、团队额度与 Spot 上线

[分支首页](../../README.rst) · [调度设计](design.md) · [高利用率目标策略](fair-scheduling.md) · [测试与验收](validation.md)

## 第一步 共同资源池中的紧凑放置

先在同型 8 卡测试池复现当前负载，同时采集每台节点的普通占用、Spot 占用和物理空闲数。健康 GPU 计入额度，故障、维护和排空节点另记。保留现有普通作业与团队身份，优先验证现有 CPU／内存和 GPU 绑定需求。

测试池使用这个分支构建的 Slurm 24.11.7。下面是与放置有关的 `slurm.conf` 项，其他参数沿用测试池配置。已有的 `SchedulerParameters` 用逗号合并。测试时同类节点使用相同管理权重，并确认试点分区没有启用 `LLN` 或 `CR_LLN`。

```ini
SchedulerType=sched/builtin
SchedulerParameters=gpu_shape_pack
TopologyPlugin=topology/default
SelectType=select/cons_tres
SelectTypeParameters=CR_CPU_Memory
GresTypes=gpu
```

通过 `sbatch -N1 --gpus-per-node=1 job.sh`、`-N1 --gpus-per-node=4` 和 `-N1 --gpus-per-node=8` 表达同机需求。给请求填写真实的 CPU、内存、时间上限和设备类型。分布式作业仍由 Slurm 分配其完整的多节点请求。试点检查脚本中的 cgroup 禁用、模拟 GRES 和多 slurmd 只适用于模拟环境。 [测试池配置参考](../../testsuite/src/gpu-shape-pack-smoke.sh)

## 第二步 每个团队独立的普通 Job QoS

沿用现有的团队 Slurm account 和共享提交队列。普通作业即使通过不同的授权 GPU partition 分配，也映射到该团队同一个普通 Job QoS。以 A、B 两个团队各 8 张卡为例。启用 GPU TRES 并等 `sacctmgr show tres` 出现 `gres/gpu`，再录入额度。运行下列示例前，先确认已有团队账户和成员关联。

```ini
AccountingStorageType=accounting_storage/slurmdbd
AccountingStorageTRES=gres/gpu
AccountingStorageEnforce=associations,limits,qos
```

```bash
sacctmgr add qos team_a_normal GrpTRES=gres/gpu=8
sacctmgr add qos team_b_normal GrpTRES=gres/gpu=8
sacctmgr modify user where name=alice account=team_a set QOS=team_a_normal DefaultQOS=team_a_normal
sacctmgr modify user where name=bob account=team_b set QOS=team_b_normal DefaultQOS=team_b_normal
```

这里的两个用户是示例。实际应用时按成员关联授权，保留仍需使用的其他 QoS。检查父 account、association、partition QoS 和作业 QoS 上的重叠限制。普通额度所在的限额只统计普通用量；若合用同一个父限额，Spot 占用可能让额度内普通任务在抢占评估开始前就被拦住。开启额度后核对原始等待原因和实际用量：例如 A 正在用五张普通卡时，四卡普通作业应因 `QOSGrpGRES` 等待。

服务器入口校验提交者、account、partition 和 QoS 的组合。默认赋普通 QoS，只有显式选择且授权后才写入 Spot QoS。在 `job_submit` 路径做轻量、本地的校验，并覆盖可修改作业的入口。长耗时的容量发现和重试留给外部服务。 [Slurm 资源限制](../html/resource_limits.shtml) · [sacctmgr 手册](../man/man1/sacctmgr.1)

## 第三步 开放显式 Spot

在测试池使用同一个 partition 和资源池做验证。采用重叠 partition 时，复核每个 partition 的访问规则、`PriorityTier`、QoS 覆盖、优先级和全局准入的实际行为。启用原生 QoS 抢占时，逐项审核现有 QoS 抢占权限，因为这是集群级机制。

```ini
PreemptType=preempt/qos
PreemptMode=CANCEL
```

```bash
sacctmgr add qos gpu_spot PreemptMode=CANCEL
sacctmgr modify qos where name=team_a_normal set Preempt=gpu_spot
sacctmgr modify qos where name=team_b_normal set Preempt=gpu_spot
sacctmgr modify user where name=alice account=team_a set QOS+=gpu_spot
sacctmgr modify user where name=bob account=team_b set QOS+=gpu_spot
sbatch -A team_a --qos=gpu_spot -N1 --gpus-per-node=1 job.sh
```

普通 QoS 的 Preempt 列表只允许回收 Spot。Spot 本身没有抢占资格，默认提交仍是普通。独立限制 Spot 可提交的作业数或并发借用量时，确认该限制不会挤占普通额度。严格队头等待模式下，因缺资源而等待的队头 Spot 也可能挡住后续普通作业，因此先把 Spot 提交范围控制在试点用户和可验证的作业类型内。

Spot 应定期写可恢复的 checkpoint，使用持久共享存储，并在终止信号后尽量保存进度。测量实际 `GraceTime`、终止和 GRES 清理延迟，设定可验证的回收时限。`CANCEL` 后由用户或平台带 checkpoint 重新提交并取得新序号。自动恢复先区分抢占、主动取消与节点故障，用原请求标识去重。若后续启用 `REQUEUE`，需验证批作业的重启和队列语义。GPU GRES 需要随回收释放，`SUSPEND` 会保留它们。 [Slurm 抢占说明](../html/preempt.shtml)

## 待开发 按健康容量同步动态额度

每种可互换的 GPU 单独计算健康容量 `H`。以节点为单位从 Slurm 状态和设备健康记录去重，覆盖同一批节点的 partition 只计一次。空闲与已分配设备都属于健康容量。故障、维护或有效容量不明的设备从新分配的健康池中扣除。节点还有七张可用卡时，可按实际可分配数量计入比例额度，该节点对同机 8 卡作业的完整容量为零。

对团队 `i` 的正整数权重 `wᵢ`，按 `H × wᵢ / Σw` 计算份额。先向下取整，剩余 GPU 按小数余数从大到小分配，同余数用固定团队顺序。各队额度之和等于健康容量。例如 32 张卡按 1:1 分为 16／16，一台 8 卡机下线后改为 12／12。已经运行的普通作业保留到结束，超新额度团队暂停新普通分配。低于 8 卡的团队无法以普通类立即承接 8 卡作业，平台需显示是暂时容量收缩、用量已占满，还是权重配置长期不支持该请求。

控制器用单写者同步并维护每轮容量快照、目标值、已确认值和变更记录。为短暂健康波动设置去抖。每轮先下调，再在读取确认后上调；失败或读到陈旧快照时暂停增加，下轮按实际限额调和。容量突降与数据库更新存在传播窗口，需告警并统计持续时间。只有额度更新写入 SlurmDBD，队列、运行作业及实际节点分配仍由 Slurm 管理。

## 对照方案 严格全局 FIFO 准入

如果有跨 partition 的严格顺序，用受控入口为每份作业分配持久化的全局提交序号。服务以提交者的受信身份提交，并持久记录请求 ID 与 Slurm Job ID。只把队头交给 Slurm；待其确认已有资源分配或进入终止状态，再放行下一份。依据已分配节点和作业状态推进，处理启动与终止间隔极短的作业。入口故障时暂停新的准入，恢复后先从账本与 Slurm 状态对账。提交超时先确认是否已有对应作业，防止重复提交或顺序跳跃。

验证所有面向试点用户的 `sbatch`、`salloc`、交互任务及重排队路径如何执行准入约束。首版可限定为受控批任务，所有用户提交和服务提交都经服务端鉴权，绕过入口无法进入试点队列。对自动重排队、数组、依赖、挂起及作业修改明确顺序和故障责任后再开放。对严格 FIFO 试点可采用 `--no-requeue`，故障恢复通过新的入口提交获得新序号。原生优先级仍应测试，尤其是管理员修改与分区重叠情形。

## 启用 account 公平调度试点

沿用同一个提交队列。把 `gpu` 替换为现有同型 8 卡资源池的 partition 名称。节点集合包含在该池中的重叠 partition 同样参加。每个团队的普通类使用专属的 `<account>_normal` Job QoS 和有限 `GrpTRES=gres/gpu`。按现有 account 关联赋默认普通 QoS，授权的用户仍可显式提交 Spot。

```ini
SchedulerType=sched/builtin
SchedulerParameters=gpu_shape_pack,defer,gpu_account_fair=gpu,gpu_account_protect_age=300
```

`defer` 将实际分配交由主调度循环，使提交路径也遵守保护。它影响整个集群的即时分配语义，尤其是使用 `--immediate` 的调用，试点需单独验证。`gpu_account_protect_age` 按秒计，依据作业就绪时间判断。首次启动后从队列和 QoS 状态重建保护。原型按当前占用率选 account，尝试失败后可以继续考虑其他候选；采用整机粒度的节点保护。等待目标按形状标定、按活跃历史用量打破平局和更细的节点预留尚待回放及实现。移除 `gpu_account_fair` 可停用 account 排序和保护。

## 回滚

发现放置退化时，按测试过的配置发布流程移除试点的 `gpu_shape_pack`，新分配恢复默认评分。暂停动态控制器后将额度停在已确认的静态版本。回滚 Spot 时先阻止新 Spot 提交，再等待现存 Spot 结束或按已沟通的回收合同处理，再移除预占关系和借用权限。回滚准入前核对服务账本中未送达和已送达的作业，避免重复启动，并显式记录排队语义切换时间。
