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
$Script:Version = '0.51.6'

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

$Script:Basis = $PSScriptRoot
# Einstellungen, Verlauf und Protokolle liegen außerhalb des Programmordners und bleiben damit da, egal wohin eine neue Version
# entpackt wird. Bis v0.51 lagen sie im Programmordner unter „daten“. Steht dort eine Datei „hier.txt“, bleibt es dabei.
$Script:AltDaten = Join-Path $Basis 'daten'
$Script:NeuDaten = [Environment]::GetFolderPath('CommonApplicationData') + '\StepOC'
$Script:DatenBleiben = Test-Path -LiteralPath (Join-Path $AltDaten 'hier.txt')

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
        $orte = @($NeuDaten, $AltDaten)
        if ($DatenBleiben) { $orte = @($AltDaten) }
        foreach ($ort in $orte) { try { $vorhandenerPort = [int]((Get-Content -LiteralPath (Join-Path $ort 'server.json') -Raw | ConvertFrom-Json).port); break } catch { } }
        Write-Host 'ZenStep läuft bereits, die Oberfläche wird geöffnet.' -ForegroundColor Yellow
        if (-not $KeinBrowser) { Start-Process -FilePath 'explorer.exe' -ArgumentList ('http://127.0.0.1:' + $vorhandenerPort + '/start') }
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

$Script:Pfade = @{}
$Pfade.Ui          = Join-Path $Basis 'ui\index.html'
$Pfade.FernUi      = Join-Path $Basis 'ui\fern.html'
$Pfade.Schriften   = Join-Path $Basis 'ui\fonts'

# Legt den Datenordner an. Schreiben dürfen dort nur Administratoren und Windows selbst, lesen alle. StepOC läuft mit
# Administratorrechten und lädt aus dem Arbeitsordner auch Programmteile: Dort darf niemand ohne diese Rechte etwas ablegen.
function Initialize-DatenOrt([string]$ort) {
    $konten = @(foreach ($sid in @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-32-545')) { New-Object System.Security.Principal.SecurityIdentifier($sid) })
    $soll = New-Object System.Security.AccessControl.DirectorySecurity
    $soll.SetOwner($konten[1])
    $soll.SetAccessRuleProtection($true, $false)
    for ($i = 0; $i -lt 3; $i++) {
        $recht = 'FullControl'
        if ($i -eq 2) { $recht = 'ReadAndExecute' }
        $soll.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($konten[$i], $recht, 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    if (-not [System.IO.Directory]::Exists($ort)) { [void][System.IO.Directory]::CreateDirectory($ort, $soll); return }
    if (([System.IO.File]::GetAttributes($ort) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Er ist nur eine Verknüpfung auf einen anderen Ordner.' }
    $erlaubt = @($konten[0].Value, $konten[1].Value)
    $ist = [System.IO.Directory]::GetAccessControl($ort)
    $offen = (-not $ist.AreAccessRulesProtected -or $erlaubt -notcontains $ist.GetOwner([System.Security.Principal.SecurityIdentifier]).Value)
    foreach ($r in $ist.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
        # 0x1200A9: lesen und ausführen
        if ([string]$r.AccessControlType -eq 'Allow' -and $erlaubt -notcontains $r.IdentityReference.Value -and ([int]$r.FileSystemRights -band (-bnot 0x1200A9)) -ne 0) { $offen = $true }
    }
    if (-not $offen) { return }
    [System.IO.Directory]::SetAccessControl($ort, $soll)
    # Bis eben konnte auch jemand ohne Administratorrechte hineinschreiben. Aus dem alten Arbeitsordner wird deshalb nichts geladen.
    $arbeit = Join-Path $ort 'arbeit'
    if ([System.IO.Directory]::Exists($arbeit)) { [System.IO.Directory]::Move($arbeit, $arbeit + '-' + [DateTime]::Now.ToString('yyyyMMdd-HHmmss')) }
}

$Script:DatenHinweis = ''
$Pfade.Daten       = $AltDaten
if (-not $DatenBleiben) {
    try { Initialize-DatenOrt $NeuDaten; $Pfade.Daten = $NeuDaten }
    catch { $Script:DatenHinweis = 'Der Ordner ' + $NeuDaten + ' lässt sich nicht nutzen: ' + $_.Exception.GetBaseException().Message + ' Einstellungen, Verlauf und Protokolle liegen deshalb im Programmordner.' }
}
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
$Pfade.SmbusModul  = Join-Path $Pfade.Werkzeuge 'SmbusI801.bin'
$Pfade.LpcModul    = Join-Path $Pfade.Werkzeuge 'LpcIO.bin'
$Pfade.IntelWerk   = Join-Path $Pfade.Daten 'intel-werk.json'
$Pfade.IntelHoechst = Join-Path $Pfade.Daten 'intel-hoechsttakt.json'
$Pfade.IntelRegler = Join-Path $Pfade.Daten 'intel-spannung.json'
$Pfade.MessungExe  = Join-Path $Pfade.Werkzeuge 'ZenStep-Speichermessung.exe'
$Pfade.Fabric      = Join-Path $Pfade.Daten 'fabric.json'
$Pfade.FabricLauf  = Join-Path $Pfade.Daten 'fabric-lauf.json'
$Pfade.DiagnoseExe = Join-Path $Pfade.Werkzeuge 'ZenStep-Diagnose.exe'
$Pfade.Diagnosen   = Join-Path $Pfade.Daten 'diagnose.json'
$Pfade.DiagnoseLauf = Join-Path $Pfade.Daten 'diagnose-lauf.json'
$Pfade.KernExe     = Join-Path $Pfade.Werkzeuge 'ZenStep-Kernmessung.exe'
$Pfade.Kernmessungen = Join-Path $Pfade.Daten 'kernmessung.json'
$Pfade.KernLauf    = Join-Path $Pfade.Daten 'kernmessung-lauf.json'
$Pfade.Fehlschlaege = Join-Path $Pfade.Daten 'fehlschlaege.json'
$Pfade.Neustart    = Join-Path $Pfade.Daten 'neustart.json'
$Pfade.Laufbuch    = Join-Path $Pfade.Daten 'laufbuch.json'
$Pfade.LaufbuchOffen = Join-Path $Pfade.Daten 'laufbuch-offen.json'
$Pfade.Reserve     = Join-Path $Pfade.Daten 'reserve.json'
$Pfade.Herkunft    = Join-Path $Pfade.Daten 'herkunft.json'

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
using System.Globalization;
using System.Security.AccessControl;
using System.Security.Principal;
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
    public static string Ladetext = "";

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
        // Beim Laden schreibt die Bibliothek ins Fenster: eine Liste wie „Subkey: DSDT“ und den Fehler ihres eigenen Auffrischens, das
        // ZenStep nicht nutzt. Beides fällt weg, alles andere kommt ins Protokoll.
        TextWriter fenster = Console.Out;
        StringWriter zeilen = new StringWriter();
        try
        {
            Console.SetOut(zeilen);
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
        finally
        {
            Console.SetOut(fenster);
            List<string> rest = new List<string>();
            foreach (string zeile in zeilen.ToString().Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                if (!zeile.StartsWith("Subkey: ", StringComparison.Ordinal) && !zeile.StartsWith("Error occurred while reading table", StringComparison.Ordinal)) rest.Add(zeile);
            }
            Ladetext = string.Join("; ", rest.ToArray());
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

    // Register S5_RESET_STATUS im Chipsatz (FCH::PM + 0xC0), nur lesend: warum der PC zuletzt neu startete. Beschrieben von AMD
    // für den Linux-Kern. -1, wenn es sich nicht lesen lässt.
    public static long Neustartregister()
    {
        const uint ADRESSE = 0xFED80300 + 0xC0;
        lock (sperre)
        {
            if (cpu == null) return -1;
            try
            {
                object io = Mitglied(cpu, "io");
                if (io == null) return -1;
                object[] angaben = new object[] { new UIntPtr(ADRESSE), (uint)0 };
                object antwort = null;
                Delegate zeiger = Mitglied(io, "GetPhysLong") as Delegate;
                if (zeiger != null) antwort = zeiger.DynamicInvoke(angaben);
                else
                {
                    MethodInfo methode = io.GetType().GetMethod("GetPhysLong", new Type[] { typeof(UIntPtr), typeof(uint).MakeByRefType() });
                    if (methode == null) return -1;
                    antwort = methode.Invoke(io, angaben);
                }
                if (!(antwort is bool) || !(bool)antwort) return -1;
                uint wert = (uint)angaben[1];
                return wert == 0xFFFFFFFF ? -1 : (long)wert;
            }
            catch
            {
                return -1;
            }
        }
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

    // Die Leistungstabelle der SMU (PPT, TDC, Takte, Spannungen) holt ZenStep selbst, in denselben drei Schritten wie ZenStates-Core:
    // in den Speicher übertragen lassen, lesen, auswerten. Die Bibliothek prüft in Fassung 1.82 beim Auffrischen erst, ob die Tabelle
    // leer ist, und wandelt dafür jeden Wert in eine Zahl ohne Vorzeichen. Steht vorn ein negativer oder ungültiger Wert, bricht das ab,
    // sie schreibt jedes Mal eine Zeile ins Fenster und liest danach nie wieder neu.
    static float[] tabelleWerte;
    public static string Tabellenstand = "";

    static bool TabelleHolen(object tabelle)
    {
        tabelleWerte = null;
        if (tabelle == null) { Tabellenstand = "für diesen Prozessor nicht vorhanden"; return false; }
        FieldInfo feld = tabelle.GetType().GetField("smu", BindingFlags.NonPublic | BindingFlags.Instance);
        object zugang = feld == null ? null : feld.GetValue(tabelle);
        MethodInfo uebertragen = zugang == null ? null : zugang.GetType().GetMethod("UpdatePmTable", Type.EmptyTypes);
        MethodInfo auslesen = zugang == null ? null : zugang.GetType().GetMethod("ReadPmTable", new Type[] { typeof(int) });
        MethodInfo auswerten = tabelle.GetType().GetMethod("ParseTable", BindingFlags.NonPublic | BindingFlags.Instance, null, new Type[] { typeof(float[]) }, null);
        object groesse = Mitglied(zugang, "PmTableSize");
        if (uebertragen == null || auslesen == null || auswerten == null || groesse == null)
        {
            // Andere Fassungen der Bibliothek kennen diesen Weg nicht oder haben den Fehler nicht mehr: dort gilt ihr eigener.
            object status = Versuchen("RefreshPowerTable");
            tabelleWerte = Mitglied(tabelle, "Table") as float[];
            Tabellenstand = TabellenText(tabelleWerte, status == null ? "keine Antwort" : status.ToString());
            return status != null && status.ToString() == "OK";
        }
        int bytes = Convert.ToInt32(groesse);
        object adresse = Mitglied(tabelle, "DramBaseAddress");
        if (bytes < 4 || (adresse != null && Convert.ToInt64(adresse) == 0)) { Tabellenstand = "Die SMU nannte keinen Ort dafür."; return false; }
        for (int versuch = 0; versuch < 3; versuch++)
        {
            if (versuch > 0) Thread.Sleep(20);
            float[] neu = new float[bytes / 4];
            string mangel;
            try
            {
                uebertragen.Invoke(zugang, null);
                long[] roh = auslesen.Invoke(zugang, new object[] { (bytes + 7) / 8 }) as long[];
                if (roh != null) Buffer.BlockCopy(roh, 0, neu, 0, Math.Min(neu.Length * 4, roh.Length * 8));
                auswerten.Invoke(tabelle, new object[] { neu });
                mangel = TabellenMangel(tabelle, neu);
            }
            catch (Exception ex)
            {
                Exception grund = ex is TargetInvocationException && ex.InnerException != null ? ex.InnerException : ex;
                mangel = grund.Message;
                // Ein anderes Programm hält den Zugang. Gleich noch einmal zu warten hilft nicht, die nächste Messung kommt ohnehin.
                if (grund is TimeoutException) versuch = 3;
            }
            Tabellenstand = TabellenText(neu, mangel);
            if (mangel == null) { tabelleWerte = neu; return true; }
        }
        // Nichts Unglaubhaftes stehen lassen
        try { auswerten.Invoke(tabelle, new object[] { new float[bytes / 4] }); } catch { }
        return false;
    }

    // Eine frisch übertragene Tabelle nennt sinnvolle Takte. Alles andere ist ein alter oder unlesbarer Speicherinhalt.
    static string TabellenMangel(object tabelle, float[] werte)
    {
        bool leer = true;
        foreach (float w in werte) if (w != 0f) { leer = false; break; }
        if (leer) return "leer";
        foreach (string name in new string[] { "FCLK", "UCLK", "MCLK" })
        {
            double d = Convert.ToDouble(Mitglied(tabelle, name));
            if (double.IsNaN(d) || d < 0 || d > 10000 || (d > 0 && d < 1)) return name + " unglaubhaft";
        }
        return null;
    }

    static string TabellenText(float[] werte, string mangel)
    {
        string version = "";
        try { version = "Version 0x" + Convert.ToUInt32(Mitglied(Mitglied(cpu, "smu"), "TableVersion")).ToString("X6") + ", "; } catch { }
        StringBuilder text = new StringBuilder(version + (werte == null ? 0 : werte.Length * 4) + " Byte");
        if (!string.IsNullOrEmpty(mangel) && mangel != "OK") text.Append(", " + mangel);
        text.Append(", erste Werte:");
        for (int i = 0; werte != null && i < werte.Length && i < 12; i++) text.Append(" " + werte[i].ToString("G5", System.Globalization.CultureInfo.InvariantCulture));
        return text.ToString();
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
            object tabelle = Mitglied(cpu, "powerTable");
            werte["tabelle"] = TabelleHolen(tabelle);
            if ((bool)werte["tabelle"])
            {
                foreach (string name in tabellenWerte) werte[name] = Zahl(Mitglied(tabelle, name), 4);
                float[] t = tabelleWerte;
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
            object tabelle = Mitglied(cpu, "powerTable");
            if (TabelleHolen(tabelle))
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
        return (int)(TurboWort(lp) & 0xFF);
    }

    // MSR 0x1AD im Ganzen: je Byte die Grenze für eine weitere Zahl aktiver P-Kerne; 0 = nicht lesbar.
    public static ulong TurboWort(int lp)
    {
        lock (sperre)
        {
            if (!geladen) return 0;
            Thread.BeginThreadAffinity();
            try
            {
                ulong w;
                if (lp < 0 || lp >= 64 || IntelZugriff.Binden(lp) != lp || IntelZugriff.MsrLesen(0x1AD, out w) != 0) return 0;
                return w;
            }
            finally
            {
                IntelZugriff.Loesen();
                Thread.EndThreadAffinity();
            }
        }
    }

    static double rechenrest;

    // Kurze Last auf dem laufenden Thread. Das Ergebnis bleibt stehen, sonst dürfte der Übersetzer die Schleife streichen.
    static void Rechne(int ms)
    {
        long ende = Stopwatch.GetTimestamp() + (long)ms * Stopwatch.Frequency / 1000;
        double x = 1.5;
        while (Stopwatch.GetTimestamp() < ende)
        {
            for (int i = 0; i < 4000; i++) x = x * 0.9999 + 0.0002;
        }
        rechenrest = x;
    }

    // APERF und MPERF mit Zeitpunkt. Kam eine Unterbrechung dazwischen, passen beide nicht zusammen: dann neu lesen.
    static bool Zaehler(out ulong a, out ulong m, out long zeit)
    {
        m = 0;
        zeit = 0;
        for (int i = 0; ; i++)
        {
            long vorher = Stopwatch.GetTimestamp();
            if (IntelZugriff.MsrLesen(0xE8, out a) != 0 || IntelZugriff.MsrLesen(0xE7, out m) != 0) return false;
            zeit = Stopwatch.GetTimestamp();
            if (i >= 8 || zeit - vorher < Stopwatch.Frequency / 16000) return true;
        }
    }

    // Sechs Fenster zu 20 ms unter Last. Es zählt das zweitschnellste, damit ein einzelner Ausreißer nicht stört.
    static double[] Fenster()
    {
        double[] faktor = new double[6];
        double[] mhz = new double[6];
        ulong a, m, aVor, mVor;
        long z, zVor;
        Rechne(30);
        if (!Zaehler(out aVor, out mVor, out zVor)) return null;
        for (int i = 0; i < faktor.Length; i++)
        {
            Rechne(20);
            if (!Zaehler(out a, out m, out z)) return null;
            if (a > aVor && m > mVor) faktor[i] = (double)(a - aVor) / (double)(m - mVor) * Grundtakt;
            if (a > aVor && z > zVor) mhz[i] = (double)(a - aVor) * Stopwatch.Frequency / (double)(z - zVor) / 1000000.0;
            aVor = a;
            mVor = m;
            zVor = z;
        }
        Array.Sort(faktor);
        Array.Sort(mhz);
        double f = faktor[faktor.Length - 2];
        double t = mhz[mhz.Length - 2];
        if (f <= 0) return null;
        // Zählt MPERF auf einer Kernart nicht mit dem Grundtakt, wäre der Multiplikator zu hoch. Dann gilt der Takt nach der Uhr.
        if (t > 0 && f * 100.0 > t * 1.05) f = t / 100.0;
        return new double[] { Math.Round(f, 2), Math.Round(t) };
    }

    static double Rest(double wert)
    {
        return Math.Abs(wert - Math.Round(wert));
    }

    // Höchster Takt eines logischen Prozessors, ohne dass die Übertaktungs-Mailbox antworten muss: Er rechnet kurz allein,
    // APERF und MPERF ergeben den Multiplikator. erwartet = Multiplikator, den der Kern erreichen müsste (0 = unbekannt);
    // bleibt er darunter, bekommt er mehr Zeit zum Hochtakten. Rückgabe: { Multiplikator, MHz nach der Uhr } oder null.
    public static double[] HoechstMessen(int lp, int erwartet)
    {
        lock (sperre)
        {
            if (!geladen || Grundtakt <= 0 || lp < 0 || lp >= 64) return null;
            Thread.BeginThreadAffinity();
            try
            {
                if (IntelZugriff.Binden(lp) != lp) return null;
                double[] bestes = null;
                // Ein fester Takt ergibt fast genau eine ganze Zahl. Liegt der Wert dazwischen, hat er sich unterwegs geändert.
                for (int versuch = 0; versuch < 4; versuch++)
                {
                    double[] wert = Fenster();
                    if (wert == null) break;
                    if (bestes == null || wert[0] > bestes[0] + 0.3 || (wert[0] > bestes[0] - 0.3 && Rest(wert[0]) < Rest(bestes[0]))) bestes = wert;
                    if (Rest(bestes[0]) < 0.2 && bestes[0] > erwartet - 0.5) break;
                }
                return bestes;
            }
            finally
            {
                IntelZugriff.Loesen();
                Thread.EndThreadAffinity();
            }
        }
    }

    // Alle Einheiten nacheinander. Eine Einheit unter der schnellsten ihrer Art hat vielleicht nur langsamer hochgetaktet:
    // Sie bekommt einen zweiten Durchgang mit mehr Zeit, der höhere Wert zählt. Ab Werk liegen bis zu zwei Vorzugskerne über
    // den übrigen P-Kernen (vorzug = deren Multiplikator), dafür braucht es keinen zweiten Durchgang.
    // Rückgabe je Einheit { Multiplikator, MHz nach der Uhr, Wert des ersten Durchgangs oder 0 }; null = ließ sich nicht messen.
    public static double[][] HoechstMessenAlle(int[] lps, bool[] pKern, int[] erwartet, int vorzug)
    {
        double[][] werte = new double[lps.Length][];
        int[] takt = new int[lps.Length];
        for (int i = 0; i < lps.Length; i++)
        {
            double[] w = HoechstMessen(lps[i], erwartet[i]);
            if (w == null) return werte;
            werte[i] = new double[] { w[0], w[1], 0 };
            takt[i] = (int)Math.Round(w[0]);
        }
        foreach (bool art in new bool[] { true, false })
        {
            int spitze = 0;
            int oben = 0;
            for (int i = 0; i < lps.Length; i++)
            {
                if (pKern[i] != art || takt[i] < spitze) continue;
                if (takt[i] > spitze) oben = 0;
                spitze = takt[i];
                oben++;
            }
            bool abWerk = art && oben <= 2 && spitze <= vorzug;
            for (int i = 0; i < lps.Length; i++)
            {
                if (pKern[i] != art || takt[i] >= spitze || (abWerk && takt[i] >= erwartet[i])) continue;
                double[] w = HoechstMessen(lps[i], spitze);
                if (w == null) continue;
                double[] erster = werte[i];
                werte[i] = w[0] > erster[0] ? new double[] { w[0], w[1], erster[0] } : new double[] { erster[0], erster[1], erster[0] };
            }
        }
        return werte;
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
// Das Modul liest nur, und nur im MCHBAR-Fenster des Speichercontrollers. Die Timings stehen in Kanal 0 des ersten Controllers;
// Lage und Bitfelder laut Intel „Core Ultra 200S and 200HX Series Processors CFG & MEM Registers“.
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

    // Timings in Takten des Speichers (tCK)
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

    // VccDDQ, VccCLK und VccIOG erzeugt der Prozessor selbst. Hier steht, worauf seine Regler gerade eingestellt sind, in mV. Intel beschreibt
    // die drei Stellen nicht, sie stammen aus einer ungeprüften Angabe vom 31.12.2026. Deshalb zählen sie nur, wenn sie zu festen Werten im
    // BIOS passen (Update-ProzessorVolt). Gelesen wird wie bei den Timings, geändert nichts.
    public static Dictionary<string, object> Regler()
    {
        lock (sperre)
        {
            if (geraet == null) throw new InvalidOperationException("Das PawnIO-Modul IntelMCHBAR ist nicht geladen.");
            return ReglerAuswerten(Lesen("ioctl_read_dword", 0x4910), Lesen("ioctl_read_dword", 0x4920), Lesen("ioctl_read_dword", 0x4900));
        }
    }

    // Bit 8:0 zählt Stufen von 2,5907 mV ab der ersten, ein weiteres Bit macht daraus das Anderthalbfache: Bit 10, bei VccCLK Bit 9. In zwei
    // Logs von HWiNFO (21. und 30.12.2026) liegen alle Werte der drei auf diesen Stufen, dort sind es 3,886 mV.
    public static Dictionary<string, object> ReglerAuswerten(ulong ddq, ulong clk, ulong iog)
    {
        Dictionary<string, object> t = new Dictionary<string, object>();
        t["vccddq"] = (Bits(ddq, 8, 0) + 1) * 2.5907 * (Bits(ddq, 10, 10) == 1 ? 1.5 : 1.0);
        t["vccclk"] = (Bits(clk, 8, 0) + 1) * 2.5907 * (Bits(clk, 9, 9) == 1 ? 1.5 : 1.0);
        t["vcciog"] = (Bits(iog, 8, 0) + 1) * 2.5907 * (Bits(iog, 10, 10) == 1 ? 1.5 : 1.0);
        t["Roh"] = "4900=" + (iog & 0xFFFFFFFFUL).ToString("X8") + " 4910=" + (ddq & 0xFFFFFFFFUL).ToString("X8") + " 4920=" + (clk & 0xFFFFFFFFUL).ToString("X8");
        return t;
    }

    // Was das Board beim RAM-Training gefunden hat, nur lesend und nur soweit es im Speichercontroller steht. Vier Kanäle, zwei
    // je Controller: die RTL (ab +0x20, wie lange Lesedaten unterwegs sind, 0x19 heißt leerer Platz) und die Einstellungen der
    // RAM-Chips samt antrainierter Pegel (+0x200 bis +0x3EC). „roh“: je Register acht Zeichen. „fluechtig“: Nummern der Register,
    // die sich schon zwischen zwei Abfragen ändern und deshalb nichts über das Training sagen.
    public static Dictionary<string, object> Training()
    {
        uint[] kanaele = new uint[] { 0xE000, 0xE800, 0x1E000, 0x1E800 };
        lock (sperre)
        {
            if (geraet == null) throw new InvalidOperationException("Das PawnIO-Modul IntelMCHBAR ist nicht geladen.");
            List<string> rtl = new List<string>();
            foreach (uint kanal in kanaele)
            {
                byte[] werte = BitConverter.GetBytes(Lesen("ioctl_read_qword", kanal + 0x20));
                List<string> plaetze = new List<string>();
                foreach (byte w in werte) if (w != 0x19 && w != 0 && w != 0xFF) plaetze.Add(w.ToString());
                if (plaetze.Count > 0) rtl.Add(string.Join("/", plaetze.ToArray()));
            }
            string eins = Chips(kanaele), zwei = Chips(kanaele);
            Dictionary<string, object> t = new Dictionary<string, object>();
            t["rtl"] = string.Join(", ", rtl.ToArray());
            t["roh"] = zwei;
            t["fluechtig"] = Unterschiede(eins, zwei);
            return t;
        }
    }

    static string Chips(uint[] kanaele)
    {
        StringBuilder text = new StringBuilder();
        foreach (uint kanal in kanaele)
            for (uint i = 0x200; i < 0x3F0; i += 4) text.Append(((uint)(Lesen("ioctl_read_dword", kanal + i) & 0xFFFFFFFFUL)).ToString("X8"));
        return text.ToString();
    }

    // Nummern der Register, in denen sich zwei Abdrücke unterscheiden
    public static int[] Unterschiede(string a, string b)
    {
        List<int> stellen = new List<int>();
        int laenge = a == null || b == null ? 0 : Math.Min(a.Length, b.Length);
        for (int i = 0; i + 8 <= laenge; i += 8) if (string.CompareOrdinal(a, i, b, i, 8) != 0) stellen.Add(i / 8);
        return stellen.ToArray();
    }

    // Was auf der Seite „Timings“ noch dazugehört: Umschaltzeiten (TC_RDRD E00C, TC_RDWR E010, TC_WRRD E014, TC_WRWR E018), Power-Down
    // (TC_PWRDN E050), der Rest aus TC_PRE und TC_RFTP und die RTL aller vier Teilkanäle.
    public static Dictionary<string, object> Weitere()
    {
        lock (sperre)
        {
            if (geraet == null) throw new InvalidOperationException("Das PawnIO-Modul IntelMCHBAR ist nicht geladen.");
            ulong gs = Lesen("ioctl_read_qword", 0xE088);
            ulong[] um = new ulong[4];
            for (uint i = 0; i < 4; i++) um[i] = Lesen("ioctl_read_dword", 0xE00C + 4 * i) & 0xFFFFFFFFUL;
            Dictionary<string, object> t = WeitereAuswerten(gs, um[0], um[1], um[2], um[3], Lesen("ioctl_read_qword", 0xE050), Lesen("ioctl_read_qword", 0xE000), Lesen("ioctl_read_qword", 0xE4A0));
            List<object> rtl = new List<object>();
            foreach (uint kanal in new uint[] { 0xE000, 0xE800, 0x1E000, 0x1E800 })
            {
                List<int> plaetze = new List<int>();
                foreach (byte w in BitConverter.GetBytes(Lesen("ioctl_read_qword", kanal + 0x20))) if (w != 0x19 && w != 0 && w != 0xFF) plaetze.Add(w);
                rtl.Add(plaetze.ToArray());
            }
            t["rtl"] = rtl.ToArray();
            return t;
        }
    }

    // Je Umschaltzeit vier Werte: selbe Bankgruppe, andere Bankgruppe, anderer Rang, anderer Riegel
    public static Dictionary<string, object> WeitereAuswerten(ulong gs, ulong rdrd, ulong rdwr, ulong wrrd, ulong wrwr, ulong pwr, ulong pre, ulong rftp)
    {
        int f = Teiler(gs);
        Dictionary<string, object> t = new Dictionary<string, object>();
        t["RDRD"] = new int[] { Bits(rdrd, 6, 0) * f, Bits(rdrd, 14, 8) * f, Bits(rdrd, 23, 16) * f, Bits(rdrd, 31, 24) * f };
        t["RDWR"] = new int[] { Bits(rdwr, 7, 0) * f, Bits(rdwr, 15, 8) * f, Bits(rdwr, 23, 16) * f, Bits(rdwr, 31, 24) * f };
        t["WRRD"] = new int[] { Bits(wrrd, 8, 0) * f, Bits(wrrd, 17, 9) * f, Bits(wrrd, 24, 18) * f, Bits(wrrd, 31, 25) * f };
        t["WRWR"] = new int[] { Bits(wrwr, 6, 0) * f, Bits(wrwr, 14, 8) * f, Bits(wrwr, 22, 16) * f, Bits(wrwr, 31, 24) * f };
        t["CKE"] = Bits(pwr, 6, 0) * f;
        t["XP"] = Bits(pwr, 13, 7) * f;
        t["RDPDEN"] = Bits(pwr, 26, 19) * f;
        t["WRPDEN"] = Bits(pwr, 36, 27) * f;
        t["PRPDEN"] = Bits(pwr, 63, 59) * f;
        t["RPab"] = Bits(pre, 17, 10) * f;
        t["PPD"] = Bits(pre, 31, 28) * f;
        t["REFSBRD"] = Bits(rftp, 58, 51) * f;
        t["Roh"] = "E00C=" + rdrd.ToString("X8") + " E010=" + rdwr.ToString("X8") + " E014=" + wrrd.ToString("X8") + " E018=" + wrwr.ToString("X8") + " E050=" + pwr.ToString("X16");
        return t;
    }

    // Zu welchem Speicherkanal gehört eine Adresse? Der Speichercontroller verteilt die Cachezeilen nach den Adressbits 6 bis 19, jedes
    // Board ein wenig anders. Mit großen Seiten (2 MB) kennt ein Programm diese Bits. ZenStep-Diagnose.exe schreibt auf Zuruf viele
    // verschiedene Zeilen, die alle an derselben Stelle ihrer Seite liegen, und der Zähler, der dabei wächst, nennt den Kanal.
    // Gemessen werden die Stelle 0 und jedes Adressbit für sich. Ob sich daraus jede andere Stelle berechnen lässt, zeigen 24
    // zufällige Stellen. Passt eine nicht, gibt es keine Zuordnung.
    // Zähler: zuerst die Summe je Controller (PWM_WRCAS_COUNT, von Intel beschrieben), dann je Teilkanal. Die Zähler der Teilkanäle
    // beschreibt Intel nicht, deshalb gelten sie nur, wenn sie zur Summe passen. Gelesen wird wie bei den Timings, geändert nichts.
    static readonly uint[] SCHREIBZAEHLER = new uint[] { 0xD8A0, 0x1D8A0, 0xE510, 0xED10, 0x1E510, 0x1ED10 };

    static ulong[] Zaehlerstand()
    {
        ulong[] w = new ulong[SCHREIBZAEHLER.Length];
        for (int i = 0; i < w.Length; i++) w[i] = Lesen("ioctl_read_qword", SCHREIBZAEHLER[i]);
        return w;
    }

    // Kanal, in dem die Zeilen dieser Stelle landen: Bit 1 Controller, Bit 0 Teilkanal. Ist er nicht eindeutig: -1 zu viel anderes
    // lief nebenher, -2 die Zeilen verteilen sich, dann hängt der Kanal nicht nur an der Stelle, -3 die Zähler zählen nicht.
    // teil wird falsch, sobald sich der Teilkanal nicht zeigt. Ab da zählt nur noch der Controller.
    static int Kanalprobe(Process p, int seiten, int stelle, ref bool teil)
    {
        int bester = -1;
        for (int runden = 32; runden <= 512; runden *= 4)
        {
            byte[] auftrag = Encoding.ASCII.GetBytes(stelle.ToString() + " " + runden.ToString() + "\n");
            ulong[] a = Zaehlerstand();
            p.StandardInput.BaseStream.Write(auftrag, 0, auftrag.Length);
            p.StandardInput.BaseStream.Flush();
            if (p.StandardOutput.ReadLine() != "ok") throw new InvalidOperationException("Das Prüfprogramm antwortet nicht mehr.");
            ulong[] b = Zaehlerstand();
            double[] d = new double[a.Length];
            for (int i = 0; i < d.Length; i++) d[i] = b[i] >= a[i] ? (double)(b[i] - a[i]) : 0;
            double zeilen = (double)seiten * runden;
            // Zählt die Summe je Controller nicht mit, genügen die Teilkanäle.
            bool summe = d[0] + d[1] >= 0.7 * zeilen;
            if (!summe && d[2] + d[3] + d[4] + d[5] < 0.7 * zeilen) { if (bester < 0) bester = -3; continue; }
            double x = summe ? d[0] : d[2] + d[3], y = summe ? d[1] : d[4] + d[5];
            int c = y > x ? 1 : 0;
            if (Math.Max(x, y) < 0.7 * zeilen || Math.Max(x, y) < 0.85 * (x + y)) { if (bester < 0) bester = x + y <= (summe ? 1.5 : 3) * zeilen ? -2 : -1; continue; }
            if (!teil) return 2 * c;
            // Ein Zählschritt sind 32 oder 64 Byte: Beide Teilkanäle zusammen passen einfach oder doppelt zu den geschriebenen Zeilen.
            double u = d[2 + 2 * c], v = d[3 + 2 * c], mal = (u + v) / (summe ? d[c] : zeilen);
            if (Math.Max(u, v) >= 0.85 * (u + v) && ((mal > 0.7 && mal < 1.4) || (mal > 1.6 && mal < 2.8))) return 2 * c + (v > u ? 1 : 0);
            bester = 2 * c;
        }
        if (bester >= 0) teil = false;
        return bester;
    }

    // karte: 16 Ziffern für --kanal, leer ohne Zuordnung. teilkanal: Gilt auch Bit 0? grund: recht (das Windows-Recht für große Seiten
    // fehlt), speicher (nicht genug am Stück frei), unklar (zu viel lief nebenher), anders (keine feste Zuordnung), zaehler, programm.
    public static Dictionary<string, object> Kanalkarte(string programm, int wunsch)
    {
        string[] gruende = new string[] { "", "unklar", "anders", "zaehler" };
        Dictionary<string, object> r = new Dictionary<string, object>();
        r["karte"] = "";
        r["teilkanal"] = false;
        r["grund"] = "programm";
        r["seiten"] = 0;
        Stopwatch uhr = Stopwatch.StartNew();
        ProcessStartInfo info = new ProcessStartInfo(programm, "--karte " + wunsch.ToString());
        info.UseShellExecute = false;
        info.CreateNoWindow = true;
        info.RedirectStandardInput = true;
        info.RedirectStandardOutput = true;
        lock (sperre)
        {
            if (geraet == null) throw new InvalidOperationException("Das PawnIO-Modul IntelMCHBAR ist nicht geladen.");
            bool zuLange = false;
            using (Process p = Process.Start(info))
            using (Timer wache = new Timer(delegate { zuLange = true; try { p.Kill(); } catch { } }, null, 15000, Timeout.Infinite))
            {
                try
                {
                    string z = p.StandardOutput.ReadLine();
                    if (z == null || !z.StartsWith("bereit ")) { if (z == "recht" || z == "speicher") r["grund"] = z; else if (zuLange) r["grund"] = "speicher"; return r; }
                    int seiten = int.Parse(z.Substring(7));
                    r["seiten"] = seiten;
                    bool teil = true;
                    int[] k = new int[16];
                    for (int i = 0; i < 16; i++)
                    {
                        k[i] = Kanalprobe(p, seiten, i == 0 ? 0 : 1 << (i + 5), ref teil);
                        if (k[i] < 0) { r["grund"] = gruende[-k[i]]; return r; }
                    }
                    for (int i = 1; i < 16; i++) k[i] ^= k[0];
                    Random zufall = new Random(4711);
                    for (int n = 0; n < 24; n++)
                    {
                        int stelle = zufall.Next(1, 32768) * 64, soll = k[0];
                        for (int i = 1; i < 16; i++) if (((stelle >> (i + 5)) & 1) == 1) soll ^= k[i];
                        int ist = Kanalprobe(p, seiten, stelle, ref teil);
                        if (ist < 0) { r["grund"] = gruende[-ist]; return r; }
                        if (((ist ^ soll) & 2) != 0) { r["grund"] = "anders"; return r; }
                        if (((ist ^ soll) & 1) != 0) teil = false;
                    }
                    StringBuilder karte = new StringBuilder();
                    foreach (int x in k) karte.Append(teil ? x : x & 2);
                    r["karte"] = karte.ToString();
                    r["teilkanal"] = teil;
                    r["grund"] = "";
                    return r;
                }
                finally
                {
                    try { p.StandardInput.Close(); } catch { }
                    try { if (!p.WaitForExit(3000)) p.Kill(); } catch { }
                    r["dauer"] = uhr.ElapsedMilliseconds;
                }
            }
        }
    }

    // Lässt der Controller die Teilung aus (Gear 2: no_gear2_param_divide, Gear 4: no_gear4_param_divide), zählen die Register in
    // doppelt so langen Takten.
    static int Teiler(ulong gs)
    {
        bool gear4 = Bits(gs, 31, 31) == 1;
        return ((!gear4 && Bits(gs, 30, 30) == 1) || (gear4 && Bits(gs, 16, 16) == 1)) ? 2 : 1;
    }

    // Bitfelder laut Intel (Core Ultra 200S, CFG & MEM Registers): TC_PRE E000, TC_CAS E070, SC_GS_CFG E088,
    // TC_ACT E138, TC_RFTP E4A0, jeweils Kanal 0 des ersten Controllers.
    public static Dictionary<string, object> Auswerten(ulong pre, ulong cas, ulong gs, ulong act, ulong rftp)
    {
        int f = Teiler(gs);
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
        t["Gear"] = Bits(gs, 31, 31) == 1 ? 4 : 2;
        t["CmdStretch"] = Bits(gs, 3, 3);
        t["Faktor"] = f;
        t["Roh"] = "E000=" + pre.ToString("X16") + " E070=" + cas.ToString("X8") + " E088=" + gs.ToString("X16") + " E138=" + act.ToString("X16") + " E4A0=" + rftp.ToString("X16");
        return t;
    }
}

// ------------------------------------------------ Intel (CoreStep): Spannungen rund um den RAM, mit zwei weiteren signierten Modulen
// von PawnIO. SmbusI801 liest die Spannungsregler auf den DDR5-Riegeln: Dort stehen DRAM VDD und VDDQ so, wie das BIOS sie eingestellt
// hat (JESD300-5 und JESD301-2). LpcIO liest den Sensorchip auf dem Board, der weitere Spannungen misst (Nuvoton, Kennungen und Register
// laut Linux-Treiber nct6775). Geschrieben wird nur, welches Register als Nächstes dran ist, keine Spannung und keine Einstellung.
public static class IntelSpannung
{
    const uint IOCTL_LADEN = (0xA1B2u << 16) | (0x821u << 2);
    const uint IOCTL_AUSFUEHREN = (0xA1B2u << 16) | (0x841u << 2);
    const int BUS = 0, BOARD = 1;

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle device, uint code, byte[] input, int inputSize, byte[] output, int outputSize, out int returned, IntPtr overlapped);

    static readonly object sperre = new object();
    static readonly SafeFileHandle[] geraete = new SafeFileHandle[2];
    static int basis;    // Port, an dem der Sensorchip seine Messwerte ausgibt

    static void Laden(int modul, string pfad)
    {
        if (geraete[modul] != null) return;
        SafeFileHandle neu = CreateFileW(@"\\?\GLOBALROOT\Device\PawnIO", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (neu.IsInvalid) throw new InvalidOperationException("Der PawnIO-Treiber ist nicht erreichbar: " + new Win32Exception(Marshal.GetLastWin32Error()).Message);
        byte[] inhalt = File.ReadAllBytes(pfad);
        int n;
        if (!DeviceIoControl(neu, IOCTL_LADEN, inhalt, inhalt.Length, null, 0, out n, IntPtr.Zero))
        {
            string grund = new Win32Exception(Marshal.GetLastWin32Error()).Message;
            neu.Dispose();
            throw new InvalidOperationException("Das PawnIO-Modul " + Path.GetFileNameWithoutExtension(pfad) + " ließ sich nicht laden (" + grund + ").");
        }
        geraete[modul] = neu;
    }

    public static void Freigeben()
    {
        lock (sperre)
        {
            for (int i = 0; i < geraete.Length; i++) { if (geraete[i] != null) geraete[i].Dispose(); geraete[i] = null; }
            basis = 0;
        }
    }

    // Rückgabe: 0 oder der Fehler von Windows
    static int Zugriff(int modul, string name, ulong[] ein, ulong[] aus)
    {
        byte[] puffer = new byte[32 + ein.Length * 8];
        byte[] text = Encoding.ASCII.GetBytes(name);
        Buffer.BlockCopy(text, 0, puffer, 0, Math.Min(31, text.Length));
        Buffer.BlockCopy(ein, 0, puffer, 32, ein.Length * 8);
        byte[] antwort = new byte[aus.Length * 8];
        int n;
        if (!DeviceIoControl(geraete[modul], IOCTL_AUSFUEHREN, puffer, puffer.Length, antwort, antwort.Length, out n, IntPtr.Zero))
        {
            int fehler = Marshal.GetLastWin32Error();
            return fehler != 0 ? fehler : 31;
        }
        Buffer.BlockCopy(antwort, 0, aus, 0, antwort.Length);
        return 0;
    }

    static ulong[] Aufruf(int modul, string name, int antworten, params ulong[] ein)
    {
        ulong[] aus = new ulong[antworten];
        int f = Zugriff(modul, name, ein, aus);
        if (f != 0) throw new InvalidOperationException(name + ": " + new Win32Exception(f).Message);
        return aus;
    }

    // Diese Sperren benutzen auch HWiNFO, LibreHardwareMonitor und CPU-Z, damit niemand in den Zugriff eines anderen gerät. null: gerade
    // belegt. Sie sind für alle offen, sonst käme ein Programm ohne Administratorrechte nicht mehr heran, solange StepOC läuft.
    static Mutex Sperren(string name, int ms)
    {
        Mutex m;
        try
        {
            MutexSecurity offen = new MutexSecurity();
            offen.AddAccessRule(new MutexAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null), MutexRights.FullControl, AccessControlType.Allow));
            bool neu;
            m = new Mutex(false, @"Global\" + name, out neu, offen);
        }
        catch (UnauthorizedAccessException) { m = Mutex.OpenExisting(@"Global\" + name, MutexRights.Synchronize | MutexRights.Modify); }
        bool da = false;
        try { da = m.WaitOne(ms); }
        catch (AbandonedMutexException) { da = true; }
        if (da) return m;
        m.Close();
        return null;
    }

    static void Loslassen(Mutex m)
    {
        try { m.ReleaseMutex(); } finally { m.Close(); }
    }

    // ------------------------------------------------ RAM-Riegel: Hub an 0x50 + Platz, Spannungsregler an 0x48 + Platz

    static bool Lesen(int adresse, int register, out int wert)
    {
        wert = 0;
        for (int versuch = 0; versuch < 3; versuch++)
        {
            // Lesen (1) eines Bytes (2)
            ulong[] aus = new ulong[5];
            if (Zugriff(BUS, "ioctl_smbus_xfer", new ulong[] { (ulong)adresse, 1, (ulong)register, 2, 0, 0, 0, 0, 0 }, aus) == 0) { wert = (int)(aus[0] & 0xFF); return true; }
            Thread.Sleep(2);
        }
        return false;
    }

    // Stufen zu 5 mV ab 800 mV, bis 1435 mV in Bit 7:1. Regler für Übertakter haben darüber einen zweiten Bereich, dort zählt das ganze
    // Byte. Welcher gilt, ist nur bei Richtek bekannt (R2B, Bit 5:4: 11 der hohe, 00 der normale, laut ZenStates-Core).
    static int Millivolt(int wert, bool hoch) { return 800 + (hoch ? wert : wert >> 1) * 5; }

    // VDD und VDDQ je Riegel in mV, wie eingestellt. „grund“: leer oder warum es nicht geht. Falsch gelesen fehlten schnell 0,3 V,
    // deshalb zählt nur, was in sich stimmt.
    public static Dictionary<string, object> Ram(string pfad)
    {
        List<int> vdd = new List<int>(), vddq = new List<int>();
        string grund = "";
        StringBuilder roh = new StringBuilder();
        lock (sperre)
        {
            Laden(BUS, pfad);
            Mutex m = Sperren("Access_SMBUS.HTP.Method", 1500);
            if (m == null) throw new InvalidOperationException("Ein anderes Programm gibt den SMBus nicht frei.");
            try
            {
                int[] register = new int[] { 0x21, 0x25, 0x2B, 0x3C, 0x3D };
                for (int platz = 0; platz < 8; platz++)
                {
                    int a, b;
                    // Nur wo der Hub eines DDR5-Riegels antwortet, sitzt daneben auch der Regler.
                    if (!Lesen(0x50 + platz, 0, out a) || a != 0x51 || !Lesen(0x50 + platz, 1, out b) || b != 0x18) continue;
                    int[] r = new int[register.Length];
                    bool da = true;
                    for (int i = 0; i < r.Length && da; i++) da = Lesen(0x48 + platz, register[i], out r[i]);
                    roh.Append(roh.Length > 0 ? ", " : "").Append("Platz ").Append(platz).Append(':');
                    if (!da) { roh.Append(" keine Antwort"); grund = "Der Spannungsregler auf dem RAM-Riegel antwortet nicht."; continue; }
                    foreach (int x in r) roh.Append(' ').Append(x.ToString("X2"));
                    if (r[3] != 0x8A || r[4] != 0x8C) { grund = "Den Spannungsregler auf dem RAM-Riegel (Hersteller " + r[3].ToString("X2") + r[4].ToString("X2") + ") kennt StepOC noch nicht."; continue; }
                    int bereich = r[2] & 0x30, u = Millivolt(r[0], bereich != 0), q = Millivolt(r[1], bereich != 0);
                    if ((bereich != 0 && bereich != 0x30) || u < 1000 || u > 1800 || q < 1000 || q > 1800) { grund = "Die Angaben des Spannungsreglers auf dem RAM-Riegel passen nicht zusammen."; continue; }
                    vdd.Add(u);
                    vddq.Add(q);
                }
            }
            finally { Loslassen(m); }
        }
        if (grund == "" && vdd.Count == 0) grund = "Auf dem SMBus antwortet kein DDR5-Riegel.";
        Dictionary<string, object> d = new Dictionary<string, object>();
        d["vdd"] = vdd.ToArray();
        d["vddq"] = vddq.ToArray();
        d["grund"] = grund;
        d["roh"] = roh.ToString();
        return d;
    }

    // ------------------------------------------------ Sensorchip

    static int Port(int port) { return (int)(Aufruf(BOARD, "ioctl_pio_inb", 1, (ulong)port)[0] & 0xFF); }
    static void Port(int port, int wert) { Aufruf(BOARD, "ioctl_pio_outb", 0, (ulong)port, (ulong)wert); }
    static int Konfig(int register) { return (int)(Aufruf(BOARD, "ioctl_superio_inb", 1, (ulong)register)[0] & 0xFF); }

    static int Messwert(int adresse)
    {
        Port(basis + 5, 0x4E);
        Port(basis + 6, adresse >> 8);
        Port(basis + 5, adresse & 0xFF);
        return Port(basis + 6);
    }

    // Sucht den Chip und merkt sich seinen Port. Rückgabe: seine Kennung. Hat das BIOS die Messwerte versteckt oder abgeschaltet, bleibt
    // es dabei: Freigeben hieße, eine Einstellung des Boards zu ändern.
    public static string ChipSuchen(string pfad)
    {
        lock (sperre)
        {
            Laden(BOARD, pfad);
            Mutex m = Sperren("Access_ISABUS.HTP.Method", 1500);
            if (m == null) throw new InvalidOperationException("Ein anderes Programm gibt den Sensorchip nicht frei.");
            try
            {
                for (int platz = 0; platz < 2; platz++)
                {
                    int port = platz == 0 ? 0x2E : 0x4E, id = 0, ort = 0;
                    bool offen = false;
                    Aufruf(BOARD, "ioctl_select_slot", 0, (ulong)platz);
                    Port(port, 0x87);
                    Port(port, 0x87);
                    try
                    {
                        id = (Konfig(0x20) << 8) | Konfig(0x21);
                        if (Array.IndexOf(new int[] { 0xD350, 0xD420, 0xD428, 0xD450, 0xD800 }, id & 0xFFF8) < 0) continue;
                        // Erst danach gibt das Modul die Ports des Chips frei.
                        Aufruf(BOARD, "ioctl_find_bars", 0);
                        Aufruf(BOARD, "ioctl_superio_outb", 0, 0x07, 0x0B);
                        offen = (Konfig(0x30) & 1) != 0 && (Konfig(0x28) & 0x10) == 0;
                        ort = ((Konfig(0x60) << 8) | Konfig(0x61)) & 0xFFF8;
                    }
                    finally { Port(port, 0xAA); }
                    if (!offen || ort < 0x100) throw new InvalidOperationException("Das BIOS gibt die Messwerte des Sensorchips nicht frei.");
                    basis = ort;
                    Port(basis + 5, 0x4E);
                    int bank = Port(basis + 6), hersteller = (Messwert(0x804F) << 8) | Messwert(0x004F);
                    Port(basis + 5, 0x4E);
                    Port(basis + 6, bank);
                    if (hersteller == 0x5CA3) return id.ToString("X4");
                    basis = 0;
                    throw new InvalidOperationException("Der Sensorchip antwortet nicht wie erwartet.");
                }
            }
            finally { Loslassen(m); }
        }
        throw new InvalidOperationException("Auf dem Board antwortet kein bekannter Sensorchip.");
    }

    // Zählwerte der genannten Register. null, wenn gerade ein anderes Programm liest: dann eben beim nächsten Mal.
    public static int[] ChipLesen(int[] register)
    {
        lock (sperre)
        {
            if (basis == 0) throw new InvalidOperationException("Der Sensorchip ist noch nicht gefunden.");
            Mutex m = Sperren("Access_ISABUS.HTP.Method", 30);
            if (m == null) return null;
            try
            {
                Port(basis + 5, 0x4E);
                int bank = Port(basis + 6);
                int[] werte = new int[register.Length];
                for (int i = 0; i < werte.Length; i++) werte[i] = Messwert(register[i]);
                Port(basis + 5, 0x4E);
                Port(basis + 6, bank);
                return werte;
            }
            finally { Loslassen(m); }
        }
    }
}

// ------------------------------------------------ Intel (CoreStep): Was im BIOS eingestellt ist. ASUS legt das Übertaktungsmenü in einer
// Variable des UEFI ab, jede Zahl doppelt: als Code für die Firmware und als Text, so wie ihn das Menü zeigt („1.40000“, „Auto“). Windows
// liest die Variable selbst, dafür braucht es keinen Treiber. Geschrieben wird nichts.
// Die Stellen stammen vom Maximus Z890 Hero mit BIOS 3503, Bereiche und Schritte aus dem BIOS-Handbuch von ASUS (E25061). Eine andere
// Fassung kann sie verschieben: Passen Länge, Text und Code nicht zusammen, gilt nichts davon.
public static class BiosWerte
{
    const string ASUS = "VARSTORE_OCMR_SETTINGS_NAME", ASUS_GUID = "{a3a3b874-7636-4182-ba1e-f52c584494e3}";
    const int LAENGE = 19302, TEXTE = 0x0D0E, FELD = 20;

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern uint GetFirmwareEnvironmentVariableExW(string name, string guid, byte[] puffer, uint groesse, out uint attribute);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr handle);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr prozess, uint zugriff, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LookupPrivilegeValueW(string system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr token, bool alleAus, ref TokenRecht neu, uint laenge, IntPtr alt, IntPtr altLaenge);

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct TokenRecht
    {
        public uint Anzahl;
        public long Luid;
        public uint Attribute;
    }

    static void RechtAn()
    {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), 0x0020 | 0x0008, out token)) throw new Win32Exception();
        try
        {
            TokenRecht r = new TokenRecht();
            r.Anzahl = 1;
            r.Attribute = 2;
            if (!LookupPrivilegeValueW(null, "SeSystemEnvironmentPrivilege", out r.Luid)) throw new Win32Exception();
            bool gut = AdjustTokenPrivileges(token, false, ref r, 0, IntPtr.Zero, IntPtr.Zero);
            int fehler = Marshal.GetLastWin32Error();
            if (!gut || fehler != 0) throw new Win32Exception(fehler);
        }
        finally { CloseHandle(token); }
    }

    // null: Diese Variable gibt es hier nicht (203), oder Windows startet ohne UEFI (1).
    static byte[] Lesen(string name, string guid)
    {
        RechtAn();
        byte[] puffer = new byte[65536];
        uint attribute;
        uint n = GetFirmwareEnvironmentVariableExW(name, guid, puffer, (uint)puffer.Length, out attribute);
        if (n == 0)
        {
            int fehler = Marshal.GetLastWin32Error();
            if (fehler == 203 || fehler == 1) return null;
            throw new Win32Exception(fehler);
        }
        byte[] daten = new byte[n];
        Buffer.BlockCopy(puffer, 0, daten, 0, (int)n);
        return daten;
    }

    // saGemessen: VccSA laut Sensorchip in mV, 0 ohne Messwert. Rückgabe: null ohne diese Variable, sonst siehe Deuten
    public static Dictionary<string, object> Asus(int saGemessen)
    {
        byte[] b = Lesen(ASUS, ASUS_GUID);
        return b == null ? null : Deuten(b, saGemessen);
    }

    static InvalidOperationException Fremd(string wo)
    {
        return new InvalidOperationException("Dieses BIOS legt die Einstellungen anders ab, als StepOC es kennt (" + wo + ").");
    }

    static int Code(byte[] b, int stelle) { return b[stelle] | (b[stelle + 1] << 8); }

    static string Text(byte[] b, int nr)
    {
        StringBuilder t = new StringBuilder();
        for (int i = 0; i < FELD / 2; i++)
        {
            int c = Code(b, TEXTE + nr * FELD + i * 2);
            if (c == 0) break;
            if (c < 32 || c > 126) throw Fremd("Text " + nr);
            t.Append((char)c);
        }
        return t.ToString();
    }

    static bool Leer(string t) { return t.Length == 0 || t == "Auto"; }

    // Zahl mal 1000, damit nichts gerundet wird. -1: keine Zahl
    static int Tausendstel(string t)
    {
        decimal d;
        return decimal.TryParse(t, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out d) && d < 1000000 ? (int)Math.Round(d * 1000) : -1;
    }

    // Eine Spannung in mV, 0 bei Auto. Der Code zählt ab 1 die Schritte vom kleinsten Wert an. schritt 0: Diese Rechnung ist nicht bekannt.
    static int Volt(byte[] b, string name, int nr, int stelle, int kleinster, int schritt)
    {
        string t = Text(b, nr);
        int code = Code(b, stelle);
        if (Leer(t)) { if (code != 0) throw Fremd(name); return 0; }
        int mv = Tausendstel(t);
        if (code == 0 || mv < 400 || mv > 2500 || (schritt > 0 && mv != kleinster + (code - 1) * schritt)) throw Fremd(name);
        return mv;
    }

    static int Faktor(byte[] b, string name, int nr, int stelle)
    {
        string t = Text(b, nr);
        if (Leer(t)) { if (b[stelle] != 0) throw Fremd(name); return 0; }
        if (Tausendstel(t) != b[stelle] * 1000) throw Fremd(name);
        return b[stelle];
    }

    // Die Riegel nennt das Menü bis zu sechsmal, einmal für alle und einmal je Platz. -1: verschieden eingestellt
    static int Riegel(byte[] b, int plus)
    {
        int wert = 0;
        foreach (int nr in new int[] { 264, 272, 294, 312, 330, 348 })
        {
            string t = Text(b, nr + plus);
            if (Leer(t)) continue;
            int mv = Tausendstel(t);
            if (wert != 0 && mv != wert) return -1;
            wert = mv;
        }
        return wert;
    }

    static readonly int[] BEKANNT = new int[] { 226, 238, 264, 266, 272, 274, 294, 296, 312, 314, 330, 332, 348, 350, 638, 640, 642 };

    // VccSA stand beim Untersuchen auf Auto. Nach der Reihenfolge im Menü gehören ihr die beiden Texte vor VnnAON und deren Codes hinter der
    // Betriebsart 0x1BE (0 Auto, 1 „Manual Mode“), gerechnet wird laut Handbuch ab 0,700 V in Schritten von 5 mV. Gesehen hat das noch
    // niemand, deshalb gilt ein Wert nur, wenn auch der Messwert dazu passt. 0 heißt: Dort steht nichts, und nirgends sonst steht eine
    // Spannung nahe am Messwert, die niemand erklärt. Sonst -1, unklar. stelle: wo es steht, fürs Protokoll
    static int VccSa(byte[] b, int gemessen, out string stelle)
    {
        stelle = "";
        for (int nr = 0; nr < (LAENGE - TEXTE) / FELD; nr++)
        {
            string t = Text(b, nr);
            if (Leer(t) || Array.IndexOf(BEKANNT, nr) >= 0) continue;
            int mv = t.Length == 7 && t[1] == '.' ? Tausendstel(t) : -1;
            int code = mv >= 700 && mv <= 1700 && mv % 5 == 0 ? (mv - 700) / 5 + 1 : 0;
            if (nr == 222 || nr == 224)
            {
                int s = nr == 222 ? 0x1C0 : 0x1C2;
                if (b[0x1BE] == 0) continue;
                if (b[0x1BE] == 1 && code > 0 && Code(b, s) == code && gemessen > 0 && Math.Abs(mv - gemessen) <= 30)
                {
                    stelle = "Text " + nr + ", Code 0x" + s.ToString("X");
                    return mv;
                }
            }
            else if (nr >= 174 && nr < 264 && mv >= 0 && mv < 500) { }    // Versatz einer Boardspannung
            else if (code == 0 || (gemessen > 0 && Math.Abs(mv - gemessen) > 40) || Erklaert(b, mv, code)) continue;
            if (stelle.Length == 0) stelle = "Text " + nr + " „" + t + "“";
        }
        return stelle.Length > 0 ? -1 : 0;
    }

    // Kernspannungen rechnen ab 0,250 V in Schritten von 1 mV. Bei den Boardspannungen bleibt ein Text womöglich stehen, wenn sie wieder auf
    // Auto stehen, dann ist ihre Betriebsart 0.
    static bool Erklaert(byte[] b, int mv, int code)
    {
        for (int s = 0x230; s < 0x340; s++) if (Code(b, s) == mv - 249) return true;
        for (int s = 0x180; s < 0x1BE; s++) if (Code(b, s) == code && b[s - 2] == 0) return true;
        return false;
    }

    // Spannungen in mV und Takte als Faktor, 0 heißt Auto, -1 unklar
    public static Dictionary<string, object> Deuten(byte[] b, int saGemessen)
    {
        if (b.Length != LAENGE) throw Fremd("Länge " + b.Length);
        // Der Grundtakt ist auch im Werkszustand gesetzt: dreimal, in 1/100 MHz
        for (int i = 0; i < 3; i++)
        {
            int takt = Code(b, 2 + i * 4);
            string t = Text(b, i * 2);
            if (takt < 4000 || (!Leer(t) && Tausendstel(t) != takt * 10)) throw Fremd("BCLK");
        }
        Dictionary<string, object> w = new Dictionary<string, object>();
        int vnnaon = Volt(b, "VnnAON", 226, 0x1C6, 770, 10);
        if (b[0x1C4] > 1) throw Fremd("VnnAON");
        w["vnnaon"] = b[0x1C4] == 1 ? vnnaon : 0;
        w["vdd2"] = Volt(b, "VDD2", 238, 0x1D4, 900, 10);
        w["vccddq"] = Volt(b, "VccDDQ", 638, 0x4DC, 0, 0);
        // Die Regler der RAM-Schnittstelle stehen beieinander. Steht dort noch eine Spannung, ist womöglich sie VccDDQ.
        for (int nr = 600; nr < 680 && (int)w["vccddq"] == 0; nr++)
        {
            string t = Text(b, nr);
            if (t.Length == 7 && t[1] == '.' && Array.IndexOf(BEKANNT, nr) < 0) w["vccddq"] = -1;
        }
        w["vcciog"] = Volt(b, "VccIOG", 640, 0x4DE, 800, 1);
        w["vccclk"] = Volt(b, "VccCLK", 642, 0x4E0, 800, 1);
        string stelle;
        w["vccsa"] = VccSa(b, saGemessen, out stelle);
        w["stelle"] = stelle;
        w["dram_vdd"] = Riegel(b, 0);
        w["dram_vddq"] = Riegel(b, 2);
        w["d2d"] = Faktor(b, "D2D", 59, 0x83);
        w["ngu"] = Faktor(b, "NGU", 61, 0x85);
        return w;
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

// Liest, was Prozessor, BIOS und Windows über einen Hardwarefehler aufgehoben haben. Alles sind vorhandene, veröffentlichte
// Quellen, geändert wird nichts:
//   WHEA-Datensatz   Rohdaten eines Windows-Ereignisses im Format CPER (UEFI, Anhang N). Darin stehen die Fehlerregister des
//                    Prozessors, bei AMD auch die Kennung der Einheit (MCA_IPID).
//   CrashLog         Bei einem schweren Fehler sichern Intels Prozessoren den Zustand ihrer Kerne, das BIOS reicht ihn beim
//                    nächsten Start weiter, Windows legt ihn als WHEA-Datensatz ab. Aufbau und Tabellen nach Intels offener
//                    Beschreibung (github.com/intel/crashlog, MIT-Lizenz, Text in werkzeuge\CrashLog-Lizenz.txt).
//   Neustartgrund    Tabelle PHAT im BIOS (ACPI 6.5), bei neueren AMD-Boards mit dem Register S5_RESET_STATUS.
public static class Fehlerdaten
{
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint GetSystemFirmwareTable(uint anbieter, uint tabelle, byte[] puffer, uint groesse);

    static readonly Guid MCA = new Guid("8a1e1d01-42f9-4557-9c33-565e5cc3f7e8");
    static readonly Guid X86 = new Guid("dc3ea0b0-a144-4797-b95b-53fa242b6e1d");
    static readonly Guid FIRMWARE = new Guid("81212a96-09ed-4996-9471-8d729c8e69ed");
    static readonly Guid CRASHLOG = new Guid("8f87f311-c998-4d9e-a0c4-6065518c4f6d");
    static readonly Guid NEUSTART = new Guid("7a014ce2-f263-4b77-b88a-e6336b782c14");
    static readonly Guid NEUSTART_AMD = new Guid("1f425831-da46-4f65-9296-3c4d44c387ab");

    static bool Da(byte[] d, int pos, int n) { return pos >= 0 && n >= 0 && pos <= d.Length - n; }
    static int U16(byte[] d, int pos) { return Da(d, pos, 2) ? BitConverter.ToUInt16(d, pos) : 0; }
    static uint U32(byte[] d, int pos) { return Da(d, pos, 4) ? BitConverter.ToUInt32(d, pos) : 0; }
    static ulong U64(byte[] d, int pos) { return Da(d, pos, 8) ? BitConverter.ToUInt64(d, pos) : 0; }
    static Guid Kennung(byte[] d, int pos)
    {
        if (!Da(d, pos, 16)) return Guid.Empty;
        byte[] b = new byte[16];
        Array.Copy(d, pos, b, 0, 16);
        return new Guid(b);
    }
    static string Hex(ulong wert) { return wert.ToString("X16"); }
    static byte[] Stueck(byte[] d, int pos, int n)
    {
        if (pos < 0 || pos >= d.Length || n <= 0) return new byte[0];
        byte[] b = new byte[Math.Min(n, d.Length - pos)];
        Array.Copy(d, pos, b, 0, b.Length);
        return b;
    }

    // Zerlegt einen WHEA-Datensatz. Rückgabe null, wenn es keiner ist. mca: je Fehlerregister ein Eintrag, crashlog: Rohdaten.
    public static Hashtable Whea(byte[] d)
    {
        if (d == null || d.Length < 128 || d[0] != 'C' || d[1] != 'P' || d[2] != 'E' || d[3] != 'R') return null;
        ArrayList mca = new ArrayList(), crashlog = new ArrayList();
        int abschnitte = U16(d, 10);
        for (int i = 0; i < abschnitte && i < 64; i++)
        {
            int k = 128 + i * 72;
            if (!Da(d, k, 72)) break;
            int pos = (int)Math.Min(U32(d, k), (uint)int.MaxValue), n = (int)Math.Min(U32(d, k + 4), (uint)int.MaxValue);
            if (pos >= d.Length) continue;
            if (n > d.Length - pos) n = d.Length - pos;
            Guid art = Kennung(d, k + 16);
            if (art == MCA && n >= 64) mca.Add(McaAbschnitt(d, pos, n));
            else if (art == X86 && n >= 64) X86Abschnitt(d, pos, n, mca);
            else if (art == FIRMWARE && n > 16)
            {
                // Ab Fassung 2 steht vor den Daten eine Kennung; nur der CrashLog ist gemeint.
                if (d[pos + 1] >= 2 && Kennung(d, pos + 16) == CRASHLOG) crashlog.Add(Stueck(d, pos + 32, n - 32));
            }
        }
        Hashtable e = new Hashtable();
        e["schwere"] = (int)U32(d, 12);
        e["mca"] = mca;
        e["crashlog"] = crashlog;
        return e;
    }

    // WHEA_XPF_MCA_SECTION, ohne Lücken gepackt
    static Hashtable McaAbschnitt(byte[] d, int p, int n)
    {
        Hashtable m = new Hashtable();
        m["bank"] = (int)U32(d, p + 36);
        m["status"] = Hex(U64(d, p + 40));
        m["adresse"] = Hex(U64(d, p + 48));
        m["apic"] = n >= 72 ? (int)U32(d, p + 68) : -1;
        m["ipid"] = "";
        // Hersteller 2 = AMD: Die zusätzlichen Register beginnen mit MCA_IPID und MCA_SYND.
        if (U32(d, p + 4) == 2 && n >= 88 && U32(d, p + 64) > 0) m["ipid"] = Hex(U64(d, p + 72));
        return m;
    }

    // Prozessorfehler nach UEFI: Hinter dem Kopf (64 Byte) stehen je 64 Byte Fehlerangaben, dann die gesicherten Register. Bei
    // AMD beginnen sie mit MCA_STATUS einer Bank (Register C000_2xx1): Status, Adresse, Misc, Config, IPID, Synd.
    static void X86Abschnitt(byte[] d, int p, int n, ArrayList mca)
    {
        ulong gueltig = U64(d, p);
        int fehler = (int)((gueltig >> 2) & 63), register = (int)((gueltig >> 8) & 63), k = p + 64 + fehler * 64;
        for (int i = 0; i < register && k + 16 <= p + n; i++)
        {
            int bytes = U16(d, k + 2);
            uint msr = U32(d, k + 4);
            if (U16(d, k) == 1 && (msr & 0xFFFFF00F) == 0xC0002001 && bytes >= 40 && Da(d, k + 16, 40))
            {
                Hashtable m = new Hashtable();
                m["bank"] = (int)((msr >> 4) & 0xFF);
                m["status"] = Hex(U64(d, k + 16));
                m["adresse"] = Hex(U64(d, k + 24));
                m["apic"] = (int)U64(d, p + 8);
                m["ipid"] = Hex(U64(d, k + 48));
                mca.Add(m);
            }
            k += 16 + ((bytes + 15) & ~15);
        }
    }

    // ---------------------------------------------------------------- Intel CrashLog

    // Zerlegt einen CrashLog. mca: gültige Fehlerregister je internem Kern, kerne: ausführlich gesicherte Kerne,
    // ausloeser: warum er geschrieben wurde, neustart: Ursache des Neustarts laut Chipsatz.
    public static Hashtable CrashLog(byte[] d)
    {
        Hashtable e = new Hashtable();
        e["mca"] = new ArrayList(); e["kerne"] = new ArrayList(); e["ausloeser"] = new ArrayList(); e["neustart"] = new ArrayList(); e["teile"] = new ArrayList();
        if (d != null) Bereich(d, 0, d.Length, 0, e);
        return e;
    }

    static readonly string[] TEILE = { "", "PMC", "", "PUNIT", "PKERN", "", "EKERN", "", "UNCORE" };

    static void Bereich(byte[] d, int pos, int ende, int tiefe, Hashtable e)
    {
        while (pos + 8 <= ende)
        {
            uint v = U32(d, pos);
            if (v == 0 || v == 0xDEADBEEF) break;
            int kopf = (int)((v >> 8) & 15), produkt = (int)((v >> 12) & 0xFFF), art = (int)((v >> 24) & 63);
            // Bei den Kernen stehen die Größen je nach Produkt in Byte, sonst in 4-Byte-Schritten.
            bool inByte = (art == 6 && produkt < 0x96) || (art == 4 && (produkt < 0x71 || produkt == 0x85));
            int je = inByte ? 1 : 4, haupt = U16(d, pos + 4) * je, zusatz = U16(d, pos + 6) * je, ganz = haupt + zusatz;
            if (ganz <= 0) break;
            int bis = Math.Min(pos + ganz, ende);
            string name = art == 0x3E ? "MCA" : art == 0x3D ? "BOX" : art == 0x17 ? "PMC_RST" : art < TEILE.Length && TEILE[art] != "" ? TEILE[art] : "0x" + art.ToString("X");
            if (art != 0x3D) ((ArrayList)e["teile"]).Add(name + " " + produkt.ToString("X3"));
            uint grund = kopf >= 2 && kopf <= 6 ? U32(d, pos + 20) : 0;
            switch (art)
            {
                case 0x3D:
                    int kl = kopf == 2 ? 24 : kopf == 3 ? 28 : kopf == 4 || kopf == 5 ? 32 : kopf == 6 ? 28 + 4 * (U16(d, pos + 26) & 0x7F) : 8;
                    if (tiefe < 4) Bereich(d, pos + kl, bis, tiefe + 1, e);
                    break;
                case 0x3E: McaTabelle(d, pos, bis, produkt, e); break;
                case 4: Kern(d, pos, bis, haupt, zusatz, true, produkt, e); break;
                case 6: Kern(d, pos, bis, haupt, zusatz, false, produkt, e); break;
                case 3: Ausloeser(e, grund, produkt == 0x7F || produkt == 0x98); break;
                case 0x17: NeustartIntel(d, pos, bis, produkt, e); break;
            }
            pos += ganz;
        }
    }

    static bool Gueltig(ulong status) { return (status >> 63) != 0 && (uint)status != 0xDEADBEEF; }

    static void Bank(ArrayList ziel, int kern, int bank, ulong status, ulong adresse)
    {
        if (!Gueltig(status)) return;
        Hashtable m = new Hashtable();
        m["kern"] = kern; m["bank"] = bank; m["status"] = Hex(status); m["adresse"] = Hex(adresse);
        ziel.Add(m);
    }

    // Arrow Lake: je Kern vier Bänke zu Status, Adresse, Misc. Andere Produkte haben andere Tabellen und werden ausgelassen.
    static void McaTabelle(byte[] d, int pos, int bis, int produkt, Hashtable e)
    {
        if (produkt != 0x7F && produkt != 0x98) return;
        for (int kern = 0; pos + 8 + (kern + 1) * 96 <= bis; kern++)
            for (int b = 0; b < 4; b++) Bank((ArrayList)e["mca"], kern, b, U64(d, pos + 8 + kern * 96 + b * 24), U64(d, pos + 16 + kern * 96 + b * 24));
    }

    // Ausführlicher Zustand eines Kerns. Bank 3 mit Code 0x0400 heißt: Der Kern kam nicht mehr weiter. Die Liste offener
    // Anfragen zeigt dann, ob er auf Cache, Ring oder RAM wartete.
    static void Kern(byte[] d, int pos, int bis, int haupt, int zusatz, bool p, int produkt, Hashtable e)
    {
        if (p ? produkt != 0x052 : produkt != 0x06D) return;
        ArrayList mca = new ArrayList();
        Hashtable k = new Hashtable();
        uint wer = U32(d, pos + 24);
        int z = pos + haupt, offen = 0, eintraege = 0;
        k["art"] = p ? "P" : "E";
        k["apic"] = (int)(wer & (p ? 0xFFu : 0x7Fu));       // Thread, Kern und Modul stehen hintereinander wie in der APIC-Nummer
        k["kern"] = p ? (int)((wer >> 1) & 127) : (int)((wer >> 1) & 3);
        k["modul"] = p ? -1 : (int)((wer >> 3) & 15);
        k["befehl"] = Hex(U64(d, pos + (p ? 80 : 64)));
        if (p)
        {
            for (int b = 0; b < 4 && pos + 216 + b * 32 + 24 <= bis; b++) Bank(mca, (int)k["kern"], b, U64(d, pos + 224 + b * 32), U64(d, pos + 232 + b * 32));
            for (int i = 0; i < 64 && zusatz >= (i + 1) * 8 && z + (i + 1) * 8 <= bis; i++) { eintraege++; if ((U64(d, z + i * 8) & 1) != 0) offen++; }
        }
        else
        {
            // Die Bänke 2 und 3 gehören dem Kern, 0 und 1 der ganzen Vierergruppe.
            for (int b = 2; b < 4 && pos + 168 + b * 24 + 24 <= pos + haupt && pos + 168 + b * 24 + 24 <= bis; b++) Bank(mca, (int)k["kern"], b, U64(d, pos + 168 + b * 24), U64(d, pos + 176 + b * 24));
        }
        if (!p && zusatz >= 72 && z + 72 <= bis)
        {
            Bank(mca, (int)k["kern"], 1, U64(d, z + 8), U64(d, z + 16));
            Bank(mca, (int)k["kern"], 0, U64(d, z + 32), U64(d, z + 40));
            for (int i = 0; 72 + (i + 1) * 8 <= zusatz && z + 72 + (i + 1) * 8 <= bis && i < 96; i++)
            {
                ulong x = U64(d, z + 72 + i * 8);
                eintraege++;
                if (((x >> 62) & 1) != 0 && (int)((x >> 60) & 3) == (int)k["kern"]) offen++;
            }
        }
        bool haengt = false;
        foreach (Hashtable m in mca) if ((int)m["bank"] == 3 && ((string)m["status"]).EndsWith("0400", StringComparison.Ordinal)) haengt = true;
        k["mca"] = mca; k["haengt"] = haengt; k["offen"] = eintraege > 0 ? offen : -1;
        ((ArrayList)e["kerne"]).Add(k);
    }

    static void Ausloeser(Hashtable e, uint grund, bool arl)
    {
        ArrayList l = (ArrayList)e["ausloeser"];
        if ((grund & (1u << 16)) != 0) l.Add("ierr");
        if ((grund & (1u << 17)) != 0) l.Add("umc");
        if (!arl) return;
        if ((grund & (1u << 1)) != 0) l.Add("kern");
        if ((grund & (1u << 2)) != 0) l.Add("dmu");
        if ((grund & (1u << 18)) != 0) l.Add("dcode");
    }

    // Ursache des letzten Neustarts laut Chipsatz. Die meisten Bits liegen bei allen Varianten der Core-Ultra-Plattform gleich.
    static void NeustartIntel(byte[] d, int pos, int bis, int produkt, Hashtable e)
    {
        if (pos + 20 > bis) return;
        uint g = U32(d, pos + 12), f = U32(d, pos + 16), h = pos + 24 <= bis ? U32(d, pos + 20) : 0, warm = (1u << 3) | (1u << 5) | (1u << 16);
        if (produkt == 0x3E || produkt == 0x3F || produkt == 0x4C) warm |= 15u << 25;
        ArrayList l = (ArrayList)e["neustart"];
        if ((g & warm) != 0) l.Add("waerme");
        if ((g & ((1u << 11) | (1u << 12))) != 0) l.Add("strom");
        if ((g & (1u << 1)) != 0) l.Add("knopf");
        if ((g & ((1u << 8) | (1u << 19) | (1u << 20))) != 0 || (f & 1u) != 0 || (h & (1u << 6)) != 0) l.Add("wachhund");
        if ((g & ((1u << 2) | (1u << 10))) != 0 || (f & (1u << 4)) != 0) l.Add("chipsatz");
        if ((h & (1u << 2)) != 0) l.Add("taste");
    }

    // ---------------------------------------------------------------- Neustartgrund aus dem BIOS

    // Tabelle PHAT, null ohne Eintrag. grund und quelle nach ACPI 6.5, amd: Register S5_RESET_STATUS oder -1.
    public static Hashtable Neustart()
    {
        const uint ACPI = 0x41435049, PHAT = 0x54414850;
        uint n = GetSystemFirmwareTable(ACPI, PHAT, null, 0);
        if (n < 36 || n > 1 << 20) return null;
        byte[] d = new byte[n];
        if (GetSystemFirmwareTable(ACPI, PHAT, d, n) != n) return null;
        return NeustartAus(d);
    }

    public static Hashtable NeustartAus(byte[] d)
    {
        if (d == null || d.Length < 36 || d[0] != 'P' || d[1] != 'H' || d[2] != 'A' || d[3] != 'T') return null;
        int ende = (int)Math.Min(U32(d, 4), (uint)d.Length);
        for (int pos = 36; pos + 5 <= ende;)
        {
            int laenge = U16(d, pos + 2);
            if (laenge < 5 || pos + laenge > ende) break;
            if (U16(d, pos) == 1 && laenge >= 28 && Kennung(d, pos + 8) == NEUSTART)
            {
                int k = pos + (int)Math.Min(U32(d, pos + 24), 65535u);
                if (k + 6 > pos + laenge) return null;
                Hashtable e = new Hashtable();
                e["quelle"] = (int)d[k + 1];
                e["grund"] = (int)d[k + 3];
                e["amd"] = (long)-1;
                int anzahl = U16(d, k + 4), q = k + 6;
                for (int i = 0; i < anzahl && q + 20 <= pos + laenge; i++)
                {
                    int l = U16(d, q + 16);
                    if (Kennung(d, q) == NEUSTART_AMD && q + 24 <= pos + laenge && (l == 24 || l == 4)) e["amd"] = (long)U32(d, q + 20);
                    if (l < 20) l += 20;
                    q += l;
                }
                return e;
            }
            pos += laenge;
        }
        return null;
    }
}
// ------------------------------------------------ Windows-Recht „Sperren von Seiten im Speicher“. Nur damit bekommen RAM-Test und
// Diagnose große Speicherseiten. Eingetragen wird es für das Konto, unter dem StepOC läuft, so wie es secpol.msc täte. Das fehlt in
// Windows Home. Es gilt erst nach dem nächsten Anmelden.
public static class SeitenRecht
{
    const string RECHT = "SeLockMemoryPrivilege";
    // Für das Konto gibt es keinen Eintrag, ihm ist also kein einziges Recht zugeteilt.
    const uint KEIN_EINTRAG = 0xC0000034;

    [StructLayout(LayoutKind.Sequential)]
    struct LsaText
    {
        public ushort Length;
        public ushort MaximumLength;
        public IntPtr Buffer;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct LsaAttribute
    {
        public int Length;
        public IntPtr RootDirectory;
        public IntPtr ObjectName;
        public uint Attributes;
        public IntPtr SecurityDescriptor;
        public IntPtr SecurityQualityOfService;
    }

    [DllImport("advapi32.dll")]
    static extern uint LsaOpenPolicy(IntPtr system, ref LsaAttribute attribute, uint zugriff, out IntPtr griff);
    [DllImport("advapi32.dll")]
    static extern uint LsaAddAccountRights(IntPtr griff, byte[] sid, LsaText[] rechte, uint anzahl);
    [DllImport("advapi32.dll")]
    static extern uint LsaRemoveAccountRights(IntPtr griff, byte[] sid, [MarshalAs(UnmanagedType.U1)] bool alle, LsaText[] rechte, uint anzahl);
    [DllImport("advapi32.dll")]
    static extern uint LsaEnumerateAccountRights(IntPtr griff, byte[] sid, out IntPtr rechte, out uint anzahl);
    [DllImport("advapi32.dll")]
    static extern uint LsaFreeMemory(IntPtr zeiger);
    [DllImport("advapi32.dll")]
    static extern uint LsaClose(IntPtr griff);
    [DllImport("advapi32.dll")]
    static extern int LsaNtStatusToWinError(uint status);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetTokenInformation(IntPtr token, int art, IntPtr daten, int laenge, out int noetig);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool LookupPrivilegeValue(string system, string name, out long luid);

    static void Pruefen(uint status)
    {
        if (status != 0) throw new Win32Exception(LsaNtStatusToWinError(status));
    }

    static byte[] Konto()
    {
        using (System.Security.Principal.WindowsIdentity ich = System.Security.Principal.WindowsIdentity.GetCurrent())
        {
            byte[] sid = new byte[ich.User.BinaryLength];
            ich.User.GetBinaryForm(sid, 0);
            return sid;
        }
    }

    // zugriff: 0x800 POLICY_LOOKUP_NAMES zum Lesen, zum Eintragen dazu 0x10 POLICY_CREATE_ACCOUNT
    static IntPtr Oeffnen(uint zugriff)
    {
        LsaAttribute a = new LsaAttribute();
        a.Length = Marshal.SizeOf(typeof(LsaAttribute));
        IntPtr griff;
        Pruefen(LsaOpenPolicy(IntPtr.Zero, ref a, zugriff, out griff));
        return griff;
    }

    // Hat StepOC das Recht jetzt schon? Windows vergibt es beim Anmelden.
    public static bool Aktiv()
    {
        long gesucht;
        if (!LookupPrivilegeValue(null, RECHT, out gesucht)) throw new Win32Exception();
        using (System.Security.Principal.WindowsIdentity ich = System.Security.Principal.WindowsIdentity.GetCurrent())
        {
            int laenge;
            GetTokenInformation(ich.Token, 3, IntPtr.Zero, 0, out laenge);
            if (laenge <= 0) throw new Win32Exception();
            IntPtr daten = Marshal.AllocHGlobal(laenge);
            try
            {
                if (!GetTokenInformation(ich.Token, 3, daten, laenge, out laenge)) throw new Win32Exception();
                // Anzahl, danach je Recht 12 Byte: Nummer und Schalter
                int anzahl = Marshal.ReadInt32(daten);
                for (int i = 0; i < anzahl; i++) if (Marshal.ReadInt64(daten, 4 + 12 * i) == gesucht) return true;
                return false;
            }
            finally
            {
                Marshal.FreeHGlobal(daten);
            }
        }
    }

    // Steht es für dieses Konto selbst in den Richtlinien? Was es über eine Gruppe bekommt, nennt Windows hier nicht.
    public static bool Eingetragen()
    {
        IntPtr griff = Oeffnen(0x800);
        IntPtr liste = IntPtr.Zero;
        try
        {
            uint anzahl;
            uint status = LsaEnumerateAccountRights(griff, Konto(), out liste, out anzahl);
            if (status == KEIN_EINTRAG) return false;
            Pruefen(status);
            int breite = Marshal.SizeOf(typeof(LsaText));
            for (int i = 0; i < (int)anzahl; i++)
            {
                LsaText t = (LsaText)Marshal.PtrToStructure(new IntPtr(liste.ToInt64() + i * breite), typeof(LsaText));
                if (Marshal.PtrToStringUni(t.Buffer, t.Length / 2) == RECHT) return true;
            }
            return false;
        }
        finally
        {
            if (liste != IntPtr.Zero) LsaFreeMemory(liste);
            LsaClose(griff);
        }
    }

    public static void Setzen(bool an)
    {
        IntPtr griff = Oeffnen(0x810);
        IntPtr name = Marshal.StringToHGlobalUni(RECHT);
        try
        {
            LsaText[] recht = new LsaText[1];
            recht[0].Length = (ushort)(RECHT.Length * 2);
            recht[0].MaximumLength = (ushort)(RECHT.Length * 2 + 2);
            recht[0].Buffer = name;
            byte[] sid = Konto();
            uint status = an ? LsaAddAccountRights(griff, sid, recht, 1) : LsaRemoveAccountRights(griff, sid, false, recht, 1);
            if (an || status != KEIN_EINTRAG) Pruefen(status);
        }
        finally
        {
            Marshal.FreeHGlobal(name);
            LsaClose(griff);
        }
    }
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
            if ($Script:Intel.mailbox -eq $false) { $teile += ('Mailbox: ' + $Script:Intel.mailboxRoh) }
            if ($Script:Intel.hoechst -and -not $Script:Intel.mailbox) { $teile += ('Takt gemessen ' + (Format-IntelHoechst)) }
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
            if ($null -ne $grenze) { $teile += ('Turbo-Grenze x' + $grenze + ' (0x1AD: 0x' + ([IntelSteuerung]::TurboWort([int](@($Cpu.einheiten | Where-Object { $_.art -eq 'P' })[0].lps[0]))).ToString('X16') + ')') }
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
        grundMhz    = [int]$erster.MaxClockSpeed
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
            vt3Minuten         = 30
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
    # VT3 mit großem Speicher läuft in ganzen Blöcken zu 5 Minuten.
    $a.vt3Minuten = [int]([Math]::Ceiling((Limit-Zahl $a.vt3Minuten 0 480 30) / 5.0) * 5)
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
        # VT3 mit großem Speicher gibt es seit v0.47. Wer die Volllastprüfung abgeschaltet hatte, bekommt es nicht ungefragt dazu.
        if ($alt -is [hashtable] -and $alt.ContainsKey('volllastMinuten') -and -not $alt.ContainsKey('vt3Minuten')) {
            if ((Limit-Zahl $alt.volllastMinuten 0 240 10) -eq 0) { $einst.automatik.vt3Minuten = 0 }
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

# Darf StepOC Seiten im Speicher sperren? Ohne dieses Windows-Recht bekommen RAM-Test und Diagnose keine großen Seiten (2 MB).
#   aktiv    für dieses Konto eingetragen und gültig
#   wartet   eingetragen, gilt aber erst nach dem nächsten Anmelden
#   noch     nicht für dieses Konto eingetragen, aber gültig: gerade zurückgenommen oder über eine Gruppe
#   fehlt; leer, wenn es sich nicht feststellen lässt
function Get-SeitenRecht {
    if (-not $Script:NativeOk) { return '' }
    try { $gilt = [SeitenRecht]::Aktiv(); $steht = [SeitenRecht]::Eingetragen() }
    catch { Write-LogFehler 'warnung' ('Windows-Recht für große Speicherseiten: ' + (Get-Grundmeldung $_)) $_; return '' }
    if ($steht) { if ($gilt) { return 'aktiv' } else { return 'wartet' } }
    if ($gilt) { return 'noch' }
    return 'fehlt'
}

function Set-SeitenRecht([bool]$an) {
    if (-not $Script:NativeOk) { throw 'Die nativen Hilfen fehlen, ohne sie lässt sich das Recht nicht ändern.' }
    try { [SeitenRecht]::Setzen($an) } catch { throw ('Windows hat es abgelehnt: ' + (Get-Grundmeldung $_)) }
    Update-Voraussetzungen -Erzwingen
    if ($an) { Write-Ereignis 'ok' 'Das Recht „Sperren von Seiten im Speicher“ ist eingetragen. Es gilt nach dem nächsten Ab- und Anmelden bei Windows.' }
    else { Write-Ereignis 'info' 'Das Recht „Sperren von Seiten im Speicher“ ist zurückgenommen. Bis zum nächsten Abmelden gilt es noch.' }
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
        recht         = (Get-SeitenRecht)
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
        if ([CoZugriff]::Ladetext) { Write-Log 'info' ('ZenStates-Core beim Laden: ' + [CoZugriff]::Ladetext) }
    }
    Write-Ereignis 'info' ('ZenStates-Core ' + [CoZugriff]::Version + ' geladen.')
    # Startwerte der PBO-Grenzen sichern, bevor irgendetwas gesetzt wird; Rangfolge einmalig ermitteln.
    Update-SmuMessung
    Update-PboGrenzen
    Update-Rangfolge
    if (-not $ProfilAnwenden) { try { Write-AmdEinstellung } catch { Write-Log 'info' ('Speicher und Spannungen: ' + $_.Exception.Message) } }
}

# AMD: Womit der PC gerade läuft, steht je Programmstart einmal im Protokoll. Wer damit später einen Lauf auswertet, sieht so RAM-Takt,
# Timings und Spannungen dazu. Bei Intel schreibt das Initialize-Volt.
function Write-AmdEinstellung {
    $s = (Get-SpeicherInfo).speicher
    if ($null -eq $s) { return }
    $teile = @()
    $mts = Get-RamTakt
    if ($null -ne $mts) { $teile += ($(if ([string]$s.typ) { [string]$s.typ } else { 'RAM' }) + '-' + $mts) }
    if ($s.timings -and $null -ne $s.timings.CL) { $teile += (@(foreach ($name in @('CL', 'RCDRD', 'RP', 'RAS')) { if ($null -ne $s.timings[$name]) { [string]$s.timings[$name] } else { '?' } }) -join '-') }
    foreach ($name in @('UCLK', 'FCLK')) { if ([double]$s[$name] -gt 0) { $teile += ($name + ' ' + [int][Math]::Round([double]$s[$name]) + ' MHz') } }
    $volt = Get-DiagnoseSpannungen $s
    $liste = Format-VoltListe $volt
    if ($liste) { $teile += $liste }
    $vpp = $null
    if ($s.aod) { $vpp = $s.aod.MemVpp }
    foreach ($x in @(@('VDD Misc', $s.VDD_MISC), @('DRAM VPP', $vpp))) { if ([double]$x[1] -gt 0.4 -and [double]$x[1] -lt 2.5) { $teile += ([string]$x[0] + ' ' + (Format-Volt ([double]$x[1]))) } }
    $fehlt = @(Get-DiagnoseSchienen | Where-Object { $null -eq $volt[[string]$_.id] } | ForEach-Object { [string]$_.name })
    $text = 'Eingestellt: ' + $(if ($teile.Count -gt 0) { $teile -join ', ' } else { 'nichts lesbar' }) + '.'
    if ($fehlt.Count -gt 0) { $text += ' Ohne Wert: ' + ($fehlt -join ', ') + '.' }
    Write-Log 'info' $text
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
    $basis = $Script:Intel.werk
    if ($null -eq $basis) { $basis = $Script:Intel.hoechst }
    if ($null -eq $basis) { return Format-Co $wert }
    return ('x' + ([int]$basis.takt[$einheit] - [int]$wert))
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

# Der Stand der Leistungstabelle kommt je Programmstart einmal ins Protokoll. Fehlt sie drei Messungen hintereinander, steht es
# einmal im Verlauf.
function Write-Tabellenstand([bool]$gelesen) {
    if ($gelesen) {
        $Script:TabelleFehlt = 0
        if ($Script:TabelleGemeldet) { return }
        $Script:TabelleGemeldet = 'gelesen'
        Write-Log 'info' ('Leistungstabelle gelesen: ' + [CoZugriff]::Tabellenstand)
        return
    }
    $Script:TabelleFehlt++
    if ($Script:TabelleFehlt -ne 3 -or $Script:TabelleGemeldet -eq 'fehlt') { return }
    $Script:TabelleGemeldet = 'fehlt'
    Write-Log 'info' ('Leistungstabelle nicht lesbar: ' + [CoZugriff]::Tabellenstand)
    Write-Ereignis 'warnung' 'Die Leistungstabelle des Prozessors lässt sich gerade nicht lesen. PPT, TDC, FCLK und SoC-Spannung fehlen deshalb. Curve Optimizer und Tests laufen normal.'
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
    Write-Tabellenstand ([bool]$messung.tabelle)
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
    $smu = $Script:Smu
    if ($null -eq $smu) { $smu = @{} }
    if ($gleicherStart -and $gespeichert.werte -is [hashtable]) {
        $Script:PboStart = $gespeichert.werte
        # War die Leistungstabelle beim ersten Start nicht lesbar, fehlen hier ihre Grenzen.
        $ergaenzt = $false
        foreach ($name in @('ppt', 'tdc', 'edc')) {
            $wert = $smu[$name + 'Grenze']
            if ($null -eq $Script:PboStart[$name] -and $null -ne $wert) { $Script:PboStart[$name] = $wert; $ergaenzt = $true }
        }
        if ($ergaenzt) { try { Write-Json $Pfade.PboStart @{ boot = [string]$gespeichert.boot; werte = $Script:PboStart } } catch { } }
        return
    }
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
    $Script:Intel.mailboxRoh = 'Fehler ' + $antwort.Fehler + ', Antwort ' + $antwort.Code + ', Daten 0x' + $antwort.Daten.ToString('X8')
    if ($antwort.Zeitueberschreitung) { $Script:Intel.mailboxRoh += ', Zeitüberschreitung' }
    if ($Script:Intel.mailbox) { $Script:Intel.mailboxText = ''; return }
    if ($antwort.Ok -and $Script:Intel.vbs) { $Script:Intel.mailboxText = 'Windows blendet die Übertaktungs-Mailbox der CPU aus: VBS läuft, und die Undervolt Protection ist im BIOS offenbar nicht eingeschaltet. Zum Einstellen muss sie an sein und Intel 200S Boost aus.' }
    elseif ($antwort.Ok) { $Script:Intel.mailboxText = 'Die Übertaktungs-Mailbox der CPU antwortet nicht. Häufigste Ursache: Intel 200S Boost ist im BIOS an, er sperrt sie; sonst eine andere BIOS-Sperre wie Overclocking Lock.' }
    else { $Script:Intel.mailboxText = 'Die CPU verweigert den Zugriff auf die Übertaktungs-Mailbox (' + $Script:Intel.mailboxRoh + '). Häufigste Ursache: Intel 200S Boost ist im BIOS an; mit VBS muss dort außerdem die Undervolt Protection an sein.' }
}

# Höchster Takt je Einheit, selbst gemessen: der Ersatz, wenn die Übertaktungs-Mailbox nicht antwortet. Je Einheit rechnet
# ein Kern rund 0,15 Sekunden. Ohne Mailbox bleibt der Takt je Kern bis zum Neustart gleich, deshalb genügt eine Messung je
# Windows-Start; -Neu misst noch einmal. Während eines Tests wird nicht gemessen, das Ergebnis wäre falsch.
function Update-IntelHoechst([switch]$Neu) {
    if (-not $Script:NativeOk -or -not [IntelSteuerung]::Bereit -or @($Cpu.einheiten).Count -eq 0) { return }
    $anzahl = [int]$Cpu.einheitenAnzahl
    $boot = Get-BootZeit
    if ($null -eq $Script:Intel.hoechst) {
        $gespeichert = Read-Json $Pfade.IntelHoechst
        if ($gespeichert -and $boot -and @($gespeichert.takt).Count -eq $anzahl) {
            $alt = ConvertFrom-Zeitstempel $gespeichert.boot
            $aktuell = ConvertFrom-Zeitstempel $boot
            if ($null -ne $alt -and $null -ne $aktuell -and [Math]::Abs(($alt - $aktuell).TotalSeconds) -lt 120) {
                $gespeichert.takt = [int[]]@($gespeichert.takt | ForEach-Object { [int]$_ })
                $Script:Intel.hoechst = $gespeichert
            }
        }
    }
    if ($null -ne $Script:Intel.hoechst -and -not $Neu) { return }
    if ($Script:Job -or $Script:BenchJob -or $Script:RamJob -or $Script:DiagnoseJob -or $Script:KernJob -or (Test-FabricAktiv)) { return }
    $lps = Get-IntelEinheitLps
    # Echte Felder statt New-Object: In PowerShell 5.1 würde ConvertTo-Json sonst {"value":[…],"Count":n} schreiben.
    $takt = [int[]]::new($anzahl)
    $erwartet = [int[]]::new($anzahl)
    $pKern = [bool[]]::new($anzahl)
    $roh = @()
    # Was die Kerne erreichen müssten: P-Kerne laut Intel, höchstens die Turbo-Grenze im BIOS; E-Kerne laut Intel.
    $original = Get-IntelOriginaltakt
    $grenze = Get-IntelTurboGrenze
    $vorzug = 0
    if ($null -ne $original) { $vorzug = [int]$original.F }
    for ($i = 0; $i -lt $anzahl; $i++) {
        $pKern[$i] = ([string]$Cpu.einheiten[$i].art -eq 'P')
        $soll = 0
        if ($null -ne $original) { if ($pKern[$i]) { $soll = [int]$original.P } elseif ($null -ne $original.E) { $soll = [int]$original.E } }
        if ($pKern[$i] -and $null -ne $grenze -and ($soll -eq 0 -or $grenze -lt $soll)) { $soll = [int]$grenze }
        $erwartet[$i] = $soll
    }
    $gemessen = [IntelSteuerung]::HoechstMessenAlle([int[]]$lps, $pKern, $erwartet, $vorzug)
    for ($i = 0; $i -lt $anzahl; $i++) {
        $wert = $gemessen[$i]
        if ($null -eq $wert) {
            Write-Log 'warnung' ('Der höchste Takt von ' + (Get-EinheitName $i) + ' ließ sich nicht messen.')
            return
        }
        $takt[$i] = [int][Math]::Round([double]$wert[0])
        $text = [string]$Cpu.einheiten[$i].kurz + ' ' + [string]$wert[0] + ' (' + [string]$wert[1] + ' MHz)'
        if ([double]$wert[2] -gt 0) { $text += ' im zweiten Durchgang, im ersten ' + [string]$wert[2] }
        $roh += $text
    }
    # Startwerte der Leistungsgrenzen: Beim ersten Mal nach dem Windows-Start gelesen, eine neue Messung behält sie.
    $pl1 = $null
    $pl2 = $null
    if ($null -ne $Script:Intel.hoechst) {
        $pl1 = $Script:Intel.hoechst.pl1
        $pl2 = $Script:Intel.hoechst.pl2
    } else {
        # Mit einem Profil bei der Anmeldung gelten schon dessen Grenzen, dann bleiben die Startwerte unbekannt.
        $grenzen = [IntelSteuerung]::Grenzen()
        if ($null -ne $grenzen -and -not ($Script:ProfilDaten -and $Script:ProfilDaten.automatik.name)) { $pl1 = $grenzen[0]; $pl2 = $grenzen[1] }
    }
    $Script:Intel.hoechst = @{ boot = $boot; zeit = Get-Zeitstempel; takt = $takt; pl1 = $pl1; pl2 = $pl2 }
    try { Write-Json $Pfade.IntelHoechst $Script:Intel.hoechst } catch { }
    Write-Ereignis 'info' ('Höchster Takt je Kern gemessen: ' + (Format-IntelHoechst) + '.')
    Write-Log 'info' ('Messung im Einzelnen: ' + ($roh -join ', ') + '; Grundtakt x' + [IntelSteuerung]::Grundtakt + '; Mailbox: ' + $Script:Intel.mailboxRoh + '.')
}

function Format-IntelHoechst {
    if ($null -eq $Script:Intel.hoechst) { return '' }
    $takt = @($Script:Intel.hoechst.takt)
    return ((@(for ($i = 0; $i -lt $takt.Count; $i++) { [string]$Cpu.einheiten[$i].kurz + ' x' + $takt[$i] })) -join ', ')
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
    if ($Script:KernJob) { throw ('Während der Kernmessung lässt sich ' + $was + ' nicht ändern.') }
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
    if ($Script:BuchTest) { Add-BuchWerte $messung }
    # Mittlerer Verbrauch eines Abschnitts; wattAb liegt so weit hinter dem Start, dass sich die Last eingependelt hat.
    if ($null -ne $messung.leistung) {
        foreach ($abschnitt in @($Script:Job, $Script:FabricYcJob)) {
            if ($null -eq $abschnitt -or $null -eq $abschnitt.wattAb -or [DateTime]::Now -lt $abschnitt.wattAb) { continue }
            $abschnitt.wattSumme = [double]$abschnitt.wattSumme + [double]$messung.leistung
            $abschnitt.wattAnzahl = [int]$abschnitt.wattAnzahl + 1
        }
    }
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
    if ($null -eq $werk) { $werk = $Script:Intel.hoechst }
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
    if ($Script:Intel.mailbox -eq $false) { Update-IntelHoechst }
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

# Startet die Aufgabe StepOC noch aus einem anderen Ordner, etwa nach dem Entpacken einer neuen Version? Dann zeigt sie ab jetzt
# hierher. Den anderen Ordner merkt sich StepOC für den Vorschlag unter „Einrichtung“.
$Script:AufgabeOrdner = ''
function Update-ProfilAufgabe {
    $aufruf = ''
    try { $aufruf = [string]@((Get-ScheduledTask -TaskName $Script:ProfilAufgabe -TaskPath $Script:AufgabePfad -ErrorAction Stop).Actions)[0].Arguments } catch { return }
    if (-not ($aufruf -match '-File "([^"]+)"')) { return }
    $dort = [string]$Matches[1]
    if ($dort -ieq $PSCommandPath) { return }
    $Script:AufgabeOrdner = [System.IO.Path]::GetDirectoryName($dort)
    $name = [string]$Script:ProfilDaten.automatik.name
    if (-not $name) { return }
    Register-ProfilAufgabe
    Write-Ereignis 'info' ('Profil „' + $name + '“ wird nach der Anmeldung ab jetzt von dieser Version angewendet, nicht mehr von der in ' + $Script:AufgabeOrdner + '.')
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
    if ($Cpu.intel) {
        $speicher = Get-IntelSpeicher
        try { Add-IntelTimings $speicher } catch { Write-LogFehler 'warnung' ('Weitere Timings: ' + $_.Exception.Message) $_ }
        return @{ ok = $true; speicher = $speicher }
    }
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
    Initialize-IntelSpeicher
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

function Initialize-IntelSpeicher {
    if (-not $Script:NativeOk) { throw ('Die nativen Hilfen fehlen: ' + $Script:NativeFehler) }
    if (-not (Test-PawnIo)) { throw 'PawnIO ist nicht installiert. Unter „Einrichtung“ lässt er sich installieren.' }
    if (-not (Test-Path -LiteralPath $Pfade.IntelMchbar)) { throw 'IntelMCHBAR.bin fehlt im Ordner „werkzeuge“ des Programmordners.' }
    if ([IntelSpeicher]::Bereit) { return }
    $fehler = [IntelSpeicher]::Laden($Pfade.IntelMchbar)
    if ($fehler) { throw $fehler }
}

# Was die Seite „Timings“ bei Intel außerdem zeigt: Riegel, Umschaltzeiten, Power-Down und RTL. Es gehört nicht zu der Einstellung, die
# Tests und Laufbuch speichern: Die RTL ändert sich mit jedem Training, und ältere Einträge kennen diese Werte nicht.
function Add-IntelTimings($s) {
    $riegel = @(Get-RiegelListe)
    if ($riegel.Count -gt 0) {
        $bytes = 0.0
        foreach ($x in $riegel) { $bytes += [double]$x.bytes }
        $s.modulListe = @(foreach ($x in $riegel) { @{ steckplatz = $x.steckplatz; teil = $x.teil; kapazitaet = $x.kapazitaet; rang = $x.rang } })
        $s.module = $riegel.Count
        $s.kapazitaet = Format-Gb $bytes
    }
    $roh = ConvertTo-Tabelle ([IntelSpeicher]::Weitere())
    if (-not $Script:TimingsProtokolliert) {
        $Script:TimingsProtokolliert = $true
        Write-Log 'info' ('Speichercontroller, weitere Timings (Kanal 0): ' + [string]$roh.Roh)
    }
    foreach ($name in @('RDRD', 'RDWR', 'WRRD', 'WRWR')) { $s.timings[$name] = @($roh[$name] | ForEach-Object { [int]$_ }) }
    foreach ($name in @('PPD', 'RPab', 'REFSBRD', 'CKE', 'XP', 'RDPDEN', 'WRPDEN', 'PRPDEN')) { $s.timings[$name] = [int]$roh[$name] }
    # Je Controller die Laufzeit beider Kanäle, bei mehreren Ranks je Rank eine
    $rtl = @($roh.rtl)
    $s.rtl = @(foreach ($c in 0, 1) { ,@((@($rtl[2 * $c]) -join '/'), (@($rtl[2 * $c + 1]) -join '/')) })
}

# ============================================================== Spannungen rund um den RAM auslesen (Intel)

# Vier Quellen: Was im BIOS eingestellt ist, steht bei bekannten Fassungen in dessen gespeicherten Einstellungen (Klasse BiosWerte). DRAM
# VDD und VDDQ stehen als eingestellter Wert auch im Regler jedes DDR5-Riegels. VccSA, VDD2 und VnnAON misst der Sensorchip auf dem Board
# (Klasse IntelSpannung), in Stufen von 9 und 18 mV. Der gemessene Wert liegt deshalb meist etwas neben dem eingestellten und ersetzt ihn
# nur, wenn es keinen gibt: Steht die Spannung auf Auto, gilt er gerundet (Get-AutoVolt). VccDDQ, VccCLK und VccIOG nennt der Prozessor
# (Update-ProzessorVolt). Was sich so nicht lesen lässt, trägt der Nutzer ein.

# Eingänge des Sensorchips: Register, mV je Stufe, Spannungsteiler. Jedes Board ist anders verdrahtet, hier steht nur Geprüftes.
$Script:SensorBretter = @{
    # 30.12.2026, BIOS 3503: im selben Moment dieselben Werte wie HWiNFO
    'ROG MAXIMUS Z890 HERO' = @{ vccsa = @(0x471, 8, 1.11); vdd2 = @(0x48A, 16, 1.11); vnnaon = @(0x48B, 16, 1.11) }
}

# Stufen im BIOS-Menü in mV, aus dem Handbuch von ASUS (E25061). Die drei aus dem Prozessor sind auf 5 mV gerundet: Seine Regler treffen
# den Wert aus dem BIOS auf 2 mV genau, aus 1,251 V wird so wieder 1,250 V.
$Script:BiosStufen = @{ vccsa = 5; vdd2 = 10; vnnaon = 10; vccddq = 5; vccclk = 5; vcciog = 5 }

# Diese erzeugt der Prozessor selbst, auf dem Board misst sie niemand.
$Script:ProzessorSchienen = @('vccddq', 'vccclk', 'vcciog')

# Was auf Auto gilt, wenn es nichts zu lesen gibt. Das Handbuch nennt für VccDDQ 1,1 V, HWiNFO zeigte am 30.12.2026 auf Auto dasselbe.
$Script:AutoWerte = @{ 'ROG MAXIMUS Z890 HERO' = @{ vccddq = 1.1 } }

function Initialize-Volt {
    if (-not $Cpu.intel -or (Get-DiagnoseDdr) -lt 5) { return }
    $v = $Script:Volt
    try { $v.board = ([string](Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction Stop | Select-Object -First 1).Product).Trim() } catch { }
    $v.ramGrund = ''; $v.chipGrund = ''; $v.prozessor = @{}; $v.anders = @()
    if (-not $Script:NativeOk) { $v.ramGrund = 'Die nativen Hilfen fehlen.' }
    elseif (-not (Test-PawnIo)) { $v.ramGrund = 'PawnIO ist nicht installiert. Unter „Einrichtung“ lässt er sich installieren.' }
    if ($v.ramGrund) { $v.chipGrund = $v.ramGrund } else { Update-RamVolt; Initialize-ChipVolt }
    Update-BiosVolt
    Update-ProzessorVolt
    Set-GeleseneVolt
}

function Initialize-ChipVolt {
    $v = $Script:Volt
    $name = [string]$v.board
    if (-not $Script:SensorBretter.ContainsKey($name)) { $v.chipGrund = 'An welchem Eingang des Sensorchips sie hängen, ist für dieses Board noch nicht bekannt.'; return }
    try {
        if (-not (Test-Path -LiteralPath $Pfade.LpcModul)) { throw 'LpcIO.bin fehlt im Ordner „werkzeuge“ des Programmordners.' }
        $id = [IntelSpannung]::ChipSuchen($Pfade.LpcModul)
        $v.brett = $Script:SensorBretter[$name]
        Update-ChipVolt
        Write-Log 'info' ('Spannungen gemessen, Sensorchip ' + $id + ': ' + (Format-VoltListe $v.gemessen) + '.')
    } catch { $v.brett = $null; $v.chipGrund = Get-Grundmeldung $_; Write-Log 'warnung' ('Sensorchip: ' + $v.chipGrund) }
}

# Einstellungen aus dem BIOS. Sie gelten für diesen Windows-Start, ändern lassen sie sich nur im BIOS selbst.
function Update-BiosVolt {
    $v = $Script:Volt
    $alt = $v.biosText
    $v.bios = $null; $v.biosVolt = @{}; $v.auto = @(); $v.biosGrund = ''; $v.biosText = ''
    try {
        if (-not $Script:NativeOk) { throw 'Die nativen Hilfen fehlen.' }
        $sa = 0
        if ($null -ne $v.gemessen.vccsa) { $sa = [int][Math]::Round([double]$v.gemessen.vccsa * 1000) }
        $w = [BiosWerte]::Asus($sa)
        if ($null -eq $w) { $v.biosGrund = 'Wo dieses Mainboard die Einstellungen ablegt, ist noch nicht bekannt.'; return }
        $w = ConvertTo-Tabelle $w
        $volt = @{}; $auto = @()
        foreach ($s in @(Get-DiagnoseSchienen)) {
            $id = [string]$s.id
            if ($null -eq $w[$id]) { continue }
            if ([int]$w[$id] -gt 0) { $volt[$id] = [int]$w[$id] / 1000.0 } elseif ([int]$w[$id] -eq 0) { $auto += $id }
        }
        $widerspruch = Get-BiosWiderspruch $volt
        if ($widerspruch) { throw $widerspruch }
        # Was die Riegel melden, liegt wirklich an und gilt vor dem, was im BIOS steht.
        $v.biosVolt = $volt
        $v.auto = @($auto | Where-Object { $null -eq $v.riegel[$_] })
        $v.bios = @{ ngu = [int]$w.ngu; d2d = [int]$w.d2d }
        $takte = @(foreach ($x in @(@('NGU', $v.bios.ngu), @('D2D', $v.bios.d2d))) { if ([int]$x[1] -gt 0) { [string]$x[0] + ' x' + $x[1] } else { [string]$x[0] + ' Auto' } }) -join ', '
        $v.biosText = 'BIOS-Einstellungen gelesen: ' + (@(@((Format-VoltListe $volt), $takte) | Where-Object { $_ }) -join ', ') + $(if ($auto.Count -gt 0) { ', auf Auto: ' + (@($auto | ForEach-Object { Get-SchienenName $_ }) -join ', ') }) + '.'
        if ([string]$w.stelle) { $v.biosText += ' VccSA: ' + $(if ([int]$w.vccsa -lt 0) { 'nicht zuzuordnen, ' }) + $w.stelle + '.' }
        if ($v.biosText -ne $alt) { Write-Log 'info' $v.biosText }
    } catch {
        $v.biosGrund = Get-Grundmeldung $_
        Write-Log 'warnung' ('BIOS-Einstellungen: ' + $v.biosGrund)
    }
}

# VccDDQ, VccCLK und VccIOG, wie der Prozessor sie gerade eingestellt hat ([IntelSpeicher]::Regler). Ob die Stellen dafür stimmen, prüft
# CoreStep selbst: Zwei der drei müssen im BIOS fest eingestellt sein und dort genauso stehen. Das merkt es sich für diesen Prozessor, dann
# gelten alle drei. geprueft: Diese standen selbst schon einmal wie im BIOS. Ein Lesefehler lässt stehen, was in dieser Sitzung gelesen ist.
function Update-ProzessorVolt {
    $v = $Script:Volt
    $v.prozGrund = ''
    if ((Get-CpuModell) -ne 198 -or -not $Script:NativeOk -or -not (Test-PawnIo)) { return }
    $text = ''; $stufe = 'info'
    try {
        Initialize-IntelSpeicher
        $r = ConvertTo-Tabelle ([IntelSpeicher]::Regler())
        $ist = @{}; $passt = @(); $anders = @()
        foreach ($k in $Script:ProzessorSchienen) {
            $ist[$k] = [Math]::Round([double]$r[$k] / 1000.0, 3)
            if ($null -eq $v.biosVolt[$k]) { continue }
            # Die Regler haben Stufen von 2,6 oder 3,9 mV, der Wert im BIOS liegt meist dazwischen.
            if ([Math]::Abs([double]$ist[$k] - [double]$v.biosVolt[$k]) -lt 0.0055) { $passt += $k } else { $anders += $k }
        }
        $gelesen = (Format-VoltListe $ist) + ' (' + [string]$r.Roh + ')'
        $stellen = Read-Json $Pfade.IntelRegler
        $namen = @()
        if ($stellen -is [hashtable] -and [string]$stellen.cpu -eq [string]$Cpu.name) { $namen = @(@($stellen.namen) | Where-Object { $_ } | ForEach-Object { [string]$_ }) }
        # Zwei auf einmal sind kein Zufall mehr. Ist das einmal so gewesen, zählt danach jede für sich dazu.
        $neu = @($passt | Where-Object { $namen -notcontains $_ })
        if ($neu.Count -ge 2 -or ($neu.Count -gt 0 -and $namen.Count -gt 0)) {
            $namen += $neu
            Write-Log 'info' ('Spannungen aus dem Prozessor: Die Stelle stimmt für ' + (@($neu | ForEach-Object { Get-SchienenName $_ }) -join ', ') + ', dort steht derselbe Wert wie im BIOS.')
            try { Write-Json $Pfade.IntelRegler @{ cpu = [string]$Cpu.name; zeit = (Get-Zeitstempel); namen = $namen; gelesen = $gelesen } } catch { }
        }
        $v.geprueft = $namen
        $v.prozessor = @{}; $v.anders = @()
        if ($namen.Count -gt 0) {
            $text = 'Spannungen aus dem Prozessor: ' + $gelesen + '.'
            foreach ($k in $Script:ProzessorSchienen) { if ([double]$ist[$k] -ge 0.5 -and [double]$ist[$k] -le 1.5) { $v.prozessor[$k] = $ist[$k] } }
            foreach ($k in $anders) {
                if ($null -eq $v.prozessor[$k]) { continue }
                $satz = (Get-SchienenName $k) + ' steht im BIOS auf ' + (Format-Volt ([double]$v.biosVolt[$k])) + ', der Prozessor nennt aber ' + (Format-Volt ([double]$ist[$k])) + '.' + (Get-BypassHinweis $k)
                $v.anders += @{ id = $k; text = $satz }
                $text += ' ' + $satz; $stufe = 'warnung'
            }
        } elseif ($anders.Count -gt 0) {
            $v.prozGrund = 'Was der Prozessor nennt, passt nicht zum BIOS: ' + (@($anders | ForEach-Object { (Get-SchienenName $_) + ' ' + (Format-Volt ([double]$ist[$_])) + ' statt ' + (Format-Volt ([double]$v.biosVolt[$_])) }) -join ', ') + '.'
            $text = 'Spannungen aus dem Prozessor zählen nicht: ' + $gelesen + '. ' + $v.prozGrund; $stufe = 'warnung'
        } else { $text = 'Spannungen aus dem Prozessor, noch ungeprüft: ' + $gelesen + '. Zum Prüfen müssen zwei davon im BIOS fest eingestellt sein.' }
    } catch {
        $grund = Get-Grundmeldung $_
        if ($v.prozessor.Count -eq 0) { $v.prozGrund = $grund }
        $text = 'Spannungen aus dem Prozessor: ' + $grund; $stufe = 'warnung'
    }
    if ($text -ne $v.prozText) { $v.prozText = $text; $Script:BuchVersion++; Write-Log $stufe $text }
}

# Ein fester Wert greift bei diesen dreien erst mit einer zweiten Einstellung im BIOS. Ihr Name steht im Tipp zur Spannung.
function Get-BypassHinweis([string]$id) {
    $s = Get-Schiene $id
    if ($null -ne $s -and [string]$s.tipp -match '„([^“]+ Bypass)“') { return (' Womöglich steht im BIOS „' + [string]$Matches[1] + '“ nicht auf Disabled.') }
    return ''
}

# Kommt die Änderung, die gleich gemessen werden soll, im Prozessor nicht an, mäße der Lauf dasselbe noch einmal. Das gilt nur bei Spannungen,
# deren Stelle selbst geprüft ist, sonst bleibt es beim Hinweis auf der Seite. Rückgabe: leer oder der Satz dazu
function Get-VoltOhneWirkung($a) {
    if ([string]$a.einheit -ne 'V' -or $null -eq $a.von -or $null -eq $a.nach -or @($Script:Volt.geprueft) -notcontains [string]$a.was) { return '' }
    $ist = $Script:Volt.prozessor[[string]$a.was]
    if ($null -eq $ist -or [Math]::Abs([double]$ist - [double]$a.nach) -lt 0.0055 -or [Math]::Abs([double]$ist - [double]$a.von) -ge 0.0055) { return '' }
    return ('Der neue Wert für ' + [string]$a.name + ' kommt nicht an: Im Prozessor sind weiter ' + (Format-Volt ([double]$ist)) + ' eingestellt.' + (Get-BypassHinweis ([string]$a.was)))
}

# Nach einem misslungenen Start setzt das Board vorübergehend sichere Werte ein, gespeichert bleiben die eingestellten. Dann zählt nichts
# davon. Der Sensorchip misst leicht daneben, deshalb gelten hier erst 50 mV als Widerspruch.
function Get-BiosWiderspruch($volt) {
    $v = $Script:Volt
    $teile = @()
    foreach ($k in @('vdd2', 'vnnaon')) {
        if ($null -ne $volt[$k] -and $null -ne $v.gemessen[$k] -and [Math]::Abs([double]$volt[$k] - [double]$v.gemessen[$k]) -gt 0.05) { $teile += ((Get-SchienenName $k) + ' steht auf ' + (Format-Volt ([double]$volt[$k])) + ', gemessen sind ' + (Format-Volt ([double]$v.gemessen[$k]))) }
    }
    # Beide zusammen, denn welcher der zwei Werte im BIOS VDD und welcher VDDQ ist, ist nur aus der Reihenfolge im Menü geschlossen.
    $namen = @('dram_vdd', 'dram_vddq')
    if (@($namen | Where-Object { $null -eq $volt[$_] -or $null -eq $v.riegel[$_] }).Count -eq 0) {
        $a = @($namen | ForEach-Object { ([double]$volt[$_]).ToString('0.000', $Script:Deutsch) } | Sort-Object) -join ' und '
        $b = @($namen | ForEach-Object { ([double]$v.riegel[$_]).ToString('0.000', $Script:Deutsch) } | Sort-Object) -join ' und '
        if ($a -ne $b) { $teile += ('DRAM VDD und VDDQ stehen auf ' + $a + ' V, in den RAM-Riegeln auf ' + $b + ' V') }
    }
    if ($teile.Count -eq 0) { return '' }
    return 'Das Board läuft gerade nicht mit den gespeicherten Einstellungen: ' + ($teile -join '; ') + '.'
}

# DRAM VDD und VDDQ ändern sich nur im BIOS. Ein Lesefehler lässt deshalb stehen, was in dieser Sitzung schon gelesen ist.
function Update-RamVolt {
    $v = $Script:Volt
    try {
        if (-not (Test-Path -LiteralPath $Pfade.SmbusModul)) { throw 'SmbusI801.bin fehlt im Ordner „werkzeuge“ des Programmordners.' }
        $r = ConvertTo-Tabelle ([IntelSpannung]::Ram($Pfade.SmbusModul))
        $werte = @{}
        $grund = [string]$r.grund
        foreach ($x in @(@('dram_vdd', $r.vdd), @('dram_vddq', $r.vddq))) {
            $mv = @($x[1] | ForEach-Object { [int]$_ } | Sort-Object -Unique)
            if ($mv.Count -gt 1 -and -not $grund) { $grund = 'Die RAM-Riegel sind verschieden eingestellt.' }
            if ($mv.Count -gt 0) { $werte[$x[0]] = $mv[0] / 1000.0 }
        }
        $anders = ([string]$r.roh -ne [string]$v.ramRoh)
        $v.ramRoh = [string]$r.roh
        if ($grund) { throw $grund }
        $v.riegel = $werte
        $v.ramGrund = ''
        if ($anders) { Write-Log 'info' ('Spannungen aus den RAM-Riegeln: ' + (Format-VoltListe $werte) + ' (' + $v.ramRoh + ').') }
    } catch {
        $grund = Get-Grundmeldung $_
        if ($grund -ne $v.ramGrund) { Write-Log 'warnung' ('RAM-Riegel: ' + $grund + $(if ($v.ramRoh) { ' (' + $v.ramRoh + ')' })) }
        if ($v.riegel.Count -eq 0) { $v.ramGrund = $grund }
    }
    Set-GeleseneVolt
}

# Eine Probe vom Sensorchip, es gilt die mittlere der letzten fünfzehn. Während ein Test läuft, kommt keine dazu: So sind alle Werte im
# Leerlauf gemessen und lassen sich vergleichen.
function Update-ChipVolt {
    $v = $Script:Volt
    if ($null -eq $v.brett) { return }
    $namen = @($v.brett.Keys | Sort-Object)
    $werte = [IntelSpannung]::ChipLesen([int[]]@(foreach ($n in $namen) { $v.brett[$n][0] }))
    if ($null -eq $werte) { return }
    for ($i = 0; $i -lt $namen.Count; $i++) {
        $n = $namen[$i]
        $volt = [int]$werte[$i] * [int]$v.brett[$n][1] * [double]$v.brett[$n][2] / 1000.0
        if ($volt -lt 0.4 -or $volt -gt 2.2) { continue }
        $proben = @(@($v.proben[$n]) + $volt | Where-Object { $null -ne $_ } | Select-Object -Last 15)
        $v.proben[$n] = $proben
        $sortiert = @($proben | Sort-Object)
        $v.gemessen[$n] = [Math]::Round([double]$sortiert[[int][Math]::Floor($sortiert.Count / 2)], 3)
    }
}

function Step-Volt {
    $v = $Script:Volt
    if ($null -eq $v.brett -or $Script:WachAktiv) { return }
    try { Update-ChipVolt; $v.fehler = 0 } catch {
        $v.fehler = [int]$v.fehler + 1
        if ($v.fehler -lt 5) { return }
        $v.brett = $null
        if ($v.gemessen.Count -eq 0) { $v.chipGrund = Get-Grundmeldung $_ }
        Write-Log 'warnung' ('Sensorchip: ' + (Get-Grundmeldung $_))
    }
}

# Was gerade anliegt: vom Sensorchip gemessen oder vom Prozessor genannt
function Get-LiveVolt {
    $w = $Script:Volt.gemessen.Clone()
    foreach ($k in @($Script:Volt.prozessor.Keys)) { $w[[string]$k] = $Script:Volt.prozessor[$k] }
    return $w
}

# Steht eine Spannung auf Auto, bestimmt das Board den Wert. Dann gilt, was gerade anliegt, gerundet auf die Stufen im BIOS-Menü, in der
# Mitte nach oben, denn der Chip misst eher zu wenig. Rückgabe: V je Spannung, was keinen Wert hat, fehlt
function Get-AutoVolt($auto = $Script:Volt.auto, $gemessen = (Get-LiveVolt)) {
    $w = @{}
    $fest = $Script:AutoWerte[[string]$Script:Volt.board]
    foreach ($k in @($auto)) {
        if (-not $k) { continue }
        if ($gemessen -is [hashtable] -and $null -ne $gemessen[$k]) { $stufe = [int]$Script:BiosStufen[$k] / 1000.0; $w[$k] = [Math]::Round([Math]::Floor([double]$gemessen[$k] / $stufe + 0.5001) * $stufe, 3) }
        elseif ($fest -and $null -ne $fest[$k]) { $w[$k] = [double]$fest[$k] }
    }
    return $w
}

function Format-Auto($volt) {
    if ($null -eq $volt) { return 'Auto' }
    return ('Auto (' + (Format-Volt $volt) + ')')
}

function Format-VoltListe($werte) {
    return (@(foreach ($s in @(Get-DiagnoseSchienen)) { if ($null -ne $werte[[string]$s.id]) { [string]$s.name + ' ' + (Format-Volt ([double]$werte[[string]$s.id])) } }) -join ', ')
}

# Gelesenes gilt vor Eingetragenem, und was im BIOS auf Auto steht, hat keinen eingestellten Wert. Ist etwas diesmal nicht lesbar, fällt es
# weg: Es könnte veraltet sein. NGU, D2D und die Spannungen gelten seit dem letzten Start von Windows, also auch für die Tests seitdem.
function Set-GeleseneVolt {
    $v = $Script:Volt
    $v.gelesen = @{}; $v.quelle = @{}
    foreach ($k in @($v.biosVolt.Keys)) { $v.gelesen[[string]$k] = $v.biosVolt[$k]; $v.quelle[[string]$k] = 'bios' }
    foreach ($k in @($v.riegel.Keys)) { $v.gelesen[[string]$k] = $v.riegel[$k]; $v.quelle[[string]$k] = 'riegel' }
    if ($null -eq $Script:Buch) { return }
    $alt = $Script:Buch.spannungen
    $neu = @{}
    foreach ($k in @($alt.Keys)) { if (@($Script:Buch.gelesen) -notcontains [string]$k -and @($v.auto) -notcontains [string]$k) { $neu[[string]$k] = $alt[$k] } }
    foreach ($k in @($v.gelesen.Keys)) { $neu[[string]$k] = $v.gelesen[$k] }
    $namen = @($v.gelesen.Keys | ForEach-Object { [string]$_ } | Sort-Object)
    $anders = ($alt.Count -ne $neu.Count -or ($namen -join ',') -ne ((@($Script:Buch.gelesen) | Sort-Object) -join ','))
    foreach ($k in @($neu.Keys)) { if ($null -eq $alt[$k] -or [Math]::Abs([double]$alt[$k] - [double]$neu[$k]) -gt 0.0005) { $anders = $true } }
    if ($v.gelesen.Count -gt 0 -and (Update-BuchSeitStart (Get-BuchGelesen $neu))) { $anders = $true }
    if (-not $anders) { return }
    $Script:Buch.gelesen = $namen
    $Script:Buch.spannungen = $neu
    Save-Laufbuch
}

# Was eine Einstellung im Laufbuch davon weiß
function Get-BuchGelesen($spannungen) {
    $w = @{ spannungen = $spannungen }
    if ($Script:Volt.bios) {
        $w.auto = @($Script:Volt.auto)
        foreach ($k in @('ngu', 'd2d')) { if ([int]$Script:Volt.bios[$k] -gt 0) { $w[$k] = [int]$Script:Volt.bios[$k] } }
    }
    return $w
}

# Passt, was gelesen ist, zu dem, was gleich gemessen werden soll? auto: Diese Spannungen sollen auf Auto stehen. Ist der Wert bekannt, der
# dort anlag, darf er stattdessen auch fest eingestellt sein. Rückgabe: leer oder der Widerspruch.
function Get-VoltWiderspruch($soll, $auto = @()) {
    foreach ($k in @($Script:Volt.gelesen.Keys | Sort-Object)) {
        $ist = [double]$Script:Volt.gelesen[$k]
        $satz = (Get-SchienenName $k) + $(if ([string]$Script:Volt.quelle[$k] -eq 'riegel') { ' steht laut RAM-Riegel auf ' } else { ' steht im BIOS auf ' }) + (Format-Volt $ist) + ', nicht auf '
        if (@($auto) -contains [string]$k) { if ($null -eq $soll[$k] -or [Math]::Abs($ist - [double]$soll[$k]) -gt 0.0101) { return ($satz + 'Auto.') } }
        elseif ($null -ne $soll[$k] -and [Math]::Abs($ist - [double]$soll[$k]) -gt 0.0026) { return ($satz + (Format-Volt ([double]$soll[$k])) + '.') }
    }
    foreach ($k in @($Script:Volt.auto)) { if ($k -and $null -ne $soll[$k] -and @($auto) -notcontains $k) { return ((Get-SchienenName $k) + ' steht im BIOS auf Auto, nicht auf ' + (Format-Volt ([double]$soll[$k])) + '.') } }
    return ''
}

# ============================================================== Riegel und Speicherkanal eines Fehlers (Intel)

# Riegel laut Windows. controller: der Speichercontroller, an dem der Steckplatz hängt, -1 wenn der Name ihn nicht verrät. Windows
# nennt ihn oft direkt („Controller1-DIMM1“), sonst steht der Buchstabe des Kanals da: A gehört zu Controller 0, B zu 1. Gibt es
# Buchstaben bis D, sind es A und B sowie C und D.
# Manche Boards nennen für alle Riegel denselben Controller („Controller0-ChannelA-DIMM1“ und „Controller0-ChannelB-DIMM1“), obwohl
# jeder an seinem eigenen hängt. Sind beide Controller belegt, gilt dann der Buchstabe, vermerkt als angenommen.
function Get-RiegelListe {
    if ($null -ne $Script:RiegelListe) { return $Script:RiegelListe }
    $roh = @()
    try { $roh = @(Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop | Where-Object { [double]$_.Capacity -gt 0 }) } catch { }
    $weit = $false
    $liste = @(foreach ($m in $roh) {
        $platz = ([string]$m.DeviceLocator).Trim()
        $c = -1
        $buchstabe = ''
        foreach ($text in @($platz, [string]$m.BankLabel)) {
            if ($c -lt 0 -and $text -match '(?i)controller\s*[_-]?\s*(\d)') { $c = [int]$Matches[1] }
            if (-not $buchstabe -and $text -match '(?i)(?:channel|dimm|ddr\d)[\s_-]*([A-D])(?![A-Za-z])') { $buchstabe = $Matches[1].ToUpper() }
        }
        if ($c -gt 1) { $c = -1 }
        if (@('C', 'D') -contains $buchstabe) { $weit = $true }
        $rang = ''
        $n = [int]$m.Attributes -band 15
        if ($n -eq 1) { $rang = 'Single Rank' } elseif ($n -eq 2) { $rang = 'Dual Rank' }
        @{ steckplatz = $platz; teil = ([string]$m.PartNumber).Trim(); bytes = [double]$m.Capacity; kapazitaet = (Format-Gb ([double]$m.Capacity)); rang = $rang; controller = $c; buchstabe = $buchstabe }
    })
    foreach ($x in $liste) {
        if ([int]$x.controller -ge 0 -or -not $x.buchstabe) { continue }
        $i = 'ABCD'.IndexOf([string]$x.buchstabe)
        if ($weit) { $i = [int][Math]::Floor($i / 2) }
        $x.controller = $i
    }
    if ($liste.Count -gt 1 -and [int]$liste[0].controller -ge 0 -and @($liste | Where-Object { [int]$_.controller -ne [int]$liste[0].controller }).Count -eq 0) {
        $beide = Test-BeideController
        if ($null -eq $beide) {
            # Noch kein Zugriff auf den Speichercontroller: Dann bleibt es offen, bis er da ist.
            foreach ($x in $liste) { $x.controller = -1 }
            return $liste
        }
        if ($beide) { Set-RiegelNachKanal $liste $weit }
    }
    $Script:RiegelListe = $liste
    return $liste
}

# Hängt an beiden Speichercontrollern ein Riegel? Nur dann haben beide eigene Laufzeiten (RTL). $null, wenn sie nicht lesbar sind.
function Test-BeideController {
    try {
        $null = Get-IntelSpeicher
        $rtl = @((ConvertTo-Tabelle ([IntelSpeicher]::Weitere())).rtl)
    } catch { return $null }
    return ((@($rtl[0]).Count + @($rtl[1]).Count) -gt 0 -and (@($rtl[2]).Count + @($rtl[3]).Count) -gt 0)
}

function Set-RiegelNachKanal($liste, [bool]$weit) {
    $nennt = [int]$liste[0].controller
    $nach = @(foreach ($x in $liste) { $i = -1; if ($x.buchstabe) { $i = 'ABCD'.IndexOf([string]$x.buchstabe); if ($weit) { $i = [int][Math]::Floor($i / 2) } }; $i })
    $klar = ($nach -notcontains -1 -and $nach -contains 0 -and $nach -contains 1)
    for ($i = 0; $i -lt $liste.Count; $i++) { $liste[$i].controller = -1; if ($klar) { $liste[$i].controller = $nach[$i]; $liste[$i].angenommen = $true } }
    $text = 'Riegel: Windows nennt für alle den Controller ' + $nennt + ', belegt sind aber beide. '
    if ($klar) { $text += 'Angenommen ist die Zuordnung nach dem Kanal: ' + (@($liste | ForEach-Object { [string]$_.steckplatz + ' an Controller ' + [int]$_.controller }) -join ', ') + '.' }
    else { $text += 'Welcher Riegel wo hängt, verraten die Namen nicht.' }
    Write-Log 'info' $text
}

function Format-Gb([double]$bytes) { return (($bytes / 1GB).ToString('0', $Script:Invariant) + ' GB') }

# Name der Steckplätze an Controller 0 und 1. Verrät Windows nicht, welcher wohin gehört, bleibt es beim Controller.
function Get-RiegelNamen {
    $liste = @(Get-RiegelListe)
    $bekannt = ($liste.Count -gt 0 -and @($liste | Where-Object { [int]$_.controller -lt 0 -or -not $_.steckplatz }).Count -eq 0)
    return @(foreach ($c in 0, 1) {
        $da = @($liste | Where-Object { [int]$_.controller -eq $c } | ForEach-Object { [string]$_.steckplatz })
        if ($bekannt -and $da.Count -gt 0) { $da -join ' oder ' } else { 'Speichercontroller ' + $c }
    })
}

# Warum sich Riegel hier gar nicht zuordnen lassen, sonst leer. Nur mit gleich viel Speicher an beiden Controllern wechseln sich die
# Kanäle überall gleich ab, und mit einem einzigen Riegel gibt es nichts zuzuordnen. gemeinsam: Alle hängen an einem Controller.
function Get-RiegelHindernis {
    $liste = @(Get-RiegelListe)
    if ($liste.Count -eq 0) { return 'anders' }
    if ($liste.Count -eq 1) { return 'einer' }
    if (@($liste | Where-Object { [int]$_.controller -lt 0 }).Count -gt 0) {
        if ($liste.Count % 2 -eq 0 -and @($liste | ForEach-Object { [double]$_.bytes } | Sort-Object -Unique).Count -eq 1) { return '' }
        return 'ungleich'
    }
    $je = @(0.0, 0.0)
    foreach ($x in $liste) { $je[[int]$x.controller] += [double]$x.bytes }
    if ($je[0] -eq 0 -or $je[1] -eq 0) { return 'gemeinsam' }
    if ($je[0] -ne $je[1]) { return 'ungleich' }
    return ''
}

# Zuordnung der Stellen im Testbereich zu Riegel und Teilkanal. Gemessen wird sie einmal je Programmstart, vor dem Prüfprogramm, und
# dauert ein bis zwei Sekunden. $null auf Prozessoren, bei denen das nicht geht.
#   karte, teilkanal   siehe [IntelSpeicher]::Kanalkarte
#   namen              Steckplätze an Controller 0 und 1
#   angenommen         welcher Steckplatz an welchem Controller hängt, folgt nur aus dem Buchstaben des Kanals
#   grund              warum es keine Zuordnung gibt, sonst leer
function Get-Kanalkarte {
    if ($null -ne $Script:Kanalkarte) { return $Script:Kanalkarte }
    if (-not $Cpu.intel -or (Get-CpuModell) -ne 198 -or -not (Test-Path -LiteralPath $Pfade.DiagnoseExe)) { return $null }
    $k = @{ karte = ''; teilkanal = $false; namen = @(Get-RiegelNamen); grund = (Get-RiegelHindernis); angenommen = (@(Get-RiegelListe | Where-Object { $_.angenommen }).Count -gt 0) }
    $text = 'Zuordnung der Adressen zu den Riegeln: '
    if ($k.grund) { Write-Log 'info' ($text + 'keine (' + $k.grund + ')') }
    else {
        try {
            $null = Get-IntelSpeicher
            $r = ConvertTo-Tabelle ([IntelSpeicher]::Kanalkarte($Pfade.DiagnoseExe, 1024))
            $k.karte = [string]$r.karte
            $k.teilkanal = [bool]$r.teilkanal
            $k.grund = [string]$r.grund
            if (-not $k.karte) { $text += 'keine (' + $k.grund + ')' }
            else { $text += $k.karte + ', gemessen in ' + [int]$r.dauer + ' ms mit ' + [int]$r.seiten + ' Seiten'; if (-not $k.teilkanal) { $text += ', nur der Controller' } }
        } catch {
            $k.grund = 'zugriff'
            $text += $_.Exception.Message
        }
        Write-Log 'info' $text
    }
    # Was sich bis zum nächsten Test ändern kann, wird dort noch einmal versucht.
    if (@('speicher', 'unklar', 'zugriff') -notcontains $k.grund) { $Script:Kanalkarte = $k }
    return $k
}

# Was davon zu einer Messung gespeichert wird
function Get-KanalInfo($k) {
    if ($null -eq $k) { return $null }
    return @{ namen = @($k.namen); teilkanal = [bool]$k.teilkanal; grund = [string]$k.grund; angenommen = [bool]$k.angenommen; hinweis = '' }
}

# Kanal einer Stelle des Testbereichs, 0 bis 3, -1 ohne Zuordnung. Bit 1 ist der Controller, Bit 0 der Teilkanal.
function Get-KanalVon($k, [long]$stelle) {
    if ($null -eq $k -or -not $k.karte) { return -1 }
    $ziffern = [string]$k.karte
    $kanal = [int]$ziffern.Substring(0, 1)
    for ($b = 1; $b -lt 16; $b++) { if ((($stelle -shr ($b + 5)) -band 1) -eq 1) { $kanal = $kanal -bxor [int]$ziffern.Substring($b, 1) } }
    return $kanal
}

# „Controller1-DIMM1, Teilkanal 0“, leer ohne Zuordnung
function Format-Kanal($info, [int]$kanal) {
    if ($null -eq $info -or $kanal -lt 0 -or @($info.namen).Count -lt 2) { return '' }
    $text = [string]@($info.namen)[[int][Math]::Floor($kanal / 2)]
    if ($info.teilkanal) { $text += ', Teilkanal ' + ($kanal % 2) }
    return $text
}

# „dem Riegel in Controller1-DIMM1“, für Sätze
function Format-RiegelOrt([string]$name) {
    if ($name -match '^Speichercontroller') { return ('dem Riegel an ' + $name) }
    if ($name -match ' oder ') { return ('einem der Riegel in ' + $name) }
    return ('dem Riegel in ' + $name)
}

# Riegel und Kanal zum ersten Fehler des RAM-Tests. Auch dessen Bereiche beginnen auf 2-MB-Grenzen.
function Add-FehlerKanal($stand, $karte) {
    $f = $stand.ersterFehler
    if ($null -eq $f -or $null -eq $karte) { return }
    $f.kanal = -1
    if ($stand.grosseSeiten -eq $true) { $f.kanal = Get-KanalVon $karte ([long]$f.stelle) }
    $f.kanalInfo = Get-KanalInfo $karte
    $f.riegel = Format-Kanal $f.kanalInfo $f.kanal
    $f.kanalInfo.hinweis = Get-KanalHinweis $f.kanalInfo ($stand.grosseSeiten -eq $false)
}

# Ereignisse einer Stelle des Weges je Teilkanal, $null ohne Zuordnung
function Get-KanalZahl($stand, [string]$id) {
    if ($null -eq $stand -or $null -eq $stand.kanaele) { return $null }
    $je = @(0, 0, 0, 0)
    for ($art = 0; $art -lt 7; $art++) {
        if ([string]$Script:DiagnoseArten[$art] -ne $id) { continue }
        $z = @($stand.kanaele[$art])
        for ($i = 0; $i -lt 4; $i++) { $je[$i] += [int]$z[$i] }
    }
    return $je
}

# Der eine Teilkanal, auf dem mindestens der Anteil $ab der Ereignisse lag, sonst -1
function Get-Hauptkanal($je, [double]$ab) {
    if ($null -eq $je) { return -1 }
    $summe = 0; $bester = 0
    for ($i = 0; $i -lt 4; $i++) { $summe += [int]$je[$i]; if ([int]$je[$i] -gt [int]$je[$bester]) { $bester = $i } }
    if ($summe -eq 0 -or [int]$je[$bester] -lt $ab * $summe) { return -1 }
    return $bester
}

# Frühere Läufe, die etwas über den Riegel sagen: Messungen der Diagnose mit derselben Stelle des Weges, beim Lesen auch der RAM-Test.
# Zwischen zwei Änderungen an den Riegeln, davor und danach stecken sie anders. $dabei: Kennung des Laufs, um den es geht, er zählt extra.
function Get-RiegelSpur([string]$id, $info, [string]$zeit, [string]$dabei) {
    $r = @{ je = @(0, 0); laeufe = 0; seit = $null }
    $lauf = ConvertFrom-Zeitstempel $zeit
    if ($null -eq $lauf -or $null -eq $info) { return $r }
    $ab = $lauf.AddDays(-14)
    $bis = $null
    $namen = @($info.namen) -join '|'
    $quellen = @()
    foreach ($e in @(Read-DiagnoseLaeufe)) {
        if ($e.aenderung -and [string]$e.aenderung.was -eq 'riegel') {
            $z = ConvertFrom-Zeitstempel $e.zeit
            if ($z -and $z -le $lauf) { if ($z -gt $ab) { $ab = $z } } elseif ($z -and ($null -eq $bis -or $z -lt $bis)) { $bis = $z }
        }
        if ([string]$e.id -eq $dabei -or $null -eq $e.kanal -or (@($e.kanal.namen) -join '|') -ne $namen) { continue }
        $z = Get-KanalZahl $e.stand $id
        if ($null -ne $z) { $quellen += ,@{ zeit = [string]$e.zeit; je = @(([int]$z[0] + [int]$z[1]), ([int]$z[2] + [int]$z[3])) } }
    }
    if ($id -eq 'lesen') {
        foreach ($f in @($Script:Fehlschlaege.liste.ToArray())) {
            if ([string]$f.typ -ne 'DATEN' -or [string]$f.lauf -eq $dabei -or $null -eq $f.kanal -or [int]$f.kanal -lt 0 -or (@($f.kanalInfo.namen) -join '|') -ne $namen) { continue }
            $n = @(0, 0)
            $n[[int][Math]::Floor([int]$f.kanal / 2)] = 1
            $quellen += ,@{ zeit = [string]$f.zeit; je = $n }
        }
    }
    foreach ($q in $quellen) {
        $z = ConvertFrom-Zeitstempel $q.zeit
        if ($null -eq $z -or $z -lt $ab -or ($null -ne $bis -and $z -ge $bis) -or [int]$q.je[0] + [int]$q.je[1] -eq 0) { continue }
        $r.je[0] += [int]$q.je[0]
        $r.je[1] += [int]$q.je[1]
        $r.laeufe++
        if ($null -eq $r.seit -or $z -lt $r.seit) { $r.seit = $z }
    }
    return $r
}

# Trifft es einen der beiden Riegel? $je: Ereignisse je Teilkanal in diesem Lauf, $spur: die früheren. text: ein Satz oder zwei. name und
# anderer: wenn es bisher nur einer war oder der Unterschied kein Zufall mehr ist. sicher: weniger als 5 % Zufall
function Get-RiegelBefund($info, $je, $spur) {
    $r = @{ text = ''; name = ''; anderer = ''; sicher = $false }
    if ($null -eq $info -or $null -eq $je) { return $r }
    $a = [int]$je[0] + [int]$je[1]
    $b = [int]$je[2] + [int]$je[3]
    if ($a + $b -eq 0) { return $r }
    $mehr = ''
    if ($spur -and [int]$spur.laeufe -gt 0) {
        $a += [int]$spur.je[0]
        $b += [int]$spur.je[1]
        $mehr = ' in ' + ([int]$spur.laeufe + 1) + ' Läufen'
        if ($spur.seit) { $mehr += ' seit dem ' + $spur.seit.ToString('dd.MM.', $Script:Invariant) }
    }
    $namen = @($info.namen)
    $n = $a + $b
    $c = 0
    if ($b -gt $a) { $c = 1 }
    $meist = [Math]::Max($a, $b)
    # Zwei Riegel: Wie oft träfe es durch Zufall einen von beiden mindestens so oft?
    $p = Get-KernZufall $meist $n 0.5 2
    $r.sicher = $p -lt 0.05
    if ($meist -lt $n -and -not $r.sicher) {
        $r.text = 'Die Fehler' + $mehr + ' verteilen sich auf beide Riegel: ' + $a + ' auf ' + $namen[0] + ', ' + $b + ' auf ' + $namen[1] + '.'
        if ($n -ge 6) { $r.text += ' Das spricht gegen einen einzelnen schwachen Riegel und eher für etwas Gemeinsames, etwa eine Spannung des Speichercontrollers.' }
        return $r
    }
    $r.name = [string]$namen[$c]
    $r.anderer = [string]$namen[1 - $c]
    if ($n -eq 1) { $r.text = 'Der Fehler lag auf ' + (Format-RiegelOrt $r.name) + '.'; return $r }
    if ($meist -lt $n) { $r.text = [string]$meist + ' von ' + $n + ' Fehlern' + $mehr } elseif ($n -eq 2) { $r.text = 'Beide Fehler' + $mehr } else { $r.text = 'Alle ' + $n + ' Fehler' + $mehr }
    $r.text += ' lagen auf ' + (Format-RiegelOrt $r.name) + '. Zufällig käme das in ' + (Format-Zufall $p) + ' der Fälle vor'
    if ($r.sicher) { $r.text += ': Die Schwachstelle sitzt im Riegel, in seinem Steckplatz oder im Speichercontroller davor.' } else { $r.text += ', sicher ist es also noch nicht.' }
    return $r
}

# Steht der Riegel schon in einem anderen Satz, etwa bei der Datenleitung?
function Test-RiegelGenannt([string]$text, $riegel) { return ([string]$riegel.name -ne '' -and $text.Contains([string]$riegel.name)) }

# Eine dauerhaft falsche Zelle liegt sicher auf diesem Riegel, dazu braucht es keinen zweiten Fehler. Welcher Steckplatz an welchem
# Controller hängt, sagt aber nur der Name von Windows. Vor einem Kauf zeigt es deshalb erst eine Messung ohne ihn.
function Get-RiegelErsatz($riegel) {
    if ($null -eq $riegel -or -not $riegel.name) { return 'Jeden Riegel einzeln messen und den defekten tauschen.' }
    $satz = 'Die defekte Zelle liegt auf ' + (Format-RiegelOrt $riegel.name) + '. '
    if ([string]$riegel.name -match ' oder ') { return ($satz + 'Beide einzeln messen und den defekten ersetzen.') }
    if ([string]$riegel.name -match '^Speichercontroller') { return ($satz + 'Jeden Riegel einzeln messen und den defekten ersetzen.') }
    return ($satz + 'Vor dem Ersetzen diesen Riegel herausnehmen und nur mit dem anderen messen: Sind die Fehler weg, ist es der richtige.')
}

# Ist der Riegel bekannt, zeigt ein Tausch, ob er es ist oder der Platz, an dem er steckt.
function Get-RiegelTausch($riegel, [string]$davor) {
    return ($davor + ': Riegel herausnehmen, Kontakte reinigen, vertauscht wieder einsetzen und noch einmal messen. Liegen die Fehler danach auf ' + $riegel.anderer + ', ist es der Riegel. Bleiben sie auf ' + $riegel.name + ', liegt es an dieser Seite: Steckplatz, Board, Sitz der CPU im Sockel oder ihr Speichercontroller.')
}

# Die Spannungen der RAM-Chips lassen sich bei manchen Boards je Riegel einstellen: Dann genügt der auffällige.
function Add-RiegelTipp($rat, $riegel) {
    if ($null -eq $riegel -or -not $riegel.name -or [string]$riegel.name -match '^Speichercontroller') { return }
    foreach ($r in @($rat)) { if (@('dram_vddq', 'dram_vdd') -contains [string]$r.schiene -and -not $r.tipp) { $r.tipp = 'Lässt sich der Wert im BIOS je Riegel einstellen, genügt der Riegel in ' + $riegel.name + '. ASUS: „PMIC Voltages“ auf „By per PMIC“.' } }
}

# Warum es zu einer Messung keinen Riegel gibt und was sich tun lässt, oder dass die Zuordnung nur angenommen ist. Sonst leer.
# $klein: Das Prüfprogramm bekam keine großen Seiten.
function Get-KanalHinweis($info, [bool]$klein) {
    if ($null -eq $info) { return '' }
    $grund = [string]$info.grund
    if (-not $grund -and $klein) { $grund = 'speicher' }
    switch ($grund) {
        ''         { if ($info.angenommen) { return 'Windows nennt für alle Steckplätze denselben Controller, deshalb gilt hier der Buchstabe des Kanals. Das ist nur angenommen: Vor einem Kauf ohne den verdächtigen Riegel messen. Sind die Fehler weg, war er es.' }; return '' }
        'einer'    { return '' }
        'gemeinsam' { return 'Alle Riegel hängen am selben Speichercontroller, deshalb lässt sich ein Fehler keinem einzelnen zuordnen. Bei zwei Riegeln gehört je einer an jeden Kanal, sonst fehlt die halbe Bandbreite. Welche Steckplätze das sind, steht im Handbuch des Boards.' }
        'recht'    { return 'Zu welchem Riegel ein Fehler gehört, zeigt CoreStep nur mit großen Speicherseiten. Dafür fehlte bei diesem Test das Windows-Recht „Sperren von Seiten im Speicher“. Unter „Einrichtung“ lässt es sich eintragen, es gilt nach dem nächsten Ab- und Anmelden.' }
        'speicher' { return 'Zu welchem Riegel ein Fehler gehört, zeigt CoreStep nur mit großen Speicherseiten. Windows fand dafür nicht genug freien Speicher am Stück, nach einem Neustart klappt es eher.' }
        'unklar'   { return 'Der Riegel ließ sich diesmal nicht zuordnen, weil nebenher zu viel lief. Beim nächsten Start versucht es CoreStep noch einmal.' }
        'zugriff'  { return 'Zu welchem Riegel ein Fehler gehört, zeigt CoreStep nur mit Zugriff auf den Speichercontroller. Warum er fehlt, steht im Protokoll.' }
        'ungleich' { return 'Sind beide Speicherkanäle verschieden groß bestückt, lässt sich ein Fehler keinem Riegel zuordnen.' }
    }
    return 'Auf diesem PC lässt sich ein Fehler keinem Riegel zuordnen. Der Grund steht im Protokoll.'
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

# Dauer von VT3 mit großem Speicher in Minuten, 0 = ohne. Mit dem Code-Test prüft die Volllast nur mit ihm.
function Get-Vt3Minuten($einst) {
    if ([string]$einst.programm -eq 'codetest') { return 0 }
    return [int]$einst.automatik.vt3Minuten
}

# Ganze Volllastprüfung in Minuten.
function Get-VolllastGesamt($einst) { return ((Get-Vt3Minuten $einst) + (Get-VolllastMinuten $einst)) }

# Umfang für die Meldungen, etwa „40 min (30 min VT3 mit großem Speicher, danach 10 min die gewählten Tests)“.
function Get-VolllastUmfang($einst) {
    $vt3 = Get-Vt3Minuten $einst
    $rest = Get-VolllastMinuten $einst
    if ($vt3 -le 0) { return ([string]$rest + ' min') }
    if ($rest -le 0) { return ([string]$vt3 + ' min VT3 mit großem Speicher') }
    return ([string]($vt3 + $rest) + ' min (' + $vt3 + ' min VT3 mit großem Speicher, danach ' + $rest + ' min die gewählten Tests)')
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
        if (-not (Test-Path -LiteralPath $Pfade.P95)) { throw 'Prime95 fehlt. Unter „Einrichtung“ lässt es sich laden.' }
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

# y-cruncher meldet einen Fehler über mehrere Zeilen und nennt den Kern erst am Ende („Error(s) encountered on logical
# core 5.“). Liest bis zu 2 Sekunden weiter und fasst Fehlerart, Erklärung und logischen Prozessor in einer Zeile zusammen.
# $rest: Zeilen, die schon mit der ersten Fehlerzeile gelesen wurden.
function Get-YcFehlertext($job, [string]$zeile, $rest) {
    $zeilen = New-Object System.Collections.ArrayList
    [void]$zeilen.Add($zeile)
    foreach ($roh in @($rest)) { if ($null -ne $roh) { [void]$zeilen.Add(([string]$roh).Trim()) } }
    $bis = [DateTime]::Now.AddSeconds(2)
    while ((($zeilen.ToArray()) -join ' ') -notmatch '(?i)logical core\D{0,4}\d' -and [DateTime]::Now -lt $bis) {
        $beendet = $true
        try { $beendet = $job.prozess.HasExited } catch { }
        Start-Sleep -Milliseconds 100
        foreach ($roh in @(Read-LogNeu $job)) { if ($null -ne $roh) { [void]$zeilen.Add(([string]$roh).Trim()) } }
        if ($beendet) { break }
    }
    if ($job.logRest) { [void]$zeilen.Add(([string]$job.logRest).Trim()) }
    $art = ''
    $grund = ''
    $lp = $null
    foreach ($text in $zeilen.ToArray()) {
        if ($text -match '(?i)logical core\D{0,4}(\d+)') { if ($null -eq $lp) { $lp = [int]$Matches[1] }; continue }
        if ($text -match '(?i)exception encountered\s*:?\s*(.*)$') { if (-not $art) { $art = $Matches[1].Trim() }; continue }
        if ($text -eq '' -or $text -match '(?i)^running\b|^iteration\b|^in function|test speed|error\(s\)|errors? encountered|^failed\b|elapsed time') { continue }
        if (-not $grund) { $grund = $text.TrimEnd('.') }
    }
    $satz = $art
    if ($art -and $grund) { $satz = $art + ': ' + $grund } elseif ($grund) { $satz = $grund }
    if (-not $satz) { $satz = $zeile.TrimEnd('.') }
    if ($null -ne $lp) { $satz += (', logical core ' + $lp) }
    return $satz
}

# Speichergröße, mit der VT3 laut y-cruncher wirklich rechnet, etwa „706 MiB“; leer, wenn keine im Protokoll stand.
# $teile: alles mit einem Eintrag vt3Groesse, also Prozesse oder fertige Abschnitte.
function Get-Vt3Groesse($teile) {
    return ((@($teile) | Where-Object { $null -ne $_ -and $_.vt3Groesse } | ForEach-Object { [string]$_.vt3Groesse } | Sort-Object -Unique) -join ' und ')
}

# y-cruncher gibt Speicher je Thread an. Ohne Hyper-Threading ist das ein Kern.
function Get-JeThread {
    if ($Cpu.smt) { return 'je Thread' }
    return 'je Kern'
}

function Read-JobZeilen($job) {
    $neu = @(Read-LogNeu $job)
    for ($n = 0; $n -lt $neu.Count; $n++) {
        $zeile = ([string]$neu[$n]).Trim()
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
            elseif ($zeile -match '^\d+\s+([A-Za-z0-9]+)\s+.+?\s([0-9.]+\s*[KMG]iB)\s+(\S.*?(?:Integer|Float))\b') {
                if ($null -eq $job.testListe) { $job.testListe = @{} }
                $job.testListe[$Matches[1]] = @{ groesse = ($Matches[2] -replace '\s+', ' '); komponente = ($Matches[3] -replace '\s+', ' ') }
            }
            # Testliste im Protokollkopf, etwa „20  VT3   Vector Transform (v3)   706 MiB  AVX2 Float“; abgeschaltet steht dort „Disabled“.
            if ($zeile -match '\bVT3\b.*Vector Transform \(v3\)\s+([0-9.]+)\s*([KMG]iB)') { $job.vt3Groesse = $Matches[1].Replace('.', ',') + ' ' + $Matches[2] }
            # Rechentempo laut y-cruncher in Bit je Sekunde, etwa „Passed  Test Speed:  1.06 * 10^09  bits / sec“.
            if ($null -ne $job.tempoAnzahl -and $zeile -match 'Passed\s+Test Speed:\s*([0-9.]+)\s*\*\s*10\^([0-9]+)') {
                $job.tempoSumme = [double]$job.tempoSumme + [double]$Matches[1] * [Math]::Pow(10, [int]$Matches[2])
                $job.tempoAnzahl = [int]$job.tempoAnzahl + 1
            }
            if ($zeile -match '\bPassed\b') { $job.bestanden++ }
        } else {
            if ($zeile -match '(?i)self-test\s+(\d+K)\s+passed') { $job.bestanden++; $job.test = $Matches[1] }
        }
        if (Test-Fehlerzeile $job.programm $zeile) {
            if ($job.programm -ne 'ycruncher') { return $zeile }
            $rest = @()
            if ($n + 1 -lt $neu.Count) { $rest = @($neu[($n + 1)..($neu.Count - 1)]) }
            return (Get-YcFehlertext $job $zeile $rest)
        }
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
        $stelle = Get-WheaStelle $ereignis
        $liste += ,@{ kern = $kern; text = $text; prozessor = $prozessor; id = [int]$ereignis.Id; apic = $apic; typ = $typ; schwer = $schwer; zeit = $zeit; ort = [string]$stelle.ort; teil = [string]$stelle.teil }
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
                if ([string]$whea.ort -eq 'controller') { Add-WheaFehlschlag $job $null $whea $false }
                continue
            }
            if ($null -eq $whea.kern -or [int]$whea.kern -eq [int]$job.kern) {
                if ($einst.whea.alsFehler) { return @{ ok = $false; typ = 'WHEA'; grund = $whea.text; ort = $whea.ort; teil = $whea.teil } }
                Write-Ereignis 'warnung' ('WHEA-Meldung am geprüften ' + (Get-EinheitName ([int]$job.kern)) + ': ' + $whea.text) $job.kern
                Add-WheaFehlschlag $job ([int]$job.kern) $whea $false
            } else {
                Write-Ereignis 'warnung' ('WHEA-Meldung an ' + (Get-EinheitName ([int]$whea.kern)) + ' (gerade nicht geprüft): ' + $whea.text) $whea.kern
                Add-WheaFehlschlag $job ([int]$whea.kern) $whea $true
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
    # VT3 mit großem Speicher gibt es seit v0.47; ohne Volllastprüfung kommt es nicht dazu.
    if ($null -eq $auto.vt3Minuten) {
        $auto.vt3Minuten = 0
        if ([int]$auto.volllastMinuten -gt 0) { $auto.vt3Minuten = [int]$Script:Einst.automatik.vt3Minuten }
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
    # Der Pfad stammt womöglich noch aus einem anderen Datenordner.
    if ($lauf.logDatei) { $lauf.logDatei = Join-Path $Pfade.Protokolle ([System.IO.Path]::GetFileName([string]$lauf.logDatei)) }
    Update-AlterLauf $lauf
    if ([string]$lauf.status -eq 'pausiert') { Reset-Volllast $lauf.volllast }
    if ($lauf.status -ne 'laeuft') { return }
    $bootzeit = $null
    try { $bootzeit = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime } catch { }
    if ($lauf.aktuell -and $lauf.aktuell.alle) {
        # Volllastprüfung: Ein Absturz zählt für die Einheit, die WHEA nennt; sonst endet die Prüfung ohne Änderung.
        $zeit = ConvertFrom-Zeitstempel $lauf.aktuell.zeit
        $lauf.aktuell = $null
        if ($bootzeit -and $zeit -and $bootzeit -gt $zeit) {
            $info = Get-AbsturzInfo $zeit
            if ($info.unerwartet) {
                $Script:FehlerZusatz = @{ job = $null; ort = ''; teil = ''; bericht = (Get-LaufBericht $zeit) }
                # Nennt der Bluescreen oder der CrashLog den Kern, der hing, zählt der Absturz für ihn.
                if ($Script:FehlerZusatz.bericht) { $info.kerne = @($info.kerne) + @($Script:FehlerZusatz.bericht.einheiten) }
                if (Get-FehlschlagOrt @{ typ = 'ABSTURZ'; bericht = $Script:FehlerZusatz.bericht }) { $info.kerne = @() }
                Register-VolllastAbsturz $info
                $Script:FehlerZusatz = $null
            }
            else { Write-Ereignis 'warnung' 'Der Rechner wurde während der Volllastprüfung neu gestartet, ohne dass ein Absturz protokolliert wurde. Sie beginnt von vorn.' }
        } else {
            Write-Ereignis 'info' 'Die Volllastprüfung wurde unterbrochen und beginnt von vorn.'
        }
        Reset-Volllast $lauf.volllast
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
                $Script:FehlerZusatz = @{ job = $null; ort = ''; teil = ''; bericht = (Get-LaufBericht $zeit) }
                Register-Testergebnis $kern $wert $false 'ABSTURZ' $grund 0 0 0 0 $lp
                $Script:FehlerZusatz = $null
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
    if ($Script:DiagnoseJob) { throw 'Es läuft gerade die Diagnose.' }
    if ($Script:KernJob) { throw 'Es läuft gerade die Kernmessung.' }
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
        if ($einst.programm -eq 'prime95' -and -not $Script:Vor.p95) { throw 'Prime95 fehlt. Unter „Einrichtung“ lässt es sich laden.' }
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
    if ($nurVolllast -and (Get-VolllastGesamt $einst) -le 0) {
        if ($einst.programm -eq 'codetest') { $einst.codetest.volllastMinuten = 60 } else { $einst.automatik.vt3Minuten = 30; $einst.automatik.volllastMinuten = 10 }
        [void]$hinweise.Add('In den Einstellungen ist die Volllastprüfung mit 0 min abgeschaltet; dieser Lauf rechnet ' + (Get-VolllastGesamt $einst) + ' min.')
    }
    # CoreStep, Prüfen: Nur übertaktete Einheiten brauchen die Prüfung. Maßstab ist der Originaltakt laut Intel, nicht der
    # Werkstakt (Takt beim Windows-Start), der eine Übertaktung im BIOS schon enthält.
    if ($Cpu.intel -and $modus -eq 'pruefen' -and $einst.pruefen.nurUebertaktet -and -not $nurVolllast) {
        # Antwortet die Mailbox nicht, zählt der selbst gemessene höchste Takt.
        $beimStart = $null
        if ($Script:Intel.werk) { $beimStart = @($Script:Intel.werk.takt) }
        $takt = $null
        if ($null -ne $original -and $null -ne $beimStart) { $takt = @(for ($i = 0; $i -lt $anzahl; $i++) { [int]$beimStart[$i] - [int]$original[$i] }) }
        elseif ($Script:Intel.hoechst) { $takt = @($Script:Intel.hoechst.takt) }
        $bewertung = $null
        if ($null -ne $takt) { $bewertung = Get-IntelUebertaktet $takt }
        if ($null -eq $bewertung) {
            [void]$hinweise.Add('Der aktuelle Takt ließ sich nicht lesen, deshalb prüft CoreStep alle ausgewählten Einheiten.')
        } else {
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
        $text = 'Lauf gestartet: Volllastprüfung ohne Einzeltests, alle ' + $kernZahl + ' Kerne gleichzeitig mit ihrem aktuellen Takt, ' + (Get-VolllastUmfang $einst) + ', ' + $je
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
    $mitWert = ''
    if ($null -ne $vektor) { $mitWert = Format-Wert $wert $kern }
    Start-BuchTest ([string]$lauf.id) 'einzel' (Get-BuchTestName '') $kern $mitWert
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
        Add-WaermeFehlschlag $Script:Job ([int]$Script:Job.kern)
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
        Clear-BuchTest
        $lauf.wiederholenKern = $kern
        Suspend-Lauf $ergebnis.grund 'fehler'
        return
    }
    $lp = $null
    if ($Cpu.intel) {
        $lp = [int]@($job.lps)[0]
        if ($ergebnis.ok) { Complete-BuchTest 0 $null $dauer }
        if (Complete-IntelTeiltest $kern $wert ([bool]$ergebnis.ok) $lp $takt $dauer ([double]$job.tempMax)) { Save-Lauf; return }
    }
    $Script:FehlerZusatz = @{ job = $job; ort = [string]$ergebnis.ort; teil = [string]$ergebnis.teil; bericht = $null }
    Register-Testergebnis $kern $wert ([bool]$ergebnis.ok) ([string]$ergebnis.typ) ([string]$ergebnis.grund) $takt $dauer ([double]$job.tempMax) ([double]$job.pptMax) $lp
    $Script:FehlerZusatz = $null
    Complete-BuchTest 1 @(,@{ kern = $kern; lp = $lp }) $dauer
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
        Add-LaufErfolg $kern $wert $false
    } else {
        $kd.fehler = [int]$kd.fehler + 1
        if ($lauf.phase -ne 'suche') { $lauf.zyklusFehler = $true }
        Write-Ereignis 'fehler' ($name + ' fehlgeschlagen' + $wertText + ': ' + $grund) $kern
        Add-LaufFehlschlag $kern $lp $typ $grund $wert $takt $dauer $tmax $pmax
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
#
# Zuerst rechnet y-cruncher VT3 mit großem Speicher: Er fordert Kerne und RAM zugleich und findet Fehler, die mit 13 MB je
# Kern verborgen bleiben. Er läuft in Blöcken zu 5 Minuten, weil seine Last mit jedem Start anders ausfallen kann. Blöcke mit
# deutlich weniger Verbrauch als der stärkste zählen nicht und werden nachgeholt, höchstens drei. Danach folgen die gewählten
# Tests mit wenig Speicher, wie bei der Einzelprüfung.
$Script:Vt3BlockMinuten = 5
$Script:Vt3Schwelle = 0.92
$Script:Vt3Nachholen = 3

function Test-VolllastVorgesehen($lauf) {
    return ($Cpu.intel -and @('ausloten', 'pruefen') -contains [string]$lauf.modus -and (Get-VolllastGesamt $lauf.einstellungen) -gt 0)
}

# Stand der Volllastprüfung. neu: Der nächste Schritt beginnt einen Durchgang von vorn. teile: fehlerfreie Abschnitte des
# laufenden Durchgangs. extra: Zusatzblöcke, die nach den bisherigen Messungen nötig werden; nachgeholt: davon begonnen.
# einheiten: Einheiten mit Fehlern in VT3, über alle Durchgänge.
function New-Volllast($einst) {
    $minuten = Get-VolllastMinuten $einst
    $vt3 = Get-Vt3Minuten $einst
    if (($minuten + $vt3) -le 0) { $minuten = 10 }
    return @{
        durchgang = 0; minuten = $minuten; vt3Minuten = $vt3; takte = $null; ende = $false; bestanden = $false; neu = $true
        stufe = ''; geplant = 0; extra = 0; nachgeholt = 0; speicher = [long]0; spitze = 0.0; teile = @(); fertig = $false; einheiten = @()
    }
}

# Nach einem Neustart können im BIOS andere Werte stehen: Fertige Abschnitte und der stärkste Block gelten dann nicht mehr.
function Reset-Volllast($vv) {
    if ($null -eq $vv) { return }
    $vv.neu = $true
    $vv.spitze = 0.0
}

# Zahl der fehlerfreien VT3-Blöcke im laufenden Durchgang.
function Get-Vt3Zahl($vv) {
    $zahl = 0
    foreach ($t in @($vv.teile)) { if ($null -ne $t -and [string]$t.stufe -eq 'vt3') { $zahl++ } }
    return $zahl
}

# Laufender Abschnitt in Worten; leer, wenn die Prüfung nur aus einem besteht.
function Get-VolllastAbschnitt($vv) {
    if ($null -eq $vv -or $vv.neu -or [int]$vv.geplant -le 0) { return '' }
    if ([string]$vv.stufe -ne 'vt3') { return 'gewählte Tests' }
    $nummer = (Get-Vt3Zahl $vv) + 1
    if ($nummer -gt [int]$vv.geplant) { return ('VT3-Block ' + $nummer + ' (nachgeholt)') }
    return ('VT3-Block ' + $nummer + ' von ' + $vv.geplant)
}

# Fortschritt des laufenden Durchgangs von 0 bis 1, gemessen an der geplanten Zeit.
function Get-VolllastAnteil($vv) {
    if ($null -eq $vv -or $vv.neu) { return 0.0 }
    $gesamt = (([int]$vv.geplant + [int]$vv.extra) * $Script:Vt3BlockMinuten + [int]$vv.minuten) * 60
    if ($gesamt -le 0) { return 0.0 }
    $fertig = 0.0
    foreach ($t in @($vv.teile)) { if ($null -ne $t) { $fertig += [double]$t.dauer } }
    $job = $Script:Job
    if ($job -and [string]$job.art -eq 'volllast') { $fertig += [Math]::Min([double]$job.dauer, ([DateTime]::Now - $job.start).TotalSeconds) }
    return [Math]::Max(0.0, [Math]::Min(1.0, $fertig / $gesamt))
}

# Speicher je y-cruncher für VT3 in Byte: insgesamt so viel wie auf der Seite „NGU und D2D“, verteilt auf die Prozesse. Er
# bleibt für alle Blöcke eines Durchgangs gleich, damit sie vergleichbar sind; weniger wird es nur, wenn der RAM knapp wird.
function Get-Vt3Speicher($vv) {
    $prozesse = 0
    foreach ($e in @($Cpu.einheiten)) { $prozesse += @($e.kerne).Count }
    if ($prozesse -lt 1) { $prozesse = 1 }
    if ([long]$vv.speicher -gt 0 -and ((Get-FreierSpeicher) - 1GB) -ge ([double]$vv.speicher * $prozesse)) { return [long]$vv.speicher }
    $mb = [int][Math]::Floor([double](Get-FabricYcSpeicher) / $prozesse / 1MB)
    # Mit Hyper-Threading laufen weniger Prozesse als logische Prozessoren, darum gilt die Grenze hier noch einmal.
    if ($mb * 1MB -gt $Script:SpeicherJeLp) { $mb = [int]($Script:SpeicherJeLp / 1MB) }
    if ($mb -lt 64) { $mb = 64 }
    $vv.speicher = [long]$mb * 1MB
    return [long]$vv.speicher
}

# Ein ganzer Durchgang: Dauer, Spitzenwerte und mittlerer Takt je Einheit, gewichtet nach der Dauer der Abschnitte.
function Get-VolllastSumme($vv) {
    $anzahl = [int]$Cpu.einheitenAnzahl
    $takte = [int[]]::new($anzahl)
    $summen = [double[]]::new($anzahl)
    $zeiten = [double[]]::new($anzahl)
    $summe = @{ dauer = 0; tmax = 0.0; pmax = 0.0; takte = $null; vt3 = 0; vt3Gut = 0 }
    foreach ($t in @($vv.teile)) {
        if ($null -eq $t) { continue }
        $summe.dauer = [int]$summe.dauer + [int]$t.dauer
        if ([double]$t.tmax -gt [double]$summe.tmax) { $summe.tmax = [double]$t.tmax }
        if ([double]$t.pmax -gt [double]$summe.pmax) { $summe.pmax = [double]$t.pmax }
        if ([string]$t.stufe -eq 'vt3') {
            $summe.vt3 = [int]$summe.vt3 + 1
            if ($t.zaehlt) { $summe.vt3Gut = [int]$summe.vt3Gut + 1 }
        }
        $liste = @($t.takte)
        for ($i = 0; $i -lt $anzahl -and $i -lt $liste.Count; $i++) {
            if ([int]$liste[$i] -le 0) { continue }
            $summen[$i] = $summen[$i] + [double]$liste[$i] * [int]$t.dauer
            $zeiten[$i] = $zeiten[$i] + [int]$t.dauer
        }
    }
    for ($i = 0; $i -lt $anzahl; $i++) { if ($zeiten[$i] -gt 0) { $takte[$i] = [int][Math]::Round($summen[$i] / $zeiten[$i]) } }
    $summe.takte = $takte
    return $summe
}

# Mittlerer Takt der P- und der E-Kerne für die Meldungen, etwa „P-Kerne Ø 5,49 GHz“.
function Get-TaktTexte($takte) {
    $texte = @()
    foreach ($art in @('P', 'E')) {
        $liste = @(for ($i = 0; $i -lt [int]$Cpu.einheitenAnzahl; $i++) { if ([string]$Cpu.einheiten[$i].art -eq $art -and [int]$takte[$i] -gt 0) { [int]$takte[$i] } })
        if ($liste.Count -gt 0) { $texte += ($art + '-Kerne Ø ' + (Format-Takt ([int][Math]::Round(($liste | Measure-Object -Average).Average)))) }
    }
    return $texte
}

# Blöcke deutlich unter dem stärksten dieses Laufs zählen nicht: Mit weniger Last findet VT3 weniger. Ohne Messung zählen alle.
function Update-Vt3Wertung($vv) {
    foreach ($t in @($vv.teile)) { if ($null -ne $t -and [string]$t.stufe -eq 'vt3' -and [double]$t.watt -gt [double]$vv.spitze) { $vv.spitze = [double]$t.watt } }
    $nummer = 0
    $schwach = 0
    foreach ($t in @($vv.teile)) {
        if ($null -eq $t -or [string]$t.stufe -ne 'vt3') { continue }
        $nummer++
        $zaehlt = ([double]$t.watt -le 0 -or [double]$t.watt -ge $Script:Vt3Schwelle * [double]$vv.spitze)
        if ($t.zaehlt -and -not $zaehlt) {
            Write-Ereignis 'warnung' ('Volllast: VT3-Block ' + $nummer + ' lief nur mit Ø ' + [int][Math]::Round([double]$t.watt) + ' W statt ' + [int][Math]::Round([double]$vv.spitze) + ' W und zählt nicht.')
        }
        $t.zaehlt = $zaehlt
        if (-not $zaehlt) { $schwach++ }
    }
    $vv.extra = [Math]::Min($Script:Vt3Nachholen, $schwach)
}

# Fehlerfreier Abschnitt: Messwerte merken und festlegen, wie es weitergeht. $vv.fertig: Der Durchgang ist vollständig.
function Complete-VolllastTeil($job, $takte) {
    $vv = $Script:Lauf.volllast
    $watt = 0.0
    if ([int]$job.wattAnzahl -gt 0) { $watt = [Math]::Round([double]$job.wattSumme / [int]$job.wattAnzahl, 1) }
    # Rechentempo aller Prozesse zusammen, in Gigabit je Sekunde.
    $tempo = 0.0
    foreach ($teil in @($job.teile)) { if ([int]$teil.tempoAnzahl -gt 0) { $tempo += [double]$teil.tempoSumme / [int]$teil.tempoAnzahl / 1e9 } }
    # Die gewählten Tests enthalten VT3 oft auch, aber mit wenig Speicher; hier zählt nur der eigene Abschnitt.
    $groesse = ''
    if ([string]$job.stufe -eq 'vt3') { $groesse = Get-Vt3Groesse $job.teile }
    $eintrag = @{
        vt3Groesse = $groesse; stufe = [string]$job.stufe; dauer = [int]$job.dauer; watt = $watt; tempo = [Math]::Round($tempo, 2); zaehlt = $true
        tmax = [Math]::Round([double]$job.tempMax, 1); pmax = [Math]::Round([double]$job.pptMax, 1); takte = @($takte)
    }
    $vv.teile = @(@($vv.teile | Where-Object { $null -ne $_ }) + @($eintrag))
    $vv.fertig = $true
    if ([string]$job.stufe -ne 'vt3') { return }

    $nummer = Get-Vt3Zahl $vv
    $werte = @()
    if ($watt -gt 0) { $werte += ('Ø ' + [int][Math]::Round($watt) + ' W') }
    if ($groesse) { $werte += ('VT3 mit ' + $groesse + ' ' + (Get-JeThread)) }
    if ($tempo -gt 0) { $werte += ('Tempo ' + $tempo.ToString('0.0', $Script:Deutsch) + ' Gbit/s') }
    $werte += @(Get-TaktTexte $takte)
    if ([double]$job.tempMax -gt 0) { $werte += ('max ' + [int][Math]::Round([double]$job.tempMax) + ' °C') }
    $text = 'Volllast: VT3-Block ' + $nummer
    if ($nummer -le [int]$vv.geplant) { $text += (' von ' + $vv.geplant) } else { $text += ' (nachgeholt)' }
    $text += ' ohne Fehler'
    if ($werte.Count -gt 0) { $text += (', ' + ($werte -join ', ')) }
    Write-Ereignis 'ok' ($text + '.')
    Update-Vt3Wertung $vv

    $vv.fertig = $false
    if ($nummer -lt [int]$vv.geplant) { return }
    $summe = Get-VolllastSumme $vv
    if ([int]$summe.vt3Gut -lt [int]$vv.geplant) {
        if ([int]$vv.nachgeholt -lt $Script:Vt3Nachholen) {
            $vv.nachgeholt = [int]$vv.nachgeholt + 1
            Write-Ereignis 'info' ('Volllast: Ein VT3-Block wird nachgeholt (' + $vv.nachgeholt + ' von höchstens ' + $Script:Vt3Nachholen + ').')
            return
        }
        Write-Ereignis 'warnung' ('Volllast: VT3 lief nur in ' + $summe.vt3Gut + ' statt ' + $vv.geplant + ' Blöcken mit voller Last. Wirksam geprüft sind damit ' + ([int]$summe.vt3Gut * $Script:Vt3BlockMinuten) + ' von ' + ([int]$vv.geplant * $Script:Vt3BlockMinuten) + ' min.')
    }
    if ([int]$vv.minuten -le 0) { $vv.fertig = $true; return }
    $vv.stufe = 'tests'
    Write-Ereignis 'info' ('Volllast: VT3 ist fertig. Jetzt ' + $vv.minuten + ' min die gewählten Tests.')
}

function Enter-Volllast {
    $lauf = $Script:Lauf
    $umfang = Get-VolllastUmfang $lauf.einstellungen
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
    $lauf.volllast = New-Volllast $lauf.einstellungen
    $lauf.aktuell = $null
    $lauf.wiederholenKern = $null
    $lauf.weiterEinheit = $null
    $kerne = 0
    foreach ($e in @($Cpu.einheiten)) { $kerne += @($e.kerne).Count }
    $je = ' je Kern ein eigener y-cruncher.'
    if ($codetest) { $je = ' je Kern ein eigener Code-Test.' }
    $text = 'Alle Einheiten fertig. Jetzt die Volllastprüfung: alle ' + $kerne + ' Kerne gleichzeitig mit ihren Ergebniswerten, ' + $umfang + ' ohne Fehler,' + $je
    if ([string]$lauf.modus -eq 'pruefen') { $text = 'Einzeltests fertig. Jetzt die Volllastprüfung: alle ' + $kerne + ' Kerne gleichzeitig mit ihrem aktuellen Takt, ' + $umfang + ',' + $je }
    if ([string]$lauf.einstellungen.programm -eq 'prime95') { $text += ' Sie nutzt y-cruncher, weil sich nur so ein Fehler dem Kern zuordnen lässt.' }
    # Ohne Einzeltests steht das schon in der Startmeldung.
    if (-not $lauf.nurVolllast) { Write-Ereignis 'info' $text }
    Save-Lauf
}

function Start-Volllast {
    $lauf = $Script:Lauf
    $vv = $lauf.volllast
    $beginn = [bool]$vv.neu
    if ($beginn) {
        $vv.neu = $false
        $vv.durchgang = [int]$vv.durchgang + 1
        $vv.geplant = [int][Math]::Ceiling([double]$vv.vt3Minuten / $Script:Vt3BlockMinuten)
        $vv.extra = 0
        $vv.nachgeholt = 0
        $vv.speicher = [long]0
        $vv.teile = @()
        $vv.fertig = $false
        $vv.stufe = 'tests'
        if ([int]$vv.geplant -gt 0) { $vv.stufe = 'vt3' }
    }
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
    $speicher = [long]0
    $dauer = [int]$vv.minuten * 60
    if ([string]$vv.stufe -eq 'vt3') { $speicher = Get-Vt3Speicher $vv; $dauer = $Script:Vt3BlockMinuten * 60 }
    Start-VolllastProzesse $dauer $speicher
    $Script:Job.stufe = [string]$vv.stufe
    # Setzt der Lauf den Takt selbst, gehört er zur Einstellung.
    $takte = $null
    if (-not $pruefen) { $takte = @(for ($i = 0; $i -lt @($vektor).Count; $i++) { if ($Cpu.intel) { [int]$Script:Intel.werk.takt[$i] - [int]$vektor[$i] } else { [int]$vektor[$i] } }) }
    Start-BuchTest ([string]$lauf.id) 'volllast' (Get-BuchTestName ([string]$vv.stufe)) $null '' $takte
    $lauf.aktuell.phase = 'test'
    $lauf.aktuell.lps = @($Script:Job.lps)
    $lauf.aktuell.start = Format-Zeit $Script:Job.start
    $lauf.aktuell.ende = Format-Zeit $Script:Job.ende
    # Die folgenden Abschnitte melden sich beim Abschluss des vorigen.
    if (-not $beginn) { Save-Lauf; return }
    $text = 'Volllastprüfung'
    if ([int]$vv.durchgang -gt 1) { $text += (', Durchgang ' + $vv.durchgang) }
    $mit = 'mit ' + (Format-WertListe $vektor)
    if ($pruefen) {
        $mit = 'mit ihrem aktuellen Takt'
        if ($null -ne $lauf.originalwerte) { $mit += (': ' + (Format-WertListe $vektor)) }
    }
    $zuerst = ''
    if ([string]$vv.stufe -eq 'vt3') { $zuerst = ' Zuerst VT3 mit höchstens ' + [int]($speicher / 1MB) + ' MB je Kern, ' + $vv.geplant + ' Blöcke zu ' + $Script:Vt3BlockMinuten + ' min.' }
    Write-Ereignis 'info' ($text + ': ' + @($Script:Job.teile).Count + ' Kerne rechnen gleichzeitig ' + $mit + '.' + $zuerst)
    Save-Lauf
}

# Je Kern ein y-cruncher, gebunden an seine logischen Prozessoren. $Script:Job hält die Teile zusammen.
# $speicher über 0: nur VT3 mit so viel Byte je Prozess; jede Minute ein Durchlauf, damit y-cruncher sein Tempo meldet.
function Start-VolllastProzesse([int]$dauer, [long]$speicher = 0) {
    $einst = $Script:Lauf.einstellungen
    $ycEinst = $einst
    if ($speicher -gt 0) { $ycEinst = @{ ycruncher = @{ sekundenProTest = 60; tests = @('VT3') } } }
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
        stufe = 'tests'; wattAb = $jetzt.AddSeconds($dauer / 2.0); wattSumme = 0.0; wattAnzahl = 0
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
                tempoSumme = 0.0; tempoAnzahl = 0
            }
            Remove-Item -LiteralPath $teil.logPfad -Force -ErrorAction SilentlyContinue
            if ($programm -eq 'codetest') {
                $prozess = Start-CodeTest $lps ('lp' + $lps[0]) $teil.logPfad $einst
            } else {
                $konfig = Join-Path $Pfade.Arbeit ($name + '.cfg')
                Write-YcKonfig $konfig $lps $ycEinst $speicher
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
                if ([string]$whea.ort -eq 'controller') { Add-WheaFehlschlag $job $null $whea $false }
                continue
            }
            if ($null -eq $whea.kern) {
                Write-Ereignis 'warnung' ('WHEA-Meldung unter Volllast, keinem Kern zuzuordnen: ' + $whea.text)
                if ($whea.ort -and [string]$whea.ort -ne 'kern') { Add-WheaFehlschlag $job $null $whea $false }
                continue
            }
            if (@('ring', 'fabric', 'controller') -contains [string]$whea.ort) {
                Write-Ereignis 'warnung' ('WHEA-Meldung unter Volllast, Stelle: ' + $whea.teil + ', gemeldet von ' + (Get-EinheitName ([int]$whea.kern)) + ': ' + $whea.text)
                Add-WheaFehlschlag $job $null $whea $false
                if ($einst.whea.alsFehler) { [void]$fehler.Add(@{ kern = -1; lp = $null; typ = 'WHEA'; grund = [string]$whea.text }) }
                continue
            }
            if ($einst.whea.alsFehler) {
                [void]$fehler.Add(@{ kern = [int]$whea.kern; lp = $null; typ = 'WHEA'; grund = [string]$whea.text; ort = $whea.ort; teil = $whea.teil })
            } else {
                Write-Ereignis 'warnung' ('WHEA-Meldung an ' + (Get-EinheitName ([int]$whea.kern)) + ' unter Volllast: ' + $whea.text) $whea.kern
                Add-WheaFehlschlag $job ([int]$whea.kern) $whea $false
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
    if ($null -eq $vv -or -not $vv.ContainsKey('stufe')) {
        # Auch für einen Lauf aus einer älteren Version: Der Durchgang beginnt von vorn.
        $alt = $vv
        $vv = New-Volllast $lauf.einstellungen
        if ($alt) { $vv.durchgang = [int]$alt.durchgang; $vv.ende = [bool]$alt.ende; $vv.bestanden = [bool]$alt.bestanden; $vv.takte = $alt.takte }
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
            # Kam noch kein Abschnitt zustande, zählt der Durchgang nicht.
            if (@($vv.teile).Count -eq 0 -and [int]$vv.durchgang -gt 0) { $vv.neu = $true; $vv.durchgang = [int]$vv.durchgang - 1 }
            Suspend-Lauf ('Volllastprüfung konnte nicht gestartet werden: ' + $meldung) 'fehler'
        }
        return
    }
    if ($job.tempUeber) {
        $temperatur = [int][Math]::Round([double]$job.tempUeber)
        Add-WaermeFehlschlag $job $null
        Suspend-Lauf ('Temperaturgrenze erreicht: ' + $temperatur + ' °C bei der Volllastprüfung. Nach dem Fortsetzen wird der unterbrochene Abschnitt wiederholt.') 'warnung'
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
    $abschnittDauer = $dauer
    Stop-JobProzess $job
    $Script:Job = $null
    $lauf.aktuell = $null
    if ($null -eq $ergebnis.ok) {
        Clear-BuchTest
        Suspend-Lauf $ergebnis.grund 'fehler'
        return
    }
    $tmax = [double]$job.tempMax
    $pmax = [double]$job.pptMax
    if ($ergebnis.ok) {
        Complete-BuchTest 0 $null $abschnittDauer
        # Bestanden ist die Prüfung erst, wenn alle Abschnitte fehlerfrei waren; gewertet wird dann der ganze Durchgang.
        Complete-VolllastTeil $job $takte
        if (-not $vv.fertig) { Save-Lauf; return }
        $summe = Get-VolllastSumme $vv
        $takte = $summe.takte
        $dauer = [int]$summe.dauer
        $tmax = [double]$summe.tmax
        $pmax = [double]$summe.pmax
    }
    $Script:FehlerZusatz = @{ job = $job; ort = ''; teil = ''; bericht = $null }
    Complete-Volllasttest $ergebnis $takte $dauer $tmax $pmax
    $Script:FehlerZusatz = $null
    if (-not $ergebnis.ok) { Complete-BuchTest @($ergebnis.fehler).Count $ergebnis.fehler $abschnittDauer }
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
            Add-LaufErfolg $i ([int]$werte[$i]) $true
            Add-Verlauf $kd @{ zeit = $zeit; wert = [int]$werte[$i]; ok = $true; typ = 'OK'; grund = ''; takt = [int]$takte[$i]; dauer = $dauer; phase = 'volllast'; tmax = [Math]::Round($tmax, 1); pmax = [Math]::Round($pmax, 1); lp = $null }
        }
        $teile = New-Object System.Collections.ArrayList
        $summe = Get-VolllastSumme $vv
        if ([int]$summe.vt3 -gt 0) {
            $mit = [string][int]([long]$vv.speicher / 1MB) + ' MB je Kern'
            $groesse = Get-Vt3Groesse $vv.teile
            if ($groesse) { $mit = $groesse + ' ' + (Get-JeThread) }
            [void]$teile.Add('davon ' + ([int]$summe.vt3 * $Script:Vt3BlockMinuten) + ' min VT3 mit ' + $mit)
        }
        foreach ($taktText in @(Get-TaktTexte $takte)) { [void]$teile.Add($taktText) }
        if ($tmax -gt 0) { [void]$teile.Add('max ' + [int][Math]::Round($tmax) + ' °C') }
        if ($pmax -gt 0) { [void]$teile.Add('bis ' + [int][Math]::Round($pmax) + ' W') }
        $text = 'Volllastprüfung bestanden: ' + [Math]::Round($dauer / 60.0, 1).ToString($Script:Deutsch) + ' min alle Kerne gleichzeitig ohne Fehler'
        if ($teile.Count -gt 0) { $text += (', ' + ($teile -join ', ')) }
        Write-Ereignis 'ok' ($text + '.' + (Get-Aussage $dauer))
        if ($gedeckelt.Count -gt 0) {
            $liste = @(foreach ($i in @($gedeckelt.Keys | Sort-Object)) { [string]$Cpu.einheiten[$i].kurz + ' ' + (Format-Mult $gedeckelt[$i]) + ' statt ' + (Format-Wert $werte[$i] $i) })
            Write-Ereignis 'warnung' ('Unter Volllast unter ihrem Wert geblieben: ' + ($liste -join ', ') + '. Mit diesen Werten wurden die Kerne bei Volllast also nicht geprüft (Turbo-Grenze für mehrere aktive Kerne im BIOS, Strom- oder Temperaturgrenze).')
        }
        $vv.bestanden = $true
        $vv.ende = $true
        return
    }

    $betroffen = New-Object System.Collections.ArrayList
    # Bei einem Fehler zählt die Zeit seit Beginn des Durchgangs, nicht nur die des letzten Abschnitts.
    $vt3 = ([string]$vv.stufe -eq 'vt3')
    $stelle = ''
    if ($vt3) { $stelle = ' in ' + (Get-VolllastAbschnitt $vv) }
    if ($dauer -gt 0) {
        $bisher = Get-VolllastSumme $vv
        $dauer = $dauer + [int]$bisher.dauer
        $einheit = ' min'
        if ($dauer -ge 3600) { $einheit = ' h' }
        $stelle += (' nach ' + (Format-Ms $dauer) + $einheit)
    }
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
        Write-Ereignis 'fehler' ($name + ' fehlgeschlagen unter Volllast' + $beiText + $stelle + $taktText + ': ' + $f.grund) $i
        if ($Script:FehlerZusatz) { $Script:FehlerZusatz.ort = [string]$f.ort; $Script:FehlerZusatz.teil = [string]$f.teil }
        Add-LaufFehlschlag $i $lp ([string]$f.typ) ([string]$f.grund) ([int]$werte[$i]) $takt $dauer $tmax $pmax
    }
    if ($betroffen.Count -eq 0) {
        Write-Ereignis 'warnung' 'Volllastprüfung nicht bestanden: Der Fehler gehört zu keinem Kern. Sie endet ohne Änderung.'
        $vv.ende = $true
        return
    }
    if ($pruefen) {
        $nichts = ' Beim Prüfen ändert CoreStep keine Werte.'
        if ($lauf.nurVolllast) { $nichts = ' CoreStep ändert dabei keine Werte.' }
        if ($vt3) { $nichts += ' VT3 fordert auch den RAM: Trifft es beim nächsten Mal einen anderen Kern, liegt es eher an RAM, NGU oder VccSA als am Kern.' }
        Write-Ereignis 'warnung' ('Volllastprüfung nicht bestanden: ' + ((@($betroffen) | ForEach-Object { [string]$Cpu.einheiten[$_].kurz }) -join ', ') + '.' + $nichts)
        $vv.ende = $true
        return
    }

    # VT3 mit großem Speicher fordert auch RAM, NGU und Speichercontroller. Treffen die Fehler drei verschiedene Einheiten,
    # liegt es eher daran als an einzelnen Kernen, und Senken würde nichts lösen.
    if ($vt3) {
        $vorher = @(@($vv.einheiten) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
        $alle = @(@($vorher) + @($betroffen.ToArray()) | ForEach-Object { [int]$_ } | Sort-Object -Unique)
        $vv.einheiten = $alle
        if ($alle.Count -ge 3) {
            $text = 'VT3-Fehler an ' + $alle.Count + ' verschiedenen Einheiten (' + ((@($alle) | ForEach-Object { [string]$Cpu.einheiten[$_].kurz }) -join ', ') + '): Das spricht eher für RAM, NGU oder VccSA als für einzelne Kerne. CoreStep senkt nichts weiter, die Volllastprüfung endet. Prüfe zuerst RAM und NGU („RAM-Test“, „NGU und D2D“) und lote danach neu aus.'
            if ($vorher.Count -gt 0) { $text += (' Schon gesenkt wurden ' + ((@($vorher) | ForEach-Object { [string]$Cpu.einheiten[$_].kurz }) -join ', ') + ', das war womöglich nicht nötig.') }
            Write-Ereignis 'warnung' $text
            $vv.ende = $true
            return
        }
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
    $vv.neu = $true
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
        Add-LaufFehlschlag $null $null 'ABSTURZ' $grund $null 0 0 0 0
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
        $seite = 'Curve Optimizer'
        if ($Cpu.intel) { $seite = 'Takt je Kern' }
        Write-Ereignis 'ok' ('Lauf abgeschlossen. Die Werte fürs BIOS stehen auf der Seite „' + $seite + '“.')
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
    Show-LaufDiagnose
    Save-Lauf
}

function Suspend-Lauf([string]$grund, [string]$typ = 'info') {
    $lauf = $Script:Lauf
    if ($null -eq $lauf -or $lauf.status -ne 'laeuft') { return }
    if ($Script:Job) {
        if ($lauf.aktuell -and $null -ne $lauf.aktuell.kern -and $null -eq $lauf.wiederholenKern) { $lauf.wiederholenKern = [int]$lauf.aktuell.kern }
        Stop-JobProzess $Script:Job
        $Script:Job = $null
        Complete-BuchTest
    }
    $lauf.aktuell = $null
    $lauf.status = 'pausiert'
    $lauf.meldung = $grund
    $Script:FortsetzenUm = $null
    Unregister-FortsetzenAufgabe
    if ($lauf.modus -ne 'pruefen') { Restore-Originalwerte }
    Write-Ereignis $typ ('Lauf pausiert: ' + $grund)
    Show-LaufDiagnose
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
    if ($Script:DiagnoseJob) { throw 'Bitte zuerst die Diagnose beenden.' }
    if ($Script:KernJob) { throw 'Bitte zuerst die Kernmessung beenden.' }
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
    if ($Script:DiagnoseJob) { throw 'Es läuft gerade die Diagnose.' }
    if ($Script:KernJob) { throw 'Es läuft gerade die Kernmessung.' }
    if (Test-FabricAktiv) { throw 'Es läuft gerade die Messung für NGU und D2D.' }
    Update-Voraussetzungen -Erzwingen
    $programm = [string]$lauf.einstellungen.programm
    if ($programm -eq 'ycruncher' -and -not $Script:Vor.yc) { throw 'y-cruncher fehlt. Bitte unter „Einrichtung“ die Komponenten laden.' }
    if ($programm -eq 'prime95' -and -not $Script:Vor.p95) { throw 'Prime95 fehlt. Unter „Einrichtung“ lässt es sich laden.' }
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
        Complete-BuchTest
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
    Show-LaufDiagnose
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
    if ($Script:DiagnoseJob) { throw 'Während der Diagnose ist kein Benchmark möglich.' }
    if ($Script:KernJob) { throw 'Während der Kernmessung ist kein Benchmark möglich.' }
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
    if ($Script:DiagnoseJob) { throw 'Während der Diagnose ist kein RAM-Test möglich.' }
    if ($Script:KernJob) { throw 'Während der Kernmessung ist kein RAM-Test möglich.' }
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
    $karte = Get-Kanalkarte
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
        stand = $null; whea = 0; fehlerGemeldet = $false; meldung = ''; intern = $intern; abschnitt = $null; karte = $karte
    }
    $Script:RamVersion++
    # Als Block des Stresstests für NGU und D2D meldet der RAM-Test über den Stresstest.
    if ($intern) { return }
    Start-BuchTest $Script:Ram.id 'ramtest' 'RAM-Test'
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
    try { Add-FehlerKanal $stand $ram.karte } catch { }
    $ram.stand = $stand
    if (@('vorbereitung', 'laeuft') -contains [string]$stand.zustand) { $ram.status = [string]$stand.zustand }
    try { Write-RamAbschnitt $stand } catch { }
    # Ohne große Seiten trifft ein Lesefehler leichter die Seitenzuordnung statt der Testdaten: einmal je Lauf sagen, warum.
    if (-not $ram.seitenGemeldet -and [string]$stand.zustand -eq 'laeuft' -and $stand.grosseSeiten -eq $false) {
        $ram.seitenGemeldet = $true
        if (-not $ram.intern) {
            $grund = 'Windows fand nicht genug zusammenhängenden freien Speicher, nach einem Neustart klappt es eher.'
            if ([string]$stand.seitenGrund -eq 'recht') { $grund = 'Dafür fehlt das Windows-Recht „Sperren von Seiten im Speicher“. Unter „Einrichtung“ lässt es sich eintragen.' }
            Write-Ereignis 'info' ('RAM-Test mit normalen 4-KB-Seiten statt großen Seiten. ' + $grund)
        }
    }
    if ($stand.ersterFehler -and -not $ram.fehlerGemeldet) {
        $ram.fehlerGemeldet = $true
        $zugriffe = ''
        if ($stand.ersterFehler.sprung -eq $true) { $zugriffe = ' bei Zugriffen mit Zeilensprung' }
        $wo = ''
        if ($stand.ersterFehler.riegel) { $wo = ' Er lag auf ' + (Format-RiegelOrt $stand.ersterFehler.riegel) + '.' }
        if (-not $ram.intern) { Write-Ereignis 'fehler' ('RAM-Test: Fehler in ' + (Get-RamSchrittText $stand.ersterFehler) + $zugriffe + ' nach ' + (Format-Hms ([double]$stand.ersterFehler.sekunden)) + '.' + $wo) }
        Write-Log 'info' ('RAM-Test erster Fehler: LP ' + [int]$stand.ersterFehler.cpu + ', Stelle 0x' + ([long]$stand.ersterFehler.stelle).ToString('X') + ', Soll ' + [string]$stand.ersterFehler.erwartet + ', Ist ' + [string]$stand.ersterFehler.gelesen + $wo)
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
    if ($zustand -eq 'stoerung') { Clear-BuchTest } else { Complete-BuchTest ([int]($zustand -eq 'fehler')) $null $sekunden }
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
        'bestanden'   { Write-Ereignis 'ok' ('RAM-Test ohne Fehler beendet nach ' + (Format-Hms $sekunden) + '.' + (Get-Aussage $sekunden)) }
        'fehler'      {
            $zeilenText = [string]$fehler + ' fehlerhafte Cachezeilen'
            if ($fehler -eq 1) { $zeilenText = 'eine fehlerhafte Cachezeile' }
            Write-Ereignis 'fehler' ('RAM-Test beendet: ' + $zeilenText + ' gefunden.')
        }
        'abgebrochen' { Write-Ereignis 'warnung' ('RAM-Test abgebrochen nach ' + (Format-Hms $sekunden) + '.') }
        default       { Write-Ereignis 'fehler' ('RAM-Test: ' + $ram.meldung) }
    }
    Add-WegFehlschlag 'ramtest' $eintrag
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
            foreach ($name in @('sekunden', 'fehler', 'zyklus', 'schritt', 'zwischen', 'ersterFehler', 'mbImTest', 'threads')) { if ($null -ne $letzter[$name] -and ($name -ne 'ersterFehler' -or $null -eq $stand.ersterFehler)) { $stand[$name] = $letzter[$name] } }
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
    Add-WegFehlschlag 'ramtest' $eintrag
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

# NGU- und D2D-Takt, wie das BIOS sie gesetzt hat. Sind sie dort fest eingestellt und ist die Fassung bekannt, stehen sie in dessen
# gespeicherten Einstellungen (Update-BiosVolt). Bei „Auto“ kann sie nur die CPU nennen. Das PawnIO-Modul dafür gibt es noch nicht
# signiert (Vorschlag 155 im Projekt namazso/PawnIO.Modules). Liegt es signiert als IntelArrowLakeFabricClocks.bin im Ordner
# „werkzeuge“, liest CoreStep beide Takte beim Start und vor jeder Messung; ohne die Datei bleibt es bei der Eingabe von Hand.
# volt: VccSA und VnnAON fürs Formular, sofern im BIOS lesbar, sonst 'auto'
# D2D steht in Bit 6:0 der Antwort, NGU in Bit 15:8. Ein fester NGU-Wert gilt laut Intel unverändert (FSP, „NGU Ratio“).
# 63 ist ein Platzhalter: NGU läuft dann dynamisch, und den Takt kann nur die Übertaktungs-Mailbox nennen (Befehl 0x10,
# Domäne 7). Auf einem 270K Plus hat das Projekt Roch-CPU dort x21 gelesen, der Werkswert ist aber x30. Unter dem
# Werkswert zählt die Mailbox deshalb nicht, und NGU bleibt offen: Der Werkswert wäre nur geraten.
function Update-FabricBios {
    if (-not $Cpu.intel -or (Get-CpuModell) -ne 198) { return }
    $fest = $Script:Volt.bios
    $modul = Test-Path -LiteralPath $Pfade.IntelFabric
    if (-not $modul -and $null -eq $fest) { return }
    $alt = $Script:FabricBios
    $bios = @{ ngu = $null; d2d = $null; fehler = ''; text = ''; volt = @{} }
    foreach ($k in @('vccsa', 'vnnaon')) { if ([string]$Script:Volt.quelle[$k] -eq 'bios') { $bios.volt[$k] = $Script:Volt.gelesen[$k] } elseif (@($Script:Volt.auto) -contains $k) { $bios.volt[$k] = 'auto' } }
    $gelesen = @{}
    $auto = @()
    if ($fest) { foreach ($x in @(@('ngu', 'NGU'), @('d2d', 'D2D'))) { if ([int]$fest[$x[0]] -gt 0) { $bios[$x[0]] = [int]$fest[$x[0]]; $gelesen[$x[0]] = $x[1] + ' x' + [int]$fest[$x[0]] } else { $auto += $x[1] } } }
    if ($auto.Count -gt 0) { $bios.fehler = ($auto -join ' und ') + $(if ($auto.Count -gt 1) { ' stehen' } else { ' steht' }) + ' im BIOS auf Auto. Welcher Takt daraus wird, lässt sich nicht auslesen.' }
    if ($modul -and ($null -eq $fest -or $auto.Count -gt 0)) { $bios.fehler = ''; $auto = @(); try {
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
        else { $bios.ngu = $ngu; $gelesen.ngu = 'NGU x' + $ngu + ' (' + [Math]::Round($ngu * [double]$w.Referenz / 1000) + ' MHz)' }
        $d2d = [int]([long]$w.D2dAntwort -band 0x7F)
        if ($w.D2dFehler) { $offen += ('D2D (' + $w.D2dFehler + ')') }
        elseif ($d2d -lt 15 -or $d2d -gt 40) { $offen += 'D2D (keine gültige Antwort der CPU)' }
        else { $bios.d2d = $d2d; $gelesen.d2d = 'D2D x' + $d2d + ' (' + [Math]::Round($d2d * [double]$w.Referenz / 1000) + ' MHz)' }
        if ($offen.Count -gt 0) { $bios.fehler = 'Nicht auslesbar: ' + ($offen -join ', ') + '.' }
    } catch {
        $bios.fehler = 'Das Auslesen ging nicht: ' + (Get-Grundmeldung $_)
    } }
    $bios.text = @(foreach ($k in @('ngu', 'd2d')) { if ($gelesen[$k]) { $gelesen[$k] } }) -join ', '
    if ($alt -and $alt.text -eq $bios.text -and $alt.fehler -eq $bios.fehler) {
        if ([string]$alt.volt.vccsa -ne [string]$bios.volt.vccsa -or [string]$alt.volt.vnnaon -ne [string]$bios.volt.vnnaon) { $alt.volt = $bios.volt; $Script:FabricVersion++ }
        return
    }
    # Beide Takte ändern sich erst mit einem Neustart: Fehlt jetzt einer, der schon gelesen ist, gilt der frühere Stand weiter.
    if ($alt -and (($null -ne $alt.ngu -and $null -eq $bios.ngu) -or ($null -ne $alt.d2d -and $null -eq $bios.d2d))) { Write-Log 'warnung' ('NGU und D2D: ' + $bios.fehler); return }
    if ($bios.text) { Write-Ereignis 'info' ('NGU und D2D: Laut BIOS ' + $bios.text + '.') }
    if ($bios.fehler) { Write-Ereignis $(if ($auto.Count -gt 0) { 'info' } else { 'warnung' }) ('NGU und D2D: ' + $bios.fehler) }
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
    foreach ($x in @(@('vccsa', 'VccSA'), @('vnnaon', 'VnnAON'))) {
        if ($null -ne $e[$x[0]]) { $text += ', ' + $x[1] + ' ' + (Format-Volt $e[$x[0]]) }
        elseif ($e.autoVolt -is [hashtable] -and $null -ne $e.autoVolt[$x[0]]) { $text += ', ' + $x[1] + ' ' + (Format-Auto $e.autoVolt[$x[0]]) }
    }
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
    if ($Script:DiagnoseJob) { throw 'Während der Diagnose ist keine Messung möglich.' }
    if ($Script:KernJob) { throw 'Während der Kernmessung ist keine Messung möglich.' }
    if ($Script:KompProzess) { throw 'Die Komponenten werden gerade installiert.' }
    if (-not (Test-Path -LiteralPath $Pfade.MessungExe)) { throw 'ZenStep-Speichermessung.exe fehlt im Ordner „werkzeuge“ des Programmordners.' }
    # Ausgelesenes gilt immer; aus dem Formular kommt nur, was CoreStep nicht lesen kann.
    Update-FabricBios
    if ($Script:FabricBios) {
        foreach ($takt in @('ngu', 'd2d')) { if ($null -ne $Script:FabricBios[$takt]) { $anfrage[$takt] = $Script:FabricBios[$takt] } }
        foreach ($k in @('vccsa', 'vnnaon')) { $volt = $Script:FabricBios.volt[$k]; if ($null -ne $volt) { $anfrage[$k] = $(if ([string]$volt -eq 'auto') { $null } else { $volt }) } }
    }
    $eingabe = Get-FabricEingabe $anfrage
    if ($Script:FabricBios) { $live = Get-AutoVolt; $eingabe.autoVolt = @{}; foreach ($k in @('vccsa', 'vnnaon')) { if ($null -ne $live[$k]) { $eingabe.autoVolt[$k] = $live[$k] } } }
    if ($Script:Buch) { $null = Update-BuchSeitStart @{ ngu = $eingabe.ngu; d2d = $eingabe.d2d }; Update-BuchSpannungen @{ vccsa = $eingabe.vccsa; vnnaon = $eingabe.vnnaon } }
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
        whea = 0; wheaListe = (New-Object System.Collections.ArrayList); wheaSeit = $wheaSeit; wheaUm = $jetzt; wheaFehler = $false; test = ''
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
    $st.test = ''
    Start-BuchTest $Script:Fabric.id 'fabric' ([string]$block.kurz)
    Write-FabricMerker
}

# Freier Arbeitsspeicher in Byte laut Windows, 0 ohne Antwort.
function Get-FreierSpeicher {
    $frei = 0.0
    try { $frei = [double](Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).FreePhysicalMemory * 1KB } catch { }
    return $frei
}

# VT3 rechnet nur in bestimmten Größen und fordert die CPU nicht in jeder gleich. Auf dem 270K Plus nimmt es mit rund 750 MB
# je logischem Prozessor 706 MiB (Ø 289 W), mit 780 MB dagegen 778 MiB (Ø 247 W). Mehr Speicher gibt es deshalb nicht.
$Script:SpeicherJeLp = 750MB

# Großer Speicherbereich, damit die Last über D2D und NGU zum Speichercontroller geht: drei Viertel des freien Speichers
# abzüglich 1 GB, zwischen 2 und 48 GB und höchstens $Script:SpeicherJeLp je logischem Prozessor.
function Get-FabricYcSpeicher {
    $bytes = (Get-FreierSpeicher) * 0.75 - 1GB
    $grenze = [double]$Script:SpeicherJeLp * [int]$Cpu.threads
    if ($bytes -gt $grenze) { $bytes = $grenze }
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
    $st.speicherMb = [int][Math]::Floor($speicher / $lps.Count / 1MB)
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
        wattAb = $jetzt.AddSeconds([int]$block.sekunden / 2.0); wattSumme = 0.0; wattAnzahl = 0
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
    if ($st.wheaListe.Count -lt 10) { [void]$st.wheaListe.Add(@{ zeit = $zeit; text = $text; typ = $whea.typ; ort = [string]$whea.ort; teil = [string]$whea.teil; kern = $whea.kern }) }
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
                    if ($ram.stand.ersterFehler) { $erster = $ram.stand.ersterFehler; $text = 'Erster Fehler in ' + (Get-RamSchrittText $erster); if ($erster.riegel) { $text += ', auf ' + (Format-RiegelOrt $erster.riegel) } }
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
        $st.test = [string]$job.test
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
        $st.test = [string]$job.test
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
        # Verbrauch und Speicher ins Protokoll, bei VT3 die Größe, mit der es wirklich rechnet.
        $werte = ''
        if ([int]$job.wattAnzahl -gt 0) { $werte = ', Ø ' + [int][Math]::Round([double]$job.wattSumme / [int]$job.wattAnzahl) + ' W' }
        if ($job.vt3Groesse) { $werte += (', VT3 mit ' + $job.vt3Groesse + ' ' + (Get-JeThread)) }
        elseif ($werte) { $werte += (' mit ' + $st.speicherMb + ' MB ' + (Get-JeThread)) }
        Complete-FabricBlock $werte
    }
}

function Complete-FabricBlock([string]$werte = '') {
    $fabric = $Script:Fabric
    $st = $Script:FabricStress
    $block = (Get-FabricBloecke)[[int]$st.block - 1]
    # Meldungen aus den letzten Sekunden des Blocks noch mitnehmen.
    if (@($block.tests).Count -gt 0) { Update-FabricWhea }
    if ($st.wheaFehler) { Complete-FabricStress 'whea' ([string]$st.wheaListe[0].text); return }
    $st.bestanden++
    Complete-BuchTest
    $text = [string]$block.kurz + ' bestanden'
    if (@($block.tests).Count -eq 0) { $text = 'RAM-Test ohne Fehler' }
    Write-Ereignis 'ok' ('NGU und D2D: Zyklus ' + $st.zyklus + ', ' + $text + $werte + '.')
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
        speicherGB = $st.speicherGB; ersterFehler = $null; test = [string]$st.test; messwerte = $null
    }
    $ausfall = @()
    if ($null -ne $lp) {
        $stabil.lpName = Get-LpName $lp
        $einheit = Get-DiagnoseEinheit $lp
        if ($einheit -ge 0) { $stabil.messwerte = Get-BuchMesswerte $einheit $lp; $ausfall = @(,@{ kern = $einheit; lp = $lp }) }
    }
    if ($zusatz -and $zusatz.ersterFehler) { $stabil.ersterFehler = $zusatz.ersterFehler }
    if ($ergebnis -eq 'stoerung') { Clear-BuchTest } else { Complete-BuchTest ([int](@('stabil', 'abgebrochen') -notcontains $ergebnis)) $ausfall }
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
    $eintrag = @{
        id = [string]$m.id; zeit = [string]$m.zeit; boot = [string]$m.boot; cpu = $Cpu.name; eingabe = $m.eingabe; ramTakt = $m.ramTakt
        ergebnis = $m.ergebnis; stabil = $stabil; absturzGesehen = ($ergebnis -ne 'absturz')
    }
    Add-FabricEintrag $eintrag
    if ($ergebnis -eq 'absturz') {
        Write-Ereignis 'fehler' ('NGU und D2D: Absturz während des Stresstests mit ' + (Format-FabricEingabe $m.eingabe) + ', in Zyklus ' + $m.zyklus + ' bei ' + $m.blockName + ' nach ' + (Format-Ms ([double]$m.sekunden)) + '. Die Einstellung gilt als instabil.')
    } else {
        Write-Ereignis 'warnung' ('NGU und D2D: ' + $meldung + ' Der Stresstest mit ' + (Format-FabricEingabe $m.eingabe) + ' gilt als abgebrochen.')
    }
    Add-WegFehlschlag 'fabric' $eintrag
}

function Save-FabricEintrag {
    $fabric = $Script:Fabric
    $eintrag = @{
        id = $fabric.id; zeit = $fabric.zeit; boot = $fabric.boot; cpu = $Cpu.name
        eingabe = $fabric.eingabe; ramTakt = $fabric.ramTakt; ergebnis = $fabric.ergebnis; stabil = $fabric.stabil
    }
    Add-FabricEintrag $eintrag
    $fabric.status = 'fertig'
    $s = $fabric.stabil
    if ($null -eq $s) { Write-Ereignis 'ok' 'NGU und D2D: Ergebnis gespeichert.'; return }
    $stelle = 'Zyklus ' + $s.zyklus + ', ' + $s.blockKurz + ', nach ' + (Format-Ms ([double]$s.sekunden))
    switch ([string]$s.ergebnis) {
        'stabil'          { Write-Ereignis 'ok' ('NGU und D2D: Stresstest bestanden, ' + $s.minuten + ' Minuten ohne Fehler.' + (Get-Aussage ([double]$s.sekunden))) }
        'rechenfehler'    {
            $wo = ''
            if ($s.lpName) { $wo = ' auf ' + $s.lpName }
            Write-Ereignis 'fehler' ('NGU und D2D: Rechenfehler in ' + $s.blockName + $wo + ' (' + $stelle + '): ' + $s.meldung)
        }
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
    Add-WegFehlschlag 'fabric' $eintrag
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

# ============================================================== Diagnose (Beta)

# Sucht die Stelle, an der Daten zwischen Rechenkern und Speicherzelle falsch werden, und nennt die Spannungen, die genau
# diesen Teil des Weges versorgen. ZenStep-Diagnose.exe (quelle\diagnose) belastet den Weg in sieben Abschnitten und
# untersucht jeden Fehler: Stimmen die Daten beim zweiten Lesen, sind einzelne Bits falsch oder die ganze Zeile, steht noch
# der alte Inhalt da, trifft es immer dieselbe Datenleitung oder denselben Kern?
# Die Pegel auf den Leitungen kann kein Programm messen, und hier wird keine Spannung geändert. Der Befund ist deshalb ein
# Verdacht. Bestätigt wird er mit der Gegenprobe: Der Nutzer ändert einen Wert im BIOS und misst noch einmal, der
# Vergleich rechnet aus, ob die Fehler wirklich seltener wurden oder ob der Unterschied Zufall sein kann.

# Fehlerarten in der Reihenfolge von zsdiagnose.c: gelesene Bits, gelesene Zeile, geschriebene Bits, geschriebene Zeile, alter
# Inhalt, fremde Zeile, ruhende Daten, Rechnung, Ring, Infinity Fabric. Hier steht die Stelle, für die sie sprechen.
$Script:DiagnoseArten = @('lesen', 'befehl', 'schreiben', 'befehl', 'befehl', 'befehl', 'zellen', 'kern', 'ring', 'fabric')
# Reihenfolge des Weges. Kern, Ring und Fabric stehen vorn: Sind sie gestört, verfälschen sie auch alles dahinter.
$Script:DiagnoseStellen = @('kern', 'ring', 'fabric', 'controller', 'befehl', 'schreiben', 'lesen', 'zellen')

# Immer eine gerade Zahl von Runden, denn nur jede zweite läuft mit Last.
function Get-DiagnoseStufe($wert) {
    switch ([string]$wert) {
        'gruendlich' { return @{ stufe = 'gruendlich'; runden = 20; minuten = 120 } }
        'lang'       { return @{ stufe = 'lang'; runden = 40; minuten = 240 } }
    }
    return @{ stufe = 'kurz'; runden = 4; minuten = 30 }
}

function Get-DiagnosePlattform {
    $generation = [string]$Cpu.generation
    if ($Cpu.intel) {
        if ($generation -match 'Arrow Lake') { return 'arrowlake' }
        return 'intel'
    }
    if ($generation -match 'Zen [4-9]') { return 'am5' }
    return 'am4'
}

# DDR-Generation: Davon hängen die Breite eines Teilkanals und die Namen der RAM-Spannungen ab.
function Get-DiagnoseDdr {
    if ($null -eq $Script:DiagnoseDdr) {
        $Script:DiagnoseDdr = 5
        $plattform = Get-DiagnosePlattform
        if ($plattform -eq 'am4') { $Script:DiagnoseDdr = 4 }
        if ($plattform -eq 'intel') {
            try { if ([int](@(Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop)[0].SMBIOSMemoryType) -eq 26) { $Script:DiagnoseDdr = 4 } } catch { }
        }
    }
    return $Script:DiagnoseDdr
}

function Get-DiagnoseName([string]$stelle) {
    switch ($stelle) {
        'kern'       { return 'Rechenkerne' }
        'ring'       { if ($Cpu.intel) { return 'Ring und L3-Cache' } else { return 'L3-Cache' } }
        'fabric'     { if (-not $Cpu.intel) { return 'Infinity Fabric' } elseif ((Get-DiagnosePlattform) -eq 'arrowlake') { return 'NGU und D2D' } else { return 'Interner Bus' } }
        'controller' { return 'Speichercontroller' }
        'befehl'     { return 'Befehle und Adressen' }
        'schreiben'  { return 'Schreiben zum RAM' }
        'lesen'      { return 'Lesen aus dem RAM' }
        'zellen'     { return 'Speicherzellen' }
        'last'       { return 'Rechenfehler unter Last' }
    }
    return $stelle
}

# Name eines Abschnitts der Messung, 1 bis 7. In 8 rechnet nur noch y-cruncher.
function Get-DiagnoseAbschnitt([int]$nummer) {
    switch ($nummer) {
        1 { return 'Rechenkerne' }
        2 { if ($Cpu.intel) { return 'Ring und L3-Cache' } elseif ([int]$Cpu.ccds -gt 1) { return 'L3-Cache und Infinity Fabric' } else { return 'L3-Cache' } }
        3 { return 'Lesen' }
        4 { return 'Schreiben' }
        5 { return 'Lesen und Schreiben zugleich' }
        6 { return 'Befehle und Adressen' }
        7 { return 'Ruhende Daten' }
        8 { return 'y-cruncher N63' }
    }
    return 'Vorbereitung'
}

# $tipp: was im BIOS noch dazugehört, damit der Wert gilt
function New-DiagnoseSchiene([string]$id, [string]$name, [string]$bios, [string]$rolle, [int]$schritt, [string]$grenze, [string]$tipp = '') {
    return @{ id = $id; name = $name; bios = $bios; rolle = $rolle; schritt = $schritt; grenze = $grenze; tipp = $tipp }
}

# Welche Spannung versorgt was, in welchen Schritten und wie weit? Aufgaben bei Intel nach dem Datenblatt 832586 und
# SkatterBencher, Grenzen nach Intel 200S Boost und AMD (1,30 V für VSOC), die höheren Werte sind Erfahrungswerte. Die
# Aufgaben von VccIOG und VccCLK hat Intel nicht veröffentlicht. Dass sie vorn stehen, kommt aus einem Livetest mit DDR5-8200:
# 10 Fehler in 3:41 h mit 1,00 und 1,20 V, einer in 5:23 h mit 1,10 und 1,25 V. Beide wurden zugleich erhöht. Neun der zehn waren
# Rechenfehler unter Volllast. Einzelne falsche Bits beim Lesen kamen auch danach noch, dort stehen DRAM VDDQ und VDD2 vorn.
function Get-DiagnoseSchienen {
    $plattform = Get-DiagnosePlattform
    $bios = 'Nur so weit, wie das BIOS den Wert nicht als kritisch färbt.'
    $liste = @()
    if ($Cpu.intel) {
        $liste += New-DiagnoseSchiene 'vccsa' 'VccSA' 'System Agent' 'Digitaler Teil des Speichercontrollers. Bei Core Ultra 200S auch NGU und NPU.' 25 'Intel erlaubt mit 200S Boost bis 1,20 V. Nicht über 1,35 V.'
        $liste += New-DiagnoseSchiene 'vdd2' 'VDD2' 'Memory Controller, VDD2' 'Analoger Teil des Speichercontrollers: Empfänger beim Lesen, Befehle und Takt. Aus ihr entsteht auch VccDDQ.' 20 'Intel erlaubt mit 200S Boost bis 1,40 V. Nicht über 1,50 V.'
        if ((Get-DiagnoseDdr) -ge 5) {
            $liste += New-DiagnoseSchiene 'vccddq' 'VccDDQ' 'VDDQ TX, IVR Transmitter VDDQ' 'Sender im Speichercontroller: treibt beim Schreiben die Datenleitungen. Ein interner Regler macht sie aus VDD2.' 20 'Nicht über VDD2 und nicht über 1,45 V.' $(if ($plattform -eq 'arrowlake') { 'ASUS: dazu „VccDdqControl Bypass“ auf Disabled.' } else { '' })
        }
        if ($plattform -eq 'arrowlake') {
            $liste += New-DiagnoseSchiene 'vccclk' 'VccCLK' 'VccCLK' 'Eigener Regler der RAM-Schnittstelle im Prozessor, die genaue Aufgabe nennt Intel nicht. Zusammen mit VccIOG angehoben half er im Livetest mit DDR5-8200 gegen Rechenfehler unter Volllast. Einzelne falsche Bits beim Lesen kamen trotzdem wieder.' 20 'Keine Grenze von Intel. Nutzer berichten von etwa 1,10 bis 1,20 V.' 'ASUS: dazu „VccClkControl Bypass“ auf Disabled, sonst greift der eigene Wert womöglich nicht.'
            $liste += New-DiagnoseSchiene 'vcciog' 'VccIOG' 'VccIOG' 'Zweiter Regler der RAM-Schnittstelle. Im Livetest zugleich mit VccCLK angehoben, welcher der beiden half, ist offen.' 20 'Keine Grenze von Intel. Nutzer berichten von etwa 1,20 bis 1,35 V.' 'ASUS: dazu „VccIogControl Bypass“ auf Disabled.'
            $liste += New-DiagnoseSchiene 'vnnaon' 'VnnAON' 'VNNAON' 'Digitale Blöcke außerhalb der Kerne, nach Nutzerberichten auch D2D.' 20 'Intel gibt 0,77 V vor, nur wenige Schritte darüber.'
        }
    } else {
        $liste += New-DiagnoseSchiene 'vsoc' 'VSOC' 'CPU SOC, VDDCR_SOC' 'Speichercontroller und Teile des Infinity Fabric.' 25 $(if ($plattform -eq 'am5') { 'AMD begrenzt sie auf 1,30 V.' } else { $bios })
        if ($plattform -eq 'am5') { $liste += New-DiagnoseSchiene 'vddio' 'CPU VDDIO' 'VDDIO_MEM, VDDIO / MC' 'Ein- und Ausgänge des Speichercontrollers: Sender beim Schreiben, Befehle und Takt.' 20 $bios }
        $liste += New-DiagnoseSchiene 'vddp' 'VDDP' 'CLDO VDDP' 'Schnittstelle zum RAM im Prozessor.' 20 $bios
        $liste += New-DiagnoseSchiene 'vddg_iod' 'VDDG IOD' 'VDDG IOD' 'Infinity Fabric auf der Seite des I/O-Dies.' 20 $bios
        $liste += New-DiagnoseSchiene 'vddg_ccd' 'VDDG CCD' 'VDDG CCD' 'Infinity Fabric auf der Seite der CCDs.' 20 $bios
    }
    if ((Get-DiagnoseDdr) -ge 5) {
        $grenze = 'Wert aus dem EXPO- oder XMP-Profil, darüber nur mit gekühlten Riegeln.'
        if ($plattform -eq 'arrowlake') { $grenze = 'Intel erlaubt mit 200S Boost bis 1,40 V. Darüber nur mit gekühlten Riegeln.' }
        $liste += New-DiagnoseSchiene 'dram_vddq' 'DRAM VDDQ' 'DRAM VDDQ' 'Ein- und Ausgänge der RAM-Chips: Sender beim Lesen, Empfänger beim Schreiben.' 20 $grenze
        $liste += New-DiagnoseSchiene 'dram_vdd' 'DRAM VDD' 'DRAM VDD' 'Speicherzellen und Logik der RAM-Chips.' 20 $grenze
    } else {
        $liste += New-DiagnoseSchiene 'dram' 'DRAM-Spannung' 'DRAM Voltage' 'Speicherzellen sowie Ein- und Ausgänge der RAM-Chips.' 20 'Wert aus dem XMP-Profil, darüber nur mit gekühlten Riegeln.'
    }
    return $liste
}

# Was sich an einer Stelle der Reihe nach prüfen lässt: Kennung einer Spannung oder ein Satz.
function Get-DiagnoseRat([string]$stelle) {
    $plattform = Get-DiagnosePlattform
    $takt = 'RAM-Takt eine Stufe senken. Sind die Fehler dann weg, fehlt bei diesem Takt die Reserve.'
    # Auf dem Weg zum RAM liegt auch die interne Verbindung. Ein Versuch mit Werkstakt trennt beides.
    $intern = 'FCLK eine Stufe senken. Sind die Fehler dann weg, liegt es am Infinity Fabric und nicht am RAM.'
    if ($plattform -eq 'arrowlake') { $intern = 'NGU und D2D auf den Werkswert stellen. Sind die Fehler dann weg, liegt es an dieser Verbindung und nicht am RAM.' }
    $rat = @()
    switch ($stelle) {
        'kern' {
            if ($Cpu.intel) { $rat = @('Unter „Takt je Kern“ den Multiplikator um 1 senken oder den Spannungsaufschlag erhöhen.') }
            else { $rat = @('Unter „Curve Optimizer“ den Wert um 3 bis 5 anheben, etwa von −30 auf −25.') }
        }
        'ring' {
            if ($Cpu.intel) { $rat = @('Ring-Multiplikator im BIOS um 1 senken. Hilft das, reicht die Ringspannung für den alten Takt nicht.') }
            else { $rat = @('Der L3-Cache hängt an der Kernspannung: Curve Optimizer der betroffenen Kerne um 3 bis 5 anheben.') }
        }
        'fabric' {
            if ($plattform -eq 'arrowlake') { $rat = @('vccsa', 'vnnaon', 'NGU und D2D im BIOS um 1 senken.') }
            elseif ($Cpu.intel) { $rat = @('vccsa', 'Ring-Multiplikator im BIOS um 1 senken.') }
            else { $rat = @('vddg_iod', 'vddg_ccd', 'vsoc', 'FCLK eine Stufe senken.') }
        }
        'controller' {
            if ($plattform -eq 'arrowlake') { $rat = @('vccclk', 'vcciog', 'vccsa', 'vdd2', $takt) }
            elseif ($Cpu.intel) { $rat = @('vccsa', 'vdd2', $takt) } else { $rat = @('vsoc', 'vddp', $takt) }
        }
        'befehl' {
            if ($plattform -eq 'arrowlake') { $rat = @('vccclk', 'vcciog', 'vdd2', 'vccsa', 'dram_vdd', 'Command Rate auf 2N stellen.', $intern, $takt) }
            elseif ($Cpu.intel) { $rat = @('vdd2', 'vccsa', 'dram_vdd', 'Command Rate auf 2N stellen.', $takt) }
            elseif ($plattform -eq 'am5') { $rat = @('vddio', 'vsoc', 'dram_vdd', 'Gear Down Mode einschalten oder Command Rate auf 2T stellen.', $intern, $takt) }
            else { $rat = @('vsoc', 'dram_vdd', 'Gear Down Mode einschalten oder Command Rate auf 2T stellen.', $intern, $takt) }
        }
        'schreiben' {
            if ($plattform -eq 'arrowlake') { $rat = @('vccclk', 'vcciog', 'vccddq', 'dram_vddq', 'vdd2', $intern, $takt) }
            elseif ($Cpu.intel) { $rat = @('vccddq', 'dram_vddq', 'vdd2', $takt) }
            elseif ($plattform -eq 'am5') { $rat = @('vddio', 'dram_vddq', 'vddp', $intern, $takt) }
            else { $rat = @('dram_vddq', 'vddp', 'vsoc', $intern, $takt) }
        }
        'lesen' {
            if ($plattform -eq 'arrowlake') { $rat = @('dram_vddq', 'vdd2', 'vccclk', 'vcciog', $intern, $takt) }
            elseif ($Cpu.intel) { $rat = @('dram_vddq', 'vdd2', $takt) }
            elseif ($plattform -eq 'am5') { $rat = @('dram_vddq', 'vddp', 'vddio', $intern, $takt) }
            else { $rat = @('dram_vddq', 'vddp', 'vsoc', $intern, $takt) }
        }
        'zellen' {
            $rat = @('tREFI senken oder tRFC erhöhen. Die Zellen werden dann öfter oder länger aufgefrischt.', 'Riegel kühlen. Warme Zellen verlieren ihre Ladung schneller.', 'dram_vdd')
        }
    }
    # DDR4 kennt nur eine RAM-Spannung und bei Intel kein VccDDQ.
    if ((Get-DiagnoseDdr) -lt 5) {
        $neu = @()
        foreach ($r in $rat) {
            if ($r -eq 'vccddq') { continue }
            if ($r -eq 'dram_vddq' -or $r -eq 'dram_vdd') { $r = 'dram' }
            if ($neu -notcontains $r) { $neu += $r }
        }
        $rat = $neu
    }
    return $rat
}

# Aus den Kennungen werden Einträge für die Anzeige: Name der Spannung, Schritt, Aufgabe und Grenze.
function Expand-DiagnoseRat($rat) {
    $schienen = @{}
    foreach ($s in @(Get-DiagnoseSchienen)) { $schienen[[string]$s.id] = $s }
    $liste = @()
    foreach ($r in @($rat)) {
        if ($schienen.ContainsKey([string]$r)) {
            $s = $schienen[[string]$r]
            $liste += ,@{ schiene = $s.id; name = $s.name; schritt = $s.schritt; text = $s.rolle; tipp = $s.tipp; grenze = $s.grenze }
        } else {
            $liste += ,@{ schiene = ''; name = ''; schritt = 0; text = [string]$r; tipp = ''; grenze = '' }
        }
    }
    return $liste
}

# Eingestellte Spannungen. Auf AMD liest ZenStep sie ohnehin, bei Intel kommen sie aus den Riegeln und dem BIOS (Initialize-Volt), und was
# dort nicht lesbar ist, vom Nutzer. $speicher: was Get-SpeicherInfo schon gelesen hat, sonst wird es hier gelesen
function Get-DiagnoseSpannungen($speicher = $null) {
    $werte = @{}
    if ($Cpu.intel) { if ($Script:Buch) { foreach ($k in @($Script:Buch.spannungen.Keys)) { $werte[$k] = $Script:Buch.spannungen[$k] } }; return $werte }
    if ($null -eq $speicher) { try { $speicher = (Get-SpeicherInfo).speicher } catch { return $werte } }
    if ($null -eq $speicher) { return $werte }
    $felder = @{ vsoc = $speicher.VDDCR_SOC; vddp = $speicher.CLDO_VDDP; vddg_iod = $speicher.CLDO_VDDG_IOD; vddg_ccd = $speicher.CLDO_VDDG_CCD }
    if ($speicher.aod) {
        if ((Get-DiagnoseDdr) -ge 5) { $felder.dram_vdd = $speicher.aod.MemVddio; $felder.dram_vddq = $speicher.aod.MemVddq; $felder.vddio = $speicher.aod.ApuVddio }
        else { $felder.dram = $speicher.aod.MemVddio }
    }
    foreach ($name in @($felder.Keys)) {
        $wert = 0.0
        try { $wert = [double]$felder[$name] } catch { }
        if ($wert -gt 0.4 -and $wert -lt 2.5) { $werte[$name] = [Math]::Round($wert, 3) }
    }
    return $werte
}

# ---------------------------------------------------------------- WHEA-Meldungen einordnen

# Stelle des Weges, aus der ein WHEA-Ereignis stammt: kern, ring, fabric, controller, pcie oder leer. Gelesen werden die
# Fehlerregister des Ereignisses, nicht der Text, denn der hängt von der Sprache ab. Was sie bedeuten, steht in Get-McaText.
function Get-WheaStelle($ereignis) {
    $id = [int]$ereignis.Id
    if ($id -eq 16 -or $id -eq 17) { return @{ ort = 'pcie'; teil = '' } }
    if ($id -eq 47) { return @{ ort = 'controller'; teil = 'Speichercontroller' } }
    foreach ($r in @(Get-WheaRegister $ereignis)) {
        if ($null -eq $r) { continue }
        $m = Get-McaText ([int]$r.bank) ([string]$r.status) ([string]$r.ipid)
        if ($m.ort) { return @{ ort = [string]$m.ort; teil = [string]$m.teil } }
    }
    # Art des Fehlers laut Windows: 10 Bus, 11 Speichercontroller
    $art = 0
    try { if (($id -eq 18 -or $id -eq 19) -and $ereignis.Properties.Count -ge 7) { $art = [int]$ereignis.Properties[6].Value } } catch { }
    if ($art -eq 11) { return @{ ort = 'controller'; teil = 'Speichercontroller' } }
    if ($art -eq 10 -and $Cpu.amd) { return @{ ort = 'fabric'; teil = 'Infinity Fabric' } }
    return @{ ort = ''; teil = '' }
}

function Get-WheaOrt($ereignis) { return [string](Get-WheaStelle $ereignis).ort }

# WHEA-Meldungen der letzten 14 Tage, nur als Hinweis neben dem Befund: gezählt je Stelle und Kern.
function Get-DiagnoseSpuren {
    $anzahl = @{}
    $summe = 0
    $ereignisse = @()
    try { $ereignisse = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; StartTime = [DateTime]::Now.AddDays(-14) } -MaxEvents 200 -ErrorAction Stop) } catch { return @{ anzahl = 0; text = '' } }
    foreach ($ereignis in $ereignisse) {
        $ort = Get-WheaOrt $ereignis
        $name = 'ohne genaue Angabe'
        if ($ort -eq 'pcie') { $name = 'PCI Express' } elseif ($ort) { $name = Get-DiagnoseName $ort }
        if ($ort -eq 'kern') {
            try {
                $apic = [string][int]$ereignis.Properties[1].Value
                if ($Script:ApicZuKern.ContainsKey($apic)) { $name = Get-EinheitName ([int]$Script:ApicZuKern[$apic]) }
            } catch { }
        }
        if ($anzahl.ContainsKey($name)) { $anzahl[$name]++ } else { $anzahl[$name] = 1 }
        $summe++
    }
    if ($summe -eq 0) { return @{ anzahl = 0; text = '' } }
    $teile = @(foreach ($name in @($anzahl.Keys | Sort-Object { [int]$anzahl[$_] } -Descending)) { (Format-Mal $anzahl[$name]) + ' ' + $name })
    $zahl = [string]$summe
    if ($summe -ge 200) { $zahl = 'mindestens 200' }
    return @{ anzahl = $summe; text = ('In den 14 Tagen davor hat Windows ' + $zahl + ' WHEA-Meldungen notiert: ' + ($teile -join ', ') + '.') }
}

# ---------------------------------------------------------------- Rechnen mit Fehlerzahlen

# Zwei Messungen vergleichen: Wie wahrscheinlich ist ein so großer Unterschied, wenn sich in Wahrheit nichts geändert hat?
# $n1 Ereignisse in $t1 Sekunden gegen $n2 in $t2 Sekunden. Bei gleicher Fehlerrate fällt jedes Ereignis mit der
# Wahrscheinlichkeit t2 / (t1 + t2) in die zweite Messung (Binomialverteilung); gezählt wird die Seite, zu der es ausschlägt.
function Get-ZufallsWert([int]$n1, [double]$t1, [int]$n2, [double]$t2) {
    $n = $n1 + $n2
    if ($n -le 0 -or $t1 -le 0 -or $t2 -le 0) { return 1.0 }
    $q = $t2 / ($t1 + $t2)
    $k = $n2
    if ($n2 -gt $n * $q) { $k = $n1; $q = 1.0 - $q }
    # Mit Logarithmen, sonst wird die erste Wahrscheinlichkeit bei vielen Ereignissen zu klein für eine Kommazahl.
    $log = $n * [Math]::Log(1.0 - $q)
    $schritt = [Math]::Log($q / (1.0 - $q))
    $summe = 0.0
    for ($i = 0; $i -le $k; $i++) {
        $summe += [Math]::Exp($log)
        $log += [Math]::Log(($n - $i) / ($i + 1.0)) + $schritt
    }
    return [Math]::Min(1.0, $summe)
}

# Ereignisse einer Stelle in einem Abschnitt (0 bis 6), mit und ohne Last zusammen
function Get-DiagnoseZahl($stand, [string]$stelle, [int]$abschnitt) {
    $summe = 0
    for ($last = 0; $last -lt 2; $last++) {
        for ($art = 0; $art -lt 10; $art++) { if ($Script:DiagnoseArten[$art] -eq $stelle) { $summe += [int]$stand.ereignisse[$last][$abschnitt][$art] } }
    }
    return $summe
}

function Get-DiagnoseZeit($stand, [int]$abschnitt = -1) {
    $summe = 0.0
    for ($last = 0; $last -lt 2; $last++) {
        for ($s = 0; $s -lt 7; $s++) { if ($abschnitt -lt 0 -or $s -eq $abschnitt) { $summe += [double]$stand.zeit[$last][$s] } }
    }
    return $summe
}

# ---------------------------------------------------------------- Befund

function New-DiagnoseStelle([string]$id) {
    return @{ id = $id; name = (Get-DiagnoseName $id); ereignisse = 0; whea = 0; last = @(0, 0); abschnitte = @(0, 0, 0, 0, 0, 0, 0); arten = @(0, 0, 0, 0, 0, 0, 0, 0, 0, 0); staerke = ''; text = @(); rat = @() }
}

# Kern oder E-Gruppe eines logischen Prozessors
function Get-DiagnoseEinheit([int]$lp) {
    if ($Cpu.intel) {
        $einheit = Get-EinheitVonLp $lp
        if ($null -eq $einheit) { return -1 }
        return [int]$einheit
    }
    if ($Cpu.smt) { return [int][Math]::Floor($lp / 2) }
    return $lp
}

# Ereignisse je Kern oder E-Gruppe, $spalten: 1 Lesen, 2 Schreiben, 3 Befehl, 4 Rechnen, 5 Ring
function Get-DiagnoseKerne($stand, $spalten) {
    $je = @{}
    if ($null -eq $stand) { return $je }
    foreach ($zeile in @($stand.cpus)) {
        if ($null -eq $zeile) { continue }
        $n = 0
        foreach ($s in $spalten) { $n += [int]$zeile[$s] }
        if ($n -le 0) { continue }
        $einheit = [string](Get-DiagnoseEinheit ([int]$zeile[0]))
        if ($je.ContainsKey($einheit)) { $je[$einheit] += $n } else { $je[$einheit] = $n }
    }
    return $je
}

# Die eine Einheit, aus der mindestens 80 % von wenigstens fünf Ereignissen kommen, sonst -1.
function Get-DiagnoseHaupteinheit($je) {
    $summe = 0; $meist = 0; $einheit = -1
    foreach ($k in @($je.Keys)) {
        $n = [int]$je[$k]
        $summe += $n
        if ($n -gt $meist) { $meist = $n; $einheit = [int]$k }
    }
    if ($summe -lt 5 -or $meist -lt 0.8 * $summe) { return -1 }
    return $einheit
}

function Format-Mal([int]$n) {
    if ($n -eq 1) { return 'einmal' }
    return ([string]$n + '-mal')
}

function Format-DiagnoseEinheiten($je) {
    $teile = @(foreach ($k in @($je.Keys | Sort-Object { [int]$je[$_] } -Descending)) { if ([int]$k -ge 0) { (Get-EinheitName ([int]$k)) + ' (' + [int]$je[$k] + ')' } })
    if ($teile.Count -gt 6) { $teile = @($teile[0..5]) + 'weitere' }
    return ($teile -join ', ')
}

# Trifft es immer dieselbe Datenleitung oder dieselbe Achtergruppe? Dort ist die Reserve am kleinsten.
function Get-DiagnoseLeitung($zaehler) {
    if ($null -eq $zaehler) { return $null }
    $n = [int]$zaehler.ereignisse
    if ($n -lt 4) { return $null }
    foreach ($art in @('leitungen', 'gruppen')) {
        $liste = @($zaehler[$art])
        $meist = 0; $nummer = -1; $summe = 0
        for ($i = 0; $i -lt $liste.Count; $i++) {
            $summe += [int]$liste[$i]
            if ([int]$liste[$i] -gt $meist) { $meist = [int]$liste[$i]; $nummer = $i }
        }
        # Sind je Ereignis mehrere betroffen, ist es keine einzelne Leitung oder Gruppe.
        if ($summe -gt 1.5 * $n) { continue }
        $grenze = 0.7
        if ($art -eq 'gruppen') { $grenze = 0.9 }
        if ($meist -ge $grenze * $n) { return @{ art = $art; nummer = $nummer; treffer = $meist; von = $n } }
    }
    return $null
}

# So viele Datenleitungen hat ein Teilkanal. Bei DDR5 kommt ein 64-Bit-Wort deshalb in zwei Takten an, bei DDR4 in einem.
function Get-LeitungZahl { if ((Get-DiagnoseDdr) -lt 5) { return 64 }; return 32 }

# Datenleitung, auf der ein falsches Wort ankam, -1 bei mehreren
function Get-FehlerLeitung([string]$erwartet, [string]$gelesen) {
    if ($erwartet -notmatch '^[0-9A-Fa-f]{1,16}$' -or $gelesen -notmatch '^[0-9A-Fa-f]{1,16}$') { return -1 }
    $anders = [Convert]::ToInt64($erwartet, 16) -bxor [Convert]::ToInt64($gelesen, 16)
    $breite = Get-LeitungZahl
    $nummern = @(0..63 | Where-Object { (($anders -shr $_) -band 1) -eq 1 } | ForEach-Object { $_ % $breite } | Sort-Object -Unique)
    if ($nummern.Count -ne 1) { return -1 }
    return [int]$nummern[0]
}

# Dasselbe für eine Messung der Diagnose: die eine Leitung, auf der mehr als die Hälfte der falschen Bits lag
function Get-StandLeitung($stand) {
    if ($null -eq $stand) { return -1 }
    $n = 0; $je = @{}
    foreach ($id in @('lesen', 'schreiben')) {
        if ($null -eq $stand[$id]) { continue }
        $n += [int]$stand[$id].ereignisse
        $liste = @($stand[$id].leitungen)
        for ($i = 0; $i -lt $liste.Count; $i++) { if ([int]$liste[$i] -gt 0) { $je[$i] = [int]$je[$i] + [int]$liste[$i] } }
    }
    $meist = @($je.Keys | Where-Object { 2 * [int]$je[$_] -gt $n })
    if ($meist.Count -ne 1) { return -1 }
    return [int]$meist[0]
}

# Teilkanal, auf dem mehr als die Hälfte der falschen Bits beim Lesen und Schreiben lag, -1 ohne Zuordnung
function Get-StandKanal($stand) {
    $a = Get-KanalZahl $stand 'lesen'
    $b = Get-KanalZahl $stand 'schreiben'
    if ($null -eq $a) { return -1 }
    return (Get-Hauptkanal @(0..3 | ForEach-Object { [int]$a[$_] + [int]$b[$_] }) 0.51)
}

# Die gespeicherten Messungen der Diagnose, in denen es eine einzelne Leitung war. Die Datei wird nur nach einer Änderung neu gelesen.
function Get-DiagnoseLeitungen {
    if ($null -eq $Script:DiagnoseLeitungen) {
        $Script:DiagnoseLeitungen = @(foreach ($e in @(Read-DiagnoseLaeufe)) { $nr = Get-StandLeitung $e.stand; if ($nr -ge 0) { @{ lauf = [string]$e.id; zeit = [string]$e.zeit; leitung = $nr; kanal = (Get-StandKanal $e.stand); info = $e.kanal } } })
    }
    return $Script:DiagnoseLeitungen
}

# Der Verlauf der Diagnose hat sich geändert: Die Leitungen neu sammeln, und auch den Befund zum jüngsten Fehllauf neu rechnen, denn
# er nutzt sie und die Zeit ohne Fehler.
function Reset-DiagnoseLeitungen {
    $Script:DiagnoseLeitungen = $null
    $Script:LaufBefund = $null
    $Script:KernVersion++
}

# Welche einzelnen Datenleitungen waren seit 14 Tagen vor dem Lauf von $zeit falsch? RAM-Test, „NGU und D2D“ und diese Diagnose, je
# Lauf eine, denn mehrere Fehler in einem Lauf können dieselbe Ursache haben. Auch spätere Läufe zählen, sie sagen dasselbe über
# die Leitung. $dabei: die laufende Messung, sie steht noch nicht im Verlauf.
function Get-LeitungSpur([string]$zeit, $dabei = $null) {
    $spur = @()
    if ($dabei) { $spur += ,$dabei }
    foreach ($f in @($Script:Fehlschlaege.liste.ToArray())) {
        if ([string]$f.typ -ne 'DATEN') { continue }
        $nr = -1
        if ($null -ne $f.leitung) { $nr = [int]$f.leitung }
        elseif ([string]$f.bits -match ' Bit (\d+)\.') { $nr = [int]$Matches[1] % (Get-LeitungZahl) }   # so stand es bis 0.50.2 da
        if ($nr -lt 0) { continue }
        $kanal = -1
        if ($null -ne $f.kanal) { $kanal = [int]$f.kanal }
        $spur += ,@{ lauf = [string]$f.lauf; zeit = [string]$f.zeit; leitung = $nr; kanal = $kanal; info = $f.kanalInfo }
    }
    foreach ($x in @(Get-DiagnoseLeitungen)) { if (-not $dabei -or [string]$x.lauf -ne [string]$dabei.lauf) { $spur += ,$x } }
    $lauf = ConvertFrom-Zeitstempel $zeit
    if ($null -eq $lauf) { return $spur }
    return @($spur | Where-Object { $z = ConvertFrom-Zeitstempel $_.zeit; $z -and $z -ge $lauf.AddDays(-14) })
}

# Trifft es über mehrere Läufe immer wieder dieselbe Leitung? Leer, solange auch Zufall es erklärt. Ist zu jedem Lauf der Speicherkanal
# bekannt, zählt er mit, denn dieselbe Nummer auf einem anderen Kanal ist eine andere Leitung. Ist er nur bei einem Teil bekannt und
# dort verschieden, gibt es keine Aussage.
function Get-LeitungBefund($spur) {
    $spur = @($spur)
    if ($spur.Count -lt 2) { return '' }
    $breite = Get-LeitungZahl
    $mit = @($spur | Where-Object { $null -ne $_.kanal -and [int]$_.kanal -ge 0 })
    # $schritt 1: jeder der vier Teilkanäle zählt für sich, 2: nur die beiden Controller, 0: der Kanal bleibt außen vor
    $schritt = 0
    $plaetze = $breite
    if ($mit.Count -eq $spur.Count) {
        $schritt = 1
        if (@($mit | Where-Object { -not $_.info.teilkanal }).Count -gt 0) { $schritt = 2 }
        $plaetze = $breite * 4 / $schritt
    }
    $je = @{}
    $wo = @{}
    foreach ($x in $spur) {
        $nr = [int]$x.leitung
        if ($schritt -gt 0) {
            $kanal = [int][Math]::Floor([int]$x.kanal / $schritt) * $schritt
            $nr += $breite * $kanal
            $wo[$nr] = ' auf ' + (Format-Kanal @{ namen = @($x.info.namen); teilkanal = ($schritt -eq 1) } $kanal)
        }
        $je[$nr] = [int]$je[$nr] + 1
    }
    $folge = @($je.Keys | Sort-Object { -1000 * [int]$je[$_] + [int]$_ })
    $erste = [int]$folge[0]
    if ($schritt -eq 0 -and @($mit | Where-Object { [int]$_.leitung -eq $erste } | ForEach-Object { [int][Math]::Floor([int]$_.kanal / 2) } | Sort-Object -Unique).Count -gt 1) { return '' }
    $p = Get-KernZufall ([int]$je[$erste]) $spur.Count (1.0 / $plaetze) $plaetze
    if ($p -ge 0.05) { return '' }
    $teile = @(foreach ($nr in @($folge | Select-Object -First 4)) { (Format-Mal $je[$nr]) + ' Nummer ' + ([int]$nr % $breite) + [string]$wo[$nr] })
    if ($folge.Count -gt 4) { $teile += 'dazu weitere' }
    $seit = ConvertFrom-Zeitstempel (@($spur | ForEach-Object { [string]$_.zeit } | Sort-Object)[0])
    $wann = 'Bisher war in '
    if ($seit) { $wann = 'Seit dem ' + $seit.ToString('dd.MM.', $Script:Invariant) + ' war in ' }
    return ($wann + $spur.Count + ' Läufen genau eine Datenleitung falsch: ' + ($teile -join ', ') + '. Zufällig käme das in ' + (Format-Zufall $p) + ' der Fälle vor. ' + (Get-LeitungDeutung ('Leitung ' + ($erste % $breite)) 'sie'))
}

# Eine schwache Leitung heißt nicht gleich schlechter Kontakt: Fehlt allen ein wenig Reserve, fällt nur die schwächste auf.
function Get-LeitungDeutung([string]$wer, [string]$sie) {
    return ($wer + ' hat wohl die kleinste Reserve: Fehlt überall ein wenig Spannung, fällt ' + $sie + ' zuerst aus. Hilft weder mehr Spannung noch weniger Takt, liegt es eher am Kontakt.')
}

# Der Reihe nach: Spannung an Sender und Empfänger, dann der Takt, erst danach Kontakte und Sockel. $riegel: aus Get-RiegelBefund
function Get-LeitungRat([string]$id, $riegel = $null) {
    $alle = @(Get-DiagnoseRat $id)
    $volt = @($alle | Where-Object { @('dram_vddq', 'vdd2', 'vccddq', 'vddio', 'vddp', 'dram') -contains [string]$_ } | Select-Object -First 2)
    $takt = @($alle | Where-Object { [string]$_ -match '^RAM-Takt' })
    if ($riegel -and $riegel.name) { return @($volt + $takt + (Get-RiegelTausch $riegel 'Hilft beides nicht')) }
    return @($volt + $takt + 'Hilft beides nicht: Riegel herausnehmen, Kontakte reinigen und neu einsetzen. Danach jeden Riegel einzeln messen, um den schwachen zu finden.' + 'Bleibt der Fehler bei jedem Riegel, Sitz und Anpressdruck der CPU im Sockel prüfen.')
}

# $lauf: lauf und zeit der Messung, dann zählen für eine auffällige Datenleitung auch frühere Läufe.
function Get-DiagnoseBefund($stand, $whea, $lastLauf = $null, $lauf = $null) {
    $stellen = @{}
    foreach ($id in $Script:DiagnoseStellen) { $stellen[$id] = New-DiagnoseStelle $id }
    $zeit = @(0.0, 0.0)
    if ($stand) {
        for ($last = 0; $last -lt 2; $last++) {
            for ($s = 0; $s -lt 7; $s++) {
                $zeit[$last] += [double]$stand.zeit[$last][$s]
                for ($art = 0; $art -lt 10; $art++) {
                    $n = [int]$stand.ereignisse[$last][$s][$art]
                    if ($n -le 0) { continue }
                    $x = $stellen[$Script:DiagnoseArten[$art]]
                    $x.ereignisse += $n
                    $x.last[$last] += $n
                    $x.abschnitte[$s] += $n
                    $x.arten[$art] += $n
                }
            }
        }
    }
    $hinweise = @()
    $pcie = 0; $unklar = 0; $wheaKerne = @{}
    foreach ($w in @($whea)) {
        if ($null -eq $w) { continue }
        if ($stellen.ContainsKey([string]$w.ort)) { $stellen[[string]$w.ort].whea++ } elseif ([string]$w.ort -eq 'pcie') { $pcie++ } else { $unklar++ }
        if ([string]$w.ort -eq 'kern' -and $null -ne $w.kern) { $k = [string][int]$w.kern; if ($wheaKerne.ContainsKey($k)) { $wheaKerne[$k]++ } else { $wheaKerne[$k] = 1 } }
    }
    if ($pcie -gt 0) { $hinweise += ('Windows meldete ' + $pcie + ' WHEA-Fehler auf PCI Express. Das betrifft Grafikkarte, SSD oder Steckplatz, nicht den RAM.') }
    if ($unklar -gt 0) { $hinweise += ('Windows meldete ' + $unklar + ' WHEA-Fehler, die sich keiner Stelle zuordnen lassen. Sie stehen im Protokoll.') }

    # Fehler auf dem Weg zum RAM, die fast alle von einem Kern kommen: Den Weg benutzen alle Kerne, also liegt es an diesem.
    $weg = Get-DiagnoseKerne $stand @(1, 2, 3)
    $einzelner = Get-DiagnoseHaupteinheit $weg
    $wegZahl = 0
    $mehr = ''
    if ($einzelner -ge 0) {
        foreach ($id in @('lesen', 'schreiben', 'befehl')) { $wegZahl += [int]$stellen[$id].ereignisse; $stellen[$id].ereignisse = 0 }
        $stellen['kern'].ereignisse += $wegZahl
    }

    $liste = @()
    foreach ($id in $Script:DiagnoseStellen) {
        $x = $stellen[$id]
        $zahl = [int]$x.ereignisse + [int]$x.whea
        if ($zahl -le 0) { continue }
        $x.staerke = 'erster Hinweis'
        if ($zahl -ge 10) { $x.staerke = 'deutlich' } elseif ($zahl -ge 4) { $x.staerke = 'wahrscheinlich' }
        $text = @()
        $rat = @(Get-DiagnoseRat $id)
        $n = [int]$x.ereignisse
        $riegel = $null
        $kanaele = $null
        if ($n -gt 0 -and $lauf -and @('befehl', 'schreiben', 'lesen', 'zellen') -contains $id) {
            $kanaele = Get-KanalZahl $stand $id
            if ($null -ne $kanaele) {
                # Kurz vor dieser Messung umgebaut: Was davor war, sagt nichts mehr über den Platz.
                $spur = $null
                if ($null -eq $lauf.aenderung -or [string]$lauf.aenderung.was -ne 'riegel') { $spur = Get-RiegelSpur $id $lauf.kanal ([string]$lauf.zeit) ([string]$lauf.lauf) }
                $riegel = Get-RiegelBefund $lauf.kanal $kanaele $spur
            }
        }
        switch ($id) {
            'kern' {
                if ([int]$x.arten[7] -gt 0) {
                    $x.staerke = 'eindeutig'
                    $text += ('Dieselbe Rechnung ergab ' + (Format-Mal $x.arten[7]) + ' ein falsches Ergebnis. Der RAM ist daran nicht beteiligt.')
                    $wo = Format-DiagnoseEinheiten (Get-DiagnoseKerne $stand @(4))
                    if ($wo) { $text += ('Betroffen: ' + $wo + '.') }
                }
                if ($wegZahl -gt 0) { $text += ([string]$wegZahl + ' Fehler auf dem Weg zum RAM kamen fast alle von ' + (Get-EinheitName $einzelner) + '. Diesen Weg benutzen alle Kerne gemeinsam, gestört ist also dieser Kern und nicht der RAM.') }
                if ([int]$x.whea -gt 0) {
                    $wo = Format-DiagnoseEinheiten $wheaKerne
                    if ($wo) { $wo = ' Kerne laut Windows: ' + $wo + '.' }
                    $text += ('Windows meldete ' + [int]$x.whea + ' WHEA-Fehler aus dem Inneren der Kerne.' + $wo)
                }
            }
            'ring' {
                if ($n -gt 0) {
                    $x.staerke = 'eindeutig'
                    $text += ('Beim Austausch zwischen den Kernen kamen ' + (Format-Mal $n) + ' falsche Daten an, ohne dass der RAM beteiligt war.')
                }
                if ([int]$x.whea -gt 0) { $text += ('Windows meldete ' + [int]$x.whea + ' WHEA-Fehler aus dem L3-Cache.') }
            }
            'fabric' {
                if ($n -gt 0) {
                    $x.staerke = 'eindeutig'
                    $text += ('Zwischen den CCDs kamen ' + (Format-Mal $n) + ' falsche Daten an, ohne dass der RAM beteiligt war.')
                }
                if ([int]$x.whea -gt 0) { $text += ('Windows meldete ' + [int]$x.whea + ' WHEA-Fehler auf der internen Verbindung.') }
            }
            'controller' { $text += ('Windows meldete ' + [int]$x.whea + ' WHEA-Fehler aus dem Speichercontroller.') }
            'befehl' {
                $text += 'Ganze Cachezeilen waren falsch, nicht nur einzelne Bits. So sieht es aus, wenn ein Befehl oder eine Adresse nicht richtig ankommt.'
                $teile = @()
                if ([int]$x.arten[4] -gt 0) { $teile += ((Format-Mal $x.arten[4]) + ' stand noch der alte Inhalt da, der Schreibbefehl ging verloren') }
                if ([int]$x.arten[5] -gt 0) { $teile += ((Format-Mal $x.arten[5]) + ' lagen dort die Daten einer anderen Adresse') }
                if ([int]$x.arten[1] -gt 0) { $teile += ((Format-Mal $x.arten[1]) + ' kam beim Lesen eine unbrauchbare Zeile zurück') }
                if ([int]$x.arten[3] -gt 0) { $teile += ((Format-Mal $x.arten[3]) + ' stand eine unbrauchbare Zeile im RAM') }
                if ($teile.Count -gt 0) { $satz = $teile -join ', '; $text += ($satz.Substring(0, 1).ToUpper() + $satz.Substring(1) + '.') }
            }
            'schreiben' { $text += ('Die Daten standen ' + (Format-Mal $n) + ' schon falsch im RAM und blieben es bei jedem weiteren Lesen. Gestört ist der Weg vom Prozessor zum RAM.') }
            'lesen' { $text += ('Die Daten kamen ' + (Format-Mal $n) + ' falsch an, im RAM standen sie aber richtig: Beim erneuten Lesen stimmten sie. Gestört ist der Weg vom RAM zum Prozessor.') }
            'zellen' {
                $fest = 0
                if ($stand) { $fest = [int]$stand.fest }
                if ($n -gt $fest) {
                    $text += ('Bereits geprüfte Daten waren später ' + (Format-Mal ($n - $fest)) + ' falsch, ohne dass sie jemand neu geschrieben hat. Das spricht für Zellen, die ihre Ladung nicht lange genug halten.')
                    if ([int]$stand.wieder -gt 0) { $text += 'Es trifft immer wieder dieselben Stellen.' }
                } else { $rat = @() }
                if ($fest -gt 0) {
                    $stellenText = 'Eine Stelle blieb'
                    if ($fest -gt 1) { $stellenText = [string]$fest + ' Stellen blieben' }
                    $text += ($stellenText + ' auch nach neuem Schreiben falsch. Das spricht für eine defekte Zelle, daran ändert keine Spannung etwas.')
                    $rat = @(Get-RiegelErsatz $riegel) + $rat
                }
            }
        }
        $mitLeitung = $false
        if ($id -eq 'lesen' -or $id -eq 'schreiben') {
            $leitung = $null
            if ($stand) { $leitung = Get-DiagnoseLeitung $stand[$id] }
            # Dieselbe Nummer auf einem anderen Kanal ist eine andere Leitung.
            $auf = ''
            if ($leitung -and $null -ne $kanaele) {
                $kanal = Get-Hauptkanal $kanaele 0.7
                if ($kanal -lt 0) { $leitung = $null } else { $auf = ' auf ' + (Format-Kanal $lauf.kanal $kanal) }
            }
            if ($leitung) {
                $x.leitung = $leitung
                if ($leitung.art -eq 'leitungen') { $text += ('Bei ' + $leitung.treffer + ' von ' + $leitung.von + ' Fehlern war es dieselbe Datenleitung, Nummer ' + $leitung.nummer + $auf + '. ' + (Get-LeitungDeutung 'Sie' 'sie')) }
                else { $text += ('Bei ' + $leitung.treffer + ' von ' + $leitung.von + ' Fehlern war es dieselbe Gruppe aus acht Leitungen' + $auf + ', also meist derselbe RAM-Chip. ' + (Get-LeitungDeutung 'Er' 'er')) }
                $rat = @(Get-LeitungRat $id $riegel)
                $mitLeitung = $true
            } elseif ($lauf -and -not $mehr) {
                # Eine Messung findet oft nur einen Fehler, mehrere zusammen zeigen trotzdem, ob es immer dieselbe Leitung ist.
                $nr = Get-StandLeitung $stand
                if ($nr -ge 0) {
                    $mehr = Get-LeitungBefund (Get-LeitungSpur $lauf.zeit @{ lauf = [string]$lauf.lauf; zeit = [string]$lauf.zeit; leitung = $nr; kanal = (Get-StandKanal $stand); info = $lauf.kanal })
                    if ($mehr) { $text += $mehr; $rat = @(Get-LeitungRat $id $riegel); $mitLeitung = $true }
                }
            }
        }
        if (@('befehl', 'schreiben', 'lesen') -contains $id) {
            # Nur beim Umschalten zwischen Lesen und Schreiben: Dann fehlt eher Zeit als Spannung.
            if ($n -ge 4 -and [int]$x.abschnitte[4] -ge 0.75 * $n) {
                $text += 'Fast alle fielen, während gleichzeitig gelesen und geschrieben wurde. Das spricht für zu knappe Umschaltzeiten.'
                $rat = @('tRDWR und tWRRD um 2 erhöhen, erst danach Spannungen ändern.') + $rat
            }
            $p = Get-ZufallsWert ([int]$x.last[0]) $zeit[0] ([int]$x.last[1]) $zeit[1]
            if ($p -lt 0.05 -and $zeit[0] -gt 0 -and $zeit[1] -gt 0 -and ([int]$x.last[1] / $zeit[1]) -gt ([int]$x.last[0] / $zeit[0])) {
                $x.unterLast = $true
                if ($lastLauf -and [double]$lastLauf.sekunden -gt 0) { $text += ('In den Runden mit N63 als Last waren es ' + [int]$x.last[1] + ' Fehler, ohne ihn ' + [int]$x.last[0] + '. N63 fordert die Kerne und den RAM zugleich: Vielleicht bricht unter Last eine Spannung ein oder etwas wird zu warm, vielleicht hatte der RAM aber auch nur mehr zu tun.') }
                else { $text += ('Unter Volllast der Kerne waren es ' + [int]$x.last[1] + ' Fehler, ohne ' + [int]$x.last[0] + '. Das spricht für eine Spannung, die unter Last einbricht, oder für zu viel Wärme.') }
            }
        }
        if ($riegel -and $riegel.text) {
            if (-not (Test-RiegelGenannt ($text -join ' ') $riegel)) { $text += $riegel.text }
            if ($riegel.sicher -and $riegel.name -and -not $mitLeitung -and $id -ne 'zellen') { $rat = @($rat) + (Get-RiegelTausch $riegel 'Hilft nichts davon') }
        }
        $x.text = $text
        $x.rat = @(Expand-DiagnoseRat $rat)
        Add-RiegelTipp $x.rat $riegel
        $liste += ,$x
    }
    if (@(Get-LastFehlerListe $lastLauf).Count -gt 0) { $liste += ,(New-DiagnoseLastStelle $lastLauf (@($liste | Where-Object { @('controller', 'befehl', 'schreiben', 'lesen', 'zellen') -contains [string]$_.id }).Count -gt 0)) }
    if ($liste.Count -gt 1 -and @('kern', 'ring', 'fabric') -contains [string]$liste[0].id) { $hinweise = @('Solange schon im Prozessor etwas gestört ist, sind die Befunde dahinter unsicher. Erst das beheben, dann noch einmal messen.') + $hinweise }
    return @{ stellen = $liste; hinweise = $hinweise; satz = (Get-DiagnoseSatz $liste) }
}

# Überschrift des Befunds
function Get-DiagnoseSatz($liste) {
    if (@($liste).Count -eq 0) { return 'Kein Fehler auf dem ganzen Weg' }
    # Gestörte Kerne, Ring oder Fabric gehen vor, sonst zählt die Stelle mit den meisten Fehlern.
    $erste = $null
    foreach ($x in @($liste)) {
        if ($null -eq $erste) { $erste = $x; continue }
        if (@('kern', 'ring', 'fabric') -contains [string]$erste.id) { break }
        if (([int]$x.ereignisse + [int]$x.whea) -gt ([int]$erste.ereignisse + [int]$erste.whea)) { $erste = $x }
    }
    if ($erste.satz) { return [string]$erste.satz }
    $ring = 'Es hakt schon im Prozessor, im L3-Cache'
    if ($Cpu.intel) { $ring = 'Es hakt schon im Prozessor, im Ring oder L3-Cache' }
    $saetze = @{
        kern = 'Zuerst die Rechenkerne stabil machen'; ring = $ring; fabric = 'Es hakt auf der internen Verbindung'
        controller = 'Es hakt im Speichercontroller'; befehl = 'Es hakt bei Befehlen und Adressen'; schreiben = 'Es hakt beim Schreiben zum RAM'
        lesen = 'Es hakt beim Lesen aus dem RAM'; zellen = 'Speicherzellen verlieren Daten'
    }
    return [string]$saetze[[string]$erste.id]
}

# Nach einem Absturz zählt, was bis dahin gemessen oder von Windows gemeldet wurde. Gibt es nichts davon, bleibt nur der
# Abschnitt, in dem es passierte.
function Add-DiagnoseAbsturz($befund, [int]$abschnitt) {
    if ($abschnitt -lt 1 -or $abschnitt -gt 8) { $befund.satz = 'Absturz während der Vorbereitung'; return }
    $id = @('kern', 'ring', 'lesen', 'schreiben', 'controller', 'befehl', 'zellen', 'last')[$abschnitt - 1]
    $befund.satz = 'Absturz im Abschnitt „' + (Get-DiagnoseAbschnitt $abschnitt) + '“'
    if (@($befund.stellen).Count -gt 0) { return }
    $x = New-DiagnoseStelle $id
    $x.staerke = 'Verdacht'
    $x.text = @('Der PC stürzte ab, während vor allem dieser Teil belastet wurde. Ein Absturz sagt weniger aus als ein gezählter Fehler: Auch ein instabiler Kern kann ihn auslösen.')
    if ($id -eq 'last') { $id = 'befehl' }
    $x.rat = @(Expand-DiagnoseRat (Get-DiagnoseRat $id))
    $befund.stellen = @(,$x)
}

# ---------------------------------------------------------------- Gegenprobe

# Was der Nutzer seit der letzten Messung geändert hat. Spannungen in Volt, der RAM-Takt in MT/s, alles andere als Text. auto: was davon im
# BIOS auf Auto steht oder stand. In von und nach steht dann, was dabei anlag, oder null.
function Get-DiagnoseAenderung($anfrage, $vorher = $null) {
    if ($null -eq $anfrage) { return $null }
    $was = [string]$anfrage.was
    $text = ([string]$anfrage.text).Trim()
    if ($text.Length -gt 80) { $text = $text.Substring(0, 80) }
    $a = @{ was = $was; name = ''; von = $null; nach = $null; einheit = ''; text = $text }
    foreach ($s in @(Get-DiagnoseSchienen)) { if ([string]$s.id -eq $was) { $a.name = [string]$s.name; $a.einheit = 'V' } }
    if ($a.einheit -eq 'V') {
        $a.auto = @()
        foreach ($k in @('von', 'nach')) {
            if (([string]$anfrage[$k]).Trim() -eq 'auto') { $a.auto += $k; continue }
            $a[$k] = Get-FabricSpannung $anfrage[$k] $a.name
            if ($null -eq $a[$k]) { throw ('Bitte den alten und den neuen Wert für ' + $a.name + ' eintragen, oder „Auto“.') }
        }
        if ($a.auto.Count -eq 2 -or ($a.auto.Count -eq 0 -and $a.von -eq $a.nach)) { throw 'Alter und neuer Wert sind gleich.' }
        # Was auf Auto anlag: bei der Messung davor, bei der Suche nach der Reserve steht es dabei
        if ($a.auto -contains 'nach') { $a.nach = (Get-AutoVolt)[$was] }
        if ($a.auto -contains 'von') { if ($null -ne $anfrage.wert) { $a.von = [double]$anfrage.wert } elseif ($vorher -and $vorher.autoVolt -is [hashtable]) { $a.von = $vorher.autoVolt[$was] } }
        return $a
    }
    switch ($was) {
        'takt' {
            $a.name = 'RAM-Takt'; $a.einheit = 'MT/s'
            $a.von = Get-FabricFaktor $anfrage.von 'Der alte RAM-Takt' 1600 20000
            $a.nach = Get-FabricFaktor $anfrage.nach 'Der neue RAM-Takt' 1600 20000
            if ($a.von -eq $a.nach) { throw 'Alter und neuer Wert sind gleich.' }
        }
        'timing' { $a.name = 'Timing' }
        'riegel' { $a.name = 'Riegel oder Steckplatz' }
        'andere' { $a.name = 'Anderes' }
        'nichts' { $a.name = 'Nichts, nur wiederholt' }
        default  { throw 'Bitte auswählen, was geändert wurde.' }
    }
    if ($was -eq 'andere' -and -not $text) { throw 'Bitte kurz eintragen, was geändert wurde.' }
    return $a
}

function Format-DiagnoseAenderung($a) {
    if ($null -eq $a) { return '' }
    if ([string]$a.einheit -eq 'V') {
        if ($null -ne $a.von -and $null -ne $a.nach -and @(@($a.auto) | Where-Object { $_ }).Count -eq 0) { return ([string]$a.name + ' ' + ([double]$a.von).ToString('0.000', $Script:Deutsch) + ' auf ' + (Format-Volt $a.nach)) }
        return ([string]$a.name + ' ' + (@(foreach ($k in @('von', 'nach')) { if ($null -eq $a[$k] -or @($a.auto) -contains $k) { Format-Auto $a[$k] } else { Format-Volt $a[$k] } }) -join ' auf '))
    }
    if ([string]$a.einheit -eq 'MT/s') { return ([string]$a.name + ' ' + [int]$a.von + ' auf ' + [int]$a.nach + ' MT/s') }
    if ($a.text) { return ([string]$a.name + ': ' + [string]$a.text) }
    return [string]$a.name
}

# Vergleicht zwei Messungen Stelle für Stelle. Gezählt wird nur in Abschnitten, in denen die Stelle in einer der beiden
# Messungen auffiel, denn ein Abschnitt mit sehr vielen Fehlern endet früher.
function Get-DiagnoseVergleich($vorher, $nachher, $aenderung) {
    $a = $vorher.stand
    $b = $nachher.stand
    $zeilen = @()
    $n1 = 0; $n2 = 0
    foreach ($id in (@($Script:DiagnoseStellen) + 'last')) {
        $x = 0; $y = 0; $tx = 0.0; $ty = 0.0
        if ($id -eq 'last') {
            # Fehler der Last zählen nur, wenn sie in beiden Messungen lief.
            if ($vorher.last -and $nachher.last) { $x = @(Get-LastFehlerListe $vorher.last).Count; $y = @(Get-LastFehlerListe $nachher.last).Count; $tx = [double]$vorher.last.sekunden; $ty = [double]$nachher.last.sekunden }
        } elseif ($a -and $b) {
            for ($s = 0; $s -lt 7; $s++) {
                $ax = Get-DiagnoseZahl $a $id $s
                $bx = Get-DiagnoseZahl $b $id $s
                if ($ax + $bx -eq 0) { continue }
                $x += $ax; $y += $bx
                $tx += Get-DiagnoseZeit $a $s
                $ty += Get-DiagnoseZeit $b $s
            }
            # WHEA-Meldungen haben keinen Abschnitt, sie zählen über die ganze Messung.
            if ($x + $y -eq 0) {
                $x = @($vorher.whea | Where-Object { $null -ne $_ -and [string]$_.ort -eq $id }).Count
                $y = @($nachher.whea | Where-Object { $null -ne $_ -and [string]$_.ort -eq $id }).Count
                $tx = Get-DiagnoseZeit $a
                $ty = Get-DiagnoseZeit $b
            }
        }
        if ($x + $y -eq 0 -or $tx -le 0 -or $ty -le 0) { continue }
        $n1 += $x; $n2 += $y
        $p = Get-ZufallsWert $x $tx $y $ty
        $urteil = 'unklar'
        if ($p -lt 0.05) { if ($y / $ty -lt $x / $tx) { $urteil = 'besser' } else { $urteil = 'schlechter' } }
        elseif ($x + $y -ge 40) { $urteil = 'gleich' }
        $zeilen += ,@{ id = $id; name = (Get-DiagnoseName $id); vorher = $x; nachher = $y; jeStundeVorher = [Math]::Round($x * 3600 / $tx, 1); jeStundeNachher = [Math]::Round($y * 3600 / $ty, 1); zufall = [Math]::Round($p, 4); urteil = $urteil }
    }
    $besser = @($zeilen | Where-Object { $_.urteil -eq 'besser' })
    $schlechter = @($zeilen | Where-Object { $_.urteil -eq 'schlechter' })
    $v = @{ mit = [string]$vorher.id; zeilen = $zeilen; urteil = 'unklar'; satz = ''; text = '' }
    $hoch = $null
    if ($aenderung -and [string]$aenderung.einheit -eq 'V' -and $null -ne $aenderung.von -and $null -ne $aenderung.nach) {
        # Bei Auto steht dort ein gerundeter Messwert: Unter 10 mV Abstand ist nicht sicher, in welche Richtung es ging.
        $um = [double]$aenderung.nach - [double]$aenderung.von
        if (@(@($aenderung.auto) | Where-Object { $_ }).Count -eq 0 -or [Math]::Abs($um) -gt 0.0101) { $hoch = ($um -gt 0) }
    }
    if ([string]$nachher.ergebnis -eq 'absturz' -and [string]$vorher.ergebnis -ne 'absturz') {
        $v.urteil = 'schlechter'; $v.satz = 'Mit der Änderung stürzte der PC ab'; $v.text = 'Zurück auf den alten Wert.'
        return $v
    }
    if ([string]$vorher.ergebnis -eq 'absturz' -and [string]$nachher.ergebnis -ne 'absturz' -and $n1 -eq 0 -and $n2 -eq 0 -and $a -and $b) {
        # Der Absturz zählt wie ein einzelner Fehler: Erst nach der 19-fachen Zeit ohne Absturz liegt Zufall unter 5 %.
        $bis = Get-DiagnoseZeit $a
        $minuten = [int][Math]::Ceiling($bis * 19 / 60)
        $v.satz = 'Diesmal kein Absturz'; $v.text = 'Das kann Zufall sein. Vorher stürzte der PC nach ' + (Format-Hms $bis) + ' ab, sicher ist es erst nach ' + $minuten + ' min ohne Absturz.'
        if ((Get-ZufallsWert 1 $bis 0 (Get-DiagnoseZeit $b)) -lt 0.05) { $v.urteil = 'besser'; $v.satz = 'Kein Absturz mehr'; $v.text = 'Danach den RAM-Test laufen lassen.' }
        return $v
    }
    if ($besser.Count -gt 0 -and $schlechter.Count -gt 0) {
        $v.urteil = 'verschoben'; $v.satz = 'Die Fehler haben sich verschoben'
        $v.text = 'Weniger bei „' + (@($besser | ForEach-Object { $_.name }) -join '“, „') + '“, mehr bei „' + (@($schlechter | ForEach-Object { $_.name }) -join '“, „') + '“. Den halben Schritt versuchen.'
    } elseif ($besser.Count -gt 0) {
        $v.urteil = 'besser'; $v.satz = 'Weniger Fehler als vorher'
        if ($n2 -eq 0) { $v.satz = 'Keine Fehler mehr'; $v.text = 'Mit der Dauer „Gründlich“ bestätigen und danach den RAM-Test laufen lassen.' }
        elseif ($hoch -eq $true) { $v.text = 'Die Spannung war hier zu niedrig. Einen Schritt weiter anheben und noch einmal messen, höchstens bis zur Grenze in der Übersicht.' }
        elseif ($hoch -eq $false) { $v.text = 'Hier half weniger Spannung. Einen Schritt weiter senken und noch einmal messen.' }
        else { $v.text = 'Die Änderung hilft. In dieser Richtung weitergehen und noch einmal messen.' }
    } elseif ($schlechter.Count -gt 0) {
        $v.urteil = 'schlechter'; $v.satz = 'Mehr Fehler als vorher'
        if ($n1 -eq 0 -and $hoch -eq $false) {
            $mv = [int][Math]::Round(([double]$aenderung.von - [double]$aenderung.nach) * 1000)
            $v.satz = 'Reserve gefunden'
            $v.text = 'Mit ' + $mv + ' mV weniger treten Fehler auf bei „' + (@($schlechter | ForEach-Object { $_.name }) -join '“, „') + '“. Die Reserve von ' + [string]$aenderung.name + ' ist also kleiner als ' + $mv + ' mV. Zurück auf den alten Wert.'
        } elseif ($hoch -eq $true) { $v.text = 'Mehr Spannung schadet hier. Zurück auf den alten Wert und den nächsten Punkt der Liste prüfen.' }
        else { $v.text = 'Zurück auf den alten Wert.' }
    } elseif ($n1 + $n2 -eq 0) {
        $v.urteil = 'gleich'; $v.satz = 'Beide Messungen ohne Fehler'
        $v.text = 'Die Änderung zeigt keine Wirkung, weil es keine Fehler zu zählen gibt.'
        if ($hoch -eq $false) { $v.text = 'Der niedrigere Wert reicht auch. Noch einen Schritt senken, um die Reserve zu finden.' }
    } elseif (@($zeilen | Where-Object { $_.urteil -eq 'gleich' }).Count -gt 0) {
        $v.urteil = 'gleich'; $v.satz = 'Kein Unterschied'
        $v.text = 'Hier liegt der Engpass nicht. Zurück auf den alten Wert und den nächsten Punkt der Liste prüfen.'
    } else {
        $v.satz = 'Noch nicht sicher'
        $v.text = 'Vorher ' + $n1 + ', jetzt ' + $n2 + ' Fehler: Bei so wenigen kann der Unterschied Zufall sein.'
        if ($n1 -gt 0 -and $n2 -eq 0) {
            # So lange müsste es ohne Fehler laufen, bis Zufall unter 5 % liegt.
            $minuten = [int][Math]::Ceiling((Get-DiagnoseZeit $a) * ([Math]::Pow(0.05, -1.0 / $n1) - 1) / 60)
            if ($minuten -le (Get-DiagnoseStufe 'lang').minuten) { $v.text += (' Bleibt es ' + (Format-Dauer ($minuten * 60)) + ' ohne Fehler, ist es ein klares Ergebnis.') }
            else { $v.text += ' Besser beide Messungen mit der Dauer „Gründlich“ oder „Lang“ wiederholen.' }
        } else { $v.text += ' Mit der Dauer „Gründlich“ oder „Lang“ wiederholen.' }
    }
    return $v
}

# ---------------------------------------------------------------- Last während der Messung

# In jeder zweiten Runde rechnet ein Teil der Kerne mit voller Last. Am schnellsten findet Fehler y-cruncher mit dem Test N63,
# deshalb läuft er dort mit, sobald der RAM an der Reihe ist: Er belastet Kerne und RAM so, wie es echte Fehler auslöst, und
# die übrigen Threads schreiben, lesen und ordnen ein, was dabei falsch wird. Ohne y-cruncher rechnet das Prüfprogramm selbst.

# Welche logischen Prozessoren rechnen? Ein Drittel, den Rest braucht der RAM. Bei zwei Kernarten zuerst P-Kerne, denn sie ziehen
# den meisten Strom; zwei bleiben für den RAM. Der Rest kommt reihum aus den E-Gruppen. Sonst jeder dritte.
function Get-DiagnoseLastLps {
    $anzahl = [int]$Cpu.threads
    $p = @(); $gruppen = @()
    if ($Cpu.intel) { for ($i = 0; $i -lt [int]$Cpu.einheitenAnzahl; $i++) { if ([string]$Cpu.einheiten[$i].art -eq 'P') { $p += @(Get-EinheitLps $i)[0] } else { $gruppen += ,@(Get-EinheitLps $i) } } }
    if ($p.Count -lt 3 -or $gruppen.Count -eq 0) {
        $platz = 2
        if ($anzahl -eq 2) { $platz = 1 }
        return @(0..($anzahl - 1) | Where-Object { $_ % 3 -eq $platz })
    }
    $n = [int][Math]::Floor($anzahl / 3)
    $wahl = @($p | Select-Object -First ([Math]::Min($n, $p.Count - 2)))
    for ($k = 0; $k -lt 8 -and $wahl.Count -lt $n; $k++) { foreach ($g in $gruppen) { if ($wahl.Count -lt $n -and $k -lt @($g).Count) { $wahl += [int]$g[$k] } } }
    return @($wahl | Sort-Object)
}

# Die Suche nach der Reserve misst anders: Dort zählt nur, mit welcher Spannung mehr Fehler kommen, nicht an welcher Stelle. Die
# halbe Zeit laufen die eigenen Muster, danach rechnet N63 auf allen Kernen. Beide finden Verschiedenes: Im Livetest mit DDR5-8200
# fand N63 mit niedrigem VccCLK und VccIOG 7 Fehler in 47 min, der RAM-Test nur einen in 73. Mit den höheren Werten blieb N63
# fehlerfrei, und einzelne gekippte Bits fielen nur noch beim Prüfen der Daten auf. teil 3: Messungen aus 0.50.2, dort war es ein
# Drittel in Runden von 4 min.
function Get-DiagnosePlan($stufe, $last) {
    if ($null -eq $last -or -not $last.allein) { return @{ minuten = [int]$stufe.minuten; runden = [int]$stufe.runden; nachlauf = 0 } }
    if ([int]$last.teil -eq 2) { $eigene = [int]([int]$stufe.minuten / 2); $jeRunde = 6 }
    else { $eigene = [int]([int]$stufe.minuten / 3); $jeRunde = 4 }
    $runden = 2 * [Math]::Max(1, [int][Math]::Floor($eigene / $jeRunde / 2))
    return @{ minuten = $eigene; runden = $runden; nachlauf = ([int]$stufe.minuten - $eigene) * 60 }
}

# Last für eine neue Messung, $null ohne y-cruncher. $allein: N63 rechnet nach den Runden auf allen Kernen, sonst in jeder zweiten
# Runde neben den Mustern. Eine Gegenprobe braucht dieselbe Last wie die Messung davor.
function New-DiagnoseLast($vorher, [bool]$allein = $false, [int]$teil = 2) {
    if ($vorher) {
        if ($null -eq $vorher.last) { return $null }
        $allein = [bool]$vorher.last.allein
        $teil = [int]$vorher.last.teil
    }
    Update-Voraussetzungen
    if (-not $Script:Vor.yc) {
        if ($vorher) { throw 'Die Messung davor lief mit y-cruncher als Last. Bitte unter „Einrichtung“ die Komponenten laden.' }
        return $null
    }
    # Den Speicher bekommt N63 dann erst, wenn der des Prüfprogramms frei ist.
    if ($allein) { return @{ test = 'N63'; lps = @(0..([int]$Cpu.threads - 1)); speicherMb = 0; sekunden = 0.0; fehler = @(); aus = ''; allein = $true; teil = $(if ($teil -eq 2) { 2 } else { 3 }) } }
    $lps = @(Get-DiagnoseLastLps)
    if ($lps.Count -eq 0) { return $null }
    # Höchstens ein Viertel des freien Speichers, sonst bliebe zu wenig zum Prüfen.
    $bytes = [Math]::Min([double]$Script:SpeicherJeLp * $lps.Count, (Get-FreierSpeicher) * 0.25)
    if ($bytes -lt 64MB * $lps.Count) { return $null }
    return @{ test = 'N63'; lps = $lps; speicherMb = [int]($bytes / 1MB); sekunden = 0.0; fehler = @(); aus = ''; allein = $false }
}

# So viel lässt das Prüfprogramm frei: für Windows wie sonst auch, dazu der Speicher der Last
function Get-DiagnoseReserveMb($last) {
    $mb = 4096
    try { $mb = [Math]::Max($mb, [int]([double](Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).TotalVisibleMemorySize / 10240)) } catch { }
    return ($mb + [int]$last.speicherMb + 512)
}

function Get-LastName([int]$lp) {
    $i = Get-DiagnoseEinheit $lp
    if ($i -lt 0) { return ('LP ' + $lp) }
    if ($Cpu.intel -and [string]$Cpu.einheiten[$i].art -eq 'E') { return ('LP ' + $lp + ' in ' + (Get-EinheitName $i)) }
    return (Get-EinheitName $i)
}

function Start-DiagnoseLast {
    $last = $Script:Diagnose.last
    $job = $Script:DiagnoseJob
    try {
        $exe = Get-YcExe ([string]$Script:Einst.ycruncher.binary) 'stress'
        $log = Join-Path $Pfade.Arbeit 'y-cruncher-diagnose.log'
        Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
        $konfig = Join-Path $Pfade.Arbeit 'diagnose-last.cfg'
        # Allein bekommt er so viel wie unter „NGU und D2D“.
        if ($last.allein -and [int]$last.speicherMb -le 0) { $last.speicherMb = [int]((Get-FabricYcSpeicher) / 1MB) }
        # Alle 40 Sekunden ein neuer Durchgang: Danach prüft er sein Ergebnis.
        Write-YcKonfig $konfig @($last.lps) @{ ycruncher = @{ sekundenProTest = 40; tests = @($last.test) } } ([long]$last.speicherMb * 1MB)
        $prozess = Start-Konsolenprogramm $exe ('priority:-1 colors:0 pause:-2 skip-warnings logfile:"' + $log + '" config "' + $konfig + '"') $Pfade.Arbeit
        if ($null -eq $prozess) { throw 'y-cruncher konnte nicht gestartet werden.' }
        Set-Bindung $prozess 0
        $jetzt = [DateTime]::Now
        $job.lastUm = $jetzt
        $job.last = @{ prozess = $prozess; start = $jetzt; programm = 'ycruncher'; logPfad = $log; logPos = [long]0; logRest = ''; zeilen = 0; letzteZeilen = (New-Object System.Collections.ArrayList); test = ''; bestanden = 0 }
    } catch { Disable-DiagnoseLast $_.Exception.Message }
}

# Lässt sich y-cruncher nicht nutzen, rechnet das Prüfprogramm ab jetzt selbst. Sollte er allein rechnen, endet die Messung: Sonst
# zählte Zeit als fehlerfrei, in der gar nichts lief.
function Disable-DiagnoseLast([string]$grund) {
    $Script:Diagnose.last.aus = $grund
    if ($Script:Diagnose.last.allein) {
        $Script:Diagnose.meldung = 'y-cruncher lief nicht: ' + $grund
        Write-Ereignis 'warnung' ('Diagnose: Die Messung hält an. ' + $Script:Diagnose.meldung)
        Stop-Diagnose
        return
    }
    try { [System.IO.File]::WriteAllText(($Script:DiagnoseJob.statusPfad + '.eigen'), '') } catch { }
    Write-Ereignis 'warnung' ('Diagnose: Die Last läuft ohne y-cruncher weiter. ' + $grund)
}

function Stop-DiagnoseLast {
    $job = $Script:DiagnoseJob
    if ($null -eq $job -or $null -eq $job.last) { return }
    Stop-JobProzess $job.last
    $job.last = $null
}

# Bei jedem Schritt der Messung: starten, wenn eine Runde mit Last beim RAM ankommt oder nach den Runden nur noch er rechnen soll
# (Abschnitt 8), sonst beenden. Nach einem Fehler hält y-cruncher von selbst an und startet hier neu.
function Step-DiagnoseLast {
    $d = $Script:Diagnose
    $job = $Script:DiagnoseJob
    $last = $d.last
    if ($null -eq $last) { return }
    $soll = (-not $last.aus -and $d.stand -and [string]$d.stand.zustand -eq 'laeuft' -and $d.stand.last -eq $true -and [int]$d.stand.abschnitt -ge 3 -and -not $job.stoppUm)
    if ($last.allein -and [int]$d.stand.abschnitt -ne 8) { $soll = $false }
    $yc = $job.last
    if ($null -eq $yc) { if ($soll) { Start-DiagnoseLast }; return }
    $jetzt = [DateTime]::Now
    $last.sekunden = [Math]::Round([double]$last.sekunden + ($jetzt - $job.lastUm).TotalSeconds, 1)
    $job.lastUm = $jetzt
    $zeile = Read-JobZeilen $yc
    $beendet = $true
    try { $beendet = $yc.prozess.HasExited } catch { }
    if ($beendet -and -not $zeile) {
        Start-Sleep -Milliseconds 300
        $zeile = Read-JobZeilen $yc
        if (-not $zeile -and $yc.logRest -and (Test-Fehlerzeile 'ycruncher' ([string]$yc.logRest))) { $zeile = ([string]$yc.logRest).Trim() }
    }
    if (-not $zeile -and -not $beendet) { if (-not $soll) { Stop-DiagnoseLast }; return }
    $sofort = (-not $zeile -and [int]$yc.zeilen -eq 0 -and ($jetzt - $yc.start).TotalSeconds -lt 20)
    Stop-DiagnoseLast
    if ($sofort) { Disable-DiagnoseLast 'Es hat sich sofort beendet.'; return }
    $f = @{ zeit = (Get-Zeitstempel); nach = [int]$last.sekunden; lp = $null; kern = -1; grund = 'Unerwartet beendet' }
    $wo = ''
    if ($zeile) {
        $f.grund = [string]$zeile
        if ($zeile -match '(?i)core\D{0,12}(\d+)') { $f.lp = [int]$Matches[1]; $f.kern = Get-DiagnoseEinheit $f.lp; $wo = ' auf ' + (Get-LastName $f.lp) }
    }
    $last.fehler = @($last.fehler) + ,$f
    Write-Ereignis 'warnung' ('Diagnose: Fehler in ' + $last.test + $wo + ' nach ' + (Format-Ms ([double]$last.sekunden)) + ' min Last. ' + $f.grund)
    if (@($last.fehler).Count -lt 30) { return }
    if (-not $last.allein) { Disable-DiagnoseLast 'Es fand schon 30 Fehler, mehr ändert am Befund nichts.'; return }
    Write-Ereignis 'info' 'Diagnose: Nach 30 Fehlern endet die Messung früher, mehr ändert am Vergleich nichts.'
    $job.genug = $true
    Stop-Diagnose
}

function Get-LastFehlerListe($last) { if ($null -eq $last) { return @() }; return @(@($last.fehler) | Where-Object { $null -ne $_ }) }

# Fehler, die y-cruncher als Last selbst fand. Er rechnet mit großem Speicher: Trifft es verschiedene Kerne, liegt es am Weg zum
# RAM, trifft es auffallend oft denselben, an diesem Kern. $eingeordnet: Andere Threads haben schon gezeigt, wo der Weg gestört ist.
function New-DiagnoseLastStelle($last, [bool]$eingeordnet) {
    $fehler = @(Get-LastFehlerListe $last)
    $x = New-DiagnoseStelle 'last'
    $x.ereignisse = $fehler.Count
    $je = @{}
    foreach ($f in $fehler) { if ($null -ne $f.lp) { $lp = [string][int]$f.lp; if ($je.ContainsKey($lp)) { $je[$lp]++ } else { $je[$lp] = 1 } } }
    $folge = @($je.Keys | Sort-Object { [int]$je[$_] } -Descending)
    $wo = @(foreach ($lp in @($folge | Select-Object -First 6)) { $name = Get-LastName ([int]$lp); if ([int]$je[$lp] -gt 1) { $name += ' (' + $je[$lp] + ')' }; $name })
    $wie = ' min als Last und fand '
    if ($last.allein) { $wie = ' min auf allen Kernen und fand ' }
    $satz = 'y-cruncher ' + $last.test + ' lief ' + (Format-Ms ([double]$last.sekunden)) + $wie + $(if ($fehler.Count -eq 1) { 'einen Fehler' } else { [string]$fehler.Count + ' Fehler' })
    if ($wo.Count -gt 0) { $satz += ': ' + ($wo -join ', ') }
    $x.text = @($satz + '.')
    $x.rat = @()
    $einheiten = @($folge | ForEach-Object { Get-DiagnoseEinheit ([int]$_) } | Sort-Object -Unique)
    $lps = @($last.lps).Count
    $meist = 0
    if ($folge.Count -gt 0) { $meist = [int]$je[$folge[0]] }
    $summe = 0
    foreach ($lp in $folge) { $summe += [int]$je[$lp] }
    $zufall = Get-KernZufall $meist $summe (1.0 / [Math]::Max(2, $lps)) $lps
    if ($meist -ge 2 -and $zufall -lt 0.05) {
        $name = Get-LastName ([int]$folge[0])
        $x.staerke = 'deutlich'
        $x.satz = 'Unter Last versagt vor allem ' + $name
        $x.text = @($x.text) + ($name + ' versagte auffallend oft. Zufällig käme das in ' + (Format-Zufall $zufall) + ' der Fälle vor, das spricht für diesen Kern und gegen den RAM.')
        $x.rat = @('Links auf „Kernmessung“ gehen und diesen Kern einzeln messen.') + @(Get-DiagnoseRat 'kern')
    } elseif ($einheiten.Count -ge 2) {
        $x.staerke = 'wahrscheinlich'
        if ($einheiten.Count -ge 3) { $x.staerke = 'deutlich' }
        $x.satz = 'Unter Last ist der Weg zum RAM gestört'
        $x.text = @($x.text) + 'Ein schwacher Kern fiele immer wieder selbst aus. Wechselt der Kern, ist gestört, was alle gemeinsam benutzen: der Weg zum RAM.'
        if ($eingeordnet) { $x.text = @($x.text) + 'Welche Richtung es ist, zeigen die anderen Befunde dieser Messung.' } else { $x.rat = @(Get-DiagnoseRat 'befehl') }
    } else {
        $x.staerke = 'erster Hinweis'
        $x.satz = 'Unter Last fiel ein Fehler, die Stelle ist noch offen'
        $x.text = @($x.text) + 'Ob dieser Kern oder der Weg zum RAM schuld ist, zeigt sich erst mit weiteren Fehlern: Trifft es wieder denselben Kern, liegt es an ihm, sonst am RAM.'
        if (-not $eingeordnet) { $x.rat = @('Mit der Dauer „Gründlich“ oder „Lang“ noch einmal messen, ohne etwas zu ändern.') }
    }
    $x.rat = @(Expand-DiagnoseRat $x.rat)
    return $x
}

# ---------------------------------------------------------------- Ablauf

function Read-DiagnoseLaeufe {
    $daten = Read-Json $Pfade.Diagnosen
    if ($daten -and $daten.laeufe) { return @($daten.laeufe | Where-Object { $null -ne $_ }) }
    return @()
}

function Save-DiagnoseEintrag($eintrag) {
    $liste = New-Object System.Collections.ArrayList
    foreach ($alt in @(Read-DiagnoseLaeufe)) { [void]$liste.Add($alt) }
    [void]$liste.Add($eintrag)
    while ($liste.Count -gt 60) { $liste.RemoveAt(0) }
    Write-Json $Pfade.Diagnosen @{ laeufe = $liste.ToArray() }
    Reset-DiagnoseLeitungen
    $Script:DiagnoseVersion++
}

function Get-DiagnoseEintrag([string]$id) {
    if (-not $id) { return $null }
    foreach ($e in @(Read-DiagnoseLaeufe)) { if ([string]$e.id -eq $id) { return $e } }
    return $null
}

function Remove-DiagnoseEintrag([string]$id) {
    Write-Json $Pfade.Diagnosen @{ laeufe = @(Read-DiagnoseLaeufe | Where-Object { [string]$_.id -ne $id }) }
    Reset-DiagnoseLeitungen
    $Script:DiagnoseVersion++
}

# Verlauf samt allem, was die Seite zum Beschriften braucht
function Get-DiagnoseVerlauf {
    $abschnitte = @(1..8 | ForEach-Object { Get-DiagnoseAbschnitt $_ })
    $stellen = @{}
    foreach ($id in $Script:DiagnoseStellen) { $stellen[$id] = Get-DiagnoseName $id }
    return @{ laeufe = @(Read-DiagnoseLaeufe); schienen = @(Get-DiagnoseSchienen); abschnitte = $abschnitte; stellen = $stellen }
}

# Stand des Testprogramms ohne die Beispiele, die nur ins Protokoll gehören
function Get-DiagnoseStandKurz($stand) {
    if ($null -eq $stand) { return $null }
    $kurz = @{}
    foreach ($name in @('zustand', 'runde', 'runden', 'abschnitt', 'last', 'anteil', 'sekunden', 'gesamtSekunden', 'threads', 'ramThreads', 'ccds', 'mbImTest', 'bus', 'grosseSeiten', 'zeit', 'gb', 'ereignisse', 'zeilen', 'fest', 'wieder', 'lesen', 'schreiben', 'cpus', 'kanaele')) { $kurz[$name] = $stand[$name] }
    return $kurz
}

# Die ersten Fehler einzeln, höchstens 24: wann, wo im Testbereich und auf welchem Kanal
function Get-DiagnoseFaelle($stand) {
    if ($null -eq $stand) { return @() }
    return @(foreach ($b in @($stand.beispiele)) {
        if ($null -eq $b) { continue }
        $kanal = -1
        if ($null -ne $b.kanal) { $kanal = [int]$b.kanal }
        @{ sekunden = [double]$b.sekunden; abschnitt = [int]$b.abschnitt; last = ($b.last -eq $true); klasse = [int]$b.klasse; cpu = [int]$b.cpu; bits = [int]$b.bits; leitungen = [string]$b.leitungen; takte = [string]$b.takte; stelle = [long]$b.stelle; kanal = $kanal }
    })
}

function Start-Diagnose($anfrage) {
    if ($Script:DiagnoseJob) { throw 'Die Diagnose läuft bereits.' }
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') { throw 'Während eines Laufs ist keine Diagnose möglich.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Während eines Benchmarks ist keine Diagnose möglich.' }
    if ($Script:RamJob) { throw 'Während des RAM-Tests ist keine Diagnose möglich.' }
    if (Test-FabricAktiv) { throw 'Während der Messung für NGU und D2D ist keine Diagnose möglich.' }
    if ($Script:KernJob) { throw 'Während der Kernmessung ist keine Diagnose des RAM möglich.' }
    if ($Script:KompProzess) { throw 'Die Komponenten werden gerade installiert.' }
    if (-not (Test-Path -LiteralPath $Pfade.DiagnoseExe)) { throw 'ZenStep-Diagnose.exe fehlt im Ordner „werkzeuge“ des Programmordners.' }
    $stufe = Get-DiagnoseStufe $anfrage.stufe
    $vergleich = [string]$anfrage.vergleich
    $aenderung = $null
    $vorher = $null
    if ($vergleich) {
        $vorher = Get-DiagnoseEintrag $vergleich
        if ($null -eq $vorher) { throw 'Die Messung, mit der verglichen werden soll, steht nicht mehr im Verlauf.' }
    }
    if ($Script:Volt.riegel.Count -gt 0) { Update-RamVolt }
    if ($Script:Volt.prozessor.Count -gt 0) { Update-ProzessorVolt }
    if ($vergleich -or $anfrage.reserve) {
        $aenderung = Get-DiagnoseAenderung $anfrage.aenderung $vorher
        if ($null -eq $aenderung -and $vergleich) { throw 'Bitte auswählen, was geändert wurde.' }
        if ($aenderung -and [string]$aenderung.einheit -eq 'V') {
            $neu = @{}; $jetztAuto = @()
            if (@($aenderung.auto) -contains 'nach') { $jetztAuto = @([string]$aenderung.was) } else { $neu[[string]$aenderung.was] = $aenderung.nach }
            $widerspruch = Get-VoltWiderspruch $neu $jetztAuto
            if (-not $widerspruch) { $widerspruch = Get-VoltOhneWirkung $aenderung }
            if ($widerspruch) { throw $widerspruch }
            if ($neu.Count -gt 0) { Update-BuchSpannungen $neu }
            elseif ($Cpu.intel -and $null -ne $Script:Buch.spannungen[[string]$aenderung.was]) { $rest = $Script:Buch.spannungen.Clone(); $rest.Remove([string]$aenderung.was); Set-BuchSpannungen $rest }
        }
    }
    $last = New-DiagnoseLast $vorher ([bool]$anfrage.allein) ([int]$anfrage.teil)
    $plan = Get-DiagnosePlan $stufe $last
    $einstellung = $null
    try { $einstellung = Get-RamEinstellung } catch { Write-Log 'info' ('Diagnose: Die Speichereinstellungen ließen sich nicht lesen: ' + $_.Exception.Message) }
    $karte = Get-Kanalkarte
    $ordner = Join-Path $Pfade.Arbeit 'diagnose'
    if (-not (Test-Path -LiteralPath $ordner)) { New-Item -ItemType Directory -Path $ordner -Force | Out-Null }
    $statusPfad = Join-Path $ordner 'status.json'
    foreach ($alt in @($statusPfad, ($statusPfad + '.stopp'), ($statusPfad + '.neu'), ($statusPfad + '.eigen'))) { Remove-Item -LiteralPath $alt -Force -ErrorAction SilentlyContinue }
    $bus = 32
    if ((Get-DiagnoseDdr) -lt 5) { $bus = 64 }
    $argumente = '--status "' + $statusPfad + '" --minuten ' + $plan.minuten + ' --runden ' + $plan.runden + ' --bus ' + $bus
    # Bis 0.50 rechnete einfach jeder dritte Prozessor als Last, das ist auch die Vorgabe des Prüfprogramms. Eine Gegenprobe zu so
    # einer Messung macht es genauso, sonst wären beide nicht vergleichbar. Zu erkennen sind sie am fehlenden RAM-Training.
    if ($null -eq $vorher -or $vorher.ContainsKey('training')) { $argumente += ' --last-cpus ' + (@(Get-DiagnoseLastLps) -join ',') }
    if ($karte -and $karte.karte) { $argumente += ' --kanal ' + $karte.karte }
    if ($plan.nachlauf -gt 0) { $argumente += ' --nachlauf ' + $plan.nachlauf }
    elseif ($last) { $argumente += ' --fremdlast 1 --reserve-mb ' + (Get-DiagnoseReserveMb $last) }
    $prozess = Start-Konsolenprogramm $Pfade.DiagnoseExe $argumente $ordner
    if ($null -eq $prozess) { throw 'Die Diagnose konnte nicht gestartet werden.' }
    Set-Bindung $prozess 0
    $jetzt = [DateTime]::Now
    $Script:DiagnoseJob = @{ prozess = $prozess; start = $jetzt; statusPfad = $statusPfad; stoppUm = $null; gelesenUm = $jetzt; wheaUm = $jetzt; merkerUm = $null; signatur = '' }
    $Script:Diagnose = @{
        id = $jetzt.ToString('yyyyMMdd-HHmmss'); zeit = Get-Zeitstempel; status = 'vorbereitung'; stufe = $stufe.stufe; runden = $plan.runden; minuten = $stufe.minuten
        einstellung = $einstellung; spannungen = (Get-DiagnoseSpannungen); auto = @($Script:Volt.auto); autoVolt = (Get-AutoVolt); vergleichMit = $vergleich; aenderung = $aenderung; last = $last; training = (Update-RamTraining); reserve = [bool]$anfrage.reserve
        stand = $null; whea = @(); spuren = (Get-DiagnoseSpuren); befund = $null; vergleich = $null; meldung = ''; beispiele = 0; kanal = (Get-KanalInfo $karte); faelle = @()
    }
    $Script:DiagnoseVersion++
    Write-DiagnoseMerker
    $text = 'Diagnose (Beta) gestartet: ' + (Format-Dauer ($stufe.minuten * 60)) + '.'
    if ($vergleich) { $text += (' Gegenprobe: ' + (Format-DiagnoseAenderung $aenderung) + '.') }
    Write-Ereignis 'info' $text
    # Auch diese Zeit zählt für die Einstellung. Messungen mit gesenkter Spannung nicht, sie stehen bei „Reserve suchen“.
    if (-not $anfrage.reserve -or $null -eq $aenderung) { Start-BuchTest ([string]$Script:Diagnose.id) 'diagnose' (Get-DiagnoseTestName $last) }
}

# Name im Laufbuch. Mit anderer Last ist es ein anderer Test, denn verglichen wird nur gleicher mit gleichem.
function Get-DiagnoseTestName($last) {
    if ($null -eq $last) { return 'RAM-Diagnose ohne y-cruncher' }
    if ($last.allein) { return 'Reserve-Messung' }
    return 'RAM-Diagnose'
}

# Kerne, auf denen N63 als Last falsch rechnete
function Get-DiagnoseAusfaelle($eintrag) { return @(foreach ($f in @(Get-LastFehlerListe $eintrag.last)) { if ($null -ne $f.kern -and [int]$f.kern -ge 0) { @{ kern = [int]$f.kern; lp = $f.lp } } }) }

# Befund einer Messung. Während der Suche nach der Reserve ohne Ratschläge: Was im BIOS zu ändern ist, sagt dort die Suche.
function Get-MessungBefund($d) {
    $b = Get-DiagnoseBefund $d.stand $d.whea $d.last @{ lauf = [string]$d.id; zeit = [string]$d.zeit; kanal = $d.kanal; aenderung = $d.aenderung }
    if (Test-OhneRat $d $b) { Hide-DiagnoseRat $b }
    return $b
}

# Fallen schon ohne Änderung viele Fehler, hilft eine Gegenprobe mehr als die Suche: Dann bleiben die Ratschläge stehen.
function Test-OhneRat($d, $befund) {
    if (-not $d.reserve) { return $false }
    if ($d.aenderung) { return $true }
    return (-not (Test-ReserveViele @{ ergebnis = [string]$d.status; fehler = (Get-ReserveZahl @{ befund = $befund; ergebnis = [string]$d.status }) }))
}

function Hide-DiagnoseRat($befund) {
    foreach ($x in @($befund.stellen)) { if ($null -ne $x) { $x.rat = @() } }
    $hinweis = 'Diese Messung gehört zur Suche nach der Reserve. Was als Nächstes im BIOS zu tun ist, steht links unter „Reserve suchen“.'
    if (@($befund.stellen).Count -gt 0 -and @($befund.hinweise) -notcontains $hinweis) { $befund.hinweise = @($befund.hinweise) + $hinweis }
}

# Mittlere Leistung des Prozessors, solange der RAM an der Reihe ist, getrennt nach Runden ohne und mit Last. Sie steht am Ende im
# Protokoll und zeigt, wie hart die Messung wirklich war.
function Add-DiagnoseWatt {
    $d = $Script:Diagnose
    $job = $Script:DiagnoseJob
    if ($null -eq $job -or $null -eq $d.stand -or [int]$d.stand.abschnitt -lt 3) { return }
    $watt = $null
    if ($Cpu.intel) { if ($Script:IntelMess) { $watt = $Script:IntelMess.leistung } } elseif ($Script:Smu) { $watt = $Script:Smu.ppt }
    if ($null -eq $watt -or [double]$watt -le 0) { return }
    $art = 'ohne Last'
    if ($d.stand.last -eq $true) { $art = 'mit Last' }
    if ([int]$d.stand.abschnitt -eq 8) { $art = 'N63 auf allen Kernen' }
    # Die ersten 8 Sekunden zählen nicht, bis sich die Last eingependelt hat.
    $jetzt = [DateTime]::Now
    if ([string]$job.wattArt -ne $art) { $job.wattArt = $art; $job.wattAb = $jetzt.AddSeconds(8) }
    if ($jetzt -lt $job.wattAb) { return }
    if ($null -eq $d.watt) { $d.watt = @{} }
    if (-not $d.watt.ContainsKey($art)) { $d.watt[$art] = @{ summe = 0.0; anzahl = 0 } }
    $d.watt[$art].summe += [double]$watt
    $d.watt[$art].anzahl++
}

function Add-DiagnoseWhea {
    $d = $Script:Diagnose
    foreach ($w in @(Get-NeueWhea $Script:DiagnoseJob)) {
        $wo = ''
        if ([string]$w.ort -eq 'pcie') { $wo = ' (PCI Express)' } elseif ($w.ort) { $wo = ' (' + (Get-DiagnoseName ([string]$w.ort)) + ')' }
        if (@($d.whea).Count -lt 100) { $d.whea = @($d.whea) + ,@{ ort = [string]$w.ort; kern = $w.kern; id = $w.id; zeit = $w.zeit; text = $w.text } }
        Write-Ereignis 'warnung' ('Diagnose' + $wo + ': ' + $w.text) $w.kern
    }
}

function Update-DiagnoseStand {
    $stand = Read-Json $Script:DiagnoseJob.statusPfad
    if ($null -eq $stand -or $null -eq $stand.ereignisse) { return }
    $d = $Script:Diagnose
    # Beispiele der ersten Fehler gehören ins Protokoll, jedes einmal.
    $beispiele = @($stand.beispiele | Where-Object { $null -ne $_ })
    for ($i = [int]$d.beispiele; $i -lt $beispiele.Count; $i++) {
        $b = $beispiele[$i]
        $last = 'ohne Last'
        if ($b.last -eq $true) { $last = 'mit Last' }
        $wo = ''
        if ($null -ne $b.kanal -and [int]$b.kanal -ge 0) { $wo = ', ' + (Format-Kanal $d.kanal ([int]$b.kanal)) }
        Write-Log 'info' ('Diagnose Fehler ' + ($i + 1) + ' nach ' + (Format-Hms ([double]$b.sekunden)) + ': ' + (Get-DiagnoseAbschnitt ([int]$b.abschnitt)) + ', ' + $last + ', Art ' + [int]$b.klasse + ' (' + (Get-DiagnoseName ([string]$Script:DiagnoseArten[[int]$b.klasse])) + '), LP ' + [int]$b.cpu + ', ' + [int]$b.bits + ' Bits, beim erneuten Lesen ' + [int]$b.wieder + ' von 8 richtig, Leitungen ' + [string]$b.leitungen + ', Takte ' + [string]$b.takte + ', Soll ' + [string]$b.soll + ', Ist ' + [string]$b.ist + ', Stelle 0x' + ([long]$b.stelle).ToString('X') + $wo)
    }
    $d.beispiele = $beispiele.Count
    $d.faelle = @(Get-DiagnoseFaelle $stand)
    $d.stand = Get-DiagnoseStandKurz $stand
    if ($d.kanal) { $d.kanal.hinweis = Get-KanalHinweis $d.kanal ($stand.grosseSeiten -eq $false) }
    if (@('vorbereitung', 'laeuft') -contains [string]$stand.zustand) { $d.status = [string]$stand.zustand }
    # Den Befund nur neu rechnen, wenn etwas dazukam.
    $summe = @(Get-LastFehlerListe $d.last).Count
    foreach ($zahl in @($stand.zeilen)) { $summe += [long]$zahl }
    $signatur = [string]$summe + '|' + @($d.whea).Count
    if ($summe + @($d.whea).Count -gt 0 -and $signatur -ne $Script:DiagnoseJob.signatur) {
        $Script:DiagnoseJob.signatur = $signatur
        $d.befund = Get-MessungBefund $d
    }
}

function Step-Diagnose {
    $job = $Script:DiagnoseJob
    if ($null -eq $job) { return }
    $jetzt = [DateTime]::Now
    if (($jetzt - $job.gelesenUm).TotalMilliseconds -lt 500) { return }
    $job.gelesenUm = $jetzt
    Update-DiagnoseStand
    Step-DiagnoseLast
    Add-DiagnoseWatt
    # Die Temperaturgrenze gilt auch hier.
    $grad = $null
    if ($Cpu.intel) { if ($Script:IntelMess) { $grad = $Script:IntelMess.paket } } elseif ($Script:Smu) { $grad = $Script:Smu.tctl }
    $grenze = [int]$Script:Einst.grenzen.temperatur
    if ($grenze -gt 0 -and $null -ne $grad -and [double]$grad -ge $grenze -and -not $job.stoppUm) {
        $Script:Diagnose.meldung = 'Angehalten bei ' + [int][Math]::Round([double]$grad) + ' °C, deiner Temperaturgrenze.'
        Stop-Diagnose
    }
    if ($null -eq $job.merkerUm -or ($jetzt - $job.merkerUm).TotalSeconds -ge 10) { Write-DiagnoseMerker }
    if (($jetzt - $job.wheaUm).TotalSeconds -ge 5) {
        $job.wheaUm = $jetzt
        Add-DiagnoseWhea
    }
    $beendet = $true
    try { $beendet = $job.prozess.HasExited } catch { }
    if (-not $beendet) {
        $ueberfaellig = ($jetzt - $job.start).TotalMinutes -gt ([int]$Script:Diagnose.minuten + 20)
        if ($ueberfaellig) { Write-Ereignis 'warnung' 'Diagnose: deutlich länger als geplant, sie wird beendet.' }
        if ($ueberfaellig -or ($job.stoppUm -and ($jetzt - $job.stoppUm).TotalSeconds -gt 10)) {
            $job.stoppUm = $jetzt
            Stop-JobProzess $job
            Complete-Diagnose
        }
        return
    }
    Complete-Diagnose
}

# Dauer, Datenmenge und Ereignisse je Abschnitt ins Protokoll, damit sich ein Ergebnis später nachvollziehen lässt. Der Durchsatz
# zeigt, wie viel die Prüfung des RAM neben der Last noch schafft.
function Write-DiagnoseLog($stand) {
    if ($null -eq $stand) { return }
    $teile = @()
    for ($last = 0; $last -lt 2; $last++) {
        $gb = 0.0; $zeit = 0.0
        for ($s = 2; $s -lt 7; $s++) { $gb += [double]$stand.gb[$last][$s]; $zeit += [double]$stand.zeit[$last][$s] }
        if ($zeit -gt 0) { $teile += @('ohne Last ', 'mit Last ')[$last] + ($gb / $zeit).ToString('0', $Script:Deutsch) + ' GB/s' }
    }
    if ($teile.Count -gt 0) { Write-Log 'info' ('Diagnose Durchsatz beim RAM: ' + ($teile -join ', ')) }
    for ($last = 0; $last -lt 2; $last++) {
        for ($s = 0; $s -lt 7; $s++) {
            if ([double]$stand.zeit[$last][$s] -le 0) { continue }
            $arten = @()
            for ($art = 0; $art -lt 10; $art++) { $n = [int]$stand.ereignisse[$last][$s][$art]; if ($n -gt 0) { $arten += ('Art ' + $art + ': ' + $n) } }
            $text = 'keine Fehler'
            if ($arten.Count -gt 0) { $text = $arten -join ', ' }
            $zusatz = ' ohne Last: '
            if ($last -eq 1) { $zusatz = ' mit Last: ' }
            Write-Log 'info' ('Diagnose ' + (Get-DiagnoseAbschnitt ($s + 1)) + $zusatz + ([double]$stand.zeit[$last][$s]).ToString('0', $Script:Deutsch) + ' s, ' + ([double]$stand.gb[$last][$s]).ToString('0', $Script:Deutsch) + ' GB, ' + $text)
        }
    }
}

function Complete-Diagnose {
    $job = $Script:DiagnoseJob
    $d = $Script:Diagnose
    if ($null -eq $job) { return }
    Stop-DiagnoseLast
    try { Add-DiagnoseWhea } catch { }
    try { Update-DiagnoseStand } catch { }
    $code = $null
    try { $code = $job.prozess.ExitCode } catch { }
    try { $job.prozess.Dispose() } catch { }
    $Script:DiagnoseJob = $null
    Remove-Item -LiteralPath ($job.statusPfad + '.stopp') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $Pfade.DiagnoseLauf -Force -ErrorAction SilentlyContinue
    $zustand = ''
    if ($d.stand) { $zustand = [string]$d.stand.zustand }
    if ($zustand -eq 'fertig') { $d.status = 'fertig' }
    elseif ($job.genug) { $d.status = 'fertig' }
    elseif ($zustand -eq 'abgebrochen' -or $job.stoppUm) { $d.status = 'abgebrochen' }
    else {
        $d.status = 'stoerung'
        $letzter = Read-Json $job.statusPfad
        if ($letzter -and [string]$letzter.zustand -eq 'stoerung' -and $letzter.meldung) { $d.meldung = [string]$letzter.meldung }
        else { $d.meldung = 'Die Diagnose wurde unerwartet beendet (Exitcode ' + $code + '). Stürzt das Prüfprogramm ab, rechnet oft ein Kern falsch.' }
    }
    Save-DiagnoseErgebnis
}

# Rechnet Befund und Vergleich fertig, speichert beides und meldet das Ergebnis. Auch nach einem Absturz.
function Save-DiagnoseErgebnis {
    $d = $Script:Diagnose
    $sekunden = 0.0
    if ($d.stand) { $sekunden = [double]$d.stand.sekunden }
    $d.befund = Get-MessungBefund $d
    if ($d.status -eq 'absturz') { $nr = 0; if ($d.stand) { $nr = [int]$d.stand.abschnitt }; Add-DiagnoseAbsturz $d.befund $nr; if (Test-OhneRat $d $d.befund) { Hide-DiagnoseRat $d.befund } }
    $ergebnis = [string]$d.status
    if ($ergebnis -eq 'fertig') { $ergebnis = 'ohne'; if (@($d.befund.stellen).Count -gt 0) { $ergebnis = 'befund' } }
    $eintrag = @{
        id = $d.id; zeit = $d.zeit; stufe = $d.stufe; minuten = $d.minuten; runden = $d.runden; ergebnis = $ergebnis; sekunden = $sekunden; stand = $d.stand; whea = @($d.whea)
        spuren = $d.spuren; befund = $d.befund; einstellung = $d.einstellung; spannungen = $d.spannungen; auto = @($d.auto); autoVolt = $d.autoVolt; vergleichMit = $d.vergleichMit; aenderung = $d.aenderung; vergleich = $null; meldung = $d.meldung; last = $d.last; training = [int]$d.training; kanal = $d.kanal; faelle = @($d.faelle)
    }
    if ($Script:BuchTest -and [string]$Script:BuchTest.id -eq [string]$d.id) {
        if ($d.status -eq 'stoerung') { Clear-BuchTest } else { Complete-BuchTest (Get-ReserveZahl $eintrag) (Get-DiagnoseAusfaelle $eintrag) $sekunden }
    }
    # Ein kurzer Abbruch sagt nichts über die Änderung aus.
    if ($d.vergleichMit -and ($ergebnis -eq 'absturz' -or $ergebnis -eq 'ohne' -or $ergebnis -eq 'befund' -or ($ergebnis -eq 'abgebrochen' -and $sekunden -ge 300))) {
        $vorher = Get-DiagnoseEintrag ([string]$d.vergleichMit)
        if ($vorher) {
            $d.vergleich = Get-DiagnoseVergleich $vorher $eintrag $d.aenderung
            # Mit neuem Training läuft derselbe RAM manchmal besser oder schlechter, ganz ohne geänderte Spannung.
            if ([int]$vorher.training -gt 0 -and [int]$d.training -gt 0) {
                $d.vergleich.training = 'Das RAM-Training war bei beiden Messungen gleich, soweit auslesbar.'
                if ([int]$vorher.training -ne [int]$d.training) { $d.vergleich.training = 'Dazwischen hat das Board den RAM neu trainiert. Auch das kann die Zahl der Fehler verändern.' }
            }
            # Das Recht dafür gibt es erst, wenn der Nutzer es einträgt: Dann laufen zwei Messungen womöglich verschieden.
            if ($vorher.stand -and $d.stand -and $null -ne $vorher.stand.grosseSeiten -and $null -ne $d.stand.grosseSeiten -and [bool]$vorher.stand.grosseSeiten -ne [bool]$d.stand.grosseSeiten) {
                $d.vergleich.text = ([string]$d.vergleich.text + ' Achtung: Nur eine der beiden Messungen lief mit großen Speicherseiten. Damit greift das Prüfprogramm schneller auf den RAM zu, die Fehlerzahlen lassen sich deshalb nicht genau vergleichen.').Trim()
            }
            $eintrag.vergleich = $d.vergleich
        }
    }
    Write-DiagnoseLog $d.stand
    if ($d.watt) { Write-Log 'info' ('Diagnose Leistung beim RAM, im Mittel: ' + (@(foreach ($art in @('ohne Last', 'mit Last', 'N63 auf allen Kernen')) { $w = $d.watt[$art]; if ($w) { $art + ' ' + ([double]$w.summe / [int]$w.anzahl).ToString('0', $Script:Deutsch) + ' W' } }) -join ', ')) }
    if ($d.last) { Write-Log 'info' ('Diagnose Last: y-cruncher ' + $d.last.test + ' auf LP ' + (@($d.last.lps) -join ', ') + ' mit ' + $d.last.speicherMb + ' MB, ' + ([double]$d.last.sekunden).ToString('0', $Script:Deutsch) + ' s, ' + @(Get-LastFehlerListe $d.last).Count + ' Fehler') }
    if ($d.status -ne 'stoerung') { Save-DiagnoseEintrag $eintrag } else { $Script:DiagnoseVersion++ }
    if ($d.reserve) { Add-ReserveErgebnis $eintrag }
    $dauer = Format-Hms $sekunden
    switch ($ergebnis) {
        'ohne'        { Write-Ereignis 'ok' ('Diagnose ohne Fehler beendet nach ' + $dauer + '.') }
        'befund'      { Write-Ereignis 'warnung' ('Diagnose beendet nach ' + $dauer + ': ' + $d.befund.satz + '. ' + (@($d.befund.stellen | ForEach-Object { [string]$_.name + ' ' + ([int]$_.ereignisse + [int]$_.whea) }) -join ', ') + '.') }
        'abgebrochen' { Write-Ereignis 'warnung' ('Diagnose abgebrochen nach ' + $dauer + '.') }
        'absturz'     { Write-Ereignis 'fehler' ('Diagnose: ' + $d.befund.satz + ' nach ' + $dauer + '. ' + $d.meldung) }
        default       { Write-Ereignis 'fehler' ('Diagnose: ' + $d.meldung) }
    }
    if ($d.vergleich) { Write-Ereignis 'info' ('Gegenprobe ' + (Format-DiagnoseAenderung $d.aenderung) + ': ' + $d.vergleich.satz + '. ' + $d.vergleich.text) }
}

function Stop-Diagnose {
    $job = $Script:DiagnoseJob
    if ($null -eq $job -or $job.stoppUm) { return }
    $job.stoppUm = [DateTime]::Now
    try {
        [System.IO.File]::WriteAllText(($job.statusPfad + '.stopp'), '')
    } catch {
        Stop-JobProzess $job
        Complete-Diagnose
    }
}

# Merkdatei für die Absturzerkennung, wie beim RAM-Test
function Write-DiagnoseMerker {
    $d = $Script:Diagnose
    if ($null -eq $d -or $null -eq $Script:DiagnoseJob) { return }
    $Script:DiagnoseJob.merkerUm = [DateTime]::Now
    $merker = @{ beginn = (Format-Zeit $Script:DiagnoseJob.start); herz = (Get-Zeitstempel) }
    foreach ($name in @('id', 'zeit', 'stufe', 'runden', 'minuten', 'einstellung', 'spannungen', 'auto', 'autoVolt', 'vergleichMit', 'aenderung', 'stand', 'whea', 'spuren', 'last', 'training', 'reserve', 'kanal', 'faelle')) { $merker[$name] = $d[$name] }
    try { Write-Json $Pfade.DiagnoseLauf $merker } catch { }
}

# Beim Start: Liegt die Merkdatei noch, endete die Diagnose nicht regulär. Startete Windows danach neu und ist ein Absturz
# protokolliert, zählt der Abschnitt, in dem er passierte.
function Restore-DiagnoseNachStart {
    $m = Read-Json $Pfade.DiagnoseLauf
    if ($null -eq $m) { return }
    Remove-Item -LiteralPath $Pfade.DiagnoseLauf -Force -ErrorAction SilentlyContinue
    if (-not $m.id) { return }
    foreach ($name in @('zeit', 'herz', 'beginn')) { if ($m[$name] -is [DateTime]) { $m[$name] = Format-Zeit $m[$name] } }
    $herz = ConvertFrom-Zeitstempel $m.herz
    $beginn = ConvertFrom-Zeitstempel $m.beginn
    if ($null -eq $beginn) { $beginn = $herz }
    # Das Prüfprogramm schreibt seinen Stand öfter als die Merkdatei: Ist er weiter, gilt er.
    try {
        $letzter = Read-Json (Join-Path (Join-Path $Pfade.Arbeit 'diagnose') 'status.json')
        if ($letzter -and $letzter.ereignisse -and ($null -eq $m.stand -or [double]$letzter.sekunden -ge [double]$m.stand.sekunden)) { $m.stand = Get-DiagnoseStandKurz $letzter; $m.faelle = @(Get-DiagnoseFaelle $letzter) }
    } catch { }
    $bootzeit = $null
    try { $bootzeit = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime } catch { }
    $status = 'abgebrochen'
    $meldung = $Cpu.marke + ' wurde während der Diagnose beendet.'
    if ($bootzeit -and $herz -and $bootzeit -gt $herz) {
        $info = @{ unerwartet = $false; text = '' }
        if ($beginn) { $info = Get-AbsturzInfo $beginn }
        if ($info.unerwartet) {
            $status = 'absturz'; $meldung = ([string]$info.text).TrimEnd('.', ' ') + '.'
            # Was Windows beim Absturz notiert hat, kennt die Merkdatei noch nicht.
            foreach ($w in @(Get-NeueWhea @{ start = $herz })) { $m.whea = @($m.whea) + ,@{ ort = [string]$w.ort; kern = $w.kern; id = $w.id; zeit = $w.zeit; text = $w.text } }
        }
        else { $meldung = 'Windows wurde während der Diagnose neu gestartet, ein Absturz ist nicht protokolliert.' }
    }
    $Script:Diagnose = @{
        id = [string]$m.id; zeit = [string]$m.zeit; status = $status; stufe = [string]$m.stufe; runden = [int]$m.runden; minuten = [int]$m.minuten
        einstellung = $m.einstellung; spannungen = $m.spannungen; auto = @(@($m.auto) | Where-Object { $_ }); autoVolt = $m.autoVolt; vergleichMit = [string]$m.vergleichMit; aenderung = $m.aenderung; last = $m.last; training = [int]$m.training; reserve = [bool]$m.reserve
        stand = $m.stand; whea = @($m.whea | Where-Object { $null -ne $_ }); spuren = $m.spuren; befund = $null; vergleich = $null; meldung = $meldung; beispiele = 0; kanal = $m.kanal; faelle = @($m.faelle | Where-Object { $null -ne $_ })
    }
    Save-DiagnoseErgebnis
}

function Get-DiagnoseInfo {
    $d = $Script:Diagnose
    if ($null -eq $d) { return $null }
    return @{
        id = $d.id; zeit = $d.zeit; status = $d.status; stufe = $d.stufe; runden = $d.runden; minuten = $d.minuten; einstellung = $d.einstellung; spannungen = $d.spannungen; auto = @($d.auto); autoVolt = $d.autoVolt
        vergleichMit = $d.vergleichMit; aenderung = $d.aenderung; stand = $d.stand; whea = @($d.whea); spuren = $d.spuren; befund = $d.befund; vergleich = $d.vergleich; meldung = $d.meldung; last = $d.last; kanal = $d.kanal
        stoppt = ($null -ne $Script:DiagnoseJob -and $null -ne $Script:DiagnoseJob.stoppUm)
    }
}

# ============================================================== Diagnose des CPU-Takts (Beta)

# Dasselbe für die Rechenkerne: Welcher Kern macht Fehler, bei welcher Last, und fehlt ihm Spannung, stört die Wärme oder ist
# er gar nicht schuld? Drei Quellen fließen zusammen:
#   Fehlschläge   Jeder fehlgeschlagene Test eines Laufs bleibt dauerhaft gespeichert, mit Kern, Wert, Takt, Test, Temperatur und
#                 allem, was Windows dazu notiert hat. Ältere Läufe werden aus ihren Protokollen übernommen.
#   Fehlerspuren  Was Prozessor, BIOS und Windows selbst aufheben: Fehlerregister (WHEA), Intels CrashLog, Bluescreen,
#                 Neustartgrund. Gelesen wird das in der C#-Klasse Fehlerdaten.
#   Kernmessung   ZenStep-Kernmessung.exe (quelle\kernmessung) zählt Fehler je Kern und je Teil des Kerns, erst allein beim
#                 höchsten Takt, dann unter Volllast. Damit zeigt die Gegenprobe, ob eine Änderung wirklich hilft.
# Geändert wird auch hier nichts.

function Get-KernAbschnitt([int]$nummer) {
    switch ($nummer) {
        1 { return 'Befehle holen' }
        2 { return 'Ganzzahlen' }
        3 { return 'Gleitkomma' }
        4 { return 'Vektoren und AES' }
        5 { return 'L1-Cache' }
        6 { return 'L2-Cache' }
        7 { if ($Cpu.intel) { return 'L3-Cache und Ring' } else { return 'L3-Cache' } }
        8 { return 'Lastwechsel' }
    }
    return 'Vorbereitung'
}

function Get-KernGrenztemperatur {
    if ($Cpu.intel) {
        $tj = 0
        try { if ([IntelSteuerung]::Bereit) { $tj = [int][IntelSteuerung]::TjMax } } catch { }
        if ($tj -gt 60) { return $tj }
        if ((Get-DiagnosePlattform) -eq 'arrowlake') { return 105 }
        return 100
    }
    if ((Get-DiagnosePlattform) -eq 'am5') { return 95 }
    return 90
}

# Größe des L3-Caches in MB, den ein Kern benutzen kann: Davon hängt ab, ob ein Test den RAM braucht. Bei zwei Chiplets hat
# jedes seinen eigenen, das kleinere 32 MB.
function Get-L3Mb {
    if ($null -eq $Script:L3Mb) {
        $Script:L3Mb = 32
        try { $kb = [int](@(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)[0].L3CacheSize); if ($kb -ge 1024) { $Script:L3Mb = [int]($kb / 1024) } } catch { }
        if ($Cpu.amd -and [int]$Cpu.ccds -gt 1) { $Script:L3Mb = [Math]::Min(32, $Script:L3Mb) }
    }
    return $Script:L3Mb
}

# ---------------------------------------------------------------- Fehlerregister des Prozessors

# Ein Fehlerregister (MCi_STATUS als 16 Hexziffern) in Worten. $bank -1 = unbekannt. ort: kern, ring, fabric, controller, pcie oder
# leer; teil: was genau; haengt: Der Kern kam nicht mehr weiter. Intel: Fehlercodes nach SDM Band 3, Kapitel 18, die Bänke 0
# bis 3 gehören zum Kern. AMD: MCA_IPID nennt die Einheit, ohne sie zählt die Nummer der Bank.
function Get-McaText([int]$bank, [string]$status, [string]$ipid = '') {
    $m = @{ ort = ''; teil = ''; haengt = $false; korrigiert = $false }
    if ($status -notmatch '^[0-9A-Fa-f]{16}$') { return $m }
    $m.korrigiert = (([Convert]::ToInt32($status.Substring(0, 1), 16) -band 2) -eq 0)
    $code = [Convert]::ToInt32($status.Substring(12), 16)
    if ($Cpu.amd) {
        $einheit = ''
        if ($ipid.Length -eq 16) {
            $hw = $ipid.Substring(5, 3).ToUpper(); $typ = $ipid.Substring(0, 4)
            if ($hw -eq '02E') { $m.ort = 'fabric'; $m.teil = 'Infinity Fabric'; return $m }
            if ($hw -eq '096') { $m.ort = 'controller'; $m.teil = 'Speichercontroller'; return $m }
            if ($hw -eq '0B0') { $einheit = [string]@{ '0000' = 'ls'; '0010' = 'ls'; '0001' = 'if'; '0002' = 'l2'; '0003' = 'de'; '0005' = 'ex'; '0006' = 'fp'; '0007' = 'l3' }[$typ] }
            elseif ($hw -ne '000') { return $m }
        }
        if (-not $einheit) {
            if ($bank -ge 0 -and $bank -le 6) { $einheit = [string]@('ls', 'if', 'l2', 'de', '', 'ex', 'fp')[$bank] }
            elseif ($bank -ge 7 -and $bank -le 14) { $einheit = 'l3' }
            elseif (($code -band 0xF800) -eq 0x0800) { $m.ort = 'fabric'; $m.teil = 'Infinity Fabric'; return $m }
            else { return $m }
        }
        $m.ort = 'kern'
        switch ($einheit) {
            'ls' { $m.teil = 'Laden und Speichern mit dem L1-Datencache' }
            'if' { $m.teil = 'Befehle holen' }
            'l2' { $m.teil = 'L2-Cache' }
            'de' { $m.teil = 'Befehle übersetzen' }
            'ex' {
                $m.teil = 'Rechenwerk für ganze Zahlen'
                # Erweiterter Code 0: Zeitüberwachung, der Kern hat zu lange keinen Befehl beendet.
                if (([Convert]::ToInt32($status.Substring(10, 2), 16) -band 63) -eq 0) { $m.haengt = $true; $m.teil = 'Zeitüberwachung der Befehlsausführung' }
            }
            'fp' { $m.teil = 'Rechenwerk für Gleitkomma' }
            'l3' { $m.ort = 'ring'; $m.teil = 'L3-Cache' }
        }
        return $m
    }
    $code = $code -band 0xEFFF   # Bit 12 sagt nur, dass gleiche Meldungen gefiltert wurden
    $imKern = ($bank -ge 0 -and $bank -le 3)
    if ($code -eq 0x0400) { $m.ort = 'kern'; $m.haengt = $true; $m.teil = 'Zeitüberwachung, der Kern kam nicht mehr weiter' }
    elseif (($code -band 0xFF80) -eq 0x0080 -or ($code -band 0xFF80) -eq 0x0280) { $m.ort = 'controller'; $m.teil = 'Speichercontroller' }
    elseif (($code -band 0xFFF0) -eq 0x0010) { $m.ort = 'kern'; $m.teil = 'Adressübersetzung (TLB)' }
    elseif (($code -band 0xFF00) -eq 0x0100 -or ($code -band 0xFFFC) -eq 0x000C) {
        # Neuere Kerne zählen ab 0, ältere ab 1: Ebene 1 kann also L1 oder L2 sein. Höhere Ebenen und die Bänke ab 4 gehören zum
        # L3-Cache am Ring.
        $ebene = $code -band 3
        if ($imKern -or ($bank -lt 0 -and $ebene -lt 2)) { $m.ort = 'kern'; $m.teil = @('L1-Cache', 'L1- oder L2-Cache', 'L2-Cache', 'Cache')[$ebene] }
        else { $m.ort = 'ring'; $m.teil = 'L3-Cache' }
    }
    elseif (($code -band 0xF800) -eq 0x0800) {
        # Bits 2 und 3: 0 Speicher, 2 Ein- und Ausgabe, 3 anderes
        if ((($code -shr 2) -band 3) -eq 2) { $m.ort = 'pcie'; $m.teil = 'Ein- und Ausgabe, meist PCI Express' }
        else { $m.ort = 'fabric'; $m.teil = 'Verbindung der Kerne zu Ring und Speicher' }
    }
    elseif ($code -eq 0x0005) { $m.ort = 'kern'; $m.teil = 'Prüfsumme im Inneren des Kerns' }
    elseif (($code -band 0xFC00) -eq 0x0400 -and $imKern) { $m.ort = 'kern'; $m.teil = 'Interner Fehler des Kerns' }
    return $m
}

# Rohdaten eines WHEA-Ereignisses: das Feld, das mit „CPER“ beginnt. $null, wenn es keins gibt.
function Get-WheaRoh($ereignis) {
    foreach ($p in @($ereignis.Properties)) {
        if ($null -eq $p) { continue }
        $wert = $p.Value
        if ($wert -is [byte[]] -and $wert.Length -ge 128 -and $wert[0] -eq 67 -and $wert[1] -eq 80 -and $wert[2] -eq 69 -and $wert[3] -eq 82) { return ,$wert }
    }
    return $null
}

# Fehlerregister eines WHEA-Ereignisses: aus den Rohdaten, dort steht bei AMD auch die Einheit, sonst aus den festen Feldern.
function Get-WheaRegister($ereignis) {
    $liste = @()
    $roh = $null
    try { $roh = Get-WheaRoh $ereignis } catch { }
    if ($null -ne $roh) {
        try { $w = [Fehlerdaten]::Whea($roh); foreach ($r in @($w.mca)) { if ($null -ne $r) { $liste += ,@{ bank = [int]$r.bank; status = [string]$r.status; ipid = [string]$r.ipid; apic = [int]$r.apic } } } } catch { }
    }
    if ($liste.Count -eq 0 -and ([int]$ereignis.Id -eq 18 -or [int]$ereignis.Id -eq 19)) {
        try { if ($ereignis.Properties.Count -ge 7) { $liste += ,@{ bank = [int]$ereignis.Properties[2].Value; status = ([uint64]$ereignis.Properties[3].Value).ToString('X16'); ipid = ''; apic = [int]$ereignis.Properties[1].Value } } } catch { }
    }
    return $liste
}

# ---------------------------------------------------------------- Neustartgrund

# Bits von S5_RESET_STATUS (FCH::PM, 0xFED803C0) nach der Beschreibung von AMD im Linux-Kern. Bits für normale Neustarts fehlen hier.
function Get-NeustartBits([long]$wert) {
    $liste = @()
    foreach ($e in @(@(0, 'waerme'), @(9, 'waerme'), @(1, 'knopf'), @(16, 'taste'), @(23, 'selbst'), @(25, 'wachhund'), @(27, 'fehler'), @(30, 'fehler'), @(31, 'fehler'))) {
        if ((($wert -shr [int]$e[0]) -band 1) -eq 1 -and $liste -notcontains [string]$e[1]) { $liste += [string]$e[1] }
    }
    return $liste
}

# Einmal je Windows-Start: Warum startete der PC zuletzt neu? Zuerst die Tabelle PHAT aus dem BIOS (ACPI 6.5), bei AMD sonst das
# Register im Chipsatz. Manche Bits löscht nur Software, sie können also von früher stammen: Deshalb wird der Wert je Start
# gemerkt, und nur neue Bits zählen als sicher.
function Update-Neustartgrund {
    $jetzt = Get-BootZeit
    $boot = ConvertFrom-Zeitstempel $jetzt
    $stand = Read-Json $Pfade.Neustart
    $davor = $null
    if ($stand) { $davor = ConvertFrom-Zeitstempel $stand.boot }
    # Windows verschiebt die Startzeit beim Stellen der Uhr ein wenig: Bis zwei Minuten Abstand gilt es als derselbe Start.
    if ($boot -and $davor -and [Math]::Abs(($boot - $davor).TotalMinutes) -le 2) { $Script:Neustart = $stand; return }
    $neu = @{ boot = $jetzt; wert = [long]-1; vorher = $null; quelle = ''; grund = -1; gruende = @(); alt = @() }
    try {
        $phat = [Fehlerdaten]::Neustart()
        if ($phat) { $neu.quelle = 'phat'; $neu.grund = [int]$phat.grund; $neu.wert = [long]$phat.amd }
    } catch { }
    if ($Cpu.amd -and [long]$neu.wert -lt 0) {
        try { $wert = [long][CoZugriff]::Neustartregister(); if ($wert -ge 0) { $neu.wert = $wert; if (-not $neu.quelle) { $neu.quelle = 'register' } } } catch { }
    }
    if ([long]$neu.wert -ge 0) {
        if ($stand -and [long]$stand.wert -ge 0) { $neu.vorher = [long]$stand.wert }
        $alle = @(Get-NeustartBits ([long]$neu.wert))
        if ($null -ne $neu.vorher) {
            $frisch = @(Get-NeustartBits ([long]$neu.wert -band (-bnot [long]$neu.vorher)))
            $neu.gruende = $frisch
            $neu.alt = @($alle | Where-Object { $frisch -notcontains $_ })
        } else { $neu.alt = $alle }
    }
    # Allgemeiner Grund nach ACPI: 0x21 Fehler, 0x22 Zeitüberschreitung, 0x23 Wärme, 0x24 Stromausfall, 0x25 Einschaltknopf
    $acpi = @{ 33 = 'fehler'; 34 = 'wachhund'; 35 = 'waerme'; 36 = 'strom'; 37 = 'knopf' }
    if ($acpi.ContainsKey([int]$neu.grund) -and @($neu.gruende) -notcontains [string]$acpi[[int]$neu.grund]) { $neu.gruende = @($neu.gruende) + [string]$acpi[[int]$neu.grund] }
    $Script:Neustart = $neu
    if ($neu.quelle) {
        $roh = ''
        if ([long]$neu.wert -ge 0) { $roh = ', Register 0x' + ([long]$neu.wert).ToString('X8') }
        Write-Log 'info' ('Neustartgrund (' + $neu.quelle + '): Grund ' + $neu.grund + $roh + ', neu: ' + (@($neu.gruende) -join ' ') + ', schon früher gesetzt: ' + (@($neu.alt) -join ' '))
    }
    if ($jetzt) { try { Write-Json $Pfade.Neustart $neu } catch { } }
}

# ---------------------------------------------------------------- Bericht über einen Absturz

function Get-BluescreenName([long]$code) {
    $namen = @{ 10 = 'IRQL_NOT_LESS_OR_EQUAL'; 25 = 'BAD_POOL_HEADER'; 26 = 'MEMORY_MANAGEMENT'; 30 = 'KMODE_EXCEPTION_NOT_HANDLED'; 59 = 'SYSTEM_SERVICE_EXCEPTION'; 80 = 'PAGE_FAULT_IN_NONPAGED_AREA'
        126 = 'SYSTEM_THREAD_EXCEPTION_NOT_HANDLED'; 127 = 'UNEXPECTED_KERNEL_MODE_TRAP'; 156 = 'MACHINE_CHECK_EXCEPTION'; 194 = 'BAD_POOL_CALLER'; 209 = 'DRIVER_IRQL_NOT_LESS_OR_EQUAL'; 239 = 'CRITICAL_PROCESS_DIED'
        257 = 'CLOCK_WATCHDOG_TIMEOUT'; 265 = 'CRITICAL_STRUCTURE_CORRUPTION'; 278 = 'VIDEO_TDR_FAILURE'; 292 = 'WHEA_UNCORRECTABLE_ERROR'; 299 = 'FAULTY_HARDWARE_CORRUPTED_PAGE'; 307 = 'DPC_WATCHDOG_VIOLATION'; 313 = 'KERNEL_SECURITY_CHECK_FAILURE' }
    # Manche Codes sind größer als eine Int32, etwa 0xC000021A.
    if ($code -lt 65536 -and $namen.ContainsKey([int]$code)) { return [string]$namen[[int]$code] }
    return ('0x' + $code.ToString('X8'))
}

# Einheit zu einer APIC-Nummer, -1 = unbekannt
function Get-EinheitVonApic([int]$apic) {
    if ($apic -ge 0 -and $Script:ApicZuKern.ContainsKey([string]$apic)) { return [int]$Script:ApicZuKern[[string]$apic] }
    return -1
}

# Felder eines Ereignisses nach ihrem Namen. Die Reihenfolge in der XML-Fassung ist dieselbe wie in Properties.
function Get-EreignisFelder($ereignis) {
    $felder = @{}
    $namen = @([regex]::Matches([string]$ereignis.ToXml(), '<Data Name=[''"]([^''"]+)[''"]') | ForEach-Object { $_.Groups[1].Value })
    $werte = @($ereignis.Properties)
    for ($i = 0; $i -lt $namen.Count -and $i -lt $werte.Count; $i++) { $felder[[string]$namen[$i]] = $werte[$i].Value }
    return $felder
}

# WHEA-Datensätze seit einem Zeitpunkt: roh = Rohdaten aus dem Systemprotokoll und aus dem eigenen Kanal des Windows-Kerns. Dort
# verteilt Windows lange Datensätze auf mehrere Ereignisse, zusammengehörig sind sie an RecordId und SeqNum. register: aus den
# festen Feldern der Ereignisse, die keine Rohdaten mitbringen.
function Get-WheaDatensaetze([DateTime]$seit, $bis) {
    $liste = New-Object System.Collections.ArrayList
    $register = @()
    $teile = @{}
    foreach ($kanal in @(@{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger' }, @{ LogName = 'Microsoft-Windows-Kernel-WHEA/Errors' })) {
        $kanal.StartTime = $seit
        $ereignisse = @()
        try { $ereignisse = @(Get-WinEvent -FilterHashtable $kanal -ErrorAction Stop) } catch { continue }
        foreach ($e in $ereignisse) {
            if ($null -ne $bis -and $e.TimeCreated -gt $bis) { continue }
            $f = @{}
            try { $f = Get-EreignisFelder $e } catch { }
            $roh = $f['RawData']
            if ($roh -isnot [byte[]]) { try { $roh = Get-WheaRoh $e } catch { $roh = $null } }
            if ($roh -isnot [byte[]]) { if ([int]$e.Id -eq 18) { $register += @(Get-WheaRegister $e) }; continue }
            if ($null -ne $f['RecordId'] -and $null -ne $f['SeqNum']) {
                $id = [string]$f['RecordId']
                if (-not $teile.ContainsKey($id)) { $teile[$id] = @{} }
                $teile[$id][[int]$f['SeqNum']] = $roh
            } else { [void]$liste.Add($roh) }
        }
    }
    foreach ($id in @($teile.Keys)) {
        $stuecke = $teile[$id]
        $ganz = New-Object System.IO.MemoryStream
        for ($i = 0; $i -lt $stuecke.Count; $i++) { if (-not $stuecke.ContainsKey($i)) { $ganz = $null; break }; $ganz.Write($stuecke[$i], 0, $stuecke[$i].Length) }
        if ($null -ne $ganz) { [void]$liste.Add($ganz.ToArray()) }
    }
    return @{ roh = $liste; register = $register }
}

# Trägt zusammen, was nach einem Absturz über ihn bekannt ist. art: kernhaengt, maschinenfehler, waerme, strom, daten (Windows
# fand falsche Daten), eingefroren, ohnespur. einheiten: Kerne, die der Prozessor oder Windows selbst nennt.
function Get-AbsturzBericht([DateTime]$seit) {
    $b = @{ zeit = ''; art = 'ohnespur'; code = [long]0; name = ''; parameter = @(); einheiten = @(); haengt = $false; teile = @(); ort = @(); crashlog = $false; knopf = $false; gruende = @(); vielleicht = @(); text = @() }
    $bis = $null
    $ereignisse = @()
    try { $ereignisse = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 41, 1001; StartTime = $seit } -ErrorAction Stop | Sort-Object TimeCreated) } catch { }
    foreach ($e in $ereignisse) {
        # Nur der erste Absturz nach dem Start des Tests gehört zu ihm.
        if ($null -ne $bis -and $e.TimeCreated -gt $bis) { break }
        if ([int]$e.Id -eq 41) {
            if ($null -eq $bis) { $bis = $e.TimeCreated.AddMinutes(10); $b.zeit = Format-Zeit $e.TimeCreated }
            # Felder: BugcheckCode, vier Parameter, SleepInProgress, PowerButtonTimestamp
            $w = @($e.Properties | ForEach-Object { $_.Value })
            if ($w.Count -ge 5 -and [long]$w[0] -ne 0 -and $b.code -eq 0) { $b.code = [long]$w[0]; $b.parameter = @(for ($i = 1; $i -le 4; $i++) { ([uint64]$w[$i]).ToString('X16') }) }
            if ($w.Count -ge 7 -and [string]$w[6] -ne '0' -and [string]$w[6] -ne '') { $b.knopf = $true }
        } elseif ([string]$e.ProviderName -match 'WER-SystemErrorReporting|BugCheck') {
            if ($null -eq $bis) { $bis = $e.TimeCreated.AddMinutes(10); $b.zeit = Format-Zeit $e.TimeCreated }
            $text = [string]$e.Message
            try { $text = [string]$e.Properties[0].Value + ' ' + $text } catch { }
            if ($text -match '0x([0-9a-fA-F]+)\s*\(0x([0-9a-fA-F]+),\s*0x([0-9a-fA-F]+),\s*0x([0-9a-fA-F]+),\s*0x([0-9a-fA-F]+)\)') {
                $b.parameter = @($Matches[2].PadLeft(16, '0').ToUpper(), $Matches[3].PadLeft(16, '0').ToUpper(), $Matches[4].PadLeft(16, '0').ToUpper(), $Matches[5].PadLeft(16, '0').ToUpper())
                $b.code = [Convert]::ToInt64($Matches[1], 16)
            }
        }
    }
    if ($b.code -ne 0) { $b.name = Get-BluescreenName ([long]$b.code) }

    # Fehlerregister: aus den WHEA-Datensätzen, sonst aus den Parametern des Bluescreens
    $register = @()
    $logs = @()
    $funde = Get-WheaDatensaetze $seit $bis
    foreach ($r in @($funde.register)) { if ($null -ne $r) { $register += ,@{ bank = [int]$r.bank; status = [string]$r.status; ipid = ''; einheit = (Get-EinheitVonApic ([int]$r.apic)) } } }
    foreach ($roh in $funde.roh) {
        $w = $null
        try { $w = [Fehlerdaten]::Whea($roh) } catch { }
        if ($null -eq $w) { continue }
        foreach ($r in @($w.mca)) { if ($null -ne $r) { $register += ,@{ bank = [int]$r.bank; status = [string]$r.status; ipid = [string]$r.ipid; einheit = (Get-EinheitVonApic ([int]$r.apic)) } } }
        foreach ($l in @($w.crashlog)) { if ($null -ne $l) { try { $logs += ,([Fehlerdaten]::CrashLog($l)) } catch { } } }
    }
    if ($register.Count -eq 0 -and $b.parameter.Count -eq 4) {
        # 0x124 mit Parameter 1 = 0: MCi_STATUS steht in den Parametern 3 und 4. 0x9C nennt zusätzlich die Bank.
        if ($b.code -eq 0x124 -and [string]$b.parameter[0] -match '^0+$') { $register += ,@{ bank = -1; status = ([string]$b.parameter[2]).Substring(8) + ([string]$b.parameter[3]).Substring(8); ipid = ''; einheit = -1 } }
        if ($b.code -eq 0x9C) { $register += ,@{ bank = [Convert]::ToInt32(([string]$b.parameter[0]).Substring(8), 16); status = ([string]$b.parameter[2]).Substring(8) + ([string]$b.parameter[3]).Substring(8); ipid = ''; einheit = -1 } }
    }
    $gesehen = @{}
    $schwer = $false
    foreach ($r in $register) {
        $schluessel = [string]$r.bank + $r.status + $r.einheit
        if ($gesehen.ContainsKey($schluessel)) { continue }
        $gesehen[$schluessel] = $true
        $m = Get-McaText ([int]$r.bank) ([string]$r.status) ([string]$r.ipid)
        if ($m.korrigiert) { continue }
        $schwer = $true
        if ($m.haengt) { $b.haengt = $true }
        if ($m.ort -and @($b.ort) -notcontains $m.ort) { $b.ort = @($b.ort) + $m.ort }
        if ([int]$r.einheit -ge 0 -and @($b.einheiten) -notcontains [int]$r.einheit) { $b.einheiten = @($b.einheiten) + [int]$r.einheit }
        $wo = 'Der Prozessor'
        if ([int]$r.einheit -ge 0) { $wo = Get-EinheitName ([int]$r.einheit) }
        if ($m.teil) { $b.teile = @($b.teile) + $m.teil; $b.text = @($b.text) + ($wo + ' meldete einen nicht korrigierbaren Fehler: ' + $m.teil + '.') }
        else { $b.text = @($b.text) + ($wo + ' meldete einen nicht korrigierbaren Fehler (Bank ' + $r.bank + ', 0x' + $r.status + ').') }
    }

    # 0x101: Ein Kern beantwortete keine Unterbrechungen mehr, Parameter 4 nennt seinen logischen Prozessor.
    if ($b.code -eq 0x101 -and $b.parameter.Count -eq 4) {
        $b.haengt = $true
        $lp = -1
        try { $zahl = [Convert]::ToInt64([string]$b.parameter[3], 16); if ($zahl -ge 0 -and $zahl -lt [int]$Cpu.threads) { $lp = [int]$zahl } } catch { }
        $einheit = -1
        if ($lp -ge 0) { $einheit = Get-DiagnoseEinheit $lp }
        if ($einheit -ge 0) {
            if (@($b.einheiten) -notcontains $einheit) { $b.einheiten = @($b.einheiten) + $einheit }
            $b.text = @($b.text) + ('Windows wartete vergeblich auf ' + (Get-EinheitName $einheit) + ' (' + $b.name + '): Der Kern hing fest.')
        } else { $b.text = @($b.text) + ('Windows wartete vergeblich auf einen Kern (' + $b.name + '): Er hing fest.') }
    }

    # CrashLog des Prozessors
    foreach ($l in $logs) {
        $b.crashlog = $true
        foreach ($k in @($l.kerne)) {
            if ($null -eq $k) { continue }
            $einheit = Get-EinheitVonApic ([int]$k.apic)
            # Nur wenn auch die Kernart stimmt, gilt die Zuordnung.
            if ($einheit -ge 0 -and [string]$Cpu.einheiten[$einheit].art -ne [string]$k.art) { $einheit = -1 }
            $wer = 'ein ' + [string]$k.art + '-Kern'
            if ($einheit -ge 0) { $wer = Get-EinheitName $einheit }
            if ($k.haengt) {
                $b.haengt = $true
                if ($einheit -ge 0 -and @($b.einheiten) -notcontains $einheit) { $b.einheiten = @($b.einheiten) + $einheit }
                $satz = 'Laut CrashLog kam ' + $wer + ' nicht mehr weiter'
                if ([int]$k.offen -gt 0) { $satz += ' und wartete auf Daten von Cache, Ring oder RAM'; if (@($b.ort) -notcontains 'warten') { $b.ort = @($b.ort) + 'warten' } }
                elseif ([int]$k.offen -eq 0) { $satz += ', ohne dass eine Anfrage an Cache oder RAM offen war. Der Fehler liegt also im Kern' }
                $b.text = @($b.text) + ($satz + '.')
            }
        }
        foreach ($r in @($l.mca)) {
            if ($null -eq $r) { continue }
            $m = Get-McaText ([int]$r.bank) ([string]$r.status) ''
            if ($m.haengt) { $b.haengt = $true }
            if ($m.ort -and @($b.ort) -notcontains $m.ort) { $b.ort = @($b.ort) + $m.ort }
            if ($m.teil -and @($b.teile) -notcontains $m.teil) { $b.teile = @($b.teile) + $m.teil; $b.text = @($b.text) + ('CrashLog, interner Kern ' + $r.kern + ': ' + $m.teil + '.') }
        }
        foreach ($g in @($l.neustart)) { if ($g -and @($b.gruende) -notcontains [string]$g) { $b.gruende = @($b.gruende) + [string]$g } }
    }

    # Neustartgrund: gilt nur, wenn der Absturz der letzte Neustart war.
    $n = $Script:Neustart
    $sicher = $true
    if ($n -and $n.boot -and $b.zeit) {
        $boot = ConvertFrom-Zeitstempel $n.boot
        $zeit = ConvertFrom-Zeitstempel $b.zeit
        if ($boot -and $zeit -and [Math]::Abs(($zeit - $boot).TotalMinutes) -le 15) {
            foreach ($g in @($n.gruende)) { if ($g -and @($b.gruende) -notcontains [string]$g) { $b.gruende = @($b.gruende) + [string]$g } }
            # Ohne Vergleich mit dem vorigen Start kann ein Bit älter sein: Das wird dazugesagt und entscheidet nichts.
            if (@($n.gruende).Count -eq 0 -and $null -eq $n.vorher) { foreach ($g in @($n.alt)) { if ($g) { $sicher = $false; $b.vielleicht = @($b.vielleicht) + [string]$g } } }
        }
    }
    $saetze = @{ waerme = 'Der Prozessor schaltete wegen zu hoher Temperatur ab'; strom = 'Eine Versorgungsspannung vom Netzteil oder Board fiel aus'; knopf = 'Der Einschaltknopf wurde lange gedrückt'; taste = 'Die Reset-Taste wurde gedrückt oder die Reset-Leitung ausgelöst'
        selbst = 'Der Prozessor hat sich nach einem inneren Fehler selbst angehalten'; wachhund = 'Eine Zeitüberwachung löste den Neustart aus, der PC reagierte nicht mehr'; fehler = 'Ein nicht korrigierbarer Fehler hat den Datenverkehr im Prozessor angehalten'; chipsatz = 'Ein Fehler im Chipsatz löste den Neustart aus' }
    foreach ($g in @($b.gruende)) { if ($saetze.ContainsKey([string]$g)) { $b.text = @($b.text) + ('Neustartgrund: ' + $saetze[[string]$g] + '.') } }
    if (-not $sicher) { foreach ($g in @($b.vielleicht)) { if ($saetze.ContainsKey([string]$g)) { $b.text = @($b.text) + ('Möglicher Neustartgrund, kann auch von früher stammen: ' + $saetze[[string]$g] + '.') } } }

    $g = @($b.gruende)
    if ($b.haengt) { $b.art = 'kernhaengt' }
    elseif ($schwer -or $b.code -eq 0x124 -or $b.code -eq 0x9C -or @($b.ort).Count -gt 0) { $b.art = 'maschinenfehler' }
    elseif ($g -contains 'waerme') { $b.art = 'waerme' }
    elseif ($g -contains 'strom') { $b.art = 'strom' }
    elseif ($g -contains 'fehler' -or $g -contains 'selbst') { $b.art = 'maschinenfehler' }
    elseif ($b.code -ne 0) { $b.art = 'daten' }
    elseif ($b.knopf -or $g -contains 'knopf' -or $g -contains 'taste' -or $g -contains 'wachhund') { $b.art = 'eingefroren' }
    if ($b.art -eq 'daten') { $b.text = @($b.text) + ('Windows hielt an, weil es auf falsche Daten stieß (' + $b.name + ').') }
    elseif ($b.art -eq 'maschinenfehler' -and @($b.text).Count -eq 0) { $b.text = @('Der Prozessor meldete einen nicht korrigierbaren Fehler (' + $(if ($b.name) { $b.name } else { 'ohne Bluescreen' }) + '), ohne die Stelle zu nennen.') }
    elseif ($b.art -eq 'eingefroren' -and @($b.text).Count -eq 0) { $b.text = @('Der PC war eingefroren und wurde von Hand neu gestartet.') }
    elseif ($b.art -eq 'ohnespur') { $b.text = @($b.text) + 'Der PC startete neu, ohne dass Prozessor oder Windows etwas dazu speichern konnten.' }
    return $b
}

# Bericht zum letzten Absturz vor einem Zeitpunkt, höchstens einen Tag davor. $null, wenn Windows keinen mehr kennt.
function Get-BerichtVor([string]$zeit) {
    $bis = ConvertFrom-Zeitstempel $zeit
    if ($null -eq $bis) { return $null }
    $e = @()
    try { $e = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = $bis.AddDays(-1); EndTime = $bis.AddMinutes(1) } -MaxEvents 1 -ErrorAction Stop) } catch { }
    if ($e.Count -eq 0) { return $null }
    try { return (Get-AbsturzBericht ($e[0].TimeCreated.AddSeconds(-90))) } catch { return $null }
}


# ---------------------------------------------------------------- Fehlgeschlagene Tests merken

# $Script:Fehlschlaege: liste (höchstens 300, älteste zuerst) und die schon übernommenen Protokolle. Gespeichert bei jeder Änderung.
function Read-Fehlschlaege {
    $Script:Fehlschlaege = @{ liste = (New-Object System.Collections.ArrayList); dateien = @(); nummer = 0 }
    $daten = Read-Json $Pfade.Fehlschlaege
    if (-not $daten) { return }
    foreach ($f in @($daten.liste)) { if ($null -ne $f) { [void]$Script:Fehlschlaege.liste.Add($f) } }
    $Script:Fehlschlaege.dateien = @(@($daten.dateien) | Where-Object { $_ } | ForEach-Object { [string]$_ })
}

function Save-Fehlschlaege {
    $s = $Script:Fehlschlaege
    while ($s.liste.Count -gt 300) { $s.liste.RemoveAt(0) }
    try { Write-Json $Pfade.Fehlschlaege @{ liste = @($s.liste.ToArray()); dateien = @($s.dateien) } } catch { Write-LogFehler 'warnung' ('Fehlschläge ließen sich nicht speichern: ' + $_.Exception.Message) $_ }
    $Script:KernVersion++
    $Script:LaufBefund = $null
}

# Ordnet eine Liste nach der Zeit: Übernommene Einträge liegen sonst hinter allem, was schon da war.
function Set-Zeitfolge($liste) {
    $sortiert = @($liste.ToArray() | Sort-Object { [string]$_.zeit })
    $liste.Clear()
    foreach ($x in $sortiert) { [void]$liste.Add($x) }
}

# Woran ein Fehlschlag wiederzuerkennen ist: Lauf, Zeit auf die Sekunde und Kern
function Get-FehlschlagKennung($f) {
    $zeit = [string]$f.zeit
    return ([string]$f.lauf + '|' + $zeit.Substring(0, [Math]::Min(19, $zeit.Length)) + '|' + $f.kern)
}

function Add-Fehlschlag($f) {
    $Script:Fehlschlaege.nummer = [int]$Script:Fehlschlaege.nummer + 1
    $f.id = [DateTime]::Now.ToString('yyyyMMddHHmmss') + '-' + $Script:Fehlschlaege.nummer
    [void]$Script:Fehlschlaege.liste.Add($f)
}

# RAM-Takt, NGU und D2D beim Test: Ein RAM-Problem hängt am RAM-Takt, ein schwacher Kern kaum. Der RAM-Takt ändert sich nur
# mit einem Neustart. NGU und D2D: ausgelesen, sonst zuletzt unter „NGU und D2D“ eingetragen, wenn Windows seitdem durchlief.
function Get-TestUmfeld {
    if ($null -eq $Script:RamTaktJetzt) { $Script:RamTaktJetzt = 0; $mts = Get-RamTakt; if ($null -ne $mts) { $Script:RamTaktJetzt = [int]$mts } }
    $u = @{ ramTakt = [int]$Script:RamTaktJetzt; ngu = $null; d2d = $null }
    if (-not $Cpu.intel) { return $u }
    if ($Script:FabricBios) { $u.ngu = $Script:FabricBios.ngu; $u.d2d = $Script:FabricBios.d2d }
    if ((Test-FabricAktiv) -and $Script:Fabric.eingabe) { foreach ($takt in @('ngu', 'd2d')) { if ($null -eq $u[$takt]) { $u[$takt] = $Script:Fabric.eingabe[$takt] } } }
    if ($null -ne $u.ngu -and $null -ne $u.d2d) { return $u }
    $l = @(@((Read-Json $Pfade.Fabric).eintraege) | Where-Object { $null -ne $_ -and $null -ne $_.eingabe })
    if ($l.Count -gt 0) {
        $letzter = $l[$l.Count - 1]
        $damals = ConvertFrom-Zeitstempel $letzter.boot
        $jetzt = ConvertFrom-Zeitstempel (Get-BootZeit)
        if ($damals -and $jetzt -and [Math]::Abs(($damals - $jetzt).TotalMinutes) -le 2) {
            if ($null -eq $u.ngu) { $u.ngu = $letzter.eingabe.ngu }
            if ($null -eq $u.d2d) { $u.d2d = $letzter.eingabe.d2d }
        }
    }
    return $u
}

# „DDR5-8200, NGU x33, D2D x30“, leer ohne Angaben
function Format-Umfeld($u) {
    if ($null -eq $u) { return '' }
    $teile = @()
    if ([int]$u.ramTakt -gt 0) { $teile += ('DDR' + (Get-DiagnoseDdr) + '-' + [int]$u.ramTakt) }
    if ($null -ne $u.ngu) { $teile += ('NGU x' + [int]$u.ngu) }
    if ($null -ne $u.d2d) { $teile += ('D2D x' + [int]$u.d2d) }
    return ($teile -join ', ')
}

# Ein Fehler aus dem laufenden Lauf mit allem, was dazu bekannt ist. $Script:FehlerZusatz: der gerade beendete Test, nach einem
# Absturz stattdessen der Bericht darüber, und bei WHEA-Meldungen die Stelle.
function Add-LaufFehlschlag($kern, $lp, [string]$typ, [string]$grund, $wert, [int]$takt, [int]$dauer, [double]$tmax, [double]$pmax) {
    $lauf = $Script:Lauf
    if ($null -eq $lauf -or $null -eq $Script:Fehlschlaege) { return }
    $z = $Script:FehlerZusatz
    if ($null -eq $z) { $z = @{ job = $null; ort = ''; teil = ''; bericht = $null } }
    $job = $z.job
    $einst = $lauf.einstellungen
    $f = @{
        zeit = Get-Zeitstempel; lauf = [string]$lauf.id; modus = [string]$lauf.modus; phase = [string]$lauf.phase; quelle = 'lauf'
        kern = $kern; lp = $lp; typ = $typ; grund = $grund; wert = $wert; wertText = ''; takt = $takt; dauer = $dauer; tmax = [Math]::Round($tmax, 1); pmax = [Math]::Round($pmax, 1)
        programm = [string]$einst.programm; test = ''; komponente = ''; groesse = ''; wechsel = [bool]$einst.lastwechsel.aktiv; zugleich = 1; faeden = 1; abschnitt = ''; bericht = $z.bericht
        ort = [string]$z.ort; teil = [string]$z.teil; nebenbei = [bool]$z.nebenbei; umfeld = (Get-TestUmfeld); messwerte = (Get-BuchMesswerte $kern $lp)
    }
    if ($null -ne $wert -and $null -ne $kern -and ([string]$lauf.modus -ne 'pruefen' -or $null -ne $lauf.originalwerte)) { $f.wertText = Format-Wert $wert ([int]$kern) }
    if ([string]$lauf.phase -eq 'volllast') {
        $f.zugleich = 0
        foreach ($e in @($Cpu.einheiten)) { $f.zugleich += @($e.kerne).Count }
        $f.wechsel = $false
        if ($f.programm -ne 'codetest') { $f.programm = 'ycruncher' }
        $f.abschnitt = Get-VolllastAbschnitt $lauf.volllast
        if ($lauf.volllast -and [string]$lauf.volllast.stufe -eq 'vt3') { $f.test = 'VT3' }
    }
    if ($job) {
        if ($f.zugleich -le 1 -and $null -ne $job.lps) { $f.faeden = [Math]::Max(1, @($job.lps).Count) }
        $teil = $job
        if ($null -ne $job.teile) { $teil = @(@($job.teile) | Where-Object { $null -ne $lp -and @($_.lps) -contains [int]$lp })[0]; if ($null -eq $teil) { $teil = @($job.teile)[0] } }
        if ($teil) {
            if ($teil.test) { $f.test = [string]$teil.test }
            if ($teil.testListe -and $teil.testListe.ContainsKey($f.test)) { $f.komponente = [string]$teil.testListe[$f.test].komponente; $f.groesse = [string]$teil.testListe[$f.test].groesse }
        }
        # Prime95 nennt die FFT-Größe des Fehlers selbst, „test“ ist dort die zuletzt bestandene.
        if ($f.programm -eq 'prime95') { $f.test = ''; if ($grund -match '(?i)(\d+)K FFT') { $f.test = $Matches[1] + 'K' } }
    }
    Add-Fehlschlag $f
    Save-Fehlschlaege
}

# Besteht eine Einheit später im selben Lauf mit einem sichereren Wert, steht das beim Fehler dabei. Einen Fehler unter Volllast
# hebt nur eine bestandene Volllastprüfung auf.
function Add-LaufErfolg([int]$kern, $wert, [bool]$volllast) {
    $lauf = $Script:Lauf
    if ($null -eq $lauf -or $null -eq $Script:Fehlschlaege -or $null -eq $wert) { return }
    $neu = $false
    foreach ($f in @($Script:Fehlschlaege.liste.ToArray())) {
        if ([string]$f.lauf -ne [string]$lauf.id -or $null -eq $f.kern -or [int]$f.kern -ne $kern -or $null -eq $f.wert -or -not $f.wertText) { continue }
        if ([string]$f.phase -eq 'suche' -or ([string]$f.phase -eq 'volllast' -and -not $volllast) -or [int]$wert -le [int]$f.wert) { continue }
        $text = Format-Wert $wert $kern
        if ([string]$f.danach -ne $text) { $f.danach = $text; $neu = $true }
    }
    if ($neu) { Save-Fehlschlaege }
}

# WHEA-Meldung, die im Lauf nicht als Fehler zählt. $nebenbei: Sie kam von einem Kern, der gerade nicht geprüft wurde.
# $kern ist $null, wenn der Fehler nicht aus einem Kern kam.
function Add-WheaFehlschlag($job, $kern, $whea, [bool]$nebenbei) {
    $wert = $null
    if ($null -ne $kern) {
        $werte = $null
        try { $werte = Get-CoVektor -1 } catch { }
        if ($null -ne $werte -and @($werte).Count -gt [int]$kern) { $wert = [int]@($werte)[[int]$kern] }
        elseif ($null -ne $Script:Lauf.originalwerte) { $wert = [int]$Script:Lauf.kerne[[int]$kern].wert }
    }
    $Script:FehlerZusatz = @{ job = $job; ort = [string]$whea.ort; teil = [string]$whea.teil; bericht = $null; nebenbei = $nebenbei }
    $sekunden = [int]([DateTime]::Now - $job.start).TotalSeconds
    try { Add-LaufFehlschlag $kern $null 'WHEA' ([string]$whea.text) $wert 0 $sekunden ([double]$job.tempMax) ([double]$job.pptMax) } finally { $Script:FehlerZusatz = $null }
}

# Der Lauf hält an der eingestellten Temperaturgrenze an: kein Fehler des Kerns, aber ein Grund, warum er nicht fertig wurde.
function Add-WaermeFehlschlag($job, $kern) {
    $Script:FehlerZusatz = @{ job = $job; ort = ''; teil = ''; bericht = $null }
    $grad = [double]$job.tempUeber
    $sekunden = [int]([DateTime]::Now - $job.start).TotalSeconds
    try { Add-LaufFehlschlag $kern $null 'WAERME' ('Temperaturgrenze erreicht: ' + [int][Math]::Round($grad) + ' °C') $null 0 $sekunden ([Math]::Max($grad, [double]$job.tempMax)) ([double]$job.pptMax) } finally { $Script:FehlerZusatz = $null }
}

# Bericht über einen Absturz während eines Laufs. Ein Fehler darin darf die Wiederaufnahme nicht stören.
function Get-LaufBericht($zeit) {
    try { return (Get-AbsturzBericht $zeit) } catch { Write-LogFehler 'warnung' ('Absturzbericht: ' + $_.Exception.Message) $_; return $null }
}

# Fehlläufe von „NGU und D2D“ und RAM-Test werden Fehlschläge wie die vom Prüfstand. $art: fabric oder ramtest, $e: der Eintrag
# aus deren Verlauf. $null, wenn nichts fehlschlug. Der Typ DATEN heißt: Der RAM-Test fand verfälschte Daten.
function New-WegFehlschlag([string]$art, $e) {
    $s = $e
    if ($art -eq 'fabric') { $s = $e.stabil }
    if ($null -eq $e -or $null -eq $s) { return $null }
    $typ = [string]@{ rechenfehler = 'RECHENFEHLER'; datenfehler = 'DATEN'; fehler = 'DATEN'; whea = 'WHEA'; programmabsturz = 'PROZESS'; absturz = 'ABSTURZ' }[[string]$s.ergebnis]
    if (-not $typ) { return $null }
    $sekunden = 0.0
    if ($s.sekunden) { $sekunden = [double]$s.sekunden }
    $zeit = [string]$e.zeit
    if ($s.absturzUm) { $zeit = [string]$s.absturzUm }
    else { $beginn = ConvertFrom-Zeitstempel $e.zeit; if ($beginn) { $zeit = Format-Zeit $beginn.AddSeconds($sekunden) } }
    $zugleich = 0
    if ($Cpu.intel) { foreach ($x in @($Cpu.einheiten)) { $zugleich += @($x.kerne).Count } } else { $zugleich = [int]$Cpu.kerne }
    $f = @{
        zeit = $zeit; lauf = [string]$e.id; modus = $art; phase = 'volllast'; quelle = 'weg'; kern = $null; lp = $null; typ = $typ; grund = ([string]$s.meldung).Trim(); wert = $null; wertText = ''
        takt = 0; dauer = [int]$sekunden; tmax = 0.0; pmax = 0.0; programm = 'ycruncher'; test = [string]$s.test; komponente = ''; groesse = ''; wechsel = $false; zugleich = $zugleich; faeden = 1; abschnitt = [string]$s.blockKurz; bericht = $null
        ort = ''; teil = ''; nebenbei = $false; umfeld = @{ ramTakt = 0; ngu = $null; d2d = $null }; fehler = 1; bits = ''; leitung = $null; kanal = -1; kanalInfo = $null; messwerte = $s.messwerte
    }
    if ($null -ne $s.tempMax) { $f.tmax = [double]$s.tempMax }
    if ($null -ne $s.leistungMax) { $f.pmax = [double]$s.leistungMax }
    if ([long]$s.fehler -gt 0) { $f.fehler = [long]$s.fehler }
    if ($art -eq 'ramtest' -or [string]$s.blockKurz -eq 'RAM-Test') { $f.programm = 'ramtest'; $f.test = ''; $f.abschnitt = '' }
    if ($s.ersterFehler) {
        $f.bits = Get-BitText ([string]$s.ersterFehler.erwartet) ([string]$s.ersterFehler.gelesen)
        $nr = Get-FehlerLeitung ([string]$s.ersterFehler.erwartet) ([string]$s.ersterFehler.gelesen)
        if ($nr -ge 0) { $f.leitung = $nr }
        if ($null -ne $s.ersterFehler.kanal) { $f.kanal = [int]$s.ersterFehler.kanal; $f.kanalInfo = $s.ersterFehler.kanalInfo }
    }
    if ($null -ne $s.lp) { $i = Get-DiagnoseEinheit ([int]$s.lp); if ($i -ge 0) { $f.lp = [int]$s.lp; $f.kern = $i } }
    if ($typ -eq 'WHEA') {
        $w = @(@($s.wheaListe) | Where-Object { $null -ne $_ })
        if ($w.Count -gt 0) {
            $f.grund = [string]$w[0].text; $f.ort = [string]$w[0].ort; $f.teil = [string]$w[0].teil
            if ($null -ne $w[0].kern -and ($f.ort -eq 'kern' -or -not $f.ort)) { $f.kern = [int]$w[0].kern }
        }
    }
    if ($art -eq 'fabric') {
        if ($e.eingabe) { $f.umfeld.ngu = $e.eingabe.ngu; $f.umfeld.d2d = $e.eingabe.d2d }
        if ($null -ne $e.ramTakt) { $f.umfeld.ramTakt = [int]$e.ramTakt }
    } elseif ($e.einstellung) {
        if ($null -ne $e.einstellung.mts) { $f.umfeld.ramTakt = [int]$e.einstellung.mts }
        elseif ($null -ne $e.einstellung.MCLK) { $f.umfeld.ramTakt = [int][Math]::Round([double]$e.einstellung.MCLK * 2) }
    }
    return $f
}

# Ein Lauf von „NGU und D2D“ oder ein RAM-Test ist zu Ende. $melden: Der Befund steht mit im Verlauf.
function Add-WegFehlschlag([string]$art, $eintrag, [bool]$melden = $true) {
    if ($null -eq $Script:Fehlschlaege) { return }
    try {
        $f = New-WegFehlschlag $art $eintrag
        $marke = $art + ':' + [string]$eintrag.id
        if ($null -eq $f -or @($Script:Fehlschlaege.dateien) -contains $marke) { return }
        $Script:Fehlschlaege.dateien = @($Script:Fehlschlaege.dateien) + $marke
        if ([string]$f.typ -eq 'ABSTURZ') { $seit = ConvertFrom-Zeitstempel $f.zeit; if ($seit) { $f.bericht = Get-LaufBericht ($seit.AddSeconds(-90)) } }
        Add-Fehlschlag $f
        Save-Fehlschlaege
        if (-not $melden) { return }
        $b = Get-AktuellerBefund
        if ($b -and [string]$b.lauf -eq [string]$f.lauf) { Write-Ereignis 'info' ('Diagnose: ' + $b.satz + '. Woran es liegt und was sich ändern lässt, steht auf der Seite „Diagnose“.') }
    } catch { Write-LogFehler 'warnung' ('Diagnose: Der Fehllauf ließ sich nicht übernehmen: ' + $_.Exception.Message) $_ }
}

# Welcher Test lief zuletzt in einem Protokoll von y-cruncher? Im Block „N63 und FFTv4“ laufen zwei, der Fehler nennt keinen.
function Get-LetzterYcTest([string]$pfad) {
    $test = ''
    try { foreach ($m in [regex]::Matches((Read-TextGeteilt $pfad), 'Running\s+([A-Za-z0-9]+)\s*:')) { $test = $m.Groups[1].Value } } catch { }
    return $test
}

# Endet ein Lauf oder hält er an, steht sein Befund mit im Verlauf, jeder nur einmal.
function Show-LaufDiagnose {
    $lauf = $Script:Lauf
    if ($null -eq $lauf -or $null -eq $Script:Fehlschlaege) { return }
    $Script:LaufBefund = $null
    $Script:KernVersion++
    try {
        $b = Get-AktuellerBefund
        if ($null -eq $b -or [string]$b.lauf -ne [string]$lauf.id -or [int]$b.anzahl -lt 1) { return }
        $kennung = [string]$b.lauf + '|' + [string]$b.anzahl
        if ($Script:DiagnoseGemeldet -eq $kennung) { return }
        $Script:DiagnoseGemeldet = $kennung
        Write-Ereignis 'info' ('Diagnose: ' + $b.satz + '. Woran es liegt und was sich ändern lässt, steht auf der Seite „Diagnose“.')
    } catch { Write-LogFehler 'warnung' ('Diagnose des Laufs: ' + $_.Exception.Message) $_ }
}

# Zeile eines Laufprotokolls in einen Fehlschlag. Die Texte schreiben Register-Testergebnis und Complete-Volllasttest.
function ConvertFrom-Protokollzeile([string]$zeile, $namen) {
    if ($zeile -match '^(\S+)\s+(?:warnung|fehler)\s+(Lauf pausiert: Temperaturgrenze erreicht: (\d+) °C (?:beim Test von (.+?)|bei der Volllastprüfung)\.|Systemabsturz unter Volllast.*? Welcher Kern)') {
        $f = @{ zeit = $Matches[1]; phase = ''; quelle = 'protokoll'; kern = $null; lp = $null; typ = 'ABSTURZ'; grund = 'Systemabsturz unter Volllast'; wert = $null; wertText = ''; takt = 0; dauer = 0; tmax = 0.0; pmax = 0.0; programm = ''; test = ''; komponente = ''; groesse = ''; wechsel = $false; zugleich = 1; abschnitt = ''; bericht = $null }
        if ($Matches[3]) {
            $f.typ = 'WAERME'; $f.tmax = [double]$Matches[3]; $f.grund = 'Temperaturgrenze erreicht: ' + $Matches[3] + ' °C'
            if ($Matches[4] -and $namen.ContainsKey([string]$Matches[4])) { $f.kern = [int]$namen[[string]$Matches[4]] }
        }
        if ($null -eq $f.kern) { $f.phase = 'volllast'; $f.zugleich = 0; foreach ($e in @($Cpu.einheiten)) { $f.zugleich += @($e.kerne).Count } }
        return $f
    }
    if ($zeile -notmatch '^(\S+)\s+fehler\s+(.+?) fehlgeschlagen( unter Volllast)?(?: bei (x?[+-]?\d+))?(?: in (VT3-Block[^:(]*?))?(?: nach ([\d:,.]+) (min|h))?(?: \(unter Volllast Ø ([\d,.]+) GHz\))?: (.*)$') { return $null }
    $zeit = $Matches[1]; $name = $Matches[2]; $voll = [bool]$Matches[3]; $wertText = [string]$Matches[4]; $abschnitt = [string]$Matches[5]; $ghz = [string]$Matches[8]; $grund = [string]$Matches[9]
    $lp = $null
    if ($name -match '^(.+), LP (\d+)$') { $name = $Matches[1]; $lp = [int]$Matches[2] }
    if (-not $namen.ContainsKey($name)) { return $null }
    $typ = 'RECHENFEHLER'
    if ($grund -match '^Systemabsturz') { $typ = 'ABSTURZ' } elseif ($grund -match '^WHEA') { $typ = 'WHEA' }
    elseif ($grund -match 'abgestürzt|unerwartet beendet') { $typ = 'PROZESS' } elseif ($grund -match 'rechnet seit|meldet sich seit') { $typ = 'LAST' }
    if ($null -eq $lp -and $grund -match 'logical core (\d+)') { $lp = [int]$Matches[1] }
    $f = @{ zeit = $zeit; phase = ''; quelle = 'protokoll'; kern = [int]$namen[$name]; lp = $lp; typ = $typ; grund = $grund; wert = $null; wertText = $wertText; takt = 0; dauer = 0; tmax = 0.0; pmax = 0.0; programm = ''; test = ''; komponente = ''; groesse = ''; wechsel = $false; zugleich = 1; abschnitt = $abschnitt; bericht = $null }
    if ($ghz) { try { $f.takt = [int][Math]::Round([double]::Parse($ghz.Replace(',', '.'), $Script:Invariant) * 1000) } catch { } }
    if ($voll) { $f.phase = 'volllast'; $f.zugleich = 0; foreach ($e in @($Cpu.einheiten)) { $f.zugleich += @($e.kerne).Count } }
    if ($abschnitt) { $f.test = 'VT3' }
    return $f
}

# Ist $neu der sicherere Wert, also weniger Takt oder ein höherer Curve Optimizer?
function Test-Sicherer([string]$neu, [string]$alt) {
    if ($neu -match '^x(\d+)$') { $n = [int]$Matches[1]; return ($alt -match '^x(\d+)$' -and $n -lt [int]$Matches[1]) }
    if ($neu -match '^([+-]?\d+)$') { $n = [int]$Matches[1]; return ($alt -match '^([+-]?\d+)$' -and $n -gt [int]$Matches[1]) }
    return $false
}

# Ältere Läufe: Bis v0.49 blieb nur der letzte Lauf gespeichert, die übrigen stehen als Text im Ordner „protokolle“. Jede Datei
# wird einmal gelesen, die des gerade gespeicherten Laufs nie, denn für ihn gibt es genauere Angaben.
function Import-Fehlschlaege {
    $s = $Script:Fehlschlaege
    $bekannt = @($s.dateien).Count
    $da = @{}
    foreach ($f in @($s.liste)) { $da[(Get-FehlschlagKennung $f)] = $true }
    $neu = @()
    $lauf = $Script:Lauf
    $laufId = ''
    if ($lauf -and $lauf.id) {
        $laufId = [string]$lauf.id
        if (@($s.dateien) -notcontains ($laufId + ':lauf')) {
            foreach ($kd in @($lauf.kerne)) {
                foreach ($v in @($kd.verlauf)) {
                    if ($null -eq $v -or $v.ok) { continue }
                    $kern = [int]$kd.index
                    if ($da.ContainsKey($laufId + '|' + ([string]$v.zeit).Substring(0, 19) + '|' + $kern)) { continue }
                    $f = @{ zeit = [string]$v.zeit; lauf = $laufId; modus = [string]$lauf.modus; phase = [string]$v.phase; quelle = 'gespeichert'; kern = $kern; lp = $v.lp; typ = [string]$v.typ; grund = [string]$v.grund; wert = $v.wert; wertText = ''; takt = [int]$v.takt; dauer = [int]$v.dauer; tmax = [double]$v.tmax; pmax = [double]$v.pmax; programm = [string]$lauf.einstellungen.programm; test = ''; komponente = ''; groesse = ''; wechsel = [bool]$lauf.einstellungen.lastwechsel.aktiv; zugleich = 1; abschnitt = ''; bericht = $null }
                    if ($f.phase -eq 'volllast') { $f.zugleich = 0; $f.wechsel = $false; foreach ($e in @($Cpu.einheiten)) { $f.zugleich += @($e.kerne).Count }; if ($f.programm -ne 'codetest') { $f.programm = 'ycruncher' } }
                    if ($null -ne $v.wert -and ($f.modus -ne 'pruefen' -or $null -ne $lauf.originalwerte)) { $f.wertText = Format-Wert $v.wert $kern }
                    $neu += ,$f
                }
            }
            $s.dateien = @($s.dateien) + ($laufId + ':lauf')
        }
    }
    $namen = @{}
    for ($i = 0; $i -lt [int]$Cpu.einheitenAnzahl; $i++) { $namen[(Get-EinheitName $i)] = $i }
    $dateien = @()
    try { $dateien = @(Get-ChildItem -LiteralPath $Pfade.Protokolle -Filter '*.log' -ErrorAction Stop | Sort-Object Name) } catch { }
    foreach ($datei in $dateien) {
        $name = [string]$datei.Name
        if ($name -notmatch '^(\d{8}-\d{6})_(pruefen|absichern|ausloten|volllast)\.log$') { continue }
        $id = $Matches[1]; $modus = $Matches[2]
        if ($id -eq $laufId -or @($s.dateien) -contains $name) { continue }
        $s.dateien = @($s.dateien) + $name
        $text = ''
        try { $text = Read-TextGeteilt $datei.FullName } catch { continue }
        $programm = ''
        if ($text -match 'Lauf gestartet: \S+ mit (y-cruncher|Prime95|dem Code-Test)') { $programm = @{ 'y-cruncher' = 'ycruncher'; 'Prime95' = 'prime95'; 'dem Code-Test' = 'codetest' }[$Matches[1]] }
        $suche = ($modus -eq 'ausloten')
        $imLauf = @()
        $werte = @{}
        foreach ($zeile in ($text -split "`r?`n")) {
            # Die allermeisten Zeilen gehen die Diagnose nichts an.
            if ($zeile -notmatch 'fehlgeschlagen|bestanden|Endprüfung|fertig\. Jetzt|Wert (gesenkt|angehoben)|Temperaturgrenze|Systemabsturz') { continue }
            # Bis zur Endprüfung lotet der Lauf aus: Fehler gehören dort dazu. Der nächste Block beginnt wieder mit der Suche.
            if ($zeile -match 'Endprüfung (der .+ )?beginnt') { $suche = $false }
            elseif ($modus -eq 'ausloten' -and $zeile -match ' fertig\. Jetzt die (P-Kerne|E-Gruppen)\.') { $suche = $true }
            # Später mit einem sichereren Wert bestanden? „P-Kern 3 bestanden bei x54“, unter Volllast gilt der zuletzt gesenkte Wert.
            if ($zeile -match '^\S+\s+schritt\s+(.+?): Wert (?:gesenkt|angehoben) auf (\S+?)(?: \(Volllast\))?\.$') { $werte[$Matches[1]] = $Matches[2] }
            elseif ($zeile -match '^\S+\s+ok\s+(.+?)(?:, LP \d+)? bestanden bei (x?[+-]?\d+)') { $wer = $Matches[1]; $was = $Matches[2]; foreach ($f in $imLauf) { if ([string]$f.phase -ne 'volllast' -and $namen.ContainsKey($wer) -and $f.kern -eq $namen[$wer] -and (Test-Sicherer $was ([string]$f.wertText))) { $f.danach = $was } } }
            elseif ($zeile -match '^\S+\s+ok\s+Volllastprüfung bestanden') { foreach ($f in $imLauf) { if ([string]$f.phase -eq 'volllast' -and $null -ne $f.kern) { $was = [string]$werte[(Get-EinheitName ([int]$f.kern))]; if (Test-Sicherer $was ([string]$f.wertText)) { $f.danach = $was } } } }
            $f = ConvertFrom-Protokollzeile $zeile $namen
            if ($null -eq $f) { continue }
            $f.lauf = $id; $f.modus = $modus
            if ($modus -eq 'volllast') { $f.modus = 'pruefen' }
            if (-not $f.phase) { $f.phase = $f.modus; if ($modus -eq 'ausloten') { $f.phase = 'validierung'; if ($suche) { $f.phase = 'suche' } } }
            $f.programm = $programm
            if ($f.phase -eq 'volllast' -and $programm -ne 'codetest') { $f.programm = 'ycruncher' }
            if ($f.programm -eq 'prime95' -and [string]$f.grund -match '(?i)(\d+)K FFT') { $f.test = $Matches[1] + 'K' }
            if ($da.ContainsKey($id + '|' + ([string]$f.zeit).Substring(0, [Math]::Min(19, ([string]$f.zeit).Length)) + '|' + $f.kern)) { continue }
            $neu += ,$f
            if ([string]$f.phase -ne 'suche') { $imLauf += ,$f }
        }
    }
    # Fehlläufe von „NGU und D2D“ und RAM-Test, jeder einmal
    foreach ($art in @('fabric', 'ramtest')) {
        $eintraege = @()
        if ($art -eq 'fabric') { if ($Cpu.intel) { $eintraege = @((Read-Json $Pfade.Fabric).eintraege) } } else { $eintraege = @((Read-Json $Pfade.RamTests).laeufe) }
        foreach ($e in $eintraege) {
            if ($null -eq $e -or @($s.dateien) -contains ($art + ':' + [string]$e.id)) { continue }
            $f = New-WegFehlschlag $art $e
            if ($null -eq $f) { continue }
            $s.dateien = @($s.dateien) + ($art + ':' + [string]$e.id)
            $neu += ,$f
        }
    }
    # Der letzte y-cruncher-Block hat sein Protokoll noch: Es nennt den Test.
    $letzter = @($neu | Where-Object { [string]$_.quelle -eq 'weg' -and [string]$_.programm -eq 'ycruncher' -and -not $_.test } | Sort-Object { [string]$_.zeit } | Select-Object -Last 1)
    if ($letzter.Count -gt 0) {
        $log = Join-Path $Pfade.Arbeit 'y-cruncher-fabric.log'
        $ende = ConvertFrom-Zeitstempel $letzter[0].zeit
        try { if ($ende -and [Math]::Abs(([System.IO.File]::GetLastWriteTime($log) - $ende).TotalMinutes) -le 3) { $letzter[0].test = Get-LetzterYcTest $log } } catch { }
    }
    # Zu Abstürzen der letzten Wochen kennt Windows oft noch die Ursache. Höchstens die fünf jüngsten, damit der Start flott bleibt.
    $neu = @($neu | Sort-Object { [string]$_.zeit })
    $abstuerze = @($neu | Where-Object { [string]$_.typ -eq 'ABSTURZ' } | Select-Object -Last 5)
    foreach ($f in $abstuerze) {
        if ([string]$f.quelle -eq 'weg') { $seit = ConvertFrom-Zeitstempel $f.zeit; if ($seit) { $f.bericht = Get-LaufBericht ($seit.AddSeconds(-90)) } }
        else { $f.bericht = Get-BerichtVor ([string]$f.zeit) }
    }
    foreach ($f in $neu) { Add-Fehlschlag $f }
    if ($neu.Count -gt 0) {
        Set-Zeitfolge $s.liste
        Write-Log 'info' ('Diagnose: ' + $neu.Count + ' Fehlschläge aus älteren Läufen übernommen.')
    }
    if ($neu.Count -gt 0 -or @($s.dateien).Count -ne $bekannt) { Save-Fehlschlaege }
}

# Einen Lauf aus der Liste nehmen. Seine Protokolldatei bleibt.
function Remove-Fehlschlaege([string]$laufId) {
    $rest = @($Script:Fehlschlaege.liste.ToArray() | Where-Object { [string]$_.lauf -ne $laufId })
    $Script:Fehlschlaege.liste.Clear()
    foreach ($f in $rest) { [void]$Script:Fehlschlaege.liste.Add($f) }
    Save-Fehlschlaege
}

# ---------------------------------------------------------------- Was ein Test belastet

# teil: ganzzahl, gleitkomma, vektor, code oder leer; ram: Die Daten passen nicht in den L3-Cache, der Weg zum RAM ist also dabei;
# unklar: Die Größe ist nicht bekannt.
# Einteilung der y-cruncher-Tests nach seiner eigenen Testliste, die FFT-Größen von Prime95 brauchen 8 Byte je Punkt.
function Get-TestProfil($f) {
    $p = @{ teil = ''; ram = $false; unklar = $false; name = [string]$f.test }
    $test = [string]$f.test
    $zugleich = [Math]::Max([Math]::Max(1, [int]$f.zugleich), [int]$f.faeden)
    switch ([string]$f.programm) {
        'ramtest' { $p.ram = $true; $p.name = 'RAM-Test'; return $p }
        'codetest' { $p.teil = 'code'; $p.name = 'Code-Test'; if ($test) { $p.name += ', Abschnitt ' + $test }; return $p }
        'prime95' {
            $p.teil = 'gleitkomma'; $p.name = 'Prime95'
            if ($test -match '^(\d+)K$') { $p.name += ' ' + $test; $p.ram = ([int]$Matches[1] * 8.0 / 1024 * $zugleich) -gt (Get-L3Mb) } else { $p.unklar = $true }
            return $p
        }
    }
    # „NGU und D2D“ rechnet immer mit großem Speicher. Im Block mit N63 und FFTv4 ist bei älteren Läufen nicht bekannt, welcher es war.
    if ([string]$f.quelle -eq 'weg') { $p.ram = $true; if (-not $test) { $p.name = ([string]$f.abschnitt).Replace(' und ', ' oder '); return $p } }
    if (-not $test) { return $p }
    if ($test -eq 'BKT') { $p.teil = 'ganzzahl' }
    elseif ($test -match '^(SNT|N63|N32|N64|HNT)$') { $p.teil = 'vektor' }
    elseif ($test -match '^(BBP|SFT|SFTv4|SVT|FFT|FFTv4|VT3|VST)$') { $p.teil = 'gleitkomma' }
    if ([string]$f.komponente -match '^Scalar Integer') { $p.teil = 'ganzzahl' } elseif ([string]$f.komponente -match 'Integer') { $p.teil = 'vektor' } elseif ([string]$f.komponente -match 'Float') { $p.teil = 'gleitkomma' }
    if ($test -notmatch '^(BKT|BBP|SFT|SFTv4|SNT|SVT)$') {
        # Ein einzelner Test bekommt 13 MB, bei Volllast jeder Kern so viel. Steht die echte Größe im Protokoll, gilt sie.
        $mb = 13.0
        if ([string]$f.groesse -match '^([\d.]+)\s*([KMG])iB$') { $mb = [double]::Parse($Matches[1], $Script:Invariant) * @{ K = 1 / 1024.0; M = 1.0; G = 1024.0 }[$Matches[2]] }
        elseif ([string]$f.abschnitt -match '^VT3-Block' -or [string]$f.quelle -eq 'weg') { $mb = 700.0 }
        $p.ram = ($mb * $zugleich -gt (Get-L3Mb))
    }
    return $p
}

# Welche Tests wie oft: „2-mal in SFTv4 (Gleitkomma)“
function Get-TestListe($fehler) {
    $teile = @{ ganzzahl = 'Ganzzahlen'; gleitkomma = 'Gleitkomma'; vektor = 'Ganzzahlen in Vektoren' }
    $je = @{}
    foreach ($f in @($fehler)) {
        $p = Get-TestProfil $f
        if (-not $p.name) { continue }
        $text = 'in ' + [string]$p.name
        if ($p.teil -eq 'code') { $text = 'im ' + [string]$p.name } elseif ($p.teil) { $text += ' (' + $teile[$p.teil] + ')' }
        if ($je.ContainsKey($text)) { $je[$text]++ } else { $je[$text] = 1 }
    }
    return (@(foreach ($k in @($je.Keys | Sort-Object { [int]$je[$_] } -Descending)) { (Format-Mal $je[$k]) + ' ' + $k }) -join ', ')
}

# Wie wahrscheinlich fallen durch reinen Zufall von $n Fehlern mindestens $k auf eine Stelle, die den Anteil $q der Last trägt?
# $faelle: wie viele solche Stellen es gibt, denn auffallen könnte jede.
function Get-KernZufall([int]$k, [int]$n, [double]$q, [int]$faelle) {
    if ($n -lt 1 -or $k -lt 1 -or $q -le 0 -or $q -ge 1) { return 1.0 }
    $summe = 0.0
    $p = [Math]::Pow(1.0 - $q, $n)
    for ($i = 0; $i -le $n; $i++) {
        if ($i -ge $k) { $summe += $p }
        $p = $p * ($n - $i) / ($i + 1.0) * $q / (1.0 - $q)
    }
    return [Math]::Min(1.0, $faelle * $summe)
}

function Format-Zufall([double]$p) {
    if ($p -lt 0.001) { return 'unter 0,1 %' }
    return (($p * 100).ToString('0.#', $Script:Deutsch) + ' %')
}

# ---------------------------------------------------------------- Was sich einstellen lässt

function New-CpuHebel([string]$id, [string]$name, [string]$bios, [string]$rolle, [string]$schritt, [string]$grenze) {
    return @{ id = $id; name = $name; bios = $bios; rolle = $rolle; schritt = $schritt; grenze = $grenze }
}

# Kann CoreStep Takt und Spannungsaufschlag hier selbst setzen? Antwortet die Mailbox nicht, bleibt nur das BIOS.
function Test-TaktSetzbar { return ([bool]$Cpu.intel -and $Script:Intel.mailbox -eq $true) }

# Welche Einstellung wirkt worauf? Aufbau der Versorgung von Arrow Lake nach SkatterBencher: VccIA vom Board speist je einen
# eigenen Regler (DLVR) je P-Kern, je E-Gruppe und für den Ring; der L3-Cache und der L2-Cache der E-Kerne hängen direkt daran.
function Get-CpuHebel {
    $kritisch = 'Nur so weit, wie das BIOS den Wert nicht als kritisch färbt.'
    $llcGrenze = 'Nicht die steilste Stufe: Fällt die Last weg, schießt die Spannung sonst über.'
    $l = @()
    if ($Cpu.intel) {
        $arrow = ((Get-DiagnosePlattform) -eq 'arrowlake')
        $setzbar = Test-TaktSetzbar
        $rolle = 'Multiplikator eines P-Kerns oder einer E-Gruppe.'
        if ($setzbar) { $rolle += ' CoreStep setzt ihn auf der Seite „Takt je Kern“, gültig bis zum Neustart.' }
        $l += New-CpuHebel 'takt' 'Takt je Kern' 'Per Core Ratio Limit' $rolle '−1 Stufe' 'Weniger geht immer.'
        $rolle = 'Spannung, die der Kern bei seinem Takt anfordert. P-Kerne, E-Kerne und Ring teilen sich eine Leitung.'
        if ($arrow) { $rolle = 'Jeder P-Kern und jede E-Gruppe hat einen eigenen Regler im Prozessor, das BIOS stellt jeden für sich ein.'; if ($setzbar) { $rolle += ' CoreStep hebt mit dem „Spannungsaufschlag“ alle zugleich an.' } }
        $l += New-CpuHebel 'vf' 'Kernspannung' 'V/F Point Offset, Adaptive Voltage Offset' $rolle '+10 mV' $kritisch
        $rolle = 'Wie weit die Spannung unter Last absinkt.'
        if ($arrow) { $rolle = 'Wie weit VccIA unter Last absinkt. Sie speist die Regler aller Kerne; sinkt sie zu tief, können die Regler nicht mehr ausgleichen.' }
        $l += New-CpuHebel 'llc' 'Load-Line Calibration' 'CPU Load-Line Calibration' $rolle 'eine Stufe' $llcGrenze
        $l += New-CpuHebel 'acll' 'AC Load Line' 'IA AC Load Line' 'Wie viel Spannung der Prozessor bei hoher Last zusätzlich anfordert.' '+0,05 mΩ' 'Mehr Spannung heißt mehr Wärme.'
        $l += New-CpuHebel 'ring' 'Ring-Takt' 'Ring Ratio, Max. CPU Cache Ratio' 'Verbindet die Kerne mit dem L3-Cache und untereinander.' '−1 Stufe' 'Weniger geht immer.'
        $rolle = 'Der Ring hängt an derselben Leitung wie die Kerne.'
        if ($arrow) { $rolle = 'Eigener Regler für den Ring. Der L3-Cache selbst hängt direkt an VccIA.' }
        $l += New-CpuHebel 'ringv' 'Ringspannung' 'Ring DLVR Voltage, Ring Voltage Offset' $rolle '+10 mV' $kritisch
        $l += New-CpuHebel 'grenzen' 'Leistungsgrenzen' 'PL1, PL2, ICCMax' 'Begrenzen Strom und Wärme bei Volllast. Der Takt fällt dann etwas.' '−20 W' 'Weniger geht immer.'
    } else {
        $l += New-CpuHebel 'co' 'Curve Optimizer' 'PBO, Curve Optimizer' 'Verschiebt die Spannungskurve eines Kerns. ZenStep setzt ihn auf der gleichnamigen Seite, gültig bis zum Neustart.' '+3' 'Bei 0 gilt die Kurve ab Werk.'
        if ([string]$Cpu.generation -match 'Zen 5') { $l += New-CpuHebel 'shaper' 'Curve Shaper' 'PBO, Curve Shaper' 'Verschiebt die Kurve nur in einem Bereich von Takt und Temperatur, für alle Kerne zugleich.' '+3' 'Wirkt zusätzlich zum Curve Optimizer.' }
        $l += New-CpuHebel 'boost' 'Boost Override' 'Max CPU Boost Clock Override' 'Höchster Takt, den ein Kern bei leichter Last erreicht.' '−25 MHz' 'Weniger geht immer.'
        $l += New-CpuHebel 'llc' 'Load-Line Calibration' 'CPU VDDCR_CPU Load Line Calibration' 'Wie weit die gemeinsame Kernspannung VDDCR_CPU unter Last absinkt.' 'eine Stufe' $llcGrenze
        $l += New-CpuHebel 'grenzen' 'PPT, TDC und EDC' 'PBO Limits' 'Begrenzen Leistung und Strom bei Volllast. Der Takt fällt dann etwas.' '−10 %' 'Weniger geht immer.'
    }
    return $l
}

# Aus den Kennungen werden Einträge für die Anzeige. Ein Rat ist eine Kennung, ein Satz oder eine Tabelle mit id, text und schritt.
function Expand-CpuRat($rat) {
    $hebel = @{}
    foreach ($h in @(Get-CpuHebel)) { $hebel[[string]$h.id] = $h }
    $liste = @()
    foreach ($r in @($rat)) {
        if ($null -eq $r) { continue }
        $id = [string]$r; $text = ''; $schritt = ''
        if ($r -is [hashtable]) { $id = [string]$r.id; $text = [string]$r.text; $schritt = [string]$r.schritt }
        if ($hebel.ContainsKey($id)) {
            $h = $hebel[$id]
            if (-not $text) { $text = [string]$h.rolle }
            if (-not $schritt) { $schritt = [string]$h.schritt }
            $liste += ,@{ schiene = $id; name = $h.name; schritt = $schritt; text = $text; grenze = $h.grenze }
        } else { $liste += ,@{ schiene = ''; name = ''; schritt = ''; text = $(if ($text) { $text } else { $id }); grenze = '' } }
    }
    return $liste
}

# ---------------------------------------------------------------- Befund zu einem fehlgeschlagenen Lauf

function New-CpuStelle([string]$id, [string]$name, $kern = $null) {
    return @{ id = $id; name = $name; kern = $kern; zahl = 0; staerke = ''; text = @(); rat = @() }
}

# Der nächste sicherere Wert: eine Stufe weniger Takt, beim Curve Optimizer drei Punkte mehr, höchstens 0.
function Get-WertDanach([string]$wertText) {
    if ($wertText -match '^x(\d+)$') { return ('x' + ([int]$Matches[1] - 1)) }
    if ($wertText -match '^-(\d+)$') { return (Format-Co ([Math]::Min(0, 3 - [int]$Matches[1]))) }
    return ''
}

# Bereich im Curve Shaper, der zu einem Takt gehört. Stützpunkte nach Messungen von SkatterBencher am Ryzen 9 9950X: 4,2, 4,8 und
# 5,3 GHz sowie der höchste Boost. Es zählt der nächste Punkt.
function Get-ShaperBereich([int]$mhz) {
    if ($mhz -le 0 -or [string]$Cpu.generation -notmatch 'Zen 5') { return '' }
    $hoch = 5700
    if ($Script:Pbo -and [int]$Script:Pbo.fmax -gt 5300) { $hoch = [int]$Script:Pbo.fmax }
    if ($mhz -ge (5300 + $hoch) / 2) { return 'Max Frequency' }
    if ($mhz -ge 5050) { return 'High Frequency' }
    if ($mhz -ge 4500) { return 'Med Frequency' }
    if ($mhz -ge 3900) { return 'Low Frequency' }
    return 'Min Frequency'
}

# Was sich an einem Kern der Reihe nach ändern lässt. $last: Er versagt erst unter Volllast. $mhz: mittlerer Takt beim Fehler.
# $leerlauf: Er hatte beim Fehler nichts zu tun, dann hilft weniger Takt nicht.
function Get-KernRat([int]$kern, [string]$wertText, [bool]$last, [bool]$heiss, [int]$mhz, [double]$tmax, [bool]$leerlauf = $false) {
    $name = Get-EinheitName $kern
    $danach = Get-WertDanach $wertText
    $rat = @()
    if ($leerlauf -and $Cpu.intel) {
        $rat += ,@{ id = 'vf'; text = ('Die Spannung von ' + $name + ' an den unteren Punkten der V/F-Kurve anheben. Weniger Takt hilft hier nicht, der Kern lief gerade langsam.') }
        $rat += 'Wurde an der Kurve nichts abgesenkt, im BIOS die Ruhezustände (C-States) zum Vergleich ausschalten.'
        return $rat
    }
    if ($heiss) { $rat += ,@{ id = 'grenzen'; text = ('Zuerst die Wärme senken: besser kühlen oder die Leistung begrenzen. Es waren bis zu ' + [int][Math]::Round($tmax) + ' °C, die Grenze liegt bei ' + (Get-KernGrenztemperatur) + ' °C, und heiße Kerne brauchen mehr Spannung.') } }
    if ($Cpu.intel) {
        $takt = $name + ' eine Stufe senken.'
        if ($danach) { $takt = $name + ' von ' + $wertText + ' auf ' + $danach + ' senken.' }
        $vf = 'Den Takt behalten und dafür die Spannung von ' + $name + ' anheben.'
        if ((Get-DiagnosePlattform) -eq 'arrowlake' -and (Test-TaktSetzbar)) { $vf += ' Zum Ausprobieren reicht der „Spannungsaufschlag“ in CoreStep, er gilt für alle Kerne.' }
        # Arrow Lake: Jeder P-Kern und jede E-Gruppe hat einen eigenen Regler. Versagt nur einer, fehlt es dort und nicht an der Leitung, die alle speist.
        if ($last -and (Get-DiagnosePlattform) -eq 'arrowlake') { $rat += ,@{ id = 'vf'; text = $vf }; $rat += 'llc'; $rat += ,@{ id = 'takt'; text = $takt } }
        elseif ($last) { $rat += 'llc'; $rat += ,@{ id = 'vf'; text = $vf }; $rat += ,@{ id = 'takt'; text = $takt } }
        else { $rat += ,@{ id = 'takt'; text = $takt }; $rat += ,@{ id = 'vf'; text = $vf } }
        return $rat
    }
    $co = $name + ' im Curve Optimizer um 3 anheben.'
    if ($danach) { $co = $name + ' im Curve Optimizer von ' + $wertText + ' auf ' + $danach + ' anheben.' }
    if ($wertText -eq '0' -or $wertText -match '^\+') { $co = $name + ' läuft schon ohne Absenkung. Hilft ein positiver Wert, ist die Spannung ab Werk zu knapp für den eingestellten Takt.' }
    $rat += ,@{ id = 'co'; text = $co }
    if ($last) { $rat += 'llc' }
    $bereich = Get-ShaperBereich $mhz
    if ($leerlauf) { if ([string]$Cpu.generation -match 'Zen 5') { $rat += ,@{ id = 'shaper'; text = 'Oder nur die Bereiche „Min Frequency“ und „Low Frequency“ anheben. Das gilt dann für alle Kerne.' } }; return $rat }
    if ($bereich) { $rat += ,@{ id = 'shaper'; text = ('Oder nur den Bereich „' + $bereich + '“ anheben, dort lief der Kern mit ' + (Format-Takt $mhz) + '. Das gilt dann für alle Kerne.') } }
    if ($last) { $rat += 'grenzen' } else { $rat += 'boost' }
    return $rat
}

# Fehler in Tests mit großem Speicher aus den 14 Tagen davor, je Lauf und Einheit einer, auch die aus „NGU und D2D“: Trifft es
# immer denselben Kern oder verschiedene? Verschiedene sprechen gegen einen schwachen Kern.
function Get-RamSpur($fehler) {
    $spur = @()
    $gesehen = @{}
    $ab = $null
    $letzte = ConvertFrom-Zeitstempel (@($fehler)[@($fehler).Count - 1].zeit)
    if ($letzte) { $ab = $letzte.AddDays(-14) }
    foreach ($f in @($Script:Fehlschlaege.liste.ToArray())) {
        if ($null -eq $f.kern -or [string]$f.phase -eq 'suche' -or -not (Get-TestProfil $f).ram) { continue }
        $zeit = ConvertFrom-Zeitstempel $f.zeit
        if ($ab -and $zeit -and ($zeit -lt $ab -or $zeit -gt $letzte)) { continue }
        $schluessel = [string]$f.lauf + '|' + $f.kern
        if ($gesehen.ContainsKey($schluessel)) { continue }
        $gesehen[$schluessel] = $true
        $takt = 0
        if ($f.umfeld) { $takt = [int]$f.umfeld.ramTakt }
        $spur += ,@{ kern = [int]$f.kern; lp = $f.lp; zeit = [string]$f.zeit; lauf = [string]$f.lauf; ramTakt = $takt }
    }
    return $spur
}

# Rechenkerne einer Einheit. Eine E-Gruppe hat vier: Kommt der Fehler vom RAM, trifft es sie viermal so oft wie einen P-Kern.
function Get-KerneJeEinheit([int]$i) {
    if ($Cpu.intel) { return @($Cpu.einheiten[$i].kerne).Count }
    return 1
}

# Wie auffällig ist eine Einheit in $liste? Gerechnet wird je Einheit und bei E-Gruppen auch je Kern, denn viermal derselbe von
# 24 Kernen sagt viel mehr als viermal dieselbe Gruppe. $frei: Kerne, die noch zur Auswahl stehen. lp: gesetzt, wenn ein
# einzelner Kern der Gruppe den Ausschlag gibt.
function Get-KernTreffer($liste, [int]$kern, [int]$frei) {
    $liste = @($liste)
    $eigene = @($liste | Where-Object { [int]$_.kern -eq $kern })
    $groesse = Get-KerneJeEinheit $kern
    $faelle = 0
    for ($i = 0; $i -lt [int]$Cpu.einheitenAnzahl; $i++) { $n = Get-KerneJeEinheit $i; $faelle += $n; if ($n -gt 1) { $faelle++ } }
    $x = @{ kern = $kern; lp = $null; treffer = $eigene.Count; von = $liste.Count; zufall = (Get-KernZufall $eigene.Count $liste.Count ($groesse / [double]$frei) $faelle); ramTakt = 0 }
    if ($groesse -gt 1) {
        $je = @{}
        foreach ($s in $eigene) { if ($null -ne $s.lp) { $lp = [string][int]$s.lp; if ($je.ContainsKey($lp)) { $je[$lp]++ } else { $je[$lp] = 1 } } }
        foreach ($lp in @($je.Keys)) {
            $p = Get-KernZufall ([int]$je[$lp]) $liste.Count (1.0 / $frei) $faelle
            if ($p -lt [double]$x.zufall) { $x.zufall = $p; $x.lp = [int]$lp; $x.treffer = [int]$je[$lp] }
        }
    }
    return $x
}

# Kerne, die in Tests mit großem Speicher öfter versagten, als Zufall erklärt: Sie sind selbst schwach, nicht der RAM. Der
# auffälligste kommt heraus, dann beginnt es mit dem Rest von vorn. So geht ein schwacher Kern nicht unter, wenn zugleich der
# RAM instabil ist. Gerechnet wird mit allen Fehlern und mit denen je RAM-Takt: Ist der RAM nur bei einem Takt instabil,
# verdeckt er den Kern beim anderen nicht. Rückgabe: Einheit -> Werte aus Get-KernTreffer
function Get-SchwacheKerne($spur) {
    $schwach = @{}
    $spur = @($spur)
    $kerne = 0
    for ($i = 0; $i -lt [int]$Cpu.einheitenAnzahl; $i++) { $kerne += Get-KerneJeEinheit $i }
    $mengen = @(,@{ ramTakt = 0; liste = $spur })
    $takte = @($spur | ForEach-Object { [int]$_.ramTakt } | Sort-Object -Unique)
    if ($takte.Count -gt 1) { foreach ($takt in $takte) { $mengen += ,@{ ramTakt = $takt; liste = @($spur | Where-Object { [int]$_.ramTakt -eq $takt }) } } }
    foreach ($m in $mengen) {
        $rest = @($m.liste)
        $frei = $kerne
        while ($rest.Count -ge 2 -and $frei -gt 1) {
            $bester = $null
            foreach ($k in @($rest | ForEach-Object { [int]$_.kern } | Sort-Object -Unique)) {
                $x = Get-KernTreffer $rest $k $frei
                if ([int]$x.treffer -ge 2 -and ($null -eq $bester -or [double]$x.zufall -lt [double]$bester.zufall)) { $bester = $x }
            }
            # Mehrere Zählungen, also strenger: Sonst fände sich mit genug Versuchen immer ein auffälliger Kern.
            if ($null -eq $bester -or [double]$bester.zufall * $mengen.Count -ge 0.05) { break }
            $bester.zufall = [double]$bester.zufall * $mengen.Count
            $bester.ramTakt = [int]$m.ramTakt
            $id = [string]$bester.kern
            if (-not $schwach.ContainsKey($id) -or [double]$bester.zufall -lt [double]$schwach[$id].zufall) { $schwach[$id] = $bester }
            $rest = @($rest | Where-Object { [int]$_.kern -ne [int]$bester.kern })
            $frei -= Get-KerneJeEinheit ([int]$bester.kern)
        }
    }
    return $schwach
}

# Nennt der Prozessor als Stelle nicht den Kern, sondern Ring, interne Verbindung, Speichercontroller oder PCI Express, ist der
# gerade geprüfte Kern nicht schuld. Leer, wenn es am Kern liegt oder nichts bekannt ist.
function Get-FehlschlagOrt($f) {
    $andere = @('controller', 'fabric', 'ring', 'pcie')
    if ([string]$f.typ -eq 'WHEA') { if ($andere -contains [string]$f.ort) { return [string]$f.ort }; return '' }
    if ($null -eq $f.bericht) { return '' }
    $orte = @($f.bericht.ort | Where-Object { $_ })
    if ($f.bericht.haengt -or $orte -contains 'kern') { return '' }
    foreach ($o in $andere) { if ($orte -contains $o) { return $o } }
    return ''
}

# Ratschläge zu Spannungen auf dem Weg zum RAM in der Form von Expand-CpuRat
function Expand-WegRat($rat) {
    return @(foreach ($r in @(Expand-DiagnoseRat $rat)) { $r.schritt = $(if ([int]$r.schritt -gt 0) { '+' + [int]$r.schritt + ' mV' } else { '' }); $r })
}

# Die Kernmessung zur Frage „Kern oder Weg zum RAM“. Ohne Fehler sind die Kerne damit nicht freigesprochen: Sie rechnet andere
# Aufgaben, ohne RAM, und an einer Leistungsgrenze mit weniger Takt.
function Get-KernmessungRat([string]$wen) {
    return ('Kernmessung ' + $wen + ' starten: Sie rechnet ohne RAM. Findet sie Fehler, ist es ein Kern. Bleibt sie fehlerfrei, wird der Weg zum RAM wahrscheinlicher. Sicher ist das nicht: Mit schnellem RAM kann derselbe Kern mehr Spannung brauchen als ohne.')
}

# Was sich am Weg zum RAM der Reihe nach tun lässt, solange die genaue Stelle offen ist. $daten: Falsch waren Daten aus dem RAM und
# keine Rechnung, dann zählen zuerst die Spannungen beim Lesen.
function Get-RamWegRat([bool]$kernFrage, [bool]$daten = $false) {
    $rat = @()
    if ($kernFrage) { $rat += @(Expand-CpuRat (Get-KernmessungRat 'mit allen Kernen')) }
    $rat += @(Expand-CpuRat 'Links auf „Weg der Daten“ gehen und dort messen: So zeigt sich, ob Lesen, Schreiben oder Befehle gestört sind.')
    if ((Get-DiagnosePlattform) -eq 'arrowlake') {
        $rat += @(Expand-WegRat $(if ($daten) { @('dram_vddq', 'vdd2', 'vccclk', 'vcciog') } else { @('vccclk', 'vcciog') }))
        $rat += @(Expand-CpuRat 'Zum Eingrenzen NGU und D2D auf den Werkswert stellen oder den RAM-Takt eine Stufe senken und den Lauf wiederholen.')
    } else { $rat += @(Expand-CpuRat 'Zum Eingrenzen den RAM-Takt eine Stufe senken und den Lauf wiederholen.') }
    return $rat
}

# Der RAM-Test fand verfälschte Daten: Geprüft wird dort nur, was aus dem RAM zurückkommt.
function New-DatenStelle($liste) {
    $liste = @($liste)
    $f = $liste[$liste.Count - 1]
    $x = New-CpuStelle 'ram' 'Weg zum RAM'
    $x.zahl = 0
    foreach ($y in $liste) { $x.zahl += [Math]::Max(1, [int]$y.fehler) }
    $x.staerke = 'deutlich'
    $satz = 'Der RAM-Test fand verfälschte Daten'
    if ([int]$f.dauer -gt 0) { $satz += ', nach ' + (Format-Hms ([double]$f.dauer)) }
    $x.text = @(($satz + '.'))
    if ($f.bits) { $x.text = @($x.text) + [string]$f.bits }
    $x.text = @($x.text) + 'Er vergleicht nur, was aus dem RAM zurückkommt. Ein Rechenkern ist deshalb kaum schuld, eher RAM, Speichercontroller oder die Verbindung dorthin.'
    $x.rat = @(Get-RamWegRat $false $true)
    $riegel = $null
    if ($null -ne $f.kanal -and [int]$f.kanal -ge 0) {
        $je = @(0, 0, 0, 0)
        $je[[int]$f.kanal] = 1
        $riegel = Get-RiegelBefund $f.kanalInfo $je (Get-RiegelSpur 'lesen' $f.kanalInfo ([string]$f.zeit) ([string]$f.lauf))
    }
    $mehr = Get-LeitungBefund (Get-LeitungSpur ([string]$f.zeit))
    if ($mehr) { $x.text = @($x.text) + $mehr; $x.rat = @($x.rat[0]) + @(Expand-WegRat (Get-LeitungRat 'lesen' $riegel)) }
    if ($riegel) {
        if (-not (Test-RiegelGenannt $mehr $riegel)) { $x.text = @($x.text) + $riegel.text }
        if ($riegel.sicher -and $riegel.name -and -not $mehr) { $x.rat = @($x.rat) + @(Expand-WegRat @(Get-RiegelTausch $riegel 'Hilft nichts davon')) }
        Add-RiegelTipp $x.rat $riegel
    }
    return $x
}

# y-cruncher selbst stürzte ab, ohne einen Kern zu nennen.
function New-ProgrammStelle($liste) {
    $liste = @($liste)
    $x = New-CpuStelle 'programm' 'Prüfprogramm abgestürzt'
    $x.zahl = $liste.Count
    $x.staerke = 'Verdacht'
    $x.text = @('Das Prüfprogramm stürzte ab, während alle Kerne rechneten. Dafür reicht ein falsches Bit, und das kann von einem Kern oder aus dem RAM kommen.')
    $x.rat = @(Expand-CpuRat (Get-KernmessungRat 'mit allen Kernen'))
    return $x
}

function New-WegStelle([string]$ort, $liste) {
    $liste = @($liste)
    $name = 'PCI Express'
    if ($ort -ne 'pcie') { $name = Get-DiagnoseName $ort }
    $x = New-CpuStelle ('weg-' + $ort) $name
    $zeiten = @{}
    foreach ($f in $liste) { $z = [string]$f.zeit; if ($f.bericht -and $f.bericht.zeit) { $z = [string]$f.bericht.zeit }; $zeiten[$z] = $true }
    $x.zahl = $zeiten.Count
    $x.staerke = 'eindeutig'
    $text = @((Get-FehlerartText $liste), 'Der Prozessor nennt die Stelle selbst, der gerade geprüfte Kern ist damit nicht schuld.')
    $teile = @{}
    foreach ($f in $liste) {
        if ($f.teil -and -not $teile.ContainsKey([string]$f.teil)) { $teile[[string]$f.teil] = $true; $text += ('Gemeldet wurde: ' + [string]$f.teil + '.') }
        if ($f.bericht) { foreach ($s in @($f.bericht.text)) { if ($s -and $text -notcontains [string]$s) { $text += [string]$s } } }
    }
    $rat = @()
    switch ($ort) {
        'ring' {
            if ($Cpu.intel) { $rat = @('ring', 'ringv', 'llc') }
            else { $text += 'Der L3-Cache hängt an der Kernspannung.'; $rat = @(@{ id = 'co'; text = 'Curve Optimizer der Kerne in diesem Chiplet um 3 anheben.' }, 'llc') }
        }
        'pcie' {
            $text += 'Mit dem CPU-Takt hat das meist nichts zu tun.'
            $rat = @('Ist BCLK höher als 100 MHz eingestellt, auf 100 MHz stellen: Daran hängt auch PCI Express.', 'Sonst Grafikkarte, SSD und ein Riser-Kabel neu einstecken oder den Steckplatz im BIOS eine PCIe-Generation niedriger stellen.')
        }
        default { $x.rat = @(Expand-WegRat (Get-DiagnoseRat $ort)) + @(Expand-CpuRat 'Danach links auf „Weg der Daten“ gehen und dort messen, ob die Änderung hilft.') }
    }
    if ($rat.Count -gt 0) { $x.rat = @(Expand-CpuRat $rat) }
    $x.text = $text
    return $x
}

# Der Lauf hielt an der eingestellten Temperaturgrenze an.
function New-WaermeStelle($liste) {
    $liste = @($liste)
    $f = $liste[$liste.Count - 1]
    $x = New-CpuStelle 'waerme' 'Zu heiß'
    $x.zahl = $liste.Count
    $x.staerke = 'eindeutig'
    $wo = 'unter Volllast'
    if ($null -ne $f.kern) { $wo = 'beim Test von ' + (Get-EinheitName ([int]$f.kern)) }
    $grenze = Get-KernGrenztemperatur
    $x.text = @('Der Lauf hielt ' + $wo + ' bei ' + [int][Math]::Round([double]$f.tmax) + ' °C an, deiner Temperaturgrenze. Der Prozessor selbst drosselt bei ' + $grenze + ' °C.')
    if ([double]$f.pmax -gt 0) { $x.text = @($x.text) + ('Der Prozessor verbrauchte dabei bis zu ' + [int][Math]::Round([double]$f.pmax) + ' W.') }
    $x.text = @($x.text) + 'Ein Fehler ist das nicht, aber mit jedem Grad braucht ein Kern etwas mehr Spannung für denselben Takt.'
    $x.rat = @(Expand-CpuRat @('Kühlung prüfen: Sitz des Kühlers, Wärmeleitpaste, Pumpe und Lüfter.', @{ id = 'grenzen'; text = 'Oder die Leistung begrenzen, der Takt unter Volllast fällt dann etwas.' }))
    return $x
}

# Was zuletzt über den RAM bekannt ist: der jüngste RAM-Test, Stresstest unter „NGU und D2D“ oder Lauf der Diagnose aus den letzten
# 14 Tagen, der dazu etwas sagt. Verfälschte Daten zählen immer, ohne Fehler zählt es erst ab 20 Minuten. Der RAM-Takt muss passen:
# Was bei 7200 hält, sagt nichts über 8200. Ist einer der beiden Takte unbekannt, zählt der Test trotzdem. $null, wenn nichts vorliegt.
#   gut, zeit, sekunden, takt; quelle: ram, fabric oder diagnose
function Get-RamBeleg([int]$ramTakt) {
    $l = @()
    foreach ($e in @((Read-Json $Pfade.RamTests).laeufe)) {
        if ($null -eq $e) { continue }
        $art = ''
        if ([string]$e.ergebnis -eq 'fehler' -or [long]$e.fehler -gt 0) { $art = 'schlecht' }
        elseif ([string]$e.ergebnis -eq 'absturz') { $art = 'absturz' }
        elseif (@('bestanden', 'abgebrochen') -contains [string]$e.ergebnis -and [double]$e.sekunden -ge 1200) { $art = 'gut' }
        if ($art) { $l += ,@{ quelle = 'ram'; art = $art; zeit = [string]$e.zeit; sekunden = [double]$e.sekunden; takt = (Get-EinstellungTakt $e.einstellung) } }
    }
    if ($Cpu.intel) {
        foreach ($e in @((Read-Json $Pfade.Fabric).eintraege)) {
            if ($null -eq $e -or $null -eq $e.stabil) { continue }
            $s = $e.stabil
            # Jeder dritte Block ist ein RAM-Test. Die anderen beiden rechnen, ihre Fehler sagen nicht, ob es am RAM lag.
            $lief = [Math]::Floor([int]$s.bestanden / 3) * [int](Get-FabricBloecke)[2].sekunden
            $art = ''
            if ([string]$s.ergebnis -eq 'datenfehler' -or @(@($s.wheaListe) | Where-Object { $_ -and [string]$_.ort -eq 'controller' }).Count -gt 0) { $art = 'schlecht' }
            elseif ([string]$s.ergebnis -eq 'absturz') { $art = 'absturz' }
            elseif ($lief -ge 1200) { $art = 'gut' }
            if ($art) { $l += ,@{ quelle = 'fabric'; art = $art; zeit = [string]$e.zeit; sekunden = $lief; takt = [int]$e.ramTakt } }
        }
    }
    foreach ($e in @(Read-DiagnoseLaeufe)) {
        # Bei der Suche nach der Reserve ist eine Spannung mit Absicht gesenkt. last: Rechenfehler von y-cruncher unter Last, die Stelle
        # ist dann offen.
        if ($e.last -and $e.last.allein -and $e.aenderung) { continue }
        $orte = @(@($e.befund.stellen) | Where-Object { $null -ne $_ -and [int]$_.ereignisse + [int]$_.whea -gt 0 } | ForEach-Object { [string]$_.id })
        $lief = 0.0
        if ($e.stand -and $e.stand.zeit) { $lief = (Get-DiagnoseZeit $e.stand) - (Get-DiagnoseZeit $e.stand 0) - (Get-DiagnoseZeit $e.stand 1) }
        $art = ''
        if (@($orte | Where-Object { @('lesen', 'schreiben', 'befehl', 'zellen', 'controller') -contains $_ }).Count -gt 0) { $art = 'schlecht' }
        elseif ([string]$e.ergebnis -eq 'absturz') { $art = 'absturz' }
        elseif ($orte -notcontains 'last' -and $lief -ge 1200) { $art = 'gut' }
        if ($art) { $l += ,@{ quelle = 'diagnose'; art = $art; zeit = [string]$e.zeit; sekunden = $lief; takt = (Get-EinstellungTakt $e.einstellung) } }
    }
    $ab = [DateTime]::Now.AddDays(-14)
    $sturz = $false
    foreach ($x in @($l | Sort-Object { [string]$_.zeit } -Descending)) {
        $zeit = ConvertFrom-Zeitstempel $x.zeit
        if ($null -eq $zeit -or $zeit -lt $ab) { continue }
        if ($ramTakt -gt 0 -and [int]$x.takt -gt 0 -and [Math]::Abs([int]$x.takt - $ramTakt) -gt 0.01 * $ramTakt) { continue }
        # Nach einem Absturz ist offen, ob der RAM noch in Ordnung ist. Ein Fehler davor zählt weiter.
        if ($x.art -eq 'absturz') { $sturz = $true; continue }
        if ($x.art -eq 'gut' -and $sturz) { return $null }
        return @{ gut = ($x.art -eq 'gut'); quelle = $x.quelle; zeit = $zeit; sekunden = $x.sekunden; takt = [int]$x.takt }
    }
    return $null
}

# RAM-Takt aus der gespeicherten Einstellung eines Tests in MT/s, 0 ohne Angabe
function Get-EinstellungTakt($e) {
    if ($null -eq $e) { return 0 }
    if ($null -ne $e.mts) { return [int]$e.mts }
    if ($null -ne $e.MCLK) { return [int][Math]::Round([double]$e.MCLK * 2) }
    return 0
}

# „Der RAM-Test vom 30.12. mit 8200 MT/s lief 50 min ohne Fehler.“
function Format-RamBeleg($b) {
    $wann = $b.zeit.ToString('dd.MM.', $Script:Invariant)
    if ([int]$b.takt -gt 0) { $wann += ' mit ' + [int]$b.takt + ' MT/s' }
    $was = @{ ram = 'Der RAM-Test vom '; fabric = 'Der Stresstest unter „NGU und D2D“ vom '; diagnose = 'Die Diagnose vom ' }[[string]$b.quelle] + $wann
    if (-not $b.gut) { return ($was + $(if ($b.quelle -eq 'ram') { ' fand Fehler.' } else { ' fand verfälschte Daten auf dem Weg zum RAM.' })) }
    $dauer = Format-Dauer ([double]$b.sekunden)
    if ($b.quelle -eq 'fabric') { return ($was + ' prüfte den RAM ' + $dauer + ' lang ohne Fehler.') }
    if ($b.quelle -eq 'diagnose') { return ($was + ' prüfte den Weg zum RAM ' + $dauer + ' lang ohne Fehler.') }
    return ($was + ' lief ' + $dauer + ' ohne Fehler.')
}

# Beschreibt, was ein Fehler war. $tests: in welchen Tests, aus Get-TestListe.
function Get-FehlerartText($fehler, [string]$tests = '') {
    if (@($fehler).Count -eq 1) {
        $satz = @{ RECHENFEHLER = 'Falsches Ergebnis'; PROZESS = 'Das Prüfprogramm stürzte ab'; LAST = 'Das Prüfprogramm blieb hängen'; WHEA = 'Windows meldete einen Fehler im Prozessor'; ABSTURZ = 'Der PC stürzte ab' }[[string]@($fehler)[0].typ]
        if ($satz -and $tests) {
            if ([string]@($fehler)[0].typ -ne 'RECHENFEHLER') { $satz += ', während ' + ($tests -replace '^einmal (in|im) ', '') + ' lief' }
            else { $satz += ' ' + ($tests -replace '^einmal ', '') }
        }
        if ($satz) { return ($satz + '.') }
        return ''
    }
    $je = @{}
    foreach ($f in @($fehler)) { $t = [string]$f.typ; if ($je.ContainsKey($t)) { $je[$t]++ } else { $je[$t] = 1 } }
    $teile = @()
    if ($je['RECHENFEHLER']) { $teile += ((Format-Mal $je['RECHENFEHLER']) + ' ein falsches Ergebnis') }
    if ($je['PROZESS']) { $teile += ((Format-Mal $je['PROZESS']) + ' stürzte das Prüfprogramm ab') }
    if ($je['LAST']) { $teile += ((Format-Mal $je['LAST']) + ' blieb es hängen') }
    if ($je['WHEA']) { $teile += ((Format-Mal $je['WHEA']) + ' meldete Windows einen Fehler im Prozessor') }
    if ($je['ABSTURZ']) { $teile += ((Format-Mal $je['ABSTURZ']) + ' stürzte der PC ab') }
    $satz = $teile -join ', '
    if ($satz.Length -gt 0) {
        $satz = $satz.Substring(0, 1).ToUpper() + $satz.Substring(1) + '.'
        if ($tests) { $satz += ' Tests: ' + $tests + '.' }
    }
    return $satz
}

# $beleg: was zuletzt über den RAM bekannt ist, aus Get-RamBeleg
function New-KernStelle([int]$kern, $liste, $lauf, $spur, $schwach, $beleg = $null) {
    $liste = @($liste)
    $name = Get-EinheitName $kern
    $letzter = $liste[$liste.Count - 1]
    $x = New-CpuStelle ('kern' + $kern) $name $kern
    $x.zahl = $liste.Count
    # Der Wert gilt nur, wenn dieser Kern selbst geprüft wurde und nicht erst der Bericht über den Absturz ihn nannte.
    $wertText = ''
    if ($null -ne $letzter.kern -and [int]$letzter.kern -eq $kern) { $wertText = [string]$letzter.wertText }
    if ($wertText) { $x.name = $name + ' bei ' + $wertText }
    $x.wertText = $wertText
    $allein = @($liste | Where-Object { [int]$_.zugleich -le 1 })
    $voll = @($liste | Where-Object { [int]$_.zugleich -gt 1 })
    $grenze = Get-KernGrenztemperatur
    $tmax = 0.0; $watt = 0.0; $mhz = 0
    foreach ($f in $liste) { if ([double]$f.tmax -gt $tmax) { $tmax = [double]$f.tmax }; if ([double]$f.pmax -gt $watt) { $watt = [double]$f.pmax }; if ([int]$f.takt -gt 0) { $mhz = [int]$f.takt } }
    $heiss = ($tmax -ge $grenze - 5)
    # Beim Prüfen ist der eingestellte Wert manchmal nicht lesbar, dann steht der gemessene Takt da.
    if (-not $wertText -and $mhz -gt 0 -and $null -ne $letzter.kern -and [int]$letzter.kern -eq $kern) { $x.name = $name + ' bei ' + (Format-Takt $mhz) }
    $leerlauf = (@($liste | Where-Object { $_.nebenbei -or ($null -ne $_.kern -and [int]$_.kern -ne $kern -and [int]$_.zugleich -le 1) }).Count -eq $liste.Count)
    $mitRam = (@($liste | Where-Object { (Get-TestProfil $_).ram }).Count -eq $liste.Count)
    $text = @()
    $text += (Get-FehlerartText $liste (Get-TestListe $liste))

    # Was Prozessor und Windows selbst dazu sagen
    $selbst = $false
    foreach ($f in $liste) {
        if ([string]$f.typ -eq 'WHEA') {
            $selbst = $true
            if ($f.teil -and $text -notcontains ('Betroffen: ' + [string]$f.teil + '.')) { $text += ('Betroffen: ' + [string]$f.teil + '.') }
        }
        if ($null -eq $f.bericht) { continue }
        if (@($f.bericht.einheiten) -contains $kern) { $selbst = $true }
        foreach ($s in @($f.bericht.text)) { if ($s -and $text -notcontains [string]$s) { $text += [string]$s } }
    }

    # Nur Abstürze, zu denen weder Prozessor noch Windows einen Kern nennen
    $nurAbsturz = (-not $selbst -and @($liste | Where-Object { [string]$_.typ -ne 'ABSTURZ' }).Count -eq 0)

    # Hat er denselben Wert allein schon bestanden?
    $alleinGut = $false
    if ($lauf -and $allein.Count -eq 0) {
        foreach ($v in @($lauf.kerne[$kern].verlauf)) { if ($null -ne $v -and $v.ok -and -not $v.wirkungslos -and [string]$v.phase -ne 'volllast' -and [int]$v.wert -eq [int]$letzter.wert) { $alleinGut = $true } }
    }
    $last = $false
    if ($leerlauf) {
        $geprueft = @($liste | Where-Object { $null -ne $_.kern -and [int]$_.kern -ne $kern } | ForEach-Object { Get-EinheitName ([int]$_.kern) } | Select-Object -Unique)
        $satz = 'Geprüft wurde gerade ein anderer Kern'
        if ($geprueft.Count -gt 0) { $satz = 'Geprüft wurde gerade ' + ($geprueft -join ' und ') }
        $text += ($satz + '. ' + $name + ' hatte kaum zu tun: Es fehlt Spannung bei niedrigem Takt oder beim Aufwachen aus dem Ruhezustand.')
    } elseif ($nurAbsturz -and $allein.Count -gt 0) {
        $text += 'Der Kern rechnete dabei allein und ist deshalb am ehesten schuld. Sicher ist das nicht: Auch ein anderer Kern im Leerlauf oder der RAM kann Windows zum Absturz bringen.'
    } elseif ($allein.Count -gt 0) {
        if (@($allein | Where-Object { (Get-TestProfil $_).unklar }).Count -gt 0) { $text += 'Der Kern rechnete dabei allein. Andere Kerne scheiden damit weitgehend aus.' }
        elseif (-not $mitRam) { $text += 'Der Kern rechnete dabei allein, und die Daten passten in seinen Cache. RAM und andere Kerne scheiden damit weitgehend aus: Für diesen Takt reicht die Spannung nicht.' }
        if (@($allein | Where-Object { $_.wechsel }).Count -eq $allein.Count) { $text += 'Alle Tests liefen mit Lastwechseln. Ob die Spannung dauerhaft fehlt oder nur beim Umschalten, zeigt die Kernmessung.' }
    } elseif ($alleinGut) {
        $last = $true
        $satz = 'Allein war der Test mit diesem Wert bestanden, erst mit allen Kernen zugleich nicht. Dann sinkt die Spannung stärker ab, und es wird wärmer'
        if ($tmax -gt 0 -and $watt -gt 0) { $satz += ' (bis ' + [int][Math]::Round($tmax) + ' °C und ' + [int][Math]::Round($watt) + ' W)' }
        $text += ($satz + '.')
    } else {
        $last = $true
        $text += $(if ($liste.Count -gt 1) { 'Die Fehler fielen' } else { 'Der Fehler fiel' }) + ' unter Volllast. Ob der Kern diesen Takt allein hält, ist dabei nicht geprüft.'
    }

    # Hat ihn der Lauf danach schon auf einen Wert gesetzt, den er hält?
    $x.danach = ''
    if ($wertText -and $letzter.danach) { $x.danach = [string]$letzter.danach; $text += ('Mit ' + $x.danach + ' war der Test danach bestanden.') }

    # Mit welcher Spannung versagte er, und mit welcher lief er schon?
    $volt = @($liste | Where-Object { $_.messwerte -and [int]$_.messwerte.vid -gt 0 } | ForEach-Object { [int]$_.messwerte.vid } | Sort-Object -Unique)
    if ($volt.Count -gt 0 -and -not $leerlauf) {
        $satz = 'Beim Fehler lag die Kernspannung unter Last bei ' + (@($volt | ForEach-Object { ($_ / 1000.0).ToString('0.000', $Script:Deutsch) }) -join ', ') + ' V.'
        $ram = 0
        if ($letzter.umfeld) { $ram = [int]$letzter.umfeld.ramTakt }
        foreach ($g in @(Get-KernGrenzen)) { if ([int]$g.kern -eq $kern -and [int]$g.ram -eq $ram -and [int]$g.ab -gt 0 -and [int]$g.hoch -ge $volt[$volt.Count - 1]) { $satz += ' Mit ' + (Format-Volt ($g.ab / 1000.0)) + ' lief er bei x' + [int]$g.takt + ' schon ' + (Format-Dauer ([double]$g.lief)) + ' ohne Fehler.'; break } }
        $text += $satz
    }

    # Tests mit großem Speicher: Kern oder Weg zum RAM?
    $x.zweifel = $false
    $wiederholt = $false
    # Nennt der Prozessor selbst den Kern, ist das geklärt, außer der Kern wartete gerade auf Daten.
    $wartet = (@($liste | Where-Object { $_.bericht -and @($_.bericht.ort) -contains 'warten' }).Count -gt 0)
    if ($mitRam -and (-not $selbst -or $wartet)) {
        $treffer = $null
        if ($schwach -and $schwach.ContainsKey([string]$kern)) { $treffer = $schwach[[string]$kern]; $wiederholt = $true }
        else {
            # $spur sind hier nur noch die Fehler mit demselben RAM-Takt, ohne die der erwiesen schwachen Kerne.
            $kerne = 0
            for ($i = 0; $i -lt [int]$Cpu.einheitenAnzahl; $i++) { if (-not $schwach -or -not $schwach.ContainsKey([string]$i)) { $kerne += Get-KerneJeEinheit $i } }
            $treffer = Get-KernTreffer $spur $kern $kerne
        }
        if ([int]$treffer.treffer -ge 2) {
            $satz = 'In den letzten 14 Tagen traf es in Tests mit großem Speicher ' + (Format-Mal $treffer.treffer) + ' ' + $name
            if ($null -ne $treffer.lp) { $satz += ', immer LP ' + [int]$treffer.lp }
            if ([int]$treffer.ramTakt -gt 0) { $satz += ', bei ' + (Format-Umfeld @{ ramTakt = $treffer.ramTakt }) }
            $satz += ' (von ' + [int]$treffer.von + ' Fehlern). Zufällig käme das in ' + (Format-Zufall ([double]$treffer.zufall)) + ' der Fälle vor'
            if ($wiederholt) { $text += ($satz + ', das spricht für diesen Kern und gegen den RAM.') }
            else { $x.zweifel = $true; $text += ($satz + '. Das kann noch Zufall sein: Ob dieser Kern oder der RAM schuld ist, ist offen.') }
        } else {
            $x.zweifel = $true
            $text += 'Der Test rechnet mit großem Speicher und fordert auch den Weg zum RAM. Ein einzelner Fehler verrät nicht, ob dieser Kern oder der RAM schuld ist.'
        }
        if ($x.zweifel) {
            if ($beleg -and $beleg.gut) { $text += ((Format-RamBeleg $beleg) + ' Das macht den Kern etwas wahrscheinlicher, spricht den RAM aber nicht frei: y-cruncher findet auch Fehler, die ein RAM-Test übersieht.') }
        }
    }

    if ($x.zweifel) { $x.staerke = 'erster Hinweis' }
    elseif ($selbst) { $x.staerke = 'eindeutig' }
    elseif ($nurAbsturz) { $x.staerke = $(if ($liste.Count -ge 2) { 'wahrscheinlich' } else { 'Verdacht' }) }
    elseif ($liste.Count -ge 2 -or $wiederholt) { $x.staerke = 'deutlich' }
    else { $x.staerke = 'wahrscheinlich' }
    $x.last = $last
    $x.leerlauf = $leerlauf
    $x.nurAbsturz = $nurAbsturz
    $x.text = $text
    $rat = @(Get-KernRat $kern $wertText $last $heiss $mhz $tmax $leerlauf)
    if ($x.danach) {
        # Der sichere Wert steht schon fest. Mehr Spannung braucht nur, wer den alten zurückwill.
        $statt = 'co'
        if ($Cpu.intel) { $statt = 'takt' }
        $rat = @(@('Es bei ' + $x.danach + ' lassen, dieser Wert hat bestanden. Wer ' + $wertText + ' zurückwill, geht der Reihe nach vor:') + @($rat | Where-Object { $_ -isnot [hashtable] -or [string]$_.id -ne $statt }))
    }
    if ($x.zweifel) {
        $wen = 'für ' + $name
        if ($last) { $wen = 'mit allen Kernen' }
        $rat = @(Get-KernmessungRat $wen) + $rat
    }
    $x.rat = @(Expand-CpuRat $rat)
    return $x
}

function New-AbsturzStelle($f) {
    $b = $f.bericht
    $art = 'ohnespur'
    if ($b) { $art = [string]$b.art }
    $namen = @{ kernhaengt = 'Ein Kern hing fest'; maschinenfehler = 'Fehler im Prozessor'; waerme = 'Zu heiß'; strom = 'Versorgung ausgefallen'; daten = 'Falsche Daten im System'; eingefroren = 'PC eingefroren'; ohnespur = 'Neustart ohne Spur' }
    $x = New-CpuStelle ('absturz-' + $art) ([string]$namen[$art])
    $x.zahl = 1
    $x.staerke = 'Verdacht'
    if ($b) { $x.text = @($b.text) } else { $x.text = @(([string]$f.grund).TrimEnd('.') + '.') }
    $wann = 'während des Tests'
    if ([int]$f.zugleich -gt 1) { $wann = 'unter Volllast' }
    $rat = @()
    switch ($art) {
        'waerme' { $x.staerke = 'eindeutig'; $rat = @(@{ id = 'grenzen'; text = 'Leistung begrenzen und die Kühlung prüfen: Sitz des Kühlers, Wärmeleitpaste, Pumpe, Lüfter.' }, 'llc') }
        'strom' { $x.staerke = 'eindeutig'; $rat = @('Die 8-poligen CPU-Stecker am Board prüfen und beide anschließen. Bleibt es dabei, das Netzteil tauschen.', @{ id = 'grenzen'; text = 'Leistung begrenzen, um das zu bestätigen.' }) }
        'daten' {
            $x.text = @($x.text) + 'Falsche Daten können von einem schwachen Kern oder vom RAM kommen. Der Bluescreen allein verrät es nicht.'
            $rat = @('Kernmessung mit allen Kernen starten. Findet sie nichts, den RAM-Test laufen lassen.')
        }
        default {
            $x.text = @($x.text) + ('Es passierte ' + $wann + '. Welcher Kern es war, ist nicht zu erkennen.')
            $rat = @('Kernmessung mit allen Kernen starten. Sie merkt sich vor jedem Schritt Kern und Abschnitt und findet nach einem Absturz die Stelle wieder.')
            if ([int]$f.zugleich -gt 1) {
                if ($art -eq 'ohnespur') { $rat += 'Ging der PC schlagartig aus, die 8-poligen CPU-Stecker am Board und das Netzteil prüfen.' }
                $rat += 'llc'; $rat += 'grenzen'
            }
        }
    }
    $x.rat = @(Expand-CpuRat $rat)
    return $x
}

# Verschiedene Kerne in Tests mit großem Speicher: Es liegt am gemeinsamen Weg zum RAM. $rest: die Fehler, um die es geht.
function New-RamStelle($rest) {
    $rest = @($rest)
    $einheiten = @($rest | ForEach-Object { [int]$_.kern } | Sort-Object -Unique)
    $x = New-CpuStelle 'ram' 'Weg zum RAM'
    $x.zahl = $rest.Count
    $x.staerke = 'wahrscheinlich'
    if ($einheiten.Count -ge 3) { $x.staerke = 'deutlich' }
    $wo = @(foreach ($s in $rest) { $z = ConvertFrom-Zeitstempel $s.zeit; $d = ''; if ($z) { $d = ' (' + $z.ToString('dd.MM.', $Script:Invariant) + ')' }; (Get-EinheitName ([int]$s.kern)) + $d })
    if ($wo.Count -gt 8) { $wo = @($wo[($wo.Count - 8)..($wo.Count - 1)]) }
    $mit = ''
    if ([int]$rest[0].ramTakt -gt 0) { $mit = ' bei ' + (Format-Umfeld @{ ramTakt = $rest[0].ramTakt }) }
    $x.text = @(
        ('Tests mit großem Speicher trafen' + $mit + ' verschiedene Einheiten: ' + ($wo -join ', ') + '.')
        'Ein schwacher Kern fiele immer wieder selbst aus. Wechselt der Kern, ist das gestört, was alle gemeinsam benutzen: RAM, Speichercontroller oder die interne Verbindung.'
    )
    $x.rat = @(Get-RamWegRat $true)
    return $x
}

# Wertet alle Fehlschläge eines Laufs aus. $null, wenn er keine hat.
function Get-LaufBefund([string]$laufId) {
    $alle = @($Script:Fehlschlaege.liste.ToArray())
    $fehler = @($alle | Where-Object { [string]$_.lauf -eq $laufId })
    if ($fehler.Count -eq 0) { return $null }
    $lauf = $null
    if ($Script:Lauf -and [string]$Script:Lauf.id -eq $laufId) { $lauf = $Script:Lauf }
    $suche = @($fehler | Where-Object { [string]$_.phase -eq 'suche' -and [string]$_.typ -ne 'WAERME' })
    $echt = @($fehler | Where-Object { [string]$_.phase -ne 'suche' -or [string]$_.typ -eq 'WAERME' })
    $stellen = @()
    $hinweise = @()

    # Fehler den Kernen zuordnen. Nennt der Prozessor nach einem Absturz selbst einen Kern, gilt der und nicht der geprüfte.
    $je = @{}
    $ohne = @()
    $wege = @{}
    $warm = @()
    $daten = @()
    $programm = @()
    foreach ($f in $echt) {
        if ([string]$f.typ -eq 'WAERME') { $warm += ,$f; continue }
        if ([string]$f.typ -eq 'DATEN') { $daten += ,$f; continue }
        $ort = Get-FehlschlagOrt $f
        if ($ort) { if (-not $wege.ContainsKey($ort)) { $wege[$ort] = @() }; $wege[$ort] = @($wege[$ort]) + ,$f; continue }
        # Nur Hitze oder Netzteil: Das liegt nicht am Kern, der gerade geprüft wurde.
        if ([string]$f.typ -eq 'ABSTURZ' -and $f.bericht -and @('waerme', 'strom') -contains [string]$f.bericht.art) { $ohne += ,$f; continue }
        $kerne = @()
        if ($null -ne $f.kern) { $kerne = @([int]$f.kern) }
        if ($f.bericht) {
            # Nennt der Bericht mehrere Kerne, steht je Kern ein eigener Fehlschlag da.
            $genannt = @($f.bericht.einheiten | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
            if ($genannt.Count -gt 0 -and ($kerne.Count -eq 0 -or $genannt -notcontains $kerne[0])) { $kerne = $genannt }
        }
        if ($kerne.Count -eq 0) { if ([string]$f.typ -eq 'PROZESS') { $programm += ,$f } else { $ohne += ,$f }; continue }
        foreach ($k in $kerne) { if (-not $je.ContainsKey([string]$k)) { $je[[string]$k] = @() }; $je[[string]$k] = @($je[[string]$k]) + ,$f }
    }

    # Tests mit großem Speicher: zuerst die Kerne, die auffallend oft versagen, dann der Rest mit demselben RAM-Takt.
    $rest = @()
    $restKerne = @()
    $ramKerne = @()
    $schwach = @{}
    $spur = @()
    $hier = 0
    if ($daten.Count -gt 0 -or @($echt | Where-Object { $null -ne $_.kern -and (Get-TestProfil $_).ram }).Count -gt 0) {
        $spur = @(Get-RamSpur $echt)
        $schwach = Get-SchwacheKerne $spur
        foreach ($f in $echt) { if ($f.umfeld -and [int]$f.umfeld.ramTakt -gt 0) { $hier = [int]$f.umfeld.ramTakt } }
        $rest = @($spur | Where-Object { [int]$_.ramTakt -eq $hier -and -not $schwach.ContainsKey([string]$_.kern) })
        $restKerne = @($rest | ForEach-Object { [int]$_.kern } | Sort-Object -Unique)
        # Nur mit großem Speicher aufgefallen, nicht vom Prozessor selbst genannt und nicht erwiesen schwach
        $ramKerne = @(foreach ($k in @($je.Keys)) { if (-not $schwach.ContainsKey([string]$k) -and @($je[$k] | Where-Object { -not (Get-TestProfil $_).ram -or [string]$_.typ -eq 'WHEA' -or ($_.bericht -and @($_.bericht.einheiten) -contains [int]$k) }).Count -eq 0) { [int]$k } })
    }
    $ramBefund = $false
    if ($ramKerne.Count -gt 0 -and $restKerne.Count -ge 2) {
        $stellen += ,(New-RamStelle $rest)
        $ramBefund = $true
        foreach ($k in $ramKerne) { $je.Remove([string]$k) }
    }

    # Was über den RAM bekannt ist, gilt für den ganzen Befund. Sonst stünde bei einem Kern „RAM in Ordnung“ und darunter „RAM fand Fehler“.
    $ramTakt = 0
    foreach ($f in $fehler) { if ($f.umfeld -and [int]$f.umfeld.ramTakt -gt 0) { $ramTakt = [int]$f.umfeld.ramTakt } }
    $beleg = Get-RamBeleg $ramTakt

    # Versagt etwa die Hälfte aller geprüften Einheiten schon allein, liegt es nicht an einzelnen.
    $reihe = @($je.Keys | Sort-Object { @($je[$_]).Count } -Descending)
    $kerne = @(foreach ($k in $reihe) { New-KernStelle ([int]$k) $je[$k] $lauf $rest $schwach $beleg })
    $geprueft = [int]$Cpu.einheitenAnzahl
    if ($lauf) { $geprueft = @($lauf.kerne | Where-Object { $_.aktiv }).Count }
    if ($kerne.Count -ge 3 -and $kerne.Count -ge 0.4 * $geprueft) {
        $x = New-CpuStelle 'viele' 'Mehrere Kerne zugleich'
        $x.zahl = $kerne.Count
        $x.staerke = 'deutlich'
        $x.text = @('Es versagten ' + $kerne.Count + ' von ' + $geprueft + ' geprüften Einheiten: ' + (@($kerne | ForEach-Object { Get-EinheitName ([int]$_.kern) }) -join ', ') + '. So viele schwache Kerne auf einmal sind unwahrscheinlich, eher ist die Einstellung für alle zu knapp.')
        $rat = @()
        $womit = '.'
        if (Test-TaktSetzbar) { $womit = ', in CoreStep mit dem „Spannungsaufschlag“.' }
        if ($Cpu.intel) { $rat = @(@{ id = 'vf'; text = ('Die Spannung für alle Kerne anheben' + $womit) }, 'llc', @{ id = 'takt'; text = 'Oder alle Kerne eine Stufe senken.' }) }
        else { $rat = @(@{ id = 'co'; text = 'Den Curve Optimizer für alle Kerne um 5 anheben.'; schritt = '+5' }, 'llc', 'boost') }
        $x.rat = @(Expand-CpuRat $rat)
        $stellen += ,$x
        # Die einzelnen stehen darunter, der Rat gilt aber für alle.
        foreach ($s in $kerne) { $s.text = @(@($s.text)[0]); $s.rat = @() }
    }
    foreach ($s in $kerne) { $stellen += ,$s }
    if ($daten.Count -gt 0) { $stellen += ,(New-DatenStelle $daten); $ramBefund = $true }
    foreach ($o in @('controller', 'fabric', 'ring', 'pcie')) { if ($wege.ContainsKey($o)) { $stellen += ,(New-WegStelle $o $wege[$o]) } }
    foreach ($f in $ohne) { $stellen += ,(New-AbsturzStelle $f) }
    if ($programm.Count -gt 0) { $stellen += ,(New-ProgrammStelle $programm) }
    if ($warm.Count -gt 0) { $stellen += ,(New-WaermeStelle $warm) }

    # Fehler beim Ausloten sind gewollt: Sie zeigen, wo die Grenze liegt.
    $grenzen = @()
    if ($suche.Count -gt 0) {
        $jeSuche = @{}
        foreach ($f in $suche) { if ($null -ne $f.kern) { $jeSuche[[string][int]$f.kern] = $f } }
        foreach ($k in @($jeSuche.Keys | Sort-Object { [int]$_ })) {
            $f = $jeSuche[$k]
            $grenzen += ,@{ kern = [int]$k; name = (Get-EinheitName ([int]$k)); bei = [string]$f.wertText; art = (Get-FehlerartText @($f)).TrimEnd('.'); test = [string](Get-TestProfil $f).name; takt = [int]$f.takt; tmax = [double]$f.tmax }
        }
    }

    $erster = @($fehler)[0]
    $letzter = @($fehler)[$fehler.Count - 1]
    $satz = Get-LaufSatz $stellen $grenzen
    $eigene = @(@($stellen | Where-Object { $null -ne $_.kern } | ForEach-Object { [int]$_.kern }) | Sort-Object -Unique)

    # Aus früheren Läufen: ein schwacher Kern neben dem RAM-Problem und umgekehrt. Was seitdem lange genug fehlerfrei lief, ist erledigt.
    foreach ($k in @($schwach.Keys | Sort-Object { [int]$_ })) {
        if ($eigene -contains [int]$k) { continue }
        $liste = @($alle | Where-Object { $null -ne $_.kern -and [int]$_.kern -eq [int]$k -and [string]$_.phase -ne 'suche' -and (Get-TestProfil $_).ram })
        if ($liste.Count -eq 0) { continue }
        $x = New-KernStelle ([int]$k) $liste $null $rest $schwach $beleg
        $seit = Get-BestandenSeit ([string]$liste[$liste.Count - 1].zeit) $schwach[$k]
        if ($seit) { $hinweise += ((Get-EinheitName ([int]$k)) + ' fiel früher auffallend oft aus, lief seitdem aber ' + $seit + ' ohne Fehler. Das ist wohl behoben.'); continue }
        $x.frueher = $true
        $stellen += ,$x
        $eigene += [int]$k
        $satz += ', dazu ist ' + (Get-EinheitName ([int]$k)) + ' selbst schwach'
    }
    # Jeder RAM-Takt für sich, sonst träfe ein Problem bei 8200 auch den Lauf mit 7200.
    foreach ($takt in @($spur | ForEach-Object { [int]$_.ramTakt } | Sort-Object -Unique -Descending)) {
        if ($ramBefund -and $takt -eq $hier) { continue }
        $andere = @($spur | Where-Object { [int]$_.ramTakt -eq $takt -and -not $schwach.ContainsKey([string]$_.kern) })
        if (@($andere | ForEach-Object { [int]$_.kern } | Sort-Object -Unique).Count -lt 3) { continue }
        $bei = ''
        if ($takt -gt 0) { $bei = ' bei ' + (Format-Umfeld @{ ramTakt = $takt }) }
        $seit = Get-BestandenSeit ([string]$andere[$andere.Count - 1].zeit) @{ kern = $null; ramTakt = $takt; treffer = $andere.Count }
        if ($seit) { $hinweise += ('Früher versagten' + $bei + ' in Tests mit großem Speicher verschiedene Kerne, seitdem lief es ' + $seit + ' ohne Fehler. Der Weg zum RAM ist damit wohl in Ordnung.'); continue }
        $x = New-RamStelle $andere
        $x.frueher = $true
        $stellen += ,$x
        $satz += ', dazu fällt' + $bei + ' der Weg zum RAM auf'
    }

    if ($beleg -and -not $beleg.gut -and $kerne.Count -gt 0) { $hinweise += ((Format-RamBeleg $beleg) + ' Instabiler RAM kann auch Fehler auslösen, die wie ein schwacher Kern aussehen. Zuerst den RAM stabil machen.') }
    # Lief danach etwas ohne Fehler durch, ist der Befund womöglich überholt.
    $danach = Get-BestandenDanach ([string]$letzter.zeit)
    if ($danach) { $hinweise += ('Danach lief es ' + $danach + ' ohne Fehler. Wurde inzwischen etwas geändert, ist dieser Befund überholt.') }
    $b = @{ lauf = $laufId; modus = [string]$letzter.modus; beginn = [string]$erster.zeit; zeit = [string]$letzter.zeit; quelle = [string]$letzter.quelle; anzahl = $echt.Count; stellen = $stellen; grenzen = $grenzen; hinweise = $hinweise; satz = $satz }
    $b.umfeld = Format-Umfeld $letzter.umfeld
    $b.training = Get-LaufTraining $laufId
    $b.kerne = @($eigene | Sort-Object -Unique)
    return $b
}

# „P-Kern 3, P-Kern 5 und E-Gruppe 1“, ab vier „P-Kern 3 und 3 weitere“
function Format-Namen($namen) {
    $n = @($namen)
    if ($n.Count -eq 1) { return [string]$n[0] }
    if ($n.Count -gt 3) { return ([string]$n[0] + ' und ' + ($n.Count - 1) + ' weitere') }
    return ((@($n[0..($n.Count - 2)]) -join ', ') + ' und ' + [string]$n[$n.Count - 1])
}

function Get-LaufSatz($stellen, $grenzen) {
    $l = @($stellen)
    if ($l.Count -eq 0) { if (@($grenzen).Count -gt 0) { return 'Nur die Grenzen gefunden, kein Fehler danach' }; return 'Kein Fehler' }
    $x = $l[0]
    if ($null -ne $x.kern) {
        $name = Get-EinheitName ([int]$x.kern)
        $namen = @($l | Where-Object { $null -ne $_.kern } | ForEach-Object { Get-EinheitName ([int]$_.kern) })
        if ($namen.Count -gt 1) {
            $name = Format-Namen $namen
            if (@($l | Where-Object { $null -ne $_.kern -and -not $_.danach }).Count -eq 0) { return ($name + ' haben erst mit ' + $(if ($Cpu.intel) { 'weniger Takt' } else { 'höherem Curve Optimizer' }) + ' bestanden') }
            if ($x.last) { return ($name + ' versagen unter Volllast') }
            return ($name + ' haben für ihren Takt zu wenig Spannung')
        }
        if ($x.leerlauf) { return ($name + ' versagt bei niedrigem Takt') }
        if ($x.nurAbsturz -and -not $x.last -and -not $x.danach) { return ('Absturz, während ' + $name + ' allein rechnete') }
        if ($x.zweifel) { return ($name + ' oder der Weg zum RAM') }
        if ($x.danach) { return ($x.name.Replace(' bei ', ' hält ') + ' nicht, ' + $x.danach + ' schon') }
        if ($x.last) { return ($name + ' versagt unter Volllast') }
        $bei = ($x.name -split ' bei ')[1]
        if (-not $bei) { return ($name + ' hat zu wenig Spannung für den Takt') }
        if ($Cpu.intel) { return ($name + ' hat für ' + $bei + ' zu wenig Spannung') }
        return ($name + ' hat mit ' + $bei + ' zu wenig Spannung')
    }
    switch ([string]$x.id) {
        'ram' { return 'Eher der Weg zum RAM als ein Kern' }
        'viele' { return 'Die Einstellung ist für fast alle Kerne zu knapp' }
        'programm' { return 'Das Prüfprogramm stürzte ab, die Stelle ist offen' }
        'weg-controller' { return 'Der Speichercontroller meldete Fehler, nicht die Kerne' }
        'weg-fabric' { return 'Fehler in der internen Verbindung, nicht in den Kernen' }
        'weg-ring' { if ($Cpu.intel) { return 'Fehler im Ring oder L3-Cache' }; return 'Fehler im L3-Cache' }
        'weg-pcie' { return 'Der Fehler kam über PCI Express, nicht von den Kernen' }
        'waerme' { return 'Der Lauf hielt an deiner Temperaturgrenze an' }
        'absturz-waerme' { return 'Der PC schaltete wegen Hitze ab' }
        'absturz-strom' { return 'Die Stromversorgung brach ein' }
        'absturz-daten' { return 'Absturz durch falsche Daten' }
        'absturz-kernhaengt' { return 'Ein Kern hing fest' }
        'absturz-maschinenfehler' { return 'Der Prozessor meldete einen Fehler' }
        'absturz-eingefroren' { return 'Der PC fror ein' }
    }
    return 'Neustart ohne erkennbare Ursache'
}

# ---------------------------------------------------------------- Kernmessung

function Get-KernStufe($wert) {
    switch ([string]$wert) {
        'gruendlich' { return @{ stufe = 'gruendlich'; runden = 10; minuten = 120 } }
        'lang'       { return @{ stufe = 'lang'; runden = 20; minuten = 240 } }
    }
    return @{ stufe = 'kurz'; runden = 3; minuten = 30 }
}

# Werte, mit denen gerade gerechnet wird, soweit sie lesbar sind: bei Intel der Takt je Einheit und der Aufschlag aus CoreStep,
# bei AMD Curve Optimizer und Boost-Grenze. Damit erkennt die Gegenprobe selbst, was geändert wurde. Ohne $lesen gilt der Stand
# der letzten Abfrage.
function Get-KernWerte([bool]$lesen = $true) {
    $w = @{ einheiten = @(); aufschlag = $null; fmax = $null; gemessen = $false }
    if ($Cpu.intel) {
        if ($lesen) { try { Update-TaktCache } catch { } }
        $takt = $null
        if ($Script:TaktCache -and $null -ne $Script:TaktCache.takt) { $takt = $Script:TaktCache.takt }
        elseif ($Script:Intel.hoechst) { $takt = $Script:Intel.hoechst.takt; $w.gemessen = $true }
        if ($null -ne $takt) { $w.einheiten = @(foreach ($t in @($takt)) { [int]$t }) }
        try { $mv = Get-AufschlagMv; if ($null -ne $mv) { $w.aufschlag = [int]$mv } } catch { }
    } else {
        if ($lesen) { try { Update-CoCache } catch { } }
        if ($Script:CoCache -and $null -ne $Script:CoCache.werte) { $w.einheiten = @(foreach ($c in @($Script:CoCache.werte)) { [int]$c }) }
        if ($Script:Pbo -and [int]$Script:Pbo.fmax -gt 0) { $w.fmax = [int]$Script:Pbo.fmax }
    }
    return $w
}

function Format-KernWert($werte, [int]$i) {
    if ($null -eq $werte -or @($werte.einheiten).Count -le $i) { return '' }
    if ($Cpu.intel) { return ('x' + [int]@($werte.einheiten)[$i]) }
    return (Format-Co ([int]@($werte.einheiten)[$i]))
}

# Was sich zwischen zwei Messungen geändert hat: gelesene Werte und dazu, was der Nutzer im BIOS geändert hat.
# richtung: sicherer (mehr Spannung oder weniger Takt), schaerfer, gemischt oder leer.
function Get-KernAenderung($alt, $neu, [string]$bios, [string]$text) {
    $teile = @()
    $sicherer = $false; $schaerfer = $false
    $a = @{ teile = @(); bios = $bios; text = $text; richtung = ''; spannung = $false; takt = $false; erkannt = $false }
    if ($alt -and $neu) {
        # Ein gemessener höchster Takt schwankt von selbst: Er wird genannt, sagt aber nichts über eine Absicht.
        $gemessen = ($alt.gemessen -or $neu.gemessen)
        $n = [Math]::Min(@($alt.einheiten).Count, @($neu.einheiten).Count)
        $gruppen = @{}
        for ($i = 0; $i -lt $n; $i++) {
            $x = [int]@($alt.einheiten)[$i]; $y = [int]@($neu.einheiten)[$i]
            if ($x -eq $y) { continue }
            $satz = (Format-KernWert $alt $i) + ' auf ' + (Format-KernWert $neu $i)
            if (-not $gruppen.ContainsKey($satz)) { $gruppen[$satz] = @() }
            $gruppen[$satz] = @($gruppen[$satz]) + (Get-EinheitName $i)
            if ($gemessen) { continue }
            if ($Cpu.intel) { $a.takt = $true; if ($y -lt $x) { $sicherer = $true } else { $schaerfer = $true } }
            else { $a.spannung = $true; if ($y -gt $x) { $sicherer = $true } else { $schaerfer = $true } }
        }
        foreach ($satz in @($gruppen.Keys)) {
            $wer = @($gruppen[$satz])
            $namen = $wer -join ', '
            if ($wer.Count -eq $n -and $n -gt 1) { $namen = 'alle Einheiten' } elseif ($wer.Count -gt 4) { $namen = [string]$wer.Count + ' Einheiten' }
            if ($gemessen) { $namen = 'gemessener Takt von ' + $namen }
            $teile += ($namen + ' ' + $satz)
        }
        if ($null -ne $alt.aufschlag -and $null -ne $neu.aufschlag -and [int]$alt.aufschlag -ne [int]$neu.aufschlag) {
            $teile += ('Spannungsaufschlag +' + [int]$alt.aufschlag + ' auf +' + [int]$neu.aufschlag + ' mV')
            $a.spannung = $true
            if ([int]$neu.aufschlag -gt [int]$alt.aufschlag) { $sicherer = $true } else { $schaerfer = $true }
        }
        if ($null -ne $alt.fmax -and $null -ne $neu.fmax -and [int]$alt.fmax -ne [int]$neu.fmax) {
            $teile += ('Boost-Grenze ' + [int]$alt.fmax + ' auf ' + [int]$neu.fmax + ' MHz')
            $a.takt = $true
            if ([int]$neu.fmax -lt [int]$alt.fmax) { $sicherer = $true } else { $schaerfer = $true }
        }
    }
    $a.erkannt = ($teile.Count -gt 0)
    if ($bios) {
        $name = 'Anderes'
        foreach ($h in @(Get-CpuHebel)) { if ([string]$h.id -eq $bios) { $name = [string]$h.name } }
        if ($bios -eq 'kuehlung') { $name = 'Kühlung' }
        if ($text) { $name += ': ' + $text }
        $teile += $name
    }
    $a.teile = $teile
    if ($sicherer -and $schaerfer) { $a.richtung = 'gemischt' } elseif ($sicherer) { $a.richtung = 'sicherer' } elseif ($schaerfer) { $a.richtung = 'schaerfer' }
    return $a
}

function Format-KernAenderung($a) {
    if ($null -eq $a) { return '' }
    if (@($a.teile).Count -eq 0) { return 'nichts geändert, nur wiederholt' }
    return (@($a.teile) -join ', ')
}

# Zählt je Einheit zusammen: 16 Plätze, 0 bis 7 allein, 8 bis 15 unter Volllast. Zeit in Sekunden je Kern; zwei Threads
# desselben Kerns laufen gleichzeitig und zählen deshalb nicht doppelt. Eine Zeile des Prüfprogramms je logischem Prozessor:
# Nummer; Sekunden; Takt; Fehler; Arten.
function Get-KernZaehler($stand) {
    $je = @{}
    if ($null -eq $stand) { return $je }
    $zeiten = @{}
    foreach ($c in @($stand.cpus)) {
        $spalten = ([string]$c).Split(';')
        if ($spalten.Count -ne 5) { continue }
        $lp = [int]$spalten[0]
        $sekunden = $spalten[1].Split(' '); $takte = $spalten[2].Split(' '); $zahlen = $spalten[3].Split(' '); $arten = $spalten[4].Split(' ')
        $i = Get-DiagnoseEinheit $lp
        if ($i -lt 0) { continue }
        $k = [string]$i
        if (-not $je.ContainsKey($k)) { $je[$k] = @{ kern = $i; n = [int[]]::new(16); zeit = [double[]]::new(16); takt = [double[]]::new(16); gewicht = [double[]]::new(16); arten = [int[]]::new(4); summe = 0; lps = @{} } }
        $e = $je[$k]
        $teil = 0
        if ($Cpu.intel) { $kerne = @($Cpu.einheiten[$i].kerne); for ($t = 0; $t -lt $kerne.Count; $t++) { if (@($kerne[$t].lps) -contains $lp) { $teil = $t } } }
        for ($p = 0; $p -lt 16; $p++) {
            $zahl = [int]$zahlen[$p]
            if ($zahl -gt 0) {
                $e.n[$p] = [int]$e.n[$p] + $zahl
                $e.summe = [int]$e.summe + $zahl
                if ($e.lps.ContainsKey([string]$lp)) { $e.lps[[string]$lp] = [int]$e.lps[[string]$lp] + $zahl } else { $e.lps[[string]$lp] = $zahl }
            }
            $z = [double]::Parse($sekunden[$p], $Script:Invariant)
            if ($z -le 0) { continue }
            $mhz = [double]$takte[$p]
            if ($mhz -gt 0) { $e.takt[$p] = [double]$e.takt[$p] + $mhz * $z; $e.gewicht[$p] = [double]$e.gewicht[$p] + $z }
            $platz = $k + '|' + $teil + '|' + $p
            $bisher = 0.0
            if ($zeiten.ContainsKey($platz)) { $bisher = [double]$zeiten[$platz] }
            if ($z -gt $bisher) { $e.zeit[$p] = [double]$e.zeit[$p] + $z - $bisher; $zeiten[$platz] = $z }
        }
        for ($a = 0; $a -lt 4; $a++) { $e.arten[$a] = [int]$e.arten[$a] + [int]$arten[$a] }
    }
    return $je
}

# Summe der Plätze $von bis $bis
function Get-KernSumme($werte, [int]$von, [int]$bis) {
    $s = 0.0
    for ($i = $von; $i -le $bis; $i++) { $s += [double]$werte[$i] }
    return $s
}

function Get-KernTakt($e, [int]$last) {
    $g = Get-KernSumme $e.gewicht ($last * 8) ($last * 8 + 7)
    if ($g -le 0) { return 0 }
    return [int][Math]::Round((Get-KernSumme $e.takt ($last * 8) ($last * 8 + 7)) / $g)
}

# Wie lange liefen die Kerne unter Volllast mit vollem Takt? An einer Grenze für Leistung, Strom oder Temperatur senkt der Prozessor
# den Takt. Was erst mit vollem Takt versagt, fällt dort nicht auf. Voll heißt: höchstens 1,5 % unter dem höchsten Takt, den P- und
# E-Kerne in einem der acht Teile im Mittel hielten. Nur bei Intel, denn ein Ryzen regelt seinen Takt unter Last ständig selbst.
#   sekunden, voll   Volllast insgesamt und davon mit vollem Takt
#   takt             voller Takt in MHz, je Kernart
#   teile            die gebremsten Teile: nr und takt je Kernart
function Get-KernVolllast($stand) {
    if (-not $Cpu.intel -or $null -eq $stand) { return $null }
    $zeit = [double[]]::new(8)
    $summe = @{ P = [double[]]::new(8); E = [double[]]::new(8) }
    $gewicht = @{ P = [double[]]::new(8); E = [double[]]::new(8) }
    foreach ($c in @($stand.cpus)) {
        $spalten = ([string]$c).Split(';')
        if ($spalten.Count -ne 5) { continue }
        $i = Get-DiagnoseEinheit ([int]$spalten[0])
        if ($i -lt 0) { continue }
        $art = [string]$Cpu.einheiten[$i].art
        $sekunden = $spalten[1].Split(' '); $takte = $spalten[2].Split(' ')
        for ($p = 0; $p -lt 8; $p++) {
            $z = [double]::Parse($sekunden[8 + $p], $Script:Invariant)
            # Alle rechnen gleichzeitig, der Teil dauerte also so lange wie beim fleißigsten.
            if ($z -gt $zeit[$p]) { $zeit[$p] = $z }
            $mhz = [double]$takte[8 + $p]
            if ($z -gt 0 -and $mhz -gt 0) { $summe[$art][$p] = [double]$summe[$art][$p] + $mhz * $z; $gewicht[$art][$p] = [double]$gewicht[$art][$p] + $z }
        }
    }
    $r = @{ sekunden = 0.0; voll = 0.0; takt = @{}; teile = @() }
    $arten = @()
    foreach ($art in @('P', 'E')) {
        $hoch = 0.0
        for ($p = 0; $p -lt 8; $p++) { if ([double]$gewicht[$art][$p] -gt 0) { $summe[$art][$p] = [double]$summe[$art][$p] / [double]$gewicht[$art][$p]; if ([double]$summe[$art][$p] -gt $hoch) { $hoch = [double]$summe[$art][$p] } } }
        if ($hoch -gt 0) { $r.takt[$art] = [int][Math]::Round($hoch); $arten += $art }
    }
    if ($arten.Count -eq 0) { return $null }
    for ($p = 0; $p -lt 8; $p++) {
        if ($zeit[$p] -le 0) { continue }
        $r.sekunden += $zeit[$p]
        $takt = @{}
        $gebremst = $false
        foreach ($art in $arten) { if ([double]$gewicht[$art][$p] -gt 0) { $takt[$art] = [int][Math]::Round([double]$summe[$art][$p]); if ([double]$summe[$art][$p] -lt 0.985 * $r.takt[$art]) { $gebremst = $true } } }
        if ($gebremst) { $r.teile += ,@{ nr = $p + 1; takt = $takt } } else { $r.voll += $zeit[$p] }
    }
    return $r
}

# „5,50 GHz“ oder „P 5,50, E 4,90 GHz“
function Format-Arttakt($takt) {
    $arten = @(foreach ($art in @('P', 'E')) { if ($takt.ContainsKey($art)) { $art } })
    if ($arten.Count -eq 1) { return (Format-Takt $takt[$arten[0]]) }
    return ((@(foreach ($art in $arten) { $art + ' ' + ([double]$takt[$art] / 1000).ToString('0.00', $Script:Deutsch) }) -join ', ') + ' GHz')
}

# „19 von 30 min“
function Format-Vollzeit($v) { return ([string][int][Math]::Round([double]$v.voll / 60) + ' von ' + [int][Math]::Round([double]$v.sekunden / 60) + ' min') }

# Hinweis zum Befund, leer, wenn der Takt überall hielt
function Get-VolllastHinweis($v) {
    if ($null -eq $v -or [double]$v.sekunden -lt 60 -or @($v.teile).Count -eq 0) { return '' }
    $wo = @(foreach ($x in @($v.teile)) { (Get-KernAbschnitt ([int]$x.nr)) + ' (' + (Format-Arttakt $x.takt) + ')' })
    return ('Unter Volllast hielten die Kerne nur ' + (Format-Vollzeit $v) + ' ihren vollen Takt (' + (Format-Arttakt $v.takt) + '). Gebremst, etwa an der Leistungsgrenze, waren: ' + ($wo -join ', ') + '. Fehler, die erst mit vollem Takt kommen, zeigen sich dort nicht.')
}

function Get-KernMessStelle($e, $werte, $tmax) {
    $kern = [int]$e.kern
    $name = Get-EinheitName $kern
    $wertText = Format-KernWert $werte $kern
    $x = New-CpuStelle ('kern' + $kern) $name $kern
    if ($wertText) { $x.name = $name + ' bei ' + $wertText }
    $x.zahl = [int]$e.summe
    $x.staerke = 'eindeutig'
    $n0 = [int](Get-KernSumme $e.n 0 7); $n1 = [int](Get-KernSumme $e.n 8 15)
    $t0 = Get-KernSumme $e.zeit 0 7; $t1 = Get-KernSumme $e.zeit 8 15
    $text = @()
    $arten = @()
    if ([int]$e.arten[0] -gt 0) { $arten += ((Format-Mal $e.arten[0]) + ' falsch gerechnet') }
    if ([int]$e.arten[1] -gt 0) { $arten += ((Format-Mal $e.arten[1]) + ' Daten im Cache verfälscht') }
    if ([int]$e.arten[2] -gt 0) { $arten += ((Format-Mal $e.arten[2]) + ' abgestürzt') }
    if ([int]$e.arten[3] -gt 0) { $arten += 'einmal hängen geblieben' }
    $satz = $arten -join ', '
    if ($satz) { $text += ($satz.Substring(0, 1).ToUpper() + $satz.Substring(1) + '. Der RAM ist daran nicht beteiligt.') }

    # Welcher Teil des Kerns?
    $teile = @(for ($s = 0; $s -lt 8; $s++) { [int]$e.n[$s] + [int]$e.n[8 + $s] })
    $folge = @(0..7 | Where-Object { $teile[$_] -gt 0 } | Sort-Object { [int]$teile[$_] } -Descending)
    if ($folge.Count -gt 0) {
        $wo = @(foreach ($s in @($folge | Select-Object -First 3)) { (Get-KernAbschnitt ($s + 1)) + ' (' + $teile[$s] + ')' })
        $vor = 'Am häufigsten: '
        if ($folge.Count -eq 1) { $vor = 'Nur im Abschnitt ' }
        $text += ($vor + ($wo -join ', ') + '.')
    }
    # Bei einer E-Gruppe: welcher der vier Kerne?
    if ($Cpu.intel -and [string]$Cpu.einheiten[$kern].art -eq 'E' -and [int]$e.summe -ge 3) {
        foreach ($lp in @($e.lps.Keys)) { if ([int]$e.lps[$lp] -ge 0.8 * [int]$e.summe) { $text += ('Fast alle kamen von einem der vier Kerne, LP ' + $lp + '. Takt und Spannung gelten für die ganze Gruppe.') } }
    }

    # Allein beim höchsten Takt oder unter Volllast?
    $art = 'beides'
    if ($t0 -gt 0 -and $t1 -gt 0) {
        $p = Get-ZufallsWert $n0 $t0 $n1 $t1
        $mehrLast = ($n1 / $t1 -gt $n0 / $t0)
        # Die Kerne einer E-Gruppe laufen nacheinander oder nebeneinander: Zeit je Kern angeben.
        $zahl = 1; $je = ''
        if ($Cpu.intel -and @($Cpu.einheiten[$kern].kerne).Count -gt 1) { $zahl = @($Cpu.einheiten[$kern].kerne).Count; $je = ' je Kern' }
        $satz = 'Allein ' + $n0 + ' Fehler in ' + (Format-Ms ($t0 / $zahl)) + ' min' + $je + ', unter Volllast ' + $n1 + ' in ' + (Format-Ms ($t1 / $zahl)) + ' min' + $je + '.'
        $sicher = ($p -lt 0.05)
        if (($sicher -and $mehrLast) -or (-not $sicher -and $n0 -eq 0)) {
            $art = 'last'
            if ($sicher) { $satz += ' Die Fehler kommen also vor allem unter Volllast: Dann sinkt die Spannung ab, und es wird wärmer.' }
            elseif ($t0 -lt 0.8 * $t1) { $satz += ' Allein lief der Kern zu kurz, um ihn dort freizusprechen. Genauer wird es, wenn nur er einzeln geprüft wird.' }
            else { $satz += ' Allein trat bisher keiner auf.' }
        } elseif ($sicher -or $n1 -eq 0) {
            $art = 'allein'
            $satz += ' Die Fehler kommen also vor allem beim höchsten Takt, wenn die übrigen Kerne ruhen.'
        } elseif ($n0 + $n1 -lt 6) { $satz += ' Für einen Vergleich sind das zu wenige.' }
        $text += $satz
    }
    $m0 = Get-KernTakt $e 0; $m1 = Get-KernTakt $e 1
    if ($m0 -gt 0 -and $m1 -gt 0) { $text += ('Gemessener Takt: allein ' + (Format-Takt $m0) + ', unter Volllast ' + (Format-Takt $m1) + '.') }

    $n = [int]$e.summe
    $heiss = $false
    $grad = 0.0
    if ($tmax) { $grad = [double]@($tmax)[1]; if ($art -eq 'allein') { $grad = [double]@($tmax)[0] }; $heiss = ($grad -ge (Get-KernGrenztemperatur) - 5) }
    $mhz = $m0
    if ($art -eq 'last') { $mhz = $m1 }
    $rat = @(Get-KernRat $kern $wertText ($art -eq 'last') $heiss $mhz $grad)
    if ($n -ge 3 -and $teile[7] -ge 0.6 * $n) {
        $x.wechsel = $true
        $text += 'Es passiert fast nur, wenn die Last springt. Die Spannung bricht dann kurz ein, bevor die Regelung nachkommt.'
        $rat = @(,@{ id = 'llc'; text = 'Eine Stufe ändern und die Gegenprobe machen. Erst stärker; hilft das nicht, eine Stufe schwächer als jetzt.' }) + $rat
    } elseif ($n -ge 3 -and $teile[5] -ge 0.6 * $n -and (Get-DiagnosePlattform) -eq 'arrowlake' -and [string]$Cpu.einheiten[$kern].art -eq 'E') {
        $text += 'Betroffen ist der L2-Cache der E-Kerne. Er hängt bei Arrow Lake nicht am Regler der Gruppe, sondern direkt an VccIA.'
        $rat = @('llc') + @($rat | Where-Object { $_ -isnot [string] -or $_ -ne 'llc' })
    }
    $x.last = ($art -eq 'last')
    $x.art = $art
    $x.text = $text
    $x.rat = @(Expand-CpuRat $rat)
    return $x
}

# Befund aus den gezählten Fehlern. $tmax: höchste Temperatur allein und unter Volllast.
function Get-KernBefund($stand, $whea, $werte, $tmax) {
    $je = Get-KernZaehler $stand
    $stellen = @()
    $hinweise = @()
    $mitFehler = @($je.Keys | Where-Object { [int]$je[$_].summe -gt 0 } | Sort-Object { [int]$je[$_].summe } -Descending)
    # L3-Cache und Ring benutzen alle: Fallen Kerne fast nur in diesem Abschnitt auf, sind nicht sie gestört.
    $ring = @($mitFehler | Where-Object { ([int]$je[$_].n[6] + [int]$je[$_].n[14]) -ge 0.75 * [int]$je[$_].summe })
    $ringZahl = 0
    foreach ($k in $ring) { $ringZahl += [int]$je[$k].n[6] + [int]$je[$k].n[14] }
    $kerne = @($mitFehler | Where-Object { $ring -notcontains $_ })
    if ($ringZahl -gt 0) {
        $x = New-CpuStelle 'ring' (Get-DiagnoseName 'ring')
        $x.zahl = $ringZahl
        $x.staerke = 'eindeutig'
        $x.text = @('Daten kamen ' + (Format-Mal $ringZahl) + ' falsch aus dem L3-Cache zurück, bei ' + (@($ring | ForEach-Object { Get-EinheitName ([int]$_) }) -join ', ') + '. Sonst rechneten die Kerne dort richtig.')
        if ($Cpu.intel) { $rat = @('ring', 'ringv', 'llc') }
        else { $x.text = @($x.text) + 'Der L3-Cache hängt an der Kernspannung.'; $rat = @(@{ id = 'co'; text = 'Curve Optimizer der betroffenen Kerne um 3 anheben.' }, 'llc') }
        $x.rat = @(Expand-CpuRat $rat)
        $stellen += ,$x
    }
    # Viele Kerne unter Volllast: Dann ist nicht jeder einzeln schwach, sondern die gemeinsame Versorgung oder die Einstellung für alle.
    $unterLast = @($kerne | Where-Object { (Get-KernSumme $je[$_].n 8 15) -gt 0 })
    $belastet = @($je.Keys | Where-Object { (Get-KernSumme $je[$_].zeit 8 15) -gt 0 }).Count
    $gemeinsam = ($unterLast.Count -ge 3 -and $unterLast.Count -ge 0.25 * $belastet)
    if ($gemeinsam) {
        $n0 = 0; $n1 = 0; $t0 = 0.0; $t1 = 0.0
        foreach ($k in $kerne) { $n0 += [int](Get-KernSumme $je[$k].n 0 7); $n1 += [int](Get-KernSumme $je[$k].n 8 15); $t0 += Get-KernSumme $je[$k].zeit 0 7; $t1 += Get-KernSumme $je[$k].zeit 8 15 }
        $nurLast = ($n0 -eq 0 -or $t0 -le 0 -or ($n1 / $t1 -gt $n0 / $t0 -and (Get-ZufallsWert $n0 $t0 $n1 $t1) -lt 0.05))
        $grad = 0.0
        if ($tmax) { $grad = [double]@($tmax)[1] }
        $rat = @()
        if ($grad -ge (Get-KernGrenztemperatur) - 5) { $rat += ,@{ id = 'grenzen'; text = ('Zuerst die Wärme senken: Es waren bis zu ' + [int][Math]::Round($grad) + ' °C.') } }
        if ($nurLast) {
            $x = New-CpuStelle 'versorgung' 'Gemeinsame Versorgung'
            $x.zahl = $n1
            $x.text = @('Unter Volllast versagten ' + $unterLast.Count + ' von ' + $belastet + ' Einheiten. So viele schwache Kerne auf einmal sind unwahrscheinlich: Eher bricht die Spannung ein, die alle gemeinsam speist, oder der ganze Prozessor wird zu warm.')
            $rat += 'llc'
            if ($Cpu.intel) { $rat += 'acll'; $rat += ,@{ id = 'takt'; text = 'Alle Kerne eine Stufe senken.' } } else { $rat += ,@{ id = 'co'; text = 'Alle Kerne im Curve Optimizer um 3 anheben.' }; $rat += 'grenzen' }
        } else {
            $x = New-CpuStelle 'viele' 'Mehrere Kerne zugleich'
            $x.zahl = $n0 + $n1
            $x.text = @('Es versagten ' + $kerne.Count + ' von ' + $belastet + ' Einheiten, auch allein. So viele schwache Kerne auf einmal sind unwahrscheinlich, eher ist die Einstellung für alle zu knapp.')
            $womit = '.'
            if (Test-TaktSetzbar) { $womit = ', in CoreStep mit dem „Spannungsaufschlag“.' }
            if ($Cpu.intel) { $rat += ,@{ id = 'vf'; text = ('Die Spannung für alle Kerne anheben' + $womit) }; $rat += ,@{ id = 'takt'; text = 'Oder alle Kerne eine Stufe senken.' } }
            else { $rat += ,@{ id = 'co'; text = 'Den Curve Optimizer für alle Kerne um 5 anheben.'; schritt = '+5' }; $rat += 'boost' }
        }
        $x.staerke = 'deutlich'
        $x.rat = @(Expand-CpuRat $rat)
        $stellen += ,$x
    }
    foreach ($k in $kerne) {
        $x = Get-KernMessStelle $je[$k] $werte $tmax
        # Der Rat steht dann schon oben und gilt für alle.
        if ($gemeinsam) { $x.text = @(@($x.text) | Select-Object -First 2); $x.rat = @() }
        $stellen += ,$x
    }

    # WHEA-Meldungen zählen auch, wenn das Ergebnis stimmte: Der Prozessor hat dann selbst etwas korrigiert.
    $jeOrt = @{}
    foreach ($w in @($whea)) {
        if ($null -eq $w) { continue }
        $wo = 'ohne genaue Angabe'
        if ([string]$w.ort -eq 'pcie') { $wo = 'PCI Express' } elseif ([string]$w.ort -eq 'kern' -and $null -ne $w.kern) { $wo = Get-EinheitName ([int]$w.kern); if ($w.teil) { $wo += ', ' + [string]$w.teil } } elseif ($w.ort) { $wo = Get-DiagnoseName ([string]$w.ort) }
        if ($jeOrt.ContainsKey($wo)) { $jeOrt[$wo]++ } else { $jeOrt[$wo] = 1 }
        if ([string]$w.ort -eq 'kern' -and $null -ne $w.kern -and @($stellen | Where-Object { $null -ne $_.kern -and [int]$_.kern -eq [int]$w.kern }).Count -eq 0) {
            $x = New-CpuStelle ('kern' + [int]$w.kern) (Get-EinheitName ([int]$w.kern)) ([int]$w.kern)
            $wt = Format-KernWert $werte ([int]$w.kern)
            if ($wt) { $x.name += ' bei ' + $wt }
            $x.staerke = 'eindeutig'
            $x.last = $false
            $x.text = @('Die Ergebnisse stimmten, aber Windows meldete einen Fehler aus dem Inneren dieses Kerns. Er konnte ihn noch korrigieren.')
            $x.rat = @(Expand-CpuRat (Get-KernRat ([int]$w.kern) $wt $false $false 0 0))
            $stellen += ,$x
        }
    }
    if ($jeOrt.Count -gt 0) { $hinweise += ('Windows meldete während der Messung WHEA-Fehler: ' + (@($jeOrt.Keys | ForEach-Object { (Format-Mal $jeOrt[$_]) + ' ' + $_ }) -join '; ') + '.') }
    if ($stand -and $stand.abweichung) { $hinweise += 'Alle Kerne rechneten gleich, aber anders als vorgesehen. Bitte die Protokolldatei schicken, dann passt das Prüfprogramm nicht zu diesem Prozessor.' }
    $bremse = Get-VolllastHinweis (Get-KernVolllast $stand)
    if ($bremse) { $hinweise += $bremse }
    return @{ stellen = $stellen; hinweise = $hinweise; satz = (Get-KernSatz $stellen) }
}

function Get-KernSatz($stellen) {
    $l = @($stellen)
    if ($l.Count -eq 0) { return 'Kein Fehler in den Kernen' }
    $x = $l[0]
    if ([string]$x.id -eq 'ring') { if ($Cpu.intel) { return 'Es hakt im Ring oder L3-Cache' } else { return 'Es hakt im L3-Cache' } }
    if ([string]$x.id -eq 'versorgung') { return 'Unter Volllast bricht die gemeinsame Versorgung ein' }
    if ([string]$x.id -eq 'viele') { return 'Die Einstellung ist für viele Kerne zu knapp' }
    if ([string]$x.id -eq 'vollabsturz') { return 'Absturz unter Volllast, welcher Kern ist offen' }
    $name = Get-EinheitName ([int]$x.kern)
    $namen = @($l | Where-Object { $null -ne $_.kern } | ForEach-Object { Get-EinheitName ([int]$_.kern) })
    $mehr = $namen.Count
    if ($mehr -gt 1) { $name = Format-Namen $namen }
    if ($x.wechsel) { return ($name + $(if ($mehr -gt 1) { ' versagen' } else { ' versagt' }) + ' bei Lastwechseln') }
    if ($x.last) { return ($name + $(if ($mehr -gt 1) { ' versagen' } else { ' versagt' }) + ' unter Volllast') }
    if ([string]$x.art -eq 'allein') { return ($name + $(if ($mehr -gt 1) { ' versagen' } else { ' versagt' }) + ' bei höchstem Takt') }
    return ($name + $(if ($mehr -gt 1) { ' haben' } else { ' hat' }) + ' zu wenig Spannung für den Takt')
}

# Absturz während der Messung: Der letzte Schritt steht absturzsicher auf der Platte. Lief ein Kern allein, war er es.
function Add-KernAbsturz($befund, $stand, $bericht, $werte) {
    $abschnitt = 0; $lp = -1; $last = 0
    if ($stand) { $abschnitt = [int]$stand.abschnitt; $lp = [int]$stand.lp; $last = [int]$stand.last }
    if ($abschnitt -lt 1 -or $abschnitt -gt 8) { $befund.satz = 'Absturz während der Vorbereitung'; return }
    $wo = 'im Abschnitt „' + (Get-KernAbschnitt $abschnitt) + '“'
    # Hitze, Netzteil oder eine Stelle außerhalb der Kerne: Dann ist kein Kern schuld.
    if ($bericht) {
        $x = $null
        $f = @{ typ = 'ABSTURZ'; zeit = [string]$bericht.zeit; bericht = $bericht; grund = ''; zugleich = $(if ($last -eq 1) { 2 } else { 1 }) }
        $ort = Get-FehlschlagOrt $f
        if ($ort) { $x = New-WegStelle $ort @(,$f) } elseif (@('waerme', 'strom') -contains [string]$bericht.art) { $x = New-AbsturzStelle $f }
        if ($x) {
            $x.zahl = 0
            $x.text = @('Der PC stürzte ' + $wo + ' ab' + $(if ($last -eq 1) { ', während alle Kerne rechneten.' } else { '.' })) + @($x.text | Where-Object { $_ -ne 'Der PC stürzte ab.' })
            $befund.stellen = @(,$x) + @($befund.stellen)
            $befund.satz = 'Absturz ' + $wo + ': ' + $x.name
            return
        }
    }
    $kerne = @()
    if ($bericht) { $kerne = @($bericht.einheiten | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ }) }
    $genannt = ($kerne.Count -gt 0)
    if (-not $genannt -and $last -eq 0 -and $lp -ge 0) { $i = Get-DiagnoseEinheit $lp; if ($i -ge 0) { $kerne = @($i) } }
    if ($kerne.Count -eq 0) {
        $x = New-CpuStelle 'vollabsturz' 'Absturz unter Volllast'
        $x.staerke = 'Verdacht'
        $x.zahl = 0
        $x.text = @('Der PC stürzte ' + $wo + ' ab, während alle Kerne rechneten. Welcher Kern es war, ist nicht zu erkennen.')
        if ($bericht) { $x.text = @($x.text) + @($bericht.text) }
        $x.rat = @(Expand-CpuRat @('llc', 'grenzen'))
        $befund.stellen = @(,$x) + @($befund.stellen)
        $befund.satz = 'Absturz unter Volllast ' + $wo
        return
    }
    foreach ($k in $kerne) {
        $wt = Format-KernWert $werte $k
        $x = New-CpuStelle ('kern' + $k) (Get-EinheitName $k) $k
        if ($wt) { $x.name += ' bei ' + $wt }
        $x.staerke = 'deutlich'
        if ($genannt) { $x.staerke = 'eindeutig' }
        $x.last = ($last -eq 1)
        if ($last -eq 0) { $satz = 'Der PC stürzte ' + $wo + ' ab, während ' + (Get-LpName $(if ($lp -ge 0) { $lp } else { 0 })) + ' allein rechnete.' } else { $satz = 'Der PC stürzte ' + $wo + ' ab, während alle Kerne rechneten.' }
        if (-not $Cpu.intel -and $last -eq 0) { $satz = 'Der PC stürzte ' + $wo + ' ab, während Kern ' + $k + ' allein rechnete.' }
        $x.text = @($satz)
        if ($bericht) { $x.text = @($x.text) + @($bericht.text) }
        $x.rat = @(Expand-CpuRat (Get-KernRat $k $wt ($last -eq 1) $false 0 0))
        # Hat derselbe Kern vorher schon Fehler gezählt, gehören beide zusammen.
        $rest = @(); foreach ($s in @($befund.stellen)) { if ($null -ne $s.kern -and [int]$s.kern -eq $k) { $x.zahl = [int]$s.zahl; $x.text = @($x.text) + @($s.text) } else { $rest += ,$s } }
        $befund.stellen = @(,$x) + $rest
    }
    $befund.satz = 'Absturz ' + $wo + ': ' + (Format-Namen @($kerne | ForEach-Object { Get-EinheitName $_ }))
}

# Gegenprobe je Einheit. Gezählt wird nur dort, wo in einer der beiden Messungen Fehler auftraten.
function Get-KernVergleich($vorher, $nachher, $aenderung) {
    $a = Get-KernZaehler $vorher.stand
    $b = Get-KernZaehler $nachher.stand
    $zeilen = @()
    $n1 = 0; $n2 = 0
    $einzeln = 0.0
    foreach ($k in @($a.Keys | Sort-Object { [int]$_ })) {
        if (-not $b.ContainsKey($k)) { continue }
        $x = 0; $y = 0; $tx = 0.0; $ty = 0.0
        for ($p = 0; $p -lt 16; $p++) {
            if ([int]$a[$k].n[$p] + [int]$b[$k].n[$p] -eq 0) { continue }
            # Nur in einer der beiden Messungen geprüft: nicht vergleichbar
            if ([double]$a[$k].zeit[$p] -le 0 -or [double]$b[$k].zeit[$p] -le 0) { continue }
            $x += [int]$a[$k].n[$p]; $y += [int]$b[$k].n[$p]
            $tx += [double]$a[$k].zeit[$p]; $ty += [double]$b[$k].zeit[$p]
        }
        if ($x + $y -eq 0) { continue }
        $n1 += $x; $n2 += $y
        $p = Get-ZufallsWert $x $tx $y $ty
        $urteil = 'unklar'
        if ($p -lt 0.05) { if ($y / $ty -lt $x / $tx) { $urteil = 'besser' } else { $urteil = 'schlechter' } }
        elseif ($x + $y -ge 40) { $urteil = 'gleich' }
        $zeilen += ,@{ id = 'kern' + $k; name = (Get-EinheitName ([int]$k)); vorher = $x; nachher = $y; jeStundeVorher = [Math]::Round($x * 3600 / $tx, 1); jeStundeNachher = [Math]::Round($y * 3600 / $ty, 1); zufall = [Math]::Round($p, 4); urteil = $urteil }
        if ($x -gt 0 -and ($einzeln -eq 0 -or $tx / $x -lt $einzeln)) { $einzeln = $tx / $x }
    }
    $v = @{ mit = [string]$vorher.id; zeilen = $zeilen; urteil = 'unklar'; satz = ''; text = '' }
    $sicherer = ([string]$aenderung.richtung -eq 'sicherer')
    $schaerfer = ([string]$aenderung.richtung -eq 'schaerfer')
    $warAbsturz = (@('absturz', 'haenger') -contains [string]$vorher.ergebnis)
    $istAbsturz = (@('absturz', 'haenger') -contains [string]$nachher.ergebnis)
    if ($istAbsturz -and -not $warAbsturz) { $v.urteil = 'schlechter'; $v.satz = 'Mit der Änderung stürzte es ab'; $v.text = 'Zurück auf den alten Wert.'; return $v }
    if ($warAbsturz -and -not $istAbsturz -and $n2 -eq 0) {
        # Der Absturz zählt wie ein einzelner Fehler: Erst nach der 19-fachen Zeit ohne Absturz liegt Zufall unter 5 %.
        $bis = 1.0; if ($vorher.stand) { $bis = [Math]::Max(1.0, [double]$vorher.stand.sekunden) }
        $jetzt = 0.0; if ($nachher.stand) { $jetzt = [double]$nachher.stand.sekunden }
        if ((Get-ZufallsWert 1 $bis 0 $jetzt) -lt 0.05) { $v.urteil = 'besser'; $v.satz = 'Kein Absturz mehr'; $v.text = 'Danach den Lauf wiederholen, der zuerst fehlschlug.' }
        else { $v.satz = 'Diesmal kein Absturz'; $v.text = 'Das kann Zufall sein. Vorher stürzte es nach ' + (Format-Ms $bis) + ' min ab, sicher ist es erst nach ' + [int][Math]::Ceiling($bis * 19 / 60) + ' min ohne Absturz.' }
        return $v
    }
    $besser = @($zeilen | Where-Object { $_.urteil -eq 'besser' })
    $schlechter = @($zeilen | Where-Object { $_.urteil -eq 'schlechter' })
    if (@($aenderung.teile).Count -eq 0 -and $besser.Count + $schlechter.Count -gt 0) {
        $v.satz = 'Ohne Änderung ein anderes Ergebnis'
        $v.text = 'Vorher ' + $n1 + ', jetzt ' + $n2 + ' Fehler: Es schwankt also von selbst, etwa mit der Temperatur. Vor einer Gegenprobe am besten bei gleicher Temperatur noch einmal messen.'
        return $v
    }
    if ($besser.Count -gt 0 -and $schlechter.Count -gt 0) {
        $v.urteil = 'verschoben'; $v.satz = 'Die Fehler haben sich verschoben'
        $v.text = 'Weniger bei ' + (@($besser | ForEach-Object { $_.name }) -join ', ') + ', mehr bei ' + (@($schlechter | ForEach-Object { $_.name }) -join ', ') + '. Beide Kerne einzeln einstellen.'
    } elseif ($besser.Count -gt 0) {
        $v.urteil = 'besser'; $v.satz = 'Weniger Fehler als vorher'
        if ($n2 -eq 0) { $v.satz = 'Keine Fehler mehr' }
        if ($sicherer -and $aenderung.spannung -and -not $aenderung.takt) { $v.text = 'Damit ist es bestätigt: Es fehlte Spannung.' }
        elseif ($sicherer -and $aenderung.takt -and -not $aenderung.spannung) { $v.text = 'Der Takt war für die Spannung zu hoch. Ob statt weniger Takt auch mehr Spannung reicht, zeigt eine weitere Gegenprobe.' }
        elseif ($schaerfer) { $v.text = 'Weniger Spannung oder mehr Takt hilft hier, das spricht für zu viel Wärme.' }
        else { $v.text = 'Die Änderung hilft.' }
        if ($n2 -eq 0) { $v.text += ' Jetzt den Lauf wiederholen, der fehlschlug.' } else { $v.text += ' Noch einen Schritt in dieselbe Richtung und wieder messen.' }
    } elseif ($schlechter.Count -gt 0) {
        $v.urteil = 'schlechter'; $v.satz = 'Mehr Fehler als vorher'
        if ($n1 -eq 0 -and $schaerfer) { $v.satz = 'Grenze gefunden'; $v.text = 'Mit der Änderung treten Fehler auf bei ' + (@($schlechter | ForEach-Object { $_.name }) -join ', ') + '. Zurück auf den alten Wert.' }
        elseif ($sicherer -and $aenderung.spannung) { $v.text = 'Mehr Spannung schadet hier, meist durch zu viel Wärme. Zurück auf den alten Wert und stattdessen den Takt senken.' }
        else { $v.text = 'Zurück auf den alten Wert.' }
    } elseif ($n1 + $n2 -eq 0) {
        $v.urteil = 'gleich'; $v.satz = 'Beide Messungen ohne Fehler'
        $v.text = 'Die Änderung zeigt keine Wirkung, weil es keine Fehler zu zählen gibt.'
        if ($schaerfer) { $v.text = 'Der schärfere Wert hält auch. Noch einen Schritt weitergehen, um die Grenze zu finden.' }
    } elseif (@($zeilen | Where-Object { $_.urteil -eq 'gleich' }).Count -gt 0) {
        $v.urteil = 'gleich'; $v.satz = 'Kein Unterschied'
        $v.text = 'Daran liegt es nicht. Zurück auf den alten Wert und den nächsten Punkt der Liste prüfen.'
    } else {
        $v.satz = 'Noch nicht sicher'
        $v.text = 'Vorher ' + $n1 + ', jetzt ' + $n2 + ' Fehler: Bei so wenigen kann der Unterschied Zufall sein. Mit der Dauer „Gründlich“ oder „Lang“ wiederholen.'
    }
    return $v
}

# ---------------------------------------------------------------- Kernmessung: Ablauf

function Read-KernLaeufe {
    $daten = Read-Json $Pfade.Kernmessungen
    if ($daten -and $daten.laeufe) { return @($daten.laeufe | Where-Object { $null -ne $_ }) }
    return @()
}

function Save-KernEintrag($eintrag) {
    $liste = New-Object System.Collections.ArrayList
    foreach ($alt in @(Read-KernLaeufe)) { [void]$liste.Add($alt) }
    [void]$liste.Add($eintrag)
    while ($liste.Count -gt 40) { $liste.RemoveAt(0) }
    Write-Json $Pfade.Kernmessungen @{ laeufe = $liste.ToArray() }
    $Script:KernVersion++
}

function Get-KernEintrag([string]$id) {
    if (-not $id) { return $null }
    foreach ($e in @(Read-KernLaeufe)) { if ([string]$e.id -eq $id) { return $e } }
    return $null
}

function Remove-KernEintrag([string]$id) {
    Write-Json $Pfade.Kernmessungen @{ laeufe = @(Read-KernLaeufe | Where-Object { [string]$_.id -ne $id }) }
    $Script:KernVersion++
}

# Kennung des jüngsten Laufs mit Fehlschlägen; Läufe, die nur beim Ausloten an ihre Grenze stießen, zählen erst danach.
function Get-LetzterFehllauf {
    $l = @($Script:Fehlschlaege.liste.ToArray())
    for ($i = $l.Count - 1; $i -ge 0; $i--) { if ([string]$l[$i].phase -ne 'suche') { return [string]$l[$i].lauf } }
    if ($l.Count -gt 0) { return [string]$l[$l.Count - 1].lauf }
    return ''
}

# Befund zum jüngsten Fehllauf, gemerkt bis sich etwas ändert: ein neuer Fehlschlag, ein RAM-Test, eine Messung zu NGU und D2D oder
# des Weges zum RAM
function Get-AktuellerBefund {
    $stand = [string]$Script:RamVersion + '|' + $Script:FabricVersion + '|' + $Script:DiagnoseVersion
    if ($null -ne $Script:LaufBefund -and [string]$Script:LaufBefund.stand -ne $stand) { $Script:LaufBefund = $null; $Script:KernVersion++ }
    if ($null -eq $Script:LaufBefund) {
        $id = Get-LetzterFehllauf
        $b = $null
        if ($id) { try { $b = Get-LaufBefund $id } catch { Write-LogFehler 'warnung' ('Diagnose: Der Lauf ließ sich nicht auswerten: ' + $_.Exception.Message) $_ } }
        $Script:LaufBefund = @{ befund = $b; stand = $stand }
    }
    return $Script:LaufBefund.befund
}

# Einheiten für die Messung: eine Liste, „alle“ oder „auffaellig“ (die Kerne aus dem jüngsten Fehllauf, ohne solche alle).
function Get-KernAuswahl($wunsch) {
    $alle = @(0..([int]$Cpu.einheitenAnzahl - 1))
    if ($wunsch -is [string] -or $null -eq $wunsch) {
        if ([string]$wunsch -eq 'auffaellig') { $b = Get-AktuellerBefund; if ($b -and @($b.kerne).Count -gt 0) { return @($b.kerne | ForEach-Object { [int]$_ }) } }
        return $alle
    }
    $liste = @(@($wunsch) | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 0 -and $_ -lt [int]$Cpu.einheitenAnzahl } | Sort-Object -Unique)
    if ($liste.Count -eq 0) { throw 'Bitte mindestens einen Kern auswählen.' }
    return $liste
}

# Je Kern ein logischer Prozessor
function Get-KernMessLps($einheiten) {
    $lps = @()
    foreach ($i in @($einheiten)) {
        if ($Cpu.intel) { foreach ($k in @($Cpu.einheiten[[int]$i].kerne)) { $lps += [int]@($k.lps)[0] } }
        else { $paar = Get-KernLps ([int]$i) 1; $lps += [int]@($paar)[0] }
    }
    return @($lps | Sort-Object)
}

function Get-KernStandKurz($stand) {
    if ($null -eq $stand) { return $null }
    $kurz = @{}
    foreach ($name in @('zustand', 'runde', 'runden', 'abschnitt', 'last', 'lp', 'anteil', 'sekunden', 'gesamtSekunden', 'avx512', 'abweichung', 'ereignisse', 'cpus')) { $kurz[$name] = $stand[$name] }
    return $kurz
}

function Start-Kernmessung($anfrage) {
    if ($Script:KernJob) { throw 'Die Kernmessung läuft bereits.' }
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') { throw 'Während eines Laufs ist keine Kernmessung möglich.' }
    if ($Script:Bench -and $Script:Bench.status -eq 'laeuft') { throw 'Während eines Benchmarks ist keine Kernmessung möglich.' }
    if ($Script:RamJob) { throw 'Während des RAM-Tests ist keine Kernmessung möglich.' }
    if ($Script:DiagnoseJob) { throw 'Während der RAM-Diagnose ist keine Kernmessung möglich.' }
    if (Test-FabricAktiv) { throw 'Während der Messung für NGU und D2D ist keine Kernmessung möglich.' }
    if ($Script:KompProzess) { throw 'Die Komponenten werden gerade installiert.' }
    if (-not (Test-Path -LiteralPath $Pfade.KernExe)) { throw 'ZenStep-Kernmessung.exe fehlt im Ordner „werkzeuge“ des Programmordners.' }
    $stufe = Get-KernStufe $anfrage.stufe
    $auswahl = @(Get-KernAuswahl $anfrage.einheiten)
    $werte = Get-KernWerte
    $vergleich = [string]$anfrage.vergleich
    $aenderung = $null
    if ($vergleich) {
        $vorher = Get-KernEintrag $vergleich
        if ($null -eq $vorher) { throw 'Die Messung, mit der verglichen werden soll, steht nicht mehr im Verlauf.' }
        $bios = [string]$anfrage.bios
        $text = ([string]$anfrage.text).Trim()
        if ($text.Length -gt 80) { $text = $text.Substring(0, 80) }
        if ($bios -eq 'andere' -and -not $text) { throw 'Bitte kurz eintragen, was im BIOS geändert wurde.' }
        $aenderung = Get-KernAenderung $vorher.werte $werte $bios $text
        # Dieselben Kerne wie vorher, sonst gibt es nichts zu vergleichen.
        $auswahl = @(@($vorher.auswahl) | ForEach-Object { [int]$_ })
    }
    $ordner = Join-Path $Pfade.Arbeit 'kernmessung'
    if (-not (Test-Path -LiteralPath $ordner)) { New-Item -ItemType Directory -Path $ordner -Force | Out-Null }
    $statusPfad = Join-Path $ordner 'status.json'
    foreach ($alt in @($statusPfad, ($statusPfad + '.stopp'), ($statusPfad + '.neu'), ($statusPfad + '.schritt'))) { Remove-Item -LiteralPath $alt -Force -ErrorAction SilentlyContinue }
    $messen = (Get-KernMessLps $auswahl) -join ','
    $voll = @(0..([int]$Cpu.threads - 1)) -join ','
    $prozess = Start-Konsolenprogramm $Pfade.KernExe ('--status "' + $statusPfad + '" --minuten ' + $stufe.minuten + ' --runden ' + $stufe.runden + ' --messen ' + $messen + ' --last ' + $voll) $ordner
    if ($null -eq $prozess) { throw 'Die Kernmessung konnte nicht gestartet werden.' }
    Set-Bindung $prozess 0
    $jetzt = [DateTime]::Now
    $Script:KernJob = @{ prozess = $prozess; start = $jetzt; statusPfad = $statusPfad; stoppUm = $null; gelesenUm = $jetzt; wheaUm = $jetzt; merkerUm = $null; signatur = ''; zuHeiss = $false }
    $Script:KernMess = @{
        id = $jetzt.ToString('yyyyMMdd-HHmmss'); zeit = Get-Zeitstempel; status = 'vorbereitung'; stufe = $stufe.stufe; runden = $stufe.runden; minuten = $stufe.minuten
        auswahl = $auswahl; werte = $werte; vergleichMit = $vergleich; aenderung = $aenderung; stand = $null; whea = @(); tmax = @(0.0, 0.0); watt = 0.0
        befund = $null; vergleich = $null; meldung = ''; bericht = $null; beispiele = 0
    }
    $Script:KernVersion++
    Write-KernMerker
    $wer = 'alle Einheiten'
    if ($auswahl.Count -lt [int]$Cpu.einheitenAnzahl) { $wer = (@($auswahl | ForEach-Object { Get-EinheitName $_ }) -join ', ') }
    $text = 'Kernmessung (Beta) gestartet: ' + (Format-Dauer ($stufe.minuten * 60)) + ', einzeln geprüft: ' + $wer + '.'
    if ($vergleich) { $text += (' Gegenprobe: ' + (Format-KernAenderung $aenderung) + '.') }
    Write-Ereignis 'info' $text
}

function Add-KernWhea {
    $m = $Script:KernMess
    foreach ($w in @(Get-NeueWhea $Script:KernJob)) {
        if (@($m.whea).Count -lt 100) { $m.whea = @($m.whea) + ,@{ ort = [string]$w.ort; teil = [string]$w.teil; kern = $w.kern; id = $w.id; zeit = $w.zeit; text = $w.text } }
        $wo = ''
        if ($w.teil) { $wo = ' (' + $w.teil + ')' }
        Write-Ereignis 'warnung' ('Kernmessung: ' + $w.text + $wo) $w.kern
    }
}

# Höchste Temperatur und Leistung während der Messung, getrennt für allein und Volllast; die Temperaturgrenze gilt auch hier.
function Update-KernTemperatur($last) {
    $m = $Script:KernMess
    $grad = $null; $watt = $null
    if ($Cpu.intel) { if ($Script:IntelMess) { $grad = $Script:IntelMess.paket; $watt = $Script:IntelMess.leistung } }
    elseif ($Script:Smu) { $grad = $Script:Smu.tctl; $watt = $Script:Smu.ppt }
    if ($null -ne $watt -and [double]$watt -gt [double]$m.watt) { $m.watt = [Math]::Round([double]$watt, 1) }
    if ($null -eq $grad) { return }
    $i = 0
    if ([int]$last -eq 1) { $i = 1 }
    if ([double]$grad -gt [double]$m.tmax[$i]) { $m.tmax[$i] = [Math]::Round([double]$grad, 1) }
    $grenze = [int]$Script:Einst.grenzen.temperatur
    if ($grenze -gt 0 -and [double]$grad -ge $grenze -and -not $Script:KernJob.stoppUm) {
        $Script:KernJob.zuHeiss = $true
        $m.meldung = 'Angehalten bei ' + [int][Math]::Round([double]$grad) + ' °C, deiner Temperaturgrenze.'
        Stop-Kernmessung
    }
}

function Update-KernStand {
    $stand = Read-Json $Script:KernJob.statusPfad
    if ($null -eq $stand -or $null -eq $stand.cpus) { return }
    $m = $Script:KernMess
    $beispiele = @($stand.beispiele | Where-Object { $null -ne $_ })
    for ($i = [int]$m.beispiele; $i -lt $beispiele.Count; $i++) {
        $b = $beispiele[$i]
        $last = 'allein'
        if ([int]$b.last -eq 1) { $last = 'Volllast' }
        $art = @('falsches Ergebnis', 'falsche Daten', 'Ausnahme', 'Hänger')[[int]$b.art]
        Write-Log 'info' ('Kernmessung Fehler ' + ($i + 1) + ' nach ' + (Format-Hms ([double]$b.sekunden)) + ': ' + (Get-EinheitName (Get-DiagnoseEinheit ([int]$b.lp))) + ', LP ' + [int]$b.lp + ', ' + (Get-KernAbschnitt ([int]$b.abschnitt)) + ', ' + $last + ', ' + $art + ', ' + [int]$b.takt + ' MHz, Soll ' + [string]$b.soll + ', Ist ' + [string]$b.ist)
    }
    $m.beispiele = $beispiele.Count
    $m.stand = Get-KernStandKurz $stand
    $m.volllast = $null
    if (@('vorbereitung', 'laeuft') -contains [string]$stand.zustand) { $m.status = [string]$stand.zustand }
    $summe = [int]$stand.ereignisse
    $signatur = [string]$summe + '|' + @($m.whea).Count
    if ($summe + @($m.whea).Count -gt 0 -and $signatur -ne $Script:KernJob.signatur) {
        $Script:KernJob.signatur = $signatur
        $m.befund = Get-KernBefund $m.stand $m.whea $m.werte $m.tmax
    }
}

function Step-Kernmessung {
    $job = $Script:KernJob
    if ($null -eq $job) { return }
    $jetzt = [DateTime]::Now
    if (($jetzt - $job.gelesenUm).TotalMilliseconds -lt 500) { return }
    $job.gelesenUm = $jetzt
    Update-KernStand
    if ($Script:KernMess.stand) { Update-KernTemperatur $Script:KernMess.stand.last }
    if ($null -eq $job.merkerUm -or ($jetzt - $job.merkerUm).TotalSeconds -ge 10) { Write-KernMerker }
    if (($jetzt - $job.wheaUm).TotalSeconds -ge 5) { $job.wheaUm = $jetzt; Add-KernWhea }
    $beendet = $true
    try { $beendet = $job.prozess.HasExited } catch { }
    if (-not $beendet) {
        $ueberfaellig = ($jetzt - $job.start).TotalMinutes -gt ([int]$Script:KernMess.minuten + 10)
        if ($ueberfaellig) { Write-Ereignis 'warnung' 'Kernmessung: deutlich länger als geplant, sie wird beendet.' }
        if ($ueberfaellig -or ($job.stoppUm -and ($jetzt - $job.stoppUm).TotalSeconds -gt 10)) {
            $job.stoppUm = $jetzt
            Stop-JobProzess $job
            Complete-Kernmessung
        }
        return
    }
    Complete-Kernmessung
}

# Zeit, Takt und Fehler je Einheit ins Protokoll
function Write-KernLog($stand) {
    $je = Get-KernZaehler $stand
    foreach ($k in @($je.Keys | Sort-Object { [int]$_ })) {
        $e = $je[$k]
        for ($l = 0; $l -lt 2; $l++) {
            $z = Get-KernSumme $e.zeit ($l * 8) ($l * 8 + 7)
            if ($z -le 0) { continue }
            $teile = @(for ($s = 0; $s -lt 8; $s++) { $p = $l * 8 + $s; $mhz = 0; if ([double]$e.gewicht[$p] -gt 0) { $mhz = [int][Math]::Round([double]$e.takt[$p] / [double]$e.gewicht[$p]) }; (Get-KernAbschnitt ($s + 1)) + ' ' + $mhz + ' MHz ' + [int]$e.n[$p] })
            Write-Log 'info' ('Kernmessung ' + (Get-EinheitName ([int]$k)) + $(if ($l) { ' unter Volllast' } else { ' allein' }) + ', ' + $z.ToString('0', $Script:Deutsch) + ' s (Takt und Fehler): ' + ($teile -join ', '))
        }
    }
    $v = Get-KernVolllast $stand
    if ($v) { Write-Log 'info' ('Kernmessung Volllast: ' + (Format-Vollzeit $v) + ' mit vollem Takt (' + (Format-Arttakt $v.takt) + ')') }
}

function Complete-Kernmessung {
    $job = $Script:KernJob
    $m = $Script:KernMess
    if ($null -eq $job) { return }
    try { Add-KernWhea } catch { }
    try { Update-KernStand } catch { }
    $code = $null
    try { $code = $job.prozess.ExitCode } catch { }
    try { $job.prozess.Dispose() } catch { }
    $Script:KernJob = $null
    Remove-Item -LiteralPath ($job.statusPfad + '.stopp') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $Pfade.KernLauf -Force -ErrorAction SilentlyContinue
    $zustand = ''
    if ($m.stand) { $zustand = [string]$m.stand.zustand }
    if ($zustand -eq 'fertig') { $m.status = 'fertig' }
    elseif ($zustand -eq 'haenger') { $m.status = 'haenger'; $m.meldung = 'Ein Kern kam nicht mehr weiter, die Messung endete dort.' }
    elseif ($zustand -eq 'abgebrochen' -or $job.stoppUm) { $m.status = 'abgebrochen' }
    else {
        $letzter = Read-Json $job.statusPfad
        if ($letzter -and [string]$letzter.zustand -eq 'stoerung' -and $letzter.meldung) { $m.status = 'stoerung'; $m.meldung = [string]$letzter.meldung }
        elseif ($m.stand -and [int]$m.stand.abschnitt -gt 0) { $m.status = 'programmabsturz'; $m.meldung = 'Das Prüfprogramm stürzte ab (Exitcode ' + $code + ').' }
        else { $m.status = 'stoerung'; $m.meldung = 'Die Kernmessung wurde unerwartet beendet (Exitcode ' + $code + ').' }
    }
    Save-KernErgebnis
}

# Rechnet Befund und Vergleich fertig, speichert beides und meldet das Ergebnis. Auch nach einem Absturz.
function Save-KernErgebnis {
    $m = $Script:KernMess
    $sekunden = 0.0
    if ($m.stand) { $sekunden = [double]$m.stand.sekunden }
    $m.befund = Get-KernBefund $m.stand $m.whea $m.werte $m.tmax
    if ($m.status -eq 'absturz') { Add-KernAbsturz $m.befund $m.stand $m.bericht $m.werte }
    if ($m.status -eq 'programmabsturz') { Add-KernProgrammabsturz $m.befund $m.stand $m.werte }
    $ergebnis = [string]$m.status
    if ($ergebnis -eq 'fertig') { $ergebnis = 'ohne'; if (@($m.befund.stellen).Count -gt 0) { $ergebnis = 'befund' } }
    if ($ergebnis -eq 'programmabsturz') { $ergebnis = 'befund' }
    # Passt die Messung zum letzten Fehllauf?
    $bezug = Get-AktuellerBefund
    if ($bezug) {
        $wann = ConvertFrom-Zeitstempel $bezug.zeit
        $tag = ''
        if ($wann) { $tag = ' vom ' + $wann.ToString('dd.MM.', $Script:Invariant) }
        $gleich = @(@($m.befund.stellen) | Where-Object { $null -ne $_.kern -and @($bezug.kerne) -contains [int]$_.kern } | ForEach-Object { Get-EinheitName ([int]$_.kern) } | Select-Object -Unique)
        if ($gleich.Count -gt 0) { $m.befund.hinweise = @('Das passt zum Lauf' + $tag + ': Auch dort fiel ' + ($gleich -join ' und ') + ' auf.') + @($m.befund.hinweise) }
        elseif ($ergebnis -eq 'ohne' -and @(@($bezug.stellen) | Where-Object { $_.zweifel -or [string]$_.id -eq 'ram' }).Count -gt 0) {
            $m.befund.hinweise = @('Der Lauf' + $tag + ' fiel nur in Tests mit großem Speicher auf. Ohne RAM rechnen die Kerne jetzt fehlerfrei, der Weg zum RAM wird damit wahrscheinlicher. Bewiesen ist es nicht: Mit schnellem RAM kann derselbe Kern mehr Spannung brauchen als ohne. Links auf „Weg der Daten“ gehen und dort messen.') + @($m.befund.hinweise)
        }
    }
    $eintrag = @{
        id = $m.id; zeit = $m.zeit; stufe = $m.stufe; minuten = $m.minuten; runden = $m.runden; ergebnis = $ergebnis; sekunden = $sekunden; auswahl = $m.auswahl; werte = $m.werte; stand = $m.stand; whea = @($m.whea)
        tmax = $m.tmax; watt = $m.watt; befund = $m.befund; vergleichMit = $m.vergleichMit; aenderung = $m.aenderung; vergleich = $null; meldung = $m.meldung; bericht = $m.bericht
    }
    if ($m.vergleichMit -and ($ergebnis -eq 'absturz' -or $ergebnis -eq 'haenger' -or $ergebnis -eq 'ohne' -or $ergebnis -eq 'befund' -or ($ergebnis -eq 'abgebrochen' -and $sekunden -ge 300))) {
        $vorher = Get-KernEintrag ([string]$m.vergleichMit)
        if ($vorher) { $m.vergleich = Get-KernVergleich $vorher $eintrag $m.aenderung; $eintrag.vergleich = $m.vergleich }
    }
    Write-KernLog $m.stand
    if ($m.status -ne 'stoerung') { Save-KernEintrag $eintrag } else { $Script:KernVersion++ }
    $dauer = Format-Hms $sekunden
    switch ($ergebnis) {
        'ohne'        {
            $v = Get-KernVolllast $m.stand
            $text = 'Kernmessung ohne Fehler beendet nach ' + $dauer
            if ($v -and [double]$v.sekunden -ge 60 -and @($v.teile).Count -gt 0) { $text += ', unter Volllast ' + (Format-Vollzeit $v) + ' mit vollem Takt' }
            Write-Ereignis 'ok' ($text + '.')
        }
        'befund'      { Write-Ereignis 'warnung' ('Kernmessung beendet nach ' + $dauer + ': ' + $m.befund.satz + '. ' + (@($m.befund.stellen | ForEach-Object { [string]$_.name + ' ' + [int]$_.zahl }) -join ', ') + '.') }
        'haenger'     { Write-Ereignis 'fehler' ('Kernmessung nach ' + $dauer + ' beendet, ein Kern hing: ' + $m.befund.satz + '.') }
        'abgebrochen' { Write-Ereignis 'warnung' ('Kernmessung abgebrochen nach ' + $dauer + '. ' + $m.meldung) }
        'absturz'     { Write-Ereignis 'fehler' ('Kernmessung: ' + $m.befund.satz + ' nach ' + $dauer + '. ' + $m.meldung) }
        default       { Write-Ereignis 'fehler' ('Kernmessung: ' + $m.meldung) }
    }
    if ($m.vergleich) { Write-Ereignis 'info' ('Gegenprobe ' + (Format-KernAenderung $m.aenderung) + ': ' + $m.vergleich.satz + '. ' + $m.vergleich.text) }
}

# Stürzt das ganze Prüfprogramm ab, war es der Kern, der gerade allein rechnete.
function Add-KernProgrammabsturz($befund, $stand, $werte) {
    $k = -1
    if ([int]$stand.last -eq 0 -and [int]$stand.lp -ge 0) { $k = Get-DiagnoseEinheit ([int]$stand.lp) }
    $wo = 'im Abschnitt „' + (Get-KernAbschnitt ([int]$stand.abschnitt)) + '“'
    if ($k -ge 0) {
        $wt = Format-KernWert $werte $k
        $x = New-CpuStelle ('kern' + $k) (Get-EinheitName $k) $k
        if ($wt) { $x.name += ' bei ' + $wt }
        $x.last = $false
        $x.rat = @(Expand-CpuRat (Get-KernRat $k $wt $false $false 0 0))
        $x.text = @('Das Prüfprogramm stürzte ' + $wo + ' ab, während dieser Kern allein rechnete.')
    } else {
        $x = New-CpuStelle 'vollabsturz' 'Absturz unter Volllast'
        $x.rat = @(Expand-CpuRat @('llc', 'grenzen'))
        $x.text = @('Das Prüfprogramm stürzte ' + $wo + ' ab, während alle Kerne rechneten. Welcher es war, ist nicht zu erkennen.')
    }
    $x.staerke = 'deutlich'
    $x.zahl = 1
    $befund.stellen = @(,$x) + @(@($befund.stellen) | Where-Object { $null -eq $_.kern -or [int]$_.kern -ne $k })
    $befund.satz = Get-KernSatz $befund.stellen
}

function Stop-Kernmessung {
    $job = $Script:KernJob
    if ($null -eq $job -or $job.stoppUm) { return }
    $job.stoppUm = [DateTime]::Now
    try { [System.IO.File]::WriteAllText(($job.statusPfad + '.stopp'), '') } catch { Stop-JobProzess $job; Complete-Kernmessung }
}

function Write-KernMerker {
    $m = $Script:KernMess
    if ($null -eq $m -or $null -eq $Script:KernJob) { return }
    $Script:KernJob.merkerUm = [DateTime]::Now
    $merker = @{ beginn = (Format-Zeit $Script:KernJob.start); herz = (Get-Zeitstempel) }
    foreach ($name in @('id', 'zeit', 'stufe', 'runden', 'minuten', 'auswahl', 'werte', 'vergleichMit', 'aenderung', 'stand', 'whea', 'tmax', 'watt')) { $merker[$name] = $m[$name] }
    try { Write-Json $Pfade.KernLauf $merker } catch { }
}

# Beim Start: Liegt die Merkdatei noch, endete die Messung nicht regulär. Den letzten Schritt schreibt das Prüfprogramm am
# Schreibcache vorbei, er stimmt deshalb auch nach einem Absturz.
function Restore-KernNachStart {
    $m = Read-Json $Pfade.KernLauf
    if ($null -eq $m) { return }
    Remove-Item -LiteralPath $Pfade.KernLauf -Force -ErrorAction SilentlyContinue
    if (-not $m.id) { return }
    foreach ($name in @('zeit', 'herz', 'beginn')) { if ($m[$name] -is [DateTime]) { $m[$name] = Format-Zeit $m[$name] } }
    $herz = ConvertFrom-Zeitstempel $m.herz
    $beginn = ConvertFrom-Zeitstempel $m.beginn
    if ($null -eq $beginn) { $beginn = $herz }
    $statusPfad = Join-Path (Join-Path $Pfade.Arbeit 'kernmessung') 'status.json'
    try {
        $letzter = Read-Json $statusPfad
        if ($letzter -and $letzter.cpus -and ($null -eq $m.stand -or [double]$letzter.sekunden -ge [double]$m.stand.sekunden)) { $m.stand = Get-KernStandKurz $letzter }
    } catch { }
    try {
        $schritt = [string](Read-TextGeteilt ($statusPfad + '.schritt'))
        if ($schritt -match 'runde=(\d+) last=(\d) lp=(-?\d+) abschnitt=(\d) sekunden=([\d.]+)') {
            if ($null -eq $m.stand) { $m.stand = @{ zustand = 'laeuft'; runden = $m.runden; sekunden = 0.0; cpus = @() } }
            $m.stand.runde = [int]$Matches[1]; $m.stand.last = [int]$Matches[2]; $m.stand.lp = [int]$Matches[3]; $m.stand.abschnitt = [int]$Matches[4]
            $s = [double]::Parse($Matches[5], $Script:Invariant)
            if ($s -gt [double]$m.stand.sekunden) { $m.stand.sekunden = $s }
        }
    } catch { }
    $bootzeit = $null
    try { $bootzeit = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime } catch { }
    $status = 'abgebrochen'
    $meldung = $Cpu.marke + ' wurde während der Kernmessung beendet.'
    $bericht = $null
    if ($bootzeit -and $herz -and $bootzeit -gt $herz) {
        $info = @{ unerwartet = $false; text = '' }
        if ($beginn) { $info = Get-AbsturzInfo $beginn }
        if ($info.unerwartet) {
            $status = 'absturz'; $meldung = ([string]$info.text).TrimEnd('.', ' ') + '.'
            try { $bericht = Get-AbsturzBericht $beginn } catch { Write-LogFehler 'warnung' ('Absturzbericht: ' + $_.Exception.Message) $_ }
        }
        else { $meldung = 'Windows wurde während der Kernmessung neu gestartet, ein Absturz ist nicht protokolliert.' }
    }
    $tmax = @(0.0, 0.0)
    if (@($m.tmax).Count -eq 2) { $tmax = @([double]@($m.tmax)[0], [double]@($m.tmax)[1]) }
    $Script:KernMess = @{
        id = [string]$m.id; zeit = [string]$m.zeit; status = $status; stufe = [string]$m.stufe; runden = [int]$m.runden; minuten = [int]$m.minuten
        auswahl = @(@($m.auswahl) | Where-Object { $null -ne $_ }); werte = $m.werte; vergleichMit = [string]$m.vergleichMit; aenderung = $m.aenderung; stand = $m.stand; whea = @($m.whea | Where-Object { $null -ne $_ }); tmax = $tmax; watt = [double]$m.watt
        befund = $null; vergleich = $null; meldung = $meldung; bericht = $bericht; beispiele = 0
    }
    Save-KernErgebnis
}

# ---------------------------------------------------------------- Für die Oberfläche

# Alle Läufe mit Fehlschlägen, der jüngste zuerst, und die Tests des gewählten
function Get-LaufListe {
    $je = @{}
    $folge = @()
    foreach ($f in @($Script:Fehlschlaege.liste.ToArray())) {
        $id = [string]$f.lauf
        if (-not $je.ContainsKey($id)) { $je[$id] = @{ id = $id; modus = [string]$f.modus; beginn = [string]$f.zeit; zeit = [string]$f.zeit; fehler = 0; grenzen = 0; waerme = 0; kerne = @() }; $folge += $id }
        $l = $je[$id]
        $l.zeit = [string]$f.zeit
        if ([string]$f.typ -eq 'WAERME') { $l.waerme++ } elseif ([string]$f.phase -eq 'suche') { $l.grenzen++ } else { $l.fehler++; if ($null -ne $f.kern -and @($l.kerne) -notcontains (Get-EinheitName ([int]$f.kern))) { $l.kerne = @($l.kerne) + (Get-EinheitName ([int]$f.kern)) } }
    }
    $liste = @(foreach ($id in $folge) { $je[$id] })
    return @($liste | Sort-Object { [string]$_.zeit } -Descending)
}

function Get-LaufTests([string]$laufId) {
    return @(foreach ($f in @($Script:Fehlschlaege.liste.ToArray())) {
        if ([string]$f.lauf -ne $laufId) { continue }
        $name = 'unbekannt'
        if ($null -ne $f.kern) { $name = Get-EinheitName ([int]$f.kern) }
        $mv = 0
        if ($f.messwerte) { $mv = [int]$f.messwerte.vid }
        @{ zeit = [string]$f.zeit; name = $name; lp = $f.lp; vid = $mv; wert = [string]$f.wertText; phase = [string]$f.phase; typ = [string]$f.typ; test = [string](Get-TestProfil $f).name; abschnitt = [string]$f.abschnitt; takt = [int]$f.takt; tmax = [double]$f.tmax; watt = [double]$f.pmax; dauer = [int]$f.dauer; grund = [string]$f.grund }
    })
}

# Der erste Fehler eines RAM-Tests in Worten: Wie viele der 64 Bits waren gekippt?
function Get-BitText([string]$erwartet, [string]$gelesen) {
    if ($erwartet -notmatch '^[0-9A-Fa-f]{1,16}$' -or $gelesen -notmatch '^[0-9A-Fa-f]{1,16}$') { return '' }
    $anders = [Convert]::ToInt64($erwartet, 16) -bxor [Convert]::ToInt64($gelesen, 16)
    $bits = @(0..63 | Where-Object { (($anders -shr $_) -band 1) -eq 1 })
    if ($bits.Count -eq 0) { return '' }
    if ($bits.Count -eq 1) { return ('Im ersten Fehler war ein einzelnes Bit gekippt, Bit ' + $bits[0] + ' auf Datenleitung ' + ($bits[0] % (Get-LeitungZahl)) + '. Das passt zu einer Leitung mit wenig Reserve oder einer schwachen Zelle.') }
    if ($bits.Count -le 8) { return ('Im ersten Fehler waren ' + $bits.Count + ' Bits gekippt. Das passt zu einzelnen Datenleitungen oder schwachen Zellen.') }
    return ('Im ersten Fehler waren ' + $bits.Count + ' von 64 Bits falsch. Das passt zu einem Befehl oder einer Adresse, die nicht richtig ankam.')
}

# Was zuletzt gegen den RAM oder den Weg dorthin sprach: RAM-Test, Stresstest für NGU und D2D, Läufe in Tests mit großem
# Speicher. Je Quelle zählt der jüngste Eintrag, höchstens 30 Tage alt; ist er bestanden, steht hier nichts.
function Get-RamAnlass {
    $liste = @()
    $ab = [DateTime]::Now.AddDays(-30)
    $l = @(@((Read-Json $Pfade.RamTests).laeufe) | Where-Object { $null -ne $_ -and @('bestanden', 'fehler', 'absturz') -contains [string]$_.ergebnis })
    if ($l.Count -gt 0) {
        $t = $l[$l.Count - 1]
        $zeit = ConvertFrom-Zeitstempel $t.zeit
        if ($zeit -and $zeit -gt $ab) {
            if ([string]$t.ergebnis -eq 'fehler') {
                $text = [string][long]$t.fehler + ' Fehler in ' + (Format-Hms ([double]$t.sekunden)) + '.'
                if ($t.ersterFehler) { $bits = Get-BitText ([string]$t.ersterFehler.erwartet) ([string]$t.ersterFehler.gelesen); if ($bits) { $text += ' ' + $bits }; if ($t.ersterFehler.riegel) { $text += ' Er lag auf ' + (Format-RiegelOrt $t.ersterFehler.riegel) + '.' } }
                $liste += ,@{ was = 'RAM-Test'; zeit = [string]$t.zeit; text = $text; lauf = [string]$t.id }
            } elseif ([string]$t.ergebnis -eq 'absturz') { $liste += ,@{ was = 'RAM-Test'; zeit = [string]$t.zeit; text = 'Der PC stürzte dabei ab.'; lauf = [string]$t.id } }
        }
    }
    if ($Cpu.intel) {
        $l = @(@((Read-Json $Pfade.Fabric).eintraege) | Where-Object { $null -ne $_ -and $null -ne $_.stabil -and @('stabil', 'rechenfehler', 'datenfehler', 'whea', 'programmabsturz', 'absturz') -contains [string]$_.stabil.ergebnis })
        if ($l.Count -gt 0) {
            $t = $l[$l.Count - 1]
            $zeit = ConvertFrom-Zeitstempel $t.zeit
            $text = @{ datenfehler = 'Der RAM-Test darin fand verfälschte Daten.'; whea = 'Windows meldete dabei einen Hardwarefehler.'; programmabsturz = 'Das Prüfprogramm stürzte dabei ab.'; absturz = 'Der PC stürzte dabei ab.' }[[string]$t.stabil.ergebnis]
            if ([string]$t.stabil.ergebnis -eq 'rechenfehler') { $text = 'Rechenfehler' + $(if ($t.stabil.lpName) { ' auf ' + [string]$t.stabil.lpName } else { '' }) + '.' }
            if ($text -and $zeit -and $zeit -gt $ab) { $liste += ,@{ was = 'Stresstest für NGU und D2D'; zeit = [string]$t.zeit; text = $text; lauf = [string]$t.id } }
        }
    }
    $b = Get-AktuellerBefund
    if ($b) {
        $zeit = ConvertFrom-Zeitstempel $b.zeit
        $weg = @(@($b.stellen) | Where-Object { $_.zweifel -or @('ram', 'weg-controller', 'weg-fabric') -contains [string]$_.id })
        $satz = [string]$b.satz + '. Mehr dazu unter „Fehlgeschlagener Lauf“.'
        # „NGU und D2D“ und RAM-Test stehen schon da, dort kommt der Befund dazu.
        if (@('fabric', 'ramtest') -contains [string]$b.modus) { foreach ($x in $liste) { if ([string]$x.lauf -eq [string]$b.lauf) { $x.text += ' Befund: ' + $satz } } }
        elseif ($weg.Count -gt 0 -and $zeit -and $zeit -gt $ab) { $liste += ,@{ was = 'Lauf auf dem Prüfstand'; zeit = [string]$b.zeit; text = $satz; lauf = [string]$b.lauf } }
    }
    return $liste
}

# Alles für die Seite. $lauf: Kennung des Laufs, der angezeigt werden soll, leer = der jüngste.
function Get-KernDaten([string]$laufId) {
    $laeufe = @(Get-LaufListe)
    if (-not $laufId -or @($laeufe | Where-Object { [string]$_.id -eq $laufId }).Count -eq 0) { $laufId = Get-LetzterFehllauf }
    $befund = $null
    if ($laufId -and $laufId -eq (Get-LetzterFehllauf)) { $befund = Get-AktuellerBefund } elseif ($laufId) { $befund = Get-LaufBefund $laufId }
    $abschnitte = @(1..8 | ForEach-Object { Get-KernAbschnitt $_ })
    # Die Zahlen je Kern zeigt die Seite nur von der jüngsten Messung.
    $messungen = @(Read-KernLaeufe)
    if ($messungen.Count -gt 0) { $messungen[$messungen.Count - 1].volllast = Get-KernVolllast $messungen[$messungen.Count - 1].stand }
    for ($i = 0; $i -lt $messungen.Count - 1; $i++) { if ($messungen[$i].stand) { $messungen[$i].stand.cpus = @() } }
    return @{ laeufe = $laeufe; lauf = $laufId; befund = $befund; tests = @(Get-LaufTests $laufId); messungen = $messungen; hebel = @(Get-CpuHebel); abschnitte = $abschnitte; anlass = @(Get-RamAnlass) }
}

# Die letzten Abstürze dieses PCs und was darüber bekannt ist, auch die außerhalb von StepOC. Dauert ein paar Sekunden,
# deshalb nur auf Wunsch oder beim ersten Öffnen der Seite.
function Get-KernSpuren {
    $liste = @()
    $ereignisse = @()
    try { $ereignisse = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = [DateTime]::Now.AddDays(-30) } -MaxEvents 6 -ErrorAction Stop) } catch { }
    foreach ($e in $ereignisse) {
        $b = $null
        try { $b = Get-AbsturzBericht ($e.TimeCreated.AddSeconds(-90)) } catch { Write-LogFehler 'warnung' ('Absturzbericht: ' + $_.Exception.Message) $_ }
        if ($null -eq $b) { continue }
        # Lief gerade ein Test von StepOC?
        $dabei = ''
        foreach ($f in @($Script:Fehlschlaege.liste.ToArray())) { if ($f.bericht -and [string]$f.bericht.zeit -eq [string]$b.zeit) { $dabei = 'während eines Laufs' } }
        foreach ($m in @(Read-KernLaeufe)) { if ($m.bericht -and [string]$m.bericht.zeit -eq [string]$b.zeit) { $dabei = 'während der Kernmessung' } }
        $liste += ,@{ zeit = [string]$b.zeit; art = [string]$b.art; name = [string]$b.name; text = @($b.text); crashlog = [bool]$b.crashlog; dabei = $dabei }
    }
    $n = $Script:Neustart
    $quelle = ''
    if ($n) { $quelle = [string]$n.quelle }
    $log = @($liste | Where-Object { $_.crashlog }).Count
    return @{ abstuerze = $liste; quelle = $quelle; crashlog = $log; whea = (Get-DiagnoseSpuren).text; zeit = Get-Zeitstempel }
}

function Get-KernInfo {
    $kurz = $null
    $b = $null
    if ($Script:Fehlschlaege) { $b = Get-AktuellerBefund }
    if ($b) { $kurz = @{ lauf = [string]$b.lauf; zeit = [string]$b.zeit; satz = [string]$b.satz; anzahl = [int]$b.anzahl; kerne = @($b.kerne) } }
    $m = $Script:KernMess
    $info = $null
    if ($m) {
        if ($null -eq $m.volllast) { $m.volllast = Get-KernVolllast $m.stand }
        $info = @{
            id = $m.id; zeit = $m.zeit; status = $m.status; stufe = $m.stufe; runden = $m.runden; minuten = $m.minuten; auswahl = $m.auswahl; werte = $m.werte; vergleichMit = $m.vergleichMit; aenderung = $m.aenderung
            stand = $m.stand; volllast = $m.volllast; whea = @($m.whea); tmax = $m.tmax; watt = $m.watt; befund = $m.befund; vergleich = $m.vergleich; meldung = $m.meldung; bericht = $m.bericht
            stoppt = ($null -ne $Script:KernJob -and $null -ne $Script:KernJob.stoppUm)
        }
    }
    return @{ messung = $info; fehlschlag = $kurz }
}

# ============================================================== Laufbuch

# Fehler allein sagen wenig, erst die Zeit ohne Fehler zeigt, wie stabil eine Einstellung ist. Deshalb trägt jeder Test hier ein,
# wie lange er mit welcher Einstellung lief und wie er ausging: Einzeltests und Volllast auf dem Prüfstand, die Blöcke von „NGU
# und D2D“ und der RAM-Test. Bei Intel kommen Spannung, Takt und Temperatur je Kern unter Last dazu.
#   eintraege       je Lauf, Test und Einstellung einer: Sekunden, Fehler, ausgefallene Kerne, Messwerte je Einheit
#   einstellungen   was dabei galt. Zwei Läufe gehören nur zusammen, wenn alles Bekannte gleich ist.
#   spannungen      Werte aus dem BIOS. Bei Intel liest StepOC, was es kann (gelesen), den Rest trägt der Nutzer ein: Er gilt bis zur
#                   nächsten Änderung. Was im BIOS auf Auto steht, führt eine Einstellung unter auto.
#   trainings       Abdrücke des RAM-Trainings, die letzten zwölf
$Script:BuchListen = @('eintraege', 'einstellungen', 'trainings')

function Read-Laufbuch {
    $b = @{ spannungen = @{}; spannungenZeit = ''; gelesen = @(); uebernommen = $false; diagnosen = $false; fluechtig = @(); trainingNr = 0 }
    foreach ($name in $Script:BuchListen) { $b[$name] = New-Object System.Collections.ArrayList }
    $d = Read-Json $Pfade.Laufbuch
    if ($d -is [hashtable]) {
        foreach ($name in $Script:BuchListen) { foreach ($x in @($d[$name])) { if ($x -is [hashtable]) { [void]$b[$name].Add($x) } } }
        if ($d.spannungen -is [hashtable]) { $b.spannungen = $d.spannungen }
        $b.spannungenZeit = [string]$d.spannungenZeit
        $b.gelesen = @(@($d.gelesen) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $b.uebernommen = [bool]$d.uebernommen
        $b.diagnosen = [bool]$d.diagnosen
        $b.fluechtig = @(@($d.fluechtig) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
        $b.trainingNr = [int]$d.trainingNr
    }
    $Script:Buch = $b
}

function Save-Laufbuch {
    $b = $Script:Buch
    # Einzeltests vom Ausloten sind viele und zählen nur für die Grenze je Kern: Sie sollen die langen Läufe nicht verdrängen.
    foreach ($art in @($true, $false)) {
        $grenze = 500
        if ($art) { $grenze = 300 }
        $gleiche = @($b.eintraege.ToArray() | Where-Object { ([string]$_.quelle -eq 'einzel') -eq $art })
        for ($i = 0; $i -lt $gleiche.Count - $grenze; $i++) { $b.eintraege.Remove($gleiche[$i]) }
    }
    while ($b.trainings.Count -gt 12) { $b.trainings.RemoveAt(0) }
    # Worauf kein Eintrag mehr verweist, fällt weg.
    $nummern = @{}
    foreach ($e in $b.eintraege) { $nummern[[string]$e.nr] = $true }
    if ($Script:BuchTest) { $nummern[[string]$Script:BuchTest.nr] = $true }
    foreach ($x in @($b.einstellungen.ToArray())) { if (-not $nummern.ContainsKey([string]$x.nr)) { $b.einstellungen.Remove($x) } }
    $inhalt = @{ spannungen = $b.spannungen; spannungenZeit = $b.spannungenZeit; gelesen = @($b.gelesen); uebernommen = $b.uebernommen; diagnosen = $b.diagnosen; fluechtig = @($b.fluechtig); trainingNr = $b.trainingNr }
    foreach ($name in $Script:BuchListen) { $inhalt[$name] = @($b[$name].ToArray()) }
    try { Write-Json $Pfade.Laufbuch $inhalt } catch { Write-LogFehler 'warnung' ('Das Laufbuch ließ sich nicht speichern: ' + $_.Exception.Message) $_ }
    $Script:BuchVersion++
}

# ---------------------------------------------------------------- Einstellung

# RAM-Timings und bei AMD die gelesenen Spannungen. Sie ändern sich nur mit einem Neustart, gelesen wird deshalb einmal.
function Get-BuchRam {
    if ($null -ne $Script:BuchRam) { return $Script:BuchRam }
    $x = @{ timings = ''; alle = ''; fclk = $null; spannungen = @{} }
    $s = $null
    try { $s = Get-RamEinstellung } catch { }
    if ($s -and $s.timings) {
        $t = $s.timings
        $x.timings = (@(foreach ($name in @('CL', 'RCDRD', 'RP', 'RAS')) { if ($null -ne $t[$name]) { [string]$t[$name] } else { '?' } }) -join '-')
        # Was das Board beim Training selbst findet (PHY…), gehört nicht zur Einstellung.
        $x.alle = (@(foreach ($name in @($t.Keys | Where-Object { [string]$_ -notmatch '^(PHY|Frequency)' } | Sort-Object)) { [string]$name + '=' + [string]$t[$name] }) -join ' ')
        if ($null -ne $s.FCLK) { $x.fclk = [int][Math]::Round([double]$s.FCLK) }
        if (-not $Cpu.intel) { $v = Get-DiagnoseSpannungen; foreach ($k in @($v.Keys)) { $x.spannungen[$k] = [Math]::Round([double]$v[$k], 2) } }
        $Script:BuchRam = $x
    }
    return $x
}

function Get-BuchEinstellung {
    $u = Get-TestUmfeld
    $r = Get-BuchRam
    $w = Get-KernWerte $false
    $e = @{ nr = 0; seit = (Get-Zeitstempel); ramTakt = [int]$u.ramTakt; ngu = $u.ngu; d2d = $u.d2d; fclk = $r.fclk; timings = $r.timings; alleTimings = $r.alle; takte = @($w.einheiten); gemessen = [bool]$w.gemessen; aufschlag = $w.aufschlag; fmax = $w.fmax; spannungen = @{} }
    $v = $r.spannungen
    if ($Cpu.intel) { $v = $Script:Buch.spannungen; if ($Script:Volt.bios) { $e.auto = @($Script:Volt.auto) } }
    foreach ($k in @($v.Keys)) { $e.spannungen[$k] = $v[$k] }
    $live = Get-LiveVolt
    if ($live.Count -gt 0) { $e.sensor = $live }
    return $e
}

function Get-BuchKennung($e) {
    $v = @(foreach ($k in @($e.spannungen.Keys | Sort-Object)) { [string]$k + '=' + ([double]$e.spannungen[$k]).ToString('0.000', $Script:Invariant) }) -join ','
    foreach ($k in @(@($e.auto) | Where-Object { $_ } | Sort-Object)) { $v += ',' + $k + '=auto' }
    return (@([string][int]$e.ramTakt, [string]$e.ngu, [string]$e.d2d, [string]$e.fclk, [string]$e.alleTimings, [string]$e.aufschlag, [string]$e.fmax, $v) -join '|')
}

# Gleicher Takt je Einheit? Ist er nur gemessen und nicht ausgelesen, zählt eine Stufe Unterschied noch als gleich.
function Test-BuchTakte($a, $b) {
    $x = @($a.takte); $y = @($b.takte)
    if ($x.Count -ne $y.Count) { return $false }
    $spiel = 0
    if ($a.gemessen -or $b.gemessen) { $spiel = 1 }
    for ($i = 0; $i -lt $x.Count; $i++) { if ([Math]::Abs([int]$x[$i] - [int]$y[$i]) -gt $spiel) { return $false } }
    return $true
}

# Gemessene Spannungen, die sich zwischen zwei Einstellungen geändert haben. Sie zählen nur, wo der Wert aus dem BIOS fehlt, und erst ab
# 20 mV: Der Sensorchip misst in Stufen bis 18 mV, und dieselbe Spannung springt schon einmal zwischen zweien hin und her.
function Get-BuchSensorWechsel($a, $b) {
    if ($a.sensor -isnot [hashtable] -or $b.sensor -isnot [hashtable]) { return @() }
    return @(foreach ($k in @($a.sensor.Keys | Sort-Object)) {
        if ($null -eq $a.sensor[$k] -or $null -eq $b.sensor[$k] -or $null -ne $a.spannungen[$k] -or $null -ne $b.spannungen[$k]) { continue }
        if ([Math]::Abs([double]$a.sensor[$k] - [double]$b.sensor[$k]) -gt 0.02) { [string]$k }
    })
}

# Nummer einer Einstellung, eine neue kommt dazu.
function Get-BuchNr($e) {
    $kennung = Get-BuchKennung $e
    $hoch = 0
    foreach ($x in $Script:Buch.einstellungen) {
        if ((Get-BuchKennung $x) -eq $kennung -and (Test-BuchTakte $x $e) -and @(Get-BuchSensorWechsel $x $e).Count -eq 0) {
            # Einstellungen aus der Zeit vor 0.51.2 kennen keine Messwerte, bis 0.51.4 keine Werte aus dem Prozessor.
            if ($x.sensor -isnot [hashtable] -and $e.sensor -is [hashtable]) { $x.sensor = $e.sensor }
            elseif ($e.sensor -is [hashtable]) { foreach ($k in @($e.sensor.Keys)) { if ($null -eq $x.sensor[$k]) { $x.sensor[$k] = $e.sensor[$k] } } }
            return [int]$x.nr
        }
        if ([int]$x.nr -gt $hoch) { $hoch = [int]$x.nr }
    }
    $e.nr = $hoch + 1
    [void]$Script:Buch.einstellungen.Add($e)
    return [int]$e.nr
}

function Get-BuchEinstellungNr([int]$nr) {
    foreach ($x in $Script:Buch.einstellungen) { if ([int]$x.nr -eq $nr) { return $x } }
    return $null
}

# Werte aus dem BIOS ändern sich nur mit einem Neustart. Was der Nutzer jetzt einträgt, galt also schon für alles, was seit dem
# letzten lief, und kommt dort nachträglich dazu. Rückgabe: ob sich damit etwas geändert hat
function Update-BuchSeitStart($werte) {
    $boot = Get-BuchBoot
    if (-not $boot) { return $false }
    $neu = @{}
    $anders = $false
    foreach ($e in @($Script:Buch.eintraege.ToArray())) {
        if ([string]$e.boot -ne $boot) { continue }
        $nr = [string][int]$e.nr
        if (-not $neu.ContainsKey($nr)) {
            $neu[$nr] = [int]$e.nr
            $alt = Get-BuchEinstellungNr ([int]$e.nr)
            if ($alt) { $x = $alt.Clone(); foreach ($k in @($werte.Keys)) { $x[$k] = $werte[$k] }; $neu[$nr] = Get-BuchNr $x }
        }
        if ([int]$e.nr -ne [int]$neu[$nr]) { $e.nr = $neu[$nr]; $anders = $true }
    }
    return $anders
}

# Spannungen aus dem BIOS, von Hand eingetragen. Gelesenes geht vor, und was dort auf Auto steht, hat keinen Wert.
function Set-BuchSpannungen($werte, [bool]$seitStart = $true) {
    if (-not $Cpu.intel) { return }
    $neu = @{}
    foreach ($s in @(Get-DiagnoseSchienen)) {
        if (@($Script:Volt.auto) -contains [string]$s.id) { continue }
        $volt = Get-FabricSpannung $werte[[string]$s.id] ([string]$s.name)
        if ($null -ne $volt) { $neu[[string]$s.id] = $volt }
    }
    foreach ($k in @($Script:Volt.gelesen.Keys)) { $neu[[string]$k] = $Script:Volt.gelesen[$k] }
    $Script:Buch.spannungen = $neu
    $Script:Buch.spannungenZeit = Get-Zeitstempel
    if ($seitStart) { $null = Update-BuchSeitStart (Get-BuchGelesen $neu) }
    Save-Laufbuch
}

# Einzelne Werte, die der Nutzer an anderer Stelle nennt: in der Gegenprobe oder unter „NGU und D2D“
function Update-BuchSpannungen($werte) {
    if (-not $Cpu.intel -or $null -eq $Script:Buch) { return }
    $neu = @{}
    foreach ($k in @($Script:Buch.spannungen.Keys)) { $neu[$k] = $Script:Buch.spannungen[$k] }
    $anders = $false
    foreach ($k in @($werte.Keys)) { if ($null -ne $werte[$k] -and ($null -eq $neu[$k] -or [Math]::Abs([double]$neu[$k] - [double]$werte[$k]) -gt 0.0005)) { $neu[$k] = [double]$werte[$k]; $anders = $true } }
    if ($anders) { Set-BuchSpannungen $neu }
}

# Startzeit von Windows. Sie verschiebt sich beim Stellen der Uhr ein wenig: Bis zwei Minuten Abstand gilt die schon gemerkte.
function Get-BuchBoot {
    if ($null -eq $Script:BuchBoot) {
        $Script:BuchBoot = [string](Get-BootZeit)
        $jetzt = ConvertFrom-Zeitstempel $Script:BuchBoot
        if ($jetzt) {
            foreach ($e in $Script:Buch.eintraege) {
                $alt = ConvertFrom-Zeitstempel $e.boot
                if ($alt -and [Math]::Abs(($alt - $jetzt).TotalMinutes) -le 2) { $Script:BuchBoot = [string]$e.boot; break }
            }
        }
    }
    return $Script:BuchBoot
}

# ---------------------------------------------------------------- RAM-Training

# Merkt sich, was das Board beim RAM-Training gefunden hat, soweit es lesbar ist (nur Arrow Lake): die RTL, also wie lange
# Lesedaten unterwegs sind, und die Einstellungen der RAM-Chips. Was der Speichercontroller in sich selbst einstellt, bleibt
# unsichtbar. Rückgabe: laufende Nummer des Trainings, 0 ohne Zugriff.
function Update-RamTraining {
    if (-not $Cpu.intel -or $null -eq $Script:Buch -or (Get-CpuModell) -ne 198) { return 0 }
    try {
        $null = Get-IntelSpeicher
        $neu = ConvertTo-Tabelle ([IntelSpeicher]::Training())
    } catch { return 0 }
    if (-not $neu.rtl) { return 0 }
    $b = $Script:Buch
    $boot = Get-BuchBoot
    $ohne = @{}
    foreach ($s in @(@($b.fluechtig) + @($neu.fluechtig))) { if ($null -ne $s) { $ohne[[string][int]$s] = $true } }
    $letztes = $null
    if ($b.trainings.Count -gt 0) { $letztes = $b.trainings[$b.trainings.Count - 1] }
    # Solange Windows läuft, trainiert das Board nicht neu. Was sich trotzdem ändert, ist kein Trainingswert und zählt nie wieder.
    if ($letztes -and [string]$letztes.boot -eq $boot -and [string]$letztes.rtl -eq [string]$neu.rtl) {
        $anders = @([IntelSpeicher]::Unterschiede([string]$letztes.roh, [string]$neu.roh))
        if ($anders.Count -le 40) { foreach ($s in $anders) { $ohne[[string][int]$s] = $true } }
    }
    $treffer = $null
    for ($i = $b.trainings.Count - 1; $i -ge 0 -and $null -eq $treffer; $i--) {
        $x = $b.trainings[$i]
        if ([string]$x.rtl -eq [string]$neu.rtl -and (Get-TrainingAnders $x $neu $ohne) -eq 0) { $treffer = $x }
    }
    $wechsel = ($null -eq $letztes -or $null -eq $treffer -or [int]$treffer.nr -ne [int]$letztes.nr)
    $speichern = ($wechsel -or [string]$letztes.boot -ne $boot -or $ohne.Count -ne @($b.fluechtig).Count)
    $text = ''
    if ($null -eq $letztes) { $text = 'RAM-Training gelesen (RTL ' + $neu.rtl + '). Ab jetzt steht hier, wenn das Board neu trainiert.' }
    elseif (-not $wechsel) { $text = 'RAM-Training wie beim Test davor, soweit auslesbar (RTL ' + $neu.rtl + ').' }
    elseif ($treffer) { $zeit = ConvertFrom-Zeitstempel $treffer.zeit; $wann = ''; if ($zeit) { $wann = ' vom ' + $zeit.ToString('dd.MM.', $Script:Invariant) }; $text = 'RAM neu trainiert, das Ergebnis ist dasselbe wie schon einmal' + $wann + ', soweit auslesbar (RTL ' + $neu.rtl + ').' }
    else {
        $text = 'RAM neu trainiert seit dem Test davor (RTL ' + $neu.rtl
        if ([string]$letztes.rtl -ne [string]$neu.rtl) { $text += ' statt ' + $letztes.rtl }
        $zahl = Get-TrainingAnders $letztes $neu $ohne
        if ($zahl -gt 0) { $text += ', ' + $zahl + $(if ($zahl -eq 1) { ' Wert' } else { ' Werte' }) + ' der RAM-Chips anders' }
        $text += ').'
    }
    if ($null -eq $treffer) {
        $b.trainingNr = [int]$b.trainingNr + 1
        $treffer = @{ nr = $b.trainingNr; rtl = [string]$neu.rtl; roh = [string]$neu.roh; zeit = (Get-Zeitstempel); boot = $boot }
    } else { $b.trainings.Remove($treffer); $treffer.boot = $boot }
    [void]$b.trainings.Add($treffer)
    $b.fluechtig = @($ohne.Keys | ForEach-Object { [int]$_ } | Sort-Object)
    if ($speichern) { Save-Laufbuch }
    $kennung = $boot + '|' + $treffer.nr
    if ($Script:TrainingGemeldet -ne $kennung) { $Script:TrainingGemeldet = $kennung; Write-Ereignis 'info' $text }
    return [int]$treffer.nr
}

# Wie viele Werte zweier Abdrücke sich unterscheiden, ohne die flüchtigen Stellen
function Get-TrainingAnders($a, $b, $ohne) {
    return @(@([IntelSpeicher]::Unterschiede([string]$a.roh, [string]$b.roh)) | Where-Object { -not $ohne.ContainsKey([string][int]$_) }).Count
}

function Get-TrainingRtl([int]$nr) {
    foreach ($x in $Script:Buch.trainings) { if ([int]$x.nr -eq $nr) { return [string]$x.rtl } }
    return ''
}

# Lief der Lauf mit demselben Training wie der davor? Leer, wenn einer der beiden keinen Abdruck hat.
function Get-LaufTraining([string]$laufId) {
    if ($null -eq $Script:Buch) { return '' }
    $davor = 0; $hier = 0
    foreach ($e in $Script:Buch.eintraege) {
        if ([string]$e.id -eq $laufId) { $hier = [int]$e.training; break }
        if ([int]$e.training -gt 0) { $davor = [int]$e.training }
    }
    if ($hier -eq 0 -or $davor -eq 0) { return '' }
    if ($hier -eq $davor) { return 'RAM-Training wie im Lauf davor' }
    return 'RAM neu trainiert seit dem Lauf davor'
}

# ---------------------------------------------------------------- Tests eintragen

# Name eines Tests vom Prüfstand. Verglichen wird später nur gleicher Test mit gleichem Test.
function Get-BuchTestName([string]$stufe) {
    $einst = $Script:Lauf.einstellungen
    if ([string]$einst.programm -eq 'codetest') { return 'Code-Test' }
    if ($stufe -eq 'vt3') { return 'VT3' }
    if (-not $stufe -and [string]$einst.programm -eq 'prime95') { return ('Prime95 (' + [string]$einst.prime95.modus + ', ' + [string]$einst.prime95.fft + ')') }
    return ('y-cruncher (' + (@($einst.ycruncher.tests) -join ', ') + ')')
}

# Ein Test beginnt. $kern: geprüfte Einheit eines Einzeltests, sonst rechnen alle. $takte: Takt je Einheit, wenn der Lauf ihn setzt.
function Start-BuchTest([string]$id, [string]$quelle, [string]$test, $kern = $null, [string]$wert = '', $takte = $null) {
    $Script:BuchTest = $null
    # Einzeltests zählen nur für die Spannung je Kern, und die ist bei AMD nicht lesbar.
    if ($null -eq $Script:Buch -or ($quelle -eq 'einzel' -and -not $Cpu.intel)) { return }
    try {
        # Zuerst das Training: Es speichert womöglich das Laufbuch, und dabei fällt eine Einstellung ohne Eintrag weg.
        $training = Update-RamTraining
        $e = Get-BuchEinstellung
        if ($null -ne $takte) { $e.takte = @(foreach ($t in @($takte)) { [int]$t }); $e.gemessen = $false }
        # Beim Ausloten ändert sich der Wert von Test zu Test, er steht deshalb beim Eintrag und nicht in der Einstellung.
        if ($null -ne $kern) { $e.takte = @() }
        $jetzt = [DateTime]::Now
        $Script:BuchTest = @{ id = $id; quelle = $quelle; test = $test; kern = $kern; wert = $wert; start = $jetzt; ab = $jetzt.AddSeconds(6); herz = $jetzt; nr = (Get-BuchNr $e); training = $training; reihe = @{} }
        Write-BuchMerker
    } catch { $Script:BuchTest = $null; Write-LogFehler 'warnung' ('Laufbuch: ' + $_.Exception.Message) $_ }
}

# Merkdatei: Endet der Test mit einem Absturz, steht danach noch fest, was lief und wie lange.
function Write-BuchMerker {
    $t = $Script:BuchTest
    if ($null -eq $t) { return }
    $t.herz = [DateTime]::Now
    $m = @{ start = (Format-Zeit $t.start); herz = (Format-Zeit $t.herz); boot = (Get-BuchBoot); einstellung = (Get-BuchEinstellungNr ([int]$t.nr)) }
    foreach ($name in @('id', 'quelle', 'test', 'kern', 'wert', 'training', 'reihe')) { $m[$name] = $t[$name] }
    try { Write-Json $Pfade.LaufbuchOffen $m } catch { }
}

function Step-Buch { if ($Script:BuchTest -and ([DateTime]::Now - $Script:BuchTest.herz).TotalSeconds -ge 15) { Write-BuchMerker } }

# Alle 2 Sekunden, solange ein Test läuft: Spannung (VID), Takt und Temperatur der rechnenden Kerne. Gezählt wird, wie oft welcher
# Wert vorkam, daraus wird später der Median. In der Diagnose des RAM warten die Kerne meist, dort sagt er nichts.
function Add-BuchWerte($messung) {
    $t = $Script:BuchTest
    if ($null -eq $t -or [string]$t.quelle -eq 'diagnose' -or $null -eq $messung.vid -or [DateTime]::Now -lt $t.ab) { return }
    for ($i = 0; $i -lt [int]$Cpu.einheitenAnzahl; $i++) {
        if ($null -ne $t.kern -and [int]$t.kern -ne $i) { continue }
        foreach ($lp in @(Get-EinheitLps $i)) {
            $volt = [double]$messung.vid[$lp]
            if ($volt -le 0) { continue }
            $id = [string]$lp
            if (-not $t.reihe.ContainsKey($id)) { $t.reihe[$id] = @{ vid = @{}; takt = @{}; temp = 0 } }
            $r = $t.reihe[$id]
            $mv = [string][int][Math]::Round($volt * 1000)
            if ($r.vid.ContainsKey($mv)) { $r.vid[$mv]++ } else { $r.vid[$mv] = 1 }
            $mhz = [double]$messung.takt[$lp] * 100
            if ($mhz -gt 0) { $stufe = [string][int]([Math]::Round($mhz / 25) * 25); if ($r.takt.ContainsKey($stufe)) { $r.takt[$stufe]++ } else { $r.takt[$stufe] = 1 } }
            $grad = [int]$messung.temp[$lp]
            if ($grad -gt [int]$r.temp) { $r.temp = $grad }
        }
    }
}

# Je Kern ein logischer Prozessor
function Get-EinheitLps([int]$i) { return @(foreach ($k in @($Cpu.einheiten[$i].kerne)) { [int]@($k.lps)[0] }) }

# Median aus gezählten Werten, 0 ohne Werte
function Get-Median($zaehlung) {
    $summe = 0
    foreach ($n in @($zaehlung.Values)) { $summe += [int]$n }
    if ($summe -eq 0) { return 0 }
    $bis = 0
    foreach ($wert in @($zaehlung.Keys | Sort-Object { [int]$_ })) { $bis += [int]$zaehlung[$wert]; if (2 * $bis -ge $summe) { return [int]$wert } }
    return 0
}

# Zählt $neu in $alt hinein
function Add-Zaehlung($alt, $neu) { foreach ($k in @($neu.Keys)) { if ($alt.ContainsKey($k)) { $alt[$k] = [int]$alt[$k] + [int]$neu[$k] } else { $alt[$k] = [int]$neu[$k] } } }

# Fasst die Reihen mehrerer logischer Prozessoren zusammen: Median und Minimum der Spannung in mV, Takt in MHz, höchste Temperatur
function Get-ReihenWerte($reihe, $lps) {
    $vid = @{}; $takt = @{}; $temp = 0
    foreach ($lp in @($lps)) {
        $r = $reihe[[string][int]$lp]
        if ($null -eq $r) { continue }
        Add-Zaehlung $vid $r.vid
        Add-Zaehlung $takt $r.takt
        if ([int]$r.temp -gt $temp) { $temp = [int]$r.temp }
    }
    if ($vid.Count -eq 0) { return $null }
    return @{ vid = (Get-Median $vid); vidMin = [int](@($vid.Keys | Sort-Object { [int]$_ })[0]); takt = (Get-Median $takt); temp = $temp }
}

# Messwerte einer Einheit im laufenden Test, bei einer E-Gruppe die des Kerns, der versagte
function Get-BuchMesswerte($kern, $lp = $null) {
    $t = $Script:BuchTest
    if ($null -eq $t -or $null -eq $kern -or [int]$kern -lt 0 -or -not $Cpu.intel) { return $null }
    if ($null -ne $lp) { $m = Get-ReihenWerte $t.reihe @([int]$lp); if ($null -ne $m) { return $m } }
    return (Get-ReihenWerte $t.reihe @(Get-EinheitLps ([int]$kern)))
}

# Ein Test endet: bestanden, mit Fehlern oder abgebrochen. Auch die Zeit bis zum Abbruch lief ohne Fehler. $ausfaelle: Tabellen mit
# kern und lp. Blöcke desselben Tests in einem Lauf kommen in einen Eintrag.
function Complete-BuchTest([int]$fehler = 0, $ausfaelle = $null, $sekunden = $null) {
    $t = $Script:BuchTest
    if ($null -eq $t -or $null -eq $Script:Buch) { return }
    try {
        $dauer = ([DateTime]::Now - $t.start).TotalSeconds
        if ($null -ne $sekunden) { $dauer = [double]$sekunden }
        if ($fehler -gt 0 -or $dauer -ge 20) {
            $e = $null
            $boot = Get-BuchBoot
            if ($t.boot) { $boot = [string]$t.boot }
            for ($i = $Script:Buch.eintraege.Count - 1; $i -ge 0 -and $null -eq $e; $i--) {
                $x = $Script:Buch.eintraege[$i]
                if ([string]$x.id -ne $t.id -or [string]$x.boot -ne $boot -or [int]$x.training -ne [int]$t.training) { break }
                if ([string]$x.test -eq $t.test -and [int]$x.nr -eq [int]$t.nr -and [string]$x.kern -eq [string]$t.kern -and [string]$x.wert -eq $t.wert) { $e = $x }
            }
            if ($null -eq $e) {
                $e = @{ id = $t.id; quelle = $t.quelle; test = $t.test; kern = $t.kern; wert = $t.wert; nr = [int]$t.nr; training = [int]$t.training; boot = $boot; zeit = ''; sekunden = 0; fehler = 0; ausfaelle = @(); vid = ''; vidMin = ''; takt = ''; temp = '' }
                [void]$Script:Buch.eintraege.Add($e)
            }
            $e.zeit = Get-Zeitstempel
            if ($t.ende) { $e.zeit = [string]$t.ende }
            $e.sekunden = [int][Math]::Round([double]$e.sekunden + $dauer)
            $e.fehler = [int]$e.fehler + $fehler
            foreach ($a in @($ausfaelle)) {
                if ($null -eq $a -or $null -eq $a.kern -or [int]$a.kern -lt 0) { continue }
                $x = @{ kern = [int]$a.kern; lp = $a.lp; nach = [int][Math]::Round($dauer) }
                $m = Get-BuchMesswerte $a.kern $a.lp
                if ($null -ne $m) { foreach ($k in @($m.Keys)) { $x[$k] = $m[$k] } }
                $e.ausfaelle = @($e.ausfaelle) + ,$x
            }
            Add-BuchReihe $t $e
            $Script:BuchTest = $null
            Save-Laufbuch
        }
    } catch { Write-LogFehler 'warnung' ('Laufbuch: ' + $_.Exception.Message) $_ }
    Clear-BuchTest
}

# Test ohne Eintrag beenden, etwa weil das Prüfprogramm gar nicht startete
function Clear-BuchTest {
    $Script:BuchTest = $null
    Remove-Item -LiteralPath $Pfade.LaufbuchOffen -Force -ErrorAction SilentlyContinue
}

# Messwerte je Einheit über alle Blöcke dieses Tests im Lauf, als Zahlenreihe mit einem Platz je Einheit
function Add-BuchReihe($t, $e) {
    if (-not $Cpu.intel -or $t.reihe.Count -eq 0) { return }
    if ($null -eq $Script:BuchReihen -or [string]$Script:BuchReihen.id -ne $t.id) { $Script:BuchReihen = @{ id = $t.id; je = @{} } }
    $schluessel = $t.test + '|' + $t.nr + '|' + $t.kern + '|' + $t.wert
    $alt = $Script:BuchReihen.je[$schluessel]
    if ($null -eq $alt) { $alt = $t.reihe; $Script:BuchReihen.je[$schluessel] = $alt }
    else {
        foreach ($lp in @($t.reihe.Keys)) {
            if (-not $alt.ContainsKey($lp)) { $alt[$lp] = $t.reihe[$lp]; continue }
            Add-Zaehlung $alt[$lp].vid $t.reihe[$lp].vid
            Add-Zaehlung $alt[$lp].takt $t.reihe[$lp].takt
            if ([int]$t.reihe[$lp].temp -gt [int]$alt[$lp].temp) { $alt[$lp].temp = $t.reihe[$lp].temp }
        }
    }
    $je = @{ vid = @(); vidMin = @(); takt = @(); temp = @() }
    for ($i = 0; $i -lt [int]$Cpu.einheitenAnzahl; $i++) {
        $m = Get-ReihenWerte $alt @(Get-EinheitLps $i)
        foreach ($was in @('vid', 'vidMin', 'takt', 'temp')) { $wert = 0; if ($null -ne $m) { $wert = [int]$m[$was] }; $je[$was] += $wert }
    }
    foreach ($was in @('vid', 'vidMin', 'takt', 'temp')) { $e[$was] = (@($je[$was]) -join ' ') }
}

function Get-BuchZahlen([string]$text) { return @(foreach ($z in $text.Split(' ')) { if ($z) { [int]$z } }) }

# Beim Start: Liegt die Merkdatei noch, endete der Test nicht regulär. Ob es ein Absturz war, haben die Prüfungen davor geklärt.
function Restore-BuchNachStart {
    $m = Read-Json $Pfade.LaufbuchOffen
    if ($null -eq $m) { return }
    Remove-Item -LiteralPath $Pfade.LaufbuchOffen -Force -ErrorAction SilentlyContinue
    $start = ConvertFrom-Zeitstempel $m.start
    $herz = ConvertFrom-Zeitstempel $m.herz
    if (-not $m.id -or $null -eq $start -or $null -eq $herz -or $m.einstellung -isnot [hashtable]) { return }
    $reihe = @{}
    if ($m.reihe -is [hashtable]) { $reihe = $m.reihe }
    $absturz = @($Script:Fehlschlaege.liste.ToArray() | Where-Object { [string]$_.lauf -eq [string]$m.id -and [string]$_.typ -eq 'ABSTURZ' -and (ConvertFrom-Zeitstempel $_.zeit) -ge $start })
    $Script:BuchTest = @{ id = [string]$m.id; quelle = [string]$m.quelle; test = [string]$m.test; kern = $m.kern; wert = [string]$m.wert; start = $start; ab = $start; herz = $herz; nr = (Get-BuchNr $m.einstellung); training = [int]$m.training; reihe = $reihe; boot = [string]$m.boot; ende = (Format-Zeit $herz) }
    $ausfall = @(foreach ($f in $absturz) { if ($null -ne $f.kern) { @{ kern = [int]$f.kern; lp = $f.lp } } })
    $zahl = [Math]::Min(1, $absturz.Count)
    if ([string]$m.quelle -eq 'diagnose') {
        $e = Get-DiagnoseEintrag ([string]$m.id)
        if ($e) { $zahl = Get-ReserveZahl $e; $ausfall = @(Get-DiagnoseAusfaelle $e) }
    }
    Complete-BuchTest $zahl $ausfall ($herz - $start).TotalSeconds
}

# ---------------------------------------------------------------- Auswerten

# „3:12 h“ oder „24 min“
function Format-Dauer([double]$sekunden) {
    $minuten = [int][Math]::Floor($sekunden / 60)
    if ($minuten -lt 100) { return ([string]$minuten + ' min') }
    return ('{0}:{1:00} h' -f [int][Math]::Floor($minuten / 60), ($minuten % 60))
}

function Format-Volt([double]$volt) { return ($volt.ToString('0.000', $Script:Deutsch) + ' V') }

# Was ein Lauf ohne Fehler wert ist: Mit 95 % Sicherheit liegt die Fehlerrate unter 3 geteilt durch die Laufzeit.
function Get-Aussage([double]$sekunden) {
    if ($sekunden -lt 180) { return '' }
    return (' Das heißt mit 95 % Sicherheit: im Schnitt höchstens ein Fehler alle ' + (Format-Dauer ($sekunden / 3)) + '.')
}

# Blieb nach früheren Fehlern lange genug alles fehlerfrei? Dann die Dauer, sonst leer. Bei einem Kern zählen nur Tests, in denen
# alle Kerne rechnen, denn RAM-Test und RAM-Diagnose fordern sie zu wenig. Ohne Kern geht es um den Weg zum RAM bei diesem
# RAM-Takt.
function Get-BestandenSeit([string]$zeit, $treffer) {
    $seit = ConvertFrom-Zeitstempel $zeit
    if ($null -eq $seit -or $null -eq $Script:Buch) { return '' }
    $vorher = 0.0; $nachher = 0.0; $n = 0
    foreach ($e in $Script:Buch.eintraege) {
        if ([string]$e.quelle -eq 'einzel') { continue }
        if ($null -ne $treffer.kern) {
            if ([string]$e.test -eq 'RAM-Test' -or [string]$e.quelle -eq 'diagnose') { continue }
            $traf = (@(@($e.ausfaelle) | Where-Object { $null -ne $_ -and [int]$_.kern -eq [int]$treffer.kern }).Count -gt 0)
        } else {
            $einst = Get-BuchEinstellungNr ([int]$e.nr)
            if ($null -eq $einst -or [int]$einst.ramTakt -ne [int]$treffer.ramTakt) { continue }
            $traf = ([int]$e.fehler -gt 0)
        }
        if ($traf) { $n++ }
        $ende = ConvertFrom-Zeitstempel $e.zeit
        if (-not $traf -and $ende -and $ende -gt $seit) { $nachher += [double]$e.sekunden } else { $vorher += [double]$e.sekunden }
    }
    if ($n -lt 1) { $n = [int]$treffer.treffer }
    if ($nachher -lt 1200) { return '' }
    if ($vorher -le 0) { if ($nachher -lt 3600) { return '' } }
    elseif ((Get-ZufallsWert $n $vorher 0 $nachher) -ge 0.05) { return '' }
    return (Format-Dauer $nachher)
}

# Zeit ohne Fehler nach einem Fehllauf, leer unter 10 min oder wenn danach wieder etwas fehlschlug
function Get-BestandenDanach([string]$zeit) {
    $seit = ConvertFrom-Zeitstempel $zeit
    if ($null -eq $seit -or $null -eq $Script:Buch) { return '' }
    foreach ($f in @($Script:Fehlschlaege.liste.ToArray())) { $z = ConvertFrom-Zeitstempel $f.zeit; if (@('suche') -notcontains [string]$f.phase -and [string]$f.typ -ne 'WAERME' -and $z -and $z -gt $seit) { return '' } }
    $summe = 0.0
    foreach ($e in $Script:Buch.eintraege) {
        $ende = ConvertFrom-Zeitstempel $e.zeit
        if ([string]$e.quelle -eq 'einzel' -or $null -eq $ende -or $ende -le $seit) { continue }
        # Fehler der RAM-Diagnose stehen nur hier.
        if ([int]$e.fehler -gt 0) { return '' }
        $summe += [double]$e.sekunden
    }
    if ($summe -lt 600) { return '' }
    return (Format-Dauer $summe)
}

# Unterscheidet sich die Fehlerrate zweier Einstellungen? Verglichen wird nur gleicher Test mit gleichem Test, denn jeder findet
# Fehler verschieden schnell. $alt und $neu: Test -> @{ sekunden; fehler }. $null, wenn es nichts zu vergleichen gibt.
function Get-TestVergleich($alt, $neu) {
    $p = @(1.0)
    $treffer = 0; $erwartet = 0.0; $n = 0
    foreach ($test in @($alt.Keys)) {
        if (-not $neu.ContainsKey($test)) { continue }
        $t1 = [double]$alt[$test].sekunden; $t2 = [double]$neu[$test].sekunden
        $zahl = [int]$alt[$test].fehler + [int]$neu[$test].fehler
        if ($t1 -le 0 -or $t2 -le 0 -or $zahl -le 0 -or $n -gt 160) { continue }
        # Über 40 Fehler zählen im selben Verhältnis wie 40: Sie hängen meist an einer Ursache, mehr wäre nicht mehr aussagekräftig.
        $davon = [int]$neu[$test].fehler
        if ($zahl -gt 40) { $davon = [int][Math]::Round(40.0 * $davon / $zahl); $zahl = 40 }
        # Wären beide gleich gut, fiele jeder Fehler mit dieser Wahrscheinlichkeit in die neue Einstellung.
        $q = $t2 / ($t1 + $t2)
        for ($j = 0; $j -lt $zahl; $j++) {
            $weiter = [double[]]::new($p.Count + 1)
            for ($k = 0; $k -lt $p.Count; $k++) { $weiter[$k] += $p[$k] * (1.0 - $q); $weiter[$k + 1] += $p[$k] * $q }
            $p = $weiter
        }
        $n += $zahl; $treffer += $davon; $erwartet += $zahl * $q
    }
    if ($n -eq 0) { return $null }
    $summe = 0.0
    if ($treffer -le $erwartet) { for ($k = 0; $k -le $treffer; $k++) { $summe += $p[$k] } } else { for ($k = $treffer; $k -le $n; $k++) { $summe += $p[$k] } }
    $x = @{ zufall = [Math]::Min(1.0, $summe); urteil = 'offen' }
    if ($x.zufall -lt 0.05) { $x.urteil = 'besser'; if ($treffer -gt $erwartet) { $x.urteil = 'schlechter' } }
    return $x
}

function Format-BuchEinstellung($e) {
    $ram = @()
    if ([int]$e.ramTakt -gt 0) { $ram += Format-Umfeld @{ ramTakt = $e.ramTakt } }
    if ($e.timings) { $ram += ('CL' + $e.timings) }
    $teile = @()
    if ($ram.Count -gt 0) { $teile += ($ram -join ' ') }
    $u = Format-Umfeld @{ ngu = $e.ngu; d2d = $e.d2d }
    if ($u) { $teile += $u }
    if ($null -ne $e.fclk) { $teile += ('FCLK ' + [int]$e.fclk) }
    if ($teile.Count -eq 0) { return 'Ohne Angaben zum RAM' }
    return ($teile -join ', ')
}

# Was an einer Einstellung anders ist als an der davor
function Get-BuchUnterschied($alt, $neu) {
    $teile = @()
    $namen = @{}
    foreach ($s in @(Get-DiagnoseSchienen)) { $namen[[string]$s.id] = [string]$s.name }
    $altAuto = Get-AutoVolt $alt.auto $alt.sensor
    $neuAuto = Get-AutoVolt $neu.auto $neu.sensor
    foreach ($k in @(@(@($alt.spannungen.Keys) + @($neu.spannungen.Keys)) | Where-Object { $_ } | Sort-Object -Unique)) {
        $a = $alt.spannungen[$k]; $b = $neu.spannungen[$k]
        if ($null -ne $a -and $null -ne $b) { if ([Math]::Abs([double]$a - [double]$b) -gt 0.0005) { $teile += ([string]$namen[$k] + ' ' + ([double]$a).ToString('0.000', $Script:Deutsch) + ' auf ' + (Format-Volt $b)) } }
        elseif ($null -ne $a -and @($neu.auto) -contains $k) { $teile += ([string]$namen[$k] + ' ' + (Format-Volt $a) + ' auf ' + (Format-Auto $neuAuto[$k])) }
        elseif ($null -ne $b -and @($alt.auto) -contains $k) { $teile += ([string]$namen[$k] + ' ' + (Format-Auto $altAuto[$k]) + ' auf ' + (Format-Volt $b)) }
    }
    foreach ($k in @(Get-BuchSensorWechsel $alt $neu)) { $teile += ([string]$namen[$k] + $(if ($Script:ProzessorSchienen -contains $k) { ' im Prozessor ' } else { ' gemessen ' }) + ([double]$alt.sensor[$k]).ToString('0.000', $Script:Deutsch) + ' auf ' + (Format-Volt ([double]$neu.sensor[$k]))) }
    if ($Cpu.intel) {
        # Seit wann eine Spannung bekannt ist: Ob sie sich davor geändert hat, weiß dann niemand.
        $davor = @(@($alt.spannungen.Keys) + @($alt.auto) | Where-Object { $_ })
        $dazu = @(@($neu.spannungen.Keys) + @($neu.auto) | Where-Object { $_ -and $davor -notcontains $_ })
        if ($dazu.Count -gt 0) { $teile += $(if ($davor.Count -eq 0) { 'Spannungen' } elseif ($dazu.Count -gt 3) { [string]$dazu.Count + ' Spannungen' } else { @(foreach ($s in @(Get-DiagnoseSchienen)) { if ($dazu -contains [string]$s.id) { [string]$s.name } }) -join ', ' }) + ' davor nicht bekannt' }
    }
    if ([int]$alt.ramTakt -ne [int]$neu.ramTakt -and [int]$alt.ramTakt -gt 0 -and [int]$neu.ramTakt -gt 0) { $teile += ('RAM ' + [int]$alt.ramTakt + ' auf ' + [int]$neu.ramTakt + ' MT/s') }
    foreach ($x in @(@('NGU x', 'ngu', 'x'), @('D2D x', 'd2d', 'x'), @('FCLK ', 'fclk', ''), @('Boost-Grenze ', 'fmax', ''), @('Spannungsaufschlag ', 'aufschlag', ''))) {
        $a = $alt[$x[1]]; $b = $neu[$x[1]]
        if ($null -ne $a -and $null -ne $b -and [int]$a -ne [int]$b) { $teile += ([string]$x[0] + [int]$a + ' auf ' + [string]$x[2] + [int]$b) }
    }
    if ($alt.alleTimings -and $neu.alleTimings -and [string]$alt.alleTimings -ne [string]$neu.alleTimings) {
        $a = @{}
        foreach ($x in ([string]$alt.alleTimings).Split(' ')) { $y = $x.Split('='); if ($y.Count -eq 2) { $a[$y[0]] = $y[1] } }
        $t = @(foreach ($x in ([string]$neu.alleTimings).Split(' ')) { $y = $x.Split('='); if ($y.Count -eq 2 -and $a.ContainsKey($y[0]) -and [string]$a[$y[0]] -ne [string]$y[1]) { 't' + $y[0] + ' ' + $a[$y[0]] + ' auf ' + $y[1] } })
        if ($t.Count -gt 4) { $rest = $t.Count - 3; $t = @($t[0..2]) + ([string]$rest + ' weitere Timings') }
        $teile += $t
    }
    if (@($alt.takte).Count -gt 0 -and -not (Test-BuchTakte $alt $neu) -and @($alt.takte).Count -eq @($neu.takte).Count) {
        $a = @{ einheiten = @($alt.takte) }; $b = @{ einheiten = @($neu.takte) }
        $anders = @(for ($i = 0; $i -lt @($alt.takte).Count; $i++) { if ([int]@($alt.takte)[$i] -ne [int]@($neu.takte)[$i]) { $i } })
        $was = 'Curve Optimizer'
        if ($Cpu.intel) { $was = 'Takt' }
        if ($anders.Count -gt 3) { $teile += ($was + ' von ' + $anders.Count + ' Einheiten') }
        else { foreach ($i in $anders) { $teile += ((Get-EinheitName $i) + ' ' + (Format-KernWert $a $i) + ' auf ' + (Format-KernWert $b $i)) } }
    }
    return $teile
}

# Kerne, die nach allen Fehlschlägen erwiesen schwach sind
function Get-BuchSchwache {
    $l = @($Script:Fehlschlaege.liste.ToArray() | Where-Object { [string]$_.phase -ne 'suche' })
    if ($l.Count -eq 0) { return @{} }
    return (Get-SchwacheKerne @(Get-RamSpur $l))
}

# Alle Einstellungen mit ihrer Testzeit, die jüngste zuerst. Fehler eines erwiesen schwachen Kerns zählen getrennt: Sie sagen nichts
# über den RAM, und mit ihnen sähe jede Einstellung gleich schlecht aus.
function Get-BuchUebersicht {
    $schwach = Get-BuchSchwache
    $je = @{}
    foreach ($e in $Script:Buch.eintraege) {
        if ([string]$e.quelle -eq 'einzel') { continue }
        $id = [string][int]$e.nr
        if (-not $je.ContainsKey($id)) { $je[$id] = @{ nr = [int]$e.nr; tests = @{}; trainings = @{}; sekunden = 0; fehler = 0; kernFehler = 0; zeit = '' } }
        $x = $je[$id]
        $kern = 0
        foreach ($a in @($e.ausfaelle)) { if ($null -ne $a -and $schwach.ContainsKey([string]$a.kern)) { $kern++ } }
        $n = [Math]::Max(0, [int]$e.fehler - $kern)
        $x.sekunden += [int]$e.sekunden; $x.fehler += $n; $x.kernFehler += $kern
        if ([string]$e.zeit -gt [string]$x.zeit) { $x.zeit = [string]$e.zeit }
        foreach ($wohin in @(@($x.tests, [string]$e.test), @($x.trainings, [string][int]$e.training))) {
            $t = $wohin[0]; $name = $wohin[1]
            if (-not $t.ContainsKey($name)) { $t[$name] = @{ sekunden = 0; fehler = 0 } }
            $t[$name].sekunden += [int]$e.sekunden; $t[$name].fehler += $n
        }
    }
    $zeilen = @()
    $davor = $null
    foreach ($x in @(@($je.Values) | Sort-Object { [string]$_.zeit })) {
        $e = Get-BuchEinstellungNr ([int]$x.nr)
        if ($null -eq $e) { continue }
        $z = @{ nr = $x.nr; name = (Format-BuchEinstellung $e); spannungen = $e.spannungen; auto = @(@($e.auto) | Where-Object { $_ }); autoVolt = (Get-AutoVolt $e.auto $e.sensor); sensor = $e.sensor; zeit = $x.zeit; sekunden = $x.sekunden; fehler = $x.fehler; kernFehler = $x.kernFehler; rate = ''; anders = @(); urteil = ''; zufall = $null; trainings = @()
            tests = @(foreach ($t in @($x.tests.Keys | Sort-Object)) { @{ name = $t; sekunden = [int]$x.tests[$t].sekunden; fehler = [int]$x.tests[$t].fehler } }) }
        if ([int]$x.fehler * 60 -gt [int]$x.sekunden) { $z.rate = 'mehr als einer je Minute' } elseif ([int]$x.fehler -gt 0) { $z.rate = 'im Schnitt alle ' + (Format-Dauer ([double]$x.sekunden / [int]$x.fehler)) } elseif ([double]$x.sekunden -ge 180) { $z.rate = 'höchstens einer alle ' + (Format-Dauer ([double]$x.sekunden / 3)) }
        # Mehrmals trainiert: Hängen die Fehler am Training und nicht an der Einstellung?
        $nummern = @($x.trainings.Keys | Where-Object { $_ -ne '0' } | Sort-Object { [int]$_ })
        if ($nummern.Count -gt 1) { $z.trainings = @(foreach ($t in $nummern) { @{ nr = [int]$t; rtl = (Get-TrainingRtl ([int]$t)); sekunden = [int]$x.trainings[$t].sekunden; fehler = [int]$x.trainings[$t].fehler } }) }
        if ($davor) {
            $z.anders = @(Get-BuchUnterschied $davor.einstellung $e)
            $v = Get-TestVergleich $davor.tests $x.tests
            if ($null -ne $v) { $z.urteil = $v.urteil; $z.zufall = [Math]::Round([double]$v.zufall, 4) }
        }
        $davor = @{ einstellung = $e; tests = $x.tests }
        $zeilen += ,$z
    }
    [array]::Reverse($zeilen)
    return @($zeilen | Select-Object -First 20)
}

# Grenze je Kern: Mit welcher Spannung versagte er, ab welcher hielt er? Getrennt nach Takt und RAM-Takt, denn mit schnellerem RAM
# braucht derselbe Kern mehr. Nur Einheiten, die schon einmal versagten. Der RAM-Test zählt nicht mit, er fordert die Kerne kaum.
function Get-KernGrenzen {
    if (-not $Cpu.intel -or $null -eq $Script:Buch) { return @() }
    $faelle = @{}
    foreach ($e in $Script:Buch.eintraege) { if ($e.vid) { foreach ($a in @($e.ausfaelle)) { if ($null -ne $a) { $faelle[[string][int]$a.kern] = $true } } } }
    if ($faelle.Count -eq 0) { return @() }
    $je = @{}
    foreach ($e in $Script:Buch.eintraege) {
        if (-not $e.vid -or [string]$e.test -eq 'RAM-Test') { continue }
        $vid = @(Get-BuchZahlen $e.vid); $takt = @(Get-BuchZahlen $e.takt)
        if ($vid.Count -ne [int]$Cpu.einheitenAnzahl) { continue }
        $einst = Get-BuchEinstellungNr ([int]$e.nr)
        $ram = 0
        if ($einst) { $ram = [int]$einst.ramTakt }
        $aus = @{}
        foreach ($a in @($e.ausfaelle)) { if ($null -ne $a) { $id = [string][int]$a.kern; if (-not $aus.ContainsKey($id)) { $aus[$id] = @() }; $aus[$id] += ,$a } }
        foreach ($kern in @($faelle.Keys)) {
            $i = [int]$kern
            if ($vid[$i] -le 0) { continue }
            $mult = [int][Math]::Round($takt[$i] / 100.0)
            $schluessel = $kern + '|' + $mult + '|' + $ram
            if (-not $je.ContainsKey($schluessel)) { $je[$schluessel] = @{ kern = $i; takt = $mult; ram = $ram; schlecht = @(); gut = @{}; lps = @(); zeit = ''; allein = 0 } }
            $x = $je[$schluessel]
            if (-not $aus.ContainsKey($kern)) { $mv = [string]$vid[$i]; if ($x.gut.ContainsKey($mv)) { $x.gut[$mv] += [int]$e.sekunden } else { $x.gut[$mv] = [int]$e.sekunden }; continue }
            if ([string]$e.quelle -eq 'einzel') { $x.allein++ }
            foreach ($a in $aus[$kern]) { $mv = [int]$a.vid; if ($mv -le 0) { $mv = $vid[$i] }; $x.schlecht += $mv; if ($null -ne $a.lp -and $x.lps -notcontains [int]$a.lp) { $x.lps += [int]$a.lp } }
            $x.zeit = [string]$e.zeit
        }
    }
    $zeilen = @()
    foreach ($x in @($je.Values)) {
        if ($x.schlecht.Count -eq 0) { continue }
        $hoch = [int](@($x.schlecht | Sort-Object -Descending)[0])
        # Als gehalten gilt eine Spannung nach 10 Minuten ohne Fehler. Was mit weniger lief, liefe auch mit mehr, und zählt mit.
        $ab = 0; $lief = 0
        foreach ($mv in @($x.gut.Keys | Where-Object { [int]$_ -gt $hoch } | Sort-Object { [int]$_ })) { $lief += [int]$x.gut[$mv]; if ($ab -eq 0 -and $lief -ge 600) { $ab = [int]$mv } }
        $zeilen += ,@{ kern = $x.kern; weg = $false; allein = $x.allein; name = (Get-EinheitName ([int]$x.kern)); lps = @($x.lps); takt = $x.takt; ram = $x.ram; schlecht = @($x.schlecht | Sort-Object -Unique); anzahl = $x.schlecht.Count; hoch = $hoch; ab = $ab; lief = $lief; zeit = $x.zeit }
    }
    # Versagten bei einem RAM-Takt verschiedene Kerne unter gemeinsamer Last, liegt es eher am Weg zum RAM als an der Spannung
    # jedes einzelnen. Ausgenommen ist, wer allein versagte oder erwiesen schwach ist.
    $schwach = Get-BuchSchwache
    $offen = @($zeilen | Where-Object { [int]$_.allein -eq 0 -and -not $schwach.ContainsKey([string]$_.kern) })
    foreach ($z in $offen) { $z.weg = (@($offen | Where-Object { [int]$_.ram -eq [int]$z.ram -and [int]$_.kern -ne [int]$z.kern }).Count -gt 0) }
    return @($zeilen | Sort-Object { [string]$_.zeit } -Descending)
}

# ---------------------------------------------------------------- Ältere Läufe

# Einmal beim ersten Start mit dem Laufbuch: „NGU und D2D“, RAM-Tests und Messungen der RAM-Diagnose, die schon gespeichert sind.
# Die der Diagnose kamen erst mit 0.50.3 dazu und haben deshalb einen eigenen Merker. $nur: Kennungen von Läufen aus einem anderen
# Ordner, dann kommen nur sie dazu, und das jederzeit.
function Import-Laufbuch($nur = $null) {
    if ($null -eq $Script:Buch) { return }
    $gezielt = ($null -ne $nur)
    $alte = ($gezielt -or -not $Script:Buch.uebernommen)
    $messungen = ($gezielt -or -not $Script:Buch.diagnosen)
    if (-not $alte -and -not $messungen) { return }
    $da = @{}
    foreach ($e in $Script:Buch.eintraege) { $da[[string]$e.id] = $true }
    $neu = @()
    $vorhanden = $Script:Buch.eintraege.Count
    $leer = @{ nr = 0; seit = ''; ramTakt = 0; ngu = $null; d2d = $null; fclk = $null; timings = ''; alleTimings = ''; takte = @(); gemessen = $false; aufschlag = $null; fmax = $null; spannungen = @{} }
    if ($Cpu.intel -and $alte) {
        foreach ($e in @((Read-Json $Pfade.Fabric).eintraege)) {
            if ($null -eq $e -or $da.ContainsKey([string]$e.id) -or ($gezielt -and $nur -notcontains [string]$e.id) -or $null -eq $e.stabil -or @('stabil', 'rechenfehler', 'datenfehler', 'whea', 'programmabsturz', 'absturz', 'abgebrochen') -notcontains [string]$e.stabil.ergebnis) { continue }
            $s = $e.stabil
            $einst = $leer.Clone()
            $einst.seit = [string]$e.zeit; $einst.ramTakt = [int]$e.ramTakt; $einst.spannungen = @{}
            if ($e.eingabe) { $einst.ngu = $e.eingabe.ngu; $einst.d2d = $e.eingabe.d2d; foreach ($k in @('vccsa', 'vnnaon')) { if ($null -ne $e.eingabe[$k]) { $einst.spannungen[$k] = [double]$e.eingabe[$k] } } }
            # Der Verlauf kennt nur die ganze Zeit. Aus der Reihenfolge der Blöcke folgt, wie viel davon auf welchen Test fiel.
            $rest = [double]$s.sekunden
            $je = @{}
            $bloecke = Get-FabricBloecke
            for ($i = 0; $i -lt [int]$s.bestanden -and $rest -gt 0; $i++) { $b = $bloecke[$i % 3]; $je[[string]$b.kurz] = [double]$je[[string]$b.kurz] + [Math]::Min($rest, [double]$b.sekunden); $rest -= [double]$b.sekunden }
            if ($s.blockKurz -and $rest -gt 0) { $je[[string]$s.blockKurz] = [double]$je[[string]$s.blockKurz] + $rest }
            $schlecht = (@('stabil', 'abgebrochen') -notcontains [string]$s.ergebnis)
            if ($schlecht -and $s.blockKurz -and -not $je.ContainsKey([string]$s.blockKurz)) { $je[[string]$s.blockKurz] = 0.0 }
            foreach ($test in @($je.Keys)) {
                $x = @{ id = [string]$e.id; quelle = 'fabric'; test = $test; einst = $einst; boot = [string]$e.boot; zeit = [string]$e.zeit; sekunden = [int]$je[$test]; fehler = 0; ausfaelle = @() }
                if ($schlecht -and $test -eq [string]$s.blockKurz) {
                    $x.fehler = 1
                    if ($null -ne $s.lp) { $i = Get-DiagnoseEinheit ([int]$s.lp); if ($i -ge 0) { $x.ausfaelle = @(,@{ kern = $i; lp = [int]$s.lp; nach = [int]$je[$test] }) } }
                }
                $neu += ,$x
            }
        }
    }
    $ramTests = @(); $diagnosen = @()
    if ($alte) { $ramTests = @(@((Read-Json $Pfade.RamTests).laeufe) | Where-Object { $_ -and -not $da.ContainsKey([string]$_.id) -and (-not $gezielt -or $nur -contains [string]$_.id) -and @('bestanden', 'fehler', 'absturz', 'abgebrochen') -contains [string]$_.ergebnis }) }
    # Zu kurz abgebrochen oder mit gesenkter Spannung: Beides sagt nichts über die Einstellung.
    if ($messungen) { $diagnosen = @(Read-DiagnoseLaeufe | Where-Object { -not $da.ContainsKey([string]$_.id) -and (-not $gezielt -or $nur -contains [string]$_.id) -and @('ohne', 'befund', 'absturz', 'abgebrochen') -contains [string]$_.ergebnis -and [double]$_.sekunden -ge 20 -and -not ($_.last -and $_.last.allein -and $_.aenderung) }) }
    for ($i = 0; $i -lt $ramTests.Count + $diagnosen.Count; $i++) {
        $diagnose = ($i -ge $ramTests.Count)
        if ($diagnose) { $e = $diagnosen[$i - $ramTests.Count] } else { $e = $ramTests[$i] }
        $einst = $leer.Clone()
        $einst.seit = [string]$e.zeit; $einst.spannungen = @{}
        $s = $e.einstellung
        if ($s) {
            if ($null -ne $s.mts) { $einst.ramTakt = [int]$s.mts } elseif ($null -ne $s.MCLK) { $einst.ramTakt = [int][Math]::Round([double]$s.MCLK * 2) }
            if ($s.timings) { $einst.timings = (@(foreach ($name in @('CL', 'RCDRD', 'RP', 'RAS')) { [string]$s.timings[$name] }) -join '-') }
        }
        if ($diagnose -and $e.spannungen) { foreach ($k in @($e.spannungen.Keys)) { $einst.spannungen[$k] = [Math]::Round([double]$e.spannungen[$k], $(if ($Cpu.intel) { 3 } else { 2 })) } }
        $x = @{ id = [string]$e.id; quelle = 'ramtest'; test = 'RAM-Test'; einst = $einst; boot = ''; zeit = [string]$e.zeit; sekunden = [int][double]$e.sekunden; fehler = [int](@('fehler', 'absturz') -contains [string]$e.ergebnis); ausfaelle = @() }
        if ($diagnose) { $x.quelle = 'diagnose'; $x.test = Get-DiagnoseTestName $e.last; $x.fehler = Get-ReserveZahl $e; $x.ausfaelle = @(Get-DiagnoseAusfaelle $e) }
        $neu += ,$x
    }
    foreach ($x in @($neu | Sort-Object { [string]$_.zeit })) {
        [void]$Script:Buch.eintraege.Add(@{ id = $x.id; quelle = $x.quelle; test = $x.test; kern = $null; wert = ''; nr = (Get-BuchNr $x.einst); training = 0; boot = $x.boot; zeit = $x.zeit; sekunden = $x.sekunden; fehler = $x.fehler; ausfaelle = @($x.ausfaelle); vid = ''; vidMin = ''; takt = ''; temp = '' })
    }
    # Stand schon etwas im Laufbuch, muss die Reihenfolge wieder stimmen.
    if ($vorhanden -gt 0 -and $neu.Count -gt 0) { Set-Zeitfolge $Script:Buch.eintraege }
    if (-not $gezielt) { $Script:Buch.uebernommen = $true; $Script:Buch.diagnosen = $true }
    Save-Laufbuch
    if ($neu.Count -gt 0) { Write-Log 'info' ('Laufbuch: ' + $neu.Count + ' Einträge aus älteren Läufen übernommen.') }
}

# ---------------------------------------------------------------- Für die Oberfläche

function Remove-BuchEinstellung([int]$nr) {
    foreach ($e in @($Script:Buch.eintraege.ToArray())) { if ([int]$e.nr -eq $nr) { $Script:Buch.eintraege.Remove($e) } }
    Save-Laufbuch
}

function Get-BuchDaten {
    $b = $Script:Buch
    # Nach einem Neustart können im BIOS andere Werte stehen: Dann fragt die Seite nach.
    $neustart = $false
    $zeit = ConvertFrom-Zeitstempel $b.spannungenZeit
    $boot = ConvertFrom-Zeitstempel (Get-BuchBoot)
    $hand = @(@($b.spannungen.Keys) | Where-Object { @($b.gelesen) -notcontains [string]$_ })
    if ($zeit -and $boot -and $zeit -lt $boot -and $hand.Count -gt 0) { $neustart = $true }
    $spannungen = $b.spannungen
    if (-not $Cpu.intel) { $spannungen = Get-DiagnoseSpannungen }
    return @{ spannungen = $spannungen; gelesen = @($b.gelesen); auto = @($Script:Volt.auto); quelle = $Script:Volt.quelle; voltGrund = @{ ram = $Script:Volt.ramGrund; chip = $Script:Volt.chipGrund; bios = $Script:Volt.biosGrund }; prozessor = @{ grund = $Script:Volt.prozGrund; anders = @($Script:Volt.anders) }; spannungenZeit = $b.spannungenZeit; neustart = $neustart; uebersicht = @(Get-BuchUebersicht); grenzen = @(Get-KernGrenzen); reserve = (Get-ReserveInfo) }
}

# ============================================================== Reserve suchen

# Kommt ein Fehler nur alle paar Stunden, dauert jede Gegenprobe zu lange. Dann geht es andersherum: eine Spannung nach der
# anderen um 20 mV senken und messen. Die, mit der zuerst Fehler auftreten, hat die kleinste Reserve, und die wird angehoben.
# Gesenkt wird von Hand im BIOS, und zwar immer nur eine Spannung: Die vorige geht im selben BIOS-Besuch auf den alten Wert zurück.
# StepOC sagt an, was dran ist, misst mit der Diagnose des RAM und merkt sich das Ergebnis.
#   status       aktiv, fertig (alles gemessen, alte Werte noch nicht bestätigt), beendet
#   pos          -1 Messung ohne Änderung, sonst Platz in folge
#   alt, auto    Werte zu Beginn. auto: stand dabei im BIOS auf Auto, in alt steht dann, was anlag (Get-AutoVolt)
#   allein, teil Messplan mit N63 auf allen Kernen (siehe Get-DiagnosePlan). Eine ältere Suche läuft wie begonnen zu Ende.
#   vorher       im zweiten Durchgang die Ergebnisse des ersten
#   ergebnisse   je Spannung: mv, ergebnis, fehler, sekunden, training

function Read-Reserve {
    $r = Read-Json $Pfade.Reserve
    $Script:Reserve = $null
    if ($r -is [hashtable] -and $r.status) {
        $r.folge = @(@($r.folge) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $r.ergebnisse = @(@($r.ergebnisse) | Where-Object { $_ -is [hashtable] })
        $Script:Reserve = $r
    }
}

function Save-Reserve {
    try { Write-Json $Pfade.Reserve $Script:Reserve } catch { Write-LogFehler 'warnung' ('Die Suche nach der Reserve ließ sich nicht speichern: ' + $_.Exception.Message) $_ }
    $Script:BuchVersion++
}

# Spannungen, die sich dafür eignen, zuerst die, die auch die Diagnose zuerst vorschlägt. VnnAON fehlt: Dort gibt Intel einen
# festen Wert vor.
function Get-ReserveSchienen {
    $rang = @(Get-DiagnoseRat 'lesen') + @(Get-DiagnoseRat 'schreiben') + @(Get-DiagnoseRat 'controller')
    return @(Get-DiagnoseSchienen | Where-Object { [string]$_.id -ne 'vnnaon' } | Sort-Object { $i = [array]::IndexOf($rang, [string]$_.id); if ($i -lt 0) { 99 } else { $i } })
}

function Get-ReserveWerte {
    if (-not $Cpu.intel) { return (Get-DiagnoseSpannungen) }
    $werte = Get-AutoVolt
    foreach ($k in @($Script:Buch.spannungen.Keys)) { $werte[[string]$k] = $Script:Buch.spannungen[$k] }
    return $werte
}

function Start-Reserve($anfrage) {
    if ($Script:Reserve -and [string]$Script:Reserve.status -ne 'beendet') { throw 'Es läuft schon eine Suche. Bitte zuerst beenden.' }
    $werte = Get-ReserveWerte
    $alt = @{}
    foreach ($k in @($werte.Keys)) { $alt[$k] = [double]$werte[$k] }
    $wunsch = @(@($anfrage.schienen) | ForEach-Object { [string]$_ })
    $folge = @(foreach ($s in @(Get-ReserveSchienen)) { if ($wunsch -contains [string]$s.id -and $alt.ContainsKey([string]$s.id)) { [string]$s.id } })
    if ($folge.Count -eq 0) { throw 'Bitte mindestens eine Spannung auswählen, deren jetziger Wert bekannt ist.' }
    $Script:Reserve = @{
        status = 'aktiv'; beginn = (Get-Zeitstempel); stufe = [string](Get-DiagnoseStufe $anfrage.stufe).stufe; schritt = 20; alt = $alt; auto = @($Script:Volt.auto); folge = $folge
        pos = $(if (ConvertTo-Bool $anfrage.basis $true) { -1 } else { 0 }); basis = $null; ergebnisse = @(); boot = (Get-BuchBoot); laufend = ''; allein = $true; teil = 2
    }
    Save-Reserve
    Write-Ereignis 'info' ('Suche nach der Reserve begonnen: ' + (@($folge | ForEach-Object { Get-SchienenName $_ }) -join ', ') + ', je ' + $Script:Reserve.schritt + ' mV weniger.')
}

function Get-Schiene([string]$id) {
    foreach ($s in @(Get-DiagnoseSchienen)) { if ([string]$s.id -eq $id) { return $s } }
    return $null
}

function Get-SchienenName([string]$id) {
    $s = Get-Schiene $id
    if ($null -ne $s) { return [string]$s.name }
    return $id
}

# Wert zu Beginn: „1,400 V“ oder „Auto (1,280 V)“
function Format-ReserveAlt($r, [string]$id) {
    if (@($r.auto) -contains $id) { return (Format-Auto $r.alt[$id]) }
    return (Format-Volt ([double]$r.alt[$id]))
}

# Die Werte ohne die auf Auto, fürs Laufbuch: Dort zählt nur, was fest eingestellt ist.
function Get-ReserveFest($r, $werte) {
    $fest = @{}
    foreach ($k in @($werte.Keys)) { if (@($r.auto) -notcontains [string]$k) { $fest[[string]$k] = $werte[$k] } }
    return $fest
}

# Gesenkter Wert einer Spannung im laufenden Durchgang
function Get-ReserveZiel($r, [string]$id) { return [Math]::Round([double]$r.alt[$id] - [int]$r.schritt / 1000.0, 3) }

# Steht der gesenkte Wert schon im BIOS? So ist es, wenn die Messung zu diesem Schritt läuft oder angehalten wurde.
function Test-ReserveGesenkt($r, [string]$id) { return ($id -and [string]$r.zuletzt -eq $id -and [int]$r.zuletztMv -eq [int]$r.schritt) }

# Was der Nutzer jetzt im BIOS tun soll
function Get-ReserveAuftrag($r) {
    $pos = [int]$r.pos
    if ([string]$r.status -eq 'aktiv' -and $pos -lt 0) { return 'Zuerst mit den jetzigen Werten messen. Das zeigt später, ob ein Fehler wirklich von der gesenkten Spannung kommt.' }
    $id = ''
    if ([string]$r.status -eq 'aktiv' -and $pos -lt @($r.folge).Count) { $id = [string]@($r.folge)[$pos] }
    $dazu = ''
    if ($id -and (Test-VccDdqSinkt $r $id ([int]$r.schritt))) { $dazu = ' VccDDQ (' + (Format-Volt ([double]$r.alt.vccddq)) + ') entsteht aus VDD2 und sinkt dabei mit, dieser Schritt prüft also beide zugleich.' }
    if (Test-ReserveGesenkt $r $id) { return ('Im BIOS steht ' + (Get-SchienenName $id) + ' jetzt auf ' + (Format-Volt (Get-ReserveZiel $r $id)) + ' statt ' + (Format-ReserveAlt $r $id) + '. Alles andere bleibt, wie es war.' + $dazu) }
    $zurueck = ''
    if ([string]$r.zuletzt -and [string]$r.zuletzt -ne $id) { $zurueck = (Get-SchienenName ([string]$r.zuletzt)) + ' zurück auf ' + $(if (@($r.auto) -contains [string]$r.zuletzt) { 'Auto' } else { Format-Volt ([double]$r.alt[[string]$r.zuletzt]) }) }
    if (-not $id) {
        if ($zurueck) { return ('Im BIOS ' + $zurueck + ' stellen. Danach gelten wieder alle alten Werte.') }
        return ''
    }
    # Im zweiten Durchgang kann es dieselbe Spannung sein wie zuletzt: Dann steht sie schon 20 mV tiefer.
    $von = Format-ReserveAlt $r $id
    if ([string]$r.zuletzt -eq $id) { $von = Format-Volt ([double]$r.alt[$id] - [int]$r.zuletztMv / 1000.0) }
    $satz = 'Im BIOS '
    if ($zurueck) { $satz = 'In einem BIOS-Besuch ' + $zurueck + ' und ' }
    $satz += (Get-SchienenName $id) + ' von ' + $von + ' auf ' + (Format-Volt (Get-ReserveZiel $r $id)) + ' stellen.'
    if (-not $zurueck) { $satz += ' Sonst nichts ändern.' }
    # Von Auto auf einen festen Wert: Bei manchen gehört eine zweite Einstellung dazu.
    if (@($r.auto) -contains $id -and [string]$r.zuletzt -ne $id) { $s = Get-Schiene $id; if ($s -and $s.tipp) { $satz += ' ' + [string]$s.tipp } }
    return ($satz + $dazu)
}

# Startet die Messung zum aktuellen Schritt. Eine Messung ohne Änderung dient danach allen als Vergleich.
function Start-ReserveMessung {
    $r = $Script:Reserve
    if ($null -eq $r -or [string]$r.status -ne 'aktiv') { throw 'Es läuft keine Suche nach der Reserve.' }
    $anfrage = @{ stufe = [string]$r.stufe; reserve = $true; allein = [bool]$r.allein; teil = [int]$r.teil }
    $pos = [int]$r.pos
    # In diesem Schritt gilt der gesenkte Wert, alles andere wie zuvor.
    $werte = @{}
    foreach ($k in @($r.alt.Keys)) { $werte[$k] = $r.alt[$k] }
    $auto = @(@($r.auto) | Where-Object { $_ })
    if ($pos -ge 0) {
        $id = [string]@($r.folge)[$pos]
        $anfrage.aenderung = @{ was = $id; von = $(if ($auto -contains $id) { 'Auto' } else { [double]$r.alt[$id] }); wert = [double]$r.alt[$id]; nach = (Get-ReserveZiel $r $id); text = '' }
        $auto = @($auto | Where-Object { $_ -ne $id })
        if ($r.basis) { $anfrage.vergleich = [string]$r.basis.id }
        $werte[$id] = $anfrage.aenderung.nach
    }
    # Ist etwas anderes eingestellt, mäße die Suche nicht, was sie behauptet.
    $widerspruch = Get-VoltWiderspruch $werte $auto
    if ($widerspruch) { throw ($widerspruch + ' Bitte im BIOS nachsehen.') }
    if ($pos -ge 0) { $fest = Get-ReserveFest $r $werte; $fest[$id] = $werte[$id]; Set-BuchSpannungen $fest }
    Start-Diagnose $anfrage
    $r.laufend = [string]$Script:Diagnose.id
    if ($pos -ge 0) { $r.zuletzt = [string]@($r.folge)[$pos]; $r.zuletztMv = [int]$r.schritt }
    $r.boot = Get-BuchBoot
    Save-Reserve
}

# Fehler einer Messung, dazu alles, was als Fehlschlag zählt
function Get-ReserveZahl($eintrag) {
    $n = 0
    if ($eintrag.befund) { foreach ($x in @($eintrag.befund.stellen)) { if ($null -ne $x) { $n += [int]$x.ereignisse + [int]$x.whea } } }
    if ([string]$eintrag.ergebnis -eq 'absturz') { $n = [Math]::Max(1, $n) }
    return $n
}

# Eine Messung der Suche ist fertig. Abgebrochene zählen nicht, der Schritt bleibt dran.
function Add-ReserveErgebnis($eintrag) {
    $r = $Script:Reserve
    if ($null -eq $r -or [string]$r.status -ne 'aktiv' -or [string]$r.laufend -ne [string]$eintrag.id) { return }
    $r.laufend = ''
    if (@('ohne', 'befund', 'absturz') -notcontains [string]$eintrag.ergebnis) { Save-Reserve; return }
    $x = @{ ergebnis = [string]$eintrag.ergebnis; fehler = (Get-ReserveZahl $eintrag); sekunden = [Math]::Round([double]$eintrag.sekunden, 1); id = [string]$eintrag.id; zeit = (Get-Zeitstempel); training = [int]$eintrag.training }
    if ([int]$r.pos -lt 0) {
        # Welche Spannung der Befund ohne Änderung zuerst nennt
        $x.rat = ''
        foreach ($s in @($eintrag.befund.stellen)) { foreach ($y in @($s.rat)) { if (-not $x.rat -and $y -and $y.schiene) { $x.rat = [string]$y.name } } }
        $r.basis = $x; $r.pos = 0; Save-Reserve; return
    }
    Complete-ReserveSchritt $x
}

# Ergebnis eintragen und weiter zur nächsten Spannung
function Complete-ReserveSchritt($x) {
    $r = $Script:Reserve
    $x.schiene = [string]@($r.folge)[[int]$r.pos]
    $x.mv = [int]$r.schritt
    $r.ergebnisse = @(@($r.ergebnisse) | Where-Object { [string]$_.schiene -ne $x.schiene }) + ,$x
    $r.pos = [int]$r.pos + 1
    if ([int]$r.pos -ge @($r.folge).Count) {
        $r.status = 'fertig'
        $b = Get-ReserveBefund $r
        Write-Ereignis 'info' ('Suche nach der Reserve fertig: ' + $b.satz + '.')
    }
    Save-Reserve
}

# Der Nutzer meldet, was sich nicht messen lässt: Mit dem niedrigeren Wert startet Windows nicht, oder die Spannung fällt aus.
function Set-ReserveSchritt([string]$was) {
    $r = $Script:Reserve
    if ($null -eq $r -or [string]$r.status -ne 'aktiv') { throw 'Es läuft keine Suche nach der Reserve.' }
    if ($Script:DiagnoseJob) { throw 'Bitte zuerst die Messung anhalten.' }
    if ([int]$r.pos -lt 0) { if ($was -ne 'ueberspringen') { throw 'Dieser Schritt ändert nichts, Windows startet damit also.' }; $r.pos = 0; Save-Reserve; return }
    $ergebnis = 'uebersprungen'
    if ($was -eq 'startet-nicht') { $ergebnis = 'startet-nicht' }
    # Damit Windows wieder startet, steht der alte Wert schon wieder im BIOS.
    if ($ergebnis -eq 'startet-nicht') { $r.zuletzt = ''; Set-BuchSpannungen (Get-ReserveFest $r $r.alt) }
    Complete-ReserveSchritt @{ ergebnis = $ergebnis; fehler = [int]($ergebnis -eq 'startet-nicht'); sekunden = 0.0; id = ''; zeit = (Get-Zeitstempel) }
}

# Zweiter Durchgang mit doppeltem Schritt, wenn sich mit 20 mV nichts zeigte
function Start-ReserveRunde {
    $r = $Script:Reserve
    if ($null -eq $r -or [string]$r.status -ne 'fertig' -or [int]$r.schritt -ne 20) { throw 'Ein zweiter Durchgang ist hier nicht möglich.' }
    $r.folge = @(@($r.ergebnisse) | Where-Object { @('ohne', 'befund') -contains [string]$_.ergebnis } | ForEach-Object { [string]$_.schiene })
    if (@($r.folge).Count -eq 0) { throw 'Es ist keine Spannung mehr übrig.' }
    # Der erste Durchgang bleibt als Vergleich erhalten.
    $r.vorher = @(@($r.ergebnisse) | Where-Object { @('ohne', 'befund') -contains [string]$_.ergebnis })
    $r.schritt = 40
    $r.pos = 0
    $r.status = 'aktiv'
    Save-Reserve
}

# Suche beenden: Der Nutzer hat die alten Werte wieder eingestellt.
function Stop-Reserve {
    $r = $Script:Reserve
    if ($null -eq $r) { return }
    if ($Script:DiagnoseJob -and [string]$r.laufend) { throw 'Bitte zuerst die Messung anhalten.' }
    # Lief der letzte Schritt noch in dieser Sitzung, gelten die alten Werte erst ab dem nächsten Start.
    if ([string]$r.status -ne 'beendet' -and [string]$r.zuletzt) { Set-BuchSpannungen (Get-ReserveFest $r $r.alt) ([string]$r.boot -ne [string](Get-BuchBoot)) }
    $r.status = 'beendet'
    $r.zuletzt = ''
    Save-Reserve
}

# Alle Messungen der Suche, jede einmal: die ohne Änderung, der erste Durchgang (vorher) und der laufende. Solange der zweite
# läuft, stehen die Ergebnisse des ersten auch noch in ergebnisse. Bis 0.50.2 war vorher nur eine Summe.
function Get-ReserveMessungen($r) {
    $liste = @()
    foreach ($m in @(@($r.basis) + @($r.vorher))) { if ($null -ne $m) { $liste += ,$m } }
    foreach ($m in @($r.ergebnisse)) { if ($null -ne $m -and ($null -eq $r.vorher -or [int]$m.mv -eq [int]$r.schritt)) { $liste += ,$m } }
    return @($liste | Where-Object { -not $_.ergebnis -or @('ohne', 'befund', 'absturz') -contains [string]$_.ergebnis })
}

# Fehler und Zeit aller anderen Messungen zusammen, ohne die Spannungen in $ohne. Ein Absturz zählt wie ein Fehler.
function Get-ReserveRest($r, $x, $ohne = @()) {
    $n = 0; $t = 0.0
    foreach ($m in @(Get-ReserveMessungen $r)) {
        if ([string]$m.schiene -and (@($ohne) -contains [string]$m.schiene -or ([string]$m.schiene -eq [string]$x.schiene -and [int]$m.mv -eq [int]$x.mv))) { continue }
        $n += [int]$m.fehler; $t += [double]$m.sekunden
    }
    return @{ fehler = $n; sekunden = $t }
}

# Wie wahrscheinlich ist es, dass sich die Fehler nur zufällig bei dieser Spannung häufen? Verglichen wird mit allen anderen
# Messungen der Suche zusammen. Weil jede davon die auffällige hätte sein können, zählt der Zufall so oft, wie mit weniger Spannung
# gemessen wurde, beide Durchgänge zusammen. So bleiben Fehlalarme über die ganze Suche unter 5 %. 1, wenn der Vergleich fehlt.
function Get-ReserveZufall($r, $x, $ohne = @()) {
    $rest = Get-ReserveRest $r $x $ohne
    $zahl = @(Get-ReserveMessungen $r | Where-Object { [string]$_.schiene }).Count
    if ($r.vorher -is [hashtable]) { $zahl += @($r.ergebnisse).Count }
    return [Math]::Min(1.0, (Get-ZufallsWert $rest.fehler $rest.sekunden ([int]$x.fehler) ([double]$x.sekunden)) * [Math]::Max(1, $zahl))
}

# Fallen mit $x öfter Fehler als in $rest?
function Test-Haeufiger($x, $rest) { return ([double]$x.sekunden -gt 0 -and [double]$rest.sekunden -gt 0 -and [int]$x.fehler / [double]$x.sekunden -gt [int]$rest.fehler / [double]$rest.sekunden) }

# So viele Fehler ohne Änderung, dass eine Gegenprobe mit mehr Spannung schneller ist als die Suche: Bleibt sie danach gleich lange
# fehlerfrei, ist das bei fünf Fehlern nur in einem von 32 Fällen Zufall.
function Test-ReserveViele($m) { return ($null -ne $m -and ([string]$m.ergebnis -eq 'absturz' -or [int]$m.fehler -ge 5)) }

# „fielen 6 Fehler in 2:00 h“
function Format-ReserveErgebnis($m) {
    if ([string]$m.ergebnis -eq 'startet-nicht') { return 'startet Windows nicht' }
    if ([string]$m.ergebnis -eq 'absturz') { return 'stürzte der PC ab' }
    $was = 'fielen ' + [int]$m.fehler + ' Fehler'
    if ([int]$m.fehler -eq 1) { $was = 'fiel ein Fehler' }
    return ($was + ' in ' + (Format-Dauer ([double]$m.sekunden)))
}

# Lief schon die Messung ohne Änderung nicht sauber, steht das bei jedem Schritt dabei.
function Get-ReserveHinweis($r) {
    $m = $r.basis
    if ([string]$r.status -ne 'aktiv' -or $null -eq $m -or [int]$m.fehler -le 0) { return '' }
    $satz = 'Schon ohne Änderung ' + (Format-ReserveErgebnis $m) + '.'
    if (-not (Test-ReserveViele $m)) { return ($satz + ' Die Suche geht trotzdem: Auffällig ist dann die Spannung, mit der es deutlich mehr werden.') }
    if (-not $m.rat) { return ($satz + ' Zuerst beheben, was der Befund dazu nennt.') }
    return ($satz + ' Andersherum geht es dann schneller: Suche beenden, ' + $m.rat + ' anheben und links unter „RAM und Speicherweg“ die Gegenprobe starten.')
}

# Liegt VccDDQ über dem gesenkten VDD2, sinkt sie mit, denn sie entsteht daraus. Dann prüft der Schritt beide zugleich.
function Test-VccDdqSinkt($r, [string]$id, [int]$mv) { return ($id -eq 'vdd2' -and $null -ne $r.alt.vccddq -and [double]$r.alt.vccddq -gt [double]$r.alt.vdd2 - $mv / 1000.0 + 0.0005) }

# Welche Spannung hat die kleinste Reserve? sicher: Mit ihr fielen mehr Fehler als in allen anderen Messungen zusammen, und der
# Zufall liegt unter 5 %, oder Windows startet mit dem Wert gar nicht. Erst dann nennt der Befund einen neuen Wert fürs BIOS.
function Get-ReserveBefund($r) {
    $b = @{ satz = 'Noch keine Messung mit weniger Spannung'; text = @(); schiene = ''; sicher = $false; zweite = $false; zeilen = @() }
    $basis = $r.basis
    foreach ($x in @($r.ergebnisse)) {
        if ($null -eq $x) { continue }
        $z = @{ platz = $b.zeilen.Count; schiene = [string]$x.schiene; name = (Get-SchienenName ([string]$x.schiene)); mv = [int]$x.mv; ergebnis = [string]$x.ergebnis; fehler = [int]$x.fehler; sekunden = [double]$x.sekunden; jeStunde = 0.0; urteil = 'gleich'; zufall = $null; rang = 0.0; training = [int]$x.training }
        if ([double]$x.sekunden -gt 0) { $z.jeStunde = [Math]::Round([int]$x.fehler * 3600 / [double]$x.sekunden, 1); $z.rang = $z.jeStunde }
        if ([string]$x.ergebnis -eq 'startet-nicht') { $z.urteil = 'schlechter'; $z.rang = 1e9 } elseif ([string]$x.ergebnis -eq 'uebersprungen') { $z.urteil = '' }
        $b.zeilen += ,$z
    }
    # Im zweiten Durchgang zählen nur die Messungen mit 40 mV als Ergebnis. Bricht er vor der ersten ab, gilt der erste.
    $mv = [int]$r.schritt
    if (@($b.zeilen | Where-Object { $_.urteil -and $_.mv -eq $mv }).Count -eq 0) { $mv = 20 }
    $gemessen = @($b.zeilen | Where-Object { $_.urteil -and $_.mv -eq $mv })
    if ($gemessen.Count -eq 0) { return $b }

    # Zuerst die Spannungen, die deutlich herausstechen: die auffälligste, dann mit dem Rest von vorn. So verdeckt keine die nächste.
    $sicher = @($gemessen | Where-Object { $_.urteil -eq 'schlechter' })
    while ($true) {
        $ohne = @($sicher | ForEach-Object { [string]$_.schiene })
        $beste = $null
        foreach ($z in $gemessen) {
            if ($z.urteil -ne 'gleich' -or [int]$z.fehler -le 0 -or -not (Test-Haeufiger $z (Get-ReserveRest $r $z $ohne))) { continue }
            $z.zufall = Get-ReserveZufall $r $z $ohne
            if ($z.zufall -lt 0.05 -and ($null -eq $beste -or $z.zufall -lt $beste.zufall)) { $beste = $z }
        }
        if ($null -eq $beste) { break }
        $beste.urteil = 'schlechter'
        $sicher += ,$beste
    }
    $ohne = @($sicher | ForEach-Object { [string]$_.schiene })
    # Weniger Fehler als ohne Änderung und als mit den übrigen: Dort hilft weniger Spannung.
    $besser = @()
    if ($basis -and [int]$basis.fehler -gt 0) {
        foreach ($z in $gemessen) {
            if ($z.urteil -ne 'gleich' -or -not (Test-Haeufiger $basis $z) -or -not (Test-Haeufiger (Get-ReserveRest $r $z $ohne) $z)) { continue }
            if ((Get-ReserveZufall $r $z $ohne) -lt 0.05) { $z.urteil = 'besser'; $besser += ,$z }
        }
    }

    # Sticht keine deutlich heraus, reicht es für einen Verdacht, wenn sonst alles fehlerfrei blieb oder die Häufung für sich
    # genommen unter 5 % Zufall läge.
    $folge = @($sicher | Sort-Object { -1e6 * [double]$_.rang + $_.platz }) + @($gemessen | Where-Object { $_.urteil -eq 'gleich' -and [int]$_.fehler -gt 0 } | Sort-Object { -1e6 * [double]$_.rang + $_.platz })
    $x = $null
    if ($sicher.Count -gt 0) { $x = $folge[0] }
    elseif ($folge.Count -gt 0) {
        $rest = Get-ReserveRest $r $folge[0]
        $sauber = ($rest.fehler -eq 0 -or ($folge.Count -le 2 -and $basis -and [int]$basis.fehler -eq 0))
        if ($sauber -or ((Test-Haeufiger $folge[0] $rest) -and (Get-ZufallsWert $rest.fehler $rest.sekunden ([int]$folge[0].fehler) ([double]$folge[0].sekunden)) -lt 0.05)) { $x = $folge[0] }
    }
    # Liegt eine andere gleichauf, ist nicht entschieden, welche es ist.
    $gleichauf = $null
    if ($x -and $folge.Count -gt 1) {
        $y = $folge[1]
        if ($y.urteil -eq $x.urteil -and ($y.ergebnis -eq 'startet-nicht') -eq ($x.ergebnis -eq 'startet-nicht')) {
            if ($x.ergebnis -eq 'startet-nicht' -or (Get-ZufallsWert ([int]$x.fehler) ([double]$x.sekunden) ([int]$y.fehler) ([double]$y.sekunden)) -ge 0.05) { $gleichauf = $y }
        }
    }

    if ($x) {
        $b.schiene = $x.schiene
        $b.sicher = ($sicher.Count -gt 0)
        $wer = $x.name
        if ($gleichauf) { $wer += ' oder ' + $gleichauf.name }
        $satz = 'Mit ' + $x.mv + ' mV weniger ' + $x.name + ' ' + (Format-ReserveErgebnis $x) + '.'
        $ohne = @($ohne | Where-Object { $_ -ne $x.schiene })
        $rest = Get-ReserveRest $r $x $ohne
        if ($x.ergebnis -ne 'startet-nicht' -and $rest.sekunden -gt 0) {
            $x.zufall = Get-ReserveZufall $r $x $ohne
            if ($rest.fehler -eq 0) { $satz += $(if ($sicher.Count -gt 1) { ' Die übrigen' } else { ' Alle anderen' }) + ' Messungen blieben fehlerfrei, zusammen ' + (Format-Dauer $rest.sekunden) + '.' }
            else { $satz += $(if ($sicher.Count -gt 1) { ' In den übrigen' } else { ' In allen anderen' }) + ' Messungen zusammen gab es ' + $(if ($rest.fehler -eq 1) { 'einen' } else { [string]$rest.fehler }) + ' Fehler in ' + (Format-Dauer $rest.sekunden) + '.' }
        }
        if ($b.sicher) {
            $b.satz = 'Kleinste Reserve: ' + $wer
            if ($null -ne $x.zufall) { $satz += ' Zufällig käme das in ' + (Format-Zufall $x.zufall) + ' der Fälle vor.' }
            $heben = 'Diese Spannung um einen Schritt über den alten Wert anheben'
            $s = Get-Schiene $x.schiene
            if ($null -ne $s -and $null -ne $r.alt[$x.schiene]) { $alt = [double]$r.alt[$x.schiene]; $heben = 'Im BIOS deshalb ' + $x.name + ' von ' + (Format-ReserveAlt $r $x.schiene) + ' auf ' + (Format-Volt ($alt + [int]$s.schritt / 1000.0)) + ' anheben' }
            if ($Cpu.intel -and $null -eq $Script:Volt.gelesen[[string]$x.schiene] -and @($Script:Volt.auto) -notcontains [string]$x.schiene) { $heben += ', den neuen Wert unter „Spannungen“ eintragen' }
            $b.text = @($satz + ' ' + $heben + ' und mit dem Lauf bestätigen, der zuerst fehlschlug.')
            if ($null -ne $s -and $s.grenze) { $b.text = @($b.text) + ('Grenze: ' + $s.grenze) }
            if ($gleichauf) { $b.text = @($b.text) + ($gleichauf.name + ' liegt etwa gleichauf und wäre als Nächstes dran, wenn das nicht hilft.') }
        } else {
            $b.satz = 'Erster Verdacht: ' + $wer
            $b.text = @($satz + ' Das kann noch Zufall sein, deshalb nennt die Suche keinen neuen Wert. Am besten nur mit ' + $wer.Replace(' oder ', ' und ') + ' noch einmal suchen, mit längerer Dauer.')
        }
        if (Test-VccDdqSinkt $r $x.schiene $x.mv) { $b.text = @($b.text) + 'VccDDQ sank dabei mit, denn sie entsteht aus VDD2. Sie kann es also ebenso sein.' }
        $auch = @($folge | Select-Object -Skip 1 | Where-Object { $_.urteil -eq 'schlechter' -and ($null -eq $gleichauf -or $_.schiene -ne $gleichauf.schiene) })
        if ($auch.Count -gt 0) { $b.text = @($b.text) + ('Auch zu wenig Reserve: ' + (@($auch | ForEach-Object { $_.name }) -join ', ') + '.') }
        $rest = @($folge | Select-Object -Skip 1 | Where-Object { $_.urteil -eq 'gleich' -and ($null -eq $gleichauf -or $_.schiene -ne $gleichauf.schiene) })
        if ($rest.Count -gt 0 -and (-not $basis -or [int]$basis.fehler -eq 0)) { $b.text = @($b.text) + ('Auch Fehler mit weniger: ' + (@($rest | ForEach-Object { $_.name }) -join ', ') + '.') }
        if ($basis -and [int]$basis.training -gt 0 -and [int]$x.training -gt 0 -and [int]$basis.training -ne [int]$x.training) { $b.text = @($b.text) + 'Das Board hatte den RAM dabei anders trainiert als ohne Änderung. Auch das kann Fehler bringen.' }
    } else {
        $alle = 0
        foreach ($m in @(Get-ReserveMessungen $r)) { $alle += [int]$m.fehler }
        $viele = Test-ReserveViele $basis
        if ($alle -eq 0) {
            $b.satz = 'Keine Spannung fiel mit ' + $mv + ' mV weniger auf'
            $kuerzeste = [double](@($gemessen | ForEach-Object { $_.sekunden } | Sort-Object)[0])
            $text = 'Jede gemessene hat damit mehr Reserve als ' + $mv + ' mV, soweit das in dieser Zeit zu sehen ist.'
            # 95 %: Was öfter kommt als einmal in einem Drittel der Zeit, wäre aufgefallen.
            if ($kuerzeste -ge 180) { $text += ' Fehler, die seltener kommen als einmal in ' + (Format-Dauer ($kuerzeste / 3)) + ', können dabei fehlen. Dafür braucht es eine längere Messung.' }
        } elseif ($besser.Count -gt 0) {
            $b.satz = 'Weniger ' + (@($besser | ForEach-Object { $_.name }) -join ' und ') + ' hilft'
            $text = 'Ohne Änderung ' + (Format-ReserveErgebnis $basis) + ', mit ' + $mv + ' mV weniger ' + (@($besser | ForEach-Object { $_.name + ' ' + $(if ($_.fehler -eq 0) { 'keiner' } elseif ($_.fehler -eq 1) { 'einer' } else { [string]$_.fehler }) }) -join ', ') + '. Dort ist die Spannung wohl eher zu hoch als zu niedrig. Den gesenkten Wert einstellen und mit dem Lauf bestätigen, der zuerst fehlschlug.'
        } elseif ($basis -and [int]$basis.fehler -gt 0) {
            $b.satz = 'Schon ohne Änderung fehlt Reserve'
            $zahlen = @($gemessen | ForEach-Object { [int]$_.fehler } | Sort-Object)
            $spanne = [string]$zahlen[0] + ' bis ' + $zahlen[$zahlen.Count - 1]
            if ($zahlen[0] -eq $zahlen[$zahlen.Count - 1]) { $spanne = $(if ($zahlen[0] -eq 0) { 'keiner' } else { 'jedes Mal ' + $zahlen[0] }) } else { $spanne = 'je nach Spannung ' + $spanne }
            $text = 'Ohne Änderung ' + (Format-ReserveErgebnis $basis) + ', mit ' + $mv + ' mV weniger ' + $spanne + '. Keine sticht deutlich heraus.'
            if ($viele -and $basis.rat) { $text += ' Andersherum geht es jetzt schneller: ' + $basis.rat + ' anheben und unter „RAM und Speicherweg“ als Gegenprobe mit der Messung ohne Änderung vergleichen.' }
        } else {
            $b.satz = 'Keine Spannung sticht heraus'
            $text = 'Fehler fielen mit weniger ' + (@($folge | ForEach-Object { $_.name }) -join ', ') + ', aber mit keiner deutlich mehr als mit den anderen.'
            if (-not $basis) { $text += ' Gemessen wurde ohne Vergleich: Vielleicht kommen sie auch ohne Änderung.' }
            $text += ' Klarer wird es mit längerer Dauer.'
        }
        $b.text = @($text)
        $b.zweite = ($mv -eq 20 -and -not $viele -and $besser.Count -eq 0)
    }
    # Was fehlt, dafür gilt der Befund nicht.
    $offen = @(@($r.folge) | Where-Object { $id = [string]$_; $id -and @($gemessen | Where-Object { $_.schiene -eq $id }).Count -eq 0 } | ForEach-Object { Get-SchienenName ([string]$_) })
    if ($offen.Count -gt 0 -and [string]$r.status -ne 'aktiv') { $b.text = @($b.text) + ('Nicht gemessen: ' + ($offen -join ', ') + '.') }
    if ($x) { foreach ($z in $besser) { $b.text = @($b.text) + ('Mit weniger ' + $z.name + ' waren es weniger Fehler als ohne Änderung. Dort ist die Spannung wohl eher zu hoch als zu niedrig.') } }
    return $b
}

# Stand für die Oberfläche
function Get-ReserveInfo {
    $werte = Get-ReserveWerte
    $schienen = @(foreach ($s in @(Get-ReserveSchienen)) { @{ id = [string]$s.id; name = [string]$s.name; volt = $werte[[string]$s.id] } })
    $r = $Script:Reserve
    if ($null -eq $r) { return @{ status = ''; schienen = $schienen } }
    $id = ''
    if ([string]$r.status -eq 'aktiv' -and [int]$r.pos -ge 0) { $id = [string]@($r.folge)[[int]$r.pos] }
    # Für jeden Schritt muss der PC einmal ins BIOS. Läuft Windows seit dem letzten durch, steht der neue Wert noch nicht drin,
    # außer die Messung dazu wurde angehalten.
    $neustart = (-not $id -or (Test-ReserveGesenkt $r $id) -or [string]$r.boot -ne [string](Get-BuchBoot))
    return @{
        status = [string]$r.status; beginn = [string]$r.beginn; stufe = [string]$r.stufe; schritt = [int]$r.schritt; pos = [int]$r.pos; anzahl = @($r.folge).Count; folge = @($r.folge); schiene = $id; auftrag = (Get-ReserveAuftrag $r); hinweis = (Get-ReserveHinweis $r)
        basis = $r.basis; befund = (Get-ReserveBefund $r); neustart = $neustart; misst = ([bool]$Script:DiagnoseJob -and [string]$r.laufend -ne ''); schienen = $schienen
    }
}

# ============================================================== Verlauf aus einem älteren Ordner

# Einstellungen, Verlauf und Protokolle lagen bis v0.51 unter „daten“ im Programmordner. Beim ersten Start mit dem neuen Ort kommt
# alles mit. Liegt dort später wieder etwas Neues, etwa ein zurückgeholter Verlauf, oder nennt der Nutzer unter „Einrichtung“ einen
# anderen Ordner, kommen nur die Läufe dazu, die hier fehlen. Der andere Ordner bleibt, wie er ist.

# Datei, Liste darin, wie viele Läufe sie höchstens behält
$Script:VerlaufListen = @(@('ramtest.json', 'laeufe', 200), @('fabric.json', 'eintraege', 200), @('diagnose.json', 'laeufe', 60), @('kernmessung.json', 'laeufe', 40), @('benchmarks.json', 'laeufe', 200))

# Dateien, an denen ein Datenordner von StepOC zu erkennen ist
function Get-VerlaufDateien([string]$ordner) {
    if (-not $ordner -or -not [System.IO.Directory]::Exists($ordner)) { return @() }
    $namen = @(foreach ($l in $Script:VerlaufListen) { $l[0] }) + @('fehlschlaege.json', 'laufbuch.json', 'profile.json', 'einstellungen.json', 'lauf-a.json', 'lauf-b.json')
    $dateien = @(foreach ($name in $namen) { $f = New-Object System.IO.FileInfo((Join-Path $ordner $name)); if ($f.Exists) { $f } })
    $protokolle = Join-Path $ordner 'protokolle'
    if ([System.IO.Directory]::Exists($protokolle)) { $dateien += @(Get-ChildItem -LiteralPath $protokolle -File -ErrorAction SilentlyContinue) }
    return $dateien
}

# Abdruck eines Datenordners: Ändert er sich nicht, muss nichts ein zweites Mal übernommen werden. Leer, wenn dort nichts liegt.
function Get-VerlaufStand([string]$ordner) {
    $dateien = @(Get-VerlaufDateien $ordner)
    if ($dateien.Count -eq 0) { return '' }
    $summe = [long]0; $neueste = [long]0
    foreach ($f in $dateien) { $summe += [long]$f.Length; if ([long]$f.LastWriteTimeUtc.Ticks -gt $neueste) { $neueste = [long]$f.LastWriteTimeUtc.Ticks } }
    return ([string]$dateien.Count + '|' + $summe + '|' + $neueste)
}

# Prozessor, zu dem ein Verlauf gehört: Sein Name steht im Kopf jedes Tagesprotokolls und bei den Benchmarks. Leer, wenn er fehlt.
function Get-VerlaufCpu([string]$ordner) {
    foreach ($f in @(Get-VerlaufDateien $ordner | Where-Object { $_.Name -match '^(ZenStep|CoreStep)_\d{4}-\d\d-\d\d\.txt$' } | Sort-Object { [long]$_.LastWriteTimeUtc.Ticks } -Descending | Select-Object -First 5)) {
        $text = ''
        try { $text = Read-TextGeteilt $f.FullName } catch { }
        $treffer = [regex]::Matches($text, '(?m)^\d\d:\d\d:\d\d\s+system\s+(.+?) \(\d+ Kerne')
        if ($treffer.Count -gt 0) { return [string]$treffer[$treffer.Count - 1].Groups[1].Value }
    }
    $daten = Read-Json (Join-Path $ordner 'benchmarks.json')
    if ($daten -is [hashtable]) { $l = @(@($daten.laeufe) | Where-Object { $_ -is [hashtable] -and $_.cpu }); if ($l.Count -gt 0) { return [string]$l[$l.Count - 1].cpu } }
    return ''
}

# Welche Ordner schon übernommen sind und in welchem Stand
function Read-Herkunft {
    $daten = Read-Json $Pfade.Herkunft
    if ($daten -isnot [hashtable]) { return @() }
    return @(@($daten.ordner) | Where-Object { $_ -is [hashtable] -and $_.ordner })
}

function Test-Uebernommen([string]$ordner, [string]$stand) {
    return (@(Read-Herkunft | Where-Object { [string]$_.ordner -ieq $ordner -and [string]$_.stand -eq $stand }).Count -gt 0)
}

function Save-Herkunft([string]$ordner, [string]$stand) {
    $liste = @(Read-Herkunft | Where-Object { [string]$_.ordner -ine $ordner })
    $liste += ,@{ ordner = $ordner; stand = $stand; zeit = (Get-Zeitstempel) }
    try { Write-Json $Pfade.Herkunft @{ ordner = $liste } } catch { Write-LogFehler 'warnung' ('Herkunft des Verlaufs: ' + $_.Exception.Message) $_ }
}

# Damit niemand im alten Ordner nach neuen Protokollen sucht
function Write-Wegweiser {
    $text = 'Seit Version 0.51.1 liegen Einstellungen, Verlauf und Protokolle hier:' + "`r`n`r`n" + $Pfade.Daten + "`r`n`r`n" + 'Was in diesem Ordner steht, ist dort übernommen. StepOC braucht ihn nicht mehr.' + "`r`n"
    try { [System.IO.File]::WriteAllText((Join-Path $AltDaten 'Daten liegen jetzt woanders.txt'), $text, $Script:Utf8MitBom) } catch { }
}

# Alles mitnehmen, auch den Arbeitsordner: Er kennt den letzten Schritt eines Tests, bei dem der PC abstürzte.
function Copy-Datenordner([string]$von) {
    # Ein gekürzter Pfad (C:\PROGRA~1) steht in den Dateinamen ausgeschrieben.
    $wurzel = (New-Object System.IO.DirectoryInfo($von)).FullName.TrimEnd('\') + '\'
    $r = @{ dateien = 0; fehler = @() }
    foreach ($f in @(Get-ChildItem -LiteralPath $von -File -Recurse -Force -ErrorAction SilentlyContinue)) {
        $teil = $f.FullName.Substring($wurzel.Length)
        if ($teil -match '^(server\.json$|arbeit\\(zenstates-|benchmark\\))') { continue }
        $ziel = Join-Path $Pfade.Daten $teil
        try {
            [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($ziel))
            [System.IO.File]::Copy($f.FullName, $ziel, $true)
            if ([long](New-Object System.IO.FileInfo($ziel)).Length -ne [long]$f.Length) { throw 'Die Kopie ist unvollständig.' }
            $r.dateien++
        } catch { $r.fehler += ($teil + ': ' + $_.Exception.Message) }
    }
    return $r
}

# Erster Start mit dem neuen Ort. Läuft vor dem Protokoll, damit es in der Datei des Tages weitergeht. Rückgabe: das Ereignis dazu.
function Import-ErsteDaten {
    if ($Pfade.Daten -ieq $AltDaten -or @(Get-VerlaufDateien $Pfade.Daten).Count -gt 0) { return $null }
    $stand = Get-VerlaufStand $AltDaten
    if (-not $stand) { return $null }
    $fremd = Get-VerlaufCpu $AltDaten
    if ($fremd -and $fremd -ne [string]$Cpu.name) {
        Save-Herkunft $AltDaten $stand
        return @{ typ = 'warnung'; text = 'Der Verlauf im Programmordner gehört zu einem anderen Prozessor (' + $fremd + '). Er bleibt dort, hier beginnt ein neuer.' }
    }
    $r = Copy-Datenordner $AltDaten
    $text = 'Einstellungen, Verlauf und Protokolle liegen ab jetzt in ' + $Pfade.Daten + '. Aus dem Programmordner sind ' + (Format-Menge $r.dateien 'eine Datei' 'Dateien') + ' übernommen'
    if ($r.fehler.Count -gt 0) { return @{ typ = 'warnung'; text = $text + ', ' + $r.fehler.Count + ' nicht: ' + (@($r.fehler | Select-Object -First 3) -join '; ') } }
    Save-Herkunft $AltDaten $stand
    Write-Wegweiser
    return @{ typ = 'info'; text = $text + '. Den Ordner „daten“ dort braucht StepOC nicht mehr.' }
}

# Jeder spätere Start: Liegt im Programmordner ein Verlauf, der hier noch fehlt?
function Import-Programmdaten {
    if ($Pfade.Daten -ieq $AltDaten) { return }
    $stand = Get-VerlaufStand $AltDaten
    if (-not $stand -or (Test-Uebernommen $AltDaten $stand)) { return }
    $fremd = Get-VerlaufCpu $AltDaten
    if ($fremd -and $fremd -ne [string]$Cpu.name) { Write-Log 'info' ('Der Verlauf im Programmordner gehört zu einem anderen Prozessor (' + $fremd + ') und bleibt dort.') }
    else {
        $n = Join-Verlauf $AltDaten
        Write-Wegweiser
        $text = Format-Uebernahme $AltDaten $n
        if (Test-Uebernahme $n) { Write-Ereignis 'info' $text } else { Write-Log 'info' $text }
    }
    Save-Herkunft $AltDaten $stand
}

# Läufe einer Liste dazunehmen, die hier fehlen. Gleich ist, was dieselbe Kennung hat. Rückgabe: die Kennungen der neuen.
function Join-Laeufe([string]$von, [string]$datei, [string]$feld, [int]$grenze) {
    $dort = Read-Json (Join-Path $von $datei)
    if ($dort -isnot [hashtable]) { return @() }
    $ziel = Join-Path $Pfade.Daten $datei
    $hier = Read-Json $ziel
    $liste = @()
    if ($hier -is [hashtable]) { $liste = @(@($hier[$feld]) | Where-Object { $_ -is [hashtable] }) }
    $da = @{}
    foreach ($x in $liste) { $da[[string]$x.id] = $true }
    $neu = @(@($dort[$feld]) | Where-Object { $_ -is [hashtable] -and $_.id -and -not $da.ContainsKey([string]$_.id) })
    if ($neu.Count -eq 0) { return @() }
    $alle = @(@($liste + $neu) | Sort-Object { [string]$_.zeit })
    if ($alle.Count -gt $grenze) { $alle = @($alle | Select-Object -Last $grenze) }
    Write-Json $ziel @{ $feld = $alle }
    return @(foreach ($x in $alle) { if (-not $da.ContainsKey([string]$x.id)) { [string]$x.id } })
}

# Protokoll eines Laufs oder eines Tages. Am selben Tag schrieben womöglich beide Ordner eines: Dann bekommt das andere einen eigenen
# Namen, außer es steht schon ganz in unserem.
function Copy-Protokoll($datei) {
    $ziel = Join-Path $Pfade.Protokolle $datei.Name
    if ([System.IO.File]::Exists($ziel)) {
        if ($datei.Extension -ne '.txt') { return $false }
        $text = Read-TextGeteilt $datei.FullName
        if ((Read-TextGeteilt $ziel).StartsWith($text, [StringComparison]::Ordinal)) { return $false }
        $ziel = Join-Path $Pfade.Protokolle ($datei.BaseName + '_anderer-Ordner.txt')
        if ([System.IO.File]::Exists($ziel) -and (Read-TextGeteilt $ziel).StartsWith($text, [StringComparison]::Ordinal)) { return $false }
    }
    [System.IO.File]::Copy($datei.FullName, $ziel, $true)
    return $true
}

# Laufbuch eines anderen Ordners dazunehmen. Einstellungen und Trainings sind dort anders durchgezählt und bekommen hier neue Nummern.
function Join-Laufbuch($dort) {
    $b = $Script:Buch
    $da = @{}
    foreach ($e in $b.eintraege) { $da[[string]$e.id] = $true }
    $einst = @{}
    foreach ($x in @($dort.einstellungen)) { if ($x -is [hashtable]) { $einst[[string][int]$x.nr] = $x } }
    $training = @{}
    $vorn = 0
    foreach ($t in @($dort.trainings)) {
        if ($t -isnot [hashtable] -or -not $t.rtl) { continue }
        $alt = [string][int]$t.nr
        foreach ($x in $b.trainings) { if ([string]$x.rtl -eq [string]$t.rtl -and [string]$x.roh -eq [string]$t.roh) { $training[$alt] = [int]$x.nr } }
        if ($training.ContainsKey($alt)) { continue }
        $b.trainingNr = [int]$b.trainingNr + 1
        $t.nr = $b.trainingNr
        $training[$alt] = [int]$t.nr
        # Ganz hinten steht das jetzige Training, die übernommenen kommen davor.
        $b.trainings.Insert($vorn, $t)
        $vorn++
    }
    $nummer = @{}
    $n = 0
    foreach ($e in @($dort.eintraege)) {
        if ($e -isnot [hashtable] -or -not $e.id -or $da.ContainsKey([string]$e.id)) { continue }
        $alt = [string][int]$e.nr
        if (-not $einst.ContainsKey($alt)) { continue }
        if (-not $nummer.ContainsKey($alt)) { $nummer[$alt] = Get-BuchNr $einst[$alt] }
        $e.nr = $nummer[$alt]
        $e.training = [int]$training[[string][int]$e.training]
        [void]$b.eintraege.Add($e)
        $n++
    }
    if (@(@($b.spannungen.Keys) | Where-Object { @($b.gelesen) -notcontains [string]$_ }).Count -eq 0 -and $dort.spannungen -is [hashtable] -and $dort.spannungen.Count -gt 0) {
        foreach ($k in @($dort.spannungen.Keys)) { if ($null -eq $b.spannungen[$k] -and @($dort.gelesen) -notcontains [string]$k -and @($Script:Volt.auto) -notcontains [string]$k) { $b.spannungen[$k] = $dort.spannungen[$k]; $b.spannungenZeit = [string]$dort.spannungenZeit } }
    }
    $b.fluechtig = @(@(@($b.fluechtig) + @($dort.fluechtig)) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ } | Sort-Object -Unique)
    if ($n -gt 0) { Set-Zeitfolge $b.eintraege }
    Save-Laufbuch
}

# Nimmt aus einem anderen Datenordner dazu, was hier fehlt. Rückgabe: was dazukam, für die Meldung
function Join-Verlauf([string]$von) {
    $n = @{ messungen = 0; fehlschlaege = 0; protokolle = 0; profile = 0; einstellungen = $false }
    $neu = @()
    foreach ($l in $Script:VerlaufListen) { $neu += @(Join-Laeufe $von $l[0] $l[1] $l[2]) }
    $n.messungen = $neu.Count
    if ($null -eq $Script:Fehlschlaege) { Read-Fehlschlaege }
    $dort = Read-Json (Join-Path $von 'fehlschlaege.json')
    if ($dort -is [hashtable]) {
        $s = $Script:Fehlschlaege
        $da = @{}
        foreach ($f in @($s.liste.ToArray())) { $da[(Get-FehlschlagKennung $f)] = $true }
        foreach ($f in @($dort.liste)) { if ($f -is [hashtable] -and $f.zeit -and -not $da.ContainsKey((Get-FehlschlagKennung $f))) { [void]$s.liste.Add($f); $n.fehlschlaege++ } }
        $s.dateien = @(@(@($s.dateien) + @($dort.dateien)) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
        Set-Zeitfolge $s.liste
        Save-Fehlschlaege
    }
    if ($null -eq $Script:Buch) { Read-Laufbuch }
    $dort = Read-Json (Join-Path $von 'laufbuch.json')
    if ($dort -is [hashtable]) { Join-Laufbuch $dort }
    if ($neu.Count -gt 0) { Import-Laufbuch $neu }
    $protokolle = Join-Path $von 'protokolle'
    if ([System.IO.Directory]::Exists($protokolle)) {
        foreach ($f in @(Get-ChildItem -LiteralPath $protokolle -File -ErrorAction SilentlyContinue)) {
            try { if (Copy-Protokoll $f) { $n.protokolle++ } } catch { Write-LogFehler 'warnung' ('Protokoll ' + $f.Name + ' ließ sich nicht übernehmen: ' + $_.Exception.Message) $_ }
        }
    }
    # Was nach der Anmeldung gesetzt wird, wählt der Nutzer hier selbst.
    $dort = Read-Json (Join-Path $von 'profile.json')
    if ($dort -is [hashtable]) {
        $daten = Read-Profile
        foreach ($x in @($dort.profile)) { if ($x -is [hashtable] -and $x.name -and $null -eq (Find-Profil $daten ([string]$x.name))) { [void]$daten.profile.Add($x); $n.profile++ } }
        if ($n.profile -gt 0) { Save-Profile $daten }
    }
    $einst = Join-Path $von 'einstellungen.json'
    if (-not (Test-Path -LiteralPath $Pfade.Einst) -and (Test-Path -LiteralPath $einst)) { [System.IO.File]::Copy($einst, $Pfade.Einst, $true); $n.einstellungen = $true }
    return $n
}

# Kam etwas dazu?
function Test-Uebernahme($n) { return ([int]$n.messungen + [int]$n.fehlschlaege + [int]$n.protokolle + [int]$n.profile -gt 0 -or $n.einstellungen) }

# „eine Messung“, „12 Messungen“
function Format-Menge([int]$zahl, [string]$eine, [string]$viele) { if ($zahl -eq 1) { return $eine }; return ([string]$zahl + ' ' + $viele) }

function Format-Uebernahme([string]$von, $n) {
    if (-not (Test-Uebernahme $n)) { return ('In ' + $von + ' steht nichts, was hier fehlt.') }
    $teile = @()
    if ($n.messungen -gt 0) { $teile += (Format-Menge $n.messungen 'eine Messung' 'Messungen') }
    if ($n.fehlschlaege -gt 0) { $teile += (Format-Menge $n.fehlschlaege 'ein Fehlschlag' 'Fehlschläge') }
    if ($n.protokolle -gt 0) { $teile += (Format-Menge $n.protokolle 'ein Protokoll' 'Protokolle') }
    if ($n.profile -gt 0) { $teile += (Format-Menge $n.profile 'ein Profil' 'Profile') }
    if ($n.einstellungen) { $teile += 'die Einstellungen' }
    $text = $teile -join ', '
    if ($teile.Count -gt 1) { $text = (@($teile[0..($teile.Count - 2)]) -join ', ') + ' und ' + $teile[$teile.Count - 1] }
    return ('Aus ' + $von + ' übernommen: ' + $text + '.')
}

# Datenordner zu dem Pfad, den der Nutzer angibt: der Programmordner einer älteren Version, der entpackte Ordner darüber oder „daten“ selbst
function Find-Datenordner([string]$pfad) {
    $p = $pfad.Trim().Trim('"').Trim() -replace '[\\/]+$', ''
    if (-not $p) { throw 'Bitte den Ordner der älteren Version angeben.' }
    $ganz = $false
    try { $ganz = [System.IO.Path]::IsPathRooted($p) } catch { }
    if (-not $ganz) { throw 'Bitte den ganzen Pfad angeben, etwa D:\Tools\ZenStep.' }
    foreach ($ort in @(($p + '\daten'), ($p + '\ZenStep\daten'), $p)) { if (@(Get-VerlaufDateien $ort).Count -gt 0) { return $ort } }
    if (-not [System.IO.Directory]::Exists($p + '\')) { throw ('Den Ordner „' + $p + '“ gibt es nicht.') }
    throw ('In „' + $p + '“ liegt kein Verlauf von StepOC.')
}

# Knopf unter „Einrichtung“
function Import-Verlauf([string]$pfad) {
    if (($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') -or $Script:Job -or $Script:BenchJob -or $Script:RamJob -or $Script:DiagnoseJob -or $Script:KernJob -or (Test-FabricAktiv)) { throw 'Während eines Tests lässt sich kein Verlauf übernehmen.' }
    $von = Find-Datenordner $pfad
    if ($von -ieq $Pfade.Daten) { throw 'Das ist der Ordner, mit dem StepOC gerade arbeitet.' }
    $fremd = Get-VerlaufCpu $von
    if ($fremd -and $fremd -ne [string]$Cpu.name) { throw ('Dieser Verlauf gehört zu einem anderen Prozessor (' + $fremd + '). Vermischen lässt er sich nicht, sonst stimmen Befunde und Vergleiche nicht mehr.') }
    $stand = Get-VerlaufStand $von
    $n = Join-Verlauf $von
    # Aus den Protokollen kommen womöglich noch ältere Fehlschläge.
    $vorher = $Script:Fehlschlaege.liste.Count
    Import-Fehlschlaege
    $n.fehlschlaege += [Math]::Max(0, $Script:Fehlschlaege.liste.Count - $vorher)
    if ($n.einstellungen) { $Script:Einst = Read-Einstellungen; $Script:EinstVersion++ }
    Save-Herkunft $von $stand
    $Script:AltOrdner = Find-AltOrdner
    Reset-DiagnoseLeitungen
    $Script:LaufBefund = $null
    $Script:RamVersion++; $Script:FabricVersion++; $Script:DiagnoseVersion++; $Script:KernVersion++; $Script:BenchVersion++; $Script:BuchVersion++
    $text = Format-Uebernahme $von $n
    Write-Ereignis 'ok' $text
    return $text
}

# Vorschlag für das Feld unter „Einrichtung“: der jüngste Verlauf aus einem anderen Programmordner neben diesem oder aus dem, den die
# Aufgabe nach der Anmeldung startet. Leer, wenn keiner da ist, der hier fehlt.
function Find-AltOrdner {
    $orte = @()
    if ($Script:AufgabeOrdner) { $orte += (Join-Path $Script:AufgabeOrdner 'daten') }
    $eltern = [System.IO.Path]::GetDirectoryName($Basis)
    foreach ($wo in @($eltern, $(if ($eltern) { [System.IO.Path]::GetDirectoryName($eltern) }))) {
        if (-not $wo) { continue }
        foreach ($o in @(Get-ChildItem -LiteralPath $wo -Directory -ErrorAction SilentlyContinue | Select-Object -First 400)) {
            foreach ($ort in @(($o.FullName + '\daten'), ($o.FullName + '\ZenStep\daten'))) { if ([System.IO.Directory]::Exists($ort)) { $orte += $ort } }
        }
    }
    $bester = ''; $neueste = [long]0
    foreach ($ort in @($orte | Select-Object -Unique)) {
        if ($ort -ieq $AltDaten -or $ort -ieq $Pfade.Daten) { continue }
        $stand = Get-VerlaufStand $ort
        if (-not $stand -or [long]$stand.Split('|')[2] -le $neueste -or (Test-Uebernommen $ort $stand)) { continue }
        $fremd = Get-VerlaufCpu $ort
        if ($fremd -and $fremd -ne [string]$Cpu.name) { continue }
        $bester = $ort; $neueste = [long]$stand.Split('|')[2]
    }
    if ($bester) { return [System.IO.Path]::GetDirectoryName($bester) }
    return ''
}

# ============================================================== Komponenten

$Script:KompTeile =@{ 'y-cruncher' = 'y-cruncher'; 'p95' = 'Prime95'; 'zenstates' = 'ZenStates-Core'; 'apicid' = 'APICID' }

# Ohne $teil werden alle Komponenten geladen, mit $teil nur diese eine (Knopf in der Zeile der Einrichtung).
function Start-KomponentenInstallation([string]$quelle, [string]$teil) {
    if ($Script:KompProzess) { throw 'Die Installation läuft bereits.' }
    if (($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') -or ($Script:Bench -and $Script:Bench.status -eq 'laeuft') -or $Script:RamJob -or $Script:DiagnoseJob -or $Script:KernJob -or (Test-FabricAktiv)) { throw 'Bitte zuerst den laufenden Test beenden.' }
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
    if (($Script:Lauf -and $Script:Lauf.status -eq 'laeuft') -or ($Script:Bench -and $Script:Bench.status -eq 'laeuft') -or $Script:RamJob -or $Script:DiagnoseJob -or $Script:KernJob -or (Test-FabricAktiv)) { throw 'Bitte zuerst den laufenden Test beenden.' }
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
        if ($Cpu.intel) { Update-IntelStatus; Initialize-Volt; Update-FabricBios } else { Update-CoCache }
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
            tempMax = [double]$job.tempMax; lastwechsel = $null; runden = $job.runden; kompilate = $job.kompilate; stufe = $job.stufe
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
        $hoechst = $null
        if ($Script:Intel.hoechst) { $hoechst = @{ takt = $Script:Intel.hoechst.takt; zeit = $Script:Intel.hoechst.zeit } }
        if ($Script:Intel.werk) { $werk = @{ takt = $Script:Intel.werk.takt; pl1 = $Script:Intel.werk.pl1; pl2 = $Script:Intel.werk.pl2 } }
        elseif ($Script:Intel.hoechst) { $werk = @{ takt = $null; pl1 = $Script:Intel.hoechst.pl1; pl2 = $Script:Intel.hoechst.pl2 } }
        $grundtakt = 0; $tjmax = 0
        if ($geladen) { $grundtakt = [IntelSteuerung]::Grundtakt; $tjmax = [IntelSteuerung]::TjMax }
        $intelInfo = @{
            geladen = $geladen; fehler = $Script:Intel.fehler; mailbox = $Script:Intel.mailbox; mailboxText = $Script:Intel.mailboxText
            vbs = $Script:Intel.vbs; speicherintegritaet = $Script:Intel.speicherintegritaet
            grundtakt = $grundtakt; tjmax = $tjmax; werk = $werk; hoechst = $hoechst
            takt = $Script:TaktCache; kurven = $Script:Intel.kurven; aufschlag = (Get-AufschlagMv); mess = $Script:IntelMess; volt = (Get-LiveVolt); autoVolt = (Get-AutoVolt)
        }
    }

    # Für die Schätzung im Modus Prüfen: übertaktete Einheiten nach demselben Maßstab wie beim Start eines Laufs.
    $uebertaktet = $null
    try {
        $bewertung = $null
        if ($Cpu.intel) {
            if ($Script:TaktCache -and $null -ne $Script:TaktCache.takt) { $bewertung = Get-IntelUebertaktet $Script:TaktCache.takt }
            elseif ($Script:Intel.hoechst) { $bewertung = Get-IntelUebertaktet $Script:Intel.hoechst.takt }
        }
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
        version = $Script:Version; port = $Script:PortAktiv; daten = $Pfade.Daten; altOrdner = $Script:AltOrdner; log = $Script:LogDatei; fern = $Script:Fern
        cpu = $Cpu; vor = $Script:Vor; apicQuelle = $Script:ApicQuelle
        komp = $Script:KompStatus; co = $Script:CoCache; live = $Script:Live
        smu = $Script:Smu; pbo = @{ aktuell = $Script:Pbo; start = $Script:PboStart }; rang = $Script:Rang
        profile = @{ liste = $profilListe; automatik = $profilAuto }
        einstVersion = $Script:EinstVersion; laufVersion = $Script:LaufVersion; benchVersion = $Script:BenchVersion; ramVersion = $Script:RamVersion
        fabricVersion = $Script:FabricVersion; diagnoseVersion = $Script:DiagnoseVersion; kernVersion = $Script:KernVersion; buchVersion = $Script:BuchVersion
        schaetzung = @{ proTest = (Get-Laufzeit $Script:Einst); kerne = $aktiveEinst }
        uebertaktet = $uebertaktet; spezifikation = $Script:Spez
        fortsetzenIn = $fortsetzenIn
        lauf = $laufKurz; job = $jobInfo; bench = $benchInfo; ram = $ramInfo; intel = $intelInfo; fabric = $fabricInfo; diagnose = (Get-DiagnoseInfo); kern = (Get-KernInfo)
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

# Daten für die Startanimation: Prozessor, höchster Takt und je Kern ein Takt in GHz. Der Takt kommt aus der CPU (Intel:
# eingestellter Takt je Einheit, eine E-Gruppe zählt mit jedem ihrer Kerne; AMD: Boost-Grenze, nach der Rangfolge der Kerne
# abgestuft). Lässt er sich nicht lesen, etwa ohne PawnIO, gilt der höchste Takt laut Hersteller, bei unbekanntem Modell
# der Grundtakt aus Windows. quelle nennt die Herkunft: cpu, gemessen, hersteller oder windows.
function Get-StartDaten {
    $daten = @{
        marke = [string]$Cpu.marke; version = $Script:Version; intel = [bool]$Cpu.intel; name = [string]$Cpu.name; generation = [string]$Cpu.generation
        kerne = [int]$Cpu.kerne; threads = [int]$Cpu.threads; pKerne = [int]$Cpu.pKerne; eKerne = [int]$Cpu.eKerne; takt = 0.0; quelle = ''; gruppen = @()
    }
    # War der Takt beim Programmstart nicht lesbar, etwa weil gerade ein anderes Programm zugriff, einmal nachfassen.
    $nachfassen = (-not $Script:StartNachgefasst -and -not ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft'))
    $Script:StartNachgefasst = $true
    $grund = [Math]::Round([int]$Cpu.grundMhz / 1000.0, 2)
    if ($grund -gt 0) { $daten.takt = $grund; $daten.quelle = 'windows' }
    try {
        $gruppen = @()
        if ($Cpu.intel) {
            if ($nachfassen -and $null -eq $Script:TaktCache.takt -and $Script:Vor.pawnio -and $Script:Vor.intelModul) { $null = Update-TaktCache }
            $einheiten = @($Cpu.einheiten)
            $takt = @()
            $herkunft = 'cpu'
            if ($null -ne $Script:TaktCache.takt) { $takt = @($Script:TaktCache.takt) }
            elseif ($Script:Intel.werk) { $takt = @($Script:Intel.werk.takt) }
            elseif ($Script:Intel.hoechst) { $takt = @($Script:Intel.hoechst.takt); $herkunft = 'gemessen' }
            $gelesen = ($einheiten.Count -gt 0 -and $takt.Count -eq $einheiten.Count -and @($takt | Where-Object { [int]$_ -le 0 }).Count -eq 0)
            $original = Get-IntelOriginaltakt
            if ($gelesen) {
                $daten.takt = [Math]::Round([double](($takt | Measure-Object -Maximum).Maximum) / 10.0, 2)
                $daten.quelle = $herkunft
            } elseif ($null -ne $original) {
                $daten.takt = [Math]::Round([int]$original.F / 10.0, 2)
                $daten.quelle = 'hersteller'
            }
            $p = @()
            for ($i = 0; $i -lt $einheiten.Count; $i++) {
                $ghz = [double]$daten.takt
                if ($gelesen) { $ghz = [int]$takt[$i] / 10.0 }
                elseif ($null -ne $original -and $einheiten[$i].art -eq 'P') { $ghz = [int]$original.P / 10.0 }
                elseif ($null -ne $original -and $null -ne $original.E) { $ghz = [int]$original.E / 10.0 }
                $ghz = [Math]::Round($ghz, 2)
                if ($einheiten[$i].art -eq 'P') { $p += , $ghz; continue }
                $liste = @()
                foreach ($lp in @($einheiten[$i].lps)) { $liste += , $ghz }
                $gruppen += @{ name = [string]$einheiten[$i].kurz; breit = $false; ghz = $liste }
            }
            if ($p.Count -gt 0) { $gruppen = @(@{ name = 'P-Kerne'; breit = $true; ghz = $p }) + $gruppen }
        } else {
            if ($nachfassen -and -not ($Script:Pbo -and [int]$Script:Pbo.fmax -gt 0)) { $null = Update-PboGrenzen }
            if ($Script:Pbo -and [int]$Script:Pbo.fmax -gt 0) {
                $daten.takt = [Math]::Round([int]$Script:Pbo.fmax / 1000.0, 2)
                $daten.quelle = 'cpu'
            } elseif ($Script:Spez -and [double]$Script:Spez.boost -gt 0) {
                $daten.takt = [Math]::Round([double]$Script:Spez.boost, 2)
                $daten.quelle = 'hersteller'
            }
            $rang = @()
            if ($Script:Rang -and $Script:Rang.wert) { $rang = @($Script:Rang.wert) }
            $besterRang = 0
            if ($rang.Count -gt 0 -and $daten.quelle -ne 'windows') { $besterRang = [int](($rang | Measure-Object -Maximum).Maximum) }
            $proCcd = [Math]::Max(1, [int]$Cpu.kerneProCcd)
            $ccds = [Math]::Max(1, [int]$Cpu.ccds)
            for ($c = 0; $c -lt $ccds; $c++) {
                $liste = @()
                for ($k = $c * $proCcd; $k -lt [Math]::Min([int]$Cpu.kerne, ($c + 1) * $proCcd); $k++) {
                    $wert = [double]$daten.takt
                    if ($besterRang -gt 0 -and $k -lt $rang.Count) { $wert = $wert * [int]$rang[$k] / $besterRang }
                    $ghz = [Math]::Round($wert, 2)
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
        $anteil = Get-VolllastAnteil $lauf.volllast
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
            if ($null -eq $werk -and $Script:Intel.hoechst) { $eintrag.anzeige = 'x' + [int]$Script:Intel.hoechst.takt[$k] }
        } elseif ([int]$Cpu.ccds -gt 1) {
            $eintrag.gruppe = 'CCD ' + [int][Math]::Floor($k / [Math]::Max(1, [int]$Cpu.kerneProCcd))
        }
        $liste += $eintrag
    }
    # Balkenhöhe: Intel nach dem Takt (Multiplikator), AMD nach der Größe des negativen CO-Werts.
    if ($Cpu.intel -and $null -eq $werk -and $Script:Intel.hoechst) { $werk = @($Script:Intel.hoechst.takt) }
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
        $s.lauf.abschnitt = ''
        if ($lauf.volllast) { $s.lauf.durchgang = [int]$lauf.volllast.durchgang; $s.lauf.abschnitt = Get-VolllastAbschnitt $lauf.volllast }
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
    if ($anfrage.HttpMethod -eq 'GET' -and ($pfad -eq '/' -or $pfad -eq '/start' -or $pfad -eq '/index.html')) { Send-Ui $antwort; return }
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
            '/api/diagnose/start'       { $null = Start-Diagnose $daten }
            '/api/diagnose/stopp'       { $null = Stop-Diagnose }
            '/api/diagnose/verlauf'     { $ergebnis = Get-DiagnoseVerlauf }
            '/api/diagnose/loeschen'    { $null = Remove-DiagnoseEintrag ([string]$daten.id) }
            '/api/kern/start'           { $null = Start-Kernmessung $daten }
            '/api/kern/stopp'           { $null = Stop-Kernmessung }
            '/api/kern/daten'           { $ergebnis = Get-KernDaten ([string]$daten.lauf) }
            '/api/kern/spuren'          { $ergebnis = Get-KernSpuren }
            '/api/kern/loeschen'        { $null = Remove-KernEintrag ([string]$daten.id) }
            '/api/kern/vergessen'       { $null = Remove-Fehlschlaege ([string]$daten.lauf) }
            '/api/buch/daten'           { $ergebnis = Get-BuchDaten }
            '/api/buch/spannungen'      { $null = Set-BuchSpannungen $daten.werte }
            '/api/buch/loeschen'        { $null = Remove-BuchEinstellung ([int]$daten.nr) }
            '/api/reserve/start'        { $null = Start-Reserve $daten }
            '/api/reserve/messen'       { $null = Start-ReserveMessung }
            '/api/reserve/schritt'      { $null = Set-ReserveSchritt ([string]$daten.was) }
            '/api/reserve/runde'        { $null = Start-ReserveRunde }
            '/api/reserve/ende'         { $null = Stop-Reserve }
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
            '/api/verlauf/uebernehmen'  { $ergebnis = @{ ok = $true; text = (Import-Verlauf ([string]$daten.ordner)) } }
            '/api/recht'                { $null = Set-SeitenRecht (ConvertTo-Bool $daten.an $false) }
            '/api/voraussetzungen'      { $null = Update-Voraussetzungen -Erzwingen; $null = Get-ApicZuordnung; if ($Cpu.intel) { $null = Get-VbsStatus; $null = Update-IntelStatus; $null = Initialize-Volt; $null = Update-FabricBios } else { $null = Update-CoCache } }
            '/api/takt/lesen'           { $null = Update-TaktCache; $null = Update-IntelKurven; if ($Script:Intel.mailbox -eq $false) { $null = Update-IntelHoechst -Neu } }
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
        if ($Cpu.intel) { try { Update-IntelMessung } catch { }; Step-Volt } else { try { Update-SmuMessung } catch { } }
    }
    try { Step-Buch } catch { }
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
    try {
        Step-Diagnose
    } catch {
        Write-Ereignis 'fehler' ('Interner Fehler in der Diagnose: ' + $_.Exception.Message)
        Write-LogFundort $_
        try { if ($Script:DiagnoseJob) { $Script:DiagnoseJob.stoppUm = [DateTime]::Now; Stop-JobProzess $Script:DiagnoseJob; Complete-Diagnose } } catch { $Script:DiagnoseJob = $null; Clear-BuchTest; if ($Script:Diagnose) { $Script:Diagnose.status = 'stoerung'; $Script:Diagnose.meldung = 'Interner Fehler, die Fundstelle steht im Protokoll.' } }
    }
    try {
        Step-Kernmessung
    } catch {
        Write-Ereignis 'fehler' ('Interner Fehler in der Kernmessung: ' + $_.Exception.Message)
        Write-LogFundort $_
        try { if ($Script:KernJob) { $Script:KernJob.stoppUm = [DateTime]::Now; Stop-JobProzess $Script:KernJob; Complete-Kernmessung } } catch { $Script:KernJob = $null; if ($Script:KernMess) { $Script:KernMess.status = 'stoerung'; $Script:KernMess.meldung = 'Interner Fehler, die Fundstelle steht im Protokoll.' } }
    }
    if ($Script:Lauf -and $Script:Lauf.status -eq 'laeuft' -and ([DateTime]::Now - $Script:LetzterHeartbeat).TotalSeconds -ge 15) { Save-Lauf }
    $aktiv = ($null -ne $Script:Job -or $null -ne $Script:BenchJob -or $null -ne $Script:RamJob -or $null -ne $Script:FabricJob -or $null -ne $Script:FabricYcJob -or $null -ne $Script:DiagnoseJob -or $null -ne $Script:KernJob)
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
        if ($Script:KernJob) {
            $Script:KernJob.stoppUm = [DateTime]::Now
            try { [System.IO.File]::WriteAllText(($Script:KernJob.statusPfad + '.stopp'), '') } catch { }
            try { [void]$Script:KernJob.prozess.WaitForExit(3000) } catch { }
            Stop-JobProzess $Script:KernJob
            Complete-Kernmessung
        }
        if ($Script:DiagnoseJob) {
            $Script:DiagnoseJob.stoppUm = [DateTime]::Now
            try { [System.IO.File]::WriteAllText(($Script:DiagnoseJob.statusPfad + '.stopp'), '') } catch { }
            try { [void]$Script:DiagnoseJob.prozess.WaitForExit(3000) } catch { }
            Stop-JobProzess $Script:DiagnoseJob
            Complete-Diagnose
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
        try { [IntelSpannung]::Freigeben() } catch { }
    }
    try { $Script:Mutex.ReleaseMutex() } catch { }
}

# ============================================================== Start

# Intel (CoreStep): Zugriffsstand, Werkswerte dieses Starts, Kurven und Messwerte
$Script:Intel = @{ fehler = $null; mailbox = $null; mailboxText = ''; mailboxRoh = ''; hoechst = $null; vbs = $false; speicherintegritaet = $false; werk = $null; kurven = $null; fest = $null }
$Script:IntelMess = $null
$Script:TaktCache = @{ takt = $null; werk = $null; zeit = $null; fehler = $null }
$Script:Cpu = Get-CpuInfo
$Script:Spez = $null
try { $Script:Spez = Find-Spezifikation $Script:Cpu } catch { }
if ($Script:Spez -and $Script:Spez.generation) { $Script:Cpu.generation = [string]$Script:Spez.generation }
$logArt = 'Start'
if ($ProfilAnwenden) { $logArt = 'Profil nach der Anmeldung' } elseif ($Fortsetzen) { $logArt = 'Start zum Fortsetzen nach einem Neustart' }
$umzug = $null
$erster = (@(Get-VerlaufDateien $Pfade.Daten).Count -eq 0)
try { $umzug = Import-ErsteDaten } catch { $umzug = @{ typ = 'warnung'; text = 'Der Verlauf aus dem Programmordner ließ sich nicht übernehmen: ' + $_.Exception.Message } }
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
$Script:Diagnose = $null
$Script:DiagnoseJob = $null
$Script:DiagnoseVersion = 1
$Script:DiagnoseDdr = $null
$Script:KernMess = $null
$Script:KernJob = $null
$Script:KernVersion = 1
$Script:L3Mb = $null
$Script:LaufBefund = $null
$Script:Fehlschlaege = $null
$Script:FehlerZusatz = $null
$Script:Neustart = $null
$Script:DiagnoseGemeldet = ''
$Script:RamTaktJetzt = $null
$Script:Buch = $null
$Script:BuchTest = $null
$Script:BuchRam = $null
$Script:BuchBoot = $null
$Script:BuchReihen = $null
$Script:BuchVersion = 1
$Script:RiegelListe = $null
# Spannungen in V. riegel und biosVolt: eingestellt, aus den RAM-Riegeln und aus dem BIOS, gelesen: beides zusammen, quelle: woher, auto: im
# BIOS auf Auto, gemessen: vom Sensorchip, prozessor: dort gerade eingestellt, geprueft: Stellen im Prozessor, an denen schon derselbe Wert
# stand wie im BIOS, anders: was dort jetzt nicht zum BIOS passt (id, text). bios: NGU- und D2D-Faktor aus dem BIOS, 0 bei Auto. ramGrund,
# chipGrund, biosGrund, prozGrund: warum etwas fehlt
$Script:Volt = @{ gelesen = @{}; quelle = @{}; riegel = @{}; biosVolt = @{}; auto = @(); bios = $null; biosText = ''; gemessen = @{}; proben = @{}; board = ''; brett = $null; ramRoh = ''; ramGrund = ''; chipGrund = ''; biosGrund = ''; prozessor = @{}; geprueft = @(); anders = @(); prozGrund = ''; prozText = ''; fehler = 0 }
$Script:Kanalkarte = $null
$Script:DiagnoseLeitungen = $null
$Script:TrainingGemeldet = ''
$Script:Reserve = $null
$Script:LetzterHeartbeat = [DateTime]::Now
$Script:NaechsteMessung = [DateTime]::Now
$Script:NaechsteSmu = [DateTime]::Now
$Script:WachAktiv = $false
$Script:Beenden = $false
$Script:StartNachgefasst = $false
$Script:Smu = $null
$Script:TabelleFehlt = 0
$Script:TabelleGemeldet = ''
$Script:Pbo = $null
$Script:PboStart = $null
$Script:Rang = $null
$Script:ProfilDaten = $null
$Script:AltOrdner = ''

Write-Host ('  Prozessor: ' + $Cpu.name + ' (' + $Cpu.kerne + ' Kerne, ' + $Cpu.threads + ' Threads)') -ForegroundColor Gray
if ($DatenHinweis) { Write-Ereignis 'warnung' $DatenHinweis }
if ($umzug) { Write-Ereignis $umzug.typ $umzug.text }
else { try { Import-Programmdaten } catch { Write-LogFehler 'warnung' ('Der Verlauf aus dem Programmordner ließ sich nicht übernehmen: ' + $_.Exception.Message) $_ } }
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
try { Update-ProfilAufgabe } catch { Write-LogFehler 'warnung' ('Aufgabe für die Anmeldung: ' + $_.Exception.Message) $_ }
# Aufgabe aus der Zeit vor der Umbenennung (CPU-Prüfstand), damit nicht die alte Fassung nach der Anmeldung startet
try { Unregister-ScheduledTask -TaskName 'CPU-Pruefstand Fortsetzen' -TaskPath '\CPU-Pruefstand\' -Confirm:$false -ErrorAction Stop } catch { }
Update-Voraussetzungen -Erzwingen
if ($Cpu.intel) {
    Get-VbsStatus
    if ($Script:Vor.pawnio -and $Script:Vor.intelModul) { Update-IntelStatus }
    try { Initialize-Volt } catch { Write-LogFehler 'warnung' ('Spannungen: ' + $_.Exception.Message) $_ }
    try { Update-FabricBios } catch { Write-LogFehler 'warnung' ('NGU und D2D: ' + $_.Exception.Message) $_ }
} elseif ($Script:Vor.smu) { Update-CoCache }
Read-Fehlschlaege
Read-Laufbuch
Read-Reserve
if ($Script:NativeOk) { try { Update-Neustartgrund } catch { Write-LogFehler 'warnung' ('Neustartgrund: ' + $_.Exception.Message) $_ } }
Restore-LaufNachStart
try { Import-Fehlschlaege } catch { Write-LogFehler 'warnung' ('Ältere Fehlschläge ließen sich nicht übernehmen: ' + $_.Exception.Message) $_ }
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
try { Import-Laufbuch } catch { Write-LogFehler 'warnung' ('Laufbuch: ' + $_.Exception.Message) $_ }
try { Restore-DiagnoseNachStart } catch {
    Write-Host ('Diagnose: Die letzte Messung ließ sich nicht auswerten: ' + $_.Exception.Message) -ForegroundColor Yellow
    Write-LogFehler 'warnung' ('Diagnose: Die letzte Messung ließ sich nicht auswerten: ' + $_.Exception.Message) $_
}
# Danach, denn ob die Diagnose abstürzte, steht erst jetzt fest.
try { Restore-BuchNachStart } catch { Write-LogFehler 'warnung' ('Laufbuch: ' + $_.Exception.Message) $_ }
try { Restore-KernNachStart } catch {
    Write-Host ('Kernmessung: Die letzte Messung ließ sich nicht auswerten: ' + $_.Exception.Message) -ForegroundColor Yellow
    Write-LogFehler 'warnung' ('Kernmessung: Die letzte Messung ließ sich nicht auswerten: ' + $_.Exception.Message) $_
}

if ($Cpu.intel) { try { Set-GeleseneVolt } catch { Write-LogFehler 'warnung' ('Spannungen: ' + $_.Exception.Message) $_ } }
try { $Script:AltOrdner = Find-AltOrdner } catch { Write-LogFehler 'warnung' ('Suche nach einem älteren Verlauf: ' + $_.Exception.Message) $_ }
if ($erster -and -not $umzug -and $AltOrdner) { Write-Ereignis 'info' ('In ' + $AltOrdner + ' liegt der Verlauf einer älteren Version. Unter „Einrichtung“ lässt er sich übernehmen.') }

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
    # /start: Bei jedem Programmstart läuft die Startanimation, auch wenn noch ein älterer Tab offen ist.
    Start-Process -FilePath 'explorer.exe' -ArgumentList ($adresse + 'start')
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
