//+------------------------------------------------------------------+
//|                                             ITGuruMt5Bridge.mq5  |
//| Signal-bridge Expert Advisor: polls a secure HTTPS API for       |
//| pending orders, validates risk, executes trades, and reports     |
//| detailed status back to the signal engine.                      |
//|                                                                   |
//| DEPLOYMENT                                                        |
//|  1. Attach to any chart with "Allow Algo/Automated Trading" ON.   |
//|  2. Tools > Options > Expert Advisors > Allow WebRequest for:     |
//|       https://<your-domain>                                      |
//|  3. Set InpBaseUrl and InpBridgeKey (never commit real secrets).  |
//|     InpBridgeKey is YOUR OWN personal key from the web app's      |
//|     MT5 Bridge settings panel ("Reveal"/"Regenerate" button) —    |
//|     NOT a secret shared with other users. Each user has a         |
//|     different key; this is what keeps another user's auto-trade  |
//|     signal from ever being dispatched to your MT5 account.        |
//|  4. ALWAYS test on a demo account before enabling live trading.   |
//+------------------------------------------------------------------+
#property strict
#property copyright "ITGuru"
#property version   "2.00"

//================================= Inputs ===================================

input string InpBaseUrl         = "https://trading.dsitservicesja.com"; // no trailing slash
input string InpBridgeKey       = "";    // REQUIRED: your personal key from the MT5 Bridge settings panel (Reveal/Regenerate). Unique per user — never share or reuse across users.
input string InpTerminalId      = "MT5-TERM-01";
input int    InpPollSeconds     = 2;      // base polling interval
input int    InpHttpTimeoutMs   = 15000;
input long   InpMagic           = 26051701;
input bool   InpOnlyChartSymbol = false;  // true = skip orders not matching current chart symbol

input string Inp_RiskHeader     = "===== Risk Controls =====";  // (label)
input double InpMaxLotSize      = 0.01;    // hard cap, overrides any server-supplied lot
input int    InpMaxTradesPerSymbol = 4;   // max concurrent open positions+pending per symbol
input double InpMaxTotalExposureLots = 5.0; // sum of volumes across all symbols/positions
input bool   InpAllowHedging     = false; // false = reject new signal that conflicts with an opposite open position
input double InpMaxSpreadPoints  = 30;    // reject if current spread exceeds this many points
input int    InpMaxSlippagePoints= 20;    // deviation passed to OrderSend
input int    InpMaxSignalAgeSecs = 90;    // reject signals older than this (staleness protection)
input double InpMaxEntryDriftPct = 0.15;   // market orders: skip if live price has drifted more than this % from the signal's entry (0 = off)
input bool   InpReportClosedOutcomes = true; // push realised profit/close price back to the server when a bridge position closes
input double InpMarginBufferPct  = 20.0;  // require this % extra free margin above computed requirement
input double InpDailyLossLimitPct= 80.0;   // halt new trades if daily realized loss exceeds this % of day-start equity
input bool   InpUseSessionFilter = false; // restrict trading to a server-time hour window
input int    InpSessionStartHour = 0;     // 0-23, inclusive
input int    InpSessionEndHour   = 23;    // 0-23, inclusive

input string Inp_BreakEvenHeader = "===== Auto Break-Even =====";  // (label)
input bool   InpBreakEvenEnable        = true;  // move SL to break-even once a trade is sufficiently in profit
input double InpBreakEvenTriggerPoints = 150;   // profit (in points) required before arming break-even
input double InpBreakEvenLockPoints    = 20;    // points beyond entry to lock in as profit (0 = exact entry)
input bool   InpBreakEvenStepEnable      = true;  // after arming, keep advancing SL further into profit as the trade goes deeper
input double InpBreakEvenStepPoints      = 50;    // every additional N points of profit beyond the trigger advances the locked-in SL by one step
input double InpBreakEvenStepLockPoints  = 25;    // points of extra profit locked in per step (should be <= InpBreakEvenStepPoints to always trail behind price)

input string Inp_ResilienceHeader = "===== Connection & Retry =====";  // (label)
input int    InpMaxConsecutiveFailBeforeBackoff = 3;
input int    InpMaxBackoffSeconds = 120;
input int    InpAlertAfterFailures = 10;   // send a terminal alert/notification after this many consecutive poll failures
input int    InpMaxOrderRetries   = 2;     // retries for retriable broker errors (requote/busy/timeout)
input int    InpRetryDelayMs      = 400;

input string Inp_LoggingHeader   = "===== Logging =====";  // (label)
input bool   InpVerboseLogging   = true;
input string InpLogFileName      = "ITGuruMt5Bridge_log.csv";

input string Inp_SymbolHeader    = "===== Symbol Resolution =====";  // (label)
input string InpSymbolAliasMap   = ""; // manual overrides: "stpRNG5=Step Index 500;EURUSD=EURUSD.m" (code=brokerSymbol pairs, ';' separated)
input string InpSymbolSuffixCandidates = ""; // broker suffixes to try appended to the raw code, e.g. "m,.a,-ECN,#" (comma separated)

//================================= Types =====================================

struct BridgeOrder
{
   string orderId;
   string symbol;
   string brokerSymbolHint; // optional server-suggested broker/MarketWatch symbol name
   string side;
   string orderType;
   double entry;
   double sl;
   double tp;
   double lot;
   long   createdAt; // unix epoch seconds, from server
   string source;       // e.g. "breakout" — matches the web app's signal source
   string strategyName; // e.g. "orb", "grid_scalper_ma" — which strategy fired this trade
   bool   isOpposite;    // true when the web app flipped the trade direction (opposite/grid-scalper-opposite mode)
};

// Per-strategy magic numbers: every order this EA places uses InpMagic as a
// BASE plus a small deterministic offset derived from (source, strategyName)
// so trades from different strategies land on distinct, stable magic
// numbers that show up directly in MT5's Trade/History "Magic" column,
// letting a user tell them apart without cross-referencing the web
// dashboard. MAGIC_STRATEGY_RANGE bounds the offset so every order this EA
// ever places still falls in [InpMagic, InpMagic + MAGIC_STRATEGY_RANGE), and
// every existing "does this position belong to this EA" check below compares
// against that whole range (IsOwnMagic) instead of exact equality to
// InpMagic — otherwise every position-scanning/counting function (open
// trade counts, exposure totals, cooldown/duplicate checks) would stop
// recognizing positions placed under a non-zero offset as its own.
#define MAGIC_STRATEGY_RANGE 1000

bool IsOwnMagic(const long magic)
{
   return magic >= InpMagic && magic < InpMagic + MAGIC_STRATEGY_RANGE;
}

long EffectiveMagic(const string source, const string strategyName)
{
   string key = source + "|" + strategyName;
   uint hash = 0;
   int len = StringLen(key);
   for(int i = 0; i < len; i++)
      hash = hash * 31 + (uint)StringGetCharacter(key, i);
   return InpMagic + (long)(hash % MAGIC_STRATEGY_RANGE);
}

// Trade comments double as (a) a human-readable "which strategy fired this,
// opposite or normal" tag in the MT5 terminal's Trade/History tab, and (b) the
// only way this EA tells one of its own positions/orders apart from another
// (ScanOpenState(), ReconcileLegacyStatus(), OnTradeTransaction() all key off
// the comment).
// api/mt5/signal.php mints orderId as "mt5_" + 14-digit UTC timestamp + "_" +
// 8 hex chars = always exactly MT5_ORDER_ID_LEN (27) characters, so the
// orderId is written as the FIRST 27 characters of the comment and the tag is
// appended after it. A broker's comment length cap (commonly 31 chars) leaves
// exactly 4 tag characters, which is why the tag is a 3-character strategy
// code (see StrategyCode()) plus a single direction character ("o" = opposite,
// "n" = normal) — e.g. "<orderId>ORBn". A broker truncating further can cut the
// tag but never the orderId portion, so orderId round-trips reliably through
// CommentMatchesOrderId()/ExtractOrderIdFromComment() regardless. Legacy
// positions tagged with the older "opp"/"norm" suffix keep matching for the
// same reason.
#define MT5_ORDER_ID_LEN 27
#define MT5_STRATEGY_CODE_LEN 3

// Compact, human-readable strategy identifier placed in the broker trade
// comment so the strategy that fired a trade is visible in the MT5 terminal
// itself, not only in the EA log. Keyed off strategyName when the signal
// engine sent one ("strategy"-sourced signals) and off source otherwise
// (e.g. the breakout-retest engine sends source="breakout" with no
// strategyName). Unknown names degrade to their first 3 alphanumeric
// characters, uppercased, so a newly added strategy is still distinguishable
// without touching this EA.
string StrategyCode(const string source, const string strategyName)
{
   string key = strategyName;
   StringTrimLeft(key); StringTrimRight(key);
   if(key == "")
   {
      key = source;
      StringTrimLeft(key); StringTrimRight(key);
   }
   string lower = key;
   StringToLower(lower);

   if(lower=="breakout" || lower=="breakout_retest") return "BRK";
   if(lower=="scalp" || lower=="livescalp")          return "SCP";
   if(lower=="po3")                                  return "PO3";
   if(lower=="po3_4h")                               return "P4H";
   if(lower=="breaker_block")                        return "BBK";
   if(lower=="ote_golden_pocket")                    return "OTE";
   if(lower=="orb")                                  return "ORB";
   if(lower=="crt_tbs")                              return "CRT";
   if(lower=="smartstructureretest")                  return "SSR";
   if(lower=="gridscalperma")                        return "GSM";
   if(lower=="gridscalperv2")                        return "GS2";
   if(lower=="fvgstrat")                             return "FVG";
   if(lower=="mtftopdown")                           return "MTF";
   if(lower=="candleinterp")                         return "CDI";
   if(lower=="orderblock")                           return "OBK";
   if(lower=="nyopenrange")                          return "NYR";
   if(lower=="sessionrange")                         return "SSR";
   if(lower=="liquiditysweep")                       return "LQS";
   if(lower=="stoplosshunt")                         return "SLH";
   if(lower=="failedpinbar")                         return "FPB";
   if(lower=="fibscalp")                             return "FIB";
   if(lower=="tiktok")                               return "TIK";

   string code = "";
   int len = StringLen(key);
   for(int i = 0; i < len && StringLen(code) < MT5_STRATEGY_CODE_LEN; i++)
   {
      ushort ch = StringGetCharacter(key, i);
      bool isAlnum = (ch>='0' && ch<='9') || (ch>='a' && ch<='z') || (ch>='A' && ch<='Z');
      if(isAlnum) code += ShortToString(ch);
   }
   StringToUpper(code);
   if(code == "") return "GEN";
   return code;
}

string BuildTradeComment(const string orderId, const bool isOpposite,
                         const string source, const string strategyName)
{
   return orderId + StrategyCode(source, strategyName) + (isOpposite ? "o" : "n");
}

// Recovers the orderId from a trade comment that may or may not carry a
// strategy/direction tag (older positions placed before tagging existed have
// no tag at all, and legacy ones carry the previous "opp"/"norm" suffix). Safe even if a broker truncated the tag, since the orderId is
// always the leading MT5_ORDER_ID_LEN characters.
string ExtractOrderIdFromComment(const string comment)
{
   if(StringLen(comment) <= MT5_ORDER_ID_LEN) return comment;
   return StringSubstr(comment, 0, MT5_ORDER_ID_LEN);
}

// True only for a comment this EA itself could have produced: ExtractOrderIdFromComment()
// returns *any* short comment verbatim, so a manual deal with an unrelated
// (e.g. broker-default or user-typed) comment of MT5_ORDER_ID_LEN characters
// or fewer would otherwise be misread as a genuine bridge orderId. Bridge
// orderIds are always exactly MT5_ORDER_ID_LEN characters and start with the
// "mt5_" prefix minted by api/mt5/signal.php, so require both before treating
// a deal as bridge-owned.
bool IsBridgeOrderId(const string oid)
{
   return StringLen(oid)==MT5_ORDER_ID_LEN && StringSubstr(oid,0,4)=="mt5_";
}

// Starts-with comparison used everywhere this EA checks "does this
// position/order's comment belong to this orderId" — tolerant of any tag
// (strategy code, legacy opp/norm, or none at all) following the orderId.
bool CommentMatchesOrderId(const string comment, const string orderId)
{
   return ExtractOrderIdFromComment(comment) == orderId;
}

//================================= Globals ===================================

datetime g_nextPollAllowedAt   = 0;
int      g_consecutiveFailures = 0;
datetime g_lastSuccessfulPoll  = 0;
bool     g_disconnectAlerted   = false;

bool     g_tradingHalted       = false; // combined: g_dailyLossHalted || g_serverHalted
string   g_haltReason          = "";
bool     g_dailyLossHalted     = false;
bool     g_serverHalted        = false;
string   g_serverHaltReason    = "";

// Daily loss tracking
datetime g_dayStart             = 0;
double   g_dayStartEquity       = 0.0;

// Admin-editable daily loss limit %, relayed from the server via pull.php's
// "dailyLossLimitPct" field so an operator can change it without recompiling
// the EA. -1 means "not yet received from server" — falls back to the
// compiled-in InpDailyLossLimitPct input until the first successful poll.
double   g_serverDailyLossLimitPct = -1.0;

// Processed-signal de-duplication (persisted across restarts). The last known
// final status/ticket is kept alongside each orderId so that if the server
// never received (or never persisted) our status callback — e.g. a transient
// HTTP failure on PostStatus() — a later redispatch of the SAME orderId can be
// resynced instead of silently dropped forever (which previously left the
// order stuck as non-final server-side, causing it to be redispatched on every
// poll cycle and counted as a duplicate every single time, with no trade ever
// reaching the broker).
string   g_processedIds[];
long     g_processedAt[];
string   g_processedStatus[];
string   g_processedTicket[];
double   g_processedPrice[];
int      g_processedDigits[];

// Closed-position outcome reports that PostStatus() failed to deliver
// (persisted so a temporary server/connectivity outage at close can't
// permanently lose the broker outcome) are retried from OnTimer() until the
// server confirms receipt. One position can report to several contributing
// orders (see ReportClosedOutcome), so each pending record is keyed by
// positionId+orderId. An explicit lifecycle refusal (the order is already
// EXPIRED/CANCELLED server-side and will never accept a FILLED outcome) is
// logged and dropped from this queue instead of being retried forever; a
// transient failure instead backs off exponentially via g_pendingCloseRetryCount
// / g_pendingCloseNextRetryAt so a down server isn't hammered every timer tick.
ulong    g_pendingClosePosId[];
string   g_pendingCloseOrderId[];
string   g_pendingCloseTicket[];
string   g_pendingCloseMessage[];
double   g_pendingClosePrice[];
int      g_pendingCloseDigits[];
string   g_pendingCloseExtra[];
int      g_pendingCloseRetryCount[];
datetime g_pendingCloseNextRetryAt[];

// positionId+orderId pairs already confirmed delivered, so a closed position
// re-seen by the init-time reconciliation scan isn't re-reported forever.
ulong    g_reportedClosePosId[];
string   g_reportedCloseOrderId[];

// Monitoring counters
int      g_statSignalsReceived  = 0;
int      g_statSignalsDuplicate = 0;
int      g_statSignalsRejected  = 0;
int      g_statSignalsFilled    = 0;
int      g_statSignalsPending   = 0;
int      g_statPollFailures     = 0;
int      g_statPollOk           = 0;

#define PROCESSED_TTL_SECS (7*24*3600)
#define MAX_PROCESSED_ENTRIES 2000

//=============================== Utilities ===================================

string TrimSlash(string s)
{
   int n=StringLen(s);
   while(n>0 && StringGetCharacter(s,n-1)=='/')
   {
      s=StringSubstr(s,0,n-1);
      n=StringLen(s);
   }
   return s;
}

string JsonEscape(string s)
{
   StringReplace(s, "\\", "\\\\");
   StringReplace(s, "\"", "\\\"");
   StringReplace(s, "\r", "\\r");
   StringReplace(s, "\n", "\\n");
   StringReplace(s, "\t", "\\t");
   // Remaining control characters (< 0x20) are illegal raw in JSON strings
   // ("Control character error"); replace them with spaces.
   for(int c=1;c<32;c++)
      StringReplace(s, ShortToString((ushort)c), " ");
   return s;
}

string NowStamp()
{
   return TimeToString(TimeCurrent(), TIME_DATE|TIME_SECONDS);
}

//------------------------------- Logging -------------------------------------

void LogEvent(string level, string event, string orderId, string message)
{
   if(InpVerboseLogging || level=="ERROR" || level=="WARN")
      Print("[",level,"] ",event," orderId=",orderId," ",message);

   int fh = FileOpen(InpLogFileName, FILE_READ|FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_SHARE_READ|FILE_SHARE_WRITE);
   if(fh==INVALID_HANDLE) return;
   FileSeek(fh, 0, SEEK_END);
   string line = NowStamp()+","+level+","+event+","+orderId+","+JsonEscape(message);
   FileWrite(fh, line);
   FileClose(fh);
}

//------------------------- Processed-signal store -----------------------------

string ProcessedIdsFileName()
{
   return "ITGuruMt5Bridge_processed_"+InpTerminalId+".csv";
}

void LoadProcessedIds()
{
   ArrayResize(g_processedIds,0);
   ArrayResize(g_processedAt,0);
   ArrayResize(g_processedStatus,0);
   ArrayResize(g_processedTicket,0);
   ArrayResize(g_processedPrice,0);
   ArrayResize(g_processedDigits,0);

   int fh = FileOpen(ProcessedIdsFileName(), FILE_READ|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
   if(fh==INVALID_HANDLE) return;

   long cutoff = (long)TimeGMT() - PROCESSED_TTL_SECS;
   while(!FileIsEnding(fh))
   {
      string line = FileReadString(fh);
      if(StringLen(line)==0) continue;
      // Formats seen on disk, oldest to newest:
      //   id,ts                              (legacy, no status)
      //   id,ts,status,ticket                 (status/ticket resync)
      //   id,ts,status,ticket,price,digits    (current, replayable fill price)
      string parts[];
      int n = StringSplit(line, ',', parts);
      if(n<2) continue;
      string id = parts[0];
      long ts = (long)StringToInteger(parts[1]);
      string status  = (n>2) ? parts[2] : "";
      string ticket   = (n>3) ? parts[3] : "";
      double price    = (n>4) ? StringToDouble(parts[4]) : 0.0;
      int    digits   = (n>5) ? (int)StringToInteger(parts[5]) : -1;
      if(ts < cutoff) continue; // drop expired entries
      int sz=ArraySize(g_processedIds);
      ArrayResize(g_processedIds, sz+1);
      ArrayResize(g_processedAt, sz+1);
      ArrayResize(g_processedStatus, sz+1);
      ArrayResize(g_processedTicket, sz+1);
      ArrayResize(g_processedPrice, sz+1);
      ArrayResize(g_processedDigits, sz+1);
      g_processedIds[sz]=id;
      g_processedAt[sz]=ts;
      g_processedStatus[sz]=status;
      g_processedTicket[sz]=ticket;
      g_processedPrice[sz]=price;
      g_processedDigits[sz]=digits;
   }
   FileClose(fh);
}

void SaveProcessedIds()
{
   int fh = FileOpen(ProcessedIdsFileName(), FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
   if(fh==INVALID_HANDLE) return;
   int n=ArraySize(g_processedIds);
   int start = MathMax(0, n-MAX_PROCESSED_ENTRIES); // cap file growth
   for(int i=start;i<n;i++)
      FileWrite(fh, g_processedIds[i]+","+(string)g_processedAt[i]+","+g_processedStatus[i]+","+g_processedTicket[i]+
                    ","+DoubleToString(g_processedPrice[i],8)+","+(string)g_processedDigits[i]);
   FileClose(fh);
}

int FindProcessedIndex(string orderId)
{
   int n=ArraySize(g_processedIds);
   for(int i=0;i<n;i++)
      if(g_processedIds[i]==orderId) return i;
   return -1;
}

bool IsDuplicateSignal(string orderId)
{
   return FindProcessedIndex(orderId) >= 0;
}

// Returns the last reported status/ticket/fill price we sent for this
// orderId, so a duplicate redispatch can resync the server instead of being
// dropped with no trace, which previously left orders stuck non-final forever
// (endlessly redispatched and counted as a duplicate every single poll).
bool GetProcessedStatus(string orderId, string &status, string &ticket, double &price, int &digits)
{
   int idx = FindProcessedIndex(orderId);
   if(idx<0) return false;
   status = g_processedStatus[idx];
   ticket = g_processedTicket[idx];
   price  = g_processedPrice[idx];
   digits = g_processedDigits[idx];
   return status!="";
}

void MarkProcessed(string orderId, string status="", string ticket="", double price=0.0, int digits=-1)
{
   int idx = FindProcessedIndex(orderId);
   if(idx>=0)
   {
      // Already recorded (e.g. first MarkProcessed call without a status, or a
      // resync): update the status/ticket/price in place if we now have one.
      if(status!="") g_processedStatus[idx]=status;
      if(ticket!="") g_processedTicket[idx]=ticket;
      if(price!=0.0) g_processedPrice[idx]=price;
      if(digits>=0) g_processedDigits[idx]=digits;
      SaveProcessedIds();
      return;
   }
   int sz=ArraySize(g_processedIds);
   ArrayResize(g_processedIds, sz+1);
   ArrayResize(g_processedAt, sz+1);
   ArrayResize(g_processedStatus, sz+1);
   ArrayResize(g_processedTicket, sz+1);
   ArrayResize(g_processedPrice, sz+1);
   ArrayResize(g_processedDigits, sz+1);
   g_processedIds[sz]=orderId;
   g_processedAt[sz]=(long)TimeGMT();
   g_processedStatus[sz]=status;
   g_processedTicket[sz]=ticket;
   g_processedPrice[sz]=price;
   g_processedDigits[sz]=digits;
   SaveProcessedIds();
}

// Legacy processed entries (persisted before status/ticket/price were tracked,
// or written by an older build) load with an empty status. Previously a
// duplicate redispatch for one of these was simply ignored forever, leaving
// the order stuck non-final on the server and redispatched on every poll. To
// break that loop, derive the real outcome from the account's current open
// state and trade history instead of guessing: a still-open position/pending
// order tagged with this orderId is reported as FILLED/RECEIVED with its true
// fill price, a filled deal resolved to its originating order's ORDER_COMMENT
// is reported as FILLED, and a historical order that was cancelled, expired,
// or rejected before ever filling is reported with that same final status. If
// none of that is found the order was never placed on this account, so it is
// safe to report REJECTED. Returns false if history could not be queried, so
// the caller can retry reconciliation on the next redispatch instead of
// permanently persisting a REJECTED outcome without having checked history.
bool ReconcileLegacyStatus(const BridgeOrder &o, string &status, string &ticket, double &price, int &digits)
{
   for(int i=0;i<PositionsTotal();i++)
   {
      ulong t=PositionGetTicket(i);
      if(t==0 || !PositionSelectByTicket(t)) continue;
      if(!IsOwnMagic((long)PositionGetInteger(POSITION_MAGIC))) continue;
      if(!CommentMatchesOrderId(PositionGetString(POSITION_COMMENT), o.orderId)) continue;
      status="FILLED";
      ticket=(string)t;
      price=PositionGetDouble(POSITION_PRICE_OPEN);
      digits=(int)SymbolInfoInteger(PositionGetString(POSITION_SYMBOL), SYMBOL_DIGITS);
      return true;
   }

   for(int i=0;i<OrdersTotal();i++)
   {
      ulong t=OrderGetTicket(i);
      if(t==0 || !OrderSelect(t)) continue;
      if(!IsOwnMagic((long)OrderGetInteger(ORDER_MAGIC))) continue;
      if(!CommentMatchesOrderId(OrderGetString(ORDER_COMMENT), o.orderId)) continue;
      status="RECEIVED";
      ticket=(string)t;
      price=0.0;
      digits=-1;
      return true;
   }

   if(!HistorySelect((datetime)((long)TimeCurrent()-PROCESSED_TTL_SECS), TimeCurrent()))
      return false; // selection failed; retry reconciliation on the next redispatch

   int totalDeals = HistoryDealsTotal();
   for(int i=0;i<totalDeals;i++)
   {
      ulong dealTicket = HistoryDealGetTicket(i);
      if(dealTicket==0) continue;
      if(!IsOwnMagic((long)HistoryDealGetInteger(dealTicket, DEAL_MAGIC))) continue;
      if((long)HistoryDealGetInteger(dealTicket, DEAL_ENTRY)!=DEAL_ENTRY_IN) continue;
      ulong orderTicket = (ulong)HistoryDealGetInteger(dealTicket, DEAL_ORDER);
      if(orderTicket==0 || !HistoryOrderSelect(orderTicket)) continue;
      if(!CommentMatchesOrderId(HistoryOrderGetString(orderTicket, ORDER_COMMENT), o.orderId)) continue;
      status="FILLED";
      ticket=(string)orderTicket;
      price=HistoryDealGetDouble(dealTicket, DEAL_PRICE);
      digits=(int)SymbolInfoInteger(HistoryDealGetString(dealTicket, DEAL_SYMBOL), SYMBOL_DIGITS);
      return true;
   }

   // No matching fill: check historical orders for a pending order that was
   // cancelled, expired, or rejected before ever filling, so these distinct
   // final statuses (already reported by OnTradeTransaction going forward)
   // aren't misreported as REJECTED-with-no-trace below. HistoryOrderSelect()
   // above (in the deal loop) replaces the order list built by the earlier
   // HistorySelect() with just the selected order, so the history must be
   // re-selected before scanning orders or this loop would only see the last
   // order examined by the deal loop.
   if(!HistorySelect((datetime)((long)TimeCurrent()-PROCESSED_TTL_SECS), TimeCurrent()))
      return false; // selection failed; retry reconciliation on the next redispatch

   int totalOrders = HistoryOrdersTotal();
   for(int i=0;i<totalOrders;i++)
   {
      ulong orderTicket = HistoryOrderGetTicket(i);
      if(orderTicket==0) continue;
      if(!IsOwnMagic((long)HistoryOrderGetInteger(orderTicket, ORDER_MAGIC))) continue;
      if(!CommentMatchesOrderId(HistoryOrderGetString(orderTicket, ORDER_COMMENT), o.orderId)) continue;
      long state = HistoryOrderGetInteger(orderTicket, ORDER_STATE);
      if(state==ORDER_STATE_EXPIRED)       status="EXPIRED";
      else if(state==ORDER_STATE_REJECTED) status="REJECTED";
      else if(state==ORDER_STATE_CANCELED) status="CANCELLED";
      else continue;
      ticket=(string)orderTicket;
      price=0.0;
      digits=-1;
      return true;
   }

   // No trace of this orderId anywhere on the account: it was never placed,
   // so it is safe to finalize it as rejected rather than leaving it stuck.
   status="REJECTED";
   ticket="";
   price=0.0;
   digits=-1;
   return true;
}

//=============================== HTTP / JSON =================================

bool HttpRequest(string method, string url, string headers, string body, string &resp, string &respHeaders, int &statusCode)
{
   char data[];
   if(method=="POST")
   {
      StringToCharArray(body, data, 0, WHOLE_ARRAY, CP_UTF8);
      // CRITICAL: StringToCharArray() with count=WHOLE_ARRAY copies the string's
      // terminating NUL byte into the array as well. WebRequest() sends the raw
      // array contents as the POST body, so without trimming this off, every
      // single POST (status.php, signal.php, etc.) is transmitted with a stray
      // trailing 0x00 byte. PHP's json_decode() treats any trailing non-whitespace
      // byte after the JSON value as a parse error and returns NULL — which is
      // exactly the "Invalid JSON body" HTTP 400 the server was returning for
      // every STATUS_POST call. Drop the terminator so the wire body is pure JSON.
      int sz = ArraySize(data);
      if(sz>0 && data[sz-1]==0)
         ArrayResize(data, sz-1);
   }
   else
      ArrayResize(data, 0);

   if(InpVerboseLogging)
      LogEvent("DEBUG","HTTP_REQUEST","", "method="+method+" url="+url+" bodyBytes="+(string)ArraySize(data));

   char result[];
   ResetLastError();
   statusCode = WebRequest(method, url, headers, InpHttpTimeoutMs, data, result, respHeaders);
   if(statusCode == -1)
   {
      int err = GetLastError();
      string hint = "";
      // err 4014 = ERR_FUNCTION_NOT_ALLOWED. In the Strategy Tester, WebRequest()
      // always returns this error because outbound web requests are never permitted
      // there, regardless of the allow-list — so the allow-list remedy below is
      // guaranteed wrong for backtests. Outside the tester, it means the base URL is
      // not (yet) allow-listed in Tools > Options > Expert Advisors > "Allow
      // WebRequest for listed URL", or the terminal needs a restart/EA re-attach
      // after adding it. Every poll will fail identically until this is fixed, so
      // surface the correct fix directly in the log instead of forcing the operator
      // to look up the MQL5 error code.
      if(err == 4014)
      {
         if(MQLInfoInteger(MQL_TESTER))
            hint = " (WebRequest is not available in the Strategy Tester; this EA requires live web access and cannot be backtested)";
         else
            hint = " (URL not allow-listed: add '"+TrimSlash(InpBaseUrl)+"' in Tools > Options > Expert Advisors > Allow WebRequest for listed URL, then re-attach this EA)";
      }
      LogEvent("ERROR","HTTP_FAIL","", "method="+method+" url="+url+" err="+(string)err+hint+" bodyBytes="+(string)ArraySize(data));
      return false;
   }
   resp = CharArrayToString(result, 0, -1, CP_UTF8);
   if(InpVerboseLogging)
      LogEvent("DEBUG","HTTP_RESPONSE","", "method="+method+" url="+url+" code="+(string)statusCode+" body="+resp);
   return true;
}

string JsonGetString(string obj, string key)
{
   string k="\""+key+"\"";
   int p=StringFind(obj,k);
   if(p<0) return "";
   p=StringFind(obj,":",p);
   if(p<0) return "";
   p++;
   while(p<StringLen(obj) && (StringGetCharacter(obj,p)==' ' || StringGetCharacter(obj,p)=='\n' || StringGetCharacter(obj,p)=='\r' || StringGetCharacter(obj,p)=='\t')) p++;
   if(p>=StringLen(obj) || StringGetCharacter(obj,p)!='"') return "";
   p++;
   int q=p;
   while(q<StringLen(obj))
   {
      int c=StringGetCharacter(obj,q);
      if(c=='"' && StringGetCharacter(obj,q-1)!='\\') break;
      q++;
   }
   if(q<=p) return "";
   return StringSubstr(obj,p,q-p);
}

double JsonGetNumber(string obj, string key, double def=0.0)
{
   string k="\""+key+"\"";
   int p=StringFind(obj,k);
   if(p<0) return def;
   p=StringFind(obj,":",p);
   if(p<0) return def;
   p++;
   while(p<StringLen(obj) && (StringGetCharacter(obj,p)==' ' || StringGetCharacter(obj,p)=='\n' || StringGetCharacter(obj,p)=='\r' || StringGetCharacter(obj,p)=='\t')) p++;
   int q=p;
   while(q<StringLen(obj))
   {
      int c=StringGetCharacter(obj,q);
      if(!((c>='0'&&c<='9') || c=='-' || c=='+' || c=='.' || c=='e' || c=='E')) break;
      q++;
   }
   if(q<=p) return def;
   return StringToDouble(StringSubstr(obj,p,q-p));
}

int JsonGetInt(string obj, string key, int def=0)
{
   return (int)MathRound(JsonGetNumber(obj,key,def));
}

long JsonGetLong(string obj, string key, long def=0)
{
   return (long)MathRound(JsonGetNumber(obj,key,(double)def));
}

bool JsonGetBool(string obj, string key, bool def=false)
{
   string k="\""+key+"\"";
   int p=StringFind(obj,k);
   if(p<0) return def;
   p=StringFind(obj,":",p);
   if(p<0) return def;
   p++;
   while(p<StringLen(obj) && StringGetCharacter(obj,p)==' ') p++;
   if(StringSubstr(obj,p,4)=="true") return true;
   if(StringSubstr(obj,p,5)=="false") return false;
   return def;
}

bool ExtractOrdersArray(string json, string &ordersArray)
{
   int p=StringFind(json,"\"orders\"");
   if(p<0) return false;
   p=StringFind(json,"[",p);
   if(p<0) return false;

   int depth=0, q=p;
   for(; q<StringLen(json); q++)
   {
      int c=StringGetCharacter(json,q);
      if(c=='[') depth++;
      else if(c==']')
      {
         depth--;
         if(depth==0) break;
      }
   }
   if(q<=p) return false;
   ordersArray = StringSubstr(json,p+1,q-p-1);
   return true;
}

int ParseOrders(string json, BridgeOrder &out[])
{
   ArrayResize(out,0);

   int count=JsonGetInt(json,"count",0);
   if(count<=0) return 0;

   string arr;
   if(!ExtractOrdersArray(json,arr)) return 0;

   int i=0, n=StringLen(arr);
   while(i<n)
   {
      while(i<n && StringGetCharacter(arr,i)!='{') i++;
      if(i>=n) break;

      int start=i, depth=0;
      for(; i<n; i++)
      {
         int c=StringGetCharacter(arr,i);
         if(c=='{') depth++;
         else if(c=='}')
         {
            depth--;
            if(depth==0) break;
         }
      }
      if(i>=n) break;

      string obj = StringSubstr(arr,start,i-start+1);
      BridgeOrder o;
      o.orderId   = JsonGetString(obj,"orderId");
      o.symbol    = JsonGetString(obj,"symbol");
      o.brokerSymbolHint = JsonGetString(obj,"brokerSymbolHint");
      o.side      = JsonGetString(obj,"side");
      o.orderType = JsonGetString(obj,"orderType");
      o.entry     = JsonGetNumber(obj,"entry",0.0);
      o.sl        = JsonGetNumber(obj,"sl",0.0);
      o.tp        = JsonGetNumber(obj,"tp",0.0);
      o.lot       = JsonGetNumber(obj,"lot",0.01);
      o.createdAt = JsonGetLong(obj,"createdAt",0);
      o.source       = JsonGetString(obj,"source");
      o.strategyName = JsonGetString(obj,"strategyName");
      o.isOpposite   = JsonGetBool(obj,"isOpposite",false);

      if(o.orderId!="" && o.symbol!="" && o.orderType!="" && o.lot>0)
      {
         int sz=ArraySize(out);
         ArrayResize(out,sz+1);
         out[sz]=o;
      }
      i++;
   }

   return ArraySize(out);
}

//=========================== Status callback =================================

// Returns true only once the server has confirmed it actually applied the
// update (HTTP 200 *and* applied>0 in the response body — status.php also
// returns 200 with applied:0 for a missing orderId or a refused lifecycle
// transition), so callers that must not silently lose a report (e.g.
// closed-position outcomes) can persist/retry on failure instead of
// treating a logged warning as sufficient.
//
// On failure, `outIgnoredReason` is populated with the server's explicit
// lifecycle-refusal reason (e.g. "order already finalized; status update
// ignored to prevent lifecycle revert") when the response carried one, and
// left empty for every transient failure (network error, non-200, or an
// applied:0 response with no explicit reason, such as a missing orderId) —
// callers use this to tell a permanent refusal apart from something worth
// retrying.
bool PostStatus(string orderId, string status, string brokerTicket, string message, double filledPrice, int digits, string extraJson, string &outIgnoredReason)
{
   outIgnoredReason="";
   int fmtDigits = (digits>=0) ? digits : _Digits;
   string base = TrimSlash(InpBaseUrl);
   string url  = base + "/api/mt5/status.php";
   string headers =
      "Content-Type: application/json\r\n"
      "X-MT5-BRIDGE-KEY: " + InpBridgeKey + "\r\n";

   string body = "{"
      "\"bridge_key\":\""+JsonEscape(InpBridgeKey)+"\","
      "\"orderId\":\""+JsonEscape(orderId)+"\","
      "\"status\":\""+JsonEscape(status)+"\","
      "\"brokerTicket\":\""+JsonEscape(brokerTicket)+"\","
      "\"message\":\""+JsonEscape(message)+"\","
      "\"terminal\":\""+JsonEscape(InpTerminalId)+"\","
      + (StringLen(extraJson)>0 ? extraJson+"," : "") +
      "\"filledPrice\":"+DoubleToString(filledPrice,fmtDigits)+"}";

   // Diagnostics requirement: always log the outgoing request metadata (never the body, which carries the bridge key) for a
   // status callback, tagged with the endpoint URL and signal id, *before*
   // transmission — so a server-side "Invalid JSON body" (or any other 4xx)
   // can be correlated against what was actually sent by endpoint, status, and byte count.
   uchar bodyBytesArr[];
   int bodyByteCount = StringToCharArray(body, bodyBytesArr, 0, -1, CP_UTF8) - 1; // exclude the NUL terminator
   LogEvent("DEBUG","STATUS_POST_REQUEST",orderId,"endpoint="+url+" status="+status+" bodyBytes="+(string)bodyByteCount);

   string resp, respHeaders;
   int code=-1;
   if(!HttpRequest("POST",url,headers,body,resp,respHeaders,code))
   {
      LogEvent("ERROR","STATUS_POST_FAIL",orderId,"could not reach "+url+", status="+status);
      return false;
   }

   if(code!=200)
   {
      LogEvent("ERROR","STATUS_POST_HTTP",orderId,"endpoint="+url+" HTTP "+(string)code+" responseBody="+resp+" bodyBytes="+(string)bodyByteCount);
      return false;
   }

   // HTTP 200 alone does not confirm the server actually stored the
   // outcome: status.php also returns 200 with applied:0 for an unknown
   // orderId or a refused lifecycle transition. Require the
   // application-level acknowledgement before treating this as delivered,
   // so callers keep retrying otherwise-silent failures.
   int applied = JsonGetInt(resp,"applied",0);
   if(applied<=0)
   {
      // status.php reports an explicit lifecycle refusal (e.g. this order
      // is already EXPIRED/CANCELLED and will never accept a later FILLED
      // outcome) via ignoredRevertAttempts[].reason. Surface that reason so
      // callers can stop retrying a report the server will never apply,
      // instead of reposting it forever.
      outIgnoredReason = JsonGetString(resp,"reason");
      LogEvent("ERROR","STATUS_POST_NOT_APPLIED",orderId,"endpoint="+url+" status="+status+" responseBody="+resp);
      return false;
   }

   LogEvent("INFO","STATUS_POST_OK",orderId,"endpoint="+url+" status="+status+" ticket="+brokerTicket+" responseBody="+resp);
   return true;
}

// Convenience wrapper for the many callers that don't need to distinguish a
// permanent lifecycle refusal from a transient failure.
bool PostStatus(string orderId, string status, string brokerTicket, string message, double filledPrice=0.0, int digits=-1, string extraJson="")
{
   string ignoredReason;
   return PostStatus(orderId,status,brokerTicket,message,filledPrice,digits,extraJson,ignoredReason);
}

//============================ Risk / validation ===============================

//--------------------------- Symbol resolution --------------------------------
// Cache of resolved symbols so repeated signals for the same code don't
// re-scan the full MarketWatch / re-log the resolution attempts every time.
string g_symbolResolveFrom[];
string g_symbolResolveTo[];

string NormalizeSymbolForMatch(string s)
{
   string out = s;
   StringToUpper(out);
   StringReplace(out, " ", "");
   StringReplace(out, "_", "");
   StringReplace(out, "-", "");
   StringReplace(out, ".", "");
   StringReplace(out, "#", "");
   return out;
}

// Looser key used for hint matching: also ignores the "INDEX" word and
// "(1s)" style punctuation so "Volatility 75 (1s) Index" matches a broker's
// "Volatility 75 (1s)" / "Volatility 75 1s" and so on. Never drops "1S",
// so "Volatility 75" and "Volatility 75 (1s)" stay distinct.
string NormalizeSymbolLoose(string s)
{
   string out = NormalizeSymbolForMatch(s);
   StringReplace(out, "(", "");
   StringReplace(out, ")", "");
   StringReplace(out, "INDEX", "");
   return out;
}

// Looks up "code=brokerSymbol" pairs from InpSymbolAliasMap (";"-separated).
// Returns "" if no alias is configured for the requested code.
string LookupSymbolAlias(string requested)
{
   if(InpSymbolAliasMap=="") return "";
   string pairs[];
   int n = StringSplit(InpSymbolAliasMap, StringGetCharacter(";",0), pairs);
   for(int i=0;i<n;i++)
   {
      string pair = pairs[i];
      StringTrimLeft(pair); StringTrimRight(pair);
      if(pair=="") continue;
      int eq = StringFind(pair,"=");
      if(eq<=0) continue;
      string key = StringSubstr(pair,0,eq);
      string val = StringSubstr(pair,eq+1);
      StringTrimLeft(key); StringTrimRight(key);
      StringTrimLeft(val); StringTrimRight(val);
      if(val!="" && StringCompare(key,requested,false)==0) return val;
   }
   return "";
}

int g_symbolResolveCacheSize = 0;

bool SymbolResolveCacheGet(string requested, string &resolved)
{
   for(int i=0;i<g_symbolResolveCacheSize;i++)
   {
      if(g_symbolResolveFrom[i]==requested) { resolved=g_symbolResolveTo[i]; return true; }
   }
   return false;
}

void SymbolResolveCachePut(string requested, string resolved)
{
   int sz=ArraySize(g_symbolResolveFrom);
   if(g_symbolResolveCacheSize>=sz)
   {
      ArrayResize(g_symbolResolveFrom, sz+16);
      ArrayResize(g_symbolResolveTo, sz+16);
   }
   g_symbolResolveFrom[g_symbolResolveCacheSize]=requested;
   g_symbolResolveTo[g_symbolResolveCacheSize]=resolved;
   g_symbolResolveCacheSize++;
}

/**
 * Resolves the symbol code carried on an incoming signal (e.g. the
 * TradingView/indicator shorthand "stpRNG5") to a broker/MarketWatch symbol
 * name that SymbolSelect() actually accepts, instead of failing outright with
 * "Symbol not found/selectable". Tries, in order, and logs every attempt:
 *   1. Exact match (already a valid broker symbol — the common case).
 *   2. Server-supplied brokerSymbolHint (from MT5_SYMBOL_MAP on the server).
 *   3. Manually configured InpSymbolAliasMap override.
 *   4. Configured broker suffix candidates appended to the raw code
 *      (e.g. "EURUSD" + "m" => "EURUSDm").
 *   5. Case/punctuation-insensitive scan of the full available symbol list
 *      (Market Watch + all symbols the terminal knows about).
 * Successful non-exact resolutions are cached so this only runs once per
 * unique requested code per EA session.
 */
bool ResolveBrokerSymbol(string requested, string brokerSymbolHint, string orderId, string &resolved)
{
   if(requested=="")
   {
      resolved="";
      return false;
   }

   if(SymbolResolveCacheGet(requested, resolved))
      return resolved!="";

   // 1. Exact match
   if(SymbolSelect(requested,true))
   {
      LogEvent("INFO","SYMBOL_RESOLVE",orderId,"requested="+requested+" mapped="+requested+" method=exact");
      SymbolResolveCachePut(requested, requested);
      resolved=requested;
      return true;
   }
   LogEvent("WARN","SYMBOL_RESOLVE",orderId,"requested="+requested+" exact match not selectable, attempting resolution");

   // 2. Server-supplied hint
   if(brokerSymbolHint!="" && brokerSymbolHint!=requested)
   {
      if(SymbolSelect(brokerSymbolHint,true))
      {
         LogEvent("INFO","SYMBOL_RESOLVE",orderId,"requested="+requested+" mapped="+brokerSymbolHint+" method=serverHint");
         SymbolResolveCachePut(requested, brokerSymbolHint);
         resolved=brokerSymbolHint;
         return true;
      }
      LogEvent("WARN","SYMBOL_RESOLVE",orderId,"requested="+requested+" serverHint="+brokerSymbolHint+" not selectable");
   }

   // Some brokers name Step Index 100 "Step Index 100" instead of plain "Step Index"
   if(brokerSymbolHint=="Step Index" && SymbolSelect("Step Index 100",true))
   {
      LogEvent("INFO","SYMBOL_RESOLVE",orderId,"requested="+requested+" mapped=Step Index 100 method=stepIndex100Fallback");
      SymbolResolveCachePut(requested, "Step Index 100");
      resolved="Step Index 100";
      return true;
   }

   // 3. Manual alias map
   string alias = LookupSymbolAlias(requested);
   if(alias!="" && SymbolSelect(alias,true))
   {
      LogEvent("INFO","SYMBOL_RESOLVE",orderId,"requested="+requested+" mapped="+alias+" method=aliasMap");
      SymbolResolveCachePut(requested, alias);
      resolved=alias;
      return true;
   }
   if(alias!="")
      LogEvent("WARN","SYMBOL_RESOLVE",orderId,"requested="+requested+" alias="+alias+" not selectable");

   // 4. Suffix candidates
   if(InpSymbolSuffixCandidates!="")
   {
      string suffixes[];
      int sn = StringSplit(InpSymbolSuffixCandidates, StringGetCharacter(",",0), suffixes);
      for(int i=0;i<sn;i++)
      {
         string suf = suffixes[i];
         StringTrimLeft(suf); StringTrimRight(suf);
         if(suf=="") continue;
         string candidate = requested+suf;
         if(SymbolSelect(candidate,true))
         {
            LogEvent("INFO","SYMBOL_RESOLVE",orderId,"requested="+requested+" mapped="+candidate+" method=suffix("+suf+")");
            SymbolResolveCachePut(requested, candidate);
            resolved=candidate;
            return true;
         }
      }
   }

   // 5. Normalized fuzzy scan across every symbol the terminal knows about
   string normReq = NormalizeSymbolForMatch(requested);
   int total = SymbolsTotal(false);
   for(int i=0;i<total;i++)
   {
      string name = SymbolName(i,false);
      if(NormalizeSymbolForMatch(name)==normReq && SymbolSelect(name,true))
      {
         LogEvent("INFO","SYMBOL_RESOLVE",orderId,"requested="+requested+" mapped="+name+" method=fuzzyScan");
         SymbolResolveCachePut(requested, name);
         resolved=name;
         return true;
      }
   }

   // 6. Loose scan using the server hint (ignores "Index" / parentheses)
   if(brokerSymbolHint!="")
   {
      string looseHint = NormalizeSymbolLoose(brokerSymbolHint);
      for(int i=0;i<total;i++)
      {
         string name = SymbolName(i,false);
         if(NormalizeSymbolLoose(name)==looseHint && SymbolSelect(name,true))
         {
            LogEvent("INFO","SYMBOL_RESOLVE",orderId,"requested="+requested+" mapped="+name+" method=looseHintScan");
            SymbolResolveCachePut(requested, name);
            resolved=name;
            return true;
         }
      }
   }

   LogEvent("ERROR","SYMBOL_RESOLVE_FAIL",orderId,"requested="+requested+" no broker symbol could be resolved (hint="+brokerSymbolHint+", alias="+alias+")");
   resolved="";
   return false;
}

// Returns true if symbol is selected and currently tradable.
bool ValidateSymbolTradable(string symbol, string &reason)
{
   if(!SymbolSelect(symbol,true))
   {
      reason = "Symbol not found/selectable: "+symbol;
      return false;
   }
   long tradeMode = SymbolInfoInteger(symbol, SYMBOL_TRADE_MODE);
   if(tradeMode == SYMBOL_TRADE_MODE_DISABLED)
   {
      reason = "Symbol trading disabled by broker: "+symbol;
      return false;
   }
   return true;
}

double NormalizeLotForSymbol(string symbol, double lot)
{
   double vmin  = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
   double vmax  = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX);
   double vstep = SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP);
   if(vstep>0) lot = MathFloor(lot/vstep + 1e-9)*vstep;
   if(vmin>0 && lot<vmin) lot = vmin;
   if(vmax>0 && lot>vmax) lot = vmax;
   int vd = 2;
   if(vstep>0 && vstep<0.01) vd = 3;
   if(vstep>0 && vstep<0.001) vd = 4;
   return NormalizeDouble(lot, vd);
}

ENUM_ORDER_TYPE_FILLING PickFilling(string symbol)
{
   long fm = SymbolInfoInteger(symbol, SYMBOL_FILLING_MODE);
   if((fm & SYMBOL_FILLING_FOK)!=0) return ORDER_FILLING_FOK;
   if((fm & SYMBOL_FILLING_IOC)!=0) return ORDER_FILLING_IOC;
   return ORDER_FILLING_RETURN;
}

bool ValidateSpread(string symbol, double &spreadPointsOut, string &reason)
{
   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick))
   {
      reason = "No tick data for "+symbol;
      return false;
   }
   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(point<=0) point = _Point;
   spreadPointsOut = (tick.ask - tick.bid) / point;
   // The fixed point cap is meaningful only for FX; synthetic indices (Volatility,
   // Boom/Crash, ...) quote spreads in hundreds/thousands of points.
   long calcMode = SymbolInfoInteger(symbol, SYMBOL_TRADE_CALC_MODE);
   bool isFx = (calcMode==SYMBOL_CALC_MODE_FOREX || calcMode==SYMBOL_CALC_MODE_FOREX_NO_LEVERAGE);
   if(isFx && InpMaxSpreadPoints>0 && spreadPointsOut > InpMaxSpreadPoints)
   {
      reason = "Spread "+DoubleToString(spreadPointsOut,1)+" pts exceeds max "+(string)InpMaxSpreadPoints;
      return false;
   }
   return true;
}

bool ValidateSession(string &reason)
{
   if(!InpUseSessionFilter) return true;
   MqlDateTime dt;
   TimeToStruct(TimeGMT(), dt);
   int h = dt.hour;
   bool ok;
   if(InpSessionStartHour <= InpSessionEndHour)
      ok = (h >= InpSessionStartHour && h <= InpSessionEndHour);
   else // wraps midnight
      ok = (h >= InpSessionStartHour || h <= InpSessionEndHour);
   if(!ok) reason = "Outside configured trading session (hour="+(string)h+" GMT)";
   return ok;
}

// A market signal carries the price the strategy saw at decision time. If the
// live quote has moved far from it the trade no longer has the planned
// risk/reward (the SL/TP are anchored to the signal entry) and the backtest
// assumption of "fill ~ signal entry" is violated — skip rather than chase.
bool ValidateEntryDrift(const BridgeOrder &o, double execPrice, string &reason)
{
   if(InpMaxEntryDriftPct<=0 || o.entry<=0 || execPrice<=0) return true;
   double driftPct = MathAbs(execPrice - o.entry) / o.entry * 100.0;
   if(driftPct > InpMaxEntryDriftPct)
   {
      int d = (int)SymbolInfoInteger(o.symbol, SYMBOL_DIGITS);
      reason = "Entry drift "+DoubleToString(driftPct,3)+"% > "+DoubleToString(InpMaxEntryDriftPct,3)+
               "% (signal entry="+DoubleToString(o.entry,d)+" live="+DoubleToString(execPrice,d)+")";
      return false;
   }
   return true;
}

bool ValidateNotStale(const BridgeOrder &o, string &reason)
{
   if(o.createdAt<=0 || InpMaxSignalAgeSecs<=0) return true; // no timestamp or filter disabled
   long ageSecs = (long)TimeGMT() - o.createdAt;
   if(ageSecs > InpMaxSignalAgeSecs)
   {
      reason = "Signal is stale, age="+(string)ageSecs+"s > "+(string)InpMaxSignalAgeSecs+"s";
      return false;
   }
   return true;
}

// Counts current positions/pending orders for symbol (and total exposure/comment match).
void ScanOpenState(string symbol, string orderId,
                    int &countSameSymbol, double &totalExposureLots,
                    bool &hasBuy, bool &hasSell, bool &alreadyPlaced, bool &alreadyPlacedPending)
{
   countSameSymbol = 0;
   totalExposureLots = 0.0;
   hasBuy = false;
   hasSell = false;
   alreadyPlaced = false;
   alreadyPlacedPending = false;

   for(int i=0;i<PositionsTotal();i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket==0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(!IsOwnMagic((long)PositionGetInteger(POSITION_MAGIC))) continue;

      string posSymbol = PositionGetString(POSITION_SYMBOL);
      double vol = PositionGetDouble(POSITION_VOLUME);
      totalExposureLots += vol;

      if(posSymbol==symbol)
      {
         countSameSymbol++;
         long type = PositionGetInteger(POSITION_TYPE);
         if(type==POSITION_TYPE_BUY) hasBuy = true;
         if(type==POSITION_TYPE_SELL) hasSell = true;
         if(CommentMatchesOrderId(PositionGetString(POSITION_COMMENT), orderId)) alreadyPlaced = true;
      }
   }

   for(int i=0;i<OrdersTotal();i++)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket==0) continue;
      if(!OrderSelect(ticket)) continue;
      if(!IsOwnMagic((long)OrderGetInteger(ORDER_MAGIC))) continue;

      string ordSymbol = OrderGetString(ORDER_SYMBOL);
      double vol = OrderGetDouble(ORDER_VOLUME_CURRENT);
      totalExposureLots += vol;

      if(ordSymbol==symbol)
      {
         countSameSymbol++;
         long type = OrderGetInteger(ORDER_TYPE);
         if(type==ORDER_TYPE_BUY_LIMIT || type==ORDER_TYPE_BUY_STOP) hasBuy = true;
         if(type==ORDER_TYPE_SELL_LIMIT || type==ORDER_TYPE_SELL_STOP) hasSell = true;
         if(CommentMatchesOrderId(OrderGetString(ORDER_COMMENT), orderId))
         {
            alreadyPlaced = true;
            alreadyPlacedPending = true;
         }
      }
   }
}

bool ValidateStopLevels(string symbol, double entryPrice, double sl, double tp, string side, string &reason)
{
   long stopLevelPts = SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL);
   long freezeLevelPts = SymbolInfoInteger(symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(point<=0) point=_Point;
   double minDist = MathMax(stopLevelPts, freezeLevelPts) * point;
   if(minDist<=0) return true;

   if(sl>0 && MathAbs(entryPrice-sl) < minDist)
   {
      reason = "SL distance below broker minimum stop level ("+(string)stopLevelPts+" pts)";
      return false;
   }
   if(tp>0 && MathAbs(tp-entryPrice) < minDist)
   {
      reason = "TP distance below broker minimum stop level ("+(string)stopLevelPts+" pts)";
      return false;
   }
   return true;
}

bool ValidateMargin(string symbol, string side, double lot, double price, string &reason)
{
   ENUM_ORDER_TYPE ot = (side=="BUY") ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   double marginRequired = 0.0;
   if(!OrderCalcMargin(ot, symbol, lot, price, marginRequired))
   {
      reason = "OrderCalcMargin failed err="+(string)GetLastError();
      return false;
   }
   double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   double required = marginRequired * (1.0 + InpMarginBufferPct/100.0);
   if(required > freeMargin)
   {
      reason = "Insufficient free margin: need~"+DoubleToString(required,2)+" have="+DoubleToString(freeMargin,2);
      return false;
   }
   return true;
}

//------------------------------ Auto break-even -------------------------------

// Moves a position's stop loss to break-even (entry price plus an optional
// lock-in offset) once its unrealized profit reaches InpBreakEvenTriggerPoints,
// so a subsequent reversal cannot turn a winning trade into a loss. When
// InpBreakEvenStepEnable is on, the locked-in profit keeps advancing in
// InpBreakEvenStepPoints increments the deeper the trade goes into profit
// (a staircase trail), always staying InpBreakEvenStepPoints behind the
// current unrealized profit so it never gets stopped out on a single tick's
// pullback. Re-derives "already armed"/"current step" directly from the
// broker's current SL on every call instead of persisting a flag, matching
// this EA's broker-state-is-truth pattern, so it is safe across restarts and
// never loosens an SL a user tightened further.
void ManageBreakEven()
{
   if(!InpBreakEvenEnable) return;

   for(int i=0;i<PositionsTotal();i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket==0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(!IsOwnMagic((long)PositionGetInteger(POSITION_MAGIC))) continue;

      string symbol = PositionGetString(POSITION_SYMBOL);
      double point  = SymbolInfoDouble(symbol, SYMBOL_POINT);
      if(point<=0) point = _Point;
      int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);

      long   type       = PositionGetInteger(POSITION_TYPE);
      double entryPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double curSl      = PositionGetDouble(POSITION_SL);
      double curTp      = PositionGetDouble(POSITION_TP);

      MqlTick tick;
      if(!SymbolInfoTick(symbol, tick)) continue;

      bool   isBuy     = (type==POSITION_TYPE_BUY);
      double curPrice  = isBuy ? tick.bid : tick.ask;
      double profitPts = isBuy ? (curPrice-entryPrice)/point : (entryPrice-curPrice)/point;

      if(profitPts < InpBreakEvenTriggerPoints) continue;

      // Base lock-in is the configured break-even offset. If step trailing is
      // enabled, add one InpBreakEvenStepLockPoints increment for every full
      // InpBreakEvenStepPoints of profit earned beyond the trigger, so deeper
      // profit progressively raises (buy) / lowers (sell) the protected SL.
      double lockPts = InpBreakEvenLockPoints;
      if(InpBreakEvenStepEnable && InpBreakEvenStepPoints>0)
      {
         double profitBeyondTrigger = profitPts - InpBreakEvenTriggerPoints;
         int steps = (int)MathFloor(profitBeyondTrigger / InpBreakEvenStepPoints);
         if(steps>0) lockPts += steps * InpBreakEvenStepLockPoints;

         // Never lock in more than the trade has actually earned; always leave
         // at least one step's worth of buffer behind the live profit so a
         // normal tick-to-tick pullback cannot immediately trigger the stop.
         double maxLockPts = profitPts - InpBreakEvenStepPoints;
         if(lockPts > maxLockPts) lockPts = maxLockPts;
         if(lockPts < InpBreakEvenLockPoints) lockPts = InpBreakEvenLockPoints;
      }

      double targetSl = isBuy ? entryPrice + lockPts*point
                               : entryPrice - lockPts*point;
      targetSl = NormalizeDouble(targetSl, digits);

      // Already at or better than the break-even target -> nothing to do.
      bool alreadyAtOrBetter = isBuy ? (curSl>0 && curSl>=targetSl)
                                     : (curSl>0 && curSl<=targetSl);
      if(alreadyAtOrBetter) continue;

      // Respect the broker's minimum stop distance from the current market
      // price; if too close, skip and retry on the next pass once price/time
      // allows a valid modify.
      long   stopLevelPts   = SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL);
      long   freezeLevelPts = SymbolInfoInteger(symbol, SYMBOL_TRADE_FREEZE_LEVEL);
      double minDist        = MathMax(stopLevelPts, freezeLevelPts) * point;
      double distToPrice    = isBuy ? (curPrice-targetSl) : (targetSl-curPrice);
      if(minDist>0 && distToPrice < minDist) continue;

      MqlTradeRequest req;
      MqlTradeResult  res;
      ZeroMemory(req);
      ZeroMemory(res);
      req.action   = TRADE_ACTION_SLTP;
      req.position = ticket;
      req.symbol   = symbol;
      req.sl       = targetSl;
      req.tp       = curTp;

      string comment = PositionGetString(POSITION_COMMENT);
      bool ok = OrderSend(req,res);
      if(ok && (res.retcode==TRADE_RETCODE_DONE || res.retcode==TRADE_RETCODE_PLACED))
      {
         LogEvent("INFO","BREAK_EVEN_SET",comment,
                  "ticket=#"+(string)ticket+" symbol="+symbol+" entry="+DoubleToString(entryPrice,digits)+
                  " newSL="+DoubleToString(targetSl,digits)+" lockPts="+DoubleToString(lockPts,1)+
                  " profitPts="+DoubleToString(profitPts,1));
      }
      else
      {
         LogEvent("WARN","BREAK_EVEN_FAIL",comment,
                  "ticket=#"+(string)ticket+" symbol="+symbol+" retcode="+(string)res.retcode+" comment="+res.comment);
      }
   }
}

//------------------------------ Daily loss halt --------------------------------

string DailyStateFileName()
{
   return "ITGuruMt5Bridge_dailystate_"+InpTerminalId+".csv";
}

// Persist the UTC day boundary, start-of-day equity, and halt flag so an EA
// restart during the same UTC day does not reset the loss baseline or clear
// an active halt (the "remainder of the trading day" safeguard).
void SaveDailyState()
{
   int fh = FileOpen(DailyStateFileName(), FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
   if(fh==INVALID_HANDLE) return;
   FileWrite(fh, (string)(long)g_dayStart+","+DoubleToString(g_dayStartEquity,2)+","+(string)(g_dailyLossHalted?1:0));
   FileClose(fh);
}

void LoadDailyState()
{
   int fh = FileOpen(DailyStateFileName(), FILE_READ|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
   if(fh==INVALID_HANDLE) return;
   if(!FileIsEnding(fh))
   {
      string line = FileReadString(fh);
      string parts[];
      int cnt = StringSplit(line, ',', parts);
      if(cnt>=3)
      {
         g_dayStart        = (datetime)StringToInteger(parts[0]);
         g_dayStartEquity  = StringToDouble(parts[1]);
         g_dailyLossHalted = (StringToInteger(parts[2])!=0);
      }
   }
   FileClose(fh);
}

void RecomputeHaltState()
{
   g_tradingHalted = g_dailyLossHalted || g_serverHalted;
   if(g_dailyLossHalted)
      g_haltReason = "Daily loss limit reached";
   else if(g_serverHalted)
      g_haltReason = (g_serverHaltReason!="") ? g_serverHaltReason : "Halted by server";
   else
      g_haltReason = "";
}

void ResetDailyTrackingIfNeeded()
{
   MqlDateTime dt;
   TimeToStruct(TimeGMT(), dt);
   dt.hour=0; dt.min=0; dt.sec=0;
   datetime todayStart = StructToTime(dt);
   if(g_dayStart != todayStart)
   {
      // AccountInfoDouble(ACCOUNT_EQUITY) can transiently report 0 while the
      // terminal is still reconnecting/resyncing with the trade server. Don't
      // baseline the day on a bad reading — retry on the next tick instead,
      // otherwise CheckDailyLossHalt() would return early (line 647) and
      // daily-loss protection would remain disabled for that day.
      double equityNow = AccountInfoDouble(ACCOUNT_EQUITY);
      if(!TerminalInfoInteger(TERMINAL_CONNECTED) || equityNow<=0) return;

      g_dayStart = todayStart;
      g_dayStartEquity = equityNow;
      if(g_dailyLossHalted)
      {
         g_dailyLossHalted = false;
         RecomputeHaltState();
         LogEvent("INFO","DAILY_RESET","","New trading day, halt cleared, start equity="+DoubleToString(g_dayStartEquity,2));
      }
      SaveDailyState();
   }
}

datetime g_lastDailyLossLogAt = 0;

// Effective daily loss limit %: prefers the admin-configured value relayed by
// the server (risk_settings, via pull.php's "dailyLossLimitPct" field) so an
// operator can retune this without recompiling/redeploying the EA. Falls back
// to the compiled-in InpDailyLossLimitPct input if the server hasn't supplied
// a value yet (e.g. before the first successful poll) or sends an invalid one.
double EffectiveDailyLossLimitPct()
{
   if(g_serverDailyLossLimitPct > 0) return g_serverDailyLossLimitPct;
   return InpDailyLossLimitPct;
}

void CheckDailyLossHalt()
{
   double limitPct = EffectiveDailyLossLimitPct();
   if(limitPct<=0 || g_dayStartEquity<=0) return;
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   // A transient ACCOUNT_EQUITY==0 (or disconnected terminal) reading is a
   // broker-sync glitch, not a real loss — skip the loss calculation to avoid
   // a false daily-loss halt on this transient bad reading (see POLL_FAIL/reconnect
   // cycles that can momentarily zero out account data).
   if(equity<=0 || !TerminalInfoInteger(TERMINAL_CONNECTED)) return;
   double lossPct = (g_dayStartEquity - equity) / g_dayStartEquity * 100.0;

   // Throttled visibility log (every 60s) so the daily-loss baseline/inputs can
   // be audited even when the limit is never breached. Uses real account
   // equity only — never derived from signal counts or rejected/unfilled
   // orders, so a string of EA-side rejections cannot move this number.
   datetime nowT = TimeCurrent();
   if(nowT - g_lastDailyLossLogAt >= 60)
   {
      g_lastDailyLossLogAt = nowT;
      LogEvent("INFO","DAILY_LOSS_CHECK","",
               "dayStartEquity="+DoubleToString(g_dayStartEquity,2)+
               " equity="+DoubleToString(equity,2)+
               " loss%="+DoubleToString(lossPct,2)+
               " limit%="+DoubleToString(limitPct,2)+
               " limitSource="+(g_serverDailyLossLimitPct>0?"server(admin)":"local(input)")+
               " halted="+(string)g_dailyLossHalted);
   }

   if(lossPct >= limitPct && !g_dailyLossHalted)
   {
      g_dailyLossHalted = true;
      RecomputeHaltState();
      SaveDailyState();
      LogEvent("ERROR","DAILY_LOSS_HALT","","loss%="+DoubleToString(lossPct,2)+" limit%="+DoubleToString(limitPct,2));
      Alert("ITGuruMt5Bridge: Daily loss limit reached ("+DoubleToString(lossPct,2)+"%). New trades halted.");
      SendNotification("ITGuruMt5Bridge: Daily loss limit reached. Trading halted.");
   }
}

//=============================== Execution ====================================

// Retriable broker return codes worth a bounded retry.
bool IsRetriableRetcode(uint retcode)
{
   return retcode==TRADE_RETCODE_REQUOTE
       || retcode==TRADE_RETCODE_PRICE_CHANGED
       || retcode==TRADE_RETCODE_PRICE_OFF
       || retcode==TRADE_RETCODE_TIMEOUT
       || retcode==TRADE_RETCODE_CONNECTION
       || retcode==TRADE_RETCODE_TRADE_DISABLED
       || retcode==10004; /*REQUOTE legacy; trade-context-busy is read via GetLastError(), not retcode*/
}

bool ConfirmExecution(const MqlTradeResult &res, string &confirmNote)
{
   if(res.deal>0 && HistoryDealSelect(res.deal))
   {
      confirmNote = "Deal confirmed in history #"+(string)res.deal;
      return true;
   }
   if(res.order>0 && PositionSelectByTicket(res.order))
   {
      confirmNote = "Position confirmed ticket=#"+(string)res.order;
      return true;
   }
   if(res.order>0 && OrderSelect(res.order))
   {
      confirmNote = "Pending order confirmed ticket=#"+(string)res.order;
      return true;
   }
   confirmNote = "Could not independently confirm execution (relying on retcode)";
   return false;
}

bool SendTrade(BridgeOrder &o)
{
   g_statSignalsReceived++;
   LogEvent("INFO","SIGNAL_RECEIVED",o.orderId,
            o.symbol+" "+o.side+" "+o.orderType+" lot="+DoubleToString(o.lot,2)+
            " entry="+DoubleToString(o.entry,_Digits)+" sl="+DoubleToString(o.sl,_Digits)+" tp="+DoubleToString(o.tp,_Digits));

   // Resolve the signal's symbol code to a broker/MarketWatch symbol name
   // before any downstream use (duplicate/chart checks, validation, order
   // placement). o.symbol is overwritten in place with the resolved name so
   // every subsequent step — including PostStatus messages — operates on a
   // symbol the terminal actually recognizes. The original requested code is
   // preserved in `requestedSymbol` for diagnostics.
   string requestedSymbol = o.symbol;
   string resolvedSymbol = "";
   bool symbolResolved = ResolveBrokerSymbol(requestedSymbol, o.brokerSymbolHint, o.orderId, resolvedSymbol);
   if(symbolResolved)
      o.symbol = resolvedSymbol;
   LogEvent("INFO","SIGNAL_STATE",o.orderId,"lifecycle=RECEIVED requestedSymbol="+requestedSymbol+" mappedSymbol="+(symbolResolved?resolvedSymbol:"(unresolved)"));

   if(IsDuplicateSignal(o.orderId))
   {
      g_statSignalsDuplicate++;
      // The server only stops redispatching an order once it has recorded a
      // final status for it. If our earlier PostStatus() call never reached
      // (or was never persisted by) the server — a transient HTTP failure —
      // the server keeps redispatching this SAME orderId forever, and without
      // this resync it would be silently dropped every time: "duplicates
      // ignored" growing in lockstep with "signals received" while no trade
      // (or rejection) is ever finalized on the server. Re-send our last
      // known status so the server can finalize it and stop redispatching.
      string dupStatus="", dupTicket="";
      double dupPrice=0.0; int dupDigits=-1;
      if(GetProcessedStatus(o.orderId, dupStatus, dupTicket, dupPrice, dupDigits))
      {
         LogEvent("WARN","SIGNAL_DUPLICATE",o.orderId,"already processed as "+dupStatus+"; resyncing status to server");
         PostStatus(o.orderId, dupStatus, dupTicket, "Resynced (duplicate signal redelivered)", dupPrice, dupDigits);
      }
      else if(ReconcileLegacyStatus(o, dupStatus, dupTicket, dupPrice, dupDigits))
      {
         // Legacy entry with no stored status: derive and persist the real
         // outcome from broker state instead of ignoring the redispatch.
         LogEvent("WARN","SIGNAL_DUPLICATE",o.orderId,"legacy entry missing status; reconciled as "+dupStatus+" from broker state");
         MarkProcessed(o.orderId, dupStatus, dupTicket, dupPrice, dupDigits);
         PostStatus(o.orderId, dupStatus, dupTicket, "Resynced (reconciled from broker history/open state)", dupPrice, dupDigits);
      }
      else
      {
         LogEvent("WARN","SIGNAL_DUPLICATE",o.orderId,"already processed, ignoring");
      }
      return false;
   }

   if(g_tradingHalted)
   {
      g_statSignalsRejected++;
      LogEvent("WARN","SIGNAL_REJECTED",o.orderId,"trading halted: "+g_haltReason);
      PostStatus(o.orderId,"REJECTED","", "Trading halted: "+g_haltReason, 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   if(InpOnlyChartSymbol && o.symbol != _Symbol)
      return false; // not for this chart/terminal instance; leave for correct terminal

   string reason;

   if(!ValidateSymbolTradable(o.symbol, reason))
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,reason);
      PostStatus(o.orderId,"REJECTED","", reason, 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   if(o.side!="BUY" && o.side!="SELL")
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,"invalid side: "+o.side);
      PostStatus(o.orderId,"REJECTED","", "Invalid signal direction", 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   if(!ValidateNotStale(o, reason))
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,reason);
      PostStatus(o.orderId,"EXPIRED","", reason, 0.0);
      MarkProcessed(o.orderId, "EXPIRED", "");
      return false;
   }

   if(!ValidateSession(reason))
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,reason);
      PostStatus(o.orderId,"REJECTED","", reason, 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   double spreadPts=0;
   if(!ValidateSpread(o.symbol, spreadPts, reason))
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,reason);
      PostStatus(o.orderId,"REJECTED","", reason, 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   double lot = MathMin(o.lot, InpMaxLotSize);
   if(lot>0) lot = NormalizeLotForSymbol(o.symbol, lot);
   if(lot<=0)
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,"lot size invalid after capping");
      PostStatus(o.orderId,"REJECTED","", "Lot size invalid", 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   int countSameSymbol; double totalExposure; bool hasBuy, hasSell, alreadyPlaced, alreadyPlacedPending;
   ScanOpenState(o.symbol, o.orderId, countSameSymbol, totalExposure, hasBuy, hasSell, alreadyPlaced, alreadyPlacedPending);

   if(alreadyPlaced)
   {
      // Idempotency guard: an order tagged with this orderId already exists on
      // the account (e.g. a prior send succeeded but the HTTP confirmation was
      // lost before a retry). Do not place a second order.
      if(alreadyPlacedPending)
      {
         g_statSignalsPending++;
         LogEvent("WARN","DUPLICATE_GUARD",o.orderId,"matching pending order already exists on account; skipping resend");
         PostStatus(o.orderId,"RECEIVED","", "Already placed on account as a pending order (idempotent skip)", 0.0);
         MarkProcessed(o.orderId, "RECEIVED", "");
      }
      else
      {
         g_statSignalsFilled++;
         LogEvent("WARN","DUPLICATE_GUARD",o.orderId,"matching ticket already exists on account; skipping resend");
         PostStatus(o.orderId,"FILLED","", "Already placed on account (idempotent skip)", 0.0);
         MarkProcessed(o.orderId, "FILLED", "");
      }
      return true;
   }

   if(countSameSymbol >= InpMaxTradesPerSymbol)
   {
      g_statSignalsRejected++;
      reason = "Max trades per symbol reached ("+(string)countSameSymbol+"/"+(string)InpMaxTradesPerSymbol+")";
      LogEvent("WARN","RISK_REJECT",o.orderId,reason);
      PostStatus(o.orderId,"REJECTED","", reason, 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   if(totalExposure + lot > InpMaxTotalExposureLots)
   {
      g_statSignalsRejected++;
      reason = "Max total exposure exceeded ("+DoubleToString(totalExposure,2)+"+"+DoubleToString(lot,2)+">"+DoubleToString(InpMaxTotalExposureLots,2)+")";
      LogEvent("WARN","RISK_REJECT",o.orderId,reason);
      PostStatus(o.orderId,"REJECTED","", reason, 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   if(!InpAllowHedging)
   {
      if((o.side=="BUY" && hasSell) || (o.side=="SELL" && hasBuy))
      {
         g_statSignalsRejected++;
         reason = "Hedging disabled: opposite position already open on "+o.symbol;
         LogEvent("WARN","RISK_REJECT",o.orderId,reason);
         PostStatus(o.orderId,"REJECTED","", reason, 0.0);
         MarkProcessed(o.orderId, "REJECTED", "");
         return false;
      }
   }

   MqlTick tick;
   if(!SymbolInfoTick(o.symbol,tick))
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,"SymbolInfoTick failed");
      PostStatus(o.orderId,"REJECTED","", "SymbolInfoTick failed: "+o.symbol, 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   bool isMarket = (o.orderType=="BUY_MARKET" || o.orderType=="SELL_MARKET");
   double execPrice = isMarket ? (o.side=="BUY" ? tick.ask : tick.bid) : o.entry;

   if(isMarket && !ValidateEntryDrift(o, execPrice, reason))
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,reason);
      PostStatus(o.orderId,"EXPIRED","", reason, 0.0);
      MarkProcessed(o.orderId, "EXPIRED", "");
      return false;
   }

   if(!ValidateStopLevels(o.symbol, execPrice, o.sl, o.tp, o.side, reason))
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,reason);
      PostStatus(o.orderId,"REJECTED","", reason, 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   if(!ValidateMargin(o.symbol, o.side, lot, execPrice, reason))
   {
      g_statSignalsRejected++;
      LogEvent("WARN","RISK_REJECT",o.orderId,reason);
      PostStatus(o.orderId,"REJECTED","", reason, 0.0);
      MarkProcessed(o.orderId, "REJECTED", "");
      return false;
   }

   // All checks passed; about to act. Do NOT advance server status yet: the order
   // must remain dispatchable (QUEUED/DISPATCHED) until a definitive broker outcome
   // is known. Otherwise, if the EA terminates before reporting a final result, the
   // order gets stuck forever since api/mt5/pull.php only redispatches QUEUED or
   // stale DISPATCHED orders, never RECEIVED. The idempotency guard above (alreadyPlaced)
   // safely handles any redispatch of an order that actually reached the broker.
   LogEvent("INFO","SIGNAL_VALIDATED",o.orderId,"EA validated signal, submitting to broker");

   MqlTradeRequest req;
   MqlTradeResult  res;
   ZeroMemory(req);
   ZeroMemory(res);

   req.magic      = EffectiveMagic(o.source, o.strategyName);
   req.symbol     = o.symbol;
   req.volume     = lot;
   req.deviation  = InpMaxSlippagePoints;
   req.comment    = BuildTradeComment(o.orderId, o.isOpposite, o.source, o.strategyName);
   req.sl         = o.sl;
   req.tp         = o.tp;

   string ot = o.orderType;
   if(isMarket)
   {
      req.action = TRADE_ACTION_DEAL;
      req.type   = (o.side=="BUY" ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
      req.price  = execPrice;
      req.type_filling = PickFilling(o.symbol);
   }
   else
   {
      req.action = TRADE_ACTION_PENDING;
      if(ot=="BUY_LIMIT")       req.type = ORDER_TYPE_BUY_LIMIT;
      else if(ot=="SELL_LIMIT") req.type = ORDER_TYPE_SELL_LIMIT;
      else if(ot=="BUY_STOP")   req.type = ORDER_TYPE_BUY_STOP;
      else if(ot=="SELL_STOP")  req.type = ORDER_TYPE_SELL_STOP;
      else
      {
         g_statSignalsRejected++;
         LogEvent("WARN","VALIDATION_FAIL",o.orderId,"Unknown orderType: "+ot);
         PostStatus(o.orderId,"REJECTED","", "Unknown orderType: "+ot, 0.0);
         MarkProcessed(o.orderId, "REJECTED", "");
         return false;
      }
      req.price        = o.entry;
      req.type_time    = ORDER_TIME_GTC;
      req.type_filling = ORDER_FILLING_RETURN;
   }

   int reqDigits = (int)SymbolInfoInteger(req.symbol, SYMBOL_DIGITS);
   LogEvent("INFO","ORDER_SEND_REQUEST",o.orderId,
            "action="+(string)req.action+" type="+(string)req.type+" symbol="+req.symbol+
            " volume="+DoubleToString(req.volume,2)+" price="+DoubleToString(req.price,reqDigits)+
            " sl="+DoubleToString(req.sl,reqDigits)+" tp="+DoubleToString(req.tp,reqDigits)+
            " deviation="+(string)req.deviation+" magic="+(string)req.magic+
            " source="+o.source+" strategy="+o.strategyName+" comment="+req.comment);

   bool ok=false;
   bool driftExpired=false;
   int attempt=0;
   for(attempt=0; attempt<=InpMaxOrderRetries; attempt++)
   {
      // Revalidate drift against the actual request price before every attempt:
      // a requote may have refreshed req.price since the last check, and a
      // signal that was within InpMaxEntryDriftPct initially can drift outside
      // it between retries.
      if(isMarket && !ValidateEntryDrift(o, req.price, reason))
      {
         driftExpired = true;
         break;
      }

      ZeroMemory(res);
      ok = OrderSend(req,res);
      LogEvent("INFO","BROKER_RESPONSE",o.orderId,
               "attempt="+(string)(attempt+1)+" ok="+(string)ok+" retcode="+(string)res.retcode+
               " deal="+(string)res.deal+" order="+(string)res.order+" price="+DoubleToString(res.price,reqDigits)+
               " comment="+res.comment);
      if(ok && (res.retcode==TRADE_RETCODE_DONE || res.retcode==TRADE_RETCODE_DONE_PARTIAL || res.retcode==TRADE_RETCODE_PLACED))
         break;

      if(!IsRetriableRetcode(res.retcode) || attempt==InpMaxOrderRetries)
         break;

      // Refresh price before retrying a market order.
      if(isMarket && SymbolInfoTick(o.symbol,tick))
         req.price = (o.side=="BUY" ? tick.ask : tick.bid);
      Sleep(InpRetryDelayMs);
   }

   if(driftExpired)
   {
      g_statSignalsRejected++;
      LogEvent("WARN","VALIDATION_FAIL",o.orderId,reason);
      PostStatus(o.orderId,"EXPIRED","", reason, 0.0);
      MarkProcessed(o.orderId, "EXPIRED", "");
      return false;
   }

   string ticket = (string)((res.order>0)?res.order:res.deal);

   if(!ok || !(res.retcode==TRADE_RETCODE_DONE || res.retcode==TRADE_RETCODE_DONE_PARTIAL || res.retcode==TRADE_RETCODE_PLACED))
   {
      g_statSignalsRejected++;
      string msg = "Broker reject after "+(string)(attempt+1)+" attempt(s) retcode="+(string)res.retcode+" comment="+res.comment;
      LogEvent("ERROR","ORDER_REJECTED",o.orderId,msg);
      PostStatus(o.orderId,"REJECTED",ticket,msg,0.0);
      MarkProcessed(o.orderId, "REJECTED", ticket);
      return false;
   }

   string confirmNote;
   bool confirmed = ConfirmExecution(res, confirmNote);
   LogEvent(confirmed?"INFO":"WARN","EXECUTION_CONFIRM",o.orderId,confirmNote);

   if(res.retcode==TRADE_RETCODE_PLACED)
   {
      g_statSignalsPending++;
      LogEvent("INFO","ORDER_PENDING_PLACED",o.orderId,"ticket="+ticket);
      PostStatus(o.orderId,"RECEIVED",ticket,"Pending order placed. "+confirmNote,0.0);
      MarkProcessed(o.orderId, "RECEIVED", ticket);
   }
   else
   {
      int filledDigits = (int)SymbolInfoInteger(o.symbol, SYMBOL_DIGITS);
      double pt = SymbolInfoDouble(o.symbol, SYMBOL_POINT);
      double slipPts = (pt>0 && res.price>0 && execPrice>0) ? MathAbs(res.price-execPrice)/pt : 0.0;
      bool partial = (res.retcode==TRADE_RETCODE_DONE_PARTIAL) || (res.volume>0 && res.volume < lot - 1e-9);
      string fillNote = (partial ? "PARTIAL FILL "+DoubleToString(res.volume,2)+"/"+DoubleToString(lot,2)+" lots. " : "Executed. ")
                        + confirmNote + " slippage="+DoubleToString(slipPts,1)+"pts";
      g_statSignalsFilled++;
      LogEvent(partial?"WARN":"INFO","ORDER_FILLED",o.orderId,"ticket="+ticket+" price="+DoubleToString(res.price,filledDigits)+
               " volume="+DoubleToString(res.volume,2)+"/"+DoubleToString(lot,2)+" slippagePts="+DoubleToString(slipPts,1));
      string extra = "\"filledVolume\":"+DoubleToString(res.volume,2)+",\"requestedVolume\":"+DoubleToString(lot,2)+
                     ",\"slippagePoints\":"+DoubleToString(slipPts,1)+",\"partial\":"+(partial?"true":"false");
      PostStatus(o.orderId,"FILLED",ticket,fillNote,res.price,filledDigits,extra);
      MarkProcessed(o.orderId, "FILLED", ticket, res.price, filledDigits);
   }

   return true;
}

//============================ Poll loop & connection resilience ===============

int BackoffSecondsForFailures(int failures)
{
   if(failures < InpMaxConsecutiveFailBeforeBackoff) return MathMax(1,InpPollSeconds);
   int extra = failures - InpMaxConsecutiveFailBeforeBackoff;
   double backoff = InpPollSeconds * MathPow(2, MathMin(extra, 10));
   return (int)MathMin(backoff, InpMaxBackoffSeconds);
}

void PollAndExecute()
{
   datetime nowTime = TimeLocal();
   if(nowTime < g_nextPollAllowedAt)
      return; // still backing off

   string base = TrimSlash(InpBaseUrl);
   string url  = base + "/api/mt5/pull.php?limit=20&terminal=" + InpTerminalId;
   string headers =
      "X-MT5-BRIDGE-KEY: " + InpBridgeKey + "\r\n"
      "Content-Type: application/json\r\n";

   string resp, respHeaders;
   int code=-1;
   bool httpOk = HttpRequest("GET",url,headers,"",resp,respHeaders,code);

   if(!httpOk || code!=200)
   {
      g_consecutiveFailures++;
      g_statPollFailures++;
      int backoff = BackoffSecondsForFailures(g_consecutiveFailures);
      g_nextPollAllowedAt = nowTime + backoff;
      LogEvent("ERROR","POLL_FAIL","","httpOk="+(string)httpOk+" code="+(string)code+" consecutiveFailures="+(string)g_consecutiveFailures+" nextRetryIn="+(string)backoff+"s");

      if(g_consecutiveFailures>=InpAlertAfterFailures && !g_disconnectAlerted)
      {
         g_disconnectAlerted = true;
         string msg = "ITGuruMt5Bridge: lost connection to signal bridge for "+(string)g_consecutiveFailures+" consecutive polls.";
         Alert(msg);
         SendNotification(msg);
         LogEvent("ERROR","DISCONNECT_ALERT","",msg);
      }
      return;
   }

   // Successful HTTP round-trip.
   g_consecutiveFailures = 0;
   g_nextPollAllowedAt = nowTime + MathMax(1,InpPollSeconds);
   g_lastSuccessfulPoll = nowTime;
   g_statPollOk++;
   if(g_disconnectAlerted)
   {
      g_disconnectAlerted = false;
      string msg = "ITGuruMt5Bridge: signal bridge connection restored.";
      Print(msg);
      SendNotification(msg);
      LogEvent("INFO","RECONNECTED","",msg);
   }

   double newServerDailyLossLimitPct = JsonGetNumber(resp,"dailyLossLimitPct",-1.0);
   if(newServerDailyLossLimitPct > 0 && MathAbs(newServerDailyLossLimitPct - g_serverDailyLossLimitPct) > 0.0001)
   {
      LogEvent("INFO","DAILY_LOSS_LIMIT_UPDATED","",
               "server-configured daily loss limit changed: "+DoubleToString(g_serverDailyLossLimitPct,2)+
               "% -> "+DoubleToString(newServerDailyLossLimitPct,2)+"%");
      g_serverDailyLossLimitPct = newServerDailyLossLimitPct;

      // A halt latched under a previous (e.g. default 5%) limit must not
      // persist once the limit is raised above the actual loss.
      double eqNow = AccountInfoDouble(ACCOUNT_EQUITY);
      if(g_dailyLossHalted && g_dayStartEquity>0 && eqNow>0)
      {
         double lossNow = (g_dayStartEquity - eqNow) / g_dayStartEquity * 100.0;
         if(lossNow < newServerDailyLossLimitPct)
         {
            g_dailyLossHalted = false;
            RecomputeHaltState();
            SaveDailyState();
            LogEvent("INFO","DAILY_HALT_CLEARED","","limit raised to "+DoubleToString(newServerDailyLossLimitPct,2)+
                     "%, loss%="+DoubleToString(lossNow,2));
         }
      }
   }

   bool serverHalted = JsonGetBool(resp,"halted",false);
   if(serverHalted)
   {
      string serverReason = JsonGetString(resp,"haltReason");
      if(!g_serverHalted)
         LogEvent("WARN","SERVER_HALT","","server reports trading halted: "+serverReason);
      g_serverHalted = true;
      g_serverHaltReason = serverReason;
      RecomputeHaltState();
      return; // do not process any orders while halted
   }
   else if(g_serverHalted)
   {
      g_serverHalted = false;
      g_serverHaltReason = "";
      RecomputeHaltState();
      LogEvent("INFO","SERVER_HALT_CLEARED","","server-side halt lifted");
   }

   BridgeOrder orders[];
   int n = ParseOrders(resp, orders);
   if(n<=0) return;

   for(int i=0;i<n;i++)
      SendTrade(orders[i]);
}

//=============================== Dashboard ====================================

void UpdateDashboard()
{
   string connStatus = (g_consecutiveFailures==0) ? "CONNECTED" : ("DISCONNECTED x"+(string)g_consecutiveFailures);
   string haltStatus  = g_tradingHalted ? ("HALTED: "+g_haltReason) : "ACTIVE";

   string txt = "";
   txt += "=== ITGuru MT5 Bridge =============\n";
   txt += "Terminal: "+InpTerminalId+"   Magic base: "+(string)InpMagic+" (+0-"+(string)(MAGIC_STRATEGY_RANGE-1)+" per strategy)\n";
   txt += "Connection: "+connStatus+"   Last OK poll: "+(g_lastSuccessfulPoll>0?TimeToString(g_lastSuccessfulPoll,TIME_DATE|TIME_SECONDS):"never")+"\n";
   txt += "Trading: "+haltStatus+"\n";
   txt += "------------------------------------\n";
   txt += "Signals received:  "+(string)g_statSignalsReceived+"\n";
   txt += "Filled:             "+(string)g_statSignalsFilled+"\n";
   txt += "Pending placed:     "+(string)g_statSignalsPending+"\n";
   txt += "Rejected:           "+(string)g_statSignalsRejected+"\n";
   txt += "Duplicates ignored: "+(string)g_statSignalsDuplicate+"\n";
   txt += "Poll ok/fail:       "+(string)g_statPollOk+" / "+(string)g_statPollFailures+"\n";
   txt += "Equity: "+DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY),2)+
          "   Free margin: "+DoubleToString(AccountInfoDouble(ACCOUNT_MARGIN_FREE),2)+"\n";
   txt += "====================================";

   Comment(txt);
}

//=============================== EA lifecycle ==================================

//----------------------- Pending-order final-state reporting -------------------

// This EA reports a pending order as "RECEIVED" once placed on the broker, but
// has no further hook to report its eventual fill/cancellation/expiration/rejection.
// OnTradeTransaction closes that gap by watching for deals/order-history entries
// tied to pending order types (identified via the order comment == orderId) and
// pushing the final status to the backend so monitoring/order status stays accurate.
// True if a position with this POSITION_IDENTIFIER is still open. DEAL_POSITION_ID
// is the stable position id, not necessarily its current ticket (a broker
// rollover/reopening can change the ticket), so this scans open positions by
// identifier instead of calling PositionSelectByTicket(posId) directly.
bool IsPositionIdOpen(ulong posId)
{
   for(int i=0; i<PositionsTotal(); i++)
   {
      ulong t = PositionGetTicket(i);
      if(t==0 || !PositionSelectByTicket(t)) continue;
      if((ulong)PositionGetInteger(POSITION_IDENTIFIER)==posId) return true;
   }
   return false;
}

// Ownership of a position for close-reporting purposes: prefer the live
// position's own magic if it's still open (partial close), otherwise fall
// back to the opening deal's magic from history. Manual closes carry magic 0
// even when the opening deal belongs to this EA, so the closing deal's own
// magic must never be used to decide ownership.
bool IsOwnPosition(ulong posId)
{
   if(posId==0) return false;
   for(int i=0; i<PositionsTotal(); i++)
   {
      ulong t = PositionGetTicket(i);
      if(t==0 || !PositionSelectByTicket(t)) continue;
      if((ulong)PositionGetInteger(POSITION_IDENTIFIER)!=posId) continue;
      return IsOwnMagic((long)PositionGetInteger(POSITION_MAGIC));
   }
   if(!HistorySelectByPosition(posId)) return false;
   int total = HistoryDealsTotal();
   for(int i=0; i<total; i++)
   {
      ulong d = HistoryDealGetTicket(i);
      if(d==0) continue;
      if((long)HistoryDealGetInteger(d, DEAL_ENTRY)!=DEAL_ENTRY_IN) continue;
      // On a netting account a bridge order can add to an existing manual
      // position (or vice versa), producing multiple opening deals on the
      // same position id. Keep scanning instead of deciding on the first
      // one, so a later opening deal carrying this EA's magic is still
      // found.
      if(IsOwnMagic((long)HistoryDealGetInteger(d, DEAL_MAGIC))) return true;
   }
   return false;
}

//------------------- Pending close-report persistence/retry -------------------
// If PostStatus() fails to deliver a closed-position outcome, the report is
// persisted here (MT5 "Files" sandbox, same pattern as the processed-signal
// store) and retried from OnTimer() until the server confirms receipt, so a
// temporary outage at close can't permanently lose the broker outcome.

string PendingClosesFileName() { return "ITGuruMt5Bridge_pending_closes_"+InpTerminalId+".csv"; }
string ReportedClosesFileName() { return "ITGuruMt5Bridge_reported_closes_"+InpTerminalId+".csv"; }

bool IsCloseAlreadyReported(ulong posId, string orderId)
{
   int n=ArraySize(g_reportedClosePosId);
   for(int i=0;i<n;i++)
      if(g_reportedClosePosId[i]==posId && g_reportedCloseOrderId[i]==orderId) return true;
   return false;
}

void SaveReportedCloses()
{
   int fh = FileOpen(ReportedClosesFileName(), FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
   if(fh==INVALID_HANDLE) return;
   int n=ArraySize(g_reportedClosePosId);
   int start = MathMax(0, n-MAX_PROCESSED_ENTRIES);
   for(int i=start;i<n;i++)
      FileWrite(fh, (string)g_reportedClosePosId[i]+","+g_reportedCloseOrderId[i]);
   FileClose(fh);
}

void LoadReportedCloses()
{
   ArrayResize(g_reportedClosePosId,0);
   ArrayResize(g_reportedCloseOrderId,0);
   int fh = FileOpen(ReportedClosesFileName(), FILE_READ|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
   if(fh==INVALID_HANDLE) return;
   while(!FileIsEnding(fh))
   {
      string line = FileReadString(fh);
      if(StringLen(line)==0) continue;
      string parts[];
      if(StringSplit(line, ',', parts)<2) continue;
      int sz=ArraySize(g_reportedClosePosId);
      ArrayResize(g_reportedClosePosId, sz+1);
      ArrayResize(g_reportedCloseOrderId, sz+1);
      g_reportedClosePosId[sz]=(ulong)StringToInteger(parts[0]);
      g_reportedCloseOrderId[sz]=parts[1];
   }
   FileClose(fh);
}

void MarkCloseReported(ulong posId, string orderId)
{
   if(IsCloseAlreadyReported(posId, orderId)) return;
   int sz=ArraySize(g_reportedClosePosId);
   ArrayResize(g_reportedClosePosId, sz+1);
   ArrayResize(g_reportedCloseOrderId, sz+1);
   g_reportedClosePosId[sz]=posId;
   g_reportedCloseOrderId[sz]=orderId;
   SaveReportedCloses();
}

void SavePendingCloseReports()
{
   int fh = FileOpen(PendingClosesFileName(), FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
   if(fh==INVALID_HANDLE) return;
   int n=ArraySize(g_pendingClosePosId);
   for(int i=0;i<n;i++)
      FileWrite(fh, (string)g_pendingClosePosId[i]+"\t"+g_pendingCloseOrderId[i]+"\t"+g_pendingCloseTicket[i]+"\t"+
                    g_pendingCloseMessage[i]+"\t"+DoubleToString(g_pendingClosePrice[i],8)+"\t"+
                    (string)g_pendingCloseDigits[i]+"\t"+g_pendingCloseExtra[i]+"\t"+
                    (string)g_pendingCloseRetryCount[i]+"\t"+(string)((long)g_pendingCloseNextRetryAt[i]));
   FileClose(fh);
}

void LoadPendingCloseReports()
{
   ArrayResize(g_pendingClosePosId,0);
   ArrayResize(g_pendingCloseOrderId,0);
   ArrayResize(g_pendingCloseTicket,0);
   ArrayResize(g_pendingCloseMessage,0);
   ArrayResize(g_pendingClosePrice,0);
   ArrayResize(g_pendingCloseDigits,0);
   ArrayResize(g_pendingCloseExtra,0);
   ArrayResize(g_pendingCloseRetryCount,0);
   ArrayResize(g_pendingCloseNextRetryAt,0);
   int fh = FileOpen(PendingClosesFileName(), FILE_READ|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
   if(fh==INVALID_HANDLE) return;
   while(!FileIsEnding(fh))
   {
      string line = FileReadString(fh);
      if(StringLen(line)==0) continue;
      string parts[];
      int n = StringSplit(line, '\t', parts);
      if(n<7) continue;
      int sz=ArraySize(g_pendingClosePosId);
      ArrayResize(g_pendingClosePosId, sz+1);
      ArrayResize(g_pendingCloseOrderId, sz+1);
      ArrayResize(g_pendingCloseTicket, sz+1);
      ArrayResize(g_pendingCloseMessage, sz+1);
      ArrayResize(g_pendingClosePrice, sz+1);
      ArrayResize(g_pendingCloseDigits, sz+1);
      ArrayResize(g_pendingCloseExtra, sz+1);
      ArrayResize(g_pendingCloseRetryCount, sz+1);
      ArrayResize(g_pendingCloseNextRetryAt, sz+1);
      g_pendingClosePosId[sz]=(ulong)StringToInteger(parts[0]);
      g_pendingCloseOrderId[sz]=parts[1];
      g_pendingCloseTicket[sz]=parts[2];
      g_pendingCloseMessage[sz]=parts[3];
      g_pendingClosePrice[sz]=StringToDouble(parts[4]);
      g_pendingCloseDigits[sz]=(int)StringToInteger(parts[5]);
      g_pendingCloseExtra[sz]=parts[6];
      // Older queue files predate the retry backoff columns; treat those
      // rows as immediately due with no prior attempts.
      g_pendingCloseRetryCount[sz]=(n>7) ? (int)StringToInteger(parts[7]) : 0;
      g_pendingCloseNextRetryAt[sz]=(n>8) ? (datetime)StringToInteger(parts[8]) : 0;
   }
   FileClose(fh);
}

void QueuePendingCloseReport(ulong posId, string orderId, string ticket, string message, double price, int digits, string extraJson)
{
   int n=ArraySize(g_pendingClosePosId);
   for(int i=0;i<n;i++)
      if(g_pendingClosePosId[i]==posId && g_pendingCloseOrderId[i]==orderId)
         return; // already queued for retry
   ArrayResize(g_pendingClosePosId, n+1);
   ArrayResize(g_pendingCloseOrderId, n+1);
   ArrayResize(g_pendingCloseTicket, n+1);
   ArrayResize(g_pendingCloseMessage, n+1);
   ArrayResize(g_pendingClosePrice, n+1);
   ArrayResize(g_pendingCloseDigits, n+1);
   ArrayResize(g_pendingCloseExtra, n+1);
   ArrayResize(g_pendingCloseRetryCount, n+1);
   ArrayResize(g_pendingCloseNextRetryAt, n+1);
   g_pendingClosePosId[n]=posId;
   g_pendingCloseOrderId[n]=orderId;
   g_pendingCloseTicket[n]=ticket;
   g_pendingCloseMessage[n]=message;
   g_pendingClosePrice[n]=price;
   g_pendingCloseDigits[n]=digits;
   g_pendingCloseExtra[n]=extraJson;
   g_pendingCloseRetryCount[n]=0;
   g_pendingCloseNextRetryAt[n]=0;
   SavePendingCloseReports();
}

// Exponential backoff for transient PostStatus() failures (network error,
// non-200, or an applied:0 response with no explicit refusal reason): 5s,
// 10s, 20s... capped at 5 minutes, so a down server is polled with
// increasing patience instead of being hammered every OnTimer() tick.
int PendingCloseBackoffSeconds(int retryCount)
{
   int capped = (retryCount>10) ? 10 : retryCount;
   double delay = 5.0 * MathPow(2.0, capped);
   return (int)MathMin(delay, 300.0);
}

// Called from OnTimer() to keep retrying any closed-position outcome the
// server hasn't confirmed yet.
void RetryPendingCloseReports()
{
   int n=ArraySize(g_pendingClosePosId);
   if(n==0) return;
   bool keep[];
   ArrayResize(keep, n);
   bool anyChanged=false;
   // TimeCurrent() is the last received quote time, which freezes while
   // quotes are stopped (weekend/disconnect), so a retry deadline computed
   // from it would never become due even after the server recovers. Use
   // TimeGMT(), which tracks the terminal's own clock regardless of ticks.
   datetime now=TimeGMT();
   for(int i=0;i<n;i++)
   {
      if(g_pendingCloseNextRetryAt[i]>now)
      {
         keep[i]=true; // backoff window not elapsed yet; leave queued untouched
         continue;
      }
      string ignoredReason;
      bool ok = PostStatus(g_pendingCloseOrderId[i],"FILLED",g_pendingCloseTicket[i],g_pendingCloseMessage[i],
                            g_pendingClosePrice[i],g_pendingCloseDigits[i],g_pendingCloseExtra[i],ignoredReason);
      if(ok)
      {
         keep[i]=false;
         anyChanged=true;
         MarkCloseReported(g_pendingClosePosId[i], g_pendingCloseOrderId[i]);
         LogEvent("INFO","POSITION_CLOSE_RETRY_OK",g_pendingCloseOrderId[i],"position="+(string)g_pendingClosePosId[i]);
      }
      else if(StringLen(ignoredReason)>0)
      {
         // The server explicitly refused this report (e.g. the order is
         // already EXPIRED/CANCELLED and will never accept a FILLED
         // outcome). Reposting it on every timer tick can't change that
         // outcome, so drop it from the active queue; the log entry below
         // is the record for manual reconciliation.
         keep[i]=false;
         anyChanged=true;
         LogEvent("ERROR","POSITION_CLOSE_REFUSED",g_pendingCloseOrderId[i],
                  "position="+(string)g_pendingClosePosId[i]+" reason="+ignoredReason);
      }
      else
      {
         keep[i]=true;
         anyChanged=true; // retry bookkeeping (count/backoff) still needs saving
         g_pendingCloseRetryCount[i]=g_pendingCloseRetryCount[i]+1;
         g_pendingCloseNextRetryAt[i]=now+PendingCloseBackoffSeconds(g_pendingCloseRetryCount[i]);
      }
   }
   if(!anyChanged) return;

   ulong keepPosId[]; string keepOrderId[]; string keepTicket[]; string keepMessage[];
   double keepPrice[]; int keepDigits[]; string keepExtra[];
   int keepRetryCount[]; datetime keepNextRetryAt[];
   for(int i=0;i<n;i++)
   {
      if(!keep[i]) continue;
      int sz=ArraySize(keepPosId);
      ArrayResize(keepPosId, sz+1); ArrayResize(keepOrderId, sz+1); ArrayResize(keepTicket, sz+1);
      ArrayResize(keepMessage, sz+1); ArrayResize(keepPrice, sz+1); ArrayResize(keepDigits, sz+1);
      ArrayResize(keepExtra, sz+1); ArrayResize(keepRetryCount, sz+1); ArrayResize(keepNextRetryAt, sz+1);
      keepPosId[sz]=g_pendingClosePosId[i]; keepOrderId[sz]=g_pendingCloseOrderId[i]; keepTicket[sz]=g_pendingCloseTicket[i];
      keepMessage[sz]=g_pendingCloseMessage[i]; keepPrice[sz]=g_pendingClosePrice[i]; keepDigits[sz]=g_pendingCloseDigits[i];
      keepExtra[sz]=g_pendingCloseExtra[i]; keepRetryCount[sz]=g_pendingCloseRetryCount[i]; keepNextRetryAt[sz]=g_pendingCloseNextRetryAt[i];
   }
   ArrayResize(g_pendingClosePosId, ArraySize(keepPosId));
   ArrayResize(g_pendingCloseOrderId, ArraySize(keepOrderId));
   ArrayResize(g_pendingCloseTicket, ArraySize(keepTicket));
   ArrayResize(g_pendingCloseMessage, ArraySize(keepMessage));
   ArrayResize(g_pendingClosePrice, ArraySize(keepPrice));
   ArrayResize(g_pendingCloseDigits, ArraySize(keepDigits));
   ArrayResize(g_pendingCloseExtra, ArraySize(keepExtra));
   ArrayResize(g_pendingCloseRetryCount, ArraySize(keepRetryCount));
   ArrayResize(g_pendingCloseNextRetryAt, ArraySize(keepNextRetryAt));
   ArrayCopy(g_pendingClosePosId, keepPosId); ArrayCopy(g_pendingCloseOrderId, keepOrderId);
   ArrayCopy(g_pendingCloseTicket, keepTicket); ArrayCopy(g_pendingCloseMessage, keepMessage);
   ArrayCopy(g_pendingClosePrice, keepPrice); ArrayCopy(g_pendingCloseDigits, keepDigits);
   ArrayCopy(g_pendingCloseExtra, keepExtra); ArrayCopy(g_pendingCloseRetryCount, keepRetryCount);
   ArrayCopy(g_pendingCloseNextRetryAt, keepNextRetryAt);
   SavePendingCloseReports();
}

// Closes the traceability loop: when a position opened by this bridge is
// closed (SL/TP/manual/stop-out), push the realised result to the server so
// the order record carries the actual broker outcome, not just "FILLED".
// Sent as a FILLED->FILLED outcome update; status.php merges it into
// order.outcome and records ORDER_CLOSED.
void ReportClosedOutcome(ulong deal)
{
   if(!InpReportClosedOutcomes) return;
   ulong posId = (ulong)HistoryDealGetInteger(deal, DEAL_POSITION_ID);
   if(posId==0) return;
   // Partial close: the position is still open, so there is no final outcome yet.
   // DEAL_POSITION_ID is the stable position id, not necessarily its current
   // ticket, so check open positions by identifier rather than ticket.
   if(IsPositionIdOpen(posId)) return;
   if(!HistorySelectByPosition(posId)) return;

   // Recover every contributing bridge orderId + broker ticket from the
   // opening deals (a netting account can merge several same-direction
   // bridge orders into one position), and aggregate every OUT deal so a
   // close split across several deals is reported once, with the position's
   // realised result attributed to each contributing order.
   //
   // A netting position can also merge a *manual* trade into an order this
   // bridge placed (same symbol/direction, opened or added to outside the
   // bridge), or merge several bridge orders with different entry prices.
   // Scaling the position-wide P&L by an aggregate volume share would still
   // misstate any order whose own entry price differs from the position's
   // volume-weighted average, and would report the same combined amount to
   // every contributing order. So each order's own opening volume and
   // volume-weighted entry price are tracked here and used below to compute
   // that order's own result via OrderCalcProfit(), independent of any other
   // leg (bridge or manual) merged into the same netted position.
   string orderIds[], openTickets[];
   double orderVolume[], orderEntryPriceVolSum[], orderOpenCommission[];
   long orderDealType[];
   double swap=0, closeCommission=0, closePrice=0;
   double bridgeInVolume=0, totalInVolume=0;
   datetime closedAt=0;
   long reasonCode=-1;
   string symbol = HistoryDealGetString(deal, DEAL_SYMBOL);
   int total = HistoryDealsTotal();
   for(int i=0; i<total; i++)
   {
      ulong d = HistoryDealGetTicket(i);
      if(d==0) continue;
      long entry = (long)HistoryDealGetInteger(d, DEAL_ENTRY);
      if(entry==DEAL_ENTRY_IN)
      {
         double inVolume = HistoryDealGetDouble(d, DEAL_VOLUME);
         totalInVolume += inVolume;

         string oid = ExtractOrderIdFromComment(HistoryDealGetString(d, DEAL_COMMENT));
         ulong oTicket = (ulong)HistoryDealGetInteger(d, DEAL_ORDER);
         if(!IsBridgeOrderId(oid) && oTicket>0 && HistoryOrderSelect(oTicket))
            oid = ExtractOrderIdFromComment(HistoryOrderGetString(oTicket, ORDER_COMMENT));
         if(!IsBridgeOrderId(oid)) continue; // not this bridge's deal (manual or unrecognized comment)

         bridgeInVolume += inVolume;

         int idx=-1;
         for(int k=0;k<ArraySize(orderIds);k++) if(orderIds[k]==oid) { idx=k; break; }
         if(idx<0)
         {
            idx=ArraySize(orderIds);
            ArrayResize(orderIds, idx+1);
            ArrayResize(openTickets, idx+1);
            ArrayResize(orderVolume, idx+1);
            ArrayResize(orderEntryPriceVolSum, idx+1);
            ArrayResize(orderOpenCommission, idx+1);
            ArrayResize(orderDealType, idx+1);
            orderIds[idx]=oid;
            openTickets[idx]=(string)oTicket;
            orderVolume[idx]=0;
            orderEntryPriceVolSum[idx]=0;
            orderOpenCommission[idx]=0;
            orderDealType[idx]=(long)HistoryDealGetInteger(d, DEAL_TYPE);
         }
         // Track this order's own opening volume and volume-weighted entry
         // price (a pending order can fill across more than one deal), plus
         // whatever commission the broker charged on entry for it alone —
         // that commission already belongs to this order and must not be
         // diluted by, or taken from, any other leg's volume.
         orderVolume[idx] += inVolume;
         orderEntryPriceVolSum[idx] += HistoryDealGetDouble(d, DEAL_PRICE)*inVolume;
         orderOpenCommission[idx] += HistoryDealGetDouble(d, DEAL_COMMISSION);
         continue;
      }
      if(entry!=DEAL_ENTRY_OUT && entry!=DEAL_ENTRY_OUT_BY) continue;
      swap            += HistoryDealGetDouble(d, DEAL_SWAP);
      closeCommission += HistoryDealGetDouble(d, DEAL_COMMISSION);
      datetime t  = (datetime)HistoryDealGetInteger(d, DEAL_TIME);
      if(t>=closedAt) { closedAt=t; closePrice=HistoryDealGetDouble(d, DEAL_PRICE); reasonCode=HistoryDealGetInteger(d, DEAL_REASON); }
   }
   if(ArraySize(orderIds)==0) return;

   if(totalInVolume>0 && bridgeInVolume>0 && bridgeInVolume<totalInVolume)
      LogEvent("WARN","POSITION_CLOSE_MIXED",orderIds[0],
               "position="+(string)posId+" bridgeVolume="+DoubleToString(bridgeInVolume,2)+
               " totalVolume="+DoubleToString(totalInVolume,2)+" — allocating outcome per order");

   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
   string reason = (reasonCode==DEAL_REASON_SL ? "SL" : reasonCode==DEAL_REASON_TP ? "TP" :
                    reasonCode==DEAL_REASON_SO ? "STOPOUT" : reasonCode==DEAL_REASON_EXPERT ? "EXPERT" : "MANUAL");
   string message = "Position closed ("+reason+")";

   for(int k=0;k<ArraySize(orderIds);k++)
   {
      string orderId = orderIds[k];
      string openTicket = openTickets[k];
      if(IsCloseAlreadyReported(posId, orderId)) continue;

      // This order's own result, computed from its own entry price and the
      // volume it actually contributed — never from the position's blended
      // average entry price, which would reverse or misstate it whenever
      // another leg (bridge or manual) entered at a different price.
      double avgEntryPrice = orderEntryPriceVolSum[k] / orderVolume[k];
      ENUM_ORDER_TYPE calcType = (orderDealType[k]==DEAL_TYPE_SELL) ? ORDER_TYPE_SELL : ORDER_TYPE_BUY;
      double orderProfit=0;
      if(!OrderCalcProfit(calcType, symbol, orderVolume[k], avgEntryPrice, closePrice, orderProfit))
         orderProfit = 0;
      // The closing commission is position-wide (charged once on the whole
      // close), so split it across contributing orders by their own share
      // of the opening volume; the entry commission already belongs solely
      // to this order and is added on top, unscaled.
      double orderCommission = orderOpenCommission[k];
      if(totalInVolume>0)
         orderCommission += closeCommission * (orderVolume[k] / totalInVolume);

      string extra = "\"closePrice\":"+DoubleToString(closePrice,digits)+",\"profit\":"+DoubleToString(orderProfit,2)+
                     ",\"swap\":"+DoubleToString(swap,2)+",\"commission\":"+DoubleToString(orderCommission,2)+
                     ",\"closedAt\":"+(string)((long)closedAt)+",\"positionId\":"+(string)posId+
                     ",\"closeReason\":\""+reason+"\"";

      LogEvent("INFO","POSITION_CLOSED",orderId,"position="+(string)posId+" close="+DoubleToString(closePrice,digits)+
               " profit="+DoubleToString(orderProfit,2)+" reason="+reason);
      // brokerTicket is the original order ticket (not the position id) so the
      // server never overwrites the ticket recorded at fill time.
      bool posted = PostStatus(orderId,"FILLED",openTicket,message,0.0,digits,extra);
      if(posted)
         MarkCloseReported(posId, orderId);
      else
      {
         LogEvent("WARN","POSITION_CLOSE_POST_FAIL",orderId,"queued for retry, position="+(string)posId);
         QueuePendingCloseReport(posId, orderId, openTicket, message, 0.0, digits, extra);
      }
   }
}

void OnTradeTransaction(const MqlTradeTransaction &trans,
                         const MqlTradeRequest &request,
                         const MqlTradeResult &result)
{
   if(trans.type==TRADE_TRANSACTION_DEAL_ADD)
   {
      if(!HistoryDealSelect(trans.deal)) return;
      long dealEntry = (long)HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
      if(dealEntry==DEAL_ENTRY_OUT || dealEntry==DEAL_ENTRY_OUT_BY)
      {
         // Manual closes normally carry magic 0 even when the opening deal
         // belongs to this EA, so ownership of a closing deal is decided by
         // the position's own magic (via IsOwnPosition), not DEAL_MAGIC of
         // this closing deal itself.
         if(IsOwnPosition((ulong)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID)))
            ReportClosedOutcome(trans.deal);
         return;
      }
      if(!IsOwnMagic((long)HistoryDealGetInteger(trans.deal, DEAL_MAGIC))) return;
      if(dealEntry != DEAL_ENTRY_IN) return; // only new fills

      ulong orderTicket = (ulong)HistoryDealGetInteger(trans.deal, DEAL_ORDER);
      if(orderTicket==0 || !HistoryOrderSelect(orderTicket)) return;

      long otype = HistoryOrderGetInteger(orderTicket, ORDER_TYPE);
      bool wasPending = (otype==ORDER_TYPE_BUY_LIMIT || otype==ORDER_TYPE_SELL_LIMIT ||
                          otype==ORDER_TYPE_BUY_STOP  || otype==ORDER_TYPE_SELL_STOP  ||
                          otype==ORDER_TYPE_BUY_STOP_LIMIT || otype==ORDER_TYPE_SELL_STOP_LIMIT);
      if(!wasPending) return; // market fills already reported synchronously in SendTrade()

      string orderId = ExtractOrderIdFromComment(HistoryOrderGetString(orderTicket, ORDER_COMMENT));
      if(orderId=="") return;

      string symbol = HistoryDealGetString(trans.deal, DEAL_SYMBOL);
      int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
      double price = HistoryDealGetDouble(trans.deal, DEAL_PRICE);
      string ticket = (string)orderTicket;

      LogEvent("INFO","ORDER_TRANSACTION_FILLED",orderId,"pending order filled, deal=#"+(string)trans.deal);
      PostStatus(orderId,"FILLED",ticket,"Pending order filled (OnTradeTransaction)",price,digits);
      g_statSignalsPending = MathMax(0, g_statSignalsPending-1);
      g_statSignalsFilled++;
      MarkProcessed(orderId, "FILLED", ticket, price, digits);
      return;
   }

   if(trans.type==TRADE_TRANSACTION_HISTORY_ADD)
   {
      if(!HistoryOrderSelect(trans.order)) return;
      if(!IsOwnMagic((long)HistoryOrderGetInteger(trans.order, ORDER_MAGIC))) return;

      long otype = HistoryOrderGetInteger(trans.order, ORDER_TYPE);
      bool wasPending = (otype==ORDER_TYPE_BUY_LIMIT || otype==ORDER_TYPE_SELL_LIMIT ||
                          otype==ORDER_TYPE_BUY_STOP  || otype==ORDER_TYPE_SELL_STOP  ||
                          otype==ORDER_TYPE_BUY_STOP_LIMIT || otype==ORDER_TYPE_SELL_STOP_LIMIT);
      if(!wasPending) return;

      long state = HistoryOrderGetInteger(trans.order, ORDER_STATE);
      if(state==ORDER_STATE_FILLED) return; // handled via TRADE_TRANSACTION_DEAL_ADD above

      string orderId = ExtractOrderIdFromComment(HistoryOrderGetString(trans.order, ORDER_COMMENT));
      if(orderId=="") return;

      string status, msg;
      if(state==ORDER_STATE_EXPIRED)       { status="EXPIRED";   msg="Pending order expired"; }
      else if(state==ORDER_STATE_REJECTED) { status="REJECTED";  msg="Pending order rejected by broker"; }
      else if(state==ORDER_STATE_CANCELED) { status="CANCELLED"; msg="Pending order cancelled"; }
      else return; // other transitional states are not relevant here

      LogEvent("INFO","ORDER_TRANSACTION_"+status,orderId,msg);
      PostStatus(orderId,status,(string)trans.order,msg,0.0);
      g_statSignalsPending = MathMax(0, g_statSignalsPending-1);
      MarkProcessed(orderId, status, (string)trans.order);
   }
}

// Reconciliation for closures that happened while the EA was offline: scans
// recent history for the latest closing deal of every own position, and lets
// ReportClosedOutcome() (which already skips still-open positions and
// already-reported order/position pairs) report any that were missed.
void ReconcileMissedCloses()
{
   if(!InpReportClosedOutcomes) return;
   if(!HistorySelect((datetime)((long)TimeCurrent()-PROCESSED_TTL_SECS), TimeCurrent())) return;

   ulong seenPosId[];
   ulong lastDealForPos[];
   int total = HistoryDealsTotal();
   for(int i=0; i<total; i++)
   {
      ulong d = HistoryDealGetTicket(i);
      if(d==0) continue;
      long entry = (long)HistoryDealGetInteger(d, DEAL_ENTRY);
      if(entry!=DEAL_ENTRY_OUT && entry!=DEAL_ENTRY_OUT_BY) continue;
      ulong posId = (ulong)HistoryDealGetInteger(d, DEAL_POSITION_ID);
      // Ownership is intentionally not checked here: for a closed position,
      // IsOwnPosition() calls HistorySelectByPosition(), which replaces the
      // deal list this loop is iterating, so later indexes would then
      // address that position's history instead of the original
      // time-window history. Collect every candidate first and defer
      // ownership checks (and re-selecting each closing deal) to the
      // reporting pass below, once this scan has fully finished.
      if(posId==0) continue;

      int idx=-1;
      for(int k=0;k<ArraySize(seenPosId);k++) if(seenPosId[k]==posId) { idx=k; break; }
      if(idx<0)
      {
         idx=ArraySize(seenPosId);
         ArrayResize(seenPosId, idx+1);
         ArrayResize(lastDealForPos, idx+1);
         seenPosId[idx]=posId;
         lastDealForPos[idx]=d;
      }
      else if(d > lastDealForPos[idx]) lastDealForPos[idx]=d; // keep the most recent closing deal
   }
   for(int k=0;k<ArraySize(lastDealForPos);k++)
   {
      if(!IsOwnPosition(seenPosId[k])) continue;
      ReportClosedOutcome(lastDealForPos[k]);
   }
}

int OnInit()
{
   if(StringLen(InpBridgeKey) < 16)
   {
      Print("FATAL: InpBridgeKey is empty or too short. Set it to YOUR OWN personal bridge key from the web app's MT5 Bridge settings panel (Reveal/Regenerate) — not the server's MT5_BRIDGE_KEY env var. EA will not poll.");
      Comment("ITGuruMt5Bridge: NOT RUNNING - InpBridgeKey not configured (use your personal key from the MT5 Bridge settings panel).");
      return(INIT_FAILED);
   }

   LoadProcessedIds();
   LoadDailyState();
   LoadReportedCloses();
   LoadPendingCloseReports();
   RecomputeHaltState();
   ResetDailyTrackingIfNeeded();
   RetryPendingCloseReports();
   ReconcileMissedCloses();

   EventSetTimer(MathMax(1,InpPollSeconds));

   LogEvent("INFO","EA_INIT","","Base="+TrimSlash(InpBaseUrl)+" TerminalId="+InpTerminalId+
            ". Ensure WebRequest URL is allow-listed in Tools > Options > Expert Advisors.");
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   SaveProcessedIds();
   Comment("");
   LogEvent("INFO","EA_DEINIT","","reason="+(string)reason);
}

void OnTimer()
{
   ResetDailyTrackingIfNeeded();
   CheckDailyLossHalt();
   RetryPendingCloseReports();
   PollAndExecute();
   ManageBreakEven();
   UpdateDashboard();
}

void OnTick()
{
   // Checked on every tick (independent of the InpPollSeconds signal-poll
   // cadence) so a fast price reversal can't erase profit before the next
   // timer pass arms break-even.
   ManageBreakEven();
}
