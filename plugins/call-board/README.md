# Call board

A live board for the call that [Muesli](https://muesli.works) is recording. It sits beside your agent's chat and lists what to ask, what was answered, the topics, and the agenda.

```
Weekly supplier call, updated 10:42, live
Now: Delivery dates

ASK: HIGH PRIORITY (1)
● 1. Flour price: Is the nine percent increase fixed for the year?

ASK: LOW PRIORITY (1)
○ 2. Packaging: Who pays for returned crates?

ANSWERED (1)
✓ Minimum order: Forty bags, down from sixty.
```

## Install

You need a Muesli build that includes `muesli-cli meetings live`. MuesliDev from [STRML/muesli](https://github.com/STRML/muesli) has it. Codex, Antigravity, and the terminal board also need Node 20 or later.

| Harness | Where the board shows | Install |
|---|---|---|
| Claude Code | Pane beside the chat | `claude plugin marketplace add STRML/muesli --sparse .claude-plugin plugins/call-board`<br>`claude plugin install call-board@muesli` |
| omp | Above the editor | `omp plugin marketplace add STRML/muesli`<br>`omp plugin install call-board@muesli` |
| Codex | Side panel in the app, split pane with the CLI | `codex plugin marketplace add STRML/muesli --sparse .agents/plugins --sparse plugins/call-board`<br>`codex plugin add call-board@muesli` |
| Antigravity | Side pane in the app, split pane with the CLI | `agy plugin install <checkout>/plugins/call-board` |
| Anything else | The terminal you run it in | `node <checkout>/plugins/call-board/bin/call-board.mjs` |

If you already added the `muesli` marketplace from another repository, remove it first. The two share a name.

## Use

1. Start a recording in Muesli.
2. Type `/call-board`. In Codex, type `$call-board`.
3. To give the board background, add it to the command: `/call-board supplier renewal, I need the price locked`.
4. When you have asked a question, click it. On a text board, use its number.

## Privacy

- Muesli's transcript is read only after you open the board, and only for the meeting that is recording then.
- While the board is open, new transcript goes to the model provider your harness uses. When nobody speaks, nothing is sent.
- A meeting or folder marked private in Muesli is refused. If you mark the meeting private during the call, updates stop and its board is hidden.
- Antigravity keeps each update as a saved conversation, transcript included. To remove them, use `agy conversations clean`. The other harnesses keep no record of updates.
- The model that reads the transcript gets no tools that can change files, run commands, or send anything.
- Boards are saved in `~/.cache/muesli-call-board`, which only your account can read. To clear them, delete that folder.

## Code map

```
core/board.mjs    the board, its changes, the prompt     → used by every harness
core/engine.mjs   follows one meeting, writes the file   → used by every harness
core/text.mjs     the board as text                      → omp, terminal, agents
host/node.mjs     files, processes, model CLIs           → omp, Codex, agy, terminal
claude/           Claude Code mod
omp/              omp extension
mcp/              MCP App for the Codex and Antigravity apps
bin/              terminal board
skills/           router skill, one reference per harness
```

When two sessions open the same meeting, they share one board and only one of them calls the model.

| Variable | Meaning |
|---|---|
| `CALL_BOARD_MODEL` | Model for the Codex, Antigravity, and terminal boards. The default is the CLI's own, or Haiku for `claude`. |
| `MUESLI_CLI` | Path of the `muesli-cli` to use. |
| `MUESLI_CALL_BOARD_DIR` | Folder that holds the boards. |

To run the tests, use `npm test`, and `claude plugin test .` for the Claude Code mod.
