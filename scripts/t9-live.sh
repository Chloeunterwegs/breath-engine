#!/usr/bin/env bash
# T9 现场一条命令：选证书（A 现证 / B 现签）→ 自检 → 落回执 → 起 HTTPS
#
#   ./scripts/t9-live.sh                 # 现场用：有可用现证走 A，否则自动现签走 B
#   REHEARSAL=1 ./scripts/t9-live.sh     # 预演用：回执首行标 REHEARSAL，不计入生效证据
#   ./scripts/t9-live.sh check           # 只扫不选：LIVE 回执必须恰好一份，否则 fail-closed
#   FORCE_NEW=1 ./scripts/t9-live.sh     # 强制现签（B），必弹一次"非私人连接"
#   PORT=9443 ./scripts/t9-live.sh       # 换端口
#   CERT=.../breath.cer KEY=.../breath.key ./scripts/t9-live.sh   # 指定现证
#
# 依赖：openssl（macOS 自带）、python3。零安装。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${PORT:-8443}"
DAYS="${DAYS:-14}"   # 现签只活到这次验收，不做长期证书
EVID="${T9_EVIDENCE_DIR:-$HOME/.hermes/kanban/evidence}"

# ── 共享：分支链生效值解析 ──────────────────────────────
# check 与 amend CLI 必须走同一个入口。两份实现＝两份「当前值」定义，
# 今天对齐、明天改一处忘另一处，同一个 bug 原样复发（第一版就栽在这）。
# 用法：resolve_branch_chain <amend文件>；结果在 CHAIN_LINE / CHAIN_EFF，
#       无链则 CHAIN_EFF 为空；坏链返回 1（调用方必须停机，不许回退）。
CHAIN_LINE=""; CHAIN_EFF=""
resolve_branch_chain() {
  CHAIN_LINE=""; CHAIN_EFF=""
  local amf="$1"
  [ -f "$amf" ] && [ -s "$amf" ] || return 0
  if grep -q '新值=真机呼吸' "$amf"; then
    echo "✗ fail-closed：amend 链里出现正向记录（新值=真机呼吸），违反「正向只能新开一场」。停机，不回退。" >&2
    return 1
  fi
  CHAIN_LINE="$(tail -1 "$amf")"
  case "$CHAIN_LINE" in
    *" | sha256="*) ;;
    *) echo "✗ fail-closed：amend 最新记录格式不可解析（缺 sha256），不回退。" >&2; return 1 ;;
  esac
  local body="${CHAIN_LINE% | sha256=*}" got="${CHAIN_LINE##* | sha256=}"
  local calc; calc="$(printf '%s' "$body" | shasum -a 256 | cut -d' ' -f1)"
  if [ "$got" != "$calc" ]; then
    echo "✗ fail-closed：amend 最新记录自身校验失败（记 ${got}／算 ${calc}），不回退到上一条，先人工查清。" >&2
    return 1
  fi
  case "$body" in
    *"作废=comment "*) ;;
    *) echo "✗ fail-closed：amend 最新记录缺可解析的作废指针（comment id），不回退。" >&2; return 1 ;;
  esac
  CHAIN_EFF="$(printf '%s' "$body" | sed -n 's/.*新值=\([^|]*\)|.*/\1/p' | sed 's/ *$//')"
  return 0
}

# 0a) 追加式更正：branch.txt 是 write-once，写错一次就永久冲突 —— 给它一条出口。
#     规矩：只许负向（→演示分支）；正向（→真机呼吸）只能新开一场 LIVE、新 token。
#     .amend 纯 append，当前值＝最后一条自身校验通过且作废指针可解析的记录；不回退。
if [ "${1:-}" = "amend" ]; then
  ATOK=""; ATO=""; AWHY=""; AVOID=""
  if [ "$#" -gt 1 ]; then shift; for a in "$@"; do
    case "$a" in
      --token=*) ATOK="${a#--token=}" ;;
      --to=*)    ATO="${a#--to=}" ;;
      --why=*)   AWHY="${a#--why=}" ;;
      --void=*)  AVOID="${a#--void=}" ;;
    esac
  done; fi
  [ -n "$ATOK" ] && [ -n "$ATO" ] || { echo "✗ 用法：amend --token=<session> --to=演示分支 --void=\"comment <id> @ <时间>\" --why=<理由>" >&2; exit 1; }
  case "$ATO" in
    真机呼吸) echo "✗ 拒绝：正向 amend（→真机呼吸）不允许。改向真机呼吸的唯一路径是新开一场 LIVE（新 token），由四幕截图＋回执重新生证据。结论格不进 amend 管辖。" >&2; exit 1 ;;
    演示分支) ;;
    *) echo "✗ --to 只收「演示分支」（负向）" >&2; exit 1 ;;
  esac
  [ -n "$AVOID" ] || { echo "✗ 缺 --void：每条 amend 必须写明它作废哪条签字行（comment id＋时间），否则卡侧锚不上" >&2; exit 1; }
  [ -n "$AWHY" ]  || { echo "✗ 缺 --why：更正必须带理由" >&2; exit 1; }
  ABR="${EVID}/t9-sess-${ATOK}-branch.txt"
  AAM="${EVID}/t9-sess-${ATOK}-branch.amend"
  [ -f "$ABR" ] || { echo "✗ 没有 ${ABR}：先有一场 LIVE 的分支声明，才谈得上更正" >&2; exit 1; }
  FIRST="$(grep -m1 '^分支：' "$ABR" | cut -d： -f2)"
  resolve_branch_chain "$AAM" || exit 1
  ACUR="${CHAIN_EFF:-$FIRST}"     # 与 check 同一入口；首值只在无链时才算当前值
  if [ "$ACUR" = "演示分支" ]; then
    echo "✗ 拒绝追加：共享解析出的生效值已是「演示分支」，链封顶一条。未写入任何记录。${CHAIN_LINE:+（最新记录：${CHAIN_LINE}）}" >&2
    exit 1
  fi
  ASEQ="$(grep -c '^seq=' "$AAM" 2>/dev/null || echo 0)"; ASEQ=$(( ASEQ + 1 ))
  ABODY="seq=${ASEQ} | 原值=${ACUR} | 新值=${ATO} | 时间=$(date '+%Y-%m-%d %H:%M:%S') | 作废=${AVOID} | 理由=${AWHY}"
  AH="$(printf '%s' "$ABODY" | shasum -a 256 | cut -d' ' -f1)"
  printf '%s | sha256=%s\n' "$ABODY" "$AH" >> "$AAM"
  echo "共享解析生效值：${ACUR}（amend 与 check 同一入口）"
  echo "已追加更正：${AAM}"
  echo "  记录：${ABODY} | sha256=${AH}"
  echo "  amend 文件 sha256：$(shasum -a 256 "$AAM" | cut -d' ' -f1)"
  echo "  branch.txt 未动，sha256：$(shasum -a 256 "$ABR" | cut -d' ' -f1)"
  echo "  ⚠ 卡侧须追加一行重钉：amend sha256＋token，并引 comment id —— 脚本改值不自动改卡"
  exit 0
fi

# 0) 只扫不选：回填绑的是现场回显的 path＋sha256，目录扫描只做异常检测
#    macOS 自带 bash 3.2，无 mapfile，用逐行计数保证可移植
if [ "${1:-}" = "check" ]; then
  mkdir -p "$EVID"
  LIST="$(grep -l '^标记：LIVE' "$EVID"/t9-receipt-*.txt 2>/dev/null || true)"
  N=0
  if [ -n "$LIST" ]; then N="$(printf '%s\n' "$LIST" | wc -l | tr -d ' ')"; fi
  echo "证据目录：${EVID}"
  echo "LIVE 回执数：${N}   总回执数：$(ls -1 "$EVID"/t9-receipt-*.txt 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$N" -ne 1 ]; then
    echo "✗ fail-closed：LIVE 回执应恰好一份，实有 ${N} 份。不选、不改，先人工查清。" >&2
    exit 1
  fi
  R="$(printf '%s\n' "$LIST" | head -1)"
  S="$(grep -m1 '^session：' "$R" | cut -d： -f2)"
  echo "唯一 LIVE 回执：${R}"
  echo "session：${S}"
  echo "回执 sha256：$(shasum -a 256 "$R" | cut -d' ' -f1)"
  echo "回执校验 ：$(cd "$EVID" && shasum -a 256 -c "$(basename "$R").sha256" 2>&1)"

  # 证二：四幕截图必须恰好 4 份、非空、互异，且文件名带同一 session
  SHOTS="$(ls -1 "$EVID"/t9-sess-"${S}"-*.png 2>/dev/null || true)"
  SN=0; if [ -n "$SHOTS" ]; then SN="$(printf '%s\n' "$SHOTS" | wc -l | tr -d ' ')"; fi
  echo "四幕截图（t9-sess-${S}-*.png）：${SN} 份"
  BAD=0; HS=""
  if [ -n "$SHOTS" ]; then
    while IFS= read -r f; do
      [ -s "$f" ] || { echo "  ✗ 空文件：$(basename "$f")" >&2; BAD=1; }
      H="$(shasum -a 256 "$f" | cut -d' ' -f1)"
      printf '%s\n' "$H" >> "${EVID}/.hs.$$"
      # 逐份打印：卡上那四个哈希要有机器对家，否则又是一条只能自述的字段
      echo "  $(basename "$f")  ${H}"
    done <<EOF
$SHOTS
EOF
    HS="$(sort -u "${EVID}/.hs.$$" | wc -l | tr -d ' ')"
    rm -f "${EVID}/.hs.$$"
  fi
  echo "  非空失败：${BAD}   互异哈希数：${HS}"
  if [ "$SN" -ne 4 ] || [ "$BAD" -ne 0 ] || [ "$HS" -ne 4 ]; then
    echo "✗ fail-closed：四幕截图不合格（份数=${SN}／非空失败=${BAD}／互异=${HS}，要求 4/0/4）。" >&2
    echo "  她若敲错 token，从回执里取真值改名即可，会话不废。" >&2
    exit 1
  fi

  # 证三：设备与系统版本由服务端从 UA 抓，落成同名带 token 的文件，不靠人抄
  UALOG="${EVID}/raw/t9-sess-${S}-ua.log"   # raw scratch：非证据，只作 dev.txt 的派生来源
  DEV="${EVID}/t9-sess-${S}-dev.txt"
  if [ ! -s "$UALOG" ]; then
    echo "✗ fail-closed：没有 UA 记录（${UALOG}）：手机没打到这台服务，或不是用 t9-live.sh 起的服务。" >&2
    exit 1
  fi
  UA="$(grep -v '^t9-selfcheck' "$UALOG" | cut -f1 | grep -m1 -E 'iPhone OS|Android|Macintosh|Mac OS X' || true)"
  if [ -z "$UA" ]; then
    echo "✗ fail-closed：UA 记录里没有可识别的手机条目。原样：$(cut -f1 "$UALOG" | head -3 | tr '\n' ' ')" >&2
    exit 1
  fi
  PLAT="未识别"
  case "$UA" in
    *"iPhone OS "*)
      V="${UA#*iPhone OS }"; V="${V%% *}"; PLAT="iOS ${V//_/.} / iPhone" ;;
    *"iPad"*"OS "*)
      V="${UA#*OS }"; V="${V%% *}"; PLAT="iPadOS ${V//_/.} / iPad" ;;
    *"Android "*)
      V="${UA#*Android }"; V="${V%%;*}"; PLAT="Android ${V} " ;;
  esac
  # 分支声明：脚本不推断，只记录人声明的值；未声明不等于通过
  BRANCH="未声明"
  if [ "$#" -gt 1 ]; then
    shift
    for a in "$@"; do
      case "$a" in
        --branch=*) BRANCH="${a#--branch=}" ;;
      esac
    done
  fi
  case "$BRANCH" in
    真机呼吸|演示分支|未声明) ;;
    *) echo "✗ --branch 只收「真机呼吸」或「演示分支」，收到：${BRANCH}（退出码 1：非法值，卡字段无状态）" >&2; exit 1 ;;
  esac

  # dev.txt 只写设备事实，不含分支；首次生成后只读——重跑不再改写，签字要钉它的哈希
  if [ -f "$DEV" ]; then
    if ! grep -qx "ua：${UA}" "$DEV"; then
      echo "✗ fail-closed：设备证据已存在且 UA 不同（$(grep -m1 '^平台：' "$DEV" | cut -d： -f2)），不覆盖，先查清是不是换了设备。" >&2
      exit 1
    fi
    echo "设备证据：${DEV}"
  else
    printf '标记：LIVE\nsession：%s\nua：%s\n平台：%s\n来源：raw/t9-sess-%s-ua.log（raw scratch，非证据；本文件自含结论）\n' "$S" "$UA" "$PLAT" "$S" > "$DEV"
    echo "设备证据：${DEV}"
  fi
  echo "  平台：$(grep -m1 '^平台：' "$DEV" | cut -d： -f2)"
  echo "  ua 原始日志：${UALOG}（raw scratch，非证据；结论已自含在设备文件）"
  echo "  sha256：$(shasum -a 256 "$DEV" | cut -d' ' -f1)"

  BRFILE="${EVID}/t9-sess-${S}-branch.txt"
  AM="${EVID}/t9-sess-${S}-branch.amend"

  # 先读更正链——它可能已经把 branch.txt 的首值改判，冲突检查必须看在生效值上
  # 生效分支＝最后一条「自身校验通过且作废指针可解析」的记录；最新那条若坏，
  # fail-closed 停机，不回退到上一条 —— 回退就是从多条里挑顺眼的。
  EFF_AM=""; ALINE=""
  resolve_branch_chain "$AM" || exit 1
  EFF_AM="$CHAIN_EFF"; ALINE="$CHAIN_LINE"

  if [ "$BRANCH" != "未声明" ]; then
    if [ -f "$BRFILE" ]; then
      EXIST="$(grep -m1 '^分支：' "$BRFILE" | cut -d： -f2)"
      if [ "$EXIST" != "$BRANCH" ] && [ "${EFF_AM}" != "$BRANCH" ]; then
        echo "✗ fail-closed：分支首值「${EXIST}」、生效值「${EFF_AM:-${EXIST}}」，本次给的是「${BRANCH}」。冲突不覆盖，先查清。" >&2
        exit 1
      fi
      echo "分支声明：${BRFILE}"
    else
      printf '标记：LIVE\nsession：%s\n分支：%s\n声明时间：%s\n' "$S" "$BRANCH" "$(date '+%Y-%m-%d %H:%M:%S')" > "$BRFILE"
      echo "分支声明：${BRFILE}"
    fi
    echo "  首值：${BRANCH}"
    echo "  声明时间：$(grep -m1 '^声明时间：' "$BRFILE" | cut -d： -f2)"
    echo "  sha256：$(shasum -a 256 "$BRFILE" | cut -d' ' -f1)"
  else
    echo "分支声明：未声明（未声明不等于通过）"
  fi

  EFF="${EFF_AM:-${BRANCH}}"
  if [ -n "${EFF_AM}" ]; then
    echo "更正链：${AM}"
    echo "  amend sha256：$(shasum -a 256 "$AM" | cut -d' ' -f1)"
    echo "  最新记录：${ALINE}"
    echo "  生效分支：${EFF}（branch.txt 首值「$(grep -m1 '^分支：' "$BRFILE" 2>/dev/null | cut -d： -f2)」保留可追）"
  fi
  if [ "$BRANCH" != "未声明" ] && [ "$BRANCH" != "$EFF" ]; then
    echo "✗ fail-closed：本次 --branch=${BRANCH} 与生效分支「${EFF}」不一致（更正链已改判，勿按旧值报）。" >&2
    exit 1
  fi

  echo "────────────────────────────────────────────"
  echo "签字行素材（全部取自机器值与只读文件，勿手拼）："
  echo "  时间      $(grep -m1 '^ T9 现场 · ' "$R" | sed 's/^ T9 现场 · //')  （回执首行，重跑不变）"
  echo "  token     ${S}"
  echo "  回执sha   $(shasum -a 256 "$R" | cut -d' ' -f1)"
  echo "  截图sha   见上 4 行（t9-sess-${S}-01..04.png）"
  echo "  设备sha   $(shasum -a 256 "$DEV" | cut -d' ' -f1)   $(grep -m1 '^平台：' "$DEV" | cut -d： -f2)"
  if [ -f "$BRFILE" ]; then
    echo "  branchsha $(shasum -a 256 "$BRFILE" | cut -d' ' -f1)   （首次写入，此后只读）"
  fi
  echo "  结论格    归人签——本脚本不产生这个值"
  echo "────────────────────────────────────────────"
  echo "机器结论：通路＋同一性通过（三证同 token ${S}）"
  echo "含量判定：不由脚本给。回执能证明用哪张证、哪台设备、是这一场、没被掉包；"
  echo "          证明不了呼吸是否驱动了合唱 —— 那一步归人签。"
  echo "          AC7 卡字段三态：未签 → 验过 / 未验（演示分支）"
  echo "          本输出只反映机器当下视角；卡的字段以人签为准，不一致时以卡为准。"
  case "$EFF" in
    真机呼吸) echo "退出码：0   卡字段：未签（候选验过——人签落回显才翻，机器翻不动）" ; exit 0 ;;
    演示分支) echo "退出码：2   卡字段：未验（演示分支）——否定结论，机器可判" ; exit 2 ;;
    *)        echo "退出码：3   卡字段：未签（fail-closed：分支未声明）" ; exit 3 ;;
  esac
fi

# 1) 探 IP：优先 en0，退到任何非回环 IPv4
IP="$(ipconfig getifaddr en0 2>/dev/null || true)"
[ -n "$IP" ] || IP="$(ifconfig | awk '/inet / && $2!~/^127\./{print $2; exit}')"
[ -n "$IP" ] || { echo "✗ 探不到局域网 IP：先连 Wi-Fi（不用有线口）" >&2; exit 1; }

# 2) 找现证：CERT/KEY 显式给优先，否则找 t9-preflight 里的 breath.cer
if [ -z "${CERT:-}" ]; then
  CAND="$(ls -t "$HOME"/.hermes/kanban/workspaces/*/t9-preflight/breath.cer 2>/dev/null | head -1 || true)"
  if [ -n "$CAND" ] && [ -f "${CAND%.cer}.key" ]; then
    CERT="$CAND"; KEY="${CAND%.cer}.key"
  fi
fi

usable() {  # 证书存在 + 未过期 + SAN 含当前 IP
  [ -f "${1:-}" ] && [ -f "${2:-}" ] || return 1
  openssl x509 -in "$1" -noout -checkend 0 >/dev/null 2>&1 || return 1
  openssl x509 -in "$1" -noout -text | grep -q "IP Address:${IP}" || return 1
}

# 「为何走这条路」必须落盘：当场 en0 与现证 SAN 的具体值+比对结果。
# 只写「B 现签」不写原因，日后翻卡只剩模式没有解释；这行是判定依据，不是旁白。
OLD_SAN="（无现证）"; OLD_MATCH="无现证可比"; OLD_VALID="—"
if [ -f "${CERT:-}" ]; then
  OLD_SAN="$(openssl x509 -in "$CERT" -noout -text 2>/dev/null | grep -o 'IP Address:[0-9.]*' | cut -d: -f2 | paste -sd, -)"
  [ -n "$OLD_SAN" ] || OLD_SAN="（现证无 IP SAN）"
  if openssl x509 -in "$CERT" -noout -checkend 0 >/dev/null 2>&1; then OLD_VALID="未过期"; else OLD_VALID="已过期"; fi
  if openssl x509 -in "$CERT" -noout -text 2>/dev/null | grep -q "IP Address:${IP}"; then
    OLD_MATCH="SAN 含 ${IP}：匹配"
  else
    OLD_MATCH="SAN 不含 ${IP}：不匹配"
  fi
fi
DECISION="当场 en0=${IP}／现证 SAN=${OLD_SAN:-（无）}／比对结果=${OLD_MATCH}／有效期=${OLD_VALID}／FORCE_NEW=${FORCE_NEW:-未设}"

if [ -z "${FORCE_NEW:-}" ] && usable "${CERT:-}" "${KEY:-}"; then
  MODE="A 现证"
else
  MODE="B 现签"
  OUT="${TMPDIR:-/tmp}/t9-live.$$"; mkdir -p "$OUT"
  # SAN 必须带 IP，只写 CN 无效：iOS 对 SAN 缺失的证书连"继续访问"都不给
  openssl req -x509 -newkey rsa:2048 -nodes -days "$DAYS" \
    -keyout "$OUT/key.pem" -out "$OUT/cert.pem" \
    -subj "/CN=t9-live" \
    -addext "subjectAltName=IP:${IP},IP:127.0.0.1,DNS:localhost" 2>/dev/null
  CERT="$OUT/cert.pem"; KEY="$OUT/key.pem"
fi

# 3) 自检：SAN 里确有这台机器的 IP，否则到手机上才发现
openssl x509 -in "$CERT" -noout -text | grep -q "IP Address:${IP}" \
  || { echo "✗ 证书 SAN 里没有 ${IP}，iOS 会直接拒。中止。" >&2; exit 1; }

SHA="$(openssl x509 -in "$CERT" -noout -fingerprint -sha256 | cut -d= -f2)"

# session token：同一串必须出现在回执首行与四幕截图文件名里，否则通路与结论可以被拆开配
SESSION="${SESSION:-$(date '+%Y%m%dT%H%M%S')-$(openssl rand -hex 3)}"
MARK="LIVE"
[ -n "${REHEARSAL:-}" ] && MARK="REHEARSAL"
# 预演/合成的产物一律进 synthetic/ 子目录：顶层在真现场之前只可能是真证据，
# 不靠人按文件名挑对。check 的 LIVE 计数只看顶层，合成件天然出局。
[ "$MARK" = "REHEARSAL" ] && EVID="${EVID}/synthetic"

# 警告话术分模式，条件摆明面：A 的前提是这台手机装过该 CA，没装照样会弹
if [ "$MODE" = "B 现签" ]; then
  WARN="点『显示详细信息』→『访问此网站』，这次放过即可"
else
  WARN="说明这台手机没装过该 CA：装 ca.cer 并信任，或 Ctrl+C 后 FORCE_NEW=1 重来手工放行一次"
fi


# 4) 回执：banner、指纹、session 写进同一份落盘文件，现场自证走哪条
#
# 聊天记录里可能同时躺着 A/B 两条指纹；回执由脚本自己生成，卡片只许从这份文件抄，
# 指纹、模式、banner、自检结果同源同文件，抄错的可能性从纪律问题变成物理问题。
mkdir -p "$EVID"
RECEIPT="$EVID/t9-receipt-${SESSION}.txt"
: > "$RECEIPT"

say() { echo "$@" | tee -a "$RECEIPT"; }

say "标记：${MARK}"
say "session：${SESSION}"
say "────────────────────────────────────────────"
say " T9 现场 · $(date '+%Y-%m-%d %H:%M:%S')"
say " 证书     ：${MODE}  →  ${CERT}"
say " 指纹     ：${SHA}"
say " 到期     ：$(openssl x509 -in "$CERT" -noout -enddate | cut -d= -f2)  （GMT，+8 = CST）"
say " 电脑 IP  ：${IP}"
say " 判定依据：${DECISION}"
say " 端口     ：${PORT}"
say ""
say " 手机（同一 Wi-Fi，关掉 VPN/代理）打开："
say "   https://${IP}:${PORT}"
say " Safari 若报『此连接非私人连接』→ ${WARN}"
say ""
say " 四幕截图文件名必须带 session，否则验收时会被配错："
say "   存到 ${EVID}/  →  t9-sess-${SESSION}-01.png … -04.png"
say " 设备与系统版本由服务端自动抓 UA，不用手抄；走完 Ctrl+C，再跑 ./scripts/t9-live.sh check"
say " 收尾务必用 Ctrl+C（外部 kill 不会落收尾清单）；四幕走完前不要关终端。"
say "────────────────────────────────────────────"

# 5) 起服务（后台），本机先自检，再把结果写进同一份回执
#    UA 记录让「设备型号＋系统版本」这条证据也带 token，由服务端自己抓，不靠人抄
RAW="${EVID}/raw"; mkdir -p "$RAW"
UALOG="${RAW}/t9-sess-${SESSION}-ua.log"   # raw scratch：非证据，结论已自含在 dev.txt
: > "$UALOG"
T9_UA_FILE="$UALOG" python3 "$ROOT/scripts/serve-https.py" "$ROOT" "$CERT" "$KEY" "$PORT" &
SRV=$!

# 收尾清单：把「有没有残留监听」变成落盘证据，而不是一句「我看过了」
PORTS_END="${EVID}/t9-sess-${SESSION}-ports-end.txt"
snapshot() {  # $1=文件 $2=阶段
  {
    echo "标记：${MARK}"
    echo "session：${SESSION}"
    echo "阶段：$2"
    echo "时间：$(date '+%Y-%m-%d %H:%M:%S')"
    echo "命令：lsof -nP -iTCP -sTCP:LISTEN"
    echo "--- 本端口 ${PORT} ---"
    lsof -nP -iTCP:"${PORT}" -sTCP:LISTEN 2>/dev/null || echo "（${PORT} 无监听）"
    echo "--- 全量监听 ---"
    lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null || echo "（无）"
  } > "$1"
}

DONE=0
cleanup() {
  [ "$DONE" = "1" ] && return 0
  DONE=1
  kill "$SRV" 2>/dev/null || true
  sleep 0.6
  lsof -nP -iTCP:"${PORT}" -sTCP:LISTEN >/dev/null 2>&1 && { kill -9 "$SRV" 2>/dev/null || true; sleep 0.4; }
  snapshot "$PORTS_END" "停服务后"
  echo " 收尾清单：${PORTS_END}  sha256 $(shasum -a 256 "$PORTS_END" | cut -d' ' -f1)"
}
trap 'cleanup; exit 0' INT TERM
trap cleanup EXIT

CODE="000"; TLS="-"
for _ in $(seq 1 30); do
  sleep 0.5
  R="$(curl -sk -A t9-selfcheck -o /dev/null -w '%{http_code} %{ssl_verify_result}' \
        "https://${IP}:${PORT}/index.html" 2>/dev/null || true)"
  [ -n "$R" ] || R="000 -"
  CODE="${R%% *}"; TLS="${R##* }"
  if [ "$CODE" = "200" ]; then break; fi
done

say " 自检     ：https://${IP}:${PORT}/index.html → HTTP ${CODE}  tls_verify=${TLS}"
say " 回执     ：${RECEIPT}"
say "────────────────────────────────────────────"

# 哈希不写进自己那份回执（写进去就自指），落同名 .sha256，事后 shasum -c 可验
printf '%s  %s\n' "$(shasum -a 256 "$RECEIPT" | cut -d' ' -f1)" "$(basename "$RECEIPT")" \
  > "${RECEIPT}.sha256"
echo " 回执哈希 ：$(cut -d' ' -f1 "${RECEIPT}.sha256")  （校验：cd ${EVID} && shasum -a 256 -c $(basename "${RECEIPT}.sha256")）"
echo "────────────────────────────────────────────"
echo " 回证（照抄进卡，别的别抄）："
echo "   标记    ${MARK}"
echo "   session ${SESSION}"
echo "   receipt ${RECEIPT}"
echo "   sha256  $(cut -d' ' -f1 "${RECEIPT}.sha256")"
echo "   截图    t9-sess-${SESSION}-01.png … -04.png"
echo "────────────────────────────────────────────"

if [ "$CODE" != "200" ]; then
  echo "✗ 本机自检没过（HTTP ${CODE}）：先查端口占用，再怀疑 TLS。服务已停。" >&2
  exit 1
fi

# 自检通过才拍起服务快照：太早拍，进程还没 bind，记下来的是「无监听」，白记
snapshot "${EVID}/t9-sess-${SESSION}-ports-start.txt" "起服务后（自检 200）"

wait $SRV

