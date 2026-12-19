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

test('Risk % mode runs Grid Scalper V2 (alone and with others) by re-sizing baskets to a risk-derived lot', async () => {
  const data = syntheticCandles(300, { seed: 2 });
  const sb = loadIndicator();
  const risk = { sizingMode: 'risk', riskPercent: 1 };
  const report = await runBacktest(sb, data, ['live_scalp', 'grid_scalper_v2'], risk);
  assert.deepEqual(plain(report.results.map(r => r.strategyId)).sort(), ['grid_scalper_v2', 'live_scalp']);
  assert.deepEqual(plain(report.config.skippedStrategies), []);
  const solo = await runBacktest(sb, data, 'grid_scalper_v2', risk);
  assert.equal(solo.results[0].strategyId, 'grid_scalper_v2');
});

test('grid basket P&L is rescaled to the risk-% lot against the planned worst-case basket risk', () => {
  const sb = loadIndicator();
  /* BUY basket: first leg 100, stop 90, 3 levels 4 apart → planned risk per
     1.0 lot = 10 + 6 + 2 = 18. Replayed at lot 0.01: one leg closed +5 → +0.05. */
  const basket = {
    strategy: 'grid_scalper_v2', dir: 'BUY', result: 'WIN',
    entry: 100, sl: 90, tp: 105, closedPrice: 105,
    closedProfit: 0.05, gridLotSize: 0.01, gridFills: [{ entry: 100, exit: 105, qty: 1 }],
    gridSpacing: 4, gridMaxTrades: 3, initialStopLoss: 90, epoch: 10, exitEpoch: 20
  };
  const base = { symbol: 'R_75', initialBalance: 1000, startSec: 0, costs: null };
  const lot = sb.computeBacktestMetrics([basket], Object.assign({ sizingMode: 'lot', lotSize: 1 }, base));
  assert.ok(Math.abs(lot.netProfit - 0.05) < 1e-9, 'Lot Size mode keeps the replayed fixed-lot P&L');
  const riskM = sb.computeBacktestMetrics([basket], Object.assign({ sizingMode: 'risk', riskPercent: 1 }, base));
  const expectedLot = (1000 * 0.01) / 18;
  const t = riskM.trades[0];
  assert.ok(Math.abs(t.gridLot - expectedLot) < 1e-7, `lot ${t.gridLot} should be ${expectedLot}`);
  assert.ok(Math.abs(riskM.netProfit - 0.05 * (expectedLot / 0.01)) < 1e-9);
  assert.ok(Math.abs(t.rMultiple - (riskM.netProfit / (10 * expectedLot))) < 1e-3, 'R uses the re-sized lot');
  /* a basket closed by the fixed-currency max-trade-loss cap is not lot-linear → stays at its replayed lot */
  const capped = Object.assign({}, basket, { result: 'LOSS', closedProfit: -0.4, gridFills: [{ entry: 100, exit: 60, qty: 1 }], gridCloseReason: 'Max trade loss reached' });
  const cappedM = sb.computeBacktestMetrics([capped], Object.assign({ sizingMode: 'risk', riskPercent: 1 }, base));
  assert.ok(Math.abs(cappedM.netProfit + 0.4) < 1e-9, 'cap-closed basket is not rescaled');
  assert.equal(cappedM.trades[0].gridRiskPerLot, null);
  /* a basket that closed normally (not via the cap) at the recorded lot can
     still be unsafe to rescale: if its worst floating loss, scaled to the
     risk-derived lot, would have tripped the fixed-currency cap, it must
     stay at its replayed lot too — the cap would have force-closed it
     before it ever reached its recorded win. */
  const nearCap = Object.assign({}, basket, {
    gridWorstFloatingLoss: -0.8, gridMaxTradeLossCap: 40
    /* at expectedLot ≈ 0.556 the lot scale is ~55.6x → |−0.8| × 55.6 ≈ 44.4 ≥ 40 */
  });
  const nearCapM = sb.computeBacktestMetrics([nearCap], Object.assign({ sizingMode: 'risk', riskPercent: 1 }, base));
  assert.ok(Math.abs(nearCapM.netProfit - 0.05) < 1e-9, 'rescale that would breach the cap keeps the replayed P&L');
  assert.equal(nearCapM.trades[0].gridRiskPerLot, null);
  /* portfolio aggregate re-sizes against the combined balance too */
  const agg = sb._btAggregateStrategyResults([{ symbol: 'R_75', trades: riskM.trades }], 2000, Object.assign({ sizingMode: 'risk', riskPercent: 1 }, base));
  assert.ok(Math.abs(agg.netProfit - 0.05 * ((2000 * 0.01 / 18) / 0.01)) < 1e-9);
  /* the aggregate must not fall through to single-leg Risk % sizing for a
     capped basket either — that path reads "dir" as BULL/BEAR, mistakes the
     basket's "BUY" for a short, and would invert this loss into a profit. */
  const cappedAgg = sb._btAggregateStrategyResults([{ symbol: 'R_75', trades: cappedM.trades }], 2000, Object.assign({ sizingMode: 'risk', riskPercent: 1 }, base));
  assert.ok(Math.abs(cappedAgg.netProfit + 0.4) < 1e-9, 'aggregate keeps the capped basket at its replayed loss, not an inverted profit');
  /* A lot that passes the cap check at the per-symbol balance (1000) can
     still breach it once _btAggregateStrategyResults() resizes against a
     larger combined portfolio balance (10000): at the per-symbol lot the
     scaled worst floating loss stays under the cap (gridRiskPerLot stays
     finite above), but at the much bigger portfolio-derived lot it would
     have tripped the fixed-currency cap. The aggregate must recheck and,
     if it breaches, price the basket at its actual replayed lot instead
     — same as a basket the cap already closed. */
  const portfolioBreach = Object.assign({}, basket, {
    gridWorstFloatingLoss: -0.5, gridMaxTradeLossCap: 100
  });
  const portfolioBreachM = sb.computeBacktestMetrics([portfolioBreach], Object.assign({ sizingMode: 'risk', riskPercent: 1 }, base));
  assert.ok(Number.isFinite(portfolioBreachM.trades[0].gridRiskPerLot), 'per-symbol balance does not breach the cap, so it stays linear here');
  const portfolioBreachAgg = sb._btAggregateStrategyResults([{ symbol: 'R_75', trades: portfolioBreachM.trades }], 10000, Object.assign({ sizingMode: 'risk', riskPercent: 1 }, base));
  assert.ok(Math.abs(portfolioBreachAgg.netProfit - 0.05) < 1e-9, 'aggregate falls back to the replayed lot when the portfolio-resized lot would breach the cap');
  assert.ok(Math.abs(portfolioBreachAgg.trades[0].gridLot - 0.01) < 1e-9, 'aggregate records the replayed lot, not the breaching portfolio lot');
});

test('Grid Scalper V2 worst floating loss is not recorded from a candle that exits at TP3 (or the stop) intrabar', () => {
  const sb = loadIndicator();
  /* BUY basket, single leg @ 100, stop 90 (risk 10). TP1/TP2/TP3 at
     110/115/122. The candle's high clears TP3 but its close (80) implies a
     deep hypothetical floating loss if the basket were still open at the
     close — it isn't, because TP3 is hit intrabar first. */
  const signal = {
    dir: 'BUY', entry: 100, atr: 1,
    maxTrades: 1, gridSpacing: 5, lotSize: 1,
    trades: [{ level: 1, entry: 100, remaining: 1, openedIdx: 0 }],
    tpShares: { tp1: 0.3, tp2: 0.3, tp3: 0.4 },
    tpRR: { tp1: 1, tp2: 1.5, tp3: 2.2 },
    stopMode: 'atr', stopLoss: 90, initialStopLoss: 90, sl: 90,
    targets: [], fills: [],
    realizedProfit: 0, totalProfit: 0, floatingLoss: 0, worstFloatingLoss: 0,
    peakProfit: 0, maxDrawdownAbs: 0,
    remainingSharePool: 1, breakEvenMoved: false,
    result: 'PENDING', status: 'ACTIVE', closeReason: '',
    candleIdx: 0
  };
  sb.gridV2_refreshSignalLevels(signal);
  const candle = { open: 105, high: 125, low: 94, close: 80 };
  const result = sb.gridV2_manageOpenSignal(signal, candle, 1);
  assert.equal(result, true);
  assert.equal(signal.status, 'CLOSED');
  assert.equal(signal.result, 'WIN');
  assert.equal(signal.worstFloatingLoss, 0, 'the closing-candle hypothetical floating loss must not be recorded once TP3 already closed the basket intrabar');
  assert.equal(signal.peakProfit, 0, 'peak/drawdown tracking is likewise skipped once the basket exits before the cap check');
});

test('multi-panel feed messages are deferred while a backtest owns the chart globals, then replayed', () => {
  const sb = loadIndicator();
  const ev = code => vm.runInContext(code, sb);
  const p = ev("const __p = createPanelState('R_25'); multiPanels.set('R_25', __p); connectPanel(__p); __p;");
  assert.equal(typeof p.ws.onmessage, 'function');

  /* Simulate a replay in progress: the backtest owns `candles`. */
  const replay = syntheticCandles(50, { seed: 5, price: 7300 });
  ev(`backtestEngineRunning = true; candles = ${JSON.stringify(replay)};`);
  const live = syntheticCandles(40, { seed: 9, start: 1800000000, price: 4000 });
  p.ws.onmessage({ data: JSON.stringify({ msg_type: 'candles', candles: live }) });
  p.ws.onmessage({ data: JSON.stringify({ msg_type: 'ohlc', ohlc: { open: 4001, high: 4002, low: 4000, close: 4001.5, open_time: 1800000000 + 40 * 60 } }) });

  assert.equal(plain(ev('candles.length')), 50, 'live candles must not replace the replay series');
  assert.equal(plain(ev('candles[candles.length - 1].close')), replay[replay.length - 1].close);
  assert.equal(p._btDeferred.length, 2);
  assert.ok(!Array.isArray(p.candles) || p.candles.length === 0, 'panel state untouched while deferred');

  /* Run ends → buffered feed is applied to the panel's own state. */
  ev('backtestEngineRunning = false;');
  sb._btFlushDeferredPanelFeeds();
  assert.equal(p._btDeferred, null);
  assert.ok(Array.isArray(p.candles) && p.candles.length >= 40, `panel received its history batch (${p.candles && p.candles.length})`);
  assert.equal(plain(ev('_multiPanelProcessing')), null);
});

test('sweep strategies reject stops whose round-trip cost exceeds 15% of 1R on Step Indices (ATR floor alone passes them)', () => {
  const sb = loadIndicator();
  /* Step Index 300 at ~13,000: default step costs 0.004% spread + 2×0.001% slippage
     → ≈0.78/unit round trip → minimum tradable risk ≈ 5.2 points. ATR 10 → ATR floor
     is only 5 points, so a 5.1-point stop passes the ATR floor but not the cost floor. */
  assert.ok(Math.abs(sb.getEstimatedRoundTripCostPerUnit('stpRNG3', 13000) - 0.78) < 1e-9);
  assert.equal(sb.isRiskTooSmallForCosts('stpRNG3', 13000, 5.1), true);
  assert.equal(sb.isRiskTooSmallForCosts('stpRNG3', 13000, 5.3), false);
  /* Volatility index: the cost floor (≈0.014% of price / 0.15 ≈ 0.09%) sits below
     the existing 0.5×ATR floor (V75 5m ATR ≈ 0.3% of price → ≈0.15%), so it never
     binds there; on a Step Index (ATR ≈ 0.05% of price → floor 0.025%) it does. */
  const volCostFloor = sb.getEstimatedRoundTripCostPerUnit('R_75', 13000) / 0.15;
  assert.ok(volCostFloor < 0.5 * 13000 * 0.003, `volatility cost floor ${volCostFloor} must stay below the ATR floor`);
  const stepCostFloor = sb.getEstimatedRoundTripCostPerUnit('stpRNG3', 13000) / 0.15;
  assert.ok(stepCostFloor > 0.5 * 13000 * 0.0005, `step cost floor ${stepCostFloor} must exceed the ATR floor`);

  const detect = (symbol, sweepLow) => plain(vm.runInContext(`
    liquiditySweepEnabled = true; liquiditySweepHistory = []; lastLiquiditySweepIdx = -999;
    emaFast = []; emaSlow = []; atrValue = 10; _multiPanelProcessing = ${JSON.stringify(symbol)};
    candles = [{ open: 13000, high: 13005, low: 12995, close: 13000, epoch: 1 },
               { open: 13000, high: 13004, low: 12996, close: 13000, epoch: 2 },
               { open: 12997, high: 12999, low: ${sweepLow}, close: 12998, epoch: 3 }];
    detectLiquiditySweep();`, sb));
  /* risk = close − (low − 0.1·ATR·slBufferMult); choose lows giving ≈4 vs ≈12 points */
  assert.equal(detect('stpRNG3', 12995), null, 'tight step stop rejected by the cost floor');
  const ok = detect('stpRNG3', 12987);
  assert.ok(ok && ok.dir === 'BULL', 'wider step stop still trades');
  const vol = detect('R_75', 12983);
  assert.ok(vol && vol.dir === 'BULL', 'volatility index detection unaffected');
});
