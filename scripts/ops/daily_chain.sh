#!/bin/zsh
# 每天 00:01 的日常任务：backfill(DAYS=2) + enrich。
#
# 护栏：
#   1. 目录锁：已有实例在跑就跳过（手动跑和定时跑不会互相插队）；
#   2. caffeinate：跑的时候不许睡，跑完释放；
#   3. 超时看门狗：超过 MAX_MINUTES 就终止整条链（含 python 采集子进程）；
#   4. SLEEP_AFTER=1：跑完或超时后让机器回到睡眠（手动信号中断不睡觉）。
#
# 报告输出（2026-12-24 改）：
#   - backfill 一结束：立刻写 daily-YYYYMMDD.backfill.report.txt 并输出到原终端；
#   - enrich 进行中：每个新完成段/定期刷新 daily-YYYYMMDD.enrich.progress.txt 和 .report.txt（原子覆盖写）；
#   - 终端（TTY）每次轮询原地刷新同一行（\r 回车 + 清行，不换行）：backfill 阶段显示
#     `backfill 已完成/队列 · 当前股票 · pages · 新增帖子 +N`，enrich 阶段显示
#     `enrich 段数 · 请求/成功/失败 · 补正文 · 当前`；报告输出前清掉该行。非 TTY 不输出。
#   - 被信号中断（TERM/INT/HUP）或异常退出：trap 兜底输出“中断前”的部分报告到 .report.txt；
#   - SIGKILL 等 trap 跑不到的情况：磁盘上已有最近一次快照；手动 `daily_chain.sh --report` 可随时重算当前情况。
#
# 环境变量：DAYS（默认 2）、MAX_MINUTES（默认 90）、SLEEP_AFTER（默认 0）、
#           POLL_SEC（监控轮询秒数，默认 5）、ENRICH_SNAP_SEC（enrich 定期快照间隔，默认 180）
set -u
REPO=${0:A:h:h:h}
cd "$REPO" || exit 1
LOG_DIR="$REPO/runtime/logs"
mkdir -p "$LOG_DIR"
LOG=${DAILY_CHAIN_LOG:-"$LOG_DIR/daily-$(date +%Y%m%d).log"}
BACKFILL_REPORT="${LOG%.log}.backfill.report.txt"
ENRICH_PROGRESS="${LOG%.log}.enrich.progress.txt"
REPORT_FILE="${LOG%.log}.report.txt"
LOCK="$REPO/runtime/.daily-chain.lock"
MAX_MINUTES=${MAX_MINUTES:-90}
SLEEP_AFTER=${SLEEP_AFTER:-0}
POLL_SEC=${POLL_SEC:-5}
ENRICH_SNAP_SEC=${ENRICH_SNAP_SEC:-180}

# report <日志> <scope: all|backfill|enrich|state> <状态说明>
report() {
  local target=${1:-$LOG}
  local scope=${2:-all}
  local rstatus=${3:-}
  local py=${PY:-/opt/homebrew/anaconda3/bin/python3}
  "$py" - "$target" "$REPO" "$scope" "$rstatus" <<'PY'
import re, sqlite3, sys
from collections import Counter
from pathlib import Path

log_path, repo, scope, status = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4]
try:
    lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
except Exception as exc:
    lines = []
    print(f"读日志失败：{exc}")

starts = [i for i, l in enumerate(lines) if l.startswith("[daily]") and "开始" in l]
body = lines[starts[-1]:] if starts else lines

bf_exit_idx = next((i for i, l in enumerate(body) if l.startswith("[daily]") and "backfill exit=" in l), None)
bf_raw = body[:bf_exit_idx + 1] if bf_exit_idx is not None else body
# 主队列与 login_required 登录补跑分开统计（同一只股票可能两边都有 STAT，不能相加）
bf_body = []
fb_blocks = []
_in_fb = False
for _l in bf_raw:
    if _l.startswith("LOGIN_FALLBACK_BEGIN"):
        _in_fb = True
        fb_blocks.append([[], False])
        continue
    if _l.startswith("LOGIN_FALLBACK_END"):
        if fb_blocks:
            fb_blocks[-1][1] = True
        _in_fb = False
        continue
    if _in_fb:
        fb_blocks[-1][0].append(_l)
    else:
        bf_body.append(_l)
en_body = body[bf_exit_idx + 1:] if bf_exit_idx is not None else []
en_exit_idx = next((i for i, l in enumerate(en_body) if l.startswith("[daily]") and "enrich exit=" in l), None)

bf = [l for l in bf_body if l.startswith("STAT status=")]
en = [l for l in en_body if re.match(r"^STAT requested=\d+", l)]
bf_total = None
for l in bf_body:
    m = re.match(r"^QUEUE (\d+)", l)
    if m:
        bf_total = int(m.group(1))
        break
bf_cur = None
for l in bf_body:
    m = re.match(r"^===== stock=(\S+) ", l)
    if m:
        bf_cur = m.group(1)
    elif l.startswith("STAT status="):
        bf_cur = None
bf_done = bf_exit_idx is not None
en_start = bool(en_body) or (bf_exit_idx is not None)
en_done = en_exit_idx is not None

# ---- backfill ----
pages = sum(int(m.group(1)) for m in (re.search(r"pages=(\d+)", l) for l in bf) if m)
reasons = {}
for l in bf:
    m = re.search(r"stop_reason=(\S+)", l)
    k = m.group(1) if m else "unknown"
    reasons[k] = reasons.get(k, 0) + 1
ok = sum(1 for l in bf if "status=SUCCESS" in l)
failed_stat = len(bf) - ok
skipped = sum(1 for l in bf if "stop_reason=login_required" in l)
bf_halts = [l for l in bf_body if l.startswith("HALT_ON_")]
bf_markers = [l for l in bf_body if l.startswith("ALL_DONE")]
dc_before = {m.group(1): int(m.group(2)) for l in bf_body if (m := re.match(r"DAYCOUNT BEFORE (\d{4}-\d{2}-\d{2}) (\d+)", l))}
dc_after = {m.group(1): int(m.group(2)) for l in bf_body if (m := re.match(r"DAYCOUNT AFTER (\d{4}-\d{2}-\d{2}) (\d+)", l))}
tot_before = next((int(m.group(1)) for l in bf_body if (m := re.match(r"DAYCOUNT BEFORE posts_total=(\d+)", l))), None)
tot_after = next((int(m.group(1)) for l in bf_body if (m := re.match(r"DAYCOUNT AFTER posts_total=(\d+)", l))), None)

# ---- enrich ----
req = sum(int(m.group(1)) for m in (re.match(r"^STAT requested=(\d+) success=(\d+) failed=(\d+)", l) for l in en) if m)
succ = sum(int(m.group(2)) for m in (re.match(r"^STAT requested=(\d+) success=(\d+) failed=(\d+)", l) for l in en) if m)
fail = sum(int(m.group(3)) for m in (re.match(r"^STAT requested=(\d+) success=(\d+) failed=(\d+)", l) for l in en) if m)
filled = sum(int(m.group(1)) for m in (re.search(r"filled=(\d+)", l) for l in en) if m)
plan_stocks = plan_pending = None
for l in en_body:
    if l.startswith("PLAN_MODE"):
        m1, m2 = re.search(r"stocks=(\d+)", l), re.search(r"total_pending=(\d+)", l)
        if m1: plan_stocks = int(m1.group(1))
        if m2: plan_pending = int(m2.group(1))
plan_scope = next((l for l in en_body if l.startswith("PLAN_SCOPE")), "")
scope_md = (re.search(r"max_age_days=(\S+)", plan_scope).group(1) if re.search(r"max_age_days=(\S+)", plan_scope) else "?")

# 当前正在处理的股票（最后一条 ===== stock= 后面没有它的 STAT）
cur_stock = cur_pend = cur_start = None
cur_idx = None
for i, l in enumerate(en_body):
    m = re.match(r"^===== stock=(\S+) pending=(\S+) start=(\S+) =====", l)
    if m:
        cur_idx, cur_stock, cur_pend, cur_start = i, m.group(1), m.group(2), m.group(3)
if cur_idx is not None:
    later_stat = any(re.match(r"^STAT requested=", l) for l in en_body[cur_idx + 1:])
    if later_stat or en_done:
        cur_stock = None

# enrich jsonl 增量（用于算“当前这只已发多少请求”与“本轮 enrich 累计落盘条数”）
baseline = None
for l in en_body:
    m = re.search(r"jsonl_baseline=(\d+)", l)
    if m:
        baseline = int(m.group(1))
j_total = 0
j_res = Counter()
j_cur = 0
j_path = repo / "runtime/logs/eastmoney-detail-enrichment.jsonl"
if baseline is not None and j_path.exists():
    try:
        with open(j_path, encoding="utf-8", errors="replace") as f:
            for idx, line in enumerate(f):
                if idx < baseline:
                    continue
                j_total += 1
                m = re.search(r'"result":"([^"]+)"', line)
                j_res[m.group(1) if m else "?"] += 1
                if cur_stock and cur_start:
                    tm = re.search(r'"timestamp":"([^"]+)"', line)
                    if tm and tm.group(1)[:19] >= cur_start[:19]:
                        j_cur += 1
    except Exception as exc:
        j_res["读取失败"] += 1

# DB 概览（只读）
today = total = None
try:
    c = sqlite3.connect(f"file:{repo / 'data/collector.db'}?mode=ro", uri=True)
    recent = c.execute("select substr(published_at,1,10) d, count(*) from posts "
                       "group by d order by d desc limit 3").fetchall()
    total = c.execute("select count(*) from posts").fetchone()[0]
    c.close()
except Exception as exc:
    recent, total = [], f"读库失败"

# ---- state（给监控进程用） ----
if scope == "state":
    print(f"bf_exit={1 if bf_done else 0}")
    print(f"bf_done={len(bf)}")
    print(f"bf_total={bf_total if bf_total is not None else 0}")
    print(f"bf_cur={bf_cur or ''}")
    print(f"bf_pages={pages}")
    print(f"posts_total={total if isinstance(total, int) else ''}")
    print(f"en_start={1 if en_start else 0}")
    print(f"en_done={1 if en_done else 0}")
    print(f"en_cnt={len(en)}")
    ps = f"{plan_stocks}" if plan_stocks is not None else "?"
    pl = f"{plan_pending}" if plan_pending is not None else "?"
    print(f"line=enrich {len(en)}/{ps}段 · 请求 {req}/{pl} · 成功 {succ} 失败 {fail} · 补正文 {filled} · 当前 {cur_stock or '无'}")
    raise SystemExit(0)

def bf_section():
    out = []
    bstate = ("正常结束" if any("ALL_DONE " in m or m.startswith("ALL_DONE ") for m in bf_markers)
              else ("带跳过结束" if any("ALL_DONE_WITH_SKIPS" in m for m in bf_markers)
                    else ("中止" if any("ALL_DONE_HALTED" in m for m in bf_markers) else "已结束")))
    if not bf_done and not bf_markers:
        bstate = "进行中或中断前"
    out.append(f"[backfill] {status and status or bstate}（{bstate}，队列已出 STAT {len(bf)} 只）")
    if skipped:
        out.append(f"  成功 {ok}，跳过 {skipped}（login_required），失败/中止 {failed_stat - skipped}，pages {pages}")
    else:
        out.append(f"  成功 {ok}，失败/中止 {failed_stat}，pages {pages}")
    for k, v in sorted(reasons.items(), key=lambda kv: -kv[1]):
        out.append(f"    stop_reason={k} × {v}")
    if bf_markers:
        out.append("  结束标记 " + bf_markers[-1].strip())
    if dc_before and dc_after:
        diffs = {d: dc_after[d] - dc_before.get(d, 0) for d in sorted(set(dc_before) | set(dc_after))}
        nz = {d: v for d, v in diffs.items() if v}
        dstr = "  ".join(f"{d} {v:+d}" for d, v in list(nz.items())[-6:]) or "无变化"
        tstr = f"总帖 {tot_before}→{tot_after} ({tot_after - tot_before:+d})" if (tot_before is not None and tot_after is not None) else ""
        out.append(f"  DAYCOUNT {tstr} | 日增量 {dstr}")
    for h in bf_halts:
        out.append(f"  中止 {h.strip()[:120]}")
    if fb_blocks:
        for _fl, _fclosed in fb_blocks:
            _fs = [l for l in _fl if l.startswith("STAT status=")]
            _fok = sum(1 for l in _fs if "status=SUCCESS" in l)
            _fskip = sum(1 for l in _fs if "stop_reason=login_required" in l)
            _fpages = sum(int(m.group(1)) for m in (re.search(r"pages=(\d+)", l) for l in _fs) if m)
            _tag = "补跑(登录 profile)" if _fclosed else "补跑(登录 profile·进行中或中断前)"
            out.append(f"  {_tag}: 已出 STAT {len(_fs)} 只，成功 {_fok}，仍 login_required {_fskip}，pages {_fpages}")
    fb_skips = [l for l in bf_raw if l.startswith("LOGIN_FALLBACK_SKIP")]
    for _sl in fb_skips:
        out.append("  " + _sl.strip())
    return out

def en_section():
    out = []
    ps = f"{plan_stocks}" if plan_stocks is not None else "?"
    pl = f"{plan_pending}" if plan_pending is not None else "?"
    out.append(f"[enrich] {status and status or ''}（近 {scope_md} 天窗口：计划 {ps} 只 / {pl} 帖）")
    out.append(f"  已完成 {len(en)} 段：累计请求 {req}，成功 {succ}，失败 {fail}，补正文 {filled}")
    if cur_stock:
        out.append(f"  正在处理 {cur_stock}（本段计划 pending={cur_pend}，本段已发请求约 {j_cur} 条）")
    else:
        out.append(f"  正在处理：{'已结束' if en_done else '无（在段间或尚未开始下一段）'}")
    if not en_start:
        out.append("  enrich 尚未开始")
    elif baseline is not None:
        out.append(f"  jsonl 本轮增量 {j_total} 条（{', '.join(f'{k} {v}' for k, v in j_res.most_common()) or '无'}）")
    en_halts = [l for l in en_body if l.startswith("HALT_ON_")]
    for h in en_halts:
        out.append(f"  中止 {h.strip()[:120]}")
    if en_exit_idx is not None:
        out.append("  结束标记 " + en_body[en_exit_idx].strip())
    return out

if scope in ("all", "backfill"):
    print("========== 报告 ==========")
    print("\n".join(bf_section()))
if scope == "all":
    print("-" * 40)
if scope in ("all", "enrich"):
    print("\n".join(en_section()))
if scope == "all":
    out_db = "入库      " + "  ".join(f"{d} {n}" for d, n in recent) + (f"   | 总帖数 {total:,}" if isinstance(total, int) else f"   | {total}")
    print(out_db)
    print("==============================")
PY
}

# 原子写报告文件；TTY=1 时同时输出到原终端 fd 3
write_report() {
  local scope=$1 rstatus=$2 target=$3 to_tty=${4:-0}
  local tmp="${target}.$$.$RANDOM.tmp"
  report "$LOG" "$scope" "$rstatus" > "$tmp" 2>&1 || true
  mv -f "$tmp" "$target" 2>/dev/null || true
  if [ "$to_tty" = "1" ]; then
    status_clear
    cat "$target" >&3 2>/dev/null || cat "$target"
  fi
}

# `--report [日志]`：只看当前/最近一轮的情况，不跑采集、不拿锁。
if [ "${1:-}" = "--report" ]; then
  REPORT_LOG=${2:-"$LOG_DIR/daily-$(date +%Y%m%d).log"}
  [ -f "$REPORT_LOG" ] || { echo "没有日志：$REPORT_LOG"; exit 1; }
  report "$REPORT_LOG" all "查询时点"
  exit 0
fi

# 锁（pid 在锁里；残留锁可接管）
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

MAIN_PID=$$
STOP_FILE="$LOCK/.monitor_stop"
TIMEOUT_FILE="$LOCK/.timeout"
SIGNAL_HIT=""

exec 3>&1
exec >> "$LOG" 2>&1
echo "[daily] $(date '+%F %T') 开始（DAYS=${DAYS:-2}，超时 ${MAX_MINUTES} 分钟，SLEEP_AFTER=${SLEEP_AFTER}）"

# 终端进度行：原地刷新同一行（\r 回行首 + \033[K 清到行尾）。非 TTY 不输出。
# DAILY_TTY_PROGRESS=1 用于测试/强制。
TTY_STATUS=0
[ -t 3 ] && TTY_STATUS=1
[ "${DAILY_TTY_PROGRESS:-0}" = "1" ] && TTY_STATUS=1
status_line() {
  [ "$TTY_STATUS" = "1" ] || return 0
  printf '\r\033[K%s' "$1" >&3 2>/dev/null || true
}
status_clear() {
  [ "$TTY_STATUS" = "1" ] || return 0
  printf '\r\033[K' >&3 2>/dev/null || true
}

# 列出某进程的整个子孙树（含 python 采集进程，不只 .sh）
descendants() {
  "$PY" - "$1" <<'PY'
import subprocess, sys
root = int(sys.argv[1])
out = subprocess.run(["ps", "-eo", "pid=,ppid="], capture_output=True, text=True).stdout.splitlines()
kids = {}
for line in out:
    p = line.split()
    if len(p) == 2 and p[0].isdigit() and p[1].isdigit():
        kids.setdefault(int(p[1]), []).append(int(p[0]))
res = []
stack = [root]
while stack:
    cur = stack.pop()
    for c in kids.get(cur, []):
        res.append(c)
        stack.append(c)
print(" ".join(str(p) for p in res))
PY
}

PY=${PY:-/opt/homebrew/anaconda3/bin/python3}
export PY
BASE_POSTS=$("$PY" -c 'import sqlite3,sys; print(sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True).execute("select count(*) from posts").fetchone()[0])' "$REPO/data/collector.db" 2>/dev/null || true)

sleep_again() {
  if [ "$SLEEP_AFTER" = "1" ]; then
    echo "[daily] $(date '+%F %T') 回到睡眠"
    osascript -e 'tell application "System Events" to sleep' >/dev/null 2>&1 || \
      echo "[daily] 睡眠失败：可能缺少「自动化」权限"
  fi
}

FINAL_DONE=0
CHAIN_PID=""
MONITOR_PID=""
WATCHDOG_PID=""
CAFFEINATE_PID=""

cleanup_procs() {
  touch "$STOP_FILE" 2>/dev/null || true
  if [ -n "$MONITOR_PID" ]; then
    for _c in $(pgrep -P "$MONITOR_PID" 2>/dev/null); do kill "$_c" 2>/dev/null || true; done
    kill "$MONITOR_PID" 2>/dev/null || true
  fi
  [ -n "$WATCHDOG_PID" ] && kill "$WATCHDOG_PID" 2>/dev/null
  [ -n "$CAFFEINATE_PID" ] && kill "$CAFFEINATE_PID" 2>/dev/null
  return 0
}

on_signal() {
  local sig=$1
  SIGNAL_HIT=$sig
  # 防止同一次中断重入
  trap - TERM INT HUP
  # 把信号转发给采集链（其子树）
  if [ -n "$CHAIN_PID" ] && kill -0 "$CHAIN_PID" 2>/dev/null; then
    local pids
    pids=$(descendants "$CHAIN_PID")
    kill -TERM $pids "$CHAIN_PID" 2>/dev/null || true
  fi
  echo "[daily] $(date '+%F %T') 收到信号 $sig，输出中断前报告"
  cleanup_procs
  write_report all "被中断（收到 $sig）" "$REPORT_FILE" 1
  FINAL_DONE=1
  rm -rf "$LOCK" 2>/dev/null || true
  exit 130
}

on_exit() {
  local code=$?
  cleanup_procs
  if [ "$FINAL_DONE" = "0" ]; then
    echo "[daily] $(date '+%F %T') 脚本退出（code=$code，未完成正常收尾），补写当前情况"
    write_report all "异常退出（exit=$code）" "$REPORT_FILE" 1
  fi
  rm -rf "$LOCK" 2>/dev/null || true
}
trap 'on_exit' EXIT
trap 'on_signal TERM' TERM
trap 'on_signal INT' INT
trap 'on_signal HUP' HUP

caffeinate -dims -w $$ &
CAFFEINATE_PID=$!

(
  DAYS=${DAYS:-2} zsh scripts/ops/backfill_all_stocks.sh
  echo "[daily] $(date '+%F %T') backfill exit=$?"
  zsh scripts/ops/enrich_all_stocks.sh
  echo "[daily] $(date '+%F %T') enrich exit=$?"
) &
CHAIN_PID=$!

# 阶段性监控：backfill 一完成立即出报告；enrich 每出新段/定期刷新快照
monitor_loop() {
  local bf_reported=0 last_en_cnt=-1 last_emit=0 now
  while true; do
    [ -f "$STOP_FILE" ] && break
    [ -d "$LOCK" ] || break
    kill -0 "$MAIN_PID" 2>/dev/null || break
    sleep "$POLL_SEC"
    [ -f "$STOP_FILE" ] && break
    kill -0 "$MAIN_PID" 2>/dev/null || break
    local st
    st=$(report "$LOG" state "" 2>/dev/null)
    local bf_exit en_start en_done en_cnt oneline bf_done bf_total bf_cur bf_pages posts_total
    bf_exit=$(print -r -- "$st" | grep '^bf_exit=' | cut -d= -f2)
    en_start=$(print -r -- "$st" | grep '^en_start=' | cut -d= -f2)
    en_done=$(print -r -- "$st" | grep '^en_done=' | cut -d= -f2)
    en_cnt=$(print -r -- "$st" | grep '^en_cnt=' | cut -d= -f2)
    oneline=$(print -r -- "$st" | grep '^line=' | cut -d= -f2-)
    bf_done=$(print -r -- "$st" | grep '^bf_done=' | cut -d= -f2)
    bf_total=$(print -r -- "$st" | grep '^bf_total=' | cut -d= -f2)
    bf_cur=$(print -r -- "$st" | grep '^bf_cur=' | cut -d= -f2)
    bf_pages=$(print -r -- "$st" | grep '^bf_pages=' | cut -d= -f2)
    posts_total=$(print -r -- "$st" | grep '^posts_total=' | cut -d= -f2)
    if [ "$bf_exit" = "1" ] && [ "$bf_reported" = "0" ]; then
      echo "[daily] $(date '+%F %T') backfill 结束，先输出 backfill 报告"
      write_report backfill "backfill 完成报告" "$BACKFILL_REPORT" 1
      bf_reported=1
      last_emit=$(date +%s)
    fi
    if [ "$en_start" = "1" ] && [ "$en_done" = "0" ]; then
      now=$(date +%s)
      local new_seg=0
      [ -n "$en_cnt" ] && [ "$en_cnt" != "$last_en_cnt" ] && [ "$en_cnt" != "0" ] && new_seg=1
      if [ $((now - last_emit)) -ge "$ENRICH_SNAP_SEC" ] || { [ "$new_seg" = "1" ] && [ $((now - last_emit)) -ge 15 ]; }; then
        write_report enrich "enrich 阶段性快照" "$ENRICH_PROGRESS" 0
        if [ "$TTY_STATUS" != "1" ]; then
          print -r -- "[daily] $(date '+%T') $oneline" >&3 2>/dev/null || true
        fi
        last_en_cnt=$en_cnt
        last_emit=$now
      fi
    fi
    # TTY：每轮原地刷新同一行（backfill 阶段 / enrich 阶段）
    if [ "$TTY_STATUS" = "1" ]; then
      if [ "$bf_exit" = "0" ]; then
        local new_txt="?"
        if [ -n "$BASE_POSTS" ] && [ -n "$posts_total" ]; then
          new_txt=$(printf '%+d' $((posts_total - BASE_POSTS)))
        fi
        status_line "[$(date '+%T')] backfill ${bf_done:-0}/${bf_total:-?} ${bf_cur:--} · pages ${bf_pages:-0} · 新增帖子 ${new_txt}"
      elif [ "$en_done" = "0" ]; then
        status_line "[$(date '+%T')] $oneline"
      fi
    fi
  done
}
monitor_loop &
MONITOR_PID=$!

# 超时看门狗：到点杀整棵子孙树（含 python）
(
  elapsed=0
  while [ "$elapsed" -lt $((MAX_MINUTES * 60)) ]; do
    [ -f "$STOP_FILE" ] && exit 0
    sleep 5
    elapsed=$((elapsed + 5))
    kill -0 "$MAIN_PID" 2>/dev/null || exit 0
    kill -0 "$CHAIN_PID" 2>/dev/null || exit 0
  done
  if kill -0 "$CHAIN_PID" 2>/dev/null; then
    touch "$TIMEOUT_FILE" 2>/dev/null
    echo "[daily] $(date '+%F %T') 超时 ${MAX_MINUTES} 分钟，终止整条链（含子进程）"
    PIDS=$(descendants "$CHAIN_PID")
    kill -TERM $PIDS "$CHAIN_PID" 2>/dev/null || true
    sleep 5
    PIDS=$(descendants "$CHAIN_PID")
    kill -KILL $PIDS "$CHAIN_PID" 2>/dev/null || true
  fi
) &
WATCHDOG_PID=$!

wait "$CHAIN_PID" 2>/dev/null
CHAIN_RC=$?
touch "$STOP_FILE" 2>/dev/null || true
kill "$MONITOR_PID" "$WATCHDOG_PID" "$CAFFEINATE_PID" 2>/dev/null || true

if [ -f "$TIMEOUT_FILE" ]; then
  echo "[daily] $(date '+%F %T') 结束（超时中断，chain rc=$CHAIN_RC）"
  write_report backfill "超时中断前 backfill 情况" "$BACKFILL_REPORT" 0
  write_report all "超时中断（${MAX_MINUTES} 分钟看门狗终止）" "$REPORT_FILE" 1
else
  echo "[daily] $(date '+%F %T') 完成"
  write_report all "全部完成" "$REPORT_FILE" 1
fi
FINAL_DONE=1

cleanup_procs
rm -rf "$LOCK" 2>/dev/null || true
sleep_again
