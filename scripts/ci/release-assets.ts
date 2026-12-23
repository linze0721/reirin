export const MAX_ASSET_BYTES = 3 * 1024 * 1024;

export function* releaseAssetParts(name: string, file: Blob): Generator<{ name: string; file: Blob }> {
  if (file.size <= MAX_ASSET_BYTES) {
    yield { name, file };
    return;
  }
  for (let offset = 0, part = 1; offset < file.size; offset += MAX_ASSET_BYTES, part += 1) {
    yield {
      name: `${name}.part-${String(part).padStart(3, "0")}`,
      file: file.slice(offset, offset + MAX_ASSET_BYTES),
    };
  }
}
