import { EditorView } from '@codemirror/view';
import { post } from './bridge';

type Dropped = { name: string; mime: string; data?: string; text?: string };

const picture = /\.(png|jpe?g|gif|webp|svg|bmp|avif|heic|tiff?)$/i;
const prose = /\.(md|markdown|mdown|txt)$/i;

const read = (file: File, as: 'data' | 'text') =>
  new Promise<string>((done, fail) => {
    const reader = new FileReader();
    reader.onload = () => done(String(reader.result));
    reader.onerror = () => fail(reader.error);
    if (as === 'data') reader.readAsDataURL(file);
    else reader.readAsText(file);
  });

async function describe(file: File): Promise<Dropped> {
  const base = { name: file.name, mime: file.type };
  if (file.type.startsWith('image/') || picture.test(file.name)) return { ...base, data: await read(file, 'data') };
  if (file.type.startsWith('text/') || prose.test(file.name)) return { ...base, text: await read(file, 'text') };
  return base;
}

const report = (error: unknown) => post({ type: 'error', message: String(error) });

const carriesFiles = (event: DragEvent) => !!event.dataTransfer?.types.includes('Files');

export function bridgeFiles(generation: () => number) {
  return EditorView.domEventHandlers({
    paste(event, view) {
      const clipboard = event.clipboardData;
      if (!clipboard || !view.state.facet(EditorView.editable)) return false;
      const images = Array.from(clipboard.items)
        .filter((item) => item.kind === 'file' && item.type.startsWith('image/'))
        .map((item) => item.getAsFile())
        .filter((file): file is File => !!file);
      const words = clipboard.getData('text/plain').trim();
      if (!images.length || (words && !images.some((file) => file.name === words))) return false;
      event.preventDefault();
      const gen = generation();
      for (const file of images) {
        const name = file.name || `pasted-image.${file.type.slice(6).replace(/\+.*$/, '')}`;
        read(file, 'data').then((data) => post({ type: 'pasteImage', generation: gen, mime: file.type, data, name }), report);
      }
      return true;
    },
    dragover(event) {
      if (!carriesFiles(event)) return false;
      event.preventDefault();
      return false;
    },
    drop(event, view) {
      if (!carriesFiles(event)) return false;
      event.preventDefault();
      const files = Array.from(event.dataTransfer!.files);
      if (!files.length || !view.state.facet(EditorView.editable)) return true;
      const at = view.posAtCoords({ x: event.clientX, y: event.clientY });
      if (at !== null) view.dispatch({ selection: { anchor: at }, userEvent: 'select.pointer' });
      view.focus();
      const gen = generation();
      Promise.all(files.map(describe)).then((found) => post({ type: 'dropFiles', generation: gen, files: found }), report);
      return true;
    },
  });
}
