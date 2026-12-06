#!/bin/bash
# mac-webkit-cleanup-v3.3.sh - 清理真正的孤儿 WebKit 进程
# v3.3 改进（2026-12-02，用户拍板：改成按内存压力杀）：
#   - 背景：Muse 网页标签是完美的误杀样本——加载几分钟就涨到约 1GB，
#     静止时 12 秒 CPU 增量约 0，且一开就是几小时，三条旧标准全中，
#     用户离开 Mac 15 分钟以上就被杀，每次回来都要重载。
#     而 Safari 开着时，活页面和真孤儿从进程层面无法区分（2026-12-01
#     已验证：responsible pid 只能认出归属 App，分不出活页与孤儿）。
#   - 改法：按内存压力杀。vm_stat 的 free + inactive + speculative
#     （可回收内存）低于 2GB 才进入杀孤儿流程；内存宽裕时整轮跳过，
#     Muse 页面随便放着。内存真紧张时再杀，又大又不动的进程本就
#     是最大的占用者，到时杀它也算合理。
#   - Safari 已关闭时（pgrep 不到 Safari）：残留的 Safari 拥有
#     WebContent 按定义就是孤儿，用 sudo launchctl procinfo 的
#     responsible path 认出归属，只杀 Safari 的，Mail/系统服务的
#     一律不动；归属不明的也不动。swap 涨了全杀的兜底规则不变。
# v3.2 改进（2026-11-26）：
#   - v3.1 的 osascript 查最前面 App 在 launchd 下会卡死（实测任务跑 52 秒+
#     没写一行日志，只能杀掉），因为 LaunchAgent 任务没有 GUI 会话，
#     AppleScript 连 System Events 会挂起。v3.2 不再用 osascript。
#   - 根本原因（v2/v3 的教训）：CPU 差值法无法区分“硬件解码播视频”和
#     “孤儿”（播视频 12 秒 CPU 涨 0.62-0.66 秒，孤儿 0.31-0.62 秒，完全重叠）；
#     网络判断也无效（WebKit2 下联网由独立 Networking 进程负责，
#     WebContent 本身没有任何网络 socket）。
#   - v3.2 改用三层运行级保护（全部是 launchd 下可用的命令，不猜单个进程）：
#     (1) Swift 查最前面 App 是 Safari → 整轮跳过
#         （$HOME/bin/frontmost，NSWorkspace，实测可用；
#          最前面 App 会被通知中心短暂抢走，所以这只是第一层，不是唯一保护）
#     (2) 用户 15 分钟内动过键盘/鼠标（HID 空闲 < 900 秒）→ 整轮跳过
#         （ioreg 查 HIDIdleTime，launchd 下实测可用）
#     (3) GPU 进程 12 秒内 CPU 涨幅 > 0.3 秒 → 整轮跳过
#         （可能在后台播视频/渲染，实测播视频时 GPU 12 秒涨 0.51 秒）
#     只有三层都通过（没在用 Safari、用户已离开 15 分钟以上、GPU 安静），
#     才按 CPU/RSS/年龄杀孤儿。
#   - 残留风险：用户离开 15 分钟以上、Safari 在后台播视频且 GPU 恰好安静
#     的那个 12 秒窗口，仍有可能被杀；遇到就报，再加音频判断。
#   - fail-safe：HID 查不出来时跳过整轮；Swift 工具缺失/报错时记一条警告
#     并继续以后两层判断，不因此停摆。
# 杀掉条件（全部满足才杀）：
#   1. 可回收内存（free + inactive + speculative）< 2GB（v3.3 新增压力门）
#   2. 12 秒内 CPU 涨幅 < 1 秒
#   3. RSS > 500MB
#   4. 运行时间 > 15 分钟
#   5. 且本轮没触发任何运行级保护
#   例外：Safari 已关闭时，残留的 Safari WebContent 不论大小/年龄都杀；
#   swap 涨了时，按旧规矩全杀 WebContent（兜底，不变）。
# 日志写到 ~/webkit-cleanup.log
# 注意：macOS 自带 bash 3.2 不支持关联数组，用临时文件代替

LOG_FILE="$HOME/webkit-cleanup.log"
RSS_THRESHOLD_KB=512000  # 500MB
AGE_THRESHOLD_SEC=900    # 15 minutes
CPU_DELTA_THRESHOLD=1.0  # 12 秒内 CPU 涨幅小于 1 秒视为候选
GPU_DELTA_THRESHOLD=0.3  # GPU 进程 12 秒内 CPU 涨幅超过 0.3 秒视为在渲染/播视频
IDLE_THRESHOLD_SEC=900   # 用户 15 分钟内动过输入设备视为在使用中
PRESSURE_THRESHOLD_BYTES=2147483648  # 2GB，可回收内存低于此值才杀孤儿
FRONTMOST_BIN="$HOME/bin/frontmost"
TMP1="/tmp/webkit-cpu1.txt"
TMP2="/tmp/webkit-cpu2.txt"
TMPG1="/tmp/webkit-gpu1.txt"
TMPG2="/tmp/webkit-gpu2.txt"

DRY_RUN=0
if [ "$1" = "--dry-run" ]; then
    DRY_RUN=1
fi

log() {
    if [ "$DRY_RUN" -eq 1 ]; then
        # 干跑只输出到 stdout，不写真实日志，避免污染
        echo "[DRY-RUN] $1"
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
    fi
}

# 日志只保留最近 1000 行（v3.3：压力正常跳过时也会走到这里，避免日志无限涨）
trim_log() {
    if [ -f "$LOG_FILE" ] && [ "$DRY_RUN" -eq 0 ]; then
        tail -1000 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
    fi
}

# 可回收内存字节数 = vm_stat 的 free + inactive + speculative（页数 × 页大小）
# 读不到任一值时输出空串，调用方按 fail-safe 跳过整轮
reclaimable_bytes() {
    local page_size free_p inactive_p spec_p
    page_size=$(pagesize 2>/dev/null)
    [ -z "$page_size" ] && page_size=16384
    free_p=$(vm_stat 2>/dev/null | awk '/Pages free:/ {print $3}' | tr -d '.')
    inactive_p=$(vm_stat 2>/dev/null | awk '/Pages inactive:/ {print $3}' | tr -d '.')
    spec_p=$(vm_stat 2>/dev/null | awk '/Pages speculative:/ {print $3}' | tr -d '.')
    if [ -z "$free_p" ] || [ -z "$inactive_p" ] || [ -z "$spec_p" ]; then
        echo ""
        return
    fi
    echo $(( (free_p + inactive_p + spec_p) * page_size ))
}

# ---- swap 增长规则（2026-11-29 用户选定：只在 swap 涨了才杀）----
# 每次运行最开始（在三层运行级保护之前）读当前 swap 已用量，与状态文件
# 上次记录的值比较。当前 swap 严格大于上次记录值才杀全部 WebContent
# （不设活动门槛，这是用户原来的规矩）；否则只更新状态，继续正常流程。
# 状态文件不存在时把当前值写进去当基线，不杀（避免装好第一次运行就误杀，
# 当前基线约 0.44M）。单位统一换算成 KB 再比较（awk 做比较，macOS bash 3.2
# 没有浮点运算；不用 bc）。
SWAP_STATE_FILE="$HOME/webkit-cleanup-swap.state"

swap_used_kb=$(sysctl -n vm.swapusage 2>/dev/null | awk '{for(i=1;i<=NF;i++){if($i=="used"){raw=$(i+2); num=raw+0; suf=substr(raw,length(raw),1); if(suf=="K"){print num} else if(suf=="M"){print num*1024} else if(suf=="G"){print num*1024*1024} else {print num}; exit}}}')

if [ -z "$swap_used_kb" ]; then
    log "Warning: could not read swap usage, skipping swap check"
elif [ -f "$SWAP_STATE_FILE" ]; then
    prev_kb=$(cat "$SWAP_STATE_FILE" 2>/dev/null | tr -d ' \n')
    case "$prev_kb" in
        ''|*[!0-9.]*)
            log "Warning: swap state file invalid, resetting baseline to ${swap_used_kb}KB"
            [ "$DRY_RUN" -eq 0 ] && echo "$swap_used_kb" > "$SWAP_STATE_FILE"
            ;;
        *)
            grew=$(awk -v cur="$swap_used_kb" -v prev="$prev_kb" 'BEGIN { print (cur > prev) ? 1 : 0 }')
            if [ "$grew" -eq 1 ]; then
                log "Swap grew from ${prev_kb}KB to ${swap_used_kb}KB, killing all WebContent"
                ps -ax -o pid=,rss=,comm= -c 2>/dev/null | grep "WebKit.WebContent" | awk '{print $1, $2}' > /tmp/webkit-swap-kill.txt
                while read -r pid rss; do
                    [ -z "$pid" ] && continue
                    rss_mb=$(( rss / 1024 ))
                    if [ "$DRY_RUN" -eq 1 ]; then
                        log "DRY-RUN: would kill -9 WebContent PID $pid (RSS ${rss_mb}MB)"
                    else
                        log "Killing WebContent PID $pid (RSS ${rss_mb}MB) due to swap growth"
                        kill -9 "$pid" 2>/dev/null
                    fi
                done < /tmp/webkit-swap-kill.txt
                rm -f /tmp/webkit-swap-kill.txt
                [ "$DRY_RUN" -eq 0 ] && echo "$swap_used_kb" > "$SWAP_STATE_FILE"
                exit 0
            else
                log "Swap ${swap_used_kb}KB (prev ${prev_kb}KB), no growth, continuing"
                [ "$DRY_RUN" -eq 0 ] && echo "$swap_used_kb" > "$SWAP_STATE_FILE"
            fi
            ;;
    esac
else
    log "Swap baseline set to ${swap_used_kb}KB (first run, no kill)"
    [ "$DRY_RUN" -eq 0 ] && echo "$swap_used_kb" > "$SWAP_STATE_FILE"
fi


# ---- v3.3：Safari 已关闭 → 只杀 Safari 拥有的 WebContent 残留 ----
# Safari 完全没在跑时，剩下的 Safari WebContent 按定义就是孤儿（没有活标签页），
# 不论大小/年龄都杀。归属用 sudo launchctl procinfo 的 responsible path 认，
# 只杀路径含 /Safari.app/ 的；Mail/系统服务的、归属不明的（procinfo 失败或
# sudo 不可用）一律不动。sudo -n 失败时不弹窗，直接跳过（fail-safe）。
if ! pgrep -x Safari >/dev/null 2>&1; then
    log "Safari not running, checking for Safari-owned WebContent residuals"
    killed_any=0
    ps -ax -o pid=,comm= -c 2>/dev/null | grep "WebKit.WebContent" | awk '{print $1}' > /tmp/webkit-residual.txt
    while read -r pid; do
        [ -z "$pid" ] && continue
        rpath=$(sudo -n launchctl procinfo "$pid" 2>/dev/null | awk -F' = ' '/^responsible path/ {print $2; exit}')
        case "$rpath" in
            *"/Safari.app/"*)
                rss=$(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ')
                rss_mb=$(( ${rss:-0} / 1024 ))
                if [ "$DRY_RUN" -eq 1 ]; then
                    log "DRY-RUN: would kill Safari residual PID $pid (RSS ${rss_mb}MB)"
                else
                    log "Killing Safari residual WebContent PID $pid (RSS ${rss_mb}MB)"
                    kill -9 "$pid" 2>/dev/null
                fi
                killed_any=1
                ;;
            *)
                # 不是 Safari 的，或归属不明，不动
                ;;
        esac
    done < /tmp/webkit-residual.txt
    rm -f /tmp/webkit-residual.txt
    [ "$killed_any" -eq 0 ] && log "No Safari WebContent residuals found"
    trim_log
    exit 0
fi

# ---- v3.3：内存压力门 ----
# 可回收内存 >= 2GB 时整轮跳过，不杀任何孤儿（Muse 页面这类又大又静止的
# 活页面就不会被误杀）；低于 2GB 才继续走三层保护 + 逐进程判断。
# 读不到数值时跳过整轮（fail-safe），不杀。
reclaimable=$(reclaimable_bytes)
if [ -z "$reclaimable" ]; then
    log "Warning: could not read memory pressure, skipping run (fail-safe)"
    trim_log
    exit 0
fi
reclaimable_gb=$(awk -v b="$reclaimable" 'BEGIN { printf "%.2f", b/1073741824 }')
under=$(awk -v r="$reclaimable" -v t="$PRESSURE_THRESHOLD_BYTES" 'BEGIN { print (r < t) ? 1 : 0 }')
if [ "$under" -eq 0 ]; then
    log "Memory pressure normal (reclaimable ${reclaimable_gb}GB >= 2.00GB), skipping orphan kill"
    trim_log
    exit 0
fi
log "Memory pressure elevated (reclaimable ${reclaimable_gb}GB < 2.00GB), proceeding to orphan check"


# 把 ps 输出的 CPU 时间（MM:SS.cc 或 HH:MM:SS.cc）转成秒数（带小数）
time_to_seconds() {
    local t="$1"
    local secs=0
    # 去掉前导空格
    t=$(echo "$t" | tr -d ' ')
    if [[ "$t" == *":"*":"* ]]; then
        # HH:MM:SS.cc
        local h=$(echo "$t" | cut -d: -f1)
        local m=$(echo "$t" | cut -d: -f2)
        local s=$(echo "$t" | cut -d: -f3)
        secs=$(echo "$h * 3600 + $m * 60 + $s" | bc)
    elif [[ "$t" == *":"* ]]; then
        # MM:SS.cc
        local m=$(echo "$t" | cut -d: -f1)
        local s=$(echo "$t" | cut -d: -f2)
        secs=$(echo "$m * 60 + $s" | bc)
    else
        # 只有秒
        secs="$t"
    fi
    echo "$secs"
}

# ---- 运行级保护 1：最前面 App 是 Safari → 整轮跳过 ----
if [ -x "$FRONTMOST_BIN" ]; then
    FRONT=$("$FRONTMOST_BIN" 2>/dev/null)
    if [ "$FRONT" = "com.apple.Safari" ]; then
        log "Safari is frontmost, skipping run"
        exit 0
    fi
    if [ -z "$FRONT" ]; then
        log "Warning: frontmost check returned empty, continuing to other gates"
    fi
else
    log "Warning: frontmost tool missing, continuing to other gates"
fi

# ---- 运行级保护 2：用户 15 分钟内动过键盘/鼠标 → 整轮跳过 ----
idle_ns=$(ioreg -c IOHIDSystem 2>/dev/null | awk '/HIDIdleTime/ {print $NF; exit}')
if [ -z "$idle_ns" ]; then
    log "HID idle check failed, skipping run (fail-safe)"
    exit 0
fi
idle_sec=$(( idle_ns / 1000000000 ))
if [ "$idle_sec" -lt "$IDLE_THRESHOLD_SEC" ]; then
    log "User active ${idle_sec}s ago (< ${IDLE_THRESHOLD_SEC}s), skipping run"
    exit 0
fi

# 干跑不发 GC 通知，避免副作用
if [ "$DRY_RUN" -eq 0 ]; then
    # 先发 GC 通知，让 WebContent 进程释放垃圾内存
    notifyutil -p org.WebKit.lowMemory 2>/dev/null
fi

# 第一次采样：记录 WebContent 和 GPU 进程的 PID 和 CPU 时间
ps -ax -o pid=,time=,comm= -c 2>/dev/null | grep "WebKit.WebContent" | awk '{print $1, $2}' > "$TMP1"
ps -ax -o pid=,time=,comm= -c 2>/dev/null | grep "WebKit.GPU" | awk '{print $1, $2}' > "$TMPG1"

# 等待 12 秒（活动进程会消耗 CPU，孤儿不会）
sleep 12

# 第二次采样
ps -ax -o pid=,time=,comm= -c 2>/dev/null | grep "WebKit.WebContent" | awk '{print $1, $2}' > "$TMP2"
ps -ax -o pid=,time=,comm= -c 2>/dev/null | grep "WebKit.GPU" | awk '{print $1, $2}' > "$TMPG2"

# ---- 运行级保护 3：GPU 进程在干活（可能在后台播视频/渲染）→ 整轮跳过 ----
max_gpu_delta=0
while read -r pid cputime1; do
    [ -z "$pid" ] && continue
    cputime2=$(grep "^$pid " "$TMPG2" | awk '{print $2}')
    [ -z "$cputime2" ] && continue
    sec1=$(time_to_seconds "$cputime1")
    sec2=$(time_to_seconds "$cputime2")
    delta=$(echo "$sec2 - $sec1" | bc)
    is_busy=$(echo "$delta > $max_gpu_delta" | bc)
    if [ "$is_busy" -eq 1 ]; then
        max_gpu_delta="$delta"
    fi
done < "$TMPG1"
gpu_busy=$(echo "$max_gpu_delta > $GPU_DELTA_THRESHOLD" | bc)
if [ "$gpu_busy" -eq 1 ]; then
    log "GPU active (max delta ${max_gpu_delta}s in 12s), skipping run"
    rm -f "$TMP1" "$TMP2" "$TMPG1" "$TMPG2"
    exit 0
fi

# 对比两次采样，找出 CPU 涨幅 < 1 秒的 WebContent 进程
while read -r pid cputime1; do
    [ -z "$pid" ] && continue
    # 在第二次采样中找这个 PID 的 CPU 时间
    cputime2=$(grep "^$pid " "$TMP2" | awk '{print $2}')
    # 进程已消失，跳过
    [ -z "$cputime2" ] && continue

    # 计算 CPU 时间差值
    sec1=$(time_to_seconds "$cputime1")
    sec2=$(time_to_seconds "$cputime2")
    delta=$(echo "$sec2 - $sec1" | bc)

    # CPU 涨幅 >= 1 秒 = 活动进程（软件解码等），跳过
    is_active=$(echo "$delta >= $CPU_DELTA_THRESHOLD" | bc)
    if [ "$is_active" -eq 1 ]; then
        continue
    fi

    # CPU 涨幅 < 1 秒 = 候选，检查 RSS 和年龄
    rss=$(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -z "$rss" ] && continue
    if [ "$rss" -lt "$RSS_THRESHOLD_KB" ]; then
        continue
    fi

    etime=$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -z "$etime" ] && continue

    # 解析 etime 为秒数 (格式可能是 [[DD-]HH:]MM:SS)
    days=0
    time_part="$etime"
    if [[ "$etime" == *"-"* ]]; then
        days="${etime%%-*}"
        time_part="${etime#*-}"
    fi
    IFS=':' read -ra parts <<< "$time_part"
    if [ ${#parts[@]} -eq 3 ]; then
        hours=${parts[0]}
        minutes=${parts[1]}
        seconds=${parts[2]}
    elif [ ${#parts[@]} -eq 2 ]; then
        hours=0
        minutes=${parts[0]}
        seconds=${parts[1]}
    else
        continue
    fi
    hours=$((10#$hours))
    minutes=$((10#$minutes))
    seconds=$((10#$seconds))
    total_sec=$(( days * 86400 + hours * 3600 + minutes * 60 + seconds ))

    if [ "$total_sec" -lt "$AGE_THRESHOLD_SEC" ]; then
        continue
    fi

    # 三个条件都满足，且本轮没触发运行级保护，杀掉
    rss_mb=$(( rss / 1024 ))
    if [ "$DRY_RUN" -eq 1 ]; then
        log "DRY-RUN: would kill PID $pid (RSS ${rss_mb}MB, age ${etime}, CPU delta ${delta}s in 12s)"
        continue
    fi
    log "Killing orphaned WebKit PID $pid (RSS ${rss_mb}MB, age ${etime}, CPU delta ${delta}s in 12s)"
    kill "$pid" 2>/dev/null
    sleep 2
    if kill -0 "$pid" 2>/dev/null; then
        log "PID $pid still alive, using kill -9"
        kill -9 "$pid" 2>/dev/null
    fi
    log "PID $pid killed"
done < "$TMP1"

# 清理临时文件
rm -f "$TMP1" "$TMP2" "$TMPG1" "$TMPG2"

# 清理日志文件，只保留最近 1000 行
trim_log
