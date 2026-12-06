# Redline for iPhone

Redline is a driving recorder and navigator for iOS 18 and later, built with SwiftUI, MapKit, Core Location, and SwiftData. The first tab opens a live Apple map with automotive GPS, current speed, available road data, destination search and turn-by-turn driving guidance. The app also includes driving statistics, searchable trip history, route point inspection and replay, a lifetime atlas, and local backup and export.

## Project highlights

- Continuous drive telemetry with GPS quality checks, visible recording gaps, and recoverable local trip storage.
- Turn-by-turn navigation with spoken guidance, rerouting, and optional public road and weather feeds.
- Vehicle-triggered recording through Bluetooth audio routes, CarPlay, and Shortcuts automations.
- Swift unit and UI tests, deterministic Chicago demo routes, and a macOS CI workflow that builds unsigned iPhone packages.

The repository contains source code and synthetic fixtures. Device builds start with an empty trip library. API keys and a hosted backend are not required.

## Install or update from Windows

Open the Windows installation guide. GitHub Actions runs Xcode and tests on macOS and packages an unsigned ARM64 device IPA for Sideloadly or AltStore Classic. Your Apple Account signs the IPA on Windows, outside the build pipeline. [Windows installation guide](install/START-HERE.md)

## Live Map and directions

Open **Map** to follow GPS without choosing a destination. Standard and satellite maps support tilt and rotation. Apple's 3D elevation, landmarks and tile detail vary by region and zoom. The map shows live MPH and a posted limit when road data and a precise GPS fix support one. Search for a destination, select an available route, then tap **Start**. Redline alerts you to upcoming turns and requests new directions after a sustained route departure. Use the speaker control for **Guidance**, **Alerts only**, or **Mute**. GPS recording and navigation share one location manager.

Start guidance with Redline open and Precise Location enabled. Active directions can continue when the phone is locked or the app is in the background, subject to iOS location delivery, GPS reception and audio routing. Browsing the live map without a route only requests navigation GPS when the app is open on that tab. Recording still follows your recorder settings. A loaded route and spoken steps can continue without internet if GPS remains available. Initial route search, traffic-informed routes, rerouting, remote maps and fresh live-source data require connectivity. Reopen the app after force-closing or rebooting. Active navigation is held in memory, so search for the destination again after the process ends. [Apple location background delivery](https://developer.apple.com/documentation/corelocation/handling-location-updates-in-the-background) · [Apple playback audio](https://developer.apple.com/documentation/AVFAudio/AVAudioSession/Category-swift.struct/playback)

| Map data | Coverage and source |
| --- | --- |
| Routes, traffic view and advisories | Apple MapKit supplies driving routes, expected travel times, route advisories and step notices when available. Apple Maps consumer incident reports are outside the public route contract. [MapKit route responses](https://developer.apple.com/documentation/mapkit/mkroute) |
| Posted limits and mapped fixed cameras | OpenStreetMap data is matched to the current road. When that service is unavailable, the separate FDOT REF badge shows a Florida DOT inventory value for closely matched, covered centerlines. Inventory values can include defaults for unsigned roads and can differ from current signs. Limits are blank when coverage is missing, dynamic, or ambiguous. Fixed cameras are map records with unknown operating status and enforced direction. Follow posted signs. [OpenStreetMap attribution](https://www.openstreetmap.org/copyright) · [Overpass usage](https://dev.overpass-api.de/overpass-doc/en/preface/commons.html) · [Florida DOT maximum roadway speed](https://www.arcgis.com/home/item.html?id=4a61f17ab4784202ae10d7d5fb3bf9de) |
| Severe weather | National Weather Service immediate or expected severe and extreme warnings near the current position within US coverage. Alert delivery depends on source coverage, reception and update timing. [National Weather Service API](https://www.weather.gov/documentation/services-web-api) |
| Work zones, closures and detours | Recent, route-relevant public US DOT registry feeds in selected regions and directions. The initial list covers Delaware, Florida, Idaho, Indiana, Iowa, Kansas, Kentucky, Minnesota, Missouri, New Jersey, North Dakota, Washington and parts of northern New England. Stale feeds and unconfirmed matches are omitted. [US DOT Work Zone Data Feed Registry](https://data.transportation.gov/Roadways-and-Bridges/Work-Zone-Data-Feed-Registry/69qe-yiui) |
| Personal hazards and speed checks | Reports stay on this iPhone and expire by type after 90 or 30 minutes. Redline can surface them ahead on a matching drive. Waze's live feed requires an eligible partner. Google Roads speed limits require separate Maps Platform access and an asset-tracking license. Google AI Pro can supply eligible activated Maps Platform credits through the Google Developer Program. This build needs zero API keys, subscriptions or billing setup. [Waze traffic data](https://support.google.com/waze/partners/answer/10618035) · [Google Roads speed limits](https://developers.google.com/maps/documentation/roads/speed-limits) · [Google Developer Program benefits](https://developers.google.com/profile/help/benefits?hl=en) |

## Vehicle-triggered recording

Open **Settings > Vehicle recording** to use a named Bluetooth audio route, a Bluetooth connection paired with a Driving Focus stop automation, or paired CarPlay automations. Redline waits 60 seconds before applying either transition and cancels a pending transition when the opposite signal arrives. Vehicle recording pauses motion-based auto detection and leaves manual recording available. [Setup and iPhone checks](install/VEHICLE-RECORDING.md)

## What recording can recover

Enable automatic recording in Redline and grant Always and Precise Location. Motion & Fitness improves classification when available. Significant location changes and monitored-region exits are low-power signals for starting a bounded precision check. Short drives can be missed and the beginning can be late while the app is suspended. Automatic detection can record a ride when you are a passenger. Use manual Start before departing whenever recording the whole route matters. [Apple on location authorization](https://developer.apple.com/documentation/corelocation/requesting-authorization-to-use-location-services)

During a drive, Redline requests continuous background GPS and saves accepted fixes in SQLite transactions. The recorder rejects weak fixes and impossible jumps. Gaps from poor reception, time without GPS, or iOS interruption stay visible as breaks. Distance and acceleration are estimates from GPS. A prolonged stop or confirmed walking ends a motion-detected trip. In stop-and-go conditions, a sufficiently long stop can split a motion-detected drive before you actually park.

If iOS evicts Redline, it can relaunch for an eligible Always-authorized event and reopen a recent active trip. Older checkpoints are saved as interrupted. Current GPS fixes cannot be recovered from periods when iOS did not deliver them. After swiping Redline away or restarting the phone, unlock and reopen it before counting on automatic recording. Background App Refresh settings affect location relaunches. An expired seven-day provisioning profile can stop the app until refreshed. [Apple on background delivery](https://developer.apple.com/documentation/corelocation/handling-location-updates-in-the-background) · [Apple on background execution and force quit](https://developer.apple.com/forums/thread/685525)

## Your data

Trips stay in the app's local SwiftData library. The library is excluded from iCloud device backup. To keep a portable copy, use Settings > Export backup and save the `.redlinebackup` file somewhere private. Restore merges missing trips by ID and preserves local entries and edits. CSV, JSON, and GPX are individual trip exports. Raw location data in these files is readable by anyone you share them with.

GPS recording can work offline. Apple Maps imagery, map tiles and optional address lookup depend on Apple services and may require connectivity. Tap **Look up addresses** in a trip when you want Redline to send its endpoints to Apple for lookup. The app stores returned addresses locally. [Apple on file protection for locked devices](https://developer.apple.com/documentation/uikit/encrypting-your-app-s-files)

Online navigation requests send your search and route request to Apple. The optional OpenStreetMap, Florida DOT speed-limit and National Weather Service lookups request an area around the current GPS fix rounded to three decimal places. OpenStreetMap lookups use public Overpass servers operated by FOSSGIS and Private.coffee. Work-zone feeds are requested regionally without coordinates. The map's **Sources and coverage** controls turn these supplemental lookups off. Trip history and personal reports remain local.

## Build and verify

On GitHub, open **Actions > iOS build > Run workflow**. A passing run publishes `Redline-iPhone` for 30 days and simulator evidence for seven days. In the build repository, `project.yml` describes the Xcode project and `scripts/package-ipa.sh` validates the ARM64 device binary, usage strings and `UIBackgroundModes` before adding the package and SHA-256 checksum to `dist`.

The simulator tests use an isolated fixture store. Deployed device builds start with an empty library. To update a sideloaded copy, keep the same Apple Account and signed bundle identity, install over the existing app, and keep an independent backup before replacing or removing anything. The app keeps the same versioned SwiftData store and does not reset it when opening fails.

