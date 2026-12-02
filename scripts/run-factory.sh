#!/usr/bin/env bash
set -euo pipefail

# Usage: run-factory.sh <task_prompt_file>
# Executes from inside the target product repository working directory.

if [ "${#@}" -lt 1 ]; then
  echo "Usage: $0 <task_prompt_file>" >&2
  exit 1
fi

TASK_FILE="$1"
FACTORY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS="${HARNESS:-opencode}"
MODEL="${MODEL:-}"
VERIFY_CMD="${VERIFY_CMD:-}"
MAX_REPAIR_ATTEMPTS="${MAX_REPAIR_ATTEMPTS:-1}"

WORK_TMP="${RUNNER_TEMP:-/tmp}"
COMPOSED_PROMPT="$WORK_TMP/factory-composed-prompt.md"
VERIFY_LOG="$WORK_TMP/factory-verify.log"

build_prompt() {
  local extra_instructions="${1:-}"
  {
    cat "$FACTORY_DIR/prompts/system-instructions.md"
    echo ""
    echo "---"
    echo ""
    cat "$TASK_FILE"
    if [ -n "$extra_instructions" ]; then
      echo ""
      echo "## Verification Failure to Fix"
      echo "$extra_instructions"
    fi
    echo ""
    echo "---"
    echo ""
    echo "## Repository File Map (first 250 tracked files)"
    echo '```text'
    git ls-files | head -n 250
    echo '```'
  } > "$COMPOSED_PROMPT"
}

# Query OpenRouter's public catalog for active $0 (:free) models with tool-calling & >=64k context.
discover_openrouter_free_models() {
  if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    return 0
  fi

  curl -fsSL --max-time 10 "https://openrouter.ai/api/v1/models" 2>/dev/null \
    | jq -r '
      .data // []
      | map(select(
          (.id | endswith(":free")) and
          ((.context_length // 0) >= 65536) and
          ((.supported_parameters // []) | index("tools") != null)
        ))
      | sort_by(
          if (.id | test("coder|qwen|deepseek"; "i")) then 0
          elif (.id | test("gemma|mistral|nemotron|llama"; "i")) then 1
          else 2 end,
          -(.context_length // 0)
        )
      | .[:4][].id
    ' 2>/dev/null || true
}

run_opencode() {
  local prompt_path="$1"
  export OPENCODE_CONFIG="$FACTORY_DIR/config/opencode.ci.json"

  local -a candidates=()

  if [ -n "$MODEL" ]; then
    # Accept either "openrouter/vendor/slug:free", "opencode/...", or raw OpenRouter "vendor/slug:free"
    if [[ "$MODEL" == opencode/* || "$MODEL" == openrouter/* ]]; then
      candidates+=("$MODEL")
    else
      candidates+=("openrouter/$MODEL")
    fi
  else
    if [ -n "${OPENROUTER_API_KEY:-}" ]; then
      local known_or_models=""
      known_or_models="$(opencode models openrouter 2>/dev/null || true)"

      while IFS= read -r slug; do
        [ -z "$slug" ] && continue
        local oc_id="openrouter/$slug"
        # If `opencode models` returned a catalog, prefer models OpenCode already knows about
        if [ -z "$known_or_models" ] || grep -Fxq "$oc_id" <<< "$known_or_models"; then
          candidates+=("$oc_id")
        fi
      done < <(discover_openrouter_free_models)

      # OpenRouter's built-in dynamic free tool-aware router
      if [ -z "$known_or_models" ] || grep -Fxq "openrouter/openrouter/free" <<< "$known_or_models"; then
        candidates+=("openrouter/openrouter/free")
      fi
    else
      echo "Note: OPENROUTER_API_KEY is empty; skipping OpenRouter endpoints and falling back to OpenCode Zen free models."
    fi

    # Append OpenCode Zen built-in free models as zero-cost fallback
    while IFS= read -r zen_model; do
      [ -z "$zen_model" ] && continue
      candidates+=("$zen_model")
    done < <(opencode models opencode 2>/dev/null | grep -i 'free' | head -n 3 || true)

    if [ "${#candidates[@]}" -eq 0 ]; then
      candidates+=("opencode/deepseek-v4.1-flash-free")
    fi
  fi

  local prompt_text
  prompt_text="$(cat "$prompt_path")"

  for candidate in "${candidates[@]}"; do
    echo "==> [OpenCode] Running with model: $candidate"
    if opencode run --model "$candidate" "$prompt_text"; then
      return 0
    fi
    echo "WARN: Model '$candidate' failed or hit rate limits. Waiting 4s before next fallback..." >&2
    sleep 4
  done

  echo "ERROR: All OpenCode free model candidates failed." >&2
  return 1
}

run_hermes() {
  local prompt_path="$1"
  export HERMES_NONINTERACTIVE=1

  if [ -z "${OPENROUTER_API_KEY:-}" ]; then
    echo "ERROR: OPENROUTER_API_KEY is required when running HARNESS=hermes in this workflow." >&2
    return 1
  fi

  local -a candidates=()
  if [ -n "$MODEL" ]; then
    # Strip leading "openrouter/" prefix if someone passed OpenCode-style IDs, except "openrouter/free"
    if [[ "$MODEL" == openrouter/* && "$MODEL" != "openrouter/free" ]]; then
      candidates+=("${MODEL#openrouter/}")
    else
      candidates+=("$MODEL")
    fi
  else
    while IFS= read -r slug; do
      [ -z "$slug" ] && continue
      candidates+=("$slug")
    done < <(discover_openrouter_free_models)
    candidates+=("openrouter/free")
  fi

  for candidate in "${candidates[@]}"; do
    echo "==> [Hermes] Running with OpenRouter model: $candidate"
    if hermes chat --provider openrouter --model "$candidate" --query-file "$prompt_path"; then
      return 0
    fi
    echo "WARN: Model '$candidate' failed or hit rate limits. Waiting 4s before next fallback..." >&2
    sleep 4
  done

  echo "ERROR: All Hermes OpenRouter free model candidates failed." >&2
  return 1
}

invoke_agent() {
  local prompt_path="$1"
  case "$HARNESS" in
    opencode)
      run_opencode "$prompt_path"
      ;;
    hermes)
      run_hermes "$prompt_path"
      ;;
    *)
      echo "ERROR: Unknown HARNESS='$HARNESS' (expected 'opencode' or 'hermes')." >&2
      exit 1
      ;;
  esac
}

# 1. Initial implementation pass
build_prompt ""
invoke_agent "$COMPOSED_PROMPT"

# 2. Deterministic external verification gate (+ optional repair loop)
if [ -n "$VERIFY_CMD" ]; then
  attempt=0
  while true; do
    echo "==> Running deterministic verification gate: $VERIFY_CMD"
    set +e
    bash -lc "$VERIFY_CMD" >"$VERIFY_LOG" 2>&1
    verify_status=$?
    set -e

    cat "$VERIFY_LOG"

    if [ "$verify_status" -eq 0 ]; then
      echo "==> Verification passed."
      break
    fi

    if [ "$attempt" -ge "$MAX_REPAIR_ATTEMPTS" ]; then
      echo "ERROR: Verification command failed after $((attempt + 1)) check(s)." >&2
      exit "$verify_status"
    fi

    attempt=$((attempt + 1))
    echo "==> Verification failed; starting repair attempt $attempt/$MAX_REPAIR_ATTEMPTS..."
    failure_tail="$(tail -n 120 "$VERIFY_LOG")"
    repair_note="$(printf 'The verification command `%s` exited with status %s. Fix the underlying issue so verification passes:\n\n```text\n%s\n```' "$VERIFY_CMD" "$verify_status" "$failure_tail")"
    build_prompt "$repair_note"
    invoke_agent "$COMPOSED_PROMPT"
  done
fi
