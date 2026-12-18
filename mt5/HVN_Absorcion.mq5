//+------------------------------------------------------------------+
//| HVN_Absorcion.mq5                                                |
//| Niveles HVN (perfil de volumen) + señal de absorción en el nivel |
//| Sirve para XAUUSD, GBPUSD, etc. y para índices sintéticos.       |
//| NOTA: en MT5 el volumen es tick volume (no hay volumen real/DOM).|
//+------------------------------------------------------------------+
#property copyright "Carlos"
#property version   "1.00"
#property strict
#property indicator_chart_window
#property indicator_buffers 2
#property indicator_plots   2

#property indicator_label1  "Absorcion alcista (compra)"
#property indicator_type1   DRAW_ARROW
#property indicator_color1  clrLime
#property indicator_width1  2

#property indicator_label2  "Absorcion bajista (venta)"
#property indicator_type2   DRAW_ARROW
#property indicator_color2  clrRed
#property indicator_width2  2

enum ENUM_PROFILE_MODE
{
   PROF_VOLUME = 0,   // Tick volume (forex, oro)
   PROF_TPO    = 1    // Tiempo en precio (sintéticos)
};

input group "=== Perfil / HVN ==="
input ENUM_PROFILE_MODE InpMode        = PROF_VOLUME; // Modo del perfil
input int     InpProfileMinutes = 2880;   // Ventana del perfil (minutos M1)
input int     InpProfileBins    = 120;    // Nº de niveles de precio (si BinPoints=0)
input double  InpBinPoints      = 0;      // Tamaño de bin en puntos (0 = automático)
input double  InpHvnMult        = 1.8;    // Un HVN supera X veces el volumen medio
input int     InpPeakWin        = 3;      // Ventana para máximo local (bins)
input color   InpHvnColor       = clrDarkGoldenrod; // Color zonas HVN

input group "=== Absorción ==="
input bool    InpUseVolume      = true;   // Exigir volumen alto (desactivar en sintéticos)
input double  InpAbsVolMult     = 1.5;    // Volumen >= X * media(20)
input double  InpAbsRangeATR    = 1.2;    // Rango de vela <= X * ATR(14)
input double  InpTolATR         = 0.3;    // Tolerancia al tocar zona (x ATR)
input double  InpWickRatio      = 0.4;    // Mecha de rechazo mínima (% del rango)
input double  InpSLATR          = 0.3;    // SL más allá de la zona (x ATR) - informativo

input group "=== General ==="
input int     InpMaxBars        = 1500;   // Barras a evaluar hacia atrás
input bool    InpAlerts         = true;   // Alertas
input string  InpPrefix         = "HVNA_";// Prefijo de objetos

double BufBuy[], BufSell[];
double zLo[], zHi[], zPct[];
int    zN = 0;
datetime lastBarTime = 0, lastAlert = 0;

//+------------------------------------------------------------------+
int OnInit()
{
   SetIndexBuffer(0, BufBuy,  INDICATOR_DATA);
   SetIndexBuffer(1, BufSell, INDICATOR_DATA);
   PlotIndexSetInteger(0, PLOT_ARROW, 233);
   PlotIndexSetInteger(1, PLOT_ARROW, 234);
   PlotIndexSetDouble(0, PLOT_EMPTY_VALUE, EMPTY_VALUE);
   PlotIndexSetDouble(1, PLOT_EMPTY_VALUE, EMPTY_VALUE);
   IndicatorSetString(INDICATOR_SHORTNAME, "HVN + Absorcion");
   return INIT_SUCCEEDED;
}
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   ObjectsDeleteAll(0, InpPrefix);
}
//+------------------------------------------------------------------+
void BuildProfile()
{
   zN = 0;
   ArrayResize(zLo, 0); ArrayResize(zHi, 0); ArrayResize(zPct, 0);
   ObjectsDeleteAll(0, InpPrefix);

   MqlRates r[];
   int n = CopyRates(_Symbol, PERIOD_M1, 0, InpProfileMinutes, r);
   if(n < 100) return;

   double mn = r[0].low, mx = r[0].high;
   for(int k = 1; k < n; k++)
   {
      if(r[k].low  < mn) mn = r[k].low;
      if(r[k].high > mx) mx = r[k].high;
   }
   double bin = (InpBinPoints > 0) ? InpBinPoints * _Point : (mx - mn) / MathMax(InpProfileBins, 10);
   if(bin <= 0) return;
   int nb = (int)MathCeil((mx - mn) / bin) + 1;

   double v[]; ArrayResize(v, nb); ArrayInitialize(v, 0);
   for(int k = 0; k < n; k++)
   {
      int a = (int)((r[k].low  - mn) / bin);
      int b = (int)((r[k].high - mn) / bin);
      if(a < 0) a = 0;
      if(b >= nb) b = nb - 1;
      double base = (InpMode == PROF_VOLUME) ? (double)r[k].tick_volume : 1.0;
      double w = base / (b - a + 1);
      for(int j = a; j <= b; j++) v[j] += w;
   }
   // suavizado 3 bins
   double s[]; ArrayResize(s, nb);
   double total = 0; int cnt = 0;
   for(int i = 0; i < nb; i++)
   {
      double sum = v[i]; int c = 1;
      if(i > 0)      { sum += v[i-1]; c++; }
      if(i < nb - 1) { sum += v[i+1]; c++; }
      s[i] = sum / c;
      total += s[i];
      if(s[i] > 0) cnt++;
   }
   if(cnt == 0 || total <= 0) return;
   double thr = InpHvnMult * (total / cnt);

   for(int i = 0; i < nb; i++)
   {
      if(s[i] < thr) continue;
      bool pk = true;
      for(int j = MathMax(0, i - InpPeakWin); j <= MathMin(nb - 1, i + InpPeakWin); j++)
         if(s[j] > s[i]) { pk = false; break; }
      if(!pk) continue;

      int lo = i, hi = i;
      while(lo > 0      && s[lo-1] >= 0.7 * s[i]) lo--;
      while(hi < nb - 1 && s[hi+1] >= 0.7 * s[i]) hi++;
      double sum = 0;
      for(int j = lo; j <= hi; j++) sum += s[j];

      int m = zN + 1;
      ArrayResize(zLo, m); ArrayResize(zHi, m); ArrayResize(zPct, m);
      zLo[zN]  = mn + lo * bin;
      zHi[zN]  = mn + (hi + 1) * bin;
      zPct[zN] = sum / total * 100.0;
      zN = m;
      i = hi;
   }
   // dibujar
   datetime t1 = r[0].time;
   datetime t2 = TimeCurrent() + PeriodSeconds() * 30;
   for(int z = 0; z < zN; z++)
   {
      string nm = InpPrefix + "Z" + IntegerToString(z);
      ObjectCreate(0, nm, OBJ_RECTANGLE, 0, t1, zHi[z], t2, zLo[z]);
      ObjectSetInteger(0, nm, OBJPROP_COLOR, InpHvnColor);
      ObjectSetInteger(0, nm, OBJPROP_FILL, true);
      ObjectSetInteger(0, nm, OBJPROP_BACK, true);
      ObjectSetInteger(0, nm, OBJPROP_SELECTABLE, false);
      string tx = InpPrefix + "T" + IntegerToString(z);
      ObjectCreate(0, tx, OBJ_TEXT, 0, t2, zHi[z]);
      ObjectSetString(0, tx, OBJPROP_TEXT, "HVN " + DoubleToString(zPct[z], 1) + "%");
      ObjectSetInteger(0, tx, OBJPROP_COLOR, InpHvnColor);
      ObjectSetInteger(0, tx, OBJPROP_FONTSIZE, 8);
      ObjectSetInteger(0, tx, OBJPROP_ANCHOR, ANCHOR_RIGHT_LOWER);
      ObjectSetInteger(0, tx, OBJPROP_SELECTABLE, false);
   }
}
//+------------------------------------------------------------------+
int OnCalculate(const int rates_total, const int prev_calculated,
                const datetime &time[], const double &open[], const double &high[],
                const double &low[], const double &close[], const long &tick_volume[],
                const long &volume[], const int &spread[])
{
   if(rates_total < 50) return 0;

   if(time[rates_total-1] != lastBarTime || prev_calculated == 0)
   {
      lastBarTime = time[rates_total-1];
      BuildProfile();
   }

   int first = MathMax(30, rates_total - InpMaxBars);
   int start = (prev_calculated == 0) ? first : MathMax(first, prev_calculated - 2);
   if(prev_calculated == 0)
      for(int i = 0; i < rates_total; i++) { BufBuy[i] = EMPTY_VALUE; BufSell[i] = EMPTY_VALUE; }

   // solo barras cerradas
   for(int i = start; i < rates_total - 1; i++)
   {
      BufBuy[i] = EMPTY_VALUE; BufSell[i] = EMPTY_VALUE;
      if(zN == 0) continue;

      double atr = 0, vma = 0;
      for(int k = 1; k <= 14; k++)
      {
         double tr = MathMax(high[i-k], close[i-k-1]) - MathMin(low[i-k], close[i-k-1]);
         atr += tr;
      }
      atr /= 14.0;
      for(int k = 1; k <= 20; k++) vma += (double)tick_volume[i-k];
      vma /= 20.0;
      if(atr <= 0) continue;

      double rng = high[i] - low[i];
      if(rng <= 0 || rng > InpAbsRangeATR * atr) continue;
      if(InpUseVolume && (double)tick_volume[i] < InpAbsVolMult * vma) continue;

      double tol = InpTolATR * atr;
      double lowWick  = MathMin(open[i], close[i]) - low[i];
      double highWick = high[i] - MathMax(open[i], close[i]);

      for(int z = 0; z < zN; z++)
      {
         // soporte: el mínimo toca la zona y cierra con rechazo alcista
         if(low[i] <= zHi[z] + tol && low[i] >= zLo[z] - tol &&
            lowWick >= InpWickRatio * rng && close[i] > open[i] - 0.0)
         {
            BufBuy[i] = low[i] - atr * 0.3;
            if(InpAlerts && i == rates_total - 2 && time[i] != lastAlert)
            {
               lastAlert = time[i];
               double tp = 0;
               for(int q = 0; q < zN; q++)
                  if(zLo[q] > close[i] && (tp == 0 || zLo[q] < tp)) tp = zLo[q];
               Alert(_Symbol, " ABSORCION ALCISTA en HVN ", DoubleToString(zLo[z], _Digits), "-",
                     DoubleToString(zHi[z], _Digits), " | SL ref ",
                     DoubleToString(zLo[z] - InpSLATR * atr, _Digits),
                     " | TP ref ", (tp > 0 ? DoubleToString(tp, _Digits) : "n/d"));
            }
            break;
         }
         // resistencia: el máximo toca la zona y cierra con rechazo bajista
         if(high[i] >= zLo[z] - tol && high[i] <= zHi[z] + tol &&
            highWick >= InpWickRatio * rng && close[i] < open[i] + 0.0)
         {
            BufSell[i] = high[i] + atr * 0.3;
            if(InpAlerts && i == rates_total - 2 && time[i] != lastAlert)
            {
               lastAlert = time[i];
               double tp = 0;
               for(int q = 0; q < zN; q++)
                  if(zHi[q] < close[i] && (tp == 0 || zHi[q] > tp)) tp = zHi[q];
               Alert(_Symbol, " ABSORCION BAJISTA en HVN ", DoubleToString(zLo[z], _Digits), "-",
                     DoubleToString(zHi[z], _Digits), " | SL ref ",
                     DoubleToString(zHi[z] + InpSLATR * atr, _Digits),
                     " | TP ref ", (tp > 0 ? DoubleToString(tp, _Digits) : "n/d"));
            }
            break;
         }
      }
   }
   return rates_total;
}
//+------------------------------------------------------------------+
