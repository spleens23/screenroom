# Screenroom on an Amazon Fire TV

Screenroom runs as an app on the Fire TV, like on an Android TV box: your library lives on the Fire TV (or a USB
drive plugged into it), and it plays 4K, HDR, Dolby Vision and Dolby Atmos on the Fire TV's own hardware.

**Which Fire TVs:** the ones that run Android apps: Fire TV Stick 4K, Fire TV Stick 4K Max, Fire TV Cube and Fire
TV Stick (3rd gen). Some recent models run Amazon's newer "Vega OS" instead and can't install Android apps. If
the steps below don't find "Install unknown apps" or "Apps from Unknown Sources", that's the reason.

## 1. Turn on developer options (once)

1. Settings → **My Fire TV** → **About**. Select the device's name (e.g. "Fire TV Stick 4K Max") **7 times**
   until it says you're a developer.
2. Back in **My Fire TV** → **Developer Options**: turn on **ADB Debugging**, and **Apps from Unknown Sources**
   (or **Install unknown apps** → Downloader, on newer software).
3. Note the Fire TV's address: Settings → My Fire TV → About → **Network** (for example `192.168.1.60`).

## 2. Install it: with the Downloader app (no computer needed)

1. On the Fire TV, search for **Downloader** (by AFTVnews) and install it.
2. Open Downloader and type this address:

   `github.com/spleens23/screenroom/releases/download/tv-latest/Screenroom-TV.apk`

3. It downloads Screenroom and asks to install it: choose **Install**, then **Open**.
4. The first time, Screenroom asks to see your files: choose **Allow**.

To update, do the same again: that address always has the newest Screenroom.

## 2 (another way). Install from your Mac

Download the newest `Screenroom-<number>.apk` from the repository's Releases page, then in Terminal:

```
bash android/setup-onn.command 192.168.1.60
```

The TV asks "Allow USB debugging?" the first time: choose **OK** (tick "Always allow from this computer").

## Good to know

- **Where Screenroom is:** Home → the apps button (three squares) → Screenroom. To put it in the front row:
  highlight it, press the remote's menu button (three lines) → **Move to front**.
- **Storage:** a Fire TV Stick has 8 to 16 GB, so keep films on a USB drive (a USB-C OTG adapter with power, for
  the stick). When Fire TV asks how to use the drive, choose **external storage** (not internal), so the films
  stay readable on a computer too.
- **Fast transfers:** Amazon's Ethernet adapter is much faster than the stick's Wi-Fi for copying films over.
- **Dolby / DTS to a soundbar:** Fire TV's own setting decides it: Settings → Display & Sounds → Audio →
  Surround Sound → **Best Available**.
- **Matching the film's frame rate:** Settings → Display & Sounds → Display → **Match Original Frame Rate**.
- **Not available on Fire TV:** "Lock to Screenroom" (Fire TV won't let another app take over its home screen).
