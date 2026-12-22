import { completeSimple } from "@oh-my-pi/pi-ai";
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";

import { type Board, EDIT_SCHEMA, numbered } from "../core/board.mjs";
import { type Complete, createEngine, type Engine } from "../core/engine.mjs";
import { nodeIO } from "../host/node.mjs";
import { boardLines } from "../core/text.mjs";

const WIDGET = "call-board";
const PERIOD_MS = 20_000;
const MAX_ROWS = 18;

export default function callBoard(pi: ExtensionAPI) {
	let engine: Engine | undefined;
	let timer: unknown;
	let isHidden = false;
	let shown: { board: string; ids: string[] } = { board: "", ids: [] };

	const complete = (ctx: ExtensionContext) => async ({ system, prompt, canSend }: Parameters<Complete>[0]) => {
		let failure = new Error("no model is signed in");
		for (const model of [ctx.models.resolve("@smol"), ctx.models.current()]) {
			if (!model) continue;
			if (!(await canSend())) throw new Error("the meeting is private");
			const reply = await completeSimple(
				model,
				{ systemPrompt: [system], messages: [{ role: "user", content: prompt, timestamp: Date.now() }] },
				{ apiKey: ctx.modelRegistry.resolver(model), maxTokens: 4000, signal: AbortSignal.timeout(40_000) },
			);
			if (reply.stopReason === "stop") return reply.content.map(part => (part.type === "text" ? part.text : "")).join("");
			failure = new Error(reply.errorMessage ?? `the model stopped early: ${reply.stopReason}`);
		}
		throw failure;
	};

	const draw = async (ctx: ExtensionContext) => {
		if (!engine?.isOpen) return null;
		const board = await engine.board();
		const status = engine.status;
		shown = { board: board?.key ?? "", ids: board ? numbered(board).map(question => question.id) : [] };
		if (isHidden) ctx.ui.setWidget(WIDGET, undefined);
		else ctx.ui.setWidget(WIDGET, () => ({
			render(width: number) {
				const rows = board ? boardLines(board, status, { width, color: true }) : [status];
				const hidden = rows.length - MAX_ROWS;
				return hidden > 0 ? [...rows.slice(0, MAX_ROWS), `  ${hidden} more lines: /call-board all`] : rows;
			},
		}));
		return board;
	};
	/** Draws, and returns the board only if it may still be shown. */
	const drawBoard = async (ctx: ExtensionContext) => {
		if (!engine?.isOpen) throw new Error("The call board is not open. Open it first.");
		const board = await draw(ctx);
		if (!board) throw new Error(engine.status);
		return board;
	};

	// The reason for a refusal can be that the board on screen has to be hidden.
	const redrawOnRefusal = async <T>(ctx: ExtensionContext, change: Promise<T>) => {
		try {
			return await change;
		} catch (error) {
			await draw(ctx);
			throw error;
		}
	};

	const open = async (ctx: ExtensionContext, edit?: object) => {
		engine ??= createEngine({ id: `omp-${process.pid}`, io: nodeIO(), complete: complete(ctx) });
		await redrawOnRefusal(ctx, engine.open(edit));
		isHidden = false;
		timer ??= ctx.setInterval(async () => {
			await engine?.tick();
			await draw(ctx);
		}, PERIOD_MS);
		return drawBoard(ctx);
	};

	const asText = (board: Board) => boardLines(board, engine?.status ?? "off", { ids: true }).join("\n");
	const answer = (text: string) => ({ content: [{ type: "text" as const, text }], details: {} });

	const verbs: Record<string, (ctx: ExtensionContext, rest: string) => Promise<void>> = {
		hide: async ctx => {
			isHidden = true;
			await draw(ctx);
		},
		all: async ctx => {
			pi.sendMessage({ customType: WIDGET, content: asText(await drawBoard(ctx)), display: true, attribution: "user" }, { triggerTurn: false });
		},
		asked: async (ctx, rest) => {
			const { board, ids } = shown;
			const id = ids[Number(rest) - 1];
			if (!id) throw new Error(`There is no question ${rest}.`);
			await redrawOnRefusal(ctx, engine!.toggle(board, id));
			await draw(ctx);
		},
	};

	pi.registerCommand("call-board", {
		description: "Live board for the call Muesli is recording. Also: asked <number>, all, hide",
		handler: async (args, ctx) => {
			const [verb = "", ...rest] = args.trim().split(/\s+/);
			try {
				if (Object.hasOwn(verbs, verb)) await verbs[verb](ctx, rest.join(" "));
				else await open(ctx, args.trim() ? { context: args.trim() } : undefined);
			} catch (error) {
				ctx.ui.notify(error instanceof Error ? error.message : String(error), "error");
			}
		},
	});

	pi.registerTool({
		name: "open_call_board",
		label: "Open call board",
		description:
			"Open the live call board for the meeting Muesli is recording now, optionally with a title, background and starting questions. The call transcript is then sent to the small model every 20 seconds, so call this only when the user asks for the board.",
		parameters: EDIT_SCHEMA as never,
		approval: "write",
		async execute(_id, params, _signal, _onUpdate, ctx) {
			return answer(asText(await open(ctx, params as object)));
		},
	});

	pi.registerTool({
		name: "update_call_board",
		label: "Update call board",
		description:
			"Change the open call board: add, answer, reprioritize or drop questions, track topics, edit the agenda, or give the live updater background. Returns the board.",
		parameters: EDIT_SCHEMA as never,
		approval: "write",
		async execute(_id, params, _signal, _onUpdate, ctx) {
			if (!engine) throw new Error("The call board is not open. Open it first.");
			await redrawOnRefusal(ctx, engine.update(params as object));
			return answer(asText(await drawBoard(ctx)));
		},
	});
}
