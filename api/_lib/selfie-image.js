import sharp from "sharp";
import { MAX_SELFIE_BYTES, validateSelfieImage } from "./selfie-server.js";

export async function prepareSelfieImage(encoded) {
  if (typeof encoded !== "string" || !/^[A-Za-z0-9+/]+={0,2}$/.test(encoded) || encoded.length > Math.ceil(MAX_SELFIE_BYTES / 3) * 4) {
    throw Object.assign(new Error("Foto tidak valid atau terlalu besar."), { status: 400 });
  }
  const image = Buffer.from(encoded, "base64");
  if (!image.subarray(0, 3).equals(Buffer.from([0xff, 0xd8, 0xff]))) return validateSelfieImage(encoded);
  if (image.length > MAX_SELFIE_BYTES) throw Object.assign(new Error("Ukuran foto terlalu besar."), { status: 400 });
  try {
    const decoder = sharp(image, { limitInputPixels: 960 * 960, failOn: "warning" });
    const { format, width, height } = await decoder.metadata();
    if (format !== "jpeg" || !width || !height || width > 960 || height > 960) throw new Error("INVALID_DIMENSIONS");
    for (const quality of [82, 70, 58, 46]) {
      const output = await decoder.clone().webp({ quality }).toBuffer();
      if (output.length <= MAX_SELFIE_BYTES) return validateSelfieImage(output.toString("base64"));
    }
  } catch {
    throw Object.assign(new Error("Foto tidak valid. Ambil ulang melalui kamera."), { status: 400 });
  }
  throw Object.assign(new Error("Foto terlalu besar. Ambil ulang melalui kamera."), { status: 400 });
}
