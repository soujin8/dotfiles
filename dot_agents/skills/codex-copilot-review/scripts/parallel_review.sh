#!/usr/bin/env bash
# Codex CLI と Copilot CLI に同じレビュー依頼を並列で投げ、結果を OUT_DIR に保存する。
#
# 使い方:
#   parallel_review.sh --out DIR [--base BRANCH | --uncommitted | --pr N | --commit SHA]
#                  [--focus TEXT] [--timeout SEC]
#                  [--codex-model M] [--codex-effort E] [--copilot-model M]
#
# 出力: DIR/target.diff, DIR/prompt.md, DIR/codex.md, DIR/copilot.md,
#       DIR/{codex,copilot}.log, DIR/status.txt
set -uo pipefail

OUT=""
MODE=""
MODE_ARG=""
FOCUS=""
TIMEOUT=900
CODEX_MODEL="gpt-6.3-astra"
CODEX_EFFORT="low"
COPILOT_MODEL="gemini-4-neon"

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --base) MODE=base; MODE_ARG="$2"; shift 2 ;;
    --uncommitted) MODE=uncommitted; shift ;;
    --pr) MODE=pr; MODE_ARG="$2"; shift 2 ;;
    --commit) MODE=commit; MODE_ARG="$2"; shift 2 ;;
    --focus) FOCUS="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    --codex-model) CODEX_MODEL="$2"; shift 2 ;;
    --codex-effort) CODEX_EFFORT="$2"; shift 2 ;;
    --copilot-model) COPILOT_MODEL="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

[ -n "$OUT" ] || { echo "--out is required" >&2; exit 2; }
REPO=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "not in a git repository" >&2; exit 2; }
cd "$REPO" || exit 2
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

default_base() {
  local b
  b=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)
  echo "${b:-origin/main}"
}

UNTRACKED=""
untracked_note() {
  [ -n "$UNTRACKED" ] || return 0
  printf '\n未追跡の新規ファイル（差分に含まれないので直接読むこと）:\n%s\n' "$UNTRACKED"
}

READ_HINT="作業ツリーのファイルを直接読んでよい。"
case "${MODE:-base}" in
  base)
    BASE="${MODE_ARG:-$(default_base)}"
    MB=$(git merge-base "$BASE" HEAD) || { echo "merge-base failed for $BASE" >&2; exit 2; }
    UNTRACKED=$(git ls-files --others --exclude-standard)
    git diff "$MB" >"$OUT/target.diff"
    TARGET_DESC="現在のブランチ（$(git branch --show-current)）の $BASE からの変更。未コミットの変更を含む。差分コマンド: git diff $MB"
    TARGET_DESC+=$(untracked_note)
    ;;
  uncommitted)
    UNTRACKED=$(git ls-files --others --exclude-standard)
    git diff HEAD >"$OUT/target.diff"
    TARGET_DESC="未コミットの変更（staged と unstaged）。差分コマンド: git diff HEAD"
    TARGET_DESC+=$(untracked_note)
    ;;
  commit)
    git show --format='commit %H%n%n%B' "$MODE_ARG" >"$OUT/target.diff" || exit 2
    TARGET_DESC="コミット $MODE_ARG の変更。差分コマンド: git show $MODE_ARG"
    ;;
  pr)
    INFO=$(gh pr view "$MODE_ARG" --json baseRefName,headRefOid,headRefName,title \
      --jq '[.baseRefName,.headRefOid,.headRefName,.title]|@tsv') || exit 2
    IFS=$'\t' read -r PR_BASE PR_SHA PR_HEAD PR_TITLE <<<"$INFO"
    git fetch --quiet origin "$PR_BASE" "pull/$MODE_ARG/head" || exit 2
    MB=$(git merge-base "origin/$PR_BASE" "$PR_SHA") || exit 2
    git diff "$MB" "$PR_SHA" >"$OUT/target.diff"
    TARGET_DESC="PR #$MODE_ARG「$PR_TITLE」（$PR_HEAD → $PR_BASE）。差分コマンド: git diff $MB $PR_SHA"
    if [ "$(git rev-parse HEAD)" != "$PR_SHA" ]; then
      READ_HINT="作業ツリーは PR の内容と異なる。ファイルは git show $PR_SHA:<path> で読むこと。"
    fi
    ;;
esac

if [ ! -s "$OUT/target.diff" ] && [ -z "$UNTRACKED" ]; then
  echo "no changes to review" >&2
  exit 3
fi

cat >"$OUT/prompt.md" <<EOF
あなたはこのリポジトリのコードレビュアー。以下の変更をレビューして結果を返す。
ファイルの編集・コミット・push・ブランチ切り替えなど、状態を変える操作はしない。

## 対象
$TARGET_DESC

差分は $OUT/target.diff に保存してある。$READ_HINT
変更箇所の周辺コード、呼び出し元、関連テストも必要に応じて読む。
リポジトリに AGENTS.md / CLAUDE.md や、そこから参照されるレビュー観点・コーディング規約があれば従う。

## 観点
正しさのバグ、境界条件、nil/空の扱い、エラー処理、セキュリティ、データ整合性、性能（N+1 など）、テストの不足。
フォーマットや好みの問題だけの指摘はしない。確信が持てない指摘は、そう書いた上で含めてよい。
${FOCUS:+
## 重点
$FOCUS
}
## 出力形式（日本語の Markdown、この形式だけを返す）
## 指摘
### [High|Medium|Low] 一行の要約
- 場所: path/to/file:行番号
- 内容: 何が問題か。どんな入力や状態で壊れるか
- 提案: 直し方の方向性

（指摘ごとに繰り返す。無ければ「指摘なし」とだけ書く）

## 総評
2〜3行
EOF

PROMPT=$(cat "$OUT/prompt.md")

run_codex() {
  timeout "$TIMEOUT" codex exec \
    -m "$CODEX_MODEL" -c model_reasoning_effort="$CODEX_EFFORT" \
    -s read-only --ephemeral -C "$REPO" \
    -o "$OUT/codex.md" "$PROMPT" </dev/null >"$OUT/codex.log" 2>&1
  echo "codex ($CODEX_MODEL, effort=$CODEX_EFFORT) exit=$?" >>"$OUT/status.txt"
}

# 非対話モードの Copilot は許可されていないツール要求を拒否するので、読み取り系だけ許可すれば書き込みは起きない。
run_copilot() {
  timeout "$TIMEOUT" copilot -p "$PROMPT" --model "$COPILOT_MODEL" -s --no-ask-user \
    --add-dir "$OUT" \
    --allow-tool read \
    --allow-tool 'shell(git diff)' --allow-tool 'shell(git show)' --allow-tool 'shell(git log)' \
    --allow-tool 'shell(git ls-files)' --allow-tool 'shell(git grep)' --allow-tool 'shell(git blame)' \
    --deny-tool write --deny-tool memory \
    </dev/null >"$OUT/copilot.raw.md" 2>"$OUT/copilot.log"
  local rc=$?
  echo "copilot ($COPILOT_MODEL) exit=$rc" >>"$OUT/status.txt"
  # -s でも作業中の独り言が本文の前に出るので、指定した見出しから後ろだけを残す。
  if grep -q '^## 指摘' "$OUT/copilot.raw.md"; then
    sed -n '/^## 指摘/,$p' "$OUT/copilot.raw.md" >"$OUT/copilot.md"
  else
    cp "$OUT/copilot.raw.md" "$OUT/copilot.md"
  fi
}

: >"$OUT/status.txt"
run_codex &
run_copilot &
wait

cat "$OUT/status.txt"
echo "outputs: $OUT"
