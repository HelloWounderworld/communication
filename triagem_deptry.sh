#!/usr/bin/env bash
# Triagem de bibliotecas Python sem uso, com deptry.
#
#   Com Docker Compose:  ./triagem_deptry.sh --servico app
#   Sem Docker (venv):   ./triagem_deptry.sh --python .venv/bin/python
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
  --gerar            monta a lista final a partir do requirements.in que voce revisou
  --requisitos ARQ   requirements original, dentro do projeto (padrao: requirements.txt)
  --projeto PASTA    pasta do projeto (padrao: a atual)
  --ca ARQUIVO       certificado da empresa, se a rede inspeciona HTTPS
  -h, --help         mostra esta ajuda
FIM
}
erro() { printf 'ERRO: %s\n' "$*" >&2; exit 1; }
passo() { printf '==> %s\n' "$*"; }

SERVICO="" PYTHON="" PROJETO="." CA="" REQUISITOS="" MODO=triar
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
from importlib import metadata

FORA = {"pip", "setuptools", "wheel", "distribute"}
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
import os
import re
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


def relacoes(dists):
    """Quem exige e quem usa como opcional, ja avaliando Python e plataforma."""
    exige, opcional = {}, {}
    for pai, d in dists.items():
        extras = d.metadata.get_all("Provides-Extra") or []
        for linha in d.requires or []:
            try:
                r = Requirement(linha)
            except InvalidRequirement:
                continue
            filho = normaliza(r.name)
            if filho == pai:
                continue
            if r.marker is None or r.marker.evaluate({"extra": ""}):
                exige.setdefault(filho, set()).add(pai)
                continue
            for e in extras:
                if r.marker.evaluate({"extra": e}):
                    opcional.setdefault(filho, {}).setdefault(pai, set()).add(e)
    return exige, opcional


def arquivos(raiz):
    for pasta, subs, nomes in os.walk(raiz):
        subs[:] = [s for s in subs if s not in PASTAS_IGNORADAS
                   and (not s.startswith(".") or s in (".github", ".devcontainer"))
                   and not os.path.exists(os.path.join(pasta, s, "pyvenv.cfg"))]
        dados = 0
        for n in sorted(nomes):
            if ARQUIVOS_IGNORADOS.match(n):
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


def ocorrencias(termos, textos):
    padrao = re.compile(r"(?<![\w-])(?:" + "|".join(re.escape(t) for t in sorted(termos, key=len, reverse=True)) + r")(?![\w-])", re.I)
    forte, fraca = [], []
    for caminho, texto in textos:
        if not padrao.search(texto):
            continue
        documento = os.path.splitext(caminho)[1].lower() in DOCUMENTACAO
        for n, linha in enumerate(texto.splitlines(), 1):
            m = padrao.search(linha)
            if m:
                comentario = "#" in linha[:m.start()] and not caminho.endswith((".html", ".json", ".ipynb"))
                (fraca if comentario or documento else forte).append(f"{caminho}:{n}: {mostra(caminho, linha)}")
    return forte, fraca


def le_original(caminho, visitados=None):
    """Le o requirements original e devolve (opcoes, itens, avulsas, extras).

    itens: nome normalizado -> linha para o .in, com extras, faixas de versao,
    URL e condicoes. So a trava '==' sai: quem trava versao e a compilacao.
    """
    opcoes, itens, avulsas, extras = [], {}, [], {}
    visitados = visitados if visitados is not None else set()
    real = os.path.realpath(caminho)
    if real in visitados or not os.path.isfile(caminho):
        return opcoes, itens, avulsas, extras
    visitados.add(real)
    texto = open(caminho, encoding="utf-8-sig", errors="replace").read()
    for linha in re.sub(r"\\\r?\n", " ", texto).splitlines():
        linha = re.sub(r"(^|\s)#.*$", "", linha).strip()
        linha = re.sub(r"\s--hash[= ]\S+", "", linha).strip()
        if not linha:
            continue
        m = re.match(r"(?:-r|--requirement)[ =]?\s*(\S+)", linha)
        if m:
            o, i, a, e = le_original(os.path.join(os.path.dirname(caminho), m.group(1)), visitados)
            opcoes += [x for x in o if x not in opcoes]
            itens = {**i, **itens}
            avulsas += a
            extras = {**e, **extras}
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
            nova = r.name + (f"[{','.join(sorted(r.extras))}]" if r.extras else "")
            faixas = ",".join(sorted(str(e) for e in r.specifier if e.operator not in ("==", "===") or str(e).endswith(".*")))
            nova += f" @ {r.url}" if r.url else faixas
            nova += f" ; {r.marker}" if r.marker else ""
            itens[normaliza(r.name)] = nova
            extras[normaliza(r.name)] = {normaliza(e) for e in r.extras}
    return opcoes, itens, avulsas, extras


def escreve_sugestao(destino, lido, grupos, transitivas, dists):
    """Escreve o requirements.in sugerido. Linha com '# ' na frente = fica de fora."""
    opcoes, itens, avulsas, _ = lido
    tem_original = bool(itens)

    def linha(n, nota=""):
        texto = itens.get(n) or (dists[n].metadata["Name"] if n in dists else n)
        if tem_original and n not in itens:
            nota = (nota + "; " if nota else "") + "nao estava no requirements.txt"
        return texto, nota

    saida = [
        "# Sugestao gerada por triagem_deptry.sh. Revise so os grupos 3 e 4.",
        "# Linha ativa = fica.  Linha com '# ' na frente = sai.",
        "# As versoes de hoje sao mantidas na compilacao, pelo requirements.antes.txt.",
    ]
    if opcoes:
        saida += ["", "# Indices de pacotes, copiados do original"] + opcoes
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
        largura = min(40, max(len(linha(n)[0]) for n in nomes))
        for n in sorted(nomes):
            texto, nota = linha(n, nomes[n])
            saida.append(("" if ativa else "# ") + (f"{texto:<{largura}}  # {nota}" if nota else texto))
    cobertos = set().union(*(set(nomes) for _, _, _, nomes in grupos)) if grupos else set()
    voltam = sorted(n for n in itens if n not in cobertos and n in transitivas)
    sumidas = sorted(n for n in itens if n not in cobertos and n not in transitivas and n not in SEM_ANALISE)
    if voltam:
        saida += ["", f"# {len(voltam)} do original sao dependencias de outras: voltam sozinhas na compilacao, se preciso."]
    if de_fora:
        saida += ["", f"# {len(de_fora)} sem indicio nunca estiveram no original (vem do Dockerfile, da imagem base ou de instalacao manual):",
                  "#   " + ", ".join(sorted(de_fora))]
    if sumidas:
        saida += ["", "# --- ESTAVAM NO ORIGINAL, MAS NAO ESTAO INSTALADAS neste ambiente. Tire o # se precisar"]
        saida += [f"# {itens[n]}" for n in sumidas]
    with open(destino, "w", encoding="utf-8") as f:
        f.write("\n".join(saida) + "\n")
    return contagem, len(itens), len(voltam), len(sumidas), len(avulsas)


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

    # Em uso = o que o codigo importa + o que tem indicio proprio + o que esses trazem.
    # Ser opcional de um pacote so conta se esse pacote tambem estiver em uso.
    fichas = {normaliza(s): analisa(s) for s in raizes + transitivas}
    nomes_raizes = {normaliza(s) for s in raizes}
    vivos = fecho(declarados - {normaliza(s) for s in suspeitos})
    citadas = {}  # transitivas que perderiam todos os pais, mas aparecem no projeto
    mudou = True
    while mudou:
        mudou = False
        for n in sorted(fichas, key=lambda x: x not in nomes_raizes):  # raizes primeiro
            f = fichas[n]
            proprio = f["forte"] or (f["plugins"] and n in nomes_raizes)
            if n not in vivos and (proprio or (n in nomes_raizes and set(f["opc"]) & vivos)):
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
        if f["plugins"]:
            print(f"    registra plugin em: {', '.join(f['plugins'][:4])}")
        for linha in f["forte"][:MAX_OCORRENCIAS]:
            print(f"    {linha}")
        if len(f["forte"]) > MAX_OCORRENCIAS:
            print(f"    ... e mais {len(f['forte']) - MAX_OCORRENCIAS} ocorrencias")
        if f["fraca"]:
            print(f"    so citada em comentario/documentacao: {f['fraca'][0]}")

    com = [f for n, f in fichas.items() if n in nomes_raizes and n in vivos]
    sem = [f for n, f in fichas.items() if n in nomes_raizes and n not in vivos]
    print(f"\n=== COM INDICIO DE USO: conferir antes de decidir ({len(com)}) ===")
    for f in com:
        imprime(f)
    if citadas:
        print(f"\n=== TRANSITIVAS CITADAS NO PROJETO: declare se o uso for real ({len(citadas)}) ===")
        for f in citadas.values():
            imprime(f)
    print(f"\n=== SEM INDICIO: candidatas a sair, sujeitas ao teste final ({len(sem)}) ===")
    for f in sem:
        print(f"  {f['titulo']}")
        if f["fraca"]:
            print(f"    so citada em comentario/documentacao: {f['fraca'][0]}")
    print(f"\n=== TRANSITIVAS: nao declare; entram ou saem com quem as exige ({len(transitivas) - len(citadas)}) ===")
    print("  " + (", ".join(t for t in transitivas if normaliza(t) not in citadas) or "-"))
    usados = sorted(declarados - {normaliza(s) for s in suspeitos})
    print(f"\n=== IMPORTADAS NO CODIGO: declare no requirements.in ({len(usados)}) ===")
    print("  " + (", ".join(usados) or "-"))
    if ausentes:
        print(f"\n=== NAO INSTALADAS AQUI ({len(ausentes)}) ===\n  " + ", ".join(ausentes))

    destino = os.environ.get("TRIAGEM_SUGESTAO")
    if not destino:
        return

    original = os.environ.get("TRIAGEM_REQUISITOS")
    lido = le_original(original) if original else ([], {}, [], {})
    _, itens, _, extras_pedidos = lido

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
        return f"citada em {fora}" if fora else f"registra plugin em {', '.join(f['plugins'][:2])}"

    def nota_opcional(f):
        return "opcional de " + ", ".join(sorted(p for p in f["opc"] if p in vivos)[:3])

    vivas = {n: f for n, f in fichas.items() if n in nomes_raizes and n in vivos}
    fortes = {n: nota_citada(f) for n, f in vivas.items() if f["forte"] or f["plugins"]}
    fortes.update({n: nota_citada(f) for n, f in citadas.items()})
    grupos = [
        ("importadas", "1. IMPORTADAS NO CODIGO: ficam", True, {n: "" for n in usados}),
        ("citadas", "2. CITADAS NO PROJETO: ficam", True, fortes),
        ("opcionais", "3. SO OPCIONAIS DE OUTRA: ficam por seguranca. Ponha # nas que voce sabe que nao usa", True,
         {n: nota_opcional(f) for n, f in vivas.items() if n not in fortes and not vem_por_extra(n, f)}),
        ("sem", "4. SEM INDICIO: fora. Tire o # das que quiser manter", False,
         {n: "" for n in fichas if n in nomes_raizes and n not in vivos}),
    ]
    c, orig, voltam, sumidas, avulsas = escreve_sugestao(
        destino, lido, grupos, {normaliza(x) for x in transitivas}, dists)
    print("\n=== SUGESTAO DE requirements.in ===")
    print(f"  ativas: {c['importadas']} importadas + {c['citadas']} citadas + {c['opcionais']} opcionais (revise estas)")
    print(f"  comentadas: {c['sem']} sem indicio")
    if orig:
        print(f"  o requirements original tinha {orig} pacotes; {voltam} sao dependencias de outras e {sumidas} nao estao instalados")
    else:
        print("  ATENCAO: requirements original nao encontrado; extras como [standard] nao foram recuperados. Use --requisitos ARQUIVO.")
    if avulsas:
        print(f"  {avulsas} instalada(s) por caminho ou URL foram copiadas sem analise")


if __name__ == "__main__":
    main()
FIM_TRIAGEM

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

if [ "$MODO" = gerar ]; then
  echo "==> Baixando uv para uma pasta temporaria"
  instala uv
  if [ -n "${PIP_INDEX_URL:-}" ]; then export UV_DEFAULT_INDEX="$PIP_INDEX_URL"; fi
  if [ -n "${PIP_EXTRA_INDEX_URL:-}" ]; then export UV_EXTRA_INDEX_URL="$PIP_EXTRA_INDEX_URL"; fi
  export UV_NO_CACHE=1 UV_PYTHON_DOWNLOADS=never UV_CUSTOM_COMPILE_COMMAND="triagem_deptry.sh --gerar"
  # Com indice extra (ex.: PyTorch/CUDA), o uv so olharia o primeiro indice que tem o
  # pacote. Esta opcao faz como o pip; e o indice precisa ir junto para a lista final.
  set --
  if grep -qE '^(-i|--index-url|--extra-index-url|-f|--find-links)' "$PROJ/requirements.in"; then
    set -- --index-strategy unsafe-best-match --emit-index-url --emit-find-links
  fi
  cd "$PROJ"
  echo "==> Compilando requirements.in com as versoes de hoje"
  "$FERR/bin/uv" pip compile -q --python "$PY" "$@" requirements.in \
    -c "$OUT/requirements.antes.txt" -o "$OUT/requirements.novo.txt" > /dev/null || falha "o uv nao conseguiu montar a lista (mensagem acima)."
  exit 0
fi

# A foto do ambiente vem ANTES das ferramentas, que vao para uma pasta separada.
"$PY" "$INT/lista.py" > "$INT/lista.txt"
cp "$INT/lista.txt" "$OUT/requirements.antes.txt"
grep -q "==" "$INT/lista.txt" || falha "nenhum pacote instalado em $PY. E o Python certo?"

echo "==> Baixando deptry e ruff para uma pasta temporaria"
instala deptry ruff

cd "$PROJ"
echo "==> Procurando imports mortos"
"$FERR/bin/ruff" check --select F401 --isolated --no-cache --output-format concise \
  --per-file-ignores '**/__init__.py:F401' --extend-exclude triagem-deptry . \
  > "$OUT/imports-mortos.txt" 2>&1 || true

echo "==> Rodando o deptry"
# Configuracao neutra: um pyproject com [project] faria o deptry ignorar a lista.
# Nao pode ser vazia: o deptry do Python 3.8/3.9 deixaria de imprimir o resultado.
# Exclusao extra: um venv com nome incomum contaria como codigo do projeto.
printf '[tool.deptry]\nignore_notebooks = false\n' > "$INT/neutro.toml"
PYTHONPATH="$FERR${PYTHONPATH:+:$PYTHONPATH}" "$PY" -m deptry . --no-ansi \
  --config "$INT/neutro.toml" --requirements-files "$INT/lista.txt" \
  --extend-exclude '(^|.*/)(site-packages|dist-packages|node_modules|triagem-deptry)/.*' \
  > "$OUT/deptry-antes.txt" 2>&1 || true
if ! grep -qE '^(Found [0-9]+ dependency issue|Success!)' "$OUT/deptry-antes.txt"; then
  tail -n 5 "$OUT/deptry-antes.txt" >&2
  falha "o deptry nao terminou. Veja deptry-antes.txt."
fi

echo "==> Cruzando com o projeto"
TRIAGEM_FERRAMENTAS="$FERR" TRIAGEM_LISTA="$INT/lista.txt" TRIAGEM_REQUISITOS="$REQ" \
  TRIAGEM_SUGESTAO="$OUT/requirements.in.sugerido" "$PY" "$INT/triagem_deptry.py" "$OUT/deptry-antes.txt" . > "$OUT/triagem.txt"
mortos=$(grep -c ' F401 ' "$OUT/imports-mortos.txt" || true)
if [ "$mortos" -gt 0 ]; then
  printf '\nATENCAO: %s import(s) morto(s) em imports-mortos.txt. Apague-os e rode de novo: eles escondem sobras.\n' "$mortos" >> "$OUT/triagem.txt"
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
  for f in "$SAIDA"/*.txt "$SAIDA"/*.sugerido; do cp "$f" "$f.novo" && mv -f "$f.novo" "$f"; done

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
rm -rf "${SAIDA:?}/interno"

if [ "$MODO" = gerar ]; then
  nomes() { grep -oE '^[A-Za-z0-9][A-Za-z0-9._-]*==[^ ;]+' "$1" | awk -F== '{gsub(/[-_.]+/,"-",$1); print tolower($1) "==" $2}' | LC_ALL=C sort -u; }
  ANTES=$(nomes "$SAIDA/requirements.antes.txt"); NOVO=$(nomes "$SAIDA/requirements.novo.txt")
  SAEM=$(LC_ALL=C comm -23 <(cut -d= -f1 <<<"$ANTES" | LC_ALL=C sort -u) <(cut -d= -f1 <<<"$NOVO" | LC_ALL=C sort -u))
  MUDAM=$(LC_ALL=C comm -13 <(printf '%s\n' "$ANTES") <(printf '%s\n' "$NOVO"))
  printf '\nPacotes: %s -> %s\n' "$(grep -c . <<<"$ANTES")" "$(grep -c . <<<"$NOVO")"
  printf 'Saem: %s\n' "$(paste -sd' ' <<<"${SAEM:-nenhum}")"
  if [ -n "$MUDAM" ]; then printf 'ATENCAO, novos ou com versao diferente: %s\n' "$(paste -sd' ' <<<"$MUDAM")"
  else printf 'Versoes: todas iguais as de hoje\n'; fi
  printf '\nSeu requirements.txt NAO foi alterado. Se estiver de acordo:\n'
  printf '  cp triagem-deptry/requirements.novo.txt %s\n' "${REQUISITOS:-requirements.txt}"
  exit 0
fi

printf '\n'
cat "$SAIDA/triagem.txt"
printf '\nResultados em %s\n' "$SAIDA"
printf 'Nada foi removido. Proximo passo: revise triagem-deptry/requirements.in.sugerido (grupos 3 e 4),\n'
printf 'copie-o para requirements.in e rode este script de novo com --gerar.\n'
