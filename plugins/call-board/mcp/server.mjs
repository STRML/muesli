#!/usr/bin/env node
// Local MCP server with an MCP App: the board in the side panel of the Codex and Antigravity apps.
// usage: server.mjs --model-cli <codex|agy|claude|omp>

import { readFile } from 'node:fs/promises'
import { createInterface } from 'node:readline'

import { EDIT_SCHEMA } from '../core/board.mjs'
import { createEngine } from '../core/engine.mjs'
import { boardLines } from '../core/text.mjs'
import { cliModel, nodeIO } from '../host/node.mjs'

const APP_URI = 'ui://call-board/v1.html'
const APP_MIME = 'text/html;profile=mcp-app'
const PERIOD_MS = 20_000
const WATCHED_MS = 60_000

const flag = process.argv.indexOf('--model-cli')
const modelCli = flag === -1 ? 'codex' : process.argv[flag + 1]
const engine = createEngine({ id: `mcp-${process.pid}`, io: nodeIO(), complete: cliModel(modelCli) })

let lastWatched = 0

const snapshot = async () => {
  if (!engine.isOpen) return { status: 'off', board: null }
  const board = await engine.board()
  return { status: engine.status, board }
}
const asText = ({ board, status }) => (board ? boardLines(board, status, { ids: true }).join('\n') : `No board to show: ${status}.`)
const shown = async () => {
  const state = await snapshot()
  return { content: [{ type: 'text', text: asText(state) }], structuredContent: state }
}

const TOOLS = [
  {
    name: 'open_call_board',
    title: 'Call board',
    description: `Open the live call board for the meeting Muesli is recording now, optionally with a title, background and starting questions. While the board is on screen, the call transcript is sent to a model through the ${modelCli} CLI, so call this only when the user asks for the board.`,
    inputSchema: EDIT_SCHEMA,
    _meta: {
      ui: { resourceUri: APP_URI },
      'openai/ui': { entrypoints: [{ type: 'thread' }] },
      'com.google.antigravity/ui': { entrypoints: [{ type: 'aux_pane', title: 'Call board' }] },
    },
    run: async edit => {
      await engine.open(edit)
      lastWatched = Date.now()
      void engine.tick()
      return shown()
    },
  },
  {
    name: 'update_call_board',
    title: 'Update call board',
    description: 'Change the open call board: add, answer, reprioritize or drop questions, track topics, edit the agenda, or give the live updater background. Returns the board.',
    inputSchema: EDIT_SCHEMA,
    run: async edit => {
      await engine.update(edit)
      return shown()
    },
  },
  {
    name: 'watch_call_board',
    description: 'Used by the board panel to refresh itself.',
    inputSchema: { type: 'object', properties: {} },
    _meta: { ui: { visibility: ['app'] } },
    run: async () => {
      lastWatched = Date.now()
      return shown()
    },
  },
  {
    name: 'toggle_call_question',
    description: 'Used by the board panel when the user marks a question asked.',
    inputSchema: { type: 'object', required: ['board', 'id'], properties: { board: { type: 'string' }, id: { type: 'string' } } },
    _meta: { ui: { visibility: ['app'] } },
    run: async ({ board, id }) => {
      await engine.toggle(board, id)
      return shown()
    },
  },
]

// Nobody looking means nothing is sent: the panel asks for the board every few seconds while it is open.
setInterval(() => {
  if (engine.isOpen && Date.now() - lastWatched < WATCHED_MS) void engine.tick()
}, PERIOD_MS)

const METHODS = {
  initialize: ({ protocolVersion }) => ({
    protocolVersion: protocolVersion ?? '2025-06-18',
    capabilities: { tools: {}, resources: {} },
    serverInfo: { name: 'call-board', title: 'Call board', version: '0.1.1' },
  }),
  ping: () => ({}),
  'tools/list': () => ({ tools: TOOLS.map(({ run: _, ...tool }) => tool) }),
  'tools/call': async ({ name, arguments: input }) => {
    const tool = TOOLS.find(one => one.name === name)
    if (!tool) return { isError: true, content: [{ type: 'text', text: `Unknown tool: ${name}` }] }
    try {
      return await tool.run(input ?? {})
    } catch (error) {
      const text = error instanceof Error ? error.message : String(error)
      return { isError: true, content: [{ type: 'text', text }], structuredContent: { status: text, board: null } }
    }
  },
  'resources/list': () => ({ resources: [{ uri: APP_URI, name: 'Call board', mimeType: APP_MIME }] }),
  'resources/templates/list': () => ({ resourceTemplates: [] }),
  'resources/read': async ({ uri }) => {
    if (uri !== APP_URI) throw new Error(`Unknown resource: ${uri}`)
    const [page, script] = await Promise.all(
      ['./app.html', '../core/board.mjs'].map(path => readFile(new URL(path, import.meta.url), 'utf8')),
    )
    const text = page.replace('/*BOARD_MODULE*/', () => script.replaceAll('export ', ''))
    return { contents: [{ uri: APP_URI, mimeType: APP_MIME, text, _meta: { ui: { prefersBorder: false } } }] }
  },
}

const send = message => process.stdout.write(`${JSON.stringify({ jsonrpc: '2.0', ...message })}\n`)

const input = createInterface({ input: process.stdin })
input.on('line', async line => {
  let request
  try {
    request = JSON.parse(line)
  } catch {
    return send({ id: null, error: { code: -32700, message: 'Parse error' } })
  }
  if (request.id === undefined || request.method === undefined) return
  if (!Object.hasOwn(METHODS, request.method)) {
    return send({ id: request.id, error: { code: -32601, message: `Method not found: ${request.method}` } })
  }
  try {
    send({ id: request.id, result: await METHODS[request.method](request.params ?? {}) })
  } catch (error) {
    send({ id: request.id, error: { code: -32602, message: String(error?.message ?? error) } })
  }
})
input.on('close', () => process.exit(0))
