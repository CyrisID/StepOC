#Requires -Version 5.1
<#
    ZenStep
    Stresstest, Curve-Optimizer-Automatik und Benchmark für AMD Ryzen.
    Startet einen lokalen Webserver (nur 127.0.0.1), steuert y-cruncher und Prime95
    und setzt die Curve-Optimizer-Werte über ZenStates-Core (ohne zusätzliche .NET-Laufzeit).
#>
[CmdletBinding()]
param(
    [switch]$Fortsetzen,
    [int]$Port = 8495,
    [switch]$KeinBrowser,
    # Aufgabe nach der Windows-Anmeldung: gewähltes Profil anwenden, ohne Server und Oberfläche.
    [switch]$ProfilAnwenden
)

$ErrorActionPreference = 'Stop'
# Versionsnummer: einzige Quelle für Konsole, Oberfläche und Paketname; wird bei jeder Änderung um 0.01 erhöht.
$Script:Version = '0.42'

# ============================================================== Rechte und Einzelinstanz

$identitaet = [Security.Principal.WindowsIdentity]::GetCurrent()
$istAdmin = (New-Object Security.Principal.WindowsPrincipal($identitaet)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $istAdmin) {
    $argumente = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
    if ($Fortsetzen) { $argumente += ' -Fortsetzen' }
    if ($Port -ne 8495) { $argumente += (' -Port ' + $Port) }
    if ($KeinBrowser) { $argumente += ' -KeinBrowser' }
    if ($ProfilAnwenden) { $argumente += ' -ProfilAnwenden' }
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argumente -Verb RunAs
    } catch {
        Write-Host 'ZenStep benötigt Administratorrechte (Zugriff auf die SMU).' -ForegroundColor Red
        Start-Sleep -Seconds 6
    }
    exit
}

if ($ProfilAnwenden) {
    # Profil nach der Anmeldung: nur, wenn ZenStep nicht schon läuft. Die eigene Sperre lässt einen
    # gleichzeitig startenden Server warten, bis das Profil gesetzt ist.
    $Script:ProfilMutex = New-Object System.Threading.Mutex($false, 'Global\ZenStep-Profil')
    $hatProfilMutex = $false
    try { $hatProfilMutex = $Script:ProfilMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $hatProfilMutex = $true }
    if (-not $hatProfilMutex) { exit }
    $serverPruefung = New-Object System.Threading.Mutex($false, 'Global\ZenStep')
    $serverFrei = $false
    try { $serverFrei = $serverPruefung.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $serverFrei = $true }
    if (-not $serverFrei) { exit }
    $serverPruefung.ReleaseMutex()
    $serverPruefung.Dispose()
} else {
    $Script:Mutex = New-Object System.Threading.Mutex($false, 'Global\ZenStep')
    $hatMutex = $false
    try { $hatMutex = $Script:Mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $hatMutex = $true }
    if (-not $hatMutex) {
        $vorhandenerPort = 8495
        try { $vorhandenerPort = [int]((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'daten\server.json') -Raw | ConvertFrom-Json).port) } catch { }
        Write-Host 'ZenStep läuft bereits, die Oberfläche wird geöffnet.' -ForegroundColor Yellow
        if (-not $KeinBrowser) { Start-Process -FilePath 'explorer.exe' -ArgumentList ('http://127.0.0.1:' + $vorhandenerPort + '/') }
        Start-Sleep -Seconds 2
        exit
    }
    # Wird gerade nach der Anmeldung ein Profil angewendet, kurz darauf warten.
    $profilSperre = New-Object System.Threading.Mutex($false, 'Global\ZenStep-Profil')
    try {
        if ($profilSperre.WaitOne(30000)) { $profilSperre.ReleaseMutex() }
    } catch [System.Threading.AbandonedMutexException] {
        try { $profilSperre.ReleaseMutex() } catch { }
    }
    $profilSperre.Dispose()
}

# ============================================================== Pfade

$Script:Basis = $PSScriptRoot
$Script:Pfade = @{}
$Pfade.Ui          = Join-Path $Basis 'ui\index.html'
$Pfade.FernUi      = Join-Path $Basis 'ui\fern.html'
$Pfade.Schriften   = Join-Path $Basis 'ui\fonts'
$Pfade.Daten       = Join-Path $Basis 'daten'
$Pfade.Arbeit      = Join-Path $Pfade.Daten 'arbeit'
$Pfade.Protokolle  = Join-Path $Pfade.Daten 'protokolle'
$Pfade.Einst       = Join-Path $Pfade.Daten 'einstellungen.json'
$Pfade.LaufA       = Join-Path $Pfade.Daten 'lauf-a.json'
$Pfade.LaufB       = Join-Path $Pfade.Daten 'lauf-b.json'
$Pfade.Benchmarks  = Join-Path $Pfade.Daten 'benchmarks.json'
$Pfade.RamTests    = Join-Path $Pfade.Daten 'ramtest.json'
$Pfade.RamLauf     = Join-Path $Pfade.Daten 'ramtest-lauf.json'
$Pfade.Spezifikationen = Join-Path $Basis 'spezifikationen.json'
$Pfade.Server      = Join-Path $Pfade.Daten 'server.json'
$Pfade.KompStatus  = Join-Path $Pfade.Daten 'komponenten-status.json'
$Pfade.InpOutMarke = Join-Path $Pfade.Daten 'inpout-eigen.txt'
$Pfade.InpOutErgebnis = Join-Path $Pfade.Daten 'inpout-ergebnis.json'
$Pfade.Profile     = Join-Path $Pfade.Daten 'profile.json'
$Pfade.ProfilErgebnis = Join-Path $Pfade.Daten 'profil-ergebnis.json'
$Pfade.PboStart    = Join-Path $Pfade.Daten 'pbo-start.json'
$Pfade.Komponenten = Join-Path $Basis 'komponenten'
$Pfade.YcBin       = Join-Path $Pfade.Komponenten 'y-cruncher\Binaries'
$Pfade.P95Dir      = Join-Path $Pfade.Komponenten 'p95'
$Pfade.P95         = Join-Path $Pfade.P95Dir 'prime95.exe'
$Pfade.Zen         = Join-Path $Pfade.Komponenten 'zenstates'
$Pfade.ZenDll      = Join-Path $Pfade.Zen 'ZenStates-Core.dll'
$Pfade.Inpout      = Join-Path $Pfade.Zen 'inpoutx64.dll'
$Pfade.Apic        = Join-Path $Pfade.Komponenten 'APICID.exe'
$Pfade.Installer   = Join-Path $Basis 'Komponenten.ps1'
$Pfade.Werkzeuge   = Join-Path $Basis 'werkzeuge'
$Pfade.RamTestExe  = Join-Path $Pfade.Werkzeuge 'ZenStep-RAM-Test.exe'
$Pfade.CodeTest    = Join-Path $Pfade.Werkzeuge 'ZenStep-Code-Test.exe'
$Pfade.CodeQuelle  = Join-Path $Pfade.Werkzeuge 'codetest\kompilat.c'
$Pfade.Gcc         = Join-Path $Pfade.Werkzeuge 'gcc\cc1.exe'
$Pfade.IntelModul  = Join-Path $Pfade.Werkzeuge 'IntelMSR.bin'
$Pfade.IntelMchbar = Join-Path $Pfade.Werkzeuge 'IntelMCHBAR.bin'
$Pfade.IntelFabric = Join-Path $Pfade.Werkzeuge 'IntelArrowLakeFabricClocks.bin'
$Pfade.IntelWerk   = Join-Path $Pfade.Daten 'intel-werk.json'
$Pfade.MessungExe  = Join-Path $Pfade.Werkzeuge 'ZenStep-Speichermessung.exe'
$Pfade.Fabric      = Join-Path $Pfade.Daten 'fabric.json'
$Pfade.FabricLauf  = Join-Path $Pfade.Daten 'fabric-lauf.json'

foreach ($ordner in @($Pfade.Daten, $Pfade.Arbeit, $Pfade.Protokolle)) {
    if (-not (Test-Path -LiteralPath $ordner)) { New-Item -ItemType Directory -Path $ordner -Force | Out-Null }
}
try { Get-ChildItem -LiteralPath $Basis -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue } catch { }

# ============================================================== Native Hilfen

$nativeQuelle = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class ZenStepNative
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll")]
    static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint length);
    [DllImport("kernel32.dll")]
    static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")]
    static extern uint SetThreadExecutionState(uint flags);
    [DllImport("kernel32.dll")]
    static extern uint SetErrorMode(uint mode);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetStdHandle(int handle);
    [DllImport("kernel32.dll")]
    static extern bool GetConsoleMode(IntPtr handle, out uint mode);
    [DllImport("kernel32.dll")]
    static extern bool SetConsoleMode(IntPtr handle, uint mode);

    delegate bool HandlerRoutine(uint ctrlType);
    [DllImport("kernel32.dll")]
    static extern bool SetConsoleCtrlHandler(HandlerRoutine handler, bool add);

    [StructLayout(LayoutKind.Sequential)]
    struct BasicLimit
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct IoCounters
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedLimit
    {
        public BasicLimit Basic;
        public IoCounters Io;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    static IntPtr job = IntPtr.Zero;
    static HandlerRoutine handler;
    static int[] notfallWerte;
    static int[] notfallIntelLps;
    static int[] notfallIntelTakte;

    // Kindprozesse an ein Job-Objekt binden: endet der Server, beendet Windows auch die Prüfprogramme.
    public static bool Zuweisen(Process prozess)
    {
        try
        {
            if (job == IntPtr.Zero)
            {
                job = CreateJobObject(IntPtr.Zero, null);
                if (job == IntPtr.Zero) return false;
                ExtendedLimit info = new ExtendedLimit();
                info.Basic.LimitFlags = 0x2000;
                int laenge = Marshal.SizeOf(typeof(ExtendedLimit));
                IntPtr zeiger = Marshal.AllocHGlobal(laenge);
                try
                {
                    Marshal.StructureToPtr(info, zeiger, false);
                    SetInformationJobObject(job, 9, zeiger, (uint)laenge);
                }
                finally
                {
                    Marshal.FreeHGlobal(zeiger);
                }
            }
            return AssignProcessToJobObject(job, prozess.Handle);
        }
        catch
        {
            return false;
        }
    }

    // Abstürzende Prüfprogramme sollen sofort enden, statt auf einen Fehlerdialog zu warten (wird vererbt).
    public static void FehlerdialogeAus()
    {
        SetErrorMode(0x0001 | 0x0002);
    }

    // Verhindert Standby, solange ein Test läuft.
    public static void WachHalten(bool an)
    {
        SetThreadExecutionState(an ? 0x80000001u : 0x80000000u);
    }

    // Ohne Schnellbearbeitung hält ein Klick ins Konsolenfenster den Server nicht an.
    public static void QuickEditAus()
    {
        try
        {
            IntPtr h = GetStdHandle(-10);
            uint modus;
            if (GetConsoleMode(h, out modus))
            {
                modus &= ~0x0040u;
                modus |= 0x0080u;
                SetConsoleMode(h, modus);
            }
        }
        catch
        {
        }
    }

    // Wird das Konsolenfenster geschlossen, setzt der Handler die Ausgangswerte direkt über ZenStates-Core zurück.
    public static void NotfallSetzen(int[] werte)
    {
        notfallWerte = werte;
        HandlerAnmelden();
    }

    // Intel: Höchsttakt je Einheit, gesetzt auf dem jeweils ersten logischen Prozessor.
    public static void NotfallIntelSetzen(int[] lps, int[] takte)
    {
        notfallIntelTakte = takte;
        notfallIntelLps = lps;
        HandlerAnmelden();
    }

    static void HandlerAnmelden()
    {
        if (handler == null)
        {
            handler = new HandlerRoutine(Behandeln);
            SetConsoleCtrlHandler(handler, true);
        }
    }

    public static void NotfallLoeschen()
    {
        notfallWerte = null;
        notfallIntelLps = null;
        notfallIntelTakte = null;
    }

    static bool Behandeln(uint typ)
    {
        if (typ == 2 || typ == 5 || typ == 6)
        {
            int[] werte = notfallWerte;
            if (werte != null)
            {
                try
                {
                    CoZugriff.SetzenEndgueltig(werte);
                }
                catch
                {
                }
            }
            int[] lps = notfallIntelLps;
            int[] takte = notfallIntelTakte;
            if (lps != null && takte != null && lps.Length == takte.Length)
            {
                try
                {
                    IntelSteuerung.SetzenEndgueltig(lps, takte);
                }
                catch
                {
                }
            }
        }
        return false;
    }
}

// Liest und setzt die Curve-Optimizer-Werte über ZenStates-Core (aus dem CoreCycler-Paket).
// Die Bibliothek wird erst zur Laufzeit geladen, damit der Server auch ohne sie startet.
// Kernzuordnung und Befehle wie bei ryzen-smu-cli: Maske = (CCD << 28) | (Kern im CCD << 20).
public static class CoZugriff
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr LoadLibraryW(string pfad);

    static readonly object sperre = new object();
    static object cpu;
    static MethodInfo lesen;
    static MethodInfo setzen;
    static uint[] masken;

    public static string Version = "";

    public static bool Bereit
    {
        get { return cpu != null && masken != null; }
    }

    public static void Laden(string ordner, int erwartet)
    {
        lock (sperre)
        {
            if (cpu != null) return;
            // ZenStates-Core lädt inpoutx64.dll nur über den Namen; vorab geladen findet Windows sie sicher.
            string inpout = Path.Combine(ordner, "inpoutx64.dll");
            if (File.Exists(inpout) && LoadLibraryW(inpout) == IntPtr.Zero)
            {
                throw new InvalidOperationException("inpoutx64.dll ließ sich nicht laden (Windows-Fehler " + Marshal.GetLastWin32Error() + ").");
            }
            Assembly bibliothek;
            try
            {
                bibliothek = Assembly.UnsafeLoadFrom(Path.Combine(ordner, "ZenStates-Core.dll"));
            }
            catch (Exception ex)
            {
                throw new InvalidOperationException("ZenStates-Core.dll ließ sich nicht laden: " + ex.Message);
            }
            Version = bibliothek.GetName().Version.ToString();
            Type typ = bibliothek.GetType("ZenStates.Core.Cpu", false);
            if (typ == null) throw new InvalidOperationException("ZenStates-Core " + Version + ": Die Klasse Cpu fehlt.");
            lesen = typ.GetMethod("GetPsmMarginSingleCore", new Type[] { typeof(uint) });
            setzen = typ.GetMethod("SetPsmMarginSingleCore", new Type[] { typeof(uint), typeof(int) });
            if (lesen == null || setzen == null) throw new InvalidOperationException("ZenStates-Core " + Version + " kennt die Curve-Optimizer-Befehle nicht.");
            object instanz = Erzeugen(typ);
            try
            {
                if (!Unterstuetzt(instanz)) throw new InvalidOperationException("Dieser Prozessor unterstützt den Curve Optimizer nicht.");
                masken = Zuordnen(instanz, erwartet);
                object info = Mitglied(instanz, "info");
                try { ccdAnzahl = Math.Max(1, Math.Min(16, Convert.ToInt32(Mitglied(Mitglied(info, "topology"), "ccds")))); } catch { ccdAnzahl = 1; }
                object gehaeuse = Mitglied(info, "packageType");
                am5 = gehaeuse == null || gehaeuse.ToString() != "AM4";
                methoden.Clear();
                cpu = instanz;
            }
            catch
            {
                masken = null;
                Entsorgen(instanz);
                throw;
            }
        }
    }

    public static int[] Lesen()
    {
        lock (sperre)
        {
            if (!Bereit) throw new InvalidOperationException("ZenStates-Core ist nicht geladen.");
            int[] werte = new int[masken.Length];
            for (int i = 0; i < masken.Length; i++)
            {
                object roh = null;
                for (int versuch = 0; versuch < 3 && roh == null; versuch++)
                {
                    roh = Abfragen(cpu, masken[i]);
                    if (roh == null) Thread.Sleep(20);
                }
                if (roh == null) throw new InvalidOperationException("Der CO-Wert von Kern " + i + " ließ sich nicht lesen.");
                werte[i] = AlsZahl(roh);
            }
            return werte;
        }
    }

    // Nach dem Notfall-Zurücksetzen beim Schließen darf der Hauptthread keine Testwerte mehr schreiben.
    static bool endgueltig;

    public static void SetzenEndgueltig(int[] werte)
    {
        lock (sperre)
        {
            endgueltig = false;
            try { Setzen(werte); } finally { endgueltig = true; }
        }
    }

    public static void Setzen(int[] werte)
    {
        lock (sperre)
        {
            if (endgueltig) return;
            if (!Bereit) throw new InvalidOperationException("ZenStates-Core ist nicht geladen.");
            if (werte == null || werte.Length != masken.Length) throw new InvalidOperationException("Falsche Anzahl an CO-Werten.");
            for (int i = 0; i < werte.Length; i++)
            {
                bool ok = false;
                for (int versuch = 0; versuch < 3 && !ok; versuch++)
                {
                    try
                    {
                        object antwort = setzen.Invoke(cpu, new object[] { masken[i], werte[i] });
                        ok = !(antwort is bool) || (bool)antwort;
                    }
                    catch
                    {
                        ok = false;
                    }
                    if (!ok) Thread.Sleep(20);
                }
                if (!ok) throw new InvalidOperationException("Der CO-Wert für Kern " + i + " ließ sich nicht setzen.");
            }
        }
    }

    public static void Freigeben()
    {
        lock (sperre)
        {
            object alt = cpu;
            cpu = null;
            masken = null;
            Entsorgen(alt);
        }
    }

    static object Erzeugen(Type typ)
    {
        ConstructorInfo passend = null;
        foreach (ConstructorInfo kandidat in typ.GetConstructors())
        {
            bool alleOptional = true;
            foreach (ParameterInfo p in kandidat.GetParameters())
            {
                if (!p.IsOptional) alleOptional = false;
            }
            if (alleOptional && (passend == null || kandidat.GetParameters().Length < passend.GetParameters().Length)) passend = kandidat;
        }
        if (passend == null) throw new InvalidOperationException("ZenStates-Core " + Version + ": kein passender Konstruktor.");
        ParameterInfo[] parameter = passend.GetParameters();
        object[] argumente = new object[parameter.Length];
        for (int i = 0; i < parameter.Length; i++)
        {
            object standard = parameter[i].DefaultValue;
            argumente[i] = (standard == DBNull.Value || standard == Missing.Value) ? null : standard;
        }
        try
        {
            return passend.Invoke(argumente);
        }
        catch (TargetInvocationException ex)
        {
            throw new InvalidOperationException(Uebersetzen(ex.InnerException != null ? ex.InnerException : ex));
        }
        catch (Exception ex)
        {
            throw new InvalidOperationException(Uebersetzen(ex));
        }
    }

    static string Uebersetzen(Exception ex)
    {
        string text = ex.Message == null ? "" : ex.Message;
        string innen = (ex.InnerException != null && ex.InnerException.Message != null) ? " (" + ex.InnerException.Message + ")" : "";
        if (text.IndexOf("PawnIO is not installed", StringComparison.OrdinalIgnoreCase) >= 0) return "PawnIO ist nicht installiert (pawnio.eu).";
        if (text.IndexOf("PawnIO AMD module", StringComparison.OrdinalIgnoreCase) >= 0) return "PawnIO ließ sich nicht ansprechen. Bitte PawnIO aktualisieren und ZenStep neu starten." + innen;
        if (text.IndexOf("Not an AMD CPU", StringComparison.OrdinalIgnoreCase) >= 0) return "Kein AMD-Prozessor erkannt.";
        if (text.IndexOf("inpoutx64", StringComparison.OrdinalIgnoreCase) >= 0) return "inpoutx64.dll ließ sich nicht laden." + innen;
        return "ZenStates-Core meldet: " + text + innen;
    }

    static bool Unterstuetzt(object instanz)
    {
        try
        {
            object smu = Mitglied(instanz, "smu");
            if (smu == null) return true;
            object rsmu = Mitglied(Mitglied(smu, "Rsmu"), "SMU_MSG_SetDldoPsmMargin");
            object mp1 = Mitglied(Mitglied(smu, "Mp1Smu"), "SMU_MSG_SetDldoPsmMargin");
            if (rsmu == null && mp1 == null) return true;
            return (rsmu != null && Convert.ToInt64(rsmu) > 0) || (mp1 != null && Convert.ToInt64(mp1) > 0);
        }
        catch
        {
            return true;
        }
    }

    // Wie ryzen-smu-cli: alle physischen Kerne abfragen; abgeschaltete Kerne liefern keinen Wert.
    static uint[] Zuordnen(object instanz, int erwartet)
    {
        int physisch = 0;
        try
        {
            object anzahl = Mitglied(Mitglied(Mitglied(instanz, "info"), "topology"), "physicalCores");
            if (anzahl != null) physisch = Convert.ToInt32(anzahl);
        }
        catch
        {
        }
        if (physisch < erwartet || physisch > 256) physisch = ((erwartet + 7) / 8) * 8;
        List<uint> gefunden = new List<uint>();
        for (int versuch = 0; versuch < 3; versuch++)
        {
            gefunden.Clear();
            for (int i = 0; i < physisch; i++)
            {
                uint maske = ((uint)(i / 8) << 28) | ((uint)(i % 8) << 20);
                if (Abfragen(instanz, maske) != null) gefunden.Add(maske);
            }
            if (gefunden.Count == erwartet) return gefunden.ToArray();
            Thread.Sleep(100);
        }
        throw new InvalidOperationException("Die Kerne ließen sich nicht zuordnen: " + gefunden.Count + " von " + erwartet + " gefunden.");
    }

    static object Abfragen(object instanz, uint maske)
    {
        try
        {
            return lesen.Invoke(instanz, new object[] { maske });
        }
        catch
        {
            return null;
        }
    }

    // Negative Werte kommen je nach Version als 32-, 20- oder 16-Bit-Zweierkomplement.
    static int AlsZahl(object roh)
    {
        long wert = Convert.ToInt64(roh);
        if (wert > int.MaxValue) wert -= 0x100000000L;
        else if (wert >= 0x80000 && wert <= 0xFFFFF) wert -= 0x100000;
        else if (wert >= 0x8000 && wert <= 0xFFFF) wert -= 0x10000;
        return (int)wert;
    }

    static object Mitglied(object ziel, string name)
    {
        if (ziel == null) return null;
        Type typ = ziel.GetType();
        FieldInfo feld = typ.GetField(name, BindingFlags.Public | BindingFlags.Instance);
        if (feld != null) return feld.GetValue(ziel);
        PropertyInfo eigenschaft = typ.GetProperty(name, BindingFlags.Public | BindingFlags.Instance);
        if (eigenschaft != null && eigenschaft.GetIndexParameters().Length == 0) return eigenschaft.GetValue(ziel, null);
        return null;
    }

    static void Entsorgen(object instanz)
    {
        IDisposable freigabe = instanz as IDisposable;
        if (freigabe == null) return;
        try
        {
            freigabe.Dispose();
        }
        catch
        {
        }
    }

    // ------------------------------------------------ Messwerte, PBO-Grenzen, Rangfolge, Speicher (wie Ryzen Master)

    static readonly Dictionary<string, MethodInfo> methoden = new Dictionary<string, MethodInfo>();
    static int ccdAnzahl = 1;
    static bool am5 = true;
    static readonly string[] tabellenWerte = new string[] { "FCLK", "UCLK", "MCLK", "VDDCR_SOC", "CLDO_VDDP", "CLDO_VDDG_IOD", "CLDO_VDDG_CCD", "VDD_MISC" };

    static object Rufen(string name, params object[] argumente)
    {
        string schluessel = name + "/" + argumente.Length;
        MethodInfo methode;
        if (!methoden.TryGetValue(schluessel, out methode))
        {
            methode = null;
            foreach (MethodInfo kandidat in cpu.GetType().GetMethods(BindingFlags.Public | BindingFlags.Instance))
            {
                if (kandidat.Name != name) continue;
                ParameterInfo[] parameter = kandidat.GetParameters();
                if (parameter.Length != argumente.Length) continue;
                bool passt = true;
                for (int i = 0; i < parameter.Length; i++)
                {
                    if (argumente[i] != null && parameter[i].ParameterType != argumente[i].GetType()) passt = false;
                }
                if (passt) { methode = kandidat; break; }
            }
            methoden[schluessel] = methode;
        }
        if (methode == null) throw new InvalidOperationException("ZenStates-Core " + Version + " kennt " + name + " nicht.");
        try
        {
            return methode.Invoke(cpu, argumente);
        }
        catch (TargetInvocationException ex)
        {
            throw new InvalidOperationException(name + ": " + (ex.InnerException != null ? ex.InnerException.Message : ex.Message));
        }
    }

    static object Versuchen(string name, params object[] argumente)
    {
        try
        {
            return Rufen(name, argumente);
        }
        catch
        {
            return null;
        }
    }

    static object Zahl(object wert, int stellen)
    {
        if (wert == null) return null;
        try
        {
            double d = Convert.ToDouble(wert);
            if (double.IsNaN(d) || double.IsInfinity(d)) return null;
            return Math.Round(d, stellen);
        }
        catch
        {
            return null;
        }
    }

    static object Feld(float[] tabelle, int index, double min, double max)
    {
        if (tabelle == null || index < 0 || index >= tabelle.Length) return null;
        double d = tabelle[index];
        if (double.IsNaN(d) || d < min || d > max) return null;
        return Math.Round(d, 1);
    }

    static void Pruefen()
    {
        if (!Bereit) throw new InvalidOperationException("ZenStates-Core ist nicht geladen.");
    }

    // Lage von PPT-, TDC-, Temperatur- und EDC-Grenze/-Wert im Kopf der Leistungstabelle, je nach Tabellenversion.
    // Zen 2/3 (Matisse, Vermeer) wie ryzen_monitor; Zen 4/5 (Raphael, Granite Ridge) beginnen mit STAPM,
    // die EDC-Lage ist dort nicht gesichert und bleibt leer. Unbekannte Versionen: kein Kopf.
    static int[] KopfIndizes()
    {
        uint version = 0;
        try { version = Convert.ToUInt32(Mitglied(Mitglied(cpu, "smu"), "TableVersion")); } catch { }
        uint familie = version >> 16;
        if (familie == 0x24 || familie == 0x38) return new int[] { 0, 1, 2, 3, 4, 5, 8, 9 };
        if (familie == 0x54 || familie == 0x62) return new int[] { 2, 3, 8, 9, 10, 11, -1, -1 };
        return null;
    }

    // Temperaturen, Leistungstabelle (PPT/TDC/EDC, Takte, Spannungen) und Kern-VID.
    public static Dictionary<string, object> Messen()
    {
        lock (sperre)
        {
            Pruefen();
            Dictionary<string, object> werte = new Dictionary<string, object>();
            object tctl = Zahl(Versuchen("GetCpuTemperature"), 1);
            werte["tctl"] = tctl;
            object[] ccd = new object[ccdAnzahl];
            for (int i = 0; i < ccdAnzahl; i++) ccd[i] = Zahl(Versuchen("GetSingleCcdTemperature", (uint)i), 1);
            werte["ccd"] = ccd;
            object status = Versuchen("RefreshPowerTable");
            object tabelle = Mitglied(cpu, "powerTable");
            werte["tabelle"] = status != null && status.ToString() == "OK" && tabelle != null;
            if ((bool)werte["tabelle"])
            {
                foreach (string name in tabellenWerte) werte[name] = Zahl(Mitglied(tabelle, name), 4);
                float[] t = Mitglied(tabelle, "Table") as float[];
                int[] k = KopfIndizes();
                object thmGrenze = k == null ? null : Feld(t, k[4], 40, 125);
                object thm = k == null ? null : Feld(t, k[5], 1, 130);
                // Den Kopf der Tabelle (PPT, TDC, EDC) nur nutzen, wenn die Temperatur darin zur gemessenen passt.
                bool kopf = thm != null && thmGrenze != null && tctl != null && Math.Abs((double)thm - (double)tctl) <= 12;
                werte["tabelleKopf"] = kopf;
                if (kopf)
                {
                    werte["pptGrenze"] = Feld(t, k[0], 20, 1000);
                    werte["ppt"] = Feld(t, k[1], 0, 1500);
                    werte["tdcGrenze"] = Feld(t, k[2], 10, 1000);
                    werte["tdc"] = Feld(t, k[3], 0, 1500);
                    werte["edcGrenze"] = Feld(t, k[6], 10, 1000);
                    werte["edc"] = Feld(t, k[7], 0, 1500);
                    werte["thmGrenze"] = thmGrenze;
                }
            }
            object vid = Versuchen("GetCurrentHwVid");
            if (vid != null && Convert.ToInt64(vid) > 0)
            {
                long code = Convert.ToInt64(vid);
                werte["vid"] = am5 ? Math.Round(0.245 + code * 0.005, 3) : Math.Round(1.55 - code * 0.00625, 4);
            }
            return werte;
        }
    }

    // Boost-Grenze (Fmax) und PBO-Skalar; PPT/TDC/EDC kommen aus Messen().
    public static Dictionary<string, object> Grenzen()
    {
        lock (sperre)
        {
            Pruefen();
            Dictionary<string, object> werte = new Dictionary<string, object>();
            object fmax = Versuchen("GetFMax");
            long mhz = fmax == null ? 0 : Convert.ToInt64(fmax);
            werte["fmax"] = (mhz > 1000 && mhz < 10000) ? (object)(int)mhz : null;
            werte["skalar"] = Zahl(Versuchen("GetPBOScalar"), 2);
            return werte;
        }
    }

    // 0 lässt den jeweiligen Wert unverändert. PPT in W, TDC/EDC in A, Skalar 1 bis 10, Boost-Grenze in MHz.
    public static string[] SetzeGrenzen(int ppt, int tdc, int edc, int skalar, int fmax)
    {
        lock (sperre)
        {
            Pruefen();
            List<string> fehler = new List<string>();
            if (ppt > 0) StatusPruefen(Versuchen("SetPPTLimit", (uint)ppt), "PPT", fehler);
            if (tdc > 0) StatusPruefen(Versuchen("SetTDCVDDLimit", (uint)tdc), "TDC", fehler);
            if (edc > 0) StatusPruefen(Versuchen("SetEDCVDDLimit", (uint)edc), "EDC", fehler);
            if (skalar > 0) StatusPruefen(Versuchen("SetPBOScalar", (uint)skalar), "PBO-Skalar", fehler);
            if (fmax > 0)
            {
                object antwort = Versuchen("SetFMax", (uint)fmax);
                if (!(antwort is bool) || !(bool)antwort) fehler.Add("Boost-Grenze");
            }
            return fehler.ToArray();
        }
    }

    static void StatusPruefen(object status, string name, List<string> fehler)
    {
        if (status == null) { fehler.Add(name + " (keine Antwort)"); return; }
        string text = status.ToString();
        if (text != "OK") fehler.Add(name + " (" + text + ")");
    }

    // Leistungswert je Kern aus CPPC (MSR C001_02B0, Bits 31:24, wie die Rangfolge in Windows und Ryzen Master).
    // lps: der erste logische Prozessor jedes Kerns.
    public static int[] Rangfolge(int[] lps)
    {
        lock (sperre)
        {
            Pruefen();
            int[] werte = new int[lps.Length];
            bool gelesen = false;
            Type affinitaet = cpu.GetType().Assembly.GetType("OpenHardwareMonitor.Hardware.GroupAffinity", false);
            MethodInfo einzeln = affinitaet == null ? null : affinitaet.GetMethod("Single", BindingFlags.Public | BindingFlags.Static, null, new Type[] { typeof(ushort), typeof(int) }, null);
            MethodInfo leseMsr = affinitaet == null ? null : cpu.GetType().GetMethod("ReadMsrTx", new Type[] { typeof(uint), typeof(uint).MakeByRefType(), typeof(uint).MakeByRefType(), affinitaet });
            if (einzeln != null && leseMsr != null)
            {
                for (int i = 0; i < lps.Length; i++)
                {
                    try
                    {
                        object bindung = einzeln.Invoke(null, new object[] { (ushort)(lps[i] / 64), lps[i] % 64 });
                        object[] argumente = new object[] { 0xC00102B0u, 0u, 0u, bindung };
                        if ((bool)leseMsr.Invoke(cpu, argumente))
                        {
                            werte[i] = (int)(((uint)argumente[1] >> 24) & 0xFF);
                            gelesen = true;
                        }
                    }
                    catch
                    {
                    }
                }
            }
            if (gelesen && !AlleGleich(werte)) return werte;
            // Ersatz: ZenStates-Core liest beim Start ebenfalls einen CPPC-Wert je Kern.
            Array leistung = Mitglied(Mitglied(Mitglied(cpu, "info"), "topology"), "performanceOfCore") as Array;
            if (leistung != null && leistung.Length >= lps.Length)
            {
                int[] ersatz = new int[lps.Length];
                for (int i = 0; i < lps.Length; i++) ersatz[i] = Convert.ToInt32(leistung.GetValue(i));
                if (!AlleGleich(ersatz)) return ersatz;
            }
            return gelesen ? werte : null;
        }
    }

    static bool AlleGleich(int[] werte)
    {
        for (int i = 1; i < werte.Length; i++) if (werte[i] != werte[0]) return false;
        return true;
    }

    // Speicher nur lesend: Typ, Kapazität, Timings des ersten Kanals, Takte und Spannungen.
    public static Dictionary<string, object> Speicher()
    {
        lock (sperre)
        {
            Pruefen();
            Dictionary<string, object> s = new Dictionary<string, object>();
            object konfig = Versuchen("GetMemoryConfig");
            if (konfig != null)
            {
                object typ = Mitglied(konfig, "Type");
                object kapazitaet = Mitglied(konfig, "TotalCapacity");
                s["typ"] = typ == null ? null : typ.ToString();
                s["kapazitaet"] = kapazitaet == null ? null : kapazitaet.ToString();
                IEnumerable timings = Mitglied(konfig, "Timings") as IEnumerable;
                if (timings != null)
                {
                    foreach (object paar in timings)
                    {
                        PropertyInfo wertEigenschaft = paar == null ? null : paar.GetType().GetProperty("Value");
                        object t = wertEigenschaft == null ? null : wertEigenschaft.GetValue(paar, null);
                        if (t == null) continue;
                        s["timings"] = Eigenschaften(t);
                        break;
                    }
                }
                int module = 0;
                List<object> modulListe = new List<object>();
                IEnumerable liste = Mitglied(konfig, "Modules") as IEnumerable;
                if (liste != null)
                {
                    foreach (object modul in liste)
                    {
                        module++;
                        Dictionary<string, object> m = new Dictionary<string, object>();
                        m["steckplatz"] = Text(Mitglied(modul, "Slot"));
                        m["teil"] = Text(Mitglied(modul, "PartNumber"));
                        m["kapazitaet"] = Text(Mitglied(modul, "Capacity"));
                        m["rang"] = Text(Mitglied(modul, "Rank"));
                        modulListe.Add(m);
                    }
                }
                s["module"] = module;
                s["modulListe"] = modulListe;
            }
            // Vom BIOS programmierte Werte aus der AOD-Tabelle (wie ZenTimings): Modulspannungen, Terminierung, Treiber.
            try
            {
                object aod = Mitglied(Mitglied(Mitglied(Mitglied(cpu, "info"), "aod"), "Table"), "Data");
                if (aod != null) s["aod"] = AodWerte(aod);
            }
            catch
            {
            }
            object status = Versuchen("RefreshPowerTable");
            object tabelle = Mitglied(cpu, "powerTable");
            if (status != null && status.ToString() == "OK" && tabelle != null)
            {
                foreach (string name in tabellenWerte) s[name] = Zahl(Mitglied(tabelle, name), 4);
            }
            return s;
        }
    }

    static string Text(object wert)
    {
        return wert == null ? "" : wert.ToString().Trim();
    }

    static Dictionary<string, object> AodWerte(object daten)
    {
        Dictionary<string, object> w = new Dictionary<string, object>();
        // Spannungen liefert ZenStates-Core als Text wie "1.5500V"; 0 V heißt nicht gesetzt.
        foreach (string name in new string[] { "MemVddio", "MemVddq", "MemVpp", "ApuVddio" })
        {
            string text = Text(Mitglied(daten, name)).TrimEnd('V', 'v').Trim();
            double volt;
            if (double.TryParse(text, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out volt) && volt > 0.1 && volt < 5)
                w[name] = Math.Round(volt, 4);
        }
        foreach (string name in new string[] { "ProcOdt", "ProcOdtPullUp", "ProcOdtPullDown", "CadBusDrvStren", "ProcDataDrvStren", "DramDataDrvStren", "RttNomWr", "RttNomRd", "RttWr", "RttPark", "RttParkDqs" })
        {
            string text = Text(Mitglied(daten, name));
            if (text.Length > 0 && text.Length <= 24 && text != "N/A") w[name] = text;
        }
        return w;
    }

    static Dictionary<string, object> Eigenschaften(object ziel)
    {
        Dictionary<string, object> werte = new Dictionary<string, object>();
        foreach (PropertyInfo p in ziel.GetType().GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            if (p.GetIndexParameters().Length > 0) continue;
            object v;
            try { v = p.GetValue(ziel, null); } catch { continue; }
            if (v == null) continue;
            if (v is float || v is double) werte[p.Name] = Math.Round(Convert.ToDouble(v), 2);
            else if (v is uint || v is int || v is ushort || v is short || v is byte || v is long || v is ulong) werte[p.Name] = Convert.ToInt64(v);
            else if (v is bool) werte[p.Name] = v;
            else
            {
                string text = v.ToString();
                if (text.Length > 0 && text.Length <= 24 && text.IndexOf('.') < 0) werte[p.Name] = text;
            }
        }
        return werte;
    }
}

// ------------------------------------------------ Intel (CoreStep): Zugriff über PawnIO mit dem signierten Modul IntelMSR.
// Es erlaubt das Lesen der Mess-MSRs und das Schreiben der Übertaktungs-Mailbox (0x150) und der Leistungsgrenzen (0x610).
// Funktioniert auch mit VBS und Speicherintegrität, solange im BIOS die Undervolt Protection an ist.

// Ein logischer Prozessor aus GetLogicalProcessorInformationEx: physischer Kern, Effizienzklasse, gemeinsamer L2-Cache.
public class IntelKern
{
    public int Lp;
    public int Kern;
    public int Klasse;
    public bool PKern;
    public int L2Gruppe = -1;
}

public class IntelAntwort
{
    public int Fehler;
    public int Code = -1;
    public bool Zeitueberschreitung;
    public uint Daten;

    public bool Ok
    {
        get { return Fehler == 0 && !Zeitueberschreitung && Code == 0; }
    }
}

public static class IntelZugriff
{
    const uint IOCTL_LADEN = (0xA1B2u << 16) | (0x821u << 2);
    const uint IOCTL_AUSFUEHREN = (0xA1B2u << 16) | (0x841u << 2);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle device, uint code, byte[] input, int inputSize, byte[] output, int outputSize, out int returned, IntPtr overlapped);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentThread();
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern UIntPtr SetThreadAffinityMask(IntPtr thread, UIntPtr mask);
    [DllImport("kernel32.dll")]
    static extern uint GetCurrentProcessorNumber();
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetLogicalProcessorInformationEx(int relationship, byte[] buffer, ref int length);

    static SafeFileHandle geraet;
    [ThreadStatic] static UIntPtr vorher;

    public static string Laden(string modulPfad)
    {
        geraet = CreateFileW(@"\\?\GLOBALROOT\Device\PawnIO", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (geraet.IsInvalid)
            return "Der PawnIO-Treiber ist nicht erreichbar: " + new Win32Exception(Marshal.GetLastWin32Error()).Message;
        byte[] modul = File.ReadAllBytes(modulPfad);
        int n;
        if (!DeviceIoControl(geraet, IOCTL_LADEN, modul, modul.Length, null, 0, out n, IntPtr.Zero))
            return "Das PawnIO-Modul IntelMSR ließ sich nicht laden (" + new Win32Exception(Marshal.GetLastWin32Error()).Message + "). Eventuell ist PawnIO zu alt, die aktuelle Version gibt es auf pawnio.eu.";
        return null;
    }

    public static void Schliessen()
    {
        if (geraet != null) geraet.Dispose();
        geraet = null;
    }

    static int Ausfuehren(string name, ulong[] eingabe, byte[] ausgabe)
    {
        if (geraet == null) return 6;
        byte[] puffer = new byte[32 + eingabe.Length * 8];
        byte[] text = Encoding.ASCII.GetBytes(name);
        Buffer.BlockCopy(text, 0, puffer, 0, Math.Min(31, text.Length));
        Buffer.BlockCopy(eingabe, 0, puffer, 32, eingabe.Length * 8);
        int n;
        if (!DeviceIoControl(geraet, IOCTL_AUSFUEHREN, puffer, puffer.Length, ausgabe, ausgabe == null ? 0 : ausgabe.Length, out n, IntPtr.Zero))
            return Marshal.GetLastWin32Error();
        return 0;
    }

    public static int MsrLesen(uint msr, out ulong wert)
    {
        byte[] aus = new byte[8];
        int fehler = Ausfuehren("ioctl_read_msr", new ulong[] { msr }, aus);
        wert = BitConverter.ToUInt64(aus, 0);
        return fehler;
    }

    public static int MsrSchreiben(uint msr, ulong wert)
    {
        return Ausfuehren("ioctl_write_msr", new ulong[] { msr, wert }, null);
    }

    // Bindet den aktuellen Thread an einen logischen Prozessor und meldet, auf welchem er danach läuft.
    public static int Binden(int lp)
    {
        UIntPtr alt = SetThreadAffinityMask(GetCurrentThread(), new UIntPtr(1UL << lp));
        if (alt == UIntPtr.Zero) return -1;
        if (vorher == UIntPtr.Zero) vorher = alt;
        for (int i = 0; i < 20 && GetCurrentProcessorNumber() != (uint)lp; i++) Thread.Sleep(1);
        return (int)GetCurrentProcessorNumber();
    }

    public static void Loesen()
    {
        if (vorher != UIntPtr.Zero) SetThreadAffinityMask(GetCurrentThread(), vorher);
        vorher = UIntPtr.Zero;
    }

    public static byte[] Topologie()
    {
        int laenge = 0;
        GetLogicalProcessorInformationEx(0xFFFF, null, ref laenge);
        byte[] puffer = new byte[laenge];
        if (!GetLogicalProcessorInformationEx(0xFFFF, puffer, ref laenge)) throw new Win32Exception(Marshal.GetLastWin32Error());
        return puffer;
    }
}

public static class IntelSteuerung
{
    const uint OC_MAILBOX = 0x150;
    static readonly object sperre = new object();
    static bool geladen;
    // Nach dem Notfall-Zurücksetzen beim Schließen darf der Hauptthread keine Testwerte mehr schreiben.
    static bool endgueltig;
    static readonly ulong[] aAlt = new ulong[64];
    static readonly ulong[] mAlt = new ulong[64];
    static ulong eAlt;
    static long eZeit;

    public static int Grundtakt;
    public static int TjMax = 100;
    public static double LeistungEinheit;
    public static double EnergieEinheit;

    public static bool Bereit
    {
        get { return geladen; }
    }

    public static string Laden(string modulPfad)
    {
        lock (sperre)
        {
            if (geladen) return null;
            string fehler;
            try
            {
                fehler = IntelZugriff.Laden(modulPfad);
            }
            catch (Exception ex)
            {
                fehler = "Das PawnIO-Modul IntelMSR ließ sich nicht laden: " + ex.Message;
            }
            if (fehler != null)
            {
                IntelZugriff.Schliessen();
                return fehler;
            }
            ulong w;
            if (IntelZugriff.MsrLesen(0xCE, out w) == 0) Grundtakt = (int)((w >> 8) & 0xFF);
            if (IntelZugriff.MsrLesen(0x1A2, out w) == 0 && ((w >> 16) & 0xFF) > 0) TjMax = (int)((w >> 16) & 0xFF);
            if (IntelZugriff.MsrLesen(0x606, out w) == 0)
            {
                LeistungEinheit = 1.0 / (double)(1UL << (int)(w & 0xF));
                EnergieEinheit = 1.0 / (double)(1UL << (int)((w >> 8) & 0x1F));
            }
            geladen = true;
            return null;
        }
    }

    public static void Freigeben()
    {
        lock (sperre)
        {
            geladen = false;
            IntelZugriff.Schliessen();
        }
    }

    // Kerne aus GetLogicalProcessorInformationEx: Effizienzklasse je Kern, gemeinsamer L2-Cache je E-Kern-Gruppe.
    public static List<IntelKern> Kerne()
    {
        byte[] puffer = IntelZugriff.Topologie();
        SortedDictionary<int, IntelKern> kerne = new SortedDictionary<int, IntelKern>();
        List<ulong> l2 = new List<ulong>();
        int kernNummer = 0;
        for (int pos = 0; pos + 8 <= puffer.Length; )
        {
            int art = BitConverter.ToInt32(puffer, pos);
            int groesse = BitConverter.ToInt32(puffer, pos + 4);
            if (groesse <= 0) break;
            if (art == 0)
            {
                int klasse = puffer[pos + 9];
                int gruppen = BitConverter.ToUInt16(puffer, pos + 30);
                for (int g = 0; g < gruppen; g++)
                {
                    ulong maske = BitConverter.ToUInt64(puffer, pos + 32 + g * 16);
                    if (BitConverter.ToUInt16(puffer, pos + 40 + g * 16) != 0) continue;
                    for (int b = 0; b < 64; b++)
                    {
                        if (((maske >> b) & 1) == 0) continue;
                        IntelKern k = new IntelKern();
                        k.Lp = b;
                        k.Kern = kernNummer;
                        k.Klasse = klasse;
                        kerne[b] = k;
                    }
                }
                kernNummer++;
            }
            else if (art == 2 && puffer[pos + 8] == 2 && BitConverter.ToUInt16(puffer, pos + 48) == 0)
            {
                l2.Add(BitConverter.ToUInt64(puffer, pos + 40));
            }
            pos += groesse;
        }
        int hoechste = 0;
        foreach (IntelKern k in kerne.Values) if (k.Klasse > hoechste) hoechste = k.Klasse;
        List<IntelKern> liste = new List<IntelKern>();
        foreach (IntelKern k in kerne.Values)
        {
            k.PKern = k.Klasse == hoechste;
            for (int i = 0; i < l2.Count; i++)
            {
                if (((l2[i] >> k.Lp) & 1) != 0) k.L2Gruppe = i;
            }
            liste.Add(k);
        }
        return liste;
    }

    // Befehl in Bit 39:32, Parameter in Bit 47:40 und 55:48, Daten in Bit 31:0, Bit 63 startet.
    // Nach Abschluss ist Bit 63 wieder frei, Bit 39:32 trägt den Antwortcode (0 = Erfolg).
    static IntelAntwort Mailbox(int befehl, int p1, int p2, uint daten)
    {
        IntelAntwort a = new IntelAntwort();
        ulong wert;
        for (int i = 0; ; i++)
        {
            a.Fehler = IntelZugriff.MsrLesen(OC_MAILBOX, out wert);
            if (a.Fehler != 0) return a;
            if ((wert >> 63) == 0) break;
            if (i >= 2000) { a.Zeitueberschreitung = true; return a; }
            Thread.SpinWait(100);
        }
        ulong befehlswert = (1UL << 63) | ((ulong)(p2 & 0xFF) << 48) | ((ulong)(p1 & 0xFF) << 40) | ((ulong)(befehl & 0xFF) << 32) | daten;
        a.Fehler = IntelZugriff.MsrSchreiben(OC_MAILBOX, befehlswert);
        if (a.Fehler != 0) return a;
        for (int i = 0; i < 2000; i++)
        {
            a.Fehler = IntelZugriff.MsrLesen(OC_MAILBOX, out wert);
            if (a.Fehler != 0) return a;
            if ((wert >> 63) == 0)
            {
                a.Code = (int)((wert >> 32) & 0xFF);
                a.Daten = (uint)(wert & 0xFFFFFFFFUL);
                return a;
            }
            Thread.SpinWait(100);
        }
        a.Zeitueberschreitung = true;
        return a;
    }

    // Ein Befehl auf einem bestimmten logischen Prozessor; schlägt das Binden fehl, wird nichts geschrieben.
    static IntelAntwort AufKern(int lp, int befehl, int p1, int p2, uint daten)
    {
        IntelAntwort a = new IntelAntwort();
        if (!geladen) { a.Fehler = -1; return a; }
        Thread.BeginThreadAffinity();
        try
        {
            if (lp < 0 || lp >= 64 || IntelZugriff.Binden(lp) != lp) { a.Fehler = -2; return a; }
            return Mailbox(befehl, p1, p2, daten);
        }
        finally
        {
            IntelZugriff.Loesen();
            Thread.EndThreadAffinity();
        }
    }

    public static IntelAntwort Ausfuehren(int lp, int befehl, int p1, int p2, uint daten)
    {
        lock (sperre)
        {
            return AufKern(lp, befehl, p1, p2, daten);
        }
    }

    // Höchsttakt je Kern (Befehl 0x1C, Bit 7:0); 0 = nicht lesbar.
    public static int[] TakteLesen(int[] lps)
    {
        lock (sperre)
        {
            int[] werte = new int[lps.Length];
            for (int i = 0; i < lps.Length; i++)
            {
                IntelAntwort a = AufKern(lps[i], 0x1C, 0, 0, 0);
                werte[i] = a.Ok ? (int)(a.Daten & 0xFF) : 0;
            }
            return werte;
        }
    }

    // Höchsttakt setzen (Befehl 0x1D): Nur Bit 7:0 ändert sich, die übrigen Bits bleiben, wie 0x1C sie meldet.
    // Bei einem P-Kern wirkt das auf diesen Kern, bei einem E-Kern auf seine ganze Gruppe.
    // Ergebnis: 0 übernommen, 100 + Antwortcode abgelehnt, 2 Rücklesen weicht ab, 3 kein Zugriff.
    static int Setze(int lp, int takt)
    {
        IntelAntwort alt = AufKern(lp, 0x1C, 0, 0, 0);
        if (!alt.Ok) return 3;
        if ((int)(alt.Daten & 0xFF) == takt) return 0;
        IntelAntwort a = AufKern(lp, 0x1D, 0, 0, (alt.Daten & 0xFFFFFF00u) | (uint)(takt & 0xFF));
        if (a.Fehler != 0 || a.Zeitueberschreitung) return 3;
        if (a.Code != 0) return 100 + a.Code;
        IntelAntwort neu = AufKern(lp, 0x1C, 0, 0, 0);
        if (!neu.Ok) return 3;
        return (int)(neu.Daten & 0xFF) == takt ? 0 : 2;
    }

    public static int[] TakteSetzen(int[] lps, int[] takte)
    {
        lock (sperre)
        {
            int[] ergebnis = new int[lps.Length];
            if (endgueltig) return ergebnis;
            for (int i = 0; i < lps.Length; i++) ergebnis[i] = Setze(lps[i], takte[i]);
            return ergebnis;
        }
    }

    public static void SetzenEndgueltig(int[] lps, int[] takte)
    {
        lock (sperre)
        {
            endgueltig = false;
            try
            {
                for (int i = 0; i < lps.Length; i++) Setze(lps[i], takte[i]);
            }
            finally
            {
                endgueltig = true;
            }
        }
    }

    // V/F-Kurve (Befehl 0x10, Domäne 0) auf einem logischen Prozessor: Wort je Punkt 0 bis 15, -1 = nicht lesbar.
    public static long[] KurveLesen(int lp)
    {
        lock (sperre)
        {
            long[] worte = new long[16];
            for (int p = 0; p < 16; p++)
            {
                IntelAntwort a = AufKern(lp, 0x10, 0, p, 0);
                worte[p] = a.Ok ? (long)a.Daten : -1;
            }
            return worte;
        }
    }

    // Einen Kurvenpunkt schreiben (Befehl 0x11). Rückgabe: Antwortcode (0 = übernommen, 0x13 = gesperrt), -1 = kein Zugriff.
    public static int KurvenpunktSetzen(int lp, int punkt, uint wort)
    {
        lock (sperre)
        {
            IntelAntwort a = AufKern(lp, 0x11, 0, punkt, wort);
            if (a.Fehler != 0 || a.Zeitueberschreitung) return -1;
            return a.Code;
        }
    }

    // Offset in Bit 31:21 als 11-Bit-Zahl mit Vorzeichen (1/1024 V).
    public static int Offset(uint wort)
    {
        int roh = (int)((wort >> 21) & 0x7FF);
        return roh >= 0x400 ? roh - 0x800 : roh;
    }

    // Ersetzt nur den Offset; Takt, Zielspannung und Modus in Bit 20:0 bleiben unverändert.
    public static uint MitOffset(uint wort, int offset)
    {
        return (wort & 0x001FFFFFu) | ((uint)(offset & 0x7FF) << 21);
    }

    // Leistungsgrenzen aus MSR 0x610: PL1 und PL2 in Watt, gesperrt = Lock-Bit 63; null = nicht lesbar.
    public static double[] Grenzen()
    {
        lock (sperre)
        {
            ulong w;
            if (!geladen || LeistungEinheit <= 0 || IntelZugriff.MsrLesen(0x610, out w) != 0) return null;
            return new double[] { Math.Round((w & 0x7FFFUL) * LeistungEinheit, 1), Math.Round(((w >> 32) & 0x7FFFUL) * LeistungEinheit, 1), (double)((w >> 63) & 1) };
        }
    }

    // Turbo-Grenze der P-Kerne aus MSR 0x1AD, wie das BIOS sie setzt: Multiplikator bei einem aktiven Kern (Bit 7:0),
    // gelesen auf einem P-Kern. Darüber hebt die CPU keinen P-Kern, auch wenn sie den Takt je Kern annimmt. 0 = nicht lesbar.
    public static int TurboGrenze(int lp)
    {
        lock (sperre)
        {
            if (!geladen) return 0;
            Thread.BeginThreadAffinity();
            try
            {
                ulong w;
                if (lp < 0 || lp >= 64 || IntelZugriff.Binden(lp) != lp || IntelZugriff.MsrLesen(0x1AD, out w) != 0) return 0;
                return (int)(w & 0xFF);
            }
            finally
            {
                IntelZugriff.Loesen();
                Thread.EndThreadAffinity();
            }
        }
    }

    // PL1 und PL2 in Watt setzen (0 = unverändert) und zurücklesen. Rückgabe: null oder ein Fehlertext.
    public static string GrenzenSetzen(double pl1, double pl2)
    {
        lock (sperre)
        {
            if (!geladen || LeistungEinheit <= 0) return "Kein Zugriff auf die Leistungsgrenzen.";
            ulong w;
            if (IntelZugriff.MsrLesen(0x610, out w) != 0) return "Die Leistungsgrenzen ließen sich nicht lesen (MSR 0x610).";
            if (((w >> 63) & 1) == 1) return "Die Leistungsgrenzen sind im BIOS gesperrt.";
            ulong neu = w;
            if (pl1 > 0) neu = (neu & ~0x7FFFUL) | ((ulong)Math.Round(pl1 / LeistungEinheit) & 0x7FFFUL) | (1UL << 15);
            if (pl2 > 0) neu = (neu & ~(0x7FFFUL << 32)) | (((ulong)Math.Round(pl2 / LeistungEinheit) & 0x7FFFUL) << 32) | (1UL << 47);
            if (IntelZugriff.MsrSchreiben(0x610, neu) != 0) return "Die Leistungsgrenzen ließen sich nicht schreiben (MSR 0x610).";
            ulong ist;
            if (IntelZugriff.MsrLesen(0x610, out ist) != 0 || ist != neu) return "Die CPU hat die Leistungsgrenzen nicht übernommen.";
            return null;
        }
    }

    // Je logischem Prozessor: Multiplikator aus APERF/MPERF seit dem letzten Aufruf (-1 = unbekannt), VID aus 0x198,
    // Temperatur aus 0x19C. Dazu Pakettemperatur (0x1B1), Paketleistung (0x611), Ringtakt (0x621) und PL1/PL2 (0x610).
    public static Dictionary<string, object> Messen(int[] lps)
    {
        lock (sperre)
        {
            Dictionary<string, object> werte = new Dictionary<string, object>();
            if (!geladen) return werte;
            double[] takt = new double[lps.Length];
            double[] vid = new double[lps.Length];
            int[] temp = new int[lps.Length];
            Thread.BeginThreadAffinity();
            try
            {
                for (int i = 0; i < lps.Length; i++)
                {
                    int lp = lps[i];
                    takt[i] = -1;
                    vid[i] = -1;
                    temp[i] = -1;
                    if (lp < 0 || lp >= 64 || IntelZugriff.Binden(lp) != lp) continue;
                    ulong a, m, s, t;
                    if (IntelZugriff.MsrLesen(0xE8, out a) == 0 && IntelZugriff.MsrLesen(0xE7, out m) == 0)
                    {
                        if (mAlt[lp] != 0 && m > mAlt[lp] && a >= aAlt[lp] && Grundtakt > 0) takt[i] = Math.Round((double)(a - aAlt[lp]) / (double)(m - mAlt[lp]) * Grundtakt, 2);
                        aAlt[lp] = a;
                        mAlt[lp] = m;
                    }
                    if (IntelZugriff.MsrLesen(0x198, out s) == 0)
                    {
                        double v = ((s >> 32) & 0xFFFF) / 8192.0;
                        if (v > 0.2 && v < 2.5) vid[i] = Math.Round(v, 3);
                    }
                    if (IntelZugriff.MsrLesen(0x19C, out t) == 0 && ((t >> 31) & 1) == 1) temp[i] = TjMax - (int)((t >> 16) & 0x7F);
                }
            }
            finally
            {
                IntelZugriff.Loesen();
                Thread.EndThreadAffinity();
            }
            werte["takt"] = takt;
            werte["vid"] = vid;
            werte["temp"] = temp;
            ulong p;
            if (IntelZugriff.MsrLesen(0x1B1, out p) == 0)
            {
                int abstand = (int)((p >> 16) & 0x7F);
                if (abstand < TjMax) werte["paket"] = TjMax - abstand;
            }
            long jetzt = Stopwatch.GetTimestamp();
            if (EnergieEinheit > 0 && IntelZugriff.MsrLesen(0x611, out p) == 0)
            {
                ulong e = p & 0xFFFFFFFFUL;
                if (eZeit != 0)
                {
                    double sekunden = (double)(jetzt - eZeit) / Stopwatch.Frequency;
                    if (sekunden > 0.2) werte["leistung"] = Math.Round(((e - eAlt) & 0xFFFFFFFFUL) * EnergieEinheit / sekunden, 1);
                }
                eAlt = e;
                eZeit = jetzt;
            }
            if (IntelZugriff.MsrLesen(0x621, out p) == 0)
            {
                int ring = (int)(p & 0x7F);
                if (ring >= 8 && ring <= 80) werte["ring"] = ring;
            }
            if (LeistungEinheit > 0 && IntelZugriff.MsrLesen(0x610, out p) == 0)
            {
                werte["pl1"] = Math.Round((p & 0x7FFFUL) * LeistungEinheit, 1);
                werte["pl2"] = Math.Round(((p >> 32) & 0x7FFFUL) * LeistungEinheit, 1);
                werte["plSperre"] = ((p >> 63) & 1) == 1;
            }
            return werte;
        }
    }
}

// ------------------------------------------------ Intel (CoreStep): Speichertimings über das signierte PawnIO-Modul IntelMCHBAR.
// Das Modul liest nur, und nur im MCHBAR-Fenster des Speichercontrollers. Gelesen werden fünf Register von Kanal 0 des
// ersten Controllers; Lage und Bitfelder laut Intel „Core Ultra 200S and 200HX Series Processors CFG & MEM Registers“.
public static class IntelSpeicher
{
    const uint IOCTL_LADEN = (0xA1B2u << 16) | (0x821u << 2);
    const uint IOCTL_AUSFUEHREN = (0xA1B2u << 16) | (0x841u << 2);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle device, uint code, byte[] input, int inputSize, byte[] output, int outputSize, out int returned, IntPtr overlapped);

    static readonly object sperre = new object();
    static SafeFileHandle geraet;

    public static bool Bereit
    {
        get { return geraet != null; }
    }

    public static string Laden(string modulPfad)
    {
        lock (sperre)
        {
            if (geraet != null) return null;
            SafeFileHandle neu = CreateFileW(@"\\?\GLOBALROOT\Device\PawnIO", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (neu.IsInvalid)
                return "Der PawnIO-Treiber ist nicht erreichbar: " + new Win32Exception(Marshal.GetLastWin32Error()).Message;
            byte[] modul = File.ReadAllBytes(modulPfad);
            int n;
            if (!DeviceIoControl(neu, IOCTL_LADEN, modul, modul.Length, null, 0, out n, IntPtr.Zero))
            {
                string grund = new Win32Exception(Marshal.GetLastWin32Error()).Message;
                neu.Dispose();
                return "Das PawnIO-Modul IntelMCHBAR ließ sich nicht laden (" + grund + "). Eventuell ist PawnIO zu alt, die aktuelle Version gibt es auf pawnio.eu.";
            }
            geraet = neu;
            return null;
        }
    }

    public static void Freigeben()
    {
        lock (sperre)
        {
            if (geraet != null) geraet.Dispose();
            geraet = null;
        }
    }

    static ulong Lesen(string funktion, uint versatz)
    {
        byte[] puffer = new byte[40];
        byte[] name = Encoding.ASCII.GetBytes(funktion);
        Buffer.BlockCopy(name, 0, puffer, 0, Math.Min(31, name.Length));
        Buffer.BlockCopy(BitConverter.GetBytes((ulong)versatz), 0, puffer, 32, 8);
        byte[] aus = new byte[8];
        int n;
        if (!DeviceIoControl(geraet, IOCTL_AUSFUEHREN, puffer, puffer.Length, aus, aus.Length, out n, IntPtr.Zero))
            throw new InvalidOperationException("MCHBAR+0x" + versatz.ToString("X") + " ließ sich nicht lesen: " + new Win32Exception(Marshal.GetLastWin32Error()).Message);
        return BitConverter.ToUInt64(aus, 0);
    }

    static int Bits(ulong wert, int hoch, int tief)
    {
        return (int)((wert >> tief) & ((1UL << (hoch - tief + 1)) - 1UL));
    }

    // Timings in Takten des Speichers (tCK). Lässt der Controller die Teilung aus (Gear 2: no_gear2_param_divide,
    // Gear 4: no_gear4_param_divide), zählen die Register in doppelt so langen Takten.
    public static Dictionary<string, object> Timings()
    {
        lock (sperre)
        {
            if (geraet == null) throw new InvalidOperationException("Das PawnIO-Modul IntelMCHBAR ist nicht geladen.");
            ulong pre = Lesen("ioctl_read_qword", 0xE000);
            ulong cas = Lesen("ioctl_read_dword", 0xE070) & 0xFFFFFFFFUL;
            ulong gs = Lesen("ioctl_read_qword", 0xE088);
            ulong act = Lesen("ioctl_read_qword", 0xE138);
            ulong rftp = Lesen("ioctl_read_qword", 0xE4A0);
            return Auswerten(pre, cas, gs, act, rftp);
        }
    }

    // Bitfelder laut Intel (Core Ultra 200S, CFG & MEM Registers): TC_PRE E000, TC_CAS E070, SC_GS_CFG E088,
    // TC_ACT E138, TC_RFTP E4A0, jeweils Kanal 0 des ersten Controllers.
    public static Dictionary<string, object> Auswerten(ulong pre, ulong cas, ulong gs, ulong act, ulong rftp)
    {
        bool gear4 = Bits(gs, 31, 31) == 1;
        int f = ((!gear4 && Bits(gs, 30, 30) == 1) || (gear4 && Bits(gs, 16, 16) == 1)) ? 2 : 1;
        Dictionary<string, object> t = new Dictionary<string, object>();
        t["CL"] = Bits(cas, 22, 16) * f;
        t["CWL"] = Bits(cas, 31, 24) * f;
        t["RP"] = Bits(pre, 7, 0) * f;
        t["RPab"] = Bits(pre, 17, 10) * f;
        t["RTP"] = Bits(pre, 26, 20) * f;
        t["PPD"] = Bits(pre, 31, 28) * f;
        t["WRPRE"] = Bits(pre, 42, 33) * f;
        t["RAS"] = Bits(pre, 53, 45) * f;
        t["FAW"] = Bits(act, 8, 0) * f;
        t["RRDL"] = Bits(act, 14, 9) * f;
        t["RRDS"] = Bits(act, 21, 15) * f;
        t["RCDRD"] = Bits(act, 29, 22) * f;
        t["RCDWR"] = Bits(act, 39, 32) * f;
        t["REFI"] = Bits(rftp, 17, 0) * f;
        t["RFC"] = Bits(rftp, 30, 18) * f;
        t["RFCpb"] = Bits(rftp, 50, 40) * f;
        t["REFSBRD"] = Bits(rftp, 58, 51) * f;
        t["Gear"] = gear4 ? 4 : 2;
        t["CmdStretch"] = Bits(gs, 3, 3);
        t["Faktor"] = f;
        t["Roh"] = "E000=" + pre.ToString("X16") + " E070=" + cas.ToString("X8") + " E088=" + gs.ToString("X16") + " E138=" + act.ToString("X16") + " E4A0=" + rftp.ToString("X16");
        return t;
    }
}

// ------------------------------------------------ Intel (CoreStep): NGU- und D2D-Takt, wie das BIOS sie gesetzt hat, über das
// PawnIO-Modul IntelArrowLakeFabricClocks. Das Modul stellt der CPU nur zwei feste Abfragen und ändert keine Einstellung.
public static class IntelFabric
{
    const uint IOCTL_LADEN = (0xA1B2u << 16) | (0x821u << 2);
    const uint IOCTL_AUSFUEHREN = (0xA1B2u << 16) | (0x841u << 2);
    // Diesen Mutex verlangt das Modul; HWiNFO hält ihn bei seinen Abfragen ebenfalls.
    const string MUTEX = @"Global\Access_Intel_OS_Mailbox";

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle device, uint code, byte[] input, int inputSize, byte[] output, int outputSize, out int returned, IntPtr overlapped);

    // Bereich 0 = D2D, 1 = NGU. Das Modul liefert die Antwort der CPU und den Referenztakt in kHz. Ist die Schnittstelle
    // belegt (170), zu langsam (121) oder meldet die CPU einen Fehler (1117), folgen weitere Versuche.
    static string Abfragen(SafeFileHandle geraet, int bereich, out uint antwort, out uint referenz)
    {
        antwort = 0;
        referenz = 0;
        byte[] ein = new byte[40];
        byte[] name = Encoding.ASCII.GetBytes("ioctl_fabric_clock");
        Buffer.BlockCopy(name, 0, ein, 0, name.Length);
        ein[32] = (byte)bereich;
        byte[] aus = new byte[16];
        for (int i = 1; ; i++)
        {
            int n;
            if (DeviceIoControl(geraet, IOCTL_AUSFUEHREN, ein, ein.Length, aus, aus.Length, out n, IntPtr.Zero))
            {
                antwort = BitConverter.ToUInt32(aus, 0);
                referenz = BitConverter.ToUInt32(aus, 8);
                return "";
            }
            int fehler = Marshal.GetLastWin32Error();
            if (i >= 10 || (fehler != 170 && fehler != 121 && fehler != 1117)) return new Win32Exception(fehler).Message;
            Thread.Sleep(1);
        }
    }

    // Lädt das Modul nur für die beiden Abfragen und gibt es danach wieder frei.
    public static Dictionary<string, object> Lesen(string modulPfad)
    {
        using (SafeFileHandle geraet = CreateFileW(@"\\?\GLOBALROOT\Device\PawnIO", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero))
        {
            if (geraet.IsInvalid)
                throw new InvalidOperationException("Der PawnIO-Treiber ist nicht erreichbar: " + new Win32Exception(Marshal.GetLastWin32Error()).Message);
            byte[] modul = File.ReadAllBytes(modulPfad);
            int n;
            if (!DeviceIoControl(geraet, IOCTL_LADEN, modul, modul.Length, null, 0, out n, IntPtr.Zero))
                throw new InvalidOperationException("Das PawnIO-Modul IntelArrowLakeFabricClocks ließ sich nicht laden (" + new Win32Exception(Marshal.GetLastWin32Error()).Message + "). PawnIO nimmt nur signierte Module an, eventuell ist auch PawnIO zu alt.");
            using (Mutex mutex = new Mutex(false, MUTEX))
            {
                bool frei;
                try { frei = mutex.WaitOne(1000); } catch (AbandonedMutexException) { frei = true; }
                if (!frei) throw new InvalidOperationException("Ein anderes Programm belegt die Schnittstelle der CPU.");
                try
                {
                    uint d2d, ngu, referenz, takt;
                    Dictionary<string, object> w = new Dictionary<string, object>();
                    w["D2dFehler"] = Abfragen(geraet, 0, out d2d, out referenz);
                    w["NguFehler"] = Abfragen(geraet, 1, out ngu, out takt);
                    w["D2dAntwort"] = (long)d2d;
                    w["NguAntwort"] = (long)ngu;
                    w["Referenz"] = (long)Math.Max(referenz, takt);
                    return w;
                }
                finally
                {
                    mutex.ReleaseMutex();
                }
            }
        }
    }
}

// ------------------------------------------------ Lastwechsel: hält das Prüfprogramm in zufälligen Abständen kurz an.
// Der geprüfte Kern wechselt dadurch ständig zwischen Leerlauf und vollem Takt, wie beim Kompilieren oder Installieren.
// Ein eigener Faden sorgt für genaue Zeiten. Beim Beenden läuft das Programm in jedem Fall weiter.
public static class Lastwechsel
{
    [DllImport("ntdll.dll")]
    static extern int NtSuspendProcess(IntPtr prozess);
    [DllImport("ntdll.dll")]
    static extern int NtResumeProcess(IntPtr prozess);

    static readonly object sperre = new object();
    static Thread faden;
    static volatile bool stopp;
    static volatile int generation;
    static IntPtr griff = IntPtr.Zero;
    static bool angehalten;
    static long pauseTicks;
    static long pauseBeginn;
    static int wechsel;

    static bool Anhalten(IntPtr h) { return NtSuspendProcess(h) >= 0; }
    static void Weiter(IntPtr h) { NtResumeProcess(h); }

    // Zeiten in Millisekunden: erst $vorlauf ohne Pause, dann abwechselnd Lauf und Pause in zufälliger Länge.
    public static void Starten(IntPtr prozess, int vorlauf, int laufMin, int laufMax, int pauseMin, int pauseMax)
    {
        Beenden();
        int meine;
        lock (sperre)
        {
            griff = prozess; angehalten = false; pauseTicks = 0; wechsel = 0; stopp = false;
            generation++;
            meine = generation;
        }
        Random zufall = new Random();
        Thread t = new Thread(() => Schleife(meine, zufall, vorlauf, laufMin, laufMax, pauseMin, pauseMax));
        t.IsBackground = true;
        t.Priority = ThreadPriority.Highest;
        faden = t;
        t.Start();
    }

    static bool Aus(int meine) { return stopp || meine != generation; }

    // Wartet die Zeit ab; true, wenn der Lastwechsel inzwischen beendet wurde.
    static bool Warten(int meine, int ms)
    {
        Stopwatch uhr = Stopwatch.StartNew();
        while (!Aus(meine))
        {
            long rest = ms - uhr.ElapsedMilliseconds;
            if (rest <= 0) return false;
            Thread.Sleep((int)Math.Min(rest, 20));
        }
        return true;
    }

    static void Schleife(int meine, Random zufall, int vorlauf, int laufMin, int laufMax, int pauseMin, int pauseMax)
    {
        try
        {
            if (Warten(meine, vorlauf)) return;
            while (!Aus(meine))
            {
                if (Warten(meine, zufall.Next(laufMin, laufMax + 1))) return;
                lock (sperre)
                {
                    if (Aus(meine)) return;
                    if (!Anhalten(griff)) return;
                    angehalten = true;
                    pauseBeginn = Stopwatch.GetTimestamp();
                }
                Warten(meine, zufall.Next(pauseMin, pauseMax + 1));
                lock (sperre) { Fortsetzen(); }
            }
        }
        catch { }
        finally
        {
            lock (sperre) { if (meine == generation) Fortsetzen(); }
        }
    }

    // Nur unter der Sperre aufrufen.
    static void Fortsetzen()
    {
        if (!angehalten) return;
        Weiter(griff);
        angehalten = false;
        pauseTicks += Stopwatch.GetTimestamp() - pauseBeginn;
        wechsel++;
    }

    public static void Beenden()
    {
        Thread t = faden;
        stopp = true;
        if (t != null) t.Join(2000);
        lock (sperre)
        {
            Fortsetzen();
            griff = IntPtr.Zero;
        }
        faden = null;
    }

    // Summe aller Pausen seit dem Start, die laufende eingeschlossen.
    public static double PauseSekunden
    {
        get
        {
            lock (sperre)
            {
                long t = pauseTicks;
                if (angehalten) t += Stopwatch.GetTimestamp() - pauseBeginn;
                return (double)t / Stopwatch.Frequency;
            }
        }
    }

    public static int Wechsel { get { lock (sperre) { return wechsel; } } }
}
'@

$Script:NativeOk = $false
$Script:NativeFehler = ''
try {
    if (-not ('ZenStepNative' -as [type])) { Add-Type -TypeDefinition $nativeQuelle -Language CSharp }
    $Script:NativeOk = $true
} catch {
    $Script:NativeFehler = $_.Exception.Message
    Write-Host ('Native Hilfen nicht verfügbar: ' + $_.Exception.Message) -ForegroundColor Yellow
}

# ============================================================== Allgemeine Hilfen

$Script:Utf8OhneBom = New-Object System.Text.UTF8Encoding($false)
$Script:Invariant = [Globalization.CultureInfo]::InvariantCulture
$Script:Deutsch = [Globalization.CultureInfo]::GetCultureInfo('de-DE')
$Script:Zeitformat = 'yyyy-MM-ddTHH:mm:ss.fff'

function Get-Zeitstempel { return [DateTime]::Now.ToString($Script:Zeitformat, $Script:Invariant) }

function Format-Zeit([DateTime]$zeit) { return $zeit.ToString($Script:Zeitformat, $Script:Invariant) }

function ConvertFrom-Zeitstempel($wert) {
    if ($null -eq $wert) { return $null }
    if ($wert -is [DateTime]) { return $wert }
    $text = [string]$wert
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return [DateTime]::ParseExact($text, $Script:Zeitformat, $Script:Invariant) } catch { }
    try { return [DateTime]::Parse($text, $Script:Invariant) } catch { return $null }
}

function Format-Co($wert) {
    if ($null -eq $wert) { return '–' }
    $zahl = [int]$wert
    if ($zahl -gt 0) { return ('+' + $zahl) }
    return [string]$zahl
}

function Format-Takt([int]$mhz) {
    if ($mhz -le 0) { return '' }
    return (([double]$mhz / 1000.0).ToString('0.00', $Script:Deutsch) + ' GHz')
}

function ConvertTo-HT($objekt) {
    if ($null -eq $objekt) { return $null }
    if ($objekt -is [string]) { return $objekt }
    if ($objekt -is [System.Collections.IDictionary]) {
        $tabelle = @{}
        foreach ($schluessel in @($objekt.Keys)) { $tabelle[[string]$schluessel] = ConvertTo-HT $objekt[$schluessel] }
        return $tabelle
    }
    if ($objekt.GetType().FullName -eq 'System.Management.Automation.PSCustomObject') {
        $tabelle = @{}
        foreach ($eigenschaft in $objekt.PSObject.Properties) { $tabelle[$eigenschaft.Name] = ConvertTo-HT $eigenschaft.Value }
        return $tabelle
    }
    if ($objekt -is [System.Collections.IEnumerable]) {
        $liste = New-Object System.Collections.ArrayList
        foreach ($element in $objekt) { [void]$liste.Add((ConvertTo-HT $element)) }
        return ,($liste.ToArray())
    }
    return $objekt
}

function Copy-Tief($objekt) {
    if ($null -eq $objekt) { return $null }
    return ConvertTo-HT (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $objekt -Depth 14))
}

function Write-DateiSicher([string]$pfad, [string]$inhalt) {
    $bytes = $Script:Utf8OhneBom.GetBytes($inhalt)
    # Erst vollständig in eine Nebendatei schreiben, dann tauschen: Ein Absturz mitten im Schreiben
    # hinterlässt so nie eine leere oder halbe Datei.
    $neu = $pfad + '.neu'
    $strom = New-Object System.IO.FileStream($neu, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::WriteThrough)
    try {
        $strom.Write($bytes, 0, $bytes.Length)
        $strom.Flush($true)
    } finally {
        $strom.Dispose()
    }
    try {
        if ([System.IO.File]::Exists($pfad)) { [System.IO.File]::Replace($neu, $pfad, [System.Management.Automation.Language.NullString]::Value) }
        else { [System.IO.File]::Move($neu, $pfad) }
    } catch {
        # Tausch nicht möglich (etwa kurz gesperrt): wie bisher direkt überschreiben.
        [System.IO.File]::Copy($neu, $pfad, $true)
        [System.IO.File]::Delete($neu)
    }
}

function Write-Json([string]$pfad, $objekt) {
    Write-DateiSicher $pfad (ConvertTo-Json -InputObject $objekt -Depth 14)
}

function Read-Json([string]$pfad) {
    if (-not (Test-Path -LiteralPath $pfad)) { return $null }
    try {
        $text = Read-TextGeteilt $pfad
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        return ConvertTo-HT (ConvertFrom-Json -InputObject $text)
    } catch {
        return $null
    }
}

function Read-TextGeteilt([string]$pfad) {
    if (-not (Test-Path -LiteralPath $pfad)) { return '' }
    $strom = [System.IO.File]::Open($pfad, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    try {
        $leser = New-Object System.IO.StreamReader($strom, [System.Text.Encoding]::UTF8)
        return $leser.ReadToEnd()
    } finally {
        $strom.Dispose()
    }
}

function Limit-Zahl($wert, [int]$min, [int]$max, [int]$standard) {
    $zahl = 0
    $text = [string]$wert
    if ($wert -is [double] -or $wert -is [decimal]) { $text = ([int][Math]::Round([double]$wert)).ToString() }
    if (-not [int]::TryParse($text, [ref]$zahl)) { return $standard }
    return [Math]::Max($min, [Math]::Min($max, $zahl))
}

function ConvertTo-Bool($wert, [bool]$standard) {
    if ($wert -is [bool]) { return $wert }
    if ($null -eq $wert) { return $standard }
    if ($wert -is [string]) {
        if ($wert -eq 'true') { return $true }
        if ($wert -eq 'false') { return $false }
        return $standard
    }
    return [bool]$wert
}

$Script:Ereignisse = New-Object System.Collections.ArrayList
$Script:EreignisId = 0

function Write-Ereignis([string]$typ, [string]$text, $kern = $null) {
    $Script:EreignisId++
    $eintrag = @{ id = $Script:EreignisId; zeit = Get-Zeitstempel; typ = $typ; text = $text; kern = $kern }
    [void]$Script:Ereignisse.Add($eintrag)
    if ($Script:Ereignisse.Count -gt 600) { $Script:Ereignisse.RemoveRange(0, 100) }
    $farbe = 'Gray'
    switch ($typ) {
        'fehler'  { $farbe = 'Red' }
        'warnung' { $farbe = 'Yellow' }
        'ok'      { $farbe = 'Green' }
        'schritt' { $farbe = 'Cyan' }
    }
    Write-Host ('[' + [DateTime]::Now.ToString('HH:mm:ss') + '] ' + $text) -ForegroundColor $farbe
    Write-Log $typ $text
    if ($Script:Lauf -and $Script:Lauf.logDatei) {
        try {
            $zeile = (Get-Zeitstempel) + '  ' + $typ.PadRight(8) + ' ' + $text + [Environment]::NewLine
            [System.IO.File]::AppendAllText([string]$Script:Lauf.logDatei, $zeile, $Script:Utf8OhneBom)
        } catch { }
    }
}

# ---------------------------------------------------------------- Log-Datei
# Je Tag eine Textdatei im Ordner „protokolle“ (ZenStep_2026-11-15.txt bzw. CoreStep_2026-11-15.txt): Systemangaben
# beim Start, der Stand danach, jedes Ereignis, abgelehnte Anfragen und interne Fehler mit Fundstelle. Zum Weitergeben,
# wenn etwas nicht stimmt. Das Log darf das Programm nie stören, deshalb wird jeder Fehler beim Schreiben verschluckt.

$Script:Utf8MitBom = New-Object System.Text.UTF8Encoding($true)
$Script:LogPuffer = New-Object System.Collections.ArrayList
$Script:LogDatei = $null
$Script:LogStart = [DateTime]::Now
$Script:LogWiederholung = @{ text = ''; zeit = [DateTime]::MinValue; anzahl = 0; typ = '' }

function Get-LogPfad {
    if (-not $Script:Cpu) { return $null }
    return (Join-Path $Pfade.Protokolle ([string]$Script:Cpu.marke + '_' + [DateTime]::Now.ToString('yyyy-MM-dd', $Script:Invariant) + '.txt'))
}

function Add-LogText([string]$text) {
    $pfad = Get-LogPfad
    if (-not $pfad) { [void]$Script:LogPuffer.Add($text); return }
    # Nach Mitternacht geht es in der Datei des neuen Tages weiter, mit einem Kopf, damit sie für sich verständlich ist.
    if ($Script:LogDatei -and $pfad -ne $Script:LogDatei) {
        $text = '==== ' + $Script:Cpu.marke + ' v' + $Script:Version + ', Fortsetzung der Sitzung vom ' + $Script:LogStart.ToString('dd.MM.yyyy HH:mm:ss', $Script:Invariant) + ' ====' + [Environment]::NewLine + $text
    }
    $Script:LogDatei = $pfad
    # Nur wenn die Datei gerade belegt ist (etwa durch das Profil nach der Anmeldung), kurz warten und nochmal versuchen.
    for ($versuch = 0; $versuch -lt 3; $versuch++) {
        try { [System.IO.File]::AppendAllText($pfad, $text, $Script:Utf8MitBom); return } catch {
            $innen = $_.Exception
            while ($null -ne $innen.InnerException) { $innen = $innen.InnerException }
            if (-not ($innen -is [System.IO.IOException])) { return }
            Start-Sleep -Milliseconds 30
        }
    }
}

function Write-Log([string]$typ, [string]$text) {
    try { Add-LogText ([DateTime]::Now.ToString('HH:mm:ss', $Script:Invariant) + '  ' + $typ.PadRight(8) + ' ' + $text + [Environment]::NewLine) } catch { }
}

# Fundstelle eines Fehlers: Aufrufkette mit Zeilennummern, ohne Pfade, etwa „Set-AufschlagWert:2745 < Set-Aufschlag:2763“.
function Get-FehlerOrt($fehler) {
    try {
        # Die Zeilen lauten je nach Sprache „at Name, Pfad: line 12“ oder „bei Name, Pfad: Zeile 12“.
        $kette = @(([string]$fehler.ScriptStackTrace) -split "`r?`n" | ForEach-Object { if ($_ -match '^\s*\S+\s+(.+?),\s.*:\s*\S+\s+(\d+)\s*$' -and $Matches[1] -ne '<ScriptBlock>') { $Matches[1] + ':' + $Matches[2] } })
        if ($kette.Count -gt 0) { return (($kette | Select-Object -First 6) -join ' < ') }
        $zeile = [int]$fehler.InvocationInfo.ScriptLineNumber
        if ($zeile -gt 0) { return ('Zeile ' + $zeile) }
    } catch { }
    return ''
}

function Write-LogFundort($fehler) {
    $ort = Get-FehlerOrt $fehler
    if ($ort) { Write-Log 'fundort' $ort }
}

# Abgelehnte Anfragen mit Fundstelle. Dieselbe Meldung kurz hintereinander (etwa bei jeder Statusabfrage) nur einmal, dann gezählt.
function Write-LogFehler([string]$typ, [string]$text, $fehler) {
    try {
        $w = $Script:LogWiederholung
        $jetzt = [DateTime]::Now
        if ($text -eq $w.text -and ($jetzt - $w.zeit).TotalMinutes -lt 10) { $w.anzahl = [int]$w.anzahl + 1; return }
        if ([int]$w.anzahl -gt 0) { Write-Log $w.typ ('… noch ' + $w.anzahl + ' Mal: ' + $w.text) }
        $w.text = $text; $w.zeit = $jetzt; $w.anzahl = 0; $w.typ = $typ
        $ort = ''
        if ($null -ne $fehler) { $ort = Get-FehlerOrt $fehler }
        if ($ort) { $text += ' [' + $ort + ']' }
        Write-Log $typ $text
    } catch { }
}

# Kopf einer Sitzung: Version, Art des Starts und das System.
function Start-Log([string]$art) {
    $Script:LogStart = [DateTime]::Now
    Add-LogText ([Environment]::NewLine + '==== ' + $Cpu.marke + ' v' + $Script:Version + ', ' + $art + ', ' + $Script:LogStart.ToString('dd.MM.yyyy HH:mm:ss', $Script:Invariant) + ' ====' + [Environment]::NewLine)
    if ($Script:LogPuffer.Count -gt 0) { Add-LogText ($Script:LogPuffer -join ''); $Script:LogPuffer.Clear() }
    $system = @($Cpu.name + ' (' + $Cpu.kerne + ' Kerne, ' + $Cpu.threads + ' Threads, ' + $Cpu.generation + ')')
    try {
        $board = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction Stop | Select-Object -First 1
        $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop | Select-Object -First 1
        $text = ([string]$board.Manufacturer + ' ' + [string]$board.Product).Trim() + ', BIOS ' + [string]$bios.SMBIOSBIOSVersion
        if ($bios.ReleaseDate -is [DateTime]) { $text += ' vom ' + $bios.ReleaseDate.ToString('dd.MM.yyyy', $Script:Invariant) }
        $system += $text
    } catch { }
    try {
        $nt = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $system += ('Windows Build ' + $nt.CurrentBuild + '.' + $nt.UBR)
    } catch { }
    $system += ('PowerShell ' + $PSVersionTable.PSVersion)
    Write-Log 'system' ($system -join ' | ')
    if ($Script:NativeFehler) { Write-Log 'fehler' ('Native Hilfen nicht verfügbar: ' + $Script:NativeFehler) }
}

# Stand nach dem Start in einer Zeile: was das Programm vorfindet.
function Write-LogStand {
    try {
        $teile = @()
        $v = $Script:Vor
        $fehlt = @()
        if ($Cpu.intel) {
            if ($v.pawnio) { $teile += ('PawnIO ' + $v.pawnioVersion) } else { $fehlt += 'PawnIO' }
            if (-not $v.intelModul) { $fehlt += 'IntelMSR.bin' }
            $vbs = 'VBS aus'
            if ($Script:Intel.vbs) { $vbs = 'VBS an' }
            if ($Script:Intel.speicherintegritaet) { $vbs += ', Speicherintegrität an' }
            $teile += $vbs
            if ($Script:Intel.fehler) { $teile += [string]$Script:Intel.fehler } elseif ($Script:Intel.mailbox) { $teile += 'Mailbox erreichbar' }
            if ($Script:FabricBios -and $Script:FabricBios.text) { $teile += ('laut BIOS ' + $Script:FabricBios.text) }
            $werk = $Script:Intel.werk
            if ($werk) {
                $werkTakt = @($werk.takt)
                $teile += ('Werkstakt ' + ((@(for ($i = 0; $i -lt $werkTakt.Count; $i++) { [string]$Cpu.einheiten[$i].kurz + ' x' + $werkTakt[$i] })) -join ', '))
                $takt = @($Script:TaktCache.takt)
                if ($takt.Count -eq $werkTakt.Count -and -not (Test-CoGleich $takt $werkTakt)) { $teile += ('Takt jetzt ' + ((@(for ($i = 0; $i -lt $takt.Count; $i++) { [string]$Cpu.einheiten[$i].kurz + ' x' + $takt[$i] })) -join ', ')) }
                if ($null -ne $werk.pl1 -and $null -ne $werk.pl2) { $teile += ('PL1 ' + [Math]::Round([double]$werk.pl1) + ' W, PL2 ' + [Math]::Round([double]$werk.pl2) + ' W') }
            }
            $mv = Get-AufschlagMv
            if ($null -ne $mv) {
                $vorzeichen = ''
                if ([int]$mv -gt 0) { $vorzeichen = '+' }
                $teile += ('Aufschlag ' + $vorzeichen + $mv + ' mV')
            }
            $grenze = Get-IntelTurboGrenze
            if ($null -ne $grenze) { $teile += ('Turbo-Grenze x' + $grenze) }
        } else {
            if (-not $v.smu) { $fehlt += 'ZenStates-Core' }
            if ($Script:CoCache.fehler) { $teile += ('CO: ' + [string]$Script:CoCache.fehler) }
            elseif ($null -ne $Script:CoCache.werte) { $teile += ('CO jetzt ' + ((@($Script:CoCache.werte) | ForEach-Object { Format-Co $_ }) -join ', ')) }
        }
        if (-not $v.yc) { $fehlt += 'y-cruncher' }
        if (-not $v.p95) { $fehlt += 'Prime95' }
        if (-not $v.apicid) { $fehlt += 'APICID.exe' }
        if ($fehlt.Count -gt 0) { $teile += ('fehlt: ' + ($fehlt -join ', ')) }
        if ($Script:Lauf) { $teile += ('Lauf ' + [string]$Script:Lauf.modus + ' (' + [string]$Script:Lauf.status + ')') }
        if ($Script:PortAktiv) { $teile += ('Port ' + $Script:PortAktiv) }
        Write-Log 'stand' ($teile -join ' | ')
    } catch {
        Write-Log 'stand' ('nicht vollständig lesbar: ' + $_.Exception.Message)
    }
}

function Invoke-Programm([string]$exe, [string]$argumente, [int]$zeitlimitMs = 15000) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $argumente
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = Split-Path -Parent $exe
    $prozess = [System.Diagnostics.Process]::Start($psi)
    $ausgabe = $prozess.StandardOutput.ReadToEndAsync()
    $fehlerausgabe = $prozess.StandardError.ReadToEndAsync()
    if (-not $prozess.WaitForExit($zeitlimitMs)) {
        try { $prozess.Kill() } catch { }
        throw ('Zeitüberschreitung bei ' + (Split-Path -Leaf $exe) + '.')
    }
    $prozess.WaitForExit()
    $ergebnis = @{ code = $prozess.ExitCode; out = [string]$ausgabe.Result; err = [string]$fehlerausgabe.Result }
    $prozess.Dispose()
    return $ergebnis
}

# ============================================================== Prozessor

function Get-CpuInfo {
    $prozessoren = @(Get-CimInstance -ClassName Win32_Processor)
    $erster = $prozessoren[0]
    $name = (([string]$erster.Name).Trim()) -replace '\s+', ' '
    $kerne = [int](($prozessoren | Measure-Object -Property NumberOfCores -Sum).Sum)
    $threads = [int](($prozessoren | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum)
    $amd = (([string]$erster.Manufacturer) -match 'AMD') -or ($name -match 'AMD')
    $serie = 0
    if ($name -match 'Ryzen\s+(?:\d+\s+)?(?:PRO\s+)?(\d)\d{3}') { $serie = [int]$Matches[1] }
    $generation = 'unbekannt'
    $coMin = -30
    switch ($serie) {
        9 { $generation = 'Zen 5'; $coMin = -50 }
        8 { $generation = 'Zen 4'; $coMin = -50 }
        7 { $generation = 'Zen 4'; $coMin = -50 }
        5 { $generation = 'Zen 3' }
        3 { $generation = 'Zen 2' }
    }
    $ccds = 1
    if ($kerne -gt 8) { $ccds = 2 }
    $intel = (-not $amd) -and ((([string]$erster.Manufacturer) -match 'Intel') -or ($name -match 'Intel'))
    $info = @{
        name        = $name
        kerne       = $kerne
        threads     = $threads
        smt         = ($threads -gt $kerne)
        amd         = $amd
        intel       = $intel
        marke       = 'ZenStep'
        generation  = $generation
        ccds        = $ccds
        kerneProCcd = [int][Math]::Ceiling($kerne / $ccds)
        coMin       = $coMin
        coMax       = 30
        einheitenAnzahl = $kerne
    }
    if ($intel) { Add-IntelTopologie $info }
    return $info
}

function Get-IntelGeneration([string]$name) {
    if ($name -match 'Ultra\s+\d\s+2\d\dV') { return 'Lunar Lake' }
    if ($name -match 'Ultra\s+\d\s+2\d\d') { return 'Arrow Lake' }
    if ($name -match 'Ultra\s+\d\s+1\d\d') { return 'Meteor Lake' }
    if ($name -match 'i\d-1[34]\d{3}') { return 'Raptor Lake' }
    if ($name -match 'i\d-12\d{3}') { return 'Alder Lake' }
    return 'unbekannt'
}

# Intel (CoreStep): Die Einheiten des Laufs stammen aus der Topologie von Windows. Jeder P-Kern ist eine Einheit,
# die E-Kerne bilden je L2-Cache eine Gruppe, denn Takt und Spannung gelten dort für alle Kerne der Gruppe.
# Die Werte des Laufs sind bei Intel Stufen unter dem Werkstakt (Stufe = Werk minus Multiplikator).
function Add-IntelTopologie($info) {
    $info.marke = 'CoreStep'
    $info.generation = Get-IntelGeneration ([string]$info.name)
    $info.coMin = -15
    $info.coMax = 15
    $info.einheiten = @()
    $info.einheitenAnzahl = 0
    if (-not $Script:NativeOk) { return }
    $lpListe = @()
    try { $lpListe = @([IntelSteuerung]::Kerne()) } catch { return }
    $physisch = @{}
    foreach ($eintrag in $lpListe) {
        $nummer = [int]$eintrag.Kern
        if (-not $physisch.ContainsKey($nummer)) { $physisch[$nummer] = @{ lps = (New-Object System.Collections.ArrayList); p = [bool]$eintrag.PKern; l2 = [int]$eintrag.L2Gruppe } }
        [void]$physisch[$nummer].lps.Add([int]$eintrag.Lp)
    }
    $kernListe = @($physisch.Values | ForEach-Object { @{ lps = @($_.lps | Sort-Object); p = $_.p; l2 = $_.l2 } } | Sort-Object { [int]$_.lps[0] })
    $einheiten = New-Object System.Collections.ArrayList
    $pNummer = 0
    foreach ($k in @($kernListe | Where-Object { $_.p })) {
        [void]$einheiten.Add(@{ art = 'P'; name = ('P-Kern ' + $pNummer); kurz = ('P' + $pNummer); kerne = @(@{ lps = $k.lps }); lps = $k.lps })
        $pNummer++
    }
    $gruppen = New-Object System.Collections.ArrayList
    $eAnzahl = 0
    foreach ($k in @($kernListe | Where-Object { -not $_.p })) {
        $eAnzahl++
        $gruppe = $null
        if ($k.l2 -ge 0) { foreach ($g in $gruppen) { if ($g.l2 -eq $k.l2) { $gruppe = $g } } }
        if ($null -eq $gruppe) { $gruppe = @{ l2 = $k.l2; kerne = (New-Object System.Collections.ArrayList) }; [void]$gruppen.Add($gruppe) }
        [void]$gruppe.kerne.Add(@{ lps = $k.lps })
    }
    $eNummer = 1
    foreach ($g in $gruppen) {
        $lps = @($g.kerne | ForEach-Object { $_.lps } | Sort-Object)
        [void]$einheiten.Add(@{ art = 'E'; name = ('E-Gruppe ' + $eNummer); kurz = ('E' + $eNummer); kerne = @($g.kerne.ToArray()); lps = $lps })
        $eNummer++
    }
    for ($i = 0; $i -lt $einheiten.Count; $i++) { $einheiten[$i].index = $i }
    $info.einheiten = $einheiten.ToArray()
    $info.einheitenAnzahl = $einheiten.Count
    $info.pKerne = $pNummer
    $info.eKerne = $eAnzahl
    $info.eGruppen = $gruppen.Count
}

function Get-EinheitName([int]$index) {
    if ($Cpu.intel -and $index -ge 0 -and $index -lt @($Cpu.einheiten).Count) { return [string]$Cpu.einheiten[$index].name }
    return ('Kern ' + $index)
}

function Get-LpName([int]$lp) {
    $index = Get-EinheitVonLp $lp
    if ($null -eq $index) { return ('LP ' + $lp) }
    $e = $Cpu.einheiten[$index]
    if ($e.art -eq 'E') { return ([string]$e.name + ', LP ' + $lp) }
    return [string]$e.name
}

# Erster logischer Prozessor je Einheit: Dort wird bei Intel der Takt gelesen und gesetzt (bei E-Gruppen gilt er für alle).
function Get-IntelEinheitLps {
    return [int[]]@($Cpu.einheiten | ForEach-Object { [int]$_.lps[0] })
}

# Logische Prozessoren für den Test eines Kerns einer Einheit (bei E-Gruppen: Kern $teil der Gruppe).
function Get-IntelTestLps([int]$einheit, [int]$teil, [int]$threads) {
    $e = $Cpu.einheiten[$einheit]
    $kerne = @($e.kerne)
    if ($teil -lt 0 -or $teil -ge $kerne.Count) { $teil = 0 }
    $lps = @($kerne[$teil].lps)
    if ($threads -lt 2 -or $lps.Count -lt 2) { return ,@([int]$lps[0]) }
    return ,@([int]$lps[0], [int]$lps[1])
}

# Logische Prozessoren eines Kerns (Windows nummeriert bei SMT 2k und 2k+1)
function Get-KernLps([int]$kern, [int]$threads) {
    if ($Cpu.smt) {
        $erster = 2 * $kern
        if ($threads -ge 2) { return ,@($erster, ($erster + 1)) }
        return ,@($erster)
    }
    return ,@($kern)
}

function Get-EinheitVonLp([int]$lp) {
    foreach ($e in @($Cpu.einheiten)) { if (@($e.lps) -contains $lp) { return [int]$e.index } }
    return $null
}

function Get-ApicZuordnung {
    $zuordnung = @{}
    $quelle = 'Annahme'
    if (Test-Path -LiteralPath $Pfade.Apic) {
        try {
            $ergebnis = Invoke-Programm $Pfade.Apic '' 10000
            foreach ($zeile in ($ergebnis.out -split "`r?`n")) {
                if ($zeile -match 'Logical CPU\s+(\d+)\s+-\s+Physical Core\s+(\d+)\s+-\s+APIC ID\s+(\d+)') {
                    if ($Cpu.intel) {
                        # Intel: WHEA-Meldungen der Einheit des logischen Prozessors zuordnen.
                        $einheit = Get-EinheitVonLp ([int]$Matches[1])
                        if ($null -ne $einheit) { $zuordnung[[string][int]$Matches[3]] = $einheit }
                    } else {
                        $zuordnung[[string][int]$Matches[3]] = [int]$Matches[2]
                    }
                }
            }
            if ($zuordnung.Count -gt 0) { $quelle = 'APICID.exe' }
        } catch { }
    }
    if ($zuordnung.Count -eq 0 -and $Cpu.intel) { $quelle = 'keine' }
    if ($zuordnung.Count -eq 0 -and -not $Cpu.intel) {
        $proCcd = [int]$Cpu.kerneProCcd
        for ($kern = 0; $kern -lt $Cpu.kerne; $kern++) {
            $ccd = [int][Math]::Floor($kern / $proCcd)
            $imCcd = $kern % $proCcd
            if ($Cpu.smt) {
                $zuordnung[[string]($ccd * 16 + $imCcd * 2)] = $kern
                $zuordnung[[string]($ccd * 16 + $imCcd * 2 + 1)] = $kern
            } else {
                $zuordnung[[string]($ccd * 8 + $imCcd)] = $kern
            }
        }
    }
    $Script:ApicZuKern = $zuordnung
    $Script:ApicQuelle = $quelle
}

# ============================================================== Einstellungen

function Get-StandardEinstellungen {
    # Intel: Stufen zu 100 MHz statt CO-Punkte; gesucht wird einzeln über und unter dem Werkstakt.
    $grob = 5; $unten = [int]$Cpu.coMin; $oben = 0; $abstand = 2
    # Intel ohne Sicherheitsabstand: Ergebnis ist der letzte bestandene Multiplikator, abgesichert durch Endprüfung und Volllast.
    if ($Cpu.intel) { $grob = 1; $unten = -6; $oben = 6; $abstand = 0 }
    return @{
        programm        = 'ycruncher'
        threads         = 1
        reihenfolge     = 'alternierend'
        kerne           = @()
        laufzeitModus   = 'auto'
        laufzeitMinuten = 6
        ycruncher       = @{ binary = 'auto'; tests = @('BKT', 'BBP', 'SFTv4', 'SNT', 'SVT', 'FFTv4', 'N63', 'VT3'); sekundenProTest = 60 }
        prime95         = @{ modus = 'SSE'; fft = 'Huge'; fftMin = 4; fftMax = 8192 }
        automatik       = @{
            startwert          = 'aktuell'
            eigeneWerte        = ''
            grobSchritt        = $grob
            feinSchritt        = 1
            untereGrenze       = $unten
            obereGrenze        = $oben
            sicherheitsabstand = $abstand
            andereKerne        = 'start'
            validierungsZyklen = 1
            volllastMinuten    = 10
            fehlerWiederholen  = $true
            endwerteAnwenden   = $true
        }
        pruefen         = @{ zyklen = 1; beiFehlerAnhalten = $false; nurUebertaktet = $true }
        lastwechsel     = @{ aktiv = $true }
        codetest        = @{ compiler = $true; volllastMinuten = 60 }
        whea            = @{ aktiv = $true; alsFehler = $true }
        grenzen         = @{ temperatur = 0 }
        fortsetzen      = @{ aktiv = $true; countdown = 60 }
        abbruchWiederherstellen = $true
        benchmark       = @{ binary = 'auto'; einzelGroesse = '100m'; mehrGroesse = '1b' }
        fern            = @{ aktiv = $false; port = 8510 }
    }
}

function Merge-Tabelle($basis, $neu) {
    if (-not ($neu -is [hashtable])) { return $basis }
    foreach ($schluessel in @($basis.Keys)) {
        if (-not $neu.ContainsKey($schluessel)) { continue }
        $alt = $basis[$schluessel]
        $wert = $neu[$schluessel]
        if ($alt -is [hashtable]) {
            if ($wert -is [hashtable]) { $basis[$schluessel] = Merge-Tabelle $alt $wert }
            continue
        }
        $basis[$schluessel] = $wert
    }
    return $basis
}

$Script:YcTests = @('BKT', 'BBP', 'SFTv4', 'SNT', 'SVT', 'FFTv4', 'N63', 'VT3')
$Script:BenchGroessen = @('25m', '50m', '100m', '250m', '500m', '1b', '2.5b', '5b')

function Test-Einstellungen($e) {
    if (@('ycruncher', 'prime95', 'codetest') -notcontains [string]$e.programm) { $e.programm = 'ycruncher' }
    $e.threads = Limit-Zahl $e.threads 1 2 1
    if (-not $Cpu.smt) { $e.threads = 1 }
    if (@('sequenziell', 'alternierend', 'zufaellig') -notcontains [string]$e.reihenfolge) { $e.reihenfolge = 'alternierend' }
    $e.kerne = @(@($e.kerne) | Where-Object { $null -ne $_ } | ForEach-Object { Limit-Zahl $_ -1 100000 -1 } | Where-Object { $_ -ge 0 -and $_ -lt [int]$Cpu.einheitenAnzahl } | Sort-Object -Unique)
    if (@('auto', 'minuten') -notcontains [string]$e.laufzeitModus) { $e.laufzeitModus = 'auto' }
    $e.laufzeitMinuten = Limit-Zahl $e.laufzeitMinuten 1 240 6

    $auswahl = @(@($e.ycruncher.tests) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    $tests = @($Script:YcTests | Where-Object { $auswahl -contains $_ })
    if ($tests.Count -eq 0) { $tests = @($Script:YcTests) }
    $e.ycruncher.tests = $tests
    $e.ycruncher.sekundenProTest = Limit-Zahl $e.ycruncher.sekundenProTest 10 3600 60
    $binary = [string]$e.ycruncher.binary
    if ($binary -ne 'auto' -and $binary -notmatch '^\d\d-[A-Za-z0-9 ~\-]+$') { $e.ycruncher.binary = 'auto' }

    if (@('SSE', 'AVX', 'AVX2', 'AVX512') -notcontains [string]$e.prime95.modus) { $e.prime95.modus = 'SSE' }
    if (@('Smallest', 'Small', 'Large', 'Huge', 'All', 'Moderate', 'Heavy', 'HeavyShort', 'Eigener') -notcontains [string]$e.prime95.fft) { $e.prime95.fft = 'Huge' }
    $e.prime95.fftMin = Limit-Zahl $e.prime95.fftMin 4 65536 4
    $e.prime95.fftMax = Limit-Zahl $e.prime95.fftMax 4 65536 8192
    if ($e.prime95.fftMax -lt $e.prime95.fftMin) { $e.prime95.fftMax = $e.prime95.fftMin }

    $a = $e.automatik
    if (@('aktuell', 'null', 'eigen') -notcontains [string]$a.startwert) { $a.startwert = 'aktuell' }
    $a.eigeneWerte = [string]$a.eigeneWerte
    $standard = Get-StandardEinstellungen
    $obenMin = -30
    if ($Cpu.intel) { $obenMin = [int]$Cpu.coMin }
    $a.grobSchritt = Limit-Zahl $a.grobSchritt 1 25 ([int]$standard.automatik.grobSchritt)
    $a.feinSchritt = Limit-Zahl $a.feinSchritt 1 10 1
    $a.untereGrenze = Limit-Zahl $a.untereGrenze ([int]$Cpu.coMin) 0 ([int]$standard.automatik.untereGrenze)
    $a.obereGrenze = Limit-Zahl $a.obereGrenze $obenMin ([int]$Cpu.coMax) ([int]$standard.automatik.obereGrenze)
    if ($a.obereGrenze -le $a.untereGrenze) { $a.obereGrenze = $a.untereGrenze + 1 }
    $a.sicherheitsabstand = Limit-Zahl $a.sicherheitsabstand 0 10 ([int]$standard.automatik.sicherheitsabstand)
    if ($Cpu.intel) { $a.sicherheitsabstand = 0 }
    if (@('start', 'null', 'stabil') -notcontains [string]$a.andereKerne) { $a.andereKerne = 'start' }
    $a.validierungsZyklen = Limit-Zahl $a.validierungsZyklen 0 20 1
    $a.volllastMinuten = Limit-Zahl $a.volllastMinuten 0 240 10
    $a.fehlerWiederholen = ConvertTo-Bool $a.fehlerWiederholen $true
    $a.endwerteAnwenden = ConvertTo-Bool $a.endwerteAnwenden $true

    $e.pruefen.zyklen = Limit-Zahl $e.pruefen.zyklen 0 10000 1
    $e.pruefen.beiFehlerAnhalten = ConvertTo-Bool $e.pruefen.beiFehlerAnhalten $false
    $e.pruefen.nurUebertaktet = ConvertTo-Bool $e.pruefen.nurUebertaktet $true
    $e.lastwechsel.aktiv = ConvertTo-Bool $e.lastwechsel.aktiv $true
    $e.codetest.compiler = ConvertTo-Bool $e.codetest.compiler $true
    $e.codetest.volllastMinuten = Limit-Zahl $e.codetest.volllastMinuten 0 1440 60
    $e.whea.aktiv = ConvertTo-Bool $e.whea.aktiv $true
    $e.whea.alsFehler = ConvertTo-Bool $e.whea.alsFehler $true
    $e.grenzen.temperatur = Limit-Zahl $e.grenzen.temperatur 0 110 0
    if ($e.grenzen.temperatur -gt 0 -and $e.grenzen.temperatur -lt 60) { $e.grenzen.temperatur = 60 }
    $e.fortsetzen.aktiv = ConvertTo-Bool $e.fortsetzen.aktiv $true
    $e.fortsetzen.countdown = Limit-Zahl $e.fortsetzen.countdown 10 900 60
    $e.abbruchWiederherstellen = ConvertTo-Bool $e.abbruchWiederherstellen $true

    $binary = [string]$e.benchmark.binary
    if ($binary -ne 'auto' -and $binary -notmatch '^\d\d-[A-Za-z0-9 ~\-]+$') { $e.benchmark.binary = 'auto' }
    if ($Script:BenchGroessen -notcontains [string]$e.benchmark.einzelGroesse) { $e.benchmark.einzelGroesse = '100m' }
    if ($Script:BenchGroessen -notcontains [string]$e.benchmark.mehrGroesse) { $e.benchmark.mehrGroesse = '1b' }

    # Fernanzeige: eigener Port, nicht im Bereich der Oberfläche (Startport bis +9).
    $e.fern.aktiv = ConvertTo-Bool $e.fern.aktiv $false
    $e.fern.port = Limit-Zahl $e.fern.port 1024 65535 8510
    if ($e.fern.port -ge $Port -and $e.fern.port -le $Port + 9) { $e.fern.port = $Port + 15 }
}

function Read-Einstellungen {
    $einst = Get-StandardEinstellungen
    $gespeichert = Read-Json $Pfade.Einst
    if ($gespeichert) {
        $einst = Merge-Tabelle $einst $gespeichert
        # Bis v0.38 galt die Volllastzeit der Automatik auch für den Code-Test. Wer sie geändert hatte, behält seinen Wert.
        $alt = $gespeichert.automatik
        $code = $gespeichert.codetest
        $hatEigene = ($code -is [hashtable] -and $code.ContainsKey('volllastMinuten'))
        if (-not $hatEigene -and $alt -is [hashtable] -and $alt.ContainsKey('volllastMinuten')) {
            $minuten = Limit-Zahl $alt.volllastMinuten 0 240 10
            if ($minuten -ne 10) { $einst.codetest.volllastMinuten = $minuten }
        }
    }
    Test-Einstellungen $einst
    return $einst
}

function Save-Einstellungen($neu) {
    if (-not ($neu -is [hashtable])) { throw 'Ungültige Einstellungen.' }
    $einst = Get-StandardEinstellungen
    $einst = Merge-Tabelle $einst (Copy-Tief $Script:Einst)
    $einst = Merge-Tabelle $einst $neu
    Test-Einstellungen $einst
    $Script:Einst = $einst
    Write-Json $Pfade.Einst $einst
    $Script:EinstVersion++
}

# ============================================================== Voraussetzungen

function Get-YcBinaries {
    if (-not (Test-Path -LiteralPath $Pfade.YcBin)) { return @() }
    return @(Get-ChildItem -LiteralPath $Pfade.YcBin -Filter '*.exe' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName } | Where-Object { $_ -match '^\d\d-' } | Sort-Object)
}

function Test-PawnIo {
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO') { return $true }
    return ($null -ne (Get-Service -Name 'PawnIO' -ErrorAction SilentlyContinue))
}

function Get-PawnIoVersion {
    try { return [string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO' -Name 'DisplayVersion' -ErrorAction Stop).DisplayVersion } catch { return '' }
}

function Update-Voraussetzungen([switch]$Erzwingen) {
    $jetzt = [DateTime]::Now
    if (-not $Erzwingen -and $Script:VorZeit -and ($jetzt - $Script:VorZeit).TotalSeconds -lt 20) { return }
    $Script:VorZeit = $jetzt
    $binaries = @(Get-YcBinaries)
    $Script:Vor = @{
        admin         = $true
        pawnio        = (Test-PawnIo)
        pawnioVersion = (Get-PawnIoVersion)
        yc            = ($binaries.Count -gt 0)
        ycBinaries    = $binaries
        p95           = (Test-Path -LiteralPath $Pfade.P95)
        smu           = ((Test-Path -LiteralPath $Pfade.ZenDll) -and (Test-Path -LiteralPath $Pfade.Inpout))
        apicid        = (Test-Path -LiteralPath $Pfade.Apic)
        zaehler       = $Script:ZaehlerArt
        native        = $Script:NativeOk
        intelModul    = (Test-Path -LiteralPath $Pfade.IntelModul)
        codetest      = (Test-Path -LiteralPath $Pfade.CodeTest)
        compiler      = [string](Find-Compiler).pfad
        compilerName  = [string](Find-Compiler).name
    }
}

# Compiler für den Code-Test: cl.exe aus Visual Studio, wenn installiert, sonst der mitgelieferte GCC (cc1.exe).
function Find-Compiler {
    $msvc = Find-Msvc
    if ($msvc.pfad) { return @{ art = 'msvc'; pfad = [string]$msvc.pfad; name = ('cl.exe ' + $msvc.version).Trim() } }
    if (Test-Path -LiteralPath $Pfade.Gcc) {
        $version = ''
        try { $version = ([System.IO.File]::ReadAllText((Join-Path (Split-Path -Parent $Pfade.Gcc) 'version.txt'))).Trim() } catch { }
        return @{ art = 'gcc'; pfad = [string]$Pfade.Gcc; name = ('GCC ' + $version).Trim() + ' (mitgeliefert)' }
    }
    return @{ art = ''; pfad = ''; name = '' }
}

# Visual-Studio-Compiler (cl.exe, 64 Bit) für den Code-Test suchen. Das Ergebnis bleibt bis zum Neustart gemerkt.
function Find-Msvc {
    if ($null -ne $Script:Msvc) { return $Script:Msvc }
    $Script:Msvc = @{ pfad = ''; version = '' }
    try {
        $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
        if (Test-Path -LiteralPath $vswhere) {
            $treffer = @(& $vswhere -latest -products '*' -requires 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' -find 'VC\Tools\MSVC\**\bin\Hostx64\x64\cl.exe' 2>$null)
            $cl = @($treffer | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Sort-Object { [string]$_ }) | Select-Object -Last 1
            if ($cl) {
                $Script:Msvc.pfad = [string]$cl
                if ([string]$cl -match '\\MSVC\\([0-9.]+)\\') { $Script:Msvc.version = $Matches[1] }
            }
        }
    } catch { }
    return $Script:Msvc
}

# ============================================================== Messwerte (Takt und Last je Kern)

function Initialize-Zaehler {
    $Script:ZaehlerArt = 'keine'
    $Script:ZPerf = @()
    $Script:ZZeit = @()
    $Script:ZNenn = @()
    try {
        $perf = New-Object System.Collections.ArrayList
        $zeit = New-Object System.Collections.ArrayList
        $nenn = New-Object System.Collections.ArrayList
        for ($lp = 0; $lp -lt $Cpu.threads; $lp++) {
            $instanz = '0,' + $lp
            [void]$perf.Add((New-Object System.Diagnostics.PerformanceCounter('Processor Information', '% Processor Performance', $instanz, $true)))
            [void]$zeit.Add((New-Object System.Diagnostics.PerformanceCounter('Processor Information', '% Processor Time', $instanz, $true)))
            $frequenz = New-Object System.Diagnostics.PerformanceCounter('Processor Information', 'Processor Frequency', $instanz, $true)
            [void]$nenn.Add([double]$frequenz.NextValue())
            $frequenz.Dispose()
        }
        foreach ($zaehler in $perf) { [void]$zaehler.NextValue() }
        foreach ($zaehler in $zeit) { [void]$zaehler.NextValue() }
        $Script:ZPerf = $perf.ToArray()
        $Script:ZZeit = $zeit.ToArray()
        $Script:ZNenn = $nenn.ToArray()
        $Script:ZaehlerArt = 'pdh'
    } catch {
        try {
            $null = @(Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ProcessorInformation -ErrorAction Stop)
            $Script:ZaehlerArt = 'wmi'
        } catch {
            $Script:ZaehlerArt = 'keine'
        }
    }
}

function Update-Messwerte {
    $anzahl = [int]$Cpu.threads
    $taktLp = New-Object double[] $anzahl
    $lastLp = New-Object double[] $anzahl
    if ($Script:ZaehlerArt -eq 'pdh') {
        for ($lp = 0; $lp -lt $anzahl; $lp++) {
            try {
                $taktLp[$lp] = [double]$Script:ZNenn[$lp] * [double]$Script:ZPerf[$lp].NextValue() / 100.0
                $lastLp[$lp] = [double]$Script:ZZeit[$lp].NextValue()
            } catch { }
        }
    } elseif ($Script:ZaehlerArt -eq 'wmi') {
        try {
            foreach ($eintrag in @(Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ProcessorInformation)) {
                if ([string]$eintrag.Name -match '^0,(\d+)$') {
                    $lp = [int]$Matches[1]
                    if ($lp -lt $anzahl) {
                        $taktLp[$lp] = [double]$eintrag.ProcessorFrequency * [double]$eintrag.PercentProcessorPerformance / 100.0
                        $lastLp[$lp] = [double]$eintrag.PercentProcessorTime
                    }
                }
            }
        } catch { }
    }
    $Script:LastLpRoh = $lastLp
    if ($Cpu.intel) { Update-IntelLive $taktLp $lastLp; return }
    $kerne = [int]$Cpu.kerne
    # Echte int[] statt New-Object: In PowerShell 5.1 würde ConvertTo-Json sonst {"value":[…],"Count":n} schreiben.
    $takt = [int[]]::new($kerne)
    $last = [int[]]::new($kerne)
    for ($kern = 0; $kern -lt $kerne; $kern++) {
        $lps = Get-KernLps $kern 2
        $bester = [int]$lps[0]
        foreach ($lp in $lps) { if ($lastLp[[int]$lp] -gt $lastLp[$bester]) { $bester = [int]$lp } }
        $takt[$kern] = [int][Math]::Round($taktLp[$bester])
        $last[$kern] = [int][Math]::Round([Math]::Min(100.0, [Math]::Max(0.0, $lastLp[$bester])))
    }
    $Script:Live = @{ takt = $takt; last = $last; zeit = Get-Zeitstempel }

    # Taktproben für den laufenden Test bzw. Benchmark sammeln
    $job = $Script:Job
    if ($job -and ([DateTime]::Now - $job.start).TotalSeconds -gt 5 -and $takt[[int]$job.kern] -gt 0 -and (-not $job.lastwechsel -or $last[[int]$job.kern] -ge 50)) {
        $job.taktSumme += $takt[[int]$job.kern]
        $job.taktAnzahl++
    }
    $bench = $Script:BenchJob
    if ($bench -and ([DateTime]::Now - $bench.start).TotalSeconds -gt 3) {
        if ($null -ne $bench.kern) {
            if ($takt[[int]$bench.kern] -gt 0) { $bench.taktSumme += $takt[[int]$bench.kern]; $bench.taktAnzahl++ }
        } else {
            $summe = 0; $zahl = 0
            for ($kern = 0; $kern -lt $kerne; $kern++) { if ($last[$kern] -ge 50) { $summe += $takt[$kern]; $zahl++ } }
            if ($zahl -gt 0) { $bench.taktSumme += ($summe / $zahl); $bench.taktAnzahl++ }
        }
    }
}

# Intel: Takt je logischem Prozessor bevorzugt aus APERF/MPERF (Messung alle 2 s), Last aus den Leistungsindikatoren.
# Je Einheit zählt der am stärksten belastete logische Prozessor. Die Taktproben eines Tests kommen vom geprüften
# logischen Prozessor, damit die Erkennung, ob ein Anheben über den Werkstakt wirkt, den echten Takt sieht.
function Update-IntelLive($taktLp, $lastLp) {
    $anzahlLp = [int]$Cpu.threads
    $mess = $Script:IntelMess
    $mhz = [int[]]::new($anzahlLp)
    $lastJeLp = [int[]]::new($anzahlLp)
    for ($lp = 0; $lp -lt $anzahlLp; $lp++) {
        $wert = 0.0
        if ($mess -and $mess.takt -and $lp -lt @($mess.takt).Count -and [double]$mess.takt[$lp] -gt 0) { $wert = [double]$mess.takt[$lp] * 100.0 }
        elseif ([double]$taktLp[$lp] -gt 0) { $wert = [double]$taktLp[$lp] }
        $mhz[$lp] = [int][Math]::Round($wert)
        $lastJeLp[$lp] = [int][Math]::Round([Math]::Min(100.0, [Math]::Max(0.0, [double]$lastLp[$lp])))
    }
    $anzahl = [int]$Cpu.einheitenAnzahl
    $takt = [int[]]::new($anzahl)
    $last = [int[]]::new($anzahl)
    for ($i = 0; $i -lt $anzahl; $i++) {
        $bester = -1
        foreach ($eintrag in @($Cpu.einheiten[$i].lps)) {
            $lp = [int]$eintrag
            if ($lp -ge $anzahlLp) { continue }
            if ($bester -lt 0 -or $lastJeLp[$lp] -gt $lastJeLp[$bester]) { $bester = $lp }
        }
        if ($bester -lt 0) { continue }
        $takt[$i] = $mhz[$bester]
        $last[$i] = $lastJeLp[$bester]
    }
    $Script:Live = @{ takt = $takt; last = $last; taktLp = $mhz; lastLp = $lastJeLp; zeit = Get-Zeitstempel }

    $job = $Script:Job
    if ($job -and $job.lps -and ([DateTime]::Now - $job.start).TotalSeconds -gt 5) {
        foreach ($eintrag in @($job.lps)) {
            $lp = [int]$eintrag
            if ($lp -lt $anzahlLp -and $mhz[$lp] -gt 0 -and $lastJeLp[$lp] -ge 50) {
                $job.taktSumme += $mhz[$lp]
                $job.taktAnzahl++
                # Volllastprüfung: Takt je logischem Prozessor, damit jede Einheit ihren eigenen Mittelwert bekommt.
                if ($null -ne $job.taktLp) { $job.taktLp[$lp] += $mhz[$lp]; $job.taktLpAnzahl[$lp]++ }
            }
        }
    }
    $bench = $Script:BenchJob
    if ($bench -and ([DateTime]::Now - $bench.start).TotalSeconds -gt 3) {
        if ($null -ne $bench.lp) {
            if ([int]$bench.lp -lt $anzahlLp -and $mhz[[int]$bench.lp] -gt 0) { $bench.taktSumme += $mhz[[int]$bench.lp]; $bench.taktAnzahl++ }
        } else {
            $summe = 0; $zahl = 0
            for ($lp = 0; $lp -lt $anzahlLp; $lp++) { if ($lastJeLp[$lp] -ge 50 -and $mhz[$lp] -gt 0) { $summe += $mhz[$lp]; $zahl++ } }
            if ($zahl -gt 0) { $bench.taktSumme += ($summe / $zahl); $bench.taktAnzahl++ }
        }
    }
}

# ============================================================== Curve Optimizer (ZenStates-Core)

function Get-Grundmeldung($fehler) {
    $ausnahme = $fehler.Exception
    while ($null -ne $ausnahme.InnerException) { $ausnahme = $ausnahme.InnerException }
    return $ausnahme.Message
}

# Arbeitskopie der DLLs: Geladene Dateien sind gesperrt, so lassen sich die Komponenten trotzdem neu laden.
function Get-ZenOrdner {
    $ordner = Join-Path $Pfade.Arbeit ('zenstates-' + $PID)
    [void][System.IO.Directory]::CreateDirectory($ordner)
    foreach ($quelle in @($Pfade.ZenDll, $Pfade.Inpout)) {
        $ziel = Join-Path $ordner (Split-Path -Leaf $quelle)
        if (-not (Test-Path -LiteralPath $ziel)) { Copy-Item -LiteralPath $quelle -Destination $ziel -Force }
    }
    return $ordner
}

function Clear-ZenOrdner {
    foreach ($alt in @(Get-ChildItem -LiteralPath $Pfade.Arbeit -Directory -Filter 'zenstates-*' -ErrorAction SilentlyContinue)) {
        if ($alt.Name -eq ('zenstates-' + $PID)) { continue }
        try { Remove-Item -LiteralPath $alt.FullName -Recurse -Force -ErrorAction Stop } catch { }
    }
}

function Initialize-CoZugriff {
    if (-not $Script:NativeOk) { throw 'Die nativen Hilfen fehlen, ohne sie ist kein Zugriff auf die SMU möglich.' }
    if ([CoZugriff]::Bereit) { return }
    if (-not ((Test-Path -LiteralPath $Pfade.ZenDll) -and (Test-Path -LiteralPath $Pfade.Inpout))) { throw 'ZenStates-Core fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
    if (-not [Environment]::Is64BitProcess) { throw 'Für den Zugriff auf die SMU muss ZenStep in der 64-Bit-PowerShell laufen.' }
    if (-not (Test-PawnIo)) { throw 'PawnIO ist nicht installiert. Unter „Einrichtung“ lässt er sich installieren.' }
    $inpoutVorher = ($null -ne (Get-Service -Name 'inpoutx64' -ErrorAction SilentlyContinue))
    try {
        [CoZugriff]::Laden((Get-ZenOrdner), [int]$Cpu.kerne)
    } catch {
        throw (Get-Grundmeldung $_)
    } finally {
        Watch-InpOut $inpoutVorher
    }
    Write-Ereignis 'info' ('ZenStates-Core ' + [CoZugriff]::Version + ' geladen.')
    # Startwerte der PBO-Grenzen sichern, bevor irgendetwas gesetzt wird; Rangfolge einmalig ermitteln.
    Update-SmuMessung
    Update-PboGrenzen
    Update-Rangfolge
}

# Wie ZenTimings: ZenStates-Core installiert beim Laden den Treiber inpoutx64. Den entfernt ein Hintergrundprozess
# wieder, sobald ZenStep beendet ist. Nur, wenn ZenStep ihn selbst installiert hat; die Marke im Datenordner
# sorgt dafür, dass das auch nach einem Absturz beim nächsten Beenden nachgeholt wird.
function Watch-InpOut([bool]$warVorher) {
    if ($Script:InpOutWaechter) { return }
    if ($null -eq (Get-Service -Name 'inpoutx64' -ErrorAction SilentlyContinue)) { return }
    $eigen = Test-Path -LiteralPath $Pfade.InpOutMarke
    if ($warVorher -and -not $eigen) { return }
    if (-not (Test-Path -LiteralPath $Pfade.Installer)) { return }
    try {
        if (-not $eigen) { Write-DateiSicher $Pfade.InpOutMarke ('inpoutx64 wurde von ZenStep installiert: ' + (Get-Zeitstempel)) }
        $argumente = '-NoProfile -ExecutionPolicy Bypass -File "' + $Pfade.Installer + '" -Aufgabe InpOut -ElternPid ' + $PID + ' -StatusDatei "' + $Pfade.InpOutErgebnis + '" -Marke "' + $Pfade.InpOutMarke + '"'
        $psi = New-Object System.Diagnostics.ProcessStartInfo('powershell.exe', $argumente)
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $Script:InpOutWaechter = [System.Diagnostics.Process]::Start($psi)
        Write-Ereignis 'info' 'ZenStates-Core hat den Treiber inpoutx64 geladen. ZenStep entfernt ihn nach dem Beenden wieder.'
    } catch {
        Write-Ereignis 'warnung' ('Das Entfernen von inpoutx64 nach dem Beenden ließ sich nicht vorbereiten: ' + $_.Exception.Message)
    }
}

function Show-InpOutErgebnis {
    $ergebnis = Read-Json $Pfade.InpOutErgebnis
    if ($ergebnis -and $ergebnis.text) { Write-Ereignis 'info' ('Nach dem letzten Beenden: ' + [string]$ergebnis.text) }
    Remove-Item -LiteralPath $Pfade.InpOutErgebnis -Force -ErrorAction SilentlyContinue
}

function Get-CoWerte {
    Initialize-CoZugriff
    try {
        $roh = [CoZugriff]::Lesen()
    } catch {
        throw ('CO-Werte konnten nicht gelesen werden: ' + (Get-Grundmeldung $_))
    }
    $werte = New-Object System.Collections.ArrayList
    foreach ($wert in $roh) { [void]$werte.Add([int]$wert) }
    if ($werte.Count -ne $Cpu.kerne) { throw ('CO-Werte konnten nicht gelesen werden: ' + $werte.Count + ' statt ' + $Cpu.kerne + ' Werte.') }
    return ,($werte.ToArray())
}

function Set-CoWerte($werte) {
    $liste = @($werte | ForEach-Object { [int]$_ })
    if ($liste.Count -ne $Cpu.kerne) { throw ('Falsche Anzahl an CO-Werten (' + $liste.Count + ' statt ' + $Cpu.kerne + ').') }
    foreach ($wert in $liste) {
        if ($wert -lt $Cpu.coMin -or $wert -gt $Cpu.coMax) { throw ('CO-Wert ' + $wert + ' liegt außerhalb von ' + $Cpu.coMin + ' bis +' + $Cpu.coMax + '.') }
    }
    Initialize-CoZugriff
    $soll = [int[]]$liste
    # Ab dem ersten Schreibversuch ist der Stand unbekannt, bis die Kontrolle passt (auch bei Teilerfolg).
    $Script:CoAngewandt = $null
    $letzterFehler = ''
    for ($versuch = 1; $versuch -le 4; $versuch++) {
        try {
            try { [CoZugriff]::Setzen($soll) } catch { throw (Get-Grundmeldung $_) }
            $ist = Get-CoWerte
            $gleich = $true
            for ($i = 0; $i -lt $liste.Count; $i++) { if ([int]$ist[$i] -ne $liste[$i]) { $gleich = $false } }
            if ($gleich) {
                $Script:CoCache = @{ werte = $ist; zeit = Get-Zeitstempel; fehler = $null }
                $Script:CoAngewandt = $ist
                return
            }
            $letzterFehler = 'Kontrolle ergab ' + ($ist -join ',')
        } catch {
            $letzterFehler = $_.Exception.Message
        }
        Start-Sleep -Milliseconds 300
    }
    throw ('CO-Werte konnten nicht gesetzt werden: ' + $letzterFehler)
}

function Test-CoGleich($a, $b) {
    if ($null -eq $a -or $null -eq $b) { return $false }
    $x = @($a); $y = @($b)
    if ($x.Count -ne $y.Count) { return $false }
    for ($i = 0; $i -lt $x.Count; $i++) { if ([int]$x[$i] -ne [int]$y[$i]) { return $false } }
    return $true
}

function Update-CoCache {
    try {
        $werte = Get-CoWerte
        $Script:CoCache = @{ werte = $werte; zeit = Get-Zeitstempel; fehler = $null }
        $Script:CoAngewandt = $werte
    } catch {
        $Script:CoCache = @{ werte = $null; zeit = Get-Zeitstempel; fehler = $_.Exception.Message }
    }
}

# Eigene Startwerte: bei AMD CO-Werte, bei Intel Multiplikatoren (etwa 54 oder x54), die in Stufen umgerechnet werden.
function ConvertFrom-WerteText([string]$text) {
    $anzahl = [int]$Cpu.einheitenAnzahl
    $teile = @(($text -replace [char]0x2212, '-') -split '[,;|\s]+' | Where-Object { $_ -ne '' })
    $zahlen = @()
    foreach ($teil in $teile) {
        $zahl = 0
        $roh = $teil
        if ($Cpu.intel) { $roh = $teil -replace '^[xX]', '' }
        if (-not [int]::TryParse($roh, [ref]$zahl)) { throw ('Eigene Startwerte: „' + $teil + '“ ist keine Zahl.') }
        $zahlen += $zahl
    }
    $werte = New-Object int[] $anzahl
    if ($zahlen.Count -eq 1) {
        for ($i = 0; $i -lt $anzahl; $i++) { $werte[$i] = $zahlen[0] }
    } elseif ($zahlen.Count -eq $anzahl) {
        for ($i = 0; $i -lt $anzahl; $i++) { $werte[$i] = $zahlen[$i] }
    } else {
        throw ('Eigene Startwerte: ' + $zahlen.Count + ' Werte angegeben, erwartet werden 1 oder ' + $anzahl + '.')
    }
    if ($Cpu.intel) {
        $werk = @($Script:Intel.werk.takt)
        for ($i = 0; $i -lt $anzahl; $i++) {
            $stufe = [int]$werk[$i] - $werte[$i]
            if ($stufe -lt $Cpu.coMin -or $stufe -gt $Cpu.coMax) { throw ('Eigener Startwert x' + $werte[$i] + ' für ' + (Get-EinheitName $i) + ' liegt mehr als ' + $Cpu.coMax + ' Stufen vom Werkstakt x' + $werk[$i] + ' entfernt.') }
            $werte[$i] = $stufe
        }
        return ,$werte
    }
    foreach ($wert in $werte) {
        if ($wert -lt $Cpu.coMin -or $wert -gt $Cpu.coMax) { throw ('Eigener Startwert ' + $wert + ' liegt außerhalb von ' + $Cpu.coMin + ' bis +' + $Cpu.coMax + '.') }
    }
    return ,$werte
}

# ---------------------------------------------------------------- Werte des Laufs, unabhängig vom Hersteller
# AMD: CO-Wert je Kern. Intel: Stufe je Einheit (Werkstakt minus Multiplikator, 0 = Werk, -1 = eine Stufe darüber).

function Get-Werte {
    if (-not $Cpu.intel) { return Get-CoWerte }
    Initialize-IntelZugriff
    $takte = Get-IntelTakte
    $werk = @($Script:Intel.werk.takt)
    $werte = [int[]]::new($takte.Count)
    for ($i = 0; $i -lt $takte.Count; $i++) { $werte[$i] = [int]$werk[$i] - [int]$takte[$i] }
    return ,$werte
}

function Set-Werte($werte) {
    if (-not $Cpu.intel) { Set-CoWerte $werte; return }
    $liste = @(@($werte) | ForEach-Object { [int]$_ })
    $anzahl = [int]$Cpu.einheitenAnzahl
    if ($liste.Count -ne $anzahl) { throw ('Falsche Anzahl an Takt-Werten (' + $liste.Count + ' statt ' + $anzahl + ').') }
    Initialize-IntelZugriff
    $werk = @($Script:Intel.werk.takt)
    $takte = New-Object int[] $anzahl
    for ($i = 0; $i -lt $anzahl; $i++) {
        if ($liste[$i] -lt $Cpu.coMin -or $liste[$i] -gt $Cpu.coMax) { throw ((Get-EinheitName $i) + ': x' + ([int]$werk[$i] - $liste[$i]) + ' liegt mehr als ' + $Cpu.coMax + ' Stufen vom Werkstakt x' + $werk[$i] + ' entfernt.') }
        $takte[$i] = [int]$werk[$i] - $liste[$i]
    }
    $codes = Set-IntelTakte $takte
    $fehler = @(for ($i = 0; $i -lt $anzahl; $i++) { if ([int]$codes[$i] -ne 0) { (Get-EinheitName $i) + ' x' + $takte[$i] + ' (' + (Format-IntelCode ([int]$codes[$i])) + ')' } })
    if ($fehler.Count -gt 0) {
        # Lehnt die CPU Werte ab (nicht nur beim Zurücklesen), ist meist das Übertakten gesperrt (Intel 200S Boost).
        $zusatz = ''
        if (@($codes | Where-Object { [int]$_ -ge 100 }).Count -gt 0) { $zusatz = ' Ist im BIOS Intel 200S Boost an? Er sperrt das Übertakten.' }
        throw ('Takt nicht übernommen: ' + ($fehler -join ', ') + '.' + $zusatz)
    }
}

function Update-WerteCache {
    if ($Cpu.intel) { Update-TaktCache } else { Update-CoCache }
}

function Format-Wert($wert, [int]$einheit) {
    if ($null -eq $wert) { return '–' }
    if (-not $Cpu.intel) { return Format-Co $wert }
    if ($null -eq $Script:Intel.werk) { return Format-Co $wert }
    return ('x' + ([int]$Script:Intel.werk.takt[$einheit] - [int]$wert))
}

function Format-WertListe($werte) {
    $liste = @($werte)
    return ((@(for ($i = 0; $i -lt $liste.Count; $i++) { Format-Wert $liste[$i] $i })) -join ', ')
}

# Grenzen und Schritte gelten für alle Einheiten: bei Intel als Stufen über oder unter dem Werkstakt.
function Format-Grenze($wert) {
    if (-not $Cpu.intel) { return Format-Co $wert }
    $zahl = [int]$wert
    if ($zahl -lt 0) { return ([string](-$zahl) + ' Stufen über Werk') }
    if ($zahl -gt 0) { return ([string]$zahl + ' Stufen unter Werk') }
    return 'Werk'
}

function Set-Notfall {
    if (-not $Script:NativeOk) { return }
    $lauf = $Script:Lauf
    if ($null -eq $lauf -or $null -eq $lauf.originalwerte) { return }
    if ($Cpu.intel) {
        if ($null -eq $Script:Intel.werk) { return }
        $werk = @($Script:Intel.werk.takt)
        $original = @($lauf.originalwerte)
        $takte = [int[]]@(for ($i = 0; $i -lt $original.Count; $i++) { [int]$werk[$i] - [int]$original[$i] })
        [ZenStepNative]::NotfallIntelSetzen((Get-IntelEinheitLps), $takte)
        return
    }
    [ZenStepNative]::NotfallSetzen([int[]]@($lauf.originalwerte | ForEach-Object { [int]$_ }))
}

function Clear-Notfall {
    if ($Script:NativeOk) { [ZenStepNative]::NotfallLoeschen() }
}

function Restore-Originalwerte {
    $lauf = $Script:Lauf
    if ($null -eq $lauf -or $null -eq $lauf.originalwerte) { return }
    if (Test-CoGleich $Script:CoAngewandt $lauf.originalwerte) { Clear-Notfall; return }
    try {
        Set-Werte $lauf.originalwerte
        Clear-Notfall
        Write-Ereignis 'info' ('Ausgangswerte wiederhergestellt: ' + (Format-WertListe $lauf.originalwerte))
    } catch {
        Write-Ereignis 'fehler' ('Ausgangswerte konnten nicht wiederhergestellt werden: ' + $_.Exception.Message)
        Write-LogFundort $_
    }
}

# ============================================================== Messwerte, PBO-Grenzen, Rangfolge, Profile, Speicher (wie Ryzen Master)

# .NET-Dictionary aus CoZugriff in eine Hashtable wandeln
function ConvertTo-Tabelle($wert) {
    $tabelle = @{}
    if ($null -eq $wert) { return $tabelle }
    foreach ($schluessel in @($wert.Keys)) { $tabelle[[string]$schluessel] = $wert[$schluessel] }
    return $tabelle
}

function Get-Ganzzahl($wert) {
    if ($null -eq $wert -or [string]$wert -eq '') { return 0 }
    return [int][Math]::Round([double]$wert)
}

function Get-BootZeit {
    try { return Format-Zeit (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime } catch { return '' }
}

# Alle 2 Sekunden: Temperaturen, PPT/TDC/EDC, Takte, Spannungen; Spitzenwerte und Temperaturgrenze für den laufenden Test.
function Update-SmuMessung {
    if (-not $Script:NativeOk -or -not [CoZugriff]::Bereit) { return }
    try {
        $messung = ConvertTo-Tabelle ([CoZugriff]::Messen())
    } catch {
        $Script:Smu = @{ fehler = (Get-Grundmeldung $_); zeit = Get-Zeitstempel }
        return
    }
    $messung.zeit = Get-Zeitstempel
    $Script:Smu = $messung
    $job = $Script:Job
    if ($job) {
        if ($null -ne $messung.tctl -and [double]$messung.tctl -gt [double]$job.tempMax) { $job.tempMax = [double]$messung.tctl }
        if ($null -ne $messung.ppt -and [double]$messung.ppt -gt [double]$job.pptMax) { $job.pptMax = [double]$messung.ppt }
        $grenze = [int]$Script:Einst.grenzen.temperatur
        if ($grenze -gt 0 -and $null -ne $messung.tctl -and [double]$messung.tctl -ge $grenze) { $job.tempUeber = [double]$messung.tctl }
    }
}

# Boost-Grenze und PBO-Skalar lesen; beim ersten Mal nach einem Neustart die Startwerte festhalten.
function Update-PboGrenzen {
    if (-not $Script:NativeOk -or -not [CoZugriff]::Bereit) { return }
    try { $grenzen = ConvertTo-Tabelle ([CoZugriff]::Grenzen()) } catch { return }
    $Script:Pbo = $grenzen
    if ($null -ne $Script:PboStart) { return }
    $boot = Get-BootZeit
    $gespeichert = Read-Json $Pfade.PboStart
    # Windows meldet die Startzeit nach einem Uhrabgleich leicht verschoben; daher mit Toleranz vergleichen.
    $gleicherStart = $false
    if ($gespeichert -and $boot) {
        $alt = ConvertFrom-Zeitstempel $gespeichert.boot
        $aktuell = ConvertFrom-Zeitstempel $boot
        $gleicherStart = ($null -ne $alt -and $null -ne $aktuell -and [Math]::Abs(($alt - $aktuell).TotalSeconds) -lt 120)
    }
    if ($gleicherStart -and $gespeichert.werte -is [hashtable]) {
        $Script:PboStart = $gespeichert.werte
        return
    }
    $smu = $Script:Smu
    if ($null -eq $smu) { $smu = @{} }
    $Script:PboStart = @{ ppt = $smu.pptGrenze; tdc = $smu.tdcGrenze; edc = $smu.edcGrenze; skalar = $grenzen.skalar; fmax = $grenzen.fmax }
    try { Write-Json $Pfade.PboStart @{ boot = $boot; werte = $Script:PboStart } } catch { }
}

# Leistungsrang je Kern (CPPC): Rang 1 bekommt den goldenen, Rang 2 den silbernen Stern.
function Update-Rangfolge {
    $Script:Rang = $null
    if (-not $Script:NativeOk -or -not [CoZugriff]::Bereit) { return }
    try {
        $lps = New-Object int[] ([int]$Cpu.kerne)
        for ($kern = 0; $kern -lt $Cpu.kerne; $kern++) { $lps[$kern] = [int]((Get-KernLps $kern 1)[0]) }
        $roh = [CoZugriff]::Rangfolge($lps)
    } catch {
        return
    }
    if ($null -eq $roh) { return }
    $werte = @($roh | ForEach-Object { [int]$_ })
    $stufen = @($werte | Sort-Object -Unique -Descending)
    if ($stufen.Count -lt 2) { return }
    $rang = @(foreach ($wert in $werte) { 1 + @($werte | Where-Object { $_ -gt $wert }).Count })
    $stufe = @(foreach ($wert in $werte) { 1 + [array]::IndexOf($stufen, $wert) })
    $Script:Rang = @{ wert = $werte; rang = $rang; stufe = $stufe }
}

function Get-Grenzwert($wert, [int]$min, [int]$max, [string]$name) {
    if ($null -eq $wert -or [string]$wert -eq '') { return 0 }
    $zahl = 0
    if (-not [int]::TryParse([string]$wert, [ref]$zahl)) { throw ($name + ': bitte eine ganze Zahl angeben.') }
    if ($zahl -eq 0) { return 0 }
    if ($zahl -lt $min -or $zahl -gt $max) { throw ($name + ' muss zwischen ' + $min + ' und ' + $max + ' liegen.') }
    return $zahl
}

function Format-Grenzen {
    $teile = @()
    $smu = $Script:Smu
    $pbo = $Script:Pbo
    if ($smu -and $null -ne $smu.pptGrenze) { $teile += ('PPT ' + (Get-Ganzzahl $smu.pptGrenze) + ' W') }
    if ($smu -and $null -ne $smu.tdcGrenze) { $teile += ('TDC ' + (Get-Ganzzahl $smu.tdcGrenze) + ' A') }
    if ($smu -and $null -ne $smu.edcGrenze) { $teile += ('EDC ' + (Get-Ganzzahl $smu.edcGrenze) + ' A') }
    if ($pbo -and $null -ne $pbo.skalar) { $teile += ('Skalar ' + (Get-Ganzzahl $pbo.skalar) + '×') }
    if ($pbo -and $null -ne $pbo.fmax) { $teile += ('Boost-Grenze ' + $pbo.fmax + ' MHz') }
    return ($teile -join ', ')
}

# Setzt die übergebenen Grenzen (0 oder leer = unverändert) und liest danach die tatsächlich übernommenen Werte.
function Set-PboWerte($ppt, $tdc, $edc, $skalar, $fmax) {
    $p = Get-Grenzwert $ppt 30 1000 'PPT'
    $t = Get-Grenzwert $tdc 20 1000 'TDC'
    $e = Get-Grenzwert $edc 20 1000 'EDC'
    $s = Get-Grenzwert $skalar 1 10 'PBO-Skalar'
    $f = Get-Grenzwert $fmax 3000 6500 'Boost-Grenze'
    if (($p + $t + $e + $s + $f) -eq 0) { throw 'Es ist keine Grenze angegeben.' }
    Initialize-CoZugriff
    try {
        $fehler = @([CoZugriff]::SetzeGrenzen($p, $t, $e, $s, $f))
    } catch {
        throw (Get-Grundmeldung $_)
    }
    Start-Sleep -Milliseconds 300
    Update-SmuMessung
    Update-PboGrenzen
    if ($fehler.Count -gt 0) { throw ('Nicht übernommen: ' + ($fehler -join ', ') + '.') }
}

function Set-PboGrenzen($daten) {
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') { throw 'Während eines Laufs lassen sich die Grenzen nicht ändern.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Während eines Benchmarks lassen sich die Grenzen nicht ändern.' }
    Set-PboWerte $daten.ppt $daten.tdc $daten.edc $daten.skalar $daten.fmax
    Write-Ereignis 'info' ('PBO-Grenzen gesetzt (gültig bis zum Neustart): ' + (Format-Grenzen) + '.')
}

function Restore-PboStart {
    $start = $Script:PboStart
    if ($null -eq $start) { throw 'Die Startwerte sind nicht bekannt.' }
    Set-PboGrenzen @{ ppt = (Get-Ganzzahl $start.ppt); tdc = (Get-Ganzzahl $start.tdc); edc = (Get-Ganzzahl $start.edc); skalar = (Get-Ganzzahl $start.skalar); fmax = (Get-Ganzzahl $start.fmax) }
}

# ============================================================== Intel (CoreStep): Takt je Kern, Spannung, Leistungsgrenzen

function Get-VbsStatus {
    $Script:Intel.vbs = $false
    $Script:Intel.speicherintegritaet = $false
    try {
        $dg = Get-CimInstance -ClassName Win32_DeviceGuard -Namespace 'root\Microsoft\Windows\DeviceGuard' -ErrorAction Stop
        $Script:Intel.vbs = ([int]$dg.VirtualizationBasedSecurityStatus -eq 2)
        $Script:Intel.speicherintegritaet = (@(@($dg.SecurityServicesRunning) | Where-Object { [int]$_ -eq 2 }).Count -gt 0)
    } catch { }
}

# Nur das PawnIO-Modul laden: reicht für Messwerte und Leistungsgrenzen.
function Initialize-IntelMsr {
    if (-not $Script:NativeOk) { throw 'Die nativen Hilfen fehlen, ohne sie ist kein Zugriff auf den Prozessor möglich.' }
    if ([IntelSteuerung]::Bereit) { return }
    if (-not [Environment]::Is64BitProcess) { throw 'Für den Zugriff auf den Prozessor muss CoreStep in der 64-Bit-PowerShell laufen.' }
    if (-not (Test-PawnIo)) { throw 'PawnIO ist nicht installiert. Unter „Einrichtung“ lässt er sich installieren.' }
    if (-not (Test-Path -LiteralPath $Pfade.IntelModul)) { throw 'IntelMSR.bin fehlt im Ordner „werkzeuge“ des Programmordners.' }
    $fehler = [IntelSteuerung]::Laden($Pfade.IntelModul)
    if ($fehler) { throw $fehler }
    $Script:Intel.mailbox = $null
    Write-Ereignis 'info' ('PawnIO-Modul IntelMSR geladen, Grundtakt x' + [IntelSteuerung]::Grundtakt + ', TjMax ' + [IntelSteuerung]::TjMax + ' °C.')
    Update-IntelMessung
}

# Für Takt und Spannung zusätzlich die Übertaktungs-Mailbox und die Werkswerte dieses Starts.
function Initialize-IntelZugriff {
    if (@($Cpu.einheiten).Count -eq 0) { throw 'Die Kerne dieses Prozessors ließen sich nicht ermitteln.' }
    Initialize-IntelMsr
    if ($null -eq $Script:Intel.mailbox) { Test-IntelMailbox }
    if (-not $Script:Intel.mailbox) { throw $Script:Intel.mailboxText }
    if ($null -eq $Script:Intel.werk) { Update-IntelWerk }
}

# Befehl 0x01 (Fähigkeiten, Domäne 0) liefert bei einer erreichbaren Mailbox nie 0. Mit VBS lässt Windows die Mailbox
# nur durch, wenn im BIOS die Undervolt Protection an ist (Intel, Artikel 000093813); sonst kommen nur Nullen.
# Intel 200S Boost sperrt die Mailbox ganz: Übertaktet wird dann nur über sein festes Profil.
function Test-IntelMailbox {
    $antwort = [IntelSteuerung]::Ausfuehren([int]$Cpu.einheiten[0].lps[0], 0x01, 0, 0, 0)
    $Script:Intel.mailbox = ($antwort.Ok -and $antwort.Daten -ne 0)
    if ($Script:Intel.mailbox) { $Script:Intel.mailboxText = ''; return }
    if ($Script:Intel.vbs) { $Script:Intel.mailboxText = 'Die Übertaktungs-Mailbox antwortet nicht. Häufigste Ursache: Intel 200S Boost ist im BIOS an, er sperrt die Mailbox. Mit VBS braucht CoreStep außerdem im BIOS die Undervolt Protection (eingeschaltet).' }
    else { $Script:Intel.mailboxText = 'Die Übertaktungs-Mailbox antwortet nicht. Häufigste Ursache: Intel 200S Boost ist im BIOS an, er sperrt die Mailbox; sonst eine andere BIOS-Sperre wie Overclocking Lock.' }
}

function Format-IntelCode([int]$code) {
    if ($code -ge 100) { return ('abgelehnt, Antwort 0x' + ($code - 100).ToString('X2')) }
    if ($code -eq 2) { return 'Rücklesen weicht ab' }
    return 'kein Zugriff'
}

function Get-IntelTakte {
    $roh = [IntelSteuerung]::TakteLesen((Get-IntelEinheitLps))
    $takte = [int[]]@($roh | ForEach-Object { [int]$_ })
    $fehlt = @(for ($i = 0; $i -lt $takte.Count; $i++) { if ($takte[$i] -le 0) { Get-EinheitName $i } })
    if ($fehlt.Count -gt 0) { throw ('Der Takt ließ sich nicht lesen: ' + ($fehlt -join ', ') + '.') }
    return ,$takte
}

# Originaltakte laut Hersteller aus spezifikationen.json (Intel ab der 10. Generation, AMD Zen 4 und Zen 5). Es gilt der
# Eintrag mit der längsten Kennung, die als eigenes Wort im Namen des Prozessors steht (265K passt also nicht auf 265KF).
function Find-Spezifikation($cpu) {
    $daten = Read-Json $Pfade.Spezifikationen
    if ($null -eq $daten) { return $null }
    $liste = @()
    if ($cpu.intel) { $liste = @($daten.intel) } elseif ($cpu.amd) { $liste = @($daten.amd) }
    $name = [string]$cpu.name
    $treffer = $null
    foreach ($eintrag in $liste) {
        if ($null -eq $eintrag -or -not $eintrag.kennung) { continue }
        $muster = '(?<![\w-])' + [regex]::Escape([string]$eintrag.kennung) + '(?!\w)'
        if ($name -match $muster -and ($null -eq $treffer -or ([string]$eintrag.kennung).Length -gt ([string]$treffer.kennung).Length)) { $treffer = $eintrag }
    }
    return $treffer
}

# Originaltakt laut Intel als Multiplikator: P = Turbo der P-Kerne, F = Turbo der zwei bevorzugten Kerne (Turbo Boost
# Max 3.0 oder Thermal Velocity Boost, der höhere), E = Turbo der E-Kerne ($null ohne E-Kerne). $null bei unbekanntem
# Modell. Der „Werkstakt“ von CoreStep ist dagegen der Takt beim Windows-Start und enthält eine Übertaktung im BIOS schon.
function Get-IntelOriginaltakt {
    $s = $Script:Spez
    if (-not $Cpu.intel -or $null -eq $s -or $null -eq $s.turboP) { return $null }
    $p = [int][Math]::Round([double]$s.turboP * 10)
    $f = $p
    foreach ($wert in @($s.turboMax3, $s.tvb)) { if ($null -ne $wert) { $f = [Math]::Max($f, [int][Math]::Round([double]$wert * 10)) } }
    $e = $null
    if ($null -ne $s.turboE) { $e = [int][Math]::Round([double]$s.turboE * 10) }
    return @{ P = $p; F = $f; E = $e }
}

# Welche Einheiten übertaktet sind, gemessen am Originaltakt; ohne bekanntes Modell am Takt beim Windows-Start.
# Bis zu zwei P-Kerne dürfen ab Werk bis zum Wert der bevorzugten Kerne laufen; liegen mehr P-Kerne in diesem Bereich,
# gelten sie alle als übertaktet. Rückgabe: @{ flags = bool je Einheit; massstab = Text } oder $null ohne Takt.
function Get-IntelUebertaktet($takt) {
    $anzahl = [int]$Cpu.einheitenAnzahl
    if ($null -eq $takt -or @($takt).Count -lt $anzahl) { return $null }
    $takt = @($takt | ForEach-Object { [int]$_ })
    $flags = New-Object bool[] $anzahl
    $o = Get-IntelOriginaltakt
    if ($null -eq $o) {
        if ($null -eq $Script:Intel.werk) { return $null }
        $start = @($Script:Intel.werk.takt)
        for ($i = 0; $i -lt $anzahl; $i++) { $flags[$i] = ($takt[$i] -gt [int]$start[$i]) }
        return @{ flags = $flags; massstab = 'dem Takt beim Windows-Start, weil CoreStep den Originaltakt dieses Modells nicht kennt' }
    }
    $bevorzugt = @(for ($i = 0; $i -lt $anzahl; $i++) { if ([string]$Cpu.einheiten[$i].art -eq 'P' -and $takt[$i] -gt $o.P -and $takt[$i] -le $o.F) { $i } }).Count
    for ($i = 0; $i -lt $anzahl; $i++) {
        if ([string]$Cpu.einheiten[$i].art -eq 'P') { $flags[$i] = ($takt[$i] -gt $o.F -or ($takt[$i] -gt $o.P -and $bevorzugt -gt 2)) }
        else { $flags[$i] = ($null -eq $o.E -or $takt[$i] -gt $o.E) }
    }
    $text = 'Kerne x' + $o.P
    if ($null -ne $o.E) { $text = 'P-' + $text }
    if ($o.F -gt $o.P) { $text += (', zwei davon bis x' + $o.F) }
    if ($null -ne $o.E) { $text += (', E-Kerne x' + $o.E) }
    return @{ flags = $flags; massstab = ('dem Originaltakt laut Intel (' + $text + ')') }
}

# ZenStep: übertaktet je Kern. Curve Optimizer ändert die Spannungskurve des Kerns, eine Boost-Grenze über dem maximalen
# Boost laut AMD (Boost Override) den höchsten Takt aller Kerne. Rückgabe: @{ flags; alle; massstab } oder $null.
function Get-AmdUebertaktet($co) {
    $anzahl = [int]$Cpu.einheitenAnzahl
    if ($null -eq $co -or @($co).Count -lt $anzahl) { return $null }
    $co = @($co | ForEach-Object { [int]$_ })
    $flags = New-Object bool[] $anzahl
    $boost = $null
    if ($Script:Spez -and $null -ne $Script:Spez.boost) { $boost = [int][Math]::Round([double]$Script:Spez.boost * 1000) }
    $fmax = $null
    if ($Script:Pbo -and [int]$Script:Pbo.fmax -gt 0) { $fmax = [int]$Script:Pbo.fmax }
    $ghz = ''
    if ($boost) { $ghz = ([double]$Script:Spez.boost).ToString('0.0', $Script:Deutsch) + ' GHz' }
    # 100 MHz Spielraum: Ab Werk liegt die Boost-Grenze teils knapp über der Angabe von AMD.
    if ($boost -and $fmax -and $fmax -gt $boost + 100) {
        for ($i = 0; $i -lt $anzahl; $i++) { $flags[$i] = $true }
        return @{ flags = $flags; alle = $true; massstab = ('Die Boost-Grenze von ' + $fmax + ' MHz liegt über dem maximalen Boost laut AMD (' + $ghz + ')') }
    }
    for ($i = 0; $i -lt $anzahl; $i++) { $flags[$i] = ($co[$i] -ne 0) }
    $teile = @()
    if ($fmax) { $teile += ('Boost-Grenze ' + $fmax + ' MHz') }
    if ($boost) { $teile += ('maximaler Boost laut AMD ' + $ghz) } else { $teile += 'den maximalen Boost dieses Modells kennt ZenStep nicht' }
    return @{ flags = $flags; alle = $false; massstab = ($teile -join ', ') }
}

# Turbo-Grenze der P-Kerne aus dem BIOS (MSR 0x1AD, ein aktiver Kern); $null ohne P-Kerne oder wenn sie nicht lesbar ist.
function Get-IntelTurboGrenze {
    $p = @($Cpu.einheiten | Where-Object { $_.art -eq 'P' })
    if ($p.Count -eq 0 -or -not [IntelSteuerung]::Bereit) { return $null }
    $grenze = [int][IntelSteuerung]::TurboGrenze([int]$p[0].lps[0])
    if ($grenze -le 0) { return $null }
    return $grenze
}

function Read-IntelKurve([int]$lp) {
    $worte = [IntelSteuerung]::KurveLesen($lp)
    $punkte = New-Object System.Collections.ArrayList
    for ($p = 1; $p -lt 16; $p++) {
        $wort = [long]$worte[$p]
        if ($wort -lt 0) { continue }
        $takt = [int]($wort -band 0xFF)
        if ($takt -le 0) { continue }
        [void]$punkte.Add(@{ punkt = $p; wort = $wort; takt = $takt; offset = [IntelSteuerung]::Offset([uint32]$wort) })
    }
    return ,($punkte.ToArray())
}

# Kurve der P-Kerne vom ersten P-Kern, Kurve der E-Kerne vom ersten E-Kern.
function Read-IntelKurven {
    $kurven = @{ p = @(); e = @() }
    $p = @($Cpu.einheiten | Where-Object { $_.art -eq 'P' })
    $e = @($Cpu.einheiten | Where-Object { $_.art -eq 'E' })
    if ($p.Count -gt 0) { $kurven.p = Read-IntelKurve ([int]$p[0].lps[0]) }
    if ($e.Count -gt 0) { $kurven.e = Read-IntelKurve ([int]$e[0].lps[0]) }
    return $kurven
}

# Werkswerte dieses Starts: Takt je Einheit (0x1C), V/F-Kurven und Leistungsgrenzen. Beim ersten Zugriff nach dem
# Windows-Start gelesen und gespeichert, damit ein Neustart von CoreStep sie nicht mit Testwerten verwechselt.
function Update-IntelWerk {
    $boot = Get-BootZeit
    $gespeichert = Read-Json $Pfade.IntelWerk
    if ($gespeichert -and $boot -and @($gespeichert.takt).Count -eq [int]$Cpu.einheitenAnzahl) {
        $alt = ConvertFrom-Zeitstempel $gespeichert.boot
        $aktuell = ConvertFrom-Zeitstempel $boot
        if ($null -ne $alt -and $null -ne $aktuell -and [Math]::Abs(($alt - $aktuell).TotalSeconds) -lt 120) {
            $gespeichert.takt = [int[]]@($gespeichert.takt | ForEach-Object { [int]$_ })
            $Script:Intel.werk = $gespeichert
            return
        }
    }
    $werk = @{ boot = $boot; takt = (Get-IntelTakte); kurveP = @(); kurveE = @(); pl1 = $null; pl2 = $null }
    $kurven = Read-IntelKurven
    $werk.kurveP = $kurven.p
    $werk.kurveE = $kurven.e
    $grenzen = [IntelSteuerung]::Grenzen()
    if ($null -ne $grenzen) { $werk.pl1 = $grenzen[0]; $werk.pl2 = $grenzen[1] }
    $Script:Intel.werk = $werk
    try { Write-Json $Pfade.IntelWerk $werk } catch { }
    Write-Ereignis 'info' ('Werkstakt je Kern: ' + ((@(for ($i = 0; $i -lt $werk.takt.Count; $i++) { [string]$Cpu.einheiten[$i].kurz + ' x' + $werk.takt[$i] })) -join ', ') + '.')
}

# Setzt den Takt je Einheit (Multiplikatoren) und liest zurück. Rückgabe: Code je Einheit (0 = übernommen).
function Set-IntelTakte($takte) {
    Initialize-IntelZugriff
    $soll = [int[]]@(@($takte) | ForEach-Object { [int]$_ })
    foreach ($t in $soll) { if ($t -lt 8 -or $t -gt 120) { throw ('Der Takt x' + $t + ' ist nicht möglich.') } }
    $lps = Get-IntelEinheitLps
    $Script:CoAngewandt = $null
    $codes = $null
    for ($versuch = 1; $versuch -le 3; $versuch++) {
        $codes = [IntelSteuerung]::TakteSetzen($lps, $soll)
        if (@($codes | Where-Object { $_ -eq 2 -or $_ -eq 3 }).Count -eq 0) { break }
        Start-Sleep -Milliseconds 200
    }
    Update-TaktCache
    return ,$codes
}

function Update-TaktCache {
    try {
        Initialize-IntelZugriff
        $takte = Get-IntelTakte
        $werk = [int[]]@($Script:Intel.werk.takt | ForEach-Object { [int]$_ })
        $stufen = [int[]]::new($takte.Count)
        for ($i = 0; $i -lt $takte.Count; $i++) { $stufen[$i] = $werk[$i] - $takte[$i] }
        $Script:TaktCache = @{ takt = $takte; werk = $werk; zeit = Get-Zeitstempel; fehler = $null }
        $Script:CoCache = @{ werte = $stufen; zeit = Get-Zeitstempel; fehler = $null }
        $Script:CoAngewandt = $stufen
    } catch {
        $meldung = $_.Exception.Message
        $werk = $null
        if ($Script:Intel.werk) { $werk = @($Script:Intel.werk.takt) }
        $Script:TaktCache = @{ takt = $null; werk = $werk; zeit = Get-Zeitstempel; fehler = $meldung }
        $Script:CoCache = @{ werte = $null; zeit = Get-Zeitstempel; fehler = $meldung }
    }
}

function Test-WerteFrei([string]$was) {
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') { throw ('Während eines Laufs lässt sich ' + $was + ' nicht ändern.') }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw ('Während eines Benchmarks lässt sich ' + $was + ' nicht ändern.') }
}

function Set-TaktManuell($takte) {
    Test-WerteFrei 'der Takt'
    $liste = @(@($takte) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
    Initialize-IntelZugriff
    $werk = @($Script:Intel.werk.takt)
    if ($liste.Count -ne $werk.Count) { throw ('Falsche Anzahl an Takt-Werten (' + $liste.Count + ' statt ' + $werk.Count + ').') }
    Set-Werte ([int[]]@(for ($i = 0; $i -lt $liste.Count; $i++) { [int]$werk[$i] - $liste[$i] }))
    Write-Ereignis 'info' ('Takt je Kern gesetzt (gültig bis zum Neustart): ' + ((@($liste) | ForEach-Object { 'x' + $_ }) -join ', '))
}

# Aktuelle Kurven mit dem Aufschlag gegenüber der Werkskurve (in mV). Den obersten Punkt der P-Kerne lehnt die CPU
# beim Schreiben ab (Antwort 0x13); er gilt als fest, bis ein Schreiben dort gelingt.
function Update-IntelKurven {
    if (-not [IntelSteuerung]::Bereit -or -not $Script:Intel.mailbox -or $null -eq $Script:Intel.werk) { return }
    try { $kurven = Read-IntelKurven } catch { return }
    $ergebnis = @{}
    foreach ($art in @('p', 'e')) {
        $werkPunkte = @($Script:Intel.werk['kurve' + $art.ToUpper()])
        $liste = New-Object System.Collections.ArrayList
        $hoechster = 0
        foreach ($p in @($kurven[$art])) { if ([int]$p.punkt -gt $hoechster) { $hoechster = [int]$p.punkt } }
        foreach ($p in @($kurven[$art])) {
            $werkOffset = [int]$p.offset
            foreach ($w in $werkPunkte) { if ([int]$w.punkt -eq [int]$p.punkt) { $werkOffset = [int]$w.offset } }
            $fest = $false
            if ($art -eq 'p') {
                if ($null -ne $Script:Intel.fest) { $fest = (@($Script:Intel.fest) -contains [int]$p.punkt) }
                else { $fest = ([int]$p.punkt -eq $hoechster) }
            }
            [void]$liste.Add(@{ punkt = [int]$p.punkt; takt = [int]$p.takt; aufschlag = [int][Math]::Round(([int]$p.offset - $werkOffset) / 1.024); fest = $fest })
        }
        $ergebnis[$art] = $liste.ToArray()
    }
    $Script:Intel.kurven = $ergebnis
}

# Aufschlag der P-Kurve in mV (Punkte, die die CPU nicht festhält); $null, wenn die Punkte verschieden sind.
function Get-AufschlagMv {
    $kurven = $Script:Intel.kurven
    if ($null -eq $kurven) { return $null }
    $werte = @(@($kurven.p) | Where-Object { -not $_.fest } | ForEach-Object { [int]$_.aufschlag } | Sort-Object -Unique)
    if ($werte.Count -eq 1) { return $werte[0] }
    return $null
}

# Aufschlag in mV auf alle Punkte der V/F-Kurve (Domäne 0), bezogen auf die Werkskurve dieses Starts. Ein Punkt gilt für
# alle Kerne. Mit Undervolt Protection lässt die CPU nur Anheben zu; den obersten Punkt der P-Kerne hält sie fest.
function Set-AufschlagWert([int]$mv) {
    if ($mv -lt 0 -or $mv -gt 50) { throw 'Der Aufschlag muss zwischen 0 und +50 mV liegen.' }
    Initialize-IntelZugriff
    $punkte = @($Script:Intel.werk.kurveP)
    if ($punkte.Count -eq 0) { throw 'Die Spannungskurve ließ sich nicht lesen.' }
    $lp = [int](@($Cpu.einheiten | Where-Object { $_.art -eq 'P' })[0].lps[0])
    $einheiten = [int][Math]::Round($mv * 1.024)
    $fest = New-Object System.Collections.ArrayList
    $fehler = New-Object System.Collections.ArrayList
    foreach ($p in $punkte) {
        $wort = [IntelSteuerung]::MitOffset([uint32][long]$p.wort, [int]$p.offset + $einheiten)
        $code = [IntelSteuerung]::KurvenpunktSetzen($lp, [int]$p.punkt, $wort)
        if ($code -eq 0x13) { [void]$fest.Add([int]$p.punkt) }
        elseif ($code -ne 0) {
            $text = 'kein Zugriff'
            if ($code -gt 0) { $text = 'Antwort 0x' + $code.ToString('X2') }
            [void]$fehler.Add('Punkt ' + $p.punkt + ' (' + $text + ')')
        }
    }
    $Script:Intel.fest = $fest.ToArray()
    Update-IntelKurven
    if ($fehler.Count -gt 0) { throw ('Aufschlag nicht vollständig übernommen: ' + ($fehler -join ', ') + '.') }
    if ($fest.Count -ge $punkte.Count) { throw 'Die CPU hat keinen Kurvenpunkt übernommen (Undervolt Protection oder BIOS-Sperre).' }
}

function Set-Aufschlag($mv) {
    Test-WerteFrei 'die Spannung'
    $wert = 0
    if (-not [int]::TryParse([string]$mv, [ref]$wert)) { throw 'Bitte den Aufschlag als ganze Zahl in mV angeben.' }
    Set-AufschlagWert $wert
    Write-Ereignis 'info' ('Spannungsaufschlag gesetzt (gültig bis zum Neustart): +' + $wert + ' mV.')
}

# Alle 2 Sekunden: Takt, VID und Temperatur je logischem Prozessor, dazu Paketwerte; Spitzen und Temperaturgrenze für den Test.
function Update-IntelMessung {
    if (-not $Script:NativeOk -or -not [IntelSteuerung]::Bereit) { return }
    $lps = [int[]]@(0..([int]$Cpu.threads - 1))
    try {
        $messung = ConvertTo-Tabelle ([IntelSteuerung]::Messen($lps))
    } catch {
        $Script:IntelMess = @{ fehler = (Get-Grundmeldung $_); zeit = Get-Zeitstempel }
        return
    }
    $messung.zeit = Get-Zeitstempel
    $Script:IntelMess = $messung
    $job = $Script:Job
    if ($job -and $job.lps) {
        $heiss = $null
        if ($null -ne $messung.paket) { $heiss = [double]$messung.paket }
        foreach ($eintrag in @($job.lps)) {
            $t = [int]$messung.temp[[int]$eintrag]
            if ($t -gt 0 -and ($null -eq $heiss -or $t -gt $heiss)) { $heiss = [double]$t }
        }
        if ($null -ne $heiss -and $heiss -gt [double]$job.tempMax) { $job.tempMax = $heiss }
        if ($null -ne $messung.leistung -and [double]$messung.leistung -gt [double]$job.pptMax) { $job.pptMax = [double]$messung.leistung }
        $grenze = [int]$Script:Einst.grenzen.temperatur
        if ($grenze -gt 0 -and $null -ne $heiss -and $heiss -ge $grenze) { $job.tempUeber = $heiss }
    }
}

function Set-PlWerte([int]$pl1, [int]$pl2) {
    Initialize-IntelMsr
    $fehler = [IntelSteuerung]::GrenzenSetzen([double]$pl1, [double]$pl2)
    Update-IntelMessung
    if ($fehler) { throw $fehler }
}

function Format-PlGrenzen {
    $m = $Script:IntelMess
    if ($null -eq $m -or $null -eq $m.pl1) { return 'nicht lesbar' }
    return ('PL1 ' + (Get-Ganzzahl $m.pl1) + ' W, PL2 ' + (Get-Ganzzahl $m.pl2) + ' W')
}

function Set-PlGrenzen($daten) {
    Test-WerteFrei 'die Leistungsgrenzen'
    $pl1 = Get-Grenzwert $daten.pl1 10 4000 'PL1'
    $pl2 = Get-Grenzwert $daten.pl2 10 4000 'PL2'
    if (($pl1 + $pl2) -eq 0) { throw 'Es ist keine Grenze angegeben.' }
    Set-PlWerte $pl1 $pl2
    Write-Ereignis 'info' ('Leistungsgrenzen gesetzt (gültig bis zum Neustart): ' + (Format-PlGrenzen) + '.')
}

function Restore-PlStart {
    $werk = $Script:Intel.werk
    if ($null -eq $werk -or $null -eq $werk.pl1) { throw 'Die Startwerte sind nicht bekannt.' }
    Set-PlGrenzen @{ pl1 = (Get-Ganzzahl $werk.pl1); pl2 = (Get-Ganzzahl $werk.pl2) }
}

# Beim Start und nach „Erneut prüfen“: Zugriff, Werkswerte, Takt und Kurven lesen. Fehler landen im Status.
function Update-IntelStatus {
    if (-not $Cpu.intel) { return }
    $Script:Intel.fehler = $null
    $Script:Intel.mailbox = $null
    try {
        Initialize-IntelMsr
        Initialize-IntelZugriff
    } catch {
        $Script:Intel.fehler = $_.Exception.Message
    }
    Update-TaktCache
    Update-IntelKurven
}

# ---------------------------------------------------------------- Profile

$Script:ProfilAufgabe = 'ZenStep Profil'

function Read-Profile {
    $daten = Read-Json $Pfade.Profile
    $liste = New-Object System.Collections.ArrayList
    $auto = @{ name = ''; zuletzt = $null }
    if ($daten -is [hashtable]) {
        foreach ($profil in @($daten.profile)) { if ($profil -is [hashtable] -and $profil.name) { [void]$liste.Add($profil) } }
        if ($daten.automatik -is [hashtable]) { $auto = $daten.automatik }
    }
    $Script:ProfilDaten = @{ profile = $liste; automatik = $auto }
    return $Script:ProfilDaten
}

function Save-Profile($daten) {
    Write-Json $Pfade.Profile @{ profile = @($daten.profile.ToArray()); automatik = $daten.automatik }
    $Script:ProfilDaten = $daten
}

function Find-Profil($daten, [string]$name) {
    foreach ($profil in $daten.profile) { if ([string]$profil.name -ieq $name) { return $profil } }
    return $null
}

function Test-ProfilFrei {
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') { throw 'Während eines Laufs lässt sich das nicht ändern.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Während eines Benchmarks lässt sich das nicht ändern.' }
}

# Speichert die aktuellen CO-Werte und/oder PBO-Grenzen unter einem Namen (gleicher Name wird ersetzt).
# Intel: $mitCo = Takt je Kern, $mitPbo = Leistungsgrenzen, $mitAufschlag = Spannungsaufschlag.
function Save-ProfilAktuell([string]$name, [bool]$mitCo, [bool]$mitPbo, [bool]$mitAufschlag = $false) {
    # Während eines Laufs stehen Prüfwerte in der CPU; die sollen nicht als Profil landen.
    Test-ProfilFrei
    $name = $name.Trim()
    if ($name.Length -lt 1 -or $name.Length -gt 40 -or $name -match '[\x00-\x1f"\\<>]') { throw 'Bitte einen Namen mit 1 bis 40 Zeichen angeben (ohne " \ < >).' }
    if ($Cpu.intel) {
        if (-not $mitCo -and -not $mitPbo -and -not $mitAufschlag) { throw 'Bitte Takt je Kern, Spannung oder Leistungsgrenzen auswählen.' }
        $profil = @{ name = $name; zeit = Get-Zeitstempel; takt = $null; aufschlag = $null; pl = $null }
        if ($mitCo) { Initialize-IntelZugriff; $profil.takt = Get-IntelTakte }
        if ($mitAufschlag) {
            Initialize-IntelZugriff
            Update-IntelKurven
            $aufschlag = Get-AufschlagMv
            if ($null -eq $aufschlag) { throw 'Der Spannungsaufschlag ließ sich nicht eindeutig lesen.' }
            $profil.aufschlag = $aufschlag
        }
        if ($mitPbo) {
            Initialize-IntelMsr
            $grenzen = [IntelSteuerung]::Grenzen()
            if ($null -eq $grenzen) { throw 'Die Leistungsgrenzen ließen sich nicht lesen.' }
            $profil.pl = @{ pl1 = [int][Math]::Round($grenzen[0]); pl2 = [int][Math]::Round($grenzen[1]) }
        }
    } else {
    if (-not $mitCo -and -not $mitPbo) { throw 'Bitte CO-Werte, PBO-Grenzen oder beides auswählen.' }
    Initialize-CoZugriff
    $profil = @{ name = $name; zeit = Get-Zeitstempel; co = $null; pbo = $null }
    if ($mitCo) { $profil.co = Get-CoWerte }
    if ($mitPbo) {
        Update-SmuMessung
        Update-PboGrenzen
        $smu = $Script:Smu
        $pbo = @{ ppt = (Get-Ganzzahl $smu.pptGrenze); tdc = (Get-Ganzzahl $smu.tdcGrenze); edc = (Get-Ganzzahl $smu.edcGrenze); skalar = (Get-Ganzzahl $Script:Pbo.skalar); fmax = (Get-Ganzzahl $Script:Pbo.fmax) }
        if (($pbo.ppt + $pbo.tdc + $pbo.edc + $pbo.skalar + $pbo.fmax) -eq 0) { throw 'Die PBO-Grenzen ließen sich nicht lesen.' }
        $profil.pbo = $pbo
    }
    }
    $daten = Read-Profile
    $neu = New-Object System.Collections.ArrayList
    $ersetzt = $false
    foreach ($alt in $daten.profile) {
        if ([string]$alt.name -ieq $name) { [void]$neu.Add($profil); $ersetzt = $true } else { [void]$neu.Add($alt) }
    }
    if (-not $ersetzt) {
        if ($neu.Count -ge 20) { throw 'Es lassen sich höchstens 20 Profile speichern.' }
        [void]$neu.Add($profil)
    }
    $daten.profile = $neu
    Save-Profile $daten
    Write-Ereignis 'ok' ('Profil „' + $name + '“ gespeichert.')
}

# Wendet ein Profil an: erst die PBO-Grenzen, dann die CO-Werte (mit Rückprüfung).
# Intel: erst die Leistungsgrenzen, dann der Aufschlag, dann der Takt je Kern.
function Invoke-Profil($profil) {
    if ($Cpu.intel) {
        # Werkswerte dieses Starts festhalten, bevor das Profil etwas ändert (auch die Leistungsgrenzen).
        try { Initialize-IntelZugriff } catch { }
        if ($profil.pl -is [hashtable]) { Set-PlWerte (Get-Ganzzahl $profil.pl.pl1) (Get-Ganzzahl $profil.pl.pl2) }
        if ($null -ne $profil.aufschlag -and [string]$profil.aufschlag -ne '') { Set-AufschlagWert ([int]$profil.aufschlag) }
        $takt = @($profil.takt | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
        if ($takt.Count -gt 0) {
            Initialize-IntelZugriff
            $werk = @($Script:Intel.werk.takt)
            if ($takt.Count -ne $werk.Count) { throw ('Das Profil enthält ' + $takt.Count + ' Takt-Werte, der Prozessor hat aber ' + $werk.Count + ' Einheiten.') }
            Set-Werte ([int[]]@(for ($i = 0; $i -lt $takt.Count; $i++) { [int]$werk[$i] - $takt[$i] }))
        }
        return
    }
    Initialize-CoZugriff
    if ($profil.pbo -is [hashtable]) {
        Set-PboWerte $profil.pbo.ppt $profil.pbo.tdc $profil.pbo.edc $profil.pbo.skalar $profil.pbo.fmax
    }
    $co = @($profil.co | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
    if ($co.Count -gt 0) {
        if ($co.Count -ne $Cpu.kerne) { throw ('Das Profil enthält ' + $co.Count + ' CO-Werte, der Prozessor hat aber ' + $Cpu.kerne + ' Kerne.') }
        Set-CoWerte $co
    }
}

function Use-Profil([string]$name) {
    Test-ProfilFrei
    $daten = Read-Profile
    $profil = Find-Profil $daten $name
    if ($null -eq $profil) { throw ('Profil „' + $name + '“ gibt es nicht.') }
    Invoke-Profil $profil
    if ([string]$daten.automatik.name -ieq [string]$profil.name) {
        $daten.automatik.zuletzt = Get-Zeitstempel
        Save-Profile $daten
    }
    Write-Ereignis 'ok' ('Profil „' + $profil.name + '“ angewendet (gültig bis zum Neustart).')
}

function Remove-Profil([string]$name) {
    $daten = Read-Profile
    $neu = New-Object System.Collections.ArrayList
    foreach ($profil in $daten.profile) { if ([string]$profil.name -ine $name) { [void]$neu.Add($profil) } }
    if ($neu.Count -eq $daten.profile.Count) { throw ('Profil „' + $name + '“ gibt es nicht.') }
    $daten.profile = $neu
    if ([string]$daten.automatik.name -ieq $name) {
        $daten.automatik = @{ name = ''; zuletzt = $null }
        Unregister-ProfilAufgabe
    }
    Save-Profile $daten
    Write-Ereignis 'info' ('Profil „' + $name + '“ gelöscht.')
}

# Ein Profil nach jeder Windows-Anmeldung anwenden (leerer Name schaltet ab).
function Set-ProfilAutomatik([string]$name) {
    $daten = Read-Profile
    if (-not $name) {
        $daten.automatik = @{ name = ''; zuletzt = $null }
        Save-Profile $daten
        Unregister-ProfilAufgabe
        Write-Ereignis 'info' 'Kein Profil wird mehr nach der Anmeldung angewendet.'
        return
    }
    $profil = Find-Profil $daten $name
    if ($null -eq $profil) { throw ('Profil „' + $name + '“ gibt es nicht.') }
    Register-ProfilAufgabe
    # Ist das Profil gerade aktiv, gilt es ab jetzt als angewendet (Absturzschutz zählt ab hier).
    $zuletzt = $null
    try {
        if ($Cpu.intel) {
            $takt = @($profil.takt | Where-Object { $null -ne $_ })
            if ($takt.Count -gt 0) {
                Initialize-IntelZugriff
                if (Test-CoGleich (Get-IntelTakte) $takt) { $zuletzt = Get-Zeitstempel }
            }
        } else {
            $co = @($profil.co | Where-Object { $null -ne $_ })
            if ($co.Count -gt 0 -and (Test-CoGleich (Get-CoWerte) $co)) { $zuletzt = Get-Zeitstempel }
        }
    } catch { }
    $daten.automatik = @{ name = [string]$profil.name; zuletzt = $zuletzt }
    Save-Profile $daten
    Write-Ereignis 'info' ('Profil „' + $profil.name + '“ wird nach jeder Anmeldung angewendet.')
}

function Register-ProfilAufgabe {
    try {
        $benutzer = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $aktion = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '" -ProfilAnwenden') -WorkingDirectory $Basis
        $ausloeser = New-ScheduledTaskTrigger -AtLogOn -User $benutzer
        $ausloeser.Delay = 'PT15S'
        $prinzipal = New-ScheduledTaskPrincipal -UserId $benutzer -RunLevel Highest -LogonType Interactive
        $einstellungen = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $Script:ProfilAufgabe -TaskPath $Script:AufgabePfad -Action $aktion -Trigger $ausloeser -Principal $prinzipal -Settings $einstellungen -Force | Out-Null
    } catch {
        throw ('Die Aufgabe für die Anmeldung ließ sich nicht anlegen: ' + $_.Exception.Message)
    }
}

function Unregister-ProfilAufgabe {
    try { Unregister-ScheduledTask -TaskName $Script:ProfilAufgabe -TaskPath $Script:AufgabePfad -Confirm:$false -ErrorAction Stop } catch { }
}

function Write-ProfilErgebnis([string]$text, [string]$typ) {
    Write-Log $typ $text
    try { Write-Json $Pfade.ProfilErgebnis @{ zeit = Get-Zeitstempel; text = $text; typ = $typ } } catch { }
}

function Show-ProfilErgebnis {
    $ergebnis = Read-Json $Pfade.ProfilErgebnis
    if ($ergebnis -and $ergebnis.text) {
        $typ = [string]$ergebnis.typ
        if (@('ok', 'info', 'warnung', 'fehler') -notcontains $typ) { $typ = 'info' }
        Write-Ereignis $typ ([string]$ergebnis.text)
    }
    Remove-Item -LiteralPath $Pfade.ProfilErgebnis -Force -ErrorAction SilentlyContinue
}

# Läuft nach der Anmeldung (Aufgabe, ohne Server). Absturzschutz: Gab es seit dem letzten Anwenden
# einen Absturz, wird das Profil nicht angewendet und die Automatik abgeschaltet.
function Invoke-ProfilBeimAnmelden {
    $daten = Read-Profile
    $name = [string]$daten.automatik.name
    if (-not $name) { Unregister-ProfilAufgabe; return }
    $profil = Find-Profil $daten $name
    if ($null -eq $profil) {
        $daten.automatik = @{ name = ''; zuletzt = $null }
        Save-Profile $daten
        Unregister-ProfilAufgabe
        Write-ProfilErgebnis ('Profil „' + $name + '“ gibt es nicht mehr, die Automatik ist aus.') 'warnung'
        return
    }
    $zuletzt = ConvertFrom-Zeitstempel $daten.automatik.zuletzt
    if ($zuletzt) {
        $info = Get-AbsturzInfo $zuletzt
        if ($info.unerwartet) {
            $daten.automatik = @{ name = ''; zuletzt = $null }
            Save-Profile $daten
            Unregister-ProfilAufgabe
            Write-ProfilErgebnis ('Profil „' + $name + '“ wurde nicht angewendet, weil es seit dem letzten Anwenden einen Absturz gab (' + $info.text + '). Die Automatik ist aus.') 'warnung'
            return
        }
    }
    $lauf = Read-Lauf
    if ($lauf -and [string]$lauf.status -eq 'laeuft') {
        Write-ProfilErgebnis ('Profil „' + $name + '“ wurde nach der Anmeldung nicht angewendet, weil ein Lauf fortgesetzt wird.') 'info'
        return
    }
    # Zeitpunkt vor dem Anwenden festschreiben: Stürzt das System beim Anwenden ab, greift der Absturzschutz
    # bei der nächsten Anmeldung auch beim ersten Mal.
    $daten.automatik.zuletzt = Get-Zeitstempel
    Save-Profile $daten
    Invoke-Profil $profil
    Write-ProfilErgebnis ('Profil „' + $name + '“ wurde nach der Anmeldung angewendet.') 'ok'
}

function Get-SpeicherInfo {
    if ($Cpu.intel) { return @{ ok = $true; speicher = (Get-IntelSpeicher) } }
    Initialize-CoZugriff
    try {
        $speicher = ConvertTo-Tabelle ([CoZugriff]::Speicher())
    } catch {
        throw (Get-Grundmeldung $_)
    }
    if ($speicher.timings) { $speicher.timings = ConvertTo-Tabelle $speicher.timings }
    if ($speicher.aod) { $speicher.aod = ConvertTo-Tabelle $speicher.aod }
    if ($speicher.modulListe) { $speicher.modulListe = @(foreach ($modul in $speicher.modulListe) { ConvertTo-Tabelle $modul }) }
    return @{ ok = $true; speicher = $speicher }
}

# Modellnummer der Familie 6 laut Windows, -1 = nicht erkennbar. 198 ist Arrow Lake auf dem Desktop.
function Get-CpuModell {
    if ($null -eq $Script:CpuModell) {
        $Script:CpuModell = -1
        try {
            $beschreibung = [string](@(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)[0].Caption)
            if ($beschreibung -match 'Family\s+6\s+Model\s+(\d+)') { $Script:CpuModell = [int]$Matches[1] }
        } catch { }
    }
    return $Script:CpuModell
}

# CoreStep: Timings aus dem Speichercontroller, nur lesend über das PawnIO-Modul IntelMCHBAR. Die Registerlage gilt für
# Arrow Lake auf dem Desktop (Core Ultra 200S und 200HX, Familie 6 Modell 198); andere Generationen bleiben außen vor.
function Get-IntelSpeicher {
    if ((Get-CpuModell) -ne 198) { throw 'Die Timings liest CoreStep bisher nur bei Arrow Lake für den Desktop (Core Ultra 200S).' }
    if (-not $Script:NativeOk) { throw ('Die nativen Hilfen fehlen: ' + $Script:NativeFehler) }
    if (-not (Test-PawnIo)) { throw 'PawnIO ist nicht installiert. Unter „Einrichtung“ lässt er sich installieren.' }
    if (-not (Test-Path -LiteralPath $Pfade.IntelMchbar)) { throw 'IntelMCHBAR.bin fehlt im Ordner „werkzeuge“ des Programmordners.' }
    if (-not [IntelSpeicher]::Bereit) {
        $fehler = [IntelSpeicher]::Laden($Pfade.IntelMchbar)
        if ($fehler) { throw $fehler }
    }
    $roh = ConvertTo-Tabelle ([IntelSpeicher]::Timings())
    if (-not $Script:MchbarProtokolliert) {
        $Script:MchbarProtokolliert = $true
        Write-Log 'info' ('Speichercontroller gelesen (Kanal 0): ' + [string]$roh.Roh)
    }
    $t = @{}
    foreach ($name in @('CL', 'CWL', 'RCDRD', 'RCDWR', 'RP', 'RAS', 'RTP', 'WRPRE', 'FAW', 'RRDS', 'RRDL', 'RFC', 'RFCpb', 'REFI')) { $t[$name] = [int]$roh[$name] }
    # Unbelegter Kanal oder andere Registerlage: lieber nichts anzeigen als falsche Werte.
    if ($t.CL -lt 10 -or $t.CL -gt 90 -or $t.RCDRD -lt 10 -or $t.RCDRD -gt 160 -or $t.RP -lt 10 -or $t.RP -gt 160 -or $t.RAS -lt 20 -or $t.RFC -lt 100) {
        throw ('Die gelesenen Timings sind nicht plausibel (CL ' + $t.CL + ', tRCD ' + $t.RCDRD + ', tRP ' + $t.RP + ', tRAS ' + $t.RAS + ', tRFC ' + $t.RFC + '). Die Rohwerte stehen im Protokoll.')
    }
    $t.RC = $t.RAS + $t.RP
    $t.Gear = [int]$roh.Gear
    # Befehlsrate: In Gear 2 sendet der Controller Befehle nur in jedem zweiten Takt, 2N ist dort die Grundeinstellung.
    $t.Cmd2T = $null
    if ($t.Gear -eq 2) {
        $t.Cmd2T = '2N'
        if ([int]$roh.CmdStretch -eq 1) { $t.Cmd2T = '4N' }
    }
    $stand = @{ typ = 'DDR5'; timings = $t; quelle = 'Speichercontroller' }
    $mts = Get-RamTakt
    if ($mts) { $stand.MCLK = [Math]::Round($mts / 2.0, 1); $stand.mts = $mts }
    return $stand
}

# ============================================================== Prüfprogramme

function Get-YcExe([string]$wahl, [string]$zweck) {
    $name = $wahl
    if ([string]::IsNullOrWhiteSpace($name) -or $name -eq 'auto') {
        if (-not $Cpu.amd) { $name = '13-HSW ~ Airi' }
        elseif ($zweck -eq 'bench') {
            switch ($Cpu.generation) {
                'Zen 5' { $name = '24-ZN5 ~ Komari' }
                'Zen 4' { $name = '22-ZN4 ~ Kizuna' }
                default { $name = '19-ZN2 ~ Kagari' }
            }
        } else {
            $name = '19-ZN2 ~ Kagari'
        }
    }
    $exe = Join-Path $Pfade.YcBin ($name + '.exe')
    if (-not (Test-Path -LiteralPath $exe)) { throw ('Die y-cruncher-Variante „' + $name + '“ wurde nicht gefunden. Bitte Komponenten laden.') }
    return $exe
}

function Get-Laufzeit($einst) {
    if ([string]$einst.laufzeitModus -eq 'minuten') { return [int]$einst.laufzeitMinuten * 60 }
    if ([string]$einst.programm -eq 'ycruncher') { return @($einst.ycruncher.tests).Count * [int]$einst.ycruncher.sekundenProTest + 10 }
    return [int]$einst.laufzeitMinuten * 60
}

# Dauer der Volllastprüfung in Minuten: Der Code-Test hat eine eigene Zeit, y-cruncher rechnet nach der aus der Automatik.
function Get-VolllastMinuten($einst) {
    if ([string]$einst.programm -eq 'codetest') { return [int]$einst.codetest.volllastMinuten }
    return [int]$einst.automatik.volllastMinuten
}

function Get-FftBereich($p95) {
    $riesig = @{ SSE = @(8960, 32768); AVX = @(8960, 32768); AVX2 = @(8960, 51200); AVX512 = @(8400, 65536) }
    $modus = [string]$p95.modus
    switch ([string]$p95.fft) {
        'Smallest'   { return ,@(4, 21) }
        'Small'      { return ,@(36, 248) }
        'Large'      { return ,@(448, 8192) }
        'Huge'       { return ,@($riesig[$modus][0], $riesig[$modus][1]) }
        'All'        { return ,@(4, $riesig[$modus][1]) }
        'Moderate'   { return ,@(1344, 4096) }
        'Heavy'      { return ,@(4, 1344) }
        'HeavyShort' { return ,@(4, 160) }
    }
    return ,@([int]$p95.fftMin, [int]$p95.fftMax)
}

function Write-YcKonfig([string]$pfad, $lps, $einst, [long]$speicher = 0) {
    if ($speicher -le 0) {
        $speicher = 13418572
        if (@($lps).Count -gt 1) { $speicher = 26567600 }
    }
    $zeilen = New-Object System.Collections.ArrayList
    [void]$zeilen.Add('{')
    [void]$zeilen.Add('    Action : "StressTest"')
    [void]$zeilen.Add('    StressTest : {')
    [void]$zeilen.Add('        AllocateLocally : "true"')
    [void]$zeilen.Add('        LogicalCores : [' + (@($lps) -join ' ') + ']')
    [void]$zeilen.Add('        TotalMemory : ' + $speicher)
    [void]$zeilen.Add('        SecondsPerTest : ' + [int]$einst.ycruncher.sekundenProTest)
    [void]$zeilen.Add('        SecondsTotal : 0')
    [void]$zeilen.Add('        StopOnError : "true"')
    [void]$zeilen.Add('        Tests : [')
    foreach ($test in @($einst.ycruncher.tests)) { [void]$zeilen.Add('            "' + $test + '"') }
    [void]$zeilen.Add('        ]')
    [void]$zeilen.Add('    }')
    [void]$zeilen.Add('}')
    [System.IO.File]::WriteAllLines($pfad, [string[]]$zeilen.ToArray(), (New-Object System.Text.ASCIIEncoding))
}

function Write-Prime95Konfig($einst, [int]$threads, [string]$ergebnisPfad) {
    $avx = 0; $avx2 = 0; $fma = 0; $avx512 = 0
    switch ([string]$einst.prime95.modus) {
        'AVX'    { $avx = 1 }
        'AVX2'   { $avx = 1; $avx2 = 1; $fma = 1 }
        'AVX512' { $avx = 1; $avx2 = 1; $fma = 1; $avx512 = 1 }
    }
    $schwach = (1 - $avx512) * 1048576 + (1 - $fma) * 32768 + (1 - $avx) * 16384
    $bereich = Get-FftBereich $einst.prime95
    $lokal = @(
        'RollingAverageIsFromV27=1'
        'CpuSupportsSSE=1'
        'CpuSupportsSSE2=1'
        ('CpuSupportsAVX=' + $avx)
        ('CpuSupportsAVX2=' + $avx2)
        ('CpuSupportsFMA3=' + $fma)
        ('CpuSupportsAVX512F=' + $avx512)
        'NumWorkers=1'
        ('NumCores=' + $threads)
        'CoresPerTest=1'
    )
    $prime = @(
        ('results.txt=' + $ergebnisPfad)
        'TortureHyperthreading=0'
        'TortureMem=0'
        'TortureTime=1'
        ('MinTortureFFT=' + $bereich[0])
        ('MaxTortureFFT=' + $bereich[1])
        ('TortureWeak=' + $schwach)
        'V24OptionsConverted=1'
        'V30OptionsConverted=1'
        'ExitOnX=1'
        'ResultsFileTimestampInterval=60'
        'EnableSetAffinity=0'
        'EnableSetPriority=0'
        'StressTester=1'
        'UsePrimenet=0'
        'ErrorCheck=1'
        'SumInputsErrorCheck=1'
    )
    [System.IO.File]::WriteAllLines((Join-Path $Pfade.P95Dir 'local.txt'), [string[]]$lokal, [System.Text.Encoding]::Default)
    [System.IO.File]::WriteAllLines((Join-Path $Pfade.P95Dir 'prime.txt'), [string[]]$prime, [System.Text.Encoding]::Default)
}

function Start-Konsolenprogramm([string]$exe, [string]$argumente, [string]$arbeitsordner) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $argumente
    $psi.WorkingDirectory = $arbeitsordner
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    return [System.Diagnostics.Process]::Start($psi)
}

function Set-Bindung($prozess, [long]$maske) {
    if ($Script:NativeOk) { [void][ZenStepNative]::Zuweisen($prozess) }
    if ($maske -ne 0) {
        try { $prozess.ProcessorAffinity = [IntPtr]$maske } catch { Write-Ereignis 'warnung' ('Prozessoraffinität konnte nicht gesetzt werden: ' + $_.Exception.Message) }
    }
}

# Startet den Code-Test auf den angegebenen logischen Prozessoren. Mit Lastwechsel pausiert er selbst immer wieder
# kurz; den Compiler nimmt er dazu, wenn der Haken gesetzt ist (cl.exe aus Visual Studio oder der mitgelieferte GCC).
function Start-CodeTest($lps, [string]$name, [string]$logPfad, $einst) {
    if (-not (Test-Path -LiteralPath $Pfade.CodeTest)) { throw 'ZenStep-Code-Test.exe fehlt im Ordner „werkzeuge“ des Programmordners.' }
    $maske = [long]0
    foreach ($lp in @($lps)) { $maske = $maske -bor ([long]1 -shl [int]$lp) }
    $argumente = '--log "' + $logPfad + '" --maske ' + $maske.ToString('X') + ' --name ' + $name
    if ($einst.lastwechsel -and $einst.lastwechsel.aktiv) { $argumente += ' --wechsel' }
    $compiler = Find-Compiler
    if ($einst.codetest -and $einst.codetest.compiler -and $compiler.pfad -and (Test-Path -LiteralPath $Pfade.CodeQuelle)) {
        $argumente += ' --compiler "' + $compiler.pfad + '" --compiler-art ' + $compiler.art + ' --quelle "' + $Pfade.CodeQuelle + '" --arbeit "' + $Pfade.Arbeit + '" --referenz "' + (Join-Path $Pfade.Arbeit ('kompilat-referenz-' + $compiler.art + '.txt')) + '"'
    }
    return (Start-Konsolenprogramm $Pfade.CodeTest $argumente $Pfade.Arbeit)
}

function Get-StilleFehler($job, [DateTime]$jetzt) {
    $prozessId = 0
    try { $prozessId = [int]$job.prozess.Id } catch { }
    if ($prozessId -gt 0 -and (Test-WerFault $prozessId)) {
        return @{ ok = $false; typ = 'PROZESS'; grund = 'Der Code-Test ist abgestürzt, Windows hielt das Programm für einen Fehlerbericht an.' }
    }
    $dauer = [int][Math]::Round(($jetzt - $job.letzteZeile).TotalSeconds)
    $wo = ''
    if ($job.test) { $wo = ' (Abschnitt ' + $job.test + ')' }
    return @{ ok = $false; typ = 'LAST'; grund = ('Der Code-Test meldet sich seit ' + $dauer + ' s nicht mehr' + $wo + '. Meist hängt das Programm, weil der Kern mit dieser Einstellung nicht stabil ist.') }
}

# $kern ist bei Intel die Einheit; die logischen Prozessoren des geprüften Kerns kommen dann als $lpsVorgabe.
function Start-Stresstest([int]$kern, $lpsVorgabe = $null) {
    $einst = $Script:Lauf.einstellungen
    $threads = [int]$einst.threads
    if (-not $Cpu.smt) { $threads = 1 }
    $lps = $lpsVorgabe
    if ($null -eq $lps) { $lps = Get-KernLps $kern $threads }
    $lps = @($lps)
    $threads = $lps.Count
    $maske = [long]0
    foreach ($lp in $lps) { $maske = $maske -bor ([long]1 -shl [int]$lp) }
    $jetzt = [DateTime]::Now
    $job = @{
        art = 'stress'; kern = $kern; lps = $lps; programm = [string]$einst.programm
        start = $jetzt; logPfad = $null; logPos = [long]0; logRest = ''; naechsterLog = $jetzt
        test = ''; bestanden = 0; zeilen = 0; letzteZeilen = (New-Object System.Collections.ArrayList)
        taktSumme = 0.0; taktAnzahl = 0
        letzteCpuZeit = 0.0; letzteCpuMessung = $jetzt; niedrigeLastSeit = $null
        naechsteWhea = $jetzt.AddSeconds(5); letzteZeile = $jetzt; runden = [long]0; kompilate = 0
    }
    if ($einst.programm -eq 'codetest') {
        $job.logPfad = Join-Path $Pfade.Arbeit ('codetest-kern' + $kern + '.log')
        Remove-Item -LiteralPath $job.logPfad -Force -ErrorAction SilentlyContinue
        $prozess = Start-CodeTest $lps ('kern' + $kern) $job.logPfad $einst
    } elseif ($einst.programm -eq 'prime95') {
        if (-not (Test-Path -LiteralPath $Pfade.P95)) { throw 'Prime95 fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
        $job.logPfad = Join-Path $Pfade.Arbeit 'prime95-ergebnisse.txt'
        Remove-Item -LiteralPath $job.logPfad -Force -ErrorAction SilentlyContinue
        Write-Prime95Konfig $einst $threads $job.logPfad
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Pfade.P95
        $psi.Arguments = '-t'
        $psi.WorkingDirectory = $Pfade.P95Dir
        $psi.UseShellExecute = $true
        $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
        $prozess = [System.Diagnostics.Process]::Start($psi)
    } else {
        $exe = Get-YcExe ([string]$einst.ycruncher.binary) 'stress'
        $job.logPfad = Join-Path $Pfade.Arbeit ('y-cruncher-kern' + $kern + '.log')
        Remove-Item -LiteralPath $job.logPfad -Force -ErrorAction SilentlyContinue
        $konfig = Join-Path $Pfade.Arbeit 'stresstest.cfg'
        Write-YcKonfig $konfig $lps $einst
        $argumente = 'priority:-1 colors:0 pause:-2 skip-warnings logfile:"' + $job.logPfad + '" config "' + $konfig + '"'
        $prozess = Start-Konsolenprogramm $exe $argumente $Pfade.Arbeit
    }
    if ($null -eq $prozess) { throw 'Das Prüfprogramm konnte nicht gestartet werden.' }
    Set-Bindung $prozess $maske
    $job.prozess = $prozess
    $job.dauer = Get-Laufzeit $einst
    $job.ende = $jetzt.AddSeconds($job.dauer)
    # Lastwechsel: das Programm alle 1 bis 4 s für 0,05 bis 1 s anhalten, damit der Kern ständig zwischen Leerlauf und
    # vollem Takt wechselt. Die ersten 5 s laufen ohne Pause; Pausen zählen bei der Lastmessung nicht mit.
    $job.lastwechsel = $false
    $job.letztePause = 0.0
    # Der Code-Test wechselt die Last selbst und hält dabei auch den Compiler an.
    if ($Script:NativeOk -and $einst.lastwechsel -and $einst.lastwechsel.aktiv -and $einst.programm -ne 'codetest') {
        try {
            [Lastwechsel]::Starten($prozess.Handle, 5000, 1000, 4000, 50, 1000)
            $job.lastwechsel = $true
        } catch {
            Write-Ereignis 'warnung' ('Lastwechsel nicht möglich, der Test läuft ohne: ' + $_.Exception.Message)
        }
    }
    $Script:Job = $job
}

function Read-LogNeu($job) {
    if (-not $job.logPfad -or -not (Test-Path -LiteralPath $job.logPfad)) { return @() }
    $text = ''
    $strom = [System.IO.File]::Open($job.logPfad, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    try {
        if ($strom.Length -lt $job.logPos) { $job.logPos = [long]0; $job.logRest = '' }
        if ($strom.Length -eq $job.logPos) { return @() }
        [void]$strom.Seek($job.logPos, [System.IO.SeekOrigin]::Begin)
        $laenge = [int]($strom.Length - $job.logPos)
        $puffer = New-Object byte[] $laenge
        $gelesen = $strom.Read($puffer, 0, $laenge)
        $job.logPos = $job.logPos + $gelesen
        $text = [string]$job.logRest + [System.Text.Encoding]::UTF8.GetString($puffer, 0, $gelesen)
    } finally {
        $strom.Dispose()
    }
    $teile = $text -split '[\r\n]+'
    $job.logRest = $teile[$teile.Count - 1]
    if ($teile.Count -le 1) { return @() }
    return $teile[0..($teile.Count - 2)]
}

$Script:YcFehlerMuster = '(?i)error\(s\)|errors? encountered|exception encountered|^\s*failed\s+test'

function Test-Fehlerzeile([string]$programm, [string]$zeile) {
    if ($programm -eq 'codetest') { return ($zeile -match '^FEHLER') }
    if ($programm -eq 'prime95') {
        if ($zeile -match '(?i)\b0 errors\b') { return $false }
        return ($zeile -match '(?i)error|failure|illegal|rounding was|sum\(inputs\)')
    }
    return ($zeile -match $Script:YcFehlerMuster)
}

# Hinweise des Code-Tests als Warnung ins Protokoll, jeden Text nur einmal je Lauf (unter Volllast melden ihn alle Kerne).
$Script:CodeHinweise = @{ lauf = ''; texte = @{} }

function Write-CodeHinweis([string]$text) {
    $id = ''
    if ($Script:Lauf) { $id = [string]$Script:Lauf.id }
    if ([string]$Script:CodeHinweise.lauf -ne $id) { $Script:CodeHinweise = @{ lauf = $id; texte = @{} } }
    if ($Script:CodeHinweise.texte.ContainsKey($text)) { return }
    $Script:CodeHinweise.texte[$text] = $true
    Write-Ereignis 'warnung' ('Code-Test: ' + $text + '.')
}

function Read-JobZeilen($job) {
    foreach ($roh in @(Read-LogNeu $job)) {
        $zeile = ([string]$roh).Trim()
        if ($zeile -eq '') { continue }
        $job.zeilen++
        $job.letzteZeile = [DateTime]::Now
        # Code-Test: STAND-Zeilen (etwa alle 2 s) zeigen Abschnitt und Fortschritt und beweisen, dass er noch rechnet.
        if ($job.programm -eq 'codetest' -and $zeile -match '^STAND\s+(\S+)\s+runden=(\d+)\s+speicher=(\d+)\s+kompilate=(\d+)') {
            $job.test = $Matches[1]; $job.runden = [long]$Matches[2]; $job.kompilate = [int]$Matches[4]; $job.bestanden = [int]$Matches[4]
            continue
        }
        # Code-Test: Ein HINWEIS betrifft die Umgebung (etwa ein Compiler, der sich nicht starten lässt), nicht den Kern.
        # Er steht im Protokoll und zählt nie als Fehler.
        if ($job.programm -eq 'codetest' -and $zeile -match '^HINWEIS\s+(.+)$') { Write-CodeHinweis $Matches[1]; continue }
        [void]$job.letzteZeilen.Add($zeile)
        while ($job.letzteZeilen.Count -gt 12) { $job.letzteZeilen.RemoveAt(0) }
        if ($job.programm -eq 'ycruncher') {
            if ($zeile -match 'Running\s+([A-Za-z0-9]+)\s*:') { $job.test = $Matches[1] }
            if ($zeile -match '\bPassed\b') { $job.bestanden++ }
        } else {
            if ($zeile -match '(?i)self-test\s+(\d+K)\s+passed') { $job.bestanden++; $job.test = $Matches[1] }
        }
        if (Test-Fehlerzeile $job.programm $zeile) { return $zeile }
    }
    return $null
}

function Get-NeueWhea($job) {
    $liste = @()
    $ereignisse = @()
    try {
        $ereignisse = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; StartTime = $job.start.AddSeconds(-2) } -ErrorAction Stop)
    } catch {
        return @()
    }
    foreach ($ereignis in $ereignisse) {
        # Über alle Tests hinweg merken, damit die Rückschau des nächsten Tests nichts doppelt meldet.
        $schluessel = [string]$ereignis.RecordId
        if ($Script:WheaGesehen.ContainsKey($schluessel)) { continue }
        $Script:WheaGesehen[$schluessel] = $true
        $prozessor = ($ereignis.Id -eq 18 -or $ereignis.Id -eq 19)
        $kern = $null
        $apic = $null
        if ($prozessor -and $ereignis.Properties.Count -gt 1) {
            try {
                $apic = [int]$ereignis.Properties[1].Value
                if ($Script:ApicZuKern.ContainsKey([string]$apic)) { $kern = [int]$Script:ApicZuKern[[string]$apic] }
            } catch { }
        }
        $text = 'WHEA ' + $ereignis.Id
        if ($null -ne $apic) { $text += (', APIC ' + $apic) }
        $nachricht = [string]$ereignis.Message
        $erste = @($nachricht -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1)
        if ($erste.Count -gt 0) { $text += (': ' + $erste[0].Trim()) }
        $typ = $null
        if ($nachricht -match '(?im)^\s*(?:Error Type|Fehlertyp)\s*:\s*(.+?)\s*$') { $typ = (($Matches[1] -replace '(?i)\s+error$', '') -replace '(?i)\s*-\s*fehler$|\s+fehler$', '').Trim() }
        $schwer = $null
        if ($nachricht -match '(?i)fatal|schwerwiegend') { $schwer = $true } elseif ($nachricht -match '(?i)corrected|korrigiert') { $schwer = $false }
        $zeit = $null
        try { $zeit = Format-Zeit $ereignis.TimeCreated } catch { }
        $liste += ,@{ kern = $kern; text = $text; prozessor = $prozessor; id = [int]$ereignis.Id; apic = $apic; typ = $typ; schwer = $schwer; zeit = $zeit }
    }
    return $liste
}

# Name eines Exitcodes, mit dem ein Programm abstürzt (NTSTATUS); leer bei anderen Codes.
function Get-AbsturzName($code) {
    if ($code -isnot [int] -or $code -ge 0) { return '' }
    $namen = @{ 'C0000005' = 'Zugriffsverletzung'; 'C000001D' = 'ungültiger Befehl'; 'C0000094' = 'Division durch null'; 'C0000096' = 'privilegierter Befehl'
        'C00000FD' = 'Stapelüberlauf'; 'C0000409' = 'Sofortabbruch'; 'C0000374' = 'beschädigter Heap'; '80000003' = 'Haltepunkt' }
    $hex = ([uint32](([int64]$code) -band [int64]4294967295)).ToString('X8')
    if ($namen.ContainsKey($hex)) { return [string]$namen[$hex] }
    return ''
}

function Get-ProgrammName([string]$programm) {
    if ($programm -eq 'prime95') { return 'Prime95' }
    if ($programm -eq 'codetest') { return 'Der Code-Test' }
    return 'y-cruncher'
}

function Get-EndeText([string]$programm, $code) {
    $name = Get-ProgrammName $programm
    if ($code -is [int] -and $code -lt 0) {
        $text = '0x' + ([uint32](([int64]$code) -band [int64]4294967295)).ToString('X8')
        $absturz = Get-AbsturzName $code
        if ($absturz) { $text = $absturz + ', ' + $text }
        return ($name + ' ist abgestürzt (' + $text + ').')
    }
    return ($name + ' hat sich unerwartet beendet (Exitcode ' + $code + ').')
}

# Hält Windows ein abgestürztes Programm für einen Fehlerbericht fest, läuft WerFault mit dessen Prozessnummer.
function Test-WerFault([int]$prozessId) {
    try {
        foreach ($p in @(Get-CimInstance -ClassName Win32_Process -Filter "Name='WerFault.exe' OR Name='WerFaultSecure.exe'" -ErrorAction Stop)) {
            if ([string]$p.CommandLine -match ('(?i)\s-p\s+' + $prozessId + '(\s|$)')) { return $true }
        }
    } catch { }
    return $false
}

# Fehler bei fehlender Last. $job ist der Test oder ein Teil der Volllastprüfung.
function Get-LastFehler($job, [DateTime]$jetzt) {
    $name = Get-ProgrammName ([string]$job.programm)
    $prozessId = 0
    try { $prozessId = [int]$job.prozess.Id } catch { }
    if ($prozessId -gt 0 -and (Test-WerFault $prozessId)) {
        return @{ ok = $false; typ = 'PROZESS'; grund = ($name + ' ist abgestürzt, Windows hielt das Programm für einen Fehlerbericht an.') }
    }
    $dauer = [int][Math]::Round(($jetzt - $job.niedrigeLastSeit).TotalSeconds)
    $prozent = 0
    if ($null -ne $job.letzterAnteil) { $prozent = [int][Math]::Round([Math]::Max(0.0, [double]$job.letzterAnteil) * 100) }
    return @{ ok = $false; typ = 'LAST'; grund = ($name + ' rechnet seit ' + $dauer + ' s nicht mehr (Last ' + $prozent + ' %). Meist hängt das Programm, weil der Kern mit dieser Einstellung nicht stabil ist.') }
}

function Get-LastwechselPause { return [double][Lastwechsel]::PauseSekunden }

# Last eines Prüfprogramms seit der letzten Messung, bezogen auf seine Threads (1 = voll). $null, wenn nicht messbar.
# Mit Lastwechsel zählt nur die Zeit, in der das Programm rechnen durfte.
function Get-Lastanteil($job, [double]$spanne) {
    try {
        $cpuZeit = $job.prozess.TotalProcessorTime.TotalSeconds
        $delta = $cpuZeit - [double]$job.letzteCpuZeit
        $job.letzteCpuZeit = $cpuZeit
        $aktiv = $spanne
        if ($job.lastwechsel) {
            $pause = Get-LastwechselPause
            $aktiv = $spanne - ($pause - [double]$job.letztePause)
            $job.letztePause = $pause
            if ($aktiv -lt 0.5) { return $null }
        }
        $anteil = $delta / ($aktiv * [Math]::Max(1, @($job.lps).Count))
        $job.letzterAnteil = $anteil
        return $anteil
    } catch {
        return $null
    }
}

# Höchste Last der logischen Prozessoren eines Tests laut Leistungsindikatoren in Prozent (0 ohne Messung).
function Get-KernLast($job) {
    $roh = $Script:LastLpRoh
    $hoechste = 0.0
    if ($null -eq $roh) { return $hoechste }
    foreach ($eintrag in @($job.lps)) {
        $lp = [int]$eintrag
        if ($lp -lt $roh.Length -and [double]$roh[$lp] -gt $hoechste) { $hoechste = [double]$roh[$lp] }
    }
    return $hoechste
}

# Fehlende Last: Rechnet das Programm 8 Sekunden lang mit weniger als der Hälfte, hängt es. Rückgabe $true dann.
# Ist der Kern dabei ausgelastet, rechnet dort ein anderes Programm; das zählt nicht als Hänger.
function Test-LastFehlt($job, $anteil, [DateTime]$fensterStart, [DateTime]$jetzt) {
    if ($null -eq $anteil) { return $false }
    if ($anteil -ge 0.5 -or (Get-KernLast $job) -ge 70) { $job.niedrigeLastSeit = $null; return $false }
    if ($null -eq $job.niedrigeLastSeit) { $job.niedrigeLastSeit = $fensterStart }
    return (($jetzt - $job.niedrigeLastSeit).TotalSeconds -ge 8)
}

function Test-Stresszustand {
    $job = $Script:Job
    $einst = $Script:Lauf.einstellungen
    $jetzt = [DateTime]::Now
    $sekunden = ($jetzt - $job.start).TotalSeconds

    if ($jetzt -ge $job.naechsterLog) {
        $job.naechsterLog = $jetzt.AddMilliseconds(900)
        $fehlerzeile = Read-JobZeilen $job
        if ($fehlerzeile) { return @{ ok = $false; typ = 'RECHENFEHLER'; grund = $fehlerzeile } }
    }

    if ($job.prozess.HasExited) {
        Start-Sleep -Milliseconds 400
        $fehlerzeile = Read-JobZeilen $job
        if ($fehlerzeile) { return @{ ok = $false; typ = 'RECHENFEHLER'; grund = $fehlerzeile } }
        if ($job.logRest -and (Test-Fehlerzeile $job.programm ([string]$job.logRest))) { return @{ ok = $false; typ = 'RECHENFEHLER'; grund = ([string]$job.logRest).Trim() } }
        $code = $null
        try { $code = $job.prozess.ExitCode } catch { }
        # Startfehler nur, wenn das Programm kaum gerechnet hat und nicht abgestürzt ist (Prime95 schreibt
        # anfangs keine Zeilen; ein früher Absturz durch einen zu tiefen CO-Wert ist ein Fehler unter Last).
        $rechenzeit = 0.0
        try { $rechenzeit = $job.prozess.TotalProcessorTime.TotalSeconds } catch { }
        $absturz = ((Get-AbsturzName $code) -ne '')
        if ($sekunden -lt 20 -and $job.zeilen -eq 0 -and $rechenzeit -lt 2 -and -not $absturz) {
            return @{ ok = $null; typ = 'STARTFEHLER'; grund = ('Das Prüfprogramm hat sich sofort beendet (Exitcode ' + $code + '). Bitte Komponenten und Einstellungen prüfen.') }
        }
        return @{ ok = $false; typ = 'PROZESS'; grund = (Get-EndeText ([string]$job.programm) $code) }
    }

    # Auch zum Testende noch einmal prüfen, sonst gehen Meldungen der letzten Sekunden verloren.
    if ($einst.whea.aktiv -and ($jetzt -ge $job.naechsteWhea -or ($jetzt -ge $job.ende -and -not $job.wheaAmEnde))) {
        $job.naechsteWhea = $jetzt.AddSeconds(5)
        if ($jetzt -ge $job.ende) { $job.wheaAmEnde = $true }
        foreach ($whea in @(Get-NeueWhea $job)) {
            if (-not $whea.prozessor) {
                Write-Ereignis 'warnung' ('WHEA-Meldung (kein Prozessorkern): ' + $whea.text)
                continue
            }
            if ($null -eq $whea.kern -or [int]$whea.kern -eq [int]$job.kern) {
                if ($einst.whea.alsFehler) { return @{ ok = $false; typ = 'WHEA'; grund = $whea.text } }
                Write-Ereignis 'warnung' ('WHEA-Meldung am geprüften ' + (Get-EinheitName ([int]$job.kern)) + ': ' + $whea.text) $job.kern
            } else {
                Write-Ereignis 'warnung' ('WHEA-Meldung an ' + (Get-EinheitName ([int]$whea.kern)) + ' (gerade nicht geprüft): ' + $whea.text) $whea.kern
                $kd = $Script:Lauf.kerne[[int]$whea.kern]
                $kd.whea = [int]$kd.whea + 1
            }
        }
    }

    if ($job.programm -eq 'codetest') {
        # Der Code-Test meldet sich mindestens alle 2 s, auch während der Compiler läuft. Bleibt er still, hängt er.
        if ($sekunden -ge 15 -and ($jetzt - $job.letzteZeile).TotalSeconds -ge 20) { return (Get-StilleFehler $job $jetzt) }
    } else {
        # Last alle 2 Sekunden: Ohne Last zeigt der Kern nur noch Leerlauftakt, der Test wäre wertlos. Das erste Fenster
        # enthält den Programmstart und zählt nicht.
        $spanne = ($jetzt - $job.letzteCpuMessung).TotalSeconds
        if ($sekunden -ge 6 -and $spanne -ge 2) {
            $fensterStart = $job.letzteCpuMessung
            $job.letzteCpuMessung = $jetzt
            $anteil = Get-Lastanteil $job $spanne
            if (($fensterStart - $job.start).TotalSeconds -ge 1 -and (Test-LastFehlt $job $anteil $fensterStart $jetzt)) { return (Get-LastFehler $job $jetzt) }
        }
    }

    if ($jetzt -ge $job.ende) {
        # Bestanden nur, wenn das Programm bis zuletzt gerechnet hat. Fehlt am Ende gerade die Last, entscheidet die
        # Lastmessung: Kommt die Last zurück, ist der Test bestanden, sonst meldet sie den Hänger.
        if ($null -ne $job.niedrigeLastSeit) {
            if (($jetzt - $job.ende).TotalSeconds -lt 12) { return $null }
            return (Get-LastFehler $job $jetzt)
        }
        return @{ ok = $true; typ = 'OK'; grund = '' }
    }
    return $null
}

function Stop-JobProzess($job) {
    if ($null -eq $job) { return }
    if ($null -ne $job.teile) { foreach ($teil in @($job.teile)) { Stop-JobProzess $teil }; return }
    # Zuerst den Lastwechsel beenden, damit das Programm nicht angehalten zurückbleibt.
    if ($job.lastwechsel) { try { [Lastwechsel]::Beenden() } catch { }; $job.lastwechsel = $false }
    if ($null -eq $job.prozess) { return }
    try {
        if (-not $job.prozess.HasExited) {
            $job.prozess.Kill()
            [void]$job.prozess.WaitForExit(5000)
        }
    } catch { }
    try { $job.prozess.Dispose() } catch { }
}

function Stop-VerwaisteProzesse {
    $wurzeln = @(($Pfade.Komponenten + '\'), ($Pfade.Werkzeuge + '\'))
    foreach ($prozess in @(Get-Process -ErrorAction SilentlyContinue)) {
        try {
            $pfad = $prozess.Path
            if ($pfad -and @($wurzeln | Where-Object { $pfad.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) {
                $prozess.Kill()
                Write-Host ('Übrig gebliebenes Prüfprogramm beendet: ' + $prozess.ProcessName) -ForegroundColor Yellow
                Write-Log 'warnung' ('Übrig gebliebenes Prüfprogramm beendet: ' + $prozess.ProcessName)
            }
        } catch { }
    }
}

# ============================================================== Lauf speichern und laden

function Save-Lauf {
    $lauf = $Script:Lauf
    if ($null -eq $lauf) { return }
    $lauf.seq = [int]$lauf.seq + 1
    $lauf.heartbeat = Get-Zeitstempel
    $ziel = $Pfade.LaufA
    if (($lauf.seq % 2) -eq 0) { $ziel = $Pfade.LaufB }
    try { Write-Json $ziel $lauf } catch {
        Write-Host ('Lauf konnte nicht gespeichert werden: ' + $_.Exception.Message) -ForegroundColor Red
        Write-LogFehler 'fehler' ('Lauf konnte nicht gespeichert werden: ' + $_.Exception.Message) $_
    }
    $Script:LaufVersion++
    $Script:LetzterHeartbeat = [DateTime]::Now
}

function Read-Lauf {
    $a = Read-Json $Pfade.LaufA
    $b = Read-Json $Pfade.LaufB
    if ($null -eq $a) { return $b }
    if ($null -eq $b) { return $a }
    if ([int]$a.seq -ge [int]$b.seq) { return $a }
    return $b
}

function Remove-Lauf {
    Remove-Item -LiteralPath $Pfade.LaufA -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $Pfade.LaufB -Force -ErrorAction SilentlyContinue
    $Script:Lauf = $null
    $Script:LaufVersion++
}

function Get-AbsturzInfo([DateTime]$seit) {
    $info = @{ unerwartet = $false; text = ''; kerne = @() }
    $teile = @()
    try {
        $ereignisse = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 41, 6008, 1001; StartTime = $seit } -ErrorAction Stop)
        foreach ($ereignis in ($ereignisse | Sort-Object TimeCreated)) {
            if ($ereignis.Id -eq 41 -or $ereignis.Id -eq 6008) { $info.unerwartet = $true }
            if ($ereignis.Id -eq 1001 -and [string]$ereignis.ProviderName -match 'WER-SystemErrorReporting|BugCheck') {
                $info.unerwartet = $true
                $erste = @(([string]$ereignis.Message) -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1)
                if ($erste.Count -gt 0) { $teile += $erste[0].Trim() }
            }
        }
    } catch { }
    try {
        $whea = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; Id = 1, 18; StartTime = $seit } -ErrorAction Stop)
        foreach ($ereignis in $whea) {
            $info.unerwartet = $true
            $text = 'WHEA ' + $ereignis.Id
            if ($ereignis.Id -eq 18 -and $ereignis.Properties.Count -gt 1) {
                try {
                    $apic = [int]$ereignis.Properties[1].Value
                    $text += (', APIC ' + $apic)
                    if ($Script:ApicZuKern.ContainsKey([string]$apic)) {
                        $einheit = [int]$Script:ApicZuKern[[string]$apic]
                        $text += (' = ' + (Get-EinheitName $einheit))
                        $info.kerne += $einheit
                    }
                } catch { }
            }
            $teile += $text
        }
    } catch { }
    if ($info.unerwartet -and $teile.Count -eq 0) { $teile += 'unerwarteter Neustart' }
    $info.text = (@($teile | Select-Object -Unique)) -join '; '
    return $info
}

# Lauf aus einer älteren Version: fehlende Einstellungen aus den aktuellen übernehmen (Volllastprüfung). CoreStep rechnet
# ohne Sicherheitsabstand; Ergebnisse, die seit der Suche unverändert sind, werden wieder der letzte bestandene Multiplikator.
function Update-AlterLauf($lauf) {
    if ($null -eq $lauf -or [string]$lauf.status -eq 'fertig' -or $null -eq $lauf.einstellungen -or $null -eq $lauf.einstellungen.automatik) { return }
    $auto = $lauf.einstellungen.automatik
    $geaendert = $false
    if ($null -eq $auto.volllastMinuten) {
        $auto.volllastMinuten = [int]$Script:Einst.automatik.volllastMinuten
        $geaendert = $true
    }
    # Bis v0.38 galt diese Zeit auch für den Code-Test; ein damit begonnener Lauf behält sie.
    $code = $lauf.einstellungen.codetest
    if ($code -is [hashtable] -and $null -eq $code.volllastMinuten) {
        $code.volllastMinuten = [int]$auto.volllastMinuten
        $geaendert = $true
    }
    if ($Cpu.intel -and [int]$auto.sicherheitsabstand -gt 0) {
        $alt = [int]$auto.sicherheitsabstand
        $auto.sicherheitsabstand = 0
        $geaendert = $true
        $liste = New-Object System.Collections.ArrayList
        for ($i = 0; $i -lt @($lauf.kerne).Count; $i++) {
            $kd = $lauf.kerne[$i]
            if (-not $kd.fertig -or $null -eq $kd.stabil -or $null -eq $kd.ergebnis) { continue }
            $vorher = [int]$kd.ergebnis
            if ($vorher -ne [Math]::Min([int]$auto.obereGrenze, [int]$kd.stabil + $alt)) { continue }
            $kd.ergebnis = [int]$kd.stabil
            if ($null -ne $kd.wert -and [int]$kd.wert -eq $vorher) { $kd.wert = [int]$kd.stabil }
            [void]$liste.Add((Get-EinheitName $i) + ' ' + (Format-Wert $kd.stabil $i) + ' statt ' + (Format-Wert $vorher $i))
        }
        $text = 'Ohne Sicherheitsabstand: Ergebnis ist der letzte bestandene Multiplikator.'
        if ($liste.Count -gt 0) { $text += (' Angepasst: ' + ($liste -join ', ') + '.') }
        Write-Ereignis 'info' $text
    }
    if ($geaendert) { Save-Lauf }
}

function Restore-LaufNachStart {
    $lauf = Read-Lauf
    if ($null -eq $lauf) { return }
    $Script:Lauf = $lauf
    Update-AlterLauf $lauf
    if ($lauf.status -ne 'laeuft') { return }
    $bootzeit = $null
    try { $bootzeit = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime } catch { }
    if ($lauf.aktuell -and $lauf.aktuell.alle) {
        # Volllastprüfung: Ein Absturz zählt für die Einheit, die WHEA nennt; sonst endet die Prüfung ohne Änderung.
        $zeit = ConvertFrom-Zeitstempel $lauf.aktuell.zeit
        $lauf.aktuell = $null
        if ($bootzeit -and $zeit -and $bootzeit -gt $zeit) {
            $info = Get-AbsturzInfo $zeit
            if ($info.unerwartet) { Register-VolllastAbsturz $info }
            else { Write-Ereignis 'warnung' 'Der Rechner wurde während der Volllastprüfung neu gestartet, ohne dass ein Absturz protokolliert wurde. Sie beginnt von vorn.' }
        } else {
            Write-Ereignis 'info' 'Die Volllastprüfung wurde unterbrochen und beginnt von vorn.'
        }
    } elseif ($lauf.aktuell) {
        $kern = [int]$lauf.aktuell.kern
        $wert = [int]$lauf.aktuell.wert
        $zeit = ConvertFrom-Zeitstempel $lauf.aktuell.zeit
        $aktuellLps = $lauf.aktuell.lps
        $lauf.aktuell = $null
        if ($bootzeit -and $zeit -and $bootzeit -gt $zeit) {
            $info = Get-AbsturzInfo $zeit
            if ($info.unerwartet) {
                $grund = 'Systemabsturz während des Tests'
                if ($info.text) { $grund += (' (' + $info.text + ')') }
                $lp = $null
                if ($null -ne $aktuellLps) { $lp = @($aktuellLps)[0] }
                Register-Testergebnis $kern $wert $false 'ABSTURZ' $grund 0 0 0 0 $lp
            } else {
                Write-Ereignis 'warnung' ('Der Rechner wurde während des Tests von ' + (Get-EinheitName $kern) + ' neu gestartet, ohne dass ein Absturz protokolliert wurde. Der Test wird wiederholt.') $kern
                $lauf.wiederholenKern = $kern
            }
        } else {
            Write-Ereignis 'info' ('Der Test von ' + (Get-EinheitName $kern) + ' wurde unterbrochen und wird wiederholt.') $kern
            $lauf.wiederholenKern = $kern
        }
    }
    $Script:CoAngewandt = $null
    if ($lauf.status -eq 'laeuft') {
        if ($lauf.einstellungen.fortsetzen.aktiv) {
            $Script:FortsetzenUm = [DateTime]::Now.AddSeconds([int]$lauf.einstellungen.fortsetzen.countdown)
            Write-Ereignis 'info' ('Der Lauf wird in ' + [int]$lauf.einstellungen.fortsetzen.countdown + ' Sekunden fortgesetzt.')
        } else {
            $lauf.status = 'pausiert'
            $lauf.meldung = 'Nach dem Neustart pausiert.'
            # Wurde ZenStep ohne Systemneustart beendet, können noch Testwerte aktiv sein.
            if ($lauf.modus -ne 'pruefen') { Restore-Originalwerte }
        }
    }
    Save-Lauf
}

# ============================================================== Lauf: Ablauf

function Get-Reihenfolge($aktive, [string]$art) {
    $liste = @($aktive | ForEach-Object { [int]$_ } | Sort-Object)
    if ($art -eq 'sequenziell') { return ,$liste }
    if ($art -eq 'zufaellig') {
        if ($liste.Count -le 1) { return ,$liste }
        return ,@($liste | Get-Random -Count $liste.Count)
    }
    if ($Cpu.intel) {
        # Intel: erst alle P-Kerne, dann die E-Gruppen. Start-Lauf prüft beide als getrennte Blöcke.
        $p = @($liste | Where-Object { $Cpu.einheiten[$_].art -eq 'P' })
        $e = @($liste | Where-Object { $Cpu.einheiten[$_].art -ne 'P' })
        return ,(@($p) + @($e))
    }
    $anzahl = [int]$Cpu.kerne
    $haelfte = [int][Math]::Ceiling($anzahl / 2)
    $ergebnis = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $haelfte; $i++) {
        foreach ($kern in @($i, ($i + $haelfte))) {
            if ($kern -lt $anzahl -and $liste -contains $kern -and -not $ergebnis.Contains($kern)) { [void]$ergebnis.Add($kern) }
        }
    }
    return ,($ergebnis.ToArray())
}

# $nurVolllast (CoreStep, Prüfen): ohne Einzeltests gleich die Volllastprüfung mit dem aktuellen Takt.
function Start-Lauf([string]$modus, [bool]$nurVolllast = $false) {
    if (@('pruefen', 'absichern', 'ausloten') -notcontains $modus) { throw 'Unbekannter Modus.' }
    if ($nurVolllast -and -not ($Cpu.intel -and $modus -eq 'pruefen')) { throw 'Die Volllastprüfung allein gibt es nur bei CoreStep im Modus Prüfen.' }
    if ($Script:Lauf -and @('laeuft', 'pausiert') -contains [string]$Script:Lauf.status) { throw 'Es ist bereits ein Lauf aktiv. Bitte zuerst abbrechen.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Es läuft gerade ein Benchmark.' }
    if ($Script:KompProzess) { throw 'Die Komponenten werden gerade installiert.' }
    if ($Script:RamJob) { throw 'Es läuft gerade der RAM-Test.' }
    if (Test-FabricAktiv) { throw 'Es läuft gerade die Messung für NGU und D2D.' }
    $einst = Copy-Tief $Script:Einst
    Update-Voraussetzungen -Erzwingen
    if ($einst.programm -eq 'codetest') {
        if (-not $Script:Vor.codetest) { throw 'ZenStep-Code-Test.exe fehlt im Ordner „werkzeuge“ des Programmordners.' }
    } elseif ($nurVolllast) {
        # Die Volllastprüfung nutzt y-cruncher, auch wenn Prime95 als Prüfprogramm gewählt ist.
        if (-not $Script:Vor.yc) { throw 'y-cruncher fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
        $null = Get-YcExe ([string]$einst.ycruncher.binary) 'stress'
    } else {
        if ($einst.programm -eq 'ycruncher' -and -not $Script:Vor.yc) { throw 'y-cruncher fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
        if ($einst.programm -eq 'prime95' -and -not $Script:Vor.p95) { throw 'Prime95 fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
        if ($einst.programm -eq 'ycruncher') { $null = Get-YcExe ([string]$einst.ycruncher.binary) 'stress' }
    }
    $mitCo = ($modus -ne 'pruefen')
    if ($mitCo) {
        if ($Cpu.intel) {
            Initialize-IntelZugriff
        } else {
            if (-not $Cpu.amd) { throw 'Die Curve-Optimizer-Automatik funktioniert nur mit AMD-Ryzen-Prozessoren.' }
            if (-not $Script:Vor.smu) { throw 'ZenStates-Core fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
        }
    }
    if ($Cpu.intel -and @($Cpu.einheiten).Count -eq 0) { throw 'Die Kerne dieses Prozessors ließen sich nicht ermitteln.' }
    $original = $null
    $lesbar = $Script:Vor.smu
    if ($Cpu.intel) { $lesbar = ((Test-PawnIo) -and $Script:Vor.intelModul) }
    if ($lesbar) {
        try {
            $original = Get-Werte
            if ($Cpu.intel) { Update-TaktCache } else { $Script:CoCache = @{ werte = $original; zeit = Get-Zeitstempel; fehler = $null } }
            $Script:CoAngewandt = $original
        } catch {
            if ($mitCo) { throw }
            $original = $null
        }
    }
    $anzahl = [int]$Cpu.einheitenAnzahl
    $start = New-Object int[] $anzahl
    $hinweise = New-Object System.Collections.ArrayList
    $aktive = @(0..($anzahl - 1))
    # Unter Volllast rechnen immer alle Einheiten, deshalb zählen dann auch alle zum Lauf.
    if (@($einst.kerne).Count -gt 0 -and -not $nurVolllast) { $aktive = @($einst.kerne | ForEach-Object { [int]$_ }) }
    if ($nurVolllast -and (Get-VolllastMinuten $einst) -le 0) {
        if ($einst.programm -eq 'codetest') { $einst.codetest.volllastMinuten = 60 } else { $einst.automatik.volllastMinuten = 10 }
        [void]$hinweise.Add('In den Einstellungen ist die Volllastprüfung mit 0 min abgeschaltet; dieser Lauf rechnet ' + (Get-VolllastMinuten $einst) + ' min.')
    }
    # CoreStep, Prüfen: Nur übertaktete Einheiten brauchen die Prüfung. Maßstab ist der Originaltakt laut Intel, nicht der
    # Werkstakt (Takt beim Windows-Start), der eine Übertaktung im BIOS schon enthält.
    if ($Cpu.intel -and $modus -eq 'pruefen' -and $einst.pruefen.nurUebertaktet -and -not $nurVolllast) {
        $beimStart = $null
        if ($Script:Intel.werk) { $beimStart = @($Script:Intel.werk.takt) }
        if ($null -eq $original -or $null -eq $beimStart) {
            [void]$hinweise.Add('Der aktuelle Takt ließ sich nicht lesen, deshalb prüft CoreStep alle ausgewählten Einheiten.')
        } else {
            $takt = @(for ($i = 0; $i -lt $anzahl; $i++) { [int]$beimStart[$i] - [int]$original[$i] })
            $bewertung = Get-IntelUebertaktet $takt
            $flags = $bewertung.flags
            $massstab = [string]$bewertung.massstab
            $ueber = @($aktive | Where-Object { $flags[$_] })
            if ($ueber.Count -eq 0) {
                [void]$hinweise.Add('Keine ausgewählte Einheit läuft über ' + $massstab + ', deshalb prüft CoreStep alle.')
            } elseif ($ueber.Count -lt $aktive.Count) {
                $ohne = @($aktive | Where-Object { -not $flags[$_] } | ForEach-Object { [string]$Cpu.einheiten[$_].kurz + ' x' + $takt[$_] })
                [void]$hinweise.Add('Geprüft werden nur Einheiten über ' + $massstab + '. Ohne Prüfung: ' + ($ohne -join ', ') + '.')
                $aktive = $ueber
            }
        }
    }
    # ZenStep, Prüfen: übertaktet sind Kerne mit Curve-Optimizer-Wert ungleich 0; liegt die Boost-Grenze über dem maximalen
    # Boost laut AMD (Boost Override), takten alle Kerne höher und alle werden geprüft.
    if (-not $Cpu.intel -and $modus -eq 'pruefen' -and $einst.pruefen.nurUebertaktet) {
        $bewertung = $null
        if ($null -ne $original) { $bewertung = Get-AmdUebertaktet $original }
        if ($null -eq $bewertung) {
            [void]$hinweise.Add('Die Curve-Optimizer-Werte ließen sich nicht lesen, deshalb prüft ZenStep alle ausgewählten Kerne.')
        } else {
            $flags = $bewertung.flags
            $ueber = @($aktive | Where-Object { $flags[$_] })
            if ($bewertung.alle) {
                [void]$hinweise.Add([string]$bewertung.massstab + ', deshalb gelten alle Kerne als übertaktet.')
            } elseif ($ueber.Count -eq 0) {
                [void]$hinweise.Add('Kein ausgewählter Kern hat einen Curve-Optimizer-Wert ungleich 0 (' + [string]$bewertung.massstab + '), deshalb prüft ZenStep alle.')
            } elseif ($ueber.Count -lt $aktive.Count) {
                $ohne = @($aktive | Where-Object { -not $flags[$_] } | ForEach-Object { [string]$_ })
                [void]$hinweise.Add('Geprüft werden nur Kerne mit Curve-Optimizer-Wert ungleich 0 (' + [string]$bewertung.massstab + '). Ohne Prüfung, weil auf 0: Kern ' + ($ohne -join ', ') + '.')
                $aktive = $ueber
            }
        }
    }
    $turbo = $null
    if ($mitCo) {
        switch ([string]$einst.automatik.startwert) {
            'null'  { }
            'eigen' { $start = ConvertFrom-WerteText ([string]$einst.automatik.eigeneWerte) }
            default { for ($i = 0; $i -lt $anzahl; $i++) { $start[$i] = [int]$original[$i] } }
        }
        if ($Cpu.intel) {
            $werkTakt = @($Script:Intel.werk.takt)
            $bios = Get-IntelTurboGrenze
            if ($null -ne $bios) {
                # Über die Turbo-Grenze x<bios> (MSR 0x1AD) hebt die CPU keinen P-Kern; Startwerte darüber werden begrenzt.
                # Mit „OC per Core" im BIOS steht diese Grenze offen (hoch), dann lotet CoreStep die P-Kerne frei bis dorthin aus.
                $turbo = $bios
                $begrenzt = New-Object System.Collections.ArrayList
                foreach ($i in $aktive) {
                    if ($Cpu.einheiten[$i].art -ne 'P') { continue }
                    $deckel = [int]$werkTakt[$i] - $turbo
                    if ($start[$i] -lt $deckel) { $start[$i] = $deckel; [void]$begrenzt.Add([string]$Cpu.einheiten[$i].kurz) }
                }
                # Offen heißt: Die Grenze liegt über allem, was die Suche erreichen kann (höchster Werkstakt plus Suchbereich).
                $maxWerkP = 0
                foreach ($pe in @($Cpu.einheiten | Where-Object { $_.art -eq 'P' })) { if ([int]$werkTakt[[int]$pe.index] -gt $maxWerkP) { $maxWerkP = [int]$werkTakt[[int]$pe.index] } }
                if ($maxWerkP -gt 0 -and $turbo -ge $maxWerkP + [Math]::Abs([int]$Cpu.coMin)) {
                    [void]$hinweise.Add('Turbo-Grenze im BIOS: x' + $turbo + ' (MSR 0x1AD), offen. CoreStep lotet die P-Kerne bis zu ihrer Stabilitätsgrenze aus.')
                } else {
                    [void]$hinweise.Add('Turbo-Grenze im BIOS: x' + $turbo + ' (MSR 0x1AD). Höher läuft kein P-Kern; für mehr die Grenze im BIOS anheben (z. B. „OC per Core"; Intel 200S Boost muss dafür aus sein).')
                }
                if ($begrenzt.Count -gt 0) { [void]$hinweise.Add('Startwert auf die Turbo-Grenze x' + $turbo + ' begrenzt: ' + ($begrenzt -join ', ') + '.') }
            } else {
                [void]$hinweise.Add('Die Turbo-Grenze im BIOS (MSR 0x1AD) ließ sich nicht lesen. Ob ein P-Kern über dem Werkstakt wirklich höher läuft, zeigt dann erst der gemessene Takt.')
            }
        }
        $hoechster = [int](($start | Measure-Object -Maximum).Maximum)
        if ([int]$einst.automatik.obereGrenze -lt $hoechster) {
            $einst.automatik.obereGrenze = $hoechster
            [void]$hinweise.Add('Obergrenze für diesen Lauf auf ' + (Format-Grenze $hoechster) + ' angehoben (höchster Startwert).')
        }
        $tiefster = [int](($start | Measure-Object -Minimum).Minimum)
        if ([int]$einst.automatik.untereGrenze -gt $tiefster) {
            $einst.automatik.untereGrenze = $tiefster
            [void]$hinweise.Add('Untergrenze für diesen Lauf auf ' + (Format-Grenze $tiefster) + ' gesenkt (tiefster Startwert).')
        }
    } elseif ($original) {
        for ($i = 0; $i -lt $anzahl; $i++) { $start[$i] = [int]$original[$i] }
    }
    $kerne = @()
    for ($i = 0; $i -lt $anzahl; $i++) {
        $aktiv = ($aktive -contains $i)
        $ergebnis = $null
        if (-not $aktiv) { $ergebnis = [int]$start[$i] }
        $kd = @{
            index = $i; aktiv = $aktiv; start = [int]$start[$i]; wert = [int]$start[$i]
            stabil = $null; fehlerBei = $null; schritt = 'grob'; fertig = (-not $aktiv); instabil = $false; ergebnis = $ergebnis
            tests = 0; bestanden = 0; fehler = 0; whea = 0; letzterTakt = 0; verlauf = @()
        }
        if ($Cpu.intel) {
            # Intel: Kern der E-Gruppe, der als Nächstes geprüft wird, Zustand je Kern der Gruppe, Deckel beim Anheben.
            $kd.teil = 0
            $kd.deckel = $null
            $kd.deckelGrund = $null
            if ($null -ne $turbo -and $Cpu.einheiten[$i].art -eq 'P') {
                $kd.deckel = [int]$Script:Intel.werk.takt[$i] - $turbo
                $kd.deckelGrund = 'Turbo-Grenze x' + $turbo + ' im BIOS'
            }
            $kd.gemessen = $null
            $kd.teile = @(@($Cpu.einheiten[$i].kerne) | ForEach-Object { @{ lp = [int]$_.lps[0]; zustand = 'offen'; wert = $null } })
        }
        $kerne += ,$kd
    }
    Remove-Lauf
    $id = [DateTime]::Now.ToString('yyyyMMdd-HHmmss')
    $phase = 'pruefen'
    if ($modus -eq 'ausloten') { $phase = 'suche' }
    if ($modus -eq 'absichern') { $phase = 'absichern' }
    $originalListe = $null
    if ($original) { $originalListe = @($original) }
    # Intel: erst alle P-Kerne, danach die E-Gruppen, komplett getrennt (Suche und Endprüfung je Block).
    $reihenfolge = Get-Reihenfolge $aktive ([string]$einst.reihenfolge)
    $bloecke = $null
    if ($Cpu.intel -and -not $nurVolllast) {
        $pTeil = @($reihenfolge | Where-Object { $Cpu.einheiten[$_].art -eq 'P' })
        $eTeil = @($reihenfolge | Where-Object { $Cpu.einheiten[$_].art -ne 'P' })
        if ($pTeil.Count -gt 0 -and $eTeil.Count -gt 0) {
            $bloecke = @(@{ name = 'P-Kerne'; einheiten = $pTeil }, @{ name = 'E-Gruppen'; einheiten = $eTeil })
            $reihenfolge = $pTeil
            [void]$hinweise.Add('Reihenfolge: erst alle P-Kerne, danach die E-Gruppen, jeweils mit eigener Endprüfung.')
        }
    }
    $Script:Lauf = @{
        id = $id; modus = $modus; status = 'laeuft'; phase = $phase
        gestartet = Get-Zeitstempel; beendet = $null; meldung = ''
        einstellungen = $einst
        startwerte = @($start); originalwerte = $originalListe; endwerte = $null
        kerne = $kerne
        reihenfolge = $reihenfolge; bloecke = $bloecke; block = 0; startPhase = $phase
        pos = 0; zyklus = 1; zyklusFehler = $false; fehlerfreieZyklen = 0
        wiederholenKern = $null; weiterEinheit = $null; aktuell = $null; seq = 0; heartbeat = $null
        logDatei = (Join-Path $Pfade.Protokolle ($id + '_' + $modus + '.log')); nurVolllast = $nurVolllast
    }
    if ($nurVolllast) { $Script:Lauf.logDatei = Join-Path $Pfade.Protokolle ($id + '_volllast.log') }
    $Script:FortsetzenUm = $null
    $modusText = @{ pruefen = 'Prüfen'; absichern = 'Absichern'; ausloten = 'Ausloten' }[$modus]
    $programmText = 'y-cruncher'
    if ($einst.programm -eq 'prime95') { $programmText = 'Prime95' }
    if ($einst.programm -eq 'codetest') {
        $compiler = Find-Compiler
        $programmText = 'dem Code-Test ohne Compiler'
        if ($einst.codetest.compiler -and $compiler.pfad) { $programmText = 'dem Code-Test und dem Compiler ' + $compiler.name }
        elseif ($einst.codetest.compiler) { [void]$hinweise.Add('Für den Code-Test fehlt ein Compiler (kein Visual Studio, kein werkzeuge\gcc\cc1.exe); er läuft ohne den Abschnitt Compiler.') }
    }
    $umfang = [string]$aktive.Count + ' Kerne'
    if ($Cpu.intel) {
        $pAnzahl = @($aktive | Where-Object { $Cpu.einheiten[$_].art -eq 'P' }).Count
        $eAnzahl = $aktive.Count - $pAnzahl
        $teile = @()
        if ($pAnzahl -eq 1) { $teile += '1 P-Kern' } elseif ($pAnzahl -gt 1) { $teile += ([string]$pAnzahl + ' P-Kerne') }
        if ($eAnzahl -eq 1) { $teile += '1 E-Gruppe' } elseif ($eAnzahl -gt 1) { $teile += ([string]$eAnzahl + ' E-Gruppen') }
        $umfang = $teile -join ' und '
    }
    if ($nurVolllast) {
        $kernZahl = 0
        foreach ($e in @($Cpu.einheiten)) { $kernZahl += @($e.kerne).Count }
        $je = 'je Kern ein eigener y-cruncher.'
        if ($einst.programm -eq 'codetest') { $je = 'je Kern ein eigener Code-Test.' }
        $text = 'Lauf gestartet: Volllastprüfung ohne Einzeltests, alle ' + $kernZahl + ' Kerne gleichzeitig mit ihrem aktuellen Takt, ' + (Get-VolllastMinuten $einst) + ' min, ' + $je
        if ([string]$einst.programm -eq 'prime95') { $text += ' Sie nutzt y-cruncher, weil sich nur so ein Fehler dem Kern zuordnen lässt.' }
        Write-Ereignis 'info' $text
    } else {
        $wechselText = ''
        if ($einst.lastwechsel.aktiv) { $wechselText = ', mit Lastwechseln' }
        Write-Ereignis 'info' ('Lauf gestartet: ' + $modusText + ' mit ' + $programmText + ', ' + $umfang + ', ' + [Math]::Round((Get-Laufzeit $einst) / 60.0, 1).ToString($Script:Deutsch) + ' min je Test' + $wechselText + '.')
    }
    if ($mitCo) { Write-Ereignis 'info' ('Startwerte: ' + (Format-WertListe $start)) }
    foreach ($hinweis in $hinweise) { Write-Ereignis 'info' $hinweis }
    $messbar = ($Script:NativeOk -and [CoZugriff]::Bereit)
    if ($Cpu.intel) { $messbar = ($Script:NativeOk -and [IntelSteuerung]::Bereit) }
    if ([int]$einst.grenzen.temperatur -gt 0 -and -not $messbar) {
        $ohne = 'ZenStates-Core nicht geladen ist'
        if ($Cpu.intel) { $ohne = 'der Zugriff über PawnIO fehlt' }
        Write-Ereignis 'warnung' ('Die Temperaturgrenze wird in diesem Lauf nicht überwacht, weil ' + $ohne + '.')
    }
    if ($einst.fortsetzen.aktiv) { Register-FortsetzenAufgabe }
    Save-Lauf
    if ($nurVolllast) { Enter-Volllast }
}

function Get-NaechsterKern {
    $lauf = $Script:Lauf
    if ($null -ne $lauf.wiederholenKern) {
        $kern = [int]$lauf.wiederholenKern
        $lauf.wiederholenKern = $null
        if (-not $lauf.kerne[$kern].instabil -and -not ($lauf.phase -eq 'suche' -and $lauf.kerne[$kern].fertig)) { return $kern }
    }
    # Intel: Die Kerne einer E-Gruppe werden nacheinander geprüft, bevor die nächste Einheit dran ist.
    if ($null -ne $lauf.weiterEinheit) {
        $kern = [int]$lauf.weiterEinheit
        $lauf.weiterEinheit = $null
        if (-not $lauf.kerne[$kern].instabil -and -not ($lauf.phase -eq 'suche' -and $lauf.kerne[$kern].fertig)) { return $kern }
    }
    $reihe = @($lauf.reihenfolge)
    $anzahl = $reihe.Count
    if ($anzahl -eq 0) { return $null }
    if ($lauf.phase -eq 'suche') {
        for ($i = 0; $i -lt $anzahl; $i++) {
            $index = ([int]$lauf.pos + $i) % $anzahl
            $kern = [int]$reihe[$index]
            if (-not $lauf.kerne[$kern].fertig) {
                $lauf.pos = ($index + 1) % $anzahl
                return $kern
            }
        }
        return $null
    }
    $schutz = 0
    while ($true) {
        if ([int]$lauf.pos -ge $anzahl) {
            if ($lauf.phase -eq 'pruefen') {
                $soll = [int]$lauf.einstellungen.pruefen.zyklen
                if ($soll -gt 0 -and [int]$lauf.zyklus -ge $soll) { return $null }
            } else {
                if ($lauf.zyklusFehler) { $lauf.fehlerfreieZyklen = 0 } else { $lauf.fehlerfreieZyklen = [int]$lauf.fehlerfreieZyklen + 1 }
                if ([int]$lauf.fehlerfreieZyklen -ge [Math]::Max(1, [int]$lauf.einstellungen.automatik.validierungsZyklen)) { return $null }
                if ([int]$lauf.zyklus -ge 100) {
                    Write-Ereignis 'warnung' 'Höchstzahl von 100 Zyklen erreicht, der Lauf wird beendet.'
                    return $null
                }
            }
            $lauf.zyklus = [int]$lauf.zyklus + 1
            $lauf.pos = 0
            $lauf.zyklusFehler = $false
            Write-Ereignis 'info' ('Zyklus ' + $lauf.zyklus + ' beginnt.')
        }
        $kern = [int]$reihe[[int]$lauf.pos]
        $lauf.pos = [int]$lauf.pos + 1
        if ($lauf.phase -ne 'pruefen' -and $lauf.kerne[$kern].instabil) {
            $schutz++
            if ($schutz -gt (2 * $anzahl + 2)) { return $null }
            continue
        }
        return $kern
    }
}

function Get-CoVektor([int]$kern) {
    $lauf = $Script:Lauf
    if ($lauf.phase -eq 'pruefen') { return $null }
    $anzahl = [int]$Cpu.einheitenAnzahl
    $vektor = New-Object int[] $anzahl
    $andere = [string]$lauf.einstellungen.automatik.andereKerne
    for ($i = 0; $i -lt $anzahl; $i++) {
        $kd = $lauf.kerne[$i]
        # Endprüfung: Ergebniswerte; Einheiten eines späteren Blocks (Intel: E-Gruppen bei der P-Endprüfung) noch mit Startwert.
        # Volllastprüfung: alle Ergebniswerte, Einheiten außerhalb des Laufs mit ihrem Startwert.
        if ($lauf.phase -eq 'validierung' -or $lauf.phase -eq 'volllast') {
            if ($null -ne $kd.ergebnis) { $vektor[$i] = [int]$kd.ergebnis } else { $vektor[$i] = [int]$kd.start }
            continue
        }
        if ($lauf.phase -eq 'absichern') { $vektor[$i] = [int]$kd.wert; continue }
        if ($i -eq $kern) { $vektor[$i] = [int]$kd.wert; continue }
        if (-not $kd.aktiv) { $vektor[$i] = [int]$kd.start; continue }
        if ($andere -eq 'null') { $vektor[$i] = 0 }
        elseif ($andere -eq 'stabil') {
            if ($kd.fertig -and $null -ne $kd.ergebnis) { $vektor[$i] = [int]$kd.ergebnis }
            elseif ($null -ne $kd.stabil) { $vektor[$i] = [int]$kd.stabil }
            else { $vektor[$i] = [int]$kd.start }
        } else {
            $vektor[$i] = [int]$kd.start
        }
    }
    return ,$vektor
}

function Start-Kerntest([int]$kern) {
    $lauf = $Script:Lauf
    $kd = $lauf.kerne[$kern]
    $wert = [int]$kd.wert
    if ($lauf.phase -eq 'validierung') { $wert = [int]$kd.ergebnis }
    $lps = $null
    $teil = 0
    if ($Cpu.intel) {
        $teil = [int]$kd.teil
        $threads = [int]$lauf.einstellungen.threads
        if (-not $Cpu.smt) { $threads = 1 }
        $lps = Get-IntelTestLps $kern $teil $threads
    }
    $lauf.aktuell = @{ kern = $kern; wert = $wert; phase = 'co'; zeit = Get-Zeitstempel; start = $null; ende = $null; teil = $teil; lps = $lps }
    Save-Lauf
    $vektor = Get-CoVektor $kern
    if ($null -ne $vektor -and -not (Test-CoGleich $Script:CoAngewandt $vektor)) {
        # Notfall schon vor dem Schreiben scharf schalten: scheitert das Setzen halb, greift er trotzdem.
        Set-Notfall
        if ($Cpu.intel -and $lauf.phase -eq 'suche' -and $wert -lt 0) {
            # Über dem Werkstakt: Übernimmt die CPU den Takt nicht, endet die Suche dieser Einheit beim letzten wirksamen Wert.
            if (-not (Set-IntelSuchwerte $kern $vektor)) {
                $lauf.aktuell = $null
                Save-Lauf
                return
            }
        } else {
            Set-Werte $vektor
        }
        if (Test-CoGleich $vektor $lauf.originalwerte) { Clear-Notfall }
    }
    Start-Stresstest $kern $lps
    $lauf.aktuell.phase = 'test'
    $lauf.aktuell.start = Format-Zeit $Script:Job.start
    $lauf.aktuell.ende = Format-Zeit $Script:Job.ende
    if ($Cpu.intel) {
        $text = (Get-EinheitName $kern)
        if ($Cpu.einheiten[$kern].art -eq 'E') { $text += (', LP ' + @($lps)[0]) }
        $text += ' wird'
        if ($null -ne $vektor) { $text += (' mit ' + (Format-Wert $wert $kern)) }
        $text += ' geprüft'
    } else {
        $text = 'Kern ' + $kern + ' wird geprüft'
        if ($null -ne $vektor) { $text += (' mit CO ' + (Format-Co $wert)) }
    }
    Write-Ereignis 'info' ($text + '.') $kern
    Save-Lauf
}

# Intel, Suche über dem Werkstakt: Werte setzen. Lehnt die CPU den Takt der geprüften Einheit ab, wird der Suchschritt
# nicht geprüft; die Einheit bekommt einen Deckel (Rückgabe $false). Fehler an anderen Einheiten brechen ab wie sonst.
function Set-IntelSuchwerte([int]$kern, $vektor) {
    $werk = @($Script:Intel.werk.takt)
    $werte = @($vektor)
    $takte = [int[]]@(for ($i = 0; $i -lt $werte.Count; $i++) { [int]$werk[$i] - [int]$werte[$i] })
    $codes = Set-IntelTakte $takte
    $andere = @(for ($i = 0; $i -lt $werte.Count; $i++) { if ($i -ne $kern -and [int]$codes[$i] -ne 0) { (Get-EinheitName $i) + ' x' + $takte[$i] + ' (' + (Format-IntelCode ([int]$codes[$i])) + ')' } })
    if ($andere.Count -gt 0) {
        # Lehnt die CPU sogar Startwerte ab, ist meist das Übertakten gesperrt (Intel 200S Boost).
        $gesperrt = @(for ($i = 0; $i -lt $werte.Count; $i++) { if ($i -ne $kern -and [int]$codes[$i] -ge 100) { $i } }).Count -gt 0
        $zusatz = ''
        if ($gesperrt) { $zusatz = ' Ist im BIOS Intel 200S Boost an? Er sperrt das Übertakten.' }
        throw ('Takt nicht übernommen: ' + ($andere -join ', ') + '.' + $zusatz)
    }
    if ([int]$codes[$kern] -eq 0) { return $true }
    $grund = 'die CPU übernimmt x' + $takte[$kern] + ' nicht (' + (Format-IntelCode ([int]$codes[$kern])) + ')'
    # Abgelehnt schon über Werk, ohne dass die Einheit je über Werk stabil war: meist Intel 200S Boost (einmal je Lauf).
    $kd = $Script:Lauf.kerne[$kern]
    if ([int]$codes[$kern] -ge 100 -and [int]$werte[$kern] -lt 0 -and ($null -eq $kd.stabil -or [int]$kd.stabil -ge 0) -and -not $Script:Lauf.hinweis200S) {
        $grund += '; meist ist dann im BIOS Intel 200S Boost an, er sperrt das Übertakten'
        $Script:Lauf.hinweis200S = $true
    }
    Set-AnhebenDeckel $kern ([int]$werte[$kern]) $grund
    return $false
}

# Anheben über den Werkstakt wirkt nicht: Der Deckel liegt eine Stufe unter dem geprüften Wert. Ist der letzte stabile
# Wert schon dort, ist die Suche der Einheit fertig, ohne Sicherheitsabstand (die Grenze ist hier nicht die Stabilität).
function Set-AnhebenDeckel([int]$kern, [int]$wert, [string]$grund) {
    $lauf = $Script:Lauf
    $kd = $lauf.kerne[$kern]
    $kd.deckel = $wert + 1
    $kd.deckelGrund = $null
    $kd.teil = 0
    Write-Ereignis 'warnung' ((Get-EinheitName $kern) + ': Anheben auf ' + (Format-Wert $wert $kern) + ' wirkt nicht, ' + $grund + '.') $kern
    if ($null -ne $kd.stabil -and [int]$kd.stabil -le [int]$kd.deckel) {
        Complete-KernSuche $kern 'höher wirkt der Takt nicht' -OhneAbstand
        return
    }
    $kd.wert = [int]$kd.deckel
    Write-Ereignis 'schritt' ((Get-EinheitName $kern) + ': nächster Versuch ' + (Format-Wert $kd.wert $kern) + '.') $kern
}

function Step-Lauf {
    $lauf = $Script:Lauf
    if ($null -eq $lauf -or $lauf.status -ne 'laeuft') { return }
    if ($Script:FortsetzenUm) {
        if ([DateTime]::Now -lt $Script:FortsetzenUm) { return }
        $Script:FortsetzenUm = $null
        Write-Ereignis 'info' 'Der Lauf wird fortgesetzt.'
    }
    if ([string]$lauf.phase -eq 'volllast') { Step-Volllast; return }
    if ($null -eq $Script:Job) {
        $kern = Get-NaechsterKern
        # Ende der Suche: Endprüfung. Ende eines Blocks: nächster Block (Intel: erst P-Kerne, dann E-Gruppen),
        # Volllastprüfung oder Laufende.
        for ($schritt = 0; $null -eq $kern -and $schritt -lt 4; $schritt++) {
            if ($lauf.phase -eq 'suche') { Enter-Validierung } else { Complete-Block }
            if ($lauf.status -ne 'laeuft' -or [string]$lauf.phase -eq 'volllast') { return }
            $kern = Get-NaechsterKern
        }
        if ($null -eq $kern) { Complete-Lauf; return }
        try {
            Start-Kerntest $kern
        } catch {
            $meldung = $_.Exception.Message
            if ($Script:Job) { Stop-JobProzess $Script:Job; $Script:Job = $null }
            $lauf.aktuell = $null
            $lauf.wiederholenKern = $kern
            Suspend-Lauf ('Test konnte nicht gestartet werden: ' + $meldung) 'fehler'
        }
        return
    }
    if ($Script:Job.tempUeber) {
        $temperatur = [int][Math]::Round([double]$Script:Job.tempUeber)
        Suspend-Lauf ('Temperaturgrenze erreicht: ' + $temperatur + ' °C beim Test von ' + (Get-EinheitName ([int]$Script:Job.kern)) + '. Der Test wird nach dem Fortsetzen wiederholt.') 'warnung'
        return
    }
    $ergebnis = $null
    try { $ergebnis = Test-Stresszustand } catch { $ergebnis = @{ ok = $null; typ = 'INTERN'; grund = ('Interner Fehler: ' + $_.Exception.Message) } }
    if ($null -eq $ergebnis) { return }
    $job = $Script:Job
    Stop-JobProzess $job
    $Script:Job = $null
    $kern = [int]$job.kern
    $wert = [int]$lauf.aktuell.wert
    $takt = 0
    if ($job.taktAnzahl -gt 0) { $takt = [int][Math]::Round($job.taktSumme / $job.taktAnzahl) }
    $dauer = [int]([DateTime]::Now - $job.start).TotalSeconds
    $lauf.aktuell = $null
    if ($null -eq $ergebnis.ok) {
        $lauf.wiederholenKern = $kern
        Suspend-Lauf $ergebnis.grund 'fehler'
        return
    }
    $lp = $null
    if ($Cpu.intel) {
        $lp = [int]@($job.lps)[0]
        if (Complete-IntelTeiltest $kern $wert ([bool]$ergebnis.ok) $lp $takt $dauer ([double]$job.tempMax)) { Save-Lauf; return }
    }
    Register-Testergebnis $kern $wert ([bool]$ergebnis.ok) ([string]$ergebnis.typ) ([string]$ergebnis.grund) $takt $dauer ([double]$job.tempMax) ([double]$job.pptMax) $lp
    Save-Lauf
}

# Intel: Zustand je Kern einer E-Gruppe für die Anzeige (bestanden oder Fehler beim zuletzt geprüften Wert).
function Set-IntelTeilZustand([int]$kern, $lp, [bool]$ok, [int]$wert) {
    if (-not $Cpu.intel -or $null -eq $lp) { return }
    $kd = $Script:Lauf.kerne[$kern]
    foreach ($t in @($kd.teile)) {
        if ([int]$t.lp -eq [int]$lp) {
            $t.zustand = 'fehler'
            if ($ok) { $t.zustand = 'ok' }
            $t.wert = $wert
        }
    }
}

# Intel, nach einem bestandenen Test: Bei E-Gruppen folgt der nächste Kern der Gruppe, erst danach zählt das Ergebnis
# für die Einheit. Über dem Werkstakt muss der gemessene Takt dem Ziel folgen, sonst zählt der Test nicht als stabil.
# Rückgabe $true, wenn das Ergebnis damit erledigt ist.
function Complete-IntelTeiltest([int]$kern, [int]$wert, [bool]$ok, $lp, [int]$takt, [int]$dauer, [double]$tmax) {
    $lauf = $Script:Lauf
    $kd = $lauf.kerne[$kern]
    $einheit = $Cpu.einheiten[$kern]
    if (-not $ok) { return $false }
    if ($lauf.phase -eq 'suche' -and $wert -lt 0 -and $takt -gt 0 -and $null -ne $Script:Intel.werk) {
        $gemessen = [Math]::Round($takt / 100.0, 1)
        $ziel = [int]$Script:Intel.werk.takt[$kern] - $wert
        $wirkt = ($gemessen -ge $ziel - 0.6) -or ($null -ne $kd.gemessen -and $gemessen -ge [double]$kd.gemessen + 0.5)
        if (-not $wirkt) {
            $kd.tests = [int]$kd.tests + 1
            Add-Verlauf $kd @{ zeit = Get-Zeitstempel; wert = $wert; ok = $true; typ = 'WIRKUNGSLOS'; grund = ''; takt = $takt; dauer = $dauer; phase = [string]$lauf.phase; tmax = [Math]::Round($tmax, 1); pmax = 0; lp = $lp; wirkungslos = $true }
            Set-AnhebenDeckel $kern $wert ('gemessen wurden x' + $gemessen.ToString('0.0', $Script:Deutsch) + ' statt x' + $ziel)
            return $true
        }
    }
    if ($einheit.art -eq 'E' -and [int]$kd.teil + 1 -lt @($einheit.kerne).Count) {
        Set-IntelTeilZustand $kern $lp $true $wert
        $kd.teil = [int]$kd.teil + 1
        $lauf.weiterEinheit = $kern
        $taktText = ''
        if ($takt -gt 0) { $taktText = ', Ø ' + (Format-Takt $takt) }
        $wertText = ''
        if ($lauf.phase -ne 'pruefen') { $wertText = ' bei ' + (Format-Wert $wert $kern) }
        Write-Ereignis 'ok' ((Get-EinheitName $kern) + ', LP ' + $lp + ' bestanden' + $wertText + $taktText + '.') $kern
        return $true
    }
    if ($takt -gt 0) { $kd.gemessen = [Math]::Round($takt / 100.0, 1) }
    return $false
}

function Add-Verlauf($kd, $eintrag) {
    $verlauf = New-Object System.Collections.ArrayList
    foreach ($alt in @($kd.verlauf)) { if ($null -ne $alt) { [void]$verlauf.Add($alt) } }
    [void]$verlauf.Add($eintrag)
    while ($verlauf.Count -gt 40) { $verlauf.RemoveAt(0) }
    $kd.verlauf = $verlauf.ToArray()
}

function Register-Testergebnis([int]$kern, [int]$wert, [bool]$ok, [string]$typ, [string]$grund, [int]$takt, [int]$dauer, [double]$tmax = 0, [double]$pmax = 0, $lp = $null) {
    $lauf = $Script:Lauf
    $kd = $lauf.kerne[$kern]
    $auto = $lauf.einstellungen.automatik
    $kd.tests = [int]$kd.tests + 1
    if ($takt -gt 0) { $kd.letzterTakt = $takt }
    $eintrag = @{ zeit = Get-Zeitstempel; wert = $wert; ok = $ok; typ = $typ; grund = $grund; takt = $takt; dauer = $dauer; phase = [string]$lauf.phase; tmax = [Math]::Round($tmax, 1); pmax = [Math]::Round($pmax, 1) }
    if ($Cpu.intel) {
        $eintrag.lp = $lp
        Set-IntelTeilZustand $kern $lp $ok $wert
        $kd.teil = 0
    }
    Add-Verlauf $kd $eintrag

    $name = Get-EinheitName $kern
    if ($Cpu.intel -and $null -ne $lp -and $Cpu.einheiten[$kern].art -eq 'E') { $name += (', LP ' + $lp) }
    $wertText = ''
    if ($lauf.phase -ne 'pruefen') { $wertText = ' bei ' + (Format-Wert $wert $kern) }
    if ($ok) {
        $kd.bestanden = [int]$kd.bestanden + 1
        $taktText = ''
        if ($takt -gt 0) { $taktText = ', Ø ' + (Format-Takt $takt) }
        if ($tmax -gt 0) { $taktText += (', max ' + [int][Math]::Round($tmax) + ' °C') }
        Write-Ereignis 'ok' ($name + ' bestanden' + $wertText + $taktText + '.') $kern
    } else {
        $kd.fehler = [int]$kd.fehler + 1
        if ($lauf.phase -ne 'suche') { $lauf.zyklusFehler = $true }
        Write-Ereignis 'fehler' ($name + ' fehlgeschlagen' + $wertText + ': ' + $grund) $kern
    }

    switch ([string]$lauf.phase) {
        'pruefen' {
            if (-not $ok -and $lauf.einstellungen.pruefen.beiFehlerAnhalten) { Suspend-Lauf 'Angehalten nach Fehler (Einstellung „Bei Fehler anhalten“).' 'warnung' }
        }
        'suche' {
            Step-Suche $kern $wert $ok
        }
        default {
            if (-not $ok) {
                $oben = [int]$auto.obereGrenze
                if ($wert -ge $oben) {
                    $kd.instabil = $true
                    Write-Ereignis 'warnung' ((Get-EinheitName $kern) + ' ist auch an der Obergrenze ' + (Format-Wert $oben $kern) + ' nicht stabil und wird nicht weiter geprüft.') $kern
                } else {
                    $neu = [Math]::Min($oben, $wert + [int]$auto.feinSchritt)
                    if ($lauf.phase -eq 'validierung') { $kd.ergebnis = $neu }
                    $kd.wert = $neu
                    Write-Ereignis 'schritt' ((Get-EinheitName $kern) + ': Wert ' + (Format-Richtung) + ' auf ' + (Format-Wert $neu $kern) + '.') $kern
                    if ($auto.fehlerWiederholen) { $lauf.wiederholenKern = $kern }
                }
            }
        }
    }
}

# Nach einem Fehler wird der Wert sicherer: bei AMD höherer CO-Wert, bei Intel niedrigerer Takt.
function Format-Richtung {
    if ($Cpu.intel) { return 'gesenkt' }
    return 'angehoben'
}

function Step-Suche([int]$kern, [int]$wert, [bool]$ok) {
    $lauf = $Script:Lauf
    $kd = $lauf.kerne[$kern]
    $auto = $lauf.einstellungen.automatik
    $grob = [int]$auto.grobSchritt
    $fein = [int]$auto.feinSchritt
    $unten = [int]$auto.untereGrenze
    $oben = [int]$auto.obereGrenze
    $name = Get-EinheitName $kern
    if ($ok) {
        if ($null -eq $kd.stabil -or $wert -lt [int]$kd.stabil) { $kd.stabil = $wert }
        if ($wert -le $unten) { Complete-KernSuche $kern 'Untergrenze erreicht'; return }
        if ($null -ne $kd.fehlerBei) { $kd.schritt = 'fein' }
        $schritt = $grob
        if ($kd.schritt -eq 'fein') { $schritt = $fein }
        $naechster = [Math]::Max($unten, $wert - $schritt)
        if ($null -ne $kd.fehlerBei -and $naechster -le [int]$kd.fehlerBei) { Complete-KernSuche $kern ''; return }
        # Intel: Über dem Deckel wirkt ein höherer Takt nicht; die Suche endet ohne Sicherheitsabstand.
        if ($null -ne $kd.deckel -and $naechster -lt [int]$kd.deckel) {
            if ($wert -le [int]$kd.deckel) {
                $grund = 'höher wirkt der Takt nicht'
                if ($kd.deckelGrund) { $grund = [string]$kd.deckelGrund }
                Complete-KernSuche $kern $grund -OhneAbstand
                return
            }
            $naechster = [int]$kd.deckel
        }
        $kd.wert = $naechster
        Write-Ereignis 'schritt' ($name + ': nächster Schritt ' + (Format-Wert $naechster $kern) + '.') $kern
        return
    }
    if ($null -eq $kd.fehlerBei -or $wert -gt [int]$kd.fehlerBei) { $kd.fehlerBei = $wert }
    if ($null -ne $kd.stabil) {
        $kd.schritt = 'fein'
        $naechster = [int]$kd.stabil - $fein
        if ($naechster -le [int]$kd.fehlerBei) { Complete-KernSuche $kern ''; return }
        $kd.wert = $naechster
        Write-Ereignis 'schritt' ($name + ': zurück zum stabilen Wert, feiner Schritt ' + (Format-Wert $naechster $kern) + '.') $kern
        return
    }
    if ($wert -ge $oben) {
        $kd.instabil = $true
        Complete-KernSuche $kern 'auch an der Obergrenze nicht stabil'
        return
    }
    $kd.wert = [Math]::Min($oben, $wert + $grob)
    Write-Ereignis 'schritt' ($name + ': Startwert nicht stabil, nächster Versuch ' + (Format-Wert $kd.wert $kern) + '.') $kern
}

function Complete-KernSuche([int]$kern, [string]$zusatz, [switch]$OhneAbstand) {
    $lauf = $Script:Lauf
    $kd = $lauf.kerne[$kern]
    $auto = $lauf.einstellungen.automatik
    $kd.fertig = $true
    $name = Get-EinheitName $kern
    if ($null -ne $kd.stabil) {
        $abstand = [int]$auto.sicherheitsabstand
        if ($OhneAbstand -or $Cpu.intel) { $abstand = 0 }
        $kd.ergebnis = [Math]::Min([int]$auto.obereGrenze, [int]$kd.stabil + $abstand)
        $text = $name + ': Grenze gefunden, stabil bis ' + (Format-Wert $kd.stabil $kern)
        if ($null -ne $kd.fehlerBei) { $text += (', Fehler bei ' + (Format-Wert $kd.fehlerBei $kern)) }
        if ($zusatz) { $text += (' (' + $zusatz + ')') }
        if ($Cpu.intel) { $text += ('. Ergebnis: ' + (Format-Wert $kd.ergebnis $kern) + '.') }
        elseif ($OhneAbstand) { $text += ('. Ergebnis ohne Abstand: ' + (Format-Wert $kd.ergebnis $kern) + '.') }
        else { $text += ('. Ergebnis mit Abstand: ' + (Format-Wert $kd.ergebnis $kern) + '.') }
        Write-Ereignis 'ok' $text $kern
    } else {
        $kd.ergebnis = [int]$auto.obereGrenze
        $bitte = 'Bitte diesen Kern von Hand prüfen.'
        if ($Cpu.intel) { $bitte = 'Bitte von Hand prüfen.' }
        Write-Ereignis 'warnung' ($name + ': kein stabiler Wert gefunden (' + $zusatz + '). ' + $bitte) $kern
    }
    $kd.wert = $kd.ergebnis
}

function Enter-Validierung {
    $lauf = $Script:Lauf
    $auto = $lauf.einstellungen.automatik
    # Nur die Einheiten des laufenden Blocks; ein späterer Block (Intel: E-Gruppen) behält seine Startwerte.
    $teil = @($lauf.reihenfolge | ForEach-Object { [int]$_ })
    foreach ($i in $teil) {
        $kd = $lauf.kerne[$i]
        if ($null -eq $kd.ergebnis) { $kd.ergebnis = [int]$auto.obereGrenze }
        $kd.wert = [int]$kd.ergebnis
    }
    if ($null -ne $lauf.bloecke) {
        $block = @($lauf.bloecke)[[int]$lauf.block]
        $liste = (@($teil | ForEach-Object { (Get-EinheitName $_) + ' ' + (Format-Wert $lauf.kerne[$_].ergebnis $_) })) -join ', '
        Write-Ereignis 'ok' ('Suche der ' + [string]$block.name + ' abgeschlossen. Ergebnis: ' + $liste)
    } else {
        Write-Ereignis 'ok' ('Suche abgeschlossen. Ergebnis: ' + (Format-WertListe @($lauf.kerne | ForEach-Object { $_.ergebnis })))
    }
    if ([int]$auto.validierungsZyklen -le 0) { Complete-Block; return }
    $lauf.phase = 'validierung'
    $lauf.pos = 0
    $lauf.zyklus = 1
    $lauf.zyklusFehler = $false
    $lauf.fehlerfreieZyklen = 0
    $lauf.wiederholenKern = $null
    if ($null -ne $lauf.bloecke) {
        $block = @($lauf.bloecke)[[int]$lauf.block]
        $andere = 'die übrigen Einheiten noch auf ihren Startwerten'
        if ([int]$lauf.block -gt 0) { $andere = 'die P-Kerne mit ihren gefundenen Werten' }
        Write-Ereignis 'info' ('Endprüfung der ' + [string]$block.name + ' beginnt: mit ihren Ergebniswerten, ' + $andere + '.')
    } else {
        Write-Ereignis 'info' 'Endprüfung beginnt: alle Kerne gleichzeitig mit ihren Ergebniswerten.'
    }
    Save-Lauf
}

# Intel: Ist ein Block fertig (P-Kerne), folgt der nächste (E-Gruppen) mit eigener Suche und Endprüfung; sonst endet der Lauf.
function Complete-Block {
    $lauf = $Script:Lauf
    $naechster = [int]$lauf.block + 1
    if ($null -eq $lauf.bloecke -or $naechster -ge @($lauf.bloecke).Count) {
        if ((Test-VolllastVorgesehen $lauf) -and [string]$lauf.phase -ne 'volllast') { Enter-Volllast } else { Complete-Lauf }
        return
    }
    $alt = @($lauf.bloecke)[[int]$lauf.block]
    $neu = @($lauf.bloecke)[$naechster]
    $lauf.block = $naechster
    $lauf.reihenfolge = @($neu.einheiten | ForEach-Object { [int]$_ })
    $lauf.phase = [string]$lauf.startPhase
    $lauf.pos = 0
    $lauf.zyklus = 1
    $lauf.zyklusFehler = $false
    $lauf.fehlerfreieZyklen = 0
    $lauf.wiederholenKern = $null
    $lauf.weiterEinheit = $null
    Write-Ereignis 'ok' ([string]$alt.name + ' fertig. Jetzt die ' + [string]$neu.name + '.')
    Save-Lauf
}

# ============================================================== Volllastprüfung (Intel)
# Suche und Endprüfung belasten immer nur einen Kern. Unter Volllast fällt die Spannung stärker ab und die CPU wird heißer,
# deshalb rechnen nach dem Ausloten alle Kerne gleichzeitig mit ihren Ergebniswerten: je Kern ein eigener y-cruncher, damit
# sich ein Fehler dem Kern zuordnen lässt. Die betroffene Einheit wird eine Stufe gesenkt, dann beginnt die Prüfung von vorn.
# Am Ende von Prüfen rechnen alle Kerne mit ihrem aktuellen Takt; ein Fehler wird gemeldet, gesetzt wird nichts.

function Test-VolllastVorgesehen($lauf) {
    return ($Cpu.intel -and @('ausloten', 'pruefen') -contains [string]$lauf.modus -and (Get-VolllastMinuten $lauf.einstellungen) -gt 0)
}

function Enter-Volllast {
    $lauf = $Script:Lauf
    $minuten = Get-VolllastMinuten $lauf.einstellungen
    Update-Voraussetzungen -Erzwingen
    $codetest = ([string]$lauf.einstellungen.programm -eq 'codetest')
    if ($codetest -and -not $Script:Vor.codetest) {
        Write-Ereignis 'warnung' 'Die Volllastprüfung entfällt: ZenStep-Code-Test.exe fehlt im Ordner „werkzeuge“.'
        Complete-Lauf
        return
    }
    if (-not $codetest -and -not $Script:Vor.yc) {
        Write-Ereignis 'warnung' 'Die Volllastprüfung entfällt: y-cruncher fehlt. Bitte unter „Einrichtung“ die Komponenten laden.'
        Complete-Lauf
        return
    }
    $lauf.phase = 'volllast'
    $lauf.volllast = @{ durchgang = 0; minuten = $minuten; takte = $null; ende = $false; bestanden = $false }
    $lauf.aktuell = $null
    $lauf.wiederholenKern = $null
    $lauf.weiterEinheit = $null
    $kerne = 0
    foreach ($e in @($Cpu.einheiten)) { $kerne += @($e.kerne).Count }
    $je = ' je Kern ein eigener y-cruncher.'
    if ($codetest) { $je = ' je Kern ein eigener Code-Test.' }
    $text = 'Alle Einheiten fertig. Jetzt die Volllastprüfung: alle ' + $kerne + ' Kerne gleichzeitig mit ihren Ergebniswerten, ' + $minuten + ' min ohne Fehler,' + $je
    if ([string]$lauf.modus -eq 'pruefen') { $text = 'Einzeltests fertig. Jetzt die Volllastprüfung: alle ' + $kerne + ' Kerne gleichzeitig mit ihrem aktuellen Takt, ' + $minuten + ' min,' + $je }
    if ([string]$lauf.einstellungen.programm -eq 'prime95') { $text += ' Sie nutzt y-cruncher, weil sich nur so ein Fehler dem Kern zuordnen lässt.' }
    # Ohne Einzeltests steht das schon in der Startmeldung.
    if (-not $lauf.nurVolllast) { Write-Ereignis 'info' $text }
    Save-Lauf
}

function Start-Volllast {
    $lauf = $Script:Lauf
    $vv = $lauf.volllast
    $vv.durchgang = [int]$vv.durchgang + 1
    $vv.takte = $null
    # Vor dem Setzen merken, dass alle Kerne geprüft werden: Ein Absturz zählt dann für die Volllastprüfung.
    $lauf.aktuell = @{ kern = $null; alle = $true; wert = $null; phase = 'co'; zeit = Get-Zeitstempel; start = $null; ende = $null; teil = 0; lps = @() }
    Save-Lauf
    $vektor = Get-CoVektor -1
    $pruefen = ([string]$lauf.modus -eq 'pruefen')
    # Beim Prüfen gilt, was im BIOS steht: Hier wird nichts gesetzt.
    if (-not $pruefen -and -not (Test-CoGleich $Script:CoAngewandt $vektor)) {
        Set-Notfall
        Set-Werte $vektor
        if (Test-CoGleich $vektor $lauf.originalwerte) { Clear-Notfall }
    }
    Start-VolllastProzesse ([int]$vv.minuten * 60)
    $lauf.aktuell.phase = 'test'
    $lauf.aktuell.lps = @($Script:Job.lps)
    $lauf.aktuell.start = Format-Zeit $Script:Job.start
    $lauf.aktuell.ende = Format-Zeit $Script:Job.ende
    $text = 'Volllastprüfung'
    if ([int]$vv.durchgang -gt 1) { $text += (', Durchgang ' + $vv.durchgang) }
    $mit = 'mit ' + (Format-WertListe $vektor)
    if ($pruefen) {
        $mit = 'mit ihrem aktuellen Takt'
        if ($null -ne $lauf.originalwerte) { $mit += (': ' + (Format-WertListe $vektor)) }
    }
    Write-Ereignis 'info' ($text + ': ' + @($Script:Job.teile).Count + ' Kerne rechnen gleichzeitig ' + $mit + '.')
    Save-Lauf
}

# Je Kern ein y-cruncher, gebunden an seine logischen Prozessoren. $Script:Job hält die Teile zusammen.
function Start-VolllastProzesse([int]$dauer) {
    $einst = $Script:Lauf.einstellungen
    $programm = 'ycruncher'
    if ([string]$einst.programm -eq 'codetest') { $programm = 'codetest' }
    $exe = $null
    if ($programm -eq 'ycruncher') { $exe = Get-YcExe ([string]$einst.ycruncher.binary) 'stress' }
    $threads = [int]$einst.threads
    if (-not $Cpu.smt) { $threads = 1 }
    $jetzt = [DateTime]::Now
    $teile = New-Object System.Collections.ArrayList
    $alle = New-Object System.Collections.ArrayList
    $job = @{
        art = 'volllast'; kern = $null; lps = @(); programm = $programm; teile = $teile; runden = [long]0; kompilate = 0
        start = $jetzt; dauer = $dauer; ende = $jetzt.AddSeconds($dauer); naechsterLog = $jetzt; naechsteWhea = $jetzt.AddSeconds(5)
        letzteCpuMessung = $jetzt; naechsteTakte = $jetzt.AddSeconds(20)
        test = ''; bestanden = 0; zeilen = 0; letzteZeilen = (New-Object System.Collections.ArrayList)
        taktSumme = 0.0; taktAnzahl = 0; tempMax = 0.0; pptMax = 0.0
        taktLp = (New-Object double[] ([int]$Cpu.threads)); taktLpAnzahl = (New-Object int[] ([int]$Cpu.threads))
    }
    $Script:Job = $job
    for ($i = 0; $i -lt [int]$Cpu.einheitenAnzahl; $i++) {
        foreach ($k in @($Cpu.einheiten[$i].kerne)) {
            $lps = @(@($k.lps) | ForEach-Object { [int]$_ })
            if ($threads -lt 2 -or $lps.Count -lt 2) { $lps = @($lps[0]) } else { $lps = @($lps[0], $lps[1]) }
            $name = 'volllast-lp' + $lps[0]
            $teil = @{
                art = 'stress'; kern = $i; lps = $lps; programm = $programm; start = $jetzt; prozess = $null
                logPfad = (Join-Path $Pfade.Arbeit ($name + '.log')); logPos = [long]0; logRest = ''
                test = ''; bestanden = 0; zeilen = 0; letzteZeilen = (New-Object System.Collections.ArrayList)
                letzteCpuZeit = 0.0; niedrigeLastSeit = $null; letzteZeile = $jetzt; runden = [long]0; kompilate = 0
            }
            Remove-Item -LiteralPath $teil.logPfad -Force -ErrorAction SilentlyContinue
            if ($programm -eq 'codetest') {
                $prozess = Start-CodeTest $lps ('lp' + $lps[0]) $teil.logPfad $einst
            } else {
                $konfig = Join-Path $Pfade.Arbeit ($name + '.cfg')
                Write-YcKonfig $konfig $lps $einst
                $argumente = 'priority:-1 colors:0 pause:-2 skip-warnings logfile:"' + $teil.logPfad + '" config "' + $konfig + '"'
                $prozess = Start-Konsolenprogramm $exe $argumente $Pfade.Arbeit
            }
            if ($null -eq $prozess) { throw ((Get-ProgrammName $programm) + ' konnte nicht gestartet werden.') }
            $maske = [long]0
            foreach ($lp in $lps) { $maske = $maske -bor ([long]1 -shl [int]$lp) }
            Set-Bindung $prozess $maske
            $teil.prozess = $prozess
            [void]$teile.Add($teil)
            foreach ($lp in $lps) { [void]$alle.Add([int]$lp) }
        }
    }
    $job.lps = @($alle.ToArray())
}

# Prüft alle Teile: Rechenfehler im Protokoll, Prozessende, WHEA, fehlende Last. Rückgabe $null (läuft noch),
# ok $true (Zeit um), ok $false mit der Liste der Fehler je Kern, ok $null bei einem Startfehler.
function Test-Volllastzustand {
    $job = $Script:Job
    $einst = $Script:Lauf.einstellungen
    $jetzt = [DateTime]::Now
    $sekunden = ($jetzt - $job.start).TotalSeconds
    $fehler = New-Object System.Collections.ArrayList
    $lesen = ($jetzt -ge $job.naechsterLog)
    if ($lesen) { $job.naechsterLog = $jetzt.AddMilliseconds(900) }
    $gewartet = $false
    foreach ($teil in @($job.teile)) {
        $beendet = $teil.prozess.HasExited
        if (-not $lesen -and -not $beendet) { continue }
        if ($beendet -and -not $gewartet) { Start-Sleep -Milliseconds 400; $gewartet = $true }
        $zeile = Read-JobZeilen $teil
        if (-not $zeile -and $beendet -and $teil.logRest -and (Test-Fehlerzeile ([string]$teil.programm) ([string]$teil.logRest))) { $zeile = ([string]$teil.logRest).Trim() }
        if ($zeile) { [void]$fehler.Add(@{ kern = [int]$teil.kern; lp = [int]@($teil.lps)[0]; typ = 'RECHENFEHLER'; grund = [string]$zeile }); continue }
        if (-not $beendet) { continue }
        $code = $null
        try { $code = $teil.prozess.ExitCode } catch { }
        $rechenzeit = 0.0
        try { $rechenzeit = $teil.prozess.TotalProcessorTime.TotalSeconds } catch { }
        $absturz = ((Get-AbsturzName $code) -ne '')
        if ($sekunden -lt 20 -and [int]$teil.zeilen -eq 0 -and $rechenzeit -lt 2 -and -not $absturz) {
            return @{ ok = $null; typ = 'STARTFEHLER'; grund = ((Get-ProgrammName ([string]$teil.programm)) + ' hat sich für LP ' + @($teil.lps)[0] + ' sofort beendet (Exitcode ' + $code + '). Bitte Komponenten und Einstellungen prüfen.') }
        }
        [void]$fehler.Add(@{ kern = [int]$teil.kern; lp = [int]@($teil.lps)[0]; typ = 'PROZESS'; grund = (Get-EndeText ([string]$teil.programm) $code) })
    }

    # Auch zum Ende noch einmal prüfen, sonst gehen Meldungen der letzten Sekunden verloren.
    if ($einst.whea.aktiv -and ($jetzt -ge $job.naechsteWhea -or ($jetzt -ge $job.ende -and -not $job.wheaAmEnde))) {
        $job.naechsteWhea = $jetzt.AddSeconds(5)
        if ($jetzt -ge $job.ende) { $job.wheaAmEnde = $true }
        foreach ($whea in @(Get-NeueWhea $job)) {
            if (-not $whea.prozessor) {
                Write-Ereignis 'warnung' ('WHEA-Meldung (kein Prozessorkern): ' + $whea.text)
                continue
            }
            if ($null -eq $whea.kern) {
                Write-Ereignis 'warnung' ('WHEA-Meldung unter Volllast, keinem Kern zuzuordnen: ' + $whea.text)
                continue
            }
            if ($einst.whea.alsFehler) {
                [void]$fehler.Add(@{ kern = [int]$whea.kern; lp = $null; typ = 'WHEA'; grund = [string]$whea.text })
            } else {
                Write-Ereignis 'warnung' ('WHEA-Meldung an ' + (Get-EinheitName ([int]$whea.kern)) + ' unter Volllast: ' + $whea.text) $whea.kern
                $kd = $Script:Lauf.kerne[[int]$whea.kern]
                $kd.whea = [int]$kd.whea + 1
            }
        }
    }
    if ($fehler.Count -gt 0) { return @{ ok = $false; fehler = $fehler.ToArray() } }

    # Hängt ein Teil, fehlt seine Last: wie beim Einzeltest alle 2 Sekunden, unter der Hälfte 8 Sekunden lang.
    $spanne = ($jetzt - $job.letzteCpuMessung).TotalSeconds
    if ($sekunden -ge 6 -and $spanne -ge 2) {
        $fensterStart = $job.letzteCpuMessung
        $job.letzteCpuMessung = $jetzt
        $zaehlt = (($fensterStart - $job.start).TotalSeconds -ge 1)
        foreach ($teil in @($job.teile)) {
            if ($teil.programm -eq 'codetest') {
                if ($zaehlt -and $sekunden -ge 15 -and ($jetzt - $teil.letzteZeile).TotalSeconds -ge 20) {
                    $f = Get-StilleFehler $teil $jetzt
                    [void]$fehler.Add(@{ kern = [int]$teil.kern; lp = [int]@($teil.lps)[0]; typ = $f.typ; grund = $f.grund })
                }
                continue
            }
            $anteil = Get-Lastanteil $teil $spanne
            if ($zaehlt -and (Test-LastFehlt $teil $anteil $fensterStart $jetzt)) {
                $f = Get-LastFehler $teil $jetzt
                [void]$fehler.Add(@{ kern = [int]$teil.kern; lp = [int]@($teil.lps)[0]; typ = $f.typ; grund = $f.grund })
            }
        }
        if ($fehler.Count -gt 0) { return @{ ok = $false; fehler = $fehler.ToArray() } }
    }

    # Für die Anzeige: Test und Fortschritt des ersten Teils (alle rechnen dieselbe Testfolge).
    $erster = @($job.teile)[0]
    if ($erster) { $job.test = $erster.test; $job.bestanden = $erster.bestanden; $job.letzteZeilen = $erster.letzteZeilen }
    if ($job.programm -eq 'codetest') {
        $job.runden = [long]0; $job.kompilate = 0
        foreach ($teil in @($job.teile)) { $job.runden += [long]$teil.runden; $job.kompilate += [int]$teil.kompilate }
    }
    if ($jetzt -ge $job.ende) {
        # Bestanden nur, wenn jeder Teil bis zuletzt gerechnet hat; fehlt einem gerade die Last, wie beim Einzeltest abwarten.
        $offen = @($job.teile | Where-Object { $null -ne $_.niedrigeLastSeit }).Count
        if ($offen -gt 0 -and ($jetzt - $job.ende).TotalSeconds -lt 12) { return $null }
        foreach ($teil in @($job.teile)) {
            if ($null -eq $teil.niedrigeLastSeit) { continue }
            $f = Get-LastFehler $teil $jetzt
            [void]$fehler.Add(@{ kern = [int]$teil.kern; lp = [int]@($teil.lps)[0]; typ = $f.typ; grund = $f.grund })
        }
        if ($fehler.Count -gt 0) { return @{ ok = $false; fehler = $fehler.ToArray() } }
        return @{ ok = $true; fehler = @() }
    }
    return $null
}

# Mittlerer Takt je Einheit während der Volllastprüfung in MHz (0 ohne Messung).
function Get-VolllastTakte($job) {
    $anzahl = [int]$Cpu.einheitenAnzahl
    $takte = [int[]]::new($anzahl)
    if ($null -eq $job -or $null -eq $job.taktLp) { return ,$takte }
    for ($i = 0; $i -lt $anzahl; $i++) {
        $summe = 0.0
        $zahl = 0
        foreach ($teil in @($job.teile)) {
            if ([int]$teil.kern -ne $i) { continue }
            $lp = [int]@($teil.lps)[0]
            if ([int]$job.taktLpAnzahl[$lp] -gt 0) { $summe += [double]$job.taktLp[$lp] / [int]$job.taktLpAnzahl[$lp]; $zahl++ }
        }
        if ($zahl -gt 0) { $takte[$i] = [int][Math]::Round($summe / $zahl) }
    }
    return ,$takte
}

function Step-Volllast {
    $lauf = $Script:Lauf
    $vv = $lauf.volllast
    if ($null -eq $vv) {
        $vv = @{ durchgang = 0; minuten = [Math]::Max(1, (Get-VolllastMinuten $lauf.einstellungen)); takte = $null; ende = $false; bestanden = $false }
        $lauf.volllast = $vv
    }
    if ($vv.ende) { Complete-Lauf; return }
    $job = $Script:Job
    if ($null -eq $job) {
        try {
            Start-Volllast
        } catch {
            $meldung = $_.Exception.Message
            if ($Script:Job) { Stop-JobProzess $Script:Job; $Script:Job = $null }
            $lauf.aktuell = $null
            Suspend-Lauf ('Volllastprüfung konnte nicht gestartet werden: ' + $meldung) 'fehler'
        }
        return
    }
    if ($job.tempUeber) {
        $temperatur = [int][Math]::Round([double]$job.tempUeber)
        Suspend-Lauf ('Temperaturgrenze erreicht: ' + $temperatur + ' °C bei der Volllastprüfung. Sie beginnt nach dem Fortsetzen von vorn.') 'warnung'
        return
    }
    $ergebnis = $null
    try { $ergebnis = Test-Volllastzustand } catch { $ergebnis = @{ ok = $null; typ = 'INTERN'; grund = ('Interner Fehler: ' + $_.Exception.Message) } }
    if ($null -eq $ergebnis) {
        # Zwischenstand der Takte für die Auswertung nach einem Absturz; gespeichert wird der Lauf alle 15 Sekunden.
        if ([DateTime]::Now -ge $job.naechsteTakte) { $job.naechsteTakte = [DateTime]::Now.AddSeconds(10); $vv.takte = Get-VolllastTakte $job }
        return
    }
    $takte = Get-VolllastTakte $job
    $dauer = [int]([DateTime]::Now - $job.start).TotalSeconds
    Stop-JobProzess $job
    $Script:Job = $null
    $lauf.aktuell = $null
    if ($null -eq $ergebnis.ok) {
        Suspend-Lauf $ergebnis.grund 'fehler'
        return
    }
    Complete-Volllasttest $ergebnis $takte $dauer ([double]$job.tempMax) ([double]$job.pptMax)
    Save-Lauf
}

function Format-Mult([double]$wert) {
    return ('x' + $wert.ToString('0.0', $Script:Deutsch))
}

# Auswertung eines Durchgangs. Bestanden: Ende der Prüfung. Fehler: betroffene Einheiten eine Stufe senken und von vorn,
# außer eine Einheit lief unter Volllast gar nicht mit ihrem Wert (dann hilft Senken nicht), gehört nicht zum Lauf oder
# steht schon an der Grenze. Das Laufende selbst übernimmt der nächste Schritt (auch nach einem Neustart).
function Complete-Volllasttest($ergebnis, $takte, [int]$dauer, [double]$tmax, [double]$pmax) {
    $lauf = $Script:Lauf
    $vv = $lauf.volllast
    $auto = $lauf.einstellungen.automatik
    $anzahl = [int]$Cpu.einheitenAnzahl
    $werte = Get-CoVektor -1
    $takte = @($takte)
    $vv.takte = $takte
    $pruefen = ([string]$lauf.modus -eq 'pruefen')
    # Beim Prüfen ohne lesbaren Takt sind die Werte unbekannt.
    $wertBekannt = (-not $pruefen -or $null -ne $lauf.originalwerte)
    $werk = $null
    if ($Script:Intel.werk -and $wertBekannt) { $werk = @($Script:Intel.werk.takt) }
    # Gedeckelt: gemessen mehr als eine halbe Stufe unter dem Wert (Turbo-Grenze für viele aktive Kerne, Strom, Temperatur).
    $gedeckelt = @{}
    for ($i = 0; $i -lt $anzahl; $i++) {
        if ($null -eq $werk -or $i -ge $takte.Count -or [int]$takte[$i] -le 0) { continue }
        $gemessen = [int]$takte[$i] / 100.0
        if ($gemessen -lt ([int]$werk[$i] - [int]$werte[$i]) - 0.6) { $gedeckelt[$i] = $gemessen }
    }
    $zeit = Get-Zeitstempel

    if ($ergebnis.ok) {
        for ($i = 0; $i -lt $anzahl; $i++) {
            $kd = $lauf.kerne[$i]
            if (-not $kd.aktiv) { continue }
            $kd.tests = [int]$kd.tests + 1
            $kd.bestanden = [int]$kd.bestanden + 1
            Add-Verlauf $kd @{ zeit = $zeit; wert = [int]$werte[$i]; ok = $true; typ = 'OK'; grund = ''; takt = [int]$takte[$i]; dauer = $dauer; phase = 'volllast'; tmax = [Math]::Round($tmax, 1); pmax = [Math]::Round($pmax, 1); lp = $null }
        }
        $teile = New-Object System.Collections.ArrayList
        foreach ($art in @('P', 'E')) {
            $liste = @(for ($i = 0; $i -lt $anzahl; $i++) { if ([string]$Cpu.einheiten[$i].art -eq $art -and [int]$takte[$i] -gt 0) { [int]$takte[$i] } })
            if ($liste.Count -gt 0) { [void]$teile.Add($art + '-Kerne Ø ' + (Format-Takt ([int][Math]::Round(($liste | Measure-Object -Average).Average)))) }
        }
        if ($tmax -gt 0) { [void]$teile.Add('max ' + [int][Math]::Round($tmax) + ' °C') }
        if ($pmax -gt 0) { [void]$teile.Add('bis ' + [int][Math]::Round($pmax) + ' W') }
        $text = 'Volllastprüfung bestanden: ' + [Math]::Round($dauer / 60.0, 1).ToString($Script:Deutsch) + ' min alle Kerne gleichzeitig ohne Fehler'
        if ($teile.Count -gt 0) { $text += (', ' + ($teile -join ', ')) }
        Write-Ereignis 'ok' ($text + '.')
        if ($gedeckelt.Count -gt 0) {
            $liste = @(foreach ($i in @($gedeckelt.Keys | Sort-Object)) { [string]$Cpu.einheiten[$i].kurz + ' ' + (Format-Mult $gedeckelt[$i]) + ' statt ' + (Format-Wert $werte[$i] $i) })
            Write-Ereignis 'warnung' ('Unter Volllast unter ihrem Wert geblieben: ' + ($liste -join ', ') + '. Mit diesen Werten wurden die Kerne bei Volllast also nicht geprüft (Turbo-Grenze für mehrere aktive Kerne im BIOS, Strom- oder Temperaturgrenze).')
        }
        $vv.bestanden = $true
        $vv.ende = $true
        return
    }

    $betroffen = New-Object System.Collections.ArrayList
    foreach ($f in @($ergebnis.fehler)) {
        $i = [int]$f.kern
        if ($i -lt 0 -or $i -ge $anzahl) { continue }
        if (-not $betroffen.Contains($i)) { [void]$betroffen.Add($i) }
        $kd = $lauf.kerne[$i]
        $lp = $null
        if ($null -ne $f.lp) { $lp = [int]$f.lp }
        $takt = 0
        if ($i -lt $takte.Count) { $takt = [int]$takte[$i] }
        $kd.tests = [int]$kd.tests + 1
        $kd.fehler = [int]$kd.fehler + 1
        Add-Verlauf $kd @{ zeit = $zeit; wert = [int]$werte[$i]; ok = $false; typ = [string]$f.typ; grund = [string]$f.grund; takt = $takt; dauer = $dauer; phase = 'volllast'; tmax = [Math]::Round($tmax, 1); pmax = [Math]::Round($pmax, 1); lp = $lp }
        if ($null -ne $lp) { Set-IntelTeilZustand $i $lp $false ([int]$werte[$i]) }
        $name = Get-EinheitName $i
        if ($null -ne $lp -and [string]$Cpu.einheiten[$i].art -eq 'E') { $name += (', LP ' + $lp) }
        $taktText = ''
        if ($takt -gt 0) { $taktText = ' (unter Volllast Ø ' + (Format-Takt $takt) + ')' }
        $beiText = ''
        if ($wertBekannt) { $beiText = ' bei ' + (Format-Wert $werte[$i] $i) }
        Write-Ereignis 'fehler' ($name + ' fehlgeschlagen unter Volllast' + $beiText + $taktText + ': ' + $f.grund) $i
    }
    if ($betroffen.Count -eq 0) {
        Write-Ereignis 'warnung' 'Volllastprüfung: Fehler ohne Zuordnung zu einem Kern. Sie endet ohne Änderung.'
        $vv.ende = $true
        return
    }
    if ($pruefen) {
        $nichts = ' Beim Prüfen ändert CoreStep keine Werte.'
        if ($lauf.nurVolllast) { $nichts = ' CoreStep ändert dabei keine Werte.' }
        Write-Ereignis 'warnung' ('Volllastprüfung nicht bestanden: ' + ((@($betroffen) | ForEach-Object { [string]$Cpu.einheiten[$_].kurz }) -join ', ') + '.' + $nichts)
        $vv.ende = $true
        return
    }

    $gruende = New-Object System.Collections.ArrayList
    foreach ($i in $betroffen) {
        $kd = $lauf.kerne[$i]
        $kurz = [string]$Cpu.einheiten[$i].kurz
        if (-not $kd.aktiv) { [void]$gruende.Add($kurz + ' gehört nicht zum Lauf'); continue }
        if ($gedeckelt.ContainsKey($i)) { [void]$gruende.Add($kurz + ' lief unter Volllast nur mit ' + (Format-Mult $gedeckelt[$i]) + ' statt ' + (Format-Wert $werte[$i] $i) + ', ein niedrigerer Wert ändert daran nichts'); continue }
        if ([int]$werte[$i] -ge [int]$auto.obereGrenze) {
            $kd.instabil = $true
            [void]$gruende.Add($kurz + ' steht schon an der Grenze ' + (Format-Wert $werte[$i] $i))
        }
    }
    if ($gruende.Count -gt 0) {
        Write-Ereignis 'warnung' ('Volllastprüfung beendet ohne Änderung: ' + ($gruende -join '; ') + '. Die Werte aus der Einzelprüfung bleiben.')
        $vv.ende = $true
        return
    }
    foreach ($i in $betroffen) {
        $kd = $lauf.kerne[$i]
        $neu = [Math]::Min([int]$auto.obereGrenze, [int]$werte[$i] + [int]$auto.feinSchritt)
        $kd.ergebnis = $neu
        $kd.wert = $neu
        Write-Ereignis 'schritt' ((Get-EinheitName $i) + ': Wert ' + (Format-Richtung) + ' auf ' + (Format-Wert $neu $i) + ' (Volllast).') $i
    }
    if ([int]$vv.durchgang -ge 25) {
        Write-Ereignis 'warnung' 'Höchstzahl von 25 Durchgängen erreicht, die Volllastprüfung endet. Die zuletzt gesenkten Werte sind unter Volllast nicht mehr geprüft.'
        $vv.ende = $true
        return
    }
    Write-Ereignis 'info' 'Die Volllastprüfung beginnt von vorn.'
}

# Absturz während der Volllastprüfung: zählt für die Einheiten, die WHEA 18 nennt. Ohne Zuordnung endet die Prüfung.
function Register-VolllastAbsturz($info) {
    $lauf = $Script:Lauf
    $vv = $lauf.volllast
    if ($null -eq $vv) { return }
    $grund = 'Systemabsturz unter Volllast'
    if ($info.text) { $grund += (' (' + $info.text + ')') }
    $kerne = @(@($info.kerne) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ } | Sort-Object -Unique)
    if ($kerne.Count -eq 0) {
        if ([string]$lauf.modus -eq 'pruefen') { Write-Ereignis 'fehler' ($grund + '. Welcher Kern ihn ausgelöst hat, ist nicht zu erkennen. Die Volllastprüfung ist nicht bestanden.') }
        else { Write-Ereignis 'warnung' ($grund + '. Welcher Kern ihn ausgelöst hat, ist nicht zu erkennen. Die Volllastprüfung endet ohne Änderung; die Werte aus der Einzelprüfung bleiben.') }
        $vv.ende = $true
        return
    }
    $fehler = @($kerne | ForEach-Object { @{ kern = $_; lp = $null; typ = 'ABSTURZ'; grund = $grund } })
    $takte = @($vv.takte)
    if ($null -eq $vv.takte -or $takte.Count -ne [int]$Cpu.einheitenAnzahl) { $takte = @([int[]]::new([int]$Cpu.einheitenAnzahl)) }
    Complete-Volllasttest @{ ok = $false; fehler = $fehler } $takte 0 0 0
}

function Complete-Lauf {
    $lauf = $Script:Lauf
    $lauf.status = 'fertig'
    $lauf.beendet = Get-Zeitstempel
    $lauf.aktuell = $null
    $Script:FortsetzenUm = $null
    Unregister-FortsetzenAufgabe
    if ($lauf.modus -ne 'pruefen') {
        $anzahl = [int]$Cpu.einheitenAnzahl
        $endwerte = New-Object int[] $anzahl
        for ($i = 0; $i -lt $anzahl; $i++) {
            $kd = $lauf.kerne[$i]
            if ($lauf.modus -eq 'ausloten') { $endwerte[$i] = [int]$kd.ergebnis } else { $endwerte[$i] = [int]$kd.wert }
        }
        $lauf.endwerte = @($endwerte)
        if ($lauf.einstellungen.automatik.endwerteAnwenden) {
            try {
                Set-Werte $endwerte
                Write-Ereignis 'ok' ('Endwerte angewendet (gültig bis zum Neustart): ' + (Format-WertListe $endwerte))
            } catch {
                Write-Ereignis 'fehler' $_.Exception.Message
                Write-LogFundort $_
            }
        } else {
            Restore-Originalwerte
        }
        Clear-Notfall
        $instabil = @($lauf.kerne | Where-Object { $_.instabil } | ForEach-Object { $_.index })
        if ($instabil.Count -gt 0) {
            if ($Cpu.intel) { Write-Ereignis 'warnung' ('Ohne stabilen Wert innerhalb der Grenzen: ' + ((@($instabil) | ForEach-Object { Get-EinheitName $_ }) -join ', ') + '.') }
            else { Write-Ereignis 'warnung' ('Ohne stabilen Wert innerhalb der Grenzen: Kern ' + ($instabil -join ', ') + '.') }
        }
        $reiter = 'Curve Optimizer'
        if ($Cpu.intel) { $reiter = 'Takt je Kern' }
        Write-Ereignis 'ok' ('Lauf abgeschlossen. Die Werte fürs BIOS stehen im Reiter „' + $reiter + '“.')
    } elseif ($lauf.nurVolllast) {
        $fehler = 0
        foreach ($kd in $lauf.kerne) { $fehler += [int]$kd.fehler }
        $vv = $lauf.volllast
        if ($fehler -gt 0) {
            $wo = (@($lauf.kerne | Where-Object { [int]$_.fehler -gt 0 } | ForEach-Object { Get-EinheitName $_.index })) -join ', '
            Write-Ereignis 'warnung' ('Volllastprüfung abgeschlossen mit ' + $fehler + ' Fehler(n) an ' + $wo + '.')
        } elseif ($vv -and $vv.bestanden) {
            Write-Ereignis 'ok' 'Volllastprüfung abgeschlossen, alle Kerne fehlerfrei.'
        } elseif ($vv -and [int]$vv.durchgang -gt 0) {
            Write-Ereignis 'warnung' 'Volllastprüfung abgeschlossen: nicht bestanden.'
        } else {
            Write-Ereignis 'warnung' 'Lauf beendet, die Volllastprüfung hat nicht stattgefunden.'
        }
    } else {
        $fehler = 0
        foreach ($kd in $lauf.kerne) { $fehler += [int]$kd.fehler }
        $vv = $lauf.volllast
        if ($fehler -gt 0) {
            $betroffen = @($lauf.kerne | Where-Object { [int]$_.fehler -gt 0 } | ForEach-Object { $_.index })
            $wo = 'Kern ' + ($betroffen -join ', ')
            if ($Cpu.intel) { $wo = (@($betroffen) | ForEach-Object { Get-EinheitName $_ }) -join ', ' }
            Write-Ereignis 'warnung' ('Prüflauf abgeschlossen mit ' + $fehler + ' Fehler(n) an ' + $wo + '.')
        } elseif ($vv -and -not $vv.bestanden) {
            Write-Ereignis 'warnung' 'Prüflauf abgeschlossen: Die Einzeltests waren fehlerfrei, die Volllastprüfung ist nicht bestanden.'
        } elseif ($vv -and $vv.bestanden) {
            Write-Ereignis 'ok' 'Prüflauf abgeschlossen, alle Kerne fehlerfrei, auch unter Volllast.'
        } else {
            Write-Ereignis 'ok' 'Prüflauf abgeschlossen, alle Kerne fehlerfrei.'
        }
    }
    Save-Lauf
}

function Suspend-Lauf([string]$grund, [string]$typ = 'info') {
    $lauf = $Script:Lauf
    if ($null -eq $lauf -or $lauf.status -ne 'laeuft') { return }
    if ($Script:Job) {
        if ($lauf.aktuell -and $null -ne $lauf.aktuell.kern -and $null -eq $lauf.wiederholenKern) { $lauf.wiederholenKern = [int]$lauf.aktuell.kern }
        Stop-JobProzess $Script:Job
        $Script:Job = $null
    }
    $lauf.aktuell = $null
    $lauf.status = 'pausiert'
    $lauf.meldung = $grund
    $Script:FortsetzenUm = $null
    Unregister-FortsetzenAufgabe
    if ($lauf.modus -ne 'pruefen') { Restore-Originalwerte }
    Write-Ereignis $typ ('Lauf pausiert: ' + $grund)
    Save-Lauf
}

function Resume-Lauf {
    $lauf = $Script:Lauf
    if ($null -eq $lauf) { throw 'Es gibt keinen Lauf zum Fortsetzen.' }
    if ($lauf.status -eq 'laeuft' -and $Script:FortsetzenUm) {
        $Script:FortsetzenUm = [DateTime]::Now
        return
    }
    if ($lauf.status -ne 'pausiert') { throw 'Der Lauf ist nicht pausiert.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Bitte zuerst den Benchmark beenden.' }
    if ($Script:KompProzess) { throw 'Die Komponenten werden gerade installiert.' }
    if ($Script:RamJob) { throw 'Bitte zuerst den RAM-Test beenden.' }
    if (Test-FabricAktiv) { throw 'Bitte zuerst die Messung für NGU und D2D beenden.' }
    $lauf.status = 'laeuft'
    $lauf.meldung = ''
    if ($lauf.einstellungen.fortsetzen.aktiv) { Register-FortsetzenAufgabe }
    Write-Ereignis 'info' 'Lauf fortgesetzt.'
    Save-Lauf
}

# Ein abgebrochenes Ausloten lässt sich fortsetzen, solange es zu diesem Prozessor passt.
function Test-AbbruchFortsetzbar {
    $lauf = $Script:Lauf
    if ($null -eq $lauf -or [string]$lauf.status -ne 'abgebrochen' -or [string]$lauf.modus -ne 'ausloten') { return $false }
    return (@($lauf.kerne).Count -eq [int]$Cpu.einheitenAnzahl)
}

# Abgebrochenes Ausloten dort fortsetzen, wo es aufgehört hat: Ergebnisse, Reihenfolge, Phase und Einstellungen
# bleiben, ein beim Abbruch unterbrochener Test wird wiederholt. Die Oberfläche fragt vorher nach.
function Resume-Abbruch {
    if (-not (Test-AbbruchFortsetzbar)) { throw 'Es gibt kein abgebrochenes Ausloten, das sich fortsetzen lässt.' }
    $lauf = $Script:Lauf
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Es läuft gerade ein Benchmark.' }
    if ($Script:KompProzess) { throw 'Die Komponenten werden gerade installiert.' }
    if ($Script:RamJob) { throw 'Es läuft gerade der RAM-Test.' }
    if (Test-FabricAktiv) { throw 'Es läuft gerade die Messung für NGU und D2D.' }
    Update-Voraussetzungen -Erzwingen
    $programm = [string]$lauf.einstellungen.programm
    if ($programm -eq 'ycruncher' -and -not $Script:Vor.yc) { throw 'y-cruncher fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
    if ($programm -eq 'prime95' -and -not $Script:Vor.p95) { throw 'Prime95 fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
    if ($programm -eq 'codetest' -and -not $Script:Vor.codetest) { throw 'ZenStep-Code-Test.exe fehlt im Ordner „werkzeuge“ des Programmordners.' }
    if ($Cpu.intel) { Initialize-IntelZugriff }
    elseif (-not $Script:Vor.smu) { throw 'ZenStates-Core fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
    $lauf.status = 'laeuft'
    $lauf.beendet = $null
    $lauf.meldung = ''
    $Script:FortsetzenUm = $null
    if ($lauf.einstellungen.fortsetzen.aktiv) { Register-FortsetzenAufgabe }
    $tests = 0
    foreach ($kd in @($lauf.kerne)) { $tests += [int]$kd.tests }
    $stand = 'jetzt in der Endprüfung'
    if ([string]$lauf.phase -eq 'volllast') { $stand = 'jetzt in der Volllastprüfung' }
    if ([string]$lauf.phase -eq 'suche') {
        $aktiv = @($lauf.kerne | Where-Object { $_.aktiv }).Count
        $offen = @($lauf.kerne | Where-Object { $_.aktiv -and -not $_.fertig }).Count
        $stand = 'noch ' + $offen + ' von ' + $aktiv + ' offen'
    }
    if ($lauf.bloecke -and [string]$lauf.phase -ne 'volllast') { $stand += ' (' + [string]@($lauf.bloecke)[[int]$lauf.block].name + ')' }
    Write-Ereignis 'info' ('Abgebrochenes Ausloten wird fortgesetzt: bisher ' + $tests + ' Tests, ' + $stand + '.')
    Save-Lauf
}

function Stop-Lauf([string]$grund) {
    $lauf = $Script:Lauf
    if ($null -eq $lauf) { throw 'Es gibt keinen aktiven Lauf.' }
    if (@('laeuft', 'pausiert') -notcontains [string]$lauf.status) { return }
    if ($Script:Job) {
        # Wird ein abgebrochenes Ausloten später fortgesetzt, wiederholt es den unterbrochenen Test.
        if ($lauf.aktuell -and $null -ne $lauf.aktuell.kern -and $null -eq $lauf.wiederholenKern) { $lauf.wiederholenKern = [int]$lauf.aktuell.kern }
        Stop-JobProzess $Script:Job
        $Script:Job = $null
    }
    $lauf.aktuell = $null
    $lauf.status = 'abgebrochen'
    $lauf.beendet = Get-Zeitstempel
    $lauf.meldung = $grund
    $Script:FortsetzenUm = $null
    Unregister-FortsetzenAufgabe
    if ($lauf.modus -ne 'pruefen' -and $lauf.einstellungen.abbruchWiederherstellen) { Restore-Originalwerte }
    Clear-Notfall
    Write-Ereignis 'warnung' ('Lauf abgebrochen: ' + $grund)
    Save-Lauf
}

function Clear-Lauf {
    $lauf = $Script:Lauf
    if ($null -eq $lauf) { return }
    if (@('laeuft', 'pausiert') -contains [string]$lauf.status) { throw 'Ein aktiver Lauf kann nicht verworfen werden. Bitte zuerst abbrechen.' }
    Remove-Lauf
}

# ============================================================== Wiederaufnahme nach Absturz (Aufgabenplanung)

$Script:AufgabeName = 'ZenStep Fortsetzen'
$Script:AufgabePfad = '\ZenStep\'

function Register-FortsetzenAufgabe {
    try {
        $benutzer = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $aktion = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Fortsetzen') -WorkingDirectory $Basis
        $ausloeser = New-ScheduledTaskTrigger -AtLogOn -User $benutzer
        $prinzipal = New-ScheduledTaskPrincipal -UserId $benutzer -RunLevel Highest -LogonType Interactive
        $einstellungen = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $Script:AufgabeName -TaskPath $Script:AufgabePfad -Action $aktion -Trigger $ausloeser -Principal $prinzipal -Settings $einstellungen -Force | Out-Null
    } catch {
        Write-Ereignis 'warnung' ('Die Aufgabe zum Fortsetzen nach einem Absturz konnte nicht angelegt werden: ' + $_.Exception.Message)
    }
}

function Unregister-FortsetzenAufgabe {
    try { Unregister-ScheduledTask -TaskName $Script:AufgabeName -TaskPath $Script:AufgabePfad -Confirm:$false -ErrorAction Stop } catch { }
}

# ============================================================== Benchmark

function Get-YcBenchZeit([string]$text) {
    foreach ($muster in @('Total Computation Time:\s*([\d\.,]+)\s*seconds', 'Wall Time:\s*([\d\.,]+)\s*seconds', 'Computation Time:\s*([\d\.,]+)\s*seconds')) {
        if ($text -match $muster) {
            $zahl = 0.0
            if ([double]::TryParse($Matches[1].Replace(',', '.'), [Globalization.NumberStyles]::Float, $Script:Invariant, [ref]$zahl)) { return $zahl }
        }
    }
    return $null
}

function Start-Benchmark($anfrage) {
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') { throw 'Während eines Laufs ist kein Benchmark möglich.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Es läuft bereits ein Benchmark.' }
    if ($Script:KompProzess) { throw 'Die Komponenten werden gerade installiert.' }
    if ($Script:RamJob) { throw 'Während des RAM-Tests ist kein Benchmark möglich.' }
    if (Test-FabricAktiv) { throw 'Während der Messung für NGU und D2D ist kein Benchmark möglich.' }
    Update-Voraussetzungen -Erzwingen
    if (-not $Script:Vor.yc) { throw 'y-cruncher fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
    $typ = [string]$anfrage.typ
    if (@('einzel', 'mehr') -notcontains $typ) { $typ = 'einzel' }
    $groesse = [string]$anfrage.groesse
    if ($Script:BenchGroessen -notcontains $groesse) {
        if ($typ -eq 'einzel') { $groesse = [string]$Script:Einst.benchmark.einzelGroesse } else { $groesse = [string]$Script:Einst.benchmark.mehrGroesse }
    }
    $exe = Get-YcExe ([string]$Script:Einst.benchmark.binary) 'bench'
    $warteschlange = New-Object System.Collections.ArrayList
    if ($typ -eq 'einzel') {
        if ($Cpu.intel -and @($Cpu.einheiten).Count -gt 0) {
            # Intel: jeder Kern einzeln, erst die P-Kerne, dann die E-Gruppen; gemerkt wird der logische Prozessor.
            foreach ($e in @($Cpu.einheiten)) { foreach ($k in @($e.kerne)) { [void]$warteschlange.Add([int]$k.lps[0]) } }
        } else {
            $kerne = @(@($anfrage.kerne) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 0 -and $_ -lt $Cpu.kerne } | Sort-Object -Unique)
            if ($kerne.Count -eq 0) { $kerne = @(0..([int]$Cpu.kerne - 1)) }
            foreach ($kern in $kerne) { [void]$warteschlange.Add([int]$kern) }
        }
    }
    $co = $null
    $takt = $null
    if ($Cpu.intel) {
        if ($Script:Vor.pawnio -and $Script:Vor.intelModul) { try { Initialize-IntelZugriff; $takt = Get-IntelTakte } catch { } }
    } elseif ($Script:Vor.smu) { try { $co = Get-CoWerte; $Script:CoCache = @{ werte = $co; zeit = Get-Zeitstempel; fehler = $null } } catch { } }
    $gesamt = 1
    if ($typ -eq 'einzel') { $gesamt = $warteschlange.Count }
    $Script:Bench = @{
        id = [DateTime]::Now.ToString('yyyyMMdd-HHmmss'); zeit = Get-Zeitstempel
        typ = $typ; groesse = $groesse; binary = [System.IO.Path]::GetFileNameWithoutExtension($exe); exe = $exe
        status = 'laeuft'; meldung = ''; warteschlange = $warteschlange; gesamt = $gesamt
        ergebnisse = (New-Object System.Collections.ArrayList); aktuellerKern = $null; co = $co; takt = $takt
    }
    $Script:BenchVersion++
    $artText = 'Einzelkern je Kern'
    if ($typ -eq 'mehr') { $artText = 'alle Kerne' }
    Write-Ereignis 'info' ('Benchmark gestartet: ' + $artText + ', Pi ' + $groesse + ', ' + $Script:Bench.binary + '.')
}

function Start-BenchJob($kern) {
    $bench = $Script:Bench
    $ordner = Join-Path $Pfade.Arbeit 'benchmark'
    if (-not (Test-Path -LiteralPath $ordner)) { New-Item -ItemType Directory -Path $ordner -Force | Out-Null }
    Get-ChildItem -LiteralPath $ordner -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    $log = Join-Path $ordner 'benchmark.log'
    $argumente = 'priority:0 colors:0 pause:-2 skip-warnings logfile:"' + $log + '" bench ' + $bench.groesse + ' -od:0'
    $maske = [long]0
    $lp = $null
    if ($null -ne $kern) {
        $argumente += ' -TD:1 -PF:none'
        # Intel: Die Warteschlange enthält schon den logischen Prozessor.
        if ($Cpu.intel) { $lp = [int]$kern } else { $lp = [int]((Get-KernLps ([int]$kern) 1)[0]) }
        $maske = [long]1 -shl $lp
    }
    $prozess = Start-Konsolenprogramm $bench.exe $argumente $ordner
    if ($null -eq $prozess) { throw 'y-cruncher konnte nicht gestartet werden.' }
    Set-Bindung $prozess $maske
    $Script:BenchJob = @{ prozess = $prozess; kern = $kern; lp = $lp; start = [DateTime]::Now; logPfad = $log; taktSumme = 0.0; taktAnzahl = 0 }
    $bench.aktuellerKern = $kern
    $Script:BenchVersion++
}

function Step-Benchmark {
    $bench = $Script:Bench
    if ($null -eq $bench -or $bench.status -ne 'laeuft') { return }
    $job = $Script:BenchJob
    if ($null -eq $job) {
        if ($bench.typ -eq 'mehr') {
            if ($bench.ergebnisse.Count -gt 0) { Complete-Benchmark; return }
            Start-BenchJob $null
            return
        }
        if ($bench.warteschlange.Count -eq 0) { Complete-Benchmark; return }
        $kern = [int]$bench.warteschlange[0]
        $bench.warteschlange.RemoveAt(0)
        Start-BenchJob $kern
        return
    }
    $sekunden = ([DateTime]::Now - $job.start).TotalSeconds
    if (-not $job.prozess.HasExited) {
        if ($sekunden -gt 1800) {
            Stop-JobProzess $job
            $Script:BenchJob = $null
            [void]$bench.ergebnisse.Add(@{ kern = $job.kern; sekunden = $null; taktMhz = 0; fehler = 'Zeitüberschreitung nach 30 Minuten.' })
            $Script:BenchVersion++
        }
        return
    }
    Start-Sleep -Milliseconds 300
    $code = $null
    try { $code = $job.prozess.ExitCode } catch { }
    $text = ''
    try { $text = Read-TextGeteilt $job.logPfad } catch { }
    $zeit = Get-YcBenchZeit $text
    $takt = 0
    if ($job.taktAnzahl -gt 0) { $takt = [int][Math]::Round($job.taktSumme / $job.taktAnzahl) }
    $fehler = $null
    $fehlerzeile = @(($text -split '[\r\n]+') | Where-Object { $_ -match $Script:YcFehlerMuster } | Select-Object -First 1)
    if ($fehlerzeile.Count -gt 0) { $fehler = $fehlerzeile[0].Trim() }
    elseif ($null -eq $zeit) { $fehler = 'Kein Ergebnis im y-cruncher-Protokoll (Exitcode ' + $code + ').' }
    try { $job.prozess.Dispose() } catch { }
    $Script:BenchJob = $null
    [void]$bench.ergebnisse.Add(@{ kern = $job.kern; sekunden = $zeit; taktMhz = $takt; fehler = $fehler })
    $Script:BenchVersion++
    $wer = 'Alle Kerne'
    if ($null -ne $job.kern) {
        $wer = 'Kern ' + $job.kern
        if ($Cpu.intel) { $wer = Get-LpName ([int]$job.kern) }
    }
    if ($fehler) {
        Write-Ereignis 'fehler' ('Benchmark ' + $wer + ': ' + $fehler) $job.kern
    } else {
        $taktText = ''
        if ($takt -gt 0) { $taktText = ', Ø ' + (Format-Takt $takt) }
        Write-Ereignis 'ok' ('Benchmark ' + $wer + ': ' + $zeit.ToString('0.000', $Script:Deutsch) + ' s' + $taktText + '.') $job.kern
    }
}

function Complete-Benchmark {
    $bench = $Script:Bench
    $bench.status = 'fertig'
    $bench.aktuellerKern = $null
    $eintrag = @{
        id = $bench.id; zeit = $bench.zeit; typ = $bench.typ; groesse = $bench.groesse; binary = $bench.binary
        co = $bench.co; cpu = $Cpu.name; ergebnisse = @($bench.ergebnisse.ToArray())
    }
    if ($Cpu.intel) { $eintrag.takt = $bench.takt }
    $daten = Read-Json $Pfade.Benchmarks
    $liste = New-Object System.Collections.ArrayList
    if ($daten -and $daten.laeufe) { foreach ($alt in @($daten.laeufe)) { if ($null -ne $alt) { [void]$liste.Add($alt) } } }
    [void]$liste.Add($eintrag)
    while ($liste.Count -gt 200) { $liste.RemoveAt(0) }
    Write-Json $Pfade.Benchmarks @{ laeufe = $liste.ToArray() }
    $Script:BenchVersion++
    Write-Ereignis 'ok' 'Benchmark abgeschlossen und gespeichert.'
}

function Stop-Benchmark {
    $bench = $Script:Bench
    if ($null -eq $bench -or $bench.status -ne 'laeuft') { return }
    if ($Script:BenchJob) { Stop-JobProzess $Script:BenchJob; $Script:BenchJob = $null }
    $bench.status = 'abgebrochen'
    $bench.aktuellerKern = $null
    $Script:BenchVersion++
    Write-Ereignis 'warnung' 'Benchmark abgebrochen.'
}

function Get-BenchmarkVerlauf {
    $daten = Read-Json $Pfade.Benchmarks
    $laeufe = @()
    if ($daten -and $daten.laeufe) { $laeufe = @($daten.laeufe | Where-Object { $null -ne $_ }) }
    return @{ laeufe = $laeufe }
}

function Remove-Benchmark([string]$id) {
    $daten = Read-Json $Pfade.Benchmarks
    if ($null -eq $daten -or $null -eq $daten.laeufe) { return }
    $rest = @($daten.laeufe | Where-Object { $null -ne $_ -and [string]$_.id -ne $id })
    Write-Json $Pfade.Benchmarks @{ laeufe = $rest }
    $Script:BenchVersion++
}

# ============================================================== RAM-Test

# Kurznamen der sieben Schritte für Protokoll und Verlauf; die Oberfläche hat die ausführlichen Namen.
$Script:RamSchritte = @('Zufallsmuster', 'Spiegelkopie', 'Blockgrößen', 'Bitmuster', 'Zufallszugriffe', 'Adresstest', 'Refresh unter Last')

function Format-Hms([double]$sekunden) {
    $s = [int][Math]::Max(0, [Math]::Round($sekunden))
    return ('{0}:{1:00}:{2:00}' -f [int][Math]::Floor($s / 3600), [int][Math]::Floor(($s % 3600) / 60), ($s % 60))
}

function Get-RamSchrittText($fehler) {
    $nummer = [int]$fehler.schritt
    if ($fehler.zwischen -eq $true) {
        $vorher = $nummer - 1
        if ($vorher -lt 1) { $vorher = 7 }
        return ('der Spiegelkopie zwischen Schritt ' + $vorher + ' und ' + $nummer)
    }
    if ($nummer -ge 1 -and $nummer -le 7) { return ('Schritt ' + $nummer + ' (' + $Script:RamSchritte[$nummer - 1] + ')') }
    return 'unbekanntem Schritt'
}

# Nur fürs Protokoll: Dauer und mittlerer Durchsatz je Schritt und Abschnitt. Die Zeile entsteht am Ende des Abschnitts.
# Damit lässt sich ein Sensorprotokoll daneben legen, etwa die Leistung je Riegel aus HWiNFO.
function Write-RamAbschnitt($stand) {
    $ram = $Script:Ram
    if ($ram.intern -or $null -eq $stand.bewegtGB) { return }
    $schluessel = ''
    if ([string]$stand.zustand -eq 'laeuft' -and [int]$stand.schritt -ge 1) {
        $schluessel = [string]$stand.zyklus + '|' + [string]$stand.schritt + '|' + [string]$stand.zwischen + '|' + [string]$stand.abschnitt
    }
    $alt = $ram.abschnitt
    if ($alt -and $alt.schluessel -eq $schluessel) { return }
    if ($alt) {
        $dauer = [double]$stand.sekunden - [double]$alt.sekunden
        $menge = [double]$stand.bewegtGB - [double]$alt.bewegtGB
        if ($dauer -ge 1) {
            Write-Log 'info' ('RAM-Test ' + $alt.text + ': ' + $dauer.ToString('0', $Script:Deutsch) + ' s, ' + ($menge / $dauer).ToString('0.0', $Script:Deutsch) + ' GB/s')
        }
    }
    $ram.abschnitt = $null
    if (-not $schluessel) { return }
    $nummer = [int]$stand.schritt
    $text = 'Zyklus ' + [int]$stand.zyklus + ', '
    if ($stand.zwischen -eq $true) {
        $text += 'Spiegelkopie vor Schritt ' + $nummer
    } else {
        $text += 'Schritt ' + $nummer
        if ($nummer -le 7) { $text += ' ' + $Script:RamSchritte[$nummer - 1] }
        if ([int]$stand.abschnitt -eq 1) { $text += ', gemischt' }
        if ([int]$stand.abschnitt -eq 2) { $text += ', alle mit Zeilensprung' }
    }
    $ram.abschnitt = @{ schluessel = $schluessel; sekunden = [double]$stand.sekunden; bewegtGB = [double]$stand.bewegtGB; text = $text }
}

# Stand der Speichereinstellungen beim Start, aus denselben Daten wie der Bereich Speicher.
function Get-RamEinstellung {
    # CoreStep: Timings aus dem Speichercontroller (Arrow Lake), sonst läuft der Test ohne sie.
    if ($Cpu.intel) { return Get-IntelSpeicher }
    $speicher = (Get-SpeicherInfo).speicher
    if ($null -eq $speicher) { return $null }
    $stand = @{ timings = $speicher.timings }
    foreach ($name in @('typ', 'MCLK', 'UCLK', 'FCLK', 'VDDCR_SOC')) { $stand[$name] = $speicher[$name] }
    if ($speicher.aod) {
        $aod = @{}
        foreach ($name in @('MemVddio', 'MemVddq', 'MemVpp', 'ApuVddio')) { $aod[$name] = $speicher.aod[$name] }
        $stand.aod = $aod
    }
    return $stand
}

function Start-RamTest($anfrage) {
    if ($Script:RamJob) { throw 'Der RAM-Test läuft bereits.' }
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') { throw 'Während eines Laufs ist kein RAM-Test möglich.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Während eines Benchmarks ist kein RAM-Test möglich.' }
    if ($Script:KompProzess) { throw 'Die Komponenten werden gerade installiert.' }
    if ($Script:FabricJob) { throw 'Während der Messung für NGU und D2D ist kein RAM-Test möglich.' }
    $intern = [bool]$Script:FabricRamIntern
    if ((Test-FabricAktiv) -and -not $intern) { throw 'Während des Stresstests für NGU und D2D ist kein eigener RAM-Test möglich.' }
    if (-not (Test-Path -LiteralPath $Pfade.RamTestExe)) { throw 'ZenStep-RAM-Test.exe fehlt im Ordner „werkzeuge“ des Programmordners.' }
    $zyklen = Limit-Zahl $anfrage.zyklen 1 10 3
    $minuten = Limit-Zahl $anfrage.minuten 5 240 30
    $anhalten = ConvertTo-Bool $anfrage.anhalten $true
    $einstellung = $null
    try { $einstellung = Get-RamEinstellung } catch { Write-Ereignis 'warnung' ('RAM-Test: Die Speichereinstellungen ließen sich nicht lesen: ' + $_.Exception.Message) }
    $ordner = Join-Path $Pfade.Arbeit 'ramtest'
    if (-not (Test-Path -LiteralPath $ordner)) { New-Item -ItemType Directory -Path $ordner -Force | Out-Null }
    $statusPfad = Join-Path $ordner 'status.json'
    foreach ($alt in @($statusPfad, ($statusPfad + '.stopp'), ($statusPfad + '.neu'))) { Remove-Item -LiteralPath $alt -Force -ErrorAction SilentlyContinue }
    $argumente = '--status "' + $statusPfad + '" --zyklen ' + $zyklen + ' --minuten ' + $minuten + ' --stopp ' + [int]$anhalten
    $prozess = Start-Konsolenprogramm $Pfade.RamTestExe $argumente $ordner
    if ($null -eq $prozess) { throw 'Der RAM-Test konnte nicht gestartet werden.' }
    Set-Bindung $prozess 0
    $jetzt = [DateTime]::Now
    $Script:RamJob = @{ prozess = $prozess; start = $jetzt; statusPfad = $statusPfad; stoppUm = $null; gelesenUm = $jetzt; wheaUm = $jetzt }
    $Script:Ram = @{
        id = $jetzt.ToString('yyyyMMdd-HHmmss'); zeit = Get-Zeitstempel; status = 'vorbereitung'
        zyklen = $zyklen; minuten = $minuten; anhalten = $anhalten; einstellung = $einstellung
        stand = $null; whea = 0; fehlerGemeldet = $false; meldung = ''; intern = $intern; abschnitt = $null
    }
    $Script:RamVersion++
    # Als Block des Stresstests für NGU und D2D meldet der RAM-Test über den Stresstest.
    if ($intern) { return }
    Write-RamMerker
    $zyklenText = [string]$zyklen + ' Zyklen'
    if ($zyklen -eq 1) { $zyklenText = '1 Zyklus' }
    Write-Ereignis 'info' ('RAM-Test gestartet: ' + $zyklenText + ' zu ' + $minuten + ' Minuten, Profil ZenStep DDR5.')
}

function Add-RamWhea {
    foreach ($whea in @(Get-NeueWhea $Script:RamJob)) {
        $Script:Ram.whea++
        if ($Script:Ram.intern) { Add-FabricWhea $whea; continue }
        Write-Ereignis 'warnung' ('RAM-Test: ' + $whea.text) $whea.kern
    }
}

function Update-RamStand {
    $stand = Read-Json $Script:RamJob.statusPfad
    if ($null -eq $stand) { return }
    $ram = $Script:Ram
    $ram.stand = $stand
    if (@('vorbereitung', 'laeuft') -contains [string]$stand.zustand) { $ram.status = [string]$stand.zustand }
    try { Write-RamAbschnitt $stand } catch { }
    # Ohne große Seiten trifft ein Lesefehler leichter die Seitenzuordnung statt der Testdaten: einmal je Lauf sagen, warum.
    if (-not $ram.seitenGemeldet -and [string]$stand.zustand -eq 'laeuft' -and $stand.grosseSeiten -eq $false) {
        $ram.seitenGemeldet = $true
        if (-not $ram.intern) {
            $grund = 'Windows fand nicht genug zusammenhängenden freien Speicher, nach einem Neustart klappt es eher.'
            if ([string]$stand.seitenGrund -eq 'recht') { $grund = 'Dafür fehlt das Recht „Sperren von Seiten im Speicher“.' }
            Write-Ereignis 'info' ('RAM-Test mit normalen 4-KB-Seiten statt großen Seiten. ' + $grund)
        }
    }
    if ($stand.ersterFehler -and -not $ram.fehlerGemeldet) {
        $ram.fehlerGemeldet = $true
        $zugriffe = ''
        if ($stand.ersterFehler.sprung -eq $true) { $zugriffe = ' bei Zugriffen mit Zeilensprung' }
        if (-not $ram.intern) { Write-Ereignis 'fehler' ('RAM-Test: Fehler in ' + (Get-RamSchrittText $stand.ersterFehler) + $zugriffe + ' nach ' + (Format-Hms ([double]$stand.ersterFehler.sekunden)) + '.') }
    }
}

function Step-RamTest {
    $job = $Script:RamJob
    if ($null -eq $job) { return }
    $jetzt = [DateTime]::Now
    if (($jetzt - $job.gelesenUm).TotalMilliseconds -lt 500) { return }
    $job.gelesenUm = $jetzt
    Update-RamStand
    if (-not $Script:Ram.intern -and ($null -eq $job.merkerUm -or ($jetzt - $job.merkerUm).TotalSeconds -ge 10)) { Write-RamMerker }
    if (($jetzt - $job.wheaUm).TotalSeconds -ge 5) {
        $job.wheaUm = $jetzt
        Add-RamWhea
    }
    $beendet = $true
    try { $beendet = $job.prozess.HasExited } catch { }
    if (-not $beendet) {
        $ueberfaellig = ($jetzt - $job.start).TotalMinutes -gt ([int]$Script:Ram.zyklen * [int]$Script:Ram.minuten + 20)
        if ($ueberfaellig) { Write-Ereignis 'warnung' 'RAM-Test: deutlich länger als geplant, er wird beendet.' }
        if ($ueberfaellig -or ($job.stoppUm -and ($jetzt - $job.stoppUm).TotalSeconds -gt 10)) {
            $job.stoppUm = $jetzt
            Stop-JobProzess $job
            Complete-RamTest
        }
        return
    }
    Complete-RamTest
}

function Complete-RamTest {
    $job = $Script:RamJob
    $ram = $Script:Ram
    if ($null -eq $job) { return }
    try { Update-RamStand } catch { }
    try { Add-RamWhea } catch { }
    $code = $null
    try { $code = $job.prozess.ExitCode } catch { }
    try { $job.prozess.Dispose() } catch { }
    $Script:RamJob = $null
    Remove-Item -LiteralPath ($job.statusPfad + '.stopp') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $Pfade.RamLauf -Force -ErrorAction SilentlyContinue
    $stand = $ram.stand
    $zustand = ''
    if ($stand) { $zustand = [string]$stand.zustand }
    if (@('bestanden', 'fehler', 'abgebrochen', 'stoerung') -notcontains $zustand) {
        if ($stand -and [long]$stand.fehler -gt 0) { $zustand = 'fehler' }
        elseif ($job.stoppUm) { $zustand = 'abgebrochen' }
        else { $zustand = 'stoerung'; $ram.meldung = 'Der RAM-Test wurde unerwartet beendet (Exitcode ' + $code + ').' }
    } elseif ($zustand -eq 'stoerung') {
        $ram.meldung = [string]$stand.meldung
    }
    $ram.status = $zustand
    # Als Block des Stresstests für NGU und D2D wertet der Stresstest das Ergebnis aus und speichert es.
    if ($ram.intern) { return }
    $sekunden = 0.0
    $fehler = 0
    if ($stand) { $sekunden = [double]$stand.sekunden; $fehler = [long]$stand.fehler }
    $eintrag = @{
        id = $ram.id; zeit = $ram.zeit; ergebnis = $zustand; sekunden = $sekunden; fehler = $fehler
        zyklen = $ram.zyklen; minuten = $ram.minuten; anhalten = $ram.anhalten; whea = $ram.whea
        ersterFehler = $null; mbImTest = $null; einstellung = $ram.einstellung; meldung = $ram.meldung
    }
    if ($stand) { $eintrag.ersterFehler = $stand.ersterFehler; $eintrag.mbImTest = $stand.mbImTest }
    $daten = Read-Json $Pfade.RamTests
    $liste = New-Object System.Collections.ArrayList
    if ($daten -and $daten.laeufe) { foreach ($alt in @($daten.laeufe)) { if ($null -ne $alt) { [void]$liste.Add($alt) } } }
    [void]$liste.Add($eintrag)
    while ($liste.Count -gt 200) { $liste.RemoveAt(0) }
    Write-Json $Pfade.RamTests @{ laeufe = $liste.ToArray() }
    $Script:RamVersion++
    switch ($zustand) {
        'bestanden'   { Write-Ereignis 'ok' ('RAM-Test ohne Fehler beendet nach ' + (Format-Hms $sekunden) + '.') }
        'fehler'      {
            $zeilenText = [string]$fehler + ' fehlerhafte Cachezeilen'
            if ($fehler -eq 1) { $zeilenText = 'eine fehlerhafte Cachezeile' }
            Write-Ereignis 'fehler' ('RAM-Test beendet: ' + $zeilenText + ' gefunden.')
        }
        'abgebrochen' { Write-Ereignis 'warnung' ('RAM-Test abgebrochen nach ' + (Format-Hms $sekunden) + '.') }
        default       { Write-Ereignis 'fehler' ('RAM-Test: ' + $ram.meldung) }
    }
}

function Stop-RamTest {
    $job = $Script:RamJob
    if ($null -eq $job -or $job.stoppUm) { return }
    $job.stoppUm = [DateTime]::Now
    try {
        [System.IO.File]::WriteAllText(($job.statusPfad + '.stopp'), '')
    } catch {
        Stop-JobProzess $job
        Complete-RamTest
    }
}

# Merkdatei für die Absturzerkennung: Liegt sie beim nächsten Start noch da, endete der RAM-Test nicht regulär. Sie hält
# den letzten Stand fest, alle 10 Sekunden erneuert.
function Write-RamMerker {
    $ram = $Script:Ram
    $job = $Script:RamJob
    if ($null -eq $ram -or $null -eq $job -or $ram.intern) { return }
    $job.merkerUm = [DateTime]::Now
    $merker = @{
        id = $ram.id; zeit = $ram.zeit; boot = (Get-BootZeit); beginn = (Format-Zeit $job.start); herz = (Get-Zeitstempel)
        zyklen = $ram.zyklen; minuten = $ram.minuten; anhalten = $ram.anhalten; einstellung = $ram.einstellung; whea = $ram.whea
        sekunden = 0.0; fehler = 0; zyklus = 0; schritt = 0; zwischen = $false; ersterFehler = $null; mbImTest = $null; threads = $null
    }
    $stand = $ram.stand
    if ($stand) {
        $merker.sekunden = [double]$stand.sekunden; $merker.fehler = [long]$stand.fehler; $merker.zyklus = [int]$stand.zyklus
        $merker.schritt = [int]$stand.schritt; $merker.zwischen = ($stand.zwischen -eq $true); $merker.ersterFehler = $stand.ersterFehler
        $merker.mbImTest = $stand.mbImTest; $merker.threads = $stand.threads
    }
    try { Write-Json $Pfade.RamLauf $merker } catch { }
}

# Beim Start: Liegt die Merkdatei noch, lief beim Beenden ein RAM-Test. Startete Windows danach neu und ist ein Absturz
# protokolliert (Bluescreen, unerwarteter Neustart, WHEA), gilt die Speichereinstellung als instabil, sonst als abgebrochen.
function Restore-RamNachStart {
    $m = Read-Json $Pfade.RamLauf
    if ($null -eq $m) { return }
    Remove-Item -LiteralPath $Pfade.RamLauf -Force -ErrorAction SilentlyContinue
    if (-not $m.id) { return }
    foreach ($name in @('zeit', 'boot', 'herz', 'beginn')) { if ($m[$name] -is [DateTime]) { $m[$name] = Format-Zeit $m[$name] } }
    $herz = ConvertFrom-Zeitstempel $m.herz
    $beginn = ConvertFrom-Zeitstempel $m.beginn
    if ($null -eq $beginn) { $beginn = $herz }
    $stand = @{
        zustand = 'absturz'; sekunden = [double]$m.sekunden; fehler = [long]$m.fehler; zyklus = [int]$m.zyklus; schritt = [int]$m.schritt
        zwischen = ($m.zwischen -eq $true); ersterFehler = $m.ersterFehler; mbImTest = $m.mbImTest; threads = $m.threads; anhalten = [bool]$m.anhalten
    }
    # Das Testprogramm schreibt seinen Stand öfter als die Merkdatei: Ist er weiter, gilt er.
    try {
        $letzter = Read-Json (Join-Path (Join-Path $Pfade.Arbeit 'ramtest') 'status.json')
        if ($letzter -and [double]$letzter.sekunden -ge $stand.sekunden) {
            foreach ($name in @('sekunden', 'fehler', 'zyklus', 'schritt', 'zwischen', 'ersterFehler', 'mbImTest', 'threads')) { if ($null -ne $letzter[$name]) { $stand[$name] = $letzter[$name] } }
        }
    } catch { }
    $bootzeit = $null
    try { $bootzeit = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime } catch { }
    $ergebnis = 'abgebrochen'
    $grund = ''
    $meldung = $Cpu.marke + ' wurde während des RAM-Tests beendet.'
    if ($bootzeit -and $herz -and $bootzeit -gt $herz) {
        $info = @{ unerwartet = $false; text = '' }
        if ($beginn) { $info = Get-AbsturzInfo $beginn }
        if ($info.unerwartet) { $ergebnis = 'absturz'; $grund = ([string]$info.text).TrimEnd('.', ' '); $meldung = 'Systemabsturz während des RAM-Tests: ' + $grund + '.' }
        else { $meldung = 'Windows wurde während des RAM-Tests neu gestartet, ein Absturz ist nicht protokolliert.' }
    }
    $stand.zustand = $ergebnis
    $eintrag = @{
        id = [string]$m.id; zeit = [string]$m.zeit; ergebnis = $ergebnis; sekunden = [double]$stand.sekunden; fehler = [long]$stand.fehler
        zyklen = [int]$m.zyklen; minuten = [int]$m.minuten; anhalten = [bool]$m.anhalten; whea = [int]$m.whea
        ersterFehler = $stand.ersterFehler; mbImTest = $stand.mbImTest; einstellung = $m.einstellung; meldung = $meldung; absturzUm = [string]$m.herz
        zyklus = [int]$stand.zyklus; schritt = [int]$stand.schritt; zwischen = ($stand.zwischen -eq $true)
    }
    $daten = Read-Json $Pfade.RamTests
    $liste = New-Object System.Collections.ArrayList
    if ($daten -and $daten.laeufe) { foreach ($alt in @($daten.laeufe)) { if ($null -ne $alt) { [void]$liste.Add($alt) } } }
    [void]$liste.Add($eintrag)
    while ($liste.Count -gt 200) { $liste.RemoveAt(0) }
    Write-Json $Pfade.RamTests @{ laeufe = $liste.ToArray() }
    # Die Oberfläche zeigt den Lauf wie einen gerade beendeten, bis ein neuer startet.
    $Script:Ram = @{
        id = [string]$m.id; zeit = [string]$m.zeit; status = $ergebnis; zyklen = [int]$m.zyklen; minuten = [int]$m.minuten; anhalten = [bool]$m.anhalten
        einstellung = $m.einstellung; stand = $stand; whea = [int]$m.whea; fehlerGemeldet = $true; meldung = $meldung; intern = $false
    }
    $Script:RamVersion++
    $stelle = 'nach ' + (Format-Hms ([double]$stand.sekunden))
    if ([int]$stand.zyklus -gt 0 -and [int]$stand.schritt -gt 0) { $stelle += (' in Zyklus ' + [int]$stand.zyklus + ', ' + (Get-RamSchrittText $stand)) }
    if ($ergebnis -eq 'absturz') {
        Write-Ereignis 'fehler' ('RAM-Test: Systemabsturz ' + $stelle + ': ' + $grund + '. Die Speichereinstellung gilt als instabil.')
    } else {
        Write-Ereignis 'warnung' ('RAM-Test ' + $stelle + ' abgebrochen. ' + $meldung)
    }
}

function Get-RamTestVerlauf {
    $daten = Read-Json $Pfade.RamTests
    $laeufe = @()
    if ($daten -and $daten.laeufe) { $laeufe = @($daten.laeufe | Where-Object { $null -ne $_ }) }
    return @{ laeufe = $laeufe }
}

# ============================================================== NGU und D2D

# Den NGU- und den D2D-Takt stellt der Nutzer im BIOS ein. Kann CoreStep sie nicht auslesen (Update-FabricBios), trägt
# er die Werte hier ein. CoreStep misst danach Latenz und Bandbreite des Speichers (ZenStep-Speichermessung.exe) und
# prüft auf Wunsch mit einem Stresstest: Zyklen aus y-cruncher VT3, y-cruncher N63 und FFTv4 auf allen Kernen und dem
# RAM-Test mit Datenprüfung. Als instabil gelten Rechenfehler, verfälschte Daten, WHEA-Meldungen und Abstürze;
# „bootet nicht“ trägt der Nutzer von Hand ein.
# Gesetzt wird dabei nichts.

# Ein Zyklus dauert 15 Minuten. Schnell: ein Zyklus, gründlich: vier, lang: zwölf.
function Get-FabricStufe($wert) {
    switch ([string]$wert) {
        'schnell'    { return @{ stufe = 'schnell'; zyklen = 1; minuten = 15 } }
        'gruendlich' { return @{ stufe = 'gruendlich'; zyklen = 4; minuten = 60 } }
        'lang'       { return @{ stufe = 'lang'; zyklen = 12; minuten = 180 } }
    }
    return @{ stufe = 'ohne'; zyklen = 0; minuten = 0 }
}

function Get-FabricBloecke {
    return ,@(
        @{ name = 'y-cruncher VT3'; kurz = 'VT3'; sekunden = 240; tests = @('VT3') },
        @{ name = 'y-cruncher N63 und FFTv4'; kurz = 'N63 und FFTv4'; sekunden = 240; tests = @('N63', 'FFTv4') },
        @{ name = 'RAM-Test mit Datenprüfung'; kurz = 'RAM-Test'; sekunden = 420; tests = @() }
    )
}

function Test-FabricAktiv { return ($null -ne $Script:Fabric -and @('messung', 'stress') -contains [string]$Script:Fabric.status) }

# Höchster eingestellter Speichertakt aller Module in MT/s, wie Windows ihn meldet.
function Get-RamTakt {
    try {
        $takte = @(Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop | ForEach-Object { [int]$_.ConfiguredClockSpeed } | Where-Object { $_ -gt 0 })
        if ($takte.Count -gt 0) { return [int](($takte | Measure-Object -Maximum).Maximum) }
    } catch { }
    return $null
}

function Get-FabricFaktor($wert, [string]$name, [int]$min, [int]$max) {
    $zahl = 0
    $text = ([string]$wert).Trim()
    if (-not [int]::TryParse($text, [ref]$zahl) -or $zahl -lt $min -or $zahl -gt $max) { throw ($name + ' muss eine ganze Zahl zwischen ' + $min + ' und ' + $max + ' sein.') }
    return $zahl
}

# Leer heißt: nicht angegeben. Sonst Volt mit Punkt oder Komma, zwischen 0,5 und 2,0 V.
function Get-FabricSpannung($wert, [string]$name) {
    if ($null -eq $wert) { return $null }
    $text = ([string]$wert).Trim().Replace(',', '.')
    if ($text -eq '') { return $null }
    $zahl = 0.0
    if (-not [double]::TryParse($text, [Globalization.NumberStyles]::Float, $Script:Invariant, [ref]$zahl) -or $zahl -lt 0.5 -or $zahl -gt 2.0) {
        throw ($name + ' muss zwischen 0,5 und 2,0 V liegen oder leer bleiben.')
    }
    return [Math]::Round($zahl, 3)
}

function Get-FabricEingabe($anfrage) {
    return @{
        ngu = (Get-FabricFaktor $anfrage.ngu 'Der NGU-Takt' 4 85)
        d2d = (Get-FabricFaktor $anfrage.d2d 'Der D2D-Takt' 15 40)
        vccsa = (Get-FabricSpannung $anfrage.vccsa 'VccSA')
        vnnaon = (Get-FabricSpannung $anfrage.vnnaon 'VnnAON')
    }
}

# NGU- und D2D-Takt, wie das BIOS sie gesetzt hat. Das PawnIO-Modul dafür gibt es noch nicht signiert (Vorschlag 155 im
# Projekt namazso/PawnIO.Modules). Liegt es signiert als IntelArrowLakeFabricClocks.bin im Ordner „werkzeuge“, liest
# CoreStep beide Takte beim Start und vor jeder Messung; ohne die Datei bleibt es bei der Eingabe von Hand.
# D2D steht in Bit 6:0 der Antwort, NGU in Bit 15:8. Ein fester NGU-Wert gilt laut Intel unverändert (FSP, „NGU Ratio“).
# 63 ist ein Platzhalter: NGU läuft dann dynamisch, und den Takt kann nur die Übertaktungs-Mailbox nennen (Befehl 0x10,
# Domäne 7). Auf einem 270K Plus hat das Projekt Roch-CPU dort x21 gelesen, der Werkswert ist aber x30. Unter dem
# Werkswert zählt die Mailbox deshalb nicht, und NGU bleibt offen: Der Werkswert wäre nur geraten.
function Update-FabricBios {
    if (-not $Cpu.intel -or -not (Test-Path -LiteralPath $Pfade.IntelFabric) -or (Get-CpuModell) -ne 198) { return }
    $alt = $Script:FabricBios
    $bios = @{ ngu = $null; d2d = $null; fehler = ''; text = '' }
    $gelesen = @()
    try {
        if (-not $Script:NativeOk) { throw ('Die nativen Hilfen fehlen: ' + $Script:NativeFehler) }
        if (-not (Test-PawnIo)) { throw 'PawnIO ist nicht installiert.' }
        $w = ConvertTo-Tabelle ([IntelFabric]::Lesen($Pfade.IntelFabric))
        $mailbox = 0
        if ($Script:Intel.mailbox) {
            $antwort = [IntelSteuerung]::Ausfuehren([int]$Cpu.einheiten[0].lps[0], 0x10, 7, 0, 0)
            if ($antwort.Ok) { $mailbox = [int]($antwort.Daten -band 0xFF) }
        }
        Write-Log 'info' ('NGU und D2D gelesen: Antwort D2D 0x' + ([long]$w.D2dAntwort).ToString('X8') + ', NGU 0x' + ([long]$w.NguAntwort).ToString('X8') + ', Referenztakt ' + $w.Referenz + ' kHz, Mailbox x' + $mailbox + '.')
        $offen = @()
        $ngu = [int](([long]$w.NguAntwort -shr 8) -band 0xFF)
        $werk = 26
        if ($Script:Spez -and $null -ne $Script:Spez.ngu) { $werk = [int]$Script:Spez.ngu }
        if ($ngu -eq 63 -and $mailbox -ge $werk) { $ngu = $mailbox }
        if ($w.NguFehler) { $offen += ('NGU (' + $w.NguFehler + ')') }
        elseif ($ngu -eq 63) { $offen += 'NGU (die CPU nennt keinen festen Wert)' }
        elseif ($ngu -lt 4 -or $ngu -gt 85) { $offen += 'NGU (keine gültige Antwort der CPU)' }
        else { $bios.ngu = $ngu; $gelesen += ('NGU x' + $ngu + ' (' + [Math]::Round($ngu * [double]$w.Referenz / 1000) + ' MHz)') }
        $d2d = [int]([long]$w.D2dAntwort -band 0x7F)
        if ($w.D2dFehler) { $offen += ('D2D (' + $w.D2dFehler + ')') }
        elseif ($d2d -lt 15 -or $d2d -gt 40) { $offen += 'D2D (keine gültige Antwort der CPU)' }
        else { $bios.d2d = $d2d; $gelesen += ('D2D x' + $d2d + ' (' + [Math]::Round($d2d * [double]$w.Referenz / 1000) + ' MHz)') }
        if ($offen.Count -gt 0) { $bios.fehler = 'Nicht auslesbar: ' + ($offen -join ', ') + '.' }
    } catch {
        $bios.fehler = 'Das Auslesen ging nicht: ' + (Get-Grundmeldung $_)
    }
    $bios.text = $gelesen -join ', '
    if ($alt -and $alt.text -eq $bios.text -and $alt.fehler -eq $bios.fehler) { return }
    # Beide Takte ändern sich erst mit einem Neustart: Fehlt jetzt einer, der schon gelesen ist, gilt der frühere Stand weiter.
    if ($alt -and (($null -ne $alt.ngu -and $null -eq $bios.ngu) -or ($null -ne $alt.d2d -and $null -eq $bios.d2d))) { Write-Log 'warnung' ('NGU und D2D: ' + $bios.fehler); return }
    if ($bios.text) { Write-Ereignis 'info' ('NGU und D2D: Laut BIOS ' + $bios.text + '.') }
    if ($bios.fehler) { Write-Ereignis 'warnung' ('NGU und D2D: ' + $bios.fehler) }
    $Script:FabricBios = $bios
    $Script:FabricVersion++
}

# Gemessen wird auf dem zweiten P-Kern; LP 0 bekommt die meisten Interrupts.
function Get-FabricMessLp {
    $p = @($Cpu.einheiten | Where-Object { $null -ne $_ -and $_.art -eq 'P' })
    if ($p.Count -ge 2) { return [int]$p[1].lps[0] }
    if ($p.Count -eq 1) { return [int]$p[0].lps[0] }
    return -1
}

function Format-FabricEingabe($e) {
    $text = 'NGU x' + $e.ngu + ', D2D x' + $e.d2d
    if ($null -ne $e.vccsa) { $text += ', VccSA ' + ([double]$e.vccsa).ToString('0.000', $Script:Deutsch) + ' V' }
    if ($null -ne $e.vnnaon) { $text += ', VnnAON ' + ([double]$e.vnnaon).ToString('0.000', $Script:Deutsch) + ' V' }
    return $text
}

function Format-FabricErgebnis($e) {
    $teile = @()
    if ($null -ne $e.latenzNs) { $teile += 'Latenz ' + ([double]$e.latenzNs).ToString('0.0', $Script:Deutsch) + ' ns' }
    if ($null -ne $e.latenzLastNs) { $teile += 'unter Last ' + ([double]$e.latenzLastNs).ToString('0.0', $Script:Deutsch) + ' ns' }
    if ($null -ne $e.lesenGBs) { $teile += 'Lesen ' + ([double]$e.lesenGBs).ToString('0.0', $Script:Deutsch) + ' GB/s' }
    if ($null -ne $e.kopierenGBs) { $teile += 'Kopieren ' + ([double]$e.kopierenGBs).ToString('0.0', $Script:Deutsch) + ' GB/s' }
    return ($teile -join ', ')
}

# Minuten und Sekunden, ab einer Stunde mit Stunden.
function Format-Ms([double]$sekunden) {
    $s = [int][Math]::Max(0, [Math]::Round($sekunden))
    if ($s -ge 3600) { return (Format-Hms $s) }
    return ('{0}:{1:00}' -f [int][Math]::Floor($s / 60), ($s % 60))
}

function Start-FabricMessung($anfrage) {
    if (Test-FabricAktiv) { throw 'Die Messung läuft bereits.' }
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') { throw 'Während eines Laufs ist keine Messung möglich.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Während eines Benchmarks ist keine Messung möglich.' }
    if ($Script:RamJob) { throw 'Während des RAM-Tests ist keine Messung möglich.' }
    if ($Script:KompProzess) { throw 'Die Komponenten werden gerade installiert.' }
    if (-not (Test-Path -LiteralPath $Pfade.MessungExe)) { throw 'ZenStep-Speichermessung.exe fehlt im Ordner „werkzeuge“ des Programmordners.' }
    # Ausgelesene Takte gelten immer; aus dem Formular kommt nur, was CoreStep nicht lesen kann.
    Update-FabricBios
    if ($Script:FabricBios) { foreach ($takt in @('ngu', 'd2d')) { if ($null -ne $Script:FabricBios[$takt]) { $anfrage[$takt] = $Script:FabricBios[$takt] } } }
    $eingabe = Get-FabricEingabe $anfrage
    $stufe = Get-FabricStufe $anfrage.stufe
    if ($stufe.zyklen -gt 0) {
        Update-Voraussetzungen -Erzwingen
        if (-not $Script:Vor.yc) { throw 'y-cruncher fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
        $null = Get-YcExe ([string]$Script:Einst.ycruncher.binary) 'stress'
        if (-not (Test-Path -LiteralPath $Pfade.RamTestExe)) { throw 'ZenStep-RAM-Test.exe fehlt im Ordner „werkzeuge“ des Programmordners.' }
    }
    $ordner = Join-Path $Pfade.Arbeit 'speichermessung'
    if (-not (Test-Path -LiteralPath $ordner)) { New-Item -ItemType Directory -Path $ordner -Force | Out-Null }
    $statusPfad = Join-Path $ordner 'status.json'
    foreach ($alt in @($statusPfad, ($statusPfad + '.stopp'), ($statusPfad + '.neu'))) { Remove-Item -LiteralPath $alt -Force -ErrorAction SilentlyContinue }
    $argumente = '--status "' + $statusPfad + '"'
    $lp = Get-FabricMessLp
    if ($lp -ge 0) { $argumente += (' --latenz-cpu ' + $lp) }
    $ramTakt = Get-RamTakt
    $prozess = Start-Konsolenprogramm $Pfade.MessungExe $argumente $ordner
    if ($null -eq $prozess) { throw 'Die Speichermessung konnte nicht gestartet werden.' }
    Set-Bindung $prozess 0
    $jetzt = [DateTime]::Now
    $Script:FabricJob = @{ prozess = $prozess; start = $jetzt; statusPfad = $statusPfad; stoppUm = $null; gelesenUm = $jetzt }
    $Script:FabricStress = $null
    $Script:Fabric = @{
        id = $jetzt.ToString('yyyyMMdd-HHmmss'); zeit = Get-Zeitstempel; beginn = $jetzt; boot = (Get-BootZeit); status = 'messung'
        eingabe = $eingabe; ramTakt = $ramTakt; stufe = $stufe.stufe; zyklen = $stufe.zyklen; minuten = $stufe.minuten
        stand = $null; ergebnis = $null; stabil = $null; meldung = ''
    }
    $Script:FabricVersion++
    $zusatz = ''
    if ($stufe.zyklen -gt 0) { $zusatz = ', danach ' + $stufe.minuten + ' Minuten Stresstest' }
    Write-Ereignis 'info' ('NGU und D2D: Messung gestartet mit ' + (Format-FabricEingabe $eingabe) + $zusatz + '.')
}

function Step-FabricMessung {
    $fabric = $Script:Fabric
    if ($null -eq $fabric) { return }
    if ($fabric.status -eq 'stress') { Step-FabricStress; return }
    $job = $Script:FabricJob
    if ($fabric.status -ne 'messung' -or $null -eq $job) { return }
    $jetzt = [DateTime]::Now
    if (($jetzt - $job.gelesenUm).TotalMilliseconds -lt 500) { return }
    $job.gelesenUm = $jetzt
    $stand = Read-Json $job.statusPfad
    if ($stand) { $fabric.stand = $stand }
    $beendet = $true
    try { $beendet = $job.prozess.HasExited } catch { }
    if (-not $beendet) {
        $ueberfaellig = ($jetzt - $job.start).TotalMinutes -gt 3
        if ($ueberfaellig) { Write-Ereignis 'warnung' 'NGU und D2D: Die Messung dauert deutlich länger als geplant und wird beendet.' }
        if ($ueberfaellig -or ($job.stoppUm -and ($jetzt - $job.stoppUm).TotalSeconds -gt 10)) {
            if (-not $job.stoppUm) { $job.stoppUm = $jetzt }
            Stop-JobProzess $job
            Complete-FabricMessteil
        }
        return
    }
    Complete-FabricMessteil
}

# Die Messung ist beendet: Ergebnis übernehmen, danach auf Wunsch der Stresstest, sonst gleich speichern.
function Complete-FabricMessteil {
    $job = $Script:FabricJob
    $fabric = $Script:Fabric
    if ($null -eq $job) { return }
    $stand = Read-Json $job.statusPfad
    if ($stand) { $fabric.stand = $stand }
    $code = $null
    try { $code = $job.prozess.ExitCode } catch { }
    try { $job.prozess.Dispose() } catch { }
    $Script:FabricJob = $null
    Remove-Item -LiteralPath ($job.statusPfad + '.stopp') -Force -ErrorAction SilentlyContinue
    $Script:FabricVersion++
    $zustand = ''
    if ($stand) { $zustand = [string]$stand.zustand }
    if ($zustand -ne 'fertig' -and ($zustand -eq 'abgebrochen' -or $job.stoppUm)) {
        $fabric.status = 'abgebrochen'
        Write-Ereignis 'warnung' 'NGU und D2D: Messung abgebrochen.'
        return
    }
    if ($zustand -ne 'fertig') {
        $fabric.status = 'stoerung'
        if ($stand -and $stand.meldung) { $fabric.meldung = [string]$stand.meldung }
        else { $fabric.meldung = 'Die Speichermessung wurde unerwartet beendet (Exitcode ' + $code + ').' }
        Write-Ereignis 'fehler' ('NGU und D2D: ' + $fabric.meldung)
        return
    }
    $fabric.ergebnis = @{
        latenzNs = $stand.latenzNs; latenzSpanneNs = $stand.latenzSpanneNs; latenzLastNs = $stand.latenzLastNs; lastGBs = $stand.lastGBs
        lesenGBs = $stand.lesenGBs; kopierenGBs = $stand.kopierenGBs; threads = $stand.threads; latenzCpu = $stand.latenzCpu
        mbKette = $stand.mbKette; mbStrom = $stand.mbStrom
    }
    Write-Ereignis 'ok' ('NGU und D2D: ' + (Format-FabricErgebnis $fabric.ergebnis) + '.')
    if ([int]$fabric.zyklen -gt 0) { Start-FabricStress; return }
    Save-FabricEintrag
}

# ---------------------------------------------------------------- Stresstest

function Start-FabricStress {
    $fabric = $Script:Fabric
    $jetzt = [DateTime]::Now
    $wheaSeit = $jetzt
    if ($fabric.beginn -is [DateTime]) { $wheaSeit = $fabric.beginn }
    $Script:FabricStress = @{
        beginn = $jetzt; zyklus = 1; block = 1; blockBeginn = $jetzt; bestanden = 0
        whea = 0; wheaListe = (New-Object System.Collections.ArrayList); wheaSeit = $wheaSeit; wheaUm = $jetzt; wheaFehler = $false
        tempMax = 0.0; leistungMax = 0.0; speicherGB = $null; ramId = $null; stopp = $false; merkerUm = $jetzt
    }
    $fabric.status = 'stress'
    $Script:FabricVersion++
    try { Start-FabricBlock } catch { Complete-FabricStress 'stoerung' $_.Exception.Message }
}

function Start-FabricBlock {
    $st = $Script:FabricStress
    $block = (Get-FabricBloecke)[[int]$st.block - 1]
    $st.blockBeginn = [DateTime]::Now
    $st.ramId = $null
    if (@($block.tests).Count -eq 0) {
        $st.speicherGB = $null
        $Script:FabricRamIntern = $true
        try { Start-RamTest @{ zyklen = 1; minuten = 7; anhalten = $true } } finally { $Script:FabricRamIntern = $false }
        $st.ramId = $Script:Ram.id
    } else {
        Start-FabricYc $block
    }
    Write-FabricMerker
}

# Großer Speicherbereich, damit die Last über D2D und NGU zum Speichercontroller geht: drei Viertel des freien Speichers
# abzüglich 1 GB, zwischen 2 und 48 GB.
function Get-FabricYcSpeicher {
    $frei = 0.0
    try { $frei = [double](Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).FreePhysicalMemory * 1KB } catch { }
    $bytes = $frei * 0.75 - 1GB
    if ($bytes -lt 2GB) { $bytes = 2GB }
    if ($bytes -gt 48GB) { $bytes = 48GB }
    return [long]$bytes
}

# y-cruncher auf allen logischen Prozessoren; am Ende des Blocks beendet CoreStep ihn.
function Start-FabricYc($block) {
    $st = $Script:FabricStress
    $exe = Get-YcExe ([string]$Script:Einst.ycruncher.binary) 'stress'
    $lps = @(0..([int]$Cpu.threads - 1))
    $speicher = Get-FabricYcSpeicher
    $st.speicherGB = [Math]::Round($speicher / 1GB, 1)
    $log = Join-Path $Pfade.Arbeit 'y-cruncher-fabric.log'
    Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
    $konfig = Join-Path $Pfade.Arbeit 'fabric-stress.cfg'
    $proTest = [int][Math]::Ceiling([double]$block.sekunden / @($block.tests).Count)
    Write-YcKonfig $konfig $lps @{ ycruncher = @{ sekundenProTest = $proTest; tests = @($block.tests) } } $speicher
    $argumente = 'priority:-1 colors:0 pause:-2 skip-warnings logfile:"' + $log + '" config "' + $konfig + '"'
    $prozess = Start-Konsolenprogramm $exe $argumente $Pfade.Arbeit
    if ($null -eq $prozess) { throw 'y-cruncher konnte nicht gestartet werden.' }
    Set-Bindung $prozess 0
    $jetzt = [DateTime]::Now
    $Script:FabricYcJob = @{
        prozess = $prozess; start = $jetzt; programm = 'ycruncher'; logPfad = $log; logPos = [long]0; logRest = ''
        naechsterLog = $jetzt; zeilen = 0; letzteZeilen = (New-Object System.Collections.ArrayList); test = ''; bestanden = 0
    }
}

function Format-FabricWhea($whea) {
    $art = 'Hardwarefehler'
    if ($whea.schwer -eq $true) { $art = 'schwerer Hardwarefehler' } elseif ($whea.schwer -eq $false) { $art = 'korrigierter Hardwarefehler' }
    $text = 'WHEA-Logger, Ereignis ' + $whea.id + ': ' + $art
    if ($whea.typ) { $text += (', Typ ' + $whea.typ) }
    if ($null -ne $whea.kern) { $text += (', ' + (Get-EinheitName ([int]$whea.kern))) }
    elseif ($null -ne $whea.apic) { $text += (', APIC-ID ' + $whea.apic) }
    return $text
}

# Jede WHEA-Meldung ab dem Start der Messung macht die Einstellung instabil.
function Add-FabricWhea($whea) {
    $st = $Script:FabricStress
    if ($null -eq $st) { return }
    $st.whea++
    $text = Format-FabricWhea $whea
    $zeit = [string]$whea.zeit
    if (-not $zeit) { $zeit = Get-Zeitstempel }
    if ($st.wheaListe.Count -lt 10) { [void]$st.wheaListe.Add(@{ zeit = $zeit; text = $text; typ = $whea.typ }) }
    $st.wheaFehler = $true
    Write-Ereignis 'warnung' ('NGU und D2D: ' + $text) $whea.kern
}

function Update-FabricWhea {
    $st = $Script:FabricStress
    if ($null -eq $st) { return }
    foreach ($whea in @(Get-NeueWhea @{ start = $st.wheaSeit })) { Add-FabricWhea $whea }
}

function Stop-FabricBlock {
    if ($Script:FabricYcJob) { Stop-JobProzess $Script:FabricYcJob; $Script:FabricYcJob = $null }
    $st = $Script:FabricStress
    if ($Script:RamJob -and $st -and $Script:Ram -and [string]$Script:Ram.id -eq [string]$st.ramId) { Stop-RamTest }
}

function Step-FabricStress {
    $st = $Script:FabricStress
    if ($null -eq $st) { Complete-FabricStress 'stoerung' 'Der Stresstest hat seinen Stand verloren.'; return }
    $jetzt = [DateTime]::Now
    $m = $Script:IntelMess
    if ($m) {
        if ($null -ne $m.paket -and [double]$m.paket -gt $st.tempMax) { $st.tempMax = [double]$m.paket }
        if ($null -ne $m.leistung -and [double]$m.leistung -gt $st.leistungMax) { $st.leistungMax = [double]$m.leistung }
    }
    $block = (Get-FabricBloecke)[[int]$st.block - 1]
    $istRam = (@($block.tests).Count -eq 0)
    # Im RAM-Block liest der RAM-Test die WHEA-Meldungen und reicht sie weiter.
    if (-not $istRam -and ($jetzt - $st.wheaUm).TotalSeconds -ge 5) {
        $st.wheaUm = $jetzt
        Update-FabricWhea
    }
    if (($jetzt - $st.merkerUm).TotalSeconds -ge 10) { $st.merkerUm = $jetzt; Write-FabricMerker }
    if ($st.wheaFehler) {
        Stop-FabricBlock
        Complete-FabricStress 'whea' ([string]$st.wheaListe[0].text)
        return
    }
    $grenze = [int]$Script:Einst.grenzen.temperatur
    if ($grenze -gt 0 -and $m -and $null -ne $m.paket -and [double]$m.paket -ge $grenze) {
        Stop-FabricBlock
        Complete-FabricStress 'abgebrochen' ('Die Temperaturgrenze von ' + $grenze + ' °C ist erreicht.')
        return
    }
    if ($istRam) {
        if ($null -ne $Script:RamJob) { return }
        $ram = $Script:Ram
        if ($null -eq $ram -or [string]$ram.id -ne [string]$st.ramId) { Complete-FabricStress 'stoerung' 'Das Ergebnis des RAM-Tests fehlt.'; return }
        switch ([string]$ram.status) {
            'bestanden'   { Complete-FabricBlock }
            'fehler'      {
                $erster = $null
                $fehler = 1
                $text = 'Verfälschte Daten gefunden'
                if ($ram.stand) {
                    if ([long]$ram.stand.fehler -gt 0) { $fehler = [long]$ram.stand.fehler }
                    if ($ram.stand.ersterFehler) { $erster = $ram.stand.ersterFehler; $text = 'Erster Fehler in ' + (Get-RamSchrittText $erster) }
                }
                Complete-FabricStress 'datenfehler' $text @{ ersterFehler = $erster; fehler = $fehler }
            }
            'abgebrochen' { Complete-FabricStress 'abgebrochen' '' }
            default       { Complete-FabricStress 'stoerung' ([string]$ram.meldung) }
        }
        return
    }
    $job = $Script:FabricYcJob
    if ($null -eq $job) { Complete-FabricStress 'stoerung' 'y-cruncher läuft nicht.'; return }
    if ($st.stopp) {
        Stop-JobProzess $job
        $Script:FabricYcJob = $null
        Complete-FabricStress 'abgebrochen' ''
        return
    }
    if ($jetzt -ge $job.naechsterLog) {
        $job.naechsterLog = $jetzt.AddMilliseconds(900)
        $zeile = Read-JobZeilen $job
        if ($zeile) {
            Stop-JobProzess $job
            $Script:FabricYcJob = $null
            Complete-FabricStress 'rechenfehler' $zeile
            return
        }
    }
    $beendet = $true
    try { $beendet = $job.prozess.HasExited } catch { }
    if ($beendet) {
        Start-Sleep -Milliseconds 300
        $zeile = Read-JobZeilen $job
        if (-not $zeile -and $job.logRest -and (Test-Fehlerzeile 'ycruncher' ([string]$job.logRest))) { $zeile = ([string]$job.logRest).Trim() }
        $code = $null
        try { $code = $job.prozess.ExitCode } catch { }
        $sekunden = ($jetzt - $job.start).TotalSeconds
        try { $job.prozess.Dispose() } catch { }
        $Script:FabricYcJob = $null
        if ($zeile) { Complete-FabricStress 'rechenfehler' $zeile; return }
        if ($sekunden -lt 20 -and $job.zeilen -eq 0) { Complete-FabricStress 'stoerung' ('y-cruncher hat sich sofort beendet (Exitcode ' + $code + '). Bitte die Komponenten prüfen.'); return }
        Complete-FabricStress 'programmabsturz' ('y-cruncher wurde unerwartet beendet (Exitcode ' + $code + ').') @{ fehler = 1 }
        return
    }
    if (($jetzt - $st.blockBeginn).TotalSeconds -ge [int]$block.sekunden) {
        Stop-JobProzess $job
        $Script:FabricYcJob = $null
        Complete-FabricBlock
    }
}

function Complete-FabricBlock {
    $fabric = $Script:Fabric
    $st = $Script:FabricStress
    $block = (Get-FabricBloecke)[[int]$st.block - 1]
    # Meldungen aus den letzten Sekunden des Blocks noch mitnehmen.
    if (@($block.tests).Count -gt 0) { Update-FabricWhea }
    if ($st.wheaFehler) { Complete-FabricStress 'whea' ([string]$st.wheaListe[0].text); return }
    $st.bestanden++
    $text = [string]$block.kurz + ' bestanden'
    if (@($block.tests).Count -eq 0) { $text = 'RAM-Test ohne Fehler' }
    Write-Ereignis 'ok' ('NGU und D2D: Zyklus ' + $st.zyklus + ', ' + $text + '.')
    if ([int]$st.block -ge 3 -and [int]$st.zyklus -ge [int]$fabric.zyklen) { Complete-FabricStress 'stabil' ''; return }
    if ([int]$st.block -ge 3) { $st.zyklus++; $st.block = 1 } else { $st.block++ }
    try { Start-FabricBlock } catch { Complete-FabricStress 'stoerung' $_.Exception.Message }
}

function Complete-FabricStress([string]$ergebnis, [string]$meldung, $zusatz = $null) {
    $fabric = $Script:Fabric
    $st = $Script:FabricStress
    if ($null -eq $st) {
        $st = @{ beginn = [DateTime]::Now; zyklus = 1; block = 1; bestanden = 0; whea = 0; wheaListe = (New-Object System.Collections.ArrayList); tempMax = 0.0; leistungMax = 0.0; speicherGB = $null }
    }
    $block = (Get-FabricBloecke)[[int]$st.block - 1]
    $lp = $null
    if ($ergebnis -eq 'rechenfehler' -and $meldung -match '(?i)core\D{0,12}(\d+)') { $lp = [int]$Matches[1] }
    $fehler = 0
    if ($ergebnis -eq 'rechenfehler') { $fehler = 1 }
    if ($zusatz -and $null -ne $zusatz.fehler) { $fehler = [long]$zusatz.fehler }
    $stabil = @{
        ergebnis = $ergebnis; stufe = $fabric.stufe; minuten = [int]$fabric.minuten; zyklen = [int]$fabric.zyklen
        zyklus = [int]$st.zyklus; block = [int]$st.block; blockName = [string]$block.name; blockKurz = [string]$block.kurz
        sekunden = [Math]::Round(([DateTime]::Now - $st.beginn).TotalSeconds, 1); bestanden = [int]$st.bestanden; fehler = $fehler
        meldung = $meldung; lp = $lp; lpName = $null; whea = [int]$st.whea; wheaListe = @($st.wheaListe.ToArray())
        tempMax = [Math]::Round([double]$st.tempMax, 0); leistungMax = [Math]::Round([double]$st.leistungMax, 0)
        speicherGB = $st.speicherGB; ersterFehler = $null
    }
    if ($null -ne $lp) { $stabil.lpName = Get-LpName $lp }
    if ($zusatz -and $zusatz.ersterFehler) { $stabil.ersterFehler = $zusatz.ersterFehler }
    $fabric.stabil = $stabil
    Remove-Item -LiteralPath $Pfade.FabricLauf -Force -ErrorAction SilentlyContinue
    Save-FabricEintrag
}

# Merkdatei für die Absturzerkennung: Liegt sie beim nächsten Start noch da, endete der Stresstest nicht regulär.
function Write-FabricMerker {
    $fabric = $Script:Fabric
    $st = $Script:FabricStress
    if ($null -eq $fabric -or $null -eq $st) { return }
    $block = (Get-FabricBloecke)[[int]$st.block - 1]
    try {
        Write-Json $Pfade.FabricLauf @{
            id = $fabric.id; zeit = $fabric.zeit; boot = $fabric.boot; eingabe = $fabric.eingabe; ramTakt = $fabric.ramTakt; ergebnis = $fabric.ergebnis
            stufe = $fabric.stufe; minuten = $fabric.minuten; zyklen = $fabric.zyklen; zyklus = $st.zyklus; block = $st.block
            blockName = $block.name; blockKurz = $block.kurz; beginn = (Format-Zeit $st.beginn)
            sekunden = [Math]::Round(([DateTime]::Now - $st.beginn).TotalSeconds, 0); bestanden = $st.bestanden; whea = $st.whea; herz = Get-Zeitstempel
        }
    } catch { }
}

function Add-FabricEintrag($eintrag) {
    $daten = Read-Json $Pfade.Fabric
    $liste = New-Object System.Collections.ArrayList
    if ($daten -and $daten.eintraege) { foreach ($alt in @($daten.eintraege)) { if ($null -ne $alt) { [void]$liste.Add($alt) } } }
    [void]$liste.Add($eintrag)
    while ($liste.Count -gt 200) { $liste.RemoveAt(0) }
    Write-Json $Pfade.Fabric @{ eintraege = $liste.ToArray() }
    $Script:FabricVersion++
}

# Beim Start: Liegt noch eine Merkdatei, lief beim Beenden ein Stresstest. Nach einem Neustart mit protokolliertem
# Absturz gilt die Einstellung als instabil, sonst als abgebrochen.
function Restore-FabricNachStart {
    $m = Read-Json $Pfade.FabricLauf
    if ($null -eq $m) { return }
    Remove-Item -LiteralPath $Pfade.FabricLauf -Force -ErrorAction SilentlyContinue
    if ($null -eq $m.eingabe) { return }
    # Zeitangaben bleiben Text im Format von Get-Zeitstempel.
    foreach ($name in @('zeit', 'boot', 'herz', 'beginn')) { if ($m[$name] -is [DateTime]) { $m[$name] = Format-Zeit $m[$name] } }
    $herz = ConvertFrom-Zeitstempel $m.herz
    $beginn = ConvertFrom-Zeitstempel $m.beginn
    if ($null -eq $beginn) { $beginn = $herz }
    $bootzeit = $null
    try { $bootzeit = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime } catch { }
    $ergebnis = 'abgebrochen'
    $meldung = 'CoreStep wurde während des Stresstests beendet.'
    if ($bootzeit -and $herz -and $bootzeit -gt $herz) {
        $info = @{ unerwartet = $false; text = '' }
        if ($beginn) { $info = Get-AbsturzInfo $beginn }
        if ($info.unerwartet) { $ergebnis = 'absturz'; $meldung = [string]$info.text }
        else { $meldung = 'Windows wurde während des Stresstests neu gestartet, ein Absturz ist nicht protokolliert.' }
    }
    $stabil = @{
        ergebnis = $ergebnis; stufe = $m.stufe; minuten = [int]$m.minuten; zyklen = [int]$m.zyklen; zyklus = [int]$m.zyklus; block = [int]$m.block
        blockName = [string]$m.blockName; blockKurz = [string]$m.blockKurz; sekunden = [double]$m.sekunden; bestanden = [int]$m.bestanden; fehler = 0
        meldung = $meldung; lp = $null; lpName = $null; whea = [int]$m.whea; wheaListe = @(); tempMax = $null; leistungMax = $null
        speicherGB = $null; ersterFehler = $null; absturzUm = [string]$m.herz
    }
    Add-FabricEintrag @{
        id = [string]$m.id; zeit = [string]$m.zeit; boot = [string]$m.boot; cpu = $Cpu.name; eingabe = $m.eingabe; ramTakt = $m.ramTakt
        ergebnis = $m.ergebnis; stabil = $stabil; absturzGesehen = ($ergebnis -ne 'absturz')
    }
    if ($ergebnis -eq 'absturz') {
        Write-Ereignis 'fehler' ('NGU und D2D: Absturz während des Stresstests mit ' + (Format-FabricEingabe $m.eingabe) + ', in Zyklus ' + $m.zyklus + ' bei ' + $m.blockName + ' nach ' + (Format-Ms ([double]$m.sekunden)) + '. Die Einstellung gilt als instabil.')
    } else {
        Write-Ereignis 'warnung' ('NGU und D2D: ' + $meldung + ' Der Stresstest mit ' + (Format-FabricEingabe $m.eingabe) + ' gilt als abgebrochen.')
    }
}

function Save-FabricEintrag {
    $fabric = $Script:Fabric
    Add-FabricEintrag @{
        id = $fabric.id; zeit = $fabric.zeit; boot = $fabric.boot; cpu = $Cpu.name
        eingabe = $fabric.eingabe; ramTakt = $fabric.ramTakt; ergebnis = $fabric.ergebnis; stabil = $fabric.stabil
    }
    $fabric.status = 'fertig'
    $s = $fabric.stabil
    if ($null -eq $s) { Write-Ereignis 'ok' 'NGU und D2D: Ergebnis gespeichert.'; return }
    $stelle = 'Zyklus ' + $s.zyklus + ', ' + $s.blockKurz + ', nach ' + (Format-Ms ([double]$s.sekunden))
    switch ([string]$s.ergebnis) {
        'stabil'          { Write-Ereignis 'ok' ('NGU und D2D: Stresstest bestanden, ' + $s.minuten + ' Minuten ohne Fehler.') }
        'rechenfehler'    { Write-Ereignis 'fehler' ('NGU und D2D: Rechenfehler in ' + $s.blockName + ' (' + $stelle + '): ' + $s.meldung) }
        'datenfehler'     { Write-Ereignis 'fehler' ('NGU und D2D: Verfälschte Daten im RAM-Test (' + $stelle + '). ' + $s.meldung + '.') }
        'whea'            { Write-Ereignis 'fehler' ('NGU und D2D: WHEA-Meldung während des Stresstests (' + $stelle + '). Die Einstellung gilt als instabil.') }
        'programmabsturz' { Write-Ereignis 'fehler' ('NGU und D2D: ' + $s.meldung + ' (' + $stelle + ')') }
        'abgebrochen'     {
            $text = 'NGU und D2D: Stresstest abgebrochen nach ' + (Format-Ms ([double]$s.sekunden)) + '.'
            if ($s.meldung) { $text += (' ' + $s.meldung) }
            Write-Ereignis 'warnung' $text
        }
        default           { Write-Ereignis 'fehler' ('NGU und D2D: Störung im Stresstest: ' + $s.meldung) }
    }
}

function Stop-FabricMessung {
    if (-not (Test-FabricAktiv)) { return }
    if ($Script:Fabric.status -eq 'stress') {
        if ($Script:FabricStress) { $Script:FabricStress.stopp = $true }
        Stop-FabricBlock
        if ($null -eq $Script:RamJob -and $null -eq $Script:FabricYcJob) { Complete-FabricStress 'abgebrochen' '' }
        return
    }
    $job = $Script:FabricJob
    if ($null -eq $job -or $job.stoppUm) { return }
    $job.stoppUm = [DateTime]::Now
    try {
        [System.IO.File]::WriteAllText(($job.statusPfad + '.stopp'), '')
    } catch {
        Stop-JobProzess $job
        Complete-FabricMessteil
    }
}

# Mit diesen Werten startete Windows nicht: Eintrag ohne Messung.
function Add-FabricBootetNicht($anfrage) {
    if (Test-FabricAktiv) { throw 'Bitte zuerst die laufende Messung beenden.' }
    $eingabe = Get-FabricEingabe $anfrage
    $jetzt = [DateTime]::Now
    Add-FabricEintrag @{
        id = $jetzt.ToString('yyyyMMdd-HHmmss'); zeit = Get-Zeitstempel; boot = (Get-BootZeit); cpu = $Cpu.name; eingabe = $eingabe
        ramTakt = $null; ergebnis = $null; stabil = @{ ergebnis = 'bootet-nicht'; meldung = 'von Hand eingetragen' }
    }
    Write-Ereignis 'warnung' ('NGU und D2D: ' + (Format-FabricEingabe $eingabe) + ' als „bootet nicht“ eingetragen.')
}

function Set-FabricAbsturzGesehen([string]$id) {
    $daten = Read-Json $Pfade.Fabric
    if ($null -eq $daten -or $null -eq $daten.eintraege) { return }
    $liste = @($daten.eintraege | Where-Object { $null -ne $_ })
    foreach ($eintrag in $liste) { if ([string]$eintrag.id -eq $id) { $eintrag.absturzGesehen = $true } }
    Write-Json $Pfade.Fabric @{ eintraege = $liste }
    $Script:FabricVersion++
}

function Get-FabricVerlauf {
    $daten = Read-Json $Pfade.Fabric
    $eintraege = @()
    if ($daten -and $daten.eintraege) { $eintraege = @($daten.eintraege | Where-Object { $null -ne $_ }) }
    return @{ eintraege = $eintraege; boot = (Get-BootZeit); ramTakt = (Get-RamTakt); bios = $Script:FabricBios }
}

function Remove-FabricEintrag([string]$id) {
    $daten = Read-Json $Pfade.Fabric
    if ($null -eq $daten -or $null -eq $daten.eintraege) { return }
    $rest = @($daten.eintraege | Where-Object { $null -ne $_ -and [string]$_.id -ne $id })
    Write-Json $Pfade.Fabric @{ eintraege = $rest }
    $Script:FabricVersion++
}

# Stand für die Oberfläche, ohne Zeitobjekte.
function Get-FabricInfo {
    $f = $Script:Fabric
    if ($null -eq $f) { return $null }
    $info = @{
        id = $f.id; zeit = $f.zeit; status = $f.status; eingabe = $f.eingabe; ramTakt = $f.ramTakt
        stufe = $f.stufe; zyklen = $f.zyklen; minuten = $f.minuten
        stand = $f.stand; ergebnis = $f.ergebnis; stabil = $f.stabil; meldung = $f.meldung
        stoppt = ($null -ne $Script:FabricJob -and $null -ne $Script:FabricJob.stoppUm); stress = $null
    }
    $st = $Script:FabricStress
    if ($st -and $f.status -eq 'stress') {
        $block = (Get-FabricBloecke)[[int]$st.block - 1]
        $jetzt = [DateTime]::Now
        $blockSekunden = ($jetzt - $st.blockBeginn).TotalSeconds
        $blockDauer = [double]$block.sekunden
        $istRam = (@($block.tests).Count -eq 0)
        $speicherGB = $st.speicherGB
        $ram = $Script:Ram
        if ($istRam -and $ram -and [string]$ram.id -eq [string]$st.ramId -and $ram.stand) {
            if ([double]$ram.stand.gesamtSekunden -gt 0) { $blockSekunden = [double]$ram.stand.sekunden; $blockDauer = [double]$ram.stand.gesamtSekunden }
            if ($ram.stand.mbImTest) { $speicherGB = [Math]::Round([double]$ram.stand.mbImTest / 1024, 1) }
        }
        $info.stress = @{
            zyklus = $st.zyklus; block = $st.block; blockName = $block.name; blockKurz = $block.kurz; ram = $istRam
            blockSekunden = [Math]::Round([Math]::Min($blockSekunden, $blockDauer), 0); blockDauer = [Math]::Round($blockDauer, 0)
            sekunden = [Math]::Round(($jetzt - $st.beginn).TotalSeconds, 0); gesamtSekunden = [int]$f.zyklen * 900
            bestanden = $st.bestanden; whea = $st.whea; wheaListe = @($st.wheaListe.ToArray())
            tempMax = [Math]::Round([double]$st.tempMax, 0); leistungMax = [Math]::Round([double]$st.leistungMax, 0)
            speicherGB = $speicherGB; stoppt = [bool]$st.stopp
        }
    }
    return $info
}

# ============================================================== Komponenten

$Script:KompTeile =@{ 'y-cruncher' = 'y-cruncher'; 'p95' = 'Prime95'; 'zenstates' = 'ZenStates-Core'; 'apicid' = 'APICID' }

# Ohne $teil werden alle Komponenten geladen, mit $teil nur diese eine (Knopf in der Zeile der Einrichtung).
function Start-KomponentenInstallation([string]$quelle, [string]$teil) {
    if ($Script:KompProzess) { throw 'Die Installation läuft bereits.' }
    if (($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') -or ($Script:Bench -and $Script:Bench.status -eq 'laeuft') -or $Script:RamJob -or (Test-FabricAktiv)) { throw 'Bitte zuerst den laufenden Test beenden.' }
    if (-not (Test-Path -LiteralPath $Pfade.Installer)) { throw 'Komponenten.ps1 fehlt im Programmordner.' }
    if ($teil -and -not $Script:KompTeile.ContainsKey($teil)) { throw ('Unbekannte Komponente: ' + $teil) }
    $argumente = '-NoProfile -ExecutionPolicy Bypass -File "' + $Pfade.Installer + '" -Ziel "' + $Pfade.Komponenten + '" -StatusDatei "' + $Pfade.KompStatus + '"'
    if ($teil) { $argumente += (' -Nur ' + $teil) }
    if (-not [string]::IsNullOrWhiteSpace($quelle)) {
        $ordner = $quelle.Trim().Trim('"')
        if (-not (Test-Path -LiteralPath $ordner -PathType Container)) { throw ('Ordner nicht gefunden: ' + $ordner) }
        $argumente += (' -Quelle "' + $ordner.TrimEnd('\') + '"')
    }
    if ($teil) {
        Start-Hilfsprozess $argumente 'komponenten' ($Script:KompTeile[$teil] + ' wird geladen …') $teil
        Write-Ereignis 'info' ($Script:KompTeile[$teil] + ' wird geladen.')
    } else {
        Start-Hilfsprozess $argumente 'komponenten' 'Installation wird gestartet …'
        Write-Ereignis 'info' 'Komponenten werden geladen.'
    }
}

# Wie ZenTimings: Den offiziellen PawnIO-Installer laden und starten (läuft als Administrator, ohne eigenes Fenster).
function Start-PawnIoInstallation {
    if ($Script:KompProzess) { throw 'Es läuft bereits eine Installation.' }
    if (($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') -or ($Script:Bench -and $Script:Bench.status -eq 'laeuft') -or $Script:RamJob -or (Test-FabricAktiv)) { throw 'Bitte zuerst den laufenden Test beenden.' }
    if (-not (Test-Path -LiteralPath $Pfade.Installer)) { throw 'Komponenten.ps1 fehlt im Programmordner.' }
    if (Test-PawnIo) { throw 'PawnIO ist bereits installiert.' }
    $argumente = '-NoProfile -ExecutionPolicy Bypass -File "' + $Pfade.Installer + '" -Aufgabe PawnIO -StatusDatei "' + $Pfade.KompStatus + '"'
    Start-Hilfsprozess $argumente 'pawnio' 'PawnIO wird installiert …'
    Write-Ereignis 'info' 'PawnIO wird installiert.'
}

function Start-Hilfsprozess([string]$argumente, [string]$art, [string]$text, [string]$teil = '') {
    Remove-Item -LiteralPath $Pfade.KompStatus -Force -ErrorAction SilentlyContinue
    $psi = New-Object System.Diagnostics.ProcessStartInfo('powershell.exe', $argumente)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $Script:KompProzess = [System.Diagnostics.Process]::Start($psi)
    $Script:KompArt = $art
    $Script:KompTeil = $teil
    $Script:KompStatus = @{ status = 'laeuft'; text = $text; prozent = 0; art = $art; teil = $teil }
}

function Update-KomponentenStatus {
    if ($null -eq $Script:KompProzess) { return }
    $status = Read-Json $Pfade.KompStatus
    if ($status) { $Script:KompStatus = $status; $Script:KompStatus.art = $Script:KompArt; $Script:KompStatus.teil = $Script:KompTeil }
    if (-not $Script:KompProzess.HasExited) { return }
    $status = Read-Json $Pfade.KompStatus
    if ($status) { $Script:KompStatus = $status; $Script:KompStatus.art = $Script:KompArt; $Script:KompStatus.teil = $Script:KompTeil }
    if ($Script:KompStatus.status -eq 'laeuft') {
        $Script:KompStatus = @{ status = 'fehler'; text = ('Der Installer wurde unerwartet beendet (Exitcode ' + $Script:KompProzess.ExitCode + ').'); prozent = 0; art = $Script:KompArt; teil = $Script:KompTeil }
    }
    try { $Script:KompProzess.Dispose() } catch { }
    $Script:KompProzess = $null
    Update-Voraussetzungen -Erzwingen
    if ($Script:KompArt -eq 'komponenten') { Get-ApicZuordnung }
    if ($Script:KompStatus.status -eq 'fertig') {
        Write-Ereignis 'ok' ([string]$Script:KompStatus.text)
        if ($Cpu.intel) { Update-IntelStatus; Update-FabricBios } else { Update-CoCache }
    } else {
        $bereich = 'Komponenten: '
        if ($Script:KompArt -eq 'pawnio') { $bereich = 'PawnIO: ' }
        Write-Ereignis 'fehler' ($bereich + [string]$Script:KompStatus.text)
    }
}

# ============================================================== Status für die Oberfläche

function Get-ZahlAusAbfrage($abfrage, [string]$name) {
    $zahl = 0
    if ($abfrage -and [int]::TryParse([string]$abfrage[$name], [ref]$zahl)) { return $zahl }
    return -1
}

function Get-Status($abfrage) {
    $laufVersionClient = Get-ZahlAusAbfrage $abfrage 'lv'
    $ereignisClient = Get-ZahlAusAbfrage $abfrage 'ev'
    $einstClient = Get-ZahlAusAbfrage $abfrage 'es'
    Update-Voraussetzungen

    $laufKurz = $null
    $lauf = $Script:Lauf
    if ($lauf) {
        $aktive = @($lauf.kerne | Where-Object { $_.aktiv }).Count
        $fertige = @($lauf.kerne | Where-Object { $_.aktiv -and $_.fertig }).Count
        $laufKurz = @{
            id = $lauf.id; modus = $lauf.modus; status = $lauf.status; phase = $lauf.phase
            gestartet = $lauf.gestartet; beendet = $lauf.beendet; meldung = $lauf.meldung
            zyklus = $lauf.zyklus; pos = $lauf.pos; anzahl = @($lauf.reihenfolge).Count
            fehlerfreieZyklen = $lauf.fehlerfreieZyklen; aktuell = $lauf.aktuell
            aktiveKerne = $aktive; fertigeKerne = $fertige; programm = $lauf.einstellungen.programm
            laufzeit = (Get-Laufzeit $lauf.einstellungen)
            fortsetzbar = (Test-AbbruchFortsetzbar); blockName = $null; tests = 0; volllast = $lauf.volllast
            nurVolllast = [bool]$lauf.nurVolllast
        }
        if ($lauf.bloecke) { $laufKurz.blockName = [string]@($lauf.bloecke)[[int]$lauf.block].name }
        foreach ($kd in @($lauf.kerne)) { $laufKurz.tests = [int]$laufKurz.tests + [int]$kd.tests }
    }

    $jobInfo = $null
    if ($Script:Job) {
        $job = $Script:Job
        $jobInfo = @{
            kern = $job.kern; lps = $job.lps; test = $job.test; bestanden = $job.bestanden; programm = $job.programm
            sekunden = [int]([DateTime]::Now - $job.start).TotalSeconds; dauer = $job.dauer
            zeilen = @($job.letzteZeilen.ToArray() | Select-Object -Last 4)
            tempMax = [double]$job.tempMax; lastwechsel = $null; runden = $job.runden; kompilate = $job.kompilate
        }
        if ($job.lastwechsel) { try { $jobInfo.lastwechsel = [int][Lastwechsel]::Wechsel } catch { } }
    }

    $benchInfo = $null
    if ($Script:Bench) {
        $bench = $Script:Bench
        $benchSekunden = 0
        if ($Script:BenchJob) { $benchSekunden = [int]([DateTime]::Now - $Script:BenchJob.start).TotalSeconds }
        $benchInfo = @{
            id = $bench.id; zeit = $bench.zeit; typ = $bench.typ; groesse = $bench.groesse; binary = $bench.binary; status = $bench.status
            aktuellerKern = $bench.aktuellerKern; erledigt = $bench.ergebnisse.Count; gesamt = $bench.gesamt; co = $bench.co; takt = $bench.takt
            ergebnisse = @($bench.ergebnisse.ToArray()); sekunden = $benchSekunden
        }
    }

    $ramInfo = $null
    if ($Script:Ram) {
        $ram = $Script:Ram
        $ramInfo = @{
            id = $ram.id; zeit = $ram.zeit; status = $ram.status; zyklen = $ram.zyklen; minuten = $ram.minuten; anhalten = $ram.anhalten
            einstellung = $ram.einstellung; stand = $ram.stand; whea = $ram.whea; meldung = $ram.meldung
            stoppt = ($null -ne $Script:RamJob -and $null -ne $Script:RamJob.stoppUm)
        }
    }

    $fabricInfo = Get-FabricInfo

    $fortsetzenIn = $null
    if ($Script:FortsetzenUm) { $fortsetzenIn = [int][Math]::Max(0, [Math]::Ceiling(($Script:FortsetzenUm - [DateTime]::Now).TotalSeconds)) }

    $aktiveEinst = @($Script:Einst.kerne).Count
    if ($aktiveEinst -eq 0) { $aktiveEinst = [int]$Cpu.einheitenAnzahl }
    if ($Cpu.intel -and @($Cpu.einheiten).Count -gt 0) {
        # Intel: In E-Gruppen wird jeder Kern einzeln geprüft; die Schätzung zählt die Kerne.
        $auswahl = @($Script:Einst.kerne)
        if ($auswahl.Count -eq 0) { $auswahl = @(0..([int]$Cpu.einheitenAnzahl - 1)) }
        $aktiveEinst = 0
        foreach ($i in $auswahl) { $aktiveEinst += @($Cpu.einheiten[[int]$i].kerne).Count }
    }

    $intelInfo = $null
    if ($Cpu.intel) {
        $geladen = ($Script:NativeOk -and [IntelSteuerung]::Bereit)
        $werk = $null
        if ($Script:Intel.werk) { $werk = @{ takt = $Script:Intel.werk.takt; pl1 = $Script:Intel.werk.pl1; pl2 = $Script:Intel.werk.pl2 } }
        $grundtakt = 0; $tjmax = 0
        if ($geladen) { $grundtakt = [IntelSteuerung]::Grundtakt; $tjmax = [IntelSteuerung]::TjMax }
        $intelInfo = @{
            geladen = $geladen; fehler = $Script:Intel.fehler; mailbox = $Script:Intel.mailbox; mailboxText = $Script:Intel.mailboxText
            vbs = $Script:Intel.vbs; speicherintegritaet = $Script:Intel.speicherintegritaet
            grundtakt = $grundtakt; tjmax = $tjmax; werk = $werk
            takt = $Script:TaktCache; kurven = $Script:Intel.kurven; aufschlag = (Get-AufschlagMv); mess = $Script:IntelMess
        }
    }

    # Für die Schätzung im Modus Prüfen: übertaktete Einheiten nach demselben Maßstab wie beim Start eines Laufs.
    $uebertaktet = $null
    try {
        $bewertung = $null
        if ($Cpu.intel) { if ($Script:TaktCache -and $null -ne $Script:TaktCache.takt) { $bewertung = Get-IntelUebertaktet $Script:TaktCache.takt } }
        elseif ($Script:CoCache -and $null -ne $Script:CoCache.werte) { $bewertung = Get-AmdUebertaktet $Script:CoCache.werte }
        if ($bewertung) { $uebertaktet = @($bewertung.flags) }
    } catch { }

    $profilListe = @()
    $profilAuto = ''
    if ($Script:ProfilDaten) {
        $profilListe = @($Script:ProfilDaten.profile.ToArray())
        $profilAuto = [string]$Script:ProfilDaten.automatik.name
    }

    $antwort = @{
        version = $Script:Version; port = $Script:PortAktiv; daten = $Pfade.Daten; log = $Script:LogDatei; fern = $Script:Fern
        cpu = $Cpu; vor = $Script:Vor; apicQuelle = $Script:ApicQuelle
        komp = $Script:KompStatus; co = $Script:CoCache; live = $Script:Live
        smu = $Script:Smu; pbo = @{ aktuell = $Script:Pbo; start = $Script:PboStart }; rang = $Script:Rang
        profile = @{ liste = $profilListe; automatik = $profilAuto }
        einstVersion = $Script:EinstVersion; laufVersion = $Script:LaufVersion; benchVersion = $Script:BenchVersion; ramVersion = $Script:RamVersion
        fabricVersion = $Script:FabricVersion
        schaetzung = @{ proTest = (Get-Laufzeit $Script:Einst); kerne = $aktiveEinst }
        uebertaktet = $uebertaktet; spezifikation = $Script:Spez
        fortsetzenIn = $fortsetzenIn
        lauf = $laufKurz; job = $jobInfo; bench = $benchInfo; ram = $ramInfo; intel = $intelInfo; fabric = $fabricInfo
        ereignisse = @($Script:Ereignisse.ToArray() | Where-Object { [int]$_.id -gt $ereignisClient } | Select-Object -Last 200)
        letzteEreignisId = $Script:EreignisId
    }
    if ($einstClient -ne $Script:EinstVersion) { $antwort.einst = $Script:Einst }
    if ($lauf -and $laufVersionClient -ne $Script:LaufVersion) {
        $antwort.laufDetail = @{
            kerne = $lauf.kerne; startwerte = $lauf.startwerte; originalwerte = $lauf.originalwerte; endwerte = $lauf.endwerte
            reihenfolge = $lauf.reihenfolge; einstellungen = $lauf.einstellungen
        }
    }
    return $antwort
}

# ============================================================== HTTP

function Send-Antwort($antwort, [int]$code, [string]$typ, [byte[]]$bytes) {
    try {
        $antwort.StatusCode = $code
        $antwort.ContentType = $typ
        $antwort.AddHeader('Cache-Control', 'no-store')
        $antwort.AddHeader('X-Content-Type-Options', 'nosniff')
        $antwort.ContentLength64 = $bytes.Length
        if ($bytes.Length -gt 0) { $antwort.OutputStream.Write($bytes, 0, $bytes.Length) }
    } catch {
    } finally {
        try { $antwort.OutputStream.Close() } catch { }
        try { $antwort.Close() } catch { }
    }
}

function Send-Json($antwort, [int]$code, $objekt) {
    $json = ConvertTo-Json -InputObject $objekt -Depth 12 -Compress
    Send-Antwort $antwort $code 'application/json; charset=utf-8' ($Script:Utf8OhneBom.GetBytes($json))
}

function Send-Text($antwort, [int]$code, [string]$text) {
    Send-Antwort $antwort $code 'text/plain; charset=utf-8' ($Script:Utf8OhneBom.GetBytes($text))
}

# Daten für die Startanimation: Name, Version und je Kern der höchste Takt in GHz. Intel: Takt je Einheit (aktuell, sonst
# Werkstakt), eine E-Gruppe zählt mit jedem ihrer Kerne. AMD: Boost-Grenze, nach der Rangfolge der Kerne abgestuft.
# Ohne lesbaren Takt bleiben die Werte leer, dann zeigt die Animation keine Zahl.
function Get-StartDaten {
    $daten = @{ marke = [string]$Cpu.marke; version = $Script:Version; intel = [bool]$Cpu.intel; kerne = [int]$Cpu.kerne; threads = [int]$Cpu.threads; gruppen = @() }
    try {
        $gruppen = @()
        if ($Cpu.intel) {
            $einheiten = @($Cpu.einheiten)
            $takt = @($Script:TaktCache.takt)
            if ($takt.Count -ne $einheiten.Count -and $Script:Intel.werk) { $takt = @($Script:Intel.werk.takt) }
            $p = @()
            for ($i = 0; $i -lt $einheiten.Count; $i++) {
                $ghz = $null
                if ($i -lt $takt.Count -and [int]$takt[$i] -gt 0) { $ghz = [Math]::Round([int]$takt[$i] / 10.0, 2) }
                if ($einheiten[$i].art -eq 'P') { $p += , $ghz; continue }
                $liste = @()
                foreach ($lp in @($einheiten[$i].lps)) { $liste += , $ghz }
                $gruppen += @{ name = [string]$einheiten[$i].kurz; breit = $false; ghz = $liste }
            }
            if ($p.Count -gt 0) { $gruppen = @(@{ name = 'P-Kerne'; breit = $true; ghz = $p }) + $gruppen }
        } else {
            $fmax = $null
            if ($Script:Pbo -and [int]$Script:Pbo.fmax -gt 0) { $fmax = [int]$Script:Pbo.fmax }
            $rang = @()
            if ($Script:Rang -and $Script:Rang.wert) { $rang = @($Script:Rang.wert) }
            $besterRang = 0
            if ($rang.Count -gt 0) { $besterRang = [int](($rang | Measure-Object -Maximum).Maximum) }
            $proCcd = [Math]::Max(1, [int]$Cpu.kerneProCcd)
            $ccds = [Math]::Max(1, [int]$Cpu.ccds)
            for ($c = 0; $c -lt $ccds; $c++) {
                $liste = @()
                for ($k = $c * $proCcd; $k -lt [Math]::Min([int]$Cpu.kerne, ($c + 1) * $proCcd); $k++) {
                    $ghz = $null
                    if ($fmax) {
                        $wert = $fmax / 1000.0
                        if ($besterRang -gt 0 -and $k -lt $rang.Count) { $wert = $wert * [int]$rang[$k] / $besterRang }
                        $ghz = [Math]::Round($wert, 2)
                    }
                    $liste += , $ghz
                }
                $name = 'CCD ' + $c
                if ($ccds -eq 1) { $name = 'Kerne' }
                $gruppen += @{ name = $name; breit = $true; ghz = $liste }
            }
        }
        $daten.gruppen = $gruppen
    } catch { }
    return $daten
}

function Send-Ui($antwort) {
    if (-not (Test-Path -LiteralPath $Pfade.Ui)) { Send-Text $antwort 500 'ui\index.html fehlt.'; return }
    $html = [System.IO.File]::ReadAllText($Pfade.Ui, [System.Text.Encoding]::UTF8)
    $html = $html.Replace('__ZENSTEP_TOKEN__', $Script:Token)
    # Startanimation: Daten als JSON in einem eigenen Skriptblock; „<“ maskiert, damit der Block nicht vorzeitig endet.
    $start = '{}'
    try { $start = (ConvertTo-Json -InputObject (Get-StartDaten) -Depth 6 -Compress).Replace('<', '\u003c') } catch { }
    $html = $html.Replace('__ZENSTEP_START__', $start)
    $antwort.AddHeader('Content-Security-Policy', "default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'")
    Send-Antwort $antwort 200 'text/html; charset=utf-8' ($Script:Utf8OhneBom.GetBytes($html))
}

# Nur diese beiden Schriftdateien werden ausgeliefert, ohne Token wie die Seite selbst.
$Script:Schriften = @{ '/fonts/archivo.woff2' = 'archivo.woff2'; '/fonts/jetbrains-mono.woff2' = 'jetbrains-mono.woff2' }

function Send-Schrift($antwort, [string]$name) {
    $datei = Join-Path $Pfade.Schriften $name
    if (-not (Test-Path -LiteralPath $datei)) { Send-Text $antwort 404 'Nicht gefunden.'; return }
    Send-Antwort $antwort 200 'font/woff2' ([System.IO.File]::ReadAllBytes($datei))
}

# ============================================================== Fernanzeige im Heimnetz
# Nur zum Ansehen, etwa auf dem Fernseher oder Handy: eine eigene Seite (ui\fern.html) und ein schmaler Status ohne jede
# Steuerung, auf einem eigenen Port für alle Adressen dieses Rechners. Die Firewall-Regel lässt nur Geräte aus dem
# eigenen Subnetz und nur in privaten Netzwerken zu. Oberfläche und Steuerung bleiben auf 127.0.0.1.

$Script:Fern = @{ aktiv = $false; port = 0; fehler = ''; adressen = @(); oeffentlich = @() }
$Script:FernRegel = 'ZenStep-Fernanzeige'

# Adressen zum Eintippen (Netzwerke mit Gateway) und Netzwerke, die Windows als öffentlich einstuft.
function Update-FernAdressen {
    $f = $Script:Fern
    $adressen = @()
    $oeffentlich = @()
    try {
        foreach ($konf in @(Get-NetIPConfiguration -ErrorAction Stop | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' })) {
            foreach ($ip in @($konf.IPv4Address)) {
                if ($ip.IPAddress -and $ip.IPAddress -notlike '169.254.*') { $adressen += ('http://' + $ip.IPAddress + ':' + $f.port + '/') }
            }
            if ($konf.NetProfile -and [string]$konf.NetProfile.NetworkCategory -eq 'Public') { $oeffentlich += [string]$konf.NetProfile.Name }
        }
    } catch { }
    $f.adressen = $adressen
    $f.oeffentlich = $oeffentlich
}

# Schaltet die Fernanzeige nach den Einstellungen ein, aus oder auf einen anderen Port. Fehler landen im Status, nicht als Ausnahme.
function Update-Fernanzeige {
    if (-not $Script:Listener) { return }
    $soll = [bool]$Script:Einst.fern.aktiv
    $port = [int]$Script:Einst.fern.port
    $f = $Script:Fern
    if ($f.aktiv -and (-not $soll -or $f.port -ne $port)) {
        try { [void]$Script:Listener.Prefixes.Remove('http://+:' + $f.port + '/') } catch { }
        $f.aktiv = $false
        $f.port = 0
        if (-not $soll) { Write-Ereignis 'info' 'Fernanzeige im Heimnetz ausgeschaltet.' }
    }
    if (-not $soll) {
        try { Remove-NetFirewallRule -Name $Script:FernRegel -ErrorAction SilentlyContinue } catch { }
        $f.fehler = ''
        $f.adressen = @()
        $f.oeffentlich = @()
        return
    }
    if ($f.aktiv) { Update-FernAdressen; return }
    $f.fehler = ''
    try {
        $Script:Listener.Prefixes.Add('http://+:' + $port + '/')
    } catch {
        $f.fehler = 'Port ' + $port + ' lässt sich nicht öffnen (' + (Get-Grundmeldung $_) + '). Bitte einen anderen Port wählen.'
        Write-Ereignis 'warnung' ('Fernanzeige: ' + $f.fehler)
        return
    }
    $f.aktiv = $true
    $f.port = $port
    try {
        Remove-NetFirewallRule -Name $Script:FernRegel -ErrorAction SilentlyContinue
        $null = New-NetFirewallRule -Name $Script:FernRegel -DisplayName ([string]$Cpu.marke + ' Fernanzeige') -Description 'Nur zum Ansehen des Fortschritts im Heimnetz, ohne Steuerung.' -Direction Inbound -Action Allow -Protocol TCP -LocalPort $port -RemoteAddress LocalSubnet -Profile Private -ErrorAction Stop
    } catch {
        $f.fehler = 'Die Firewall-Regel ließ sich nicht anlegen (' + (Get-Grundmeldung $_) + '). Andere Geräte erreichen die Anzeige dann nicht.'
    }
    Update-FernAdressen
    $text = 'Fernanzeige im Heimnetz an'
    if (@($f.adressen).Count -gt 0) { $text += ': ' + (@($f.adressen) -join ', ') }
    Write-Ereignis 'ok' $text
    if ($f.fehler) { Write-Ereignis 'warnung' ('Fernanzeige: ' + $f.fehler) }
}

# Fortschritt eines Laufs in Prozent, geschätzt aus Suche, Endprüfung und Zyklen; $null bei Prüfen ohne Ende.
function Get-LaufFortschritt($lauf) {
    if ([string]$lauf.status -eq 'fertig') { return 100 }
    $einst = $lauf.einstellungen
    $innen = [Math]::Min(1.0, [double]$lauf.pos / [Math]::Max(1, @($lauf.reihenfolge).Count))
    $zyklen = [int]$einst.automatik.validierungsZyklen
    # Volllastprüfung (Ausloten und Prüfen): die letzten 10 %, nach der Zeit ihres laufenden Durchgangs.
    if ([string]$lauf.phase -eq 'volllast') {
        if ($lauf.volllast -and $lauf.volllast.ende) { return 99 }
        $anteil = 0.0
        $job = $Script:Job
        if ($job -and [string]$job.art -eq 'volllast' -and [int]$job.dauer -gt 0) { $anteil = [Math]::Max(0.0, [Math]::Min(1.0, ([DateTime]::Now - $job.start).TotalSeconds / [double]$job.dauer)) }
        # Ohne Einzeltests ist die Volllastprüfung der ganze Lauf.
        if ($lauf.nurVolllast) { return [int][Math]::Min(99, [Math]::Floor(100 * $anteil)) }
        return [int][Math]::Min(99, [Math]::Floor(90 + 10 * $anteil))
    }
    if ([string]$lauf.modus -eq 'pruefen') {
        $soll = [int]$einst.pruefen.zyklen
        if ($soll -le 0) { return $null }
        $faktor = 100.0
        if (Test-VolllastVorgesehen $lauf) { $faktor = 90.0 }
        # Intel: erst die P-Kerne, dann die E-Gruppen, jeder Block mit seinen Zyklen und nach seiner Größe gewichtet.
        if ($lauf.bloecke) { $bloecke = @($lauf.bloecke); $aktuell = [int]$lauf.block } else { $bloecke = @(@{ einheiten = @($lauf.reihenfolge) }); $aktuell = 0 }
        $gesamt = 0
        $erledigt = 0.0
        for ($b = 0; $b -lt $bloecke.Count; $b++) {
            $n = @($bloecke[$b].einheiten).Count
            $gesamt += $n
            if ($b -lt $aktuell) { $erledigt += $n }
            elseif ($b -eq $aktuell) { $erledigt += $n * [Math]::Min(1.0, (([int]$lauf.zyklus - 1) + $innen) / $soll) }
        }
        if ($gesamt -le 0) { return 0 }
        return [int][Math]::Min(99, [Math]::Floor($faktor * $erledigt / $gesamt))
    }
    if ([string]$lauf.modus -eq 'absichern') {
        return [int][Math]::Min(99, [Math]::Floor(100 * ([int]$lauf.fehlerfreieZyklen + $innen) / [Math]::Max(1, $zyklen)))
    }
    # Ausloten: je Block die Suche und die Endprüfung (Zyklen), die Blöcke nach ihrer Größe gewichtet. In der Suche zählt
    # eine fertige Einheit ganz, eine offene nach dem Weg ihres stabilen Werts vom Start zur Untergrenze (höchstens 80 %).
    # Mit Volllastprüfung zählen die Blöcke 90 %, die Volllastprüfung die übrigen 10 % (siehe oben).
    $faktor = 100.0
    if (Test-VolllastVorgesehen $lauf) { $faktor = 90.0 }
    $anteilSuche = 1.0
    if ($zyklen -gt 0) { $anteilSuche = 0.85 }
    $untere = [int]$einst.automatik.untereGrenze
    if ($lauf.bloecke) { $bloecke = @($lauf.bloecke); $aktuell = [int]$lauf.block } else { $bloecke = @(@{ einheiten = @($lauf.reihenfolge) }); $aktuell = 0 }
    $gesamt = 0
    $erledigt = 0.0
    for ($b = 0; $b -lt $bloecke.Count; $b++) {
        $einheiten = @(@($bloecke[$b].einheiten) | ForEach-Object { [int]$_ } | Where-Object { $lauf.kerne[$_].aktiv })
        $n = $einheiten.Count
        $gesamt += $n
        if ($b -lt $aktuell) { $erledigt += $n; continue }
        if ($b -gt $aktuell -or $n -eq 0) { continue }
        if ([string]$lauf.phase -eq 'suche') {
            foreach ($u in $einheiten) {
                $kd = $lauf.kerne[$u]
                if ($kd.fertig) { $erledigt += $anteilSuche; continue }
                $spanne = [int]$kd.start - $untere
                if ($spanne -gt 0 -and $null -ne $kd.stabil) { $erledigt += $anteilSuche * 0.8 * [Math]::Max(0.0, [Math]::Min(1.0, ([int]$kd.start - [int]$kd.stabil) / [double]$spanne)) }
            }
        } else {
            $erledigt += $n * ($anteilSuche + (1 - $anteilSuche) * [Math]::Min(1.0, (([int]$lauf.zyklus - 1) + $innen) / [Math]::Max(1, $zyklen)))
        }
    }
    if ($gesamt -le 0) { return 0 }
    return [int][Math]::Min(99, [Math]::Floor($faktor * $erledigt / $gesamt))
}

# Je Einheit: Name, Gruppe, Zustand (laeuft, fertig, unter, fehler, offen, aus), angezeigter Wert und Balkenhöhe 0 bis 1.
# Die Zustände folgen der Kern-Karte der Oberfläche.
function Get-FernEinheiten($lauf) {
    $anzahl = [int]$Cpu.einheitenAnzahl
    $werk = $null
    if ($Cpu.intel -and $Script:Intel.werk) { $werk = @($Script:Intel.werk.takt) }
    $jetzt = @()
    if ($Cpu.intel) {
        if ($werk -and @($Script:TaktCache.takt).Count -eq $anzahl) { $jetzt = @(for ($k = 0; $k -lt $anzahl; $k++) { [int]$werk[$k] - [int]$Script:TaktCache.takt[$k] }) }
    } elseif ($Script:CoCache.werte) { $jetzt = @($Script:CoCache.werte) }
    $liste = @()
    for ($k = 0; $k -lt $anzahl; $k++) {
        $kd = $null
        if ($lauf -and $k -lt @($lauf.kerne).Count) { $kd = $lauf.kerne[$k] }
        $zustand = 'offen'
        $wert = $null
        if ($k -lt $jetzt.Count) { $wert = $jetzt[$k] }
        if ($null -eq $kd) { $zustand = 'aus' }
        elseif (-not $kd.aktiv) { $zustand = 'aus'; $wert = $kd.start }
        elseif ([string]$lauf.modus -eq 'ausloten' -and ([string]$lauf.phase -eq 'suche' -or [string]$lauf.status -eq 'fertig')) {
            if ($kd.instabil) { $zustand = 'unter'; $wert = $kd.wert; if ($null -ne $kd.ergebnis) { $wert = $kd.ergebnis } }
            elseif ($kd.fertig) {
                $wert = $kd.stabil
                if ($null -ne $kd.ergebnis) { $wert = $kd.ergebnis }
                if ($null -ne $kd.stabil -and [int]$kd.stabil -gt 0) { $zustand = 'unter' } else { $zustand = 'fertig' }
            } else {
                $wert = $kd.start
                if ($null -ne $kd.stabil) { $wert = $kd.stabil }
            }
        } else {
            if ([string]$lauf.modus -ne 'pruefen') {
                $wert = $kd.wert
                if (($kd.fertig -or [string]$lauf.phase -eq 'validierung') -and $null -ne $kd.ergebnis) { $wert = $kd.ergebnis }
            }
            $verlauf = @($kd.verlauf)
            $letzter = $null
            if ($verlauf.Count -gt 0) { $letzter = $verlauf[$verlauf.Count - 1] }
            if ($kd.instabil) { $zustand = 'unter' }
            elseif ($letzter -and -not $letzter.ok) { $zustand = 'fehler' }
            elseif ([string]$lauf.status -eq 'fertig' -or $kd.fertig) { $zustand = 'fertig' }
        }
        if ($lauf -and [string]$lauf.status -eq 'laeuft' -and $lauf.aktuell) {
            if ($lauf.aktuell.alle) { $zustand = 'laeuft' }
            elseif ($null -ne $lauf.aktuell.kern -and [int]$lauf.aktuell.kern -eq $k) {
                $zustand = 'laeuft'
                if ([string]$lauf.modus -ne 'pruefen') { $wert = $lauf.aktuell.wert }
            }
        }
        $eintrag = @{ name = [string]$k; gruppe = 'Kerne'; art = 'K'; zustand = $zustand; wert = $wert; anzeige = (Format-Wert $wert $k); teile = @(); hoehe = 0 }
        if ($Cpu.intel) {
            $e = $Cpu.einheiten[$k]
            $eintrag.name = [string]$e.kurz
            $eintrag.art = [string]$e.art
            if ($e.art -eq 'P') { $eintrag.gruppe = 'P-Kerne' } else { $eintrag.gruppe = 'E-Gruppen' }
            if ($kd -and $e.art -ne 'P') { $eintrag.teile = @(@($kd.teile) | ForEach-Object { [string]$_.zustand }) }
        } elseif ([int]$Cpu.ccds -gt 1) {
            $eintrag.gruppe = 'CCD ' + [int][Math]::Floor($k / [Math]::Max(1, [int]$Cpu.kerneProCcd))
        }
        $liste += $eintrag
    }
    # Balkenhöhe: Intel nach dem Takt (Multiplikator), AMD nach der Größe des negativen CO-Werts.
    if ($Cpu.intel -and $werk) {
        $takte = @(for ($k = 0; $k -lt $anzahl; $k++) { $w = 0; if ($null -ne $liste[$k].wert) { $w = [int]$liste[$k].wert }; [int]$werk[$k] - $w })
        $unten = ([int]($werk | Measure-Object -Minimum).Minimum) - 4
        $oben = [Math]::Max([int]($takte | Measure-Object -Maximum).Maximum, [int]($werk | Measure-Object -Maximum).Maximum + 2)
        for ($k = 0; $k -lt $anzahl; $k++) { $liste[$k].hoehe = [Math]::Round([Math]::Max(0.04, [Math]::Min(1.0, ($takte[$k] - $unten) / [double][Math]::Max(1, $oben - $unten))), 3) }
    } elseif (-not $Cpu.intel) {
        $groesste = 30
        foreach ($eintrag in $liste) { if ($null -ne $eintrag.wert) { $groesste = [Math]::Max($groesste, [Math]::Abs([int]$eintrag.wert)) } }
        foreach ($eintrag in $liste) {
            $v = 0
            if ($null -ne $eintrag.wert) { $v = -[int]$eintrag.wert }
            $eintrag.hoehe = [Math]::Round(0.08 + 0.92 * [Math]::Max(0.0, [Math]::Min(1.0, $v / [double]$groesste)), 3)
        }
    }
    return , $liste
}

# Schmaler Status für die Fernanzeige: nur Lesen, keine Steuerung, kein Token.
function Get-FernStatus {
    $lauf = $Script:Lauf
    $s = @{ marke = [string]$Cpu.marke; version = $Script:Version; cpu = [string]$Cpu.name; intel = [bool]$Cpu.intel; lauf = $null; test = $null; live = $null; ereignisse = @() }
    if ($lauf) {
        $aktiv = @($lauf.kerne | Where-Object { $_.aktiv }).Count
        $fertig = @($lauf.kerne | Where-Object { $_.aktiv -and $_.fertig }).Count
        $tests = 0
        foreach ($kd in @($lauf.kerne)) { $tests += [int]$kd.tests }
        $dauer = $null
        try {
            $ende = [DateTime]::Now
            if ($lauf.beendet) { $ende = [DateTime]::Parse([string]$lauf.beendet, $Script:Invariant) }
            $dauer = [int][Math]::Max(0, ($ende - [DateTime]::Parse([string]$lauf.gestartet, $Script:Invariant)).TotalSeconds)
        } catch { }
        $zyklen = [int]$lauf.einstellungen.automatik.validierungsZyklen
        if ([string]$lauf.modus -eq 'pruefen') { $zyklen = [int]$lauf.einstellungen.pruefen.zyklen }
        $fortsetzenIn = $null
        if ($Script:FortsetzenUm) { $fortsetzenIn = [int][Math]::Max(0, [Math]::Ceiling(($Script:FortsetzenUm - [DateTime]::Now).TotalSeconds)) }
        $s.lauf = @{
            modus = [string]$lauf.modus; status = [string]$lauf.status; phase = [string]$lauf.phase; meldung = [string]$lauf.meldung
            aktiv = $aktiv; fertig = $fertig; tests = $tests; dauer = $dauer; fortschritt = (Get-LaufFortschritt $lauf)
            zyklus = [int]$lauf.zyklus; zyklen = $zyklen; fehlerfreieZyklen = [int]$lauf.fehlerfreieZyklen
            blockName = $null; programm = [string]$lauf.einstellungen.programm; fortsetzenIn = $fortsetzenIn
            nurVolllast = [bool]$lauf.nurVolllast
        }
        if ($lauf.bloecke) { $s.lauf.blockName = [string]@($lauf.bloecke)[[int]$lauf.block].name }
        $s.lauf.durchgang = $null
        if ($lauf.volllast) { $s.lauf.durchgang = [int]$lauf.volllast.durchgang }
    }
    $s.einheiten = Get-FernEinheiten $lauf
    if ($Script:Job -and $lauf -and [string]$Script:Job.art -eq 'volllast') {
        $job = $Script:Job
        $takt = $null
        if ($Script:Live -and $Script:Live.taktLp) {
            $summe = 0
            $zahl = 0
            foreach ($lp in @($job.lps)) { $t = [int]$Script:Live.taktLp[[int]$lp]; if ($t -gt 0) { $summe += $t; $zahl++ } }
            if ($zahl -gt 0) { $takt = [int][Math]::Round($summe / $zahl) }
        }
        $s.test = @{
            einheit = 'Alle Kerne gleichzeitig'; kern = $null; anzeige = ''; programm = [string]$job.programm; name = [string]$job.test
            sekunden = [int]([DateTime]::Now - $job.start).TotalSeconds; dauer = $job.dauer; takt = $takt
        }
    } elseif ($Script:Job -and $lauf) {
        $job = $Script:Job
        $wert = $null
        if ($lauf.aktuell) { $wert = $lauf.aktuell.wert }
        $takt = $null
        if ($Script:Live -and $Script:Live.takt -and [int]$job.kern -lt @($Script:Live.takt).Count) { $takt = $Script:Live.takt[[int]$job.kern] }
        $s.test = @{
            einheit = (Get-EinheitName ([int]$job.kern)); kern = [int]$job.kern; anzeige = (Format-Wert $wert ([int]$job.kern))
            programm = [string]$job.programm; name = [string]$job.test; sekunden = [int]([DateTime]::Now - $job.start).TotalSeconds; dauer = $job.dauer; takt = $takt
        }
    }
    $live = @{ temp = $null; leistung = $null }
    if ($Cpu.intel) {
        $m = $Script:IntelMess
        if ($m -and -not $m.fehler) { $live.temp = $m.paket; $live.leistung = $m.leistung }
    } else {
        $m = $Script:Smu
        if ($m -and -not $m.fehler) { $live.temp = $m.tctl; $live.leistung = $m.ppt }
    }
    $s.live = $live
    $s.ereignisse = @($Script:Ereignisse.ToArray() | Select-Object -Last 5 | ForEach-Object { @{ zeit = $_.zeit; typ = $_.typ; text = $_.text } })
    return $s
}

function Send-FernUi($antwort) {
    if (-not (Test-Path -LiteralPath $Pfade.FernUi)) { Send-Text $antwort 500 'ui\fern.html fehlt.'; return }
    $html = [System.IO.File]::ReadAllText($Pfade.FernUi, [System.Text.Encoding]::UTF8)
    # Ohne frame-ancestors: Die Seite darf in eine Fernseher-App eingebettet werden.
    $antwort.AddHeader('Content-Security-Policy', "default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'")
    Send-Antwort $antwort 200 'text/html; charset=utf-8' ($Script:Utf8OhneBom.GetBytes($html))
}

# Anfragen über den Port der Fernanzeige: nur die Seite, der Status und die Schriften, nur lesend.
function Invoke-FernAnfrage($anfrage, $antwort) {
    $pfad = $anfrage.Url.AbsolutePath
    if ($anfrage.HttpMethod -ne 'GET') { Send-Text $antwort 405 'Diese Anzeige ist nur zum Ansehen.'; return }
    if ($pfad -eq '/' -or $pfad -eq '/index.html') { Send-FernUi $antwort; return }
    if ($pfad -eq '/status') {
        try { Send-Json $antwort 200 (Get-FernStatus) } catch {
            Write-LogFehler 'fehler' ('Fernanzeige: ' + $_.Exception.Message) $_
            Send-Json $antwort 500 @{ fehler = 'Status nicht lesbar.' }
        }
        return
    }
    if ($Script:Schriften.ContainsKey($pfad)) { Send-Schrift $antwort $Script:Schriften[$pfad]; return }
    if ($pfad -eq '/favicon.ico') { Send-Antwort $antwort 204 'text/plain' (New-Object byte[] 0); return }
    Send-Text $antwort 404 'Nicht gefunden.'
}

function Invoke-Anfrage($kontext) {
    $anfrage = $kontext.Request
    $antwort = $kontext.Response
    $pfad = $anfrage.Url.AbsolutePath
    # Fernanzeige: Was über ihren Port hereinkommt, bekommt nur die Ansicht, egal welcher Host-Kopf drinsteht.
    if ($Script:Fern.aktiv) {
        $lokalerPort = 0
        try { $lokalerPort = [int]$anfrage.LocalEndPoint.Port } catch { }
        if ($lokalerPort -eq [int]$Script:Fern.port) { Invoke-FernAnfrage $anfrage $antwort; return }
    }
    # http.sys nimmt auch Anfragen von außen an, wenn der Host-Kopf passt; nur dieser Rechner darf zugreifen.
    $lokal = $false
    try { $lokal = $anfrage.IsLocal } catch { }
    if (-not $lokal) { Send-Text $antwort 403 'Zugriff verweigert.'; return }
    $hostKopf = [string]$anfrage.Headers['Host']
    if ($hostKopf -notmatch ('^(127\.0\.0\.1|localhost):' + $Script:PortAktiv + '$')) { Send-Text $antwort 403 'Zugriff verweigert.'; return }
    if ($anfrage.HttpMethod -eq 'GET' -and ($pfad -eq '/' -or $pfad -eq '/index.html')) { Send-Ui $antwort; return }
    if ($pfad -eq '/favicon.ico') { Send-Antwort $antwort 204 'text/plain' (New-Object byte[] 0); return }
    if ($anfrage.HttpMethod -eq 'GET' -and $Script:Schriften.ContainsKey($pfad)) { Send-Schrift $antwort $Script:Schriften[$pfad]; return }
    if (-not $pfad.StartsWith('/api/')) { Send-Text $antwort 404 'Nicht gefunden.'; return }
    if ([string]$anfrage.Headers['X-ZenStep-Token'] -ne $Script:Token) { Send-Json $antwort 403 @{ fehler = 'Die Sitzung ist abgelaufen. Bitte die Seite neu laden.' }; return }
    $herkunft = [string]$anfrage.Headers['Origin']
    if ($herkunft -and $herkunft -notmatch ('^http://(127\.0\.0\.1|localhost):' + $Script:PortAktiv + '$')) { Send-Json $antwort 403 @{ fehler = 'Anfrage von fremder Herkunft abgelehnt.' }; return }

    try {
        $daten = @{}
        if ($anfrage.HttpMethod -eq 'POST' -and $anfrage.HasEntityBody) {
            $leser = New-Object System.IO.StreamReader($anfrage.InputStream, [System.Text.Encoding]::UTF8)
            $text = $leser.ReadToEnd()
            $leser.Dispose()
            if (-not [string]::IsNullOrWhiteSpace($text)) {
                $gelesen = ConvertTo-HT (ConvertFrom-Json -InputObject $text)
                if ($gelesen -is [hashtable]) { $daten = $gelesen }
            }
        }
        $ergebnis = @{ ok = $true }
        switch ($pfad) {
            '/api/status'               { $ergebnis = Get-Status $anfrage.QueryString }
            '/api/einstellungen'        { $null = Save-Einstellungen $daten.einstellungen; Update-Fernanzeige }
            '/api/lauf/start'           { $null = Start-Lauf ([string]$daten.modus) (ConvertTo-Bool $daten.nurVolllast $false) }
            '/api/lauf/pause'           { $null = Suspend-Lauf 'Vom Benutzer pausiert.' }
            '/api/lauf/fortsetzen'      { $null = Resume-Lauf }
            '/api/lauf/weiter'          { $null = Resume-Abbruch }
            '/api/lauf/abbrechen'       { $null = Stop-Lauf 'Vom Benutzer abgebrochen.' }
            '/api/lauf/verwerfen'       { $null = Clear-Lauf }
            '/api/co/lesen'             { $null = Update-CoCache; $ergebnis = @{ ok = $true; co = $Script:CoCache } }
            '/api/co/setzen'            { $null = Set-CoManuell $daten.werte }
            '/api/benchmark/start'      { $null = Start-Benchmark $daten }
            '/api/benchmark/abbrechen'  { $null = Stop-Benchmark }
            '/api/benchmarks'           { $ergebnis = Get-BenchmarkVerlauf }
            '/api/benchmarks/loeschen'  { $null = Remove-Benchmark ([string]$daten.id) }
            '/api/ramtest/start'        { $null = Start-RamTest $daten }
            '/api/ramtest/stopp'        { $null = Stop-RamTest }
            '/api/ramtest/verlauf'      { $ergebnis = Get-RamTestVerlauf }
            '/api/fabric/start'         { $null = Start-FabricMessung $daten }
            '/api/fabric/stopp'         { $null = Stop-FabricMessung }
            '/api/fabric/verlauf'       { $ergebnis = Get-FabricVerlauf }
            '/api/fabric/loeschen'      { $null = Remove-FabricEintrag ([string]$daten.id) }
            '/api/fabric/bootetnicht'   { $null = Add-FabricBootetNicht $daten }
            '/api/fabric/quittieren'    { $null = Set-FabricAbsturzGesehen ([string]$daten.id) }
            '/api/komponenten/laden'    { $null = Start-KomponentenInstallation ([string]$daten.quelle) ([string]$daten.teil) }
            '/api/pawnio/installieren'  { $null = Start-PawnIoInstallation }
            '/api/pbo/setzen'           { $null = Set-PboGrenzen $daten }
            '/api/pbo/zuruecksetzen'    { $null = Restore-PboStart }
            '/api/pbo/lesen'            { $null = Update-SmuMessung; $null = Update-PboGrenzen }
            '/api/profile/speichern'    { $null = Save-ProfilAktuell ([string]$daten.name) (ConvertTo-Bool $daten.co $true) (ConvertTo-Bool $daten.pbo $true) (ConvertTo-Bool $daten.aufschlag $false) }
            '/api/profile/anwenden'     { $null = Use-Profil ([string]$daten.name) }
            '/api/profile/loeschen'     { $null = Remove-Profil ([string]$daten.name) }
            '/api/profile/automatik'    { $null = Set-ProfilAutomatik ([string]$daten.name) }
            '/api/speicher'             { $ergebnis = Get-SpeicherInfo }
            '/api/voraussetzungen'      { $null = Update-Voraussetzungen -Erzwingen; $null = Get-ApicZuordnung; if ($Cpu.intel) { $null = Get-VbsStatus; $null = Update-IntelStatus; $null = Update-FabricBios } else { $null = Update-CoCache } }
            '/api/takt/lesen'           { $null = Update-TaktCache; $null = Update-IntelKurven }
            '/api/takt/setzen'          { $null = Set-TaktManuell $daten.takt }
            '/api/aufschlag/setzen'     { $null = Set-Aufschlag $daten.mv }
            '/api/pl/setzen'            { $null = Set-PlGrenzen $daten }
            '/api/pl/zuruecksetzen'     { $null = Restore-PlStart }
            '/api/pl/lesen'             { $null = Initialize-IntelMsr; $null = Update-IntelMessung }
            '/api/beenden'              { $Script:Beenden = $true }
            default                     { Send-Json $antwort 404 @{ fehler = 'Unbekannte Anfrage.' }; return }
        }
        Send-Json $antwort 200 $ergebnis
    } catch {
        $fehler = $_
        Write-LogFehler 'anfrage' ($pfad + ' abgelehnt: ' + $fehler.Exception.Message) $fehler
        Send-Json $antwort 400 @{ fehler = $fehler.Exception.Message }
    }
}

function Set-CoManuell($werte) {
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') { throw 'Während eines Laufs lassen sich die Werte nicht von Hand setzen.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Während eines Benchmarks lassen sich die Werte nicht von Hand setzen.' }
    $liste = @(@($werte) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
    Set-CoWerte $liste
    Write-Ereignis 'info' ('CO-Werte gesetzt (gültig bis zum Neustart): ' + (($liste | ForEach-Object { Format-Co $_ }) -join ', '))
}

# ============================================================== Takt der Hauptschleife

function Invoke-Takt {
    $jetzt = [DateTime]::Now
    if ($jetzt -ge $Script:NaechsteMessung) {
        $Script:NaechsteMessung = $jetzt.AddMilliseconds(1000)
        Update-Messwerte
        try { Update-KomponentenStatus } catch { }
    }
    if ($jetzt -ge $Script:NaechsteSmu) {
        $Script:NaechsteSmu = $jetzt.AddMilliseconds(2000)
        if ($Cpu.intel) { try { Update-IntelMessung } catch { } } else { try { Update-SmuMessung } catch { } }
    }
    try {
        Step-Lauf
    } catch {
        Write-Ereignis 'fehler' ('Interner Fehler im Lauf: ' + $_.Exception.Message)
        Write-LogFundort $_
        try { Suspend-Lauf 'Interner Fehler.' 'fehler' } catch { }
    }
    try {
        Step-Benchmark
    } catch {
        Write-Ereignis 'fehler' ('Interner Fehler im Benchmark: ' + $_.Exception.Message)
        Write-LogFundort $_
        try { Stop-Benchmark } catch { }
    }
    try {
        Step-RamTest
    } catch {
        Write-Ereignis 'fehler' ('Interner Fehler im RAM-Test: ' + $_.Exception.Message)
        Write-LogFundort $_
        try { if ($Script:RamJob) { $Script:RamJob.stoppUm = [DateTime]::Now; Stop-JobProzess $Script:RamJob; Complete-RamTest } } catch { $Script:RamJob = $null }
    }
    try {
        Step-FabricMessung
    } catch {
        $grund = $_.Exception.Message
        Write-Ereignis 'fehler' ('Interner Fehler bei NGU und D2D: ' + $grund)
        Write-LogFundort $_
        if ($Script:FabricJob) { try { Stop-JobProzess $Script:FabricJob } catch { }; $Script:FabricJob = $null }
        try { Stop-FabricBlock } catch { $Script:FabricYcJob = $null }
        Remove-Item -LiteralPath $Pfade.FabricLauf -Force -ErrorAction SilentlyContinue
        if ($Script:Fabric) { $Script:Fabric.status = 'stoerung'; $Script:Fabric.meldung = $grund }
        $Script:FabricStress = $null
        $Script:FabricVersion++
    }
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft' -and ([DateTime]::Now - $Script:LetzterHeartbeat).TotalSeconds -ge 15) { Save-Lauf }
    $aktiv = ($null -ne $Script:Job -or $null -ne $Script:BenchJob -or $null -ne $Script:RamJob -or $null -ne $Script:FabricJob -or $null -ne $Script:FabricYcJob)
    if ($Script:NativeOk -and $aktiv -ne $Script:WachAktiv) {
        [ZenStepNative]::WachHalten($aktiv)
        $Script:WachAktiv = $aktiv
    }
}

function Stop-Server {
    Write-Host 'Der Server wird beendet …' -ForegroundColor Yellow
    Write-Log 'ende' ($Cpu.marke + ' wird beendet.')
    try {
        $lauf = $Script:Lauf
        if ($lauf -and $lauf.status -eq 'laeuft') {
            Suspend-Lauf 'Server beendet.' 'warnung'
        } elseif ($Script:Job) {
            Stop-JobProzess $Script:Job
            $Script:Job = $null
        }
        if ($Script:BenchJob) { Stop-JobProzess $Script:BenchJob; $Script:BenchJob = $null }
        if ($Script:RamJob) {
            $Script:RamJob.stoppUm = [DateTime]::Now
            try { [System.IO.File]::WriteAllText(($Script:RamJob.statusPfad + '.stopp'), '') } catch { }
            try { [void]$Script:RamJob.prozess.WaitForExit(3000) } catch { }
            Stop-JobProzess $Script:RamJob
            Complete-RamTest
        }
        if ($Script:FabricJob) {
            try { [System.IO.File]::WriteAllText(($Script:FabricJob.statusPfad + '.stopp'), '') } catch { }
            try { [void]$Script:FabricJob.prozess.WaitForExit(3000) } catch { }
            Stop-JobProzess $Script:FabricJob
            $Script:FabricJob = $null
        }
        if ($Script:Fabric -and $Script:Fabric.status -eq 'stress') {
            try { Stop-FabricBlock } catch { }
            $Script:FabricYcJob = $null
            Complete-FabricStress 'abgebrochen' 'CoreStep wurde während des Stresstests beendet.'
        }
        Clear-Notfall
    } catch { }
    # Ohne laufendes Programm braucht niemand die Freigabe in der Firewall.
    if ($Script:Fern.aktiv) { try { Remove-NetFirewallRule -Name $Script:FernRegel -ErrorAction SilentlyContinue } catch { } }
    try { $Script:Listener.Stop(); $Script:Listener.Close() } catch { }
    if ($Script:NativeOk) {
        try { [ZenStepNative]::WachHalten($false) } catch { }
        try { [CoZugriff]::Freigeben() } catch { }
        try { [IntelSteuerung]::Freigeben() } catch { }
        try { [IntelSpeicher]::Freigeben() } catch { }
    }
    try { $Script:Mutex.ReleaseMutex() } catch { }
}

# ============================================================== Start

# Intel (CoreStep): Zugriffsstand, Werkswerte dieses Starts, Kurven und Messwerte
$Script:Intel = @{ fehler = $null; mailbox = $null; mailboxText = ''; vbs = $false; speicherintegritaet = $false; werk = $null; kurven = $null; fest = $null }
$Script:IntelMess = $null
$Script:TaktCache = @{ takt = $null; werk = $null; zeit = $null; fehler = $null }
$Script:Cpu = Get-CpuInfo
$Script:Spez = $null
try { $Script:Spez = Find-Spezifikation $Script:Cpu } catch { }
if ($Script:Spez -and $Script:Spez.generation) { $Script:Cpu.generation = [string]$Script:Spez.generation }
$logArt = 'Start'
if ($ProfilAnwenden) { $logArt = 'Profil nach der Anmeldung' } elseif ($Fortsetzen) { $logArt = 'Start zum Fortsetzen nach einem Neustart' }
Start-Log $logArt

if (-not $ProfilAnwenden) {
    try { $Host.UI.RawUI.WindowTitle = $Cpu.marke + ' v' + $Script:Version } catch { }
    if ($Script:NativeOk) {
        [ZenStepNative]::QuickEditAus()
        [ZenStepNative]::FehlerdialogeAus()
    }
    Write-Host ''
    Write-Host ('  ' + $Cpu.marke + ' v' + $Script:Version) -ForegroundColor Cyan
    Write-Host ('  Dieses Fenster offen lassen, solange ' + $Cpu.marke + ' benutzt wird.') -ForegroundColor DarkGray
    Write-Host ''
}

$Script:Token = [Guid]::NewGuid().ToString('N')
$Script:Job = $null
$Script:BenchJob = $null
$Script:Bench = $null
$Script:Lauf = $null
$Script:KompProzess = $null
$Script:KompStatus = @{ status = 'bereit'; text = ''; prozent = 0; art = ''; teil = '' }
$Script:KompArt = ''
$Script:KompTeil = ''
$Script:InpOutWaechter = $null
$Script:CoCache = @{ werte = $null; zeit = $null; fehler = $null }
$Script:CoAngewandt = $null
$Script:WheaGesehen = @{}
$Script:FortsetzenUm = $null
$Script:EinstVersion = 1
$Script:LaufVersion = 1
$Script:BenchVersion = 1
$Script:Ram = $null
$Script:RamJob = $null
$Script:RamVersion = 1
$Script:Fabric = $null
$Script:FabricJob = $null
$Script:FabricStress = $null
$Script:FabricYcJob = $null
$Script:FabricRamIntern = $false
$Script:FabricVersion = 1
$Script:FabricBios = $null
$Script:LetzterHeartbeat = [DateTime]::Now
$Script:NaechsteMessung = [DateTime]::Now
$Script:NaechsteSmu = [DateTime]::Now
$Script:WachAktiv = $false
$Script:Beenden = $false
$Script:Smu = $null
$Script:Pbo = $null
$Script:PboStart = $null
$Script:Rang = $null
$Script:ProfilDaten = $null

Write-Host ('  Prozessor: ' + $Cpu.name + ' (' + $Cpu.kerne + ' Kerne, ' + $Cpu.threads + ' Threads)') -ForegroundColor Gray
$Script:Einst = Read-Einstellungen

if ($ProfilAnwenden) {
    $Script:ApicZuKern = @{}
    if ($Cpu.intel) { Get-VbsStatus }
    try {
        Invoke-ProfilBeimAnmelden
    } catch {
        Write-ProfilErgebnis ('Profil nach der Anmeldung nicht angewendet: ' + $_.Exception.Message) 'fehler'
    }
    if ($Script:NativeOk) {
        try { [CoZugriff]::Freigeben() } catch { }
        try { [IntelSteuerung]::Freigeben() } catch { }
    }
    try { $Script:ProfilMutex.ReleaseMutex() } catch { }
    exit
}

Initialize-Zaehler
Update-Messwerte
Get-ApicZuordnung
Stop-VerwaisteProzesse
Clear-ZenOrdner
Show-InpOutErgebnis
Show-ProfilErgebnis
$null = Read-Profile
# Aufgabe aus der Zeit vor der Umbenennung (CPU-Prüfstand), damit nicht die alte Fassung nach der Anmeldung startet
try { Unregister-ScheduledTask -TaskName 'CPU-Pruefstand Fortsetzen' -TaskPath '\CPU-Pruefstand\' -Confirm:$false -ErrorAction Stop } catch { }
Update-Voraussetzungen -Erzwingen
if ($Cpu.intel) {
    Get-VbsStatus
    if ($Script:Vor.pawnio -and $Script:Vor.intelModul) { Update-IntelStatus }
    Update-FabricBios
} elseif ($Script:Vor.smu) { Update-CoCache }
Restore-LaufNachStart
if ($Cpu.intel) {
    try { Restore-FabricNachStart } catch {
        Write-Host ('NGU und D2D: Der letzte Stresstest ließ sich nicht auswerten: ' + $_.Exception.Message) -ForegroundColor Yellow
        Write-LogFehler 'warnung' ('NGU und D2D: Der letzte Stresstest ließ sich nicht auswerten: ' + $_.Exception.Message) $_
    }
}
try { Restore-RamNachStart } catch {
    Write-Host ('RAM-Test: Der letzte Lauf ließ sich nicht auswerten: ' + $_.Exception.Message) -ForegroundColor Yellow
    Write-LogFehler 'warnung' ('RAM-Test: Der letzte Lauf ließ sich nicht auswerten: ' + $_.Exception.Message) $_
}

$Script:Listener = $null
for ($versuch = 0; $versuch -lt 10; $versuch++) {
    $kandidat = $Port + $versuch
    $neuerListener = New-Object System.Net.HttpListener
    $neuerListener.Prefixes.Add('http://127.0.0.1:' + $kandidat + '/')
    $neuerListener.Prefixes.Add('http://localhost:' + $kandidat + '/')
    try {
        $neuerListener.Start()
        $Script:Listener = $neuerListener
        $Script:PortAktiv = $kandidat
        break
    } catch {
        try { $neuerListener.Close() } catch { }
    }
}
if (-not $Script:Listener) {
    Write-Host 'Es wurde kein freier Port gefunden.' -ForegroundColor Red
    Write-Log 'fehler' ('Es wurde kein freier Port gefunden (' + $Port + ' bis ' + ($Port + 9) + ').')
    Start-Sleep -Seconds 10
    exit 1
}
try { Write-Json $Pfade.Server @{ port = $Script:PortAktiv; pid = $PID } } catch { }
if ($Script:Einst.fern.aktiv) { Update-Fernanzeige }
Write-LogStand

$adresse = 'http://127.0.0.1:' + $Script:PortAktiv + '/'
Write-Host ('  Oberfläche: ' + $adresse) -ForegroundColor Green
Write-Host ''
if (-not $KeinBrowser) {
    if ($Fortsetzen) { Start-Sleep -Seconds 4 }
    Start-Process -FilePath 'explorer.exe' -ArgumentList $adresse
}

$offeneAnfrage = $Script:Listener.BeginGetContext($null, $null)
try {
    while (-not $Script:Beenden) {
        if ($offeneAnfrage.AsyncWaitHandle.WaitOne(120)) {
            $kontext = $null
            try { $kontext = $Script:Listener.EndGetContext($offeneAnfrage) } catch { }
            $offeneAnfrage = $Script:Listener.BeginGetContext($null, $null)
            if ($kontext) {
                try { $null = Invoke-Anfrage $kontext } catch {
                    Write-Host ('Anfragefehler: ' + $_.Exception.Message) -ForegroundColor Red
                    Write-LogFehler 'fehler' ('Anfragefehler: ' + $_.Exception.Message) $_
                }
            }
        }
        Invoke-Takt
    }
} finally {
    Stop-Server
}
