#!/usr/bin/env bash
# deptry を使った、未使用 Python ライブラリの仕分け。
#
#   Docker Compose の場合:   ./triagem_deptry_ja.sh --servico app
#   Docker なし (venv) の場合: ./triagem_deptry_ja.sh --python .venv/bin/python
#   最初に行うこと:          同じコマンドの末尾に --imports を付けて実行
#   確認が終わったら:        同じコマンドの末尾に --gerar を付けて実行
#
# 検査のみを行う。プロジェクトは読み取り専用でコンテナにマウントし、コード、イメージ、
# 環境、requirements は一切変更しない。結果はすべて triagem-deptry/ に出力する。
set -Eeuo pipefail

ajuda() {
  cat <<'FIM'
使い方: triagem_deptry_ja.sh (--servico サービス名 | --python パス) [オプション]

  --servico サービス名     解析する docker compose のサービス
  --python パス            解析する環境の Python。単独で指定すると、Docker を使わず venv を解析する。
                           --servico と併用すると、コンテナ内の Python のパスになる。
  --imports                import の一覧を作り、未使用のものを列挙するだけ (最初の手順)
  --gerar                  確認済みの requirements.in から最終リストを生成する
  --requisitos ファイル    元の requirements。プロジェクト内にあること (既定: requirements.txt)
  --projeto フォルダ       プロジェクトのフォルダ (既定: 現在のフォルダ)
  --ca ファイル            社内ネットワークが HTTPS を検査している場合の証明書
  -h, --help               このヘルプを表示する
FIM
}
erro() { printf 'エラー: %s\n' "$*" >&2; exit 1; }
passo() { printf '==> %s\n' "$*"; }

SERVICO="" PYTHON="" PROJETO="." CA="" REQUISITOS="" MODO=triar SUGESTAO_VELHA=""
while [ $# -gt 0 ]; do
  case "$1" in
    --servico|--python|--projeto|--ca|--requisitos)
      [ $# -ge 2 ] || erro "$1 の値が指定されていません"
      case "$1" in
        --servico) SERVICO=$2 ;; --python) PYTHON=$2 ;;
        --projeto) PROJETO=$2 ;; --ca) CA=$2 ;;
        --requisitos) REQUISITOS=$2 ;;
      esac
      shift 2 ;;
    --gerar) MODO=gerar; shift ;;
    --imports) MODO=imports; shift ;;
    -h|--help) ajuda; exit 0 ;;
    *) ajuda >&2; erro "不明なオプションです: $1" ;;
  esac
done

if [ -n "$CA" ]; then
  [ -r "$CA" ] || erro "証明書を読み込めません: $CA"
  CA=$(realpath "$CA")
fi
if [ -z "$SERVICO" ] && [ -n "$PYTHON" ]; then
  # 絶対パスにするが、リンクは解決しない。解決すると venv の Python ではなくなるため。
  PYTHON=$(command -v "$PYTHON") || erro "--python で指定された Python が見つかりません"
  case "$PYTHON" in /*) ;; *) PYTHON="$PWD/$PYTHON" ;; esac
fi
[ -d "$PROJETO" ] || erro "プロジェクトのフォルダが存在しません: $PROJETO"
PROJETO=$(realpath "$PROJETO")
[ "$PROJETO" != / ] || erro "プロジェクトのフォルダにルートディレクトリは指定できません"
cd "$PROJETO"
if [ -n "$REQUISITOS" ]; then
  [ -f "$REQUISITOS" ] || erro "$PROJETO に $REQUISITOS が見つかりません"
  # コンテナ内では別のフォルダになるため、プロジェクトからの相対パスにする。
  REQUISITOS=$(realpath --relative-to="$PROJETO" "$REQUISITOS")
  case "$REQUISITOS" in ../*) erro "--requisitos のファイルはプロジェクト内に置いてください" ;; esac
elif [ -f requirements.txt ]; then REQUISITOS=requirements.txt
fi

COMPOSE=()
if [ -n "$SERVICO" ] || [ -z "$PYTHON" ]; then
  command -v docker >/dev/null || erro "Docker が見つかりません。venv を解析する場合は --python パス を使ってください。"
  if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose)
  elif command -v docker-compose >/dev/null; then COMPOSE=(docker-compose)
  else erro "'docker compose' も 'docker-compose' も見つかりません"; fi
  docker info >/dev/null 2>&1 || erro "Docker に接続できません。起動していますか? sudo が必要な場合もあります。"
  SERVICOS=$("${COMPOSE[@]}" config --services) || erro "docker compose が $PROJETO の設定を読み込めませんでした"
  if [ -z "$SERVICO" ] || ! grep -qxF -- "$SERVICO" <<<"$SERVICOS"; then
    printf '利用できるサービス:\n%s\n' "$SERVICOS" >&2
    erro "この中から --servico サービス名 で指定してください"
  fi
fi

SAIDA="$PROJETO/triagem-deptry"
INTERNO="$SAIDA/interno"
MARCA=".criada-por-triagem-deptry"
if [ "$MODO" = gerar ]; then
  [ -f "$SAIDA/requirements.antes.txt" ] || erro "先に --gerar なしで実行し、仕分けを行ってください"
  [ -f requirements.in ] || erro "requirements.in がありません。提案を確認してから、次を実行してください: cp triagem-deptry/requirements.in.sugerido requirements.in"
  rm -f "${SAIDA:?}/requirements.novo.txt" "${SAIDA:?}/bloqueio.txt" "${SAIDA:?}/por-que-ficou.txt"
elif [ "$MODO" = imports ] && [ -f "$SAIDA/$MARCA" ]; then
  # 前回の仕分けの提案とレポートはもう無効。その後コードが変わっているため。
  if [ -f "$SAIDA/requirements.in.sugerido" ]; then SUGESTAO_VELHA=1; fi
  rm -f "${SAIDA:?}/imports-mapa.txt" "${SAIDA:?}/imports-a-revisar.txt" "${SAIDA:?}/requirements.in.sugerido" \
    "${SAIDA:?}/triagem.txt" "${SAIDA:?}/deptry-antes.txt" "${SAIDA:?}/requirements.novo.txt" "${SAIDA:?}/por-que-ficou.txt"
elif [ -e "$SAIDA" ]; then
  # このスクリプトが作成したフォルダの場合のみ削除する。
  [ -f "$SAIDA/$MARCA" ] || erro "$SAIDA は既に存在し、このスクリプトが作成したものではありません。名前を変更してください。"
  rm -rf "${SAIDA:?}" || erro "$SAIDA を削除できませんでした (別のユーザーの所有物かもしれません)"
fi
mkdir -p "$INTERNO" || erro "$PROJETO への書き込み権限がありません"
: > "$SAIDA/$MARCA"
printf '*\n' > "$SAIDA/.gitignore"
if [ -n "$CA" ]; then cp "$CA" "$INTERNO/ca.crt"; fi

# ---------------------------------------------------------------- lista.py
cat > "$INTERNO/lista.py" <<'FIM_LISTA'
"""環境内の各パッケージを 名前==バージョン の形で出力する (pip に依存しない)。"""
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
    if "dir_info" in origem:  # フォルダからインストールされた、プロジェクト自身
        continue
    vistos.setdefault(nome.lower().replace("_", "-"), nome + "==" + d.version)
print("\n".join(vistos[k] for k in sorted(vistos)))
FIM_LISTA

# ----------------------------------------------------------- triagem_deptry.py
cat > "$INTERNO/triagem_deptry.py" <<'FIM_TRIAGEM'
"""deptry が指摘した、未使用の疑いがあるライブラリ (DEP002) の仕分け。

使い方 (コンテナ内、プロジェクトのフォルダで実行):
    python triagem_deptry.py [deptry の出力] [コードのフォルダ]
    (既定: deptry-antes.txt と現在のフォルダ)

ファイルを読むだけで、インストールも削除も変更もしない。
固定の名前には依存しない。対象は deptry の出力から読み取り、import 名、
コマンド、extras はインストール済みのメタデータから調べる。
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
    try:  # pip に同梱されている
        from pip._vendor.packaging.requirements import InvalidRequirement, Requirement
    except ImportError:  # pip のない環境: deptry と一緒に入ったものを使う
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
EXTENSOES_DE_DADOS = {".json", ".html"}  # データセットでは数千個になることがある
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
# コードが特定の機能を使うと、別のライブラリが内部で読み込むオプション依存。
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
    """(元の表記のままの対象ライブラリ, requirements のファイル名) を返す。"""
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
    for d in metadata.distributions():  # 1 つのフォルダだけでなく、sys.path 全体を調べる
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
    """必須として要求する側と、オプションとして使う側。Python のバージョンと OS も考慮済み。"""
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

    # 他の依存が指定した extras は必須とみなす。例: torch は
    # cuda-toolkit[cublas] を要求するので、nvidia-cublas も必須になる。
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
    """.env の内容は決して表示しない。それ以外でも、機密情報らしい値は伏せる。"""
    if os.path.basename(caminho).lower().startswith(".env") or caminho.lower().endswith(".env"):
        return "(内容は非表示)"
    linha = re.sub(r"://[^/\s@]+@", "://***@", linha.strip())
    linha = re.sub(r"(?i)((?:password|passwd|senha|secret|token|api_?key|access_?key)[\w-]*[\"']?\s*[:=]\s*)\S+", r"\1***", linha)
    return linha[:110]


def linhas_de_texto_solto(texto):
    """docstring の行と、三重引用符で「コメントアウト」された行。使用とはみなさない。"""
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
# CUDA のメジャーバージョンごとの最低ドライバー (NVIDIA CUDA Compatibility のマイナーバージョン互換表)。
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
    """(ドライバーのバージョン, 対応する最大の CUDA, GPU 名)。照会のみで、GPU は確保しない。"""
    smi = shutil.which("nvidia-smi") or "/usr/lib/wsl/lib/nvidia-smi"
    linhas = executa(smi, "--query-gpu=driver_version,name", "--format=csv,noheader").strip().splitlines()
    pares = [[x.strip() for x in linha.split(",", 1)] for linha in linhas if "," in linha]
    if pares:
        m = re.search(r"CUDA[\w ]*Version\s*:\s*([\d.]+)", executa(smi))
        return pares[0][0], m.group(1) if m else None, [p[1] for p in pares]
    try:  # nvidia-smi はないが、ドライバーがマウントされているイメージ
        import ctypes
        v = ctypes.c_int()
        if ctypes.CDLL("libcuda.so.1").cuDriverGetVersion(ctypes.byref(v)) == 0:
            return "?", f"{v.value // 1000}.{v.value % 1000 // 10}", []
    except (OSError, AttributeError, ImportError):
        pass
    return None, None, []


def toolkit_da_imagem():
    """イメージに (pip 以外で) 入っている CUDA のバージョン。なければ None。"""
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
    """パッケージが使う CUDA のバージョンをファイルから読み取る。分からなければ None。"""
    if n == "torch":  # version.py をテキストとして読むだけで、torch は import しない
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
    """環境内の GPU 用ライブラリ: 名前 -> CUDA のバージョン (または None)。"""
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
        print("\n=== GPU / CUDA ===\n  GPU の形跡なし: ドライバー、イメージ内の CUDA、ライブラリのいずれもありません")
        return False
    print("\n=== GPU / CUDA ===")
    if driver:
        print(f"  コンテナから見える NVIDIA ドライバー: {driver}" + (f"、CUDA {maximo} まで対応" if maximo else "") + (f" | GPU {len(placas)} 枚: {placas[0]}" if placas else ""))
    else:
        print("  コンテナから見える NVIDIA ドライバー: なし")
    print(f"  イメージに入っている CUDA: {toolkit or 'なし'}")
    diretas = sorted(n for n in libs if n not in transitivas)
    print(f"  Python の GPU 用ライブラリ: {len(libs)} 個 (直接 {len(diretas)} 個、その依存 {len(libs) - len(diretas)} 個)")
    for n in diretas:
        print(f"    {n}=={dists[n].version}" + (f"  [CUDA {libs[n]}]" if libs[n] else ""))
    avisos = []
    if libs and not driver:
        if os.path.exists("/proc/driver/nvidia/version"):
            avisos.append("サーバーには NVIDIA ドライバーがありますが、このコンテナに GPU が渡されていません。compose の 'gpus' または 'deploy.resources' を確認してください。")
        else:
            avisos.append("GPU 用ライブラリがありますが、ドライバーが見えません。GPU のあるサーバーで実行して確認してください。")
    if driver and not libs:
        avisos.append("コンテナから GPU は見えますが、CUDA を使う Python ライブラリが入っていません。" + (" インストール済みの torch は CPU 版です。" if "torch" in dists else ""))
    familias = {}
    for n, v in sorted(libs.items(), key=lambda x: (x[0] in transitivas, x[0] != "torch", x[0])):
        if v:
            familias.setdefault(int(v.split(".")[0]), []).append(n)
    numero = int(driver.split(".")[0]) if driver and driver[0].isdigit() else None
    for f, nomes in sorted(familias.items()):
        minimo = DRIVER_MINIMO.get(f)
        baixo = (minimo and numero and numero < minimo) or (not numero and maximo and int(maximo.split(".")[0]) < f)
        if baixo:
            avisos.append(f"{', '.join(nomes[:3])} は CUDA {f} を使い、ドライバー {minimo or '?'} 以降が必要です。" + (f"現在は {driver} です。" if numero else f"現在のドライバーは CUDA {maximo} までの対応です。"))
    if len(familias) > 1:
        avisos.append("異なるメジャーバージョンの CUDA を使うライブラリが混在しています: " + "; ".join(f"CUDA {f}: {', '.join(x[:3])}" for f, x in sorted(familias.items())) + "。意図的な場合もありますが、確認してください。")
    if toolkit:
        fora = [n for n in diretas if n not in FAMILIA_TORCH and libs[n] and libs[n].split(".")[0] != toolkit.split(".")[0]]
        if fora:
            avisos.append(f"{', '.join(fora)} は、イメージの CUDA {toolkit} と合っていません。")
    for a in avisos:
        print(f"  注意: {a}")
    return bool(driver or toolkit)


def le_original(caminho, visitados=None):
    """元の requirements を読み、(opcoes, itens, avulsas, extras, travas) を返す。

    itens: 正規化した名前 -> .in 用の行。extras、バージョン範囲、
    URL、条件を含む。'==' による固定は travas に分けて持つ。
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
            continue  # その他のオプション (例: -c, --trusted-host) は .in に入れない
        else:
            try:
                r = Requirement(linha)
            except InvalidRequirement:
                avulsas.append(linha)  # ローカルパスまたは直接の URL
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
    """ローカル部分を除いて比べる: 2.5.1 と 2.5.1+cu121 は同じ固定とみなす。"""
    return a == b or a == b.split("+")[0]


def versao_so_da_imagem(versao):
    """例: NVIDIA のイメージに入っている 2.6.0a0+ecf3bae40a.nv25.1。どのインデックスにも存在しない。"""
    local = versao.partition("+")[2]
    return bool(local) and not re.fullmatch(r"(pt\d+)?(cu\d+|cpu|rocm[\d.]+)", local)


def escreve_sugestao(destino, lido, grupos, transitivas, dists):
    """requirements.in の提案を書き出す。先頭が '# ' の行は対象外。"""
    opcoes, itens, avulsas, _, travas = lido
    tem_original = bool(itens)
    divergentes = set()
    # ベースイメージに最初から入っていて、どのインデックスにも公開されていないバージョンのパッケージ。
    da_imagem = {n for _, _, _, nomes in grupos for n in nomes
                 if versao_so_da_imagem(dists[n].version) and not (itens.get(n) or {}).get("url")}
    grupos = [(c, t, a, {n: v for n, v in nomes.items() if n not in da_imagem}) for c, t, a, nomes in grupos]

    def linha(n, nota=""):
        """元の名前、extras、条件 + 現在動いているバージョン。"""
        i = itens.get(n) or {"nome": dists[n].metadata["Name"], "url": None, "marca": ""}
        notas = [nota] if nota else []
        if i["url"] and not i["url"].startswith("file:"):
            texto = f"{i['nome']} @ {i['url']}{i['marca']}"
        else:
            texto = f"{i['nome']}=={dists[n].version}{i['marca']}"
            if i["url"]:
                notas.append("ローカルファイルからインストール: 入手元を確認")
        if travas.get(n) and not mesma_versao(travas[n], dists[n].version):
            notas.append(f"元の requirements では {travas[n]} を指定")
            divergentes.add(n)
        if tem_original and n not in itens:
            notas.append("requirements.txt にはなかった")
        return texto, "; ".join(notas)

    saida = [
        "# triagem_deptry_ja.sh による提案。グループ 3 と 4 は、使うものだけ # を外してください。",
        "# # のない行 = 残す。  先頭に '# ' がある行 = 外す。",
        f"# バージョン: 現在インストールされ動作しているもの (Python {sys.version.split()[0]})。",
    ]
    if opcoes:
        saida += ["", "# パッケージのインデックス (元のファイルからコピー)"] + opcoes
    for tag in sorted({dists[n].version.split("+")[1] for n in FAMILIA_TORCH & set(dists) if re.search(r"\+(cu\d+|cpu)$", dists[n].version)}):
        if not any("download.pytorch.org" in o for o in opcoes):
            saida += ["", f"# 追加: torch +{tag} の入手先が元のファイルになく、PyPI にも存在しないため",
                      f"--extra-index-url https://download.pytorch.org/whl/{tag}"]
    if avulsas:
        saida += ["", "# パスまたは URL でインストール: 元のファイルからそのままコピー、解析はしていない"] + avulsas
    contagem = {}
    de_fora = []
    for chave, titulo, ativa, nomes in grupos:
        if not ativa and tem_original:  # 外す対象になるのは、元のファイルにあったものだけ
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
        saida += ["", "# --- ベースイメージに独自バージョンで入っているため、書かないこと。次の行は --gerar が読み取ります",
                  "#imagem-base: " + " ".join(sorted(da_imagem))]
    if voltam:
        saida += ["", f"# 元のファイルのうち {len(voltam)} 個は他のライブラリの依存です。必要なら --gerar で自動的に戻ります。"]
    if de_fora:
        saida += ["", f"# 使用の形跡がない {len(de_fora)} 個は、元のファイルにもありません (Dockerfile、ベースイメージ、手動インストールのいずれか):",
                  "#   " + ", ".join(sorted(de_fora))]
    if sumidas:
        saida += ["", "# --- 元のファイルにあるが、この環境には未インストール。必要なら # を外してください"]
        for n in sumidas:
            i = itens[n]
            versao = f" @ {i['url']}" if i["url"] else (f"=={travas[n]}" if n in travas else i["faixa"])
            saida.append(f"# {i['nome']}{versao}{i['marca']}")
    with open(destino, "w", encoding="utf-8") as f:
        f.write("\n".join(saida) + "\n")
    return contagem, len(itens), len(voltam), len(sumidas), len(avulsas), sorted(divergentes), sorted(da_imagem)


def sinal_de_uso(n, imports, pais, dists, codigo):
    """import せずに使われているオプション依存を探す: 既知の機能の利用、または親ライブラリのモジュール経由。"""
    if n in SINAIS_DE_USO:
        for caminho, texto in codigo:
            soltas = None
            for m in re.finditer(SINAIS_DE_USO[n], texto):
                linha = texto.count("\n", 0, m.start()) + 1
                inicio = texto.rfind("\n", 0, m.start()) + 1
                if soltas is None:
                    soltas = linhas_de_texto_solto(texto)
                if "#" not in texto[inicio:m.start()] and linha not in soltas:
                    return f"コードが {caminho}:{linha} で {m.group(0).strip('.(')} を使用"
    importa = re.compile(r"^\s*(?:from|import)\s+(?:" + "|".join(map(re.escape, sorted(imports))) + r")\b", re.M) if imports else None
    for pai in sorted(pais):
        topos = nomes_de_import(dists[pai])
        # プロジェクトが import している、親ライブラリの内部モジュール (例: django_tables2.export)。
        usados = {(m, c) for c, texto in codigo for m in re.findall(r"^\s*(?:from|import)\s+([\w.]+\.[\w.]+)", texto, re.M) if m.split(".")[0] in topos}
        for modulo, caminho in sorted(usados) if importa else []:
            pasta = modulo.replace(".", "/")
            for arq in dists[pai].files or []:
                if str(arq) == pasta + ".py" or str(arq).startswith(pasta + "/") and str(arq).endswith(".py"):
                    try:
                        with open(dists[pai].locate_file(arq), encoding="utf-8", errors="replace") as f:
                            if importa.search(f.read()):
                                return f"{caminho} が import する {modulo} が使用"
                    except OSError:
                        continue
    return ""


def main():
    saida = sys.argv[1] if len(sys.argv) > 1 else "deptry-antes.txt"
    raiz = sys.argv[2] if len(sys.argv) > 2 else "."
    if not os.path.isfile(saida):
        sys.exit(f"{os.getcwd()} に '{saida}' が見つかりません。先に同じフォルダで deptry を実行してください。")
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
            print("注意: プロジェクトが大きすぎるため、使用の形跡の検索を 200 MB で打ち切りました。結果は不完全な可能性があります。")
            break

    print(f"Python {sys.version.split()[0]} | 環境内のパッケージ {len(declarados)} 個 | {os.path.abspath(raiz)} のファイル {len(textos)} 個を確認")
    print(f"未使用の疑い {len(suspeitos)} 個: 直接 {len(raizes)} 個、他の依存 {len(transitivas)} 個、この環境に未インストール {len(ausentes)} 個")
    if len(ausentes) > len(suspeitos) / 3:
        print("注意: 対象の多くがインストールされていません。正しいコンテナですか?")
    if arq_req and arq_req.endswith(".toml"):
        print(f"注意: deptry は '{arq_req}' を読み、requirements を無視しました。--config に別の .toml を指定して実行してください。")
    pulados = re.findall(r"Skipping processing of (\S+)", open(saida, encoding="utf-8", errors="replace").read())
    if pulados:
        print(f"注意: deptry が読めないファイルが {len(pulados)} 件あり、その import は数えられていません: {', '.join(pulados[:5])}")
    if not textos:
        print("注意: ファイルを 1 つも読めませんでした。プロジェクトのフォルダを確認してください。")

    def fecho(nomes):
        """これらのパッケージが必要とするものすべて (自身を含む)。"""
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
        titulo = f"{s}  [import: {', '.join(sorted(imports)[:4]) or '-'} | コマンド: {', '.join(sorted(comandos)[:4]) or '-'}]"
        return {"titulo": titulo, "plugins": plugins, "forte": forte, "fraca": fraca, "opc": opc}

    libs_gpu = analisa_gpu(dists, declarados)
    gpu_vista = relata_gpu(libs_gpu, dists, {normaliza(x) for x in transitivas})

    # 使用中 = コードが import するもの + 独自の形跡があるもの + それらが必要とするもの。
    # オプション依存は、親のパッケージも使用中の場合だけ考慮する。
    fichas = {normaliza(s): analisa(s) for s in raizes + transitivas}
    nomes_raizes = {normaliza(s) for s in raizes}
    vivos = fecho(declarados - {normaliza(s) for s in suspeitos})
    codigo = [(c, x) for c, x in textos if c.endswith(".py")]
    citadas = {}  # 要求元がすべてなくなるが、プロジェクト内に名前が出てくる依存
    mudou = True
    while mudou:
        mudou = False
        for n in sorted(fichas, key=lambda x: x not in nomes_raizes):  # 直接のものを先に
            f = fichas[n]
            if n in vivos:
                continue
            # オプション依存というだけでは残さない。その機能を使っている形跡がある場合だけ残す。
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
                print(f"    {pai} のオプション依存、extra: {', '.join(extras[:4])}")
        if normaliza(f["titulo"].split("  [")[0]) in libs_gpu:
            print("    GPU/CUDA 用ライブラリ: import がなくても、実行時に他から読み込まれる可能性あり")
        if f["plugins"]:
            print(f"    プラグインの登録先: {', '.join(f['plugins'][:4])}")
        if f.get("sinal"):
            print(f"    {f['sinal']}")
        for linha in f["forte"][:MAX_OCORRENCIAS]:
            print(f"    {linha}")
        if len(f["forte"]) > MAX_OCORRENCIAS:
            print(f"    ... ほか {len(f['forte']) - MAX_OCORRENCIAS} 件")
        if f["fraca"]:
            print(f"    コメントまたは文書内の記述のみ: {f['fraca'][0]}")

    com = [f for n, f in fichas.items() if n in nomes_raizes and n in vivos]
    so_opcionais = {n for n, f in fichas.items() if n in nomes_raizes and n not in vivos and (set(f["opc"]) & vivos or f["plugins"])}
    sem = [f for n, f in fichas.items() if n in nomes_raizes and n not in vivos and n not in so_opcionais]
    print(f"\n=== 使用の形跡あり: 判断の前に要確認 ({len(com)} 個) ===")
    for f in com:
        imprime(f)
    if citadas:
        print(f"\n=== プロジェクト内に記述がある間接的な依存: 実際に使うなら requirements.in に記載 ({len(citadas)} 個) ===")
        for f in citadas.values():
            imprime(f)
    print(f"\n=== オプション依存のみ: 必須とするものがなく、使用の形跡もなし ({len(so_opcionais)} 個) ===")
    for n in sorted(so_opcionais):
        imprime(fichas[n])
    print(f"\n=== 使用の形跡なし: 削除候補、最終テストで要確認 ({len(sem)} 個) ===")
    for f in sem:
        print(f"  {f['titulo']}")
        if f["fraca"]:
            print(f"    コメントまたは文書内の記述のみ: {f['fraca'][0]}")
    print(f"\n=== 間接的な依存: 記載は不要。必要とする側と一緒に残るか、外れる ({len(transitivas) - len(citadas)} 個) ===")
    print("  " + (", ".join(t for t in transitivas if normaliza(t) not in citadas) or "-"))
    usados = sorted(declarados - {normaliza(s) for s in suspeitos})
    print(f"\n=== コードで import されているもの ({len(usados)} 個) ===")
    print("  " + (", ".join(usados) or "-"))
    if ausentes:
        print(f"\n=== この環境に未インストール ({len(ausentes)} 個) ===\n  " + ", ".join(ausentes))

    destino = os.environ.get("TRIAGEM_SUGESTAO")
    if not destino:
        return

    original = os.environ.get("TRIAGEM_REQUISITOS")
    lido = le_original(original) if original else ([], {}, [], {}, {})
    _, itens, _, extras_pedidos, _ = lido

    def vem_por_extra(n, f):
        """例: 元のファイルが uvicorn[standard] を指定している場合の uvloop。"""
        return n not in itens and any({normaliza(e) for e in ex} & extras_pedidos.get(p, set()) for p, ex in f["opc"].items())

    def nota_citada(f):
        locais = [":".join(o.split(":", 2)[:2]) for o in f["forte"]]
        # 最も役立つ形跡を先に: 設定ファイルよりもコードと実行ファイルを優先する。
        locais.sort(key=lambda x: not re.search(r"(\.py|\.sh|Dockerfile[^/]*|compose[^/]*\.ya?ml):", x))
        if locais and all(ARQUIVO_DE_TESTE.search(x) for x in locais):
            return f"テストのみ ({locais[0]}): requirements-dev.in への移動を検討"
        fora = next((x for x in locais if not ARQUIVO_DE_TESTE.search(x)), None)
        return f"{fora} に記述" if fora else f["sinal"]

    def nota_opcional(f):
        pais = sorted(p for p in f["opc"] if p in vivos)[:3]
        return ", ".join(pais) + " のオプション依存" if pais else f"プラグインの登録先: {', '.join(f['plugins'][:2])}"

    def nota_gpu(n):
        return f"CUDA {libs_gpu[n]}" if libs_gpu.get(n) else "GPU"

    so_mortas = {}
    if os.path.isfile(os.environ.get("TRIAGEM_IMPORTS", "")):
        with open(os.environ["TRIAGEM_IMPORTS"], encoding="utf-8") as f:
            so_mortas = json.load(f)["so_mortas"]

    def so_o_import(n, onde):
        """このライブラリの形跡は、未使用の import だけか?"""
        f = fichas.get(n)
        return n in usados or (n in nomes_raizes and f["forte"] and not f["plugins"]
                               and all(":".join(o.split(":", 2)[:2]) in onde for o in f["forte"]))

    so_mortas = {n: onde for n, onde in so_mortas.items() if so_o_import(n, onde)}
    vivas = {n: f for n, f in fichas.items() if n in nomes_raizes and n in vivos and n not in so_mortas}
    fortes = {n: nota_citada(f) for n, f in vivas.items() if f["forte"] or f.get("sinal")}
    fortes.update({n: nota_citada(f) for n, f in citadas.items() if n not in so_mortas})
    grupos = [
        ("importadas", "1. コードで import されている: 残す", True, {n: nota_gpu(n) if n in libs_gpu else "" for n in usados if n not in so_mortas}),
        ("so_mortas", "1b. import されているが未使用: import を削除するまで残す。削除後、仕分けをやり直してください", True,
         {n: ", ".join(onde[:2]) + (f" ほか {len(onde) - 2} 件" if len(onde) > 2 else "") + " で未使用" for n, onde in so_mortas.items()}),
        ("citadas", "2. プロジェクト内に記述がある: 残す", True, fortes),
        ("opcionais", "3. オプション依存のみ: 必須とするものがないため外す。その機能を使うなら # を外してください", False,
         {n: nota_opcional(fichas[n]) for n in so_opcionais if n not in so_mortas and not vem_por_extra(n, fichas[n])}),
        ("gpu", "import のない GPU/CUDA 用: 実行時に他から読み込まれる可能性があるため残す" if gpu_vista else
         "import のない GPU/CUDA 用: 念のため残す。ここでは GPU が見つからなかったため、CPU だけで動かすなら # を付けてください", True,
         {n: nota_gpu(n) for n in vivas if n in libs_gpu and n not in fortes}),
        ("sem", "4. 使用の形跡なし: 外す。残したいものは # を外してください", False,
         {n: "" for n in fichas if n in nomes_raizes and n not in vivos and n not in so_opcionais and n not in so_mortas}),
    ]
    c, orig, voltam, sumidas, avulsas, divergentes, da_imagem = escreve_sugestao(
        destino, lido, grupos, {normaliza(x) for x in transitivas}, dists)
    print("\n=== requirements.in の提案 ===")
    print(f"  残す: import あり {c['importadas']}" + (f" + 未使用の import のみ {c['so_mortas']}" if c["so_mortas"] else "") + f" + 記述あり {c['citadas']}"
          + (f" + import のない GPU 用 {c['gpu']}" if c["gpu"] else ""))
    print(f"  外す (# 付き): オプション依存のみ {c['opcionais']} + 形跡なし {c['sem']}")
    if orig:
        print(f"  元の requirements は {orig} 個。うち {voltam} 個は他のライブラリの依存、{sumidas} 個は未インストール")
    else:
        print("  注意: 元の requirements が見つからず、[standard] などの extras を復元できませんでした。--requisitos ファイル で指定してください。")
    if divergentes:
        print(f"  注意: {len(divergentes)} 個は、インストール済みのバージョンが元の指定と異なります。インストール済みの方を採用します: {', '.join(divergentes[:6])}")
    if da_imagem:
        print(f"  ベースイメージに独自バージョンで入っているもの: {', '.join(da_imagem)}")
    if avulsas:
        print(f"  パスまたは URL でインストールされた {avulsas} 個は、解析せずにそのままコピーしました")


if __name__ == "__main__":
    main()
FIM_TRIAGEM

# ----------------------------------------------------------- mapa_imports.py
cat > "$INTERNO/mapa_imports.py" <<'FIM_MAPA'
"""プロジェクト内の .py の import をすべて一覧にし、使われていないものを抜き出す。

ruff (F401) は「各ファイルの中で」使われていないものを示す。ここではそれを
プロジェクト全体と照合し、他のファイルが利用しているものや、import されるだけで
働くものを削除候補にしないようにする。ファイルを読むだけで、削除も変更もしない。
"""
import ast
import io
import json
import os
import re
import sys
import sysconfig
import tokenize
import unicodedata
from types import SimpleNamespace

import triagem_deptry as base

USADO, MORTO, EXCECAO, SEM_MOTIVO = "使用中", "未使用", "例外", "理由なし"
# import するだけで機能するもの。名前はコード中に現れない。
AGEM_AO_IMPORTAR = {
    "readline", "rlcompleter", "gevent", "eventlet", "mpl_toolkits", "sklearn.experimental", "tensorflow_text",
    "intel_extension_for_pytorch", "unsloth", "pillow_heif", "pillow_avif", "scienceplots", "japanize_matplotlib",
}
USAM_CUDA_DO_TORCH = {"onnxruntime", "cupy", "ctranslate2", "faiss", "faster_whisper", "ctypes"}
NAO_E_MOTIVO = re.compile(
    r"#|\b(ruff|flake8):|\bnoqa\b(\s*:\s*[A-Z]+[0-9]+([,\s]+[A-Z]+[0-9]+)*)?|\btype:\s*ignore(\[[^\]]*\])?"
    r"|\b(pylint|isort|pyright|mypy|fmt|yapf)\s*:\s*\S+|\bpragma:\s*no\s*cover", re.I)


def e_padrao(topo):
    """Python 標準のモジュールか?"""
    if hasattr(sys, "stdlib_module_names"):
        return topo in sys.stdlib_module_names
    pasta = sysconfig.get_paths()["stdlib"]  # Python 3.8 と 3.9
    return (topo in sys.builtin_module_names or os.path.exists(os.path.join(pasta, topo + ".py"))
            or os.path.isdir(os.path.join(pasta, topo))
            or any(a.startswith(topo + ".") for a in os.listdir(os.path.join(pasta, "lib-dynload"))))


class Nome:
    """import 文で取り込まれる 1 つの名前。"""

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
    """構文エラーのあるファイル用の代替手段: コードを解釈せずに import の行を探す。"""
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
        fila = [(arvore, False, False, None)]  # (ノード, try の中か, if TYPE_CHECKING の中か, 同じブロックの文)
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
        """該当行のコメントから noqa などを除いたもの。これが例外の理由になる。"""
        achados = []
        try:
            for t in tokenize.generate_tokens(io.StringIO(self.texto).readline):
                if t.type == tokenize.COMMENT and inicio <= t.start[0] <= fim:
                    achados.append(t.string)
        except (tokenize.TokenError, IndentationError):
            pass
        resto = NAO_E_MOTIVO.sub(" ", " ".join(achados)).strip(" -:;,.()")
        return resto if len(re.findall(r"[^\W\d_]", resto)) >= 3 or re.search(r"[ぁ-んァ-ヶ一-龠々]{2}", resto) else ""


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
            elif caminho.endswith(".ipynb"):  # ノートブックは「使用」とみなすが、一覧には載せない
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
        """import されたモジュールはこのプロジェクトのものか? 判断できない場合はプロジェクト側とみなす。"""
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
            return "プロジェクト内"
        if e_padrao(nome.topo):
            return "Python 標準"
        libs = sorted(self.provedores.get(nome.topo, ()))
        if not libs:
            return "未インストール"
        return f"ライブラリ {libs[0]}" if len(libs) == 1 else f"{len(libs)} 個のライブラリのいずれか"

    def indexa(self):
        """どのファイルがどこから名前を取り込んでいるか。モジュールパスの末尾だけを比べ、迷う場合は「使用」とみなす。"""
        self.pegam, self.acessam = {}, {}
        for c, a in self.arquivos.items():
            for n in a.nomes:
                if isinstance(n.comando, ast.ImportFrom):
                    self.pegam.setdefault((n.modulo.split(".")[-1], n.alias.name), []).append((c, n))
            for par in a.acessos:
                self.acessam.setdefault(par, set()).add(c)

    def outro_usa(self, arquivo, nome):
        """この名前をここから取り込んでいる別ファイルの (場所, 実際に使っているか)。"""
        pegam = [(c, n) for alvo in (nome.local, "*") for c, n in self.pegam.get((arquivo.modulo, alvo), []) if c != arquivo.caminho]
        for c, n in pegam:
            if n.estado != MORTO:
                return f"{c}:{n.linha}", True
        outros = self.acessam.get((arquivo.modulo, nome.local), set()) - {arquivo.caminho}
        if outros:
            return min(outros), True
        return (f"{pegam[0][0]}:{pegam[0][1].linha}", False) if pegam else ("", False)


def razao_para_cuidado(p, a, n):
    """ファイル内では未使用でも、この import が実は必要かもしれない理由。なければ空文字。"""
    outro, _ = p.outro_usa(a, n)
    if outro:
        return f"{outro} がここから '{n.local}' を取り込んでいますが、そちらでも未使用です。先にそちらを削除してください"
    if a.caminho.endswith("__init__.py"):
        return "__init__.py 内にあり、パッケージの公開窓口かもしれません。その場合は __all__ に書いてください"
    if n.no_try:
        return "try の中にあり、ライブラリの有無を調べるためだけのものかもしれません"
    if n.local in a.argumentos and base.ARQUIVO_DE_TESTE.search(a.caminho):
        return "テストの引数になっており、pytest の fixture と思われます"
    # 同じモジュールが引き続きここで import されるなら、この名前を外しても影響はない。
    if any(o is not n and o.estado == USADO and o.modulo == n.modulo for o in a.nomes):
        return ""
    if any(n.completo == x or n.completo.startswith(x + ".") for x in AGEM_AO_IMPORTAR):
        return "import するだけで機能することが多いライブラリです"
    if n.topo == "torch" and any(o.topo in USAM_CUDA_DO_TORCH for o in a.nomes):
        return "他のライブラリより先に CUDA を読み込むためのものかもしれません"
    if p.do_projeto(a, n):
        return "プロジェクト内のモジュールです。import 時に登録や実行を何も行わない場合のみ削除してください"
    return ""


def analisa(raiz, dists, com_noqa, sem_noqa):
    """com_noqa: noqa を尊重した ruff の結果。sem_noqa: noqa を無視した結果。"""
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
    marca(sem_noqa, SEM_MOTIVO)  # ここで残るのは noqa で隠れていたものだけ
    p.indexa()
    mudou = True
    while mudou:  # a.py が b.py から、b.py が c.py から取り込む場合
        mudou = False
        for a in p.arquivos.values():
            for n in a.nomes:
                if n.estado == MORTO:
                    onde, usa = p.outro_usa(a, n)
                    if usa:
                        n.estado, n.motivo, mudou = USADO, f"{onde} で使用", True
    for a in p.arquivos.values():
        for n in a.nomes:
            if n.estado == MORTO:
                n.cuidado = razao_para_cuidado(p, a, n)
    p.uso = {}  # ライブラリ -> {"vivos": [...], "mortos": [...]}
    for c, a in p.arquivos.items():
        for n in a.por_texto:  # 読めないファイル: 迷う場合は「使用」とみなす
            for b in p.bibliotecas(a, n):
                p.uso.setdefault(b, {"vivos": [], "mortos": []})["vivos"].append(f"{c}:{n.linha}")
        for n in a.nomes:
            for b in p.bibliotecas(a, n):
                p.uso.setdefault(b, {"vivos": [], "mortos": []})["mortos" if n.estado == MORTO else "vivos"].append(f"{c}:{n.linha}")
    for b, u in p.uso.items():
        if any(b in p.provedores.get(t, ()) for t in p.em_notebook):
            u["vivos"].append("notebook")
    # import されているが未使用: その import がすべて使われていないもの。
    p.so_mortas = {b: u["mortos"] for b, u in p.uso.items() if u["mortos"] and not u["vivos"]}
    return p


def alinha(texto, largura):
    """全角文字を 2 桁として数え、列をそろえる。"""
    return texto + " " * (largura - sum(2 if unicodedata.east_asian_width(x) in "WF" else 1 for x in texto))


def escreve_mapa(p, destino):
    s = ["IMPORT 一覧: .py ファイル内のすべての import と from", ""]
    for c, a in sorted(p.arquivos.items()):
        if not a.nomes:
            continue
        s.append(c)
        s += [f"  {n.linha:>5} 行目  {alinha(n.estado, 8)}  {n.prefixo + n.texto:<50}  {p.origem(a, n)}" + (f"  ({n.motivo})" if n.motivo else "") for n in a.nomes]
        s.append("")
    s += ["ライブラリ別 (import されている回数)", ""]
    for b, u in sorted(p.uso.items()):
        s.append(f"  {b:<30} 使用中 {len(u['vivos']):>4}, 未使用 {len(u['mortos']):>4}" + ("   <- 未使用の import のみ" if b in p.so_mortas else ""))
    with open(destino, "w", encoding="utf-8") as f:
        f.write("\n".join(s) + "\n")


def escreve_tarefas(p, destino):
    """ファイルと行ごとの作業リスト。(削除するもの, 要確認, 理由なし) の件数を返す。"""
    tirar, conferir, conta = [], [], {"tirar": 0, "conferir": 0}
    for c, a in sorted(p.arquivos.items()):
        grupos = {}
        # どの名前も使われていない import 文: 文ごと削除できる。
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
                linhas.append(f"  [ ] {linha} 行目: {nomes[0].prefixo}{', '.join(n.texto for n in todos)}")
                if len(nomes) < len(todos):
                    linhas.append(f"        これだけ削除: {', '.join(n.texto for n in nomes)}")
                elif nomes[0].bloco and all(id(x) in inteiros for x in nomes[0].bloco):
                    linhas.append("        ブロックが空になりエラーになります。代わりに pass を書いてください")
                if cuidado:
                    linhas.append(f"        確認が必要な理由: {cuidado}")
                presas = sorted({b for n in nomes for b in p.bibliotecas(a, n) if b in p.so_mortas})
                if presas:
                    linhas.append(f"        プロジェクト内で他に使っている箇所がないライブラリ: {', '.join(presas)}")
            if linhas:
                lista += [c] + linhas + [""]
    sem_motivo = [f"  [ ] {c} の {n.linha} 行目: {n.prefixo}{n.texto}" for c, a in sorted(p.arquivos.items()) for n in a.nomes if n.estado == SEM_MOTIVO]
    s = []
    if tirar:
        s += [f"=== 1. 未使用: コメントアウトし、システムをテストしてから削除 ({conta['tirar']} 件) ===", ""] + tirar
    if conferir:
        s += [f"=== 2. ファイル内では未使用だが、必要な可能性あり: 先に要確認 ({conta['conferir']} 件) ===", ""] + conferir
    if sem_motivo:
        s += [f"=== 3. 理由のない例外: noqa の後に理由を書いてください ({len(sem_motivo)} 件) ===",
              "  例: import x  # noqa: F401  # モデルを登録するため", ""] + sem_motivo + [""]
    if p.ilegiveis:
        s += [f"=== 構文エラーのあるファイル: 先に修正してください ({len(p.ilegiveis)} 件) ===",
              "  import をコメントアウトした直後なら、ブロックが空になった可能性があります。代わりに pass を書いてください。", ""]
        s += [f"  {c}: {m}" for c, m in sorted(p.ilegiveis.items())] + [""]
    if p.so_mortas:
        s += [f"=== import されているが未使用のライブラリ ({len(p.so_mortas)} 件) ===", "  " + ", ".join(sorted(p.so_mortas)), ""]
    if not (tirar or conferir or sem_motivo or p.ilegiveis):
        s = ["未対応の未使用 import はありません。仕分けに進めます。", ""] + s
    with open(destino, "w", encoding="utf-8") as f:
        f.write("\n".join(s))
    return conta["tirar"], conta["conferir"], len(sem_motivo)


def confere_lista(p, novo, da_imagem):
    """最終リストにないのに .py がまだ import しているライブラリ: (停止の原因になるもの, 警告のみ)。"""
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
    """最終リストの各パッケージについて、コードに至るまでの経路: (理由, コメントアウトされた import)。"""
    _, itens, _, extras, _ = base.le_original(os.path.join(raiz, "requirements.in"))
    presentes = {n for n in base.le_requisitos(novo) if n in dists}
    exige, _ = base.relacoes(dists, extras)

    def raiz_de(n):
        u = p.uso.get(n, {"vivos": [], "mortos": []})
        if u["vivos"]:
            return f"({u['vivos'][0]} で import)"
        return f"({u['mortos'][0]} に未使用の import)" if u["mortos"] else "(requirements.in に記載、import なし)"

    motivo = {}
    # コードが使うものを先に処理する。これで、経路があれば必ずコードまでたどって表示できる。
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
                f.write(f"注意: 未使用の import がまだ {pendentes} 件あります。該当するライブラリはリストに残しました。--imports で確認できます。\n")
            if p.ilegiveis:
                f.write(f"注意: 構文エラーのある .py が {len(p.ilegiveis)} 件あります: {', '.join(sorted(p.ilegiveis)[:5])}\n")
            for b, onde in sorted(avisam.items()):
                f.write(f"注意: {b} は削除されますが、テストまたは try の中にまだ残っています: {', '.join(onde[:3])}\n")
        motivo, comentados = por_que_ficou(p, raiz, dists, novo)
        with open(os.path.join(saida, "por-que-ficou.txt"), "w", encoding="utf-8") as f:
            f.write("各パッケージが最終リストに残った理由。矢印 A <- B は「A は B に必要とされている」の意味。\n\n")
            for n, m in sorted(motivo.items()):
                f.write(f"{n} {m}\n")
        with open(os.path.join(interno, "comentados.txt"), "w", encoding="utf-8") as f:
            for n, onde in sorted(comentados.items()):
                f.write(f"  {n} {motivo[n]}\n")
        if quebram:
            with open(os.path.join(saida, "bloqueio.txt"), "w", encoding="utf-8") as f:
                for b, onde in sorted(quebram.items()):
                    f.write(f"  {b}: {', '.join(onde[:5])} で import" + (f" ほか {len(onde) - 5} 件" if len(onde) > 5 else "") + "\n")
        return
    escreve_mapa(p, os.path.join(saida, "imports-mapa.txt"))
    tirar, conferir, sem_motivo = escreve_tarefas(p, os.path.join(saida, "imports-a-revisar.txt"))
    total = sum(len(a.nomes) for a in p.arquivos.values())
    with open(os.path.join(interno, "imports.json"), "w", encoding="utf-8") as f:
        json.dump({"so_mortas": p.so_mortas, "pendentes": tirar + conferir + len(p.ilegiveis)}, f)
    with open(os.path.join(interno, "resumo-imports.txt"), "w", encoding="utf-8") as f:
        f.write(f".py ファイル {sum(bool(a.nomes) for a in p.arquivos.values())} 個に import {total} 件: "
                f"未使用 {tirar} 件、要確認 {conferir} 件、理由のない例外 {sem_motivo} 件"
                + (f"、構文エラーのあるファイル {len(p.ilegiveis)} 件" if p.ilegiveis else "") + "\n")


if __name__ == "__main__":
    main()
FIM_MAPA

# ---------------------------------------------------------------- dentro.sh
# 解析対象の環境内で動く。イメージに bash がない場合があるため、純粋な sh で書いている。
cat > "$INTERNO/dentro.sh" <<'FIM_DENTRO'
#!/bin/sh
set -eu
PROJ=${1:?}; OUT=${2:?}; PY=${3:-}; DONO=${4:-}; REQ=${5:-}; MODO=${6:-triar}
INT="$OUT/interno"; FERR="$INT/ferramentas"
falha() { echo "エラー: $*" >&2; exit 1; }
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
[ -n "$PY" ] || falha "Python が見つかりません。--python パス で指定してください。"
"$PY" -c 'import sys; sys.exit(sys.version_info < (3, 8))' || falha "$PY は Python 3.8 以降である必要があります"
echo "$PY" > "$INT/python.txt"

mkdir -p "$INT/temporarios"
export TMPDIR="$INT/temporarios" PIP_NO_CACHE_DIR=1 PIP_USER=0 PIP_REQUIRE_VIRTUALENV=0 PYTHONDONTWRITEBYTECODE=1
export PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_ROOT_USER_ACTION=ignore PIP_NO_INPUT=1 PYTHONUTF8=1
if [ -f "$INT/ca.crt" ]; then export PIP_CERT="$INT/ca.crt" SSL_CERT_FILE="$INT/ca.crt" REQUESTS_CA_BUNDLE="$INT/ca.crt"; fi

instala() {  # 別のフォルダにインストールし、解析対象の環境には触れない
  if "$PY" -m pip --version >/dev/null 2>&1; then
    "$PY" -m pip install -q --target "$FERR" "$@" > "$INT/instalacao.log" 2>&1 || true
  elif command -v uv >/dev/null 2>&1; then
    uv pip install -q --python "$PY" --target "$FERR" "$@" > "$INT/instalacao.log" 2>&1 || true
  elif "$PY" -m venv "$INT/temporarios/venv" > "$INT/instalacao.log" 2>&1; then
    "$INT/temporarios/venv/bin/python" -m pip install -q --target "$FERR" "$@" >> "$INT/instalacao.log" 2>&1 || true
  fi
  if ! [ -d "$FERR/$1" ]; then
    tail -n 5 "$INT/instalacao.log" >&2 2>/dev/null || true
    falha "$1 をインストールできませんでした。PyPI への接続、プロキシ、PIP_INDEX_URL、--ca を確認してください。"
  fi
}

echo "==> 環境: $("$PY" -c 'import sys; print(sys.prefix, "| Python", sys.version.split()[0])')"

mapeia_imports() {  # $1: imports または gerar
  versao=$("$PY" -c 'import sys; print("py3%d" % min(sys.version_info[1], 14))')
  set -- "$1" check --select F401 --isolated --no-cache --no-respect-gitignore --target-version "$versao" \
    --output-format json --extend-exclude triagem-deptry --extend-exclude triagem_deptry.py --extend-exclude '*.ipynb' .
  alvo=$1; shift
  "$FERR/bin/ruff" "$@" > "$INT/ruff.json" 2> "$INT/ruff.log" || true
  "$FERR/bin/ruff" "$@" --ignore-noqa > "$INT/ruff-sem-noqa.json" 2>> "$INT/ruff.log" || true
  if ! [ -s "$INT/ruff.json" ]; then tail -n 5 "$INT/ruff.log" >&2; falha "ruff が正常に終了しませんでした。"; fi
  TRIAGEM_FERRAMENTAS="$FERR" "$PY" "$INT/mapa_imports.py" "$alvo" . "$OUT" "$INT"
}

if [ "$MODO" = imports ]; then
  echo "==> ruff を一時フォルダにダウンロードしています"
  instala ruff packaging
  cd "$PROJ"
  echo "==> .py ファイルの import を調べています"
  mapeia_imports imports
  exit 0
fi

if [ "$MODO" = gerar ]; then
  echo "==> uv と ruff を一時フォルダにダウンロードしています"
  instala uv ruff packaging
  if [ -n "${PIP_INDEX_URL:-}" ]; then export UV_DEFAULT_INDEX="$PIP_INDEX_URL"; fi
  if [ -n "${PIP_EXTRA_INDEX_URL:-}" ]; then export UV_EXTRA_INDEX_URL="$PIP_EXTRA_INDEX_URL"; fi
  export UV_NO_CACHE=1 UV_PYTHON_DOWNLOADS=never UV_CUSTOM_COMPILE_COMMAND="triagem_deptry_ja.sh --gerar"
  # 追加インデックス (例: PyTorch/CUDA) がある場合、uv はそのパッケージを持つ最初のインデックス
  # しか見ない。このオプションで pip と同じ動作にする。インデックスは最終リストにも必要。
  set --
  if grep -qE '^(-i|--index-url|--extra-index-url|-f|--find-links)' "$PROJ/requirements.in"; then
    set -- --index-strategy unsafe-best-match --emit-index-url --emit-find-links
  fi
  sed -n 's/^#imagem-base: //p' "$PROJ/requirements.in" | tr ' ' '\n' > "$INT/imagem-base.txt"
  if grep -q . "$INT/imagem-base.txt"; then set -- "$@" --excludes "$INT/imagem-base.txt"; fi
  cd "$PROJ"
  echo "==> requirements.in をコンパイルしています"
  "$FERR/bin/uv" pip compile -q --python "$PY" "$@" requirements.in \
    -c "$OUT/requirements.antes.txt" -o "$INT/novo.txt" > /dev/null || falha "uv がリストを生成できませんでした (上のメッセージを参照)。"
  echo "==> 削除されるライブラリを import している .py が残っていないか確認しています"
  mapeia_imports gerar
  if ! [ -f "$OUT/bloqueio.txt" ]; then cp "$INT/novo.txt" "$OUT/requirements.novo.txt"; fi
  exit 0
fi

# 環境の記録は、ツールを入れる前に取る。ツールは別のフォルダに入れる。
"$PY" "$INT/lista.py" > "$INT/lista.txt"
"$PY" "$INT/lista.py" --tudo > "$OUT/requirements.antes.txt"
grep -q "==" "$INT/lista.txt" || falha "$PY にはパッケージが 1 つもインストールされていません。正しい Python ですか?"

echo "==> deptry と ruff を一時フォルダにダウンロードしています"
instala deptry ruff

cd "$PROJ"
echo "==> .py ファイルの import を調べています"
mapeia_imports imports

echo "==> deptry を実行しています"
# 中立的な設定: [project] を含む pyproject があると、deptry はリストを無視してしまう。
# 空にはできない。Python 3.8/3.9 用の deptry が結果を出力しなくなるため。
# 追加の除外: 一般的でない名前の venv は、プロジェクトのコードとみなされてしまう。
printf '[tool.deptry]\nignore_notebooks = false\n' > "$INT/neutro.toml"
PYTHONPATH="$FERR${PYTHONPATH:+:$PYTHONPATH}" "$PY" -m deptry . --no-ansi \
  --config "$INT/neutro.toml" --requirements-files "$INT/lista.txt" \
  --extend-exclude '(^|.*/)(site-packages|dist-packages|node_modules|triagem-deptry)/.*|(^|.*/)triagem_deptry\.py' \
  > "$OUT/deptry-antes.txt" 2>&1 || true
if ! grep -qE '^(Found [0-9]+ dependency issue|Success!)' "$OUT/deptry-antes.txt"; then
  tail -n 5 "$OUT/deptry-antes.txt" >&2
  falha "deptry が正常に終了しませんでした。deptry-antes.txt を確認してください。"
fi

echo "==> プロジェクトと照合しています"
TRIAGEM_FERRAMENTAS="$FERR" TRIAGEM_LISTA="$INT/lista.txt" TRIAGEM_REQUISITOS="$REQ" \
  TRIAGEM_IMPORTS="$INT/imports.json" TRIAGEM_SUGESTAO="$OUT/requirements.in.sugerido" "$PY" "$INT/triagem_deptry.py" "$OUT/deptry-antes.txt" . > "$OUT/triagem.txt"
if ! grep -q '"pendentes": 0' "$INT/imports.json"; then
  printf '\n注意: %sこれらがあると、不要なライブラリが見つかりません。先に imports-a-revisar.txt を片付けてから、仕分けをやり直してください。\n' "$(cat "$INT/resumo-imports.txt")
" >> "$OUT/triagem.txt"
fi
FIM_DENTRO

# ---------------------------------------------------------------- 実行
if [ -z "$SERVICO" ]; then
  sh "$INTERNO/dentro.sh" "$PROJETO" "$SAIDA" "$PYTHON" "${SUDO_UID:+$SUDO_UID:$SUDO_GID}" "$REQUISITOS" "$MODO"
else
  # rootless Docker では、コンテナの root がそのまま自分のユーザーになる。
  DONO="${SUDO_UID:-$(id -u)}:${SUDO_GID:-$(id -g)}"
  if docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then DONO=""; fi
  chmod 777 "$SAIDA" "$INTERNO"  # イメージが一般ユーザーで動く場合があるため
  chmod a+r "$INTERNO"/*
  VARS=()
  for v in HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy PIP_INDEX_URL PIP_EXTRA_INDEX_URL PIP_TRUSTED_HOST; do
    if [ -n "${!v:-}" ]; then VARS+=(-e "$v"); fi
  done
  passo "'$SERVICO' の使い捨てコンテナを起動しています (プロジェクトは読み取り専用でマウント)"
  if ! "${COMPOSE[@]}" run --rm --no-deps -T ${VARS[@]+"${VARS[@]}"} \
      -v "$PROJETO:/projeto:ro" -v "$SAIDA:/saida" -w / --entrypoint sh "$SERVICO" \
      /saida/interno/dentro.sh /projeto /saida "$PYTHON" "$DONO" "$REQUISITOS" "$MODO" </dev/null 2>"$SAIDA/erros.log"; then
    grep -avE '^ *Container ' "$SAIDA/erros.log" | tail -n 12 >&2
    chmod 755 "$SAIDA" "$INTERNO"
    erro "コンテナ内の解析に失敗しました (ログ: triagem-deptry/erros.log)"
  fi
  chmod 755 "$SAIDA" "$INTERNO"
  # イメージが一般ユーザーで動く場合、ファイルの所有者はそのユーザーになっている。
  for f in "$SAIDA"/*.txt "$SAIDA"/*.sugerido; do [ -f "$f" ] || continue; cp "$f" "$f.novo" && mv -f "$f.novo" "$f"; done

  # 稼働中のコンテナに手動で入れたパッケージは、イメージには存在しない。
  CID=""
  if [ "$MODO" = triar ]; then CID=$("${COMPOSE[@]}" ps -q "$SERVICO" 2>/dev/null | head -n 1 || true); fi
  if [ -n "$CID" ] && docker exec -i "$CID" "$(cat "$INTERNO/python.txt")" - < "$INTERNO/lista.py" > "$INTERNO/em-uso.txt" 2>/dev/null; then
    DIFERENCA=$(LC_ALL=C comm -13 <(LC_ALL=C sort "$INTERNO/lista.txt") <(LC_ALL=C sort "$INTERNO/em-uso.txt"))
    if [ -n "$DIFERENCA" ]; then
      printf '\n注意: 稼働中のコンテナには、イメージにないパッケージが入っています。次回の再ビルドで消え、\n今回の解析にも含まれていません。必要なものは requirements.in に書いてください:\n%s\n' "$DIFERENCA" >> "$SAIDA/triagem.txt"
    fi
  fi
fi
RESUMO=$(cat "$INTERNO/resumo-imports.txt" 2>/dev/null || true); AVISOS=$(cat "$INTERNO/avisos.txt" 2>/dev/null || true)
COMENTADOS=$(cat "$INTERNO/comentados.txt" 2>/dev/null || true)
rm -rf "${SAIDA:?}/interno"

if [ "$MODO" = imports ]; then
  printf '\n%s\n\n' "$RESUMO"
  head -n 120 "$SAIDA/imports-a-revisar.txt"
  if [ "$(wc -l < "$SAIDA/imports-a-revisar.txt")" -gt 120 ]; then printf '... 続きはファイルを参照してください\n'; fi
  printf '\n作業リスト: %s\n全体の一覧: %s\n' "$SAIDA/imports-a-revisar.txt" "$SAIDA/imports-mapa.txt"
  if [ -n "$SUGESTAO_VELHA" ]; then printf '以前の requirements.in の提案は、今回の整理より前のものなので削除しました。\n'; fi
  if grep -q '^未対応の未使用 import はありません' "$SAIDA/imports-a-revisar.txt"; then printf '次の手順: --imports を付けずに、このスクリプトをもう一度実行してください。新しい requirements.in の提案はそこで作られます。\n'
  else printf '何も変更していません。リストを片付けてシステムをテストし、もう一度 --imports を付けて実行してください。\n'; fi
  exit 0
fi

if [ "$MODO" = gerar ] && [ -f "$SAIDA/bloqueio.txt" ]; then
  printf '\nブロック: 次のライブラリは requirements.in から外れていますが、コードがまだ import しています。\nこのままではシステムが ModuleNotFoundError で停止します:\n\n' >&2
  cat "$SAIDA/bloqueio.txt" >&2
  printf '\nそれぞれについて、次のいずれかを選んでください:\n' >&2
  printf '  - コードから import を削除し、もう一度 --gerar を実行する\n' >&2
  printf '  - ライブラリを requirements.in に戻す\n' >&2
  printf '  - Dockerfile やベースイメージで入れている場合は、requirements.in に次の行を追加する:  #imagem-base: ライブラリ名\n' >&2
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
  printf '\nパッケージ数: %s -> %s\n' "$(conta "$ANTES")" "$(conta "$NOVO")"
  printf '削除: %s\n' "$(paste -sd' ' <<<"${SAEM:-なし}")"
  if [ -n "$MUDAM" ]; then printf '注意: 新規、またはバージョンが異なるもの: %s\n' "$(paste -sd' ' <<<"$MUDAM")"
  else printf 'バージョン: すべて現在と同じ\n'; fi
  if [ -n "$BASE" ]; then printf 'ベースイメージ側で用意されるため、リストに含めないもの: %s\n' "$(paste -sd' ' <<<"$BASE")"; fi
  GPU=$(grep -E '^(nvidia|cuda|cupy|torch|torchvision|torchaudio|triton)(-|$)|-(cu[0-9]+|cuda[0-9]*x?|gpu)$' <<<"$SAEM" | paste -sd' ' || true)
  if [ -n "$GPU" ]; then printf '注意: GPU 用ライブラリが削除されます: %s\n  他のライブラリが使っていないか確認してください。これらがないと、警告なしに CPU で動作するものがあります。\n' "$GPU"; fi
  if [ -n "$COMENTADOS" ]; then printf 'import をコメントアウトしても、次のライブラリは残ります:\n%s\n' "$COMENTADOS"; fi
  printf '各パッケージが残った理由は triagem-deptry/por-que-ficou.txt にあります\n'
  if [ -n "$AVISOS" ]; then printf '%s\n' "$AVISOS"; fi
  printf '\nrequirements.txt は変更していません。問題がなければ、次を実行してください:\n'
  printf '  cp triagem-deptry/requirements.novo.txt %s\n' "${REQUISITOS:-requirements.txt}"
  exit 0
fi

printf '\n'
cat "$SAIDA/triagem.txt"
printf '\n結果の出力先: %s\n' "$SAIDA"
printf '何も削除していません。次の手順: triagem-deptry/requirements.in.sugerido を確認し (グループ 3 と 4 は、使うものだけ # を外す)、\n'
printf 'requirements.in にコピーしてから、もう一度 --gerar を付けて実行してください。\n'
