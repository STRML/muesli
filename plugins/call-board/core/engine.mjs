// Follows one meeting: reads new transcript, asks a model for changes, writes the board file.
// Everything outside this file comes in through `io` and `complete`, so it runs in any harness.
//
// io: { home, env: { cli, dir }, run(argv) -> { exitCode, stdout }, read(path) -> text, write(path, text) }
// complete({ system, prompt, schema, canSend }) -> the model's reply as text. A second attempt asks canSend() first.

import { applyEdit, applyReply, emptyBoard, isEmptyEdit, parseReply, promptFor, REPLY_SCHEMA, SYSTEM, toggleAsked } from './board.mjs'

// Lines read again with each pass, so a question and its answer are seen together.
const CONTEXT_LINES = 12
// Longer than any front end lets a model run.
const LEASE_MS = 120_000
const LOCK_TRIES = 50
const MAX_PROMPT_CHARS = 60_000
const BUSY = 'The board is busy. Try again.'
const SILENT = 'Muesli not answering'
const PAUSED = 'paused, meeting is private'
const APPS = ['Muesli', 'MuesliDev', 'MuesliDevA', 'MuesliDevB', 'MuesliDevC']

export class CallBoardError extends Error {}

const NO_CLI = 'MuesliDev did not answer. Call board works only with MuesliDev from https://github.com/STRML/muesli, not the official Muesli app. If you have it, open it once and try again.'
const STATE_ERRORS = {
  none: 'No meeting is recording in Muesli right now.',
  private: 'The current meeting is private in Muesli, so the call board stays off.',
}

/** A meeting's start time shifts by seconds when it is saved. More than this and the id belongs to another meeting. */
const SAME_START_MS = 60_000
const isSameMeeting = (a, b) => !(Math.abs(Date.parse(a.startTime) - Date.parse(b.startTime)) > SAME_START_MS)

/** New lines come first within the size limit; what is left over goes to the lines just before them. */
export function takeLines(lines, lastLine) {
  let room = MAX_PROMPT_CHARS
  const fits = line => (room -= line.text.length + 24) >= 0
  const fresh = lines.filter(line => line.id > lastLine)
  const end = fresh.findIndex((line, i) => !fits(line) && i > 0)
  const taken = end === -1 ? fresh : fresh.slice(0, end)
  const before = lines.filter(line => line.id <= lastLine).reverse()
  const start = before.findIndex(line => !fits(line))
  return [...(start === -1 ? before : before.slice(0, start)).reverse(), ...taken]
}

export function createEngine({ io, complete, id, now = Date.now }) {
  // The board on screen: { cli, meeting, path }. A pass keeps the one it started with.
  let session = null
  let status = 'off'
  let writes = Promise.resolve()
  let isFollowing = false
  let tokens = 0

  const live = async (binary, ...options) => {
    try {
      const ran = await io.run([binary, 'meetings', 'live', ...options.map(String)])
      const reply = JSON.parse(ran.stdout)
      return reply.ok ? { ...reply.data, database: reply.meta.dbPath } : null
    } catch {
      return null
    }
  }
  // A restored database can give a meeting's id to another one, so its start time has to match too.
  const readLines = async (s, afterLine) => {
    const data = await live(s.cli, '--meeting', s.meeting.id, '--after-line', Math.max(0, afterLine))
    return data?.meeting && !isSameMeeting(data.meeting, s.meeting) ? { state: 'none' } : data
  }

  // Asked before a board is shown or changed. Without a clear answer from Muesli the board stays hidden.
  const isVisible = async s => {
    const data = await readLines(s, Number.MAX_SAFE_INTEGER)
    if (data && data.state !== 'private') return true
    status = data ? PAUSED : SILENT
    return false
  }

  // Finds the meeting without reading its transcript: it may not be the one the user means.
  // Several builds can be installed. The one recording wins; a private call is reported, never skipped.
  const findLive = async () => {
    const binaries = io.env.cli ? [io.env.cli] : APPS.map(app => `/Applications/${app}.app/Contents/MacOS/muesli-cli`)
    const found = []
    for (const binary of binaries) {
      const data = await live(binary, '--after-line', Number.MAX_SAFE_INTEGER)
      if (data) found.push({ binary, data })
    }
    if (found.length === 0) throw new CallBoardError(NO_CLI)
    const isLive = f => f.data.state === 'live'
    const recording = found.find(f => isLive(f) && f.data.meeting.status === 'recording')
    if (recording) return recording
    if (found.some(f => f.data.state === 'private')) throw new CallBoardError(STATE_ERRORS.private)
    const ending = found.find(isLive)
    if (ending) return ending
    throw new CallBoardError(STATE_ERRORS.none)
  }

  const read = async s => {
    try {
      return JSON.parse(await io.read(s.path))
    } catch {
      return null
    }
  }
  const isOwn = (s, board) => board !== null && isSameMeeting(board.meeting, s.meeting)
  const load = async s => {
    const board = await read(s)
    return isOwn(s, board) ? board : null
  }
  const isOnDisk = async s => {
    const slash = s.path.lastIndexOf('/')
    const listed = await io.run(['/bin/ls', s.path.slice(0, slash)])
    return listed.exitCode !== 0 || listed.stdout.split('\n').includes(s.path.slice(slash + 1))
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
  const mutate = (s, change, start = null) => {
    const next = writes.then(() => withLock(s, async isMine => {
      const found = await read(s)
      const before = isOwn(s, found) ? found : null
      if (!before && (!start || (!found && (await isOnDisk(s))))) throw new CallBoardError(`The board file is missing or unreadable: ${s.path}`)
      const after = change(before ?? start)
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

  const requireStarted = () => {
    if (!session) throw new CallBoardError('The call board is not open. Open it first.')
    return session
  }

  const requireVisible = async s => {
    if (!(await isVisible(s))) throw new CallBoardError(`The board is hidden: ${status}.`)
  }
  // The next call can start while an agent or a click still means this one.
  const requireBoard = (board, key) => {
    if (key && key === board.key) return
    throw new CallBoardError(`Nothing was changed. The open board is ${board.key}. Send that id as "board" only if the change is for that call.`)
  }
  // Privacy is checked again after the change, because its result is shown.
  const changeOpen = async (key, change) => {
    const s = requireStarted()
    await requireVisible(s)
    const board = await mutate(s, b => {
      requireBoard(b, key)
      return change(b)
    })
    await requireVisible(s)
    return board
  }

  const heldByOther = board =>
    board.updater && board.updater.id !== id && now() - board.updater.at < LEASE_MS

  const follow = async s => {
    const board = await load(s)
    if (!board) return 'board file unreadable'
    const news = await readLines(s, board.lastLine)
    if (!news) return SILENT
    if (news.state === 'private') return PAUSED
    if (news.state !== 'live') return 'call ended'
    if (heldByOther(board)) return 'live, updated by another session'
    if (news.lines.length === 0) return news.meeting.status === 'recording' ? 'live' : 'call ended'

    const claimed = await mutate(s, b => (heldByOther(b) ? b : { ...b, updater: { id, at: now() } }))
    if (claimed.updater?.id !== id) return 'live, updated by another session'

    // Read again now that this session holds the board: the meeting can have been marked private while it waited.
    const data = await readLines(s, claimed.lastLine - CONTEXT_LINES)
    if (data?.state !== 'live') return data?.state === 'private' ? PAUSED : SILENT
    const lines = takeLines(data.lines, claimed.lastLine)
    const lastLine = lines.at(-1)?.id ?? 0
    if (lastLine <= claimed.lastLine) return 'live'
    const spoken = lines.toSorted((a, b) => a.startSeconds - b.startSeconds)
    const reply = parseReply(await complete({ system: SYSTEM, prompt: promptFor(claimed, spoken), schema: REPLY_SCHEMA, canSend: () => isVisible(s) }))
    if (!(await isVisible(s))) return status
    const saved = await mutate(s, b => (b.updater?.id !== id ? b : {
      ...applyReply(b, reply, claimed),
      lastLine,
      updated: spoken.at(-1).time.slice(0, 5),
      updater: { id, at: now() },
    }))
    return saved.updater?.id === id ? 'live' : 'live, updated by another session'
  }

  return {
    get isOpen() { return session !== null },
    get status() { return status },

    /** Opens the board of the meeting recording now, or resumes it. With `edit.board`, only if it is that board.
     * Throws CallBoardError with a reason to show. */
    async open(edit) {
      const { binary, data } = await findLive()
      const dir = io.env.dir || `${io.home}/.cache/muesli-call-board`
      const made = await io.run(['/bin/mkdir', '-p', '-m', '700', dir])
      if (made.exitCode !== 0) throw new CallBoardError(`Could not create ${dir}.`)
      const { meeting, database } = data
      const s = { cli: binary, meeting, path: `${dir}/${encodeURIComponent(database).slice(-180)}-${meeting.id}.json` }
      const fresh = emptyBoard(meeting, `${meeting.id}-${now().toString(36)}`)
      const board = await mutate(s, b => {
        if (edit?.board && edit.board !== b.key) throw new CallBoardError('Nothing was changed. That board is not for the call recording now.')
        if (b !== fresh && edit?.changes?.length) requireBoard(b, edit.board)
        const title = b.title === b.meeting.title ? fresh.title : b.title
        const current = { ...b, title, meeting: fresh.meeting }
        return isEmptyEdit(edit) ? current : applyEdit(current, edit)
      }, fresh)
      await requireVisible(s)
      session = s
      status = 'live'
      return board
    },

    /** The board to show, or null when it is hidden or unreadable; `status` says which. */
    async board() {
      const s = requireStarted()
      return (await isVisible(s)) ? load(s) : null
    },

    async update(edit) {
      return changeOpen(edit?.board, b => applyEdit(b, edit))
    },

    async toggle(key, questionId) {
      return changeOpen(key, b => toggleAsked(b, questionId))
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
