import { StateEffect, StateField, type Range } from '@codemirror/state';
import { Decoration, EditorView, ViewPlugin, WidgetType, type ViewUpdate } from '@codemirror/view';
import { local, place, post } from './bridge';
import { blockEnd, claimed, onSettle, textBox, watch } from './layout';

export type NoteSpec = { id: number; from: number; to: number; lens: string | null; note: string; reply?: boolean };
type Notes = { list: NoteSpec[]; active: number | null; busy: boolean };

export const setNotes = StateEffect.define<Notes>();

const field = StateField.define<Notes>({
  create: () => ({ list: [], active: null, busy: false }),
  update(value, tr) {
    for (const e of tr.effects) if (e.is(setNotes)) return e.value;
    if (!tr.docChanged) return value;
    return { ...value, list: value.list.map((n) => ({ ...n, from: tr.changes.mapPos(n.from, 1), to: tr.changes.mapPos(n.to, -1) })) };
  },
  provide: (f) => [
    EditorView.decorations.compute([f], (state) => {
      const { list, active } = state.field(f);
      const ranges: Range<Decoration>[] = list
        .filter((n) => n.to > n.from && !n.reply)
        .map((n) => Decoration.mark({ class: n.id === active ? 'cm-note cm-note-on' : 'cm-note' }).range(n.from, n.to));
      return Decoration.set(ranges, true);
    }),
    EditorView.editorAttributes.compute([f], (state) => ({ class: state.field(f).list.length ? 'cm-with-notes' : '' })),
  ],
});

const setRooms = StateEffect.define<ReadonlyMap<number, number>>();

const rooms = StateField.define<ReadonlyMap<number, number>>({
  create: () => new Map(),
  update(value, tr) {
    for (const e of tr.effects) if (e.is(setRooms)) return e.value;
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
    el.className = 'cm-note-room';
    el.style.height = `${this.height}px`;
    return el;
  }

  get estimatedHeight() {
    return this.height;
  }
}

const below = EditorView.decorations.compute([field, rooms], (state) => {
  const heights = state.field(rooms);
  const lines = new Map<number, number>();
  for (const n of state.field(field).list) {
    const height = heights.get(n.id);
    if (height === undefined) continue;
    const at = blockEnd(state, n.to);
    lines.set(at, (lines.get(at) ?? 0) + height);
  }
  return Decoration.set([...lines].map(([at, height]) => Decoration.widget({ widget: new Room(height), block: true, side: 2 }).range(at)), true);
});

const same = (a: ReadonlyMap<number, number>, b: ReadonlyMap<number, number>) => a.size === b.size && [...a].every(([id, h]) => b.get(id) === h);

function card(note: NoteSpec) {
  const el = document.createElement('div');
  el.className = note.reply ? 'cm-note-card cm-note-reply' : 'cm-note-card';
  if (note.reply) {
    const by = document.createElement('div');
    by.className = 'cm-note-lens';
    by.textContent = 'Reply';
    el.appendChild(by);
  } else if (note.lens) {
    const lens = document.createElement('div');
    lens.className = 'cm-note-lens';
    lens.textContent = note.lens;
    el.appendChild(lens);
  }
  const body = document.createElement('div');
  body.className = 'cm-note-body';
  body.textContent = note.note;
  el.appendChild(body);
  const actions = document.createElement('div');
  actions.className = 'cm-note-actions';
  const dismiss = document.createElement('button');
  dismiss.textContent = 'Dismiss';
  dismiss.addEventListener('mousedown', (e) => e.preventDefault());
  dismiss.addEventListener('click', () => post({ type: 'dismissNote', id: note.id }));
  if (!note.reply) {
    const apply = document.createElement('button');
    apply.className = 'cm-note-apply';
    apply.textContent = 'Apply';
    apply.addEventListener('mousedown', (e) => e.preventDefault());
    apply.addEventListener('click', () => post({ type: 'applyNote', id: note.id }));
    actions.append(apply);
  }
  actions.append(dismiss);
  el.appendChild(actions);
  el.addEventListener('mouseenter', () => post({ type: 'noteHover', id: note.id }));
  el.addEventListener('mouseleave', () => post({ type: 'noteHover', id: null }));
  return el;
}

const margin = ViewPlugin.fromClass(
  class {
    cards = new Map<number, HTMLElement>();
    gone = false;
    unwatch: () => void;
    unsettle: () => void;

    constructor(readonly view: EditorView) {
      this.unwatch = watch(view, () => {
        if (this.cards.size) this.measure();
      });
      this.unsettle = onSettle(view, () => {
        if (this.cards.size) this.measure();
      });
      this.sync();
    }

    update(u: ViewUpdate) {
      if (u.startState.field(field) !== u.state.field(field)) this.sync();
      else if (this.cards.size && (u.geometryChanged || u.viewportChanged || u.docChanged || u.startState.field(rooms) !== u.state.field(rooms))) this.measure();
    }

    sync() {
      const { list, active, busy } = this.view.state.field(field);
      const wanted = new Set(list.map((n) => n.id));
      for (const [id, el] of this.cards) {
        if (!wanted.has(id)) {
          el.remove();
          this.cards.delete(id);
        }
      }
      for (const note of list) {
        let el = this.cards.get(note.id);
        if (!el) {
          el = card(note);
          el.hidden = true;
          this.view.scrollDOM.appendChild(el);
          this.cards.set(note.id, el);
        }
        el.classList.toggle('cm-note-card-on', note.id === active);
        const apply = el.querySelector<HTMLButtonElement>('.cm-note-apply');
        if (apply) {
          apply.disabled = busy;
          apply.title = busy ? 'Wait for the current request to finish' : 'Ask Quill to make this edit';
        }
      }
      this.measure();
    }

    measure() {
      this.view.requestMeasure({
        key: this,
        read: (view) => {
          const box = textBox(view);
          const room = box.edge - box.right - 52;
          const side = room >= 150;
          const length = view.state.doc.length;
          const list = [...view.state.field(field).list].sort((a, b) => a.from - b.from || a.id - b.id);
          const spots = list.map((n) => {
            const start = view.coordsAtPos(Math.min(n.from, length), 1);
            if (!start) return { id: n.id, top: null };
            if (side) return { id: n.id, top: start.top + 4 };
            const end = view.coordsAtPos(blockEnd(view.state, n.to), -1) ?? start;
            return { id: n.id, top: end.bottom + 8 };
          });
          return { side, spots, x: side ? box.right + 40 : box.left, width: side ? Math.min(220, room) : Math.min(300, box.right - box.left) };
        },
        write: (m, view) => {
          for (const spot of m.spots) {
            const el = this.cards.get(spot.id);
            if (!el) continue;
            el.hidden = spot.top === null;
            el.classList.toggle('cm-note-boxed', !m.side);
            el.style.width = `${m.width}px`;
          }
          const band = claimed(view);
          const known = view.state.field(rooms);
          const next = new Map<number, number>();
          let floor = -Infinity;
          for (const spot of m.spots) {
            const el = this.cards.get(spot.id);
            if (!el) continue;
            if (spot.top === null) {
              const kept = known.get(spot.id);
              if (!m.side && kept !== undefined) next.set(spot.id, kept);
              continue;
            }
            const height = el.offsetHeight;
            const at = local(view.scrollDOM, { left: m.x, top: spot.top });
            let y = Math.max(at.top, floor);
            if (band && y < band.bottom + 12 && y + height > band.top - 12) y = band.bottom + 12;
            place(el, at.left, y);
            floor = y + height + (m.side ? 14 : 10);
            if (!m.side) next.set(spot.id, height + 12);
          }
          if (!same(known, next)) {
            queueMicrotask(() => {
              if (!this.gone) view.dispatch({ effects: setRooms.of(next) });
            });
          }
        },
      });
    }

    destroy() {
      this.gone = true;
      this.unwatch();
      this.unsettle();
      for (const el of this.cards.values()) el.remove();
    }
  },
);

export const setTint = StateEffect.define<{ from: number; to: number } | null>();

const tint = StateField.define<{ from: number; to: number } | null>({
  create: () => null,
  update(value, tr) {
    for (const e of tr.effects) if (e.is(setTint)) return e.value;
    return value && tr.docChanged ? { from: tr.changes.mapPos(value.from, 1), to: tr.changes.mapPos(value.to, -1) } : value;
  },
  provide: (f) =>
    EditorView.decorations.compute([f], (state) => {
      const r = state.field(f);
      return r && r.to > r.from ? Decoration.set([Decoration.mark({ class: 'cm-scope' }).range(r.from, r.to)]) : Decoration.none;
    }),
});

export const notes = [field, rooms, below, margin, tint];
