const test = require('node:test');
const assert = require('node:assert/strict');
const {
  SmartStructureRetestStrategy,
  SMART_STRUCTURE_DEFAULTS,
  aggregateCandles,
  confirmedSwings
} = require('../indicator/SmartStructureRetestStrategy');

test('fresh strategy defaults require stronger reward/risk and trend confirmation', () => {
  assert.equal(SMART_STRUCTURE_DEFAULTS.minRR, 2);
  assert.equal(SMART_STRUCTURE_DEFAULTS.useEmaFilter, true);
  assert.equal(SMART_STRUCTURE_DEFAULTS.useAdxFilter, true);
});

function bars(rows, step = 900) {
  return rows.map((row, i) => ({
    open: row[0], high: row[1], low: row[2], close: row[3], epoch: i * step
  }));
}

function baseConfig(overrides = {}) {
  return {
    structureTimeframeSec: 900,
    entryTimeframeSec: 900,
    swingBars: 1,
    atrPeriod: 3,
    minDisplacementAtr: 0.6,
    minBodyRangeRatio: 0.5,
    zoneBufferAtr: 0.1,
    stopBufferAtr: 0.1,
    minRR: 1.5,
    fallbackRR: 2,
    maxChaseAtr: 4,
    maxSetupCandles: 5,
    enabledModules: {
      supply_demand_retest: false,
      break_retest: true,
      liquidity_sweep: false
    },
    ...overrides
  };
}

const breakoutRetest = [
  [100, 102, 98, 100],
  [100, 105, 99, 102],
  [102, 110, 101, 104],
  [104, 107, 100, 103],
  [103, 105, 98, 100],
  [100, 104, 99, 102],
  [102, 106, 101, 104],
  [104, 116, 103, 115],
  [114, 115, 109, 112],
  [112, 117, 111, 116]
];

test('aggregates only complete, contiguous M15 bars from completed M5 candles', () => {
  const candles = bars([
    [1, 2, 0, 1], [1, 3, 0, 2], [2, 4, 1, 3],
    [3, 5, 2, 4]
  ], 300);
  const result = aggregateCandles(candles, 300, 900);
  assert.equal(result.length, 1);
  assert.deepEqual(
    [result[0].open, result[0].high, result[0].low, result[0].close, result[0].endEpoch],
    [1, 4, 0, 3, 900]
  );

  const gap = candles.map(c => ({ ...c }));
  gap[1].epoch += 60;
  assert.equal(aggregateCandles(gap, 300, 900).length, 0);
});

test('confirmed swing points are unavailable until their right-side candles close', () => {
  const input = bars([[100, 102, 98, 100], [100, 105, 99, 102], [102, 110, 101, 105]]);
  assert.equal(confirmedSwings(input, 2).highs.length, 0);
  input.push({ open: 105, high: 106, low: 100, close: 102, epoch: 2700 });
  assert.equal(confirmedSwings(input, 2).highs.length, 0);
  input.push({ open: 102, high: 104, low: 99, close: 101, epoch: 3600 });
  assert.equal(confirmedSwings(input, 2).highs[0].price, 110);
});

test('break-and-retest signals only after a later closed rejection candle and has valid risk levels', () => {
  const engine = new SmartStructureRetestStrategy(baseConfig());
  const input = bars(breakoutRetest);
  let signals = [];
  for (let i = 0; i < input.length; i++) {
    const current = engine.process(input.slice(0, i + 1), { symbol: 'TEST' });
    if (i < 9) assert.equal(current.length, 0, `unexpected signal on candle ${i}`);
    signals = signals.concat(current);
  }
  assert.equal(signals.length, 1);
  const signal = signals[0];
  assert.equal(signal.module, 'break_retest');
  assert.equal(signal.structureEvent, 'BOS');
  assert.equal(signal.dir, 'BULL');
  assert.equal(signal.direction, 'BUY');
  assert.ok(signal.sl < signal.entry && signal.tp > signal.entry);
  assert.ok(signal.rr >= 1.5);
  assert.ok(signal.confidence >= 0 && signal.confidence <= 100);
  assert.equal(signal.timeframeSec, 900);
  assert.equal(signal.expirationEpoch, signal.epoch + 2700);
  assert.equal(engine.process(input, { symbol: 'TEST' }).length, 0, 'reprocessing the same candles must not duplicate');
});

test('supply/demand retest operates independently and uses a structural invalidation stop', () => {
  const input = bars([
    [100, 102, 98, 100],
    [100, 110, 99, 105],
    [105, 108, 101, 104],
    [104, 107, 100, 103],
    [108, 109, 100, 102],
    [102, 106, 99, 104],
    [104, 109, 101, 108],
    [109, 130, 108, 129],
    [116, 118, 102, 104],
    [104, 112, 103, 110]
  ]);
  const engine = new SmartStructureRetestStrategy(baseConfig({
    enabledModules: { supply_demand_retest: true, break_retest: false, liquidity_sweep: false }
  }));
  const signals = input.flatMap((_, i) => engine.process(input.slice(0, i + 1), { symbol: 'TEST' }));
  assert.equal(signals.length, 1);
  assert.equal(signals[0].module, 'supply_demand_retest');
  assert.ok(signals[0].structureZone);
  assert.ok(signals[0].sl < signals[0].structureZone.low);
});

test('liquidity sweep waits for a subsequent reversal close and modules remain independently switchable', () => {
  const input = bars([
    [92, 94, 91, 93],
    [93, 95, 92, 94],
    [94, 95, 90, 92],
    [92, 94, 91, 93],
    [93, 95, 92, 94],
    [94, 95, 92, 93],
    [93, 95, 88, 91],
    [91, 97, 90, 97]
  ]);
  const engine = new SmartStructureRetestStrategy(baseConfig({
    enabledModules: { supply_demand_retest: false, break_retest: false, liquidity_sweep: true },
    maxChaseAtr: 2
  }));
  const first = input.flatMap((_, i) => engine.process(input.slice(0, i + 1), { symbol: 'TEST' }));
  assert.equal(first.length, 1);
  assert.equal(first[0].module, 'liquidity_sweep');
  assert.equal(first[0].dir, 'BULL');
  assert.ok(first[0].sl < 88);

  const disabled = new SmartStructureRetestStrategy(baseConfig({
    enabledModules: { supply_demand_retest: false, break_retest: false, liquidity_sweep: false }
  }));
  assert.deepEqual(input.flatMap((_, i) => disabled.process(input.slice(0, i + 1), { symbol: 'TEST' })), []);
});

test('failed role reversal invalidates a setup; untouched setups expire on their candle limit', () => {
  const failed = bars([...breakoutRetest.slice(0, 8), [108, 111, 104, 106]]);
  const invalidationEngine = new SmartStructureRetestStrategy(baseConfig());
  failed.forEach((_, i) => invalidationEngine.process(failed.slice(0, i + 1), { symbol: 'TEST' }));
  assert.ok(invalidationEngine.state.lifecycle.some(e => e.status === 'INVALIDATED'));

  const expires = bars([...breakoutRetest.slice(0, 8), [114, 115, 109, 112], [112, 114, 111, 112], [112, 114, 111, 112]]);
  const expiryEngine = new SmartStructureRetestStrategy(baseConfig({ maxSetupCandles: 1 }));
  expires.forEach((_, i) => expiryEngine.process(expires.slice(0, i + 1), { symbol: 'TEST' }));
  assert.ok(expiryEngine.state.lifecycle.some(e => e.status === 'EXPIRED'));
});

test('conflicting module setups emit at most one signal on a candle', () => {
  const input = bars(breakoutRetest);
  const engine = new SmartStructureRetestStrategy(baseConfig({
    enabledModules: { supply_demand_retest: true, break_retest: true, liquidity_sweep: true }
  }));
  const signals = input.flatMap((_, i) => engine.process(input.slice(0, i + 1), { symbol: 'TEST' }));
  const sameEpoch = signals.filter(s => s.epoch === 8100);
  assert.ok(sameEpoch.length <= 1);
});
