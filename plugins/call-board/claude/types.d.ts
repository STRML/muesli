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

declare module 'claude-code' {
  interface PluginState {
    'call-board': { board: Shaped<Board | null>; status: Shaped<string> }
  }
}
