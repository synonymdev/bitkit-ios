const { subscribe } = require('node:diagnostics_channel');
const { appendFile } = require('node:fs');

const routes = new Set(['/healthz', '/v1/usdt/rpc', '/v1/usdt/chain-rpc']);
subscribe('http.server.request.start', ({ request, response }) => {
  const port = request.socket.localPort;
  if (port < 23450 || port > 23457) return;
  const route = routes.has(request.url) ? request.url : 'other';
  const start = Date.now();
  response.once('close', () => {
    const status = response.writableFinished ? response.statusCode : 'disconnected';
    const line = `${new Date(start).toISOString()} ${port} ${route} ${status} ${Date.now() - start}ms\n`;
    appendFile(process.env.USDT_HTTP_TRACE, line, () => {});
  });
});
