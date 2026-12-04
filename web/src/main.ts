import { ChangeSet, Compartment, EditorSelection, EditorState, StateEffect, Transaction } from '@codemirror/state';
import { EditorView, drawSelection, dropCursor, keymap } from '@codemirror/view';
import { defaultKeymap, history, indentLess, indentMore, invertedEffects, isolateHistory, redo, undo } from '@codemirror/commands';
import { autocompletion, closeBrackets, closeBracketsKeymap, completionKeymap, type CompletionContext } from '@codemirror/autocomplete';
import { bracketMatching, codeFolding, foldKeymap, indentOnInput, syntaxTree } from '@codemirror/language';
import { SearchQuery, findNext, findPrevious, getSearchQuery, openSearchPanel, search, searchKeymap, searchPanelOpen, setSearchQuery } from '@codemirror/search';
import { markdown } from '@codemirror/lang-markdown';
import { languages } from '@codemirror/language-data';
import { GFM } from '@lezer/markdown';
import type { SyntaxNode } from '@lezer/common';
import {
  blockQuoteExtension,
  bulletListExtension,
  clickLinkExtension,
  clickLinkHandler,
  codeBlockDecorationsExtension,
  dashExtension,
  defaultClickLinkHandler,
  defaultHideExtensions,
  emojiExtension,
  fixedTabWidthExtension,
  horizonalRuleExtension,
  prosemarkBaseThemeSetup,
  prosemarkMarkdownFormattingKeymap,
  prosemarkMarkdownSyntaxExtensions,
  revealBlockOnArrowExtension,
  softIndentExtension,
  taskExtension,
} from '@prosemark/core';
import { obsidian } from './syntax';
import { dispatchPinned } from './pin';
import { blocks, forgetEmbeds, startAfterProperties, nested, nestedBlocks, preload, reborn, refresh, reviewRanges, setEmbeds, track, type Payload } from './blocks';
import { ornaments } from './ornaments';
import { review, setHunks, setCard, pending, resetReview, type HunkSpec, type CardSpec } from './review';
import { notes, setNotes, setTint, type NoteSpec } from './notes';
import { stage, presenceTracker, present, sweep, play, land } from './stage';
import { post, step, type Edit, type Step } from './bridge';
import { heading, wrap } from './format';
import { outline } from './outline';
import { code } from './code';
import { matches } from './matches';
import { bridgeFiles } from './files';

let generation = 0;
let version = 0;
let log: ChangeSet[] = [];
let floor = 0;
const longest = 600;
const retained = 400;
let titles: string[] = [];
let scrolling = 0;
let lastSteps: Step[] = [];
let waiting: Record<string, Payload> | null = null;
let held: Record<string, unknown>[] | null = null;

function mapped(edits: Edit[], base: number): ChangeSet {
  const later = since(base);
  const length = later.length ? later[0].length : view.state.doc.length;
  const within = (pos: number) => Math.min(pos, length);
  let set = ChangeSet.of(edits.map(([from, to, insert]) => ({ from: within(from), to: within(to), insert })), length);
  for (const cs of later) set = set.map(cs);
  return set;
}

function since(base: number) {
  return log.slice(Math.max(0, base - floor));
}

function mapPos(pos: number, base: number, assoc = 1) {
  const later = since(base);
  if (later.length) pos = Math.min(pos, later[0].length);
  for (const cs of later) pos = cs.mapPos(pos, assoc);
  return Math.min(pos, view.state.doc.length);
}

function prune() {
  if (held || log.length <= longest) return;
  floor += log.length - retained;
  log.splice(0, log.length - retained);
}

function send(m: Record<string, unknown>) {
  if (held) held.push(m);
  else post(m);
}

const bridge = EditorView.updateListener.of((u) => {
  const { anchor, head } = u.state.selection.main;
  const steps: Step[] = [];
  let kind = 'do';
  for (const tr of u.transactions) {
    if (tr.isUserEvent('undo')) kind = 'undo';
    if (tr.isUserEvent('redo')) kind = 'redo';
    for (const e of tr.effects) if (e.is(step)) steps.push(e.value);
  }
  lastSteps = steps;
  if (u.docChanged) {
    log.push(u.changes);
    version += 1;
    prune();
    const changes: Edit[] = [];
    u.changes.iterChanges((fromA, toA, _fromB, _toB, inserted) => changes.push([fromA, toA, inserted.toString()]));
    send({ type: 'change', generation, version, changes, steps, kind, anchor, head });
  } else if (steps.length) {
    send({ type: 'change', generation, version, changes: [], steps, kind, anchor, head });
  } else if (u.selectionSet) {
    send({ type: 'select', generation, anchor, head });
  }
});

function viewport() {
  const { range, yMargin } = view.scrollSnapshot().value;
  post({ type: 'scroll', generation, top: range.head, shift: yMargin });
}

function restore(top: number, shift: number) {
  const snapshot = view.scrollSnapshot() as StateEffect<object> & { type: { of: (value: object) => StateEffect<object> } };
  const Target = snapshot.value.constructor as new (...args: unknown[]) => object;
  return snapshot.type.of(new Target(EditorSelection.cursor(top), 'start', 'start', shift, 0, true));
}

const editable = new Compartment();

function complete(context: CompletionContext) {
  const before = context.matchBefore(/\[\[[^\[\]\n|]*/);
  if (!before) return null;
  const query = before.text.slice(2).toLowerCase();
  const closing = context.state.sliceDoc(context.pos, context.pos + 2) === ']]';
  return {
    from: before.from + 2,
    options: titles
      .filter((t) => t.toLowerCase().includes(query))
      .map((t) => ({ label: t, apply: closing ? t : `${t}]]` })),
    validFor: /^[^\[\]\n|]*$/,
  };
}

const language = markdown({ codeLanguages: languages, extensions: [GFM, prosemarkMarkdownSyntaxExtensions, obsidian] });

function indentable(state: EditorState) {
  return state.selection.ranges.some((r) => {
    if (!r.empty && state.doc.lineAt(r.from).number !== state.doc.lineAt(r.to).number) return true;
    const line = state.doc.lineAt(r.head);
    const at = line.from + /^\s*/.exec(line.text)![0].length;
    return ([1, -1] as const).some((side) => {
      for (let node: SyntaxNode | null = syntaxTree(state).resolveInner(at, side); node; node = node.parent) {
        if (/^(ListItem|Blockquote|FencedCode|CodeBlock)$/.test(node.name)) return true;
      }
      return false;
    });
  });
}

const setup = [
  defaultHideExtensions,
  blockQuoteExtension,
  bulletListExtension,
  taskExtension,
  emojiExtension,
  horizonalRuleExtension,
  dashExtension,
  revealBlockOnArrowExtension,
  clickLinkExtension,
  defaultClickLinkHandler,
  fixedTabWidthExtension,
  softIndentExtension,
  codeBlockDecorationsExtension,
  dropCursor(),
  indentOnInput(),
  bracketMatching(),
  closeBrackets(),
  keymap.of([
    ...prosemarkMarkdownFormattingKeymap,
    ...closeBracketsKeymap,
    ...defaultKeymap.filter((b) => b.key !== 'Mod-[' && b.key !== 'Mod-]'),
    ...searchKeymap,
    ...foldKeymap,
    ...completionKeymap,
    { key: 'Tab', run: (v) => indentable(v.state) && indentMore(v), shift: (v) => indentable(v.state) && indentLess(v) },
  ]),
  codeFolding(),
  code,
];

nested(() => [language, setup, nestedBlocks, ornaments(() => {}), prosemarkBaseThemeSetup(), EditorView.lineWrapping]);
reviewRanges((state) => pending(state));

const extensions = [
  language,
  setup,
  search({ top: true }),
  matches,
  bridgeFiles(() => generation),
  EditorState.phrases.of({ next: 'Next', previous: 'Previous', all: 'All', 'match case': 'Match case', regexp: 'Regex', 'by word': 'Whole word', replace: 'Replace', 'replace all': 'Replace all', close: 'Close' }),
  blocks,
  history(),
  invertedEffects.of((tr) =>
    tr.effects.filter((e) => e.is(step)).map((e) => step.of({ ...e.value, dir: e.value.dir === 1 ? -1 : 1 })),
  ),
  keymap.of([
    { key: 'Mod-z', run: (v) => travel(v, true), preventDefault: true },
    { key: 'Mod-Shift-z', run: (v) => travel(v, false), preventDefault: true },
  ]),
  prosemarkBaseThemeSetup(),
  clickLinkHandler.of((url) => post({ type: 'link', url })),
  ornaments((title) => post({ type: 'note', title })),
  autocompletion({ override: [complete], icons: false }),
  review,
  notes,
  stage,
  presenceTracker,
  outline,
  drawSelection(),
  editable.of(EditorView.editable.of(true)),
  EditorView.lineWrapping,
  EditorView.contentAttributes.of({ spellcheck: 'true', autocorrect: 'on', autocapitalize: 'on' }),
  EditorView.domEventHandlers({
    scroll() {
      if (scrolling) return;
      scrolling = requestAnimationFrame(() => {
        scrolling = 0;
        viewport();
      });
    },
  }),
  EditorView.exceptionSink.of((e) => post({ type: 'error', message: String(e?.stack ?? e) })),
  bridge,
];

const view = new EditorView({
  parent: document.getElementById('page')!,
  dispatchTransactions: dispatchPinned,
  state: EditorState.create({ doc: '', extensions }),
});
track(view);

let group: number | undefined;

function travel(v: EditorView, back: boolean) {
  const go = back ? undo : redo;
  const undoBack = back ? redo : undo;
  lastSteps = [];
  if (!go(v)) return false;
  const turn = lastSteps.find((s) => s.group !== undefined)?.group;
  if (turn === undefined) return true;
  for (;;) {
    const mark = version;
    held = [];
    lastSteps = [];
    const moved = go(v);
    const same = moved && lastSteps.find((s) => s.group !== undefined)?.group === turn;
    if (moved && !same) undoBack(v);
    const sent = held;
    held = null;
    if (!same) {
      log.length = Math.max(0, mark - floor);
      version = mark;
      break;
    }
    sent.forEach(post);
  }
  return true;
}

export function commitEdits(set: ChangeSet, token: number | null) {
  view.dispatch({
    changes: set,
    effects: token === null ? [] : [step.of({ token, dir: 1, group })],
    annotations: [Transaction.userEvent.of(token === null ? 'quill.other' : 'quill.agent'), isolateHistory.of('full')],
  });
}

const quill = {
  view,
  load(text: string, gen: number, anchor = 0, top = 0, shift = 0) {
    land(view, false);
    present(view, null);
    resetReview();
    view.contentDOM.style.removeProperty('--nudge');
    generation = gen;
    version = 0;
    log = [];
    floor = 0;
    forgetEmbeds();
    reborn();
    preload(text);
    view.setState(EditorState.create({ doc: text, extensions, selection: { anchor: Math.min(anchor, text.length) } }));
    if (waiting) view.dispatch({ effects: setEmbeds.of(waiting) });
    const start = anchor === 0 ? startAfterProperties(view.state) : null;
    if (start !== null) view.dispatch({ selection: { anchor: start } });
    view.dispatch({ effects: restore(Math.min(top, text.length), shift) });
    waiting = null;
    requestAnimationFrame(viewport);
  },
  apply(edits: Edit[], base: number, token: number | null) {
    land(view, true);
    group = undefined;
    commitEdits(mapped(edits, base), token);
  },
  mark(token: number) {
    land(view, true);
    view.dispatch({ effects: step.of({ token, dir: 1 }), annotations: isolateHistory.of('full') });
  },
  select(anchor: number, head: number, base: number) {
    view.dispatch({ selection: { anchor: mapPos(anchor, base), head: mapPos(head, base) } });
  },
  reveal(pos: number, base: number) {
    view.dispatch({ effects: EditorView.scrollIntoView(mapPos(pos, base), { y: 'nearest', yMargin: 96 }) });
  },
  hunks(list: HunkSpec[], focused: number | null, base: number) {
    view.dispatch({ effects: setHunks.of({ list: list.map((h) => ({ ...h, from: mapPos(h.from, base, -1), to: mapPos(h.to, base) })), focused }) });
  },
  card(spec: CardSpec | null, base: number) {
    view.dispatch({ effects: setCard.of(spec && { ...spec, from: mapPos(spec.from, base, -1), to: mapPos(spec.to, base) }) });
  },
  notes(list: NoteSpec[], active: number | null, busy: boolean, base: number) {
    view.dispatch({ effects: setNotes.of({ list: list.map((n) => ({ ...n, from: mapPos(n.from, base, -1), to: mapPos(n.to, base) })), active, busy }) });
  },
  present(from: number | null, to: number, base: number) {
    present(view, from === null ? null : { from: mapPos(from, base), to: mapPos(to, base) });
  },
  sweep() { sweep(view); },
  tint(from: number | null, to: number, base: number) {
    view.dispatch({ effects: setTint.of(from === null ? null : { from: mapPos(from, base), to: mapPos(to, base, -1) }) });
  },
  play(edits: Edit[], base: number, token: number | null, turn: number | null, quick = false) {
    play(view, mapped(edits, base), token, (set, t) => {
      group = turn ?? undefined;
      commitEdits(set, t);
      group = undefined;
    }, quick);
  },
  land() { land(view, true); },
  titles(list: string[]) { titles = list; },
  embeds(found: Record<string, Payload>, early = false) {
    if (early) {
      waiting = { ...(waiting ?? {}), ...found };
      return;
    }
    refresh(view, [setEmbeds.of(found)]);
  },
  editable(on: boolean) { view.dispatch({ effects: editable.reconfigure(EditorView.editable.of(on)) }); },
  undo() { land(view, true); travel(view, true); },
  redo() { land(view, true); travel(view, false); },
  wrap(marker: string) { wrap(view, marker); },
  heading(level: number) { heading(view, level); },
  focus() { view.focus(); },
  insert(text: string) {
    land(view, true);
    view.dispatch(view.state.replaceSelection(text), { scrollIntoView: true, userEvent: 'input.paste' });
  },
  find(action: string) {
    const root = document.documentElement.dataset;
    const replacing = root.find === 'replace' && searchPanelOpen(view.state);
    if (action === 'replace') root.find = 'replace';
    else if (action === 'show' || !replacing) root.find = 'find';
    if (action === 'show' || action === 'replace') {
      openSearchPanel(view);
      return;
    }
    if (action === 'selection') {
      const { from, to } = view.state.selection.main;
      if (to > from) view.dispatch({ effects: setSearchQuery.of(new SearchQuery({ ...getSearchQuery(view.state), search: view.state.sliceDoc(from, to) })) });
      return;
    }
    (action === 'next' ? findNext : findPrevious)(view);
  },
  text() { return view.state.doc.toString(); },
  face(name: string) {
    document.documentElement.dataset.face = name;
    view.dispatch({ selection: view.state.selection });
  },
};

(window as any).quill = quill;
const warn = console.warn.bind(console);
console.warn = (...args: unknown[]) => {
  post({ type: 'error', message: args.map(String).join(' ') });
  warn(...args);
};
window.addEventListener('error', (e) => post({ type: 'error', message: String(e.error?.stack ?? e.message) }));
post({ type: 'ready' });
