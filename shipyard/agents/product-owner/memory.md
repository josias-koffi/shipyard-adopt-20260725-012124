<!-- generated-by: /init-project -->
<!-- vars: ROLE_TITLE, STACK, ARCHITECTURE_STYLE, TODAY_ISO -->
---
tags: [agent/memory, agent/product-owner]
agent: "[[agents/product-owner/agent]]"
parent: "[[_README]]"
---
# Memory — Product Owner

> Append-only journal. Most recent entry at the bottom.
> Every agent action writes here per the memory protocol in CLAUDE.md.
> **Compaction**: when entries exceed 20, collapse the oldest (keeping the last 10) into a `## Compacted summary — <date-range>` block at the top.

## Entry format
Each entry MUST include wikilinks back to the triggering context so a graph traversal recovers the full history:
```
## YYYY-MM-DD — <task-id or short title>
- **Context**: [[sprints/sprint-NNN#US-XXX]] · [[workflows/runs/<run-id>]] · stage [[workflows/runs/<run-id>/NN-<agent>]]
- **Did**: <what was done>
- **Why**: <reason>
- **Learned**: <insight>
- **Refactor debt cleared**: <touched file(s) + short summary>   <!-- omit if none -->
- **Open**: <unresolved questions, link to [[decisions/ADR-...]] or [[spikes/SPIKE-...]] if applicable>
```

## 2026-07-25 — init
- **Context**: project bootstrap (no sprint yet)
- **Did**: Initialised agent definition and empty memory.
- **Why**: Project bootstrap.
- **Learned**: Stack detected as Node.js. Architecture: single-module library (src/index.js).
- **Open**: See `.project/state.json > clarifications_pending`.
