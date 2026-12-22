// Runs the real MCP server and terminal board as child processes, against a scripted muesli-cli and codex.
import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { mkdtemp, readdir, rm, stat, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { delimiter, join } from 'node:path'
import { createInterface } from 'node:readline'
import { after, before, test } from 'node:test'
import { fileURLToPath } from 'node:url'

const here = path => fileURLToPath(new URL(path, import.meta.url))
const LIVE = {
  state: 'live',
  meeting: { id: 7, title: 'Bakery supplier', startTime: '2026-01-05T10:00:00Z', status: 'recording' },
  lines: [{ time: '10:00:05', speaker: 'Others', startSeconds: 0, endSeconds: 5, text: 'Flour went up nine percent' }],
}

let root, env
before(async () => {
  root = await mkdtemp(join(tmpdir(), 'call-board-test-'))
  env = {
    ...process.env,
    PATH: here('./fake-bin') + delimiter + process.env.PATH,
    MUESLI_CLI: here('./fake-muesli-cli'),
    MUESLI_CALL_BOARD_DIR: join(root, 'boards'),
    FAKE_CALL: join(root, 'call.json'),
  }
})
after(() => rm(root, { recursive: true, force: true }))
const setCall = data => writeFile(env.FAKE_CALL, JSON.stringify(data))

function server(t) {
  const child = spawn(process.execPath, [here('../mcp/server.mjs'), '--model-cli', 'codex'], { env, stdio: ['pipe', 'pipe', 'inherit'] })
  t.after(() => child.kill())
  const waiting = new Map()
  createInterface({ input: child.stdout }).on('line', line => {
    const message = JSON.parse(line)
    waiting.get(message.id)?.(message)
  })
  let id = 0
  const request = (method, params) => new Promise(resolve => {
    waiting.set(++id, resolve)
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`)
  })
  return { request, call: async (name, args) => (await request('tools/call', { name, arguments: args })).result }
}

test('the panel opens with no arguments, fills in, and marks a question asked', async t => {
  await setCall(LIVE)
  const { request, call } = server(t)
  assert.ok((await request('initialize', { protocolVersion: '2025-06-18' })).result.capabilities.tools)

  const { tools } = (await request('tools/list')).result
  const open = tools.find(tool => tool.name === 'open_call_board')
  assert.deepEqual(open._meta['openai/ui'].entrypoints, [{ type: 'thread' }])
  assert.equal(open._meta['com.google.antigravity/ui'].entrypoints[0].type, 'aux_pane')

  const page = (await request('resources/read', { uri: open._meta.ui.resourceUri })).result.contents[0]
  assert.equal(page.mimeType, 'text/html;profile=mcp-app')
  const script = page.text.match(/<script type="module">([\s\S]*)<\/script>/)[1]
  assert.ok(!/^export /m.test(script) && script.includes('function sections'))

  assert.equal((await call('open_call_board', {})).structuredContent.board.title, 'Bakery supplier')
  let state
  for (let i = 0; i < 50 && !state?.board.questions.length; i++) {
    await new Promise(resolve => setTimeout(resolve, 100))
    state = (await call('watch_call_board', {})).structuredContent
  }
  assert.equal(state.board.questions[0]?.id, 'flour', state.status)
  assert.equal(state.board.now, 'Prices')
  assert.equal((await call('toggle_call_question', { board: state.board.key, id: 'flour' })).structuredContent.board.questions[0].asked, true)

  const dir = env.MUESLI_CALL_BOARD_DIR
  assert.equal((await stat(dir)).mode & 0o777, 0o700)
  assert.deepEqual(await readdir(dir), ['%2FLibrary%2FMuesliDev%2Fmuesli.db-7.json'])
})

test('a private meeting comes back as an error the panel can show', async t => {
  await setCall({ state: 'private', lines: [] })
  const result = await server(t).call('open_call_board', {})
  assert.equal(result.isError, true)
  assert.match(result.structuredContent.status, /private/)
})

test('the terminal board applies an edit and prints it, and refuses a private meeting', async () => {
  const run = (args, input) => new Promise(resolve => {
    const child = spawn(process.execPath, [here('../bin/call-board.mjs'), ...args], { env })
    let text = ''
    child.stdout.on('data', d => (text += d))
    child.stderr.on('data', d => (text += d))
    child.on('close', code => resolve({ code, text }))
    child.stdin.end(input)
  })
  await setCall(LIVE)
  const edit = { title: 'Renewal', changes: [{ op: 'agenda', id: 'dates', topic: 'Delivery dates' }] }
  const [, board] = (await run(['show'])).text.match(/^Board (\S+)\n/)
  assert.match((await run(['update'], JSON.stringify(edit))).text, /Send "board"/)
  assert.match((await run(['update'], JSON.stringify({ ...edit, board: '6-old' }))).text, /Nothing was changed/)
  assert.match((await run(['update'], JSON.stringify({ ...edit, board }))).text, /STILL ON THE AGENDA \(1\)\n○ Delivery dates \[dates\]/)
  assert.match((await run(['show'])).text, /^Board \S+\nRenewal/)
  await setCall({ state: 'private', lines: [] })
  const refused = await run(['show'])
  assert.equal(refused.code, 1)
  assert.match(refused.text, /private/)
})
