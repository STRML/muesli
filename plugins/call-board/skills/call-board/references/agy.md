# Antigravity

The plugin's local server puts the board in the side pane and updates it through `agy -p`. Each update takes longer here than in other harnesses, about 30 seconds.

Antigravity saves every `agy -p` run, so each update leaves a conversation that holds that part of the transcript. Tell the user this the first time you open a board for them. They can review and delete those with `agy conversations list --sort age --limit 0` and `agy conversations clean <id>`.

1. Call `open_call_board`. The board opens in the side pane. The user can also pick **Call board** from the pane's **+** menu.
2. Edit it with `update_call_board`.

The user clicks a question to mark it asked. Updates stop about a minute after the pane is closed, so tell the user to keep it open.

The terminal UI has no side pane. There, use `terminal.md` with `--model-cli agy`.
