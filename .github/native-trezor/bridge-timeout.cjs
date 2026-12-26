const fs = require('node:fs');

const file = process.argv[2];
const source = fs.readFileSync(file, 'utf8');
const ping = 'const timeout = setTimeout(onError, 4e3);';
const index = source.indexOf(ping);
if (index < 0 || index !== source.lastIndexOf(ping) ||
    !source.slice(0, index).includes('async ping(path2, signal)')) {
  throw new Error('Unexpected Trezor Bridge UDP heartbeat implementation');
}
fs.writeFileSync(file, source.replace(ping, 'const timeout = setTimeout(onError, 20000);'));
