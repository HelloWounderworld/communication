#!/bin/sh
# =============================================================================
# requisitos.sh — プロジェクトが「要求する」もの × このサーバーが「提供する」もの
#
# プロジェクトのものは何も実行せずに、各コンポーネントのインフラ関連ファイル
# (docker-compose、Dockerfile、.env、.dockerignore、package.json、requirements*.txt、
# nginx の設定、そしてコード — 読み取られる環境変数を見つけるためだけに) を読み、
# varredura.sh (Docker、GPU、ポート) と terreno.sh (識別情報、隔離、ポートを使うプロセス)
# が収集したこのマシンのファクトと突き合わせる。
#
# 使い方:  sh requisitos.sh [オプション]
#   --projeto, --project DIR          プロジェクトのディレクトリ (既定: このスクリプトから見て ../meu-projeto)
#   --componentes, --components "A B" 解析するサブディレクトリ (既定: backend frontend)
#   --varredura-fatos, --facts FILE   生成済みのファクトを使う (sh varredura.sh --fatos FILE)。
#                                     指定しなければ、このディレクトリの varredura.sh を実行する
#   --terreno-json FILE               生成済みの JSON を使う (sh terreno.sh -f json -o FILE)。
#                                     指定しなければ、このディレクトリに terreno.sh があれば実行する
#   --sem-sudo, --no-sudo             terreno.sh に --no-sudo を渡す ("sudo -n -l" を一切しない)
#   --testes, --tests                 能動テスト: プロジェクトのイメージ (ローカルにあれば) を使ったコンテナ内の
#                                     GPU と、外部ホストへの到達性 (接続を行う)
#   --saida, --output FILE            レポートのコピー (色なし) を FILE にも書き込む
#   --sem-cor, --no-color             色なしで出力
#
# 凡例: [OK] 充足 · [情報] 事実 · [注意] 使い方によっては失敗しうる
#       [不足] 必要条件を満たしていない · [リスク] セキュリティ上の問題
# 終了コード: 0 不足なし · 1 不足あり · 2 使用法または実行のエラー
# 変数の値は表示しない: 名前のみ。URL はホスト:ポートのみ。例外はモデル識別子
# (例: MODEL_ID) で、これは秘密ではなく VRAM の見積もりに使う。
# =============================================================================
set -u
VERSAO_SCRIPT="1.0"
LC_ALL=C; export LC_ALL          # awk/sed はバイト単位: UTF-8 でも、どのロケールでも安定

DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || DIR=.
PROJETO="" COMPONENTES="" VFATOS="" TJSON="" SEMSUDO=0 TESTES=0 SAIDA="" COR=1
[ -t 1 ] || COR=0
uso_erro() { printf 'requisitos.sh: %s (--help を参照)\n' "$1" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case $1 in
    --projeto|--project|--componentes|--components|--varredura-fatos|--facts|--terreno-json|--saida|--output)
      if [ $# -lt 2 ] || [ -z "$2" ]; then uso_erro "$1 には値が必要"; fi
      case $1 in
        --projeto|--project) PROJETO=$2 ;; --componentes|--components) COMPONENTES=$2 ;; --varredura-fatos|--facts) VFATOS=$2 ;;
        --terreno-json) TJSON=$2 ;; --saida|--output) SAIDA=$2 ;;
      esac
      shift 2 ;;
    --sem-sudo|--no-sudo) SEMSUDO=1; shift ;;
    --testes|--tests) TESTES=1; shift ;;
    --sem-cor|--no-color) COR=0; shift ;;
    -h|--help) awk 'NR > 2 && /^# =+$/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) uso_erro "不明なオプション: $1" ;;
  esac
done
[ -n "$PROJETO" ] || PROJETO=$DIR/../meu-projeto
[ -d "$PROJETO" ] || uso_erro "プロジェクトのディレクトリが見つからない: $PROJETO"
PROJETO=$(cd "$PROJETO" && pwd)
if [ -z "$COMPONENTES" ]; then
  for c in backend frontend; do [ -d "$PROJETO/$c" ] && COMPONENTES="$COMPONENTES $c"; done
  [ -n "$COMPONENTES" ] || uso_erro "$PROJETO にコンポーネント (backend/frontend) がない。--componentes で指定すること"
fi
for c in $COMPONENTES; do
  case $c in */*|.*|*[!A-Za-z0-9._-]*) uso_erro "無効なコンポーネント名: $c" ;; esac
done
[ -z "$VFATOS" ] || [ -r "$VFATOS" ] || uso_erro "$VFATOS を読めない"
[ -z "$TJSON" ] || [ -r "$TJSON" ] || uso_erro "$TJSON を読めない"
if [ -n "$SAIDA" ]; then
  COR=0
  if ! ( : > "$SAIDA" ) 2>/dev/null; then uso_erro "$SAIDA に書き込めない"; fi
fi
if [ "$COR" = 1 ]; then
  ESC=$(printf '\033')
  C_OK="${ESC}[32m" C_AT="${ESC}[33m" C_FA="${ESC}[31m" C_RI="${ESC}[1;31m" C_DIM="${ESC}[2m" C_B="${ESC}[1m" C_0="${ESC}[0m"
else
  C_OK='' C_AT='' C_FA='' C_RI='' C_DIM='' C_B='' C_0=''
fi
TAB=$(printf '\t')
T=$(mktemp -d "${TMPDIR:-/tmp}/requisitos.XXXXXX") || exit 2     # 0700: 展開済みの compose を保存するため
trap 'rm -rf "$T"' EXIT
trap 'exit 2' INT TERM
DB=$T/db.tsv; : > "$DB"
tem() { command -v "$1" >/dev/null 2>&1; }
progresso() { if [ -t 2 ]; then printf '\r\033[K requisitos.sh > %s...' "$1" >&2; fi; }
progresso_fim() { if [ -t 2 ]; then printf '\r\033[K' >&2; fi; }
tipo_caminho() { if [ -S "$1" ]; then echo s; elif [ -d "$1" ]; then echo d; elif [ -e "$1" ]; then echo f; else echo -; fi; }
# 入力の各行に、指定したフィールド (TAB 区切り) を前置する
rotular() { awk -v p="$1" '{ print p "\t" $0 }'; }

# ----------------------------------------------------------------------------- awk プログラム
# JSON -> "パス<TAB>型<TAB>値" (s 文字列、n 数値、b 真偽値、z null、o/a 空のオブジェクト/配列)。
# 行単位のストリーミング (JSON 文字列は行をまたがない): mawk、gawk、BWK、BusyBox で O(n)。
# shellcheck disable=SC2016  # awk プログラム: $ は awk のもの
AWK_JSON='
function hexv(h,   i, v) { v = 0; h = toupper(h)
  for (i = 1; i <= 4; i++) v = v * 16 + index("0123456789ABCDEF", substr(h, i, 1)) - 1
  return v }
function vpath() { if (d == 0) return ""
  return (bp[d] == "" ? "" : bp[d] "/") (tp[d] == "o" ? ck[d] : ix[d]) }
function emit(t, v) { print vpath() "\t" t "\t" v; if (d > 0) nc[d]++ }
function abre(t,   q) { q = vpath(); if (d > 0) nc[d]++; d++; tp[d] = t; bp[d] = q; nc[d] = 0; ix[d] = 0; ek = (t == "o") }
function fecha() { if (d < 1) { bad = 1; return } if (nc[d] == 0) print bp[d] "\t" tp[d] "\t"; d--; ek = 0 }
function rdstr(   r, c, h, v) { r = ""; i++
  while (i <= LL) { c = substr(L, i, 1)
    if (c == "\"") { i++; return r }
    if (c == "\\") { i++; c = substr(L, i, 1)
      if (c == "u") { h = substr(L, i + 1, 4); i += 4; v = hexv(h)
        if (v >= 32 && v < 127) r = r substr(ASC, v - 31, 1); else if (v < 32) r = r " "; else r = r "\\u" h }
      else if (c ~ /[ntrbf]/) r = r " "
      else r = r c
      i++; continue }
    r = r c; i++ }
  bad = 1; return r }
BEGIN { d = 0; ek = 0; bad = 0
  ASC = " !\"#$%&" sprintf("%c", 39) "()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~" }
NR == 1 { sub(/^\357\273\277/, "") }
{ L = $0; LL = length(L); i = 1
  while (i <= LL) { c = substr(L, i, 1)
    if (c == " " || c == "\t" || c == "\r") { i++; continue }
    if (c == "{") { abre("o"); i++; continue }
    if (c == "[") { abre("a"); i++; continue }
    if (c == "}" || c == "]") { fecha(); i++; continue }
    if (c == ",") { if (d > 0 && tp[d] == "a") ix[d]++; else ek = 1; i++; continue }
    if (c == ":") { ek = 0; i++; continue }
    if (c == "\"") { s = rdstr()
      if (d > 0 && tp[d] == "o" && ek) { gsub(/%/, "%25", s); gsub(/\//, "%2F", s); ck[d] = s; ek = 0 }
      else emit("s", s)
      continue }
    if (match(substr(L, i), /^(true|false|null|-?[0-9][0-9.eE+-]*)/)) {
      s = substr(L, i, RLENGTH); i += RLENGTH
      if (s == "null") emit("z", ""); else if (s == "true" || s == "false") emit("b", s); else emit("n", s)
      continue }
    bad = 1; i++ } }
END { if (bad || d != 0) { print "JSON が不正または途中で切れている" > "/dev/stderr"; exit 3 } }'

# Dockerfile -> レコード: STAGE 番号 名前 ベース プラットフォーム 親 未解決変数 | FINAL 番号 | ENV/ARG 番号 K V |
# EXPOSE 番号 ポート | HEALTH 番号 CMD|NONE | USER 番号 u | COPYSRC 番号 コピー元 | COPYALL 番号 | COPYFROM 番号 元 |
# NET 番号 ダウンロードするもの | ERRO メッセージ。${VAR}、${VAR:-x}、${VAR:+x} をグローバル ARG とビルド引数で展開する。
# shellcheck disable=SC2016
AWK_DF='
function subst(s, sc,   out, m, e, inner, name, op, def, val, isset) { out = ""
  while ((m = index(s, "$")) > 0) {
    out = out substr(s, 1, m - 1); s = substr(s, m + 1)
    if (substr(s, 1, 1) == "{") { e = index(s, "}"); if (e == 0) return out "$" s
      inner = substr(s, 2, e - 2); s = substr(s, e + 1); op = ""; def = ""
      if (match(inner, /:[-+]/)) { op = substr(inner, RSTART, 2); def = substr(inner, RSTART + 2); name = substr(inner, 1, RSTART - 1) }
      else name = inner
    } else if (match(s, /^[A-Za-z_][A-Za-z0-9_]*/)) { name = substr(s, 1, RLENGTH); s = substr(s, RLENGTH + 1); op = "" }
    else { out = out "$"; continue }
    isset = ((sc SUBSEP name) in VAR) && VAR[sc, name] != ""
    if (op == ":-") val = isset ? VAR[sc, name] : def
    else if (op == ":+") val = isset ? def : ""
    else if ((sc SUBSEP name) in VAR) val = VAR[sc, name]
    else { val = ""; UNRES = UNRES " " name }
    out = out val }
  return out s }
function setvar(sc, k, v) { VAR[sc, k] = v; if (sc != "G" && index(" " VK[sc] " ", " " k " ") == 0) VK[sc] = VK[sc] " " k }
# 空白区切りの K=V (値は引用符で囲まれていてもよい)
function pares(s, sc, tipo,   k, v, q, c) {
  while (s != "") { sub(/^[ \t]+/, "", s); if (s == "") break
    if (!match(s, /^[A-Za-z_][A-Za-z0-9_.-]*/)) break
    k = substr(s, 1, RLENGTH); s = substr(s, RLENGTH + 1); v = ""; q = 0
    if (substr(s, 1, 1) == "=") { s = substr(s, 2); q = 1
      if (substr(s, 1, 1) == "\"") { s = substr(s, 2); c = index(s, "\""); if (c == 0) c = length(s) + 1; v = substr(s, 1, c - 1); s = substr(s, c + 1) }
      else if (substr(s, 1, 1) == SQ) { s = substr(s, 2); c = index(s, SQ); if (c == 0) c = length(s) + 1; v = substr(s, 1, c - 1); s = substr(s, c + 1) }
      else { match(s, /^[^ \t]*/); v = substr(s, 1, RLENGTH); s = substr(s, RLENGTH + 1) } }
    if (tipo == "ARG") arg(sc, k, v, q); else { v = subst(v, sc); setvar(sc, k, v); print "ENV", sc, k, v } } }
function arg(sc, k, v, temv) {
  if (sc == "G") { if (k in BA) VAR["G", k] = BA[k]; else if (temv) VAR["G", k] = v; return }
  if (k in BA) setvar(sc, k, BA[k]); else if (temv) setvar(sc, k, subst(v, sc)); else if (("G" SUBSEP k) in VAR) setvar(sc, k, VAR["G", k])
  print "ARG", sc, k, ((sc SUBSEP k) in VAR) ? VAR[sc, k] : "" }
function proc(ins,   kw, rest, n, tk, i, img, nome, plat, pai, j, src, de, lw, net, c) {
  kw = toupper(ins); sub(/[ \t].*/, "", kw); rest = ins; sub(/^[^ \t]+[ \t]*/, "", rest)
  if (kw == "FROM") { n = split(rest, tk, /[ \t]+/); img = ""; nome = ""; plat = ""
    for (i = 1; i <= n; i++) { if (tk[i] ~ /^--platform=/) { plat = substr(tk[i], 12); continue }
      if (tk[i] ~ /^--/) continue
      if (img == "") img = tk[i]; else if (toupper(tk[i]) == "AS" && i < n) { nome = tk[i + 1]; break } }
    UNRES = ""; img = subst(img, "G"); plat = subst(plat, "G")
    st++; NOME[st] = tolower(nome); pai = -1
    for (j = 0; j < st; j++) if (NOME[j] != "" && NOME[j] == tolower(img)) pai = j
    if (pai >= 0) { n = split(VK[pai], tk, " "); for (i = 1; i <= n; i++) setvar(st, tk[i], VAR[pai, tk[i]]) }
    print "STAGE", st, nome, img, plat, pai, UNRES; return }
  if (kw == "ARG") { if (st < 0) sc = "G"; else sc = st; pares(rest, sc, "ARG"); return }
  if (st < 0) return
  if (kw == "ENV") { if (rest ~ /^[A-Za-z_][A-Za-z0-9_.-]*[ \t]/ && rest !~ /^[^ \t]*=/) { k = rest; sub(/[ \t].*/, "", k); v = rest; sub(/^[^ \t]+[ \t]+/, "", v); v = subst(v, st); setvar(st, k, v); print "ENV", st, k, v }
    else pares(rest, st, "ENV"); return }
  if (kw == "EXPOSE") { n = split(subst(rest, st), tk, /[ \t]+/); for (i = 1; i <= n; i++) if (tk[i] != "") print "EXPOSE", st, tk[i]; return }
  if (kw == "HEALTHCHECK") { print "HEALTH", st, (toupper(rest) ~ /^NONE/) ? "NONE" : "CMD"; return }
  if (kw == "USER") { print "USER", st, subst(rest, st); return }
  if (kw == "COPY" || kw == "ADD") { de = ""
    if (rest ~ /\[/) gsub(/[\[\]",]/, " ", rest)
    n = split(rest, tk, /[ \t]+/); j = 0
    for (i = 1; i <= n; i++) { if (tk[i] ~ /^--from=/) { de = substr(tk[i], 8); continue }
      if (tk[i] ~ /^--/) continue
      c = tk[i]; gsub(/^\[|\]$|^"|",?$|^,/, "", c); if (c == "") continue
      src[++j] = c }
    if (de != "") { print "COPYFROM", st, de; return }
    for (i = 1; i < j; i++) { print "COPYSRC", st, src[i]; if (src[i] ~ /^(\.|\.\/|\*|\.\/\*)$/) print "COPYALL", st }
    return }
  if (kw == "RUN") { lw = tolower(rest); net = ""
    if (lw ~ /apt-get[ \t]+(-[a-z-]+[ \t]+)*install|apt[ \t]+install/) net = net " apt"
    if (lw ~ /apk[ \t]+(-[a-z-]+[ \t]+)*add/) net = net " apk"
    if (lw ~ /(yum|dnf|microdnf)[ \t]+(-[a-z-]+[ \t]+)*install/) net = net " yum/dnf"
    if (lw ~ /pip3?[ \t]+(-[a-z-]+[ \t]+)*install|uv[ \t]+pip|poetry[ \t]+install|conda[ \t]+install/) net = net " pip"
    if (lw ~ /npm[ \t]+(ci|install|i)([ \t]|$)|yarn([ \t]+install)?([ \t]|$)|pnpm[ \t]+(install|i)([ \t]|$)/) net = net " npm"
    if (lw ~ /(curl|wget)[ \t]/) net = net " curl/wget"
    if (lw ~ /git[ \t]+clone/) net = net " git"
    if (lw ~ /huggingface-cli[ \t]+download|snapshot_download|from_pretrained/) net = net " modelo"
    if (net != "") print "NET", st, substr(net, 2) } }
BEGIN { OFS = "\t"; st = -1; SQ = sprintf("%c", 39)
  if (ARGS != "") while ((getline l < ARGS) > 0) { i = index(l, "\t"); if (i > 1) BA[substr(l, 1, i - 1)] = substr(l, i + 1) } }
{ linha = $0; sub(/\r$/, "", linha)
  if (term != "") { x = linha; if (tabs) sub(/^\t+/, "", x); if (x == term) term = ""; next }
  if (linha ~ /^[ \t]*#/) next
  if (acum == "" && linha ~ /^[ \t]*$/) next
  if (linha ~ /\\[ \t]*$/) { sub(/\\[ \t]*$/, "", linha); acum = acum linha " "; next }
  ins = acum linha; acum = ""; sub(/^[ \t]+/, "", ins)
  if (match(ins, /<<-?["]?[A-Za-z_][A-Za-z0-9_]*/)) { term = substr(ins, RSTART, RLENGTH); tabs = (term ~ /^<<-/); sub(/^<<-?["]?/, "", term) }
  proc(ins) }
END { if (acum != "") proc(acum)
  fin = st
  if (TARGET != "") { fin = -2; for (j = 0; j <= st; j++) if (NOME[j] == tolower(TARGET)) fin = j }
  if (st < 0) print "ERRO", "FROM 命令がない"
  else if (fin == -2) print "ERRO", "ビルドステージ \"" TARGET "\" (build.target) が Dockerfile に存在しない"
  else print "FINAL", fin }'

# ソースコード -> 読み取られる環境変数: 種別 名前 既定値(0 なし、1 あり、2 必須) ファイル
# shellcheck disable=SC2016
AWK_CODIGO='
BEGIN { OFS = "\t"; Q = sprintf("%c", 39)
  RJS = "process\\.env(\\.[A-Za-z_][A-Za-z0-9_]*|\\[[\"" Q "][A-Za-z_][A-Za-z0-9_]*[\"" Q "]\\])[ \t]*(\\|\\||\\?\\?)?"
  RVI = "import\\.meta\\.env\\.[A-Za-z_][A-Za-z0-9_]*[ \t]*(\\|\\||\\?\\?)?"
  RP1 = "os\\.environ\\[[\"" Q "][A-Za-z_][A-Za-z0-9_]*[\"" Q "]\\]"
  RP2 = "os\\.(environ\\.get|getenv)\\([ \t]*[\"" Q "][A-Za-z_][A-Za-z0-9_]*[\"" Q "][ \t]*,?"
  if (LISTA == "") exit
  while ((getline ARQ < LISTA) > 0) { py = (ARQ ~ /\.py$/)
    while ((getline < ARQ) > 0) {
      if (!py && LANGS ~ /js/) { achar(RJS, "js"); achar(RVI, "vite") }
      if (py && LANGS ~ /py/) { achar(RP1, "py1"); achar(RP2, "py2") } }
    close(ARQ) } }
function achar(re, tipo,   s, m, nm, pd, f) { s = $0
  while (match(s, re)) { m = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
    nm = m; sub(/^(process\.env|import\.meta\.env|os\.environ\.get\(|os\.getenv\(|os\.environ)/, "", nm)
    if (!match(nm, /[A-Za-z_][A-Za-z0-9_]*/)) continue
    nm = substr(nm, RSTART, RLENGTH)
    if (tipo == "py1") pd = 2; else pd = (m ~ /(\|\||\?\?|,)$/) ? 1 : 0
    f = ARQ; if (index(f, BASE "/") == 1) f = substr(f, length(BASE) + 2)
    print (tipo ~ /^py/ ? "py" : tipo), nm, pd, f } }'

# nginx -> pass ホスト ポート | upstream ホスト ポート | upname 名前 | listen ポート
# shellcheck disable=SC2016
AWK_NGINX='
function hp(s, k,   h, p) { sub(/^[a-z]+:\/\//, "", s); sub(/\/.*/, "", s); sub(/;$/, "", s); h = s; p = ""
  if (match(s, /:[0-9]+$/)) { h = substr(s, 1, RSTART - 1); p = substr(s, RSTART + 1) }
  print k "\t" h "\t" p }
function linha(   l, u, s) { sub(/#.*/, ""); l = $0
  if (match(l, /upstream[ \t]+[A-Za-z0-9_.-]+/)) { u = substr(l, RSTART, RLENGTH); sub(/^upstream[ \t]+/, "", u); print "upname\t" u; dentro = 1 }
  if (dentro && match(l, /(^|[ \t;{])server[ \t]+[^ \t;]+/)) { s = substr(l, RSTART, RLENGTH); sub(/.*server[ \t]+/, "", s); hp(s, "upstream") }
  if (dentro && index(l, "}")) dentro = 0
  if (match(l, /(proxy|grpc|fastcgi|uwsgi|scgi)_pass[ \t]+[^ \t;]+/)) { s = substr(l, RSTART, RLENGTH); sub(/^[a-z]+_pass[ \t]+/, "", s); if (s !~ /\$/ && s !~ /^unix:/) hp(s, "pass") }
  if (match(l, /(^|[ \t;{])listen[ \t]+[^ \t;]+/)) { s = substr(l, RSTART, RLENGTH); sub(/.*listen[ \t]+/, "", s)
    if (s ~ /^[0-9]+$/) print "listen\t" s; else if (match(s, /:[0-9]+$/)) print "listen\t" substr(s, RSTART + 1) } }
BEGIN { if (LISTA == "") exit; while ((getline ARQ < LISTA) > 0) { dentro = 0; while ((getline < ARQ) > 0) linha(); close(ARQ) } }'

# .dockerignore/.gitignore のパターン -> パス CAND が除外されていれば 1 (最後に一致したパターンが優先)
# shellcheck disable=SC2016
AWK_IGNORA='
function rx(g,   r, i, c, n) { r = ""; n = length(g)
  for (i = 1; i <= n; i++) { c = substr(g, i, 1)
    if (c == "*") { if (substr(g, i + 1, 1) == "*") { r = r ".*"; i++; if (substr(g, i + 1, 1) == "/") i++ } else r = r "[^/]*" }
    else if (c == "?") r = r "[^/]"
    else if (c ~ /[.+(){}|^$\\]/) r = r "\\" c
    else r = r c }
  return "^" r "$" }
{ sub(/\r$/, ""); p = $0; sub(/^[ \t]+/, "", p); sub(/[ \t]+$/, "", p)
  if (p == "" || p ~ /^#/) next
  neg = 0; if (substr(p, 1, 1) == "!") { neg = 1; p = substr(p, 2) }
  sub(/\/$/, "", p); ancora = (MODO == "docker" || index(p, "/") > 0); sub(/^\.?\//, "", p)
  alvo = ancora ? CAND : BASENOME
  if (alvo ~ rx(p) || (!ancora && CAND ~ rx("**/" p))) r = neg ? 0 : 1 }
END { print r + 0 }'

# ----------------------------------------------------------------------------- ルールエンジン
# ラベル付きデータベース (F ファクト、T terreno、C compose、D Dockerfile、I イメージ、P パス、...) を読み、
# 出力する: R COMP SVC テキスト (要件) | A セクション レベル 範囲 メッセージ 対処 (所見) | Q ... (テスト)
# shellcheck disable=SC2016
AWK_MOTOR='
BEGIN { FS = OFS = "\t"
  split("http 80 https 443 ws 80 wss 443 postgres 5432 postgresql 5432 mysql 3306 mariadb 3306 redis 6379 rediss 6379 mongodb 27017 amqp 5672 amqps 5671 nats 4222 kafka 9092 ftp 21", t, " ")
  for (i = 1; i < 30; i += 2) if (t[i] != "") PADRAO[t[i]] = t[i + 1]
  split("13.1 590.44.01 13.0 580.65.06 12.9 575.51.03 12.8 570.124.06 12.6 560.28.03 12.5 555.42.02 12.4 550.54.14 12.3 545.23.06 12.2 535.54.03 12.1 530.30.02 12.0 525.60.13 11.8 520.61.05", t, " ")
  for (i = 1; i < 30; i += 2) if (t[i] != "") DRVMIN[t[i]] = t[i + 1]
  PISO["13"] = "580"; PISO["12"] = "525"; PISO["11"] = "450"
  CCMIN["13"] = "7.5"; CCMIN["12"] = "5.0"; CCMIN["11"] = "3.5" }
function add(sec, niv, esc, msg, acao) { gsub(/[\t\n]/, " ", msg); gsub(/[\t\n]/, " ", acao); print "A", sec, niv, esc, msg, acao }
function narch(a) { a = tolower(a)
  if (a ~ /^(x86_64|amd64|x64)$/) return "amd64"; if (a ~ /^(aarch64|arm64)$/) return "arm64"
  if (a ~ /^(armv7l|armhf|arm|armv7)$/) return "arm"; if (a ~ /^(i386|i686|386)$/) return "386"; return a }
function qemu(a) { if (a == "amd64") return "qemu-x86_64"; if (a == "arm64") return "qemu-aarch64"; if (a == "386") return "qemu-i386"; return "qemu-" a }
function vcmp(a, b,   x, y, na, nb, n, i, xi, yi) { na = split(a, x, "."); nb = split(b, y, "."); n = na > nb ? na : nb
  for (i = 1; i <= n; i++) { xi = (i <= na) ? x[i] + 0 : 0; yi = (i <= nb) ? y[i] + 0 : 0; if (xi > yi) return 1; if (xi < yi) return -1 }
  return 0 }
function mm(v) { if (match(v, /^[0-9]+(\.[0-9]+)?/)) { v = substr(v, 1, RLENGTH); if (v !~ /\./) v = v ".0"; return v } return "" }
function gib(b) { return sprintf("%.1f GiB", b / 1073741824) }
function segredo(k) { k = toupper(k); return k ~ /(PASS|PWD|SECRET|TOKEN|KEY|CREDENTIAL|PRIVATE|DSN|AUTH|COOKIE|SALT|CERT)/ }
function mostravel(k) { return !segredo(k) && toupper(k) ~ /(^|_)MODEL(_ID|_NAME)?$|^(HF_HOME|HF_HUB_OFFLINE|TRANSFORMERS_OFFLINE|NODE_ENV|CUDA_VISIBLE_DEVICES|NVIDIA_[A-Z_]+)$/ }
function em(x, l) { return index(" " l " ", " " x " ") > 0 }
function mais(l, x) { if (x == "" || em(x, l)) return l; return l == "" ? x : l " " x }
function vir(l, x) { return l == "" ? x : l ", " x }
function curinga(ip) { return ip == "" || ip == "*" || ip == "0.0.0.0" || ip == "::" || ip == "[::]" }
function sobrepoe(a, b) { gsub(/%.*$/, "", a); gsub(/%.*$/, "", b); return curinga(a) || curinga(b) || a == b }
function sensivel(p) { if (p == 5432) return "PostgreSQL"; if (p == 3306) return "MySQL/MariaDB"; if (p == 6379) return "Redis"
  if (p == 27017) return "MongoDB"; if (p == 9200) return "Elasticsearch"; if (p == 11434) return "Ollama"; if (p == 6333) return "Qdrant"; return "" }
function url(v, k,   a, n, parts, i) { UH = ""; UP = ""; US = ""
  if (match(v, /^[A-Za-z][A-Za-z0-9+.-]*:\/\//)) { US = tolower(substr(v, 1, RLENGTH - 3)); a = substr(v, RLENGTH + 1) }
  else if (toupper(k) ~ /_(HOST|HOSTNAME|SERVER|ADDR|ADDRESS)$/ && v ~ /^[A-Za-z0-9._-]+(:[0-9]+)?$/) a = v
  else return 0
  sub(/[\/?#].*$/, "", a); n = split(a, parts, "@"); a = parts[n]
  if (substr(a, 1, 1) == "[") { i = index(a, "]"); UH = substr(a, 1, i); a = substr(a, i + 1); if (a ~ /^:[0-9]+$/) UP = substr(a, 2) }
  else { UH = a; if (match(a, /:[0-9]+$/)) { UH = substr(a, 1, RSTART - 1); UP = substr(a, RSTART + 1) } }
  if (index(UH, ",") > 0) UH = substr(UH, 1, index(UH, ",") - 1)
  UH = tolower(UH); if (UP == "" && US != "") UP = PADRAO[US]
  return UH != "" }
function classe(c, s, h,   i, oc) { CC = ""; CS = ""
  if (h == "localhost" || h ~ /^127\./ || h == "[::1]" || h == "0.0.0.0" || h == "[::]") return "local"
  if (h == "host.docker.internal" || h == "gateway.docker.internal") return "hostdocker"
  if (h ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ || h ~ /^\[/) return "ip"
  if ((c SUBSEP h) in SV) { CC = c; CS = h; return h == s ? "self" : "svc" }
  if (h in CNOME) { CC = CNOMEC[h]; CS = CNOMES[h]; return CC == c ? "svc" : "outro" }
  for (i = 1; i <= NC; i++) { oc = COMP[i]; if (oc != c && ((oc SUBSEP h) in SV)) { CC = oc; CS = h; return "outro" } }
  if (index(h, ".") > 0) return "ext"
  return "desconhecido" }
function redes(c, s,   l, n, t, i, r, o) { l = SNETL[c, s]; if (l == "") l = "default"; o = ""
  n = split(l, t, " "); for (i = 1; i <= n; i++) { r = TN[c, t[i], "name"]; if (r == "") r = PROJ[c] "_" t[i]; o = o " " r }
  return o }
function juntos(c1, s1, c2, s2,   a, b, na, nb, i, j) {
  if (SA[c1, s1, "network_mode"] != "" || SA[c2, s2, "network_mode"] != "") return 1
  na = split(redes(c1, s1), a, " "); nb = split(redes(c2, s2), b, " ")
  for (i = 1; i <= na; i++) for (j = 1; j <= nb; j++) if (a[i] == b[j]) return 1
  return 0 }
# サービスがネットワーク内で受け付けるポート: ports.target、Dockerfile の EXPOSE、イメージの ExposedPorts、イメージの既定値
function portas_int(c, s,   k, i, l, im) { k = c SUBSEP s; l = ""
  for (i = 0; i < NPORT[k]; i++) l = mais(l, PORTF[k, i, "target"])
  l = l " " DEXP[k] " " IMGEXP[IMGN[k]]; im = IMGN[k]
  if (im ~ /postgres/) l = l " 5432"; if (im ~ /redis|valkey/) l = l " 6379"; if (im ~ /mysql|mariadb/) l = l " 3306"; if (im ~ /mongo/) l = l " 27017"
  gsub(/\/(tcp|udp)/, "", l); return l }
# NVIDIA_REQUIRE_*: 空白 = OR、カンマ = AND (NVIDIA Container Toolkit の規則)。ok | falha (失敗) | marca (GPU のブランド次第)
function reqeval(e, cmax, drv, cc,   ncl, cl, i, nk, kk, j, ok, unk, res, nm, op, vv, cur, r) { res = "falha"; ncl = split(e, cl, " ")
  for (i = 1; i <= ncl; i++) { if (cl[i] == "") continue
    nk = split(cl[i], kk, ","); ok = 1; unk = 0
    for (j = 1; j <= nk; j++) {
      if (match(kk[j], /^(cuda|driver|arch)(>=|<=|>|<|=)/)) {
        nm = kk[j]; sub(/(>=|<=|>|<|=).*$/, "", nm); vv = substr(kk[j], length(nm) + 1); op = vv; sub(/^(>=|<=|>|<|=)/, "", vv); op = substr(op, 1, length(op) - length(vv))
        cur = (nm == "cuda") ? cmax : (nm == "driver") ? drv : cc
        if (cur == "") { unk = 1; continue }
        r = vcmp(cur, vv)
        if ((op == ">=" && r < 0) || (op == ">" && r <= 0) || (op == "<=" && r > 0) || (op == "<" && r >= 0) || (op == "=" && r != 0)) ok = 0
      } else unk = 1 }
    if (ok && !unk) return "ok"
    if (ok && unk) res = "marca" }
  return res }
# イメージの実効環境変数: ローカルイメージ > Dockerfile の ENV > ローカルのベースイメージ
function envimg(k, n,   im) { im = IMGN[k]; EVF = ""
  if (IMGP[im] == "1") { if ((im SUBSEP n) in IMGENV) { EVF = "イメージ " im; return IMGENV[im, n] } return "" }
  if ((k SUBSEP n) in DENV) { EVF = "Dockerfile"; return DENV[k, n] }
  im = RAIZ[k]; if (im != "" && IMGP[im] == "1" && ((im SUBSEP n) in IMGENV)) { EVF = "ベースイメージ " im; return IMGENV[im, n] }
  return "" }
function linhagem(k,   f, n, i, j) { f = FIN[k]; delete_lin(k)
  while (f != "" && f >= 0) { LIN[k, f] = 1; if (STP[k, f] < 0) { RAIZ[k] = STB[k, f]; break } f = STP[k, f] }
  for (i = 0; i < STN[k]; i++) if (STP[k, i] < 0 && STB[k, i] != "scratch") BASES[k] = mais(BASES[k], STB[k, i])
  n = ND[k]
  for (i = 1; i <= n; i++) { j = DI[k, i]
    if (DT[k, i] == "ENV") { if ((k SUBSEP j) in LIN) { DENV[k, DA[k, i]] = DB_[k, i]; DENVN[k] = mais(DENVN[k], DA[k, i]) } DTODAS[k] = mais(DTODAS[k], DA[k, i]); DVAL[k, DA[k, i]] = DB_[k, i] }
    else if (DT[k, i] == "ARG") { DTODAS[k] = mais(DTODAS[k], DA[k, i]); if (!((k SUBSEP DA[k, i]) in DVAL) || DB_[k, i] != "") DVAL[k, DA[k, i]] = DB_[k, i] }
    else if (DT[k, i] == "EXPOSE" && ((k SUBSEP j) in LIN)) DEXP[k] = mais(DEXP[k], DA[k, i])
    else if (DT[k, i] == "HEALTH" && ((k SUBSEP j) in LIN)) DHC[k] = DA[k, i]
    else if (DT[k, i] == "COPYALL") DCOPYALL[k] = 1
    else if (DT[k, i] == "NET") DNET[k] = mais(DNET[k], DA[k, i]) } }
function delete_lin(k) { RAIZ[k] = "" }
function dadosdb(c, k,   i, sr, nm) { if (!ENG) return 0
  for (i = 0; i < NVOL[k]; i++) if (VOLF[k, i, "type"] == "volume") { sr = VOLF[k, i, "source"]; nm = TV[c, sr, "name"]; if (nm == "") nm = PROJ[c] "_" sr; if (em(nm, VOLS)) return 1 }
  return 0 }
function temhc(c, s,   k, t, im) { k = c SUBSEP s; t = HCT[k]; sub(/^ +/, "", t)
  if (HC[k, "disable"] == "true" || t ~ /^NONE/) return 0
  if (t != "") return 1
  if (DHC[k] == "CMD") return 1; if (DHC[k] == "NONE") return 0
  im = IMGN[k]; if (IMGP[im] == "1") return IMGHC[im] ~ /^CMD/
  im = RAIZ[k]; if (im != "" && IMGP[im] == "1") return IMGHC[im] ~ /^CMD/
  return -1 }
# 重みの見積もり: 名前の "7B"。4 ビットは 0.5 バイト/パラメータ、8 ビットは 1、それ以外は 2 (fp16/bf16)
function modelo(id,   nm, p, m, l) { MP = 0; MBP = 2; nm = id; sub(/^.*\//, "", nm); l = tolower(nm)
  if (match(nm, /[0-9]+(\.[0-9]+)?[Bb]([^A-Za-z0-9]|$)/)) { p = substr(nm, RSTART, RLENGTH); sub(/[Bb].*$/, "", p); MP = p + 0 }
  if (match(nm, /[0-9]+x[0-9]+(\.[0-9]+)?[Bb]/)) { m = substr(nm, RSTART, RLENGTH); MP = (m + 0) * (substr(m, index(m, "x") + 1) + 0) }
  if (l ~ /awq|gptq|4bit|int4|nf4|q4|gguf|exl2/) MBP = 0.5; else if (l ~ /int8|8bit|q8|fp8/) MBP = 1
  return MP * 1000000000 * MBP }

# ------------------------------------------------------------------ 読み込み
$1 == "F" { F[$2] = $3; next }
$1 == "T" { TJ[$2] = $4; if ($2 ~ /^secoes\/rede\/escuta\//) TESC[++NTE] = $4; next }
$1 == "M" { NC++; COMP[NC] = $2; CDIR[$2] = $3; next }
$1 == "E" { CERR[$2] = vir(CERR[$2], $3); next }
$1 == "W" { UNSET[$2] = vir(UNSET[$2], $3); next }
$1 == "P" { PK[$2] = $3; next }
$1 == "K" { KN[$2] = $3 "\t" $4; next }
$1 == "I" { IMGP[$2] = $3; IMGA[$2] = $4; IMGOS[$2] = $5; IMGHC[$2] = $7; IMGSZ[$2] = $8; next }
$1 == "IE" { IMGENV[$2, $3] = $4; next }
$1 == "IN" { IMGENVN[$2] = mais(IMGENVN[$2], $3); next }
$1 == "IX" { IMGEXP[$2] = mais(IMGEXP[$2], $3); next }
$1 == "X" { k = $2 SUBSEP $3; NX[k]++; XT[k, NX[k]] = $4; XN[k, NX[k]] = $5; XD[k, NX[k]] = $6; XF[k, NX[k]] = $7; next }
$1 == "N" { k = $2 SUBSEP $3; NN[k]++; NGT[k, NN[k]] = $4; NGH[k, NN[k]] = $5; NGP[k, NN[k]] = $6; next }
$1 == "G" { G[$2, $3, $4] = $5; next }
$1 == "J" { k = $2 SUBSEP $3; if ($4 == "DEP" || $4 == "PYDEP") DEPS[k] = mais(DEPS[k], $5); else J[k, $4] = $5; if ($4 == "PYDEP") PYV[k, $5] = $6; next }
$1 == "D" { k = $2 SUBSEP $3
  if ($4 == "STAGE") { if ($5 + 1 > STN[k]) STN[k] = $5 + 1; STB[k, $5] = $7; STPL[k, $5] = $8; STP[k, $5] = $9; STU[k, $5] = $10 }
  else if ($4 == "FINAL") FIN[k] = $5
  else if ($4 == "ERRO") DERR[k] = $5
  else { ND[k]++; DT[k, ND[k]] = $4; DI[k, ND[k]] = $5; DA[k, ND[k]] = $6; DB_[k, ND[k]] = $7 }
  next }
$1 == "C" { c = $2; p = $3; v = $5; n = split(p, a, "/")
  if (p == "name") { PROJ[c] = v; next }
  if (a[1] == "services" && n >= 3) { s = a[2]; k = c SUBSEP s
    if (!(k in SV)) { SV[k] = 1; SVL[c] = mais(SVL[c], s) }
    f = a[3]
    if (n == 3) { SA[k, f] = v; if (f == "container_name") { CNOME[v] = 1; CNOMEC[v] = c; CNOMES[v] = s } next }
    if (f == "build") { BUILD[k] = 1; if (n == 4) SA[k, "build_" a[4]] = v; else if (a[4] == "args" && n == 5) { BARG[k, a[5]] = v; BARGN[k] = mais(BARGN[k], a[5]) } next }
    if (f == "environment" && n == 4) { ENVV[k, a[4]] = v; ENVT[k, a[4]] = $4; ENVN[k] = mais(ENVN[k], a[4]); next }
    if (f == "ports" && n == 5) { PORTF[k, a[4], a[5]] = v; if (a[4] + 1 > NPORT[k]) NPORT[k] = a[4] + 1; next }
    if (f == "volumes" && n >= 5) { g = a[5]; if (n == 6) g = a[5] "_" a[6]; VOLF[k, a[4], g] = v; if (a[4] + 1 > NVOL[k]) NVOL[k] = a[4] + 1; next }
    if (f == "devices" && n == 5) { DEVF[k, a[4], a[5]] = v; if (a[4] + 1 > NDEV[k]) NDEV[k] = a[4] + 1; next }
    if (f == "deploy" && a[4] == "resources" && n == 6) { RES[k, a[5], a[6]] = v; next }
    if (f == "deploy" && a[4] == "resources" && a[5] == "reservations" && a[6] == "devices" && n >= 8) { g = "d" a[7]; GRQ[k] = mais(GRQ[k], g)
      if (n == 8) GQ[k, g, a[8]] = v; else GQ[k, g, a[8]] = vir(GQ[k, g, a[8]], v); next }
    if (f == "gpus" && n >= 5) { g = "g" a[4]; GRQ[k] = mais(GRQ[k], g); if (n == 5) GQ[k, g, a[5]] = v; else GQ[k, g, a[5]] = vir(GQ[k, g, a[5]], v); next }
    if (f == "healthcheck") { if (n == 4) HC[k, a[4]] = v; else if (a[4] == "test") HCT[k] = HCT[k] " " v; next }
    if (f == "depends_on" && n == 5) { DEPC[k, a[4], a[5]] = v; DEPL[k] = mais(DEPL[k], a[4]); next }
    if (f == "networks" && n >= 4) { SNETL[c, s] = mais(SNETL[c, s], a[4]); next }
    if (f == "extra_hosts" && n == 4) { XH[k] = XH[k] " " v; next }
    next }
  if (a[1] == "networks" && n == 3) { TN[c, a[2], a[3]] = v; TNL[c] = mais(TNL[c], a[2]); next }
  if (a[1] == "volumes" && n == 3) { TV[c, a[2], a[3]] = v; TVL[c] = mais(TVL[c], a[2]); next }
  if ((a[1] == "secrets" || a[1] == "configs") && n == 3 && a[3] == "file") { SECF[c, a[1] "/" a[2]] = v; SECL[c] = mais(SECL[c], a[1] "/" a[2]) }
  next }

# ------------------------------------------------------------------ 解析
END {
  ENG = (F["ENGINE"] == "1"); DESK = (F["DESKTOP"] == "1"); ROOTL = (F["ROOTLESS"] == "1")
  NCPU = F["ENGINE_NCPU"] + 0; if (NCPU == 0) NCPU = F["HOST_NCPU"] + 0
  MEMB = F["ENGINE_MEM_BYTES"] + 0; if (MEMB == 0) MEMB = F["HOST_MEM_KB"] * 1024
  EARCH = narch(F["ENGINE_ARCH"] != "" ? F["ENGINE_ARCH"] : F["ARCH"])
  LIVRE = (F["DOCKER_ROOT_LIVRE_KB"] != "" ? F["DOCKER_ROOT_LIVRE_KB"] : F["RAIZ_LIVRE_KB"]) * 1024
  SELENF = (F["SELINUX"] ~ /^Enforcing/ || TJ["secoes/privilegios/selinux"] == "enforcing")
  UNPRIV = F["PORTA_NAO_PRIV_INICIO"] != "" ? F["PORTA_NAO_PRIV_INICIO"] + 0 : 1024
  nd = split(F["PORTAS_DOCKER"], t, ";")
  for (i = 1; i <= nd; i++) { split(t[i], u, "|"); NPD++; PDI[NPD] = u[1]; PDP[NPD] = u[2]; PDR[NPD] = u[3]; PDJ[NPD] = u[4]; PDS[NPD] = u[5]; PDC[NPD] = u[6] }
  nd = split(F["PORTAS_ESCUTA"], t, ";")
  for (i = 1; i <= nd; i++) { split(t[i], u, "|"); NPE++; PEI[NPE] = u[1]; PEP[NPE] = u[2] }
  for (i = 1; i <= NTE; i++) { split(TESC[i], u, " "); pr = u[1]; ad = u[2]
    if (index(ad, ":") > 0) { po = ad; sub(/^.*:/, "", po); ad = substr(ad, 1, length(ad) - length(po) - 1) }
    else { po = ad; sub(/^.*\./, "", po); ad = substr(ad, 1, length(ad) - length(po) - 1) }
    NTP++; TPR[NTP] = pr; TPA[NTP] = ad; TPP[NTP] = po; TPN[NTP] = u[3] }
  VOLS = F["VOLUMES_DOCKER"]; gsub(/;/, " ", VOLS); REDES = F["REDES_DOCKER"]; gsub(/;/, " ", REDES)

  # ---- 準備: イメージ、Dockerfile の系譜、GPU の要求
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " ")
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s
      IMGN[k] = SA[k, "image"]; if (IMGN[k] == "" && BUILD[k]) IMGN[k] = PROJ[c] "-" s
      if (BUILD[k]) linhagem(k); else RAIZ[k] = IMGN[k]
      TEMB = TEMB || BUILD[k]
      if (HC[k, "start_interval"] != "") STARTI = vir(STARTI, c "/" s) } }

  # ================================================================ 1. 要件 (概要)
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " ")
    if (CERR[c] != "") { print "R", c, "", "compose を読めなかった: " CERR[c]; continue }
    print "R", c, "", "compose プロジェクト \"" PROJ[c] "\" · サービス " ns " 個: " SVL[c]
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s; l = ""
      if (BUILD[k]) l = "build " (SA[k, "build_dockerfile"] != "" ? SA[k, "build_dockerfile"] : "Dockerfile") (BASES[k] != "" ? " (ベース " BASES[k] ")" : "") " → " IMGN[k]
      else l = "イメージ " IMGN[k]
      if (SA[k, "platform"] != "") l = l " · platform " SA[k, "platform"]
      print "R", c, s, l; l = ""
      for (i = 0; i < NPORT[k]; i++) { h = PORTF[k, i, "published"]; pr = PORTF[k, i, "protocol"]
        l = vir(l, (PORTF[k, i, "host_ip"] != "" ? PORTF[k, i, "host_ip"] ":" : "") (h != "" ? h : "(ランダム)") "→" PORTF[k, i, "target"] (pr != "" && pr != "tcp" ? "/" pr : "")) }
      if (l != "") l = "ポート " l
      cp = RES[k, "limits", "cpus"]; if (cp == "") cp = SA[k, "cpus"]; me = RES[k, "limits", "memory"]; if (me == "") me = SA[k, "mem_limit"]
      if (cp != "" || me != "") l = vir(l, "制限 " (cp != "" ? cp " CPU" : "") (cp != "" && me != "" ? " / " : "") (me != "" ? gib(me) : ""))
      if (GRQ[k] != "") l = vir(l, "NVIDIA GPU")
      if (SA[k, "runtime"] == "nvidia") l = vir(l, "runtime nvidia")
      nd = split(DEPL[k], u, " "); x = ""
      for (i = 1; i <= nd; i++) x = vir(x, u[i] " (" DEPC[k, u[i], "condition"] ")")
      if (x != "") l = vir(l, "依存先 " x)
      if (l != "") print "R", c, s, l; l = ""
      nv = split(ENVN[k], u, " "); nseg = 0; dst = ""
      for (i = 1; i <= nv; i++) { if (segredo(u[i])) nseg++; if (url(ENVV[k, u[i]], u[i])) dst = mais(dst, UH (UP != "" ? ":" UP : "")) }
      if (nv > 0) l = "変数 " nv " 個 (秘密らしい名前 " nseg " 個)"
      n = split(dst, u, " "); x = ""; for (i = 1; i <= n; i++) if (index(u[i], ":") > 0 || index(" " dst, " " u[i] ":") == 0) x = mais(x, u[i])
      if (x != "") l = vir(l, "接続先 " x)
      nb = 0; nvn = 0; for (i = 0; i < NVOL[k]; i++) { if (VOLF[k, i, "type"] == "bind") nb++; else if (VOLF[k, i, "type"] == "volume") nvn++ }
      if (nb + nvn > 0) l = vir(l, (nvn ? "ボリューム " nvn " 個" : "") (nvn && nb ? " + " : "") (nb ? "バインドマウント " nb " 個" : ""))
      if (l != "") print "R", c, s, l } }

  # ================================================================ 2. プラットフォームと Docker
  if (F["DOCKER_CLI"] == "0") add("plat", "FALTA", "servidor", "Docker がインストールされていない", "Docker Engine をインストールする: https://docs.docker.com/engine/install/")
  else if (!ENG) {
    if (F["ENGINE_DIAG"] == "permissao") add("plat", "FALTA", "servidor", "ユーザー " F["USUARIO"] " は Docker デーモンにアクセスできない (ソケットで permission denied)", "sudo で実行するか、docker グループに入る (root と同等) か、rootless モードを使う")
    else add("plat", "FALTA", "servidor", "Docker デーモンが応答しない (" F["ENGINE_ERRO"] ")", "sudo systemctl start docker   (確認: docker info)")
    add("plat", "INFO", "servidor", "デーモンがないため、イメージの有無、コンテナのポート、既存のボリュームとネットワークは「確認していない」", "")
  } else add("plat", "OK", "servidor", "Docker Engine " F["ENGINE_VERSAO"] " · " F["ENGINE_OS"] " · " EARCH (ROOTL ? " · rootless" : "") (DESK ? " (Docker Desktop: CPU、RAM、ディスクは VM のもの)" : ""), "")
  ct = F["COMPOSE_TIPO"]
  if (ct == "plugin" || ct == "standalone") add("plat", "OK", "servidor", "Docker Compose " F["COMPOSE_VERSAO"] (ct == "standalone" ? " (スタンドアロンバイナリ)" : ""), "")
  else if (ct == "v1") add("plat", "FALTA", "servidor", "docker-compose v1 (" F["COMPOSE_VERSAO"] ") しかない。廃止済みで、現在の形式と互換性がない", "プラグインをインストールする: https://docs.docker.com/compose/install/")
  else if (F["DOCKER_CLI"] != "0") add("plat", "FALTA", "servidor", "Docker Compose がない", "https://docs.docker.com/compose/install/")
  for (ci = 1; ci <= NC; ci++) if (CERR[COMP[ci]] != "") add("plat", "FALTA", COMP[ci], "compose を読めなかった: " CERR[COMP[ci]], "修正して確認する: docker compose config")
  if (TEMB && F["DOCKER_CLI"] == "1" && F["BUILDX_VERSAO"] == "") add("plat", "ATENCAO", "servidor", "buildx がない: 現在の docker compose build はこれに依存する", "docker-buildx プラグイン (パッケージ docker-buildx-plugin) をインストールする")
  if (STARTI != "" && ENG && vcmp(F["ENGINE_VERSAO"], "25.0") < 0) add("plat", "ATENCAO", STARTI, "healthcheck.start_interval には Docker Engine 25.0+ が必要。このエンジンは " F["ENGINE_VERSAO"], "エンジンを更新するか、start_interval を削除する")
  ctr = TJ["secoes/isolamento/container"]
  if (F["DENTRO_DE_CONTEINER"] == "1" || (ctr != "" && ctr !~ /^(n|未検出|なし)/)) add("plat", "ATENCAO", "servidor", "この解析はコンテナの「内側」で実行されている (" (ctr != "" ? ctr : "/.dockerenv") "): 見えている Docker はソケット経由のホストのものかもしれない", "サーバー上で直接実行すること")
  if (TJ["secoes/privilegios/classe"] != "") add("plat", "INFO", "servidor", (TJ["meta/usuario"] != "" ? TJ["meta/usuario"] : F["USUARIO"]) " の権限: " TJ["secoes/privilegios/classe"], "")
  if (TJ["secoes/isolamento/cadeia"] != "") add("plat", "INFO", "servidor", "隔離: " TJ["secoes/isolamento/cadeia"], "")

  # ---- イメージのアーキテクチャ
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " ")
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s; im = IMGN[k]; pa = ""
      if (SA[k, "platform"] != "") { pa = SA[k, "platform"]; sub(/^[a-z]+\//, "", pa); sub(/\/.*$/, "", pa); pa = narch(pa) }
      else if (IMGP[im] == "1") pa = narch(IMGA[im])
      if (pa == "" || EARCH == "" || pa == EARCH) continue
      ARQDIF[k] = pa
      if (DESK) add("plat", "ATENCAO", c "/" s, pa " イメージを " EARCH " のエンジンで実行: Docker Desktop によるエミュレーション (低速。一部のイメージは失敗する)", EARCH " 用のイメージ (マルチアーキテクチャ) を使う")
      else if (em(qemu(pa), F["BINFMT"])) add("plat", "ATENCAO", c "/" s, pa " イメージを " EARCH " のエンジンで実行: binfmt/QEMU によるエミュレーション (大幅に低速)", EARCH " 用のイメージ (マルチアーキテクチャ) を使う")
      else add("plat", "FALTA", c "/" s, pa " イメージを " EARCH " のエンジンで実行し、エミュレーションも未登録: コンテナは \"exec format error\" で失敗する", "linux/" EARCH " 用にイメージを再ビルド/取得する") } }

  # ================================================================ 3. リソース
  soma = 0; nlim = 0; semlim = ""
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " ")
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s; e = c "/" s
      cp = RES[k, "limits", "cpus"]; if (cp == "") cp = SA[k, "cpus"]
      me = RES[k, "limits", "memory"]; if (me == "") me = SA[k, "mem_limit"]
      cs = SA[k, "cpuset"]; mr = RES[k, "reservations", "memory"]; if (mr == "") mr = SA[k, "mem_reservation"]
      if (cp + 0 > 0) { nlim++
        if (F["LIMITE_CPU_QUOTA"] == "false") add("rec", "FALTA", e, "CPU 制限 (" cp ") があるが、エンジンが CPU クォータに非対応: Docker はコンテナの作成を拒否する (NanoCPUs can not be set)", "rootless では cpu コントローラーを委譲した cgroup v2 (systemd) が必要。または制限を削除する")
        else if (NCPU > 0 && cp + 0 > NCPU) add("rec", "FALTA", e, "CPU 制限が " cp " だが、エンジンの CPU は " NCPU ": Docker はコンテナの作成を拒否する (range of CPUs is from 0.01 to " sprintf("%.2f", NCPU) ")", "deploy.resources.limits.cpus を " NCPU " 以下にする")
        else OKCPU = vir(OKCPU, s " " cp) }
      if (cs != "") { n = split(cs, u, /[,-]/); mx = 0; for (i = 1; i <= n; i++) if (u[i] + 0 > mx) mx = u[i] + 0
        if (F["LIMITE_CPUSET"] == "false") add("rec", "ATENCAO", e, "cpuset \"" cs "\" があるが、エンジンが cpuset に非対応: Docker はこの制約を無視する", "")
        else if (NCPU > 0 && mx >= NCPU) add("rec", "FALTA", e, "cpuset \"" cs "\" が CPU " mx " を使うが、エンジンにある CPU は 0-" NCPU - 1 " のみ (Requested CPUs are not available)", "存在する CPU に合わせて cpuset を修正する") }
      if (me + 0 > 0) { nlim++; soma += me
        if (F["LIMITE_MEMORIA"] == "false") add("rec", "ATENCAO", e, "メモリ制限 " gib(me) " があるが、エンジンが非対応: Docker はこれを無視する (コンテナは RAM をすべて使いうる)", "rootless では memory コントローラーを委譲した cgroup v2 が必要")
        else if (MEMB > 0 && me + 0 > MEMB) add("rec", "ATENCAO", e, "メモリ制限 " gib(me) " がエンジンの RAM (" gib(MEMB) ") より大きい: 実質的に制限にならない", "") }
      else semlim = vir(semlim, s)
      if (mr + 0 > 0) somar += mr } }
  if (OKCPU != "") add("rec", "OK", "projeto", "CPU 制限はエンジンの CPU " NCPU " 個の範囲内 (" OKCPU ")", "")
  if (MEMB > 0 && soma > MEMB) add("rec", "ATENCAO", "projeto", "メモリ制限の合計 (" gib(soma) ") がエンジンの RAM (" gib(MEMB) ") を超える: 全サービスに負荷がかかると OOM killer が発動する", "")
  else if (soma > 0) add("rec", "OK", "projeto", "メモリ制限の合計 " gib(soma) " はエンジンの RAM (" gib(MEMB) ") に収まる", "")
  if (MEMB > 0 && somar > MEMB) add("rec", "ATENCAO", "projeto", "メモリ予約の合計 (" gib(somar) ") がエンジンの RAM を超える", "")
  if (semlim != "") add("rec", "INFO", "projeto", "メモリ制限なし: " semlim " (実際の消費量は実行時にしか分からない: docker stats)", "")
  if (MEMB > 0) add("rec", "INFO", "servidor", "エンジン: CPU " NCPU " 個、RAM " gib(MEMB) (DESK ? " (Docker Desktop の VM)" : ""), "")

  # ================================================================ 4. ポート
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " ")
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s
      for (i = 0; i < NPORT[k]; i++) { pu = PORTF[k, i, "published"]; if (pu == "") continue
        a1 = pu; b1 = pu; if (index(pu, "-") > 0) { a1 = substr(pu, 1, index(pu, "-") - 1); b1 = substr(pu, index(pu, "-") + 1) }
        for (q = a1 + 0; q <= b1 + 0 && q - a1 < 1024; q++) { NPL++; PLC[NPL] = c; PLS[NPL] = s; PLI[NPL] = PORTF[k, i, "host_ip"]; PLP[NPL] = q
          PLR[NPL] = PORTF[k, i, "protocol"] != "" ? PORTF[k, i, "protocol"] : "tcp"; PUB[q] = 1 } } } }
  livres = ""
  for (i = 1; i <= NPL; i++) { e = PLC[i] "/" PLS[i]; p = PLP[i]; pr = PLR[i]; pe = p "/" pr
    for (j = 1; j < i; j++) if (PLP[j] == p && PLR[j] == pr && sobrepoe(PLI[i], PLI[j]) && !(PLC[j] == PLC[i] && PLS[j] == PLS[i]))
      add("port", "FALTA", e, "ポート " pe " は " PLC[j] "/" PLS[j] " も公開している: 後から起動した方が失敗する (port is already allocated)", "公開ポートのどちらかを変更する")
    if (ROOTL && p < UNPRIV) add("port", "FALTA", e, "ポート " p " < " UNPRIV " (rootless Docker): 公開する権限がない", "sudo sysctl net.ipv4.ip_unprivileged_port_start=" p "  (/etc/sysctl.d で永続化) するか、" UNPRIV " 以上のポートで公開する")
    dono = ""; meu = 0
    for (j = 1; j <= NPD; j++) if (PDP[j] == p && PDR[j] == pr && sobrepoe(PLI[i], PDI[j])) {
      if (PDJ[j] == PROJ[PLC[i]] && PDS[j] == PLS[i]) meu = 1; else dono = PDC[j] (PDJ[j] != "" ? " (プロジェクト " PDJ[j] ")" : "") }
    if (dono != "") add("port", "FALTA", e, "ポート " pe " はすでにコンテナ " dono " が公開している", "もう一方を停止する (docker stop / docker compose -p PROJECT down) か、ポートを変更する")
    else if (meu) add("port", "OK", e, "ポート " pe ": このサービス自身が使用中 (プロジェクトはすでにここで動いている)", "")
    else { proc = ""; achou = 0
      if (pr == "tcp") for (j = 1; j <= NPE; j++) if (PEP[j] == p && sobrepoe(PLI[i], PEI[j])) achou = 1
      for (j = 1; j <= NTP; j++) if (TPP[j] == p && index(TPR[j], pr) == 1 && sobrepoe(PLI[i], TPA[j])) { achou = 1; if (TPN[j] != "") proc = TPN[j] }
      if (achou) add("port", "FALTA", e, "ポート " pe " はホストのプロセスが使用中" (proc != "" ? " (" proc ")" : ""), "ポートを空けるか、compose で別のポートを公開する")
      else if (pr == "tcp" && ("PORTAS_ESCUTA" in F)) livres = vir(livres, p)
      else if (pr != "tcp" && NTE == 0) add("port", "INFO", e, "ポート " pe " は未確認 (UDP ポートの一覧は terreno.sh から得るが、実行されていない)", "") }
    nm = sensivel(PLP[i])
    if (nm != "" && curinga(PLI[i])) {
      if (F["UFW"] == "1") add("port", "RISCO", e, nm " を全インターフェースで公開 (ポート " p ")。ufw は Docker が公開したポートをフィルタリング「しない」: ネットワークからアクセス可能", "コンテナからしか使わないなら ports: を削除。ローカルアクセスのみなら 127.0.0.1:" p ":" p " で公開する")
      else add("port", "ATENCAO", e, nm " を全インターフェースで公開 (ポート " p "): ネットワーク上の他マシンからアクセス可能", "コンテナからしか使わないなら ports: を削除。ローカルアクセスのみなら 127.0.0.1:" p ":" p " で公開する") } }
  if (livres != "") add("port", "OK", "projeto", "このサーバーで空いているポート: " livres, "")
  if (NPL > 0 && !("PORTAS_ESCUTA" in F)) add("port", "INFO", "projeto", "ホストのポートは未確認 (varredura.sh の一覧がない)", "")

  # ================================================================ 5. サービス間ネットワークと外部への通信
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " ")
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s; e = c "/" s; nmd = SA[k, "network_mode"]
      nv = split(ENVN[k], u, " ")
      for (i = 1; i <= nv; i++) { kk = u[i]; if (!url(ENVV[k, kk], kk)) continue
        destino(c, s, kk, UH, UP, "変数 " kk) }
      for (i = 1; i <= NN[k]; i++) if (NGT[k, i] == "upname") UPN[k] = mais(UPN[k], NGH[k, i])
      lis = ""; for (i = 1; i <= NN[k]; i++) if (NGT[k, i] == "listen") lis = mais(lis, NGH[k, i])
      for (i = 1; i <= NN[k]; i++) { if (NGT[k, i] != "pass" && NGT[k, i] != "upstream") continue
        h = tolower(NGH[k, i]); if (NGT[k, i] == "pass" && em(h, UPN[k])) continue
        destino(c, s, "nginx", h, NGP[k, i] != "" ? NGP[k, i] : 80, "nginx (proxy_pass/upstream)") }
      if (lis != "") for (i = 0; i < NPORT[k]; i++) { tg = PORTF[k, i, "target"]; if (tg != "" && !em(tg, lis)) add("rede", "ATENCAO", e, "コンテナのポート " tg " を公開しているが、nginx は " lis " で待ち受けている", "ports: を nginx の listen に合わせる") }
      # ブラウザーが読むビルド時変数 (Vite/CRA/Next/Vue): JavaScript に埋め込まれる
      if (BUILD[k]) { l = BARGN[k] " " DTODAS[k] " " G[c, s, "BUILDENVKEYS"]; n = split(l, u, " "); vistos = ""
        for (i = 1; i <= n; i++) { kk = u[i]; if (kk !~ /^(VITE_|REACT_APP_|NEXT_PUBLIC_|VUE_APP_)/ || em(kk, vistos)) continue; vistos = mais(vistos, kk)
          v = ((k SUBSEP kk) in BARG) ? BARG[k, kk] : ((k SUBSEP kk) in DVAL && DVAL[k, kk] != "") ? DVAL[k, kk] : G[c, s, "BUILDENV_" kk]
          if (!url(v, kk)) continue
          cl = classe(c, s, UH)
          if (cl == "local") {
            if (UP != "" && !(UP in PUB)) add("rede", "FALTA", e, kk " (ビルド時に JavaScript へ埋め込み) は " UH ":" UP " を指すが、ポート " UP " を公開しているサービスはない", "相対パス (例: /api と nginx のプロキシ) か、サーバーの公開アドレスを使う")
            else add("rede", "ATENCAO", e, kk " (ビルド時に JavaScript へ埋め込み) は " UH ":" UP " を指す: アクセスした人の「ブラウザー」は自分のマシンを呼ぶ — このサーバー上のブラウザーでしか動かない", "相対パス (例: /api と nginx のプロキシ) か、サーバーの公開アドレスを使い、その後再ビルドする") }
          else if (cl == "svc" || cl == "outro" || cl == "self") add("rede", "FALTA", e, kk " は \"" UH "\" (Docker のサービス名) を指す: ユーザーのブラウザーはこの名前を解決できない", "公開アドレスか、プロキシが提供する相対パスを使う")
          else if (cl == "ext") { EXT[UH ":" (UP != "" ? UP : 443)] = 1 } } }
      # サーバーを必要とする依存関係 (データベース、キュー、キャッシュ)
      nd = split(DEPS[k], u, " ")
      for (i = 1; i <= nd; i++) { d = tolower(u[i]); inf = ""; rx = ""
        if (d ~ /^(ioredis|redis|bull|bullmq)$/) { inf = "Redis"; rx = "redis|valkey|keydb|dragonfly" }
        else if (d ~ /^(pg|postgres|psycopg|psycopg2|psycopg2-binary|asyncpg)$/) { inf = "PostgreSQL"; rx = "postgres|postgis|timescale|pgvector" }
        else if (d ~ /^(mysql|mysql2|pymysql|mysqlclient)$/) { inf = "MySQL/MariaDB"; rx = "mysql|mariadb" }
        else if (d ~ /^(mongoose|mongodb|pymongo|motor)$/) { inf = "MongoDB"; rx = "mongo" }
        else if (d ~ /^(amqplib|pika|aio-pika)$/) { inf = "RabbitMQ"; rx = "rabbitmq" }
        else if (d ~ /^(kafkajs|kafka-python|confluent-kafka)$/) { inf = "Kafka"; rx = "kafka|redpanda" }
        if (inf == "" || em(inf, INFV[k])) continue; INFV[k] = mais(INFV[k], inf); ach = 0
        for (cj = 1; cj <= NC; cj++) { n2 = split(SVL[COMP[cj]], S2, " "); for (j = 1; j <= n2; j++) { im = IMGN[COMP[cj] SUBSEP S2[j]] " " BASES[COMP[cj] SUBSEP S2[j]]; if (tolower(im) ~ rx) ach = 1 } }
        if (!ach) add("rede", "ATENCAO", e, "コードは " u[i] " (" inf ") を使うが、compose に " inf " のサービスがない", inf " がプロジェクト外に存在しアクセス可能である必要がある (変数の URL を確認)。または compose にサービスを追加する") }
      # 実行時のインターネットへの通信 (SDK とモデルのダウンロード)
      for (i = 1; i <= nd; i++) { d = tolower(u[i])
        if (d == "openai") EXTS[e] = mais(EXTS[e], "api.openai.com:443")
        if (d == "@anthropic-ai/sdk" || d == "anthropic") EXTS[e] = mais(EXTS[e], "api.anthropic.com:443")
        if (d == "@google/generative-ai" || d == "google-generativeai" || d == "@google/genai") EXTS[e] = mais(EXTS[e], "generativelanguage.googleapis.com:443") }
      mid = ""; nv2 = split(ENVN[k] " " DENVN[k], u2, " "); for (i = 1; i <= nv2; i++) if (mostravel(u2[i]) && toupper(u2[i]) ~ /MODEL/) { mid = (k SUBSEP u2[i]) in ENVV ? ENVV[k, u2[i]] : DENV[k, u2[i]]; if (mid != "") break }
      MID[k] = mid
      if (mid != "" && DEPS[k] ~ /(transformers|huggingface|sentence-transformers|vllm|diffusers)/ && ENVV[k, "HF_HUB_OFFLINE"] != "1" && ENVV[k, "TRANSFORMERS_OFFLINE"] != "1") { EXTS[e] = mais(EXTS[e], "huggingface.co:443"); BAIXA[k] = 1
        b = modelo(mid); if (b > 0) {
          if (LIVRE > 0 && b > LIVRE) add("arm", "FALTA", e, "モデル " mid " (~" gib(b) "、見積もり) は Docker のディスクにダウンロードされるが、空きは " gib(LIVRE) " しかない", "空き容量を確保するか、Docker の data-root を移す")
          else add("arm", "INFO", e, "モデル " mid " (~" gib(b) "、見積もり) は初回起動時に Hugging Face からダウンロードされる (キャッシュ (HF_HOME) がすでにボリュームにある場合を除く)", "") } }
      if (EXTS[e] != "") { add("rede", "INFO", e, "実行時にインターネットへの通信が必要: " EXTS[e], ""); n = split(EXTS[e], u, " "); for (i = 1; i <= n; i++) EXT[u[i]] = 1 } } }
  for (e in ROK) add("rede", "OK", e, "内部の接続先は名前解決でき、ネットワークを共有している: " ROK[e], "")
  for (h in EXT) { split(h, u, ":"); print "Q", "HOST", u[1], u[2] }
  if (F["SUBREDE_COLISAO"] != "") add("rede", "ATENCAO", "servidor", "Docker のサブネットがホストのルートと衝突: " F["SUBREDE_COLISAO"], "daemon.json で default-address-pools を設定する")

  # ================================================================ 6. ストレージ
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " ")
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s; e = c "/" s
      for (i = 0; i < NVOL[k]; i++) { ty = VOLF[k, i, "type"]; sr = VOLF[k, i, "source"]; tg = VOLF[k, i, "target"]
        if (ty == "bind") { pk = PK[sr]; bn = sr; sub(/^.*\//, "", bn); bt = tg; sub(/^.*\//, "", bt)
          if (sr ~ /docker\.sock$/) add("arm", "RISCO", e, "Docker のソケット (" sr ") をマウントしている: コンテナを制御できる者はマシンを制御できる", "避けること。不可欠なら最小権限のソケットプロキシを使う")
          if (sr == "/") add("arm", "RISCO", e, "ホストのルート (/) をマウントしている", "")
          if (pk == "-") {
            if (VOLF[k, i, "bind_create_host_path"] == "false") add("arm", "FALTA", e, "バインドマウント: マウント元 " sr " が存在しない (create_host_path: false → compose は拒否する)", "up の前に " sr " を作成する")
            else if (bn ~ /.\.[A-Za-z0-9]+$/ || bt ~ /.\.[A-Za-z0-9]+$/) add("arm", "FALTA", e, "バインドマウント: ファイル " sr " が存在しない — Docker はこの名前で「ディレクトリ」を作り、コンテナには " tg " の代わりにディレクトリが見える", "最初の up の前にファイルを作成する (すでに作られたディレクトリがあれば削除する)")
            else add("arm", "ATENCAO", e, "バインドマウント: ディレクトリ " sr " が存在しない — 空で作成される (rootful Docker では所有者 root)", "コンテナのプロセスが期待する所有者と権限で、事前に作成する") }
          else if (pk != "") BOK = vir(BOK, s ":" bn)
          if (SELENF && VOLF[k, i, "bind_selinux"] == "") add("arm", "ATENCAO", e, "SELinux が Enforcing で、バインドマウント " sr " に :z/:Z がない: コンテナは permission denied になる", "ボリュームに :z (共有) または :Z (専用) を付ける") }
        else if (ty == "volume" && sr != "") { nm = TV[c, sr, "name"]; if (nm == "") nm = PROJ[c] "_" sr
          if (TV[c, sr, "external"] == "true") { if (ENG && !em(nm, VOLS)) add("arm", "FALTA", e, "外部ボリューム " nm " が存在しない", "docker volume create " nm) }
          else if (ENG && em(nm, VOLS)) {
            if (IMGN[k] ~ /postgres|mysql|mariadb|mongo/) add("arm", "ATENCAO", e, "ボリューム " nm " はデータ入りですでに存在する: データベースの初期化変数 (ユーザー/パスワード/DB) は「無視」され、初回起動時の値が有効", "新規インストールならボリュームを削除する (docker volume rm " nm ") — データは消える")
            else add("arm", "INFO", e, "ボリューム " nm " はすでに存在する: 以前の実行のデータが再利用される", "") } } }
      for (i = 0; i < NDEV[k]; i++) { sr = DEVF[k, i, "source"]; if (sr ~ /^\/dev\/(nvidia|kfd|dri)/) continue
        if (PK[sr] == "-") add("arm", "FALTA", e, "デバイス " sr " はこのサーバーに存在しない", "") } }
    nt = split(SECL[c], u, " "); for (i = 1; i <= nt; i++) { sr = SECF[c, u[i]]; if (PK[sr] == "-") add("arm", "FALTA", c, u[i] ": ファイル " sr " が存在しない", "ファイルを作成する (バージョン管理の外で)") }
    nt = split(TNL[c], u, " "); for (i = 1; i <= nt; i++) if (TN[c, u[i], "external"] == "true") { nm = TN[c, u[i], "name"]; if (nm == "") nm = u[i]
      if (ENG && !em(nm, REDES)) add("arm", "FALTA", c, "外部ネットワーク " nm " が存在しない", "docker network create " nm); else if (ENG) add("arm", "OK", c, "外部ネットワーク " nm " は存在する", "") } }
  if (BOK != "") add("arm", "OK", "projeto", "マウント元が存在するバインドマウント: " BOK, "")
  if (!ENG) add("arm", "INFO", "projeto", "既存のボリュームとネットワークは未確認 (デーモンを利用できない)", "")
  if (LIVRE > 0) add("arm", "INFO", "servidor", "Docker がイメージとボリュームを保存する場所の空き容量: " gib(LIVRE), "")

  # ================================================================ 7. 設定
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]
    if (UNSET[c] != "") add("conf", "ATENCAO", c, "compose で値も既定値もなしに使われている変数: " UNSET[c] " (空文字列になる。サービスが値を必要とすれば実行時に失敗する)", c "/.env で定義する (任意なら空で: NAME=) か、compose で ${NAME:-既定値} を使う")
    if (G[c, "-", "ENVFILE"] == "1") {
      add("conf", "INFO", c, ".env に変数 " G[c, "-", "ENVN"] " 個 (秘密らしい名前 " G[c, "-", "ENVSEG"] " 個)", "")
      if (G[c, "-", "GIT"] == "0") add("conf", G[c, "-", "ENVSEG"] + 0 > 0 ? "RISCO" : "ATENCAO", c, c "/.env が .gitignore に含まれていない" (G[c, "-", "GITMODO"] == "aprox" ? " (git リポジトリなし: .gitignore のパターンで確認)" : "") (G[c, "-", "ENVSEG"] + 0 > 0 ? ": 秘密情報がリポジトリに入るおそれがある" : ": ローカル設定がリポジトリに入るおそれがある"), ".gitignore に .env を追加し、値を空にした .env.example を用意する") }
    ns = split(SVL[c], S, " ")
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s; e = c "/" s
      if (BUILD[k] && DCOPYALL[k] && G[c, s, "CTXENV"] == "1" && G[c, s, "DOCKERIGNORE_ENV"] != "1") add("conf", "RISCO", e, "Dockerfile がディレクトリ全体をコピーし (COPY . .)、.dockerignore が .env を除外していない: 秘密情報がイメージに入る", ".dockerignore に .env と .env.* を追加し、秘密情報は実行時にのみ渡す (env_file/environment)")
      nb = split(BARGN[k], u, " "); x = ""; for (i = 1; i <= nb; i++) if (segredo(u[i])) x = vir(x, u[i])
      if (x != "") add("conf", "RISCO", e, "秘密情報をビルド引数で渡している (" x "): イメージの履歴に残る (docker history)", "BuildKit のシークレットを使う (RUN --mount=type=secret)")
      nd = split(DEPL[k], u, " ")
      for (i = 1; i <= nd; i++) { dp = u[i]; if (DEPC[k, dp, "condition"] != "service_healthy") continue; h = temhc(c, dp)
        if (h == 0) add("conf", "FALTA", e, "\"" dp "\" に condition: service_healthy で依存しているが、" dp " に healthcheck がない: up は失敗する (container " dp " has no healthcheck configured)", "サービス " dp " に healthcheck: を宣言する")
        else if (h < 0) add("conf", "ATENCAO", e, "\"" dp "\" に依存 (service_healthy): healthcheck は compose になく、イメージもローカルにないため確認できない", "")
        else HCOK = vir(HCOK, s "→" dp) }
      # コードで読まれているが定義されていない変数
      def = ENVN[k] " " DENVN[k] " " IMGENVN[IMGN[k]] " " IMGENVN[RAIZ[k]]; defb = BARGN[k] " " DTODAS[k] " " G[c, s, "BUILDENVKEYS"]
      fx = ""; ob = ""; fv = ""
      for (i = 1; i <= NX[k]; i++) { n1 = XN[k, i]
        if (n1 ~ /^(NODE_ENV|PATH|HOME|HOSTNAME|PWD|USER|TZ|LANG|MODE|BASE_URL|PROD|DEV|SSR)$/) continue
        if (XT[k, i] == "vite") { if (!em(n1, defb) && XD[k, i] == "0") fv = mais(fv, n1); continue }
        if (em(n1, def)) continue
        if (XD[k, i] == "2") ob = mais(ob, n1); else if (XD[k, i] == "0") fx = mais(fx, n1) }
      if (ob != "") add("conf", "FALTA", e, "コードが未定義の変数を必須としている: " ob " (os.environ[...] → KeyError)", "サービスの environment/env_file で定義する")
      if (fx != "") add("conf", "ATENCAO", e, "コードが既定値なしで読んでいる未定義の変数: " fx, "定義するか、任意であることを確認する")
      if (fv != "") add("conf", "ATENCAO", e, "コードが読むフロントエンドのビルド時変数がビルドで未定義: " fv " (JavaScript では undefined になる)", "ビルド引数 (Dockerfile の ARG/ENV) か、ビルドに含まれる .env で渡す")
      # 要求される Node のバージョン (engines) × ベースイメージ
      rg = J[k, "ENGINES_NODE"]; nb = split(BASES[k], u, " ")
      if (rg != "") for (i = 1; i <= nb; i++) if (u[i] ~ /^(docker\.io\/)?(library\/)?node:[0-9]+/) { mj = u[i]; sub(/^.*node:/, "", mj); mj = mj + 0
        if (!semver_ok(rg, mj)) add("conf", J[k, "NPMRC_STRICT"] == "1" ? "FALTA" : "ATENCAO", e, "package.json は Node \"" rg "\" を要求するが、ベースイメージは Node " mj, "engines.node をイメージ (node:" mj ") に合わせる" (J[k, "NPMRC_STRICT"] == "1" ? "。engine-strict=true なので npm ci は失敗する" : "。npm は警告するだけ (EBADENGINE)")) }
      im = tolower(IMGN[k] " " RAIZ[k])
      if (im ~ /(^|\/)(postgres|postgis|pgvector|timescaledb)[:@ ]/ && ENVV[k, "POSTGRES_PASSWORD"] == "" && ENVV[k, "POSTGRES_PASSWORD_FILE"] == "" && ENVV[k, "POSTGRES_HOST_AUTH_METHOD"] != "trust" && !dadosdb(c, k))
        add("conf", "FALTA", e, "POSTGRES_PASSWORD が空または未設定: PostgreSQL のイメージはパスワードなしで新しいデータベースを初期化しない", "コンポーネントの .env で POSTGRES_PASSWORD を定義する")
      if (im ~ /(^|\/)(mysql|mariadb)[:@ ]/ && ENVV[k, "MYSQL_ROOT_PASSWORD"] ENVV[k, "MARIADB_ROOT_PASSWORD"] ENVV[k, "MYSQL_ROOT_PASSWORD_FILE"] ENVV[k, "MARIADB_ROOT_PASSWORD_FILE"] == "" && ENVV[k, "MYSQL_ALLOW_EMPTY_PASSWORD"] ENVV[k, "MARIADB_ALLOW_EMPTY_ROOT_PASSWORD"] ENVV[k, "MYSQL_RANDOM_ROOT_PASSWORD"] ENVV[k, "MARIADB_RANDOM_ROOT_PASSWORD"] == "" && !dadosdb(c, k))
        add("conf", "FALTA", e, "MySQL/MariaDB の root パスワードが空または未設定: イメージは新しいデータベースを初期化しない", "コンポーネントの .env で MYSQL_ROOT_PASSWORD (または MARIADB_ROOT_PASSWORD) を定義する")
      cn = SA[k, "container_name"]; if (cn != "" && (cn in KN)) { split(KN[cn], u, "\t"); if (u[1] != PROJ[c]) add("conf", "FALTA", e, "container_name \"" cn "\" はすでに別のコンテナが使用中" (u[1] != "" ? " (プロジェクト " u[1] ")" : ""), "もう一方のコンテナを削除するか、container_name を変更する") } } }
  if (HCOK != "") add("conf", "OK", "projeto", "healthcheck 付きの依存関係: " HCOK, "")

  # ================================================================ 8. イメージ
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " ")
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s; e = c "/" s; im = IMGN[k]
      if (BUILD[k]) { cx = SA[k, "build_context"]; df = SA[k, "build_dockerfile"]; if (df == "") df = "Dockerfile"; if (df !~ /^\//) df = cx "/" df
        if (PK[cx] == "-") { add("img", "FALTA", e, "ビルドコンテキストが存在しない: " cx, ""); continue }
        if (PK[df] == "-") { add("img", "FALTA", e, "Dockerfile が存在しない: " df, ""); continue }
        if (DERR[k] != "") add("img", "FALTA", e, "Dockerfile: " DERR[k], "")
        x = ""; for (i = 0; i < STN[k]; i++) if (STU[k, i] != "" && STP[k, i] < 0) { nb = split(STU[k, i], u, " "); for (j = 1; j <= nb; j++) x = mais(x, u[j]) }
        if (x != "") add("img", "FALTA", e, "FROM が値のない変数 (" x ") を使っている: ベースイメージが未定義になりビルドは失敗する", "FROM の前の ARG に既定値を与える (ARG " x "=...) か、build.args で渡す") }
      if (!ENG) { SEMENG = 1; continue }
      if (IMGP[im] == "1") { add("img", "OK", e, im " あり (" sprintf("%.0f", IMGSZ[im] / 1048576) " MB, " narch(IMGA[im]) ")", ""); continue }
      if (BUILD[k]) { nb = split(BASES[k], u, " "); fb = ""; for (i = 1; i <= nb; i++) if (IMGP[u[i]] != "1") fb = vir(fb, u[i])
        add("img", "ATENCAO", e, im " はまだビルドされていない (docker compose build)" (fb != "" ? ": ベースイメージ " fb " をダウンロードする" : "") (DNET[k] != "" ? (fb != "" ? "。" : ": ") DNET[k] " のためにインターネットが必要" : ""), "インターネットのある環境でここでビルドするか、ビルド済みイメージをオフラインパッケージで持ち込む")
        for (i = 1; i <= nb; i++) if (IMGP[u[i]] != "1") REG[u[i]] = 1 }
      else { add("img", "ATENCAO", e, im " はこのマシンにない: docker compose pull (インターネット) かオフラインパッケージが必要", ""); REG[im] = 1 }
      tg = im; sub(/^.*\//, "", tg); if (tg !~ /:/ || tg ~ /:latest$/) add("img", "ATENCAO", e, im " はバージョン固定なし (latest): pull のたびに別物が来うる", "タグ (例: :1.2.3) かダイジェストで固定する") } }
  if (SEMENG) add("img", "INFO", "projeto", "イメージの有無とアーキテクチャは未確認 (デーモンを利用できない)", "")
  for (im in REG) { r = im; if (r ~ /^[^\/]*[.:][^\/]*\//) { sub(/\/.*$/, "", r) } else r = "registry-1.docker.io"; RGS[r] = 1 }
  for (r in RGS) print "Q", "HOST", r, "443"

  # ================================================================ 9. GPU
  nv = F["NV_GPU"] == "1"; drv = F["NV_DRIVER"]; cmax = F["NV_CUDA_MAX"]; ccm = F["NV_CC_MIN"]
  maxmem = 0; n = split(F["NV_LISTA"], u, ";"); for (i = 1; i <= n; i++) { split(u[i], w, "|"); if (w[3] + 0 > maxmem) maxmem = w[3] + 0 }
  wsl = (F["NV_WSL"] == "1" && DESK)
  for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " ")
    for (si = 1; si <= ns; si++) { s = S[si]; k = c SUBSEP s; e = c "/" s
      via = ""; qtd = 0; ids = ""; cdi = 0; amdd = 0; dri = 0
      ng = split(GRQ[k], u, " ")
      for (i = 1; i <= ng; i++) { g = u[i]; cap = GQ[k, g, "capabilities"]; dv = tolower(GQ[k, g, "driver"])
        if (substr(g, 1, 1) == "d" && cap !~ /gpu/) continue
        if (dv == "cdi") { cdi = 1; via = vir(via, "CDI " GQ[k, g, "device_ids"]); continue }
        if (dv != "" && dv != "nvidia") continue
        via = vir(via, substr(g, 1, 1) == "d" ? "deploy.resources.reservations.devices" : "gpus:")
        q = GQ[k, g, "count"]; if (GQ[k, g, "device_ids"] != "") { ids = vir(ids, GQ[k, g, "device_ids"]); q = split(GQ[k, g, "device_ids"], w, ", ") }
        if (q == "" && GQ[k, g, "device_ids"] == "") q = -1
        if (q + 0 < 0) qtd = -1; else if (qtd >= 0) qtd += q }
      if (SA[k, "runtime"] == "nvidia") via = vir(via, "runtime: nvidia")
      for (i = 0; i < NDEV[k]; i++) { sr = DEVF[k, i, "source"]; if (sr ~ /^\/dev\/nvidia/) via = mais(via, "devices /dev/nvidia*"); if (sr == "/dev/kfd") amdd = 1; if (sr ~ /^\/dev\/dri/) dri = 1 }
      req = envimg(k, "NVIDIA_REQUIRE_CUDA"); fonte = EVF; cv = envimg(k, "CUDA_VERSION"); if (fonte == "") fonte = EVF; dis = envimg(k, "NVIDIA_DISABLE_REQUIRE")
      bt = RAIZ[k] " " BASES[k] " " IMGN[k]; tagc = ""
      if (match(bt, /nvidia\/cuda:[0-9]+\.[0-9]+/)) { tagc = substr(bt, RSTART + 12, RLENGTH - 12) } else if (match(bt, /cuda[0-9]+\.[0-9]+/)) tagc = substr(bt, RSTART + 4, RLENGTH - 4)
      exige = ""; if (match(req, /cuda>=[0-9.]+/)) exige = mm(substr(req, RSTART + 6, RLENGTH - 6)); if (exige == "") exige = mm(cv); if (exige == "") exige = mm(tagc)
      cudaimg = (exige != "" || tolower(bt) ~ /nvcr\.io\/nvidia|vllm|tritonserver|text-generation-inference|tensorrt/)
      if (via == "" && !amdd && !dri) {
        if (cudaimg) add("gpu", "ATENCAO", e, "CUDA" (exige != "" ? " " exige : "") " のイメージだが、サービスが GPU を要求していない: GPU なしで動く (低速) か失敗する", "GPU を要求する: deploy.resources.reservations.devices: [{driver: nvidia, count: 1, capabilities: [gpu]}]")
        continue }
      if (amdd || (dri && via == "")) { GPUS++
        if (amdd && !(F["AMD_KFD"] == "1" && F["DRI"] == "1")) add("gpu", "FALTA", e, "AMD GPU (/dev/kfd と /dev/dri) を要求するが、このサーバーでは ROCm ドライバーがロードされていない", "ROCm (amdgpu-install) をインストールして再起動する")
        else if (!amdd && F["DRI"] != "1") add("gpu", "FALTA", e, "/dev/dri (動画処理/OpenVINO 用の Intel/AMD GPU) を要求するが、デバイスが存在しない", "")
        else add("gpu", "OK", e, (amdd ? "AMD (ROCm)" : "/dev/dri") " の GPU デバイスあり", "")
        if (via == "") continue }
      GPUS++; NVS = vir(NVS, s)
      add("gpu", "INFO", e, "NVIDIA GPU を要求 (経由: " via ")" (qtd < 0 ? " (すべて)" : qtd > 0 ? " (" qtd ")" : "") (exige != "" ? " · イメージは CUDA " exige " を要求" (fonte != "" ? " [" fonte "]" : "") : ""), "")
      if (F["SO"] == "Darwin") { add("gpu", "FALTA", e, "macOS: コンテナは GPU にアクセスできない (NVIDIA も Metal も)", "モデルのサービスを Mac 上でネイティブに動かすか、NVIDIA 搭載の Linux サーバーを使う"); continue }
      if (DESK && !wsl) { add("gpu", "FALTA", e, "Linux 版 Docker Desktop はコンテナに GPU を公開しない", "Docker Engine + NVIDIA Container Toolkit を使う"); continue }
      if (!nv) { add("gpu", "FALTA", e, "このサーバーに NVIDIA GPU はない", "NVIDIA GPU 搭載のマシンでサービスを動かすか、CPU 版のサービスに切り替える"); continue }
      if (F["NV_DRIVER_OK"] != "1") { x = "NVIDIA ドライバーをインストール/修復して再起動する"
        if (F["NOUVEAU"] == "1") x = "nouveau ドライバーがロードされている (CUDA には NVIDIA ドライバーが必要): " x
        if (F["SECUREBOOT"] == "1") x = x " (Secure Boot が有効: モジュールは署名済みか MOK で登録済みである必要がある)"
        add("gpu", "FALTA", e, "NVIDIA GPU はあるが、ドライバーが応答しない" (F["NV_ERRO"] != "" ? " (" F["NV_ERRO"] ")" : ""), x); continue }
      GOK[k] = 1
      if (qtd > 0 && qtd > F["NV_QTD"] + 0) add("gpu", "FALTA", e, "GPU を " qtd " 個要求しているが、サーバーには " F["NV_QTD"] " 個 (could not select device driver / insufficient GPUs)", "compose の count を減らす")
      if (ids != "") { n = split(ids, w, ", "); for (i = 1; i <= n; i++) if (w[i] ~ /^[0-9]+$/ && w[i] + 0 >= F["NV_QTD"] + 0) add("gpu", "FALTA", e, "device_ids が存在しない GPU " w[i] " を要求 (あるのは " F["NV_QTD"] " 個: 0-" F["NV_QTD"] - 1 ")", "") }
      if (!wsl) {
        if (F["NV_TOOLKIT"] != "1") add("gpu", "FALTA", e, "NVIDIA Container Toolkit がない: Docker はコンテナに GPU を渡さない (could not select device driver \"nvidia\")", "インストールする: https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html")
        else {
          if (via ~ /deploy|gpus:/ && F["NV_HOOK"] != "1" && F["NV_RUNTIME"] != "1" && F["NV_CDI"] == "") add("gpu", "FALTA", e, "Toolkit はインストール済みだが、Docker にフック、ランタイム、CDI のいずれも設定されていない", "sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker")
          if (via ~ /runtime: nvidia/ && F["NV_RUNTIME"] != "1") add("gpu", "FALTA", e, "runtime: nvidia だが、このランタイムは Docker に未登録 (unknown or invalid runtime name: nvidia)", "sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker  (または deploy.resources.reservations.devices に切り替える)")
          if (cdi && F["NV_CDI"] == "") add("gpu", "FALTA", e, "CDI の device_ids だが、NVIDIA の CDI 仕様がない", "sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml")
          if (via ~ /devices \/dev\/nvidia/) add("gpu", "ATENCAO", e, "GPU を devices: /dev/nvidia* で渡している — Toolkit なしではドライバーのライブラリがコンテナに入らない", "deploy.resources.reservations.devices を推奨")
          if (ROOTL && F["NV_NO_CGROUPS"] != "1") add("gpu", "FALTA", e, "rootless Docker + GPU には Toolkit で no-cgroups = true が必要", "sudo nvidia-ctk config --set nvidia-container-cli.no-cgroups --in-place") } }
      if (ARQDIF[k] != "") add("gpu", "FALTA", e, "イメージは " ARQDIF[k] "、サーバーは " EARCH ": CUDA はエミュレーション下では動かない", EARCH " 用のイメージを使う")
      if (dis ~ /^(1|true)$/) add("gpu", "ATENCAO", e, "NVIDIA_DISABLE_REQUIRE が有効: CUDA バージョンのチェックが無効化されている (失敗は実行時にしか現れない)", "")
      else if (req != "" && cmax != "") { r = reqeval(req, cmax, drv, ccm)
        if (r == "ok") add("gpu", "OK", e, "CUDA: イメージは " exige " を要求、ドライバー " drv " は " cmax " まで対応", "")
        else if (r == "marca") add("gpu", "ATENCAO", e, "CUDA: イメージは " exige " を要求するが、ドライバー " drv " は " cmax " までしか対応しない。イメージの規則には GPU のブランドとドライバーの系列による例外がある — 起動するかもしれないし、失敗するかもしれない", "--testes で確認する。確実なのはドライバー ≥ " (exige in DRVMIN ? DRVMIN[exige] : "NVIDIA の表で CUDA " exige " に対応するもの"))
        else add("gpu", "FALTA", e, "CUDA: イメージは " exige " を要求、ドライバー " drv " は " cmax " までしか対応しない: コンテナは起動しない (unsatisfied condition: cuda>=" exige ")", "NVIDIA ドライバーを ≥ " (exige in DRVMIN ? DRVMIN[exige] : "CUDA " exige " が要求するもの") " に更新するか、CUDA ≤ " cmax " のイメージを使う") }
      else if (exige != "" && cmax != "") { split(exige, w, "."); M = w[1]
        if (vcmp(cmax, exige) >= 0) add("gpu", "OK", e, "CUDA: イメージ " exige " ≤ ドライバーの上限 " cmax, "")
        else if ((M in PISO) && vcmp(drv, PISO[M]) >= 0 && vcmp(cmax, M ".0") >= 0) add("gpu", "ATENCAO", e, "CUDA: イメージ " exige " > ドライバーの上限 " cmax "。CUDA " M ".x のマイナーバージョン互換性 (ドライバー ≥ " PISO[M] ") により動作するが、新しいドライバーを要する機能 (例: PTX の JIT コンパイル) は除く", "確実なのはドライバー ≥ " (exige in DRVMIN ? DRVMIN[exige] : "NVIDIA の表に載っているもの"))
        else add("gpu", "FALTA", e, "CUDA: イメージ " exige "、ドライバー " drv " は " cmax " まで対応: 非互換", "NVIDIA ドライバーを更新する" (exige in DRVMIN ? " (≥ " DRVMIN[exige] ")" : "")) }
      else if (cmax != "") add("gpu", "INFO", e, "イメージの CUDA バージョンは不明 (イメージがローカルになく、Dockerfile にも CUDA の記述がない)。ドライバーは " cmax " まで対応", "")
      if (exige != "" && ccm != "") { split(exige, w, "."); M = w[1]
        if ((M in CCMIN) && vcmp(ccm, CCMIN[M]) < 0) add("gpu", "FALTA", e, "GPU (compute capability " ccm ") は CUDA " M " で非対応 (最低 " CCMIN[M] ")", "この GPU に対応する古い CUDA のイメージを使うか、別の GPU を使う") }
      if (DEPS[k] ~ /(^| )torch( |$)/ && SA[k, "shm_size"] == "" && SA[k, "ipc"] != "host") add("gpu", "ATENCAO", e, "PyTorch が Docker 既定の /dev/shm (64 MB) で動く: ワーカー付き DataLoader や NCCL は失敗しがち", "サービスに shm_size: \"2gb\" (以上) を指定する")
      if (MID[k] != "") { b = modelo(MID[k])
        if (b > 0) { tv = gib(b); VR[k] = b
          if (maxmem > 0 && b > maxmem * 1048576) add("gpu", "ATENCAO", e, "モデル " MID[k] ": 重みだけで ~" tv " (見積もり: " MP "B パラメータ × " MBP " バイト/パラメータ)、最大の GPU (" sprintf("%.1f", maxmem / 1024) " GiB) を超える", "量子化版 (AWQ/GPTQ 4 ビット)、複数 GPU、または CPU へのオフロード (大幅に低速) を使う")
          else if (maxmem > 0 && b > maxmem * 1048576 * 0.85) add("gpu", "ATENCAO", e, "モデル " MID[k] ": 重み ~" tv " / GPU " sprintf("%.1f", maxmem / 1024) " GiB (見積もり): KV キャッシュと活性化に回る余裕が少ない", "コンテキストを短く、バッチを小さくするか、量子化する")
          else if (maxmem > 0) add("gpu", "OK", e, "モデル " MID[k] ": 重み ~" tv " (見積もり) は " sprintf("%.1f", maxmem / 1024) " GiB の GPU に収まる。KV キャッシュと活性化は別途", "")
          } } } }
  if (GPUS == 0) add("gpu", "INFO", "projeto", "GPU を要求するサービスはない", "")
  else if (nv && F["NV_DRIVER_OK"] == "1") { x = ""; n = split(F["NV_LISTA"], u, ";")
    for (i = 1; i <= n; i++) { split(u[i], w, "|"); x = vir(x, "GPU " w[1] ": " w[2] (w[3] != "" ? " (" sprintf("%.1f", w[3] / 1024) " GiB" (w[4] != "" ? ", cc " w[4] : "") ")" : "")) }
    add("gpu", "INFO", "servidor", x " · ドライバー " drv " · CUDA " cmax " まで", "") }
  if (NVS != "") for (ci = 1; ci <= NC; ci++) { c = COMP[ci]; ns = split(SVL[c], S, " "); for (si = 1; si <= ns; si++) { k = c SUBSEP S[si]
    if (GOK[k] && IMGP[IMGN[k]] == "1") print "Q", "GPU", c, S[si], IMGN[k] } }
}
# engines.node の範囲 (semver のサブセット: >= > <= < = ^ ~ x || と "A - B") × Node MJ.x
function semver_ok(rg, mj,   alt, na, i, ok, t, nt, j, c, op, v, cand, x) {
  gsub(/ - /, " HIFEN ", rg); na = split(rg, alt, /\|\|/)
  for (x = 0; x <= 40; x += 2) { cand = mj "." x ".0"
    for (i = 1; i <= na; i++) { nt = split(alt[i], t, " "); ok = 1
      for (j = 1; j <= nt; j++) { c = t[j]; if (c == "" || c == "*" || c == "x") continue
        if (c == "HIFEN") { if (vcmp(cand, t[j - 1]) < 0 || vcmp(cand, t[j + 1]) > 0) ok = 0; j++; continue }
        if (t[j + 1] == "HIFEN") continue
        op = c; sub(/[0-9xX*].*$/, "", op); v = substr(c, length(op) + 1); gsub(/\.[xX*]/, "", v); sub(/^v/, "", v)
        if (op == "^" || op == "~" || op == "" || op == "=") {
          if (op == "~" && v ~ /\./) { if (!(vcmp(cand, v) >= 0 && semver_mesmo(cand, v, 2))) ok = 0 }
          else if ((op == "" || op == "=") && v ~ /\./) { if (!semver_mesmo(cand, v, split(v, w, "."))) ok = 0 }
          else if (!(vcmp(cand, v) >= 0 && semver_mesmo(cand, v, 1))) ok = 0 }
        else if (op == ">=" && vcmp(cand, v) < 0) ok = 0
        else if (op == ">" && vcmp(cand, v) <= 0) ok = 0
        else if (op == "<=" && vcmp(cand, v) > 0) ok = 0
        else if (op == "<" && vcmp(cand, v) >= 0) ok = 0 }
      if (ok) return 1 } }
  return 0 }
function semver_mesmo(a, b, n,   x, y, i) { split(a, x, "."); split(b, y, "."); for (i = 1; i <= n; i++) if (x[i] + 0 != y[i] + 0) return 0; return 1 }
function destino(c, s, rot, h, p, quem,   cl, e, k, al) { e = c "/" s; k = c SUBSEP s; cl = classe(c, s, h)
  if (cl == "local") {
    if (SA[k, "network_mode"] == "host") return
    al = ""; for (i2 in SV) { split(i2, q2, SUBSEP); if (q2[1] == c && q2[2] != s && em(p, portas_int(c, q2[2]))) al = q2[2] }
    add("rede", "FALTA", e, quem " は " h ":" p " を指すが、コンテナ内の localhost はそのコンテナ「自身」" (al != "" ? " (ポート " p " を受け付けるのはサービス " al ")" : ": ポート " p " を受け付けるサービスはプロジェクトにない"), al != "" ? h ":" p " の代わりに " al ":" p " を使う" : "compose のサービス名を使うか、ホスト上で動くものには host.docker.internal を使う") }
  else if (cl == "hostdocker") {
    if (!DESK && XH[k] !~ /host\.docker\.internal[=:]host-gateway/) add("rede", "FALTA", e, quem " は host.docker.internal を使うが、Linux の Docker Engine では extra_hosts なしには存在しない", "サービスに: extra_hosts: [\"host.docker.internal:host-gateway\"]") }
  else if (cl == "svc") {
    if (!juntos(c, s, CC, CS)) add("rede", "FALTA", e, quem " は " CS " を指すが、両者は共通のネットワークを持たない", "両方を同じネットワーク (networks:) に入れる")
    else { al = portas_int(CC, CS); gsub(/^ +| +$/, "", al)
      if (p != "" && al != "" && !em(p, al)) add("rede", "ATENCAO", e, quem " は " CS ":" p " を使うが、" CS " が宣言しているポートは " al, "ポートを確認する")
      else ROK[e] = mais(ROK[e], CS (p != "" ? ":" p : "")) } }
  else if (cl == "outro") {
    if (juntos(c, s, CC, CS)) ROK[e] = mais(ROK[e], CS (p != "" ? ":" p : ""))
    else add("rede", "FALTA", e, quem " は \"" h "\" (「別の」compose プロジェクト " PROJ[CC] " (" CC ") のサービス) を指す。共通のネットワークがないため名前を解決できない" (rot == "nginx" ? "。nginx は起動すらしない (host not found in upstream)" : ""), "共有ネットワークを作成し (docker network create app-rede)、両方の compose で external: true として宣言して " s " と " CS " を接続する。または 2 つの compose を統合する") }
  else if (cl == "ext") EXT[h ":" (p != "" ? p : 443)] = 1
  else if (cl == "desconhecido") add("rede", "FALTA", e, quem " は \"" h "\" を指すが、どのコンポーネントのサービスでも、既知の解決可能なアドレスでもない", "ホスト名を修正する")
  else if (cl == "ip") add("rede", "INFO", e, quem " は固定 IP " h " を指す: このサーバーから到達可能か確認する", "") }'

# ディスク/エンジンで確認が必要なもの: IMG 名前 | DF コンポーネント サービス コンテキスト dockerfile [target] | PATH パス
# shellcheck disable=SC2016
AWK_NECESSIDADES='
BEGIN { FS = OFS = "\t" }
$1 == "C" { c = $2; p = $3; v = $5; n = split(p, a, "/")
  if (p == "name") proj[c] = v
  if (a[1] == "services" && n >= 3) { k = c SUBSEP a[2]; sv[k] = 1
    if (n == 3 && a[3] == "image") img[k] = v
    if (n == 4 && a[3] == "build") { b[k] = 1; if (a[4] == "context") ctx[k] = v; if (a[4] == "dockerfile") dfn[k] = v; if (a[4] == "target") tg[k] = v }
    if (n == 5 && a[3] == "volumes" && a[5] == "source") src[k, a[4]] = v
    if (n == 5 && a[3] == "volumes" && a[5] == "type") typ[k, a[4]] = v
    if (n == 5 && a[3] == "devices" && a[5] == "source") print "PATH", v }
  if ((a[1] == "secrets" || a[1] == "configs") && n == 3 && a[3] == "file") print "PATH", v }
END { for (k in sv) { split(k, q, SUBSEP)
    if (img[k] != "") print "IMG", img[k]; else if (b[k]) print "IMG", proj[q[1]] "-" q[2]
    if (b[k] && ctx[k] != "") print "DF", q[1], q[2], ctx[k], (dfn[k] != "" ? dfn[k] : "Dockerfile"), tg[k] }
  for (k in src) if (typ[k] == "bind") print "PATH", src[k] }'

# ----------------------------------------------------------------------------- 収集
fato() { awk -F'\t' -v k="$1" '$1 == "F" && $2 == k { v = $3 } END { print v }' "$DB"; }
g_reg() { printf 'G\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$DB"; }

# 1) マシンのファクト: varredura.sh (Docker、GPU、ポート、ボリューム、ネットワーク)
if [ -z "$VFATOS" ]; then
  [ -f "$DIR/varredura.sh" ] || uso_erro "varredura.sh が $DIR にない。そこへコピーするか、--varredura-fatos FILE を使う"
  progresso "varredura.sh (Docker、GPU、ポート)"
  sh "$DIR/varredura.sh" --sem-cor --fatos "$T/fatos.env" > "$T/varredura.log" 2>&1
  if [ ! -s "$T/fatos.env" ]; then
    progresso_fim; tail -n 5 "$T/varredura.log" >&2
    echo "requisitos.sh: varredura.sh がファクトを生成しなかった (--fatos 対応の 1.1 以降か?)" >&2; exit 2
  fi
  VFATOS=$T/fatos.env; FONTE_V="varredura.sh (今回実行)"
else
  FONTE_V=$VFATOS
fi
grep -q '^FATOS_ESQUEMA=varredura-fatos/1$' "$VFATOS" || uso_erro "$VFATOS は varredura.sh のファクトファイルではない"
grep -q '^FATOS_FIM=1$' "$VFATOS" || uso_erro "$VFATOS は不完全 (収集が中断された)"
awk '/^[A-Z0-9_]+=/ { i = index($0, "="); print "F\t" substr($0, 1, i - 1) "\t" substr($0, i + 1) }' "$VFATOS" >> "$DB"

# 2) 識別情報/隔離/ポートのプロセス: terreno.sh (任意)
FONTE_T="未使用 (terreno.sh なし)"
if [ -z "$TJSON" ] && [ -f "$DIR/terreno.sh" ]; then
  progresso "terreno.sh (識別情報、隔離、ポートのプロセス)"
  if [ "$SEMSUDO" = 1 ]; then sh "$DIR/terreno.sh" -f json --no-sudo > "$T/terreno.json" 2>/dev/null
  else sh "$DIR/terreno.sh" -f json > "$T/terreno.json" 2>/dev/null; fi
  if [ -s "$T/terreno.json" ]; then TJSON=$T/terreno.json; FONTE_T="terreno.sh (今回実行)"; fi
elif [ -n "$TJSON" ]; then
  FONTE_T=$TJSON
fi
if [ -n "$TJSON" ]; then
  if awk "$AWK_JSON" "$TJSON" > "$T/terreno.tsv" 2>/dev/null &&
     awk -F'\t' '$1 == "meta/esquema" && $3 == "terreno/1" { f = 1 } END { exit !f }' "$T/terreno.tsv"; then
    rotular T < "$T/terreno.tsv" >> "$DB"
  else
    FONTE_T="$FONTE_T — JSON が不正か別のスキーマ: 無視"
  fi
fi

# 3) コンポーネント: 展開済みの compose (docker compose config)、.env、.gitignore
COMPOSE_OK=0
if tem docker && docker compose version >/dev/null 2>&1; then COMPOSE_OK=1; fi
for c in $COMPONENTES; do
  d=$PROJETO/$c
  printf 'M\t%s\t%s\n' "$c" "$d" >> "$DB"
  if [ ! -d "$d" ]; then printf 'E\t%s\t%s\n' "$c" "ディレクトリ $d が存在しない" >> "$DB"; continue; fi
  cf=""
  for f in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do if [ -f "$d/$f" ]; then cf=$f; break; fi; done
  if [ -z "$cf" ]; then
    printf 'E\t%s\t%s\n' "$c" "$d に compose.yaml/docker-compose.yml がない" >> "$DB"
  elif [ "$COMPOSE_OK" = 0 ]; then
    printf 'E\t%s\t%s\n' "$c" "このマシンには $cf を解釈する Docker Compose がない" >> "$DB"
  else
    progresso "$c/$cf を読み込み中"
    # "docker compose up" と同じ解釈: ディレクトリの .env、override、変数展開
    if (cd "$d" && docker compose config --format json) > "$T/$c.json" 2> "$T/$c.err" && awk "$AWK_JSON" "$T/$c.json" > "$T/$c.tsv"; then
      rotular "C\\t$c" < "$T/$c.tsv" >> "$DB"
    else
      printf 'E\t%s\t%s\n' "$c" "$(grep -v -e 'level=warning' -e '^WARN' "$T/$c.err" | sed 's/^time="[^"]*" level=[a-z]* msg=//' | awk 'NF { print; exit }' | cut -c1-220)" >> "$DB"
    fi
    sed -n 's/.*The \\\{0,1\}"\([A-Za-z_][A-Za-z0-9_]*\)\\\{0,1\}" variable is not set.*/\1/p' "$T/$c.err" | sort -u |
      while IFS= read -r v; do printf 'W\t%s\t%s\n' "$c" "$v"; done >> "$DB"
  fi
  if [ -f "$d/.env" ]; then
    awk -v c="$c" 'BEGIN { OFS = "\t" }
      /^[ \t]*(export[ \t]+)?[A-Za-z_][A-Za-z0-9_]*[ \t]*=/ { k = $0; sub(/^[ \t]*(export[ \t]+)?/, "", k); sub(/[ \t]*=.*$/, "", k); n++
        if (toupper(k) ~ /(PASS|PWD|SECRET|TOKEN|KEY|CREDENTIAL|PRIVATE|DSN|AUTH|COOKIE|SALT|CERT)/) s++ }
      END { print "G", c, "-", "ENVFILE", 1; print "G", c, "-", "ENVN", n + 0; print "G", c, "-", "ENVSEG", s + 0 }' "$d/.env" >> "$DB"
    if tem git && git -C "$d" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      if git -C "$d" check-ignore -q .env; then gi=1; else gi=0; fi
      g_reg "$c" - GIT "$gi"; g_reg "$c" - GITMODO git
    else
      gi=0
      for gf in "$PROJETO/.gitignore" "$d/.gitignore"; do
        [ -f "$gf" ] || continue
        if [ "$gf" = "$d/.gitignore" ]; then cand=.env; else cand=$c/.env; fi
        [ "$(awk -v MODO=git -v CAND="$cand" -v BASENOME=.env "$AWK_IGNORA" "$gf")" = 1 ] && gi=1
      done
      g_reg "$c" - GIT "$gi"; g_reg "$c" - GITMODO aprox
    fi
  fi
done

# 4) 確認対象: パス、Dockerfile、イメージ
awk "$AWK_NECESSIDADES" "$DB" > "$T/nec"
awk -F'\t' '$1 == "PATH" { print $2 }' "$T/nec" | sort -u | while IFS= read -r p; do
  printf 'P\t%s\t%s\n' "$p" "$(tipo_caminho "$p")"
done >> "$DB"

# 5) Dockerfile: ステージ、ベース、ENV/ARG、EXPOSE、HEALTHCHECK、ビルドがダウンロードするもの、イメージに入るもの
awk -F'\t' '$1 == "DF"' "$T/nec" | while IFS="$TAB" read -r _ c s ctx dfn tgt; do
  case $dfn in /*) df=$dfn ;; *) df=$ctx/$dfn ;; esac
  printf 'P\t%s\t%s\nP\t%s\t%s\n' "$ctx" "$(tipo_caminho "$ctx")" "$df" "$(tipo_caminho "$df")" >> "$DB"
  [ -f "$df" ] || continue
  progresso "$c/$s の Dockerfile"
  awk -F'\t' -v c="$c" -v pre="services/$s/build/args/" '$1 == "C" && $2 == c && index($3, pre) == 1 { print substr($3, length(pre) + 1) "\t" $5 }' "$DB" > "$T/args"
  awk -v TARGET="${tgt:-}" -v ARGS="$T/args" "$AWK_DF" "$df" > "$T/df.out"
  rotular "D\\t$c\\t$s" < "$T/df.out" >> "$DB"
  langs=$(awk -F'\t' '$1 == "NET" && $3 ~ /npm/ { j = 1 } $1 == "NET" && $3 ~ /pip/ { p = 1 }
    $1 == "STAGE" && $4 ~ /(^|\/)node:/ { j = 1 } $1 == "STAGE" && $4 ~ /(^|\/)python:/ { p = 1 }
    END { printf "%s%s", (j ? "js " : ""), (p ? "py" : "") }' "$T/df.out")
  # イメージに入るファイル: --from なしの COPY/ADD のコピー元
  : > "$T/arqs"
  awk -F'\t' '$1 == "COPYSRC" { print $3 }' "$T/df.out" | sort -u | while IFS= read -r r; do
    case $r in http://*|https://*|*'$'*) continue ;; esac
    r=${r#./}; case $r in .|'*') r="" ;; esac
    case $r in
      *[*?]*) dd=$ctx/$(dirname "$r"); [ "$(dirname "$r")" = . ] && dd=$ctx
              find "$dd" -maxdepth 1 -type f -name "$(basename "$r")" -print 2>/dev/null ;;
      *) a=$ctx${r:+/$r}
         [ -e "$a" ] && find "$a" \( -name node_modules -o -name .git -o -name dist -o -name build -o -name .next -o -name coverage \
           -o -name __pycache__ -o -name .venv -o -name venv \) -prune -o -type f -size -2048 -print 2>/dev/null ;;
    esac
  done | sort -u > "$T/arqs"
  if [ -n "$langs" ]; then
    grep -E '\.(js|mjs|cjs|jsx|ts|tsx|vue|svelte|py)$' "$T/arqs" > "$T/codigo"
    if [ -s "$T/codigo" ]; then
      awk -v LISTA="$T/codigo" -v LANGS="$langs" -v BASE="$ctx" "$AWK_CODIGO" < /dev/null | sort -u | rotular "X\\t$c\\t$s" >> "$DB"
    fi
  fi
  grep -E '(\.conf|\.conf\.template|/nginx\.conf\.template)$' "$T/arqs" > "$T/ngx"
  if [ -s "$T/ngx" ] && grep -q "$(printf 'STAGE\t')" "$T/df.out" && awk -F'\t' '$1 == "STAGE" && $4 ~ /nginx/ { f = 1 } END { exit !f }' "$T/df.out"; then
    awk -v LISTA="$T/ngx" "$AWK_NGINX" < /dev/null | sort -u | rotular "N\\t$c\\t$s" >> "$DB"
  fi
  case $langs in *js*)
    if [ -f "$ctx/package.json" ]; then
      awk "$AWK_JSON" "$ctx/package.json" 2>/dev/null | awk -F'\t' -v c="$c" -v s="$s" 'BEGIN { OFS = "\t" }
        $1 == "engines/node" { print "J", c, s, "ENGINES_NODE", $3 }
        $1 ~ /^(dependencies|devDependencies|optionalDependencies)\// { n = $1; sub(/^[^\/]*\//, "", n); gsub(/%2F/, "/", n); gsub(/%25/, "%", n); print "J", c, s, "DEP", n }' >> "$DB"
      if grep -Eqs '^[[:space:]]*engine-strict[[:space:]]*=[[:space:]]*true' "$ctx/.npmrc"; then g_reg "$c" "$s" NPMRC_STRICT 1; fi
    fi ;;
  esac
  case $langs in *py*)
    grep -E '/requirements[^/]*\.txt$' "$T/arqs" | while IFS= read -r rf; do
      awk -v c="$c" -v s="$s" 'BEGIN { OFS = "\t" } { sub(/#.*/, ""); sub(/\r$/, ""); gsub(/^[ \t]+|[ \t]+$/, "") }
        $0 == "" || /^-/ { next }
        { n = $0; sub(/[ \t;\[<>=!~@].*$/, "", n); v = substr($0, length(n) + 1); gsub(/[ \t]/, "", v); n = tolower(n); gsub(/_/, "-", n); print "J", c, s, "PYDEP", n, v }' "$rf"
    done >> "$DB" ;;
  esac
  # ビルドコンテキスト内の .env × .dockerignore (BuildKit は <Dockerfile>.dockerignore を優先する)
  di=""; [ -f "$df.dockerignore" ] && di=$df.dockerignore; [ -z "$di" ] && [ -f "$ctx/.dockerignore" ] && di=$ctx/.dockerignore
  ign=0; [ -n "$di" ] && ign=$(awk -v MODO=docker -v CAND=.env -v BASENOME=.env "$AWK_IGNORA" "$di")
  ce=0; [ -f "$ctx/.env" ] && ce=1
  g_reg "$c" "$s" DOCKERIGNORE_ENV "$ign"; g_reg "$c" "$s" CTXENV "$ce"
  # Vite/CRA/Next がビルド時に読む .env* (コンテキストに入る場合。公開変数のみ: VITE_ など)
  : > "$T/benv"
  for b in .env .env.local .env.production .env.production.local; do
    [ -f "$ctx/$b" ] || continue
    [ -n "$di" ] && [ "$(awk -v MODO=docker -v CAND="$b" -v BASENOME="$b" "$AWK_IGNORA" "$di")" = 1 ] && continue
    cat "$ctx/$b" >> "$T/benv"
  done
  awk -v c="$c" -v s="$s" 'BEGIN { OFS = "\t" } /^[ \t]*(VITE_|REACT_APP_|NEXT_PUBLIC_|VUE_APP_)[A-Za-z0-9_]*[ \t]*=/ {
      k = $0; sub(/^[ \t]*/, "", k); sub(/[ \t]*=.*$/, "", k); v = $0; sub(/^[^=]*=[ \t]*/, "", v); gsub(/^["]|["][ \t]*$/, "", v)
      print "G", c, s, "BUILDENV_" k, v; ks = ks " " k }
    END { print "G", c, s, "BUILDENVKEYS", ks }' "$T/benv" >> "$DB"
done

# 6) イメージ (プロジェクトとベース) と既存のコンテナ — デーモンにアクセスできる場合のみ
if [ "$(fato ENGINE)" = 1 ]; then
  progresso "ローカルイメージを確認中"
  { awk -F'\t' '$1 == "IMG" { print $2 }' "$T/nec"
    awk -F'\t' '$1 == "D" && $4 == "STAGE" && $9 == -1 && $7 != "" && $7 != "scratch" && $10 == "" { print $7 }' "$DB"
  } | sort -u > "$T/imgs"
  while IFS= read -r im; do
    if inf=$(docker image inspect --format '{{.Architecture}}|{{.Os}}|{{.Variant}}|{{if .Config.Healthcheck}}{{if .Config.Healthcheck.Test}}{{index .Config.Healthcheck.Test 0}}{{end}}{{end}}|{{.Size}}' "$im" 2>/dev/null); then
      IFS='|' read -r ar os va hc sz <<EOF
$inf
EOF
      printf 'I\t%s\t1\t%s\t%s\t%s\t%s\t%s\n' "$im" "$ar" "$os" "$va" "$hc" "$sz"
      docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$im" 2>/dev/null | awk -v im="$im" 'BEGIN { OFS = "\t" }
        index($0, "=") > 1 { k = substr($0, 1, index($0, "=") - 1); v = substr($0, index($0, "=") + 1); print "IN", im, k
          if (k ~ /^(CUDA_VERSION|NVIDIA_REQUIRE_CUDA|NVIDIA_DISABLE_REQUIRE|NVIDIA_VISIBLE_DEVICES|NVIDIA_DRIVER_CAPABILITIES)$/) print "IE", im, k, v }'
      # shellcheck disable=SC2016  # Go テンプレート
      docker image inspect --format '{{range $p, $v := .Config.ExposedPorts}}{{println $p}}{{end}}' "$im" 2>/dev/null | awk -v im="$im" 'NF { print "IX\t" im "\t" $1 }'
    else
      printf 'I\t%s\t0\n' "$im"
    fi
  done < "$T/imgs" >> "$DB"
  docker ps -a --format '{{.Names}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}' 2>/dev/null |
    awk -F'|' 'NF { print "K\t" $1 "\t" $2 "\t" $3 }' >> "$DB"
fi

# 7) 突き合わせ
progresso "要件をサーバーと突き合わせ中"
if ! awk "$AWK_MOTOR" "$DB" > "$T/res" 2> "$T/motor.err"; then
  progresso_fim; head -n 3 "$T/motor.err" >&2; echo "requisitos.sh: 突き合わせで内部エラー" >&2; exit 2
fi

# 8) 能動テスト (--testes): コンテナ内の GPU とインターネットへの通信
if [ "$TESTES" = 1 ]; then
  if [ "$(fato ENGINE)" = 1 ]; then
    awk -F'\t' '$1 == "Q" && $2 == "GPU" { print $3 "\t" $4 "\t" $5 }' "$T/res" | sort -u > "$T/qgpu"
    while IFS="$TAB" read -r c s im; do
      progresso "$im で GPU をテスト中"
      if out=$(docker run --rm --pull never --network none --gpus all --entrypoint nvidia-smi "$im" -L 2>&1); then
        printf 'A\tteste\tOK\t%s/%s\tイメージ %s のコンテナ内で GPU が見える: %s\t\n' "$c" "$s" "$im" "$(printf '%s\n' "$out" | awk 'NF { print; exit }' | cut -c1-120)"
      else
        printf 'A\tteste\tFALTA\t%s/%s\tイメージ %s のコンテナに GPU が渡っていない: %s\t上記の GPU 項目を確認する\n' "$c" "$s" "$im" "$(printf '%s\n' "$out" | awk 'NF { print; exit }' | tr '\t' ' ' | cut -c1-160)"
      fi
    done < "$T/qgpu" >> "$T/res"
  fi
  if tem curl; then
    awk -F'\t' '$1 == "Q" && $2 == "HOST" { print $3 "\t" $4 }' "$T/res" | sort -u > "$T/qhost"
    while IFS="$TAB" read -r h p; do
      [ "$p" = 443 ] || { printf 'A\tteste\tINFO\t%s\tポート %s は未テスト (テストは 443 の HTTPS のみ)\t\n' "$h" "$p"; continue; }
      progresso "$h への接続"
      code=$(curl -sS -o /dev/null --max-time 8 -w '%{http_code}' "https://$h/" 2>/dev/null)
      case $code in
        ''|000) printf 'A\tteste\tATENCAO\t%s\tこのサーバーから %s への HTTPS アクセスができない\tファイアウォールかプロキシ? これに依存するもの (イメージの pull、API、モデルのダウンロード) は失敗する\n' "$h" "$h" ;;
        *) printf 'A\tteste\tOK\t%s\t%s にアクセス可能 (HTTP %s)\t\n' "$h" "$h" "$code" ;;
      esac
    done < "$T/qhost" >> "$T/res"
  else
    printf 'A\tteste\tINFO\tservidor\t外部アクセスのテストをスキップ: curl がない\t\n' >> "$T/res"
  fi
fi
progresso_fim

# ----------------------------------------------------------------------------- レポート
relatorio() {
  printf '%sプロジェクトの要件 × サーバー — requisitos.sh v%s%s\n' "$C_B" "$VERSAO_SCRIPT" "$C_0"
  printf '  %s %s\n' "プロジェクト  " "$PROJETO" "コンポーネント" "${COMPONENTES# }" "サーバー      " "$(uname -n) · $(date '+%Y-%m-%d %H:%M %Z')" \
    "ファクト      " "$FONTE_V ($(fato GERADO_EM))" "terreno       " "$FONTE_T"
  fh=$(fato HOSTNAME)
  if [ -n "$fh" ] && [ "$fh" != "$(uname -n)" ]; then
    printf '  %s[注意] ファクトは "%s" のものであり、このマシン (%s) のものではない: 突き合わせ結果はそちらに対して有効%s\n' "$C_AT" "$fh" "$(uname -n)" "$C_0"
  fi
  printf '\n%s▶ 1. プロジェクトが要求するもの (ファイルから読み取り)%s\n' "$C_B" "$C_0"
  awk -F'\t' '$1 == "R" { if ($3 == "") { printf "  %s: %s\n", $2, $4; ult = "" } else { printf "    %-10s %s\n", (($3 != ult) ? $3 : ""), $4; ult = $3 } }' "$T/res"
  n=2
  for par in "plat:プラットフォームと Docker" "rec:CPU、メモリ、ディスク" "port:ポート" "rede:サービス間ネットワークとインターネットへの通信" \
             "arm:ストレージ: バインドマウント、ボリューム、ネットワーク" "conf:設定: 変数、秘密情報、依存関係" \
             "img:イメージ" "gpu:GPU" "teste:能動テスト (--testes)"; do
    s=${par%%:*}; tit=${par#*:}
    [ "$s" = teste ] && [ "$TESTES" = 0 ] && continue
    printf '\n%s▶ %s. %s%s\n' "$C_B" "$n" "$tit" "$C_0"; n=$((n + 1))
    awk -F'\t' -v s="$s" -v ok="$C_OK" -v at="$C_AT" -v fa="$C_FA" -v ri="$C_RI" -v dim="$C_DIM" -v z="$C_0" '
      $1 == "A" && $2 == s { t = $3
        if (t == "OK") r = ok "[OK]" z; else if (t == "ATENCAO") r = at "[注意]" z; else if (t == "FALTA") r = fa "[不足]" z
        else if (t == "RISCO") r = ri "[リスク]" z; else r = "[情報]"
        printf "  %s (%s) %s\n", r, (($4 == "servidor") ? "サーバー" : ($4 == "projeto") ? "プロジェクト" : $4), $5; if ($6 != "") printf "      %s→ %s%s\n", dim, $6, z; m++ }
      END { if (!m) print "  確認対象なし" }' "$T/res"
  done
  nfa=$(awk -F'\t' '$1 == "A" && $3 == "FALTA"' "$T/res" | wc -l | tr -d ' ')
  nri=$(awk -F'\t' '$1 == "A" && $3 == "RISCO"' "$T/res" | wc -l | tr -d ' ')
  nat=$(awk -F'\t' '$1 == "A" && $3 == "ATENCAO"' "$T/res" | wc -l | tr -d ' ')
  nok=$(awk -F'\t' '$1 == "A" && $3 == "OK"' "$T/res" | wc -l | tr -d ' ')
  printf '\n%s▶ 判定%s\n' "$C_B" "$C_0"
  printf '  不足 %s 件 · リスク %s 件 · 注意 %s 件 · OK %s 件\n' "$nfa" "$nri" "$nat" "$nok"
  if [ "$nfa" -gt 0 ]; then
    printf '  %s必要条件: 「満たしていない」。%s以下を解決するまで、プロジェクトはこのサーバーで起動しないか、正常に動かない:\n' "$C_FA" "$C_0"
    awk -F'\t' '$1 == "A" && $3 == "FALTA" { printf "   • (%s) %s\n", (($4 == "servidor") ? "サーバー" : ($4 == "projeto") ? "プロジェクト" : $4), $5; if ($6 != "") printf "       → %s\n", $6 }' "$T/res"
  else
    printf '  %s必要条件: 充足%s (プロジェクトを実行せずに確認できる範囲で)。\n' "$C_OK" "$C_0"
  fi
  if [ "$nri" -gt 0 ]; then
    printf '  セキュリティリスク (実行は妨げないが、配布前に修正すべきもの):\n'
    awk -F'\t' '$1 == "A" && $3 == "RISCO" { printf "   • (%s) %s\n", (($4 == "servidor") ? "サーバー" : ($4 == "projeto") ? "プロジェクト" : $4), $5 }' "$T/res"
  fi
  printf '  十分条件: ファイルを読むだけでは証明できない。未確定のまま残るもの: RAM/VRAM の実際のピーク、\n'
  printf '  アプリケーションの挙動、未ビルドのイメージ、実際の外部アクセス%s。\n' "$([ "$TESTES" = 0 ] && printf ' (--testes を使う)')"
  printf '  最終的な証明はプロジェクトを起動すること: docker compose up -d && docker compose ps (すべて running/healthy)。\n'
  printf '\n  %sこの出力を共有する前に内容を確認すること: パス、サービス名、ポート、ホストが含まれる。%s\n' "$C_DIM" "$C_0"
}

if [ -n "$SAIDA" ]; then
  relatorio | tee "$SAIDA"
  printf '\nレポートの保存先: %s\n' "$SAIDA"
else
  relatorio
fi
if awk -F'\t' '$1 == "A" && $3 == "FALTA" { f = 1 } END { exit !f }' "$T/res"; then exit 1; fi
exit 0
