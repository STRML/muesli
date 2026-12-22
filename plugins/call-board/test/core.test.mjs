import assert from 'node:assert/strict'
import { test } from 'node:test'

import { applyChanges, applyEdit, applyReply, emptyBoard, MAX_HIGH, numbered, parseReply, promptFor, sections } from '../core/board.mjs'
import { createEngine } from '../core/engine.mjs'
import { boardLines } from '../core/text.mjs'

const MEETING = { id: 7, title: 'Bakery supplier', startTime: '2026-01-05T10:00:00Z', status: 'recording' }
const KEY = `7-${(1_000_000).toString(36)}`
const line = (text, id, endSeconds = id) => ({ id, time: '10:00:05', speaker: 'Others', startSeconds: endSeconds - 4, endSeconds, text })
const ask = (id, priority = 'low') => ({ op: 'ask', id, topic: id, text: 'How much?', priority })

function world({ data, reply = { now: 'Prices', changes: [] }, files = new Map(), id = 'a', installs } = {}) {
  const w = { data, reply, files, clock: 1_000_000, prompts: [], during: null, db: '/home/x/Library/Application Support/MuesliDev/muesli.db' }
  w.engine = createEngine({
    id,
    now: () => w.clock,
    io: {
      home: '/home/x',
      env: { cli: installs ? undefined : '/bin/muesli-cli', dir: '/boards' },
      async run(argv) {
        if (argv[0] === '/bin/mv') {
          files.set(argv[3], files.get(argv[2]))
          files.delete(argv[2])
        }
        if (argv[0] === '/bin/ls') return w.ls ?? { exitCode: 0, stdout: [...files.keys()].map(path => path.replace('/boards/', '')).join('\n') }
        if (argv[0] === '/bin/ln') {
          if (files.has(argv[2])) return { exitCode: 1, stdout: '' }
          files.set(argv[2], files.get(argv[1]))
        }
        if (argv[0] === '/bin/rm') for (const path of argv.slice(2)) files.delete(path)
        if (!argv[0].endsWith('/muesli-cli')) return { exitCode: 0, stdout: '' }
        if (installs) {
          const meeting = installs[argv[0].match(/(\w+)\.app/)[1]]
          if (!meeting) throw new Error('ENOENT')
          if (meeting === 'private') return { exitCode: 0, stdout: JSON.stringify({ ok: true, data: { state: 'private', lines: [] }, meta: { dbPath: w.db } }) }
          return { exitCode: 0, stdout: JSON.stringify({ ok: true, data: { ...w.data, meeting }, meta: { dbPath: w.db } }) }
        }
        if (w.data instanceof Error) throw w.data
        const option = name => (argv.includes(name) ? Number(argv[argv.indexOf(name) + 1]) : 0)
        w.onRead?.()
        const isOther = option('--meeting') && w.data.meeting && w.data.meeting.id !== option('--meeting')
        const data = isOther ? { state: 'none', lines: [] } : w.data
        w.reads?.push(data.lines?.filter(l => l.id > option('--after-line')).length)
        const shown = data.lines ? { ...data, lines: data.lines.filter(l => l.id > option('--after-line')) } : data
        return { exitCode: 0, stdout: JSON.stringify({ ok: true, data: shown, meta: { dbPath: w.db } }) }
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
    [new Error('ENOENT'), /works only with MuesliDev from/],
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
  assert.equal(board.lastLine, 12)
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
  assert.equal((await w.engine.board()).lastLine, 0)
  w.reply = { now: 'Greeting', changes: [] }
  assert.equal(await w.engine.tick(), 'live')
  assert.equal((await w.engine.board()).lastLine, 12)
})

test('a question marked asked while the model is thinking stays asked', async () => {
  const w = world({ data: liveData(line('hello', 12)) })
  await w.engine.open({ changes: [ask('q1')] })
  w.during = () => w.engine.toggle(KEY, 'q1')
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
  await assert.rejects(w.engine.update({ board: KEY, changes: [{ op: 'drop', id: 'flour' }] }), /private/)
  assert.equal(await w.engine.board(), null)
  await assert.rejects(w.engine.toggle(KEY, 'flour'), /private/)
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
  assert.deepEqual([board.lastLine, board.questions.length], [0, 0])
})

test('a reply does not undo what the person changed while it ran', async () => {
  const w = world({ data: liveData(line('Flour', 12)) })
  await w.engine.open({ changes: [ask('dropped'), ask('lowered', 'high'), ask('asked')] })
  w.reply = { now: 'Prices', changes: [ask('dropped'), { op: 'priority', id: 'lowered', priority: 'high' }, { op: 'answer', id: 'asked', text: 'Nine percent' }] }
  w.during = async () => {
    await w.engine.update({ board: KEY, changes: [{ op: 'drop', id: 'dropped' }, { op: 'priority', id: 'lowered', priority: 'low' }] })
    await w.engine.toggle(KEY, 'asked')
  }
  await w.engine.tick()
  const board = await w.engine.board()
  assert.deepEqual(board.questions.map(q => [q.id, q.priority]), [['lowered', 'low']])
  assert.equal(board.answered[0].id, 'asked')
})

const LOCK = '/boards/%2Fhome%2Fx%2FLibrary%2FApplication%20Support%2FMuesliDev%2Fmuesli.db-7.json.lock'

test('two sessions that start together make one model call', async () => {
  const files = new Map()
  const [a, b] = ['a', 'b'].map(id => world({ data: liveData(line('Flour', 12)), files, id }))
  await Promise.all([a.engine.open({ title: 'Renewal' }), b.engine.open()])
  await Promise.all([a.engine.tick(), b.engine.tick()])
  assert.equal(a.prompts.length + b.prompts.length, 1)
  assert.equal((await b.engine.board()).title, 'Renewal')
  assert.deepEqual([...files.keys()], ['/boards/%2Fhome%2Fx%2FLibrary%2FApplication%20Support%2FMuesliDev%2Fmuesli.db-7.json'])
})

test('a lock left by a crash is cleared, and a session that lost its lock does not save', async () => {
  const w = world({ data: liveData() })
  await w.engine.open()
  w.files.set(LOCK, 'crashed')
  await w.engine.update({ board: KEY, title: 'Renewal' })
  assert.equal((await w.engine.board()).title, 'Renewal')

  const read = w.files.get.bind(w.files)
  let isStolen = false
  w.files.get = path => {
    const text = read(path)
    if (path.endsWith('.json') && !isStolen) {
      isStolen = true
      w.files.set(LOCK, 'someone else')
    }
    return text
  }
  await assert.rejects(w.engine.update({ board: KEY, title: 'Stale' }), /busy/)
  assert.equal((await w.engine.board()).title, 'Renewal')
  assert.equal(read(LOCK), 'someone else')
})

test('a reply that outlives its lease is dropped once another session has taken over', async () => {
  const files = new Map()
  const [a, b] = ['a', 'b'].map(id => world({ data: liveData(line('Flour', 12)), files, id, reply: { now: `from ${id}`, changes: [] } }))
  await a.engine.open()
  await b.engine.open()
  a.during = async () => {
    b.clock = a.clock += 10 * 60_000
    await b.engine.tick()
  }
  await a.engine.tick()
  assert.equal((await a.engine.board()).now, 'from b')
})

test('ids are compared as they are stored, and a question marked asked is not dropped by an older reply', async () => {
  const w = world({ data: liveData(line('Flour', 12)) })
  await w.engine.open({ changes: [ask('price'), ask('crates')] })
  w.reply = { now: '', changes: [{ ...ask('price '), text: 'Old words' }, { op: 'drop', id: 'crates' }] }
  w.during = async () => {
    await w.engine.update({ board: KEY, changes: [{ ...ask('price'), text: 'My words' }] })
    await w.engine.toggle(KEY, 'crates')
  }
  await w.engine.tick()
  assert.deepEqual((await w.engine.board()).questions.map(q => [q.id, q.text]), [['price', 'My words'], ['crates', 'How much?']])
})

test('a line that arrives late with an earlier end time is still read', async () => {
  const w = world({ data: liveData(line('Flour', 60)) })
  await w.engine.open()
  await w.engine.tick()
  w.data = liveData(line('Flour', 60), line('My own words', 61, 29))
  await w.engine.tick()
  await w.engine.tick()
  assert.equal(w.prompts.length, 2)
  assert.match(w.prompts[1], /My own words/)
})

test('a resumed recording, whose clock starts again, is read from its beginning', async () => {
  const w = world({ data: liveData(line('Flour', 600)) })
  await w.engine.open()
  await w.engine.tick()
  w.data = liveData(line('Back again', 601, 70))
  await w.engine.tick()
  assert.match(w.prompts[1], /Back again/)
  assert.equal((await w.engine.board()).lastLine, 601)
})

test('an install that is recording wins over one still processing its last meeting', async () => {
  const w = world({ data: liveData(), installs: { Muesli: { ...MEETING, title: 'Ended', status: 'processing' }, MuesliDev: MEETING } })
  assert.equal((await w.engine.open()).title, 'Bakery supplier')
})

test('a private call in one install is not replaced by a call still processing in another', async () => {
  const w = world({ data: liveData(), installs: { Muesli: { ...MEETING, status: 'processing' }, MuesliDev: 'private' } })
  await assert.rejects(w.engine.open(), /private/)
  assert.equal(w.engine.isOpen, false)
})

test('an open that turns private at the last moment leaves nothing following the call', async () => {
  const w = world({ data: liveData(line('hello', 12)) })
  let reads = 0
  w.onRead = () => { if (++reads === 2) w.data = { state: 'private', lines: [] } }
  await assert.rejects(w.engine.open(), /private/)
  w.onRead = null
  w.data = liveData(line('hello', 12))
  await w.engine.tick()
  assert.equal(w.prompts.length, 0)
})

test('an edit or a click for one call is refused on the board of the next, and says which board is open', async () => {
  const w = world({ data: liveData(line('hello', 12)) })
  await w.engine.open({ changes: [ask('price')] })
  for (const stale of [undefined, '6-abc']) {
    await assert.rejects(w.engine.update({ board: stale, title: 'Old' }), new RegExp(KEY))
    await assert.rejects(w.engine.toggle(stale, 'price'), /Nothing was changed/)
  }
  w.reads = []
  await assert.rejects(w.engine.open({ board: '6-abc', title: 'Old' }), error => /Nothing was changed/.test(error.message) && !/Bakery/.test(error.message))
  assert.deepEqual(w.reads, [0], 'the transcript of a call nobody asked for is not read')
  await assert.rejects(w.engine.open({ changes: [{ op: 'drop', id: 'price' }] }), new RegExp(KEY))
  const board = await w.engine.board()
  assert.deepEqual([board.title, board.questions[0].asked ?? false], ['Bakery supplier', false])
})

test('an unreadable model reply is not quoted in the status', async () => {
  const w = world({ data: liveData(line('hello', 12)), reply: '{"now": secret words' })
  await w.engine.open()
  assert.doesNotMatch(await w.engine.tick(), /secret/)
  assert.match(w.engine.status, /retrying/)
})

test('when another meeting took over the id, a session on the old one cannot show or change its board', async () => {
  const files = new Map()
  const old = world({ data: liveData(), files, id: 'old' })
  await old.engine.open()
  const next = { ...liveData(), meeting: { ...MEETING, title: 'Next', startTime: '2026-01-05T11:00:00Z' } }
  await world({ data: next, files, id: 'new' }).engine.open()
  assert.equal(await old.engine.board(), null)
  await assert.rejects(old.engine.update({ board: KEY, title: 'Mine' }), /unreadable/)
})

test('reopening after the meeting was marked private hides the board that was open', async () => {
  const w = world({ data: liveData() })
  await w.engine.open()
  w.data = { state: 'private', lines: [] }
  await assert.rejects(w.engine.open(), /private/)
  assert.equal(await w.engine.board(), null)
})

test('a meeting marked private after it was read is not sent, and a reply that was on its way is dropped', async () => {
  const early = world({ data: liveData(line('hello', 12)) })
  await early.engine.open()
  let reads = 0
  early.onRead = () => { if (++reads === 2) early.data = { state: 'private', lines: [] } }
  assert.match(await early.engine.tick(), /private/)
  assert.equal(early.prompts.length, 0)

  const late = world({ data: liveData(line('hello', 12)), reply: { now: 'Prices', changes: [ask('x')] } })
  await late.engine.open()
  late.during = () => { late.data = { state: 'private', lines: [] } }
  assert.match(await late.engine.tick(), /private/)
  assert.ok(![...late.files.values()].join('').includes('Prices'))
})

test('while Muesli gives no answer the board is hidden and cannot be changed', async () => {
  const w = world({ data: liveData() })
  await w.engine.open()
  w.data = new Error('no answer')
  assert.equal(await w.engine.board(), null)
  await assert.rejects(w.engine.update({ board: KEY, title: 'x' }), /hidden/)
})

test('the board of an ended call stays readable, and the next call is never read into it', async () => {
  const w = world({ data: liveData() })
  await w.engine.open({ title: 'Renewal' })
  w.data = { ...liveData(line('Someone else', 90)), meeting: { ...MEETING, id: 8 } }
  assert.equal(await w.engine.tick(), 'call ended')
  assert.equal(w.prompts.length, 0)
  assert.equal((await w.engine.board()).title, 'Renewal')
})

test('a resumed meeting keeps its board though its start moved by seconds; a reused id starts a new one', async () => {
  const files = new Map()
  await world({ data: liveData(), files }).engine.open({ title: 'Renewal' })
  const at = startTime => ({ ...liveData(), meeting: { ...MEETING, startTime } })
  assert.equal((await world({ data: at('2026-01-05T10:00:03Z'), files }).engine.open()).title, 'Renewal')
  assert.equal((await world({ data: at('2026-02-01T09:00:00Z'), files }).engine.open()).title, 'Bakery supplier')
})

test('an open board does not follow another meeting that reuses its id', async () => {
  const w = world({ data: liveData() })
  await w.engine.open()
  w.data = { ...liveData(line('Someone else', 9)), meeting: { ...MEETING, startTime: '2026-04-01T09:00:00Z' } }
  assert.equal(await w.engine.tick(), 'call ended')
  assert.equal(w.prompts.length, 0)
})

test('long lines before the new ones never crowd the new ones out', async () => {
  const lines = Array.from({ length: 14 }, (_, i) => line(`${i} ${'x'.repeat(5000)}`, i + 1))
  const w = world({ data: liveData(...lines) })
  await w.engine.open()
  for (let i = 0; i < 3; i++) await w.engine.tick()
  assert.equal((await w.engine.board()).lastLine, 14)
  assert.ok(w.prompts.every(p => p.length < 70_000))
})

test('a folder that cannot be listed is not taken for a missing board', async () => {
  const w = world({ data: liveData() })
  w.ls = { exitCode: 1, stdout: '' }
  await assert.rejects(w.engine.open(), /unreadable/)
})

test('a board that is there but cannot be read is reported, never replaced', async () => {
  const w = world({ data: liveData() })
  await w.engine.open({ title: 'Renewal' })
  const [path] = w.files.keys()
  w.files.set(path, '{"title": "Rene')
  await assert.rejects(w.engine.open(), /unreadable/)
  assert.equal(w.files.get(path), '{"title": "Rene')
})

test('two Muesli databases never share a board', async () => {
  const files = new Map()
  const [a, b] = ['a', 'b'].map(id => world({ data: liveData(), files, id }))
  b.db = '/home/x/Library/Application Support/MuesliDev/copy.db'
  await a.engine.open()
  await b.engine.open()
  assert.equal(files.size, 2)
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
  assert.equal((await w.engine.board()).lastLine, 18_000)
  const seen = w.prompts.join('\n')
  for (const i of [0, 150, 299]) assert.ok(seen.includes(`Others: ${i} word`))
  assert.ok(w.prompts.every(p => p.length < 70_000))
})

test('the model adds one question per reply and cannot exceed the high-priority limit', () => {
  const board = emptyBoard(MEETING, KEY)
  assert.equal(applyReply(board, { now: '', changes: [ask('a'), ask('b'), ask('c')] }).questions.length, 1)
  const full = applyChanges(board, Array.from({ length: MAX_HIGH + 2 }, (_, i) => ask(`q${i}`, 'high')))
  assert.equal(full.questions.filter(q => q.priority === 'high').length, MAX_HIGH)
})

test('one reply cannot answer a question and then ask it again', () => {
  const board = applyChanges(emptyBoard(MEETING, KEY), [ask('price')])
  const next = applyReply(board, { now: '', changes: [{ op: 'answer', id: 'price', text: 'Nine percent' }, ask('price')] })
  assert.equal(next.questions.length, 0)
})

test('malformed changes are ignored', () => {
  const board = emptyBoard(MEETING, KEY)
  for (const bad of [null, {}, { op: 'constructor', id: 'x' }, { op: 'ask', id: '' }, { op: 'ask', id: 'x' }, { op: 'answer', id: 5 }, { op: ['drop'], id: 'x' }]) {
    assert.deepEqual(applyChanges(board, [bad]), board)
  }
  assert.throws(() => parseReply('{"now":"x"}'))
  const [{ id }] = applyChanges(board, [ask(`${'x'.repeat(79)} y`)]).questions
  assert.equal(id, 'x'.repeat(79))
})

test('an edit that cannot be applied says so instead of vanishing', () => {
  const board = emptyBoard(MEETING, KEY)
  assert.throws(() => applyEdit(board, {}), /Nothing to change/)
  assert.throws(() => applyEdit(board, { changes: [ask('a'), { op: 'ask', id: 'x' }] }), /"id":"x"/)
  assert.equal(applyEdit(board, { changes: [{ op: 'agenda', id: 'd', text: 'Dates' }] }).agenda[0].text, 'Dates')
})

test('an answered question leaves the ask list, and numbers follow what is shown', () => {
  let board = applyChanges(emptyBoard(MEETING, KEY), [ask('low'), ask('high', 'high')])
  assert.deepEqual(numbered(board).map(q => q.id), ['high', 'low'])
  board = applyChanges(board, [{ op: 'answer', id: 'high', topic: 'Flour', text: 'Nine percent' }])
  assert.deepEqual(sections(board).map(s => s.key), ['low', 'answered'])
})

test('a renamed board still names the recording it follows', () => {
  const board = applyEdit(emptyBoard(MEETING, KEY), { title: 'Renewal' })
  assert.equal(boardLines(board, 'live')[0], 'Renewal, Bakery supplier, live')
})

test('a recording renamed in Muesli shows its new name when the board is reopened', async () => {
  const w = world({ data: liveData() })
  await w.engine.open({ title: 'Renewal' })
  w.data = { ...liveData(), meeting: { ...MEETING, title: 'Mill call' } }
  const board = await w.engine.open()
  assert.deepEqual([board.title, board.meeting.title], ['Renewal', 'Mill call'])

  const plain = world({ data: liveData() })
  await plain.engine.open()
  plain.data = w.data
  assert.equal((await plain.engine.open()).title, 'Mill call')
})

test('text boards fit the width and strip terminal control codes from call text', () => {
  const board = applyChanges(emptyBoard(MEETING, KEY), [{ ...ask('x'), text: '\x1b[2Jwiped ' + 'long '.repeat(40) }])
  const lines = boardLines(board, 'live', { width: 40 })
  assert.ok(lines.every(l => l.length <= 40))
  assert.ok(!lines.join('').includes('\x1b'))
  assert.ok(!JSON.stringify(board).includes('u001b'), 'every renderer gets clean text')
  assert.ok(promptFor(board, []).includes('BACKGROUND'))
})
