import type { Board } from './board.mjs'

export type IO = {
  home: string
  env: { cli?: string; dir?: string }
  run(argv: string[]): Promise<{ exitCode: number; stdout: string }>
  read(path: string): Promise<string>
  write(path: string, text: string): Promise<void>
}
export type Complete = (request: { system: string; prompt: string; schema: Record<string, unknown>; canSend: () => Promise<boolean> }) => Promise<string>
export type Engine = {
  readonly isOpen: boolean
  readonly status: string
  open(edit?: object, meetingId?: number): Promise<Board>
  board(): Promise<Board | null>
  update(edit: object): Promise<Board>
  toggle(id: string): Promise<Board>
  tick(): Promise<string>
}
export class CallBoardError extends Error {}
export function createEngine(options: { io: IO; complete: Complete; id: string; now?: () => number }): Engine
