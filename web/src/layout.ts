import { syntaxTree } from '@codemirror/language';
import type { EditorState } from '@codemirror/state';
import type { EditorView } from '@codemirror/view';
import type { SyntaxNode } from '@lezer/common';

export function blockEnd(state: EditorState, pos: number) {
  const line = state.doc.lineAt(Math.min(pos, state.doc.length));
  for (let node: SyntaxNode | null = syntaxTree(state).resolveInner(line.to, -1); node; node = node.parent) {
    if (node.name === 'Table' && node.parent?.name === 'Document') return state.doc.lineAt(node.to).to;
  }
  return line.to;
}

export function textBox(view: EditorView) {
  const style = getComputedStyle(view.contentDOM);
  const width = view.scrollDOM.clientWidth;
  const column = Math.min(width, parseFloat(style.maxWidth) || width);
  const shifted = view.dom.classList.contains('cm-with-review') || view.dom.classList.contains('cm-with-notes');
  const scroller = view.scrollDOM.getBoundingClientRect();
  const start = scroller.left + Math.max(0, (width - column - (shifted ? 300 : 0)) / 2);
  const pad = parseFloat(style.paddingLeft) || 0;
  return { left: start + pad, right: start + column - (parseFloat(style.paddingRight) || 0), edge: scroller.left + width, bar: Math.min(34, pad - 30) };
}

type Band = { top: number; bottom: number } | null;

const bands = new WeakMap<EditorView, Band>();
const watchers = new WeakMap<EditorView, () => void>();

export const claimed = (view: EditorView) => bands.get(view) ?? null;

export function claim(view: EditorView, band: Band) {
  const old = claimed(view);
  if (old?.top === band?.top && old?.bottom === band?.bottom) return;
  bands.set(view, band);
  watchers.get(view)?.();
}

export function watch(view: EditorView, run: () => void) {
  watchers.set(view, run);
  return () => { watchers.delete(view); };
}

export function onSettle(view: EditorView, run: () => void) {
  const settled = (event: TransitionEvent) => {
    if (event.target === view.contentDOM) run();
  };
  view.contentDOM.addEventListener('transitionend', settled);
  return () => view.contentDOM.removeEventListener('transitionend', settled);
}
