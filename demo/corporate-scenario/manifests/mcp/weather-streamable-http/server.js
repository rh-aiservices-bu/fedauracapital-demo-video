// Fed Aura Capital: weather MCP server over STREAMABLE-HTTP.
//
// Why this exists: quay.io/rh-aiservices-bu/mcp-weather:0.1.0-amd64 ships an
// index.js that only speaks the LEGACY SSE transport (GET /sse opens the
// stream, POST /message carries messages). RHOAI's MCPServer controller proves
// an endpoint by doing a streamable-http handshake - it POSTs `initialize` to
// the endpoint URL itself - so that image can never go Ready:
//   MCP endpoint is not serving a valid MCP protocol: calling "initialize":
//   sending "initialize": failed to connect (session ID: ): session not found
//
// This file reimplements the SAME tool (getforecast, same NWS source, same
// output shape) over streamable-http, with zero npm dependencies - only
// node:http and the global fetch of Node 18+. It is mounted into the stock
// image from a ConfigMap and run instead of index.js, so no new image is
// needed and the already-cached layers are reused.
const http = require('node:http');
const crypto = require('node:crypto');

const PORT = parseInt(process.env.PORT || '3001', 10);
const MCP_PATH = process.env.MCP_PATH || '/mcp';
const NWS_API_BASE = 'https://api.weather.gov';
const USER_AGENT = 'fedaura-weather-mcp/1.0';
const SERVER_INFO = { name: 'weather', version: '1.0.0' };

const TOOLS = [{
  name: 'getforecast',
  description: 'Get a real-time weather forecast for a location from latitude and longitude. US only - the data comes from the National Weather Service.',
  inputSchema: {
    type: 'object',
    properties: {
      latitude: { type: 'string', description: 'Latitude of the location' },
      longitude: { type: 'string', description: 'Longitude of the location' },
    },
    required: ['latitude', 'longitude'],
  },
}];

async function nws(url) {
  const r = await fetch(url, { headers: { 'User-Agent': USER_AGENT, Accept: 'application/geo+json' } });
  if (!r.ok) throw new Error(`NWS HTTP ${r.status}`);
  return r.json();
}

// Same contract as the original index.js: always return text, never throw at
// the caller for an unsupported location.
async function getforecast(args) {
  const { latitude, longitude } = args || {};
  const lat = Number.parseFloat(latitude);
  const lon = Number.parseFloat(longitude);
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) {
    return 'latitude and longitude are required and must be numbers, for example latitude "38.8894" longitude "-77.0352".';
  }
  let points;
  try {
    points = await nws(`${NWS_API_BASE}/points/${lat.toFixed(4)},${lon.toFixed(4)}`);
  } catch (e) {
    return `Failed to retrieve grid point data for coordinates: ${latitude}, ${longitude}. `
         + `This location may not be supported by the NWS API (only US locations are supported). [${e.message}]`;
  }
  const forecastUrl = points && points.properties && points.properties.forecast;
  if (!forecastUrl) return 'Failed to get forecast URL from grid point data';

  let forecast;
  try {
    forecast = await nws(forecastUrl);
  } catch (e) {
    return `Failed to retrieve forecast data [${e.message}]`;
  }
  const periods = (forecast && forecast.properties && forecast.properties.periods) || [];
  if (periods.length === 0) return 'No forecast periods available';

  const formatted = periods.map((p) => [
    `${p.name || 'Unknown'}:`,
    `Temperature: ${p.temperature != null ? p.temperature : 'Unknown'}°${p.temperatureUnit || 'F'}`,
    `Wind: ${p.windSpeed || 'Unknown'} ${p.windDirection || ''}`.trim(),
    `${p.shortForecast || 'No forecast available'}`,
    '---',
  ].join('\n'));

  return `Forecast for ${latitude}, ${longitude}:\n\n${formatted.join('\n')}`;
}

const ok = (id, result) => ({ jsonrpc: '2.0', id, result });
const err = (id, code, message) => ({ jsonrpc: '2.0', id, error: { code, message } });

async function dispatch(msg) {
  const { id, method, params } = msg;
  switch (method) {
    case 'initialize':
      return ok(id, {
        // Echo the client's protocol version so we match whatever it speaks.
        protocolVersion: (params && params.protocolVersion) || '2025-06-18',
        capabilities: { tools: { listChanged: false } },
        serverInfo: SERVER_INFO,
      });
    case 'ping':
      return ok(id, {});
    case 'tools/list':
      return ok(id, { tools: TOOLS });
    case 'tools/call': {
      const name = params && params.name;
      if (name !== 'getforecast') return err(id, -32602, `Unknown tool: ${name}`);
      try {
        const text = await getforecast((params && params.arguments) || {});
        return ok(id, { content: [{ type: 'text', text }], isError: false });
      } catch (e) {
        return ok(id, { content: [{ type: 'text', text: `getforecast failed: ${e.message}` }], isError: true });
      }
    }
    // Declared false in capabilities, but answer rather than 404 if asked.
    case 'resources/list':
      return ok(id, { resources: [] });
    case 'prompts/list':
      return ok(id, { prompts: [] });
    default:
      return err(id, -32601, `Method not found: ${method}`);
  }
}

function send(req, res, payload, extraHeaders) {
  const accept = String(req.headers.accept || '');
  const body = JSON.stringify(payload);
  // Spec lets the server answer a POST with either application/json or an SSE
  // stream. Prefer JSON, but if a client asks ONLY for text/event-stream, give
  // it one event so it is not left waiting.
  const sseOnly = accept.includes('text/event-stream') && !accept.includes('application/json');
  if (sseOnly) {
    res.writeHead(200, Object.assign({
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
    }, extraHeaders || {}));
    res.end(`event: message\ndata: ${body}\n\n`);
    return;
  }
  res.writeHead(200, Object.assign({ 'Content-Type': 'application/json' }, extraHeaders || {}));
  res.end(body);
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://localhost');

  if (url.pathname === '/healthz') { res.writeHead(200, { 'Content-Type': 'text/plain' }); res.end('ok\n'); return; }

  if (url.pathname !== MCP_PATH) {
    res.writeHead(404, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(err(null, -32002, `Not found. The MCP endpoint is ${MCP_PATH}`)));
    return;
  }

  // Stateless: no server-initiated stream, nothing to terminate.
  if (req.method === 'GET' || req.method === 'DELETE') {
    res.writeHead(405, { Allow: 'POST', 'Content-Type': 'application/json' });
    res.end(JSON.stringify(err(null, -32000, 'Method Not Allowed: this server is stateless, POST to the same path')));
    return;
  }
  if (req.method !== 'POST') { res.writeHead(405, { Allow: 'POST' }); res.end(); return; }

  let raw = '';
  req.on('data', (c) => { raw += c; if (raw.length > 1_000_000) req.destroy(); });
  req.on('end', async () => {
    let msg;
    try { msg = JSON.parse(raw || '{}'); } catch {
      res.writeHead(400, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(err(null, -32700, 'Parse error')));
      return;
    }
    const batch = Array.isArray(msg);
    const msgs = batch ? msg : [msg];
    const replies = [];
    let isInit = false;
    for (const m of msgs) {
      if (m && m.method === 'initialize') isInit = true;
      // A notification has no id and takes no reply.
      if (!m || m.id === undefined || m.id === null) {
        if (m && m.method) console.log(`notification: ${m.method}`);
        continue;
      }
      replies.push(await dispatch(m));
    }
    if (replies.length === 0) { res.writeHead(202); res.end(); return; }
    // Hand out a session id on initialize for clients that expect one. We are
    // stateless, so any value they send back afterwards is simply ignored.
    const headers = isInit ? { 'Mcp-Session-Id': crypto.randomUUID() } : undefined;
    send(req, res, batch ? replies : replies[0], headers);
  });
});

server.listen(PORT, '0.0.0.0', () => {
  console.log(`weather MCP (streamable-http) listening on :${PORT}${MCP_PATH}`);
});
