# Codex app

The plugin's local server puts the board in the conversation's side panel and updates it through `codex exec`.

1. Call `open_call_board`. The board appears with the result, and the user can also open **Call board** from the side panel.
2. Edit it with `update_call_board`.

The user clicks a question to mark it asked. Updates stop about a minute after the panel is closed, so tell the user to keep it open.

If the panel stays empty or the app shows only text, use `terminal.md` with `--model-cli codex`.
