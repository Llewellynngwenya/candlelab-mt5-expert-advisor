# CandleLab: MetaTrader 5 Expert Advisor (MQL5)

A research project in algorithmic trading: an Expert Advisor for MetaTrader 5 that reads market structure on the chart, draws its analysis and, on demo accounts only, places rule-based test trades.

> **Research prototype, not financial advice.** It sends orders only when `InpEnableDemoOrders = true` **and** the connected account is a demo account. It has no proven profitability.

## What it does

| Area | Details |
| --- | --- |
| Market-structure analysis | Detects swing highs and lows, breaks of structure (BOS), changes of character (CHoCH), fair value gaps (FVG) and order blocks, and draws them on the chart. |
| Tick-pulse fade engine | Spots a burst of ticks, waits for exhaustion and fades the snap-back. |
| Liquidity-sweep engine | A sweep of a recent high or low, a market-structure shift, then a limit entry on the retrace into the FVG or order block. |
| Structure scalper (M1) | Trades with the trend after a confirmed higher low or lower high, with the stop just beyond that swing. |
| Risk controls | Spread-spike filter, trading hours, news and loss-streak pauses, daily drawdown guard, break-even and trailing stops, partial closes, Friday close-out. |
| Chart visuals | Theme-aware zones and labels, signal arrows with planned SL and TP, trade markers with P/L, and a live dashboard. |
| Strategy Tester | Tester-safe caching and a custom `OnTester` optimisation criterion. |

## Files

| File | Purpose |
| --- | --- |
| `CandleLab_TickPulse_SMC_ICT.mq5` | Expert Advisor source, about 5,400 lines of MQL5. The version history (v0.50 to v1.00) is in the file header. |
| `presets/*.set` | Input presets for XAUUSD on M1, one per entry engine. |

## How to run it

Copy the `.mq5` file to `MQL5/Experts/` in your MetaTrader 5 data folder and compile it in MetaEditor. Attach it to an XAUUSD M1 chart on a **demo** account, or run it in the Strategy Tester, then load a preset in the EA's Inputs tab.

## What I learned

Writing a large, event-driven MQL5 program (`OnInit`, `OnTick`, `OnTimer`, `OnTester`); handling time zones and daylight-saving offsets between broker server time and New York time; designing safety locks so test code cannot trade a live account; and versioning changes step by step.

## Tech

MQL5, MetaTrader 5, MetaEditor, Strategy Tester

---
Built by [Llewellyn Ngwenya](https://www.linkedin.com/in/llewellyn-ngwenya/).
