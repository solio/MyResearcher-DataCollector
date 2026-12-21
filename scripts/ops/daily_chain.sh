#!/bin/zsh
# 每天 00:01 的日常任务：backfill(DAYS=2) + enrich。
#
# 由 LaunchAgent com.myresearcher.daily-chain 调起（StartCalendarInterval 00:01）。
# 护栏：
#   1. 目录锁：已有实例在跑就跳过（手动跑和定时跑不会互相插队）；
#   2. caffeinate：跑的时候不许睡，跑完释放；
#   3. 超时看门狗：超过 MAX_MINUTES 就杀掉整条链（默认 90 分钟，防电池跑空）；
#   4. SLEEP_AFTER=1：跑完或超时后让机器回到睡眠（定时任务用，手动跑不要开）。
#
# 环境变量：DAYS（默认 2）、MAX_MINUTES（默认 90）、SLEEP_AFTER（默认 0）
set -u
REPO=${0:A:h:h:h}
cd "$REPO" || exit 1
LOG_DIR="$REPO/runtime/logs"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/daily-$(date +%Y%m%d).log"
LOCK="$REPO/runtime/.daily-chain.lock"
MAX_MINUTES=${MAX_MINUTES:-90}
SLEEP_AFTER=${SLEEP_AFTER:-0}

# 结束时把本轮结果汇总成报告：写进日志、单独落一份 .report.txt、同时回到原终端。
report() {
  local target=${1:-$LOG}
  local py=${PY:-/opt/homebrew/anaconda3/bin/python3}
  "$py" - "$target" "$REPO" <<'PY'
import re, sqlite3, sys
from pathlib import Path
log_path, repo = Path(sys.argv[1]), Path(sys.argv[2])
lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
# 只统计本轮：从最后一次「开始」标记往后
starts = [i for i, l in enumerate(lines) if "[daily]" in l and "开始" in l]
body = lines[starts[-1]:] if starts else lines

bf = [l for l in body if l.startswith("STAT status=")]
en = [l for l in body if re.match(r"STAT requested=\d+", l)]
halts = [l for l in body if l.startswith("HALT_ON_")]
pages = sum(int(m.group(1)) for m in (re.search(r"pages=(\d+)", l) for l in bf) if m)
reasons = {}
for l in bf:
    m = re.search(r"stop_reason=(\S+)", l)
    k = m.group(1) if m else "unknown"
    reasons[k] = reasons.get(k, 0) + 1
ok = sum(1 for l in bf if "status=SUCCESS" in l)
failed_stat = sum(1 for l in bf if "status=SUCCESS" not in l)
skipped = sum(1 for l in bf if "stop_reason=login_required" in l)
req = sum(int(m.group(1)) for m in (re.match(r"STAT requested=(\d+) success=(\d+) failed=(\d+)", l) for l in en) if m)
succ = sum(int(m.group(2)) for m in (re.match(r"STAT requested=(\d+) success=(\d+) failed=(\d+)", l) for l in en) if m)
fail = sum(int(m.group(3)) for m in (re.match(r"STAT requested=(\d+) success=(\d+) failed=(\d+)", l) for l in en) if m)

today = total = None
try:
    c = sqlite3.connect(f"file:{repo / 'data/collector.db'}?mode=ro", uri=True)
    recent = c.execute("select substr(published_at,1,10) d, count(*) from posts "
                       "group by d order by d desc limit 3").fetchall()
    total = c.execute("select count(*) from posts").fetchone()[0]
except Exception as exc:
    recent, total = [], f"读库失败：{exc}"

print("========== 本轮报告 ==========")
halted = list(dict.fromkeys(l for l in halts if l.startswith("HALT_ON_")))
# A stock halted by a non-SUCCESS report already has its STAT line; only a halt
# without one (e.g. unreadable report) is an extra stock. Counting both doubled it.
halted_count = failed_stat + max(0, len(halted) - failed_stat) - skipped
total_stocks = ok + failed_stat + max(0, len(halted) - failed_stat)
if skipped:
    print(f"backfill  {total_stocks} 只：成功 {ok}，跳过 {skipped}，中止 {halted_count}，pages {pages}")
else:
    print(f"backfill  {total_stocks} 只：成功 {ok}，中止 {halted_count}，pages {pages}")
for k, v in sorted(reasons.items(), key=lambda kv: -kv[1]):
    print(f"          {k} × {v}")
print(f"enrich    {len(en)} 段，请求 {req}，成功 {succ}，失败 {fail}")
print("入库      " + "  ".join(f"{d} {n}" for d, n in recent) + f"   | 总帖数 {total:,}")
if halts:
    for h in halts:
        print(f"中止      {h.strip()[:120]}")
else:
    print("中止      无")
if skipped:
    print(f"备注      股吧列表从第 6 页起要求登录（error_code=22「请重新登录」），跳过 {skipped} 只，其余继续")
print("==============================")
PY
}

# `--report [日志]`：只看最近一轮的结果，不跑采集。
if [ "${1:-}" = "--report" ]; then
  REPORT_LOG=${2:-"$LOG_DIR/daily-$(date +%Y%m%d).log"}
  [ -f "$REPORT_LOG" ] || { echo "没有日志：$REPORT_LOG"; exit 1; }
  report "$REPORT_LOG"
  exit 0
fi



# 锁里写 PID：被杀掉时 trap 不会执行（SIGKILL/关终端），下次运行要能识别残留锁并接管，
# 否则脚本会永远“静默跳过”。
if ! mkdir "$LOCK" 2>/dev/null; then
  owner=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then
    echo "[daily] $(date '+%F %T') 已有实例在跑（pid $owner），本轮跳过" >> "$LOG"
    echo "已有实例在跑（pid $owner），本轮跳过；日志见 $LOG"
    exit 0
  fi
  echo "[daily] $(date '+%F %T') 接管残留锁（pid=${owner:-未知} 已不存在）" >> "$LOG"
  rm -rf "$LOCK" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null || { echo "无法取得锁：$LOCK" ; exit 1; }
fi
echo $$ > "$LOCK/pid" 2>/dev/null
trap 'rm -rf "$LOCK" 2>/dev/null' EXIT

exec 3>&1
exec >> "$LOG" 2>&1
echo "[daily] $(date '+%F %T') 开始（DAYS=${DAYS:-2}，超时 ${MAX_MINUTES} 分钟，SLEEP_AFTER=${SLEEP_AFTER}）"


sleep_again() {
  if [ "$SLEEP_AFTER" = "1" ]; then
    echo "[daily] $(date '+%F %T') 回到睡眠"
    osascript -e 'tell application "System Events" to sleep' >/dev/null 2>&1 || \
      echo "[daily] 睡眠失败：可能缺少「自动化」权限"
  fi
}

caffeinate -dims -w $$ &
CAFFEINATE_PID=$!

(
  DAYS=${DAYS:-2} zsh scripts/ops/backfill_all_stocks.sh
  echo "[daily] $(date '+%F %T') backfill exit=$?"
  zsh scripts/ops/enrich_all_stocks.sh
  echo "[daily] $(date '+%F %T') enrich exit=$?"
) &
CHAIN_PID=$!

# 看门狗：到点整棵子树杀掉
(
  sleep $((MAX_MINUTES * 60))
  if kill -0 "$CHAIN_PID" 2>/dev/null; then
    echo "[daily] $(date '+%F %T') 超时 ${MAX_MINUTES} 分钟，终止整条链"
    pkill -TERM -P "$CHAIN_PID" 2>/dev/null
    kill -TERM "$CHAIN_PID" 2>/dev/null
    sleep 5
    pkill -KILL -P "$CHAIN_PID" 2>/dev/null
    kill -KILL "$CHAIN_PID" 2>/dev/null
    pkill -f "scripts/ops/backfill_all_stocks.sh" 2>/dev/null
    pkill -f "scripts/ops/enrich_all_stocks.sh" 2>/dev/null
  fi
) &
WATCHDOG_PID=$!

wait "$CHAIN_PID"
kill "$WATCHDOG_PID" 2>/dev/null
kill "$CAFFEINATE_PID" 2>/dev/null

echo "[daily] $(date '+%F %T') 完成"

REPORT=$(report)
print -r -- "$REPORT" >> "$LOG"
print -r -- "$REPORT" > "${LOG%.log}.report.txt"
print -r -- "$REPORT" >&3 2>/dev/null

sleep_again
rm -rf "$LOCK" 2>/dev/null
