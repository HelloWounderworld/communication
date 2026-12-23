Os passos 2, 3, 6 e 8 são do script; o resto é com você. Troque `NOME` pelo nome do seu serviço.

## Preparação
**1. Coloque o script na pasta do `docker-compose.yml`:**
```bash
cd /caminho/do/projeto
chmod +x triagem_deptry.sh
docker compose config --services        # mostra o NOME
```
Rode o sistema uma vez, como sempre, e **guarde o resultado e o tempo**. É a referência dos dois testes.

## Limpeza 1: imports

**2. Mapeie os imports:**
```bash
./triagem_deptry.sh --servico NOME --imports
```
Você verá algo assim:
```text
12 imports em 1 arquivos .py: 2 sem uso, 0 para conferir

app/main.py
  [ ] linha 11: import tqdm
  [ ] linha 37: import json
        o bloco fica vazio e o arquivo quebra: ponha um pass no lugar
```

**3. Comente os imports e repita o passo 2.** No exemplo, ficaria:
```python
# import tqdm              # linha 11

def antiga():
    pass  # import json    # linha 37
```
Para manter um import de propósito: `import x  # noqa: F401  # motivo`.

Pare quando aparecer `Nenhum import sem uso pendente. Pode seguir para a triagem.`

**4. Teste 1**, com as bibliotecas de hoje:
```bash
docker compose up -d --build --force-recreate NOME
```
Compare com a referência. Se estiver igual, apague os comentados e faça um commit.

## Limpeza 2: bibliotecas

**5. Guarde a lista atual:**
```bash
cp requirements.txt requirements.original.txt
```

**6. Rode a triagem:**
```bash
./triagem_deptry.sh --servico NOME
```

**7. Copie a sugestão e revise só os grupos 3 e 4:**
```bash
cp triagem-deptry/requirements.in.sugerido requirements.in
nano requirements.in
```
```text
# --- 3. SO OPCIONAIS DE OUTRA     <- ponha # nas que você sabe que não usa
lxml==6.2.1    # opcional de pandas

# --- 4. SEM INDICIO: fora         <- tire o # das que quiser manter
# rich==15.0.0
```
Na dúvida, mantenha.

**8. Gere a lista final:**
```bash
./triagem_deptry.sh --servico NOME --gerar
```
```text
Pacotes: 33 -> 21
Saem: flask rich tqdm ...
Versoes: todas iguais as de hoje
```
Confira a linha `Saem:`. Se aparecer `BLOQUEADO`, o script mostra qual arquivo ainda importa a biblioteca e o que fazer.

**9. Teste 2**, com a lista nova:
```bash
cp triagem-deptry/requirements.novo.txt requirements.txt
docker compose build --no-cache NOME
docker compose up -d --force-recreate NOME
```
Compare de novo com a referência. Se estiver igual, faça outro commit.

## Se bugar no teste 2
Volte ao que funcionava:
```bash
cp requirements.original.txt requirements.txt
docker compose build NOME
docker compose up -d --force-recreate NOME
```
Depois, devolva ao `requirements.in` a biblioteca que o erro cita e repita os passos 8 e 9. Se o erro não citar nenhuma, devolva todas as da linha `Saem:` e tire uma por vez.

Comece pelos passos 1 e 2, que não alteram o projeto, e cole aqui o que aparecer. Vemos juntos o que comentar.
