import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripVTControlCharacters } from 'node:util';

const shards = {
  onchain: ['boost_1', 'boost_2', 'multi_address_3', 'multi_address_4'],
  channels: ['hardware_wallet_1', 'hardware_wallet_2', 'hardware_wallet_4', 'lightning_1', 'lnurl_1'],
  payments: ['send_1', 'send_2', 'send_3', 'transfer_2'],
};

const gate = Object.values(shards).flat().sort();
const scenarios = ids => ids.flatMap(id => id === 'send_2' ? [id, 'send_quickpay_2'] : [id]).sort();
assert.equal(gate.length, 13);
assert.equal(new Set(gate).size, 13, 'Duplicate gate assignment');

const [command, name, ...logs] = process.argv.slice(2);
const nightly = {
  spark: ['spark_1', 'spark_2', 'spark_3', 'spark_4', 'spark_5'],
  usdt: ['usdt_1', 'usdt_2'],
};
if (command === 'verify') {
  const results = Object.keys(shards).flatMap(shard => {
    const { ids, completed, retries, navigationRetries } = JSON.parse(readFileSync(`${name}/${shard}.json`, 'utf8'));
    assert.deepEqual(ids, shards[shard].toSorted());
    assert.deepEqual(completed, scenarios(ids), `Missing or unexpected ${shard} scenarios`);
    console.log(`${shard} retries: ${retries.map(ids => ids.join(', ')).join(' then ') || 'none'}`);
    console.log(`${shard} navigation retries: ${navigationRetries.length}`, navigationRetries);
    return ids;
  });
  assert.deepEqual(results.sort(), gate);
  console.log(`13/13 unique @ios_gate tests passed: ${results.join(', ')}`);
} else {
  const isNightly = Object.hasOwn(nightly, name);
  assert.ok(isNightly || Object.hasOwn(shards, name), `Unknown shard: ${name}`);
  const ids = (isNightly ? nightly : shards)[name].toSorted();
  const expected = scenarios(ids);
  const tag = isNightly ? '' : '(?=.*@ios_gate\\b)';
  const filter = ids => `^${tag}(?=.*@(?:${ids.join('|')})\\b)`;
  const passed = new Set();
  const retries = [];
  const navigationRetries = [];
  let pending = expected;
  assert.ok(logs.length <= 3, 'Too many gate attempts');
  for (const [index, log] of logs.entries()) {
    assert.ok(pending.length, 'Unexpected retry after all tests passed');
    if (index > 0) retries.push(pending);
    const text = stripVTControlCharacters(readFileSync(log, 'utf8'));
    for (const [, control] of text.matchAll(/\[navigation-retry\] (HeaderMenu|ReceiveScreen|RestoredBoost)\b/g)) {
      navigationRetries.push({ attempt: index + 1, control });
    }
    const starts = [...text.matchAll(/🧪 Start: (.+)/g)].map(([, title]) => {
      assert.match(title, new RegExp(filter(pending)));
      return title.match(/@(\w+_\d+)\b/)[1];
    });
    assert.equal(new Set(starts).size, starts.length, 'Repeated start within an attempt');
    const reported = new Set();
    for (const [, result, id] of text.matchAll(/\[Bitkit\.app iOS #[\d-]+\]\s+([✓✖]) @(\w+)\b/g)) {
      assert.ok(starts.includes(id) && !reported.has(id), `Unexpected or duplicate result: ${id}`);
      reported.add(id);
      if (result === '✓') passed.add(id);
    }
    assert.deepEqual([...reported].sort(), starts.sort(), 'Incomplete test report');
    pending = expected.filter(id => !passed.has(id));
  }
  if (command === 'grep') {
    assert.ok(pending.length, 'Runner failed after all tests passed');
    assert.ok(logs.length < 3, 'Retry limit reached');
    console.log(filter(pending));
  } else {
    assert.equal(command, 'check');
    assert.deepEqual(pending, [], 'Missing passing tests');
    console.log(JSON.stringify({ ids, retries, navigationRetries, ...(!isNightly && { completed: [...passed].sort() }) }));
  }
}
