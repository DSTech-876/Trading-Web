# Smart Structure Retest

The indicator's **Smart Structure Retest** strategy is disabled by default. When enabled, its supply/demand retest, break-and-retest, and liquidity-sweep modules can each be switched independently. It reads the active Deriv chart's completed candles, aggregates them into completed 15-minute structure bars, and uses the selected chart timeframe for entry confirmation (5 minutes is the recommended entry chart).

## Signal rules

- Swings are only available after the configured right-side bars have closed. A structural break must close beyond the latest confirmed swing and meet the ATR-normalized displacement and candle-body filters.
- Supply/demand zones use the last opposing structure candle preceding displacement. Break-and-retest setups require a retest of the broken swing level. Both require a later closed rejection candle; the break candle itself cannot also confirm its retest.
- Liquidity sweeps must pierce a confirmed swing and close back inside. A later completed candle must confirm the reversal beyond the sweep candle.
- Setup age, ATR regime, entry extension, EMA/ADX filters, structural invalidation, minimum reward/risk, and signal expiry are checked before a signal can reach execution.
- Confidence is the rounded average of normalized displacement, rejection body ratio, rejection close location, achievable reward/risk, and ATR-regime quality. It is descriptive, not a calibrated probability.

The controls are in the **Strategies** panel. Fresh installs default to a 2:1 minimum R:R with EMA and ADX filters enabled; these filters can be changed independently. Minimum R:R is constrained to at least 1.5; stop buffers and setup expiry are configurable. The selected chart timeframe determines entry granularity, while the structural timeframe is fixed at 15 minutes. Crash/Boom and Jump symbols receive additional ATR stop padding. Final sizing, exposure, spread/slippage realism checks, and broker dispatch remain subject to the existing execution and MT5 bridge gates.

Signal/setup lifecycle state is stored per symbol and entry timeframe. Backtest win rate counts profitable versus losing net P&L after costs, including time-expired trades; the separate expired count still indicates their exit reason. Backtests use the same per-candle engine and the existing cost model; use chronological out-of-sample splits and actual OHLC history before assessing performance. The repository currently contains a prior backtest report but not the underlying OHLC series needed to measure this new strategy.
