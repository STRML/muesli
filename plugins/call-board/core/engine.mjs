// Follows one meeting: reads new transcript, asks a model for changes, writes the board file.
// Everything outside this file comes in through `io` and `complete`, so it runs in any harness.
//
// io: { home, env: { cli, dir }, run(argv) -> { exitCode, stdout }, read(path) -> text, write(path, text) }
// complete({ system, prompt, schema }) -> the model's reply as text

import { applyEdit, applyReply, emptyBoard, isEmptyEdit, parseReply, promptFor, REPLY_SCHEMA, SYSTEM, toggleAsked } from './board.mjs'

const OVERLAP_SECONDS = 30
// Longer than any front end lets a model run.
const LEASE_MS = 120_000
const LOCK_TRIES = 50
const MAX_PROMPT_CHARS = 60_000
const BUSY = 'The board is busy. Try again.'
const PAUSED = 'paused, meeting is private'
const APPS = ['Muesli', 'MuesliDev', 'MuesliDevA', 'MuesliDevB', 'MuesliDevC']

export class CallBoardError extends Error {}

const NO_CLI = 'Muesli is not installed, or this version has no "muesli-cli meetings live". Update Muesli.'
const STATE_ERRORS = {
  none: 'No meeting is recording in Muesli right now.',
  private: 'The current meeting is private in Muesli, so the call board stays off.',
}

export function createEngine({ io, complete, id, now = Date.now }) {
  // The board on screen: { cli, key, path, isPrivate }. A pass keeps the one it started with.
  let session = null
  let status = 'off'
  let writes = Promise.resolve()
  let isFollowing = false
  let tokens = 0

  const live = async (binary, since) => {
    try {
      const ran = await io.run([binary, 'meetings', 'live', '--since-seconds', String(since)])
      const reply = JSON.parse(ran.stdout)
      const folder = String(reply.meta?.dbPath ?? '').split('/').at(-2) ?? ''
      return reply.ok ? { ...reply.data, install: folder.replace(/\W/g, '') || 'Muesli' } : null
    } catch {
      return null
    }
  }
  const keyOf = ({ install, meeting }) => `${install}-${meeting.id}-${meeting.startTime.replace(/\D/g, '')}`

  // Several builds can be installed. The one recording wins; a private call is reported, never skipped.
  const findLive = async () => {
    const binaries = io.env.cli ? [io.env.cli] : APPS.map(app => `/Applications/${app}.app/Contents/MacOS/muesli-cli`)
    const found = []
    for (const binary of binaries) {
      const data = await live(binary, 0)
      if (data) found.push({ binary, data })
    }
    if (found.length === 0) throw new CallBoardError(NO_CLI)
    const isLive = f => f.data.state === 'live'
    const hit = found.find(f => isLive(f) && f.data.meeting.status === 'recording') ?? found.find(isLive)
    if (hit) return hit
    throw new CallBoardError(STATE_ERRORS[found.some(f => f.data.state === 'private') ? 'private' : 'none'])
  }

  const load = async s => {
    try {
      return JSON.parse(await io.read(s.path))
    } catch {
      return null
    }
  }

  // Another agent's session can have the same board open. The lock is a file holding its owner's token. One that a
  // crash left behind is cleared after about five seconds, and an owner that lost it that way does not save.
  const withLock = async (s, work) => {
    const lock = `${s.path}.lock`
    const token = `${id}-${++tokens}`
    const ticket = `${lock}.${id}`
    const take = async () => (await io.run(['/bin/ln', ticket, lock])).exitCode === 0
    const isMine = async () => (await io.read(lock).catch(() => '')) === token
    await io.write(ticket, token)
    let isTaken = await take()
    for (let i = 0; !isTaken && i < LOCK_TRIES; i++) {
      await io.run(['/bin/sleep', '0.1'])
      isTaken = await take()
    }
    if (!isTaken) {
      await io.run(['/bin/rm', '-f', lock])
      isTaken = await take()
    }
    try {
      if (!isTaken) throw new CallBoardError(BUSY)
      return await work(isMine)
    } finally {
      await io.run(['/bin/rm', '-f', ticket, ...((await isMine()) ? [lock] : [])])
    }
  }

  // Changes go through one queue and are applied to the file as it is now, so a slow model reply
  // cannot undo a question the person marked while it ran.
  const mutate = (s, change) => {
    const next = writes.then(() => withLock(s, async isMine => {
      const before = await load(s)
      const after = change(before)
      const draft = `${s.path}.${id}.tmp`
      await io.write(draft, JSON.stringify(after, null, 1))
      if (!(await isMine())) {
        await io.run(['/bin/rm', '-f', draft])
        throw new CallBoardError(BUSY)
      }
      const moved = await io.run(['/bin/mv', '-f', draft, s.path])
      if (moved.exitCode !== 0) throw new CallBoardError('The board could not be saved.')
      return after
    }))
    writes = next.catch(() => {})
    return next
  }
  const mutateExisting = (s, change) => mutate(s, board => {
    if (!board) throw new CallBoardError('The board file is missing or unreadable. Start the board again.')
    return change(board)
  })

  const requireStarted = () => {
    if (!session) throw new CallBoardError('The call board is not open. Open it first.')
    return session
  }

  // Muesli gives no title or id for a private meeting, so any private answer hides this board until its own meeting is live again.
  const notePrivacy = (s, data) => {
    if (data?.state === 'private') s.isPrivate = true
    if (data?.state === 'live' && keyOf(data) === s.key) s.isPrivate = false
  }
  const requireVisible = async () => {
    const s = requireStarted()
    notePrivacy(s, await live(s.cli, Number.MAX_SAFE_INTEGER))
    if (!s.isPrivate) return s
    status = PAUSED
    throw new CallBoardError('The meeting is private in Muesli, so its board is hidden.')
  }

  const heldByOther = board =>
    board.updater && board.updater.id !== id && now() - board.updater.at < LEASE_MS

  const takeLines = lines => {
    let size = 0
    const end = lines.findIndex(line => (size += line.text.length + 24) > MAX_PROMPT_CHARS)
    return end === -1 ? lines : lines.slice(0, Math.max(1, end))
  }

  const nameOf = line => `${line.speaker} ${line.startSeconds} ${line.endSeconds}`
  const hasNew = (lines, { recent }) => lines.some(line => !recent.includes(nameOf(line)))

  const follow = async s => {
    const through = (await load(s))?.through ?? 0
    let data = await live(s.cli, Math.max(0, through - OVERLAP_SECONDS))
    // Resuming a meeting starts its transcript clock again.
    const isRestarted = data?.throughSeconds < through
    if (isRestarted) data = await live(s.cli, 0)
    notePrivacy(s, data)
    if (s.isPrivate) return PAUSED
    if (!data) return 'Muesli not answering'
    if (data.state !== 'live' || keyOf(data) !== s.key) return 'call ended'
    const board = await load(s)
    if (!board) return 'board file unreadable'
    if (heldByOther(board)) return 'live, updated by another session'

    const lines = takeLines(data.lines)
    if (!hasNew(lines, board)) return data.meeting.status === 'recording' ? 'live' : 'call ended'

    const claimed = await mutateExisting(s, b => (heldByOther(b) ? b : { ...b, updater: { id, at: now() } }))
    if (claimed.updater?.id !== id) return 'live, updated by another session'
    if (!hasNew(lines, claimed)) return 'live'
    const reply = parseReply(await complete({ system: SYSTEM, prompt: promptFor(claimed, lines), schema: REPLY_SCHEMA }))
    const end = Math.max(isRestarted ? 0 : claimed.through, ...lines.map(line => line.endSeconds))
    const saved = await mutateExisting(s, b => (b.updater?.id !== id ? b : {
      ...applyReply(b, reply, claimed),
      through: end,
      recent: lines.filter(line => line.endSeconds > end - OVERLAP_SECONDS).map(nameOf),
      updated: lines.at(-1).time.slice(0, 5),
      updater: { id, at: now() },
    }))
    return saved.updater?.id === id ? 'live' : 'live, updated by another session'
  }

  return {
    get isOpen() { return session !== null },
    get status() { return status },

    /** Opens the board of the meeting recording now, or resumes it. Throws CallBoardError with a reason to show. */
    async open(edit) {
      const { binary, data } = await findLive()
      const dir = io.env.dir || `${io.home}/.cache/muesli-call-board`
      const made = await io.run(['/bin/mkdir', '-p', '-m', '700', dir])
      if (made.exitCode !== 0) throw new CallBoardError(`Could not create ${dir}.`)
      const key = keyOf(data)
      const s = { cli: binary, key, path: `${dir}/${key}.json`, isPrivate: false }
      const change = isEmptyEdit(edit) ? b => b : b => applyEdit(b, edit)
      const board = await mutate(s, b => change(b ?? emptyBoard(data.meeting)))
      session = s
      status = 'live'
      return board
    },

    /** The board to show, or null when it is hidden or unreadable; `status` says which. */
    async board() {
      const s = requireStarted()
      return s.isPrivate ? null : load(s)
    },

    async update(edit) {
      return mutateExisting(await requireVisible(), b => applyEdit(b, edit))
    },

    async toggle(questionId) {
      return mutateExisting(await requireVisible(), b => toggleAsked(b, questionId))
    },

    /** One pass. Safe to call on a timer: passes never overlap, and a quiet call costs no model request. */
    async tick() {
      if (!session || isFollowing) return status
      isFollowing = true
      try {
        status = await follow(session)
      } catch (error) {
        status = `retrying (${String(error?.message ?? error).slice(0, 80)})`
      } finally {
        isFollowing = false
      }
      return status
    },
  }
}
