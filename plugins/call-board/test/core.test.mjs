import assert from 'node:assert/strict'
import { test } from 'node:test'

import { applyChanges, applyEdit, applyReply, emptyBoard, MAX_HIGH, numbered, parseReply, promptFor, sections } from '../core/board.mjs'
import { createEngine } from '../core/engine.mjs'
import { boardLines } from '../core/text.mjs'

const MEETING = { id: 7, title: 'Bakery supplier', startTime: '2026-01-05T10:00:00Z', status: 'recording' }
const line = (text, endSeconds) => ({ time: '10:00:05', speaker: 'Others', startSeconds: endSeconds - 4, endSeconds, text })
const ask = (id, priority = 'low') => ({ op: 'ask', id, topic: id, text: 'How much?', priority })

function world({ data, reply = { now: 'Prices', changes: [] }, files = new Map(), locks = new Set(), id = 'a' } = {}) {
  const w = { data, reply, files, locks, clock: 1_000_000, prompts: [], during: null }
  w.engine = createEngine({
    id,
    now: () => w.clock,
    io: {
      home: '/home/x',
      env: { cli: '/bin/muesli-cli', dir: '/boards' },
      async run(argv) {
        if (argv[0] === '/bin/mv') {
          files.set(argv[3], files.get(argv[2]))
          files.delete(argv[2])
        }
        if (argv[0] === '/bin/mkdir' && argv[1] !== '-p') {
          if (locks.has(argv[1])) return { exitCode: 1, stdout: '' }
          locks.add(argv[1])
        }
        if (argv[0] === '/bin/rmdir') locks.delete(argv[1])
        if (argv[0] !== '/bin/muesli-cli') return { exitCode: 0, stdout: '' }
        if (w.data instanceof Error) throw w.data
        const since = Number(argv[4])
        const shown = w.data.lines ? { ...w.data, lines: w.data.lines.filter(l => l.endSeconds > since) } : w.data
        return { exitCode: 0, stdout: JSON.stringify({ ok: true, data: shown }) }
      },
      async read(path) {
        if (!files.has(path)) throw new Error('missing')
        return files.get(path)
      },
      async write(path, text) { files.set(path, text) },
    },
    async complete({ prompt }) {
      w.prompts.push(prompt)
      await w.during?.()
      if (w.reply instanceof Error) throw w.reply
      return typeof w.reply === 'string' ? w.reply : JSON.stringify(w.reply)
    },
  })
  return w
}
const liveData = (...lines) => ({ state: 'live', meeting: MEETING, lines })

test('no meeting, a private meeting and a missing CLI each refuse with their reason and write nothing', async () => {
  for (const [data, reason] of [
    [{ state: 'none', lines: [] }, /No meeting is recording/],
    [{ state: 'private', lines: [] }, /private/],
    [new Error('ENOENT'), /Update Muesli/],
  ]) {
    const w = world({ data })
    await assert.rejects(w.engine.open(), reason)
    assert.equal(w.files.size, 0)
    assert.equal(w.engine.isOpen, false)
  }
})

test('new transcript becomes board changes, and quiet time costs no model call', async () => {
  const w = world({ data: liveData(line('Flour went up nine percent', 12)), reply: { now: 'Prices', changes: [ask('flour', 'high')] } })
  await w.engine.open({ context: 'Renewal call' })
  assert.equal(await w.engine.tick(), 'live')
  const board = await w.engine.board()
  assert.equal(board.now, 'Prices')
  assert.equal(board.through, 12)
  assert.equal(board.questions[0].priority, 'high')
  assert.match(w.prompts[0], /Renewal call/)
  assert.match(w.prompts[0], /Flour went up/)
  await w.engine.tick()
  assert.equal(w.prompts.length, 1)
})

test('a model error or bad JSON keeps the board and reads the same lines again', async () => {
  const w = world({ data: liveData(line('hello', 12)), reply: new Error('rate limited') })
  await w.engine.open()
  assert.match(await w.engine.tick(), /retrying \(rate limited\)/)
  w.reply = 'sorry, no'
  assert.match(await w.engine.tick(), /retrying/)
  assert.equal((await w.engine.board()).through, 0)
  w.reply = { now: 'Greeting', changes: [] }
  assert.equal(await w.engine.tick(), 'live')
  assert.equal((await w.engine.board()).through, 12)
})

test('a question marked asked while the model is thinking stays asked', async () => {
  const w = world({ data: liveData(line('hello', 12)) })
  await w.engine.open({ changes: [ask('q1')] })
  w.during = () => w.engine.toggle('q1')
  await w.engine.tick()
  assert.equal((await w.engine.board()).questions[0].asked, true)
})

test('a different meeting is never read into this board', async () => {
  const w = world({ data: liveData(line('first call', 12)) })
  await w.engine.open()
  await w.engine.tick()
  w.data = { state: 'live', meeting: { ...MEETING, id: 8 }, lines: [line('other call', 40)] }
  assert.equal(await w.engine.tick(), 'call ended')
  assert.equal(w.prompts.length, 1)
})

test('a meeting marked private midway stops the updates', async () => {
  const w = world({ data: liveData(line('hello', 12)) })
  await w.engine.open()
  w.data = { state: 'private', lines: [] }
  assert.match(await w.engine.tick(), /private/)
  assert.equal(w.prompts.length, 0)
})

test('a meeting marked private midway hides its board and refuses edits', async () => {
  const w = world({ data: liveData(line('Flour', 12)), reply: { now: 'Prices', changes: [ask('flour')] } })
  await w.engine.open()
  await w.engine.tick()
  w.data = { state: 'private', lines: [] }
  await assert.rejects(w.engine.update({ changes: [{ op: 'drop', id: 'flour' }] }), /private/)
  assert.equal(await w.engine.board(), null)
  await assert.rejects(w.engine.toggle('flour'), /private/)
})

test('a reply that arrives after another meeting is opened stays out of that board', async () => {
  const w = world({ data: liveData(line('Flour', 500)), reply: { now: 'Prices', changes: [ask('flour')] } })
  await w.engine.open()
  w.during = async () => {
    w.data = { ...liveData(), meeting: { ...MEETING, id: 8, title: 'Oven repair' } }
    await w.engine.open()
  }
  await w.engine.tick()
  const board = await w.engine.board()
  assert.equal(board.title, 'Oven repair')
  assert.deepEqual([board.through, board.questions.length], [0, 0])
})

test('a reply does not undo what the person changed while it ran', async () => {
  const w = world({ data: liveData(line('Flour', 12)) })
  await w.engine.open({ changes: [ask('dropped'), ask('lowered', 'high'), ask('asked')] })
  w.reply = { now: 'Prices', changes: [ask('dropped'), { op: 'priority', id: 'lowered', priority: 'high' }, { op: 'answer', id: 'asked', text: 'Nine percent' }] }
  w.during = async () => {
    await w.engine.update({ changes: [{ op: 'drop', id: 'dropped' }, { op: 'priority', id: 'lowered', priority: 'low' }] })
    await w.engine.toggle('asked')
  }
  await w.engine.tick()
  const board = await w.engine.board()
  assert.deepEqual(board.questions.map(q => [q.id, q.priority]), [['lowered', 'low']])
  assert.equal(board.answered[0].id, 'asked')
})

test('two sessions that start together make one model call, and a lock left by a crash is cleared', async () => {
  const files = new Map()
  const locks = new Set()
  const data = liveData(line('Flour', 12))
  const [a, b] = ['a', 'b'].map(id => world({ data, files, locks, id }))
  await a.engine.open()
  await b.engine.open()
  await Promise.all([a.engine.tick(), b.engine.tick()])
  assert.equal(a.prompts.length + b.prompts.length, 1)
  locks.add('/boards/7-20260105100000.json.lock')
  await a.engine.update({ title: 'Renewal' })
  assert.equal((await b.engine.board()).title, 'Renewal')
})

test('two sessions on one meeting: one updates, and the other takes over when it goes away', async () => {
  const files = new Map()
  const a = world({ data: liveData(line('hello', 12)), files, id: 'a' })
  const b = world({ data: liveData(line('hello', 12), line('more', 50)), files, id: 'b' })
  await a.engine.open()
  await b.engine.open()
  await a.engine.tick()
  assert.match(await b.engine.tick(), /another session/)
  assert.equal(b.prompts.length, 0)
  b.clock += 120_000
  assert.equal(await b.engine.tick(), 'live')
  assert.equal(b.prompts.length, 1)
})

test('reopening the same meeting keeps its board', async () => {
  const files = new Map()
  const first = world({ data: liveData(), files })
  await first.engine.open({ title: 'Renewal', changes: [ask('q1')] })
  const board = await world({ data: liveData(), files }).engine.open()
  assert.equal(board.title, 'Renewal')
  assert.equal(board.questions.length, 1)
})

test('joining late reads a long transcript in parts without skipping any', async () => {
  const lines = Array.from({ length: 300 }, (_, i) => line(`${i} ${'word '.repeat(80)}`, (i + 1) * 60))
  const w = world({ data: liveData(...lines) })
  await w.engine.open()
  for (let i = 0; i < 10; i++) await w.engine.tick()
  assert.equal((await w.engine.board()).through, 18_000)
  const seen = w.prompts.join('\n')
  for (const i of [0, 150, 299]) assert.ok(seen.includes(`Others: ${i} word`))
  assert.ok(w.prompts.every(p => p.length < 70_000))
})

test('the model adds one question per reply and cannot exceed the high-priority limit', () => {
  const board = emptyBoard(MEETING)
  assert.equal(applyReply(board, { now: '', changes: [ask('a'), ask('b'), ask('c')] }).questions.length, 1)
  const full = applyChanges(board, Array.from({ length: MAX_HIGH + 2 }, (_, i) => ask(`q${i}`, 'high')))
  assert.equal(full.questions.filter(q => q.priority === 'high').length, MAX_HIGH)
})

test('malformed changes are ignored', () => {
  const board = emptyBoard(MEETING)
  for (const bad of [null, {}, { op: 'constructor', id: 'x' }, { op: 'ask', id: '' }, { op: 'ask', id: 'x' }, { op: 'answer', id: 5 }]) {
    assert.deepEqual(applyChanges(board, [bad]), board)
  }
  assert.throws(() => parseReply('{"now":"x"}'))
})

test('an edit that cannot be applied says so instead of vanishing', () => {
  const board = emptyBoard(MEETING)
  assert.throws(() => applyEdit(board, {}), /Nothing to change/)
  assert.throws(() => applyEdit(board, { changes: [ask('a'), { op: 'ask', id: 'x' }] }), /"id":"x"/)
  assert.equal(applyEdit(board, { changes: [{ op: 'agenda', id: 'd', text: 'Dates' }] }).agenda[0].text, 'Dates')
})

test('an answered question leaves the ask list, and numbers follow what is shown', () => {
  let board = applyChanges(emptyBoard(MEETING), [ask('low'), ask('high', 'high')])
  assert.deepEqual(numbered(board).map(q => q.id), ['high', 'low'])
  board = applyChanges(board, [{ op: 'answer', id: 'high', topic: 'Flour', text: 'Nine percent' }])
  assert.deepEqual(sections(board).map(s => s.key), ['low', 'answered'])
})

test('text boards fit the width and strip terminal control codes from call text', () => {
  const board = applyChanges(emptyBoard(MEETING), [{ ...ask('x'), text: '\x1b[2Jwiped ' + 'long '.repeat(40) }])
  const lines = boardLines(board, 'live', { width: 40 })
  assert.ok(lines.every(l => l.length <= 40))
  assert.ok(!lines.join('').includes('\x1b'))
  assert.ok(!JSON.stringify(board).includes('u001b'), 'every renderer gets clean text')
  assert.ok(promptFor(board, []).includes('BACKGROUND'))
})
