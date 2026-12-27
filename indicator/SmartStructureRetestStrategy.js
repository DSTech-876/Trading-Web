"use strict";

const SMART_STRUCTURE_MODULES = Object.freeze([
  "supply_demand_retest",
  "break_retest",
  "liquidity_sweep"
]);

const SMART_STRUCTURE_DEFAULTS = Object.freeze({
  structureTimeframeSec: 900,
  entryTimeframeSec: 300,
  swingBars: 2,
  atrPeriod: 14,
  minRR: 1.5,
  fallbackRR: 2,
  zoneBufferAtr: 0.2,
  stopBufferAtr: 0.2,
  minDisplacementAtr: 1,
  minBodyRangeRatio: 0.55,
  maxChaseAtr: 0.75,
  maxSetupCandles: 18,
  signalValidityCandles: 3,
  minAtrRatio: 0.35,
  maxAtrRatio: 3.5,
  useEmaFilter: false,
  emaPeriod: 21,
  useAdxFilter: false,
  minAdx: 18,
  enabledModules: {
    supply_demand_retest: true,
    break_retest: true,
    liquidity_sweep: true
  }
});

function cloneState(value) {
  return JSON.parse(JSON.stringify(value));
}

function validCandle(c) {
  return c && Number.isFinite(+c.open) && Number.isFinite(+c.high) &&
    Number.isFinite(+c.low) && Number.isFinite(+c.close) &&
    Number.isFinite(+c.epoch) && +c.high >= +c.low;
}

function trueRange(candle, previous) {
  if (!previous) return candle.high - candle.low;
  return Math.max(
    candle.high - candle.low,
    Math.abs(candle.high - previous.close),
    Math.abs(candle.low - previous.close)
  );
}

function atrAt(candles, idx, period) {
  const start = Math.max(0, idx - period + 1);
  const values = [];
  for (let i = start; i <= idx; i++) {
    values.push(trueRange(candles[i], i > 0 ? candles[i - 1] : null));
  }
  return values.length ? values.reduce((sum, n) => sum + n, 0) / values.length : 0;
}

function aggregateCandles(candles, baseSec, targetSec) {
  if (!Number.isInteger(baseSec) || !Number.isInteger(targetSec) ||
      baseSec <= 0 || targetSec < baseSec || targetSec % baseSec !== 0) return [];
  if (baseSec === targetSec) {
    return candles.map(c => ({
      ...c,
      epoch: +c.epoch,
      endEpoch: +c.epoch + targetSec,
      count: 1
    }));
  }

  const expected = targetSec / baseSec;
  const buckets = new Map();
  for (const raw of candles) {
    if (!validCandle(raw)) continue;
    const c = { open: +raw.open, high: +raw.high, low: +raw.low, close: +raw.close, epoch: +raw.epoch };
    const bucketEpoch = Math.floor(c.epoch / targetSec) * targetSec;
    let b = buckets.get(bucketEpoch);
    if (!b) {
      b = { open: c.open, high: c.high, low: c.low, close: c.close, epoch: bucketEpoch, endEpoch: bucketEpoch + targetSec, count: 0, lastEpoch: null };
      buckets.set(bucketEpoch, b);
    }
    if (b.lastEpoch !== null && c.epoch !== b.lastEpoch + baseSec) {
      b.invalid = true;
    }
    b.high = Math.max(b.high, c.high);
    b.low = Math.min(b.low, c.low);
    b.close = c.close;
    b.count++;
    b.lastEpoch = c.epoch;
  }
  return Array.from(buckets.values())
    .filter(b => b.count === expected && !b.invalid && b.lastEpoch + baseSec === b.endEpoch)
    .sort((a, b) => a.epoch - b.epoch)
    .map(({ lastEpoch, invalid, ...bar }) => bar);
}

function confirmedSwings(candles, rightBars) {
  const highs = [], lows = [];
  for (let i = rightBars; i < candles.length - rightBars; i++) {
    const c = candles[i];
    let high = true, low = true;
    for (let j = 1; j <= rightBars; j++) {
      if (candles[i - j].high >= c.high || candles[i + j].high >= c.high) high = false;
      if (candles[i - j].low <= c.low || candles[i + j].low <= c.low) low = false;
    }
    if (high) highs.push({ idx: i, price: c.high, epoch: c.epoch });
    if (low) lows.push({ idx: i, price: c.low, epoch: c.epoch });
  }
  return { highs, lows };
}

function ema(candles, period) {
  if (candles.length < period) return null;
  const alpha = 2 / (period + 1);
  let value = candles[0].close;
  for (let i = 1; i < candles.length; i++) value = candles[i].close * alpha + value * (1 - alpha);
  return value;
}

function adxAt(candles, period) {
  if (candles.length < period * 2) return null;
  const dx = [];
  for (let end = period; end < candles.length; end++) {
    const start = end - period + 1;
    let trSum = 0, plusSum = 0, minusSum = 0;
    for (let i = start; i <= end; i++) {
      const c = candles[i], p = candles[i - 1];
      const up = c.high - p.high, down = p.low - c.low;
      trSum += trueRange(c, p);
      plusSum += up > down && up > 0 ? up : 0;
      minusSum += down > up && down > 0 ? down : 0;
    }
    if (!(trSum > 0)) continue;
    const pdi = 100 * plusSum / trSum, mdi = 100 * minusSum / trSum;
    dx.push(pdi + mdi > 0 ? 100 * Math.abs(pdi - mdi) / (pdi + mdi) : 0);
  }
  return dx.length ? dx.slice(-period).reduce((sum, n) => sum + n, 0) / Math.min(period, dx.length) : null;
}

function directionName(dir) {
  return dir === "BULL" ? "BUY" : "SELL";
}

class SmartStructureRetestStrategy {
  constructor(config = {}) {
    this.config = { ...SMART_STRUCTURE_DEFAULTS, ...config };
    this.config.enabledModules = {
      ...SMART_STRUCTURE_DEFAULTS.enabledModules,
      ...(config.enabledModules || {})
    };
    this.state = this._emptyState();
  }

  _emptyState() {
    return {
      lastProcessedEpoch: null,
      lastStructureEpoch: null,
      structureBias: null,
      setups: {},
      seenSignalKeys: [],
      lifecycle: []
    };
  }

  configure(config = {}) {
    this.config = {
      ...this.config,
      ...config,
      enabledModules: { ...this.config.enabledModules, ...(config.enabledModules || {}) }
    };
  }

  reset() {
    this.state = this._emptyState();
  }

  snapshot() {
    return cloneState({ config: this.config, state: this.state });
  }

  restore(snapshot) {
    if (!snapshot || typeof snapshot !== "object") return this.reset();
    this.config = {
      ...SMART_STRUCTURE_DEFAULTS,
      ...(snapshot.config || {}),
      enabledModules: {
        ...SMART_STRUCTURE_DEFAULTS.enabledModules,
        ...((snapshot.config && snapshot.config.enabledModules) || {})
      }
    };
    this.state = { ...this._emptyState(), ...(snapshot.state || {}) };
    if (!this.state.setups || typeof this.state.setups !== "object") this.state.setups = {};
    if (!Array.isArray(this.state.seenSignalKeys)) this.state.seenSignalKeys = [];
    if (!Array.isArray(this.state.lifecycle)) this.state.lifecycle = [];
  }

  setLifecycle(signalId, status, reason = null) {
    const event = { signalId, status, reason, timestamp: Date.now() };
    this.state.lifecycle.push(event);
    if (this.state.lifecycle.length > 200) this.state.lifecycle.splice(0, this.state.lifecycle.length - 200);
    const setup = Object.values(this.state.setups).find(s => s && s.signalId === signalId);
    if (setup) setup.status = status;
    return event;
  }

  _event(setup, status, reason, epoch) {
    setup.status = status;
    setup.updatedEpoch = epoch;
    this.state.lifecycle.push({ setupId: setup.id, module: setup.module, status, reason, epoch });
    if (this.state.lifecycle.length > 200) this.state.lifecycle.splice(0, this.state.lifecycle.length - 200);
  }

  _newSetup(module, dir, level, zone, candle, atr, impulseAtr, structureEpoch, breakType = null) {
    const id = `${module}:${dir}:${structureEpoch}:${Number(level).toPrecision(10)}`;
    return {
      id, module, dir, level, zone, atr, impulseAtr, structureEpoch, breakType,
      detectedEpoch: candle.epoch, updatedEpoch: candle.epoch,
      age: 0, status: "DETECTED", touchEpoch: null, touchLevel: null,
      sweepExtreme: null
    };
  }

  _rejection(setup, candle) {
    const range = candle.high - candle.low;
    if (!(range > 0)) return false;
    const bodyRatio = Math.abs(candle.close - candle.open) / range;
    if (bodyRatio < this.config.minBodyRangeRatio * 0.6) return false;
    const closeLocation = setup.dir === "BULL"
      ? (candle.close - candle.low) / range
      : (candle.high - candle.close) / range;
    return (setup.dir === "BULL" ? candle.close > candle.open : candle.close < candle.open) &&
      closeLocation >= 0.6;
  }

  _signal(setup, candle, entryBars, structBars, swingData, symbol, atr, atrRatio) {
    const dir = setup.dir;
    const buffer = atr * Math.max(0, this.config.stopBufferAtr);
    const structuralStop = setup.zone
      ? (dir === "BULL" ? setup.zone.low : setup.zone.high)
      : (setup.sweepExtreme != null ? setup.sweepExtreme : setup.level);
    const sl = dir === "BULL" ? structuralStop - buffer : structuralStop + buffer;
    const entry = candle.close;
    const risk = Math.abs(entry - sl);
    if (!(risk > 0) || !Number.isFinite(risk)) return null;

    const opposing = dir === "BULL"
      ? swingData.highs.map(s => s.price).filter(p => p > entry).sort((a, b) => a - b)
      : swingData.lows.map(s => s.price).filter(p => p < entry).sort((a, b) => b - a);
    const structureTarget = opposing.length ? opposing[0] : null;
    const targetRR = structureTarget == null ? null : Math.abs(structureTarget - entry) / risk;
    if (targetRR != null && targetRR < this.config.minRR) return null;
    const rr = targetRR == null ? Math.max(this.config.fallbackRR, this.config.minRR) : targetRR;
    const tp = structureTarget == null
      ? entry + (dir === "BULL" ? 1 : -1) * risk * rr
      : structureTarget;
    const realizedRR = Math.abs(tp - entry) / risk;
    if (realizedRR < this.config.minRR) return null;

    const riskAtr = risk / atr;
    const chaseAtr = Math.abs(entry - (setup.touchLevel == null ? setup.level : setup.touchLevel)) / atr;
    if (chaseAtr > this.config.maxChaseAtr) return null;
    const range = candle.high - candle.low;
    const bodyRatio = range > 0 ? Math.abs(candle.close - candle.open) / range : 0;
    const closeLocation = range > 0
      ? (dir === "BULL" ? (candle.close - candle.low) / range : (candle.high - candle.close) / range)
      : 0;
    const entryEma = ema(entryBars, this.config.emaPeriod);
    const adx = adxAt(structBars, this.config.atrPeriod);
    if (this.config.useEmaFilter && entryEma != null &&
        (dir === "BULL" ? entry < entryEma : entry > entryEma)) return null;
    if (this.config.useAdxFilter && adx != null && adx < this.config.minAdx) return null;

    const impulseQuality = Math.min(1, Math.max(0, setup.impulseAtr / 2));
    const rrQuality = Math.min(1, realizedRR / Math.max(2, this.config.minRR));
    const atrQuality = Math.max(0, 1 - Math.abs(Math.log(Math.max(atrRatio, 1e-12))));
    const confidence = Math.round(100 * (impulseQuality + bodyRatio + closeLocation + rrQuality + atrQuality) / 5);
    const signalKey = `${symbol}|${dir}|${candle.epoch}`;
    if (this.state.seenSignalKeys.includes(signalKey)) return null;
    this.state.seenSignalKeys.push(signalKey);
    if (this.state.seenSignalKeys.length > 500) this.state.seenSignalKeys.splice(0, this.state.seenSignalKeys.length - 500);

    const strategy = "smart_structure_retest";
    const expirationEpoch = candle.epoch + this.config.entryTimeframeSec * this.config.signalValidityCandles;
    return {
      signalId: `ssr-${symbol}-${candle.epoch}-${dir.toLowerCase()}`,
      type: strategy,
      strategyType: strategy,
      strategyName: "smartStructureRetest",
      module: setup.module,
      setupId: setup.id,
      dir,
      direction: directionName(dir),
      entry,
      sl,
      tp,
      rr: realizedRR,
      riskReward: realizedRR,
      confidence,
      confluenceScore: confidence,
      symbol,
      epoch: candle.epoch,
      timestamp: new Date(candle.epoch * 1000).toISOString(),
      timeframeSec: this.config.entryTimeframeSec,
      structureTimeframeSec: this.config.structureTimeframeSec,
      expirationEpoch,
      expiresAt: new Date(expirationEpoch * 1000).toISOString(),
      validUntilMs: expirationEpoch * 1000,
      status: "CONFIRMED",
      result: "PENDING",
      atrAtSignal: atr,
      atrRisk: riskAtr,
      targetType: structureTarget == null ? "rr_projection" : "structure",
      structureLevel: setup.level,
      structureZone: setup.zone ? { ...setup.zone } : null,
      structureEvent: setup.breakType,
      factors: {
        impulseAtr: setup.impulseAtr,
        rejectionBodyRatio: bodyRatio,
        closeLocation,
        rewardRisk: realizedRR,
        atrQuality,
        atrRatio,
        adx,
        ema: entryEma
      }
    };
  }

  _expireAndInvalidate(setup, candle, atr) {
    if (!setup) return true;
    setup.age++;
    if (setup.age > this.config.maxSetupCandles) {
      this._event(setup, "EXPIRED", "setup timeout", candle.epoch);
      return true;
    }
    if (setup.zone) {
      const broken = setup.dir === "BULL"
        ? candle.close < setup.zone.low - atr * this.config.zoneBufferAtr
        : candle.close > setup.zone.high + atr * this.config.zoneBufferAtr;
      if (broken) {
        this._event(setup, "INVALIDATED", "zone closed through", candle.epoch);
        return true;
      }
    } else if (setup.module === "break_retest") {
      const broken = setup.dir === "BULL"
        ? candle.close < setup.level - atr * this.config.zoneBufferAtr
        : candle.close > setup.level + atr * this.config.zoneBufferAtr;
      if (broken) {
        this._event(setup, "INVALIDATED", "role reversal failed", candle.epoch);
        return true;
      }
    }
    return false;
  }

  process(candles, options = {}) {
    const config = { ...this.config, ...options };
    config.enabledModules = { ...this.config.enabledModules, ...(options.enabledModules || {}) };
    if (!Array.isArray(candles) || !candles.length) return [];
    const valid = candles.filter(validCandle).map(c => ({
      open: +c.open, high: +c.high, low: +c.low, close: +c.close, epoch: +c.epoch
    })).sort((a, b) => a.epoch - b.epoch);
    const entrySec = +config.entryTimeframeSec;
    const structureSec = +config.structureTimeframeSec;
    if (entrySec <= 0 || structureSec < entrySec || structureSec % entrySec !== 0) return [];
    const structureBars = aggregateCandles(valid, entrySec, structureSec);
    const symbol = String(options.symbol || "UNKNOWN");
    const newSignals = [];

    for (let i = 0; i < valid.length; i++) {
      const candle = valid[i];
      if (this.state.lastProcessedEpoch != null && candle.epoch <= this.state.lastProcessedEpoch) continue;
      const entryHistory = valid.slice(0, i + 1);
      const atr = atrAt(entryHistory, entryHistory.length - 1, config.atrPeriod);
      if (!(atr > 0)) {
        this.state.lastProcessedEpoch = candle.epoch;
        continue;
      }
      const recentRanges = entryHistory.slice(-Math.max(config.atrPeriod, 30));
      const atrBaseline = recentRanges.reduce((sum, c, n) =>
        sum + trueRange(c, n > 0 ? recentRanges[n - 1] : null), 0) / recentRanges.length;
      const atrRatio = atrBaseline > 0 ? atr / atrBaseline : 1;
      const currentEnd = candle.epoch + entrySec;
      const structHistory = structureBars.filter(b => b.endEpoch <= currentEnd);
      const completed = structHistory.length;
      const swings = confirmedSwings(structHistory, config.swingBars);
      const usableHighs = swings.highs.filter(s => s.idx < completed - 1);
      const usableLows = swings.lows.filter(s => s.idx < completed - 1);
      const latestHigh = usableHighs[usableHighs.length - 1];
      const latestLow = usableLows[usableLows.length - 1];
      const sbar = structHistory[completed - 1];
      const priorSbar = completed > 1 ? structHistory[completed - 2] : null;

      if (completed >= config.swingBars * 2 + 2 && sbar && sbar.epoch !== this.state.lastStructureEpoch) {
        this.state.lastStructureEpoch = sbar.epoch;
        const structureAtr = atrAt(structHistory, completed - 1, config.atrPeriod);
        const body = Math.abs(sbar.close - sbar.open);
        const range = sbar.high - sbar.low;
        const impulseAtr = structureAtr > 0 ? body / structureAtr : 0;
        const strong = range > 0 && body / range >= config.minBodyRangeRatio &&
          impulseAtr >= config.minDisplacementAtr;
        for (const dir of ["BULL", "BEAR"]) {
          const levelSwing = dir === "BULL" ? latestHigh : latestLow;
          const crossed = levelSwing && priorSbar &&
            (dir === "BULL"
              ? priorSbar.close <= levelSwing.price && sbar.close > levelSwing.price
              : priorSbar.close >= levelSwing.price && sbar.close < levelSwing.price);
          if (!crossed || !strong) continue;
          const breakType = this.state.structureBias && this.state.structureBias !== dir ? "CHoCH" : "BOS";
          this.state.structureBias = dir;
          const key = dir === "BULL" ? "supply_demand_retest" : "supply_demand_retest";
          if (config.enabledModules[key]) {
            let origin = null;
            for (let j = completed - 2; j >= Math.max(0, completed - 7); j--) {
              const candidate = structHistory[j];
              if ((dir === "BULL" && candidate.close < candidate.open) ||
                  (dir === "BEAR" && candidate.close > candidate.open)) {
                origin = candidate;
                break;
              }
            }
            if (origin) {
              const zone = { low: origin.low, high: origin.high };
              const setup = this._newSetup(key, dir, levelSwing.price, zone, candle, atr, impulseAtr, sbar.epoch, breakType);
              this.state.setups[key] = setup;
              this._event(setup, "DETECTED", `confirmed ${breakType}`, candle.epoch);
              this._event(setup, "WAITING_FOR_RETEST", "confirmed displacement BOS", candle.epoch);
            }
          }
          if (config.enabledModules.break_retest) {
            const setup = this._newSetup("break_retest", dir, levelSwing.price, null, candle, atr, impulseAtr, sbar.epoch, breakType);
            this.state.setups.break_retest = setup;
            this._event(setup, "DETECTED", `confirmed ${breakType}`, candle.epoch);
            this._event(setup, "WAITING_FOR_RETEST", "confirmed structural breakout", candle.epoch);
          }
        }
        for (const [key, setup] of Object.entries(this.state.setups)) {
          if (!setup || setup.status === "INVALIDATED" || setup.status === "EXPIRED") continue;
          const invalidationLevel = setup.zone
            ? (setup.dir === "BULL" ? setup.zone.low : setup.zone.high)
            : setup.level;
          if ((setup.dir === "BULL" && sbar.close < invalidationLevel - structureAtr * config.zoneBufferAtr) ||
              (setup.dir === "BEAR" && sbar.close > invalidationLevel + structureAtr * config.zoneBufferAtr)) {
            this._event(setup, "INVALIDATED", "market structure changed", candle.epoch);
            delete this.state.setups[key];
          }
        }
      }

      if (config.enabledModules.liquidity_sweep) {
        const sweepMin = atr * 0.05;
        let sweep = null;
        if (latestHigh && candle.high > latestHigh.price + sweepMin && candle.close < latestHigh.price) {
          sweep = { dir: "BEAR", level: latestHigh.price, extreme: candle.high };
        } else if (latestLow && candle.low < latestLow.price - sweepMin && candle.close > latestLow.price) {
          sweep = { dir: "BULL", level: latestLow.price, extreme: candle.low };
        }
        if (sweep) {
          const setup = this._newSetup("liquidity_sweep", sweep.dir, sweep.level, null, candle, atr, 1, candle.epoch);
          setup.sweepExtreme = sweep.extreme;
          setup.touchEpoch = candle.epoch;
          setup.touchLevel = sweep.dir === "BULL" ? candle.high : candle.low;
          this.state.setups.liquidity_sweep = setup;
          this._event(setup, "DETECTED", "liquidity swept beyond confirmed swing", candle.epoch);
          this._event(setup, "WAITING_FOR_RETEST", "sweep closed back inside structure", candle.epoch);
        }
      }

      const emitted = [];
      for (const [key, setup] of Object.entries(this.state.setups)) {
        if (!setup || !config.enabledModules[setup.module]) continue;
        if (candle.epoch <= setup.detectedEpoch) continue;
        if (setup.module === "liquidity_sweep" && setup.touchEpoch === candle.epoch) continue;
        if (this._expireAndInvalidate(setup, candle, atr)) {
          delete this.state.setups[key];
          continue;
        }
        if (setup.status === "WAITING_FOR_RETEST") {
          if (setup.module === "liquidity_sweep") {
            this._event(setup, "CONFIRMING", "waiting for reversal candle close", candle.epoch);
          } else {
            const tolerance = atr * config.zoneBufferAtr;
            const inZone = setup.zone
              ? candle.low <= setup.zone.high + tolerance && candle.high >= setup.zone.low - tolerance
              : candle.low <= setup.level + tolerance && candle.high >= setup.level - tolerance;
            if (inZone) {
              setup.touchEpoch = candle.epoch;
              setup.touchLevel = setup.level;
              this._event(setup, "CONFIRMING", "first retest touch", candle.epoch);
            }
            continue;
          }
        }
        if (setup.status !== "CONFIRMING" || setup.touchEpoch == null || candle.epoch <= setup.touchEpoch) continue;
        const confirmLevel = setup.zone
          ? (setup.dir === "BULL" ? setup.zone.high : setup.zone.low)
          : setup.level;
        const chase = setup.dir === "BULL" ? candle.close - confirmLevel : confirmLevel - candle.close;
        if (chase > atr * config.maxChaseAtr) {
          this._event(setup, "REJECTED", "confirmation too extended from retest", candle.epoch);
          delete this.state.setups[key];
          continue;
        }
        let confirmed = this._rejection(setup, candle);
        if (setup.module === "break_retest") {
          confirmed = confirmed && (setup.dir === "BULL" ? candle.close > setup.level : candle.close < setup.level);
        }
        if (setup.module === "liquidity_sweep") {
          const swept = entryHistory.find(c => c.epoch === setup.touchEpoch);
          confirmed = confirmed && swept && (setup.dir === "BULL" ? candle.close > swept.high : candle.close < swept.low);
        }
        if (!confirmed) continue;
        if (atrRatio < config.minAtrRatio || atrRatio > config.maxAtrRatio ||
            candle.high - candle.low > atr * 3.5) {
          this._event(setup, "REJECTED", "ATR regime outside configured bounds", candle.epoch);
          delete this.state.setups[key];
          continue;
        }
        const signal = this._signal(setup, candle, entryHistory, structHistory, { highs: usableHighs, lows: usableLows }, symbol, atr, atrRatio);
        if (!signal) {
          this._event(setup, "REJECTED", "risk/reward, filter, or stop-distance gate", candle.epoch);
          delete this.state.setups[key];
          continue;
        }
        const pendingSameDirection = newSignals.some(s => s.dir === signal.dir) ||
          (options.hasPendingSignal && options.hasPendingSignal(signal.dir));
        if (pendingSameDirection) {
          this._event(setup, "REJECTED", "duplicate direction already pending", candle.epoch);
          delete this.state.setups[key];
          continue;
        }
        this._event(setup, "CONFIRMED", "closed-candle rejection confirmed", candle.epoch);
        signal.lifecycleStatus = "CONFIRMED";
        emitted.push(signal);
        delete this.state.setups[key];
      }
      if (emitted.length) {
        emitted.sort((a, b) => b.confidence - a.confidence);
        newSignals.push(emitted[0]);
        for (const extra of emitted.slice(1)) {
          this.state.lifecycle.push({
            setupId: extra.setupId, module: extra.module, status: "REJECTED",
            reason: "another module produced a higher-confidence signal on the same candle",
            epoch: candle.epoch
          });
        }
      }
      this.state.lastProcessedEpoch = candle.epoch;
    }
    return newSignals;
  }
}

if (typeof module !== "undefined" && module.exports) {
  module.exports = { SmartStructureRetestStrategy, SMART_STRUCTURE_DEFAULTS, aggregateCandles, confirmedSwings, atrAt };
}
if (typeof window !== "undefined") {
  window.SmartStructureRetestStrategy = SmartStructureRetestStrategy;
  window.SMART_STRUCTURE_MODULES = SMART_STRUCTURE_MODULES;
}
