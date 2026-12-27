# Xfinity Channels

Change the channel in Xfinity Stream without backing out to the guide. The package includes a tweak for the app, a small command-line tool called `xfch`, and an optional RemoteCompanion add-on.

## What it does

- `xfch up` and `xfch down` step through channels in the same order as the All Channels guide, skipping channels that don't exist.
- `xfch 543` tunes directly to a channel. `xfch tune 543` works too.
- `xfch tune relaxing vibes` (or `xfch relaxing vibes`) matches a channel by network, call sign, or current listing title (such as Music Choice stations).
- Use `--favorites` or `--all` to pick the list for one command. Without a flag, channel up and down follow the Favorites Only switch in RemoteCompanion.
- If Xfinity Stream isn't open, `xfch` wakes the screen, opens the app, and waits for the tweak before sending the command. Channel up and down start from the last channel that was playing.
- With an AirPlay speaker connected, the tweak hides the player controls after the usual delay instead of leaving them on the screen.

## Requirements

- Rootless jailbroken iPhone or iPad on iOS 15 or later (tested on iOS 15.8.8 with Xfinity Stream 7.25.3)
- [RemoteCompanion](https://github.com/saihgupr/remotecompanion) if you want the add-on actions and the Favorites Only setting

## Install

Download the latest `.deb` from [Releases](https://github.com/saihgupr/XfinityChannels/releases), then install it with Sileo, Zebra, Filza, or over SSH:

```sh
dpkg -i com.saihgupr.xfinitychannels_*.deb
```

Restart Xfinity Stream after installing so the tweak loads.

## Build from source

```sh
THEOS=/opt/theos make package
```

## Usage

On the device over SSH:

```sh
xfch up
xfch down
xfch up --favorites
xfch down --all
xfch 543
xfch tune 543
xfch tune relaxing vibes
xfch tune nbc
```

`xfch` installs to `/var/jb/usr/bin/xfch`, so it is on the default PATH for rootless jailbreaks.

## RemoteCompanion add-on

The package installs the add-on file at `/var/jb/Library/RemoteCompanion/AddOns/xfinity.json`. RemoteCompanion picks it up automatically and lists it as Xfinity Stream.

The add-on has three actions: Channel Up, Channel Down, and Tune Channel. Channel Up and Channel Down each have a Channels option for Favorites Only or All Channels. There is also a Favorites Only switch in the add-on settings.

Tune Channel accepts a channel number or station name and registers `assistantPhrases` for the RemoteCompanion Assistant (for example, `"play relaxing vibes on stream"`, `"put on joyful instrumentals on stream"`, `"tune light classical on xfinity"`, or `"watch nbc on stream"`). It opens Xfinity Stream and then tunes via `xfch`.

The add-on runs the same `xfch` tool, so it can open Xfinity Stream and wait for the app when it was closed.

## Debugging

The tweak writes a log to `xfch.log` in the Xfinity Stream app's temporary folder. Over SSH, find it with:

```sh
find /var/mobile/Containers/Data/Application -name xfch.log
```

## Support & Feedback

If something isn't working or you have an idea for the tweak, [open an issue](https://github.com/saihgupr/XfinityChannels/issues).

Xfinity Channels is free and open source. If you find it useful, consider giving the repo a star or making a donation to support development!

[![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/saihgupr)
