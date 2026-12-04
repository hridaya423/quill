import type { EditorState } from '@codemirror/state';
import { getSearchQuery, searchPanelOpen } from '@codemirror/search';
import { EditorView } from '@codemirror/view';

const most = 999;

function tally(state: EditorState) {
  const query = getSearchQuery(state);
  if (!query.search) return '';
  if (!query.valid) return 'No matches';
  const { from, to } = state.selection.main;
  const cursor = query.getCursor(state);
  let total = 0;
  let current = 0;
  for (let m = cursor.next(); !m.done && total <= most; m = cursor.next()) {
    total += 1;
    if (m.value.from === from && m.value.to === to) current = total;
  }
  if (!total) return 'No matches';
  const all = total > most ? `${most}+` : String(total);
  if (current && current <= most) return `${current} of ${all}`;
  return total === 1 ? '1 match' : `${all} matches`;
}

export const matches = EditorView.updateListener.of((u) => {
  if (!searchPanelOpen(u.state)) return;
  if (!u.docChanged && !u.selectionSet && searchPanelOpen(u.startState) && getSearchQuery(u.startState) === getSearchQuery(u.state)) return;
  const field = u.view.dom.querySelector('.cm-search [name=search]');
  if (!field) return;
  let el = field.parentElement!.querySelector('.cm-search-count');
  if (!el) {
    el = document.createElement('span');
    el.className = 'cm-search-count';
    el.setAttribute('aria-live', 'polite');
    field.after(el);
  }
  const text = tally(u.state);
  if (el.textContent !== text) el.textContent = text;
});
