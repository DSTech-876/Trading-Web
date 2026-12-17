# Indicator Bot — Platform Audit & Improvements

This document records the end-to-end audit of the Indicator Bot trading
platform (web indicator → PHP MT5 bridge → `ITGuruMt5Bridge.mq5`), the root
causes found, the code changes made, the evidence gathered, and the limitations
that remain. **Nothing in this document is a claim of live profitability.**

---

## 1. Architecture (as found)

| Layer | Location | Notes |
|---|---|---|
| Market data | `deriv-ws.js` | Deriv WebSocket candles/ticks |
| Strategy engine + UI | `indicator/indicator.js` (~36k lines), `indicator/index.html`, `indicator/style.css` | Breakout-Retest, Live Scalp, Liquidity Sweep, Stop-Loss Hunt, Grid Scalper, custom strategies; multi-panel processing; backtest engine in the same file |
| Adaptive intelligence | `adaptive-engine.js`, `adaptive-intelligence.js`, `indicator/adaptive-schema.js` | Per-strategy/symbol performance stats |
| Outcome reporting | `indicator/TradeOutcomeService.js` | POSTs results to `api/trades/log_outcome.php`, Telegram |
| MT5 bridge API | `api/mt5/*.php` (file-locked JSON state) | `signal.php` → queue → `pull.php` → EA → `status.php`; `audit.php` ledger |
| Expert Advisor | `ITGuruMt5Bridge.mq5` | Polls queue, validates, `OrderSend`, reports status |
| Offline PWA | `indicator/service-worker.js` | Caches app shell |

Tests: `tests/*.js` (run with `node tests/<file>.js`) and `tests/*.php`
(`php tests/<file>.php`). There is no `package.json`; everything runs with the
system `node`/`php`.

---

## 2. Root causes found and fixed

### 2.1 Backtest engine (critical — accuracy)

| # | Root cause | Impact | Fix |
|---|---|---|---|
| B1 | **Optimistic same-candle SL/TP resolution.** When a candle's range covered both SL and TP the engine credited the TP. | Inflated win rate / profit factor for tight-target strategies; results could not be reproduced live. | Shared tie rule (`SL_TP_TIE_RULES`: `conservative` = stop first [default], `optimistic`) in `indicator.js`; every ambiguous trade is flagged `ambiguous: true` and counted (`ambiguousPct`). Rule is persisted in settings (`slTpTieRule`) and selectable in the backtest panel. |
| B2 | **No execution costs.** Backtests ignored spread, slippage and commission. | Marginal strategies looked profitable. | Per-market cost model (spread %, slippage %, commission/lot round-trip) applied to every simulated fill; defaults per Deriv market class, editable in the UI (`btSpreadPct`, `btSlippagePct`, `btCommission`, `btCostsEnabled`). Reports show `Costs` and expectancy **after** costs. |
| B3 | **Backtest side effects leaked into live state.** Replays wrote to `localStorage`, posted outcomes to `api/trades/log_outcome.php`/Telegram, mutated adaptive stats and left simulated signals in the live UI. | Polluted live statistics, phantom Telegram alerts, fake scalp cards on screen. | localStorage barrier during replay; `TradeOutcomeService._isReplay()` guard; strategy state snapshot/restore (`_btRestoreStrategyState`); `_btRefreshLiveUI()` re-renders banners/alerts after a run. |
| B4 | **No in-sample / out-of-sample separation.** Recommendations were based on the full window. | Overfit "recommended strategy" badges. | `oosSplitPct` holdout (default 30 %) — metrics computed for in-sample and out-of-sample segments; `oos.verdict` (`robust`/`degraded`/`insufficient`). `computeBacktestRecommendation()` now requires **positive expectancy after costs AND a robust OOS verdict**; otherwise it states explicitly why nothing is recommended. |
| B5 | **No way to feed known data.** The engine always pulled live history, so results were not reproducible. | Impossible to test or compare. | Candle injection / custom loader (`_btNormalizeCandles`) — used by the parity tests. |
| B7 | Multi-symbol (portfolio) rows had no out-of-sample verdict, so with a holdout enabled and ≥ 2 symbols no recommendation could ever pass. | Aggregate rows now get their own `oos` block computed over the merged trade list. |
| B6 | Recommendation banner hid sizing bias. | A positive $-expectancy with negative R-expectancy (fixed-lot sizing favouring wide-stop trades) looked like a good strategy. | Banner now shows costs, OOS result, and warns when expectancy per unit risk ≤ 0 or when > 25 % of trades are tie-rule-sensitive. |

### 2.2 One strategy engine — proved, not assumed

`tests/test_backtest_live_parity.js` loads the **real browser runtime**
headlessly (`tests/helpers/headless_indicator.js` executes every script from
`index.html` in order inside a `vm` sandbox with DOM/canvas shims), drives the
*live* candle-close pipeline with the same candles the backtest uses, and
asserts trade-for-trade equality (entry, SL, TP, exit epoch, result) for
Live Scalp, Liquidity Sweep, Stop-Loss Hunt and Breakout-Retest.

Doing this exposed three divergences that were fixed or mirrored:

1. Live trims `candles` to `MAX_CANDLE_HISTORY` (200) — Wilder ATR is
   path-dependent, so the backtest harness mirrors the trim.
2. Backtest applies `_btApplyRecommendedSettings(sym, gran)` and multi-panel
   context; the live harness mirrors it.
3. Signals are never graded on their entry candle in either path (outcome
   monitors run before signal generation in `_btStep`).

Additional realism assertions in the same file: no look-ahead (exit epoch ≥
entry epoch except the explicit end-of-data forced `EXPIRED`), deterministic
reproducibility (same inputs → identical report), costs strictly reduce net
profit, tie rule changes only ambiguous trades, and no `localStorage` /
network / Telegram writes during replay.

### 2.3 Live execution reliability (MT5)

| # | Root cause | Fix |
|---|---|---|
| M1 | Market orders were sent regardless of how far price had moved since the signal (only *time* staleness was checked). SL/TP are anchored to the signal entry, so a drifted fill silently changes R:R. | `InpMaxEntryDriftPct` (default 0.15 %) in `ITGuruMt5Bridge.mq5` → `ValidateEntryDrift()`; drifted signals are reported `EXPIRED` with the exact drift. |
| M2 | Partial fills (`TRADE_RETCODE_DONE_PARTIAL`) were reported identically to full fills; slippage was not recorded. | Fill callback now carries `filledVolume`, `requestedVolume`, `slippagePoints`, `partial`. |
| M3 | The server never learned the **actual trade outcome** — the ledger stopped at `FILLED`. | EA `OnTradeTransaction` → `ReportClosedOutcome()` waits until the position is fully closed, sums every OUT deal, and posts `closePrice`, `profit`, `swap`, `commission`, `closedAt`, `positionId`, `closeReason` (SL/TP/STOPOUT/EXPERT/MANUAL). `status.php` merges these into `order.outcome` and records `ORDER_CLOSED` once; the fill-time broker ticket is never overwritten. `audit.php` exposes `filled_price`, `closed`, `outcome`. Lifecycle-revert guard is preserved. |
| M4 | `status.php` update logic was inline and untestable. | Extracted to `mt5ApplyOrderStatusUpdate()` / `mt5ExtractOutcomeFields()` in `api/mt5/common.php` with `tests/test_mt5_status_outcome.php`. |
| M5 | Bridge state lived in `sys_get_temp_dir()`; a reboot or tmp cleaner wipes queued orders and the audit ledger. | `MT5_STATE_DIR` env override (`.env.example`). |

### 2.4 Front-end

| # | Root cause | Fix |
|---|---|---|
| F1 | Service worker was cache-first with a fixed cache name — users kept running **stale `indicator.js`** after deployments (confirmed in browser). | Network-first for HTML/JS/CSS/JSON with cache fallback, cache-first for static assets, never intercepts `/api/`, `.php`, `/mt5/`; cache `itguru-indicator-v2`; registration uses `updateViaCache:"none"`, calls `reg.update()`, and toasts on `controllerchange`. |
| F2 | `.layout-grid` used `1fr` columns with no `min-width:0` → left/right panels overflowed on mobile. | `minmax(0,1fr)` at ≤ 920 px; `min-width:0` on panels; boxes `max-width:100%`. |
| F3 | Backtest panel showed one summary line; no equity curve, no trade list, no costs/OOS controls, no export of trades. | New backtest dashboard: Realism & Robustness controls, progress bar, KPI cards (net profit, expectancy $ and R, PF, drawdown, win rate, trades, costs, ambiguous %, OOS), canvas equity curve with drawdown shading and OOS marker, filterable trade table (result/direction/ambiguous), clickable strategy rows, Trades CSV export. |

---

## 3. Files changed

| File | Change |
|---|---|
| `indicator/indicator.js` | Tie rule, cost model, OOS split, candle injection, storage barrier, state restore + `_btRefreshLiveUI`, recommendation gating, report columns, trades CSV, dashboard rendering/wiring |
| `indicator/TradeOutcomeService.js` | `_isReplay()` guards — no DB/Telegram writes during backtest |
| `indicator/index.html` | Backtest panel markup; SW registration |
| `indicator/style.css` | `.bt-*` dashboard styles; mobile grid fix |
| `indicator/service-worker.js` | Network-first caching policy, v2 cache |
| `ITGuruMt5Bridge.mq5` | `InpMaxEntryDriftPct`, `InpReportClosedOutcomes`, `ValidateEntryDrift()`, partial-fill/slippage reporting, `ReportClosedOutcome()`, `PostStatus(... extraJson)` |
| `api/mt5/common.php` | `MT5_STATE_DIR`, `ORDER_CLOSED` event, `mt5ExtractOutcomeFields()`, `mt5ApplyOrderStatusUpdate()` |
| `api/mt5/status.php` | Uses the shared helper; accepts outcome fields |
| `api/mt5/audit.php` | Exposes `filled_price`, `closed`, `outcome` |
| `.env.example` | `MT5_STATE_DIR` |
| `tests/helpers/headless_indicator.js` (new) | Headless loader for the real browser runtime |
| `tests/test_backtest_live_parity.js` (new) | 13 parity/realism tests |
| `tests/test_backtest_engine.js` | Harness updated for tie rule/costs/OOS columns |
| `tests/test_mt5_status_outcome.php` (new) | Status/outcome/ledger/state-dir tests |
| `tests/test_review_comment_fixes.js` | Broken harness stub repaired |

---

## 4. Verification performed

* `node --test tests/test_backtest_live_parity.js` — 13/13 pass (≈ 50 s).
* Every `tests/*.js` file run individually — all pass.
* `php tests/test_mt5_*.php` — all pass (`test_mt5_bridge_key_isolation.php`
  skips without a DB; `test_deriv_public_ws.php` needs network).
* Browser (Playwright, static server): backtest panel renders 12 columns,
  11 KPI cards, equity curve, trade table with working filters and row
  selection; stale scalp cards no longer remain after a run; service worker
  cache `itguru-indicator-v2` active; left panel fits a 390 px viewport.

**Baseline vs. after** — on the synthetic fixture used by the parity tests the
default (conservative tie rule + costs) report is *less* favourable than the
old optimistic/no-cost report. That is the intended direction: the old
figures were upward-biased. No claim is made about which strategy is
profitable; that must come from real Deriv history through the new OOS gate.

---

## 5. Known limitations (honest list)

1. **Synthetic / historical results are not profitability evidence.** The
   recommendation engine only approves a strategy with positive expectancy
   after costs *and* a robust out-of-sample segment; still, OOS on one window
   is not walk-forward over many regimes. Run on long real history per symbol.
2. **Cost defaults are approximations** of Deriv synthetic spreads. Replace
   them with your broker's quoted spread/commission in the Realism panel.
3. **Ambiguous candles.** Where OHLC cannot order SL vs TP the trade is flagged
   and resolved by the tie rule; tick data is not fetched automatically. Treat
   a high `Ambiguous %` as a signal to drop to a lower timeframe.
4. **Intrabar live mode** (`candleCloseOnlyEnabled = false`) is not simulated;
   parity is proven for the candle-close pipeline only.
5. **Catch-up replay** (`processAllCandles()`) still computes indicators on the
   full array — a look-ahead that affects only the reconnect catch-up path, not
   backtests or steady-state live processing.
6. **MT5 fill validation offline.** The EA changes (drift guard, partial fill,
   closed-outcome reporting) are compiled against the MQL5 API by inspection
   only — this environment has no MetaTrader. Compile in MetaEditor and run on
   a demo account before live use. The PHP side is unit-tested.
7. `.scalp-card` rows still overflow horizontally on very narrow phones
   (pre-existing, cosmetic).
8. Indicator V2 (`indicatorv2/`) is a separate deployment and did **not**
   receive these engine changes.

---

## 6. Operating guidance

* Backtest with **Risk %** sizing when comparing strategies — fixed lots make
  wide-stop trades dominate the $-expectancy (the banner warns about this).
* Keep the tie rule on **Conservative** for go/no-go decisions.
* Watch `audit.php` → `outcome` to compare backtest assumptions (fill ≈ entry,
  SL/TP hit) against actual broker fills, slippage and close reasons.
* Set `MT5_STATE_DIR` to persistent storage in production.
