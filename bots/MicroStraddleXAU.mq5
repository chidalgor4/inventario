//+------------------------------------------------------------------+
//| MicroStraddleXAU.mq5                                             |
//| Scalper de ráfagas de volatilidad para XAUUSD (MT5, ECN).        |
//| Inspirado en la dinámica observada en el video "fxbeastbot":     |
//|  - Órdenes stop (buy stop / sell stop) muy cerca del precio      |
//|  - Varias posiciones pequeñas a favor del micro-impulso          |
//|  - Salidas rápidas (TP corto, breakeven, trailing)               |
//| NO PROBADO EN VIVO. Compilar en MetaEditor y backtestear en      |
//| "cada tick basado en ticks reales" antes de usar. Demo primero.  |
//+------------------------------------------------------------------+
#property copyright "inventario"
#property version   "1.00"
#property strict

#include <Trade/Trade.mqh>

//--- General
input group "General"
input long   InpMagic          = 26113001;   // Magic number
input double InpLots           = 0.10;       // Lote fijo
input bool   InpUseRiskLots    = false;      // Lote por % de riesgo (usa SL)
input double InpRiskPct        = 0.25;       // % equity arriesgado por posición
input double InpMaxTotalLots   = 1.00;       // Exposición máxima total (lotes)

//--- Straddle
input group "Straddle (órdenes stop)"
input int    InpStopDistPts    = 25;         // Distancia de la stop al precio (puntos)
input int    InpRefreshPts     = 15;         // Re-colocar si el precio se aleja más de esto
input int    InpPendExpirySec  = 20;         // Vida de la orden pendiente (seg)
input int    InpMaxPerSide     = 3;          // Máx. posiciones+pendientes por lado
input int    InpCooldownMs     = 300;        // Mín. ms entre colocaciones
input bool   InpCancelOpposite = false;      // Cancelar pendiente opuesta al activarse una

//--- Salidas
input group "Salidas"
input int    InpTPPts          = 60;         // Take profit (puntos)
input int    InpSLPts          = 90;         // Stop loss (puntos)
input int    InpBEPts          = 30;         // Mover a breakeven tras X puntos
input int    InpBEOffsetPts    = 3;          // Colchón del breakeven
input int    InpTrailStartPts  = 40;         // Iniciar trailing tras X puntos
input int    InpTrailDistPts   = 20;         // Distancia del trailing
input double InpBasketTPMoney  = 0.0;        // Cerrar todo si ganancia flotante >= (0 = off)
input int    InpMaxHoldSec     = 120;        // Cerrar posición tras X seg (0 = off)

//--- Filtros
input group "Filtros"
input int    InpMaxSpreadPts   = 40;         // Spread máximo (puntos)
input int    InpTickWindowMs   = 1500;       // Ventana de ráfaga (ms)
input int    InpMinBurstPts    = 20;         // Rango mínimo en la ventana (puntos)
input int    InpStartHour      = 7;          // Hora inicio (servidor)
input int    InpEndHour        = 21;         // Hora fin (servidor)

//--- Riesgo global
input group "Riesgo global"
input double InpMaxDailyLossPct = 2.0;       // Pérdida diaria máx. (% equity inicio del día)
input double InpMaxDrawdownPct  = 8.0;       // Drawdown máx. desde pico (% ) -> detiene el EA
input int    InpSlippagePts     = 20;        // Desviación máx.

//--- Estado
CTrade   trade;
struct TickRec { long msc; double mid; };
#define BUF 1024
TickRec  g_buf[BUF];
int      g_head = 0;
int      g_count = 0;
long     g_lastPlaceMsc = 0;
double   g_dayStartEquity = 0;
int      g_dayOfYear = -1;
double   g_peakEquity = 0;
bool     g_haltToday = false;
bool     g_haltForever = false;

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePts);
   trade.SetTypeFillingBySymbol(_Symbol);
   g_peakEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   g_dayStartEquity = g_peakEquity;
   return INIT_SUCCEEDED;
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason) { }

//+------------------------------------------------------------------+
void PushTick(const MqlTick &t)
  {
   g_buf[g_head].msc = t.time_msc;
   g_buf[g_head].mid = (t.bid + t.ask) * 0.5;
   g_head = (g_head + 1) % BUF;
   if(g_count < BUF) g_count++;
  }

// Rango (puntos) del precio medio dentro de la ventana
double BurstRangePts(const long nowMsc)
  {
   double hi = -DBL_MAX, lo = DBL_MAX;
   int n = 0;
   for(int i = 1; i <= g_count; i++)
     {
      int idx = (g_head - i + BUF) % BUF;
      if(nowMsc - g_buf[idx].msc > InpTickWindowMs) break;
      hi = MathMax(hi, g_buf[idx].mid);
      lo = MathMin(lo, g_buf[idx].mid);
      n++;
     }
   if(n < 2) return 0;
   return (hi - lo) / _Point;
  }

//+------------------------------------------------------------------+
int StopsLevelPts()
  {
   long a = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   long b = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   return (int)MathMax(a, b);
  }

double NormLots(double lots)
  {
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double vmin = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double vmax = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   lots = MathFloor(lots / step) * step;
   return NormalizeDouble(MathMax(vmin, MathMin(vmax, lots)), 2);
  }

double CalcLots()
  {
   if(!InpUseRiskLots) return NormLots(InpLots);
   double tv = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tv <= 0 || ts <= 0 || InpSLPts <= 0) return NormLots(InpLots);
   double lossPerLot = InpSLPts * _Point / ts * tv;
   double risk = AccountInfoDouble(ACCOUNT_EQUITY) * InpRiskPct / 100.0;
   return NormLots(risk / lossPerLot);
  }

//--- Conteos propios
int CountPos(ENUM_POSITION_TYPE type)
  {
   int c = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE) == type) c++;
     }
   return c;
  }

int CountPend(ENUM_ORDER_TYPE type)
  {
   int c = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong tk = OrderGetTicket(i);
      if(tk == 0) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      if((ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE) == type) c++;
     }
   return c;
  }

double TotalLots()
  {
   double v = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      v += PositionGetDouble(POSITION_VOLUME);
     }
   return v;
  }

//+------------------------------------------------------------------+
void CloseAllAndCancel()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      trade.PositionClose(tk);
     }
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong tk = OrderGetTicket(i);
      if(tk == 0) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      trade.OrderDelete(tk);
     }
  }

void CancelPending(ENUM_ORDER_TYPE type)
  {
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong tk = OrderGetTicket(i);
      if(tk == 0) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      if((ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE) == type) trade.OrderDelete(tk);
     }
  }

//+------------------------------------------------------------------+
// Control de riesgo global. Devuelve false si no se debe operar.
bool RiskOK()
  {
   if(g_haltForever) return false;

   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);

   if(dt.day_of_year != g_dayOfYear)
     {
      g_dayOfYear = dt.day_of_year;
      g_dayStartEquity = eq;
      g_haltToday = false;
     }
   if(eq > g_peakEquity) g_peakEquity = eq;

   if(g_peakEquity > 0 && (g_peakEquity - eq) / g_peakEquity * 100.0 >= InpMaxDrawdownPct)
     {
      CloseAllAndCancel();
      g_haltForever = true;
      Print("DRAWDOWN máximo alcanzado: EA detenido.");
      return false;
     }
   if(!g_haltToday && g_dayStartEquity > 0 &&
      (g_dayStartEquity - eq) / g_dayStartEquity * 100.0 >= InpMaxDailyLossPct)
     {
      CloseAllAndCancel();
      g_haltToday = true;
      Print("Pérdida diaria máxima alcanzada: sin operar hasta mañana.");
     }
   return !g_haltToday;
  }

bool InSession()
  {
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   if(InpStartHour <= InpEndHour) return (dt.hour >= InpStartHour && dt.hour < InpEndHour);
   return (dt.hour >= InpStartHour || dt.hour < InpEndHour);
  }

//+------------------------------------------------------------------+
void ManagePositions()
  {
   double floating = 0;
   long   nowSec = (long)TimeCurrent();
   int    stopsLvl = StopsLevelPts();

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;

      ENUM_POSITION_TYPE type = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      double open = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl   = PositionGetDouble(POSITION_SL);
      double tp   = PositionGetDouble(POSITION_TP);
      double bid  = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      double ask  = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      floating += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);

      // Tiempo máximo en mercado
      if(InpMaxHoldSec > 0 && nowSec - (long)PositionGetInteger(POSITION_TIME) >= InpMaxHoldSec)
        {
         trade.PositionClose(tk);
         continue;
        }

      double profitPts = (type == POSITION_TYPE_BUY) ? (bid - open) / _Point : (open - ask) / _Point;
      double newSL = sl;

      // Breakeven
      if(InpBEPts > 0 && profitPts >= InpBEPts)
        {
         double be = (type == POSITION_TYPE_BUY) ? open + InpBEOffsetPts * _Point
                                                 : open - InpBEOffsetPts * _Point;
         if(type == POSITION_TYPE_BUY && (sl == 0 || be > newSL)) newSL = be;
         if(type == POSITION_TYPE_SELL && (sl == 0 || be < newSL)) newSL = be;
        }
      // Trailing
      if(InpTrailStartPts > 0 && profitPts >= InpTrailStartPts)
        {
         double tr = (type == POSITION_TYPE_BUY) ? bid - InpTrailDistPts * _Point
                                                 : ask + InpTrailDistPts * _Point;
         if(type == POSITION_TYPE_BUY && (newSL == 0 || tr > newSL)) newSL = tr;
         if(type == POSITION_TYPE_SELL && (newSL == 0 || tr < newSL)) newSL = tr;
        }

      newSL = NormalizeDouble(newSL, _Digits);
      if(newSL != 0 && MathAbs(newSL - sl) >= _Point)
        {
         bool okDist = (type == POSITION_TYPE_BUY) ? (bid - newSL) / _Point > stopsLvl
                                                   : (newSL - ask) / _Point > stopsLvl;
         if(okDist) trade.PositionModify(tk, newSL, tp);
        }
     }

   if(InpBasketTPMoney > 0 && floating >= InpBasketTPMoney) CloseAllAndCancel();
  }

//+------------------------------------------------------------------+
// Re-coloca pendientes que quedaron lejos del precio
void ManagePending()
  {
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong tk = OrderGetTicket(i);
      if(tk == 0) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      ENUM_ORDER_TYPE t = (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
      double p = OrderGetDouble(ORDER_PRICE_OPEN);
      if(t == ORDER_TYPE_BUY_STOP  && (p - ask) / _Point > InpStopDistPts + InpRefreshPts) trade.OrderDelete(tk);
      if(t == ORDER_TYPE_SELL_STOP && (bid - p) / _Point > InpStopDistPts + InpRefreshPts) trade.OrderDelete(tk);
     }
  }

//+------------------------------------------------------------------+
void TryPlaceStraddle(const MqlTick &t)
  {
   if(t.time_msc - g_lastPlaceMsc < InpCooldownMs) return;

   double spreadPts = (t.ask - t.bid) / _Point;
   if(spreadPts > InpMaxSpreadPts) return;
   if(BurstRangePts(t.time_msc) < InpMinBurstPts) return;
   if(TotalLots() + CalcLots() > InpMaxTotalLots) return;

   int dist = (int)MathMax(InpStopDistPts, StopsLevelPts() + 2);
   double lots = CalcLots();
   datetime exp = TimeCurrent() + InpPendExpirySec;

   int buys  = CountPos(POSITION_TYPE_BUY)  + CountPend(ORDER_TYPE_BUY_STOP);
   int sells = CountPos(POSITION_TYPE_SELL) + CountPend(ORDER_TYPE_SELL_STOP);

   if(buys < InpMaxPerSide && CountPend(ORDER_TYPE_BUY_STOP) == 0)
     {
      double p  = NormalizeDouble(t.ask + dist * _Point, _Digits);
      double sl = InpSLPts > 0 ? NormalizeDouble(p - InpSLPts * _Point, _Digits) : 0;
      double tp = InpTPPts > 0 ? NormalizeDouble(p + InpTPPts * _Point, _Digits) : 0;
      if(trade.BuyStop(lots, p, _Symbol, sl, tp, ORDER_TIME_SPECIFIED, exp))
         g_lastPlaceMsc = t.time_msc;
     }
   if(sells < InpMaxPerSide && CountPend(ORDER_TYPE_SELL_STOP) == 0)
     {
      double p  = NormalizeDouble(t.bid - dist * _Point, _Digits);
      double sl = InpSLPts > 0 ? NormalizeDouble(p + InpSLPts * _Point, _Digits) : 0;
      double tp = InpTPPts > 0 ? NormalizeDouble(p - InpTPPts * _Point, _Digits) : 0;
      if(trade.SellStop(lots, p, _Symbol, sl, tp, ORDER_TIME_SPECIFIED, exp))
         g_lastPlaceMsc = t.time_msc;
     }
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   MqlTick t;
   if(!SymbolInfoTick(_Symbol, t)) return;
   PushTick(t);

   if(!RiskOK()) return;

   ManagePositions();
   ManagePending();

   // Opcional: al activarse un lado, cancelar el opuesto
   if(InpCancelOpposite)
     {
      if(CountPos(POSITION_TYPE_BUY)  > 0) CancelPending(ORDER_TYPE_SELL_STOP);
      if(CountPos(POSITION_TYPE_SELL) > 0) CancelPending(ORDER_TYPE_BUY_STOP);
     }

   if(!InSession()) return;
   TryPlaceStraddle(t);
  }
//+------------------------------------------------------------------+
