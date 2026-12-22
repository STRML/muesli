# Any terminal

`bin/call-board.mjs` in this plugin draws the board in a terminal pane. It is two folders up from this skill's folder: `<skill folder>/../../bin/call-board.mjs`. Resolve that to an absolute path first.

1. Open it beside the chat, using the first of these that fits:

   | The terminal is | Run |
   |---|---|
   | tmux (`$TMUX` is set) | `tmux split-window -h -d 'node <path> watch'` |
   | cmux (`$CMUX_WORKSPACE_ID` is set) | `cmux new-split right --focus false --command 'node <path> watch'` |
   | anything else | give the user `node <path> watch` to run in a second window |

   Add `--model-cli codex` (or `agy`, `claude`, `omp`) to match the harness you are in, and `--context '<what the call is about>'` if you know it. Quote the context for the shell.
2. Read it with `node <path> show`. The first line is the meeting's id.
3. Edit it by sending JSON on stdin: `node <path> update --meeting <id>`. It refuses if another call has started since. The shape is
   `{"title": "...", "context": "...", "changes": [{"op": "ask", "id": "price", "topic": "Price", "text": "Until when?", "priority": "high"}]}`.

The user types a question's number and Enter to mark it asked, and `q` to quit. Do not run `watch` in your own shell tool: it never exits.
