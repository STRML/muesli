# Claude Code

The plugin's mod draws a pane beside the chat and updates it with Haiku through the user's own Claude sign-in.

1. The user can type `/call-board`, or `/call-board <what the call is about>`. The mod opens the pane itself, so you never see that command. If you are reading this because of it, the mod did not load: use `terminal.md`.
2. You can open it with `mcp__call-board__open_call_board`. Load its schema with ToolSearch if it is deferred.
3. Edit it with `mcp__call-board__update_call_board`.

The user clicks a question to mark it asked, and clicks again to undo.

The pane sits beside the chat only in the fullscreen view and a wide enough terminal. If the user sees a short box above the prompt, tell them to run `/tui fullscreen`, then `/call-board` again. Closing the pane stops updates; opening it again catches up on what was said meanwhile. If they cannot see it, ask them to widen the window and run `/call-board` again.

If neither tool exists, the installed Claude Code does not load mods. Use `terminal.md`.
