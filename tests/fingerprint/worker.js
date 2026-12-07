// Same probes in a dedicated, shared or service worker.
importScripts("probe.js");

if (self.SharedWorkerGlobalScope && self instanceof SharedWorkerGlobalScope) {
  onconnect = e => probe().then(r => e.ports[0].postMessage(r));
} else if (self.ServiceWorkerGlobalScope && self instanceof ServiceWorkerGlobalScope) {
  self.addEventListener("install", () => self.skipWaiting());
  self.addEventListener("activate", e => e.waitUntil(self.clients.claim()));
  self.addEventListener("message", e => probe().then(r => e.ports[0].postMessage(r)));
} else {
  onmessage = () => probe().then(r => postMessage(r));
}
