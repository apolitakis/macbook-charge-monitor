# ChargeMonitor

A small macOS menu bar app that shows how much power a MacBook is pulling from its charger,
where that power is going, and how warm the machine is running.

- **Menu bar:** the charger's wattage, colored blue while the battery charges, purple when the
  charger is only powering the Mac, and red while discharging.
- **Menu:** charger rating and the voltages it offers, live volts × amps, Mac usage, battery
  flow, charge, health and temperature, CPU/GPU temperature and fan speeds.
- **Graphs:** hover a row to pop out its history over 10 minutes to 7 days, for charger input
  vs. Mac usage, CPU vs. GPU temperature, and fan speeds.

## Build and install

Requires an Apple Silicon Mac with macOS 14 or later and the Xcode Command Line Tools
(`xcode-select --install`).

```bash
./build.sh            # builds ChargeMonitor.app next to the script
./build.sh --install  # also moves it into /Applications and launches it
```

`ChargeMonitor.app/Contents/MacOS/ChargeMonitor --once` prints a single reading in the terminal.

## Where the numbers come from

- **Live wattage, battery flow, temperatures and fans:** the System Management Controller (SMC),
  read without special permissions. Its key names are undocumented and vary by chip; see the
  comments in `Sources/main.swift` for which keys are used and how they were checked.
- **Charger and battery details:** the `AppleSmartBattery` IORegistry entry
  (`ioreg -rn AppleSmartBattery`).
- **History:** one-minute averages kept for 7 days in
  `~/Library/Application Support/ChargeMonitor/` (`history.csv` for power, `thermals.csv` for
  temperatures and fans).
