#!/bin/sh
# =============================================================================
# varredura.sh — Raio-X do "terreno": esta máquina está pronta para rodar, com
# segurança, serviços em contêineres Docker (modelo de IA + backend + frontend)?
#
# Sistemas: Linux e macOS.  No Windows: varredura.cmd (que chama varredura.ps1).
#
# SOMENTE LEITURA: não instala, não altera configuração, não baixa imagens e não
# cria contêineres — exceto com --testes, que roda contêineres descartáveis só
# com imagens que JÁ estão na máquina. Grava apenas um arquivo temporário
# (apagado ao final) e, se pedido, o relatório de --saida.
# Não precisa de root. Rode como o usuário que vai operar o Docker: é o acesso
# DELE que está sendo verificado.
#
# Uso:  sh varredura.sh [opções]
#   --saida ARQUIVO     grava também uma cópia do relatório (sem cores) em ARQUIVO
#   --testes            testes funcionais com imagens locais: um contêiner
#                       descartável e, se houver GPU NVIDIA, a GPU dentro dele
#   --imagem-gpu IMG    imagem local para o teste de GPU (implica --testes)
#   --rede              testa o acesso ao Docker Hub (faz uma conexão externa)
#   --sem-cor           saída sem cores
#
# Legenda: [OK] atende · [INFO] fato · [ATENÇÃO] depende do seu caso
#          [FALTA] ausente para o que foi detectado · [RISCO] problema de segurança
# Termina sempre com código 0: é um diagnóstico, não um teste de aprovação.
# =============================================================================
set -u
VERSAO_SCRIPT="1.0"

SAIDA="" TESTES=0 IMG_GPU="" REDE=0 COR=1
[ -t 1 ] || COR=0
while [ $# -gt 0 ]; do
  case "$1" in
    --saida)
      if [ $# -lt 2 ] || [ -z "$2" ]; then echo "--saida exige um nome de arquivo" >&2; exit 2; fi
      SAIDA=$2; shift 2 ;;
    --testes) TESTES=1; shift ;;
    --imagem-gpu)
      if [ $# -lt 2 ] || [ -z "$2" ]; then echo "--imagem-gpu exige o nome de uma imagem" >&2; exit 2; fi
      IMG_GPU=$2; TESTES=1; shift 2 ;;
    --rede) REDE=1; shift ;;
    --sem-cor) COR=0; shift ;;
    -h|--help) awk 'NR > 2 && /^# =+$/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) echo "Opção desconhecida: $1 (use --help)" >&2; exit 2 ;;
  esac
done
if [ -n "$SAIDA" ]; then
  COR=0
  # subshell: falha de redirecionamento num builtin especial (":") encerraria o script inteiro (POSIX)
  if ! ( : > "$SAIDA" ) 2>/dev/null; then echo "Não consigo gravar em $SAIDA (a pasta existe? há permissão?)" >&2; exit 2; fi
fi

if [ "$COR" = 1 ]; then
  ESC=$(printf '\033')
  C_OK="${ESC}[32m" C_AT="${ESC}[33m" C_FA="${ESC}[31m" C_RI="${ESC}[1;31m" C_DIM="${ESC}[2m" C_B="${ESC}[1m" C_0="${ESC}[0m"
else
  C_OK='' C_AT='' C_FA='' C_RI='' C_DIM='' C_B='' C_0=''
fi
TAB=$(printf '\t')

RES=$(mktemp "${TMPDIR:-/tmp}/varredura.XXXXXX") || exit 2
trap 'rm -f "$RES"' EXIT
trap 'exit 2' INT TERM

# ----------------------------------------------------------------------------- utilidades
# (variáveis internas dos utilitários começam com "_" para não sobrescrever as de quem chama)
tem() { command -v "$1" >/dev/null 2>&1; }
sec() { printf '\n%s▶ %s%s\n' "$C_B" "$1" "$C_0"; }
kv() {  # alinha pela quantidade de caracteres (o printf conta bytes; letras acentuadas têm 2)
  _kc=$(printf '%s' "$1" | LC_ALL=C tr -cd '\200-\277' | wc -c)
  _kf="  %-$((30 + _kc))s %s\n"
  # shellcheck disable=SC2059  # formato montado acima, só com a largura numérica
  printf "$_kf" "$1" "$2"
}
curto() { if [ "${#1}" -gt 160 ]; then printf '%s…' "$(printf '%s' "$1" | cut -c1-160)"; else printf '%s' "$1"; fi; }
# achado NÍVEL ÁREA "mensagem" ["o que fazer"] — imprime e guarda para o resumo final
achado() {
  _am=$(printf '%s' "$3" | tr '\t\n' '  '); _aa=$(printf '%s' "${4:-}" | tr '\t\n' '  ')
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$_am" "$_aa" >> "$RES"
  case $1 in
    OK) _at="${C_OK}[OK]${C_0}" ;; INFO) _at="[INFO]" ;; ATENCAO) _at="${C_AT}[ATENÇÃO]${C_0}" ;;
    FALTA) _at="${C_FA}[FALTA]${C_0}" ;; RISCO) _at="${C_RI}[RISCO]${C_0}" ;; *) _at="[$1]" ;;
  esac
  printf '  %s %s\n' "$_at" "$_am"
  if [ -n "$_aa" ]; then printf '      %s→ %s%s\n' "$C_DIM" "$_aa" "$C_0"; fi
  return 0
}
primeira() { printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | sed -n '1p' | cut -c1-200; }
gib()   { awk -v k="${1:-0}" 'BEGIN { printf "%.1f GiB", k / 1048576 }'; }      # entrada em KiB
gib_b() { awk -v b="${1:-0}" 'BEGIN { printf "%.1f GiB", b / 1073741824 }'; }   # entrada em bytes
mascarar() { printf '%s' "$1" | sed 's#//[^/@]*@#//***@#g'; }                     # oculta usuário:senha em URLs
contar() { grep -c . 2>/dev/null | tr -d ' '; }
norm_arch() {
  case "$1" in x86_64|amd64) echo amd64 ;; aarch64|arm64) echo arm64 ;; armv7l|armhf) echo arm/v7 ;; *) echo "$1" ;; esac
}
ver_ge() {  # ver_ge A B → sucesso se A >= B (compara componente a componente)
  awk -v a="$1" -v b="$2" 'BEGIN { na = split(a, x, "."); nb = split(b, y, "."); n = (na > nb ? na : nb)
    for (i = 1; i <= n; i++) { xi = (i <= na ? x[i] + 0 : 0); yi = (i <= nb ? y[i] + 0 : 0)
      if (xi > yi) exit 0; if (xi < yi) exit 1 } exit 0 }'
}
DISCOS_VISTOS=" "
# disco CAMINHO RÓTULO — espaço livre no sistema de arquivos que contém CAMINHO
disco() {
  [ -e "$1" ] || return 0
  _dl=$(df -Pk "$1" 2>/dev/null | awk 'NR == 2')
  [ -n "$_dl" ] || return 0
  _dm=$(printf '%s\n' "$_dl" | awk '{ m = $6; for (i = 7; i <= NF; i++) m = m " " $i; print m }')
  _dkey=$(printf '%s\n' "$_dl" | awk '{ print $1 "|" $2 }')     # dispositivo + tamanho: pega bind mounts do mesmo disco
  case $DISCOS_VISTOS in *" $_dkey "*) kv "$2" "mesmo sistema de arquivos já listado acima — $1"; return 0 ;; esac
  DISCOS_VISTOS="$DISCOS_VISTOS$_dkey "
  _dt=""
  if [ "$SO" = Linux ] && tem findmnt; then _dt=$(findmnt -no FSTYPE -T "$1" 2>/dev/null | head -n 1); fi
  kv "$2" "$(printf '%s\n' "$_dl" | awk '{ printf "%.1f GiB livres de %.1f GiB (%s usado)", $4 / 1048576, $2 / 1048576, $5 }')${_dt:+ · $_dt} — $1"
  _dk=$(printf '%s\n' "$_dl" | awk '{ print $4 }')
  if [ "${_dk:-0}" -lt 20971520 ]; then
    achado ATENCAO disco "menos de 20 GiB livres em $_dm ($2)" "imagens com modelos de IA costumam ocupar vários GB cada; confira antes de instalar"
  fi
}
porta_sensivel() {  # serviços que não deveriam ficar expostos à rede sem necessidade
  case $1 in
    5432) echo PostgreSQL ;; 3306) echo MySQL/MariaDB ;; 6379) echo Redis ;; 27017) echo MongoDB ;;
    9200) echo Elasticsearch/OpenSearch ;; 11434) echo "Ollama (API sem autenticação)" ;; 6333|6334) echo Qdrant ;;
    19530) echo Milvus ;; 2375) echo "API do Docker" ;; 8888) echo Jupyter ;; *) return 1 ;;
  esac
}
# Portas TCP em escuta: uma linha "ENDEREÇO PORTA" por socket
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

# Rotas IPv4 do host fora das pontes do Docker: "DESTINO/PREFIXO INTERFACE" (ip, ou /proc/net/route)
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
E_VER="" E_OS="" E_ROOT="" E_RUNTIMES="" E_SEC="" E_KERNEL="" DAEMON_JSON="" API_EVID="" PORTAS="" DPORTAS=""
HUMANOS=0 MEMBROS_DOCKER=""

# ----------------------------------------------------------------------------- 0
cabecalho() {
  printf '%sVarredura do ambiente para contêineres — v%s%s\n' "$C_B" "$VERSAO_SCRIPT" "$C_0"
  kv "Data" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  kv "Máquina (hostname)" "$(uname -n)"
  kv "Usuário" "$USUARIO (uid $UID_ATUAL)"
  if [ "$UID_ATUAL" -eq 0 ]; then
    achado INFO geral "executando como root: o acesso ao Docker verificado é o do root, não o do usuário que vai operar"
  fi
  if [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then
    achado ATENCAO geral "a varredura está rodando DENTRO de um contêiner: os dados descrevem o contêiner, não a máquina" "rode diretamente na máquina (host)"
  fi
}

# ----------------------------------------------------------------------------- 1
so_sec() {
  sec "Sistema operacional"
  case $SO in
    Linux)
      os_pretty=""
      [ -r /etc/os-release ] && os_pretty=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | tr -d '"')
      kv "Distribuição" "${os_pretty:-desconhecida}"
      kv "Kernel" "$(uname -r)"
      kv "Arquitetura" "$ARCH → imagens linux/$(norm_arch "$ARCH")"
      if [ -d /run/systemd/system ]; then INIT=systemd; else INIT=$(cat /proc/1/comm 2>/dev/null); fi
      kv "Sistema de init" "${INIT:-?}"
      if tem systemd-detect-virt; then
        virt=$(systemd-detect-virt 2>/dev/null)
        [ "$virt" = none ] && virt="física (nenhuma virtualização detectada)"
        cont=$(systemd-detect-virt --container 2>/dev/null)
        if [ -n "$cont" ] && [ "$cont" != none ] && [ ! -f /.dockerenv ] && [ ! -f /run/.containerenv ]; then
          achado ATENCAO so "o systemd detecta um ambiente de contêiner ($cont): os dados podem descrever o contêiner, não a máquina" "rode diretamente na máquina (host)"
        fi
      elif grep -qw hypervisor /proc/cpuinfo 2>/dev/null; then virt="vm (hipervisor detectado)"
      else virt="provavelmente física"; fi
      kv "Tipo de máquina" "${virt:-?}"
      if grep -qi microsoft /proc/version 2>/dev/null; then
        EH_WSL=1
        achado INFO so "Linux rodando no WSL (Windows): GPU, memória e disco vêm do Windows — rode também o varredura.cmd no Windows"
      fi
      pm=""; for p in apt-get dnf yum zypper pacman apk; do if tem "$p"; then pm=$p; break; fi; done
      kv "Gerenciador de pacotes" "${pm:-?}"
      ;;
    Darwin)
      kv "Sistema" "$(sw_vers -productName 2>/dev/null) $(sw_vers -productVersion 2>/dev/null) (build $(sw_vers -buildVersion 2>/dev/null))"
      kv "Kernel" "$(uname -r)"
      kv "Arquitetura" "$ARCH → imagens linux/$(norm_arch "$ARCH")"
      [ "$ROSETTA" = 1 ] && achado INFO so "este terminal roda sob Rosetta (x86_64 emulado); a máquina é Apple Silicon"
      if [ "$ARCH" = arm64 ]; then
        if [ -e /Library/Apple/usr/share/rosetta/rosetta ] || /usr/bin/pgrep -q oahd 2>/dev/null; then
          achado INFO so "Rosetta 2 instalado: o Docker Desktop consegue emular imagens amd64 (mais lento; algumas falham)"
        else
          achado ATENCAO so "Rosetta 2 não instalado: imagens só amd64 rodarão em emulação lenta (QEMU) ou falharão" "softwareupdate --install-rosetta --agree-to-license"
        fi
      fi
      ;;
    *)
      achado ATENCAO so "sistema '$SO' não reconhecido por este script" "no Windows use o varredura.cmd"
      ;;
  esac
}

# ----------------------------------------------------------------------------- 2
hw_sec() {
  sec "CPU, memória e disco"
  if [ "$SO" = Linux ]; then
    modelo=$(awk -F: '/^model name/ { sub(/^[ \t]+/, "", $2); print $2; exit }' /proc/cpuinfo 2>/dev/null)
    if [ -z "$modelo" ] && tem lscpu; then modelo=$(lscpu 2>/dev/null | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1); fi
    kv "CPU" "${modelo:-?}"
    kv "Threads (lógicos)" "$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null)"
    FLAGS=" $(awk -F: '/^(flags|Features)[ \t]*:/ { print $2; exit }' /proc/cpuinfo 2>/dev/null) "
    tf() { case "$FLAGS" in *" $1 "*) return 0 ;; esac; return 1; }
    case $ARCH in
      x86_64|amd64)
        lst=""; for f in sse4_2 avx avx2 fma f16c avx512f avx512bw avx512vl avx512_vnni avx512_bf16 amx_tile; do tf "$f" && lst="$lst $f"; done
        kv "Instruções úteis para IA" "${lst:- nenhuma das verificadas}"
        nivel=1
        tf cx16 && tf lahf_lm && tf popcnt && tf sse4_1 && tf sse4_2 && tf ssse3 && nivel=2
        [ $nivel = 2 ] && tf avx && tf avx2 && tf bmi1 && tf bmi2 && tf f16c && tf fma && tf abm && tf movbe && tf xsave && nivel=3
        [ $nivel = 3 ] && tf avx512f && tf avx512bw && tf avx512cd && tf avx512dq && tf avx512vl && nivel=4
        kv "Nível de microarquitetura" "x86-64-v$nivel"
        if ! tf avx2; then
          achado ATENCAO cpu "CPU sem AVX2" "binários de IA compilados com AVX2 abortam com 'Illegal instruction'; confira as exigências das imagens que você usa"
        fi
        if tf vmx || tf svm; then kv "Virtualização de hardware" "exposta (VT-x/AMD-V)"; else kv "Virtualização de hardware" "não exposta a este sistema"; fi
        ;;
      aarch64|arm64)
        lst=""; for f in asimd sve sve2 i8mm bf16; do tf "$f" && lst="$lst $f"; done
        kv "Instruções úteis para IA" "${lst:- nenhuma das verificadas}"
        ;;
    esac
    [ -e /dev/kvm ] && kv "/dev/kvm" "presente (KVM disponível)"
    mt=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo); ma=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
    st=$(awk '/^SwapTotal:/ { print $2 }' /proc/meminfo); sf=$(awk '/^SwapFree:/ { print $2 }' /proc/meminfo)
    kv "RAM" "$(gib "$mt") total · $(gib "$ma") disponível agora"
    kv "Swap" "$(gib "$st") total · $(gib "$sf") livre"
    shm=$(df -Pk /dev/shm 2>/dev/null | awk 'NR == 2 { print $2 }')
    [ -n "$shm" ] && kv "/dev/shm do host" "$(gib "$shm")"
    # shellcheck disable=SC3045  # ulimit -n existe em dash, bash, busybox e zsh
    kv "Arquivos abertos (ulimit -n)" "$(ulimit -n 2>/dev/null || echo '?')"
  elif [ "$SO" = Darwin ]; then
    kv "CPU" "$(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
    kv "Núcleos" "$(sysctl -n hw.physicalcpu 2>/dev/null) físicos · $(sysctl -n hw.ncpu 2>/dev/null) lógicos"
    kv "RAM" "$(gib_b "$(sysctl -n hw.memsize 2>/dev/null)")"
    kv "Swap" "$(sysctl -n vm.swapusage 2>/dev/null)"
    if [ "$ARCH" = x86_64 ]; then
      feats=$(sysctl -n machdep.cpu.features machdep.cpu.leaf7_features 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr '\n' ' ')
      case " $feats " in *" avx2 "*) kv "AVX2" "sim" ;; *) achado ATENCAO cpu "CPU sem AVX2" "binários de IA compilados com AVX2 não executam nesta CPU" ;; esac
    fi
    [ "$(sysctl -n kern.hv_support 2>/dev/null)" = 1 ] && kv "Virtualização (Hypervisor.framework)" "suportada"
  fi
  disco / "Disco (raiz)"
  if [ -n "${HOME:-}" ] && [ "$HOME" != / ]; then disco "$HOME" "Disco (home)"; fi
}

# ----------------------------------------------------------------------------- 3
dica_instalar() {
  if [ "$SO" = Darwin ]; then
    printf '%s' "Docker Desktop: https://docs.docker.com/desktop/setup/install/mac-install/ (uso comercial em empresas grandes exige assinatura)"
  else
    printf '%s' "Docker Engine: https://docs.docker.com/engine/install/ (gratuito; prefira o repositório oficial)"
  fi
}

diagnostico_daemon() {
  _sock=${DOCKER_HOST:-unix:///var/run/docker.sock}; _ctx=$(docker context show 2>/dev/null)
  case $1 in
    *"permission denied"*)
      achado FALTA docker "o usuário $USUARIO não tem permissão no socket do Docker ($_sock)" \
        "para inspecionar agora: rode com sudo. Para uso contínuo: grupo docker (equivale a root) ou modo rootless" ;;
    *connect*|*"daemon running"*|*"no such file"*|*refused*)
      _sp=${_sock#unix://}
      if [ -n "${DOCKER_HOST:-}" ] && [ "$_sp" != "$_sock" ] && [ ! -S "$_sp" ]; then
        achado FALTA docker "DOCKER_HOST aponta para $_sp, que não existe" "corrija ou remova: unset DOCKER_HOST"
      elif [ -n "$_ctx" ] && [ "$_ctx" != default ] && [ "$_ctx" != desktop-linux ] && [ -z "${DOCKER_HOST:-}" ]; then
        achado FALTA docker "o contexto Docker ativo é '$_ctx' e o daemon dele não responde" "docker context use default"
      elif [ "$SO" = Darwin ]; then
        achado FALTA docker "o Docker Desktop (ou outro engine) não está em execução" "abra o Docker Desktop e rode a varredura de novo"
      else
        achado FALTA docker "o serviço do Docker não está em execução" "sudo systemctl start docker   (no boot: sudo systemctl enable docker)"
      fi ;;
    *)
      achado FALTA docker "erro ao contatar o daemon: $(primeira "$1")" "teste manualmente: docker info" ;;
  esac
}

ler_daemon_json() {
  _rl="${XDG_CONFIG_HOME:-$HOME/.config}/docker/daemon.json"   # rootless lê daqui; rootful, de /etc
  for _f in "$_rl" /etc/docker/daemon.json "$HOME/.docker/daemon.json"; do
    if [ "$ROOTLESS" = 1 ]; then [ "$_f" = "$_rl" ] || continue; elif [ "$_f" = "$_rl" ]; then continue; fi
    [ -r "$_f" ] || continue
    DAEMON_JSON=$_f
    kv "daemon.json" "$_f"
    kv "  chaves configuradas" "$(grep -o '"[A-Za-z0-9_-]*"[[:space:]]*:' "$_f" 2>/dev/null | tr -d '": ' | sort -u | tr '\n' ' ')"
    return 0
  done
  kv "daemon.json" "nenhum encontrado/legível (configuração padrão)"
}

docker_sec() {
  sec "Docker e outros runtimes de contêiner"
  if ! tem docker; then
    achado FALTA docker "Docker CLI não encontrado" "$(dica_instalar)"
  else
    p=$(command -v docker)
    kv "Docker CLI" "$p — $(docker --version 2>/dev/null)"
    case $p in /snap/*) achado ATENCAO docker "Docker instalado via snap (empacotado pela Canonical, não pela Docker): o confinamento pode impedir bind mounts fora do home" "prefira o Docker Engine do repositório oficial (docs.docker.com/engine/install)" ;; esac
    [ -n "${DOCKER_HOST:-}" ] && kv "DOCKER_HOST" "$(mascarar "$DOCKER_HOST")"
    ctx=$(docker context show 2>/dev/null) && kv "Contexto ativo" "$ctx"
    out=$(docker version --format '{{.Server.Version}}' 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$out" ]; then ENGINE=1; else diagnostico_daemon "$out"; fi
  fi
  if [ "$SO" = Darwin ] && [ -d /Applications/Docker.app ]; then
    ddv=$(defaults read /Applications/Docker.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null)
    kv "Docker Desktop (app)" "instalado${ddv:+ — versão $ddv}"
    raw="$HOME/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
    if [ -f "$raw" ]; then kv "Disco virtual do Docker Desktop" "$(gib "$(du -sk "$raw" 2>/dev/null | awk '{ print $1 }')") em uso — $raw"; fi
  fi

  if [ "$ENGINE" = 1 ]; then
    # shellcheck disable=SC2016  # template Go: os $ são do Docker, não do shell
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
    kv "Engine" "$E_VER · $E_OS · $(g OSType)/$(g Architecture)"
    if ! ver_ge "${E_VER%%[-+]*}" 25.0; then
      achado ATENCAO docker "Docker Engine $E_VER é antigo (anterior à 25.0, de jan/2024) e está fora do suporte do projeto Docker" "se for o pacote da distribuição (docker.io), considere o Docker Engine do repositório oficial"
    fi
    case $E_OS in *"Docker Desktop"*)
      IS_DESKTOP=1
      kv "Kernel da VM do engine" "${E_KERNEL:-?}"
      achado INFO docker "Docker Desktop: os contêineres rodam numa VM — CPU, RAM e disco do engine são os da VM"
      achado INFO docker "licença do Docker Desktop: grátis para uso pessoal, educação, open source e empresas com menos de 250 funcionários E menos de US\$ 10 mi de receita anual; fora disso exige assinatura paga" ;;
    esac
    kv "Recursos vistos pelo engine" "$(g NCPU) CPUs · $(gib_b "$(g MemTotal)") de RAM"
    ds=$(docker info --format '{{range .DriverStatus}}{{index . 0}}={{index . 1}};{{end}}' 2>/dev/null)
    case $ds in *io.containerd.snapshotter*) store=containerd ;; *) store="clássico (graphdriver)" ;; esac
    kv "Armazenamento" "$(g Driver) · image store $store · $E_ROOT"
    if [ "$IS_DESKTOP" = 0 ]; then
      disco "$E_ROOT" "Disco (dados do Docker)"
      if [ "$store" = containerd ] && [ "$ROOTLESS" = 0 ]; then disco /var/lib/containerd "Disco (containerd)"; fi
    fi
    cgv=$(g CgroupVersion)
    [ -n "$cgv" ] && kv "cgroup" "v$cgv ($(g CgroupDriver))"
    kv "Runtimes" "${E_RUNTIMES:-?}(padrão: $(g DefaultRuntime))"
    kv "Segurança do engine" "${E_SEC:-?}"
    kv "live-restore" "$(g LiveRestore)"
    kv "Contêineres / imagens" "$(g Running) em execução de $(g Containers) · $(g Images) imagens"
    hp=$(g HttpProxy); hsp=$(g HttpsProxy)
    [ -n "$hp" ] && kv "Proxy HTTP do daemon" "$(mascarar "$hp")"
    [ -n "$hsp" ] && kv "Proxy HTTPS do daemon" "$(mascarar "$hsp")"
    [ -n "$hp$hsp" ] && kv "  no_proxy do daemon" "$(curto "$(g NoProxy)")"
    mir=$(g Mirrors); [ -n "$mir" ] && kv "Mirrors de registry" "$mir"
    ins=$(g Insecure | tr ' ' '\n' | grep -v -e '^127\.0\.0\.0/8$' -e '^::1/128$' -e '^$' | tr '\n' ' ')
    [ -n "$ins" ] && achado RISCO docker "registries sem TLS (insecure-registries): $ins" "use TLS ou restrinja a uma rede confiável"
    ler_daemon_json
    log=$(g LoggingDriver)
    kv "Driver de log padrão" "${log:-?}"
    if [ "$log" = json-file ] && { [ -z "$DAEMON_JSON" ] || ! grep -q '"max-size"' "$DAEMON_JSON" 2>/dev/null; }; then
      achado ATENCAO docker "logs json-file sem rotação (padrão do Docker): contêineres verbosos podem encher o disco" \
        'no daemon.json: "log-opts": {"max-size": "10m", "max-file": "3"}  (ou "log-driver": "local")'
    fi
    avisos=$(docker info --format '{{range .Warnings}}{{println .}}{{end}}' 2>/dev/null)
    while IFS= read -r w; do
      case $w in
        *"API is accessible"*) API_EVID="$API_EVID aviso-docker-info" ;;   # tratado em "Segurança"
        WARNING:*) achado ATENCAO docker "docker info avisa: ${w#WARNING: }" ;;
      esac
    done <<EOF
$avisos
EOF
    docker system df --format '{{.Type}}: {{.Size}} — recuperável: {{.Reclaimable}}' 2>/dev/null | sed 's/^/  · /'
  fi

  if tem docker; then
    cv=$(docker compose version --short 2>/dev/null)
    if [ -n "$cv" ]; then
      achado OK docker "Docker Compose $cv (plugin)"
    elif tem docker-compose; then
      lv=$(docker-compose version --short 2>/dev/null)
      if ver_ge "${lv:-0}" 2.0.0; then achado OK docker "docker-compose $lv (binário standalone v2)"
      else achado FALTA docker "apenas docker-compose v1 ($lv), descontinuado" "instale o plugin docker compose (https://docs.docker.com/compose/install/)"; fi
    else
      achado FALTA docker "Docker Compose ausente (necessário para vários contêineres interligados)" "https://docs.docker.com/compose/install/"
    fi
    bx=$(docker buildx version 2>/dev/null | awk '{ print $2; exit }')
    kv "Buildx (builds multiplataforma)" "${bx:-ausente}"
  fi
  outros=""
  for r in podman nerdctl ctr colima limactl orb rdctl; do tem "$r" && outros="$outros $r"; done
  [ -n "$outros" ] && kv "Outros runtimes/ferramentas" "${outros# }"
  if [ "$SO" = Linux ] && [ "$INIT" = systemd ] && tem systemctl && tem docker && [ "$IS_DESKTOP" = 0 ]; then
    if [ "$ROOTLESS" = 1 ]; then
      kv "Serviço docker (rootless)" "$(systemctl --user is-active docker 2>/dev/null) / no login: $(systemctl --user is-enabled docker 2>/dev/null)"
      lg=$(loginctl show-user "$USUARIO" -p Linger --value 2>/dev/null)
      if [ "$lg" = no ]; then
        achado ATENCAO docker "linger desativado: o Docker rootless para quando $USUARIO encerra a sessão" "sudo loginctl enable-linger $USUARIO"
      fi
    else
      at=$(systemctl is-active docker 2>/dev/null); en=$(systemctl is-enabled docker 2>/dev/null)
      kv "Serviço docker (systemd)" "${at:-?} / no boot: ${en:-?}"
      if [ "$en" = disabled ] && [ "$(systemctl is-enabled docker.socket 2>/dev/null)" != enabled ]; then
        achado ATENCAO docker "o Docker não inicia sozinho no boot" "sudo systemctl enable docker containerd"
      fi
    fi
  fi
}

# ----------------------------------------------------------------------------- 4
# O inspect avalia o template com missingkey=error: chaves que podem faltar (Health em contêiner
# sem healthcheck, Name em bind mount, SizeRw sem --size) são lidas com "index", que tolera ausência.
# shellcheck disable=SC2016  # template Go: os $ são do Docker, não do shell
FMT_INS='{{.Name}}|{{.Config.Image}}|{{.State.Status}}|{{with index .State "Health"}}{{.Status}}{{end}}|{{.HostConfig.Privileged}}|{{.HostConfig.NetworkMode}}|{{.HostConfig.IpcMode}}|{{.HostConfig.ShmSize}}|{{with index .HostConfig "DeviceRequests"}}gpu{{end}}|{{.HostConfig.Runtime}}|{{.Config.User}}|{{.HostConfig.RestartPolicy.Name}}|{{index . "SizeRw"}}|{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{.HostIp}}={{.HostPort}}={{$p}} {{end}}{{end}}|{{range .Mounts}}{{.Type}}:{{with index . "Name"}}{{.}}{{else}}{{.Source}}{{end}}>{{.Destination}}{{if not .RW}}(ro){{end}};{{end}}'
# Entrada: saída de "docker diff". Ignora diretórios que só aparecem por conter algo alterado
# e caminhos voláteis; conta modelos baixados para dentro do contêiner.  Saída: N|MODELOS|exemplos
# shellcheck disable=SC2016  # programa awk: os $ são do awk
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
      achado INFO conteiner "não foi possível analisar o contêiner $1: $(primeira "$_l")"; return 0
    fi
  fi
  IFS='|' read -r c_nome c_img c_st c_hl c_priv c_net c_ipc c_shm c_gpu c_rt c_usr c_rst c_srw c_pts c_mnts <<EOF
$_l
EOF
  c_nome=${c_nome#/}
  printf '  • %s  [%s]  %s%s\n' "$c_nome" "$c_img" "$c_st" "${c_hl:+ ($c_hl)}"
  if [ -n "$c_pts" ]; then
    printf '      portas: %s\n' "$(printf '%s\n' "$c_pts" | tr ' ' '\n' | awk -F= 'NF >= 3 { ip = $1; if (ip == "" || ip == "0.0.0.0" || ip == "::") ip = "*"
      k = ip ":" $2 "→" $3; if (!(k in s)) { s[k] = 1; o = o (o == "" ? "" : ", ") k } } END { print o }')"
  fi
  if [ -n "$c_mnts" ]; then
    printf '      montagens (dados fora da imagem): %s\n' "$(printf '%s' "$c_mnts" | tr ';' '\n' | awk 'NF { i = index($0, ":"); t = substr($0, 1, i - 1); r = substr($0, i + 1); j = 0
      for (k = length(r); k > 0; k--) if (substr(r, k, 1) == ">") { j = k; break }
      if (j == 0) next
      o = o (o == "" ? "" : "; ") t " " substr(r, 1, j - 1) " → " substr(r, j + 1) } END { print o }')"
  fi
  [ "$c_priv" = true ] && achado RISCO conteiner "'$c_nome' roda com --privileged (acesso amplo ao host)" "remova o privileged e conceda só as capabilities/dispositivos necessários"
  case ";$c_mnts" in *";bind:/var/run/docker.sock>"*|*";bind:/run/docker.sock>"*)
    achado RISCO conteiner "'$c_nome' monta o socket do Docker: quem controla este contêiner controla a máquina" "evite; se for indispensável, use um proxy de socket com permissões mínimas" ;;
  esac
  case ";$c_mnts" in *";bind:/>"*) achado RISCO conteiner "'$c_nome' monta a raiz (/) do host" ;; esac
  [ "$c_net" = host ] && achado ATENCAO conteiner "'$c_nome' usa a rede do host (sem isolamento de rede)"
  if [ "$c_st" = running ]; then
    case $c_usr in ""|root|0|0:*|root:*) comoroot=$((comoroot + 1)) ;; esac
    case $c_rst in ""|no) achado INFO conteiner "'$c_nome' não volta sozinho após reiniciar a máquina (restart: no)" ;; esac
    [ "$c_hl" = unhealthy ] && achado ATENCAO conteiner "'$c_nome' está unhealthy (o healthcheck está falhando)" "veja: docker inspect --format '{{json .State.Health}}' $c_nome"
    _vistos=" "
    while IFS= read -r _b; do
      [ -n "$_b" ] || continue
      _ip=${_b%%=*}; _r=${_b#*=}; _hp=${_r%%=*}; _cp=${_r#*=}; _cp=${_cp%%/*}
      case $_ip in ""|0.0.0.0|::) EXPOSTO=1 ;; *) continue ;; esac
      case $_vistos in *" $_hp "*) continue ;; esac
      _vistos="$_vistos$_hp "
      _svc=$(porta_sensivel "$_cp") || continue
      achado ATENCAO conteiner "'$c_nome' publica $_svc (porta $_cp do contêiner) em todas as interfaces do host, porta $_hp: acessível por outras máquinas da rede" \
        "se só outros contêineres usam, remova o 'ports:' (use a rede interna do compose); se o acesso é local, publique em 127.0.0.1:$_hp:$_cp"
    done <<EOF
$(printf '%s\n' "$c_pts" | tr ' ' '\n')
EOF
  fi
  if [ "$c_gpu" = gpu ] || [ "$c_rt" = nvidia ]; then
    _mb=$(awk -v b="${c_shm:-0}" 'BEGIN { printf "%d", b / 1048576 }')
    if [ "$c_ipc" != host ] && [ "$_mb" -le 64 ]; then
      achado ATENCAO conteiner "'$c_nome' usa GPU com /dev/shm de $_mb MB (padrão do Docker)" "PyTorch com DataLoader multi-worker costuma precisar de mais: shm_size: \"2gb\" no compose"
    else
      achado INFO conteiner "'$c_nome' usa GPU (/dev/shm: $_mb MB${c_ipc:+, ipc=$c_ipc})"
    fi
  fi
  _dst=$(printf '%s' "$c_mnts" | tr ';' '\n' | sed -n 's/(ro)$//; s/.*>\([^>]*\)$/\1/p' | tr '\n' ';')   # pontos de montagem
  _dr=$(docker diff "$1" 2>/dev/null | sort -k2 | awk -v D="$_dst" "$AWK_DRIFT")
  _dc=${_dr%%|*}; _r=${_dr#*|}; _dmod=${_r%%|*}; _dx=${_r#*|}
  _sz=""
  case $c_srw in ''|*[!0-9]*) ;; *)
    if [ "$c_srw" -gt 0 ]; then _sz=$(awk -v b="$c_srw" 'BEGIN { if (b >= 1073741824) printf "%.1f GB", b / 1073741824; else printf "%.1f MB", b / 1048576 }'); fi ;;
  esac
  if [ "${_dc:-0}" -gt 0 ]; then
    achado ATENCAO conteiner "'$c_nome' tem $_dc arquivo(s) criados/alterados dentro do contêiner${_sz:+ (camada gravável: $_sz)} — isso NÃO vai junto com a imagem" \
      "veja: docker diff $c_nome   (ex.: $_dx). O que for código/config vai para o Dockerfile; o que for dado, para um volume"
  fi
  if [ "${_dmod:-0}" -gt 0 ]; then
    achado ATENCAO conteiner "'$c_nome' guarda modelos baixados (cache Hugging Face/Torch/Ollama) dentro do contêiner: numa máquina sem internet eles não existirão" \
      "monte o cache num volume (ex.: HF_HOME apontando para o volume) ou inclua os pesos na imagem"
  fi
  return 0
}

conteineres_sec() {
  [ "$ENGINE" = 1 ] || return 0
  sec "Contêineres e projetos existentes"
  if docker compose version >/dev/null 2>&1; then
    cls=$(docker compose ls -a 2>/dev/null) || cls=$(docker compose ls 2>/dev/null)
    np=$(printf '%s\n' "$cls" | sed '1d' | contar)
    if [ "${np:-0}" -gt 0 ]; then
      kv "Projetos Compose" "$np (CONFIG FILES = onde está o compose de cada um)"
      printf '%s\n' "$cls" | sed 's/^/    /'
    else
      kv "Projetos Compose" "nenhum"
    fi
  fi
  total=$(docker ps -aq 2>/dev/null | contar)
  if [ "${total:-0}" -eq 0 ]; then kv "Contêineres" "nenhum"; return 0; fi
  kv "Contêineres" "$total (analisando até 30, os mais recentes primeiro)"
  DPORTAS=$(docker ps --format '{{.Ports}}' 2>/dev/null | tr ',' '\n' | sed -n 's/.*:\([0-9][0-9]*\)\(-[0-9]*\)\{0,1\}->.*/\1/p' | sort -n -u | tr '\n' ' ')
  comoroot=0
  for id in $(docker ps -aq 2>/dev/null | head -n 30); do conteiner_um "$id"; done
  [ "$total" -gt 30 ] && printf '    … e mais %s contêiner(es) não analisados\n' "$((total - 30))"
  [ "$comoroot" -gt 0 ] && achado INFO conteiner "$comoroot contêiner(es) em execução rodam como root dentro do contêiner (comum, porém menos seguro)"
  return 0
}

# ----------------------------------------------------------------------------- 5
api_tcp() {
  _remoto="" _local=""
  case "$API_EVID" in *aviso-docker-info*) _remoto="o próprio docker info avisa" ;; esac
  _ads=$(printf '%s\n' "$PORTAS" | awk '$2 == 2375 { print $1 }' | sort -u)
  while IFS= read -r _ad; do   # while-read, não "for x in $(...)": o endereço "*" seria expandido como glob
    case $_ad in
      "") ;;
      127.0.0.1|::1|"[::1]") _local="porta 2375 em $_ad" ;;
      "*"|0.0.0.0|"[::]"|::) _remoto="${_remoto:+$_remoto; }porta 2375 aberta em todas as interfaces" ;;
      *) _remoto="${_remoto:+$_remoto; }porta 2375 aberta em $_ad" ;;
    esac
  done <<EOF
$_ads
EOF
  _cfgs="/etc/docker/daemon.json /etc/default/docker /etc/sysconfig/docker"
  for _f in /etc/systemd/system/docker.service.d/*.conf; do [ -r "$_f" ] && _cfgs="$_cfgs $_f"; done
  # shellcheck disable=SC2086  # lista de arquivos: separação proposital
  _tcp=$(grep -hs 'tcp://' $_cfgs 2>/dev/null | head -n 1)
  if [ -n "$_tcp" ]; then
    # shellcheck disable=SC2086
    if grep -qs -e '"tlsverify"[[:space:]]*:[[:space:]]*true' -e '--tlsverify' $_cfgs; then
      achado INFO seg "API do Docker em TCP configurada com TLS (tlsverify)"
    else
      case $_tcp in *127.0.0.1*|*localhost*) _local="${_local:-configuração local em TCP}" ;; *) _remoto="${_remoto:+$_remoto; }configuração com tcp:// sem tlsverify" ;; esac
    fi
  fi
  if [ -n "$_remoto" ]; then
    achado RISCO seg "API do Docker acessível pela rede SEM TLS ($_remoto): quem alcança essa porta controla a máquina como root" \
      "feche a 2375; para acesso remoto use SSH (docker -H ssh://usuario@host) ou TLS mútuo na 2376"
  elif [ -n "$_local" ]; then
    achado ATENCAO seg "API do Docker sem TLS ($_local): qualquer processo local consegue controlar o Docker" "prefira o socket Unix padrão (ou SSH)"
  fi
  if printf '%s\n' "$PORTAS" | awk '$2 == 2376 { f = 1 } END { exit !f }'; then
    achado INFO seg "porta 2376 em escuta (normalmente a API do Docker com TLS)"
  fi
}

rootless_viabilidade() {
  _faltas=""
  _add() { if [ -z "$_faltas" ]; then _faltas=$1; else _faltas="$_faltas; $1"; fi; }
  if ! tem newuidmap || ! tem newgidmap; then _add "pacote uidmap (newuidmap/newgidmap)"; fi
  if [ "$UID_ATUAL" -ne 0 ]; then
    for _f in /etc/subuid /etc/subgid; do
      _n=$(awk -F: -v u="$USUARIO" -v i="$UID_ATUAL" '$1 == u || $1 == i { s += $3 } END { print s + 0 }' "$_f" 2>/dev/null)
      [ "${_n:-0}" -ge 65536 ] || _add "$_f com ≥ 65.536 IDs para $USUARIO (hoje: ${_n:-0})"
    done
  fi
  _mx=$(cat /proc/sys/user/max_user_namespaces 2>/dev/null)
  [ "${_mx:-1}" -gt 0 ] || _add "user namespaces desativados (user.max_user_namespaces=0)"
  [ "$(cat /proc/sys/kernel/unprivileged_userns_clone 2>/dev/null)" = 0 ] && _add "kernel.unprivileged_userns_clone=0"
  _kv=$(uname -r | sed 's/[^0-9.].*$//')
  if ! ver_ge "$_kv" 5.11 && ! tem fuse-overlayfs; then _add "kernel < 5.11 sem fuse-overlayfs (armazenamento eficiente)"; fi
  if [ ! -f /sys/fs/cgroup/cgroup.controllers ]; then
    achado INFO seg "cgroup v1: no modo rootless, limites de CPU/memória por contêiner exigem cgroup v2 + systemd"
  fi
  if [ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)" = 1 ]; then
    achado INFO seg "user namespaces restritos pelo AppArmor (Ubuntu 24.04+): o pacote docker-ce-rootless-extras já traz o perfil necessário; instalando pelo script, é preciso criá-lo"
  fi
  if [ -n "$_faltas" ]; then
    _nota=""; [ "$UID_ATUAL" -eq 0 ] && _nota=" · /etc/subuid e /etc/subgid não avaliados: rode como o usuário que vai operar o Docker"
    achado ATENCAO seg "modo rootless ainda não viável — faltam: $_faltas" "https://docs.docker.com/engine/security/rootless/$_nota"
  elif [ "$UID_ATUAL" -eq 0 ]; then
    achado INFO seg "pré-requisitos de sistema do rootless atendidos; /etc/subuid e /etc/subgid não foram avaliados (rode como o usuário que vai operar o Docker)"
  else
    _extra=""; tem dockerd-rootless-setuptool.sh && _extra=" (dockerd-rootless-setuptool.sh presente)"
    achado OK seg "pré-requisitos do modo rootless atendidos$_extra"
  fi
}

seguranca_sec() {
  sec "Segurança e modo rootless"
  if [ "$ENGINE" = 1 ]; then
    if [ "$ROOTLESS" = 1 ]; then achado OK seg "daemon Docker em modo rootless"
    elif [ "$USERNS" = 1 ]; then achado OK seg "daemon com userns-remap (root do contêiner ≠ root do host)"
    elif [ "$IS_DESKTOP" = 1 ]; then achado INFO seg "Docker Desktop: o engine roda isolado numa VM"
    else achado INFO seg "daemon Docker rootful (modo padrão: o daemon roda como root)"
    fi
  fi
  if [ "$SO" = Linux ]; then
    HUMANOS=$(awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ { n++ } END { print n + 0 }' /etc/passwd 2>/dev/null)
    if tem getent; then MEMBROS_DOCKER=$(getent group docker 2>/dev/null | awk -F: '{ print $4 }'); fi
    kv "Contas locais com login" "${HUMANOS:-?} (UID ≥ 1000; contas de domínio/LDAP não entram)"
    kv "Membros do grupo docker" "${MEMBROS_DOCKER:-nenhum}"
    if [ "$IS_DESKTOP" = 0 ] && [ "$ROOTLESS" = 0 ]; then
      if id -nG 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
        achado ATENCAO seg "o usuário $USUARIO está no grupo docker: isso equivale a acesso root a esta máquina" "aceitável em máquina pessoal de um só usuário; em servidor compartilhado, prefira o modo rootless"
      fi
      if [ -S /var/run/docker.sock ]; then
        perm=$(stat -L -c '%A %U:%G' /var/run/docker.sock 2>/dev/null)
        kv "Socket /var/run/docker.sock" "${perm:-?}"
        case $perm in ????????w*) achado RISCO seg "socket do Docker gravável por qualquer usuário (equivale a dar root a todos)" "sudo chmod 660 /var/run/docker.sock e descubra o que alterou a permissão" ;; esac
      fi
    fi
  fi
  api_tcp
  if [ "$SO" = Linux ]; then
    [ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" = Y ] && kv "AppArmor" "ativo"
    if tem getenforce; then
      se=$(getenforce 2>/dev/null); kv "SELinux" "${se:-?}"
      case $se in
        Enforcing) achado INFO seg "SELinux Enforcing: bind mounts no compose precisam do sufixo :z ou :Z para o contêiner ler/gravar" ;;
        Permissive) achado ATENCAO seg "SELinux em modo Permissive (só registra violações, não bloqueia)" ;;
      esac
    fi
    if [ "$IS_DESKTOP" = 0 ]; then
      if [ "$ROOTLESS" = 1 ]; then
        ups=$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start 2>/dev/null)
        if [ "${ups:-1024}" -gt 80 ]; then
          achado INFO seg "rootless: publicar portas abaixo de ${ups:-1024} (ex.: 80/443) exige ajuste" "sudo setcap cap_net_bind_service=ep \$(which rootlesskit) && systemctl --user restart docker"
        fi
      else
        rootless_viabilidade
      fi
    fi
    if grep -q '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null; then
      kv "Firewall" "ufw ativo"
      [ "$ENGINE" = 1 ] && achado ATENCAO seg "ufw ativo: portas publicadas pelo Docker NÃO passam pelas regras do ufw" \
        "publique em 127.0.0.1 quando o acesso for local, ou filtre na cadeia DOCKER-USER"
    elif tem systemctl && [ "$(systemctl is-active firewalld 2>/dev/null)" = active ]; then
      kv "Firewall" "firewalld ativo"
    else
      achado INFO seg "nenhum firewall de host (ufw/firewalld) ativo detectado"
    fi
    if tem timedatectl; then
      ntp=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
      if [ "$ntp" = yes ]; then kv "Relógio sincronizado (NTP)" "sim"
      elif [ -n "$ntp" ]; then achado ATENCAO seg "relógio não sincronizado (NTP)" "certificados TLS e logs dependem da hora certa: sudo timedatectl set-ntp true"; fi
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
        sb="sem UEFI visível (BIOS legado ou VM sem UEFI): Secure Boot não se aplica"
      fi
    fi
    case $sb in *" enabled"*) SECUREBOOT=1 ;; esac
    [ -n "$sb" ] && kv "Secure Boot" "$sb"
  elif [ "$SO" = Darwin ]; then
    fw=$(/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null)
    [ -n "$fw" ] && kv "Firewall do macOS" "$fw"
  fi
}

# ----------------------------------------------------------------------------- 6
gpu_sec() {
  sec "GPU e aceleração"
  if [ "$SO" = Darwin ]; then
    gp=$(system_profiler SPDisplaysDataType 2>/dev/null | sed -n 's/^ *Chipset Model: //p' | awk '{ printf "%s%s", (NR > 1 ? "; " : ""), $0 }')
    kv "GPU(s)" "${gp:-?}"
    achado ATENCAO gpu "no macOS os contêineres não acessam a GPU (Metal): modelos em contêiner rodam só em CPU" "para usar a GPU do Mac, o modelo precisa rodar fora do Docker (nativo)"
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
  [ "$EH_WSL" = 1 ] && [ -e /dev/dxg ] && kv "GPU paravirtualizada (WSL)" "/dev/dxg presente"
  if [ "$NV" = 0 ] && [ "$amd" = 0 ]; then
    achado INFO gpu "nenhuma GPU NVIDIA/AMD detectada: modelos rodarão em CPU (veja RAM e instruções AVX acima)"
  fi
  if [ "$NV" = 1 ]; then
    mod=$(sed -n 's/^NVRM version: *//p' /proc/driver/nvidia/version 2>/dev/null | head -n 1)
    [ -n "$mod" ] && kv "Módulo do kernel NVIDIA" "$(primeira "$mod")"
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
      achado OK gpu "driver NVIDIA $drv funcionando · suporta CUDA até ${cmax:-?}"
      if [ -n "$cmax" ]; then
        kv "  o que isso significa" "imagens feitas com CUDA mais novo que $cmax podem recusar iniciar ('unsatisfied condition: cuda>=…')"
        if ! ver_ge "$cmax" 12.0; then
          achado ATENCAO gpu "o driver só suporta até CUDA $cmax: a maioria das imagens atuais de IA (CUDA 12.x/13.x) não vai rodar" "atualize o driver NVIDIA"
        fi
      fi
      ccmin=$(printf '%s\n' "$gq" | awk -F', ' 'NF >= 4 && $4 ~ /^[0-9]+[.][0-9]+$/ { print $4 }' | sort -n | head -n 1)
      if [ -n "$ccmin" ] && ! ver_ge "$ccmin" 5.0; then
        achado ATENCAO gpu "GPU Kepler ou anterior (compute capability $ccmin): sem suporte nas imagens com CUDA 12 ou 13" "na prática, só imagens antigas com CUDA 11.x; para IA atual, considere outra GPU"
      elif [ -n "$ccmin" ] && ! ver_ge "$ccmin" 7.5; then
        achado ATENCAO gpu "GPU com compute capability $ccmin (anterior à Turing): o CUDA 13 removeu o suporte a Maxwell, Pascal e Volta" \
          "use imagens com CUDA 12.x e confira se o build do seu framework (ex.: PyTorch) ainda inclui esta arquitetura"
      fi
    else
      msg="GPU NVIDIA detectada, mas o driver não responde"
      [ -n "$smi_err" ] && msg="$msg ($smi_err)"
      [ -z "$SMI" ] && msg="$msg (nvidia-smi ausente)"
      dica="instale/repare o driver NVIDIA pelo gerenciador de pacotes da distribuição e reinicie"
      grep -q '^nouveau ' /proc/modules 2>/dev/null && dica="o driver aberto nouveau está carregado, e o CUDA exige o driver da NVIDIA: $dica"
      [ "$SECUREBOOT" = 1 ] && dica="$dica (com Secure Boot ativo, o módulo precisa estar assinado/registrado via MOK)"
      achado FALTA gpu "$msg" "$dica"
    fi
    if [ "$EH_WSL" = 1 ]; then achado INFO gpu "no WSL o driver é o do Windows — não instale driver NVIDIA Linux dentro do WSL"; fi
    nvccp=""; tem nvcc && nvccp=nvcc
    [ -z "$nvccp" ] && [ -x /usr/local/cuda/bin/nvcc ] && nvccp=/usr/local/cuda/bin/nvcc
    if [ -n "$nvccp" ]; then
      kv "CUDA Toolkit no host" "$("$nvccp" --version 2>/dev/null | sed -n 's/.*release \([0-9.]*\).*/\1/p') (não é necessário para contêineres: basta o driver)"
    fi
    if [ "$IS_DESKTOP" = 1 ]; then
      if [ "$EH_WSL" = 1 ]; then
        achado INFO gpu "Docker Desktop com WSL 2: o suporte a GPU já vem embutido (não instale o NVIDIA Container Toolkit nesta distro); confirme com --testes"
      else
        achado ATENCAO gpu "Docker Desktop no Linux não dá acesso à GPU aos contêineres (só o Docker Desktop do Windows com WSL 2 dá)" "para usar a GPU, use o Docker Engine + NVIDIA Container Toolkit"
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
        else ver_tk="só o hook nvidia-container-runtime-hook"; fi
        achado OK gpu "NVIDIA Container Toolkit instalado ($ver_tk)"
        if [ "$ENGINE" = 1 ]; then
          cdi=$(grep -l -i nvidia /etc/cdi/*.yaml /etc/cdi/*.json /var/run/cdi/*.yaml /var/run/cdi/*.json 2>/dev/null | head -n 1)
          case " $E_RUNTIMES " in
            *" nvidia "*) achado OK gpu "runtime nvidia registrado no Docker" ;;
            *) if [ -n "$cdi" ]; then achado OK gpu "especificação CDI da NVIDIA presente ($cdi)"
               elif [ -n "$hook" ]; then achado ATENCAO gpu "o runtime nvidia não está registrado no Docker; o --gpus ainda pode funcionar pelo hook, mas o passo documentado não foi feito" "$cfg_cmd   (confirme com --testes)"
               else achado FALTA gpu "toolkit instalado, mas não configurado no Docker" "$cfg_cmd"; fi ;;
          esac
        fi
        if [ "$ROOTLESS" = 1 ] && ! grep -Eq '^[[:space:]]*no-cgroups[[:space:]]*=[[:space:]]*true' /etc/nvidia-container-runtime/config.toml 2>/dev/null; then
          achado ATENCAO gpu "Docker rootless + GPU exige configuração própria do toolkit (no-cgroups = true)" "sudo nvidia-ctk config --set nvidia-container-cli.no-cgroups --in-place  (seção 'Rootless mode' do guia do toolkit)"
        fi
      elif [ -n "$gq" ]; then
        achado FALTA gpu "NVIDIA Container Toolkit ausente: os contêineres não enxergarão a GPU" "https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html"
      fi
    fi
  fi
  if [ "$amd" = 1 ]; then
    if [ -e /dev/kfd ]; then achado INFO gpu "GPU AMD com ROCm disponível (/dev/kfd): contêineres ROCm usam --device /dev/kfd --device /dev/dri"
    else achado INFO gpu "GPU AMD detectada, sem /dev/kfd (driver ROCm não carregado)"; fi
  fi
  [ "$intel" = 1 ] && [ -d /dev/dri ] && kv "GPU Intel/integrada" "/dev/dri presente (vídeo/OpenVINO via --device /dev/dri)"
  return 0
}

# ----------------------------------------------------------------------------- 7
rede_sec() {
  sec "Rede e portas"
  lst=$(printf '%s\n' "$PORTAS" | awk 'NF == 2 { print $2 }' | sort -n -u | tr '\n' ' ')
  kv "Portas TCP em escuta" "${lst:-nenhuma visível}"
  for par in 80:HTTP 443:HTTPS 3000:"Node/React/Grafana" 5000:"Flask/registry" 5173:Vite 7860:Gradio 8000:"FastAPI/Django/vLLM" \
             8080:"HTTP alternativo" 8443:"HTTPS alternativo" 8501:Streamlit 8888:Jupyter 9000:"MinIO/Portainer" 11434:Ollama \
             5432:PostgreSQL 3306:MySQL 6379:Redis 27017:MongoDB 6333:Qdrant; do
    pt=${par%%:*}; nm=${par#*:}
    case " $lst " in *" $pt "*)
      quem="porta típica de $nm"
      case " $DPORTAS " in *" $pt "*) quem="publicada por um contêiner Docker" ;; esac
      kv "  $pt ocupada" "$quem" ;;
    esac
  done
  [ "$SO" = Linux ] && kv "Encaminhamento IPv4" "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)"
  tem iptables && kv "iptables" "$(iptables --version 2>/dev/null | head -n 1)"
  val=""
  for v in HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy; do
    eval "val=\${$v:-}"
    [ -n "$val" ] && kv "$v" "$(curto "$(mascarar "$val")")"
  done
  if [ "$SO" = Darwin ]; then
    scutil --proxy 2>/dev/null | grep -Eq 'HTTPS?Enable : 1' && kv "Proxy do sistema (macOS)" "ativo (veja: scutil --proxy)"
  elif [ -r /etc/resolv.conf ]; then
    kv "DNS" "$(awk '/^nameserver/ { printf "%s ", $2 }' /etc/resolv.conf)"
  fi
  if [ "$SO" = Linux ] && [ "$ENGINE" = 1 ] && [ "$IS_DESKTOP" = 0 ]; then
    ids=$(docker network ls -q 2>/dev/null | tr '\n' ' ')
    if [ -n "$ids" ]; then
      # shellcheck disable=SC2086  # lista de IDs: separação proposital
      subnets=$(docker network inspect --format '{{.Name}} {{.Driver}} {{range .IPAM.Config}}{{.Subnet}} {{end}}' $ids 2>/dev/null |
        awk '$2 != "macvlan" && $2 != "ipvlan" { for (i = 3; i <= NF; i++) if ($i ~ /^[0-9.]+\/[0-9]+$/) print $1, $i }')
      [ -n "$subnets" ] && kv "Sub-redes Docker" "$(printf '%s\n' "$subnets" | awk '{ printf "%s%s=%s", (NR > 1 ? " · " : ""), $1, $2 }')"
      rotas=$(rotas_ipv4)
      col=$(awk -v S="$(printf '%s' "$subnets" | tr '\n' ';')" -v R="$(printf '%s' "$rotas" | tr '\n' ';')" '
        function ip2n(s,   a) { split(s, a, "."); return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] }
        function sobrepoe(c1, c2,   x, y, m, b, t) { split(c1, x, "/"); split(c2, y, "/")
          m = (x[2] + 0 < y[2] + 0) ? x[2] + 0 : y[2] + 0
          b = 1; for (t = 0; t < 32 - m; t++) b *= 2    # sem "^": o awk do busybox pode não ter matemática
          return int(ip2n(x[1]) / b) == int(ip2n(y[1]) / b) }
        BEGIN { ns = split(S, s, ";"); nr = split(R, r, ";")
          for (i = 1; i <= ns; i++) { if (split(s[i], a, " ") < 2) continue
            for (j = 1; j <= nr; j++) { if (split(r[j], b, " ") < 2) continue
              if (sobrepoe(a[2], b[1])) printf "%s%s (%s) × rota %s via %s", (o++ ? "; " : ""), a[1], a[2], b[1], b[2] } } }')
      if [ -n "$col" ]; then
        achado ATENCAO rede "sub-rede Docker colide com uma rota do host: $col" "os contêineres não alcançarão esses destinos; defina \"default-address-pools\" no daemon.json com faixas livres e recrie as redes"
      fi
    fi
  fi
  if [ "$REDE" = 1 ]; then
    if tem curl; then
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://registry-1.docker.io/v2/ 2>/dev/null)
      case $code in
        401|200) achado OK rede "Docker Hub acessível (HTTP $code)" ;;
        *) achado ATENCAO rede "Docker Hub inacessível (código ${code:-nenhum})" "proxy ou firewall corporativo? configure o proxy do daemon (docs.docker.com/engine/daemon/proxy)" ;;
      esac
    else
      achado INFO rede "teste de rede pulado: curl ausente"
    fi
  fi
}

# ----------------------------------------------------------------------------- 8
ferramentas_sec() {
  sec "Ferramentas úteis para os próximos passos (empacotamento)"
  pres="" aus=""
  for t in git tar gzip xz zstd zip unzip sha256sum shasum curl wget python3 jq makeself rsync ssh scp; do
    if tem "$t"; then pres="$pres $t"; else aus="$aus $t"; fi
  done
  kv "Presentes" "${pres# }"
  kv "Ausentes" "${aus# }"
}

# ----------------------------------------------------------------------------- 9
testes_sec() {
  [ "$TESTES" = 1 ] || return 0
  sec "Testes funcionais (só imagens locais; nada é baixado)"
  if [ "$ENGINE" = 0 ]; then achado INFO teste "pulados: o engine Docker não está acessível"; return 0; fi
  imgs=$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v '<none>')
  img=""
  for c in busybox alpine debian ubuntu; do
    img=$(printf '%s\n' "$imgs" | grep -E "(^|/)$c:" | head -n 1)
    [ -n "$img" ] && break
  done
  if [ -n "$img" ]; then
    if out=$(docker run --rm --pull never --network none --entrypoint sh "$img" -c 'echo ok' 2>&1); then
      achado OK teste "contêiner descartável executou ($img)"
    else
      achado FALTA teste "falha ao executar um contêiner simples ($img): $(primeira "$out")"
    fi
  else
    achado INFO teste "sem imagem pequena local (busybox/alpine/debian/ubuntu) para o teste" "ex.: docker pull busybox  (e rode de novo com --testes)"
  fi
  if [ "$NV" = 1 ]; then
    gimg=$IMG_GPU
    [ -z "$gimg" ] && gimg=$(printf '%s\n' "$imgs" | grep -Ei 'nvidia/cuda|pytorch|tensorflow|vllm|ollama|tritonserver|cuda' | head -n 1)
    [ -z "$gimg" ] && gimg=$(printf '%s\n' "$imgs" | grep -E '(^|/)(ubuntu|debian):' | head -n 1)
    if [ -z "$gimg" ]; then
      achado INFO teste "sem imagem local adequada para testar a GPU" "use --imagem-gpu NOME (ex.: a imagem do seu backend), ou tenha ubuntu/debian local"
    elif ! docker image inspect "$gimg" >/dev/null 2>&1; then
      achado INFO teste "a imagem $gimg não existe localmente (nada é baixado)" "confira o nome com: docker images"
    elif out=$(docker run --rm --pull never --network none --gpus all --entrypoint nvidia-smi "$gimg" -L 2>&1); then
      achado OK teste "a GPU aparece dentro do contêiner ($gimg): $(primeira "$out")"
    else
      achado FALTA teste "a GPU não chegou ao contêiner ($gimg): $(primeira "$out")" "confira driver, NVIDIA Container Toolkit e a configuração do runtime (itens de GPU acima)"
    fi
  fi
}

# ----------------------------------------------------------------------------- 10
resumo() {
  sec "Resumo do terreno"
  n_ri=$(grep -c "^RISCO$TAB" "$RES"); n_fa=$(grep -c "^FALTA$TAB" "$RES")
  n_at=$(grep -c "^ATENCAO$TAB" "$RES"); n_ok=$(grep -c "^OK$TAB" "$RES")
  printf '  %s risco(s) · %s falta(s) · %s atenção · %s OK\n' "$n_ri" "$n_fa" "$n_at" "$n_ok"
  for nvl in RISCO FALTA ATENCAO; do
    grep "^$nvl$TAB" "$RES" | while IFS="$TAB" read -r n area msg acao; do
      case $n in RISCO) t="${C_RI}[RISCO]${C_0}" ;; FALTA) t="${C_FA}[FALTA]${C_0}" ;; *) t="${C_AT}[ATENÇÃO]${C_0}" ;; esac
      printf '  %s (%s) %s\n' "$t" "$area" "$msg"
      [ -n "$acao" ] && printf '       → %s\n' "$acao"
    done
  done
  printf '\n  %sDecisões que dependem de você%s\n' "$C_B" "$C_0"
  if [ "$ROOTLESS" = 1 ]; then
    printf '  · Rootless: já em uso.\n'
  elif [ "$IS_DESKTOP" = 1 ]; then
    printf '  · Rootless: não se aplica ao Docker Desktop (o engine já fica isolado numa VM).\n'
  elif [ "$SO" = Linux ]; then
    nmemb=$(printf '%s' "$MEMBROS_DOCKER" | tr ',' '\n' | contar)
    if [ "${HUMANOS:-0}" -gt 1 ] || [ "${nmemb:-0}" -gt 1 ] || [ "$EXPOSTO" = 1 ]; then
      printf '  · Rootless: RECOMENDADO aqui — %s conta(s) com login, %s no grupo docker%s.\n' "$HUMANOS" "${nmemb:-0}" "$([ "$EXPOSTO" = 1 ] && printf ', serviços publicados para a rede')"
    else
      printf '  · Rootless: opcional — máquina de um só usuário e sem serviços publicados para a rede.\n'
    fi
    printf '    Custos do rootless: portas < 1024 exigem ajuste e GPU exige configuração extra do toolkit.\n'
  fi
  if [ "$NV" = 1 ]; then printf '  · GPU: há NVIDIA. O modelo precisa dela? Se sim, os itens de GPU acima precisam estar OK.\n'
  else printf '  · GPU: nenhuma NVIDIA detectada — o modelo terá de rodar em CPU (ou em outra máquina).\n'; fi
  printf '  · Acesso: o frontend será usado só nesta máquina (publicar em 127.0.0.1) ou pela rede (exige firewall/TLS)?\n'
  [ "$IS_DESKTOP" = 1 ] && printf '  · Licença: Docker Desktop em empresa com 250+ funcionários ou US$ 10 mi+ de receita exige assinatura.\n'
  printf '\n  %sAntes de compartilhar esta saída, revise-a: contém nome da máquina, usuário, portas, imagens e caminhos.%s\n' "$C_DIM" "$C_0"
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
}

if [ -n "$SAIDA" ]; then
  main 2>&1 | tee "$SAIDA"
  printf '\nRelatório gravado em: %s\n' "$SAIDA"
else
  main 2>&1
fi
exit 0
