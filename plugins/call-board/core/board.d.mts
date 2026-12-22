export type Item = { id: string; topic: string; text: string; priority?: 'high' | 'low'; asked?: boolean }
export type Board = {
  key: string
  meeting: { id: number; title: string; startTime: string }
  title: string
  context: string
  lastLine: number
  updated: string
  now: string
  questions: Item[]
  answered: Item[]
  topics: Item[]
  agenda: Item[]
}
export type Section = { key: string; title: string; mark: string; canToggle: boolean; items: Item[] }
export const EDIT_SCHEMA: Record<string, unknown>
export function headingOf(board: Board, status: string): string
export function sections(board: Board): Section[]
export function numbered(board: Board): Item[]
