# tone-server

Plays an endless 200 Hz tone over HTTP, so StreamCheck has a stream on your LAN to watch. The stream is 48 kHz 16-bit mono WAV, for up to 64 listeners. Each one gets the first 5 seconds at once, so players start quickly, and then a constant 96 KB/s. Further connections get a 503 or are dropped, so StreamCheck may log either a URL issue or an outage.

There is no authentication or encryption. Run it on a LAN only, and don't forward its port to the internet.

## Install on a Linux box or Raspberry Pi

On a Raspberry Pi this needs the 64-bit OS. Run these on that machine.

Pick the binary for its processor: `arm64` for a Raspberry Pi, `x86_64` for a PC.

```bash
ARCH=arm64
```

```bash
curl -fLO "https://github.com/andrewchen5678/networkconnection/releases/latest/download/tone-server-linux-$ARCH"
```

```bash
curl -fLO https://github.com/andrewchen5678/networkconnection/releases/latest/download/tone-server.service
```

```bash
sudo install -m 755 "tone-server-linux-$ARCH" /usr/local/bin/tone-server
```

```bash
sudo install -m 644 tone-server.service /etc/systemd/system/
```

```bash
sudo systemctl daemon-reload && sudo systemctl enable --now tone-server
```

If it runs a firewall, allow TCP port 8200 from the LAN. With `ufw`, using your own subnet:

```bash
sudo ufw allow from 192.168.1.0/24 to any port 8200 proto tcp
```

To upgrade, download and install the binary again, then run `sudo systemctl restart tone-server`.

To use another port, change it in `tone-server.service`.

## Use it

In StreamCheck's Settings, turn on the LAN stream and set its URL to `http://<address>:8200/`, where the address is the machine's private IPv4 address, such as `192.168.1.20`, or its IPv6 unique local address in brackets, such as `[fd00::20]`. StreamCheck doesn't accept hostnames here, so give the machine a fixed address in your router's DHCP settings.

To check it from another machine:

```bash
curl -I http://<address>:8200/
```

## Release

Raise `version` in `Cargo.toml`, run `cargo update --workspace` to update `Cargo.lock`, and merge to `main`. Then run the Release workflow:

```bash
gh workflow run release.yml
```
