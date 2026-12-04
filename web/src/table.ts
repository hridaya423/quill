import type { EditorState } from '@codemirror/state';
import type { SyntaxNode } from '@lezer/common';

type Part = string | { tag: string; cls?: string; data?: Record<string, string>; parts: Part[] };
type Cell = { at: number; parts: Part[] };
export type TableModel = { align: string[]; head: Cell[]; body: Cell[][] };

const markup = /^(EmphasisMark|CodeMark|StrikethroughMark|HighlightMark|WikiMark|LinkMark|CommentMark|Comment)$/;
const wrappers: Record<string, string> = { Emphasis: 'em', StrongEmphasis: 'strong', Strikethrough: 'del', Highlight: 'mark' };
const unsafe = /^(javascript|data|vbscript):/i;

function link(url: string, parts: Part[]): Part[] {
  if (unsafe.test(url.replace(/[\u0000- ]/g, ''))) return parts;
  return [{ tag: 'span', cls: 'cm-table-link', data: { url }, parts }];
}

function inline(state: EditorState, node: SyntaxNode, from: number, to: number): Part[] {
  const out: Part[] = [];
  let at = from;
  for (let child = node.firstChild; child; child = child.nextSibling) {
    if (child.to <= from || child.from >= to) continue;
    if (child.from > at) out.push(state.sliceDoc(at, child.from));
    out.push(...one(state, child));
    at = child.to;
  }
  if (to > at) out.push(state.sliceDoc(at, to));
  return out;
}

function one(state: EditorState, node: SyntaxNode): Part[] {
  const { name, from, to } = node;
  const source = state.sliceDoc(from, to);
  if (markup.test(name)) return [];
  if (wrappers[name]) return [{ tag: wrappers[name], cls: name === 'Highlight' ? 'cm-highlight' : undefined, parts: inline(state, node, from, to) }];
  if (name === 'Escape') return [source.slice(1)];
  if (name === 'InlineCode') {
    const marks = node.getChildren('CodeMark');
    const code = marks.length >= 2 ? state.sliceDoc(marks[0].to, marks[marks.length - 1].from) : source;
    return [{ tag: 'code', cls: 'cm-inline-code', parts: [code.replace(/\\\|/g, '|')] }];
  }
  if (name === 'Link' || name === 'Image') {
    const marks = node.getChildren('LinkMark');
    const url = node.getChild('URL');
    if (marks.length < 2 || !url) return [source];
    const label = inline(state, node, marks[0].to, marks[1].from);
    return name === 'Image' ? label : link(state.sliceDoc(url.from, url.to), label);
  }
  if (name === 'Autolink') {
    const url = node.getChild('URL');
    if (!url) return [source];
    const address = state.sliceDoc(url.from, url.to);
    return link(address, [address]);
  }
  if (name === 'URL') return link(/^www\./i.test(source) ? `https://${source}` : source, [source]);
  if (name === 'WikiLink' || name === 'Embed') {
    const target = node.getChild('WikiTarget');
    if (!target) return [source];
    const note = state.sliceDoc(target.from, target.to).replace(/\\$/, '').trim();
    const alias = node.getChild('WikiAlias');
    return [{ tag: 'span', cls: 'cm-wikilink', data: { note }, parts: [alias ? state.sliceDoc(alias.from, alias.to) : note] }];
  }
  if (name === 'HTMLTag') return /^<br\b/i.test(source) ? [{ tag: 'br', parts: [] }] : [];
  if (name === 'Tag') return [{ tag: 'span', cls: 'cm-tag', parts: [source] }];
  if (name === 'FootnoteRef') return [{ tag: 'sup', cls: 'cm-footnote', parts: [source.slice(2, -1)] }];
  if (name === 'BlockId') return [];
  return [source];
}

function cells(state: EditorState, row: SyntaxNode, base: number): Cell[] {
  const out: Cell[] = [];
  let open: SyntaxNode | null = null;
  let first = true;
  const push = (end: number) => {
    out.push(open ? { at: open.from - base, parts: inline(state, open, open.from, open.to) } : { at: end - base, parts: [] });
    open = null;
  };
  for (let child = row.firstChild; child; child = child.nextSibling) {
    if (child.name === 'TableCell') open = child;
    else if (child.name === 'TableDelimiter' && !(first && child.from === row.from)) push(child.from);
    first = false;
  }
  if (open) push(row.to);
  return out;
}

export function tableModel(state: EditorState, node: SyntaxNode): TableModel | null {
  const header = node.getChild('TableHeader');
  const rule = node.getChild('TableDelimiter');
  if (!header || !rule) return null;
  const align = state
    .sliceDoc(rule.from, rule.to)
    .trim()
    .replace(/^\||\|$/g, '')
    .split('|')
    .map((c) => {
      const mark = c.trim();
      if (mark.startsWith(':') && mark.endsWith(':')) return 'center';
      return mark.endsWith(':') ? 'right' : mark.startsWith(':') ? 'left' : '';
    });
  const fit = (row: SyntaxNode) => {
    const found = cells(state, row, node.from);
    return align.map((_, i) => found[i] ?? { at: row.to - node.from, parts: [] });
  };
  return { align, head: fit(header), body: node.getChildren('TableRow').map(fit) };
}

function append(parent: HTMLElement, parts: Part[]) {
  for (const part of parts) {
    if (typeof part === 'string') {
      parent.append(part);
      continue;
    }
    const el = parent.appendChild(document.createElement(part.tag));
    if (part.cls) el.className = part.cls;
    Object.assign(el.dataset, part.data ?? {});
    append(el, part.parts);
  }
}

export function tableElement(model: TableModel) {
  const table = document.createElement('table');
  const row = (parent: HTMLElement, list: Cell[], tag: 'th' | 'td') => {
    const tr = parent.appendChild(document.createElement('tr'));
    list.forEach((cell, i) => {
      const el = tr.appendChild(document.createElement(tag));
      el.dataset.at = String(cell.at);
      if (model.align[i]) el.style.textAlign = model.align[i];
      append(el, cell.parts);
    });
  };
  row(table.appendChild(document.createElement('thead')), model.head, 'th');
  const body = table.appendChild(document.createElement('tbody'));
  for (const list of model.body) row(body, list, 'td');
  return table;
}
