# Problemen oplossen en feedback

## TurnOver reageert niet meer

VoiceOver komt binnen een paar seconden vanzelf terug, en je toetsen werken weer; als TurnOver dan nog vastzit,
start het zichzelf opnieuw. **Command Control punt** stopt of start het, waar je ook bent.

## Helemaal geen geluid

Als zelfs VoiceOver stil is, is de geluidsdienst van macOS misschien gestopt. Voer dit uit in Terminal en typ je
wachtwoord:

```
sudo killall coreaudiod
```

Of start de Mac opnieuw. Druk daarna op Command Control punt om TurnOver te starten.

## Forceer stop, uitgesproken

Command Option Escape toont de apps die draaien: kies er een, en forceer dan het stoppen, vraag de app om te stoppen,
of annuleer.

## Feedback sturen

- Op het moment dat er iets misgaat: **Command Control komma, J** markeert het, en je gaat verder.
- Als je zover bent: het TurnOver-menu, Stuur feedback. Er wordt een rapport op je bureaublad bewaard, en het
  probleemformulier van TurnOver opent op GitHub, met je build en je Mac al ingevuld. Zeg in een zin wat je deed en
  wat je verwachtte, en sleep het rapport erin als je wilt. Rapporten op GitHub zijn openbaar: kies het rapport zonder
  wat TurnOver zei als er iets privés op het scherm stond.
- Om te helpen met een app: ga naar de app, dan het TurnOver-menu, Deze app, Help deze app te verbeteren. Vertel ons
  wat er mis is opent het formulier op GitHub, ingevuld met hoe de app is opgebouwd (nooit wat erin staat). Meer staat
  in [TurnOver helpen je apps te lezen](helping-turnover.html).
- Je hebt een gratis GitHub-account nodig om iets te plaatsen. TurnOver is een project in de vrije tijd: elk rapport
  wordt gelezen, maar een antwoord kan even duren.

## TurnOver verwijderen

Het TurnOver-menu, Over en updates, Verwijder TurnOver: alleen de app (je instellingen blijven), of alles
(instellingen, logboeken, toestemmingen en inlogonderdelen). Dat laatste zet ook VoiceOver aan en haalt weg wat een
eerdere TurnOver in de instellingen van VoiceOver heeft gezet.
