# De TurnOver-laag

TurnOver houdt zijn eigen commando's achter één toets, zodat het je apps nooit een toetscombinatie afneemt: druk op
**Command Control komma**, hoor "TurnOver", en druk dan een letter. Het werkt in elke app, ook in apps die VoiceOver
leest.

## De letters

| Letter | Wat het doet |
|---|---|
| M | Het TurnOver-menu |
| S | Het venster Instellingen: alle instellingen, onderdelen aan de zijkant |
| T | Wisselt de app op de voorgrond tussen TurnOver en VoiceOver, en onthoudt dat (ook meteen: Command Control Shift T) |
| D | Direct: elke toets gaat rechtstreeks naar de app op de voorgrond en TurnOver en VoiceOver zeggen daar allebei niets, voor een game of app die zelf spreekt. Command-combinaties (Command Tab, Command Q) werken nog. Nogmaals D om te stoppen; wordt onthouden |
| A | Wie leest: TurnOver in zijn apps, TurnOver overal, of VoiceOver overal |
| W | Vraagt om TurnOver-ondersteuning voor de app op de voorgrond |
| V | Kopieert je VoiceOver-instellingen: stem, snelheid, toonhoogte, uitvoerigheid |
| K | Gaat rond langs de toetsenbordstijlen: VoiceOver-toetsen, NVDA-toetsen, JAWS-toetsen |
| J | "Dat was fout": markeert dit moment voor je volgende feedbackrapport |
| H | Deze handleiding |
| I | Beschrijft de afbeelding onder de cursor van TurnOver |
| C | Kopieert het laatste wat TurnOver zei |
| G | Gebarenbediening met het trackpad aan of uit (experimenteel) |
| R | Schermherkenning: leest een venster van het scherm zelf |
| Schuine streep | Alle toetscombinaties die werken waar je bent, in een lijst; Return voert er een uit |

Elke andere toets leest de lijst opnieuw voor. Escape, of drie seconden zonder letter, annuleert.

## Command Control punt

Eén druk start of stopt TurnOver waar je ook bent, zelfs als TurnOver niet meer antwoordt: een klein hulpprogramma,
TurnOver Key, luistert er vanaf het inloggen naar.

## Het TurnOver-menu

- **Deze app:** wie de app op de voorgrond leest, en de eigen commando's van die app. Apps waarvan de ondersteuning
  nieuw is, zeggen "experimentele ondersteuning".
- **Instellingen:** spraak (met de stem voor alles lezen), toetsenbord, braille, documenten, webpagina's, geluiden, en
  Experimenteel.
- **Apps:** welke apps TurnOver leest.
- **Toetsen:** alle toetscombinaties, toetsenbordhulp en je eigen toetsen.
- **Stuur feedback, Over en updates, Stop.**

In het menu opent pijl-rechts of Return een submenu of wijzigt een instelling; op een getal (snelheid, volume) zet
pijl-links het lager. Instellingen die TurnOver opnieuw starten, veranderen alleen met Return.

## Geluiden

In Instellingen, Geluiden, kies je bij "Wiens geluiden" tussen de geluiden van VoiceOver en die van TurnOver zelf. Je
kunt ook eigen geluiden toevoegen.

Een klankset is een map met één audiobestand voor elk ding dat TurnOver kan laten horen, zoals een rand, een onderdeel
indrukken, een menu dat opent of een pagina die klaar is met laden. De naam van het bestand, zonder extensie, zegt voor
welke gebeurtenis het is, bijvoorbeeld `boundary.wav`. Wav-, aiff-, aif-, caf-, m4a- en mp3-bestanden werken allemaal.

- **Open de map met klanksets:** een knop naast de keuze. Die toont de map, in Application Support, TurnOver, Sound
  Sets, en maakt hem aan als hij er nog niet is.
- **Maak een startset:** een knop naast de keuze. Die maakt een nieuwe map, "My sounds" (dan "My sounds 2" enzovoort),
  met de eigen geluiden van TurnOver als wav-bestanden onder de juiste namen, en een "Read me.txt" die het bestand van
  elke gebeurtenis noemt, met een regel over wat het is.
- **Een set kiezen:** elke map in de map Sound Sets staat op naam in "Wiens geluiden", na die van VoiceOver en
  TurnOver. De lijst wordt opnieuw gelezen elke keer dat het paneel Geluiden opent.

Vervang een bestand door je eigen bestand en houd de naam gelijk. Verwijder een bestand om voor die gebeurtenis het
eigen geluid van TurnOver te krijgen. Een leeg bestand betekent stilte voor die gebeurtenis. Een bestand dat TurnOver
niet kan afspelen, telt als ontbrekend. Om een set te delen, maak je een zip van de map; wie hem ontvangt, pakt hem uit
in zijn eigen map Sound Sets. Als de map van een gekozen set wordt verwijderd, spelen de eigen geluiden van TurnOver.
