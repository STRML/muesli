// File, process and model access for harnesses that run the board under Node or Bun.

import { spawn } from 'node:child_process'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { join } from 'node:path'

function run(argv, { input = '', cwd, timeoutMs = 30_000 } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(argv[0], argv.slice(1), { cwd, timeout: timeoutMs, stdio: ['pipe', 'pipe', 'pipe'] })
    let stdout = ''
    let stderr = ''
    child.stdout.setEncoding('utf8').on('data', chunk => (stdout += chunk))
    child.stderr.setEncoding('utf8').on('data', chunk => (stderr += chunk))
    child.on('error', reject)
    child.on('close', (code, signal) => (signal ? reject(new Error(`${argv[0]} timed out`)) : resolve({ exitCode: code, stdout, stderr })))
    child.stdin.on('error', () => {})
    child.stdin.end(input)
  })
}

export const nodeIO = () => ({
  home: homedir(),
  env: { cli: process.env.MUESLI_CLI, dir: process.env.MUESLI_CALL_BOARD_DIR },
  run: argv => run(argv),
  read: path => readFile(path, 'utf8'),
  write: (path, text) => writeFile(path, text, { mode: 0o600 }),
})

const NO_AGY_TOOLS = JSON.stringify({
  permissions: { deny: ['command(*)', 'write_file(*)', 'read_file(*)', 'read_url(*)', 'execute_url(*)', 'mcp(*)'] },
})

// Each entry runs a signed-in agent CLI once. A call transcript is other people's words, so the model gets no tools
// that change or send anything. agy has no way to skip saving the run; the others keep nothing.
const MODEL_CLIS = {
  codex: ({ schemaFile, model }) => ({
    argv: ['codex', 'exec', '--ephemeral', '--skip-git-repo-check', '--sandbox', 'read-only', '--ignore-user-config',
      '-c', 'model_reasoning_effort="low"', '-c', 'web_search="disabled"', '-c', 'features.shell_tool=false',
      ...(model ? ['-m', model] : []), '--output-schema', schemaFile, '-'],
  }),
  agy: ({ prompt, schemaFile, model }) => ({
    argv: ['agy', '--sandbox', '--settings', NO_AGY_TOOLS, '--disable-slash-commands', ...(model ? ['--model', model] : []),
      '--output-format', 'json', '--json-schema', schemaFile, '-p', prompt],
    isPromptInArgs: true,
  }),
  claude: ({ model, schema }) => ({
    argv: ['claude', '-p', '--safe-mode', '--model', model || 'haiku', '--tools', '', '--no-session-persistence',
      '--output-format', 'json', '--json-schema', JSON.stringify(schema)],
  }),
  omp: ({ model }) => ({
    argv: ['omp', '-p', '--no-session', '--no-tools', '--no-extensions', '--no-skills', '--no-rules', '--thinking', 'off',
      '--model', model || '@smol'],
  }),
}
// claude and agy wrap the reply in a report of the run.
const readReport = text => {
  try {
    return JSON.parse(text)
  } catch {
    return {}
  }
}

export const MODEL_CLI_NAMES = Object.keys(MODEL_CLIS)

export function cliModel(name, model = process.env.CALL_BOARD_MODEL) {
  if (!Object.hasOwn(MODEL_CLIS, name)) throw new Error(`Unknown model CLI "${name}". Use one of: ${MODEL_CLI_NAMES.join(', ')}.`)
  return async ({ system, prompt, schema }) => {
    const cwd = await mkdtemp(join(tmpdir(), 'call-board-'))
    try {
      const schemaFile = join(cwd, 'schema.json')
      await writeFile(schemaFile, JSON.stringify(schema))
      const full = `${system}\n\n${prompt}`
      const { argv, isPromptInArgs } = MODEL_CLIS[name]({ prompt: full, schema, schemaFile, model })
      const ran = await run(argv, { cwd, input: isPromptInArgs ? '' : full, timeoutMs: 90_000 })
      const report = readReport(ran.stdout)
      if (ran.exitCode !== 0) throw new Error(`${name} failed: ${ran.stderr.trim().split('\n').at(-1)}`)
      return report.structured_output ? JSON.stringify(report.structured_output) : ran.stdout
    } finally {
      await rm(cwd, { recursive: true, force: true })
    }
  }
}
