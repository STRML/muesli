export type Item = { id: string; topic: string; text: string; priority?: 'high' | 'low'; asked?: boolean }
export type Board = {
  title: string
  context: string
  through: number
  recent: string[]
  updated: string
  now: string
  questions: Item[]
  answered: Item[]
  topics: Item[]
  agenda: Item[]
}
export type Section = { key: string; title: string; mark: string; canToggle: boolean; items: Item[] }
export const EDIT_SCHEMA: Record<string, unknown>
export function sections(board: Board): Section[]
export function numbered(board: Board): Item[]
