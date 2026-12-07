// Fingerprint probes that run the same way in a window and in every worker.
async function sha(data) {
  const bytes = typeof data === "string" ? new TextEncoder().encode(data) : data;
  const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return [...hash.slice(0, 8)].map(b => b.toString(16).padStart(2, "0")).join("");
}

function draw2d(ctx) {
  const g = ctx.createLinearGradient(0, 0, 220, 60);
  g.addColorStop(0, "#f60");
  g.addColorStop(1, "#06c");
  ctx.fillStyle = g;
  ctx.fillRect(0, 0, 220, 60);
  ctx.fillStyle = "rgba(20, 200, 90, 0.7)";
  ctx.beginPath();
  ctx.arc(60, 30, 22, 0, Math.PI * 2);
  ctx.fill();
  ctx.font = "18px Arial";
  ctx.fillStyle = "#fff";
  ctx.fillText("Fingerprint 159 \u{1F600}", 8, 38);
}

function drawGL(gl) {
  const shader = (type, src) => {
    const s = gl.createShader(type);
    gl.shaderSource(s, src);
    gl.compileShader(s);
    return s;
  };
  const prog = gl.createProgram();
  gl.attachShader(prog, shader(gl.VERTEX_SHADER,
    "attribute vec2 p; varying vec2 v; void main(){ v = p; gl_Position = vec4(p, 0, 1); }"));
  gl.attachShader(prog, shader(gl.FRAGMENT_SHADER,
    "precision mediump float; varying vec2 v; void main(){ gl_FragColor = vec4(v * 0.5 + 0.5, 0.3, 1); }"));
  gl.linkProgram(prog);
  gl.useProgram(prog);
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, 0, 1]), gl.STATIC_DRAW);
  const loc = gl.getAttribLocation(prog, "p");
  gl.enableVertexAttribArray(loc);
  gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
  gl.clearColor(0.1, 0.2, 0.3, 1);
  gl.clear(gl.COLOR_BUFFER_BIT);
  gl.drawArrays(gl.TRIANGLES, 0, 3);
}

async function probe() {
  const out = {};
  const run = async (key, fn) => {
    try { out[key] = await fn(); } catch (e) { out[key] = "ERR " + e; }
  };
  await run("hardwareConcurrency", () => navigator.hardwareConcurrency);
  await run("deviceMemory", () => navigator.deviceMemory);
  await run("platform", () => navigator.platform);
  await run("userAgent", () => navigator.userAgent);
  await run("uaData", async () => {
    const d = navigator.userAgentData;
    const high = await d.getHighEntropyValues(
      ["architecture", "bitness", "platformVersion", "fullVersionList", "wow64"]);
    return JSON.stringify({ brands: d.brands, platform: d.platform, high });
  });
  await run("webglRenderer", () => {
    const gl = new OffscreenCanvas(64, 64).getContext("webgl");
    const ext = gl.getExtension("WEBGL_debug_renderer_info");
    return gl.getParameter(ext.UNMASKED_VENDOR_WEBGL) + " | " +
           gl.getParameter(ext.UNMASKED_RENDERER_WEBGL);
  });
  await run("webglReadPixels", () => {
    const gl = new OffscreenCanvas(64, 64).getContext("webgl");
    drawGL(gl);
    const px = new Uint8Array(64 * 64 * 4);
    gl.readPixels(0, 0, 64, 64, gl.RGBA, gl.UNSIGNED_BYTE, px);
    return sha(px);
  });
  await run("canvasImageData", () => {
    const ctx = new OffscreenCanvas(220, 60).getContext("2d");
    draw2d(ctx);
    return sha(ctx.getImageData(0, 0, 220, 60).data);
  });
  await run("canvasBlob", async () => {
    const c = new OffscreenCanvas(220, 60);
    draw2d(c.getContext("2d"));
    return sha(await (await c.convertToBlob()).arrayBuffer());
  });
  await run("measureText", () => {
    const ctx = new OffscreenCanvas(10, 10).getContext("2d");
    ctx.font = "16px Arial";
    const m = ctx.measureText("Fingerprint probe 123");
    return [m.width, m.actualBoundingBoxLeft, m.actualBoundingBoxRight].join(",");
  });
  await run("webgpu", async () => {
    if (!navigator.gpu) return "none";
    const a = await navigator.gpu.requestAdapter();
    return a ? a.info.vendor + " | " + a.info.architecture + " | " + a.info.device : "no adapter";
  });
  await run("timezone", () => Intl.DateTimeFormat().resolvedOptions().timeZone + " " +
    new Date(2026, 0, 15).getTimezoneOffset() + "/" + new Date(2026, 6, 15).getTimezoneOffset());
  return out;
}
