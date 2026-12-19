/*
 * Live ⇄ backtest parity, determinism and realism tests for the strategy
 * backtest engine. These drive the REAL indicator runtime (all browser scripts
 * loaded headlessly) on deterministic synthetic candles, so the assertions
 * exercise exactly the code the browser runs.
 */
const test = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const { loadIndicator, syntheticCandles } = require('./helpers/headless_indicator');

const GRAN = 60;
const PARITY_STRATEGIES = ['live_scalp', 'liquidity_sweep', 'stop_loss_hunt', 'breakout_retest'];

/* vm-realm arrays have a different prototype; compare by value. */
const plain = v => JSON.parse(JSON.stringify(v));

function tradeKey(t) {
  return [t.strategy, t.dir, t.result, t.entry, t.sl, t.tp, t.epoch, t.exitEpoch].join('|');
}

async function runBacktest(sb, data, strategyId, extra = {}) {
  return sb.runStrategyBacktest(Object.assign({
    strategyId, symbol: 'R_75', granularity: GRAN,
    startSec: data[0].epoch, endSec: data[data.length - 1].epoch,
    initialBalance: 1000, sizingMode: 'lot', lotSize: 1,
    candles: data, onStatus: () => {}
  }, extra));
}

/**
 * Replays `data` through the exact live candle-close pipeline (the sequence
 * the WebSocket OHLC handler runs when a candle closes) and harvests the
 * resolved trades of one strategy.
 */
function runLivePipeline(sb, data, strategyId) {
  const ev = code => vm.runInContext(code, sb);
  const strategy = sb.getBacktestStrategy(strategyId);
  const harvested = [];
  ev('_historicalProcessing = true; _multiPanelGran = ' + GRAN + '; candleCloseOnlyEnabled = true; _multiPanelProcessing = "R_75";');
  /* same inputs as the backtest: the symbol's recommended filter settings */
  sb._btApplyRecommendedSettings('R_75', GRAN);
  sb._btIsolateStrategy(strategy);
  sb._btResetWorld();
  for (const c of data) {
    ev(`candles.push(${JSON.stringify(c)}); if (!rangeStartEpoch) rangeStartEpoch = candles[0].epoch;
        if (candles.length > MAX_CANDLE_HISTORY) { const removed = candles.length - MAX_CANDLE_HISTORY; candles = candles.slice(removed); adjustIndicesAfterSlice(removed); }`);
    ev(`_btMaybeRollOpeningRange(candles[candles.length - 1]);`);
    const closed = ev('candles[candles.length - 1]');
    /* identical to the live candle-close branch of the OHLC handler */
    sb.computeEMAs(); sb.computeATR(); sb.computeRSI(); sb.computeMACD(); sb.computeBollingerBands();
    sb.computeADX(); sb.computeStochastic(); sb.computeEMA200(); sb.computeVWAP();
    sb.monitorTradeOutcome(closed);
    sb.monitorScalpOutcomes(closed);
    sb.monitorCustomStrategyOutcomes(closed);
    sb.monitorSessionRangeTradeOutcome(closed);
    sb.monitorNyOpenRangeTradeOutcome(closed);
    sb.processLatestCandle();
    sb.processLiveScalp();
    sb.processCustomStrategies();
    sb._btHarvest(strategy, harvested, closed);
  }
  /* end-of-data: the engine force-expires still-pending signals so they are not silently dropped */
  for (const s of strategy.getHistory()) {
    if (s && !s._btHarvested && s.result === 'PENDING') { s.result = 'EXPIRED'; harvested.push({ strategy: strategy.id, dir: s.dir, result: 'EXPIRED', entry: s.entry, sl: s.sl, tp: s.tp, epoch: s.epoch, exitEpoch: data[data.length - 1].epoch }); }
  }
  ev('_historicalProcessing = false; _btActiveStrategyId = null;');
  return harvested;
}

test('backtest replay produces the same trades as the live candle-close pipeline on identical candles', async () => {
  const data = syntheticCandles(2500);
  for (const id of PARITY_STRATEGIES) {
    const sbLive = loadIndicator();
    const live = runLivePipeline(sbLive, data, id).map(tradeKey);

    const sbBt = loadIndicator();
    const report = await runBacktest(sbBt, data, id);
    const row = report.results.find(r => r.strategyId === id);
    const bt = row.trades.map(t => tradeKey(Object.assign({}, t, { tp: t.tp, exitEpoch: t.exitEpoch })));

    assert.deepEqual(plain(bt), plain(live), `${id}: backtest trade list must equal the live pipeline`);
  }
});

test('two backtests over identical inputs are bit-for-bit reproducible', async () => {
  const data = syntheticCandles(2500, { seed: 7 });
  const a = await runBacktest(loadIndicator(), data, ['live_scalp', 'liquidity_sweep']);
  const b = await runBacktest(loadIndicator(), data, ['live_scalp', 'liquidity_sweep']);
  const strip = r => r.results.map(x => ({ id: x.strategyId, n: x.totalTrades, net: x.netProfit, trades: x.trades.map(tradeKey) }));
  assert.deepEqual(plain(strip(a)), plain(strip(b)));
  assert.ok(a.results.some(r => r.totalTrades > 0), 'synthetic data must produce trades for the test to be meaningful');
});

test('no signal may be graded on its own entry candle (no look-ahead)', async () => {
  const data = syntheticCandles(2500, { seed: 3 });
  const report = await runBacktest(loadIndicator(), data, ['live_scalp', 'liquidity_sweep', 'stop_loss_hunt']);
  let checked = 0;
  for (const r of report.results) {
    for (const t of r.trades) {
      if (!Number.isFinite(t.epoch) || !Number.isFinite(t.exitEpoch)) continue;
      /* a trade opened on the final candle is force-EXPIRED when data ends — not a grade */
      if (t.result === 'EXPIRED' && t.epoch === data[data.length - 1].epoch) continue;
      assert.ok(t.exitEpoch > t.epoch, `${r.strategyId}: trade entered at ${t.epoch} resolved on the same candle (${t.exitEpoch})`);
      checked++;
    }
  }
  assert.ok(checked > 20, 'expected a meaningful number of trades to verify');
});

test('execution costs reduce net P&L and are reported per trade', async () => {
  const data = syntheticCandles(2500, { seed: 11 });
  const sb = loadIndicator();
  const free = await runBacktest(sb, data, 'live_scalp', { costs: null });
  const paid = await runBacktest(sb, data, 'live_scalp', { costs: { spreadPct: 0.02, slippagePct: 0.005, commissionPerLot: 0 } });
  const f = free.results[0], p = paid.results[0];
  assert.equal(f.totalTrades, p.totalTrades, 'costs must not change which trades are taken');
  assert.equal(f.totalCost, 0);
  assert.ok(p.totalCost > 0);
  assert.ok(p.netProfit < f.netProfit, 'net profit after costs must be lower');
  assert.ok(Math.abs((f.netProfit - p.netProfit) - p.totalCost) < 1e-6, 'cost delta must equal reported totalCost');
  assert.ok(p.trades.every(t => t.cost >= 0 && Number.isFinite(t.effEntry) && Number.isFinite(t.effExit)));
  assert.equal(paid.config.costs.spreadPct, 0.02);
  assert.equal(free.config.costs, null);
});

test('omitting costs applies the symbol-family defaults; forex/step/volatility differ', () => {
  const sb = loadIndicator();
  const vol = sb.getDefaultBacktestCosts('R_75');
  const step = sb.getDefaultBacktestCosts('stpRNG');
  assert.ok(vol.spreadPct > 0 && step.spreadPct > 0);
  assert.notEqual(vol.spreadPct, step.spreadPct);
  const norm = sb.normalizeBacktestCosts({ spreadPct: 0.5 }, 'R_75');
  assert.equal(norm.spreadPct, 0.5);
  assert.equal(norm.slippagePct, vol.slippagePct, 'missing fields fall back to defaults');
});

test('applyBacktestCosts worsens entry and exit in the adverse direction for both sides', () => {
  const sb = loadIndicator();
  const costs = { spreadPct: 0.1, slippagePct: 0.05, commissionPerLot: 7 };
  const bull = sb.applyBacktestCosts(100, 110, 'BULL', 2, costs);
  assert.ok(bull.effEntry > 100 && bull.effExit < 110);
  assert.equal(bull.commission, 14);
  const bear = sb.applyBacktestCosts(100, 90, 'BEAR', 1, costs);
  assert.ok(bear.effEntry < 100 && bear.effExit > 90);
  /* full spread paid once + slippage twice */
  const expectedDrag = 100 * (0.1 / 200) + 110 * (0.1 / 200) + 100 * 0.0005 + 110 * 0.0005;
  assert.ok(Math.abs(((bull.effEntry - 100) + (110 - bull.effExit)) - expectedDrag) < 1e-9);
});

test('same-candle SL/TP hits are flagged ambiguous and resolved by the shared tie rule', () => {
  const sb = loadIndicator();
  assert.equal(sb.getSlTpTieRule(), 'conservative', 'conservative is the default');
  const s = { entry: 100, sl: 99, tp: 101, dir: 'BULL' };
  assert.equal(sb.resolveBothHit(s), 'LOSS', 'conservative: stop assumed first even at 1:1');
  assert.equal(s._ambiguous, true);
  assert.equal(sb.resolveBothHitFixed({ entry: 100, sl: 99, tp: 101, dir: 'BULL' }, { high: 101.5, low: 98.9 }), 'LOSS');
  assert.equal(sb.resolveBothHit({ entry: 100, sl: 99, tp: 101, partialTpHit: true }), 'WIN', 'banked partial TP still wins');
  assert.equal(sb._btMirrorBothHit(5, 5), 'LOSS');

  sb.setSlTpTieRule('optimistic');
  assert.equal(sb.resolveBothHit({ entry: 100, sl: 99, tp: 101 }), 'WIN', 'optimistic: 1:1 tie → WIN (legacy)');
  assert.equal(sb.resolveBothHit({ entry: 100, sl: 99, tp: 103 }), 'LOSS', 'optimistic: farther TP → LOSS');
  assert.equal(sb._btMirrorBothHit(10, 5), 'WIN');
  assert.equal(sb.setSlTpTieRule('nonsense'), 'conservative', 'unknown values fall back to conservative');
});

test('backtest honours cfg.tieRule for the run and restores the live setting afterwards', async () => {
  /* periodic wide-range spikes guarantee candles that span both SL and TP */
  const data = syntheticCandles(2500, { seed: 5 })
    .map((c, i) => (i % 25 === 0 ? Object.assign({}, c, { high: c.high + 20, low: c.low - 20 }) : c));
  const sb = loadIndicator();
  sb.setSlTpTieRule('conservative');
  const cons = await runBacktest(sb, data, 'liquidity_sweep', { tieRule: 'conservative' });
  const opt  = await runBacktest(sb, data, 'liquidity_sweep', { tieRule: 'optimistic' });
  assert.equal(sb.getSlTpTieRule(), 'conservative', 'live tie rule restored after the replay');
  assert.equal(cons.config.tieRule, 'conservative');
  assert.equal(opt.config.tieRule, 'optimistic');
  const c = cons.results[0], o = opt.results[0];
  assert.ok(c.ambiguous > 0, 'synthetic data must contain ambiguous candles for the test to be meaningful');
  assert.equal(c.ambiguous, o.ambiguous, 'ambiguity count is a property of the data, not the rule');
  assert.ok(c.wins <= o.wins, 'conservative can never report more wins than optimistic');
  assert.ok(c.trades.filter(t => t.ambiguous).length === c.ambiguous);
});

test('out-of-sample split grades both windows and attaches a robustness verdict', async () => {
  const data = syntheticCandles(3000, { seed: 9 });
  const report = await runBacktest(loadIndicator(), data, 'live_scalp', { oosSplitPct: 30 });
  const row = report.results[0];
  assert.ok(row.oos, 'oos block present');
  assert.equal(report.config.oosSplitPct, 30);
  assert.ok(row.oos.inSample.totalTrades + row.oos.outSample.totalTrades === row.totalTrades, 'every trade lands in exactly one window');
  assert.ok(['robust', 'overfit', 'unprofitable', 'insufficient'].includes(row.oos.verdict));
  const split = report.config.oosSplitEpoch;
  assert.ok(row.trades.filter(t => t.epoch >= split).length === row.oos.outSample.totalTrades);
});

test('computeBacktestOosSplit flags a strategy that only wins in-sample as overfit', () => {
  const sb = loadIndicator();
  const mk = (epoch, win) => ({ strategy: 'x', dir: 'BULL', result: win ? 'WIN' : 'LOSS', entry: 100, sl: 99, tp: 102, exitPrice: win ? 102 : 99, epoch, exitEpoch: epoch + 60 });
  const trades = [];
  for (let i = 0; i < 10; i++) trades.push(mk(1000 + i, true));
  for (let i = 0; i < 10; i++) trades.push(mk(5000 + i, false));
  const cfg = { symbol: 'R_75', initialBalance: 1000, sizingMode: 'lot', lotSize: 1, costs: null };
  const r = sb.computeBacktestOosSplit(trades, cfg, 3000);
  assert.equal(r.verdict, 'overfit');
  assert.equal(r.inSample.totalTrades, 10);
  assert.equal(r.outSample.totalTrades, 10);
  const good = sb.computeBacktestOosSplit(trades.map(t => Object.assign({}, t, { result: 'WIN', exitPrice: 102 })), cfg, 3000);
  assert.equal(good.verdict, 'robust');
});

test('a backtest never writes simulated trades to the server or leaves them in localStorage', async () => {
  const calls = [];
  const sb = loadIndicator({ fetch: async (url, o) => { calls.push(String(url)); return { ok: false, status: 0, json: async () => ({}), text: async () => '' }; } });
  const liveHistory = JSON.stringify([{ id: 'live-1', result: 'WIN', strategyType: 'breakout_retest' }]);
  sb.localStorage.setItem('itguru_indicator_signalHistory', liveHistory);
  sb.localStorage.setItem('itguru_indicator_settings', '{"a":1}');
  const before = new Map();
  for (let i = 0; i < sb.localStorage.length; i++) { const k = sb.localStorage.key(i); before.set(k, sb.localStorage.getItem(k)); }

  const data = syntheticCandles(2500, { seed: 13 });
  const report = await runBacktest(sb, data, ['grid_scalper_ma', 'live_scalp', 'liquidity_sweep']);
  assert.ok(report.results.some(r => r.totalTrades > 0));

  assert.deepEqual(calls, [], 'no network calls (trade_outcomes / telegram) may fire during a replay');
  assert.equal(sb.localStorage.getItem('itguru_indicator_signalHistory'), liveHistory, 'live signal history survives the replay');
  for (let i = 0; i < sb.localStorage.length; i++) {
    const k = sb.localStorage.key(i);
    assert.equal(sb.localStorage.getItem(k), before.get(k), `localStorage key ${k} must be unchanged after a backtest`);
  }
  assert.equal(sb.localStorage.length, before.size);
});

test('injected candles are validated: corrupt rows dropped, duplicates removed, order fixed', () => {
  const sb = loadIndicator();
  const out = sb._btNormalizeCandles([
    { open: 1, high: 2, low: 0.5, close: 1.5, epoch: 300 },
    { open: 1, high: 2, low: 0.5, close: 1.5, epoch: 120 },
    { open: 1, high: 0.9, low: 0.5, close: 1.5, epoch: 180 },   /* high < close → corrupt */
    { open: 1, high: 2, low: 0.5, close: 1.5, epoch: 120 },     /* duplicate */
    { open: 'x', high: 2, low: 0.5, close: 1.5, epoch: 240 },   /* NaN */
    { open: 1, high: 2, low: 0.5, close: 1.5, epoch: 60 }
  ], 100, 1000);
  assert.deepEqual(plain(out.map(c => c.epoch)), [120, 300]);
});

test('report exposes expectancy in R, payoff ratio and cost totals so win-rate alone cannot mislead', async () => {
  const data = syntheticCandles(2500, { seed: 17 });
  const report = await runBacktest(loadIndicator(), data, 'live_scalp');
  const r = report.results[0];
  assert.ok(Number.isFinite(r.expectancyR));
  assert.ok(Number.isFinite(r.payoffRatio) || r.payoffRatio === Infinity);
  assert.ok(Number.isFinite(r.totalCost));
  assert.ok(Number.isFinite(r.avgWin) && Number.isFinite(r.avgLoss));
  assert.equal(r.tieRule, 'conservative');
});

test('liquidity sweep stop sits beyond the sweep wick and tight-stop setups are skipped', () => {
  const sb = loadIndicator();
  const detect = (sweep) => plain(vm.runInContext(`
    liquiditySweepEnabled = true; liquiditySweepHistory = []; lastLiquiditySweepIdx = -999;
    emaFast = []; emaSlow = []; atrValue = 10; _multiPanelProcessing = 'R_75';
    candles = [{ open: 100, high: 105, low: 95, close: 100, epoch: 1 }, { open: 100, high: 104, low: 96, close: 100, epoch: 2 }, ${JSON.stringify(sweep)}];
    detectLiquiditySweep();`, sb));
  const sig = detect({ open: 97, high: 99, low: 88, close: 98, epoch: 3 });
  assert.equal(sig.dir, 'BULL');
  assert.ok(sig.sl < 88, `SL ${sig.sl} must be below the sweep low, not at the range edge`);
  assert.equal(detect({ open: 97.5, high: 97.9, low: 95.5, close: 97.8, epoch: 3 }), null, 'risk below the ATR floor is rejected');
});

test('Risk % mode skips Grid Scalper V2 in multi-strategy runs but rejects it on its own', async () => {
  const data = syntheticCandles(300, { seed: 2 });
  const sb = loadIndicator();
  const risk = { sizingMode: 'risk', riskPercent: 1 };
  const report = await runBacktest(sb, data, ['live_scalp', 'grid_scalper_v2'], risk);
  assert.deepEqual(plain(report.results.map(r => r.strategyId)), ['live_scalp']);
  assert.equal(report.config.skippedStrategies[0].strategyId, 'grid_scalper_v2');
  await assert.rejects(runBacktest(sb, data, 'grid_scalper_v2', risk), /fixed lot sizing/);
});
