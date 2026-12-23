#!/usr/bin/env bash
# Triagem de bibliotecas Python sem uso, com deptry.
#
#   Com Docker Compose:  ./triagem_deptry.sh --servico app
#   Sem Docker (venv):   ./triagem_deptry.sh --python .venv/bin/python
#   Antes de tudo:       repita o mesmo comando com --imports no fim
#   Depois de revisar:   repita o mesmo comando com --gerar no fim
#
# So inspeciona: monta o projeto como somente leitura no container e nao altera
# o codigo, a imagem, o ambiente nem o requirements. Tudo fica em triagem-deptry/.
set -Eeuo pipefail

ajuda() {
  cat <<'FIM'
Uso: triagem_deptry.sh (--servico NOME | --python CAMINHO) [opcoes]

  --servico NOME     servico do docker compose a analisar
  --python CAMINHO   Python do ambiente. Sozinho: analisa um venv, sem Docker.
                     Com --servico: caminho do Python dentro do container.
  --imports          so mapeia os imports e lista os que ninguem usa (primeiro passo)
  --gerar            monta a lista final a partir do requirements.in que voce revisou
  --requisitos ARQ   requirements original, dentro do projeto (padrao: requirements.txt)
  --projeto PASTA    pasta do projeto (padrao: a atual)
  --ca ARQUIVO       certificado da empresa, se a rede inspeciona HTTPS
  -h, --help         mostra esta ajuda
FIM
}
erro() { printf 'ERRO: %s\n' "$*" >&2; exit 1; }
passo() { printf '==> %s\n' "$*"; }

SERVICO="" PYTHON="" PROJETO="." CA="" REQUISITOS="" MODO=triar SUGESTAO_VELHA=""
while [ $# -gt 0 ]; do
  case "$1" in
    --servico|--python|--projeto|--ca|--requisitos)
      [ $# -ge 2 ] || erro "faltou o valor de $1"
      case "$1" in
        --servico) SERVICO=$2 ;; --python) PYTHON=$2 ;;
        --projeto) PROJETO=$2 ;; --ca) CA=$2 ;;
        --requisitos) REQUISITOS=$2 ;;
      esac
      shift 2 ;;
    --gerar) MODO=gerar; shift ;;
    --imports) MODO=imports; shift ;;
    -h|--help) ajuda; exit 0 ;;
    *) ajuda >&2; erro "opcao desconhecida: $1" ;;
  esac
done

if [ -n "$CA" ]; then
  [ -r "$CA" ] || erro "nao consigo ler o certificado: $CA"
  CA=$(realpath "$CA")
fi
if [ -z "$SERVICO" ] && [ -n "$PYTHON" ]; then
  # Caminho absoluto SEM resolver links: resolver tiraria o Python do venv.
  PYTHON=$(command -v "$PYTHON") || erro "nao encontrei o Python indicado em --python"
  case "$PYTHON" in /*) ;; *) PYTHON="$PWD/$PYTHON" ;; esac
fi
[ -d "$PROJETO" ] || erro "a pasta do projeto nao existe: $PROJETO"
PROJETO=$(realpath "$PROJETO")
[ "$PROJETO" != / ] || erro "a pasta do projeto nao pode ser a raiz do sistema"
cd "$PROJETO"
if [ -n "$REQUISITOS" ]; then
  [ -f "$REQUISITOS" ] || erro "nao encontrei $REQUISITOS em $PROJETO"
  # Relativo ao projeto, porque dentro do container ele fica em outra pasta.
  REQUISITOS=$(realpath --relative-to="$PROJETO" "$REQUISITOS")
  case "$REQUISITOS" in ../*) erro "--requisitos precisa estar dentro do projeto" ;; esac
elif [ -f requirements.txt ]; then REQUISITOS=requirements.txt
fi

COMPOSE=()
if [ -n "$SERVICO" ] || [ -z "$PYTHON" ]; then
  command -v docker >/dev/null || erro "Docker nao encontrado. Para um venv, use --python CAMINHO."
  if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose)
  elif command -v docker-compose >/dev/null; then COMPOSE=(docker-compose)
  else erro "nao encontrei 'docker compose' nem 'docker-compose'"; fi
  docker info >/dev/null 2>&1 || erro "sem acesso ao Docker. Ele esta no ar? Talvez seja preciso usar sudo."
  SERVICOS=$("${COMPOSE[@]}" config --services) || erro "o docker compose nao conseguiu ler a configuracao em $PROJETO"
  if [ -z "$SERVICO" ] || ! grep -qxF -- "$SERVICO" <<<"$SERVICOS"; then
    printf 'Servicos disponiveis:\n%s\n' "$SERVICOS" >&2
    erro "indique um deles com --servico NOME"
  fi
fi

SAIDA="$PROJETO/triagem-deptry"
INTERNO="$SAIDA/interno"
MARCA=".criada-por-triagem-deptry"
if [ "$MODO" = gerar ]; then
  [ -f "$SAIDA/requirements.antes.txt" ] || erro "rode primeiro sem --gerar, para fazer a triagem"
  [ -f requirements.in ] || erro "falta o requirements.in. Revise a sugestao e rode: cp triagem-deptry/requirements.in.sugerido requirements.in"
  rm -f "${SAIDA:?}/requirements.novo.txt" "${SAIDA:?}/bloqueio.txt" "${SAIDA:?}/por-que-ficou.txt"
elif [ "$MODO" = imports ] && [ -f "$SAIDA/$MARCA" ]; then
  # A sugestao e o relatorio da triagem anterior nao valem mais: o codigo mudou desde entao.
  if [ -f "$SAIDA/requirements.in.sugerido" ]; then SUGESTAO_VELHA=1; fi
  rm -f "${SAIDA:?}/imports-mapa.txt" "${SAIDA:?}/imports-a-revisar.txt" "${SAIDA:?}/requirements.in.sugerido" \
    "${SAIDA:?}/triagem.txt" "${SAIDA:?}/deptry-antes.txt" "${SAIDA:?}/requirements.novo.txt" "${SAIDA:?}/por-que-ficou.txt"
elif [ -e "$SAIDA" ]; then
  # So apaga a pasta se ela tiver sido criada por este script.
  [ -f "$SAIDA/$MARCA" ] || erro "$SAIDA ja existe e nao foi criada por este script. Renomeie-a."
  rm -rf "${SAIDA:?}" || erro "nao consegui limpar $SAIDA (de outro usuario?)"
fi
mkdir -p "$INTERNO" || erro "sem permissao de escrita em $PROJETO"
: > "$SAIDA/$MARCA"
printf '*\n' > "$SAIDA/.gitignore"
if [ -n "$CA" ]; then cp "$CA" "$INTERNO/ca.crt"; fi

# ---------------------------------------------------------------- lista.py
cat > "$INTERNO/lista.py" <<'FIM_LISTA'
"""Imprime nome==versao de cada pacote do ambiente (nao depende do pip)."""
import json
import sys
from importlib import metadata

FORA = {"pip", "distribute"} if "--tudo" in sys.argv else {"pip", "setuptools", "wheel", "distribute"}
vistos = {}
for d in metadata.distributions():
    nome = d.metadata["Name"]
    if not nome or nome.lower() in FORA:
        continue
    origem = json.loads(d.read_text("direct_url.json") or "{}")
    if "dir_info" in origem:  # o proprio projeto, instalado a partir da pasta
        continue
    vistos.setdefault(nome.lower().replace("_", "-"), nome + "==" + d.version)
print("\n".join(vistos[k] for k in sorted(vistos)))
FIM_LISTA

# ----------------------------------------------------------- triagem_deptry.py
cat > "$INTERNO/triagem_deptry.py" <<'FIM_TRIAGEM'
"""Triagem dos suspeitos (DEP002) apontados pelo deptry.

Uso, dentro do container e na pasta do projeto:
    python triagem_deptry.py [saida_do_deptry] [pasta_do_codigo]
    (padrao: deptry-antes.txt e a pasta atual)

So le arquivos: nao instala, nao remove e nao altera nada.
Nao depende de nomes fixos: le os suspeitos da saida do deptry e descobre
os nomes de import, os comandos e os extras nos metadados instalados.
"""
import ast
import glob
import json
import os
import re
import shutil
import subprocess
import sys
from importlib import metadata

try:
    from packaging.requirements import InvalidRequirement, Requirement
except ImportError:
    try:  # o pip traz uma copia
        from pip._vendor.packaging.requirements import InvalidRequirement, Requirement
    except ImportError:  # ambiente sem pip: usa a copia que veio com o deptry
        sys.path.append(os.environ.get("TRIAGEM_FERRAMENTAS", ""))
        from packaging.requirements import InvalidRequirement, Requirement

PASTAS_IGNORADAS = {
    "node_modules", "__pycache__", "site-packages", "dist-packages", "venv", "env",
    "wandb", "mlruns", "build", "dist", "htmlcov", "triagem-deptry",
}
EXTENSOES = {
    ".py", ".pyi", ".ipynb", ".sh", ".bash", ".yml", ".yaml", ".toml", ".cfg", ".ini",
    ".json", ".conf", ".service", ".j2", ".tpl", ".env", ".mk", ".html", ".jinja",
}
DOCUMENTACAO = {".md", ".rst"}
NOMES_SEM_EXTENSAO = re.compile(r"^(Dockerfile|Containerfile|Makefile|Procfile|\.env)", re.I)
ARQUIVOS_IGNORADOS = re.compile(r"^(requirements|constraints|deptry|triagem_).*|.*\.lock$|^package-lock\.json$", re.I)
TAMANHO_MAXIMO = 1_000_000
EXTENSOES_DE_DADOS = {".json", ".html"}  # podem ser milhares num dataset
MAX_DADOS_POR_PASTA = 200
MAX_BYTES_LIDOS = 200_000_000
EXTRA_DE_DESENVOLVIMENTO = re.compile(
    r"(^|[-_.])(dev|develop|development|tests?|testing|docs?|documentation|lint|linting|quality|"
    r"typing|types|mypy|style|benchmarks?|ci|build|release|examples?|tutorials?|check|cover|enabler)([-_.]|$)", re.I)
SEM_ANALISE = {"pip", "setuptools", "wheel", "distribute"}
FERRAMENTAS = {"deptry", "ruff", "uv", "requirements-parser"}
GRUPOS_DE_COMANDO = {"console_scripts", "gui_scripts"}
ARQUIVO_DE_TESTE = re.compile(r"(^|/)(tests?/|test_[^/]*\.py|conftest\.py|[^/]*_test\.py)")
NOMES_GENERICOS = {"test", "tests", "docs", "doc", "examples", "example", "src", "scripts", "benchmarks", "tools",
                   "requirements", "config", "utils", "common", "core", "data", "models", "app", "setup", "version"}
MAX_OCORRENCIAS = 4
# Opcionais que outra biblioteca abre por baixo quando o codigo usa certo recurso.
SINAIS_DE_USO = {
    "pyarrow": r"\b(?:read|to)_(?:parquet|feather|orc)\b", "fastparquet": r"\b(?:read|to)_parquet\b",
    "openpyxl": r"\b(?:read_excel|to_excel|ExcelWriter|ExcelFile)\b", "xlsxwriter": r"\b(?:to_excel|ExcelWriter)\b",
    "xlrd": r"\b(?:read_excel|ExcelFile)\b", "lxml": r"\b(?:BeautifulSoup\(|read_html\b|read_xml\b|to_xml\b)",
    "html5lib": r"\bread_html\b", "tabulate": r"\bto_markdown\b", "tables": r"\b(?:read_hdf|to_hdf|HDFStore)\b",
    "sqlalchemy": r"\b(?:read_sql\w*|to_sql)\b", "matplotlib": r"\.(?:plot|hist|boxplot)\b", "jinja2": r"\.style\b",
    "accelerate": r"\b(?:device_map|low_cpu_mem_usage|TrainingArguments|Trainer)\b",
    "sentencepiece": r"\b(?:\w*(?:T5|Llama|XLMRoberta|Albert|MBart|Marian|Pegasus|NLLB|Nllb)\w*Tokenizer\w*|use_fast\s*=\s*False)\b",
    "einops": r"\btrust_remote_code\b", "python-multipart": r"\b(?:UploadFile|Form\(|File\()", "email-validator": r"\bEmailStr\b",
    "soundfile": r"\b(?:torchaudio\.load|Audio\()", "bottleneck": r"\.rolling\(|\bnan(?:mean|median|std)\b|\.median\(",
}


def normaliza(nome):
    return re.sub(r"[-_.]+", "-", nome).lower()


def le_suspeitos(caminho):
    """Devolve (suspeitos na grafia original, nome do arquivo de requisitos)."""
    texto = re.sub(r"\x1b\[[0-9;]*m", "", open(caminho, encoding="utf-8", errors="replace").read())
    achados = re.findall(r"^(.*?):(?:\d+:\d+:)?\s*DEP002 '([^']+)'", texto, re.M)
    return list(dict.fromkeys(n for _, n in achados)), (achados[0][0].strip() if achados else None)


def le_requisitos(caminho):
    nomes = set()
    if caminho and os.path.isfile(caminho) and not caminho.endswith(".toml"):
        for linha in open(caminho, encoding="utf-8", errors="replace"):
            m = re.match(r"\s*([A-Za-z0-9][A-Za-z0-9._-]*)", linha)
            if m:
                nomes.add(normaliza(m.group(1)))
    return nomes


def instalados():
    dists = {}
    for d in metadata.distributions():  # percorre todo o sys.path, nao uma pasta so
        nome = d.metadata["Name"]
        if nome:
            dists.setdefault(normaliza(nome), d)
    return dists


def nomes_de_import(dist):
    nomes = set((dist.read_text("top_level.txt") or "").split())
    if not nomes:
        for arq in dist.files or []:
            partes = arq.parts
            if partes[0].endswith((".dist-info", ".egg-info", ".data")) or partes[0] in ("..", "__pycache__"):
                continue
            if len(partes) > 1:
                nomes.add(partes[0])
            elif arq.suffix in (".py", ".so", ".pyd"):
                nomes.add(partes[0].split(".")[0])
    nomes = {n.split("/")[0] for n in nomes}
    return {n for n in nomes if n.isidentifier() and not n.startswith("_") and n.lower() not in NOMES_GENERICOS}


def relacoes(dists, extras_pedidos=None):
    """Quem exige e quem usa como opcional, ja avaliando Python e plataforma."""
    pedidos = {}
    for pai, d in dists.items():
        pedidos[pai] = []
        for linha in d.requires or []:
            try:
                pedidos[pai].append(Requirement(linha))
            except InvalidRequirement:
                continue

    def vale(r, extra):
        return r.marker is None or r.marker.evaluate({"extra": extra})

    # Extras pedidos por outra dependencia contam como exigencia. Ex.: o torch pede
    # cuda-toolkit[cublas], e por isso exige nvidia-cublas.
    ativos = {n: {""} | set((extras_pedidos or {}).get(n, ())) for n in dists}
    fila = list(dists)
    while fila:
        pai = fila.pop()
        for r in pedidos[pai]:
            filho = normaliza(r.name)
            if filho in dists and r.extras and any(vale(r, e) for e in ativos[pai]):
                novos = set(r.extras) - ativos[filho]
                if novos:
                    ativos[filho] |= novos
                    fila.append(filho)

    exige, opcional = {}, {}
    for pai, d in dists.items():
        extras = d.metadata.get_all("Provides-Extra") or []
        for r in pedidos[pai]:
            filho = normaliza(r.name)
            if filho == pai:
                continue
            if any(vale(r, e) for e in ativos[pai]):
                exige.setdefault(filho, set()).add(pai)
                continue
            for e in extras:
                if vale(r, e):
                    opcional.setdefault(filho, {}).setdefault(pai, set()).add(e)
    return exige, opcional


def arquivos(raiz):
    for pasta, subs, nomes in os.walk(raiz):
        subs[:] = [s for s in subs if s not in PASTAS_IGNORADAS
                   and (not s.startswith(".") or s in (".github", ".devcontainer"))
                   and not os.path.exists(os.path.join(pasta, s, "pyvenv.cfg"))]
        dados = 0
        for n in sorted(nomes):
            if ARQUIVOS_IGNORADOS.match(n) and (not n.endswith(".py") or n == "triagem_deptry.py"):
                continue
            if os.path.splitext(n)[1].lower() in EXTENSOES_DE_DADOS:
                dados += 1
                if dados > MAX_DADOS_POR_PASTA:
                    continue
            if os.path.splitext(n)[1].lower() in EXTENSOES | DOCUMENTACAO or NOMES_SEM_EXTENSAO.match(n):
                caminho = os.path.join(pasta, n)
                try:
                    if os.path.getsize(caminho) <= TAMANHO_MAXIMO:
                        yield os.path.relpath(caminho, raiz), open(caminho, encoding="utf-8", errors="replace").read()
                except OSError:
                    continue


def mostra(caminho, linha):
    """Nunca exibe conteudo de .env; nos demais, esconde valores que parecem segredo."""
    if os.path.basename(caminho).lower().startswith(".env") or caminho.lower().endswith(".env"):
        return "(conteudo oculto)"
    linha = re.sub(r"://[^/\s@]+@", "://***@", linha.strip())
    linha = re.sub(r"(?i)((?:password|passwd|senha|secret|token|api_?key|access_?key)[\w-]*[\"']?\s*[:=]\s*)\S+", r"\1***", linha)
    return linha[:110]


def linhas_de_texto_solto(texto):
    """Linhas de docstrings e de codigo 'comentado' com aspas triplas: nao sao uso."""
    try:
        arvore = ast.parse(texto)
    except (SyntaxError, ValueError, RecursionError):
        return set()
    return {i for no in ast.walk(arvore) if isinstance(no, ast.Expr) and isinstance(no.value, ast.Constant) and isinstance(no.value.value, str)
            for i in range(no.lineno, no.end_lineno + 1)}


def ocorrencias(termos, textos):
    padrao = re.compile(r"(?<![\w-])(?:" + "|".join(re.escape(t) for t in sorted(termos, key=len, reverse=True)) + r")(?![\w-])", re.I)
    forte, fraca = [], []
    for caminho, texto in textos:
        if not padrao.search(texto):
            continue
        documento = os.path.splitext(caminho)[1].lower() in DOCUMENTACAO
        soltas = linhas_de_texto_solto(texto) if caminho.endswith(".py") else set()
        for n, linha in enumerate(texto.splitlines(), 1):
            m = padrao.search(linha)
            if m:
                comentario = "#" in linha[:m.start()] and not caminho.endswith((".html", ".json", ".ipynb"))
                (fraca if comentario or documento or n in soltas else forte).append(f"{caminho}:{n}: {mostra(caminho, linha)}")
    return forte, fraca


# ------------------------------------------------------------------ GPU / CUDA
NOME_DE_GPU = re.compile(r"^(nvidia|cuda|cudf|cuml|cugraph|cupy|rapids)-|-cu\d{2,3}$|-cuda\d*x?$|[-_]gpu$", re.I)
ARQUIVO_DE_GPU = re.compile(r"(cuda|cublas|cudnn|cudart)[^/]*\.so", re.I)
FAMILIA_TORCH = {"torch", "torchvision", "torchaudio"}
# Driver minimo por familia (NVIDIA, CUDA Compatibility, tabela de minor version).
DRIVER_MINIMO = {11: 450, 12: 525, 13: 580}


def executa(*comando):
    if not shutil.which(comando[0]):
        return ""
    try:
        r = subprocess.run(comando, capture_output=True, text=True, timeout=20)
        return r.stdout if r.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        return ""


def driver_do_container():
    """(versao do driver, CUDA maximo aceito, placas). So consulta; nao aloca GPU."""
    smi = shutil.which("nvidia-smi") or "/usr/lib/wsl/lib/nvidia-smi"
    linhas = executa(smi, "--query-gpu=driver_version,name", "--format=csv,noheader").strip().splitlines()
    pares = [[x.strip() for x in linha.split(",", 1)] for linha in linhas if "," in linha]
    if pares:
        m = re.search(r"CUDA[\w ]*Version\s*:\s*([\d.]+)", executa(smi))
        return pares[0][0], m.group(1) if m else None, [p[1] for p in pares]
    try:  # imagem sem nvidia-smi, mas com o driver montado
        import ctypes
        v = ctypes.c_int()
        if ctypes.CDLL("libcuda.so.1").cuDriverGetVersion(ctypes.byref(v)) == 0:
            return "?", f"{v.value // 1000}.{v.value % 1000 // 10}", []
    except (OSError, AttributeError, ImportError):
        pass
    return None, None, []


def toolkit_da_imagem():
    """Versao do CUDA instalado na imagem (fora do pip), ou None."""
    casa = os.environ.get("CUDA_HOME") or os.environ.get("CUDA_PATH") or "/usr/local/cuda"
    try:
        with open(os.path.join(casa, "version.json"), encoding="utf-8") as f:
            return json.load(f)["cuda"]["version"]
    except (OSError, ValueError, KeyError, TypeError):
        pass
    m = re.search(r"release ([\d.]+)", executa("nvcc", "--version") or executa(os.path.join(casa, "bin", "nvcc"), "--version"))
    if m:
        return m.group(1)
    if re.match(r"\d+\.\d+", os.environ.get("CUDA_VERSION", "")):
        return os.environ["CUDA_VERSION"]
    achados = glob.glob("/usr/local/cuda-[0-9]*") + glob.glob(casa + "/lib64/libcudart.so.[0-9]*") + glob.glob("/usr/lib/*/libcudart.so.[0-9]*")
    versoes = [re.search(r"(?:cuda-|\.so\.)([\d.]+)$", a) for a in achados]
    versoes = sorted((v.group(1) for v in versoes if v), key=len)
    return versoes[-1] if versoes else None


def cuda_do_pacote(n, d):
    """Versao de CUDA que o pacote usa, lida de arquivos; None se nao der para saber."""
    if n == "torch":  # version.py e texto: nao importa o torch
        try:
            with open(d.locate_file("torch/version.py"), encoding="utf-8") as f:
                m = re.search(r"^cuda\b[^=]*=\s*['\"]([\d.]+)", f.read(), re.M)
                if m:
                    return m.group(1)
        except OSError:
            pass
    m = re.search(r"\+(?:.*?)cu(\d{2})(\d)", d.version)
    if m:
        return f"{m.group(1)}.{m.group(2)}"
    m = re.search(r"cuda(\d{2})x?$|-cu(\d{2})\d?$", n)
    if m:
        return m.group(1) or m.group(2)
    return None


def analisa_gpu(dists, declarados):
    """Bibliotecas de GPU do ambiente: nome -> versao de CUDA (ou None)."""
    libs = {}
    for n in declarados & set(dists):
        d = dists[n]
        if n in FAMILIA_TORCH and re.search(r"\+cpu$", d.version):
            continue
        if NOME_DE_GPU.search(n) or re.search(r"\+.*cu\d{2,3}", d.version) or any(ARQUIVO_DE_GPU.search(str(a)) for a in d.files or []):
            libs[n] = cuda_do_pacote(n, d)
    return libs


def relata_gpu(libs, dists, transitivas):
    driver, maximo, placas = driver_do_container()
    toolkit = toolkit_da_imagem()
    if not libs and not driver and not toolkit:
        print("\n=== GPU / CUDA ===\n  nenhum sinal de GPU: nem driver, nem CUDA na imagem, nem bibliotecas")
        return False
    print("\n=== GPU / CUDA ===")
    if driver:
        print(f"  driver NVIDIA visto pelo container: {driver}" + (f", aceita ate CUDA {maximo}" if maximo else "") + (f" | {len(placas)} placa(s): {placas[0]}" if placas else ""))
    else:
        print("  driver NVIDIA visto pelo container: NAO")
    print(f"  CUDA instalado na imagem: {toolkit or 'nenhum'}")
    diretas = sorted(n for n in libs if n not in transitivas)
    print(f"  bibliotecas de GPU no Python: {len(libs)} ({len(diretas)} diretas, {len(libs) - len(diretas)} trazidas por elas)")
    for n in diretas:
        print(f"    {n}=={dists[n].version}" + (f"  [CUDA {libs[n]}]" if libs[n] else ""))
    avisos = []
    if libs and not driver:
        if os.path.exists("/proc/driver/nvidia/version"):
            avisos.append("o servidor tem driver NVIDIA, mas este container nao recebe a GPU. Confira 'gpus' ou 'deploy.resources' no compose.")
        else:
            avisos.append("ha bibliotecas de GPU, mas nenhum driver visivel. Rode no servidor que tem a GPU para confirmar.")
    if driver and not libs:
        avisos.append("o container ve a GPU, mas nenhuma biblioteca Python instalada usa CUDA." + (" O torch instalado e a versao de CPU." if "torch" in dists else ""))
    familias = {}
    for n, v in sorted(libs.items(), key=lambda x: (x[0] in transitivas, x[0] != "torch", x[0])):
        if v:
            familias.setdefault(int(v.split(".")[0]), []).append(n)
    numero = int(driver.split(".")[0]) if driver and driver[0].isdigit() else None
    for f, nomes in sorted(familias.items()):
        minimo = DRIVER_MINIMO.get(f)
        baixo = (minimo and numero and numero < minimo) or (not numero and maximo and int(maximo.split(".")[0]) < f)
        if baixo:
            avisos.append(f"{', '.join(nomes[:3])} usa CUDA {f}, que pede driver {minimo or '?'} ou mais novo; " + (f"o visto e {driver}." if numero else f"o visto aceita so ate CUDA {maximo}."))
    if len(familias) > 1:
        avisos.append("bibliotecas de familias diferentes de CUDA convivem: " + "; ".join(f"CUDA {f}: {', '.join(x[:3])}" for f, x in sorted(familias.items())) + ". Pode ser intencional; confira.")
    if toolkit:
        fora = [n for n in diretas if n not in FAMILIA_TORCH and libs[n] and libs[n].split(".")[0] != toolkit.split(".")[0]]
        if fora:
            avisos.append(f"{', '.join(fora)} nao combina com o CUDA {toolkit} da imagem.")
    for a in avisos:
        print(f"  ATENCAO: {a}")
    return bool(driver or toolkit)


def le_original(caminho, visitados=None):
    """Le o requirements original e devolve (opcoes, itens, avulsas, extras, travas).

    itens: nome normalizado -> linha para o .in, com extras, faixas de versao,
    URL e condicoes. A trava '==' vai separada, em travas.
    """
    opcoes, itens, avulsas, extras, travas = [], {}, [], {}, {}
    visitados = visitados if visitados is not None else set()
    real = os.path.realpath(caminho)
    if real in visitados or not os.path.isfile(caminho):
        return opcoes, itens, avulsas, extras, travas
    visitados.add(real)
    texto = open(caminho, encoding="utf-8-sig", errors="replace").read()
    for linha in re.sub(r"\\\r?\n", " ", texto).splitlines():
        linha = re.sub(r"(^|\s)#.*$", "", linha).strip()
        linha = re.sub(r"\s--hash[= ]\S+", "", linha).strip()
        if not linha:
            continue
        m = re.match(r"(?:-r|--requirement)[ =]?\s*(\S+)", linha)
        if m:
            o, i, a, e, tr = le_original(os.path.join(os.path.dirname(caminho), m.group(1)), visitados)
            opcoes += [x for x in o if x not in opcoes]
            itens = {**i, **itens}
            avulsas += a
            extras = {**e, **extras}
            travas = {**tr, **travas}
        elif re.match(r"(-i|--index-url|--extra-index-url|-f|--find-links)\b", linha):
            if linha not in opcoes:
                opcoes.append(linha)
        elif linha.startswith("-e") or linha.startswith("--editable"):
            avulsas.append(linha)
        elif linha.startswith("-"):
            continue  # demais opcoes (ex.: -c, --trusted-host) nao vao para o .in
        else:
            try:
                r = Requirement(linha)
            except InvalidRequirement:
                avulsas.append(linha)  # caminho local ou URL direta
                continue
            n = normaliza(r.name)
            nome = r.name + (f"[{','.join(sorted(r.extras))}]" if r.extras else "")
            exatas = [e.version for e in r.specifier if e.operator in ("==", "===") and not e.version.endswith(".*")]
            travas.pop(n, None)
            if exatas:
                travas[n] = exatas[0]
            itens[n] = {"nome": nome, "url": r.url, "marca": f" ; {r.marker}" if r.marker else "",
                        "faixa": "" if exatas else str(r.specifier)}
            extras[normaliza(r.name)] = {normaliza(e) for e in r.extras}
    return opcoes, itens, avulsas, extras, travas


def mesma_versao(a, b):
    """Compara sem a parte local: 2.5.1 e 2.5.1+cu121 sao a mesma trava."""
    return a == b or a == b.split("+")[0]


def versao_so_da_imagem(versao):
    """Ex.: 2.6.0a0+ecf3bae40a.nv25.1, das imagens da NVIDIA: nao existe em indice nenhum."""
    local = versao.partition("+")[2]
    return bool(local) and not re.fullmatch(r"(pt\d+)?(cu\d+|cpu|rocm[\d.]+)", local)


def escreve_sugestao(destino, lido, grupos, transitivas, dists):
    """Escreve o requirements.in sugerido. Linha com '# ' na frente = fica de fora."""
    opcoes, itens, avulsas, _, travas = lido
    tem_original = bool(itens)
    divergentes = set()
    # Pacotes que ja vem prontos na imagem base, com versao que nenhum indice publica.
    da_imagem = {n for _, _, _, nomes in grupos for n in nomes
                 if versao_so_da_imagem(dists[n].version) and not (itens.get(n) or {}).get("url")}
    grupos = [(c, t, a, {n: v for n, v in nomes.items() if n not in da_imagem}) for c, t, a, nomes in grupos]

    def linha(n, nota=""):
        """Nome, extras e condicoes do original + a versao que esta rodando hoje."""
        i = itens.get(n) or {"nome": dists[n].metadata["Name"], "url": None, "marca": ""}
        notas = [nota] if nota else []
        if i["url"] and not i["url"].startswith("file:"):
            texto = f"{i['nome']} @ {i['url']}{i['marca']}"
        else:
            texto = f"{i['nome']}=={dists[n].version}{i['marca']}"
            if i["url"]:
                notas.append("instalada de um arquivo local: confira a origem")
        if travas.get(n) and not mesma_versao(travas[n], dists[n].version):
            notas.append(f"o requirements original pedia {travas[n]}")
            divergentes.add(n)
        if tem_original and n not in itens:
            notas.append("nao estava no requirements.txt")
        return texto, "; ".join(notas)

    saida = [
        "# Sugestao gerada por triagem_deptry.sh. Nos grupos 3 e 4, tire o # so do que voce usa.",
        "# Linha ativa = fica.  Linha com '# ' na frente = sai.",
        f"# Versoes: as que estao instaladas e funcionando hoje, com Python {sys.version.split()[0]}.",
    ]
    if opcoes:
        saida += ["", "# Indices de pacotes, copiados do original"] + opcoes
    for tag in sorted({dists[n].version.split("+")[1] for n in FAMILIA_TORCH & set(dists) if re.search(r"\+(cu\d+|cpu)$", dists[n].version)}):
        if not any("download.pytorch.org" in o for o in opcoes):
            saida += ["", f"# Acrescentado: o original nao dizia de onde vem o torch +{tag}, e ele nao esta no PyPI",
                      f"--extra-index-url https://download.pytorch.org/whl/{tag}"]
    if avulsas:
        saida += ["", "# Instaladas por caminho ou URL: copiadas do original, sem analise"] + avulsas
    contagem = {}
    de_fora = []
    for chave, titulo, ativa, nomes in grupos:
        if not ativa and tem_original:  # so faz sentido tirar o que estava la
            de_fora += [n for n in nomes if n not in itens]
            nomes = {n: v for n, v in nomes.items() if n in itens}
        contagem[chave] = len(nomes)
        if not nomes:
            continue
        saida += ["", f"# --- {titulo}"]
        largura = min(45, max(len(linha(n)[0]) for n in nomes))
        for n in sorted(nomes):
            texto, nota = linha(n, nomes[n])
            saida.append(("" if ativa else "# ") + (f"{texto:<{largura}}  # {nota}" if nota else texto))
    cobertos = set().union(*(set(nomes) for _, _, _, nomes in grupos)) if grupos else set()
    voltam = sorted(n for n in itens if n not in cobertos and n in transitivas)
    sumidas = sorted(n for n in itens if n not in cobertos and n not in transitivas and n not in SEM_ANALISE)
    if da_imagem:
        saida += ["", "# --- JA VEM NA IMAGEM BASE, com versao propria dela: nao declare. A linha abaixo e lida pelo --gerar",
                  "#imagem-base: " + " ".join(sorted(da_imagem))]
    if voltam:
        saida += ["", f"# {len(voltam)} do original sao dependencias de outras: voltam sozinhas na compilacao, se preciso."]
    if de_fora:
        saida += ["", f"# {len(de_fora)} sem indicio nunca estiveram no original (vem do Dockerfile, da imagem base ou de instalacao manual):",
                  "#   " + ", ".join(sorted(de_fora))]
    if sumidas:
        saida += ["", "# --- ESTAVAM NO ORIGINAL, MAS NAO ESTAO INSTALADAS neste ambiente. Tire o # se precisar"]
        for n in sumidas:
            i = itens[n]
            versao = f" @ {i['url']}" if i["url"] else (f"=={travas[n]}" if n in travas else i["faixa"])
            saida.append(f"# {i['nome']}{versao}{i['marca']}")
    with open(destino, "w", encoding="utf-8") as f:
        f.write("\n".join(saida) + "\n")
    return contagem, len(itens), len(voltam), len(sumidas), len(avulsas), sorted(divergentes), sorted(da_imagem)


def sinal_de_uso(n, imports, pais, dists, codigo):
    """Uma opcional que o codigo usa sem importar: por um recurso conhecido, ou por um modulo do pai que a importa."""
    if n in SINAIS_DE_USO:
        for caminho, texto in codigo:
            soltas = None
            for m in re.finditer(SINAIS_DE_USO[n], texto):
                linha = texto.count("\n", 0, m.start()) + 1
                inicio = texto.rfind("\n", 0, m.start()) + 1
                if soltas is None:
                    soltas = linhas_de_texto_solto(texto)
                if "#" not in texto[inicio:m.start()] and linha not in soltas:
                    return f"o codigo usa {m.group(0).strip('.(')} em {caminho}:{linha}"
    importa = re.compile(r"^\s*(?:from|import)\s+(?:" + "|".join(map(re.escape, sorted(imports))) + r")\b", re.M) if imports else None
    for pai in sorted(pais):
        topos = nomes_de_import(dists[pai])
        # Modulos internos do pai que o projeto importa, como django_tables2.export.
        usados = {(m, c) for c, texto in codigo for m in re.findall(r"^\s*(?:from|import)\s+([\w.]+\.[\w.]+)", texto, re.M) if m.split(".")[0] in topos}
        for modulo, caminho in sorted(usados) if importa else []:
            pasta = modulo.replace(".", "/")
            for arq in dists[pai].files or []:
                if str(arq) == pasta + ".py" or str(arq).startswith(pasta + "/") and str(arq).endswith(".py"):
                    try:
                        with open(dists[pai].locate_file(arq), encoding="utf-8", errors="replace") as f:
                            if importa.search(f.read()):
                                return f"{modulo}, importado em {caminho}, a utiliza"
                    except OSError:
                        continue
    return ""


def main():
    saida = sys.argv[1] if len(sys.argv) > 1 else "deptry-antes.txt"
    raiz = sys.argv[2] if len(sys.argv) > 2 else "."
    if not os.path.isfile(saida):
        sys.exit(f"Nao encontrei '{saida}' em {os.getcwd()}. Rode o deptry antes, nesta mesma pasta.")
    suspeitos, arq_req = le_suspeitos(saida)
    arq_req = arq_req or os.environ.get("TRIAGEM_LISTA")

    dists = instalados()
    declarados = le_requisitos(arq_req) or (set(dists) - FERRAMENTAS)
    exige, opcional = relacoes(dists)
    ausentes = [s for s in suspeitos if normaliza(s) not in dists]
    transitivas, raizes = [], []
    for s in suspeitos:
        n = normaliza(s)
        if n in dists:
            pais = (exige.get(n, set()) & declarados) - FERRAMENTAS
            (transitivas if pais else raizes).append(s)
    textos, lidos = [], 0
    for caminho, texto in arquivos(raiz):
        textos.append((caminho, texto))
        lidos += len(texto)
        if lidos > MAX_BYTES_LIDOS:
            print("ATENCAO: projeto muito grande; a busca de indicios parou em 200 MB e pode estar incompleta.")
            break

    print(f"Python {sys.version.split()[0]} | {len(declarados)} pacotes no ambiente | {len(textos)} arquivos lidos em {os.path.abspath(raiz)}")
    print(f"{len(suspeitos)} suspeitos: {len(raizes)} raizes, {len(transitivas)} transitivas, {len(ausentes)} nao instalados aqui")
    if len(ausentes) > len(suspeitos) / 3:
        print("ATENCAO: muitos suspeitos nao estao instalados. Voce esta no container certo?")
    if arq_req and arq_req.endswith(".toml"):
        print(f"ATENCAO: o deptry leu '{arq_req}' e ignorou o seu requirements. Rode-o com --config apontando para um .toml vazio.")
    pulados = re.findall(r"Skipping processing of (\S+)", open(saida, encoding="utf-8", errors="replace").read())
    if pulados:
        print(f"ATENCAO: o deptry nao conseguiu ler {len(pulados)} arquivo(s); os imports deles nao contaram: {', '.join(pulados[:5])}")
    if not textos:
        print("ATENCAO: nenhum arquivo lido. Confira a pasta do projeto.")

    def fecho(nomes):
        """Tudo que esses pacotes trazem junto."""
        vistos, fila = set(), list(nomes)
        while fila:
            n = fila.pop()
            if n not in vistos:
                vistos.add(n)
                fila += [f for f, pais in exige.items() if n in pais]
        return vistos

    def analisa(s):
        n, d = normaliza(s), dists[normaliza(s)]
        imports = nomes_de_import(d)
        comandos = {e.name for e in d.entry_points if e.group in GRUPOS_DE_COMANDO}
        plugins = sorted({e.group for e in d.entry_points if e.group not in GRUPOS_DE_COMANDO
                          and not any(e.group.lower().startswith(i.lower()) for i in imports)})
        forte, fraca = ocorrencias({s, n, n.replace("-", "_")} | imports | comandos, textos)
        opc = {}
        for pai, extras in opcional.get(n, {}).items():
            uteis = sorted(e for e in extras if not EXTRA_DE_DESENVOLVIMENTO.search(e))
            if uteis and pai in declarados:
                opc[pai] = uteis
        titulo = f"{s}  [import: {', '.join(sorted(imports)[:4]) or '-'} | comandos: {', '.join(sorted(comandos)[:4]) or '-'}]"
        return {"titulo": titulo, "plugins": plugins, "forte": forte, "fraca": fraca, "opc": opc}

    libs_gpu = analisa_gpu(dists, declarados)
    gpu_vista = relata_gpu(libs_gpu, dists, {normaliza(x) for x in transitivas})

    # Em uso = o que o codigo importa + o que tem indicio proprio + o que esses trazem.
    # Ser opcional de um pacote so conta se esse pacote tambem estiver em uso.
    fichas = {normaliza(s): analisa(s) for s in raizes + transitivas}
    nomes_raizes = {normaliza(s) for s in raizes}
    vivos = fecho(declarados - {normaliza(s) for s in suspeitos})
    codigo = [(c, x) for c, x in textos if c.endswith(".py")]
    citadas = {}  # transitivas que perderiam todos os pais, mas aparecem no projeto
    mudou = True
    while mudou:
        mudou = False
        for n in sorted(fichas, key=lambda x: x not in nomes_raizes):  # raizes primeiro
            f = fichas[n]
            if n in vivos:
                continue
            # Ser opcional de outra nao basta: so fica se houver sinal de que o recurso e usado.
            if not f["forte"] and n in nomes_raizes and set(f["opc"]) & vivos and "sinal" not in f:
                f["sinal"] = sinal_de_uso(n, nomes_de_import(dists[n]), set(f["opc"]) & vivos, dists, codigo)
            if f["forte"] or f.get("sinal") or (n in nomes_raizes and n in libs_gpu):
                vivos |= fecho({n})
                if n not in nomes_raizes:
                    citadas[n] = f
                mudou = True
                break

    def imprime(f):
        print(f"\n{f['titulo']}")
        for pai, extras in sorted(f["opc"].items()):
            if pai in vivos:
                print(f"    opcional de {pai}, extra: {', '.join(extras[:4])}")
        if normaliza(f["titulo"].split("  [")[0]) in libs_gpu:
            print("    biblioteca de GPU/CUDA: outra pode carrega-la em execucao, sem import")
        if f["plugins"]:
            print(f"    registra plugin em: {', '.join(f['plugins'][:4])}")
        if f.get("sinal"):
            print(f"    {f['sinal']}")
        for linha in f["forte"][:MAX_OCORRENCIAS]:
            print(f"    {linha}")
        if len(f["forte"]) > MAX_OCORRENCIAS:
            print(f"    ... e mais {len(f['forte']) - MAX_OCORRENCIAS} ocorrencias")
        if f["fraca"]:
            print(f"    so citada em comentario/documentacao: {f['fraca'][0]}")

    com = [f for n, f in fichas.items() if n in nomes_raizes and n in vivos]
    so_opcionais = {n for n, f in fichas.items() if n in nomes_raizes and n not in vivos and (set(f["opc"]) & vivos or f["plugins"])}
    sem = [f for n, f in fichas.items() if n in nomes_raizes and n not in vivos and n not in so_opcionais]
    print(f"\n=== COM INDICIO DE USO: conferir antes de decidir ({len(com)}) ===")
    for f in com:
        imprime(f)
    if citadas:
        print(f"\n=== TRANSITIVAS CITADAS NO PROJETO: declare se o uso for real ({len(citadas)}) ===")
        for f in citadas.values():
            imprime(f)
    print(f"\n=== SO OPCIONAIS: ninguem exige, e nao ha sinal de uso ({len(so_opcionais)}) ===")
    for n in sorted(so_opcionais):
        imprime(fichas[n])
    print(f"\n=== SEM INDICIO: candidatas a sair, sujeitas ao teste final ({len(sem)}) ===")
    for f in sem:
        print(f"  {f['titulo']}")
        if f["fraca"]:
            print(f"    so citada em comentario/documentacao: {f['fraca'][0]}")
    print(f"\n=== TRANSITIVAS: nao declare; entram ou saem com quem as exige ({len(transitivas) - len(citadas)}) ===")
    print("  " + (", ".join(t for t in transitivas if normaliza(t) not in citadas) or "-"))
    usados = sorted(declarados - {normaliza(s) for s in suspeitos})
    print(f"\n=== IMPORTADAS NO CODIGO ({len(usados)}) ===")
    print("  " + (", ".join(usados) or "-"))
    if ausentes:
        print(f"\n=== NAO INSTALADAS AQUI ({len(ausentes)}) ===\n  " + ", ".join(ausentes))

    destino = os.environ.get("TRIAGEM_SUGESTAO")
    if not destino:
        return

    original = os.environ.get("TRIAGEM_REQUISITOS")
    lido = le_original(original) if original else ([], {}, [], {}, {})
    _, itens, _, extras_pedidos, _ = lido

    def vem_por_extra(n, f):
        """Ex.: uvloop, quando o original pede uvicorn[standard]."""
        return n not in itens and any({normaliza(e) for e in ex} & extras_pedidos.get(p, set()) for p, ex in f["opc"].items())

    def nota_citada(f):
        locais = [":".join(o.split(":", 2)[:2]) for o in f["forte"]]
        # O indicio mais util primeiro: codigo e execucao antes de configuracao.
        locais.sort(key=lambda x: not re.search(r"(\.py|\.sh|Dockerfile[^/]*|compose[^/]*\.ya?ml):", x))
        if locais and all(ARQUIVO_DE_TESTE.search(x) for x in locais):
            return f"so em testes ({locais[0]}): considere requirements-dev.in"
        fora = next((x for x in locais if not ARQUIVO_DE_TESTE.search(x)), None)
        return f"citada em {fora}" if fora else f["sinal"]

    def nota_opcional(f):
        pais = sorted(p for p in f["opc"] if p in vivos)[:3]
        return "opcional de " + ", ".join(pais) if pais else f"registra plugin em {', '.join(f['plugins'][:2])}"

    def nota_gpu(n):
        return f"CUDA {libs_gpu[n]}" if libs_gpu.get(n) else "GPU"

    so_mortas = {}
    if os.path.isfile(os.environ.get("TRIAGEM_IMPORTS", "")):
        with open(os.environ["TRIAGEM_IMPORTS"], encoding="utf-8") as f:
            so_mortas = json.load(f)["so_mortas"]

    def so_o_import(n, onde):
        """O unico indicio da biblioteca sao os proprios imports sem uso?"""
        f = fichas.get(n)
        return n in usados or (n in nomes_raizes and f["forte"] and not f["plugins"]
                               and all(":".join(o.split(":", 2)[:2]) in onde for o in f["forte"]))

    so_mortas = {n: onde for n, onde in so_mortas.items() if so_o_import(n, onde)}
    vivas = {n: f for n, f in fichas.items() if n in nomes_raizes and n in vivos and n not in so_mortas}
    fortes = {n: nota_citada(f) for n, f in vivas.items() if f["forte"] or f.get("sinal")}
    fortes.update({n: nota_citada(f) for n, f in citadas.items() if n not in so_mortas})
    grupos = [
        ("importadas", "1. IMPORTADAS NO CODIGO: ficam", True, {n: nota_gpu(n) if n in libs_gpu else "" for n in usados if n not in so_mortas}),
        ("so_mortas", "1b. IMPORTADAS, MAS SEM USO: ficam ate voce tirar o import. Depois rode a triagem de novo", True,
         {n: "sem uso em " + ", ".join(onde[:2]) + (f" e mais {len(onde) - 2}" if len(onde) > 2 else "") for n, onde in so_mortas.items()}),
        ("citadas", "2. CITADAS NO PROJETO: ficam", True, fortes),
        ("opcionais", "3. SO OPCIONAIS: fora, porque ninguem exige. Tire o # se voce usa o recurso", False,
         {n: nota_opcional(fichas[n]) for n in so_opcionais if n not in so_mortas and not vem_por_extra(n, fichas[n])}),
        ("gpu", "GPU/CUDA SEM IMPORT: ficam, porque outras podem carrega-las em execucao" if gpu_vista else
         "GPU/CUDA SEM IMPORT: ficam por seguranca. A GPU NAO foi vista aqui; se o sistema roda so em CPU, ponha #", True,
         {n: nota_gpu(n) for n in vivas if n in libs_gpu and n not in fortes}),
        ("sem", "4. SEM INDICIO: fora. Tire o # das que quiser manter", False,
         {n: "" for n in fichas if n in nomes_raizes and n not in vivos and n not in so_opcionais and n not in so_mortas}),
    ]
    c, orig, voltam, sumidas, avulsas, divergentes, da_imagem = escreve_sugestao(
        destino, lido, grupos, {normaliza(x) for x in transitivas}, dists)
    print("\n=== SUGESTAO DE requirements.in ===")
    print(f"  ativas: {c['importadas']} importadas" + (f" + {c['so_mortas']} importadas sem uso" if c["so_mortas"] else "") + f" + {c['citadas']} citadas"
          + (f" + {c['gpu']} de GPU sem import" if c["gpu"] else ""))
    print(f"  comentadas: {c['opcionais']} so opcionais + {c['sem']} sem indicio")
    if orig:
        print(f"  o requirements original tinha {orig} pacotes; {voltam} sao dependencias de outras e {sumidas} nao estao instalados")
    else:
        print("  ATENCAO: requirements original nao encontrado; extras como [standard] nao foram recuperados. Use --requisitos ARQUIVO.")
    if divergentes:
        print(f"  ATENCAO: {len(divergentes)} com versao instalada diferente da pedida no original; vale a instalada: {', '.join(divergentes[:6])}")
    if da_imagem:
        print(f"  ja vem na imagem base, com versao propria dela: {', '.join(da_imagem)}")
    if avulsas:
        print(f"  {avulsas} instalada(s) por caminho ou URL foram copiadas sem analise")


if __name__ == "__main__":
    main()
FIM_TRIAGEM

# ----------------------------------------------------------- mapa_imports.py
cat > "$INTERNO/mapa_imports.py" <<'FIM_MAPA'
"""Mapeia todos os imports dos .py do projeto e separa os que ninguem usa.

O ruff (F401) diz o que nao e usado DENTRO de cada arquivo. Aqui isso e cruzado com
o resto do projeto, para nao sugerir a retirada do que outro arquivo aproveita ou do
que age so por ser importado. So le arquivos: nao apaga nem altera nada.
"""
import ast
import io
import json
import os
import re
import sys
import sysconfig
import tokenize
from types import SimpleNamespace

import triagem_deptry as base

USADO, MORTO, EXCECAO, SEM_MOTIVO = "usado", "SEM USO", "excecao", "SEM MOTIVO"
# Importar ja faz o trabalho; o nome nunca aparece no codigo.
AGEM_AO_IMPORTAR = {
    "readline", "rlcompleter", "gevent", "eventlet", "mpl_toolkits", "sklearn.experimental", "tensorflow_text",
    "intel_extension_for_pytorch", "unsloth", "pillow_heif", "pillow_avif", "scienceplots", "japanize_matplotlib",
}
USAM_CUDA_DO_TORCH = {"onnxruntime", "cupy", "ctranslate2", "faiss", "faster_whisper", "ctypes"}
NAO_E_MOTIVO = re.compile(
    r"#|\b(ruff|flake8):|\bnoqa\b(\s*:\s*[A-Z]+[0-9]+([,\s]+[A-Z]+[0-9]+)*)?|\btype:\s*ignore(\[[^\]]*\])?"
    r"|\b(pylint|isort|pyright|mypy|fmt|yapf)\s*:\s*\S+|\bpragma:\s*no\s*cover", re.I)


def e_padrao(topo):
    """O modulo ja vem com o Python?"""
    if hasattr(sys, "stdlib_module_names"):
        return topo in sys.stdlib_module_names
    pasta = sysconfig.get_paths()["stdlib"]  # Python 3.8 e 3.9
    return (topo in sys.builtin_module_names or os.path.exists(os.path.join(pasta, topo + ".py"))
            or os.path.isdir(os.path.join(pasta, topo))
            or any(a.startswith(topo + ".") for a in os.listdir(os.path.join(pasta, "lib-dynload"))))


class Nome:
    """Um nome trazido por um comando de import."""

    def __init__(self, comando, alias, no_try, so_tipos, bloco):
        self.comando, self.alias, self.no_try, self.so_tipos, self.bloco = comando, alias, no_try, so_tipos, bloco
        self.linha, self.fim = comando.lineno, getattr(comando, "end_lineno", None) or comando.lineno
        self.estado, self.motivo, self.cuidado = USADO, "", ""
        nome = alias.name + (f" as {alias.asname}" if alias.asname else "")
        if isinstance(comando, ast.ImportFrom):
            self.modulo = "." * comando.level + (comando.module or "")
            self.completo = self.modulo + ("" if self.modulo.endswith(".") else ".") + alias.name
            self.local, self.prefixo, self.texto = alias.asname or alias.name, f"from {self.modulo} import ", nome
        else:
            self.modulo = self.completo = alias.name
            self.local, self.prefixo, self.texto = alias.asname or alias.name.split(".")[0], "import ", nome
        self.topo = "" if self.modulo.startswith(".") else self.modulo.split(".")[0]


def imports_por_texto(texto):
    """Plano B para arquivo com erro de sintaxe: acha as linhas de import sem entender o codigo."""
    achados = []
    for i, linha in enumerate(texto.splitlines(), 1):
        m = re.match(r"\s*(?:from\s+(\w+)[\w.]*\s+import\b|import\s+([\w., ]+))", linha)
        if m:
            topos = [m.group(1)] if m.group(1) else [x.strip().split(".")[0].split(" ")[0] for x in m.group(2).split(",")]
            achados += [SimpleNamespace(topo=x, linha=i, no_try=False, so_tipos=False) for x in topos if x]
    return achados


class Arquivo:
    def __init__(self, caminho, texto):
        self.caminho, self.texto = caminho, texto
        self.nomes, self.por_texto, self.acessos, self.argumentos, self.erro = [], [], set(), set(), ""
        try:
            self._visita(ast.parse(texto))
        except (SyntaxError, ValueError, RecursionError) as e:
            self.nomes, self.por_texto = [], imports_por_texto(texto)
            self.erro = str(e).split("\n")[0].replace("<unknown>, ", "")
        partes = os.path.splitext(caminho)[0].split("/")
        self.modulo = partes[-2] if partes[-1] == "__init__" and len(partes) > 1 else partes[-1]

    def _visita(self, arvore):
        fila = [(arvore, False, False, None)]  # (no, dentro de try, dentro de if TYPE_CHECKING, comandos do bloco)
        while fila:
            no, no_try, so_tipos, bloco = fila.pop()
            if isinstance(no, (ast.Import, ast.ImportFrom)):
                self.nomes += [Nome(no, x, no_try, so_tipos, bloco) for x in no.names]
            elif isinstance(no, ast.Constant) and isinstance(no.value, str) and len(no.value) < 500:
                self.acessos |= set(re.findall(r"(\w+)[.:](\w+)", no.value))  # mock.patch("app.utils.pd")
            elif isinstance(no, ast.Attribute):
                dono = no.value.id if isinstance(no.value, ast.Name) else getattr(no.value, "attr", None)
                self.acessos.add((dono, no.attr))
            elif isinstance(no, ast.arg):
                self.argumentos.add(no.arg)
            tipos = isinstance(no, ast.If) and "TYPE_CHECKING" in ast.dump(no.test)
            for campo, valor in ast.iter_fields(no):
                for filho in valor if isinstance(valor, list) else [valor]:
                    if isinstance(filho, ast.AST):
                        fila.append((filho, no_try or isinstance(no, ast.Try), so_tipos or (tipos and campo == "body"),
                                     valor if isinstance(valor, list) and not isinstance(no, ast.Module) else None))
        self.nomes.sort(key=lambda n: (n.linha, n.comando.col_offset, n.comando.names.index(n.alias)))

    def comentario(self, inicio, fim):
        """Texto dos comentarios nessas linhas, sem o noqa e afins: o motivo da excecao."""
        achados = []
        try:
            for t in tokenize.generate_tokens(io.StringIO(self.texto).readline):
                if t.type == tokenize.COMMENT and inicio <= t.start[0] <= fim:
                    achados.append(t.string)
        except (tokenize.TokenError, IndentationError):
            pass
        resto = NAO_E_MOTIVO.sub(" ", " ".join(achados)).strip(" -:;,.()")
        return resto if len(re.findall(r"[^\W\d_]", resto)) >= 3 else ""


def importados_no_notebook(texto):
    try:
        codigo = "\n".join("".join(c.get("source", [])) for c in json.loads(texto).get("cells", []) if c.get("cell_type") == "code")
    except (ValueError, AttributeError, TypeError):
        codigo = texto.replace('"', "\n")
    achados = set(re.findall(r"^\s*from\s+(\w+)", codigo, re.M))
    for lista in re.findall(r"^\s*import\s+(.+)", codigo, re.M):
        achados |= {x.strip().split(".")[0].split(" ")[0] for x in lista.split(",")}
    return achados


class Projeto:
    def __init__(self, raiz, dists):
        self.arquivos, self.ilegiveis, self.em_notebook = {}, {}, set()
        for caminho, texto in base.arquivos(raiz):
            if caminho.endswith(".py"):
                self.arquivos[caminho] = Arquivo(caminho, texto)
            elif caminho.endswith(".ipynb"):  # notebook conta como uso, mas nao entra no mapa
                self.em_notebook |= importados_no_notebook(texto)
        self.ilegiveis = {c: a.erro for c, a in self.arquivos.items() if a.erro}
        self.provedores = {}
        for n, d in dists.items():
            for topo in base.nomes_de_import(d):
                self.provedores.setdefault(topo, set()).add(n)
        self.locais = set()
        for c in self.arquivos:
            partes = os.path.splitext(c)[0].split("/")
            self.locais |= {("/".join(partes[:i]), p) for i, p in enumerate(partes)}

    def do_projeto(self, arquivo, nome):
        """O modulo importado e deste projeto? Na duvida entre os dois, vale o projeto."""
        if not nome.topo:
            return True
        pasta = os.path.dirname(arquivo.caminho)
        if {("", nome.topo), (pasta, nome.topo)} & self.locais:
            return True
        return nome.topo not in self.provedores and not e_padrao(nome.topo) and any(p == nome.topo for _, p in self.locais)

    def bibliotecas(self, arquivo, nome):
        if self.do_projeto(arquivo, nome) or e_padrao(nome.topo):
            return set()
        return self.provedores.get(nome.topo, set())

    def origem(self, arquivo, nome):
        if self.do_projeto(arquivo, nome):
            return "do projeto"
        if e_padrao(nome.topo):
            return "padrao do Python"
        libs = sorted(self.provedores.get(nome.topo, ()))
        if not libs:
            return "NAO INSTALADA"
        return f"biblioteca {libs[0]}" if len(libs) == 1 else f"uma de {len(libs)} bibliotecas"

    def indexa(self):
        """Quem pega nomes de quem. Compara so o fim do caminho do modulo: na duvida, conta como uso."""
        self.pegam, self.acessam = {}, {}
        for c, a in self.arquivos.items():
            for n in a.nomes:
                if isinstance(n.comando, ast.ImportFrom):
                    self.pegam.setdefault((n.modulo.split(".")[-1], n.alias.name), []).append((c, n))
            for par in a.acessos:
                self.acessam.setdefault(par, set()).add(c)

    def outro_usa(self, arquivo, nome):
        """(onde, usa mesmo?) de outro arquivo que pega este nome a partir daqui."""
        pegam = [(c, n) for alvo in (nome.local, "*") for c, n in self.pegam.get((arquivo.modulo, alvo), []) if c != arquivo.caminho]
        for c, n in pegam:
            if n.estado != MORTO:
                return f"{c}:{n.linha}", True
        outros = self.acessam.get((arquivo.modulo, nome.local), set()) - {arquivo.caminho}
        if outros:
            return min(outros), True
        return (f"{pegam[0][0]}:{pegam[0][1].linha}", False) if pegam else ("", False)


def razao_para_cuidado(p, a, n):
    """Por que este import, embora sem uso no arquivo, pode estar vivo. Vazio se nao houver razao."""
    outro, _ = p.outro_usa(a, n)
    if outro:
        return f"{outro} pega '{n.local}' daqui, mas tambem nao usa: tire la primeiro"
    if a.caminho.endswith("__init__.py"):
        return "esta num __init__.py: pode ser a fachada do pacote. Se for, declare em __all__"
    if n.no_try:
        return "esta num try: pode servir so para testar se a biblioteca existe"
    if n.local in a.argumentos and base.ARQUIVO_DE_TESTE.search(a.caminho):
        return "e argumento de um teste: parece fixture do pytest"
    # Se o mesmo modulo continua importado aqui, tirar este nome nao muda efeito nenhum.
    if any(o is not n and o.estado == USADO and o.modulo == n.modulo for o in a.nomes):
        return ""
    if any(n.completo == x or n.completo.startswith(x + ".") for x in AGEM_AO_IMPORTAR):
        return "costuma agir so por ser importado"
    if n.topo == "torch" and any(o.topo in USAM_CUDA_DO_TORCH for o in a.nomes):
        return "pode estar aqui para carregar o CUDA antes de outra biblioteca"
    if p.do_projeto(a, n):
        return "e um modulo do seu projeto: tire so se ele nao registra nem executa nada ao ser importado"
    return ""


def analisa(raiz, dists, com_noqa, sem_noqa):
    """com_noqa: achados do ruff respeitando os noqa. sem_noqa: ignorando-os."""
    p = Projeto(raiz, dists)

    def marca(achados, estado):
        for d in achados:
            c = os.path.relpath(d["filename"], os.path.realpath(raiz)).replace(os.sep, "/")
            a, linha = p.arquivos.get(c), d["location"]["row"]
            if d["code"] != "F401":
                p.ilegiveis.setdefault(c, d["message"])
                continue
            m = re.search(r"`([^`]+)`", d["message"])
            completo = re.sub(r" as \w+$", "", m.group(1)) if m else ""
            for n in a.nomes if a else []:
                if n.estado == USADO and n.completo == completo and n.linha <= linha <= n.fim:
                    n.estado = estado
                    if estado == SEM_MOTIVO:
                        n.motivo = a.comentario(n.linha, n.fim)
                        n.estado = EXCECAO if n.motivo else SEM_MOTIVO
                    break

    marca(com_noqa, MORTO)
    marca(sem_noqa, SEM_MOTIVO)  # so sobram os que um noqa escondia
    p.indexa()
    mudou = True
    while mudou:  # a.py pega de b.py, que pega de c.py
        mudou = False
        for a in p.arquivos.values():
            for n in a.nomes:
                if n.estado == MORTO:
                    onde, usa = p.outro_usa(a, n)
                    if usa:
                        n.estado, n.motivo, mudou = USADO, f"por {onde}", True
    for a in p.arquivos.values():
        for n in a.nomes:
            if n.estado == MORTO:
                n.cuidado = razao_para_cuidado(p, a, n)
    p.uso = {}  # biblioteca -> {"vivos": [...], "mortos": [...]}
    for c, a in p.arquivos.items():
        for n in a.por_texto:  # arquivo ilegivel: na duvida, conta como uso
            for b in p.bibliotecas(a, n):
                p.uso.setdefault(b, {"vivos": [], "mortos": []})["vivos"].append(f"{c}:{n.linha}")
        for n in a.nomes:
            for b in p.bibliotecas(a, n):
                p.uso.setdefault(b, {"vivos": [], "mortos": []})["mortos" if n.estado == MORTO else "vivos"].append(f"{c}:{n.linha}")
    for b, u in p.uso.items():
        if any(b in p.provedores.get(t, ()) for t in p.em_notebook):
            u["vivos"].append("notebook")
    # Importadas, mas sem uso: todo import delas esta morto.
    p.so_mortas = {b: u["mortos"] for b, u in p.uso.items() if u["mortos"] and not u["vivos"]}
    return p


def escreve_mapa(p, destino):
    s = ["MAPA DE IMPORTS: todos os import e from dos arquivos .py", ""]
    for c, a in sorted(p.arquivos.items()):
        if not a.nomes:
            continue
        s.append(c)
        s += [f"  linha {n.linha:<5} {n.estado:<10}  {n.prefixo + n.texto:<50}  {p.origem(a, n)}" + (f"  ({n.motivo})" if n.motivo else "") for n in a.nomes]
        s.append("")
    s += ["POR BIBLIOTECA (vezes em que e importada)", ""]
    for b, u in sorted(p.uso.items()):
        s.append(f"  {b:<30} {len(u['vivos']):>4} em uso, {len(u['mortos']):>4} sem uso" + ("   <- so imports sem uso" if b in p.so_mortas else ""))
    with open(destino, "w", encoding="utf-8") as f:
        f.write("\n".join(s) + "\n")


def escreve_tarefas(p, destino):
    """Lista de tarefas, por arquivo e linha. Devolve (para tirar, para conferir, sem motivo)."""
    tirar, conferir, conta = [], [], {"tirar": 0, "conferir": 0}
    for c, a in sorted(p.arquivos.items()):
        grupos = {}
        # Comandos de import em que nenhum nome e usado: podem sair inteiros.
        inteiros = {id(n.comando) for n in a.nomes} - {id(n.comando) for n in a.nomes if n.estado != MORTO}
        for n in a.nomes:
            if n.estado == MORTO:
                grupos.setdefault((n.linha, id(n.comando), n.cuidado), []).append(n)
        for lista, com_cuidado in ((tirar, False), (conferir, True)):
            linhas = []
            for (linha, _, cuidado), nomes in sorted(grupos.items(), key=lambda x: x[0][0]):
                if bool(cuidado) != com_cuidado:
                    continue
                conta["conferir" if com_cuidado else "tirar"] += len(nomes)
                todos = [n for n in a.nomes if n.comando is nomes[0].comando]
                linhas.append(f"  [ ] linha {linha}: {nomes[0].prefixo}{', '.join(n.texto for n in todos)}")
                if len(nomes) < len(todos):
                    linhas.append(f"        tire so: {', '.join(n.texto for n in nomes)}")
                elif nomes[0].bloco and all(id(x) in inteiros for x in nomes[0].bloco):
                    linhas.append("        o bloco fica vazio e o arquivo quebra: ponha um pass no lugar")
                if cuidado:
                    linhas.append(f"        por que conferir: {cuidado}")
                presas = sorted({b for n in nomes for b in p.bibliotecas(a, n) if b in p.so_mortas})
                if presas:
                    linhas.append(f"        nada mais no projeto usa: {', '.join(presas)}")
            if linhas:
                lista += [c] + linhas + [""]
    sem_motivo = [f"  [ ] {c}, linha {n.linha}: {n.prefixo}{n.texto}" for c, a in sorted(p.arquivos.items()) for n in a.nomes if n.estado == SEM_MOTIVO]
    s = []
    if tirar:
        s += [f"=== 1. SEM USO: comente, teste o sistema e depois apague ({conta['tirar']}) ===", ""] + tirar
    if conferir:
        s += [f"=== 2. SEM USO NO ARQUIVO, MAS PODE ESTAR VIVO: confira antes ({conta['conferir']}) ===", ""] + conferir
    if sem_motivo:
        s += [f"=== 3. EXCECOES SEM MOTIVO: escreva o motivo depois do noqa ({len(sem_motivo)}) ===",
              "  Exemplo: import x  # noqa: F401  # registra os modelos", ""] + sem_motivo + [""]
    if p.ilegiveis:
        s += [f"=== ARQUIVOS COM ERRO DE SINTAXE: conserte antes de seguir ({len(p.ilegiveis)}) ===",
              "  Se voce acabou de comentar um import, o bloco pode ter ficado vazio: ponha um pass no lugar.", ""]
        s += [f"  {c}: {m}" for c, m in sorted(p.ilegiveis.items())] + [""]
    if p.so_mortas:
        s += [f"=== BIBLIOTECAS IMPORTADAS, MAS SEM USO ({len(p.so_mortas)}) ===", "  " + ", ".join(sorted(p.so_mortas)), ""]
    if not (tirar or conferir or sem_motivo or p.ilegiveis):
        s = ["Nenhum import sem uso pendente. Pode seguir para a triagem.", ""] + s
    with open(destino, "w", encoding="utf-8") as f:
        f.write("\n".join(s))
    return conta["tirar"], conta["conferir"], len(sem_motivo)


def confere_lista(p, novo, da_imagem):
    """Bibliotecas fora da lista final que algum .py ainda importa: (quebram, so avisam)."""
    presentes = base.le_requisitos(novo) | {base.normaliza(x) for x in da_imagem} | base.SEM_ANALISE
    quebram, avisam = {}, {}
    for c, a in p.arquivos.items():
        for n in a.nomes + a.por_texto:
            libs = p.bibliotecas(a, n)
            if not libs or libs & presentes or n.so_tipos:
                continue
            leve = n.no_try or base.ARQUIVO_DE_TESTE.search(c)
            (avisam if leve else quebram).setdefault("/".join(sorted(libs)), []).append(f"{c}:{n.linha}")
    return quebram, avisam


def por_que_ficou(p, raiz, dists, novo):
    """Para cada pacote da lista final, o caminho ate o codigo: (linhas, avisos sobre imports comentados)."""
    _, itens, _, extras, _ = base.le_original(os.path.join(raiz, "requirements.in"))
    presentes = {n for n in base.le_requisitos(novo) if n in dists}
    exige, _ = base.relacoes(dists, extras)

    def raiz_de(n):
        u = p.uso.get(n, {"vivos": [], "mortos": []})
        if u["vivos"]:
            return f"(importada em {u['vivos'][0]})"
        return f"(importada sem uso em {u['mortos'][0]})" if u["mortos"] else "(esta no requirements.in, sem import)"

    motivo = {}
    # Primeiro as que o codigo usa: assim o caminho mostrado chega ao codigo sempre que existir um.
    fila = sorted((n for n in itens if n in presentes), key=lambda n: (not p.uso.get(n, {}).get("vivos"), n))
    for n in fila:
        motivo[n] = raiz_de(n)
    for etapa in ([n for n in fila if p.uso.get(n, {}).get("vivos")], fila):
        while etapa:
            pai = etapa.pop(0)
            for filho in sorted(presentes - set(motivo)):
                if pai in exige.get(filho, ()):
                    motivo[filho] = f"<- {pai} {motivo[pai]}"
                    etapa.append(filho)
    comentados = {}
    for c, a in p.arquivos.items():
        for i, linha in enumerate(a.texto.splitlines(), 1):
            m = re.match(r"\s*(?:pass\s*)?#+\s*(?:from\s+(\w+)[\w.]*\s+import\b|import\s+(\w+))", linha)
            for b in p.provedores.get((m.group(1) or m.group(2)), ()) if m else ():
                if b in motivo and not p.uso.get(b, {}).get("vivos"):
                    comentados.setdefault(b, f"{c}:{i}")
    return motivo, comentados


def main():
    modo, raiz, saida, interno = sys.argv[1:5]
    achados = []
    for arquivo in ("ruff.json", "ruff-sem-noqa.json"):
        with open(os.path.join(interno, arquivo), encoding="utf-8") as f:
            achados.append(json.load(f))
    dists = base.instalados()
    p = analisa(raiz, dists, *achados)
    if modo == "gerar":
        novo, da_imagem = os.path.join(interno, "novo.txt"), open(os.path.join(interno, "imagem-base.txt"), encoding="utf-8").read().split()
        quebram, avisam = confere_lista(p, novo, da_imagem)
        pendentes = sum(n.estado == MORTO for a in p.arquivos.values() for n in a.nomes)
        with open(os.path.join(interno, "avisos.txt"), "w", encoding="utf-8") as f:
            if pendentes:
                f.write(f"ATENCAO: ainda ha {pendentes} import(s) sem uso. As bibliotecas deles ficaram na lista. Veja com --imports.\n")
            if p.ilegiveis:
                f.write(f"ATENCAO: {len(p.ilegiveis)} arquivo(s) .py com erro de sintaxe: {', '.join(sorted(p.ilegiveis)[:5])}\n")
            for b, onde in sorted(avisam.items()):
                f.write(f"ATENCAO: {b} saiu, mas ainda aparece em teste ou dentro de um try: {', '.join(onde[:3])}\n")
        motivo, comentados = por_que_ficou(p, raiz, dists, novo)
        with open(os.path.join(saida, "por-que-ficou.txt"), "w", encoding="utf-8") as f:
            f.write("Por que cada pacote esta na lista final. A seta quer dizer: exigida por.\n\n")
            for n, m in sorted(motivo.items()):
                f.write(f"{n} {m}\n")
        with open(os.path.join(interno, "comentados.txt"), "w", encoding="utf-8") as f:
            for n, onde in sorted(comentados.items()):
                f.write(f"  {n} {motivo[n]}\n")
        if quebram:
            with open(os.path.join(saida, "bloqueio.txt"), "w", encoding="utf-8") as f:
                for b, onde in sorted(quebram.items()):
                    f.write(f"  {b}: importada em {', '.join(onde[:5])}" + (f" e mais {len(onde) - 5}" if len(onde) > 5 else "") + "\n")
        return
    escreve_mapa(p, os.path.join(saida, "imports-mapa.txt"))
    tirar, conferir, sem_motivo = escreve_tarefas(p, os.path.join(saida, "imports-a-revisar.txt"))
    total = sum(len(a.nomes) for a in p.arquivos.values())
    with open(os.path.join(interno, "imports.json"), "w", encoding="utf-8") as f:
        json.dump({"so_mortas": p.so_mortas, "pendentes": tirar + conferir + len(p.ilegiveis)}, f)
    with open(os.path.join(interno, "resumo-imports.txt"), "w", encoding="utf-8") as f:
        f.write(f"{total} imports em {sum(bool(a.nomes) for a in p.arquivos.values())} arquivos .py: "
                f"{tirar} sem uso, {conferir} para conferir, {sem_motivo} excecao(oes) sem motivo"
                + (f", {len(p.ilegiveis)} arquivo(s) com erro de sintaxe" if p.ilegiveis else "") + "\n")


if __name__ == "__main__":
    main()
FIM_MAPA

# ---------------------------------------------------------------- dentro.sh
# Roda no ambiente analisado. E sh puro, porque a imagem pode nao ter bash.
cat > "$INTERNO/dentro.sh" <<'FIM_DENTRO'
#!/bin/sh
set -eu
PROJ=${1:?}; OUT=${2:?}; PY=${3:-}; DONO=${4:-}; REQ=${5:-}; MODO=${6:-triar}
INT="$OUT/interno"; FERR="$INT/ferramentas"
falha() { echo "ERRO: $*" >&2; exit 1; }
limpa() {
  rm -rf "${INT:?}/ferramentas" "${INT:?}/temporarios"
  if [ "$(id -u)" = 0 ] && [ -n "$DONO" ]; then chown -R "$DONO" "${OUT:?}"; fi
  chmod -R a+rX "${OUT:?}" 2>/dev/null || true
}
trap limpa EXIT

if [ -z "$PY" ]; then
  for c in python python3; do
    if command -v "$c" >/dev/null 2>&1; then PY=$c; break; fi
  done
fi
[ -n "$PY" ] || falha "nao encontrei Python. Indique com --python CAMINHO."
"$PY" -c 'import sys; sys.exit(sys.version_info < (3, 8))' || falha "e preciso Python 3.8 ou mais novo em $PY"
echo "$PY" > "$INT/python.txt"

mkdir -p "$INT/temporarios"
export TMPDIR="$INT/temporarios" PIP_NO_CACHE_DIR=1 PIP_USER=0 PIP_REQUIRE_VIRTUALENV=0 PYTHONDONTWRITEBYTECODE=1
export PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_ROOT_USER_ACTION=ignore PIP_NO_INPUT=1
if [ -f "$INT/ca.crt" ]; then export PIP_CERT="$INT/ca.crt" SSL_CERT_FILE="$INT/ca.crt" REQUESTS_CA_BUNDLE="$INT/ca.crt"; fi

instala() {  # instala numa pasta separada, sem tocar no ambiente analisado
  if "$PY" -m pip --version >/dev/null 2>&1; then
    "$PY" -m pip install -q --target "$FERR" "$@" > "$INT/instalacao.log" 2>&1 || true
  elif command -v uv >/dev/null 2>&1; then
    uv pip install -q --python "$PY" --target "$FERR" "$@" > "$INT/instalacao.log" 2>&1 || true
  elif "$PY" -m venv "$INT/temporarios/venv" > "$INT/instalacao.log" 2>&1; then
    "$INT/temporarios/venv/bin/python" -m pip install -q --target "$FERR" "$@" >> "$INT/instalacao.log" 2>&1 || true
  fi
  if ! [ -d "$FERR/$1" ]; then
    tail -n 5 "$INT/instalacao.log" >&2 2>/dev/null || true
    falha "nao consegui instalar $1. Verifique acesso ao PyPI, proxy, PIP_INDEX_URL ou --ca."
  fi
}

echo "==> Ambiente: $("$PY" -c 'import sys; print(sys.prefix, "| Python", sys.version.split()[0])')"

mapeia_imports() {  # $1: imports ou gerar
  versao=$("$PY" -c 'import sys; print("py3%d" % min(sys.version_info[1], 14))')
  set -- "$1" check --select F401 --isolated --no-cache --no-respect-gitignore --target-version "$versao" \
    --output-format json --extend-exclude triagem-deptry --extend-exclude triagem_deptry.py --extend-exclude '*.ipynb' .
  alvo=$1; shift
  "$FERR/bin/ruff" "$@" > "$INT/ruff.json" 2> "$INT/ruff.log" || true
  "$FERR/bin/ruff" "$@" --ignore-noqa > "$INT/ruff-sem-noqa.json" 2>> "$INT/ruff.log" || true
  if ! [ -s "$INT/ruff.json" ]; then tail -n 5 "$INT/ruff.log" >&2; falha "o ruff nao terminou."; fi
  TRIAGEM_FERRAMENTAS="$FERR" "$PY" "$INT/mapa_imports.py" "$alvo" . "$OUT" "$INT"
}

if [ "$MODO" = imports ]; then
  echo "==> Baixando ruff para uma pasta temporaria"
  instala ruff
  cd "$PROJ"
  echo "==> Mapeando os imports dos arquivos .py"
  mapeia_imports imports
  exit 0
fi

if [ "$MODO" = gerar ]; then
  echo "==> Baixando uv e ruff para uma pasta temporaria"
  instala uv ruff
  if [ -n "${PIP_INDEX_URL:-}" ]; then export UV_DEFAULT_INDEX="$PIP_INDEX_URL"; fi
  if [ -n "${PIP_EXTRA_INDEX_URL:-}" ]; then export UV_EXTRA_INDEX_URL="$PIP_EXTRA_INDEX_URL"; fi
  export UV_NO_CACHE=1 UV_PYTHON_DOWNLOADS=never UV_CUSTOM_COMPILE_COMMAND="triagem_deptry.sh --gerar"
  # Com indice extra (ex.: PyTorch/CUDA), o uv so olharia o primeiro indice que tem o
  # pacote. Esta opcao faz como o pip; e o indice precisa ir junto para a lista final.
  set --
  if grep -qE '^(-i|--index-url|--extra-index-url|-f|--find-links)' "$PROJ/requirements.in"; then
    set -- --index-strategy unsafe-best-match --emit-index-url --emit-find-links
  fi
  sed -n 's/^#imagem-base: //p' "$PROJ/requirements.in" | tr ' ' '\n' > "$INT/imagem-base.txt"
  if grep -q . "$INT/imagem-base.txt"; then set -- "$@" --excludes "$INT/imagem-base.txt"; fi
  cd "$PROJ"
  echo "==> Compilando requirements.in"
  "$FERR/bin/uv" pip compile -q --python "$PY" "$@" requirements.in \
    -c "$OUT/requirements.antes.txt" -o "$INT/novo.txt" > /dev/null || falha "o uv nao conseguiu montar a lista (mensagem acima)."
  echo "==> Conferindo se algum .py ainda importa o que saiu"
  mapeia_imports gerar
  if ! [ -f "$OUT/bloqueio.txt" ]; then cp "$INT/novo.txt" "$OUT/requirements.novo.txt"; fi
  exit 0
fi

# A foto do ambiente vem ANTES das ferramentas, que vao para uma pasta separada.
"$PY" "$INT/lista.py" > "$INT/lista.txt"
"$PY" "$INT/lista.py" --tudo > "$OUT/requirements.antes.txt"
grep -q "==" "$INT/lista.txt" || falha "nenhum pacote instalado em $PY. E o Python certo?"

echo "==> Baixando deptry e ruff para uma pasta temporaria"
instala deptry ruff

cd "$PROJ"
echo "==> Mapeando os imports dos arquivos .py"
mapeia_imports imports

echo "==> Rodando o deptry"
# Configuracao neutra: um pyproject com [project] faria o deptry ignorar a lista.
# Nao pode ser vazia: o deptry do Python 3.8/3.9 deixaria de imprimir o resultado.
# Exclusao extra: um venv com nome incomum contaria como codigo do projeto.
printf '[tool.deptry]\nignore_notebooks = false\n' > "$INT/neutro.toml"
PYTHONPATH="$FERR${PYTHONPATH:+:$PYTHONPATH}" "$PY" -m deptry . --no-ansi \
  --config "$INT/neutro.toml" --requirements-files "$INT/lista.txt" \
  --extend-exclude '(^|.*/)(site-packages|dist-packages|node_modules|triagem-deptry)/.*|(^|.*/)triagem_deptry\.py' \
  > "$OUT/deptry-antes.txt" 2>&1 || true
if ! grep -qE '^(Found [0-9]+ dependency issue|Success!)' "$OUT/deptry-antes.txt"; then
  tail -n 5 "$OUT/deptry-antes.txt" >&2
  falha "o deptry nao terminou. Veja deptry-antes.txt."
fi

echo "==> Cruzando com o projeto"
TRIAGEM_FERRAMENTAS="$FERR" TRIAGEM_LISTA="$INT/lista.txt" TRIAGEM_REQUISITOS="$REQ" \
  TRIAGEM_IMPORTS="$INT/imports.json" TRIAGEM_SUGESTAO="$OUT/requirements.in.sugerido" "$PY" "$INT/triagem_deptry.py" "$OUT/deptry-antes.txt" . > "$OUT/triagem.txt"
if ! grep -q '"pendentes": 0' "$INT/imports.json"; then
  printf '\nATENCAO: %sEles escondem sobras: resolva primeiro o imports-a-revisar.txt e rode a triagem de novo.\n' "$(cat "$INT/resumo-imports.txt")
" >> "$OUT/triagem.txt"
fi
FIM_DENTRO

# ---------------------------------------------------------------- execucao
if [ -z "$SERVICO" ]; then
  sh "$INTERNO/dentro.sh" "$PROJETO" "$SAIDA" "$PYTHON" "${SUDO_UID:+$SUDO_UID:$SUDO_GID}" "$REQUISITOS" "$MODO"
else
  # No Docker sem root, o root do container ja e o seu usuario.
  DONO="${SUDO_UID:-$(id -u)}:${SUDO_GID:-$(id -g)}"
  if docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then DONO=""; fi
  chmod 777 "$SAIDA" "$INTERNO"  # a imagem pode usar um usuario comum
  chmod a+r "$INTERNO"/*
  VARS=()
  for v in HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy PIP_INDEX_URL PIP_EXTRA_INDEX_URL PIP_TRUSTED_HOST; do
    if [ -n "${!v:-}" ]; then VARS+=(-e "$v"); fi
  done
  passo "Abrindo um container descartavel de '$SERVICO' (projeto montado como somente leitura)"
  if ! "${COMPOSE[@]}" run --rm --no-deps -T ${VARS[@]+"${VARS[@]}"} \
      -v "$PROJETO:/projeto:ro" -v "$SAIDA:/saida" -w / --entrypoint sh "$SERVICO" \
      /saida/interno/dentro.sh /projeto /saida "$PYTHON" "$DONO" "$REQUISITOS" "$MODO" </dev/null 2>"$SAIDA/erros.log"; then
    grep -vE '^ *Container ' "$SAIDA/erros.log" | tail -n 12 >&2
    chmod 755 "$SAIDA" "$INTERNO"
    erro "a analise no container falhou (log em triagem-deptry/erros.log)"
  fi
  chmod 755 "$SAIDA" "$INTERNO"
  # Se a imagem usa um usuario comum, os arquivos nasceram com o dono dele.
  for f in "$SAIDA"/*.txt "$SAIDA"/*.sugerido; do [ -f "$f" ] || continue; cp "$f" "$f.novo" && mv -f "$f.novo" "$f"; done

  # Pacotes instalados a mao no container em uso nao existem na imagem.
  CID=""
  if [ "$MODO" = triar ]; then CID=$("${COMPOSE[@]}" ps -q "$SERVICO" 2>/dev/null | head -n 1 || true); fi
  if [ -n "$CID" ] && docker exec -i "$CID" "$(cat "$INTERNO/python.txt")" - < "$INTERNO/lista.py" > "$INTERNO/em-uso.txt" 2>/dev/null; then
    DIFERENCA=$(LC_ALL=C comm -13 <(LC_ALL=C sort "$INTERNO/lista.txt") <(LC_ALL=C sort "$INTERNO/em-uso.txt"))
    if [ -n "$DIFERENCA" ]; then
      printf '\nATENCAO: o container em uso tem pacotes que a imagem nao tem. Eles somem na proxima reconstrucao\ne ficaram fora desta analise. Se forem necessarios, declare-os:\n%s\n' "$DIFERENCA" >> "$SAIDA/triagem.txt"
    fi
  fi
fi
RESUMO=$(cat "$INTERNO/resumo-imports.txt" 2>/dev/null || true); AVISOS=$(cat "$INTERNO/avisos.txt" 2>/dev/null || true)
COMENTADOS=$(cat "$INTERNO/comentados.txt" 2>/dev/null || true)
rm -rf "${SAIDA:?}/interno"

if [ "$MODO" = imports ]; then
  printf '\n%s\n\n' "$RESUMO"
  head -n 120 "$SAIDA/imports-a-revisar.txt"
  if [ "$(wc -l < "$SAIDA/imports-a-revisar.txt")" -gt 120 ]; then printf '... a lista continua no arquivo\n'; fi
  printf '\nTarefas:       %s\nMapa completo: %s\n' "$SAIDA/imports-a-revisar.txt" "$SAIDA/imports-mapa.txt"
  if [ -n "$SUGESTAO_VELHA" ]; then printf 'A sugestao de requirements.in anterior foi apagada, porque era de antes desta limpeza.\n'; fi
  if grep -q '^Nenhum import sem uso pendente' "$SAIDA/imports-a-revisar.txt"; then printf 'Proximo passo: rode este script de novo, SEM --imports. So entao sai a nova sugestao de requirements.in.\n'
  else printf 'Nada foi alterado. Resolva a lista, teste o sistema e rode de novo com --imports.\n'; fi
  exit 0
fi

if [ "$MODO" = gerar ] && [ -f "$SAIDA/bloqueio.txt" ]; then
  printf '\nBLOQUEADO: estas bibliotecas sairam do requirements.in, mas o codigo ainda as importa.\nO sistema pararia com ModuleNotFoundError:\n\n' >&2
  cat "$SAIDA/bloqueio.txt" >&2
  printf '\nPara cada uma, escolha:\n' >&2
  printf '  - tire o import do codigo e rode --gerar de novo; ou\n' >&2
  printf '  - devolva a biblioteca ao requirements.in; ou\n' >&2
  printf '  - se ela vem do Dockerfile ou da imagem base, acrescente ao requirements.in a linha:  #imagem-base: NOME\n' >&2
  exit 1
fi

if [ "$MODO" = gerar ]; then
  nomes() { grep -oE '^[A-Za-z0-9][A-Za-z0-9._-]*==[^ ;]+' "$1" | awk -F== '{gsub(/[-_.]+/,"-",$1); print tolower($1) "==" $2}' | LC_ALL=C sort -u; }
  ANTES=$(nomes "$SAIDA/requirements.antes.txt"); NOVO=$(nomes "$SAIDA/requirements.novo.txt")
  SAEM=$(LC_ALL=C comm -23 <(cut -d= -f1 <<<"$ANTES" | LC_ALL=C sort -u) <(cut -d= -f1 <<<"$NOVO" | LC_ALL=C sort -u))
  MUDAM=$(LC_ALL=C comm -13 <(printf '%s\n' "$ANTES") <(printf '%s\n' "$NOVO"))
  BASE=$(sed -n 's/^#imagem-base: //p' requirements.in | tr ' ' '\n')
  SAEM=$(grep -vxE 'setuptools|wheel' <<<"$SAEM" | grep -vxF -- "${BASE:-nenhum}" || true)
  conta() { grep -cvE '^(setuptools|wheel)==' <<<"$1" || true; }
  printf '\nPacotes: %s -> %s\n' "$(conta "$ANTES")" "$(conta "$NOVO")"
  printf 'Saem: %s\n' "$(paste -sd' ' <<<"${SAEM:-nenhum}")"
  if [ -n "$MUDAM" ]; then printf 'ATENCAO, novos ou com versao diferente: %s\n' "$(paste -sd' ' <<<"$MUDAM")"
  else printf 'Versoes: todas iguais as de hoje\n'; fi
  if [ -n "$BASE" ]; then printf 'Ficam por conta da imagem base, fora da lista: %s\n' "$(paste -sd' ' <<<"$BASE")"; fi
  GPU=$(grep -E '^(nvidia|cuda|cupy|torch|torchvision|torchaudio|triton)(-|$)|-(cu[0-9]+|cuda[0-9]*x?|gpu)$' <<<"$SAEM" | paste -sd' ' || true)
  if [ -n "$GPU" ]; then printf 'ATENCAO, saem bibliotecas de GPU: %s\n  Confirme que nenhuma outra as usa: sem elas, algumas passam a rodar em CPU sem avisar.\n' "$GPU"; fi
  if [ -n "$COMENTADOS" ]; then printf 'Voce comentou o import destas, mas elas continuam:\n%s\n' "$COMENTADOS"; fi
  printf 'O motivo de cada pacote da lista esta em triagem-deptry/por-que-ficou.txt\n'
  if [ -n "$AVISOS" ]; then printf '%s\n' "$AVISOS"; fi
  printf '\nSeu requirements.txt NAO foi alterado. Se estiver de acordo:\n'
  printf '  cp triagem-deptry/requirements.novo.txt %s\n' "${REQUISITOS:-requirements.txt}"
  exit 0
fi

printf '\n'
cat "$SAIDA/triagem.txt"
printf '\nResultados em %s\n' "$SAIDA"
printf 'Nada foi removido. Proximo passo: revise triagem-deptry/requirements.in.sugerido (nos grupos 3 e 4, tire o # do que voce usa),\n'
printf 'copie-o para requirements.in e rode este script de novo com --gerar.\n'
