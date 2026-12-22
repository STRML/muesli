import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import { EDIT_SCHEMA, headingOf, sections } from '../core/board.mjs'
import { createEngine } from '../core/engine.mjs'
import type { Complete, Engine } from '../core/engine.mjs'
import { boardLines } from '../core/text.mjs'
import type { Board, Item } from './types'

const PANE = 'call-board'
const PERIOD_MS = 20_000
const board = atom({ plugin: 'call-board', key: 'board' } as const, null as Board | null, { shape: 'board-1' })
const status = atom({ plugin: 'call-board', key: 'status' } as const, 'off', { shape: 'status-1' })

let engine: Engine | undefined

const completeWith = ($: EngineInterface): Complete => async ({ system, prompt, schema }) => {
  const reply = await $.model.complete({ model: 'haiku', system, prompt, schema, maxTokens: 2000, timeoutMs: 30_000 })
  if (!reply.isAnswered) throw new Error(reply.reason)
  return reply.text
}

const start = async ($: EngineInterface): Promise<Engine> => {
  const home = (await $.env.get('HOME')) ?? ''
  const cli = await $.env.get('MUESLI_CLI')
  const dir = await $.env.get('MUESLI_CALL_BOARD_DIR')
  return createEngine({
    id: `claude-${Math.random().toString(36).slice(2)}`,
    io: {
      home,
      env: { cli, dir },
      run: (argv: string[]) => $.process.run(argv),
      read: (path: string) => $.fs.read(path),
      write: async (path: string, text: string) => void (await $.fs.write(path, text)),
    },
    complete: completeWith($),
  })
}

const show = async ($: EngineInterface, next: Board | null) => {
  const text = engine?.status ?? 'off'
  await update($, board, () => next)
  await update($, status, () => text)
}

const open = async ($: EngineInterface, edit?: object) => {
  engine ??= await start($)
  const opened = await engine.open(edit)
  await show($, opened)
  await $.ui.open({ id: PANE, title: 'Call board' })
  return opened
}

// Closing the pane is how the user says stop, so nothing more is sent until they open it again.
const isPaneOpen = async ($: EngineInterface) => (await $.ui.panes()).some(pane => pane.id === PANE)

const asText = (b: Board) => boardLines(b, engine?.status ?? 'off', { ids: true }).join('\n')
/** Redraws after a refusal, because the reason can be that the board on screen has to be hidden, and returns the reason. */
const refuse = async ($: EngineInterface, error: unknown) => {
  if (engine?.isOpen) await show($, await engine.board())
  return error instanceof Error ? error.message : String(error)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    await $.tool.register({
      name: 'open_call_board',
      description: 'Open the live call board for the meeting Muesli is recording now, optionally with a title, background and starting questions. The call transcript is then sent to a Claude model every 20 seconds, so call this only when the user asks for the board.',
      inputSchema: EDIT_SCHEMA,
    })
    await $.tool.register({
      name: 'update_call_board',
      description: 'Change the open call board: add, answer, reprioritize or drop questions, track topics, edit the agenda, or give the live updater background. Returns the board.',
      inputSchema: EDIT_SCHEMA,
    })
    $.clock.every(PERIOD_MS, async () => {
      if (!engine?.isOpen || !(await isPaneOpen($))) return
      await engine.tick()
      await show($, await engine.board())
    })
    return next(e)
  })

  // The plugin's skill owns the name /call-board. Answering it here opens the pane without a model turn.
  on('command.run', { command: 'call-board:call-board' }, async ($, e) => {
    try {
      const context = e.args.trim()
      const opened = await open($, context ? { context } : undefined)
      return { text: `Call board ${opened.key} opened. Click a question once you have asked it. Tell Claude the agenda or your goals to add them.` }
    } catch (error) {
      return { text: await refuse($, error) }
    }
  })

  on('tool.run', { tool: 'mcp__call-board__open_call_board' }, async ($, e) => {
    try {
      return { result: asText(await open($, e)) }
    } catch (error) {
      return { deny: await refuse($, error) }
    }
  })

  on('tool.run', { tool: 'mcp__call-board__update_call_board' }, async ($, e) => {
    if (!engine?.isOpen) return { deny: 'The call board is not open. Open it first.' }
    try {
      const next = await engine.update(e)
      await show($, next)
      return { result: asText(next) }
    } catch (error) {
      return { deny: await refuse($, error) }
    }
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const { Box, Text, Button } = $.ui.resolve(e)
    const b = await read($, board)
    const live = await read($, status)
    if (!b) return <Text dimColor>{live === 'off' ? 'No call is open. Run /call-board during a Muesli recording.' : live}</Text>

    const toggle = async (id: string) => {
      if (!engine?.isOpen) return
      try {
        await show($, await engine.toggle(b.key, id))
      } catch (error) {
        await refuse($, error)
      }
    }
    const words = (item: Item, mark: string, isDim: boolean) => (
      <Text dimColor={isDim}>
        {mark} <Text weight="bold">{item.topic}</Text>{item.topic && item.text ? ': ' : ''}{item.text}
      </Text>
    )
    const shown = sections(b)
    return (
      <Box flexDirection="column" gap={1}>
        <Box flexDirection="column">
          <Text dimColor>{headingOf(b, live)}</Text>
          {b.now !== '' && <Text>Now: {b.now}</Text>}
        </Box>
        {shown.length === 0 && <Text dimColor>Listening. Questions and answers show up here.</Text>}
        {shown.map(s => (
          <Box key={s.key} flexDirection="column">
            <Text weight="bold" color={s.key === 'high' ? 'warning' : undefined}>{s.title} ({s.items.length})</Text>
            {s.items.map((item: Item) =>
              s.canToggle ? (
                <Button key={item.id} plain onPress={() => toggle(item.id)}>{words(item, s.mark, s.key === 'asked')}</Button>
              ) : (
                words(item, s.mark, false)
              ),
            )}
          </Box>
        ))}
      </Box>
    )
  })
}
