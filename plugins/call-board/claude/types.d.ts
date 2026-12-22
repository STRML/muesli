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

declare module 'claude-code' {
  interface PluginState {
    'call-board': { board: Shaped<Board | null>; status: Shaped<string> }
  }
}
