<?php
/**
 * api/mt5/common.php
 * ──────────────────
 * Shared helpers for MT5 bridge endpoints.
 */

declare(strict_types=1);
require_once __DIR__ . '/../config.php';

const MT5_ALLOWED_ORDER_TYPES = [
    'BUY_MARKET', 'SELL_MARKET',
    'BUY_LIMIT', 'SELL_LIMIT',
    'BUY_STOP', 'SELL_STOP',
];

const MT5_ALLOWED_STATUS = [
    'QUEUED', 'DISPATCHED', 'RECEIVED', 'FILLED', 'MODIFIED', 'REJECTED', 'CANCELLED', 'EXPIRED',
];

const MT5_FINAL_STATUS = ['FILLED', 'REJECTED', 'CANCELLED', 'EXPIRED'];

// Statuses that mean an order either already reached the broker or is still
// live in the queue — i.e. a second, independently-submitted signal that
// matches one of these must be treated as a duplicate, not a fresh trade.
// REJECTED/CANCELLED/EXPIRED are deliberately excluded: those orders never
// had (or lost) any account impact, so a later matching signal is a
// legitimate resubmission, not a duplicate.
const MT5_DUPLICATE_BLOCKING_STATUS = ['QUEUED', 'DISPATCHED', 'RECEIVED', 'FILLED', 'MODIFIED'];

// Window (seconds) in which a second signal for the same user/symbol/side/
// source/strategy/entry/SL/TP is considered the *same* trading decision
// rather than a new one. This exists because a user can have the indicator's
// auto-trade engine running in more than one browser tab/session at once
// (same login, two windows, a refreshed tab left open in the background,
// etc.) — each session evaluates the same candle independently and mints its
// own signalId/idempotencyKey, so the exact-match idempotency key check in
// signal.php cannot catch it. This fingerprint-based guard catches it
// instead, regardless of which session/tab/terminal it came from.
const MT5_DUPLICATE_SIGNAL_WINDOW_SECS = 300;

function mt5StoragePath(): string
{
    // MT5_STATE_DIR lets deployments keep the bridge queue on persistent
    // storage (sys_get_temp_dir() may be wiped on reboot / by tmp cleaners,
    // which silently drops every queued order and the audit ledger).
    $dir = trim((string) (getenv('MT5_STATE_DIR') ?: ''));
    if ($dir === '' || !is_dir($dir) || !is_writable($dir)) {
        $dir = sys_get_temp_dir();
    }
    return rtrim($dir, DIRECTORY_SEPARATOR)
        . DIRECTORY_SEPARATOR
        . 'itguru_mt5_bridge_' . sha1(__DIR__) . '.json';
}

/**
 * @template T
 * @param callable(array<string,mixed>):T $callback
 * @return T
 */
function mt5WithStateLock(callable $callback): mixed
{
    $path = mt5StoragePath();
    $fh = fopen($path, 'c+');
    if ($fh === false) {
        throw new RuntimeException('Cannot open MT5 bridge storage file');
    }

    if (!flock($fh, LOCK_EX)) {
        fclose($fh);
        throw new RuntimeException('Cannot lock MT5 bridge storage file');
    }

    $raw = stream_get_contents($fh);
    $state = mt5DecodeState(is_string($raw) ? $raw : '', $path);

    if (!empty($state['__corrupt'])) {
        // The corrupt payload has already been archived to "$path.corrupt" and
        // logged as STATE_CORRUPT by mt5DecodeState(). Previously this threw,
        // which turned one corrupt write (partial write, disk-full truncation)
        // into a PERMANENT outage: every pull.php/status.php/signal.php call
        // 500'd forever — the EA could never connect again — until an operator
        // manually deleted the state file. Self-heal instead: start from a
        // fresh state (forensics are preserved in the .corrupt copy), record
        // the reset in the event ledger, and let this request proceed so the
        // bridge comes back on its own.
        unset($state['__corrupt']);
        mt5RecordEvent($state, 'STATE_RESET', [
            'reason' => 'Corrupt state payload archived and reinitialized',
            'archivedCopy' => $path . '.corrupt',
        ]);
        mt5LogDiagnostic('state', [
            'event' => 'STATE_RESET',
            'path' => $path,
            'archivedCopy' => $path . '.corrupt',
        ]);
    }

    $result = $callback($state);

    $state['updatedAt'] = time();
    $encoded = json_encode($state, JSON_UNESCAPED_SLASHES);
    if ($encoded === false) {
        flock($fh, LOCK_UN);
        fclose($fh);
        throw new RuntimeException('Cannot encode MT5 bridge state');
    }

    ftruncate($fh, 0);
    rewind($fh);
    fwrite($fh, $encoded);
    fflush($fh);
    flock($fh, LOCK_UN);
    fclose($fh);
    return $result;
}

/**
 * Decodes the persisted bridge state.
 *
 * A non-empty payload that does not decode into an array means the queue file
 * is corrupt (partial write, disk-full truncation, concurrent clobber). The
 * previous behaviour (`json_decode(...) ?: []`) silently replaced it with an
 * empty queue, so every QUEUED order vanished without a single log line and
 * pull.php reported `count: 0` forever with no trace of why. Now the corrupt
 * payload is preserved next to the state file and the event is logged as
 * STATE_CORRUPT so the loss is attributable.
 *
 * @return array<string,mixed>
 */
function mt5DecodeState(string $raw, string $path): array
{
    $state = [];
    if ($raw !== '') {
        $decoded = json_decode($raw, true);
        if (is_array($decoded)) {
            $state = $decoded;
        } else {
            $preserved = @copy($path, $path . '.corrupt');
            mt5LogDiagnostic('state', [
                'event' => 'STATE_CORRUPT',
                'path' => $path,
                'bytes' => strlen($raw),
                'jsonError' => json_last_error_msg(),
                'preservedCopy' => $preserved ? ($path . '.corrupt') : null,
                'preservationSucceeded' => $preserved,
            ]);
            $state['__corrupt'] = true;
        }
    }
    if (!isset($state['orders']) || !is_array($state['orders'])) $state['orders'] = [];
    if (!isset($state['idempotency']) || !is_array($state['idempotency'])) $state['idempotency'] = [];
    if (!isset($state['signals']) || !is_array($state['signals'])) $state['signals'] = [];
    if (!isset($state['events']) || !is_array($state['events'])) $state['events'] = [];
    return $state;
}

/**
 * @return array<string,mixed>
 */
function mt5ReadState(): array
{
    $path = mt5StoragePath();
    if (!is_file($path)) {
        return ['orders' => [], 'idempotency' => [], 'signals' => [], 'events' => []];
    }
    $raw = @file_get_contents($path);
    return mt5DecodeState(is_string($raw) ? $raw : '', $path);
}

/**
 * Reads the bridge state under a shared lock and returns a watermark
 * timestamp captured while that lock is still held, so the returned snapshot
 * and watermark are ordered with any concurrent writer.
 *
 * `mt5WithStateLock()` writers hold an exclusive lock while they mutate
 * `updatedAt`-stamped orders and flush the file. If a reader captures its own
 * "now" before acquiring any lock (or reads the file without one at all), a
 * writer can land in between the timestamp capture and the actual read —
 * or even in the same second — making the returned watermark newer than the
 * snapshot it is paired with. A later poll that filters on `since > that
 * watermark` would then permanently skip the transition it raced with.
 * Acquiring a shared lock first forces us to wait out any in-flight writer,
 * and capturing the timestamp while still holding that lock guarantees no
 * writer can sneak a state change in before we report our watermark.
 *
 * @return array{0: array<string,mixed>, 1: int} [$state, $watermark]
 */
function mt5ReadStateLockedWithWatermark(): array
{
    $path = mt5StoragePath();
    $fh = fopen($path, 'c+');
    if ($fh === false) {
        throw new RuntimeException('Cannot open MT5 bridge storage file');
    }
    if (!flock($fh, LOCK_SH)) {
        fclose($fh);
        throw new RuntimeException('Cannot lock MT5 bridge storage file');
    }

    $raw = stream_get_contents($fh);
    // Captured while the shared lock is held: no exclusive-lock writer can
    // be mutating `updatedAt` concurrently, so this timestamp and the raw
    // snapshot above are consistently ordered.
    $watermark = max(0, time() - 1);

    flock($fh, LOCK_UN);
    fclose($fh);

    $state = mt5DecodeState(is_string($raw) ? $raw : '', $path);
    return [$state, $watermark];
}

/**
 * Builds a census of the queue so an *empty* pull.php response is explainable
 * without shell access to the server: how many orders exist at all, how they
 * break down by status, which terminals they are pinned to, and — for every
 * order that was not dispatched — the exact reason it was skipped.
 *
 * @param array<string,mixed> $orders           $state['orders']
 * @param list<string>        $dispatchedIds    order ids actually returned
 * @param bool                $halted           true when dispatch is suppressed
 * @return array<string,mixed>
 */
function mt5QueueCensus(array $orders, array $dispatchedIds, string $terminal, int $now, int $retryAfterSecs, bool $halted = false): array
{
    $dispatched = array_flip($dispatchedIds);
    $byStatus = [];
    $byTerminal = [];
    $skipped = [];

    foreach ($orders as $orderId => $order) {
        if (!is_array($order)) continue;
        $status = (string) ($order['status'] ?? 'UNKNOWN');
        $byStatus[$status] = ($byStatus[$status] ?? 0) + 1;

        $orderTerminal = trim((string) ($order['terminal'] ?? ''));
        $terminalKey = $orderTerminal === '' ? '(unassigned)' : $orderTerminal;
        $byTerminal[$terminalKey] = ($byTerminal[$terminalKey] ?? 0) + 1;

        if (isset($dispatched[(string) $orderId])) continue;

        if (in_array($status, MT5_FINAL_STATUS, true)) {
            $reason = 'final status ' . $status;
        } elseif ($halted) {
            $reason = 'dispatch halted (MT5_TRADING_HALTED)';
        } elseif ($terminal !== '' && $orderTerminal !== '' && $orderTerminal !== $terminal) {
            $reason = sprintf('terminal mismatch (order="%s", request="%s")', $orderTerminal, $terminal);
        } elseif ($status === 'QUEUED') {
            $reason = 'limit reached before this order was reached';
        } elseif ($status === 'DISPATCHED') {
            $age = $now - (int) ($order['lastDispatchedAt'] ?? 0);
            $reason = $age >= $retryAfterSecs
                ? 'limit reached before this order was reached'
                : sprintf('awaiting retry window (%ds of %ds elapsed)', $age, $retryAfterSecs);
        } else {
            $reason = 'in-flight at EA (status ' . $status . ')';
        }

        $skipped[] = [
            'orderId' => (string) $orderId,
            'symbol' => $order['symbol'] ?? null,
            'status' => $status,
            'terminal' => $orderTerminal !== '' ? $orderTerminal : null,
            'reason' => $reason,
        ];
    }

    return [
        'totalOrders' => count($orders),
        'byStatus' => $byStatus,
        'byTerminal' => $byTerminal,
        'notDispatched' => $skipped,
    ];
}

/**
 * Collapses a `notDispatched` list into a bounded summary for logging: a
 * capped sample of individual orders plus counts grouped by skip reason, so
 * a queue with thousands of retained orders still produces a log line of
 * roughly constant size instead of one entry per order.
 *
 * @param list<array<string,mixed>> $skipped
 * @return array{sample: list<array<string,mixed>>, total: int, truncated: bool, byReason: array<string,int>}
 */
function mt5SummarizeNotDispatched(array $skipped, int $maxSample = 20): array
{
    $byReason = [];
    foreach ($skipped as $row) {
        $reason = (string) ($row['reason'] ?? 'unknown');
        $byReason[$reason] = ($byReason[$reason] ?? 0) + 1;
    }
    return [
        'sample' => array_slice($skipped, 0, $maxSample),
        'total' => count($skipped),
        'truncated' => count($skipped) > $maxSample,
        'byReason' => $byReason,
    ];
}

/**
 * Gates pull.php's detailed diagnostic log so a steady-state queue does not
 * produce a log line on every poll. The EA's default 2s poll interval would
 * otherwise emit roughly 43,200 entries per terminal per day even when
 * nothing changed between polls, with no pruning path for the resulting log
 * file. A per-terminal signature (built from the event type, status/terminal
 * breakdown, and skip-reason counts) is persisted between requests; a
 * detailed log is only emitted when that signature changes or when
 * `$heartbeatSecs` has elapsed since the last log, so operators still get a
 * periodic "still alive" entry even in a fully idle steady state.
 */
function mt5ShouldLogPullEvent(string $terminal, string $signature, int $now, int $heartbeatSecs = 300): bool
{
    $path = rtrim(sys_get_temp_dir(), DIRECTORY_SEPARATOR)
        . DIRECTORY_SEPARATOR
        . 'itguru_mt5_pull_log_state_' . sha1(__DIR__) . '.json';
    $fh = fopen($path, 'c+');
    if ($fh === false) {
        return true;
    }
    if (!flock($fh, LOCK_EX)) {
        fclose($fh);
        return true;
    }

    $raw = stream_get_contents($fh);
    $all = is_string($raw) && $raw !== '' ? json_decode($raw, true) : null;
    if (!is_array($all)) $all = [];

    $key = $terminal !== '' ? $terminal : '(unassigned)';
    $prev = $all[$key] ?? null;
    $changed = !is_array($prev) || (($prev['signature'] ?? null) !== $signature);
    $stale = !is_array($prev) || ($now - (int) ($prev['loggedAt'] ?? 0)) >= $heartbeatSecs;
    $shouldLog = $changed || $stale;

    if ($shouldLog) {
        $all[$key] = ['signature' => $signature, 'loggedAt' => $now];
        $encoded = json_encode($all, JSON_UNESCAPED_SLASHES);
        if ($encoded !== false) {
            ftruncate($fh, 0);
            rewind($fh);
            fwrite($fh, $encoded);
            fflush($fh);
        }
    }

    flock($fh, LOCK_UN);
    fclose($fh);
    return $shouldLog;
}

/**
 * Structured diagnostic logger for the MT5 bridge pipeline. Writes to PHP's
 * error_log AND to a dedicated file under sys_get_temp_dir() (so logs are
 * available even when error_log is redirected/disabled), tagged with the
 * endpoint, so HTTP 400s, status-sync failures, and symbol-resolution issues
 * can be traced end-to-end: raw request body, response body/code, endpoint
 * URL, signal id, and mapped symbol.
 *
 * @param array<string,mixed> $context
 */
function mt5LogDiagnostic(string $endpoint, array $context): void
{
    $line = sprintf(
        '[%s] endpoint=%s %s',
        gmdate('Y-m-d\TH:i:s\Z'),
        $endpoint,
        json_encode($context, JSON_UNESCAPED_SLASHES | JSON_PARTIAL_OUTPUT_ON_ERROR)
    );
    error_log('[MT5_BRIDGE] ' . $line);

    $path = rtrim(sys_get_temp_dir(), DIRECTORY_SEPARATOR)
        . DIRECTORY_SEPARATOR
        . 'itguru_mt5_bridge_diagnostics_' . sha1(__DIR__) . '.log';
    $lockPath = $path . '.lock';
    // Serialize the size check, rotation, and append with a dedicated lock
    // file (distinct from the log being rotated) so two concurrent requests
    // cannot both observe an oversized file and race to rotate it, which
    // would otherwise let the second rotation discard the first's archive.
    $lockFh = fopen($lockPath, 'c');
    if ($lockFh !== false && flock($lockFh, LOCK_EX)) {
        // Cap the file so a long-running bridge cannot fill the temp filesystem.
        clearstatcache(true, $path);
        if (is_file($path) && (int) @filesize($path) > 1048576) {
            @rename($path, $path . '.1');
        }
        @file_put_contents($path, $line . "\n", FILE_APPEND);
        flock($lockFh, LOCK_UN);
        fclose($lockFh);
    } else {
        // Fall back to best-effort unsynchronized append if the lock file
        // cannot be opened or advisory locking is unavailable.
        if ($lockFh !== false) {
            fclose($lockFh);
        }
        clearstatcache(true, $path);
        if (is_file($path) && (int) @filesize($path) > 1048576) {
            @rename($path, $path . '.1');
        }
        @file_put_contents($path, $line . "\n", FILE_APPEND | LOCK_EX);
    }
}

/**
 * Optional admin-configured symbol map (MT5_SYMBOL_MAP env var, JSON object)
 * translating internal/TradingView instrument codes (e.g. "stpRNG5") to the
 * broker's actual MarketWatch symbol name (e.g. "Step Index 500"). Surfaced
 * to the EA as `brokerSymbolHint` via pull.php so ITGuruMt5Bridge.mq5's
 * ResolveBrokerSymbol() can try it before falling back to its own alias
 * map/fuzzy MarketWatch scan. Example:
 *   MT5_SYMBOL_MAP={"stpRNG5":"Step Index 500","EURUSD":"EURUSD.m"}
 *
 * @return array<string,string>
 */
function mt5SymbolMap(): array
{
    static $map = null;
    if ($map !== null) return $map;

    $raw = env('MT5_SYMBOL_MAP', '');
    $decoded = $raw !== '' ? json_decode($raw, true) : null;
    $map = [];
    if (is_array($decoded)) {
        foreach ($decoded as $k => $v) {
            if (is_string($k) && is_string($v) && $v !== '') {
                $map[$k] = $v;
            }
        }
    } elseif ($raw !== '') {
        error_log('[MT5_BRIDGE] MT5_SYMBOL_MAP env var is not valid JSON: ' . json_last_error_msg());
    }
    return $map;
}

/** Case-insensitive lookup into mt5SymbolMap(); returns null if unmapped. */
function mt5ResolveBrokerSymbolHint(string $symbol): ?string
{
    foreach (mt5SymbolMap() as $code => $brokerSymbol) {
        if (strcasecmp($code, $symbol) === 0) return $brokerSymbol;
    }
    return null;
}

function mt5AuthUserId(): int
{
    return authenticateUserFromToken();
}

/**
 * Global kill-switch so an operator can halt all new MT5 dispatch instantly
 * (e.g. during an incident) without redeploying the EA. Checked by pull.php
 * and surfaced to the EA so it can stop sending new trades while still
 * reporting status for in-flight orders.
 */
function mt5IsHalted(): bool
{
    $raw = strtolower(trim(env('MT5_TRADING_HALTED', 'false')));
    return in_array($raw, ['1', 'true', 'yes', 'on'], true);
}

function mt5HaltReason(): string
{
    $reason = trim(env('MT5_TRADING_HALT_REASON', ''));
    return $reason !== '' ? $reason : 'Trading halted by operator (MT5_TRADING_HALTED)';
}

/**
 * Admin-editable daily loss limit %, stored in risk_settings (single row,
 * id=1). Surfaced to the EA via pull.php so ITGuruMt5Bridge.mq5 can honor
 * admin changes without recompiling, and to the web client via
 * risk_config.php instead of a hardcoded constant. Falls back to 5.0 on any
 * DB error so a misconfigured/unreachable DB never breaks signal dispatch.
 */
function mt5GetDailyLossLimitPct(): float
{
    static $cached = null;
    if ($cached !== null) return $cached;

    try {
        $pdo = getDB();
        $stmt = $pdo->query('SELECT daily_loss_limit_pct FROM risk_settings WHERE id = 1');
        $row = $stmt ? $stmt->fetch(PDO::FETCH_ASSOC) : false;
        if (is_array($row) && isset($row['daily_loss_limit_pct'])) {
            $pct = (float) $row['daily_loss_limit_pct'];
            if ($pct > 0) {
                $cached = $pct;
                return $cached;
            }
        }
    } catch (\Throwable $e) {
        error_log('mt5GetDailyLossLimitPct DB error: ' . $e->getMessage());
    }

    $cached = 5.0;
    return $cached;
}

/**
 * @param array<string,mixed> $body
 */
function mt5RequireBridgeKey(array $body = []): void
{
    $expected = env('MT5_BRIDGE_KEY');
    if ($expected === '') {
        jsonResponse(['error' => 'MT5 bridge is not configured'], 503);
    }

    $incoming = mt5IncomingBridgeKey($body);
    if ($incoming === '' || !hash_equals($expected, $incoming)) {
        jsonResponse(['error' => 'Unauthorized bridge key'], 403);
    }
}

/**
 * Reads the bridge key the caller supplied, trying the header first (what
 * ITGuruMt5Bridge.mq5 sends) and falling back to a query/body param so curl
 * one-liners and the audit.php admin tool still work without a header.
 *
 * @param array<string,mixed> $body
 */
function mt5IncomingBridgeKey(array $body = []): string
{
    $incoming = (string) ($_SERVER['HTTP_X_MT5_BRIDGE_KEY'] ?? '');
    if ($incoming === '') {
        $incoming = (string) ($_GET['bridge_key'] ?? $body['bridge_key'] ?? '');
    }
    return $incoming;
}

/**
 * Resolves the caller's bridge key to the specific user who owns it.
 *
 * This is deliberately separate from mt5RequireBridgeKey()/MT5_BRIDGE_KEY:
 * that single, server-wide shared secret is kept as an admin/operator-only
 * credential for api/mt5/audit.php (cross-user diagnostics). pull.php and
 * status.php — the endpoints the EA actually uses to receive and acknowledge
 * trade orders — use this per-user key instead, because a single shared
 * secret gives every EA that knows it access to every user's queued orders.
 * Concretely: if two users both run auto-trade with ITGuruMt5Bridge pointed
 * at the same server, whichever EA polls pull.php first would receive
 * *either* user's order under the old shared-key model — i.e. one user's
 * signal could fire a real trade on another user's MT5 account. Requiring
 * each EA to authenticate with its own user's unique key (issued by
 * api/mt5/bridge_key.php) and filtering every order lookup/update to that
 * resolved user id closes that gap regardless of terminal id configuration.
 *
 * @param array<string,mixed> $body
 */
function mt5ResolveBridgeUserId(array $body = []): int
{
    $incoming = trim(mt5IncomingBridgeKey($body));
    if ($incoming === '' || strlen($incoming) !== 64 || !ctype_xdigit($incoming)) {
        jsonResponse(['error' => 'Unauthorized bridge key'], 403);
    }

    $userId = mt5LookupUserIdByBridgeKey($incoming);
    if ($userId === null) {
        jsonResponse(['error' => 'Unauthorized bridge key'], 403);
    }

    return $userId;
}

/** Timing-safe-by-construction: looks up the (unique, high-entropy, random)
 *  key via an indexed exact match — equivalent in practice to hash_equals()
 *  since there is nothing short/guessable being compared character-by-character. */
function mt5LookupUserIdByBridgeKey(string $key): ?int
{
    try {
        $pdo = getDB();
        $stmt = $pdo->prepare(
            "SELECT id FROM users WHERE mt5_bridge_key = ? AND status = 'active' LIMIT 1"
        );
        $stmt->execute([$key]);
        $row = $stmt->fetch(PDO::FETCH_ASSOC);
        return is_array($row) && isset($row['id']) ? (int) $row['id'] : null;
    } catch (\Throwable $e) {
        error_log('mt5LookupUserIdByBridgeKey DB error: ' . $e->getMessage());
        return null;
    }
}

/** 64 lowercase hex characters — same shape as the per-user Telegram link
 *  token (see api/telegram/link_token.php) and the admin MT5_BRIDGE_KEY. */
function mt5GenerateBridgeKey(): string
{
    return bin2hex(random_bytes(32));
}

/**
 * Fetches the calling user's existing MT5 bridge key, minting and persisting
 * a new one on first use. A unique-constraint collision on mt5_bridge_key is
 * astronomically unlikely (2^256 keyspace) but is retried a few times rather
 * than trusted blindly.
 */
function mt5GetOrCreateBridgeKey(int $userId): string
{
    $pdo = getDB();
    $stmt = $pdo->prepare('SELECT mt5_bridge_key FROM users WHERE id = ? LIMIT 1');
    $stmt->execute([$userId]);
    $existing = $stmt->fetchColumn();
    if (is_string($existing) && $existing !== '') {
        return $existing;
    }

    for ($attempt = 0; $attempt < 5; $attempt++) {
        $key = mt5GenerateBridgeKey();
        try {
            $pdo->prepare('UPDATE users SET mt5_bridge_key = ? WHERE id = ?')->execute([$key, $userId]);
            return $key;
        } catch (\Throwable $e) {
            // Unique constraint collision (practically impossible) — retry
            // with a freshly generated key rather than surfacing a 500.
            continue;
        }
    }

    throw new RuntimeException('Could not generate a unique MT5 bridge key');
}

/**
 * Replaces the calling user's MT5 bridge key with a freshly generated one,
 * immediately revoking the old key (any EA still configured with it starts
 * getting 403s on its next poll until reconfigured).
 */
function mt5RegenerateBridgeKey(int $userId): string
{
    $pdo = getDB();
    for ($attempt = 0; $attempt < 5; $attempt++) {
        $key = mt5GenerateBridgeKey();
        try {
            $pdo->prepare('UPDATE users SET mt5_bridge_key = ? WHERE id = ?')->execute([$key, $userId]);
            return $key;
        } catch (\Throwable $e) {
            continue;
        }
    }

    throw new RuntimeException('Could not generate a unique MT5 bridge key');
}

function mt5InferDigits(string $symbol, float $price): int
{
    $s = strtoupper($symbol);
    if (str_contains($s, 'JPY')) return 3;
    if (str_contains($s, 'XAU') || str_contains($s, 'XAG')) return 2;
    if (str_starts_with($s, 'FRX') || preg_match('/^[A-Z]{6}$/', $s) === 1) return 5;

    $txt = rtrim(rtrim(sprintf('%.8F', $price), '0'), '.');
    $parts = explode('.', $txt);
    $decimals = isset($parts[1]) ? strlen($parts[1]) : 2;
    return max(2, min(8, $decimals));
}

/**
 * Resolves the final order type dispatched to MT5, normalizing against the
 * resolved trade `$side` (which is itself derived from `dir`/`direction` and
 * is treated as the source of truth for trade direction).
 *
 * Contract:
 *  - A client-supplied `$requested` order type is only honored when it is one
 *    of MT5_ALLOWED_ORDER_TYPES AND its BUY_/SELL_ prefix matches `$side`.
 *    Without this check, a mismatched payload (e.g. side=BUY with a
 *    stale/incorrect orderType=SELL_LIMIT) would be placed as-is, sending a
 *    trade in the wrong direction while every other field (side, sl/tp
 *    orientation) still reflects the original side.
 *  - A direction-mismatched `$requested` value is NOT honored and is NOT
 *    rejected either: it is silently discarded and a fresh order type is
 *    derived from `$side`, `$entry`, and `$currentPrice` using the same
 *    pending/market rules as when no order type was supplied at all (see
 *    below). Callers that need to detect/reject a mismatched order type
 *    must compare the canonicalized input (trim + strtoupper of
 *    `$requested`, since valid requests like `buy_limit` are accepted and
 *    returned as `BUY_LIMIT`) against the returned value themselves, but
 *    only when that canonicalized input is non-empty: an empty canonicalized
 *    `$requested` (i.e. no order type was supplied) is the normal, supported
 *    case and must not be treated as a mismatch, even though the returned
 *    value will differ from it. This function never surfaces a validation
 *    error for a mismatch.
 *  - When no (or an invalid) order type is requested, the type is derived
 *    from the entry price relative to `$currentPrice`: entry beyond current
 *    price yields a STOP order, entry before current price yields a LIMIT
 *    order, and an equal (or missing `$currentPrice`) entry yields a MARKET
 *    order.
 */
function mt5ResolveOrderType(string $side, float $entry, ?float $currentPrice, string $requested = ''): string
{
    $req = strtoupper(trim($requested));
    if ($req !== '' && in_array($req, MT5_ALLOWED_ORDER_TYPES, true) && str_starts_with($req, $side . '_')) {
        return $req;
    }

    if ($currentPrice === null || $currentPrice <= 0) {
        return $side === 'BUY' ? 'BUY_MARKET' : 'SELL_MARKET';
    }
    if ($side === 'BUY') {
        if ($entry > $currentPrice) return 'BUY_STOP';
        if ($entry < $currentPrice) return 'BUY_LIMIT';
        return 'BUY_MARKET';
    }
    if ($entry < $currentPrice) return 'SELL_STOP';
    if ($entry > $currentPrice) return 'SELL_LIMIT';
    return 'SELL_MARKET';
}

/**
 * @param array<string,mixed> $constraints
 * @return array<string,float>
 */
function mt5NormalizeConstraints(array $constraints): array
{
    $minStopPoints = max(0.0, (float) ($constraints['minStopPoints'] ?? 0));
    $freezePoints  = max(0.0, (float) ($constraints['freezePoints'] ?? 0));
    $lotStep       = max(0.00001, (float) ($constraints['lotStep'] ?? 0.01));
    $minLot        = max($lotStep, (float) ($constraints['minLot'] ?? $lotStep));
    $maxLot        = max($minLot, (float) ($constraints['maxLot'] ?? 100));
    return [
        'minStopPoints' => $minStopPoints,
        'freezePoints' => $freezePoints,
        'lotStep' => $lotStep,
        'minLot' => $minLot,
        'maxLot' => $maxLot,
    ];
}

/**
 * @param array<string,mixed> $body
 * @return array<string,mixed>
 */
function mt5NormalizeSignalPayload(array $body): array
{
    $symbol = trim((string) ($body['symbol'] ?? ''));
    if ($symbol === '') {
        throw new InvalidArgumentException('symbol is required');
    }

    $dirRaw = strtoupper(trim((string) ($body['dir'] ?? $body['direction'] ?? '')));
    $side = match ($dirRaw) {
        'BUY', 'BULL', 'LONG' => 'BUY',
        'SELL', 'BEAR', 'SHORT' => 'SELL',
        default => '',
    };
    if ($side === '') {
        throw new InvalidArgumentException('dir must be BUY/SELL or BULL/BEAR');
    }

    $entry = (float) ($body['entry'] ?? 0);
    $sl = (float) ($body['sl'] ?? 0);
    $tp = (float) ($body['tp'] ?? 0);
    if ($entry <= 0 || $sl <= 0 || $tp <= 0) {
        throw new InvalidArgumentException('entry, sl, tp must be positive numbers');
    }

    if ($side === 'BUY') {
        if ($sl >= $entry) throw new InvalidArgumentException('BUY orders require sl below entry');
        if ($tp <= $entry) throw new InvalidArgumentException('BUY orders require tp above entry');
    } else {
        if ($sl <= $entry) throw new InvalidArgumentException('SELL orders require sl above entry');
        if ($tp >= $entry) throw new InvalidArgumentException('SELL orders require tp below entry');
    }

    $currentPrice = isset($body['currentPrice']) ? (float) $body['currentPrice'] : null;
    if ($currentPrice !== null && $currentPrice <= 0) $currentPrice = null;

    $digits = mt5InferDigits($symbol, $entry);
    $point  = pow(10, -$digits);
    $entry  = round($entry, $digits);
    $sl     = round($sl, $digits);
    $tp     = round($tp, $digits);
    if ($currentPrice !== null) $currentPrice = round($currentPrice, $digits);

    $constraints = mt5NormalizeConstraints(
        is_array($body['constraints'] ?? null) ? $body['constraints'] : []
    );

    $slPoints = abs($entry - $sl) / $point;
    $tpPoints = abs($tp - $entry) / $point;
    if ($constraints['minStopPoints'] > 0) {
        if ($slPoints < $constraints['minStopPoints']) {
            throw new InvalidArgumentException('SL distance is below broker minimum stop distance');
        }
        if ($tpPoints < $constraints['minStopPoints']) {
            throw new InvalidArgumentException('TP distance is below broker minimum stop distance');
        }
    }

    $orderType = mt5ResolveOrderType($side, $entry, $currentPrice, (string) ($body['orderType'] ?? ''));
    if (($orderType === 'BUY_LIMIT' || $orderType === 'BUY_STOP' || $orderType === 'SELL_LIMIT' || $orderType === 'SELL_STOP')
        && $constraints['freezePoints'] > 0
        && $currentPrice !== null
    ) {
        $entryGapPoints = abs($entry - $currentPrice) / $point;
        if ($entryGapPoints < $constraints['freezePoints']) {
            throw new InvalidArgumentException('Entry is inside broker freeze level');
        }
    }

    $lot = (float) ($body['lot'] ?? $body['lotSize'] ?? $constraints['minLot']);
    if ($lot <= 0) $lot = $constraints['minLot'];
    $lot = round($lot / $constraints['lotStep']) * $constraints['lotStep'];
    $lot = min($constraints['maxLot'], max($constraints['minLot'], $lot));
    $lot = (float) number_format($lot, 4, '.', '');

    $source = trim((string) ($body['source'] ?? 'breakout'));
    $strategyName = trim((string) ($body['strategyName'] ?? ''));
    // True when the client flipped the trade direction from the original
    // signal (opposite/grid-scalper-opposite mode). Carried through to the
    // EA so it can tag the broker trade comment ("<code>o"/"<code>n"), making the
    // two distinguishable directly in the MT5 terminal's History tab.
    $isOpposite = (bool) ($body['isOpposite'] ?? false);
    $idempotencyKey = trim((string) ($body['idempotencyKey'] ?? ''));
    // Correlation id minted by the signal engine when the signal was created
    // (see logMt5SignalEvent() in indicator/indicator.js). Carrying it onto
    // the order is what makes "signals without orders" / "orders without
    // signals" answerable in audit.php instead of guesswork.
    $signalId = mt5SanitizeSignalId((string) ($body['signalId'] ?? ''));
    $confidence = isset($body['confidence']) && is_numeric($body['confidence'])
        ? (float) $body['confidence']
        : null;

    // The admin-configured MT5_SYMBOL_MAP (if set) always wins, since it's an
    // explicit per-broker override. Otherwise fall back to whatever hint the
    // client supplied (indicator/indicator.js's BROKER_SYMBOL_HINTS sends a
    // sane default MarketWatch name guess for synthetic indices, e.g.
    // "stpRNG5" -> "Step Index 500") so the EA gets an automatic resolution
    // candidate for shorthand/TradingView instrument codes without requiring
    // any server configuration out of the box.
    $brokerSymbolHint = mt5ResolveBrokerSymbolHint($symbol) ?? '';
    if ($brokerSymbolHint === '') {
        $brokerSymbolHint = trim((string) ($body['brokerSymbolHint'] ?? ''));
    }

    return [
        'symbol' => $symbol,
        'brokerSymbolHint' => $brokerSymbolHint,
        'side' => $side,
        'entry' => $entry,
        'sl' => $sl,
        'tp' => $tp,
        'digits' => $digits,
        'point' => $point,
        'orderType' => $orderType,
        'currentPrice' => $currentPrice,
        'lot' => $lot,
        'constraints' => $constraints,
        'source' => $source,
        'strategyName' => $strategyName,
        'isOpposite' => $isOpposite,
        'idempotencyKey' => $idempotencyKey,
        'signalId' => $signalId,
        'confidence' => $confidence,
    ];
}

/**
 * Find an existing order for the same user/trade decision that was created
 * within MT5_DUPLICATE_SIGNAL_WINDOW_SECS and is still (or was) live — i.e.
 * a near-simultaneous resubmission of the *same* signal, most commonly
 * caused by the same user running auto-trade in more than one browser
 * session/tab at once. Each session mints its own signalId/idempotencyKey
 * (both include a per-session counter and/or a wall-clock timestamp), so the
 * exact idempotency-key match in signal.php cannot catch this; matching on
 * the actual trade parameters instead does, regardless of which
 * session/tab/terminal produced the request.
 *
 * @param array<string,array<string,mixed>> $orders  $state['orders']
 * @param array<string,mixed> $normalized             mt5NormalizeSignalPayload() result
 * @return array<string,mixed>|null                   the matching order, or null
 */
function mt5FindRecentDuplicateOrder(array $orders, int $userId, array $normalized, int $now): ?array
{
    $tolerance = max((float) $normalized['point'], 1e-9) * 2;
    foreach ($orders as $order) {
        if ((int) ($order['userId'] ?? -1) !== $userId) continue;
        if (!in_array((string) ($order['status'] ?? ''), MT5_DUPLICATE_BLOCKING_STATUS, true)) continue;
        if (($now - (int) ($order['createdAt'] ?? 0)) > MT5_DUPLICATE_SIGNAL_WINDOW_SECS) continue;
        if ((string) ($order['symbol'] ?? '') !== $normalized['symbol']) continue;
        if ((string) ($order['side'] ?? '') !== $normalized['side']) continue;
        if ((string) ($order['source'] ?? '') !== $normalized['source']) continue;
        if ((string) ($order['strategyName'] ?? '') !== $normalized['strategyName']) continue;
        if (abs((float) ($order['entry'] ?? 0) - (float) $normalized['entry']) > $tolerance) continue;
        if (abs((float) ($order['sl'] ?? 0) - (float) $normalized['sl']) > $tolerance) continue;
        if (abs((float) ($order['tp'] ?? 0) - (float) $normalized['tp']) > $tolerance) continue;
        return $order;
    }
    return null;
}

/**
 * @param array<string,mixed> $order
 * @return array<string,mixed>
 */
function mt5PublicOrder(array $order): array
{
    return [
        'orderId' => $order['orderId'] ?? '',
        'status' => $order['status'] ?? 'UNKNOWN',
        'symbol' => $order['symbol'] ?? '',
        'brokerSymbolHint' => ($order['brokerSymbolHint'] ?? '') !== '' ? $order['brokerSymbolHint'] : null,
        'side' => $order['side'] ?? '',
        'orderType' => $order['orderType'] ?? '',
        'entry' => $order['entry'] ?? null,
        'sl' => $order['sl'] ?? null,
        'tp' => $order['tp'] ?? null,
        'lot' => $order['lot'] ?? null,
        'source' => $order['source'] ?? null,
        'strategyName' => $order['strategyName'] ?? null,
        'isOpposite' => (bool) ($order['isOpposite'] ?? false),
        'brokerTicket' => $order['brokerTicket'] ?? null,
        'message' => $order['message'] ?? null,
        'attempts' => $order['attempts'] ?? 0,
        'terminal' => $order['terminal'] ?? null,
        'lastStatusTerminal' => $order['lastStatusTerminal'] ?? null,
        'createdAt' => $order['createdAt'] ?? null,
        'updatedAt' => $order['updatedAt'] ?? null,
        'signalId' => ($order['signalId'] ?? '') !== '' ? $order['signalId'] : null,
    ];
}

/* ===================================================================== *
 * Signal + lifecycle ledger
 * ---------------------------------------------------------------------
 * The MT5 bridge has no database table: queue state is a single JSON file
 * (mt5StoragePath()). Before this ledger existed, the only record that a
 * signal had ever been *considered* lived in the browser's in-page log —
 * so when pull.php returned `count: 0` there was no server-side evidence
 * to distinguish "no signal fired", "signal fired but a client-side risk
 * filter rejected it", and "order was created but pinned to another
 * terminal". Every stage of the pipeline now appends a bounded, structured
 * record here, and audit.php renders them as the end-to-end report.
 * ===================================================================== */

/** Hard caps so the ledger can never grow the state file without bound. */
const MT5_SIGNAL_LOG_MAX = 500;
const MT5_EVENT_LOG_MAX = 1000;
/**
 * Every bridge-key-authenticated poll can supply an arbitrary, unvalidated
 * `terminal` value, and pull.php keys its persistent `pullStats` map by that
 * value verbatim. Without a bound, an unlimited number of distinct terminal
 * keys can accumulate; because every mutation re-encodes the whole state
 * file under the exclusive lock, an unbounded map would eventually slow or
 * disrupt dispatch. Cap both the key length and the number of distinct
 * terminals retained.
 */
const MT5_TERMINAL_KEY_MAX_LEN = 80;
const MT5_PULL_STATS_MAX_TERMINALS = 50;

/** Canonical lifecycle event names recorded in $state['events']. */
const MT5_LIFECYCLE_EVENTS = [
    'SIGNAL_CREATED',
    'SIGNAL_REJECTED',
    'ORDER_CREATED',
    'ORDER_QUEUED',
    'ORDER_ASSIGNED',
    'PULL_REQUEST',
    'PULL_RESPONSE',
    'ORDER_RECEIVED',
    'ORDER_SEND_ATTEMPT',
    'ORDER_EXECUTED',
    'ORDER_FAILED',
    'ORDER_CLOSED',
];

/** Optional broker-outcome fields the EA may attach to a status callback. */
const MT5_OUTCOME_NUMERIC_FIELDS = [
    'filledVolume', 'requestedVolume', 'slippagePoints', 'closePrice', 'profit', 'swap', 'commission', 'closedAt', 'positionId',
];

/**
 * Pulls the optional execution/outcome fields out of a raw status update.
 *
 * @param array<string,mixed> $u
 * @return array<string,float|bool|string>
 */
function mt5ExtractOutcomeFields(array $u): array
{
    $out = [];
    foreach (MT5_OUTCOME_NUMERIC_FIELDS as $k) {
        if (isset($u[$k]) && is_numeric($u[$k])) {
            $out[$k] = (float) $u[$k];
        }
    }
    if (array_key_exists('partial', $u)) {
        $out['partial'] = filter_var($u['partial'], FILTER_VALIDATE_BOOLEAN, FILTER_NULL_ON_FAILURE) ?? false;
    }
    if (isset($u['closeReason']) && is_string($u['closeReason']) && $u['closeReason'] !== '') {
        $out['closeReason'] = substr(preg_replace('/[^A-Za-z0-9_ .:-]/', '', $u['closeReason']) ?? '', 0, 40);
    }
    return $out;
}

/**
 * Applies one EA status callback to an order already looked up in $state.
 * Returns the applied transition, or null when the update was a no-op or was
 * refused by the lifecycle-revert guard (in which case $ignoredReason is set).
 *
 * Rules:
 *  - FINAL statuses (FILLED/REJECTED/CANCELLED/EXPIRED) are permanent; a
 *    different later status is ignored so a stale/out-of-order callback can
 *    never resurrect or rewrite an order.
 *  - A FILLED->FILLED callback is accepted as an *outcome* update: it may add
 *    the broker close price / realised profit / slippage / partial-fill facts
 *    without changing status, and records ORDER_CLOSED once a closePrice is
 *    supplied. This is what lets every signal be traced through to its real
 *    broker result.
 *
 * @param array<string,mixed> $state
 * @param array<string,mixed> $order
 * @param array<string,mixed> $u  normalized update (orderId,status,brokerTicket,message,filledPrice,terminal,outcome)
 * @return array<string,mixed>|null
 */
function mt5ApplyOrderStatusUpdate(array &$state, array &$order, array $u, int $now, ?string &$ignoredReason = null): ?array
{
    $ignoredReason = null;
    $fromStatus = (string) ($order['status'] ?? 'UNKNOWN');
    $outcome = is_array($u['outcome'] ?? null) ? $u['outcome'] : [];

    if (in_array($fromStatus, MT5_FINAL_STATUS, true)) {
        if ($u['status'] !== $fromStatus) {
            $ignoredReason = 'order already finalized; status update ignored to prevent lifecycle revert';
            return null;
        }
        if ($fromStatus !== 'FILLED' || $outcome === []) {
            return null; // idempotent resync of a known terminal status
        }
    }

    $statusChanged = $order['status'] !== $u['status'];
    $order['status'] = $u['status'];
    // The ticket recorded at fill time is authoritative; a later outcome-only
    // callback must not replace it (e.g. with a netting position id).
    if ($u['brokerTicket'] !== null && $u['brokerTicket'] !== ''
        && ($statusChanged || (string) ($order['brokerTicket'] ?? '') === '')) {
        $order['brokerTicket'] = $u['brokerTicket'];
    }
    if ($u['message'] !== null && $statusChanged) {
        $order['message'] = $u['message'];
    }
    if ($u['filledPrice'] !== null && $u['filledPrice'] > 0) {
        $order['filledPrice'] = $u['filledPrice'];
    }
    if (isset($u['terminal']) && $u['terminal'] !== '') {
        $order['lastStatusTerminal'] = $u['terminal'];
    }
    $closedNow = false;
    if ($outcome !== []) {
        $prev = is_array($order['outcome'] ?? null) ? $order['outcome'] : [];
        $closedNow = isset($outcome['closePrice']) && !isset($prev['closePrice']);
        $order['outcome'] = $outcome + $prev;
        if (isset($outcome['closePrice'])) {
            $order['outcome']['closedAt'] = $outcome['closedAt'] ?? $prev['closedAt'] ?? $now;
        }
    }
    $order['updatedAt'] = $now;
    if (!isset($order['history']) || !is_array($order['history'])) $order['history'] = [];
    $order['history'][] = [
        'status' => $u['status'],
        'ts' => $now,
        'message' => $u['message'] ?? null,
    ] + ($outcome !== [] ? ['outcome' => $outcome] : []);

    // Status-transition and close events are independent facts: a single
    // callback can carry both (e.g. the fill callback was lost and the first
    // callback this order ever receives is already a FILLED+outcome close),
    // so both must be recorded rather than treating them as mutually
    // exclusive via elseif.
    $ledgerEvents = [];
    if ($statusChanged) {
        $transitionEvent = match ($u['status']) {
            'RECEIVED' => 'ORDER_RECEIVED',
            'FILLED' => 'ORDER_EXECUTED',
            'REJECTED', 'CANCELLED', 'EXPIRED' => 'ORDER_FAILED',
            default => null,
        };
        if ($transitionEvent !== null) {
            $ledgerEvents[] = $transitionEvent;
        }
    }
    if ($closedNow) {
        $ledgerEvents[] = 'ORDER_CLOSED';
    }
    foreach ($ledgerEvents as $ledgerEvent) {
        mt5RecordEvent($state, $ledgerEvent, [
            'signalId' => ($order['signalId'] ?? '') !== '' ? $order['signalId'] : null,
            'orderId' => $u['orderId'],
            'symbol' => $order['symbol'] ?? null,
            'terminal' => $u['terminal'] ?? null,
            'status' => $u['status'],
            'brokerTicket' => $order['brokerTicket'] ?? null,
            'reason' => $u['message'],
        ] + ($ledgerEvent === 'ORDER_CLOSED' ? ['outcome' => $order['outcome']] : []), $now);
    }

    return [
        'orderId' => $u['orderId'],
        'terminal' => $u['terminal'] ?? null,
        'symbol' => $order['symbol'] ?? null,
        'brokerSymbolHint' => $order['brokerSymbolHint'] ?? null,
        'from' => $fromStatus,
        'to' => $u['status'],
    ] + ($closedNow ? ['closed' => true] : []);
}

/**
 * Signal ids are used as array keys in the state file and echoed back in
 * audit responses, so constrain them to a safe, bounded character set.
 */
function mt5SanitizeSignalId(string $raw): string
{
    $clean = preg_replace('/[^A-Za-z0-9_.:-]/', '', trim($raw)) ?? '';
    return substr($clean, 0, 80);
}

/**
 * Appends a lifecycle event to the in-state ring buffer. Must be called from
 * inside mt5WithStateLock() so the append is serialized with queue mutations.
 *
 * @param array<string,mixed> $state
 * @param array<string,mixed> $context
 */
function mt5RecordEvent(array &$state, string $event, array $context = [], ?int $now = null): void
{
    if (!isset($state['events']) || !is_array($state['events'])) $state['events'] = [];
    $state['events'][] = [
        'event' => $event,
        'ts' => $now ?? time(),
    ] + $context;
    $overflow = count($state['events']) - MT5_EVENT_LOG_MAX;
    if ($overflow > 0) {
        $state['events'] = array_slice($state['events'], $overflow);
    }
}

/**
 * Computes the status a SIGNAL_CREATED/SIGNAL_REJECTED ledger entry should
 * write, given the signal's current persisted status.
 *
 * SIGNAL_CREATED and SIGNAL_REJECTED are sent by the browser as independent
 * fire-and-forget requests, so they can reach signal_log.php out of order
 * (the EA/browser issues them close together but the HTTP requests race).
 * Without this guard, a SIGNAL_CREATED that lands after a SIGNAL_REJECTED
 * (or after signal.php already moved the signal to ORDERED) would regress
 * the status back to ACCEPTED, causing the audit to omit the rejection and
 * report the wrong root cause. A rejection always wins; creation must never
 * move a signal backwards out of a status it already reached.
 */
function mt5NextSignalStatus(?string $existingStatus, bool $isRejection): string
{
    if ($isRejection) return 'REJECTED';
    return in_array($existingStatus, ['REJECTED', 'ORDERED'], true) ? $existingStatus : 'ACCEPTED';
}

/**
 * Records (or updates) a signal in the signal ledger. Must be called from
 * inside mt5WithStateLock().
 *
 * @param array<string,mixed> $state
 * @param array<string,mixed> $signal
 */
function mt5RecordSignal(array &$state, string $signalId, array $signal): void
{
    if ($signalId === '') return;
    if (!isset($state['signals']) || !is_array($state['signals'])) $state['signals'] = [];

    $existing = is_array($state['signals'][$signalId] ?? null) ? $state['signals'][$signalId] : [];
    // array_filter drops nulls so a later partial update (e.g. the order link)
    // never erases fields captured at signal-creation time.
    $state['signals'][$signalId] = array_merge(
        $existing,
        array_filter($signal, static fn($v): bool => $v !== null)
    );

    $overflow = count($state['signals']) - MT5_SIGNAL_LOG_MAX;
    if ($overflow > 0) {
        $state['signals'] = array_slice($state['signals'], $overflow, null, true);
    }
}

/**
 * Normalizes a free-text client rejection reason into one of the audited
 * filter buckets so rejections can be counted per filter, not per message.
 */
function mt5ClassifyRejection(string $reason): string
{
    $r = strtolower($reason);
    $map = [
        'confluence' => 'confluence filter',
        'confidence' => 'confidence filter',
        'spread' => 'spread filter',
        'atr' => 'ATR filter',
        'cooldown' => 'cooldown filter',
        'duplicate' => 'duplicate protection',
        'daily loss' => 'daily loss protection',
        'session' => 'session filter',
        'hedging' => 'hedging protection',
        'opposing' => 'hedging protection',
        'max concurrent' => 'max concurrent trades',
        'frequency' => 'trade frequency cap',
        'regime' => 'regime gating',
        'paused' => 'strategy pause',
        'exposure' => 'correlated exposure',
        'c-setup' => 'weighted confluence tier',
        'sl/tp' => 'SL/TP validation',
        'entry/sl/tp' => 'SL/TP validation',
        'risk config' => 'account protection',
        'not authorized' => 'account protection',
        'log in' => 'account protection',
        'session limit' => 'account protection',
    ];
    foreach ($map as $needle => $bucket) {
        if (str_contains($r, $needle)) return $bucket;
    }
    return 'other';
}

