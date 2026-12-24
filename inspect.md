# triagem_deptry.sh 実行手順書

`requirements.txt` から、使っていない Python ライブラリを取り除くための手順です。

スクリプトは調べて提案するだけで、コードも `requirements.txt` も書き換えません。import の削除と `requirements.txt` の差し替えは、必ず担当者が行います。

## 作業の流れ

| 段階 | 対象 | 手順 | 確認 |
|---|---|---|---|
| 準備 | 元に戻せる状態を作る | 1〜3 | 基準となる結果を記録 |
| 1 | 使っていない import | 4〜7 | テスト 1 |
| 2 | 使っていないライブラリ | 8〜13 | テスト 2 |

import を先に片付けるのは、使っていない import が残っていると、そのライブラリも「使用中」とみなされて残るためです。テストを 2 回に分けるのは、不具合が出たときに原因が import とライブラリのどちらにあるかを切り分けるためです。

## 必要なもの

- Ubuntu 22.04 または 24.04 と Docker Compose
- コンテナ内の Python 3.8 以降
- PyPI への接続（deptry、ruff、uv を一時フォルダに入れるため。環境には残りません）

最初は本番環境ではなく、検証環境で実行してください。

## 準備

### 1. スクリプトを置く

`docker-compose.yml` と同じフォルダに `triagem_deptry.sh` を置きます。

```bash
cd /path/to/project
chmod +x triagem_deptry.sh
docker compose config --services
```

最後のコマンドでサービス名の一覧が出ます。対象のサービス名を変数に入れておきます。

```bash
SERVICE=app
```

`app` は自分のサービス名に変えてください。新しい端末を開いたときは、もう一度設定が必要です。

### 2. 元に戻せるようにする

```bash
git add -A && git commit -m "ライブラリ整理前"
cp requirements.txt requirements.original.txt
```

### 3. 基準となる結果を記録する

いつもどおりシステムを動かし、結果と処理時間を記録します。テスト 1 とテスト 2 は、この記録と比べます。

## 段階 1: import の整理

### 4. import を調べる

```bash
./triagem_deptry.sh --servico "$SERVICE" --imports
```

作業リストは `triagem-deptry/imports-a-revisar.txt` に出ます。

### 5. 使っていない import をコメントアウトする

| リストの表示 | 直し方 |
|---|---|
| 行だけが表示されている | `# import tqdm` |
| `これだけ削除: post` | `from requests import get, post` を `from requests import get` にする |
| `代わりに pass を書いてください` | `pass  # import json` |
| `確認が必要な理由: ...` | 理由を読み、本当に不要な場合だけコメントアウトする |

意図的に残す import には、理由を書きます。理由があるものはリストに出なくなります。

```python
import models  # noqa: F401  # モデルを登録するため
```

### 6. リストが空になるまで繰り返す

手順 4 をもう一度実行し、次の表示が出れば完了です。

```text
未対応の未使用 import はありません。仕分けに進めます。
```

### 7. テスト 1

```bash
docker compose up -d --build --force-recreate "$SERVICE"
```

手順 3 の記録と比べます。

- **同じ結果:** コメントアウトした import を削除し、コミットします。
- **不具合が出た:** 原因はコメントアウトした import です。エラーに出た import を戻してください。

## 段階 2: ライブラリの整理

### 8. 仕分けをして、提案をコピーする

```bash
./triagem_deptry.sh --servico "$SERVICE"
cp triagem-deptry/requirements.in.sugerido requirements.in
```

`requirements.in` は「直接使うもの」だけを書くファイルです。それらが必要とする依存は、手順 10 で自動的に加わります。

### 9. requirements.in を確認する

| グループ | 状態 | 対応 |
|---|---|---|
| 1. コードで import されている | 残る | 不要 |
| 1b. import されているが未使用 | 残る | import を削除してから仕分けをやり直す |
| 2. プロジェクト内に記述がある | 残る | 不要 |
| import のない GPU/CUDA 用 | 残る | 不要 |
| 3. オプション依存のみ | 外れる（先頭に `#`） | その機能を使うものだけ `#` を外す |
| 4. 使用の形跡なし | 外れる（先頭に `#`） | 使っていると分かるものだけ `#` を外す |

グループ 3 と 4 に心当たりのあるものがなければ、そのままで構いません。

### 10. 最終リストを作る

```bash
./triagem_deptry.sh --servico "$SERVICE" --gerar
```

表示例:

```text
パッケージ数: 33 -> 20
削除: blinker bottleneck click flask ...
バージョン: すべて現在と同じ
```

**適用する前に、`削除:` の行を必ず確認してください。** ライブラリが残った理由は、次のファイルで分かります。

```bash
cat triagem-deptry/por-que-ficou.txt
```

`ブロック` と表示された場合、外したライブラリをコードがまだ import しています。画面の案内に従って直し、この手順を繰り返します。

### 11. 適用して再ビルドする

```bash
cp triagem-deptry/requirements.novo.txt requirements.txt
docker compose build --no-cache "$SERVICE"
docker compose up -d --force-recreate "$SERVICE"
```

### 12. テスト 2

結果と処理時間を、手順 3 の記録と比べます。処理時間も比べるのは、なくても動くが遅くなるだけのライブラリ（例: pandas が使う Bottleneck）があるためです。

PyTorch を使っている場合は、GPU も確認します。`True` と出れば正常です。

```bash
docker compose exec "$SERVICE" python -c "import torch; print(torch.cuda.is_available())"
```

### 13. 完了

```bash
rm requirements.original.txt
git add requirements.in requirements.txt
git commit -m "未使用ライブラリを整理"
```

## テスト 2 で不具合が出た場合

### 14. 元に戻す

```bash
cp requirements.original.txt requirements.txt
docker compose build "$SERVICE"
docker compose up -d --force-recreate "$SERVICE"
```

### 15. 足りなかったライブラリを戻す

`requirements.in` で、エラーに出たライブラリの `#` を外します。行がなければ書き足します。エラーにライブラリ名が出ない場合は、`削除:` の行にあるものをいったんすべて戻し、1 つずつ外して原因を探します。その後、手順 10〜12 を繰り返します。

## 参考

### オプション

オプション名と出力ファイル名は、ポルトガル語版と共通です。

| オプション | 意味 |
|---|---|
| `--servico サービス名` | 解析する Docker Compose のサービス |
| `--python パス` | Docker を使わず venv を解析する（例: `.venv/bin/python`） |
| `--imports` | 使っていない import を調べる |
| `--gerar` | `requirements.in` から最終リストを作る |
| `--requisitos ファイル` | 元のファイル名が `requirements.txt` でない場合 |
| `--projeto フォルダ` | 別のフォルダのプロジェクトを解析する場合 |
| `--ca ファイル` | 社内ネットワークで証明書が必要な場合 |

### 出力ファイル（`triagem-deptry/` 内）

| ファイル | 内容 |
|---|---|
| `imports-a-revisar.txt` | 直すべき import の作業リスト |
| `imports-mapa.txt` | すべての import の一覧 |
| `triagem.txt` | 仕分けの詳細と GPU / CUDA の情報 |
| `requirements.in.sugerido` | `requirements.in` の提案 |
| `requirements.novo.txt` | 新しい `requirements.txt` |
| `por-que-ficou.txt` | 各ライブラリが残った理由 |
| `requirements.antes.txt` | 解析時に入っていた全パッケージの記録 |

### よくある問題

| 表示・症状 | 対処 |
|---|---|
| `Docker に接続できません` | Docker の起動を確認し、必要なら `sudo` を付ける |
| `この中から --servico サービス名 で指定してください` | 表示された名前から選び、`SERVICE` を設定し直す |
| `ruff をインストールできませんでした` など | PyPI への接続、プロキシ、`--ca` を確認する |
| `requirements.in がありません` | 手順 8 のコピーを行う |
| 日本語が文字化けする | 端末の文字コードを UTF-8 にする |

### 動作確認の範囲

- **確認済み:** Ubuntu 22.04 と 24.04 のコンテナ（一般ユーザーと root）、Python 3.8 と 3.13 の venv。ポルトガル語版と同じ最終リストになることも確認しました。
- **未確認:** 実際の GPU（ドライバーは模擬のみ）、ARM、Alpine、conda、snap 版の Docker。

静的な解析では、設定や実行時の条件で動的に読み込まれるライブラリを見落とすことがあります。最終的な判断は、必ずテスト 2 の結果で行ってください。
