import type { Complete, IO } from '../core/engine.mjs'

export function nodeIO(): IO
export function cliModel(name: string, model?: string): Complete
export const MODEL_CLI_NAMES: string[]
