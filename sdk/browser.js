import {
  createReirinAgent as createWasmAgent,
  createReirinTerminal as createWasmTerminal,
  encodeXtermKeyEvent,
  reirinSdkApiVersion,
  listModels,
  supportsJspi,
  xtermAdapter,
} from "./reirin-sdk.js";

export { encodeXtermKeyEvent, reirinSdkApiVersion, listModels, supportsJspi, xtermAdapter };
export const libreirinApiVersion = 2;

const defaultCoreWasm = new URL("./reirin-core.wasm", import.meta.url).href;
const defaultTermWasm = new URL("./reirin-term.wasm", import.meta.url).href;

export function createReirinAgent(options = {}) {
  return createWasmAgent({ ...options, wasm: options.wasm ?? defaultCoreWasm });
}

export function createReirinTerminal(options = {}) {
  return createWasmTerminal({ ...options, wasm: options.wasm ?? defaultTermWasm });
}
