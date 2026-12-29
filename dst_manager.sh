#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Don't Starve Together (饥荒联机版) Debian 一键管理脚本
# 适用环境：Debian 12+ x64 / 非 root 运行用户 dst / systemd 双分片
# 特性：
#   1. 默认不在 systemctl start/restart 时自动更新游戏本体或 Mod（已移除 ExecStartPre）
#   2. 可选开关：每天早上 06:00（服务器本地时区）自动更新游戏本体 + Mod 并重启
#   3. 所有变更操作均先通过 systemctl stop 停止 Caves 与 Master，并等待进程退出与令牌释放
#   4. 完整支持一键卸载（可选保留存档备份 / 彻底清理）
#   5. 内置 Legacy *_legacy.bin 反斜杠 "\" → "/" 原子安全解压逻辑（v2 指纹）
# ==============================================================================

DST_USER="dst"
DST_HOME="/home/dst"
STEAMCMD_DIR="${DST_HOME}/steamcmd"
STEAMCMD_BIN="${STEAMCMD_DIR}/steamcmd.sh"
DST_SERVER_DIR="${DST_HOME}/dst_server"
DST_BIN="${DST_SERVER_DIR}/bin64/dontstarve_dedicated_server_nullrenderer_x64"
DST_MODS_DIR="${DST_SERVER_DIR}/mods"
MODS_SETUP_FILE="${DST_MODS_DIR}/dedicated_server_mods_setup.lua"
MODSETTINGS_FILE="${DST_MODS_DIR}/modsettings.lua"
UGC_ROOT="${DST_HOME}/Steam/steamapps/workshop/content/322330"

CLUSTER_NAME="MyDediServer"
CLUSTER_ROOT="${DST_HOME}/.klei/DoNotStarveTogether"
CLUSTER_DIR="${CLUSTER_ROOT}/${CLUSTER_NAME}"
TOKEN_FILE="${CLUSTER_DIR}/cluster_token.txt"

UPDATE_MODS_SCRIPT="${DST_HOME}/update_mods.sh"
SELF_PATH="$(readlink -f "$0")"
SCRIPT_INSTALL_PATH="/root/dst_manager.sh"

SYSTEMD_DIR="/etc/systemd/system"
MASTER_SVC="dst-master.service"
CAVES_SVC="dst-caves.service"
AUTOUPD_SVC="dst-autoupdate.service"
AUTOUPD_TIMER="dst-autoupdate.timer"

BACKUP_BASE="/var/backups/dst_manager"
LOCK_FILE="/run/dst-manager.lock"
TOKEN_RELEASE_WAIT=5
STOP_WAIT_TIMEOUT=35
PORT_WAIT_TIMEOUT=45

# ------------------------------------------------------------------------------
# 通用工具函数
# ------------------------------------------------------------------------------
info()  { printf '[INFO] %s\n' "$*"; }
warn()  { printf '[WARN] %s\n' "$*" >&2; }
err()   { printf '[ERROR] %s\n' "$*" >&2; }
ok()    { printf '[ OK ] %s\n' "$*"; }

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        err "请使用 root 权限运行本脚本：sudo bash $0"
        exit 1
    fi
}

acquire_lock() {
    exec 9>"${LOCK_FILE}"
    if ! flock -n 9; then
        err "已有另一个 dst_manager 任务正在运行（可能是手动操作或 06:00 自动更新），请稍后再试。"
        exit 1
    fi
}

run_as_dst() {
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "${DST_USER}" -- "$@"
    elif command -v su >/dev/null 2>&1; then
        local cmd=""
        local arg
        for arg in "$@"; do
            cmd+=" $(printf '%q' "$arg")"
        done
        su -s /bin/bash "${DST_USER}" -c "${cmd# }"
    else
        err "未找到 runuser 或 su，无法以 ${DST_USER} 用户执行命令。"
        return 1
    fi
}

get_master_port() {
    local port="10889"
    if [[ -f "${CLUSTER_DIR}/cluster.ini" ]]; then
        local parsed
        parsed="$(grep -E '^[[:space:]]*master_port[[:space:]]*=' "${CLUSTER_DIR}/cluster.ini" | tail -n 1 | cut -d'=' -f2 | tr -d '[:space:]' || true)"
        if [[ "${parsed}" =~ ^[0-9]+$ ]]; then
            port="${parsed}"
        fi
    fi
    printf '%s' "${port}"
}

get_dst_pids() {
    pgrep -f 'dontstarve_dedicated_server_nullrenderer_x64' || true
}

is_any_shard_active() {
    systemctl is-active --quiet "${MASTER_SVC}" 2>/dev/null || \
    systemctl is-active --quiet "${CAVES_SVC}" 2>/dev/null || \
    [[ -n "$(get_dst_pids)" ]]
}

# 安全停止双分片并等待进程彻底退出 + Klei 大厅释放 Token
stop_shards_safely() {
    local had_running=0
    if is_any_shard_active; then
        had_running=1
    fi

    info "正在停止洞穴 (${CAVES_SVC}) 与地上 (${MASTER_SVC}) 服务..."
    if systemctl list-unit-files "${CAVES_SVC}" 2>/dev/null | grep -q "^${CAVES_SVC}"; then
        systemctl stop "${CAVES_SVC}" || true
    fi
    if systemctl list-unit-files "${MASTER_SVC}" 2>/dev/null | grep -q "^${MASTER_SVC}"; then
        systemctl stop "${MASTER_SVC}" || true
    fi

    local waited=0
    while [[ -n "$(get_dst_pids)" && "${waited}" -lt "${STOP_WAIT_TIMEOUT}" ]]; do
        sleep 1
        waited=$((waited + 1))
    done

    if [[ -n "$(get_dst_pids)" ]]; then
        warn "检测到仍有 DST 残留进程（已等待 ${STOP_WAIT_TIMEOUT}s），正在发送 SIGTERM..."
        pkill -TERM -f 'dontstarve_dedicated_server_nullrenderer_x64' || true
        sleep 5
    fi

    if [[ -n "$(get_dst_pids)" ]]; then
        err "仍有 DST 进程未能退出，为防止损坏存档或占用 Token，已中止操作："
        pgrep -af 'dontstarve_dedicated_server_nullrenderer_x64' || true
        return 1
    fi

    if [[ "${had_running}" -eq 1 && "${TOKEN_RELEASE_WAIT}" -gt 0 ]]; then
        info "等待 ${TOKEN_RELEASE_WAIT}s 让 Klei 大厅彻底释放房间/Token..."
        sleep "${TOKEN_RELEASE_WAIT}"
    fi
    ok "游戏服务已完全停止。"
}

# 按顺序启动 Master（等待分片 UDP 端口就绪）再启动 Caves
start_shards() {
    if [[ ! -f "${SYSTEMD_DIR}/${MASTER_SVC}" || ! -f "${SYSTEMD_DIR}/${CAVES_SVC}" ]]; then
        err "未找到 ${MASTER_SVC} 或 ${CAVES_SVC} 单元文件，请先执行初始化安装。"
        return 1
    fi
    if [[ ! -s "${TOKEN_FILE}" ]]; then
        err "未检测到有效的 ${TOKEN_FILE}，请先设置 Cluster Token 后再启动。"
        return 1
    fi

    systemctl reset-failed "${MASTER_SVC}" "${CAVES_SVC}" 2>/dev/null || true

    info "正在启动地上主分片 (${MASTER_SVC})..."
    systemctl start "${MASTER_SVC}"

    local mport waited=0
    mport="$(get_master_port)"
    if command -v ss >/dev/null 2>&1; then
        info "等待 Master 分片端口 UDP:${mport} 就绪（最长 ${PORT_WAIT_TIMEOUT}s）..."
        while [[ "${waited}" -lt "${PORT_WAIT_TIMEOUT}" ]]; do
            if ! systemctl is-active --quiet "${MASTER_SVC}"; then
                err "${MASTER_SVC} 启动后意外退出，请执行 journalctl -u ${MASTER_SVC} -n 40 查看原因。"
                return 1
            fi
            if ss -uln 2>/dev/null | grep -qE ":${mport}([[:space:]]|\$)"; then
                break
            fi
            sleep 1
            waited=$((waited + 1))
        done
    else
        sleep 10
    fi

    info "正在启动洞穴分片 (${CAVES_SVC})..."
    systemctl start "${CAVES_SVC}"
    sleep 2

    if systemctl is-active --quiet "${MASTER_SVC}" && systemctl is-active --quiet "${CAVES_SVC}"; then
        ok "双分片已启动（Master 与 Caves 均为 active）。"
    else
        warn "有分片未处于 active 状态，请执行状态检查或查看日志。"
        systemctl is-active "${MASTER_SVC}" "${CAVES_SVC}" || true
        return 1
    fi
}

# ------------------------------------------------------------------------------
# 写入升级版 /home/dst/update_mods.sh（仅在手动更新或 06:00 定时器时调用）
# ------------------------------------------------------------------------------
write_update_mods_script() {
    info "正在写入/更新 Mod 同步解压脚本 ${UPDATE_MODS_SCRIPT}..."
    cat > "${UPDATE_MODS_SCRIPT}" <<'UPDATE_EOF'
#!/usr/bin/env bash
set -euo pipefail

DST_USER="dst"
if [[ "${EUID}" -eq 0 ]]; then
    if command -v runuser >/dev/null 2>&1; then
        exec runuser -u "${DST_USER}" -- "$0" "$@"
    else
        exec su -s /bin/bash "${DST_USER}" -c "$(printf '%q ' "$0" "$@")"
    fi
fi

STEAMCMD="/home/dst/steamcmd/steamcmd.sh"
DST_MODS_DIR="/home/dst/dst_server/mods"
SETUP_FILE="${DST_MODS_DIR}/dedicated_server_mods_setup.lua"
UGC_ROOT="/home/dst/Steam/steamapps/workshop/content/322330"

if [[ ! -f "${STEAMCMD}" ]]; then
    echo "[update_mods] 未找到 SteamCMD：${STEAMCMD}" >&2
    exit 1
fi
if [[ ! -f "${SETUP_FILE}" ]]; then
    echo "[update_mods] 未找到 Mod 清单：${SETUP_FILE}，跳过。"
    exit 0
fi

# 同时兼容 --ServerModSetup("ID") 与 ServerModSetup("ID")，忽略无关注释文字
mapfile -t MOD_IDS < <(
    grep -oE '^[[:space:]]*(--[[:space:]]*)?ServerModSetup\(\s*["'"'"'][0-9]+["'"'"']\s*\)' "${SETUP_FILE}" \
        | grep -oE '[0-9]+' | sort -u || true
)
if [[ ${#MOD_IDS[@]} -eq 0 ]]; then
    echo "[update_mods] 未在 ${SETUP_FILE} 中找到任何 Mod ID。"
    exit 0
fi

CMD=("${STEAMCMD}" "+login" "anonymous")
for id in "${MOD_IDS[@]}"; do
    CMD+=("+workshop_download_item" "322330" "${id}")
done
CMD+=("+quit")

echo "[update_mods] 正在检查/更新 ${#MOD_IDS[@]} 个 Mod..."
if ! "${CMD[@]}"; then
    echo "[update_mods] SteamCMD 首次下载返回非零状态，等待 5s 后重试一次..."
    sleep 5
    "${CMD[@]}"
fi

mkdir -p "${DST_MODS_DIR}"
for id in "${MOD_IDS[@]}"; do
    src="${UGC_ROOT}/${id}"
    dst="${DST_MODS_DIR}/workshop-${id}"
    if [[ ! -d "${src}" ]]; then
        echo "[update_mods][警告] 未找到已下载目录 ${src}，跳过。"
        continue
    fi

    if compgen -G "${src}/*_legacy.bin" > /dev/null; then
        python3 - "${src}" "${dst}" <<'PY'
import glob, os, shutil, sys, zipfile

src_dir, dst_dir = sys.argv[1], sys.argv[2]
bins = sorted(glob.glob(os.path.join(src_dir, "*_legacy.bin")), key=os.path.getmtime)
if not bins:
    sys.exit(0)
bin_path = bins[-1]
marker = os.path.join(dst_dir, ".legacy_bin_stamp")
stamp = f"v2:{os.path.basename(bin_path)}:{os.path.getsize(bin_path)}:{int(os.path.getmtime(bin_path))}"

if not os.path.islink(dst_dir) and os.path.isfile(marker):
    with open(marker, "r", encoding="utf-8") as f:
        if f.read().strip() == stamp and os.path.isfile(os.path.join(dst_dir, "modinfo.lua")):
            print(f"[update_mods] Legacy Mod {os.path.basename(src_dir)} 无变更，跳过解压。")
            sys.exit(0)

# 先解压到同级临时目录，校验成功后再替换，避免损坏压缩包清空旧版本
parent = os.path.dirname(os.path.abspath(dst_dir))
tmp_dir = os.path.join(parent, f".tmp_extract_{os.path.basename(dst_dir)}_{os.getpid()}")
if os.path.exists(tmp_dir):
    shutil.rmtree(tmp_dir)
os.makedirs(tmp_dir, exist_ok=True)

try:
    tmp_real = os.path.realpath(tmp_dir)
    with zipfile.ZipFile(bin_path, "r") as zf:
        for info in zf.infolist():
            rel = info.filename.replace("\\", "/").lstrip("/")
            if not rel or rel.endswith("/"):
                continue
            target = os.path.realpath(os.path.join(tmp_real, rel))
            if not (target == tmp_real or target.startswith(tmp_real + os.sep)):
                continue
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with zf.open(info, "r") as src_f, open(target, "wb") as dst_f:
                shutil.copyfileobj(src_f, dst_f)

    # 若压缩包外多包了一层目录，则自动上移内容
    if not os.path.isfile(os.path.join(tmp_dir, "modinfo.lua")):
        entries = [e for e in os.listdir(tmp_dir) if os.path.isdir(os.path.join(tmp_dir, e))]
        if len(entries) == 1 and os.path.isfile(os.path.join(tmp_dir, entries[0], "modinfo.lua")):
            inner = os.path.join(tmp_dir, entries[0])
            for name in os.listdir(inner):
                shutil.move(os.path.join(inner, name), os.path.join(tmp_dir, name))
            os.rmdir(inner)

    with open(os.path.join(tmp_dir, ".legacy_bin_stamp"), "w", encoding="utf-8") as f:
        f.write(stamp)

    if os.path.islink(dst_dir):
        os.unlink(dst_dir)
    elif os.path.isdir(dst_dir):
        shutil.rmtree(dst_dir)
    os.rename(tmp_dir, dst_dir)
    print(f"[update_mods] 已安全解压 Legacy Mod {os.path.basename(src_dir)}")
except Exception as exc:
    if os.path.exists(tmp_dir):
        shutil.rmtree(tmp_dir, ignore_errors=True)
    print(f"[update_mods][错误] 解压 Legacy Mod {os.path.basename(src_dir)} 失败：{exc}", file=sys.stderr)
    sys.exit(1)
PY
    else
        [[ -d "${dst}" && ! -L "${dst}" ]] && rm -rf "${dst}"
        ln -sfn "${src}" "${dst}"
    fi
done
echo "[update_mods] Mod 同步完成。"
UPDATE_EOF
    chown "${DST_USER}:${DST_USER}" "${UPDATE_MODS_SCRIPT}"
    chmod 755 "${UPDATE_MODS_SCRIPT}"
    bash -n "${UPDATE_MODS_SCRIPT}"
    ok "${UPDATE_MODS_SCRIPT} 已就绪。"
}

# ------------------------------------------------------------------------------
# 写入不含 ExecStartPre 默认更新的 systemd 单元文件
# ------------------------------------------------------------------------------
write_shard_units() {
    info "正在写入 ${MASTER_SVC} 与 ${CAVES_SVC}（不启用默认启动更新）..."
    cat > "${SYSTEMD_DIR}/${MASTER_SVC}" <<EOF
[Unit]
Description=DST Dedicated Server (Master)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${DST_USER}
Group=${DST_USER}
WorkingDirectory=${DST_SERVER_DIR}/bin64
ExecStart=${DST_BIN} -console -cluster ${CLUSTER_NAME} -shard Master
Restart=on-failure
RestartSec=10
TimeoutStopSec=45

[Install]
WantedBy=multi-user.target
EOF

    cat > "${SYSTEMD_DIR}/${CAVES_SVC}" <<EOF
[Unit]
Description=DST Dedicated Server (Caves)
After=network-online.target ${MASTER_SVC}
Wants=network-online.target ${MASTER_SVC}

[Service]
Type=simple
User=${DST_USER}
Group=${DST_USER}
WorkingDirectory=${DST_SERVER_DIR}/bin64
ExecStart=${DST_BIN} -console -cluster ${CLUSTER_NAME} -shard Caves
Restart=on-failure
RestartSec=10
TimeoutStopSec=45

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "${MASTER_SVC}" "${CAVES_SVC}" >/dev/null
    ok "systemd 双分片服务已配置（已关闭默认启动自动更新）。"
}

# 剥离现有服务和 drop-in 中的 ExecStartPre 自动更新钩子
strip_default_update_hooks() {
    local ts bdir changed=0 f
    ts="$(date +%Y%m%d_%H%M%S)"
    bdir="${BACKUP_BASE}/units_${ts}"

    local targets=()
    for f in "${SYSTEMD_DIR}/${MASTER_SVC}" "${SYSTEMD_DIR}/${CAVES_SVC}"; do
        [[ -f "$f" ]] && targets+=("$f")
    done
    local d
    for d in "${SYSTEMD_DIR}/${MASTER_SVC}.d" "${SYSTEMD_DIR}/${CAVES_SVC}.d"; do
        if [[ -d "$d" ]]; then
            while IFS= read -r f; do
                targets+=("$f")
            done < <(find "$d" -maxdepth 1 -type f -name '*.conf')
        fi
    done

    for f in "${targets[@]}"; do
        if grep -qE '^[[:space:]]*ExecStartPre=.*(update_mods\.sh|steamcmd|app_update|workshop_download_item)' "$f"; then
            mkdir -p "${bdir}"
            cp -a "$f" "${bdir}/$(basename "$f").bak"
            sed -i -E '/^[[:space:]]*ExecStartPre=.*(update_mods\.sh|steamcmd|app_update|workshop_download_item)/d' "$f"
            info "已从 ${f} 移除启动自动更新钩子（原文件备份至 ${bdir}）。"
            changed=1
        fi
    done

    if [[ "${changed}" -eq 1 ]]; then
        systemctl daemon-reload
        ok "已关闭启动时默认自动更新（systemctl daemon-reload 完成）。"
    else
        ok "现有服务文件中未发现启动时默认自动更新钩子。"
    fi

    # 检查是否存在旧版 cron 自动更新任务并提示
    local cron_hits=""
    cron_hits="$(crontab -l 2>/dev/null | grep -E 'update_mods\.sh|steamcmd|343050' || true)"
    if [[ -n "${cron_hits}" ]]; then
        warn "检测到 root crontab 中存在可能重复更新的任务，建议确认或清理："
        printf '%s\n' "${cron_hits}" >&2
    fi
    if id "${DST_USER}" >/dev/null 2>&1; then
        cron_hits="$(crontab -u "${DST_USER}" -l 2>/dev/null | grep -E 'update_mods\.sh|steamcmd|343050' || true)"
        if [[ -n "${cron_hits}" ]]; then
            warn "检测到 ${DST_USER} crontab 中存在可能重复更新的任务，建议确认或清理："
            printf '%s\n' "${cron_hits}" >&2
        fi
    fi
}

# ------------------------------------------------------------------------------
# 核心更新函数（调用前必须已通过 stop_shards_safely 停服）
# ------------------------------------------------------------------------------
do_update_game() {
    if [[ ! -f "${STEAMCMD_BIN}" ]]; then
        err "未找到 SteamCMD：${STEAMCMD_BIN}"
        return 1
    fi

    local ts bdir
    ts="$(date +%Y%m%d_%H%M%S)"
    bdir="${BACKUP_BASE}/modcfg_${ts}"
    mkdir -p "${bdir}"

    # 备份 dedicated_server_mods_setup.lua / modsettings.lua，防止 app_update 覆盖
    [[ -f "${MODS_SETUP_FILE}" ]] && cp -a "${MODS_SETUP_FILE}" "${bdir}/dedicated_server_mods_setup.lua"
    [[ -f "${MODSETTINGS_FILE}" ]] && cp -a "${MODSETTINGS_FILE}" "${bdir}/modsettings.lua"

    info "正在通过 SteamCMD 更新 DST 服务端本体（AppID 343050）..."
    mkdir -p "${DST_SERVER_DIR}"
    chown "${DST_USER}:${DST_USER}" "${DST_SERVER_DIR}"

    local rc=0
    if ! run_as_dst "${STEAMCMD_BIN}" +force_install_dir "${DST_SERVER_DIR}" +login anonymous +app_update 343050 +quit; then
        warn "SteamCMD 更新游戏本体首次返回非零状态，等待 5s 后重试一次..."
        sleep 5
        run_as_dst "${STEAMCMD_BIN}" +force_install_dir "${DST_SERVER_DIR}" +login anonymous +app_update 343050 +quit || rc=$?
    fi

    # 还原被备份的 Mod 配置文件
    if [[ -f "${bdir}/dedicated_server_mods_setup.lua" ]]; then
        cp -a "${bdir}/dedicated_server_mods_setup.lua" "${MODS_SETUP_FILE}"
        chown "${DST_USER}:${DST_USER}" "${MODS_SETUP_FILE}"
    fi
    if [[ -f "${bdir}/modsettings.lua" ]]; then
        cp -a "${bdir}/modsettings.lua" "${MODSETTINGS_FILE}"
        chown "${DST_USER}:${DST_USER}" "${MODSETTINGS_FILE}"
    fi
    rm -rf "${bdir}"

    if [[ "${rc}" -ne 0 ]]; then
        err "DST 服务端本体更新失败（退出码 ${rc}）。"
        return "${rc}"
    fi
    ok "DST 服务端本体更新完成（已保护并还原 Mod 清单配置）。"
}

do_update_mods() {
    if [[ ! -f "${UPDATE_MODS_SCRIPT}" ]]; then
        write_update_mods_script
    fi
    info "正在更新并校验 Mod（含 Legacy 反斜杠路径修复）..."
    if ! run_as_dst "${UPDATE_MODS_SCRIPT}"; then
        err "Mod 更新脚本执行失败。"
        return 1
    fi
    local bs_count
    bs_count="$(find "${DST_MODS_DIR}"/workshop-* -maxdepth 2 -name '*\\*' 2>/dev/null | wc -l || true)"
    if [[ "${bs_count}" -eq 0 ]]; then
        ok "Mod 更新完成，未发现反斜杠异常文件名。"
    else
        warn "仍检测到 ${bs_count} 个带反斜杠的文件名，请手动排查。"
    fi
}

_DST_NEED_RESTART=0

_restart_on_exit_if_needed() {
    if [[ "${_DST_NEED_RESTART}" -eq 1 ]]; then
        _DST_NEED_RESTART=0
        start_shards || warn "自动恢复开服时出现异常，请执行 systemctl status ${MASTER_SVC} ${CAVES_SVC} 检查。"
    fi
}

# 停服 → 更新 Mod → 重启
action_update_mods() {
    (
        acquire_lock
        local rc=0
        _DST_NEED_RESTART=0
        trap '_restart_on_exit_if_needed' EXIT
        stop_shards_safely || return 1
        _DST_NEED_RESTART=1
        do_update_mods || rc=$?
        _DST_NEED_RESTART=0
        trap - EXIT
        start_shards || rc=$?
        return "${rc}"
    )
}

# 停服 → 更新游戏 + Mod → 重启（同时供手动与 06:00 定时器使用）
action_update_all() {
    (
        acquire_lock
        local rc=0
        _DST_NEED_RESTART=0
        trap '_restart_on_exit_if_needed' EXIT
        stop_shards_safely || return 1
        _DST_NEED_RESTART=1
        if ! do_update_game; then
            rc=1
            warn "游戏本体更新出错，继续尝试更新 Mod 并恢复开服。"
        fi
        if ! do_update_mods; then
            rc=1
            warn "Mod 更新出错，将尝试恢复开服。"
        fi
        _DST_NEED_RESTART=0
        trap - EXIT
        start_shards || rc=$?
        return "${rc}"
    )
}

# ------------------------------------------------------------------------------
# 可选：每天早上 06:00 自动更新（systemd timer）
# ------------------------------------------------------------------------------
install_self_if_needed() {
    if [[ "${SELF_PATH}" != "${SCRIPT_INSTALL_PATH}" ]]; then
        cp -a "${SELF_PATH}" "${SCRIPT_INSTALL_PATH}"
        chmod 755 "${SCRIPT_INSTALL_PATH}"
        info "已将管理脚本同步至固定路径 ${SCRIPT_INSTALL_PATH}（供定时器调用）。"
    fi
}

enable_daily_autoupdate() {
    local tz_info
    tz_info="$(date '+%Y-%m-%d %H:%M:%S %Z (%z)')"
    info "当前服务器时间：${tz_info}"
    info "将配置每天早上 06:00（服务器本地时区）自动停服 → 更新游戏本体+Mod → 重启。"

    install_self_if_needed

    # 严格遵守：任何配置变动前先停止游戏服务
    stop_shards_safely

    cat > "${SYSTEMD_DIR}/${AUTOUPD_SVC}" <<EOF
[Unit]
Description=DST Daily Auto-Update (Game + Mods + Restart)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash ${SCRIPT_INSTALL_PATH} auto-update
TimeoutStartSec=900
EOF

    cat > "${SYSTEMD_DIR}/${AUTOUPD_TIMER}" <<EOF
[Unit]
Description=Run DST Auto-Update Daily at 06:00

[Timer]
OnCalendar=*-*-* 06:00:00
Persistent=false
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now "${AUTOUPD_TIMER}" >/dev/null
    ok "已开启每天早上 06:00 自动更新定时任务 (${AUTOUPD_TIMER})。"
    info "注：Persistent=false，若机器在 06:00 关机，开机后不会突然补跑重启。"
    systemctl list-timers "${AUTOUPD_TIMER}" --no-pager || true
}

disable_daily_autoupdate() {
    # 严格遵守：任何配置变动前先停止游戏服务
    stop_shards_safely

    if systemctl list-unit-files "${AUTOUPD_TIMER}" 2>/dev/null | grep -q "^${AUTOUPD_TIMER}"; then
        systemctl disable --now "${AUTOUPD_TIMER}" 2>/dev/null || true
    fi
    rm -f "${SYSTEMD_DIR}/${AUTOUPD_TIMER}" "${SYSTEMD_DIR}/${AUTOUPD_SVC}"
    rm -rf "${SYSTEMD_DIR}/${AUTOUPD_SVC}.d" "${SYSTEMD_DIR}/${AUTOUPD_TIMER}.d"
    systemctl daemon-reload
    systemctl reset-failed "${AUTOUPD_SVC}" "${AUTOUPD_TIMER}" 2>/dev/null || true
    ok "已关闭并移除每天早上 06:00 自动更新定时任务。"
}

prompt_autoupdate_choice() {
    local current="未开启"
    if systemctl is-enabled --quiet "${AUTOUPD_TIMER}" 2>/dev/null; then
        current="已开启"
    fi
    echo
    printf '当前服务器时间：%s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z (%z)')"
    printf '每日 06:00 自动更新状态：%s\n' "${current}"
    read -rp "是否开启每天早上 06:00 自动更新（游戏本体 + Mod）并重启？[y/N]: " ans
    if [[ "${ans}" =~ ^[Yy]$ ]]; then
        enable_daily_autoupdate
    else
        if systemctl list-unit-files "${AUTOUPD_TIMER}" 2>/dev/null | grep -q "^${AUTOUPD_TIMER}"; then
            disable_daily_autoupdate
        else
            ok "保持关闭（仅按需手动更新，不在启动时自动更新）。"
        fi
    fi
}

action_configure_autoupdate_menu() {
    while true; do
        echo
        echo "==== 每日 06:00 自动更新设置 ===="
        if systemctl is-enabled --quiet "${AUTOUPD_TIMER}" 2>/dev/null; then
            echo "当前状态：已开启（每天 06:00 自动停服更新游戏本体+Mod 并重启）"
        else
            echo "当前状态：未开启（仅手动更新）"
        fi
        printf '当前服务器时间：%s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z (%z)')"
        echo "1) 开启每天早上 06:00 自动更新（会先停服再应用配置并重启）"
        echo "2) 关闭每天早上 06:00 自动更新（会先停服再应用配置并重启）"
        echo "3) 查看下次触发时间与最近自动更新日志"
        echo "4) 立即执行一次“停服 → 更新游戏+Mod → 重启”"
        echo "0) 返回主菜单"
        read -rp "请选择 [0-4]: " opt
        case "${opt}" in
            1)
                (
                    acquire_lock
                    enable_daily_autoupdate
                    start_shards || true
                )
                ;;
            2)
                (
                    acquire_lock
                    disable_daily_autoupdate
                    start_shards || true
                )
                ;;
            3)
                systemctl list-timers "${AUTOUPD_TIMER}" --no-pager || echo "未启用 ${AUTOUPD_TIMER}"
                echo "--- 最近 30 行日志 ---"
                journalctl -u "${AUTOUPD_SVC}" -n 30 --no-pager || true
                ;;
            4)
                action_update_all || true
                ;;
            0) return 0 ;;
            *) warn "无效选择。" ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 改造现有服务：移除启动默认更新 + 升级 update_mods.sh + 选择是否开 06:00 自动更新
# ------------------------------------------------------------------------------
action_migrate_no_default_update() {
    (
        acquire_lock
        install_self_if_needed
        stop_shards_safely
        strip_default_update_hooks
        write_update_mods_script
        prompt_autoupdate_choice
        start_shards || true
    )
}


# 用户提供的世界初始化配置：从 klei.zip 原样嵌入；仅在目标文件不存在时写入。
install_user_world_defaults() {
    if [[ ! -f "${CLUSTER_DIR}/Master/leveldataoverride.lua" ]]; then
        mkdir -p "$(dirname "${CLUSTER_DIR}/Master/leveldataoverride.lua")"
        base64 -d > "${CLUSTER_DIR}/Master/leveldataoverride.lua" <<'DST_CFG_B64'
cmV0dXJuIHsKICBkZXNjPSLmsLjkuI3nu5PmnZ/nmoTppaXojZLmspnnm5LmqKHlvI/jgIJcCuawuOi/nOWPr+S7peWcqOe7muS4veS5i+mXqOWkjea0u+OAgiIsCiAgaGlkZW1pbmltYXA9ZmFsc2UsCiAgaWQ9IkVORExFU1MiLAogIGxvY2F0aW9uPSJmb3Jlc3QiLAogIG1heF9wbGF5bGlzdF9wb3NpdGlvbj05OTksCiAgbWluX3BsYXlsaXN0X3Bvc2l0aW9uPTAsCiAgbmFtZT0i5peg5bC9IiwKICBudW1yYW5kb21fc2V0X3BpZWNlcz00LAogIG92ZXJyaWRlX2xldmVsX3N0cmluZz1mYWxzZSwKICBvdmVycmlkZXM9ewogICAgYWx0ZXJuYXRlaHVudD0iZGVmYXVsdCIsCiAgICBhbmdyeWJlZXM9ImRlZmF1bHQiLAogICAgYW50bGlvbnRyaWJ1dGU9Im5ldmVyIiwKICAgIGF1dHVtbj0iZGVmYXVsdCIsCiAgICBiYWxhdHJvPSJkZWZhdWx0IiwKICAgIGJhbmFuYWJ1c2hfcG9ydGFscmF0ZT0iZGVmYXVsdCIsCiAgICBiYXNpY3Jlc291cmNlX3JlZ3Jvd3RoPSJhbHdheXMiLAogICAgYmF0c19zZXR0aW5nPSJkZWZhdWx0IiwKICAgIGJlYXJnZXI9ImRlZmF1bHQiLAogICAgYmVlZmFsbz0iZGVmYXVsdCIsCiAgICBiZWVmYWxvaGVhdD0iZGVmYXVsdCIsCiAgICBiZWVxdWVlbj0iZGVmYXVsdCIsCiAgICBiZWVzPSJkZWZhdWx0IiwKICAgIGJlZXNfc2V0dGluZz0iZGVmYXVsdCIsCiAgICBiZXJyeWJ1c2g9ImRlZmF1bHQiLAogICAgYmlyZHM9ImRlZmF1bHQiLAogICAgYm9vbnM9ImRlZmF1bHQiLAogICAgYnJhbmNoaW5nPSJkZWZhdWx0IiwKICAgIGJyaWdodG1hcmVjcmVhdHVyZXM9ImRlZmF1bHQiLAogICAgYnVubnltZW5fc2V0dGluZz0iZGVmYXVsdCIsCiAgICBidXR0ZXJmbHk9ImRlZmF1bHQiLAogICAgYnV6emFyZD0iZGVmYXVsdCIsCiAgICBjYWN0dXM9ImRlZmF1bHQiLAogICAgY2FjdHVzX3JlZ3Jvd3RoPSJkZWZhdWx0IiwKICAgIGNhcnJvdD0iZGVmYXVsdCIsCiAgICBjYXJyb3RzX3JlZ3Jvd3RoPSJkZWZhdWx0IiwKICAgIGNhdGNvb249ImRlZmF1bHQiLAogICAgY2F0Y29vbnM9ImRlZmF1bHQiLAogICAgY2hlc3M9ImRlZmF1bHQiLAogICAgY29va2llY3V0dGVycz0iZGVmYXVsdCIsCiAgICBjcmFia2luZz0iZGVmYXVsdCIsCiAgICBjcm93X2Nhcm5pdmFsPSJlbmFibGVkIiwKICAgIGRhcmtuZXNzPSJkZWZhdWx0IiwKICAgIGRheT0iZGVmYXVsdCIsCiAgICBkYXl3YWxrZXIyPSJkZWZhdWx0IiwKICAgIGRlY2lkdW91c21vbnN0ZXI9ImRlZmF1bHQiLAogICAgZGVjaWR1b3VzdHJlZV9yZWdyb3d0aD0iZGVmYXVsdCIsCiAgICBkZWVyY2xvcHM9ImRlZmF1bHQiLAogICAgZHJhZ29uZmx5PSJkZWZhdWx0IiwKICAgIGRyb3BldmVyeXRoaW5nb25kZXNwYXduPSJkZWZhdWx0IiwKICAgIGV2ZXJncmVlbl9yZWdyb3d0aD0iZGVmYXVsdCIsCiAgICBleHRyYXN0YXJ0aW5naXRlbXM9ImRlZmF1bHQiLAogICAgZXllb2Z0ZXJyb3I9ImRlZmF1bHQiLAogICAgZmlzaHNjaG9vbHM9ImRlZmF1bHQiLAogICAgZmxpbnQ9ImRlZmF1bHQiLAogICAgZmxvd2Vycz0iZGVmYXVsdCIsCiAgICBmbG93ZXJzX3JlZ3Jvd3RoPSJkZWZhdWx0IiwKICAgIGZyb2dyYWluPSJkZWZhdWx0IiwKICAgIGZyb2dzPSJkZWZhdWx0IiwKICAgIGZydWl0Zmx5PSJkZWZhdWx0IiwKICAgIGdob3N0ZW5hYmxlZD0iYWx3YXlzIiwKICAgIGdob3N0c2FuaXR5ZHJhaW49Im5vbmUiLAogICAgZ25hcndhaWw9ImRlZmF1bHQiLAogICAgZ29vc2Vtb29zZT0iZGVmYXVsdCIsCiAgICBncmFzcz0iZGVmYXVsdCIsCiAgICBncmFzc2dla2tvcz0ibmV2ZXIiLAogICAgaGFsbG93ZWRfbmlnaHRzPSJkZWZhdWx0IiwKICAgIGhhc19vY2Vhbj10cnVlLAogICAgaGVhbHRocGVuYWx0eT0ibm9uZSIsCiAgICBob3VuZF9tb3VuZHM9ImRlZmF1bHQiLAogICAgaG91bmRtb3VuZD0iZGVmYXVsdCIsCiAgICBob3VuZHM9ImRlZmF1bHQiLAogICAgaHVuZ2VyPSJkZWZhdWx0IiwKICAgIGh1bnQ9ImRlZmF1bHQiLAogICAganVua3lhcmQ9ImRlZmF1bHQiLAogICAga2VlcF9kaXNjb25uZWN0ZWRfdGlsZXM9dHJ1ZSwKICAgIGtsYXVzPSJkZWZhdWx0IiwKICAgIGtyYW1wdXM9Im9mdGVuIiwKICAgIGxheW91dF9tb2RlPSJMaW5rTm9kZXNCeUtleXMiLAogICAgbGVzc2RhbWFnZXRha2VuPSJub25lIiwKICAgIGxpZWZzPSJkZWZhdWx0IiwKICAgIGxpZ2h0Y3JhYl9wb3J0YWxyYXRlPSJkZWZhdWx0IiwKICAgIGxpZ2h0bmluZz0iZGVmYXVsdCIsCiAgICBsaWdodG5pbmdnb2F0PSJkZWZhdWx0IiwKICAgIGxvb3A9ImRlZmF1bHQiLAogICAgbHVuYXJoYWlsX2ZyZXF1ZW5jeT0iZGVmYXVsdCIsCiAgICBsdXJlcGxhbnRzPSJkZWZhdWx0IiwKICAgIG1hbGJhdHJvc3M9ImRlZmF1bHQiLAogICAgbWFyc2hidXNoPSJkZWZhdWx0IiwKICAgIG1lcm09ImRlZmF1bHQiLAogICAgbWVybXM9ImRlZmF1bHQiLAogICAgbWV0ZW9yc2hvd2Vycz0iZGVmYXVsdCIsCiAgICBtZXRlb3JzcGF3bmVyPSJkZWZhdWx0IiwKICAgIG1vbGVzPSJkZWZhdWx0IiwKICAgIG1vbGVzX3NldHRpbmc9ImRlZmF1bHQiLAogICAgbW9ua2V5dGFpbF9wb3J0YWxyYXRlPSJkZWZhdWx0IiwKICAgIG1vb25fYmVycnlidXNoPSJkZWZhdWx0IiwKICAgIG1vb25fYnVsbGtlbHA9ImRlZmF1bHQiLAogICAgbW9vbl9jYXJyb3Q9ImRlZmF1bHQiLAogICAgbW9vbl9maXNzdXJlPSJkZWZhdWx0IiwKICAgIG1vb25fZnJ1aXRkcmFnb249ImRlZmF1bHQiLAogICAgbW9vbl9ob3RzcHJpbmc9ImRlZmF1bHQiLAogICAgbW9vbl9yb2NrPSJkZWZhdWx0IiwKICAgIG1vb25fc2FwbGluZz0iZGVmYXVsdCIsCiAgICBtb29uX3NwaWRlcj0iZGVmYXVsdCIsCiAgICBtb29uX3NwaWRlcnM9ImRlZmF1bHQiLAogICAgbW9vbl9zdGFyZmlzaD0iZGVmYXVsdCIsCiAgICBtb29uX3RyZWU9ImRlZmF1bHQiLAogICAgbW9vbl90cmVlX3JlZ3Jvd3RoPSJkZWZhdWx0IiwKICAgIG1vc3F1aXRvcz0iZGVmYXVsdCIsCiAgICBtdXNocm9vbT0iZGVmYXVsdCIsCiAgICBtdXRhdGVkX2JlYXJnZXI9ImRlZmF1bHQiLAogICAgbXV0YXRlZF9iaXJkX2dlc3RhbHQ9ImRlZmF1bHQiLAogICAgbXV0YXRlZF9iaXJkcz0iZGVmYXVsdCIsCiAgICBtdXRhdGVkX2J1enphcmRfZ2VzdGFsdD0iZGVmYXVsdCIsCiAgICBtdXRhdGVkX2RlZXJjbG9wcz0iZGVmYXVsdCIsCiAgICBtdXRhdGVkX2hvdW5kcz0iZGVmYXVsdCIsCiAgICBtdXRhdGVkX21lcm09ImRlZmF1bHQiLAogICAgbXV0YXRlZF9zcGlkZXJxdWVlbj0iZGVmYXVsdCIsCiAgICBtdXRhdGVkX3dhcmc9ImRlZmF1bHQiLAogICAgbm9fam9pbmluZ19pc2xhbmRzPXRydWUsCiAgICBub193b3JtaG9sZXNfdG9fZGlzY29ubmVjdGVkX3RpbGVzPXRydWUsCiAgICBvY2Vhbl9idWxsa2VscD0iZGVmYXVsdCIsCiAgICBvY2Vhbl9vdHRlcmRlbnM9ImRlZmF1bHQiLAogICAgb2NlYW5fc2Vhc3RhY2s9Im9jZWFuX2RlZmF1bHQiLAogICAgb2NlYW5fc2hvYWw9ImRlZmF1bHQiLAogICAgb2NlYW5fd2F0ZXJwbGFudD0ib2NlYW5fZGVmYXVsdCIsCiAgICBvY2Vhbl93b2JzdGVyZGVuPSJkZWZhdWx0IiwKICAgIG90dGVyc19zZXR0aW5nPSJkZWZhdWx0IiwKICAgIHBhbG1jb25lX3NlZWRfcG9ydGFscmF0ZT0iZGVmYXVsdCIsCiAgICBwYWxtY29uZXRyZWU9ImRlZmF1bHQiLAogICAgcGFsbWNvbmV0cmVlX3JlZ3Jvd3RoPSJkZWZhdWx0IiwKICAgIHBlbmd1aW5zPSJkZWZhdWx0IiwKICAgIHBlbmd1aW5zX21vb249ImRlZmF1bHQiLAogICAgcGVyZD0iZGVmYXVsdCIsCiAgICBwZXRyaWZpY2F0aW9uPSJkZWZhdWx0IiwKICAgIHBpZ3M9ImRlZmF1bHQiLAogICAgcGlnc19zZXR0aW5nPSJkZWZhdWx0IiwKICAgIHBpcmF0ZXJhaWRzPSJkZWZhdWx0IiwKICAgIHBvbmRzPSJkZWZhdWx0IiwKICAgIHBvcnRhbF9zcGF3bnJhdGU9ImRlZmF1bHQiLAogICAgcG9ydGFscmVzdXJlY3Rpb249ImFsd2F5cyIsCiAgICBwb3dkZXJfbW9ua2V5X3BvcnRhbHJhdGU9ImRlZmF1bHQiLAogICAgcHJlZmFic3dhcHNfc3RhcnQ9ImNsYXNzaWMiLAogICAgcmFiYml0cz0iZGVmYXVsdCIsCiAgICByYWJiaXRzX3NldHRpbmc9ImRlZmF1bHQiLAogICAgcmVlZHM9ImRlZmF1bHQiLAogICAgcmVlZHNfcmVncm93dGg9ImRlZmF1bHQiLAogICAgcmVncm93dGg9ImRlZmF1bHQiLAogICAgcmVzZXR0aW1lPSJub25lIiwKICAgIHJpZnRzX2VuYWJsZWQ9ImRlZmF1bHQiLAogICAgcmlmdHNfZnJlcXVlbmN5PSJkZWZhdWx0IiwKICAgIHJvYWRzPSJkZWZhdWx0IiwKICAgIHJvY2s9ImRlZmF1bHQiLAogICAgcm9ja19pY2U9ImRlZmF1bHQiLAogICAgc2FsdHN0YWNrX3JlZ3Jvd3RoPSJkZWZhdWx0IiwKICAgIHNhcGxpbmc9ImRlZmF1bHQiLAogICAgc2Vhc29uX3N0YXJ0PSJkZWZhdWx0IiwKICAgIHNlYXNvbmFsc3RhcnRpbmdpdGVtcz0iZGVmYXVsdCIsCiAgICBzaGFkb3djcmVhdHVyZXM9ImRlZmF1bHQiLAogICAgc2hhcmtib2k9ImRlZmF1bHQiLAogICAgc2hhcmtzPSJkZWZhdWx0IiwKICAgIHNwYXdubW9kZT0iZml4ZWQiLAogICAgc3Bhd25wcm90ZWN0aW9uPSJkZWZhdWx0IiwKICAgIHNwZWNpYWxldmVudD0iZGVmYXVsdCIsCiAgICBzcGlkZXJfd2FycmlvcnM9ImRlZmF1bHQiLAogICAgc3BpZGVycXVlZW49ImRlZmF1bHQiLAogICAgc3BpZGVycz0iZGVmYXVsdCIsCiAgICBzcGlkZXJzX3NldHRpbmc9ImRlZmF1bHQiLAogICAgc3ByaW5nPSJkZWZhdWx0IiwKICAgIHNxdWlkPSJkZWZhdWx0IiwKICAgIHN0YWdlcGxheXM9ImRlZmF1bHQiLAogICAgc3RhcnRfbG9jYXRpb249ImRlZmF1bHQiLAogICAgc3VtbWVyPSJkZWZhdWx0IiwKICAgIHN1bW1lcmhvdW5kcz0iZGVmYXVsdCIsCiAgICB0YWxsYmlyZHM9ImRlZmF1bHQiLAogICAgdGFza19zZXQ9ImRlZmF1bHQiLAogICAgdGVtcGVyYXR1cmVkYW1hZ2U9ImRlZmF1bHQiLAogICAgdGVudGFjbGVzPSJkZWZhdWx0IiwKICAgIHRlcnJhcml1bWNoZXN0PSJkZWZhdWx0IiwKICAgIHRvdWNoc3RvbmU9Im9mdGVuIiwKICAgIHRyZWVzPSJkZWZhdWx0IiwKICAgIHR1bWJsZXdlZWQ9ImRlZmF1bHQiLAogICAgdHdpZ2d5dHJlZXNfcmVncm93dGg9ImRlZmF1bHQiLAogICAgd2FscnVzPSJkZWZhdWx0IiwKICAgIHdhbHJ1c19zZXR0aW5nPSJkZWZhdWx0IiwKICAgIHdhbmRlcmluZ3RyYWRlcl9lbmFibGVkPSJhbHdheXMiLAogICAgd2FzcHM9ImRlZmF1bHQiLAogICAgd2VhdGhlcj0iZGVmYXVsdCIsCiAgICB3aWxkZmlyZXM9Im5ldmVyIiwKICAgIHdpbnRlcj0iZGVmYXVsdCIsCiAgICB3aW50ZXJob3VuZHM9ImRlZmF1bHQiLAogICAgd2ludGVyc19mZWFzdD0iZW5hYmxlZCIsCiAgICB3b2JzdGVycz0iZGVmYXVsdCIsCiAgICB3b3JsZF9zaXplPSJkZWZhdWx0IiwKICAgIHdvcm1ob2xlX3ByZWZhYj0id29ybWhvbGUiLAogICAgeWVhcl9vZl90aGVfYmVlZmFsbz0iZW5hYmxlZCIsCiAgICB5ZWFyX29mX3RoZV9idW5ueW1hbj0iZW5hYmxlZCIsCiAgICB5ZWFyX29mX3RoZV9jYXJyYXQ9ImVuYWJsZWQiLAogICAgeWVhcl9vZl90aGVfY2F0Y29vbj0iZW5hYmxlZCIsCiAgICB5ZWFyX29mX3RoZV9kcmFnb25mbHk9ImVuYWJsZWQiLAogICAgeWVhcl9vZl90aGVfZ29iYmxlcj0iZW5hYmxlZCIsCiAgICB5ZWFyX29mX3RoZV9rbmlnaHQ9ImVuYWJsZWQiLAogICAgeWVhcl9vZl90aGVfcGlnPSJlbmFibGVkIiwKICAgIHllYXJfb2ZfdGhlX3NuYWtlPSJlbmFibGVkIiwKICAgIHllYXJfb2ZfdGhlX3Zhcmc9ImVuYWJsZWQiIAogIH0sCiAgcGxheXN0eWxlPSJlbmRsZXNzIiwKICByYW5kb21fc2V0X3BpZWNlcz17CiAgICAiU2N1bHB0dXJlc18yIiwKICAgICJTY3VscHR1cmVzXzMiLAogICAgIlNjdWxwdHVyZXNfNCIsCiAgICAiU2N1bHB0dXJlc181IiwKICAgICJDaGVzc3lfMSIsCiAgICAiQ2hlc3N5XzIiLAogICAgIkNoZXNzeV8zIiwKICAgICJDaGVzc3lfNCIsCiAgICAiQ2hlc3N5XzUiLAogICAgIkNoZXNzeV82IiwKICAgICJNYXh3ZWxsMSIsCiAgICAiTWF4d2VsbDIiLAogICAgIk1heHdlbGwzIiwKICAgICJNYXh3ZWxsNCIsCiAgICAiTWF4d2VsbDYiLAogICAgIk1heHdlbGw3IiwKICAgICJXYXJ6b25lXzEiLAogICAgIldhcnpvbmVfMiIsCiAgICAiV2Fyem9uZV8zIiAKICB9LAogIHJlcXVpcmVkX3ByZWZhYnM9eyAibXVsdGlwbGF5ZXJfcG9ydGFsIiB9LAogIHJlcXVpcmVkX3NldHBpZWNlcz17ICJTY3VscHR1cmVzXzEiLCAiTWF4d2VsbDUiIH0sCiAgc2V0dGluZ3NfZGVzYz0i5rC45LiN57uT5p2f55qE6aWl6I2S5rKZ55uS5qih5byP44CCXArmsLjov5zlj6/ku6XlnKjnu5rkuL3kuYvpl6jlpI3mtLvjgIIiLAogIHNldHRpbmdzX2lkPSJFTkRMRVNTIiwKICBzZXR0aW5nc19uYW1lPSLml6DlsL0iLAogIHN1YnN0aXR1dGVzPXsgIH0sCiAgdmVyc2lvbj00LAogIHdvcmxkZ2VuX2Rlc2M9IuawuOS4jee7k+adn+eahOmlpeiNkuaymeebkuaooeW8j+OAglwK5rC46L+c5Y+v5Lul5Zyo57ua5Li95LmL6Zeo5aSN5rS744CCIiwKICB3b3JsZGdlbl9pZD0iRU5ETEVTUyIsCiAgd29ybGRnZW5fbmFtZT0i5peg5bC9IiAKfQ==
DST_CFG_B64
        ok "已导入用户世界配置：Master/leveldataoverride.lua"
    else
        info "检测到已有 Master/leveldataoverride.lua，为保护现有世界配置不覆盖。"
    fi
    if [[ ! -f "${CLUSTER_DIR}/Caves/leveldataoverride.lua" ]]; then
        mkdir -p "$(dirname "${CLUSTER_DIR}/Caves/leveldataoverride.lua")"
        base64 -d > "${CLUSTER_DIR}/Caves/leveldataoverride.lua" <<'DST_CFG_B64'
cmV0dXJuIHsKICBiYWNrZ3JvdW5kX25vZGVfcmFuZ2U9eyAwLCAxIH0sCiAgZGVzYz0i5o6i5p+l5rSe56m04oCm4oCmIOS4gOi1t++8gSIsCiAgaGlkZW1pbmltYXA9ZmFsc2UsCiAgaWQ9IkRTVF9DQVZFIiwKICBsb2NhdGlvbj0iY2F2ZSIsCiAgbWF4X3BsYXlsaXN0X3Bvc2l0aW9uPTk5OSwKICBtaW5fcGxheWxpc3RfcG9zaXRpb249MCwKICBuYW1lPSLmtJ7nqbQiLAogIG51bXJhbmRvbV9zZXRfcGllY2VzPTAsCiAgb3ZlcnJpZGVfbGV2ZWxfc3RyaW5nPWZhbHNlLAogIG92ZXJyaWRlcz17CiAgICBhY2lkcmFpbl9lbmFibGVkPSJhbHdheXMiLAogICAgYXRyaXVtZ2F0ZT0iZGVmYXVsdCIsCiAgICBiYW5hbmE9ImRlZmF1bHQiLAogICAgYmFzaWNyZXNvdXJjZV9yZWdyb3d0aD0iYWx3YXlzIiwKICAgIGJhdF9ib3NzPSJkZWZhdWx0IiwKICAgIGJhdHM9ImRlZmF1bHQiLAogICAgYmF0c19zZXR0aW5nPSJkZWZhdWx0IiwKICAgIGJlZWZhbG9oZWF0PSJkZWZhdWx0IiwKICAgIGJlcnJ5YnVzaD0iZGVmYXVsdCIsCiAgICBib29ucz0iZGVmYXVsdCIsCiAgICBicmFuY2hpbmc9ImRlZmF1bHQiLAogICAgYnJpZ2h0bWFyZWNyZWF0dXJlcz0iZGVmYXVsdCIsCiAgICBidW5ueW1lbj0iZGVmYXVsdCIsCiAgICBidW5ueW1lbl9zZXR0aW5nPSJkZWZhdWx0IiwKICAgIGNhdmVfcG9uZHM9ImRlZmF1bHQiLAogICAgY2F2ZV9zcGlkZXJzPSJkZWZhdWx0IiwKICAgIGNhdmVsaWdodD0iZGVmYXVsdCIsCiAgICBjaGVzcz0iZGVmYXVsdCIsCiAgICBjaGVzdF9taW1pY3M9ImRlZmF1bHQiLAogICAgY3Jvd19jYXJuaXZhbD0iZW5hYmxlZCIsCiAgICBkYXJrbmVzcz0iZGVmYXVsdCIsCiAgICBkYXk9ImRlZmF1bHQiLAogICAgZGF5d2Fsa2VyPSJkZWZhdWx0IiwKICAgIGRyb3BldmVyeXRoaW5nb25kZXNwYXduPSJkZWZhdWx0IiwKICAgIGR1c3Rtb3Rocz0iZGVmYXVsdCIsCiAgICBlYXJ0aHF1YWtlcz0iZGVmYXVsdCIsCiAgICBldmVyZ3JlZW5fcmVncm93dGg9ImRlZmF1bHQiLAogICAgZXh0cmFzdGFydGluZ2l0ZW1zPSJkZWZhdWx0IiwKICAgIGZlcm49ImRlZmF1bHQiLAogICAgZmlzc3VyZT0iZGVmYXVsdCIsCiAgICBmbGludD0iZGVmYXVsdCIsCiAgICBmbG93ZXJfY2F2ZT0iZGVmYXVsdCIsCiAgICBmbG93ZXJfY2F2ZV9yZWdyb3d0aD0iZGVmYXVsdCIsCiAgICBmcnVpdGZseT0iZGVmYXVsdCIsCiAgICBnaG9zdGVuYWJsZWQ9ImFsd2F5cyIsCiAgICBnaG9zdHNhbml0eWRyYWluPSJub25lIiwKICAgIGdyYXNzPSJkZWZhdWx0IiwKICAgIGdyYXNzZ2Vra29zPSJkZWZhdWx0IiwKICAgIGhhbGxvd2VkX25pZ2h0cz0iZGVmYXVsdCIsCiAgICBoZWFsdGhwZW5hbHR5PSJub25lIiwKICAgIGh1bmdlcj0iZGVmYXVsdCIsCiAgICBpdGVtbWltaWNzPSJkZWZhdWx0IiwKICAgIGtyYW1wdXM9Im9mdGVuIiwKICAgIGxheW91dF9tb2RlPSJSZXN0cmljdE5vZGVzQnlLZXkiLAogICAgbGVzc2RhbWFnZXRha2VuPSJub25lIiwKICAgIGxpY2hlbj0iZGVmYXVsdCIsCiAgICBsaWVmcz0iZGVmYXVsdCIsCiAgICBsaWdodGZsaWVyX2Zsb3dlcl9yZWdyb3d0aD0iZGVmYXVsdCIsCiAgICBsaWdodGZsaWVycz0iZGVmYXVsdCIsCiAgICBsb29wPSJkZWZhdWx0IiwKICAgIG1hcnNoYnVzaD0iZGVmYXVsdCIsCiAgICBtZXJtcz0iZGVmYXVsdCIsCiAgICBtb2xlYmF0cz0iZGVmYXVsdCIsCiAgICBtb2xlc19zZXR0aW5nPSJkZWZhdWx0IiwKICAgIG1vbmtleT0iZGVmYXVsdCIsCiAgICBtb25rZXlfc2V0dGluZz0iZGVmYXVsdCIsCiAgICBtb29uX3NwaWRlcj0iZGVmYXVsdCIsCiAgICBtdXNoZ25vbWU9ImRlZmF1bHQiLAogICAgbXVzaHJvb209ImRlZmF1bHQiLAogICAgbXVzaHRyZWU9ImRlZmF1bHQiLAogICAgbXVzaHRyZWVfbW9vbl9yZWdyb3d0aD0iZGVmYXVsdCIsCiAgICBtdXNodHJlZV9yZWdyb3d0aD0iZGVmYXVsdCIsCiAgICBtdXRhdGVkX2JpcmRzPSJkZWZhdWx0IiwKICAgIG11dGF0ZWRfbWVybT0iZGVmYXVsdCIsCiAgICBtdXRhdGVkX3NwaWRlcnF1ZWVuPSJkZWZhdWx0IiwKICAgIG5pZ2h0bWFyZWNyZWF0dXJlcz0iZGVmYXVsdCIsCiAgICBwaWdzX3NldHRpbmc9ImRlZmF1bHQiLAogICAgcG9ydGFscmVzdXJlY3Rpb249ImFsd2F5cyIsCiAgICBwcmVmYWJzd2Fwc19zdGFydD0iY2xhc3NpYyIsCiAgICByZWVkcz0iZGVmYXVsdCIsCiAgICByZWVkc19yZWdyb3d0aD0iZGVmYXVsdCIsCiAgICByZWdyb3d0aD0iZGVmYXVsdCIsCiAgICByZXNldHRpbWU9Im5vbmUiLAogICAgcmlmdHNfZW5hYmxlZF9jYXZlPSJkZWZhdWx0IiwKICAgIHJpZnRzX2ZyZXF1ZW5jeV9jYXZlPSJkZWZhdWx0IiwKICAgIHJvYWRzPSJuZXZlciIsCiAgICByb2NrPSJkZWZhdWx0IiwKICAgIHJvY2t5PSJkZWZhdWx0IiwKICAgIHJvY2t5X2Jvc3M9ImRlZmF1bHQiLAogICAgcm9ja3lfc2V0dGluZz0iZGVmYXVsdCIsCiAgICBzYXBsaW5nPSJkZWZhdWx0IiwKICAgIHNlYXNvbl9zdGFydD0iZGVmYXVsdCIsCiAgICBzZWFzb25hbHN0YXJ0aW5naXRlbXM9ImRlZmF1bHQiLAogICAgc2hhZG93Y3JlYXR1cmVzPSJkZWZhdWx0IiwKICAgIHNsdXJwZXI9ImRlZmF1bHQiLAogICAgc2x1cnRsZXM9ImRlZmF1bHQiLAogICAgc2x1cnRsZXNfc2V0dGluZz0iZGVmYXVsdCIsCiAgICBzbnVydGxlcz0iZGVmYXVsdCIsCiAgICBzcGF3bm1vZGU9ImZpeGVkIiwKICAgIHNwYXducHJvdGVjdGlvbj0iZGVmYXVsdCIsCiAgICBzcGVjaWFsZXZlbnQ9ImRlZmF1bHQiLAogICAgc3BpZGVyX2Ryb3BwZXI9ImRlZmF1bHQiLAogICAgc3BpZGVyX2hpZGVyPSJkZWZhdWx0IiwKICAgIHNwaWRlcl9zcGl0dGVyPSJkZWZhdWx0IiwKICAgIHNwaWRlcl93YXJyaW9ycz0iZGVmYXVsdCIsCiAgICBzcGlkZXJxdWVlbj0iZGVmYXVsdCIsCiAgICBzcGlkZXJzPSJkZWZhdWx0IiwKICAgIHNwaWRlcnNfc2V0dGluZz0iZGVmYXVsdCIsCiAgICBzdGFydF9sb2NhdGlvbj0iY2F2ZXMiLAogICAgdGFza19zZXQ9ImNhdmVfZGVmYXVsdCIsCiAgICB0ZW1wZXJhdHVyZWRhbWFnZT0iZGVmYXVsdCIsCiAgICB0ZW50YWNsZXM9ImRlZmF1bHQiLAogICAgdG9hZHN0b29sPSJkZWZhdWx0IiwKICAgIHRvdWNoc3RvbmU9Im9mdGVuIiwKICAgIHRyZWVfcm9jaz0iZGVmYXVsdCIsCiAgICB0cmVlX3JvY2tfcmVncm93dGg9ImRlZmF1bHQiLAogICAgdHJlZXM9ImRlZmF1bHQiLAogICAgdHdpZ2d5dHJlZXNfcmVncm93dGg9ImRlZmF1bHQiLAogICAgd2VhdGhlcj0iZGVmYXVsdCIsCiAgICB3aW50ZXJzX2ZlYXN0PSJlbmFibGVkIiwKICAgIHdvcmxkX3NpemU9ImRlZmF1bHQiLAogICAgd29ybWF0dGFja3M9ImRlZmF1bHQiLAogICAgd29ybWF0dGFja3NfYm9zcz0iZGVmYXVsdCIsCiAgICB3b3JtaG9sZV9wcmVmYWI9InRlbnRhY2xlX3BpbGxhciIsCiAgICB3b3JtbGlnaHRzPSJkZWZhdWx0IiwKICAgIHdvcm1zPSJkZWZhdWx0IiwKICAgIHllYXJfb2ZfdGhlX2JlZWZhbG89ImVuYWJsZWQiLAogICAgeWVhcl9vZl90aGVfYnVubnltYW49ImVuYWJsZWQiLAogICAgeWVhcl9vZl90aGVfY2FycmF0PSJlbmFibGVkIiwKICAgIHllYXJfb2ZfdGhlX2NhdGNvb249ImVuYWJsZWQiLAogICAgeWVhcl9vZl90aGVfZHJhZ29uZmx5PSJlbmFibGVkIiwKICAgIHllYXJfb2ZfdGhlX2dvYmJsZXI9ImVuYWJsZWQiLAogICAgeWVhcl9vZl90aGVfa25pZ2h0PSJlbmFibGVkIiwKICAgIHllYXJfb2ZfdGhlX3BpZz0iZW5hYmxlZCIsCiAgICB5ZWFyX29mX3RoZV9zbmFrZT0iZW5hYmxlZCIsCiAgICB5ZWFyX29mX3RoZV92YXJnPSJlbmFibGVkIiAKICB9LAogIHJlcXVpcmVkX3ByZWZhYnM9eyAibXVsdGlwbGF5ZXJfcG9ydGFsIiB9LAogIHNldHRpbmdzX2Rlc2M9IuaOouafpea0nueptOKApuKApiDkuIDotbfvvIEiLAogIHNldHRpbmdzX2lkPSJEU1RfQ0FWRSIsCiAgc2V0dGluZ3NfbmFtZT0i5rSe56m0IiwKICBzdWJzdGl0dXRlcz17ICB9LAogIHZlcnNpb249NCwKICB3b3JsZGdlbl9kZXNjPSLmjqLmn6XmtJ7nqbTigKbigKYg5LiA6LW377yBIiwKICB3b3JsZGdlbl9pZD0iRFNUX0NBVkUiLAogIHdvcmxkZ2VuX25hbWU9Iua0nueptCIgCn0=
DST_CFG_B64
        ok "已导入用户世界配置：Caves/leveldataoverride.lua"
    else
        info "检测到已有 Caves/leveldataoverride.lua，为保护现有世界配置不覆盖。"
    fi
    if [[ ! -f "${CLUSTER_DIR}/Master/modoverrides.lua" ]]; then
        mkdir -p "$(dirname "${CLUSTER_DIR}/Master/modoverrides.lua")"
        base64 -d > "${CLUSTER_DIR}/Master/modoverrides.lua" <<'DST_CFG_B64'
cmV0dXJuIHsKICBbIndvcmtzaG9wLTEyMDcyNjkwNTgiXT17IGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17ICB9LCBlbmFibGVkPXRydWUgfSwKICBbIndvcmtzaG9wLTE4OTgxODE5MTMiXT17IGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17ICB9LCBlbmFibGVkPXRydWUgfSwKICBbIndvcmtzaG9wLTIwNzgyNDM1ODEiXT17CiAgICBjb25maWd1cmF0aW9uX29wdGlvbnM9eyBCbHVlPTAsIERpc3BsYXk9InRhcmdldCIsIEdyZWVuPTAsIFByb2plY3RpbGU9dHJ1ZSwgUmVkPTEsIFR5cGU9ImhpdCIgfSwKICAgIGVuYWJsZWQ9dHJ1ZSAKICB9LAogIFsid29ya3Nob3AtMjI4NzMwMzExOSJdPXsKICAgIGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17CiAgICAgIFsiIl09ZmFsc2UsCiAgICAgIFNob3dfbmF1Z2h0aW5lc3M9dHJ1ZSwKICAgICAgU2hvd19yYW5nZT10cnVlLAogICAgICBUX2Nyb3BfbW9kZT0yLAogICAgICBjaGVzdEI9LTEsCiAgICAgIGNoZXN0Rz0tMSwKICAgICAgY2hlc3RSPS0xLAogICAgICBkaXNwbGF5X2hwPTEsCiAgICAgIGZvb2RfZXN0aW1hdGlvbj0tMSwKICAgICAgZm9vZF9vcmRlcj0wLAogICAgICBmb29kX3N0eWxlPTAsCiAgICAgIGhpZ2hsaWdodF9jb250YWluZXJzPXRydWUsCiAgICAgIGhpZ2hsaWdodF9ncm91bmQ9dHJ1ZSwKICAgICAgaGlnaGxpZ2h0X2ludmVudG9yeT10cnVlLAogICAgICBpdGVtX2luZm9fbW9kPTAsCiAgICAgIGxhbmc9ImF1dG8iLAogICAgICBwZXJpc2hfc3R5bGU9MiwKICAgICAgc2hvd19idWRkbGVfaXRlbT0xLAogICAgICBzaG93X2Zvb2RfdW5pdHM9LTEsCiAgICAgIHNob3dfZnVlbD10cnVlLAogICAgICBzaG93X2Z1ZWxlZD0zLAogICAgICBzaG93X2l0ZW1taW1pYz10cnVlLAogICAgICBzaG93X2tsYXVzX3NhY2tfbG9vdD0wLAogICAgICBzaG93X251dHJpZW50cz0xLAogICAgICBzaG93X3BsYW5hcl9yZXNpc3Q9dHJ1ZSwKICAgICAgc2hvd191c2VzPS0xLAogICAgICB1c2VfYmV0YTI9dHJ1ZSAKICAgIH0sCiAgICBlbmFibGVkPXRydWUgCiAgfSwKICBbIndvcmtzaG9wLTI1NzIyNDQ4ODQiXT17CiAgICBjb25maWd1cmF0aW9uX29wdGlvbnM9eyBSZXN0YXJ0X0Ryb3BfSXRlbXM9dHJ1ZSwgaXRlbV9oYXVudGFibGU9dHJ1ZSB9LAogICAgZW5hYmxlZD10cnVlIAogIH0sCiAgWyJ3b3Jrc2hvcC0yNzUzNzc0NjAxIl09ewogICAgY29uZmlndXJhdGlvbl9vcHRpb25zPXsKICAgICAgWyIiXT0wLAogICAgICBidXR0b25fY2FuX2JlX21vdmVkPXRydWUsCiAgICAgIHJiX2NkPWZhbHNlLAogICAgICByYl9wZW5hbHR5PWZhbHNlLAogICAgICByYl9zd2l0Y2g9dHJ1ZSwKICAgICAgdGJfYWRtaW5fZGVsZXRlPWZhbHNlLAogICAgICB0Yl9hbm5vdW5jZT10cnVlLAogICAgICB0Yl9jb25zdW1lPWZhbHNlLAogICAgICB0Yl9zd2l0Y2g9dHJ1ZSAKICAgIH0sCiAgICBlbmFibGVkPXRydWUgCiAgfSwKICBbIndvcmtzaG9wLTM0NzA3OTk1MyJdPXsKICAgIGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17IERGVl9MYW5ndWFnZT0iRU4iLCBERlZfTWluaW1hbE1vZGU9ImRlZmF1bHQiIH0sCiAgICBlbmFibGVkPXRydWUgCiAgfSwKICBbIndvcmtzaG9wLTM2MjE3NTk3OSJdPXsgY29uZmlndXJhdGlvbl9vcHRpb25zPXsgWyJEcmF3IG92ZXIgRm9XIl09ImRpc2FibGVkIiB9LCBlbmFibGVkPXRydWUgfSwKICBbIndvcmtzaG9wLTM3NTg1MDU5MyJdPXsgY29uZmlndXJhdGlvbl9vcHRpb25zPXsgIH0sIGVuYWJsZWQ9dHJ1ZSB9LAogIFsid29ya3Nob3AtMzc4MTYwOTczIl09ewogICAgY29uZmlndXJhdGlvbl9vcHRpb25zPXsKICAgICAgRU5BQkxFUElOR1M9dHJ1ZSwKICAgICAgRklSRU9QVElPTlM9MiwKICAgICAgT1ZFUlJJREVNT0RFPWZhbHNlLAogICAgICBTSEFSRU1JTklNQVBQUk9HUkVTUz10cnVlLAogICAgICBTSE9XRklSRUlDT05TPXRydWUsCiAgICAgIFNIT1dQTEFZRVJJQ09OUz10cnVlLAogICAgICBTSE9XUExBWUVSU09QVElPTlM9MiAKICAgIH0sCiAgICBlbmFibGVkPXRydWUgCiAgfSwKICBbIndvcmtzaG9wLTM4MzE3MTA5ODciXT17IGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17ICB9LCBlbmFibGVkPXRydWUgfSAgIAp9
DST_CFG_B64
        ok "已导入用户世界配置：Master/modoverrides.lua"
    else
        info "检测到已有 Master/modoverrides.lua，为保护现有世界配置不覆盖。"
    fi
    if [[ ! -f "${CLUSTER_DIR}/Caves/modoverrides.lua" ]]; then
        mkdir -p "$(dirname "${CLUSTER_DIR}/Caves/modoverrides.lua")"
        base64 -d > "${CLUSTER_DIR}/Caves/modoverrides.lua" <<'DST_CFG_B64'
cmV0dXJuIHsKICBbIndvcmtzaG9wLTEyMDcyNjkwNTgiXT17IGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17ICB9LCBlbmFibGVkPXRydWUgfSwKICBbIndvcmtzaG9wLTE4OTgxODE5MTMiXT17IGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17ICB9LCBlbmFibGVkPXRydWUgfSwKICBbIndvcmtzaG9wLTIwNzgyNDM1ODEiXT17CiAgICBjb25maWd1cmF0aW9uX29wdGlvbnM9eyBCbHVlPTAsIERpc3BsYXk9InRhcmdldCIsIEdyZWVuPTAsIFByb2plY3RpbGU9dHJ1ZSwgUmVkPTEsIFR5cGU9ImhpdCIgfSwKICAgIGVuYWJsZWQ9dHJ1ZSAKICB9LAogIFsid29ya3Nob3AtMjI4NzMwMzExOSJdPXsKICAgIGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17CiAgICAgIFsiIl09ZmFsc2UsCiAgICAgIFNob3dfbmF1Z2h0aW5lc3M9dHJ1ZSwKICAgICAgU2hvd19yYW5nZT10cnVlLAogICAgICBUX2Nyb3BfbW9kZT0yLAogICAgICBjaGVzdEI9LTEsCiAgICAgIGNoZXN0Rz0tMSwKICAgICAgY2hlc3RSPS0xLAogICAgICBkaXNwbGF5X2hwPTEsCiAgICAgIGZvb2RfZXN0aW1hdGlvbj0tMSwKICAgICAgZm9vZF9vcmRlcj0wLAogICAgICBmb29kX3N0eWxlPTAsCiAgICAgIGhpZ2hsaWdodF9jb250YWluZXJzPXRydWUsCiAgICAgIGhpZ2hsaWdodF9ncm91bmQ9dHJ1ZSwKICAgICAgaGlnaGxpZ2h0X2ludmVudG9yeT10cnVlLAogICAgICBpdGVtX2luZm9fbW9kPTAsCiAgICAgIGxhbmc9ImF1dG8iLAogICAgICBwZXJpc2hfc3R5bGU9MiwKICAgICAgc2hvd19idWRkbGVfaXRlbT0xLAogICAgICBzaG93X2Zvb2RfdW5pdHM9LTEsCiAgICAgIHNob3dfZnVlbD10cnVlLAogICAgICBzaG93X2Z1ZWxlZD0zLAogICAgICBzaG93X2l0ZW1taW1pYz10cnVlLAogICAgICBzaG93X2tsYXVzX3NhY2tfbG9vdD0wLAogICAgICBzaG93X251dHJpZW50cz0xLAogICAgICBzaG93X3BsYW5hcl9yZXNpc3Q9dHJ1ZSwKICAgICAgc2hvd191c2VzPS0xLAogICAgICB1c2VfYmV0YTI9dHJ1ZSAKICAgIH0sCiAgICBlbmFibGVkPXRydWUgCiAgfSwKICBbIndvcmtzaG9wLTI1NzIyNDQ4ODQiXT17CiAgICBjb25maWd1cmF0aW9uX29wdGlvbnM9eyBSZXN0YXJ0X0Ryb3BfSXRlbXM9dHJ1ZSwgaXRlbV9oYXVudGFibGU9dHJ1ZSB9LAogICAgZW5hYmxlZD10cnVlIAogIH0sCiAgWyJ3b3Jrc2hvcC0yNzUzNzc0NjAxIl09ewogICAgY29uZmlndXJhdGlvbl9vcHRpb25zPXsKICAgICAgWyIiXT0wLAogICAgICBidXR0b25fY2FuX2JlX21vdmVkPXRydWUsCiAgICAgIHJiX2NkPWZhbHNlLAogICAgICByYl9wZW5hbHR5PWZhbHNlLAogICAgICByYl9zd2l0Y2g9dHJ1ZSwKICAgICAgdGJfYWRtaW5fZGVsZXRlPWZhbHNlLAogICAgICB0Yl9hbm5vdW5jZT10cnVlLAogICAgICB0Yl9jb25zdW1lPWZhbHNlLAogICAgICB0Yl9zd2l0Y2g9dHJ1ZSAKICAgIH0sCiAgICBlbmFibGVkPXRydWUgCiAgfSwKICBbIndvcmtzaG9wLTM0NzA3OTk1MyJdPXsKICAgIGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17IERGVl9MYW5ndWFnZT0iRU4iLCBERlZfTWluaW1hbE1vZGU9ImRlZmF1bHQiIH0sCiAgICBlbmFibGVkPXRydWUgCiAgfSwKICBbIndvcmtzaG9wLTM2MjE3NTk3OSJdPXsgY29uZmlndXJhdGlvbl9vcHRpb25zPXsgWyJEcmF3IG92ZXIgRm9XIl09ImRpc2FibGVkIiB9LCBlbmFibGVkPXRydWUgfSwKICBbIndvcmtzaG9wLTM3NTg1MDU5MyJdPXsgY29uZmlndXJhdGlvbl9vcHRpb25zPXsgIH0sIGVuYWJsZWQ9dHJ1ZSB9LAogIFsid29ya3Nob3AtMzc4MTYwOTczIl09ewogICAgY29uZmlndXJhdGlvbl9vcHRpb25zPXsKICAgICAgRU5BQkxFUElOR1M9dHJ1ZSwKICAgICAgRklSRU9QVElPTlM9MiwKICAgICAgT1ZFUlJJREVNT0RFPWZhbHNlLAogICAgICBTSEFSRU1JTklNQVBQUk9HUkVTUz10cnVlLAogICAgICBTSE9XRklSRUlDT05TPXRydWUsCiAgICAgIFNIT1dQTEFZRVJJQ09OUz10cnVlLAogICAgICBTSE9XUExBWUVSU09QVElPTlM9MiAKICAgIH0sCiAgICBlbmFibGVkPXRydWUgCiAgfSwKICBbIndvcmtzaG9wLTM4MzE3MTA5ODciXT17IGNvbmZpZ3VyYXRpb25fb3B0aW9ucz17ICB9LCBlbmFibGVkPXRydWUgfSAgIAp9
DST_CFG_B64
        ok "已导入用户世界配置：Caves/modoverrides.lua"
    else
        info "检测到已有 Caves/modoverrides.lua，为保护现有世界配置不覆盖。"
    fi
}

# ------------------------------------------------------------------------------
# 一键安装 / 初始化环境（Debian 12+ x64）
# ------------------------------------------------------------------------------
action_install() {
    (
        acquire_lock
        install_self_if_needed

    if is_any_shard_active; then
        stop_shards_safely
    fi

    info "正在检查并安装系统依赖..."
    if ! dpkg --print-foreign-architectures | grep -qx 'i386'; then
        dpkg --add-architecture i386
    fi
    apt-get update
    apt-get install -y lib32gcc-s1 libcurl3-gnutls curl tar ca-certificates python3 iproute2 procps util-linux

    if ! id "${DST_USER}" >/dev/null 2>&1; then
        info "正在创建非 root 用户 ${DST_USER}..."
        useradd -m -s /bin/bash "${DST_USER}"
    fi

    if [[ ! -f "${STEAMCMD_BIN}" ]]; then
        info "正在下载并安装 SteamCMD..."
        mkdir -p "${STEAMCMD_DIR}"
        chown "${DST_USER}:${DST_USER}" "${STEAMCMD_DIR}"
        run_as_dst bash -c "cd '${STEAMCMD_DIR}' && curl -fsSL 'https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz' | tar -xz"
    else
        ok "SteamCMD 已存在，跳过下载。"
    fi

    if [[ ! -f "${DST_BIN}" ]]; then
        do_update_game
    else
        ok "检测到 DST 服务端已安装（${DST_BIN}），本次不默认强制更新本体。"
    fi

    # 仅在配置文件缺失时生成默认模板，绝不覆盖已有存档或配置
    mkdir -p "${CLUSTER_DIR}/Master" "${CLUSTER_DIR}/Caves" "${DST_MODS_DIR}"
    install_user_world_defaults
    if [[ ! -f "${CLUSTER_DIR}/cluster.ini" ]]; then
        local ckey cname cdesc cpass
        echo
        info "接下来配置房间基本信息（直接回车则使用默认值）："
        read -rp "请输入房间名称 [默认: My DST Server]: " cname
        cname="${cname:-My DST Server}"
        read -rp "请输入房间描述 [默认: DST Dedicated Server]: " cdesc
        cdesc="${cdesc:-DST Dedicated Server}"
        read -rsp "请输入房间密码（输入不回显，留空则无密码）: " cpass
        echo

        ckey="dst_$(od -An -N8 -tx1 /dev/urandom | tr -d " \n")"
        cat > "${CLUSTER_DIR}/cluster.ini" <<EOF
[GAMEPLAY]
game_mode = survival
max_players = 8
pvp = false
pause_when_empty = true

[NETWORK]
cluster_description = ${cdesc}
cluster_name = ${cname}
cluster_intention = cooperative
cluster_password = ${cpass}

[MISC]
console_enabled = true

[SHARD]
shard_enabled = true
bind_ip = 127.0.0.1
master_ip = 127.0.0.1
master_port = 10889
cluster_key = ${ckey}
EOF
        ok "已生成 cluster.ini（房间名: ${cname}，密码: $([[ -n "${cpass}" ]] && echo "已设置" || echo "无")）。"
    fi

    if [[ ! -f "${CLUSTER_DIR}/Master/server.ini" ]]; then
        cat > "${CLUSTER_DIR}/Master/server.ini" <<EOF
[NETWORK]
server_port = 11000

[SHARD]
is_master = true
name = Master
id = 1

[STEAM]
master_server_port = 27018
authentication_port = 8768
EOF
    fi

    if [[ ! -f "${CLUSTER_DIR}/Caves/server.ini" ]]; then
        cat > "${CLUSTER_DIR}/Caves/server.ini" <<EOF
[NETWORK]
server_port = 10999

[SHARD]
is_master = false
name = Caves
id = 2

[STEAM]
master_server_port = 27019
authentication_port = 8769
EOF
    fi

    if [[ ! -f "${CLUSTER_DIR}/Caves/worldgenoverride.lua" ]]; then
        cat > "${CLUSTER_DIR}/Caves/worldgenoverride.lua" <<EOF
KLEI     1 return {
    override_enabled = true,
    preset = "DST_CAVE",
}
EOF
    fi

    if [[ ! -f "${MODS_SETUP_FILE}" ]]; then
        cat > "${MODS_SETUP_FILE}" <<EOF
-- 使用 update_mods.sh 统一管理下载与解压；注释态条目也会被管理脚本识别
EOF
    fi

    # 交互配置管理员 Klei ID 与初始 Mod。重复执行选项 1 时不覆盖已有名单/分片配置。
    echo
    info "配置管理员（DST Klei 用户 ID，通常以 KU_ 开头；多个 ID 用空格或逗号分隔）"
    read -rp "请输入管理员 Klei ID（留空跳过）: " admin_ids
    admin_ids="${admin_ids//,/ }"
    if [[ -n "${admin_ids//[[:space:]]/}" ]]; then
        touch "${CLUSTER_DIR}/adminlist.txt"
        for admin_id in ${admin_ids}; do
            if [[ "${admin_id}" =~ ^KU_[A-Za-z0-9_-]+$ ]]; then
                if ! grep -Fxq "${admin_id}" "${CLUSTER_DIR}/adminlist.txt"; then
                    printf '%s\n' "${admin_id}" >> "${CLUSTER_DIR}/adminlist.txt"
                    ok "已添加管理员：${admin_id}"
                else
                    info "管理员已存在，跳过：${admin_id}"
                fi
            else
                warn "ID 格式看起来不是 KU_ 开头，已跳过：${admin_id}"
            fi
        done
    fi

    # 根据用户提供的 Master/Caves modoverrides.lua，将其中全部 Workshop Mod ID 写入下载清单。
    local bundled_mod_ids=(1207269058 1898181913 2078243581 2287303119 2572244884 2753774601 347079953 362175979 375850593 378160973 3831710987)
    for mod_id in "${bundled_mod_ids[@]}"; do
        if ! grep -Fq "ServerModSetup(\"${mod_id}\")" "${MODS_SETUP_FILE}"; then
            printf 'ServerModSetup("%s")\n' "${mod_id}" >> "${MODS_SETUP_FILE}"
        fi
    done
    ok "已将用户配置中的全部 11 个 Mod 加入下载清单。"


    chown -R "${DST_USER}:${DST_USER}" "${DST_HOME}/.klei" "${DST_MODS_DIR}"

    write_update_mods_script
    info "正在下载并同步世界配置中列出的全部 Mod..."
    do_update_mods
    write_shard_units

    if [[ ! -s "${TOKEN_FILE}" ]]; then
        echo
        read -rsp "请输入 Klei Cluster Token（输入不回显，可留空稍后设置）: " new_token
        echo
        new_token="$(printf '%s' "${new_token}" | tr -d '[:space:]')"
        if [[ -n "${new_token}" ]]; then
            printf '%s\n' "${new_token}" > "${TOKEN_FILE}"
            chown "${DST_USER}:${DST_USER}" "${TOKEN_FILE}"
            chmod 600 "${TOKEN_FILE}"
            ok "已写入 ${TOKEN_FILE}。"
        else
            warn "尚未设置 Token，稍后请用菜单的“替换 Cluster Token”写入后再启动。"
        fi
    fi

    prompt_autoupdate_choice

        if [[ -s "${TOKEN_FILE}" ]]; then
            start_shards || true
        fi
    )
}

# ------------------------------------------------------------------------------
# 安全替换 Cluster Token（停服 → 无回显写入 → 重启）
# ------------------------------------------------------------------------------
action_replace_token() {
    (
        acquire_lock
    local new_token
    read -rsp "请粘贴新的 Cluster Token 后回车（输入不回显）: " new_token
    echo
    new_token="$(printf '%s' "${new_token}" | tr -d '[:space:]')"
    if [[ -z "${new_token}" ]]; then
        warn "输入为空，未做任何修改。"
        return 0
    fi
    if [[ "${new_token}" != pds-g^* ]]; then
        warn "提示：令牌通常以 pds-g^ 开头，请确认是否粘贴完整。"
        read -rp "仍要写入此内容吗？[y/N]: " confirm
        [[ "${confirm}" =~ ^[Yy]$ ]] || return 0
    fi

    stop_shards_safely
    mkdir -p "${CLUSTER_DIR}"
    printf '%s\n' "${new_token}" > "${TOKEN_FILE}"
    chown "${DST_USER}:${DST_USER}" "${TOKEN_FILE}"
    chmod 600 "${TOKEN_FILE}"
        ok "已写入新 Token（权限 600，属主 ${DST_USER}:${DST_USER}）。"
        start_shards || true
    )
}

# ------------------------------------------------------------------------------
# 运行状态与健康检查（只读）
# ------------------------------------------------------------------------------
action_status() {
    echo "================ DST 服务健康检查 ================"
    printf '系统时间：%s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z (%z)')"
    for u in "${MASTER_SVC}" "${CAVES_SVC}" "${AUTOUPD_TIMER}"; do
        if systemctl list-unit-files "$u" 2>/dev/null | grep -q "^$u"; then
            printf '%-24s active=%-10s enabled=%s\n' "$u" \
                "$(systemctl is-active "$u" 2>/dev/null || true)" \
                "$(systemctl is-enabled "$u" 2>/dev/null || true)"
        else
            printf '%-24s 未安装\n' "$u"
        fi
    done

    echo
    echo "--- 启动默认更新钩子检查 ---"
    local hooks=""
    hooks="$(grep -rnE '^[[:space:]]*ExecStartPre=.*(update_mods\.sh|steamcmd|app_update|workshop_download_item)' \
        "${SYSTEMD_DIR}/${MASTER_SVC}" "${SYSTEMD_DIR}/${CAVES_SVC}" \
        "${SYSTEMD_DIR}/${MASTER_SVC}.d" "${SYSTEMD_DIR}/${CAVES_SVC}.d" 2>/dev/null || true)"
    if [[ -z "${hooks}" ]]; then
        ok "未检测到启动默认更新钩子（已按预期关闭）。"
    else
        warn "仍检测到启动默认更新钩子："
        printf '%s\n' "${hooks}"
    fi

    if systemctl is-enabled --quiet "${AUTOUPD_TIMER}" 2>/dev/null; then
        echo
        echo "--- 每日 06:00 定时器下次触发 ---"
        systemctl list-timers "${AUTOUPD_TIMER}" --no-pager || true
    fi

    echo
    echo "--- 进程与分片端口 ---"
    local pids
    pids="$(pgrep -af 'dontstarve_dedicated_server_nullrenderer_x64' || true)"
    if [[ -n "${pids}" ]]; then
        printf '%s\n' "${pids}"
    else
        echo "当前无 DST 游戏进程。"
    fi
    local mport
    mport="$(get_master_port)"
    if command -v ss >/dev/null 2>&1; then
        ss -ulnp 2>/dev/null | grep -E ":${mport}([[:space:]]|\$)" || echo "未检测到 UDP:${mport} 监听"
    fi

    echo
    echo "--- Mod 路径与加载核对 ---"
    if [[ -d "${DST_MODS_DIR}" ]]; then
        printf '反斜杠异常文件名数量：%s\n' "$(find "${DST_MODS_DIR}"/workshop-* -maxdepth 2 -name '*\\*' 2>/dev/null | wc -l || true)"
    fi
    local shard cfg_tmp log_tmp
    for shard in Master Caves; do
        local ov="${CLUSTER_DIR}/${shard}/modoverrides.lua"
        local lg="${CLUSTER_DIR}/${shard}/server_log.txt"
        if [[ -f "${ov}" && -f "${lg}" ]]; then
            cfg_tmp="$(mktemp)"
            log_tmp="$(mktemp)"
            grep -oE 'workshop-[0-9]+' "${ov}" | sort -u > "${cfg_tmp}" || true
            grep "Loading mod:" "${lg}" | grep -oE 'workshop-[0-9]+' | sort -u > "${log_tmp}" || true
            printf '%s: 配置 %s | 日志已加载 %s\n' "${shard}" "$(wc -l < "${cfg_tmp}")" "$(wc -l < "${log_tmp}")"
            local diff_out
            diff_out="$(comm -23 "${cfg_tmp}" "${log_tmp}" || true)"
            [[ -n "${diff_out}" ]] && printf '  未加载：%s\n' "${diff_out}"
            rm -f "${cfg_tmp}" "${log_tmp}"
        fi
    done
    if [[ -f "${CLUSTER_DIR}/Caves/server_log.txt" ]]; then
        if grep -q "secondary shard LUA is now ready!" "${CLUSTER_DIR}/Caves/server_log.txt"; then
            ok "Caves 分片已报告 ready（地上/洞穴已连通）。"
        else
            warn "Caves 最新日志尚未出现 secondary shard LUA is now ready!。"
        fi
    fi
    local erow
    erow="$(journalctl -u "${MASTER_SVC}" --since "2 min ago" --no-pager 2>/dev/null | grep -c "E_ROWID_EXIST" || true)"
    printf '近 2 分钟 E_ROWID_EXIST 次数：%s\n' "${erow}"
    echo "================================================="
}

# ------------------------------------------------------------------------------
# 一键卸载（先停服释放 Token，支持保留存档备份 / 彻底卸载）
# ------------------------------------------------------------------------------
action_uninstall() {
    acquire_lock
    echo
    echo "================ DST 服务器一键卸载 ================"
    echo "1) 保留存档与配置卸载（备份 ${CLUSTER_ROOT} 与 Mod 清单至 /root/ 压缩包）"
    echo "2) 彻底卸载（删除全部程序、SteamCMD、服务、定时器及存档，不可恢复）"
    echo "0) 取消并返回"
    read -rp "请选择卸载模式 [0-2]: " mode
    case "${mode}" in
        1|2) ;;
        0) info "已取消卸载。"; exec 9>&-; return 0 ;;
        *) warn "无效选项，已取消。"; exec 9>&-; return 0 ;;
    esac

    read -rp "此操作将停止并卸载 DST 服务器，请输入大写 UNINSTALL 确认继续: " confirm
    if [[ "${confirm}" != "UNINSTALL" ]]; then
        info "确认口令不匹配，已取消卸载。"
        exec 9>&-
        return 0
    fi

    # 1. 先停定时器与正在执行的自动更新任务，避免卸载途中被唤醒
    info "正在停止并禁用自动更新定时器..."
    if systemctl list-unit-files "${AUTOUPD_TIMER}" 2>/dev/null | grep -q "^${AUTOUPD_TIMER}"; then
        systemctl disable --now "${AUTOUPD_TIMER}" 2>/dev/null || true
    fi
    if systemctl is-active --quiet "${AUTOUPD_SVC}" 2>/dev/null; then
        systemctl stop "${AUTOUPD_SVC}" 2>/dev/null || true
    fi

    # 2. 停止游戏服务并等待进程退出与令牌释放
    stop_shards_safely

    # 3. 如选择保留存档，先打包并校验备份文件成功
    local backup_file=""
    if [[ "${mode}" == "1" ]]; then
        local ts
        ts="$(date +%Y%m%d_%H%M%S)"
        backup_file="/root/dst_backup_${ts}.tar.gz"
        local items=()
        [[ -d "${CLUSTER_ROOT}" ]] && items+=("${CLUSTER_ROOT}")
        [[ -f "${MODS_SETUP_FILE}" ]] && items+=("${MODS_SETUP_FILE}")
        [[ -f "${MODSETTINGS_FILE}" ]] && items+=("${MODSETTINGS_FILE}")
        if [[ ${#items[@]} -gt 0 ]]; then
            info "正在备份存档与配置到 ${backup_file}..."
            tar -czf "${backup_file}" "${items[@]}"
            tar -tzf "${backup_file}" >/dev/null
            ok "备份完成并校验通过：${backup_file}"
        else
            warn "未找到可备份的存档或 Mod 清单目录。"
        fi
    fi

    # 4. 禁用并删除 systemd 单元与 drop-in
    info "正在禁用并删除 systemd 服务与定时器文件..."
    for u in "${MASTER_SVC}" "${CAVES_SVC}"; do
        if systemctl list-unit-files "$u" 2>/dev/null | grep -q "^$u"; then
            systemctl disable "$u" 2>/dev/null || true
        fi
    done
    rm -f "${SYSTEMD_DIR}/${MASTER_SVC}" \
          "${SYSTEMD_DIR}/${CAVES_SVC}" \
          "${SYSTEMD_DIR}/${AUTOUPD_SVC}" \
          "${SYSTEMD_DIR}/${AUTOUPD_TIMER}"
    rm -rf "${SYSTEMD_DIR}/${MASTER_SVC}.d" \
           "${SYSTEMD_DIR}/${CAVES_SVC}.d" \
           "${SYSTEMD_DIR}/${AUTOUPD_SVC}.d" \
           "${SYSTEMD_DIR}/${AUTOUPD_TIMER}.d"
    systemctl daemon-reload
    systemctl reset-failed "${MASTER_SVC}" "${CAVES_SVC}" "${AUTOUPD_SVC}" "${AUTOUPD_TIMER}" 2>/dev/null || true

    # 5. 删除 DST 服务端、SteamCMD、Workshop 缓存、存档与脚本
    info "正在删除 DST 程序、SteamCMD、Mod 缓存与运行数据..."
    rm -rf "${DST_SERVER_DIR}" \
           "${STEAMCMD_DIR}" \
           "${DST_HOME}/Steam" \
           "${DST_HOME}/.steam" \
           "${DST_HOME}/.klei" \
           "${UPDATE_MODS_SCRIPT}" \
           "${BACKUP_BASE}"

    # 6. 可选删除 dst 系统用户及 /home/dst
    if id "${DST_USER}" >/dev/null 2>&1; then
        local del_user_ans="N"
        read -rp "是否同时删除系统用户 ${DST_USER} 及主目录 ${DST_HOME}？[y/N]: " del_user_ans
        if [[ "${del_user_ans}" =~ ^[Yy]$ ]]; then
            userdel -r "${DST_USER}" 2>/dev/null || rm -rf "${DST_HOME}"
            ok "已删除用户 ${DST_USER} 及 ${DST_HOME}。"
        else
            info "保留用户 ${DST_USER}。"
        fi
    fi

    echo
    ok "DST 服务器卸载完成。"
    if [[ -n "${backup_file}" ]]; then
        info "存档与配置备份位于：${backup_file}"
    fi
    info "提示：如曾手动在 ufw/iptables 或云安全组放行 UDP 11000/10999/27018/27019/8768/8769，可按需自行关闭。"

    # 7. 可选删除管理脚本自身
    local del_self_ans="N"
    read -rp "是否同时删除本管理脚本（${SELF_PATH}）？[y/N]: " del_self_ans
    if [[ "${del_self_ans}" =~ ^[Yy]$ ]]; then
        rm -f "${SCRIPT_INSTALL_PATH}" "${SELF_PATH}"
        ok "已删除管理脚本。"
        exit 0
    fi
    exec 9>&-
}

# ------------------------------------------------------------------------------
# 启停菜单
# ------------------------------------------------------------------------------
action_power_menu() {
    echo
    echo "1) 启动游戏服务（Master → 等待端口 → Caves）"
    echo "2) 停止游戏服务（Caves → Master，等待 Token 释放）"
    echo "3) 安全重启（先停服等待 Token 释放，再重新启动）"
    echo "0) 返回"
    read -rp "请选择 [0-3]: " opt
    case "${opt}" in
        1) ( acquire_lock; start_shards ) ;;
        2) ( acquire_lock; stop_shards_safely ) ;;
        3) ( acquire_lock; stop_shards_safely; start_shards ) ;;
        0) return 0 ;;
        *) warn "无效选择。" ;;
    esac
}

# ------------------------------------------------------------------------------
# 交互主菜单
# ------------------------------------------------------------------------------
show_menu() {
    while true; do
        local upd_flag="未开启"
        systemctl is-enabled --quiet "${AUTOUPD_TIMER}" 2>/dev/null && upd_flag="已开启 (06:00)"
        echo
        echo "=================================================="
        echo "  DST 饥荒联机版 一键管理脚本 (Debian 12+)"
        echo "  当前时间：$(date '+%Y-%m-%d %H:%M:%S %Z (%z)')"
        echo "  每日 06:00 自动更新：${upd_flag}"
        echo "=================================================="
        echo "1) 一键安装 / 初始化环境（导入世界设置与全部 Mod）"
        echo "2) 改造现有服务：关闭启动默认更新 + 升级 update_mods.sh"
        echo "3) 手动更新 Mod（停服 → 更新/修复解压 → 重启）"
        echo "4) 手动更新游戏本体 + Mod（停服 → 更新 → 重启）"
        echo "5) 每日 06:00 自动更新设置（开启 / 关闭 / 查看）"
        echo "6) 替换 Cluster Token（停服 → 无回显写入 → 重启）"
        echo "7) 查看运行状态与健康检查"
        echo "8) 启动 / 停止 / 安全重启"
        echo "9) 一键卸载（可选保留存档备份 / 彻底卸载）"
        echo "0) 退出"
        echo "--------------------------------------------------"
        read -rp "请输入选项 [0-9]: " choice
        case "${choice}" in
            1) action_install ;;
            2) action_migrate_no_default_update ;;
            3) action_update_mods ;;
            4) action_update_all ;;
            5) action_configure_autoupdate_menu ;;
            6) action_replace_token ;;
            7) action_status ;;
            8) action_power_menu ;;
            9) action_uninstall ;;
            0) exit 0 ;;
            *) warn "无效选项，请输入 0-9。" ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 入口分发
# ------------------------------------------------------------------------------
case "${1:-menu}" in
    status)
        action_status
        ;;
    auto-update)
        require_root
        action_update_all
        ;;
    update-mods)
        require_root
        action_update_mods
        ;;
    update-all)
        require_root
        action_update_all
        ;;
    disable-default-update|migrate)
        require_root
        action_migrate_no_default_update
        ;;
    enable-autoupdate)
        require_root
        acquire_lock
        enable_daily_autoupdate
        start_shards || true
        ;;
    disable-autoupdate)
        require_root
        acquire_lock
        disable_daily_autoupdate
        start_shards || true
        ;;
    start)
        require_root
        acquire_lock
        start_shards
        ;;
    stop)
        require_root
        acquire_lock
        stop_shards_safely
        ;;
    restart)
        require_root
        acquire_lock
        stop_shards_safely
        start_shards
        ;;
    uninstall)
        require_root
        action_uninstall
        ;;
    menu|"")
        require_root
        show_menu
        ;;
    *)
        echo "用法: $0 {menu|status|start|stop|restart|update-mods|update-all|auto-update|migrate|enable-autoupdate|disable-autoupdate|uninstall}"
        exit 1
        ;;
esac
