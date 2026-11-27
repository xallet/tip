# PipeWire audio adapter

`xallet.app/tip/pipewire` implements [ext](https://github.com/webong/ext)'s `res/system/capture/audio` with
`pw-dump`, `pw-record`, and `pw-play`. It owns PipeWire PCM device listing,
direction-prefixed device identities, and bounded S16_LE streaming.

The caller selects the device and supplies the packet bounds; the adapter
chooses no card, default device, mixer state, or routing policy. PipeWire is a
selectable native audio stack, so this backend is an adapter. The shared
`res/system/capture/audio` contract and the PulseAudio adapter remain separate, and no
library selects among them by name.

Run ext's [`scripts/verify-linux-desktop.sh`](https://github.com/webong/ext/blob/main/scripts/verify-linux-desktop.sh) on Linux to verify capture and playback
against isolated virtual PipeWire endpoints. Opt-in native tests fail when a
required tool, service, or caller-supplied test endpoint is missing.
