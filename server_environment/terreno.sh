#!/bin/sh
# =============================================================================
#  terreno.sh — 「いま自分はどんな環境 (terreno) に立っているのか?」
#
#  ログイン中のサーバー/環境を読み取り専用で調査する。
#  次の問いに、根拠と確信度を添えて答える:
#
#    誰として ............ ユーザー、グループ、sudo、ケーパビリティ、ユーザー名前空間、
#                          seccomp、LSM (SELinux/AppArmor)、デーモンのソケット
#    どこに .............. ホスト名、インターフェース/IP、送信経路、DNS、SSH
#    このマシンは何か .... レイヤー構成
#                            ハードウェア -> ハイパーバイザー -> カーネル -> コンテナ -> ディストリビューション
#                          コンテナ/WSL/VM 配下の場合はホストの「実 OS」も推定する
#    何が使えるか ........ 実効 CPU/RAM (cgroups)、GPU、ディスク、マウント
#    何が動いているか .... Docker/Podman/k8s、systemd、libc、言語ランタイム
#
#  設計方針
#    1. 純粋な POSIX sh: dash、bash、ksh/mksh、BusyBox ash (Alpine)、sh モードの zsh。
#    2. 読み取り専用: インストールも変更もしない。書き込むのは -o の出力ファイルのみ。
#    3. 既定はオフライン: --public-ip なしではネットワーク接続を一切行わない。
#    4. 秘密情報を漏らさない: 環境変数の値、トークン、プロキシのパスワードは出力しない。
#    5. 判定より根拠が先: すべての結論に、根拠となるシグナルとその重みを添える。
#    6. グレースフルデグラデーション: ip/ss/lscpu/lsblk がなければ /proc と /sys を直接読む。
#
#  必要なもの: sh + awk sed grep tr cut sort head tail wc uname id (BusyBox で足りる)
#  使い方:     sh terreno.sh --help
# =============================================================================

VERSION=1.1.0-ja

# --- 環境を正規化する前の元の値 ---------------------------------------------
ORIG_LANG=${LANG:-}
ORIG_LC_ALL=${LC_ALL:-}
ORIG_PATH=${PATH:-}

# ツールの出力を C ロケール (英語) に固定: ja_JP/pt_BR の環境でも解析が安定する。
LC_ALL=C
export LC_ALL
unset LANGUAGE
# 診断ツールは sbin にあるが、一般ユーザーの PATH には含まれていない。
PATH="${PATH:-/usr/bin:/bin}:/usr/local/sbin:/usr/sbin:/sbin"
SYSTEMD_PAGER='cat'
SYSTEMD_COLORS=0
PAGER='cat'
export PATH SYSTEMD_PAGER SYSTEMD_COLORS PAGER

NL='
'
TAB=$(printf '\t')

# =============================================================================
# オプション
# =============================================================================
FORMAT=text
FORMAT_SET=0
OUTFILE=''
SUMMARY_ONLY=0
FULL=0
WANT_NET=0
WANT_SUDO=1
COLOR_MODE=auto
TMO=5

die() { printf 'terreno.sh: %s\n' "$*" >&2; exit 2; }

usage() {
  cat <<'EOF'
terreno.sh — ログイン中のサーバーを読み取り専用で調査する

使い方
  sh terreno.sh [オプション]

オプション
  -f, --format FMT   text (既定) | md | json
  -o, --output FILE  レポートを FILE に書き込む (拡張子 .md/.json で形式を決定)
  -s, --summary      判定と所見のみ表示
      --full         長いリスト (マウント、ソケット、サービス) を省略しない
      --public-ip    ネットワーク利用を許可: HTTPS で外部から見た送信元 IP を取得
                     (ipify、ifconfig.me、icanhazip)。既定では無効。
      --no-sudo      'sudo -n -l' を実行しない (認証ログへの記録を避ける)
      --no-color     色なし (環境変数 NO_COLOR でも無効化できる)
      --color        色を強制する
      --timeout N    外部コマンド 1 つあたりの制限時間 (秒、既定: 5)
  -V, --version      バージョン
  -h, --help         このヘルプ

保証
  - システムには何も書き込まない (-o の FILE を除く)。何もインストールしない。
  - --public-ip なしではネットワーク接続を開かない。
  - 秘密情報を出力しない: 任意の環境変数の値とトークンは省略し、
    プロキシ URL 内の認証情報はマスクする。

例
  sh terreno.sh                                 ターミナルに完全なレポート
  sh terreno.sh -s                              判定のみ
  sh terreno.sh -o server.md                    Markdown でレポートを出力
  sh terreno.sh -f json > facts.json            自動化向けのファクト (JSON)
  ssh user@host 'sh -s' < terreno.sh            コピーせずにリモートで実行
  ssh user@host 'sh -s -- -s' < terreno.sh      同上、オプション付き

終了コード
  0 成功、2 使用法の誤りまたは書き込み失敗
EOF
}

while [ $# -gt 0 ]; do
  case $1 in
    -h|--help) usage; exit 0 ;;
    -V|--version) printf 'terreno.sh %s\n' "$VERSION"; exit 0 ;;
    -f|--format) [ $# -ge 2 ] || die "$1 に値が指定されていない"; FORMAT=$2; FORMAT_SET=1; shift ;;
    --format=*) FORMAT=${1#*=}; FORMAT_SET=1 ;;
    -o|--output) [ $# -ge 2 ] || die "$1 に値が指定されていない"; OUTFILE=$2; shift ;;
    --output=*) OUTFILE=${1#*=} ;;
    -s|--summary) SUMMARY_ONLY=1 ;;
    --full) FULL=1 ;;
    --public-ip) WANT_NET=1 ;;
    --no-sudo) WANT_SUDO=0 ;;
    --no-color) COLOR_MODE=never ;;
    --color) COLOR_MODE=always ;;
    --timeout) [ $# -ge 2 ] || die "$1 に値が指定されていない"; TMO=$2; shift ;;
    --timeout=*) TMO=${1#*=} ;;
    *) die "不明なオプション: $1 (--help を参照)" ;;
  esac
  shift
done

case $FORMAT in text|md|json) ;; *) die "無効な形式: $FORMAT (text、md、json のいずれか)" ;; esac
case $TMO in ''|*[!0-9]*|0) die "--timeout には正の整数を指定すること" ;; esac
if [ -n "$OUTFILE" ] && [ "$FORMAT_SET" = 0 ]; then
  case $OUTFILE in *.md|*.markdown) FORMAT=md ;; *.json) FORMAT=json ;; esac
fi

USE_COLOR=0
if [ "$FORMAT" = text ]; then
  case $COLOR_MODE in
    always) USE_COLOR=1 ;;
    auto) if [ -z "${NO_COLOR:-}" ] && [ -z "$OUTFILE" ] && [ -t 1 ]; then USE_COLOR=1; fi ;;
  esac
fi
if [ "$USE_COLOR" = 1 ]; then
  ESC=$(printf '\033')
  C_B="${ESC}[1m" C_D="${ESC}[2m" C_R="${ESC}[31m" C_Y="${ESC}[33m" C_C="${ESC}[36m" C_0="${ESC}[0m"
else
  C_B='' C_D='' C_R='' C_Y='' C_C='' C_0=''
fi
PROGRESS=0
[ -t 2 ] && PROGRESS=1

# timeout(1) は coreutils、BusyBox (旧版は "-t N" 形式)、FreeBSD にある。
# macOS では gtimeout (Homebrew) のみ。どれもなければ tmo_sh が代わりを務める。
TIMEOUT_MODE='sh'
TIMEOUT_BIN=''
for _t in timeout gtimeout; do
  command -v "$_t" >/dev/null 2>&1 || continue
  if "$_t" 3 true </dev/null >/dev/null 2>&1; then TIMEOUT_MODE=std; TIMEOUT_BIN=$_t; break
  elif "$_t" -t 3 true </dev/null >/dev/null 2>&1; then TIMEOUT_MODE=busybox_antigo; TIMEOUT_BIN=$_t; break
  fi
done

# =============================================================================
# ユーティリティ
# =============================================================================
have()   { command -v "$1" >/dev/null 2>&1; }
isnum()  { case $1 in ''|*[!0-9]*) return 1 ;; esac; return 0; }
lower()  { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
num_lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !((a + 0) < (b + 0)) }'; }

# 外部コマンドを時間制限付き・stdin を閉じた状態で実行する。stdin を閉じるのは
# "ssh host 'sh -s' < terreno.sh" 形式では必須: そこでは stdin がスクリプト本体だから。
tmo() {
  case $TIMEOUT_MODE in
    std) "$TIMEOUT_BIN" "$TMO" "$@" </dev/null ;;
    busybox_antigo) "$TIMEOUT_BIN" -t "$TMO" "$@" </dev/null ;;
    *) tmo_sh "$@" ;;
  esac
}

# 純粋な sh による timeout (macOS、一部の BSD): コマンドをバックグラウンドで実行し、
# 監視役が TMO 秒後に終了させる。注意点は 3 つ:
#  1. 監視役は /dev/null に書き込む。コマンド置換のパイプを掴んだままにしないため。
#  2. 期限切れ時はコマンドのプロセスツリー全体を (子孫から先に) kill する。孤児になった
#     子プロセス (例: ラッパー内の "sleep") がパイプを開いたままにすると全体が止まる
#     — GNU timeout はプロセスグループごと kill することでこれを回避している。
#  3. 不要になった監視役は自分の sleep も kill し、プロセスを残さない。
kill_tree() {
  # shellcheck disable=SC2046  # PID のリスト: 単語分割は意図的
  kill $(ps -A -o pid= -o ppid= 2>/dev/null | awk -v root="$1" '
    { par[$1] = $2 }
    END { n = 1; q[1] = root
          for (i = 1; i <= n; i++) for (p in par) if (par[p] == q[i]) q[++n] = p
          for (i = n; i >= 1; i--) printf "%s ", q[i] }') "$1" 2>/dev/null
}
tmo_sh() {
  "$@" </dev/null &
  _tp=$!
  (
    trap 'kill "$_ts" 2>/dev/null; exit 0' TERM
    sleep "$TMO" &
    _ts=$!
    wait "$_ts"
    kill_tree "$_tp"
  ) >/dev/null 2>&1 &
  _tw=$!
  wait "$_tp"
  _trc=$?
  kill "$_tw" 2>/dev/null
  wait "$_tw" 2>/dev/null
  return "$_trc"
}

# BSD/macOS の sysctl: 値を 1 つ取得し、エラーは画面に出さない
sc() { sysctl -n "$1" 2>/dev/null; }

# ファイルの先頭行。存在しない/読めない場合は空 (/proc や /sys での EPERM/EIO も含む。
# そこでは -r が「読める」と答えても読み取り自体が失敗しうる)。
# 組み込みの "read" ではなく head(1) を使う: dash、BusyBox、mksh は 1 バイトずつ読み、
# /proc/sys のハンドラはオフセット != 0 で EOF を返す — cap_last_cap の "40" が
# "4" になってしまう。ブロック単位で読む bash だけがこの不具合を免れる。
rd() { if [ -r "$1" ]; then head -n 1 "$1" 2>/dev/null; fi; }
# NUL 終端の内容 (device-tree、attr/current)。
rdz() { if [ -r "$1" ]; then tr -d '\000' 2>/dev/null <"$1"; fi; }

# hb 値 [乗数] -> 1024 進の可読サイズ (数値でなければ空)
hb() {
  awk -v v="$1" -v m="${2:-1}" 'BEGIN {
    if (v !~ /^[0-9]+$/) exit
    v = v * m; split("B KiB MiB GiB TiB PiB EiB", u, " "); i = 1
    while (v >= 1024 && i < 7) { v /= 1024; i++ }
    if (i == 1) printf "%d %s", v, u[i]; else printf "%.1f %s", v, u[i]
  }'
}

fmt_dur() {
  isnum "$1" || return 0
  printf '%dd %02dh %02dm' $(( $1 / 86400 )) $(( $1 % 86400 / 3600 )) $(( $1 % 3600 / 60 ))
}

hasf() { case $CPU_FLAGS in *" $1 "*) return 0 ;; esac; return 1; }

lscpu_get() { printf '%s\n' "$LSCPU" | sed -n "s/^$1:[[:space:]]*//p" | head -n1; }

# 名前が機密を示す引数の値をマスクする ("--password=x"、"-Dtoken=x"、"--api-key x")。
# コンテナの PID 1 はアプリ本体であることが多く、コマンドラインに秘密情報を含みうる。
redact() {
  printf '%s\n' "$1" | awk '{
    for (i = 1; i <= NF; i++) {
      t = tolower($i)
      if (hide) { $i = "***"; hide = 0; continue }
      if (t ~ /(pass|secret|token|api[_-]?key|auth|credential)[a-z0-9_.-]*[=:]/) {
        p = index($i, "="); if (p == 0) p = index($i, ":"); $i = substr($i, 1, p) "***"
      } else if (t ~ /^--?[a-z0-9_.-]*(pass|password|secret|token|api[_-]?key|credential)$/) hide = 1
    }
    print }'
}

step()     { if [ "$PROGRESS" = 1 ]; then printf '\r\033[K terreno.sh > %s...' "$1" >&2; fi; }
step_end() { if [ "$PROGRESS" = 1 ]; then printf '\r\033[K' >&2; fi; }

# BSD/macOS の "mount" 出力 -> /proc/self/mountinfo 形式。これにより MOUNTINFO を読む
# 既存のコード (ルート、noexec、マウント一覧、ネットワーク FS) がそのまま使える。
#   FreeBSD/macOS:   SRC on MP (TYPE, opt1, opt2)
#   OpenBSD/NetBSD:  SRC on MP type TYPE (opt1, opt2)
mount_to_mountinfo() {
  mount 2>/dev/null | awk '
    function esc(s,  i, c, o) { o = ""; for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); o = o (c == " " ? "\\040" : c) } return o }
    {
      i = index($0, " on "); if (!i) next
      src = substr($0, 1, i - 1); rest = substr($0, i + 4); type = ""; opts = ""
      if (match(rest, / type [^ ]+ \(.*\)$/)) {
        mp = substr(rest, 1, RSTART - 1); t = substr(rest, RSTART + 6)
        sp = index(t, " "); type = substr(t, 1, sp - 1); opts = substr(t, sp + 2); sub(/\)$/, "", opts)
      } else if (match(rest, / \([^()]*\)$/)) {
        mp = substr(rest, 1, RSTART - 1); opts = substr(rest, RSTART + 2, RLENGTH - 3)
        c = index(opts, ","); if (c) { type = substr(opts, 1, c - 1); opts = substr(opts, c + 1) } else { type = opts; opts = "" }
      } else next
      gsub(/, */, ",", opts); sub(/^ +/, "", opts)
      ro = (("," opts ",") ~ /,(read-only|ro|rdonly),/)
      o = esc((ro ? "ro" : "rw") (opts == "" ? "" : "," opts))
      printf "0 0 0:0 / %s %s - %s %s %s\n", esc(mp), o, type, esc(src), o
    }'
}

# macOS/BSD の CPU フラグを Linux の名前に正規化し、hasf と x86_level_flags が同じように
# 動くようにする (例: SSE4.1 -> sse4_1、LZCNT -> abm、HV -> hypervisor)。
unix_cpu_flags() {
  _raw=''
  case $OS_FAMILY in
    darwin) _raw="$(sc machdep.cpu.features) $(sc machdep.cpu.leaf7_features) $(sc machdep.cpu.extfeatures)" ;;
    bsd)
      if [ -r "$DMESG_BOOT" ]; then
        _raw=$(awk '/Features.*=.*</ { s = $0; sub(/^[^<]*</, "", s); sub(/>.*$/, "", s); printf "%s,", s }
                    /^cpu0: [A-Z0-9]+,[A-Z0-9]/ { s = $0; sub(/^cpu0: /, "", s); printf "%s,", s }' "$DMESG_BOOT")
      fi ;;
  esac
  printf '%s' "$_raw" | tr ',' ' ' | tr '[:upper:]' '[:lower:]' | tr '.' '_' | awk '
    { for (i = 1; i <= NF; i++) { f = $i
        if (f == "lzcnt") f = "abm"; else if (f == "lahf") f = "lahf_lm"; else if (f == "avx1_0") f = "avx"
        else if (f == "aesni") f = "aes"; else if (f == "fma3") f = "fma"; else if (f == "hv" || f == "vmm") f = "hypervisor"
        printf " %s", f } }
    END { printf " " }'
}

# =============================================================================
# 出力関数。プローブは sec/kv/kvo/blk を呼び、描画方法は出力形式が決める。
# すべて BODY に蓄積する (サブシェルなし)。これにより判定 (VEREDITO) を先頭に置ける。
# =============================================================================
BODY=''
MD_TBL=0
J_SEC1=1
J_FLD1=1
LW=31
CAPN=40
FINDINGS=''

out() { BODY="$BODY$1$NL"; }

jesc() {
  case $1 in
    *[\\\"]*|*[![:print:]]*)
      printf '%s' "$1" | tr -d '\000-\010\013-\037' |
        sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e "s/$TAB/\\\\t/g" |
        awk 'NR > 1 { printf "%s", "\\n" } { printf "%s", $0 }' ;;
    *) printf '%s' "$1" ;;
  esac
}

jarr() {
  printf '%s\n' "$1" | tr -d '\000-\010\013-\037' |
    sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e "s/$TAB/\\\\t/g" |
    awk 'BEGIN { printf "[" } NF == 0 { next } { printf "%s\"%s\"", (n++ ? ", " : ""), $0 } END { printf "]" }'
}

jfield() {
  if [ "$J_FLD1" = 1 ]; then J_FLD1=0; BODY="$BODY$NL"; else BODY="$BODY,$NL"; fi
  BODY="$BODY      \"$1\": $2"
}

sec() {  # sec キー "タイトル"
  case $FORMAT in
    text) out ""; out "${C_B}${C_C}== $2 ==${C_0}" ;;
    md) out ""; out "## $2"; out ""; MD_TBL=0 ;;
    json)
      if [ "$J_SEC1" = 1 ]; then J_SEC1=0; BODY="$BODY$NL"; else BODY="$BODY,$NL"; fi
      BODY="$BODY    \"$1\": {"; J_FLD1=1 ;;
  esac
}

endsec() {
  if [ "$FORMAT" = json ]; then
    if [ "$J_FLD1" = 1 ]; then BODY="$BODY}"; else BODY="$BODY$NL    }"; fi
  fi
}

kv() {  # kv キー "ラベル" "値"  (値が空 => 取得不可。JSON では null)
  _e3=$3
  case $_e3 in *"$NL"*) _e3=$(printf '%s' "$_e3" | tr '\n' ' ') ;; esac
  case $FORMAT in
    text)
      [ -n "$_e3" ] || _e3="${C_D}取得不可${C_0}"
      _ew=$LW
      # printf はバイト数で桁揃えする。UTF-8 ラベルは (バイト数 - 表示幅) を補正: 継続バイト
      # (\200-\277) を足し、3/4 バイト文字の先頭バイト (\340-\367 = 全角 2 桁) を引く。
      # 前提: ラベルの 3 バイト文字はすべて全角 (半角カナや "—" 等の曖昧幅文字は使わない)
      case $2 in *[![:print:]]*) _ew=$(( LW + $(printf '%s' "$2" | tr -cd '\200-\277' | wc -c) - $(printf '%s' "$2" | tr -cd '\340-\367' | wc -c) )) ;; esac
      out "$(printf "  %-${_ew}s %s" "$2:" "$_e3")" ;;
    md)
      if [ "$MD_TBL" = 0 ]; then out "| 項目 | 値 |"; out "|---|---|"; MD_TBL=1; fi
      [ -n "$_e3" ] || _e3='取得不可'
      case $_e3 in *'|'*) _e3=$(printf '%s' "$_e3" | sed 's/|/\\|/g') ;; esac
      out "| $2 | $_e3 |" ;;
    json)
      if [ -n "$_e3" ]; then jfield "$1" "\"$(jesc "$_e3")\""; else jfield "$1" null; fi ;;
  esac
}

kvo() { [ -n "$3" ] || return 0; kv "$@"; }  # 値がある場合だけ出力する

blk() {  # blk キー "ラベル" "複数行テキスト"
  if [ -z "$3" ]; then kv "$1" "$2" ""; return 0; fi
  _ecap=$CAPN
  [ "$FULL" = 1 ] && _ecap=0
  case $FORMAT in
    text)
      out "  $2:"
      out "$(printf '%s\n' "$3" | awk -v cap="$_ecap" '
        NF == 0 { next }
        { n++; if (cap == 0 || n <= cap) print "      " $0 }
        END { if (cap > 0 && n > cap) printf "      ... (ほか %d 行。--full で全表示)\n", n - cap }')" ;;
    md)
      out ""; out "**$2**"; out ""; out '```'
      out "$(printf '%s\n' "$3" | awk -v cap="$_ecap" '
        NF == 0 { next }
        { n++; if (cap == 0 || n <= cap) print }
        END { if (cap > 0 && n > cap) printf "... (ほか %d 行。--full で全表示)\n", n - cap }')"
      out '```'; out ""; MD_TBL=0 ;;
    json) jfield "$1" "$(jarr "$3")" ;;
  esac
}

finding() { FINDINGS="$FINDINGS$1$TAB$2$NL"; }   # レベル: ALTO (高)、ATENCAO (注意)、INFO (情報)。コードは JSON 互換のため不変
findings_by_level() { printf '%s' "$FINDINGS" | awk -F "$TAB" -v l="$1" '$1 == l { print $2 }'; }

# =============================================================================
# 基本情報の収集 (複数のセクションで共有するデータ)
# =============================================================================
init_base() {
  OS_KERNEL=$(uname -s 2>/dev/null)
  K_REL=$(uname -r 2>/dev/null)
  K_VER=$(uname -v 2>/dev/null)
  K_MACH=$(uname -m 2>/dev/null)
  HOST_N=$(uname -n 2>/dev/null)
  GEN_TS=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)
  case $OS_KERNEL in
    Linux) OS_FAMILY=linux ;;
    Darwin) OS_FAMILY=darwin ;;
    FreeBSD|OpenBSD|NetBSD|DragonFly) OS_FAMILY=bsd ;;
    MINGW*|MSYS*|CYGWIN*) OS_FAMILY=windows-posix ;;
    SunOS|AIX|HP-UX) OS_FAMILY=unix ;;
    *) OS_FAMILY=outro ;;
  esac
  DMESG_BOOT=${TERRENO_DMESG_BOOT:-/var/run/dmesg.boot}
  SELF=/nonexistent
  if [ "$OS_FAMILY" = linux ]; then
    # /proc から見たこのシェルの PID。/proc が別の PID 名前空間のもの (-m なしの nsenter -p、
    # --mount-proc なしの unshare -p) なら $$ と異なり、そのとき /proc/$$ は「別の」プロセスを指す。
    # 組み込みの "read" はシェル自身の中で動くので、/proc/self は (子ではなく) シェル自身になる。
    # /proc/PID/status は 1 バイトずつの読み取りでも問題ない。
    _pp=''
    if [ -r /proc/self/status ]; then
      while IFS=': 	' read -r _k _v _r; do
        if [ "$_k" = Pid ]; then _pp=$_v; break; fi
      done </proc/self/status
    fi
    isnum "$_pp" || _pp=$$
    SELF=/proc/$_pp
    [ -r "$SELF/status" ] || SELF=/proc/self
  fi
  U_UID=$(id -u 2>/dev/null)
  if [ -z "$U_UID" ] && [ -r "$SELF/status" ]; then
    U_UID=$(awk '/^Uid:/ { print $3; exit }' "$SELF/status")
  fi
  IS_ROOT=0
  [ "$U_UID" = 0 ] && IS_ROOT=1
  PROC_VERSION='' CPUINFO=''
  [ "$OS_FAMILY" = linux ] && PROC_VERSION=$(rd /proc/version)
  [ "$OS_FAMILY" = linux ] && [ -r /proc/cpuinfo ] && CPUINFO=$(cat /proc/cpuinfo 2>/dev/null)
  MOUNTINFO=''
  [ -r "$SELF/mountinfo" ] && MOUNTINFO=$(cat "$SELF/mountinfo" 2>/dev/null)
  CG_SELF=''
  [ -r "$SELF/cgroup" ] && CG_SELF=$(cat "$SELF/cgroup" 2>/dev/null)
  LSCPU=''
  [ "$OS_FAMILY" = linux ] && have lscpu && LSCPU=$(tmo lscpu 2>/dev/null)
  CPU_FLAGS=" $(printf '%s\n' "$CPUINFO" | awk '/^(flags|Features)[ \t]*:/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }') "
  PID1=$(rd /proc/1/comm)
  PID1_CMD=''
  [ -r /proc/1/cmdline ] && PID1_CMD=$(tr '\000' ' ' 2>/dev/null </proc/1/cmdline | cut -c1-160 | sed 's/ *$//')
  PCI_VENDORS=' '
  [ "$OS_FAMILY" = linux ] && for _p in /sys/bus/pci/devices/*; do
    [ -r "$_p/vendor" ] || continue
    PCI_VENDORS="$PCI_VENDORS$(rd "$_p/vendor") "
  done
  # Linux 以外には /proc がない: 同じ変数を mount、ps、sysctl から得る
  if [ "$OS_FAMILY" != linux ]; then
    MOUNTINFO=$(mount_to_mountinfo)
    PID1=$(ps -p 1 -o comm= 2>/dev/null | awk 'NF { print; exit }')
    PID1_CMD=''
    case $OS_FAMILY in darwin|bsd) CPU_FLAGS=$(unix_cpu_flags) ;; esac
  fi
}

# =============================================================================
# 1. 識別情報とセッション
# =============================================================================
proxy_env() {
  for _vn in http_proxy https_proxy ftp_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY FTP_PROXY ALL_PROXY NO_PROXY; do
    eval "_vv=\${$_vn:-}"
    [ -n "$_vv" ] || continue
    case $_vn in
      no_proxy|NO_PROXY) printf '%s=(%s 件); ' "$_vn" "$(printf '%s' "$_vv" | tr ',' '\n' | awk 'NF { n++ } END { print n + 0 }')" ;;
      *) printf '%s=%s; ' "$_vn" "$(printf '%s' "$_vv" | sed -e 's#//[^/@]*@#//***@#' -e 's#^[^/@:]*:[^/@]*@#***@#')" ;;
    esac
  done
}

probe_session() {
  sec sessao "識別情報とセッション"
  # id は NSS (LDAP/SSSD) を参照する: ディレクトリサービスが落ちていると時間がかかりうる
  U_NAME=$(tmo id -un 2>/dev/null)
  [ -n "$U_NAME" ] || U_NAME=${USER:-${LOGNAME:-不明}}
  U_GID=$(id -g 2>/dev/null)
  U_GROUPS=$(tmo id -Gn 2>/dev/null)
  kv usuario "実効ユーザー" "$U_NAME (uid=$U_UID, gid=${U_GID:-?})"
  kv grupos "グループ" "$U_GROUPS"
  if [ -r "$SELF/status" ]; then
    kvo uids "UID 実/実効/保存/fs" "$(awk '/^Uid:/ { print $2 "/" $3 "/" $4 "/" $5; exit }' "$SELF/status")"
  fi
  _pw=''
  have getent && _pw=$(tmo getent passwd "$U_NAME" 2>/dev/null | head -n1)
  [ -n "$_pw" ] || _pw=$(awk -F: -v u="$U_NAME" '$1 == u { print; exit }' /etc/passwd 2>/dev/null)
  U_HOME=$(printf '%s' "$_pw" | cut -d: -f6)
  _lsh=$(printf '%s' "$_pw" | cut -d: -f7)
  if [ "$OS_FAMILY" = darwin ] && have dscl; then
    # macOS のアカウントは Directory Services にあり、/etc/passwd にはシステムアカウントしかない
    _dh=$(tmo dscl /Search -read "/Users/$U_NAME" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: *//p')
    _ds=$(tmo dscl /Search -read "/Users/$U_NAME" UserShell 2>/dev/null | sed -n 's/^UserShell: *//p')
    [ -n "$_dh" ] && U_HOME=$_dh
    [ -n "$_ds" ] && _lsh=$_ds
  fi
  [ -n "$U_HOME" ] || U_HOME=${HOME:-}
  kv home "ホーム" "$U_HOME"
  kvo shell_login "ログインシェル" "$_lsh"
  _exe=''
  have readlink && _exe=$(readlink "$SELF/exe" 2>/dev/null)
  [ -n "$_exe" ] || _exe=$(ps -p $$ -o comm= 2>/dev/null | awk 'NF { print; exit }')
  kvo interpretador "実行シェル" "$_exe"

  SSH_CIP='' SSH_SIP='' SSH_SPORT=''
  if [ -n "${SSH_CONNECTION:-}" ]; then
    read -r SSH_CIP _cport SSH_SIP SSH_SPORT <<EOF
$SSH_CONNECTION
EOF
    kv ssh "SSH セッション" "クライアント $SSH_CIP:$_cport -> サーバー $SSH_SIP:$SSH_SPORT"
  else
    kv ssh "SSH セッション" "未検出 (SSH_CONNECTION なし)"
  fi
  _tty=$(tty 2>/dev/null) || _tty="TTY なし"
  kv tty "端末" "$_tty"
  have who && kvo who_m "接続元 (who -m)" "$(tmo who -m 2>/dev/null | head -n1)"
  if [ -n "${SUDO_USER:-}" ]; then
    kv sudo_user "sudo による昇格" "あり: 元のユーザーは $SUDO_USER (SSH 関連の環境変数は破棄されている可能性がある)"
  fi
  _mux=''
  [ -n "${TMUX:-}" ] && _mux=tmux
  [ -n "${STY:-}" ] && _mux="${_mux:+$_mux, }screen"
  kvo multiplexador "端末マルチプレクサー" "$_mux"
  _ci=''
  for _vn in GITHUB_ACTIONS GITLAB_CI JENKINS_URL BUILDKITE CIRCLECI TRAVIS TF_BUILD DRONE CI; do
    eval "_vv=\${$_vn:-}"
    [ -n "$_vv" ] && _ci="${_ci:+$_ci }$_vn"
  done
  kvo ci "CI の環境変数" "$_ci"
  if have who; then
    _wl=$(tmo who 2>/dev/null)
    _wn=$(printf '%s' "$_wl" | awk 'NF { n++ } END { print n + 0 }')
    _wu=$(printf '%s\n' "$_wl" | awk 'NF { print $1 }' | sort -u | tr '\n' ' ')
    kv sessoes "ログイン中のセッション (who)" "$_wn${_wu:+ — ユーザー: $_wu}"
  fi
  kv locale "ユーザーのロケール" "LANG=${ORIG_LANG:-(空)} LC_ALL=${ORIG_LC_ALL:-(空)}"
  kv umask "umask" "$(umask)"
  kv cwd "カレントディレクトリ" "$(pwd)"
  kv path "PATH (元の値)" "$ORIG_PATH"
  _sens=$(awk 'BEGIN { for (k in ENVIRON) if (toupper(k) ~ /(TOKEN|SECRET|PASSW|API_?KEY|ACCESS_KEY|PRIVATE_KEY|CREDENTIAL)/) print k }' | sort | tr '\n' ' ')
  kvo env_sensiveis "機密らしい名前の環境変数" "${_sens:+${_sens}(値は非表示)}"
  PROXY_ENV=$(proxy_env)
  kvo proxy "環境変数のプロキシ設定" "${PROXY_ENV%; }"
  endsec
}

# =============================================================================
# 2. オペレーティングシステム (ユーザーランドとカーネル)
# =============================================================================
osr_get() {
  sed -n "s/^$1=//p" "$OSR" 2>/dev/null | head -n1 |
    sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\\(.*\\)'\$/\\1/"
}

# カーネルはホストとコンテナで共有される: そのシグネチャはビルドした者、
# つまりほぼ常にホスト側のディストリビューションを示す。
infer_kernel_vendor() {
  case $OS_FAMILY in
    darwin)
      _xnu=$(printf '%s' "$K_VER" | sed -n 's/.*root:\(xnu-[^/]*\).*/\1/p')
      printf 'Apple XNU%s' "${_xnu:+ ($_xnu)}"; return ;;
    bsd) printf '%s (システム自身のカーネル)' "$OS_KERNEL"; return ;;
    windows-posix) printf 'Windows NT (%s レイヤー越しに見たもの)' "${OS_KERNEL%%_*}"; return ;;
    unix|outro) printf '%s %s' "$OS_KERNEL" "$K_REL"; return ;;
  esac
  _lr=$(lower "$K_REL $PROC_VERSION")
  case $_lr in
    *microsoft-standard*|*wsl2*) printf 'Microsoft (WSL2): ホストは Windows'; return ;;
    *-microsoft*) printf 'Microsoft (WSL1): ホストは Windows'; return ;;
    *linuxkit*) printf 'LinuxKit: Docker Desktop の VM (ホストは macOS または Windows)'; return ;;
    *orbstack*) printf 'OrbStack: macOS ホスト上の VM'; return ;;
    *"sun jan 10 15:06:54 pst 2016"*) printf 'gVisor: ユーザー空間でエミュレートされたカーネル (バージョンは架空)'; return ;;
    *-pve*) printf 'Proxmox VE'; return ;;
    *unraid*) printf 'Unraid'; return ;;
    *truenas*) printf 'TrueNAS SCALE'; return ;;
    *uek*) printf 'Oracle Linux (UEK)'; return ;;
  esac
  _el=$(printf '%s' "$K_REL" | sed -n 's/.*\.el\([0-9][0-9]*\)_\([0-9][0-9]*\).*/\1.\2/p')
  [ -n "$_el" ] || _el=$(printf '%s' "$K_REL" | sed -n 's/.*\.el\([0-9][0-9]*\).*/\1/p')
  if [ -n "$_el" ]; then printf 'Enterprise Linux %s 系 (RHEL/Rocky/Alma/CentOS)' "$_el"; return; fi
  _fc=$(printf '%s' "$K_REL" | sed -n 's/.*\.fc\([0-9][0-9]*\).*/\1/p')
  if [ -n "$_fc" ]; then printf 'Fedora %s' "$_fc"; return; fi
  case $_lr in
    *amzn2023*) printf 'Amazon Linux 2023'; return ;;
    *amzn2*) printf 'Amazon Linux 2'; return ;;
    *rpt-rpi*|*-rpi-*|*raspberrypi*|*-v8+*|*-v7l+*|*-v7+*) printf 'Raspberry Pi OS'; return ;;
    *flatcar*) printf 'Flatcar Container Linux'; return ;;
    *talos*) printf 'Talos Linux'; return ;;
    *bottlerocket*) printf 'Bottlerocket (AWS)'; return ;;
    *chromium*|*chrome-bot*) printf 'Container-Optimized OS / ChromeOS'; return ;;
    *ubuntu*)
      _u=$(printf '%s' "$PROC_VERSION" | sed -n 's/.*~\([0-9][0-9]\.[0-9][0-9]\).*/\1/p' | head -n1)
      printf 'Ubuntu%s' "${_u:+ (~$_u)}"; return ;;
    *debian*) printf 'Debian'; return ;;
    *suse*) printf 'SUSE / openSUSE'; return ;;
    *alpine*) printf 'Alpine'; return ;;
    *arch\ linux*|*-arch[0-9]*) printf 'Arch Linux'; return ;;
    *gentoo*) printf 'Gentoo'; return ;;
    *android*) printf 'Android'; return ;;
  esac
  printf '不明 (独自ビルドのカーネル、またはディストリビューションの署名なし)'
}

describe_taint() {
  [ "$1" = 0 ] && { printf '0 (クリーン)'; return; }
  _d=''
  [ $(( $1 & 1 )) -ne 0 ] && _d="$_d P=プロプライエタリなモジュール;"
  [ $(( $1 & 128 )) -ne 0 ] && _d="$_d D=カーネルで OOPS 発生済み;"
  [ $(( $1 & 512 )) -ne 0 ] && _d="$_d W=カーネル警告;"
  [ $(( $1 & 4096 )) -ne 0 ] && _d="$_d O=ツリー外モジュール;"
  [ $(( $1 & 8192 )) -ne 0 ] && _d="$_d E=未署名モジュール;"
  [ $(( $1 & 32768 )) -ne 0 ] && _d="$_d K=livepatch;"
  printf '%s (%s )' "$1" "${_d:- その他のビット}"
}

detect_libc() {
  case $OS_FAMILY in
    darwin) printf 'libSystem (macOS)'; return ;;
    bsd) printf '%s ベースシステムの libc' "$OS_KERNEL"; return ;;
  esac
  _g=$(getconf GNU_LIBC_VERSION 2>/dev/null)
  if [ -n "$_g" ]; then printf '%s' "$_g"; return; fi
  for _f in /lib/ld-musl-*.so.1 /usr/lib/ld-musl-*.so.1; do
    if [ -e "$_f" ]; then
      _m=$("$_f" 2>&1 </dev/null | sed -n 's/^Version \(.*\)$/\1/p' | head -n1)
      printf 'musl %s' "${_m:-(バージョン取得不可)}"; return
    fi
  done
  if have ldd; then
    _l=$(tmo ldd --version 2>&1 | head -n1)
    if [ -n "$_l" ]; then printf '%s' "$_l"; return; fi
  fi
}

probe_os() {
  sec sistema "オペレーティングシステム: ユーザーランドとカーネル"
  BSD_USERLAND=''

  OSR='' OS_PRETTY='' OS_ID='' _like='' _ver='' _code='' _send='' _variant=''
  # TERRENO_OS_RELEASE: 模擬システムでテストするためのフック
  for _f in ${TERRENO_OS_RELEASE:-} /etc/os-release /usr/lib/os-release; do
    if [ -r "$_f" ]; then OSR=$_f; break; fi
  done
  # os-release は解析するだけで、"." で実行はしない: 未知のイメージでは
  # ただのテキストファイルにすぎない。
  [ "$OS_FAMILY" = darwin ] && OSR=''
  if [ -n "$OSR" ]; then
    OS_PRETTY=$(osr_get PRETTY_NAME); OS_ID=$(osr_get ID); _like=$(osr_get ID_LIKE)
    _ver=$(osr_get VERSION_ID); _code=$(osr_get VERSION_CODENAME)
    _send=$(osr_get SUPPORT_END); _variant=$(osr_get VARIANT)
  fi
  if [ -z "$OS_PRETTY" ]; then
    for _f in /etc/redhat-release /etc/system-release /etc/SuSE-release /etc/alpine-release \
              /etc/arch-release /etc/gentoo-release /etc/slackware-version /etc/debian_version; do
      if [ -r "$_f" ]; then OS_PRETTY="$(rd "$_f") [$_f]"; break; fi
    done
  fi
  if [ -z "$OS_PRETTY" ] && have lsb_release; then OS_PRETTY=$(tmo lsb_release -ds 2>/dev/null); fi
  case $OS_KERNEL in
    Darwin)
      if have sw_vers; then OS_PRETTY="macOS $(sw_vers -productVersion 2>/dev/null) (build $(sw_vers -buildVersion 2>/dev/null))"; fi
      OS_ID=macos ;;
    FreeBSD|DragonFly)
      # -u: インストール済みのユーザーランド、-r: 実行中のカーネル。jail 内ではカーネルはホストのもの。
      BSD_USERLAND=$(tmo freebsd-version -u 2>/dev/null)
      OS_PRETTY="$OS_KERNEL ${BSD_USERLAND:-$K_REL}"; OS_ID=$(lower "$OS_KERNEL") ;;
    OpenBSD|NetBSD)
      OS_PRETTY="$OS_KERNEL $K_REL"; OS_ID=$(lower "$OS_KERNEL") ;;
    MINGW*|MSYS*|CYGWIN*)
      OS_PRETTY="Windows (POSIX レイヤー: ${OS_KERNEL%%_*})"; OS_ID=windows ;;
  esac
  [ -n "$OS_PRETTY" ] || OS_PRETTY="不明 (/etc/os-release なし)"
  kv distro "ディストリビューション" "$OS_PRETTY"
  kvo id "ID (ID_LIKE)" "$OS_ID${_like:+ ($_like)}"
  kvo versao "バージョン" "$_ver${_code:+ ($_code)}"
  [ "$OS_ID" = debian ] && [ -r /etc/debian_version ] && kv debian_version "ポイント版 (debian_version)" "$(rd /etc/debian_version)"
  kvo variante "バリアント" "$_variant"
  kvo fim_suporte "公表されたサポート終了日" "$_send"
  kv kernel "カーネル" "$OS_KERNEL $K_REL ($K_MACH)"
  if [ -n "${BSD_USERLAND:-}" ] && [ "$BSD_USERLAND" != "$K_REL" ]; then
    kv userland_vs_kernel "ユーザーランドとカーネルの差" "ユーザーランド $BSD_USERLAND、カーネル $K_REL (部分的な更新の後、または独自のユーザーランドを持つ jail では正常)"
  fi
  [ "$OS_KERNEL" = OpenBSD ] && kvo kern_version "kern.version" "$(sc kern.version | head -n1)"
  kvo kernel_build "ビルド (uname -v)" "$K_VER"
  kvo proc_version "/proc/version" "$PROC_VERSION"
  KV_INFER=$(infer_kernel_vendor)
  kv kernel_origem "カーネルの提供元 (推定)" "$KV_INFER"
  if [ "$OS_FAMILY" = linux ]; then
    kvo cmdline "カーネルのコマンドライン" "$(redact "$(rd /proc/cmdline)")"
    _t=$(rd /proc/sys/kernel/tainted)
    if isnum "$_t"; then kv tainted "カーネルの tainted 状態" "$(describe_taint "$_t")"; fi
  fi
  LIBC=$(detect_libc)
  kv libc "C ライブラリ" "$LIBC"

  case $MOUNTINFO in *hidepid=*) HIDEPID=1 ;; *) HIDEPID='' ;; esac
  if [ "$OS_KERNEL" = Linux ]; then
    kv pid1 "PID 1 (init)" "${PID1:-読み取り不可}${PID1_CMD:+ — $(redact "$PID1_CMD")}"
  else
    kvo pid1 "PID 1 (init)" "$PID1"
  fi
  [ -n "$HIDEPID" ] && kv hidepid "/proc の hidepid" "有効: 他ユーザーのプロセスは見えない"
  if [ "$PID1" = systemd ] && have systemctl; then
    _sv=$(tmo systemctl --version 2>/dev/null | head -n1)
    _st=$(tmo systemctl is-system-running 2>/dev/null)
    _failed=$(tmo systemctl list-units --failed --no-legend --plain --no-pager 2>/dev/null | awk 'NF { n++ } END { print n + 0 }')
    kv systemd "systemd" "$_sv — 状態: ${_st:-?}; 失敗したユニット: $_failed"
    if isnum "$_failed" && [ "$_failed" -gt 0 ]; then
      finding ATENCAO "systemd に失敗したユニットが $_failed 個ある (確認: systemctl --failed)。"
    fi
    blk servicos "実行中のサービス" "$(tmo systemctl list-units --type=service --state=running --no-legend --plain --no-pager 2>/dev/null | awk '{ print $1 }')"
  fi
  _pm=''
  case $OS_FAMILY in
    linux) _pml="apt-get dnf yum microdnf zypper apk pacman emerge xbps-install nix-env brew" ;;
    darwin) _pml="brew port nix-env" ;;
    bsd) _pml="pkg pkg_add pkgin" ;;
    *) _pml="pacman winget choco scoop" ;;
  esac
  for _p in $_pml; do
    have "$_p" && _pm="${_pm:+$_pm }$_p"
  done
  kv gerenciadores "パッケージマネージャー" "$_pm"
  _cnt=''
  if [ "$OS_FAMILY" != linux ]; then :
  elif have dpkg-query; then _cnt="dpkg: $(tmo dpkg-query -f '.\n' -W 2>/dev/null | wc -l | tr -d ' ')"
  elif have rpm; then _cnt="rpm: $(tmo rpm -qa 2>/dev/null | wc -l | tr -d ' ')"
  elif have apk; then _cnt="apk: $(tmo apk info 2>/dev/null | wc -l | tr -d ' ')"
  elif have pacman; then _cnt="pacman: $(tmo pacman -Qq 2>/dev/null | wc -l | tr -d ' ')"
  fi
  if [ "$OS_FAMILY" != bsd ]; then :
  elif [ "$OS_KERNEL" = FreeBSD ] && have pkg && tmo pkg -N >/dev/null 2>&1; then
    # "pkg -N" は pkg を初期化しない。これなしの "pkg info" は pkg 自体のインストールを促してしまう
    _cnt="pkg: $(tmo pkg info -q 2>/dev/null | wc -l | tr -d ' ')"
  elif have pkg_info; then _cnt="pkg_info: $(tmo pkg_info 2>/dev/null | wc -l | tr -d ' ')"
  fi
  if [ "$OS_FAMILY" = darwin ]; then
    for _cel in /opt/homebrew/Cellar /usr/local/Cellar; do
      [ -d "$_cel" ] || continue
      set -- "$_cel"/*
      [ -e "$1" ] && _cnt="${_cnt:+$_cnt; }Homebrew: $_cel に formula $# 個"
    done
  fi
  kvo pacotes "インストール済みパッケージ数" "$_cnt"
  endsec
}

# =============================================================================
# 3. 隔離: コンテナ、仮想化、そして「実 OS」
#    コンテナ: シグナルごとに重みを持ち、スコア >= 3 のときだけ判定する。単独のマーカー
#    (/.dockerenv、/run/systemd/container) は、VM ディスクに変換されたイメージの残骸で
#    ありうる — しかも素朴なツールはこれに騙される。
# =============================================================================
ct_sig() {  # ct_sig 重み "根拠" [エンジン]
  CT_SCORE=$(( CT_SCORE + $1 ))
  case $1 in -*) _cl='否定' ;; 1) _cl='弱' ;; 2) _cl='中' ;; *) _cl='強' ;; esac
  CT_EV="$CT_EV- [$_cl] $2$NL"
  if [ -n "${3:-}" ] && [ "$1" -gt "$CT_ENG_W" ]; then CT_ENG=$3; CT_ENG_W=$1; fi
}
vm_sig()    { VM_EV="$VM_EV- $1$NL"; if [ -n "${2:-}" ] && [ -z "$VM" ]; then VM=$2; fi; }
phys_sig()  { VM_EV="$VM_EV- [物理] $1$NL"; }
chain_add() { ISO_CHAIN="${ISO_CHAIN:+$ISO_CHAIN -> }$1"; }

chassis_name() {
  case $1 in
    1) printf 'その他 (VM でよく見られる)' ;; 2) printf '不明' ;;
    3|4|5|6|7|15|16|24|35|36) printf 'デスクトップ' ;;
    8|9|10|14|30|31|32) printf 'ノート PC/ポータブル' ;;
    11) printf 'ハンドヘルド' ;; 13) printf 'オールインワン' ;;
    12|18|19|20|21|22) printf '拡張シャーシ/周辺機器/RAID' ;;
    17) printf 'サーバー (main server chassis)' ;; 23) printf 'ラックマウントサーバー' ;;
    25) printf 'マルチシステムシャーシ' ;; 26|27) printf 'CompactPCI/ATCA (通信機器)' ;;
    28|29) printf 'ブレード' ;; 33) printf 'IoT ゲートウェイ' ;; 34) printf '組み込み PC' ;;
    '') ;; *) printf 'タイプ %s' "$1" ;;
  esac
}

secure_boot() {
  _sbf=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
  [ -r "$_sbf" ] || return 0
  _sbv=$(od -An -tu1 "$_sbf" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) v = $i } END { print v }')
  case $_sbv in 1) printf '有効' ;; 0) printf '無効' ;; esac
}

# 小文字化した DMI/SMBIOS 文字列を分類する: クラウド事業者 (CLOUD)、
# ハイパーバイザー (DMI_VIRT)、物理ハードウェアのメーカー (DMI_PHYS=1)。
# Linux (/sys/class/dmi) と BSD (kenv/sysctl) で共用。
dmi_classify() {
  CLOUD='' DMI_VIRT='' DMI_PHYS=''
  case $1 in
    *7783-7084-3265-9085-8269-3286-77*) CLOUD="Microsoft Azure" ;;
    *amazon*) CLOUD="Amazon Web Services (EC2)" ;;
    *google*) CLOUD="Google Cloud (Compute Engine)" ;;
    *oraclecloud*) CLOUD="Oracle Cloud (OCI)" ;;
    *alibaba*) CLOUD="Alibaba Cloud (ECS)" ;;
    *tencent*) CLOUD="Tencent Cloud" ;;
    *digitalocean*) CLOUD="DigitalOcean" ;;
    *hetzner*) CLOUD="Hetzner Cloud" ;;
    *scaleway*) CLOUD="Scaleway" ;;
    *vultr*) CLOUD="Vultr" ;;
    *linode*|*akamai*) CLOUD="Linode/Akamai" ;;
    *upcloud*) CLOUD="UpCloud" ;;
    *exoscale*) CLOUD="Exoscale" ;;
    *sakura*) CLOUD="Sakura Cloud" ;;
    *openstack*) CLOUD="OpenStack (パブリックまたはプライベートクラウド)" ;;
  esac
  case $1 in
    *vmware*) DMI_VIRT=vmware ;;
    *virtualbox*|*innotek*) DMI_VIRT=oracle-virtualbox ;;
    *microsoft\ corporation*virtual\ machine*) DMI_VIRT=microsoft-hyper-v ;;
    *qemu*|*seabios*|*ovmf*|*bochs*) DMI_VIRT=qemu-kvm ;;
    *kvm*) DMI_VIRT=kvm ;;
    *xen*) DMI_VIRT=xen ;;
    *parallels*) DMI_VIRT=parallels ;;
    *bhyve*) DMI_VIRT=bhyve ;;
    *nutanix*) DMI_VIRT=nutanix-ahv ;;
    *cloud\ hypervisor*) DMI_VIRT=cloud-hypervisor ;;
    *firecracker*) DMI_VIRT=firecracker ;;
    *apple*virtual*) DMI_VIRT=apple-virtualization ;;
  esac
  [ -n "$DMI_VIRT" ] && return 0
  case $1 in
    *dell*|*hewlett*|*proliant*|*hpe*|*lenovo*|*supermicro*|*super\ micro*|*asustek*|*gigabyte*|\
    *micro-star*|*asrock*|*fujitsu*|*nec\ corporation*|*hitachi*|*cisco*|*inspur*|*huawei*|\
    *quanta*|*wiwynn*|*framework*|*intel\ corporation*|*toshiba*|*dynabook*|*panasonic*|*apple\ inc*)
      DMI_PHYS=1 ;;
  esac
}

isolation_nonlinux() {
  _root=$(printf '%s\n' "$MOUNTINFO" | awk '$5 == "/" { for (i = 7; i <= NF; i++) if ($i == "-") { r = $(i + 1) " " $(i + 2); break } } END { print r }')
  read -r ROOT_FST ROOT_SRC <<EOF
$_root
EOF
  _hwm=''
  case $OS_FAMILY in
    darwin)
      _hwm=$(sc hw.model)
      case $_hwm in VirtualMac*) vm_sig "hw.model = $_hwm (Virtualization.framework の仮想 Mac)" apple-virtualization ;; esac
      [ "$(sc kern.hv_vmm_present)" = 1 ] && vm_sig "kern.hv_vmm_present = 1: この macOS はハイパーバイザーのゲストとして動作中" hipervisor
      hasf hypervisor && vm_sig "CPU が machdep.cpu.features で VMM を通知: 下位にハイパーバイザーがある" hipervisor
      [ "$(sc sysctl.proc_translated)" = 1 ] && EMU="Rosetta 2: このシェルは Apple Silicon CPU 上で変換実行される x86_64"
      if [ -z "$VM" ] && [ -n "$_hwm" ]; then HW_PHYS="Mac $_hwm"; phys_sig "hw.model = $_hwm (物理 Mac)"; fi ;;
    bsd)
      if [ "$(sc security.jail.jailed)" = 1 ]; then
        ct_sig 5 "security.jail.jailed = 1: このプロセスは jail 内で動作中" "$OS_KERNEL の jail"
        [ "$(sc security.jail.vnet)" = 1 ] && CT_EV="$CT_EV    jail は独自のネットワークスタック (VNET) を持つ$NL"
      fi
      _vg=$(sc kern.vm_guest)
      case $_vg in ''|none) ;; *) vm_sig "kern.vm_guest = $_vg" "$_vg" ;; esac
      hasf hypervisor && vm_sig "起動時の dmesg で CPU が HV フラグを通知: 下位にハイパーバイザーがある" hipervisor
      if [ -r "$DMESG_BOOT" ]; then
        _hvl=$(grep -E '^Hypervisor:|^pvbus[0-9]* at ' "$DMESG_BOOT" | head -n1)
        [ -n "$_hvl" ] && vm_sig "起動時の dmesg: $_hvl" hipervisor
      fi
      D_VEND='' D_PROD='' D_BIOSV=''
      case $OS_KERNEL in
        FreeBSD|DragonFly)
          D_VEND=$(kenv -q smbios.system.maker 2>/dev/null); D_PROD=$(kenv -q smbios.system.product 2>/dev/null)
          D_BIOSV=$(kenv -q smbios.bios.vendor 2>/dev/null) ;;
        OpenBSD) D_VEND=$(sc hw.vendor); D_PROD=$(sc hw.product) ;;
        NetBSD) D_VEND=$(sc machdep.dmi.system-vendor); D_PROD=$(sc machdep.dmi.system-product); D_BIOSV=$(sc machdep.dmi.bios-vendor) ;;
      esac
      dmi_classify "$(lower "$D_VEND / $D_PROD / $D_BIOSV")"
      [ -n "$DMI_VIRT" ] && vm_sig "SMBIOS: '$D_VEND' / '$D_PROD' -> $DMI_VIRT" "$DMI_VIRT"
      [ -n "$CLOUD" ] && vm_sig "SMBIOS が示す事業者: $CLOUD"
      if [ -n "$DMI_PHYS" ] && [ -z "$VM" ]; then HW_PHYS="$D_VEND $D_PROD"; phys_sig "ハードウェアメーカーの SMBIOS: $D_VEND / $D_PROD"; fi ;;
  esac
  [ "$CT_SCORE" -ge 3 ] && { CT=$CT_ENG; CT_CONF=高; }
  [ -n "$EMU" ] && finding ATENCAO "アーキテクチャのエミュレーション: $EMU。性能が低下し、一部の命令が使えない可能性がある。"
  [ -n "$CT" ] && chain_add "$CT"
  [ -n "$VM" ] && VM_DESC="$VM${CLOUD:+ ($CLOUD 上)}"
  if [ -n "$VM_DESC" ]; then chain_add "VM $VM_DESC"
  elif [ -n "$CLOUD" ]; then chain_add "$CLOUD (ハイパーバイザーが見えない: ベアメタルインスタンス?)"
  elif [ -n "$HW_PHYS" ]; then chain_add "ベアメタル: $HW_PHYS"
  elif [ "$OS_FAMILY" = windows-posix ]; then chain_add "Windows 上の POSIX レイヤー ($OS_KERNEL)"
  else chain_add "ハードウェア特定不能"
  fi
  if [ "$OS_FAMILY" = windows-posix ]; then
    HOST_OS="Windows (${OS_KERNEL%%_*} レイヤー越しの観測。Windows 自体の計測には terreno.ps1 を使う)"; HOST_CONF=高
  elif [ -n "$CT" ]; then
    HOST_OS="$OS_KERNEL $K_REL: カーネルはホストのもので jail と共有 (jail のユーザーランド: ${BSD_USERLAND:-?})"; HOST_CONF=高
  elif [ -n "$VM_DESC" ]; then
    HOST_OS="$OS_PRETTY がこの VM の実 OS。物理ホスト (ハイパーバイザー) はここからは観測できない"; HOST_CONF=高
  else
    HOST_OS="$OS_PRETTY (jail も VM も未検出)"
    case $OS_FAMILY in darwin|bsd) HOST_CONF=高 ;; *) HOST_CONF=中 ;; esac
  fi
  kv cadeia "隔離の階層" "$ISO_CHAIN"
  kv so_real "ホストの実 OS (推定)" "$HOST_OS"
  kv confianca "推定の確信度" "$HOST_CONF"
  [ "$OS_FAMILY" = bsd ] && kv container "Jail" "${CT:-なし (security.jail.jailed = 0)}"
  kv virtualizacao "仮想化" "${VM_DESC:-未検出}"
  kvo nuvem "クラウド事業者 (SMBIOS)" "$CLOUD"
  kvo emulacao "アーキテクチャのエミュレーション" "$EMU"
  kvo modelo "モデル (hw.model)" "$_hwm"
  [ "$OS_FAMILY" = bsd ] && kvo dmi "SMBIOS: メーカー / 製品" "${D_VEND:+$D_VEND / $D_PROD}"
  case $OS_FAMILY in
    darwin) kv nota "注記" "macOS にはネイティブのコンテナがない: Linux コンテナは VM (Docker Desktop、Colima、OrbStack) 内で動く" ;;
    bsd) kv nota "注記" "BSD での隔離は jail (FreeBSD) または chroot。namespace と cgroups は Linux の機能" ;;
    *) kv nota "注記" "$OS_KERNEL 専用のコレクターはない: namespace、cgroups、DMI は Linux の機能" ;;
  esac
  [ -n "$CT_EV" ] && blk evid_container "jail の根拠 [重み]" "$CT_EV"
  blk evid_vm "仮想化/ハードウェアの根拠" "$VM_EV"
}

probe_isolation() {
  sec isolamento "隔離: コンテナ、仮想化、実 OS"
  CT='' CT_ENG='' CT_ENG_W=0 CT_SCORE=0 CT_EV='' CT_ID='' CT_CONF='' K8S='' K8S_NS=''
  VM='' VM_EV='' VM_DETAIL='' VM_DESC='' HV_FLAG='' CLOUD='' SANDBOX='' WSL='' WIN_VER=''
  EMU='' HW_PHYS='' USERNS=0 UIDMAP='' NO_DMI=0 ISO_CHAIN='' HOST_OS='' HOST_CONF=''
  ROOT_FST='' ROOT_SRC='' SDV_C='' SDV_V=''
  if [ "$OS_KERNEL" != Linux ]; then
    isolation_nonlinux
    endsec
    return 0
  fi

  # --- WSL、gVisor、Kata、microVM、Docker Desktop の VM ---
  case $(lower "$K_REL") in
    *microsoft-standard*|*wsl2*) WSL=2 ;;
    *microsoft*) WSL=1 ;;
  esac
  [ -z "$WSL" ] && [ -n "${WSL_DISTRO_NAME:-}" ] && WSL=2
  if [ -n "$WSL" ]; then
    vm_sig "カーネル '$K_REL' は Microsoft 製: WSL$WSL (ディストリビューション: ${WSL_DISTRO_NAME:-?})"
    if have cmd.exe; then
      WIN_VER=$(cd /mnt/c 2>/dev/null || true; tmo cmd.exe /c ver 2>/dev/null | tr -d '\r' | sed -n 's/.*\[\(.*\)\].*/\1/p' | head -n1)
    fi
  fi
  case $(lower "$PROC_VERSION $K_VER") in
    *"sun jan 10 15:06:54 pst 2016"*) SANDBOX=gVisor; ct_sig 4 "/proc/version に gVisor のシグネチャ (エミュレートされたカーネル)" "gVisor (runsc)" ;;
  esac
  if [ -z "$SANDBOX" ] && have dmesg; then
    case $(tmo dmesg 2>/dev/null | head -n 30) in
      *gVisor*) SANDBOX=gVisor; ct_sig 4 "dmesg に gVisor の記述" "gVisor (runsc)" ;;
    esac
  fi
  _kcmd=$(rd /proc/cmdline)
  case $_kcmd in *kata*) SANDBOX=${SANDBOX:-Kata Containers}; vm_sig "カーネルの cmdline に kata の記述: microVM 内のコンテナ (Kata)" ;; esac
  case "$_kcmd $PID1_CMD" in *firecracker*) VM_DETAIL="Firecracker (KVM 上の microVM)"; vm_sig "カーネル/PID 1 の cmdline に firecracker の記述" ;; esac
  case $_kcmd in *virtio_mmio.device=*) VM_DETAIL=${VM_DETAIL:-"virtio-mmio を使う microVM (Firecracker/Cloud Hypervisor)"}; vm_sig "カーネルの cmdline に virtio-mmio デバイス" ;; esac
  case $(lower "$K_REL") in
    *linuxkit*) vm_sig "LinuxKit カーネル: Docker Desktop の VM (ホストは macOS または Windows)" docker-desktop ;;
    *orbstack*) vm_sig "OrbStack のカーネル: macOS ホスト上の VM" orbstack ;;
  esac

  # --- コンテナのマーカー ---
  [ -f /.dockerenv ] && ct_sig 2 "/.dockerenv が存在 (Docker のマーカー。イメージの残骸の可能性あり)" docker
  if [ -f /run/.containerenv ]; then
    ct_sig 3 "/run/.containerenv が存在 (Podman/Buildah/CRI-O)" podman
    _ce=$(grep -E '^(engine|name|image|rootless)=' /run/.containerenv 2>/dev/null | tr '\n' ' ')
    [ -n "$_ce" ] && CT_EV="$CT_EV    containerenv: $_ce$NL"
  fi
  _scm=$(rd /run/systemd/container)
  [ -n "$_scm" ] && ct_sig 1 "/run/systemd/container = '$_scm' (マーカー。イメージの残骸の可能性あり)" "$_scm"
  _hcm=$(rd /run/host/container-manager)
  [ -n "$_hcm" ] && ct_sig 2 "/run/host/container-manager = '$_hcm'" "$_hcm"
  if [ -n "${container:-}" ]; then
    ct_sig 2 "環境変数 container=$container" "$container"
  else
    _p1c=''
    [ -r /proc/1/environ ] && _p1c=$(tr '\000' '\n' 2>/dev/null </proc/1/environ | sed -n 's/^container=//p' | head -n1)
    [ -n "$_p1c" ] && ct_sig 3 "PID 1 が container=$_p1c で起動 (ランタイムが設定)" "$_p1c"
  fi
  if [ -n "${KUBERNETES_SERVICE_HOST:-}" ] || [ -d /var/run/secrets/kubernetes.io ]; then
    K8S=1
    if [ -d /var/run/secrets/kubernetes.io/serviceaccount ]; then _sa=あり; else _sa=なし; fi
    ct_sig 3 "Kubernetes: KUBERNETES_SERVICE_HOST=${KUBERNETES_SERVICE_HOST:-(空)}; serviceaccount のマウント: $_sa" kubernetes
    K8S_NS=$(rd /var/run/secrets/kubernetes.io/serviceaccount/namespace)
  fi
  case $CG_SELF in
    *kubepods*) K8S=1; ct_sig 3 "プロセスの cgroup が kubepods 配下 (Kubernetes の Pod)" kubernetes ;;
    *docker*) ct_sig 3 "プロセスの cgroup に docker の記述" docker ;;
    *libpod*) ct_sig 3 "プロセスの cgroup に libpod (Podman) の記述" podman ;;
    *crio-*) ct_sig 3 "プロセスの cgroup に crio (CRI-O) の記述" cri-o ;;
    */lxc*|*lxc.payload*) ct_sig 3 "プロセスの cgroup が lxc 配下" lxc ;;
    *machine.slice*) ct_sig 1 "cgroup が machine.slice 配下 (systemd-nspawn/Podman/libvirt)" ;;
  esac
  case $CG_SELF in '0::/') ct_sig 1 "プロセスの cgroup v2 が '/': 独自の cgroup 名前空間 (コンテナで一般的)" ;; esac

  # --- ルートファイルシステム ---
  # mountinfo のフィールドには空白が入らない (カーネルが \040 にエスケープする)。"|" は
  # 意図的に避けている: mksh では ${var%%パターン} 内でメタ文字になるため
  _root=$(printf '%s\n' "$MOUNTINFO" | awk '$5 == "/" { for (i = 7; i <= NF; i++) if ($i == "-") { r = $(i + 1) " " $(i + 2) " " $(i + 3); break } } END { print r }')
  read -r ROOT_FST ROOT_SRC _rso <<EOF
$_root
EOF
  case $ROOT_FST in
    overlay|aufs|fuse-overlayfs|fuse.fuse-overlayfs)
      case $_rso in
        */var/lib/docker/*) ct_sig 4 "ルート (/) は /var/lib/docker にレイヤーを持つ $ROOT_FST" docker ;;
        */containers/storage/*) ct_sig 4 "ルート (/) は containers/storage にレイヤーを持つ $ROOT_FST (Podman/CRI-O)" podman ;;
        */rancher/k3s/*) K8S=1; ct_sig 4 "ルート (/) は k3s のレイヤーを持つ $ROOT_FST" containerd ;;
        */containerd/*) ct_sig 3 "ルート (/) は containerd のレイヤーを持つ $ROOT_FST" containerd ;;
        *) ct_sig 1 "ルート (/) は $ROOT_FST (コンテナに典型的だが live CD でも同様)" ;;
      esac ;;
    ext2|ext3|ext4|xfs|btrfs|f2fs)
      case $ROOT_SRC in
        */docker*) ;;
        /dev/*) ct_sig -1 "ルート (/) はデバイス $ROOT_SRC 上に直接置かれた $ROOT_FST (VM/ホストの典型)" ;;
      esac ;;
  esac
  case $ROOT_SRC in *subvol-*-disk-*) ct_sig 3 "ルートが Proxmox 形式の ZFS サブボリューム (LXC コンテナ)" lxc ;; esac

  # --- ランタイムが注入したファイル (バインドマウント) ---
  _bind=$(printf '%s\n' "$MOUNTINFO" | awk '$5 == "/etc/hostname" || $5 == "/etc/hosts" || $5 == "/etc/resolv.conf" { print $4 }')
  if [ -n "$_bind" ]; then
    case $_bind in
      */overlay-containers/*|*/libpod/*) ct_sig 4 "/etc/hosts|hostname を Podman が注入" podman ;;
      */docker/containers/*) ct_sig 4 "/etc/hosts|hostname|resolv.conf を /var/lib/docker/containers/<id> から注入" docker ;;
      */kubelet/pods/*|*/sandboxes/*) K8S=1; ct_sig 4 "/etc/hosts|hostname を kubelet/CRI が注入" kubernetes ;;
      */containers/*) ct_sig 3 "/etc/hosts|hostname を containers/<id> から注入" docker ;;
      *) ct_sig 2 "/etc/hosts|hostname|resolv.conf がバインドマウント (ランタイムが注入)" ;;
    esac
    CT_ID=$(printf '%s\n' "$_bind" | sed -n -e 's#.*containers/\([0-9a-f]\{64\}\)/.*#\1#p' -e 's#.*sandboxes/\([0-9a-f]\{64\}\)/.*#\1#p' | head -n1)
  fi
  case $MOUNTINFO in *fuse.lxcfs*) ct_sig 2 "lxcfs がマウント済み: 仮想化された /proc (LXC/LXD/Incus)" lxc ;; esac
  [ -S /dev/lxd/sock ] && ct_sig 4 "/dev/lxd/sock が存在 (LXD/Incus のコンテナ)" lxd
  if [ -d /proc/vz ] && [ ! -d /proc/bc ]; then ct_sig 4 "/proc/vz があり /proc/bc がない (OpenVZ/Virtuozzo のコンテナ)" openvz; fi
  if [ -n "${APPTAINER_CONTAINER:-}${SINGULARITY_CONTAINER:-}" ] || [ -d /.singularity.d ]; then
    ct_sig 4 "Apptainer/Singularity (${APPTAINER_CONTAINER:-${SINGULARITY_CONTAINER:-/.singularity.d}})" apptainer
  fi

  # --- PID 1、ptrace、ユーザー名前空間 ---
  case $PID1 in
    tini|docker-init|dumb-init|catatonit|pause|supervisord) ct_sig 2 "PID 1 が '$PID1' (コンテナに典型的な init)" ;;
    s6-svscan) ct_sig 1 "PID 1 が s6-svscan (コンテナの s6-overlay で一般的)" ;;
    ''|systemd|init|upstart|launchd|openrc-init|runit|runsvdir|busybox) ;;
    *)
      case $PID1_CMD in
        *firecracker*) vm_sig "PID 1 ('$PID1') は Firecracker microVM の init" ;;
        *) ct_sig 1 "PID 1 が '$PID1' でシステムの init ではない (コンテナの兆候)" ;;
      esac ;;
  esac
  _tp=$(awk '/^TracerPid:/ { print $2; exit }' "$SELF/status" 2>/dev/null)
  if isnum "$_tp" && [ "$_tp" != 0 ]; then
    _tn=$(rd "/proc/$_tp/comm")
    case $_tn in
      proot*) ct_sig 3 "プロセスが '$_tn' の ptrace 下にある (proot: 独自カーネルを持たない疑似コンテナ)" proot ;;
      *) CT_EV="$CT_EV- [注記] プロセスが ptrace 下にある (TracerPid=$_tp${_tn:+ $_tn}): strace/デバッガー?$NL" ;;
    esac
  fi
  [ -r "$SELF/uid_map" ] && UIDMAP=$(awk '{ $1 = $1; printf "%s; ", $0 }' "$SELF/uid_map" 2>/dev/null)
  case $UIDMAP in
    ''|'0 0 4294967295; ') ;;
    *) USERNS=1; ct_sig 2 "独自のユーザー名前空間 (uid_map: ${UIDMAP%; }): ここの UID はホスト上で再マップされる" ;;
  esac
  CHROOT=''
  if have systemd-detect-virt; then
    SDV_C=$(tmo systemd-detect-virt -c 2>/dev/null)
    SDV_V=$(tmo systemd-detect-virt -v 2>/dev/null)
    tmo systemd-detect-virt -r >/dev/null 2>&1 && CHROOT=1
  fi

  # --- 仮想化のシグナル (ハイパーバイザーは CPUID で自らの存在を通知する) ---
  case $CPU_FLAGS in *" hypervisor "*) HV_FLAG=1; vm_sig "CPU が 'hypervisor' フラグ (CPUID) を公開: このカーネルの下にハイパーバイザーがある" ;; esac
  if [ -n "$SDV_V" ] && [ "$SDV_V" != none ]; then vm_sig "systemd-detect-virt -v: $SDV_V" "$SDV_V"; fi
  _hvv=$(lscpu_get 'Hypervisor vendor')
  [ -n "$_hvv" ] && vm_sig "lscpu: Hypervisor vendor = $_hvv" "$(lower "$_hvv")"
  _hvt=$(rd /sys/hypervisor/type)
  [ -n "$_hvt" ] && vm_sig "/sys/hypervisor/type = $_hvt" "$_hvt"
  [ -d /proc/xen ] && vm_sig "/proc/xen が存在" xen
  _cs=$(rd /sys/devices/system/clocksource/clocksource0/current_clocksource)
  case $_cs in
    kvm-clock) vm_sig "clocksource kvm-clock" kvm ;;
    hyperv*) vm_sig "clocksource $_cs" microsoft ;;
    xen) vm_sig "clocksource xen" xen ;;
  esac

  # --- DMI/SMBIOS (シリアル番号は扱わない: root 専用であり、個人を特定しうる) ---
  _dmi=/sys/class/dmi/id
  D_VEND=$(rd $_dmi/sys_vendor); D_PROD=$(rd $_dmi/product_name); D_PVER=$(rd $_dmi/product_version)
  D_BVEND=$(rd $_dmi/board_vendor); D_BNAME=$(rd $_dmi/board_name)
  D_BIOSV=$(rd $_dmi/bios_vendor); D_BIOSVER=$(rd $_dmi/bios_version); D_BIOSDATE=$(rd $_dmi/bios_date)
  D_CHT=$(rd $_dmi/chassis_type); D_CHV=$(rd $_dmi/chassis_vendor); D_ASSET=$(rd $_dmi/chassis_asset_tag)
  [ -d $_dmi ] || NO_DMI=1
  _dl=$(lower "$D_VEND / $D_PROD / $D_PVER / $D_BVEND / $D_BNAME / $D_BIOSV / $D_BIOSVER / $D_CHV / $D_ASSET")
  dmi_classify "$_dl"
  [ -n "$DMI_VIRT" ] && vm_sig "DMI: '$D_VEND' / '$D_PROD' / BIOS '$D_BIOSV' -> $DMI_VIRT" "$DMI_VIRT"
  [ -n "$CLOUD" ] && vm_sig "DMI が示す事業者: $CLOUD"
  if [ -n "$DMI_PHYS" ]; then HW_PHYS="$D_VEND $D_PROD"; phys_sig "ハードウェアメーカーの DMI: $D_VEND / $D_PROD"; fi

  # --- PCI、NIC、ゲスト用モジュール ---
  case $PCI_VENDORS in *" 0x1af4 "*) vm_sig "virtio の PCI デバイス (vendor 0x1af4)" "kvm/qemu (virtio)" ;; esac
  case $PCI_VENDORS in *" 0x15ad "*) vm_sig "VMware の PCI デバイス (0x15ad)" vmware ;; esac
  case $PCI_VENDORS in *" 0x80ee "*) vm_sig "VirtualBox の PCI デバイス (0x80ee)" oracle-virtualbox ;; esac
  case $PCI_VENDORS in *" 0x5853 "*) vm_sig "Xen のプラットフォームデバイス (0x5853)" xen ;; esac
  case $PCI_VENDORS in *" 0x1d0f "*) vm_sig "Amazon の PCI デバイス (0x1d0f: AWS Nitro の ENA/NVMe)" ;; esac
  case $PCI_VENDORS in *" 0x1ae0 "*) vm_sig "Google の PCI デバイス (0x1ae0: gVNIC/NVMe)" ;; esac
  case $PCI_VENDORS in *" 0x1a03 "*) phys_sig "ASPEED コントローラー (0x1a03): 物理サーバーに典型的な BMC"; HW_PHYS=${HW_PHYS:-ASPEED BMC 搭載サーバー} ;; esac
  for _n in /sys/class/net/*; do
    [ -e "$_n" ] || continue
    _i=${_n##*/}
    [ "$_i" = lo ] && continue
    _mac=$(lower "$(rd "$_n/address")")
    if [ -e "$_n/device" ]; then
      _drv=''
      if have readlink && [ -L "$_n/device/driver" ]; then _drv=$(readlink "$_n/device/driver"); _drv=${_drv##*/}; fi
      case $_mac in
        52:54:00:*) vm_sig "NIC $_i の MAC が 52:54:00:* (QEMU/KVM)" ;;
        00:16:3e:*) vm_sig "NIC $_i の MAC が 00:16:3e:* (Xen)" ;;
        00:50:56:*|00:0c:29:*|00:05:69:*|00:1c:14:*) vm_sig "NIC $_i の MAC が VMware の OUI" ;;
        08:00:27:*) vm_sig "NIC $_i の MAC が 08:00:27:* (VirtualBox)" ;;
        00:15:5d:*) vm_sig "NIC $_i の MAC が 00:15:5d:* (Hyper-V)" ;;
        00:0d:3a:*|00:22:48:*) vm_sig "NIC $_i の MAC が Azure で使われる Microsoft の OUI" ;;
        00:1c:42:*) vm_sig "NIC $_i の MAC が 00:1c:42:* (Parallels)" ;;
        42:01:0a:*) vm_sig "NIC $_i の MAC が 42:01:0a:* (Google Cloud の既定)" ;;
        fa:16:3e:*) vm_sig "NIC $_i の MAC が fa:16:3e:* (OpenStack Neutron の既定)" ;;
        b8:27:eb:*|dc:a6:32:*|e4:5f:01:*|d8:3a:dd:*|2c:cf:67:*) phys_sig "NIC $_i の MAC が Raspberry Pi のもの" ;;
      esac
      case $_drv in
        virtio_net|virtio-net) vm_sig "NIC $_i のドライバーが virtio_net (準仮想化)" ;;
        ena) vm_sig "NIC $_i のドライバーが ena (AWS Nitro)" ;;
        gve) vm_sig "NIC $_i のドライバーが gve (Google gVNIC)" ;;
        hv_netvsc) vm_sig "NIC $_i のドライバーが hv_netvsc (Hyper-V/Azure)" ;;
        vmxnet3) vm_sig "NIC $_i のドライバーが vmxnet3 (VMware)" ;;
        xen-netfront|vif) vm_sig "NIC $_i のドライバーが xen-netfront (Xen)" ;;
      esac
    else
      case $_i in
        docker*|br-*|veth*|cni*|flannel*|cali*|virbr*) ;;
        *) case $_mac in 02:42:*) ct_sig 1 "インターフェース $_i の MAC が 02:42:* (Docker の従来の既定)" docker ;; esac ;;
      esac
    fi
  done
  if [ -r /proc/modules ]; then
    _gm=$(awk '{ print $1 }' /proc/modules | grep -E '^(virtio_|vmw_|vmxnet3|hv_|xen_|vboxguest)' | tr '\n' ' ')
    [ -n "$_gm" ] && vm_sig "ゲスト用モジュールがロード済み: $_gm"
  fi
  _dtm=$(rdz /proc/device-tree/model)
  _dtc=''
  [ -r /proc/device-tree/compatible ] && _dtc=$(tr '\000' ' ' 2>/dev/null </proc/device-tree/compatible)
  case $_dtc in *linux,dummy-virt*) vm_sig "device-tree 'linux,dummy-virt' (QEMU/ARM の仮想マシン)" qemu ;; esac
  if [ -n "$_dtm" ] && [ -z "$VM" ] && [ -z "$HV_FLAG" ]; then HW_PHYS=${HW_PHYS:-$_dtm}; phys_sig "device-tree: '$_dtm'"; fi
  CHASSIS=$(chassis_name "$D_CHT")
  case $D_CHT in 17|23|28|29) [ -z "$VM" ] && [ -z "$HV_FLAG" ] && phys_sig "SMBIOS のシャーシタイプ $D_CHT ($CHASSIS)" ;; esac

  # --- アーキテクチャのエミュレーション (QEMU user-mode、Rosetta、box64) ---
  _cvend=$(printf '%s\n' "$CPUINFO" | awk '/^vendor_id/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
  case $K_MACH in
    aarch64|arm*|riscv*|ppc*|s390*|mips*)
      case $_cvend in GenuineIntel|AuthenticAMD|HygonGenuine) EMU="x86 CPU ($_cvend) 上でエミュレートされた $K_MACH バイナリ: QEMU user-mode" ;; esac ;;
    x86_64|i?86)
      case $CPUINFO in *"CPU implementer"*) EMU="ARM CPU 上で変換実行される x86 バイナリ (Rosetta/QEMU/box64)" ;; esac ;;
  esac
  _bf=''
  for _b in /proc/sys/fs/binfmt_misc/*; do
    [ -e "$_b" ] || continue
    case ${_b##*/} in register|status) continue ;; esac
    _bf="$_bf ${_b##*/}"
  done
  [ -n "$EMU" ] && finding ATENCAO "アーキテクチャのエミュレーション: $EMU。性能が大きく低下し、一部の命令が使えない可能性がある。"

  # --- 判定 ---
  if [ "$CT_SCORE" -ge 5 ]; then CT=${CT_ENG:-特定不能}; CT_CONF=高
  elif [ "$CT_SCORE" -ge 3 ]; then CT=${CT_ENG:-特定不能}; CT_CONF=中
  fi
  [ -n "$CT" ] && [ -n "$K8S" ] && [ "$CT" != kubernetes ] && CT="$CT (Kubernetes)"
  if [ -n "$VM" ] || [ -n "$HV_FLAG" ]; then
    VM_DESC=${VM:-ハイパーバイザー特定不能}
    [ -n "$VM_DETAIL" ] && VM_DESC="$VM_DETAIL [$VM_DESC]"
    [ -n "$CLOUD" ] && VM_DESC="$VM_DESC ($CLOUD 上)"
  fi
  [ -n "$CT" ] && chain_add "コンテナ $CT${CT_ID:+ [$(printf '%.12s' "$CT_ID")]}"
  [ -n "$CHROOT" ] && chain_add "chroot"
  [ -n "$SANDBOX" ] && [ "$SANDBOX" != gVisor ] && chain_add "サンドボックス $SANDBOX"
  [ -n "$WSL" ] && chain_add "WSL$WSL"
  if [ "$SANDBOX" = gVisor ]; then chain_add "gVisor より下のレイヤーは観測できない"
  elif [ -n "$VM_DESC" ]; then chain_add "VM $VM_DESC"
  elif [ -n "$CLOUD" ]; then chain_add "$CLOUD (ハイパーバイザーが見えない: ベアメタルインスタンス?)"
  elif [ -n "$HW_PHYS" ]; then chain_add "ベアメタル: $HW_PHYS"
  else chain_add "ハードウェア特定不能 (読み取れる DMI/device-tree なし)"
  fi
  if [ -n "$WSL" ]; then
    HOST_OS="Windows${WIN_VER:+ $WIN_VER} (Linux は WSL$WSL の軽量 VM 内で動作)"; HOST_CONF=高
  elif [ "$SANDBOX" = gVisor ]; then
    HOST_OS="観測不能: gVisor がシステムコールを横取りし、架空のカーネルを見せている"; HOST_CONF=該当なし
  elif [ -n "$CT" ]; then
    HOST_OS="$KV_INFER (コンテナがホストと共有するカーネルのシグネチャから推定)"; HOST_CONF=中
    [ -n "$VM_DESC" ] && HOST_OS="$HOST_OS。さらにそのホスト自体も VM ($VM_DESC)"
    case $KV_INFER in 不明*) HOST_CONF=低 ;; esac
  elif [ -n "$VM_DESC" ]; then
    HOST_OS="$OS_PRETTY がこの VM の実 OS。物理ホスト (ハイパーバイザー) の OS はここからは観測できない"; HOST_CONF=高
  else
    HOST_OS="$OS_PRETTY (コンテナも VM も未検出: ユーザーランドとカーネルはこのマシン自身のもの)"; HOST_CONF=高
  fi
  if [ -n "$SDV_C" ] && [ "$SDV_C" != none ] && [ -z "$CT" ] && [ -z "$WSL" ]; then
    finding INFO "systemd-detect-virt -c は '$SDV_C' と応答するが、根拠を総合するとコンテナとは言えない (スコア $CT_SCORE): 元イメージのマーカーが残っている可能性が高い。"
  fi

  if [ -n "$CT" ]; then _ctd="$CT (確信度 $CT_CONF; スコア $CT_SCORE)"
  elif [ "$CT_SCORE" -gt 0 ]; then _ctd="なし (スコア $CT_SCORE < 3: 弱い兆候のみ)"
  else _ctd="未検出 (スコア $CT_SCORE)"
  fi
  kv cadeia "隔離の階層" "$ISO_CHAIN"
  kv so_real "ホストの実 OS (推定)" "$HOST_OS"
  kv confianca "推定の確信度" "$HOST_CONF"
  kv container "コンテナ" "$_ctd"
  kvo container_id "コンテナ ID" "$CT_ID"
  kvo k8s_ns "Kubernetes の名前空間" "$K8S_NS"
  [ -n "$K8S" ] && kv k8s_pod "Pod (ホスト名)" "$HOST_N"
  kv virtualizacao "仮想化" "${VM_DESC:-未検出}"
  kvo nuvem "クラウド事業者 (DMI)" "$CLOUD"
  kvo sandbox "サンドボックス" "$SANDBOX"
  kvo emulacao "アーキテクチャのエミュレーション" "$EMU"
  kvo binfmt "登録済みの binfmt_misc" "${_bf# }"
  kvo sdv "systemd-detect-virt" "${SDV_C:+container=$SDV_C }${SDV_V:+vm=$SDV_V}"
  if [ "$NO_DMI" = 1 ]; then
    kv dmi "DMI/SMBIOS" "なし (ARM、microVM、/sys のないコンテナでは一般的)"
  else
    kv dmi "DMI: メーカー / 製品" "$D_VEND / $D_PROD${D_PVER:+ ($D_PVER)}"
    kvo dmi_placa "DMI: マザーボード" "${D_BVEND:+$D_BVEND / $D_BNAME}"
    kvo firmware "ファームウェア" "${D_BIOSV:+$D_BIOSV $D_BIOSVER${D_BIOSDATE:+ ($D_BIOSDATE)}}"
    kvo chassi "シャーシ (SMBIOS)" "$CHASSIS"
  fi
  kvo devicetree "Device tree (モデル)" "$_dtm"
  if [ -d /sys/firmware/efi ]; then _boot=UEFI; else _boot="UEFI なし (レガシー BIOS またはカーネルの直接起動)"; fi
  _sb=$(secure_boot)
  kv boot "起動モード" "$_boot${_sb:+; Secure Boot $_sb}"
  kvo lockdown "カーネル lockdown" "$(rd /sys/kernel/security/lockdown | sed -n 's/.*\[\([a-z]*\)\].*/\1/p')"
  if [ -e /dev/kvm ]; then
    _kvm="可能 (/dev/kvm あり"
    if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then _kvm="$_kvm、アクセス可)"; else _kvm="$_kvm、アクセス不可)"; fi
  else _kvm=不可
  fi
  kv pode_vm "VM のホスト可否 (KVM)" "$_kvm"
  blk evid_container "コンテナの根拠 [重み]" "$CT_EV"
  blk evid_vm "仮想化/ハードウェアの根拠" "$VM_EV"
  endsec
}

# =============================================================================
# 4. 権限
# =============================================================================
CAPNAMES="chown dac_override dac_read_search fowner fsetid kill setgid setuid setpcap linux_immutable net_bind_service net_broadcast net_admin net_raw ipc_lock ipc_owner sys_module sys_rawio sys_chroot sys_ptrace sys_pacct sys_admin sys_boot sys_nice sys_resource sys_time sys_tty_config mknod lease audit_write audit_control setfcap mac_override mac_admin syslog wake_alarm block_suspend audit_read perfmon bpf checkpoint_restore"

cap_decode() {  # /proc/PID/status の 16 進マスク -> 名前 (ビット 0..40)
  _ch=$(lower "$1")
  case $_ch in ''|*[!0-9a-f]*) return 0 ;; esac
  while [ ${#_ch} -lt 16 ]; do _ch="0$_ch"; done
  while [ ${#_ch} -gt 16 ]; do _ch=${_ch#?}; done
  # 32 ビットずつ 2 分割: 32 ビット算術のシェル (mksh) でも安全
  _chi=$(printf '%d' "0x${_ch%????????}")
  _clo=$(printf '%d' "0x${_ch#????????}")
  _cidx=0 _cres=''
  for _cn in $CAPNAMES; do
    if [ "$_cidx" -lt 32 ]; then _cbit=$(( (_clo >> _cidx) & 1 )); else _cbit=$(( (_chi >> (_cidx - 32)) & 1 )); fi
    [ "$_cbit" = 1 ] && _cres="$_cres cap_$_cn"
    _cidx=$(( _cidx + 1 ))
  done
  printf '%s' "${_cres# }"
}

full_mask() {  # 最後のケーパビリティ番号 -> 16 桁 16 進の全ビットマスク
  isnum "$1" || return 0
  [ "$1" -ge 32 ] || return 0
  printf '%08xffffffff' $(( (1 << ($1 - 31)) - 1 ))
}

cap_summary() {  # 16進 名前 全ビットマスク 最終番号
  _sl=$(lower "$1")
  case $_sl in
    ''|-) return 0 ;;
    0000000000000000) printf 'なし' ;;
    "$3") printf 'すべて (%s)' "$(( $4 + 1 ))" ;;
    *)
      _sn=$(printf '%s' "$2" | wc -w | tr -d ' ')
      if [ "$_sn" -gt 20 ]; then
        _smiss='' _sidx=0
        for _cn in $CAPNAMES; do
          [ "$_sidx" -le "$4" ] || break
          case " $2 " in *" cap_$_cn "*) ;; *) _smiss="$_smiss cap_$_cn" ;; esac
          _sidx=$(( _sidx + 1 ))
        done
        printf '%s/%s; 欠けているもの:%s' "$_sn" "$(( $4 + 1 ))" "${_smiss:- なし}"
      else
        printf '%s/%s: %s' "$_sn" "$(( $4 + 1 ))" "$2"
      fi ;;
  esac
}

power_add() { POWER="${POWER:+$POWER; }$1"; }

mnt_of() {  # パス -> それを含むマウントの "マウントポイント fstype オプション,スーパーブロックオプション"
  printf '%s\n' "$MOUNTINFO" | awk -v p="$1" '
    { mp = $5
      if (mp == "/" || p == mp || index(p, mp "/") == 1) {
        if (length(mp) >= best) {
          best = length(mp); t = ""; so = ""
          for (i = 7; i <= NF; i++) if ($i == "-") { t = $(i + 1); so = $(i + 3); break }
          r = mp " " t " " $6 "," so
        }
      }
    }
    END { print r }'
}

probe_priv() {
  sec privilegios "権限: このユーザーにできること"
  PRIV_CLASS='' SUDO_LVL='' ROOT_EQ='' ROOTISH_SOCK='' POWER='' PRIVILEGED_CT=''
  if [ "$IS_ROOT" = 1 ]; then
    if [ "$USERNS" = 1 ]; then
      _hu=$(printf '%s' "$UIDMAP" | awk '$1 == 0 { print $2 }')
      PRIV_CLASS="ユーザー名前空間の中だけの root (ここでの uid 0 = ホスト上の uid ${_hu:-?})"
    elif [ -n "$CT" ] && [ "$OS_FAMILY" = bsd ]; then
      PRIV_CLASS="jail の root: uid 0 だがカーネルにより制限 (モジュールのロード不可、securelevel の変更不可、jail の外は見えない)"
    elif [ -n "$CT" ]; then
      PRIV_CLASS="コンテナ内の root、ユーザー名前空間なし (ホストと同じ uid 0)"
    else
      PRIV_CLASS="真のスーパーユーザー (初期名前空間の uid 0)"
    fi
  fi

  # --- sudo: -n なら決してパスワードを求めない。一覧の取得は認証ログに記録が残りうる ---
  _rules=''
  if [ "$IS_ROOT" = 1 ]; then _sudo="不要 (すでに root)"
  elif ! have sudo; then _sudo="sudo 未インストール"; SUDO_LVL=none
  elif [ "$WANT_SUDO" = 0 ]; then _sudo="未確認 (--no-sudo)"
  else
    _so=$(tmo sudo -n -l 2>&1)
    case $_so in
      *"may run the following"*)
        _rules=$(printf '%s\n' "$_so" | sed -n '/may run the following/,$p' | sed '1d' | sed 's/^[[:space:]]*//' | awk 'NF')
        case $_rules in
          *"NOPASSWD: ALL"*|*"NOPASSWD:ALL"*) _sudo="無制限、パスワード不要 (NOPASSWD: ALL)"; SUDO_LVL=total_sem_senha ;;
          *") ALL"*) _sudo="無制限、パスワード必要"; SUDO_LVL=total ;;
          *) _sudo="特定のコマンドに限定"; SUDO_LVL=restrito ;;
        esac ;;
      *"password is required"*) _sudo="ルールの一覧表示にもパスワードが必要 (権限そのものは不明)"; SUDO_LVL=senha ;;
      *"may not run sudo"*|*"not in the sudoers"*|*"not allowed"*) _sudo="sudo の権限なし"; SUDO_LVL=none ;;
      *"no new privileges"*|*"effective uid is not 0"*) _sudo="このプロセスからは使えない (no_new_privs、または setuid のない sudo)"; SUDO_LVL=none ;;
      *) _sudo="判定不能: $(printf '%s\n' "$_so" | head -n1)"; SUDO_LVL=indeterminado ;;
    esac
  fi
  kv sudo "sudo" "$_sudo"
  [ -n "$_rules" ] && blk sudo_regras "sudo のルール (sudo -n -l)" "$_rules"
  if have doas && [ "$IS_ROOT" = 0 ]; then
    if [ -r /etc/doas.conf ]; then
      kvo doas "doas (ルール)" "$(grep -v '^[[:space:]]*#' /etc/doas.conf 2>/dev/null | awk 'NF' | head -n5 | tr '\n' ';')"
    else
      kv doas "doas" "インストール済み (ルールは読み取り不可)"
    fi
  fi

  # --- 強い力を持つグループ (いくつかは事実上の root) ---
  for _g in $U_GROUPS; do
    case $_g in
      docker) power_add "docker: ホストの root と同等 (コンテナで / をマウントできる)"; ROOT_EQ="${ROOT_EQ:+$ROOT_EQ, }docker" ;;
      lxd|incus-admin) power_add "$_g: root と同等 (特権コンテナ)"; ROOT_EQ="${ROOT_EQ:+$ROOT_EQ, }$_g" ;;
      disk) power_add "disk: ディスクの生の読み書き (root と同等)"; ROOT_EQ="${ROOT_EQ:+$ROOT_EQ, }disk" ;;
      microk8s) power_add "microk8s: ローカルクラスターを管理 (ほぼ root)"; ROOT_EQ="${ROOT_EQ:+$ROOT_EQ, }microk8s" ;;
      libvirt|libvirt-qemu) power_add "$_g: VM とそのディスクを制御" ;;
      sudo|admin) power_add "$_g: sudo の対象になりうる" ;;
      wheel)
        if [ "$OS_FAMILY" = bsd ]; then power_add "wheel: su で root になれる (BSD)"
        else power_add "wheel: sudo の対象になりうる"; fi ;;
      operator) [ "$OS_FAMILY" = bsd ] && power_add "operator: BSD でディスクを生で読める (任意のファイルを読める)" ;;
      shadow) power_add "shadow: パスワードハッシュを読める" ;;
      adm|systemd-journal) power_add "$_g: システムログを読める" ;;
      root) power_add "root (gid 0): root グループのファイル" ;;
      kvm) power_add "kvm: /dev/kvm を使える" ;;
      video|render) power_add "$_g: GPU (DRM) にアクセスできる" ;;
    esac
  done
  kv grupos_poder "特別な力を持つグループ" "${POWER:-なし}"
  if [ -n "$ROOT_EQ" ] && [ "$IS_ROOT" = 0 ]; then
    finding ALTO "グループ $ROOT_EQ: 実質的にホストの root と同等。このアカウントは root として扱うこと。"
  fi

  # --- ケーパビリティ、seccomp、no_new_privs ---
  if [ -r "$SELF/status" ]; then
    _st=$(awk '/^CapEff:/ { e = $2 } /^CapPrm:/ { p = $2 } /^CapBnd:/ { b = $2 } /^CapAmb:/ { a = $2 }
               /^NoNewPrivs:/ { n = $2 } /^Seccomp:/ { s = $2 } /^Seccomp_filters:/ { f = $2 }
               END { printf "%s %s %s %s %s %s %s", (e == "" ? "-" : e), (p == "" ? "-" : p), (b == "" ? "-" : b),
                     (a == "" ? "-" : a), (n == "" ? "-" : n), (s == "" ? "-" : s), (f == "" ? "-" : f) }' "$SELF/status")
    read -r _cef _cpr _cbn _cam _nnp _sec _secf <<EOF
$_st
EOF
    _last=$(rd /proc/sys/kernel/cap_last_cap)
    isnum "$_last" || _last=40
    _full=$(full_mask "$_last")
    _effn=$(cap_decode "$_cef")
    _bndn=$(cap_decode "$_cbn")
    _usn=''
    [ "$USERNS" = 1 ] && _usn=" [ユーザー名前空間内でのみ有効。ホストには及ばない]"
    kv cap_ef "実効ケーパビリティ" "$(cap_summary "$_cef" "$_effn" "$_full" "$_last")$_usn"
    kv cap_bnd "Bounding set (取得しうる上限)" "$(cap_summary "$_cbn" "$_bndn" "$_full" "$_last")"
    kvo cap_amb "Ambient ケーパビリティ" "$(cap_decode "$_cam")"
    HI_CAPS=''
    for _c in $_effn; do
      case $_c in
        cap_sys_admin|cap_sys_ptrace|cap_sys_module|cap_dac_read_search|cap_sys_rawio|cap_net_admin|\
        cap_bpf|cap_sys_boot|cap_mac_admin|cap_mac_override|cap_syslog|cap_perfmon) HI_CAPS="$HI_CAPS $_c" ;;
      esac
    done
    kvo cap_alto "影響の大きいケーパビリティ" "${HI_CAPS# }"
    if [ -n "$CT" ]; then
      if [ -n "$_full" ] && [ "$(lower "$_cbn")" = "$_full" ]; then
        PRIVILEGED_CT=1
        finding ALTO "コンテナのケーパビリティ bounding set が完全 (--privileged と同じ): 隔離が弱く、ホストへのエスケープが現実的に可能。"
      else
        case " $_bndn " in *" cap_sys_admin "*)
          PRIVILEGED_CT=1
          finding ALTO "コンテナの bounding set に CAP_SYS_ADMIN: ほぼ --privileged 相当。隔離は LSM/seccomp だけが頼り。" ;;
        esac
      fi
    fi
    case $_sec in 0) _sect=無効 ;; 1) _sect=strict ;; 2) _sect="フィルター有効 (フィルター $_secf 個)" ;; *) _sect='' ;; esac
    kv seccomp "Seccomp" "$_sect"
    case $_nnp in 1) _nnpt="有効: setuid (sudo、su、ping) では権限が昇格しない" ;; 0) _nnpt=無効 ;; *) _nnpt='' ;; esac
    kv no_new_privs "no_new_privs" "$_nnpt"
    if [ "$_nnp" = 1 ] && [ "$IS_ROOT" = 0 ]; then
      finding INFO "no_new_privs=1: このプロセスからは sudo/su が機能しない (setuid は無視される)。"
    fi
  fi

  # --- LSM: SELinux / AppArmor (Linux にしかない) ---
  [ "$OS_FAMILY" = linux ] && kvo lsm "有効な LSM" "$(rd /sys/kernel/security/lsm)"
  _attr=$(rdz "$SELF/attr/current")
  [ -n "$_attr" ] || _attr=$(rdz "$SELF/attr/apparmor/current")
  kvo lsm_ctx "プロセスの LSM コンテキスト" "$_attr"
  if [ "$OS_FAMILY" != linux ]; then :
  elif [ -r /sys/fs/selinux/enforce ]; then
    case $(rd /sys/fs/selinux/enforce) in 1) _se=enforcing ;; 0) _se=permissive ;; *) _se='?' ;; esac
    kv selinux "SELinux" "$_se"
    [ "$_se" = enforcing ] && finding INFO "SELinux が enforcing: コンテナのバインドマウントにはラベル (:z/:Z) が、標準外のポートには semanage が必要。"
  elif have getenforce; then
    kvo selinux "SELinux" "$(tmo getenforce 2>/dev/null)"
  fi
  _aa=''
  [ "$OS_FAMILY" = linux ] && _aa=$(rd /sys/module/apparmor/parameters/enabled)
  case $_aa in Y) kv apparmor "AppArmor" "有効" ;; N) kv apparmor "AppArmor" "無効" ;; esac

  # --- 書き込み・実行できる場所 ---
  _wr='' _nw=''
  for _d in "$U_HOME" "$(pwd)" /tmp /var/tmp /dev/shm /usr/local/bin /opt /etc; do
    [ -n "$_d" ] && [ -d "$_d" ] || continue
    case " $_wr $_nw " in *" $_d "*) continue ;; esac
    if [ -w "$_d" ]; then _wr="$_wr $_d"; else _nw="$_nw $_d"; fi
  done
  kv gravaveis "書き込み可能なディレクトリ" "${_wr# }"
  kvo nao_gravaveis "書き込み不可" "${_nw# }"
  _ne=''
  for _d in /tmp /var/tmp /dev/shm "$U_HOME"; do
    [ -n "$_d" ] && [ -d "$_d" ] || continue
    _mo=$(mnt_of "$_d")
    case ",${_mo##* }," in *,noexec,*) _ne="$_ne $_d" ;; esac
  done
  kvo noexec "noexec でマウント" "${_ne# }"
  case " $_ne " in *" /tmp "*) finding ATENCAO "/tmp が noexec でマウントされている: /tmp から実行するインストーラーやスクリプトは失敗する。" ;; esac
  if [ -n "$U_HOME" ] && [ "$U_HOME" != / ]; then
    case " $_ne " in *" $U_HOME "*) finding ATENCAO "ホーム ($U_HOME) が noexec のマウント上にある: ローカルのスクリプトやバイナリは実行できない。" ;; esac
  fi
  _ro=$(mnt_of /)
  case ",${_ro##* }," in
    *,sealed,*) finding INFO "macOS の / は署名済みシステムボリューム (SSV) で、設計上読み取り専用。書き込み可能なデータは /System/Volumes/Data にある。" ;;
    *,ro,*) finding ATENCAO "ルートファイルシステムが読み取り専用でマウントされている。" ;;
  esac
  if [ "$OS_FAMILY" != linux ]; then
    # shellcheck disable=SC3045  # -n は POSIX ではないが、macOS (bash) と BSD の sh にはある
    _ul=$(ulimit -n 2>/dev/null)
    kvo lim_nofile "nofile 上限 (ulimit -n)" "$_ul"
  fi
  if [ -r "$SELF/limits" ]; then
    kvo lim_nofile "nofile 上限 (soft/hard)" "$(awk '/^Max open files/ { print $4 " / " $5 }' "$SELF/limits")"
    kvo lim_nproc "プロセス数の上限 (soft/hard)" "$(awk '/^Max processes/ { print $3 " / " $4 }' "$SELF/limits")"
  fi

  # --- デーモンのソケット: rootful デーモンへの書き込みアクセス = root ---
  _socks=''
  for _s in /run/docker.sock /var/run/docker.sock /run/podman/podman.sock /run/containerd/containerd.sock \
            /run/k3s/containerd/containerd.sock /var/run/crio/crio.sock \
            "/run/user/$U_UID/docker.sock" "/run/user/$U_UID/podman/podman.sock" \
            "${HOME:-/nonexistent}/.docker/run/docker.sock" "${HOME:-/nonexistent}/.colima/default/docker.sock" \
            "${HOME:-/nonexistent}/.orbstack/run/docker.sock" "${HOME:-/nonexistent}/.rd/docker.sock"; do
    [ -S "$_s" ] || continue
    case $_s in /var/run/*) [ -L /var/run ] && [ -S "/run/${_s#/var/run/}" ] && continue ;; esac
    if [ -r "$_s" ] && [ -w "$_s" ]; then _acc=アクセス可; else _acc="アクセス不可"; fi
    case $_s in /run/user/*) _kind="rootless: 権限 = 自分のユーザー" ;; *) _kind="rootful: アクセス = root と同等" ;; esac
    # macOS: デーモンは Linux VM 内で動く。ソケットが与えるのは VM 内での root と、Mac の共有
    # フォルダーへの自ユーザー権限でのアクセス — Mac 上の root ではない
    [ "$OS_FAMILY" = darwin ] && _kind="Linux VM (Docker Desktop/Colima/OrbStack): VM 内では root、Mac 上では自分のユーザーの権限のみ"
    _socks="$_socks$_s ($_acc; $_kind)$NL"
    if [ "$_acc" = アクセス可 ] && [ "$OS_FAMILY" = linux ]; then case $_s in /run/user/*) ;; *) ROOTISH_SOCK=$_s ;; esac; fi
  done
  if [ -n "$_socks" ]; then blk sockets "コンテナランタイムのソケット" "$_socks"; else kv sockets "コンテナランタイムのソケット" "見つからない"; fi
  if [ -n "$ROOTISH_SOCK" ] && [ -n "$CT" ]; then
    finding ALTO "ソケット $ROOTISH_SOCK にコンテナの「内側」からアクセスできる: ホストへのエスケープは容易 (例: docker run -v /:/host)。"
  elif [ -n "$ROOTISH_SOCK" ] && [ "$IS_ROOT" = 0 ]; then
    # docker グループ経由のアクセスは報告済み: 同じ仕組みなので重複させない
    case "$ROOTISH_SOCK:$ROOT_EQ" in
      *docker.sock:*docker*) ROOTISH_SOCK='' ;;
      *) finding ALTO "ソケット $ROOTISH_SOCK に書き込める: rootful デーモンと通信できる者は、ホストを root として制御できる。" ;;
    esac
  fi
  if [ -r /var/run/secrets/kubernetes.io/serviceaccount/token ]; then
    kv k8s_token "ServiceAccount トークン" "読み取り可 (内容は非表示)"
    finding INFO "Kubernetes の ServiceAccount トークンが読み取れる: この Pod はそのアカウントの RBAC でクラスターの API を呼び出せる。"
  fi
  if [ -r /etc/shadow ]; then _shd=可; else _shd=不可; fi
  [ "$OS_FAMILY" = linux ] && kv shadow "/etc/shadow の読み取り" "$_shd"
  if [ "$OS_FAMILY" = darwin ]; then
    have csrutil && kvo sip "SIP (System Integrity Protection)" "$(tmo csrutil status 2>/dev/null | sed -n 's/.*status: *//p' | sed 's/\.$//')"
    have spctl && kvo gatekeeper "Gatekeeper" "$(tmo spctl --status 2>/dev/null | head -n1)"
    have fdesetup && kvo filevault "FileVault" "$(tmo fdesetup status 2>/dev/null | head -n1)"
  elif [ "$OS_FAMILY" = bsd ]; then
    _sl=$(sc kern.securelevel)
    case $_sl in
      -1) kv securelevel "kern.securelevel" "-1 (非セキュア: root は immutable フラグの変更も含め何でもできる)" ;;
      0) kv securelevel "kern.securelevel" "0 (起動時の非セキュアモード)" ;;
      1|2|3) kv securelevel "kern.securelevel" "$_sl (immutable フラグの変更とモジュールのロードは root でも禁止)" ;;
      *) kvo securelevel "kern.securelevel" "$_sl" ;;
    esac
  fi

  if [ "$IS_ROOT" = 0 ]; then
    PRIV_CLASS="一般ユーザー"
    case $SUDO_LVL in
      total_sem_senha) PRIV_CLASS="$PRIV_CLASS + 無制限の sudo、パスワード不要 (root と同等)" ;;
      total) PRIV_CLASS="$PRIV_CLASS + 無制限の sudo (パスワード必要)" ;;
      restrito) PRIV_CLASS="$PRIV_CLASS + 制限付きの sudo" ;;
      senha)
        case " $U_GROUPS " in
          *" sudo "*|*" wheel "*|*" admin "*) PRIV_CLASS="$PRIV_CLASS; パスワード付きの sudo が使える可能性が高い (sudo 系グループに所属)" ;;
          *) PRIV_CLASS="$PRIV_CLASS; sudo がパスワードを要求 (権限は不明)" ;;
        esac ;;
      none) PRIV_CLASS="$PRIV_CLASS、sudo なし" ;;
      '') [ "$WANT_SUDO" = 0 ] && PRIV_CLASS="$PRIV_CLASS; sudo 未確認 (--no-sudo)" ;;
    esac
    [ -n "$ROOT_EQ" ] && PRIV_CLASS="$PRIV_CLASS; グループ $ROOT_EQ 経由で root と同等"
    [ -n "$ROOTISH_SOCK" ] && PRIV_CLASS="$PRIV_CLASS; $ROOTISH_SOCK 経由で root と同等"
  fi
  [ -n "$PRIVILEGED_CT" ] && PRIV_CLASS="$PRIV_CLASS; 特権コンテナ"
  kv classe "分類" "$PRIV_CLASS"
  endsec
}

# =============================================================================
# 5. ハードウェア: アーキテクチャ、CPU、メモリ (cgroups 下の実効値)、GPU
# =============================================================================
arm_impl() {
  case $1 in
    0x41) printf 'ARM' ;; 0x42) printf 'Broadcom' ;; 0x43) printf 'Cavium' ;; 0x46) printf 'Fujitsu' ;;
    0x48) printf 'HiSilicon' ;; 0x4e) printf 'NVIDIA' ;; 0x50) printf 'APM' ;; 0x51) printf 'Qualcomm' ;;
    0x53) printf 'Samsung' ;; 0x56) printf 'Marvell' ;; 0x61) printf 'Apple' ;; 0x69) printf 'Intel' ;;
    0xc0) printf 'Ampere' ;; *) printf '%s' "$1" ;;
  esac
}
arm_part() {
  case $1 in
    0xd03) printf 'Cortex-A53' ;; 0xd04) printf 'Cortex-A35' ;; 0xd05) printf 'Cortex-A55' ;;
    0xd07) printf 'Cortex-A57' ;; 0xd08) printf 'Cortex-A72' ;; 0xd09) printf 'Cortex-A73' ;;
    0xd0a) printf 'Cortex-A75' ;; 0xd0b) printf 'Cortex-A76' ;; 0xd0c) printf 'Neoverse-N1' ;;
    0xd0d) printf 'Cortex-A77' ;; 0xd40) printf 'Neoverse-V1' ;; 0xd41) printf 'Cortex-A78' ;;
    0xd44) printf 'Cortex-X1' ;; 0xd46) printf 'Cortex-A510' ;; 0xd47) printf 'Cortex-A710' ;;
    0xd48) printf 'Cortex-X2' ;; 0xd49) printf 'Neoverse-N2' ;; 0xd4f) printf 'Neoverse-V2' ;;
    *) printf 'part %s' "$1" ;;
  esac
}

elf_arch() {  # ELF バイナリ -> "アーキテクチャ ビット数"。ヘッダーから読む (カーネルに依存しない)
  _eb=$(od -An -tu1 -N20 "$1" 2>/dev/null | tr -s ' \n' '  ')
  # shellcheck disable=SC2086  # 単語分割は意図的: ヘッダーのバイト列
  set -- $_eb
  [ $# -ge 20 ] && [ "$1" = 127 ] && [ "$2" = 69 ] && [ "$3" = 76 ] && [ "$4" = 70 ] || return 0
  _ecls=$5
  if [ "$6" = 1 ]; then _em=$(( ${19} + ${20} * 256 )); else _em=$(( ${19} * 256 + ${20} )); fi
  case $_em in
    3) _ea=i386 ;; 62) _ea=x86_64 ;; 183) _ea=aarch64 ;; 40) _ea=arm ;; 243) _ea=riscv ;;
    21) _ea=ppc64 ;; 22) _ea=s390 ;; 8) _ea=mips ;; 258) _ea=loongarch ;; *) _ea="e_machine=$_em" ;;
  esac
  case $_ecls in 1) printf '%s 32' "$_ea" ;; 2) printf '%s 64' "$_ea" ;; esac
}

x86_level_flags() {  # /proc/cpuinfo から x86-64 psABI レベルを判定
  if ! { hasf cx16 && hasf lahf_lm && hasf popcnt && hasf sse4_1 && hasf sse4_2 && hasf ssse3; }; then printf 'x86-64 (v1)'; return; fi
  if ! { hasf avx && hasf avx2 && hasf bmi1 && hasf bmi2 && hasf f16c && hasf fma && hasf abm && hasf movbe && hasf xsave; }; then printf 'x86-64-v2'; return; fi
  if hasf avx512f && hasf avx512bw && hasf avx512cd && hasf avx512dq && hasf avx512vl; then printf 'x86-64-v4'; else printf 'x86-64-v3'; fi
}

pci_vendor() {
  case $1 in
    0x10de) printf 'NVIDIA' ;; 0x1002) printf 'AMD' ;; 0x8086) printf 'Intel' ;; 0x1af4) printf 'virtio' ;;
    0x1234) printf 'QEMU (エミュレートされた VGA)' ;; 0x15ad) printf 'VMware' ;; 0x1414) printf 'Microsoft (Hyper-V)' ;;
    0x1d0f) printf 'Amazon' ;; 0x1ae0) printf 'Google' ;; 0x1da3) printf 'Habana (Intel Gaudi)' ;;
    0x102b) printf 'Matrox' ;; 0x1a03) printf 'ASPEED (BMC)' ;; *) printf '%s' "$1" ;;
  esac
}

cg_dir() {  # マウントポイント ルート パス -> プロセスの cgroup ディレクトリ
  _cr=$2
  [ "$_cr" = / ] && _cr=''
  _crel=${3#"$_cr"}
  _cdd="$1$_crel"
  printf '%s' "${_cdd%/}"
}

cg_walk() {  # マウントポイント ルート パス ファイル -> マウントのルートまで遡った最小の数値制限
  _wm=$1
  _wd=$(cg_dir "$1" "$2" "$3")
  _wmin=''
  while [ -n "$_wd" ]; do
    _wv=$(rd "$_wd/$4")
    if isnum "$_wv"; then
      if [ -z "$_wmin" ] || num_lt "$_wv" "$_wmin"; then _wmin=$_wv; fi
    fi
    [ "$_wd" = "$_wm" ] && break
    _wd=${_wd%/*}
    case $_wd in "$_wm"|"$_wm"/*) ;; *) break ;; esac
  done
  printf '%s' "$_wmin"
}

cg_cpu_walk() {  # マウントポイント ルート パス v1|v2 -> 最小の CPU クォータ (CPU 数換算)
  _qm=$1
  _qd=$(cg_dir "$1" "$2" "$3")
  _qmin=''
  while [ -n "$_qd" ]; do
    if [ "$4" = v2 ]; then
      _qcm=$(rd "$_qd/cpu.max"); _qq=${_qcm%% *}; _qp=${_qcm##* }
    else
      _qq=$(rd "$_qd/cpu.cfs_quota_us"); _qp=$(rd "$_qd/cpu.cfs_period_us")
    fi
    if isnum "$_qq" && isnum "$_qp" && [ "$_qp" != 0 ]; then
      _qc=$(awk -v q="$_qq" -v p="$_qp" 'BEGIN { printf "%.2f", q / p }')
      if [ -z "$_qmin" ] || num_lt "$_qc" "$_qmin"; then _qmin=$_qc; fi
    fi
    [ "$_qd" = "$_qm" ] && break
    _qd=${_qd%/*}
    case $_qd in "$_qm"|"$_qm"/*) ;; *) break ;; esac
  done
  printf '%s' "$_qmin"
}

cg1_mount() {  # v1 コントローラー -> "マウントポイント ルート"
  printf '%s\n' "$MOUNTINFO" | awk -v c="$1" '{ for (i = 7; i <= NF; i++) if ($i == "-") {
    if ($(i + 1) == "cgroup" && ("," $(i + 3) ",") ~ ("," c ",")) { print $5 " " $4; exit } break } }'
}
cg1_path() { printf '%s\n' "$CG_SELF" | awk -F: -v c="$1" '("," $2 ",") ~ ("," c ",") { print $3; exit }'; }

cg_collect() {
  CG_VER='' CG_MEM='' CG_CPU='' CG_PIDS='' CG_CPUSET=''
  [ "$OS_KERNEL" = Linux ] || return 0
  _m2=$(printf '%s\n' "$MOUNTINFO" | awk '{ for (i = 7; i <= NF; i++) if ($i == "-") { if ($(i + 1) == "cgroup2") { print $5 " " $4; exit } break } }')
  _h1=$(printf '%s\n' "$MOUNTINFO" | awk '{ for (i = 7; i <= NF; i++) if ($i == "-") { if ($(i + 1) == "cgroup") { print 1; exit } break } }')
  if [ -n "$_m2" ] && [ -n "$_h1" ]; then CG_VER="ハイブリッド (v1 + v2)"
  elif [ -n "$_m2" ]; then CG_VER=v2
  elif [ -n "$_h1" ]; then CG_VER=v1
  fi
  if [ "$CG_VER" = v2 ]; then
    _p2=$(printf '%s\n' "$CG_SELF" | sed -n 's/^0::\(.*\)$/\1/p' | head -n1)
    _mt2=${_m2%% *}; _rt2=${_m2#* }
    CG_MEM=$(cg_walk "$_mt2" "$_rt2" "$_p2" memory.max)
    CG_PIDS=$(cg_walk "$_mt2" "$_rt2" "$_p2" pids.max)
    CG_CPU=$(cg_cpu_walk "$_mt2" "$_rt2" "$_p2" v2)
    CG_CPUSET=$(rd "$(cg_dir "$_mt2" "$_rt2" "$_p2")/cpuset.cpus.effective")
  elif [ -n "$_h1" ]; then
    _mm=$(cg1_mount memory)
    if [ -n "$_mm" ]; then CG_MEM=$(cg_walk "${_mm%% *}" "${_mm#* }" "$(cg1_path memory)" memory.limit_in_bytes); fi
    # v1 の「無制限」= PAGE_COUNTER_MAX (~2^63): 2^62 以上の値は捨てる
    if [ -n "$CG_MEM" ] && ! num_lt "$CG_MEM" 4611686018427387904; then CG_MEM=''; fi
    _cm=$(cg1_mount cpu)
    if [ -n "$_cm" ]; then CG_CPU=$(cg_cpu_walk "${_cm%% *}" "${_cm#* }" "$(cg1_path cpu)" v1); fi
    _pm=$(cg1_mount pids)
    if [ -n "$_pm" ]; then CG_PIDS=$(cg_walk "${_pm%% *}" "${_pm#* }" "$(cg1_path pids)" pids.max); fi
    _sm=$(cg1_mount cpuset)
    if [ -n "$_sm" ]; then CG_CPUSET=$(rd "$(cg_dir "${_sm%% *}" "${_sm#* }" "$(cg1_path cpuset)")/cpuset.effective_cpus"); fi
  fi
}

probe_hw() {
  sec hardware "アーキテクチャ、CPU、メモリ、アクセラレーター"
  case $K_MACH in
    x86_64|amd64) PLAT=linux/amd64 ;; aarch64|arm64) PLAT=linux/arm64 ;;
    armv7*) PLAT=linux/arm/v7 ;; armv6*) PLAT=linux/arm/v6 ;; i?86) PLAT=linux/386 ;;
    ppc64le) PLAT=linux/ppc64le ;; s390x) PLAT=linux/s390x ;; riscv64) PLAT=linux/riscv64 ;;
    loongarch64) PLAT=linux/loong64 ;; *) PLAT='' ;;
  esac
  _ubits=$(getconf LONG_BIT 2>/dev/null)
  _uarch=''
  case $OS_FAMILY in
    darwin)
      # Rosetta 下では uname -m は x86_64 を返す。hw.optional.arm64 で Apple Silicon と分かる
      _hwa=$K_MACH
      [ "$(sc hw.optional.arm64)" = 1 ] && _hwa=arm64
      case $_hwa in arm64) PLAT=linux/arm64 ;; *) PLAT=linux/amd64 ;; esac
      PLAT="$PLAT (コンテナは Linux VM 内で動作)"
      _uarch=$K_MACH ;;
    bsd)
      _ma=$(sc hw.machine_arch)
      [ -n "$_ma" ] || _ma=$(sc hw.machine)
      PLAT="$(lower "$OS_KERNEL")/${_ma:-$K_MACH} (Linux コンテナは bhyve/vmm の VM 内か互換レイヤー経由でのみ動く)"
      _uarch=${_ma:-$K_MACH} ;;
    linux) ;;
    *) [ -n "$PLAT" ] && PLAT="$PLAT (Linux コンテナは VM 内で動かすことになる)" ;;
  esac
  if [ "$OS_FAMILY" = linux ]; then
    have dpkg && _uarch=$(dpkg --print-architecture 2>/dev/null)
    [ -z "$_uarch" ] && have apk && _uarch=$(apk --print-arch 2>/dev/null)
    [ -z "$_uarch" ] && have rpm && _uarch=$(tmo rpm --eval '%{_arch}' 2>/dev/null)
  fi
  _sx=''
  have readlink && _sx=$(readlink "$SELF/exe" 2>/dev/null)
  _elf=''
  if [ "$OS_FAMILY" = linux ]; then
    _elf=$(elf_arch "${_sx:-/bin/sh}")
    [ -n "$_elf" ] || _elf=$(elf_arch /bin/sh)
  fi
  if [ -n "$_elf" ]; then
    [ -n "$_ubits" ] || _ubits=${_elf##* }
    [ -n "$_uarch" ] || _uarch="${_elf% *} (シェルの ELF ヘッダーより)"
  fi
  USERBITS=$_ubits
  _kma=$K_MACH
  [ "$OS_FAMILY" = darwin ] && [ "${_hwa:-$K_MACH}" != "$K_MACH" ] && _kma="${_hwa} (このプロセスの uname -m は $K_MACH: Rosetta 2)"
  kv arq_kernel "カーネルのアーキテクチャ" "$_kma"
  kv arq_userland "ユーザーランドのアーキテクチャ" "${_uarch:-?} (${_ubits:-?} ビット)"
  kv plataforma "OCI プラットフォーム" "$PLAT"
  case "$K_MACH:$_ubits" in
    aarch64:32|x86_64:32) finding ATENCAO "カーネルは $K_MACH だがユーザーランドは 32 ビット ($_uarch): バイナリとイメージはカーネルではなくユーザーランドに合わせること。" ;;
  esac
  _e=$(printf '\001\000' | od -An -tx2 2>/dev/null | tr -d ' \n')
  case $_e in 0001) ENDIAN=little-endian ;; 0100) ENDIAN=big-endian ;; *) ENDIAN='' ;; esac
  kvo endianness "バイトオーダー" "$ENDIAN"

  CPU_MODEL=$(lscpu_get 'Model name')
  [ -n "$CPU_MODEL" ] || CPU_MODEL=$(printf '%s\n' "$CPUINFO" | awk '/^(model name|Model|Hardware|cpu model|uarch)[ \t]*:/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
  _impl=$(printf '%s\n' "$CPUINFO" | awk '/^CPU implementer/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
  if [ -n "$_impl" ]; then
    _part=$(printf '%s\n' "$CPUINFO" | awk '/^CPU part/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
    _armd=$(arm_impl "$_impl")
    [ "$_impl" = 0x41 ] && _armd="$_armd $(arm_part "$_part")"
    [ -n "$CPU_MODEL" ] || CPU_MODEL=$_armd
    kv cpu_arm "ARM コア (MIDR)" "$_armd (implementer $_impl, part $_part)"
  fi
  [ "$OS_FAMILY" = darwin ] && CPU_MODEL=$(sc machdep.cpu.brand_string)
  [ "$OS_FAMILY" = bsd ] && CPU_MODEL=$(sc hw.model)
  _vendor=$(lscpu_get 'Vendor ID')
  kv cpu_modelo "CPU モデル" "$CPU_MODEL${_vendor:+ ($_vendor)}"
  _online=$(getconf _NPROCESSORS_ONLN 2>/dev/null)
  _np=''
  have nproc && _np=$(nproc 2>/dev/null)
  [ "$OS_FAMILY" = darwin ] && { _np=$(sc hw.logicalcpu); _online=$(sc hw.activecpu); }
  if [ "$OS_FAMILY" = bsd ]; then _np=$(sc hw.ncpuonline); [ -n "$_np" ] || _np=$(sc hw.ncpu); _online=$_np; fi
  _logical=$(printf '%s\n' "$CPUINFO" | grep -c '^processor')
  NCPU=${_np:-${_online:-$_logical}}
  kv cpus "使用可能な CPU (アフィニティ)" "${NCPU:-?}${_online:+ (オンライン $_online 個中)}"
  _sock=$(lscpu_get 'Socket(s)')
  kvo topologia "トポロジー" "${_sock:+$_sock ソケット x $(lscpu_get 'Core(s) per socket') コア x $(lscpu_get 'Thread(s) per core') スレッド}"
  if [ "$OS_FAMILY" = darwin ]; then
    # Apple Silicon: 高性能 (P) コアと高効率 (E) コアの区別 — ワーカー数の見積もりに影響する
    _pp=$(sc hw.perflevel0.physicalcpu); _pe=$(sc hw.perflevel1.physicalcpu)
    _ph=$(sc hw.physicalcpu)
    if isnum "$_pp" && isnum "$_pe"; then kv topologia_apple "物理コア" "$_ph (高性能 ${_pp} + 高効率 ${_pe})"
    else kvo topologia_apple "物理コア" "$_ph"; fi
  fi
  kvo numa "NUMA ノード数" "$(lscpu_get 'NUMA node(s)')"
  kvo l3 "L3 キャッシュ" "$(lscpu_get 'L3 cache')"
  X86LVL=''
  if [ "$OS_FAMILY" != linux ]; then
    case $K_MACH in
      x86_64|amd64)
        case $CPU_FLAGS in *[a-z]*) X86LVL="$(x86_level_flags) (CPU フラグより)"; kv x86_nivel "マイクロアーキテクチャレベル" "$X86LVL" ;; esac ;;
    esac
  elif [ "$K_MACH" = x86_64 ]; then
    for _ld in /lib64/ld-linux-x86-64.so.2 /lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 /lib/ld-linux-x86-64.so.2; do
      [ -x "$_ld" ] || continue
      _lv=$("$_ld" --help 2>/dev/null </dev/null | sed -n 's/^[[:space:]]*\(x86-64-v[0-9]\) (supported.*/\1/p' | head -n1)
      if [ -n "$_lv" ]; then X86LVL="$_lv (glibc-hwcaps)"; break; fi
    done
    [ -n "$X86LVL" ] || X86LVL="$(x86_level_flags) (CPU フラグより)"
    kv x86_nivel "マイクロアーキテクチャレベル" "$X86LVL"
  fi
  _fl=''
  for _f in avx avx2 avx512f avx512_bf16 avx512_vnni amx_tile amx_bf16 aes sha_ni vmx svm asimd sve sve2 sha2 atomics; do
    hasf "$_f" && _fl="$_fl $_f"
  done
  kvo flags "主な命令セット拡張" "${_fl# }"
  if hasf vmx || hasf svm; then
    if hasf vmx; then _vt=VT-x; else _vt=AMD-V; fi
    if [ -n "$HV_FLAG" ]; then _vt="$_vt をこの VM に公開 (ネストされた仮想化が可能)"; fi
    kv virt_hw "ハードウェア仮想化支援" "$_vt"
  fi

  _mt='' _ma='' _swt='' _swf=''
  if [ "$OS_FAMILY" = linux ]; then
    _mt=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null)
    _ma=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null)
    _swt=$(awk '/^SwapTotal:/ { print $2 }' /proc/meminfo 2>/dev/null)
    _swf=$(awk '/^SwapFree:/ { print $2 }' /proc/meminfo 2>/dev/null)
  fi
  _swtxt=''
  case $OS_FAMILY in
    darwin)
      _ms=$(sc hw.memsize)
      isnum "$_ms" && _mt=$(( _ms / 1024 ))
      _swtxt=$(sc vm.swapusage) ;;
    bsd)
      _ms=$(sc hw.physmem64)
      isnum "$_ms" || _ms=$(sc hw.physmem)
      isnum "$_ms" && _mt=$(awk -v b="$_ms" 'BEGIN { printf "%d", b / 1024 }')
      if have swapinfo; then _swtxt=$(tmo swapinfo -k 2>/dev/null | awk 'NR > 1 { t += $2; u += $3 } END { if (t > 0) printf "合計 %d KiB、使用中 %d KiB", t, u }')
      elif have swapctl; then _swtxt=$(tmo swapctl -s -k 2>/dev/null | head -n1)
      fi ;;
  esac
  kv ram "RAM (カーネルから見た値)" "合計 $(hb "$_mt" 1024)${_ma:+; 利用可能 $(hb "$_ma" 1024)}"
  if [ "$OS_FAMILY" = linux ]; then
    if isnum "$_swt" && [ "$_swt" -gt 0 ]; then kv swap "スワップ" "$(hb "$_swt" 1024) (空き $(hb "$_swf" 1024))"; else kv swap "スワップ" "なし"; fi
  else
    kvo swap "スワップ" "$_swtxt"
  fi
  cg_collect
  kvo cgroup "cgroups" "$CG_VER"
  _cgm=''
  [ -n "$CG_MEM" ] && _cgm=$(hb "$CG_MEM")
  kvo cg_mem "メモリ上限 (cgroup)" "$_cgm"
  kvo cg_cpu "CPU クォータ (cgroup)" "${CG_CPU:+$CG_CPU CPU}"
  kvo cg_cpuset "実効 cpuset" "$CG_CPUSET"
  kvo cg_pids "プロセス数の上限 (cgroup)" "$CG_PIDS"
  CPU_EFF_SUM="${NCPU:-?} CPU${CPU_MODEL:+ — $CPU_MODEL}"
  if [ -n "$CG_CPU" ] && isnum "$NCPU" && num_lt "$CG_CPU" "$NCPU"; then
    CPU_EFF_SUM="$CPU_EFF_SUM; cgroup のクォータ: $CG_CPU CPU"
    finding ATENCAO "cgroup の CPU クォータ ($CG_CPU) が可視 CPU 数 ($NCPU) より小さい: nproc や os.cpu_count() は過大評価する。スレッド/ワーカー数はクォータを基準に決めること。"
  fi
  MEM_EFF_SUM=$(hb "$_mt" 1024)
  if [ -n "$CG_MEM" ] && isnum "$_mt" && awk -v l="$CG_MEM" -v t="$_mt" 'BEGIN { exit !(l < t * 1024 * 0.95) }'; then
    MEM_EFF_SUM="$(hb "$CG_MEM") (cgroup の上限。カーネル上は $(hb "$_mt" 1024))"
    finding ATENCAO "cgroup のメモリ上限 ($(hb "$CG_MEM")) が可視 RAM ($(hb "$_mt" 1024)) を下回る: free/top はマシンの RAM を表示するが、OOM killer は cgroup の上限で発動する。"
  fi

  # --- GPU とアクセラレーター ---
  GPU_SUM=''
  if have nvidia-smi; then
    _q=$(tmo nvidia-smi --query-gpu=index,name,driver_version,memory.total,compute_cap --format=csv,noheader 2>/dev/null)
    [ -n "$_q" ] || _q=$(tmo nvidia-smi --query-gpu=index,name,driver_version,memory.total --format=csv,noheader 2>/dev/null)
    _cuda=$(tmo nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version: *\([0-9.]*\).*/\1/p' | head -n1)
    if [ -n "$_q" ]; then
      blk gpus "NVIDIA GPU (番号、名前、ドライバー、メモリ、compute cap.)" "$_q"
      _gn=$(printf '%s\n' "$_q" | awk 'NF { n++ } END { print n + 0 }')
      _gname=$(printf '%s\n' "$_q" | head -n1 | cut -d, -f2 | sed 's/^ *//')
      GPU_SUM="${_gn}x $_gname${_cuda:+ (ドライバーは CUDA $_cuda まで対応)}"
    else
      kv gpus "NVIDIA GPU" "nvidia-smi はあるが失敗 (ドライバーがないか、デバイスへのアクセス権がない)"
    fi
  fi
  if [ "$OS_FAMILY" = darwin ] && have system_profiler; then
    _spd=$(tmo system_profiler SPDisplaysDataType 2>/dev/null)
    _gch=$(printf '%s\n' "$_spd" | sed -n 's/^ *Chipset Model: *//p' | head -n1)
    _gco=$(printf '%s\n' "$_spd" | sed -n 's/^ *Total Number of Cores: *//p' | head -n1)
    _gme=$(printf '%s\n' "$_spd" | sed -n 's/^ *Metal[^:]*: *//p' | head -n1)
    if [ -n "$_gch" ]; then
      kv gpu_mac "GPU" "$_gch${_gco:+, $_gco コア}${_gme:+; Metal: $_gme}"
      GPU_SUM="$_gch${_gco:+ ($_gco コア)}"
      case $_gch in Apple*) GPU_SUM="$GPU_SUM; ユニファイドメモリ。高速化は Metal/MPS 経由 (CUDA なし)" ;; esac
    fi
  fi
  kvo cuda_driver "ドライバーが対応する CUDA の上限" "$_cuda"
  if [ -r /proc/driver/nvidia/version ]; then kvo nv_kernel "NVIDIA ドライバー (カーネル)" "$(rd /proc/driver/nvidia/version)"; fi
  have nvcc && kvo cuda_toolkit "CUDA toolkit (nvcc)" "$(tmo nvcc --version 2>/dev/null | sed -n 's/.*release \([0-9.]*\).*/\1/p')"
  kvo nv_visible "NVIDIA_VISIBLE_DEVICES" "${NVIDIA_VISIBLE_DEVICES:-}"
  _devs=''
  for _d in /dev/nvidia[0-9]* /dev/kfd /dev/dri/renderD*; do [ -e "$_d" ] && _devs="$_devs ${_d#/dev/}"; done
  kvo dev_gpu "/dev の GPU デバイス" "${_devs# }"
  _pci=''
  [ "$OS_FAMILY" = linux ] && for _p in /sys/bus/pci/devices/*; do
    [ -r "$_p/class" ] || continue
    _cls=$(rd "$_p/class")
    case $_cls in 0x0300*|0x0302*|0x0380*|0x1200*) ;; *) continue ;; esac
    _ven=$(rd "$_p/vendor"); _dev=$(rd "$_p/device")
    _pci="$_pci${_p##*/}  $(pci_vendor "$_ven") [${_ven#0x}:${_dev#0x}] クラス ${_cls#0x}$NL"
  done
  if [ -n "$_pci" ]; then blk pci_gpu "PCI: ビデオ/3D/アクセラレーター" "$_pci"
  elif [ "$OS_FAMILY" = linux ] && [ -d /sys/bus/pci/devices ]; then kv pci_gpu "PCI: ビデオ/3D/アクセラレーター" "なし"
  fi
  [ -z "$GPU_SUM" ] && [ -n "$_pci" ] && GPU_SUM="ビデオ/アクセラレーターの PCI デバイスあり (nvidia-smi なし)"
  endsec
}

# =============================================================================
# 6. ストレージ
# =============================================================================
probe_storage() {
  sec armazenamento "ストレージとファイルシステム"
  [ -n "$ROOT_FST" ] && kv raiz "ルート (/)" "$ROOT_SRC 上の $ROOT_FST"
  ROOT_USE=''
  # df は各マウントに statfs を発行する: 応答しない NFS/CIFS/FUSE があると永久に止まりうる
  _dfl=$(tmo df -kP / 2>/dev/null | awk 'NR == 2 { print $2, $3, $4, $5 }')
  if [ -n "$_dfl" ]; then
    read -r _dt _du _da _dp <<EOF
$_dfl
EOF
    ROOT_USE="$(hb "$_dt" 1024) 中 $(hb "$_du" 1024) 使用 ($_dp); 空き $(hb "$_da" 1024)"
    # df の % は 使用/(使用+空き) で計算する。合計との差は予約領域
    _drs=$(awk -v t="$_dt" -v u="$_du" -v a="$_da" 'BEGIN { r = t - u - a; if (t > 0 && r > t * 0.06) printf "%d", r }')
    if [ -n "$_drs" ]; then
      case $ROOT_FST in
        apfs) _drw="は同じ APFS コンテナ内の他ボリュームが使用中" ;;
        zfs|btrfs) _drw="は同じプール内の他のデータセット/サブボリュームが使用中" ;;
        *) _drw="はファイルシステムの予約領域 (このユーザーは使えない)" ;;
      esac
      ROOT_USE="$ROOT_USE; $(hb "$_drs" 1024) $_drw"
    fi
    kv raiz_uso "/ の使用量" "$ROOT_USE"
    _pct=${_dp%\%}
    if isnum "$_pct" && [ "$_pct" -ge 90 ]; then finding ATENCAO "ルートディスクの使用率が $_dp。"; fi
  fi
  if [ "$OS_FAMILY" = linux ]; then
    _di=$(tmo df -iP / 2>/dev/null | awk 'NR == 2 { print $5 }')
  else
    # BSD/macOS: "df -i" は列が増える。ヘッダーから "%iused" の位置を探す
    _di=$(tmo df -i / 2>/dev/null | awk 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "%iused") c = i } NR == 2 && c { print $c }')
  fi
  kvo raiz_inodes "/ の inode 使用率" "$_di"
  _dip=${_di%\%}
  if isnum "$_dip" && [ "$_dip" -ge 90 ]; then
    finding ATENCAO "/ の inode 使用率が $_di: 小さなファイル (イメージのレイヤー、キャッシュ) は容量より先に inode を使い切る。"
  fi
  _shm=$(mnt_of /dev/shm)
  _shmk=$(printf '%s' "$_shm" | sed -n 's/.*size=\([0-9][0-9]*\)k.*/\1/p')
  if isnum "$_shmk"; then
    kv shm "/dev/shm" "$(hb "$_shmk" 1024)"
    if [ "$_shmk" -le 262144 ]; then
      finding ATENCAO "/dev/shm が $(hb "$_shmk" 1024) しかない: PyTorch DataLoader (num_workers>0) や NCCL などはもっと必要 (Docker: --shm-size=8g または --ipc=host)。"
    fi
  fi
  _dft=$(tmo df -kP 2>/dev/null | awk '
    function h(k,  u, i) { split("KiB MiB GiB TiB PiB", u, " "); i = 1; while (k >= 1024 && i < 5) { k /= 1024; i++ }
                           return sprintf((i == 1) ? "%d %s" : "%.1f %s", k, u[i]) }
    NR > 1 && $2 > 0 && $6 !~ /^\/(proc|sys|run|snap|etc)(\/|$)/ && ($6 !~ /^\/dev(\/|$)/ || $6 == "/dev/shm") &&
    $6 !~ /^\/System\/Volumes\/(VM|Preboot|Update|xarts|iSCPreboot|Hardware)$/ && $6 !~ /^\/Library\/Developer\/CoreSimulator/ {
      printf "%-26s %10s %10s %5s  %s\n", $6, h($2), h($3), $5, $1 }')
  blk df "ファイルシステム (マウントポイント、合計、使用、使用率、ソース)" "$_dft"
  _bd=''
  if [ "$OS_FAMILY" = linux ] && have lsblk; then
    _bd=$(tmo lsblk -dno NAME,SIZE,ROTA,TYPE,MODEL 2>/dev/null | awk 'NF >= 4 && $1 !~ /^(loop|ram)/ {
      k = ($3 == "1") ? "HDD" : "SSD"
      if ($1 ~ /^(vd|xvd)/) k = "仮想ディスク (virtio/xen)"; else if ($1 ~ /^nvme/) k = "NVMe"
      else if ($1 ~ /^zram/) k = "zram (RAM 上の圧縮スワップ)"; else if ($1 ~ /^mmcblk/) k = "SD/eMMC"
      m = ""; for (i = 5; i <= NF; i++) m = m " " $i
      printf "%-10s %8s  %s%s\n", $1, $2, k, m }')
  elif [ "$OS_FAMILY" = darwin ] && have diskutil; then
    _bd=$(tmo diskutil info / 2>/dev/null | awk -F': *' '/^ *(Device Node|File System Personality|Disk Size|Solid State|Protocol|Device Location|APFS Container):/ { sub(/^ +/, "", $1); print $1 ": " $2 }')
  elif [ "$OS_FAMILY" = bsd ]; then
    _kd=$(sc kern.disks)
    [ -n "$_kd" ] || _kd=$(sc hw.disknames | tr ',' ' ' | sed 's/:[^ ]*//g')
    _bd=$(printf '%s\n' "$_kd" | tr ' ' '\n' | awk 'NF')
    if have zpool; then
      _zp=$(tmo zpool list -H -o name,size,alloc,free,health 2>/dev/null | awk -F "$TAB" 'NF { print "zpool " $1 ": " $2 " (使用 " $3 ", 空き " $4 ", " $5 ")" }')
      [ -n "$_zp" ] && _bd="$_bd$NL$_zp"
    fi
  elif [ -d /sys/block ]; then
    for _b in /sys/block/*; do
      [ -e "$_b" ] || continue
      _bn=${_b##*/}
      case $_bn in loop*|ram*) continue ;; esac
      _bs=$(rd "$_b/size")
      if [ "$(rd "$_b/queue/rotational")" = 1 ]; then _brt=HDD; else _brt=SSD; fi
      case $_bn in vd*|xvd*) _brt="仮想ディスク (virtio/xen)" ;; nvme*) _brt=NVMe ;; zram*) _brt=zram ;; mmcblk*) _brt=SD/eMMC ;; esac
      _bd="$_bd$_bn $(isnum "$_bs" && hb "$_bs" 512) $_brt $(rd "$_b/device/model")$NL"
    done
  fi
  blk blocos "ブロックデバイス" "$_bd"
  _mnts=$(printf '%s\n' "$MOUNTINFO" | awk '
    { mp = $5; o = $6; t = ""; s = ""
      for (i = 7; i <= NF; i++) if ($i == "-") { t = $(i + 1); s = $(i + 2); break }
      if (t ~ /^(proc|sysfs|cgroup|cgroup2|devpts|mqueue|securityfs|debugfs|tracefs|pstore|bpf|configfs|fusectl|hugetlbfs|autofs|binfmt_misc|efivarfs|nsfs|rpc_pipefs|selinuxfs|devtmpfs|devfs|fdescfs|procfs|linprocfs|linsysfs)$/) next
      if (mp ~ /^\/(proc|sys)(\/|$)/) next
      printf "%s  [%s]  %s  (%s)\n", mp, t, s, o }')
  blk montagens "主なマウント (マウントポイント [種別] ソース (オプション))" "$_mnts"
  _netfs=$(printf '%s\n' "$MOUNTINFO" | awk '
    { t = ""; s = ""; for (i = 7; i <= NF; i++) if ($i == "-") { t = $(i + 1); s = $(i + 2); break }
      if (t ~ /^(nfs|nfs4|cifs|smb3|smbfs|ceph|glusterfs|9p|virtiofs|lustre|gpfs|beegfs)$/ || t ~ /^fuse\.(sshfs|s3fs|rclone|juicefs|gcsfuse|goofys|grpcfuse)/ || t ~ /^(smbfs|afpfs|webdav|macfuse|osxfuse|fusefs)/) print $5 " <- " s " [" t "]" }')
  blk fs_rede "ネットワーク/共有ファイルシステム" "$_netfs"
  _swp=''
  [ "$OS_FAMILY" = linux ] && [ -r /proc/swaps ] && _swp=$(awk 'NR > 1 { print $1, $2, $3 " KiB" }' /proc/swaps)
  kvo swaps "スワップデバイス" "$_swp"
  endsec
}

# =============================================================================
# 7. ネットワーク
# =============================================================================
iface_addrs() {
  if [ -n "$IP_OK" ]; then
    ip -o addr show dev "$1" 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "inet" || $i == "inet6") print $(i + 1) }' | tr '\n' ' ' | sed 's/ $//'
  elif have ifconfig; then
    ifconfig "$1" 2>/dev/null | sed -n -e 's/.*inet addr:\([0-9.]*\).*/\1/p' -e 's/.*inet \([0-9.]*\).*/\1/p' \
      -e 's/.*inet6 addr: *\([0-9a-fA-F:]*\/[0-9]*\).*/\1/p' -e 's/.*inet6 \([0-9a-fA-F:]*\).*prefixlen \([0-9]*\).*/\1\/\2/p' |
      tr '\n' ' ' | sed 's/ $//'
  fi
}

bsd_ifaces() {  # BSD/macOS の ifconfig -> "名前 [状態] mac=... -> アドレス"
  ifconfig -a 2>/dev/null | awk '
    function flush() { if (n != "") print n " [" st "]" (mac != "" ? " mac=" mac : "") (a != "" ? " -> " a : "") }
    /^[a-zA-Z0-9]/ { flush(); n = $1; sub(/:$/, "", n); st = (index($0, "<UP") || index($0, ",UP")) ? "up" : "down"; mac = ""; a = "" }
    $1 == "ether" || $1 == "lladdr" || $1 == "address:" { mac = $2 }
    $1 == "status:" { st = $2 }
    $1 == "inet" || $1 == "inet6" { x = $2; sub(/%.*/, "", x); a = a (a != "" ? " " : "") x }
    END { flush() }'
}

proc_listen() {  # ss/netstat がない場合の代替: /proc/net/{tcp,tcp6,udp,udp6} をデコードする
  for _pf in tcp tcp6 udp udp6; do
    [ -r "/proc/net/$_pf" ] || continue
    awk -v proto="$_pf" '
      function hx(s,  i, v) { v = 0; s = toupper(s); for (i = 1; i <= length(s); i++) v = v * 16 + index("0123456789ABCDEF", substr(s, i, 1)) - 1; return v }
      function ip4(h) { return hx(substr(h, 7, 2)) "." hx(substr(h, 5, 2)) "." hx(substr(h, 3, 2)) "." hx(substr(h, 1, 2)) }
      function ip6(h,  w, g, a, b, out) { out = ""
        for (w = 0; w < 4; w++) { g = substr(h, w * 8 + 1, 8); g = substr(g, 7, 2) substr(g, 5, 2) substr(g, 3, 2) substr(g, 1, 2)
          a = tolower(substr(g, 1, 4)); b = tolower(substr(g, 5, 4)); sub(/^0+/, "", a); sub(/^0+/, "", b)
          if (a == "") a = "0"; if (b == "") b = "0"; out = out (w ? ":" : "") a ":" b }
        return "[" out "]" }
      NR > 1 {
        split($2, l, ":")
        if (proto ~ /^tcp/ && $4 != "0A") next
        if (proto ~ /^udp/ && $4 != "07") next
        printf "%-5s %s:%d\n", proto, (length(l[1]) == 8 ? ip4(l[1]) : ip6(l[1])), hx(l[2]) }' "/proc/net/$_pf"
  done
}

fetch_ip() {  # 4|6 -> 外部サービスから見たグローバル IP (--public-ip 指定時のみ)
  if [ "$1" = 6 ]; then _fu="https://api6.ipify.org https://ifconfig.me/ip https://icanhazip.com"
  else _fu="https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com"; fi
  for _u in $_fu; do
    _r=''
    if have curl; then _r=$(curl -"$1" -fsS --max-time "$TMO" "$_u" 2>/dev/null </dev/null)
    elif have wget && [ "$1" = 4 ]; then _r=$(wget -qO- -T "$TMO" "$_u" 2>/dev/null </dev/null)
    else return 0
    fi
    _r=$(printf '%s' "$_r" | tr -d ' \r\n')
    case $_r in ''|*[!0-9a-fA-F:.]*) continue ;; esac
    case "$1:$_r" in 4:*:*|6:*.*.*.*) continue ;; 6:*:*) ;; 6:*) continue ;; esac
    if [ ${#_r} -le 45 ]; then printf '%s' "$_r"; return 0; fi
  done
}

probe_net() {
  sec rede "ネットワーク"
  kv hostname "ホスト名" "$HOST_N"
  _fq=''
  have hostname && _fq=$(tmo hostname -f 2>/dev/null)
  [ -n "$_fq" ] && [ "$_fq" != "$HOST_N" ] && kv fqdn "FQDN" "$_fq"
  _mid=$(rd /etc/machine-id)
  [ -n "$_mid" ] || _mid=$(rd /etc/hostid)
  [ -n "$_mid" ] && kv machine_id "machine-id (先頭 8 文字)" "$(printf '%.8s' "$_mid") (インストールを識別する。VM のクローンでは重複しがち)"
  IP_OK=''
  [ "$OS_FAMILY" = linux ] && have ip && ip -o addr show >/dev/null 2>&1 && IP_OK=1
  IFACES=''
  if [ "$OS_KERNEL" = Linux ]; then
    for _n in /sys/class/net/*; do
      [ -e "$_n" ] || continue
      _i=${_n##*/}
      _st=$(rd "$_n/operstate"); _mac=$(rd "$_n/address"); _mtu=$(rd "$_n/mtu")
      if [ "$_i" = lo ]; then _k=loopback
      elif [ -d "$_n/wireless" ]; then _k=wifi
      elif [ -d "$_n/bridge" ]; then _k=bridge
      elif [ -e "$_n/device" ]; then _k=nic
      else case $_i in veth*) _k=veth ;; tun*|tap*|wg*|tailscale*|zt*) _k=tunnel ;; *) _k=virtual ;; esac
      fi
      _drv=''
      if have readlink && [ -L "$_n/device/driver" ]; then _drv=$(readlink "$_n/device/driver"); _drv=${_drv##*/}; fi
      _ad=$(iface_addrs "$_i")
      [ "$_mac" = 00:00:00:00:00:00 ] && _mac=''
      IFACES="$IFACES$_i [$_st] $_k${_drv:+/$_drv} mtu=$_mtu${_mac:+ mac=$_mac}${_ad:+ -> $_ad}$NL"
    done
  elif have ifconfig; then
    IFACES=$(bsd_ifaces)
  fi
  blk interfaces "インターフェース" "$IFACES"
  if [ "$OS_KERNEL" = Linux ] && [ -z "$IP_OK" ] && ! have ifconfig; then
    _v4=''
    [ -r /proc/net/fib_trie ] && _v4=$(awk '/32 host/ { print f } { f = $2 }' /proc/net/fib_trie | sort -u | tr '\n' ' ')
    kvo ipv4_locais "ローカル IPv4 (fib_trie)" "$_v4"
    _v6=''
    [ -r /proc/net/if_inet6 ] && _v6=$(awk '{ a = ""; for (i = 1; i <= 32; i += 4) a = a (i > 1 ? ":" : "") substr($1, i, 4); printf "%s %s; ", $6, a }' /proc/net/if_inet6)
    kvo ipv6_locais "ローカル IPv6 (if_inet6)" "$_v6"
  fi

  DEF4='' DEF6='' EGRESS4='' EGRESS4_DEV='' EGRESS6='' _rt=''
  if [ -n "$IP_OK" ]; then
    DEF4=$(ip -4 route show default 2>/dev/null | head -n1)
    DEF6=$(ip -6 route show default 2>/dev/null | head -n1)
    # "ip route get" はカーネルのルーティングテーブルを引くだけで、パケットは一切送出しない。
    _rg=$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1)
    EGRESS4=$(printf '%s' "$_rg" | sed -n 's/.* src \([0-9.]*\).*/\1/p')
    EGRESS4_DEV=$(printf '%s' "$_rg" | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    EGRESS6=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | head -n1 | sed -n 's/.* src \([0-9a-fA-F:]*\).*/\1/p')
    _rt=$(ip route show 2>/dev/null)
  elif [ "$OS_FAMILY" = linux ] && [ -r /proc/net/route ]; then
    _rt=$(awk '
      function hx(s,  i, v) { v = 0; s = toupper(s); for (i = 1; i <= length(s); i++) v = v * 16 + index("0123456789ABCDEF", substr(s, i, 1)) - 1; return v }
      function ip(h) { return hx(substr(h, 7, 2)) "." hx(substr(h, 5, 2)) "." hx(substr(h, 3, 2)) "." hx(substr(h, 1, 2)) }
      function bits(h,  v, n) { v = hx(h); n = 0; while (v > 0) { n += v % 2; v = int(v / 2) } return n }
      NR > 1 { printf "%s/%d via %s dev %s\n", ip($2), bits($8), ip($3), $1 }' /proc/net/route)
    DEF4=$(printf '%s\n' "$_rt" | awk '/^0\.0\.0\.0\/0 / { print; exit }')
    EGRESS4_DEV=$(printf '%s' "$DEF4" | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    # "ip route get" がない場合: 送信元 IP は、既定ルートのインターフェースに直結した
    # サブネットに属するローカルアドレス (整数演算で判定。POSIX の awk には AND がない)
    if [ -n "$EGRESS4_DEV" ] && [ -r /proc/net/fib_trie ]; then
      _lips=$(awk '/32 host/ { print f } { f = $2 }' /proc/net/fib_trie | sort -u | tr '\n' ' ')
      EGRESS4=$(printf '%s\n' "$_rt" | awk -v dev="$EGRESS4_DEV" -v ips="$_lips" '
        function toint(a,  p) { split(a, p, "."); return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
        $NF == dev && $3 == "0.0.0.0" { split($1, n, "/"); if (n[2] + 0 == 0) next
          d = 2 ^ (32 - n[2]); nb = int(toint(n[1]) / d); c = split(ips, L, " ")
          for (i = 1; i <= c; i++) if (int(toint(L[i]) / d) == nb) { print L[i]; exit } }')
    fi
  elif [ "$OS_KERNEL" != Linux ] && have route; then
    _rg=$(tmo route -n get default 2>/dev/null)
    DEF4=$(printf '%s\n' "$_rg" | awk '/gateway:/ { g = $2 } /interface:/ { i = $2 } END { if (g != "") print "default via " g " dev " i }')
    EGRESS4_DEV=$(printf '%s\n' "$_rg" | awk '/interface:/ { print $2 }')
    if [ -n "$EGRESS4_DEV" ]; then
      [ "$OS_FAMILY" = darwin ] && have ipconfig && EGRESS4=$(tmo ipconfig getifaddr "$EGRESS4_DEV" 2>/dev/null)
      [ -n "$EGRESS4" ] || EGRESS4=$(ifconfig "$EGRESS4_DEV" 2>/dev/null | awk '$1 == "inet" { print $2; exit }')
    fi
    have netstat && _rt=$(tmo netstat -rn -f inet 2>/dev/null | awk 'NF >= 3 && $1 !~ /^(Routing|Internet|Destination)/')
  fi
  kv rota_padrao "既定ルート (IPv4)" "$DEF4"
  kvo rota_padrao6 "既定ルート (IPv6)" "$DEF6"
  kv ip_saida "送信元 IP" "${EGRESS4:+$EGRESS4 via $EGRESS4_DEV}"
  kvo ip_saida6 "送信元 IP (IPv6)" "$EGRESS6"
  if [ -n "$_rt" ]; then blk rotas "ルーティングテーブル" "$_rt"
  elif [ -n "$IP_OK" ] || { [ "$OS_FAMILY" = linux ] && [ -r /proc/net/route ]; }; then kv rotas "ルーティングテーブル" "ルートなし (隔離されたネットワーク名前空間?)"
  fi

  _ns='' _sd='' _opt=''
  if [ "$OS_FAMILY" = darwin ] && have scutil; then
    # macOS の /etc/resolv.conf は参考情報にすぎない: 実際の設定は scutil のもの
    _scd=$(tmo scutil --dns 2>/dev/null)
    _ns=$(printf '%s\n' "$_scd" | awk '/nameserver\[[0-9]+\]/ { print $3 }' | awk '!v[$0]++' | tr '\n' ' ')
    _sd=$(printf '%s\n' "$_scd" | awk '/search domain\[[0-9]+\]/ { print $4 }' | awk '!v[$0]++' | tr '\n' ' ')
  elif [ -r /etc/resolv.conf ]; then
    _ns=$(awk '$1 == "nameserver" { print $2 }' /etc/resolv.conf | tr '\n' ' ')
    _sd=$(awk '$1 == "search" || $1 == "domain" { $1 = ""; print }' /etc/resolv.conf | tr '\n' ' ' | sed 's/^ *//')
    _opt=$(awk '$1 == "options" { $1 = ""; print }' /etc/resolv.conf | tr '\n' ' ' | sed 's/^ *//')
  fi
  _dn=''
  for _x in $_ns; do
    case $_x in
      127.0.0.53) _dn="$_dn 127.0.0.53 = systemd-resolved のスタブ;" ;;
      127.0.0.11) _dn="$_dn 127.0.0.11 = Docker の組み込み DNS (ユーザー定義ネットワーク);" ;;
      169.254.169.253) _dn="$_dn 169.254.169.253 = AWS VPC のリゾルバー;" ;;
      168.63.129.16) _dn="$_dn 168.63.129.16 = Azure の DNS;" ;;
      169.254.169.254) _dn="$_dn 169.254.169.254 = メタデータサーバーの DNS (GCP/クラウド);" ;;
      10.96.0.10|10.43.0.10|10.152.183.10) _dn="$_dn $_x = 典型的な kube-dns/CoreDNS;" ;;
      100.100.100.100) _dn="$_dn 100.100.100.100 = Tailscale の MagicDNS;" ;;
      10.255.255.254) _dn="$_dn 10.255.255.254 = WSL2 の DNS トンネル;" ;;
      127.*) _dn="$_dn $_x = ローカルリゾルバー (dnsmasq/unbound/stub);" ;;
    esac
  done
  DNS_SUM=${_ns% }
  kv dns "DNS サーバー" "$DNS_SUM"
  kvo dns_nota "DNS の解釈" "${_dn# }"
  kvo dns_busca "検索ドメイン" "${_sd% }"
  kvo dns_opcoes "リゾルバーのオプション" "${_opt% }"
  case " $_ns " in
    *" 127.0.0.53 "*)
      if have resolvectl; then
        kvo dns_upstream "上流 DNS (resolvectl)" "$(tmo resolvectl dns 2>/dev/null | awk -F': ' 'NF > 1 && $2 != "" { printf "%s: %s; ", $1, $2 }')"
      fi ;;
  esac
  _hf=$(awk '!/^[[:space:]]*(#|$)/ && $1 !~ /^(127\.|::1$|fe00::|ff0[0-9]::)/' /etc/hosts 2>/dev/null)
  if [ -n "$_hf" ]; then blk hosts "/etc/hosts の独自エントリ" "$_hf"; else kv hosts "/etc/hosts の独自エントリ" "なし"; fi

  _ls='' _lsrc=''
  if [ "$OS_FAMILY" != linux ]; then
    if [ "$OS_KERNEL" = FreeBSD ] && have sockstat; then
      _ls=$(tmo sockstat -46l 2>/dev/null | awk 'NR > 1 && NF >= 6 { printf "%-5s %-30s %s\n", $5, $6, $2 }' | sort -u)
      _lsrc=sockstat
    elif have netstat; then
      # BSD の構文 (macOS/OpenBSD/NetBSD)。"-tuln" は Linux の net-tools のもので、ここでは使えない
      _ls=$( { tmo netstat -an -p tcp; tmo netstat -an -p udp; } 2>/dev/null |
        awk '$1 ~ /^tcp/ && $NF == "LISTEN" { printf "%-5s %s\n", $1, $4 } $1 ~ /^udp/ && $5 == "*.*" { printf "%-5s %s\n", $1, $4 }' | sort -u)
      _lsrc="BSD netstat"
    fi
  elif have ss; then
    _ls=$(tmo ss -Htulpn 2>/dev/null)
    [ -n "$_ls" ] || _ls=$(tmo ss -tulpn 2>/dev/null | tail -n +2)
    _ls=$(printf '%s\n' "$_ls" | awk 'NF >= 5 { p = ""; for (i = 6; i <= NF; i++) if ($i ~ /^users:/) { p = $i; sub(/^users:\(\("/, "", p); sub(/".*/, "", p) }
                                                printf "%-5s %-30s %s\n", $1, $5, p }' | sort -u)
    _lsrc=ss
  elif have netstat; then
    _ls=$(tmo netstat -tuln 2>/dev/null | awk '$1 ~ /^(tcp|udp)/ && ($NF == "LISTEN" || $1 ~ /^udp/) { printf "%-5s %s\n", $1, $4 }' | sort -u)
    _lsrc=netstat
  elif [ -r /proc/net/tcp ] || [ -r /proc/net/tcp6 ]; then
    _ls=$(proc_listen | sort -u)
    _lsrc=/proc/net
  fi
  if [ -n "$_ls" ]; then blk escuta "待ち受けポート${_lsrc:+ ($_lsrc)}" "$_ls"
  elif [ -n "$_lsrc" ]; then kv escuta "待ち受けポート ($_lsrc)" "なし"
  else kv escuta "待ち受けポート" ""
  fi

  _fw=''
  if [ "$OS_FAMILY" != linux ]; then :
  elif have ufw; then _u=$(tmo ufw status 2>/dev/null | head -n1); _fw="${_fw}ufw: ${_u:-権限なし (要 root)}; "; fi
  if [ "$OS_FAMILY" = linux ] && have firewall-cmd; then _u=$(tmo firewall-cmd --state 2>/dev/null); _fw="${_fw}firewalld: ${_u:-取得不可}; "; fi
  if [ "$OS_FAMILY" = linux ] && have nft; then
    if [ "$IS_ROOT" = 1 ]; then _fw="${_fw}nftables: テーブル $(tmo nft list tables 2>/dev/null | awk 'NF { n++ } END { print n + 0 }') 個; "
    else _fw="${_fw}nft あり (ルールの参照には root が必要); "; fi
  fi
  if [ "$OS_FAMILY" = linux ] && have iptables; then _fw="${_fw}$(tmo iptables -V 2>/dev/null); "; fi
  case $OS_FAMILY in
    darwin)
      _alf=/usr/libexec/ApplicationFirewall/socketfilterfw
      [ -x "$_alf" ] && _fw="${_fw}アプリケーションファイアウォール: $(tmo "$_alf" --getglobalstate 2>/dev/null | head -n1); "
      _fw="${_fw}pf: ルールの参照には root が必要; " ;;
    bsd)
      if have kldstat; then
        tmo kldstat -q -m pf 2>/dev/null && _fw="${_fw}pf ロード済み; "
        tmo kldstat -q -m ipfw 2>/dev/null && _fw="${_fw}ipfw ロード済み; "
      fi
      [ "$OS_KERNEL" = OpenBSD ] && _fw="${_fw}pf (OpenBSD 標準。ルールの参照には root が必要); " ;;
  esac
  kvo firewall "ファイアウォール" "${_fw%; }"
  if [ "$OS_FAMILY" != linux ]; then
    case $(sc net.inet.ip.forwarding) in
      1) kv ip_forward "IPv4 フォワーディング" "有効" ;;
      0) kv ip_forward "IPv4 フォワーディング" "無効" ;;
    esac
  fi
  _ipf=''
  [ "$OS_FAMILY" = linux ] && _ipf=$(rd /proc/sys/net/ipv4/ip_forward)
  case $_ipf in
    1) if [ -n "$CT" ]; then kv ip_forward "IPv4 フォワーディング" "このネットワーク名前空間で有効"
       else kv ip_forward "IPv4 フォワーディング" "有効 (Docker/k8s ホストまたはルーターに典型的)"; fi ;;
    0) kv ip_forward "IPv4 フォワーディング" "無効" ;;
  esac
  PUB4='' PUB6=''
  if [ "$WANT_NET" = 1 ]; then
    PUB4=$(fetch_ip 4)
    PUB6=$(fetch_ip 6)
    PUB_SUM=${PUB4:-応答なし (インターネット未接続、遮断、または認証が必要なプロキシ)}
    [ -n "$PUB6" ] && PUB_SUM="$PUB_SUM; IPv6 $PUB6"
    kv ip_publico "外部から見た送信元 IP" "$PUB_SUM"
    if [ -n "$PUB4" ] && [ -n "$EGRESS4" ] && [ "$PUB4" != "$EGRESS4" ]; then
      kv nat "送信経路上の NAT/プロキシ" "あり: ローカル IP $EGRESS4、外部からは $PUB4 に見える"
    fi
  else
    PUB_SUM="未取得 (既定はオフライン。--public-ip で有効化)"
    kv ip_publico "外部から見た送信元 IP" "$PUB_SUM"
  fi
  endsec
}

# =============================================================================
# 8. コンテナランタイムとオーケストレーション
# =============================================================================
probe_containers() {
  sec containers "コンテナランタイムとオーケストレーション"
  DOCKER_SUM=''
  if have docker; then
    _cv=$(tmo docker version --format '{{.Client.Version}}' 2>/dev/null | head -n1)
    [ -n "$_cv" ] || _cv=$(tmo docker --version 2>/dev/null)
    kv docker_cli "Docker CLI" "$_cv"
    _ctx=''
    if [ -n "${DOCKER_HOST:-}" ]; then _ctx="DOCKER_HOST=$DOCKER_HOST"; else _ctx=$(tmo docker context show 2>/dev/null); fi
    kvo docker_ctx "コンテキスト/エンドポイント" "$_ctx"
    _info=$(tmo docker info --format '{{.ServerVersion}}|{{.OperatingSystem}}|{{.OSType}}|{{.Architecture}}|{{.Driver}}|{{.DockerRootDir}}|{{.Containers}}|{{.ContainersRunning}}|{{.Images}}|{{.NCPU}}|{{.MemTotal}}' 2>/dev/null)
    _dsv=''
    if [ -n "$_info" ]; then
      IFS='|' read -r _dsv _dos _dost _darch _ddrv _droot _dct _dctr _dimg _dncpu _dmem <<EOF
$_info
EOF
    fi
    # デーモン停止中でも "docker info --format" はテンプレートを (値を空にして) 出力する
    if [ -n "$_dsv" ]; then
      kv docker_server "Docker Engine (サーバー)" "$_dsv"
      kv docker_os "デーモンから見た OS" "$_dos ($_dost/$_darch)"
      kv docker_storage "ストレージドライバー / ルート" "$_ddrv — $_droot"
      kv docker_objetos "コンテナ / イメージ" "$_dct 個中 $_dctr 個が実行中; イメージ $_dimg 個"
      kv docker_recursos "デーモンから見たリソース" "$_dncpu CPU、$(hb "$_dmem")"
      if [ "$OS_FAMILY" != linux ]; then
        kv docker_vm "コンテナの実行場所" "Linux VM ($_dos) の中: 上記の CPU とメモリは VM のものであり、このマシンのものではない"
      fi
      # shellcheck disable=SC2016  # Go テンプレートであり、シェルの展開ではない
      _ext=$(tmo docker info --format '{{.CgroupDriver}}|{{.CgroupVersion}}|{{range .SecurityOptions}}{{.}} {{end}}|{{range $k, $v := .Runtimes}}{{$k}} {{end}}|{{.DefaultRuntime}}' 2>/dev/null)
      DOCKER_ROOTLESS=''
      if [ -n "$_ext" ]; then
        IFS='|' read -r _dcgd _dcgv _dsec _drts _ddrt <<EOF
$_ext
EOF
        kv docker_cgroup "cgroup ドライバー / バージョン" "$_dcgd / v$_dcgv"
        kv docker_seguranca "セキュリティオプション" "$_dsec"
        kv docker_runtimes "ランタイム" "$_drts(既定: $_ddrt)"
        case $_dsec in *rootless*) DOCKER_ROOTLESS=1 ;; esac
        case $_drts in *nvidia*) kv docker_gpu "NVIDIA ランタイム" "デーモンに登録済み" ;; esac
      fi
      DOCKER_SUM="Engine $_dsv ($_ddrv${DOCKER_ROOTLESS:+, rootless}); 実行中のコンテナ $_dctr/$_dct; イメージ $_dimg 個"
    else
      _err=$(tmo docker info 2>&1 >/dev/null | awk 'NF' | head -n1)
      case $_err in
        *ermission\ denied*) _why="ソケットへの権限なし (docker グループ外で sudo もなし)" ;;
        *"Cannot connect"*|*"failed to connect"*|*"daemon running"*|*"daemon is running"*)
          case $_err in
            *"no such file"*) _why="デーモンが停止中または未インストール (ソケットが存在しない)" ;;
            *) _why="デーモンが停止中またはアクセス不可" ;;
          esac ;;
        *Terminated*|*Killed*|'') _why="${TMO} 秒以内に応答なし (タイムアウト)" ;;
        *) _why=$(printf '%s' "$_err" | cut -c1-120) ;;
      esac
      kv docker_server "Docker Engine (サーバー)" "アクセス不可: $_why"
      DOCKER_SUM="CLI ${_cv:-?}; デーモンにアクセス不可 ($_why)"
    fi
    _comp=$(tmo docker compose version --short 2>/dev/null)
    if [ -z "$_comp" ] && have docker-compose; then _comp="$(tmo docker-compose version --short 2>/dev/null) (v1 スタンドアロン版、廃止済み)"; fi
    kvo compose "Docker Compose" "$_comp"
    kvo buildx "Buildx" "$(tmo docker buildx version 2>/dev/null | awk '{ print $2 }')"
  else
    if [ -n "$CT" ]; then
      kv docker_cli "Docker" "このコンテナには CLI がない (ランタイムはホスト側)"
      DOCKER_SUM="ここには CLI がない。このプロセスはコンテナ $CT の「内側」で動作中"
    else
      kv docker_cli "Docker" "未インストール (CLI なし)"
      DOCKER_SUM="未インストール"
    fi
  fi
  if have podman; then
    _pv=$(tmo podman version --format '{{.Client.Version}}' 2>/dev/null)
    [ -n "$_pv" ] || _pv=$(tmo podman --version 2>/dev/null)
    _pi=$(tmo podman info --format 'rootless={{.Host.Security.Rootless}} storage={{.Store.GraphDriverName}} cgroups={{.Host.CgroupsVersion}} runtime={{.Host.OCIRuntime.Name}}' 2>/dev/null)
    kv podman "Podman" "$_pv${_pi:+ — $_pi}"
    case $DOCKER_SUM in "未インストール") DOCKER_SUM="未インストール (Podman $_pv あり)" ;; esac
  fi
  _rt=''
  for _t in containerd nerdctl ctr crictl runc crun runsc kata-runtime kubectl kubelet k3s microk8s minikube kind helm lxc incus lxd apptainer singularity nvidia-ctk; do
    have "$_t" && _rt="$_rt $_t"
  done
  kvo outros "その他のコンテナ関連ツール" "${_rt# }"
  if [ "$OS_FAMILY" = bsd ] && have jls; then
    _jl=$(tmo jls 2>/dev/null | awk 'NR > 1')
    _jn=$(printf '%s\n' "$_jl" | awk 'NF { n++ } END { print n + 0 }')
    kv jails "見える jail の数 (jls)" "$_jn"
    [ "$_jn" -gt 0 ] 2>/dev/null && blk jails_lista "jail 一覧" "$_jl"
  fi
  have kubectl && kvo kubectl "kubectl (クライアント)" "$(tmo kubectl version --client 2>/dev/null | head -n1)"
  kvo cgroup_versao "cgroups" "$CG_VER"
  # rootless コンテナの前提条件: root なしでインストールできるかを左右する。
  if [ "$OS_KERNEL" = Linux ]; then
    _mun=$(rd /proc/sys/user/max_user_namespaces)
    _uuc=$(rd /proc/sys/kernel/unprivileged_userns_clone)
    _aar=$(rd /proc/sys/kernel/apparmor_restrict_unprivileged_userns)
    _sub=$(awk -F: -v u="$U_NAME" -v id="$U_UID" '$1 == u || $1 == id { print $2 "+" $3; exit }' /etc/subuid 2>/dev/null)
    if have newuidmap; then _nuid=あり; else _nuid=なし; fi
    kv rootless "rootless の前提条件" "max_user_namespaces=${_mun:-?}${_uuc:+, unprivileged_userns_clone=$_uuc}${_aar:+, apparmor_restrict_unprivileged_userns=$_aar}; subuid=${_sub:-なし}; newuidmap=$_nuid"
  fi
  endsec
}

# =============================================================================
# 9. ソフトウェアと言語ランタイム
# =============================================================================
sw_version() {
  case $1 in
    java) tmo java -version 2>&1 | grep -v '^Picked up' | head -n1 ;;
    go) tmo go version 2>/dev/null ;;
    ssh) tmo ssh -V 2>&1 | head -n1 ;;
    openssl) tmo openssl version 2>/dev/null ;;
    nginx) tmo nginx -v 2>&1 | head -n1 ;;
    httpd|apache2) tmo "$1" -v 2>/dev/null | head -n1 ;;
    *) tmo "$1" --version 2>&1 | awk 'NF { print; exit }' ;;
  esac
}

probe_sw() {
  sec software "ソフトウェア、言語、ツール"
  _sw=''
  for _t in python3 python perl ruby node java go rustc gcc make cmake git curl wget jq ssh openssl nginx httpd apache2; do
    have "$_t" || continue
    _sw="$_sw$(printf '%-9s %s' "$_t" "$(sw_version "$_t" | cut -c1-90)")$NL"
  done
  blk ferramentas "PATH 上で利用可能" "$_sw"
  if have busybox; then kv busybox "BusyBox" "$(busybox 2>&1 </dev/null | awk 'NF { print; exit }')"; fi
  kvo shells "シェル (/etc/shells)" "$(grep -v '^[[:space:]]*#' /etc/shells 2>/dev/null | awk -F/ 'NF { print $NF }' | sort -u | tr '\n' ' ')"
  endsec
}

# =============================================================================
# 10. 時刻、負荷、状態
# =============================================================================
probe_time() {
  sec tempo "時刻、負荷、状態"
  kv data_local "ローカル日時" "$(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)"
  kv data_utc "UTC 日時" "$(date -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
  _tz=${TZ:-}
  [ -z "$_tz" ] && _tz=$(rd /etc/timezone)
  if [ -z "$_tz" ] && [ -L /etc/localtime ] && have readlink; then _tz=$(readlink /etc/localtime | sed 's#.*/zoneinfo/##'); fi
  kv fuso "タイムゾーン" "$_tz"
  _ntp=''
  [ "$OS_FAMILY" = linux ] && have timedatectl && _ntp=$(tmo timedatectl show -p NTPSynchronized --value 2>/dev/null)
  kvo ntp "時刻同期 (NTP)" "$_ntp"
  [ "$_ntp" = no ] && finding ATENCAO "時刻が NTP で同期されていない: 時刻のずれは TLS、Kerberos、ログ、ビルドに悪影響を与える。"
  _up='' _bt=''
  if [ "$OS_FAMILY" = linux ]; then
    _up=$(awk '{ print int($1) }' /proc/uptime 2>/dev/null)
    _bt=$(awk '/^btime/ { print $2 }' /proc/stat 2>/dev/null)
  else
    # kern.boottime: "{ sec = N, usec = M } 日付" (FreeBSD/macOS) または数値のみ
    _kb=$(sc kern.boottime)
    _bt=$(printf '%s' "$_kb" | sed -n 's/^[^0-9]*sec = \([0-9][0-9]*\),.*/\1/p')
    isnum "$_bt" || { isnum "$_kb" && _bt=$_kb; }
    _now=$(date +%s 2>/dev/null)
    if isnum "$_bt" && isnum "$_now"; then _up=$(( _now - _bt )); fi
  fi
  if isnum "$_up"; then
    _upn=''
    [ -n "$CT" ] && _upn=" (ホストと共有: ホストのカーネルの稼働時間)"
    kv uptime "稼働時間" "$(fmt_dur "$_up")$_upn"
  fi
  if isnum "$_bt"; then
    _bd=$(date -d "@$_bt" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || date -r "$_bt" '+%Y-%m-%d %H:%M %Z' 2>/dev/null)
    kvo boot_em "最終起動" "$_bd"
  fi
  _la=''
  [ "$OS_FAMILY" = linux ] && _la=$(awk '{ print $1 " / " $2 " / " $3 }' /proc/loadavg 2>/dev/null)
  [ "$OS_FAMILY" != linux ] && _la=$(sc vm.loadavg | tr -d '{}' | awk 'NF >= 3 { print $1 " / " $2 " / " $3 }')
  kvo carga "負荷 (1/5/15 分)" "${_la:+$_la (CPU ${NCPU:-?} 個)}"
  if [ "$OS_KERNEL" = Linux ]; then
    set -- /proc/[0-9]*
    kv processos "見えるプロセス数" "$#${HIDEPID:+ (hidepid: 自分のもののみ)}"
  else
    kvo processos "見えるプロセス数" "$(ps -A -o pid= 2>/dev/null | awk 'NF { n++ } END { if (n) print n }')"
  fi
  endsec
}

# =============================================================================
# 判定と描画
# =============================================================================
build_summary() {
  _saved=$BODY; _sj=$J_SEC1; BODY=''; J_SEC1=1
  sec resumo "判定: いまどんな環境にいるのか"
  kv quem "ここでの自分" "$U_NAME (uid $U_UID) — $PRIV_CLASS"
  kv onde "現在地" "$HOST_N${EGRESS4:+ — 送信元 IP $EGRESS4${EGRESS4_DEV:+ ($EGRESS4_DEV)}}"
  [ -n "$SSH_CIP" ] && kv chegada "接続経路" "SSH: $SSH_CIP -> $SSH_SIP:$SSH_SPORT"
  kv userland "ディストリビューション" "$OS_PRETTY"
  kv kernel "カーネル" "$K_REL ($K_MACH) — 提供元: $KV_INFER"
  kv isolamento "隔離" "$ISO_CHAIN"
  kv so_real "ホストの実 OS" "$HOST_OS [確信度: $HOST_CONF]"
  kv plataforma "プラットフォーム" "$PLAT${X86LVL:+, ${X86LVL%% *}}${USERBITS:+, ユーザーランド $USERBITS ビット}${ENDIAN:+, $ENDIAN}"
  kv cpu "実効 CPU" "$CPU_EFF_SUM"
  kv ram "実効 RAM" "$MEM_EFF_SUM"
  kvo gpu "GPU" "$GPU_SUM"
  kv disco "ディスク /" "$ROOT_USE"
  kv docker "Docker" "$DOCKER_SUM"
  kv dns "DNS" "$DNS_SUM"
  kv ip_publico "グローバル IP" "$PUB_SUM"
  endsec
  SUMMARY=$BODY; BODY=$_saved; J_SEC1=$_sj
}

findings_json() {
  printf '%s' "$FINDINGS" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' |
    awk -F "$TAB" 'BEGIN { printf "[" } NF >= 2 { printf "%s{\"nivel\": \"%s\", \"mensagem\": \"%s\"}", (n++ ? ", " : ""), $1, $2 } END { printf "]" }'
}

render() {
  if [ "$WANT_NET" = 1 ]; then NET_LABEL="参照済み (--public-ip)"; else NET_LABEL="未参照"; fi
  case $FORMAT in
    text)
      printf '%s\n' "${C_B}terreno.sh $VERSION${C_0} — 読み取り専用の環境調査"
      printf '%s\n' "${C_D}ホスト $HOST_N | ユーザー $U_NAME | $GEN_TS | 外部ネットワーク: $NET_LABEL${C_0}"
      printf '%s' "$SUMMARY"
      printf '\n%s\n' "${C_B}${C_C}== 所見 ==${C_0}"
      [ -n "$FINDINGS" ] || printf '  %s\n' "注意点は検出されなかった"
      findings_by_level ALTO | while IFS= read -r _m; do printf '  %s %s\n' "${C_R}${C_B}[高]${C_0}" "$_m"; done
      findings_by_level ATENCAO | while IFS= read -r _m; do printf '  %s %s\n' "${C_Y}[注意]${C_0}" "$_m"; done
      findings_by_level INFO | while IFS= read -r _m; do printf '  %s %s\n' "${C_C}[情報]${C_0}" "$_m"; done
      [ "$SUMMARY_ONLY" = 1 ] || printf '%s' "$BODY"
      printf '\n%s\n' "${C_D}取得不可 = ツールがないか権限がない。ホストに関する記述は推定であり、根拠を確認すること。${C_0}"
      ;;
    md)
      printf '# 環境調査: %s\n\n' "$HOST_N"
      # shellcheck disable=SC2016  # Markdown のバッククォート (リテラル)
      printf '> `terreno.sh` %s · %s · ユーザー `%s` · 外部ネットワーク: %s\n' "$VERSION" "$GEN_TS" "$U_NAME" "$NET_LABEL"
      printf '%s' "$SUMMARY"
      printf '\n## 所見\n\n'
      [ -n "$FINDINGS" ] || printf '%s\n' "注意点は検出されなかった。"
      findings_by_level ALTO | while IFS= read -r _m; do printf '%s\n' "- **高** — $_m"; done
      findings_by_level ATENCAO | while IFS= read -r _m; do printf '%s\n' "- **注意** — $_m"; done
      findings_by_level INFO | while IFS= read -r _m; do printf '%s\n' "- **情報** — $_m"; done
      [ "$SUMMARY_ONLY" = 1 ] || printf '%s' "$BODY"
      printf '\n---\n\n%s\n' "*取得不可 = ツールがないか権限がない。ホストに関する記述は推定であり、根拠を確認すること。*"
      ;;
    json)
      if [ "$WANT_NET" = 1 ]; then _jn=true; else _jn=false; fi
      printf '{\n  "meta": {"esquema": "terreno/1", "ferramenta": "terreno.sh", "versao": "%s", "familia": "%s", "gerado_em_utc": "%s", "host": "%s", "usuario": "%s", "rede_externa": %s},' \
        "$VERSION" "$OS_FAMILY" "$(jesc "$GEN_TS")" "$(jesc "$HOST_N")" "$(jesc "$U_NAME")" "$_jn"
      printf '%s,\n' "$SUMMARY"
      printf '  "achados": %s' "$(findings_json)"
      if [ "$SUMMARY_ONLY" = 1 ]; then printf '\n}\n'; else printf ',\n  "secoes": {%s\n  }\n}\n' "$BODY"; fi
      ;;
  esac
}

main() {
  step "基本情報";            init_base
  step "セッション";          probe_session
  step "システム";         probe_os
  step "隔離";      probe_isolation
  step "権限";     probe_priv
  step "ハードウェア";        probe_hw
  step "ストレージ";   probe_storage
  step "ネットワーク";            probe_net
  step "コンテナ";      probe_containers
  step "ソフトウェア";        probe_sw
  step "時刻";           probe_time
  case $OS_FAMILY in
    darwin) finding INFO "macOS 用コレクターは仕様に基づいて実装し、模擬出力でしか検証していない: 重要な項目は確認すること。" ;;
    bsd) finding INFO "$OS_KERNEL 用コレクターは仕様に基づいて実装し、模擬出力でしか検証していない: 重要な項目は確認すること。" ;;
    windows-posix) finding ATENCAO "Windows 上の POSIX レイヤー ($OS_KERNEL): ここに表示される内容は変換を経たもの。Windows 自体の計測には terreno.ps1 を使うこと。" ;;
    unix|outro) finding INFO "$OS_KERNEL 専用のコレクターはない: レポートは部分的。" ;;
  esac
  build_summary
  step_end
  if [ -n "$OUTFILE" ]; then
    render >"$OUTFILE" || die "$OUTFILE への書き込みに失敗"
    printf 'terreno.sh: レポート (%s) を %s に書き込んだ\n' "$FORMAT" "$OUTFILE" >&2
  else
    render
  fi
}

main
