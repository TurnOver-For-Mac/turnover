# voiceover-quiet

The small program TurnOver uses to keep VoiceOver quiet while TurnOver reads, published so anyone can check what it
does.

## What it does

The helper uses macOS audio process taps (macOS 14.2 and later). It starts a tap on VoiceOver through a private
audio device with VoiceOver still audible, so VoiceOver can read any recording permission prompt. TurnOver then
asks the helper to mute the running tap. VoiceOver keeps running and is heard again as soon as the tap stops.

## What it doesn't do

It records nothing, saves nothing, analyses nothing and sends nothing. It has no network code. The first audio
callback signals that the device is running. The callback leaves the audio buffers untouched. The whole program is
one file: `Sources/voiceover-quiet/main.swift`.

## How TurnOver talks to it

TurnOver sends one command per line on standard input. The helper writes replies on standard output.

- `prepare <generation>` starts an unmuted tap and replies `prepared <generation>` after its first audio callback.
  The device starts even while VoiceOver is silent. Each preparation uses a larger generation number than the previous one.
- `on <generation>` mutes the prepared tap for that generation and VoiceOver process. The helper reads the
  mute behavior back from Core Audio before replying `on <generation>`. If verification fails, it drops the tap.
- `denied <generation> <stage> <status>` reports Core Audio's explicit permissions error during either command.
  Other errors, including a missing audio callback, reply `failed <generation> <reason>`.
- `still <generation>` renews the matching muted tap's three-second lease. TurnOver sends it every second while using the tap.
  If the lease expires or VoiceOver's process changes, the helper drops the tap and sends `off <generation>`.
- `status <token>` replies with `status <pid> on <token>` while muted, or `status <pid> off <token>` otherwise.
- `off` and `quit` drop the tap and reply `off`. `quit` and closing TurnOver's end of the pipe end the helper.

## Building

    swift build -c release

`voiceover-quiet --self-test` checks it can reach Core Audio, without silencing anything.

MIT licence.
