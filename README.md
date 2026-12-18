# Wakeful

## Prevent automatic sleep and gracefully handle manual sleep by sending SIGINT to child processes.

Inspired by `caffeinate`, Wakeful prevents data corruption in long-running processes like [bitcoin-node-docker](https://github.com/sunknudsen/bitcoin-node-docker) by ensuring graceful shutdown before sleep.

If you wish to support this project, please star [repo](https://github.com/sunknudsen/wakeful) and consider a [donation](https://sunknudsen.com/donate).

## Installation

### Build and install Wakeful manually

```console
$ git clone https://github.com/sunknudsen/wakeful.git

$ cd wakeful

$ swift build --configuration release

$ sudo cp .build/release/wakeful /usr/local/bin
```

### Build and install Wakeful using [Homebrew](https://brew.sh/)

```console
$ brew install sunknudsen/tap/wakeful
```

## Usage

```console
$ wakeful --help
Usage: wakeful [options] <command> [arguments...]

Options:
  -d, --display                 Prevent computer and display from sleeping
  -g, --grace-period <seconds>  Seconds between interrupt and termination signals (default: 15, maximum: 25)
  -h, --help                    Show this help message and exit
  -v, --verbose                 Make operation more talkative
  -V, --version                 Show version number and exit

Example: wakeful watch ls -la

```

## How it works

Wakeful runs command and prevents automatic (idle) sleep until command exits.

Forced sleep (closing lid or using Apple menu → Sleep) cannot be prevented — macOS sleeps 30 seconds after sleep is requested, whether or not apps are ready. Wakeful uses that window to shut down command as follows.

1. Sends interrupt signal (SIGINT) to command’s process group so command can exit gracefully.
2. Sends termination signal (SIGTERM) once grace period has elapsed (15 seconds by default, 25 seconds at most) when command is still running, leaving remaining time for command to clean up.
3. Allows sleep as soon as command exits (or after 28 seconds when command is still running, in which case command is suspended during sleep and resumes on wake).

> Heads-up: commands that need more than grace period to exit gracefully are interrupted by termination signal (SIGTERM) and commands still running 30 seconds after sleep is requested are suspended mid-shutdown — stop such commands using <kbd>Ctrl+C</kbd> before putting computer to sleep.

Same sequence (minus sleep) applies when terminal is closed (SIGHUP) or when Wakeful is terminated (SIGTERM).

Pressing <kbd>Ctrl+C</kbd> sends interrupt signal (SIGINT) and waits for command to exit, pressing <kbd>Ctrl+C</kbd> again sends termination signal (SIGTERM) and pressing <kbd>Ctrl+C</kbd> a third time kills command (SIGKILL).

Wakeful exits once command has exited, using command’s exit status.

## Distribution

### Build and notarize Wakeful

> **Prerequisites:** 
> - Create “App Manager” API key on [App Store Connect](https://appstoreconnect.apple.com/access/integrations/api)
> - Run `xcrun notarytool store-credentials wakeful-notarytool`
> - Run `cp .env.sample .env` and add your “Developer ID Application” signing identity

```console
$ source .env

$ swift build --configuration release

$ codesign --options runtime --sign "$CODESIGN_IDENTITY" --timestamp .build/release/wakeful

$ ditto -c -k --keepParent .build/release/wakeful wakeful.zip

$ xcrun notarytool submit wakeful.zip --keychain-profile "wakeful-notarytool" --wait

$ rm wakeful.zip
```