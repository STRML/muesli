# omp

The plugin's extension draws the board above the editor and updates it with the model set as `@smol`. If that model fails, the chat's own model does the update.

| Command | Does |
|---|---|
| `/call-board [what the call is about]` | open the board |
| `/call-board asked 2` | mark question 2 asked, or undo it |
| `/call-board all` | print the whole board in the transcript |
| `/call-board hide` | take it off screen; `/call-board` brings it back |

You have `open_call_board` and `update_call_board`. Hiding the board does not stop its updates. Ending the session does.
