#!/bin/sh
# =============================================================================
# search.sh — サーバーの現状を調べ、必要な項目だけを表示し、次の工程用のファイルを作る
#
# 同じディレクトリにある 3 つのスクリプトを、変更せずに、静かに実行する司令塔:
#   terreno.sh (環境) · varredura.sh (Docker、GPU、ポート) · requisitos.sh (プロジェクトとの照合)
#
# 使い方:  sh search.sh           一般ユーザーで実行する。root / sudo では動かない
#          sh search.sh --help    この説明
#
# 端末に出すもの:  IP アドレス、ユーザー、Docker、GPU、CUDA の要約と、server.env 用の質問。
#                  番号か値を入力する。Enter だけなら既定値。端末がなければ既定値をそのまま使う。
# 作るファイル (このディレクトリ。本人だけが読める 0600。Git に入れないこと):
#   search.md      3 つのスクリプトの完全なレポート。実行のたびに置き換える
#   server.env     次のスクリプトが読む変数 (NAME=値)
#
# 既定値: ポートは毎回、空いているポートの 1 番目 (前回の値は使わない)。
#         Ubuntu、CUDA フレーバー、CUDA バージョンは、前回の選択が次回の既定値になる。
#
# 約束: インストールもダウンロードもしない。インターネットに接続しない。sudo を使わない。
#       確認できなかった項目は「なし」ではなく「未確認」と表示する。
#       途中で中断 (Ctrl+C、SSH の切断) しても、前回の 2 つのファイルはそのまま残る。
# 終了コード: 0 完了 · 1 ファイルは作成したが、3 つのスクリプトのどれかが失敗した
#             2 実行できない (root、書き込み不可、使用法の誤り) · 130 Ctrl+C
# =============================================================================
set -u
VERSAO_SCRIPT="1.1"

# ----------------------------------------------------------------------------- 設定 (編集してよい)
# nvidia/cuda イメージの候補。1 行 = 「CUDA のバージョン  そのイメージがある Ubuntu...」
# 並び順が提案の優先順位: ドライバーと GPU が対応する行を、上から最大 3 つ提案する。
# 上の 5 行は PyTorch の公式ビルドがある (またはあった) CUDA。26.04 のイメージは 13.3 以降のみ。
# 2026-12-17 に Docker Hub で確認: 全行に base / runtime / devel と amd64 / arm64 がある。
# NVIDIA は古いタグを削除することがある。このスクリプトはオフラインなので再確認はしない。
CUDA_LISTA='
13.2.1  24.04 22.04
13.4.3  26.04 24.04 22.04
13.0.3  24.04 22.04
12.8.2  24.04 22.04 20.04
12.6.3  24.04 22.04 20.04
12.4.1  22.04 20.04
12.2.2  22.04 20.04
12.1.1  22.04 20.04
12.0.1  22.04 20.04
11.8.0  22.04 20.04
13.5.1  26.04 24.04 22.04
13.3.1  26.04 24.04 22.04
13.1.2  24.04 22.04
12.9.2  24.04 22.04 20.04
12.5.1  24.04 22.04 20.04
12.3.2  22.04 20.04
'
CUDA_FLAVORS="runtime base devel"      # 先頭が推奨値
UBUNTU_LTS="24.04 26.04 22.04"         # サーバーが Ubuntu でない場合の提案 (優先順)
BASE_UI_DEV=10000                      # ここから順に、空いているポートを 3 つ探す (変数ごとに別の範囲)
BASE_UI_PROD=11000
BASE_API=12000
EFEMERA_INI=32768                      # Linux が外向き接続に一時的に使う範囲。提案も入力も受け付けない
EFEMERA_FIM=60999

# ----------------------------------------------------------------------------- 実行条件
erro() { printf 'search.sh: %s\n' "$1" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case $1 in
    -h|--help) awk 'NR > 2 && /^# =+$/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) erro "不明なオプション: $1 (--help を参照)" ;;
  esac
done

U_UID=$(id -u 2>/dev/null)
case $U_UID in ''|*[!0-9]*) erro "ユーザー ID を取得できない" ;; esac
if [ "$U_UID" -eq 0 ]; then
  printf 'search.sh: root (sudo) では実行できない。ファイルは何も作成していない。\n' >&2
  printf '  一般ユーザーで、sudo を付けずに実行すること:  sh search.sh\n' >&2
  exit 2
fi

DIR=$(CDPATH='' cd "$(dirname "$0")" 2>/dev/null && pwd) || erro "スクリプトのディレクトリを特定できない"
if [ ! -f "$DIR/terreno.sh" ] && [ ! -f "$DIR/varredura.sh" ] && [ ! -f "$DIR/requisitos.sh" ]; then
  erro "terreno.sh、varredura.sh、requisitos.sh が $DIR にない。search.sh は同じディレクトリに置くこと"
fi
[ -w "$DIR" ] || erro "$DIR に書き込めない。ディレクトリの所有者と権限を確認すること"
ARQ_MD=$DIR/search.md ARQ_ENV=$DIR/server.env
for f in "$ARQ_MD" "$ARQ_ENV"; do [ ! -d "$f" ] || erro "$f がディレクトリになっている"; done

# 作業用ファイルは本人だけが読める。3 つのスクリプトは元の umask で動かす (terreno.sh が umask を報告するため)
UMASK_ORIG=$(umask)
umask 077
T=$(mktemp -d "${TMPDIR:-/tmp}/search.XXXXXX") || erro "一時ディレクトリを作成できない"
NOVO_MD="" NOVO_ENV=""
limpar() { rm -rf "$T"; rm -f ${NOVO_MD:+"$NOVO_MD"} ${NOVO_ENV:+"$NOVO_ENV"}; }
encerrar() { trap '' INT HUP TERM; trap - EXIT; limpar; exit "$1"; }     # EXIT トラップに終了コードを上書きさせない (mksh)
interromper() { printf '\n中断した。前回の search.md と server.env は変更していない。\n' >&2; encerrar 130; }
trap limpar EXIT
trap interromper INT
trap 'encerrar 129' HUP
trap 'encerrar 143' TERM

INTERATIVO=0
if [ -t 0 ] && [ -t 1 ]; then INTERATIVO=1; fi

# ----------------------------------------------------------------------------- ユーティリティ
tem() { command -v "$1" >/dev/null 2>&1; }
em() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }      # em 値 "空白区切りのリスト"
progresso() { if [ -t 2 ]; then printf '\r\033[K%s' "$1" >&2; fi; }
progresso_fim() { if [ -t 2 ]; then printf '\r\033[K' >&2; fi; }
aviso() { printf '%s\n' "$1" >> "$T/avisos"; }
contar_iguais() { awk 'NF { if (!($0 in c)) o[++n] = $0; c[$0]++ } END { for (i = 1; i <= n; i++) printf "%s (%d 基)\n", o[i], c[o[i]] }'; }
# varredura.sh のファクト (KEY=VALUE)。ファイルは実行せず、読むだけ
fato() { [ "$FATOS_OK" = 1 ] || return 0; awk -v k="$1=" 'index($0, k) == 1 { v = substr($0, length(k) + 1) } END { print v }' "$T/fatos.env"; }
# 前回の server.env の値 (実行せず、読むだけ)。空なら "#前回 NAME=値" の控えを使う
anterior() {
  [ -f "$ARQ_ENV" ] && [ -r "$ARQ_ENV" ] || return 0
  awk -v k="$1" '{ sub(/\r$/, ""); l = $0; sub(/^[ \t]+/, "", l); sub(/^export[ \t]+/, "", l) }
    index(l, k "=") == 1 { v = substr(l, length(k) + 2) }
    index(l, "#前回 " k "=") == 1 { c = substr(l, length("#前回 " k "=") + 1) }
    END { if (v == "") v = c; gsub(/["\047]/, "", v); sub(/^[ \t]+/, "", v); sub(/[ \t#].*$/, "", v); print v }' "$ARQ_ENV"
}
# 子スクリプトを元の umask で実行する: rodar 出力ファイル スクリプト [引数...]
rodar() { _out=$1; shift; ( umask "$UMASK_ORIG"; exec sh "$@" ) > "$_out" 2> "$_out.err"; }
falhou() { FALHAS="$FALHAS${FALHAS:+、}$1"; }

# ----------------------------------------------------------------------------- 1. 調査 (3 つのスクリプト)
: > "$T/avisos"
FALHAS="" FATOS_OK=0 JSON_OK=0

progresso "調査中 (1/3): terreno.sh (環境) ..."
if [ -f "$DIR/terreno.sh" ]; then
  rodar "$T/terreno.md" "$DIR/terreno.sh" -f md --full --no-sudo; rc=$?
  if [ "$rc" -eq 0 ] && [ -s "$T/terreno.md" ]; then R_TER="完了"; else R_TER="失敗 (終了コード $rc)"; falhou terreno.sh; fi
  rodar "$T/terreno.json" "$DIR/terreno.sh" -f json --no-sudo
  if grep -q '"esquema": "terreno/1"' "$T/terreno.json" && [ "$(tail -n 1 "$T/terreno.json")" = "}" ]; then JSON_OK=1; fi
else
  R_TER="ファイルがない"; falhou terreno.sh
fi

progresso "調査中 (2/3): varredura.sh (Docker、GPU、ポート) ..."
if [ -f "$DIR/varredura.sh" ]; then
  rodar "$T/varredura.txt" "$DIR/varredura.sh" --sem-cor --fatos "$T/fatos.env"; rc=$?
  if [ "$rc" -eq 0 ] && grep -q '^FATOS_ESQUEMA=varredura-fatos/1$' "$T/fatos.env" 2>/dev/null && grep -q '^FATOS_FIM=1$' "$T/fatos.env"; then
    FATOS_OK=1; R_VAR="完了"
  else R_VAR="失敗 (終了コード $rc)"; falhou varredura.sh; fi
else
  R_VAR="ファイルがない"; falhou varredura.sh
fi

progresso "調査中 (3/3): requisitos.sh (プロジェクトとの照合) ..."
tem_compose() { for _f in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do [ ! -f "$1/$_f" ] || return 0; done; return 1; }
if [ ! -f "$DIR/requisitos.sh" ]; then
  R_REQ="ファイルがない"; falhou requisitos.sh
elif [ "$FATOS_OK" = 0 ]; then
  R_REQ="実行していない (varredura.sh のデータが必要)"; falhou requisitos.sh
else
  PROJETO=$(CDPATH='' cd "$DIR/.." && pwd)
  set -- --projeto "$PROJETO"
  if ! tem_compose "$PROJETO/backend" && ! tem_compose "$PROJETO/frontend" && tem_compose "$PROJETO"; then
    # compose がプロジェクト直下にある: requisitos.sh はサブディレクトリしか見ないので、1 つ上から指定する
    set -- --projeto "$(dirname "$PROJETO")" --componentes "$(basename "$PROJETO")"
  fi
  set -- "$@" --varredura-fatos "$T/fatos.env" --sem-sudo --sem-cor
  if [ "$JSON_OK" = 1 ]; then set -- "$@" --terreno-json "$T/terreno.json"; fi
  rodar "$T/requisitos.txt" "$DIR/requisitos.sh" "$@"; rc=$?
  case $rc in
    0) R_REQ="完了 (不足なし)" ;;
    1) R_REQ="完了 (不足の指摘あり)" ;;
    *) R_REQ="失敗 (終了コード $rc)"; falhou requisitos.sh ;;
  esac
fi
progresso "結果を整理中 ..."

# ここから先は自分の解析だけ: 出力を英語に固定し、一般ユーザーの PATH にない sbin も探す
LC_ALL=C; export LC_ALL
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"; export PATH

# ----------------------------------------------------------------------------- 2. 要約する項目
HOST=$(uname -n)
AGORA=$(date '+%Y-%m-%d %H:%M %Z')

# --- ユーザー (名前を引けないときは id が番号を返して失敗する: 未確認として扱う)
U_NOME=$(id -un 2>/dev/null) || U_NOME=""
U_GRUPO=$(id -gn 2>/dev/null) || U_GRUPO=""
U_GID=$(id -g 2>/dev/null)
if id -Gnz >/dev/null 2>&1; then id -Gnz | tr '\000' '\n' > "$T/grupos"; else id -Gn 2>/dev/null | tr ' ' '\n' > "$T/grupos"; fi
OUTROS_GRUPOS=$(G=$U_GRUPO awk 'NF && $0 != ENVIRON["G"] { printf "%s%s", (n++ ? ", " : ""), $0 }' "$T/grupos")

# --- IP: この SSH 接続が届いたサーバー側のアドレス。SSH でなければ既定経路の IP (推定)
IP="" IP_PORTA="" IP_ESTIMADO=0 IP_MOTIVO="SSH 接続ではない"
if [ -n "${SSH_CONNECTION:-}" ]; then
  read -r _c1 _c2 IP IP_PORTA _c3 <<EOF
$SSH_CONNECTION
EOF
  case $IP in *[!0-9A-Za-z.:%_-]*|127.*|::1) IP="" IP_MOTIVO="SSH がトンネル経由" ;; esac     # ループバックは外から使えない
  case $IP_PORTA in *[!0-9]*) IP_PORTA="" ;; esac
fi
if [ -z "$IP" ]; then
  IP_ESTIMADO=1 IP_PORTA=""
  if [ "$JSON_OK" = 1 ]; then IP=$(sed -n 's/^ *"ip_saida": "\([0-9][0-9.]*\).*/\1/p' "$T/terreno.json" | head -n 1); fi
  if [ -z "$IP" ] && tem ip; then   # 既定経路のない閉じたネットワーク: 物理側の最初の IPv4
    IP=$(ip -o -4 addr show up scope global 2>/dev/null |
      awk '$2 !~ /^(docker|br-|veth|virbr|cni|flannel|cali|lxc|lxd|podman)/ { sub(/\/.*$/, "", $4); print $4; exit }')
  fi
fi
if [ -z "$IP" ]; then IP_TXT="未確認"
elif [ "$IP_ESTIMADO" = 1 ]; then IP_TXT="$IP (推定: $IP_MOTIVO)"
else IP_TXT="$IP${IP_PORTA:+ (ポート $IP_PORTA)}"; fi

# --- Docker Engine: 稼働状態は varredura.sh、Engine 本体の有無とバージョンは dockerd を直接確認
D_BIN="" D_VER=""
for f in "$(command -v dockerd 2>/dev/null)" /usr/bin/dockerd /usr/sbin/dockerd /usr/local/bin/dockerd \
         "${HOME:-/nonexistent}/bin/dockerd" /snap/docker/current/bin/dockerd; do
  if [ -n "$f" ] && [ -x "$f" ]; then D_BIN=$f; break; fi
done
if [ -n "$D_BIN" ]; then D_VER=$("$D_BIN" --version 2>/dev/null | sed -n 's/^Docker version \([^, ]*\).*/\1/p' | head -n 1); fi
D_CLI=0 D_PODMAN=0 D_DESTINO=${DOCKER_HOST:-}
if tem docker; then
  D_CLI=1
  case $(docker --version 2>/dev/null) in *[Pp]odman*) D_PODMAN=1 ;; esac
  if [ -z "$D_DESTINO" ]; then D_DESTINO=$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null); fi
fi
case $D_DESTINO in ''|unix://*|fd://*|tcp://127.*|tcp://localhost*|'tcp://[::1]'*) D_REMOTO=0 ;; *) D_REMOTO=1 ;; esac
ROOTLESS=$(fato ROOTLESS)
RL_TXT="未確認"
if [ "$D_PODMAN" = 1 ] && [ -z "$D_BIN" ]; then
  D_TXT="未インストール (docker コマンドは Podman の互換コマンド)"; RL_TXT="該当なし"
elif [ "$D_REMOTO" = 1 ]; then   # 応答する Engine は別のサーバーのもの
  if [ -n "$D_BIN" ]; then D_TXT="インストール済み (${D_VER:+$D_VER、}状態は未確認: docker の接続先は別のサーバー)"
  else D_TXT="未インストール (docker の接続先は別のサーバー)"; RL_TXT="該当なし"; fi
elif [ "$(fato ENGINE)" = 1 ]; then
  D_TXT="インストール済み ($(fato ENGINE_VERSAO)、稼働中)"
  if [ "$(fato DESKTOP)" = 1 ]; then D_TXT="インストール済み ($(fato ENGINE_VERSAO)、稼働中、Docker Desktop)"; RL_TXT="該当なし (Docker Desktop の VM 内で動作)"
  elif [ "$ROOTLESS" = 1 ]; then RL_TXT="はい"
  elif [ "$ROOTLESS" = 0 ]; then RL_TXT="いいえ"; fi
else
  case $(fato ENGINE_DIAG) in
    permissao) D_EST="権限なし: このユーザーは接続できない" ;;
    parado) case $D_DESTINO in ''|unix:///var/run/docker.sock|unix:///run/docker.sock) D_EST="停止中" ;; *) D_EST="現在の接続先から応答なし" ;; esac ;;
    sem-cli) D_EST="docker コマンドなし、状態は未確認" ;;
    *) D_EST="状態は未確認" ;;
  esac
  if [ -n "$D_BIN" ]; then D_TXT="インストール済み (${D_VER:+$D_VER、}$D_EST)"
  elif [ "$(fato ENGINE_DIAG)" = permissao ]; then D_TXT="インストール済み ($D_EST)"
  elif [ "$D_CLI" = 1 ] && [ "$(fato ENGINE_DIAG)" = parado ]; then D_TXT="未インストール (docker コマンドのみ。Engine が見つからない)"; RL_TXT="該当なし"
  elif [ "$D_CLI" = 1 ]; then D_TXT="未確認 (docker コマンドはあるが、Engine の状態が分からない)"
  else D_TXT="未インストール"; RL_TXT="該当なし"; fi
fi

# --- GPU: 名前は nvidia-smi の一覧 (varredura.sh)。なければ lspci、それもなければ PCI のベンダーだけ
pci_tem() {   # pci_tem 0x10de → そのベンダーの表示系/アクセラレーターの PCI デバイスがあれば成功
  for _d in /sys/bus/pci/devices/*; do
    [ -r "$_d/vendor" ] && [ "$(cat "$_d/vendor" 2>/dev/null)" = "$1" ] || continue
    case $(cat "$_d/class" 2>/dev/null) in 0x03*|0x1200*) return 0 ;; esac
  done
  return 1
}
if tem lspci; then
  lspci 2>/dev/null | grep -Ei '(vga compatible controller|3d controller|display controller|processing accelerators):' |
    sed -e 's/^[^ ]* [^:]*: *//' -e 's/ *(rev [0-9a-fA-F]*)//' > "$T/lspci"
else : > "$T/lspci"; fi
gpu_pci() {   # gpu_pci 0xベンダー "lspci の名前に含まれる文字列" 表示名
  if grep -F "$2" "$T/lspci" > "$T/lspci.um"; then contar_iguais < "$T/lspci.um"
  elif pci_tem "$1"; then printf '%s (型番は未確認)\n' "$3"; fi
}
fato NV_LISTA | tr ';' '\n' | awk -F'|' 'NF >= 2 && $2 != "" { print ($2 ~ /^NVIDIA/ ? "" : "NVIDIA ") $2 }' | contar_iguais > "$T/nvidia"
[ -s "$T/nvidia" ] || gpu_pci 0x10de NVIDIA NVIDIA > "$T/nvidia"
{ cat "$T/nvidia"; gpu_pci 0x1002 "[AMD" AMD; gpu_pci 0x8086 "Intel Corporation" Intel; } > "$T/gpu"
NV_ERRO=$(fato NV_ERRO | cut -c1-80) GPU_INCERTA=0
if [ ! -s "$T/gpu" ]; then
  # nvidia-smi があるのに失敗し、PCI にも見えない (WSL など): 「なし」とは言い切れない。"No devices" は「なし」
  case "$(fato NV_GPU):$NV_ERRO" in 1:*"No devices"*) ;; 1:?*) GPU_INCERTA=1 ;; esac
  if [ "$FATOS_OK" = 1 ] && [ "$GPU_INCERTA" = 0 ]; then echo "なし"; else echo "未確認"; fi > "$T/gpu"
fi

# --- NVIDIA ドライバー: nvidia-smi → ロード済みモジュール → インストール済みモジュール
versao() { case $1 in *[!0-9.]*|''|.*|*.|*..*) return 1 ;; *.*) return 0 ;; esac; return 1; }   # 数字とドットだけの X.Y[.Z]
SMI=$(fato NV_SMI); [ -n "$SMI" ] || SMI=$(command -v nvidia-smi 2>/dev/null) || SMI=""
DRV="" DRV_OK=0 DRV_TXT="なし"
if [ "$(fato NV_DRIVER_OK)" = 1 ] && [ -s "$T/nvidia" ]; then
  DRV_OK=1; DRV=$(fato NV_DRIVER); DRV_TXT=$DRV
  versao "$DRV" || { DRV=""; DRV_TXT="未確認 (動作中だが、バージョンを読み取れない)"; }
else
  DRV=$(sed -n 's/^NVRM version: *//p' /proc/driver/nvidia/version 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9][0-9][0-9]\.[0-9.]+$/) { print $i; exit } }')
  if [ -n "$DRV" ]; then DRV_TXT="$DRV (nvidia-smi が使えない${NV_ERRO:+: $NV_ERRO})"
  else
    for m in nvidia nvidia-current; do [ -n "$DRV" ] || DRV=$(modinfo -F version "$m" 2>/dev/null | head -n 1); done
    if [ -n "$DRV" ]; then DRV_TXT="$DRV (インストール済み、未ロード)"
    elif [ -n "$SMI" ] && [ "$FATOS_OK" = 1 ]; then DRV_TXT="未確認 (nvidia-smi が失敗${NV_ERRO:+: $NV_ERRO})"
    elif [ "$FATOS_OK" = 0 ]; then DRV_TXT="未確認"; fi
  fi
fi

# --- CUDA: ドライバーの対応上限
# ドライバー 610 以降の nvidia-smi は "CUDA Version:" を "CUDA UMD Version:" と表示する。
# varredura.sh 1.1 は旧表記しか読まないので、空のときはここで両方の表記を読む。
CUDA_MAX=$(fato NV_CUDA_MAX)
if [ -z "$CUDA_MAX" ] && [ "$DRV_OK" = 1 ] && [ -n "$SMI" ]; then
  CUDA_MAX=$("$SMI" 2>/dev/null </dev/null | sed -n 's/.*CUDA[A-Za-z ]* Version *: *\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1)
fi
versao "$CUDA_MAX" || CUDA_MAX=""
# GPU の世代 (compute capability) の最小と最大: 古すぎる GPU も新しすぎる GPU も、使える CUDA を狭める
CC_MIN=$(fato NV_CC_MIN); versao "$CC_MIN" || CC_MIN=""
CC_MAX=$(fato NV_LISTA | tr ';' '\n' | awk -F'|' '$4 ~ /^[0-9]+[.][0-9]+$/ { print $4 }' | sort -t . -k1,1nr -k2,2nr | head -n 1)
if [ -n "$CUDA_MAX" ]; then MAX_TXT=$CUDA_MAX
elif [ "$DRV_TXT" = "なし" ]; then MAX_TXT="該当なし (NVIDIA ドライバーなし)"
else MAX_TXT="未確認"; fi

# --- CUDA: サーバーに入っている Toolkit (nvcc)、または nvcc のないランタイム (version.json)
{
  for f in "$(command -v nvcc 2>/dev/null)" /usr/local/cuda/bin/nvcc /usr/local/cuda-*/bin/nvcc /opt/cuda/bin/nvcc /usr/lib/cuda/bin/nvcc; do
    if [ -n "$f" ] && [ -x "$f" ]; then "$f" --version 2>/dev/null </dev/null | sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1; fi
  done
  for f in /usr/local/cuda/version.json /usr/local/cuda-*/version.json /opt/cuda/version.json; do
    if [ -r "$f" ]; then awk '/"cuda"[ \t]*:/ { d = 1 } d && /"version"/ { sub(/.*"version"[ \t]*:[ \t]*"/, ""); split($0, v, "."); print v[1] "." (v[2] + 0); exit }' "$f"; fi
  done
} | sort -t . -k1,1nr -k2,2nr | awk 'NF && !v[$0]++ { printf "%s%s", (n++ ? "、" : ""), $0 }' > "$T/cuda"
CUDA_INST=$(cat "$T/cuda")
[ -n "$CUDA_INST" ] || CUDA_INST="なし (PATH と標準の場所に見つからない)"

# --- 使用中の TCP ポート: "ポート<TAB>使用者"
{
  fato PORTAS_DOCKER | tr ';' '\n' | awk -F'|' 'NF >= 6 && $3 == "tcp" { print $2 "\tDocker: " $6 }'
  fato PORTAS_ESCUTA | tr ';' '\n' | awk -F'|' 'NF >= 2 { print $2 "\t" }'
} > "$T/portas"

# --- サーバーの Ubuntu (派生ディストリビューションは基になった版)
osr() { sed -n "s/^$1=//p" /etc/os-release 2>/dev/null | head -n 1 | tr -d "\"'"; }
H_NOME=$(osr PRETTY_NAME); [ -n "$H_NOME" ] || H_NOME=$(uname -s)
H_UBUNTU="" H_NOTA="サーバーと同じ"
if [ "$(osr ID)" = ubuntu ]; then H_UBUNTU=$(osr VERSION_ID)
else
  case $(osr UBUNTU_CODENAME) in focal) H_UBUNTU=20.04 ;; jammy) H_UBUNTU=22.04 ;; noble) H_UBUNTU=24.04 ;; resolute) H_UBUNTU=26.04 ;; esac
  H_NOTA="サーバーの基になった版"
fi

# ----------------------------------------------------------------------------- 3. 要約の表示
[ -z "$FALHAS" ] || aviso "実行できなかったスクリプトがある: $FALHAS (詳細は search.md)"
[ "$FATOS_OK" = 1 ] || aviso "varredura.sh のデータがないため、Docker、GPU、空きポートは確認できていない"
[ "$(fato DENTRO_DE_CONTEINER)" != 1 ] || aviso "コンテナの内側で実行している: 結果はサーバーではなくコンテナのもの"

resumo() {
  if [ "$IP_ESTIMADO" = 1 ]; then printf '  IP アドレス .............. %s\n' "$IP_TXT"
  else printf '  IP アドレス (SSH) ........ %s\n' "$IP_TXT"; fi
  printf '  ユーザー名 ............... %s (UID %s)\n' "${U_NOME:-未確認}" "$U_UID"
  printf '  グループ名 ............... %s (GID %s)\n' "${U_GRUPO:-未確認}" "${U_GID:-未確認}"
  printf '  その他のグループ ......... %s\n' "${OUTROS_GRUPOS:-なし}"
  printf '  Docker Engine ............ %s\n' "$D_TXT"
  printf '  Rootless モード .......... %s\n' "$RL_TXT"
  awk '{ printf "  %s %s\n", (NR == 1 ? "GPU ......................" : "                          "), $0 }' "$T/gpu"
  printf '  NVIDIA ドライバー ........ %s\n' "$DRV_TXT"
  printf '  CUDA (インストール済み) .. %s\n' "$CUDA_INST"
  printf '  CUDA (ドライバー対応上限)  %s\n' "$MAX_TXT"
}
resumo > "$T/resumo"
progresso_fim
printf '\n■ サーバーの現状: %s (%s)\n\n' "$HOST" "$AGORA"
cat "$T/resumo"
if [ -s "$T/avisos" ]; then echo; sed 's/^/  [注意] /' "$T/avisos"; fi

# ----------------------------------------------------------------------------- 4. 質問 (server.env の値)
# 全角の数字とピリオドも受け付ける (日本語入力のまま打った場合)
normalizar() {
  printf '%s' "$1" | sed -e 's/０/0/g' -e 's/１/1/g' -e 's/２/2/g' -e 's/３/3/g' -e 's/４/4/g' -e 's/５/5/g' -e 's/６/6/g' -e 's/７/7/g' \
    -e 's/８/8/g' -e 's/９/9/g' -e 's/．/./g' -e 's/。/./g' -e 's/　//g' | tr -d ' \t\r'
}
numerar() {   # numerar "値..." ["1 番目の補足"] → "1) a (補足)  2) b"
  _i=0 _s=""
  for _o in $1; do
    _i=$((_i + 1)); _s="$_s${_s:+  }$_i) $_o"
    if [ "$_i" = 1 ] && [ -n "${2:-}" ]; then _s="$_s ($2)"; fi
  done
  printf '%s' "$_s"
}
# perguntar "見出しと選択肢" "選択肢の値..." 既定値 ["既定値の補足"] → R に値 (番号は値に変換。妥当性は呼び出し側で確認)
perguntar() {
  R=$3
  [ "$INTERATIVO" = 1 ] || return 0
  printf '      %s\n      [Enter = %s%s] > ' "$1" "$3" "${4:+ ($4)}"
  # 入力の終わり: Ctrl+D なら既定値。端末が失われた (SSH 切断など) なら何も書かずに終了する
  IFS= read -r _r || { [ -t 0 ] || encerrar 129; _r=""; echo; }
  _r=$(normalizar "$_r")
  [ -n "$_r" ] || return 0
  R=$_r
  case $_r in *[!0-9]*|????*) return 0 ;; esac
  _i=0
  for _o in $2; do _i=$((_i + 1)); if [ "$_i" -eq "$_r" ]; then R=$_o; fi; done
}
recusar() { if [ "$INTERATIVO" = 1 ]; then printf '      × %s\n' "$1"; fi; }
titulo() { PASSO=$((PASSO + 1)); if [ "$INTERATIVO" = 1 ]; then printf '\n[%s/%s] %s\n' "$PASSO" "$PASSOS" "$1"; fi; }
nota() { if [ "$INTERATIVO" = 1 ]; then printf '      ※ %s\n' "$1"; fi; }

# stdin の行「CUDA Ubuntu...」のうち、ドライバーの上限と GPU の世代が対応するものだけを通す。
# compute capability: CUDA 13 は 7.5 以上、12 は 5.0 以上、11 は 3.5 以上。10.0 以上 (Blackwell) は CUDA 12.8 以降が必要。
cuda_filtrar() {
  awk -v max="$CUDA_MAX" -v cc="$CC_MIN" -v novo="$CC_MAX" -v ub="${1:-}" '
    function menor(a, b,   x, y, i) { split(a, x, "."); split(b, y, ".")     # a < b (X.Y だけを比較)
      for (i = 1; i <= 2; i++) { if (x[i] + 0 < y[i] + 0) return 1; if (x[i] + 0 > y[i] + 0) return 0 }
      return 0 }
    NF < 2 || $1 ~ /^#/ { next }
    max != "" && menor(max, $1) { next }
    { split($1, v, "."); piso = (v[1] >= 13) ? "7.5" : (v[1] >= 12) ? "5.0" : "3.5" }
    cc != "" && menor(cc, piso) { next }
    novo != "" && !menor(novo, "10.0") && menor($1, "12.8") { next }
    ub == "" { print; next }
    { for (i = 2; i <= NF; i++) if (($i "") == (ub "")) { print; next } }'
}
cuda_lista() { printf '%s\n' "$CUDA_LISTA" | cuda_filtrar "${1:-}"; }
primeiros() { awk -v n="$1" 'NR <= n { printf "%s%s", (NR > 1 ? " " : ""), $1 }'; }

# 使える CUDA なら正式なバージョンを表示して成功。だめなら理由を表示して失敗: validar_cuda 入力 Ubuntu
validar_cuda() {
  versao "$1" || { printf 'バージョンは X.Y.Z の形で入力すること (例: 13.0.3)'; return 1; }
  _v=$(cuda_lista "$2" | awk -v a="$1" '($1 "") == (a "") || index($1, a ".") == 1 { print $1; exit }')
  if [ -n "$_v" ]; then printf '%s' "$_v"; return 0; fi
  if [ -z "$(printf '%s x\n' "$1" | cuda_filtrar)" ]; then
    _cc=$CC_MIN; if [ "$CC_MAX" != "$CC_MIN" ]; then _cc="$CC_MIN から $CC_MAX"; fi
    printf 'CUDA %s は使えない: ドライバーの対応上限は %s%s' "$1" "${CUDA_MAX:-未確認}" "${CC_MIN:+、GPU の compute capability は $_cc}"; return 1
  fi
  if [ -n "$(cuda_lista | awk -v a="$1" '($1 "") == (a "") || index($1, a ".") == 1')" ]; then
    printf 'CUDA %s に Ubuntu %s のイメージはない' "$1" "$2"; return 1
  fi
  case $1 in *.*.*) printf '%s' "$1"; return 0 ;; esac
  printf 'CUDA %s は一覧にない。X.Y.Z まで入力すること' "$1"; return 1
}

porta_valida() { case $1 in ''|0*|*[!0-9]*|??????*) return 1 ;; esac; [ "$1" -le 65535 ]; }
quem_usa() { awk -F'\t' -v p="$1" '$1 == p { if (!(p in v) || $2 != "") q = $2; v[p] = 1 } END { if (p in v) print (q != "" ? q : "ホストのプロセス") }' "$T/portas"; }
efemera() { [ "$1" -ge "$EFEMERA_INI" ] && [ "$1" -le "$EFEMERA_FIM" ]; }
# candidatas 開始ポート "除外..." → 空いているポートを 3 つ (一時ポートの範囲は飛ばす)
candidatas() {
  awk -F'\t' -v b="$1" -v ex=" $2 " -v ei="$EFEMERA_INI" -v ef="$EFEMERA_FIM" '{ u[$1] = 1 }
    END { for (p = b; p <= 65535 && n < 3; p++) {
            if (p >= ei && p <= ef) { p = ef; continue }
            if (!(p in u) && index(ex, " " p " ") == 0) printf "%s%s", (n++ ? " " : ""), p } }' "$T/portas"
}
# perguntar_porta "見出し" 開始ポート → R に選んだポート、CAND に空き候補
# 既定値は常に候補の 1 番目 (空いているポート)。前回の値は使わない
perguntar_porta() {
  CAND=$(candidatas "$2" "$ESCOLHIDAS")
  [ -n "$CAND" ] || erro "ポート $2 以降に空いているポートが見つからない"
  _def=${CAND%% *}
  while :; do
    perguntar "$1: $(numerar "$CAND")" "$CAND" "$_def"
    [ "$R" != "$_def" ] || break
    # "4" などの打ち間違いをポート番号として受け取らないよう、直接入力は 1024 以上と 80 / 443 に限る
    if ! porta_valida "$R" || { [ "$R" -lt 1024 ] && ! em "$R" "80 443"; }; then recusar "一覧の番号か、ポート番号 (1024-65535、80、443) を入力すること"; continue; fi
    if efemera "$R"; then recusar "$EFEMERA_INI-$EFEMERA_FIM は Linux が一時的に使う範囲なので選べない"; continue; fi
    if em "$R" "$ESCOLHIDAS"; then recusar "ポート $R はほかの項目で選択済み"; continue; fi
    _uso=$(quem_usa "$R")
    if [ -n "$_uso" ]; then recusar "ポート $R は使用中 ($_uso)"; continue; fi
    break
  done
  if [ "$R" -lt 1024 ] && [ "$ROOTLESS" != 0 ]; then nota "1024 未満のポートは、rootless の Docker では追加の設定が必要"; fi
  ESCOLHIDAS="$ESCOLHIDAS $R"
}

# --- CUDA を質問するのは、NVIDIA ドライバーが動作し、対応する候補があるときだけ
USAR_CUDA=0 PASSO=0 PASSOS=3 MOTIVO_CUDA=""
if [ "$DRV_OK" = 1 ]; then
  if [ -n "$(cuda_lista)" ]; then USAR_CUDA=1 PASSOS=5
  else MOTIVO_CUDA="このドライバー (CUDA ${CUDA_MAX:-未確認} まで) と GPU に対応する候補が CUDA_LISTA にない"; fi
elif [ "$FATOS_OK" = 0 ]; then MOTIVO_CUDA="GPU を確認できていない"
elif [ -s "$T/nvidia" ] || [ "$GPU_INCERTA" = 1 ]; then MOTIVO_CUDA="NVIDIA ドライバーが動作していない"
else MOTIVO_CUDA="NVIDIA GPU がない"; fi

if [ "$INTERATIVO" = 1 ]; then
  printf '\n■ server.env の設定: 番号か値を入力。Enter だけなら既定値\n'
else
  printf '\n■ server.env の設定: 対話できないため、既定値を使用\n'
fi

# --- Ubuntu (コンテナ)
if [ "$USAR_CUDA" = 1 ]; then
  UB_OK=$(cuda_lista | awk '{ for (i = 2; i <= NF; i++) if (!v[$i]++) print $i }' | sort -rn | tr '\n' ' ')   # イメージがある版 (新しい順)
else UB_OK=""; fi
ubuntu_valido() {
  if [ "$USAR_CUDA" = 1 ]; then em "$1" "$UB_OK"; return; fi
  case $1 in [0-9][0-9].04|[0-9][0-9].10) return 0 ;; esac; return 1
}
UB_DEF="" UB_NOTA="" UB_AVISO=""
if [ -n "$H_UBUNTU" ] && ubuntu_valido "$H_UBUNTU"; then UB_DEF=$H_UBUNTU UB_NOTA=$H_NOTA
elif [ -n "$H_UBUNTU" ] && [ "$USAR_CUDA" = 1 ]; then     # 同じ版のイメージがない: それ以前で最も新しい版、なければ最も古い版
  UB_DEF=$(printf '%s\n' "$UB_OK" | awk -v h="$H_UBUNTU" '{ for (i = 1; i <= NF; i++) { u = $i; if (!a && $i + 0 <= h + 0) { a = 1; r = $i } } print (a ? r : u) }')
  UB_NOTA="近い LTS"; UB_AVISO="サーバーは Ubuntu $H_UBUNTU だが、このドライバーで使える nvidia/cuda イメージがないため、近い版を提案"
else
  for f in $UBUNTU_LTS; do if [ -z "$UB_DEF" ] && ubuntu_valido "$f"; then UB_DEF=$f; fi; done
  [ -n "$UB_DEF" ] || UB_DEF=${UB_OK%% *}
  UB_NOTA="LTS"; UB_AVISO="サーバーは Ubuntu ではないため、LTS を提案 (サーバー: $H_NOME)"
fi
UB_OPS=$UB_DEF
for f in ${UB_OK:-$UBUNTU_LTS}; do em "$f" "$UB_OPS" || UB_OPS="$UB_OPS $f"; done
UB_OPS=$(printf '%s\n' "$UB_OPS" | tr ' ' '\n' | primeiros 3)
titulo "コンテナの Ubuntu"
[ -z "$UB_AVISO" ] || nota "$UB_AVISO"
def=$UB_DEF n="" ant=$(anterior UBUNTU_VERSION)
if [ -n "$ant" ] && ubuntu_valido "$ant"; then def=$ant; n="前回の値"
elif [ -n "$ant" ]; then nota "前回の値 $ant は、このサーバーでは使えない"; fi
while :; do
  perguntar "$(numerar "$UB_OPS" "$UB_NOTA")" "$UB_OPS" "$def" "$n"
  if [ "$R" = "$def" ] || ubuntu_valido "$R"; then break; fi
  if [ "$USAR_CUDA" = 1 ]; then recusar "Ubuntu $R のイメージはない。使える版: $UB_OK"; else recusar "Ubuntu のバージョンは NN.04 か NN.10 の形で入力すること"; fi
done
V_UBUNTU=$R

# --- CUDA のフレーバーとバージョン
V_FLAVOR="" V_CUDA="" ANT_FLAVOR=$(anterior CUDA_FLAVOR) ANT_CUDA=$(anterior CUDA_VERSION)
if [ "$USAR_CUDA" = 1 ]; then
  titulo "CUDA フレーバー (runtime: 実行用、base: 最小構成、devel: 開発用)"
  def=${CUDA_FLAVORS%% *} n=""
  if [ -n "$ANT_FLAVOR" ] && em "$ANT_FLAVOR" "$CUDA_FLAVORS"; then def=$ANT_FLAVOR; n="前回の値"; fi
  while :; do
    perguntar "$(numerar "$CUDA_FLAVORS" 推奨)" "$CUDA_FLAVORS" "$def" "$n"
    if em "$R" "$CUDA_FLAVORS"; then break; fi
    recusar "選べるのは $CUDA_FLAVORS"
  done
  V_FLAVOR=$R

  titulo "CUDA バージョン (ドライバー対応上限: $MAX_TXT)"
  ops=$(cuda_lista "$V_UBUNTU" | primeiros 3) n=""
  def=${ops%% *}
  if [ -n "$ANT_CUDA" ]; then
    if v=$(validar_cuda "$ANT_CUDA" "$V_UBUNTU"); then def=$v; n="前回の値"; else nota "前回の値を使えない: $v"; fi
  fi
  nota "Docker Hub にイメージがあるかは未確認 (オフライン)。サーバーの準備担当者が確認すること"
  while :; do
    perguntar "$(numerar "$ops")" "$ops" "$def" "$n"
    if v=$(validar_cuda "$R" "$V_UBUNTU"); then V_CUDA=$v; break; fi
    recusar "$v"
  done
else
  nota "CUDA の質問は省略: $MOTIVO_CUDA"
fi

# --- ポート
ESCOLHIDAS=""
NOTA_PORTA=""; [ "$FATOS_OK" = 1 ] || NOTA_PORTA=" (空き状況は未確認)"
titulo "UI ポート: フロントエンド$NOTA_PORTA"
perguntar_porta 開発 "$BASE_UI_DEV"; V_UI_DEV=$R C_UI_DEV=$CAND
perguntar_porta 本番 "$BASE_UI_PROD"; V_UI_PROD=$R C_UI_PROD=$CAND
titulo "API ポート: バックエンド$NOTA_PORTA"
perguntar_porta 本番 "$BASE_API"; V_API=$R C_API=$CAND

# ----------------------------------------------------------------------------- 5. ファイルの作成
# 安全な文字だけならそのまま、それ以外は単一引用符で囲む (ドメインユーザー "DOM\leo" など)
var() {
  case $2 in
    *[!A-Za-z0-9._:@%+/-]*) printf "%s='%s'\n" "$1" "$(printf '%s' "$2" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s=%s\n' "$1" "$2" ;;
  esac
}
var_cuda() { var "$1" "$2"; if [ -z "$2" ] && [ -n "$3" ]; then printf '#前回 %s=%s\n' "$1" "$3"; fi; }
if [ "$USAR_CUDA" = 1 ]; then IMAGEM="nvidia/cuda:$V_CUDA-$V_FLAVOR-ubuntu$V_UBUNTU"; else IMAGEM="ubuntu:$V_UBUNTU"; fi

gerar_env() {
  printf '# server.env — search.sh %s が作成 (%s、サーバー: %s)\n' "$VERSAO_SCRIPT" "$AGORA" "$HOST"
  printf '# 次のスクリプトが読む変数。Git に入れないこと。空の値 = 該当なし、または確認できなかった\n'
  printf '\n# サーバーとユーザー (実行のたびに測り直す)\n'
  var USERNAME "$U_NOME"
  var GROUPNAME "$U_GRUPO"
  var HOST_UID "$U_UID"
  var HOST_GID "$U_GID"
  if [ "$IP_ESTIMADO" = 1 ]; then printf '# 推定 (%s): このサーバーの主な IP アドレス\n' "$IP_MOTIVO"; else printf '# SSH 接続が届いたサーバー側の IP アドレス\n'; fi
  var SERVER_IP "$IP"
  if [ "$FATOS_OK" = 1 ]; then printf '\n# TCP ポート。毎回、空いているポートの 1 番目が既定値。空きは作成時点のもの。ファイアウォールの許可は未確認\n'
  else printf '\n# TCP ポート。空き状況は未確認\n'; fi
  printf '# 候補: %s\n' "$C_UI_DEV"; var UI_PORT_DEV "$V_UI_DEV"
  printf '# 候補: %s\n' "$C_UI_PROD"; var UI_PORT_PROD "$V_UI_PROD"
  printf '# 候補: %s\n' "$C_API"; var API_PORT "$V_API"
  printf '\n# コンテナのベースイメージ (次回の既定値になる)\n'
  if [ -n "$MOTIVO_CUDA" ]; then printf '# CUDA は空: %s\n' "$MOTIVO_CUDA"; fi
  printf '# %s (レジストリにあるかは未確認)\n' "$IMAGEM"
  var_cuda CUDA_VERSION "$V_CUDA" "$ANT_CUDA"
  var_cuda CUDA_FLAVOR "$V_FLAVOR" "$ANT_FLAVOR"
  var UBUNTU_VERSION "$V_UBUNTU"
}

# requisitos.sh の既知の誤検知に当てはまる行を抜き出す (レポート本体は変更しない)
falsos_alarmes() {
  awk '{ l = $0; sub(/^[ \t]+/, "", l) }
    l ~ /^\[不足\].*compose を読めなかった/ { semcompose = 1 }
    l ~ /はまだビルドされていない/ { x = l; sub(/^[^)]*\) */, "", x); sub(/ .*/, "", x); build[x] = 1 }
    l !~ /^\[/ { next }
    l ~ /は (0\.0\.0\.0|\[::\]):[0-9]* を指すが/ { print "- " l "\n  - 誤検知: 待ち受けアドレスを接続先と取り違えている。提案に従わないこと"; next }
    l ~ /変数 [A-Z0-9_]*(CORS|ORIGIN)[A-Z0-9_]* は / && /localhost|127\.0\.0\.1/ { print "- " l "\n  - 誤検知の可能性: ブラウザーの生成元 (origin) を接続先と取り違えている"; next }
    l ~ /どのコンポーネントのサービスでも、既知の解決可能なアドレスでもない/ { print "- " l "\n  - 誤検知の可能性: compose の aliases / extra_hosts / hostname で定義した名前は認識されない"; next }
    l ~ /はバージョン固定なし \(latest\)/ { x = l; sub(/^[^)]*\) */, "", x); sub(/ .*/, "", x); if (x in build) print "- " l "\n  - 誤検知: ローカルでビルドするイメージなので pull しない"; next }
    l ~ /GPU を要求するサービスはない/ && semcompose { print "- " l "\n  - 誤り: compose を読めていないので、正しくは「未確認」" }' "$T/requisitos.txt"
}
bloco() { printf '\n````text\n'; awk '{ print }' "$1"; printf '````\n'; }
falha_md() { printf '\n%s\n' "$1"; if [ -s "$2.err" ]; then tail -n 20 "$2.err" > "$T/erro"; bloco "$T/erro"; fi; }

gerar_md() {
  printf '# サーバー調査レポート: %s\n\n' "$HOST"
  printf '| 項目 | 値 |\n|---|---|\n| 作成日時 | %s |\n| 作成 | search.sh %s (ユーザー %s、sudo なし) |\n' "$AGORA" "$VERSAO_SCRIPT" "${U_NOME:-$U_UID}"
  printf '| terreno.sh | %s |\n| varredura.sh | %s |\n| requisitos.sh | %s |\n' "$R_TER" "$R_VAR" "$R_REQ"
  printf '\n> IP アドレス、ユーザー名、ポート、パスを含む。Git に入れず、共有する前に内容を確認すること。\n'
  printf '\n## 1. 要約 (端末に表示した内容)\n'; bloco "$T/resumo"
  if [ -s "$T/avisos" ]; then echo; sed 's/^/- **注意**: /' "$T/avisos"; fi
  printf '\n## 2. server.env に書き込んだ値\n'; grep -v '^#' "$NOVO_ENV" | awk 'NF' > "$T/valores"; bloco "$T/valores"
  printf '\n## 3. terreno.sh: サーバーの環境\n\n'
  case $R_TER in
    完了) printf 'sudo の権限は調べていない (`--no-sudo`)。\n\n'
      awk '/^```/ { d = !d } !d && /^#/ { print "##" $0; next } { print }' "$T/terreno.md" ;;
    *) falha_md "$R_TER" "$T/terreno.md" ;;
  esac
  printf '\n## 4. varredura.sh: Docker、GPU、ポート、セキュリティ\n'
  case $R_VAR in 完了) bloco "$T/varredura.txt" ;; *) falha_md "$R_VAR" "$T/varredura.txt" ;; esac
  printf '\n## 5. requisitos.sh: プロジェクトとの照合\n'
  case $R_REQ in
    完了*)
      falsos_alarmes > "$T/falsos"
      printf '\n### 既知の誤検知に当てはまる行\n\n'
      if [ -s "$T/falsos" ]; then printf 'requisitos.sh 1.0 の既知の不具合によるもの。下のレポートの「判定」にも数えられている。\n\n'; cat "$T/falsos"; else printf '当てはまる行はない。\n'; fi
      printf '\n### レポート\n'; bloco "$T/requisitos.txt" ;;
    *) falha_md "$R_REQ" "$T/requisitos.txt" ;;
  esac
}

# 同じディレクトリに一時ファイルとして書き、最後にまとめて置き換える (途中で失敗しても前回のファイルは無傷)
NOVO_ENV=$(mktemp "$DIR/.server.env.XXXXXX") && NOVO_MD=$(mktemp "$DIR/.search.md.XXXXXX") || erro "$DIR に一時ファイルを作成できない"
gerar_env > "$NOVO_ENV" && gerar_md > "$NOVO_MD" || erro "ファイルの書き込みに失敗した (ディスクの空き容量を確認)。前回のファイルは変更していない"
chmod 600 "$NOVO_ENV" "$NOVO_MD"
trap '' INT HUP TERM
mv -f "$NOVO_MD" "$ARQ_MD" && mv -f "$NOVO_ENV" "$ARQ_ENV" || erro "ファイルを置き換えられなかった: $ARQ_MD、$ARQ_ENV"

# ----------------------------------------------------------------------------- 6. 結果
printf '\n■ server.env に書き込んだ値\n\n'
sed 's/^/  /' "$T/valores"
printf '\n■ 保存したファイル\n\n  変数          %s\n  詳細レポート  %s\n' "$ARQ_ENV" "$ARQ_MD"
# Git の管理対象になりうる場合だけ知らせる (リポジトリは変更しない)
if tem git && git -C "$DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  pre=$(git -C "$DIR" rev-parse --show-prefix 2>/dev/null)
  for f in search.md server.env; do
    git -C "$DIR" check-ignore -q "$f" 2>/dev/null; if [ $? -eq 1 ]; then printf '           %s%s\n' "$pre" "$f"; fi
  done > "$T/fora"
  if [ -s "$T/fora" ]; then printf '\n  [注意] Git の管理対象になりうる。.gitignore に次の行を追加すること:\n'; cat "$T/fora"; fi
fi
echo
[ -z "$FALHAS" ] || exit 1
exit 0
