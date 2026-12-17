#!/usr/bin/env php
<?php
declare(strict_types=1);

/**
 * Regression test for mt5ApplyOrderStatusUpdate() (api/mt5/common.php), the
 * single place api/mt5/status.php applies an EA status callback to an order.
 *
 * Covers the live-execution traceability contract:
 *  - the lifecycle-revert guard still refuses to rewrite a finalized order;
 *  - a FILLED->FILLED callback carrying broker outcome fields (close price,
 *    realised profit, slippage, partial fill) is merged into order.outcome and
 *    produces exactly one ORDER_CLOSED ledger event;
 *  - a bare FILLED->FILLED resync (no outcome) stays a silent no-op;
 *  - MT5_STATE_DIR relocates the bridge state file.
 *
 * Usage:
 *   php tests/test_mt5_status_outcome.php
 */

require_once __DIR__ . '/../api/mt5/common.php';

$failures = 0;

function check(string $label, bool $condition): void
{
    global $failures;
    if ($condition) {
        echo "[PASS] $label\n";
    } else {
        $failures++;
        echo "[FAIL] $label\n";
    }
}

function freshState(): array
{
    return [
        'orders' => [
            'mt5_1' => [
                'orderId' => 'mt5_1', 'userId' => 7, 'status' => 'DISPATCHED', 'symbol' => 'R_75',
                'side' => 'BUY', 'entry' => 1000.0, 'sl' => 990.0, 'tp' => 1020.0, 'signalId' => 'sig-1',
            ],
        ],
        'events' => [],
    ];
}

function upd(string $status, array $extra = []): array
{
    $raw = $extra + ['orderId' => 'mt5_1', 'status' => $status, 'brokerTicket' => null, 'message' => null,
        'filledPrice' => null, 'terminal' => 'T1'];
    $raw['outcome'] = mt5ExtractOutcomeFields($extra);
    return $raw;
}

function eventsOf(array $state, string $name): array
{
    return array_values(array_filter($state['events'], fn($e) => $e['event'] === $name));
}

/* ---- 1. normal fill with execution facts ------------------------------- */
$state = freshState();
$reason = null;
$t = mt5ApplyOrderStatusUpdate($state, $state['orders']['mt5_1'],
    upd('FILLED', ['brokerTicket' => '555', 'filledPrice' => 1000.3, 'message' => 'Executed',
        'filledVolume' => '0.01', 'requestedVolume' => 0.02, 'slippagePoints' => 3, 'partial' => 'true']),
    100, $reason);
$o = $state['orders']['mt5_1'];
check('fill transition DISPATCHED->FILLED is reported', $t !== null && $t['from'] === 'DISPATCHED' && $t['to'] === 'FILLED');
check('filledPrice and brokerTicket persisted', $o['filledPrice'] === 1000.3 && $o['brokerTicket'] === '555');
check('partial-fill facts persisted in outcome', ($o['outcome']['partial'] ?? null) === true
    && ($o['outcome']['filledVolume'] ?? null) === 0.01 && ($o['outcome']['slippagePoints'] ?? null) === 3.0);
check('fill records ORDER_EXECUTED', count(eventsOf($state, 'ORDER_EXECUTED')) === 1);
check('fill does not record ORDER_CLOSED yet', count(eventsOf($state, 'ORDER_CLOSED')) === 0);

/* ---- 2. bare FILLED resync is a silent no-op ---------------------------- */
$before = $state['orders']['mt5_1'];
$t = mt5ApplyOrderStatusUpdate($state, $state['orders']['mt5_1'], upd('FILLED'), 110, $reason);
check('FILLED->FILLED without outcome is a no-op', $t === null && $reason === null);
check('no-op resync leaves the order untouched', $state['orders']['mt5_1'] === $before);

/* ---- 3. revert guard ---------------------------------------------------- */
$t = mt5ApplyOrderStatusUpdate($state, $state['orders']['mt5_1'], upd('RECEIVED'), 120, $reason);
check('FILLED->RECEIVED is refused with a reason', $t === null && is_string($reason) && $state['orders']['mt5_1']['status'] === 'FILLED');

/* ---- 4. closed-position outcome ---------------------------------------- */
$t = mt5ApplyOrderStatusUpdate($state, $state['orders']['mt5_1'],
    upd('FILLED', ['brokerTicket' => '9001', 'message' => 'Position closed (TP)', 'closePrice' => 1019.8,
        'profit' => '1.98', 'swap' => 0, 'commission' => -0.1, 'closedAt' => 130, 'closeReason' => 'TP']),
    135, $reason);
$o = $state['orders']['mt5_1'];
check('close outcome accepted on a finalized FILLED order', $t !== null && ($t['closed'] ?? false) === true);
check('status remains FILLED after close outcome', $o['status'] === 'FILLED');
check('close outcome does not overwrite the fill-time broker ticket', $o['brokerTicket'] === '555');
check('close facts merged with earlier fill facts', ($o['outcome']['closePrice'] ?? null) === 1019.8
    && ($o['outcome']['profit'] ?? null) === 1.98 && ($o['outcome']['closedAt'] ?? null) === 130.0
    && ($o['outcome']['closeReason'] ?? null) === 'TP' && ($o['outcome']['partial'] ?? null) === true);
check('original fill message is not overwritten by the close message', $o['message'] === 'Executed');
check('close records exactly one ORDER_CLOSED with the outcome', count(eventsOf($state, 'ORDER_CLOSED')) === 1
    && (eventsOf($state, 'ORDER_CLOSED')[0]['outcome']['profit'] ?? null) === 1.98);
check('close does not re-record ORDER_EXECUTED', count(eventsOf($state, 'ORDER_EXECUTED')) === 1);

/* a duplicate close report (EA retry) must not double count */
mt5ApplyOrderStatusUpdate($state, $state['orders']['mt5_1'],
    upd('FILLED', ['closePrice' => 1019.8, 'profit' => 1.98, 'closedAt' => 130]), 140, $reason);
check('duplicate close report does not add a second ORDER_CLOSED', count(eventsOf($state, 'ORDER_CLOSED')) === 1);

/* ---- 4b. lost-fill-callback: first callback is already a closed outcome */
$state2 = freshState();
$t = mt5ApplyOrderStatusUpdate($state2, $state2['orders']['mt5_1'],
    upd('FILLED', ['brokerTicket' => '9002', 'message' => 'Position closed (TP)', 'closePrice' => 1019.8,
        'profit' => '1.98', 'swap' => 0, 'commission' => -0.1, 'closedAt' => 130, 'closeReason' => 'TP']),
    135, $reason);
check('missed-fill close transition is reported', $t !== null && ($t['closed'] ?? false) === true);
check('missed-fill close records ORDER_EXECUTED for the status transition',
    count(eventsOf($state2, 'ORDER_EXECUTED')) === 1);
check('missed-fill close also records ORDER_CLOSED so the outcome is never lost',
    count(eventsOf($state2, 'ORDER_CLOSED')) === 1
    && (eventsOf($state2, 'ORDER_CLOSED')[0]['outcome']['profit'] ?? null) === 1.98);

/* ---- 5. outcome fields are sanitised ----------------------------------- */
$f = mt5ExtractOutcomeFields(['profit' => 'abc', 'closePrice' => '12.5', 'closeReason' => "TP<script>", 'partial' => 'no']);
check('non-numeric outcome values are dropped', !isset($f['profit']) && $f['closePrice'] === 12.5);
check('closeReason is sanitised and partial parsed as bool', $f['closeReason'] === 'TPscript' && $f['partial'] === false);

/* ---- 6. MT5_STATE_DIR override ----------------------------------------- */
$dir = sys_get_temp_dir() . '/itguru_state_test_' . getmypid();
@mkdir($dir);
putenv('MT5_STATE_DIR=' . $dir);
check('MT5_STATE_DIR relocates the bridge state file', str_starts_with(mt5StoragePath(), $dir . '/'));
putenv('MT5_STATE_DIR=/nonexistent/dir/for/test');
check('invalid MT5_STATE_DIR falls back to the system temp dir', str_starts_with(mt5StoragePath(), rtrim(sys_get_temp_dir(), '/') . '/'));
putenv('MT5_STATE_DIR');
@rmdir($dir);

echo $failures === 0 ? "\nALL PASSED\n" : "\n$failures FAILED\n";
exit($failures === 0 ? 0 : 1);
