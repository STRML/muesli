# Any terminal

`bin/call-board.mjs` in this plugin draws the board in a terminal pane. It is two folders up from this skill's folder: `<skill folder>/../../bin/call-board.mjs`. Resolve that to an absolute path first.

1. If a tool already opened a board, run `node <path> show --board <id>` with the id from its result. Otherwise run `node <path> show`. It starts the board for the call that is recording and prints it. The first line is the board's id. Check that the title is the call the user means.
2. Put it beside the chat, using the first of these that fits:

   | The terminal is | Run |
   |---|---|
   | tmux (`$TMUX` is set) | `tmux split-window -h -d 'node <path> watch --board <id>'` |
   | cmux (`$CMUX_WORKSPACE_ID` is set) | `cmux new-split right --focus false --command 'node <path> watch --board <id>'` |
   | anything else | give the user `node <path> watch --board <id>` to run in a second window |

   Add `--model-cli codex` (or `agy`, `claude`, `omp`) to match the harness you are in, and `--context '<what the call is about>'` if you know it. Quote the context for the shell.
3. Read it with `node <path> show --board <id>`.
4. Edit it by sending JSON on stdin: `node <path> update`. It refuses if another call has started since. The shape is
   `{"board": "<id>", "title": "...", "context": "...", "changes": [{"op": "ask", "id": "price", "topic": "Price", "text": "Until when?", "priority": "high"}]}`.

The user types a question's number and Enter to mark it asked, and `q` and Enter to quit. If a tool opened the board first, updates can go on for about a minute after that. Do not run `watch` in your own shell tool: it never exits.
