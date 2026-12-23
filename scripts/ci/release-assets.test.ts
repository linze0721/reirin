import { describe, expect, test } from "bun:test";
import { MAX_ASSET_BYTES, releaseAssetParts } from "./release-assets";

describe("release asset parts", () => {
  test("uses a 3 MiB upload limit", () => {
    expect(MAX_ASSET_BYTES).toBe(3 * 1024 * 1024);
  });

  test.each([0, MAX_ASSET_BYTES - 1, MAX_ASSET_BYTES])("keeps a %i-byte asset unchanged", (size) => {
    const name = "reirin-v1-aarch64-macos.tar.gz";
    const file = new Blob([new Uint8Array(size)]);
    const assets = [...releaseAssetParts(name, file)];
    expect(assets).toHaveLength(1);
    expect(assets[0].name).toBe(name);
    expect(assets[0].file).toBe(file);
  });

  test.each([
    [MAX_ASSET_BYTES + 1, [MAX_ASSET_BYTES, 1]],
    [2 * MAX_ASSET_BYTES, [MAX_ASSET_BYTES, MAX_ASSET_BYTES]],
    [2 * MAX_ASSET_BYTES + 17, [MAX_ASSET_BYTES, MAX_ASSET_BYTES, 17]],
  ] as const)("splits a %i-byte archive into bounded numbered parts", (size, sizes) => {
    const name = "reirin-v1-x86_64-windows-gnu.zip";
    const file = new Blob([new Uint8Array(size)]);
    const assets = [...releaseAssetParts(name, file)];
    expect(assets.map((asset) => asset.name)).toEqual(sizes.map((_, index) =>
      `${name}.part-${String(index + 1).padStart(3, "0")}`));
    expect(assets.map((asset) => asset.file.size)).toEqual([...sizes]);
    expect(assets.some((asset) => asset.name === name)).toBe(false);
  });

  test("reconstructs the original archive bytes by joining parts in order", async () => {
    const bytes = new Uint8Array(2 * MAX_ASSET_BYTES + 31);
    for (let index = 0; index < bytes.length; index += 1) bytes[index] = index % 251;
    const assets = [...releaseAssetParts("reirin-v1-aarch64-macos.tar.gz", new Blob([bytes]))];
    expect(assets.map((asset) => asset.name)).toEqual([
      "reirin-v1-aarch64-macos.tar.gz.part-001",
      "reirin-v1-aarch64-macos.tar.gz.part-002",
      "reirin-v1-aarch64-macos.tar.gz.part-003",
    ]);
    const reconstructed = new Blob(assets.map((asset) => asset.file));
    expect(new Uint8Array(await reconstructed.arrayBuffer())).toEqual(bytes);
  });
});
