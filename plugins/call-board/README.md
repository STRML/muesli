# Call board

A live board for the call you are recording. It sits beside your agent's chat and lists what to ask, what was answered, the topics, and the agenda.

> [!IMPORTANT]
> **This works only with the [STRML/muesli](https://github.com/STRML/muesli) fork.** The board reads the call through `muesli-cli meetings live`, a command that the official Muesli app doesn't have. Installing or updating the official app won't add it. [Build MuesliDev from the fork](#1-build-mueslidev-from-this-fork) first, and record your calls in MuesliDev.

![The board open beside a Claude Code chat, filling in as a supplier call goes on](../../docs/screenshots/call-board/claude-code.gif)

The recordings on this page show a made-up call, sped up.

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

### 1. Build MuesliDev from this fork

You need an Apple Silicon Mac, [Homebrew](https://brew.sh), and the [Xcode version listed in the main README](../../README.md#install).

```sh
brew install cmake xcodegen
git clone https://github.com/STRML/muesli.git
cd muesli
./scripts/build_localvqe.sh
MUESLI_SKIP_SIGN=1 ./scripts/dev-test.sh
```

This installs `MuesliDev.app`. It has its own settings and recordings, so it can sit next to the official app.

### 2. Install the plugin

Codex, Antigravity, and the terminal board also need Node 20 or later. `<checkout>` is the folder you cloned above.

| Harness | Where the board shows | Install |
|---|---|---|
| Claude Code | Pane beside the chat, in fullscreen view | `claude plugin marketplace add STRML/muesli --sparse .claude-plugin plugins/call-board`<br>`claude plugin install call-board@muesli` |
| omp | Above the editor | `omp plugin marketplace add STRML/muesli`<br>`omp plugin install call-board@muesli` |
| Codex | Side panel in the app, split pane with the CLI | `codex plugin marketplace add STRML/muesli --sparse .agents/plugins --sparse plugins/call-board`<br>`codex plugin add call-board@muesli` |
| Antigravity | Side pane in the app, split pane with the CLI | `agy plugin install <checkout>/plugins/call-board` |
| Anything else | The terminal you run it in | Nothing to install. See [Any terminal](#any-terminal) |

Start a new session after you install it.

If you already added the `muesli` marketplace from another repository, remove it first. The two share a name.

## Use it

```
start recording in MuesliDev ─▶ open the board ─▶ talk ─▶ mark questions as you ask them
                                /call-board               the rest updates itself
```

The board checks for new speech every 20 seconds. The update then takes as long as your model does, often a few seconds and about 30 in Antigravity. Add background when you open it, and the questions get better: who is on the call, what you want from it, and how names are spelled.

### Claude Code

```
/call-board supplier renewal, I need the price locked
```

A pane opens beside the chat. Click a question once you have asked it, and click it again to undo.

The side pane needs Claude Code's fullscreen view and a wide window. If the board shows as a short box above the prompt, run `/tui fullscreen`, then `/call-board` again. A narrow window can cause this too, or hide the board: widen it.

To stop updates, close the pane. `/call-board` opens it again and catches up on what was said meanwhile.

### omp

The board sits above the editor. Questions are numbered.

![The board above the omp editor, with a question being marked asked](../../docs/screenshots/call-board/omp.gif)

| Type | To |
|---|---|
| `/call-board supplier renewal` | open the board, with background |
| `/call-board asked 2` | mark question 2 asked. It moves to **Asked**, and the numbers can change: to undo it, use the number it has now |
| `/call-board all` | print the whole board in the chat |
| `/call-board hide` | take it off screen while it keeps updating. `/call-board` brings it back |

Updates use the model set as `@smol`. If that model isn't set up or doesn't finish its reply, the chat's own model is used.

### Codex

```
$call-board supplier renewal, I need the price locked
```

- **App:** the board opens in the side panel. Click a question to mark it asked. Keep the panel open: about a minute after you close it, updates stop.
- **CLI:** there is no side panel, so Codex opens the [terminal board](#any-terminal) in a tmux or cmux split, or gives you the command to run in a second window.

![The board panel, with a question being marked asked](../../docs/screenshots/call-board/app-panel.gif)

This is the panel that the Codex and Antigravity apps load, recorded in a browser.

### Antigravity

```
/call-board supplier renewal, I need the price locked
```

- **App:** the board opens in the side pane. You can also pick **Call board** from the pane's **+** menu. Click a question to mark it asked, and keep the pane open. Each update takes about 30 seconds.
- **CLI:** the same [terminal board](#any-terminal) as Codex.

### Any terminal

This works with any agent, or with none. It needs one of `claude`, `codex`, `agy` or `omp` installed and signed in to do the updates. `--model-cli` picks which one does this board's updates. Without it, the board uses the first one it finds, in the order `codex`, `agy`, `claude`, `omp`.

```sh
node <checkout>/plugins/call-board/bin/call-board.mjs --model-cli claude --context 'supplier renewal'
```

![The board running in a plain terminal](../../docs/screenshots/call-board/terminal.gif)

Type a question's number and press Enter to mark it asked. It moves to **Asked**, and the numbers can change: to undo it, enter the number it has now. Type `q` and press Enter to quit. `--help` lists the other options.

### Change the board by asking

In any harness, tell your agent what to change:

- "Add to the agenda: delivery dates, then packaging."
- "Make the price question high priority."
- "They answered the crates one: they pay."
- "Her name is spelled Maren."

## If something looks wrong

| You see | Do this |
|---|---|
| `MuesliDev did not answer.` | If you have only the official Muesli, or none, [build MuesliDev](#1-build-mueslidev-from-this-fork). If you have MuesliDev, open it once so it creates its database. If you set `MUESLI_CLI`, check that path. |
| `No meeting is recording in Muesli right now.` | Start the recording in MuesliDev, then open the board again. A recording in the official app is not seen. |
| `The current meeting is private in Muesli` | Nothing. Private meetings are always refused. |
| `paused, meeting is private` | The meeting was marked private during the call. The board stays hidden while it is private. |
| `retrying (...)` | The last update failed, and the reason is in the brackets. The board tries again by itself. |
| `live, updated by another session` | Nothing. Another session is updating this board. If that session has closed, this one takes over within about two minutes. |
| `/call-board` is not found | Start a new session. Plugins load when a session starts. |

## Privacy

- Muesli's transcript is read only after you open the board, and only for the meeting that is recording then, or one that just ended and is still processing.
- What is sent: every update sends your background, the board, and transcript. The first one covers the call so far, including what was said before you opened the board; a long call is caught up over several updates. Later ones send the new lines and up to 12 earlier ones. A failed update is sent again. When there is nothing new, nothing is sent.
- Where it goes depends on where the board is open:

  | Board | Updates run through |
  |---|---|
  | Claude Code | Haiku, with your Claude Code sign-in |
  | omp | your `@smol` model, or the chat's model if that one isn't set up or doesn't finish its reply |
  | Codex app | `codex exec` |
  | Antigravity app | `agy -p` |
  | Terminal | the CLI you pick with `--model-cli` |

  Wherever `codex exec` is used, it ignores your Codex config, so a custom provider set there is not used.

  If you open the same meeting in two harnesses, either one can do the updates, so the call can go to both providers.
- To stop: close the pane in Claude Code, end the session in omp (`/call-board hide` does not stop updates), close the panel in the Codex or Antigravity app, or type `q` and press Enter in the terminal board. In the two apps, and when Codex or Antigravity opened the terminal board for you, updates can go on for about a minute after that. An update already on its way still finishes.
- A meeting or folder marked private in Muesli is refused. If you mark the meeting private during the call, updates stop and its board is hidden. If you remove the mark while the call is live, updates start again and can include what was said while it was private.
- Antigravity keeps each update as a saved conversation, transcript included. To remove them, find their ids with `agy conversations list --sort age --limit 0`, then run `agy conversations clean <id>`. The other harnesses keep no record of updates.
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

When two sessions open the same meeting, they share one board, and one of them at a time calls the model.

| Variable | Meaning |
|---|---|
| `CALL_BOARD_MODEL` | Model for the Codex, Antigravity, and terminal boards. The default is the CLI's own, Haiku for `claude`, or `@smol` for `omp`. |
| `MUESLI_CLI` | Path of the `muesli-cli` to use. |
| `MUESLI_CALL_BOARD_DIR` | Folder that holds the boards. |

To run the tests, use `npm test`, and `claude plugin test .` for the Claude Code mod.
