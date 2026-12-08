---
title: TAK Integration
parent: User Guide
nav_order: 9
---

# TAK Integration

The app supports Team Awareness Kit (TAK) integration in Expert Mode, enabling interoperability with ATAK (Android Team Awareness Kit), iTAK, and other CoT (Cursor-on-Target) compatible systems over LoRa mesh radio — no cellular or internet required.

## Who Can Connect

- **iTAK on the same iPhone or iPad.** The app runs a small TAK server that listens only on the device itself (`127.0.0.1:8089`). iTAK connects to it with the data package described below, and the app carries its traffic over your radio.
- **TAK users on other devices, over the mesh.** The app uses the same TAK formats on the air as Meshtastic's Android app and ATAK plugin, so ATAK users on Android with their own Meshtastic radio exchange positions and chat with you.
- **Not supported:** TAK apps on another device (ATAK on Android, WinTAK on Windows) connecting to the app's server. The server isn't reachable from other devices; those users join through the mesh with their own radio.

The TAK Server only runs while Expert Mode is on. Turning Expert Mode off stops it; turning it back on restarts it if it was enabled. While the server is off, the app ignores TAK traffic from the mesh.

## What is TAK?

TAK is a situational awareness platform widely used in tactical, emergency management, and outdoor recreation contexts. It displays the positions and status of team members on a shared map. Meshtastic bridges TAK users over LoRa, so teams stay connected without requiring cellular or internet coverage.

## Supported Device Roles

TAK integration works with two device roles:

| Icon | Role | Description |
|------|------|-------------|
| ![TAK](../assets/screenshots/roleTak.png) | TAK | Full TAK role — sends CoT position reports and can relay TAK data packets. |
| ![TAK Tracker](../assets/screenshots/roleTakTracker.png) | TAK Tracker | Lightweight position-only TAK role. Lower power consumption, no packet relay. |

Set the device role in **Settings → Device**.

{: .tip }
> **Tip — Firmware version**
> The full TAK V2 wire format (shapes, routes, markers, casevac, emergency) requires firmware **2.8.0 or later** on the connected radio. Older firmware still supports PLI and GeoChat over the legacy V1 format — the app falls back automatically.

## TAK Server Screen

**Settings → TAK Server** is the single destination for everything TAK-related. The screen is organized top-to-bottom so you can configure your identity, start the server, and set up iTAK on this device in one pass.

### TAK Identity

The first section, **TAK Identity**, controls the firmware-level team and role identity the radio attaches to every position report. The radio reads these settings from firmware **2.8.0**; on older firmware they have no effect. The rest of the screen still works: TAK traffic falls back to the legacy format described above.

| Setting | Description |
|---------|-------------|
| Team | The team color shown to TAK clients. Default is Cyan; all standard ATAK team colors are available. |
| Role | Your TAK role. Choices are Team Member (default), Team Lead, HQ, Sniper, Medic, Forward Observer, RTO, and K9. |

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../assets/screenshots/takIdentitySection_dark.png">
  <img src="../assets/screenshots/takIdentitySection.png" alt="TAK Identity section with Team and Role pickers">
</picture>

A **Save TAK Identity** button appears in the section only when there are unsaved changes. Saving dispatches an admin message to the connected node; you'll see the change reflected in TAK clients on the next position report.

{: .tip }
> **Tip — Identity pickers disabled?**
> The pickers stay disabled until the connected radio reports its TAK module config back to the app. This usually happens within a few seconds of connecting — give it a moment, or disconnect and reconnect if it doesn't appear.

### Server Status, Enable, and Channel

Below the identity section:

- A **status indicator** showing whether the in-app TAK Server is running and whether your primary channel is suitable for TAK use.
- An **Enable TAK Server** toggle.
- A **channel picker** for the LoRa channel the server bridges between TAK clients and the mesh.
- **Read-only mode** (treat the app as a TAK observer that doesn't forward CoT to the mesh) and **mesh-to-CoT relay** toggles.

{: .tip }
> **Tip — Primary channel requirements**
> The TAK Server runs in **read-only mode** until your primary channel has a name and its own encryption key of at least 128 bits (not the default key). Use the **Fix Channel** button on the warning banner to apply a recommended TAK preset (Short Fast, new 256-bit AES key, name "TAK") in one tap.

### Certificates

The first time the server starts, the app makes its own certificate authority (CA), server certificate and client certificate on this device (RSA 2048, SHA-256). Every install gets different ones; none ship with the app. They're kept in the keychain with this-device-only access, so they never move to another device, even through a backup. Certificates imported in earlier versions are switched to this-device-only access when the app starts.

The server uses mutual TLS and accepts a TAK app only if it presents a client certificate that chains to the accepted CA. A client with no certificate, or with one from another install's data package, is refused. Other apps on the device can't connect without the data package.

- **Reset TAK Certificates** makes a new set and removes any certificates you imported. TAK apps set up with an earlier data package can't connect until they import the new one.
- The server and client certificates last two years. The screen shows when they expire and warns in their last month. In that month the app makes new ones when the server starts, when you open the app while it runs, or when you download the data package, and says so with a note on this screen (and a notification when the download didn't make them); import the new data package in iTAK then. A set made while the device's clock was ahead is made again the same way. If new ones can't be saved, the server keeps running on the current ones and shows why.

**Using your own CA.** **Import Server .p12** uses a server certificate from your own CA (**Use Pangea's** goes back). **Import CA .pem** accepts clients your CA signed. Once a CA is imported, *only* its clients can connect — the client certificate in the app's own data package stops working — so also **Import Client .p12** (signed by your CA) for data packages to carry. **Delete All** removes the imported CAs. The CA, server and client certificates earlier versions shipped in the app can't be imported: their keys are public.

**Clear App Data** removes every TAK certificate and turns the TAK Server off.

### Data Package

**Download TAK Server Data Package** saves `Pangea_TAK_Server.zip`. Save it to Files, then import it in iTAK as a server data package. It points iTAK at `127.0.0.1:8089` over SSL and carries the CA certificate to trust the server with, plus a client certificate and its password.

The package uses the TAK Server layout (`MANIFEST/manifest.xml`, `certs/*.pref`, `certs/*.p12`). The `.p12` files use the widely supported PKCS#12 encryption (3DES with a SHA-1 MAC) and a long random password from the pref file.

> **Warning — Keep the data package to yourself**
> Anyone with the file can connect to your TAK server. Don't send it to anyone; each person on your team sets up their own device.

The app keeps no copy of the package once you've saved it or cancelled. Earlier versions left one in the app's Documents folder (**Files → Pangea**), with any imported certificates and their passwords; the app deletes it when it starts.

## Receiving Routes

When another node on the mesh sends a route CoT (`b-m-r`) while the TAK Server is running, the app automatically writes it as a KML data package to `Documents/TAK Routes/` and posts an iOS notification so you don't miss it:

| Field | Content |
|-------|---------|
| Title | Route Received |
| Subtitle | _route callsign_ (or "Unknown Route") |
| Body | Saved to Files → Pangea → TAK Routes. Open in iTAK to import. |

iTAK silently ignores route CoT received over its TCP streaming connection, so this fallback lets you import the route manually. Tap the notification, then in Files navigate to **On My iPhone → Pangea → TAK Routes**, share the `.zip` to iTAK, and choose **Import Mission Package**.

The folder keeps the newest 50 routes, and at most three **Route Received** notifications go out in any ten minutes. Routes past that are still saved, without a notification.

{: .tip }
> **Tip — Where are my routes?**
> The `TAK Routes` folder is created the first time a route arrives. If you don't see it, no routes have been received yet. The KML inside the zip is a standard KML 2.2 LineString — you can also open it in Google Earth or any KML viewer.

## How It Works Under the Hood

You don't need to configure anything: the app automatically picks the best TAK wire format your radio supports. Firmware 2.8.0+ uses the new V2 format with zstd-dictionary compression for richer message types and shorter LoRa transmissions. Older firmware keeps using the legacy V1 format, which carries PLI and GeoChat between any two nodes plus a richer Apple-to-Apple fallback for shapes, markers, and routes.

Developers and curious users can read the full protocol detail in [TAK Protocol](../developer/tak-protocol.html).

## Troubleshooting

**TAK client won't connect**
- Make sure Expert Mode is on and the in-app TAK Server is enabled in **Settings → TAK Server**.
- Import the data package from this device again. After **Reset TAK Certificates**, or once the certificates have been renewed, older packages stop working — as do packages from versions that shipped one built-in certificate for every install.
- If you imported your own CA, the TAK app needs a client certificate from that CA: **Import Client .p12**, then download the data package again.
- ATAK and WinTAK on other devices can't connect to this server; they join through the mesh with their own radio.

**TAK client connects but can't send to the mesh**
- Confirm your primary channel has a non-default name **and** encryption key — the server runs in read-only mode otherwise. Use **Fix Channel** in the warning banner if shown.

**Routes don't show up in iTAK**
- iTAK ignores route CoT from TCP streaming on purpose. Open the saved zip from **Files → Pangea → TAK Routes** and import it as a Mission Package.
- If the `TAK Routes` folder is missing, no route CoT has arrived yet.

**Identity pickers are disabled**
- The radio must report its TAK module config back to the app before the pickers enable. Reconnect if it doesn't come through within a few seconds.
- The connected node must have the **TAK** or **TAK Tracker** device role — Team / Role have no effect on other roles.

## Requirements

- Expert Mode, in **Settings → App Settings**.
- Firmware **2.3 or later** on your radio for basic TAK PLI / GeoChat; **2.8.0 or later** for the full TAK V2 wire format.
- iTAK, or another TAK app that imports TAK Server data packages, on the same phone or tablet.
- Device configured with the **TAK** or **TAK Tracker** role.
