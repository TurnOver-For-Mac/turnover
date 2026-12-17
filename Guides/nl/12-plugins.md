# Plug-ins

Een plug-in leert TurnOver een app: hoe de bedieningselementen heten, welke toetsen wat doen, wat er gelezen moet
worden als er iets verandert, en wat stil moet blijven. Plug-ins zijn geschreven als gegevens, niet als code: een map
met een manifest en een paar JSON-bestanden. Dat betekent: niet programmeren, niets wat een plug-in achter je rug om
kan doen, en iedereen kan er een lezen voordat hij hem installeert.

## Er een gebruiken

- **Verbeteringen die bij TurnOver horen**: die mensen hebben gedeeld en die het project heeft aangenomen. Ze zijn er
  gewoon, en staan in het plug-inmenu als "wordt geleverd met TurnOver".
- **De plug-inbibliotheek** (het TurnOver-menu, Hulpmiddelen, Plug-ins, Plug-inbibliotheek) is voorlopig gepauzeerd.
- **Installeer uit een map of van het klembord**, in hetzelfde menu, voor een plug-in die iemand je heeft gestuurd.
- **Herlaad plug-ins** nadat je er een hebt bewerkt.

## Er een maken

1. Ga naar de app, dan het TurnOver-menu, Hulpmiddelen, Plug-ins.
2. Kies **Schrijf zelf een plug-in voor deze app**: TurnOver maakt een startmap met de handleiding, een momentopname van
   het venster van de app en de menu's, zodat je kunt zien hoe de app dingen noemt.
3. Of kies **Maak een plug-in met** een AI: TurnOver geeft die de labels, tekst en menu's van het venster en het eigen
   logboek, zonder wat je typte en wat er werd uitgesproken, en de AI schrijft de eerste versie. Jij leest en wijzigt
   hem.
4. Bewerk de bestanden, en kies dan **Installeer mijn plug-in vanuit zijn map**. Laad opnieuw na elke wijziging.

Het formaat staat in [de plug-inhandleiding](https://github.com/TurnOver-For-Mac/turnover/blob/main/PLUGIN-GUIDE.md)
(in het Engels): wat een manifest bevat, hoe een regel een bedieningselement aanwijst, hoe een toets een commando
krijgt, en de controle die fouten vindt.

## Er een delen

De snelste manier is een verbetering die je in TurnOver zelf maakt (VO schuine streep met VoiceOver-toetsen, of Deze
app, Wijzig het onderdeel waar ik op sta): kies **Deel mijn wijzigingen op GitHub** in de lijst. TurnOver kopieert de
verbetering en opent een kort formulier. Verbeteringen die het project aanneemt, horen daarna voor iedereen bij
TurnOver. [TurnOver helpen je apps te lezen](helping-turnover.html) heeft de stappen.

De plug-inbibliotheek is voorlopig gepauzeerd (sinds oktober 2026): gedeelde verbeteringen bereiken mensen in plaats
daarvan met TurnOver zelf.

## Wat een plug-in niet kan

Code uitvoeren, het internet op gaan, iets lezen in een app die hij niet noemt, of de instellingen van TurnOver
wijzigen. Die grenzen zijn de bedoeling: een schermlezer ziet alles op je scherm, en een plug-in hoort dat niet groter
te maken.
