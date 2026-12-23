Aqui está inteiro, do zero ao fim. Troque `NOME` pelo nome do seu serviço.

# Preparação

**1. Coloque a última versão do script na pasta do `docker-compose.yml`:**
```bash
cd /caminho/do/projeto
chmod +x triagem_deptry.sh
docker compose config --services     # mostra o NOME
```

**2. Guarde o ponto de retorno,** com o `requirements.txt` original:
```bash
git add -A && git commit -m "antes da limpeza"
cp requirements.txt requirements.original.txt
```

**3. Rode o sistema como sempre** e guarde o resultado e o tempo. É a referência dos testes.

# Limpeza 1: imports

**4. Mapeie os imports:**
```bash
./triagem_deptry.sh --servico NOME --imports
```
A lista fica em `triagem-deptry/imports-a-revisar.txt`.

**5. Comente os que não são usados:**

| Caso | Como fazer |
|---|---|
| Linha inteira sem uso | `# import tqdm` |
| Só uma parte sem uso | `from requests import get, post` vira `from requests import get` |
| Único comando do bloco | `pass  # import json` |
| Quer manter de propósito | `import x  # noqa: F401  # motivo` |

Os do grupo "confira antes" podem estar em uso: leia o motivo antes de comentar.

**6. Repita o passo 4** até aparecer `Nenhum import sem uso pendente`.

**7. Teste 1:**
```bash
docker compose up -d --build --force-recreate NOME
```
Compare com a referência. Se passou, apague os imports comentados e faça um commit. Se bugou, a causa é um import que você comentou.

# Limpeza 2: bibliotecas

**8. Rode a triagem e copie a sugestão:**
```bash
./triagem_deptry.sh --servico NOME
cp triagem-deptry/requirements.in.sugerido requirements.in
```

**9. Revise o `requirements.in`.** Nos grupos 3 e 4, tire o `#` só do que você sabe que usa. Se não reconhecer nada, não mexa.

**10. Gere a lista final:**
```bash
./triagem_deptry.sh --servico NOME --gerar
```
Confira a linha `Saem:`. Para saber por que uma biblioteca ficou:
```bash
grep '^BIBLIOTECA' triagem-deptry/por-que-ficou.txt
```
Se aparecer `BLOQUEADO`, siga o que a tela indica e repita este passo.

**11. Aplique e reconstrua:**
```bash
cp triagem-deptry/requirements.novo.txt requirements.txt
docker compose build --no-cache NOME
docker compose up -d --force-recreate NOME
```

**12. Teste 2.** Compare o resultado e o tempo com a referência. Se usa PyTorch, confira a GPU, que deve dar `True`:
```bash
docker compose exec NOME python -c "import torch; print(torch.cuda.is_available())"
```

**13. Se passou, feche:**
```bash
rm requirements.original.txt
git add requirements.in requirements.txt
git commit -m "limpeza das bibliotecas"
```

# Se bugar no teste 2

**14. Volte ao que funcionava:**
```bash
cp requirements.original.txt requirements.txt
docker compose build NOME
docker compose up -d --force-recreate NOME
```

**15. Devolva a biblioteca que faltou.** No `requirements.in`, tire o `#` da que o erro cita, ou acrescente-a se não estiver lá. Se o erro não citar nenhuma, devolva as da linha `Saem:` e tire uma por vez. Depois, repita do passo 10 ao 12.

Quando chegar ao passo 10, cole aqui a linha `Saem:` antes de aplicar. Eu confiro com você se há algo arriscado nela.
