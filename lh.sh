#!/usr/bin/env bash
# lh.sh — mide una web con Lighthouse varias veces y resume lo importante.
#
# Uso:
#   ./lh.sh https://tu-sitio.com            # 5 corridas, móvil
#   ./lh.sh https://tu-sitio.com 3          # 3 corridas
#   ./lh.sh https://tu-sitio.com 5 desktop  # escritorio
#
# Variables opcionales:
#   CHROME_PATH   ruta al Chromium/Chrome (si no, usa el de Playwright o el del sistema)
#   OUT           carpeta de salida (por defecto ./lh-out)
#
# Requiere: Node.js (usa npx para bajar Lighthouse la primera vez).
# Consejo: no corras builds ni tests mientras mide, distorsionan los resultados,
# y medí siempre DESPUÉS de que el despliegue terminó.

set -euo pipefail

URL="${1:-}"
RUNS="${2:-5}"
DEVICE="${3:-mobile}"
OUT="${OUT:-./lh-out}"

if [ -z "$URL" ]; then
  echo "Uso: $0 <url> [corridas=5] [mobile|desktop]" >&2
  exit 1
fi

# Navegador: CHROME_PATH > Chromium de Playwright > el de Lighthouse por defecto
CHROME_ARGS=()
if [ -n "${CHROME_PATH:-}" ]; then
  CHROME_ARGS=(--chrome-path="$CHROME_PATH")
elif [ -x /opt/pw-browsers/chromium ]; then
  CHROME_ARGS=(--chrome-path=/opt/pw-browsers/chromium)
fi

# Escritorio usa el preset 'desktop'; móvil es el modo por defecto de Lighthouse
PRESET_ARGS=()
if [ "$DEVICE" = "desktop" ]; then PRESET_ARGS=(--preset=desktop); fi

mkdir -p "$OUT"
rm -f "$OUT"/run*.json

echo "Midiendo $URL ($DEVICE, $RUNS corridas)…"
for i in $(seq 1 "$RUNS"); do
  npx -y lighthouse "$URL" "${CHROME_ARGS[@]}" "${PRESET_ARGS[@]}" \
    --chrome-flags="--headless --no-sandbox" \
    --quiet --output=json --output-path="$OUT/run$i.json" >/dev/null 2>&1 \
    || { echo "Falló la corrida $i" >&2; continue; }
  echo "  corrida $i lista"
done

OUT="$OUT" node - <<'NODE'
const fs = require("fs");
const dir = process.env.OUT;
const files = fs.readdirSync(dir).filter((f) => /^run\d+\.json$/.test(f)).sort();
if (!files.length) { console.log("Sin resultados."); process.exit(1); }
const runs = files.map((f) => JSON.parse(fs.readFileSync(`${dir}/${f}`, "utf8")));
const pct = (s) => Math.round(s * 100);
const avg = (a) => a.reduce((x, y) => x + y, 0) / a.length;
const rel = (u) => u.replace(/^https?:\/\/[^/]+/, "").replace(/\?.*$/, "").slice(0, 60);

console.log("\n== Resultados por corrida ==");
console.log("run  perf a11y  bp  seo   LCP      TBT      CLS");
const rows = runs.map((r, i) => {
  const c = r.categories, a = r.audits;
  const row = {
    perf: pct(c.performance.score), a11y: pct(c.accessibility.score),
    bp: pct(c["best-practices"].score), seo: pct(c.seo.score),
    lcp: a["largest-contentful-paint"].numericValue,
    tbt: a["total-blocking-time"].numericValue,
    cls: a["cumulative-layout-shift"].numericValue,
  };
  console.log(
    String(i + 1).padEnd(4), String(row.perf).padStart(4), String(row.a11y).padStart(4),
    String(row.bp).padStart(4), String(row.seo).padStart(4),
    `${(row.lcp / 1000).toFixed(1)} s`.padStart(7),
    `${Math.round(row.tbt)} ms`.padStart(8), row.cls.toFixed(3).padStart(8),
  );
  return row;
});
const perfs = rows.map((r) => r.perf);
console.log(
  `\nRendimiento: min ${Math.min(...perfs)} · media ${avg(perfs).toFixed(0)} · max ${Math.max(...perfs)}` +
  `  |  LCP medio ${(avg(rows.map((r) => r.lcp)) / 1000).toFixed(1)} s` +
  `  |  TBT medio ${Math.round(avg(rows.map((r) => r.tbt)))} ms`,
);
console.log("(Una sola corrida engaña: mirá el rango, no un valor suelto.)");

// Scripts más pesados (CPU media por archivo)
const boot = {};
for (const r of runs) {
  for (const it of r.audits["bootup-time"]?.details?.items ?? []) {
    const k = rel(it.url);
    boot[k] = boot[k] || { total: 0, scripting: 0 };
    boot[k].total += it.total; boot[k].scripting += it.scripting;
  }
}
console.log("\n== Scripts que más CPU usan (ms medios) ==");
Object.entries(boot)
  .map(([u, v]) => [u, v.total / runs.length, v.scripting / runs.length])
  .sort((a, b) => b[1] - a[1]).slice(0, 8)
  .forEach(([u, t, s]) => console.log(String(Math.round(t)).padStart(6), String(Math.round(s)).padStart(6), u));
console.log("       (total, scripting, archivo)");

// JavaScript sin usar (última corrida)
const last = runs[runs.length - 1];
const unused = last.audits["unused-javascript"]?.details?.items ?? [];
if (unused.length) {
  console.log("\n== JavaScript sin usar (última corrida) ==");
  unused.slice(0, 5).forEach((i) =>
    console.log(`${(i.wastedBytes / 1024).toFixed(0)} KB de ${(i.totalBytes / 1024).toFixed(0)} KB`.padEnd(18), rel(i.url)));
}

// Tareas largas
const long = last.audits["long-tasks"]?.details?.items ?? [];
if (long.length) {
  console.log("\n== Tareas largas que bloquean la página (última corrida) ==");
  long.slice(0, 5).forEach((i) => console.log(`${Math.round(i.duration)} ms`.padEnd(8), rel(i.url)));
}

// Dónde se va el tiempo del hilo principal
const mt = last.audits["mainthread-work-breakdown"]?.details?.items ?? [];
if (mt.length) {
  console.log("\n== Hilo principal (última corrida) ==");
  mt.slice(0, 5).forEach((i) => console.log(`${Math.round(i.duration)} ms`.padEnd(9), i.groupLabel || i.group));
}

// Accesibilidad / buenas prácticas / SEO que no pasan
const bad = [];
for (const [id, a] of Object.entries(last.audits)) {
  const cat = ["accessibility", "best-practices", "seo"].find((k) =>
    last.categories[k].auditRefs.some((x) => x.id === id));
  if (cat && a.score !== null && a.score < 1 && a.scoreDisplayMode !== "notApplicable" && a.scoreDisplayMode !== "manual") {
    bad.push({ cat, id, title: a.title, items: a.details?.items ?? [] });
  }
}
console.log("\n== Auditorías que no pasan (última corrida) ==");
if (!bad.length) console.log("Ninguna: accesibilidad, buenas prácticas y SEO en verde.");
for (const b of bad) {
  console.log(`[${b.cat}] ${b.title}`);
  b.items.slice(0, 3).forEach((i) => console.log("    ", (i.node?.snippet || i.url || "").replace(/\s+/g, " ").slice(0, 110)));
}

// LCP: qué elemento fue
const lcpEl = last.audits["largest-contentful-paint-element"]?.details?.items?.[0]?.items?.[0]?.node;
if (lcpEl) console.log(`\nElemento del LCP: ${lcpEl.snippet.replace(/\s+/g, " ").slice(0, 110)}`);

console.log(`\nJSON completos en ${dir}/ (abrí uno con 'npx lighthouse-viewer' o súbelo a https://googlechrome.github.io/lighthouse/viewer/).`);
NODE
