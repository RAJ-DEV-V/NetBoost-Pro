import React, { useState } from 'react';
import {
  Wifi,
  Signal,
  Radio,
  Zap,
  Battery,
  ShieldCheck,
  CheckCircle2,
  AlertCircle,
  Sliders,
  Sparkles,
  Power,
  RefreshCw,
} from 'lucide-react';
import type { WifiDetails, OptimizationResult, AdapterDriverState } from '../../types';

interface WifiTabProps {
  wifiDetails: WifiDetails | null;
  driverState: AdapterDriverState | null;
  onSetPowerProfile: (profile: 'HighPerformance' | 'Balanced') => Promise<OptimizationResult>;
  onChangeProperty: (adapterName: string, keyword: string, displayValue: string) => Promise<OptimizationResult>;
  onTogglePowerOff: (adapterName: string, allowPowerOff: boolean) => Promise<OptimizationResult>;
  onOptimizeAdapter: (adapterName: string) => Promise<OptimizationResult[]>;
  onRefreshDriverState: () => void;
  isApplying: boolean;
}

export const WifiTab: React.FC<WifiTabProps> = ({
  wifiDetails,
  driverState,
  onSetPowerProfile,
  onChangeProperty,
  onTogglePowerOff,
  onOptimizeAdapter,
  onRefreshDriverState,
  isApplying,
}) => {
  const [lastResult, setLastResult] = useState<OptimizationResult | null>(null);
  const [batchResults, setBatchResults] = useState<OptimizationResult[] | null>(null);
  const [updatingKeyword, setUpdatingKeyword] = useState<string | null>(null);

  const handleProfileChange = async (profile: 'HighPerformance' | 'Balanced') => {
    const res = await onSetPowerProfile(profile);
    setLastResult(res);
  };

  const handlePropertyUpdate = async (keyword: string, value: string) => {
    if (!driverState) return;
    setUpdatingKeyword(keyword);
    try {
      const res = await onChangeProperty(driverState.adapterName, keyword, value);
      setLastResult(res);
    } finally {
      setUpdatingKeyword(null);
    }
  };

  const handlePowerOffToggle = async () => {
    if (!driverState) return;
    setUpdatingKeyword('power_mgmt');
    try {
      const res = await onTogglePowerOff(driverState.adapterName, !driverState.allowPowerOff);
      setLastResult(res);
    } finally {
      setUpdatingKeyword(null);
    }
  };

  const handleBatchOptimize = async () => {
    if (!driverState) return;
    setUpdatingKeyword('batch_all');
    setBatchResults(null);
    try {
      const res = await onOptimizeAdapter(driverState.adapterName);
      setBatchResults(res);
    } finally {
      setUpdatingKeyword(null);
    }
  };

  const signal = wifiDetails?.signalPercent ?? 0;
  const getSignalColor = () => {
    if (signal >= 70) return 'text-neon-green';
    if (signal >= 50) return 'text-neon-cyan';
    if (signal >= 35) return 'text-neon-amber';
    return 'text-neon-red';
  };

  const busy = isApplying || updatingKeyword !== null;

  return (
    <div className="space-y-6 animate-fadeIn pb-12">
      {/* Top Overview Banner */}
      <div className="rounded-2xl bg-charcoal-900 border border-charcoal-800 p-6 flex flex-col md:flex-row items-start md:items-center justify-between gap-4">
        <div>
          <div className="inline-flex items-center space-x-2 px-3 py-1 rounded-full bg-neon-cyan/10 border border-neon-cyan/20 text-neon-cyan text-xs font-semibold mb-2">
            <Radio className="w-3.5 h-3.5" />
            <span>Universal Hardware & Driver Control</span>
          </div>
          <h2 className="text-2xl font-bold text-white tracking-tight">
            Wi-Fi & NIC Driver Optimizer
          </h2>
          <p className="text-slate-400 text-sm mt-1 max-w-xl">
            Live inspection and real-time tuning of {driverState?.adapterDescription || wifiDetails?.adapterDescription || 'your network adapter'} driver properties, MIMO power saving, channel width, and power policy.
          </p>
        </div>

        <div className="flex items-center space-x-3 shrink-0">
          <button
            onClick={onRefreshDriverState}
            disabled={busy}
            className="px-4 py-2.5 rounded-xl bg-charcoal-800 hover:bg-charcoal-700 text-slate-200 text-xs font-semibold border border-charcoal-700 flex items-center space-x-2 transition-all active:scale-95 disabled:opacity-50"
          >
            <RefreshCw className={`w-3.5 h-3.5 text-neon-blue ${busy ? 'animate-spin' : ''}`} />
            <span>Re-read Driver</span>
          </button>
          <button
            onClick={handleBatchOptimize}
            disabled={busy || !driverState}
            className="px-5 py-2.5 rounded-xl bg-gradient-to-r from-neon-blue to-neon-cyan text-charcoal-950 font-black text-xs shadow-glow-blue flex items-center space-x-2 transition-all active:scale-95 disabled:opacity-50"
          >
            <Sparkles className={`w-4 h-4 ${updatingKeyword === 'batch_all' ? 'animate-spin' : ''}`} />
            <span>{updatingKeyword === 'batch_all' ? 'Tuning Adapter...' : 'Optimize NIC for Max Speed'}</span>
          </button>
        </div>
      </div>

      {/* Real Hardware & Radio Spec Cards */}
      <div className="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-4 font-mono">
        {/* Signal Strength & RSSI */}
        <div className="glass-panel rounded-2xl p-5">
          <div className="flex items-center justify-between text-xs text-slate-400 font-sans mb-2">
            <span>Signal Strength</span>
            <Signal className={`w-4 h-4 ${getSignalColor()}`} />
          </div>
          <div className="flex items-baseline space-x-2">
            <span className={`text-3xl font-black ${getSignalColor()}`}>{signal}%</span>
            <span className="text-xs text-slate-400 font-sans">
              ({wifiDetails?.rssiDbm ?? -100} dBm)
            </span>
          </div>
          <div className="w-full bg-charcoal-800 h-2 rounded-full mt-3 overflow-hidden">
            <div
              className="bg-gradient-to-r from-neon-cyan to-neon-green h-full rounded-full transition-all duration-500"
              style={{ width: `${signal}%` }}
            />
          </div>
        </div>

        {/* Radio Standard */}
        <div className="glass-panel rounded-2xl p-5">
          <div className="flex items-center justify-between text-xs text-slate-400 font-sans mb-2">
            <span>Wi-Fi Generation</span>
            <Wifi className="w-4 h-4 text-neon-blue" />
          </div>
          <div className="text-2xl font-bold text-white tracking-tight">
            {wifiDetails?.wifiStandard || 'Wi-Fi'}
          </div>
          <div className="text-xs text-slate-400 font-sans mt-2">
            Radio Type: <strong className="text-neon-cyan">{wifiDetails?.radioType || '-'}</strong>
          </div>
        </div>

        {/* Frequency Band & Channel */}
        <div className="glass-panel rounded-2xl p-5">
          <div className="flex items-center justify-between text-xs text-slate-400 font-sans mb-2">
            <span>Frequency & Channel</span>
            <Radio className="w-4 h-4 text-neon-purple" />
          </div>
          <div className="text-2xl font-bold text-white tracking-tight">
            {wifiDetails?.band || '-'}
          </div>
          <div className="text-xs text-slate-400 font-sans mt-2">
            Primary Channel: <strong className="text-neon-purple">{wifiDetails?.channel || '-'}</strong>
          </div>
        </div>

        {/* Negotiated Link Rates */}
        <div className="glass-panel rounded-2xl p-5">
          <div className="flex items-center justify-between text-xs text-slate-400 font-sans mb-2">
            <span>Physical PHY Rates</span>
            <Zap className="w-4 h-4 text-neon-green" />
          </div>
          <div className="text-base font-bold text-white space-y-1">
            <div className="flex justify-between">
              <span className="text-xs text-slate-400 font-sans">Rx Rate:</span>
              <span className="text-neon-blue">{wifiDetails?.receiveRateMbps ?? 0} Mbps</span>
            </div>
            <div className="flex justify-between">
              <span className="text-xs text-slate-400 font-sans">Tx Rate:</span>
              <span className="text-neon-purple">{wifiDetails?.transmitRateMbps ?? 0} Mbps</span>
            </div>
          </div>
        </div>
      </div>

      {/* Action / Batch Results Banners */}
      {lastResult && (
        <div
          className={`p-3.5 rounded-xl border flex items-center space-x-2 text-xs ${
            lastResult.success
              ? 'bg-charcoal-850 border-neon-green/40 text-neon-green'
              : 'bg-charcoal-850 border-neon-red/40 text-neon-red'
          }`}
        >
          {lastResult.success ? <CheckCircle2 className="w-4 h-4 shrink-0" /> : <AlertCircle className="w-4 h-4 shrink-0" />}
          <span>{lastResult.message}</span>
        </div>
      )}

      {Array.isArray(batchResults) && batchResults.length > 0 && (
        <div className="glass-panel rounded-2xl p-5 border border-neon-green/40 space-y-3">
          <div className="font-bold text-sm text-white flex items-center space-x-2">
            <CheckCircle2 className="w-4 h-4 text-neon-green" />
            <span>Adapter Hardware Optimization Results ({batchResults.filter((r) => r.success).length}/{batchResults.length} Verified)</span>
          </div>
          <div className="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-2.5 text-xs">
            {batchResults.map((r, idx) => (
              <div
                key={idx}
                className={`p-3 rounded-xl bg-charcoal-900 border ${
                  r.success ? 'border-charcoal-800' : 'border-neon-red/50'
                }`}
              >
                <div className={`font-bold ${r.success ? 'text-neon-green' : 'text-neon-red'}`}>{r.title}</div>
                <div className="text-slate-400 text-[11px] mt-0.5">{r.message}</div>
              </div>
            ))}
          </div>
        </div>
      )}

      {/* Adapter Driver Advanced Properties Editor (Live Device Manager Advanced Tab) */}
      <div className="glass-panel rounded-2xl p-6 space-y-5">
        <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4 pb-4 border-b border-charcoal-800">
          <div>
            <h3 className="font-bold text-white text-lg flex items-center space-x-2">
              <Sliders className="w-5 h-5 text-neon-cyan" />
              <span>Adapter Advanced Driver Properties ({driverState?.adapterName || 'Wi-Fi'})</span>
            </h3>
            <p className="text-xs text-slate-400 mt-1">
              Directly reads and modifies Windows Device Manager Advanced Properties & Power Management for {driverState?.adapterDescription || 'your adapter'}.
            </p>
          </div>

          {/* Windows Power Management Tab Setting: Allow computer to turn off this device */}
          {driverState && Array.isArray(driverState.properties) && (
            <button
              onClick={handlePowerOffToggle}
              disabled={busy}
              className={`px-4 py-2 rounded-xl border text-xs font-semibold flex items-center space-x-2 transition-all shrink-0 ${
                !driverState.allowPowerOff
                  ? 'bg-neon-green/15 border-neon-green/40 text-neon-green'
                  : 'bg-charcoal-850 border-neon-amber/40 text-neon-amber hover:bg-charcoal-800'
              }`}
            >
              <Power className="w-3.5 h-3.5" />
              <span>
                {driverState.allowPowerOff
                  ? 'OS Power-Off Sleep: ALLOWED (Click to Disable)'
                  : 'OS Power-Off Sleep: DISABLED (Optimal)'}
              </span>
            </button>
          )}
        </div>

        {driverState && Array.isArray(driverState.properties) && driverState.properties.length > 0 ? (
          <div className="grid grid-cols-1 lg:grid-cols-2 gap-3.5">
            {driverState.properties.map((prop) => {
              const validList = Array.isArray(prop.validValues)
                ? prop.validValues
                : typeof prop.validValues === 'string' && prop.validValues
                ? [prop.validValues]
                : [prop.displayValue];
              const hasRec = Boolean(prop.recommendedValue);
              const isOptimal = hasRec && prop.displayValue === prop.recommendedValue;
              const isRowBusy = updatingKeyword === prop.registryKeyword;

              return (
                <div
                  key={prop.registryKeyword}
                  className={`p-4 rounded-xl border transition-all flex flex-col justify-between gap-3 ${
                    hasRec && !isOptimal
                      ? 'bg-charcoal-850/90 border-neon-blue/35'
                      : 'bg-charcoal-900/70 border-charcoal-800'
                  }`}
                >
                  <div className="flex items-start justify-between gap-3">
                    <div>
                      <div className="flex items-center space-x-2">
                        <span className="font-bold text-sm text-white">{prop.displayName}</span>
                        {hasRec && (
                          <span
                            className={`text-[10px] font-bold uppercase px-2 py-0.5 rounded-full ${
                              isOptimal
                                ? 'bg-neon-green/15 text-neon-green'
                                : 'bg-neon-blue/15 text-neon-blue'
                            }`}
                          >
                            {isOptimal ? 'Optimal' : `Rec: ${prop.recommendedValue}`}
                          </span>
                        )}
                      </div>
                      {prop.benefit && (
                        <p className="text-[11px] text-slate-400 mt-1">{prop.benefit}</p>
                      )}
                    </div>
                  </div>

                  <div className="flex items-center justify-between gap-2 pt-2 border-t border-charcoal-800/80">
                    <select
                      value={prop.displayValue}
                      disabled={busy}
                      onChange={(e) => handlePropertyUpdate(prop.registryKeyword, e.target.value)}
                      className="flex-1 bg-charcoal-850 border border-charcoal-700 text-white text-xs font-mono px-3 py-1.5 rounded-lg focus:outline-none focus:border-neon-blue disabled:opacity-50"
                    >
                      {validList.map((v) => (
                        <option key={v} value={v}>
                          {v}
                        </option>
                      ))}
                    </select>

                    {hasRec && !isOptimal && (
                      <button
                        disabled={busy}
                        onClick={() => handlePropertyUpdate(prop.registryKeyword, prop.recommendedValue!)}
                        className="px-3 py-1.5 rounded-lg bg-neon-blue hover:bg-neon-cyan text-charcoal-950 font-bold text-xs shrink-0 transition-all disabled:opacity-50"
                      >
                        {isRowBusy ? 'Applying...' : 'Apply Optimal'}
                      </button>
                    )}
                  </div>
                </div>
              );
            })}
          </div>
        ) : (
          <div className="p-6 rounded-xl bg-charcoal-900/60 border border-charcoal-800 text-xs text-slate-400 text-center">
            {driverState && Array.isArray(driverState.properties)
              ? 'No configurable advanced driver properties reported by this network adapter.'
              : 'Connecting to v2.0.0 Windows adapter driver interface... (If you launched an older background instance, run the latest NetBoostPro.exe)'}
          </div>
        )}
      </div>

      {/* Adapter Power Profile Management */}
      <div className="glass-panel rounded-2xl p-6 space-y-5">
        <div>
          <h3 className="font-bold text-white text-lg flex items-center space-x-2">
            <Zap className="w-5 h-5 text-neon-blue" />
            <span>Windows Power Scheme Wireless Policy</span>
          </h3>
          <p className="text-xs text-slate-400 mt-1 max-w-2xl">
            Controls Windows Power Plan AC/DC wireless adapter sleep policy via <code className="text-neon-cyan">powercfg</code> and NIC PnP power-off capabilities.
          </p>
        </div>

        <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
          {/* Option A: Maximum Performance */}
          <div
            onClick={() => !busy && handleProfileChange('HighPerformance')}
            className={`cursor-pointer p-5 rounded-2xl border transition-all ${
              wifiDetails?.powerProfile === 'HighPerformance'
                ? 'bg-charcoal-850 border-neon-blue shadow-glow-blue'
                : 'bg-charcoal-900/60 border-charcoal-800 hover:border-charcoal-700'
            }`}
          >
            <div className="flex items-center justify-between mb-2">
              <div className="flex items-center space-x-2">
                <Zap className="w-5 h-5 text-neon-blue" />
                <span className="font-bold text-white text-base">Maximum Performance Mode</span>
              </div>
              {wifiDetails?.powerProfile === 'HighPerformance' && (
                <span className="text-[10px] uppercase font-bold px-2.5 py-0.5 rounded-full bg-neon-blue/20 text-neon-blue">
                  Active
                </span>
              )}
            </div>
            <p className="text-xs text-slate-400 leading-relaxed">
              Sets AC & DC Wireless Adapter Setting to 0 (Maximum Performance) and disables NIC power-off sleep.
            </p>
            <div className="mt-4 flex items-center justify-between text-xs">
              <span className="text-neon-green font-semibold">Recommended for Speed & Gaming</span>
              <button
                disabled={busy}
                className="px-3 py-1.5 rounded-lg bg-neon-blue text-charcoal-950 font-bold hover:bg-neon-cyan transition-all text-xs"
              >
                Apply
              </button>
            </div>
          </div>

          {/* Option B: Balanced Mode */}
          <div
            onClick={() => !busy && handleProfileChange('Balanced')}
            className={`cursor-pointer p-5 rounded-2xl border transition-all ${
              wifiDetails?.powerProfile === 'Balanced'
                ? 'bg-charcoal-850 border-neon-purple shadow-glow-purple'
                : 'bg-charcoal-900/60 border-charcoal-800 hover:border-charcoal-700'
            }`}
          >
            <div className="flex items-center justify-between mb-2">
              <div className="flex items-center space-x-2">
                <Battery className="w-5 h-5 text-neon-purple" />
                <span className="font-bold text-white text-base">Balanced Power Mode</span>
              </div>
              {wifiDetails?.powerProfile === 'Balanced' && (
                <span className="text-[10px] uppercase font-bold px-2.5 py-0.5 rounded-full bg-neon-purple/20 text-neon-purple">
                  Active
                </span>
              )}
            </div>
            <p className="text-xs text-slate-400 leading-relaxed">
              Standard Windows policy. Sets wireless power saving index back to 2 (Medium Power Saving).
            </p>
            <div className="mt-4 flex items-center justify-between text-xs">
              <span className="text-slate-400">Windows Factory Default</span>
              <button
                disabled={busy}
                className="px-3 py-1.5 rounded-lg bg-charcoal-700 hover:bg-charcoal-600 text-white font-bold transition-all text-xs"
              >
                Restore
              </button>
            </div>
          </div>
        </div>
      </div>

      {/* Safety Note on Driver Properties */}
      <div className="p-4 rounded-xl bg-charcoal-900 border border-charcoal-800 flex items-start space-x-3 text-xs text-slate-400">
        <ShieldCheck className="w-4 h-4 text-neon-blue mt-0.5 shrink-0" />
        <div>
          <strong className="text-slate-200">Hardware Safety & Rollback Guarantee:</strong> Every property dropdown only exposes values verified as valid by your adapter driver. Prior values are automatically captured in your snapshot history before applying.
        </div>
      </div>
    </div>
  );
};
