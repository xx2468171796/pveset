# 物语云物理机 PVE 快照支持配置

## 问题描述

物语云物理机（KSV2412170001-1）安装的 Proxmox VE 8.4.16 无法对 LXC 容器和部分 VM 创建快照，PVE 界面提示：

> **当前的来宾配置不支持拍摄新快照**

## 问题分析

### 根因

该物理机是在 Debian 12 上手动安装 PVE 包，而非使用 PVE 官方安装器。导致：

1. **磁盘分区方案**：整个 NVMe 磁盘（894G）直接分为 ext4 根分区，没有 LVM
2. **存储类型**：PVE 只有一个 `local`（dir 目录类型）存储
3. **磁盘格式**：LXC 容器使用 `raw` 格式磁盘文件

### 快照支持矩阵

| 存储类型 | VM (qcow2) | VM (raw) | LXC 容器 |
|---------|-----------|---------|---------|
| dir (目录) | ✅ 支持 | ❌ 不支持 | ❌ 不支持 |
| lvmthin | ✅ 支持 | ✅ 支持 | ✅ 支持 |
| ZFS | ✅ 支持 | ✅ 支持 | ✅ 支持 |

**结论**：dir 存储 + raw 格式是 LXC 容器无法快照的根本原因。标准 PVE 安装会自动创建 `local-lvm`（LVM-Thin）存储，天然支持快照。

### 对比正常 PVE

正常 PVE 安装的存储配置：
```
local        -> dir 类型，存放 ISO/模板/备份
local-lvm    -> lvmthin 类型，存放 VM 磁盘和容器 rootfs（支持快照）
```

本机原始配置：
```
local        -> dir 类型，存放所有内容（不支持 LXC 快照）
```

## 解决方案

### 核心思路

在现有 ext4 分区上，通过 **loopback 文件 + LVM-Thin** 创建支持快照的存储，复刻标准 PVE 的 `local-lvm` 功能。

### 技术方案

```
/var/lib/vz/lvmthin.img (800G 稀疏文件)
    ↓ losetup
/dev/loop0 (loopback 块设备)
    ↓ pvcreate
PV: /dev/loop0
    ↓ vgcreate
VG: pve-thin
    ↓ lvcreate --thinpool
LV: pve-thin/data (LVM-Thin Pool)
    ↓ pvesm add lvmthin
PVE 存储: local-lvm (支持快照!)
```

**关键点**：
- 稀疏文件不会立即占用 800G 磁盘空间，只有实际写入数据时才占用
- LVM-Thin 本身也是精简置备，容器分配 256G 实际可能只用 7G
- `local` 和 `local-lvm` 共享同一块物理磁盘空间

## 操作步骤

### 第一步：创建 LVM-Thin 存储

```bash
# 1. 创建 800G 稀疏文件（不实际占用磁盘空间）
truncate -s 800G /var/lib/vz/lvmthin.img

# 2. 设置 loopback 设备
losetup -f --show /var/lib/vz/lvmthin.img
# 输出: /dev/loop0

# 3. 创建 LVM 物理卷
pvcreate /dev/loop0

# 4. 创建卷组
vgcreate pve-thin /dev/loop0

# 5. 创建 Thin Pool（使用全部空间）
lvcreate -l 100%FREE --thinpool data -n data pve-thin

# 6. 在 PVE 中添加 lvmthin 存储
pvesm add lvmthin local-lvm -vgname pve-thin -thinpool data -content rootdir,images
```

### 第二步：配置开机自启

```bash
# 1. 复制 systemd service 文件
cp systemd/lvmthin-loop.service /etc/systemd/system/

# 2. 复制管理脚本
cp scripts/lvmthin-loop-setup.sh /usr/local/sbin/
chmod +x /usr/local/sbin/lvmthin-loop-setup.sh

# 3. 启用服务
systemctl daemon-reload
systemctl enable lvmthin-loop.service
```

### 第三步：迁移现有容器/VM

```bash
# 停止容器
pct stop <vmid>

# 迁移 LXC 容器 rootfs 到 local-lvm
pct move-volume <vmid> rootfs local-lvm

# 迁移 VM 磁盘到 local-lvm
qm stop <vmid>
qm move-disk <vmid> scsi0 local-lvm

# 启动
pct start <vmid>
qm start <vmid>

# 清理旧的 unused 磁盘
pct set <vmid> --delete unused0
qm set <vmid> --delete unused0
```

### 第四步：调整存储配置

```bash
# local 存储只保留 ISO/模板/备份（不再存放磁盘镜像）
pvesm set local --content iso,vztmpl,snippets,backup
```

这样新建容器/VM 时，磁盘只能选 `local-lvm`，自动支持快照。

### 第五步：稳定性加固

```bash
# 配置 LVM thin pool 自动扩展阈值（防止空间耗尽）
# 编辑 /etc/lvm/lvm.conf，找到 thin_pool_autoextend_threshold，改为：
thin_pool_autoextend_threshold = 80

# 保护 lvmthin.img 文件
chmod 600 /var/lib/vz/lvmthin.img
```

## 扩容方法

如果后续需要扩大 LVM-Thin 存储：

```bash
# 1. 扩大稀疏文件
truncate -s 900G /var/lib/vz/lvmthin.img

# 2. 刷新 loopback 设备
losetup -c /dev/loop0

# 3. 扩展 PV
pvresize /dev/loop0

# 4. 扩展 Thin Pool
lvextend -l +100%FREE pve-thin/data
```

## 文件清单

```
pveset/
├── README.md                          # 本文档
├── scripts/
│   └── lvmthin-loop-setup.sh          # loopback 设备管理脚本
├── systemd/
│   └── lvmthin-loop.service           # systemd 开机自启服务
└── config/
    ├── storage.cfg                    # PVE 存储配置参考
    └── lvm.conf.patch                 # LVM 配置修改项
```

## 环境信息

- **机器**：物语云物理机 KSV2412170001-1
- **CPU**：96 x Intel Xeon Platinum 8259CL @ 2.50GHz
- **内存**：125.52 GiB
- **磁盘**：Samsung MZQLB960HAJR 894G NVMe
- **系统**：Debian 12 + Proxmox VE 8.4.16
- **内核**：Linux 6.8.12-18-pve

## 注意事项

1. **不要对 `/var/lib/vz/lvmthin.img` 设置 `chattr +i`（immutable 属性）**，会导致 losetup 无法挂载，开机启动失败
2. 稀疏文件的逻辑大小可以超过物理磁盘剩余空间，但实际数据量不能超过
3. 重启后 systemd 服务会自动挂载 loopback 设备并激活 LVM
4. 新建容器/VM 时选择 `local-lvm` 存储即可自动支持快照
