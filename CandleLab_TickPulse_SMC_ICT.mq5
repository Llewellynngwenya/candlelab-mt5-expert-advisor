//+------------------------------------------------------------------+
//| CandleLab_TickPulse_SMC_ICT.mq5                                  |
//| v1.00 - SMC + ICT: tick scalper, ICT sweep model, all-day        |
//|         market-structure scalper (SL on HL / LH).                |
//|                                                                  |
//| * SMC/ICT analysis is drawn on the chart.                        |
//| * Orders are sent only when InpEnableDemoOrders = true AND the   |
//|   account is a DEMO account.                                     |
//| * Entries: burst -> exhaustion -> snap-back -> fade, with cost,  |
//|   regime, trend-bias, hours, news and loss-streak filters.       |
//+------------------------------------------------------------------+
//| v0.60 changes                                                    |
//|  - Tester-safe throttles: caches refresh on simulated time       |
//|    (HTF bias was stale for hours of test time in v0.50).         |
//|  - SMC map refreshed from OnTick on each new bar (no timer       |
//|    dependency in the tester); drawing skipped when no chart.     |
//|  - Optional partial close at R (hedging and netting).            |
//|  - Partial closes no longer wipe the position's risk/MFE record. |
//|  - Daily drawdown guard can close own positions.                 |
//|  - Optional daily profit target.                                 |
//|  - Spread-spike filter vs rolling average spread.                |
//|  - Friday entry cut-off and Friday close-out.                    |
//|  - Trailing/break-even minimum step to stop modify spam.         |
//|  - Housekeeping for stale globals and analytics records.         |
//|  - Killzones/displacement drawing skipped above H1 / no chart.   |
//| v0.70 changes (chart visuals)                                    |
//|  - Theme-aware colours: auto dark/light chart, readable labels.  |
//|  - Filled or outline zones; adjustable label size.               |
//|  - Signal arrows with burst path and planned SL/TP, also in      |
//|    signals-only mode.                                            |
//|  - Trade markers: entry, SL/TP, exit, result line and P/L.       |
//|  - Live burst tracker: start, extreme and fade-trigger zone.     |
//|  - On-chart colour legend; theme follows chart colour changes.   |
//| v0.80 changes                                                    |
//|  - New entry engine CL_ENTRY_SMC_SWEEP: HTF structure bias,      |
//|    liquidity sweep + market-structure shift, entry on retrace    |
//|    into the FVG / order block (optional OTE clip), killzone and  |
//|    tick-pulse confirmation, setup SL beyond the sweep, RR or     |
//|    liquidity target, setup expiry.                               |
//|  - Setups drawn as BUY/SELL ENTRY ZONE with planned SL and TP.   |
//|  - Exit preview now also draws BUY/SELL ENTRY lines + distances. |
//|  - Live position overlay: entry, SL, TP, P/L and R per position. |
//|  - Tick buffer 8192 ticks; fade filter fixed for non-fade modes. |
//|  - OnTester custom optimisation criterion.                       |
//| v1.00 changes                                                    |
//|  - New engine CL_ENTRY_STRUCTURE_SCALP (any time of day, M1):    |
//|    trend from HH/HL or LH/LL structure, entries on a freshly     |
//|    confirmed HL (LH) with a confirmation candle and/or on a BOS  |
//|    close; SL just beyond that HL (LH); TP at the last swing      |
//|    liquidity or fixed RR; optional HTF structure filter and      |
//|    tick-pulse; one trade per protective swing.                   |
//|  - Structure trailing follows the active engine's timeframe.     |
//|  - Chart: protective swing + BOS level drawn with each signal;   |
//|    live structure read-out on the dashboard.                     |
//| v0.90 changes (ICT / SMC completion + proper entries)            |
//|  - Proper entries: limit order at FVG CE 50%, proximal edge or   |
//|    OTE 70.5% with SL/TP and expiry; cancelled outside the entry  |
//|    window / on news / when the setup dies; market fallback when  |
//|    price is already inside the zone beyond the level.           |
//|  - Time models: Silver Bullet windows, Asian range, London range |
//|    (Judas swing targets), CBDR + SD projections, Power of 3 via  |
//|    the NY midnight open.                                         |
//|  - PD arrays: breaker, mitigation block, inverse FVG, balanced    |
//|    price range (BPR) - in the entry engine and on the map.       |
//|  - Setup quality: key-liquidity sweep (PDH/PDL, PWH/PWL, Asia,   |
//|    London, CBDR, equal highs/lows), inducement, displacement     |
//|    strength on the shift, HTF PD-array confluence, SMT.          |
//|  - Bias: D1 / H4 / bias-TF structure alignment.                  |
//|  - Targets: next liquidity (PDH/PDL, PWH/PWL, sessions, swings). |
//|  - Management: swing-structure trailing, second scale-out,       |
//|    adaptive risk (loss streak / drawdown from equity peak),      |
//|    per-session statistics.                                       |
//+------------------------------------------------------------------+
#property version   "1.00"
#property description "CandleLab TickPulse SMC + ICT v1.00: confirmed-fade tick scalper, SMC/ICT map, DST-aware killzones, structure exits, partial close, spread-spike and weekend guards, on-chart signal/trade markers, ICT sweep model with limit entries, all-day M1 structure scalper (SL on HL/LH). Demo orders only."

#include <Trade/Trade.mqh>
CTrade trade;

#define CL_VERSION          "1.00"
#define CL_TICK_BUFFER_SIZE 8192
#define CLSMC_PREFIX        "CLSMC_"
#define CLSIG_PREFIX        "CLSIG_"

//+------------------------------------------------------------------+
//| Types                                                            |
//+------------------------------------------------------------------+
struct TickSample
{
   long   time_msc;
   double bid;
   double ask;
   double mid;
};

struct SMCBreakEvent
{
   int  breakShift;
   int  pivotShift;
   int  obShift;
   int  side;
   bool isChoch;
};

struct SweepSetup
{
   bool     valid;
   int      dir;          // +1 long, -1 short
   double   zoneTop;
   double   zoneBot;
   double   sl;
   double   tpLiq;        // opposite liquidity
   double   legExt;       // extreme of the displacement leg
   double   sweepPrice;   // wick extreme of the sweep
   double   atr;          // setup-TF ATR when found
   datetime sweepTime;
   datetime created;
   int      source;       // 0 = FVG, 1 = order block
};

struct PosTrack
{
   ulong    id;
   double   mfe;
   double   mae;
   double   initRisk;
   datetime opened;
   double   entry;
   double   realized;     // P/L banked by partial closes
   string   tag;
};

enum ENUM_CL_EXIT_MODE
{
   CL_EXIT_FIXED_POINTS     = 0,   // Fixed SL/TP distances in broker points
   CL_EXIT_ATR_REWARD_RISK  = 1,   // SL from ATR/spread; TP from reward-to-risk multiple
   CL_EXIT_HOLDING_ADAPTIVE = 2,   // SL from expected move over the holding window; TP from reward-to-risk
   CL_EXIT_BURST_STRUCTURE  = 3    // SL beyond the burst extreme; TP at a fraction of the burst retraced
};

enum ENUM_CL_ENTRY_MODE
{
   CL_ENTRY_RAW_BURST      = 0,    // Legacy: act on the burst immediately
   CL_ENTRY_CONFIRMED_FADE = 1,    // Wait for exhaustion + snap-back, then fade the burst
   CL_ENTRY_SMC_SWEEP      = 2,    // SMC: liquidity sweep + MSS, enter on retrace into FVG/OB
   CL_ENTRY_STRUCTURE_SCALP = 3    // Structure scalper: HL/LH pullbacks + BOS, SL at the swing, any time
};

enum ENUM_CL_BIAS_MODE
{
   CL_BIAS_OFF           = 0,      // No higher-timeframe filter
   CL_BIAS_BLOCK_COUNTER = 1,      // Block trades against a clear higher-timeframe trend
   CL_BIAS_REQUIRE_TREND = 2       // Only trade in the direction of a clear trend
};

enum ENUM_CL_SESSION_CLOCK
{
   ICT_CLOCK_SERVER   = 0,         // Session hours are broker-server time (no DST handling)
   ICT_CLOCK_NEW_YORK = 1          // Session hours are New York time; converted with US DST rules
};

enum ENUM_CL_SWEEP_ZONE
{
   CL_ZONE_FVG         = 0,        // Fair value gap only
   CL_ZONE_OB          = 1,        // Order block only
   CL_ZONE_FVG_THEN_OB = 2,        // FVG, fall back to the order block
   CL_ZONE_BEST        = 3,        // Best available: BPR > FVG > inverse FVG > breaker > order block
   CL_ZONE_BREAKER     = 4,        // Breaker block only
   CL_ZONE_IFVG        = 5         // Inverse FVG only
};

enum ENUM_CL_SWEEP_ENTRY
{
   CL_SWE_MARKET_CONFIRM = 0,      // Market order on touch + tick-pulse confirmation
   CL_SWE_LIMIT_PROXIMAL = 1,      // Limit order at the zone's near edge
   CL_SWE_LIMIT_CE       = 2,      // Limit order at the zone's 50% (consequent encroachment)
   CL_SWE_LIMIT_OTE      = 3       // Limit order at the 70.5% OTE of the leg, clipped into the zone
};

enum ENUM_CL_TIME_MODEL
{
   CL_TIME_KILLZONES     = 0,      // Killzones (group 07)
   CL_TIME_SILVER_BULLET = 1,      // Silver Bullet hours only
   CL_TIME_EITHER        = 2       // Killzone or Silver Bullet
};

enum ENUM_CL_BIAS_ALIGN
{
   CL_ALIGN_BIASTF     = 0,        // Bias timeframe only
   CL_ALIGN_PLUS_H4    = 1,        // Bias TF + H4 not against
   CL_ALIGN_PLUS_H4_D1 = 2         // Bias TF + H4 + D1 not against
};

enum ENUM_CL_SWEEP_TP
{
   CL_SWEEP_TP_RR        = 0,      // Fixed reward:risk
   CL_SWEEP_TP_LIQUIDITY = 1       // Opposite liquidity (falls back to fixed RR)
};

enum ENUM_CL_SS_ENTRY
{
   CL_SS_PULLBACK = 0,             // New HL (buy) / LH (sell) + confirmation candle
   CL_SS_BREAKOUT = 1,             // Close beyond the last swing (BOS) in trend direction
   CL_SS_BOTH     = 2              // Either trigger
};

enum ENUM_CL_VISUAL_THEME
{
   CL_THEME_AUTO  = 0,             // Detect from the chart background colour
   CL_THEME_DARK  = 1,             // Colours for a dark chart
   CL_THEME_LIGHT = 2              // Colours for a light chart
};

//+------------------------------------------------------------------+
//| Inputs                                                           |
//+------------------------------------------------------------------+
input group "01 - SAFETY AND EXECUTION"
input bool   InpDemoOnly                 = true;       // Cannot be disabled in this version
input bool   InpEnableDemoOrders         = false;      // false = signals only; true = demo orders
input bool   InpRequireGoldSymbol        = true;       // Accept XAUUSD and broker prefixes/suffixes
input ulong  InpMagicNumber              = 61106120;
input int    InpDeviationPoints          = 40;         // Tighten to your broker's normal slippage
input int    InpMaxSpreadPoints          = 350;        // Hard cap; ratio filters in group 10 are stricter
input int    InpRetryCooldownSeconds     = 2;          // Retry temporary rejections after this interval
input int    InpTradeCooldownSeconds     = 8;          // Minimum gap after a successful entry
input bool   InpBlockForeignSymbolTrade  = true;       // Block if another EA/manual position exists on this symbol

input group "02 - ROLLING TICK MOMENTUM (BURST DETECTOR)"
input bool   InpReverseMomentumSignals   = true;       // RAW mode only: true = fade the burst, false = follow it
input int    InpLookbackSeconds          = 3;          // Rolling quote window
input int    InpMinMovePoints            = 80;         // Minimum midpoint displacement
input double InpSpreadMoveMultiplier     = 0.65;       // Move threshold must also exceed spread x this value
input int    InpMinDirectionalTicks      = 3;          // Minimum same-direction quote changes in the window
input double InpMinDirectionalEfficiency = 0.55;       // Net move / total absolute movement (0..1)
input int    InpMaxEntriesPerM1          = 1;          // Successful entries per M1 candle
input int    InpMaxTradesPerDay          = 20;
input int    InpMaxOpenPositions         = 1;          // Max own positions on this symbol

input group "03 - VOLATILITY, STOPS AND TARGETS"
input int    InpATRPeriod                = 14;
input double InpStopATRMultiplier        = 0.90;       // ATR mode
input double InpStopSpreadMultiplier     = 2.50;
input int    InpMinStopPoints            = 120;
input double InpRewardRisk               = 1.20;       // ATR / adaptive modes
input ENUM_CL_EXIT_MODE InpExitMode      = CL_EXIT_BURST_STRUCTURE;
input double InpAdaptiveStopFactor       = 1.00;       // Adaptive mode: SL = factor x expected M1 move over the hold
input int    InpUserStopLossPoints       = 3000;       // Fixed mode SL (broker points)
input int    InpUserTakeProfitPoints     = 4500;       // Fixed mode TP (broker points)
input bool   InpShowExitPreview          = true;       // Draw hypothetical BUY/SELL ENTRY, SL and TP (not in structure/SMC mode)
input int    InpMinATRPoints             = 0;          // 0 disables lower ATR filter
input int    InpMaxATRPoints             = 10000;      // 0 disables upper ATR filter
input int    InpMaxHoldingSeconds        = 150;        // 0 disables time exit
input bool   InpUseBreakEven             = true;
input double InpBreakEvenAtR             = 0.60;
input int    InpBreakEvenLockPoints      = 5;
input bool   InpUseATRTrailing           = false;
input double InpTrailStartR              = 1.30;
input double InpTrailATRMultiplier       = 0.80;
input int    InpTrailStepPoints          = 10;         // Min SL improvement per modification (0 = 1 point)
input bool   InpUsePartialClose          = false;      // Bank part of the position at a profit multiple
input double InpPartialAtR               = 0.80;       // Partial close trigger, in R
input double InpPartialPercent           = 50.0;       // % of volume closed at the trigger

input group "04 - ACCOUNT RISK LIMITS"
input double InpRiskPercentPerTrade      = 0.10;       // % equity risk budget per entry
input double InpRiskReservePercent       = 10.0;       // Reserve part of risk budget for costs/slippage
input double InpMaxCombinedRiskPercent   = 0.30;       // Estimated open SL risk + new risk, % equity
input double InpMaxDailyDrawdownPercent  = 1.00;       // Drawdown from start-of-day baseline
input double InpFreeMarginBuffer         = 1.30;
input double InpDailyProfitTargetPercent = 0.0;        // 0 = off. No new entries once day profit reaches this %
input bool   InpCloseOnDailyLimit        = true;       // Close own positions when the daily drawdown limit is hit

input group "05 - DIAGNOSTICS"
input bool   InpShowDashboard            = true;
input bool   InpWriteCSVJournal          = true;
input string InpJournalFile              = "CandleLab_TickPulse_v100.csv";
input bool   InpVerboseJournal           = true;

input group "06 - SMART MONEY CONCEPTS (CHART DRAWINGS)"
input bool            InpSMCEnabled                   = true;
input ENUM_TIMEFRAMES InpSMCTimeframe                 = PERIOD_CURRENT;  // PERIOD_CURRENT = chart timeframe
input int             InpSMCSwingDepth                = 3;
input int             InpSMCHistoryBars               = 400;
input int             InpSMCOrderBlockLookback        = 15;
input int             InpSMCZoneExtendBars            = 60;
input int             InpSMCMaxStructureMarks         = 18;
input int             InpSMCMaxOrderBlocks            = 8;
input int             InpSMCMaxFVGs                   = 12;
input double          InpSMCEqualLevelTolerancePoints = 80.0;
input bool            InpSMCShowSwingLabels           = true;
input bool            InpSMCShowBOSCHoCH              = true;
input bool            InpSMCShowOrderBlocks           = true;
input bool            InpSMCShowFVG                   = true;
input bool            InpSMCShowLiquidity             = true;
input bool            InpSMCShowPremiumDiscount       = true;
input bool            InpSMCShowPreviousDayLevels     = true;
input bool            InpSMCShowPreviousWeekLevels    = true;
input bool            InpSMCRemoveObjectsOnExit       = true;

input group "07 - ICT TOOLKIT AND TRADE AREAS"
input bool   InpICTEnabled                    = true;
input bool   InpICTShowOTE                    = true;
input double InpICTOTELower                   = 0.62;
input double InpICTOTEUpper                   = 0.79;
input bool   InpICTShowKillzones              = true;
input ENUM_CL_SESSION_CLOCK InpICTSessionClock = ICT_CLOCK_NEW_YORK;  // Clock the session hours below are written in
input int    InpICTBrokerGMTOffsetWinter      = 2;      // Broker server offset from UTC in US winter (2 = GMT+2)
input bool   InpICTBrokerFollowsUSDST         = true;   // Broker shifts +1h while US DST is active
input int    InpICTAsiaStartHour              = 20;     // Defaults are NEW YORK local times
input int    InpICTAsiaEndHour                = 0;      // 0 = midnight (session crosses midnight; handled)
input int    InpICTLondonStartHour            = 2;
input int    InpICTLondonEndHour              = 5;
input int    InpICTNewYorkAMStartHour         = 7;
input int    InpICTNewYorkAMEndHour           = 10;
input int    InpICTNewYorkPMStartHour         = 13;
input int    InpICTNewYorkPMEndHour           = 16;
input bool   InpICTShowOpenLevels             = true;
input bool   InpICTShowMidnightOpen           = true;
input int    InpICTMidnightOpenServerHour     = 0;      // SERVER clock mode only
input int    InpICTMidnightOpenServerMinute   = 0;      // SERVER clock mode only
input bool   InpICTShowDisplacement           = true;
input double InpICTDisplacementBodyATR        = 1.50;   // Candle body vs average recent range
input double InpICTMinBodyPercent             = 0.65;
input int    InpICTMaxDisplacementMarks       = 8;
input bool   InpICTShowConsequentEncroachment = true;
input bool   InpICTShowTradeAreas             = true;
input bool   InpICTRequireDiscountPremium     = true;

input group "08 - SMC/ICT CONFLUENCE GATE (demo orders only)"
input bool InpGateEnabled           = false;   // Master switch
input bool InpGateRequireArea       = true;    // BUY ask inside ICT BUY AREA / SELL bid inside ICT SELL AREA
input bool InpGateRequireOTE        = false;   // Price inside the OTE zone, trade matches structure trend
input bool InpGateRequireTrendAlign = false;   // BUY only after bullish structure, SELL after bearish
input bool InpGateRequireKillzone   = false;   // Only trade inside one of the four killzones
input int  InpGateAreaPaddingPoints = 0;       // Extend area/OTE boundaries by this many points

input group "09 - ENTRY ENGINE"
input ENUM_CL_ENTRY_MODE InpEntryMode   = CL_ENTRY_CONFIRMED_FADE;
input double InpMinMoveATRFraction      = 0.50;   // Burst must also exceed this fraction of M1 ATR (0 = off)
input double InpRetraceFraction         = 0.25;   // Fade only after price gives back this much of the burst
input double InpMaxRetraceFraction      = 0.65;   // ...but not if it already gave back more than this
input int    InpConfirmWindowSeconds    = 8;      // Time allowed for the snap-back after the burst stops
input int    InpConfirmMillis           = 1000;   // Turn check: mid must be lower/higher than this long ago
input int    InpConfirmMinPoints        = 10;     // ...by at least this many points
input int    InpPlanValidSeconds        = 5;      // A confirmed signal stays valid this long (for retries)
input double InpFadeTargetFraction      = 0.80;   // Structure exits: TP = extreme -/+ burst x this
input double InpFadeStopBufferFraction  = 0.15;   // Structure exits: SL = extreme +/- max(1.5 x spread, burst x this)
input double InpMinRewardRisk           = 1.20;   // Structure exits: skip trade if reward:risk is below this
input double InpMaxStructureStopATR     = 2.50;   // Structure exits: skip if stop is wider than this x M1 ATR

input group "10 - COST, REGIME AND CONTEXT FILTERS"
input double InpMaxSpreadToStopRatio    = 0.35;   // Skip if spread > this x stop distance
input double InpMinTPToSpreadRatio      = 2.50;   // Skip if target < this x spread
input double InpMinATRToSpread          = 3.00;   // Skip if M1 ATR < this x spread (dead market)
input double InpMaxM1Efficiency         = 0.65;   // Fades only: skip if M1 trends harder than this (1.0 = off)
input int    InpERBars                  = 10;     // M1 bars for the efficiency ratio
input ENUM_CL_BIAS_MODE InpBiasMode     = CL_BIAS_BLOCK_COUNTER;
input ENUM_TIMEFRAMES   InpBiasTF       = PERIOD_M5;
input int    InpBiasFastEMA             = 20;
input int    InpBiasSlowEMA             = 50;
input bool   InpUseTradeHours           = true;   // BROKER SERVER hours; default avoids the rollover window
input int    InpTradeStartHour          = 1;
input int    InpTradeEndHour            = 22;
input bool   InpUseNewsFilter           = true;   // Live only: Economic Calendar is unavailable in the tester
input int    InpNewsBlockBeforeMin      = 10;
input int    InpNewsBlockAfterMin       = 10;
input int    InpMaxLossStreak           = 3;      // 0 = off
input int    InpLossPauseMinutes        = 15;
input double InpMaxSpreadSpikeRatio     = 2.0;    // Skip if spread > this x rolling average spread (0 = off)
input int    InpFridayCutoffHour        = 20;     // Server hour: no new entries on Friday from here (-1 = off)
input int    InpFridayCloseHour         = 22;     // Server hour: close own positions on Friday from here (-1 = off)

input group "11 - SCALP POSITION MANAGEMENT"
input int    InpEarlyFailSeconds        = 45;     // 0 = off. Cut trades that show no follow-through
input double InpEarlyFailMinMFER        = 0.20;   // "No follow-through" = best excursion below this R and now losing

input group "12 - CHART VISUALS"
input ENUM_CL_VISUAL_THEME InpVisualTheme = CL_THEME_AUTO;  // Colour set for all drawings
input bool   InpSMCFillZones            = true;   // Filled zones (false = outlines only)
input int    InpSMCFontSize             = 8;      // Label font size (5..20)
input bool   InpShowSignalMarkers       = true;   // Arrows where BUY/SELL signals fire (also in signals-only mode)
input bool   InpShowTradeMarkers        = true;   // Entry/exit arrows, SL/TP lines and result line for own trades
input bool   InpShowBurstTracker        = true;   // Live burst start/extreme and fade-trigger zone
input int    InpMaxSignalMarkers        = 60;     // Oldest markers are removed beyond this count (0 = keep all)
input bool   InpShowLegend              = true;   // Colour legend in the lower-left corner
input bool   InpShowPositionOverlay     = true;   // Live entry / SL / TP / P&L lines on open positions
input bool   InpShowSweepSetups         = true;   // Draw SMC sweep setups (entry zone, planned SL/TP)

input group "13 - SMC SWEEP ENTRY ENGINE (InpEntryMode = CL_ENTRY_SMC_SWEEP)"
input ENUM_TIMEFRAMES InpSweepTF          = PERIOD_M5;   // Setup timeframe
input ENUM_TIMEFRAMES InpSweepBiasTF      = PERIOD_H1;   // Structure-bias timeframe
input bool   InpSweepUseBias              = true;        // Only trade with HTF structure (BOS / CHoCH)
input int    InpSweepBiasSwingLen         = 3;           // HTF swing strength (bars each side)
input int    InpSweepBiasLookback         = 300;         // HTF bars analysed
input bool   InpSweepUsePremiumDiscount   = true;        // Longs in HTF discount, shorts in premium
input int    InpSweepLiqLookback          = 20;          // Bars forming the liquidity pool
input int    InpSweepMaxAge               = 15;          // Max age of the sweep candle (bars)
input double InpSweepMinDepthATR          = 0.05;        // Min sweep depth beyond the pool (x ATR)
input int    InpSweepMSSLookback          = 8;           // Internal structure bars for the shift
input ENUM_CL_SWEEP_ZONE InpSweepZone     = CL_ZONE_BEST; // Entry zone (PD array)
input double InpSweepMinFVGATR            = 0.15;        // Min FVG size (x ATR)
input bool   InpSweepUseOTE               = false;       // Clip the zone to the OTE band (group 07 levels)
input int    InpSweepExpiryBars           = 12;          // Setup expires after N setup-TF bars
input double InpSweepSLBufferATR          = 0.10;        // SL buffer beyond the sweep (x ATR)
input double InpSweepMaxSLATR             = 4.0;         // Skip if SL is wider than x ATR (0 = off)
input ENUM_CL_SWEEP_TP InpSweepTPMode     = CL_SWEEP_TP_RR; // Take-profit mode
input double InpSweepRR                   = 2.5;         // Fixed reward:risk (min RR = InpMinRewardRisk)
input bool   InpSweepRequireKillzone      = true;        // Enter only inside the group-07 killzones
input bool   InpSweepUseTickPulse         = true;        // Require tick-pulse confirmation in the zone
input int    InpPulseWindowSec            = 20;          // Pulse window, seconds
input int    InpPulseBaselineSec          = 300;         // Baseline window, seconds
input int    InpPulseMinTicks             = 8;           // Min ticks inside the pulse window
input double InpPulseImbalance            = 0.20;        // Min up/down-tick imbalance (0..1)
input double InpPulseRateMult             = 1.20;        // Pulse tick rate vs baseline (x)

input group "14 - ICT MODELS, PD ARRAYS, BIAS AND MANAGEMENT (v0.90)"
input ENUM_CL_SWEEP_ENTRY InpSweepEntryType = CL_SWE_LIMIT_CE;  // SMC entry: limit at CE / edge / OTE, or market
input ENUM_CL_TIME_MODEL  InpTimeModel      = CL_TIME_EITHER;   // Entry window (needs InpSweepRequireKillzone)
input int    InpSB1StartHour              = 3;          // Silver Bullet 1 start, NY hour (-1 = off)
input int    InpSB2StartHour              = 10;         // Silver Bullet 2 start, NY hour (-1 = off)
input int    InpSB3StartHour              = 14;         // Silver Bullet 3 start, NY hour (-1 = off)
input ENUM_CL_BIAS_ALIGN InpBiasAlign     = CL_ALIGN_PLUS_H4;   // Higher-timeframe structure alignment
input bool   InpUseMidnightOpenPO3        = true;       // Power of 3: buy below / sell above the NY midnight open
input bool   InpRequireKeyLiquidity       = false;      // Sweep must take PDH/PDL, PWH/PWL, Asia, London, CBDR or equal H/L
input double InpKeyLiquidityTolATR        = 0.30;       // Equal highs/lows tolerance (x ATR)
input bool   InpRequireInducement         = false;      // A minor internal swing (IDM) must sit between pool and sweep
input double InpMinDisplacementATR        = 1.0;        // Shift leg needs a candle body >= x ATR (0 = off)
input double InpMinDisplacementBody       = 0.55;       // ...and body / range >= this
input bool   InpRequireHTFPDArray         = false;      // Zone must overlap an HTF FVG / OB in the trade direction
input ENUM_TIMEFRAMES InpHTFPDArrayTF     = PERIOD_H1;  // HTF for the PD-array check
input bool   InpUseSMT                    = false;      // SMT divergence with a correlated symbol
input string InpSMTSymbol                 = "XAGUSD";   // Correlated symbol (exact broker name)
input bool   InpSMTInverse                = false;      // true for inversely correlated symbols (e.g. a DXY index)
input bool   InpTPAtNextLiquidity         = true;       // TP at the nearest liquidity beyond min RR (else fixed RR)
input bool   InpUseStructureTrail         = true;       // Trail SL behind setup-TF swings after InpTrailStartR
input int    InpStructureTrailSwing       = 2;          // Swing strength for structure trailing
input bool   InpUsePartial2               = true;       // Second scale-out (needs InpUsePartialClose)
input double InpPartial2AtR               = 2.0;        // Second scale-out trigger, in R
input double InpPartial2Percent           = 50.0;       // % of the remaining volume
input bool   InpAdaptiveRisk              = true;       // Cut risk after losing streaks / in drawdown
input int    InpRiskCutAfterLosses        = 2;          // Losses in a row (today) before the cut
input double InpRiskCutFactor             = 0.5;        // Risk multiplier while cut
input double InpRiskCutDDPercent          = 3.0;        // Also cut when equity is this % below its peak (0 = off)
input bool   InpShowSessionLevels         = true;       // Asian / London ranges, CBDR + SDs, Silver Bullet windows
input bool   InpShowAdvancedArrays        = true;       // Breakers, mitigation blocks, inverse FVGs, BPRs on the map

input group "15 - STRUCTURE SCALPER, ANY TIME (InpEntryMode = CL_ENTRY_STRUCTURE_SCALP)"
input ENUM_TIMEFRAMES  InpScalpTF            = PERIOD_M1;  // Structure timeframe (attach to this chart)
input int              InpScalpSwingLen      = 3;          // Swing strength: bars each side of a HH/HL/LH/LL
input int              InpScalpLookback      = 300;        // Bars analysed
input ENUM_CL_SS_ENTRY InpScalpEntry         = CL_SS_BOTH; // Entry trigger
input bool             InpScalpStrictHHHL    = true;       // Buys need a real HL (above the previous low), sells a real LH
input double           InpScalpMaxEntryDistATR = 1.5;      // Pullback entry: max distance from the HL/LH (x ATR)
input bool             InpScalpUseHTF        = true;       // Block trades against the HTF structure
input ENUM_TIMEFRAMES  InpScalpHTF           = PERIOD_M15; // HTF for that filter
input bool             InpScalpUseTickPulse  = false;      // Also require tick-pulse confirmation (group 13 settings)
input bool             InpScalpOneTradePerSwing = true;    // Only one trade per protective HL / LH
input double           InpScalpSLBufferATR   = 0.10;       // SL buffer beyond the HL / LH (x ATR)
input double           InpScalpSLSpreadMult  = 1.0;        // ...at least this many spreads
input int              InpScalpMaxSLPoints   = 500;        // Skip if the structural SL is wider (0 = off)
input double           InpScalpMaxSLATR      = 3.0;        // Skip if the SL is wider than x ATR (0 = off)
input double           InpScalpRR            = 1.5;        // Fixed reward:risk
input double           InpScalpMinRR         = 1.2;        // Minimum reward:risk to take the trade
input bool             InpScalpTPAtSwing     = true;       // TP at the last opposite swing (liquidity) when RR allows

//+------------------------------------------------------------------+
//| Globals                                                          |
//+------------------------------------------------------------------+
datetime g_smcLastBar  = 0;
datetime g_smcLastWarn = 0;

TickSample g_ticks[CL_TICK_BUFFER_SIZE];
int        g_tickHead  = -1;
int        g_tickCount = 0;

int        g_atrHandle = INVALID_HANDLE;
datetime   g_currentM1Bar = 0;
datetime   g_atrBarTime = 0;
double     g_atrPrice = 0.0;
double     g_movePoints = 0.0;
double     g_thresholdPoints = 0.0;
double     g_efficiency = 0.0;
double     g_spreadPoints = 0.0;
double     g_lastLots = 0.0;
double     g_lastRiskMoney = 0.0;
int        g_directionalTicks = 0;
int        g_entriesThisBar = 0;
int        g_todayEntries = 0;
int        g_openPositions = 0;
long       g_lastAttemptMsc = 0;
long       g_lastSuccessfulEntryMsc = 0;
long       g_lastJournalSignalBar = 0;
datetime   g_lastBlockLogTime = 0;
string     g_lastBlockReason = "";
string     g_signal = "WAIT";
string     g_status = "Initialising";
double     g_dayStartEquity = 0.0;
int        g_dayKey = 0;
ulong      g_lastBaselineMs = 0;

// Dashboard / cache throttles
ulong      g_lastDashMs = 0;
ulong      g_lastEntryCountMs = 0;
int        g_cachedTodayEntries = 0;
datetime   g_lastCleanup = 0;
datetime   g_lastExitCheck = 0;

// Burst / plan state
int        g_burstDir = 0;
double     g_burstStart = 0.0;
double     g_burstExtreme = 0.0;
long       g_burstLastMsc = 0;
double     g_refMid = 0.0;
int        g_planSide = 0;
double     g_planStart = 0.0;
double     g_planExtreme = 0.0;
long       g_planMsc = 0;

// Context caches
int        g_emaFastHandle = INVALID_HANDLE;
int        g_emaSlowHandle = INVALID_HANDLE;
int        g_bias = 0;
ulong      g_biasMs = 0;
double     g_m1ER = 0.0;
int        g_lossStreak = 0;
datetime   g_lastLossTime = 0;
ulong      g_lossCalcMs = 0;
datetime   g_newsCheckTime = 0;
bool       g_newsNear = false;
bool       g_newsWarned = false;

// SMC/ICT zones published for the confluence gate
bool       g_buyAreaValid = false;
bool       g_sellAreaValid = false;
bool       g_oteValid = false;
double     g_buyAreaTop = 0.0;
double     g_buyAreaBottom = 0.0;
double     g_sellAreaTop = 0.0;
double     g_sellAreaBottom = 0.0;
double     g_oteTop = 0.0;
double     g_oteBottom = 0.0;
int        g_oteSide = 0;
int        g_trendDirection = 0;

// Per-position analytics
PosTrack   g_track[];

// v0.60 additions
bool       g_isTester        = false;
bool       g_canDraw         = true;    // false in a non-visual backtest: no chart to draw on
double     g_spreadAvgPoints = 0.0;     // rolling (EMA) spread in points
long       g_spreadSamples   = 0;
datetime   g_lastGuardClose  = 0;

// v0.70 chart visuals
bool       g_darkTheme     = true;
color      g_chartBg       = clrBlack;
long       g_sigSeq        = 0;
ulong      g_lastTrackerMs = 0;

// v0.80 SMC sweep engine
SweepSetup g_sw;
datetime   g_swUsed[];
datetime   g_swLastBar     = 0;
int        g_swBias        = 0;
double     g_swRangeHigh   = 0.0;
double     g_swRangeLow    = 0.0;
int        g_swAtrHandle   = INVALID_HANDLE;
string     g_swStatus      = "SMC: waiting for the first scan";
string     g_swObjBase     = "";
string     g_pulseText     = "-";

// v0.90
ulong      g_swPendingTicket    = 0;
double     g_swEntryPrice       = 0.0;
datetime   g_swLastPendingCheck = 0;
int        g_biasH4 = 0, g_biasD1 = 0;
double     g_asiaHigh = 0.0, g_asiaLow = 0.0, g_londonHigh = 0.0, g_londonLow = 0.0;
double     g_cbdrHigh = 0.0, g_cbdrLow = 0.0, g_midnightOpen = 0.0;
string     g_smtText = "-";
double     g_equityPeak = 0.0;
int        g_sessTrades[5];
int        g_sessWins[5];
double     g_sessPnl[5];

// v1.00 structure scalper
int        g_ssAtrHandle  = INVALID_HANDLE;
datetime   g_ssLastBar    = 0;
int        g_ssTrend      = 0;
int        g_ssHTF        = 0;
double     g_ssSwH = 0.0, g_ssPrevSwH = 0.0, g_ssSwL = 0.0, g_ssPrevSwL = 0.0;
int        g_ssSide       = 0;          // armed plan side for the current bar
double     g_ssSL         = 0.0;        // protective swing price (HL for buys, LH for sells)
double     g_ssTarget     = 0.0;        // opposite swing liquidity
double     g_ssAtr        = 0.0;
datetime   g_ssSwingTime  = 0;
datetime   g_ssPlanBar    = 0;
datetime   g_ssUsedSwing  = 0;
string     g_ssKind       = "";
string     g_ssStatus     = "Structure: waiting for the first scan";

// Colour remaps: pastel fills / dark text from v0.50 -> readable on the detected theme
color CL_DARK_FROM[]  = {clrLavender, clrLightCyan, clrMistyRose, clrLemonChiffon, clrHoneydew, clrPaleGreen,
                         clrLightSteelBlue, clrDarkGreen, clrMaroon, clrMidnightBlue, clrFireBrick, clrForestGreen,
                         clrDarkViolet, clrSlateBlue, clrBlueViolet, clrGray};
color CL_DARK_TO[]    = {C'95,75,150', C'0,115,125', C'150,65,75', C'135,125,45', C'45,110,65', C'35,130,75',
                         C'65,95,150', clrLimeGreen, clrSalmon, clrLightSkyBlue, clrTomato, clrLightGreen,
                         clrViolet, clrMediumSlateBlue, clrMediumOrchid, clrSilver};
color CL_LIGHT_FROM[] = {clrLimeGreen, clrAqua, clrGold, clrMagenta, clrTurquoise, clrSilver, clrDeepSkyBlue,
                         clrLightSteelBlue};
color CL_LIGHT_TO[]   = {clrGreen, clrDarkCyan, clrDarkGoldenrod, clrDarkMagenta, clrDarkTurquoise, clrGray,
                         clrDodgerBlue, clrSteelBlue};

//+------------------------------------------------------------------+
//| Small helpers                                                    |
//+------------------------------------------------------------------+
long TickMsc(const MqlTick &t)
{
   return (t.time_msc > 0) ? t.time_msc : (long)t.time * 1000;
}

// Throttle clock. Live: wall-clock ms. Tester: simulated tick time, so cached values
// (HTF bias, loss streak, entry count, day baseline) refresh on test time, not real time.
ulong ClockMs()
{
   if(g_isTester)
   {
      MqlTick t;
      if(SymbolInfoTick(_Symbol, t))
         return (ulong)TickMsc(t);
      return (ulong)TimeCurrent() * 1000;
   }
   return GetTickCount64();
}

//+------------------------------------------------------------------+
//| Chart visuals: theme, markers, live burst tracker, legend        |
//+------------------------------------------------------------------+
double Lum(const color c)
{
   uint v = (uint)c;
   return 0.299 * (double)(v & 0xFF) + 0.587 * (double)((v >> 8) & 0xFF) + 0.114 * (double)((v >> 16) & 0xFF);
}

void RefreshTheme()
{
   g_chartBg = (color)ChartGetInteger(0, CHART_COLOR_BACKGROUND);
   if(InpVisualTheme == CL_THEME_DARK)       g_darkTheme = true;
   else if(InpVisualTheme == CL_THEME_LIGHT) g_darkTheme = false;
   else                                      g_darkTheme = (Lum(g_chartBg) < 128.0);
}

color MapColor(const color c, const color &from[], const color &to[])
{
   int n = MathMin(ArraySize(from), ArraySize(to));
   for(int i = 0; i < n; i++)
      if(from[i] == c)
         return to[i];
   return c;
}

color ThemeColor(const color c)
{
   return g_darkTheme ? MapColor(c, CL_DARK_FROM, CL_DARK_TO) : MapColor(c, CL_LIGHT_FROM, CL_LIGHT_TO);
}

color BlendColor(const color c, const color bg, const double w)
{
   uint a = (uint)c, b = (uint)bg;
   int r  = (int)MathRound((double)(a & 0xFF) * w + (double)(b & 0xFF) * (1.0 - w));
   int g  = (int)MathRound((double)((a >> 8) & 0xFF) * w + (double)((b >> 8) & 0xFF) * (1.0 - w));
   int bl = (int)MathRound((double)((a >> 16) & 0xFF) * w + (double)((b >> 16) & 0xFF) * (1.0 - w));
   return (color)(r | (g << 8) | (bl << 16));
}

// Zone fill: theme colour softened toward the chart background so candles stay readable
color FillColor(const color c)
{
   return BlendColor(ThemeColor(c), g_chartBg, g_darkTheme ? 0.60 : 0.65);
}

// Lines and text: theme colour, pushed toward white/black if contrast with the background is too low
color TextColor(const color c)
{
   color t = ThemeColor(c);
   if(MathAbs(Lum(t) - Lum(g_chartBg)) >= 90.0)
      return t;
   return BlendColor(t, g_darkTheme ? clrWhite : clrBlack, 0.45);
}

void InitMarkerSequence()
{
   g_sigSeq = 0;
   string pre = CLSIG_PREFIX + "M";
   for(int i = ObjectsTotal(0, -1, -1) - 1; i >= 0; i--)
   {
      string name = ObjectName(0, i, -1, -1);
      if(StringFind(name, pre) != 0)
         continue;
      long n = StringToInteger(StringSubstr(name, StringLen(pre)));
      if(n > g_sigSeq)
         g_sigSeq = n;
   }
}

// New marker name; removes the marker group that falls out of the InpMaxSignalMarkers window
string NextMarkerBase(const string kind)
{
   g_sigSeq++;
   if(InpMaxSignalMarkers > 0 && g_sigSeq > InpMaxSignalMarkers)
      ObjectsDeleteAll(0, CLSIG_PREFIX + "M" + IntegerToString(g_sigSeq - InpMaxSignalMarkers) + "_");
   return CLSIG_PREFIX + "M" + IntegerToString(g_sigSeq) + "_" + kind;
}

void MarkArrow(const string name, const datetime t, const double price, const int code,
               const color c, const ENUM_ARROW_ANCHOR anchor, const string tip)
{
   if(!ObjectCreate(0, name, OBJ_ARROW, 0, t, price))
      return;
   ObjectSetInteger(0, name, OBJPROP_ARROWCODE, code);
   ObjectSetInteger(0, name, OBJPROP_ANCHOR, anchor);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetInteger(0, name, OBJPROP_WIDTH, 2);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   ObjectSetString(0, name, OBJPROP_TOOLTIP, tip);
}

void MarkLine(const string name, const datetime t1, const double p1, const datetime t2, const double p2,
              const color c, const ENUM_LINE_STYLE style, const int width, const string tip)
{
   if(!ObjectCreate(0, name, OBJ_TREND, 0, t1, p1, t2, p2))
      return;
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetInteger(0, name, OBJPROP_STYLE, style);
   ObjectSetInteger(0, name, OBJPROP_WIDTH, width);
   ObjectSetInteger(0, name, OBJPROP_RAY_RIGHT, false);
   ObjectSetInteger(0, name, OBJPROP_RAY_LEFT, false);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, name, OBJPROP_BACK, false);
   ObjectSetString(0, name, OBJPROP_TOOLTIP, tip);
}

void MarkText(const string name, const datetime t, const double p, const string text,
              const color c, const ENUM_ANCHOR_POINT anchor, const string tip)
{
   if(!ObjectCreate(0, name, OBJ_TEXT, 0, t, p))
      return;
   ObjectSetString(0, name, OBJPROP_TEXT, text);
   ObjectSetString(0, name, OBJPROP_FONT, "Arial");
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, InpSMCFontSize);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetInteger(0, name, OBJPROP_ANCHOR, anchor);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   ObjectSetString(0, name, OBJPROP_TOOLTIP, tip);
}

// Arrow where a signal fired, the burst it is fading, and the SL/TP it would use
void DrawSignalMarker(const int side, const MqlTick &tick)
{
   if(!g_canDraw || !InpShowSignalMarkers || side == 0)
      return;

   string   base  = NextMarkerBase(side > 0 ? "SIGB" : "SIGS");
   datetime t     = (datetime)(TickMsc(tick) / 1000);
   double   price = (side > 0) ? tick.ask : tick.bid;
   string   mode  = InpEnableDemoOrders ? "" : " (signals only)";

   MarkArrow(base, t, price, (side > 0 ? 233 : 234), TextColor(side > 0 ? clrLimeGreen : clrTomato),
             (side > 0 ? ANCHOR_TOP : ANCHOR_BOTTOM),
             StringFormat("%s signal%s | move %.0f pts | efficiency %.2f",
                          (side > 0 ? "BUY" : "SELL"), mode, g_movePoints, g_efficiency));

   if(InpEntryMode == CL_ENTRY_CONFIRMED_FADE && g_planSide == side && g_planStart > 0.0 && g_planExtreme > 0.0)
      MarkLine(base + "_BURST", t, g_planStart, t, g_planExtreme, TextColor(clrOrange), STYLE_SOLID, 3,
               StringFormat("Burst faded: %.0f pts", MathAbs(g_planExtreme - g_planStart) / _Point));

   double sl = 0.0, tp = 0.0;
   bool have = false;
   double spread = tick.ask - tick.bid;
   double brokerDist = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                               (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;
   if(InpEntryMode == CL_ENTRY_STRUCTURE_SCALP)
      have = BuildStructureScalpExits(side, tick, spread, brokerDist, sl, tp);
   else if(InpEntryMode == CL_ENTRY_SMC_SWEEP)
      have = BuildSweepExits(side, tick, spread, brokerDist, sl, tp);
   else if(InpExitMode == CL_EXIT_BURST_STRUCTURE)
      have = BuildBurstStructureExits(side, tick, spread, sl, tp);
   else
   {
      double sd = 0.0, td = 0.0;
      if(GetConfiguredExitDistances(spread, brokerDist, sd, td))
      {
         sl = price - side * sd;
         tp = price + side * td;
         have = true;
      }
   }
   if(have)
   {
      int sec = PeriodSeconds(PERIOD_CURRENT);
      if(sec <= 0) sec = 60;
      datetime t2 = t + sec * 3;
      MarkLine(base + "_SL", t, sl, t2, sl, TextColor(clrTomato), STYLE_DOT, 1,
               "Planned SL " + DoubleToString(sl, _Digits));
      MarkLine(base + "_TP", t, tp, t2, tp, TextColor(clrLimeGreen), STYLE_DOT, 1,
               "Planned TP " + DoubleToString(tp, _Digits));
   }
   ChartRedraw(0);
}

void DrawTradeOpenMarker(const int side, const double price, const double sl, const double tp, const double volume)
{
   if(!g_canDraw || !InpShowTradeMarkers)
      return;
   string   base = NextMarkerBase(side > 0 ? "BUY" : "SELL");
   datetime t    = TimeCurrent();
   int sec = PeriodSeconds(PERIOD_CURRENT);
   if(sec <= 0) sec = 60;
   datetime t2 = t + MathMax(sec * 3, InpMaxHoldingSeconds);

   if(ObjectCreate(0, base, (side > 0 ? OBJ_ARROW_BUY : OBJ_ARROW_SELL), 0, t, price))
   {
      ObjectSetInteger(0, base, OBJPROP_COLOR, TextColor(side > 0 ? clrDodgerBlue : clrTomato));
      ObjectSetInteger(0, base, OBJPROP_WIDTH, 2);
      ObjectSetInteger(0, base, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, base, OBJPROP_HIDDEN, true);
      ObjectSetString(0, base, OBJPROP_TOOLTIP,
                      StringFormat("%s %.2f lots @ %s", (side > 0 ? "BUY" : "SELL"), volume, DoubleToString(price, _Digits)));
   }
   MarkLine(base + "_SL", t, sl, t2, sl, TextColor(clrTomato), STYLE_DASH, 1, "SL " + DoubleToString(sl, _Digits));
   MarkLine(base + "_TP", t, tp, t2, tp, TextColor(clrLimeGreen), STYLE_DASH, 1, "TP " + DoubleToString(tp, _Digits));
   ChartRedraw(0);
}

void DrawTradeCloseMarker(const string posSide, const bool partial, const datetime openedT, const double entryPx,
                          const datetime closeT, const double closePx, const double pnl, const string why)
{
   if(!g_canDraw || !InpShowTradeMarkers)
      return;
   string base = NextMarkerBase(partial ? "PART" : "EXIT");
   color  c    = TextColor(pnl >= 0.0 ? clrLimeGreen : clrTomato);
   string tip  = StringFormat("%s %s %s | P/L %+.2f %s | %s", (partial ? "PARTIAL" : "CLOSE"), posSide,
                              DoubleToString(closePx, _Digits), pnl, AccountInfoString(ACCOUNT_CURRENCY), why);

   if(!partial && openedT > 0 && entryPx > 0.0)
      MarkLine(base + "_PATH", openedT, entryPx, closeT, closePx, c, STYLE_DOT, 1, tip);
   MarkArrow(base, closeT, closePx, (partial ? 159 : 251), c, ANCHOR_BOTTOM, tip);
   MarkText(base + "_PL", closeT, closePx, StringFormat("  %+.2f", pnl), c, ANCHOR_LEFT, tip);
   ChartRedraw(0);
}

void UpsertTrend(const string name, const datetime t1, const double p1, const datetime t2, const double p2,
                 const color c, const ENUM_LINE_STYLE style, const string tip)
{
   if(ObjectFind(0, name) < 0)
   {
      MarkLine(name, t1, p1, t2, p2, c, style, 1, tip);
      return;
   }
   ObjectMove(0, name, 0, t1, p1);
   ObjectMove(0, name, 1, t2, p2);
   ObjectSetString(0, name, OBJPROP_TOOLTIP, tip);
}

void UpsertRect(const string name, const datetime t1, const double top, const datetime t2, const double bottom,
                const color c, const string tip)
{
   if(ObjectFind(0, name) < 0)
   {
      if(!ObjectCreate(0, name, OBJ_RECTANGLE, 0, t1, top, t2, bottom))
         return;
      ObjectSetInteger(0, name, OBJPROP_FILL, true);
      ObjectSetInteger(0, name, OBJPROP_BACK, true);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   }
   else
   {
      ObjectMove(0, name, 0, t1, top);
      ObjectMove(0, name, 1, t2, bottom);
   }
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetString(0, name, OBJPROP_TOOLTIP, tip);
}

void UpsertText(const string name, const datetime t, const double p, const string text,
                const color c, const ENUM_ANCHOR_POINT anchor)
{
   if(ObjectFind(0, name) < 0)
   {
      MarkText(name, t, p, text, c, anchor, text);
      return;
   }
   ObjectMove(0, name, 0, t, p);
   ObjectSetString(0, name, OBJPROP_TEXT, text);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
}

// Live view of the confirmed-fade engine: burst start, extreme and the zone where a fade can trigger
void UpdateBurstTracker()
{
   if(!g_canDraw || !InpShowBurstTracker || InpEntryMode != CL_ENTRY_CONFIRMED_FADE)
      return;
   ulong now = ClockMs();
   if(now - g_lastTrackerMs < 250)
      return;
   g_lastTrackerMs = now;

   string pre = CLSIG_PREFIX + "LIVE_";
   if(g_burstDir == 0 || g_burstStart <= 0.0 || g_burstExtreme <= 0.0)
   {
      if(ObjectFind(0, pre + "START") >= 0)
      {
         ObjectsDeleteAll(0, pre);
         ChartRedraw(0);
      }
      return;
   }

   int sec = PeriodSeconds(PERIOD_CURRENT);
   if(sec <= 0) sec = 60;
   datetime t0 = iTime(_Symbol, PERIOD_CURRENT, 0);
   if(t0 <= 0)
      return;
   datetime t1 = t0 - sec, t2 = t0 + sec * 4;

   double size = (g_burstExtreme - g_burstStart) * g_burstDir;
   if(size <= 0.0)
      return;
   double nearEdge = g_burstExtreme - g_burstDir * size * InpRetraceFraction;
   double farEdge  = g_burstExtreme - g_burstDir * size * InpMaxRetraceFraction;
   bool up = (g_burstDir > 0);

   UpsertRect(pre + "ZONE", t1, MathMax(nearEdge, farEdge), t2, MathMin(nearEdge, farEdge),
              FillColor(up ? clrIndianRed : clrSeaGreen),
              (up ? "SELL fade zone - needs snap-back confirmation" : "BUY fade zone - needs snap-back confirmation"));
   UpsertTrend(pre + "START", t1, g_burstStart, t2, g_burstStart, TextColor(clrSilver), STYLE_DASH, "Burst start");
   UpsertTrend(pre + "EXT", t1, g_burstExtreme, t2, g_burstExtreme, TextColor(clrOrange), STYLE_SOLID, "Burst extreme");
   UpsertText(pre + "TXT", t2, g_burstExtreme,
              StringFormat("%s BURST %.0f pts -> %s fade zone", (up ? "UP" : "DOWN"), size / _Point, (up ? "SELL" : "BUY")),
              TextColor(clrOrange), ANCHOR_LEFT);
   ChartRedraw(0);
}

void LegendLabel(const string name, const int x, const int y, const string text, const color c)
{
   if(!ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0))
      return;
   ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_LOWER);
   ObjectSetInteger(0, name, OBJPROP_ANCHOR, ANCHOR_LEFT_LOWER);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetString(0, name, OBJPROP_FONT, "Arial");
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 8);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetString(0, name, OBJPROP_TEXT, text);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, name, OBJPROP_BACK, false);
}

void LegendRow(const string pre, const int row, const int rows, const string text, const color swatch)
{
   int y = 12 + (rows - 1 - row) * 15;
   string block = ShortToString(0x2588) + ShortToString(0x2588);
   LegendLabel(pre + "S" + IntegerToString(row), 14, y, block, swatch);
   LegendLabel(pre + "T" + IntegerToString(row), 40, y, text, (g_darkTheme ? clrWhiteSmoke : clrBlack));
}

void DrawLegend()
{
   string pre = CLSIG_PREFIX + "LEG_";
   ObjectsDeleteAll(0, pre);
   if(!g_canDraw || !InpShowLegend)
      return;

   const int rows = 17;
   string bg = pre + "BG";
   if(ObjectCreate(0, bg, OBJ_RECTANGLE_LABEL, 0, 0, 0))
   {
      ObjectSetInteger(0, bg, OBJPROP_CORNER, CORNER_LEFT_LOWER);
      ObjectSetInteger(0, bg, OBJPROP_XDISTANCE, 6);
      ObjectSetInteger(0, bg, OBJPROP_YDISTANCE, rows * 15 + 22);
      ObjectSetInteger(0, bg, OBJPROP_XSIZE, 180);
      ObjectSetInteger(0, bg, OBJPROP_YSIZE, rows * 15 + 14);
      ObjectSetInteger(0, bg, OBJPROP_BGCOLOR, (g_darkTheme ? C'24,26,32' : C'246,246,246'));
      ObjectSetInteger(0, bg, OBJPROP_BORDER_TYPE, BORDER_FLAT);
      ObjectSetInteger(0, bg, OBJPROP_COLOR, (g_darkTheme ? C'70,70,85' : C'190,190,190'));
      ObjectSetInteger(0, bg, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, bg, OBJPROP_HIDDEN, true);
      ObjectSetInteger(0, bg, OBJPROP_BACK, false);
   }

   int r = 0;
   LegendRow(pre, r++, rows, "ICT BUY area",              FillColor(clrPaleGreen));
   LegendRow(pre, r++, rows, "ICT SELL area",             FillColor(clrMistyRose));
   LegendRow(pre, r++, rows, "Bullish order block",       FillColor(clrSeaGreen));
   LegendRow(pre, r++, rows, "Bearish order block",       FillColor(clrIndianRed));
   LegendRow(pre, r++, rows, "Bull FVG",                  FillColor(clrTurquoise));
   LegendRow(pre, r++, rows, "Bear FVG",                  FillColor(clrGold));
   LegendRow(pre, r++, rows, "OTE 62-79%",                FillColor(clrLightSteelBlue));
   LegendRow(pre, r++, rows, "Discount (premium = red)",  FillColor(clrHoneydew));
   LegendRow(pre, r++, rows, "Buy-side liquidity",        TextColor(clrMagenta));
   LegendRow(pre, r++, rows, "Sell-side liquidity",       TextColor(clrAqua));
   LegendRow(pre, r++, rows, "BOS / CHoCH up",            TextColor(clrLimeGreen));
   LegendRow(pre, r++, rows, "BOS / CHoCH down",          TextColor(clrOrangeRed));
   LegendRow(pre, r++, rows, "Burst / live fade zone",    TextColor(clrOrange));
   LegendRow(pre, r++, rows, "Signal / trade arrows",     TextColor(clrDodgerBlue));
   LegendRow(pre, r++, rows, "Breaker / mitigation",      FillColor(clrIndianRed));
   LegendRow(pre, r++, rows, "Inverse FVG / BPR",         FillColor(clrOrchid));
   LegendRow(pre, r++, rows, "Asia / London / CBDR, SB",  FillColor(clrLavender));
   ChartRedraw(0);
}

bool Check(const bool ok, const string msg)
{
   if(!ok)
      Print("TickPulse: invalid input - ", msg);
   return ok;
}

bool ValidHour(const int h)
{
   return (h >= 0 && h <= 23);
}

bool ValidateInputs()
{
   return
      // momentum / burst
      Check(InpLookbackSeconds >= 1,                     "InpLookbackSeconds must be >= 1")
   && Check(InpMinMovePoints >= 1,                       "InpMinMovePoints must be >= 1")
   && Check(InpMinDirectionalTicks >= 1,                 "InpMinDirectionalTicks must be >= 1")
   && Check(InpMinDirectionalEfficiency > 0.0 && InpMinDirectionalEfficiency <= 1.0,
                                                         "InpMinDirectionalEfficiency must be in (0,1]")
   && Check(InpMaxSpreadPoints >= 1,                     "InpMaxSpreadPoints must be >= 1")
   && Check(InpSpreadMoveMultiplier > 0.0,               "InpSpreadMoveMultiplier must be > 0")
   && Check(InpMaxEntriesPerM1 >= 1,                     "InpMaxEntriesPerM1 must be >= 1")
   && Check(InpMaxTradesPerDay >= 1,                     "InpMaxTradesPerDay must be >= 1")
   && Check(InpMaxOpenPositions >= 1,                    "InpMaxOpenPositions must be >= 1")
      // stops / targets
   && Check(InpATRPeriod >= 2,                           "InpATRPeriod must be >= 2")
   && Check(InpStopATRMultiplier > 0.0,                  "InpStopATRMultiplier must be > 0")
   && Check(InpStopSpreadMultiplier > 0.0,               "InpStopSpreadMultiplier must be > 0")
   && Check(InpMinStopPoints >= 1,                       "InpMinStopPoints must be >= 1")
   && Check(InpRewardRisk > 0.0,                         "InpRewardRisk must be > 0")
   && Check(InpAdaptiveStopFactor > 0.0,                 "InpAdaptiveStopFactor must be > 0")
   && Check(InpUserStopLossPoints >= 1 && InpUserTakeProfitPoints >= 1,
                                                         "fixed SL/TP points must be >= 1")
   && Check(InpMaxHoldingSeconds >= 0,                   "InpMaxHoldingSeconds must be >= 0")
   && Check(InpBreakEvenAtR > 0.0 && InpBreakEvenLockPoints >= 0,
                                                         "break-even settings invalid")
   && Check(InpTrailStartR > 0.0 && InpTrailATRMultiplier > 0.0,
                                                         "trailing settings invalid")
   && Check(InpDeviationPoints >= 0,                     "InpDeviationPoints must be >= 0")
      // account risk
   && Check(InpRiskPercentPerTrade > 0.0,                "InpRiskPercentPerTrade must be > 0")
   && Check(InpRiskReservePercent >= 0.0 && InpRiskReservePercent < 100.0,
                                                         "InpRiskReservePercent must be in [0,100)")
   && Check(InpMaxCombinedRiskPercent >= InpRiskPercentPerTrade,
                                                         "InpMaxCombinedRiskPercent must be >= InpRiskPercentPerTrade")
   && Check(InpMaxDailyDrawdownPercent > 0.0 && InpMaxDailyDrawdownPercent <= 5.0,
                                                         "InpMaxDailyDrawdownPercent must be in (0,5]")
   && Check(InpFreeMarginBuffer >= 1.0,                  "InpFreeMarginBuffer must be >= 1")
   && Check(InpRetryCooldownSeconds >= 1 && InpTradeCooldownSeconds >= 0,
                                                         "cooldown settings invalid")
      // SMC
   && Check(InpSMCSwingDepth >= 1,                       "InpSMCSwingDepth must be >= 1")
   && Check(InpSMCHistoryBars >= 80,                     "InpSMCHistoryBars must be >= 80")
   && Check(InpSMCOrderBlockLookback >= 1,               "InpSMCOrderBlockLookback must be >= 1")
   && Check(InpSMCZoneExtendBars >= 1,                   "InpSMCZoneExtendBars must be >= 1")
   && Check(InpSMCMaxStructureMarks >= 1,                "InpSMCMaxStructureMarks must be >= 1")
   && Check(InpSMCMaxOrderBlocks >= 0 && InpSMCMaxFVGs >= 0,
                                                         "InpSMCMaxOrderBlocks / InpSMCMaxFVGs must be >= 0")
   && Check(InpSMCEqualLevelTolerancePoints >= 0.0,      "InpSMCEqualLevelTolerancePoints must be >= 0")
      // ICT
   && Check(InpICTOTELower > 0.0 && InpICTOTELower < InpICTOTEUpper && InpICTOTEUpper < 1.0,
                                                         "OTE bounds must satisfy 0 < lower < upper < 1")
   && Check(ValidHour(InpICTAsiaStartHour) && ValidHour(InpICTAsiaEndHour),
                                                         "Asia session hours must be 0..23")
   && Check(ValidHour(InpICTLondonStartHour) && ValidHour(InpICTLondonEndHour),
                                                         "London session hours must be 0..23")
   && Check(ValidHour(InpICTNewYorkAMStartHour) && ValidHour(InpICTNewYorkAMEndHour),
                                                         "New York AM session hours must be 0..23")
   && Check(ValidHour(InpICTNewYorkPMStartHour) && ValidHour(InpICTNewYorkPMEndHour),
                                                         "New York PM session hours must be 0..23")
   && Check(ValidHour(InpICTMidnightOpenServerHour) &&
            InpICTMidnightOpenServerMinute >= 0 && InpICTMidnightOpenServerMinute <= 59,
                                                         "midnight-open server time invalid")
   && Check(InpICTBrokerGMTOffsetWinter >= -12 && InpICTBrokerGMTOffsetWinter <= 14,
                                                         "InpICTBrokerGMTOffsetWinter must be in -12..14")
   && Check(InpICTDisplacementBodyATR > 0.0,             "InpICTDisplacementBodyATR must be > 0")
   && Check(InpICTMinBodyPercent > 0.0 && InpICTMinBodyPercent <= 1.0,
                                                         "InpICTMinBodyPercent must be in (0,1]")
   && Check(InpICTMaxDisplacementMarks >= 0,             "InpICTMaxDisplacementMarks must be >= 0")
      // gate
   && Check(InpGateAreaPaddingPoints >= 0,               "InpGateAreaPaddingPoints must be >= 0")
      // entry engine
   && Check(InpMinMoveATRFraction >= 0.0,                "InpMinMoveATRFraction must be >= 0")
   && Check(InpRetraceFraction > 0.0 && InpRetraceFraction < InpMaxRetraceFraction && InpMaxRetraceFraction < 1.0,
                                                         "retrace fractions must satisfy 0 < min < max < 1")
   && Check(InpConfirmWindowSeconds >= 1 && InpConfirmMillis >= 100 &&
            InpConfirmMinPoints >= 0 && InpPlanValidSeconds >= 1,
                                                         "confirmation timing settings invalid")
   && Check(InpFadeTargetFraction > 0.0 && InpFadeStopBufferFraction >= 0.0 &&
            InpMinRewardRisk > 0.0 && InpMaxStructureStopATR > 0.0,
                                                         "structure exit settings invalid")
      // filters
   && Check(InpMaxSpreadToStopRatio > 0.0 && InpMinTPToSpreadRatio >= 0.0 && InpMinATRToSpread >= 0.0,
                                                         "cost filter ratios invalid")
   && Check(InpMaxM1Efficiency > 0.0 && InpMaxM1Efficiency <= 1.0 && InpERBars >= 3,
                                                         "regime filter settings invalid")
   && Check(InpBiasFastEMA >= 1 && InpBiasSlowEMA > InpBiasFastEMA,
                                                         "InpBiasSlowEMA must be greater than InpBiasFastEMA")
   && Check(ValidHour(InpTradeStartHour) && ValidHour(InpTradeEndHour),
                                                         "trading hours must be 0..23")
   && Check(InpNewsBlockBeforeMin >= 0 && InpNewsBlockAfterMin >= 0,
                                                         "news window minutes must be >= 0")
   && Check(InpMaxLossStreak >= 0 && InpLossPauseMinutes >= 0,
                                                         "loss streak settings invalid")
   && Check(InpEarlyFailSeconds >= 0 && InpEarlyFailMinMFER >= 0.0,
                                                         "early-fail settings invalid")
      // v0.60
   && Check(InpTrailStepPoints >= 0,                     "InpTrailStepPoints must be >= 0")
   && Check(InpPartialAtR > 0.0 && InpPartialPercent > 0.0 && InpPartialPercent < 100.0,
                                                         "partial close: InpPartialAtR > 0 and 0 < InpPartialPercent < 100")
   && Check(InpDailyProfitTargetPercent >= 0.0,          "InpDailyProfitTargetPercent must be >= 0")
   && Check(InpMaxSpreadSpikeRatio == 0.0 || InpMaxSpreadSpikeRatio >= 1.0,
                                                         "InpMaxSpreadSpikeRatio must be 0 (off) or >= 1")
   && Check(InpFridayCutoffHour >= -1 && InpFridayCutoffHour <= 23 &&
            InpFridayCloseHour >= -1 && InpFridayCloseHour <= 23,
                                                         "Friday hours must be -1..23")
      // v0.70
   && Check(InpSMCFontSize >= 5 && InpSMCFontSize <= 20, "InpSMCFontSize must be 5..20")
   && Check(InpMaxSignalMarkers >= 0,                    "InpMaxSignalMarkers must be >= 0")
      // v0.80 SMC sweep engine
   && Check(InpSweepBiasSwingLen >= 1 && InpSweepBiasLookback >= 50 && InpSweepLiqLookback >= 3 &&
            InpSweepMaxAge >= 2 && InpSweepMSSLookback >= 2 && InpSweepExpiryBars >= 1,
                                                         "SMC sweep look-back settings are too small")
   && Check(InpSweepRR > 0.0 && InpSweepSLBufferATR >= 0.0 && InpSweepMaxSLATR >= 0.0 &&
            InpSweepMinFVGATR >= 0.0 && InpSweepMinDepthATR >= 0.0,
                                                         "SMC sweep exit settings invalid")
   && Check(InpPulseWindowSec >= 1 && InpPulseBaselineSec > InpPulseWindowSec && InpPulseMinTicks >= 1 &&
            InpPulseImbalance >= 0.0 && InpPulseImbalance < 1.0 && InpPulseRateMult >= 0.0,
                                                         "tick-pulse settings invalid")
      // v0.90
   && Check(InpSB1StartHour >= -1 && InpSB1StartHour <= 23 && InpSB2StartHour >= -1 && InpSB2StartHour <= 23 &&
            InpSB3StartHour >= -1 && InpSB3StartHour <= 23, "Silver Bullet hours must be -1..23")
   && Check(InpKeyLiquidityTolATR >= 0.0 && InpMinDisplacementATR >= 0.0 &&
            InpMinDisplacementBody >= 0.0 && InpMinDisplacementBody <= 1.0,
                                                         "displacement / key-liquidity settings invalid")
   && Check(InpStructureTrailSwing >= 1,                 "InpStructureTrailSwing must be >= 1")
   && Check(InpPartial2AtR > 0.0 && InpPartial2Percent > 0.0 && InpPartial2Percent < 100.0,
                                                         "second partial settings invalid")
   && Check(InpRiskCutAfterLosses >= 0 && InpRiskCutFactor > 0.0 && InpRiskCutFactor <= 1.0 &&
            InpRiskCutDDPercent >= 0.0,                  "adaptive risk settings invalid")
      // v1.00 structure scalper
   && Check(InpScalpSwingLen >= 1 && InpScalpLookback >= 60, "structure scalper swing / look-back too small")
   && Check(InpScalpMaxEntryDistATR > 0.0 && InpScalpSLBufferATR >= 0.0 && InpScalpSLSpreadMult >= 0.0 &&
            InpScalpMaxSLPoints >= 0 && InpScalpMaxSLATR >= 0.0, "structure scalper stop settings invalid")
   && Check(InpScalpRR > 0.0 && InpScalpMinRR > 0.0 && InpScalpRR >= InpScalpMinRR,
                                                         "structure scalper RR: InpScalpRR must be >= InpScalpMinRR > 0");
}

//+------------------------------------------------------------------+
int OnInit()
{
   g_isTester = (MQLInfoInteger(MQL_TESTER) != 0);
   g_canDraw  = !g_isTester || (MQLInfoInteger(MQL_VISUAL_MODE) != 0);
   RefreshTheme();
   InitMarkerSequence();

   if(!InpDemoOnly)
   {
      Print("TickPulse: InpDemoOnly must remain true. Live-account execution is not supported.");
      return INIT_PARAMETERS_INCORRECT;
   }

   if((ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE) != ACCOUNT_TRADE_MODE_DEMO && InpEnableDemoOrders)
   {
      Print("TickPulse: demo order mode was selected, but this is not a demo account. ",
            "Set InpEnableDemoOrders=false to use the SMC drawings without placing trades.");
      return INIT_FAILED;
   }

   if(InpRequireGoldSymbol && StringFind(_Symbol, "XAUUSD") < 0)
   {
      Print("TickPulse: attach to XAUUSD (any broker prefix/suffix). Current symbol: ", _Symbol);
      return INIT_FAILED;
   }

   if(!ValidateInputs())
      return INIT_PARAMETERS_INCORRECT;

   if(InpExitMode == CL_EXIT_BURST_STRUCTURE && InpEntryMode == CL_ENTRY_RAW_BURST)
   {
      Print("TickPulse: CL_EXIT_BURST_STRUCTURE needs InpEntryMode = CL_ENTRY_CONFIRMED_FADE (SMC mode uses its own exits).");
      return INIT_PARAMETERS_INCORRECT;
   }

   if(InpGateEnabled)
   {
      if(!InpSMCEnabled || !InpICTEnabled ||
         (InpGateRequireArea && !InpICTShowTradeAreas) ||
         (InpGateRequireOTE  && !InpICTShowOTE))
      {
         Print("TickPulse: the gate needs InpSMCEnabled, InpICTEnabled and the matching InpICTShowTradeAreas / ",
               "InpICTShowOTE switched on, because it reads the zones the map computes.");
         return INIT_PARAMETERS_INCORRECT;
      }
   }

   g_atrHandle = iATR(_Symbol, PERIOD_M1, InpATRPeriod);
   if(g_atrHandle == INVALID_HANDLE)
   {
      Print("TickPulse: cannot create M1 ATR. Error=", GetLastError());
      return INIT_FAILED;
   }

   if(InpBiasMode != CL_BIAS_OFF)
   {
      g_emaFastHandle = iMA(_Symbol, InpBiasTF, InpBiasFastEMA, 0, MODE_EMA, PRICE_CLOSE);
      g_emaSlowHandle = iMA(_Symbol, InpBiasTF, InpBiasSlowEMA, 0, MODE_EMA, PRICE_CLOSE);
      if(g_emaFastHandle == INVALID_HANDLE || g_emaSlowHandle == INVALID_HANDLE)
      {
         Print("TickPulse: cannot create bias EMAs. Error=", GetLastError());
         return INIT_FAILED;
      }
   }

   trade.SetExpertMagicNumber(InpMagicNumber);
   trade.SetDeviationInPoints(InpDeviationPoints);
   if(!trade.SetTypeFillingBySymbol(_Symbol))
      Print("TickPulse: warning - CTrade could not auto-select filling mode for ", _Symbol,
            "; OrderCheck will still validate the selected mode.");
   trade.SetAsyncMode(false);

   PrintSymbolDiagnostics();
   RefreshDayBaseline(true);
   RefreshRegime();
   RefreshSMC();
   ZeroMemory(g_sw);
   ArrayResize(g_swUsed, 0);
   if(InpEntryMode == CL_ENTRY_SMC_SWEEP)
   {
      g_swAtrHandle = iATR(_Symbol, InpSweepTF, InpATRPeriod);
      if(g_swAtrHandle == INVALID_HANDLE)
      {
         Print("TickPulse: cannot create the SMC setup-TF ATR. Error=", GetLastError());
         return INIT_FAILED;
      }
      if(GlobalVariableCheck(SweepLastKey()))
         SweepAddUsed((datetime)GlobalVariableGet(SweepLastKey()));
   }
   if(InpEntryMode == CL_ENTRY_STRUCTURE_SCALP)
   {
      g_ssAtrHandle = iATR(_Symbol, InpScalpTF, InpATRPeriod);
      if(g_ssAtrHandle == INVALID_HANDLE)
      {
         Print("TickPulse: cannot create the structure-scalper ATR. Error=", GetLastError());
         return INIT_FAILED;
      }
      if(InpScalpTF != PERIOD_CURRENT && InpScalpTF != (ENUM_TIMEFRAMES)_Period)
         Print("TickPulse: note - the structure scalper runs on ", TfName(InpScalpTF),
               "; attach the EA to that chart to see the same swings it trades.");
   }
   if(InpUseSMT && !SymbolSelect(InpSMTSymbol, true))
      Print("TickPulse: SMT symbol ", InpSMTSymbol, " is not available - SMT checks will fail. Check the exact name.");
   g_equityPeak = GlobalVariableCheck(PeakKey()) ? GlobalVariableGet(PeakKey()) : AccountInfoDouble(ACCOUNT_EQUITY);
   if(!g_isTester)
      DeleteOwnPendingOrders();          // a fresh start never inherits an untracked limit order
   ComputeSessionLevels();
   DrawLegend();
   EventSetTimer(1);
   g_status = InpEnableDemoOrders ? "DEMO AUTO ARMED - waiting for burst" : "SIGNALS ONLY - no orders will be sent";

   Print("CandleLab TickPulse SMC+ICT v", CL_VERSION, " initialised on ", _Symbol,
         " | entry mode=", EngineName(),
         " | exit mode=", EnumToString(InpExitMode),
         " | DEMO ONLY | orders enabled=", InpEnableDemoOrders);
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();
   if(!g_isTester)
      DeleteOwnPendingOrders();          // never leave an unmanaged limit order behind
   if(g_atrHandle != INVALID_HANDLE)     IndicatorRelease(g_atrHandle);
   if(g_emaFastHandle != INVALID_HANDLE) IndicatorRelease(g_emaFastHandle);
   if(g_emaSlowHandle != INVALID_HANDLE) IndicatorRelease(g_emaSlowHandle);
   if(g_swAtrHandle != INVALID_HANDLE)   IndicatorRelease(g_swAtrHandle);
   if(g_ssAtrHandle != INVALID_HANDLE)   IndicatorRelease(g_ssAtrHandle);
   // In the tester the drawings stay, so the finished visual test can still be inspected.
   if(InpSMCRemoveObjectsOnExit && !g_isTester)
   {
      DeleteSMCObjects();
      ObjectsDeleteAll(0, CLSIG_PREFIX);
   }
   else
   {
      ObjectsDeleteAll(0, CLSIG_PREFIX + "LEG_");
      ObjectsDeleteAll(0, CLSIG_PREFIX + "LIVE_");
   }
   Comment("");
}

//+------------------------------------------------------------------+
// Re-colour everything when the chart background changes (e.g. switching to a light template)
void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(id != CHARTEVENT_CHART_CHANGE)
      return;
   color bg = (color)ChartGetInteger(0, CHART_COLOR_BACKGROUND);
   if(bg == g_chartBg)
      return;
   RefreshTheme();
   g_smcLastBar = 0;                 // force a full redraw in the new colours
   RefreshSMC();
   DrawLegend();
}

//+------------------------------------------------------------------+
void OnTimer()
{
   RefreshDayBaseline(false);
   RefreshSMC();
   DrawICTExitPreview();
   DrawPositionOverlay();
   UpdateEquityPeak();
   UpdateDashboard(true);

   datetime now = TimeCurrent();
   if(now - g_lastCleanup >= 60)
   {
      CleanupRiskGlobals();
      g_lastCleanup = now;
   }
   if(now - g_lastExitCheck >= 3600 && g_atrPrice > 0.0)
   {
      CheckExitFeasibility();
      g_lastExitCheck = now;
   }
}

//+------------------------------------------------------------------+
void OnTick()
{
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick) || tick.bid <= 0.0 || tick.ask <= 0.0 || tick.ask < tick.bid)
   {
      g_signal = "WAIT";
      g_status = "Waiting for a valid Bid/Ask quote";
      UpdateDashboard();
      return;
   }

   RefreshDayBaseline(false);
   CheckAccountGuards();
   ManageOpenPositions(tick);
   AddTickSample(tick);
   RefreshSMC();                 // returns at once unless a new SMC bar has opened
   UpdateSweepEngine(tick);      // SMC sweep mode only: new-bar scan + invalidation
   ManageSweepPending(tick);     // SMC limit entries: place / keep / cancel the working order

   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   if(point <= 0.0)
   {
      g_status = "Invalid broker point size";
      UpdateDashboard();
      return;
   }

   g_spreadPoints = (tick.ask - tick.bid) / point;
   datetime barTime = iTime(_Symbol, PERIOD_M1, 0);
   if(barTime <= 0)
   {
      g_status = "Waiting for M1 history";
      UpdateDashboard();
      return;
   }

   if(barTime != g_currentM1Bar)
   {
      g_currentM1Bar = barTime;
      g_entriesThisBar = 0;
      g_signal = "WAIT";
      g_lastAttemptMsc = 0;
      g_movePoints = 0.0;
      g_efficiency = 0.0;
      g_directionalTicks = 0;
      g_status = "New M1 candle - collecting rolling tick sample";
      RefreshATR(true);
      RefreshRegime();
      ComputeSessionLevels();
   }
   else
   {
      RefreshATR(false);
   }

   int side = GetEntrySignal(tick);
   UpdateBurstTracker();

   if(side == 1)       g_signal = "BUY";
   else if(side == -1) g_signal = "SELL";
   else                g_signal = "WAIT";

   if(side == 0)
   {
      if(InpEntryMode == CL_ENTRY_STRUCTURE_SCALP && g_tickCount >= 3)
         g_status = g_ssStatus;
      else if(InpEntryMode == CL_ENTRY_SMC_SWEEP && g_tickCount >= 3)
         g_status = g_swStatus;
      else if(g_tickCount < 3 || g_atrPrice <= 0.0)
         g_status = "Warming up: collecting ticks / ATR history";
      else if(g_spreadPoints > InpMaxSpreadPoints)
         g_status = StringFormat("Spread filter: %.1f > %d points", g_spreadPoints, InpMaxSpreadPoints);
      else if(g_burstDir != 0)
         g_status = (g_burstDir > 0 ? "UP" : "DOWN") + " burst armed - waiting for exhaustion and snap-back";
      else
         g_status = "No confirmed burst - waiting";
      UpdateDashboard();
      return;
   }

   // Log a signal once per candle, even when the mode is signals-only.
   if((long)barTime != g_lastJournalSignalBar)
   {
      string detail = StringFormat("move=%.1f points; threshold=%.1f; efficiency=%.2f; directional_ticks=%d",
                                   g_movePoints, g_thresholdPoints, g_efficiency, g_directionalTicks);
      if(InpEntryMode == CL_ENTRY_CONFIRMED_FADE && g_planSide != 0)
         detail += StringFormat("; burst_start=%.*f; burst_extreme=%.*f", _Digits, g_planStart, _Digits, g_planExtreme);
      JournalEvent("SIGNAL", g_signal, tick.ask, 0.0, 0.0, 0.0, 0.0, detail);
      DrawSignalMarker(side, tick);
      g_lastJournalSignalBar = (long)barTime;
   }

   if(!InpEnableDemoOrders)
   {
      g_status = "Signal detected - SIGNALS ONLY mode; no order sent";
      UpdateDashboard();
      return;
   }

   if(g_entriesThisBar >= InpMaxEntriesPerM1)
   {
      g_status = "Per-candle entry limit reached";
      UpdateDashboard();
      return;
   }

   long nowMsc = TickMsc(tick);
   if(g_lastSuccessfulEntryMsc > 0 && nowMsc - g_lastSuccessfulEntryMsc < (long)InpTradeCooldownSeconds * 1000)
   {
      g_status = "Trade cooldown active";
      UpdateDashboard();
      return;
   }
   if(g_lastAttemptMsc > 0 && nowMsc - g_lastAttemptMsc < (long)InpRetryCooldownSeconds * 1000)
   {
      UpdateDashboard();
      return;
   }

   g_lastAttemptMsc = nowMsc;
   TryOpenTrade(side, tick);
   UpdateDashboard();
}

//+------------------------------------------------------------------+
//| Closed-trade journal with MFE / MAE for tuning                   |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans, const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD || trans.deal == 0)
      return;
   if(!HistoryDealSelect(trans.deal))
      return;
   if((ulong)HistoryDealGetInteger(trans.deal, DEAL_MAGIC) != InpMagicNumber ||
      HistoryDealGetString(trans.deal, DEAL_SYMBOL) != _Symbol)
      return;

   long entry = HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
   if(entry == DEAL_ENTRY_IN)
   {
      OnOwnEntryDeal(trans.deal);            // limit-order fills
      return;
   }
   if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_OUT_BY && entry != DEAL_ENTRY_INOUT)
      return;

   ulong posId = (ulong)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID);
   double pnl = HistoryDealGetDouble(trans.deal, DEAL_PROFIT) + HistoryDealGetDouble(trans.deal, DEAL_SWAP) +
                HistoryDealGetDouble(trans.deal, DEAL_COMMISSION) + HistoryDealGetDouble(trans.deal, DEAL_FEE);
   string posSide = ((ENUM_DEAL_TYPE)HistoryDealGetInteger(trans.deal, DEAL_TYPE) == DEAL_TYPE_SELL) ? "BUY" : "SELL";
   string reason = EnumToString((ENUM_DEAL_REASON)HistoryDealGetInteger(trans.deal, DEAL_REASON));
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double dealVolume = HistoryDealGetDouble(trans.deal, DEAL_VOLUME);
   double dealPrice = HistoryDealGetDouble(trans.deal, DEAL_PRICE);
   datetime dealTime = (datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME);

   bool stillOpen = PositionIdIsOpen(posId);    // true after a partial close
   int ti = TrackIndex(posId, false);
   double mfe = 0.0, mae = 0.0, risk = 0.0;
   string tag = "";
   long held = 0;
   double entryPx = 0.0;
   datetime openedT = 0;
   if(ti >= 0)
   {
      entryPx = g_track[ti].entry;
      openedT = g_track[ti].opened;
      mfe = g_track[ti].mfe;
      mae = g_track[ti].mae;
      risk = g_track[ti].initRisk;
      tag = g_track[ti].tag;
      if(g_track[ti].opened > 0)
         held = (long)(dealTime - g_track[ti].opened);
   }

   JournalEvent(stillOpen ? "PARTIAL_CLOSED" : "TRADE_CLOSED", posSide, dealPrice, 0.0, 0.0, dealVolume, 0.0,
                StringFormat("pnl=%.2f; reason=%s; tag=%s; held=%I64ds; MFE=%.0fpts(%.2fR); MAE=%.0fpts(%.2fR)",
                             pnl, reason, tag, held,
                             (point > 0.0 ? mfe / point : 0.0), (risk > 0.0 ? mfe / risk : 0.0),
                             (point > 0.0 ? mae / point : 0.0), (risk > 0.0 ? mae / risk : 0.0)));

   DrawTradeCloseMarker(posSide, stillOpen, openedT, entryPx, dealTime, dealPrice, pnl, reason);
   DrawPositionOverlay();
   double positionTotal = pnl;
   if(ti >= 0)
   {
      g_track[ti].realized += pnl;
      positionTotal = g_track[ti].realized;
   }
   if(!stillOpen)
      RecordSessionResult((openedT > 0 ? openedT : dealTime), positionTotal);

   if(!stillOpen)
   {
      TrackRemove(posId);
      GlobalVariableDel(InitialRiskKey(posId));
      GlobalVariableDel(PartialKey(posId));
      GlobalVariableDel(Partial2Key(posId));
   }
   RefreshLossStreak(true);
   CountTodayEntriesCached(true);
}

//+------------------------------------------------------------------+
void PrintSymbolDiagnostics()
{
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   long stops = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   long freeze = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   PrintFormat("TickPulse symbol check | %s | digits=%d | point=%.*f | tick_size=%.*f | tick_value=%.5f | min_lot=%.3f | lot_step=%.3f | stops=%d pts | freeze=%d pts | max_spread=%d pts",
               _Symbol, digits, digits, point, digits, tickSize,
               tickValue, minLot, lotStep, (int)stops, (int)freeze, InpMaxSpreadPoints);
}

//+------------------------------------------------------------------+
void AddTickSample(const MqlTick &tick)
{
   g_tickHead = (g_tickHead + 1) % CL_TICK_BUFFER_SIZE;
   g_ticks[g_tickHead].time_msc = TickMsc(tick);
   g_ticks[g_tickHead].bid = tick.bid;
   g_ticks[g_tickHead].ask = tick.ask;
   g_ticks[g_tickHead].mid = (tick.bid + tick.ask) * 0.5;
   if(g_tickCount < CL_TICK_BUFFER_SIZE)
      g_tickCount++;

   double pt = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   if(pt > 0.0)
   {
      double sp = (tick.ask - tick.bid) / pt;
      g_spreadSamples++;
      double alpha = (g_spreadSamples < 50) ? 1.0 / (double)g_spreadSamples : 0.02;
      g_spreadAvgPoints += alpha * (sp - g_spreadAvgPoints);
   }
}

//+------------------------------------------------------------------+
//| Burst detector: +1 up-burst, -1 down-burst, 0 none               |
//+------------------------------------------------------------------+
int GetMomentumSignal(const MqlTick &current)
{
   g_movePoints = 0.0;
   g_thresholdPoints = 0.0;
   g_efficiency = 0.0;
   g_directionalTicks = 0;

   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   if(point <= 0.0 || g_tickCount < 3)
      return 0;

   long currentMsc = TickMsc(current);
   long requiredAge = (long)InpLookbackSeconds * 1000;
   int referenceIndex = -1;
   for(int step = 1; step < g_tickCount; step++)
   {
      int idx = (g_tickHead - step + CL_TICK_BUFFER_SIZE) % CL_TICK_BUFFER_SIZE;
      if(currentMsc - g_ticks[idx].time_msc >= requiredAge)
      {
         referenceIndex = idx;
         break;
      }
   }
   if(referenceIndex < 0)
      return 0; // Do not trade until the full rolling window is populated.

   TickSample reference = g_ticks[referenceIndex];
   g_refMid = reference.mid;

   double netMove = (current.bid + current.ask) * 0.5 - reference.mid;
   g_movePoints = netMove / point;
   double atrPoints = (g_atrPrice > 0.0) ? g_atrPrice / point : 0.0;
   g_thresholdPoints = MathMax(MathMax((double)InpMinMovePoints, g_spreadPoints * InpSpreadMoveMultiplier),
                               atrPoints * InpMinMoveATRFraction);

   int steps = (g_tickHead - referenceIndex + CL_TICK_BUFFER_SIZE) % CL_TICK_BUFFER_SIZE;
   if(steps < InpMinDirectionalTicks)
      return 0;

   double totalAbsoluteMove = 0.0;
   int upMoves = 0;
   int downMoves = 0;
   double previousMid = reference.mid;
   for(int k = 1; k <= steps; k++)
   {
      int idx = (referenceIndex + k) % CL_TICK_BUFFER_SIZE;
      double nextMid = g_ticks[idx].mid;
      double delta = nextMid - previousMid;
      totalAbsoluteMove += MathAbs(delta);
      if(delta > point * 0.05) upMoves++;
      else if(delta < -point * 0.05) downMoves++;
      previousMid = nextMid;
   }

   if(totalAbsoluteMove > 0.0)
      g_efficiency = MathAbs(netMove) / totalAbsoluteMove;

   // Both sides of the quote must move with direction. This reduces false signals
   // caused mainly by a temporary spread widening or only one side updating.
   double sideConfirmation = g_thresholdPoints * point * 0.25;
   bool bidAskUp = (current.bid - reference.bid >= sideConfirmation &&
                    current.ask - reference.ask >= sideConfirmation);
   bool bidAskDown = (reference.bid - current.bid >= sideConfirmation &&
                      reference.ask - current.ask >= sideConfirmation);

   if(g_spreadPoints > InpMaxSpreadPoints)
      return 0;

   if(g_movePoints >= g_thresholdPoints && bidAskUp &&
      upMoves >= InpMinDirectionalTicks && g_efficiency >= InpMinDirectionalEfficiency)
      return 1;

   if(g_movePoints <= -g_thresholdPoints && bidAskDown &&
      downMoves >= InpMinDirectionalTicks && g_efficiency >= InpMinDirectionalEfficiency)
      return -1;

   return 0;
}

//+------------------------------------------------------------------+
//| Entry state machine: burst -> exhaustion -> snap-back -> fade    |
//+------------------------------------------------------------------+
void ResetBurst()
{
   g_burstDir = 0;
   g_burstStart = 0.0;
   g_burstExtreme = 0.0;
   g_burstLastMsc = 0;
}

double MidAgo(const long nowMsc, const long ageMs)
{
   for(int step = 1; step < g_tickCount; step++)
   {
      int idx = (g_tickHead - step + CL_TICK_BUFFER_SIZE) % CL_TICK_BUFFER_SIZE;
      if(nowMsc - g_ticks[idx].time_msc >= ageMs)
         return g_ticks[idx].mid;
   }
   return 0.0;
}

// Returns the TRADE side: +1 BUY, -1 SELL, 0 none.
int GetEntrySignal(const MqlTick &tick)
{
   int burstSide = GetMomentumSignal(tick);          // +1 up-burst, -1 down-burst, 0 none

   if(InpEntryMode == CL_ENTRY_STRUCTURE_SCALP)
      return GetStructureSignal(tick);
   if(InpEntryMode == CL_ENTRY_SMC_SWEEP)            // burst stats still feed the dashboard
      return GetSweepSignal(tick);

   if(InpEntryMode == CL_ENTRY_RAW_BURST)            // legacy behaviour
   {
      int s = burstSide;
      if(InpReverseMomentumSignals && s != 0)
         s = -s;
      return s;
   }

   // CONFIRMED FADE (ignores InpReverseMomentumSignals: it always fades the burst)
   long   now    = TickMsc(tick);
   double mid    = (tick.bid + tick.ask) * 0.5;
   double point  = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double spread = tick.ask - tick.bid;

   // A confirmed plan stays valid briefly so a cooldown can't swallow it permanently
   if(g_planSide != 0)
   {
      if(now - g_planMsc <= (long)InpPlanValidSeconds * 1000)
         return g_planSide;
      g_planSide = 0;
   }

   // Arm on a new burst; keep re-arming while the burst continues
   if(burstSide != 0)
   {
      if(g_burstDir != burstSide)
      {
         g_burstDir     = burstSide;
         g_burstStart   = (g_refMid > 0.0) ? g_refMid : mid;
         g_burstExtreme = mid;
      }
      g_burstLastMsc = now;
   }
   if(g_burstDir == 0)
      return 0;

   // Track the extreme
   if(g_burstDir > 0) g_burstExtreme = MathMax(g_burstExtreme, mid);
   else               g_burstExtreme = MathMin(g_burstExtreme, mid);

   // Expire if no snap-back arrives in time
   if(now - g_burstLastMsc > (long)InpConfirmWindowSeconds * 1000)
   {
      ResetBurst();
      return 0;
   }

   double size     = (g_burstExtreme - g_burstStart) * g_burstDir;   // burst size (price)
   double pullback = (g_burstExtreme - mid) * g_burstDir;            // how far price gave back
   if(size <= spread * 3.0)
      return 0;
   if(pullback > size * InpMaxRetraceFraction)                       // already reversed too far: late
   {
      ResetBurst();
      return 0;
   }
   if(pullback < size * InpRetraceFraction || pullback < spread)     // not exhausted yet
      return 0;

   // Turn confirmation: price must now be moving against the burst
   double ago = MidAgo(now, (long)InpConfirmMillis);
   if(ago <= 0.0 || (mid - ago) * g_burstDir > -(double)InpConfirmMinPoints * point)
      return 0;

   g_planSide    = -g_burstDir;
   g_planStart   = g_burstStart;
   g_planExtreme = g_burstExtreme;
   g_planMsc     = now;
   ResetBurst();
   return g_planSide;
}

//+------------------------------------------------------------------+
void RefreshATR(const bool force)
{
   datetime bar = iTime(_Symbol, PERIOD_M1, 0);
   if(!force && bar == g_atrBarTime && g_atrPrice > 0.0)
      return;

   g_atrBarTime = bar;
   g_atrPrice = 0.0;
   if(g_atrHandle == INVALID_HANDLE || BarsCalculated(g_atrHandle) < InpATRPeriod + 2)
      return;

   double values[1];
   if(CopyBuffer(g_atrHandle, 0, 1, 1, values) == 1 && values[0] > 0.0)
      g_atrPrice = values[0];
}

//+------------------------------------------------------------------+
// Kaufman efficiency ratio over the last N closed M1 bars (0 = pure chop, 1 = straight line)
void RefreshRegime()
{
   int n = MathMax(3, InpERBars);
   double closes[];
   if(CopyClose(_Symbol, PERIOD_M1, 1, n + 1, closes) != n + 1)
   {
      g_m1ER = 0.0;
      return;
   }
   double path = 0.0;
   for(int i = 1; i <= n; i++)
      path += MathAbs(closes[i] - closes[i - 1]);
   g_m1ER = (path > 0.0) ? MathAbs(closes[n] - closes[0]) / path : 0.0;
}

//+------------------------------------------------------------------+
int GetHTFBias(const MqlTick &tick)
{
   if(InpBiasMode == CL_BIAS_OFF)
      return 0;
   ulong now = ClockMs();
   if(now - g_biasMs < 5000)
      return g_bias;
   g_biasMs = now;

   double f[1], s[1];
   if(g_emaFastHandle == INVALID_HANDLE || g_emaSlowHandle == INVALID_HANDLE ||
      CopyBuffer(g_emaFastHandle, 0, 0, 1, f) != 1 || CopyBuffer(g_emaSlowHandle, 0, 0, 1, s) != 1)
   {
      g_bias = 0;
      return 0;
   }
   double mid = (tick.bid + tick.ask) * 0.5;
   if(f[0] > s[0] && mid > s[0])      g_bias = 1;
   else if(f[0] < s[0] && mid < s[0]) g_bias = -1;
   else                               g_bias = 0;
   return g_bias;
}

//+------------------------------------------------------------------+
//| Exit distances                                                   |
//+------------------------------------------------------------------+
bool GetConfiguredExitDistances(const double spreadPrice, const double minBrokerDistance,
                                double &stopDistance, double &targetDistance)
{
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   if(point <= 0.0)
      return false;

   // Structure exits are built per trade from the burst (BuildBurstStructureExits).
   if(InpExitMode == CL_EXIT_BURST_STRUCTURE)
      return false;

   if(InpExitMode == CL_EXIT_FIXED_POINTS)
   {
      stopDistance = (double)InpUserStopLossPoints * point;
      targetDistance = (double)InpUserTakeProfitPoints * point;
      return (stopDistance > 0.0 && targetDistance > 0.0);
   }

   if(g_atrPrice <= 0.0)
      return false;

   if(InpExitMode == CL_EXIT_HOLDING_ADAPTIVE)
   {
      double holdMinutes  = MathMax(1.0, (InpMaxHoldingSeconds > 0 ? InpMaxHoldingSeconds : 240) / 60.0);
      double expectedMove = g_atrPrice * MathSqrt(holdMinutes);
      stopDistance = MathMax(expectedMove * InpAdaptiveStopFactor,
                     MathMax(spreadPrice * InpStopSpreadMultiplier,
                     MathMax((double)InpMinStopPoints * point,
                             spreadPrice + minBrokerDistance + 3.0 * point)));
      targetDistance = stopDistance * InpRewardRisk;
      return (stopDistance > 0.0 && targetDistance > 0.0);
   }

   // CL_EXIT_ATR_REWARD_RISK
   stopDistance = MathMax(g_atrPrice * InpStopATRMultiplier,
                  MathMax(spreadPrice * InpStopSpreadMultiplier,
                  MathMax((double)InpMinStopPoints * point,
                          spreadPrice + minBrokerDistance + 3.0 * point)));
   targetDistance = stopDistance * InpRewardRisk;
   return (stopDistance > 0.0 && targetDistance > 0.0);
}

//+------------------------------------------------------------------+
bool BuildBurstStructureExits(const int side, const MqlTick &tick, const double spreadPrice,
                              double &sl, double &tp)
{
   if(g_planSide != side)
      return false;

   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0.0) tickSize = point;

   double burst = MathAbs(g_planExtreme - g_planStart);
   if(burst <= 0.0)
      return false;

   double entry  = (side > 0) ? tick.ask : tick.bid;
   double buffer = MathMax(spreadPrice * 1.5, burst * InpFadeStopBufferFraction);

   if(side < 0)   // SELL: fading an up-burst
   {
      sl = RoundUpToTick(g_planExtreme + buffer, tickSize);
      tp = RoundDownToTick(g_planExtreme - burst * InpFadeTargetFraction, tickSize);
      if(!(tp < entry && sl > entry)) return false;
   }
   else           // BUY: fading a down-burst
   {
      sl = RoundDownToTick(g_planExtreme - buffer, tickSize);
      tp = RoundUpToTick(g_planExtreme + burst * InpFadeTargetFraction, tickSize);
      if(!(tp > entry && sl < entry)) return false;
   }
   sl = NormalizeDouble(sl, digits);
   tp = NormalizeDouble(tp, digits);

   double risk   = MathAbs(entry - sl);
   double reward = MathAbs(tp - entry);
   if(risk <= 0.0 || reward <= 0.0)
      return false;
   if(reward / risk < InpMinRewardRisk)
      return false;
   if(g_atrPrice > 0.0 && risk > g_atrPrice * InpMaxStructureStopATR)
      return false;
   return true;
}

//+------------------------------------------------------------------+
// Warns in the log when the configured TP / break-even can't realistically be reached before the time exit.
void CheckExitFeasibility()
{
   if(InpMaxHoldingSeconds <= 0 || g_atrPrice <= 0.0)
      return;
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   MqlTick tick;
   if(point <= 0.0 || !SymbolInfoTick(_Symbol, tick))
      return;

   double stopDist = 0.0, tpDist = 0.0;
   if(!GetConfiguredExitDistances(tick.ask - tick.bid, 0.0, stopDist, tpDist))
      return;

   double expected = g_atrPrice * MathSqrt(MathMax(1.0, InpMaxHoldingSeconds / 60.0));
   if(expected <= 0.0)
      return;

   double tpRatio = tpDist / expected;
   double beRatio = InpUseBreakEven ? (InpBreakEvenAtR * stopDist / expected) : 0.0;
   if(tpRatio > 1.5 || beRatio > 1.5)
      PrintFormat("TickPulse: exit check - TP %.0f pts is %.1fx the typical move over the %d s hold (%.0f pts); "
                  "break-even trigger is %.1fx. Most trades will end on the time exit. "
                  "Consider InpExitMode=CL_EXIT_BURST_STRUCTURE / CL_EXIT_HOLDING_ADAPTIVE or a longer InpMaxHoldingSeconds.",
                  tpDist / point, tpRatio, InpMaxHoldingSeconds, expected / point, beRatio);
}

//+------------------------------------------------------------------+
string TradeComment(const int side)
{
   string kind = (InpEntryMode == CL_ENTRY_STRUCTURE_SCALP) ? "STRUCT " :
                 (InpEntryMode == CL_ENTRY_SMC_SWEEP) ? "SMC " :
                 ((InpEntryMode == CL_ENTRY_CONFIRMED_FADE || InpReverseMomentumSignals) ? "FADE " : "MOM ");
   return StringFormat("CL TickPulse %s%s", kind, side > 0 ? "BUY" : "SELL");
}

//+------------------------------------------------------------------+
void TryOpenTrade(const int side, const MqlTick &tick)
{
   if((ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE) != ACCOUNT_TRADE_MODE_DEMO)
   {
      Block("DEMO ACCOUNT REQUIRED - order cancelled");
      return;
   }
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED) ||
      !AccountInfoInteger(ACCOUNT_TRADE_ALLOWED))
   {
      Block("Trading permission disabled - check Algo Trading and account permissions");
      return;
   }

   if(InpExitMode != CL_EXIT_FIXED_POINTS && g_atrPrice <= 0.0)
   {
      Block("ATR history not ready; EA will retry after cooldown");
      return;
   }

   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(point <= 0.0 || equity <= 0.0)
   {
      Block("Invalid point size or account equity");
      return;
   }

   double atrPoints = g_atrPrice / point;
   if(InpMinATRPoints > 0 && atrPoints < InpMinATRPoints)
   {
      Block(StringFormat("ATR too low: %.1f < %d points", atrPoints, InpMinATRPoints));
      return;
   }
   if(InpMaxATRPoints > 0 && atrPoints > InpMaxATRPoints)
   {
      Block(StringFormat("ATR too high: %.1f > %d points", atrPoints, InpMaxATRPoints));
      return;
   }

   if(g_spreadPoints > InpMaxSpreadPoints)
   {
      Block(StringFormat("Spread too high: %.1f > %d points", g_spreadPoints, InpMaxSpreadPoints));
      return;
   }
   if(InpMaxSpreadSpikeRatio > 0.0 && g_spreadSamples >= 50 && g_spreadAvgPoints > 0.0 &&
      g_spreadPoints > g_spreadAvgPoints * InpMaxSpreadSpikeRatio)
   {
      Block("Spread spike: current spread is far above its rolling average");
      return;
   }

   string filterReason = "";
   if(!PassesEntryFilters(side, tick, filterReason))
   {
      Block(filterReason);
      return;
   }
   if(!PassesConfluenceGate(side, tick, filterReason))
   {
      Block(filterReason);
      return;
   }

   double openRisk = 0.0;
   double openPnl = 0.0;
   int ownPositions = 0;
   bool foreignPosition = false;
   GetOpenExposure(openRisk, openPnl, ownPositions, foreignPosition);
   g_openPositions = ownPositions;

   if(InpBlockForeignSymbolTrade && foreignPosition)
   {
      Block("Another EA/manual position exists on this symbol; blocked to avoid netting/ownership conflict");
      return;
   }

   ENUM_ACCOUNT_MARGIN_MODE marginMode = (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE);
   if(marginMode != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING && ownPositions > 0)
   {
      Block("Netting account already has a position on this symbol; no stacking");
      return;
   }

   if(ownPositions >= InpMaxOpenPositions)
   {
      Block(StringFormat("Maximum open positions reached: %d", InpMaxOpenPositions));
      return;
   }

   int todaysEntries = CountTodayEntries();     // uncached: this enforces the daily cap
   g_todayEntries = todaysEntries;
   if(todaysEntries >= InpMaxTradesPerDay)
   {
      Block(StringFormat("Daily entry cap reached: %d", InpMaxTradesPerDay));
      return;
   }

   double dayLossMoney = MathMax(0.0, g_dayStartEquity - equity);
   double dayLossLimit = g_dayStartEquity * InpMaxDailyDrawdownPercent / 100.0;
   if(dayLossMoney >= dayLossLimit)
   {
      Block(StringFormat("Daily equity drawdown limit reached: %.2f / %.2f %s",
                         dayLossMoney, dayLossLimit, AccountInfoString(ACCOUNT_CURRENCY)));
      return;
   }
   if(InpDailyProfitTargetPercent > 0.0 && g_dayStartEquity > 0.0 &&
      equity - g_dayStartEquity >= g_dayStartEquity * InpDailyProfitTargetPercent / 100.0)
   {
      Block("Daily profit target reached - no new entries today");
      return;
   }

   double entry = (side > 0) ? tick.ask : tick.bid;
   double spreadPrice = tick.ask - tick.bid;
   double stopLevelPrice = (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * point;
   double freezeLevelPrice = (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL) * point;
   double minBrokerDistance = MathMax(stopLevelPrice, freezeLevelPrice);

   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0.0) tickSize = point;

   double stopDistance = 0.0;
   double targetDistance = 0.0;
   double sl = 0.0;
   double tp = 0.0;

   if(InpEntryMode == CL_ENTRY_STRUCTURE_SCALP)
   {
      if(!BuildStructureScalpExits(side, tick, spreadPrice, minBrokerDistance, sl, tp))
      {
         Block("Structure scalp: SL beyond the swing is too wide, or reward:risk too low");
         return;
      }
      stopDistance   = MathAbs(entry - sl);
      targetDistance = MathAbs(tp - entry);
   }
   else if(InpEntryMode == CL_ENTRY_SMC_SWEEP)
   {
      if(!BuildSweepExits(side, tick, spreadPrice, minBrokerDistance, sl, tp))
      {
         Block("SMC sweep: no valid exits (stale setup, stop too wide, or reward:risk too low)");
         return;
      }
      stopDistance   = MathAbs(entry - sl);
      targetDistance = MathAbs(tp - entry);
   }
   else if(InpExitMode == CL_EXIT_BURST_STRUCTURE)
   {
      if(!BuildBurstStructureExits(side, tick, spreadPrice, sl, tp))
      {
         Block("Structure exits unavailable, stale plan, or reward:risk too low");
         return;
      }
      stopDistance   = MathAbs(entry - sl);
      targetDistance = MathAbs(tp - entry);
   }
   else
   {
      if(!GetConfiguredExitDistances(spreadPrice, minBrokerDistance, stopDistance, targetDistance))
      {
         Block("Could not calculate the selected SL/TP distances");
         return;
      }
      if(side > 0)
      {
         sl = NormalizeDouble(RoundDownToTick(entry - stopDistance, tickSize), digits);
         tp = NormalizeDouble(RoundUpToTick(entry + targetDistance, tickSize), digits);
      }
      else
      {
         sl = NormalizeDouble(RoundUpToTick(entry + stopDistance, tickSize), digits);
         tp = NormalizeDouble(RoundDownToTick(entry - targetDistance, tickSize), digits);
      }
   }

   if(stopDistance <= spreadPrice + minBrokerDistance + 3.0 * point ||
      targetDistance <= minBrokerDistance + 3.0 * point)
   {
      Block(StringFormat("Chosen SL/TP is too close for current spread/broker rules. SL=%.1f pts, TP=%.1f pts",
                         stopDistance / point, targetDistance / point));
      return;
   }

   // Cost filters: the spread must not eat the trade
   if(spreadPrice > stopDistance * InpMaxSpreadToStopRatio)
   {
      Block("Cost filter: spread too large relative to the stop");
      return;
   }
   if(targetDistance < spreadPrice * InpMinTPToSpreadRatio)
   {
      Block("Cost filter: target too small relative to the spread");
      return;
   }

   // Validate the actual protective levels against current executable-side quotes.
   if(side > 0 && (sl >= tick.bid - minBrokerDistance || tp <= tick.bid + minBrokerDistance))
   {
      Block("BUY SL/TP too close to current Bid for broker stop/freeze rules");
      return;
   }
   if(side < 0 && (sl <= tick.ask + minBrokerDistance || tp >= tick.ask - minBrokerDistance))
   {
      Block("SELL SL/TP too close to current Ask for broker stop/freeze rules");
      return;
   }

   ENUM_ORDER_TYPE orderType = (side > 0) ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   double oneLotPnl = 0.0;
   if(!OrderCalcProfit(orderType, _Symbol, 1.0, entry, sl, oneLotPnl) || oneLotPnl >= 0.0)
   {
      Block("OrderCalcProfit could not calculate a valid SL loss");
      return;
   }

   double rawRiskBudget = equity * InpRiskPercentPerTrade / 100.0 * RiskFactor();
   double usableRiskBudget = rawRiskBudget * (1.0 - InpRiskReservePercent / 100.0);
   double rawVolume = usableRiskBudget / MathAbs(oneLotPnl);

   double minVolume = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxVolume = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double volumeStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(minVolume <= 0.0 || maxVolume <= 0.0 || volumeStep <= 0.0)
   {
      Block("Broker returned invalid volume min/max/step");
      return;
   }

   double volume = MathMin(rawVolume, maxVolume);
   volume = MathFloor((volume + 1e-10) / volumeStep) * volumeStep;
   volume = NormalizeDouble(volume, VolumeDigits(volumeStep));
   if(volume < minVolume - 1e-9)
   {
      Block(StringFormat("Minimum lot %.3f exceeds usable risk budget %.2f %s; no forced minimum-lot trade",
                         minVolume, usableRiskBudget, AccountInfoString(ACCOUNT_CURRENCY)));
      return;
   }

   double projectedPnl = 0.0;
   if(!OrderCalcProfit(orderType, _Symbol, volume, entry, sl, projectedPnl) || projectedPnl >= 0.0)
   {
      Block("Final volume risk calculation failed");
      return;
   }
   double projectedLoss = MathAbs(projectedPnl);
   double combinedRiskLimit = equity * InpMaxCombinedRiskPercent / 100.0;
   if(openRisk + projectedLoss > combinedRiskLimit)
   {
      Block(StringFormat("Combined SL risk %.2f + new %.2f exceeds %.2f %s",
                         openRisk, projectedLoss, combinedRiskLimit, AccountInfoString(ACCOUNT_CURRENCY)));
      return;
   }

   double marginRequired = 0.0;
   if(!OrderCalcMargin(orderType, _Symbol, volume, entry, marginRequired))
   {
      Block("OrderCalcMargin failed");
      return;
   }
   double requiredFreeMargin = marginRequired * InpFreeMarginBuffer;
   if(AccountInfoDouble(ACCOUNT_MARGIN_FREE) < requiredFreeMargin)
   {
      Block(StringFormat("Free margin insufficient: need %.2f %s including buffer",
                         requiredFreeMargin, AccountInfoString(ACCOUNT_CURRENCY)));
      return;
   }

   MqlTradeRequest request = {};
   MqlTradeCheckResult check = {};
   request.action       = TRADE_ACTION_DEAL;
   request.symbol       = _Symbol;
   request.magic        = InpMagicNumber;
   request.volume       = volume;
   request.type         = orderType;
   ENUM_SYMBOL_TRADE_EXECUTION executionMode = (ENUM_SYMBOL_TRADE_EXECUTION)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_EXEMODE);
   request.price        = (executionMode == SYMBOL_TRADE_EXECUTION_MARKET) ? 0.0 : entry;
   request.sl           = sl;
   request.tp           = tp;
   request.deviation    = InpDeviationPoints;
   request.type_filling = GetFillingMode();
   request.comment      = TradeComment(side);

   ResetLastError();
   bool checkOK = OrderCheck(request, check);
   if(!checkOK || (check.retcode != 0 && check.retcode != TRADE_RETCODE_DONE))
   {
      Block(StringFormat("OrderCheck rejected: retcode=%u, %s, error=%d",
                         check.retcode, check.comment, GetLastError()));
      return;
   }

   g_lastLots = volume;
   g_lastRiskMoney = projectedLoss;
   trade.SetTypeFilling(request.type_filling);   // same filling mode that OrderCheck validated
   bool sent = false;
   if(side > 0)
      sent = trade.Buy(volume, _Symbol, 0.0, sl, tp, TradeComment(side));
   else
      sent = trade.Sell(volume, _Symbol, 0.0, sl, tp, TradeComment(side));

   uint retcode = trade.ResultRetcode();
   bool accepted = sent && (retcode == TRADE_RETCODE_DONE ||
                            retcode == TRADE_RETCODE_PLACED ||
                            retcode == TRADE_RETCODE_DONE_PARTIAL);
   if(!accepted)
   {
      Block(StringFormat("Order send failed: retcode=%u, %s", retcode, trade.ResultRetcodeDescription()));
      JournalEvent("ORDER_REJECTED", g_signal, entry, sl, tp, volume, projectedLoss, trade.ResultRetcodeDescription());
      return;
   }

   g_entriesThisBar++;
   g_lastSuccessfulEntryMsc = TickMsc(tick);
   g_planSide = 0;                                // plan consumed
   if(InpEntryMode == CL_ENTRY_SMC_SWEEP)
      SweepInvalidate("traded", true);
   if(InpEntryMode == CL_ENTRY_STRUCTURE_SCALP)
   {
      g_ssUsedSwing = g_ssSwingTime;              // one trade per protective swing
      g_ssSide = 0;
      g_ssStatus = "Structure: " + g_ssKind + " traded";
   }
   g_todayEntries = CountTodayEntriesCached(true);
   RegisterInitialRiskForPositions();
   DrawPositionOverlay();
   DrawTradeOpenMarker(side, (trade.ResultPrice() > 0.0 ? trade.ResultPrice() : entry), sl, tp, volume);
   g_status = StringFormat("DEMO %s accepted | %.2f lots | estimated SL loss %.2f %s",
                            g_signal, volume, projectedLoss, AccountInfoString(ACCOUNT_CURRENCY));
   JournalEvent("ORDER_ACCEPTED", g_signal, entry, sl, tp, volume, projectedLoss,
                StringFormat("retcode=%u; order=%I64u; deal=%I64u", retcode,
                             trade.ResultOrder(), trade.ResultDeal()));
   Print(g_status, " | retcode=", retcode, " | order=", trade.ResultOrder(), " | deal=", trade.ResultDeal());
}

//+------------------------------------------------------------------+
double RoundDownToTick(const double price, const double tickSize)
{
   return MathFloor(price / tickSize + 1e-10) * tickSize;
}

//+------------------------------------------------------------------+
double RoundUpToTick(const double price, const double tickSize)
{
   return MathCeil(price / tickSize - 1e-10) * tickSize;
}

//+------------------------------------------------------------------+
int VolumeDigits(const double step)
{
   for(int digits = 0; digits <= 8; digits++)
      if(MathAbs(NormalizeDouble(step, digits) - step) < 1e-9)
         return digits;
   return 8;
}

//+------------------------------------------------------------------+
ENUM_ORDER_TYPE_FILLING GetFillingMode()
{
   long modes = SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((modes & SYMBOL_FILLING_FOK) == SYMBOL_FILLING_FOK)
      return ORDER_FILLING_FOK;
   if((modes & SYMBOL_FILLING_IOC) == SYMBOL_FILLING_IOC)
      return ORDER_FILLING_IOC;
   return ORDER_FILLING_RETURN;
}

//+------------------------------------------------------------------+
void GetOpenExposure(double &riskMoney, double &openPnl, int &ownCount, bool &foreignPosition)
{
   riskMoney = 0.0;
   openPnl = 0.0;
   ownCount = 0;
   foreignPosition = false;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
      {
         foreignPosition = true;
         continue;
      }

      ownCount++;
      openPnl += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
      double stop = PositionGetDouble(POSITION_SL);
      double open = PositionGetDouble(POSITION_PRICE_OPEN);
      double volume = PositionGetDouble(POSITION_VOLUME);
      if(stop <= 0.0)
      {
         // A position without a stop is treated as unknown and blocks new exposure.
         foreignPosition = true;
         continue;
      }

      ENUM_ORDER_TYPE type = ((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY)
                             ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
      double pnlAtStop = 0.0;
      if(!OrderCalcProfit(type, _Symbol, volume, open, stop, pnlAtStop))
         foreignPosition = true;
      else if(pnlAtStop < 0.0)
         riskMoney += MathAbs(pnlAtStop);
   }
}

//+------------------------------------------------------------------+
//| Per-position analytics                                           |
//+------------------------------------------------------------------+
int TrackIndex(const ulong id, const bool create)
{
   for(int i = 0; i < ArraySize(g_track); i++)
      if(g_track[i].id == id)
         return i;
   if(!create)
      return -1;
   int n = ArraySize(g_track);
   ArrayResize(g_track, n + 1);
   g_track[n].id = id;
   g_track[n].mfe = 0.0;
   g_track[n].mae = 0.0;
   g_track[n].initRisk = 0.0;
   g_track[n].opened = 0;
   g_track[n].entry = 0.0;
   g_track[n].realized = 0.0;
   g_track[n].tag = "";
   return n;
}

void TrackRemove(const ulong id)
{
   int i = TrackIndex(id, false);
   if(i < 0)
      return;
   int last = ArraySize(g_track) - 1;
   if(i != last)
      g_track[i] = g_track[last];
   ArrayResize(g_track, last);
}

//+------------------------------------------------------------------+
bool HasOwnPosition()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket > 0 && PositionGetString(POSITION_SYMBOL) == _Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC) == InpMagicNumber)
         return true;
   }
   return false;
}

void CloseOwnPositions(const string tag)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         (ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
         continue;
      int ti = TrackIndex((ulong)PositionGetInteger(POSITION_IDENTIFIER), false);
      if(ti >= 0)
         g_track[ti].tag = tag;
      if(trade.PositionClose(ticket, InpDeviationPoints))
         Print("TickPulse: ", tag, " closed position ", ticket);
      else
         Print("TickPulse: ", tag, " close failed for position ", ticket, " | ", trade.ResultRetcodeDescription());
   }
}

// Account-level exits: daily drawdown limit and Friday close-out (rate-limited to one pass per 5 s).
void CheckAccountGuards()
{
   datetime now = TimeCurrent();
   if(now - g_lastGuardClose < 5)
      return;

   string tag = "";
   if(InpCloseOnDailyLimit && g_dayStartEquity > 0.0)
   {
      double loss = g_dayStartEquity - AccountInfoDouble(ACCOUNT_EQUITY);
      if(loss >= g_dayStartEquity * InpMaxDailyDrawdownPercent / 100.0)
         tag = "DAILY_DD_CLOSE";
   }
   if(tag == "" && InpFridayCloseHour >= 0)
   {
      MqlDateTime tm;
      TimeToStruct(TimeTradeServer(), tm);
      if(tm.day_of_week == 5 && tm.hour >= InpFridayCloseHour)
         tag = "FRIDAY_CLOSE";
   }
   if(tag == "" || !HasOwnPosition())
      return;

   g_lastGuardClose = now;
   g_status = tag + " - closing own positions";
   CloseOwnPositions(tag);
}

// Closes InpPartialPercent of the position. Marks the position first, so a failure is never retried tick after tick.
bool TryPartialClose(const ulong ticket, const ulong identifier, const ENUM_POSITION_TYPE posType,
                     const double volume, const double profitR)
{
   GlobalVariableSet(PartialKey(identifier), 1.0);

   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minV = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   if(step <= 0.0 || minV <= 0.0)
      return false;

   double cv = MathFloor((volume * InpPartialPercent / 100.0 + 1e-10) / step) * step;
   cv = NormalizeDouble(cv, VolumeDigits(step));
   if(cv < minV - 1e-9 || volume - cv < minV - 1e-9)
   {
      if(InpVerboseJournal)
         Print("TickPulse: partial close skipped - position volume too small to split");
      return false;
   }

   bool hedging = ((ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE) == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING);
   bool sent = false;
   if(hedging)
      sent = trade.PositionClosePartial(ticket, cv, InpDeviationPoints);
   else if(posType == POSITION_TYPE_BUY)
      sent = trade.Sell(cv, _Symbol, 0.0, 0.0, 0.0, "CL TickPulse PARTIAL");
   else
      sent = trade.Buy(cv, _Symbol, 0.0, 0.0, 0.0, "CL TickPulse PARTIAL");

   uint code = trade.ResultRetcode();
   bool ok = sent && (code == TRADE_RETCODE_DONE || code == TRADE_RETCODE_DONE_PARTIAL || code == TRADE_RETCODE_PLACED);
   JournalEvent(ok ? "PARTIAL_SENT" : "PARTIAL_FAILED", (posType == POSITION_TYPE_BUY ? "BUY" : "SELL"),
                0.0, 0.0, 0.0, cv, 0.0,
                StringFormat("position=%I64u; at=%.2fR; retcode=%u; %s", identifier, profitR, code,
                             trade.ResultRetcodeDescription()));
   return ok;
}

void ManageOpenPositions(const MqlTick &tick)
{
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   if(point <= 0.0) return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber) continue;

      ENUM_POSITION_TYPE posType = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double oldSL = PositionGetDouble(POSITION_SL);
      double oldTP = PositionGetDouble(POSITION_TP);
      ulong identifier = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
      datetime opened = (datetime)PositionGetInteger(POSITION_TIME);
      long heldSec = (long)(TimeCurrent() - opened);

      string riskKey = InitialRiskKey(identifier);
      double initialRisk = GlobalVariableCheck(riskKey) ? GlobalVariableGet(riskKey) : 0.0;
      if(initialRisk <= 0.0 && oldSL > 0.0)
      {
         initialRisk = MathAbs(openPrice - oldSL);
         GlobalVariableSet(riskKey, initialRisk);
      }

      double currentPrice = (posType == POSITION_TYPE_BUY) ? tick.bid : tick.ask;
      double favourable = (posType == POSITION_TYPE_BUY) ? currentPrice - openPrice : openPrice - currentPrice;

      int ti = TrackIndex(identifier, true);
      if(g_track[ti].opened == 0)
         g_track[ti].opened = opened;
      g_track[ti].entry = openPrice;
      g_track[ti].initRisk = initialRisk;
      g_track[ti].mfe = MathMax(g_track[ti].mfe, favourable);
      g_track[ti].mae = MathMin(g_track[ti].mae, favourable);

      double profitR = (initialRisk > 0.0) ? favourable / initialRisk : 0.0;
      double mfeR    = (initialRisk > 0.0) ? g_track[ti].mfe / initialRisk : 0.0;

      string closeTag = "";
      if(InpMaxHoldingSeconds > 0 && heldSec >= InpMaxHoldingSeconds)
         closeTag = "TIME_EXIT";
      else if(InpEarlyFailSeconds > 0 && heldSec >= InpEarlyFailSeconds && initialRisk > 0.0 &&
              mfeR < InpEarlyFailMinMFER && profitR < 0.0)
         closeTag = "EARLY_FAIL";

      if(closeTag != "")
      {
         g_track[ti].tag = closeTag;
         bool closeCall = trade.PositionClose(ticket, InpDeviationPoints);
         uint closeCode = trade.ResultRetcode();
         if(closeCall && (closeCode == TRADE_RETCODE_DONE || closeCode == TRADE_RETCODE_DONE_PARTIAL))
         {
            g_status = closeTag + " completed for position " + (string)ticket;
            Print("TickPulse: ", g_status);
         }
         else
         {
            g_status = StringFormat("%s failed: %u %s", closeTag, closeCode, trade.ResultRetcodeDescription());
            Print("TickPulse: ", g_status);
         }
         continue;
      }

      if(initialRisk <= 0.0) continue;

      // Optional partial close at a profit multiple (one attempt per position)
      if(InpUsePartialClose && profitR >= InpPartialAtR && !GlobalVariableCheck(PartialKey(identifier)))
      {
         if(TryPartialClose(ticket, identifier, posType, PositionGetDouble(POSITION_VOLUME), profitR))
            continue;                            // position changed - re-evaluate on the next tick
      }

      // Second scale-out after the first one
      if(InpUsePartialClose && InpUsePartial2 && GlobalVariableCheck(PartialKey(identifier)) &&
         profitR >= InpPartial2AtR && !GlobalVariableCheck(Partial2Key(identifier)))
      {
         if(TryPartialCloseEx(ticket, identifier, posType, PositionGetDouble(POSITION_VOLUME), profitR,
                              Partial2Key(identifier), InpPartial2Percent))
            continue;
      }

      if(!InpUseBreakEven && !InpUseATRTrailing && !InpUseStructureTrail) continue;

      double newSL = oldSL;
      if(InpUseBreakEven && profitR >= InpBreakEvenAtR)
      {
         double lock = (double)InpBreakEvenLockPoints * point;
         double beSL = (posType == POSITION_TYPE_BUY) ? openPrice + lock : openPrice - lock;
         if(posType == POSITION_TYPE_BUY  && (oldSL <= 0.0 || beSL > newSL)) newSL = beSL;
         if(posType == POSITION_TYPE_SELL && (oldSL <= 0.0 || beSL < newSL)) newSL = beSL;
      }

      if(InpUseATRTrailing && g_atrPrice > 0.0 && profitR >= InpTrailStartR)
      {
         double trailGap = g_atrPrice * InpTrailATRMultiplier;
         double trailSL = (posType == POSITION_TYPE_BUY) ? currentPrice - trailGap : currentPrice + trailGap;
         if(posType == POSITION_TYPE_BUY  && (newSL <= 0.0 || trailSL > newSL)) newSL = trailSL;
         if(posType == POSITION_TYPE_SELL && (newSL <= 0.0 || trailSL < newSL)) newSL = trailSL;
      }

      // Structure trailing: behind the last confirmed setup-TF swing
      if(InpUseStructureTrail && profitR >= InpTrailStartR)
      {
         int    sdir = (posType == POSITION_TYPE_BUY) ? 1 : -1;
         double sw   = SetupSwingLevel(sdir);
         if(sw > 0.0)
         {
            double buf    = MathMax(tick.ask - tick.bid, g_atrPrice * 0.10);
            double swSL   = sw - sdir * buf;
            bool   sideOK = (sdir > 0) ? (swSL < currentPrice) : (swSL > currentPrice);
            bool   better = (sdir > 0) ? (newSL <= 0.0 || swSL > newSL) : (newSL <= 0.0 || swSL < newSL);
            if(sideOK && better)
               newSL = swSL;
         }
      }

      double minStep = MathMax(point, (double)InpTrailStepPoints * point);
      if(newSL <= 0.0 || MathAbs(newSL - oldSL) < minStep)
         continue;

      double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      if(tickSize <= 0.0) tickSize = point;
      int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
      long stopLevel = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
      long freezeLevel = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
      long maxLevel = (stopLevel > freezeLevel) ? stopLevel : freezeLevel;
      double minDistance = (double)maxLevel * point;

      if(posType == POSITION_TYPE_BUY)
      {
         newSL = RoundDownToTick(newSL, tickSize);
         if(newSL >= tick.bid - minDistance) continue;
         if(oldSL > 0.0 && newSL <= oldSL + point) continue;
      }
      else
      {
         newSL = RoundUpToTick(newSL, tickSize);
         if(newSL <= tick.ask + minDistance) continue;
         if(oldSL > 0.0 && newSL >= oldSL - point) continue;
      }
      newSL = NormalizeDouble(newSL, digits);

      bool modifyCall = trade.PositionModify(ticket, newSL, oldTP);
      uint modifyCode = trade.ResultRetcode();
      if(!modifyCall || (modifyCode != TRADE_RETCODE_DONE && modifyCode != TRADE_RETCODE_NO_CHANGES))
      {
         Print("TickPulse: SL modification failed for position ", ticket,
               " | retcode=", modifyCode, " | ", trade.ResultRetcodeDescription());
      }
   }
}

//+------------------------------------------------------------------+
void RegisterInitialRiskForPositions()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         (ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
         continue;

      ulong identifier = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
      string key = InitialRiskKey(identifier);
      if(!GlobalVariableCheck(key))
      {
         double open = PositionGetDouble(POSITION_PRICE_OPEN);
         double sl = PositionGetDouble(POSITION_SL);
         if(sl > 0.0 && MathAbs(open - sl) > 0.0)
            GlobalVariableSet(key, MathAbs(open - sl));
      }
   }
}

//+------------------------------------------------------------------+
string InitialRiskKey(const ulong identifier)
{
   return StringFormat("CLTP_R_%I64d_%I64u", (long)AccountInfoInteger(ACCOUNT_LOGIN), identifier);
}

string PartialKey(const ulong identifier)
{
   return StringFormat("CLTP_P_%I64d_%I64u", (long)AccountInfoInteger(ACCOUNT_LOGIN), identifier);
}

bool PositionIdIsOpen(const ulong identifier)
{
   for(int p = PositionsTotal() - 1; p >= 0; p--)
      if(PositionGetTicket(p) > 0 && (ulong)PositionGetInteger(POSITION_IDENTIFIER) == identifier)
         return true;
   return false;
}

//+------------------------------------------------------------------+
// Removes per-position globals (initial risk, partial flag) of positions that no longer exist,
// day-baseline globals older than 3 days, and analytics records of positions closed unseen.
void CleanupRiskGlobals()
{
   long login = (long)AccountInfoInteger(ACCOUNT_LOGIN);
   string prefixes[3];
   prefixes[0] = StringFormat("CLTP_R_%I64d_", login);
   prefixes[1] = StringFormat("CLTP_P_%I64d_", login);
   prefixes[2] = StringFormat("CLTP_Q_%I64d_", login);
   string dayPrefix = StringFormat("CLTP_D_%I64d_%I64u_", login, InpMagicNumber);
   datetime now = TimeCurrent();

   for(int i = GlobalVariablesTotal() - 1; i >= 0; i--)
   {
      string name = GlobalVariableName(i);
      if(StringFind(name, dayPrefix) == 0)
      {
         int key = (int)StringToInteger(StringSubstr(name, StringLen(dayPrefix)));
         if(key != g_dayKey && now - GlobalVariableTime(name) > 3 * 86400)
            GlobalVariableDel(name);
         continue;
      }
      for(int p = 0; p < 3; p++)
      {
         if(StringFind(name, prefixes[p]) != 0)
            continue;
         ulong id = (ulong)StringToInteger(StringSubstr(name, StringLen(prefixes[p])));
         if(!PositionIdIsOpen(id))
            GlobalVariableDel(name);
         break;
      }
   }

   for(int t = ArraySize(g_track) - 1; t >= 0; t--)
      if(!PositionIdIsOpen(g_track[t].id))
         TrackRemove(g_track[t].id);
}

//+------------------------------------------------------------------+
//| Start-of-day baseline for the daily drawdown limit               |
//+------------------------------------------------------------------+
// Start-of-day BALANCE = current balance - today's trading P/L (profit, swap, commission, fees).
// Deposits/withdrawals stay inside the baseline so they can't mask or fake a drawdown.
double ComputeStartOfDayBalance()
{
   MqlDateTime tm;
   TimeToStruct(TimeTradeServer(), tm);
   tm.hour = 0; tm.min = 0; tm.sec = 0;
   datetime dayStart = StructToTime(tm);
   if(!HistorySelect(dayStart, TimeTradeServer() + 60))
      return 0.0;

   double tradingPnl = 0.0;
   int total = HistoryDealsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong deal = HistoryDealGetTicket(i);
      if(deal == 0) continue;
      long type = HistoryDealGetInteger(deal, DEAL_TYPE);
      if(type != DEAL_TYPE_BUY && type != DEAL_TYPE_SELL)
         continue;                                   // skip deposits, withdrawals, credit, etc.
      tradingPnl += HistoryDealGetDouble(deal, DEAL_PROFIT)
                  + HistoryDealGetDouble(deal, DEAL_SWAP)
                  + HistoryDealGetDouble(deal, DEAL_COMMISSION)
                  + HistoryDealGetDouble(deal, DEAL_FEE);
   }
   return AccountInfoDouble(ACCOUNT_BALANCE) - tradingPnl;
}

void RefreshDayBaseline(const bool force)
{
   MqlDateTime tm;
   TimeToStruct(TimeTradeServer(), tm);
   int key = tm.year * 10000 + tm.mon * 100 + tm.day;

   ulong nowMs = ClockMs();
   bool newDay = (key != g_dayKey);
   if(!force && !newDay && g_dayStartEquity > 0.0 && nowMs - g_lastBaselineMs < 60000)
      return;
   g_lastBaselineMs = nowMs;
   g_dayKey = key;

   string globalKey = StringFormat("CLTP_D_%I64d_%I64u_%d",
                                   (long)AccountInfoInteger(ACCOUNT_LOGIN), InpMagicNumber, g_dayKey);
   double computed = ComputeStartOfDayBalance();
   double stored   = GlobalVariableCheck(globalKey) ? GlobalVariableGet(globalKey) : 0.0;

   double baseline;
   if(computed > 0.0)      baseline = computed;                       // history is authoritative
   else if(stored > 0.0)   baseline = stored;                         // history unavailable: reuse saved value
   else                    baseline = AccountInfoDouble(ACCOUNT_EQUITY);

   if(MathAbs(baseline - g_dayStartEquity) > 0.005)
      GlobalVariableSet(globalKey, baseline);
   g_dayStartEquity = baseline;
}

//+------------------------------------------------------------------+
int CountTodayEntries()
{
   MqlDateTime tm;
   TimeToStruct(TimeTradeServer(), tm);
   tm.hour = 0;
   tm.min = 0;
   tm.sec = 0;
   datetime dayStart = StructToTime(tm);
   if(!HistorySelect(dayStart, TimeTradeServer() + 60))
      return 0;

   int count = 0;
   int total = HistoryDealsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong deal = HistoryDealGetTicket(i);
      if(deal == 0) continue;
      if((ulong)HistoryDealGetInteger(deal, DEAL_MAGIC) != InpMagicNumber) continue;
      if(HistoryDealGetString(deal, DEAL_SYMBOL) != _Symbol) continue;
      long entry = HistoryDealGetInteger(deal, DEAL_ENTRY);
      if(entry == DEAL_ENTRY_IN || entry == DEAL_ENTRY_INOUT)
         count++;
   }
   return count;
}

int CountTodayEntriesCached(const bool force = false)
{
   ulong now = ClockMs();
   if(force || now - g_lastEntryCountMs >= 5000)
   {
      g_cachedTodayEntries = CountTodayEntries();
      g_lastEntryCountMs = now;
   }
   return g_cachedTodayEntries;
}

//+------------------------------------------------------------------+
void Block(const string reason)
{
   g_status = "BLOCKED: " + reason;
   datetime now = TimeCurrent();
   // Avoid filling the Experts log and CSV with the same rejection on every retry.
   if(reason != g_lastBlockReason || now - g_lastBlockLogTime >= 15)
   {
      if(InpVerboseJournal)
         Print("TickPulse | ", g_status);
      JournalEvent("BLOCKED", g_signal, 0.0, 0.0, 0.0, 0.0, 0.0, reason);
      g_lastBlockReason = reason;
      g_lastBlockLogTime = now;
   }
}

//+------------------------------------------------------------------+
void JournalEvent(const string eventName, const string side,
                  const double entry, const double sl, const double tp,
                  const double volume, const double risk, const string detail)
{
   if(InpVerboseJournal)
      Print("TickPulse | ", eventName, " | ", side, " | ", detail);
   if(!InpWriteCSVJournal) return;

   int handle = FileOpen(InpJournalFile,
                         FILE_READ | FILE_WRITE | FILE_CSV | FILE_COMMON | FILE_SHARE_READ | FILE_SHARE_WRITE,
                         ',');
   if(handle == INVALID_HANDLE)
   {
      Print("TickPulse: cannot open CSV journal. Error=", GetLastError());
      return;
   }

   if(FileSize(handle) == 0)
      FileWrite(handle, "TimeServer", "Symbol", "Event", "Side", "Entry", "SL", "TP",
                "Lots", "ProjectedSLRisk", "Currency", "Detail");
   FileSeek(handle, 0, SEEK_END);
   FileWrite(handle, TimeToString(TimeTradeServer(), TIME_DATE | TIME_SECONDS), _Symbol,
             eventName, side, DoubleToString(entry, _Digits), DoubleToString(sl, _Digits),
             DoubleToString(tp, _Digits), DoubleToString(volume, VolumeDigits(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP))),
             DoubleToString(risk, 2), AccountInfoString(ACCOUNT_CURRENCY), detail);
   FileClose(handle);
}

//+------------------------------------------------------------------+
//| Entry filters                                                    |
//+------------------------------------------------------------------+
bool HourInRange(const int hour, const int startHour, const int endHour)
{
   if(startHour == endHour) return true;                       // 24h
   return (startHour < endHour) ? (hour >= startHour && hour < endHour)
                                : (hour >= startHour || hour < endHour);
}

// Killzone variant: an empty window (start == end) means "not defined".
bool InHourWindow(const int hour, const int startHour, const int endHour)
{
   if(startHour == endHour) return false;
   return HourInRange(hour, startHour, endHour);
}

// High-impact USD events near now (live only; fails open in the tester or if the calendar is unavailable)
bool IsHighImpactNewsNear()
{
   if(MQLInfoInteger(MQL_TESTER))
      return false;
   datetime now = TimeTradeServer();
   if(now - g_newsCheckTime < 60)
      return g_newsNear;
   g_newsCheckTime = now;
   g_newsNear = false;

   MqlCalendarValue values[];
   if(!CalendarValueHistory(values, now - InpNewsBlockAfterMin * 60, now + InpNewsBlockBeforeMin * 60, "US"))
   {
      if(!g_newsWarned)
      {
         Print("TickPulse: Economic Calendar not available (error ", GetLastError(), "); news filter is inactive.");
         g_newsWarned = true;
      }
      return false;
   }
   for(int i = 0; i < ArraySize(values); i++)
   {
      MqlCalendarEvent ev;
      if(CalendarEventById(values[i].event_id, ev) && ev.importance == CALENDAR_IMPORTANCE_HIGH)
      {
         g_newsNear = true;
         break;
      }
   }
   return g_newsNear;
}

void RefreshLossStreak(const bool force = false)
{
   ulong nowMs = ClockMs();
   if(!force && nowMs - g_lossCalcMs < 5000)
      return;
   g_lossCalcMs = nowMs;

   MqlDateTime tm;
   TimeToStruct(TimeTradeServer(), tm);
   tm.hour = 0; tm.min = 0; tm.sec = 0;
   if(!HistorySelect(StructToTime(tm), TimeTradeServer() + 60))
      return;

   g_lossStreak = 0;
   g_lastLossTime = 0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
   {
      ulong deal = HistoryDealGetTicket(i);
      if(deal == 0) continue;
      if((ulong)HistoryDealGetInteger(deal, DEAL_MAGIC) != InpMagicNumber) continue;
      if(HistoryDealGetString(deal, DEAL_SYMBOL) != _Symbol) continue;
      long entry = HistoryDealGetInteger(deal, DEAL_ENTRY);
      if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_OUT_BY && entry != DEAL_ENTRY_INOUT) continue;
      double pnl = HistoryDealGetDouble(deal, DEAL_PROFIT) + HistoryDealGetDouble(deal, DEAL_SWAP) +
                   HistoryDealGetDouble(deal, DEAL_COMMISSION) + HistoryDealGetDouble(deal, DEAL_FEE);
      if(pnl >= 0.0)
         break;                                      // streak ends at the most recent winner
      if(g_lossStreak == 0)
         g_lastLossTime = (datetime)HistoryDealGetInteger(deal, DEAL_TIME);
      g_lossStreak++;
   }
}

// Static reason strings on purpose: Block() de-duplicates identical reasons in the log/CSV.
bool PassesEntryFilters(const int side, const MqlTick &tick, string &reason)
{
   MqlDateTime tm;
   TimeToStruct(TimeTradeServer(), tm);
   if(InpUseTradeHours && !HourInRange(tm.hour, InpTradeStartHour, InpTradeEndHour))
   {
      reason = "Filter: outside trading hours (rollover / illiquid window)";
      return false;
   }

   if(InpFridayCutoffHour >= 0 && tm.day_of_week == 5 && tm.hour >= InpFridayCutoffHour)
   {
      reason = "Filter: Friday cut-off (weekend gap risk)";
      return false;
   }

   if(InpUseNewsFilter && IsHighImpactNewsNear())
   {
      reason = "Filter: high-impact USD news window";
      return false;
   }

   if(InpMaxLossStreak > 0)
   {
      RefreshLossStreak();
      if(g_lossStreak >= InpMaxLossStreak && TimeTradeServer() - g_lastLossTime < InpLossPauseMinutes * 60)
      {
         reason = "Filter: paused after consecutive losses";
         return false;
      }
   }

   double spread = tick.ask - tick.bid;
   if(g_atrPrice > 0.0 && g_atrPrice < spread * InpMinATRToSpread)
   {
      reason = "Filter: volatility too low relative to spread";
      return false;
   }

   bool isFade = (InpEntryMode == CL_ENTRY_CONFIRMED_FADE) ||
                 (InpEntryMode == CL_ENTRY_RAW_BURST && InpReverseMomentumSignals);
   if(isFade && InpMaxM1Efficiency < 1.0 && g_m1ER > InpMaxM1Efficiency)
   {
      reason = "Filter: M1 trending too strongly to fade";
      return false;
   }

   int bias = GetHTFBias(tick);
   if(InpBiasMode == CL_BIAS_BLOCK_COUNTER && bias != 0 && side != bias)
   {
      reason = "Filter: trade is against the higher-timeframe trend";
      return false;
   }
   if(InpBiasMode == CL_BIAS_REQUIRE_TREND && side != bias)
   {
      reason = "Filter: no higher-timeframe trend in this direction";
      return false;
   }
   return true;
}

//+------------------------------------------------------------------+
//| DST-aware session clock (US rules + broker clock model)          |
//+------------------------------------------------------------------+
datetime NthSundayUTC(const int year, const int month, const int nth, const int hourUTC)
{
   MqlDateTime d;
   ZeroMemory(d);
   d.year = year;
   d.mon  = month;
   d.day  = 1;
   d.hour = hourUTC;
   MqlDateTime f;
   TimeToStruct(StructToTime(d), f);                 // f.day_of_week: 0 = Sunday
   d.day = 1 + (7 - f.day_of_week) % 7 + 7 * (nth - 1);
   return StructToTime(d);
}

// US DST: starts 2nd Sunday of March 02:00 EST (07:00 UTC), ends 1st Sunday of November 02:00 EDT (06:00 UTC)
bool IsUSDST(const datetime utc)
{
   MqlDateTime t;
   TimeToStruct(utc, t);
   return (utc >= NthSundayUTC(t.year, 3, 2, 7) && utc < NthSundayUTC(t.year, 11, 1, 6));
}

datetime ServerToUTC(const datetime serverTime)
{
   datetime utc = serverTime - InpICTBrokerGMTOffsetWinter * 3600;
   if(InpICTBrokerFollowsUSDST && IsUSDST(utc))
      utc -= 3600;
   return utc;
}

datetime UTCToServer(const datetime utc)
{
   datetime server = utc + InpICTBrokerGMTOffsetWinter * 3600;
   if(InpICTBrokerFollowsUSDST && IsUSDST(utc))
      server += 3600;
   return server;
}

// Server time -> the clock the session inputs are written in
datetime ServerToClock(const datetime serverTime)
{
   if(InpICTSessionClock == ICT_CLOCK_SERVER)
      return serverTime;
   datetime utc = ServerToUTC(serverTime);
   return utc - (IsUSDST(utc) ? 4 : 5) * 3600;
}

// Session-clock time -> server time
datetime ClockToServer(const datetime clockTime)
{
   if(InpICTSessionClock == ICT_CLOCK_SERVER)
      return clockTime;
   datetime utc = clockTime + 5 * 3600;
   if(IsUSDST(utc))
      utc = clockTime + 4 * 3600;
   return UTCToServer(utc);
}

bool IsInAnyKillzone()
{
   MqlDateTime c;
   TimeToStruct(ServerToClock(TimeTradeServer()), c);
   int h = c.hour;
   return InHourWindow(h, InpICTAsiaStartHour,      InpICTAsiaEndHour)      ||
          InHourWindow(h, InpICTLondonStartHour,    InpICTLondonEndHour)    ||
          InHourWindow(h, InpICTNewYorkAMStartHour, InpICTNewYorkAMEndHour) ||
          InHourWindow(h, InpICTNewYorkPMStartHour, InpICTNewYorkPMEndHour);
}

//+------------------------------------------------------------------+
//| SMC/ICT confluence gate (applies to demo orders only)            |
//+------------------------------------------------------------------+
// Reasons are static strings on purpose: Block() de-duplicates identical reasons in the log/CSV.
bool PassesConfluenceGate(const int side, const MqlTick &tick, string &reason)
{
   if(!InpGateEnabled)
      return true;

   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double pad = (double)InpGateAreaPaddingPoints * point;

   if(!InpSMCEnabled || !InpICTEnabled || g_smcLastBar == 0)
   {
      reason = "Gate: SMC/ICT map is off or not drawn yet";
      return false;
   }

   if(InpGateRequireArea)
   {
      if(side > 0)
      {
         if(!g_buyAreaValid)
         {
            reason = "Gate: no valid ICT BUY area";
            return false;
         }
         if(tick.ask > g_buyAreaTop + pad || tick.ask < g_buyAreaBottom - pad)
         {
            reason = "Gate: BUY price outside ICT BUY area";
            return false;
         }
      }
      else
      {
         if(!g_sellAreaValid)
         {
            reason = "Gate: no valid ICT SELL area";
            return false;
         }
         if(tick.bid > g_sellAreaTop + pad || tick.bid < g_sellAreaBottom - pad)
         {
            reason = "Gate: SELL price outside ICT SELL area";
            return false;
         }
      }
   }

   if(InpGateRequireTrendAlign && side != g_trendDirection)
   {
      reason = "Gate: trade direction does not match market structure";
      return false;
   }

   if(InpGateRequireOTE)
   {
      double mid = (tick.bid + tick.ask) * 0.5;
      if(!g_oteValid || g_oteSide != side)
      {
         reason = "Gate: no OTE zone for this direction";
         return false;
      }
      if(mid > g_oteTop + pad || mid < g_oteBottom - pad)
      {
         reason = "Gate: price outside OTE zone";
         return false;
      }
   }

   if(InpGateRequireKillzone && !IsInAnyKillzone())
   {
      reason = "Gate: outside ICT killzones";
      return false;
   }
   return true;
}

//+------------------------------------------------------------------+
// SMART MONEY CONCEPTS + ICT VISUAL ENGINE
// This section draws SMC/ICT concepts. Definitions vary between
// traders; these are explicit, mechanical approximations.
// The drawings only influence entries through the optional gate.
//+------------------------------------------------------------------+
ENUM_TIMEFRAMES ResolveSMCTimeframe()
{
   if(InpSMCTimeframe == PERIOD_CURRENT)
      return (ENUM_TIMEFRAMES)_Period;
   return InpSMCTimeframe;
}

void DeleteSMCObjects()
{
   if(!g_canDraw)
      return;
   for(int i = ObjectsTotal(0, -1, -1) - 1; i >= 0; i--)
   {
      string name = ObjectName(0, i, -1, -1);
      if(StringFind(name, CLSMC_PREFIX) == 0)
         ObjectDelete(0, name);
   }
}

void RefreshSMC()
{
   if(!InpSMCEnabled)
   {
      DeleteSMCObjects();
      g_smcLastBar = 0;
      g_buyAreaValid = false;
      g_sellAreaValid = false;
      g_oteValid = false;
      return;
   }
   // A plain (non-visual) backtest has no chart; skip drawing unless the gate needs the zones.
   if(MQLInfoInteger(MQL_TESTER) && !MQLInfoInteger(MQL_VISUAL_MODE) && !InpGateEnabled)
      return;

   ENUM_TIMEFRAMES tf = ResolveSMCTimeframe();
   datetime barTime = iTime(_Symbol, tf, 0);
   if(barTime <= 0 || barTime == g_smcLastBar)
      return;

   if(DrawSMCMap())                  // remember the bar only on success so a failed draw is retried
      g_smcLastBar = barTime;
}

bool IsSMCSwingHigh(const MqlRates &rates[], const int shift, const int depth)
{
   int total = ArraySize(rates);
   if(shift - depth < 1 || shift + depth >= total)
      return false;

   double value = rates[shift].high;
   for(int k = 1; k <= depth; k++)
   {
      if(value <= rates[shift - k].high || value < rates[shift + k].high)
         return false;
   }
   return true;
}

bool IsSMCSwingLow(const MqlRates &rates[], const int shift, const int depth)
{
   int total = ArraySize(rates);
   if(shift - depth < 1 || shift + depth >= total)
      return false;

   double value = rates[shift].low;
   for(int k = 1; k <= depth; k++)
   {
      if(value >= rates[shift - k].low || value > rates[shift + k].low)
         return false;
   }
   return true;
}

void DrawSMCText(const string name, const datetime when, const double price,
                 const string caption, const color textColor, const int fontSize = 8,
                 const ENUM_ANCHOR_POINT anchor = ANCHOR_CENTER)
{
   if(!g_canDraw)
      return;
   if(!ObjectCreate(0, name, OBJ_TEXT, 0, when, price))
      return;
   ObjectSetString(0, name, OBJPROP_TEXT, caption);
   ObjectSetString(0, name, OBJPROP_FONT, "Arial");
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, MathMax(5, fontSize + InpSMCFontSize - 8));
   ObjectSetInteger(0, name, OBJPROP_COLOR, TextColor(textColor));
   ObjectSetInteger(0, name, OBJPROP_ANCHOR, anchor);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, name, OBJPROP_BACK, false);
}

void DrawSMCSegment(const string name, const datetime t1, const double p1,
                    const datetime t2, const double p2, const color lineColor,
                    const ENUM_LINE_STYLE style = STYLE_SOLID, const int width = 1,
                    const bool rayRight = false)
{
   if(!g_canDraw)
      return;
   if(!ObjectCreate(0, name, OBJ_TREND, 0, t1, p1, t2, p2))
      return;
   ObjectSetInteger(0, name, OBJPROP_COLOR, TextColor(lineColor));
   ObjectSetInteger(0, name, OBJPROP_STYLE, style);
   ObjectSetInteger(0, name, OBJPROP_WIDTH, width);
   ObjectSetInteger(0, name, OBJPROP_RAY_RIGHT, rayRight);
   ObjectSetInteger(0, name, OBJPROP_RAY_LEFT, false);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, name, OBJPROP_BACK, true);
}

void DrawSMCRectangle(const string name, const datetime t1, const double top,
                      const datetime t2, const double bottom, const color zoneColor,
                      const ENUM_LINE_STYLE style = STYLE_SOLID)
{
   if(!g_canDraw)
      return;
   if(!ObjectCreate(0, name, OBJ_RECTANGLE, 0, t1, top, t2, bottom))
      return;
   ObjectSetInteger(0, name, OBJPROP_COLOR, InpSMCFillZones ? FillColor(zoneColor) : TextColor(zoneColor));
   ObjectSetInteger(0, name, OBJPROP_STYLE, style);
   ObjectSetInteger(0, name, OBJPROP_WIDTH, 1);
   ObjectSetInteger(0, name, OBJPROP_FILL, InpSMCFillZones);
   ObjectSetInteger(0, name, OBJPROP_BACK, true);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
}

int FindSMCOrderBlockShift(const MqlRates &rates[], const int breakShift,
                           const int side, const int lookback)
{
   int lastShift = (int)MathMin(breakShift + lookback, ArraySize(rates) - 1);
   for(int j = breakShift + 1; j <= lastShift; j++)
   {
      if(side > 0 && rates[j].close < rates[j].open)
         return j; // last bearish candle before bullish break
      if(side < 0 && rates[j].close > rates[j].open)
         return j; // last bullish candle before bearish break
   }
   return -1;
}

bool IsSMCOrderBlockInvalidated(const MqlRates &rates[], const int obShift, const int side)
{
   double invalidationPrice = (side > 0) ? rates[obShift].low : rates[obShift].high;
   for(int k = obShift - 1; k >= 1; k--)
   {
      if(side > 0 && rates[k].close < invalidationPrice)
         return true;
      if(side < 0 && rates[k].close > invalidationPrice)
         return true;
   }
   return false;
}

bool IsSMCFVGMitigated(const MqlRates &rates[], const int gapShift,
                       const double upper, const double lower)
{
   // Any later candle trading back into the gap is counted as mitigation.
   for(int k = gapShift - 1; k >= 1; k--)
   {
      if(rates[k].low <= upper && rates[k].high >= lower)
         return true;
   }
   return false;
}

void DrawSMCPreviousLevel(const string label, const double price,
                          const datetime startTime, const datetime endTime,
                          const color levelColor, const string suffix)
{
   if(price <= 0.0)
      return;
   DrawSMCSegment(CLSMC_PREFIX + suffix, startTime, price, endTime, price,
                  levelColor, STYLE_DASH, 1, true);
   DrawSMCText(CLSMC_PREFIX + suffix + "_TXT", endTime, price, label,
               levelColor, 8, ANCHOR_LEFT_LOWER);
}

//+------------------------------------------------------------------+
//| ICT killzones (session clock aware, DST handled in NEW_YORK mode)|
//+------------------------------------------------------------------+
void DrawICTKillzoneSession(const MqlRates &rates[], const int barsToUse,
                            const int startHour, const int endHour,
                            const string suffix, const string label, const color zoneColor)
{
   if(startHour == endHour || barsToUse < 2)
      return;

   datetime lastDayClock = 0;
   for(int i = barsToUse - 1; i >= 0; i--)
   {
      MqlDateTime c;
      TimeToStruct(ServerToClock(rates[i].time), c);
      int dayKey = c.year * 10000 + c.mon * 100 + c.day;
      c.hour = 0; c.min = 0; c.sec = 0;
      datetime dayStartClock = StructToTime(c);
      if(dayStartClock == lastDayClock)
         continue;
      lastDayClock = dayStartClock;

      datetime startClock = dayStartClock + startHour * 3600;
      datetime endClock   = dayStartClock + endHour * 3600;
      if(endClock <= startClock)
         endClock += 86400;                       // session crosses midnight
      datetime sessionStart = ClockToServer(startClock);
      datetime sessionEnd   = ClockToServer(endClock);

      double sessionHigh = 0.0, sessionLow = 0.0;
      bool found = false;
      for(int k = 0; k < barsToUse; k++)
      {
         if(rates[k].time < sessionStart || rates[k].time >= sessionEnd)
            continue;
         if(!found)
         {
            sessionHigh = rates[k].high;
            sessionLow  = rates[k].low;
            found = true;
         }
         else
         {
            sessionHigh = MathMax(sessionHigh, rates[k].high);
            sessionLow  = MathMin(sessionLow,  rates[k].low);
         }
      }

      if(found && sessionHigh > sessionLow)
      {
         string name = CLSMC_PREFIX + "ICT_KZ_" + suffix + "_" + IntegerToString(dayKey);
         DrawSMCRectangle(name, sessionStart, sessionHigh, sessionEnd, sessionLow, zoneColor, STYLE_DOT);
         DrawSMCText(name + "_TXT", sessionStart, sessionHigh,
                     "ICT " + label + " KILLZONE", zoneColor, 8, ANCHOR_LEFT_LOWER);
      }
   }
}

void DrawICTKillzones(const MqlRates &rates[], const int barsToUse)
{
   if(!InpICTEnabled || !InpICTShowKillzones || !g_canDraw)
      return;
   if(PeriodSeconds(ResolveSMCTimeframe()) > 3600)   // sessions are not meaningful above H1
      return;
   // Session hours are read on the clock chosen by InpICTSessionClock. In NEW_YORK mode they are
   // converted to broker time per date using US DST rules and the broker-clock model inputs.
   DrawICTKillzoneSession(rates, barsToUse, InpICTAsiaStartHour, InpICTAsiaEndHour,
                          "ASIA", "ASIA", clrLavender);
   DrawICTKillzoneSession(rates, barsToUse, InpICTLondonStartHour, InpICTLondonEndHour,
                          "LONDON", "LONDON", clrLightCyan);
   DrawICTKillzoneSession(rates, barsToUse, InpICTNewYorkAMStartHour, InpICTNewYorkAMEndHour,
                          "NYAM", "NEW YORK AM", clrMistyRose);
   DrawICTKillzoneSession(rates, barsToUse, InpICTNewYorkPMStartHour, InpICTNewYorkPMEndHour,
                          "NYPM", "NEW YORK PM", clrLemonChiffon);
}

void DrawICTOpenLevels(const datetime futureTime)
{
   if(!InpICTEnabled || !InpICTShowOpenLevels)
      return;

   datetime dayTime = iTime(_Symbol, PERIOD_D1, 0);
   double dayOpen = iOpen(_Symbol, PERIOD_D1, 0);
   if(dayTime > 0 && dayOpen > 0.0)
      DrawSMCPreviousLevel("DAILY OPEN", dayOpen, dayTime, futureTime, clrDodgerBlue, "ICT_DAILY_OPEN");

   datetime weekTime = iTime(_Symbol, PERIOD_W1, 0);
   double weekOpen = iOpen(_Symbol, PERIOD_W1, 0);
   if(weekTime > 0 && weekOpen > 0.0)
      DrawSMCPreviousLevel("WEEKLY OPEN", weekOpen, weekTime, futureTime, clrBlueViolet, "ICT_WEEKLY_OPEN");
}

void DrawICTMidnightOpen(const datetime futureTime)
{
   if(!InpICTEnabled || !InpICTShowMidnightOpen)
      return;

   datetime serverNow = TimeTradeServer();
   if(serverNow <= 0)
      return;

   datetime targetTime;
   if(InpICTSessionClock == ICT_CLOCK_NEW_YORK)
   {
      MqlDateTime c;
      TimeToStruct(ServerToClock(serverNow), c);
      c.hour = 0; c.min = 0; c.sec = 0;
      targetTime = ClockToServer(StructToTime(c));       // 00:00 New York today, in server time
   }
   else
   {
      MqlDateTime t;
      TimeToStruct(serverNow, t);
      t.hour = InpICTMidnightOpenServerHour;
      t.min  = InpICTMidnightOpenServerMinute;
      t.sec  = 0;
      targetTime = StructToTime(t);
      if(targetTime > serverNow)
         targetTime -= 86400;
   }

   ENUM_TIMEFRAMES tf = ResolveSMCTimeframe();
   int shift = iBarShift(_Symbol, tf, targetTime, false);
   if(shift < 0)
      return;

   datetime openBarTime = iTime(_Symbol, tf, shift);
   double openPrice = iOpen(_Symbol, tf, shift);
   if(openBarTime > 0 && openPrice > 0.0)
      DrawSMCPreviousLevel("ICT NY MIDNIGHT OPEN", openPrice, openBarTime,
                           futureTime, clrDeepSkyBlue, "ICT_NY_MIDNIGHT_OPEN");
}

void DrawICTDisplacements(const MqlRates &rates[], const int barsToUse)
{
   if(!InpICTEnabled || !InpICTShowDisplacement || InpICTMaxDisplacementMarks <= 0 || !g_canDraw)
      return;

   int drawn = 0;
   int maxShift = (int)MathMin(barsToUse - 15, 120);
   for(int s = 1; s <= maxShift && drawn < InpICTMaxDisplacementMarks; s++)
   {
      double avgRange = 0.0;
      int samples = 0;
      for(int k = s + 1; k <= s + 14 && k < barsToUse; k++)
      {
         avgRange += rates[k].high - rates[k].low;
         samples++;
      }
      if(samples < 10)
         continue;
      avgRange /= samples;

      double candleRange = rates[s].high - rates[s].low;
      double body = MathAbs(rates[s].close - rates[s].open);
      if(candleRange <= 0.0 || avgRange <= 0.0 ||
         body < avgRange * InpICTDisplacementBodyATR ||
         body / candleRange < InpICTMinBodyPercent)
         continue;

      bool bullish = (rates[s].close > rates[s].open);
      string name = CLSMC_PREFIX + "ICT_DISP_" + IntegerToString(drawn);
      DrawSMCText(name, rates[s].time,
                  bullish ? rates[s].low : rates[s].high,
                  bullish ? "ICT DISPLACEMENT UP" : "ICT DISPLACEMENT DOWN",
                  bullish ? clrLimeGreen : clrTomato, 8,
                  bullish ? ANCHOR_UPPER : ANCHOR_LOWER);
      drawn++;
   }
}

//+------------------------------------------------------------------+
// Hypothetical BUY/SELL SL/TP preview, refreshed from the timer (not drawn in structure-exit mode).
void DrawICTExitPreview()
{
   if(!InpSMCEnabled || !InpShowExitPreview)
      return;
   if(MQLInfoInteger(MQL_TESTER) && !MQLInfoInteger(MQL_VISUAL_MODE))
      return;

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick) || tick.bid <= 0.0 || tick.ask <= 0.0)
      return;
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   if(point <= 0.0)
      return;

   ENUM_TIMEFRAMES tf = ResolveSMCTimeframe();
   datetime startTime = iTime(_Symbol, tf, 1);
   datetime nowBar    = iTime(_Symbol, tf, 0);
   int sec = PeriodSeconds(tf);
   if(sec <= 0) sec = 3600;
   if(startTime <= 0 || nowBar <= 0)
      return;
   datetime futureTime = nowBar + (datetime)(sec * InpSMCZoneExtendBars);

   double spread = tick.ask - tick.bid;
   double brokerDistance = (double)MathMax(SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                                           SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * point;
   double stopDistance = 0.0, targetDistance = 0.0;
   if(!GetConfiguredExitDistances(spread, brokerDistance, stopDistance, targetDistance))
      return;

   string keys[] = {"ICT_BUY_SL_PREVIEW", "ICT_BUY_TP_PREVIEW", "ICT_SELL_SL_PREVIEW", "ICT_SELL_TP_PREVIEW",
                    "ICT_BUY_ENTRY_PREVIEW", "ICT_SELL_ENTRY_PREVIEW"};
   for(int i = 0; i < ArraySize(keys); i++)
   {
      ObjectDelete(0, CLSMC_PREFIX + keys[i]);
      ObjectDelete(0, CLSMC_PREFIX + keys[i] + "_TXT");
   }

   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   string sdTxt = StringFormat("%.0f pts", stopDistance / point);
   string tdTxt = StringFormat("%.0f pts", targetDistance / point);
   DrawSMCPreviousLevel("BUY ENTRY PREVIEW (ask)",  NormalizeDouble(tick.ask, digits), startTime, futureTime, clrDodgerBlue, keys[4]);
   DrawSMCPreviousLevel("SELL ENTRY PREVIEW (bid)", NormalizeDouble(tick.bid, digits), startTime, futureTime, clrOrange,     keys[5]);
   DrawSMCPreviousLevel("BUY SL PREVIEW -" + sdTxt,  NormalizeDouble(tick.ask - stopDistance,   digits), startTime, futureTime, clrTomato,    keys[0]);
   DrawSMCPreviousLevel("BUY TP PREVIEW +" + tdTxt,  NormalizeDouble(tick.ask + targetDistance, digits), startTime, futureTime, clrLimeGreen, keys[1]);
   DrawSMCPreviousLevel("SELL SL PREVIEW +" + sdTxt, NormalizeDouble(tick.bid + stopDistance,   digits), startTime, futureTime, clrTomato,    keys[2]);
   DrawSMCPreviousLevel("SELL TP PREVIEW -" + tdTxt, NormalizeDouble(tick.bid - targetDistance, digits), startTime, futureTime, clrLimeGreen, keys[3]);
   ChartRedraw(0);
}

//+------------------------------------------------------------------+
bool DrawSMCMap()
{
   ENUM_TIMEFRAMES tf = ResolveSMCTimeframe();
   int depth = InpSMCSwingDepth;
   int requestBars = InpSMCHistoryBars + depth * 2 + 20;
   MqlRates rates[];
   ArraySetAsSeries(rates, true);
   int copied = CopyRates(_Symbol, tf, 0, requestBars, rates);
   if(copied < depth * 2 + 30)
   {
      if(TimeCurrent() - g_smcLastWarn >= 60)      // rate-limit the log
      {
         Print("CandleLab SMC: not enough price history yet for ", EnumToString(tf));
         g_smcLastWarn = TimeCurrent();
      }
      return false;
   }

   DeleteSMCObjects();
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   if(point <= 0.0)
      return false;

   int barsToUse = (int)MathMin(copied, InpSMCHistoryBars + depth * 2 + 5);
   int periodSec = PeriodSeconds(tf);
   datetime futureTime = (periodSec > 0) ? rates[0].time + (datetime)(periodSec * InpSMCZoneExtendBars)
                                         : rates[0].time + 3600;

   // 1) Confirmed swing points, HH/HL/LH/LL labels, and equal highs/lows.
   double previousHigh = 0.0;
   double previousLow = 0.0;
   datetime previousHighTime = 0;
   datetime previousLowTime = 0;
   double latestSwingHigh = 0.0;
   double latestSwingLow = 0.0;
   datetime latestSwingHighTime = 0;
   datetime latestSwingLowTime = 0;
   int swingNumber = 0;
   double dealingEquilibrium = 0.0;
   datetime buyAreaStart = 0;
   double buyAreaTop = 0.0;
   double buyAreaBottom = 0.0;
   string buyAreaSource = "";
   datetime sellAreaStart = 0;
   double sellAreaTop = 0.0;
   double sellAreaBottom = 0.0;
   string sellAreaSource = "";

   for(int s = barsToUse - depth - 1; s >= depth + 1; s--)
   {
      bool swingHigh = IsSMCSwingHigh(rates, s, depth);
      bool swingLow  = IsSMCSwingLow(rates, s, depth);

      if(swingHigh)
      {
         double price = rates[s].high;
         string label = (previousHigh <= 0.0) ? "SwH" : ((price > previousHigh) ? "HH" : "LH");
         if(InpSMCShowSwingLabels)
            DrawSMCText(CLSMC_PREFIX + "SW_H_" + IntegerToString(swingNumber),
                        rates[s].time, price, label, clrTomato, 8, ANCHOR_LOWER);
         if(InpSMCShowLiquidity && previousHigh > 0.0 &&
            MathAbs(price - previousHigh) <= InpSMCEqualLevelTolerancePoints * point)
         {
            double equalPrice = (price + previousHigh) * 0.5;
            DrawSMCSegment(CLSMC_PREFIX + "EQH_" + IntegerToString(swingNumber),
                           previousHighTime, equalPrice, rates[s].time, equalPrice,
                           clrMagenta, STYLE_DOT, 2, true);
            DrawSMCText(CLSMC_PREFIX + "EQH_TXT_" + IntegerToString(swingNumber),
                        rates[s].time, equalPrice, "EQH / BSL", clrMagenta, 8, ANCHOR_LEFT_LOWER);
         }
         previousHigh = price;
         previousHighTime = rates[s].time;
         latestSwingHigh = price;
         latestSwingHighTime = rates[s].time;
         swingNumber++;
      }

      if(swingLow)
      {
         double price = rates[s].low;
         string label = (previousLow <= 0.0) ? "SwL" : ((price > previousLow) ? "HL" : "LL");
         if(InpSMCShowSwingLabels)
            DrawSMCText(CLSMC_PREFIX + "SW_L_" + IntegerToString(swingNumber),
                        rates[s].time, price, label, clrDeepSkyBlue, 8, ANCHOR_UPPER);
         if(InpSMCShowLiquidity && previousLow > 0.0 &&
            MathAbs(price - previousLow) <= InpSMCEqualLevelTolerancePoints * point)
         {
            double equalPrice = (price + previousLow) * 0.5;
            DrawSMCSegment(CLSMC_PREFIX + "EQL_" + IntegerToString(swingNumber),
                           previousLowTime, equalPrice, rates[s].time, equalPrice,
                           clrAqua, STYLE_DOT, 2, true);
            DrawSMCText(CLSMC_PREFIX + "EQL_TXT_" + IntegerToString(swingNumber),
                        rates[s].time, equalPrice, "EQL / SSL", clrAqua, 8, ANCHOR_LEFT_UPPER);
         }
         previousLow = price;
         previousLowTime = rates[s].time;
         latestSwingLow = price;
         latestSwingLowTime = rates[s].time;
         swingNumber++;
      }
   }

   if(latestSwingHigh > latestSwingLow && latestSwingLow > 0.0)
      dealingEquilibrium = (latestSwingHigh + latestSwingLow) * 0.5;

   // 2) Market structure: close beyond the latest confirmed swing = BOS/CHoCH.
   SMCBreakEvent events[];
   int eventCount = 0;
   double trackedHigh = 0.0;
   double trackedLow = 0.0;
   int trackedHighShift = -1;
   int trackedLowShift = -1;
   bool highAlreadyBroken = false;
   bool lowAlreadyBroken = false;
   int trendDirection = 0; // +1 bullish, -1 bearish, 0 not established

   for(int currentShift = barsToUse - depth - 2; currentShift >= 1; currentShift--)
   {
      int candidateShift = currentShift + depth;
      if(candidateShift < barsToUse - depth)
      {
         if(IsSMCSwingHigh(rates, candidateShift, depth))
         {
            trackedHigh = rates[candidateShift].high;
            trackedHighShift = candidateShift;
            highAlreadyBroken = false;
         }
         if(IsSMCSwingLow(rates, candidateShift, depth))
         {
            trackedLow = rates[candidateShift].low;
            trackedLowShift = candidateShift;
            lowAlreadyBroken = false;
         }
      }

      int breakSide = 0;
      int pivotShift = -1;
      bool isChoch = false;
      if(trackedHigh > 0.0 && !highAlreadyBroken && rates[currentShift].close > trackedHigh)
      {
         breakSide = 1;
         pivotShift = trackedHighShift;
         isChoch = (trendDirection < 0);
         highAlreadyBroken = true;
      }
      else if(trackedLow > 0.0 && !lowAlreadyBroken && rates[currentShift].close < trackedLow)
      {
         breakSide = -1;
         pivotShift = trackedLowShift;
         isChoch = (trendDirection > 0);
         lowAlreadyBroken = true;
      }

      if(breakSide != 0 && pivotShift >= 0)
      {
         trendDirection = breakSide;
         SMCBreakEvent brk;
         brk.breakShift = currentShift;
         brk.pivotShift = pivotShift;
         brk.obShift = FindSMCOrderBlockShift(rates, currentShift, breakSide, InpSMCOrderBlockLookback);
         brk.side = breakSide;
         brk.isChoch = isChoch;
         int newSize = ArrayResize(events, eventCount + 1);
         if(newSize > eventCount)
         {
            events[eventCount] = brk;
            eventCount++;
         }
      }
   }

   // Render most recent structure events first, so chart stays readable.
   int structureDrawn = 0;
   int obDrawn = 0;
   for(int e = eventCount - 1; e >= 0; e--)
   {
      SMCBreakEvent brk = events[e];
      color eventColor = (brk.side > 0) ? clrLimeGreen : clrOrangeRed;
      string eventLabel = brk.isChoch ? "CHoCH" : "BOS";
      if(InpSMCShowBOSCHoCH && structureDrawn < InpSMCMaxStructureMarks)
      {
         string base = CLSMC_PREFIX + "STRUCT_" + IntegerToString(structureDrawn);
         double level = (brk.side > 0) ? rates[brk.pivotShift].high : rates[brk.pivotShift].low;
         DrawSMCSegment(base + "_LINE", rates[brk.pivotShift].time, level,
                        rates[brk.breakShift].time, level, eventColor, STYLE_SOLID, 2, false);
         DrawSMCText(base + "_TXT", rates[brk.breakShift].time, level,
                     eventLabel + (brk.side > 0 ? " UP" : " DOWN"),
                     eventColor, 8, (brk.side > 0 ? ANCHOR_LOWER : ANCHOR_UPPER));
         structureDrawn++;
      }

      if(InpSMCShowOrderBlocks && brk.obShift >= 0 && obDrawn < InpSMCMaxOrderBlocks &&
         !IsSMCOrderBlockInvalidated(rates, brk.obShift, brk.side))
      {
         string obName = CLSMC_PREFIX + "OB_" + IntegerToString(obDrawn);
         color obColor = (brk.side > 0) ? clrSeaGreen : clrIndianRed;
         DrawSMCRectangle(obName, rates[brk.obShift].time, rates[brk.obShift].high,
                          futureTime, rates[brk.obShift].low, obColor, STYLE_SOLID);
         DrawSMCText(obName + "_TXT", rates[brk.obShift].time,
                     (rates[brk.obShift].high + rates[brk.obShift].low) * 0.5,
                     (brk.side > 0 ? "BULLISH OB" : "BEARISH OB"), obColor, 8, ANCHOR_CENTER);

         if(InpICTEnabled && InpICTShowTradeAreas && dealingEquilibrium > 0.0)
         {
            double zoneTop = rates[brk.obShift].high;
            double zoneBottom = rates[brk.obShift].low;
            double zoneMid = (zoneTop + zoneBottom) * 0.5;
            if(brk.side > 0 && (!InpICTRequireDiscountPremium || zoneMid <= dealingEquilibrium) &&
               rates[brk.obShift].time > buyAreaStart)
            {
               buyAreaStart = rates[brk.obShift].time;
               buyAreaTop = zoneTop;
               buyAreaBottom = zoneBottom;
               buyAreaSource = "ORDER BLOCK";
            }
            if(brk.side < 0 && (!InpICTRequireDiscountPremium || zoneMid >= dealingEquilibrium) &&
               rates[brk.obShift].time > sellAreaStart)
            {
               sellAreaStart = rates[brk.obShift].time;
               sellAreaTop = zoneTop;
               sellAreaBottom = zoneBottom;
               sellAreaSource = "ORDER BLOCK";
            }
         }
         obDrawn++;
      }
      if(structureDrawn >= InpSMCMaxStructureMarks && obDrawn >= InpSMCMaxOrderBlocks)
         break;
   }

   // 3) Fair Value Gaps (three-candle imbalance); only unmitigated gaps are drawn.
   if(InpSMCShowFVG && InpSMCMaxFVGs > 0)
   {
      int fvgDrawn = 0;
      for(int s = 1; s < barsToUse - 2 && fvgDrawn < InpSMCMaxFVGs; s++)
      {
         bool bullishGap = (rates[s].low > rates[s + 2].high);
         bool bearishGap = (rates[s].high < rates[s + 2].low);
         if(!bullishGap && !bearishGap)
            continue;

         double upper = bullishGap ? rates[s].low : rates[s + 2].low;
         double lower = bullishGap ? rates[s + 2].high : rates[s].high;
         if(upper <= lower || IsSMCFVGMitigated(rates, s, upper, lower))
            continue;

         string name = CLSMC_PREFIX + "FVG_" + IntegerToString(fvgDrawn);
         color gapColor = bullishGap ? clrTurquoise : clrGold;
         DrawSMCRectangle(name, rates[s + 2].time, upper, futureTime, lower, gapColor, STYLE_DOT);
         DrawSMCText(name + "_TXT", rates[s + 2].time, (upper + lower) * 0.5,
                     bullishGap ? "BULL FVG" : "BEAR FVG", gapColor, 8, ANCHOR_CENTER);

         if(InpICTEnabled && InpICTShowConsequentEncroachment)
         {
            double ce = (upper + lower) * 0.5;
            DrawSMCSegment(name + "_CE", rates[s + 2].time, ce, futureTime, ce,
                           clrSlateBlue, STYLE_DASH, 1, false);
            DrawSMCText(name + "_CE_TXT", futureTime, ce, "FVG CE 50%", clrSlateBlue, 7, ANCHOR_LEFT);
         }

         if(InpICTEnabled && InpICTShowTradeAreas && dealingEquilibrium > 0.0)
         {
            double zoneMid = (upper + lower) * 0.5;
            datetime zoneTime = rates[s + 2].time;
            if(bullishGap && (!InpICTRequireDiscountPremium || zoneMid <= dealingEquilibrium) &&
               zoneTime > buyAreaStart)
            {
               buyAreaStart = zoneTime;
               buyAreaTop = upper;
               buyAreaBottom = lower;
               buyAreaSource = "FVG";
            }
            if(bearishGap && (!InpICTRequireDiscountPremium || zoneMid >= dealingEquilibrium) &&
               zoneTime > sellAreaStart)
            {
               sellAreaStart = zoneTime;
               sellAreaTop = upper;
               sellAreaBottom = lower;
               sellAreaSource = "FVG";
            }
         }
         fvgDrawn++;
      }
   }

   DrawAdvancedArrays(rates, barsToUse, futureTime);   // v0.90: breakers, mitigation, IFVG, BPR

   // 4) Swing liquidity reference levels and simple wick-rejection sweep markers.
   if(InpSMCShowLiquidity)
   {
      if(latestSwingHigh > 0.0 && latestSwingHighTime > 0)
      {
         DrawSMCSegment(CLSMC_PREFIX + "BSL_RAY", latestSwingHighTime, latestSwingHigh,
                        futureTime, latestSwingHigh, clrMagenta, STYLE_DASH, 1, true);
         DrawSMCText(CLSMC_PREFIX + "BSL_RAY_TXT", futureTime, latestSwingHigh,
                     "BUY-SIDE LIQUIDITY", clrMagenta, 8, ANCHOR_LEFT_LOWER);
         if(rates[1].high > latestSwingHigh && rates[1].close < latestSwingHigh)
            DrawSMCText(CLSMC_PREFIX + "BSL_SWEEP", rates[1].time, rates[1].high,
                        "BSL SWEEP", clrMagenta, 9, ANCHOR_LOWER);
      }
      if(latestSwingLow > 0.0 && latestSwingLowTime > 0)
      {
         DrawSMCSegment(CLSMC_PREFIX + "SSL_RAY", latestSwingLowTime, latestSwingLow,
                        futureTime, latestSwingLow, clrAqua, STYLE_DASH, 1, true);
         DrawSMCText(CLSMC_PREFIX + "SSL_RAY_TXT", futureTime, latestSwingLow,
                     "SELL-SIDE LIQUIDITY", clrAqua, 8, ANCHOR_LEFT_UPPER);
         if(rates[1].low < latestSwingLow && rates[1].close > latestSwingLow)
            DrawSMCText(CLSMC_PREFIX + "SSL_SWEEP", rates[1].time, rates[1].low,
                        "SSL SWEEP", clrAqua, 9, ANCHOR_UPPER);
      }
   }

   // 5) Premium / discount dealing range from the latest confirmed swing high/low.
   if(InpSMCShowPremiumDiscount && latestSwingHigh > latestSwingLow &&
      latestSwingHigh > 0.0 && latestSwingLow > 0.0)
   {
      double equilibrium = (latestSwingHigh + latestSwingLow) * 0.5;
      datetime rangeStart = (latestSwingHighTime < latestSwingLowTime) ? latestSwingHighTime : latestSwingLowTime;
      DrawSMCRectangle(CLSMC_PREFIX + "PREMIUM", rangeStart, latestSwingHigh,
                       futureTime, equilibrium, clrMistyRose, STYLE_DOT);
      DrawSMCRectangle(CLSMC_PREFIX + "DISCOUNT", rangeStart, equilibrium,
                       futureTime, latestSwingLow, clrHoneydew, STYLE_DOT);
      DrawSMCSegment(CLSMC_PREFIX + "EQUILIBRIUM", rangeStart, equilibrium,
                     futureTime, equilibrium, clrSilver, STYLE_DASH, 1, false);
      DrawSMCText(CLSMC_PREFIX + "PREMIUM_TXT", futureTime, (latestSwingHigh + equilibrium) * 0.5,
                  "PREMIUM", clrFireBrick, 8, ANCHOR_LEFT);
      DrawSMCText(CLSMC_PREFIX + "EQ_TXT", futureTime, equilibrium, "EQUILIBRIUM 50%", clrGray, 8, ANCHOR_LEFT);
      DrawSMCText(CLSMC_PREFIX + "DISCOUNT_TXT", futureTime, (latestSwingLow + equilibrium) * 0.5,
                  "DISCOUNT", clrForestGreen, 8, ANCHOR_LEFT);
   }

   // 6) ICT buy/sell areas: newest valid bullish zone in discount and bearish zone in premium.
   if(InpICTEnabled && InpICTShowTradeAreas)
   {
      if(buyAreaTop > buyAreaBottom && buyAreaStart > 0)
      {
         DrawSMCRectangle(CLSMC_PREFIX + "ICT_BUY_AREA", buyAreaStart, buyAreaTop,
                          futureTime, buyAreaBottom, clrPaleGreen, STYLE_SOLID);
         DrawSMCText(CLSMC_PREFIX + "ICT_BUY_AREA_TXT", futureTime,
                     (buyAreaTop + buyAreaBottom) * 0.5,
                     "ICT BUY AREA - " + buyAreaSource, clrDarkGreen, 9, ANCHOR_LEFT);
      }
      if(sellAreaTop > sellAreaBottom && sellAreaStart > 0)
      {
         DrawSMCRectangle(CLSMC_PREFIX + "ICT_SELL_AREA", sellAreaStart, sellAreaTop,
                          futureTime, sellAreaBottom, clrMistyRose, STYLE_SOLID);
         DrawSMCText(CLSMC_PREFIX + "ICT_SELL_AREA_TXT", futureTime,
                     (sellAreaTop + sellAreaBottom) * 0.5,
                     "ICT SELL AREA - " + sellAreaSource, clrMaroon, 9, ANCHOR_LEFT);
      }
   }

   // Publish the zones for the confluence gate
   g_buyAreaValid   = (InpICTEnabled && InpICTShowTradeAreas && buyAreaTop > buyAreaBottom && buyAreaStart > 0);
   g_sellAreaValid  = (InpICTEnabled && InpICTShowTradeAreas && sellAreaTop > sellAreaBottom && sellAreaStart > 0);
   g_buyAreaTop     = buyAreaTop;
   g_buyAreaBottom  = buyAreaBottom;
   g_sellAreaTop    = sellAreaTop;
   g_sellAreaBottom = sellAreaBottom;
   g_trendDirection = trendDirection;
   g_oteValid       = false;

   // 7) ICT extensions: OTE, killzones, displacement and open-price references.
   if(InpICTEnabled)
   {
      // OTE only makes sense on the leg that matches the structure trend:
      // bullish = swing low then swing high (impulse up); bearish = swing high then swing low.
      bool legUp = (latestSwingLowTime < latestSwingHighTime);
      if(InpICTShowOTE && trendDirection != 0 && ((trendDirection > 0) == legUp) &&
         latestSwingHigh > latestSwingLow && latestSwingLow > 0.0 && latestSwingHigh > 0.0)
      {
         double range = latestSwingHigh - latestSwingLow;
         double oteTop = 0.0;
         double oteBottom = 0.0;
         if(trendDirection > 0)
         {
            oteTop = latestSwingHigh - range * InpICTOTELower;
            oteBottom = latestSwingHigh - range * InpICTOTEUpper;
         }
         else
         {
            oteTop = latestSwingLow + range * InpICTOTEUpper;
            oteBottom = latestSwingLow + range * InpICTOTELower;
         }
         g_oteValid = true;
         g_oteTop = oteTop;
         g_oteBottom = oteBottom;
         g_oteSide = trendDirection;

         datetime rangeStart = (latestSwingHighTime < latestSwingLowTime) ? latestSwingHighTime : latestSwingLowTime;
         DrawSMCRectangle(CLSMC_PREFIX + "ICT_OTE", rangeStart, oteTop,
                          futureTime, oteBottom, clrLightSteelBlue, STYLE_DASH);
         DrawSMCText(CLSMC_PREFIX + "ICT_OTE_TXT", futureTime, (oteTop + oteBottom) * 0.5,
                     (trendDirection > 0 ? "BULLISH ICT OTE 62-79%" : "BEARISH ICT OTE 62-79%"),
                     clrMidnightBlue, 8, ANCHOR_LEFT);
      }

      DrawICTKillzones(rates, barsToUse);
      DrawICTDisplacements(rates, barsToUse);
      DrawICTOpenLevels(futureTime);
      DrawICTMidnightOpen(futureTime);
   }

   // 8) Previous day/week high and low as external liquidity reference levels.
   if(InpSMCShowPreviousDayLevels)
   {
      datetime dayTime = iTime(_Symbol, PERIOD_D1, 1);
      double pdh = iHigh(_Symbol, PERIOD_D1, 1);
      double pdl = iLow(_Symbol, PERIOD_D1, 1);
      if(dayTime > 0)
      {
         DrawSMCPreviousLevel("PDH", pdh, dayTime, futureTime, clrViolet, "PDH");
         DrawSMCPreviousLevel("PDL", pdl, dayTime, futureTime, clrViolet, "PDL");
      }
   }
   if(InpSMCShowPreviousWeekLevels)
   {
      datetime weekTime = iTime(_Symbol, PERIOD_W1, 1);
      double pwh = iHigh(_Symbol, PERIOD_W1, 1);
      double pwl = iLow(_Symbol, PERIOD_W1, 1);
      if(weekTime > 0)
      {
         DrawSMCPreviousLevel("PWH", pwh, weekTime, futureTime, clrDarkViolet, "PWH");
         DrawSMCPreviousLevel("PWL", pwl, weekTime, futureTime, clrDarkViolet, "PWL");
      }
   }

   ChartRedraw(0);
   return true;
}

//+------------------------------------------------------------------+
void UpdateDashboard(const bool force = false)
{
   if(!InpShowDashboard) return;
   ulong nowMs = ClockMs();
   if(!force && nowMs - g_lastDashMs < 250) return;   // throttle: Comment() on every tick is wasteful
   g_lastDashMs = nowMs;

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return;
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double dayLoss = MathMax(0.0, g_dayStartEquity - equity);
   double dayLimit = g_dayStartEquity * InpMaxDailyDrawdownPercent / 100.0;

   int positions = 0;
   double pnl = 0.0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         (ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
         continue;
      positions++;
      pnl += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
   }
   g_openPositions = positions;
   g_todayEntries = CountTodayEntriesCached();

   string mode = InpEnableDemoOrders ? "DEMO AUTO" : "VISUAL ONLY - NO ORDERS";
   string txt = "CANDLELAB TICKPULSE SMC + ICT v" + CL_VERSION + " | " + mode + "\n";
   txt += StringFormat("Engine: %s | Burst: %s | Bias: %s | M1 ER: %.2f | Loss streak: %d\n",
                       EngineName(),
                       (g_burstDir > 0 ? "UP armed" : (g_burstDir < 0 ? "DOWN armed" : "none")),
                       (g_bias > 0 ? "UP" : (g_bias < 0 ? "DOWN" : "neutral")),
                       g_m1ER, g_lossStreak);
   txt += StringFormat("SMC map: %s | TF: %s | Structure/OB/FVG/Liquidity/P-D\n",
                       (InpSMCEnabled ? "ON" : "OFF"), EnumToString(ResolveSMCTimeframe()));
   txt += StringFormat("ICT: %s | clock: %s | OTE/Killzones/Displacement/Buy-Sell Areas\n",
                       (InpICTEnabled ? "ON" : "OFF"),
                       (InpICTSessionClock == ICT_CLOCK_NEW_YORK ? "NEW YORK (auto DST)" : "BROKER SERVER"));
   txt += StringFormat("Gate: %s%s%s%s%s\n", (InpGateEnabled ? "ON " : "OFF"),
                       (InpGateEnabled && InpGateRequireArea ? "area " : ""),
                       (InpGateEnabled && InpGateRequireOTE ? "OTE " : ""),
                       (InpGateEnabled && InpGateRequireTrendAlign ? "trend " : ""),
                       (InpGateEnabled && InpGateRequireKillzone ? "killzone" : ""));
   if(InpExitMode == CL_EXIT_FIXED_POINTS)
      txt += StringFormat("Exit settings: FIXED POINTS | SL %d pts | TP %d pts\n",
                          InpUserStopLossPoints, InpUserTakeProfitPoints);
   else if(InpExitMode == CL_EXIT_HOLDING_ADAPTIVE)
      txt += StringFormat("Exit settings: ADAPTIVE to %ds hold | SL x%.2f | TP R:R %.2f\n",
                          InpMaxHoldingSeconds, InpAdaptiveStopFactor, InpRewardRisk);
   else if(InpExitMode == CL_EXIT_BURST_STRUCTURE)
      txt += StringFormat("Exit settings: BURST STRUCTURE | min R:R %.2f | early-fail %ds | hold %ds\n",
                          InpMinRewardRisk, InpEarlyFailSeconds, InpMaxHoldingSeconds);
   else
      txt += StringFormat("Exit settings: ATR SL x%.2f | TP R:R %.2f\n",
                          InpStopATRMultiplier, InpRewardRisk);
   txt += _Symbol + " | Entry: rolling M1 ticks | Window: " + IntegerToString(InpLookbackSeconds) + " sec\n";
   txt += StringFormat("Bid: %.*f  Ask: %.*f  Spread: %.1f / %d pts\n",
                       _Digits, tick.bid, _Digits, tick.ask, g_spreadPoints, InpMaxSpreadPoints);
   txt += StringFormat("Signal: %s | Mid move: %.1f pts | Trigger: %.1f pts\n",
                       g_signal, g_movePoints, g_thresholdPoints);
   txt += StringFormat("Directional ticks: %d | Efficiency: %.2f | ATR(M1): %.*f\n",
                       g_directionalTicks, g_efficiency, _Digits, g_atrPrice);
   txt += StringFormat("Equity: %.2f %s | Day DD: %.2f / %.2f | Open P/L: %.2f\n",
                       equity, AccountInfoString(ACCOUNT_CURRENCY), dayLoss, dayLimit, pnl);
   txt += StringFormat("Entries today: %d/%d | This candle: %d/%d | Open: %d/%d\n",
                       g_todayEntries, InpMaxTradesPerDay, g_entriesThisBar, InpMaxEntriesPerM1,
                       g_openPositions, InpMaxOpenPositions);
   txt += StringFormat("Last size: %.3f lots | Estimated SL risk: %.2f %s\n",
                       g_lastLots, g_lastRiskMoney, AccountInfoString(ACCOUNT_CURRENCY));
   txt += StringFormat("Spread avg: %.1f pts (spike filter %s) | Partial: %s | Day target: %s | Fri cut/close: %s/%s\n",
                       g_spreadAvgPoints,
                       (InpMaxSpreadSpikeRatio > 0.0 ? StringFormat("x%.1f", InpMaxSpreadSpikeRatio) : "off"),
                       (InpUsePartialClose ? StringFormat("%.0f%% @ %.2fR", InpPartialPercent, InpPartialAtR) : "off"),
                       (InpDailyProfitTargetPercent > 0.0 ? StringFormat("%.2f%%", InpDailyProfitTargetPercent) : "off"),
                       (InpFridayCutoffHour >= 0 ? IntegerToString(InpFridayCutoffHour) + "h" : "off"),
                       (InpFridayCloseHour >= 0 ? IntegerToString(InpFridayCloseHour) + "h" : "off"));
   if(InpEntryMode == CL_ENTRY_SMC_SWEEP)
      txt += StringFormat("SMC sweep %s/%s | bias: %s | setup: %s | pulse: %s\n",
                          TfName(InpSweepTF), TfName(InpSweepBiasTF),
                          (g_swBias > 0 ? "BULLISH" : (g_swBias < 0 ? "BEARISH" : "neutral")),
                          (g_sw.valid ? StringFormat("%s %s %s-%s SL %s", (g_sw.dir > 0 ? "BUY" : "SELL"),
                                                     SweepSrcName(g_sw.source),
                                                     DoubleToString(g_sw.zoneBot, _Digits),
                                                     DoubleToString(g_sw.zoneTop, _Digits),
                                                     DoubleToString(g_sw.sl, _Digits)) : "none"),
                          g_pulseText);
   if(InpEntryMode == CL_ENTRY_SMC_SWEEP)
   {
      txt += StringFormat("Bias D1/H4/%s: %s / %s / %s | PO3: %s | Window: %s | SMT: %s\n",
                          TfName(InpSweepBiasTF), BiasStr(g_biasD1), BiasStr(g_biasH4), BiasStr(g_swBias),
                          (g_midnightOpen > 0.0 ? (tick.bid < g_midnightOpen ? "below NY midnight open" : "above NY midnight open") : "-"),
                          (InSilverBullet() ? "SILVER BULLET" : (IsInAnyKillzone() ? "KILLZONE" : "closed")),
                          (InpUseSMT ? g_smtText : "off"));
      if(g_swPendingTicket > 0)
         txt += StringFormat("Working order #%I64u: %s LIMIT @ %s\n", g_swPendingTicket,
                             (g_sw.dir > 0 ? "BUY" : "SELL"), DoubleToString(g_swEntryPrice, _Digits));
      else if(g_sw.valid && g_swEntryPrice > 0.0)
         txt += StringFormat("Planned entry: %s LIMIT @ %s (%s)\n", (g_sw.dir > 0 ? "BUY" : "SELL"),
                             DoubleToString(g_swEntryPrice, _Digits), EntryTypeName());
   }
   if(InpEntryMode == CL_ENTRY_STRUCTURE_SCALP)
      txt += StructureDashboardText() + "\n";
   txt += SessionStatsText() + "\n";
   txt += "Status: " + g_status + "\n";
   txt += "ORDER EXECUTION (when enabled) is DEMO-account only. SL estimate excludes future commission, slippage and gaps.";
   Comment(txt);
}
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| v0.80 - helpers                                                  |
//+------------------------------------------------------------------+
string EngineName()
{
   if(InpEntryMode == CL_ENTRY_STRUCTURE_SCALP) return "STRUCTURE SCALP";
   if(InpEntryMode == CL_ENTRY_SMC_SWEEP)      return "SMC SWEEP";
   if(InpEntryMode == CL_ENTRY_CONFIRMED_FADE) return "CONFIRMED FADE";
   return "RAW BURST";
}

string TfName(const ENUM_TIMEFRAMES tf)
{
   ENUM_TIMEFRAMES t = (tf == PERIOD_CURRENT) ? (ENUM_TIMEFRAMES)_Period : tf;
   return StringSubstr(EnumToString(t), 7);
}

//+------------------------------------------------------------------+
//| Tick pulse from the EA's own tick buffer                         |
//| +1 = active buying pulse, -1 = active selling pulse, 0 = none    |
//+------------------------------------------------------------------+
int TickPulse(const long nowMsc)
{
   if(g_tickCount < 3)
   {
      g_pulseText = "warming up";
      return 0;
   }
   long winFrom  = nowMsc - (long)InpPulseWindowSec * 1000;
   long baseFrom = nowMsc - (long)InpPulseBaselineSec * 1000;
   int  up = 0, dn = 0, win = 0, base = 0;
   long oldest = nowMsc;

   for(int step = 0; step < g_tickCount; step++)
   {
      int  idx = (g_tickHead - step + CL_TICK_BUFFER_SIZE) % CL_TICK_BUFFER_SIZE;
      long t   = g_ticks[idx].time_msc;
      if(t < baseFrom)
         break;
      base++;
      oldest = t;
      if(t >= winFrom && step + 1 < g_tickCount)
      {
         win++;
         int older = (idx - 1 + CL_TICK_BUFFER_SIZE) % CL_TICK_BUFFER_SIZE;
         double d = g_ticks[idx].mid - g_ticks[older].mid;
         if(d > _Point * 0.05)       up++;
         else if(d < -_Point * 0.05) dn++;
      }
   }

   double spanSec  = MathMax(1.0, (double)(nowMsc - oldest) / 1000.0);
   double rateWin  = (double)win / (double)InpPulseWindowSec;
   double rateBase = (double)base / spanSec;
   bool   haveBase = (spanSec >= InpPulseWindowSec * 2.0);
   bool   active   = !haveBase || rateWin >= InpPulseRateMult * rateBase;
   double imb      = (up + dn > 0) ? (double)(up - dn) / (double)(up + dn) : 0.0;

   g_pulseText = StringFormat("%d ticks %.1f/s vs %.1f/s, up %d dn %d, imb %+.2f %s",
                              win, rateWin, rateBase, up, dn, imb, (active ? "ACTIVE" : "quiet"));
   if(win < InpPulseMinTicks || !active)
      return 0;
   if(imb >=  InpPulseImbalance) return 1;
   if(imb <= -InpPulseImbalance) return -1;
   return 0;
}

//+------------------------------------------------------------------+
//| SMC sweep engine                                                 |
//| Both directions run the bullish logic on mirrored prices         |
//| (short side: price -> -price, high <-> low), then map back.      |
//+------------------------------------------------------------------+
string SweepLastKey()
{
   return StringFormat("CLTP_SW_%I64d_%I64u", (long)AccountInfoInteger(ACCOUNT_LOGIN), InpMagicNumber);
}

bool SweepIsUsed(const datetime t)
{
   for(int i = ArraySize(g_swUsed) - 1; i >= 0; i--)
      if(g_swUsed[i] == t)
         return true;
   return false;
}

void SweepAddUsed(const datetime t)
{
   if(t <= 0 || SweepIsUsed(t))
      return;
   int sz = ArraySize(g_swUsed);
   if(sz >= 64)
   {
      for(int i = 1; i < sz; i++)
         g_swUsed[i - 1] = g_swUsed[i];
      sz--;
   }
   ArrayResize(g_swUsed, sz + 1);
   g_swUsed[sz] = t;
}

double SweepATR()
{
   double b[1];
   if(g_swAtrHandle == INVALID_HANDLE || CopyBuffer(g_swAtrHandle, 0, 1, 1, b) != 1)
      return 0.0;
   return b[0];
}

int SwMinIdx(const double &a[], const int start, const int count, const int n)
{
   int best = -1;
   double v = DBL_MAX;
   for(int k = start; k < start + count && k < n; k++)
      if(k >= 0 && a[k] < v) { v = a[k]; best = k; }
   return best;
}

int SwMaxIdx(const double &a[], const int start, const int count, const int n)
{
   int best = -1;
   double v = -DBL_MAX;
   for(int k = start; k < start + count && k < n; k++)
      if(k >= 0 && a[k] > v) { v = a[k]; best = k; }
   return best;
}

// Structure bias of one timeframe (close beyond the last confirmed swing) + its dealing range
int StructureBiasTF(const ENUM_TIMEFRAMES tf, double &rangeHigh, double &rangeLow)
{
   rangeHigh = 0.0;
   rangeLow  = 0.0;
   MqlRates r[];
   ArraySetAsSeries(r, true);
   int n = CopyRates(_Symbol, tf, 0, InpSweepBiasLookback, r);
   int L = InpSweepBiasSwingLen;
   if(n < 4 * L + 10)
      return 0;

   double lastSH = 0.0, lastSL = 0.0;
   int idxSH = -1, idxSL = -1, trend = 0;
   for(int i = n - 1 - 2 * L; i >= 1; i--)       // oldest -> newest; swing at j confirmed when bar j-L closes
   {
      int j = i + L;
      if(IsSMCSwingHigh(r, j, L)) { lastSH = r[j].high; idxSH = j; }
      if(IsSMCSwingLow(r, j, L))  { lastSL = r[j].low;  idxSL = j; }
      if(lastSH > 0.0 && r[i].close > lastSH)      trend = 1;
      else if(lastSL > 0.0 && r[i].close < lastSL) trend = -1;
   }
   if(idxSH > 0 && idxSL > 0)
   {
      int far = MathMax(idxSH, idxSL);
      double hi = -DBL_MAX, lo = DBL_MAX;
      for(int k = 0; k <= far && k < n; k++)
      {
         hi = MathMax(hi, r[k].high);
         lo = MathMin(lo, r[k].low);
      }
      rangeHigh = hi;
      rangeLow  = lo;
   }
   return trend;
}

void SweepUpdateBias()
{
   g_swBias = StructureBiasTF(InpSweepBiasTF, g_swRangeHigh, g_swRangeLow);
   double h = 0.0, l = 0.0;
   g_biasH4 = (InpBiasAlign >= CL_ALIGN_PLUS_H4)    ? StructureBiasTF(PERIOD_H4, h, l) : 0;
   g_biasD1 = (InpBiasAlign >= CL_ALIGN_PLUS_H4_D1) ? StructureBiasTF(PERIOD_D1, h, l) : 0;
}

// Bias TF must agree; H4 / D1 must not be against
bool SweepDirAllowed(const int dir)
{
   if(!InpSweepUseBias)
      return true;
   if(g_swBias != dir)
      return false;
   if(InpBiasAlign >= CL_ALIGN_PLUS_H4 && g_biasH4 == -dir)
      return false;
   if(InpBiasAlign >= CL_ALIGN_PLUS_H4_D1 && g_biasD1 == -dir)
      return false;
   return true;
}

bool SweepFindFVG(const double &lo[], const double &hi[], const double &cl[], const double &op[],
                  const int s, const double atr, double &zt, double &zb)
{
   for(int i = s - 2; i >= 1; i--)               // earliest gap after the sweep first
   {
      double gap = lo[i] - hi[i + 2];
      if(gap <= 0.0 || gap < InpSweepMinFVGATR * atr) continue;
      if(cl[i + 1] <= op[i + 1]) continue;       // middle candle must displace in the trade direction
      bool broken = false;
      for(int k = 1; k < i; k++)
         if(cl[k] < hi[i + 2]) { broken = true; break; }
      if(broken) continue;
      zt = lo[i];
      zb = hi[i + 2];
      return true;
   }
   return false;
}

bool SweepFindOB(const double &lo[], const double &hi[], const double &cl[], const double &op[],
                 const int s, const int mss, double &zt, double &zb)
{
   int ob = -1;
   for(int k = mss + 1; k <= s; k++)
      if(cl[k] < op[k]) { ob = k; break; }      // last opposite candle before the shift
   if(ob < 0) ob = s;
   for(int j = 1; j < ob; j++)
      if(cl[j] < lo[ob]) return false;          // already violated
   zt = hi[ob];
   zb = lo[ob];
   return zt > zb;
}

// Inverse FVG (mirrored: a gap AGAINST the trade that price then closed through)
bool SweepFindIFVG(const double &lo[], const double &hi[], const double &cl[], const int n,
                   const int s, const int mss, const double atr, double &zt, double &zb)
{
   int last = MathMin(s + InpSweepMSSLookback, n - 3);
   for(int i = mss; i <= last; i++)
   {
      double top = lo[i + 2], bot = hi[i];
      if(top - bot <= 0.0 || top - bot < InpSweepMinFVGATR * atr) continue;
      int inv = -1;
      for(int k = i - 1; k >= 1; k--)
         if(cl[k] > top) { inv = k; break; }
      if(inv < 0) continue;
      bool lost = false;
      for(int k = inv - 1; k >= 1; k--)
         if(cl[k] < bot) { lost = true; break; }
      if(lost) continue;
      zt = top;
      zb = bot;
      return true;
   }
   return false;
}

// Breaker (mirrored: last up-close candle before the sell-off into the sweep, then closed above by the shift)
bool SweepFindBreaker(const double &lo[], const double &hi[], const double &cl[], const double &op[],
                      const int n, const int s, const int mss, double &zt, double &zb)
{
   int last = MathMin(s + InpSweepMSSLookback, n - 1);
   for(int k = s + 1; k <= last; k++)
   {
      if(cl[k] <= op[k]) continue;
      bool broken = false;
      for(int m = s - 1; m >= 1; m--)
         if(cl[m] > hi[k]) { broken = true; break; }
      if(!broken) return false;
      for(int m = mss - 1; m >= 1; m--)
         if(cl[m] < lo[k]) return false;
      zt = hi[k];
      zb = lo[k];
      return zt > zb;
   }
   return false;
}

bool SweepFindSetup(const MqlRates &r[], const int n, const double atr, const int dir, SweepSetup &out)
{
   double lo[], hi[], cl[], op[];
   ArrayResize(lo, n); ArrayResize(hi, n); ArrayResize(cl, n); ArrayResize(op, n);
   for(int k = 0; k < n; k++)
   {
      if(dir == 1) { lo[k] = r[k].low;   hi[k] = r[k].high; cl[k] = r[k].close;  op[k] = r[k].open;  }
      else         { lo[k] = -r[k].high; hi[k] = -r[k].low; cl[k] = -r[k].close; op[k] = -r[k].open; }
   }

   // Key liquidity levels, mirrored so both directions read as "lows"
   double lv[5];
   if(dir == 1)
   {
      lv[0] = iLow(_Symbol, PERIOD_D1, 1);  lv[1] = iLow(_Symbol, PERIOD_W1, 1);
      lv[2] = g_asiaLow; lv[3] = g_londonLow; lv[4] = g_cbdrLow;
   }
   else
   {
      lv[0] = iHigh(_Symbol, PERIOD_D1, 1); lv[1] = iHigh(_Symbol, PERIOD_W1, 1);
      lv[2] = g_asiaHigh; lv[3] = g_londonHigh; lv[4] = g_cbdrHigh;
   }
   double keyM[5];
   int nk = 0;
   for(int q = 0; q < 5; q++)
      if(lv[q] > 0.0)
         keyM[nk++] = (dir == 1) ? lv[q] : -lv[q];
   double tol = InpKeyLiquidityTolATR * atr;

   for(int s = 2; s <= InpSweepMaxAge && s + InpSweepLiqLookback < n; s++)
   {
      if(SweepIsUsed(r[s].time)) continue;

      // 1) liquidity sweep: wick beyond the pool, then reclaim
      int pIdx = SwMinIdx(lo, s + 1, InpSweepLiqLookback, n);
      if(pIdx < 0) continue;
      double pool  = lo[pIdx];
      double depth = pool - lo[s];
      if(depth <= 0.0 || depth < InpSweepMinDepthATR * atr) continue;
      if(!(cl[s] > pool || cl[s - 1] > pool)) continue;
      bool lower = false;
      for(int k = 0; k < s; k++)
         if(lo[k] < lo[s]) { lower = true; break; }
      if(lower) continue;

      // 1b) key liquidity: a named level taken and reclaimed, or equal highs/lows at the pool
      if(InpRequireKeyLiquidity)
      {
         bool key = false;
         for(int q = 0; q < nk && !key; q++)
            if(lo[s] < keyM[q] && (cl[s] > keyM[q] || cl[s - 1] > keyM[q]))
               key = true;
         for(int k = s + 1; k <= s + InpSweepLiqLookback && k < n && !key; k++)
            if(k != pIdx && MathAbs(lo[k] - pool) <= tol)
               key = true;
         if(!key) continue;
      }

      // 1c) inducement: a minor internal swing between the pool and the sweep
      if(InpRequireInducement)
      {
         bool idm = false;
         for(int m = s + 1; m < pIdx && m + 1 < n && !idm; m++)
            if(lo[m] < lo[m - 1] && lo[m] < lo[m + 1] && lo[m] > pool)
               idm = true;
         if(!idm) continue;
      }

      // 2) market-structure shift: close beyond the internal high before the sweep
      int ihIdx = SwMaxIdx(hi, s + 1, InpSweepMSSLookback, n);
      if(ihIdx < 0) continue;
      double internalHigh = hi[ihIdx];
      int mss = -1;
      for(int m = s - 1; m >= 1; m--)
         if(cl[m] > internalHigh) { mss = m; break; }
      if(mss < 0) continue;

      // 2b) displacement: the shift leg needs a strong-bodied candle
      if(InpMinDisplacementATR > 0.0)
      {
         bool disp = false;
         for(int k = s - 1; k >= mss && !disp; k--)
         {
            double body  = cl[k] - op[k];
            double range = hi[k] - lo[k];
            if(body >= InpMinDisplacementATR * atr && range > 0.0 && body / range >= InpMinDisplacementBody)
               disp = true;
         }
         if(!disp) continue;
      }

      int legIdx = SwMaxIdx(hi, 1, s - 1, n);
      if(legIdx < 0) continue;
      double legHigh = hi[legIdx];
      double legLow  = lo[s];

      // 3) PD arrays
      double fT = 0, fB = 0, oT = 0, oB = 0, iT = 0, iB = 0, bT = 0, bB = 0, pT = 0, pB = 0;
      bool hasF = SweepFindFVG(lo, hi, cl, op, s, atr, fT, fB);
      bool hasO = SweepFindOB(lo, hi, cl, op, s, mss, oT, oB);
      bool hasI = SweepFindIFVG(lo, hi, cl, n, s, mss, atr, iT, iB);
      bool hasB = SweepFindBreaker(lo, hi, cl, op, n, s, mss, bT, bB);
      bool hasP = false;
      if(hasF && hasI)
      {
         pT = MathMin(fT, iT);
         pB = MathMax(fB, iB);
         hasP = (pT > pB);                     // balanced price range = FVG / IFVG overlap
      }

      double zt = 0.0, zb = 0.0;
      int src = -1;
      if(InpSweepZone == CL_ZONE_FVG)              { if(hasF) { zt = fT; zb = fB; src = 0; } }
      else if(InpSweepZone == CL_ZONE_OB)          { if(hasO) { zt = oT; zb = oB; src = 1; } }
      else if(InpSweepZone == CL_ZONE_FVG_THEN_OB)
      {
         if(hasF)      { zt = fT; zb = fB; src = 0; }
         else if(hasO) { zt = oT; zb = oB; src = 1; }
      }
      else if(InpSweepZone == CL_ZONE_IFVG)        { if(hasI) { zt = iT; zb = iB; src = 2; } }
      else if(InpSweepZone == CL_ZONE_BREAKER)     { if(hasB) { zt = bT; zb = bB; src = 3; } }
      else
      {
         if(hasP)      { zt = pT; zb = pB; src = 4; }
         else if(hasF) { zt = fT; zb = fB; src = 0; }
         else if(hasI) { zt = iT; zb = iB; src = 2; }
         else if(hasB) { zt = bT; zb = bB; src = 3; }
         else if(hasO) { zt = oT; zb = oB; src = 1; }
      }
      if(src < 0) continue;

      if(InpSweepUseOTE)
      {
         double rg = legHigh - legLow;
         if(rg <= 0.0) continue;
         double oTop = legHigh - rg * InpICTOTELower;
         double oBot = legHigh - rg * InpICTOTEUpper;
         if(zb > oTop || zt < oBot) continue;
         zt = MathMin(zt, oTop);
         zb = MathMax(zb, oBot);
      }
      if(zt <= zb) continue;

      double sl   = legLow - InpSweepSLBufferATR * atr;
      int    tIdx = SwMaxIdx(hi, 1, n - 1, n);
      double tLiq = (tIdx >= 0) ? MathMax(hi[tIdx], legHigh) : legHigh;

      out.valid = true;
      out.dir   = dir;
      if(dir == 1)
      {
         out.zoneTop = zt;   out.zoneBot = zb;      out.sl = sl;
         out.tpLiq   = tLiq; out.legExt  = legHigh; out.sweepPrice = legLow;
      }
      else
      {
         out.zoneTop = -zb;   out.zoneBot = -zt;      out.sl = -sl;
         out.tpLiq   = -tLiq; out.legExt  = -legHigh; out.sweepPrice = -legLow;
      }
      out.atr       = atr;
      out.sweepTime = r[s].time;
      out.created   = r[1].time;
      out.source    = src;

      // 4) confluence that needs real prices
      if(InpRequireHTFPDArray && !HTFArrayOverlap(dir, out.zoneTop, out.zoneBot))
      {
         out.valid = false;
         continue;
      }
      if(InpUseSMT && !SMTConfirm(dir, r[s + InpSweepLiqLookback].time, r[s + 1].time, r[s].time))
      {
         out.valid = false;
         continue;
      }
      return true;
   }
   return false;
}

// Planned TP for drawing, measured from the middle of the zone
double SweepPlannedTP(const double from)
{
   double risk = MathAbs(from - g_sw.sl);
   double tp = from + g_sw.dir * InpSweepRR * risk;
   if(InpSweepTPMode == CL_SWEEP_TP_LIQUIDITY && risk > 0.0 &&
      (g_sw.tpLiq - from) * g_sw.dir / risk >= InpMinRewardRisk)
      tp = g_sw.tpLiq;
   return tp;
}

void SweepDraw()
{
   if(!g_canDraw || !InpShowSweepSetups || !g_sw.valid)
      return;
   g_swObjBase = NextMarkerBase(g_sw.dir > 0 ? "SWB" : "SWS");
   string base = g_swObjBase;
   bool   buy  = (g_sw.dir > 0);
   string src  = SweepSrcName(g_sw.source);
   int sec = PeriodSeconds(InpSweepTF);
   if(sec <= 0) sec = 300;
   datetime t2  = g_sw.created + sec * InpSweepExpiryBars;
   double   mid = (g_sw.zoneTop + g_sw.zoneBot) * 0.5;
   double   ref = (g_swEntryPrice > 0.0) ? g_swEntryPrice : mid;
   double   tp  = SweepPlannedTP(ref);
   double   psl = g_sw.sl;
   double   spr = SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double   brk = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                          (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;
   double   xsl = 0.0, xtp = 0.0;
   if(BuildSweepExitsAt(g_sw.dir, ref, spr, brk, xsl, xtp))
   {
      psl = xsl;
      tp  = xtp;
   }
   double   rr  = (MathAbs(ref - psl) > 0.0) ? MathAbs(tp - ref) / MathAbs(ref - psl) : 0.0;

   UpsertRect(base + "_Z", g_sw.sweepTime, g_sw.zoneTop, t2, g_sw.zoneBot,
              FillColor(buy ? clrPaleGreen : clrMistyRose),
              StringFormat("%s entry zone (%s) %s - %s", (buy ? "BUY" : "SELL"), src,
                           DoubleToString(g_sw.zoneBot, _Digits), DoubleToString(g_sw.zoneTop, _Digits)));
   MarkText(base + "_ZT", t2, mid, StringFormat(" %s ENTRY ZONE (%s)", (buy ? "BUY" : "SELL"), src),
            TextColor(buy ? clrLimeGreen : clrTomato), ANCHOR_LEFT, "Waiting for price to retrace into this zone");
   MarkArrow(base + "_SW", g_sw.sweepTime, g_sw.sweepPrice, (buy ? 233 : 234), TextColor(clrOrange),
             (buy ? ANCHOR_TOP : ANCHOR_BOTTOM), "Liquidity sweep");
   MarkLine(base + "_SL", g_sw.sweepTime, psl, t2, psl, TextColor(clrTomato), STYLE_DASH, 1,
            "Planned SL " + DoubleToString(psl, _Digits));
   MarkText(base + "_SLT", t2, psl, StringFormat(" PLANNED SL (%.0f pts)", MathAbs(ref - psl) / _Point),
            TextColor(clrTomato), ANCHOR_LEFT, "Planned SL");
   MarkLine(base + "_TP", g_sw.created, tp, t2, tp, TextColor(clrLimeGreen), STYLE_DASH, 1,
            "Planned TP " + DoubleToString(tp, _Digits));
   MarkText(base + "_TPT", t2, tp, StringFormat(" PLANNED TP (%.1fR from planned entry)", rr),
            TextColor(clrLimeGreen), ANCHOR_LEFT, "Planned TP");
   if(g_swEntryPrice > 0.0)
   {
      MarkLine(base + "_EN", g_sw.created, g_swEntryPrice, t2, g_swEntryPrice,
               TextColor(buy ? clrDodgerBlue : clrOrange), STYLE_SOLID, 2, "Planned limit entry");
      MarkText(base + "_ENT", t2, g_swEntryPrice,
               StringFormat(" %s LIMIT ENTRY %s (%s)", (buy ? "BUY" : "SELL"),
                            DoubleToString(g_swEntryPrice, _Digits), EntryTypeName()),
               TextColor(buy ? clrDodgerBlue : clrOrange), ANCHOR_LEFT, "Planned limit entry");
   }
   ChartRedraw(0);
}

void SweepInvalidate(const string why, const bool traded)
{
   if(!g_sw.valid)
      return;
   g_sw.valid = false;
   SweepAddUsed(g_sw.sweepTime);
   if(traded)
      GlobalVariableSet(SweepLastKey(), (double)g_sw.sweepTime);
   g_swStatus = "SMC: setup " + why + " - scanning";
   if(InpVerboseJournal)
      Print("TickPulse | SMC setup ", why);

   if(g_canDraw && g_swObjBase != "")
   {
      if(!traded)
         ObjectSetInteger(0, g_swObjBase + "_Z", OBJPROP_COLOR, FillColor(clrGray));
      string txt = ObjectGetString(0, g_swObjBase + "_ZT", OBJPROP_TEXT);
      ObjectSetString(0, g_swObjBase + "_ZT", OBJPROP_TEXT, txt + " - " + why);
      ChartRedraw(0);
   }
   g_swObjBase = "";
}

void SweepValidateOnBar()
{
   if(!g_sw.valid)
      return;
   int age = iBarShift(_Symbol, InpSweepTF, g_sw.created, false);
   if(age > InpSweepExpiryBars)
   {
      SweepInvalidate("expired", false);
      return;
   }
   double c1 = iClose(_Symbol, InpSweepTF, 1);
   if(g_sw.dir > 0 && c1 < g_sw.zoneBot)
      SweepInvalidate("closed through the zone", false);
   else if(g_sw.dir < 0 && c1 > g_sw.zoneTop)
      SweepInvalidate("closed through the zone", false);
}

void SweepScan()
{
   int need = MathMax(InpSweepMaxAge + InpSweepLiqLookback + InpSweepMSSLookback + 5, InpSweepLiqLookback * 3 + 5);
   MqlRates r[];
   ArraySetAsSeries(r, true);
   int n = CopyRates(_Symbol, InpSweepTF, 0, need, r);
   if(n < need)
   {
      g_swStatus = "SMC: waiting for " + TfName(InpSweepTF) + " history";
      return;
   }
   double atr = SweepATR();
   if(atr <= 0.0)
      return;

   bool allowLong  = SweepDirAllowed(1);
   bool allowShort = SweepDirAllowed(-1);

   SweepSetup bull, bear, pick;
   ZeroMemory(bull); ZeroMemory(bear); ZeroMemory(pick);
   if(allowLong)  SweepFindSetup(r, n, atr,  1, bull);
   if(allowShort) SweepFindSetup(r, n, atr, -1, bear);

   if(bull.valid && bear.valid)
   {
      if(bull.sweepTime >= bear.sweepTime) pick = bull;
      else                                 pick = bear;
   }
   else if(bull.valid) pick = bull;
   else if(bear.valid) pick = bear;

   if(!pick.valid)
   {
      if(!g_sw.valid)
         g_swStatus = StringFormat("SMC: no sweep + shift on %s (bias %s)", TfName(InpSweepTF),
                                   (g_swBias > 0 ? "bullish" : (g_swBias < 0 ? "bearish" : "neutral")));
      return;
   }
   if(g_sw.valid && g_sw.sweepTime == pick.sweepTime && g_sw.dir == pick.dir)
      return;
   if(g_sw.valid)
      SweepInvalidate("replaced by a newer setup", false);

   g_sw = pick;
   g_swEntryPrice = SweepEntryLevel();
   g_swStatus = StringFormat("SMC: %s setup found - waiting for retrace into the %s",
                             (g_sw.dir > 0 ? "BUY" : "SELL"), SweepSrcName(g_sw.source));
   JournalEvent("SMC_SETUP", (g_sw.dir > 0 ? "BUY" : "SELL"), 0.0, g_sw.sl, 0.0, 0.0, 0.0,
                StringFormat("zone=%s-%s; source=%s; sweep=%s @ %s",
                             DoubleToString(g_sw.zoneBot, _Digits), DoubleToString(g_sw.zoneTop, _Digits),
                             SweepSrcName(g_sw.source), TimeToString(g_sw.sweepTime),
                             DoubleToString(g_sw.sweepPrice, _Digits)));
   SweepDraw();
}

void UpdateSweepEngine(const MqlTick &tick)
{
   if(InpEntryMode != CL_ENTRY_SMC_SWEEP)
      return;

   if(g_sw.valid)
   {
      if(g_sw.dir > 0 && tick.bid <= g_sw.sl)
         SweepInvalidate("stop level hit before entry", false);
      else if(g_sw.dir < 0 && tick.ask >= g_sw.sl)
         SweepInvalidate("stop level hit before entry", false);
   }

   datetime bar = iTime(_Symbol, InpSweepTF, 0);
   if(bar <= 0 || bar == g_swLastBar)
      return;
   g_swLastBar = bar;
   SweepUpdateBias();
   SweepValidateOnBar();
   SweepScan();
}

// Returns the TRADE side when price is inside the setup zone and every confirmation passes
int GetSweepSignal(const MqlTick &tick)
{
   if(!g_sw.valid)
      return 0;
   if(InpSweepEntryType != CL_SWE_MARKET_CONFIRM)
      return 0;                                   // limit entries are handled by ManageSweepPending

   int    dir = g_sw.dir;
   double px  = (dir > 0) ? tick.ask : tick.bid;
   string src = SweepSrcName(g_sw.source);

   if(px > g_sw.zoneTop || px < g_sw.zoneBot)
   {
      g_swStatus = StringFormat("SMC: %s setup - waiting for retrace into the %s (%s-%s)",
                                (dir > 0 ? "BUY" : "SELL"), src,
                                DoubleToString(g_sw.zoneBot, _Digits), DoubleToString(g_sw.zoneTop, _Digits));
      return 0;
   }
   if(InpSweepUsePremiumDiscount && g_swRangeHigh > g_swRangeLow)
   {
      double eq = (g_swRangeHigh + g_swRangeLow) * 0.5;
      if(dir > 0 && px > eq) { g_swStatus = "SMC: in zone, but BUY blocked - price is in HTF premium";   return 0; }
      if(dir < 0 && px < eq) { g_swStatus = "SMC: in zone, but SELL blocked - price is in HTF discount"; return 0; }
   }
   if(InpUseMidnightOpenPO3 && g_midnightOpen > 0.0 &&
      ((dir > 0 && px > g_midnightOpen) || (dir < 0 && px < g_midnightOpen)))
   {
      g_swStatus = "SMC: in zone, but Power of 3 says wait (wrong side of the NY midnight open)";
      return 0;
   }
   if(InpSweepRequireKillzone && !EntryWindowOK())
   {
      g_swStatus = "SMC: in zone, waiting for the entry window (killzone / Silver Bullet)";
      return 0;
   }
   if(InpSweepUseTickPulse)
   {
      int p = TickPulse(TickMsc(tick));
      if(p != dir)
      {
         g_swStatus = "SMC: in zone - waiting for tick-pulse confirmation";
         return 0;
      }
   }
   g_swStatus = "SMC: in zone and confirmed - entry signal";
   return dir;
}

bool BuildSweepExits(const int side, const MqlTick &tick, const double spreadPrice, const double minBroker,
                     double &sl, double &tp)
{
   return BuildSweepExitsAt(side, (side > 0) ? tick.ask : tick.bid, spreadPrice, minBroker, sl, tp);
}

bool BuildSweepExitsAt(const int side, const double entry, const double spreadPrice, const double minBroker,
                       double &sl, double &tp)
{
   if(!g_sw.valid || g_sw.dir != side)
      return false;

   double point    = _Point;
   int    digits   = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0.0) tickSize = point;

   double minDist = MathMax(spreadPrice + minBroker + 3.0 * point, (double)InpMinStopPoints * point);
   sl = g_sw.sl;
   if(side > 0 && entry - sl < minDist) sl = entry - minDist;
   if(side < 0 && sl - entry < minDist) sl = entry + minDist;
   sl = (side > 0) ? RoundDownToTick(sl, tickSize) : RoundUpToTick(sl, tickSize);

   double risk = MathAbs(entry - sl);
   if(risk <= 0.0)
      return false;
   if(InpSweepMaxSLATR > 0.0 && g_sw.atr > 0.0 && risk > g_sw.atr * InpSweepMaxSLATR)
      return false;

   tp = entry + side * InpSweepRR * risk;
   double liq = 0.0;
   if(InpTPAtNextLiquidity && NextLiquidityTarget(side, entry, risk, liq))
      tp = liq;
   else if(InpSweepTPMode == CL_SWEEP_TP_LIQUIDITY && (g_sw.tpLiq - entry) * side / risk >= InpMinRewardRisk)
      tp = g_sw.tpLiq;
   tp = (side > 0) ? RoundUpToTick(tp, tickSize) : RoundDownToTick(tp, tickSize);

   sl = NormalizeDouble(sl, digits);
   tp = NormalizeDouble(tp, digits);
   if((tp - entry) * side <= 0.0)
      return false;
   return (MathAbs(tp - entry) / risk >= InpMinRewardRisk - 1e-9);
}

//+------------------------------------------------------------------+
//| Live position overlay: entry, SL, TP, P/L and R for each own     |
//| open position (rebuilt every second and on every trade event)    |
//+------------------------------------------------------------------+
void DrawPositionOverlay()
{
   string pre = CLSIG_PREFIX + "POS_";
   ObjectsDeleteAll(0, pre);
   if(!g_canDraw || !InpShowPositionOverlay)
      return;

   int sec = PeriodSeconds(PERIOD_CURRENT);
   if(sec <= 0) sec = 60;
   datetime t0 = iTime(_Symbol, PERIOD_CURRENT, 0);
   if(t0 <= 0)
      return;
   datetime t2 = t0 + sec * 6;
   string ccy = AccountInfoString(ACCOUNT_CURRENCY);

   int k = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         (ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
         continue;

      bool     buy    = ((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      double   open   = PositionGetDouble(POSITION_PRICE_OPEN);
      double   sl     = PositionGetDouble(POSITION_SL);
      double   tp     = PositionGetDouble(POSITION_TP);
      double   vol    = PositionGetDouble(POSITION_VOLUME);
      double   pnl    = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
      double   cur    = PositionGetDouble(POSITION_PRICE_CURRENT);
      datetime opened = (datetime)PositionGetInteger(POSITION_TIME);
      ulong    id     = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
      string   rKey   = InitialRiskKey(id);
      double   risk   = GlobalVariableCheck(rKey) ? GlobalVariableGet(rKey) : 0.0;
      double   rNow   = (risk > 0.0) ? ((buy ? cur - open : open - cur) / risk) : 0.0;

      string base = pre + IntegerToString(k++);
      color  ce   = TextColor(buy ? clrDodgerBlue : clrOrange);
      string tip  = StringFormat("#%I64u %s %.2f lots", ticket, (buy ? "BUY" : "SELL"), vol);

      MarkLine(base + "_E", opened, open, t2, open, ce, STYLE_SOLID, 2, tip);
      MarkText(base + "_ET", t2, open,
               StringFormat(" %s %.2f @ %s | P/L %+.2f %s | %+.2fR", (buy ? "BUY" : "SELL"), vol,
                            DoubleToString(open, _Digits), pnl, ccy, rNow), ce, ANCHOR_LEFT, tip);
      if(sl > 0.0)
      {
         MarkLine(base + "_S", opened, sl, t2, sl, TextColor(clrTomato), STYLE_DASH, 1, tip + " SL");
         MarkText(base + "_ST", t2, sl, StringFormat(" SL %s (%.0f pts)", DoubleToString(sl, _Digits),
                                                     MathAbs(open - sl) / _Point),
                  TextColor(clrTomato), ANCHOR_LEFT, tip + " SL");
      }
      if(tp > 0.0)
      {
         MarkLine(base + "_T", opened, tp, t2, tp, TextColor(clrLimeGreen), STYLE_DASH, 1, tip + " TP");
         MarkText(base + "_TT", t2, tp, StringFormat(" TP %s (%.0f pts)", DoubleToString(tp, _Digits),
                                                     MathAbs(tp - open) / _Point),
                  TextColor(clrLimeGreen), ANCHOR_LEFT, tip + " TP");
      }
   }
   // Working limit orders
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ot = OrderGetTicket(i);
      if(ot == 0 || OrderGetString(ORDER_SYMBOL) != _Symbol || (ulong)OrderGetInteger(ORDER_MAGIC) != InpMagicNumber)
         continue;
      ENUM_ORDER_TYPE typ = (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
      bool     buy   = (typ == ORDER_TYPE_BUY_LIMIT || typ == ORDER_TYPE_BUY_STOP || typ == ORDER_TYPE_BUY_STOP_LIMIT);
      double   oprc  = OrderGetDouble(ORDER_PRICE_OPEN);
      double   osl   = OrderGetDouble(ORDER_SL);
      double   otp   = OrderGetDouble(ORDER_TP);
      double   ovol  = OrderGetDouble(ORDER_VOLUME_CURRENT);
      datetime setup = (datetime)OrderGetInteger(ORDER_TIME_SETUP);
      string   base  = pre + "O" + IntegerToString(k++);
      color    ce    = TextColor(buy ? clrDodgerBlue : clrOrange);
      string   tip   = StringFormat("Working order #%I64u", ot);
      double   rr    = (osl > 0.0 && otp > 0.0 && MathAbs(oprc - osl) > 0.0) ? MathAbs(otp - oprc) / MathAbs(oprc - osl) : 0.0;

      MarkLine(base + "_E", setup, oprc, t2, oprc, ce, STYLE_DASHDOT, 1, tip);
      MarkText(base + "_ET", t2, oprc, StringFormat(" %s LIMIT %.2f @ %s (working, %.1fR)", (buy ? "BUY" : "SELL"),
                                                     ovol, DoubleToString(oprc, _Digits), rr), ce, ANCHOR_LEFT, tip);
      if(osl > 0.0)
      {
         MarkLine(base + "_S", setup, osl, t2, osl, TextColor(clrTomato), STYLE_DOT, 1, tip + " SL");
         MarkText(base + "_ST", t2, osl, StringFormat(" SL %s (%.0f pts)", DoubleToString(osl, _Digits),
                                                      MathAbs(oprc - osl) / _Point), TextColor(clrTomato), ANCHOR_LEFT, tip);
      }
      if(otp > 0.0)
      {
         MarkLine(base + "_T", setup, otp, t2, otp, TextColor(clrLimeGreen), STYLE_DOT, 1, tip + " TP");
         MarkText(base + "_TT", t2, otp, StringFormat(" TP %s (%.0f pts)", DoubleToString(otp, _Digits),
                                                      MathAbs(otp - oprc) / _Point), TextColor(clrLimeGreen), ANCHOR_LEFT, tip);
      }
   }
   ChartRedraw(0);
}

//+------------------------------------------------------------------+
//| Custom optimisation criterion: profit factor x recovery factor   |
//| x sqrt(trades); 0 when fewer than 20 trades or no net profit.    |
//+------------------------------------------------------------------+
double OnTester()
{
   double trades = TesterStatistics(STAT_TRADES);
   double profit = TesterStatistics(STAT_PROFIT);
   if(trades < 20.0 || profit <= 0.0)
      return 0.0;
   return TesterStatistics(STAT_PROFIT_FACTOR) * TesterStatistics(STAT_RECOVERY_FACTOR) * MathSqrt(trades);
}
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| v0.90 - names and small helpers                                  |
//+------------------------------------------------------------------+
string SweepSrcName(const int src)
{
   switch(src)
   {
      case 0: return "FVG";
      case 1: return "OB";
      case 2: return "IFVG";
      case 3: return "BREAKER";
      case 4: return "BPR";
   }
   return "ZONE";
}

string EntryTypeName()
{
   if(InpSweepEntryType == CL_SWE_LIMIT_PROXIMAL) return "proximal edge";
   if(InpSweepEntryType == CL_SWE_LIMIT_CE)       return "CE 50%";
   if(InpSweepEntryType == CL_SWE_LIMIT_OTE)      return "OTE 70.5%";
   return "market on confirmation";
}

string BiasStr(const int b)
{
   return (b > 0) ? "BULL" : ((b < 0) ? "BEAR" : "-");
}

string PeakKey()
{
   return StringFormat("CLTP_PK_%I64d_%I64u", (long)AccountInfoInteger(ACCOUNT_LOGIN), InpMagicNumber);
}

string Partial2Key(const ulong identifier)
{
   return StringFormat("CLTP_Q_%I64d_%I64u", (long)AccountInfoInteger(ACCOUNT_LOGIN), identifier);
}

//+------------------------------------------------------------------+
//| NY clock, sessions and time models                               |
//+------------------------------------------------------------------+
datetime ServerToNY(const datetime serverTime)
{
   datetime utc = ServerToUTC(serverTime);
   return utc - (IsUSDST(utc) ? 4 : 5) * 3600;
}

datetime NYToServer(const datetime nyTime)
{
   datetime utc = nyTime + 5 * 3600;
   if(IsUSDST(utc))
      utc = nyTime + 4 * 3600;
   return UTCToServer(utc);
}

bool RangeHL(const datetime fromSrv, const datetime toSrv, double &h, double &l)
{
   if(toSrv <= fromSrv)
      return false;
   MqlRates r[];
   int n = CopyRates(_Symbol, PERIOD_M5, fromSrv, toSrv - 1, r);
   if(n < 1)
      return false;
   h = -DBL_MAX;
   l = DBL_MAX;
   for(int i = 0; i < n; i++)
   {
      h = MathMax(h, r[i].high);
      l = MathMin(l, r[i].low);
   }
   return h > l;
}

datetime NYMidnightToday()
{
   MqlDateTime d;
   TimeToStruct(ServerToNY(TimeTradeServer()), d);
   d.hour = 0; d.min = 0; d.sec = 0;
   return StructToTime(d);
}

// Asian range (NY 20:00-00:00), London (02:00-05:00), CBDR (prev. 14:00-20:00), NY midnight open
void ComputeSessionLevels()
{
   datetime nyNow = ServerToNY(TimeTradeServer());
   datetime nyMid = NYMidnightToday();
   double h = 0.0, l = 0.0;

   g_asiaHigh = 0.0; g_asiaLow = 0.0; g_londonHigh = 0.0; g_londonLow = 0.0; g_cbdrHigh = 0.0; g_cbdrLow = 0.0;
   if(RangeHL(NYToServer(nyMid - 4 * 3600), NYToServer(nyMid), h, l))
   { g_asiaHigh = h; g_asiaLow = l; }
   if(nyNow >= nyMid + 2 * 3600)
   {
      datetime londonEnd = (nyNow < nyMid + 5 * 3600) ? nyNow : nyMid + 5 * 3600;
      if(RangeHL(NYToServer(nyMid + 2 * 3600), NYToServer(londonEnd), h, l))
      { g_londonHigh = h; g_londonLow = l; }
   }
   if(RangeHL(NYToServer(nyMid - 10 * 3600), NYToServer(nyMid - 4 * 3600), h, l))
   { g_cbdrHigh = h; g_cbdrLow = l; }

   int sh = iBarShift(_Symbol, PERIOD_M5, NYToServer(nyMid), false);
   g_midnightOpen = (sh >= 0) ? iOpen(_Symbol, PERIOD_M5, sh) : 0.0;

   DrawSessionLevels(nyMid);
}

bool InSilverBullet()
{
   MqlDateTime c;
   TimeToStruct(ServerToNY(TimeTradeServer()), c);
   return (InpSB1StartHour >= 0 && c.hour == InpSB1StartHour) ||
          (InpSB2StartHour >= 0 && c.hour == InpSB2StartHour) ||
          (InpSB3StartHour >= 0 && c.hour == InpSB3StartHour);
}

bool EntryWindowOK()
{
   if(InpTimeModel == CL_TIME_KILLZONES)     return IsInAnyKillzone();
   if(InpTimeModel == CL_TIME_SILVER_BULLET) return InSilverBullet();
   return IsInAnyKillzone() || InSilverBullet();
}

void DrawSessionLevels(const datetime nyMid)
{
   string pre = CLSIG_PREFIX + "SESS_";
   ObjectsDeleteAll(0, pre);
   if(!g_canDraw || !InpShowSessionLevels)
      return;

   datetime dayEnd = NYToServer(nyMid + 24 * 3600);
   if(g_asiaHigh > g_asiaLow)
   {
      DrawSMCRectangle(pre + "ASIA", NYToServer(nyMid - 4 * 3600), g_asiaHigh, NYToServer(nyMid), g_asiaLow, clrLavender, STYLE_DOT);
      DrawSMCText(pre + "ASIA_T", NYToServer(nyMid - 4 * 3600), g_asiaHigh, "ASIAN RANGE", clrLavender, 8, ANCHOR_LEFT_LOWER);
      DrawSMCSegment(pre + "ASIA_H", NYToServer(nyMid), g_asiaHigh, dayEnd, g_asiaHigh, clrMediumPurple, STYLE_DOT, 1, false);
      DrawSMCSegment(pre + "ASIA_L", NYToServer(nyMid), g_asiaLow, dayEnd, g_asiaLow, clrMediumPurple, STYLE_DOT, 1, false);
      DrawSMCText(pre + "ASIA_HT", dayEnd, g_asiaHigh, "ASIA H (Judas target)", clrMediumPurple, 7, ANCHOR_LEFT);
      DrawSMCText(pre + "ASIA_LT", dayEnd, g_asiaLow, "ASIA L (Judas target)", clrMediumPurple, 7, ANCHOR_LEFT);
   }
   if(g_londonHigh > g_londonLow)
   {
      DrawSMCRectangle(pre + "LDN", NYToServer(nyMid + 2 * 3600), g_londonHigh, NYToServer(nyMid + 5 * 3600), g_londonLow, clrLightCyan, STYLE_DOT);
      DrawSMCText(pre + "LDN_T", NYToServer(nyMid + 2 * 3600), g_londonHigh, "LONDON RANGE", clrLightCyan, 8, ANCHOR_LEFT_LOWER);
   }
   if(g_cbdrHigh > g_cbdrLow)
   {
      datetime c1 = NYToServer(nyMid - 10 * 3600), c2 = NYToServer(nyMid - 4 * 3600);
      double   sd = g_cbdrHigh - g_cbdrLow;
      DrawSMCRectangle(pre + "CBDR", c1, g_cbdrHigh, c2, g_cbdrLow, clrLemonChiffon, STYLE_DOT);
      DrawSMCText(pre + "CBDR_T", c1, g_cbdrHigh, "CBDR", clrLemonChiffon, 8, ANCHOR_LEFT_LOWER);
      for(int k = 1; k <= 3; k++)
      {
         DrawSMCSegment(pre + "CBDR_U" + IntegerToString(k), c2, g_cbdrHigh + k * sd, dayEnd, g_cbdrHigh + k * sd, clrGray, STYLE_DOT, 1, false);
         DrawSMCSegment(pre + "CBDR_D" + IntegerToString(k), c2, g_cbdrLow - k * sd, dayEnd, g_cbdrLow - k * sd, clrGray, STYLE_DOT, 1, false);
         DrawSMCText(pre + "CBDR_UT" + IntegerToString(k), dayEnd, g_cbdrHigh + k * sd, StringFormat("CBDR +%dSD", k), clrGray, 7, ANCHOR_LEFT);
         DrawSMCText(pre + "CBDR_DT" + IntegerToString(k), dayEnd, g_cbdrLow - k * sd, StringFormat("CBDR -%dSD", k), clrGray, 7, ANCHOR_LEFT);
      }
   }

   double dayHi = iHigh(_Symbol, PERIOD_D1, 0), dayLo = iLow(_Symbol, PERIOD_D1, 0);
   if(dayHi > dayLo && PeriodSeconds(PERIOD_CURRENT) <= 900)
   {
      int sbs[3];
      sbs[0] = InpSB1StartHour; sbs[1] = InpSB2StartHour; sbs[2] = InpSB3StartHour;
      double pad = (dayHi - dayLo) * 0.05;
      for(int k = 0; k < 3; k++)
      {
         if(sbs[k] < 0) continue;
         datetime a = NYToServer(nyMid + sbs[k] * 3600), b = NYToServer(nyMid + (sbs[k] + 1) * 3600);
         DrawSMCRectangle(pre + "SB" + IntegerToString(k), a, dayHi + pad, b, dayLo - pad, clrLemonChiffon, STYLE_DOT);
         DrawSMCText(pre + "SB_T" + IntegerToString(k), a, dayHi + pad, "SILVER BULLET", clrGoldenrod, 8, ANCHOR_LEFT_LOWER);
      }
   }
}

//+------------------------------------------------------------------+
//| HTF PD-array confluence and SMT divergence                       |
//+------------------------------------------------------------------+
bool HTFZoneBroken(const MqlRates &h[], const int idx, const int dir, const double zb, const double zt)
{
   for(int k = idx - 1; k >= 1; k--)
   {
      if(dir > 0 && h[k].close < zb) return true;
      if(dir < 0 && h[k].close > zt) return true;
   }
   return false;
}

bool HTFArrayOverlap(const int dir, const double top, const double bot)
{
   MqlRates h[];
   ArraySetAsSeries(h, true);
   int n = CopyRates(_Symbol, InpHTFPDArrayTF, 0, 150, h);
   if(n < 20)
      return false;
   for(int i = 1; i < n - 2; i++)
   {
      double gT = 0.0, gB = 0.0;
      if(dir > 0 && h[i].low > h[i + 2].high)  { gT = h[i].low;     gB = h[i + 2].high; }
      if(dir < 0 && h[i].high < h[i + 2].low)  { gT = h[i + 2].low; gB = h[i].high; }
      if(gT > gB && gT >= bot && gB <= top && !HTFZoneBroken(h, i, dir, gB, gT))
         return true;

      double body = MathAbs(h[i].close - h[i].open);
      double rng  = h[i].high - h[i].low;
      bool   disp = rng > 0.0 && body / rng >= 0.6 &&
                    ((dir > 0 && h[i].close > h[i].open) || (dir < 0 && h[i].close < h[i].open));
      if(disp)
      {
         int  j = i + 1;
         bool opposite = (dir > 0) ? (h[j].close < h[j].open) : (h[j].close > h[j].open);
         if(opposite && h[j].high >= bot && h[j].low <= top && !HTFZoneBroken(h, j, dir, h[j].low, h[j].high))
            return true;
      }
   }
   return false;
}

// Bullish SMT: gold swept its lows but the correlated symbol did not (inverse: did not make a higher high)
bool SMTConfirm(const int dir, const datetime poolStart, const datetime poolEnd, const datetime sweepTime)
{
   MqlRates p[], w[];
   int sec = PeriodSeconds(InpSweepTF);
   if(CopyRates(InpSMTSymbol, InpSweepTF, poolStart, poolEnd, p) < 3 ||
      CopyRates(InpSMTSymbol, InpSweepTF, sweepTime, sweepTime + sec, w) < 1)
   {
      g_smtText = InpSMTSymbol + " data unavailable";
      return false;
   }
   double pH = -DBL_MAX, pL = DBL_MAX, wH = -DBL_MAX, wL = DBL_MAX;
   for(int i = 0; i < ArraySize(p); i++) { pH = MathMax(pH, p[i].high); pL = MathMin(pL, p[i].low); }
   for(int i = 0; i < ArraySize(w); i++) { wH = MathMax(wH, w[i].high); wL = MathMin(wL, w[i].low); }

   bool lookLow = ((dir > 0) != InpSMTInverse);
   bool diverge = lookLow ? (wL > pL) : (wH < pH);
   g_smtText = InpSMTSymbol + (diverge ? " SMT confirmed" : " no SMT (it swept too)");
   return diverge;
}

//+------------------------------------------------------------------+
//| Next-liquidity take profit                                       |
//+------------------------------------------------------------------+
bool NextLiquidityTarget(const int side, const double entry, const double risk, double &level)
{
   double c[16];
   int nc = 0;
   if(side > 0)
   {
      c[nc++] = iHigh(_Symbol, PERIOD_D1, 1); c[nc++] = iHigh(_Symbol, PERIOD_W1, 1);
      c[nc++] = g_asiaHigh; c[nc++] = g_londonHigh; c[nc++] = g_cbdrHigh; c[nc++] = g_sw.tpLiq;
      c[nc++] = iHigh(_Symbol, PERIOD_D1, 0);
   }
   else
   {
      c[nc++] = iLow(_Symbol, PERIOD_D1, 1); c[nc++] = iLow(_Symbol, PERIOD_W1, 1);
      c[nc++] = g_asiaLow; c[nc++] = g_londonLow; c[nc++] = g_cbdrLow; c[nc++] = g_sw.tpLiq;
      c[nc++] = iLow(_Symbol, PERIOD_D1, 0);
   }
   // recent setup-TF swings
   MqlRates r[];
   ArraySetAsSeries(r, true);
   int n = CopyRates(_Symbol, InpSweepTF, 0, 200, r);
   for(int j = 3; j < n - 2 && nc < 16; j++)
   {
      if(side > 0 && IsSMCSwingHigh(r, j, 2)) c[nc++] = r[j].high;
      if(side < 0 && IsSMCSwingLow(r, j, 2))  c[nc++] = r[j].low;
   }

   double best = 0.0, bestDist = DBL_MAX;
   for(int i = 0; i < nc; i++)
   {
      if(c[i] <= 0.0) continue;
      double dist = (c[i] - entry) * side;
      if(dist <= 0.0 || dist / risk < InpMinRewardRisk) continue;
      if(dist < bestDist) { bestDist = dist; best = c[i]; }
   }
   if(best <= 0.0)
      return false;
   level = best - side * 2.0 * _Point;            // just in front of the liquidity
   return true;
}

//+------------------------------------------------------------------+
//| Adaptive risk                                                    |
//+------------------------------------------------------------------+
void UpdateEquityPeak()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq > g_equityPeak)
   {
      g_equityPeak = eq;
      GlobalVariableSet(PeakKey(), eq);
   }
}

double RiskFactor()
{
   if(!InpAdaptiveRisk)
      return 1.0;
   double f = 1.0;
   RefreshLossStreak();
   if(InpRiskCutAfterLosses > 0 && g_lossStreak >= InpRiskCutAfterLosses)
      f *= InpRiskCutFactor;
   UpdateEquityPeak();
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(InpRiskCutDDPercent > 0.0 && g_equityPeak > 0.0 && eq < g_equityPeak * (1.0 - InpRiskCutDDPercent / 100.0))
      f *= InpRiskCutFactor;
   return f;
}

//+------------------------------------------------------------------+
//| Structure trailing level (cached per setup-TF bar)               |
//+------------------------------------------------------------------+
double SetupSwingLevel(const int dir)
{
   static datetime cBar = 0;
   static double   cLow = 0.0, cHigh = 0.0;
   datetime b = iTime(_Symbol, ManagementTF(), 0);
   if(b != cBar)
   {
      cBar = b; cLow = 0.0; cHigh = 0.0;
      MqlRates r[];
      ArraySetAsSeries(r, true);
      int L = InpStructureTrailSwing;
      int n = CopyRates(_Symbol, ManagementTF(), 0, 150, r);
      for(int j = L + 1; j < n - L && (cLow == 0.0 || cHigh == 0.0); j++)
      {
         if(cLow == 0.0 && IsSMCSwingLow(r, j, L))   cLow = r[j].low;
         if(cHigh == 0.0 && IsSMCSwingHigh(r, j, L)) cHigh = r[j].high;
      }
   }
   return (dir > 0) ? cLow : cHigh;
}

//+------------------------------------------------------------------+
//| Second scale-out (same mechanics as the first)                   |
//+------------------------------------------------------------------+
bool TryPartialCloseEx(const ulong ticket, const ulong identifier, const ENUM_POSITION_TYPE posType,
                       const double volume, const double profitR, const string key, const double pct)
{
   GlobalVariableSet(key, 1.0);
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minV = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   if(step <= 0.0 || minV <= 0.0)
      return false;
   double cv = MathFloor((volume * pct / 100.0 + 1e-10) / step) * step;
   cv = NormalizeDouble(cv, VolumeDigits(step));
   if(cv < minV - 1e-9 || volume - cv < minV - 1e-9)
      return false;

   bool hedging = ((ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE) == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING);
   bool sent = false;
   if(hedging)
      sent = trade.PositionClosePartial(ticket, cv, InpDeviationPoints);
   else if(posType == POSITION_TYPE_BUY)
      sent = trade.Sell(cv, _Symbol, 0.0, 0.0, 0.0, "CL TickPulse PARTIAL 2");
   else
      sent = trade.Buy(cv, _Symbol, 0.0, 0.0, 0.0, "CL TickPulse PARTIAL 2");
   uint code = trade.ResultRetcode();
   bool ok = sent && (code == TRADE_RETCODE_DONE || code == TRADE_RETCODE_DONE_PARTIAL || code == TRADE_RETCODE_PLACED);
   JournalEvent(ok ? "PARTIAL2_SENT" : "PARTIAL2_FAILED", (posType == POSITION_TYPE_BUY ? "BUY" : "SELL"),
                0.0, 0.0, 0.0, cv, 0.0, StringFormat("position=%I64u; at=%.2fR; retcode=%u", identifier, profitR, code));
   return ok;
}

//+------------------------------------------------------------------+
//| Proper entries: limit orders at the planned level                |
//+------------------------------------------------------------------+
double SweepEntryLevel()
{
   if(!g_sw.valid || InpSweepEntryType == CL_SWE_MARKET_CONFIRM)
      return 0.0;
   double top = g_sw.zoneTop, bot = g_sw.zoneBot;
   if(InpSweepEntryType == CL_SWE_LIMIT_PROXIMAL)
      return (g_sw.dir > 0) ? top : bot;
   if(InpSweepEntryType == CL_SWE_LIMIT_OTE)
   {
      double leg = MathAbs(g_sw.legExt - g_sw.sweepPrice);
      double ote = g_sw.legExt - g_sw.dir * 0.705 * leg;
      return MathMax(bot, MathMin(top, ote));
   }
   return (top + bot) * 0.5;
}

// Premium/discount, Power of 3 and the entry window
bool SweepContextOK(const int dir, const double price, string &why)
{
   if(InpSweepUsePremiumDiscount && g_swRangeHigh > g_swRangeLow)
   {
      double eq = (g_swRangeHigh + g_swRangeLow) * 0.5;
      if(dir > 0 && price > eq) { why = "entry would be in HTF premium";  return false; }
      if(dir < 0 && price < eq) { why = "entry would be in HTF discount"; return false; }
   }
   if(InpUseMidnightOpenPO3 && g_midnightOpen > 0.0 &&
      ((dir > 0 && price > g_midnightOpen) || (dir < 0 && price < g_midnightOpen)))
   {
      why = "Power of 3: wrong side of the NY midnight open";
      return false;
   }
   if(InpSweepRequireKillzone && !EntryWindowOK())
   {
      why = "outside the entry window (killzone / Silver Bullet)";
      return false;
   }
   return true;
}

bool PendingFiltersOK(const MqlTick &tick, const int dir, string &why)
{
   if(!InpEnableDemoOrders) { why = "signals-only mode (InpEnableDemoOrders = false)"; return false; }
   if((ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE) != ACCOUNT_TRADE_MODE_DEMO)
   { why = "demo account required"; return false; }
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED))
   { why = "Algo Trading is disabled"; return false; }
   if(g_spreadPoints > InpMaxSpreadPoints) { why = "spread too high"; return false; }
   if(!PassesEntryFilters(dir, tick, why)) return false;

   double openRisk = 0.0, openPnl = 0.0;
   int own = 0;
   bool foreign = false;
   GetOpenExposure(openRisk, openPnl, own, foreign);
   if(InpBlockForeignSymbolTrade && foreign) { why = "another position exists on this symbol"; return false; }
   if(own >= InpMaxOpenPositions) { why = "max open positions"; return false; }
   if(CountTodayEntriesCached() >= InpMaxTradesPerDay) { why = "daily entry cap"; return false; }

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(g_dayStartEquity > 0.0 && g_dayStartEquity - equity >= g_dayStartEquity * InpMaxDailyDrawdownPercent / 100.0)
   { why = "daily drawdown limit"; return false; }
   if(InpDailyProfitTargetPercent > 0.0 && g_dayStartEquity > 0.0 &&
      equity - g_dayStartEquity >= g_dayStartEquity * InpDailyProfitTargetPercent / 100.0)
   { why = "daily profit target reached"; return false; }
   return true;
}

double RiskVolume(const int side, const double price, const double sl, string &why)
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   ENUM_ORDER_TYPE ot = (side > 0) ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   double one = 0.0;
   if(!OrderCalcProfit(ot, _Symbol, 1.0, price, sl, one) || one >= 0.0) { why = "cannot value the stop"; return 0.0; }

   double budget = equity * InpRiskPercentPerTrade / 100.0 * RiskFactor() * (1.0 - InpRiskReservePercent / 100.0);
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double mn   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double mx   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   if(step <= 0.0 || mn <= 0.0 || mx <= 0.0) { why = "invalid broker volume settings"; return 0.0; }

   double v = MathMin(budget / MathAbs(one), mx);
   v = MathFloor((v + 1e-10) / step) * step;
   v = NormalizeDouble(v, VolumeDigits(step));
   if(v < mn - 1e-9) { why = "risk budget is below the minimum lot"; return 0.0; }

   double openRisk = 0.0, openPnl = 0.0;
   int own = 0;
   bool foreign = false;
   GetOpenExposure(openRisk, openPnl, own, foreign);
   if(openRisk + MathAbs(one) * v > equity * InpMaxCombinedRiskPercent / 100.0) { why = "combined risk limit"; return 0.0; }

   double margin = 0.0;
   if(!OrderCalcMargin(ot, _Symbol, v, price, margin) ||
      AccountInfoDouble(ACCOUNT_MARGIN_FREE) < margin * InpFreeMarginBuffer)
   { why = "not enough free margin"; return 0.0; }
   return v;
}

void DeleteSweepPending(const string why)
{
   if(g_swPendingTicket > 0 && OrderSelect(g_swPendingTicket))
   {
      if(trade.OrderDelete(g_swPendingTicket))
         JournalEvent("LIMIT_CANCELLED", (g_sw.dir > 0 ? "BUY" : "SELL"), g_swEntryPrice, 0.0, 0.0, 0.0, 0.0, why);
      else
         Print("TickPulse: could not cancel limit #", g_swPendingTicket, " | ", trade.ResultRetcodeDescription());
   }
   g_swPendingTicket = 0;
   g_swStatus = "SMC: limit cancelled - " + why;
   DrawPositionOverlay();
}

void DeleteOwnPendingOrders()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t == 0 || OrderGetString(ORDER_SYMBOL) != _Symbol || (ulong)OrderGetInteger(ORDER_MAGIC) != InpMagicNumber)
         continue;
      if(!trade.OrderDelete(t))
         Print("TickPulse: could not delete pending order #", t, " | ", trade.ResultRetcodeDescription());
   }
   g_swPendingTicket = 0;
}

void PlaceSweepLimit(const MqlTick &tick)
{
   int    dir       = g_sw.dir;
   double point     = _Point;
   int    digits    = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0.0) tickSize = point;
   double minBroker = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                              (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * point;
   double spread    = tick.ask - tick.bid;
   double entry     = (dir > 0) ? RoundDownToTick(g_swEntryPrice, tickSize) : RoundUpToTick(g_swEntryPrice, tickSize);
   entry = NormalizeDouble(entry, digits);

   // Price already at/through the level: inside the zone -> take it at market; otherwise wait
   if((dir > 0 && entry >= tick.ask - minBroker - point) || (dir < 0 && entry <= tick.bid + minBroker + point))
   {
      double px = (dir > 0) ? tick.ask : tick.bid;
      if(px <= g_sw.zoneTop && px >= g_sw.zoneBot)
      {
         long nowMsc = TickMsc(tick);
         if(g_entriesThisBar < InpMaxEntriesPerM1 &&
            (g_lastAttemptMsc == 0 || nowMsc - g_lastAttemptMsc >= (long)InpRetryCooldownSeconds * 1000))
         {
            g_lastAttemptMsc = nowMsc;
            g_signal = (dir > 0) ? "BUY" : "SELL";
            g_swStatus = "SMC: price is inside the zone beyond the limit level - entering at market";
            TryOpenTrade(dir, tick);
         }
      }
      else
         g_swStatus = "SMC: price is beyond the planned entry - waiting";
      return;
   }

   double sl = 0.0, tp = 0.0;
   if(!BuildSweepExitsAt(dir, entry, spread, minBroker, sl, tp))
   {
      g_swStatus = "SMC: planned limit skipped - stop too wide or reward:risk too low";
      return;
   }
   string why = "";
   double vol = RiskVolume(dir, entry, sl, why);
   if(vol <= 0.0)
   {
      g_swStatus = "SMC: limit not placed - " + why;
      return;
   }

   datetime exp = g_sw.created + PeriodSeconds(InpSweepTF) * (InpSweepExpiryBars + 1);
   long expModes = SymbolInfoInteger(_Symbol, SYMBOL_EXPIRATION_MODE);
   ENUM_ORDER_TYPE_TIME tt = ORDER_TIME_GTC;
   if((expModes & SYMBOL_EXPIRATION_SPECIFIED) == SYMBOL_EXPIRATION_SPECIFIED && exp > TimeCurrent() + 60)
      tt = ORDER_TIME_SPECIFIED;
   else
      exp = 0;                                    // expiry is then enforced by the setup expiry instead

   trade.SetTypeFilling(ORDER_FILLING_RETURN);    // most brokers require RETURN for pending orders
   bool sent = (dir > 0) ? trade.BuyLimit(vol, entry, _Symbol, sl, tp, tt, exp, TradeComment(dir))
                         : trade.SellLimit(vol, entry, _Symbol, sl, tp, tt, exp, TradeComment(dir));
   uint rc = trade.ResultRetcode();
   if(!sent && rc == TRADE_RETCODE_INVALID_FILL)
   {
      trade.SetTypeFilling(GetFillingMode());
      sent = (dir > 0) ? trade.BuyLimit(vol, entry, _Symbol, sl, tp, tt, exp, TradeComment(dir))
                       : trade.SellLimit(vol, entry, _Symbol, sl, tp, tt, exp, TradeComment(dir));
      rc = trade.ResultRetcode();
   }
   trade.SetTypeFilling(GetFillingMode());

   if(sent && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_PLACED))
   {
      g_swPendingTicket = trade.ResultOrder();
      g_swStatus = StringFormat("SMC: %s LIMIT placed @ %s | SL %s | TP %s | %.2f lots",
                                (dir > 0 ? "BUY" : "SELL"), DoubleToString(entry, digits),
                                DoubleToString(sl, digits), DoubleToString(tp, digits), vol);
      JournalEvent("LIMIT_PLACED", (dir > 0 ? "BUY" : "SELL"), entry, sl, tp, vol, 0.0,
                   StringFormat("ticket=%I64u; zone=%s; entry=%s; expiry=%s", g_swPendingTicket,
                                SweepSrcName(g_sw.source), EntryTypeName(),
                                (exp > 0 ? TimeToString(exp) : "setup expiry")));
      DrawPositionOverlay();
   }
   else
   {
      g_swStatus = StringFormat("SMC: limit rejected (%u %s)", rc, trade.ResultRetcodeDescription());
      JournalEvent("LIMIT_REJECTED", (dir > 0 ? "BUY" : "SELL"), entry, sl, tp, vol, 0.0, trade.ResultRetcodeDescription());
   }
}

// Place, keep or cancel the working limit order for the current setup (checked once per second)
void ManageSweepPending(const MqlTick &tick)
{
   if(InpEntryMode != CL_ENTRY_SMC_SWEEP || InpSweepEntryType == CL_SWE_MARKET_CONFIRM)
      return;

   bool exists = (g_swPendingTicket > 0 && OrderSelect(g_swPendingTicket));
   if(g_swPendingTicket > 0 && !exists)
      g_swPendingTicket = 0;                      // filled (handled in OnTradeTransaction), expired or removed

   if(!g_sw.valid)
   {
      if(exists)
         DeleteSweepPending("setup no longer valid");
      return;
   }

   datetime now = TimeCurrent();
   if(now == g_swLastPendingCheck)
      return;
   g_swLastPendingCheck = now;

   string why = "";
   bool ok = SweepContextOK(g_sw.dir, g_swEntryPrice, why) && PendingFiltersOK(tick, g_sw.dir, why);
   if(exists)
   {
      if(!ok)
         DeleteSweepPending(why);
      else
         g_swStatus = StringFormat("SMC: %s LIMIT working @ %s (%s)", (g_sw.dir > 0 ? "BUY" : "SELL"),
                                   DoubleToString(g_swEntryPrice, _Digits), EntryTypeName());
      return;
   }
   if(!ok)
   {
      g_swStatus = StringFormat("SMC: planned %s LIMIT @ %s waiting - %s", (g_sw.dir > 0 ? "BUY" : "SELL"),
                                DoubleToString(g_swEntryPrice, _Digits), why);
      return;
   }
   PlaceSweepLimit(tick);
}

// A filled limit order: consume the setup, register risk, draw the entry
void OnOwnEntryDeal(const ulong deal)
{
   ulong order = (ulong)HistoryDealGetInteger(deal, DEAL_ORDER);
   if(g_swPendingTicket == 0 || order != g_swPendingTicket)
      return;
   ulong  posId = (ulong)HistoryDealGetInteger(deal, DEAL_POSITION_ID);
   double price = HistoryDealGetDouble(deal, DEAL_PRICE);
   double vol   = HistoryDealGetDouble(deal, DEAL_VOLUME);
   int    side  = ((ENUM_DEAL_TYPE)HistoryDealGetInteger(deal, DEAL_TYPE) == DEAL_TYPE_BUY) ? 1 : -1;
   g_swPendingTicket = 0;

   double sl = 0.0, tp = 0.0;
   if(PositionSelectByTicket(posId))
   {
      sl = PositionGetDouble(POSITION_SL);
      tp = PositionGetDouble(POSITION_TP);
   }
   RegisterInitialRiskForPositions();
   g_lastSuccessfulEntryMsc = (long)TimeCurrent() * 1000;
   g_entriesThisBar++;
   CountTodayEntriesCached(true);
   JournalEvent("LIMIT_FILLED", (side > 0 ? "BUY" : "SELL"), price, sl, tp, vol, 0.0,
                StringFormat("order=%I64u; position=%I64u", order, posId));
   DrawTradeOpenMarker(side, price, sl, tp, vol);
   SweepInvalidate("filled", true);
   DrawPositionOverlay();
}

//+------------------------------------------------------------------+
//| Map: breakers, mitigation blocks, inverse FVGs, BPRs             |
//+------------------------------------------------------------------+
void DrawAdvancedArrays(const MqlRates &rates[], const int barsToUse, const datetime futureTime)
{
   if(!InpShowAdvancedArrays || !g_canDraw)
      return;
   int maxB = MathMax(1, InpSMCMaxOrderBlocks / 2);
   int maxI = MathMax(1, InpSMCMaxFVGs / 2);
   int drawnB = 0, drawnI = 0, drawnP = 0;

   // Breaker / mitigation: an order block (opposite candle before a displacement) later closed through
   for(int i = 1; i < barsToUse - 12 && drawnB < maxB; i++)
   {
      double rng  = rates[i].high - rates[i].low;
      double body = MathAbs(rates[i].close - rates[i].open);
      double avg  = 0.0;
      for(int k = i + 1; k <= i + 10; k++)
         avg += rates[k].high - rates[k].low;
      avg /= 10.0;
      if(rng <= 0.0 || avg <= 0.0 || body < avg * 1.5 || body / rng < 0.6)
         continue;
      int  side = (rates[i].close > rates[i].open) ? 1 : -1;
      int  j    = i + 1;
      bool opposite = (side > 0) ? (rates[j].close < rates[j].open) : (rates[j].close > rates[j].open);
      if(!opposite)
         continue;
      bool broken = false;
      for(int k = i - 1; k >= 1 && !broken; k--)
         if((side > 0 && rates[k].close < rates[j].low) || (side < 0 && rates[k].close > rates[j].high))
            broken = true;
      if(!broken)
         continue;
      double prior = (side > 0) ? DBL_MAX : -DBL_MAX;
      for(int k = j + 1; k <= j + 10 && k < barsToUse; k++)
         prior = (side > 0) ? MathMin(prior, rates[k].low) : MathMax(prior, rates[k].high);
      bool breaker = (side > 0) ? (rates[j].low < prior) : (rates[j].high > prior);

      string nm = CLSMC_PREFIX + "ADV_B_" + IntegerToString(drawnB);
      color  c  = (side > 0) ? clrIndianRed : clrSeaGreen;      // role flips after the failure
      string label = breaker ? ((side > 0) ? "BEARISH BREAKER" : "BULLISH BREAKER")
                             : ((side > 0) ? "BEARISH MITIGATION" : "BULLISH MITIGATION");
      DrawSMCRectangle(nm, rates[j].time, rates[j].high, futureTime, rates[j].low, c, STYLE_DASH);
      DrawSMCText(nm + "_TXT", rates[j].time, (rates[j].high + rates[j].low) * 0.5, label, c, 8, ANCHOR_LEFT);
      drawnB++;
   }

   // Inverse FVG: a gap price later closed fully through (and has not reclaimed since)
   for(int s = 1; s < barsToUse - 2 && drawnI < maxI; s++)
   {
      bool bull = rates[s].low > rates[s + 2].high;
      bool bear = rates[s].high < rates[s + 2].low;
      if(!bull && !bear)
         continue;
      double upper = bull ? rates[s].low : rates[s + 2].low;
      double lower = bull ? rates[s + 2].high : rates[s].high;
      int inv = -1;
      for(int k = s - 1; k >= 1; k--)
         if((bull && rates[k].close < lower) || (bear && rates[k].close > upper)) { inv = k; break; }
      if(inv < 0)
         continue;
      bool lost = false;
      for(int k = inv - 1; k >= 1 && !lost; k--)
         if((bull && rates[k].close > upper) || (bear && rates[k].close < lower))
            lost = true;
      if(lost)
         continue;
      string nm = CLSMC_PREFIX + "ADV_I_" + IntegerToString(drawnI);
      color  c  = bull ? clrOrchid : clrMediumAquamarine;
      DrawSMCRectangle(nm, rates[s + 2].time, upper, futureTime, lower, c, STYLE_DASHDOT);
      DrawSMCText(nm + "_TXT", rates[s + 2].time, (upper + lower) * 0.5,
                  bull ? "IFVG (now resistance)" : "IFVG (now support)", c, 8, ANCHOR_LEFT);
      drawnI++;
   }

   // Balanced price range: overlap of opposite FVGs within 20 bars
   for(int s = 1; s < barsToUse - 2 && drawnP < 3; s++)
   {
      bool bullA = rates[s].low > rates[s + 2].high;
      bool bearA = rates[s].high < rates[s + 2].low;
      if(!bullA && !bearA)
         continue;
      double aT = bullA ? rates[s].low : rates[s + 2].low;
      double aB = bullA ? rates[s + 2].high : rates[s].high;
      for(int t = s + 1; t <= s + 20 && t < barsToUse - 2; t++)
      {
         bool bullB = rates[t].low > rates[t + 2].high;
         bool bearB = rates[t].high < rates[t + 2].low;
         if(!((bullA && bearB) || (bearA && bullB)))
            continue;
         double bT  = bullB ? rates[t].low : rates[t + 2].low;
         double bB  = bullB ? rates[t + 2].high : rates[t].high;
         double top = MathMin(aT, bT), bot = MathMax(aB, bB);
         if(top <= bot)
            continue;
         string nm = CLSMC_PREFIX + "ADV_P_" + IntegerToString(drawnP);
         DrawSMCRectangle(nm, rates[t + 2].time, top, futureTime, bot, clrKhaki, STYLE_SOLID);
         DrawSMCText(nm + "_TXT", rates[t + 2].time, (top + bot) * 0.5,
                     bullA ? "BPR (bullish)" : "BPR (bearish)", clrDarkKhaki, 8, ANCHOR_LEFT);
         drawnP++;
         break;
      }
   }
}

//+------------------------------------------------------------------+
//| Per-session statistics (since the EA started)                    |
//+------------------------------------------------------------------+
int SessionIndex(const datetime serverTime)
{
   MqlDateTime c;
   TimeToStruct(ServerToNY(serverTime), c);
   int h = c.hour;
   if(h >= 20 || h < 2) return 0;     // Asia
   if(h < 7)            return 1;     // London
   if(h < 12)           return 2;     // New York AM
   if(h < 17)           return 3;     // New York PM
   return 4;                          // other
}

void RecordSessionResult(const datetime opened, const double total)
{
   int i = SessionIndex(opened);
   g_sessTrades[i]++;
   if(total >= 0.0)
      g_sessWins[i]++;
   g_sessPnl[i] += total;
}

string SessionStatsText()
{
   string names[] = {"Asia", "London", "NY AM", "NY PM", "Other"};
   string t = "Sessions:";
   for(int i = 0; i < 5; i++)
      t += StringFormat(" %s %d/%dW %+.2f%s", names[i], g_sessTrades[i], g_sessWins[i], g_sessPnl[i], (i < 4 ? " |" : ""));
   return t;
}
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| v1.00 - all-day market-structure scalper                         |
//|  Uptrend   = last close broke above the last swing high (BOS)    |
//|              and (strict) the last swing low is a higher low.    |
//|  Buy       = new HL confirmed + bullish confirmation candle,     |
//|              or first close above the last swing high (BOS).     |
//|  SL        = just below that HL. Sells mirror with the LH.       |
//+------------------------------------------------------------------+
ENUM_TIMEFRAMES ManagementTF()
{
   if(InpEntryMode == CL_ENTRY_STRUCTURE_SCALP)
      return InpScalpTF;
   return InpSweepTF;
}

string SwingTag(const double last, const double prev, const bool isHigh)
{
   if(last <= 0.0 || prev <= 0.0)
      return isHigh ? "SwH" : "SwL";
   if(isHigh)
      return (last > prev) ? "HH" : "LH";
   return (last > prev) ? "HL" : "LL";
}

void DrawStructureMarks(const int dir, const string kind, const datetime protT, const double prot,
                        const datetime oppT, const double opp)
{
   if(!g_canDraw || !InpShowSignalMarkers)
      return;
   string   base = NextMarkerBase(dir > 0 ? "STB" : "STS");
   datetime now  = TimeCurrent();
   color    c    = TextColor(clrOrange);

   MarkArrow(base + "_P", protT, prot, 159, c, (dir > 0 ? ANCHOR_TOP : ANCHOR_BOTTOM),
             (dir > 0 ? "Higher low - SL anchor" : "Lower high - SL anchor"));
   MarkLine(base + "_PL", protT, prot, now, prot, c, STYLE_DOT, 1, "SL anchor for " + kind);
   MarkText(base + "_PT", protT, prot, (dir > 0 ? "  HL = SL anchor" : "  LH = SL anchor"), c,
            (dir > 0 ? ANCHOR_LEFT_UPPER : ANCHOR_LEFT_LOWER), kind);
   if(StringFind(kind, "BOS") >= 0 && opp > 0.0 && oppT > 0)
   {
      color bc = TextColor(dir > 0 ? clrLimeGreen : clrOrangeRed);
      MarkLine(base + "_B", oppT, opp, now, opp, bc, STYLE_SOLID, 2, kind);
      MarkText(base + "_BT", now, opp, (dir > 0 ? " BOS" : " BOS"), bc, (dir > 0 ? ANCHOR_LEFT_LOWER : ANCHOR_LEFT_UPPER), kind);
   }
   ChartRedraw(0);
}

// Re-reads structure once per new bar of InpScalpTF and arms a plan for the following bar
void UpdateScalpStructure()
{
   datetime bar = iTime(_Symbol, InpScalpTF, 0);
   if(bar <= 0 || bar == g_ssLastBar)
      return;
   g_ssLastBar = bar;
   g_ssSide = 0;                                   // a plan lives only for the bar after its signal

   MqlRates r[];
   ArraySetAsSeries(r, true);
   int n = CopyRates(_Symbol, InpScalpTF, 0, InpScalpLookback, r);
   int L = InpScalpSwingLen;
   if(n < 6 * L + 20)
   {
      g_ssStatus = "Structure: waiting for " + TfName(InpScalpTF) + " history";
      return;
   }
   double ab[1];
   g_ssAtr = (g_ssAtrHandle != INVALID_HANDLE && CopyBuffer(g_ssAtrHandle, 0, 1, 1, ab) == 1) ? ab[0] : 0.0;
   if(g_ssAtr <= 0.0)
      return;

   // Walk oldest -> newest. A swing at j is confirmed when bar j-L closes; trend = last close beyond a swing.
   double swH = 0.0, pswH = 0.0, swL = 0.0, pswL = 0.0;
   datetime swHT = 0, swLT = 0;
   int swHIdx = -1, swLIdx = -1, trend = 0;
   for(int i = n - 1 - 2 * L; i >= 1; i--)
   {
      int j = i + L;
      if(IsSMCSwingHigh(r, j, L)) { pswH = swH; swH = r[j].high; swHT = r[j].time; swHIdx = j; }
      if(IsSMCSwingLow(r, j, L))  { pswL = swL; swL = r[j].low;  swLT = r[j].time; swLIdx = j; }
      if(swH > 0.0 && r[i].close > swH)      trend = 1;
      else if(swL > 0.0 && r[i].close < swL) trend = -1;
   }
   g_ssSwH = swH; g_ssPrevSwH = pswH; g_ssSwL = swL; g_ssPrevSwL = pswL;

   if(InpScalpStrictHHHL)
   {
      if(trend > 0 && !(pswL > 0.0 && swL > pswL)) trend = 0;    // uptrend needs a real higher low
      if(trend < 0 && !(pswH > 0.0 && swH < pswH)) trend = 0;    // downtrend needs a real lower high
   }
   g_ssTrend = trend;

   double hh = 0.0, hl = 0.0;
   g_ssHTF = InpScalpUseHTF ? StructureBiasTF(InpScalpHTF, hh, hl) : 0;

   if(trend == 0)
   {
      g_ssStatus = StringFormat("Structure %s: ranging (%s / %s) - waiting for a HH+HL or LH+LL sequence",
                                TfName(InpScalpTF), SwingTag(swH, pswH, true), SwingTag(swL, pswL, false));
      return;
   }

   int      dir   = trend;
   double   prot  = (dir > 0) ? swL : swH;          // HL for buys, LH for sells
   datetime protT = (dir > 0) ? swLT : swHT;
   double   opp   = (dir > 0) ? swH : swL;          // last opposite swing: BOS level / target
   datetime oppT  = (dir > 0) ? swHT : swLT;
   bool     fresh = (dir > 0) ? (swLIdx == L + 1) : (swHIdx == L + 1);   // protective swing confirmed on bar 1
   bool     used  = InpScalpOneTradePerSwing && protT == g_ssUsedSwing;

   string kind = "";
   if(!used && fresh && (InpScalpEntry == CL_SS_PULLBACK || InpScalpEntry == CL_SS_BOTH))
   {
      bool confirm = (dir > 0) ? (r[1].close > r[1].open) : (r[1].close < r[1].open);
      bool near    = MathAbs(r[1].close - prot) <= InpScalpMaxEntryDistATR * g_ssAtr;
      if(confirm && near)
         kind = (dir > 0) ? "HL PULLBACK BUY" : "LH PULLBACK SELL";
   }
   if(kind == "" && !used && opp > 0.0 && (InpScalpEntry == CL_SS_BREAKOUT || InpScalpEntry == CL_SS_BOTH))
   {
      bool bos = (dir > 0) ? (r[1].close > opp && r[2].close <= opp) : (r[1].close < opp && r[2].close >= opp);
      if(bos)
         kind = (dir > 0) ? "BOS BREAKOUT BUY" : "BOS BREAKDOWN SELL";
   }

   string trendTxt = (dir > 0) ? "UPTREND" : "DOWNTREND";
   if(kind == "")
   {
      g_ssStatus = StringFormat("Structure %s: %s (%s / %s) - waiting for a new %s or a BOS%s",
                                TfName(InpScalpTF), trendTxt, SwingTag(swH, pswH, true), SwingTag(swL, pswL, false),
                                (dir > 0 ? "HL" : "LH"), (used ? " (this swing already traded)" : ""));
      return;
   }
   if(InpScalpUseHTF && g_ssHTF == -dir)
   {
      g_ssStatus = StringFormat("Structure: %s skipped - %s structure is against it", kind, TfName(InpScalpHTF));
      return;
   }

   g_ssSide      = dir;
   g_ssSL        = prot;
   g_ssSwingTime = protT;
   g_ssPlanBar   = bar;
   g_ssKind      = kind;
   g_ssTarget    = 0.0;
   double c1 = r[1].close;
   if(dir > 0)
   {
      if(swH > c1)                    g_ssTarget = swH;
      else if(pswH > c1)              g_ssTarget = pswH;
   }
   else
   {
      if(swL > 0.0 && swL < c1)       g_ssTarget = swL;
      else if(pswL > 0.0 && pswL < c1) g_ssTarget = pswL;
   }
   g_ssStatus = StringFormat("Structure: %s armed - SL anchor %s %s", kind, (dir > 0 ? "HL" : "LH"),
                             DoubleToString(prot, _Digits));
   JournalEvent("STRUCT_SIGNAL", (dir > 0 ? "BUY" : "SELL"), c1, prot, g_ssTarget, 0.0, 0.0,
                StringFormat("%s; trend=%s; HTF=%s", kind, trendTxt, BiasStr(g_ssHTF)));
   DrawStructureMarks(dir, kind, protT, prot, oppT, opp);
}

int GetStructureSignal(const MqlTick &tick)
{
   UpdateScalpStructure();                          // cheap unless a new bar has opened
   if(g_ssSide == 0)
      return 0;
   if(iTime(_Symbol, InpScalpTF, 0) != g_ssPlanBar)
   {
      g_ssSide = 0;
      return 0;
   }
   if((g_ssSide > 0 && tick.bid <= g_ssSL) || (g_ssSide < 0 && tick.ask >= g_ssSL))
   {
      g_ssSide = 0;
      g_ssStatus = "Structure: price already beyond the protective swing - plan dropped";
      return 0;
   }
   if(InpScalpUseTickPulse && TickPulse(TickMsc(tick)) != g_ssSide)
   {
      g_ssStatus = "Structure: " + g_ssKind + " armed - waiting for tick-pulse confirmation";
      return 0;
   }
   return g_ssSide;
}

bool BuildStructureScalpExits(const int side, const MqlTick &tick, const double spreadPrice, const double minBroker,
                              double &sl, double &tp)
{
   if(g_ssSide != side || g_ssSL <= 0.0)
      return false;

   double point    = _Point;
   int    digits   = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0.0) tickSize = point;
   double entry = (side > 0) ? tick.ask : tick.bid;
   double atr   = (g_ssAtr > 0.0) ? g_ssAtr : g_atrPrice;

   double buf = MathMax(spreadPrice * InpScalpSLSpreadMult, InpScalpSLBufferATR * atr);
   sl = g_ssSL - side * buf;
   double minDist = MathMax(spreadPrice + minBroker + 3.0 * point, (double)InpMinStopPoints * point);
   if(side > 0 && entry - sl < minDist) sl = entry - minDist;
   if(side < 0 && sl - entry < minDist) sl = entry + minDist;
   sl = (side > 0) ? RoundDownToTick(sl, tickSize) : RoundUpToTick(sl, tickSize);

   double risk = MathAbs(entry - sl);
   if(risk <= 0.0)
      return false;
   if(InpScalpMaxSLPoints > 0 && risk / point > InpScalpMaxSLPoints)
      return false;
   if(InpScalpMaxSLATR > 0.0 && atr > 0.0 && risk > atr * InpScalpMaxSLATR)
      return false;

   tp = entry + side * InpScalpRR * risk;
   if(InpScalpTPAtSwing && g_ssTarget > 0.0)
   {
      double t = g_ssTarget - side * 2.0 * point;   // just in front of the swing liquidity
      if((t - entry) * side / risk >= InpScalpMinRR)
         tp = t;
   }
   tp = (side > 0) ? RoundUpToTick(tp, tickSize) : RoundDownToTick(tp, tickSize);
   sl = NormalizeDouble(sl, digits);
   tp = NormalizeDouble(tp, digits);
   if((tp - entry) * side <= 0.0)
      return false;
   return (MathAbs(tp - entry) / risk >= InpScalpMinRR - 1e-9);
}

string StructureDashboardText()
{
   string trend = (g_ssTrend > 0) ? "UPTREND" : ((g_ssTrend < 0) ? "DOWNTREND" : "RANGE");
   return StringFormat("Structure %s: %s | %s %s | %s %s | HTF %s: %s | armed: %s",
                       TfName(InpScalpTF), trend,
                       SwingTag(g_ssSwH, g_ssPrevSwH, true), DoubleToString(g_ssSwH, _Digits),
                       SwingTag(g_ssSwL, g_ssPrevSwL, false), DoubleToString(g_ssSwL, _Digits),
                       TfName(InpScalpHTF), (InpScalpUseHTF ? BiasStr(g_ssHTF) : "off"),
                       (g_ssSide != 0 ? g_ssKind : "none"));
}
//+------------------------------------------------------------------+
