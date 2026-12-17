# TurnOver en VoiceOver

TurnOver is een tweede schermlezer voor de Mac, een keuze naast VoiceOver. Er spreekt één schermlezer tegelijk, zoals
op elke andere computer: zolang TurnOver aanstaat, leest het alles en staat VoiceOver uit; zet TurnOver uit en
VoiceOver is terug. Jij kiest welke je gebruikt, en hoe vaak je wisselt.

## Wat je kunt verwachten

- **Command Control punt** zet TurnOver uit en aan, waar je ook bent. TurnOver zet VoiceOver uit als het start en
  weer aan als het stopt, zodat je nooit zonder spraak zit.
- TurnOver leest wachtwoordvelden en de eigen vragen van macOS (wachtwoorden, Touch ID, vragen om toestemming) zelf.
  Wat je in een wachtwoordveld typt, wordt nooit uitgesproken of vastgelegd: je hoort voor elk teken een klik of
  "ster", nooit het teken zelf. [Privacy en beveiliging](privacy-and-security.html) vertelt meer.
- Als TurnOver stopt of langer dan een paar seconden vastloopt, gaat VoiceOver aan, en start TurnOver opnieuw.
- Er verandert niets aan VoiceOver: de instellingen, stemmen en activiteiten blijven zoals ze zijn.

## Apps bij VoiceOver houden

Als VoiceOver een app voor jou beter leest, kan het die app houden terwijl TurnOver de rest leest. Druk in de app op
**Command Control Shift T**: VoiceOver neemt hem over, en TurnOver onthoudt je keuze voor de volgende keer. Dezelfde
toets geeft hem terug aan TurnOver. De eerste keer zet dit **Schermlezer per app** aan, in Instellingen, Gedrag van de
schermlezer, waar je het ook weer uit kunt zetten.

De lijst met apps van VoiceOver staat onder Hulpmiddelen in het TurnOver-menu, waar je er ook een uit kunt
verwijderen. Met Schermlezer per app aan kun je ook een modus kiezen: TurnOver overal behalve in je VoiceOver-apps (de
gewone), TurnOver alleen in zijn eigen apps, of VoiceOver overal.

## Het wisselen

Instellingen, Gedrag van de schermlezer, **TurnOver en VoiceOver wisselen af** staat aan, tenzij je het uitzet. Aan gaat
de ene schermlezer aan als de andere uitgaat. Uit heeft elk zijn eigen schakelaar en zet geen van beide de andere aan
of uit; dat is voor VoiceOver dat leest in een virtuele machine zoals Parallels. Hoe dan ook: zolang VoiceOver
aanstaat, is TurnOver stil.

## CoExist (experimenteel)

CoExist is een oudere manier van werken, bewaard als experiment en uit tenzij je het aanzet (Instellingen, Gedrag van
de schermlezer, Experimenteel). Wijzigen start TurnOver opnieuw. Het vraagt macOS 14.2 of nieuwer; op eerdere versies
werkt TurnOver op de gewone manier.

### Wie wat leest

Met CoExist aan blijft VoiceOver de hele tijd aan. TurnOver leest de apps die het heeft gekregen, en VoiceOver leest de
rest. In een app die TurnOver leest, wordt het geluid van VoiceOver stilgezet, zodat je één stem hoort; in elke andere
app spreekt VoiceOver zoals altijd. Welke apps TurnOver leest, hangt af van de modus die je kiest (zie Apps bij
VoiceOver houden). Command Control Shift T wijzigt de schermlezer voor de app op de voorgrond.

### Braille

VoiceOver houdt je brailleleesregel zolang CoExist aanstaat, in elke app. TurnOver stuurt de leesregel in die tijd
helemaal niet aan, dus er is geen braille van TurnOver, ook niet in de apps die het leest. Heb je de braille van
TurnOver nodig, zet CoExist dan uit en gebruik het wisselen hierboven.

### Meldingen, wachtwoorden en vragen

In een app die TurnOver leest, leest TurnOver de eigen meldingen en wachtwoordvelden van die app. Wat je in een
wachtwoordveld typt, wordt nooit uitgesproken of vastgelegd. In een app die VoiceOver leest, leest VoiceOver ze. De
bewaker van TurnOver voor de eigen vragen van macOS (wachtwoorden, Touch ID, vragen om toestemming) blijft draaien
terwijl het een stap terug heeft gedaan, dus bij zo'n vraag kun je zowel TurnOver als VoiceOver horen, en een vraag
die een echte toetsaanslag nodig heeft, kan er een nodig hebben. Als macOS om toestemming voor audio vraagt terwijl
VoiceOver stil staat, hoor je misschien niets.

### Het TurnOver-menu

Waar VoiceOver leest, druk je op **Command Control komma** en dan **M** om het menu van TurnOver te openen. Dezelfde
laag heeft S voor instellingen, T voor de schermlezer, D voor Direct en A voor de leesmodus; elke andere toets leest
je de lijst voor. Sommige commando's, zoals het menu, lenen TurnOver even en geven dan terug. De eigen
plug-incommando's van een app staan niet in de lijst waar VoiceOver leest.

### NVDA- en JAWS-toetsen waar VoiceOver leest

Zet in Instellingen, onder Toetsenbord, **NVDA- en JAWS-toetsen waar VoiceOver ook leest** aan. Gebruik de
schermlezertoets met N in de NVDA-stijl, of met Control Shift J in de JAWS-stijl, om het menu van TurnOver te openen.
VoiceOver blijft in de app spreken.

- **Wisselen tussen apps.** Option Tab opent de appkiezer. Als VoiceOver leidt, kies je een app in de appkiezer van
  VoiceOver. Voor de appwisselaar van de Mac houd je Command ingedrukt, druk je op Tab tot je bij de app bent die je
  wilt, en laat je Command los. Druk ook op Shift terwijl je Command vasthoudt om terug te gaan.
- **Tekst bewerken.** Control C kopieert, Control X knipt, Control V plakt, Control Z herstelt, en Control A selecteert
  alles in gewone editors. Control met pijl-links of pijl-rechts gaat per woord. Je gewone Command-combinaties werken
  ook. Terminal houdt zijn Control-toetsen. Browsers en Excel houden hun eigen gedrag voor Home en End.
- **Windows-toetscombinaties gebruiken.** De linker Option werkt als de Windows-toets. Acties met Option en een letter
  werken alleen als TurnOver weet dat de focus op een niet-bewerkbaar onderdeel staat; Option E opent de Finder,
  Option R opent Spotlight, Option B gaat naar de statusmenu's, en Option T naar het Dock. Control Shift Escape opent
  Forceer stop. Shift F10 en de toepassingstoets openen een contextueel menu.
- **Een webpagina bladeren.** Gebruik H voor de volgende kop, K voor de volgende link, en Shift met een van beide
  letters om terug te gaan. Gewone letters typen in een invoerveld. De schermlezertoets met spatiebalk wisselt tussen
  bladermodus en focusmodus. Escape gaat terug naar bladeren als het document zelf de focus heeft. In de JAWS-stijl
  doet de schermlezertoets met Z dit ook. De schermlezertoets met Shift spatiebalk zet navigatie met losse letters
  apart aan en uit.
- **Toetscombinaties van de browser gebruiken.** Gebruik Control L voor de adresbalk. De Windows-combinatie Alt D voor
  de adresbalk is verwijderd. Tijdens het bladeren, of als TurnOver bevestigt dat de focus op een niet-bewerkbaar
  bedieningselement in de browser staat, gaat F6 ook naar de adresbalk, laadt F5 opnieuw, maakt Control D een
  bladwijzer van de pagina en opent Control H de geschiedenis. Command D is de gewone bladwijzercombinatie van de
  browser.
- **Menu's van VoiceOver gebruiken.** Als een menu van VoiceOver, de rotor of de appkiezer opent, gebruik je in dat
  menu de pijltoetsen, Return, Escape en letters. De eigen toetscombinaties van VoiceOver, zoals VO M, VO D en VO Shift
  M, werken nog.
- **Een onbeschikbaar commando herkennen.** Een lage toon betekent dat de gevraagde actie daar niet beschikbaar is.
  Sommige zoekopdrachten gebruiken de instelling van VoiceOver voor bediening met AppleScript. Bijvoorbeeld: met
  bediening met AppleScript uit gaat zoeken naar een genummerde kop naar een kop van elk niveau. Commando's die de
  eigen leespositie of documentbuffer van TurnOver nodig hebben, werken als TurnOver de app leest.

Met de NVDA-bureaubladindeling leest de NVDA-toets met pijl-omhoog de huidige regel, en pijl-omlaag leest vanaf de
VoiceOver-cursor verder. Voeg Shift toe aan pijl-omhoog om de geselecteerde tekst te horen. Houd Control met de
NVDA-toets vast en gebruik de pijltoetsen om de huidige spraakinstelling van VoiceOver te wijzigen of een andere
instelling te kiezen. De NVDA-toets met End meldt de statusbalk van de app.

Met NVDA-bureaublad druk je op numeriek Clear om te wisselen tussen commando's en cijfers. In de commandomodus gebruik
je 7, 8 en 9 voor regels, 4, 5 en 6 voor woorden, en 1, 2 en 3 voor tekens. Houd numeriek 0 vast als
schermlezertoets als Insert niet is ingesteld. Het numerieke toetsenblok van JAWS-bureaublad heeft een eigen indeling.
JAWS met numeriek 7 of 9 leest van het begin van de regel tot het invoegpunt, of van het invoegpunt tot het einde.
JAWS met Shift J of Shift L doet hetzelfde in een ondersteunde editor. Druk snel nog een keer op hetzelfde commando
om tot 500 tekens te spellen, terwijl de editor en het invoegpunt blijven waar ze zijn.

In beide laptopindelingen typt het numerieke toetsenblok eerst cijfers. Als Insert als schermlezertoets is ingesteld,
druk je op numeriek Clear tot je "commando's op het numerieke toetsenblok" hoort, om de NVDA-indeling van het numerieke
toetsenblok voor deze CoExist-sessie aan te zetten. Clear wisselt terug naar cijfers. Control en Option samen roepen
nog steeds de eigen commando's van VoiceOver aan.

Bediening met AppleScript in VoiceOver is nodig voor vorig en volgend teken, de spraaksnelheid wijzigen in de
laptopindeling, een pagina bekijken, de muis volgen, de spraak dempen en audio zachter zetten.
