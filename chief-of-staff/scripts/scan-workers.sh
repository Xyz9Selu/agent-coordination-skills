#!/usr/bin/env bash
#
# 幕僚长巡检的事件流：每 INTERVAL 秒看一遍盘面，**每行输出 = 一个事件**，没变化就不出声（心跳除外）。
# 写的只有两样：`git fetch`，以及迁移闸（merge-gate.sh）往 PR 的 head 提交挂的 commit status（MERGE_GATE=0 关掉）。
# 不发评论、不改标签、不碰 git 的其它东西。
# 依赖：herdr、git；盯 PR（PR-* 事件、撞号扫描的 --prs、迁移闸）要 gh 且仓库在 GitHub 上 —— 不是的话设 WATCH_PRS=0。
#
# ── 怎么挂 ────────────────────────────────────────────────────────────────────────────────────────
# 用 Claude Code 的 Monitor 工具（每行 stdout 变成一条通知）：
#
#   Monitor(
#     description: "chief-of-staff 巡检 <仓库名>",
#     command: "REPO=/path/to/repo MIGRATION_DIR=<迁移目录> ADR_DIR=<ADR 目录> \
#               ~/.agents/skills/chief-of-staff/scripts/scan-workers.sh",
#     timeout_ms: 1800000)           # 上限 30 分钟；到期收到通知就原样再挂一次
#
# 重挂会丢掉内存里的状态：第一轮只记基线、不报变化，然后出一行 SCAN-READY 当快照。
# 不需要在外面再套 grep 过滤：只报**本项目**的 agent（cwd 与 REPO 同一个 git 仓库——主 checkout 和它的 worktree
# 都算，按 `git rev-parse --git-common-dir` 判），别的项目的只在快照 / 心跳里计个数；撞号只扫本项目 worker 的
# worktree 和打开着的 PR（见下）。
#
# 环境变量：
#   REPO           仓库主 checkout 的路径（必填）
#   MIGRATION_DIR  迁移目录、ADR_DIR  ADR 目录（相对 REPO，交给 scan-collisions.sh；都不设 = 不扫撞号，开头说一次）
#   MERGE_GATE=1   设了 MIGRATION_DIR 且 WATCH_PRS=1 时，每轮跑 merge-gate.sh 给新增了迁移的 PR 挂 commit status；
#                  0 = 不挂（开头说一次）
#   INTERVAL=90    轮询间隔（秒）
#   HEARTBEAT=300  心跳间隔（秒）；0 = 不出心跳
#   DEFAULT_REMOTE=origin  DEFAULT_BRANCH=main
#   EXTRA_REFS     撞号扫描另外当作来源扫的 ref，空格分隔（例如基准是 dev 时设 `origin/main`：main 上有 dev 没有的迁移 / ADR 也算一方）
#   WATCH_PRS=1    0 = 不调 gh：不出 PR-* 事件，撞号只扫 worker 的 worktree（开头说一次）
#   SELF_PANE=$HERDR_PANE_ID  幕僚长自己的 pane，查重复幕僚长时排除它；为空就不查（开头说一次）
#   LOAD_WARN=<核数>  整机 1 分钟负载高于它（连续两轮）报 LOAD-HIGH
#   AUTO_CONTINUE=1  agent 因断网停住（AGENT-NETERR）时自动补发 `continue`，条件见下；0 = 只报不发
#
# ── 事件，以及幕僚长该怎么反应 ────────────────────────────────────────────────────────────
#   SCAN-READY     开始盯了：盯着哪些 agent、同项目里还有哪些没名字的会话（peers）、几个打开的 PR、main 在哪。
#                  核对名单是不是你以为的那些。
#   HEARTBEAT      定时轻看一眼（默认每 5 分钟轻看，事件来了再全查；用户定的节奏）。行里带当前状态
#                  一览；没有别的事件就不必做什么，有异常（某个 working 很久不动之类）再去读那个 pane。
#   AGENT-NEW      本项目出现了一个新的有名字的 agent。是你起的就核它送达了没有；不是你起的，弄清是谁的。
#   AGENT-GONE     agent 从 `herdr agent list` 里消失（进程退出）。收尾过的正常；没收尾的去看 worktree、分支、PR。
#   AGENT-STATUS   状态变了，**连续两轮一致才报**（防抖，见下），附画面最后几行。working→idle/done 多半是
#                  做完一步或在等人：读回它说了什么，该回话就回话。
#                  看不清的：agy 接口报错停住只报成 idle（和做完分不出）、pane 被滚上去时的新权限框（读的是
#                  visible）——见 patrol.md「事件流」的「它看不清的东西」。
#   PEER-NEW / PEER-TITLE / PEER-GONE   本项目里**没有名字**的会话（用户自己开的、别的会话起的）开了、换了标题、关了。
#                  标「同工作区」（和 SELF_PANE 在同一个 herdr workspace）或「同项目」。标题≈它正在做的事，换标题
#                  连续两轮一致才报；working / idle 来回切不报。它们不归你管，放在注意范围里：派活前查它占了哪些
#                  Issue、在动哪些分支；它合进 main 后核有没有冲掉别人的改动、弄红测试、和你的 worker 撞迁移号。
#                  要协调就发消息问它，要拍板的问用户，不替它做主。见 SKILL.md「注意范围」。
#   AGENT-PROMPT   画面上有权限 / 确认框，**不防抖，立刻报**。去看框里问的是什么；在授权范围内就替用户点，
#                  否则转给用户。
#   PR-NEW / PR-STATE / PR-LEFT   新 PR、draft↔ready、PR 离开 open 列表（附现在的状态：MERGED / CLOSED）。
#                  新 PR → 核它的足迹（patrol.md「三种核查标记」）；MERGED → 核落地、收尾（closeout.sh）。
#   MAIN-MOVED     origin/main 前进了（通常是有 PR 合并），附最多三条提交标题。所有在飞分支的「vs 主干」结论
#                  作废（patrol.md「否定结论会腐烂」的表），撞号这一轮已经自动重扫。
#   COLLISION      撞号扫描的 🔴 行变了（新出现或内容变化），附全部 🔴 行。按 scan-collisions.sh 的建议协调：
#                  先合并的保号，后合并的让路。
#   COLLISION-CLEAR  之前报过的撞号都没了。
#   GATE           迁移闸改了一张 PR 的 commit status，一条一行：「#N success|pending|failure 描述」。没变化不出声。
#                  success → 这张现在可以合，可以告诉用户；failure → 描述里写了该改什么，转给那张 PR 的 worker；
#                  pending → 排在别的 PR 后面或还是 draft，等着。规则见 merge-gate.sh 文件头、patrol.md「迁移闸」。
#   COS-DUPLICATE  本项目里另有一个 pane 的标题是「… - CoS of …」（不是 SELF_PANE）。**不防抖，立刻报**：停止发牌，问用户要不要停掉它，
#                  见 SKILL.md「同一项目只能有一个幕僚长」。只认得出按本技能改过名、herdr 看得见的那种。
#   LOAD-HIGH / LOAD-OK  整机负载连续两轮高于 / 回到 LOAD_WARN 以下，附本项目与其它项目各有几个 working。负载是
#                  整台机器的，别的项目的 worker 也在里面：高着就先别起新 worker、别让自己的 worker 开重活；
#                  别的项目的 agent 不归你动。
#   AGENT-NETERR   本项目的 agent 画面最后几行是 `API Error` + `Can't reach` / `EAI_AGAIN` / `connection`，且状态不是
#                  working：断网后重试用完、回合结束，herdr 把它报成 done / idle，和做完分不出。**同一次停住只报一次**，
#                  恢复成 working 后才重新武装。附那一行。AUTO_CONTINUE=1 时脚本会自己补发（见 AGENT-NUDGED），
#                  幕僚长不用急着敲 continue；看这一行是不是真断网、网通了没有；补发条件不满足（见下）的才轮到你。
#   AGENT-NUDGED   脚本往这个 agent 的输入框发了 `continue` + Enter。**全部满足才发**：这一轮 `git fetch` 是通的（和
#                  PROBE-OK / PROBE-ERROR 同一个判断）；画面上没有权限 / 确认框（AGENT-PROMPT 同一个判断，Enter 会替它点
#                  Yes）；输入框是空的、也没有面板盖着（herdr-agents §2「别往有人在打字的输入框里发」同一个判法）；
#                  同一次停住最多补发 2 次，两次之间至少隔 2 轮。补发后读回它是不是接着干了；补发 2 次还停着就是
#                  真断了很久或别的问题，去看画面、问用户。这是对「Claude Code 2.1.334 上 EAI_AGAIN 重试用完会结束
#                  回合（另在 settings 里设了 CLAUDE_CODE_MAX_RETRIES=15）」的适应，见 HISTORY #49；推翻条件：升级
#                  后重测，断网几分钟，回合不再结束。
#   PROBE-ERROR    某个探测失败（herdr / gh / git fetch / 撞号扫描或迁移闸退出 9）。**失败不吞掉**，但同一个错误只在
#                  第一次出现时报一行；PROBE-OK 表示它恢复了。没恢复之前，这一项的「没事件」不是「没变化」。
#
# ── 为什么这样 ───────────────────────────────────────────────────────────────────────────────────
# 来历见 chief-of-staff/HISTORY.md #35。
# · 状态防抖：herdr 的 agent_status 是刮屏得来的、会抖（herdr-agents §3 陷阱 ③）。新状态要连续两轮一致才报；
#   权限框是要人动手的，不防抖。
# · 心跳：Monitor 没事件就不会叫醒幕僚长，「没事件」和「脚本挂了」分不出来；心跳把两者分开，也给轻看定了节奏。
# · 撞号只把 herdr agent 所在的、属于 REPO 的 worktree 交给 scan-collisions.sh，不扫本机所有 worktree。
# · 只报本项目的 agent：herdr 的 agent 列表是整台机器的，曾混进别的项目的 agent（见 HISTORY #38）。
# · 本项目没名字的会话也报（开 / 关 / 换标题）：同项目的别的会话占过 Issue、撞过迁移号、合并时冲掉过文件，
#   之前只计个数，幕僚长看不见（见 HISTORY #45）。项目按 git common
#   dir 判，不按幕僚长标题里的项目简称（简称是随手起的，会重、会变）。
# · 负载报整机的：两个项目的幕僚长抢同一批核，谁的 worker 列表里都看不见对方（见 HISTORY #38）。
# · 仓库路径、目录都从环境变量来，不写死某个仓库；main 前进单独成事件。
# 文件放在技能仓库里，不放会话临时目录（重启会清掉 /tmp）。

set -u
: "${REPO:?REPO=仓库主 checkout 的路径}"
REPO=$(cd "$REPO" && pwd) || exit 9
INTERVAL=${INTERVAL:-90}
HEARTBEAT=${HEARTBEAT:-300}
DEFAULT_REMOTE=${DEFAULT_REMOTE:-origin}
DEFAULT_BRANCH=${DEFAULT_BRANCH:-main}
WATCH_PRS=${WATCH_PRS:-1}
EXTRA_REFS=${EXTRA_REFS:-}
SELF_PANE=${SELF_PANE-${HERDR_PANE_ID:-}}
LOADAVG_FILE=${LOADAVG_FILE:-/proc/loadavg}
ncpu=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
LOAD_WARN=${LOAD_WARN:-$ncpu}
BASE="$DEFAULT_REMOTE/$DEFAULT_BRANCH"
SCAN_COLLISIONS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scan-collisions.sh"
MERGE_GATE_SH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/merge-gate.sh"
export MIGRATION_DIR="${MIGRATION_DIR:-}" ADR_DIR="${ADR_DIR:-}"
MERGE_GATE=${MERGE_GATE:-1}
gate_on=0
[ "$MERGE_GATE" = 1 ] && [ "$WATCH_PRS" = 1 ] && [ -n "$MIGRATION_DIR" ] && gate_on=1

STATE=$(mktemp -d) || exit 9
trap 'rm -rf "$STATE"' EXIT
AUTO_CONTINUE=${AUTO_CONTINUE:-1}
declare -A neterr_on nudge_n nudge_round nudge_pane
round=0
declare -A reported pending pending_n prompt_on probe_err cos_on proj_of peer_title peer_pend peer_n peer_scope
first=1
last_beat=$(date +%s)
main_sha=""
collisions=""
repo_common=$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || { echo "ERR: $REPO 不是 git 仓库" >&2; exit 9; }

emit() { echo "[$(date +%H:%M)] $*"; }

project_of() {  # cwd → 它所在 git 仓库的 common dir；不在仓库里为空。按 cwd 缓存
  [ -n "${proj_of[$1]+x}" ] || proj_of[$1]=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
  echo "${proj_of[$1]}"
}

load_now() {  # 整机 1 分钟负载
  if [ -r "$LOADAVG_FILE" ]; then cut -d' ' -f1 "$LOADAVG_FILE"
  else sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{print $1}'; fi
}
load_high=0; load_n=0; load=""

# 同一个探测的同一个错误只报一次；恢复时报 PROBE-OK
probe_fail() { [ "${probe_err[$1]:-}" = "$2" ] || emit "PROBE-ERROR $1: $2"; probe_err[$1]=$2; }
probe_ok()   { [ -n "${probe_err[$1]:-}" ] && emit "PROBE-OK $1"; probe_err[$1]=""; }

screen_tail() {  # 画面最后三行有内容的，去掉 TUI 的装饰行
  herdr pane read "$1" --source visible 2>/dev/null \
    | grep -vE '^\s*$|^[─━]|auto mode|bypass|shift\+tab|esc to interrupt|Press up to edit|new task\?|Tip:' \
    | tail -3 | tr '\n' ' ' | cut -c1-260
}

input_empty() {  # 0 = 输入框是空的（暗色灰字建议不算；面板盖着不算空）。判法同 herdr-agents/scripts/deliver-when-idle.sh
  local screen box
  screen=$(herdr pane read "$1" --source visible --format ansi 2>/dev/null)
  perl -pe 's/\e\[[0-9;]*m//g' <<<"$screen" | grep -aq 'Esc to close' && return 1
  box=$(printf '%s\n' "$screen" | grep -a '❯' | tail -1 \
    | perl -CSD -Mutf8 -pe 's/\e\[2m.*?\e\[0m//g; s/\e\[[0-9;]*m//g; s/^.*?❯\s*//; s/\s+$//')
  [ -z "$box" ]
}

[ -z "$MIGRATION_DIR$ADR_DIR" ] && emit "ℹ 没设 MIGRATION_DIR / ADR_DIR：不扫撞号"
[ "$WATCH_PRS" = 1 ] || emit "ℹ WATCH_PRS=0：不盯 PR，撞号只扫 worker 的 worktree"
[ -n "$SELF_PANE" ] || emit "ℹ 没有 SELF_PANE / HERDR_PANE_ID：认不出自己，不查重复幕僚长"
[ -n "$MIGRATION_DIR" ] && [ "$WATCH_PRS" = 1 ] && [ $gate_on = 0 ] && emit "ℹ MERGE_GATE=0：不给 PR 挂迁移闸状态"

while true; do
  # ---------- herdr agents ----------
  round=$((round + 1))
  worktrees=(); nudge_cand=()
  others=0; others_working=0; ours_working=0
  if agents_json=$(herdr agent list 2>&1); then
    probe_ok herdr
    # 字段分隔用 \x1f：tab 是空白类 IFS，连续的会被并掉，没名字的 agent 就错位了
    mapfile -t rows < <(python3 -c '
import json,sys
for a in json.load(sys.stdin)["result"]["agents"]:
    f=[a.get("name") or "", a["agent_status"], a["pane_id"], a.get("cwd") or "", a.get("terminal_title_stripped") or ""]
    print("\x1f".join(x.replace("\x1f"," ").replace("\n"," ") for x in f))' <<<"$agents_json" 2>/dev/null)
    declare -A seen=() cos_seen=() peer_seen=()
    for row in "${rows[@]}"; do
      IFS=$'\x1f' read -r name status pane cwd title <<<"$row"
      # 别的项目（或不在任何仓库里）的 agent：只计数，不报、不看画面
      if [ -z "$cwd" ] || [ "$(project_of "$cwd")" != "$repo_common" ]; then
        others=$((others + 1)); [ "$status" = working ] && others_working=$((others_working + 1))
        continue
      fi
      [ "$status" = working ] && ours_working=$((ours_working + 1))
      # 同一项目的另一个幕僚长：不防抖
      if [ -n "$SELF_PANE" ] && [ "$pane" != "$SELF_PANE" ] && [[ "$title" == *" - CoS of "* ]]; then
        cos_seen[$pane]=1
        [ "${cos_on[$pane]:-0}" = 1 ] || emit "COS-DUPLICATE $pane「$title」cwd=$cwd 和你是同一个项目：停止发牌，问用户要不要停掉它"
        cos_on[$pane]=1
      fi
      # 同项目没名字的会话（用户自己开的、别的会话起的）：放在注意范围里，只报开、关、换标题（标题≈它在做的事）。
      # 状态在 working / idle 之间切太频繁，不报。自己的 pane 和另一个幕僚长不在这里报。
      if [ -z "$name" ]; then
        [ "$pane" = "$SELF_PANE" ] && continue
        [[ "$title" == *" - CoS of "* ]] && continue
        peer_seen[$pane]=1
        scope=同项目; [ -n "$SELF_PANE" ] && [ "${pane%%:*}" = "${SELF_PANE%%:*}" ] && scope=同工作区
        peer_scope[$pane]=$scope
        if [ -z "${peer_title[$pane]+x}" ]; then
          [ $first = 1 ] || emit "PEER-NEW $pane（$scope）「$title」status=$status cwd=$cwd"
          peer_title[$pane]=$title; peer_pend[$pane]=""; peer_n[$pane]=0
        elif [ "$title" = "${peer_title[$pane]}" ]; then
          peer_pend[$pane]=""; peer_n[$pane]=0
        else
          if [ "$title" = "${peer_pend[$pane]}" ]; then peer_n[$pane]=$(( ${peer_n[$pane]} + 1 ))
          else peer_pend[$pane]=$title; peer_n[$pane]=1; fi
          if [ "${peer_n[$pane]}" -ge 2 ]; then
            emit "PEER-TITLE $pane（$scope）「${peer_title[$pane]}」→「$title」status=$status"
            peer_title[$pane]=$title; peer_pend[$pane]=""; peer_n[$pane]=0
          fi
        fi
        continue
      fi
      seen[$name]=1
      # 属于 REPO 的 linked worktree 交给撞号扫描（主 checkout 本身不算：那是幕僚长自己站的地方）
      if [ -n "$cwd" ] && top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) && [ "$top" != "$REPO" ] \
         && [ "$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" = "$repo_common" ]; then
        worktrees+=(--worktree "$top")
      fi
      scr=$(herdr pane read "$pane" --source visible 2>/dev/null)
      if [ -z "${reported[$name]:-}" ]; then
        [ $first = 1 ] || emit "AGENT-NEW $name ($pane) status=$status cwd=$cwd"
        reported[$name]=$status; pending[$name]=""; pending_n[$name]=0
      elif [ "$status" = "${reported[$name]}" ]; then
        pending[$name]=""; pending_n[$name]=0
      else
        # 防抖：新状态连续两轮一致才报
        if [ "$status" = "${pending[$name]:-}" ]; then pending_n[$name]=$(( ${pending_n[$name]} + 1 ))
        else pending[$name]=$status; pending_n[$name]=1; fi
        if [ "${pending_n[$name]}" -ge 2 ]; then
          emit "AGENT-STATUS $name ${reported[$name]} -> $status | $(screen_tail "$pane")"
          reported[$name]=$status; pending[$name]=""; pending_n[$name]=0
        fi
      fi
      # 权限 / 确认框：不防抖
      if grep -qE 'Do you want to (proceed|make this edit|create)|❯ 1\. Yes|Allow (once|always)|requires permission|trust this folder' <<<"$scr"; then
        [ "${prompt_on[$name]:-0}" = 1 ] || emit "AGENT-PROMPT $name ($pane) is waiting on a permission/approval prompt | $(screen_tail "$pane")"
        prompt_on[$name]=1
      else
        prompt_on[$name]=0
      fi
      # 断网停住：画面最后几行有 API Error + 断网字样、状态不是 working。同一次停住只报一次，working 后才重新武装
      neterr_line=""
      if [ "$status" != working ]; then
        neterr_line=$(grep -v '^\s*$' <<<"$scr" | tail -8 | grep -E 'API Error' | grep -iE "Can't reach|EAI_AGAIN|connection" \
          | tail -1 | sed 's/^[ ●⏺]*//' | cut -c1-200)
      fi
      if [ -n "$neterr_line" ]; then
        [ "${neterr_on[$name]:-0}" = 1 ] || emit "AGENT-NETERR $name ($pane) status=$status | $neterr_line"
        neterr_on[$name]=1
        nudge_cand+=("$name"); nudge_pane[$name]=$pane
      else
        [ "$status" = working ] && neterr_on[$name]=0
        # 画面上断网字样都没了 = 这次停住过去了，补发计数清零（补发后重试中的画面还带 Can't reach，不清）
        grep -qE "API Error|Can't reach|EAI_AGAIN" <<<"$scr" || nudge_n[$name]=0
      fi
    done
    for name in "${!reported[@]}"; do
      if [ -z "${seen[$name]:-}" ]; then
        emit "AGENT-GONE $name (no longer in herdr agent list; last status ${reported[$name]})"
        unset "reported[$name]" "pending[$name]" "pending_n[$name]" "prompt_on[$name]" "neterr_on[$name]" "nudge_n[$name]" "nudge_round[$name]" "nudge_pane[$name]"
      fi
    done
    for p in "${!cos_on[@]}"; do [ -n "${cos_seen[$p]:-}" ] || unset "cos_on[$p]"; done
    for p in "${!peer_title[@]}"; do
      if [ -z "${peer_seen[$p]:-}" ]; then
        emit "PEER-GONE $p（${peer_scope[$p]}）「${peer_title[$p]}」"
        unset "peer_title[$p]" "peer_pend[$p]" "peer_n[$p]" "peer_scope[$p]"
      fi
    done
    unset seen cos_seen peer_seen
  else
    probe_fail herdr "herdr agent list failed: $(head -c 200 <<<"$agents_json")"
  fi

  # ---------- 整机负载（防抖：连续两轮越线才翻） ----------
  if load=$(load_now) && [ -n "$load" ]; then
    probe_ok load
    over=$(awk -v l="$load" -v w="$LOAD_WARN" 'BEGIN{print (l > w) ? 1 : 0}')
    if [ "$over" != "$load_high" ]; then load_n=$((load_n + 1)); else load_n=0; fi
    if [ $load_n -ge 2 ]; then
      load_high=$over; load_n=0
      if [ "$load_high" = 1 ]; then tag=LOAD-HIGH; else tag=LOAD-OK; fi
      [ $first = 1 ] || emit "$tag load ${load}（${ncpu} 核，阈值 $LOAD_WARN）| working：本项目 $ours_working，其它项目 $others_working"
    fi
  else
    probe_fail load "读不到整机负载（$LOADAVG_FILE / sysctl vm.loadavg）"
  fi

  # ---------- main 前进 ----------
  if err=$(git -C "$REPO" fetch -q "$DEFAULT_REMOTE" 2>&1); then probe_ok fetch
  else probe_fail fetch "git fetch failed: $(head -c 200 <<<"$err")"; fi
  if sha=$(git -C "$REPO" rev-parse --verify --quiet "$BASE"); then
    if [ -n "$main_sha" ] && [ "$sha" != "$main_sha" ]; then
      emit "MAIN-MOVED $BASE ${main_sha:0:8} -> ${sha:0:8} | $(git -C "$REPO" log --format='%s' "$main_sha..$sha" | head -3 | tr '\n' ';' | cut -c1-260)"
    fi
    main_sha=$sha
  else
    probe_fail main "no $BASE in $REPO"
  fi

  # ---------- 断网停住的自动续跑（要用这一轮的 fetch 结果，所以放在它后面） ----------
  if [ "$AUTO_CONTINUE" = 1 ] && [ -z "${probe_err[fetch]:-}" ]; then
    for name in "${nudge_cand[@]}"; do
      [ "${prompt_on[$name]:-0}" = 1 ] && continue
      [ "${nudge_n[$name]:-0}" -ge 2 ] && continue
      [ -n "${nudge_round[$name]:-}" ] && [ $(( round - nudge_round[$name] )) -lt 2 ] && continue
      input_empty "${nudge_pane[$name]}" || continue
      herdr agent prompt "$name" continue --wait --until working --timeout 20000 >/dev/null 2>&1; rc=$?
      nudge_n[$name]=$(( ${nudge_n[$name]:-0} + 1 )); nudge_round[$name]=$round
      emit "AGENT-NUDGED $name (${nudge_pane[$name]}) sent continue (${nudge_n[$name]}/2) rc=$rc"
    done
  fi

  # ---------- 打开的 PR ----------
  if [ "$WATCH_PRS" != 1 ]; then :
  elif prs=$(cd "$REPO" && gh pr list --state open --limit 100 --json number,isDraft,title \
        --jq '.[] | "\(.number)\t\(if .isDraft then "draft" else "ready" end)\t\(.title[:70])"' 2>&1); then
    probe_ok gh
    sort <<<"$prs" | grep . > "$STATE/prs.new"
    if [ -f "$STATE/prs.old" ]; then
      while IFS=$'\t' read -r num st title; do
        old=$(awk -F'\t' -v n="$num" '$1==n{print $2}' "$STATE/prs.old")
        if [ -z "$old" ]; then emit "PR-NEW #$num ($st) $title"
        elif [ "$old" != "$st" ]; then emit "PR-STATE #$num $old -> $st $title"; fi
      done < "$STATE/prs.new"
      while IFS=$'\t' read -r num st title; do
        if ! awk -F'\t' -v n="$num" '$1==n{f=1} END{exit !f}' "$STATE/prs.new"; then
          s=$(cd "$REPO" && gh pr view "$num" --json state --jq .state 2>/dev/null || echo "?")
          emit "PR-LEFT #$num now $s $title"
        fi
      done < "$STATE/prs.old"
    fi
    mv "$STATE/prs.new" "$STATE/prs.old"
  else
    probe_fail gh "gh pr list failed: $(head -c 200 <<<"$prs")"
  fi

  # ---------- 撞号 ----------
  if [ -n "$MIGRATION_DIR$ADR_DIR" ]; then
    src=("${worktrees[@]}"); [ "$WATCH_PRS" = 1 ] && src+=(--prs)
    [ -n "$EXTRA_REFS" ] && read -r -a _extra <<<"$EXTRA_REFS" && src+=("${_extra[@]}")
    if [ ${#src[@]} = 0 ]; then out=""; rc=0   # 没有在飞的 worktree、也不看 PR：没东西可扫（不带参数调它会默认 --prs）
    else out=$(cd "$REPO" && "$SCAN_COLLISIONS" --no-fetch "${src[@]}" 2>&1); rc=$?; fi
    if [ $rc = 9 ] || { [ $rc != 0 ] && [ $rc != 1 ]; }; then
      probe_fail collisions "scan-collisions.sh rc=$rc: $(tail -2 <<<"$out" | tr '\n' ' ' | cut -c1-200)"
    else
      probe_ok collisions
      now=$(grep '🔴' <<<"$out" | sed 's/^ *//')
      if [ "$now" != "$collisions" ]; then
        if [ -n "$now" ]; then emit "COLLISION $(tr '\n' ' ' <<<"$now" | cut -c1-1500)"
        else emit "COLLISION-CLEAR 之前报的撞号都没了"; fi
      fi
      collisions=$now
    fi
  fi

  # ---------- 迁移闸：给新增了迁移的 PR 挂 commit status（没变的不发，每发一条出一行 GATE） ----------
  if [ $gate_on = 1 ]; then
    if gate_out=$(cd "$REPO" && "$MERGE_GATE_SH" --no-fetch 2>&1); then
      probe_ok gate
      while IFS= read -r l; do [ -n "$l" ] && emit "GATE $l"; done <<<"$gate_out"
    else
      probe_fail gate "merge-gate.sh rc=$?: $(tail -2 <<<"$gate_out" | tr '\n' ' ' | cut -c1-200)"
    fi
  fi

  # ---------- 首轮快照 / 心跳 ----------
  overview() {
    local a s=""
    for a in "${!reported[@]}"; do s+="$a=${reported[$a]} "; done
    local n; n=$(grep -c . "$STATE/prs.old" 2>/dev/null)
    local q="" p
    for p in $(printf '%s\n' "${!peer_title[@]}" | sort); do q+="$p（${peer_scope[$p]}）「${peer_title[$p]}」 "; done
    echo "agents: ${s:-（无）}| peers: ${q:-（无）}| 其它项目 agent $others 个（working $others_working）| load ${load:-?}/${ncpu} 核 | open PRs: ${n:-?} | $BASE ${main_sha:0:8} | 撞号 $(grep -c '🔴' <<<"$collisions") | 迁移闸 $([ $gate_on = 1 ] && echo 开 || echo 关)"
  }
  if [ $first = 1 ]; then
    emit "SCAN-READY $(overview)"
    first=0
  elif [ "$HEARTBEAT" -gt 0 ] && [ $(( $(date +%s) - last_beat )) -ge "$HEARTBEAT" ]; then
    emit "HEARTBEAT $(overview)"
    last_beat=$(date +%s)
  fi
  sleep "$INTERVAL"
done
