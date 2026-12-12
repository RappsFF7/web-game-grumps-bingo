# Game Grumps Bingo

A fun weekend project I started when the streamer Bingo card trend took off. The site is a simple HTML/CSS/JS single page app. No IDE is required, but I later switched to Visual Studio (hence, the .sln file) simply because I like the editor better than Notepad++ after a certain project size.

![Website Screenshot](https://raw.githubusercontent.com/RappsFF7/Game-Grumps-Bingo/master/html/images/gg_website_screenshot.png)

The project also served as a great way to practice converting to other frameworks like Angular because it has interactivity, state, and form elements.

## Features

* Bingo game
    * Themed for the [Game Grumps](https://www.youtube.com/@GameGrumps) youtube channel
    * The default board is configured for their [Power Hour](https://www.youtube.com/@thegrumps) show
* Editable cells
* Can save cell configuration to different, "Game Boards"
    * Boards are saved locally on the device using browser storage
* Exportable board via HTML link or share device feature to send to friends or online (couch co-op compatible 😉)
* Randomizes placement on refresh


## Run in a container

```bat
docker compose up -d --build
```

Then open http://localhost:8080. Set `PORT` to use another port.

The container runs nginx as an unprivileged user on port 8080, with a read-only file system and a health check at `/healthz`. The site answers at both `/` and `/GGB/`, so a reverse proxy can forward `/GGB` and `/GGB/*` to it unchanged.

jQuery, jQuery UI and the web font load from public CDNs, so the browser needs internet access.

## Deploy

The site runs as the Portainer stack `game-grumps-bingo` on http://192.168.1.40:9680. To publish:

```bat
powershell -ExecutionPolicy Bypass -File deploy/deploy.ps1
```

The script builds the image with WSL containers (`wslc`), tests it on http://localhost:8091, uploads it to Portainer, updates the stack (creating it the first time) and waits until the new build is healthy.

* `-NoPublish` stops after the local test.
* `-Rollback` puts the previous image back.

It uses the Portainer token saved by `deploy/set-portainer-token.ps1` in the Charleston-House project.

The public address, pauldevincentz.com/GGB, is routed by the reverse proxy, which is set up outside this repo. It only reaches this container once the proxy sends `/GGB` and `/GGB/*` to port 9680.
