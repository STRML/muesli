import { expect, mock, test } from 'claude-code/testing'

const MEETING = { id: 7, title: 'Bakery supplier', startTime: '2026-01-05T10:00:00Z', status: 'recording' }
const LINE = { id: 1, time: '10:00:05', speaker: 'Others', startSeconds: 0, endSeconds: 5, text: 'Flour went up' }
const REPLY = { now: 'Prices', changes: [{ op: 'ask', id: 'flour', topic: 'Flour', text: 'Until when?', priority: 'high' }] }

const host = (on: any, data: any) => {
  const files = new Map<string, string>()
  const seen = { ticks: [] as (() => Promise<void>)[], models: 0, opened: 0, panes: [] as { id: string }[], data }
  on('tool.register', (_: unknown, e: any) => ({ value: { tool: `mcp__call-board__${e.name}` } }))
  on('ui.open', (_: unknown, e: any) => (seen.opened++, (seen.panes = [{ id: e.id }]), { value: { isPlaced: true } }))
  on('ui.panes', () => ({ value: seen.panes }))
  on('env.get', (_: unknown, e: any) => ({ value: { HOME: '/h', MUESLI_CLI: '/m' }[e.name as string] }))
  on('fs.read', (_: unknown, e: any) => {
    if (!files.has(e.path)) throw new Error('missing')
    return { value: files.get(e.path) }
  })
  on('fs.write', (_: unknown, e: any) => (files.set(e.path, e.text ?? e.content), { value: undefined }))
  on('process.run', (_: unknown, e: any) => {
    const [bin, , from, to] = e.argv
    if (bin === '/bin/mv') files.set(to, files.get(from)!)
    if (bin === '/bin/ln') files.set(from, files.get(e.argv[1])!)
    const after = e.argv.includes('--after-line') ? Number(e.argv[e.argv.indexOf('--after-line') + 1]) : 0
    const now = { ...seen.data, lines: seen.data.lines.filter((l: typeof LINE) => l.id > after) }
    return { value: { exitCode: 0, stdout: bin === '/m' ? JSON.stringify({ ok: true, data: now, meta: { dbPath: '/h/muesli.db' } }) : '', stderr: '' } }
  })
  on('model.complete', () => (seen.models++, { value: { isAnswered: true, text: JSON.stringify(REPLY) } }))
  on('session.start', (_: unknown, e: any) => ({ cwd: e.cwd }))
  return seen
}
const pane = {
  plugin: 'call-board', component: 'Pane', requestId: 'call-board', surface: 'terminal',
  props: { title: 'Call board', isFocused: false, bodyColumns: 50, placement: 'dock', scroll: { offset: 0, bodyRows: 40 }, view: {} },
} as const

test('nothing is read or sent until the board is opened, then a pass fills it and a press marks a question asked', async ($, on) => {
  const clock = mock.clock(on)
  const seen = host(on, { state: 'live', meeting: MEETING, lines: [LINE] })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await clock.advance(60_000)
  expect(seen.models).toBe(0)
  expect(seen.opened).toBe(0)

  const ran = await $.command.run({ command: 'call-board:call-board', args: 'Renewal' } as never)
  const [, id] = JSON.stringify(ran).match(/Call board (\S+) opened/)!
  expect(seen.opened).toBe(1)
  await clock.advance(20_000)
  expect(seen.models).toBe(1)
  await clock.advance(60_000)
  expect(seen.models).toBe(1)

  const added = await $.tool.call({
    tool: 'mcp__call-board__update_call_board',
    board: id,
    changes: [{ op: 'agenda', id: 'dates', text: 'Delivery dates' }],
  } as never)
  expect(JSON.stringify(added)).toContain('Delivery dates')

  const ui = await $.ui.mount(pane as never)
  expect(await ui.find({ type: 'Text', text: /HIGH PRIORITY \(1\)/ })).toBeDefined()
  await ui.press({ key: 'flour' })
  expect(await ui.find({ type: 'Text', text: /HIGH PRIORITY/ })).toBeUndefined()
  expect(await ui.find({ type: 'Text', text: /^ASKED \(1\)$/ })).toBeDefined()

  seen.data = { state: 'private', lines: [] }
  await $.command.run({ command: 'call-board:call-board', args: '' } as never)
  expect(await ui.find({ type: 'Text', text: /Flour/ })).toBeUndefined()
  expect(await ui.find({ type: 'Text', text: /private/ })).toBeDefined()
  await ui.unmount()
})

test('closing the pane stops updates until the board is opened again', async ($, on) => {
  const clock = mock.clock(on)
  const seen = host(on, { state: 'live', meeting: MEETING, lines: [LINE] })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await $.command.run({ command: 'call-board:call-board', args: '' } as never)
  seen.panes = []
  await clock.advance(60_000)
  expect(seen.models).toBe(0)

  await $.command.run({ command: 'call-board:call-board', args: '' } as never)
  await clock.advance(20_000)
  expect(seen.models).toBe(1)
})

test('a private meeting opens no pane', async ($, on) => {
  const seen = host(on, { state: 'private', lines: [] })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  const ran = await $.command.run({ command: 'call-board:call-board', args: '' } as never)
  expect(JSON.stringify(ran)).toContain('private')
  expect(seen.opened).toBe(0)
})
