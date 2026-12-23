Boa escolha para começar. Vou ensaiar o roteiro inteiro no projeto de teste, para te passar só comandos que rodaram.

Há Docker neste ambiente. Vou ver se consigo ensaiar num container de verdade e testar uma forma de detectar plugins sem depender de memória.

As duas checagens separaram plugin de sobra sem eu precisar "saber" nada de antemão. Falta ensaiar a parte de aplicar e tentar subir o Docker.

O Docker subiu. Agora consigo ensaiar os comandos exatos num container real, com `docker-compose.yml` e `Dockerfile`.

O registro de imagens é bloqueado aqui, então monto uma imagem base local a partir do próprio sistema do workspace; para ensaiar os comandos do compose, serve.

O sistema de teste roda num container de verdade. Agora o ensaio final, com os comandos exatos que vou te passar.

Ensaiei este roteiro num container real com `docker compose`: a lista caiu de 33 para 20 pacotes, com as mesmas versões e a mesma saída. **Os passos 1 a 3 só analisam; nada no sistema muda até o passo 4.**

Troque `app` pelo nome do seu serviço e rode tudo na pasta do projeto.

## 1. Guarde o estado atual
Com o sistema no ar:
```bash
git checkout -b limpeza-dependencias
docker compose exec -T app python -m pip freeze > requirements.antes.txt
docker compose images app                      # mostra o nome da imagem
docker tag NOME_DA_IMAGEM NOME_DA_IMAGEM:antes # seu ponto de retorno
```
Guarde também a saída e o tempo de uma execução típica, para comparar no fim.

## 2. Rode o `deptry` num container descartável
Ele precisa enxergar os pacotes instalados do projeto. Sem isso, não associa `yaml` a `PyYAML`.
```bash
docker compose run --rm --no-deps -v "$PWD:/src" -w /src --entrypoint sh app
```
Dentro dele:
```bash
pip install -q deptry ruff uv
ruff check --select F401 .     # imports mortos: apague-os antes de seguir
deptry . --requirements-files requirements.antes.txt --no-ansi 2>&1 | tee deptry-antes.txt
```

| Código | Significa | O que fazer |
|---|---|---|
| **DEP002** | Declarada, mas não importada | **É o seu alvo:** investigar |
| DEP001 | Importada, mas não declarada | Declarar; se for módulo seu, rode `deptry pasta_do_codigo` |
| DEP003 | Importada, mas só vem por meio de outra | Declarar |
| DEP005 | Já faz parte do Python | Remover |

## 3. Investigue os suspeitos
**Primeiro, separe as raízes.** As transitivas saem sozinhas depois.
```bash
grep DEP002 deptry-antes.txt | grep -oE "'[^']+'" | tr -d "'" | xargs pip show 2>/dev/null \
  | grep -E '^(Name|Required-by)' | paste - - | grep -E 'Required-by: *(deptry|ruff|uv)?$'
```
No ensaio, 26 suspeitos viraram 8.

**Depois, faça duas perguntas sobre cada raiz:** alguém a usa como opcional? O nome aparece em algum arquivo?
```bash
SP=$(python -c "import site; print(site.getsitepackages()[0])")
for p in pyarrow lxml rich; do     # coloque aqui as suas raízes
  echo "## $p"
  grep -liE "^Requires-Dist: *$p\b.*extra" $SP/*.dist-info/METADATA | sed -E 's|.*/([^/]+)-[0-9][^/]*/METADATA|  opcional de: \1|'
  grep -rnIiw "$p" . --exclude='requirements*' --exclude='deptry*' --exclude-dir=.git | head -5
done
```

| Resultado | Decisão |
|---|---|
| Opcional de algo que você usa | Mantenha por enquanto; pode ser plugin ou acelerador |
| Aparece no código, `Dockerfile`, compose ou configuração | Veja a linha; se for uso real, mantenha |
| Só serve para testes ou desenvolvimento | Mova para `requirements-dev.in` |
| Nenhum dos dois | **Candidata a sair** |

## 4. Aplique
Crie o `requirements.in` com o que você importa e o que decidiu manter, anotando o motivo:
```text
pandas
pyarrow      # pandas: parquet
gunicorn     # comando no compose
```
Ainda no container, gere a lista final:
```bash
uv pip compile requirements.in -c requirements.antes.txt -o requirements.txt
```
Com PyTorch/CUDA, acrescente o mesmo `--extra-index-url` do seu `Dockerfile`.

## 5. Reconstrua e compare
Saia com `exit` e rode:
```bash
docker compose build --no-cache app
docker compose run --rm --no-deps app python -m pip check
docker compose up -d
```
Compare a saída e o tempo com os do passo 1. Se algo quebrar, devolva as bibliotecas removidas e tire uma por vez.

## 6. Registre as exceções
No `pyproject.toml`, para o próximo alerta ser só novidade:
```toml
[tool.deptry.per_rule_ignores]
DEP002 = ["pyarrow", "gunicorn"]
```

## Armadilhas
- **Testes ficam de fora:** ele ignora por padrão a pasta `tests` e o que está no `.gitignore`, então o `pytest` pode aparecer como sobra.
- **Notebooks contam como uso.** Para desconsiderá-los, use `--ignore-notebooks`.
- **Arquivo abandonado também conta.** Se ele importa `flask`, o `deptry` não acusa `flask`.
- **"Sem alertas" não prova que funciona.** Quem prova é o passo 5.

Faça os passos 1 a 3 e **cole aqui a lista de raízes e o resultado das duas perguntas**. Eu ajudo a decidir o que sai antes de você alterar qualquer coisa.
