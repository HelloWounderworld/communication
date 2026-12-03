#!/bin/sh
# =============================================================================
# varredura.sh — 「現場 (terreno)」の X 線検査: このマシンは Docker コンテナで
# サービス (AI モデル + バックエンド + フロントエンド) を安全に動かせる状態か?
#
# 対応 OS: Linux と macOS。Windows では varredura.cmd (varredura.ps1 を呼ぶ) を使う。
#
# 読み取り専用: インストールせず、設定を変更せず、イメージを pull せず、コンテナも
# 作成しない — ただし --testes 指定時は、すでにマシン上に「ある」イメージだけで
# 使い捨てコンテナを実行する。書き込むのは一時ファイル 1 つ (終了時に削除) と、
# 指定された場合の --saida のレポートのみ。
# root は不要。Docker を操作する予定のユーザーで実行すること: 確認対象は
# 「その」ユーザーのアクセス権である。
#
# 使い方:  sh varredura.sh [オプション]
#   --saida, --output FILE          レポートのコピー (色なし) を FILE にも書き込む
#   --testes, --tests               ローカルイメージによる動作テスト: 使い捨てコンテナを
#                                   1 つ実行し、NVIDIA GPU があればコンテナ内の GPU も確認
#   --imagem-gpu, --gpu-image IMG   GPU テストに使うローカルイメージ (--testes を含意)
#   --rede, --network               Docker Hub への到達性をテスト (外部接続を 1 回行う)
#   --sem-cor, --no-color           色なしで出力
#   --fatos, --facts FILE           収集したデータを KEY=VALUE 形式 (1 行に 1 キー) でも書き込む。
#                                   他のスクリプト (例: requisitos.sh) が読むためのもの。画面のレポートは
#                                   変わらない。読むときはパーサーを使い、決して "source" しないこと。
#
# 凡例: [OK] 充足 · [情報] 事実 · [注意] 用途次第
#       [不足] 検出内容に対して欠けている · [リスク] セキュリティ上の問題
# 終了コードは常に 0: 診断であって合否判定ではない。
# =============================================================================
set -u
VERSAO_SCRIPT="1.1"

SAIDA="" TESTES=0 IMG_GPU="" REDE=0 COR=1 FATOS="" FAT_TMP=""
[ -t 1 ] || COR=0
while [ $# -gt 0 ]; do
  case "$1" in
    --saida|--output)
      if [ $# -lt 2 ] || [ -z "$2" ]; then echo "$1 にはファイル名が必要" >&2; exit 2; fi
      SAIDA=$2; shift 2 ;;
    --testes|--tests) TESTES=1; shift ;;
    --imagem-gpu|--gpu-image)
      if [ $# -lt 2 ] || [ -z "$2" ]; then echo "$1 にはイメージ名が必要" >&2; exit 2; fi
      IMG_GPU=$2; TESTES=1; shift 2 ;;
    --rede|--network) REDE=1; shift ;;
    --sem-cor|--no-color) COR=0; shift ;;
    --fatos|--facts)
      if [ $# -lt 2 ] || [ -z "$2" ]; then echo "$1 にはファイル名が必要" >&2; exit 2; fi
      FATOS=$2; shift 2 ;;
    -h|--help) awk 'NR > 2 && /^# =+$/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) echo "不明なオプション: $1 (--help を参照)" >&2; exit 2 ;;
  esac
done
if [ -n "$SAIDA" ]; then
  COR=0
  # サブシェルで実行: 特殊組み込みコマンド (":") のリダイレクト失敗はスクリプト全体を終了させる (POSIX)
  if ! ( : > "$SAIDA" ) 2>/dev/null; then echo "$SAIDA に書き込めない (ディレクトリは存在するか? 権限はあるか?)" >&2; exit 2; fi
fi

if [ "$COR" = 1 ]; then
  ESC=$(printf '\033')
  C_OK="${ESC}[32m" C_AT="${ESC}[33m" C_FA="${ESC}[31m" C_RI="${ESC}[1;31m" C_DIM="${ESC}[2m" C_B="${ESC}[1m" C_0="${ESC}[0m"
else
  C_OK='' C_AT='' C_FA='' C_RI='' C_DIM='' C_B='' C_0=''
fi
TAB=$(printf '\t')

if [ -n "$FATOS" ]; then
  # 一時ファイルは書き込み先と同じディレクトリに作る: 最後の "mv" がアトミックになる (読み手が書きかけのファイルを見ない)
  case $FATOS in */*) _fd=${FATOS%/*}; [ -n "$_fd" ] || _fd=/ ;; *) _fd=. ;; esac
  if [ ! -d "$_fd" ] || ! FAT_TMP=$(mktemp "$_fd/.varredura-fatos.XXXXXX" 2>/dev/null); then
    echo "$FATOS に書き込めない (ディレクトリは存在するか? 権限はあるか?)" >&2; exit 2
  fi
fi
RES=$(mktemp "${TMPDIR:-/tmp}/varredura.XXXXXX") || { rm -f ${FAT_TMP:+"$FAT_TMP"}; exit 2; }
trap 'rm -f "$RES" ${FAT_TMP:+"$FAT_TMP"}' EXIT
trap 'exit 2' INT TERM

# ----------------------------------------------------------------------------- ユーティリティ
# (ユーティリティ内部の変数は "_" で始め、呼び出し側の変数を上書きしないようにする)
tem() { command -v "$1" >/dev/null 2>&1; }
sec() { printf '\n%s▶ %s%s\n' "$C_B" "$1" "$C_0"; }
kv() {  # 表示幅で桁揃えする。printf はバイト数で数えるので (バイト数 - 表示幅) を補正:
  # 継続バイト (\200-\277) を足し、3/4 バイト文字の先頭バイト (\340-\367 = 全角 2 桁) を引く
  _kc=$(( $(printf '%s' "$1" | LC_ALL=C tr -cd '\200-\277' | wc -c) - $(printf '%s' "$1" | LC_ALL=C tr -cd '\340-\367' | wc -c) ))
  _kf="  %-$((30 + _kc))s %s\n"
  # shellcheck disable=SC2059  # 書式は上で組み立てたもの (数値の幅のみ)
  printf "$_kf" "$1" "$2"
}
curto() { if [ "${#1}" -gt 160 ]; then printf '%s…' "$(printf '%s' "$1" | cut -c1-160)"; else printf '%s' "$1"; fi; }
# achado レベル 領域 "メッセージ" ["対処"] — 表示し、最後のまとめ用に記録する
achado() {
  _am=$(printf '%s' "$3" | tr '\t\n' '  '); _aa=$(printf '%s' "${4:-}" | tr '\t\n' '  ')
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$_am" "$_aa" >> "$RES"
  case $1 in
    OK) _at="${C_OK}[OK]${C_0}" ;; INFO) _at="[情報]" ;; ATENCAO) _at="${C_AT}[注意]${C_0}" ;;
    FALTA) _at="${C_FA}[不足]${C_0}" ;; RISCO) _at="${C_RI}[リスク]${C_0}" ;; *) _at="[$1]" ;;
  esac
  printf '  %s %s\n' "$_at" "$_am"
  if [ -n "$_aa" ]; then printf '      %s→ %s%s\n' "$C_DIM" "$_aa" "$C_0"; fi
  return 0
}
primeira() { printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | sed -n '1p' | cut -c1-200; }
gib()   { awk -v k="${1:-0}" 'BEGIN { printf "%.1f GiB", k / 1048576 }'; }      # 入力は KiB
gib_b() { awk -v b="${1:-0}" 'BEGIN { printf "%.1f GiB", b / 1073741824 }'; }   # 入力はバイト
mascarar() { printf '%s' "$1" | sed 's#//[^/@]*@#//***@#g'; }                     # URL 内の ユーザー:パスワード を隠す
contar() { grep -c . 2>/dev/null | tr -d ' '; }
# 領域コード (内部識別子。$RES に記録される) -> 表示名
area_ja() {
  case $1 in
    geral) echo 全般 ;; so) echo OS ;; cpu) echo CPU ;; disco) echo ディスク ;; docker) echo Docker ;;
    conteiner) echo コンテナ ;; seg) echo セキュリティ ;; gpu) echo GPU ;; rede) echo ネットワーク ;; teste) echo テスト ;;
    *) echo "$1" ;;
  esac
}
norm_arch() {
  case "$1" in x86_64|amd64) echo amd64 ;; aarch64|arm64) echo arm64 ;; armv7l|armhf) echo arm/v7 ;; *) echo "$1" ;; esac
}
ver_ge() {  # ver_ge A B → A >= B なら成功 (要素ごとに比較)
  awk -v a="$1" -v b="$2" 'BEGIN { na = split(a, x, "."); nb = split(b, y, "."); n = (na > nb ? na : nb)
    for (i = 1; i <= n; i++) { xi = (i <= na ? x[i] + 0 : 0); yi = (i <= nb ? y[i] + 0 : 0)
      if (xi > yi) exit 0; if (xi < yi) exit 1 } exit 0 }'
}
DISCOS_VISTOS=" "
# disco パス ラベル — パスを含むファイルシステムの空き容量
disco() {
  [ -e "$1" ] || return 0
  _dl=$(df -Pk "$1" 2>/dev/null | awk 'NR == 2')
  [ -n "$_dl" ] || return 0
  _dm=$(printf '%s\n' "$_dl" | awk '{ m = $6; for (i = 7; i <= NF; i++) m = m " " $i; print m }')
  _dkey=$(printf '%s\n' "$_dl" | awk '{ print $1 "|" $2 }')     # デバイス + サイズ: 同じディスクのバインドマウントを見分ける
  case $DISCOS_VISTOS in *" $_dkey "*) kv "$2" "上に表示済みのファイルシステムと同一 — $1"; return 0 ;; esac
  DISCOS_VISTOS="$DISCOS_VISTOS$_dkey "
  _dt=""
  if [ "$SO" = Linux ] && tem findmnt; then _dt=$(findmnt -no FSTYPE -T "$1" 2>/dev/null | head -n 1); fi
  kv "$2" "$(printf '%s\n' "$_dl" | awk '{ printf "空き %.1f GiB / 合計 %.1f GiB (使用率 %s)", $4 / 1048576, $2 / 1048576, $5 }')${_dt:+ · $_dt} — $1"
  _dk=$(printf '%s\n' "$_dl" | awk '{ print $4 }')
  if [ "${_dk:-0}" -lt 20971520 ]; then
    achado ATENCAO disco "$_dm ($2) の空きが 20 GiB 未満" "AI モデルを含むイメージは 1 つで数 GB になることが多い。インストール前に確認すること"
  fi
}
porta_sensivel() {  # 不必要にネットワークへ公開すべきでないサービス
  case $1 in
    5432) echo PostgreSQL ;; 3306) echo MySQL/MariaDB ;; 6379) echo Redis ;; 27017) echo MongoDB ;;
    9200) echo Elasticsearch/OpenSearch ;; 11434) echo "Ollama (認証なしの API)" ;; 6333|6334) echo Qdrant ;;
    19530) echo Milvus ;; 2375) echo "Docker API" ;; 8888) echo Jupyter ;; *) return 1 ;;
  esac
}
# 待ち受け中の TCP ポート: ソケットごとに "アドレス ポート" を 1 行
portas_escutando() {
  if [ "$SO" = Darwin ]; then
    netstat -an -p tcp 2>/dev/null | awk '$6 == "LISTEN" { a = $4; n = split(a, p, "."); pt = p[n]; print substr(a, 1, length(a) - length(pt) - 1), pt }'
    return 0
  fi
  _pr=""
  if tem ss; then
    _pr=$(ss -ltn 2>/dev/null | awk 'NR > 1 { a = $4; if (match(a, /:[0-9]+$/)) print substr(a, 1, RSTART - 1), substr(a, RSTART + 1) }')
  fi
  if [ -z "$_pr" ] && tem netstat; then
    _pr=$(netstat -ltn 2>/dev/null | awk '/LISTEN/ { a = $4; if (match(a, /:[0-9]+$/)) print substr(a, 1, RSTART - 1), substr(a, RSTART + 1) }')
  fi
  if [ -z "$_pr" ]; then
    _pr=$(awk 'function hex(h,   i, v) { v = 0; h = toupper(h); for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789ABCDEF", substr(h, i, 1)) - 1; return v }
      FNR > 1 && $4 == "0A" { split($2, a, ":"); ad = a[1]
        if (ad ~ /^0+$/) ad = "*"; else if (ad == "0100007F" || ad == "00000000000000000000000001000000") ad = "127.0.0.1"
        print ad, hex(a[2]) }' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
  fi
  printf '%s\n' "$_pr"
}

# Docker のブリッジ以外のホスト IPv4 ルート: "宛先/プレフィックス インターフェース" (ip または /proc/net/route)
rotas_ipv4() {
  if tem ip; then
    ip -4 route show 2>/dev/null | awk '$1 != "default" { dev = ""; for (i = 1; i < NF; i++) if ($i == "dev") dev = $(i + 1)
      if (dev ~ /^(docker0|br-)/) next; d = $1; if (d !~ /\//) d = d "/32"; print d, dev }'
  else
    awk 'function h2(s,   i, v) { v = 0; s = toupper(s); for (i = 1; i <= length(s); i++) v = v * 16 + index("0123456789ABCDEF", substr(s, i, 1)) - 1; return v }
      function ip4(h) { return h2(substr(h, 7, 2)) "." h2(substr(h, 5, 2)) "." h2(substr(h, 3, 2)) "." h2(substr(h, 1, 2)) }
      function bits(h,   n, v, i) { n = 0; for (i = 1; i <= 8; i += 2) { v = h2(substr(h, i, 2)); while (v > 0) { n += v % 2; v = int(v / 2) } } return n }
      NR > 1 && $2 != "00000000" && $1 !~ /^(docker0|br-)/ { print ip4($2) "/" bits($8), $1 }' /proc/net/route 2>/dev/null
  fi
}

SO=$(uname -s 2>/dev/null)
ARCH=$(uname -m 2>/dev/null)
ROSETTA=0
if [ "$SO" = Darwin ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" = 1 ]; then ARCH=arm64; ROSETTA=1; fi
USUARIO=$(id -un 2>/dev/null)
UID_ATUAL=$(id -u 2>/dev/null)
ENGINE=0 IS_DESKTOP=0 ROOTLESS=0 USERNS=0 EH_WSL=0 NV=0 INIT="" SECUREBOOT=0 EXPOSTO=0
E_VER="" E_OS="" E_ROOT="" E_RUNTIMES="" E_SEC="" E_KERNEL="" E_ERRO="" DAEMON_JSON="" API_EVID="" PORTAS="" DPORTAS=""
HUMANOS=0 MEMBROS_DOCKER=""

# ----------------------------------------------------------------------------- 0
cabecalho() {
  printf '%sコンテナ実行環境のスキャン — v%s%s\n' "$C_B" "$VERSAO_SCRIPT" "$C_0"
  kv "日時" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  kv "マシン (ホスト名)" "$(uname -n)"
  kv "ユーザー" "$USUARIO (uid $UID_ATUAL)"
  if [ "$UID_ATUAL" -eq 0 ]; then
    achado INFO geral "root で実行中: 確認される Docker へのアクセス権は root のものであり、実際に操作するユーザーのものではない"
  fi
  if [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then
    achado ATENCAO geral "このスキャンはコンテナの「内側」で実行されている: データはマシンではなくコンテナを表す" "マシン (ホスト) 上で直接実行すること"
  fi
}

# ----------------------------------------------------------------------------- 1
so_sec() {
  sec "オペレーティングシステム"
  case $SO in
    Linux)
      os_pretty=""
      [ -r /etc/os-release ] && os_pretty=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | tr -d '"')
      kv "ディストリビューション" "${os_pretty:-不明}"
      kv "カーネル" "$(uname -r)"
      kv "アーキテクチャ" "$ARCH → イメージは linux/$(norm_arch "$ARCH")"
      if [ -d /run/systemd/system ]; then INIT=systemd; else INIT=$(cat /proc/1/comm 2>/dev/null); fi
      kv "init システム" "${INIT:-?}"
      if tem systemd-detect-virt; then
        virt=$(systemd-detect-virt 2>/dev/null)
        [ "$virt" = none ] && virt="物理マシン (仮想化は未検出)"
        cont=$(systemd-detect-virt --container 2>/dev/null)
        if [ -n "$cont" ] && [ "$cont" != none ] && [ ! -f /.dockerenv ] && [ ! -f /run/.containerenv ]; then
          achado ATENCAO so "systemd がコンテナ環境 ($cont) を検出: データはマシンではなくコンテナを表している可能性がある" "マシン (ホスト) 上で直接実行すること"
        fi
      elif grep -qw hypervisor /proc/cpuinfo 2>/dev/null; then virt="VM (ハイパーバイザーを検出)"
      else virt="おそらく物理マシン"; fi
      kv "マシンの種類" "${virt:-?}"
      if grep -qi microsoft /proc/version 2>/dev/null; then
        EH_WSL=1
        achado INFO so "WSL (Windows) 上の Linux: GPU、メモリ、ディスクは Windows 側のもの — Windows 側でも varredura.cmd を実行すること"
      fi
      pm=""; for p in apt-get dnf yum zypper pacman apk; do if tem "$p"; then pm=$p; break; fi; done
      kv "パッケージマネージャー" "${pm:-?}"
      ;;
    Darwin)
      kv "システム" "$(sw_vers -productName 2>/dev/null) $(sw_vers -productVersion 2>/dev/null) (ビルド $(sw_vers -buildVersion 2>/dev/null))"
      kv "カーネル" "$(uname -r)"
      kv "アーキテクチャ" "$ARCH → イメージは linux/$(norm_arch "$ARCH")"
      [ "$ROSETTA" = 1 ] && achado INFO so "この端末は Rosetta 下で動作中 (x86_64 をエミュレート)。マシンは Apple Silicon"
      if [ "$ARCH" = arm64 ]; then
        if [ -e /Library/Apple/usr/share/rosetta/rosetta ] || /usr/bin/pgrep -q oahd 2>/dev/null; then
          achado INFO so "Rosetta 2 インストール済み: Docker Desktop は amd64 イメージをエミュレートできる (低速で、一部は失敗する)"
        else
          achado ATENCAO so "Rosetta 2 未インストール: amd64 専用イメージは低速なエミュレーション (QEMU) で動くか、失敗する" "softwareupdate --install-rosetta --agree-to-license"
        fi
      fi
      ;;
    *)
      achado ATENCAO so "このスクリプトが認識しないシステム '$SO'" "Windows では varredura.cmd を使うこと"
      ;;
  esac
}

# ----------------------------------------------------------------------------- 2
hw_sec() {
  sec "CPU、メモリ、ディスク"
  if [ "$SO" = Linux ]; then
    modelo=$(awk -F: '/^model name/ { sub(/^[ \t]+/, "", $2); print $2; exit }' /proc/cpuinfo 2>/dev/null)
    if [ -z "$modelo" ] && tem lscpu; then modelo=$(lscpu 2>/dev/null | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1); fi
    kv "CPU" "${modelo:-?}"
    kv "スレッド数 (論理)" "$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null)"
    FLAGS=" $(awk -F: '/^(flags|Features)[ \t]*:/ { print $2; exit }' /proc/cpuinfo 2>/dev/null) "
    tf() { case "$FLAGS" in *" $1 "*) return 0 ;; esac; return 1; }
    case $ARCH in
      x86_64|amd64)
        lst=""; for f in sse4_2 avx avx2 fma f16c avx512f avx512bw avx512vl avx512_vnni avx512_bf16 amx_tile; do tf "$f" && lst="$lst $f"; done
        kv "AI に有用な命令セット" "${lst:- 確認対象はいずれもなし}"
        nivel=1
        tf cx16 && tf lahf_lm && tf popcnt && tf sse4_1 && tf sse4_2 && tf ssse3 && nivel=2
        [ $nivel = 2 ] && tf avx && tf avx2 && tf bmi1 && tf bmi2 && tf f16c && tf fma && tf abm && tf movbe && tf xsave && nivel=3
        [ $nivel = 3 ] && tf avx512f && tf avx512bw && tf avx512cd && tf avx512dq && tf avx512vl && nivel=4
        kv "マイクロアーキテクチャレベル" "x86-64-v$nivel"
        if ! tf avx2; then
          achado ATENCAO cpu "CPU が AVX2 非対応" "AVX2 前提でビルドされた AI 関連バイナリは 'Illegal instruction' で異常終了する。使用するイメージの要件を確認すること"
        fi
        if tf vmx || tf svm; then kv "ハードウェア仮想化支援" "公開されている (VT-x/AMD-V)"; else kv "ハードウェア仮想化支援" "このシステムには公開されていない"; fi
        ;;
      aarch64|arm64)
        lst=""; for f in asimd sve sve2 i8mm bf16; do tf "$f" && lst="$lst $f"; done
        kv "AI に有用な命令セット" "${lst:- 確認対象はいずれもなし}"
        ;;
    esac
    [ -e /dev/kvm ] && kv "/dev/kvm" "あり (KVM 利用可能)"
    mt=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo); ma=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
    st=$(awk '/^SwapTotal:/ { print $2 }' /proc/meminfo); sf=$(awk '/^SwapFree:/ { print $2 }' /proc/meminfo)
    kv "RAM" "合計 $(gib "$mt") · 現在利用可能 $(gib "$ma")"
    kv "スワップ" "合計 $(gib "$st") · 空き $(gib "$sf")"
    shm=$(df -Pk /dev/shm 2>/dev/null | awk 'NR == 2 { print $2 }')
    [ -n "$shm" ] && kv "ホストの /dev/shm" "$(gib "$shm")"
    # shellcheck disable=SC3045  # ulimit -n は dash、bash、busybox、zsh にある
    kv "nofile 上限 (ulimit -n)" "$(ulimit -n 2>/dev/null || echo '?')"
  elif [ "$SO" = Darwin ]; then
    kv "CPU" "$(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
    kv "コア数" "物理 $(sysctl -n hw.physicalcpu 2>/dev/null) · 論理 $(sysctl -n hw.ncpu 2>/dev/null)"
    kv "RAM" "$(gib_b "$(sysctl -n hw.memsize 2>/dev/null)")"
    kv "スワップ" "$(sysctl -n vm.swapusage 2>/dev/null)"
    if [ "$ARCH" = x86_64 ]; then
      feats=$(sysctl -n machdep.cpu.features machdep.cpu.leaf7_features 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr '\n' ' ')
      case " $feats " in *" avx2 "*) kv "AVX2" "あり" ;; *) achado ATENCAO cpu "CPU が AVX2 非対応" "AVX2 前提でビルドされた AI 関連バイナリはこの CPU では実行できない" ;; esac
    fi
    [ "$(sysctl -n kern.hv_support 2>/dev/null)" = 1 ] && kv "仮想化 (Hypervisor.framework)" "対応"
  fi
  disco / "ディスク (ルート)"
  if [ -n "${HOME:-}" ] && [ "$HOME" != / ]; then disco "$HOME" "ディスク (ホーム)"; fi
}

# ----------------------------------------------------------------------------- 3
dica_instalar() {
  if [ "$SO" = Darwin ]; then
    printf '%s' "Docker Desktop: https://docs.docker.com/desktop/setup/install/mac-install/ (大企業での商用利用には有償サブスクリプションが必要)"
  else
    printf '%s' "Docker Engine: https://docs.docker.com/engine/install/ (無償。公式リポジトリからの導入を推奨)"
  fi
}

diagnostico_daemon() {
  _sock=${DOCKER_HOST:-unix:///var/run/docker.sock}; _ctx=$(docker context show 2>/dev/null)
  case $1 in
    *"permission denied"*)
      achado FALTA docker "ユーザー $USUARIO には Docker のソケット ($_sock) への権限がない" \
        "今すぐ調べるなら sudo で実行。継続利用なら docker グループ (root と同等) か rootless モード" ;;
    *connect*|*"daemon running"*|*"no such file"*|*refused*)
      _sp=${_sock#unix://}
      if [ -n "${DOCKER_HOST:-}" ] && [ "$_sp" != "$_sock" ] && [ ! -S "$_sp" ]; then
        achado FALTA docker "DOCKER_HOST が存在しない $_sp を指している" "修正するか削除する: unset DOCKER_HOST"
      elif [ -n "$_ctx" ] && [ "$_ctx" != default ] && [ "$_ctx" != desktop-linux ] && [ -z "${DOCKER_HOST:-}" ]; then
        achado FALTA docker "有効な Docker コンテキストは '$_ctx' だが、そのデーモンが応答しない" "docker context use default"
      elif [ "$SO" = Darwin ]; then
        achado FALTA docker "Docker Desktop (または他のエンジン) が起動していない" "Docker Desktop を起動してから再度スキャンする"
      else
        achado FALTA docker "Docker サービスが起動していない" "sudo systemctl start docker   (自動起動: sudo systemctl enable docker)"
      fi ;;
    *)
      achado FALTA docker "デーモンとの通信でエラー: $(primeira "$1")" "手動で確認: docker info" ;;
  esac
}

ler_daemon_json() {
  _rl="${XDG_CONFIG_HOME:-$HOME/.config}/docker/daemon.json"   # rootless はここを、rootful は /etc を読む
  for _f in "$_rl" /etc/docker/daemon.json "$HOME/.docker/daemon.json"; do
    if [ "$ROOTLESS" = 1 ]; then [ "$_f" = "$_rl" ] || continue; elif [ "$_f" = "$_rl" ]; then continue; fi
    [ -r "$_f" ] || continue
    DAEMON_JSON=$_f
    kv "daemon.json" "$_f"
    kv "  設定済みのキー" "$(grep -o '"[A-Za-z0-9_-]*"[[:space:]]*:' "$_f" 2>/dev/null | tr -d '": ' | sort -u | tr '\n' ' ')"
    return 0
  done
  kv "daemon.json" "見つからないか読めない (既定の設定)"
}

docker_sec() {
  sec "Docker とその他のコンテナランタイム"
  if ! tem docker; then
    achado FALTA docker "Docker CLI が見つからない" "$(dica_instalar)"
  else
    p=$(command -v docker)
    kv "Docker CLI" "$p — $(docker --version 2>/dev/null)"
    case $p in /snap/*) achado ATENCAO docker "Docker が snap でインストールされている (Docker 社ではなく Canonical がパッケージング): confinement によりホーム外のバインドマウントが妨げられることがある" "公式リポジトリの Docker Engine を推奨 (docs.docker.com/engine/install)" ;; esac
    [ -n "${DOCKER_HOST:-}" ] && kv "DOCKER_HOST" "$(mascarar "$DOCKER_HOST")"
    ctx=$(docker context show 2>/dev/null) && kv "有効なコンテキスト" "$ctx"
    out=$(docker version --format '{{.Server.Version}}' 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$out" ]; then ENGINE=1; else E_ERRO=$out; diagnostico_daemon "$out"; fi
  fi
  if [ "$SO" = Darwin ] && [ -d /Applications/Docker.app ]; then
    ddv=$(defaults read /Applications/Docker.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null)
    kv "Docker Desktop (アプリ)" "インストール済み${ddv:+ — バージョン $ddv}"
    raw="$HOME/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
    if [ -f "$raw" ]; then kv "Docker Desktop の仮想ディスク" "使用中 $(gib "$(du -sk "$raw" 2>/dev/null | awk '{ print $1 }')") — $raw"; fi
  fi

  if [ "$ENGINE" = 1 ]; then
    # shellcheck disable=SC2016  # Go テンプレート: $ は Docker 側のもので、シェルのものではない
    fmt='ServerVersion={{.ServerVersion}}
OperatingSystem={{.OperatingSystem}}
KernelVersion={{.KernelVersion}}
OSType={{.OSType}}
Architecture={{.Architecture}}
NCPU={{.NCPU}}
MemTotal={{.MemTotal}}
Driver={{.Driver}}
DockerRootDir={{.DockerRootDir}}
CgroupDriver={{.CgroupDriver}}
CgroupVersion={{.CgroupVersion}}
LoggingDriver={{.LoggingDriver}}
DefaultRuntime={{.DefaultRuntime}}
Runtimes={{range $k, $v := .Runtimes}}{{$k}} {{end}}
SecurityOptions={{range .SecurityOptions}}{{.}} {{end}}
LiveRestore={{.LiveRestoreEnabled}}
Containers={{.Containers}}
Running={{.ContainersRunning}}
Images={{.Images}}
HttpProxy={{.HTTPProxy}}
HttpsProxy={{.HTTPSProxy}}
NoProxy={{.NoProxy}}
Insecure={{range .RegistryConfig.InsecureRegistryCIDRs}}{{.}} {{end}}
Mirrors={{range .RegistryConfig.Mirrors}}{{.}} {{end}}'
    info=$(docker info --format "$fmt" 2>/dev/null) || info=$(docker info --format 'ServerVersion={{.ServerVersion}}
OperatingSystem={{.OperatingSystem}}
Architecture={{.Architecture}}
NCPU={{.NCPU}}
MemTotal={{.MemTotal}}
Driver={{.Driver}}
DockerRootDir={{.DockerRootDir}}' 2>/dev/null)
    g() { printf '%s\n' "$info" | sed -n "s/^$1=//p" | head -n 1; }
    E_VER=$(g ServerVersion); E_OS=$(g OperatingSystem); E_ROOT=$(g DockerRootDir); E_RUNTIMES=$(g Runtimes)
    E_SEC=$(g SecurityOptions); E_KERNEL=$(g KernelVersion)
    case " $E_SEC " in *name=rootless*) ROOTLESS=1 ;; esac
    case " $E_SEC " in *name=userns*) USERNS=1 ;; esac
    kv "エンジン" "$E_VER · $E_OS · $(g OSType)/$(g Architecture)"
    if ! ver_ge "${E_VER%%[-+]*}" 25.0; then
      achado ATENCAO docker "Docker Engine $E_VER は古い (2024 年 1 月の 25.0 より前) ため、Docker プロジェクトのサポート対象外" "ディストリビューションのパッケージ (docker.io) なら、公式リポジトリの Docker Engine を検討すること"
    fi
    case $E_OS in *"Docker Desktop"*)
      IS_DESKTOP=1
      kv "エンジン VM のカーネル" "${E_KERNEL:-?}"
      achado INFO docker "Docker Desktop: コンテナは VM 内で動く — エンジンの CPU、RAM、ディスクは VM のもの"
      achado INFO docker "Docker Desktop のライセンス: 個人利用、教育、オープンソース、および従業員 250 人未満「かつ」年間売上 1,000 万米ドル未満の企業は無償。それ以外は有償サブスクリプションが必要" ;;
    esac
    kv "エンジンから見たリソース" "$(g NCPU) CPU · RAM $(gib_b "$(g MemTotal)")"
    ds=$(docker info --format '{{range .DriverStatus}}{{index . 0}}={{index . 1}};{{end}}' 2>/dev/null)
    case $ds in *io.containerd.snapshotter*) store=containerd ;; *) store="従来型 (graphdriver)" ;; esac
    kv "ストレージ" "$(g Driver) · イメージストア $store · $E_ROOT"
    if [ "$IS_DESKTOP" = 0 ]; then
      disco "$E_ROOT" "ディスク (Docker のデータ)"
      if [ "$store" = containerd ] && [ "$ROOTLESS" = 0 ]; then disco /var/lib/containerd "ディスク (containerd)"; fi
    fi
    cgv=$(g CgroupVersion)
    [ -n "$cgv" ] && kv "cgroup" "v$cgv ($(g CgroupDriver))"
    kv "ランタイム" "${E_RUNTIMES:-?}(既定: $(g DefaultRuntime))"
    kv "エンジンのセキュリティ" "${E_SEC:-?}"
    kv "live-restore" "$(g LiveRestore)"
    kv "コンテナ / イメージ" "$(g Containers) 個中 $(g Running) 個が実行中 · イメージ $(g Images) 個"
    hp=$(g HttpProxy); hsp=$(g HttpsProxy)
    [ -n "$hp" ] && kv "デーモンの HTTP プロキシ" "$(mascarar "$hp")"
    [ -n "$hsp" ] && kv "デーモンの HTTPS プロキシ" "$(mascarar "$hsp")"
    [ -n "$hp$hsp" ] && kv "  デーモンの no_proxy" "$(curto "$(g NoProxy)")"
    mir=$(g Mirrors); [ -n "$mir" ] && kv "レジストリのミラー" "$mir"
    ins=$(g Insecure | tr ' ' '\n' | grep -v -e '^127\.0\.0\.0/8$' -e '^::1/128$' -e '^$' | tr '\n' ' ')
    [ -n "$ins" ] && achado RISCO docker "TLS なしのレジストリ (insecure-registries): $ins" "TLS を使うか、信頼できるネットワークに限定すること"
    ler_daemon_json
    log=$(g LoggingDriver)
    kv "既定のログドライバー" "${log:-?}"
    if [ "$log" = json-file ] && { [ -z "$DAEMON_JSON" ] || ! grep -q '"max-size"' "$DAEMON_JSON" 2>/dev/null; }; then
      achado ATENCAO docker "json-file ログがローテーションなし (Docker の既定): 出力の多いコンテナはディスクを使い切りうる" \
        'daemon.json で: "log-opts": {"max-size": "10m", "max-file": "3"}  (または "log-driver": "local")'
    fi
    avisos=$(docker info --format '{{range .Warnings}}{{println .}}{{end}}' 2>/dev/null)
    while IFS= read -r w; do
      case $w in
        *"API is accessible"*) API_EVID="$API_EVID aviso-docker-info" ;;   # 「セキュリティ」の項で扱う
        WARNING:*) achado ATENCAO docker "docker info の警告: ${w#WARNING: }" ;;
      esac
    done <<EOF
$avisos
EOF
    docker system df --format '{{.Type}}: {{.Size}} — 回収可能: {{.Reclaimable}}' 2>/dev/null | sed 's/^/  · /'
  fi

  if tem docker; then
    cv=$(docker compose version --short 2>/dev/null)
    if [ -n "$cv" ]; then
      achado OK docker "Docker Compose $cv (プラグイン)"
    elif tem docker-compose; then
      lv=$(docker-compose version --short 2>/dev/null)
      if ver_ge "${lv:-0}" 2.0.0; then achado OK docker "docker-compose $lv (スタンドアロンバイナリ v2)"
      else achado FALTA docker "廃止済みの docker-compose v1 ($lv) しかない" "docker compose プラグインをインストールする (https://docs.docker.com/compose/install/)"; fi
    else
      achado FALTA docker "Docker Compose がない (相互接続する複数コンテナの運用に必要)" "https://docs.docker.com/compose/install/"
    fi
    bx=$(docker buildx version 2>/dev/null | awk '{ print $2; exit }')
    kv "Buildx (マルチ arch ビルド)" "${bx:-なし}"
  fi
  outros=""
  for r in podman nerdctl ctr colima limactl orb rdctl; do tem "$r" && outros="$outros $r"; done
  [ -n "$outros" ] && kv "その他のランタイム/ツール" "${outros# }"
  if [ "$SO" = Linux ] && [ "$INIT" = systemd ] && tem systemctl && tem docker && [ "$IS_DESKTOP" = 0 ]; then
    if [ "$ROOTLESS" = 1 ]; then
      kv "docker サービス (rootless)" "$(systemctl --user is-active docker 2>/dev/null) / ログイン時の自動起動: $(systemctl --user is-enabled docker 2>/dev/null)"
      lg=$(loginctl show-user "$USUARIO" -p Linger --value 2>/dev/null)
      if [ "$lg" = no ]; then
        achado ATENCAO docker "linger が無効: $USUARIO がセッションを終えると rootless Docker も停止する" "sudo loginctl enable-linger $USUARIO"
      fi
    else
      at=$(systemctl is-active docker 2>/dev/null); en=$(systemctl is-enabled docker 2>/dev/null)
      kv "docker サービス (systemd)" "${at:-?} / 起動時の自動起動: ${en:-?}"
      if [ "$en" = disabled ] && [ "$(systemctl is-enabled docker.socket 2>/dev/null)" != enabled ]; then
        achado ATENCAO docker "Docker が起動時に自動で開始しない" "sudo systemctl enable docker containerd"
      fi
    fi
  fi
}

# ----------------------------------------------------------------------------- 4
# inspect はテンプレートを missingkey=error で評価する: 欠けうるキー (healthcheck のない
# コンテナの Health、バインドマウントの Name、--size なしの SizeRw) は欠損を許す "index" で読む。
# shellcheck disable=SC2016  # Go テンプレート: $ は Docker 側のもので、シェルのものではない
FMT_INS='{{.Name}}|{{.Config.Image}}|{{.State.Status}}|{{with index .State "Health"}}{{.Status}}{{end}}|{{.HostConfig.Privileged}}|{{.HostConfig.NetworkMode}}|{{.HostConfig.IpcMode}}|{{.HostConfig.ShmSize}}|{{with index .HostConfig "DeviceRequests"}}gpu{{end}}|{{.HostConfig.Runtime}}|{{.Config.User}}|{{.HostConfig.RestartPolicy.Name}}|{{index . "SizeRw"}}|{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{.HostIp}}={{.HostPort}}={{$p}} {{end}}{{end}}|{{range .Mounts}}{{.Type}}:{{with index . "Name"}}{{.}}{{else}}{{.Source}}{{end}}>{{.Destination}}{{if not .RW}}(ro){{end}};{{end}}'
# 入力: "docker diff" の出力。変更物を含むという理由だけで現れるディレクトリと揮発性のパスは
# 無視し、コンテナ内にダウンロードされたモデルを数える。出力: 件数|モデル数|例
# shellcheck disable=SC2016  # awk プログラム: $ は awk のもの
AWK_DRIFT='
BEGIN { nd = split(D, dst, ";") }
{ p = substr($0, 3)
  q = p; while ((i = match(q, "/[^/]*$")) > 1) { q = substr(q, 1, i - 1); anc[q] = 1 }
  for (k = 1; k <= nd; k++) if (dst[k] != "" && (p == dst[k] || index(p, dst[k] "/") == 1)) next
  np++; paths[np] = p }
END { c = 0; m = 0; ex = ""
  for (k = 1; k <= np; k++) { p = paths[k]
    if (p in anc) continue
    if (p ~ "/[.]cache/(huggingface|torch)(/|$)" || p ~ "/[.]ollama/models(/|$)") m++
    if (p ~ "^/(tmp|var/tmp|run|var/run|var/log|var/cache|proc|dev|sys)(/|$)") continue
    if (p ~ "/__pycache__/" || p ~ "[.]pyc$" || p ~ "/[.](bash|python|ash|sh)_history$" || p ~ "/[.](viminfo|lesshst|wget-hsts)$") continue
    c++; if (c <= 3) ex = ex (c > 1 ? ", " : "") p }
  printf "%d|%d|%s\n", c, m, ex }'

conteiner_um() {
  if ! _l=$(docker inspect --size --format "$FMT_INS" "$1" 2>&1); then
    if ! _l=$(docker inspect --format "$FMT_INS" "$1" 2>&1); then
      achado INFO conteiner "コンテナ $1 を解析できなかった: $(primeira "$_l")"; return 0
    fi
  fi
  IFS='|' read -r c_nome c_img c_st c_hl c_priv c_net c_ipc c_shm c_gpu c_rt c_usr c_rst c_srw c_pts c_mnts <<EOF
$_l
EOF
  c_nome=${c_nome#/}
  printf '  • %s  [%s]  %s%s\n' "$c_nome" "$c_img" "$c_st" "${c_hl:+ ($c_hl)}"
  if [ -n "$c_pts" ]; then
    printf '      ポート: %s\n' "$(printf '%s\n' "$c_pts" | tr ' ' '\n' | awk -F= 'NF >= 3 { ip = $1; if (ip == "" || ip == "0.0.0.0" || ip == "::") ip = "*"
      k = ip ":" $2 "→" $3; if (!(k in s)) { s[k] = 1; o = o (o == "" ? "" : ", ") k } } END { print o }')"
  fi
  if [ -n "$c_mnts" ]; then
    printf '      マウント (イメージ外のデータ): %s\n' "$(printf '%s' "$c_mnts" | tr ';' '\n' | awk 'NF { i = index($0, ":"); t = substr($0, 1, i - 1); r = substr($0, i + 1); j = 0
      for (k = length(r); k > 0; k--) if (substr(r, k, 1) == ">") { j = k; break }
      if (j == 0) next
      o = o (o == "" ? "" : "; ") t " " substr(r, 1, j - 1) " → " substr(r, j + 1) } END { print o }')"
  fi
  [ "$c_priv" = true ] && achado RISCO conteiner "'$c_nome' が --privileged で実行されている (ホストへの広範なアクセス)" "privileged を外し、必要なケーパビリティ/デバイスだけを付与すること"
  case ";$c_mnts" in *";bind:/var/run/docker.sock>"*|*";bind:/run/docker.sock>"*)
    achado RISCO conteiner "'$c_nome' が Docker のソケットをマウントしている: このコンテナを制御できる者はマシンを制御できる" "避けること。不可欠なら最小権限のソケットプロキシを使う" ;;
  esac
  case ";$c_mnts" in *";bind:/>"*) achado RISCO conteiner "'$c_nome' がホストのルート (/) をマウントしている" ;; esac
  [ "$c_net" = host ] && achado ATENCAO conteiner "'$c_nome' がホストのネットワークを使用 (ネットワーク隔離なし)"
  if [ "$c_st" = running ]; then
    case $c_usr in ""|root|0|0:*|root:*) comoroot=$((comoroot + 1)) ;; esac
    case $c_rst in ""|no) achado INFO conteiner "'$c_nome' はマシンの再起動後に自動復帰しない (restart: no)" ;; esac
    [ "$c_hl" = unhealthy ] && achado ATENCAO conteiner "'$c_nome' が unhealthy (healthcheck が失敗中)" "確認: docker inspect --format '{{json .State.Health}}' $c_nome"
    _vistos=" "
    while IFS= read -r _b; do
      [ -n "$_b" ] || continue
      _ip=${_b%%=*}; _r=${_b#*=}; _hp=${_r%%=*}; _cp=${_r#*=}; _cp=${_cp%%/*}
      case $_ip in ""|0.0.0.0|::) EXPOSTO=1 ;; *) continue ;; esac
      case $_vistos in *" $_hp "*) continue ;; esac
      _vistos="$_vistos$_hp "
      _svc=$(porta_sensivel "$_cp") || continue
      achado ATENCAO conteiner "'$c_nome' が $_svc (コンテナのポート $_cp) をホストの全インターフェースのポート $_hp で公開: ネットワーク上の他マシンからアクセス可能" \
        "他のコンテナからしか使わないなら 'ports:' を削除 (compose の内部ネットワークを使う)。ローカルアクセスのみなら 127.0.0.1:$_hp:$_cp で公開する"
    done <<EOF
$(printf '%s\n' "$c_pts" | tr ' ' '\n')
EOF
  fi
  if [ "$c_gpu" = gpu ] || [ "$c_rt" = nvidia ]; then
    _mb=$(awk -v b="${c_shm:-0}" 'BEGIN { printf "%d", b / 1048576 }')
    if [ "$c_ipc" != host ] && [ "$_mb" -le 64 ]; then
      achado ATENCAO conteiner "'$c_nome' は GPU を使うが /dev/shm が $_mb MB (Docker の既定)" "マルチワーカーの DataLoader を使う PyTorch は通常これより多く必要: compose で shm_size: \"2gb\""
    else
      achado INFO conteiner "'$c_nome' は GPU を使用 (/dev/shm: $_mb MB${c_ipc:+, ipc=$c_ipc})"
    fi
  fi
  _dst=$(printf '%s' "$c_mnts" | tr ';' '\n' | sed -n 's/(ro)$//; s/.*>\([^>]*\)$/\1/p' | tr '\n' ';')   # マウントポイント
  _dr=$(docker diff "$1" 2>/dev/null | sort -k2 | awk -v D="$_dst" "$AWK_DRIFT")
  _dc=${_dr%%|*}; _r=${_dr#*|}; _dmod=${_r%%|*}; _dx=${_r#*|}
  _sz=""
  case $c_srw in ''|*[!0-9]*) ;; *)
    if [ "$c_srw" -gt 0 ]; then _sz=$(awk -v b="$c_srw" 'BEGIN { if (b >= 1073741824) printf "%.1f GB", b / 1073741824; else printf "%.1f MB", b / 1048576 }'); fi ;;
  esac
  if [ "${_dc:-0}" -gt 0 ]; then
    achado ATENCAO conteiner "'$c_nome' のコンテナ内で $_dc 個のファイルが作成/変更されている${_sz:+ (書き込み可能レイヤー: $_sz)} — これはイメージには「含まれない」" \
      "確認: docker diff $c_nome   (例: $_dx)。コード/設定は Dockerfile へ、データはボリュームへ移すこと"
  fi
  if [ "${_dmod:-0}" -gt 0 ]; then
    achado ATENCAO conteiner "'$c_nome' はダウンロードしたモデル (Hugging Face/Torch/Ollama のキャッシュ) をコンテナ内に保持している: インターネットのないマシンにはそれらは存在しない" \
      "キャッシュをボリュームにマウントする (例: HF_HOME をボリュームに向ける) か、重みをイメージに含めること"
  fi
  return 0
}

conteineres_sec() {
  [ "$ENGINE" = 1 ] || return 0
  sec "既存のコンテナとプロジェクト"
  if docker compose version >/dev/null 2>&1; then
    cls=$(docker compose ls -a 2>/dev/null) || cls=$(docker compose ls 2>/dev/null)
    np=$(printf '%s\n' "$cls" | sed '1d' | contar)
    if [ "${np:-0}" -gt 0 ]; then
      kv "Compose プロジェクト" "$np (CONFIG FILES = 各 compose ファイルの場所)"
      printf '%s\n' "$cls" | sed 's/^/    /'
    else
      kv "Compose プロジェクト" "なし"
    fi
  fi
  total=$(docker ps -aq 2>/dev/null | contar)
  if [ "${total:-0}" -eq 0 ]; then kv "コンテナ" "なし"; return 0; fi
  kv "コンテナ" "$total (新しい順に最大 30 個を解析)"
  DPORTAS=$(docker ps --format '{{.Ports}}' 2>/dev/null | tr ',' '\n' | sed -n 's/.*:\([0-9][0-9]*\)\(-[0-9]*\)\{0,1\}->.*/\1/p' | sort -n -u | tr '\n' ' ')
  comoroot=0
  for id in $(docker ps -aq 2>/dev/null | head -n 30); do conteiner_um "$id"; done
  [ "$total" -gt 30 ] && printf '    … ほか %s 個のコンテナは未解析\n' "$((total - 30))"
  [ "$comoroot" -gt 0 ] && achado INFO conteiner "実行中のコンテナのうち $comoroot 個がコンテナ内で root として動作 (一般的だが安全性は低い)"
  return 0
}

# ----------------------------------------------------------------------------- 5
api_tcp() {
  _remoto="" _local=""
  case "$API_EVID" in *aviso-docker-info*) _remoto="docker info 自身が警告している" ;; esac
  _ads=$(printf '%s\n' "$PORTAS" | awk '$2 == 2375 { print $1 }' | sort -u)
  while IFS= read -r _ad; do   # "for x in $(...)" ではなく while-read: アドレス "*" がグロブ展開されてしまうため
    case $_ad in
      "") ;;
      127.0.0.1|::1|"[::1]") _local="ポート 2375 ($_ad)" ;;
      "*"|0.0.0.0|"[::]"|::) _remoto="${_remoto:+$_remoto; }ポート 2375 が全インターフェースで開放" ;;
      *) _remoto="${_remoto:+$_remoto; }ポート 2375 が $_ad で開放" ;;
    esac
  done <<EOF
$_ads
EOF
  _cfgs="/etc/docker/daemon.json /etc/default/docker /etc/sysconfig/docker"
  for _f in /etc/systemd/system/docker.service.d/*.conf; do [ -r "$_f" ] && _cfgs="$_cfgs $_f"; done
  # shellcheck disable=SC2086  # ファイルのリスト: 分割は意図的
  _tcp=$(grep -hs 'tcp://' $_cfgs 2>/dev/null | head -n 1)
  if [ -n "$_tcp" ]; then
    # shellcheck disable=SC2086
    if grep -qs -e '"tlsverify"[[:space:]]*:[[:space:]]*true' -e '--tlsverify' $_cfgs; then
      achado INFO seg "TCP 上の Docker API は TLS (tlsverify) 付きで設定されている"
    else
      case $_tcp in *127.0.0.1*|*localhost*) _local="${_local:-TCP によるローカル設定}" ;; *) _remoto="${_remoto:+$_remoto; }tlsverify なしの tcp:// 設定" ;; esac
    fi
  fi
  if [ -n "$_remoto" ]; then
    achado RISCO seg "Docker API が TLS「なし」でネットワークから到達可能 ($_remoto): このポートに到達できる者はマシンを root として制御できる" \
      "2375 を閉じること。リモートアクセスには SSH (docker -H ssh://user@host) か 2376 での相互 TLS を使う"
  elif [ -n "$_local" ]; then
    achado ATENCAO seg "TLS なしの Docker API ($_local): ローカルの任意のプロセスが Docker を制御できる" "標準の Unix ソケット (または SSH) を推奨"
  fi
  if printf '%s\n' "$PORTAS" | awk '$2 == 2376 { f = 1 } END { exit !f }'; then
    achado INFO seg "ポート 2376 が待ち受け中 (通常は TLS 付きの Docker API)"
  fi
}

rootless_viabilidade() {
  _faltas=""
  _add() { if [ -z "$_faltas" ]; then _faltas=$1; else _faltas="$_faltas; $1"; fi; }
  if ! tem newuidmap || ! tem newgidmap; then _add "uidmap パッケージ (newuidmap/newgidmap)"; fi
  if [ "$UID_ATUAL" -ne 0 ]; then
    for _f in /etc/subuid /etc/subgid; do
      _n=$(awk -F: -v u="$USUARIO" -v i="$UID_ATUAL" '$1 == u || $1 == i { s += $3 } END { print s + 0 }' "$_f" 2>/dev/null)
      [ "${_n:-0}" -ge 65536 ] || _add "$USUARIO 用に 65,536 個以上の ID を持つ $_f (現在: ${_n:-0})"
    done
  fi
  _mx=$(cat /proc/sys/user/max_user_namespaces 2>/dev/null)
  [ "${_mx:-1}" -gt 0 ] || _add "ユーザー名前空間が無効 (user.max_user_namespaces=0)"
  [ "$(cat /proc/sys/kernel/unprivileged_userns_clone 2>/dev/null)" = 0 ] && _add "kernel.unprivileged_userns_clone=0"
  _kv=$(uname -r | sed 's/[^0-9.].*$//')
  if ! ver_ge "$_kv" 5.11 && ! tem fuse-overlayfs; then _add "カーネル < 5.11 で fuse-overlayfs なし (効率的なストレージ)"; fi
  if [ ! -f /sys/fs/cgroup/cgroup.controllers ]; then
    achado INFO seg "cgroup v1: rootless モードでコンテナごとの CPU/メモリ制限を使うには cgroup v2 + systemd が必要"
  fi
  if [ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)" = 1 ]; then
    achado INFO seg "ユーザー名前空間が AppArmor で制限されている (Ubuntu 24.04+): docker-ce-rootless-extras パッケージには必要なプロファイルが含まれるが、スクリプトでインストールする場合は自分で作成する必要がある"
  fi
  if [ -n "$_faltas" ]; then
    _nota=""; [ "$UID_ATUAL" -eq 0 ] && _nota=" · /etc/subuid と /etc/subgid は未評価: Docker を操作するユーザーで実行すること"
    achado ATENCAO seg "rootless モードはまだ実現できない — 不足: $_faltas" "https://docs.docker.com/engine/security/rootless/$_nota"
  elif [ "$UID_ATUAL" -eq 0 ]; then
    achado INFO seg "rootless のシステム前提条件は充足。/etc/subuid と /etc/subgid は未評価 (Docker を操作するユーザーで実行すること)"
  else
    _extra=""; tem dockerd-rootless-setuptool.sh && _extra=" (dockerd-rootless-setuptool.sh あり)"
    achado OK seg "rootless モードの前提条件は充足$_extra"
  fi
}

seguranca_sec() {
  sec "セキュリティと rootless モード"
  if [ "$ENGINE" = 1 ]; then
    if [ "$ROOTLESS" = 1 ]; then achado OK seg "Docker デーモンは rootless モード"
    elif [ "$USERNS" = 1 ]; then achado OK seg "デーモンは userns-remap 有効 (コンテナの root ≠ ホストの root)"
    elif [ "$IS_DESKTOP" = 1 ]; then achado INFO seg "Docker Desktop: エンジンは VM 内で隔離されて動作"
    else achado INFO seg "Docker デーモンは rootful (既定のモード: デーモンは root で動作)"
    fi
  fi
  if [ "$SO" = Linux ]; then
    HUMANOS=$(awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ { n++ } END { print n + 0 }' /etc/passwd 2>/dev/null)
    if tem getent; then MEMBROS_DOCKER=$(getent group docker 2>/dev/null | awk -F: '{ print $4 }'); fi
    kv "ログイン可能なアカウント" "${HUMANOS:-?} (UID ≥ 1000。ドメイン/LDAP アカウントは含まない)"
    kv "docker グループのメンバー" "${MEMBROS_DOCKER:-なし}"
    if [ "$IS_DESKTOP" = 0 ] && [ "$ROOTLESS" = 0 ]; then
      if id -nG 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
        achado ATENCAO seg "ユーザー $USUARIO は docker グループに所属: これはこのマシンへの root アクセスと同等" "単一ユーザーの個人マシンなら許容範囲。共有サーバーでは rootless モードを推奨"
      fi
      if [ -S /var/run/docker.sock ]; then
        perm=$(stat -L -c '%A %U:%G' /var/run/docker.sock 2>/dev/null)
        kv "ソケット /var/run/docker.sock" "${perm:-?}"
        case $perm in ????????w*) achado RISCO seg "Docker のソケットが全ユーザーから書き込み可能 (全員に root を与えるのと同等)" "sudo chmod 660 /var/run/docker.sock を実行し、権限を変更した原因を調べること" ;; esac
      fi
    fi
  fi
  api_tcp
  if [ "$SO" = Linux ]; then
    [ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" = Y ] && kv "AppArmor" "有効"
    if tem getenforce; then
      se=$(getenforce 2>/dev/null); kv "SELinux" "${se:-?}"
      case $se in
        Enforcing) achado INFO seg "SELinux が Enforcing: compose のバインドマウントをコンテナが読み書きするには :z または :Z の接尾辞が必要" ;;
        Permissive) achado ATENCAO seg "SELinux が Permissive モード (違反を記録するだけで遮断しない)" ;;
      esac
    fi
    if [ "$IS_DESKTOP" = 0 ]; then
      if [ "$ROOTLESS" = 1 ]; then
        ups=$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start 2>/dev/null)
        if [ "${ups:-1024}" -gt 80 ]; then
          achado INFO seg "rootless: ${ups:-1024} 未満のポート (例: 80/443) の公開には調整が必要" "sudo setcap cap_net_bind_service=ep \$(which rootlesskit) && systemctl --user restart docker"
        fi
      else
        rootless_viabilidade
      fi
    fi
    if grep -q '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null; then
      kv "ファイアウォール" "ufw 有効"
      [ "$ENGINE" = 1 ] && achado ATENCAO seg "ufw 有効: Docker が公開したポートは ufw のルールを「経由しない」" \
        "ローカルアクセスのみなら 127.0.0.1 で公開するか、DOCKER-USER チェーンでフィルタリングすること"
    elif tem systemctl && [ "$(systemctl is-active firewalld 2>/dev/null)" = active ]; then
      kv "ファイアウォール" "firewalld 有効"
    else
      achado INFO seg "有効なホストファイアウォール (ufw/firewalld) は検出されなかった"
    fi
    if tem timedatectl; then
      ntp=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
      if [ "$ntp" = yes ]; then kv "時刻同期 (NTP)" "済み"
      elif [ -n "$ntp" ]; then achado ATENCAO seg "時刻が同期されていない (NTP)" "TLS 証明書とログは正確な時刻に依存する: sudo timedatectl set-ntp true"; fi
    fi
    sb=""
    if tem mokutil; then sb=$(mokutil --sb-state 2>/dev/null | head -n 1); fi
    if [ -z "$sb" ]; then
      if [ -d /sys/firmware/efi ]; then
        for _f in /sys/firmware/efi/efivars/SecureBoot-*; do
          [ -r "$_f" ] || continue
          case $(od -An -t u1 "$_f" 2>/dev/null | awk '{ print $NF }') in 1) sb="SecureBoot enabled" ;; 0) sb="SecureBoot disabled" ;; esac
        done
      else
        sb="UEFI が見えない (レガシー BIOS または UEFI なしの VM): Secure Boot は該当しない"
      fi
    fi
    case $sb in *" enabled"*) SECUREBOOT=1 ;; esac
    [ -n "$sb" ] && kv "Secure Boot" "$sb"
  elif [ "$SO" = Darwin ]; then
    fw=$(/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null)
    [ -n "$fw" ] && kv "macOS のファイアウォール" "$fw"
  fi
}

# ----------------------------------------------------------------------------- 6
gpu_sec() {
  sec "GPU とアクセラレーション"
  if [ "$SO" = Darwin ]; then
    gp=$(system_profiler SPDisplaysDataType 2>/dev/null | sed -n 's/^ *Chipset Model: //p' | awk '{ printf "%s%s", (NR > 1 ? "; " : ""), $0 }')
    kv "GPU" "${gp:-?}"
    achado ATENCAO gpu "macOS ではコンテナから GPU (Metal) にアクセスできない: コンテナ内のモデルは CPU のみで動く" "Mac の GPU を使うには、モデルを Docker の外 (ネイティブ) で動かす必要がある"
    return 0
  fi
  amd=0 intel=0 SMI=""
  for d in /sys/bus/pci/devices/*; do
    [ -r "$d/class" ] || continue
    case $(cat "$d/class" 2>/dev/null) in 0x03*) ;; *) continue ;; esac
    case $(cat "$d/vendor" 2>/dev/null) in 0x10de) NV=1 ;; 0x1002) amd=1 ;; 0x8086) intel=1 ;; esac
  done
  if tem lspci; then
    lsp=$(lspci 2>/dev/null | grep -Ei 'vga|3d controller|display controller')
    [ -n "$lsp" ] && printf '%s\n' "$lsp" | sed 's/^[0-9a-fA-F:.]* /  · /'
    case $lsp in *NVIDIA*|*nvidia*) NV=1 ;; esac
  fi
  if tem nvidia-smi; then SMI=nvidia-smi; NV=1
  elif [ -x /usr/lib/wsl/lib/nvidia-smi ]; then SMI=/usr/lib/wsl/lib/nvidia-smi; NV=1; fi
  [ "$EH_WSL" = 1 ] && [ -e /dev/dxg ] && kv "準仮想化 GPU (WSL)" "/dev/dxg あり"
  if [ "$NV" = 0 ] && [ "$amd" = 0 ]; then
    achado INFO gpu "NVIDIA/AMD の GPU は未検出: モデルは CPU で動く (上記の RAM と AVX 命令を参照)"
  fi
  if [ "$NV" = 1 ]; then
    mod=$(sed -n 's/^NVRM version: *//p' /proc/driver/nvidia/version 2>/dev/null | head -n 1)
    [ -n "$mod" ] && kv "NVIDIA カーネルモジュール" "$(primeira "$mod")"
    gq="" smi_err=""
    if [ -n "$SMI" ]; then
      if gq=$("$SMI" --query-gpu=name,driver_version,memory.total,compute_cap --format=csv,noheader 2>&1); then :
      elif gq=$("$SMI" --query-gpu=name,driver_version,memory.total --format=csv,noheader 2>&1); then :
      else smi_err=$(primeira "$gq"); gq=""; fi
    fi
    if [ -n "$gq" ]; then
      printf '%s\n' "$gq" | sed 's/^/  · GPU: /'
      drv=$(printf '%s\n' "$gq" | awk -F', ' 'NR == 1 { print $2 }')
      cmax=$("$SMI" 2>/dev/null | sed -n 's/.*CUDA Version: *\([0-9][0-9.]*\).*/\1/p' | head -n 1)
      achado OK gpu "NVIDIA ドライバー $drv は動作中 · CUDA ${cmax:-?} まで対応"
      if [ -n "$cmax" ]; then
        kv "  その意味" "$cmax より新しい CUDA でビルドしたイメージは起動を拒否することがある ('unsatisfied condition: cuda>=…')"
        if ! ver_ge "$cmax" 12.0; then
          achado ATENCAO gpu "ドライバーは CUDA $cmax までしか対応しない: 現行の AI イメージ (CUDA 12.x/13.x) の多くは動かない" "NVIDIA ドライバーを更新すること"
        fi
      fi
      ccmin=$(printf '%s\n' "$gq" | awk -F', ' 'NF >= 4 && $4 ~ /^[0-9]+[.][0-9]+$/ { print $4 }' | sort -n | head -n 1)
      if [ -n "$ccmin" ] && ! ver_ge "$ccmin" 5.0; then
        achado ATENCAO gpu "Kepler 以前の GPU (compute capability $ccmin): CUDA 12/13 のイメージでは非対応" "実質的に CUDA 11.x の古いイメージのみ。現在の AI 用途には別の GPU を検討すること"
      elif [ -n "$ccmin" ] && ! ver_ge "$ccmin" 7.5; then
        achado ATENCAO gpu "compute capability $ccmin の GPU (Turing より前): CUDA 13 で Maxwell、Pascal、Volta のサポートが削除された" \
          "CUDA 12.x のイメージを使い、フレームワーク (例: PyTorch) のビルドがまだこのアーキテクチャを含むか確認すること"
      fi
    else
      msg="NVIDIA GPU を検出したが、ドライバーが応答しない"
      [ -n "$smi_err" ] && msg="$msg ($smi_err)"
      [ -z "$SMI" ] && msg="$msg (nvidia-smi なし)"
      dica="ディストリビューションのパッケージマネージャーで NVIDIA ドライバーをインストール/修復して再起動すること"
      grep -q '^nouveau ' /proc/modules 2>/dev/null && dica="オープンソースの nouveau ドライバーがロードされているが、CUDA には NVIDIA のドライバーが必要: $dica"
      [ "$SECUREBOOT" = 1 ] && dica="$dica (Secure Boot が有効な場合、モジュールは署名済みか MOK で登録済みである必要がある)"
      achado FALTA gpu "$msg" "$dica"
    fi
    if [ "$EH_WSL" = 1 ]; then achado INFO gpu "WSL ではドライバーは Windows 側のもの — WSL 内に Linux 用 NVIDIA ドライバーをインストールしないこと"; fi
    nvccp=""; tem nvcc && nvccp=nvcc
    [ -z "$nvccp" ] && [ -x /usr/local/cuda/bin/nvcc ] && nvccp=/usr/local/cuda/bin/nvcc
    if [ -n "$nvccp" ]; then
      kv "ホストの CUDA Toolkit" "$("$nvccp" --version 2>/dev/null | sed -n 's/.*release \([0-9.]*\).*/\1/p') (コンテナには不要: ドライバーだけで足りる)"
    fi
    if [ "$IS_DESKTOP" = 1 ]; then
      if [ "$EH_WSL" = 1 ]; then
        achado INFO gpu "WSL 2 上の Docker Desktop: GPU サポートは組み込み済み (このディストリビューションに NVIDIA Container Toolkit をインストールしないこと)。--testes で確認する"
      else
        achado ATENCAO gpu "Linux 版 Docker Desktop はコンテナに GPU を渡さない (渡せるのは WSL 2 を使う Windows 版のみ)" "GPU を使うには Docker Engine + NVIDIA Container Toolkit を使うこと"
      fi
    else
      ctk=$(nvidia-ctk --version 2>/dev/null | head -n 1)
      cli=$(nvidia-container-cli --version 2>/dev/null | head -n 1)
      hook=""; tem nvidia-container-runtime-hook && hook=1
      if [ "$ROOTLESS" = 1 ]; then
        cfg_cmd="nvidia-ctk runtime configure --runtime=docker --config=\$HOME/.config/docker/daemon.json && systemctl --user restart docker"
      else
        cfg_cmd="sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
      fi
      if [ -n "$ctk$cli$hook" ]; then
        if [ -n "$ctk" ]; then ver_tk="nvidia-ctk ${ctk#NVIDIA Container Toolkit CLI }"
        elif [ -n "$cli" ]; then ver_tk="nvidia-container-cli $cli"
        else ver_tk="フック nvidia-container-runtime-hook のみ"; fi
        achado OK gpu "NVIDIA Container Toolkit インストール済み ($ver_tk)"
        if [ "$ENGINE" = 1 ]; then
          cdi=$(grep -l -i nvidia /etc/cdi/*.yaml /etc/cdi/*.json /var/run/cdi/*.yaml /var/run/cdi/*.json 2>/dev/null | head -n 1)
          case " $E_RUNTIMES " in
            *" nvidia "*) achado OK gpu "nvidia ランタイムが Docker に登録済み" ;;
            *) if [ -n "$cdi" ]; then achado OK gpu "NVIDIA の CDI 仕様あり ($cdi)"
               elif [ -n "$hook" ]; then achado ATENCAO gpu "nvidia ランタイムが Docker に未登録。--gpus はフック経由で動く可能性があるが、ドキュメント記載の手順は未実施" "$cfg_cmd   (--testes で確認)"
               else achado FALTA gpu "Toolkit はインストール済みだが Docker に未設定" "$cfg_cmd"; fi ;;
          esac
        fi
        if [ "$ROOTLESS" = 1 ] && ! grep -Eq '^[[:space:]]*no-cgroups[[:space:]]*=[[:space:]]*true' /etc/nvidia-container-runtime/config.toml 2>/dev/null; then
          achado ATENCAO gpu "rootless Docker + GPU には Toolkit 固有の設定 (no-cgroups = true) が必要" "sudo nvidia-ctk config --set nvidia-container-cli.no-cgroups --in-place  (Toolkit ガイドの 'Rootless mode' 節)"
        fi
      elif [ -n "$gq" ]; then
        achado FALTA gpu "NVIDIA Container Toolkit がない: コンテナから GPU が見えない" "https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html"
      fi
    fi
  fi
  if [ "$amd" = 1 ]; then
    if [ -e /dev/kfd ]; then achado INFO gpu "ROCm が使える AMD GPU (/dev/kfd): ROCm コンテナは --device /dev/kfd --device /dev/dri を使う"
    else achado INFO gpu "AMD GPU を検出、/dev/kfd なし (ROCm ドライバー未ロード)"; fi
  fi
  [ "$intel" = 1 ] && [ -d /dev/dri ] && kv "Intel/内蔵 GPU" "/dev/dri あり (--device /dev/dri で動画処理/OpenVINO)"
  return 0
}

# ----------------------------------------------------------------------------- 7
rede_sec() {
  sec "ネットワークとポート"
  lst=$(printf '%s\n' "$PORTAS" | awk 'NF == 2 { print $2 }' | sort -n -u | tr '\n' ' ')
  kv "待ち受け中の TCP ポート" "${lst:-見えるものはなし}"
  for par in 80:HTTP 443:HTTPS 3000:"Node/React/Grafana" 5000:"Flask/registry" 5173:Vite 7860:Gradio 8000:"FastAPI/Django/vLLM" \
             8080:"代替 HTTP" 8443:"代替 HTTPS" 8501:Streamlit 8888:Jupyter 9000:"MinIO/Portainer" 11434:Ollama \
             5432:PostgreSQL 3306:MySQL 6379:Redis 27017:MongoDB 6333:Qdrant; do
    pt=${par%%:*}; nm=${par#*:}
    case " $lst " in *" $pt "*)
      quem="$nm の典型的なポート"
      case " $DPORTAS " in *" $pt "*) quem="Docker コンテナが公開" ;; esac
      kv "  $pt 使用中" "$quem" ;;
    esac
  done
  [ "$SO" = Linux ] && kv "IPv4 フォワーディング" "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)"
  tem iptables && kv "iptables" "$(iptables --version 2>/dev/null | head -n 1)"
  val=""
  for v in HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy; do
    eval "val=\${$v:-}"
    [ -n "$val" ] && kv "$v" "$(curto "$(mascarar "$val")")"
  done
  if [ "$SO" = Darwin ]; then
    scutil --proxy 2>/dev/null | grep -Eq 'HTTPS?Enable : 1' && kv "システムプロキシ (macOS)" "有効 (確認: scutil --proxy)"
  elif [ -r /etc/resolv.conf ]; then
    kv "DNS" "$(awk '/^nameserver/ { printf "%s ", $2 }' /etc/resolv.conf)"
  fi
  if [ "$SO" = Linux ] && [ "$ENGINE" = 1 ] && [ "$IS_DESKTOP" = 0 ]; then
    ids=$(docker network ls -q 2>/dev/null | tr '\n' ' ')
    if [ -n "$ids" ]; then
      # shellcheck disable=SC2086  # ID のリスト: 分割は意図的
      subnets=$(docker network inspect --format '{{.Name}} {{.Driver}} {{range .IPAM.Config}}{{.Subnet}} {{end}}' $ids 2>/dev/null |
        awk '$2 != "macvlan" && $2 != "ipvlan" { for (i = 3; i <= NF; i++) if ($i ~ /^[0-9.]+\/[0-9]+$/) print $1, $i }')
      [ -n "$subnets" ] && kv "Docker のサブネット" "$(printf '%s\n' "$subnets" | awk '{ printf "%s%s=%s", (NR > 1 ? " · " : ""), $1, $2 }')"
      rotas=$(rotas_ipv4)
      col=$(awk -v S="$(printf '%s' "$subnets" | tr '\n' ';')" -v R="$(printf '%s' "$rotas" | tr '\n' ';')" '
        function ip2n(s,   a) { split(s, a, "."); return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] }
        function sobrepoe(c1, c2,   x, y, m, b, t) { split(c1, x, "/"); split(c2, y, "/")
          m = (x[2] + 0 < y[2] + 0) ? x[2] + 0 : y[2] + 0
          b = 1; for (t = 0; t < 32 - m; t++) b *= 2    # "^" は使わない: busybox の awk は数学関数を持たない場合がある
          return int(ip2n(x[1]) / b) == int(ip2n(y[1]) / b) }
        BEGIN { ns = split(S, s, ";"); nr = split(R, r, ";")
          for (i = 1; i <= ns; i++) { if (split(s[i], a, " ") < 2) continue
            for (j = 1; j <= nr; j++) { if (split(r[j], b, " ") < 2) continue
              if (sobrepoe(a[2], b[1])) printf "%s%s (%s) × ルート %s (デバイス %s)", (o++ ? "; " : ""), a[1], a[2], b[1], b[2] } } }')
      if [ -n "$col" ]; then
        achado ATENCAO rede "Docker のサブネットがホストのルートと衝突: $col" "コンテナはこれらの宛先に到達できない。daemon.json の \"default-address-pools\" に空いているアドレス範囲を設定し、ネットワークを再作成すること"
      fi
    fi
  fi
  if [ "$REDE" = 1 ]; then
    if tem curl; then
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://registry-1.docker.io/v2/ 2>/dev/null)
      case $code in
        401|200) achado OK rede "Docker Hub に到達可能 (HTTP $code)" ;;
        *) achado ATENCAO rede "Docker Hub に到達できない (コード ${code:-なし})" "企業のプロキシやファイアウォール? デーモンのプロキシを設定すること (docs.docker.com/engine/daemon/proxy)" ;;
      esac
    else
      achado INFO rede "ネットワークテストをスキップ: curl がない"
    fi
  fi
}

# ----------------------------------------------------------------------------- 8
ferramentas_sec() {
  sec "次の工程 (パッケージング) に役立つツール"
  pres="" aus=""
  for t in git tar gzip xz zstd zip unzip sha256sum shasum curl wget python3 jq makeself rsync ssh scp; do
    if tem "$t"; then pres="$pres $t"; else aus="$aus $t"; fi
  done
  kv "あり" "${pres# }"
  kv "なし" "${aus# }"
}

# ----------------------------------------------------------------------------- 9
testes_sec() {
  [ "$TESTES" = 1 ] || return 0
  sec "動作テスト (ローカルイメージのみ。何もダウンロードしない)"
  if [ "$ENGINE" = 0 ]; then achado INFO teste "スキップ: Docker エンジンにアクセスできない"; return 0; fi
  imgs=$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v '<none>')
  img=""
  for c in busybox alpine debian ubuntu; do
    img=$(printf '%s\n' "$imgs" | grep -E "(^|/)$c:" | head -n 1)
    [ -n "$img" ] && break
  done
  if [ -n "$img" ]; then
    if out=$(docker run --rm --pull never --network none --entrypoint sh "$img" -c 'echo ok' 2>&1); then
      achado OK teste "使い捨てコンテナを実行できた ($img)"
    else
      achado FALTA teste "単純なコンテナの実行に失敗 ($img): $(primeira "$out")"
    fi
  else
    achado INFO teste "テスト用の小さなローカルイメージ (busybox/alpine/debian/ubuntu) がない" "例: docker pull busybox  (その後 --testes で再実行)"
  fi
  if [ "$NV" = 1 ]; then
    gimg=$IMG_GPU
    [ -z "$gimg" ] && gimg=$(printf '%s\n' "$imgs" | grep -Ei 'nvidia/cuda|pytorch|tensorflow|vllm|ollama|tritonserver|cuda' | head -n 1)
    [ -z "$gimg" ] && gimg=$(printf '%s\n' "$imgs" | grep -E '(^|/)(ubuntu|debian):' | head -n 1)
    if [ -z "$gimg" ]; then
      achado INFO teste "GPU テストに適したローカルイメージがない" "--imagem-gpu NAME (例: バックエンドのイメージ) を指定するか、ubuntu/debian をローカルに用意すること"
    elif ! docker image inspect "$gimg" >/dev/null 2>&1; then
      achado INFO teste "イメージ $gimg はローカルに存在しない (何もダウンロードしない)" "名前を確認: docker images"
    elif out=$(docker run --rm --pull never --network none --gpus all --entrypoint nvidia-smi "$gimg" -L 2>&1); then
      achado OK teste "コンテナ内で GPU が見える ($gimg): $(primeira "$out")"
    else
      achado FALTA teste "GPU がコンテナに渡っていない ($gimg): $(primeira "$out")" "ドライバー、NVIDIA Container Toolkit、ランタイム設定を確認すること (上記の GPU 項目)"
    fi
  fi
}

# ----------------------------------------------------------------------------- 10
resumo() {
  sec "環境のまとめ"
  n_ri=$(grep -c "^RISCO$TAB" "$RES"); n_fa=$(grep -c "^FALTA$TAB" "$RES")
  n_at=$(grep -c "^ATENCAO$TAB" "$RES"); n_ok=$(grep -c "^OK$TAB" "$RES")
  printf '  リスク %s 件 · 不足 %s 件 · 注意 %s 件 · OK %s 件\n' "$n_ri" "$n_fa" "$n_at" "$n_ok"
  for nvl in RISCO FALTA ATENCAO; do
    grep "^$nvl$TAB" "$RES" | while IFS="$TAB" read -r n area msg acao; do
      case $n in RISCO) t="${C_RI}[リスク]${C_0}" ;; FALTA) t="${C_FA}[不足]${C_0}" ;; *) t="${C_AT}[注意]${C_0}" ;; esac
      printf '  %s (%s) %s\n' "$t" "$(area_ja "$area")" "$msg"
      [ -n "$acao" ] && printf '       → %s\n' "$acao"
    done
  done
  printf '\n  %sあなたが決めるべきこと%s\n' "$C_B" "$C_0"
  if [ "$ROOTLESS" = 1 ]; then
    printf '  · rootless: すでに使用中。\n'
  elif [ "$IS_DESKTOP" = 1 ]; then
    printf '  · rootless: Docker Desktop には該当しない (エンジンはすでに VM 内で隔離されている)。\n'
  elif [ "$SO" = Linux ]; then
    nmemb=$(printf '%s' "$MEMBROS_DOCKER" | tr ',' '\n' | contar)
    if [ "${HUMANOS:-0}" -gt 1 ] || [ "${nmemb:-0}" -gt 1 ] || [ "$EXPOSTO" = 1 ]; then
      printf '  · rootless: ここでは「推奨」 — ログイン可能なアカウント %s 個、docker グループ %s 人%s。\n' "$HUMANOS" "${nmemb:-0}" "$([ "$EXPOSTO" = 1 ] && printf '、ネットワークに公開されたサービスあり')"
    else
      printf '  · rootless: 任意 — 単一ユーザーのマシンで、ネットワークに公開されたサービスもない。\n'
    fi
    printf '    rootless のコスト: 1024 未満のポートには調整が、GPU には Toolkit の追加設定が必要。\n'
  fi
  if [ "$NV" = 1 ]; then printf '  · GPU: NVIDIA あり。モデルに GPU は必要か? 必要なら上記の GPU 項目がすべて OK である必要がある。\n'
  else printf '  · GPU: NVIDIA は未検出 — モデルは CPU (または別のマシン) で動かすことになる。\n'; fi
  printf '  · アクセス: フロントエンドはこのマシン内だけで使うか (127.0.0.1 で公開)、ネットワーク越しに使うか (ファイアウォール/TLS が必要)?\n'
  [ "$IS_DESKTOP" = 1 ] && printf '  · ライセンス: 従業員 250 人以上または年間売上 1,000 万米ドル以上の企業で Docker Desktop を使うには有償サブスクリプションが必要。\n'
  printf '\n  %sこの出力を共有する前に内容を確認すること: マシン名、ユーザー名、ポート、イメージ、パスが含まれる。%s\n' "$C_DIM" "$C_0"
}

# ----------------------------------------------------------------------------- 11
# --fatos: 上記のデータを KEY=VALUE で出力する (requisitos.sh 用)。レポートには何も表示しない。
# 値は常に 1 行。リストは ";" 区切り、各項目のフィールドは "|" 区切り。
# キーが重複したら最後のものが有効。データなし: 値は空 (「確認済み: いいえ」を意味する "0" とは別)。
fato() { printf '%s=%s\n' "$1" "$(printf '%s' "$2" | tr '\t\n\r' '   ')" >> "$FAT_TMP"; }
sn() { if "$@" >/dev/null 2>&1; then echo 1; else echo 0; fi; }    # sn コマンド… → 1 (成功) または 0
juntar() { awk 'NF { printf "%s%s", (n++ ? ";" : ""), $0 } END { print "" }'; }

fatos_emitir() {
  printf '# varredura.sh %s — マシンのファクト。形式: KEY=VALUE。リストは ";"、フィールドは "|" で区切る。\n# このファイルを実行しないこと ("source" 禁止): パーサーで読むこと。\n' "$VERSAO_SCRIPT" > "$FAT_TMP"
  fato FATOS_ESQUEMA varredura-fatos/1
  fato GERADO_EM "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  fato HOSTNAME "$(uname -n)"
  fato SO "$SO"
  fato ARCH "$ARCH"
  fato ARCH_IMAGEM "$(norm_arch "$ARCH")"
  fato USUARIO "$USUARIO"
  fato UID "$UID_ATUAL"
  fato INIT "$INIT"
  fato WSL "$EH_WSL"
  fato DENTRO_DE_CONTEINER "$(if [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then echo 1; else echo 0; fi)"
  # --- ホストのリソース (エンジンは別の値を見ていることがある: Docker Desktop は VM を使う)
  if [ "$SO" = Linux ]; then
    fato HOST_NCPU "$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null)"
    fato HOST_MEM_KB "${mt:-}"
    fato HOST_MEM_DISP_KB "${ma:-}"
    fato SHM_KB "${shm:-}"
    case $ARCH in
      x86_64|amd64)
        fato X86_NIVEL "${nivel:+x86-64-v$nivel}"
        case "${FLAGS:-}" in *" avx2 "*) fato AVX2 1 ;; *) fato AVX2 0 ;; esac
        case "${FLAGS:-}" in *" avx512f "*) fato AVX512F 1 ;; *) fato AVX512F 0 ;; esac ;;
    esac
    fato BINFMT "$(for _b in /proc/sys/fs/binfmt_misc/qemu-* /proc/sys/fs/binfmt_misc/rosetta; do
      [ -f "$_b" ] && head -n 1 "$_b" 2>/dev/null | grep -qx enabled && printf '%s\n' "${_b##*/}"; done | juntar)"
  elif [ "$SO" = Darwin ]; then
    fato HOST_NCPU "$(sysctl -n hw.ncpu 2>/dev/null)"
    fato HOST_MEM_KB "$(sysctl -n hw.memsize 2>/dev/null | awk '{ printf "%d", $1 / 1024 }')"
    if [ "$ARCH" = x86_64 ]; then case " ${feats:-} " in *" avx2 "*) fato AVX2 1 ;; *) fato AVX2 0 ;; esac; fi
    if [ "$ARCH" = arm64 ]; then
      fato ROSETTA "$(if [ -e /Library/Apple/usr/share/rosetta/rosetta ] || /usr/bin/pgrep -q oahd 2>/dev/null; then echo 1; else echo 0; fi)"
    fi
  fi
  fato RAIZ_LIVRE_KB "$(df -Pk / 2>/dev/null | awk 'NR == 2 { print $4 }')"
  # --- Docker
  if tem docker; then fato DOCKER_CLI 1; else fato DOCKER_CLI 0; fi
  fato DOCKER_CONTEXTO "${ctx:-}"
  fato DOCKER_HOST_DEFINIDO "$(if [ -n "${DOCKER_HOST:-}" ]; then echo 1; else echo 0; fi)"
  fato ENGINE "$ENGINE"
  if ! tem docker; then fato ENGINE_DIAG sem-cli
  elif [ "$ENGINE" = 0 ]; then
    case $E_ERRO in
      *"permission denied"*) fato ENGINE_DIAG permissao ;;
      *connect*|*"daemon running"*|*"no such file"*|*refused*) fato ENGINE_DIAG parado ;;
      *) fato ENGINE_DIAG erro ;;
    esac
    fato ENGINE_ERRO "$(primeira "$E_ERRO")"
  else fato ENGINE_DIAG ok
  fi
  fato DESKTOP "$IS_DESKTOP"
  fato ROOTLESS "$ROOTLESS"
  fato USERNS "$USERNS"
  if [ "$ENGINE" = 1 ]; then
    fato ENGINE_VERSAO "$E_VER"
    fato ENGINE_OS "$E_OS"
    fato ENGINE_OSTYPE "$(g OSType)"
    fato ENGINE_ARCH "$(g Architecture)"
    fato ENGINE_KERNEL "$E_KERNEL"
    fato ENGINE_NCPU "$(g NCPU)"
    fato ENGINE_MEM_BYTES "$(g MemTotal)"
    fato DOCKER_ROOT "$E_ROOT"
    if [ "$IS_DESKTOP" = 0 ] && [ -e "$E_ROOT" ]; then
      fato DOCKER_ROOT_LIVRE_KB "$(df -Pk "$E_ROOT" 2>/dev/null | awk 'NR == 2 { print $4 }')"
    fi
    fato STORAGE_DRIVER "$(g Driver)"
    case ${store:-} in containerd) fato IMAGE_STORE containerd ;; "") ;; *) fato IMAGE_STORE graphdriver ;; esac
    fato CGROUP_VERSAO "${cgv:-}"
    fato CGROUP_DRIVER "$(g CgroupDriver)"
    fato RUNTIMES "$(printf '%s' "$E_RUNTIMES" | tr ' ' '\n' | juntar)"
    fato RUNTIME_PADRAO "$(g DefaultRuntime)"
    fato SEGURANCA_ENGINE "$(printf '%s' "$E_SEC" | tr ' ' '\n' | juntar)"
    # この engine の kernel/cgroup が受け付けるコンテナ単位の制限 (委譲なしの rootless: false)
    _lim=$(docker info --format '{{.MemoryLimit}}|{{.SwapLimit}}|{{.CPUCfsQuota}}|{{.CPUShares}}|{{.CPUSet}}|{{.PidsLimit}}' 2>/dev/null)
    IFS='|' read -r _l1 _l2 _l3 _l4 _l5 _l6 <<EOF
$_lim
EOF
    fato LIMITE_MEMORIA "${_l1:-}"; fato LIMITE_SWAP "${_l2:-}"; fato LIMITE_CPU_QUOTA "${_l3:-}"
    fato LIMITE_CPU_SHARES "${_l4:-}"; fato LIMITE_CPUSET "${_l5:-}"; fato LIMITE_PIDS "${_l6:-}"
    fato DAEMON_PROXY "$(if [ -n "$(g HttpProxy)$(g HttpsProxy)" ]; then echo 1; else echo 0; fi)"
    fato DOCKER_AVISOS "$(printf '%s\n' "${avisos:-}" | sed 's/^WARNING: //' | juntar)"
    # 実行中のコンテナが公開しているポート: IP|ホストのポート|プロトコル|プロジェクト|サービス|コンテナ
    fato PORTAS_DOCKER "$(docker ps --format '{{.Ports}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}|{{.Names}}' 2>/dev/null | awk -F'|' '
      { n = split($1, p, ", ")
        for (i = 1; i <= n; i++) { s = p[i]; k = index(s, "->"); if (k == 0) continue
          h = substr(s, 1, k - 1); pr = substr(s, k + 2); sub(/^[^\/]*\//, "", pr)
          if (!match(h, /:[0-9]+(-[0-9]+)?$/)) continue
          ip = substr(h, 1, RSTART - 1); r = substr(h, RSTART + 1); a = r; b = r
          if ((j = index(r, "-")) > 0) { a = substr(r, 1, j - 1); b = substr(r, j + 1) }
          for (q = a + 0; q <= b + 0 && q - a < 1024; q++) {
            key = ip "|" q "|" pr "|" $2 "|" $3 "|" $4; if (key in v) continue; v[key] = 1
            printf "%s%s", (o++ ? ";" : ""), key } } }
      END { print "" }')"
    # このマシン上にコンテナがある compose プロジェクト: 名前|ディレクトリ|COMPOSE ファイル|実行中/合計
    fato PROJETOS_COMPOSE "$(docker ps -a --format '{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}|{{.Label "com.docker.compose.project.config_files"}}|{{.State}}' 2>/dev/null | awk -F'|' '
      $1 != "" { k = $1 "|" $2 "|" $3; if (!(k in t)) ord[++n] = k; t[k]++; if ($4 == "running") r[k]++ }
      END { for (i = 1; i <= n; i++) printf "%s%s|%d/%d", (i > 1 ? ";" : ""), ord[i], r[ord[i]], t[ord[i]]; print "" }')"
    fato REDES_DOCKER "$(docker network ls --format '{{.Name}}' 2>/dev/null | juntar)"
    fato VOLUMES_DOCKER "$(docker volume ls --format '{{.Name}}' 2>/dev/null | grep -Ev '^[0-9a-f]{64}$' | juntar)"
    fato SUBREDES_DOCKER "$(printf '%s\n' "${subnets:-}" | awk 'NF == 2 { print $1 "|" $2 }' | juntar)"
    fato SUBREDE_COLISAO "${col:-}"
  fi
  if [ -n "${cv:-}" ]; then fato COMPOSE_TIPO plugin; fato COMPOSE_VERSAO "$cv"
  elif [ -n "${lv:-}" ]; then
    if ver_ge "$lv" 2.0.0; then fato COMPOSE_TIPO standalone; else fato COMPOSE_TIPO v1; fi
    fato COMPOSE_VERSAO "$lv"
  else fato COMPOSE_TIPO ausente
  fi
  fato BUILDX_VERSAO "${bx:-}"
  # --- ホストのネットワークとセキュリティ
  fato PORTAS_ESCUTA "$(printf '%s\n' "$PORTAS" | awk 'NF == 2 { k = $1 "|" $2; if (!(k in v)) { v[k] = 1; print k } }' | juntar)"
  if [ "$SO" = Linux ]; then
    fato PORTA_NAO_PRIV_INICIO "$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start 2>/dev/null)"
    fato UFW "$(sn grep -q '^ENABLED=yes' /etc/ufw/ufw.conf)"
    if tem systemctl; then fato FIREWALLD "$(if [ "$(systemctl is-active firewalld 2>/dev/null)" = active ]; then echo 1; else echo 0; fi)"; fi
    fato SELINUX "${se:-}"
    fato APPARMOR "$(if [ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" = Y ]; then echo 1; else echo 0; fi)"
    fato NTP "${ntp:-}"
    fato SECUREBOOT "$SECUREBOOT"
    fato GRUPO_DOCKER "$(sn sh -c 'id -nG | tr " " "\n" | grep -qx docker')"
  fi
  # --- GPU
  fato NV_GPU "$NV"
  if [ "$NV" = 1 ]; then
    fato NV_SMI "${SMI:-}"
    fato NV_MODULO "$(sed -n 's/^NVRM version: *//p' /proc/driver/nvidia/version 2>/dev/null | head -n 1)"
    if [ -n "${gq:-}" ]; then
      fato NV_DRIVER_OK 1
      fato NV_DRIVER "${drv:-}"
      fato NV_CUDA_MAX "${cmax:-}"
      fato NV_QTD "$(printf '%s\n' "$gq" | contar)"
      # 番号|名前|メモリ_MiB|COMPUTE_CAPABILITY (cc が空 = 古いドライバーでクエリ非対応)
      fato NV_LISTA "$(printf '%s\n' "$gq" | awk -F', ' 'NF >= 3 { m = $3; sub(/ *MiB$/, "", m); cc = (NF >= 4 && $4 ~ /^[0-9]+[.][0-9]+$/) ? $4 : ""
        printf "%s%d|%s|%s|%s", (NR > 1 ? ";" : ""), NR - 1, $1, m, cc } END { print "" }')"
      fato NV_CC_MIN "${ccmin:-}"
    else
      fato NV_DRIVER_OK 0
      fato NV_ERRO "${smi_err:-}"
    fi
  fi
  if [ "$SO" = Linux ]; then
    fato NOUVEAU "$(sn grep -q '^nouveau ' /proc/modules)"
    _ctk=$(nvidia-ctk --version 2>/dev/null | head -n 1); _cli=$(nvidia-container-cli --version 2>/dev/null | head -n 1)
    if [ -n "$_ctk$_cli" ] || tem nvidia-container-runtime-hook; then fato NV_TOOLKIT 1; else fato NV_TOOLKIT 0; fi
    fato NV_TOOLKIT_VERSAO "$(if [ -n "$_ctk" ]; then printf '%s' "${_ctk#NVIDIA Container Toolkit CLI version }"; else primeira "$_cli"; fi)"
    fato NV_HOOK "$(sn tem nvidia-container-runtime-hook)"
    case " $E_RUNTIMES " in *" nvidia "*) fato NV_RUNTIME 1 ;; *) fato NV_RUNTIME 0 ;; esac
    fato NV_CDI "$(grep -l -i nvidia /etc/cdi/*.yaml /etc/cdi/*.json /var/run/cdi/*.yaml /var/run/cdi/*.json 2>/dev/null | juntar)"
    fato NV_NO_CGROUPS "$(sn grep -Eq '^[[:space:]]*no-cgroups[[:space:]]*=[[:space:]]*true' /etc/nvidia-container-runtime/config.toml)"
    fato NV_WSL "$(if [ "$EH_WSL" = 1 ] && [ -e /dev/dxg ]; then echo 1; else echo 0; fi)"
    fato AMD_GPU "${amd:-0}"
    fato AMD_KFD "$(if [ -e /dev/kfd ]; then echo 1; else echo 0; fi)"
    fato INTEL_GPU "${intel:-0}"
    fato DRI "$(if [ -d /dev/dri ]; then echo 1; else echo 0; fi)"
  fi
  fato FATOS_FIM 1    # 終端マーカー: これがなければ収集は中断されたとみなし、ファイルは書き込まない
  return 0
}

main() {
  cabecalho
  so_sec
  hw_sec
  docker_sec
  conteineres_sec
  PORTAS=$(portas_escutando)
  seguranca_sec
  gpu_sec
  rede_sec
  ferramentas_sec
  testes_sec
  resumo
  if [ -n "$FATOS" ]; then fatos_emitir 2>/dev/null; fi
}

if [ -n "$SAIDA" ]; then
  main 2>&1 | tee "$SAIDA"
  printf '\nレポートの保存先: %s\n' "$SAIDA"
else
  main 2>&1
fi
if [ -n "$FATOS" ]; then
  # main はサブシェル (パイプ) 内で動く: その外に残るのは一時ファイルだけ
  if [ -s "$FAT_TMP" ] && grep -q '^FATOS_FIM=1$' "$FAT_TMP" && mv -f "$FAT_TMP" "$FATOS"; then
    FAT_TMP=""
    printf 'ファクトの保存先: %s\n' "$FATOS"
  else
    echo "ファクトを $FATOS に書き込めなかった" >&2; exit 2
  fi
fi
exit 0
