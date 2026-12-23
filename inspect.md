Os passos 1 a 4 **só inspecionam**. As mudanças começam no passo 5.

## Inspecionar

**1. Coloque o script na pasta do `docker-compose.yml`** e dê permissão de execução:
```bash
cd /caminho/do/seu/projeto
chmod +x triagem_deptry.sh
```

**2. Descubra o nome do serviço** que roda o seu código Python:
```bash
docker compose config --services
```

**3. Rode o script** com esse nome:
```bash
./triagem_deptry.sh --servico NOME_DO_SERVICO
```
Sem Docker, use `./triagem_deptry.sh --python .venv/bin/python`.

**4. Leia o `triagem-deptry/triagem.txt`.** Comece pelo topo: se houver linhas com `ATENCAO`, resolva-as primeiro.

| Seção | O que fazer |
|---|---|
| **Importadas no código** | Manter |
| **Com indício de uso** | Conferir o indício mostrado e decidir |
| **Transitivas citadas no projeto** | Manter se o uso for real |
| **Sem indício** | Candidatas a sair |
| **Transitivas** | Ignorar; entram ou saem sozinhas |

## Limpar

**5. Guarde um ponto de retorno**, e também a saída e o tempo de uma execução típica do sistema:
```bash
cp requirements.txt requirements.original.txt
```

**6. Apague os imports mortos** listados em `triagem-deptry/imports-mortos.txt`, se houver, e repita o passo 3. Eles escondem sobras.

**7. Crie o `requirements.in`** com tudo o que decidiu manter, uma biblioteca por linha:
```text
pandas
pyarrow            # pandas: parquet
uvicorn[standard]
```
Se no `requirements.txt` atual o nome tiver colchetes, como `uvicorn[standard]`, copie com eles.

**8. Gere a nova lista**, com as mesmas versões de hoje:
```bash
docker compose run --rm --no-deps -v "$PWD:/src" -w /src --entrypoint sh NOME_DO_SERVICO -c \
  'pip install -q uv && uv pip compile requirements.in -c triagem-deptry/requirements.antes.txt -o requirements.txt'
```

**9. Reconstrua e teste:**
```bash
docker compose build --no-cache NOME_DO_SERVICO
docker compose run --rm --no-deps --entrypoint python NOME_DO_SERVICO -m pip check
docker compose up -d
```
Compare a saída e o tempo com os do passo 5, passando também pelos fluxos raros.

**10. Se algo quebrar, volte atrás:**
```bash
cp requirements.original.txt requirements.txt
docker compose build NOME_DO_SERVICO && docker compose up -d
```
Depois, devolva as bibliotecas removidas ao `requirements.in` e tire uma por vez.

## Se der erro

| Mensagem | Solução |
|---|---|
| `sem acesso ao Docker` | Rode com `sudo` ou confira se o Docker está no ar |
| `nao consegui instalar o deptry` | O container não alcança o PyPI: confira proxy, rede ou use `--ca` com o certificado da empresa |
| `nenhum pacote instalado` | Python errado: indique o certo com `--python CAMINHO` |

Por enquanto, **faça só até o passo 4** e cole aqui o `triagem.txt`, conferindo antes se não há nada sensível. Eu ajudo a decidir o que fica antes de você mudar qualquer coisa.