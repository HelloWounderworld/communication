Você já comentou os imports, então parte daqui. Troque `NOME` pelo nome do seu serviço.

**Antes:** substitua o script pela última versão que mandei. Se você já aplicou um `requirements.txt` novo, volte ao original primeiro.

## 1. Confirme que os imports estão limpos
```bash
chmod +x triagem_deptry.sh
./triagem_deptry.sh --servico NOME --imports
```
✅ Siga quando aparecer `Nenhum import sem uso pendente`.

## 2. Teste 1: só o código mudou
```bash
docker compose up -d --build --force-recreate NOME
```
✅ O sistema funciona como antes? Faça um commit. Se bugou, a causa é algum import que você comentou.

## 3. Rode a triagem
```bash
./triagem_deptry.sh --servico NOME
cp triagem-deptry/requirements.in.sugerido requirements.in
```
**Não pule o `cp`**, senão você usa a lista antiga.

## 4. Revise o `requirements.in`
Olhe só os grupos 3 e 4, que já vêm comentados. **Tire o `#` apenas do que você sabe que usa.** Se não reconhecer nada ali, não mexa.

## 5. Gere a lista final
```bash
./triagem_deptry.sh --servico NOME --gerar
```
✅ Confira a linha `Saem:`. Se estranhar algo que ficou, veja o motivo:
```bash
grep '^NOME_DA_BIBLIOTECA' triagem-deptry/por-que-ficou.txt
```
Se aparecer `BLOQUEADO`, o script mostra qual arquivo ainda importa a biblioteca.

## 6. Teste 2: só as bibliotecas mudaram
```bash
cp requirements.txt requirements.original.txt
cp triagem-deptry/requirements.novo.txt requirements.txt
docker compose build --no-cache NOME
docker compose up -d --force-recreate NOME
```
✅ Compare o **resultado** e o **tempo** com os de antes, não só se deu erro. Como você usa GPU, confira também se ela continua ativa (se usar PyTorch):
```bash
docker compose exec NOME python -c "import torch; print(torch.cuda.is_available())"
```
Tem que dar `True`.

## 7. Feche
Se passou, faça o commit do `requirements.in` e do `requirements.txt`, e apague o `requirements.original.txt`.

**Se bugou:**
```bash
cp requirements.original.txt requirements.txt
docker compose build NOME
docker compose up -d --force-recreate NOME
```
Depois, tire o `#` da biblioteca que o erro cita no `requirements.in` e repita os passos 5 e 6. Se ela não estiver lá, acrescente-a.

Comece pelos passos 1 e 2 e me diga se o teste 1 passou. No passo 5, cole aqui a linha `Saem:` antes de aplicar, e eu olho com você se há algo arriscado nela.
