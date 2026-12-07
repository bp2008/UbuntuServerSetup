# UbuntuServerSetup

This script helps set up an Ubuntu Server instance. You choose everything up front in an interactive menu, review a summary, and only then does anything change:

```
  [x] Set time zone                                America/Denver
  [x] Automatic updates (unattended-upgrades)
      [x] Include non-security updates
      [x] Remove unused kernels and dependencies
      [x] Run the daily upgrade at                 02:30
          [x] Random delay of up to                15 min
      [x] Reboot when an update requires it, at    03:30
  [x] Use MAC address as DHCP client identifier

  [ Review and apply ]
  [ Quit without changes ]
```

Use Up/Down (or j/k) to move, Space to turn an option on or off, and Enter to edit a value. Time zones can be typed partially, for example `denver` or `New_York`.

## What it does

1. **Time zone**: sets the time zone you choose (default `America/Denver`).
2. **Automatic updates**: enables unattended-upgrades, which installs security updates daily, and optionally:
   - installs non-security updates too, from Ubuntu's `-updates` pocket
   - removes unused kernels and dependencies, so the disk doesn't slowly fill up with old kernels
   - runs the daily upgrade at a set time (Ubuntu's default is 06:00 plus up to 60 minutes), with an optional random delay
   - **reboots automatically** at a set time when an update requires it (for example a new kernel). This is on by default; the menu, the summary and the final output all call it out.

   These settings go in `/etc/apt/apt.conf.d/52unattended-upgrades-local` and `/etc/systemd/system/apt-daily-upgrade.timer.d/initialsetup.conf`. The package's own `50unattended-upgrades` is left alone: editing it makes package updates prompt, which holds unattended-upgrades back. If an older version of this script edited that file, the script puts the package's copy back.
3. **DHCP client identifier**: makes DHCP identify this machine by its MAC address, so router reservations work. This is applied last, as a background job, so if the machine gets a new IP and your SSH session drops, every other step is already done. Before applying, the script prints the current IP and MAC addresses to help you find the machine again.

   This option is unavailable (shown as `[-]`) when no netplan file uses DHCP, or when cloud-init manages the network config. That's typical of cloud VMs, where cloud-init rewrites `/etc/netplan/50-cloud-init.yaml` from the provider's settings at every boot. Installs from the Ubuntu Server ISO turn cloud-init's networking off, so the option works there.

Running the script again is safe: it shows the same menu, and the files it manages are rewritten to match your new choices.

## Usage

Run these commands on a new Ubuntu Server instance:

```
wget -O initialsetup.sh https://raw.githubusercontent.com/bp2008/UbuntuServerSetup/main/initialsetup.sh
chmod u+x initialsetup.sh
sudo ./initialsetup.sh
```

To see what it would do without changing anything, run `./initialsetup.sh --dry-run`.

To change the defaults the menu starts with, edit the `DEFAULT_` values at the top of the script.
