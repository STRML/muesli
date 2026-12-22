import type { Board } from './board.mjs'

export function boardLines(board: Board, status: string, options?: { width?: number; color?: boolean; ids?: boolean }): string[]
