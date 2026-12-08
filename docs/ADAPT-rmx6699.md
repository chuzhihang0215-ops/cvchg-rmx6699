# 本机适配说明：realme RMX6699（ColorOS 17 / Android 17）

本仓库是 [aapplle/op13-cvchg](https://github.com/aapplle/op13-cvchg)（一加 13 `PJZ110` 恒压充电模块）针对
**本机 realme RMX6699** 的适配分支。上游逻辑（UFCS/PPS 恒压调流、闭环温控、旁路让渡、过压锁存）保持不动，
只替换"机型相关"的那一层。

## 1. 本机实测环境

| 项目 | 值 | 来源 |
|---|---|---|
| 机型 | realme `RMX6699` | `ro.product.model` |
| 系统 | ColorOS 17 / Android 17 (SDK 37) | 版本信息页 |
| 内核 | `6.6.118-android15-8-gb1422e39c313-abogki552867473-4k`（4K 页，SMP PREEMPT） | `/proc/version` |
| 平台 | 8 核（2×4.32 GHz + 6×3.53 GHz），11 GB RAM | 本机诊断 |
| 充电框架 | oplus_chg_v2（`/proc/oplus-votable` 存在，节点名与一加 13 完全一致） | `/proc/oplus-votable` 列表 |

`/proc/oplus-votable` 实测存在以下节点（与上游 `VOT_NODES` / `STOCK_HANDOVER_NODES` 一一对应）：

```
UFCS_CURR PPS_CURR COOL_DOWN FV_MAX GAUGE_UPDATE UFCS_DISABLE VOOC_DISABLE
PPS_DISABLE CHG_DISABLE VOOC_CURR WIRED_FCC WIRED_ICL PLC_FORCE_BUCK
```

这是本次适配能成立的前提：**用户态控制部分（脚本）几乎可以原样复用**，真正需要改的是
阈值标定、电压口径、以及 `cvchg.ko` 的内核版本匹配。

## 2. 改了哪些地方

### 2.1 设备档案层 `lib/device.sh`（新增）

`service.sh` 在 `boot_completed` 之后、`insmod` 之前调用 `device_bootstrap`：

1. **机型识别**：`RMX6699 → realme_rmx6699`、`PJZ110/PJD110/CPH2653* → oneplus13`、其余 `generic_oplus`。
2. **平台自检**：`/proc/oplus-votable/{UFCS_CURR,PPS_CURR,CHG_DISABLE,UFCS_DISABLE,VOOC_DISABLE}`
   目录、`battery_log_head`、`battery_log_content`、`usb/online` 缺一不可。
   **自检不通过 → 清空强控节点后 `exit 0`，完全不接管，充电交还原厂**（不会出现"半接管"导致锁 5V 的情况）。
3. **首次阈值校准**：读原厂 `battery_log` 的 `fv_mv`（满充电压，单芯口径），
   以 `SETPOINT = clamp(fv_mv + 60, 4300, 4560)` 重算整组阈值并写回 `cvchg.conf`：

   | 键 | 计算式 | 说明 |
   |---|---|---|
   | `SETPOINT` / `FV_TARGET` / `VBAT_CV_ONLY` | `fv+60` | 与上游"原厂 4500 → 4560"同量级 |
   | `PPS_SETPOINT` | `SETPOINT-10` | 三方 PPS 留 10 mV 裕量 |
   | `WARN_ZONE` | `SETPOINT-60` | |
   | `STOP_ZONE` | `SETPOINT-30` | |
   | `VOLT_MAX` / `HARD_RED` / `FAILSAFE` | `+5 / +10 / +15` | 相对关系与上游完全一致 |

   校准是幂等的：`.device_profile` 记录 `档案 + fv + 内核`，同机同固件不会反复改写。
   **读不到 fv_mv 就不校准**，保留安装包里的保守基线（4450 档，即上游整组下移 110 mV）。

### 2.2 电压口径兜底 `bin/cvchg.sh`

部分机型的 `battery_log` 的 `vbat_mv` 回传的是**整包电压**（2S ≈ 8.x V），而上游所有阈值都是单芯口径；
直接比较会瞬间触发 `FAILSAFE` 并锁存 `CHG_DISABLE`（充电直接停掉，直到拔线）。
新增一次性判断：`vbat_mv > 5099` 时按 2S 整包折算成单芯，并写一条 `VBAT_PACK_SCALED` 日志。

### 2.3 内核模块 `cvchg.ko` 的 vermagic

上游 `.ko` 编在一加 13 内核树上：

```
vermagic=6.6.118-4k-g6028f47fadda SMP preempt mod_unload modversions aarch64
```

本机内核 release 不同（多了 `android15-8-…-abogki…` 段），内核对 vermagic 是**逐字节强校验**，
不匹配直接拒绝加载。因此构建时用 `src/patch_vermagic.py` 把 `.modinfo` 里的 release 段改成本机
`uname -r`，尾部标志（`SMP preempt mod_unload modversions aarch64`）原样保留。

- 只改 `.modinfo`，不动 `.text` / `__versions` / `.gnu.linkonce.this_module`；
- 新字符串比原字符串长时，脚本把新 `.modinfo` 追加到文件尾并改段头，不移动原有数据；
- 构建后会回读校验，并在 CI 里 `cmp` 两份副本。

**vermagic 匹配只是第一关**：内核随后还要校验导出符号 CRC（`_printk` / `memcpy` / `register_kprobe` /
`alt_cb_patch_nops` …）与 `struct module` 布局（`0x600`）。任何一项不匹配，`insmod` 会**直接失败并返回错误码**，
不会加载半截模块，也不会 panic。`service.sh` 会把结果写进日志：

- 成功：`KO_LOADED kernel=… hooks available`
- 失败：`KO_FAIL cvchg.ko 未加载（内核 … 与编译 vermagic/CRC 不匹配）-> 仅用户态恒压`
  此时 `ladder/warm/pdo/full` 四个内核钩子不可用，**用户态恒压/温控/旁路让渡仍然完整工作**，
  只是 PPS 阶梯末档改写与 44→50 °C WARM 抬升这两项拿不到。

如果 `KO_FAIL`，说明本机内核的符号 CRC 与上游内核树不一致，只能拿到本机内核源码树后重新编译：

```bash
KT=/path/to/kernel_tree ./src/build.sh --pack   # 需要该树的 Module.symvers
```

### 2.4 文案与 WebUI

- `module.prop`：`v1.26.0-rmx6699` / `versionCode=110`（覆盖升级会保留 `cvchg.conf` 与 `logs/`）。
- `customize.sh`：安装时打印检测到的机型与内核，非适配机型号给出警告。
- `webroot/`：副标题 `PJZ110 → RMX6699`，默认值同步到新基线，基线说明改为"按原厂满充电压自动校准"。

## 3. 安装与验证

1. KernelSU 里刷入 `cvchg-v1.26.0-rmx6699.zip` 并重启；
2. 插上支持 UFCS 或 PPS 的充电器，等 1~2 分钟；
3. 打开模块 WebUI（或 `cat /data/adb/modules/cvchg/logs/cvchg.log`）确认：
   - `DEVICE profile=realme_rmx6699 model=RMX6699 …`、`DEVICE_CHECK_OK`
   - `CALIB … fv=…. setpoint=…` 或 `CALIB_SKIP already calibrated`
   - `KO_LOADED` / `KO_FAIL`
   - `ENGAGE` 后出现 `CAP proto=…`、`THERMAL` 相关日志
4. 观察 5~10 分钟：`temp` 应稳定在 `THERMAL_TARGET`（默认 45.0 °C）附近，`vbat` 不超过 `FAILSAFE-15`。

**回滚**：KernelSU 里停用或卸载模块即可，`uninstall.sh` 会停服、清钩子、还原壳温、`rmmod cvchg`、释放全部 votable。
急停也可以直接拔充电器。

## 4. 风险与边界

- 本模块会**主动抬高恒压目标**，属于非官方充电行为，对电池寿命有影响；本机适配把抬升量固定在你原厂 FV 之上 60 mV，
  且 `FAILSAFE` 仍受上游 4600 mV 硬上限约束。
- 若本机电芯不是标准的"单芯 4.4x V"口径（例如 battery_log 直接给整包电压），已在 2.2 做折算兜底，
  但**首次使用仍建议人在旁边观察一个完整充电周期**。
- 内核钩子若不匹配，只会退化为纯用户态控制，不会阻塞充电。
- 上游 GPL-2.0 许可与免责声明对本仓库继续有效（见 `LICENSE`）。

## 5. 实机验证记录（2026-12-07，Shizuku/root 只读探测 + 模块试加载）

**环境探测**

| 项目 | 实测值 |
|---|---|
| `uname -r` | `6.6.118-android15-8-gb1422e39c313-abogki552867473-4k`（与 vermagic 目标一致） |
| `ro.product.model` / `ro.board.platform` | `RMX6699` / `sun` |
| `/sys/devices/virtual/oplus_chg/` | `battery common usb wireless` ✓ |
| `/sys/class/oplus_chg/common/` | `plc`（`status=2`）、`cpa_power`（100000 mW）、`adapter_power`（100000 mW）✓ |
| `battery_log` | `charge_type=15`（UFCS 在充）、`vbat_mv=4213`（单芯口径）、**`fv_mv=4470`** |
| `ADAPTER_IMAX_VOTER` | `9100`（100W 头） |
| 电池容量 | `charge_full_design=7000000`（7000 mAh），`battery_type=graphite_s24p` |
| 热区 | `shell_back` = `thermal_zone61`，`emul_temp` 存在 ✓ |
| 内核配置 | `CONFIG_MODVERSIONS=y`、`CONFIG_KPROBES=y`、`CONFIG_MODULE_SIG=y` 但 **`CONFIG_MODULE_SIG_FORCE` 未开** |

**`cvchg.ko` 试加载（改完 vermagic 后）**

```
insmod /data/local/tmp/cvchg.ko  →  rc=0
cvchg 45056 0 - Live (O)

cvchg: anchor ok get_data=... desc_off=0x378
cvchg: puc kprobe @ ... (src=1 desc_off=0x378, hook=0 vbat=4570)
cvchg: vote kprobe @ ... (full_hook=0)
cvchg: warm ufcs_mon @ ... (nh=0xc24 def=0xbe4 delta=0x40)
cvchg: warm ufcs_gw  @ ... (nh=0x5e4 def=0x5a4)
cvchg: warm pps_mon  @ ... (nh=0x7ec def=0x7a8 delta=0x44)
cvchg: warm pps_ac   @ ...
cvchg: pdo kprobe @ ... (+0x1c8, ready=x24+0x0 online=x19+0x2a50 exit=7)
cvchg: ready (puc=1 vote=1 warm_ufcs=1/1 warm_pps=1/1 pdo=1) —— 默认全关
```

结论：本机内核的导出符号 CRC 与 `struct module` 布局跟上游编译树一致，
**四个钩子（puc 阶梯 / vote 满充票 / warm 温区 / pdo 自愈）全部注册成功**，
`rmmod cvchg` 也能干净卸载（`/sys/module/cvchg` 无残留）。
所以本机不会出现 2.3 里说的 `KO_FAIL` 退化路径，钩子功能完整可用。

**实机跑一遍校准逻辑**（把模块解包到 `/data/local/tmp`，用设备自带 mksh 直接执行 `device_bootstrap`）：

```
DEVICE profile=realme_rmx6699 model=RMX6699 device=RE6400L1 rom=V17.0.0 soc=sun kernel=6.6.118-android15-8-...-4k
DEVICE_CHECK_OK votables/battery_log/usb_online all present
CALIB profile=realme_rmx6699 fv=4470 setpoint=4530 pps=4520 wanderr=4470 stop=4500 voltmax=4535 hardred=4540 failsafe=4545 (raise=+60mV)
```

即本机首次开机会把阈值写成 `SETPOINT/FV_TARGET/VBAT_CV_ONLY=4530`、`PPS_SETPOINT=4520`、
`WARN_ZONE=4470`、`STOP_ZONE=4500`、`VOLT_MAX=4535`、`HARD_RED=4540`、`FAILSAFE=4545`
（仍是 `+60 mV`，与上游 `4500 → 4560` 同一量级，且低于上游 4575 的红线）。

另外，模块里 8 个 shell 脚本都在设备自带 `MIRBSD KSH R59` 下过了 `sh -n` 语法检查。

## 6. 实时接管开关（v1.26.0 新增）

**目的**：不用卸载模块、不用重启、不用重新拔插，随手就能把接管停掉或恢复。

| 入口 | 说明 |
|---|---|
| WebUI 总览页顶部「实时接管开关」 | 大卡片 + 开关，关闭/开启立刻生效，状态徽标显示「已开启 / 已关闭」 |
| KernelSU 模块页「操作」按钮（`action.sh`） | 一键翻转，直接弹结果；适合不想开 WebUI 时用 |
| `cvchg.conf` 的 `ENABLE` | 底层持久化字段（`0/1`），手改也生效 |

**关闭（`ENABLE=0`）时发生什么**

1. `webui.sh set_enable 0` 先写 `cvchg.conf`，再由 `stop_services_only` + `do_clear_kernel_hooks`：
   杀 `cvchg.sh` / `charger_wait` / `service.sh`，清 4 个内核钩子，清壳温注入，释放全部 9 个强控 votable 与 3 个交接节点；
2. 守护进程即使被外部拉起，进主循环第一件事就是读 `conf_enabled`，为 0 就待机（每 15s 复查一次），
   **插着电也不会再接管**；
3. 高温锁存/FAILSAFE 状态文件一并清掉，避免下次开启时被旧状态卡住。

**开启（`ENABLE=1`）时发生什么**

`kill_module_procs all` 清场后重新拉起 `service.sh`：若此刻正插着电，守护直接跳过 `charger_wait` 进入
`cvchg.sh`（沿用上游"已插电不再等插入沿"的逻辑），所以**不需要重插**；没插电就照常等插入。

**实现要点**

- `lib/common.sh`：新增 `ENABLE` 默认值/校验（布尔组）、`conf_write_default` 同步、`conf_enabled()` 直读 conf；
- `bin/webui.sh`：新增 `set_enable 0|1` 子命令，`status` 增加 `CFG_ENABLE`；
- `service.sh`：主循环开头按 `ENABLE` 待机/恢复；
- `webroot/`：总览页新增开关卡片，`app.js` 绑定 `set_enable` 并在失败时回滚 UI；
- `action.sh`：KernelSU「操作」按钮，`customize.sh` 里补 0755 权限。
