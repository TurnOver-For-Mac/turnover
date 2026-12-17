# Privacy en beveiliging

Een schermlezer moet alles op je Mac zien en elke toets horen, dus vraagt hij de krachtigste toestemmingen van macOS.
Deze pagina vertelt waar elke toestemming voor is, wat je Mac nooit verlaat, en hoe je het zelf kunt controleren.

## De toestemmingen, en waarom

- **Toegankelijkheid:** om apps, vensters en bedieningselementen te lezen, en ze voor je te verplaatsen en in te
  drukken. Elke schermlezer heeft dit nodig.
- **Invoerbewaking:** om de toetsen van TurnOver te horen (VO-toetsen, de TurnOver-laag, snelnavigatie). TurnOver
  kijkt naar een toets om te zien of het een van zijn commando's is; al het andere gaat meteen door naar de app.
- **Schermopname:** alleen voor schermherkenning en het beschrijven van een afbeelding, als je erom vraagt. Allebei
  gebeuren op je Mac.
- **Automatisering (één keer gevraagd, per app):** bijvoorbeeld Keynote, om een dia te lezen tijdens een presentatie.
- **Audio (CoExist, experimenteel en uit tenzij je het aanzet):** om het geluid van VoiceOver stil te houden terwijl
  TurnOver leest. Een klein apart programma, voiceover-quiet, zet het geluid van VoiceOver stil en gooit het weg: er
  wordt niets opgenomen, bewaard of verstuurd, en het geluid van andere apps wordt niet aangeraakt.

TurnOver vraagt niet om Volledige schijftoegang.

## Wat je Mac verlaat

TurnOver maakt uit zichzelf verbinding met deze plekken:

- **Zijn updatesite**, `doll-eye.github.io/turnover-updates`, om te kijken of er een nieuwe build is. Er wordt niets
  over jou of wat je doet verstuurd: het haalt alleen dat bestand op.
- **De openbare catalogus van Apple**, `itunes.apple.com`, als je zoekt in de App Store, Muziek of Podcasts. De woorden
  waarop je zocht en de regio van je Mac gaan naar Apple, zoals de app ze toch al naar Apple stuurt; TurnOver leest de
  antwoorden als een gewone lijst.
- **Hugging Face**, `huggingface.co`, één keer, de eerste keer dat je een natuurlijke stem kiest: het stemhulpprogramma
  van TurnOver downloadt de stem, ongeveer 170 MB, en bewaart hem op je Mac. Er wordt niets verstuurd van wat je leest
  of typt; daarna hebben de natuurlijke stemmen geen verbinding meer nodig.

Al het andere gebeurt op je Mac:

- Spraak, ook de natuurlijke stemmen, wordt op je Mac gemaakt.
- Schermherkenning en beschrijvingen van afbeeldingen gebruiken de herkenning en het model van Apple op het apparaat
  zelf.
- Spraak voor games luistert alleen op deze Mac (het neemt niets aan vanaf het netwerk), en spreekt nooit door de apps
  van Apple of een browser heen. Big Picture van Steam lezen staat uit tot je het aanzet, omdat Steam daarvoor een
  debugpoort op deze Mac opent zolang het draait; het uitzetten, of TurnOver verwijderen, haalt die weer weg.

Dingen die je zelf kiest te versturen, en die je ziet voordat ze gaan:

- **Stuur feedback** bewaart een rapport op je bureaublad en opent het probleemformulier van TurnOver op GitHub in je
  browser. Je schrijft het rapport zelf, en voegt het bestand alleen toe als je dat wilt; TurnOver verstuurt nooit
  uit zichzelf iets. Rapporten op GitHub zijn openbaar.
- **Vraag om deze app af te stemmen** opent het aanvraagformulier op GitHub, ingevuld met hoe de app is opgebouwd
  (soorten onderdelen en aantallen, nooit wat erin staat), zodat jij het kunt plaatsen.

### Controleer het zelf

Je hoeft ons niet op ons woord te geloven. Installeer een firewall die elke verbinding laat zien, zoals LuLu (gratis,
van objective-see.org) of Little Snitch, en gebruik TurnOver zoals gewoonlijk. Je ziet TurnOver contact maken met zijn
updatesite, en verder niets.

## Wat TurnOver bewaart

TurnOver houdt een logboek bij op je Mac, in je map Bibliotheek: Application Support, TurnOver, logs. Logboeken ouder
dan 30 dagen worden verwijderd.

- Het logboek legt vast wat TurnOver deed: de app, de soort onderdeel, het commando dat een toets uitvoerde.
- Het legt nooit vast wat je typt. Een getypte toets wordt geschreven als "een getypte toets", nooit de toets zelf.
- Het legt de woorden die je las niet vast. Waar een naam, een pagina of een bericht zou staan, houdt het logboek
  alleen bij hoeveel tekens het had.

Het logboek is gewone tekst: je mag het gerust openen en lezen.

Een feedbackrapport bevat deze logboeken. "Stuur een rapport met wat TurnOver zei" bevat ook wat TurnOver de laatste 15
minuten hardop zei, en dat kan de tekst zijn van een e-mail of pagina die je las; "Stuur een rapport zonder wat
TurnOver zei" laat dat weg. Hoe dan ook is het rapport een bestand op je bureaublad: jij beslist of je het toevoegt,
en omdat rapporten op GitHub openbaar zijn, kies je het rapport zonder wat TurnOver zei als er iets privés op het
scherm stond.

## Wie met TurnOver kan praten

De eigen hulpprogramma's van TurnOver (het venster Instellingen, het hulpprogramma voor Command Control punt, de
plug-intool, Windy) bereiken het via een privékanaal in de eigen map van TurnOver. Voordat er iets wordt gelezen,
controleert macOS of het programma aan de andere kant is ondertekend door de ontwikkelaar van TurnOver; elk ander
programma wordt geweigerd en de weigering wordt vastgelegd. Een kopie die je zelf bouwt zonder
ontwikkelaarscertificaat, accepteert alleen de programma's in de eigen app. Zoals bij elke app kan het
instellingenbestand van TurnOver worden gewijzigd door programma's die als jou draaien; een script waaraan je een
toets geeft, vraagt het je voordat het voor het eerst draait.

## Apps die via TurnOver spreken

Een app kan TurnOver vragen om voor hem te spreken (een game bijvoorbeeld), via een poort die alleen op deze Mac
bereikbaar is. TurnOver zoekt zelf uit welk programma het vraagt (uit de eigen gegevens van de Mac, niet uit wat de app
zegt), en vraagt je de eerste keer, bij naam, of je het vertrouwt. Een app die je toestaat, wordt alleen gehoord
zolang hij op de voorgrond staat, en kan niets anders dan spreken: geen instellingen, geen toetsen. Instellingen, Apps
die via TurnOver spreken, toont ze en wijzigt je antwoord.

## Wachtwoorden en beveiligingsvragen

TurnOver leest wachtwoordvelden en de eigen vragen van macOS zelf, en houdt wat je typt privé:

- **Wachtwoordvelden, in elke app of webpagina:** TurnOver noemt het veld, en terwijl je typt hoor je voor elk teken
  een klik of "ster", nooit het teken. Zolang een wachtwoordveld het toetsenbord heeft, houdt macOS je toetsen weg
  bij elke app behalve die waarin je typt, ook bij TurnOver.
- **Typen in een wachtwoordveld wordt nooit uitgesproken of vastgelegd** door TurnOver, ook niet waar een app verbergt
  dat het toetsenbord in zo'n veld staat.
- **De eigen vragen van macOS** (een beheerderswachtwoord, de sleutelhanger, Touch ID, vragen om toestemming):
  TurnOver leest de vraag als die verschijnt en zet je erin. macOS laat een ander programma bij sommige van deze
  vragen geen knoppen indrukken, dus als het indrukken door TurnOver wordt geweigerd, vraagt het je zelf op de
  spatiebalk te drukken.

Wil je dat VoiceOver deze leest, dan geeft CoExist (experimenteel, in Instellingen, Gedrag van de schermlezer)
wachtwoordvelden en de vragen van macOS aan VoiceOver. Zie [TurnOver en VoiceOver](coexist.html).

## Als we iets fout doen

Dan zeggen we dat hier en in Wat is er nieuw.

- **18 oktober 2026:** bij het inloggen bij Amazon in Kindle las TurnOver het wachtwoord hardop voor terwijl het werd
  getypt, omdat de pagina TurnOver vertelde dat het toetsenbord ergens anders was dan in het wachtwoordveld. Het werd
  dezelfde dag gevonden en voor elke app opgelost: typen in een wachtwoordveld wordt nooit uitgesproken of
  vastgelegd, waar de app ook zegt dat het toetsenbord is. Het kon alleen in een app die verbergt waar het
  toetsenbord is, zoals het inloggen van Kindle doet; ondersteuning voor Kindle was die dag nieuw, dus we kennen geen
  uitgebrachte build waarin het is gebeurd.

## Vragen

Stel ze op de GitHub-pagina van TurnOver (github.com/TurnOver-For-Mac/turnover), via het TurnOver-menu, Stuur feedback.
Iets waardoor zichtbaar kan worden wat iemand leest of typt, meld je het best privé, via het tabblad Security van de
repository.
