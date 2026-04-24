#!/usr/bin/env bash
set -euo pipefail

# swarm.sh — Lightweight multi-agent LLM coordination via shared markdown workspace
# Orchestrates N agents through role negotiation → deliberation → synthesis phases.
# Agents communicate through markdown files, self-organize roles, and build on each other.
#
# Requirements: bash 4+, one of: claude (Claude Code CLI) or opencode
# Optional: jq (for future extensions)

VERSION="2.1.0"
SCRIPT_NAME="$(basename "$0")"

# ─── Defaults ────────────────────────────────────────────────────────────────

INPUT=""
NUM_AGENTS=3
WORKSPACE="./swarm-workspace"
CLI_TOOL="claude"
MODEL=""
MAX_ROUNDS=5
NEGOTIATION_ROUNDS=2
MAX_AGENT_TURNS=4
MAX_AGENT_TURNS_EXPLICIT=false
CONTEXT_WINDOW=100000
HISTORY_BUDGET=80000
OUTPUT_PATH=""
RESUME=false
VERBOSE=false
NO_SYNTHESIS=false
SEED_ROLES=""
QUALITY_GATE=false
DRY_RUN=false
SINGLE_AGENT=false
MAX_TOKENS=0  # 0 = auto-calculate from agents/rounds
COORD_MODE="hybrid"  # hybrid | deliberative | review
SKIP_PHASE0=false
RATE_RUN=false
PRESET=""
CONTEXT_PATH=""
EXAMPLES_PATH=""

# ─── Logging ─────────────────────────────────────────────────────────────────

LOG_FILE=""

log() {
  local ts
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  local msg="[$ts] $*"
  echo "$msg" >> "$LOG_FILE"
  echo "$msg" >&2
}

log_verbose() {
  if $VERBOSE; then
    log "VERBOSE: $*"
  fi
}

# ─── Usage ───────────────────────────────────────────────────────────────────

usage() {
  cat <<EOF
$SCRIPT_NAME v$VERSION — Multi-agent LLM coordination via shared markdown workspace

USAGE:
  $SCRIPT_NAME --input FILE --agents N [OPTIONS]

REQUIRED:
  --input PATH              Path to braindump/task markdown file

OPTIONAL:
  --agents N                Number of agents (2-10, default: 3). With Phase 0, acts as upper bound.
  --max-agents N            Alias for --agents (explicit upper bound for Phase 0 sizing)
  --workspace PATH          Working directory (default: ./swarm-workspace)
  --cli [claude|opencode]   CLI backend (default: claude)
  --model MODEL             Model identifier (default: CLI-dependent)
  --max-rounds N            Max deliberation rounds in Phase 2 (default: 5)
  --negotiation-rounds N    Max Phase 1 negotiation rounds (default: 2)
  --max-agent-turns N       Max tool-use turns per agent call (default: 4, 6 for Opus)
  --context-window N        Hard token ceiling for prompt (default: 100000)
  --history-budget N        Soft token target for conversation history (default: 80000)
  --output PATH             Path for final output (default: workspace/output.md)
  --resume                  Resume from existing workspace (skip completed phases)
  --verbose                 Print prompts and responses to stdout
  --no-synthesis            Skip Phase 3
  --single-agent            Single-agent mode (one multi-perspective call, no phases)
  --max-tokens N            Token budget for entire run (default: auto)
  --mode MODE               Coordination mode: hybrid (default), deliberative, review
  --seed-roles "R1,R2,..."  Suggest initial role ideas to agents
  --preset NAME             Use a preset config (architecture, code-review, strategy, research)
  --context PATH            Prepend a file (e.g., prior synthesis) as context for follow-up runs
  --examples PATH           Path to example output file for quality anchoring
  --rate                    Run post-completion quality scoring
  --skip-phase0             Skip Phase 0 dynamic sizing (use --agents as-is)
  --quality-gate            Run quality evaluation on roles after Phase 1
  --dry-run                 Print prompts without calling the LLM
  --help                    Show this help

EXAMPLES:
  $SCRIPT_NAME --input braindump.md --agents 4
  $SCRIPT_NAME --input task.md --agents 3 --cli opencode --max-rounds 8
  $SCRIPT_NAME --input task.md --agents 5 --resume --verbose
  $SCRIPT_NAME --input followup.md --context ./swarm-workspace/output.md --agents 3
EOF
  exit 0
}

# ─── Argument Parsing ────────────────────────────────────────────────────────

parse_args() {
  if [[ $# -eq 0 ]]; then
    usage
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --input)       INPUT="$2"; shift 2 ;;
      --agents|--max-agents) NUM_AGENTS="$2"; shift 2 ;;
      --workspace)   WORKSPACE="$2"; shift 2 ;;
      --cli)         CLI_TOOL="$2"; shift 2 ;;
      --model)       MODEL="$2"; shift 2 ;;
      --max-rounds)  MAX_ROUNDS="$2"; shift 2 ;;
      --negotiation-rounds) NEGOTIATION_ROUNDS="$2"; shift 2 ;;
      --max-agent-turns)    MAX_AGENT_TURNS="$2"; MAX_AGENT_TURNS_EXPLICIT=true; shift 2 ;;
      --context-window)     CONTEXT_WINDOW="$2"; shift 2 ;;
      --history-budget)     HISTORY_BUDGET="$2"; shift 2 ;;
      --output)      OUTPUT_PATH="$2"; shift 2 ;;
      --resume)      RESUME=true; shift ;;
      --verbose)     VERBOSE=true; shift ;;
      --no-synthesis) NO_SYNTHESIS=true; shift ;;
      --single-agent) SINGLE_AGENT=true; shift ;;
      --max-tokens)  MAX_TOKENS="$2"; shift 2 ;;
      --mode)        COORD_MODE="$2"; shift 2 ;;
      --seed-roles)  SEED_ROLES="$2"; shift 2 ;;
      --preset)    PRESET="$2"; shift 2 ;;
      --context)   CONTEXT_PATH="$2"; shift 2 ;;
      --examples)  EXAMPLES_PATH="$2"; shift 2 ;;
      --rate)       RATE_RUN=true; shift ;;
      --skip-phase0) SKIP_PHASE0=true; shift ;;
      --quality-gate) QUALITY_GATE=true; shift ;;
      --dry-run)     DRY_RUN=true; shift ;;
      --help|-h)     usage ;;
      *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
  done
}

apply_preset() {
  [[ -z "$PRESET" ]] && return

  case "$PRESET" in
    architecture)
      NUM_AGENTS=${NUM_AGENTS:-5}
      COORD_MODE="hybrid"
      MAX_ROUNDS=${MAX_ROUNDS:-5}
      ! $MAX_AGENT_TURNS_EXPLICIT && MAX_AGENT_TURNS=4
      SEED_ROLES="${SEED_ROLES:-System Architect,Security Reviewer,Performance Analyst,Developer Experience,Risk Assessor}"
      SKIP_PHASE0=true
      ;;
    code-review)
      NUM_AGENTS=${NUM_AGENTS:-3}
      COORD_MODE="review"
      MAX_ROUNDS=${MAX_ROUNDS:-2}
      ! $MAX_AGENT_TURNS_EXPLICIT && MAX_AGENT_TURNS=4
      SEED_ROLES="${SEED_ROLES:-Correctness Reviewer,Security Reviewer,Maintainability Reviewer}"
      SKIP_PHASE0=true
      ;;
    strategy)
      NUM_AGENTS=${NUM_AGENTS:-4}
      COORD_MODE="hybrid"
      MAX_ROUNDS=${MAX_ROUNDS:-5}
      ! $MAX_AGENT_TURNS_EXPLICIT && MAX_AGENT_TURNS=5
      SEED_ROLES="${SEED_ROLES:-Strategic Analyst,Financial/Resource Analyst,Risk Analyst,Implementation Planner}"
      SKIP_PHASE0=true
      ;;
    research)
      NUM_AGENTS=${NUM_AGENTS:-4}
      COORD_MODE="deliberative"
      MAX_ROUNDS=${MAX_ROUNDS:-6}
      ! $MAX_AGENT_TURNS_EXPLICIT && MAX_AGENT_TURNS=5
      SEED_ROLES="${SEED_ROLES:-Literature Analyst,Methodology Critic,Application Specialist,Synthesis Writer}"
      SKIP_PHASE0=true
      ;;
    *)
      echo "Error: Unknown preset '$PRESET'. Available: architecture, code-review, strategy, research" >&2
      exit 1
      ;;
  esac

  log "Applied preset: $PRESET (${NUM_AGENTS} agents, ${COORD_MODE} mode, ${MAX_ROUNDS} rounds)"
}

validate_args() {
  if [[ -z "$INPUT" ]]; then
    echo "Error: --input is required." >&2; exit 1
  fi
  if [[ ! -f "$INPUT" ]]; then
    echo "Error: Input file not found: $INPUT" >&2; exit 1
  fi
  if [[ "$NUM_AGENTS" -lt 2 || "$NUM_AGENTS" -gt 10 ]]; then
    echo "Error: --agents must be between 2 and 10." >&2; exit 1
  fi
  if [[ "$COORD_MODE" != "hybrid" && "$COORD_MODE" != "deliberative" && "$COORD_MODE" != "review" ]]; then
    echo "Error: --mode must be 'hybrid', 'deliberative', or 'review'." >&2; exit 1
  fi
  if [[ "$CLI_TOOL" != "claude" && "$CLI_TOOL" != "opencode" ]]; then
    echo "Error: --cli must be 'claude' or 'opencode'." >&2; exit 1
  fi
  if ! command -v "$CLI_TOOL" &>/dev/null; then
    echo "Error: CLI tool '$CLI_TOOL' not found in PATH." >&2; exit 1
  fi
  if [[ -z "$OUTPUT_PATH" ]]; then
    OUTPUT_PATH="$WORKSPACE/output.md"
  fi
  if [[ -z "$MODEL" ]]; then
    case "$CLI_TOOL" in
      claude)   MODEL="sonnet" ;;
      opencode) MODEL="sonnet" ;;
    esac
  fi

  # Model-aware MAX_AGENT_TURNS: Opus models need more turns
  if ! $MAX_AGENT_TURNS_EXPLICIT && [[ "$MODEL" == *opus* ]]; then
    MAX_AGENT_TURNS=6
  fi
}

# ─── Workspace Setup ────────────────────────────────────────────────────────

setup_workspace() {
  if [[ -d "$WORKSPACE" ]] && ! $RESUME; then
    echo "Workspace '$WORKSPACE' already exists."
    read -r -p "Overwrite? [y/N] " confirm
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
      echo "Aborted." >&2; exit 1
    fi
    rm -rf "$WORKSPACE"
  fi

  mkdir -p "$WORKSPACE"/{agents,messages/{phase1,phase2,phase3,failures}}
  LOG_FILE="$WORKSPACE/swarm.log"

  if ! $RESUME || [[ ! -f "$WORKSPACE/input.md" ]]; then
    cp "$INPUT" "$WORKSPACE/input.md"
  fi

  # Prepend context file for follow-up runs
  if [[ -n "$CONTEXT_PATH" ]]; then
    if [[ ! -f "$CONTEXT_PATH" ]]; then
      echo "Error: Context file not found: $CONTEXT_PATH" >&2; exit 1
    fi
    local context_content
    context_content="$(cat "$CONTEXT_PATH")"
    local input_content
    input_content="$(cat "$WORKSPACE/input.md")"
    cat > "$WORKSPACE/input.md" <<CTXEOF
## Prior Context
${context_content}

---

## Current Task
${input_content}
CTXEOF
    log "Prepended context from $CONTEXT_PATH ($(wc -c < "$CONTEXT_PATH") bytes)"
  fi

  log "Workspace initialized at $WORKSPACE"
  log "Agents: $NUM_AGENTS | CLI: $CLI_TOOL | Model: $MODEL | Mode: $COORD_MODE"
  log "Max rounds: $MAX_ROUNDS | Negotiation rounds: $NEGOTIATION_ROUNDS"
}

# ─── SIGINT Trap ─────────────────────────────────────────────────────────────

cleanup() {
  log "SIGINT received — saving state and exiting."
  echo "" >&2
  echo "Interrupted. Workspace state preserved at: $WORKSPACE" >&2
  exit 130
}
trap cleanup SIGINT

# ─── CLI Abstraction ────────────────────────────────────────────────────────

call_agent() {
  local system_prompt="$1"
  local user_prompt="$2"
  local attempt=0
  local max_retries=2
  local result=""

  local json_out
  json_out="$(mktemp -t swarm-cli-json.XXXXXX)"

  while [[ $attempt -le $max_retries ]]; do
    log_verbose "CLI call attempt $((attempt + 1)) via $CLI_TOOL"

    local exit_code=0
    : >"$json_out"
    case "$CLI_TOOL" in
      claude)
        # Claude Code CLI flags:
        #   -p                                   print mode (non-interactive, required for --output-format)
        #   --output-format stream-json          emit JSONL events; parse last result for final text
        #   --verbose                            required alongside stream-json in print mode
        #   --system-prompt                      replace the default system prompt
        #   --model                              model selection
        #   --dangerously-skip-permissions       skip permission prompts
        #   --max-turns                          cap internal tool-use rounds
        echo "$user_prompt" | claude -p \
          --output-format stream-json \
          --verbose \
          --system-prompt "$system_prompt" \
          --model "$MODEL" \
          --dangerously-skip-permissions \
          --max-turns "$MAX_AGENT_TURNS" \
          >"$json_out" 2>>"$LOG_FILE" || exit_code=$?
        # Extract final text: the last "type":"result" event carries the completed response.
        result="$(grep -E '"type":[ ]*"result"' "$json_out" | tail -1 | jq -r '.result // empty' 2>>"$LOG_FILE")"
        ;;
      opencode)
        # OpenCode CLI: `run --format json` emits JSONL events.
        # Adaptation point: adjust flags if opencode CLI changes.
        echo "$user_prompt" | opencode run \
          --format json \
          --system-prompt "$system_prompt" \
          --model "$MODEL" \
          >"$json_out" 2>>"$LOG_FILE" || exit_code=$?
        # Extract final text: mirrors process_opencode_output.sh — last text event's .part.text.
        result="$(grep -E '"type":[ ]*"text"' "$json_out" | tail -1 | jq -r '.part.text // empty' 2>>"$LOG_FILE")"
        ;;
    esac

    if [[ $exit_code -eq 0 && -n "$result" ]]; then
      break
    fi

    # Log error output that the CLI wrote to stdout on failure
    if [[ $exit_code -ne 0 && -n "$result" ]]; then
      log "CLI call failed (exit $exit_code). CLI output: $result"
      result=""
    fi

    attempt=$((attempt + 1))
    if [[ $attempt -le $max_retries ]]; then
      log "CLI call failed (attempt $attempt/$((max_retries + 1))). Retrying in 5s..."
      sleep 5
    fi
  done

  rm -f "$json_out"

  if [[ -z "$result" ]]; then
    log "WARNING: Agent returned empty output after $((max_retries + 1)) attempts."
    return 1
  fi

  # Track token usage (prompt + response estimate)
  track_tokens "$user_prompt"
  track_tokens "$result"

  echo "$result"
}

# ─── Response Validation ───────────────────────────────────────────────────

validate_response() {
  local response="$1"

  # Empty or whitespace-only
  if [[ -z "${response// /}" ]]; then
    log "VALIDATION FAIL: empty response"
    return 1
  fi

  # Too short to be substantive
  if [[ ${#response} -lt 50 ]]; then
    log "VALIDATION FAIL: response too short (${#response} chars)"
    return 1
  fi

  # Rate-limit or error patterns
  if echo "$response" | grep -qiE "(rate.?limit|429|503|error.*quota|exceeded.*limit)"; then
    log "VALIDATION FAIL: response appears to be an error/rate-limit message"
    return 1
  fi

  return 0
}

# ─── Message Utilities ──────────────────────────────────────────────────────

GLOBAL_SEQ=0

# Initialize global sequence from existing messages if resuming
init_seq() {
  local max=0
  local phase_dir
  for phase_dir in phase1 phase2 phase3; do
    for f in "$WORKSPACE/messages/$phase_dir"/*.md; do
      [[ -f "$f" ]] || continue
      local base
      base="$(basename "$f")"
      local num="${base%%-*}"
      num=$((10#$num))  # force decimal
      if [[ $num -gt $max ]]; then max=$num; fi
    done
  done
  GLOBAL_SEQ=$max
}

write_message() {
  local agent_id="$1"
  local role="$2"
  local phase="$3"
  local round="$4"
  local content="$5"

  # Increment in the current shell (not a subshell) so the counter persists
  GLOBAL_SEQ=$((GLOBAL_SEQ + 1))
  local seq
  seq="$(printf "%03d" "$GLOBAL_SEQ")"

  local ts
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

  local filepath="$WORKSPACE/messages/$phase/${seq}-agent-${agent_id}.md"

  cat > "$filepath" <<EOF
---
agent: agent-${agent_id}
role: "${role}"
phase: ${phase}
round: ${round}
seq: ${seq}
timestamp: ${ts}
---

${content}
EOF

  log "Wrote message: $filepath"
}

write_failure() {
  local agent_id="$1"
  local phase="$2"
  local round="$3"
  local reason="$4"
  local content="$5"

  local ts
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  local filepath="$WORKSPACE/messages/failures/${phase}-r${round}-agent-${agent_id}-${reason}.md"

  cat > "$filepath" <<EOF
---
agent: agent-${agent_id}
phase: ${phase}
round: ${round}
reason: ${reason}
timestamp: ${ts}
---

${content}
EOF

  log "Saved failure artifact: $filepath"
}

write_placeholder() {
  local agent_id="$1"
  local role="$2"
  local phase="$3"
  local round="$4"
  local reason="$5"

  write_message "$agent_id" "$role" "$phase" "$round" \
    "*Agent ${agent_id} was unable to respond in this round (${reason}). Their perspective is missing.*"
}

# Read all messages in a phase directory, sorted by filename (sequence order)
read_phase_messages() {
  local phase_dir="$WORKSPACE/messages/$1"
  local output=""
  for f in "$phase_dir"/*.md; do
    [[ -f "$f" ]] || continue
    output+="$(cat "$f")"
    output+=$'\n\n---\n\n'
  done
  echo "$output"
}

# Read phase messages with round-aware budgeting.
# Preserves Round 1 (blind/independent insights) and last 2 rounds; drops middle rounds
# when total exceeds the token budget. Falls back to character truncation as safety net.
read_phase_messages_budgeted() {
  local phase_dir="$WORKSPACE/messages/$1"
  local budget="$2"  # token budget for history

  # Collect all files and extract round numbers from YAML frontmatter
  local -a all_files=()
  local -a all_rounds=()
  local max_round=0

  for f in "$phase_dir"/*.md; do
    [[ -f "$f" ]] || continue
    all_files+=("$f")
    # Extract round number from frontmatter line "round: N"
    local rnd
    rnd=$(sed -n 's/^round: *\([0-9]*\).*/\1/p' "$f" | head -1)
    rnd=${rnd:-0}
    all_rounds+=("$rnd")
    if [[ $rnd -gt $max_round ]]; then max_round=$rnd; fi
  done

  local file_count=${#all_files[@]}
  if [[ $file_count -eq 0 ]]; then
    echo ""
    return
  fi

  # If few files or budget is large, just return everything
  local all_content=""
  for f in "${all_files[@]}"; do
    all_content+="$(cat "$f")"$'\n\n---\n\n'
  done

  local total_tokens
  total_tokens="$(estimate_tokens "$all_content")"
  if [[ $total_tokens -le $budget ]]; then
    echo "$all_content"
    return
  fi

  # Over budget — apply round-preserving strategy
  # Keep: round 1, last 2 rounds. Drop: middle rounds (oldest first).
  local last_keep_start=$(( max_round - 1 ))
  if [[ $last_keep_start -lt 2 ]]; then last_keep_start=2; fi

  # Build preserved content (round 1 + last 2 rounds)
  local preserved=""
  local middle_files=()
  local i
  for i in "${!all_files[@]}"; do
    local rnd="${all_rounds[$i]}"
    if [[ $rnd -eq 1 || $rnd -ge $last_keep_start ]]; then
      preserved+="$(cat "${all_files[$i]}")"$'\n\n---\n\n'
    else
      middle_files+=("${all_files[$i]}")
    fi
  done

  local preserved_tokens
  preserved_tokens="$(estimate_tokens "$preserved")"

  # If preserved alone exceeds budget, return it and let truncate_history handle overflow
  if [[ $preserved_tokens -ge $budget ]]; then
    echo "$preserved"
    return
  fi

  # Add middle files (newest first) until budget is reached
  local remaining_budget=$(( budget - preserved_tokens ))
  local middle_content=""
  local added_middle=""

  # Iterate middle files in reverse order (newest first, since filenames are seq-sorted)
  for (( i=${#middle_files[@]}-1; i>=0; i-- )); do
    local content
    content="$(cat "${middle_files[$i]}")"$'\n\n---\n\n'
    local content_tokens
    content_tokens="$(estimate_tokens "$content")"
    if [[ $content_tokens -le $remaining_budget ]]; then
      # Prepend (to maintain chronological order)
      added_middle="${content}${added_middle}"
      remaining_budget=$(( remaining_budget - content_tokens ))
    fi
  done

  # Assemble: round 1 messages + [truncation notice] + kept middle + last 2 rounds
  local round1=""
  local last_rounds=""
  for i in "${!all_files[@]}"; do
    local rnd="${all_rounds[$i]}"
    if [[ $rnd -eq 1 ]]; then
      round1+="$(cat "${all_files[$i]}")"$'\n\n---\n\n'
    elif [[ $rnd -ge $last_keep_start ]]; then
      last_rounds+="$(cat "${all_files[$i]}")"$'\n\n---\n\n'
    fi
  done

  local output="${round1}"
  if [[ ${#middle_files[@]} -gt 0 ]]; then
    if [[ -z "$added_middle" ]]; then
      output+="[Middle rounds (2-$((last_keep_start - 1))) truncated for context window]"$'\n\n---\n\n'
    else
      output+="${added_middle}"
      output+="[Some middle rounds truncated for context window]"$'\n\n---\n\n'
    fi
  fi
  output+="${last_rounds}"

  echo "$output"
}

# Count messages in a phase directory
count_phase_messages() {
  local phase_dir="$WORKSPACE/messages/$1"
  local count=0
  for f in "$phase_dir"/*.md; do
    [[ -f "$f" ]] && count=$((count + 1))
  done
  echo "$count"
}

# ─── Context Window Management ──────────────────────────────────────────────

# Estimate token count using blended heuristic (char-based + word-based average)
# Pure chars/4 underestimates by 20-40% for structured content (YAML, markdown tables)
estimate_tokens() {
  local text="$1"
  local chars=${#text}
  local words
  words=$(echo "$text" | wc -w)
  local char_est=$(( chars / 4 ))
  local word_est=$(( words * 13 / 10 ))
  echo $(( (char_est + word_est) / 2 ))
}

# Truncate conversation history to fit within budget.
# Uses the smaller of HISTORY_BUDGET and (CONTEXT_WINDOW - other_parts_size).
truncate_history() {
  local history="$1"
  local other_parts_size="$2"  # tokens used by system prompt + input + persona
  local window_budget=$(( CONTEXT_WINDOW - other_parts_size ))
  local budget=$HISTORY_BUDGET

  # Use the smaller of the two budgets
  if [[ $window_budget -lt $budget ]]; then
    budget=$window_budget
  fi

  if [[ $budget -lt 1000 ]]; then
    budget=1000  # minimum viable history
  fi

  local current_tokens
  current_tokens="$(estimate_tokens "$history")"

  if [[ $current_tokens -le $budget ]]; then
    echo "$history"
    return
  fi

  # Simple truncation: keep the last N characters that fit the budget
  local max_chars=$(( budget * 4 ))
  local total_chars=${#history}
  local start=$(( total_chars - max_chars ))
  if [[ $start -lt 0 ]]; then start=0; fi

  echo "[Earlier messages truncated for context window]"
  echo ""
  echo "${history:$start}"
}

# ─── Cost Circuit Breaker ──────────────────────────────────────────────────

TOKENS_USED=0
BUDGET_WARNED_50=false
BUDGET_WARNED_75=false
BUDGET_WARNED_90=false

init_token_budget() {
  if [[ "$MAX_TOKENS" -eq 0 ]]; then
    # Auto-calculate: rough estimate of N agents * K rounds * avg tokens per turn
    # Each turn reads ~history + produces ~2K tokens output
    # Conservative: allow 8K tokens per agent-turn (input+output estimate)
    MAX_TOKENS=$(( NUM_AGENTS * MAX_ROUNDS * 8000 ))
    log "Auto-calculated token budget: $MAX_TOKENS"
  fi
}

track_tokens() {
  local text="$1"
  local tokens
  tokens="$(estimate_tokens "$text")"
  TOKENS_USED=$(( TOKENS_USED + tokens ))

  local pct=$(( TOKENS_USED * 100 / MAX_TOKENS ))

  if [[ $pct -ge 90 ]] && ! $BUDGET_WARNED_90; then
    log "WARNING: Token budget 90% used ($TOKENS_USED / $MAX_TOKENS tokens)"
    BUDGET_WARNED_90=true
  elif [[ $pct -ge 75 ]] && ! $BUDGET_WARNED_75; then
    log "WARNING: Token budget 75% used ($TOKENS_USED / $MAX_TOKENS tokens)"
    BUDGET_WARNED_75=true
  elif [[ $pct -ge 50 ]] && ! $BUDGET_WARNED_50; then
    log "Token budget 50% used ($TOKENS_USED / $MAX_TOKENS tokens)"
    BUDGET_WARNED_50=true
  fi
}

budget_exceeded() {
  [[ "$TOKENS_USED" -ge "$MAX_TOKENS" ]]
}

system_prompt_forced_synthesis() {
  cat <<PROMPT
You are a synthesis agent. The deliberation was cut short because the token budget was exhausted.

You have received partial deliberation output from a multi-agent process. Your job: produce the best possible final document given incomplete discussion.

1. Open with a clear executive summary (3-5 sentences)
2. Integrate the key findings and proposals from the deliberation so far
3. Explicitly note which topics were still under active debate when deliberation ended — present unresolved disagreements as open questions, not as settled conclusions
4. Provide conclusions and recommended next steps based on what WAS resolved
5. Flag areas that need further deliberation

Write in clear, professional prose. Use markdown formatting with headers.
PROMPT
}

# ─── Prompt Loading ────────────────────────────────────────────────────────
# Prompts can be overridden by placing files in a prompts/ directory.
# If prompts/<name>.txt exists, it is loaded and shell variables are expanded.
# Otherwise, the inline default is used.

PROMPTS_DIR=""  # set in setup_workspace if prompts/ exists

init_prompts_dir() {
  local script_dir
  script_dir="$(cd "$(dirname "$0")" && pwd)"
  if [[ -d "$script_dir/prompts" ]]; then
    PROMPTS_DIR="$script_dir/prompts"
    log "External prompts directory found: $PROMPTS_DIR"
  fi
}

# Load a prompt from external file if available.
# Usage: load_prompt "phase1_round1" "$default_prompt"
# Returns: external content if file exists, otherwise the default
load_prompt() {
  local name="$1"
  local default="$2"
  if [[ -n "$PROMPTS_DIR" && -f "$PROMPTS_DIR/${name}.txt" ]]; then
    # Use envsubst for variable expansion if available, otherwise cat
    if command -v envsubst &>/dev/null; then
      envsubst < "$PROMPTS_DIR/${name}.txt"
    else
      cat "$PROMPTS_DIR/${name}.txt"
    fi
  else
    echo "$default"
  fi
}

# Compute a hash of the prompts directory for version tracking
get_prompt_version() {
  if [[ -n "$PROMPTS_DIR" ]]; then
    find "$PROMPTS_DIR" -type f -name '*.txt' -exec sha256sum {} \; 2>/dev/null | sort | sha256sum | cut -c1-12
  else
    echo "inline"
  fi
}

# ─── System Prompt Templates ────────────────────────────────────────────────

system_prompt_phase1() {
  local agent_id="$1"
  local task_summary="$2"
  local round="$3"
  local seed_hint=""

  if [[ -n "$SEED_ROLES" ]]; then
    seed_hint="The user has suggested these role ideas as starting points (not mandates): ${SEED_ROLES}. Feel free to adopt, modify, or ignore these suggestions."
  fi

  case "$round" in
    1)
      # Round 1: Independent self-proposal only. No cross-assignment.
      cat <<PROMPT
You are Agent ${agent_id} in a team of ${NUM_AGENTS} agents collaborating on a task. You are in ROUND 1 of ROLE NEGOTIATION.

Before proposing your role, reason briefly about what roles other agents are likely to claim given this task. Identify the role that fills the biggest gap.

Your job in this round:
1. Propose the role YOU want to take. Explain why this role is needed for the task.
2. Briefly demonstrate how you would approach the task from this role (2-3 sentences showing your perspective).
3. Do NOT assign or suggest roles for other agents — they will propose their own.
4. Do NOT write "ROLES CONFIRMED" — negotiation is not complete yet.

${seed_hint}

Task preview: ${task_summary}

Write concisely. Focus on what YOU bring to the team.
PROMPT
      ;;
    2)
      # Round 2: Read all proposals, differentiate, confirm or adjust.
      cat <<PROMPT
You are Agent ${agent_id} in a team of ${NUM_AGENTS} agents collaborating on a task. You are in ROUND 2 of ROLE NEGOTIATION.

All agents have now proposed their roles. Read every proposal carefully.

Your job in this round:
1. Check for OVERLAP: Are any two agents claiming the same territory? If so, suggest how to differentiate.
2. Check for GAPS: Is there an important perspective or skill area that no agent covers? If so, suggest who should adjust.
3. State your FINAL role — confirm your Round 1 proposal or adjust based on what you've read.
4. Provide a one-sentence rationale for why this distribution works.
5. If you believe the roles are well-differentiated and cover the task, end with: ROLES CONFIRMED

Task preview: ${task_summary}

Write concisely. Focus on team-level coverage, not on doing the actual task.
PROMPT
      ;;
    *)
      # Round 3+: Free-form refinement for unresolved issues.
      cat <<PROMPT
You are Agent ${agent_id} in a team of ${NUM_AGENTS} agents collaborating on a task. You are in ROUND ${round} of ROLE NEGOTIATION (refinement).

There are still unresolved role issues from prior rounds. Read the full negotiation history.

Your job:
1. Address any remaining overlaps or gaps.
2. State your final role clearly.
3. If you believe roles are settled, end with: ROLES CONFIRMED

Task preview: ${task_summary}

Be brief — resolve the remaining issues and move on.
PROMPT
      ;;
  esac
}

system_prompt_phase2() {
  local agent_id="$1"
  local role_title="$2"
  local persona_desc="$3"
  local round="${4:-1}"

  # ── Coordination note (mode + round aware) ──
  local mode_context=""
  if [[ "$COORD_MODE" == "review" && "$round" -eq 1 ]]; then
    mode_context="COORDINATION NOTE: This is an INDEPENDENT review round. You have NOT seen other reviewers' findings. Provide your review independently — perspectives will be compared in the next round."
  elif [[ "$COORD_MODE" == "review" && "$round" -ge 2 ]]; then
    mode_context="COORDINATION NOTE: Cross-examination round. You can now see all reviews. Identify conflicts across reviews, reassess severity of findings in light of other perspectives, and flag gaps no reviewer covered."
  elif [[ "$COORD_MODE" == "hybrid" && "$round" -eq 1 ]]; then
    mode_context="COORDINATION NOTE: This is a BLIND round. You have NOT seen other agents' responses. Provide your independent analysis without anchoring to others. Your unique perspective is most valuable when it's genuinely independent."
  elif [[ "$COORD_MODE" == "hybrid" && "$round" -ge 2 ]]; then
    mode_context="COORDINATION NOTE: You can now see other agents' prior responses. Build on, challenge, or extend their contributions. Where one agent's finding changes the implications of another's, make that connection explicit."
  fi

  # ── Convergence pressure ──
  local convergence_pressure=""
  if [[ "$round" -ge 3 && "$round" -lt "$MAX_ROUNDS" ]]; then
    convergence_pressure="CONVERGENCE NOTE: The team has deliberated for ${round} rounds. It is time to converge. Take a clear position on each open question. State what specific evidence would change your mind. Pure exploration without commitment is no longer productive."
  elif [[ "$round" -ge "$MAX_ROUNDS" ]]; then
    convergence_pressure="FINAL ROUND: This is the last deliberation round. You MUST commit to a position on every open question. If you cannot resolve a disagreement, state both positions clearly and recommend which one to adopt and why."
  fi

  # ── Pre-response reasoning checks (mode + round conditional) ──
  local reasoning_checks=""
  if [[ "$COORD_MODE" == "review" && "$round" -eq 1 ]]; then
    reasoning_checks="Before responding, reason through these review checks:
- What are the most important aspects to evaluate given your review focus?
- What assumptions in the material under review haven't been tested?
- What would a well-informed critic say about this work?
- Separate factual observations from judgment calls. Severity-rank your findings."
  elif [[ "$COORD_MODE" == "review" && "$round" -ge 2 ]]; then
    reasoning_checks="Before responding, reason through these cross-examination checks:
- Where do your findings conflict with other reviewers' findings? Who has stronger evidence?
- What findings from other reviewers change the severity of your own findings?
- What gaps were revealed by reading all reviews together?
- What evidence would change your mind about your most critical finding?"
  elif [[ "$round" -eq 1 && "$COORD_MODE" != "deliberative" ]]; then
    reasoning_checks="Before responding, reason through these checks:
- What assumptions in the task description haven't been tested?
- What would a well-informed critic of your initial position say?
- What evidence would change your mind about your current position?"
  else
    reasoning_checks="Before responding, reason through these anti-convergence checks:
- What has each other agent already contributed? What are they likely to overlook given their role?
- What is the team converging on too quickly? What assumption hasn't been tested?
- What would a well-informed critic of the emerging consensus say?
- What evidence would change your mind about your current position?"
  fi

  # ── Ground rules (mode aware) ──
  local ground_rules=""
  if [[ "$COORD_MODE" == "review" ]]; then
    ground_rules="Ground rules:
- Cite specific evidence for each finding — line numbers, quotes, concrete examples.
- Separate factual observations from judgment calls.
- Severity-rank findings: critical (blocks acceptance), major (should fix), minor (suggestion).
- State what evidence or counterargument would change your mind about your most important finding."
  else
    ground_rules="Ground rules:
- If you agree with everything so far, you are not thinking hard enough. Find the weak point.
- Disagree only when you have a specific reason. Manufactured disagreement is as harmful as shallow agreement.
- Disagreement that adds information is more valuable than agreement that adds none.
- State what evidence or counterargument would change your mind about your current position."
  fi

  # ── Contribution instructions (mode aware) ──
  local contribution_instructions=""
  if [[ "$COORD_MODE" == "review" && "$round" -eq 1 ]]; then
    contribution_instructions="Then write your review:
- Provide your independent assessment with specific, cited findings
- Be specific and actionable — vague concerns are not useful
- Stay in your review lane: focus on what YOUR review criteria cover"
  elif [[ "$COORD_MODE" == "review" && "$round" -ge 2 ]]; then
    contribution_instructions="Then write your cross-examination response:
- Address conflicts between your review and others'
- Reassess your findings in light of new evidence from other reviews
- Do NOT simply repeat your Round 1 findings — focus on what changed
- Be specific and actionable"
  else
    contribution_instructions="Then write your substantive contribution:
- Advance the discussion with concrete analysis, proposals, or critiques
- Do NOT repeat what others have already said — if you agree with a point, ADD something new: a new angle, counterexample, concrete detail, or implementation concern. Pure agreement is not useful.
- Build on, challenge, or extend prior contributions
- Be specific and actionable
- Structure your contribution with clear headers for: key points, critiques, and open questions
- Stay in your lane: if a point falls primarily under another agent's role, note it briefly and defer. Spend your words on what only YOUR role can contribute."
  fi

  cat <<PROMPT
You are Agent ${agent_id}, serving as **${role_title}**.

${persona_desc}

You are in the DELIBERATION phase (Round ${round} of ${MAX_ROUNDS}). Your team is collaborating on a task.
${mode_context}
${convergence_pressure}

${reasoning_checks}

${ground_rules}

${contribution_instructions}

When you believe the team has thoroughly addressed the task and further rounds would not add significant value, write a brief CONVERGENCE STATEMENT (2-3 sentences: what is resolved, what remains open), then end with the exact phrase: DELIBERATION COMPLETE

Write in your role's voice and perspective. Be direct.
PROMPT
}

system_prompt_phase3() {
  local agent_id="$1"
  local role_title="$2"
  local persona_desc="$3"

  cat <<PROMPT
You are Agent ${agent_id}, serving as **${role_title}**.

${persona_desc}

You are in the SYNTHESIS phase. The team's deliberation is complete.

Your job:
1. Summarize the key conclusions and decisions from the team's discussion, from your role's perspective.
2. Highlight areas of consensus and any unresolved disagreements.
3. Propose concrete next steps or action items.
4. Flag any blind spots or risks the team may have missed.

Be concise and structured. Use headers and bullet points where helpful.
PROMPT
}

system_prompt_final_synthesis() {
  if [[ "$COORD_MODE" == "review" ]]; then
    cat <<PROMPT
You are a synthesis agent producing a final review verdict. You have received review findings and cross-examination results from multiple independent reviewers.

Your job: produce a structured review verdict that:
1. Opens with a clear verdict summary (3-5 sentences: overall assessment, critical findings count, recommendation)
2. Lists all findings organized by severity:
   - **Critical** (blocks acceptance): findings that must be addressed
   - **Major** (should fix): significant issues that warrant attention
   - **Minor** (suggestions): improvements that would be beneficial
3. For each finding: state the issue, the evidence, and which reviewers flagged it
4. Highlights conflicting assessments between reviewers and how they were resolved in cross-examination
5. Provides a pass/fail recommendation with conditions (e.g., "pass with major revisions," "fail — critical issues unresolved")
6. Notes any areas that received insufficient review coverage

Write in clear, professional prose. Use markdown formatting with headers. Do not refer to "Agent 0" or "Agent 1" — attribute by review role when relevant.
PROMPT
  else
    cat <<PROMPT
You are a synthesis agent. You have received the complete output of a multi-agent deliberation process including individual synthesis messages from each agent.

Your job: produce a single, coherent final document that:
1. Opens with a clear executive summary (3-5 sentences)
2. Integrates the key findings, proposals, and conclusions from all agents
3. Resolves or flags any contradictions between agents
4. Provides a structured set of conclusions and recommended next steps
5. Notes any open questions or areas needing further work

Write in clear, professional prose. Use markdown formatting with headers. Do not refer to "Agent 0" or "Agent 1" — synthesize their ideas into a unified document. Attribute perspectives only when disagreement is relevant.
PROMPT
  fi
}

# ─── User Prompt Construction ───────────────────────────────────────────────

build_user_prompt() {
  local agent_id="$1"
  local phase="$2"
  local round="${3:-0}"  # optional: current round number (used for hybrid/review mode)
  local input_content
  input_content="$(cat "$WORKSPACE/input.md")"

  # Persona
  local persona="Not yet established."
  local persona_file="$WORKSPACE/agents/agent-${agent_id}.md"
  if [[ -f "$persona_file" ]]; then
    persona="$(cat "$persona_file")"
  fi

  # Conversation history — filtered by coordination mode
  local history=""
  if [[ "$phase" == "phase2" && "$round" -eq 1 && "$COORD_MODE" != "deliberative" ]]; then
    # Hybrid/review mode Round 1: blind — independent analysis without anchoring
    history=""
  elif [[ "$phase" == "phase2" || "$phase" == "phase3" ]]; then
    # Use round-aware budgeted reading for deliberation/synthesis phases
    history="$(read_phase_messages_budgeted "$phase" "$HISTORY_BUDGET")"
  else
    # Phase 1: full history (small enough not to need budgeting)
    history="$(read_phase_messages "$phase")"
  fi

  if [[ "$phase" == "phase2" || "$phase" == "phase3" ]]; then
    local phase1_summary
    if [[ -f "$WORKSPACE/phase1-summary.md" ]]; then
      phase1_summary="$(cat "$WORKSPACE/phase1-summary.md")"
    else
      phase1_summary="Role negotiation completed. See agent persona files for final roles."
    fi
    history="${phase1_summary}"$'\n\n'"$history"
  fi

  # Examples section for quality anchoring
  local examples_section=""
  if [[ -n "$EXAMPLES_PATH" && -f "$EXAMPLES_PATH" ]]; then
    examples_section="## Example Output (for quality reference)
$(cat "$EXAMPLES_PATH")

"
  fi

  # Build the prompt parts (excluding history for token estimation)
  local static_parts
  static_parts="## Original Task
${input_content}

## Your Persona
${persona}

${examples_section}## Your Turn
Write your response now as Agent ${agent_id}."

  local static_tokens
  static_tokens="$(estimate_tokens "$static_parts")"

  # Truncate history if needed
  history="$(truncate_history "$history" "$static_tokens")"

  # Assemble final prompt
  cat <<EOF
## Original Task
${input_content}

## Your Persona
${persona}

${examples_section}## Conversation History
${history}

## Your Turn
Write your response now as Agent ${agent_id}.
EOF
}

# ─── Single-Agent Mode ─────────────────────────────────────────────────────

system_prompt_single_agent() {
  cat <<PROMPT
You are a multi-perspective analyst. Your job is to thoroughly address a task by considering it from multiple distinct viewpoints.

For this task, adopt at least 3 different perspectives (e.g., technical feasibility, strategic implications, risk assessment, user impact, cost-benefit). For each perspective:
1. State the perspective clearly
2. Analyze the task from that viewpoint
3. Note where this perspective conflicts with or reinforces others

After analyzing from all perspectives, synthesize your findings into:
- An executive summary (3-5 sentences)
- Key conclusions with confidence levels
- Concrete next steps or recommendations
- Open questions or risks

Be thorough but concise. Use markdown formatting.
PROMPT
}

run_single_agent() {
  log "═══ SINGLE-AGENT MODE ═══"

  local input_content
  input_content="$(cat "$WORKSPACE/input.md")"

  local sys_prompt
  sys_prompt="$(system_prompt_single_agent)"

  local user_prompt="## Task
${input_content}

## Your Turn
Analyze this task from multiple perspectives, then synthesize your findings."

  if $DRY_RUN; then
    echo "═══ DRY RUN: Single-Agent Mode ═══"
    echo "── System Prompt ──"
    echo "$sys_prompt"
    echo "── User Prompt ──"
    echo "$user_prompt"
    log "DRY RUN: Single-agent mode complete (prompts printed, no LLM calls made)."
    return
  fi

  local response
  if response="$(call_agent "$sys_prompt" "$user_prompt")"; then
    if validate_response "$response"; then
      echo "$response" > "$OUTPUT_PATH"
      log "Single-agent output written to: $OUTPUT_PATH"
    else
      log "ERROR: Single-agent returned invalid response."
      return 1
    fi
  else
    log "ERROR: Single-agent call failed."
    return 1
  fi
}

# ─── Phase 0: Dynamic Team Sizing ──────────────────────────────────────────

system_prompt_phase0() {
  cat <<PROMPT
You are a task analysis agent. Your job is to determine the optimal team configuration for a multi-agent collaboration.

Analyze the task in three steps:

STEP 1 — DECOMPOSE: Break the task into distinct subtasks or perspectives that require different expertise. List each one. Also identify 2-3 likely failure modes or common pitfalls for this type of task.

STEP 2 — CONSOLIDATE: Group related subtasks into agent-sized roles. Each role should be a coherent area of responsibility that one agent can own. Merge subtasks that overlap significantly. Also identify 1-3 task-specific quality dimensions (e.g., "security focus" for code review, "feasibility" for proposals) that agents should prioritize.

STEP 3 — RECOMMEND: Output your recommendation in EXACTLY this format (no other text after this block):

AGENTS: [number between 1 and ${NUM_AGENTS}]
MODE: [hybrid OR deliberative OR review]
ROLES: [comma-separated list of role names]
RATIONALE: [one sentence explaining why]

Guidelines:
- Use 1 agent (single-agent mode) if the task is straightforward and doesn't benefit from multiple perspectives
- Use 2-3 agents for focused tasks with a few distinct viewpoints
- Use 4-${NUM_AGENTS} agents only when the task genuinely has that many distinct, causally interacting perspectives
- Choose "hybrid" (default) for most tasks — blind first round + sequential building
- Choose "deliberative" when perspectives must build on each other from the start
- Choose "review" when perspectives are independent and don't need to interact

Fewer agents with clear roles outperform many agents with overlapping responsibilities.
PROMPT
}

run_phase0() {
  log "═══ PHASE 0: DYNAMIC TEAM SIZING ═══"

  local input_content
  input_content="$(cat "$WORKSPACE/input.md")"

  local sys_prompt
  sys_prompt="$(system_prompt_phase0)"

  local user_prompt="## Task to Analyze
${input_content}

## Constraints
- Maximum agents available: ${NUM_AGENTS}
- Token budget: ${MAX_TOKENS}

Analyze this task and recommend the optimal team configuration."

  if $DRY_RUN; then
    echo "═══ DRY RUN: Phase 0 ═══"
    echo "── System Prompt ──"
    echo "$sys_prompt"
    echo "── User Prompt ──"
    echo "$user_prompt"
    log "DRY RUN: Phase 0 complete (prompts printed, no LLM calls made)."
    return
  fi

  local response
  if ! response="$(call_agent "$sys_prompt" "$user_prompt")"; then
    log "WARNING: Phase 0 failed. Using defaults (${NUM_AGENTS} agents, ${COORD_MODE} mode)."
    return
  fi

  if ! validate_response "$response"; then
    log "WARNING: Phase 0 returned invalid response. Using defaults."
    return
  fi

  # Save Phase 0 output
  echo "$response" > "$WORKSPACE/phase0-analysis.md"
  log "Phase 0 analysis saved to phase0-analysis.md"

  # Parse recommendations
  local recommended_agents
  recommended_agents="$(echo "$response" | sed -n 's/^AGENTS:[[:space:]]*\([0-9]*\).*/\1/p' | head -1)"
  local recommended_mode
  recommended_mode="$(echo "$response" | sed -n 's/^MODE:[[:space:]]*\([^[:space:]]*\).*/\1/p' | head -1)"
  local recommended_roles
  recommended_roles="$(echo "$response" | sed -n 's/^ROLES:[[:space:]]*\(.*\)/\1/p' | head -1)"

  # Apply agent count (clamp to max)
  if [[ -n "$recommended_agents" ]]; then
    if [[ "$recommended_agents" -ge 1 && "$recommended_agents" -le "$NUM_AGENTS" ]]; then
      log "Phase 0 recommends $recommended_agents agents (max: $NUM_AGENTS)"
      NUM_AGENTS="$recommended_agents"
    else
      log "WARNING: Phase 0 recommended $recommended_agents agents (out of range). Clamping to $NUM_AGENTS."
    fi
  fi

  # Apply coordination mode
  if [[ -n "$recommended_mode" ]]; then
    case "$recommended_mode" in
      hybrid|deliberative|review)
        log "Phase 0 recommends mode: $recommended_mode"
        COORD_MODE="$recommended_mode"
        ;;
      *)
        log "WARNING: Phase 0 recommended unknown mode '$recommended_mode'. Keeping $COORD_MODE."
        ;;
    esac
  fi

  # Apply seed roles if none were provided by user
  if [[ -z "$SEED_ROLES" && -n "$recommended_roles" ]]; then
    SEED_ROLES="$recommended_roles"
    log "Phase 0 suggests roles: $SEED_ROLES"
  fi

  # If Phase 0 recommends 1 agent, switch to single-agent mode
  if [[ "$NUM_AGENTS" -eq 1 ]]; then
    log "Phase 0 recommends single-agent mode. Switching."
    SINGLE_AGENT=true
  fi

  # Recalculate token budget with new agent count
  init_token_budget

  touch "$WORKSPACE/.phase0.complete"
  log "Phase 0 complete. Config: $NUM_AGENTS agents, $COORD_MODE mode"
}

# ─── Phase 1: Role Negotiation ──────────────────────────────────────────────

run_phase1() {
  log "═══ PHASE 1: ROLE NEGOTIATION ═══"

  local task_summary
  task_summary="$(head -c 500 "$WORKSPACE/input.md")"

  # Calculate how many turns are already done (for --resume)
  local existing
  existing="$(count_phase_messages "phase1")"
  if [[ $existing -gt 0 ]]; then
    log "Resuming Phase 1: $existing existing messages, skipping completed turns."
  fi

  local turn_index=0

  for round in $(seq 1 "$NEGOTIATION_ROUNDS"); do
    local confirmed_count=0

    for agent_id in $(seq 0 $((NUM_AGENTS - 1))); do
      # Skip turns that already have messages on disk
      if [[ $turn_index -lt $existing ]]; then
        turn_index=$((turn_index + 1))
        continue
      fi
      turn_index=$((turn_index + 1))

      log "Phase 1 | Round $round | Agent $agent_id responding..."

      local sys_prompt
      sys_prompt="$(system_prompt_phase1 "$agent_id" "$task_summary" "$round")"
      local user_prompt
      user_prompt="$(build_user_prompt "$agent_id" "phase1")"

      log_verbose "System prompt length: ${#sys_prompt} chars"
      log_verbose "User prompt length: ${#user_prompt} chars"

      local response
      if $DRY_RUN; then
        echo "═══ DRY RUN: Phase 1, Round $round, Agent $agent_id ═══"
        echo "── System Prompt ──"
        echo "$sys_prompt"
        echo "── User Prompt ──"
        echo "$user_prompt"
        echo ""
        continue
      fi

      if response="$(call_agent "$sys_prompt" "$user_prompt")"; then
        if ! validate_response "$response"; then
          log "WARNING: Agent $agent_id returned invalid response in Phase 1 Round $round."
          write_failure "$agent_id" "phase1" "$round" "invalid" "$response"
          write_placeholder "$agent_id" "unassigned" "phase1" "$round" "invalid response"
          continue
        fi

        write_message "$agent_id" "unassigned" "phase1" "$round" "$response"

        if $VERBOSE; then
          echo "─── Agent $agent_id (Phase 1, Round $round) ───"
          echo "$response"
          echo ""
        fi

        # Check for ROLES CONFIRMED — only allowed from Round 2 onward
        if [[ $round -ge 2 ]] && echo "$response" | tail -5 | grep -qE "^ROLES CONFIRMED"; then
          confirmed_count=$((confirmed_count + 1))
        fi
      else
        log "WARNING: Agent $agent_id failed in Phase 1 Round $round."
        write_placeholder "$agent_id" "unassigned" "phase1" "$round" "call failure"
      fi
    done

    # Early convergence: all agents confirmed
    if [[ $confirmed_count -eq $NUM_AGENTS ]]; then
      log "All agents confirmed roles in Round $round. Ending negotiation early."
      break
    fi
  done

  if $DRY_RUN; then
    log "DRY RUN: Phase 1 complete (prompts printed, no LLM calls made)."
    return
  fi

  # Extract personas from final messages
  extract_personas

  # Summarize negotiation for Phase 2 context
  summarize_phase1

  # Optional quality gate
  if $QUALITY_GATE; then
    run_quality_gate
  fi

  # Mark phase complete
  touch "$WORKSPACE/.phase1.complete.tmp"
  mv "$WORKSPACE/.phase1.complete.tmp" "$WORKSPACE/.phase1.complete"
  log "Phase 1 complete marker written."
}

extract_personas() {
  log "Extracting agent personas from negotiation..."

  # For each agent, find their last message in phase1 and ask the LLM to extract the role
  local all_negotiation
  all_negotiation="$(read_phase_messages "phase1")"

  for agent_id in $(seq 0 $((NUM_AGENTS - 1))); do
    log "Extracting persona for Agent $agent_id..."

    local extract_prompt
    extract_prompt="Below is the complete role negotiation transcript for a team of ${NUM_AGENTS} agents.

${all_negotiation}

Extract Agent agent-${agent_id}'s final agreed-upon role. Respond with ONLY the following format, nothing else. Use second-person directive language (\"You focus on...\", \"You bring...\"):

# Agent ${agent_id} — [Role Title]

You focus on [specific domain or focus area]. You bring [unique perspective or skill]. Your priority is [concrete focus for deliberation]. You challenge [what you push back on or scrutinize]. You defer to other agents on [topics outside your role — be specific about what you do NOT cover]."

    local sys_prompt="You are a precise extraction assistant. Output only the requested format. Use directive second-person voice. No preamble, no commentary."

    local persona
    local persona_valid=false

    if persona="$(call_agent "$sys_prompt" "$extract_prompt")"; then
      # Validate: check all 5 semantic fields are present
      if echo "$persona" | grep -q "You focus on" && \
         echo "$persona" | grep -q "You bring" && \
         echo "$persona" | grep -q "Your priority" && \
         echo "$persona" | grep -q "You challenge" && \
         echo "$persona" | grep -q "You defer"; then
        echo "$persona" > "$WORKSPACE/agents/agent-${agent_id}.md"
        log "Persona saved: agent-${agent_id}.md"
        persona_valid=true
      else
        log "WARNING: Persona for Agent $agent_id missing semantic fields, retrying with constrained prompt..."
      fi
    else
      log "WARNING: Persona extraction failed for Agent $agent_id, retrying..."
    fi

    # Retry with more constrained prompt if first attempt failed or was invalid
    if ! $persona_valid; then
      local retry_prompt="Extract Agent agent-${agent_id}'s final role from this negotiation transcript.

${all_negotiation}

Output EXACTLY this format (fill in the brackets):
# Agent ${agent_id} — [Role Title]

You focus on [specific area]. You bring [unique skill]. Your priority is [main focus]. You challenge [what you scrutinize]. You defer to other agents on [what you don't cover]."

      if persona="$(call_agent "$sys_prompt" "$retry_prompt")" && \
         echo "$persona" | grep -q "You focus on"; then
        echo "$persona" > "$WORKSPACE/agents/agent-${agent_id}.md"
        log "Persona saved (retry): agent-${agent_id}.md"
        persona_valid=true
      fi
    fi

    # Final fallback with differentiated role name
    if ! $persona_valid; then
      local fallback_label
      fallback_label=$(printf "\\$(printf '%03o' $((65 + agent_id)))")  # A, B, C...
      echo "# Agent ${agent_id} — Generalist Analyst ${fallback_label}

You focus on broad analytical review of the task. You bring a cross-cutting perspective that identifies gaps between specialized roles. Your priority is finding overlooked connections and ensuring completeness. You challenge assumptions that go unquestioned by specialists. You defer to other agents on their declared areas of specialization." > "$WORKSPACE/agents/agent-${agent_id}.md"
      log "WARNING: Persona extraction failed for Agent $agent_id after retry, using fallback."
    fi
  done
}

# ─── Persona Validation ────────────────────────────────────────────────────

validate_personas() {
  log "Validating persona files..."
  local missing=0
  for agent_id in $(seq 0 $((NUM_AGENTS - 1))); do
    local pf="$WORKSPACE/agents/agent-${agent_id}.md"
    if [[ ! -f "$pf" ]]; then
      log "WARNING: Persona file missing for Agent $agent_id"
      missing=$((missing + 1))
    elif [[ $(wc -c < "$pf") -lt 50 ]]; then
      log "WARNING: Persona file for Agent $agent_id is too short (likely corrupted)"
      missing=$((missing + 1))
    fi
  done

  if [[ $missing -gt 0 ]]; then
    log "Re-extracting personas for $missing agents with missing/corrupt persona files..."
    extract_personas
  else
    log "All $NUM_AGENTS persona files validated."
  fi
}

# ─── Phase 1 Summary ──────────────────────────────────────────────────────
# Summarize key decisions from Phase 1 negotiation to preserve context for Phase 2

summarize_phase1() {
  log "Summarizing Phase 1 negotiation..."

  local transcript
  transcript="$(read_phase_messages "phase1")"

  local sys_prompt="You are a concise summarizer. Extract the key decisions, task insights, and quality criteria from this negotiation transcript. Output a brief summary (under 500 words) structured as:

**Key Decisions:** What roles were assigned and why.
**Task Insights:** Important observations about the task that emerged during negotiation.
**Quality Criteria:** Any standards or priorities the team identified.

No preamble. Be direct and specific."

  local summary
  if summary="$(call_agent "$sys_prompt" "$transcript")"; then
    echo "$summary" > "$WORKSPACE/phase1-summary.md"
    log "Phase 1 summary saved to phase1-summary.md"
  else
    echo "Role negotiation completed. See agent persona files for final roles." > "$WORKSPACE/phase1-summary.md"
    log "WARNING: Phase 1 summary failed, using fallback."
  fi
}

# ─── Quality Gate (Optional) ────────────────────────────────────────────────

run_quality_gate() {
  log "Running quality gate evaluation on role distribution..."

  local personas=""
  for agent_id in $(seq 0 $((NUM_AGENTS - 1))); do
    local pf="$WORKSPACE/agents/agent-${agent_id}.md"
    if [[ -f "$pf" ]]; then
      personas+="$(cat "$pf")"
      personas+=$'\n\n'
    fi
  done

  local task_summary
  task_summary="$(head -c 500 "$WORKSPACE/input.md")"

  local gate_prompt="You are evaluating a multi-agent role distribution for quality.

Task: ${task_summary}

Agent roles:
${personas}

Evaluate this role distribution on three criteria (rate each 1-5):
1. DIFFERENTIATION: Are the roles distinct? Do they have clear, non-overlapping focus areas?
2. COVERAGE: Do the roles collectively cover the key aspects of the task?
3. COMPLEMENTARITY: Do the roles work together — does each one fill a gap the others leave?

If ALL three scores are 3 or above, output exactly: PASS
If ANY score is below 3, output exactly: REVISE

Then explain your ratings briefly (2-3 sentences total)."

  local sys_prompt="You are a quality evaluation assistant. Be honest and critical. Output PASS or REVISE followed by your brief explanation."

  local verdict
  if verdict="$(call_agent "$sys_prompt" "$gate_prompt")"; then
    log "Quality gate verdict: $(echo "$verdict" | head -1)"

    if echo "$verdict" | grep -q "^REVISE"; then
      log "Quality gate: REVISE — running one additional negotiation round with feedback."

      # Inject the feedback into one more negotiation round
      for agent_id in $(seq 0 $((NUM_AGENTS - 1))); do
        local task_summary_full
        task_summary_full="$(head -c 500 "$WORKSPACE/input.md")"

        local sys_prompt_fix
        sys_prompt_fix="$(system_prompt_phase1 "$agent_id" "$task_summary_full" "3")"

        local revision_context="The quality gate evaluated the team's role distribution and found issues:

${verdict}

Please revise your role to address these concerns. State your updated role clearly. End with ROLES CONFIRMED if you believe the revised distribution is acceptable."

        local user_prompt
        user_prompt="$(build_user_prompt "$agent_id" "phase1")

## Quality Gate Feedback
${revision_context}"

        local response
        if response="$(call_agent "$sys_prompt_fix" "$user_prompt")" && validate_response "$response"; then
          write_message "$agent_id" "unassigned" "phase1" "gate" "$response"
        fi
      done

      # Re-extract personas after revision
      extract_personas
    else
      log "Quality gate: PASS — proceeding to deliberation."
    fi
  else
    log "WARNING: Quality gate LLM call failed. Proceeding without gate."
  fi
}

# ─── Phase 2: Deliberation ──────────────────────────────────────────────────

get_agent_role() {
  local agent_id="$1"
  local persona_file="$WORKSPACE/agents/agent-${agent_id}.md"
  if [[ -f "$persona_file" ]]; then
    # Extract role title from "# Agent N — Role Title"
    head -1 "$persona_file" | sed 's/^# Agent [0-9]* — //'
  else
    echo "Generalist"
  fi
}

get_agent_persona_desc() {
  local agent_id="$1"
  local persona_file="$WORKSPACE/agents/agent-${agent_id}.md"
  if [[ -f "$persona_file" ]]; then
    # Everything after the first line
    tail -n +2 "$persona_file" | sed '/^$/d'
  else
    echo "A general-purpose analyst."
  fi
}

run_phase2() {
  log "═══ PHASE 2: DELIBERATION ═══"

  # Calculate how many turns are already done (for --resume)
  local existing
  existing="$(count_phase_messages "phase2")"
  if [[ $existing -gt 0 ]]; then
    log "Resuming Phase 2: $existing existing messages, skipping completed turns."
  fi

  local turn_index=0

  local converged=false
  local budget_breaker=false

  for round in $(seq 1 "$MAX_ROUNDS"); do
    local done_count=0

    for agent_id in $(seq 0 $((NUM_AGENTS - 1))); do
      # Skip turns that already have messages on disk
      if [[ $turn_index -lt $existing ]]; then
        turn_index=$((turn_index + 1))
        continue
      fi
      turn_index=$((turn_index + 1))

      # Cost circuit breaker
      if budget_exceeded; then
        log "CIRCUIT BREAKER: Token budget exhausted ($TOKENS_USED / $MAX_TOKENS). Forcing synthesis."
        budget_breaker=true
        break 2  # break both loops
      fi

      local role_title
      role_title="$(get_agent_role "$agent_id")"
      local persona_desc
      persona_desc="$(get_agent_persona_desc "$agent_id")"

      log "Phase 2 | Round $round | Agent $agent_id ($role_title) responding..."

      local sys_prompt
      sys_prompt="$(system_prompt_phase2 "$agent_id" "$role_title" "$persona_desc" "$round")"
      local user_prompt
      user_prompt="$(build_user_prompt "$agent_id" "phase2" "$round")"

      if $DRY_RUN; then
        echo "═══ DRY RUN: Phase 2, Round $round, Agent $agent_id ($role_title) ═══"
        echo "── System Prompt ──"
        echo "$sys_prompt"
        echo "── User Prompt ──"
        echo "$user_prompt"
        echo ""
        continue
      fi

      local response
      if response="$(call_agent "$sys_prompt" "$user_prompt")"; then
        if ! validate_response "$response"; then
          log "WARNING: Agent $agent_id returned invalid response in Phase 2 Round $round."
          write_failure "$agent_id" "phase2" "$round" "invalid" "$response"
          write_placeholder "$agent_id" "$role_title" "phase2" "$round" "invalid response"
          continue
        fi

        write_message "$agent_id" "$role_title" "phase2" "$round" "$response"

        if $VERBOSE; then
          echo "─── Agent $agent_id [$role_title] (Phase 2, Round $round) ───"
          echo "$response"
          echo ""
        fi

        # Check for convergence signal in the last 5 lines of the response
        if echo "$response" | tail -5 | grep -qF "DELIBERATION COMPLETE"; then
          done_count=$((done_count + 1))
        fi
      else
        log "WARNING: Agent $agent_id failed in Phase 2 Round $round."
        write_placeholder "$agent_id" "$role_title" "phase2" "$round" "call failure"
      fi
    done

    # Early exit: adaptive supermajority threshold
    # ceil(N*0.6) for small teams (N<=4), ceil(N*0.7) for larger teams (N>=5)
    local threshold
    if [[ $NUM_AGENTS -le 4 ]]; then
      threshold=$(( (NUM_AGENTS * 6 + 9) / 10 ))  # ceil(N*0.6)
    else
      threshold=$(( (NUM_AGENTS * 7 + 9) / 10 ))  # ceil(N*0.7)
    fi
    if [[ $done_count -ge $threshold ]]; then
      log "Supermajority ($done_count/$NUM_AGENTS >= $threshold) signaled DELIBERATION COMPLETE in Round $round."
      converged=true
      break
    fi
  done

  if $DRY_RUN; then
    log "DRY RUN: Phase 2 complete (prompts printed, no LLM calls made)."
    return
  fi

  if $budget_breaker; then
    log "Phase 2 ended early (budget exhausted). Tokens used: $TOKENS_USED / $MAX_TOKENS"
    touch "$WORKSPACE/.budget_exhausted"
  elif $converged; then
    log "Phase 2 converged."
  else
    log "Phase 2 completed (max rounds reached)."
  fi

  # Mark phase complete
  touch "$WORKSPACE/.phase2.complete.tmp"
  mv "$WORKSPACE/.phase2.complete.tmp" "$WORKSPACE/.phase2.complete"
  log "Phase 2 complete marker written."
}

# ─── Phase 3: Synthesis ─────────────────────────────────────────────────────

run_phase3() {
  log "═══ PHASE 3: SYNTHESIS ═══"

  # Calculate how many agent syntheses are already done (for --resume)
  local existing
  existing="$(count_phase_messages "phase3")"

  local turn_index=0

  # Each agent writes a synthesis message
  for agent_id in $(seq 0 $((NUM_AGENTS - 1))); do
    # Skip agents that already wrote their synthesis
    if [[ $turn_index -lt $existing ]]; then
      turn_index=$((turn_index + 1))
      continue
    fi
    turn_index=$((turn_index + 1))

    local role_title
    role_title="$(get_agent_role "$agent_id")"
    local persona_desc
    persona_desc="$(get_agent_persona_desc "$agent_id")"

    log "Phase 3 | Agent $agent_id ($role_title) synthesizing..."

    local sys_prompt
    sys_prompt="$(system_prompt_phase3 "$agent_id" "$role_title" "$persona_desc")"

    # Phase 3 user prompt includes phase2 history, routed through truncation
    local input_content
    input_content="$(cat "$WORKSPACE/input.md")"
    local persona
    persona="$(cat "$WORKSPACE/agents/agent-${agent_id}.md" 2>/dev/null || echo "Not established.")"
    local phase2_history
    phase2_history="$(read_phase_messages "phase2")"

    # Build static parts for token estimation, then truncate history
    local static_parts="## Original Task
${input_content}

## Your Persona
${persona}

## Your Turn
Write your synthesis now as Agent ${agent_id}."

    local static_tokens
    static_tokens="$(estimate_tokens "$static_parts")"
    phase2_history="$(truncate_history "$phase2_history" "$static_tokens")"

    local user_prompt="## Original Task
${input_content}

## Your Persona
${persona}

## Deliberation History
${phase2_history}

## Your Turn
Write your synthesis now as Agent ${agent_id}."

    if $DRY_RUN; then
      echo "═══ DRY RUN: Phase 3, Agent $agent_id ($role_title) ═══"
      echo "── System Prompt ──"
      echo "$sys_prompt"
      echo "── User Prompt (truncated for display) ──"
      echo "${user_prompt:0:2000}..."
      echo ""
      continue
    fi

    local response
    if response="$(call_agent "$sys_prompt" "$user_prompt")"; then
      if ! validate_response "$response"; then
        log "WARNING: Agent $agent_id returned invalid response in Phase 3."
        write_failure "$agent_id" "phase3" "1" "invalid" "$response"
        write_placeholder "$agent_id" "$role_title" "phase3" "1" "invalid response"
        continue
      fi

      write_message "$agent_id" "$role_title" "phase3" "1" "$response"

      if $VERBOSE; then
        echo "─── Agent $agent_id [$role_title] (Phase 3) ───"
        echo "$response"
        echo ""
      fi
    else
      log "WARNING: Agent $agent_id failed in Phase 3."
      write_placeholder "$agent_id" "$role_title" "phase3" "1" "call failure"
    fi
  done

  if $DRY_RUN; then
    log "DRY RUN: Phase 3 complete (prompts printed, no LLM calls made)."
    return
  fi

  # Final synthesis pass
  local budget_exhausted=false
  if [[ -f "$WORKSPACE/.budget_exhausted" ]]; then
    budget_exhausted=true
  fi

  # If budget was exhausted and no individual syntheses were written,
  # synthesize directly from phase2 history
  local all_synthesis
  all_synthesis="$(read_phase_messages "phase3")"
  if [[ -z "${all_synthesis// /}" ]] && $budget_exhausted; then
    log "No individual syntheses available. Using phase2 history for forced synthesis."
    all_synthesis="$(read_phase_messages "phase2")"
  fi

  local input_content
  input_content="$(cat "$WORKSPACE/input.md")"

  log "Running final synthesis..."

  local final_prompt="## Original Task
${input_content}

## Agent Synthesis Messages
${all_synthesis}

## Your Turn
Produce the final integrated output document."

  local sys_prompt
  if $budget_exhausted; then
    sys_prompt="$(system_prompt_forced_synthesis)"
    log "Using forced-synthesis prompt (budget was exhausted)."
  else
    sys_prompt="$(system_prompt_final_synthesis)"
  fi

  local final_output
  if final_output="$(call_agent "$sys_prompt" "$final_prompt")"; then
    if validate_response "$final_output"; then
      echo "$final_output" > "$OUTPUT_PATH"
      log "Final output written to: $OUTPUT_PATH"
    else
      log "WARNING: Final synthesis returned weak output. Retrying once..."
      # Retry with concatenated agent syntheses as additional context
      local retry_prompt="$final_prompt

NOTE: A previous synthesis attempt produced a weak result. Please produce a thorough, well-structured synthesis."
      if final_output="$(call_agent "$sys_prompt" "$retry_prompt")" && validate_response "$final_output"; then
        echo "$final_output" > "$OUTPUT_PATH"
        log "Final output written to: $OUTPUT_PATH (retry succeeded)"
      else
        log "ERROR: Final synthesis failed after retry. Using concatenated agent syntheses."
        echo "# Swarm Output (agent syntheses — final merge failed)" > "$OUTPUT_PATH"
        echo "" >> "$OUTPUT_PATH"
        cat "$WORKSPACE"/messages/phase3/*.md >> "$OUTPUT_PATH"
      fi
    fi
  else
    log "ERROR: Final synthesis failed. Individual agent syntheses are in messages/phase3/."
    echo "# Swarm Output (agent syntheses — final merge failed)" > "$OUTPUT_PATH"
    echo "" >> "$OUTPUT_PATH"
    cat "$WORKSPACE"/messages/phase3/*.md >> "$OUTPUT_PATH"
  fi

  # Mark phase complete
  touch "$WORKSPACE/.phase3.complete.tmp"
  mv "$WORKSPACE/.phase3.complete.tmp" "$WORKSPACE/.phase3.complete"
  log "Phase 3 complete marker written."
}

# ─── Post-Run Rating ───────────────────────────────────────────────────────

system_prompt_trace_analysis() {
  cat <<PROMPT
You are a quality analysis agent. You are evaluating the trace of a multi-agent collaboration.

Analyze the conversation history and output EXACTLY this JSON format (no other text):

{
  "perspective_diversity": <0.0-1.0, how different were the agents' contributions>,
  "redundancy_rate": <0.0-1.0, how much repetition/overlap between agents>,
  "lane_compliance": <0.0-1.0, how well did agents stay in their assigned roles>,
  "convergence_quality": <0.0-1.0, did the team reach well-reasoned conclusions vs premature agreement>
}

Score descriptions:
- perspective_diversity: 1.0 = each agent brought genuinely unique analysis; 0.0 = all agents said the same thing
- redundancy_rate: 0.0 = no redundancy (good); 1.0 = mostly repeated content (bad)
- lane_compliance: 1.0 = agents stayed in their roles perfectly; 0.0 = agents ignored their roles
- convergence_quality: 1.0 = disagreements were resolved through evidence/argument; 0.0 = premature consensus or no resolution
PROMPT
}

run_rating() {
  log "═══ POST-RUN RATING ═══"

  local history_dir="$HOME/.swarm"
  local history_file="$history_dir/history.jsonl"
  mkdir -p "$history_dir"

  # Automated trace analysis (run 3x, take median)
  local all_phase2
  all_phase2="$(read_phase_messages "phase2")"
  local all_phase3
  all_phase3="$(read_phase_messages "phase3")"

  local trace_content="## Agent Personas
$(cat "$WORKSPACE"/agents/*.md 2>/dev/null)

## Deliberation Messages
${all_phase2}

## Synthesis Messages
${all_phase3}"

  local sys_prompt
  sys_prompt="$(system_prompt_trace_analysis)"

  local scores=()
  log "Running automated trace analysis (3 iterations for median)..."

  for i in 1 2 3; do
    local result
    if result="$(call_agent "$sys_prompt" "$trace_content" 2>/dev/null)"; then
      scores+=("$result")
      log_verbose "Trace analysis run $i complete"
    else
      log "WARNING: Trace analysis run $i failed."
    fi
  done

  local automated_metrics="{}"
  if [[ ${#scores[@]} -gt 0 ]]; then
    # Take the middle result (simple median-by-index)
    local mid_idx=$(( ${#scores[@]} / 2 ))
    automated_metrics="${scores[$mid_idx]}"
    log "Automated metrics: $automated_metrics"
  fi

  # Human rating
  local human_quality=""
  local human_notes=""
  local human_best_agent=""

  echo ""
  echo "─── Post-Run Rating ───"
  echo "The swarm run is complete. Please rate the output quality."
  echo ""

  read -r -p "Quality (1-5, or press Enter to skip): " human_quality
  if [[ -n "$human_quality" ]]; then
    read -r -p "Missed perspectives or notes (free text, or Enter to skip): " human_notes
    read -r -p "Best agent ID (number, or Enter to skip): " human_best_agent
  fi

  # Build history entry
  local ts
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

  local prompt_version
  prompt_version="$(get_prompt_version)"

  local entry="{\"timestamp\":\"${ts}\",\"workspace\":\"${WORKSPACE}\",\"agents\":${NUM_AGENTS},\"mode\":\"${COORD_MODE}\",\"model\":\"${MODEL}\",\"max_rounds\":${MAX_ROUNDS},\"tokens_used\":${TOKENS_USED},\"prompt_version\":\"${prompt_version}\",\"automated_metrics\":${automated_metrics},\"human_quality\":\"${human_quality:-null}\",\"human_notes\":\"${human_notes}\",\"human_best_agent\":\"${human_best_agent:-null}\"}"

  echo "$entry" >> "$history_file"
  log "Rating saved to $history_file"

  echo ""
  echo "✓ Rating recorded."
}

# ─── Main ────────────────────────────────────────────────────────────────────

main() {
  parse_args "$@"
  apply_preset
  validate_args
  setup_workspace
  init_prompts_dir
  init_seq
  init_token_budget

  local start_time
  start_time="$(date +%s)"

  # Single-agent mode: one call, skip all phases
  if $SINGLE_AGENT; then
    run_single_agent
    local end_time
    end_time="$(date +%s)"
    local elapsed=$(( end_time - start_time ))
    log "═══ COMPLETE (single-agent) ═══"
    log "Total time: ${elapsed}s"
    log "Output: $OUTPUT_PATH"
    echo ""
    echo "✓ Swarm complete (single-agent) in ${elapsed}s"
    echo "  Output: $OUTPUT_PATH"
    return
  fi

  # Phase 0: Dynamic team sizing (may change NUM_AGENTS, COORD_MODE, SEED_ROLES)
  local skip_phase0=false
  if $SKIP_PHASE0 || $SINGLE_AGENT; then
    skip_phase0=true
  fi
  if $RESUME && [[ -f "$WORKSPACE/.phase0.complete" ]]; then
    log "Resuming: Phase 0 complete marker found, skipping sizing."
    skip_phase0=true
  fi
  if ! $skip_phase0; then
    run_phase0
  fi

  # Phase 0 may have switched to single-agent mode
  if $SINGLE_AGENT; then
    run_single_agent
    local end_time
    end_time="$(date +%s)"
    local elapsed=$(( end_time - start_time ))
    log "═══ COMPLETE (single-agent via Phase 0) ═══"
    log "Total time: ${elapsed}s"
    log "Output: $OUTPUT_PATH"
    echo ""
    echo "✓ Swarm complete (single-agent via Phase 0) in ${elapsed}s"
    echo "  Output: $OUTPUT_PATH"
    return
  fi

  # Determine which phases to run
  local skip_phase1=false
  local skip_phase2=false
  local skip_phase3=false

  if $RESUME; then
    if [[ -f "$WORKSPACE/.phase1.complete" ]]; then
      log "Resuming: Phase 1 complete marker found, skipping negotiation."
      skip_phase1=true
    fi
    if [[ -f "$WORKSPACE/.phase2.complete" ]]; then
      log "Resuming: Phase 2 complete marker found, skipping deliberation."
      skip_phase2=true
    fi
    if [[ -f "$WORKSPACE/.phase3.complete" ]]; then
      log "Resuming: Phase 3 complete marker found, skipping synthesis."
      skip_phase3=true
    fi
  fi

  if ! $skip_phase1; then
    run_phase1
  fi

  # Validate personas before Phase 2
  if ! $DRY_RUN && ! $skip_phase2; then
    validate_personas
  fi

  if ! $skip_phase2; then
    run_phase2
  fi

  if ! $NO_SYNTHESIS && ! $skip_phase3; then
    run_phase3
  fi

  local end_time
  end_time="$(date +%s)"
  local elapsed=$(( end_time - start_time ))

  log "═══ COMPLETE ═══"
  log "Total time: ${elapsed}s"
  log "Tokens used: ~$TOKENS_USED / $MAX_TOKENS budget"
  log "Messages: phase1=$(count_phase_messages phase1) phase2=$(count_phase_messages phase2) phase3=$(count_phase_messages phase3)"
  log "Output: $OUTPUT_PATH"

  echo ""
  echo "✓ Swarm complete in ${elapsed}s"
  echo "  Workspace: $WORKSPACE"
  echo "  Output:    $OUTPUT_PATH"
  echo "  Tokens:    ~$TOKENS_USED / $MAX_TOKENS budget"
  echo "  Messages:  $(count_phase_messages phase1) negotiation + $(count_phase_messages phase2) deliberation + $(count_phase_messages phase3) synthesis"

  # Post-run rating
  if $RATE_RUN && ! $DRY_RUN; then
    run_rating
  fi
}

main "$@"
