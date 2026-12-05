# MT5 Kill Switch

MT5 Kill Switch is a Windows desktop utility for blocking MetaTrader 5 terminal executables through the Windows Firewall. It provides manual blocking, password-protected unblock controls, a 24-hour automatic unblock timer, terminal management, and activity logs.

## Features

- Block or unblock individual registered MT5 terminals
- Block all registered terminals with a 24-hour automatic unblock timer
- Unblock all managed firewall rules with password and reason verification
- Scan for commonly installed MT5 terminal executables
- Add, remove, and refresh terminal registrations
- Create and change a protected unblock password
- Record blocking and unblocking activity in CSV logs

## Requirements

- Windows
- Administrator access
- PowerShell
- Windows Defender Firewall
- MetaTrader 5 terminal executables

The launcher requests administrator privileges automatically.

## Run the Application

From File Explorer, run:

```text
MT5 Kill Switch.bat
```

The launcher starts [data/MT5 Kill Switch.ps1](data/MT5%20Kill%20Switch.ps1) and hides the PowerShell console window.

## Terminal Configuration

Registered terminals are stored in [data/terminals.json](data/terminals.json).

You can add an installed MT5 terminal by entering its name and selecting its `terminal64.exe` file. The executable must exist and be named `terminal64.exe`.

The application creates Windows Firewall rules that block both inbound and outbound connections for the selected executable. Existing managed rules are removed when a terminal is unblocked.

## Unblock Password

Manual unblock actions require a password and reason.

On first use, set a password from the application. The password is protected with Windows Data Protection API for the current Windows account. It is not stored as plain text.

Password changes require the current password and a minimum of eight characters.

## 24-Hour Automatic Unblock

**Block all (24h)**:

1. Registers a Windows scheduled task for 24 hours
2. Blocks every registered terminal whose executable exists
3. Removes the managed firewall rules when the scheduled task runs

The scheduled task runs under the `SYSTEM` account. The countdown remains visible while the application is open.

## Activity Logs

Activity logs are written as CSV files in [data/ActivityLogs/](data/ActivityLogs/). Each entry includes:

- Timestamp
- Action
- Terminal names
- Reason

Opening the Activity log view from the application allows you to select a day and open the log folder.

## Project Files

```text
MT5 Kill Switch.bat        Launcher and administrator elevation
data/
  MT5 Kill Switch.ps1      Main application
  MT5 Kill Switch.exe      Compiled launcher, if present
  AutoUnblock.ps1          Generated scheduled-task script
  terminals.json           Registered terminal list
  unblock-password.bin     Protected password data
  ActivityLogs/            Daily CSV activity logs
  MT5KillSwitchLauncher.cs Launcher source
```

## Security and Disclaimer

Blocking a terminal executable can interrupt trading, updates, account synchronization, and network access. Review the registered terminal paths before using the application.

This tool is provided for managing network access on your own system. Use it responsibly and confirm that blocking a terminal does not violate your broker or prop-firm rules.

## License

This project is provided under **All Rights Reserved**. No permission is granted to copy, modify, distribute, or reuse the project except with explicit written permission from the copyright holder. See [LICENSE](LICENSE).
