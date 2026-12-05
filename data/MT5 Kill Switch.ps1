$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Security
[System.Windows.Forms.Application]::EnableVisualStyles()

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class MT5BlockManagerConsole {
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr window, int command);
}
"@
$consoleWindow = [MT5BlockManagerConsole]::GetConsoleWindow()
if ($consoleWindow -ne [IntPtr]::Zero) {
    [void][MT5BlockManagerConsole]::ShowWindow($consoleWindow, 0)
}

$script:AppName = 'MT5 Kill Switch'
$script:RuleGroup = 'MT5 Block Manager'
$script:TaskName = 'MT5_Block_Manager_Auto_Unblock'
$script:LegacyConfigDirectory = Join-Path $env:LOCALAPPDATA 'MT5BlockManager'
$script:LegacyLogDirectory = Join-Path $script:LegacyConfigDirectory 'ActivityLogs'
$script:ConfigDirectory = $PSScriptRoot
$script:ConfigPath = Join-Path $script:ConfigDirectory 'terminals.json'
$script:PasswordPath = Join-Path $script:ConfigDirectory 'unblock-password.bin'
$script:LogDirectory = Join-Path $script:ConfigDirectory 'ActivityLogs'
$script:Terminals = @()
$script:AutoUnblockAt = $null

function Get-PasswordVerifier([string]$password, [byte[]]$salt) {
    $derive = [System.Security.Cryptography.Rfc2898DeriveBytes]::new($password, $salt, 150000)
    try {
        return $derive.GetBytes(32)
    }
    finally {
        $derive.Dispose()
    }
}

function Set-ManualUnblockPassword([string]$password) {
    $salt = New-Object byte[] 16
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $random.GetBytes($salt)
    }
    finally {
        $random.Dispose()
    }

    $hash = Get-PasswordVerifier $password $salt
    $payload = '{0}|{1}' -f [Convert]::ToBase64String($salt), [Convert]::ToBase64String($hash)
    $encrypted = [System.Security.Cryptography.ProtectedData]::Protect(
        [Text.Encoding]::UTF8.GetBytes($payload),
        $null,
        [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    )

    if (-not (Test-Path -LiteralPath $script:ConfigDirectory)) {
        New-Item -ItemType Directory -Path $script:ConfigDirectory -Force | Out-Null
    }
    [IO.File]::WriteAllBytes($script:PasswordPath, $encrypted)
}

function Test-ManualUnblockPassword([string]$password) {
    if (-not (Test-Path -LiteralPath $script:PasswordPath -PathType Leaf)) {
        return $false
    }

    $encrypted = [IO.File]::ReadAllBytes($script:PasswordPath)
    $payload = [Text.Encoding]::UTF8.GetString(
        [System.Security.Cryptography.ProtectedData]::Unprotect(
            $encrypted,
            $null,
            [System.Security.Cryptography.DataProtectionScope]::CurrentUser
        )
    )
    $parts = $payload.Split('|')
    if ($parts.Count -ne 2) {
        throw 'The saved unblock password data is invalid.'
    }

    $salt = [Convert]::FromBase64String($parts[0])
    $expectedHash = [Convert]::FromBase64String($parts[1])
    $actualHash = Get-PasswordVerifier $password $salt
    if ($actualHash.Length -ne $expectedHash.Length) {
        return $false
    }

    $difference = 0
    for ($index = 0; $index -lt $actualHash.Length; $index++) {
        $difference = $difference -bor ($actualHash[$index] -bxor $expectedHash[$index])
    }
    return $difference -eq 0
}

function Write-ActivityLog($action, $terminals, $reason) {
    if (-not (Test-Path -LiteralPath $script:LogDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $script:LogDirectory -Force | Out-Null
    }

    $now = Get-Date
    $entry = [pscustomobject]@{
        Timestamp = $now.ToString('o')
        Action = $action
        Terminals = @($terminals) -join '; '
        Reason = $reason
    }
    $logPath = Join-Path $script:LogDirectory ($now.ToString('yyyy-MM-dd') + '.csv')
    if (Test-Path -LiteralPath $logPath -PathType Leaf) {
        $entry | Export-Csv -LiteralPath $logPath -NoTypeInformation -Append -Encoding UTF8
    }
    else {
        $entry | Export-Csv -LiteralPath $logPath -NoTypeInformation -Encoding UTF8
    }
}

function Write-ActivityLogSafely($action, $terminals, $reason) {
    try {
        Write-ActivityLog $action $terminals $reason
    }
    catch {
        Show-Error "The firewall action completed, but its activity log could not be saved:`r`n$($_.Exception.Message)"
    }
}

function Initialize-ConfigDirectory {
    if (-not (Test-Path -LiteralPath $script:ConfigDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $script:ConfigDirectory -Force | Out-Null
    }

    foreach ($fileName in @('terminals.json', 'unblock-password.bin')) {
        $legacyPath = Join-Path $script:LegacyConfigDirectory $fileName
        $newPath = Join-Path $script:ConfigDirectory $fileName
        if ((Test-Path -LiteralPath $legacyPath -PathType Leaf) -and
            -not (Test-Path -LiteralPath $newPath -PathType Leaf)) {
            Copy-Item -LiteralPath $legacyPath -Destination $newPath
        }
    }

    if (Test-Path -LiteralPath $script:LegacyLogDirectory -PathType Container) {
        if (-not (Test-Path -LiteralPath $script:LogDirectory -PathType Container)) {
            New-Item -ItemType Directory -Path $script:LogDirectory -Force | Out-Null
        }
        foreach ($legacyLog in (Get-ChildItem -LiteralPath $script:LegacyLogDirectory -Filter '*.csv' -File)) {
            $newLogPath = Join-Path $script:LogDirectory $legacyLog.Name
            if (-not (Test-Path -LiteralPath $newLogPath -PathType Leaf)) {
                Copy-Item -LiteralPath $legacyLog.FullName -Destination $newLogPath
            }
        }
    }

    $legacyAutoUnblockPath = Join-Path $script:LegacyConfigDirectory 'AutoUnblock.ps1'
    if (Test-Path -LiteralPath $legacyAutoUnblockPath -PathType Leaf) {
        $legacyScript = Get-Content -LiteralPath $legacyAutoUnblockPath -Raw
        $oldLogAssignment = '$logDirectory = ' +
            ("'" + $script:LegacyLogDirectory.Replace("'", "''") + "'")
        $newLogAssignment = '$logDirectory = ' +
            ("'" + $script:LogDirectory.Replace("'", "''") + "'")
        $updatedScript = $legacyScript.Replace($oldLogAssignment, $newLogAssignment)
        if ($updatedScript -cne $legacyScript) {
            Set-Content -LiteralPath $legacyAutoUnblockPath -Value $updatedScript -Encoding UTF8
        }
    }
}

function Save-Terminals {
    if (-not (Test-Path -LiteralPath $script:ConfigDirectory)) {
        New-Item -ItemType Directory -Path $script:ConfigDirectory -Force | Out-Null
    }

    $script:Terminals |
        ConvertTo-Json -Depth 4 |
        Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
}

function Load-Terminals {
    if (Test-Path -LiteralPath $script:ConfigPath) {
        $loaded = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
        $script:Terminals = @($loaded | ForEach-Object {
            [pscustomobject]@{
                Id = [string]$_.Id
                Name = [string]$_.Name
                Path = [string]$_.Path
            }
        })
    }
    else {
        $script:Terminals = @(
            [pscustomobject]@{
                Id = [guid]::NewGuid().ToString('N')
                Name = 'Funding Pips'
                Path = 'C:\Program Files\MetaTrader 5\terminal64.exe'
            },
            [pscustomobject]@{
                Id = [guid]::NewGuid().ToString('N')
                Name = 'The5ers'
                Path = 'C:\Program Files\Five Percent Online MetaTrader 5\terminal64.exe'
            }
        )
        Save-Terminals
    }
}

function Get-RuleNames($terminal) {
    $id = $terminal.Id -replace '[^a-zA-Z0-9]', ''
    return @("MT5BM_${id}_Out", "MT5BM_${id}_In")
}

function Get-LegacyRuleName($terminal) {
    $safeName = $terminal.Name -replace ' ', '_'
    $safeName = $safeName -replace '[()]', ''
    $safeName = $safeName -replace '[&'']', ''
    return "MT5_${safeName}_Block_*"
}

function Get-ScheduledUnblockTime {
    $task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        return $null
    }

    $taskInfo = Get-ScheduledTaskInfo -TaskName $script:TaskName -ErrorAction SilentlyContinue
    if ($taskInfo -and $taskInfo.NextRunTime -gt [DateTime]::MinValue) {
        return $taskInfo.NextRunTime
    }
    return $null
}

function Update-AutoUnblockCountdown {
    if (-not $script:CountdownLabel) {
        return
    }

    if (-not $script:AutoUnblockAt) {
        $script:CountdownLabel.Text = 'INACTIVE'
        $script:CountdownLabel.ForeColor = [System.Drawing.Color]::FromArgb(116, 132, 151)
        $script:CountdownDetail.Text = 'Block all (24h) to start an automatic unblock timer.'
        return
    }

    $remaining = $script:AutoUnblockAt - (Get-Date)
    if ($remaining.TotalSeconds -le 0) {
        $script:CountdownLabel.Text = '00:00:00'
        $script:CountdownLabel.ForeColor = [System.Drawing.Color]::FromArgb(190, 139, 73)
        $script:CountdownDetail.Text = 'Unblock is due. Windows will run the scheduled task shortly.'
        return
    }

    $hours = [int][Math]::Floor($remaining.TotalHours)
    $script:CountdownLabel.Text = '{0:00}:{1:00}:{2:00}' -f $hours, $remaining.Minutes, $remaining.Seconds
    $script:CountdownLabel.ForeColor = [System.Drawing.Color]::FromArgb(73, 151, 140)
    $script:CountdownDetail.Text = 'Auto-unblock scheduled for {0:MMM d, h:mm tt}' -f $script:AutoUnblockAt
}

function Test-TerminalBlocked($terminal) {
    foreach ($ruleName in (Get-RuleNames $terminal)) {
        if (Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue) {
            return $true
        }
    }
    if (Get-NetFirewallRule -DisplayName (Get-LegacyRuleName $terminal) -ErrorAction SilentlyContinue) {
        return $true
    }
    return $false
}

function Refresh-TerminalList {
    $list.Items.Clear()
    foreach ($terminal in $script:Terminals) {
        $status = if (Test-TerminalBlocked $terminal) { 'Blocked' } else { 'Not blocked' }
        if (-not (Test-Path -LiteralPath $terminal.Path -PathType Leaf)) {
            $status += ' - file not found'
        }
        $item = New-Object System.Windows.Forms.ListViewItem($terminal.Name)
        [void]$item.SubItems.Add($terminal.Path)
        [void]$item.SubItems.Add($status)
        $item.BackColor = if ($list.Items.Count % 2 -eq 0) {
            [System.Drawing.Color]::FromArgb(255, 255, 255)
        }
        else {
            [System.Drawing.Color]::FromArgb(245, 248, 251)
        }
        $item.ForeColor = [System.Drawing.Color]::FromArgb(47, 62, 80)
        $item.SubItems[2].ForeColor = if ($status -like 'Blocked*') {
            [System.Drawing.Color]::FromArgb(178, 126, 62)
        }
        else {
            [System.Drawing.Color]::FromArgb(108, 126, 145)
        }
        $item.Tag = $terminal.Id
        [void]$list.Items.Add($item)
    }
}

function Get-SelectedTerminal {
    if ($list.SelectedItems.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(
            'Select a terminal first.',
            $script:AppName,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
        return $null
    }

    $id = $list.SelectedItems[0].Tag
    return $script:Terminals | Where-Object { $_.Id -eq $id } | Select-Object -First 1
}

function Invoke-Block($terminal) {
    if (-not (Test-Path -LiteralPath $terminal.Path -PathType Leaf)) {
        throw "The terminal executable was not found:`r`n$($terminal.Path)"
    }

    $names = Get-RuleNames $terminal
    foreach ($ruleName in $names) {
        Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue |
            Remove-NetFirewallRule -ErrorAction Stop
    }
    Get-NetFirewallRule -DisplayName (Get-LegacyRuleName $terminal) -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule -ErrorAction Stop

    New-NetFirewallRule -Name $names[0] -DisplayName "MT5 Block - $($terminal.Name) - Outbound" `
        -Group $script:RuleGroup -Program $terminal.Path -Direction Outbound -Action Block `
        -Profile Any -Enabled True | Out-Null
    New-NetFirewallRule -Name $names[1] -DisplayName "MT5 Block - $($terminal.Name) - Inbound" `
        -Group $script:RuleGroup -Program $terminal.Path -Direction Inbound -Action Block `
        -Profile Any -Enabled True | Out-Null
}

function Invoke-Unblock($terminal) {
    foreach ($ruleName in (Get-RuleNames $terminal)) {
        Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue |
            Remove-NetFirewallRule -ErrorAction Stop
    }
    Get-NetFirewallRule -DisplayName (Get-LegacyRuleName $terminal) -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule -ErrorAction Stop
}

function Schedule-AutoUnblock {
    $unblockAt = (Get-Date).AddHours(24)
    $scriptFile = Join-Path $script:ConfigDirectory 'AutoUnblock.ps1'
    $groupLiteral = "'" + $script:RuleGroup.Replace("'", "''") + "'"
    $taskLiteral = "'" + $script:TaskName.Replace("'", "''") + "'"
    $logDirectoryLiteral = "'" + $script:LogDirectory.Replace("'", "''") + "'"
    @"
`$ErrorActionPreference = 'Stop'
`$ruleGroup = $groupLiteral
`$taskName = $taskLiteral
`$logDirectory = $logDirectoryLiteral
`$timestamp = Get-Date
`$rules = @()
`$terminalNames = @()
`$action = 'Auto-unblocked'
`$reason = '24-hour timer expired'
try {
    `$rules = @(Get-NetFirewallRule -Group `$ruleGroup -ErrorAction Stop)
    `$terminalNames = @(`$rules | ForEach-Object {
        if (`$_.DisplayName -match '^MT5 Block - (.+) - (Outbound|Inbound)$') { `$Matches[1] }
        else { `$_.DisplayName }
    } | Sort-Object -Unique)
    if (`$rules.Count -gt 0) {
        `$rules | Remove-NetFirewallRule -ErrorAction Stop
    }
}
catch {
    `$action = 'Auto-unblock failed'
    `$reason = `$_.Exception.Message
    throw
}
finally {
    if (-not (Test-Path -LiteralPath `$logDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path `$logDirectory -Force | Out-Null
    }
    if (`$terminalNames.Count -eq 0) {
        `$terminalNames = @('No active block rules')
    }
    `$entry = [pscustomobject]@{
        Timestamp = `$timestamp.ToString('o')
        Action = `$action
        Terminals = `$terminalNames -join '; '
        Reason = `$reason
    }
    `$logPath = Join-Path `$logDirectory (`$timestamp.ToString('yyyy-MM-dd') + '.csv')
    if (Test-Path -LiteralPath `$logPath -PathType Leaf) {
        `$entry | Export-Csv -LiteralPath `$logPath -NoTypeInformation -Append -Encoding UTF8
    }
    else {
        `$entry | Export-Csv -LiteralPath `$logPath -NoTypeInformation -Encoding UTF8
    }
    Unregister-ScheduledTask -TaskName `$taskName -Confirm:`$false -ErrorAction SilentlyContinue
}
"@ | Set-Content -LiteralPath $scriptFile -Encoding UTF8

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$scriptFile`""
    $trigger = New-ScheduledTaskTrigger -Once -At $unblockAt
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $trigger `
        -Principal $principal -Force | Out-Null
    $script:AutoUnblockAt = $unblockAt
    Update-AutoUnblockCountdown
}

function Remove-AutoUnblock {
    Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false `
        -ErrorAction SilentlyContinue
    $script:AutoUnblockAt = $null
    Update-AutoUnblockCountdown
}

function Show-Error($message) {
    [System.Windows.Forms.MessageBox]::Show(
        $message,
        $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
}

function Show-Info($message) {
    [System.Windows.Forms.MessageBox]::Show(
        $message,
        $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
}

function Set-RoundedCorners($control, $radius) {
    $control.Tag = $radius
    $resizeHandler = {
        param($sender, $eventArgs)
        if ($sender.Width -lt 2 -or $sender.Height -lt 2) {
            return
        }

        $diameter = [Math]::Min([int]$sender.Tag * 2, [Math]::Min($sender.Width, $sender.Height))
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $path.AddArc(0, 0, $diameter, $diameter, 180, 90)
        $path.AddArc($sender.Width - $diameter, 0, $diameter, $diameter, 270, 90)
        $path.AddArc($sender.Width - $diameter, $sender.Height - $diameter, $diameter, $diameter, 0, 90)
        $path.AddArc(0, $sender.Height - $diameter, $diameter, $diameter, 90, 90)
        $path.CloseFigure()

        $oldRegion = $sender.Region
        $sender.Region = New-Object System.Drawing.Region($path)
        if ($oldRegion) {
            $oldRegion.Dispose()
        }
        $path.Dispose()
    }
    $control.Add_SizeChanged($resizeHandler)
    & $resizeHandler $control ([EventArgs]::Empty)
}

function Request-ManualUnblockReason($terminalNames) {
    $isFirstUse = -not (Test-Path -LiteralPath $script:PasswordPath -PathType Leaf)
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = if ($isFirstUse) { 'Create unblock password' } else { 'Confirm manual unblock' }
    $dialog.StartPosition = 'CenterParent'
    $dialog.ClientSize = New-Object System.Drawing.Size(500, 455)
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.BackColor = [System.Drawing.Color]::FromArgb(244, 247, 250)
    $dialog.ForeColor = [System.Drawing.Color]::FromArgb(45, 62, 80)
    $dialog.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $terminalCount = @($terminalNames).Count
    $description = New-Object System.Windows.Forms.Label
    if ($isFirstUse) {
        $description.Text = "Unblocking $terminalCount MT5 terminal(s). Create a password to protect manual unblocks."
    }
    else {
        $description.Text = "Unblocking $terminalCount MT5 terminal(s). Enter your password and choose a reason."
    }
    $description.Location = New-Object System.Drawing.Point(22, 18)
    $description.Size = New-Object System.Drawing.Size(456, 24)
    $description.ForeColor = [System.Drawing.Color]::FromArgb(98, 117, 137)
    $dialog.Controls.Add($description)

    $targetLabel = New-Object System.Windows.Forms.Label
    $targetLabel.Text = 'Terminals to unblock'
    $targetLabel.Location = New-Object System.Drawing.Point(22, 46)
    $targetLabel.Size = New-Object System.Drawing.Size(300, 20)
    $dialog.Controls.Add($targetLabel)

    $targetList = New-Object System.Windows.Forms.ListBox
    $targetList.Location = New-Object System.Drawing.Point(22, 68)
    $targetList.Size = New-Object System.Drawing.Size(456, 66)
    $targetList.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $targetList.HorizontalScrollbar = $true
    $targetList.BackColor = [System.Drawing.Color]::White
    $targetList.ForeColor = $dialog.ForeColor
    foreach ($terminalName in @($terminalNames)) {
        [void]$targetList.Items.Add([string]$terminalName)
    }
    $dialog.Controls.Add($targetList)

    $passwordLabel = New-Object System.Windows.Forms.Label
    $passwordLabel.Text = if ($isFirstUse) { 'New password (at least 8 characters)' } else { 'Password' }
    $passwordLabel.Location = New-Object System.Drawing.Point(22, 144)
    $passwordLabel.Size = New-Object System.Drawing.Size(300, 22)
    $dialog.Controls.Add($passwordLabel)

    $passwordBox = New-Object System.Windows.Forms.TextBox
    $passwordBox.Location = New-Object System.Drawing.Point(22, 167)
    $passwordBox.Size = New-Object System.Drawing.Size(456, 28)
    $passwordBox.UseSystemPasswordChar = $true
    $passwordBox.BackColor = [System.Drawing.Color]::White
    $passwordBox.ForeColor = $dialog.ForeColor
    $passwordBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $dialog.Controls.Add($passwordBox)
    Set-RoundedCorners $passwordBox 6

    $confirmLabel = New-Object System.Windows.Forms.Label
    $confirmLabel.Text = 'Confirm password'
    $confirmLabel.Location = New-Object System.Drawing.Point(22, 203)
    $confirmLabel.Size = New-Object System.Drawing.Size(300, 22)
    $confirmLabel.Visible = $isFirstUse
    $dialog.Controls.Add($confirmLabel)

    $confirmBox = New-Object System.Windows.Forms.TextBox
    $confirmBox.Location = New-Object System.Drawing.Point(22, 226)
    $confirmBox.Size = New-Object System.Drawing.Size(456, 28)
    $confirmBox.UseSystemPasswordChar = $true
    $confirmBox.BackColor = [System.Drawing.Color]::White
    $confirmBox.ForeColor = $dialog.ForeColor
    $confirmBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $confirmBox.Visible = $isFirstUse
    $dialog.Controls.Add($confirmBox)
    Set-RoundedCorners $confirmBox 6

    $reasonLabel = New-Object System.Windows.Forms.Label
    $reasonLabel.Text = 'Why are you unblocking?'
    $reasonLabel.Location = New-Object System.Drawing.Point(22, 266)
    $reasonLabel.Size = New-Object System.Drawing.Size(300, 22)
    $dialog.Controls.Add($reasonLabel)

    $reasonBox = New-Object System.Windows.Forms.ComboBox
    $reasonBox.Location = New-Object System.Drawing.Point(22, 290)
    $reasonBox.Size = New-Object System.Drawing.Size(456, 28)
    $reasonBox.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $reasonBox.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    [void]$reasonBox.Items.Add('YouTube trade')
    [void]$reasonBox.Items.Add('A+ setup')
    [void]$reasonBox.Items.Add('Reviewing my trading plan')
    [void]$reasonBox.Items.Add('Risk management')
    [void]$reasonBox.Items.Add('Other (custom reason)')
    $reasonBox.SelectedIndex = -1
    $dialog.Controls.Add($reasonBox)
    Set-RoundedCorners $reasonBox 6

    $customReasonBox = New-Object System.Windows.Forms.TextBox
    $customReasonBox.Location = New-Object System.Drawing.Point(22, 326)
    $customReasonBox.Size = New-Object System.Drawing.Size(456, 28)
    $customReasonBox.BackColor = [System.Drawing.Color]::White
    $customReasonBox.ForeColor = $dialog.ForeColor
    $customReasonBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $customReasonBox.Visible = $false
    $dialog.Controls.Add($customReasonBox)
    Set-RoundedCorners $customReasonBox 6
    $reasonBox.Add_SelectedIndexChanged({
        $customReasonBox.Visible = ($reasonBox.SelectedItem -eq 'Other (custom reason)')
    })

    $approve = New-Object System.Windows.Forms.Button
    $approve.Text = if ($isFirstUse) { 'Save password & unblock' } else { 'Confirm unblock' }
    $approve.Location = New-Object System.Drawing.Point(222, 390)
    $approve.Size = New-Object System.Drawing.Size(158, 42)
    $approve.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $approve.FlatAppearance.BorderSize = 0
    $approve.BackColor = [System.Drawing.Color]::FromArgb(93, 157, 145)
    $approve.ForeColor = [System.Drawing.Color]::White
    $approve.Add_Click({
        try {
            if ($reasonBox.SelectedIndex -lt 0) {
                [System.Windows.Forms.MessageBox]::Show($dialog, 'Choose a reason to continue.', 'Reason required') | Out-Null
                return
            }

            $reason = [string]$reasonBox.SelectedItem
            if ($reason -eq 'Other (custom reason)') {
                $custom = $customReasonBox.Text.Trim()
                if ([string]::IsNullOrWhiteSpace($custom)) {
                    [System.Windows.Forms.MessageBox]::Show($dialog, 'Enter a custom reason to continue.', 'Reason required') | Out-Null
                    return
                }
                $reason = "Custom: $custom"
            }

            if ($isFirstUse) {
                if ($passwordBox.Text.Length -lt 8) {
                    [System.Windows.Forms.MessageBox]::Show($dialog, 'Use at least 8 characters for the password.', 'Password too short') | Out-Null
                    return
                }
                if ($passwordBox.Text -cne $confirmBox.Text) {
                    [System.Windows.Forms.MessageBox]::Show($dialog, 'The passwords do not match.', 'Password mismatch') | Out-Null
                    return
                }
                Set-ManualUnblockPassword $passwordBox.Text
            }
            elseif (-not (Test-ManualUnblockPassword $passwordBox.Text)) {
                [System.Windows.Forms.MessageBox]::Show($dialog, 'That password is incorrect.', 'Unblock denied') | Out-Null
                $passwordBox.Clear()
                $passwordBox.Focus()
                return
            }

            $dialog.Tag = $reason
            $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dialog.Close()
        }
        catch {
            Show-Error $_.Exception.Message
        }
    })
    $dialog.Controls.Add($approve)

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(390, 390)
    $cancel.Size = New-Object System.Drawing.Size(88, 42)
    $cancel.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $cancel.FlatAppearance.BorderSize = 0
    $cancel.BackColor = [System.Drawing.Color]::FromArgb(226, 233, 240)
    $cancel.ForeColor = $dialog.ForeColor
    $cancel.Add_Click({ $dialog.DialogResult = [System.Windows.Forms.DialogResult]::Cancel; $dialog.Close() })
    $dialog.Controls.Add($cancel)
    $dialog.AcceptButton = $approve
    $dialog.CancelButton = $cancel
    Set-RoundedCorners $approve 10
    Set-RoundedCorners $cancel 10
    [void]$dialog.ShowDialog($form)
    if ($dialog.DialogResult -ne [System.Windows.Forms.DialogResult]::OK) {
        return $null
    }
    return [string]$dialog.Tag
}

function Show-PasswordSettings {
    $hasPassword = Test-Path -LiteralPath $script:PasswordPath -PathType Leaf
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = 'Unblock password'
    $dialog.StartPosition = 'CenterParent'
    $dialog.ClientSize = New-Object System.Drawing.Size(470, 310)
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.BackColor = [System.Drawing.Color]::FromArgb(244, 247, 250)
    $dialog.ForeColor = [System.Drawing.Color]::FromArgb(45, 62, 80)
    $dialog.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $top = 20
    if ($hasPassword) {
        $currentLabel = New-Object System.Windows.Forms.Label
        $currentLabel.Text = 'Current password'
        $currentLabel.Location = New-Object System.Drawing.Point(20, $top)
        $currentLabel.Size = New-Object System.Drawing.Size(420, 20)
        $dialog.Controls.Add($currentLabel)
        $currentBox = New-Object System.Windows.Forms.TextBox
        $currentBox.Location = New-Object System.Drawing.Point(20, ($top + 23))
        $currentBox.Size = New-Object System.Drawing.Size(430, 26)
        $currentBox.UseSystemPasswordChar = $true
        $currentBox.BackColor = [System.Drawing.Color]::White
        $currentBox.ForeColor = $dialog.ForeColor
        $dialog.Controls.Add($currentBox)
        Set-RoundedCorners $currentBox 6
        $top += 58
    }

    $newLabel = New-Object System.Windows.Forms.Label
    $newLabel.Text = 'New password (at least 8 characters)'
    $newLabel.Location = New-Object System.Drawing.Point(20, $top)
    $newLabel.Size = New-Object System.Drawing.Size(430, 20)
    $dialog.Controls.Add($newLabel)
    $newBox = New-Object System.Windows.Forms.TextBox
    $newBox.Location = New-Object System.Drawing.Point(20, ($top + 23))
    $newBox.Size = New-Object System.Drawing.Size(430, 26)
    $newBox.UseSystemPasswordChar = $true
    $newBox.BackColor = [System.Drawing.Color]::White
    $newBox.ForeColor = $dialog.ForeColor
    $dialog.Controls.Add($newBox)
    Set-RoundedCorners $newBox 6

    $confirmLabel = New-Object System.Windows.Forms.Label
    $confirmLabel.Text = 'Confirm new password'
    $confirmLabel.Location = New-Object System.Drawing.Point(20, ($top + 58))
    $confirmLabel.Size = New-Object System.Drawing.Size(430, 20)
    $dialog.Controls.Add($confirmLabel)
    $confirmBox = New-Object System.Windows.Forms.TextBox
    $confirmBox.Location = New-Object System.Drawing.Point(20, ($top + 81))
    $confirmBox.Size = New-Object System.Drawing.Size(430, 26)
    $confirmBox.UseSystemPasswordChar = $true
    $confirmBox.BackColor = [System.Drawing.Color]::White
    $confirmBox.ForeColor = $dialog.ForeColor
    $dialog.Controls.Add($confirmBox)
    Set-RoundedCorners $confirmBox 6

    $save = New-Object System.Windows.Forms.Button
    $save.Text = 'Save password'
    $save.Location = New-Object System.Drawing.Point(264, 246)
    $save.Size = New-Object System.Drawing.Size(126, 40)
    $save.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $save.BackColor = [System.Drawing.Color]::FromArgb(93, 157, 145)
    $save.ForeColor = [System.Drawing.Color]::White
    $save.Add_Click({
        try {
            if ($hasPassword -and -not (Test-ManualUnblockPassword $currentBox.Text)) {
                [System.Windows.Forms.MessageBox]::Show($dialog, 'The current password is incorrect.', 'Password not changed') | Out-Null
                $currentBox.Clear()
                return
            }
            if ($newBox.Text.Length -lt 8) {
                [System.Windows.Forms.MessageBox]::Show($dialog, 'Use at least 8 characters for the password.', 'Password too short') | Out-Null
                return
            }
            if ($newBox.Text -cne $confirmBox.Text) {
                [System.Windows.Forms.MessageBox]::Show($dialog, 'The passwords do not match.', 'Password mismatch') | Out-Null
                return
            }
            Set-ManualUnblockPassword $newBox.Text
            [System.Windows.Forms.MessageBox]::Show($dialog, 'The unblock password was saved securely for this Windows account.', 'Password saved') | Out-Null
            $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dialog.Close()
        }
        catch {
            Show-Error $_.Exception.Message
        }
    })
    $dialog.Controls.Add($save)
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(398, 246)
    $cancel.Size = New-Object System.Drawing.Size(72, 40)
    $cancel.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $cancel.BackColor = [System.Drawing.Color]::FromArgb(226, 233, 240)
    $cancel.ForeColor = $dialog.ForeColor
    $cancel.Add_Click({ $dialog.DialogResult = [System.Windows.Forms.DialogResult]::Cancel; $dialog.Close() })
    $dialog.Controls.Add($cancel)
    Set-RoundedCorners $save 10
    Set-RoundedCorners $cancel 10
    [void]$dialog.ShowDialog($form)
}

function Show-ActivityLog {
    $files = @()
    if (Test-Path -LiteralPath $script:LogDirectory -PathType Container) {
        $files = @(Get-ChildItem -LiteralPath $script:LogDirectory -Filter '*.csv' -File |
            Sort-Object Name -Descending)
    }
    if ($files.Count -eq 0) {
        Show-Info 'No activity has been logged yet.'
        return
    }

    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = 'Activity log'
    $dialog.StartPosition = 'CenterParent'
    $dialog.ClientSize = New-Object System.Drawing.Size(980, 560)
    $dialog.MinimumSize = New-Object System.Drawing.Size(800, 420)
    $dialog.BackColor = [System.Drawing.Color]::FromArgb(244, 247, 250)
    $dialog.ForeColor = [System.Drawing.Color]::FromArgb(45, 62, 80)
    $dialog.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $dayLabel = New-Object System.Windows.Forms.Label
    $dayLabel.Text = 'DAY'
    $dayLabel.Location = New-Object System.Drawing.Point(20, 20)
    $dayLabel.Size = New-Object System.Drawing.Size(50, 25)
    $dayLabel.ForeColor = [System.Drawing.Color]::FromArgb(108, 126, 145)
    $dialog.Controls.Add($dayLabel)
    $dayBox = New-Object System.Windows.Forms.ComboBox
    $dayBox.Location = New-Object System.Drawing.Point(72, 16)
    $dayBox.Size = New-Object System.Drawing.Size(170, 28)
    $dayBox.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $dayBox.BackColor = [System.Drawing.Color]::White
    $dayBox.ForeColor = $dialog.ForeColor
    foreach ($file in $files) {
        [void]$dayBox.Items.Add($file.BaseName)
    }
    $dialog.Controls.Add($dayBox)
    Set-RoundedCorners $dayBox 7

    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Location = New-Object System.Drawing.Point(20, 60)
    $grid.Size = New-Object System.Drawing.Size(940, 430)
    $grid.Anchor = 'Top, Bottom, Left, Right'
    $grid.ReadOnly = $true
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.AllowUserToResizeRows = $false
    $grid.RowHeadersVisible = $false
    $grid.AutoSizeColumnsMode = [System.Windows.Forms.DataGridViewAutoSizeColumnsMode]::Fill
    $grid.BackgroundColor = [System.Drawing.Color]::White
    $grid.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $grid.EnableHeadersVisualStyles = $false
    $grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 240, 244)
    $grid.ColumnHeadersDefaultCellStyle.ForeColor = $dialog.ForeColor
    $grid.DefaultCellStyle.BackColor = [System.Drawing.Color]::White
    $grid.DefaultCellStyle.ForeColor = $dialog.ForeColor
    $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(213, 228, 230)
    $grid.DefaultCellStyle.SelectionForeColor = $dialog.ForeColor
    $dialog.Controls.Add($grid)
    Set-RoundedCorners $grid 10

    $loadDay = {
        try {
            $selectedDay = [string]$dayBox.SelectedItem
            if ([string]::IsNullOrWhiteSpace($selectedDay)) {
                return
            }
            $table = New-Object System.Data.DataTable
            foreach ($column in @('Timestamp', 'Action', 'Terminals', 'Reason')) {
                [void]$table.Columns.Add($column)
            }
            $logPath = Join-Path $script:LogDirectory ($selectedDay + '.csv')
            foreach ($entry in (Import-Csv -LiteralPath $logPath)) {
                $row = $table.NewRow()
                $row['Timestamp'] = $entry.Timestamp
                $row['Action'] = $entry.Action
                $row['Terminals'] = $entry.Terminals
                $row['Reason'] = $entry.Reason
                $table.Rows.Add($row)
            }
            $grid.DataSource = $table
        }
        catch {
            Show-Error $_.Exception.Message
        }
    }
    $dayBox.Add_SelectedIndexChanged($loadDay)

    $openFolder = New-Object System.Windows.Forms.Button
    $openFolder.Text = 'Open log folder'
    $openFolder.Location = New-Object System.Drawing.Point(20, 510)
    $openFolder.Size = New-Object System.Drawing.Size(140, 36)
    $openFolder.Anchor = 'Bottom, Left'
    $openFolder.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $openFolder.BackColor = [System.Drawing.Color]::FromArgb(226, 233, 240)
    $openFolder.ForeColor = $dialog.ForeColor
    $openFolder.Add_Click({
        try {
            Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$script:LogDirectory`""
        }
        catch {
            Show-Error $_.Exception.Message
        }
    })
    $dialog.Controls.Add($openFolder)
    Set-RoundedCorners $openFolder 9
    $dayBox.SelectedIndex = 0
    [void]$dialog.ShowDialog($form)
}

function Add-Terminal($name, $path) {
    $name = $name.Trim()
    $path = $path.Trim().Trim('"')
    if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($path)) {
        throw 'Enter both a terminal name and the full path to terminal64.exe.'
    }
    if ([IO.Path]::GetFileName($path) -ine 'terminal64.exe') {
        throw 'Choose the installed terminal64.exe file, not an installer.'
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "The selected file does not exist:`r`n$path"
    }
    if ($script:Terminals | Where-Object { $_.Name -ieq $name -or $_.Path -ieq $path }) {
        throw 'A terminal with this name or path is already registered.'
    }

    $script:Terminals += [pscustomobject]@{
        Id = [guid]::NewGuid().ToString('N')
        Name = $name
        Path = $path
    }
    Save-Terminals
    Refresh-TerminalList
}

function Find-InstalledTerminals {
    $roots = @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        (Join-Path $env:LOCALAPPDATA 'Programs')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) }
    $terminalPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    foreach ($root in $roots) {
        foreach ($directory in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            $direct = Join-Path $directory.FullName 'terminal64.exe'
            if (Test-Path -LiteralPath $direct -PathType Leaf) {
                [void]$terminalPaths.Add($direct)
            }

            if ($directory.Name -match '(?i)mt5|meta.?trader|trading|broker|prop|goat.?funded') {
                foreach ($subdirectory in (Get-ChildItem -LiteralPath $directory.FullName -Directory -ErrorAction SilentlyContinue)) {
                    $nested = Join-Path $subdirectory.FullName 'terminal64.exe'
                    if (Test-Path -LiteralPath $nested -PathType Leaf) {
                        [void]$terminalPaths.Add($nested)
                    }
                }
            }
        }
    }

    $metaQuotes = Join-Path $env:APPDATA 'MetaQuotes\Terminal'
    if (Test-Path -LiteralPath $metaQuotes -PathType Container) {
        foreach ($file in (Get-ChildItem -LiteralPath $metaQuotes -Filter 'terminal64.exe' -File -Recurse -ErrorAction SilentlyContinue)) {
            [void]$terminalPaths.Add($file.FullName)
        }
    }

    return @($terminalPaths | Sort-Object)
}

try {
    Initialize-ConfigDirectory
}
catch {
    Show-Error "Could not prepare the app data folder:`r`n$($_.Exception.Message)"
    exit 1
}
Load-Terminals
$script:AutoUnblockAt = Get-ScheduledUnblockTime

$form = New-Object System.Windows.Forms.Form
$form.Text = $script:AppName
$form.StartPosition = 'CenterScreen'
$form.ClientSize = New-Object System.Drawing.Size(1080, 700)
$form.MinimumSize = New-Object System.Drawing.Size(900, 620)
$form.BackColor = [System.Drawing.Color]::FromArgb(244, 247, 250)
$form.ForeColor = [System.Drawing.Color]::FromArgb(45, 62, 80)
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$header = New-Object System.Windows.Forms.Panel
$header.Location = New-Object System.Drawing.Point(0, 0)
$header.Size = New-Object System.Drawing.Size(1080, 78)
$header.Anchor = 'Top, Left, Right'
$header.BackColor = [System.Drawing.Color]::FromArgb(232, 240, 244)
$form.Controls.Add($header)
Set-RoundedCorners $header 14

$titleLabel = New-Object System.Windows.Forms.Label
$titleLabel.Text = $script:AppName
$titleLabel.Location = New-Object System.Drawing.Point(22, 12)
$titleLabel.Size = New-Object System.Drawing.Size(450, 32)
$titleLabel.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 18)
$titleLabel.ForeColor = [System.Drawing.Color]::FromArgb(45, 62, 80)
$header.Controls.Add($titleLabel)

$subtitleLabel = New-Object System.Windows.Forms.Label
$subtitleLabel.Text = 'Manage terminals and daily activity; manual unblocks require a password and reason.'
$subtitleLabel.Location = New-Object System.Drawing.Point(24, 46)
$subtitleLabel.Size = New-Object System.Drawing.Size(720, 20)
$subtitleLabel.ForeColor = [System.Drawing.Color]::FromArgb(108, 126, 145)
$header.Controls.Add($subtitleLabel)

$creditLabel = New-Object System.Windows.Forms.Label
$creditLabel.Text = 'Made by c01d43am'
$creditLabel.Location = New-Object System.Drawing.Point(790, 26)
$creditLabel.Size = New-Object System.Drawing.Size(250, 24)
$creditLabel.Anchor = 'Top, Right'
$creditLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$creditLabel.ForeColor = [System.Drawing.Color]::FromArgb(108, 126, 145)
$creditLabel.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$header.Controls.Add($creditLabel)

$timerCard = New-Object System.Windows.Forms.Panel
$timerCard.Location = New-Object System.Drawing.Point(20, 94)
$timerCard.Size = New-Object System.Drawing.Size(1040, 86)
$timerCard.Anchor = 'Top, Left, Right'
$timerCard.BackColor = [System.Drawing.Color]::FromArgb(231, 244, 240)
$form.Controls.Add($timerCard)
Set-RoundedCorners $timerCard 16

$timerCaption = New-Object System.Windows.Forms.Label
$timerCaption.Text = 'AUTO-UNBLOCK'
$timerCaption.Location = New-Object System.Drawing.Point(18, 12)
$timerCaption.Size = New-Object System.Drawing.Size(180, 20)
$timerCaption.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
$timerCaption.ForeColor = [System.Drawing.Color]::FromArgb(103, 127, 132)
$timerCard.Controls.Add($timerCaption)

$script:CountdownLabel = New-Object System.Windows.Forms.Label
$script:CountdownLabel.Location = New-Object System.Drawing.Point(18, 32)
$script:CountdownLabel.Size = New-Object System.Drawing.Size(210, 42)
$script:CountdownLabel.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 24)
$timerCard.Controls.Add($script:CountdownLabel)

$script:CountdownDetail = New-Object System.Windows.Forms.Label
$script:CountdownDetail.Location = New-Object System.Drawing.Point(250, 32)
$script:CountdownDetail.Size = New-Object System.Drawing.Size(760, 36)
$script:CountdownDetail.Anchor = 'Top, Left, Right'
$script:CountdownDetail.Font = New-Object System.Drawing.Font('Segoe UI', 10)
$script:CountdownDetail.ForeColor = [System.Drawing.Color]::FromArgb(87, 107, 124)
$timerCard.Controls.Add($script:CountdownDetail)
Update-AutoUnblockCountdown

$listHeading = New-Object System.Windows.Forms.Label
$listHeading.Text = 'REGISTERED TERMINALS'
$listHeading.Location = New-Object System.Drawing.Point(22, 195)
$listHeading.Size = New-Object System.Drawing.Size(280, 20)
$listHeading.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
$listHeading.ForeColor = [System.Drawing.Color]::FromArgb(108, 126, 145)
$form.Controls.Add($listHeading)

$list = New-Object System.Windows.Forms.ListView
$list.Location = New-Object System.Drawing.Point(20, 220)
$list.Size = New-Object System.Drawing.Size(1040, 338)
$list.Anchor = 'Top, Bottom, Left, Right'
$list.View = [System.Windows.Forms.View]::Details
$list.FullRowSelect = $true
$list.MultiSelect = $false
$list.GridLines = $false
$list.HideSelection = $false
$list.HeaderStyle = [System.Windows.Forms.ColumnHeaderStyle]::Nonclickable
$list.BackColor = [System.Drawing.Color]::White
$list.ForeColor = [System.Drawing.Color]::FromArgb(45, 62, 80)
$list.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
[void]$list.Columns.Add('Terminal', 190)
[void]$list.Columns.Add('Executable path', 670)
[void]$list.Columns.Add('Status', 170)
$form.Controls.Add($list)
Set-RoundedCorners $list 12
$list.Add_SizeChanged({
    $list.Columns[0].Width = 190
    $list.Columns[2].Width = 170
    $list.Columns[1].Width = [Math]::Max(250, $list.ClientSize.Width - 190 - 170 - 8)
})

$buttonPanel = New-Object System.Windows.Forms.FlowLayoutPanel
$buttonPanel.Location = New-Object System.Drawing.Point(20, 574)
$buttonPanel.Size = New-Object System.Drawing.Size(1040, 112)
$buttonPanel.Anchor = 'Bottom, Left, Right'
$buttonPanel.WrapContents = $true
$buttonPanel.AutoScroll = $true
$buttonPanel.BackColor = $form.BackColor
$form.Controls.Add($buttonPanel)
Set-RoundedCorners $buttonPanel 14

function Add-Button($text, $handler, $color = 'default') {
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $text
    $button.Size = New-Object System.Drawing.Size(158, 42)
    $button.Margin = New-Object System.Windows.Forms.Padding(5)
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button.FlatAppearance.BorderSize = 0
    $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(215, 225, 233)
    $button.BackColor = [System.Drawing.Color]::FromArgb(226, 233, 240)
    $button.ForeColor = [System.Drawing.Color]::FromArgb(45, 62, 80)
    if ($color -eq 'primary') {
        $button.BackColor = [System.Drawing.Color]::FromArgb(93, 157, 145)
        $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(76, 139, 128)
        $button.ForeColor = [System.Drawing.Color]::White
    }
    elseif ($color -eq 'danger') {
        $button.BackColor = [System.Drawing.Color]::FromArgb(204, 132, 140)
        $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(183, 109, 119)
        $button.ForeColor = [System.Drawing.Color]::White
    }
    elseif ($color -eq 'success') {
        $button.BackColor = [System.Drawing.Color]::FromArgb(114, 166, 142)
        $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(91, 146, 119)
        $button.ForeColor = [System.Drawing.Color]::White
    }
    elseif ($color -eq 'info') {
        $button.BackColor = [System.Drawing.Color]::FromArgb(128, 153, 181)
        $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(108, 133, 161)
        $button.ForeColor = [System.Drawing.Color]::White
    }
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    $button.UseVisualStyleBackColor = $false
    $button.Add_Click($handler)
    [void]$buttonPanel.Controls.Add($button)
    Set-RoundedCorners $button 10
}

Add-Button 'Block selected' {
    $terminal = Get-SelectedTerminal
    if ($terminal) {
        try {
            Invoke-Block $terminal
            Write-ActivityLogSafely 'Blocked' @($terminal.Name) ''
            Refresh-TerminalList
        }
        catch { Show-Error $_.Exception.Message }
    }
} 'danger'
Add-Button 'Unblock selected' {
    $terminal = Get-SelectedTerminal
    if ($terminal) {
        try {
            if (-not (Test-TerminalBlocked $terminal)) {
                Show-Info "'$($terminal.Name)' is not currently blocked."
                return
            }
            $reason = Request-ManualUnblockReason @($terminal.Name)
            if ($null -eq $reason) {
                return
            }
            Invoke-Unblock $terminal
            Write-ActivityLogSafely 'Unblocked' @($terminal.Name) $reason
            Refresh-TerminalList
        }
        catch { Show-Error $_.Exception.Message }
    }
} 'success'
Add-Button 'Block all (24h)' {
    try {
        $available = @($script:Terminals | Where-Object {
            Test-Path -LiteralPath $_.Path -PathType Leaf
        })
        if ($available.Count -eq 0) {
            throw 'No registered terminal executables were found.'
        }

        Schedule-AutoUnblock
        $blocked = 0
        $blockedTerminals = New-Object 'System.Collections.Generic.List[string]'
        $failures = New-Object 'System.Collections.Generic.List[string]'
        foreach ($terminal in $available) {
            try {
                Invoke-Block $terminal
                $blocked++
                $blockedTerminals.Add($terminal.Name)
            }
            catch {
                $failures.Add("$($terminal.Name): $($_.Exception.Message)")
            }
        }
        if ($blocked -eq 0) {
            Remove-AutoUnblock
            throw "Could not block any registered terminals.`r`n$($failures -join "`r`n")"
        }
        $blockedTerminalNames = $blockedTerminals.ToArray()
        Write-ActivityLogSafely 'Blocked for 24 hours' $blockedTerminalNames 'Automatic unblock in 24 hours'
        Refresh-TerminalList
        $message = "Blocked $blocked terminal(s). They will be unblocked automatically in 24 hours."
        if ($failures.Count -gt 0) {
            $message += "`r`n`r`nSome terminals could not be blocked:`r`n$($failures -join "`r`n")"
        }
        Show-Info $message
    }
    catch { Show-Error $_.Exception.Message }
} 'primary'
Add-Button 'Unblock all' {
    try {
        $groupRules = @(Get-NetFirewallRule -Group $script:RuleGroup -ErrorAction SilentlyContinue)
        $legacyRules = @(Get-NetFirewallRule -ErrorAction SilentlyContinue |
            Where-Object {
                $_.DisplayName -like 'MT5_*_Block_*' -or
                $_.DisplayName -in @('MT5_Block_Out', 'MT5_Block_In', 'MT5_5ers_Block_Out', 'MT5_5ers_Block_In')
            })
        $rules = @($groupRules) + @($legacyRules)
        $rules = @($rules | Sort-Object -Property Name -Unique)
        if ($rules.Count -eq 0) {
            Show-Info 'There are no matching MT5 block rules to remove.'
            return
        }

        $terminalNames = @($rules | ForEach-Object {
            if ($_.DisplayName -match '^MT5 Block - (.+) - (Outbound|Inbound)$') {
                $Matches[1]
            }
            else {
                $_.DisplayName
            }
        } | Sort-Object -Unique)
        $reason = Request-ManualUnblockReason $terminalNames
        if ($null -eq $reason) {
            return
        }

        $rules | Remove-NetFirewallRule -ErrorAction Stop
        Remove-AutoUnblock
        Write-ActivityLogSafely 'Unblocked all' $terminalNames $reason
        Refresh-TerminalList
        Show-Info 'All managed MT5 firewall rules have been removed.'
    }
    catch { Show-Error $_.Exception.Message }
} 'success'
Add-Button 'Add terminal' {
    $addForm = New-Object System.Windows.Forms.Form
    $addForm.Text = 'Add MT5 terminal'
    $addForm.StartPosition = 'CenterParent'
    $addForm.ClientSize = New-Object System.Drawing.Size(650, 185)
    $addForm.FormBorderStyle = 'FixedDialog'
    $addForm.MaximizeBox = $false
    $addForm.MinimizeBox = $false
    $addForm.BackColor = [System.Drawing.Color]::FromArgb(244, 247, 250)
    $addForm.ForeColor = [System.Drawing.Color]::FromArgb(45, 62, 80)
    $addForm.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $nameLabel = New-Object System.Windows.Forms.Label
    $nameLabel.Text = 'Name:'
    $nameLabel.Location = New-Object System.Drawing.Point(12, 16)
    $nameLabel.Size = New-Object System.Drawing.Size(75, 22)
    $nameLabel.ForeColor = $addForm.ForeColor
    $addForm.Controls.Add($nameLabel)
    $nameBox = New-Object System.Windows.Forms.TextBox
    $nameBox.Location = New-Object System.Drawing.Point(92, 12)
    $nameBox.Size = New-Object System.Drawing.Size(520, 24)
    $nameBox.BackColor = [System.Drawing.Color]::White
    $nameBox.ForeColor = $addForm.ForeColor
    $nameBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $addForm.Controls.Add($nameBox)
    Set-RoundedCorners $nameBox 6

    $pathLabel = New-Object System.Windows.Forms.Label
    $pathLabel.Text = 'terminal64.exe:'
    $pathLabel.Location = New-Object System.Drawing.Point(12, 52)
    $pathLabel.Size = New-Object System.Drawing.Size(80, 22)
    $pathLabel.ForeColor = $addForm.ForeColor
    $addForm.Controls.Add($pathLabel)
    $pathBox = New-Object System.Windows.Forms.TextBox
    $pathBox.Location = New-Object System.Drawing.Point(92, 48)
    $pathBox.Size = New-Object System.Drawing.Size(410, 24)
    $pathBox.BackColor = [System.Drawing.Color]::White
    $pathBox.ForeColor = $addForm.ForeColor
    $pathBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $addForm.Controls.Add($pathBox)
    Set-RoundedCorners $pathBox 6

    $browse = New-Object System.Windows.Forms.Button
    $browse.Text = 'Browse...'
    $browse.Location = New-Object System.Drawing.Point(510, 46)
    $browse.Size = New-Object System.Drawing.Size(102, 28)
    $browse.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $browse.BackColor = [System.Drawing.Color]::FromArgb(226, 233, 240)
    $browse.ForeColor = $addForm.ForeColor
    $browse.Add_Click({
        $dialog = New-Object System.Windows.Forms.OpenFileDialog
        $dialog.Title = 'Select the installed MT5 terminal executable'
        $dialog.Filter = 'MT5 terminal (terminal64.exe)|terminal64.exe|Executable files (*.exe)|*.exe'
        if ($dialog.ShowDialog($addForm) -eq [System.Windows.Forms.DialogResult]::OK) {
            $pathBox.Text = $dialog.FileName
            if ([string]::IsNullOrWhiteSpace($nameBox.Text)) {
                $nameBox.Text = Split-Path (Split-Path $dialog.FileName -Parent) -Leaf
            }
        }
    })
    $addForm.Controls.Add($browse)
    Set-RoundedCorners $browse 8

    $save = New-Object System.Windows.Forms.Button
    $save.Text = 'Add'
    $save.Location = New-Object System.Drawing.Point(430, 92)
    $save.Size = New-Object System.Drawing.Size(82, 30)
    $save.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $save.BackColor = [System.Drawing.Color]::FromArgb(93, 157, 145)
    $save.ForeColor = [System.Drawing.Color]::White
    $save.Add_Click({
        try {
            Add-Terminal $nameBox.Text $pathBox.Text
            $addForm.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $addForm.Close()
        }
        catch { Show-Error $_.Exception.Message }
    })
    $addForm.Controls.Add($save)
    Set-RoundedCorners $save 8
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(520, 92)
    $cancel.Size = New-Object System.Drawing.Size(92, 30)
    $cancel.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $cancel.BackColor = [System.Drawing.Color]::FromArgb(226, 233, 240)
    $cancel.ForeColor = $addForm.ForeColor
    $cancel.Add_Click({ $addForm.Close() })
    $addForm.Controls.Add($cancel)
    Set-RoundedCorners $cancel 8
    [void]$addForm.ShowDialog($form)
}
Add-Button 'Scan installed MT5' {
    try {
        $found = @(Find-InstalledTerminals)
        $added = 0
        foreach ($path in $found) {
            if (-not ($script:Terminals | Where-Object { $_.Path -ieq $path })) {
                $name = Split-Path (Split-Path $path -Parent) -Leaf
                $script:Terminals += [pscustomobject]@{
                    Id = [guid]::NewGuid().ToString('N')
                    Name = $name
                    Path = $path
                }
                $added++
            }
        }
        Save-Terminals
        Refresh-TerminalList
        Show-Info "Found $($found.Count) installed terminal(s); added $added new terminal(s). The terminal list is saved."
    }
    catch { Show-Error $_.Exception.Message }
} 'info'
Add-Button 'Remove selected' {
    $terminal = Get-SelectedTerminal
    if ($terminal) {
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "Remove '$($terminal.Name)' and its firewall rules from this manager?",
            'Confirm removal',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
            try {
                if (Test-TerminalBlocked $terminal) {
                    $reason = Request-ManualUnblockReason @($terminal.Name)
                    if ($null -eq $reason) {
                        return
                    }
                    Invoke-Unblock $terminal
                    Write-ActivityLogSafely 'Unblocked before removing terminal' @($terminal.Name) $reason
                }
                $script:Terminals = @($script:Terminals | Where-Object { $_.Id -ne $terminal.Id })
                Save-Terminals
                Refresh-TerminalList
            }
            catch { Show-Error $_.Exception.Message }
        }
    }
}
Add-Button 'Refresh status' { Refresh-TerminalList } 'info'
Add-Button 'Activity log' {
    try { Show-ActivityLog }
    catch { Show-Error $_.Exception.Message }
} 'info'
$passwordButtonText = if (Test-Path -LiteralPath $script:PasswordPath -PathType Leaf) {
    'Change password'
}
else {
    'Set password'
}
Add-Button $passwordButtonText {
    try { Show-PasswordSettings }
    catch { Show-Error $_.Exception.Message }
} 'info'

$countdownTimer = New-Object System.Windows.Forms.Timer
$countdownTimer.Interval = 1000
$countdownTimer.Add_Tick({ Update-AutoUnblockCountdown })
$form.Add_Shown({
    Refresh-TerminalList
    Update-AutoUnblockCountdown
    $countdownTimer.Start()
})
$form.Add_FormClosed({ $countdownTimer.Stop() })
[void]$form.ShowDialog()
