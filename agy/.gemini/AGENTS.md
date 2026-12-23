Run once at session start: `if [[ -n ${HC_TERMINAL_ID:-} ]] && hc get "$HC_TERMINAL_ID" &>/dev/null; then hc --skill; else echo 'Herdr Core not detected'; fi`.

Use `playwright-cli` for browser tasks.

Work in the main session by default and make edits there when possible. Use subagents only when they help and choose their models and thinking levels deliberately. Run as many read-only subagents in parallel as needed but assign edits to at most one subagent at a time.
