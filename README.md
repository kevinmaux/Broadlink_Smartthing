# Broadlink RM: SmartThings Edge driver (LAN)

Controls a Broadlink RM4 Pro (IR + RF), RM4 mini, RM mini 3 or RM Pro locally from your SmartThings hub. No cloud, no extra server.

- **The Broadlink itself** shows up as a device with **Learn IR code** and **Learn RF code** switches.
- **Each code you learn** becomes its own device. In its settings you choose whether it is a **Button** (tap to send), an **On/Off switch** (separate ON and OFF codes) or a **Bulb** (on/off plus Color 1–3 and Mode 1–3 buttons).
- Learned devices work in routines, scenes and with voice assistants, like any other SmartThings device.

## Before you start

1. You need a **SmartThings hub** (Aeotec / SmartThings v2 or v3) on the **same network** as the Broadlink.
2. Set up the Broadlink in the Broadlink app as usual, then **unlock it**: open the device → `...` → *Property / Settings* → turn **Lock device** OFF. A locked Broadlink refuses local control.
3. Optional but recommended: give the Broadlink a fixed IP (a DHCP reservation in your router). The driver finds it again if the IP changes, but a fixed IP is faster.

## Install the driver

You need the SmartThings CLI. Install [Node.js](https://nodejs.org), then run:

```bash
npm install -g @smartthings/cli
```

Unzip this folder, open a terminal **inside it** (the folder that contains `config.yml`), then run the commands below. The first CLI command opens a browser so you can sign in to your Samsung account.

```bash
# 1. Create your own private driver channel (first time only)
smartthings edge:channels:create

# 2. Enroll your hub in that channel (first time only)
smartthings edge:channels:enroll

# 3. Package, upload, assign to the channel and install on the hub (pick the channel/hub when prompted)
smartthings edge:drivers:package . --install
```

To update the driver later, run step 3 again.

## Add the Broadlink

In the SmartThings app: **+ → Device → Scan for nearby devices**. After a few seconds, a device called *Broadlink &lt;name&gt;* appears.

## Learn codes

**IR (TV, AC, fan...)**
1. Open the Broadlink device and turn **Learn IR code** on.
2. Point the remote at the Broadlink and press the button once, within 30 s.
3. The switch turns itself off, and a new device called **IR code 1** appears. Rename it, for example "TV power".

**RF (433/315 MHz: blinds, sockets, ceiling fans...). RM4 Pro only.**
1. Turn **Learn RF code** on.
2. **Press and hold** the remote button for about 3–5 s while the Broadlink finds the frequency.
3. **Release it, then press it once briefly.**
4. A new device called **RF code N** appears.

The new device remembers the frequency it was found on. Learning its other buttons (Re-learn, Learn ON/OFF code, a bulb's Learn a code) skips the scan: **one short press** is enough. If a device's remote changes, set **RF frequency (for learning)** in that device's settings to *Auto-detect again*.

If all your remotes use the same frequency, you can set **RF frequency** in the Broadlink device's settings to 433.92 or 315 MHz. New devices then need just one short press too.

If nothing happens before the timeout, the switch turns back off. Try again. You can change the timeout in the Broadlink device's settings (10–60 s).

## Button, On/Off switch or Bulb

Open a learned device → **⋮ → Settings → Control type**:

- **Button**: tapping it (or turning it "on" from a routine or voice assistant) sends the code. It then springs back to off.
- **On/Off switch**: two new controls appear, **Learn ON code** and **Learn OFF code**. If you never learn an OFF code, OFF sends the same code as ON, which suits devices with a single power-toggle button.
- **Bulb**: an on/off light with six buttons, **Color 1–3** and **Mode 1–3**, plus one **Learn a code** switch. The code you first learned becomes the ON code. To learn any other code:
  1. Turn **Learn a code** on.
  2. Within 60 s, tap the control you want to teach: the light's **on** or **off**, a **Color** or a **Mode** button. Nothing is sent; the Broadlink starts listening.
  3. Press the matching button on the bulb's remote. **Learn a code** turns itself off when the code is saved.

  Repeat for each control. A button with no code yet does nothing (logcat says "no ... code yet").

Other settings on each learned device:

- **Repeat count**: makes the Broadlink repeat the signal. Raise it if a device sometimes misses a command (RF blinds often need 2–3).
- **Code / OFF code** (and, for bulbs, **Color 1–3 / Mode 1–3 code**): paste a Broadlink code (base64 or hex) to use instead of learning one, for example from Home Assistant or the SmartIR code database.
- **Re-learn code** (button mode): replaces the stored code.

## Watching the logs (handy while learning)

```bash
smartthings edge:drivers:logcat
```

Pick the hub and the **Broadlink RM (LAN)** driver. The log shows each step ("press the button", or with Auto-detect "RF frequency detected: release, then press briefly"), any error from the Broadlink, and the learned code in base64. Keep a copy of the codes if you like.

## Troubleshooting

| Problem | Fix |
|---|---|
| Nothing found when scanning | The Broadlink must be on the hub's subnet and **unlocked**. Check `logcat`: an "ignoring device type 0x...." line means the model isn't in the driver's list. Send me that number. |
| Broadlink shows *Offline* | Check that it's powered and on Wi-Fi, then pull down to refresh the device page. If it's on another subnet or VLAN, set **IP address** in its settings. |
| An IR device reacts only sometimes | Increase **Repeat count**, or move the Broadlink so it has a clear line of sight. |
| RF learning gets nothing | Keep the remote close to the Broadlink. With Auto-detect, hold the button up to ~5 s until it's detected. If a learned device's saved frequency is wrong, set its **RF frequency (for learning)** to *Auto-detect again*. Some rolling-code remotes (garage doors, car keys) can't be learned by any Broadlink. |
| A switch's state is wrong | IR and RF are one-way, so the driver can't read the real state. Toggle it once to resync. |

## How it works

- `src/broadlink/`: the Broadlink LAN protocol (UDP port 80, AES-128-CBC) written in pure Lua, ported from python-broadlink. Discovery uses a broadcast, with a fallback that probes every address on the hub's /24.
- `src/init.lua`: the SmartThings side: discovery, learning tasks, child devices and settings.
- Learned codes are stored on the SmartThings devices themselves. Deleting a learned device deletes its code.
- The driver also pings the Broadlink every 2 minutes. This stops recent firmware from rebooting itself when it can't reach the Broadlink cloud, so you can block its internet access if you want.
