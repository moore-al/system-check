# system-check

A single Bash script that reports on updates and general system health on Ubuntu.

**It only reports.** It never installs, removes or restarts anything. When something needs attention, it shows you what it found, and often the command to run, and leaves the decision to you.

## What it checks

- **Updates:** apt packages (including security updates), snaps and firmware
- **Packages:** broken or held packages, and packages that no repository updates any more
- **Storage:** disk space, drive health and SSD wear, and whether a disk is on course to fill up
- **Hardware:** memory, load, temperature and battery health
- **System:** uptime, pending reboots, failed services, kernel crashes and logged errors
- **Security:** firewall, automatic security updates and Secure Boot status
- **Network:** DNS lookups
- **Changes:** what is new or gone since the last run

## Requirements

Written for and tested on Ubuntu 26.04 LTS (Desktop). Other Ubuntu versions may work but are untested.

It uses tools that normally come with Ubuntu Desktop. Most checks for optional tools, such as snap or fwupd, are skipped if the tool is missing. Desktop notifications need `notify-send` (package `libnotify-bin`).

## Usage

Read the script before you run it, as you should with any script from the internet. Then:

```bash
git clone https://github.com/moore-al/system-check.git
cd system-check
bash system-check.sh
```

Run it as your normal user, not with `sudo`. The full check asks for your password once, to refresh the apt package lists.

| Option | What it does |
| --- | --- |
| *(none)* | Full check |
| `--quick` | No sudo and no network; skips the snap, firmware and internet checks |
| `--notify` | Like `--quick`, plus a desktop notification if there are new problems |
| `--schedule` | Runs `--notify` every day at about 10:00 with a systemd user timer |
| `--unschedule` | Removes that timer |
| `--help` | Shows the help |

If you move the script after using `--schedule`, run `--schedule` again.

Exit codes: `0` nothing needs attention, `1` something does, `2` unknown option, `3` the notification could not be shown.

## What it changes on your computer

- Refreshes the apt package lists and firmware update metadata (full check only)
- Saves a small history in `~/.local/state/system-check`
- With `--schedule` only, adds two files in `~/.config/systemd/user`

To remove everything, run `bash system-check.sh --unschedule`, then delete `~/.local/state/system-check` and the script.

## Privacy

The script does not send your report anywhere. The full check does contact the usual update servers for apt, snap and firmware, and looks up `archive.ubuntu.com` to test DNS.

The report can include details such as your drive model, installed packages and log messages, so read it before you share it.

## License

[MIT](LICENSE)
