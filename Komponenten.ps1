#Requires -Version 5.1
<#
    Hilfsskript für ZenStep (läuft mit den Rechten von ZenStep, also als Administrator):
    - Aufgabe Komponenten: lädt y-cruncher, ZenStates-Core (mit inpoutx64.dll) und APICID aus dem
      CoreCycler-Paket (GitHub) und Prime95 vom Hersteller (GIMPS) oder übernimmt alles aus einem
      vorhandenen CoreCycler-Ordner.
    - Aufgabe PawnIO: lädt den offiziellen PawnIO-Installer von GitHub, prüft die Signatur und installiert PawnIO.
    - Aufgabe InpOut: wartet, bis ZenStep beendet ist, und entfernt dann den Treiber inpoutx64,
      den ZenStates-Core mitgeladen hat (wie ZenTimings), sofern kein anderes Programm ihn nutzt.

    Aufruf von Hand:
        powershell -ExecutionPolicy Bypass -File Komponenten.ps1 -Ziel .\komponenten
        powershell -ExecutionPolicy Bypass -File Komponenten.ps1 -Ziel .\komponenten -Quelle "D:\Tools\CoreCycler"
        powershell -ExecutionPolicy Bypass -File Komponenten.ps1 -Aufgabe PawnIO
#>
param(
    [ValidateSet('Komponenten', 'PawnIO', 'InpOut')][string]$Aufgabe = 'Komponenten',
    [string]$Ziel,
    [ValidateSet('y-cruncher', 'p95', 'zenstates', 'apicid')][string]$Nur,
    [string]$StatusDatei,
    [string]$Quelle,
    [int]$ElternPid = 0,
    [string]$Marke
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$utf8 = New-Object System.Text.UTF8Encoding($false)
$deutsch = [Globalization.CultureInfo]::GetCultureInfo('de-DE')
$ersatzVersion = 'v0.11.0.3'
$PawnIoUrl = 'https://github.com/namazso/PawnIO.Setup/releases/latest/download/PawnIO_setup.exe'
$PawnIoSchluessel = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO'
# Prime95 30.19 Build 20, Adresse und Prüfsumme (SHA-256) laut https://www.mersenne.org/download/
$Prime95Adressen = @(
    'https://download.mersenne.ca/gimps/v30/30.19/p95v3019b20.win64.zip'
    'https://www.mersenne.org/download/software/v30/30.19/p95v3019b20.win64.zip'
)
$Prime95Pruefsumme = 'D9475F2FF3F4A6A701ABC49A86A66126CB48ABD10BDA6FA87039D98FA8756BCA'

$Zuordnung = @(
    @{ teil = 'y-cruncher'; quelle = 'test_programs/y-cruncher/'; ziel = 'y-cruncher'; ordner = $true }
    @{ teil = 'p95'; quelle = 'test_programs/p95/'; ziel = 'p95'; ordner = $true }
    @{ teil = 'zenstates'; quelle = 'tools/SMUDebugTool/ZenStates-Core.dll'; ziel = 'zenstates\ZenStates-Core.dll'; ordner = $false }
    @{ teil = 'zenstates'; quelle = 'tools/SMUDebugTool/inpoutx64.dll'; ziel = 'zenstates\inpoutx64.dll'; ordner = $false }
    @{ teil = 'apicid'; quelle = 'tools/APICID.exe'; ziel = 'APICID.exe'; ordner = $false }
)
# Mit -Nur wird nur eine Komponente geladen (Knopf in der Einrichtung), sonst alle.
$Regeln = @($Zuordnung | Where-Object { -not $Nur -or $_.teil -eq $Nur })
$TeilNamen = @{ 'y-cruncher' = 'y-cruncher'; 'p95' = 'Prime95'; 'zenstates' = 'ZenStates-Core'; 'apicid' = 'APICID' }

function Set-Status([string]$status, [string]$text, [int]$prozent) {
    Write-Host $text
    if (-not $StatusDatei) { return }
    $json = ConvertTo-Json -InputObject @{ status = $status; text = $text; prozent = $prozent } -Compress
    try { [System.IO.File]::WriteAllText($StatusDatei, $json, $utf8) } catch { }
}

function Format-MB([long]$bytes) {
    return ([double]$bytes / 1MB).ToString('0.0', $deutsch)
}

function Get-NeuesteVersion {
    try {
        $anfrage = [System.Net.HttpWebRequest]::Create('https://github.com/sp00n/CoreCycler/releases/latest')
        $anfrage.AllowAutoRedirect = $false
        $anfrage.UserAgent = 'ZenStep'
        $anfrage.Timeout = 20000
        $antwort = $anfrage.GetResponse()
        $ort = [string]$antwort.Headers['Location']
        $antwort.Close()
        if ($ort -match '/releases/tag/([^/?#]+)') { return $Matches[1] }
    } catch [System.Net.WebException] {
        $antwort = $_.Exception.Response
        if ($antwort) {
            $ort = [string]$antwort.Headers['Location']
            if ($ort -match '/releases/tag/([^/?#]+)') { return $Matches[1] }
        }
    } catch { }
    return $null
}

function Save-Download([string]$url, [string]$datei, [string]$was = 'das CoreCycler-Paket') {
    $anfrage = [System.Net.HttpWebRequest]::Create($url)
    $anfrage.UserAgent = 'ZenStep'
    $anfrage.Timeout = 60000
    $anfrage.ReadWriteTimeout = 120000
    $antwort = $anfrage.GetResponse()
    try {
        $gesamt = $antwort.ContentLength
        $eingang = $antwort.GetResponseStream()
        $ausgang = [System.IO.File]::Create($datei)
        try {
            $puffer = New-Object byte[] 262144
            $summe = [long]0
            $letzteMeldung = [DateTime]::MinValue
            while (($gelesen = $eingang.Read($puffer, 0, $puffer.Length)) -gt 0) {
                $ausgang.Write($puffer, 0, $gelesen)
                $summe += $gelesen
                if (([DateTime]::Now - $letzteMeldung).TotalMilliseconds -ge 500) {
                    $letzteMeldung = [DateTime]::Now
                    if ($gesamt -gt 0) {
                        Set-Status 'laeuft' ('Lade ' + $was + ' … ' + (Format-MB $summe) + ' von ' + (Format-MB $gesamt) + ' MB') ([int](5 + 60 * $summe / $gesamt))
                    } else {
                        Set-Status 'laeuft' ('Lade ' + $was + ' … ' + (Format-MB $summe) + ' MB') ([int][Math]::Min(60, 5 + $summe / 4MB))
                    }
                }
            }
        } finally {
            $ausgang.Dispose()
            $eingang.Dispose()
        }
    } finally {
        $antwort.Close()
    }
}

function Expand-Auswahl([string]$zip) {
    $archiv = [System.IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $treffer = @()
        foreach ($eintrag in $archiv.Entries) {
            if ($eintrag.Name -eq '') { continue }
            $voll = $eintrag.FullName.Replace('\', '/')
            if ($voll -match '(^|/)\.\.(/|$)') { continue }
            $schraeg = $voll.IndexOf('/')
            if ($schraeg -lt 0) { continue }
            $rest = $voll.Substring($schraeg + 1)
            foreach ($regel in $Regeln) {
                if ($regel.ordner) {
                    if ($rest.StartsWith($regel.quelle, [StringComparison]::OrdinalIgnoreCase)) {
                        $relativ = $rest.Substring($regel.quelle.Length).Replace('/', '\')
                        $treffer += ,@{ eintrag = $eintrag; ziel = (Join-Path (Join-Path $Ziel $regel.ziel) $relativ) }
                    }
                } elseif ($rest -ieq $regel.quelle) {
                    $treffer += ,@{ eintrag = $eintrag; ziel = (Join-Path $Ziel $regel.ziel) }
                }
            }
        }
        if ($treffer.Count -eq 0) { throw 'Im heruntergeladenen Paket wurden die erwarteten Programme nicht gefunden.' }
        foreach ($regel in $Regeln) {
            $alt = Join-Path $Ziel $regel.ziel
            if ($regel.ordner -and (Test-Path -LiteralPath $alt)) { Remove-Item -LiteralPath $alt -Recurse -Force }
        }
        $nummer = 0
        foreach ($paar in $treffer) {
            $nummer++
            [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($paar.ziel))
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($paar.eintrag, $paar.ziel, $true)
            if (($nummer % 10) -eq 0) {
                Set-Status 'laeuft' ('Entpacke … ' + $nummer + ' von ' + $treffer.Count + ' Dateien') ([int](65 + 30 * $nummer / $treffer.Count))
            }
        }
    } finally {
        $archiv.Dispose()
    }
}

function Copy-AusOrdner([string]$wurzel) {
    if (-not (Test-Path -LiteralPath (Join-Path $wurzel 'test_programs\y-cruncher\Binaries'))) {
        throw 'Im angegebenen Ordner wurde kein CoreCycler gefunden (test_programs\y-cruncher\Binaries fehlt).'
    }
    $nummer = 0
    foreach ($regel in $Regeln) {
        $nummer++
        $von = Join-Path $wurzel ($regel.quelle.TrimEnd('/').Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $von)) {
            Write-Host ('Nicht gefunden, übersprungen: ' + $von)
            continue
        }
        Set-Status 'laeuft' ('Kopiere ' + $regel.ziel + ' …') ([int](10 + 80 * $nummer / $Regeln.Count))
        $nach = Join-Path $Ziel $regel.ziel
        if ($regel.ordner) {
            if (Test-Path -LiteralPath $nach) { Remove-Item -LiteralPath $nach -Recurse -Force }
            Copy-Item -LiteralPath $von -Destination $nach -Recurse -Force
        } else {
            [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($nach))
            Copy-Item -LiteralPath $von -Destination $nach -Force
        }
    }
}

# Einzelne kleine Dateien (ZenStates-Core, APICID) direkt laden statt des ganzen Pakets.
function Save-Einzeldateien([string]$tag) {
    foreach ($regel in $Regeln) {
        $url = 'https://raw.githubusercontent.com/sp00n/CoreCycler/' + $tag + '/' + $regel.quelle
        $nach = Join-Path $Ziel $regel.ziel
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($nach))
        Save-Download $url ($nach + '.neu') (Split-Path -Leaf $nach)
        Move-Item -LiteralPath ($nach + '.neu') -Destination $nach -Force
    }
}

# Prime95 kommt vom Hersteller und liegt StepOC nicht bei: Die Lizenz von GIMPS erlaubt das Laden und Nutzen, eine
# Weitergabe erwähnt sie nicht. Das Paket enthält die Dateien ohne Unterordner.
function Save-Prime95 {
    $zip = Join-Path $env:TEMP 'ZenStep-Prime95.zip'
    try {
        $fehler = 'keine Adresse'
        foreach ($adresse in $Prime95Adressen) {
            try {
                Set-Status 'laeuft' 'Lade Prime95 …' 5
                Save-Download $adresse $zip 'Prime95'
                if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $Prime95Pruefsumme) { throw 'Die Prüfsumme stimmt nicht.' }
                $fehler = ''
                break
            } catch { $fehler = $_.Exception.Message }
        }
        if ($fehler) { throw ('Prime95 ließ sich nicht vom Hersteller laden: ' + $fehler) }
        Set-Status 'laeuft' 'Entpacke Prime95 …' 70
        $nach = Join-Path $Ziel 'p95'
        if (Test-Path -LiteralPath $nach) { Remove-Item -LiteralPath $nach -Recurse -Force }
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $nach)
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

function Test-Zip([string]$pfad) {
    if (-not (Test-Path -LiteralPath $pfad)) { return $false }
    try {
        $archiv = [System.IO.Compression.ZipFile]::OpenRead($pfad)
        $archiv.Dispose()
        return $true
    } catch {
        return $false
    }
}

# Das Paket bleibt im Temp-Ordner, bis alle Komponenten da sind: Der nächste Knopf muss es nicht erneut laden.
function Get-Paket([string]$tag) {
    $zip = Join-Path $env:TEMP ('ZenStep-CoreCycler-' + $tag + '.zip')
    foreach ($alt in @(Get-ChildItem -LiteralPath $env:TEMP -Filter 'ZenStep-CoreCycler-*.zip' -File -ErrorAction SilentlyContinue)) {
        if ($alt.FullName -ne $zip) { Remove-Item -LiteralPath $alt.FullName -Force -ErrorAction SilentlyContinue }
    }
    if (Test-Zip $zip) {
        Set-Status 'laeuft' ('Nutze das bereits geladene CoreCycler-Paket ' + $tag + ' …') 60
        return $zip
    }
    Set-Status 'laeuft' ('Lade CoreCycler ' + $tag + ' …') 5
    $teil = $zip + '.teil'
    Save-Download ('https://github.com/sp00n/CoreCycler/archive/refs/tags/' + $tag + '.zip') $teil
    Move-Item -LiteralPath $teil -Destination $zip -Force
    return $zip
}

function Get-Fehlende([string[]]$teile) {
    $fehlt = @()
    foreach ($teil in $teile) {
        $da = $false
        switch ($teil) {
            'y-cruncher' { $da = Test-Path -LiteralPath (Join-Path $Ziel 'y-cruncher\Binaries') }
            'p95'        { $da = Test-Path -LiteralPath (Join-Path $Ziel 'p95\prime95.exe') }
            'zenstates'  { $da = (Test-Path -LiteralPath (Join-Path $Ziel 'zenstates\ZenStates-Core.dll')) -and (Test-Path -LiteralPath (Join-Path $Ziel 'zenstates\inpoutx64.dll')) }
            'apicid'     { $da = Test-Path -LiteralPath (Join-Path $Ziel 'APICID.exe') }
        }
        if (-not $da) { $fehlt += $TeilNamen[$teil] }
    }
    return ,$fehlt
}

# ------------------------------------------------------------ PawnIO installieren

# Ordner, in den nur Administratoren und SYSTEM schreiben dürfen (wie bei ZenTimings): Der Installer
# läuft mit erhöhten Rechten und darf zwischen Download und Start nicht ausgetauscht werden.
function New-AdminOrdner {
    $wurzel = [Environment]::GetFolderPath('CommonApplicationData')
    $rechte = New-Object System.Security.AccessControl.DirectorySecurity
    $rechte.SetAccessRuleProtection($true, $false)
    $vererbung = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    foreach ($sid in @('S-1-5-32-544', 'S-1-5-18')) {
        $konto = New-Object System.Security.Principal.SecurityIdentifier($sid)
        $regel = New-Object System.Security.AccessControl.FileSystemAccessRule($konto, [System.Security.AccessControl.FileSystemRights]::FullControl, $vererbung, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)
        $rechte.AddAccessRule($regel)
    }
    for ($versuch = 0; $versuch -lt 5; $versuch++) {
        $pfad = Join-Path $wurzel ('ZenStep_PawnIO_' + [guid]::NewGuid().ToString('N'))
        if (Test-Path -LiteralPath $pfad) { continue }
        [void][System.IO.Directory]::CreateDirectory($pfad, $rechte)
        return $pfad
    }
    throw 'Es ließ sich kein geschützter Arbeitsordner anlegen.'
}

function Get-PawnIoVersion {
    try { return [string](Get-ItemProperty -LiteralPath $PawnIoSchluessel -Name 'DisplayVersion' -ErrorAction Stop).DisplayVersion } catch { return '' }
}

function Install-PawnIo {
    if (Test-Path -LiteralPath $PawnIoSchluessel) {
        Set-Status 'fertig' ('PawnIO ist bereits installiert (Version ' + (Get-PawnIoVersion) + ').') 100
        return
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ordner = New-AdminOrdner
    try {
        $datei = Join-Path $ordner 'PawnIO_setup.exe'
        Set-Status 'laeuft' 'Lade den PawnIO-Installer …' 5
        Save-Download $PawnIoUrl $datei 'den PawnIO-Installer'
        Set-Status 'laeuft' 'Prüfe die Signatur des Installers …' 70
        $signatur = Get-AuthenticodeSignature -LiteralPath $datei
        $inhaber = ''
        if ($null -ne $signatur.SignerCertificate) { $inhaber = [string]$signatur.SignerCertificate.Subject }
        if ($signatur.Status -ne 'Valid' -or $inhaber -notmatch '(^|,\s*)O=namazso(,|$)') {
            throw ('Der Installer ist nicht gültig von namazso signiert (' + $signatur.Status + '). Bitte PawnIO von pawnio.eu installieren.')
        }
        Set-Status 'laeuft' 'Installiere PawnIO …' 80
        $prozess = Start-Process -FilePath $datei -ArgumentList '-install -silent' -WorkingDirectory $ordner -PassThru
        $null = $prozess.Handle
        if (-not $prozess.WaitForExit(300000)) {
            try { $prozess.Kill() } catch { }
            throw 'Der PawnIO-Installer hat nach 5 Minuten nicht geantwortet.'
        }
        $code = $prozess.ExitCode
        if ($code -ne 0 -and $code -ne 3010) { throw ('Der PawnIO-Installer meldete den Fehler ' + $code + '.') }
        if (-not (Test-Path -LiteralPath $PawnIoSchluessel)) { throw 'Der Installer lief durch, PawnIO ist aber nicht eingetragen.' }
        $text = 'PawnIO ' + (Get-PawnIoVersion) + ' installiert.'
        if ($code -eq 3010) { $text += ' Windows braucht einen Neustart, bevor der Treiber aktiv ist.' }
        Set-Status 'fertig' $text 100
    } finally {
        try { Remove-Item -LiteralPath $ordner -Recurse -Force -ErrorAction Stop } catch { }
    }
}

# ------------------------------------------------------------ inpoutx64 nach dem Ende von ZenStep entfernen

function Write-Ergebnis([string]$text) {
    Write-Host $text
    if (-not $StatusDatei) { return }
    $json = ConvertTo-Json -InputObject @{ zeit = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ss'); text = $text } -Compress
    try { [System.IO.File]::WriteAllText($StatusDatei, $json, $utf8) } catch { }
}

# Wie ZenTimings: erst nach dem Ende von ZenStep sind alle Zugriffe auf den Treiber geschlossen.
function Remove-InpOutNachEnde {
    if ($ElternPid -gt 0) {
        try { ([System.Diagnostics.Process]::GetProcessById($ElternPid)).WaitForExit() } catch { }
    }
    Start-Sleep -Seconds 2
    # Läuft (oder startet gerade) der ZenStep-Server, bleiben Treiber und Marke: Sein eigener Wächter räumt nach seinem Ende auf.
    $server = $null
    try {
        if ([System.Threading.Mutex]::TryOpenExisting('Global\ZenStep', [ref]$server)) { $server.Dispose(); return }
    } catch { return }
    $dienst = Get-Service -Name 'inpoutx64' -ErrorAction SilentlyContinue
    if ($null -eq $dienst) {
        if ($Marke) { Remove-Item -LiteralPath $Marke -Force -ErrorAction SilentlyContinue }
        return
    }
    foreach ($prozess in @(Get-Process -ErrorAction SilentlyContinue)) {
        try {
            foreach ($modul in $prozess.Modules) {
                if ($modul.ModuleName -ieq 'inpoutx64.dll') {
                    Write-Ergebnis ('inpoutx64 bleibt installiert, weil ' + $prozess.ProcessName + ' den Treiber gerade nutzt.')
                    return
                }
            }
        } catch { }
    }
    if ($dienst.Status -ne 'Stopped') {
        try {
            $dienst.Stop()
            $dienst.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(10))
        } catch {
            Write-Ergebnis 'inpoutx64 bleibt installiert, weil sich der Treiber nicht stoppen ließ.'
            return
        }
    }
    try { $null = & sc.exe delete inpoutx64 } catch { }
    $datei = Join-Path $env:SystemRoot 'System32\drivers\inpoutx64.sys'
    for ($versuch = 0; $versuch -lt 10 -and (Test-Path -LiteralPath $datei); $versuch++) {
        try { Remove-Item -LiteralPath $datei -Force -ErrorAction Stop } catch { Start-Sleep -Milliseconds 500 }
    }
    if ($null -ne (Get-Service -Name 'inpoutx64' -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $datei)) {
        Write-Ergebnis 'inpoutx64 ließ sich nicht vollständig entfernen.'
        return
    }
    if ($Marke) { Remove-Item -LiteralPath $Marke -Force -ErrorAction SilentlyContinue }
    Write-Ergebnis 'inpoutx64 wieder entfernt.'
}

# ------------------------------------------------------------ Ablauf

if ($Aufgabe -eq 'InpOut') {
    try { Remove-InpOutNachEnde } catch { Write-Ergebnis ('inpoutx64: ' + $_.Exception.Message) }
    exit 0
}
if ($Aufgabe -eq 'PawnIO') {
    try {
        Install-PawnIo
        exit 0
    } catch {
        Set-Status 'fehler' $_.Exception.Message 0
        exit 1
    }
}
if (-not $Ziel) {
    Set-Status 'fehler' 'Kein Zielordner angegeben (-Ziel).' 0
    exit 1
}

try {
    [void][System.IO.Directory]::CreateDirectory($Ziel)
    $Ziel = (Resolve-Path -LiteralPath $Ziel).Path
    if ($Quelle) {
        Set-Status 'laeuft' 'Übernehme die Programme aus dem CoreCycler-Ordner …' 5
        Copy-AusOrdner $Quelle
        $herkunft = 'aus ' + $Quelle
    } else {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $herkunft = ''
        if (-not $Nur -or $Nur -eq 'p95') {
            # Klappt es beim Hersteller nicht, bleibt die Regel stehen, und Prime95 kommt aus dem CoreCycler-Paket.
            try {
                Save-Prime95
                $Regeln = @($Regeln | Where-Object { $_.teil -ne 'p95' })
                $herkunft = 'von mersenne.org'
            } catch { Write-Host $_.Exception.Message }
        }
        if ($Regeln.Count -gt 0) {
            Set-Status 'laeuft' 'Ermittle die aktuelle CoreCycler-Version …' 2
            $tag = Get-NeuesteVersion
            if (-not $tag) { $tag = $ersatzVersion }
            $nurDateien = (@($Regeln | Where-Object { $_.ordner }).Count -eq 0)
            if ($Nur -and $nurDateien) {
                Save-Einzeldateien $tag
            } else {
                $zip = Get-Paket $tag
                Set-Status 'laeuft' 'Entpacke …' 65
                Expand-Auswahl $zip
            }
            if ($herkunft) { $herkunft = ', Prime95 ' + $herkunft }
            $herkunft = 'aus CoreCycler ' + $tag + $herkunft
        }
    }
    Get-ChildItem -LiteralPath $Ziel -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue
    # ryzen-smu-cli (braucht .NET 8) wird nicht mehr verwendet.
    $veraltet = Join-Path $Ziel 'ryzen-smu-cli'
    if (Test-Path -LiteralPath $veraltet) { Remove-Item -LiteralPath $veraltet -Recurse -Force -ErrorAction SilentlyContinue }

    $teile = @('y-cruncher', 'p95', 'zenstates')
    if ($Nur) { $teile = @($Nur) }
    $fehlt = Get-Fehlende $teile
    if ($fehlt.Count -gt 0) { throw ('Nach der Installation fehlen: ' + ($fehlt -join ', ') + '.') }
    # Sind alle Komponenten da, wird das zwischengespeicherte Paket nicht mehr gebraucht.
    if ((Get-Fehlende @('y-cruncher', 'p95', 'zenstates', 'apicid')).Count -eq 0) {
        foreach ($alt in @(Get-ChildItem -LiteralPath $env:TEMP -Filter 'ZenStep-CoreCycler-*.zip*' -File -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $alt.FullName -Force -ErrorAction SilentlyContinue
        }
    }

    if ($Nur) {
        Set-Status 'fertig' ($TeilNamen[$Nur] + ' geladen (' + $herkunft + ').') 100
    } else {
        Set-Status 'fertig' ('Komponenten installiert (' + $herkunft + ').') 100
    }
    exit 0
} catch {
    Set-Status 'fehler' $_.Exception.Message 0
    exit 1
}
