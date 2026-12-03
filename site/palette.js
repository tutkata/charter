// Pairwise separation of the chart's series colours, in OKLab x100, for normal vision and
// three simulated colour-vision deficiencies (Machado et al. 2009, severity 1), and each
// colour's contrast against its surface.
const CVD = {
  normal: [[1, 0, 0], [0, 1, 0], [0, 0, 1]],
  protan: [[0.152286, 1.052583, -0.204868], [0.114503, 0.786281, 0.099216], [-0.003882, -0.048116, 1.051998]],
  deutan: [[0.367322, 0.860646, -0.227968], [0.280085, 0.672501, 0.047413], [-0.01182, 0.04294, 0.968881]],
  tritan: [[1.255528, -0.076749, -0.178779], [-0.078411, 0.930809, 0.147602], [0.004733, 0.691367, 0.3039]],
};

const toLinear = (c) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
const hexToLinear = (hex) => [1, 3, 5].map((i) => toLinear(parseInt(hex.slice(i, i + 2), 16) / 255));
const apply = (m, v) => m.map((row) => Math.min(1, Math.max(0, row[0] * v[0] + row[1] * v[1] + row[2] * v[2])));

function oklab([r, g, b]) {
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  return [0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s, 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s];
}

const luminance = ([r, g, b]) => 0.2126 * r + 0.7152 * g + 0.0722 * b;

function report(label, surface, colours) {
  console.log("== " + label + " on " + surface);
  const names = Object.keys(colours);
  const surfaceLum = luminance(hexToLinear(surface));
  for (const n of names) {
    const lum = luminance(hexToLinear(colours[n]));
    const ratio = (Math.max(lum, surfaceLum) + 0.05) / (Math.min(lum, surfaceLum) + 0.05);
    console.log("  contrast " + n.padEnd(8) + ratio.toFixed(2));
  }
  for (const mode of Object.keys(CVD)) {
    let worst = Infinity;
    let pair = "";
    for (let i = 0; i < names.length; i += 1) {
      for (let j = i + 1; j < names.length; j += 1) {
        const a = oklab(apply(CVD[mode], hexToLinear(colours[names[i]])));
        const b = oklab(apply(CVD[mode], hexToLinear(colours[names[j]])));
        const d = 100 * Math.hypot(a[0] - b[0], a[1] - b[1], a[2] - b[2]);
        if (d < worst) {
          worst = d;
          pair = names[i] + "/" + names[j];
        }
      }
    }
    console.log("  " + mode.padEnd(7) + "worst pair " + pair.padEnd(16) + worst.toFixed(1) + (worst >= 8 ? "" : "  BELOW 8"));
  }
}

const sets = JSON.parse(process.argv[2]);
for (const s of sets) report(s.label, s.surface, s.colours);
