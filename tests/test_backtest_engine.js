const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const source = fs.readFileSync(path.resolve(__dirname, '../indicator/indicator.js'), 'utf8');

function extractFunction(name) {
  const startToken = `function ${name}(`;
  const asyncStartToken = `async function ${name}(`;
  const start = source.indexOf(asyncStartToken) !== -1
    ? source.indexOf(asyncStartToken)
    : source.indexOf(startToken);
  if (start === -1) throw new Error(`Missing function ${name}`);
  let i = source.indexOf('(', start);
  let parenDepth = 0;
  for (; i < source.length; i++) {
    const ch = source[i];
    if (ch === '(') parenDepth++;
    if (ch === ')') {
      parenDepth--;
      if (parenDepth === 0) { i = source.indexOf('{', i); break; }
    }
  }
  let depth = 0;
  for (; i < source.length; i++) {
    const ch = source[i];
    if (ch === '{') depth++;
    if (ch === '}') {
      depth--;
      if (depth === 0) return source.slice(start, i + 1);
    }
  }
  throw new Error(`Unclosed function ${name}`);
}

const EXPORTED = [
  'registerBacktestStrategy', 'getBacktestStrategies', 'getBacktestStrategy',
  'auditBacktestRegistry', 'backtestContractSize', 'backtestDirSign',
  'backtestExitPrice', 'computeBacktestMetrics', 'buildBacktestReportRows',
  'formatBacktestReport', 'exportBacktestCSV', 'getBacktestEquityCurve',
  'exportBacktestReport', '_btHarvest', '_btSnapshotStrategyState',
  '_btRestoreStrategyState', '_btNum', '_btPF',
  'normalizeBacktestCosts', 'getDefaultBacktestCosts', 'applyBacktestCosts',
  '_btIsGridBasket', '_btGridPlannedRiskPerLot', '_btGridLotForSizing', '_btGridBasketIsLotLinear',
  '_btGridBasketLotForSizing', '_btGridBasketCapWouldBreach',
  'getMarketType', 'getMarketTypeLabel', 'getBacktestSymbolUniverse',
  'resolveBacktestSymbols', '_btAggregateStrategyResults',
  '_btMirrorBothHit', '_btMirrorOppositeTrade',
  'getSlTpTieRule', 'setSlTpTieRule', 'resolveAmbiguousBothHit', '_btOosLabel'
];

function loadEngine() {
  const harness = [
    'const BACKTEST_STRATEGY_REGISTRY = new Map();',
    'const _BT_NOOP = () => {};',
    'const BT_TERMINAL_RESULTS = ["WIN", "LOSS", "BREAKEVEN", "EXPIRED"];',
    'const BACKTEST_REPORT_COLUMNS = ["Symbol","Strategy","Trades","Win Rate","Profit","Profit %","Drawdown","Profit Factor","Expectancy (R)","Costs","Ambiguous","OOS"];',
    'const MARKET_TYPE_LABELS = { step: "Step indices", volatility: "Volatility indices", boom: "Boom indices" };',
    'let _multiPanelProcessing = null;',
    'const UI = {};',
    'const document = null;',
    'function migrateSymbol(s) { return String(s || "").trim(); }',
    'let lastBacktestReport = null;',
    'const SL_TP_TIE_RULES = ["conservative", "optimistic"];',
    'let slTpTieRule = "conservative";',
    'const SYMBOL_SPECS = { R_100: { type: "synthetic", contractSize: 1 }, frxEURUSD: { type: "forex", contractSize: 100000 } };',
    'const BACKTEST_DEFAULT_COSTS = Object.freeze({ volatility: { spreadPct: 0.010, slippagePct: 0.002, commissionPerLot: 0 }, step: { spreadPct: 0.004, slippagePct: 0.001, commissionPerLot: 0 }, jump: { spreadPct: 0.015, slippagePct: 0.003, commissionPerLot: 0 }, boom: { spreadPct: 0.020, slippagePct: 0.005, commissionPerLot: 0 }, crash: { spreadPct: 0.020, slippagePct: 0.005, commissionPerLot: 0 }, forex: { spreadPct: 0.015, slippagePct: 0.003, commissionPerLot: 0 }, commodity: { spreadPct: 0.020, slippagePct: 0.003, commissionPerLot: 0 }, default: { spreadPct: 0.010, slippagePct: 0.002, commissionPerLot: 0 } });',
    'const STRATEGY_DISPLAY_LABELS = { demo_strat: "Demo Strategy" };',
    'const GRID_V2_CAP_CLOSE_REASON = "Max trade loss reached";',
    'const STRATEGY_TYPE_TO_OPPOSITE_KEY = { demo_strat: "demoStrat" };',
    'function resolveStrategyDisplayLabel(k, f) { return STRATEGY_DISPLAY_LABELS[k] || f; }',
    ...EXPORTED.map(extractFunction),
    `module.exports = { ${EXPORTED.join(', ')}, BACKTEST_STRATEGY_REGISTRY, BACKTEST_REPORT_COLUMNS };`
  ].join('\n');

  const context = { module: { exports: {} }, console };
  vm.createContext(context);
  vm.runInContext(harness, context);
  return context.module.exports;
}

test('registry auto-exposes any registered strategy, current or future', () => {
  const api = loadEngine();
  assert.equal(api.auditBacktestRegistry().sort().join(','), 'breakout_retest,demo_strat,live_scalp');

  let enabled = false;
  let history = [];
  api.registerBacktestStrategy({
    id: 'demo_strat',
    isEnabled: () => enabled,
    setEnabled: v => { enabled = v; },
    getHistory: () => history,
    setHistory: v => { history = v; }
  });

  const all = api.getBacktestStrategies();
  assert.equal(all.length, 1);
  assert.equal(all[0].label, 'Demo Strategy');
  assert.equal(api.getBacktestStrategy('demo_strat').id, 'demo_strat');
  assert.equal(api.getBacktestStrategy('demoStrat').id, 'demo_strat', 'camelCase alias resolves');
  assert.ok(!api.auditBacktestRegistry().includes('demo_strat'), 'registered id leaves the audit list');
});

test('a backtest run restores the user\'s live strategy state exactly', () => {
  const api = loadEngine();
  let enabled = true;
  let history = [{ result: 'WIN' }];
  let cooldown = 42;
  api.registerBacktestStrategy({
    id: 'demo_strat',
    isEnabled: () => enabled, setEnabled: v => { enabled = v; },
    getHistory: () => history, setHistory: v => { history = v; },
    getCooldown: () => cooldown, setCooldown: v => { cooldown = v == null ? -999 : v; }
  });

  const snap = api._btSnapshotStrategyState();
  const entry = api.BACKTEST_STRATEGY_REGISTRY.get('demo_strat');
  entry.setEnabled(false);
  entry.reset();
  assert.equal(enabled, false);
  assert.equal(history.length, 0);
  assert.equal(cooldown, -999);

  api._btRestoreStrategyState(snap);
  assert.equal(enabled, true);
  assert.equal(JSON.stringify(history), JSON.stringify([{ result: 'WIN' }]));
  assert.equal(cooldown, 42);
});

test('harvester captures each resolved signal exactly once', () => {
  const api = loadEngine();
  const history = [
    { dir: 'BULL', result: 'PENDING', entry: 1, sl: 0.5, tp: 2 },
    { dir: 'BEAR', result: 'LOSS', entry: 10, sl: 11, tp: 8, exitPrice: 11 }
  ];
  const strategy = api.registerBacktestStrategy({ id: 'demo_strat', getHistory: () => history });

  const sink = [];
  api._btHarvest(strategy, sink, { epoch: 100 });
  assert.equal(sink.length, 1);
  assert.equal(sink[0].strategy, 'demo_strat');
  assert.equal(sink[0].exitEpoch, 100);

  api._btHarvest(strategy, sink, { epoch: 200 });
  assert.equal(sink.length, 1, 'already-harvested signals are not double counted');

  history[0].result = 'WIN';
  api._btHarvest(strategy, sink, { epoch: 300 });
  assert.equal(sink.length, 2, 'newly resolved signals are picked up');
});

test('exit price honours trailing / break-even / partial exits recorded by live logic', () => {
  const api = loadEngine();
  assert.equal(api.backtestExitPrice({ result: 'WIN', entry: 100, sl: 95, tp: 110, exitPrice: 104 }), 104);
  assert.equal(api.backtestExitPrice({ result: 'WIN', entry: 100, sl: 95, tp: 110, closedPrice: 107 }), 107);
  assert.equal(api.backtestExitPrice({ result: 'WIN', entry: 100, sl: 95, tp: 110 }), 110);
  assert.equal(api.backtestExitPrice({ result: 'LOSS', entry: 100, sl: 95, tp: 110, trailingSL: 101 }), 101, 'trailing stop wins over the original SL');
  assert.equal(api.backtestExitPrice({ result: 'LOSS', entry: 100, sl: 95, tp: 110 }), 95);
  assert.equal(api.backtestExitPrice({ result: 'EXPIRED', entry: 100, sl: 95, tp: 110 }), 100, 'expired signals are flat');
});

test('metrics compute net profit, win rate, profit factor and max drawdown', () => {
  const api = loadEngine();
  const cfg = {
    symbol: 'R_100', startSec: 0, endSec: 1,
    initialBalance: 1000, sizingMode: 'lot', lotSize: 1, riskPercent: 0
  };
  const trades = [
    { strategy: 'demo_strat', dir: 'BULL', result: 'WIN',  entry: 100, sl: 90, tp: 120 }, /* +20 */
    { strategy: 'demo_strat', dir: 'BULL', result: 'LOSS', entry: 100, sl: 90, tp: 120 }, /* -10 */
    { strategy: 'demo_strat', dir: 'BEAR', result: 'WIN',  entry: 100, sl: 110, tp: 95 }, /*  +5 */
    { strategy: 'demo_strat', dir: 'BEAR', result: 'LOSS', entry: 100, sl: 110, tp: 95 }  /* -10 */
  ];

  const m = api.computeBacktestMetrics(trades, cfg);
  assert.equal(m.totalTrades, 4);
  assert.equal(m.wins, 2);
  assert.equal(m.losses, 2);
  assert.equal(m.winRate, 50);
  assert.equal(+m.netProfit.toFixed(6), 5);
  assert.equal(+m.profitPct.toFixed(6), 0.5);
  assert.equal(m.grossProfit, 25);
  assert.equal(m.grossLoss, 20);
  assert.equal(+m.profitFactor.toFixed(4), 1.25);
  assert.equal(m.finalBalance, 1005);
  /* Peak 1020 after trade 1, trough 1005 after trade 4 → 15 (1.47%) */
  assert.equal(+m.maxDrawdown.toFixed(6), 15);
  assert.equal(+m.maxDrawdownPct.toFixed(4), +(15 / 1020 * 100).toFixed(4));
  assert.equal(m.equityCurve.length, 5, 'equity curve seeds the opening balance then one point per trade');
  assert.equal(m.equityCurve[0].balance, 1000);
  assert.equal(m.equityCurve[4].balance, 1005);
  assert.equal(m.trades[0].rMultiple, 2);
});

test('win rate grades timed-out trades by realized net P&L, not exit label', () => {
  const api = loadEngine();
  const cfg = {
    symbol: 'R_100', startSec: 0, endSec: 1,
    initialBalance: 1000, sizingMode: 'lot', lotSize: 1, riskPercent: 0
  };
  const trades = [
    { strategy: 'demo_strat', dir: 'BULL', result: 'EXPIRED', entry: 100, sl: 90, tp: 120, exitPrice: 110 },
    { strategy: 'demo_strat', dir: 'BEAR', result: 'EXPIRED', entry: 100, sl: 110, tp: 90, exitPrice: 105 },
    { strategy: 'demo_strat', dir: 'BULL', result: 'WIN', entry: 100, sl: 90, tp: 110, exitPrice: 100.1 }
  ];

  const metrics = api.computeBacktestMetrics(trades, {
    ...cfg,
    costs: { spreadPct: 0.2, slippagePct: 0.1, commissionPerLot: 0 }
  });
  assert.equal(metrics.wins, 1);
  assert.equal(metrics.losses, 2);
  assert.equal(metrics.expired, 2);
  assert.ok(Math.abs(metrics.winRate - 100 / 3) < 1e-10);
  assert.ok(metrics.trades[2].pnl < 0, 'execution costs can turn a labeled WIN into a net loss');
  assert.equal(metrics.trades[0].result, 'EXPIRED', 'exit reason remains available separately from profitability');

  const portfolio = api._btAggregateStrategyResults([{
    symbol: 'R_100',
    trades: [
      { ...trades[0], pnl: 10 },
      { ...trades[1], pnl: -5 },
      { ...trades[2], pnl: -0.3 }
    ]
  }], 1000);
  assert.equal(portfolio.wins, 1);
  assert.equal(portfolio.losses, 2);
  assert.equal(portfolio.expired, 2);
  assert.ok(Math.abs(portfolio.winRate - 100 / 3) < 1e-10);
});

test('risk % sizing compounds off the running balance', () => {
  const api = loadEngine();
  const cfg = {
    symbol: 'R_100', startSec: 0, endSec: 1,
    initialBalance: 1000, sizingMode: 'risk', riskPercent: 2, lotSize: 0
  };
  const trades = [
    { strategy: 's', dir: 'BULL', result: 'LOSS', entry: 100, sl: 90, tp: 120 },
    { strategy: 's', dir: 'BULL', result: 'LOSS', entry: 100, sl: 90, tp: 120 }
  ];
  const m = api.computeBacktestMetrics(trades, cfg);
  assert.equal(+m.trades[0].pnl.toFixed(4), -20, 'first loss risks 2% of 1000');
  assert.equal(+m.trades[1].pnl.toFixed(4), -19.6, 'second loss risks 2% of the reduced balance');
  assert.equal(+m.finalBalance.toFixed(4), 960.4);
});

test('lot sizing applies the symbol contract size', () => {
  const api = loadEngine();
  assert.equal(api.backtestContractSize('R_100'), 1);
  assert.equal(api.backtestContractSize('frxEURUSD'), 100000);
  assert.equal(api.backtestContractSize('UNKNOWN'), 1);

  const m = api.computeBacktestMetrics(
    [{ strategy: 's', dir: 'BULL', result: 'WIN', entry: 1.1, sl: 1.09, tp: 1.12 }],
    { symbol: 'frxEURUSD', startSec: 0, endSec: 1, initialBalance: 10000, sizingMode: 'lot', lotSize: 0.1 }
  );
  assert.equal(+m.netProfit.toFixed(2), 200);
});

test('profit factor is infinite with no losses and zero with no trades', () => {
  const api = loadEngine();
  const base = { symbol: 'R_100', startSec: 0, endSec: 1, initialBalance: 100, sizingMode: 'lot', lotSize: 1 };
  const winOnly = api.computeBacktestMetrics(
    [{ strategy: 's', dir: 'BULL', result: 'WIN', entry: 10, sl: 9, tp: 12 }], base);
  assert.equal(winOnly.profitFactor, Infinity);

  const none = api.computeBacktestMetrics([], base);
  assert.equal(none.profitFactor, 0);
  assert.equal(none.totalTrades, 0);
  assert.equal(none.winRate, 0);
  assert.equal(none.netProfit, 0);
});

test('report output is limited to the required columns', () => {
  const api = loadEngine();
  const report = {
    config: { symbol: 'R_100' },
    results: [Object.assign(
      { symbol: 'R_100', strategyId: 'demo_strat', strategy: 'Demo Strategy' },
      api.computeBacktestMetrics(
        [{ strategy: 'demo_strat', dir: 'BULL', result: 'WIN', entry: 100, sl: 90, tp: 120 }],
        { symbol: 'R_100', startSec: 0, endSec: 1, initialBalance: 1000, sizingMode: 'lot', lotSize: 1 }
      )
    )]
  };

  const rows = api.buildBacktestReportRows(report);
  assert.equal(Object.keys(rows[0]).join(','), Array.from(api.BACKTEST_REPORT_COLUMNS).join(','));
  assert.deepEqual(Object.assign({}, rows[0]), {
    Symbol: 'R_100', Strategy: 'Demo Strategy', Trades: 1, 'Win Rate': '100.0%',
    Profit: '20.00', 'Profit %': '2.00%', Drawdown: '0.00%', 'Profit Factor': '∞',
    'Expectancy (R)': '2.00', Costs: '0.00', Ambiguous: '0%', OOS: '--'
  });

  const text = api.formatBacktestReport(report);
  assert.ok(text.startsWith('Symbol'));
  assert.equal(text.split('\n').length, 3);

  const csv = api.exportBacktestCSV(report);
  assert.equal(csv.split('\n')[0], Array.from(api.BACKTEST_REPORT_COLUMNS).join(','));
  assert.ok(csv.includes('"Demo Strategy"'));

  assert.equal(api.getBacktestEquityCurve('demo_strat', report).length, 2);
  const exported = api.exportBacktestReport(report);
  assert.notEqual(exported, report, 'export is a deep clone');
  assert.equal(exported.results[0].strategyId, 'demo_strat');
});

test('opposite mode mirrors SL/TP around entry, preserving risk/reward distances', () => {
  const api = loadEngine();
  const data = [
    { epoch: 100, open: 100, high: 101, low: 99,  close: 100 }, /* entry candle */
    { epoch: 200, open: 100, high: 103, low: 96,  close: 97 },  /* mirrored BEAR→BULL: TP(110) not reached, SL(95) not reached */
    { epoch: 300, open: 97,  high: 98,  low: 94,  close: 95 }   /* dips to 94 → hits mirrored SL (95) for the new BULL trade */
  ];
  const epochIndex = new Map(data.map((c, i) => [c.epoch, i]));

  /* Original trade: BEAR, entry 100, sl 105 (risk 5), tp 90 (reward 10), resolved WIN at epoch 100. */
  const original = { strategy: 's', dir: 'BEAR', result: 'WIN', entry: 100, sl: 105, tp: 90, epoch: 100, exitEpoch: 100 };
  const mirrored = api._btMirrorOppositeTrade(original, data, epochIndex);

  assert.equal(mirrored.dir, 'BULL');
  assert.equal(mirrored.sl, 95, 'mirrored SL preserves the original 5-unit risk distance below entry');
  assert.equal(mirrored.tp, 110, 'mirrored TP preserves the original 10-unit reward distance above entry');
  assert.equal(mirrored.entry, 100);
  assert.equal(mirrored.result, 'LOSS', 'price dipping to 94 hits the mirrored SL before ever reaching the mirrored TP');
  assert.equal(mirrored.exitPrice, 95);
  assert.equal(mirrored.exitEpoch, 300);
});

test('opposite mode resolves WIN when the mirrored TP is reached first', () => {
  const api = loadEngine();
  const data = [
    { epoch: 100, open: 100, high: 101, low: 99, close: 100 },
    { epoch: 200, open: 100, high: 112, low: 99, close: 111 } /* rallies through mirrored TP (110) */
  ];
  const epochIndex = new Map(data.map((c, i) => [c.epoch, i]));
  const original = { strategy: 's', dir: 'BEAR', result: 'LOSS', entry: 100, sl: 105, tp: 90, epoch: 100, exitEpoch: 100 };
  const mirrored = api._btMirrorOppositeTrade(original, data, epochIndex);

  assert.equal(mirrored.dir, 'BULL');
  assert.equal(mirrored.result, 'WIN');
  assert.equal(mirrored.exitPrice, 110);
  assert.equal(mirrored.exitEpoch, 200);
});

test('opposite mode expires when neither mirrored level is reached by the end of data', () => {
  const api = loadEngine();
  const data = [
    { epoch: 100, open: 100, high: 101, low: 99, close: 100 },
    { epoch: 200, open: 100, high: 102, low: 98, close: 101 }
  ];
  const epochIndex = new Map(data.map((c, i) => [c.epoch, i]));
  const original = { strategy: 's', dir: 'BULL', result: 'WIN', entry: 100, sl: 90, tp: 120, epoch: 100, exitEpoch: 100 };
  const mirrored = api._btMirrorOppositeTrade(original, data, epochIndex);

  assert.equal(mirrored.dir, 'BEAR');
  assert.equal(mirrored.result, 'EXPIRED');
  assert.equal(mirrored.exitPrice, 101, 'expired trades close flat at the last candle close');
  assert.equal(mirrored.exitEpoch, 200);
});

test('opposite mode both-hit tie-break follows the shared SL/TP tie rule', () => {
  const api = loadEngine();
  assert.equal(api.getSlTpTieRule(), 'conservative', 'conservative (stop first) is the default');
  assert.equal(api._btMirrorBothHit(5, 5), 'LOSS', 'conservative: 1:1 tie resolves LOSS');
  assert.equal(api._btMirrorBothHit(10, 5), 'LOSS', 'conservative: even a closer TP resolves LOSS');
  assert.equal(api._btMirrorBothHit(5, 10), 'LOSS');

  api.setSlTpTieRule('optimistic');
  assert.equal(api._btMirrorBothHit(5, 5), 'WIN', 'optimistic (legacy): 1:1 tie resolves WIN');
  assert.equal(api._btMirrorBothHit(10, 5), 'WIN', 'optimistic: closer TP resolves WIN');
  assert.equal(api._btMirrorBothHit(5, 10), 'LOSS', 'optimistic: closer SL resolves LOSS');
  assert.equal(api.setSlTpTieRule('garbage'), 'conservative', 'unknown rule falls back to conservative');
});

test('a symbol scope expands to the whole instrument family', () => {
  const api = loadEngine();
  const universe = ['stpRNG', 'stpRNG2', 'stpRNG3', 'R_100', 'R_75', 'BOOM1000'];

  assert.equal(api.resolveBacktestSymbols('stpRNG2', 'one', universe).join(','), 'stpRNG2');

  const group = api.resolveBacktestSymbols('stpRNG2', 'group', universe);
  assert.equal(group[0], 'stpRNG2', 'selected symbol runs first');
  assert.equal(Array.from(group).sort().join(','), 'stpRNG,stpRNG2,stpRNG3');

  const all = api.resolveBacktestSymbols('R_100', 'all', universe);
  assert.equal(all.length, universe.length, 'every symbol is included exactly once');
  assert.equal(all[0], 'R_100');

  assert.equal(api.resolveBacktestSymbols('', 'group', universe).length, 0);
  assert.equal(api.getMarketTypeLabel('step'), 'Step indices');
  assert.equal(api.getMarketTypeLabel('mystery'), 'mystery instruments');
});

test('a multi-symbol run reports one combined row per strategy', () => {
  const api = loadEngine();
  const cfgFor = symbol => ({ symbol, startSec: 0, endSec: 1, initialBalance: 1000, sizingMode: 'lot', lotSize: 1 });
  const rowA = Object.assign({ symbol: 'stpRNG', strategyId: 'demo_strat' }, api.computeBacktestMetrics(
    [{ strategy: 'demo_strat', dir: 'BULL', result: 'WIN', entry: 100, sl: 90, tp: 120, exitEpoch: 10 }],
    cfgFor('stpRNG')));
  const rowB = Object.assign({ symbol: 'stpRNG2', strategyId: 'demo_strat' }, api.computeBacktestMetrics(
    [{ strategy: 'demo_strat', dir: 'BULL', result: 'LOSS', entry: 100, sl: 90, tp: 120, exitEpoch: 5 }],
    cfgFor('stpRNG2')));

  const agg = api._btAggregateStrategyResults([rowA, rowB], 1000);
  assert.equal(agg.totalTrades, 2);
  assert.equal(agg.wins, 1);
  assert.equal(agg.losses, 1);
  assert.equal(agg.netProfit, rowA.netProfit + rowB.netProfit);
  /* Trades are merged chronologically, so the loss (epoch 5) precedes the win. */
  assert.equal(Array.from(agg.trades).map(t => t.symbol).join(','), 'stpRNG2,stpRNG');
  assert.equal(agg.equityCurve.length, 3);
  assert.ok(agg.maxDrawdownPct > 0, 'a losing symbol must show up in the combined drawdown');

  assert.equal(api._btAggregateStrategyResults([], 1000).totalTrades, 0);
});

test('harvester preserves a zero closedProfit instead of treating it as missing', () => {
  const api = loadEngine();
  const history = [
    { dir: 'BULL', result: 'WIN', entry: 1, sl: 0.5, tp: 2, closedProfit: 0, lotSize: 0.1, fills: [{ qty: 1, entry: 1, exit: 2 }] }
  ];
  const strategy = api.registerBacktestStrategy({ id: 'grid_demo', getHistory: () => history });
  const sink = [];
  api._btHarvest(strategy, sink, { epoch: 100 });
  assert.equal(sink.length, 1);
  assert.equal(sink[0].closedProfit, 0, 'a break-even grid basket must still be priced as a Grid trade, not fall back to null');
});

test('Grid net P&L after costs drives the R-multiple, not the frictionless move', () => {
  const api = loadEngine();
  /* Single BUY leg 100 -> 110, SL 90, size 0.1, with a $2 commission: gross
     +$1, net -$1 after costs. R-multiple must flip sign to match the net
     loss, not stay positive from the frictionless 1R move. */
  const trades = [{
    strategy: 'grid_demo', dir: 'BULL', result: 'WIN',
    entry: 100, sl: 90, tp: 110, closedProfit: 1,
    gridLotSize: 0.1, gridFills: [{ qty: 1, entry: 100, exit: 110 }]
  }];
  const cfg = {
    symbol: 'R_100', startSec: 0, endSec: 1, initialBalance: 1000,
    sizingMode: 'lot', lotSize: 1,
    costs: { spreadPct: 0, slippagePct: 0, commissionPerLot: 20 }
  };
  const m = api.computeBacktestMetrics(trades, cfg);
  assert.equal(+m.trades[0].pnl.toFixed(4), -1, 'net P&L after the $2 commission is -$1');
  assert.equal(m.trades[0].rMultiple, -1, 'R-multiple must be derived from the net loss, not the gross +1R move');
});

test('Grid R risk uses position units, not lots scaled by contract size (EUR/USD regression)', () => {
  const api = loadEngine();
  /* One BUY leg stopped out exactly at its risk distance: entry 1.10000,
     original stop 1.09900 (0.00100 risk), lotSize treated as position units
     (see Grid P&L units memory) so the leg's P&L is -0.00100. On a
     contractSize-100000 symbol like EUR/USD, multiplying the risk by
     contractSize would shrink R by a factor of 100000 and round a full
     stop-loss to 0R instead of -1R. */
  const trades = [{
    strategy: 'grid_demo', dir: 'BULL', result: 'LOSS',
    entry: 1.10000, sl: 1.09900, tp: 1.11000, closedProfit: -0.00100,
    gridLotSize: 1, gridFills: [{ qty: 1, entry: 1.10000, exit: 1.09900 }]
  }];
  const cfg = {
    symbol: 'frxEURUSD', startSec: 0, endSec: 1, initialBalance: 1000,
    sizingMode: 'lot', lotSize: 1
  };
  const m = api.computeBacktestMetrics(trades, cfg);
  assert.equal(m.trades[0].rMultiple, -1, 'a full-stop loss on a contractSize=100000 symbol must still round to -1R');
});

test('Grid R sums each filled leg\'s risk at the basket\'s initial stop, not first-entry/final-stop', () => {
  const api = loadEngine();
  /* Two-leg basket: leg1 at 100, leg2 at 99 (price moved against the BUY
     before the grid added a second leg), both opened against the basket's
     original stop at 90. The stop is later moved to breakeven (99.5) once
     in profit, so first-entry/final-stop risk (100-99.5=0.5) would badly
     overstate R; the real risk, summed per leg at the original stop, is
     (100-90)*1 + (99-90)*1 = 19. */
  const history = [{
    dir: 'BULL', result: 'WIN', entry: 100, sl: 99.5, tp: 110, closedProfit: 2,
    lotSize: 1, initialStopLoss: 90,
    fills: [{ qty: 1, entry: 100, exit: 110 }, { qty: 1, entry: 99, exit: 110 }]
  }];
  const strategy = api.registerBacktestStrategy({ id: 'grid_demo', getHistory: () => history });
  const sink = [];
  api._btHarvest(strategy, sink, { epoch: 100 });
  assert.equal(sink[0].initialStopLoss, 90, '_btHarvest must carry the basket\'s original stop through to the harvested trade');

  const cfg = {
    symbol: 'R_100', startSec: 0, endSec: 1, initialBalance: 1000,
    sizingMode: 'lot', lotSize: 1
  };
  const m = api.computeBacktestMetrics(sink, cfg);
  assert.equal(m.trades[0].rMultiple, +(2 / 19).toFixed(3), 'R must be net P&L over the sum of each leg\'s risk at the original stop');
});

test('every live side effect is gated behind _btSilent', () => {
  for (const fn of ['addLog', 'showToast', 'drawChart', 'executeAutoTrade',
                    'sendTelegramMessage', 'sendTelegramPhoto', 'renderStrategyAlerts',
                    'playStrategyAlert', 'playPhaseAlert', 'sendPhaseNotification',
                    'throttledNotification', 'updateStatsUI', 'persistSignalLog']) {
    const body = extractFunction(fn);
    const firstStatement = body.slice(body.indexOf('{') + 1).trim();
    assert.ok(firstStatement.startsWith('if (_btSilent) return;'),
      `${fn}() must short-circuit when the backtest engine is replaying`);
  }
});

test('the replay pipeline mirrors the live candle pipeline, with no duplicated strategy logic', () => {
  const step = extractFunction('_btStep');
  for (const call of ['processLatestCandle()', 'processLiveScalp()', 'processCustomStrategies()',
                      'monitorTradeOutcome(candle)', 'monitorScalpOutcomes(candle)',
                      'monitorCustomStrategyOutcomes(candle)',
                      'monitorSessionRangeTradeOutcome(candle)',
                      'monitorNyOpenRangeTradeOutcome(candle)']) {
    assert.ok(step.includes(call), `_btStep() must reuse the live ${call} call`);
  }
});

test('the replay pipeline resolves open trades before generating signals on the same candle', () => {
  /* Signals enter at the candle close, so grading them against that same
     candle's pre-entry high/low inflated normal-mode wins vs. the opposite-mode
     re-simulation, which starts at entry + 1. */
  const step = extractFunction('_btStep');
  const firstSignal = step.indexOf('processLatestCandle()');
  for (const call of ['monitorTradeOutcome(candle)', 'monitorScalpOutcomes(candle)',
                      'monitorCustomStrategyOutcomes(candle)',
                      'monitorSessionRangeTradeOutcome(candle)',
                      'monitorNyOpenRangeTradeOutcome(candle)']) {
    assert.ok(step.indexOf(call) < firstSignal, `${call} must run before processLatestCandle()`);
  }
  for (const call of ['processLiveScalp()', 'processCustomStrategies()']) {
    assert.ok(step.indexOf(call) > step.indexOf('monitorNyOpenRangeTradeOutcome(candle)'),
      `${call} must run after outcome monitoring`);
  }
});
