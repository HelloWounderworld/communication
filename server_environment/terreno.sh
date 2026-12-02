#!/bin/sh
# =============================================================================
#  terreno.sh — "Em que terreno estou pisando?"
#
#  Reconhecimento SOMENTE-LEITURA do servidor/ambiente em que você está logado.
#  Responde, com evidências e grau de confiança:
#
#    QUEM sou aqui ......... usuário, grupos, sudo, capabilities, user namespace,
#                            seccomp, LSM (SELinux/AppArmor), sockets de daemons
#    ONDE estou ............ hostname, interfaces/IPs, rota de saída, DNS, SSH
#    O QUE é esta máquina .. pilha de camadas
#                              hardware -> hipervisor -> kernel -> container -> distro
#                            e o "SO real" do host quando há container/WSL/VM
#    COM O QUE conto ....... CPU/RAM EFETIVAS (cgroups), GPU, disco, montagens
#    O QUE roda aqui ....... Docker/Podman/k8s, systemd, libc, linguagens
#
#  Princípios de projeto
#    1. POSIX sh puro: dash, bash, ksh/mksh, BusyBox ash (Alpine), zsh em modo sh.
#    2. Somente leitura: não instala, não altera; só grava o arquivo de -o.
#    3. Offline por padrão: nenhuma conexão de rede sem --public-ip.
#    4. Sem vazamento: não imprime valores de env, tokens nem senhas de proxy.
#    5. Evidência antes de veredito: cada conclusão traz os sinais e o peso deles.
#    6. Degradação graciosa: sem ip/ss/lscpu/lsblk, lê /proc e /sys diretamente.
#
#  Requisitos: sh + awk sed grep tr cut sort head tail wc uname id (BusyBox basta)
#  Uso:        sh terreno.sh --help
# =============================================================================

VERSION=1.1.0

# --- Contexto original, antes de normalizar o ambiente -----------------------
ORIG_LANG=${LANG:-}
ORIG_LC_ALL=${LC_ALL:-}
ORIG_PATH=${PATH:-}

# Saída das ferramentas em C/inglês: parsing estável mesmo em sistemas ja_JP/pt_BR.
LC_ALL=C
export LC_ALL
unset LANGUAGE
# Ferramentas de diagnóstico vivem em sbin, ausente do PATH de usuários comuns.
PATH="${PATH:-/usr/bin:/bin}:/usr/local/sbin:/usr/sbin:/sbin"
SYSTEMD_PAGER='cat'
SYSTEMD_COLORS=0
PAGER='cat'
export PATH SYSTEMD_PAGER SYSTEMD_COLORS PAGER

NL='
'
TAB=$(printf '\t')

# =============================================================================
# Opções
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
terreno.sh — reconhecimento somente-leitura do servidor em que você está

USO
  sh terreno.sh [opções]

OPÇÕES
  -f, --format FMT   text (padrão) | md | json
  -o, --output ARQ   grava o relatório em ARQ (.md/.json definem o formato)
  -s, --summary      só o veredito e os achados
      --full         não trunca listas longas (montagens, sockets, serviços)
      --public-ip    AUTORIZA rede: descobre o IP público de saída via HTTPS
                     (ipify, ifconfig.me, icanhazip). Desligado por padrão.
      --no-sudo      não executa 'sudo -n -l' (evita registro no log de auth)
      --no-color     sem cores (a variável NO_COLOR também desliga)
      --color        força cores
      --timeout N    limite, em segundos, por comando externo (padrão: 5)
  -V, --version      versão
  -h, --help         esta ajuda

GARANTIAS
  - Não grava nada no sistema (exceto ARQ de -o) e não instala nada.
  - Não abre conexões de rede sem --public-ip.
  - Não imprime segredos: valores de variáveis de ambiente arbitrárias e
    tokens são omitidos; credenciais em URLs de proxy são mascaradas.

EXEMPLOS
  sh terreno.sh                                 relatório completo no terminal
  sh terreno.sh -s                              só o veredito
  sh terreno.sh -o servidor.md                  relatório em Markdown
  sh terreno.sh -f json > fatos.json            fatos para automação
  ssh usuario@host 'sh -s' < terreno.sh         roda remotamente, sem copiar
  ssh usuario@host 'sh -s -- -s' < terreno.sh   idem, com opções

CÓDIGOS DE SAÍDA
  0 sucesso; 2 erro de uso ou de gravação
EOF
}

while [ $# -gt 0 ]; do
  case $1 in
    -h|--help) usage; exit 0 ;;
    -V|--version) printf 'terreno.sh %s\n' "$VERSION"; exit 0 ;;
    -f|--format) [ $# -ge 2 ] || die "falta o valor de $1"; FORMAT=$2; FORMAT_SET=1; shift ;;
    --format=*) FORMAT=${1#*=}; FORMAT_SET=1 ;;
    -o|--output) [ $# -ge 2 ] || die "falta o valor de $1"; OUTFILE=$2; shift ;;
    --output=*) OUTFILE=${1#*=} ;;
    -s|--summary) SUMMARY_ONLY=1 ;;
    --full) FULL=1 ;;
    --public-ip) WANT_NET=1 ;;
    --no-sudo) WANT_SUDO=0 ;;
    --no-color) COLOR_MODE=never ;;
    --color) COLOR_MODE=always ;;
    --timeout) [ $# -ge 2 ] || die "falta o valor de $1"; TMO=$2; shift ;;
    --timeout=*) TMO=${1#*=} ;;
    *) die "opção desconhecida: $1 (veja --help)" ;;
  esac
  shift
done

case $FORMAT in text|md|json) ;; *) die "formato inválido: $FORMAT (use text, md ou json)" ;; esac
case $TMO in ''|*[!0-9]*|0) die "--timeout exige um inteiro positivo" ;; esac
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

# timeout(1) existe no coreutils, no BusyBox (o antigo usa "-t N") e no FreeBSD;
# no macOS só como gtimeout (Homebrew). Sem nenhum deles, tmo_sh faz o papel.
TIMEOUT_MODE='sh'
TIMEOUT_BIN=''
for _t in timeout gtimeout; do
  command -v "$_t" >/dev/null 2>&1 || continue
  if "$_t" 3 true </dev/null >/dev/null 2>&1; then TIMEOUT_MODE=std; TIMEOUT_BIN=$_t; break
  elif "$_t" -t 3 true </dev/null >/dev/null 2>&1; then TIMEOUT_MODE=busybox_antigo; TIMEOUT_BIN=$_t; break
  fi
done

# =============================================================================
# Utilitários
# =============================================================================
have()   { command -v "$1" >/dev/null 2>&1; }
isnum()  { case $1 in ''|*[!0-9]*) return 1 ;; esac; return 0; }
lower()  { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
num_lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !((a + 0) < (b + 0)) }'; }

# Executa comando externo com limite de tempo e stdin fechado. O stdin fechado
# é essencial no modo "ssh host 'sh -s' < terreno.sh", em que o stdin É o script.
tmo() {
  case $TIMEOUT_MODE in
    std) "$TIMEOUT_BIN" "$TMO" "$@" </dev/null ;;
    busybox_antigo) "$TIMEOUT_BIN" -t "$TMO" "$@" </dev/null ;;
    *) tmo_sh "$@" ;;
  esac
}

# Timeout em sh puro (macOS, alguns BSDs): o comando roda em segundo plano e um
# vigia o encerra após TMO s. Três cuidados:
#  1. o vigia escreve em /dev/null, para não segurar o pipe da substituição de comando;
#  2. ao vencer o prazo, mata a ÁRVORE do comando (descendentes primeiro): um filho
#     órfão (ex.: o "sleep" dentro de um wrapper) manteria o pipe aberto e travaria
#     tudo — o timeout do GNU evita isso matando o grupo de processos;
#  3. dispensado, o vigia mata o próprio sleep, sem deixar processos para trás.
kill_tree() {
  # shellcheck disable=SC2046  # lista de PIDs, divisão em palavras intencional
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

# sysctl de BSD/macOS: um valor, sem erro na tela
sc() { sysctl -n "$1" 2>/dev/null; }

# Primeira linha de um arquivo; vazio se ausente/ilegível (inclusive EPERM/EIO
# em /proc e /sys, onde -r pode dizer "sim" e a leitura falhar).
# Usa head(1), não o "read" embutido: dash, BusyBox e mksh leem 1 byte por vez,
# e os handlers de /proc/sys devolvem EOF com offset != 0 — cap_last_cap "40"
# viraria "4". Só o bash (que lê em blocos) escaparia do erro.
rd() { if [ -r "$1" ]; then head -n 1 "$1" 2>/dev/null; fi; }
# Conteúdo terminado em NUL (device-tree, attr/current).
rdz() { if [ -r "$1" ]; then tr -d '\000' 2>/dev/null <"$1"; fi; }

# hb VALOR [MULTIPLICADOR] -> tamanho legível em base 1024 (vazio se não numérico)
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

# Mascara valores de argumentos com nome sensível ("--password=x", "-Dtoken=x",
# "--api-key x"): PID 1 de container costuma ser a aplicação, com segredos na linha de comando.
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

# "mount" de BSD/macOS -> formato de /proc/self/mountinfo. Com isso, todo o código
# que já lê MOUNTINFO (raiz, noexec, montagens, FS de rede) serve também lá.
#   FreeBSD/macOS:   SRC on MP (TIPO, opç1, opç2)
#   OpenBSD/NetBSD:  SRC on MP type TIPO (opç1, opç2)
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

# Flags de CPU de macOS/BSD normalizadas para os nomes do Linux, para que hasf e
# x86_level_flags funcionem igual (ex.: SSE4.1 -> sse4_1, LZCNT -> abm, HV -> hypervisor).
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
# Emissores. Os probes chamam sec/kv/kvo/blk; o formato decide a renderização.
# Tudo é acumulado em BODY (sem subshell), para o VEREDITO poder vir no topo.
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

sec() {  # sec CHAVE "Título"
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

kv() {  # kv CHAVE "Rótulo" "valor"  (valor vazio => n/d; em JSON, null)
  _e3=$3
  case $_e3 in *"$NL"*) _e3=$(printf '%s' "$_e3" | tr '\n' ' ') ;; esac
  case $FORMAT in
    text)
      [ -n "$_e3" ] || _e3="${C_D}n/d${C_0}"
      _ew=$LW
      # printf alinha por bytes; compensa os bytes de continuação UTF-8 do rótulo
      case $2 in *[![:print:]]*) _ew=$(( LW + $(printf '%s' "$2" | tr -cd '\200-\277' | wc -c) )) ;; esac
      out "$(printf "  %-${_ew}s %s" "$2:" "$_e3")" ;;
    md)
      if [ "$MD_TBL" = 0 ]; then out "| Campo | Valor |"; out "|---|---|"; MD_TBL=1; fi
      [ -n "$_e3" ] || _e3='n/d'
      case $_e3 in *'|'*) _e3=$(printf '%s' "$_e3" | sed 's/|/\\|/g') ;; esac
      out "| $2 | $_e3 |" ;;
    json)
      if [ -n "$_e3" ]; then jfield "$1" "\"$(jesc "$_e3")\""; else jfield "$1" null; fi ;;
  esac
}

kvo() { [ -n "$3" ] || return 0; kv "$@"; }  # só emite se houver valor

blk() {  # blk CHAVE "Rótulo" "texto multilinha"
  if [ -z "$3" ]; then kv "$1" "$2" ""; return 0; fi
  _ecap=$CAPN
  [ "$FULL" = 1 ] && _ecap=0
  case $FORMAT in
    text)
      out "  $2:"
      out "$(printf '%s\n' "$3" | awk -v cap="$_ecap" '
        NF == 0 { next }
        { n++; if (cap == 0 || n <= cap) print "      " $0 }
        END { if (cap > 0 && n > cap) printf "      ... (+%d linhas; use --full)\n", n - cap }')" ;;
    md)
      out ""; out "**$2**"; out ""; out '```'
      out "$(printf '%s\n' "$3" | awk -v cap="$_ecap" '
        NF == 0 { next }
        { n++; if (cap == 0 || n <= cap) print }
        END { if (cap > 0 && n > cap) printf "... (+%d linhas; use --full)\n", n - cap }')"
      out '```'; out ""; MD_TBL=0 ;;
    json) jfield "$1" "$(jarr "$3")" ;;
  esac
}

finding() { FINDINGS="$FINDINGS$1$TAB$2$NL"; }   # níveis: ALTO, ATENCAO, INFO
findings_by_level() { printf '%s' "$FINDINGS" | awk -F "$TAB" -v l="$1" '$1 == l { print $2 }'; }

# =============================================================================
# Coleta de base (dados compartilhados por várias seções)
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
    # PID deste shell como o /proc montado o enxerga. Difere de $$ quando o /proc é
    # de outro namespace de PID (nsenter -p sem -m, unshare -p sem --mount-proc): aí
    # /proc/$$ seria OUTRO processo. O "read" embutido roda no próprio shell, então
    # /proc/self é ele (não um filho); /proc/PID/status tolera leitura byte a byte.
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
  # Fora do Linux não há /proc: as mesmas variáveis vêm de mount, ps e sysctl
  if [ "$OS_FAMILY" != linux ]; then
    MOUNTINFO=$(mount_to_mountinfo)
    PID1=$(ps -p 1 -o comm= 2>/dev/null | awk 'NF { print; exit }')
    PID1_CMD=''
    case $OS_FAMILY in darwin|bsd) CPU_FLAGS=$(unix_cpu_flags) ;; esac
  fi
}

# =============================================================================
# 1. Identidade e sessão
# =============================================================================
proxy_env() {
  for _vn in http_proxy https_proxy ftp_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY FTP_PROXY ALL_PROXY NO_PROXY; do
    eval "_vv=\${$_vn:-}"
    [ -n "$_vv" ] || continue
    case $_vn in
      no_proxy|NO_PROXY) printf '%s=(%s entradas); ' "$_vn" "$(printf '%s' "$_vv" | tr ',' '\n' | awk 'NF { n++ } END { print n + 0 }')" ;;
      *) printf '%s=%s; ' "$_vn" "$(printf '%s' "$_vv" | sed -e 's#//[^/@]*@#//***@#' -e 's#^[^/@:]*:[^/@]*@#***@#')" ;;
    esac
  done
}

probe_session() {
  sec sessao "Identidade e sessão"
  # id consulta o NSS (LDAP/SSSD): com o diretório fora do ar, pode demorar
  U_NAME=$(tmo id -un 2>/dev/null)
  [ -n "$U_NAME" ] || U_NAME=${USER:-${LOGNAME:-desconhecido}}
  U_GID=$(id -g 2>/dev/null)
  U_GROUPS=$(tmo id -Gn 2>/dev/null)
  kv usuario "Usuário efetivo" "$U_NAME (uid=$U_UID, gid=${U_GID:-?})"
  kv grupos "Grupos" "$U_GROUPS"
  if [ -r "$SELF/status" ]; then
    kvo uids "UIDs real/efetivo/salvo/fs" "$(awk '/^Uid:/ { print $2 "/" $3 "/" $4 "/" $5; exit }' "$SELF/status")"
  fi
  _pw=''
  have getent && _pw=$(tmo getent passwd "$U_NAME" 2>/dev/null | head -n1)
  [ -n "$_pw" ] || _pw=$(awk -F: -v u="$U_NAME" '$1 == u { print; exit }' /etc/passwd 2>/dev/null)
  U_HOME=$(printf '%s' "$_pw" | cut -d: -f6)
  _lsh=$(printf '%s' "$_pw" | cut -d: -f7)
  if [ "$OS_FAMILY" = darwin ] && have dscl; then
    # no macOS as contas vivem no Directory Services; /etc/passwd só tem as de sistema
    _dh=$(tmo dscl /Search -read "/Users/$U_NAME" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: *//p')
    _ds=$(tmo dscl /Search -read "/Users/$U_NAME" UserShell 2>/dev/null | sed -n 's/^UserShell: *//p')
    [ -n "$_dh" ] && U_HOME=$_dh
    [ -n "$_ds" ] && _lsh=$_ds
  fi
  [ -n "$U_HOME" ] || U_HOME=${HOME:-}
  kv home "Home" "$U_HOME"
  kvo shell_login "Shell de login" "$_lsh"
  _exe=''
  have readlink && _exe=$(readlink "$SELF/exe" 2>/dev/null)
  [ -n "$_exe" ] || _exe=$(ps -p $$ -o comm= 2>/dev/null | awk 'NF { print; exit }')
  kvo interpretador "Interpretador deste script" "$_exe"

  SSH_CIP='' SSH_SIP='' SSH_SPORT=''
  if [ -n "${SSH_CONNECTION:-}" ]; then
    read -r SSH_CIP _cport SSH_SIP SSH_SPORT <<EOF
$SSH_CONNECTION
EOF
    kv ssh "Sessão SSH" "cliente $SSH_CIP:$_cport -> servidor $SSH_SIP:$SSH_SPORT"
  else
    kv ssh "Sessão SSH" "não detectada (SSH_CONNECTION ausente)"
  fi
  _tty=$(tty 2>/dev/null) || _tty="sem TTY"
  kv tty "Terminal" "$_tty"
  have who && kvo who_m "Origem (who -m)" "$(tmo who -m 2>/dev/null | head -n1)"
  if [ -n "${SUDO_USER:-}" ]; then
    kv sudo_user "Elevado via sudo" "sim: usuário original $SUDO_USER (variáveis de SSH podem ter sido descartadas)"
  fi
  _mux=''
  [ -n "${TMUX:-}" ] && _mux=tmux
  [ -n "${STY:-}" ] && _mux="${_mux:+$_mux, }screen"
  kvo multiplexador "Multiplexador" "$_mux"
  _ci=''
  for _vn in GITHUB_ACTIONS GITLAB_CI JENKINS_URL BUILDKITE CIRCLECI TRAVIS TF_BUILD DRONE CI; do
    eval "_vv=\${$_vn:-}"
    [ -n "$_vv" ] && _ci="${_ci:+$_ci }$_vn"
  done
  kvo ci "Variáveis de CI" "$_ci"
  if have who; then
    _wl=$(tmo who 2>/dev/null)
    _wn=$(printf '%s' "$_wl" | awk 'NF { n++ } END { print n + 0 }')
    _wu=$(printf '%s\n' "$_wl" | awk 'NF { print $1 }' | sort -u | tr '\n' ' ')
    kv sessoes "Sessões abertas (who)" "$_wn${_wu:+ — usuários: $_wu}"
  fi
  kv locale "Locale do usuário" "LANG=${ORIG_LANG:-(vazio)} LC_ALL=${ORIG_LC_ALL:-(vazio)}"
  kv umask "umask" "$(umask)"
  kv cwd "Diretório atual" "$(pwd)"
  kv path "PATH (original)" "$ORIG_PATH"
  _sens=$(awk 'BEGIN { for (k in ENVIRON) if (toupper(k) ~ /(TOKEN|SECRET|PASSW|API_?KEY|ACCESS_KEY|PRIVATE_KEY|CREDENTIAL)/) print k }' | sort | tr '\n' ' ')
  kvo env_sensiveis "Env com nome sensível" "${_sens:+${_sens}(valores omitidos)}"
  PROXY_ENV=$(proxy_env)
  kvo proxy "Proxy no ambiente" "${PROXY_ENV%; }"
  endsec
}

# =============================================================================
# 2. Sistema operacional (userland e kernel)
# =============================================================================
osr_get() {
  sed -n "s/^$1=//p" "$OSR" 2>/dev/null | head -n1 |
    sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\\(.*\\)'\$/\\1/"
}

# O kernel é compartilhado entre host e containers: sua assinatura denuncia
# quem o compilou — quase sempre a distribuição do HOST.
infer_kernel_vendor() {
  case $OS_FAMILY in
    darwin)
      _xnu=$(printf '%s' "$K_VER" | sed -n 's/.*root:\(xnu-[^/]*\).*/\1/p')
      printf 'Apple XNU%s' "${_xnu:+ ($_xnu)}"; return ;;
    bsd) printf '%s (kernel do próprio sistema)' "$OS_KERNEL"; return ;;
    windows-posix) printf 'Windows NT, visto através da camada %s' "${OS_KERNEL%%_*}"; return ;;
    unix|outro) printf '%s %s' "$OS_KERNEL" "$K_REL"; return ;;
  esac
  _lr=$(lower "$K_REL $PROC_VERSION")
  case $_lr in
    *microsoft-standard*|*wsl2*) printf 'Microsoft (WSL2): host Windows'; return ;;
    *-microsoft*) printf 'Microsoft (WSL1): host Windows'; return ;;
    *linuxkit*) printf 'LinuxKit: VM do Docker Desktop (host macOS ou Windows)'; return ;;
    *orbstack*) printf 'OrbStack: VM em host macOS'; return ;;
    *"sun jan 10 15:06:54 pst 2016"*) printf 'gVisor: kernel emulado em espaço de usuário (versão fictícia)'; return ;;
    *-pve*) printf 'Proxmox VE'; return ;;
    *unraid*) printf 'Unraid'; return ;;
    *truenas*) printf 'TrueNAS SCALE'; return ;;
    *uek*) printf 'Oracle Linux (UEK)'; return ;;
  esac
  _el=$(printf '%s' "$K_REL" | sed -n 's/.*\.el\([0-9][0-9]*\)_\([0-9][0-9]*\).*/\1.\2/p')
  [ -n "$_el" ] || _el=$(printf '%s' "$K_REL" | sed -n 's/.*\.el\([0-9][0-9]*\).*/\1/p')
  if [ -n "$_el" ]; then printf 'família Enterprise Linux %s (RHEL/Rocky/Alma/CentOS)' "$_el"; return; fi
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
  printf 'indeterminada (kernel compilado sob medida ou sem assinatura de distribuição)'
}

describe_taint() {
  [ "$1" = 0 ] && { printf '0 (limpo)'; return; }
  _d=''
  [ $(( $1 & 1 )) -ne 0 ] && _d="$_d P=módulo proprietário;"
  [ $(( $1 & 128 )) -ne 0 ] && _d="$_d D=kernel já sofreu OOPS;"
  [ $(( $1 & 512 )) -ne 0 ] && _d="$_d W=warning do kernel;"
  [ $(( $1 & 4096 )) -ne 0 ] && _d="$_d O=módulo fora da árvore;"
  [ $(( $1 & 8192 )) -ne 0 ] && _d="$_d E=módulo não assinado;"
  [ $(( $1 & 32768 )) -ne 0 ] && _d="$_d K=livepatch;"
  printf '%s (%s )' "$1" "${_d:- outros bits}"
}

detect_libc() {
  case $OS_FAMILY in
    darwin) printf 'libSystem (macOS)'; return ;;
    bsd) printf 'libc do sistema base do %s' "$OS_KERNEL"; return ;;
  esac
  _g=$(getconf GNU_LIBC_VERSION 2>/dev/null)
  if [ -n "$_g" ]; then printf '%s' "$_g"; return; fi
  for _f in /lib/ld-musl-*.so.1 /usr/lib/ld-musl-*.so.1; do
    if [ -e "$_f" ]; then
      _m=$("$_f" 2>&1 </dev/null | sed -n 's/^Version \(.*\)$/\1/p' | head -n1)
      printf 'musl %s' "${_m:-(versão n/d)}"; return
    fi
  done
  if have ldd; then
    _l=$(tmo ldd --version 2>&1 | head -n1)
    if [ -n "$_l" ]; then printf '%s' "$_l"; return; fi
  fi
}

probe_os() {
  sec sistema "Sistema operacional: userland e kernel"
  BSD_USERLAND=''

  OSR='' OS_PRETTY='' OS_ID='' _like='' _ver='' _code='' _send='' _variant=''
  # TERRENO_OS_RELEASE: gancho para testes com sistemas simulados
  for _f in ${TERRENO_OS_RELEASE:-} /etc/os-release /usr/lib/os-release; do
    if [ -r "$_f" ]; then OSR=$_f; break; fi
  done
  # os-release é parseado, nunca executado com ".": numa imagem desconhecida
  # ele é só um arquivo de texto qualquer.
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
      # -u: userland instalado; -r: kernel em execução. Numa jail, o kernel é o do host.
      BSD_USERLAND=$(tmo freebsd-version -u 2>/dev/null)
      OS_PRETTY="$OS_KERNEL ${BSD_USERLAND:-$K_REL}"; OS_ID=$(lower "$OS_KERNEL") ;;
    OpenBSD|NetBSD)
      OS_PRETTY="$OS_KERNEL $K_REL"; OS_ID=$(lower "$OS_KERNEL") ;;
    MINGW*|MSYS*|CYGWIN*)
      OS_PRETTY="Windows (camada POSIX: ${OS_KERNEL%%_*})"; OS_ID=windows ;;
  esac
  [ -n "$OS_PRETTY" ] || OS_PRETTY="indeterminada (sem /etc/os-release)"
  kv distro "Distribuição (userland)" "$OS_PRETTY"
  kvo id "ID (ID_LIKE)" "$OS_ID${_like:+ ($_like)}"
  kvo versao "Versão" "$_ver${_code:+ ($_code)}"
  [ "$OS_ID" = debian ] && [ -r /etc/debian_version ] && kv debian_version "Versão pontual (debian_version)" "$(rd /etc/debian_version)"
  kvo variante "Variante" "$_variant"
  kvo fim_suporte "Fim de suporte declarado" "$_send"
  kv kernel "Kernel" "$OS_KERNEL $K_REL ($K_MACH)"
  if [ -n "${BSD_USERLAND:-}" ] && [ "$BSD_USERLAND" != "$K_REL" ]; then
    kv userland_vs_kernel "Userland x kernel" "userland $BSD_USERLAND, kernel $K_REL (normal após atualização parcial, ou numa jail com userland próprio)"
  fi
  [ "$OS_KERNEL" = OpenBSD ] && kvo kern_version "kern.version" "$(sc kern.version | head -n1)"
  kvo kernel_build "Build (uname -v)" "$K_VER"
  kvo proc_version "/proc/version" "$PROC_VERSION"
  KV_INFER=$(infer_kernel_vendor)
  kv kernel_origem "Origem do kernel (inferida)" "$KV_INFER"
  if [ "$OS_FAMILY" = linux ]; then
    kvo cmdline "Cmdline do kernel" "$(redact "$(rd /proc/cmdline)")"
    _t=$(rd /proc/sys/kernel/tainted)
    if isnum "$_t"; then kv tainted "Kernel tainted" "$(describe_taint "$_t")"; fi
  fi
  LIBC=$(detect_libc)
  kv libc "Biblioteca C" "$LIBC"

  case $MOUNTINFO in *hidepid=*) HIDEPID=1 ;; *) HIDEPID='' ;; esac
  if [ "$OS_KERNEL" = Linux ]; then
    kv pid1 "PID 1 (init)" "${PID1:-ilegível}${PID1_CMD:+ — $(redact "$PID1_CMD")}"
  else
    kvo pid1 "PID 1 (init)" "$PID1"
  fi
  [ -n "$HIDEPID" ] && kv hidepid "/proc com hidepid" "sim: processos de outros usuários ficam invisíveis"
  if [ "$PID1" = systemd ] && have systemctl; then
    _sv=$(tmo systemctl --version 2>/dev/null | head -n1)
    _st=$(tmo systemctl is-system-running 2>/dev/null)
    _failed=$(tmo systemctl list-units --failed --no-legend --plain --no-pager 2>/dev/null | awk 'NF { n++ } END { print n + 0 }')
    kv systemd "systemd" "$_sv — estado: ${_st:-?}; unidades em falha: $_failed"
    if isnum "$_failed" && [ "$_failed" -gt 0 ]; then
      finding ATENCAO "systemd com $_failed unidade(s) em falha (veja: systemctl --failed)."
    fi
    blk servicos "Serviços em execução" "$(tmo systemctl list-units --type=service --state=running --no-legend --plain --no-pager 2>/dev/null | awk '{ print $1 }')"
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
  kv gerenciadores "Gerenciadores de pacotes" "$_pm"
  _cnt=''
  if [ "$OS_FAMILY" != linux ]; then :
  elif have dpkg-query; then _cnt="dpkg: $(tmo dpkg-query -f '.\n' -W 2>/dev/null | wc -l | tr -d ' ')"
  elif have rpm; then _cnt="rpm: $(tmo rpm -qa 2>/dev/null | wc -l | tr -d ' ')"
  elif have apk; then _cnt="apk: $(tmo apk info 2>/dev/null | wc -l | tr -d ' ')"
  elif have pacman; then _cnt="pacman: $(tmo pacman -Qq 2>/dev/null | wc -l | tr -d ' ')"
  fi
  if [ "$OS_FAMILY" != bsd ]; then :
  elif [ "$OS_KERNEL" = FreeBSD ] && have pkg && tmo pkg -N >/dev/null 2>&1; then
    # "pkg -N" não inicializa o pkg; "pkg info" sem ele ofereceria instalar o pkg
    _cnt="pkg: $(tmo pkg info -q 2>/dev/null | wc -l | tr -d ' ')"
  elif have pkg_info; then _cnt="pkg_info: $(tmo pkg_info 2>/dev/null | wc -l | tr -d ' ')"
  fi
  if [ "$OS_FAMILY" = darwin ]; then
    for _cel in /opt/homebrew/Cellar /usr/local/Cellar; do
      [ -d "$_cel" ] || continue
      set -- "$_cel"/*
      [ -e "$1" ] && _cnt="${_cnt:+$_cnt; }Homebrew: $# fórmula(s) em $_cel"
    done
  fi
  kvo pacotes "Pacotes instalados" "$_cnt"
  endsec
}

# =============================================================================
# 3. Isolamento: containers, virtualização e o "SO real"
#    Containers: cada sinal tem peso; veredito só com escore >= 3. Marcadores
#    isolados (/.dockerenv, /run/systemd/container) podem ser resíduos de uma
#    imagem convertida em disco de VM — e enganam ferramentas ingênuas.
# =============================================================================
ct_sig() {  # ct_sig PESO "evidência" [motor]
  CT_SCORE=$(( CT_SCORE + $1 ))
  case $1 in -*) _cl='contra' ;; 1) _cl='fraco' ;; 2) _cl='médio' ;; *) _cl='forte' ;; esac
  CT_EV="$CT_EV- [$_cl] $2$NL"
  if [ -n "${3:-}" ] && [ "$1" -gt "$CT_ENG_W" ]; then CT_ENG=$3; CT_ENG_W=$1; fi
}
vm_sig()    { VM_EV="$VM_EV- $1$NL"; if [ -n "${2:-}" ] && [ -z "$VM" ]; then VM=$2; fi; }
phys_sig()  { VM_EV="$VM_EV- [físico] $1$NL"; }
chain_add() { ISO_CHAIN="${ISO_CHAIN:+$ISO_CHAIN -> }$1"; }

chassis_name() {
  case $1 in
    1) printf 'outro (comum em VMs)' ;; 2) printf 'desconhecido' ;;
    3|4|5|6|7|15|16|24|35|36) printf 'desktop' ;;
    8|9|10|14|30|31|32) printf 'notebook/portátil' ;;
    11) printf 'handheld' ;; 13) printf 'all-in-one' ;;
    12|18|19|20|21|22) printf 'expansão/periférico/RAID' ;;
    17) printf 'servidor (main server chassis)' ;; 23) printf 'servidor de rack' ;;
    25) printf 'chassi multissistema' ;; 26|27) printf 'CompactPCI/ATCA (telecom)' ;;
    28|29) printf 'blade' ;; 33) printf 'gateway IoT' ;; 34) printf 'PC embarcado' ;;
    '') ;; *) printf 'tipo %s' "$1" ;;
  esac
}

secure_boot() {
  _sbf=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
  [ -r "$_sbf" ] || return 0
  _sbv=$(od -An -tu1 "$_sbf" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) v = $i } END { print v }')
  case $_sbv in 1) printf 'ativo' ;; 0) printf 'inativo' ;; esac
}

# Classifica uma string DMI/SMBIOS em minúsculas: provedor de nuvem (CLOUD),
# hipervisor (DMI_VIRT) e fabricante de hardware físico (DMI_PHYS=1).
# Compartilhada pelo Linux (/sys/class/dmi) e pelos BSDs (kenv/sysctl).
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
    *openstack*) CLOUD="OpenStack (nuvem pública ou privada)" ;;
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
      case $_hwm in VirtualMac*) vm_sig "hw.model = $_hwm (Mac virtual do Virtualization.framework)" apple-virtualization ;; esac
      [ "$(sc kern.hv_vmm_present)" = 1 ] && vm_sig "kern.hv_vmm_present = 1: este macOS roda como convidado de um hipervisor" hipervisor
      hasf hypervisor && vm_sig "CPU anuncia VMM em machdep.cpu.features: há um hipervisor abaixo" hipervisor
      [ "$(sc sysctl.proc_translated)" = 1 ] && EMU="Rosetta 2: este shell é x86_64 traduzido numa CPU Apple Silicon"
      if [ -z "$VM" ] && [ -n "$_hwm" ]; then HW_PHYS="Mac $_hwm"; phys_sig "hw.model = $_hwm (Mac físico)"; fi ;;
    bsd)
      if [ "$(sc security.jail.jailed)" = 1 ]; then
        ct_sig 5 "security.jail.jailed = 1: este processo roda dentro de uma jail" "jail do $OS_KERNEL"
        [ "$(sc security.jail.vnet)" = 1 ] && CT_EV="$CT_EV    a jail tem pilha de rede própria (VNET)$NL"
      fi
      _vg=$(sc kern.vm_guest)
      case $_vg in ''|none) ;; *) vm_sig "kern.vm_guest = $_vg" "$_vg" ;; esac
      hasf hypervisor && vm_sig "CPU anuncia a flag HV no dmesg de boot: há um hipervisor abaixo" hipervisor
      if [ -r "$DMESG_BOOT" ]; then
        _hvl=$(grep -E '^Hypervisor:|^pvbus[0-9]* at ' "$DMESG_BOOT" | head -n1)
        [ -n "$_hvl" ] && vm_sig "dmesg de boot: $_hvl" hipervisor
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
      [ -n "$CLOUD" ] && vm_sig "SMBIOS indica o provedor: $CLOUD"
      if [ -n "$DMI_PHYS" ] && [ -z "$VM" ]; then HW_PHYS="$D_VEND $D_PROD"; phys_sig "SMBIOS de fabricante de hardware: $D_VEND / $D_PROD"; fi ;;
  esac
  [ "$CT_SCORE" -ge 3 ] && { CT=$CT_ENG; CT_CONF=alta; }
  [ -n "$EMU" ] && finding ATENCAO "Emulação de arquitetura: $EMU. Desempenho menor e instruções podem faltar."
  [ -n "$CT" ] && chain_add "$CT"
  [ -n "$VM" ] && VM_DESC="$VM${CLOUD:+ em $CLOUD}"
  if [ -n "$VM_DESC" ]; then chain_add "VM $VM_DESC"
  elif [ -n "$CLOUD" ]; then chain_add "$CLOUD sem hipervisor visível (instância bare metal?)"
  elif [ -n "$HW_PHYS" ]; then chain_add "bare metal: $HW_PHYS"
  elif [ "$OS_FAMILY" = windows-posix ]; then chain_add "camada POSIX ($OS_KERNEL) sobre Windows"
  else chain_add "hardware não identificado"
  fi
  if [ "$OS_FAMILY" = windows-posix ]; then
    HOST_OS="Windows (visto pela camada ${OS_KERNEL%%_*}; para medir o Windows de fato, use terreno.ps1)"; HOST_CONF=alta
  elif [ -n "$CT" ]; then
    HOST_OS="$OS_KERNEL $K_REL: o kernel é do host e é compartilhado com a jail (userland da jail: ${BSD_USERLAND:-?})"; HOST_CONF=alta
  elif [ -n "$VM_DESC" ]; then
    HOST_OS="$OS_PRETTY é o SO real desta VM; o host físico (hipervisor) não é observável daqui"; HOST_CONF=alta
  else
    HOST_OS="$OS_PRETTY (sem jail nem VM detectadas)"
    case $OS_FAMILY in darwin|bsd) HOST_CONF=alta ;; *) HOST_CONF=média ;; esac
  fi
  kv cadeia "Cadeia de isolamento" "$ISO_CHAIN"
  kv so_real "SO real do host (inferência)" "$HOST_OS"
  kv confianca "Confiança da inferência" "$HOST_CONF"
  [ "$OS_FAMILY" = bsd ] && kv container "Jail" "${CT:-não (security.jail.jailed = 0)}"
  kv virtualizacao "Virtualização" "${VM_DESC:-não detectada}"
  kvo nuvem "Provedor de nuvem (SMBIOS)" "$CLOUD"
  kvo emulacao "Emulação de arquitetura" "$EMU"
  kvo modelo "Modelo (hw.model)" "$_hwm"
  [ "$OS_FAMILY" = bsd ] && kvo dmi "SMBIOS: fabricante / produto" "${D_VEND:+$D_VEND / $D_PROD}"
  case $OS_FAMILY in
    darwin) kv nota "Nota" "o macOS não tem containers nativos: containers Linux rodam numa VM (Docker Desktop, Colima, OrbStack)" ;;
    bsd) kv nota "Nota" "no BSD o isolamento é a jail (FreeBSD) ou chroot; namespaces e cgroups são do Linux" ;;
    *) kv nota "Nota" "sem coletor dedicado para $OS_KERNEL: namespaces, cgroups e DMI são do Linux" ;;
  esac
  [ -n "$CT_EV" ] && blk evid_container "Evidências de jail [peso]" "$CT_EV"
  blk evid_vm "Evidências de virtualização/hardware" "$VM_EV"
}

probe_isolation() {
  sec isolamento "Isolamento: containers, virtualização e o SO real"
  CT='' CT_ENG='' CT_ENG_W=0 CT_SCORE=0 CT_EV='' CT_ID='' CT_CONF='' K8S='' K8S_NS=''
  VM='' VM_EV='' VM_DETAIL='' VM_DESC='' HV_FLAG='' CLOUD='' SANDBOX='' WSL='' WIN_VER=''
  EMU='' HW_PHYS='' USERNS=0 UIDMAP='' NO_DMI=0 ISO_CHAIN='' HOST_OS='' HOST_CONF=''
  ROOT_FST='' ROOT_SRC='' SDV_C='' SDV_V=''
  if [ "$OS_KERNEL" != Linux ]; then
    isolation_nonlinux
    endsec
    return 0
  fi

  # --- WSL, gVisor, Kata, microVMs, VMs de Docker Desktop ---
  case $(lower "$K_REL") in
    *microsoft-standard*|*wsl2*) WSL=2 ;;
    *microsoft*) WSL=1 ;;
  esac
  [ -z "$WSL" ] && [ -n "${WSL_DISTRO_NAME:-}" ] && WSL=2
  if [ -n "$WSL" ]; then
    vm_sig "kernel '$K_REL' é da Microsoft: WSL$WSL (distro: ${WSL_DISTRO_NAME:-?})"
    if have cmd.exe; then
      WIN_VER=$(cd /mnt/c 2>/dev/null || true; tmo cmd.exe /c ver 2>/dev/null | tr -d '\r' | sed -n 's/.*\[\(.*\)\].*/\1/p' | head -n1)
    fi
  fi
  case $(lower "$PROC_VERSION $K_VER") in
    *"sun jan 10 15:06:54 pst 2016"*) SANDBOX=gVisor; ct_sig 4 "assinatura do gVisor em /proc/version (kernel emulado)" "gVisor (runsc)" ;;
  esac
  if [ -z "$SANDBOX" ] && have dmesg; then
    case $(tmo dmesg 2>/dev/null | head -n 30) in
      *gVisor*) SANDBOX=gVisor; ct_sig 4 "dmesg menciona gVisor" "gVisor (runsc)" ;;
    esac
  fi
  _kcmd=$(rd /proc/cmdline)
  case $_kcmd in *kata*) SANDBOX=${SANDBOX:-Kata Containers}; vm_sig "cmdline do kernel menciona kata: container dentro de microVM (Kata)" ;; esac
  case "$_kcmd $PID1_CMD" in *firecracker*) VM_DETAIL="Firecracker (microVM sobre KVM)"; vm_sig "cmdline do kernel/PID 1 mencionam firecracker" ;; esac
  case $_kcmd in *virtio_mmio.device=*) VM_DETAIL=${VM_DETAIL:-"microVM com virtio-mmio (Firecracker/Cloud Hypervisor)"}; vm_sig "dispositivos virtio-mmio na cmdline do kernel" ;; esac
  case $(lower "$K_REL") in
    *linuxkit*) vm_sig "kernel LinuxKit: VM do Docker Desktop (host macOS ou Windows)" docker-desktop ;;
    *orbstack*) vm_sig "kernel do OrbStack: VM em host macOS" orbstack ;;
  esac

  # --- Marcadores de container ---
  [ -f /.dockerenv ] && ct_sig 2 "/.dockerenv existe (marcador do Docker; pode ser resíduo de imagem)" docker
  if [ -f /run/.containerenv ]; then
    ct_sig 3 "/run/.containerenv existe (Podman/Buildah/CRI-O)" podman
    _ce=$(grep -E '^(engine|name|image|rootless)=' /run/.containerenv 2>/dev/null | tr '\n' ' ')
    [ -n "$_ce" ] && CT_EV="$CT_EV    containerenv: $_ce$NL"
  fi
  _scm=$(rd /run/systemd/container)
  [ -n "$_scm" ] && ct_sig 1 "/run/systemd/container = '$_scm' (marcador; pode ser resíduo da imagem)" "$_scm"
  _hcm=$(rd /run/host/container-manager)
  [ -n "$_hcm" ] && ct_sig 2 "/run/host/container-manager = '$_hcm'" "$_hcm"
  if [ -n "${container:-}" ]; then
    ct_sig 2 "variável container=$container no ambiente" "$container"
  else
    _p1c=''
    [ -r /proc/1/environ ] && _p1c=$(tr '\000' '\n' 2>/dev/null </proc/1/environ | sed -n 's/^container=//p' | head -n1)
    [ -n "$_p1c" ] && ct_sig 3 "PID 1 iniciado com container=$_p1c (definido pelo runtime)" "$_p1c"
  fi
  if [ -n "${KUBERNETES_SERVICE_HOST:-}" ] || [ -d /var/run/secrets/kubernetes.io ]; then
    K8S=1
    if [ -d /var/run/secrets/kubernetes.io/serviceaccount ]; then _sa=sim; else _sa=não; fi
    ct_sig 3 "Kubernetes: KUBERNETES_SERVICE_HOST=${KUBERNETES_SERVICE_HOST:-(vazio)}; serviceaccount montada: $_sa" kubernetes
    K8S_NS=$(rd /var/run/secrets/kubernetes.io/serviceaccount/namespace)
  fi
  case $CG_SELF in
    *kubepods*) K8S=1; ct_sig 3 "cgroup do processo sob kubepods (pod Kubernetes)" kubernetes ;;
    *docker*) ct_sig 3 "cgroup do processo menciona docker" docker ;;
    *libpod*) ct_sig 3 "cgroup do processo menciona libpod (Podman)" podman ;;
    *crio-*) ct_sig 3 "cgroup do processo menciona crio (CRI-O)" cri-o ;;
    */lxc*|*lxc.payload*) ct_sig 3 "cgroup do processo sob lxc" lxc ;;
    *machine.slice*) ct_sig 1 "cgroup em machine.slice (systemd-nspawn/Podman/libvirt)" ;;
  esac
  case $CG_SELF in '0::/') ct_sig 1 "cgroup v2 do processo é '/': namespace de cgroup próprio (comum em containers)" ;; esac

  # --- Sistema de arquivos raiz ---
  # campos do mountinfo nunca têm espaço (o kernel os escapa como \040); "|" é
  # evitado de propósito: no mksh ele é metacaractere dentro de ${var%%padrão}
  _root=$(printf '%s\n' "$MOUNTINFO" | awk '$5 == "/" { for (i = 7; i <= NF; i++) if ($i == "-") { r = $(i + 1) " " $(i + 2) " " $(i + 3); break } } END { print r }')
  read -r ROOT_FST ROOT_SRC _rso <<EOF
$_root
EOF
  case $ROOT_FST in
    overlay|aufs|fuse-overlayfs|fuse.fuse-overlayfs)
      case $_rso in
        */var/lib/docker/*) ct_sig 4 "raiz (/) é $ROOT_FST com camadas em /var/lib/docker" docker ;;
        */containers/storage/*) ct_sig 4 "raiz (/) é $ROOT_FST com camadas em containers/storage (Podman/CRI-O)" podman ;;
        */rancher/k3s/*) K8S=1; ct_sig 4 "raiz (/) é $ROOT_FST com camadas do k3s" containerd ;;
        */containerd/*) ct_sig 3 "raiz (/) é $ROOT_FST com camadas do containerd" containerd ;;
        *) ct_sig 1 "raiz (/) é $ROOT_FST (típico de container, mas também de live-CD)" ;;
      esac ;;
    ext2|ext3|ext4|xfs|btrfs|f2fs)
      case $ROOT_SRC in
        */docker*) ;;
        /dev/*) ct_sig -1 "raiz (/) é $ROOT_FST direto no dispositivo $ROOT_SRC (padrão de VM/host)" ;;
      esac ;;
  esac
  case $ROOT_SRC in *subvol-*-disk-*) ct_sig 3 "raiz em subvolume ZFS no padrão do Proxmox (CT LXC)" lxc ;; esac

  # --- Arquivos injetados por runtimes (bind mounts) ---
  _bind=$(printf '%s\n' "$MOUNTINFO" | awk '$5 == "/etc/hostname" || $5 == "/etc/hosts" || $5 == "/etc/resolv.conf" { print $4 }')
  if [ -n "$_bind" ]; then
    case $_bind in
      */overlay-containers/*|*/libpod/*) ct_sig 4 "/etc/hosts|hostname injetados pelo Podman" podman ;;
      */docker/containers/*) ct_sig 4 "/etc/hosts|hostname|resolv.conf injetados de /var/lib/docker/containers/<id>" docker ;;
      */kubelet/pods/*|*/sandboxes/*) K8S=1; ct_sig 4 "/etc/hosts|hostname injetados pelo kubelet/CRI" kubernetes ;;
      */containers/*) ct_sig 3 "/etc/hosts|hostname injetados de containers/<id>" docker ;;
      *) ct_sig 2 "/etc/hosts|hostname|resolv.conf são bind-mounts (injetados por um runtime)" ;;
    esac
    CT_ID=$(printf '%s\n' "$_bind" | sed -n -e 's#.*containers/\([0-9a-f]\{64\}\)/.*#\1#p' -e 's#.*sandboxes/\([0-9a-f]\{64\}\)/.*#\1#p' | head -n1)
  fi
  case $MOUNTINFO in *fuse.lxcfs*) ct_sig 2 "lxcfs montado: /proc virtualizado (LXC/LXD/Incus)" lxc ;; esac
  [ -S /dev/lxd/sock ] && ct_sig 4 "/dev/lxd/sock existe (container LXD/Incus)" lxd
  if [ -d /proc/vz ] && [ ! -d /proc/bc ]; then ct_sig 4 "/proc/vz sem /proc/bc (container OpenVZ/Virtuozzo)" openvz; fi
  if [ -n "${APPTAINER_CONTAINER:-}${SINGULARITY_CONTAINER:-}" ] || [ -d /.singularity.d ]; then
    ct_sig 4 "Apptainer/Singularity (${APPTAINER_CONTAINER:-${SINGULARITY_CONTAINER:-/.singularity.d}})" apptainer
  fi

  # --- PID 1, ptrace e user namespace ---
  case $PID1 in
    tini|docker-init|dumb-init|catatonit|pause|supervisord) ct_sig 2 "PID 1 é '$PID1' (init típico de container)" ;;
    s6-svscan) ct_sig 1 "PID 1 é s6-svscan (comum com s6-overlay em containers)" ;;
    ''|systemd|init|upstart|launchd|openrc-init|runit|runsvdir|busybox) ;;
    *)
      case $PID1_CMD in
        *firecracker*) vm_sig "PID 1 ('$PID1') é o init de uma microVM Firecracker" ;;
        *) ct_sig 1 "PID 1 é '$PID1', não um init de sistema (indício de container)" ;;
      esac ;;
  esac
  _tp=$(awk '/^TracerPid:/ { print $2; exit }' "$SELF/status" 2>/dev/null)
  if isnum "$_tp" && [ "$_tp" != 0 ]; then
    _tn=$(rd "/proc/$_tp/comm")
    case $_tn in
      proot*) ct_sig 3 "processo sob ptrace de '$_tn' (proot: pseudo-container sem kernel próprio)" proot ;;
      *) CT_EV="$CT_EV- [nota] processo sob ptrace (TracerPid=$_tp${_tn:+ $_tn}): strace/depurador?$NL" ;;
    esac
  fi
  [ -r "$SELF/uid_map" ] && UIDMAP=$(awk '{ $1 = $1; printf "%s; ", $0 }' "$SELF/uid_map" 2>/dev/null)
  case $UIDMAP in
    ''|'0 0 4294967295; ') ;;
    *) USERNS=1; ct_sig 2 "user namespace próprio (uid_map: ${UIDMAP%; }): uids daqui são remapeados no host" ;;
  esac
  CHROOT=''
  if have systemd-detect-virt; then
    SDV_C=$(tmo systemd-detect-virt -c 2>/dev/null)
    SDV_V=$(tmo systemd-detect-virt -v 2>/dev/null)
    tmo systemd-detect-virt -r >/dev/null 2>&1 && CHROOT=1
  fi

  # --- Sinais de virtualização (o hipervisor se anuncia pela CPUID) ---
  case $CPU_FLAGS in *" hypervisor "*) HV_FLAG=1; vm_sig "CPU expõe a flag 'hypervisor' (CPUID): há um hipervisor abaixo deste kernel" ;; esac
  if [ -n "$SDV_V" ] && [ "$SDV_V" != none ]; then vm_sig "systemd-detect-virt -v: $SDV_V" "$SDV_V"; fi
  _hvv=$(lscpu_get 'Hypervisor vendor')
  [ -n "$_hvv" ] && vm_sig "lscpu: Hypervisor vendor = $_hvv" "$(lower "$_hvv")"
  _hvt=$(rd /sys/hypervisor/type)
  [ -n "$_hvt" ] && vm_sig "/sys/hypervisor/type = $_hvt" "$_hvt"
  [ -d /proc/xen ] && vm_sig "/proc/xen existe" xen
  _cs=$(rd /sys/devices/system/clocksource/clocksource0/current_clocksource)
  case $_cs in
    kvm-clock) vm_sig "clocksource kvm-clock" kvm ;;
    hyperv*) vm_sig "clocksource $_cs" microsoft ;;
    xen) vm_sig "clocksource xen" xen ;;
  esac

  # --- DMI/SMBIOS (sem números de série: são exclusivos de root e pessoais) ---
  _dmi=/sys/class/dmi/id
  D_VEND=$(rd $_dmi/sys_vendor); D_PROD=$(rd $_dmi/product_name); D_PVER=$(rd $_dmi/product_version)
  D_BVEND=$(rd $_dmi/board_vendor); D_BNAME=$(rd $_dmi/board_name)
  D_BIOSV=$(rd $_dmi/bios_vendor); D_BIOSVER=$(rd $_dmi/bios_version); D_BIOSDATE=$(rd $_dmi/bios_date)
  D_CHT=$(rd $_dmi/chassis_type); D_CHV=$(rd $_dmi/chassis_vendor); D_ASSET=$(rd $_dmi/chassis_asset_tag)
  [ -d $_dmi ] || NO_DMI=1
  _dl=$(lower "$D_VEND / $D_PROD / $D_PVER / $D_BVEND / $D_BNAME / $D_BIOSV / $D_BIOSVER / $D_CHV / $D_ASSET")
  dmi_classify "$_dl"
  [ -n "$DMI_VIRT" ] && vm_sig "DMI: '$D_VEND' / '$D_PROD' / BIOS '$D_BIOSV' -> $DMI_VIRT" "$DMI_VIRT"
  [ -n "$CLOUD" ] && vm_sig "DMI indica o provedor: $CLOUD"
  if [ -n "$DMI_PHYS" ]; then HW_PHYS="$D_VEND $D_PROD"; phys_sig "DMI de fabricante de hardware: $D_VEND / $D_PROD"; fi

  # --- PCI, NICs e módulos de convidado ---
  case $PCI_VENDORS in *" 0x1af4 "*) vm_sig "dispositivos PCI virtio (vendor 0x1af4)" "kvm/qemu (virtio)" ;; esac
  case $PCI_VENDORS in *" 0x15ad "*) vm_sig "dispositivos PCI VMware (0x15ad)" vmware ;; esac
  case $PCI_VENDORS in *" 0x80ee "*) vm_sig "dispositivo PCI VirtualBox (0x80ee)" oracle-virtualbox ;; esac
  case $PCI_VENDORS in *" 0x5853 "*) vm_sig "dispositivo de plataforma Xen (0x5853)" xen ;; esac
  case $PCI_VENDORS in *" 0x1d0f "*) vm_sig "dispositivos PCI da Amazon (0x1d0f: ENA/NVMe do AWS Nitro)" ;; esac
  case $PCI_VENDORS in *" 0x1ae0 "*) vm_sig "dispositivos PCI do Google (0x1ae0: gVNIC/NVMe)" ;; esac
  case $PCI_VENDORS in *" 0x1a03 "*) phys_sig "controladora ASPEED (0x1a03): BMC típico de servidor físico"; HW_PHYS=${HW_PHYS:-servidor com BMC ASPEED} ;; esac
  for _n in /sys/class/net/*; do
    [ -e "$_n" ] || continue
    _i=${_n##*/}
    [ "$_i" = lo ] && continue
    _mac=$(lower "$(rd "$_n/address")")
    if [ -e "$_n/device" ]; then
      _drv=''
      if have readlink && [ -L "$_n/device/driver" ]; then _drv=$(readlink "$_n/device/driver"); _drv=${_drv##*/}; fi
      case $_mac in
        52:54:00:*) vm_sig "NIC $_i com MAC 52:54:00:* (QEMU/KVM)" ;;
        00:16:3e:*) vm_sig "NIC $_i com MAC 00:16:3e:* (Xen)" ;;
        00:50:56:*|00:0c:29:*|00:05:69:*|00:1c:14:*) vm_sig "NIC $_i com MAC de OUI VMware" ;;
        08:00:27:*) vm_sig "NIC $_i com MAC 08:00:27:* (VirtualBox)" ;;
        00:15:5d:*) vm_sig "NIC $_i com MAC 00:15:5d:* (Hyper-V)" ;;
        00:0d:3a:*|00:22:48:*) vm_sig "NIC $_i com MAC de OUI Microsoft usado no Azure" ;;
        00:1c:42:*) vm_sig "NIC $_i com MAC 00:1c:42:* (Parallels)" ;;
        42:01:0a:*) vm_sig "NIC $_i com MAC 42:01:0a:* (padrão do Google Cloud)" ;;
        fa:16:3e:*) vm_sig "NIC $_i com MAC fa:16:3e:* (padrão do OpenStack Neutron)" ;;
        b8:27:eb:*|dc:a6:32:*|e4:5f:01:*|d8:3a:dd:*|2c:cf:67:*) phys_sig "NIC $_i com MAC da Raspberry Pi" ;;
      esac
      case $_drv in
        virtio_net|virtio-net) vm_sig "NIC $_i usa o driver virtio_net (paravirtualizado)" ;;
        ena) vm_sig "NIC $_i usa o driver ena (AWS Nitro)" ;;
        gve) vm_sig "NIC $_i usa o driver gve (Google gVNIC)" ;;
        hv_netvsc) vm_sig "NIC $_i usa o driver hv_netvsc (Hyper-V/Azure)" ;;
        vmxnet3) vm_sig "NIC $_i usa o driver vmxnet3 (VMware)" ;;
        xen-netfront|vif) vm_sig "NIC $_i usa o driver xen-netfront (Xen)" ;;
      esac
    else
      case $_i in
        docker*|br-*|veth*|cni*|flannel*|cali*|virbr*) ;;
        *) case $_mac in 02:42:*) ct_sig 1 "interface $_i com MAC 02:42:* (padrão histórico do Docker)" docker ;; esac ;;
      esac
    fi
  done
  if [ -r /proc/modules ]; then
    _gm=$(awk '{ print $1 }' /proc/modules | grep -E '^(virtio_|vmw_|vmxnet3|hv_|xen_|vboxguest)' | tr '\n' ' ')
    [ -n "$_gm" ] && vm_sig "módulos de convidado carregados: $_gm"
  fi
  _dtm=$(rdz /proc/device-tree/model)
  _dtc=''
  [ -r /proc/device-tree/compatible ] && _dtc=$(tr '\000' ' ' 2>/dev/null </proc/device-tree/compatible)
  case $_dtc in *linux,dummy-virt*) vm_sig "device-tree 'linux,dummy-virt' (máquina virtual QEMU/ARM)" qemu ;; esac
  if [ -n "$_dtm" ] && [ -z "$VM" ] && [ -z "$HV_FLAG" ]; then HW_PHYS=${HW_PHYS:-$_dtm}; phys_sig "device-tree: '$_dtm'"; fi
  CHASSIS=$(chassis_name "$D_CHT")
  case $D_CHT in 17|23|28|29) [ -z "$VM" ] && [ -z "$HV_FLAG" ] && phys_sig "chassi SMBIOS tipo $D_CHT ($CHASSIS)" ;; esac

  # --- Emulação de arquitetura (QEMU user-mode, Rosetta, box64) ---
  _cvend=$(printf '%s\n' "$CPUINFO" | awk '/^vendor_id/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
  case $K_MACH in
    aarch64|arm*|riscv*|ppc*|s390*|mips*)
      case $_cvend in GenuineIntel|AuthenticAMD|HygonGenuine) EMU="binários $K_MACH emulados em CPU x86 ($_cvend): QEMU user-mode" ;; esac ;;
    x86_64|i?86)
      case $CPUINFO in *"CPU implementer"*) EMU="binários x86 traduzidos em CPU ARM (Rosetta/QEMU/box64)" ;; esac ;;
  esac
  _bf=''
  for _b in /proc/sys/fs/binfmt_misc/*; do
    [ -e "$_b" ] || continue
    case ${_b##*/} in register|status) continue ;; esac
    _bf="$_bf ${_b##*/}"
  done
  [ -n "$EMU" ] && finding ATENCAO "Emulação de arquitetura: $EMU. Desempenho bem menor e instruções podem faltar."

  # --- Vereditos ---
  if [ "$CT_SCORE" -ge 5 ]; then CT=${CT_ENG:-indeterminado}; CT_CONF=alta
  elif [ "$CT_SCORE" -ge 3 ]; then CT=${CT_ENG:-indeterminado}; CT_CONF=média
  fi
  [ -n "$CT" ] && [ -n "$K8S" ] && [ "$CT" != kubernetes ] && CT="$CT (Kubernetes)"
  if [ -n "$VM" ] || [ -n "$HV_FLAG" ]; then
    VM_DESC=${VM:-hipervisor não identificado}
    [ -n "$VM_DETAIL" ] && VM_DESC="$VM_DETAIL [$VM_DESC]"
    [ -n "$CLOUD" ] && VM_DESC="$VM_DESC em $CLOUD"
  fi
  [ -n "$CT" ] && chain_add "container $CT${CT_ID:+ [$(printf '%.12s' "$CT_ID")]}"
  [ -n "$CHROOT" ] && chain_add "chroot"
  [ -n "$SANDBOX" ] && [ "$SANDBOX" != gVisor ] && chain_add "sandbox $SANDBOX"
  [ -n "$WSL" ] && chain_add "WSL$WSL"
  if [ "$SANDBOX" = gVisor ]; then chain_add "camadas abaixo do gVisor não observáveis"
  elif [ -n "$VM_DESC" ]; then chain_add "VM $VM_DESC"
  elif [ -n "$CLOUD" ]; then chain_add "$CLOUD sem hipervisor visível (instância bare metal?)"
  elif [ -n "$HW_PHYS" ]; then chain_add "bare metal: $HW_PHYS"
  else chain_add "hardware não identificado (sem DMI/device-tree legível)"
  fi
  if [ -n "$WSL" ]; then
    HOST_OS="Windows${WIN_VER:+ $WIN_VER} (o Linux roda numa VM leve do WSL$WSL)"; HOST_CONF=alta
  elif [ "$SANDBOX" = gVisor ]; then
    HOST_OS="não observável: o gVisor intercepta as syscalls e apresenta um kernel fictício"; HOST_CONF=n/a
  elif [ -n "$CT" ]; then
    HOST_OS="$KV_INFER (inferido da assinatura do kernel, que o container compartilha com o host)"; HOST_CONF=média
    [ -n "$VM_DESC" ] && HOST_OS="$HOST_OS; esse host é, por sua vez, uma VM ($VM_DESC)"
    case $KV_INFER in indeterminada*) HOST_CONF=baixa ;; esac
  elif [ -n "$VM_DESC" ]; then
    HOST_OS="$OS_PRETTY é o SO real desta VM; o SO do host físico (hipervisor) não é observável daqui"; HOST_CONF=alta
  else
    HOST_OS="$OS_PRETTY (sem container nem VM detectados: userland e kernel pertencem a esta máquina)"; HOST_CONF=alta
  fi
  if [ -n "$SDV_C" ] && [ "$SDV_C" != none ] && [ -z "$CT" ] && [ -z "$WSL" ]; then
    finding INFO "systemd-detect-virt -c responde '$SDV_C', mas as evidências agregadas não sustentam container (escore $CT_SCORE): provável marcador residual da imagem de origem."
  fi

  if [ -n "$CT" ]; then _ctd="$CT (confiança $CT_CONF; escore $CT_SCORE)"
  elif [ "$CT_SCORE" -gt 0 ]; then _ctd="não (escore $CT_SCORE < 3: só indícios fracos)"
  else _ctd="não detectado (escore $CT_SCORE)"
  fi
  kv cadeia "Cadeia de isolamento" "$ISO_CHAIN"
  kv so_real "SO real do host (inferência)" "$HOST_OS"
  kv confianca "Confiança da inferência" "$HOST_CONF"
  kv container "Container" "$_ctd"
  kvo container_id "ID do container" "$CT_ID"
  kvo k8s_ns "Namespace Kubernetes" "$K8S_NS"
  [ -n "$K8S" ] && kv k8s_pod "Pod (hostname)" "$HOST_N"
  kv virtualizacao "Virtualização" "${VM_DESC:-não detectada}"
  kvo nuvem "Provedor de nuvem (DMI)" "$CLOUD"
  kvo sandbox "Sandbox" "$SANDBOX"
  kvo emulacao "Emulação de arquitetura" "$EMU"
  kvo binfmt "binfmt_misc registrados" "${_bf# }"
  kvo sdv "systemd-detect-virt" "${SDV_C:+container=$SDV_C }${SDV_V:+vm=$SDV_V}"
  if [ "$NO_DMI" = 1 ]; then
    kv dmi "DMI/SMBIOS" "ausente (comum em ARM, microVMs e containers sem /sys)"
  else
    kv dmi "DMI: fabricante / produto" "$D_VEND / $D_PROD${D_PVER:+ ($D_PVER)}"
    kvo dmi_placa "DMI: placa" "${D_BVEND:+$D_BVEND / $D_BNAME}"
    kvo firmware "Firmware" "${D_BIOSV:+$D_BIOSV $D_BIOSVER${D_BIOSDATE:+ ($D_BIOSDATE)}}"
    kvo chassi "Chassi (SMBIOS)" "$CHASSIS"
  fi
  kvo devicetree "Device tree (modelo)" "$_dtm"
  if [ -d /sys/firmware/efi ]; then _boot=UEFI; else _boot="sem UEFI (BIOS legado ou boot direto do kernel)"; fi
  _sb=$(secure_boot)
  kv boot "Modo de boot" "$_boot${_sb:+; Secure Boot $_sb}"
  kvo lockdown "Kernel lockdown" "$(rd /sys/kernel/security/lockdown | sed -n 's/.*\[\([a-z]*\)\].*/\1/p')"
  if [ -e /dev/kvm ]; then
    _kvm="sim (/dev/kvm presente"
    if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then _kvm="$_kvm e acessível)"; else _kvm="$_kvm, sem acesso)"; fi
  else _kvm=não
  fi
  kv pode_vm "Pode hospedar VMs (KVM)" "$_kvm"
  blk evid_container "Evidências de container [peso]" "$CT_EV"
  blk evid_vm "Evidências de virtualização/hardware" "$VM_EV"
  endsec
}

# =============================================================================
# 4. Privilégios
# =============================================================================
CAPNAMES="chown dac_override dac_read_search fowner fsetid kill setgid setuid setpcap linux_immutable net_bind_service net_broadcast net_admin net_raw ipc_lock ipc_owner sys_module sys_rawio sys_chroot sys_ptrace sys_pacct sys_admin sys_boot sys_nice sys_resource sys_time sys_tty_config mknod lease audit_write audit_control setfcap mac_override mac_admin syslog wake_alarm block_suspend audit_read perfmon bpf checkpoint_restore"

cap_decode() {  # máscara hexadecimal de /proc/PID/status -> nomes (bits 0..40)
  _ch=$(lower "$1")
  case $_ch in ''|*[!0-9a-f]*) return 0 ;; esac
  while [ ${#_ch} -lt 16 ]; do _ch="0$_ch"; done
  while [ ${#_ch} -gt 16 ]; do _ch=${_ch#?}; done
  # duas metades de 32 bits: seguro até em shells com aritmética de 32 bits (mksh)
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

full_mask() {  # índice da última capability -> máscara cheia em 16 dígitos hex
  isnum "$1" || return 0
  [ "$1" -ge 32 ] || return 0
  printf '%08xffffffff' $(( (1 << ($1 - 31)) - 1 ))
}

cap_summary() {  # hex nomes máscara_cheia última
  _sl=$(lower "$1")
  case $_sl in
    ''|-) return 0 ;;
    0000000000000000) printf 'nenhuma' ;;
    "$3") printf 'TODAS (%s)' "$(( $4 + 1 ))" ;;
    *)
      _sn=$(printf '%s' "$2" | wc -w | tr -d ' ')
      if [ "$_sn" -gt 20 ]; then
        _smiss='' _sidx=0
        for _cn in $CAPNAMES; do
          [ "$_sidx" -le "$4" ] || break
          case " $2 " in *" cap_$_cn "*) ;; *) _smiss="$_smiss cap_$_cn" ;; esac
          _sidx=$(( _sidx + 1 ))
        done
        printf '%s de %s; ausentes:%s' "$_sn" "$(( $4 + 1 ))" "${_smiss:- nenhuma}"
      else
        printf '%s de %s: %s' "$_sn" "$(( $4 + 1 ))" "$2"
      fi ;;
  esac
}

power_add() { POWER="${POWER:+$POWER; }$1"; }

mnt_of() {  # caminho -> "ponto fstype opções,superopções" da montagem que o contém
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
  sec privilegios "Privilégios: o que este usuário pode fazer"
  PRIV_CLASS='' SUDO_LVL='' ROOT_EQ='' ROOTISH_SOCK='' POWER='' PRIVILEGED_CT=''
  if [ "$IS_ROOT" = 1 ]; then
    if [ "$USERNS" = 1 ]; then
      _hu=$(printf '%s' "$UIDMAP" | awk '$1 == 0 { print $2 }')
      PRIV_CLASS="root SÓ dentro do user namespace (uid 0 aqui = uid ${_hu:-?} no host)"
    elif [ -n "$CT" ] && [ "$OS_FAMILY" = bsd ]; then
      PRIV_CLASS="root da jail: uid 0, mas restrito pelo kernel (sem carregar módulos, sem mudar securelevel, sem ver fora da jail)"
    elif [ -n "$CT" ]; then
      PRIV_CLASS="root no container, sem user namespace (é o mesmo uid 0 do host)"
    else
      PRIV_CLASS="superusuário real (uid 0 no namespace inicial)"
    fi
  fi

  # --- sudo: -n nunca pede senha; a listagem pode deixar linha no log de auth ---
  _rules=''
  if [ "$IS_ROOT" = 1 ]; then _sudo="desnecessário (já é root)"
  elif ! have sudo; then _sudo="sudo não instalado"; SUDO_LVL=none
  elif [ "$WANT_SUDO" = 0 ]; then _sudo="não verificado (--no-sudo)"
  else
    _so=$(tmo sudo -n -l 2>&1)
    case $_so in
      *"may run the following"*)
        _rules=$(printf '%s\n' "$_so" | sed -n '/may run the following/,$p' | sed '1d' | sed 's/^[[:space:]]*//' | awk 'NF')
        case $_rules in
          *"NOPASSWD: ALL"*|*"NOPASSWD:ALL"*) _sudo="TOTAL, sem senha (NOPASSWD: ALL)"; SUDO_LVL=total_sem_senha ;;
          *") ALL"*) _sudo="TOTAL, com senha"; SUDO_LVL=total ;;
          *) _sudo="restrito a comandos específicos"; SUDO_LVL=restrito ;;
        esac ;;
      *"password is required"*) _sudo="exige senha até para listar as regras (a permissão em si é desconhecida)"; SUDO_LVL=senha ;;
      *"may not run sudo"*|*"not in the sudoers"*|*"not allowed"*) _sudo="sem permissão de sudo"; SUDO_LVL=none ;;
      *"no new privileges"*|*"effective uid is not 0"*) _sudo="inoperante neste processo (no_new_privs ou sudo sem setuid)"; SUDO_LVL=none ;;
      *) _sudo="indeterminado: $(printf '%s\n' "$_so" | head -n1)"; SUDO_LVL=indeterminado ;;
    esac
  fi
  kv sudo "sudo" "$_sudo"
  [ -n "$_rules" ] && blk sudo_regras "Regras de sudo (sudo -n -l)" "$_rules"
  if have doas && [ "$IS_ROOT" = 0 ]; then
    if [ -r /etc/doas.conf ]; then
      kvo doas "doas (regras)" "$(grep -v '^[[:space:]]*#' /etc/doas.conf 2>/dev/null | awk 'NF' | head -n5 | tr '\n' ';')"
    else
      kv doas "doas" "instalado (regras ilegíveis)"
    fi
  fi

  # --- Grupos com poder (vários são root disfarçado) ---
  for _g in $U_GROUPS; do
    case $_g in
      docker) power_add "docker: ≡ root no host (pode montar / num container)"; ROOT_EQ="${ROOT_EQ:+$ROOT_EQ, }docker" ;;
      lxd|incus-admin) power_add "$_g: ≡ root (containers privilegiados)"; ROOT_EQ="${ROOT_EQ:+$ROOT_EQ, }$_g" ;;
      disk) power_add "disk: leitura/escrita bruta de discos (≡ root)"; ROOT_EQ="${ROOT_EQ:+$ROOT_EQ, }disk" ;;
      microk8s) power_add "microk8s: administra o cluster local (≈ root)"; ROOT_EQ="${ROOT_EQ:+$ROOT_EQ, }microk8s" ;;
      libvirt|libvirt-qemu) power_add "$_g: controla VMs e seus discos" ;;
      sudo|admin) power_add "$_g: elegível a sudo" ;;
      wheel)
        if [ "$OS_FAMILY" = bsd ]; then power_add "wheel: pode usar su para virar root (BSD)"
        else power_add "wheel: elegível a sudo"; fi ;;
      operator) [ "$OS_FAMILY" = bsd ] && power_add "operator: leitura bruta dos discos no BSD (lê qualquer arquivo)" ;;
      shadow) power_add "shadow: lê hashes de senha" ;;
      adm|systemd-journal) power_add "$_g: lê logs do sistema" ;;
      root) power_add "root (gid 0): arquivos do grupo root" ;;
      kvm) power_add "kvm: usa /dev/kvm" ;;
      video|render) power_add "$_g: acesso à GPU (DRM)" ;;
    esac
  done
  kv grupos_poder "Grupos com poder especial" "${POWER:-nenhum}"
  if [ -n "$ROOT_EQ" ] && [ "$IS_ROOT" = 0 ]; then
    finding ALTO "Grupo(s) $ROOT_EQ: equivalência prática a root no host. Trate esta conta como root."
  fi

  # --- Capabilities, seccomp, no_new_privs ---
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
    [ "$USERNS" = 1 ] && _usn=" [valem só dentro do user namespace, não sobre o host]"
    kv cap_ef "Capabilities efetivas" "$(cap_summary "$_cef" "$_effn" "$_full" "$_last")$_usn"
    kv cap_bnd "Bounding set (teto possível)" "$(cap_summary "$_cbn" "$_bndn" "$_full" "$_last")"
    kvo cap_amb "Capabilities ambient" "$(cap_decode "$_cam")"
    HI_CAPS=''
    for _c in $_effn; do
      case $_c in
        cap_sys_admin|cap_sys_ptrace|cap_sys_module|cap_dac_read_search|cap_sys_rawio|cap_net_admin|\
        cap_bpf|cap_sys_boot|cap_mac_admin|cap_mac_override|cap_syslog|cap_perfmon) HI_CAPS="$HI_CAPS $_c" ;;
      esac
    done
    kvo cap_alto "Capabilities de alto impacto" "${HI_CAPS# }"
    if [ -n "$CT" ]; then
      if [ -n "$_full" ] && [ "$(lower "$_cbn")" = "$_full" ]; then
        PRIVILEGED_CT=1
        finding ALTO "Container com bounding set COMPLETO de capabilities (padrão de --privileged): isolamento fraco; escape para o host é plausível."
      else
        case " $_bndn " in *" cap_sys_admin "*)
          PRIVILEGED_CT=1
          finding ALTO "Container com CAP_SYS_ADMIN no bounding set: quase --privileged; o isolamento depende só de LSM/seccomp." ;;
        esac
      fi
    fi
    case $_sec in 0) _sect=desativado ;; 1) _sect=strict ;; 2) _sect="filtro ativo ($_secf filtro(s))" ;; *) _sect='' ;; esac
    kv seccomp "Seccomp" "$_sect"
    case $_nnp in 1) _nnpt="sim: setuid (sudo, su, ping) não eleva privilégio" ;; 0) _nnpt=não ;; *) _nnpt='' ;; esac
    kv no_new_privs "no_new_privs" "$_nnpt"
    if [ "$_nnp" = 1 ] && [ "$IS_ROOT" = 0 ]; then
      finding INFO "no_new_privs=1: sudo/su não funcionam a partir deste processo (setuid é ignorado)."
    fi
  fi

  # --- LSM: SELinux / AppArmor (só existem no Linux) ---
  [ "$OS_FAMILY" = linux ] && kvo lsm "LSMs ativos" "$(rd /sys/kernel/security/lsm)"
  _attr=$(rdz "$SELF/attr/current")
  [ -n "$_attr" ] || _attr=$(rdz "$SELF/attr/apparmor/current")
  kvo lsm_ctx "Contexto LSM do processo" "$_attr"
  if [ "$OS_FAMILY" != linux ]; then :
  elif [ -r /sys/fs/selinux/enforce ]; then
    case $(rd /sys/fs/selinux/enforce) in 1) _se=enforcing ;; 0) _se=permissive ;; *) _se='?' ;; esac
    kv selinux "SELinux" "$_se"
    [ "$_se" = enforcing ] && finding INFO "SELinux em enforcing: bind mounts em containers exigem rótulos (:z/:Z); portas fora do padrão exigem semanage."
  elif have getenforce; then
    kvo selinux "SELinux" "$(tmo getenforce 2>/dev/null)"
  fi
  _aa=''
  [ "$OS_FAMILY" = linux ] && _aa=$(rd /sys/module/apparmor/parameters/enabled)
  case $_aa in Y) kv apparmor "AppArmor" "habilitado" ;; N) kv apparmor "AppArmor" "desabilitado" ;; esac

  # --- Onde posso escrever e executar ---
  _wr='' _nw=''
  for _d in "$U_HOME" "$(pwd)" /tmp /var/tmp /dev/shm /usr/local/bin /opt /etc; do
    [ -n "$_d" ] && [ -d "$_d" ] || continue
    case " $_wr $_nw " in *" $_d "*) continue ;; esac
    if [ -w "$_d" ]; then _wr="$_wr $_d"; else _nw="$_nw $_d"; fi
  done
  kv gravaveis "Diretórios graváveis" "${_wr# }"
  kvo nao_gravaveis "Não graváveis" "${_nw# }"
  _ne=''
  for _d in /tmp /var/tmp /dev/shm "$U_HOME"; do
    [ -n "$_d" ] && [ -d "$_d" ] || continue
    _mo=$(mnt_of "$_d")
    case ",${_mo##* }," in *,noexec,*) _ne="$_ne $_d" ;; esac
  done
  kvo noexec "Montados com noexec" "${_ne# }"
  case " $_ne " in *" /tmp "*) finding ATENCAO "/tmp montado com noexec: instaladores e scripts que executam a partir de /tmp falham." ;; esac
  if [ -n "$U_HOME" ] && [ "$U_HOME" != / ]; then
    case " $_ne " in *" $U_HOME "*) finding ATENCAO "Seu home ($U_HOME) está numa montagem noexec: scripts e binários locais não executam." ;; esac
  fi
  _ro=$(mnt_of /)
  case ",${_ro##* }," in
    *,sealed,*) finding INFO "No macOS, / é o volume de sistema selado (SSV), somente-leitura por projeto; os dados graváveis ficam em /System/Volumes/Data." ;;
    *,ro,*) finding ATENCAO "Sistema de arquivos raiz montado somente-leitura." ;;
  esac
  if [ "$OS_FAMILY" != linux ]; then
    # shellcheck disable=SC3045  # -n não é POSIX, mas existe no sh do macOS (bash) e dos BSDs
    _ul=$(ulimit -n 2>/dev/null)
    kvo lim_nofile "Máx. arquivos abertos (ulimit -n)" "$_ul"
  fi
  if [ -r "$SELF/limits" ]; then
    kvo lim_nofile "Máx. arquivos abertos (soft/hard)" "$(awk '/^Max open files/ { print $4 " / " $5 }' "$SELF/limits")"
    kvo lim_nproc "Máx. processos (soft/hard)" "$(awk '/^Max processes/ { print $3 " / " $4 }' "$SELF/limits")"
  fi

  # --- Sockets de daemons: acesso de escrita a um daemon rootful = root ---
  _socks=''
  for _s in /run/docker.sock /var/run/docker.sock /run/podman/podman.sock /run/containerd/containerd.sock \
            /run/k3s/containerd/containerd.sock /var/run/crio/crio.sock \
            "/run/user/$U_UID/docker.sock" "/run/user/$U_UID/podman/podman.sock" \
            "${HOME:-/nonexistent}/.docker/run/docker.sock" "${HOME:-/nonexistent}/.colima/default/docker.sock" \
            "${HOME:-/nonexistent}/.orbstack/run/docker.sock" "${HOME:-/nonexistent}/.rd/docker.sock"; do
    [ -S "$_s" ] || continue
    case $_s in /var/run/*) [ -L /var/run ] && [ -S "/run/${_s#/var/run/}" ] && continue ;; esac
    if [ -r "$_s" ] && [ -w "$_s" ]; then _acc=acessível; else _acc="sem acesso"; fi
    case $_s in /run/user/*) _kind="rootless: poder = o seu usuário" ;; *) _kind="rootful: acesso ≡ root" ;; esac
    # macOS: o daemon roda numa VM Linux; o socket dá root NA VM e acesso às pastas
    # compartilhadas do Mac com as permissões do seu usuário — não root no Mac
    [ "$OS_FAMILY" = darwin ] && _kind="VM Linux (Docker Desktop/Colima/OrbStack): root dentro da VM; no Mac, só o seu usuário"
    _socks="$_socks$_s ($_acc; $_kind)$NL"
    if [ "$_acc" = acessível ] && [ "$OS_FAMILY" = linux ]; then case $_s in /run/user/*) ;; *) ROOTISH_SOCK=$_s ;; esac; fi
  done
  if [ -n "$_socks" ]; then blk sockets "Sockets de runtimes de container" "$_socks"; else kv sockets "Sockets de runtimes de container" "nenhum encontrado"; fi
  if [ -n "$ROOTISH_SOCK" ] && [ -n "$CT" ]; then
    finding ALTO "Socket $ROOTISH_SOCK acessível DENTRO do container: escape trivial para o host (ex.: docker run -v /:/host)."
  elif [ -n "$ROOTISH_SOCK" ] && [ "$IS_ROOT" = 0 ]; then
    # o acesso via grupo docker já foi reportado: mesmo mecanismo, não duplica
    case "$ROOTISH_SOCK:$ROOT_EQ" in
      *docker.sock:*docker*) ROOTISH_SOCK='' ;;
      *) finding ALTO "Socket $ROOTISH_SOCK gravável por você: quem fala com o daemon rootful controla o host como root." ;;
    esac
  fi
  if [ -r /var/run/secrets/kubernetes.io/serviceaccount/token ]; then
    kv k8s_token "Token de ServiceAccount" "legível (conteúdo não exibido)"
    finding INFO "Token de ServiceAccount do Kubernetes legível: este pod pode chamar a API do cluster com o RBAC dessa conta."
  fi
  if [ -r /etc/shadow ]; then _shd=sim; else _shd=não; fi
  [ "$OS_FAMILY" = linux ] && kv shadow "Lê /etc/shadow" "$_shd"
  if [ "$OS_FAMILY" = darwin ]; then
    have csrutil && kvo sip "SIP (System Integrity Protection)" "$(tmo csrutil status 2>/dev/null | sed -n 's/.*status: *//p' | sed 's/\.$//')"
    have spctl && kvo gatekeeper "Gatekeeper" "$(tmo spctl --status 2>/dev/null | head -n1)"
    have fdesetup && kvo filevault "FileVault" "$(tmo fdesetup status 2>/dev/null | head -n1)"
  elif [ "$OS_FAMILY" = bsd ]; then
    _sl=$(sc kern.securelevel)
    case $_sl in
      -1) kv securelevel "kern.securelevel" "-1 (inseguro: root pode tudo, inclusive alterar flags imutáveis)" ;;
      0) kv securelevel "kern.securelevel" "0 (modo inseguro do boot)" ;;
      1|2|3) kv securelevel "kern.securelevel" "$_sl (flags imutáveis e carga de módulos bloqueadas até para o root)" ;;
      *) kvo securelevel "kern.securelevel" "$_sl" ;;
    esac
  fi

  if [ "$IS_ROOT" = 0 ]; then
    PRIV_CLASS="usuário comum"
    case $SUDO_LVL in
      total_sem_senha) PRIV_CLASS="$PRIV_CLASS + sudo TOTAL sem senha (≡ root)" ;;
      total) PRIV_CLASS="$PRIV_CLASS + sudo total (com senha)" ;;
      restrito) PRIV_CLASS="$PRIV_CLASS + sudo restrito" ;;
      senha)
        case " $U_GROUPS " in
          *" sudo "*|*" wheel "*|*" admin "*) PRIV_CLASS="$PRIV_CLASS; provável sudo com senha (está em grupo de sudo)" ;;
          *) PRIV_CLASS="$PRIV_CLASS; sudo pede senha (permissão desconhecida)" ;;
        esac ;;
      none) PRIV_CLASS="$PRIV_CLASS, sem sudo" ;;
      '') [ "$WANT_SUDO" = 0 ] && PRIV_CLASS="$PRIV_CLASS; sudo não verificado (--no-sudo)" ;;
    esac
    [ -n "$ROOT_EQ" ] && PRIV_CLASS="$PRIV_CLASS; ≡ root via grupo $ROOT_EQ"
    [ -n "$ROOTISH_SOCK" ] && PRIV_CLASS="$PRIV_CLASS; ≡ root via $ROOTISH_SOCK"
  fi
  [ -n "$PRIVILEGED_CT" ] && PRIV_CLASS="$PRIV_CLASS; container privilegiado"
  kv classe "Classificação" "$PRIV_CLASS"
  endsec
}

# =============================================================================
# 5. Hardware: arquitetura, CPU, memória (efetiva sob cgroups), GPU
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

elf_arch() {  # binário ELF -> "arquitetura bits", lido do cabeçalho (independe do kernel)
  _eb=$(od -An -tu1 -N20 "$1" 2>/dev/null | tr -s ' \n' '  ')
  # shellcheck disable=SC2086  # divisão em palavras intencional: bytes do cabeçalho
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

x86_level_flags() {  # níveis psABI x86-64 a partir de /proc/cpuinfo
  if ! { hasf cx16 && hasf lahf_lm && hasf popcnt && hasf sse4_1 && hasf sse4_2 && hasf ssse3; }; then printf 'x86-64 (v1)'; return; fi
  if ! { hasf avx && hasf avx2 && hasf bmi1 && hasf bmi2 && hasf f16c && hasf fma && hasf abm && hasf movbe && hasf xsave; }; then printf 'x86-64-v2'; return; fi
  if hasf avx512f && hasf avx512bw && hasf avx512cd && hasf avx512dq && hasf avx512vl; then printf 'x86-64-v4'; else printf 'x86-64-v3'; fi
}

pci_vendor() {
  case $1 in
    0x10de) printf 'NVIDIA' ;; 0x1002) printf 'AMD' ;; 0x8086) printf 'Intel' ;; 0x1af4) printf 'virtio' ;;
    0x1234) printf 'QEMU (VGA emulada)' ;; 0x15ad) printf 'VMware' ;; 0x1414) printf 'Microsoft (Hyper-V)' ;;
    0x1d0f) printf 'Amazon' ;; 0x1ae0) printf 'Google' ;; 0x1da3) printf 'Habana (Intel Gaudi)' ;;
    0x102b) printf 'Matrox' ;; 0x1a03) printf 'ASPEED (BMC)' ;; *) printf '%s' "$1" ;;
  esac
}

cg_dir() {  # ponto raiz caminho -> diretório do cgroup do processo
  _cr=$2
  [ "$_cr" = / ] && _cr=''
  _crel=${3#"$_cr"}
  _cdd="$1$_crel"
  printf '%s' "${_cdd%/}"
}

cg_walk() {  # ponto raiz caminho arquivo -> menor limite numérico até a raiz montada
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

cg_cpu_walk() {  # ponto raiz caminho v1|v2 -> menor cota de CPU (em CPUs)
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

cg1_mount() {  # controlador v1 -> "ponto raiz"
  printf '%s\n' "$MOUNTINFO" | awk -v c="$1" '{ for (i = 7; i <= NF; i++) if ($i == "-") {
    if ($(i + 1) == "cgroup" && ("," $(i + 3) ",") ~ ("," c ",")) { print $5 " " $4; exit } break } }'
}
cg1_path() { printf '%s\n' "$CG_SELF" | awk -F: -v c="$1" '("," $2 ",") ~ ("," c ",") { print $3; exit }'; }

cg_collect() {
  CG_VER='' CG_MEM='' CG_CPU='' CG_PIDS='' CG_CPUSET=''
  [ "$OS_KERNEL" = Linux ] || return 0
  _m2=$(printf '%s\n' "$MOUNTINFO" | awk '{ for (i = 7; i <= NF; i++) if ($i == "-") { if ($(i + 1) == "cgroup2") { print $5 " " $4; exit } break } }')
  _h1=$(printf '%s\n' "$MOUNTINFO" | awk '{ for (i = 7; i <= NF; i++) if ($i == "-") { if ($(i + 1) == "cgroup") { print 1; exit } break } }')
  if [ -n "$_m2" ] && [ -n "$_h1" ]; then CG_VER="híbrido (v1 + v2)"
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
    # v1 "sem limite" = PAGE_COUNTER_MAX (~2^63): descarta valores >= 2^62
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
  sec hardware "Arquitetura, CPU, memória e aceleradores"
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
      # sob Rosetta, uname -m diz x86_64; hw.optional.arm64 revela o hardware Apple Silicon
      _hwa=$K_MACH
      [ "$(sc hw.optional.arm64)" = 1 ] && _hwa=arm64
      case $_hwa in arm64) PLAT=linux/arm64 ;; *) PLAT=linux/amd64 ;; esac
      PLAT="$PLAT (containers rodam numa VM Linux)"
      _uarch=$K_MACH ;;
    bsd)
      _ma=$(sc hw.machine_arch)
      [ -n "$_ma" ] || _ma=$(sc hw.machine)
      PLAT="$(lower "$OS_KERNEL")/${_ma:-$K_MACH} (containers Linux só numa VM bhyve/vmm ou via camada de compatibilidade)"
      _uarch=${_ma:-$K_MACH} ;;
    linux) ;;
    *) [ -n "$PLAT" ] && PLAT="$PLAT (containers Linux rodariam numa VM)" ;;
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
    [ -n "$_uarch" ] || _uarch="${_elf% *} (cabeçalho ELF do shell)"
  fi
  USERBITS=$_ubits
  _kma=$K_MACH
  [ "$OS_FAMILY" = darwin ] && [ "${_hwa:-$K_MACH}" != "$K_MACH" ] && _kma="${_hwa} (o uname -m deste processo diz $K_MACH: Rosetta 2)"
  kv arq_kernel "Arquitetura do kernel" "$_kma"
  kv arq_userland "Arquitetura do userland" "${_uarch:-?} (${_ubits:-?} bits)"
  kv plataforma "Plataforma de imagem (OCI)" "$PLAT"
  case "$K_MACH:$_ubits" in
    aarch64:32|x86_64:32) finding ATENCAO "Kernel $K_MACH com userland de 32 bits ($_uarch): binários e imagens devem casar com o userland, não com o kernel." ;;
  esac
  _e=$(printf '\001\000' | od -An -tx2 2>/dev/null | tr -d ' \n')
  case $_e in 0001) ENDIAN=little-endian ;; 0100) ENDIAN=big-endian ;; *) ENDIAN='' ;; esac
  kvo endianness "Ordem de bytes" "$ENDIAN"

  CPU_MODEL=$(lscpu_get 'Model name')
  [ -n "$CPU_MODEL" ] || CPU_MODEL=$(printf '%s\n' "$CPUINFO" | awk '/^(model name|Model|Hardware|cpu model|uarch)[ \t]*:/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
  _impl=$(printf '%s\n' "$CPUINFO" | awk '/^CPU implementer/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
  if [ -n "$_impl" ]; then
    _part=$(printf '%s\n' "$CPUINFO" | awk '/^CPU part/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
    _armd=$(arm_impl "$_impl")
    [ "$_impl" = 0x41 ] && _armd="$_armd $(arm_part "$_part")"
    [ -n "$CPU_MODEL" ] || CPU_MODEL=$_armd
    kv cpu_arm "Núcleo ARM (MIDR)" "$_armd (implementer $_impl, part $_part)"
  fi
  [ "$OS_FAMILY" = darwin ] && CPU_MODEL=$(sc machdep.cpu.brand_string)
  [ "$OS_FAMILY" = bsd ] && CPU_MODEL=$(sc hw.model)
  _vendor=$(lscpu_get 'Vendor ID')
  kv cpu_modelo "Modelo da CPU" "$CPU_MODEL${_vendor:+ ($_vendor)}"
  _online=$(getconf _NPROCESSORS_ONLN 2>/dev/null)
  _np=''
  have nproc && _np=$(nproc 2>/dev/null)
  [ "$OS_FAMILY" = darwin ] && { _np=$(sc hw.logicalcpu); _online=$(sc hw.activecpu); }
  if [ "$OS_FAMILY" = bsd ]; then _np=$(sc hw.ncpuonline); [ -n "$_np" ] || _np=$(sc hw.ncpu); _online=$_np; fi
  _logical=$(printf '%s\n' "$CPUINFO" | grep -c '^processor')
  NCPU=${_np:-${_online:-$_logical}}
  kv cpus "CPUs utilizáveis (afinidade)" "${NCPU:-?}${_online:+ de $_online online}"
  _sock=$(lscpu_get 'Socket(s)')
  kvo topologia "Topologia" "${_sock:+$_sock soquete(s) x $(lscpu_get 'Core(s) per socket') núcleo(s) x $(lscpu_get 'Thread(s) per core') thread(s)}"
  if [ "$OS_FAMILY" = darwin ]; then
    # Apple Silicon: níveis de desempenho (P) e eficiência (E) — importa para dimensionar workers
    _pp=$(sc hw.perflevel0.physicalcpu); _pe=$(sc hw.perflevel1.physicalcpu)
    _ph=$(sc hw.physicalcpu)
    if isnum "$_pp" && isnum "$_pe"; then kv topologia_apple "Núcleos físicos" "$_ph (${_pp} de desempenho + ${_pe} de eficiência)"
    else kvo topologia_apple "Núcleos físicos" "$_ph"; fi
  fi
  kvo numa "Nós NUMA" "$(lscpu_get 'NUMA node(s)')"
  kvo l3 "Cache L3" "$(lscpu_get 'L3 cache')"
  X86LVL=''
  if [ "$OS_FAMILY" != linux ]; then
    case $K_MACH in
      x86_64|amd64)
        case $CPU_FLAGS in *[a-z]*) X86LVL="$(x86_level_flags) (pelas flags da CPU)"; kv x86_nivel "Nível de microarquitetura" "$X86LVL" ;; esac ;;
    esac
  elif [ "$K_MACH" = x86_64 ]; then
    for _ld in /lib64/ld-linux-x86-64.so.2 /lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 /lib/ld-linux-x86-64.so.2; do
      [ -x "$_ld" ] || continue
      _lv=$("$_ld" --help 2>/dev/null </dev/null | sed -n 's/^[[:space:]]*\(x86-64-v[0-9]\) (supported.*/\1/p' | head -n1)
      if [ -n "$_lv" ]; then X86LVL="$_lv (glibc-hwcaps)"; break; fi
    done
    [ -n "$X86LVL" ] || X86LVL="$(x86_level_flags) (pelas flags da CPU)"
    kv x86_nivel "Nível de microarquitetura" "$X86LVL"
  fi
  _fl=''
  for _f in avx avx2 avx512f avx512_bf16 avx512_vnni amx_tile amx_bf16 aes sha_ni vmx svm asimd sve sve2 sha2 atomics; do
    hasf "$_f" && _fl="$_fl $_f"
  done
  kvo flags "Extensões relevantes" "${_fl# }"
  if hasf vmx || hasf svm; then
    if hasf vmx; then _vt=VT-x; else _vt=AMD-V; fi
    if [ -n "$HV_FLAG" ]; then _vt="$_vt exposta a esta VM (virtualização aninhada possível)"; fi
    kv virt_hw "Virtualização por hardware" "$_vt"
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
      if have swapinfo; then _swtxt=$(tmo swapinfo -k 2>/dev/null | awk 'NR > 1 { t += $2; u += $3 } END { if (t > 0) printf "%d KiB total, %d KiB em uso", t, u }')
      elif have swapctl; then _swtxt=$(tmo swapctl -s -k 2>/dev/null | head -n1)
      fi ;;
  esac
  kv ram "RAM (visão do kernel)" "$(hb "$_mt" 1024) total${_ma:+; $(hb "$_ma" 1024) disponível}"
  if [ "$OS_FAMILY" = linux ]; then
    if isnum "$_swt" && [ "$_swt" -gt 0 ]; then kv swap "Swap" "$(hb "$_swt" 1024) ($(hb "$_swf" 1024) livre)"; else kv swap "Swap" "nenhum"; fi
  else
    kvo swap "Swap" "$_swtxt"
  fi
  cg_collect
  kvo cgroup "cgroups" "$CG_VER"
  _cgm=''
  [ -n "$CG_MEM" ] && _cgm=$(hb "$CG_MEM")
  kvo cg_mem "Limite de memória (cgroup)" "$_cgm"
  kvo cg_cpu "Cota de CPU (cgroup)" "${CG_CPU:+$CG_CPU CPU}"
  kvo cg_cpuset "cpuset efetivo" "$CG_CPUSET"
  kvo cg_pids "Limite de processos (cgroup)" "$CG_PIDS"
  CPU_EFF_SUM="${NCPU:-?} CPU(s)${CPU_MODEL:+ — $CPU_MODEL}"
  if [ -n "$CG_CPU" ] && isnum "$NCPU" && num_lt "$CG_CPU" "$NCPU"; then
    CPU_EFF_SUM="$CPU_EFF_SUM; cota do cgroup: $CG_CPU CPU"
    finding ATENCAO "Cota de CPU do cgroup ($CG_CPU) menor que as CPUs visíveis ($NCPU): nproc e os.cpu_count() superestimam; dimensione threads/workers pela cota."
  fi
  MEM_EFF_SUM=$(hb "$_mt" 1024)
  if [ -n "$CG_MEM" ] && isnum "$_mt" && awk -v l="$CG_MEM" -v t="$_mt" 'BEGIN { exit !(l < t * 1024 * 0.95) }'; then
    MEM_EFF_SUM="$(hb "$CG_MEM") (limite do cgroup; o kernel mostra $(hb "$_mt" 1024))"
    finding ATENCAO "Limite de memória do cgroup ($(hb "$CG_MEM")) abaixo da RAM visível ($(hb "$_mt" 1024)): free/top mostram a RAM da máquina, mas o OOM killer age no limite do cgroup."
  fi

  # --- GPU e aceleradores ---
  GPU_SUM=''
  if have nvidia-smi; then
    _q=$(tmo nvidia-smi --query-gpu=index,name,driver_version,memory.total,compute_cap --format=csv,noheader 2>/dev/null)
    [ -n "$_q" ] || _q=$(tmo nvidia-smi --query-gpu=index,name,driver_version,memory.total --format=csv,noheader 2>/dev/null)
    _cuda=$(tmo nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version: *\([0-9.]*\).*/\1/p' | head -n1)
    if [ -n "$_q" ]; then
      blk gpus "GPUs NVIDIA (índice, nome, driver, memória, compute cap.)" "$_q"
      _gn=$(printf '%s\n' "$_q" | awk 'NF { n++ } END { print n + 0 }')
      _gname=$(printf '%s\n' "$_q" | head -n1 | cut -d, -f2 | sed 's/^ *//')
      GPU_SUM="${_gn}x $_gname${_cuda:+ (o driver suporta CUDA até $_cuda)}"
    else
      kv gpus "GPUs NVIDIA" "nvidia-smi presente, mas falhou (driver ausente ou sem acesso ao dispositivo)"
    fi
  fi
  if [ "$OS_FAMILY" = darwin ] && have system_profiler; then
    _spd=$(tmo system_profiler SPDisplaysDataType 2>/dev/null)
    _gch=$(printf '%s\n' "$_spd" | sed -n 's/^ *Chipset Model: *//p' | head -n1)
    _gco=$(printf '%s\n' "$_spd" | sed -n 's/^ *Total Number of Cores: *//p' | head -n1)
    _gme=$(printf '%s\n' "$_spd" | sed -n 's/^ *Metal[^:]*: *//p' | head -n1)
    if [ -n "$_gch" ]; then
      kv gpu_mac "GPU" "$_gch${_gco:+, $_gco núcleos}${_gme:+; Metal: $_gme}"
      GPU_SUM="$_gch${_gco:+ ($_gco núcleos)}"
      case $_gch in Apple*) GPU_SUM="$GPU_SUM; memória unificada; aceleração via Metal/MPS, sem CUDA" ;; esac
    fi
  fi
  kvo cuda_driver "Teto de CUDA do driver" "$_cuda"
  if [ -r /proc/driver/nvidia/version ]; then kvo nv_kernel "Driver NVIDIA (kernel)" "$(rd /proc/driver/nvidia/version)"; fi
  have nvcc && kvo cuda_toolkit "CUDA toolkit (nvcc)" "$(tmo nvcc --version 2>/dev/null | sed -n 's/.*release \([0-9.]*\).*/\1/p')"
  kvo nv_visible "NVIDIA_VISIBLE_DEVICES" "${NVIDIA_VISIBLE_DEVICES:-}"
  _devs=''
  for _d in /dev/nvidia[0-9]* /dev/kfd /dev/dri/renderD*; do [ -e "$_d" ] && _devs="$_devs ${_d#/dev/}"; done
  kvo dev_gpu "Dispositivos de GPU em /dev" "${_devs# }"
  _pci=''
  [ "$OS_FAMILY" = linux ] && for _p in /sys/bus/pci/devices/*; do
    [ -r "$_p/class" ] || continue
    _cls=$(rd "$_p/class")
    case $_cls in 0x0300*|0x0302*|0x0380*|0x1200*) ;; *) continue ;; esac
    _ven=$(rd "$_p/vendor"); _dev=$(rd "$_p/device")
    _pci="$_pci${_p##*/}  $(pci_vendor "$_ven") [${_ven#0x}:${_dev#0x}] classe ${_cls#0x}$NL"
  done
  if [ -n "$_pci" ]; then blk pci_gpu "PCI: vídeo, 3D e aceleradores" "$_pci"
  elif [ "$OS_FAMILY" = linux ] && [ -d /sys/bus/pci/devices ]; then kv pci_gpu "PCI: vídeo, 3D e aceleradores" "nenhum"
  fi
  [ -z "$GPU_SUM" ] && [ -n "$_pci" ] && GPU_SUM="dispositivo(s) PCI de vídeo/aceleração presentes (sem nvidia-smi)"
  endsec
}

# =============================================================================
# 6. Armazenamento
# =============================================================================
probe_storage() {
  sec armazenamento "Armazenamento e sistemas de arquivos"
  [ -n "$ROOT_FST" ] && kv raiz "Raiz (/)" "$ROOT_FST em $ROOT_SRC"
  ROOT_USE=''
  # df faz statfs em cada montagem: um NFS/CIFS/FUSE travado o prenderia para sempre
  _dfl=$(tmo df -kP / 2>/dev/null | awk 'NR == 2 { print $2, $3, $4, $5 }')
  if [ -n "$_dfl" ]; then
    read -r _dt _du _da _dp <<EOF
$_dfl
EOF
    ROOT_USE="$(hb "$_du" 1024) usados de $(hb "$_dt" 1024) ($_dp); $(hb "$_da" 1024) livres"
    # df calcula o % como usado/(usado+livre); a diferença para o total é reserva
    _drs=$(awk -v t="$_dt" -v u="$_du" -v a="$_da" 'BEGIN { r = t - u - a; if (t > 0 && r > t * 0.06) printf "%d", r }')
    if [ -n "$_drs" ]; then
      case $ROOT_FST in
        apfs) _drw="usados por outros volumes do mesmo contêiner APFS" ;;
        zfs|btrfs) _drw="usados por outros datasets/subvolumes do mesmo pool" ;;
        *) _drw="reservados pelo sistema de arquivos (indisponíveis a este usuário)" ;;
      esac
      ROOT_USE="$ROOT_USE; $(hb "$_drs" 1024) $_drw"
    fi
    kv raiz_uso "Uso de /" "$ROOT_USE"
    _pct=${_dp%\%}
    if isnum "$_pct" && [ "$_pct" -ge 90 ]; then finding ATENCAO "Disco raiz com $_dp de uso."; fi
  fi
  if [ "$OS_FAMILY" = linux ]; then
    _di=$(tmo df -iP / 2>/dev/null | awk 'NR == 2 { print $5 }')
  else
    # BSD/macOS: "df -i" acrescenta colunas; localiza "%iused" pelo cabeçalho
    _di=$(tmo df -i / 2>/dev/null | awk 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "%iused") c = i } NR == 2 && c { print $c }')
  fi
  kvo raiz_inodes "Inodes usados em /" "$_di"
  _dip=${_di%\%}
  if isnum "$_dip" && [ "$_dip" -ge 90 ]; then
    finding ATENCAO "Inodes de / em $_di: arquivos pequenos (camadas de imagem, caches) esgotam o disco antes do espaço."
  fi
  _shm=$(mnt_of /dev/shm)
  _shmk=$(printf '%s' "$_shm" | sed -n 's/.*size=\([0-9][0-9]*\)k.*/\1/p')
  if isnum "$_shmk"; then
    kv shm "/dev/shm" "$(hb "$_shmk" 1024)"
    if [ "$_shmk" -le 262144 ]; then
      finding ATENCAO "/dev/shm tem só $(hb "$_shmk" 1024): PyTorch DataLoader (num_workers>0), NCCL e afins precisam de mais (Docker: --shm-size=8g ou --ipc=host)."
    fi
  fi
  _dft=$(tmo df -kP 2>/dev/null | awk '
    function h(k,  u, i) { split("KiB MiB GiB TiB PiB", u, " "); i = 1; while (k >= 1024 && i < 5) { k /= 1024; i++ }
                           return sprintf((i == 1) ? "%d %s" : "%.1f %s", k, u[i]) }
    NR > 1 && $2 > 0 && $6 !~ /^\/(proc|sys|run|snap|etc)(\/|$)/ && ($6 !~ /^\/dev(\/|$)/ || $6 == "/dev/shm") &&
    $6 !~ /^\/System\/Volumes\/(VM|Preboot|Update|xarts|iSCPreboot|Hardware)$/ && $6 !~ /^\/Library\/Developer\/CoreSimulator/ {
      printf "%-26s %10s %10s %5s  %s\n", $6, h($2), h($3), $5, $1 }')
  blk df "Sistemas de arquivos (ponto, total, usado, uso, origem)" "$_dft"
  _bd=''
  if [ "$OS_FAMILY" = linux ] && have lsblk; then
    _bd=$(tmo lsblk -dno NAME,SIZE,ROTA,TYPE,MODEL 2>/dev/null | awk 'NF >= 4 && $1 !~ /^(loop|ram)/ {
      k = ($3 == "1") ? "HDD" : "SSD"
      if ($1 ~ /^(vd|xvd)/) k = "disco virtual (virtio/xen)"; else if ($1 ~ /^nvme/) k = "NVMe"
      else if ($1 ~ /^zram/) k = "zram (swap comprimida em RAM)"; else if ($1 ~ /^mmcblk/) k = "SD/eMMC"
      m = ""; for (i = 5; i <= NF; i++) m = m " " $i
      printf "%-10s %8s  %s%s\n", $1, $2, k, m }')
  elif [ "$OS_FAMILY" = darwin ] && have diskutil; then
    _bd=$(tmo diskutil info / 2>/dev/null | awk -F': *' '/^ *(Device Node|File System Personality|Disk Size|Solid State|Protocol|Device Location|APFS Container):/ { sub(/^ +/, "", $1); print $1 ": " $2 }')
  elif [ "$OS_FAMILY" = bsd ]; then
    _kd=$(sc kern.disks)
    [ -n "$_kd" ] || _kd=$(sc hw.disknames | tr ',' ' ' | sed 's/:[^ ]*//g')
    _bd=$(printf '%s\n' "$_kd" | tr ' ' '\n' | awk 'NF')
    if have zpool; then
      _zp=$(tmo zpool list -H -o name,size,alloc,free,health 2>/dev/null | awk -F "$TAB" 'NF { print "zpool " $1 ": " $2 " (usado " $3 ", livre " $4 ", " $5 ")" }')
      [ -n "$_zp" ] && _bd="$_bd$NL$_zp"
    fi
  elif [ -d /sys/block ]; then
    for _b in /sys/block/*; do
      [ -e "$_b" ] || continue
      _bn=${_b##*/}
      case $_bn in loop*|ram*) continue ;; esac
      _bs=$(rd "$_b/size")
      if [ "$(rd "$_b/queue/rotational")" = 1 ]; then _brt=HDD; else _brt=SSD; fi
      case $_bn in vd*|xvd*) _brt="disco virtual (virtio/xen)" ;; nvme*) _brt=NVMe ;; zram*) _brt=zram ;; mmcblk*) _brt=SD/eMMC ;; esac
      _bd="$_bd$_bn $(isnum "$_bs" && hb "$_bs" 512) $_brt $(rd "$_b/device/model")$NL"
    done
  fi
  blk blocos "Dispositivos de bloco" "$_bd"
  _mnts=$(printf '%s\n' "$MOUNTINFO" | awk '
    { mp = $5; o = $6; t = ""; s = ""
      for (i = 7; i <= NF; i++) if ($i == "-") { t = $(i + 1); s = $(i + 2); break }
      if (t ~ /^(proc|sysfs|cgroup|cgroup2|devpts|mqueue|securityfs|debugfs|tracefs|pstore|bpf|configfs|fusectl|hugetlbfs|autofs|binfmt_misc|efivarfs|nsfs|rpc_pipefs|selinuxfs|devtmpfs|devfs|fdescfs|procfs|linprocfs|linsysfs)$/) next
      if (mp ~ /^\/(proc|sys)(\/|$)/) next
      printf "%s  [%s]  %s  (%s)\n", mp, t, s, o }')
  blk montagens "Montagens relevantes (ponto [tipo] origem (opções))" "$_mnts"
  _netfs=$(printf '%s\n' "$MOUNTINFO" | awk '
    { t = ""; s = ""; for (i = 7; i <= NF; i++) if ($i == "-") { t = $(i + 1); s = $(i + 2); break }
      if (t ~ /^(nfs|nfs4|cifs|smb3|smbfs|ceph|glusterfs|9p|virtiofs|lustre|gpfs|beegfs)$/ || t ~ /^fuse\.(sshfs|s3fs|rclone|juicefs|gcsfuse|goofys|grpcfuse)/ || t ~ /^(smbfs|afpfs|webdav|macfuse|osxfuse|fusefs)/) print $5 " <- " s " [" t "]" }')
  blk fs_rede "Sistemas de arquivos de rede/compartilhados" "$_netfs"
  _swp=''
  [ "$OS_FAMILY" = linux ] && [ -r /proc/swaps ] && _swp=$(awk 'NR > 1 { print $1, $2, $3 " KiB" }' /proc/swaps)
  kvo swaps "Dispositivos de swap" "$_swp"
  endsec
}

# =============================================================================
# 7. Rede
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

bsd_ifaces() {  # ifconfig de BSD/macOS -> "nome [estado] mac=... -> endereços"
  ifconfig -a 2>/dev/null | awk '
    function flush() { if (n != "") print n " [" st "]" (mac != "" ? " mac=" mac : "") (a != "" ? " -> " a : "") }
    /^[a-zA-Z0-9]/ { flush(); n = $1; sub(/:$/, "", n); st = (index($0, "<UP") || index($0, ",UP")) ? "up" : "down"; mac = ""; a = "" }
    $1 == "ether" || $1 == "lladdr" || $1 == "address:" { mac = $2 }
    $1 == "status:" { st = $2 }
    $1 == "inet" || $1 == "inet6" { x = $2; sub(/%.*/, "", x); a = a (a != "" ? " " : "") x }
    END { flush() }'
}

proc_listen() {  # fallback sem ss/netstat: decodifica /proc/net/{tcp,tcp6,udp,udp6}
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

fetch_ip() {  # 4|6 -> IP público visto por serviços externos (só com --public-ip)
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
  sec rede "Rede"
  kv hostname "Hostname" "$HOST_N"
  _fq=''
  have hostname && _fq=$(tmo hostname -f 2>/dev/null)
  [ -n "$_fq" ] && [ "$_fq" != "$HOST_N" ] && kv fqdn "FQDN" "$_fq"
  _mid=$(rd /etc/machine-id)
  [ -n "$_mid" ] || _mid=$(rd /etc/hostid)
  [ -n "$_mid" ] && kv machine_id "machine-id (8 primeiros)" "$(printf '%.8s' "$_mid") (distingue instalações; clones de VM costumam repeti-lo)"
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
      else case $_i in veth*) _k=veth ;; tun*|tap*|wg*|tailscale*|zt*) _k=túnel ;; *) _k=virtual ;; esac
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
  blk interfaces "Interfaces" "$IFACES"
  if [ "$OS_KERNEL" = Linux ] && [ -z "$IP_OK" ] && ! have ifconfig; then
    _v4=''
    [ -r /proc/net/fib_trie ] && _v4=$(awk '/32 host/ { print f } { f = $2 }' /proc/net/fib_trie | sort -u | tr '\n' ' ')
    kvo ipv4_locais "IPv4 locais (fib_trie)" "$_v4"
    _v6=''
    [ -r /proc/net/if_inet6 ] && _v6=$(awk '{ a = ""; for (i = 1; i <= 32; i += 4) a = a (i > 1 ? ":" : "") substr($1, i, 4); printf "%s %s; ", $6, a }' /proc/net/if_inet6)
    kvo ipv6_locais "IPv6 locais (if_inet6)" "$_v6"
  fi

  DEF4='' DEF6='' EGRESS4='' EGRESS4_DEV='' EGRESS6='' _rt=''
  if [ -n "$IP_OK" ]; then
    DEF4=$(ip -4 route show default 2>/dev/null | head -n1)
    DEF6=$(ip -6 route show default 2>/dev/null | head -n1)
    # "ip route get" só consulta a tabela de rotas do kernel: nenhum pacote sai.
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
    # sem "ip route get": o IP de saída é o endereço local que cai na sub-rede
    # conectada da interface da rota padrão (aritmética inteira; awk POSIX não tem AND)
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
  kv rota_padrao "Rota padrão (IPv4)" "$DEF4"
  kvo rota_padrao6 "Rota padrão (IPv6)" "$DEF6"
  kv ip_saida "IP de origem da saída" "${EGRESS4:+$EGRESS4 via $EGRESS4_DEV}"
  kvo ip_saida6 "IP de origem da saída (IPv6)" "$EGRESS6"
  if [ -n "$_rt" ]; then blk rotas "Tabela de rotas" "$_rt"
  elif [ -n "$IP_OK" ] || { [ "$OS_FAMILY" = linux ] && [ -r /proc/net/route ]; }; then kv rotas "Tabela de rotas" "nenhuma rota (namespace de rede isolado?)"
  fi

  _ns='' _sd='' _opt=''
  if [ "$OS_FAMILY" = darwin ] && have scutil; then
    # no macOS, /etc/resolv.conf é só informativo: a configuração real é a do scutil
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
      127.0.0.53) _dn="$_dn 127.0.0.53 = stub do systemd-resolved;" ;;
      127.0.0.11) _dn="$_dn 127.0.0.11 = DNS embutido do Docker (rede definida pelo usuário);" ;;
      169.254.169.253) _dn="$_dn 169.254.169.253 = resolver da VPC da AWS;" ;;
      168.63.129.16) _dn="$_dn 168.63.129.16 = DNS do Azure;" ;;
      169.254.169.254) _dn="$_dn 169.254.169.254 = DNS de metadados (GCP/nuvem);" ;;
      10.96.0.10|10.43.0.10|10.152.183.10) _dn="$_dn $_x = kube-dns/CoreDNS típico;" ;;
      100.100.100.100) _dn="$_dn 100.100.100.100 = MagicDNS do Tailscale;" ;;
      10.255.255.254) _dn="$_dn 10.255.255.254 = túnel de DNS do WSL2;" ;;
      127.*) _dn="$_dn $_x = resolver local (dnsmasq/unbound/stub);" ;;
    esac
  done
  DNS_SUM=${_ns% }
  kv dns "Servidores DNS" "$DNS_SUM"
  kvo dns_nota "Leitura dos DNS" "${_dn# }"
  kvo dns_busca "Domínios de busca" "${_sd% }"
  kvo dns_opcoes "Opções do resolver" "${_opt% }"
  case " $_ns " in
    *" 127.0.0.53 "*)
      if have resolvectl; then
        kvo dns_upstream "Upstream (resolvectl)" "$(tmo resolvectl dns 2>/dev/null | awk -F': ' 'NF > 1 && $2 != "" { printf "%s: %s; ", $1, $2 }')"
      fi ;;
  esac
  _hf=$(awk '!/^[[:space:]]*(#|$)/ && $1 !~ /^(127\.|::1$|fe00::|ff0[0-9]::)/' /etc/hosts 2>/dev/null)
  if [ -n "$_hf" ]; then blk hosts "Entradas próprias em /etc/hosts" "$_hf"; else kv hosts "Entradas próprias em /etc/hosts" "nenhuma"; fi

  _ls='' _lsrc=''
  if [ "$OS_FAMILY" != linux ]; then
    if [ "$OS_KERNEL" = FreeBSD ] && have sockstat; then
      _ls=$(tmo sockstat -46l 2>/dev/null | awk 'NR > 1 && NF >= 6 { printf "%-5s %-30s %s\n", $5, $6, $2 }' | sort -u)
      _lsrc=sockstat
    elif have netstat; then
      # sintaxe BSD (macOS/OpenBSD/NetBSD); "-tuln" é do net-tools do Linux e aqui não vale
      _ls=$( { tmo netstat -an -p tcp; tmo netstat -an -p udp; } 2>/dev/null |
        awk '$1 ~ /^tcp/ && $NF == "LISTEN" { printf "%-5s %s\n", $1, $4 } $1 ~ /^udp/ && $5 == "*.*" { printf "%-5s %s\n", $1, $4 }' | sort -u)
      _lsrc="netstat BSD"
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
  if [ -n "$_ls" ]; then blk escuta "Portas em escuta${_lsrc:+ ($_lsrc)}" "$_ls"
  elif [ -n "$_lsrc" ]; then kv escuta "Portas em escuta ($_lsrc)" "nenhuma"
  else kv escuta "Portas em escuta" ""
  fi

  _fw=''
  if [ "$OS_FAMILY" != linux ]; then :
  elif have ufw; then _u=$(tmo ufw status 2>/dev/null | head -n1); _fw="${_fw}ufw: ${_u:-sem permissão (root)}; "; fi
  if [ "$OS_FAMILY" = linux ] && have firewall-cmd; then _u=$(tmo firewall-cmd --state 2>/dev/null); _fw="${_fw}firewalld: ${_u:-n/d}; "; fi
  if [ "$OS_FAMILY" = linux ] && have nft; then
    if [ "$IS_ROOT" = 1 ]; then _fw="${_fw}nftables: $(tmo nft list tables 2>/dev/null | awk 'NF { n++ } END { print n + 0 }') tabela(s); "
    else _fw="${_fw}nft presente (regras exigem root); "; fi
  fi
  if [ "$OS_FAMILY" = linux ] && have iptables; then _fw="${_fw}$(tmo iptables -V 2>/dev/null); "; fi
  case $OS_FAMILY in
    darwin)
      _alf=/usr/libexec/ApplicationFirewall/socketfilterfw
      [ -x "$_alf" ] && _fw="${_fw}firewall de aplicativos: $(tmo "$_alf" --getglobalstate 2>/dev/null | head -n1); "
      _fw="${_fw}pf: regras exigem root; " ;;
    bsd)
      if have kldstat; then
        tmo kldstat -q -m pf 2>/dev/null && _fw="${_fw}pf carregado; "
        tmo kldstat -q -m ipfw 2>/dev/null && _fw="${_fw}ipfw carregado; "
      fi
      [ "$OS_KERNEL" = OpenBSD ] && _fw="${_fw}pf (nativo do OpenBSD; regras exigem root); " ;;
  esac
  kvo firewall "Firewall" "${_fw%; }"
  if [ "$OS_FAMILY" != linux ]; then
    case $(sc net.inet.ip.forwarding) in
      1) kv ip_forward "Encaminhamento IPv4" "ativo" ;;
      0) kv ip_forward "Encaminhamento IPv4" "inativo" ;;
    esac
  fi
  _ipf=''
  [ "$OS_FAMILY" = linux ] && _ipf=$(rd /proc/sys/net/ipv4/ip_forward)
  case $_ipf in
    1) if [ -n "$CT" ]; then kv ip_forward "Encaminhamento IPv4" "ativo neste namespace de rede"
       else kv ip_forward "Encaminhamento IPv4" "ativo (típico de host Docker/k8s ou roteador)"; fi ;;
    0) kv ip_forward "Encaminhamento IPv4" "inativo" ;;
  esac
  PUB4='' PUB6=''
  if [ "$WANT_NET" = 1 ]; then
    PUB4=$(fetch_ip 4)
    PUB6=$(fetch_ip 6)
    PUB_SUM=${PUB4:-sem resposta (sem internet, bloqueio ou proxy que exige autenticação)}
    [ -n "$PUB6" ] && PUB_SUM="$PUB_SUM; IPv6 $PUB6"
    kv ip_publico "IP público de saída" "$PUB_SUM"
    if [ -n "$PUB4" ] && [ -n "$EGRESS4" ] && [ "$PUB4" != "$EGRESS4" ]; then
      kv nat "NAT/proxy na saída" "sim: IP local $EGRESS4, visto de fora como $PUB4"
    fi
  else
    PUB_SUM="não consultado (offline por padrão; use --public-ip)"
    kv ip_publico "IP público de saída" "$PUB_SUM"
  fi
  endsec
}

# =============================================================================
# 8. Runtimes de container e orquestração
# =============================================================================
probe_containers() {
  sec containers "Runtimes de container e orquestração"
  DOCKER_SUM=''
  if have docker; then
    _cv=$(tmo docker version --format '{{.Client.Version}}' 2>/dev/null | head -n1)
    [ -n "$_cv" ] || _cv=$(tmo docker --version 2>/dev/null)
    kv docker_cli "Docker CLI" "$_cv"
    _ctx=''
    if [ -n "${DOCKER_HOST:-}" ]; then _ctx="DOCKER_HOST=$DOCKER_HOST"; else _ctx=$(tmo docker context show 2>/dev/null); fi
    kvo docker_ctx "Contexto/endpoint" "$_ctx"
    _info=$(tmo docker info --format '{{.ServerVersion}}|{{.OperatingSystem}}|{{.OSType}}|{{.Architecture}}|{{.Driver}}|{{.DockerRootDir}}|{{.Containers}}|{{.ContainersRunning}}|{{.Images}}|{{.NCPU}}|{{.MemTotal}}' 2>/dev/null)
    _dsv=''
    if [ -n "$_info" ]; then
      IFS='|' read -r _dsv _dos _dost _darch _ddrv _droot _dct _dctr _dimg _dncpu _dmem <<EOF
$_info
EOF
    fi
    # com o daemon fora, "docker info --format" ainda imprime o template, só que vazio
    if [ -n "$_dsv" ]; then
      kv docker_server "Docker Engine (servidor)" "$_dsv"
      kv docker_os "SO visto pelo daemon" "$_dos ($_dost/$_darch)"
      kv docker_storage "Storage driver / raiz" "$_ddrv — $_droot"
      kv docker_objetos "Containers / imagens" "$_dctr rodando de $_dct; $_dimg imagens"
      kv docker_recursos "Recursos vistos pelo daemon" "$_dncpu CPUs, $(hb "$_dmem")"
      if [ "$OS_FAMILY" != linux ]; then
        kv docker_vm "Onde os containers rodam" "numa VM Linux ($_dos): CPUs e memória acima são os da VM, não os desta máquina"
      fi
      # shellcheck disable=SC2016  # template Go, não expansão do shell
      _ext=$(tmo docker info --format '{{.CgroupDriver}}|{{.CgroupVersion}}|{{range .SecurityOptions}}{{.}} {{end}}|{{range $k, $v := .Runtimes}}{{$k}} {{end}}|{{.DefaultRuntime}}' 2>/dev/null)
      DOCKER_ROOTLESS=''
      if [ -n "$_ext" ]; then
        IFS='|' read -r _dcgd _dcgv _dsec _drts _ddrt <<EOF
$_ext
EOF
        kv docker_cgroup "Cgroup driver / versão" "$_dcgd / v$_dcgv"
        kv docker_seguranca "Opções de segurança" "$_dsec"
        kv docker_runtimes "Runtimes" "$_drts(padrão: $_ddrt)"
        case $_dsec in *rootless*) DOCKER_ROOTLESS=1 ;; esac
        case $_drts in *nvidia*) kv docker_gpu "Runtime NVIDIA" "registrado no daemon" ;; esac
      fi
      DOCKER_SUM="Engine $_dsv ($_ddrv${DOCKER_ROOTLESS:+, rootless}); $_dctr/$_dct containers rodando; $_dimg imagens"
    else
      _err=$(tmo docker info 2>&1 >/dev/null | awk 'NF' | head -n1)
      case $_err in
        *ermission\ denied*) _why="sem permissão no socket (fora do grupo docker e sem sudo)" ;;
        *"Cannot connect"*|*"failed to connect"*|*"daemon running"*|*"daemon is running"*)
          case $_err in
            *"no such file"*) _why="daemon parado ou ausente (socket inexistente)" ;;
            *) _why="daemon parado ou inacessível" ;;
          esac ;;
        *Terminated*|*Killed*|'') _why="sem resposta em ${TMO}s (timeout)" ;;
        *) _why=$(printf '%s' "$_err" | cut -c1-120) ;;
      esac
      kv docker_server "Docker Engine (servidor)" "inacessível: $_why"
      DOCKER_SUM="CLI ${_cv:-?}; daemon inacessível ($_why)"
    fi
    _comp=$(tmo docker compose version --short 2>/dev/null)
    if [ -z "$_comp" ] && have docker-compose; then _comp="$(tmo docker-compose version --short 2>/dev/null) (v1 standalone, descontinuado)"; fi
    kvo compose "Docker Compose" "$_comp"
    kvo buildx "Buildx" "$(tmo docker buildx version 2>/dev/null | awk '{ print $2 }')"
  else
    if [ -n "$CT" ]; then
      kv docker_cli "Docker" "CLI ausente neste container (o runtime está no host)"
      DOCKER_SUM="CLI ausente aqui; este processo roda DENTRO de um container $CT"
    else
      kv docker_cli "Docker" "não instalado (CLI ausente)"
      DOCKER_SUM="não instalado"
    fi
  fi
  if have podman; then
    _pv=$(tmo podman version --format '{{.Client.Version}}' 2>/dev/null)
    [ -n "$_pv" ] || _pv=$(tmo podman --version 2>/dev/null)
    _pi=$(tmo podman info --format 'rootless={{.Host.Security.Rootless}} storage={{.Store.GraphDriverName}} cgroups={{.Host.CgroupsVersion}} runtime={{.Host.OCIRuntime.Name}}' 2>/dev/null)
    kv podman "Podman" "$_pv${_pi:+ — $_pi}"
    case $DOCKER_SUM in "não instalado") DOCKER_SUM="não instalado (Podman $_pv presente)" ;; esac
  fi
  _rt=''
  for _t in containerd nerdctl ctr crictl runc crun runsc kata-runtime kubectl kubelet k3s microk8s minikube kind helm lxc incus lxd apptainer singularity nvidia-ctk; do
    have "$_t" && _rt="$_rt $_t"
  done
  kvo outros "Outras ferramentas de container" "${_rt# }"
  if [ "$OS_FAMILY" = bsd ] && have jls; then
    _jl=$(tmo jls 2>/dev/null | awk 'NR > 1')
    _jn=$(printf '%s\n' "$_jl" | awk 'NF { n++ } END { print n + 0 }')
    kv jails "Jails visíveis (jls)" "$_jn"
    [ "$_jn" -gt 0 ] 2>/dev/null && blk jails_lista "Jails" "$_jl"
  fi
  have kubectl && kvo kubectl "kubectl (cliente)" "$(tmo kubectl version --client 2>/dev/null | head -n1)"
  kvo cgroup_versao "cgroups" "$CG_VER"
  # Pré-requisitos de containers rootless: decidem se dá para instalar sem root.
  if [ "$OS_KERNEL" = Linux ]; then
    _mun=$(rd /proc/sys/user/max_user_namespaces)
    _uuc=$(rd /proc/sys/kernel/unprivileged_userns_clone)
    _aar=$(rd /proc/sys/kernel/apparmor_restrict_unprivileged_userns)
    _sub=$(awk -F: -v u="$U_NAME" -v id="$U_UID" '$1 == u || $1 == id { print $2 "+" $3; exit }' /etc/subuid 2>/dev/null)
    if have newuidmap; then _nuid=sim; else _nuid=não; fi
    kv rootless "Pré-requisitos rootless" "max_user_namespaces=${_mun:-?}${_uuc:+, unprivileged_userns_clone=$_uuc}${_aar:+, apparmor_restrict_unprivileged_userns=$_aar}; subuid=${_sub:-nenhum}; newuidmap=$_nuid"
  fi
  endsec
}

# =============================================================================
# 9. Software e runtimes de linguagem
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
  sec software "Software, linguagens e ferramentas"
  _sw=''
  for _t in python3 python perl ruby node java go rustc gcc make cmake git curl wget jq ssh openssl nginx httpd apache2; do
    have "$_t" || continue
    _sw="$_sw$(printf '%-9s %s' "$_t" "$(sw_version "$_t" | cut -c1-90)")$NL"
  done
  blk ferramentas "Disponíveis no PATH" "$_sw"
  if have busybox; then kv busybox "BusyBox" "$(busybox 2>&1 </dev/null | awk 'NF { print; exit }')"; fi
  kvo shells "Shells (/etc/shells)" "$(grep -v '^[[:space:]]*#' /etc/shells 2>/dev/null | awk -F/ 'NF { print $NF }' | sort -u | tr '\n' ' ')"
  endsec
}

# =============================================================================
# 10. Tempo, carga e estado
# =============================================================================
probe_time() {
  sec tempo "Tempo, carga e estado"
  kv data_local "Data/hora local" "$(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)"
  kv data_utc "Data/hora UTC" "$(date -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
  _tz=${TZ:-}
  [ -z "$_tz" ] && _tz=$(rd /etc/timezone)
  if [ -z "$_tz" ] && [ -L /etc/localtime ] && have readlink; then _tz=$(readlink /etc/localtime | sed 's#.*/zoneinfo/##'); fi
  kv fuso "Fuso horário" "$_tz"
  _ntp=''
  [ "$OS_FAMILY" = linux ] && have timedatectl && _ntp=$(tmo timedatectl show -p NTPSynchronized --value 2>/dev/null)
  kvo ntp "Relógio sincronizado (NTP)" "$_ntp"
  [ "$_ntp" = no ] && finding ATENCAO "Relógio não sincronizado por NTP: TLS, Kerberos, logs e builds sofrem com desvio de tempo."
  _up='' _bt=''
  if [ "$OS_FAMILY" = linux ]; then
    _up=$(awk '{ print int($1) }' /proc/uptime 2>/dev/null)
    _bt=$(awk '/^btime/ { print $2 }' /proc/stat 2>/dev/null)
  else
    # kern.boottime: "{ sec = N, usec = M } data" (FreeBSD/macOS) ou só o número
    _kb=$(sc kern.boottime)
    _bt=$(printf '%s' "$_kb" | sed -n 's/^[^0-9]*sec = \([0-9][0-9]*\),.*/\1/p')
    isnum "$_bt" || { isnum "$_kb" && _bt=$_kb; }
    _now=$(date +%s 2>/dev/null)
    if isnum "$_bt" && isnum "$_now"; then _up=$(( _now - _bt )); fi
  fi
  if isnum "$_up"; then
    _upn=''
    [ -n "$CT" ] && _upn=" (compartilhado com o host: é o uptime do kernel dele)"
    kv uptime "Uptime" "$(fmt_dur "$_up")$_upn"
  fi
  if isnum "$_bt"; then
    _bd=$(date -d "@$_bt" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || date -r "$_bt" '+%Y-%m-%d %H:%M %Z' 2>/dev/null)
    kvo boot_em "Último boot" "$_bd"
  fi
  _la=''
  [ "$OS_FAMILY" = linux ] && _la=$(awk '{ print $1 " / " $2 " / " $3 }' /proc/loadavg 2>/dev/null)
  [ "$OS_FAMILY" != linux ] && _la=$(sc vm.loadavg | tr -d '{}' | awk 'NF >= 3 { print $1 " / " $2 " / " $3 }')
  kvo carga "Carga (1/5/15 min)" "${_la:+$_la com ${NCPU:-?} CPU(s)}"
  if [ "$OS_KERNEL" = Linux ]; then
    set -- /proc/[0-9]*
    kv processos "Processos visíveis" "$#${HIDEPID:+ (hidepid: só os seus)}"
  else
    kvo processos "Processos visíveis" "$(ps -A -o pid= 2>/dev/null | awk 'NF { n++ } END { if (n) print n }')"
  fi
  endsec
}

# =============================================================================
# Veredito e renderização
# =============================================================================
build_summary() {
  _saved=$BODY; _sj=$J_SEC1; BODY=''; J_SEC1=1
  sec resumo "VEREDITO: em que terreno você está"
  kv quem "Quem você é aqui" "$U_NAME (uid $U_UID) — $PRIV_CLASS"
  kv onde "Onde você está" "$HOST_N${EGRESS4:+ — IP de saída $EGRESS4${EGRESS4_DEV:+ ($EGRESS4_DEV)}}"
  [ -n "$SSH_CIP" ] && kv chegada "Como chegou" "SSH de $SSH_CIP para $SSH_SIP:$SSH_SPORT"
  kv userland "Userland (distro)" "$OS_PRETTY"
  kv kernel "Kernel" "$K_REL ($K_MACH) — origem: $KV_INFER"
  kv isolamento "Isolamento" "$ISO_CHAIN"
  kv so_real "SO real do host" "$HOST_OS [confiança: $HOST_CONF]"
  kv plataforma "Plataforma" "$PLAT${X86LVL:+, ${X86LVL%% *}}${USERBITS:+, userland $USERBITS bits}${ENDIAN:+, $ENDIAN}"
  kv cpu "CPU efetiva" "$CPU_EFF_SUM"
  kv ram "RAM efetiva" "$MEM_EFF_SUM"
  kvo gpu "GPU" "$GPU_SUM"
  kv disco "Disco /" "$ROOT_USE"
  kv docker "Docker" "$DOCKER_SUM"
  kv dns "DNS" "$DNS_SUM"
  kv ip_publico "IP público" "$PUB_SUM"
  endsec
  SUMMARY=$BODY; BODY=$_saved; J_SEC1=$_sj
}

findings_json() {
  printf '%s' "$FINDINGS" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' |
    awk -F "$TAB" 'BEGIN { printf "[" } NF >= 2 { printf "%s{\"nivel\": \"%s\", \"mensagem\": \"%s\"}", (n++ ? ", " : ""), $1, $2 } END { printf "]" }'
}

render() {
  if [ "$WANT_NET" = 1 ]; then NET_LABEL="consultada (--public-ip)"; else NET_LABEL="não consultada"; fi
  case $FORMAT in
    text)
      printf '%s\n' "${C_B}terreno.sh $VERSION${C_0} — reconhecimento somente-leitura"
      printf '%s\n' "${C_D}host $HOST_N | usuário $U_NAME | $GEN_TS | rede externa: $NET_LABEL${C_0}"
      printf '%s' "$SUMMARY"
      printf '\n%s\n' "${C_B}${C_C}== ACHADOS ==${C_0}"
      [ -n "$FINDINGS" ] || printf '  %s\n' "nenhum ponto de atenção detectado"
      findings_by_level ALTO | while IFS= read -r _m; do printf '  %s %s\n' "${C_R}${C_B}[ALTO]${C_0}" "$_m"; done
      findings_by_level ATENCAO | while IFS= read -r _m; do printf '  %s %s\n' "${C_Y}[ATENÇÃO]${C_0}" "$_m"; done
      findings_by_level INFO | while IFS= read -r _m; do printf '  %s %s\n' "${C_C}[INFO]${C_0}" "$_m"; done
      [ "$SUMMARY_ONLY" = 1 ] || printf '%s' "$BODY"
      printf '\n%s\n' "${C_D}n/d = não disponível (ferramenta ausente ou sem permissão). Afirmações sobre o host são inferências: confira as evidências.${C_0}"
      ;;
    md)
      printf '# Terreno: %s\n\n' "$HOST_N"
      # shellcheck disable=SC2016  # crases literais do Markdown
      printf '> `terreno.sh` %s · %s · usuário `%s` · rede externa: %s\n' "$VERSION" "$GEN_TS" "$U_NAME" "$NET_LABEL"
      printf '%s' "$SUMMARY"
      printf '\n## Achados\n\n'
      [ -n "$FINDINGS" ] || printf '%s\n' "Nenhum ponto de atenção detectado."
      findings_by_level ALTO | while IFS= read -r _m; do printf '%s\n' "- **ALTO** — $_m"; done
      findings_by_level ATENCAO | while IFS= read -r _m; do printf '%s\n' "- **ATENÇÃO** — $_m"; done
      findings_by_level INFO | while IFS= read -r _m; do printf '%s\n' "- **INFO** — $_m"; done
      [ "$SUMMARY_ONLY" = 1 ] || printf '%s' "$BODY"
      printf '\n---\n\n%s\n' "*n/d = não disponível (ferramenta ausente ou sem permissão). Afirmações sobre o host são inferências: confira as evidências.*"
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
  step "base";            init_base
  step "sessão";          probe_session
  step "sistema";         probe_os
  step "isolamento";      probe_isolation
  step "privilégios";     probe_priv
  step "hardware";        probe_hw
  step "armazenamento";   probe_storage
  step "rede";            probe_net
  step "containers";      probe_containers
  step "software";        probe_sw
  step "tempo";           probe_time
  case $OS_FAMILY in
    darwin) finding INFO "Coletor macOS escrito por especificação e testado só com saídas simuladas: confira os campos críticos." ;;
    bsd) finding INFO "Coletor $OS_KERNEL escrito por especificação e testado só com saídas simuladas: confira os campos críticos." ;;
    windows-posix) finding ATENCAO "Camada POSIX ($OS_KERNEL) sobre Windows: o que aparece aqui é uma tradução. Para medir o Windows, use terreno.ps1." ;;
    unix|outro) finding INFO "Não há coletor dedicado para $OS_KERNEL: relatório parcial." ;;
  esac
  build_summary
  step_end
  if [ -n "$OUTFILE" ]; then
    render >"$OUTFILE" || die "falha ao gravar $OUTFILE"
    printf 'terreno.sh: relatório (%s) gravado em %s\n' "$FORMAT" "$OUTFILE" >&2
  else
    render
  fi
}

main
