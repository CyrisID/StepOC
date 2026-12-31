# StepOC

**Ein Programm, zwei Namen: Auf AMD Ryzen lotet ZenStep den Curve Optimizer aus,
auf Intel lotet CoreStep den Takt aus. Kern für Kern, geprüft, unter Windows im
Browser.**

Beim Start erkennt das Programm den Prozessor und zeigt sich als ZenStep oder
als CoreStep. Beide prüfen jeden Kern einzeln, setzen den nächsten Wert im
laufenden Windows und gehen nach jedem bestandenen Test einen Schritt weiter.
Kein Neustart für jeden Versuch, keine Tabelle von Hand: Am Ende stehen die
Werte da, die du ins BIOS überträgst.

## ZenStep für AMD Ryzen

Auf einem Ryzen arbeitet ZenStep mit dem Curve Optimizer und senkt den Wert
jedes Kerns, bis seine Grenze gefunden ist.

![Der Prüfstand von ZenStep](docs/bilder/zenstep-pruefstand.webp)

<sub>Alle Bilder zeigen erfundene Musterdaten.</sub>

- **Curve Optimizer je Kern** lesen und setzen, gültig bis zum Neustart
- **PBO-Grenzen:** PPT, TDC, EDC, Skalar und Boost-Grenze
- **Die-Karte** mit den CCDs, dem 3D V-Cache und den bevorzugten Kernen
- **Werte fürs BIOS:** das Ergebnis als Liste zum Übertragen
- **Timings:** Takt, Latenzen, Spannungen und Terminierung des Speichers auf
  einer Seite

<table>
  <tr>
    <th width="50%">Curve Optimizer</th>
    <th width="50%">Timings</th>
  </tr>
  <tr>
    <td><img src="docs/bilder/curve-optimizer.webp" alt="Curve Optimizer, PBO-Grenzen und Profile"></td>
    <td><img src="docs/bilder/speicher.webp" alt="Takt, Timings und Spannungen des Speichers"></td>
  </tr>
</table>

## CoreStep für Intel

Auf einem Intel-Prozessor arbeitet CoreStep mit dem Takt je Kern und hebt den
Multiplikator, bis die Grenze gefunden ist. Ausgelegt ist es auf Core Ultra 200S
(Arrow Lake).

![Der Prüfstand von CoreStep mit P-Kernen und E-Gruppen](docs/bilder/corestep-pruefstand.webp)

- **Takt je Kern:** P-Kerne einzeln, E-Kerne je Gruppe zu vier Kernen. Geprüft
  wird trotzdem jeder E-Kern für sich.
- **Erst die P-Kerne, dann die E-Gruppen.** Zum Schluss rechnen alle Kerne
  gleichzeitig, zuerst y-cruncher VT3 mit großem Speicher, danach die gewählten
  Tests. Fällt dabei ein Kern aus, senkt CoreStep ihn um eine Stufe und beginnt
  die Prüfung von vorn.
- **Volllast** auch als eigener Modus: Alle Kerne rechnen gleichzeitig mit dem
  aktuellen Takt.
- **Spannung nur anheben:** ein Aufschlag bis +50 mV für alle Kerne gemeinsam,
  absenken geht im BIOS. CoreStep läuft mit eingeschalteter Speicherintegrität
  (VBS) und Undervolt Protection.
- **Leistungsgrenzen** PL1 und PL2, gültig bis zum Neustart
- **NGU und D2D:** Beide Takte lassen sich nur im BIOS ändern. CoreStep misst,
  was eine Einstellung bei Latenz und Durchsatz des Speichers bringt, prüft sie
  mit einem Stresstest und stellt die Messungen nebeneinander. Auf dem ASUS ROG
  Maximus Z890 Hero liest es beide Takte aus den BIOS-Einstellungen.
- **Timings:** Takt, Latenzen, Refresh, Turnarounds und Laufzeiten (RTL) aus dem
  Speichercontroller, dazu die eingebauten Module
- **Werte fürs BIOS:** die gefundenen Multiplikatoren je Kern und je E-Gruppe

Die Seite Einrichtung zeigt, was CoreStep erkannt hat und was der Prozessor
zulässt:

![CoreStep erkennt den Prozessor und zeigt, was sich einstellen lässt](docs/bilder/corestep-erkennung.webp)

<table>
  <tr>
    <th width="50%">Takt je Kern</th>
    <th width="50%">NGU und D2D</th>
  </tr>
  <tr>
    <td><img src="docs/bilder/takt-je-kern.webp" alt="Takt je Kern, Spannung und Leistungsgrenzen"></td>
    <td><img src="docs/bilder/ngu-d2d.webp" alt="Messung und Vergleich von NGU und D2D"></td>
  </tr>
</table>

## Was beide können

- **Prüfen, Absichern, Ausloten:** *Prüfen* testet jeden Kern mit den aktuellen
  Werten und verändert nichts. *Absichern* nimmt einen Kern nach einem Fehler
  einen Schritt zurück, bis alle Kerne bestehen. *Ausloten* geht nach jedem
  bestandenen Test einen Schritt weiter und sucht so die Grenze jedes Kerns.
- **Drei Prüfprogramme:** y-cruncher, Prime95 und ein eigener Code-Test, der
  Last wie beim Kompilieren erzeugt und jedes Ergebnis auf das Bit genau prüft.
  Mit Lastwechseln springt der Kern dabei ständig zwischen Leerlauf und vollem
  Takt.
- **Profile:** Werte speichern, mit einem Klick anwenden oder nach jeder
  Anmeldung setzen lassen. Gab es seit dem letzten Anwenden einen Absturz,
  bleibt das Profil weg.
- **Überwachung:** WHEA-Meldungen am geprüften Kern zählen als Fehler, auf
  Wunsch pausiert eine Temperaturgrenze den Lauf. Nach einem Absturz geht der
  Lauf nach der Anmeldung weiter, der abgestürzte Kern gilt als fehlgeschlagen.
- **Benchmark** mit y-cruncher, je Kern oder mit allen Kernen, samt Vergleich
  zweier Läufe
- **Dunkel oder Silber:** Die Farbe der Oberfläche lässt sich in den
  Einstellungen umschalten.
- **RAM-Test** mit eigenem Prüfprogramm und einem Profil für DDR5, aufgebaut auf
  anta777 Extreme und DDR5 Ryzen3D
- **Diagnose (Beta):** sagt nach einem Fehler oder Absturz, woran es liegt, mehr
  dazu [weiter unten](#diagnose-beta)
- **Fernanzeige:** den Fortschritt am Fernseher oder Handy im Heimnetz ansehen
- **Protokoll** als Textdatei, je Tag eine, im Ordner
  `C:\ProgramData\StepOC\protokolle`

<table>
  <tr>
    <th width="50%">Benchmark</th>
    <th width="50%">RAM-Test</th>
  </tr>
  <tr>
    <td><img src="docs/bilder/benchmark.webp" alt="Benchmark mit Vergleich je Kern"></td>
    <td><img src="docs/bilder/ram-test.webp" alt="Laufender RAM-Test"></td>
  </tr>
</table>

In Silber sieht die Oberfläche so aus:

![Der Prüfstand von CoreStep in Silber](docs/bilder/silber.webp)

## Diagnose (Beta)

Schlägt ein Lauf fehl oder stürzt der PC dabei ab, sagt die Diagnose, woran es
liegt: an einem Kern, an der gemeinsamen Versorgung, am L3-Cache, an Hitze oder
doch am Weg zum RAM. Dazu nennt sie der Reihe nach, was sich ändern lässt.

- **Spuren im Prozessor:** Sie liest auch, was der Prozessor selbst festhält:
  Fehlerregister, Intels CrashLog und bei AMD den Neustartgrund.
- **Zwei eigene Messungen** zählen Fehler: die eine in acht Teilen jedes Kerns,
  die andere auf dem Weg zwischen Kern und Speicherzelle.
- **Der Riegel zum Fehler:** Bei Core Ultra 200S nennt CoreStep auch den Riegel.
  Dafür braucht dein Windows-Konto einmal das Recht *Sperren von Seiten im
  Speicher*, eintragen lässt es sich auf der Seite Einrichtung. Gelingt die
  Zuordnung auf deinem Rechner nicht, bleibt der Riegel weg.
- **Gegenprobe:** Nach einer Änderung zeigt sie, ob die Fehler wirklich seltener
  wurden oder ob der Unterschied Zufall sein kann.
- **Normale Läufe vergleichen:** Jeder Lauf merkt sich, wie lange er mit welcher
  Einstellung ohne Fehler lief. So lassen sich zwei Einstellungen ohne eigene
  Messung vergleichen.
- **Reserve suchen:** Für Fehler, die nur alle paar Stunden kommen, sucht ein
  geführter Ablauf die Spannung mit der kleinsten Reserve.
- **Spannungen auf AMD** liest ZenStep selbst, einzutragen ist dort nichts.
- **Spannungen auf Intel:** Auf dem ASUS ROG Maximus Z890 Hero liest CoreStep aus
  den gespeicherten BIOS-Einstellungen, welche Spannungen fest eingestellt sind
  und welche auf Auto stehen, und der Sensorchip misst VccSA, VDD2 und VnnAON.
  VccDDQ, VccCLK und VccIOG übernimmt CoreStep vom Prozessor, wenn zwei davon im
  BIOS fest eingestellt sind und dort genauso stehen. Auf Auto gilt der Wert, der
  gerade anliegt, gerundet auf die Stufen im BIOS. DRAM VDD und VDDQ kommen aus
  den DDR5-Riegeln, bisher bei Reglern von Richtek. Was sich nicht lesen lässt,
  trägst du aus dem BIOS ein.

<table>
  <tr>
    <th width="50%">Kernmessung</th>
    <th width="50%">Weg der Daten</th>
  </tr>
  <tr>
    <td><img src="docs/bilder/diagnose-kerne.webp" alt="Fehler in acht Teilen jedes Kerns mit Befund"></td>
    <td><img src="docs/bilder/diagnose-speicher.webp" alt="Weg der Daten vom Kern zum Speicher mit Befund"></td>
  </tr>
</table>

Beta heißt: Der Befund ist ein Verdacht aus dem Muster der Fehler. Erst die
Gegenprobe bestätigt ihn.

## So läuft das Ausloten

ZenStep senkt den Wert eines Kerns in groben Schritten, bis der erste Test
scheitert, und geht vom letzten stabilen Wert aus in feinen Schritten weiter.
Auf die gefundene Grenze kommt ein Sicherheitsabstand. CoreStep hebt den Takt in
Stufen zu 100 MHz, das Ergebnis ist der letzte bestandene Multiplikator. Zum
Schluss prüfen beide ihre Ergebnisse noch einmal: ZenStep jeden Kern, während
alle Werte gleichzeitig gelten, CoreStep zusätzlich alle Kerne zusammen unter
Volllast. Schritte und Grenzen stellst du selbst ein.

<table>
  <tr>
    <th width="50%">ZenStep senkt den Curve Optimizer</th>
    <th width="50%">CoreStep hebt den Takt</th>
  </tr>
  <tr>
    <td><img src="docs/bilder/zenstep-ausloten.webp" alt="Verlauf eines Kerns bei ZenStep"></td>
    <td><img src="docs/bilder/corestep-ausloten.webp" alt="Verlauf eines P-Kerns bei CoreStep"></td>
  </tr>
</table>

## Fernanzeige

In den Einstellungen lässt sich eine zweite Seite nur zum Ansehen einschalten,
etwa für den Fernseher oder das Handy im selben Netz. Steuern lässt sich von
dort nichts.

![Fernanzeige während des Auslotens mit CoreStep](docs/bilder/fernanzeige.webp)

## Was du brauchst

- **Windows 10 oder 11**, 64 Bit. Windows PowerShell 5.1 ist dort schon dabei.
- **Administratorrechte**
- für ZenStep einen **AMD Ryzen mit Curve Optimizer**, also ab Ryzen 5000
  (entwickelt auf Ryzen 9000)
- für CoreStep einen **Intel Core Ultra 200S**
- den Treiber **PawnIO**. Das Programm installiert ihn auf Knopfdruck.
- einmalig **Internet** für die Prüfprogramme (rund 120 MB) oder einen
  vorhandenen Ordner von CoreCycler

## Installation

1. **Herunterladen und entpacken**, zum Beispiel nach `C:\Tools\ZenStep`. Kreuze
   vor dem Entpacken in den Eigenschaften der ZIP-Datei *Zulassen* an.

2. **`Start.cmd` starten.** Das Programm fragt nach Administratorrechten,
   erkennt den Prozessor und öffnet die Oberfläche im Browser, als ZenStep oder
   als CoreStep. Sie ist nur auf dem eigenen Rechner erreichbar. Das
   Konsolenfenster bleibt offen, solange du das Programm benutzt.

3. **Die Seite Einrichtung öffnen.** Sie zeigt, was noch fehlt. *Von GitHub
   laden* holt y-cruncher und APICID aus dem Paket von CoreCycler, bei ZenStep
   auch ZenStates-Core, dazu Prime95 direkt von mersenne.org. Liegt CoreCycler
   schon auf dem Rechner, gibst du stattdessen dessen Ordner an. Im Paket aus den
   Releases fehlt nur Prime95, dafür genügt der Knopf *Laden* in seiner Zeile.
   *Installieren* lädt den offiziellen Installer von PawnIO, prüft seine Signatur
   und richtet den Treiber ein.

   ![Die Seite Einrichtung beim ersten Start, hier ZenStep](docs/bilder/zenstep-einrichtung.webp)

4. **Auf dem Prüfstand** Modus und Prüfprogramm wählen und den Lauf starten.
   Nach dem Ausloten stehen die Ergebnisse unter *Werte fürs BIOS*.

## Aktualisieren

Das Programm mit dem Ausschalter oben rechts beenden und die neue Fassung über
die alte entpacken. Bis 0.50.4 heißt der Knopf *Server beenden* und steht auf der
Seite Einrichtung. Der Ordner `komponenten` mit den geladenen Prüfprogrammen
bleibt dabei erhalten.

Einstellungen, Profile, Läufe und Protokolle liegen seit 0.51.1 außerhalb des
Programmordners in `C:\ProgramData\StepOC`. Sie sind also auch dann noch da, wenn
die neue Fassung in einem anderen Ordner landet. Den Ordner `daten` einer älteren
Fassung übernimmt das Programm beim ersten Start. Liegt er woanders, geht das auf
der Seite Einrichtung unter *Verlauf aus älterem Ordner übernehmen*. Wer alles
entfernen will, löscht den Programmordner und `C:\ProgramData\StepOC`.

## Wenn etwas nicht geht

- **Die Oberfläche ist zu:** `Start.cmd` noch einmal starten. Läuft das Programm
  schon, öffnet es nur den Browser. Die Adresse steht auch im Konsolenfenster,
  in der Regel `http://127.0.0.1:8495/`.
- **ZenStep kann den Curve Optimizer nicht lesen:** Die Seite Einrichtung sagt
  bei jedem Punkt, was fehlt. Meist ist es PawnIO oder ZenStates-Core.
- **CoreStep meldet, die Übertaktungs-Mailbox antworte nicht:** Meist ist im
  BIOS Intel 200S Boost an, er sperrt die Mailbox. Mit VBS muss außerdem die
  Undervolt Protection eingeschaltet sein. Den Takt je Kern misst CoreStep dann
  selbst. Prüfen und Volllast gehen weiter, einstellen lässt er sich nicht.
- **Alles andere:** Das Protokoll in `C:\ProgramData\StepOC\protokolle` hält
  fest, was passiert ist und mit welchen Spannungen der PC lief.

## Auf eigene Gefahr

Wer die Grenze eines Prozessors sucht, bringt den Rechner absichtlich zum
Fehler. Abstürze gehören dazu, und ein instabiler Rechner kann Dateien
beschädigen. Speichere deine Arbeit vorher und halte eine Datensicherung bereit.
Gesetzte Werte gelten bis zum nächsten Neustart, solange du kein Profil bei der
Anmeldung setzen lässt. Was dauerhaft gelten soll, trägst du selbst ins BIOS
ein. Eine Gewähr gibt es nicht.

ZenStep und CoreStep sind ein privates Projekt und stehen in keiner Verbindung
zu AMD oder Intel. Ryzen und Core sind Marken ihrer Inhaber.

## Fremde Programme

Nicht im Repository, das Programm lädt sie bei der Einrichtung aus dem Paket von
[CoreCycler](https://github.com/sp00n/CoreCycler):
[y-cruncher](http://www.numberworld.org/y-cruncher/),
[ZenStates-Core](https://github.com/irusanov/ZenStates-Core) (GPL-3.0) mit
inpoutx64 sowie [APICID](https://github.com/sp00n/APICID) (MIT).
[Prime95](https://www.mersenne.org/download/) kommt direkt vom Hersteller und
liegt auch den Releases nicht bei, weil seine Lizenz keine Weitergabe vorsieht.
Dazu kommt der Treiber [PawnIO](https://pawnio.eu/).

Im Repository liegen:

- die PawnIO-Module `IntelMSR.bin`, `IntelMCHBAR.bin`, `SmbusI801.bin` und
  `LpcIO.bin` (LGPL-2.1, der Wortlaut liegt daneben). Ihr Quelltext liegt bei
  [PawnIO.Modules](https://github.com/namazso/PawnIO.Modules).
- `cc1.exe`, der C-Compiler aus GCC 16.2.0, für den Code-Test (GPL-3.0). Herkunft
  und Quelltext stehen in [`werkzeuge/gcc/LIZENZ.txt`](werkzeuge/gcc/LIZENZ.txt).
- die Schriften Archivo und JetBrains Mono (SIL Open Font License 1.1)

Code-Test, RAM-Test, Speichermessung, Diagnose und Kernmessung im Ordner
`werkzeuge` sind aus den Quelltexten im Ordner `quelle` gebaut. Wie sich Intels
CrashLog lesen lässt, steht in den Tabellen von
[intel/crashlog](https://github.com/intel/crashlog) (MIT, der Wortlaut liegt in
`werkzeuge/CrashLog-Lizenz.txt`).

## Lizenz

GPL-3.0-or-later, der Wortlaut steht in [`LICENSE`](LICENSE).
