// The board as lines of text, for terminals and for agents to read.

import { sections } from './board.mjs'

// Item text comes from a call transcript, so control characters are removed before it reaches a terminal.
const clean = text => String(text).replace(/\p{Cc}/gu, ' ')

function wrap(text, width, indent) {
  const rows = []
  let row = ''
  for (const word of text.split(/\s+/)) {
    if (row && row.length + 1 + word.length > width) {
      rows.push(row)
      row = indent + word
    } else {
      row = row ? `${row} ${word}` : word
    }
  }
  return [...rows, row]
}

/** ids: show the board's id and each item's, for an agent that will edit the board. */
export function boardLines(board, status, { width = 80, color = false, ids = false } = {}) {
  const bold = text => (color ? `\x1b[1m${text}\x1b[22m` : text)
  const dim = text => (color ? `\x1b[2m${text}\x1b[22m` : text)
  const heading = [clean(board.title), board.updated && `updated ${board.updated}`, status].filter(Boolean).join(', ')
  const lines = [...(ids ? [`Board ${board.key}`] : []), ...wrap(heading, width, '').map(dim)]
  const top = lines.length
  if (board.now) lines.push(...wrap(`Now: ${clean(board.now)}`, width, '  '))
  let number = 0
  for (const section of sections(board)) {
    lines.push('', bold(`${section.title} (${section.items.length})`))
    for (const item of section.items) {
      const label = section.canToggle ? `${section.mark} ${++number}.` : section.mark
      const words = clean([item.topic, item.text].filter(Boolean).join(': ')) + (ids ? ` [${clean(item.id)}]` : '')
      const rows = wrap(`${label} ${words}`, width, '    ')
      lines.push(...(section.key === 'asked' ? rows.map(dim) : rows))
    }
  }
  if (lines.length === top) lines.push('', dim('Listening. Questions and answers show up here.'))
  return lines
}
