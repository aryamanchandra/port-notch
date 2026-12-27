# Port Notch

See the dev servers and Docker containers running on your Mac, by port and project, and stop the ones you forgot.

It's a small black notch on the edge of your screen. Move the pointer to it and it opens.

<img src="docs/demo.gif" width="600" alt="The notch opens on the left edge of the screen, listing six servers by port and project. Stop All stops two Claude leftovers, then × stops one more.">

[Download for macOS 14 or later](https://apps.aryamanchandra.com/port-notch), for Apple silicon and Intel.

## What it does

- **Lists servers by project.** Each port shows the repo it was started in, not just "node". Click one to open it in your browser, or × to stop it.
- **Marks Claude Code leftovers in orange.** These are servers started by a Claude Code session that has since ended. Stop All stops them together.
- **Lists Docker containers** from Docker Desktop, Colima and OrbStack. × works like `docker stop`, so the container and its data are kept.
- **Clears headless Chrome.** It stops headless browsers and deletes the temporary profiles they leave behind.
- **Goes where you want it.** Drag it along any edge of the screen. At the top it fits around the camera.

Right-click the notch to change its position, open it at login, or quit. **Show Apps and Services** adds what's normally hidden: apps, databases and tunnels running outside Docker, and AirPlay, which holds port 5000.

<img src="docs/top.png" width="600" alt="Port Notch open from the camera notch at the top of the screen">

## What it's careful about

- It asks a server to quit first (`SIGTERM`), and only offers Force Stop if that's ignored.
- Before stopping anything, it checks that the process ID still belongs to the same process.
- Apps, databases and tunnels outside Docker need a second click, and are never part of Stop All.
- It only deletes Chrome profiles that are in a temporary folder and not in use. Your own browser profile is never touched.
- It has no network access of its own: it talks to Docker's local socket and nothing else.

## Limits

- It lists your own processes. Ports held by the system or other users aren't shown.
- It's on one display at a time.

## Build

Needs Xcode's command line tools. There are no dependencies.

```bash
./build.sh && open "build/Port Notch.app"
```

| Where | What |
| --- | --- |
| `System.swift` | Finding and stopping servers, containers and browsers |
| `App.swift` | The notch, its window and dragging |
| `SelfTest.swift` | Tests and sample data |

```bash
APP="build/Port Notch.app/Contents/MacOS/PortNotch"
"$APP" --selftest       # only touches processes and folders it creates
"$APP" --scan           # print what the notch would list
"$APP" --demo --open    # sample servers, for screenshots
```

`./release.sh` makes the installer. `./release.sh --notarize` makes the one to share, using the developer account you're signed in to in Xcode.

## Licence

[MIT](LICENSE)
