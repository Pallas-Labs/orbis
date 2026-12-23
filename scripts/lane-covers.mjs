import { deflateSync } from "node:zlib";

// Covers for a Library that looks used: drawn here, so no real picture is in the repository. Four in
// ten are bright, four are dark, and two are in between.
const palettes = [
  [
    [250, 214, 40],
    [240, 96, 48],
    [255, 246, 220],
  ],
  [
    [14, 16, 28],
    [38, 30, 72],
    [92, 60, 150],
  ],
  [
    [236, 240, 244],
    [120, 196, 230],
    [30, 90, 160],
  ],
  [
    [8, 10, 12],
    [90, 14, 20],
    [220, 60, 40],
  ],
  [
    [60, 120, 90],
    [190, 200, 120],
    [20, 50, 44],
  ],
  [
    [255, 170, 200],
    [250, 90, 140],
    [255, 236, 240],
  ],
  [
    [6, 24, 34],
    [10, 70, 84],
    [120, 210, 200],
  ],
  [
    [120, 96, 80],
    [200, 170, 140],
    [50, 36, 30],
  ],
  [
    [20, 20, 20],
    [60, 60, 64],
    [180, 180, 184],
  ],
  [
    [246, 248, 250],
    [250, 200, 60],
    [30, 30, 34],
  ],
];

const chunk = (type, data) => {
  const body = Buffer.concat([Buffer.from(type, "latin1"), data]);
  const length = Buffer.alloc(4);
  length.writeUInt32BE(data.length);
  const check = Buffer.alloc(4);
  check.writeUInt32BE(Bun.hash.crc32(body));

  return Buffer.concat([length, body, check]);
};

/** Cover number `index` as a PNG: a square one for a SoundCloud Set, 16:9 otherwise. */
export const laneCover = (index, square) => {
  const [width, height] = square ? [480, 480] : [640, 360];
  const [ground, disc, accent] = palettes[index % palettes.length];
  const rows = Buffer.alloc((width * 3 + 1) * height);
  const centre = [width * (0.25 + ((index * 7) % 10) / 20), height * 0.55];
  const radius = height * (0.22 + ((index * 3) % 5) / 20);

  for (let y = 0; y < height; y += 1) {
    for (let x = 0; x < width; x += 1) {
      const distance = Math.hypot(x - centre[0], y - centre[1]);
      const inStripe = (x + y * (index % 3)) % (width / 4) < width / 40;
      let color = ground;

      if (distance < radius) {
        color = disc;
      } else if (inStripe) {
        color = accent;
      }

      rows.set(color, y * (width * 3 + 1) + 1 + x * 3);
    }
  }

  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header.set([8, 2, 0, 0, 0], 8);

  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    chunk("IHDR", header),
    chunk("IDAT", deflateSync(rows)),
    chunk("IEND", Buffer.alloc(0)),
  ]);
};
