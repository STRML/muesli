#!/usr/bin/env node
// The board in a terminal, for any agent and for no agent at all.

import { execFileSync } from 'node:child_process'
import { createInterface } from 'node:readline'
import { parseArgs } from 'node:util'

import { numbered } from '../core/board.mjs'
import { CallBoardError, createEngine } from '../core/engine.mjs'
import { boardLines } from '../core/text.mjs'
import { cliModel, MODEL_CLI_NAMES, nodeIO } from '../host/node.mjs'

const HELP = `usage: call-board.mjs [watch|show|update] [options]

  watch    draw the board and keep it current (default). Type a question's number to mark it asked, q to quit.
  show     print the board once, with its meeting id
  update   apply an edit to the board of --meeting ID, read from stdin as JSON: {"title","context","changes":[{"op","id","topic","text","priority"}]}

  --model-cli NAME   ${MODEL_CLI_NAMES.join(', ')} (default: the first one installed)
  --meeting ID       the meeting to update, as printed by show
  --context TEXT     what this call is about
  --every SECONDS    how often to read new transcript (default 20)

CALL_BOARD_MODEL picks the model. MUESLI_CLI points at a specific muesli-cli.`

const { values, positionals } = parseArgs({
  allowPositionals: true,
  options: {
    'model-cli': { type: 'string' },
    meeting: { type: 'string' },
    context: { type: 'string' },
    every: { type: 'string', default: '20' },
    help: { type: 'boolean', short: 'h' },
  },
})
const command = positionals[0] ?? 'watch'

const isInstalled = name => {
  try {
    execFileSync('/usr/bin/which', [name], { stdio: 'ignore' })
    return true
  } catch {
    return false
  }
}
const pickModelCli = () => {
  const name = values['model-cli'] ?? MODEL_CLI_NAMES.find(isInstalled)
  if (!name) throw new CallBoardError(`Install and sign in to one of: ${MODEL_CLI_NAMES.join(', ')}.`)
  return name
}
const engineWith = complete => createEngine({ id: `terminal-${process.pid}`, io: nodeIO(), complete })
const print = board => console.log(`Meeting ${board.meeting.id}\n` + boardLines(board, '', { width: process.stdout.columns ?? 80, ids: true }).join('\n'))

async function readStdin() {
  let text = ''
  for await (const chunk of process.stdin) text += chunk
  return JSON.parse(text)
}

async function watch() {
  const period = Number(values.every) * 1000
  if (!(period >= 5000)) throw new CallBoardError('--every must be 5 or more.')
  const engine = engineWith(cliModel(pickModelCli()))
  await engine.open(values.context ? { context: values.context } : undefined)
  let shown = []
  const draw = async () => {
    const board = await engine.board()
    shown = board ? numbered(board).map(question => question.id) : []
    const width = process.stdout.columns ?? 80
    const lines = board ? boardLines(board, engine.status, { width, color: true }) : [engine.status]
    process.stdout.write(`\x1b[H\x1b[2J${lines.join('\n')}\n\n`)
  }
  const pass = async () => {
    await engine.tick()
    await draw()
  }
  await draw()
  void pass()
  setInterval(pass, period)
  setInterval(draw, 2000)
  process.stdout.on('resize', draw)
  createInterface({ input: process.stdin }).on('line', async line => {
    if (line.trim() === 'q') process.exit(0)
    const id = shown[Number(line) - 1]
    if (id) await engine.toggle(id).catch(() => {})
    await draw()
  })
}

const COMMANDS = {
  watch,
  show: async () => print(await engineWith().open()),
  update: async () => {
    // The next call can start while an agent is still working on an edit for this one.
    if (!(Number(values.meeting) > 0)) throw new CallBoardError('update needs --meeting ID. Run show to see it.')
    print(await engineWith().open(await readStdin(), Number(values.meeting)))
  },
}

try {
  if (values.help || !Object.hasOwn(COMMANDS, command)) {
    console.log(HELP)
    process.exitCode = values.help ? 0 : 2
  } else {
    await COMMANDS[command]()
  }
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error))
  process.exit(1)
}
