#!/usr/bin/env bash
set -euo pipefail

commit="${1:-}"
if [[ -z "$commit" ]]; then
  read -r -p "Commit hash: " commit
fi

if [[ -z "$commit" ]]; then
  echo "Error: commit hash is required." >&2
  exit 1
fi

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Error: not inside a git repository." >&2
  exit 1
fi

if ! git cat-file -e "${commit}^{commit}" 2>/dev/null; then
  echo "Error: commit '$commit' not found." >&2
  exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "Error: curl is required." >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "Error: jq is required." >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required." >&2
  exit 1
fi

if [[ -z "${MIFY_API_KEY:-}" ]]; then
  echo "Error: MIFY_API_KEY is not set." >&2
  exit 1
fi

api_url="${MIFY_API_URL:-http://model.mify.ai.srv/v1/chat/completions}"
provider_id="${MIFY_PROVIDER_ID:-xiaomi}"
model="${MIFY_MODEL:-mimo-v2-flash}"
notes_ref="${GIT_NOTES_REF:-refs/notes/ai-review}"
max_bytes="${MAX_DIFF_BYTES:-300000}"
temperature="${MIFY_TEMPERATURE:-0.2}"
stream_raw="${MIFY_STREAM:-true}"
show_output_raw="${MIFY_SHOW_OUTPUT:-false}"
debug_apply_raw="${MIFY_DEBUG_APPLY:-false}"

if ! [[ "$temperature" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
  echo "Error: MIFY_TEMPERATURE must be a number." >&2
  exit 1
fi

case "${stream_raw,,}" in
  1|true|yes|on) stream="true" ;;
  0|false|no|off) stream="false" ;;
  *) stream="true" ;;
esac

case "${show_output_raw,,}" in
  1|true|yes|on) show_output="true" ;;
  0|false|no|off) show_output="false" ;;
  *) show_output="false" ;;
esac

case "${debug_apply_raw,,}" in
  1|true|yes|on) debug_apply="true" ;;
  0|false|no|off) debug_apply="false" ;;
  *) debug_apply="false" ;;
esac

if [[ -z "$provider_id" ]]; then
  echo "Error: MIFY_PROVIDER_ID is empty." >&2
  exit 1
fi

request_id="${MIFY_REQUEST_ID:-ai-review-${commit}-$(date -Iseconds)-$$}"
response_file=""

# Get diff
raw_diff=$(git show --no-color --unified=3 "$commit")
if [[ -z "$raw_diff" ]]; then
  echo "Error: no diff found for commit '$commit'." >&2
  exit 1
fi

if (( ${#raw_diff} > max_bytes )); then
  echo "Error: diff is too large (${#raw_diff} bytes)." >&2
  echo "Set MAX_DIFF_BYTES to a larger value, or review a smaller commit." >&2
  exit 1
fi

instructions=$'你是一名资深代码审阅者。请基于给出的 git diff 做审阅，覆盖以下范围：\n- bug/逻辑问题\n- 风险与边界条件\n- 性能与资源\n- 安全\n- 风格与可读性\n- 测试缺口\n- 需要进一步确认的疑问\n\n输出要求（Markdown）：\n# 总体\n一句话总结\n# 评论\n文件: <path>\nHunk: @@ -a,b +c,d @@\n- [类型] 行 +c: 评论或改动建议\n\n类型可用：bug, risk, perf, security, style, test, question, improvement。\n每条评论必须单行，不要换行。\n只评论 diff 中出现的改动，不要臆测未展示的上下文。\n若没有问题，也输出 # 总体 与 # 评论，并在评论中写“无明显问题”。'

input=$'以下是 git diff（包含上下文行）。\n\n'
input+="$raw_diff"

payload=$(jq -n \
  --arg model "$model" \
  --arg input "$input" \
  --arg instructions "$instructions" \
  --argjson temperature "$temperature" \
  --argjson stream "$stream" \
  '{
    model:$model,
    messages:[
      {role:"system", content:$instructions},
      {role:"user", content:$input}
    ],
    temperature:$temperature,
    stream:$stream
  }')

if [[ "$stream" == "true" ]]; then
  stream_text_tmp=$(mktemp)

  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    if [[ "$line" == data:* ]]; then
      data="${line#data: }"
    else
      data="$line"
    fi
    if [[ "$data" == "[DONE]" ]]; then
      break
    fi
    err=$(echo "$data" | jq -r '.error.message // empty' 2>/dev/null || true)
    if [[ -n "$err" && "$err" != "null" ]]; then
      echo "Mify API error: $err" >&2
      rm -f "$stream_text_tmp"
      exit 1
    fi
    chunk=$(echo "$data" | jq -r '
      .choices[0].delta.content
      // .choices[0].message.content
      // .message.content
      // .content
      // empty
    ' 2>/dev/null || true)
    if [[ -n "$chunk" && "$chunk" != "null" ]]; then
      printf "%s" "$chunk" >> "$stream_text_tmp"
      if [[ "$show_output" == "true" ]]; then
        printf "%s" "$chunk"
      fi
    fi
  done < <(curl -sS -N -L "$api_url" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $MIFY_API_KEY" \
    -H "X-Model-Provider-Id: $provider_id" \
    -H "X-Model-Request-Id: $request_id" \
    -d "$payload")

  response_file="$stream_text_tmp"
  if ! [[ -s "$response_file" ]]; then
    echo "" >&2
    echo "Error: failed to parse streaming response text." >&2
    exit 1
  fi
  if [[ "$show_output" == "true" ]]; then
    echo ""
  fi
else
  response=$(curl -sS -L "$api_url" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $MIFY_API_KEY" \
    -H "X-Model-Provider-Id: $provider_id" \
    -H "X-Model-Request-Id: $request_id" \
    -d "$payload")

  err=$(echo "$response" | jq -r '.error.message // empty')
  if [[ -n "$err" ]]; then
    echo "Mify API error: $err" >&2
    exit 1
  fi

  text=$(echo "$response" | jq -r '
    .choices[0].message.content
    // .choices[0].delta.content
    // .message.content
    // .content
    // empty
  ')
  if [[ -z "$text" || "$text" == "null" ]]; then
    echo "Error: failed to parse response text." >&2
    echo "Raw response:" >&2
    echo "$response" >&2
    exit 1
  fi
  if [[ "$show_output" == "true" ]]; then
    echo "$text"
  fi
  response_file=$(mktemp)
  printf "%s" "$text" > "$response_file"
fi

apply_result=$(python3 - "$response_file" <<'PY'
import json
import os
import re
import sys
from collections import defaultdict

debug = os.environ.get("MIFY_DEBUG_APPLY", "").lower() in {"1", "true", "yes", "on"}

if len(sys.argv) < 2:
  raise SystemExit("missing response file")
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
  text = f.read()
normalized = text.replace("\r\n", "\n").replace("\r", "\n")
# Ensure section markers and comment bullets start on their own lines.
normalized = re.sub(r'(?<!\n)(文件:\s*)', r'\n\1', normalized)
normalized = re.sub(r'(?<!\n)(Hunk:\s*)', r'\n\1', normalized)
normalized = re.sub(r'(?<!\n)(-\s*\[)', r'\n\1', normalized)

comments = []

file_path = None
for raw in normalized.splitlines():
  line = raw.strip()
  if not line:
    continue
  m = re.match(r'^文件:\s*(.+)$', line)
  if m:
    file_path = m.group(1).strip()
    if file_path.startswith(("a/", "b/")):
      file_path = file_path[2:]
    continue
  m = re.match(
    r'^[-–—]\s*\[([^\]]+)\]\s*(?:行|line)\s*\+?(\d+)(?:\s*-\s*\d+)?\s*[:：]\s*(.+)$',
    line,
    flags=re.IGNORECASE,
  )
  if m and file_path:
    _typ, ln, comment = m.groups()
    comment = re.sub(r'\s+', ' ', comment).strip()
    if not comment:
      continue
    comments.append({
      "file": file_path,
      "line": int(ln),
      "comment": comment,
    })

if debug:
  sys.stderr.write(f"[debug] text_len={len(text)} normalized_len={len(normalized)}\n")
  sample = normalized[:1500]
  sys.stderr.write("[debug] sample_begin\n")
  sys.stderr.write(sample + ("\n" if not sample.endswith("\n") else ""))
  sys.stderr.write("[debug] sample_end\n")
  sys.stderr.write(f"[debug] parsed_comments={len(comments)}\n")
  for c in comments[:20]:
    sys.stderr.write(f"[debug] {c['file']}:{c['line']} {c['comment']}\n")

by_file = defaultdict(list)
for item in comments:
  by_file[item["file"]].append(item)

applied = []
skipped = []

for path, items in by_file.items():
  if not os.path.isfile(path):
    skipped.append({"file": path, "reason": "file_not_found"})
    continue

  def comment_prefix(file_path: str) -> str:
    name = os.path.basename(file_path).lower()
    base, ext = os.path.splitext(name)
    if name in {
      "makefile",
      "dockerfile",
      "containerfile",
      ".gitignore",
      ".dockerignore",
      ".env",
      ".bashrc",
      ".bash_profile",
      ".zshrc",
      ".profile",
    }:
      return "#"
    if ext in {
      ".sh",
      ".bash",
      ".zsh",
      ".ksh",
      ".py",
      ".rb",
      ".pl",
      ".ps1",
      ".psm1",
      ".psd1",
      ".yml",
      ".yaml",
      ".toml",
      ".ini",
      ".cfg",
      ".conf",
      ".properties",
      ".mk",
      ".make",
      ".cmake",
    }:
      return "#"
    return "//"

  with open(path, "r", encoding="utf-8", errors="replace") as f:
    lines = f.read().splitlines()

  # Insert from bottom to top to keep line numbers stable.
  items.sort(key=lambda x: x["line"], reverse=True)
  for item in items:
    line_no = item["line"]
    if line_no < 1 or line_no > len(lines):
      skipped.append({"file": path, "line": line_no, "reason": "line_out_of_range"})
      continue
    prefix = comment_prefix(path)
    indent = re.match(r'^\s*', lines[line_no - 1]).group(0)
    comment_line = f"{indent}{prefix} AI: {item['comment']}"
    lines.insert(line_no - 1, comment_line)
    applied.append({"file": path, "line": line_no, "comment": item["comment"]})

  with open(path, "w", encoding="utf-8", errors="replace") as f:
    f.write("\n".join(lines) + ("\n" if lines else ""))

if debug:
  sys.stderr.write(f"[debug] applied={len(applied)} skipped={len(skipped)} files={len(by_file)}\n")
  for s in skipped[:20]:
    sys.stderr.write(f"[debug] skipped {s}\n")

print(json.dumps({
  "applied": applied,
  "skipped": skipped,
  "files": sorted(by_file.keys()),
}))
PY
)

applied_count=$(echo "$apply_result" | jq -r '.applied | length')
skipped_count=$(echo "$apply_result" | jq -r '.skipped | length')

echo "Inline comments applied: $applied_count"
if (( skipped_count > 0 )); then
  echo "Inline comments skipped: $skipped_count" >&2
fi

stamp=$(date -Iseconds)

tmpfile=$(mktemp)
{
  echo "AI Review"
  echo "Commit: $commit"
  echo "Model: $model"
  echo "Provider: $provider_id"
  echo "Request-Id: $request_id"
  echo "Generated: $stamp"
  echo ""
  cat "$response_file"
} > "$tmpfile"

git notes --ref "$notes_ref" add -f -F "$tmpfile" "$commit"
rm -f "$tmpfile"
if [[ -n "$response_file" ]]; then
  rm -f "$response_file"
fi

echo "Saved AI review to git notes: $notes_ref"
echo "View: git notes --ref=$notes_ref show $commit"
