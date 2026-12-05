import React, { Component, useState, useEffect, useCallback, type ReactNode } from 'react';
import { Sidebar, type TabId } from './components/layout/Sidebar';
import { Header } from './components/layout/Header';
import { DashboardTab } from './components/dashboard/DashboardTab';
import { OptimizerTab } from './components/optimizer/OptimizerTab';
import { MonitorTab, type SpeedHistoryPoint } from './components/monitor/MonitorTab';
import { WifiTab } from './components/wifi/WifiTab';
import { SteamTab } from './components/steam/SteamTab';
import { ProcessesTab } from './components/processes/ProcessesTab';
import { DnsTab } from './components/dns/DnsTab';
import { DiagnosticsTab } from './components/diagnostics/DiagnosticsTab';
import { HistoryTab } from './components/history/HistoryTab';
import { SettingsTab } from './components/settings/SettingsTab';
import { IPC } from './services/ipc';
import type {
  SystemSpecs,
  RealtimeMetrics,
  NetworkAdapterInfo,
  OptimizationItem,
  WifiDetails,
  SteamInfo,
  ProcessNetworkItem,
  DnsConfig,
  DiagnosticTestItem,
  BackupRecord,
  AdapterDriverState,
} from './types';

class TabErrorBoundary extends Component<
  { children: ReactNode; onReset?: () => void },
  { hasError: boolean; errorMsg: string }
> {
  constructor(props: { children: ReactNode; onReset?: () => void }) {
    super(props);
    this.state = { hasError: false, errorMsg: '' };
  }
  static getDerivedStateFromError(error: Error) {
    return { hasError: true, errorMsg: error?.message || 'Unexpected rendering error' };
  }
  render() {
    if (this.state.hasError) {
      return (
        <div className="glass-panel rounded-2xl p-6 border border-neon-red/40 space-y-3 text-sm">
          <div className="font-bold text-neon-red">Panel Recoverable Error</div>
          <p className="text-slate-300 text-xs font-mono">{this.state.errorMsg}</p>
          <button
            onClick={() => {
              this.setState({ hasError: false, errorMsg: '' });
              this.props.onReset?.();
            }}
            className="px-4 py-2 rounded-xl bg-neon-blue text-charcoal-950 font-bold text-xs"
          >
            Reload View
          </button>
        </div>
      );
    }
    return this.props.children;
  }
}

export function App() {
  const [currentTab, setCurrentTab] = useState<TabId>('dashboard');
  const [theme, setTheme] = useState<'dark' | 'light'>('dark');
  const [speedUnit, setSpeedUnit] = useState<'Mbps' | 'MBps'>('Mbps');
  const [refreshRate, setRefreshRate] = useState<number>(1000);
  const [isRefreshing, setIsRefreshing] = useState<boolean>(false);
  const [isOptimizing, setIsOptimizing] = useState<boolean>(false);
  const [isRunningTests, setIsRunningTests] = useState<boolean>(false);

  // Core Data States
  const [systemSpecs, setSystemSpecs] = useState<SystemSpecs | null>(null);
  const [metrics, setMetrics] = useState<RealtimeMetrics | null>(null);
  const [adapters, setAdapters] = useState<NetworkAdapterInfo[]>([]);
  const [wifiDetails, setWifiDetails] = useState<WifiDetails | null>(null);
  const [adapterDriverState, setAdapterDriverState] = useState<AdapterDriverState | null>(null);
  const [steamInfo, setSteamInfo] = useState<SteamInfo | null>(null);
  const [processes, setProcesses] = useState<ProcessNetworkItem[]>([]);
  const [dnsConfig, setDnsConfig] = useState<DnsConfig | null>(null);
  const [diagnostics, setDiagnostics] = useState<DiagnosticTestItem[]>([]);
  const [history, setHistory] = useState<BackupRecord[]>([]);
  const [optimizationItems, setOptimizationItems] = useState<OptimizationItem[]>([]);

  // Real-time Speed History (starts with clean zeroed baseline and populates from live Windows counters)
  const [speedHistory, setSpeedHistory] = useState<SpeedHistoryPoint[]>([]);

  // Apply dark/light theme to HTML root
  useEffect(() => {
    if (theme === 'dark') {
      document.documentElement.classList.add('dark');
    } else {
      document.documentElement.classList.remove('dark');
    }
  }, [theme]);

  // Initial Data Fetch (staged cleanly so single-threaded local agent never queues up)
  const loadInitialData = useCallback(async () => {
    setIsRefreshing(true);
    try {
      const specs = await IPC.getSystemSpecs();
      if (specs && (specs.agentVersion || !systemSpecs?.agentVersion)) {
        setSystemSpecs(specs);
      }

      const adaps = await IPC.getNetworkAdapters();
      if (adaps && adaps.length > 0) setAdapters(adaps);

      const items = await IPC.getOptimizationItems();
      if (items && items.length > 0) setOptimizationItems(items);

      const dns = await IPC.getDnsConfig();
      if (dns) setDnsConfig(dns);

      const hist = await IPC.getOptimizationHistory();
      if (Array.isArray(hist)) setHistory(hist);

      const wifi = await IPC.getWifiDetails();
      if (wifi) setWifiDetails(wifi);

      const driver = await IPC.getAdapterDriverState();
      if (driver && Array.isArray(driver.properties)) setAdapterDriverState(driver);

      const steam = await IPC.detectSteam();
      if (steam) setSteamInfo(steam);

      const procs = await IPC.getNetworkProcesses();
      if (Array.isArray(procs)) setProcesses(procs);

      const diag = await IPC.runDiagnostics();
      if (Array.isArray(diag) && diag.length > 0) setDiagnostics(diag);
    } catch (err) {
      console.warn('Initial data load error:', err);
    } finally {
      setIsRefreshing(false);
    }
  }, []);

  useEffect(() => {
    loadInitialData();
  }, [loadInitialData]);

  // Polling for live throughput and network metrics
  useEffect(() => {
    const interval = setInterval(async () => {
      try {
        const live = await IPC.getRealtimeMetrics();
        if (live) {
          setMetrics(live);

          const timeStr = new Date(live.timestamp || Date.now()).toTimeString().split(' ')[0];
          setSpeedHistory((prev) => {
            const next = [
              ...prev,
              {
                timeStr,
                downloadMbps: live.downloadSpeedMbps,
                uploadMbps: live.uploadSpeedMbps,
              },
            ];
            return next.slice(-30);
          });
        }
      } catch (err) {
        // Handled gracefully
      }
    }, refreshRate);

    return () => clearInterval(interval);
  }, [refreshRate]);

  // Tab Action Handlers
  const handleQuickOptimize = async () => {
    setIsOptimizing(true);
    try {
      await IPC.applyOptimizationProfile('safe');
      await loadInitialData();
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleApplyProfile = async (profile: 'safe' | 'aggressive') => {
    setIsOptimizing(true);
    try {
      const results = await IPC.applyOptimizationProfile(profile);
      await loadInitialData();
      return results;
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleApplyCustom = async (itemIds: string[]) => {
    setIsOptimizing(true);
    try {
      const results = await IPC.applyCustomOptimizations(itemIds);
      await loadInitialData();
      return results;
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleRollback = async (backupId: string) => {
    setIsOptimizing(true);
    try {
      const res = await IPC.rollbackOptimization(backupId);
      await loadInitialData();
      return res;
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleElevate = async () => {
    await IPC.elevateAgent();
    setTimeout(() => {
      loadInitialData();
    }, 1500);
  };

  const handleSetWifiPowerProfile = async (profile: 'HighPerformance' | 'Balanced') => {
    setIsOptimizing(true);
    try {
      const res = await IPC.setWifiPowerProfile(profile);
      const [wifi, driver, hist] = await Promise.all([
        IPC.getWifiDetails(),
        IPC.getAdapterDriverState(),
        IPC.getOptimizationHistory(),
      ]);
      if (wifi) setWifiDetails(wifi);
      if (driver && Array.isArray(driver.properties)) setAdapterDriverState(driver);
      if (Array.isArray(hist)) setHistory(hist);
      return res;
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleChangeAdapterProp = async (adapterName: string, keyword: string, displayValue: string) => {
    setIsOptimizing(true);
    try {
      const res = await IPC.setAdapterAdvancedProperty(adapterName, keyword, displayValue);
      const [driver, hist] = await Promise.all([
        IPC.getAdapterDriverState(adapterName),
        IPC.getOptimizationHistory(),
      ]);
      if (driver && Array.isArray(driver.properties)) setAdapterDriverState(driver);
      if (Array.isArray(hist)) setHistory(hist);
      return res;
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleTogglePowerOff = async (adapterName: string, allowPowerOff: boolean) => {
    setIsOptimizing(true);
    try {
      const res = await IPC.setAdapterPowerManagement(adapterName, allowPowerOff);
      const [driver, hist] = await Promise.all([
        IPC.getAdapterDriverState(adapterName),
        IPC.getOptimizationHistory(),
      ]);
      if (driver && Array.isArray(driver.properties)) setAdapterDriverState(driver);
      if (Array.isArray(hist)) setHistory(hist);
      return res;
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleOptimizeAdapter = async (adapterName: string) => {
    setIsOptimizing(true);
    try {
      const results = await IPC.optimizeAdapterForSpeed(adapterName);
      await loadInitialData();
      return results;
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleToggleSteamDownloadMode = async (enable: boolean) => {
    setIsOptimizing(true);
    try {
      const res = await IPC.toggleSteamDownloadMode(enable);
      const [steam, wifi, hist] = await Promise.all([
        IPC.getSteamMetrics(),
        IPC.getWifiDetails(),
        IPC.getOptimizationHistory(),
      ]);
      if (steam) setSteamInfo(steam);
      if (wifi) setWifiDetails(wifi);
      if (hist) setHistory(hist);
      return res;
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleRunDiagnostics = async () => {
    setIsRunningTests(true);
    try {
      const res = await IPC.runDiagnostics();
      if (res) setDiagnostics(res);
      return res;
    } finally {
      setIsRunningTests(false);
    }
  };

  const handleApplyDns = async (presetId: string, ipv4: string[], ipv6?: string[]) => {
    setIsOptimizing(true);
    try {
      const adapter = activeAdapter?.name || 'Wi-Fi';
      const res = await IPC.applyDnsPreset(adapter, presetId, ipv4, ipv6);
      const updatedDns = await IPC.getDnsConfig(adapter);
      if (updatedDns) {
        setDnsConfig(updatedDns);
      }
      return res;
    } finally {
      setIsOptimizing(false);
    }
  };

  const handleRestoreDhcp = async () => {
    setIsOptimizing(true);
    try {
      const adapter = activeAdapter?.name || 'Wi-Fi';
      const res = await IPC.restoreDnsDhcp(adapter);
      const updatedDns = await IPC.getDnsConfig(adapter);
      if (updatedDns) {
        setDnsConfig(updatedDns);
      }
      return res;
    } finally {
      setIsOptimizing(false);
    }
  };

  const activeAdapter = adapters.find((a) => a.status === 'Up') || adapters[0] || null;

  return (
    <div className="flex h-screen w-screen overflow-hidden bg-charcoal-950 font-sans text-slate-100">
      {/* 10-Tab Navigation Sidebar */}
      <Sidebar
        currentTab={currentTab}
        onSelectTab={setCurrentTab}
        isAdmin={systemSpecs?.isAdmin || false}
      />

      {/* Main App Content Area */}
      <div className="flex-1 flex flex-col h-screen overflow-hidden">
        {/* Top Hardware & Status Header */}
        <Header
          systemSpecs={systemSpecs}
          metrics={metrics}
          onRefresh={loadInitialData}
          onElevate={handleElevate}
          isRefreshing={isRefreshing}
          theme={theme}
          onToggleTheme={() => setTheme(theme === 'dark' ? 'light' : 'dark')}
        />

        {/* Dynamic Tab Body with Scroll & ErrorBoundary */}
        <main className="flex-1 overflow-y-auto px-6 py-6">
          <TabErrorBoundary key={currentTab} onReset={loadInitialData}>
          {currentTab === 'dashboard' && (
            <DashboardTab
              systemSpecs={systemSpecs}
              metrics={metrics}
              adapters={adapters}
              history={history}
              onNavigate={setCurrentTab}
              onQuickOptimize={handleQuickOptimize}
              isOptimizing={isOptimizing}
            />
          )}

          {currentTab === 'optimizer' && (
            <OptimizerTab
              items={optimizationItems}
              history={history}
              onApplyProfile={handleApplyProfile}
              onApplyCustom={handleApplyCustom}
              onRollback={handleRollback}
              isApplying={isOptimizing}
            />
          )}

          {currentTab === 'monitor' && (
            <MonitorTab
              metrics={metrics}
              speedHistory={speedHistory}
              activeAdapter={activeAdapter}
              onTestPing={(host, count) => IPC.testLatency(host, count)}
              isPinging={false}
            />
          )}

          {currentTab === 'wifi' && (
            <WifiTab
              wifiDetails={wifiDetails}
              driverState={adapterDriverState}
              onSetPowerProfile={handleSetWifiPowerProfile}
              onChangeProperty={handleChangeAdapterProp}
              onTogglePowerOff={handleTogglePowerOff}
              onOptimizeAdapter={handleOptimizeAdapter}
              onRefreshDriverState={async () => {
                const d = await IPC.getAdapterDriverState();
                if (d) setAdapterDriverState(d);
              }}
              isApplying={isOptimizing}
            />
          )}

          {currentTab === 'steam' && (
            <SteamTab
              steamInfo={steamInfo}
              onToggleDownloadMode={handleToggleSteamDownloadMode}
              isToggling={isOptimizing}
            />
          )}

          {currentTab === 'processes' && (
            <ProcessesTab
              processes={processes}
              onTerminate={(pid) => IPC.terminateProcess(pid)}
              onRefresh={async () => {
                const p = await IPC.getNetworkProcesses();
                setProcesses(p);
              }}
              isTerminating={false}
            />
          )}

          {currentTab === 'dns' && (
            <DnsTab
              dnsConfig={dnsConfig}
              onBenchmark={() => IPC.benchmarkDns()}
              onApplyDns={handleApplyDns}
              onRestoreDhcp={handleRestoreDhcp}
              isApplying={isOptimizing}
            />
          )}

          {currentTab === 'diagnostics' && (
            <DiagnosticsTab
              diagnostics={diagnostics}
              onRunDiagnostics={handleRunDiagnostics}
              onRunRepair={async (action) => {
                const res = await IPC.runRepair(action);
                await loadInitialData();
                return res;
              }}
              isRunningTests={isRunningTests}
              isRepairing={isOptimizing}
            />
          )}

          {currentTab === 'history' && (
            <HistoryTab
              history={history}
              onRollback={handleRollback}
              onExportReport={() => IPC.exportDiagnosticReport()}
              onCreateRestorePoint={(desc) => IPC.createRestorePoint(desc)}
              isRollingBack={isOptimizing}
            />
          )}

          {currentTab === 'settings' && (
            <SettingsTab
              systemSpecs={systemSpecs}
              theme={theme}
              onToggleTheme={() => setTheme(theme === 'dark' ? 'light' : 'dark')}
              speedUnit={speedUnit}
              onToggleSpeedUnit={setSpeedUnit}
              refreshRate={refreshRate}
              onSetRefreshRate={setRefreshRate}
            />
          )}
          </TabErrorBoundary>
        </main>
      </div>
    </div>
  );
}

export default App;
