<?php
/**
 * POST /api/mt5/status.php
 * MT5 bridge callback endpoint to acknowledge/update order statuses.
 */

declare(strict_types=1);
require_once __DIR__ . '/common.php';

requirePost();
if (!rateLimit(180, 60)) {
    jsonResponse(['error' => 'Rate limit exceeded'], 429);
}

$rawBody = file_get_contents('php://input');
$body = getJsonBody();
// Resolves this EA's own user — see mt5ResolveBridgeUserId() doc in
// common.php. Every order update below is rejected unless the order being
// updated actually belongs to this user, so one user's EA can never alter
// another user's order lifecycle (even by guessing/replaying an orderId).
$bridgeUserId = mt5ResolveBridgeUserId($body);

$updates = $body['updates'] ?? null;
if (!is_array($updates)) {
    $single = [
        'orderId' => $body['orderId'] ?? null,
        'status' => $body['status'] ?? null,
        'brokerTicket' => $body['brokerTicket'] ?? null,
        'message' => $body['message'] ?? null,
        'filledPrice' => $body['filledPrice'] ?? null,
        'terminal' => $body['terminal'] ?? null,
    ];
    foreach (MT5_OUTCOME_NUMERIC_FIELDS as $k) {
        if (isset($body[$k])) $single[$k] = $body[$k];
    }
    foreach (['partial', 'closeReason'] as $k) {
        if (isset($body[$k])) $single[$k] = $body[$k];
    }
    $updates = [$single];
}

$validUpdates = [];
$rejectedUpdates = [];
foreach ($updates as $u) {
    if (!is_array($u)) {
        $rejectedUpdates[] = ['reason' => 'not an object', 'raw' => $u];
        continue;
    }
    $orderId = trim((string) ($u['orderId'] ?? ''));
    $status = strtoupper(trim((string) ($u['status'] ?? '')));
    if ($orderId === '' || $status === '' || !in_array($status, MT5_ALLOWED_STATUS, true)) {
        $rejectedUpdates[] = [
            'reason' => $orderId === '' ? 'missing orderId' : ($status === '' ? 'missing status' : 'unrecognized status: ' . $status),
            'orderId' => $orderId,
            'status' => $status,
        ];
        continue;
    }
    $validUpdates[] = [
        'orderId' => $orderId,
        'status' => $status,
        'brokerTicket' => isset($u['brokerTicket']) ? (string) $u['brokerTicket'] : null,
        'message' => isset($u['message']) ? (string) $u['message'] : null,
        'filledPrice' => isset($u['filledPrice']) ? (float) $u['filledPrice'] : null,
        'terminal' => isset($u['terminal']) ? trim((string) $u['terminal']) : null,
        'outcome' => mt5ExtractOutcomeFields($u),
    ];
}

if ($validUpdates === []) {
    mt5LogDiagnostic('status.php', [
        'event' => 'STATUS_UPDATE_REJECTED',
        'bodyBytes' => strlen((string) $rawBody),
        'validationErrors' => $rejectedUpdates,
    ]);
    jsonResponse(['error' => 'No valid updates provided', 'validationErrors' => $rejectedUpdates], 422);
}

$now = time();
$result = mt5WithStateLock(function (array &$state) use ($validUpdates, $now, $bridgeUserId): array {
    $applied = 0;
    $missing = [];
    $transitions = [];
    $ignored = [];

    foreach ($validUpdates as $u) {
        $orderId = $u['orderId'];
        if (!isset($state['orders'][$orderId])) {
            $missing[] = $orderId;
            continue;
        }
        $order = &$state['orders'][$orderId];
        // Cross-user isolation: report the order as "missing" (not a
        // separate "forbidden" reason) rather than disclosing to a caller
        // that an orderId they don't own exists at all.
        if ((int) ($order['userId'] ?? -1) !== $bridgeUserId) {
            $missing[] = $orderId;
            unset($order);
            continue;
        }
        $ignoredReason = null;
        $transition = mt5ApplyOrderStatusUpdate($state, $order, $u, $now, $ignoredReason);
        if ($transition === null) {
            if ($ignoredReason !== null) {
                $ignored[] = [
                    'orderId' => $orderId,
                    'symbol' => $order['symbol'] ?? null,
                    'from' => (string) ($order['status'] ?? 'UNKNOWN'),
                    'attemptedTo' => $u['status'],
                    'reason' => $ignoredReason,
                ];
            }
            unset($order);
            continue;
        }
        $transitions[] = $transition;
        $applied++;
        unset($order);
    }

    return ['applied' => $applied, 'missing' => $missing, 'transitions' => $transitions, 'ignored' => $ignored];
});

mt5LogDiagnostic('status.php', [
    'event' => 'STATUS_UPDATE_APPLIED',
    'bodyBytes' => strlen((string) $rawBody),
    'applied' => $result['applied'],
    'missingOrderIds' => $result['missing'],
    'lifecycleTransitions' => $result['transitions'],
    'ignoredRevertAttempts' => $result['ignored'],
]);

jsonResponse([
    'ok' => true,
    'applied' => $result['applied'],
    'missingOrderIds' => $result['missing'],
    'ignoredRevertAttempts' => $result['ignored'],
]);

