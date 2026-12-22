// The field tablet's link to the hub: a plain TCP forwarder.
//
// It exists so "this device is offline" can be a real network condition in the
// demonstration rather than a flag in the client: the tablet always names the
// same endpoint, and the link is either up or it is not. Kill this process and
// the tablet's syncs fail the way they fail in a village with no signal.
//
//   node link.mjs <listenPort> <hubPort>
import { createServer, connect } from 'node:net';

const [listenPort, hubPort] = process.argv.slice(2).map(Number);

createServer((client) => {
  const upstream = connect(hubPort, '127.0.0.1');
  client.on('error', () => upstream.destroy());
  upstream.on('error', () => client.destroy());
  client.pipe(upstream);
  upstream.pipe(client);
}).listen(listenPort, '127.0.0.1', () => {
  console.log(`link up: 127.0.0.1:${listenPort} -> 127.0.0.1:${hubPort}`);
});
