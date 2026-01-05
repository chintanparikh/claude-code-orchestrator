# Autonomous Claude Orchestrator

Transforms Claude Code from interactive assistant to autonomous software factory.

## Quick Start

```bash
cd orchestrator
bundle install

# Run orchestration (creates a new instance automatically)
bundle exec bin/orchestrate run
```

## How It Works

The orchestrator automatically:
1. Creates an isolated instance with its own git worktree
2. Analyzes your codebase and interviews you about requirements
3. Decomposes your goal into features with a dependency DAG
4. Generates detailed specs for each feature
5. Outputs `CLAUDE_ACTION_REQUIRED` markers that tell Claude Code to:
   - Ask interview questions interactively
   - Spawn parallel Task agents for building
   - Continue the build loop until complete

## Setup

1. **Define your goal** in `../goal.txt`:
   ```
   Build a task management app with user authentication,
   project boards, and real-time updates.
   ```

2. **Add context** (optional) in `../context/`:
   - Reference docs, wireframes, examples
   - Existing code patterns to follow

3. **Set guidelines** (optional) in `../guidelines/code_quality.md`

## Commands

### Full Run (Recommended)
```bash
# Start a new instance (auto-creates worktree + isolated directories)
bundle exec bin/orchestrate run

# Resume an existing instance
bundle exec bin/orchestrate run --instance inst-20240103-143052
```

### Instance Management
```bash
# List all instances
bundle exec bin/orchestrate instances

# Check status of an instance
bundle exec bin/orchestrate status --instance inst-20240103-143052

# Merge instance branch to main (when done)
bundle exec bin/orchestrate merge inst-20240103-143052

# Remove an instance
bundle exec bin/orchestrate clean_instance inst-20240103-143052

# Remove all instances
bundle exec bin/orchestrate clean_all_instances
```

### Step-by-Step (with instances)
```bash
# Setup only
bundle exec bin/orchestrate setup --instance inst-xxx

# Execute build phase
bundle exec bin/orchestrate build --instance inst-xxx

# Mark a layer complete
bundle exec bin/orchestrate mark_complete feature_id layer_idx --instance inst-xxx

# Resume interrupted build
bundle exec bin/orchestrate resume --instance inst-xxx
```

### Other Commands
```bash
# Run QA only
bundle exec bin/orchestrate qa

# Clean all state (legacy, non-instance mode)
bundle exec bin/orchestrate clean

# Analyze existing codebase
bundle exec bin/orchestrate analyze --json
```

## Multi-Instance Parallel Execution

Each `orchestrator run` creates a new isolated instance with:
- **Own git worktree** - separate branch (`instance-{id}`) for changes
- **Own memory directory** - `memory/{instance_id}/` for state, specs
- **Own logs directory** - `logs/{instance_id}/` for execution logs

This allows running multiple orchestrations in parallel on the same codebase:

```bash
# Terminal 1
bundle exec bin/orchestrate run
# Creates inst-20240103-143052, works on branch instance-inst-20240103-143052

# Terminal 2 (simultaneously)
bundle exec bin/orchestrate run
# Creates inst-20240103-143105, works on branch instance-inst-20240103-143105
```

When done, merge your preferred instance:
```bash
bundle exec bin/orchestrate merge inst-20240103-143052
```

## Automated Flow with Claude Code

The orchestrator outputs `CLAUDE_ACTION_REQUIRED` markers that Claude Code acts on:

1. **Interview Phase**: Outputs questions → Claude asks user → saves answers → resumes
2. **Build Phase**: Outputs ready layers → Claude spawns Task agents in parallel → marks complete → loops

Example flow:
```
User: orchestrator run
  → Creates instance, runs setup
  → CLAUDE_ACTION_REQUIRED: Ask interview questions

Claude: Asks questions via AskUserQuestion tool, saves answers
Claude: orchestrator run --instance inst-xxx
  → CLAUDE_ACTION_REQUIRED: Spawn 3 Task agents in parallel

Claude: Spawns all 3 Task agents in ONE message
Claude: Waits for completion, marks each done
Claude: orchestrator run --instance inst-xxx
  → CLAUDE_ACTION_REQUIRED: Spawn next batch...

(repeats until complete)

Claude: orchestrator run --instance inst-xxx
  → CLAUDE_ACTION_REQUIRED: Build complete!
```

## Options

```bash
-w, --workspace PATH    # Target workspace (default: ../workspace/mortgages)
-v, --verbose           # Enable verbose output
--instance ID           # Use specific instance
--base-branch BRANCH    # Base branch for new worktree (default: main)
--skip-interview        # Skip interview phase
--skip-specs            # Skip spec generation
--qa-mode MODE          # explore | mcp | static
--qa-url URL            # Base URL for QA (default: http://localhost:3000)
```

## Environment Variables

```bash
# Model selection
CLAUDE_MODEL=opus              # Default model
PLANNING_MODEL=opus            # For decomposition/specs
CODING_MODEL=sonnet            # For layer building
USE_HYBRID_CODING=true         # Opus plans, Sonnet implements

# Parallelism
MAX_PARALLEL=3                 # Max concurrent features

# Adversarial agents (all enabled by default)
ENABLE_LAYER_CRITIC=true       # Review each layer
ENABLE_RED_TEAM=true           # Security analysis per feature
ENABLE_SPEC_CRITIC=true        # Review specs before build
ENABLE_ARCHITECTURE_SKEPTIC=true  # Review decomposition

# Auto-fix behavior
LAYER_CRITIC_RETRY_ON_REJECT=true
SPEC_CRITIC_AUTO_IMPROVE=true
RED_TEAM_BLOCK_ON_CRITICAL=true
ARCHITECTURE_SKEPTIC_MAX_ITERATIONS=2
```

## Directory Structure

```
autonomous-claude/
├── goal.txt                    # Your high-level goal
├── context/                    # Reference materials
├── guidelines/                 # Code quality rules
├── instances.json              # Instance registry
├── memory/
│   ├── inst-xxx/               # Instance-specific state
│   │   ├── state.json
│   │   ├── features.json
│   │   ├── spec.md
│   │   ├── feature_specs/
│   │   └── interview_*.json
│   └── inst-yyy/               # Another instance
├── logs/
│   ├── inst-xxx/               # Instance-specific logs
│   └── inst-yyy/
├── workspace/
│   ├── mortgages/              # Main repo (on main branch)
│   ├── mortgages-inst-xxx/     # Worktree (on instance-inst-xxx branch)
│   └── mortgages-inst-yyy/     # Worktree (on instance-inst-yyy branch)
└── orchestrator/               # This tool
```

## Execution Flow

```
goal.txt
    ↓
┌─────────────────────────────────────────────────┐
│ 1. Create Instance - Worktree + isolated dirs   │
│ 2. Analyze        - Understand existing code    │
│ 3. Interview      - Clarify requirements        │
│    └─► CLAUDE_ACTION_REQUIRED (ask user)        │
│ 4. Decompose      - Break into features + DAG   │
│    └─► Architecture Skeptic reviews             │
│ 5. Generate Specs - Detailed specs per feature  │
│    └─► Spec Critic reviews                      │
│ 6. Build Layers   - Parallel Task agents        │
│    └─► CLAUDE_ACTION_REQUIRED (spawn agents)    │
│    └─► Layer Critic reviews each layer          │
│    └─► Red Team reviews each feature            │
│ 7. QA             - Automated testing           │
└─────────────────────────────────────────────────┘
    ↓
  Done → Merge instance branch if desired
```

## Instance Statuses

| Status | Meaning |
|--------|---------|
| `created` | Instance just created |
| `running` | Orchestration in progress |
| `setup_incomplete` | Waiting for interview answers |
| `building` | Parallel build in progress |
| `completed` | All layers built successfully |
| `failed` | Build failed |
| `deadlock` | Dependency cycle detected |
| `merged` | Branch merged to main |

## Adversarial Agents

| Agent | When | Purpose |
|-------|------|---------|
| Architecture Skeptic | After decomposition | Catch missing features, bad dependencies |
| Spec Critic | After spec generation | Ensure specs are complete & testable |
| Layer Critic | After each layer | Find bugs before moving on |
| Red Team | After each feature | Security vulnerability scan |

## Tips

- Start with a clear, specific goal
- Add example code in `context/` for consistent style
- Use `--verbose` to see detailed progress
- Run `instances` to see all parallel orchestrations
- Each instance works on its own branch - safe to experiment
- Use `merge` only when satisfied with an instance's changes
- Check `memory/{instance}/features.json` to see decomposition
- Check `memory/{instance}/feature_specs/` for detailed specs
