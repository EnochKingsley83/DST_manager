# DST_manager

用于 Debian 12+ 的饥荒联机版（Don't Starve Together）双分片服务端管理脚本，基于非 `root` 用户 `dst` 与 `systemd`（`dst-master.service` / `dst-caves.service`）运行。

## 环境要求

- Debian 12+（x64）
- 使用 `root` 用户登录终端执行

## 一键安装并启动菜单

```bash
# DST_manager

用于 Debian 12+ 的饥荒联机版（Don't Starve Together）双分片服务端管理脚本，基于非 `root` 用户 `dst` 与 `systemd`（`dst-master.service` / `dst-caves.service`）运行。

## 环境要求

- Debian 12+（x64）
- 使用 `root` 用户登录终端执行

## 一键安装并启动菜单

```bash
curl -fsSL "[https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh](https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh)" -o /root/dst_manager.sh && chmod +x /root/dst_manager.sh && bash /root/dst_manager.sh
```

如果系统是精简镜像、尚未安装 `curl`，可先安装 `curl`：

```bash
apt-get update && apt-get install -y curl
```

或者改用 `wget`：

```bash
wget -qO /root/dst_manager.sh "[https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh](https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh)" && chmod +x /root/dst_manager.sh && bash /root/dst_manager.sh
```

进入菜单后，新服选择 **`1) 一键安装 / 初始化环境`**，按提示填入 Klei Cluster Token 即可完成部署并启动双分片。

## 日常管理

后续随时重新打开管理菜单：

```bash
bash /root/dst_manager.sh
```

## 更新脚本

```bash
curl -fsSL "[https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh](https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh)" -o /root/dst_manager.sh && chmod +x /root/dst_manager.sh
```

## 主要功能

- **一键安装 / 初始化**：自动安装依赖、创建 `dst` 用户、部署 SteamCMD 与 DST 服务端、生成默认分片配置及 `systemd` 服务
- **启停与更新解耦**：默认不挂载 `ExecStartPre` 启动自动更新钩子，开服不卡等待；支持在菜单中剥离旧服的启动更新钩子
- **手动与定时更新**：支持手动触发更新，并可在菜单中按需开启每日 `06:00` 自动更新（默认不开启）
- **配置与运维**：无回显替换 Cluster Token、查看运行状态与健康检查
- **安全卸载**：先停服再清理，支持保留存档备份或彻底删除
```

> 如果系统是精简镜像、尚未安装 `curl`，先执行 `apt-get update && apt-get install -y curl`；或改用 `wget`：
>
> ```bash
> wget -qO /root/dst_manager.sh [https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh](https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh) && chmod +x /root/dst_manager.sh && bash /root/dst_manager.sh
> ```

进入菜单后，新服选择 **`1) 一键安装 / 初始化环境`**，按提示填入 Klei Cluster Token 即可完成部署并启动双分片。

## 日常管理

后续随时重新打开管理菜单：

```bash
bash /root/dst_manager.sh
```

## 更新脚本

```bash
curl -fsSL [https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh](https://raw.githubusercontent.com/EnochKingsley83/DST_manager/refs/heads/main/dst_manager.sh) -o /root/dst_manager.sh && chmod +x /root/dst_manager.sh
```

## 主要功能

- **一键安装 / 初始化**：自动安装依赖、创建 `dst` 用户、部署 SteamCMD 与 DST 服务端、生成默认分片配置及 `systemd` 服务
- **启停与更新解耦**：默认不挂载 `ExecStartPre` 启动自动更新钩子，开服不卡等待；支持在菜单中剥离旧服的启动更新钩子
- **手动与定时更新**：支持手动触发更新，并可在菜单中按需开启每日 `06:00` 自动更新（默认不开启）
- **配置与运维**：无回显替换 Cluster Token、查看运行状态与健康检查
- **安全卸载**：先停服再清理，支持保留存档备份或彻底删除
