import assert from "node:assert/strict";
import { initializeSelfieCamera } from "../js/components/selfie-camera.js";

class Control {
  hidden = false; disabled = false; dataset = {}; listeners = new Map(); attributes = new Map();
  addEventListener(type, listener) { this.listeners.set(type, [...(this.listeners.get(type) || []), listener]); }
  dispatchEvent(event) { for (const listener of this.listeners.get(event.type) || []) listener(event); }
  click() { return this.pending = Promise.all((this.listeners.get("click") || []).map(listener => listener({ target: this }))); }
  setAttribute(key, value) { this.attributes.set(key, value); }
  removeAttribute(key) { this.attributes.delete(key); }
  focus() { document.activeElement = this; }
}

const original = { navigator: Object.getOwnPropertyDescriptor(globalThis, "navigator"), window: globalThis.window, document: globalThis.document, fetch: globalThis.fetch };
let format, tooLarge, stopped, stamps, encodings, delay;
function fixture(mode) {
  format = mode; tooLarge = false; stopped = false; stamps = []; encodings = []; delay = null;
  const elements = new Map();
  const get = selector => { if (!elements.has(selector)) elements.set(selector, new Control()); return elements.get(selector); };
  const root = new Control(); root.querySelector = get;
  const modal = get(".selfie-modal"); modal.hidden = true; modal.querySelector = get;
  const video = get("video"); video.videoWidth = 640; video.videoHeight = 480; video.play = async () => {};
  globalThis.window = new Control();
  globalThis.document = {
    createElement: () => ({
      getContext: () => ({ drawImage() {}, fillRect() {}, fillText(text) { stamps.push(text); } }),
      toBlob(callback, type, quality) {
        encodings.push({ type, quality });
        const actual = format === "safari" && type === "image/webp" ? "image/png" : type;
        const blob = format === "failed" ? null : new Blob([new Uint8Array(tooLarge ? 200 * 1024 + 1 : 100)], { type: actual });
        if (format === "delayed") delay = () => callback(blob); else callback(blob);
      }
    })
  };
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { mediaDevices: { getUserMedia: async () => ({ getTracks: () => [{ stop() { stopped = true; } }] }) } } });
  globalThis.fetch = async () => ({ ok: true, json: async () => ({ serverTime: new Date().toISOString() }) });
  const camera = initializeSelfieCamera(root);
  return { get, camera, async open() { await get("[data-camera-open]").click(); await get("[data-camera-start]").pending; } };
}

try {
  for (const mode of ["native", "safari"]) {
    const f = fixture(mode); await f.open();
    await f.get("[data-camera-capture]").click();
    assert.equal(f.get("[data-camera-use]").hidden, false);
    assert.equal(stopped, true, "Camera stops only after successful capture");
    await f.get("[data-camera-use]").click();
    assert.equal(f.camera.photo().blob.type, mode === "safari" ? "image/jpeg" : "image/webp");
    assert.ok(Number.isFinite(Date.parse(f.camera.photo().capturedAt)));
    assert.equal(stamps.length, 2); assert.match(stamps[1], /WIB$/);
    assert.deepEqual(encodings.map(x => x.type), mode === "safari" ? ["image/webp", "image/jpeg"] : ["image/webp"]);
  }
  for (const mode of ["failed", "safari"]) {
    const f = fixture(mode); await f.open(); tooLarge = mode === "safari";
    await f.get("[data-camera-capture]").click();
    assert.equal(stopped, false, "An encoding failure must leave the live camera available for retry");
    assert.equal(f.camera.photo(), null);
    assert.equal(f.get("[data-camera-use]").hidden, true);
    assert.equal(f.get("[data-camera-capture]").disabled, false);
    assert.equal(f.get("[data-selfie-message]").hidden, false);
    format = "safari"; tooLarge = false;
    await f.get("[data-camera-capture]").click(); await f.get("[data-camera-use]").click();
    assert.equal(f.camera.photo().blob.type, "image/jpeg", "Retry succeeds without reopening a stopped video");
  }
  const f = fixture("delayed"); await f.open();
  const capturing = f.get("[data-camera-capture]").click();
  await f.get("[data-camera-close]").click(); delay(); await capturing;
  assert.equal(f.camera.photo(), null, "Closing while encoding must discard the unfinished capture");
  assert.equal(stopped, true);
  console.log("Native and Safari capture, timestamp, retry after compression failure, size limit, and close-during-capture checks passed.");
} finally {
  if (original.navigator) Object.defineProperty(globalThis, "navigator", original.navigator); else delete globalThis.navigator;
  for (const key of ["window", "document", "fetch"]) { if (original[key] === undefined) delete globalThis[key]; else globalThis[key] = original[key]; }
}
