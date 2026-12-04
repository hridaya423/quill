import { StateEffect, StateField, type Range } from '@codemirror/state';
import { Decoration, EditorView, ViewPlugin, WidgetType, type ViewUpdate } from '@codemirror/view';
import { local, place, post } from './bridge';
import { blockEnd, claim, onSettle, textBox } from './layout';

export type HunkSpec = { id: number; from: number; to: number; flagged: boolean };
export type CardSpec = { id: number; from: number; to: number; old: string; flags: string[]; by: string | null; versions: string[]; shown: number };
type Hunks = { list: HunkSpec[]; focused: number | null };

export const setHunks = StateEffect.define<Hunks>();
export const setCard = StateEffect.define<CardSpec | null>();

const arrived = new Map<number, number>();

const hunks = StateField.define<Hunks>({
  create: () => ({ list: [], focused: null }),
  update(value, tr) {
    for (const e of tr.effects) if (e.is(setHunks)) return e.value;
    if (!tr.docChanged) return value;
    return {
      focused: value.focused,
      list: value.list.map((h) => ({ ...h, from: tr.changes.mapPos(h.from, -1), to: tr.changes.mapPos(h.to, 1) })),
    };
  },
  provide: (field) =>
    EditorView.decorations.compute([field], (state) => {
      const { list, focused } = state.field(field);
      const now = performance.now();
      const ranges: Range<Decoration>[] = [];
      for (const h of list) {
        if (!arrived.has(h.id)) arrived.set(h.id, now);
        const on = h.id === focused;
        const fresh = now - arrived.get(h.id)! < 400;
        if (h.to > h.from) {
          const cls = ['cm-hunk', h.flagged ? 'cm-hunk-flagged' : '', on ? 'cm-hunk-on' : ''].join(' ');
          ranges.push(Decoration.mark({ class: cls, attributes: { 'data-hunk': String(h.id) } }).range(h.from, h.to));
        }
        const first = state.doc.lineAt(h.from).number;
        const last = state.doc.lineAt(Math.max(h.from, h.to - 1)).number;
        for (let n = first; n <= last; n++) {
          const line = state.doc.line(n);
          if (line.length === 0 && n !== first) continue;
          const cls = ['cm-hunk-line', on ? 'cm-hunk-line-on' : '', fresh ? 'cm-hunk-line-fresh' : ''].join(' ');
          ranges.push(Decoration.line({ class: cls }).range(line.from));
        }
      }
      return Decoration.set(ranges, true);
    }),
});

export function pending(state: import('@codemirror/state').EditorState) {
  return state.field(hunks, false)?.list ?? [];
}

const card = StateField.define<CardSpec | null>({
  create: () => null,
  update(value, tr) {
    for (const e of tr.effects) if (e.is(setCard)) return e.value;
    if (!value || !tr.docChanged) return value;
    return { ...value, from: tr.changes.mapPos(value.from, -1), to: tr.changes.mapPos(value.to, 1) };
  },
});

const setRoom = StateEffect.define<number | null>();

const room = StateField.define<number | null>({
  create: () => null,
  update(value, tr) {
    for (const e of tr.effects) {
      if (e.is(setRoom)) value = e.value;
      else if (e.is(setCard) && e.value?.id !== tr.startState.field(card)?.id) value = null;
    }
    return value;
  },
});

class Room extends WidgetType {
  constructor(readonly height: number) {
    super();
  }

  eq(other: Room) {
    return other.height === this.height;
  }

  toDOM() {
    const el = document.createElement('div');
    el.className = 'cm-gloss-room';
    el.style.height = `${this.height}px`;
    return el;
  }

  get estimatedHeight() {
    return this.height;
  }
}

const below = EditorView.decorations.compute([card, room], (state) => {
  const spec = state.field(card);
  const height = state.field(room);
  if (!spec || height === null) return Decoration.none;
  const at = blockEnd(state, Math.max(spec.from, spec.to - 1));
  return Decoration.set([Decoration.widget({ widget: new Room(height), block: true, side: 1 }).range(at)]);
});

const shift = EditorView.editorAttributes.compute([hunks, card], (state) => ({
  class: state.field(hunks).list.length || state.field(card) ? 'cm-with-review' : '',
}));

function text(el: HTMLElement, tag: string, cls: string, content: string) {
  const node = document.createElement(tag);
  node.className = cls;
  node.textContent = content;
  el.appendChild(node);
  return node;
}

function button(label: string, title: string, run: () => void) {
  const b = document.createElement('button');
  b.textContent = label;
  b.title = title;
  b.addEventListener('mousedown', (e) => e.preventDefault());
  b.addEventListener('click', run);
  return b;
}

const structure = (spec: CardSpec) =>
  JSON.stringify([spec.id, spec.old, spec.versions.length > 1 ? null : spec.by, spec.versions, spec.flags]);

const gloss = ViewPlugin.fromClass(
  class {
    el: HTMLElement | null = null;
    key = '';
    id: number | null = null;
    whos: HTMLElement[] = [];
    unsettle: () => void;

    constructor(readonly view: EditorView) {
      this.unsettle = onSettle(view, () => this.measure());
      this.sync();
    }

    update(u: ViewUpdate) {
      if (u.startState.field(card) !== u.state.field(card)) this.sync();
      else if (this.el && (u.geometryChanged || u.viewportChanged || u.docChanged || u.startState.field(room) !== u.state.field(room))) this.measure();
    }

    drop() {
      this.el?.remove();
      this.el = null;
      this.id = null;
      this.key = '';
    }

    sync() {
      const spec = this.view.state.field(card);
      if (!spec) {
        this.drop();
        claim(this.view, null);
        return;
      }
      const key = structure(spec);
      if (this.el && this.key === key) this.whos.forEach((b, i) => b.setAttribute('aria-pressed', String(i === spec.shown)));
      else {
        const again = this.id === spec.id && !!this.el?.classList.contains('cm-gloss-shown');
        this.drop();
        const el = this.build(spec);
        el.hidden = true;
        if (again) el.classList.add('cm-gloss-shown');
        this.view.scrollDOM.appendChild(el);
        this.el = el;
        this.id = spec.id;
        this.key = key;
      }
      this.measure();
    }

    build(spec: CardSpec) {
      const el = document.createElement('div');
      el.className = 'cm-gloss';
      el.setAttribute('role', 'group');
      el.setAttribute('aria-label', spec.old ? `Replaced: ${spec.old}` : 'Added text');
      this.whos = [];
      if (spec.versions.length > 1) {
        const line = document.createElement('div');
        line.className = 'cm-gloss-by cm-gloss-versions';
        spec.versions.forEach((name, i) => {
          if (i) line.append(' · ');
          const b = button(name, `Show ${name}’s version (← →)`, () => post({ type: 'flip', id: spec.id, to: i }));
          b.setAttribute('aria-pressed', String(i === spec.shown));
          line.appendChild(b);
          this.whos.push(b);
        });
        el.appendChild(line);
      } else if (spec.by) text(el, 'div', 'cm-gloss-by', spec.by);
      if (spec.old) text(el, 'div', 'cm-gloss-old', spec.old);
      else text(el, 'div', 'cm-gloss-added', 'Added');
      for (const flag of spec.flags) text(el, 'div', 'cm-gloss-flag', flag);
      const actions = document.createElement('div');
      actions.className = 'cm-gloss-actions';
      actions.append(
        button('Keep', 'Keep this change (⌘↩)', () => post({ type: 'keep', id: spec.id })),
        button('Revert', 'Put the old words back (⌘⌫)', () => post({ type: 'revert', id: spec.id })),
      );
      el.appendChild(actions);
      el.addEventListener('mouseenter', () => post({ type: 'cardHover', on: true }));
      el.addEventListener('mouseleave', () => post({ type: 'cardHover', on: false }));
      return el;
    }

    measure() {
      if (!this.el) return;
      this.view.requestMeasure({
        key: this,
        read: (view) => {
          const spec = view.state.field(card);
          if (!spec) return null;
          const length = view.state.doc.length;
          const from = Math.min(spec.from, length);
          const start = view.coordsAtPos(from, 1) ?? view.coordsAtPos(from, -1);
          if (!start) return null;
          const box = textBox(view);
          const end = view.coordsAtPos(blockEnd(view.state, Math.max(spec.from, spec.to - 1)), -1) ?? start;
          return { top: start.top, bottom: end.bottom, room: box.edge - box.right - 44, textLeft: box.left, textRight: box.right };
        },
        write: (m, view) => {
          const el = this.el;
          if (!el) return;
          if (!m) {
            el.hidden = true;
            claim(view, null);
            return;
          }
          el.hidden = false;
          const side = m.room >= 150;
          el.classList.toggle('cm-gloss-boxed', !side);
          el.style.width = `${side ? Math.min(220, m.room) : Math.min(300, m.textRight - m.textLeft)}px`;
          const spot = local(view.scrollDOM, side ? { left: m.textRight + 24, top: m.top + 3 } : { left: m.textLeft, top: m.bottom + 8 });
          place(el, spot.left, spot.top);
          const tall = el.offsetHeight;
          if (!el.classList.contains('cm-gloss-shown')) {
            el.getBoundingClientRect();
            el.classList.add('cm-gloss-shown');
          }
          claim(view, { top: spot.top, bottom: spot.top + tall });
          const height = side ? null : tall + 16;
          if (height !== view.state.field(room)) queueMicrotask(() => view.dispatch({ effects: setRoom.of(height) }));
        },
      });
    }

    destroy() {
      this.unsettle();
      this.drop();
      claim(this.view, null);
    }
  },
);

let hovered: number | null = null;

export function resetReview() {
  arrived.clear();
  hovered = null;
}

function enter(id: number | null) {
  if (id === hovered) return;
  hovered = id;
  post({ type: 'hover', id });
}

const hover = EditorView.domEventHandlers({
  mousemove(event, view) {
    const list = view.state.field(hunks).list;
    if (list.length === 0) {
      enter(null);
      return false;
    }
    const pos = view.posAtCoords({ x: event.clientX, y: event.clientY });
    const hit = pos === null ? null : list.find((h) => pos >= h.from && pos <= Math.max(h.to, h.from + 1) && (h.to > h.from || view.state.doc.lineAt(h.from).number === view.state.doc.lineAt(pos).number));
    enter(hit?.id ?? null);
    return false;
  },
  mouseleave() {
    enter(null);
    return false;
  },
});

export const review = [hunks, card, room, below, shift, gloss, hover];
