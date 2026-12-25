import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripVTControlCharacters } from 'node:util';

const shards = {
  onchain: ['boost_1', 'boost_2', 'multi_address_3', 'multi_address_4'],
  channels: ['hardware_wallet_1', 'hardware_wallet_2', 'hardware_wallet_4', 'lightning_1', 'lnurl_1'],
  payments: ['send_1', 'send_2', 'send_3', 'transfer_2'],
};

const gate = Object.values(shards).flat().sort();
assert.equal(gate.length, 13);
assert.equal(new Set(gate).size, 13, 'Duplicate gate assignment');

const [command, name, log] = process.argv.slice(2);
if (command === 'verify') {
  const results = Object.keys(shards).flatMap(shard => {
    const ids = JSON.parse(readFileSync(`${name}/${shard}.json`, 'utf8'));
    assert.deepEqual(ids, shards[shard].toSorted());
    return ids;
  });
  assert.deepEqual(results.sort(), gate);
  console.log(`13/13 unique @ios_gate tests passed: ${results.join(', ')}`);
} else {
  assert.ok(Object.hasOwn(shards, name), `Unknown shard: ${name}`);
  const expected = shards[name].toSorted();
  const filter = `^(?=.*@ios_gate\\b)(?=.*@(?:${expected.join('|')})\\b)`;
  if (command === 'grep') {
    console.log(filter);
  } else {
    assert.equal(command, 'check');
    const text = stripVTControlCharacters(readFileSync(log, 'utf8'));
    const starts = [...text.matchAll(/🧪 Start: (.+)/g)].map(([, title]) => {
      assert.match(title, new RegExp(filter));
      return title.match(/@(\w+_\d+)\b/)[1];
    });
    const passed = [...text.matchAll(/\[Bitkit\.app iOS #[\d-]+\]\s+✓ @(\w+)\b/g)].map(m => m[1]);
    assert.deepEqual(starts.sort(), expected, 'Unexpected or repeated test starts');
    assert.deepEqual(passed.sort(), expected, 'Missing or repeated test passes');
    console.log(JSON.stringify(passed));
  }
}
